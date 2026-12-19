import Foundation

// Gate / lifecycle / app-state fixes (package P2): the automatic check is never
// lost (window edge under any hold, staleness catch-up, schedule off, sleeping
// Mac), keep-awake follows the queue, failed downloads are retried inside the
// window, a cancelled listing is not an error, mass-missing holds are
// library-wide, a partial load never feeds sync, dependency holds recover, the
// stale-verdict kill, the verify deferral, the off-main availability probe and
// the Admin entry from the shell. Everything runs against a real temp-SQLite
// LibraryStore, a fake listing and an injected gate clock; nothing spawns
// yt-dlp (the download service is suspended in every fixture).
//
// Helper names are prefixed P2 (all tests compile into one module).

private func p2TempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lt-p2-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private final class P2Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ d: Date) { current = d }
    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
    func advance(_ s: TimeInterval) { now = now.addingTimeInterval(s) }
}

private let p2UTC: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

private func p2At(_ h: Int, _ m: Int = 0, day: Int = 18) -> Date {
    p2UTC.date(from: DateComponents(year: 2026, month: 12, day: day, hour: h, minute: m)) ?? Date(timeIntervalSince1970: 0)
}

/// Thread-safe record of what the fake `yt-dlp` listing was asked.
private final class P2Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var _limits: [Int?] = []
    private var _timeouts: [TimeInterval] = []
    private var _listing: [ChannelSyncEntry] = []
    private var _fail = false
    private var _cancelOnce = false
    private var _capped: (() -> [ChannelSyncEntry])?
    var count: Int { lock.lock(); defer { lock.unlock() }; return _limits.count }
    var limits: [Int?] { lock.lock(); defer { lock.unlock() }; return _limits }
    var timeouts: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return _timeouts }
    var listing: [ChannelSyncEntry] {
        get { lock.lock(); defer { lock.unlock() }; return _listing }
        set { lock.lock(); _listing = newValue; lock.unlock() }
    }
    var fail: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _fail }
        set { lock.lock(); _fail = newValue; lock.unlock() }
    }
    var cancelOnce: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _cancelOnce }
        set { lock.lock(); _cancelOnce = newValue; lock.unlock() }
    }
    /// What a CAPPED listing (limit != nil) returns; nil = same as `listing`.
    var cappedListing: (() -> [ChannelSyncEntry])? {
        get { lock.lock(); defer { lock.unlock() }; return _capped }
        set { lock.lock(); _capped = newValue; lock.unlock() }
    }
    func record(limit: Int?, timeout: TimeInterval) {
        lock.lock(); _limits.append(limit); _timeouts.append(timeout); lock.unlock()
    }
    func takeCancel() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let c = _cancelOnce
        _cancelOnce = false
        return c
    }
}

private final class P2Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    func bump() { lock.lock(); n += 1; lock.unlock() }
}

private func p2Id(_ i: Int) -> String { String(format: "pp%09d", i) }   // 11 valid characters

private func p2Entry(_ i: Int) -> ChannelSyncEntry {
    ChannelSyncEntry(videoId: p2Id(i), title: "Video \(i)", durationSeconds: 120)
}

@MainActor
private final class P2Fixture {
    let dir: URL
    let root: String
    let db: DatabaseService
    let defaults: UserDefaults
    let suiteName: String
    let clock: P2Clock
    let appState: AppState
    let calls = P2Calls()
    var gate: DownloadGate { appState.downloadGate }

    init(start: Date = p2At(12), scheduleEnabled: Bool = true) async {
        clock = P2Clock(start)
        dir = p2TempDir()
        root = dir.appendingPathComponent("library").path
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        db = DatabaseService(path: dir.appendingPathComponent("library.sqlite").path,
                             backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true))
        suiteName = "lt.test.p2.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let c = clock
        let gate = DownloadGate(now: { c.now }, calendar: { p2UTC }, graceSeconds: 120, heartbeat: 60)
        appState = AppState(library: LibraryStore(database: db, userDefaults: defaults), downloadGate: gate)
        appState.settings.downloadFolderPath = root
        appState.settings.downloadScheduleEnabled = scheduleEnabled
        appState.setup()
        await appState.library.load()
        gate.configure(settings: appState.settings)
        // Nothing may ever spawn: queued items stay waiting.
        appState.downloadService.suspendAll(reason: "p2 test")
        appState.wakeSettleSeconds = 0
        let calls = self.calls
        appState.channelListFetcher = { _, limit, timeout in
            calls.record(limit: limit, timeout: timeout)
            if calls.takeCancel() { throw ShellError.cancelled }
            if calls.fail { throw ChannelSyncError.invalidChannelReference }
            if limit != nil, let capped = calls.cappedListing { return capped() }
            return calls.listing
        }
        appState.bannerFetcher = { _, _, _ in nil }
    }

    @discardableResult
    func addSource(_ n: Int = 1) -> Channel {
        let ref = "UC" + String(format: "%022d", n)
        let ch = Channel(displayName: "Source\(n)", type: .source, youtubeChannelId: ref, folderName: "source\(n)")
        appState.addChannel(ch)
        return ch
    }

    func waitUntil(_ timeout: TimeInterval = 5, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return cond()
    }

    /// A little time for fire-and-forget tasks that are expected NOT to do anything.
    func settle() async { try? await Task.sleep(nanoseconds: 120_000_000) }

    func teardown() async {
        appState.downloadService.suspendAll(reason: "p2 teardown")
        await appState.library.flushPersistence()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }

    /// Mirrors what AppDelegate wires on the gate's window edge.
    func wireWindowOpened() {
        let state = appState
        state.downloadGate.onWindowOpened = {
            Task { @MainActor in await state.windowDidOpen() }
        }
    }

    func failedVideo(in channel: Channel, _ n: Int, kind: DownloadFailureKind = .transient,
                     attempts: Int = 1, next: Date?) -> Video {
        var v = Video(channelId: channel.id, youtubeVideoId: p2Id(500 + n), title: "failed \(n)", downloadState: .error)
        v.downloadError = "boom"
        v.downloadErrorKind = kind.rawValue
        v.attemptCount = attempts
        v.nextAttemptAt = next
        return v
    }

    func readyVideo(in channel: Channel, _ n: Int, fileExists: Bool) -> Video {
        let vdir = channel.videosPath(rootFolder: root)
        try? FileManager.default.createDirectory(atPath: vdir, withIntermediateDirectories: true)
        let path = (vdir as NSString).appendingPathComponent("\(p2Id(n))-P2P2\(String(format: "%04d", n % 10_000)).mp4")
        if fileExists { _ = FileManager.default.createFile(atPath: path, contents: Data(count: 10)) }
        var v = Video(channelId: channel.id, youtubeVideoId: p2Id(n), title: "ready \(n)", localFilePath: path,
                      downloadState: .ready, downloadProgress: 1)
        v.durationSeconds = 100
        return v
    }
}

@MainActor
func runP2LifecycleFixTests() async {
    p2PurePolicyTests()
    await p2WindowEdgeEndToEnd()
    await p2StalenessCatchUp()
    await p2KeepAwakeHook()
    await p2InWindowRetry()
    await p2SyncCancelled()
    await p2MassMissingConsistency()
    await p2PartialLoadGuard()
    await p2DependencyRecheck()
    await p2StaleVerdictKill()
    await p2VerifyDeferral()
    await p2AvailabilityProbe()
    await p2ListingCap()
    await p2AdminEntry()
}

// MARK: - Pure pieces

private func p2PurePolicyTests() {
    suite("AutoCheckPolicy: stale after 26 h (past the 24 h window cadence), a never-synced channel is stale, no sources = nothing")
    let now = p2At(12)
    check(!AutoCheckPolicy.isStale(lastSyncedAt: [], now: now))
    check(AutoCheckPolicy.isStale(lastSyncedAt: [nil], now: now), "never synced")
    check(!AutoCheckPolicy.isStale(lastSyncedAt: [now.addingTimeInterval(-19 * 3600)], now: now))
    check(!AutoCheckPolicy.isStale(lastSyncedAt: [now.addingTimeInterval(-24 * 3600)], now: now), "a daily cadence is never stale")
    check(!AutoCheckPolicy.isStale(lastSyncedAt: [now.addingTimeInterval(-25 * 3600)], now: now), "a 25 h day (DST) is not stale")
    check(!AutoCheckPolicy.isStale(lastSyncedAt: [now.addingTimeInterval(-26 * 3600)], now: now), "exactly 26 h is not yet stale")
    check(AutoCheckPolicy.isStale(lastSyncedAt: [now.addingTimeInterval(-26 * 3600 - 1)], now: now))
    check(AutoCheckPolicy.isStale(lastSyncedAt: [now, now.addingTimeInterval(-30 * 3600)], now: now), "any stale channel counts")
    check(!AutoCheckPolicy.isStale(lastSyncedAt: [now.addingTimeInterval(3600)], now: now), "a clock set back is not stale")

    suite("AutoCheckPolicy: attempt interval doubles from 30 min to a 6 h cap")
    checkEqual(AutoCheckPolicy.attemptInterval(consecutiveStaleAttempts: 0), 30 * 60)
    checkEqual(AutoCheckPolicy.attemptInterval(consecutiveStaleAttempts: 1), 30 * 60)
    checkEqual(AutoCheckPolicy.attemptInterval(consecutiveStaleAttempts: 2), 60 * 60)
    checkEqual(AutoCheckPolicy.attemptInterval(consecutiveStaleAttempts: 3), 120 * 60)
    checkEqual(AutoCheckPolicy.attemptInterval(consecutiveStaleAttempts: 5), 6 * 3600)
    checkEqual(AutoCheckPolicy.attemptInterval(consecutiveStaleAttempts: 1000), 6 * 3600, "no overflow")
    check(AutoCheckPolicy.mayAttempt(lastSweepAt: nil, consecutiveStaleAttempts: 4, now: now))
    check(!AutoCheckPolicy.mayAttempt(lastSweepAt: now.addingTimeInterval(-29 * 60), consecutiveStaleAttempts: 1, now: now))
    check(AutoCheckPolicy.mayAttempt(lastSweepAt: now.addingTimeInterval(-30 * 60), consecutiveStaleAttempts: 1, now: now))
    check(AutoCheckPolicy.mayAttempt(lastSweepAt: now.addingTimeInterval(3600), consecutiveStaleAttempts: 3, now: now),
          "a clock set back must not lock the catch-up out")

    suite("AutoCheckPolicy: listing cap only for ordinary, recent syncs")
    checkEqual(AutoCheckPolicy.listingLimit(isFirstSync: true, lastSyncedAt: now, now: now), nil)
    checkEqual(AutoCheckPolicy.listingLimit(isFirstSync: false, lastSyncedAt: nil, now: now), nil)
    checkEqual(AutoCheckPolicy.listingLimit(isFirstSync: false, lastSyncedAt: now.addingTimeInterval(-3600), now: now), 150)
    checkEqual(AutoCheckPolicy.listingLimit(isFirstSync: false, lastSyncedAt: now.addingTimeInterval(-8 * 86_400), now: now), nil,
               "a long absence lists everything again")

    suite("RerunGuard: one run at a time, a request mid-run is never dropped")
    var g = RerunGuard()
    check(g.begin(reason: "launch"))
    check(g.running)
    check(!g.begin(reason: "library reconnected"), "second request is queued, not run")
    check(!g.begin(reason: "volume mounted"), "later request replaces the queued reason")
    checkEqual(g.finish(), "volume mounted", "the owner runs once more")
    check(g.running, "still owned while the re-run is pending")
    check(g.finish() == nil)
    check(!g.running)
    check(g.begin(reason: "again"), "free again")
    check(g.finish() == nil && !g.running)
}

// MARK: - LC-2 / GB-2 / SC-5 / LM-3 / WO-1 / RA-3: window under the player

@MainActor
private func p2WindowEdgeEndToEnd() async {
    suite("The nightly check is not lost when the window opens under a playing video")
    let f = await P2Fixture(start: p2At(22, 55))
    f.addSource()
    f.calls.listing = [p2Entry(1), p2Entry(2)]
    f.wireWindowOpened()

    f.gate.playerDidAppear()                       // 22:55: the show starts
    f.clock.now = p2At(23, 5)
    f.gate.reevaluate(reason: "tick")              // 23:00 passed under the player
    await f.settle()
    checkEqual(f.calls.count, 0, "no listing while watching")
    check(f.appState.deferredAutoSyncReason != nil, "the check was deferred, not dropped")

    f.clock.now = p2At(23, 40)
    f.gate.playerDidDisappear()
    f.clock.advance(121)
    f.gate.reevaluate(reason: "grace over")        // watching ends: the setup() hook replays the sweep
    let ran = await f.waitUntil { f.calls.count == 1 }
    check(ran, "the deferred check ran once watching ended")
    let added = await f.waitUntil { f.appState.videosForChannel(f.appState.channels[0].id).count == 2 }
    check(added, "new uploads were queued")
    check(f.appState.deferredAutoSyncReason == nil)
    await f.teardown()

    suite("The window opening during a low-disk / dependency hold still runs the check")
    let f2 = await P2Fixture(start: p2At(22, 55))
    f2.addSource()
    f2.calls.listing = [p2Entry(1)]
    f2.wireWindowOpened()
    f2.gate.setFreeBytes(1_000_000_000)             // below the 5 GB floor
    f2.clock.now = p2At(23, 1)
    f2.gate.reevaluate(reason: "tick")
    let ran2 = await f2.waitUntil { f2.calls.count == 1 }
    check(ran2, "low disk does not swallow the nightly check")
    await f2.teardown()
}

// MARK: - RA-2 / SL-1 / SC-6: staleness catch-up

@MainActor
private func p2StalenessCatchUp() async {
    suite("Catch-up: schedule OFF still checks, at most daily, never while watching")
    let f = await P2Fixture(start: p2At(12), scheduleEnabled: false)
    let ch = f.addSource()
    f.calls.listing = [p2Entry(1)]
    check(f.gate.state.allowsDownloads, "schedule off: the gate is open all day (no window edge will ever come)")

    check(f.appState.staleCheckDue(now: f.clock.now), "never synced = stale")
    f.gate.playerDidAppear()
    let whileWatching = await f.appState.autoCheckIfStale(reason: "test")
    check(!whileWatching, "never while a video is being watched")
    checkEqual(f.calls.count, 0)
    check(f.appState.deferredAutoSyncReason == nil, "the catch-up does not defer: staleness persists and it simply runs later")
    f.gate.playerDidDisappear()
    f.clock.advance(121)
    f.gate.reevaluate(reason: "grace over")

    let started = await f.appState.autoCheckIfStale(reason: "test")
    check(started)
    checkEqual(f.calls.count, 1)
    checkEqual(f.appState.channelById(ch.id)?.lastSyncedAt, f.clock.now, "stamped with the gate's clock")
    let again = await f.appState.autoCheckIfStale(reason: "test")
    check(!again, "fresh: nothing to catch up")
    f.clock.advance(25 * 3600)
    let at25 = await f.appState.autoCheckIfStale(reason: "test")
    check(!at25, "25 h later: still fresh (an always-on Mac is never swept between two daily edges)")
    f.clock.advance(2 * 3600)
    let at27 = await f.appState.autoCheckIfStale(reason: "test")
    check(at27, "27 h later: stale, so the daily check is caught up")
    checkEqual(f.calls.count, 2)
    await f.teardown()

    suite("Catch-up: the gate heartbeat and a wake both trigger it")
    let f2 = await P2Fixture(start: p2At(7), scheduleEnabled: true)   // Mac slept through the window
    f2.addSource()
    f2.calls.listing = [p2Entry(1)]
    f2.gate.tick()                                   // the 60 s heartbeat
    let beat = await f2.waitUntil { f2.calls.count == 1 }
    check(beat, "heartbeat found the check overdue and ran it")
    await f2.teardown()

    let f3 = await P2Fixture(start: p2At(7))
    f3.addSource()
    f3.calls.listing = [p2Entry(1)]
    f3.appState.systemDidWake()
    let woke = await f3.waitUntil { f3.calls.count == 1 }
    check(woke, "wake catches up a check the sleeping Mac missed")
    f3.appState.calendarDayDidChange()
    await f3.settle()
    checkEqual(f3.calls.count, 1, "the day change right after is rate limited / fresh")
    await f3.teardown()

    suite("Catch-up: the heartbeat leaves the network 45 s to come back after a wake")
    let f7 = await P2Fixture(start: p2At(7))
    f7.addSource()
    f7.calls.listing = [p2Entry(1)]
    f7.appState.wakeSettleSeconds = 45
    f7.appState.lastWakeAt = f7.clock.now
    f7.gate.tick()
    await f7.settle()
    checkEqual(f7.calls.count, 0, "just woke: no listing yet (DNS would fail and stamp an error)")
    f7.clock.advance(46)
    f7.gate.tick()
    let settled = await f7.waitUntil { f7.calls.count == 1 }
    check(settled, "settled: the overdue check runs")
    await f7.teardown()

    suite("Catch-up: a channel that can never be listed backs off 30 min, 30, 60, 120...")
    let f4 = await P2Fixture(start: p2At(12))
    f4.addSource()
    f4.calls.fail = true
    let a1 = await f4.appState.autoCheckIfStale(reason: "t0")
    check(a1)
    f4.clock.advance(29 * 60)
    let a2 = await f4.appState.autoCheckIfStale(reason: "t+29")
    check(!a2, "inside the 30 min throttle")
    f4.clock.advance(2 * 60)
    let a3 = await f4.appState.autoCheckIfStale(reason: "t+31")
    check(a3, "30 min passed")
    f4.clock.advance(31 * 60)
    let a4 = await f4.appState.autoCheckIfStale(reason: "t+62")
    check(!a4, "the second failed attempt doubles the gap to 60 min")
    f4.clock.advance(30 * 60)
    let a5 = await f4.appState.autoCheckIfStale(reason: "t+92")
    check(a5, "61 min since the last sweep")
    checkEqual(f4.calls.count, 3)
    // Once the channel can be listed, the streak resets.
    f4.calls.fail = false
    f4.calls.listing = [p2Entry(1)]
    f4.clock.advance(3 * 3600)
    let a6 = await f4.appState.autoCheckIfStale(reason: "recovered")
    check(a6)
    f4.clock.advance(31 * 60)
    check(!f4.appState.staleCheckDue(now: f4.clock.now), "fresh again")
    await f4.teardown()

    suite("Catch-up: not without yt-dlp, not with the library gone, nothing without source channels")
    let f5 = await P2Fixture(start: p2At(12))
    f5.addSource()
    f5.appState.applyDependencyStatus(DependencyStatus(python3: true, ytDlp: false, ffmpeg: true, ffprobe: true), checked: true)
    check(!f5.appState.staleCheckDue(now: f5.clock.now), "yt-dlp missing")
    await f5.appState.autoSyncSourceChannels(reason: "test")
    checkEqual(f5.calls.count, 0, "no listing that would stamp an error on every channel")
    f5.appState.applyDependencyStatus(DependencyStatus(python3: true, ytDlp: true, ffmpeg: true, ffprobe: true), checked: true)
    check(f5.appState.staleCheckDue(now: f5.clock.now))
    f5.appState.libraryFolderAvailable = false
    check(!f5.appState.staleCheckDue(now: f5.clock.now), "library folder gone")
    await f5.teardown()

    let f6 = await P2Fixture(start: p2At(12))
    check(!f6.appState.staleCheckDue(now: f6.clock.now), "no source channels")
    await f6.teardown()
}

// MARK: - SC-1 / RE-1 / LC-4: keep-awake follows the queue

@MainActor
private func p2KeepAwakeHook() async {
    suite("A sync that queues videos while the window is closed re-evaluates keep-awake")
    let f = await P2Fixture(start: p2At(14))          // 14:00, window opens at 23:00
    let ch = f.addSource()
    let hookCalls = P2Counter()
    // Like AppDelegate.updateKeepAwake: reads the queue and the gate from inside
    // the hook, i.e. from inside the queue's own didSet (no exclusivity trap).
    let appState = f.appState
    let lastHold = P2Counter()
    f.appState.onQueueMayHaveChanged = {
        hookCalls.bump()
        let hold = KeepAwakePolicy.shouldHold(state: appState.downloadGate.evaluateNow(),
                                              pending: appState.downloadService.pendingCount,
                                              keepAwakeSetting: true)
        if hold { lastHold.bump() }
    }
    check(!KeepAwakePolicy.shouldHold(state: f.gate.evaluateNow(),
                                      pending: f.appState.downloadService.pendingCount, keepAwakeSetting: true),
          "empty queue: not held")
    f.calls.listing = [p2Entry(1), p2Entry(2), p2Entry(3)]
    await f.appState.syncChannel(ch)
    check(hookCalls.value >= 1, "the shell was told the queue changed (\(hookCalls.value))")
    check(lastHold.value >= 1, "and at that moment the policy said: hold the Mac awake")
    checkEqual(f.appState.downloadService.pendingCount, 3)
    check(f.gate.evaluateNow() == .closedOutsideWindow(opensAt: p2At(23)), "the gate is merely waiting for 23:00")
    check(KeepAwakePolicy.shouldHold(state: f.gate.evaluateNow(),
                                     pending: f.appState.downloadService.pendingCount, keepAwakeSetting: true),
          "pending work + closed gate = hold: the Mac must not sleep through to 23:00")

    suite("A direct enqueue / retry also reaches the hook")
    let before = hookCalls.value
    let extra = Video(channelId: ch.id, youtubeVideoId: p2Id(77), title: "extra", downloadState: .queued)
    f.appState.addVideo(extra)
    await f.appState.downloadService.enqueue(video: extra, channel: ch)
    check(hookCalls.value > before, "enqueue notifies")
    await f.teardown()
}

// MARK: - LC-3 / LM-2 / RT-1 / SC-2: failed downloads retry inside the window

@MainActor
private func p2InWindowRetry() async {
    suite("In-window retry: a due transient failure is re-queued by the heartbeat while the gate is open")
    let f = await P2Fixture(start: p2At(23, 30))
    let custom = Channel(displayName: "Mix", type: .custom, folderName: "mix")   // only custom channels: no sync exists
    f.appState.addChannel(custom)
    let failed = f.failedVideo(in: custom, 1, kind: .transient, attempts: 1, next: f.clock.now.addingTimeInterval(10 * 60))
    f.appState.addVideo(failed)
    check(f.gate.state.allowsDownloads, "23:30 is inside the window")
    checkEqual(f.appState.downloadService.failedCount, 1)

    f.gate.tick()
    await f.settle()
    checkEqual(f.appState.videoById(failed.id)?.downloadState, .error, "backoff has not elapsed: not retried yet")

    f.clock.advance(11 * 60)                          // past next_attempt_at, gate still open
    check(f.gate.evaluateNow().allowsDownloads)
    f.gate.tick()
    let retried = await f.waitUntil { f.appState.videoById(failed.id)?.downloadState == .queued }
    check(retried, "the retry came without any channel sync")
    check(f.appState.downloadQueue.contains { $0.videoId == failed.id && $0.isLive }, "and it is back in the queue")
    await f.teardown()

    suite("In-window retry: the heartbeat does it only every 5 minutes and only while the gate is open")
    let f2 = await P2Fixture(start: p2At(12))          // closed
    let custom2 = Channel(displayName: "Mix", type: .custom, folderName: "mix")
    f2.appState.addChannel(custom2)
    let due = f2.failedVideo(in: custom2, 2, kind: .transient, attempts: 1, next: f2.clock.now.addingTimeInterval(-60))
    f2.appState.addVideo(due)
    f2.gate.tick()
    await f2.settle()
    checkEqual(f2.appState.videoById(due.id)?.downloadState, .error, "closed gate: left alone (the window-open edge handles it)")

    suite("In-window retry: the window-open edge retries every channel kind, even with no source channel")
    f2.wireWindowOpened()
    f2.clock.now = p2At(22, 59)
    f2.gate.reevaluate(reason: "tick")
    f2.clock.now = p2At(23, 0)
    f2.gate.reevaluate(reason: "tick")
    let edgeRetry = await f2.waitUntil { f2.appState.videoById(due.id)?.downloadState == .queued }
    check(edgeRetry, "custom-only library: the failure is retried at window open (no sync needed)")
    await f2.teardown()

    suite("In-window retry: parked and cancelled videos stay where they are")
    let f3 = await P2Fixture(start: p2At(23, 30))
    let c3 = Channel(displayName: "Mix", type: .custom, folderName: "mix")
    f3.appState.addChannel(c3)
    let parked = f3.failedVideo(in: c3, 3, kind: .transient, attempts: 5, next: nil)
    let cancelled = f3.failedVideo(in: c3, 4, kind: .cancelled, attempts: 0, next: nil)
    f3.appState.addVideo(parked)
    f3.appState.addVideo(cancelled)
    let n = await f3.appState.requeueDueFailures()
    checkEqual(n, 0)
    checkEqual(f3.appState.videoById(parked.id)?.downloadState, .error)
    checkEqual(f3.appState.videoById(cancelled.id)?.downloadState, .error)
    await f3.teardown()
}

// MARK: - SC-10: a listing stopped on purpose is not a sync failure

@MainActor
private func p2SyncCancelled() async {
    suite("A cancelled listing records no error, shows no toast and is replayed")
    let f = await P2Fixture(start: p2At(12))
    let ch = f.addSource()
    f.calls.listing = [p2Entry(1), p2Entry(2)]
    f.calls.cancelOnce = true
    await f.appState.syncChannel(ch)
    check(f.appState.channelById(ch.id)?.lastSyncError == nil, "no lastSyncError")
    check(f.appState.channelById(ch.id)?.lastSyncedAt == nil, "not stamped as synced")
    check(f.appState.deferredAutoSyncReason != nil, "the sweep is replayed when watching ends")
    check(f.appState.videosForChannel(ch.id).isEmpty)
    check(f.appState.syncingChannelIds.isEmpty, "the channel is not left 'syncing'")

    f.appState.resumeDeferredWork()
    let replayed = await f.waitUntil { f.appState.videosForChannel(ch.id).count == 2 }
    check(replayed, "the replay lists the channel again")
    check(f.appState.channelById(ch.id)?.lastSyncError == nil)
    await f.teardown()
}

// MARK: - MM-1 / LC-15: mass-missing hold is library-wide and honoured everywhere

@MainActor
private func p2MassMissingConsistency() async {
    suite("Mass-missing: 12 small channels, every file gone => nothing is re-queued (MM-1)")
    let f = await P2Fixture(start: p2At(12))
    var channels: [Channel] = []
    for i in 1...12 {
        let ch = f.addSource(i)
        channels.append(ch)
        for j in 1...4 { f.appState.addVideo(f.readyVideo(in: ch, i * 10 + j, fileExists: false)) }
    }
    var requeued = 0
    for ch in channels { requeued += await f.appState.requeueMissingAndFailed(in: ch) }
    checkEqual(requeued, 0, "each channel alone looked fine (4 <= 5); the library as a whole is gone")
    check(f.appState.missingRequeueHeld, "the hold is set, like verify() does")
    checkEqual(f.appState.downloadQueue.count, 0)
    check(f.appState.library.allVideos.allSatisfy { $0.downloadState == .ready }, "every video untouched")

    suite("Mass-missing: a tap on a missing video honours the hold (LC-15)")
    let victim = f.appState.library.allVideos[0]
    let r = await f.appState.markVideoMissing(victim)
    check(r == nil, "held: nothing re-queued")
    checkEqual(f.appState.videoById(victim.id)?.downloadState, .ready)
    checkEqual(f.appState.downloadQueue.count, 0)
    await f.teardown()

    suite("Mass-missing: one deleted file in a healthy library is still healed")
    let g = await P2Fixture(start: p2At(12))
    var one = 0
    var firstVideo: Video?
    for i in 1...12 {
        let ch = g.addSource(i)
        for j in 1...4 {
            let missing = (i == 3 && j == 2)
            let v = g.readyVideo(in: ch, i * 10 + j, fileExists: !missing)
            if missing { firstVideo = v }
            g.appState.addVideo(v)
        }
    }
    for ch in g.appState.channels { one += await g.appState.requeueMissingAndFailed(in: ch) }
    checkEqual(one, 1)
    check(!g.appState.missingRequeueHeld)
    if let firstVideo { checkEqual(g.appState.videoById(firstVideo.id)?.downloadState, .queued) }

    suite("markVideoMissing: not while the library folder is unreachable")
    let victim2 = g.appState.library.allVideos.first { $0.downloadState == .ready }!
    g.appState.libraryFolderAvailable = false
    let r2 = await g.appState.markVideoMissing(victim2)
    check(r2 == nil)
    checkEqual(g.appState.videoById(victim2.id)?.downloadState, .ready)
    g.appState.libraryFolderAvailable = true
    await g.teardown()
}

// MARK: - LC-8: a partial load never feeds sync

@MainActor
private func p2PartialLoadGuard() async {
    suite("A library that did not load completely never syncs, queues or heals (LC-8)")
    let f = await P2Fixture(start: p2At(23, 30))
    let ch = f.addSource()
    f.calls.listing = [p2Entry(1)]
    f.appState.library.loadError = "disk I/O error"
    check(!f.appState.libraryIsHealthy)

    await f.appState.syncChannel(ch)
    await f.appState.autoSyncSourceChannels(reason: "test")
    await f.appState.windowDidOpen()
    let n = await f.appState.requeueMissingAndFailed(in: ch)
    let started = await f.appState.autoCheckIfStale(reason: "test")
    checkEqual(f.calls.count, 0, "no yt-dlp listing")
    checkEqual(n, 0)
    check(!started)
    check(f.appState.videosForChannel(ch.id).isEmpty, "nothing was added as 'new'")
    let ghost = f.readyVideo(in: ch, 9, fileExists: false)
    f.appState.addVideo(ghost)
    let tapped = await f.appState.markVideoMissing(ghost)
    check(tapped == nil, "a tap does not re-queue anything either")
    checkEqual(f.appState.videoById(ghost.id)?.downloadState, .ready)
    f.gate.tick()
    await f.settle()
    checkEqual(f.calls.count, 0, "nor from the heartbeat")

    f.appState.library.loadError = nil
    check(f.appState.libraryIsHealthy)
    await f.appState.syncChannel(ch)
    checkEqual(f.calls.count, 1, "healthy again: syncs normally")
    await f.teardown()
}

// MARK: - LC-14: a dependency hold recovers by itself

@MainActor
private func p2DependencyRecheck() async {
    suite("Missing tools are re-checked every ~10 min and the hold lifts by itself")
    let f = await P2Fixture(start: p2At(23, 30))
    let rechecks = P2Counter()
    let toolsBack = P2Counter()                       // > 0 once the tool is installed
    f.appState.dependencyRechecker = {
        rechecks.bump()
        let back = toolsBack.value > 0
        return DependencyStatus(python3: true, ytDlp: back, ffmpeg: true, ffprobe: true)
    }
    f.appState.applyDependencyStatus(DependencyStatus(python3: true, ytDlp: false, ffmpeg: true, ffprobe: true), checked: true)
    if case .pausedDependencies = f.gate.state {} else { check(false, "launch check found yt-dlp missing: \(f.gate.state)") }

    f.gate.tick()
    let first = await f.waitUntil { rechecks.value == 1 }
    check(first, "the heartbeat re-checks")
    if case .pausedDependencies = f.gate.state {} else { check(false, "still missing: still held") }
    f.clock.advance(60)
    f.gate.tick()
    await f.settle()
    checkEqual(rechecks.value, 1, "not again within 10 minutes")

    toolsBack.bump()                                   // installed from Terminal
    f.clock.advance(11 * 60)
    f.gate.tick()
    let lifted = await f.waitUntil { f.gate.state.allowsDownloads }
    check(lifted, "the tool is back: the gate reopened without the parent pressing Check")
    checkEqual(rechecks.value, 2)
    f.clock.advance(11 * 60)
    f.gate.tick()
    await f.settle()
    checkEqual(rechecks.value, 2, "nothing missing: no more re-checks")

    suite("Missing tools: a wake forces a re-check, and never while watching")
    let g = await P2Fixture(start: p2At(23, 30))
    let n = P2Counter()
    g.appState.dependencyRechecker = { n.bump(); return DependencyStatus(python3: true, ytDlp: false, ffmpeg: true, ffprobe: true) }
    g.appState.applyDependencyStatus(DependencyStatus(python3: true, ytDlp: false, ffmpeg: true, ffprobe: true), checked: true)
    g.gate.playerDidAppear()
    await g.appState.recheckDependenciesIfMissing()
    checkEqual(n.value, 0, "a check spawns processes: not while a video is being watched")
    g.gate.playerDidDisappear()
    g.clock.advance(121)
    g.gate.reevaluate(reason: "grace over")
    g.appState.systemDidWake()
    let afterWake = await g.waitUntil { n.value >= 1 }
    check(afterWake, "wake re-checks at once")
    await f.teardown()
    await g.teardown()
}

// MARK: - SC-11: pressing play always kills a download that slipped in

@MainActor
private func p2StaleVerdictKill() async {
    suite("Player opens while the published verdict lags: a running download is still stopped")
    let f = await P2Fixture(start: p2At(23, 30))
    let ch = f.addSource()
    let video = Video(channelId: ch.id, youtubeVideoId: p2Id(1), title: "running", downloadState: .downloading)
    f.appState.addVideo(video)
    let item = DownloadQueueItem(videoId: video.id, videoTitle: "running", channelName: ch.displayName)
    f.appState.downloadQueue.append(item)

    f.gate.playerDidAppear()
    f.gate.playerDidDisappear()
    f.clock.advance(121)                               // grace over; the timer has not fired yet
    checkEqual(f.gate.state, .pausedWatching, "published verdict is stale")
    check(f.gate.evaluateNow().allowsDownloads, "a start decision (evaluateNow) would say open")

    item.state = .active                               // a download slipped in during that second
    item.stopRequest = .none
    f.gate.playerDidAppear()                           // the child presses play
    check(!item.stopRequest.isNone, "the running item was told to stop")
    if case .suspend = item.stopRequest {} else { check(false, "as a pause, not a failure: \(item.stopRequest)") }
    await f.teardown()
}

// MARK: - RA-5: verify waits while a video is watched

@MainActor
private func p2VerifyDeferral() async {
    suite("A library verify requested while watching is replayed when watching ends")
    let f = await P2Fixture(start: p2At(12))
    let replays = P2Counter()
    f.appState.onDeferredVerifyReady = { replays.bump() }
    f.gate.playerDidAppear()
    f.appState.deferVerifyUntilIdle()
    check(f.appState.verifyDeferred)
    f.appState.resumeDeferredWork()
    checkEqual(replays.value, 0, "still watching: not yet")
    check(f.appState.verifyDeferred)
    f.gate.playerDidDisappear()
    f.clock.advance(121)
    f.gate.reevaluate(reason: "grace over")            // setup() hook calls resumeDeferredWork
    checkEqual(replays.value, 1, "replayed once when watching ended")
    check(!f.appState.verifyDeferred)
    f.appState.resumeDeferredWork()
    checkEqual(replays.value, 1, "and only once")
    await f.teardown()
}

// MARK: - RA-7: the availability stat is off the main thread

@MainActor
private func p2AvailabilityProbe() async {
    suite("probeLibraryFolderAvailability: stat off the main actor, change reported once")
    let f = await P2Fixture(start: p2At(12))
    let sawMainThread = P2Counter()
    let answer = P2Counter()                           // 0 = gone, 1 = reachable
    f.appState.libraryAvailabilityProbe = { _ in
        if Thread.isMainThread { sawMainThread.bump() }
        return answer.value == 1
    }
    check(f.appState.libraryFolderAvailable)
    let gone = await f.appState.probeLibraryFolderAvailability()
    check(!gone.available && gone.changed)
    check(!f.appState.libraryFolderAvailable)
    checkEqual(f.gate.state, .pausedLibraryUnavailable, "the gate was told")
    let again = await f.appState.probeLibraryFolderAvailability()
    check(!again.available && !again.changed, "no second report")
    answer.bump()
    let back = await f.appState.probeLibraryFolderAvailability()
    check(back.available && back.changed)
    check(f.appState.libraryFolderAvailable)
    checkEqual(sawMainThread.value, 0, "the probe never ran on the main thread")

    suite("The synchronous refresh and the probe agree and both feed the gate")
    f.appState.libraryAvailabilityProbe = nil
    let real = await f.appState.probeLibraryFolderAvailability()
    check(real.available, "the temp library folder exists")
    f.appState.settings.downloadFolderPath = f.dir.appendingPathComponent("not-there").path
    let missing = await f.appState.probeLibraryFolderAvailability()
    check(!missing.available && missing.changed)
    check(!f.appState.refreshLibraryFolderAvailability())
    await f.teardown()
}

// MARK: - SY-1: ordinary syncs list only the newest uploads

@MainActor
private func p2ListingCap() async {
    suite("syncChannel: first sync lists everything, later ones only the newest 150 (SY-1)")
    let f = await P2Fixture(start: p2At(12))
    let ch = f.addSource()
    f.calls.listing = [p2Entry(1), p2Entry(2), p2Entry(3)]
    await f.appState.syncChannel(ch)
    checkEqual(f.calls.limits.count, 1)
    check(f.calls.limits[0] == nil, "first sync: no cap")
    checkEqual(f.calls.timeouts[0], ChannelSyncService.firstSyncTimeout)

    f.clock.advance(3600)
    f.calls.listing = [p2Entry(1), p2Entry(2), p2Entry(3), p2Entry(4)]
    await f.appState.syncChannel(f.appState.channelById(ch.id)!)
    check(f.calls.limits.count == 2 && f.calls.limits[1] == 150, "incremental sync: capped")
    checkEqual(f.calls.timeouts[1], ChannelSyncService.defaultTimeout)
    checkEqual(f.appState.videosForChannel(ch.id).count, 4, "the new upload was found")

    suite("syncChannel: a capped listing that knows nothing is repeated uncapped")
    f.clock.advance(3600)
    f.calls.cappedListing = { (1000..<1150).map { p2Entry($0) } }          // 150 unknown ids
    f.calls.listing = (1000..<1200).map { p2Entry($0) } + [p2Entry(1)]
    await f.appState.syncChannel(f.appState.channelById(ch.id)!)
    checkEqual(f.calls.limits.count, 4, "capped, then the full listing")
    check(f.calls.limits[2] == 150 && f.calls.limits[3] == nil)
    checkEqual(f.appState.videosForChannel(ch.id).count, 4 + 200, "nothing between the cap and the old uploads was missed")

    suite("syncChannel: a capped listing that contains a known video is final")
    f.clock.advance(3600)
    f.calls.cappedListing = { [p2Entry(1)] + (2000..<2149).map { p2Entry($0) } }   // 150 entries, one known
    await f.appState.syncChannel(f.appState.channelById(ch.id)!)
    checkEqual(f.calls.limits.count, 5, "one listing only")
    checkEqual(f.appState.videosForChannel(ch.id).count, 4 + 200 + 149)

    suite("syncChannel: after a week away the whole channel is listed again")
    f.clock.advance(8 * 86_400)
    f.calls.cappedListing = nil
    await f.appState.syncChannel(f.appState.channelById(ch.id)!)
    check(f.calls.limits.last! == nil)
    checkEqual(f.calls.timeouts.last, ChannelSyncService.firstSyncTimeout)
    await f.teardown()
}

// MARK: - BA-4/5/6: the shell's Admin entry

@MainActor
private func p2AdminEntry() async {
    suite("Admin entry from the shell: stale 'edit' intent, promotion, admin session rule")
    let f = await P2Fixture(start: p2At(12))
    let s = f.appState

    check(!s.isAdminSession, "viewer")
    s.isEditing = true
    check(s.isAdminSession, "the edit layer counts as admin (same rule as the bridge)")
    s.isEditing = false
    s.appMode = .editor
    check(s.isAdminSession)
    s.appMode = .viewer

    // Someone tapped Edit, then cancelled: the pending intent stays .edit.
    s.pendingPinAction = .edit
    s.requestAdminFromShell()
    checkEqual(s.pendingPinAction, .admin, "Cmd+E must ask for ADMIN, not the leftover edit layer")
    check(s.showPINEntry)
    s.showPINEntry = false

    // Already in the edit layer: promote without a second PIN.
    s.isEditing = true
    s.requestAdminFromShell()
    checkEqual(s.appMode, .editor)
    check(!s.isEditing)
    check(!s.showPINEntry, "no PIN prompt for an already-authenticated parent")

    // The bridge's own call keeps working and also resets the intent.
    s.exitEditorMode()
    s.pendingPinAction = .edit
    s.requestEditorMode()
    checkEqual(s.pendingPinAction, .admin)
    check(s.showPINEntry)
    await f.teardown()
}
