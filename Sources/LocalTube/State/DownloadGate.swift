import Foundation
import Observation

// MARK: - Download gate
//
// The single authority for "may we download right now?" (PLAN_2026-12 §3.1).
// Owns the inputs, the watching hysteresis tracker and ONE boundary+heartbeat
// timer. All logic is reachable without a RunLoop: tests inject the clock and
// call `reevaluate(reason:)` instead of waiting.
//
// Consumers must call `evaluateNow()` (recomputed from `now()`) before
// starting anything, never rely on `state`, so a late or napped timer cannot
// let work start outside the window. `state` / `onStateChange` are for
// reactions and UI.
//
// Fails CLOSED: until `configure(settings:)` has run, the verdict is
// `.closedOutsideWindow(opensAt: nil)`, so nothing can start in the gap
// between AppState init and settings load.

@MainActor
@Observable
final class DownloadGate {
    // MARK: Outputs

    /// Last published verdict (for observers/UI).
    private(set) var state: DownloadGateState = .closedOutsideWindow(opensAt: nil)
    /// Last applied inputs (`isWatching` includes the grace).
    private(set) var inputs = DownloadGateInputs()

    /// Fired synchronously, on the main actor, inside the call that changed the verdict.
    @ObservationIgnored
    var onStateChange: (@MainActor (_ old: DownloadGateState, _ new: DownloadGateState) -> Void)?
    /// Fired once each time the SCHEDULE WINDOW opens (closed -> open at the
    /// wall clock, schedule enabled), whatever the verdict is at that moment:
    /// a window that opens while a video plays, the library is gone or tools
    /// are missing must still trigger the nightly check, or that night's
    /// discovery is lost (LC-2). Not fired for the very first `configure`, for
    /// the end of a pause (the window was already open) or with the schedule
    /// disabled (the staleness catch-up covers that).
    @ObservationIgnored
    var onWindowOpened: (@MainActor () -> Void)?
    /// Fired on every `playerDidAppear()` whose verdict did not change (the
    /// published verdict can lag the real one by up to a timer tick, so no
    /// `onStateChange` fires): the engine must still kill anything running
    /// (SC-11).
    @ObservationIgnored
    var onPlayerAppeared: (@MainActor () -> Void)?
    /// Fired after every boundary/heartbeat timer tick (about every 60 s while
    /// the app runs): the shell's cheap periodic work (staleness catch-up,
    /// in-window retry, dependency re-check) hangs off it.
    @ObservationIgnored
    var onHeartbeat: (@MainActor () -> Void)?

    // MARK: Private state

    @ObservationIgnored private var tracker: WatchingTracker
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var started = false
    /// Was the schedule window open at the last evaluation? nil until configured.
    @ObservationIgnored private var lastWindowOpen: Bool?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private let nowProvider: @Sendable () -> Date
    @ObservationIgnored private let calendarProvider: @Sendable () -> Calendar
    @ObservationIgnored private let heartbeat: TimeInterval

    init(now: @escaping @Sendable () -> Date = { Date() },
         calendar: @escaping @Sendable () -> Calendar = { Calendar.autoupdatingCurrent },
         graceSeconds: TimeInterval = 120,
         heartbeat: TimeInterval = 60) {
        self.nowProvider = now
        self.calendarProvider = calendar
        self.heartbeat = heartbeat
        self.tracker = WatchingTracker(graceSeconds: graceSeconds)
    }

    // MARK: Derived reads

    /// Tracker verdict including the release grace.
    var isWatching: Bool {
        let now = nowProvider()
        tracker.discardFutureClose(at: now)
        return tracker.isWatching(at: now)
    }

    /// True ONLY while the player panel is on screen (no grace). Used for UI-event deferral.
    var isPlayerVisible: Bool { tracker.playerVisible }

    /// The gate's clock (injected in tests), so everything scheduled off the
    /// gate shares one notion of "now".
    var now: Date { nowProvider() }

    /// Nearest time the verdict can change by itself (window boundary or grace end).
    var nextTransition: Date? {
        guard configured else { return nil }
        let now = nowProvider()
        var candidates: [Date] = []
        if let grace = tracker.graceEnds(at: now), grace > now { candidates.append(grace) }
        if inputs.schedule.enabled {
            let cal = calendarProvider()
            let window = inputs.schedule.window
            let boundary = window.isOpen(at: now, calendar: cal)
                ? window.nextClose(after: now, calendar: cal)
                : window.nextOpen(after: now, calendar: cal)
            if let boundary { candidates.append(boundary) }
        }
        return candidates.min()
    }

    /// First future window start, even while paused for another reason
    /// (for "starts at 11 PM" copy). nil when the schedule is disabled.
    var nextWindowOpen: Date? {
        guard configured, inputs.schedule.enabled else { return nil }
        return inputs.schedule.window.nextOpen(after: nowProvider(), calendar: calendarProvider())
    }

    // MARK: Inputs

    /// Applies schedule + disk floor and re-evaluates immediately.
    func configure(settings: AppSettings) {
        let wasConfigured = configured
        configured = true
        inputs.schedule = settings.downloadSchedule
        inputs.minFreeBytes = settings.minFreeBytes
        refreshLowDiskLatch()
        apply(reason: "configure", allowWindowOpened: wasConfigured)
    }

    /// IMMEDIATE; idempotent (calling twice == once). Always reaches the
    /// engine: if the verdict did not change (the published one was stale) the
    /// `onPlayerAppeared` hook still kills whatever is running.
    func playerDidAppear() {
        tracker.playerOpened()
        let changed = apply(reason: "player appeared")
        if !changed { onPlayerAppeared?() }
    }

    /// Starts the release grace; idempotent (a second call must not extend the grace).
    func playerDidDisappear() {
        if tracker.playerVisible { tracker.playerClosed(at: nowProvider()) }
        apply(reason: "player disappeared")
    }

    func setLibraryAvailable(_ available: Bool) {
        inputs.libraryAvailable = available
        apply(reason: "library \(available ? "available" : "unavailable")")
    }

    func setDependencies(_ health: DependencyHealth) {
        inputs.dependencies = health
        apply(reason: "dependencies")
    }

    func setFreeBytes(_ bytes: Int64?) {
        inputs.freeBytes = bytes
        refreshLowDiskLatch()
        apply(reason: "free space")
    }

    /// Low-disk hysteresis: the latch follows the samples (enter below the
    /// floor, leave at floor + 1 GiB), independent of which hold is showing,
    /// so a watching pause in between does not forget it.
    private func refreshLowDiskLatch() {
        inputs.lowDiskLatched = DownloadGateEvaluator.isLowDisk(
            freeBytes: inputs.freeBytes, minFreeBytes: inputs.minFreeBytes, latched: inputs.lowDiskLatched)
    }

    /// Wake, timezone/clock change, heartbeat tick, manual.
    func reevaluate(reason: String) { apply(reason: reason) }

    // MARK: Evaluation

    /// Authoritative read: recomputes from inputs + `now()` (cheap, pure).
    func evaluateNow() -> DownloadGateState {
        guard configured else { return .closedOutsideWindow(opensAt: nil) }
        var i = inputs
        let now = nowProvider()
        tracker.discardFutureClose(at: now)
        i.isWatching = tracker.isWatching(at: now)
        return DownloadGateEvaluator.evaluate(i, now: now, calendar: calendarProvider())
    }

    /// Returns true when the published verdict changed.
    @discardableResult
    private func apply(reason: String, allowWindowOpened: Bool = true) -> Bool {
        let new = evaluateNow()
        let now = nowProvider()
        inputs.isWatching = tracker.isWatching(at: now)
        let old = state
        let changed = new != old
        if changed {
            state = new
            AppLogger.info("Gate: \(Self.describe(old).kind) -> \(Self.describe(new).kind) (\(reason))")
            onStateChange?(old, new)
        }
        // The window's own edge, independent of every other hold (LC-2).
        if configured {
            let windowOpen = inputs.schedule.enabled
                && inputs.schedule.window.isOpen(at: now, calendar: calendarProvider())
            let wasOpen = lastWindowOpen
            lastWindowOpen = windowOpen
            if allowWindowOpened, wasOpen == false, windowOpen {
                AppLogger.info("Gate: download window opened (\(reason))")
                onWindowOpened?()
            }
        }
        if started { armTimer() }
        return changed
    }

    // MARK: Timer (boundary + heartbeat in one)

    /// One timer firing: re-evaluate, then let the shell run its periodic work.
    /// Internal so tests can drive it without a RunLoop.
    func tick() {
        reevaluate(reason: "tick")
        onHeartbeat?()
    }

    func start() {
        guard !started else { return }
        started = true
        armTimer()
    }

    func stop() {
        started = false
        timer?.invalidate()
        timer = nil
    }

    /// `min(nextTransition - now, heartbeat)`, never above 60 s and never
    /// below 1 s, so every Calendar edge case self-heals within a minute.
    private func armTimer() {
        timer?.invalidate()
        timer = nil
        let cap = min(heartbeat, 60)
        let floor = min(1, cap)
        var interval = cap
        if let next = nextTransition { interval = next.timeIntervalSince(nowProvider()) }
        interval = max(min(interval, cap), floor)
        let t = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            // The timer is added to the main run loop, so this runs on the main thread.
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: Bridge payload

    /// The `downloadGate` object of the wire contract (PLAN §3.4). Pure of
    /// side effects; nil values are omitted. `evaluateNow()` is used so a
    /// payload built right after a boundary is never stale.
    func bridgePayload(pending: Int, active: Int, failed: Int,
                       lastFinishedAt: Date?, volumeName: String?) -> [String: Any] {
        let verdict = evaluateNow()
        let cal = calendarProvider()
        let described = Self.describe(verdict, calendar: cal)
        let now = nowProvider()
        let iso = Self.isoFormatter()

        var out: [String: Any] = [
            "kind": described.kind,
            "reason": described.reason,
            "scheduleEnabled": inputs.schedule.enabled,
            "windowStartMinute": inputs.schedule.window.startMinute,
            "windowEndMinute": inputs.schedule.window.endMinute,
            "pending": pending,
            "active": active,
            "failed": failed,
        ]
        switch verdict {
        case .open(let closesAt):
            if let closesAt { out["closesAt"] = iso.string(from: closesAt) }
        case .closedOutsideWindow(let opensAt):
            if let opensAt { out["opensAt"] = iso.string(from: opensAt) }
        case .pausedDependencies(let missing):
            out["missing"] = missing
        case .pausedLowDisk(let free, let needed):
            out["freeBytes"] = Int(clamping: free)
            out["neededBytes"] = Int(clamping: needed)
        case .pausedWatching, .pausedLibraryUnavailable:
            break
        }
        if let next = nextWindowOpen { out["nextOpensAt"] = iso.string(from: next) }
        if let grace = tracker.graceEnds(at: now), grace > now { out["graceEndsAt"] = iso.string(from: grace) }
        if let lastFinishedAt { out["lastFinishedAt"] = iso.string(from: lastFinishedAt) }
        if let volumeName, !volumeName.isEmpty { out["volumeName"] = volumeName }
        return out
    }

    // MARK: Description

    /// Wire `kind` plus an English fallback sentence (the WebUI composes
    /// localized text from `kind` + the ISO dates).
    static func describe(_ state: DownloadGateState,
                         calendar: Calendar = Calendar.autoupdatingCurrent) -> (kind: String, reason: String) {
        switch state {
        case .open(let closesAt):
            if let closesAt { return ("open", "Downloading until \(clock(closesAt, calendar))") }
            return ("open", "Downloading (no schedule)")
        case .closedOutsideWindow(let opensAt):
            if let opensAt { return ("outsideWindow", "Downloads start at \(clock(opensAt, calendar))") }
            return ("outsideWindow", "Downloads start at the next scheduled time")
        case .pausedWatching:
            return ("watching", "Paused while a video is playing")
        case .pausedLibraryUnavailable:
            return ("libraryUnavailable", "Library folder not found")
        case .pausedDependencies(let missing):
            return ("dependencies", missing.isEmpty ? "Missing tools" : "Missing tools: \(missing.joined(separator: ", "))")
        case .pausedLowDisk(let free, let needed):
            return ("lowDisk", "Only \(gigabytes(free)) free; needs \(gigabytes(needed))")
        }
    }

    private static func clock(_ date: Date, _ calendar: Calendar) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = calendar.timeZone
        f.dateFormat = "h:mm a"
        return f.string(from: date)
    }

    private static func gigabytes(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_073_741_824
        if gb >= 10 || gb.rounded() == gb { return "\(Int(gb.rounded())) GB" }
        return String(format: "%.1f GB", gb)
    }

    private static func isoFormatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]   // no fractional seconds
        return f
    }
}
