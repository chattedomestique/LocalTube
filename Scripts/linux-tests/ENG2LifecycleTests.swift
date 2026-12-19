import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// ENG2 package: lifecycle leftovers and library maintenance.
//  * UP-7 wiring: the roots handed to `ProcessReaper.sweepLegacyOrphans`
//    (`LibraryPaths.legacySweepRoots`) and the sweep through a fake process
//    list;
//  * SY-1 (second half): new uploads of an already-synced channel queue ahead
//    of the waiting backlog, a first sync does not;
//  * CG-6: `verify()` treats a ready file smaller than the media floor as
//    missing (re-queued, obeys the mass-missing hold, stub removed only when
//    it is re-downloaded);
//  * the thumbnail loop treats a deliberate stop as "later", not "failed";
//  * LC-10: the relocation reload waits for queued writes.
// Real temp SQLite databases and folders, no network, no yt-dlp.

private func eng2TempDir(_ tag: String) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lt-eng2-\(tag)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func eng2Write(_ path: String, _ bytes: Int) {
    try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    _ = FileManager.default.createFile(atPath: path, contents: Data(repeating: 0x41, count: bytes))
}

private func eng2Exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

private func eng2Id(_ i: Int) -> String { String(format: "id%09d", i) }          // 11 valid characters

private func eng2VideoPath(_ channel: Channel, root: String, _ i: Int) -> String {
    channel.videosPath(rootFolder: root) + "/\(eng2Id(i))-\(String(format: "%08X", i)).mp4"
}

private let eng2UTC: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

private final class ENG2Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ d: Date) { current = d }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
}

/// Fake `ps -A` listing for the legacy sweep.
private struct ENG2Lister: ProcessLister {
    var entries: [ProcessListEntry]?
    func list() -> [ProcessListEntry]? { entries }
}

/// Thread-safe call log for `@Sendable` closures.
private final class ENG2Log: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [String] = []
    private var _listing: [ChannelSyncEntry] = []
    var items: [String] { lock.lock(); defer { lock.unlock() }; return _items }
    func add(_ s: String) { lock.lock(); _items.append(s); lock.unlock() }
    var listing: [ChannelSyncEntry] {
        get { lock.lock(); defer { lock.unlock() }; return _listing }
        set { lock.lock(); _listing = newValue; lock.unlock() }
    }
}

/// An AppState on a temp library. `configured` gives it a gate with a clock at
/// noon and the default 23:00-04:00 window (closed), so nothing can start;
/// otherwise the gate stays unconfigured and fails closed.
@MainActor
private final class ENG2Fixture {
    let dir: URL
    let root: String
    let newRoot: String
    let db: DatabaseService
    let defaults: UserDefaults
    let suiteName: String
    let state: AppState
    let log = ENG2Log()

    init(configured: Bool) async {
        dir = eng2TempDir("fx")
        root = dir.appendingPathComponent("library").path
        newRoot = dir.appendingPathComponent("other-drive").path
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: newRoot, withIntermediateDirectories: true)
        db = DatabaseService(path: dir.appendingPathComponent("library.sqlite").path,
                             backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true))
        suiteName = "lt.test.eng2.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        if configured {
            let clock = ENG2Clock(eng2UTC.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12))!)
            let gate = DownloadGate(now: { clock.now }, calendar: { eng2UTC }, graceSeconds: 120, heartbeat: 60)
            state = AppState(library: LibraryStore(database: db, userDefaults: defaults), downloadGate: gate)
        } else {
            state = AppState(library: LibraryStore(database: db, userDefaults: defaults))
        }
        state.settings.downloadFolderPath = root
        state.setup()
        await state.library.load()
        if configured { state.downloadGate.configure(settings: state.settings) }
        let database = db
        state.maintenance.databaseProvider = { database }
        // Never write the real settings file from a test.
        state.maintenance.settingsSaver = { _ in }
        let log = self.log
        state.channelListFetcher = { _, _, _ in log.listing }
        state.bannerFetcher = { _, _, _ in nil }
    }

    func cleanup() async {
        state.downloadGate.playerDidDisappear()
        state.downloadService.suspendAll(reason: "test teardown")
        await state.library.flushPersistence()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }

    func addSource(_ name: String) -> Channel {
        let ch = Channel(displayName: name, type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa", folderName: name.lowercased())
        state.addChannel(ch)
        return ch
    }

    /// `count` ready videos with a file of `bytes` each, ids 1...count.
    @discardableResult
    func addReady(_ ch: Channel, count: Int, bytes: Int = 70_000, from first: Int = 1) -> [Video] {
        var out: [Video] = []
        for i in first..<(first + count) {
            let v = Video(id: UUID(uuidString: String(format: "%08X-0000-0000-0000-000000000001", i))!,
                          channelId: ch.id, youtubeVideoId: eng2Id(i), title: "v\(i)",
                          localFilePath: eng2VideoPath(ch, root: root, i),
                          thumbnailPath: ch.thumbnailsPath(rootFolder: root) + "/v\(i).jpg",
                          downloadState: .ready, downloadProgress: 1)
            state.addVideo(v)
            eng2Write(v.localFilePath, bytes)
            eng2Write(v.thumbnailPath, 200)
            out.append(v)
        }
        return out
    }

    func waitUntil(_ timeout: TimeInterval = 5, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return cond()
    }
}

private struct ENG2Item: Equatable {
    var id: Int
    var waiting: Bool
    var isNew: Bool
}

@MainActor
func runENG2LifecycleTests() async {
    typealias LM = LibraryMaintenanceService

    // ===== UP-7: roots for the legacy sweep ==============================================
    suite("ENG2 legacySweepRoots: current + known roots, stored and normalized spellings, no wildcards")
    checkEqual(LibraryPaths.legacySweepRoots(current: "/Volumes/Kids/LocalTube", known: ["/old/lib"]),
               ["/Volumes/Kids/LocalTube", "/old/lib"])
    checkEqual(LibraryPaths.legacySweepRoots(current: "/Volumes/Kids/LocalTube/", known: ["/Volumes/Kids/LocalTube", "/old/lib//"]),
               ["/Volumes/Kids/LocalTube", "/old/lib"], "trailing slashes trimmed, duplicates removed")
    checkEqual(LibraryPaths.legacySweepRoots(current: nil, known: []), [])
    checkEqual(LibraryPaths.legacySweepRoots(current: "", known: ["/", "", "relative/path", "  "]), [],
               "empty, root and relative entries would match everything or nothing")
    let dotted = LibraryPaths.legacySweepRoots(current: "/a/b/../c", known: [])
    check(dotted.contains("/a/b/../c") && dotted.contains("/a/c"), "the stored spelling and its normalized form: \(dotted)")
    checkEqual(LibraryPaths.legacySweepRoots(current: nil, known: ["/only/known"]), ["/only/known"])

    suite("ENG2 sweepLegacyOrphans: roots from settings find the old build's orphan, leave everything else")
    do {
        let roots = LibraryPaths.legacySweepRoots(current: "/Volumes/Kids/LocalTube", known: ["/Users/kid/Movies/LocalTube"])
        let entries = [
            // yt-dlp's ffmpeg merge left running by the old build, in the OLD library root
            ProcessListEntry(pid: 4001, ppid: 1, command: "/opt/homebrew/bin/ffmpeg -i /Users/kid/Movies/LocalTube/Chan/Videos/a-ABCD1234.f137.mp4 -c copy /Users/kid/Movies/LocalTube/Chan/Videos/a-ABCD1234.temp.mp4"),
            // a download in the current root whose app died
            ProcessListEntry(pid: 4002, ppid: 1, command: "/opt/homebrew/bin/yt-dlp -o /Volumes/Kids/LocalTube/Chan/Videos/b-EEEE0001.%(ext)s https://www.youtube.com/watch?v=aaaaaaaaaaa"),
            // someone else's yt-dlp elsewhere on the disk
            ProcessListEntry(pid: 4003, ppid: 1, command: "/opt/homebrew/bin/yt-dlp -o /Users/other/Downloads/x.mp4 https://example.invalid"),
            // still has a living parent: not an orphan
            ProcessListEntry(pid: 4004, ppid: 777, command: "/opt/homebrew/bin/yt-dlp -o /Volumes/Kids/LocalTube/Chan/Videos/c-EEEE0002.mp4 https://example.invalid"),
            // ffprobe only reads: never matched
            ProcessListEntry(pid: 4005, ppid: 1, command: "/opt/homebrew/bin/ffprobe /Volumes/Kids/LocalTube/Chan/Videos/d.mp4"),
        ]
        final class Killed: @unchecked Sendable { var pids: [pid_t] = [] }
        let killed = Killed()
        let stopped = ProcessReaper.sweepLegacyOrphans(libraryRoots: roots, lister: ENG2Lister(entries: entries),
                                                       terminate: { killed.pids.append($0) })
        checkEqual(stopped, [4001, 4002])
        checkEqual(killed.pids, [4001, 4002])
        checkEqual(ProcessReaper.sweepLegacyOrphans(libraryRoots: [], lister: ENG2Lister(entries: entries), terminate: { _ in }), [],
                   "no root, no sweep")
        checkEqual(ProcessReaper.sweepLegacyOrphans(libraryRoots: roots, lister: ENG2Lister(entries: nil), terminate: { _ in }), [],
                   "an unreadable process list stops nothing")
    }

    // ===== SY-1: new uploads ahead of the backlog (pure) =================================
    suite("ENG2 promotingNewUploads: new items take the first waiting slots, the rest keeps its order")
    do {
        func order(_ items: [ENG2Item]) -> [Int] {
            AutoCheckPolicy.promotingNewUploads(items, isWaiting: { $0.waiting }, isNew: { $0.isNew }).map { $0.id }
        }
        // 1 running, 2-4 old backlog, 5-6 new, 7 finished
        let items = [ENG2Item(id: 1, waiting: false, isNew: false),
                     ENG2Item(id: 2, waiting: true, isNew: false), ENG2Item(id: 3, waiting: true, isNew: false),
                     ENG2Item(id: 4, waiting: true, isNew: false),
                     ENG2Item(id: 5, waiting: true, isNew: true), ENG2Item(id: 6, waiting: true, isNew: true),
                     ENG2Item(id: 7, waiting: false, isNew: false)]
        checkEqual(order(items), [1, 5, 6, 2, 3, 4, 7], "new ahead of the backlog, running and finished stay put")
        checkEqual(order(items.map { var i = $0; i.isNew = false; return i }), [1, 2, 3, 4, 5, 6, 7], "no new items: unchanged")
        checkEqual(order(items.map { var i = $0; i.isNew = i.waiting; return i }), [1, 2, 3, 4, 5, 6, 7], "all waiting are new: unchanged")
        // A new item that already runs is not a waiting slot and is not moved.
        var running = items
        running[0].isNew = true
        checkEqual(order(running), [1, 5, 6, 2, 3, 4, 7])
        checkEqual(order([]), [])
        checkEqual(order([ENG2Item(id: 9, waiting: true, isNew: true)]), [9])
    }

    // ===== SY-1: through AppState.syncChannel ============================================
    suite("ENG2 syncChannel: uploads of an already-synced channel queue ahead of the backlog; a first sync does not")
    do {
        let fx = await ENG2Fixture(configured: true)
        let state = fx.state
        // An older backlog waiting for the window (channel B).
        let backlogChannel = Channel(displayName: "Backlog", type: .custom, folderName: "backlog")
        state.addChannel(backlogChannel)
        var backlog: [Video] = []
        for i in 50..<53 {
            let v = Video(channelId: backlogChannel.id, youtubeVideoId: eng2Id(i), title: "old\(i)",
                          localFilePath: "", downloadState: .queued)
            state.addVideo(v)
            backlog.append(v)
        }
        await state.downloadService.enqueue(videos: backlog, channel: backlogChannel)
        let backlogIds = backlog.map { $0.id }
        checkEqual(state.downloadQueue.map { $0.videoId }, backlogIds, "three old videos wait")
        check(state.downloadQueue.allSatisfy { $0.state == .waiting }, "the gate is closed: nothing started")

        // Channel A was synced before: it has a video already.
        let chA = fx.addSource("Alpha")
        fx.addReady(chA, count: 1)                                    // id 1 exists
        fx.log.listing = [ChannelSyncEntry(videoId: eng2Id(3), title: "Newest", durationSeconds: 100),
                          ChannelSyncEntry(videoId: eng2Id(2), title: "Newer", durationSeconds: 100),
                          ChannelSyncEntry(videoId: eng2Id(1), title: "Known", durationSeconds: 100)]
        await state.syncChannel(chA)
        let newIds = state.videosForChannel(chA.id).filter { $0.youtubeVideoId != eng2Id(1) }
            .sorted { $0.youtubeVideoId > $1.youtubeVideoId }.map { $0.id }       // id...3 then id...2, as listed
        checkEqual(newIds.count, 2, "two new uploads were found")
        let queueIds = state.downloadQueue.map { $0.videoId }
        checkEqual(Array(queueIds.prefix(2)), newIds, "the new uploads are first, in listing order: \(queueIds)")
        checkEqual(Array(queueIds.suffix(3)), backlogIds, "the old backlog follows, order kept")
        checkEqual(queueIds.count, 5)

        // A brand-new channel (first sync) is the whole catalogue: it joins the back.
        let chC = fx.addSource("Charlie")
        fx.log.listing = [ChannelSyncEntry(videoId: eng2Id(70), title: "Catalogue 1", durationSeconds: 100),
                          ChannelSyncEntry(videoId: eng2Id(71), title: "Catalogue 2", durationSeconds: 100)]
        await state.syncChannel(chC)
        let after = state.downloadQueue.map { $0.videoId }
        let catalogue = Set(state.videosForChannel(chC.id).map { $0.id })
        checkEqual(after.count, 7)
        checkEqual(Array(after.prefix(5)), queueIds, "nothing was moved ahead of what was already waiting")
        checkEqual(Set(after.suffix(2)), catalogue, "the first listing is appended")

        // Items that already run keep their place: promote with a running item first.
        state.downloadQueue.first?.state = .active
        let runningId = state.downloadQueue.first?.videoId
        state.promoteNewUploads(Set(backlogIds))
        checkEqual(state.downloadQueue.first?.videoId, runningId, "a running item is never displaced")
        checkEqual(Array(state.downloadQueue.map { $0.videoId }.dropFirst().prefix(3)), backlogIds,
                   "the promoted ids take the first waiting slots")
        state.downloadQueue.first?.state = .waiting
        await fx.cleanup()
    }

    // ===== CG-6: stubs are missing =======================================================
    suite("ENG2 CG-6 pure floor: below the engine's absolute minimum is not media, a small real clip is")
    check(LM.isTooSmallToBeMedia(bytes: 0))
    check(LM.isTooSmallToBeMedia(bytes: MediaValidator.absoluteMinimumBytes - 1))
    check(!LM.isTooSmallToBeMedia(bytes: MediaValidator.absoluteMinimumBytes))
    check(!LM.isTooSmallToBeMedia(bytes: 20_000), "a short clip under 64 KB is legitimate and stays ready")
    check(!LM.isTooSmallToBeMedia(bytes: MediaValidator.minimumBytes))

    suite("ENG2 CG-6 verify: a 0-byte ready file is re-queued and its stub removed; healthy files are not touched")
    do {
        let fx = await ENG2Fixture(configured: false)
        let state = fx.state
        let ch = fx.addSource("Src")
        let vids = fx.addReady(ch, count: 12)
        let stub = vids[3]
        eng2Write(stub.localFilePath, 0)                                // a leftover of a crash / full disk
        let almost = vids[4]
        eng2Write(almost.localFilePath, Int(MediaValidator.absoluteMinimumBytes) - 1)
        let edge = vids[5]
        eng2Write(edge.localFilePath, Int(MediaValidator.absoluteMinimumBytes))   // exactly the floor: kept
        let shortClip = vids[6]
        eng2Write(shortClip.localFilePath, 20_000)                      // short real clip: kept
        let result = await state.maintenance.verify(requeueMissing: true)
        checkEqual(result.missingFiles, 2, "the 0-byte file and the one byte below the floor")
        checkEqual(result.damagedFiles, 2)
        checkEqual(result.requeued, 2)
        check(!result.requeueHeld)
        checkEqual(result.orphanFiles, 0, "a stub is referenced, never reported as an orphan")
        checkEqual(result.bridgePayload()["damagedFiles"] as? Int, 2)
        checkEqual(state.videoById(stub.id)?.downloadState, .queued, "re-queued like a vanished file")
        checkEqual(state.videoById(almost.id)?.downloadState, .queued)
        for v in [edge, shortClip] + vids.filter({ ![stub.id, almost.id, edge.id, shortClip.id].contains($0.id) }) {
            checkEqual(state.videoById(v.id)?.downloadState, .ready, "\(v.title) untouched")
        }
        check(!eng2Exists(stub.localFilePath) && !eng2Exists(almost.localFilePath), "the stubs were removed before the re-download")
        check(eng2Exists(edge.localFilePath) && eng2Exists(shortClip.localFilePath), "real files stay")
        checkEqual(state.downloadQueue.filter { $0.isLive }.count, 2, "two downloads queued")
        await fx.cleanup()
    }

    suite("ENG2 CG-6 verify: a mass of tiny files trips the hold, nothing is re-downloaded or deleted")
    do {
        let fx = await ENG2Fixture(configured: false)
        let state = fx.state
        let ch = fx.addSource("Src")
        let vids = fx.addReady(ch, count: 20)
        for v in vids.prefix(8) { eng2Write(v.localFilePath, 0) }       // 8 of 20 > max(5, 25 %)
        let result = await state.maintenance.verify(requeueMissing: true)
        checkEqual(result.missingFiles, 8)
        checkEqual(result.damagedFiles, 8)
        check(result.requeueHeld, "implausible: the volume is more likely the problem than 8 broken files")
        checkEqual(result.requeued, 0)
        check(state.missingRequeueHeld, "the sync path holds too")
        check(vids.allSatisfy { state.videoById($0.id)?.downloadState == .ready }, "no video changed state")
        check(vids.prefix(8).allSatisfy { eng2Exists($0.localFilePath) }, "no file was removed under a hold")
        check(state.downloadQueue.isEmpty)
        check(result.errors.contains(LM.massMissingMessage(missing: 8)), "\(result.errors)")
        await fx.cleanup()
    }

    suite("ENG2 CG-6 verify: requeueMissing == false parks a stub with its own wording and keeps the file")
    do {
        let fx = await ENG2Fixture(configured: false)
        let state = fx.state
        let ch = fx.addSource("Src")
        let vids = fx.addReady(ch, count: 10)
        eng2Write(vids[0].localFilePath, 0)
        try? FileManager.default.removeItem(atPath: vids[1].localFilePath)           // one truly missing
        let result = await state.maintenance.verify(requeueMissing: false)
        checkEqual(result.missingFiles, 2)
        checkEqual(result.damagedFiles, 1)
        checkEqual(result.requeued, 0)
        checkEqual(state.videoById(vids[0].id)?.downloadState, .error)
        checkEqual(state.videoById(vids[0].id)?.downloadError ?? "", "Video file in the library folder is damaged.")
        checkEqual(state.videoById(vids[1].id)?.downloadError ?? "", "Video file is missing from the library folder.")
        check(eng2Exists(vids[0].localFilePath), "nothing is deleted when nothing is re-downloaded")
        await state.library.flushPersistence()
        await fx.cleanup()
    }

    suite("ENG2 CG-6 verify: a symlink to a real file is not a stub (lstat size is the link text)")
    do {
        let fx = await ENG2Fixture(configured: false)
        let state = fx.state
        let ch = fx.addSource("Src")
        let vids = fx.addReady(ch, count: 3)
        let target = fx.dir.path + "/elsewhere/real.mp4"
        eng2Write(target, 70_000)
        try? FileManager.default.removeItem(atPath: vids[0].localFilePath)
        try? FileManager.default.createSymbolicLink(atPath: vids[0].localFilePath, withDestinationPath: target)
        let result = await state.maintenance.verify(requeueMissing: true)
        checkEqual(result.missingFiles, 0)
        checkEqual(result.damagedFiles, 0)
        checkEqual(state.videoById(vids[0].id)?.downloadState, .ready)
        check(eng2Exists(target))
        await fx.cleanup()
    }

    // ===== thumbnail loop: a deliberate stop is "later", not "failed" ====================
    suite("ENG2 thumbnails: ShellError.cancelled keeps the item and the rest for later; other errors skip only that item")
    do {
        let fx = await ENG2Fixture(configured: false)
        let state = fx.state
        let ch = fx.addSource("Src")
        let vids = fx.addReady(ch, count: 3)
        // No thumbnails on disk: all three need one.
        for v in vids { try? FileManager.default.removeItem(atPath: v.thumbnailPath) }
        let log = fx.log
        // 1st succeeds, 2nd is stopped on purpose, 3rd would succeed.
        state.maintenance.thumbnailExtractor = { _, dest, _ in
            log.add(dest)
            if log.items.count == 2 { throw ShellError.cancelled }
            eng2Write(dest, 300)
        }
        let result = await state.maintenance.verify(requeueMissing: true)
        checkEqual(result.thumbnailsQueuedForRegeneration, 3)
        let parked = await fx.waitUntil { state.maintenance.hasDeferredWork }
        check(parked, "the interrupted loop kept its work")
        checkEqual(log.items.count, 2, "it stopped at the interrupted item; the third was not attempted")
        let withThumb = vids.filter { state.videoById($0.id)?.thumbnailPath.hasSuffix(".jpg") == true
            && eng2Exists(ThumbnailService.thumbnailPath(for: $0, channel: ch, rootFolder: fx.root)) }
        checkEqual(withThumb.count, 1, "only the first thumbnail was produced")

        // Back to idle: the deferred items (the interrupted one + the third) run now.
        state.maintenance.thumbnailExtractor = { _, dest, _ in
            log.add(dest)
            eng2Write(dest, 300)
        }
        state.maintenance.resumeDeferredWork()
        let done = await fx.waitUntil { !state.maintenance.hasDeferredWork && log.items.count >= 4 }
        check(done, "resumed: \(log.items.count) extractions")
        let allDone = await fx.waitUntil {
            vids.allSatisfy { eng2Exists(ThumbnailService.thumbnailPath(for: $0, channel: ch, rootFolder: fx.root)) }
        }
        check(allDone, "every video has its thumbnail after the resume")
        checkEqual(log.items.count, 4, "the interrupted item was retried once, the finished one not again")
        await state.library.flushPersistence()

        // A real failure of one item does not stop the others and is not deferred.
        for v in vids { try? FileManager.default.removeItem(atPath: ThumbnailService.thumbnailPath(for: v, channel: ch, rootFolder: fx.root)) }
        let log2 = ENG2Log()
        state.maintenance.thumbnailExtractor = { _, dest, _ in
            log2.add(dest)
            if log2.items.count == 1 { throw ShellError.nonZeroExit(1, "bad frame") }
            eng2Write(dest, 300)
        }
        _ = await state.maintenance.verify(requeueMissing: true)
        let ran = await fx.waitUntil { log2.items.count >= 3 }
        check(ran, "all three were attempted")
        check(!state.maintenance.hasDeferredWork, "a failed thumbnail is not 'later'")
        await state.library.flushPersistence()
        await fx.cleanup()
    }

    // ===== LC-10: relocation reload waits for queued writes ==============================
    suite("ENG2 relocate: queued database writes are committed before the reload overwrites memory")
    do {
        let fx = await ENG2Fixture(configured: true)
        let state = fx.state
        let ch = fx.addSource("Src")
        let vids = fx.addReady(ch, count: 1)
        await state.library.flushPersistence()
        // A slow write holds the ordered queue; the "queued" write behind it is
        // still pending when relocate() reloads.
        state.library.persistOrdered("eng2 slow write") { _ in try await Task.sleep(nanoseconds: 400_000_000) }
        check(state.library.persistDownloadQueued(id: vids[0].id, keepProgress: false))
        checkEqual(state.videoById(vids[0].id)?.downloadState, .queued)
        let result = await state.maintenance.relocate(to: fx.newRoot, mode: .switchOnly)
        check(result.ok, result.message)
        checkEqual(state.videoById(vids[0].id)?.downloadState, .queued, "the reload did not bring back the stale 'ready' row")
        await state.library.flushPersistence()
        let stored = (try? await fx.db.fetchVideos(forChannelId: ch.id))?.first
        checkEqual(stored?.downloadState, .queued, "and the database agrees")
        await fx.cleanup()
    }
}
