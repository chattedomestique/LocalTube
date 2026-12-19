import Foundation

// LibraryStore against a real temp database: ordered persistence of download
// transitions (PS-15), heal keeps progress/path (PS-23), exclusions (D10),
// current-copy mutation (PS-05), bulk add.

private func lsoTempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lt-lso-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@MainActor
private func lsoMakeStore(_ dir: URL) -> (LibraryStore, DatabaseService, UserDefaults, String) {
    let db = DatabaseService(
        path: dir.appendingPathComponent("library.sqlite").path,
        backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true)
    )
    let suite = "lt.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite) ?? .standard
    return (LibraryStore(database: db, userDefaults: defaults), db, defaults, suite)
}

@MainActor
func runLibraryStoreOrderingTests() async {
    let dir = lsoTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, db, defaults, suiteName) = lsoMakeStore(dir)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    await store.load()
    check(store.loadError == nil, "load on an empty database: \(store.loadError ?? "")")

    let channel = Channel(displayName: "Source", type: .custom, folderName: "source")
    store.addChannel(channel)

    // ---- ordered persistence ----------------------------------------------------
    suite("download transitions are applied in call order")
    var video = Video(channelId: channel.id, youtubeVideoId: "orderAAAAAA", title: "Order")
    store.addVideo(video)                 // insert queued right behind the channel insert
    // 200 start/queue flips; the LAST write is `queued` and must win.
    for _ in 0..<200 {
        store.persistDownloadStarted(id: video.id, reservedPath: "/lib/source/orderAAAAAA-0123abcd.mp4")
        store.persistDownloadQueued(id: video.id, keepProgress: true)
    }
    await store.flushPersistence()
    var fromDB = (try? await db.fetchVideos(forChannelId: channel.id))?.first { $0.id == video.id }
    check(fromDB?.downloadState == .queued, "later queued must not be overtaken: \(String(describing: fromDB?.downloadState))")
    checkEqual(fromDB?.localFilePath ?? "", "/lib/source/orderAAAAAA-0123abcd.mp4")
    check(store.videoById(video.id)?.downloadState == .queued)

    // Failure then success then queued again, strictly in order.
    store.persistDownloadStarted(id: video.id, reservedPath: "/lib/source/orderAAAAAA-0123abcd.mp4")
    store.persistDownloadFailed(id: video.id, kind: "transient", message: "boom", attemptCount: 1,
                                lastAttemptAt: Date(), nextAttemptAt: Date().addingTimeInterval(900))
    store.persistDownloadQueued(id: video.id, keepProgress: false)
    await store.flushPersistence()
    fromDB = (try? await db.fetchVideos(forChannelId: channel.id))?.first { $0.id == video.id }
    check(fromDB?.downloadState == .queued)
    checkEqual(fromDB?.attemptCount ?? -1, 1, "attempt count survives the requeue")
    check(fromDB?.downloadError == nil)

    // ---- finalize ------------------------------------------------------------------
    suite("persistDownloadFinalized updates memory and database, never reverts concurrent edits")
    store.persistDownloadStarted(id: video.id, reservedPath: "/lib/source/orderAAAAAA-0123abcd.mp4")
    // A reorder lands while the download is in flight.
    store.updateVideoDownloadFields(id: video.id) { $0.sortOrder = 5 }
    store.updateVideoAndPersist(store.videoById(video.id) ?? video, context: "test reorder")
    do {
        let applied = try await store.persistDownloadFinalized(
            id: video.id, path: "/lib/source/orderAAAAAA-0123abcd.mp4",
            thumbnailPath: "/lib/source/t.jpg", duration: 99, thumbnailVersion: 3, retryDelays: [])
        check(applied)
    } catch { check(false, "finalize threw: \(error)") }
    check(store.videoById(video.id)?.downloadState == .ready)
    checkEqual(store.videoById(video.id)?.sortOrder ?? -1, 5, "current copy mutated, not a stale snapshot")
    await store.flushPersistence()
    fromDB = (try? await db.fetchVideos(forChannelId: channel.id))?.first { $0.id == video.id }
    check(fromDB?.downloadState == .ready)
    checkEqual(fromDB?.sortOrder ?? -1, 5)
    checkEqual(fromDB?.durationSeconds ?? 0, 99)
    checkEqual(fromDB?.attemptCount ?? -1, 0)

    // ---- deleted mid-download -----------------------------------------------------------
    suite("a video deleted mid-download is neither resurrected nor an error")
    let doomed = Video(channelId: channel.id, youtubeVideoId: "doomedAAAAA", title: "Doomed")
    store.addVideo(doomed)
    store.removeVideo(id: doomed.id)
    check(!store.persistDownloadStarted(id: doomed.id, reservedPath: "/x"))
    check(!store.persistDownloadQueued(id: doomed.id, keepProgress: true))
    check(!store.persistDownloadFailed(id: doomed.id, kind: nil, message: "m", attemptCount: 1, lastAttemptAt: nil, nextAttemptAt: nil))
    do {
        let applied = try await store.persistDownloadFinalized(id: doomed.id, path: "/x", thumbnailPath: "", duration: 1, thumbnailVersion: 0, retryDelays: [])
        check(!applied)
    } catch { check(false, "should not throw for a deleted video: \(error)") }
    check(store.videoById(doomed.id) == nil)
    await store.flushPersistence()
    let leftovers = (try? await db.fetchVideos(forChannelId: channel.id))?.filter { $0.id == doomed.id }.count ?? -1
    checkEqual(leftovers, 0)

    // updateVideoDownloadFields on a missing id
    check(store.updateVideoDownloadFields(id: UUID()) { $0.downloadProgress = 1 } == nil)

    // ---- bulk add --------------------------------------------------------------------------
    suite("addVideos is one transaction; a failing batch leaves the database untouched")
    let bulk = (0..<20).map { Video(channelId: channel.id, youtubeVideoId: String(format: "blk%08d", $0), title: "B\($0)", sortOrder: 10 + $0) }
    store.addVideos(bulk)
    await store.flushPersistence()
    var rows = (try? await db.fetchVideos(forChannelId: channel.id)) ?? []
    checkEqual(rows.filter { $0.youtubeVideoId.hasPrefix("blk") }.count, 20)
    // Duplicate primary key: the whole second batch must be rejected by the database.
    let dup = [Video(channelId: channel.id, youtubeVideoId: "dupl0000001", title: "ok"), bulk[0]]
    store.addVideos(dup)
    await store.flushPersistence()
    rows = (try? await db.fetchVideos(forChannelId: channel.id)) ?? []
    check(!rows.contains { $0.youtubeVideoId == "dupl0000001" }, "failed batch rolled back")

    // ---- exclusions ----------------------------------------------------------------------------
    suite("exclusions: in-memory + persisted, survive reload, cleared by manual re-add")
    let victim = Video(channelId: channel.id, youtubeVideoId: "victimAAAAA", title: "Victim")
    store.addVideo(victim)
    check(!store.isExcluded(channelId: channel.id, youtubeVideoId: "victimAAAAA"))
    store.removeVideo(id: victim.id)
    store.excludeVideo(victim)
    check(store.isExcluded(channelId: channel.id, youtubeVideoId: "victimAAAAA"))
    check(!store.isExcluded(channelId: UUID(), youtubeVideoId: "victimAAAAA"))
    store.excludeVideo(victim)   // idempotent
    await store.flushPersistence()
    let persistedEx = (try? await db.exclusions(forChannel: channel.id)) ?? []
    checkEqual(persistedEx, ["victimAAAAA"])

    // A second store on the same database sees it after load().
    let (store2, _, defaults2, suite2) = lsoMakeStore(dir)
    defer { defaults2.removePersistentDomain(forName: suite2) }
    // Same file, different instance: close the first connection's WAL writer influence by flushing first (done above).
    await store2.load()
    check(store2.loadError == nil, "second load: \(store2.loadError ?? "")")
    check(store2.isExcluded(channelId: channel.id, youtubeVideoId: "victimAAAAA"), "exclusion survives relaunch")

    // Manual re-add of the same youtube id lifts the tombstone (D10).
    store.addVideo(Video(channelId: channel.id, youtubeVideoId: "victimAAAAA", title: "Back"))
    check(!store.isExcluded(channelId: channel.id, youtubeVideoId: "victimAAAAA"))
    await store.flushPersistence()
    let afterClear = (try? await db.exclusions(forChannel: channel.id)) ?? ["x"]
    check(afterClear.isEmpty, "database tombstone removed too")

    store.excludeVideo(victim)
    store.clearExclusion(channelId: channel.id, youtubeVideoId: "victimAAAAA")
    check(!store.isExcluded(channelId: channel.id, youtubeVideoId: "victimAAAAA"))
    store.clearExclusion(channelId: channel.id, youtubeVideoId: "victimAAAAA")   // no-op
    await store.flushPersistence()
    let cleared = (try? await db.exclusions(forChannel: channel.id)) ?? ["x"]
    check(cleared.isEmpty, "exclude then clear leaves nothing behind")

    // Removing the channel drops its in-memory tombstones as the DB cascades.
    store.excludeVideo(victim)
    store.removeChannel(id: channel.id)
    check(store.excludedVideoIds[channel.id] == nil)
    await store.flushPersistence()
    let cascaded = (try? await db.allExclusions()) ?? [UUID(): ["db-read-failed"]]
    check(cascaded[channel.id] == nil)

    await db.close()
}

// Heal needs its own database so the interrupted rows exist BEFORE load().
@MainActor
func runLibraryStoreHealTests() async {
    let dir = lsoTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    suite("healInterruptedDownloads keeps progress and path (PS-23)")
    let seedDB = DatabaseService(
        path: dir.appendingPathComponent("library.sqlite").path,
        backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true)
    )
    let channel = Channel(displayName: "Heal", type: .custom, folderName: "heal")
    var interrupted = Video(channelId: channel.id, youtubeVideoId: "healAAAAAAA", title: "Mid flight",
                            localFilePath: "/lib/heal/healAAAAAAA-feedbeef.mp4",
                            downloadState: .downloading, downloadProgress: 0.45)
    interrupted.downloadError = "stale"
    let ready = Video(channelId: channel.id, youtubeVideoId: "healBBBBBBB", title: "Done",
                      localFilePath: "/lib/heal/b.mp4", downloadState: .ready, downloadProgress: 1)
    do {
        try await seedDB.open()
        try await seedDB.insertChannel(channel)
        try await seedDB.insertVideos([interrupted, ready])
    } catch { check(false, "seed: \(error)") }
    await seedDB.close()

    let db = DatabaseService(
        path: dir.appendingPathComponent("library.sqlite").path,
        backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true)
    )
    let suiteName = "lt.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let store = LibraryStore(database: db, userDefaults: defaults)
    await store.load()
    check(store.loadError == nil, "\(store.loadError ?? "")")

    let healed = store.videoById(interrupted.id)
    check(healed?.downloadState == .queued)
    checkEqual(healed?.downloadProgress ?? 0, 0.45, "progress kept")
    checkEqual(healed?.localFilePath ?? "", "/lib/heal/healAAAAAAA-feedbeef.mp4", "reserved path kept")
    check(healed?.downloadError == nil)
    check(store.videoById(ready.id)?.downloadState == .ready)

    await store.flushPersistence()
    let fromDB = (try? await db.fetchVideos(forChannelId: channel.id))?.first { $0.id == interrupted.id }
    check(fromDB?.downloadState == .queued, "persisted")
    checkEqual(fromDB?.downloadProgress ?? 0, 0.45)
    checkEqual(fromDB?.localFilePath ?? "", "/lib/heal/healAAAAAAA-feedbeef.mp4")
    await db.close()
}
