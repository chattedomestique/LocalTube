import Foundation

// DownloadGate with an injected clock. Nothing here sleeps or spins a
// RunLoop: every transition is driven through reevaluate(reason:).

private final class GateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Date
    init(_ start: Date) { t = start }
    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return t }
        set { lock.lock(); t = newValue; lock.unlock() }
    }
    func advance(_ s: TimeInterval) { now = now.addingTimeInterval(s) }
}

private func gateNY() -> Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "America/New_York") ?? TimeZone(secondsFromGMT: -18_000) ?? c.timeZone
    return c
}

private func at(_ h: Int, _ m: Int, _ s: Int = 0, day: Int = 15) -> Date {
    let comps = DateComponents(year: 2026, month: 1, day: day, hour: h, minute: m, second: s)
    return gateNY().date(from: comps) ?? Date(timeIntervalSince1970: 0)
}

private func isoString(_ d: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: d)
}

private let GB: Int64 = 1_073_741_824

private struct Probe {
    var changes: [(DownloadGateState, DownloadGateState)] = []
    var opened = 0
}

/// Builds a gate on the fake clock and records callbacks into `probe`.
@MainActor
private func makeGate(_ clock: GateClock, probe: ProbeBox) -> DownloadGate {
    let cal = gateNY()
    let g = DownloadGate(now: { clock.now }, calendar: { cal })
    g.onStateChange = { old, new in probe.value.changes.append((old, new)) }
    g.onWindowOpened = { probe.value.opened += 1 }
    return g
}

private final class ProbeBox { var value = Probe() }

func runDownloadGateTests() {
    MainActor.assumeIsolated {
        failClosedBeforeConfigure()
        windowTransitions()
        watchingBeatsWindow()
        idempotentPlayerSignals()
        pausesAndRecoveries()
        clockJumps()
        scheduleDisabled()
        timerLifecycle()
        payloadAndDescribe()
        windowEdgeIsIndependentOfHolds()
        lowDiskHysteresis()
        playerAppearedAlwaysReachesTheEngine()
        heartbeatHook()
    }
}

@MainActor
private func failClosedBeforeConfigure() {
    suite("Gate fails closed until configure")
    let clock = GateClock(at(23, 30))   // inside the default window
    let probe = ProbeBox()
    let g = makeGate(clock, probe: probe)
    checkEqual(g.evaluateNow(), .closedOutsideWindow(opensAt: nil))
    checkEqual(g.state, .closedOutsideWindow(opensAt: nil))
    check(g.nextTransition == nil)
    check(g.nextWindowOpen == nil)

    // Other inputs before configure still cannot open it.
    g.setLibraryAvailable(true)
    g.setDependencies(.ok)
    g.setFreeBytes(100 * GB)
    g.reevaluate(reason: "test")
    checkEqual(g.evaluateNow(), .closedOutsideWindow(opensAt: nil))
    check(!g.evaluateNow().allowsDownloads)
    checkEqual(probe.value.opened, 0)

    // First configure inside the window opens it, but it is not "a window opening".
    g.configure(settings: AppSettings())
    if case .open(let closes) = g.evaluateNow() {
        checkEqual(closes, at(4, 0, day: 16))
    } else {
        check(false, "23:30 must be open after configure")
    }
    checkEqual(probe.value.changes.count, 1, "one transition published")
    checkEqual(probe.value.opened, 0, "first verdict after configure is not a window opening")
}

@MainActor
private func windowTransitions() {
    suite("Gate window open / close")
    let clock = GateClock(at(12, 0))
    let probe = ProbeBox()
    let g = makeGate(clock, probe: probe)
    g.configure(settings: AppSettings())
    checkEqual(g.state, .closedOutsideWindow(opensAt: at(23, 0)))
    checkEqual(g.nextTransition, at(23, 0))
    checkEqual(g.nextWindowOpen, at(23, 0))
    let afterConfigure = probe.value.changes.count

    clock.now = at(22, 59, 59)
    g.reevaluate(reason: "tick")
    check(!g.state.allowsDownloads)
    checkEqual(probe.value.opened, 0)

    clock.now = at(23, 0)
    g.reevaluate(reason: "tick")
    checkEqual(g.state, .open(closesAt: at(4, 0, day: 16)))
    checkEqual(probe.value.opened, 1, "onWindowOpened fires once on closed -> open")
    checkEqual(probe.value.changes.count, afterConfigure + 1)

    g.reevaluate(reason: "tick")
    g.reevaluate(reason: "tick")
    checkEqual(probe.value.opened, 1, "no repeat while it stays open")
    checkEqual(probe.value.changes.count, afterConfigure + 1, "no repeat transitions")

    checkEqual(g.nextTransition, at(4, 0, day: 16), "next change is the close")
    clock.now = at(3, 59, 59, day: 16)
    g.reevaluate(reason: "tick")
    check(g.state.allowsDownloads)
    clock.now = at(4, 0, day: 16)
    g.reevaluate(reason: "tick")
    checkEqual(g.state, .closedOutsideWindow(opensAt: at(23, 0, day: 16)))
    if let last = probe.value.changes.last {
        check(last.0.allowsDownloads && !last.1.allowsDownloads, "open -> closed published")
    }
    checkEqual(probe.value.opened, 1)

    // Next night fires again.
    clock.now = at(23, 0, day: 16)
    g.reevaluate(reason: "tick")
    checkEqual(probe.value.opened, 2)
}

@MainActor
private func watchingBeatsWindow() {
    suite("Gate: watching beats window, grace end is a transition")
    let clock = GateClock(at(23, 30))
    let probe = ProbeBox()
    let g = makeGate(clock, probe: probe)
    g.configure(settings: AppSettings())
    check(g.state.allowsDownloads)

    g.playerDidAppear()
    checkEqual(g.evaluateNow(), .pausedWatching, "player visible pauses immediately")
    checkEqual(g.state, .pausedWatching)
    check(g.isPlayerVisible)
    check(g.isWatching)
    if let last = probe.value.changes.last {
        check(last.0.allowsDownloads && last.1 == .pausedWatching, "onStateChange fired synchronously")
    }

    clock.advance(3600)   // an hour of film inside the window
    g.reevaluate(reason: "tick")
    checkEqual(g.state, .pausedWatching)

    let closedAt = clock.now
    g.playerDidDisappear()
    check(!g.isPlayerVisible, "isPlayerVisible has no grace")
    check(g.isWatching, "grace keeps isWatching true")
    checkEqual(g.state, .pausedWatching)
    checkEqual(g.nextTransition, closedAt.addingTimeInterval(120), "grace end is the next transition")

    clock.advance(119)
    g.reevaluate(reason: "tick")
    checkEqual(g.state, .pausedWatching, "119 s: still paused")
    let opensBefore = probe.value.opened
    clock.advance(1)
    g.reevaluate(reason: "tick")
    check(g.state.allowsDownloads, "120 s: resumes")
    check(!g.isWatching)
    checkEqual(probe.value.opened, opensBefore, "resume after watching is not a window opening")

    // Watching at the moment the window opens: nothing starts, but the window
    // DID open, so the nightly check is signalled (LC-2: it used to be lost
    // because the verdict never went closed -> open). It is signalled once, at
    // the edge; the end of the pause is not a second opening.
    let clock2 = GateClock(at(22, 55))
    let probe2 = ProbeBox()
    let g2 = makeGate(clock2, probe: probe2)
    g2.configure(settings: AppSettings())
    g2.playerDidAppear()
    clock2.now = at(23, 5)
    g2.reevaluate(reason: "tick")
    checkEqual(g2.state, .pausedWatching)
    check(g2.nextWindowOpen != nil, "next window still reported while watching")
    checkEqual(probe2.value.opened, 1, "the window opened under the player: the nightly check is signalled")
    g2.playerDidDisappear()
    clock2.advance(120)
    g2.reevaluate(reason: "tick")
    check(g2.state.allowsDownloads)
    checkEqual(probe2.value.opened, 1, "pausedWatching -> open is not a second window opening")
}

@MainActor
private func idempotentPlayerSignals() {
    suite("Gate: player signals are idempotent")
    let clock = GateClock(at(23, 30))
    let probe = ProbeBox()
    let g = makeGate(clock, probe: probe)
    g.configure(settings: AppSettings())
    g.playerDidAppear()
    let n = probe.value.changes.count
    g.playerDidAppear()
    checkEqual(probe.value.changes.count, n, "second appear publishes nothing")

    g.playerDidDisappear()
    clock.advance(100)
    g.playerDidDisappear()   // must NOT restart the grace
    clock.advance(20)
    g.reevaluate(reason: "tick")
    check(g.state.allowsDownloads, "grace measured from the first disappear (120 s total)")

    // Appear during grace cancels it.
    g.playerDidAppear()
    g.playerDidDisappear()
    clock.advance(60)
    g.playerDidAppear()
    clock.advance(600)
    g.reevaluate(reason: "tick")
    checkEqual(g.state, .pausedWatching)
    check(g.nextTransition == nil || g.nextTransition == at(4, 0, day: 16), "no grace end while visible")
}

@MainActor
private func pausesAndRecoveries() {
    suite("Gate: library / dependencies / disk holds")
    let clock = GateClock(at(23, 30))
    let probe = ProbeBox()
    let g = makeGate(clock, probe: probe)
    g.configure(settings: AppSettings())
    check(g.state.allowsDownloads)

    g.setLibraryAvailable(false)
    checkEqual(g.state, .pausedLibraryUnavailable)
    g.setDependencies(.missing(["yt-dlp", "ffmpeg"]))
    checkEqual(g.state, .pausedLibraryUnavailable, "library outranks deps")
    g.setLibraryAvailable(true)
    checkEqual(g.state, .pausedDependencies(missing: ["yt-dlp", "ffmpeg"]))
    g.setDependencies(.unknown)
    check(g.state.allowsDownloads, "unknown deps never block")
    g.setFreeBytes(2 * GB)
    checkEqual(g.state, .pausedLowDisk(freeBytes: 2 * GB, neededBytes: 5 * GB))
    g.setFreeBytes(nil)
    check(g.state.allowsDownloads, "nil free space never blocks")
    let opens = probe.value.opened
    g.setFreeBytes(50 * GB)
    check(g.state.allowsDownloads)
    checkEqual(probe.value.opened, opens, "recovery from a hold is not a window opening")

    // Reconfigure the floor.
    var s = AppSettings()
    s.minFreeDiskGB = 100
    g.configure(settings: s)
    checkEqual(g.state, .pausedLowDisk(freeBytes: 50 * GB, neededBytes: 100 * GB))
}

@MainActor
private func clockJumps() {
    suite("Gate: heartbeat re-derives after a clock jump")
    let clock = GateClock(at(23, 30))
    let probe = ProbeBox()
    let g = makeGate(clock, probe: probe)
    g.configure(settings: AppSettings())
    check(g.state.allowsDownloads)

    // The Mac slept through 04:00 and no timer fired: `state` is stale but
    // evaluateNow() (what DownloadService reads) is not.
    clock.now = at(9, 0, day: 16)
    check(g.state.allowsDownloads, "published state is stale until a tick")
    check(!g.evaluateNow().allowsDownloads, "evaluateNow recomputes from now()")
    g.reevaluate(reason: "wake")
    checkEqual(g.state, .closedOutsideWindow(opensAt: at(23, 0, day: 16)))

    // Clock set back into the window re-opens it (and counts as a window opening).
    let opens = probe.value.opened
    clock.now = at(2, 0, day: 16)
    g.reevaluate(reason: "clock change")
    check(g.state.allowsDownloads)
    checkEqual(probe.value.opened, opens + 1)

    // Timezone change: same instant, different local time.
    var london = Calendar(identifier: .gregorian)
    london.timeZone = TimeZone(identifier: "Europe/London") ?? london.timeZone
    let tzBox = CalendarBox(gateNY())
    let g2 = DownloadGate(now: { clock.now }, calendar: { tzBox.value })
    g2.configure(settings: AppSettings())
    clock.now = ISO("2026-01-16T03:30:00Z")
    g2.reevaluate(reason: "tick")
    check(!g2.state.allowsDownloads, "22:30 EST closed")
    tzBox.value = london
    g2.reevaluate(reason: "timezone change")
    check(g2.state.allowsDownloads, "03:30 GMT open")
}

private final class CalendarBox: @unchecked Sendable {
    var value: Calendar
    init(_ c: Calendar) { value = c }
}

private func ISO(_ s: String) -> Date {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s) ?? Date(timeIntervalSince1970: 0)
}

@MainActor
private func scheduleDisabled() {
    suite("Gate: schedule disabled / custom window")
    let clock = GateClock(at(12, 0))
    let probe = ProbeBox()
    let g = makeGate(clock, probe: probe)
    var s = AppSettings()
    s.downloadScheduleEnabled = false
    g.configure(settings: s)
    checkEqual(g.state, .open(closesAt: nil))
    check(g.nextWindowOpen == nil, "no next window without a schedule")
    check(g.nextTransition == nil)
    g.playerDidAppear()
    checkEqual(g.state, .pausedWatching, "watching still pauses with no schedule")
    g.playerDidDisappear()
    clock.advance(120)
    g.reevaluate(reason: "tick")
    checkEqual(g.state, .open(closesAt: nil))

    // Custom same-day window 13:00-15:00.
    let c2 = GateClock(at(12, 0))
    let g2 = makeGate(c2, probe: ProbeBox())
    var custom = AppSettings()
    custom.downloadWindowStartMinute = 13 * 60
    custom.downloadWindowEndMinute = 15 * 60
    g2.configure(settings: custom)
    checkEqual(g2.state, .closedOutsideWindow(opensAt: at(13, 0)))
    c2.now = at(14, 0)
    g2.reevaluate(reason: "tick")
    checkEqual(g2.state, .open(closesAt: at(15, 0)))
}

@MainActor
private func timerLifecycle() {
    suite("Gate: start/stop are idempotent and RunLoop-free logic is unaffected")
    let clock = GateClock(at(12, 0))
    let g = makeGate(clock, probe: ProbeBox())
    g.configure(settings: AppSettings())
    g.start()
    g.start()
    g.playerDidAppear()      // re-arms the timer internally
    g.playerDidDisappear()
    g.stop()
    g.stop()
    clock.now = at(23, 30)
    g.reevaluate(reason: "manual")
    check(g.state.allowsDownloads || g.state == .pausedWatching, "reevaluate works with the timer stopped")
}

@MainActor
private func payloadAndDescribe() {
    suite("Gate: bridgePayload and describe")
    let clock = GateClock(at(12, 0))
    let g = makeGate(clock, probe: ProbeBox())
    g.configure(settings: AppSettings())

    let p = g.bridgePayload(pending: 12, active: 0, failed: 1, lastFinishedAt: nil, volumeName: nil)
    checkEqual(p["kind"] as? String, "outsideWindow")
    checkEqual(p["reason"] as? String, "Downloads start at 11:00 PM")
    checkEqual(p["opensAt"] as? String, "2026-01-16T04:00:00Z", "ISO8601, no fractional seconds, GMT")
    checkEqual(p["nextOpensAt"] as? String, "2026-01-16T04:00:00Z")
    checkEqual(p["scheduleEnabled"] as? Bool, true)
    checkEqual(p["windowStartMinute"] as? Int, 1380)
    checkEqual(p["windowEndMinute"] as? Int, 240)
    checkEqual(p["pending"] as? Int, 12)
    checkEqual(p["active"] as? Int, 0)
    checkEqual(p["failed"] as? Int, 1)
    for k in ["closesAt", "graceEndsAt", "lastFinishedAt", "volumeName", "missing", "freeBytes", "neededBytes"] {
        check(p[k] == nil, "\(k) omitted")
    }
    check(JSONSerialization.isValidJSONObject(p), "payload is JSON-serialisable")

    // Open: closesAt, lastFinishedAt, volume.
    clock.now = at(23, 30)
    let last = at(3, 0, day: 14)
    let o = g.bridgePayload(pending: 3, active: 2, failed: 0, lastFinishedAt: last, volumeName: "Media")
    checkEqual(o["kind"] as? String, "open")
    checkEqual(o["closesAt"] as? String, "2026-01-16T09:00:00Z")
    checkEqual(o["lastFinishedAt"] as? String, "2026-01-14T08:00:00Z")
    checkEqual(o["volumeName"] as? String, "Media")
    checkEqual(o["reason"] as? String, "Downloading until 4:00 AM")
    check(o["opensAt"] == nil)

    // Watching + grace.
    g.playerDidAppear()
    let w = g.bridgePayload(pending: 3, active: 0, failed: 0, lastFinishedAt: nil, volumeName: nil)
    checkEqual(w["kind"] as? String, "watching")
    check(w["graceEndsAt"] == nil, "no grace while visible")
    check(w["nextOpensAt"] != nil, "nextOpensAt still present while watching")
    g.playerDidDisappear()
    let gr = g.bridgePayload(pending: 3, active: 0, failed: 0, lastFinishedAt: nil, volumeName: nil)
    checkEqual(gr["kind"] as? String, "watching")
    checkEqual(gr["graceEndsAt"] as? String, isoString(at(23, 32)))

    // Hold kinds.
    clock.advance(200)
    g.setLibraryAvailable(false)
    checkEqual(g.bridgePayload(pending: 0, active: 0, failed: 0, lastFinishedAt: nil, volumeName: "Media")["kind"] as? String,
               "libraryUnavailable")
    g.setLibraryAvailable(true)
    g.setDependencies(.missing(["yt-dlp"]))
    let d = g.bridgePayload(pending: 0, active: 0, failed: 0, lastFinishedAt: nil, volumeName: nil)
    checkEqual(d["kind"] as? String, "dependencies")
    checkEqual(d["missing"] as? [String], ["yt-dlp"])
    checkEqual(d["reason"] as? String, "Missing tools: yt-dlp")
    g.setDependencies(.ok)
    g.setFreeBytes(2 * GB + GB / 10)
    let l = g.bridgePayload(pending: 0, active: 0, failed: 0, lastFinishedAt: nil, volumeName: nil)
    checkEqual(l["kind"] as? String, "lowDisk")
    checkEqual(l["freeBytes"] as? Int, Int(2 * GB + GB / 10))
    checkEqual(l["neededBytes"] as? Int, Int(5 * GB))
    checkEqual(l["reason"] as? String, "Only 2.1 GB free; needs 5 GB")

    // describe() over every state.
    let cal = gateNY()
    checkEqual(DownloadGate.describe(.open(closesAt: nil), calendar: cal).kind, "open")
    checkEqual(DownloadGate.describe(.open(closesAt: nil), calendar: cal).reason, "Downloading (no schedule)")
    checkEqual(DownloadGate.describe(.closedOutsideWindow(opensAt: nil), calendar: cal).kind, "outsideWindow")
    checkEqual(DownloadGate.describe(.pausedWatching).kind, "watching")
    checkEqual(DownloadGate.describe(.pausedWatching).reason, "Paused while a video is playing")
    checkEqual(DownloadGate.describe(.pausedLibraryUnavailable).reason, "Library folder not found")
    checkEqual(DownloadGate.describe(.pausedDependencies(missing: ["a", "b"])).reason, "Missing tools: a, b")
}

// MARK: - P2 fixes: window edge, hysteresis, stale-verdict kill, heartbeat

@MainActor
private func windowEdgeIsIndependentOfHolds() {
    suite("Gate: onWindowOpened is the SCHEDULE edge, whatever else holds the gate (LC-2, GB-2, RA-3)")
    // Every hold that can be in force at 23:00 still reports the opening once.
    let holds: [(String, (DownloadGate) -> Void)] = [
        ("library unavailable", { $0.setLibraryAvailable(false) }),
        ("dependencies missing", { $0.setDependencies(.missing(["yt-dlp"])) }),
        ("low disk", { $0.setFreeBytes(1 * GB) }),
        ("watching", { $0.playerDidAppear() }),
    ]
    for (name, hold) in holds {
        let clock = GateClock(at(22, 30))
        let probe = ProbeBox()
        let g = makeGate(clock, probe: probe)
        g.configure(settings: AppSettings())
        hold(g)
        clock.now = at(23, 0)
        g.reevaluate(reason: "tick")
        check(!g.state.allowsDownloads, "\(name): still held at 23:00")
        checkEqual(probe.value.opened, 1, "\(name): the opening is reported")
        clock.now = at(23, 30)
        g.reevaluate(reason: "tick")
        checkEqual(probe.value.opened, 1, "\(name): not reported twice")
    }

    // A window that closes and reopens reports each opening.
    let clock = GateClock(at(12, 0))
    let probe = ProbeBox()
    let g = makeGate(clock, probe: probe)
    g.configure(settings: AppSettings())
    for day in 15...17 {
        clock.now = at(23, 0, day: day)
        g.reevaluate(reason: "tick")
        clock.now = at(4, 0, day: day + 1)
        g.reevaluate(reason: "tick")
    }
    checkEqual(probe.value.opened, 3, "one per night")

    suite("Gate: the first configure and a disabled schedule never report an opening")
    let c2 = GateClock(at(23, 30))
    let p2 = ProbeBox()
    let g2 = makeGate(c2, probe: p2)
    g2.configure(settings: AppSettings())          // already inside the window
    checkEqual(p2.value.opened, 0)
    var off = AppSettings()
    off.downloadScheduleEnabled = false
    let c3 = GateClock(at(12, 0))
    let p3 = ProbeBox()
    let g3 = makeGate(c3, probe: p3)
    g3.configure(settings: off)
    for _ in 0..<40 {                              // five days in 3-hour steps
        c3.advance(3600 * 3)
        g3.reevaluate(reason: "tick")
    }
    checkEqual(p3.value.opened, 0, "no schedule: the staleness catch-up is what keeps checking")

    suite("Gate: sleeping through the whole window leaves no edge (the catch-up covers it)")
    let c4 = GateClock(at(21, 0))
    let p4 = ProbeBox()
    let g4 = makeGate(c4, probe: p4)
    g4.configure(settings: AppSettings())
    c4.now = at(7, 0, day: 16)           // woke after the window closed
    g4.reevaluate(reason: "wake")
    checkEqual(p4.value.opened, 0)
    c4.now = at(2, 0, day: 17)           // but a wake INSIDE the next window does report it
    g4.reevaluate(reason: "wake")
    checkEqual(p4.value.opened, 1)

    suite("Gate: re-configuring so the window is open now counts as an opening")
    let c5 = GateClock(at(12, 0))
    let p5 = ProbeBox()
    let g5 = makeGate(c5, probe: p5)
    g5.configure(settings: AppSettings())
    var all = AppSettings()
    all.downloadWindowStartMinute = 11 * 60
    all.downloadWindowEndMinute = 13 * 60
    g5.configure(settings: all)
    checkEqual(p5.value.opened, 1)
}

@MainActor
private func lowDiskHysteresis() {
    suite("Gate: low-disk hold enters below the floor and leaves only at floor + 1 GiB")
    let clock = GateClock(at(23, 30))
    let probe = ProbeBox()
    let g = makeGate(clock, probe: probe)
    g.configure(settings: AppSettings())           // floor 5 GB

    g.setFreeBytes(5 * GB)
    check(g.state.allowsDownloads, "exactly at the floor is fine")
    g.setFreeBytes(5 * GB - 1)
    checkEqual(g.state, .pausedLowDisk(freeBytes: 5 * GB - 1, neededBytes: 5 * GB))
    let changes = probe.value.changes.count

    // Back above the floor but inside the band: still held, and the number
    // the parent sees is the release threshold, not the floor already met.
    g.setFreeBytes(5 * GB + GB / 2)
    checkEqual(g.state, .pausedLowDisk(freeBytes: 5 * GB + GB / 2, neededBytes: 6 * GB))
    g.setFreeBytes(6 * GB - 1)
    if case .pausedLowDisk = g.state {} else { check(false, "one byte short of floor + 1 GiB is still held") }
    g.setFreeBytes(6 * GB)
    check(g.state.allowsDownloads, "floor + 1 GiB releases")
    check(probe.value.changes.count > changes)

    // Once released, the band no longer holds: no flapping the other way.
    g.setFreeBytes(5 * GB + GB / 2)
    check(g.state.allowsDownloads, "released: 5.5 GB is fine until it drops below 5 GB again")
    g.setFreeBytes(4 * GB)
    if case .pausedLowDisk = g.state {} else { check(false, "below the floor holds again") }

    suite("Gate: the latch survives another hold in between and unknown space clears it")
    let c2 = GateClock(at(23, 30))
    let g2 = makeGate(c2, probe: ProbeBox())
    g2.configure(settings: AppSettings())
    g2.setFreeBytes(4 * GB)
    g2.playerDidAppear()
    g2.setFreeBytes(5 * GB + GB / 2)               // sampled while watching: inside the band
    g2.playerDidDisappear()
    c2.advance(121)
    g2.reevaluate(reason: "tick")
    if case .pausedLowDisk = g2.state {} else { check(false, "watching must not forget the latch: \(g2.state)") }
    g2.setFreeBytes(nil)
    check(g2.state.allowsDownloads, "unknown free space never blocks")
    g2.setFreeBytes(5 * GB + GB / 2)
    check(g2.state.allowsDownloads, "and the latch was cleared")

    suite("Gate: raising the floor re-evaluates with the latch")
    let c3 = GateClock(at(23, 30))
    let g3 = makeGate(c3, probe: ProbeBox())
    g3.configure(settings: AppSettings())
    g3.setFreeBytes(7 * GB)
    check(g3.state.allowsDownloads)
    var s = AppSettings()
    s.minFreeDiskGB = 10
    g3.configure(settings: s)
    checkEqual(g3.state, .pausedLowDisk(freeBytes: 7 * GB, neededBytes: 10 * GB))
    g3.setFreeBytes(10 * GB + GB / 2)
    checkEqual(g3.state, .pausedLowDisk(freeBytes: 10 * GB + GB / 2, neededBytes: 11 * GB))
    g3.setFreeBytes(11 * GB)
    check(g3.state.allowsDownloads)
}

@MainActor
private func playerAppearedAlwaysReachesTheEngine() {
    suite("Gate: onPlayerAppeared fires when the verdict did not change (SC-11)")
    let clock = GateClock(at(23, 30))
    let probe = ProbeBox()
    let g = makeGate(clock, probe: probe)
    var appeared = 0
    g.onPlayerAppeared = { appeared += 1 }
    g.configure(settings: AppSettings())

    g.playerDidAppear()
    checkEqual(g.state, .pausedWatching)
    checkEqual(appeared, 0, "the verdict changed: onStateChange already reached the engine")

    g.playerDidDisappear()
    clock.advance(121)                                // grace over, but NO tick has run: state is stale
    checkEqual(g.state, .pausedWatching, "published verdict lags")
    check(g.evaluateNow().allowsDownloads, "while the authoritative read says open (a download may start now)")
    let changes = probe.value.changes.count
    g.playerDidAppear()                               // the child presses play again
    checkEqual(probe.value.changes.count, changes, "no verdict change is published...")
    checkEqual(appeared, 1, "...but the engine is still told")
    g.playerDidAppear()
    checkEqual(appeared, 2, "every press reaches the engine")
}

@MainActor
private func heartbeatHook() {
    suite("Gate: tick = re-evaluate + heartbeat hook")
    let clock = GateClock(at(12, 0))
    let probe = ProbeBox()
    let g = makeGate(clock, probe: probe)
    var beats = 0
    g.onHeartbeat = { beats += 1 }
    g.configure(settings: AppSettings())
    checkEqual(beats, 0)
    clock.now = at(23, 0)
    g.tick()
    checkEqual(beats, 1)
    check(g.state.allowsDownloads, "tick re-evaluates first")
    checkEqual(probe.value.opened, 1)
    g.tick()
    checkEqual(beats, 2)
    checkEqual(g.now, clock.now, "the gate exposes its injected clock")
}
