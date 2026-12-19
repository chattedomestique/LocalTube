import Foundation

// Pure schedule tests: DownloadWindow (23 cases from scheduler-design 4.1),
// DownloadGateEvaluator priority matrix and WatchingTracker hysteresis.

private func schedCal(_ id: String) -> Calendar {
    var c = Calendar(identifier: .gregorian)
    check(TimeZone(identifier: id) != nil, "tz database must know \(id)")
    c.timeZone = TimeZone(identifier: id) ?? TimeZone(secondsFromGMT: 0) ?? c.timeZone
    return c
}

private func iso(_ s: String) -> Date {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    guard let d = f.date(from: s) else {
        check(false, "bad ISO date \(s)")
        return Date(timeIntervalSince1970: 0)
    }
    return d
}

private func local(_ cal: Calendar, _ y: Int, _ m: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int = 0) -> Date {
    let comps = DateComponents(year: y, month: m, day: d, hour: h, minute: mi, second: s)
    return cal.date(from: comps) ?? Date(timeIntervalSince1970: 0)
}

func runDownloadScheduleTests() {
    let ny = schedCal("America/New_York")
    let london = schedCal("Europe/London")
    let win = DownloadWindow.default   // 23:00-04:00

    suite("DownloadWindow basics (cases 1-6)")
    checkEqual(win.startMinute, 1380)
    checkEqual(win.endMinute, 240)
    check(win.crossesMidnight)
    check(!win.isOpen(at: local(ny, 2026, 1, 15, 22, 59, 59), calendar: ny), "22:59:59 closed")
    check(win.isOpen(at: local(ny, 2026, 1, 15, 23, 0, 0), calendar: ny), "23:00:00 open (start inclusive)")
    check(win.isOpen(at: local(ny, 2026, 1, 16, 0, 0, 0), calendar: ny), "midnight open")
    check(win.isOpen(at: local(ny, 2026, 1, 16, 3, 59, 59), calendar: ny), "03:59:59 open")
    check(!win.isOpen(at: local(ny, 2026, 1, 16, 4, 0, 0), calendar: ny), "04:00:00 closed (end exclusive)")
    check(!win.isOpen(at: local(ny, 2026, 1, 15, 12, 0, 0), calendar: ny), "noon closed")

    suite("DownloadWindow next boundaries (cases 7-9)")
    checkEqual(win.nextOpen(after: local(ny, 2026, 1, 15, 12, 0), calendar: ny), local(ny, 2026, 1, 15, 23, 0))
    checkEqual(win.nextOpen(after: local(ny, 2026, 1, 15, 23, 0), calendar: ny), local(ny, 2026, 1, 16, 23, 0),
               "strictly after exactly 23:00 -> next day")
    checkEqual(win.nextClose(after: local(ny, 2026, 1, 15, 23, 30), calendar: ny), local(ny, 2026, 1, 16, 4, 0))
    checkEqual(win.nextClose(after: local(ny, 2026, 1, 16, 4, 0), calendar: ny), local(ny, 2026, 1, 17, 4, 0))
    checkEqual(win.nextClose(after: local(ny, 2026, 1, 16, 2, 0), calendar: ny), local(ny, 2026, 1, 16, 4, 0))

    suite("DownloadWindow same-day window and invalid inits (cases 10-11)")
    if let day = DownloadWindow(startMinute: 13 * 60, endMinute: 15 * 60 + 30) {
        check(!day.crossesMidnight)
        check(day.isOpen(at: local(ny, 2026, 1, 15, 13, 0), calendar: ny))
        check(day.isOpen(at: local(ny, 2026, 1, 15, 15, 29), calendar: ny))
        check(!day.isOpen(at: local(ny, 2026, 1, 15, 15, 30), calendar: ny))
        check(!day.isOpen(at: local(ny, 2026, 1, 15, 12, 59), calendar: ny))
    } else {
        check(false, "13:00-15:30 must be a valid window")
    }
    check(DownloadWindow(startMinute: 60, endMinute: 60) == nil, "start == end rejected")
    check(DownloadWindow(startMinute: 1440, endMinute: 60) == nil, "1440 rejected")
    check(DownloadWindow(startMinute: -1, endMinute: 60) == nil, "negative rejected")
    check(DownloadWindow(startMinute: 60, endMinute: 1440) == nil, "end 1440 rejected")
    check(DownloadWindow(startMinute: 0, endMinute: 1439) != nil, "0...1439 accepted")

    suite("DST New York spring forward 2026-03-08 (cases 12-13)")
    check(!win.isOpen(at: iso("2026-03-08T03:59:59Z"), calendar: ny), "22:59:59 EST closed")
    check(win.isOpen(at: iso("2026-03-08T04:00:00Z"), calendar: ny), "23:00 EST open")
    check(win.isOpen(at: iso("2026-03-08T06:59:59Z"), calendar: ny))
    check(win.isOpen(at: iso("2026-03-08T07:00:00Z"), calendar: ny), "03:00 EDT (gap skipped)")
    check(win.isOpen(at: iso("2026-03-08T07:59:59Z"), calendar: ny))
    check(!win.isOpen(at: iso("2026-03-08T08:00:00Z"), calendar: ny), "04:00 EDT closed")
    checkEqual(win.nextClose(after: iso("2026-03-08T04:30:00Z"), calendar: ny), iso("2026-03-08T08:00:00Z"),
               "window is 3.5 h from 23:30 EST, not 4.5 h")
    checkEqual(win.nextOpen(after: iso("2026-03-07T15:00:00Z"), calendar: ny), iso("2026-03-08T04:00:00Z"))

    suite("DST New York fall back 2026-11-01 (case 14)")
    check(!win.isOpen(at: iso("2026-11-01T02:59:59Z"), calendar: ny))
    check(win.isOpen(at: iso("2026-11-01T03:00:00Z"), calendar: ny))
    check(win.isOpen(at: iso("2026-11-01T06:30:00Z"), calendar: ny), "01:30 EDT")
    check(win.isOpen(at: iso("2026-11-01T07:30:00Z"), calendar: ny), "01:30 EST (repeated hour)")
    check(win.isOpen(at: iso("2026-11-01T08:59:59Z"), calendar: ny))
    check(!win.isOpen(at: iso("2026-11-01T09:00:00Z"), calendar: ny))
    checkEqual(win.nextClose(after: iso("2026-11-01T03:30:00Z"), calendar: ny), iso("2026-11-01T09:00:00Z"),
               "6 h window on a 25 h day")

    suite("DST London (cases 15-16)")
    check(!win.isOpen(at: iso("2026-03-28T22:59:59Z"), calendar: london))
    check(win.isOpen(at: iso("2026-03-28T23:00:00Z"), calendar: london))
    check(win.isOpen(at: iso("2026-03-29T02:59:59Z"), calendar: london), "03:59 BST")
    check(!win.isOpen(at: iso("2026-03-29T03:00:00Z"), calendar: london), "04:00 BST")
    checkEqual(win.nextClose(after: iso("2026-03-28T23:30:00Z"), calendar: london), iso("2026-03-29T03:00:00Z"))
    check(!win.isOpen(at: iso("2026-10-24T21:59:59Z"), calendar: london))
    check(win.isOpen(at: iso("2026-10-24T22:00:00Z"), calendar: london), "23:00 BST")
    check(win.isOpen(at: iso("2026-10-25T03:59:59Z"), calendar: london))
    check(!win.isOpen(at: iso("2026-10-25T04:00:00Z"), calendar: london))
    checkEqual(win.nextClose(after: iso("2026-10-24T22:30:00Z"), calendar: london), iso("2026-10-25T04:00:00Z"))

    suite("Timezone change (case 17)")
    let instant = iso("2026-01-16T03:30:00Z")
    check(!win.isOpen(at: instant, calendar: ny), "22:30 EST closed")
    check(win.isOpen(at: instant, calendar: london), "03:30 GMT open")

    suite("DST edge cases, assertions kept loose (cases 18-19)")
    // Boundary inside the spring-forward gap: do not assert an exact minute.
    if let gapWindow = DownloadWindow(startMinute: 2 * 60 + 30, endMinute: 3 * 60 + 30) {
        if let open = gapWindow.nextOpen(after: iso("2026-03-08T05:00:00Z"), calendar: ny) {
            check(open >= iso("2026-03-08T07:00:00Z"), "gap boundary resolves to >= end of gap, got \(open)")
        } else {
            check(false, "nextOpen inside the gap returned nil")
        }
    }
    // Repeated hour: the second 01:30 can be skipped by nextClose, hence the heartbeat.
    if let rep = DownloadWindow(startMinute: 23 * 60, endMinute: 60 + 30) {
        checkEqual(rep.nextClose(after: iso("2026-11-01T04:00:00Z"), calendar: ny), iso("2026-11-01T05:30:00Z"),
                   "first 01:30 EDT")
        let afterFirst = rep.nextClose(after: iso("2026-11-01T05:30:00Z"), calendar: ny)
        check(afterFirst != nil, "still resolves something after the first 01:30")
        if let afterFirst { check(afterFirst > iso("2026-11-01T05:30:00Z")) }
        check(rep.isOpen(at: iso("2026-11-01T06:10:00Z"), calendar: ny), "01:10 EST second pass is open by wall clock")
    }

    evaluatorMatrix(ny)
    trackerCases()
}

// MARK: - Evaluator priority matrix (case 20)

private func evaluatorMatrix(_ ny: Calendar) {
    suite("DownloadGateEvaluator priority matrix (case 20)")
    let noon = local(ny, 2026, 1, 15, 12, 0)
    let night = local(ny, 2026, 1, 15, 23, 30)
    let gb: Int64 = 1_073_741_824

    // Everything wrong at once: watching wins.
    var all = DownloadGateInputs()
    all.isWatching = true
    all.libraryAvailable = false
    all.dependencies = .missing(["yt-dlp"])
    all.freeBytes = 1
    checkEqual(DownloadGateEvaluator.evaluate(all, now: noon, calendar: ny), .pausedWatching)

    all.isWatching = false
    checkEqual(DownloadGateEvaluator.evaluate(all, now: noon, calendar: ny), .pausedLibraryUnavailable)
    all.libraryAvailable = true
    checkEqual(DownloadGateEvaluator.evaluate(all, now: noon, calendar: ny), .pausedDependencies(missing: ["yt-dlp"]))
    all.dependencies = .ok
    checkEqual(DownloadGateEvaluator.evaluate(all, now: noon, calendar: ny),
               .pausedLowDisk(freeBytes: 1, neededBytes: 5 * gb))
    all.freeBytes = 50 * gb
    if case .closedOutsideWindow(let opens) = DownloadGateEvaluator.evaluate(all, now: noon, calendar: ny) {
        checkEqual(opens, local(ny, 2026, 1, 15, 23, 0), "opensAt is the next 23:00")
    } else {
        check(false, "noon must be closedOutsideWindow")
    }
    if case .open(let closes) = DownloadGateEvaluator.evaluate(all, now: night, calendar: ny) {
        checkEqual(closes, local(ny, 2026, 1, 16, 4, 0), "closesAt is the next 04:00")
    } else {
        check(false, "23:30 must be open")
    }

    // unknown deps / nil free space never block.
    var lenient = DownloadGateInputs()
    lenient.dependencies = .unknown
    lenient.freeBytes = nil
    check(DownloadGateEvaluator.evaluate(lenient, now: night, calendar: ny).allowsDownloads)

    // Exactly at the floor is fine; one byte below pauses.
    lenient.freeBytes = 5 * gb
    check(DownloadGateEvaluator.evaluate(lenient, now: night, calendar: ny).allowsDownloads, "free == floor allowed")
    lenient.freeBytes = 5 * gb - 1
    check(!DownloadGateEvaluator.evaluate(lenient, now: night, calendar: ny).allowsDownloads, "below floor paused")

    // Hysteresis (pure): enter below the floor, leave only at floor + 1 GiB.
    var band = DownloadGateInputs()
    band.freeBytes = 5 * gb + gb / 2
    check(DownloadGateEvaluator.evaluate(band, now: night, calendar: ny).allowsDownloads,
          "not latched: 5.5 GB is above the 5 GB floor")
    band.lowDiskLatched = true
    checkEqual(DownloadGateEvaluator.evaluate(band, now: night, calendar: ny),
               .pausedLowDisk(freeBytes: 5 * gb + gb / 2, neededBytes: 6 * gb),
               "latched: still held inside the 1 GiB band, needed = release threshold")
    band.freeBytes = 6 * gb - 1
    check(!DownloadGateEvaluator.evaluate(band, now: night, calendar: ny).allowsDownloads, "one byte short of the release")
    band.freeBytes = 6 * gb
    check(DownloadGateEvaluator.evaluate(band, now: night, calendar: ny).allowsDownloads, "floor + 1 GiB releases")
    band.freeBytes = nil
    check(DownloadGateEvaluator.evaluate(band, now: night, calendar: ny).allowsDownloads, "unknown never blocks, latched or not")
    band.freeBytes = gb
    checkEqual(DownloadGateEvaluator.evaluate(band, now: night, calendar: ny),
               .pausedLowDisk(freeBytes: gb, neededBytes: 5 * gb), "well below the floor: needed = the floor")
    check(DownloadGateEvaluator.isLowDisk(freeBytes: 5 * gb - 1, minFreeBytes: 5 * gb, latched: false))
    check(!DownloadGateEvaluator.isLowDisk(freeBytes: 5 * gb, minFreeBytes: 5 * gb, latched: false))
    check(DownloadGateEvaluator.isLowDisk(freeBytes: 5 * gb, minFreeBytes: 5 * gb, latched: true))
    checkEqual(DownloadGateEvaluator.releaseThreshold(minFreeBytes: 5 * gb), 6 * gb)
    checkEqual(DownloadGateEvaluator.releaseThreshold(minFreeBytes: Int64.max), Int64.max, "no overflow")
    // A hold with higher priority still wins over a latched disk.
    band.freeBytes = 5 * gb + gb / 2
    band.libraryAvailable = false
    checkEqual(DownloadGateEvaluator.evaluate(band, now: night, calendar: ny), .pausedLibraryUnavailable)

    // Schedule disabled: open at noon with no closesAt, but watching still wins.
    var off = DownloadGateInputs()
    off.schedule.enabled = false
    checkEqual(DownloadGateEvaluator.evaluate(off, now: noon, calendar: ny), .open(closesAt: nil))
    off.isWatching = true
    checkEqual(DownloadGateEvaluator.evaluate(off, now: noon, calendar: ny), .pausedWatching)
    off.isWatching = false
    off.libraryAvailable = false
    checkEqual(DownloadGateEvaluator.evaluate(off, now: noon, calendar: ny), .pausedLibraryUnavailable)

    check(DownloadGateState.open(closesAt: nil).allowsDownloads)
    check(!DownloadGateState.closedOutsideWindow(opensAt: nil).allowsDownloads)
    check(!DownloadGateState.pausedWatching.allowsDownloads)
}

// MARK: - WatchingTracker (case 21)

private func trackerCases() {
    suite("WatchingTracker hysteresis (case 21)")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    var tr = WatchingTracker()
    check(!tr.isWatching(at: t0), "never opened -> not watching")
    checkEqual(tr.graceEnds(at: t0), nil)
    tr.playerOpened()
    check(tr.isWatching(at: t0), "immediate on open")
    check(tr.playerVisible)
    checkEqual(tr.graceEnds(at: t0), nil, "no grace while visible")
    check(tr.isWatching(at: t0.addingTimeInterval(86_400)), "visible stays watching forever")

    tr.playerClosed(at: t0)
    check(!tr.playerVisible)
    check(tr.isWatching(at: t0), "grace starts at close")
    check(tr.isWatching(at: t0.addingTimeInterval(119)), "119 s still watching")
    check(tr.isWatching(at: t0.addingTimeInterval(119.9)), "119.9 s still watching")
    check(!tr.isWatching(at: t0.addingTimeInterval(120)), "120 s released")
    check(!tr.isWatching(at: t0.addingTimeInterval(500)))
    checkEqual(tr.graceEnds(at: t0.addingTimeInterval(500)), t0.addingTimeInterval(120))

    tr.playerOpened()   // re-open during grace cancels it
    checkEqual(tr.graceEnds(at: t0.addingTimeInterval(1000)), nil)
    check(tr.isWatching(at: t0.addingTimeInterval(1000)))

    // A boolean, not a counter: opened twice then closed once is closed.
    var b = WatchingTracker()
    b.playerOpened(); b.playerOpened()
    b.playerClosed(at: t0)
    check(!b.playerVisible, "opened twice, closed once => closed")
    check(!b.isWatching(at: t0.addingTimeInterval(120)))

    // Custom grace.
    var g = WatchingTracker(graceSeconds: 10)
    g.playerOpened(); g.playerClosed(at: t0)
    check(g.isWatching(at: t0.addingTimeInterval(9.5)))
    check(!g.isWatching(at: t0.addingTimeInterval(10)))

    // GL-3: a clock stepped back past the close time must not revive the grace.
    suite("WatchingTracker: a negative elapsed time (clock set back) counts as expired")
    var c = WatchingTracker()
    c.playerOpened(); c.playerClosed(at: t0)
    check(c.isWatching(at: t0.addingTimeInterval(60)), "inside the grace")
    check(!c.isWatching(at: t0.addingTimeInterval(500)), "grace over")
    check(!c.isWatching(at: t0.addingTimeInterval(500 - 3600)), "set back 1 h from after the grace: not watching")
    check(!c.isWatching(at: t0.addingTimeInterval(500 - 12 * 3600)), "set back 12 h: not watching")
    check(!c.isWatching(at: t0.addingTimeInterval(-1)), "one second before the close")
    check(c.isWatching(at: t0), "the close instant itself is still inside the grace")
    checkEqual(c.graceEnds(at: t0.addingTimeInterval(500 - 3600)), nil, "no grace end is reported for a set-back clock")
    checkEqual(c.graceEnds(at: t0.addingTimeInterval(60)), t0.addingTimeInterval(120))
    c.playerOpened()
    check(c.isWatching(at: t0.addingTimeInterval(-86_400)), "a visible player is watching whatever the clock says")
}
