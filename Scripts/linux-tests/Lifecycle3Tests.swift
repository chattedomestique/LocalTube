import Foundation

// Lifecycle package 3 (final review): GL-1 (a daily cadence is never "stale", one
// dead channel is retried alone), GL-2 (the window edge honours the wake settle),
// GL-3 (a clock set back cannot revive "watching") and PS-1 (class-B helper spawns
// are refused at the last moment once the player appears).
//
// Everything runs against a real temp-SQLite LibraryStore, a fake listing and an
// injected gate clock (the 72 h simulations tick the gate every 2 minutes, wired the
// way AppDelegate wires it). Only the PS-1 integration scenario starts real
// processes (/bin/sleep, /bin/sh).
//
// Helper names are prefixed L3 (all tests compile into one module).

private func l3Temp() -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lt-l3-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private final class L3Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ d: Date) { current = d }
    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
    func advance(_ s: TimeInterval) { now = now.addingTimeInterval(s) }
}

private let l3UTC: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

private func l3At(_ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
    l3UTC.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute, second: second))
        ?? Date(timeIntervalSince1970: 0)
}

private func l3Ref(_ n: Int) -> String { "UC" + String(format: "%022d", n) }

/// The fake yt-dlp: records every listing with the fake time, fails on demand.
private final class L3Net: @unchecked Sendable {
    private let lock = NSLock()
    private var _log: [(at: Date, ref: String)] = []
    private var _dead: Set<String> = []
    private var _downUntil: Date?
    var log: [(at: Date, ref: String)] { lock.lock(); defer { lock.unlock() }; return _log }
    var dead: Set<String> {
        get { lock.lock(); defer { lock.unlock() }; return _dead }
        set { lock.lock(); _dead = newValue; lock.unlock() }
    }
    var downUntil: Date? {
        get { lock.lock(); defer { lock.unlock() }; return _downUntil }
        set { lock.lock(); _downUntil = newValue; lock.unlock() }
    }
    func record(_ at: Date, _ ref: String) { lock.lock(); _log.append((at, ref)); lock.unlock() }
    func clear() { lock.lock(); _log = []; lock.unlock() }
    func fails(_ ref: String, at: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if _dead.contains(ref) { return true }
        if let down = _downUntil, at < down { return true }
        return false
    }
    /// Distinct moments at which something was listed (one sweep each: the fake clock
    /// does not move during a sweep).
    var sweepTimes: [Date] {
        var seen = Set<Date>()
        return log.map { $0.at }.filter { seen.insert($0).inserted }
    }
    func refs(at: Date) -> [String] { log.filter { $0.at == at }.map { $0.ref } }
    func times(of ref: String) -> [Date] { log.filter { $0.ref == ref }.map { $0.at } }
}

private final class L3Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    private var values: [TimeInterval] = []
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    var recorded: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return values }
    func bump() { lock.lock(); n += 1; lock.unlock() }
    func add(_ v: TimeInterval) { lock.lock(); values.append(v); lock.unlock() }
}

@MainActor
private final class L3Fixture {
    let dir: URL
    let root: String
    let db: DatabaseService
    let defaults: UserDefaults
    let suiteName: String
    let clock: L3Clock
    let appState: AppState
    let net = L3Net()
    var gate: DownloadGate { appState.downloadGate }
    var windowTasks: [Task<Void, Never>] = []

    init(start: Date, sources: Int, wakeSettle: TimeInterval = 0) async {
        clock = L3Clock(start)
        dir = l3Temp()
        root = dir.appendingPathComponent("library").path
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        db = DatabaseService(path: dir.appendingPathComponent("library.sqlite").path,
                             backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true))
        suiteName = "lt.test.l3.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let c = clock
        let gate = DownloadGate(now: { c.now }, calendar: { l3UTC }, graceSeconds: 120, heartbeat: 60)
        appState = AppState(library: LibraryStore(database: db, userDefaults: defaults), downloadGate: gate)
        appState.settings.downloadFolderPath = root
        appState.setup()
        await appState.library.load()
        gate.configure(settings: appState.settings)
        appState.downloadService.suspendAll(reason: "l3 test")      // nothing may ever spawn
        appState.wakeSettleSeconds = wakeSettle
        let net = self.net
        appState.channelListFetcher = { ref, _, _ in
            net.record(c.now, ref)
            if net.fails(ref, at: c.now) { throw ChannelSyncError.invalidChannelReference }
            return []
        }
        appState.bannerFetcher = { _, _, _ in nil }
        for n in 1...max(1, sources) where sources > 0 {
            appState.addChannel(Channel(displayName: "Source\(n)", type: .source,
                                        youtubeChannelId: l3Ref(n), folderName: "source\(n)"))
        }
    }

    func channel(_ n: Int) -> Channel? { appState.channels.first { $0.youtubeChannelId == l3Ref(n) } }

    func setSynced(_ n: Int, at date: Date?) {
        guard let idx = appState.channels.firstIndex(where: { $0.youtubeChannelId == l3Ref(n) }) else { return }
        appState.channels[idx].lastSyncedAt = date
    }

    /// Mirrors what AppDelegate wires on the gate's window edge.
    func wireWindowOpened() {
        let state = appState
        gate.onWindowOpened = { [weak self] in
            let task = Task { @MainActor in await state.windowDidOpen() }
            self?.windowTasks.append(task)
        }
    }

    /// Lets fire-and-forget work (the window task, the heartbeat's catch-up) finish.
    func quiesce() async {
        await Task.yield()
        await Task.yield()
        var spins = 0
        while appState.isAutoSyncRunning && spins < 20_000 {
            try? await Task.sleep(nanoseconds: 500_000)
            spins += 1
        }
        let tasks = windowTasks
        windowTasks = []
        for t in tasks { await t.value }
        spins = 0
        while appState.isAutoSyncRunning && spins < 20_000 {
            try? await Task.sleep(nanoseconds: 500_000)
            spins += 1
        }
    }

    /// One gate tick (reevaluate + heartbeat) `step` seconds on, like the app's timer.
    func tick(_ step: TimeInterval) async {
        clock.advance(step)
        gate.tick()
        await quiesce()
    }

    func run(until end: Date, step: TimeInterval = 120) async {
        while clock.now < end { await tick(step) }
    }

    func waitUntil(_ timeout: TimeInterval = 5, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return cond()
    }

    func teardown() async {
        gate.playerDidDisappear()
        appState.downloadService.suspendAll(reason: "l3 teardown")
        await appState.library.flushPersistence()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }
}

@MainActor
func runLifecycle3Tests() async {
    l3PolicyTests()
    await l3HealthyAlwaysOnMac()
    await l3OneDeadChannel()
    await l3SweepFreshnessRules()
    await l3WindowEdgeWakeSettle()
    await l3ClockSetBack()
    await l3LaunchLatch()
    await l3DailyWakeCatchUp()
    await l3PhantomGraceAndQuitLatch()
}

// MARK: - GL-1: the pure rule

private func l3PolicyTests() {
    suite("GL-1 AutoCheckPolicy.shouldList: fresh channels are skipped unless the sweep lists everything")
    let now = l3At(18, 12)
    let six = AutoCheckPolicy.recentlySyncedSkip
    checkEqual(six, 6 * 3600)
    check(AutoCheckPolicy.shouldList(lastSyncedAt: nil, now: now, skipSyncedWithin: six), "never synced is always due")
    check(!AutoCheckPolicy.shouldList(lastSyncedAt: now.addingTimeInterval(-3600), now: now, skipSyncedWithin: six), "1 h ago: skipped")
    check(!AutoCheckPolicy.shouldList(lastSyncedAt: now.addingTimeInterval(-six + 1), now: now, skipSyncedWithin: six), "just under 6 h: skipped")
    check(AutoCheckPolicy.shouldList(lastSyncedAt: now.addingTimeInterval(-six), now: now, skipSyncedWithin: six), "exactly 6 h: due")
    check(AutoCheckPolicy.shouldList(lastSyncedAt: now.addingTimeInterval(-9 * 3600), now: now, skipSyncedWithin: six), "9 h ago: due")
    check(AutoCheckPolicy.shouldList(lastSyncedAt: now.addingTimeInterval(3600), now: now, skipSyncedWithin: six), "a stamp in the future (clock set back) is not trusted")
    check(AutoCheckPolicy.shouldList(lastSyncedAt: now, now: now, skipSyncedWithin: 0), "skip 0 lists everything (window edge, manual)")
    check(AutoCheckPolicy.shouldList(lastSyncedAt: now.addingTimeInterval(-1), now: now, skipSyncedWithin: 0))
    checkEqual(AutoCheckPolicy.defaultSkip(forReason: "manual"), 0)
    for reason in ["launch", "library reconnected", "after playback — launch", "catch-up (heartbeat)"] {
        checkEqual(AutoCheckPolicy.defaultSkip(forReason: reason), six, "\(reason) skips what was just synced")
    }
    check(AutoCheckPolicy.staleAfter > 24 * 3600 + 3600, "a daily cadence (even a 25 h DST day) is never stale")
    // LD-1: the heartbeat and the event-driven catch-ups use different thresholds.
    check(AutoCheckPolicy.eventStaleAfter < 24 * 3600, "a Mac that wakes once a day is stale at every wake")
    check(AutoCheckPolicy.eventStaleAfter < AutoCheckPolicy.staleAfter)
    let daily: [Date?] = [now.addingTimeInterval(-24 * 3600)]
    check(!AutoCheckPolicy.isStale(lastSyncedAt: daily, now: now), "the heartbeat leaves a 24 h old channel alone (no second sweep per day)")
    check(AutoCheckPolicy.isStale(lastSyncedAt: daily, now: now, after: AutoCheckPolicy.eventStaleAfter), "a wake / day change lists it")
}

// MARK: - GL-1: an always-on Mac

@MainActor
private func l3HealthyAlwaysOnMac() async {
    suite("GL-1 healthy always-on Mac, 3 channels, 72 h: exactly one sweep per window, none at 19:00")
    let f = await L3Fixture(start: l3At(18, 12), sources: 3)
    f.wireWindowOpened()
    await f.appState.autoSyncSourceChannels(reason: "launch")          // the launch sweep at 12:00
    await f.run(until: l3At(21, 12))

    let times = f.net.sweepTimes
    let expected = [l3At(18, 12), l3At(18, 23), l3At(19, 23), l3At(20, 23)]
    checkEqual(times, expected, "launch + one sweep at each of the three window openings; got \(times.map { l3UTC.dateComponents([.day, .hour, .minute], from: $0) })")
    for t in times { checkEqual(f.net.refs(at: t).count, 3, "every sweep lists the three channels once") }
    check(f.net.log.allSatisfy { l3UTC.component(.hour, from: $0.at) == 23 || $0.at == l3At(18, 12) },
          "nothing outside the window edge (no second sweep in prime TV time)")
    await f.teardown()
}

// MARK: - GL-1: one dead channel

@MainActor
private func l3OneDeadChannel() async {
    suite("GL-1 one dead channel of three, 72 h: the healthy two are listed once per window, the dead one is retried alone")
    let f = await L3Fixture(start: l3At(18, 12), sources: 3)
    f.wireWindowOpened()
    f.net.dead = [l3Ref(3)]
    await f.appState.autoSyncSourceChannels(reason: "launch")
    await f.run(until: l3At(21, 12))

    let edgeTimes = [l3At(18, 12), l3At(18, 23), l3At(19, 23), l3At(20, 23)]
    for n in [1, 2] {
        checkEqual(f.net.times(of: l3Ref(n)), edgeTimes, "healthy channel \(n): launch + one listing per window, nothing else")
    }
    let deadTimes = f.net.times(of: l3Ref(3))
    check(edgeTimes.allSatisfy { deadTimes.contains($0) }, "the dead channel is listed with the others at the window edge")
    let extra = Set(deadTimes).subtracting(edgeTimes).sorted()
    check(extra.count >= 8, "and retried in between (\(extra.count) retries)")
    for t in extra { checkEqual(f.net.refs(at: t), [l3Ref(3)], "a catch-up retry lists only the dead channel (\(t))") }
    let gaps = zip(deadTimes, deadTimes.dropFirst()).map { $1.timeIntervalSince($0) }
    check(gaps.filter { $0 > 0 }.allSatisfy { $0 >= AutoCheckPolicy.minAttemptInterval - 1 }, "retries keep their 30 min floor")
    check(f.net.log.count <= 4 * 2 + 20, "in total \(f.net.log.count) listings in 72 h (was 48 with the 20 h rule and no freshness skip)")
    check(f.appState.channelById(f.channel(3)!.id)?.lastSyncError != nil, "the dead channel shows its error")
    check(f.channel(1)?.lastSyncError == nil && f.channel(2)?.lastSyncError == nil)
    await f.teardown()
}

// MARK: - GL-1: which channels each reason lists

@MainActor
private func l3SweepFreshnessRules() async {
    suite("GL-1 launch / reconnect skip channels synced within 6 h; manual and the window edge list everything")
    let f = await L3Fixture(start: l3At(18, 12), sources: 3)
    f.setSynced(1, at: l3At(18, 11))        // 1 h ago
    f.setSynced(2, at: l3At(18, 5))         // 7 h ago
    f.setSynced(3, at: nil)                 // never
    await f.appState.autoSyncSourceChannels(reason: "launch")
    checkEqual(f.net.log.map { $0.ref }, [l3Ref(2), l3Ref(3)], "launch: the 1 h old channel is left alone")

    f.net.clear()
    f.clock.advance(60)
    f.setSynced(1, at: l3At(18, 11))
    f.setSynced(2, at: l3At(18, 5))
    await f.appState.autoSyncSourceChannels(reason: "library reconnected")
    checkEqual(f.net.log.map { $0.ref }, [l3Ref(2)], "reconnect: only the 7 h old one (the others were just listed)")

    f.net.clear()
    await f.appState.autoSyncSourceChannels(reason: "manual")
    checkEqual(f.net.log.map { $0.ref }, [l3Ref(1), l3Ref(2), l3Ref(3)], "the manual check lists everything")

    f.net.clear()
    await f.appState.windowDidOpen()
    checkEqual(f.net.log.map { $0.ref }, [l3Ref(1), l3Ref(2), l3Ref(3)], "the window edge lists everything")
    await f.teardown()

    suite("GL-1 a sweep interrupted by the player is replayed after playback without re-listing what it finished")
    let g = await L3Fixture(start: l3At(18, 12), sources: 4)
    let gate = g.gate, net = g.net, clock = g.clock
    g.appState.channelListFetcher = { ref, _, _ in
        net.record(clock.now, ref)
        if ref == l3Ref(2) { await MainActor.run { gate.playerDidAppear() } }      // the kid taps play during channel 2
        return []
    }
    await g.appState.autoSyncSourceChannels(reason: "launch")
    checkEqual(net.log.map { $0.ref }, [l3Ref(1), l3Ref(2)], "the sweep stops after the channel in flight")
    checkEqual(g.appState.deferredAutoSyncReason ?? "", "launch")
    gate.playerDidDisappear()
    clock.advance(121)
    gate.reevaluate(reason: "grace over")                      // watching ends: the sweep is replayed
    let replayed = await g.waitUntil { net.log.count >= 4 }
    check(replayed, "replayed")
    try? await Task.sleep(nanoseconds: 100_000_000)
    checkEqual(net.log.map { $0.ref }, [l3Ref(1), l3Ref(2), l3Ref(3), l3Ref(4)], "channels 3 and 4 only: 4 listings, not 6")
    await g.teardown()

    suite("GL-1 the window edge postponed by a playing video keeps listing everything when replayed")
    let h = await L3Fixture(start: l3At(18, 22, 55), sources: 2)
    h.wireWindowOpened()
    h.setSynced(1, at: l3At(18, 21))                           // 1 h 55 min before the edge: a launch sweep would skip it
    h.setSynced(2, at: l3At(18, 21))
    h.gate.playerDidAppear()
    h.clock.now = l3At(18, 23, 5)
    h.gate.reevaluate(reason: "tick")                          // 23:00 passed under the player
    await h.quiesce()
    checkEqual(h.net.log.count, 0, "nothing while watching")
    check(h.appState.deferredAutoSyncReason != nil)
    h.clock.now = l3At(18, 23, 40)
    h.gate.playerDidDisappear()
    h.clock.advance(121)
    h.gate.reevaluate(reason: "grace over")
    let edgeReplayed = await h.waitUntil { h.net.log.count >= 2 }
    check(edgeReplayed, "the replay ran")
    checkEqual(h.net.log.map { $0.ref }.sorted(), [l3Ref(1), l3Ref(2)], "both channels, although each was synced 3 h ago")
    await h.teardown()

    suite("GL-1 the window edge arriving during a launch sweep is not dropped: it runs right after")
    let k = await L3Fixture(start: l3At(18, 23, 0), sources: 2)
    k.setSynced(1, at: l3At(18, 10))                           // due for the launch sweep (13 h)
    k.setSynced(2, at: l3At(18, 22))                           // 1 h ago: the launch sweep skips it
    let kState = k.appState, kNet = k.net, kClock = k.clock
    let kFirst = L3Counter()
    kState.channelListFetcher = { ref, _, _ in
        kNet.record(kClock.now, ref)
        if kFirst.value == 0 {
            kFirst.bump()
            // The window opens while the launch sweep is listing channel 1.
            await kState.autoSyncSourceChannels(reason: "download window opened", skipSyncedWithin: 0)
        }
        return []
    }
    await kState.autoSyncSourceChannels(reason: "launch")
    checkEqual(kNet.log.map { $0.ref }, [l3Ref(1), l3Ref(1), l3Ref(2)], "launch listed channel 1; the edge then listed everything")
    await k.teardown()
}

// MARK: - GL-2: the window edge waits for the network after a wake

@MainActor
private func l3WindowEdgeWakeSettle() async {
    suite("GL-2 wake at 23:30 with the network back 40 s later: the edge sweep waits out the 45 s settle")
    let f = await L3Fixture(start: l3At(18, 22), sources: 3, wakeSettle: 45)
    f.wireWindowOpened()
    for n in 1...3 { f.setSynced(n, at: l3At(17, 23, 5)) }     // last night's check
    let sleeps = L3Counter()
    let clock = f.clock
    f.appState.settleSleeper = { seconds in sleeps.add(seconds); clock.advance(seconds) }
    f.net.downUntil = l3At(18, 23, 30).addingTimeInterval(40)
    f.clock.now = l3At(18, 23, 30)                              // the Mac wakes with the window already open
    f.appState.lastWakeAt = f.clock.now
    f.gate.reevaluate(reason: "wake")
    await f.quiesce()
    checkEqual(sleeps.recorded, [45], "slept the whole settle")
    checkEqual(f.net.sweepTimes, [l3At(18, 23, 30, 45)], "one sweep, after the settle")
    checkEqual(f.net.refs(at: l3At(18, 23, 30, 45)).count, 3)
    check((1...3).allSatisfy { f.channel($0)?.lastSyncError == nil && f.channel($0)?.lastSyncedAt == l3At(18, 23, 30, 45) },
          "no channel carries an error from a dead network, all are stamped")
    await f.teardown()

    suite("GL-2 a network that stays down for 90 s: the first sweep fails, the catch-up still checks inside the window")
    let g = await L3Fixture(start: l3At(18, 22), sources: 3, wakeSettle: 45)
    g.wireWindowOpened()
    for n in 1...3 { g.setSynced(n, at: l3At(17, 23, 5)) }
    let gClock = g.clock
    g.appState.settleSleeper = { seconds in gClock.advance(seconds) }
    g.net.downUntil = l3At(18, 23, 30).addingTimeInterval(90)
    g.clock.now = l3At(18, 23, 30)
    g.appState.lastWakeAt = g.clock.now
    g.gate.reevaluate(reason: "wake")
    await g.quiesce()
    checkEqual(g.net.sweepTimes, [l3At(18, 23, 30, 45)], "the first sweep hit the dead network")
    check((1...3).allSatisfy { g.channel($0)?.lastSyncError != nil && g.channel($0)?.lastSyncedAt == l3At(17, 23, 5) })
    await g.run(until: l3At(19, 4, 30))
    let retry = g.net.sweepTimes.dropFirst().first
    check(retry != nil && retry! < l3At(19, 4), "retried inside the window, not the next day: \(String(describing: retry))")
    check((1...3).allSatisfy { g.channel($0)?.lastSyncError == nil && g.channel($0)?.lastSyncedAt != nil && g.channel($0)!.lastSyncedAt! > l3At(18, 23, 40) })
    await g.teardown()

    suite("GL-2 no settle on an awake Mac, a wake long ago, or a clock set back past the wake")
    let h = await L3Fixture(start: l3At(18, 22, 58), sources: 1, wakeSettle: 45)
    h.wireWindowOpened()
    let hSleeps = L3Counter()
    h.appState.settleSleeper = { seconds in hSleeps.add(seconds) }
    await h.tick(120)                                          // 23:00: an awake Mac (no wake on record)
    checkEqual(hSleeps.recorded, [], "no wake, no wait")
    checkEqual(h.net.sweepTimes, [l3At(18, 23, 0)], "the sweep ran at the edge")
    await h.appState.windowDidOpen()
    h.appState.lastWakeAt = h.clock.now.addingTimeInterval(-7200)
    await h.appState.windowDidOpen()
    checkEqual(hSleeps.recorded, [], "a wake two hours ago is long settled")
    h.appState.lastWakeAt = h.clock.now.addingTimeInterval(3600)
    await h.appState.windowDidOpen()
    checkEqual(hSleeps.recorded, [], "a clock set back counts as settled")
    h.appState.lastWakeAt = h.clock.now.addingTimeInterval(-10)
    await h.appState.windowDidOpen()
    checkEqual(hSleeps.recorded, [35], "10 s after a wake: only the remaining 35 s")
    await h.teardown()

    suite("GL-2 a video that starts during the settle: the edge sweep re-checks and postpones itself")
    let k = await L3Fixture(start: l3At(18, 23, 30), sources: 2, wakeSettle: 45)
    let kGate = k.gate, kClock = k.clock
    k.appState.settleSleeper = { seconds in
        kClock.advance(seconds)
        await MainActor.run { kGate.playerDidAppear() }
    }
    k.appState.lastWakeAt = k.clock.now
    await k.appState.windowDidOpen()
    checkEqual(k.net.log.count, 0, "nothing was listed under the player")
    check(k.appState.deferredAutoSyncReason != nil, "postponed, not lost")
    await k.teardown()
}

// MARK: - GL-3: a clock set back must not revive "watching"

@MainActor
private func l3ClockSetBack() async {
    suite("GL-3 the grace is over, the clock is set back 1 h and 12 h: the gate is not 'watching' and nothing is killed")
    let f = await L3Fixture(start: l3At(19, 1, 50), sources: 0)
    var changes: [(DownloadGateState, DownloadGateState)] = []
    f.appState.onGateVerdictChanged = { old, new in changes.append((old, new)) }
    check(f.gate.state.allowsDownloads, "01:50 is inside the window")
    f.gate.playerDidAppear()
    check(f.gate.isWatching)
    f.clock.now = l3At(19, 2, 0)
    f.gate.playerDidDisappear()                                // the show ends at 02:00
    f.clock.now = l3At(19, 2, 5)
    f.gate.reevaluate(reason: "tick")                          // grace over
    check(!f.gate.isWatching)
    check(f.gate.state.allowsDownloads, "open again")
    changes.removeAll()

    f.clock.now = l3At(19, 1, 5)                               // the owner corrects the clock: 1 h back
    f.gate.reevaluate(reason: "clock change")
    check(!f.gate.isWatching, "1 h back: not watching")
    check(f.gate.state.allowsDownloads, "still open (01:05 is inside the window)")
    check(f.gate.evaluateNow().allowsDownloads)
    checkEqual(changes.count, 0, "no verdict change, so a running download is not killed")
    check(!f.appState.launchLatch.isBlocked, "helpers may still start")
    check(f.gate.bridgePayload(pending: 0, active: 0, failed: 0, lastFinishedAt: nil, volumeName: nil)["graceEndsAt"] == nil,
          "no grace is advertised to the parent")
    check(f.gate.nextTransition.map { $0 < l3At(19, 4, 5) } ?? false, "the next transition is the window's end, not a phantom grace end")

    f.clock.now = l3At(18, 14, 5)                              // 12 h back (and a different day part)
    f.gate.reevaluate(reason: "clock change")
    check(!f.gate.isWatching, "12 h back: not watching")
    if case .pausedWatching = f.gate.state { check(false, "must not be pausedWatching") }
    check(!f.appState.launchLatch.isBlocked)

    f.clock.now = l3At(19, 2, 30)
    f.gate.reevaluate(reason: "clock change")
    check(f.gate.state.allowsDownloads, "and the window verdict follows the clock again")
    f.gate.playerDidAppear()                                   // a visible player is watching whatever the clock says
    f.clock.now = l3At(17, 3, 0)
    check(f.gate.isWatching, "visible player: watching")
    await f.teardown()
}

// MARK: - LD-1: a Mac that wakes once a day is listed at every wake

@MainActor
private func l3DailyWakeCatchUp() async {
    suite("LD-1 a Mac that wakes once a day at the same time is listed at every wake, not every other day")
    // Channels last listed 24 h ago; the Mac wakes at 17:00 outside the window.
    let f = await L3Fixture(start: l3At(19, 17, 0), sources: 2)
    f.setSynced(1, at: l3At(18, 17, 0))
    f.setSynced(2, at: l3At(18, 17, 0))
    await f.tick(120)
    await f.tick(120)
    checkEqual(f.net.log.count, 0, "the heartbeat alone does not sweep a 24 h old channel (no evening double sweep)")
    f.appState.systemDidWake()
    let listed = await f.waitUntil(5) { f.net.log.count >= 2 }
    await f.quiesce()
    check(listed, "the wake lists both channels")
    checkEqual(Set(f.net.log.map { $0.ref }), Set([l3Ref(1), l3Ref(2)]))
    checkEqual(f.net.sweepTimes.count, 1, "one sweep")
    await f.teardown()

    suite("LD-1 the day change catch-up is event-driven too; a channel synced 3 h ago is left alone")
    let g = await L3Fixture(start: l3At(20, 0, 5), sources: 2)
    g.setSynced(1, at: l3At(19, 0, 5))                          // 24 h ago
    g.setSynced(2, at: l3At(19, 21, 5))                         // 3 h ago
    g.appState.calendarDayDidChange()
    let ran = await g.waitUntil(5) { g.net.log.count >= 1 }
    await g.quiesce()
    check(ran)
    checkEqual(g.net.log.map { $0.ref }, [l3Ref(1)], "only the overdue channel is listed")
    await g.teardown()
}

// MARK: - LD-2 / LD-3: a phantom grace and the quit latch

@MainActor
private func l3PhantomGraceAndQuitLatch() async {
    suite("LD-2 a clock set back past the close time forgets it: the wrong clock catching up does not revive the grace")
    let f = await L3Fixture(start: l3At(19, 1, 50), sources: 0)
    f.gate.playerDidAppear()
    f.clock.now = l3At(19, 2, 0)
    f.gate.playerDidDisappear()
    f.clock.now = l3At(19, 2, 5)
    f.gate.reevaluate(reason: "tick")
    check(!f.gate.isWatching)
    f.clock.now = l3At(19, 1, 0)                                // the owner corrects the clock
    f.gate.reevaluate(reason: "clock change")
    check(!f.gate.isWatching)
    var changes = 0
    f.appState.onGateVerdictChanged = { _, _ in changes += 1 }
    f.clock.now = l3At(19, 2, 0, 30)                            // an hour later the wrong clock reaches 02:00:30 again
    f.gate.reevaluate(reason: "tick")
    check(!f.gate.isWatching, "no phantom 120 s of watching")
    check(f.gate.state.allowsDownloads, "still open")
    check(!f.appState.launchLatch.isBlocked, "helpers may start")
    checkEqual(changes, 0, "nothing was killed")
    await f.teardown()

    suite("LD-3 the quit latch stays closed whatever the gate does during the exit pump")
    let g = await L3Fixture(start: l3At(19, 1, 50), sources: 0)
    check(!g.appState.launchLatch.isBlocked)
    g.appState.markQuitting()
    check(g.appState.launchLatch.isBlocked, "closed at quit")
    g.gate.setFreeBytes(1)                                      // a verdict change refreshes the latch
    g.gate.reevaluate(reason: "tick")
    g.appState.refreshLaunchLatch()
    g.appState.gateHeartbeat()
    check(g.appState.launchLatch.isBlocked, "still closed after verdict changes, the heartbeat and an explicit refresh")
    await g.teardown()
}

// MARK: - PS-1: the launch latch

@MainActor
private func l3LaunchLatch() async {
    suite("PS-1 the latch closes with the player (before the engine reacts), stays closed through the grace and opens after it")
    let f = await L3Fixture(start: l3At(18, 12), sources: 1)
    let latch = f.appState.launchLatch
    check(!latch.isBlocked, "open at rest")
    var latchSeenByShell: Bool?
    f.appState.onGateVerdictChanged = { _, _ in latchSeenByShell = latch.isBlocked }
    f.gate.playerDidAppear()
    check(latch.isBlocked, "closed by the time playerDidAppear returns")
    check(latchSeenByShell == true, "already closed when the shell hears about the verdict")
    f.gate.playerDidDisappear()
    check(latch.isBlocked, "the 120 s grace still counts")
    check(!latch.mayLaunch(), "mayLaunch is what ShellRunner reads")
    f.clock.advance(121)
    f.gate.reevaluate(reason: "grace over")
    check(!latch.isBlocked && latch.mayLaunch(), "open once the grace is over")
    await f.teardown()

    suite("PS-1 the published verdict lags (grace over, no tick yet): the player appearing again still closes the latch")
    let g = await L3Fixture(start: l3At(18, 12), sources: 0)
    let gLatch = g.appState.launchLatch
    g.gate.playerDidAppear()
    g.gate.playerDidDisappear()
    g.clock.advance(121)                                       // grace over, but nobody re-evaluated the gate
    g.appState.gateHeartbeat()                                 // the heartbeat re-reads the latch from the clock
    check(!gLatch.isBlocked, "the heartbeat opens it when the grace is over")
    if case .pausedWatching = g.gate.state {} else { check(false, "the published verdict is still the old 'watching'") }
    g.gate.playerDidAppear()                                   // verdict unchanged: only onPlayerAppeared fires
    check(gLatch.isBlocked, "closed through the onPlayerAppeared path")
    await g.teardown()

    suite("PS-1 a helper that tries to start after the player appeared is refused (real processes)")
    if FileManager.default.isExecutableFile(atPath: "/bin/sleep") && FileManager.default.isExecutableFile(atPath: "/bin/sh") {
        let h = await L3Fixture(start: l3At(18, 12), sources: 1)
        let hLatch = h.appState.launchLatch
        let marker = h.dir.appendingPathComponent("spawned-marker").path
        let running = Task { () -> String in
            do {
                _ = try await ShellRunner.run("/bin/sleep", args: ["30"], timeout: 40,
                                              registry: ProcessRegistry.maintenance, background: true,
                                              shouldLaunch: hLatch.mayLaunch)
                return "finished"
            } catch ShellError.cancelled {
                return "cancelled"
            } catch {
                return "error: \(error)"
            }
        }
        let up = await h.waitUntil(5) { ProcessRegistry.maintenance.count == 1 }
        check(up, "a class-B helper is running")
        h.gate.playerDidAppear()                               // the kid taps play: the helper dies
        let outcome = await running.value
        checkEqual(outcome, "cancelled", "the running helper was stopped as a deliberate stop")
        var refused = false
        do {
            _ = try await ShellRunner.run("/bin/sh", args: ["-c", "touch '\(marker)'"], timeout: 10,
                                          registry: ProcessRegistry.maintenance, background: true,
                                          shouldLaunch: hLatch.mayLaunch)
        } catch ShellError.cancelled { refused = true } catch { check(false, "unexpected \(error)") }
        check(refused, "a helper started a moment after the player appeared is refused")
        check(!FileManager.default.fileExists(atPath: marker), "and nothing was spawned")
        check(ProcessRegistry.maintenance.isEmpty, "the registry is empty")

        // Control: once the grace is over the very same call runs.
        h.gate.playerDidDisappear()
        h.clock.advance(121)
        h.gate.reevaluate(reason: "grace over")
        _ = try? await ShellRunner.run("/bin/sh", args: ["-c", "touch '\(marker)'"], timeout: 10,
                                       registry: ProcessRegistry.maintenance, background: true,
                                       shouldLaunch: hLatch.mayLaunch)
        check(FileManager.default.fileExists(atPath: marker), "control: it starts when nobody is watching")
        await h.teardown()
    } else {
        skipScenario("needs /bin/sleep and /bin/sh")
    }

    suite("PS-1 channel listing: the player appears between the isWatching check and the spawn -> deferred, nothing recorded")
    let k = await L3Fixture(start: l3At(18, 12), sources: 2)
    let kNet = k.net, kClock = k.clock
    k.appState.channelListFetcher = nil
    k.appState.gatedChannelListFetcher = { ref, _, _, mayLaunch in
        // What ShellRunner does right before exec.
        guard mayLaunch() else { throw ShellError.cancelled }
        kNet.record(kClock.now, ref)
        return []
    }
    k.appState.launchLatch.setBlocked(true)                    // the gate says "not watching", the latch already says "watching"
    check(!k.gate.isWatching, "the isWatching check passes")
    await k.appState.autoSyncSourceChannels(reason: "launch")
    checkEqual(kNet.log.count, 0, "no helper was started")
    check((1...2).allSatisfy { k.channel($0)?.lastSyncError == nil }, "no error is recorded against a channel")
    check((1...2).allSatisfy { k.channel($0)?.lastSyncedAt == nil }, "no lastSyncedAt stamp")
    check(k.appState.deferredAutoSyncReason != nil, "the sweep is postponed, not lost")
    check(k.appState.syncingChannelIds.isEmpty)
    // Nobody is actually watching: the latch was a moment behind. The heartbeat re-reads it and replays.
    k.clock.advance(60)
    k.gate.tick()
    let replayed = await k.waitUntil { kNet.log.count == 2 }
    check(replayed, "the heartbeat replays the postponed sweep once the latch is open again")
    check((1...2).allSatisfy { k.channel($0)?.lastSyncedAt != nil && k.channel($0)?.lastSyncError == nil })
    check(!k.appState.launchLatch.isBlocked)
    await k.teardown()

    suite("PS-1 manual single-channel sync under a closed latch: no error, no stamp")
    let m = await L3Fixture(start: l3At(18, 12), sources: 1)
    m.appState.channelListFetcher = nil
    m.appState.gatedChannelListFetcher = { _, _, _, mayLaunch in
        guard mayLaunch() else { throw ShellError.cancelled }
        return []
    }
    m.appState.launchLatch.setBlocked(true)
    await m.appState.syncChannel(m.channel(1)!)
    check(m.channel(1)?.lastSyncError == nil && m.channel(1)?.lastSyncedAt == nil)
    check(m.appState.deferredAutoSyncReason != nil)
    await m.teardown()

    suite("PS-1 banner: refused at the last moment under a closed latch, nothing recorded; fetched when open")
    let b = await L3Fixture(start: l3At(18, 12), sources: 1)
    let bannerCalls = L3Counter()
    b.appState.gatedBannerFetcher = { _, _, _, mayLaunch in
        guard mayLaunch() else { throw ShellError.cancelled }
        bannerCalls.bump()
        return "/tmp/l3-banner.jpg"
    }
    b.appState.bannerFetcher = nil
    b.appState.launchLatch.setBlocked(true)
    await b.appState.syncChannel(b.channel(1)!)
    checkEqual(bannerCalls.value, 0, "no banner helper started")
    check(b.channel(1)?.lastSyncedAt != nil && b.channel(1)?.lastSyncError == nil, "the listing itself was fine and is stamped")
    checkEqual(b.channel(1)?.bannerPath ?? "x", "", "no banner recorded")
    check(b.appState.deferredAutoSyncReason == nil, "the banner is simply retried by the next sync")
    b.appState.launchLatch.setBlocked(false)
    await b.appState.syncChannel(b.channel(1)!)
    checkEqual(bannerCalls.value, 1, "control: the next sync fetches it")
    checkEqual(b.channel(1)?.bannerPath ?? "", "/tmp/l3-banner.jpg")
    await b.teardown()

    suite("PS-1 thumbnail loop: refused at the last moment under a closed latch, kept for later; runs when open")
    let t = await L3Fixture(start: l3At(18, 12), sources: 1)
    let ch = t.channel(1)!
    let vdir = ch.videosPath(rootFolder: t.root)
    try? FileManager.default.createDirectory(atPath: vdir, withIntermediateDirectories: true)
    for i in 1...3 {
        let path = vdir + "/lt\(String(format: "%09d", i))-\(String(format: "%08X", i)).mp4"
        _ = FileManager.default.createFile(atPath: path, contents: Data(repeating: 0x41, count: 70_000))
        t.appState.addVideo(Video(id: UUID(uuidString: String(format: "%08X-0000-0000-0000-000000000003", i))!,
                                  channelId: ch.id, youtubeVideoId: "lt\(String(format: "%09d", i))", title: "v\(i)",
                                  localFilePath: path, downloadState: .ready, downloadProgress: 1))
    }
    let extracted = L3Counter()
    t.appState.maintenance.thumbnailExtractor = { _, dest, mayLaunch in
        guard mayLaunch() else { throw ShellError.cancelled }      // what ThumbnailService.extract does
        extracted.bump()
        _ = FileManager.default.createFile(atPath: dest, contents: Data(repeating: 0x42, count: 300))
    }
    t.appState.launchLatch.setBlocked(true)
    let scan = await t.appState.maintenance.verify(requeueMissing: true)
    checkEqual(scan.thumbnailsQueuedForRegeneration, 3)
    let parked = await t.waitUntil { t.appState.maintenance.hasDeferredWork }
    check(parked, "the loop kept its work")
    checkEqual(extracted.value, 0, "no ffmpeg was started")
    // Nobody is watching: the latch was a moment behind and no gate change will replay the
    // loop. The next heartbeat re-reads the latch and resumes it.
    t.clock.advance(60)
    t.gate.tick()
    let done = await t.waitUntil { extracted.value == 3 && !t.appState.maintenance.hasDeferredWork }
    check(done, "control: the heartbeat resumes it, all three thumbnails are made (\(extracted.value))")
    await t.appState.library.flushPersistence()
    await t.teardown()
}
