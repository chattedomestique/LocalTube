import Foundation

// MARK: - Download schedule (pure)
//
// Foundation-only types behind the download gate (see PLAN_2026-12.md §3.1).
// Everything here is a pure function of its inputs plus an injected
// `Calendar`, so the whole matrix (midnight crossing, DST, priorities) is
// unit-tested on Linux without a RunLoop or a real clock.

/// Daily wall-clock window [startMinute, endMinute) in LOCAL time; may cross midnight.
/// Invariant: startMinute != endMinute, both in 0..<1440. "Always allowed" is
/// expressed by `DownloadSchedule.enabled == false`, never by start == end.
struct DownloadWindow: Equatable, Sendable {
    static let minutesPerDay = 1440
    static let `default` = DownloadWindow(uncheckedStart: 23 * 60, end: 4 * 60)

    let startMinute: Int
    let endMinute: Int

    private init(uncheckedStart: Int, end: Int) { startMinute = uncheckedStart; endMinute = end }

    /// nil when out of range or start == end.
    init?(startMinute: Int, endMinute: Int) {
        guard (0..<Self.minutesPerDay).contains(startMinute),
              (0..<Self.minutesPerDay).contains(endMinute),
              startMinute != endMinute else { return nil }
        self.startMinute = startMinute
        self.endMinute = endMinute
    }

    var crossesMidnight: Bool { startMinute > endMinute }

    /// Decided from the LOCAL wall-clock minute-of-day, never from 24 h
    /// arithmetic, so 23 h / 25 h days and the repeated hour just work.
    func isOpen(at date: Date, calendar: Calendar) -> Bool {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return crossesMidnight ? (m >= startMinute || m < endMinute)
                               : (m >= startMinute && m < endMinute)
    }

    /// Strictly after `date`. nil only if Calendar cannot resolve (caller falls back to a heartbeat).
    func nextOpen(after date: Date, calendar: Calendar) -> Date? { next(startMinute, after: date, calendar) }
    func nextClose(after date: Date, calendar: Calendar) -> Date? { next(endMinute, after: date, calendar) }

    // Match hour/minute/second only: matching .nanosecond makes Foundation
    // ignore `repeatedTimePolicy`. A boundary inside a DST gap resolves to
    // the end of the gap (`.nextTime`); one inside the repeated hour can
    // skip the second pass, which is why the gate also runs a heartbeat.
    private func next(_ minute: Int, after date: Date, _ calendar: Calendar) -> Date? {
        calendar.nextDate(after: date,
                          matching: DateComponents(hour: minute / 60, minute: minute % 60, second: 0),
                          matchingPolicy: .nextTime,
                          repeatedTimePolicy: .first,
                          direction: .forward)
    }
}

struct DownloadSchedule: Equatable, Sendable {
    var enabled: Bool = true
    var window: DownloadWindow = .default
}

enum DependencyHealth: Equatable, Sendable {
    case unknown                  // never checked (checkDepsOnLaunch == false). Must NOT block.
    case ok
    case missing([String])        // e.g. ["yt-dlp"], ["ffmpeg"]
}

struct DownloadGateInputs: Equatable, Sendable {
    var schedule = DownloadSchedule()
    var isWatching = false        // tracker verdict INCLUDING the 120 s release grace
    var libraryAvailable = true
    var dependencies = DependencyHealth.unknown
    var freeBytes: Int64? = nil   // nil = unknown -> must NOT block
    var minFreeBytes: Int64 = 5 * 1_073_741_824
    /// The last sample put the disk in the low state; it stays there until
    /// free space has recovered by `DownloadGateEvaluator.lowDiskHysteresisBytes`
    /// above the floor (no flapping around the threshold). Maintained by the
    /// gate; a plain `false` is the stateless behaviour.
    var lowDiskLatched = false
}

enum DownloadGateState: Equatable, Sendable {
    case open(closesAt: Date?)                              // closesAt nil when schedule disabled
    case closedOutsideWindow(opensAt: Date?)
    case pausedWatching
    case pausedLibraryUnavailable
    case pausedDependencies(missing: [String])
    case pausedLowDisk(freeBytes: Int64, neededBytes: Int64)

    var allowsDownloads: Bool { if case .open = self { return true } else { return false } }
}

enum DownloadGateEvaluator {
    /// Free space must climb this far ABOVE the floor before a low-disk hold
    /// lifts (the download itself eats space; without it the verdict would
    /// flip on every sample near the threshold).
    static let lowDiskHysteresisBytes: Int64 = 1_073_741_824

    /// Enter below the floor; once low, leave only at floor + 1 GiB. Unknown
    /// free space never blocks.
    static func isLowDisk(freeBytes: Int64?, minFreeBytes: Int64, latched: Bool) -> Bool {
        guard let free = freeBytes else { return false }
        if free < minFreeBytes { return true }
        return latched && free < releaseThreshold(minFreeBytes: minFreeBytes)
    }

    /// The free space at which a low-disk hold lifts.
    static func releaseThreshold(minFreeBytes: Int64) -> Int64 {
        minFreeBytes > Int64.max - lowDiskHysteresisBytes ? Int64.max : minFreeBytes + lowDiskHysteresisBytes
    }

    /// Priority: watching > library > dependencies > disk > window. Pure and total.
    static func evaluate(_ i: DownloadGateInputs, now: Date, calendar: Calendar) -> DownloadGateState {
        if i.isWatching { return .pausedWatching }
        if !i.libraryAvailable { return .pausedLibraryUnavailable }
        if case .missing(let m) = i.dependencies { return .pausedDependencies(missing: m) }
        if let free = i.freeBytes,
           isLowDisk(freeBytes: free, minFreeBytes: i.minFreeBytes, latched: i.lowDiskLatched) {
            // Inside the recovery band the number the parent should see is the
            // release threshold ("needs 6 GB"), not the floor it already exceeds.
            let needed = free < i.minFreeBytes ? i.minFreeBytes : releaseThreshold(minFreeBytes: i.minFreeBytes)
            return .pausedLowDisk(freeBytes: free, neededBytes: needed)
        }
        guard i.schedule.enabled else { return .open(closesAt: nil) }
        if i.schedule.window.isOpen(at: now, calendar: calendar) {
            return .open(closesAt: i.schedule.window.nextClose(after: now, calendar: calendar))
        }
        return .closedOutsideWindow(opensAt: i.schedule.window.nextOpen(after: now, calendar: calendar))
    }
}

/// Hysteresis: immediate on open, delayed on close. Pure; the clock is injected.
/// A boolean, not a counter: callers pair open/close through one funnel.
struct WatchingTracker: Equatable, Sendable {
    var graceSeconds: TimeInterval = 120
    private(set) var playerVisible = false
    private(set) var closedAt: Date?

    mutating func playerOpened() { playerVisible = true; closedAt = nil }
    mutating func playerClosed(at now: Date) { playerVisible = false; closedAt = now }

    /// A close time in the future means the clock was stepped back after the
    /// player closed; forget it, or the wrong clock re-reaching that instant
    /// would revive a grace that is long over.
    mutating func discardFutureClose(at now: Date) {
        if !playerVisible, let c = closedAt, now < c { closedAt = nil }
    }

    func isWatching(at now: Date) -> Bool {
        if playerVisible { return true }
        // A clock stepped back past the close time must not revive a grace
        // that is long over (it would block downloads for hours): negative
        // elapsed time counts as expired.
        if let c = closedAt {
            let elapsed = now.timeIntervalSince(c)
            return elapsed >= 0 && elapsed < graceSeconds
        }
        return false
    }

    /// When the grace ends (nil while the player is visible, never was, or the
    /// clock was set back past the close time: that grace counts as over).
    func graceEnds(at now: Date) -> Date? {
        guard !playerVisible, let c = closedAt, now.timeIntervalSince(c) >= 0 else { return nil }
        return c.addingTimeInterval(graceSeconds)
    }
}
