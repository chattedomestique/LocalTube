import Foundation

// Column-scoped download writes, bulk insert atomicity, channel exclusions
// and Video Codable compatibility, against a real temp SQLite file.

private func dstTempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lt-dbdl-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func dstOpen(_ dir: URL) async -> DatabaseService {
    let db = DatabaseService(
        path: dir.appendingPathComponent("library.sqlite").path,
        backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true)
    )
    do { try await db.open() } catch { check(false, "open failed: \(error)") }
    return db
}

private func dstChannel(_ db: DatabaseService, folder: String = "chan") async -> UUID {
    let id = UUID()
    do { try await db.insertChannel(Channel(id: id, displayName: folder, type: .custom, folderName: folder)) }
    catch { check(false, "insertChannel failed: \(error)") }
    return id
}

private func dstVideo(_ channel: UUID, _ ytId: String, state: DownloadState = .queued, sort: Int = 0) -> Video {
    Video(channelId: channel, youtubeVideoId: ytId, title: "Video \(ytId)", downloadState: state, sortOrder: sort)
}

private func dstOne(_ db: DatabaseService, _ channel: UUID, _ id: UUID) async -> Video? {
    (try? await db.fetchVideos(forChannelId: channel))?.first { $0.id == id }
}

/// Runs `op` and reports the DatabaseError it threw (nil if it did not throw).
private func dstThrown(_ op: () async throws -> Void) async -> DatabaseError? {
    do { try await op(); return nil } catch let e as DatabaseError { return e } catch { return nil }
}

private func dstIsZeroRows(_ e: DatabaseError?) -> Bool {
    if case .unexpectedRowCount(_, _, let expected, let actual)? = e { return expected == 1 && actual == 0 }
    return false
}

func runDatabaseDownloadStateTests() async {
    let dir = dstTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = await dstOpen(dir)
    let ch = await dstChannel(db)

    // ---- round trip of the new Video fields ----------------------------------
    suite("insertVideo/updateVideo/fetch carry the retry fields")
    do {
        let last = Date(timeIntervalSince1970: 1_800_000_000.5)
        let next = Date(timeIntervalSince1970: 1_800_003_600.25)
        var v = dstVideo(ch, "rtripAAAAAA", state: .error)
        v.downloadError = "HTTP Error 503"
        v.attemptCount = 3
        v.lastAttemptAt = last
        v.nextAttemptAt = next
        v.downloadErrorKind = "transient"
        try await db.insertVideo(v)
        var got = await dstOne(db, ch, v.id)
        checkEqual(got?.attemptCount ?? -1, 3)
        checkEqual(got?.lastAttemptAt?.timeIntervalSince1970 ?? 0, last.timeIntervalSince1970)
        checkEqual(got?.nextAttemptAt?.timeIntervalSince1970 ?? 0, next.timeIntervalSince1970)
        checkEqual(got?.downloadErrorKind ?? "", "transient")

        v.attemptCount = 0
        v.nextAttemptAt = nil
        v.downloadErrorKind = nil
        v.downloadState = .queued
        try await db.updateVideo(v)
        got = await dstOne(db, ch, v.id)
        checkEqual(got?.attemptCount ?? -1, 0)
        check(got?.nextAttemptAt == nil)
        check(got?.downloadErrorKind == nil)
        checkEqual(got?.lastAttemptAt?.timeIntervalSince1970 ?? 0, last.timeIntervalSince1970)
    } catch { check(false, "round trip: \(error)") }

    // ---- markDownloadStarted ---------------------------------------------------
    suite("markDownloadStarted persists the reserved path, keeps everything else")
    do {
        var v = dstVideo(ch, "startAAAAAA", sort: 7)
        v.downloadProgress = 0.3
        v.resumePositionSeconds = 42
        v.thumbnailVersion = 5
        v.attemptCount = 2
        try await db.insertVideo(v)
        try await db.markDownloadStarted(id: v.id, reservedPath: "/lib/x/startAAAAAA-1234abcd.mp4", title: nil)
        var got = await dstOne(db, ch, v.id)
        check(got?.downloadState == .downloading)
        checkEqual(got?.localFilePath ?? "", "/lib/x/startAAAAAA-1234abcd.mp4")
        checkEqual(got?.title ?? "", "Video startAAAAAA", "nil title keeps the stored title")
        checkEqual(got?.downloadProgress ?? 0, 0.3, "progress kept so a paused download resumes where it was")
        checkEqual(got?.sortOrder ?? -1, 7)
        checkEqual(got?.resumePositionSeconds ?? 0, 42)
        checkEqual(got?.thumbnailVersion ?? -1, 5)
        checkEqual(got?.attemptCount ?? -1, 2, "attempt_count is the failure path's to change")
        try await db.markDownloadStarted(id: v.id, reservedPath: "/lib/x/startAAAAAA-1234abcd.mp4", title: "Real Title")
        got = await dstOne(db, ch, v.id)
        checkEqual(got?.title ?? "", "Real Title")
    } catch { check(false, "markDownloadStarted: \(error)") }

    // ---- markQueued ------------------------------------------------------------
    suite("markQueued keeps or resets progress and clears failure info")
    do {
        var v = dstVideo(ch, "queueAAAAAA", state: .downloading)
        v.localFilePath = "/lib/x/queueAAAAAA-aaaa1111.mp4"
        v.downloadProgress = 0.62
        v.downloadError = "stale"
        v.downloadErrorKind = "transient"
        v.attemptCount = 1
        v.nextAttemptAt = Date(timeIntervalSince1970: 2_000_000_000)
        try await db.insertVideo(v)
        try await db.markQueued(id: v.id, keepProgress: true)
        var got = await dstOne(db, ch, v.id)
        check(got?.downloadState == .queued)
        checkEqual(got?.downloadProgress ?? 0, 0.62)
        checkEqual(got?.localFilePath ?? "", "/lib/x/queueAAAAAA-aaaa1111.mp4", "reserved path survives a pause")
        check(got?.downloadError == nil)
        check(got?.downloadErrorKind == nil)
        check(got?.nextAttemptAt == nil)
        checkEqual(got?.attemptCount ?? -1, 1, "attempt_count survives so backoff keeps its history")
        try await db.markQueued(id: v.id, keepProgress: false)
        got = await dstOne(db, ch, v.id)
        checkEqual(got?.downloadProgress ?? -1, 0)
    } catch { check(false, "markQueued: \(error)") }

    // ---- finalizeDownload (and PS-05: no stale-snapshot revert) ------------------
    suite("finalizeDownload is column-scoped (PS-05)")
    do {
        let v = dstVideo(ch, "finalAAAAAA", state: .downloading, sort: 1)
        try await db.insertVideo(v)
        // A drag-reorder and a resume-position save land while the download runs.
        var edited = v
        edited.sortOrder = 9
        try await db.updateVideo(edited)
        try await db.updateResumePosition(videoId: v.id, seconds: 77)
        try await db.markFailed(id: v.id, kind: "transient", message: "x", attemptCount: 2,
                                lastAttemptAt: Date(), nextAttemptAt: Date())
        let finishedAt = Date(timeIntervalSince1970: 1_800_000_123)
        try await db.finalizeDownload(id: v.id, path: "/lib/x/finalAAAAAA-bbbb2222.mp4",
                                      thumbnailPath: "/lib/x/finalAAAAAA.jpg", duration: 123.5, thumbnailVersion: 4,
                                      downloadedAt: finishedAt)
        let got = await dstOne(db, ch, v.id)
        checkEqual(got?.downloadedAt.timeIntervalSince1970 ?? 0, 1_800_000_123,
                   "the finish time is persisted, not the queue time")
        check(got?.downloadState == .ready)
        checkEqual(got?.downloadProgress ?? 0, 1.0)
        checkEqual(got?.localFilePath ?? "", "/lib/x/finalAAAAAA-bbbb2222.mp4")
        checkEqual(got?.thumbnailPath ?? "", "/lib/x/finalAAAAAA.jpg")
        checkEqual(got?.durationSeconds ?? 0, 123.5)
        checkEqual(got?.thumbnailVersion ?? -1, 4)
        checkEqual(got?.sortOrder ?? -1, 9, "concurrent reorder must survive the completion write")
        checkEqual(got?.resumePositionSeconds ?? 0, 77, "resume position must survive")
        check(got?.downloadError == nil)
        check(got?.downloadErrorKind == nil)
        checkEqual(got?.attemptCount ?? -1, 0, "success resets the retry counter")
        check(got?.nextAttemptAt == nil)
        check(got?.isPlayable == true)
    } catch { check(false, "finalizeDownload: \(error)") }

    // ---- markFailed ---------------------------------------------------------------
    suite("markFailed stores kind, counters and schedule")
    do {
        var v = dstVideo(ch, "failedAAAAA", state: .downloading)
        v.localFilePath = "/lib/x/failedAAAAA-cccc3333.mp4"
        v.downloadProgress = 0.5
        try await db.insertVideo(v)
        let last = Date(timeIntervalSince1970: 1_900_000_000.125)
        let next = Date(timeIntervalSince1970: 1_900_001_000.5)
        try await db.markFailed(id: v.id, kind: "rateLimited", message: "HTTP Error 429",
                                attemptCount: 4, lastAttemptAt: last, nextAttemptAt: next)
        var got = await dstOne(db, ch, v.id)
        check(got?.downloadState == .error)
        checkEqual(got?.downloadError ?? "", "HTTP Error 429")
        checkEqual(got?.downloadErrorKind ?? "", "rateLimited")
        checkEqual(got?.attemptCount ?? -1, 4)
        checkEqual(got?.lastAttemptAt?.timeIntervalSince1970 ?? 0, last.timeIntervalSince1970)
        checkEqual(got?.nextAttemptAt?.timeIntervalSince1970 ?? 0, next.timeIntervalSince1970)
        checkEqual(got?.localFilePath ?? "", "/lib/x/failedAAAAA-cccc3333.mp4", "path kept for resume/adoption")
        checkEqual(got?.downloadProgress ?? 0, 0.5)
        // Parked: nil kind + nil next is representable.
        try await db.markFailed(id: v.id, kind: nil, message: "legacy", attemptCount: 5, lastAttemptAt: nil, nextAttemptAt: nil)
        got = await dstOne(db, ch, v.id)
        check(got?.downloadErrorKind == nil)
        check(got?.nextAttemptAt == nil)
        check(got?.lastAttemptAt == nil)
    } catch { check(false, "markFailed: \(error)") }

    // ---- 0 rows changed -> descriptive error ----------------------------------------
    suite("column-scoped writes throw when no row matches")
    do {
        let ghost = UUID()
        let e1 = await dstThrown { try await db.markDownloadStarted(id: ghost, reservedPath: "/x", title: nil) }
        let e2 = await dstThrown { try await db.markQueued(id: ghost, keepProgress: true) }
        let e3 = await dstThrown { try await db.finalizeDownload(id: ghost, path: "/x", thumbnailPath: "", duration: 1, thumbnailVersion: 0) }
        let e4 = await dstThrown { try await db.markFailed(id: ghost, kind: "transient", message: "m", attemptCount: 1, lastAttemptAt: nil, nextAttemptAt: nil) }
        check(dstIsZeroRows(e1), "markDownloadStarted 0 rows: \(String(describing: e1))")
        check(dstIsZeroRows(e2), "markQueued 0 rows: \(String(describing: e2))")
        check(dstIsZeroRows(e3), "finalizeDownload 0 rows: \(String(describing: e3))")
        check(dstIsZeroRows(e4), "markFailed 0 rows: \(String(describing: e4))")
        let text = e3?.errorDescription ?? ""
        check(text.contains("finalizeDownload") && text.contains(ghost.uuidString) && text.contains("0"),
              "error should name the operation, the id and the count: \(text)")
    }

    // ---- insertVideos ------------------------------------------------------------------
    suite("insertVideos is one transaction")
    do {
        let batch = (0..<50).map { dstVideo(ch, String(format: "bulk%07d", $0), sort: $0) }
        try await db.insertVideos(batch)
        let all = try await db.fetchVideos(forChannelId: ch)
        checkEqual(all.filter { $0.youtubeVideoId.hasPrefix("bulk") }.count, 50)
        try await db.insertVideos([])   // empty is a no-op
        check(true)

        // Atomicity: the last row duplicates an existing primary key.
        let before = try await db.fetchVideos(forChannelId: ch).count
        var poisoned = (0..<10).map { dstVideo(ch, String(format: "pois%07d", $0)) }
        poisoned.append(batch[0])
        var threw = false
        do { try await db.insertVideos(poisoned) } catch { threw = true }
        check(threw, "duplicate id must fail the batch")
        let after = try await db.fetchVideos(forChannelId: ch)
        checkEqual(after.count, before, "nothing from the failed batch may remain")
        check(!after.contains { $0.youtubeVideoId.hasPrefix("pois") })

        // FK failure mid-batch (video for a channel that does not exist) rolls back too.
        var fk = (0..<5).map { dstVideo(ch, String(format: "fkok%07d", $0)) }
        fk.insert(dstVideo(UUID(), "fkbad000000"), at: 3)
        var threw2 = false
        do { try await db.insertVideos(fk) } catch { threw2 = true }
        check(threw2)
        let afterFK = try await db.fetchVideos(forChannelId: ch)
        check(!afterFK.contains { $0.youtubeVideoId.hasPrefix("fkok") })

        // The service is still usable (no dangling transaction).
        try await db.insertVideo(dstVideo(ch, "afterRoll01"))
        check(true)
    } catch { check(false, "insertVideos: \(error)") }

    // ---- exclusions ------------------------------------------------------------------------
    suite("channel exclusions: add / remove / query / cascade")
    do {
        let a = await dstChannel(db, folder: "excl-a")
        let b = await dstChannel(db, folder: "excl-b")
        let empty0 = try await db.exclusions(forChannel: a)
        check(empty0.isEmpty)
        try await db.addExclusion(channelId: a, youtubeVideoId: "exclAAAAAA1")
        try await db.addExclusion(channelId: a, youtubeVideoId: "exclAAAAAA2")
        try await db.addExclusion(channelId: a, youtubeVideoId: "exclAAAAAA1")   // idempotent
        try await db.addExclusion(channelId: b, youtubeVideoId: "exclAAAAAA1")   // same id, other channel
        let forA = try await db.exclusions(forChannel: a)
        checkEqual(forA, ["exclAAAAAA1", "exclAAAAAA2"])
        let forB = try await db.exclusions(forChannel: b)
        checkEqual(forB, ["exclAAAAAA1"])
        let all = try await db.allExclusions()
        checkEqual(all[a] ?? [], ["exclAAAAAA1", "exclAAAAAA2"])
        checkEqual(all[b] ?? [], ["exclAAAAAA1"])

        try await db.removeExclusion(channelId: a, youtubeVideoId: "exclAAAAAA1")
        let afterRemove = try await db.exclusions(forChannel: a)
        checkEqual(afterRemove, ["exclAAAAAA2"])
        try await db.removeExclusion(channelId: a, youtubeVideoId: "neverThere1")   // no-op, no throw
        check(true)

        // FK: an exclusion for a channel that does not exist is rejected.
        var threw = false
        do { try await db.addExclusion(channelId: UUID(), youtubeVideoId: "orphanAAAA1") } catch { threw = true }
        check(threw, "exclusion needs an existing channel")

        // Cascade: deleting the channel removes its tombstones, not another channel's.
        try await db.deleteChannel(id: a)
        let goneA = try await db.exclusions(forChannel: a)
        check(goneA.isEmpty, "ON DELETE CASCADE")
        let stillB = try await db.exclusions(forChannel: b)
        checkEqual(stillB, ["exclAAAAAA1"])
        let allAfter = try await db.allExclusions()
        check(allAfter[a] == nil)
    } catch { check(false, "exclusions: \(error)") }

    // ---- Video Codable --------------------------------------------------------------------
    suite("Video Codable decodes data from before the retry fields existed")
    do {
        var v = dstVideo(ch, "codecAAAAAA", state: .error)
        v.attemptCount = 2
        v.downloadErrorKind = "transient"
        v.nextAttemptAt = Date(timeIntervalSince1970: 1_900_000_000)
        let data = try JSONEncoder().encode(v)
        let round = try JSONDecoder().decode(Video.self, from: data)
        check(round == v, "full round trip")

        guard var obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            check(false, "encoded video is not a JSON object"); return
        }
        for key in ["attemptCount", "lastAttemptAt", "nextAttemptAt", "downloadErrorKind"] { obj.removeValue(forKey: key) }
        let legacy = try JSONSerialization.data(withJSONObject: obj)
        let old = try JSONDecoder().decode(Video.self, from: legacy)
        checkEqual(old.attemptCount, 0)
        check(old.nextAttemptAt == nil && old.lastAttemptAt == nil && old.downloadErrorKind == nil)
        checkEqual(old.youtubeVideoId, "codecAAAAAA")
    } catch { check(false, "codable: \(error)") }

    await db.close()
}
