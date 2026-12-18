import Foundation

// Channel sync, requeue and deferral (PLAN W5b: PS-03/08/12/18/19, D10, L11,
// L12, L15, AC-1). Pure parts (listing parser, SyncPlanner, resolver
// guards) are table tests; the AppState-level scenarios run against a real
// temp-SQLite LibraryStore with a fake yt-dlp listing (`channelListFetcher`)
// and an injected gate clock. Nothing here spawns yt-dlp or touches
// DatabaseService.shared; the gate is configured with the default 23:00-04:00
// window and a clock at noon, so no download can ever start.

private func assTempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lt-ass-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private final class ASSClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ d: Date) { current = d }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ s: TimeInterval) { lock.lock(); current = current.addingTimeInterval(s); lock.unlock() }
}

private let assUTC: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

/// Counts calls made from `@Sendable` closures.
private final class ASSCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var _timeouts: [TimeInterval] = []
    private var _banner = 0
    private var _listing: [ChannelSyncEntry] = []
    private var _fail = false
    var listing: [ChannelSyncEntry] {
        get { lock.lock(); defer { lock.unlock() }; return _listing }
        set { lock.lock(); _listing = newValue; lock.unlock() }
    }
    var failListing: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _fail }
        set { lock.lock(); _fail = newValue; lock.unlock() }
    }
    var timeouts: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return _timeouts }
    var count: Int { timeouts.count }
    var banner: Int { lock.lock(); defer { lock.unlock() }; return _banner }
    func listed(timeout: TimeInterval) { lock.lock(); _timeouts.append(timeout); lock.unlock() }
    func bannerFetched() { lock.lock(); _banner += 1; lock.unlock() }
}

private func assId(_ i: Int) -> String { String(format: "id%09d", i) }   // 11 valid characters

private func assEntry(_ i: Int, title: String? = nil, duration: Double? = 120) -> ChannelSyncEntry {
    ChannelSyncEntry(videoId: assId(i), title: title ?? "Video number \(i)", durationSeconds: duration)
}

@MainActor
private final class ASSFixture {
    let dir: URL
    let root: String
    let db: DatabaseService
    let defaults: UserDefaults
    let suiteName: String
    let clock = ASSClock(assUTC.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12))!)
    let appState: AppState
    let calls = ASSCalls()
    var listing: [ChannelSyncEntry] { get { calls.listing } set { calls.listing = newValue } }
    var failListing: Bool { get { calls.failListing } set { calls.failListing = newValue } }

    var gate: DownloadGate { appState.downloadGate }

    init() async {
        dir = assTempDir()
        root = dir.appendingPathComponent("library").path
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        db = DatabaseService(path: dir.appendingPathComponent("library.sqlite").path,
                             backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true))
        suiteName = "lt.test.ass.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let c = clock
        let gate = DownloadGate(now: { c.now }, calendar: { assUTC }, graceSeconds: 120, heartbeat: 60)
        appState = AppState(library: LibraryStore(database: db, userDefaults: defaults), downloadGate: gate)
        appState.settings.downloadFolderPath = root
        appState.setup()
        await appState.library.load()
        gate.configure(settings: appState.settings)        // noon + 23-04 window => closed
        installFetchers()
    }

    private func installFetchers() {
        let calls = self.calls
        appState.channelListFetcher = { _, _, timeout in
            calls.listed(timeout: timeout)
            if calls.failListing { throw ChannelSyncError.invalidChannelReference }
            return calls.listing
        }
        appState.bannerFetcher = { _, _, _ in
            calls.bannerFetched()
            return nil
        }
    }

    func addSourceChannel(name: String = "Source", ref: String = "UCaaaaaaaaaaaaaaaaaaaaaa") -> Channel {
        let ch = Channel(displayName: name, type: .source, youtubeChannelId: ref, folderName: name.lowercased())
        appState.addChannel(ch)
        return ch
    }

    func dbVideos(_ channel: Channel) async -> [Video] {
        await appState.library.flushPersistence()
        return (try? await db.fetchVideos(forChannelId: channel.id)) ?? []
    }

    func waitUntil(_ timeout: TimeInterval = 5, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return cond()
    }

    func teardown() async {
        appState.downloadService.suspendAll(reason: "test teardown")
        await appState.library.flushPersistence()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }
}

@MainActor
func runAppStateSyncTests() async {

    // ===== listing parser ===============================================================
    suite("ChannelSyncService.parse: valid ids only, de-duplicated, order kept")
    let output = [
        "aaaaaaaaaaa\tFirst\t61.0",
        "bbbbbbbbbbb\tSecond &amp; third\tNA",
        "aaaaaaaaaaa\tFirst again\t61.0",     // duplicate id in one listing
        "--exec\tevil\t10",                   // option-shaped
        "short\tToo short\t10",
        "../../../x1\tTraversal\t10",
        "NA\tNo id\tNA",
        "",
        "ccccccccccc\tNA\t\r",                // NA title, empty duration, CRLF
        "ddddddddddd\t\t30",                  // empty title
    ].joined(separator: "\n")
    let parsed = ChannelSyncService.parse(output: output)
    checkEqual(parsed.map { $0.videoId }, ["aaaaaaaaaaa", "bbbbbbbbbbb", "ccccccccccc", "ddddddddddd"])
    checkEqual(parsed[0].title, "First")
    checkEqual(parsed[0].durationSeconds, 61.0)
    checkEqual(parsed[1].title, "Second & third", "html entities decoded")
    check(parsed[1].durationSeconds == nil, "NA duration is nil")
    checkEqual(parsed[2].title, "Video ccccccccccc", "NA title falls back to the id")
    check(parsed[2].durationSeconds == nil)
    checkEqual(parsed[3].title, "Video ddddddddddd")
    check(ChannelSyncService.parse(output: "").isEmpty)
    checkEqual(ChannelSyncService.firstSyncTimeout, 600)
    checkEqual(ChannelSyncService.defaultTimeout, 180)

    // ===== planner ======================================================================
    suite("SyncPlanner: de-dup, existing, exclusions, live/upcoming, sort order")
    let cid = UUID()
    let entries = [
        assEntry(1), assEntry(2),
        assEntry(1),                                               // dup in listing
        assEntry(3),                                               // already in library
        assEntry(4),                                               // excluded (deleted by the admin)
        ChannelSyncEntry(videoId: "short", title: "bad id", durationSeconds: 10),
        assEntry(5, title: "LIVE: news now", duration: nil),       // live
        assEntry(6, title: "Premieres tomorrow 8pm", duration: nil),
        assEntry(7, title: "[Private video]", duration: nil),
        assEntry(8, title: "Alive and well", duration: nil),       // "Alive" is not "live": keep
        assEntry(9, title: "Ordinary title, duration unknown", duration: nil),   // keep
        assEntry(10, title: "A live concert recording", duration: 3600),   // has a duration: it is a VOD
    ]
    let plan = SyncPlanner.plan(
        entries: entries, channelId: cid,
        existingYoutubeIds: [assId(3)],
        isExcluded: { $0 == assId(4) },
        startingSortOrder: 40)
    checkEqual(plan.newVideos.map { $0.youtubeVideoId }, [assId(1), assId(2), assId(8), assId(9), assId(10)])
    checkEqual(plan.skippedDuplicate, 1)
    checkEqual(plan.skippedExisting, 1)
    checkEqual(plan.skippedExcluded, 1)
    checkEqual(plan.skippedInvalid, 1)
    checkEqual(plan.skippedLive, 3)
    checkEqual(plan.newVideos.map { $0.sortOrder }, [40, 41, 42, 43, 44], "running sort-order counter from the start")
    check(plan.newVideos.allSatisfy { $0.downloadState == .queued && $0.channelId == cid })
    checkEqual(plan.newVideos[0].durationSeconds, 120)
    checkEqual(plan.newVideos[2].durationSeconds, 0, "unknown duration stored as 0")

    check(SyncPlanner.isLiveOrUpcoming(title: "🔴 Stream", durationSeconds: nil))
    check(!SyncPlanner.isLiveOrUpcoming(title: "🔴 Stream", durationSeconds: 10))
    check(SyncPlanner.isLiveOrUpcoming(title: "Upcoming: big reveal", durationSeconds: nil))
    check(SyncPlanner.isLiveOrUpcoming(title: "[Deleted video]", durationSeconds: nil))
    check(!SyncPlanner.isLiveOrUpcoming(title: "Delivery truck", durationSeconds: nil))

    suite("SyncPlanner: an empty listing and an empty plan are harmless")
    let empty = SyncPlanner.plan(entries: [], channelId: cid, existingYoutubeIds: [], isExcluded: { _ in false }, startingSortOrder: 0)
    check(empty.newVideos.isEmpty)

    // ===== resolver / yt-dlp hardening =================================================
    suite("ChannelResolverService URL guard + argument builders")
    check(ChannelResolverService.isYouTubeHTTPSURL("https://www.youtube.com/@abc"))
    check(ChannelResolverService.isYouTubeHTTPSURL("https://youtu.be/dQw4w9WgXcQ"))
    check(!ChannelResolverService.isYouTubeHTTPSURL("http://www.youtube.com/@abc"))
    check(!ChannelResolverService.isYouTubeHTTPSURL("--exec"))
    check(!ChannelResolverService.isYouTubeHTTPSURL("--exec=rm -rf ~"))
    check(!ChannelResolverService.isYouTubeHTTPSURL("file:///etc/passwd"))
    check(!ChannelResolverService.isYouTubeHTTPSURL("https://evil.example/youtube.com"))
    check(!ChannelResolverService.isYouTubeHTTPSURL("https://youtube.com.evil.example/x"))
    check(!ChannelResolverService.isYouTubeHTTPSURL(" https://www.youtube.com/@abc"))
    for build in [
        { try ChannelResolverService.resolveArguments(youtubeURL: "https://www.youtube.com/@abc") },
        { try ChannelResolverService.videoURLsArguments(channelURL: "https://www.youtube.com/@abc", cap: 200) },
        { try ChannelResolverService.channelIdArguments(videoURL: "https://www.youtube.com/watch?v=dQw4w9WgXcQ") },
    ] {
        let args = (try? build()) ?? []
        // UP-1: the owner's yt-dlp config (cookies, proxy) must keep working, as in 1.0.37.
        check(!args.isEmpty && !args.contains("--ignore-config"), "resolver args do not pass --ignore-config: \(args)")
        check(args.count >= 3 && args[args.count - 2] == "--" && args.last?.hasPrefix("https://") == true,
              "`--` immediately before the single URL operand: \(args)")
    }
    check((try? ChannelResolverService.resolveArguments(youtubeURL: "--exec=x")) == nil)
    check((try? ChannelResolverService.videoURLsArguments(channelURL: "http://youtube.com/x", cap: 5)) == nil)
    check((try? ChannelResolverService.channelIdArguments(videoURL: "-o /etc/x")) == nil)

    // ===== AppState: 1,200 entries, one transaction, exclusions =====================
    suite("syncChannel: 1,200 entries in one pass; noise skipped; time-bounded")
    let f = await ASSFixture()
    let channel = f.addSourceChannel()
    var big: [ChannelSyncEntry] = (1...1200).map { assEntry($0) }
    big.append(assEntry(5))                                                  // duplicate id
    big.append(ChannelSyncEntry(videoId: "x/../y", title: "bad", durationSeconds: 5))
    big.append(assEntry(2000, title: "LIVE now", duration: nil))
    f.listing = big
    f.appState.library.excludedVideoIds[channel.id] = [assId(7), assId(8)]    // admin deleted these
    let started = Date()
    await f.appState.syncChannel(channel)
    let elapsed = Date().timeIntervalSince(started)
    check(elapsed < 5, "1,200-entry sync must not be O(N^2): took \(elapsed) s")
    checkEqual(f.appState.videosForChannel(channel.id).count, 1198, "1200 - 2 excluded; dup/invalid/live not added")
    checkEqual(Set(f.appState.videosForChannel(channel.id).map { $0.youtubeVideoId }).count, 1198, "no duplicate ids")
    check(!f.appState.videosForChannel(channel.id).contains { $0.youtubeVideoId == assId(7) }, "excluded id not re-added")
    let sorts = f.appState.videosForChannel(channel.id).map { $0.sortOrder }.sorted()
    checkEqual(sorts.first ?? -1, 0)
    checkEqual(sorts.last ?? -1, 1197, "sort order is a gap-free running counter")
    checkEqual(f.calls.timeouts, [ChannelSyncService.firstSyncTimeout], "first sync uses the long timeout")
    check(f.appState.lastSyncPlanSummary?.hasPrefix("1198 new") == true, "summary: \(f.appState.lastSyncPlanSummary ?? "nil")")
    check(f.appState.channelById(channel.id)?.lastSyncedAt != nil && f.appState.channelById(channel.id)?.lastSyncError == nil)
    check(f.appState.downloadQueue.filter { $0.isLive }.count == 1198, "ONE bulk enqueue: every new video has exactly one live item")
    let persisted = await f.dbVideos(channel)
    checkEqual(persisted.count, 1198, "all rows reached the database")
    checkEqual(Set(persisted.map { $0.youtubeVideoId }).count, 1198)
    check(persisted.allSatisfy { $0.downloadState == .queued })
    check(f.appState.downloadQueue.allSatisfy { $0.state == .waiting }, "gate closed: nothing started")

    suite("syncChannel: second sync uses the normal timeout and adds nothing")
    await f.appState.syncChannel(channel)
    checkEqual(f.calls.timeouts, [600, 180])
    checkEqual(f.appState.videosForChannel(channel.id).count, 1198)
    check(f.appState.downloadQueue.filter { $0.isLive }.count == 1198, "no duplicate queue items")

    suite("a deleted source video is not re-added by the next sync (D10)")
    let victim = f.appState.videosForChannel(channel.id).first { $0.youtubeVideoId == assId(100) }!
    f.appState.removeVideo(id: victim.id)
    check(f.appState.library.isExcluded(channelId: channel.id, youtubeVideoId: assId(100)), "tombstone written")
    await f.appState.syncChannel(channel)
    check(!f.appState.videosForChannel(channel.id).contains { $0.youtubeVideoId == assId(100) }, "still deleted after sync")
    checkEqual(f.appState.videosForChannel(channel.id).count, 1197)
    await f.appState.library.flushPersistence()
    let exclusions = (try? await f.db.allExclusions()) ?? [:]
    check(exclusions[channel.id]?.contains(assId(100)) == true, "exclusion persisted")
    // A manual re-add of the same URL lifts it.
    f.appState.addVideo(Video(channelId: channel.id, youtubeVideoId: assId(100), title: "back"))
    check(!f.appState.library.isExcluded(channelId: channel.id, youtubeVideoId: assId(100)), "manual add clears the exclusion")

    suite("deleting a video of a custom channel writes no exclusion")
    let custom = Channel(displayName: "Mix", type: .custom, folderName: "mix")
    f.appState.addChannel(custom)
    let cv = Video(channelId: custom.id, youtubeVideoId: assId(77), title: "c")
    f.appState.addVideo(cv)
    f.appState.removeVideo(id: cv.id)
    check(!f.appState.library.isExcluded(channelId: custom.id, youtubeVideoId: assId(77)))
    await f.teardown()

    // ===== sync failure is recorded ======================================================
    suite("syncChannel records a failed listing on the channel")
    let f2 = await ASSFixture()
    let ch2 = f2.addSourceChannel()
    f2.failListing = true
    await f2.appState.syncChannel(ch2)
    check(f2.appState.channelById(ch2.id)?.lastSyncError?.isEmpty == false, "error text stored")
    check(f2.appState.videosForChannel(ch2.id).isEmpty)
    f2.failListing = false
    f2.listing = [assEntry(1)]
    await f2.appState.syncChannel(ch2)
    check(f2.appState.channelById(ch2.id)?.lastSyncError == nil, "cleared by the next success")
    checkEqual(f2.appState.videosForChannel(ch2.id).count, 1)
    await f2.teardown()

    // ===== watching: auto-sync defers, banner skipped, work replayed ===================
    suite("autoSyncSourceChannels never starts while watching; replayed when watching ends")
    let f3 = await ASSFixture()
    let ch3 = f3.addSourceChannel()
    f3.listing = [assEntry(1), assEntry(2)]
    f3.gate.playerDidAppear()
    check(f3.gate.isWatching)
    await f3.appState.autoSyncSourceChannels(reason: "launch")
    checkEqual(f3.calls.count, 0, "no yt-dlp listing while watching")
    checkEqual(f3.appState.deferredAutoSyncReason ?? "", "launch")
    f3.appState.resumeDeferredWork()                     // still watching: no-op
    try? await Task.sleep(nanoseconds: 100_000_000)
    checkEqual(f3.calls.count, 0)
    check(f3.appState.deferredAutoSyncReason != nil, "still pending")

    f3.gate.playerDidDisappear()                         // grace starts: still "watching"
    check(f3.gate.isWatching)
    await f3.appState.autoSyncSourceChannels(reason: "window opened")
    checkEqual(f3.calls.count, 0, "the 120 s release grace counts as watching")
    checkEqual(f3.appState.deferredAutoSyncReason ?? "", "launch", "first reason kept")

    f3.clock.advance(121)
    f3.gate.reevaluate(reason: "grace over")             // watching -> closed: setup() hook replays the sweep
    let sweepRan = await f3.waitUntil { f3.calls.count == 1 }
    check(sweepRan, "deferred sweep ran after the grace")
    let sweepAdded = await f3.waitUntil { f3.appState.videosForChannel(ch3.id).count == 2 }
    check(sweepAdded)
    check(f3.appState.deferredAutoSyncReason == nil)

    suite("manual sync is allowed while watching, but the banner waits")
    let bannersBefore = f3.calls.banner          // the deferred sweep above (not watching) already tried once
    f3.gate.playerDidAppear()
    f3.listing = [assEntry(1), assEntry(2), assEntry(3)]
    await f3.appState.syncChannel(f3.appState.channelById(ch3.id)!)
    checkEqual(f3.calls.count, 2, "manual sync runs")
    checkEqual(f3.appState.videosForChannel(ch3.id).count, 3)
    checkEqual(f3.calls.banner, bannersBefore, "no banner fetch (yt-dlp) while watching")
    f3.gate.playerDidDisappear()
    f3.clock.advance(121)
    await f3.appState.syncChannel(f3.appState.channelById(ch3.id)!)
    checkEqual(f3.calls.banner, bannersBefore + 1, "banner retried by the next sync once watching is over")
    await f3.teardown()

    suite("autoSyncSourceChannels stops between channels when a video starts")
    let f4 = await ASSFixture()
    let a = f4.addSourceChannel(name: "Aaa", ref: "UCaaaaaaaaaaaaaaaaaaaaaa")
    _ = f4.addSourceChannel(name: "Bbb", ref: "UCbbbbbbbbbbbbbbbbbbbbbb")
    f4.listing = [assEntry(1)]
    let f4Calls = f4.calls
    let f4Gate = f4.gate
    f4.appState.channelListFetcher = { _, _, timeout in
        f4Calls.listed(timeout: timeout)
        // The player opens while the first channel is being listed.
        await MainActor.run { f4Gate.playerDidAppear() }
        return [assEntry(1)]
    }
    await f4.appState.autoSyncSourceChannels(reason: "midnight")
    checkEqual(f4.calls.count, 1, "second channel not started once watching")
    checkEqual(f4.appState.deferredAutoSyncReason ?? "", "midnight")
    _ = a
    await f4.teardown()

    // ===== requeueMissingAndFailed =====================================================
    suite("requeueMissingAndFailed: missing ready files are re-queued below the mass-missing limit")
    let f5 = await ASSFixture()
    let ch5 = f5.addSourceChannel()
    let vdir = ch5.videosPath(rootFolder: f5.root)
    try? FileManager.default.createDirectory(atPath: vdir, withIntermediateDirectories: true)
    var readyVideos: [Video] = []
    for i in 1...20 {
        let path = (vdir as NSString).appendingPathComponent("\(assId(i))-AAAA\(String(format: "%04d", i)).mp4")
        var v = Video(channelId: ch5.id, youtubeVideoId: assId(i), title: "r\(i)", localFilePath: path,
                      downloadState: .ready, downloadProgress: 1)
        v.durationSeconds = 100
        f5.appState.addVideo(v)
        readyVideos.append(v)
        if i > 3 { _ = FileManager.default.createFile(atPath: path, contents: Data(count: 10)) }   // 1...3 are missing
    }
    let n5 = await f5.appState.requeueMissingAndFailed(in: ch5)
    checkEqual(n5, 3)
    checkEqual(f5.appState.videosForChannel(ch5.id).filter { $0.downloadState == .queued }.count, 3)
    checkEqual(f5.appState.videosForChannel(ch5.id).filter { $0.downloadState == .ready }.count, 17)
    check(f5.appState.downloadQueue.filter { $0.isLive }.count == 3)

    // MM-1: the mass-missing judgement is library-wide, so this scenario lives in
    // its own library: a channel that is 100 % missing makes the WHOLE library
    // suspect, which is exactly what must stop the single-file heal below
    // from being believed in the shared fixture.
    suite("requeueMissingAndFailed: a volume swap (mass missing) leaves everything alone")
    let f5b = await ASSFixture()
    let ch6 = f5b.addSourceChannel(name: "Swapped", ref: "UCbbbbbbbbbbbbbbbbbbbbbb")
    for i in 1...20 {
        let path = (ch6.videosPath(rootFolder: f5b.root) as NSString).appendingPathComponent("\(assId(100 + i))-BBBB\(String(format: "%04d", i)).mp4")
        f5b.appState.addVideo(Video(channelId: ch6.id, youtubeVideoId: assId(100 + i), title: "s\(i)", localFilePath: path,
                                    downloadState: .ready, downloadProgress: 1))      // none of these files exist
    }
    let n6 = await f5b.appState.requeueMissingAndFailed(in: ch6)
    checkEqual(n6, 0, "20 of 20 missing > max(5, 25%): held back")
    check(f5b.appState.videosForChannel(ch6.id).allSatisfy { $0.downloadState == .ready }, "states untouched")
    await f5b.teardown()

    suite("requeueMissingAndFailed: honours the hold set by verify()")
    let chHeld = f5.addSourceChannel(name: "Held", ref: "UCdddddddddddddddddddddd")
    let heldVideo = Video(channelId: chHeld.id, youtubeVideoId: assId(900), title: "h",
                          localFilePath: chHeld.videosPath(rootFolder: f5.root) + "/\(assId(900))-CCCC0001.mp4",
                          downloadState: .ready, downloadProgress: 1)             // missing on disk
    f5.appState.addVideo(heldVideo)
    f5.appState.missingRequeueHeld = true
    let n7 = await f5.appState.requeueMissingAndFailed(in: chHeld)
    checkEqual(n7, 0)
    checkEqual(f5.appState.videoById(heldVideo.id)?.downloadState, .ready, "held: untouched")
    f5.appState.missingRequeueHeld = false
    let n7b = await f5.appState.requeueMissingAndFailed(in: chHeld)
    checkEqual(n7b, 1, "hold lifted: the single missing file is believed")
    checkEqual(f5.appState.videoById(heldVideo.id)?.downloadState, .queued)

    suite("requeueMissingAndFailed: failed videos follow the retry policy, never blind retry")
    let ch8 = f5.addSourceChannel(name: "Failures", ref: "UCcccccccccccccccccccccc")
    func failedVideo(_ n: Int, kind: DownloadFailureKind?, attempts: Int, next: Date?) -> Video {
        var v = Video(channelId: ch8.id, youtubeVideoId: assId(500 + n), title: "e\(n)", downloadState: .error)
        v.downloadError = "boom"
        v.downloadErrorKind = kind?.rawValue
        v.attemptCount = attempts
        v.nextAttemptAt = next
        return v
    }
    let past = Date().addingTimeInterval(-300), future = Date().addingTimeInterval(3600)
    let dueTransient = failedVideo(1, kind: .transient, attempts: 2, next: past)
    let notDue = failedVideo(2, kind: .transient, attempts: 2, next: future)
    let parked = failedVideo(3, kind: .transient, attempts: 5, next: nil)
    let permanent = failedVideo(4, kind: .permanent, attempts: 1, next: future)
    let cancelled = failedVideo(5, kind: .cancelled, attempts: 0, next: nil)
    let legacy = failedVideo(6, kind: nil, attempts: 0, next: nil)
    for v in [dueTransient, notDue, parked, permanent, cancelled, legacy] { f5.appState.addVideo(v) }
    let n8 = await f5.appState.requeueMissingAndFailed(in: ch8)
    check(n8 >= 2, "due transient + legacy row re-queued (got \(n8))")
    func state(_ v: Video) -> DownloadState? { f5.appState.videoById(v.id)?.downloadState }
    checkEqual(state(dueTransient), .queued)
    checkEqual(state(legacy), .queued, "legacy row (no kind) is eligible once")
    checkEqual(state(notDue), .error, "backoff not elapsed")
    checkEqual(state(parked), .error, "parked after the maximum attempts")
    checkEqual(state(permanent), .error, "permanent failures are not retried before their re-probe date")
    checkEqual(state(cancelled), .error, "user-cancelled is never auto-retried")
    await f5.teardown()

    // ===== markVideoMissing keeps concurrent edits =====================================
    suite("markVideoMissing is a column-scoped transition")
    let f6 = await ASSFixture()
    let ch9 = f6.addSourceChannel()
    var rv = Video(channelId: ch9.id, youtubeVideoId: assId(1), title: "R", localFilePath: "/gone.mp4",
                   downloadState: .ready, downloadProgress: 1)
    rv.sortOrder = 9
    f6.appState.addVideo(rv)
    let requeued = await f6.appState.markVideoMissing(rv)
    checkEqual(requeued?.downloadState, .queued)
    checkEqual(requeued?.sortOrder, 9)
    let dbv = await f6.dbVideos(ch9)
    checkEqual(dbv.first?.downloadState, .queued, "persisted")
    await f6.teardown()
}
