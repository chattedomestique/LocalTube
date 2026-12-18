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
    /// Fired once each time the verdict goes `.closedOutsideWindow` -> `.open`
    /// (a real window opening, not the end of a watching/library pause, and
    /// not the very first verdict after launch's `configure`).
    @ObservationIgnored
    var onWindowOpened: (@MainActor () -> Void)?

    // MARK: Private state

    @ObservationIgnored private var tracker: WatchingTracker
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var started = false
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
    var isWatching: Bool { tracker.isWatching(at: nowProvider()) }

    /// True ONLY while the player panel is on screen (no grace). Used for UI-event deferral.
    var isPlayerVisible: Bool { tracker.playerVisible }

    /// Nearest time the verdict can change by itself (window boundary or grace end).
    var nextTransition: Date? {
        guard configured else { return nil }
        let now = nowProvider()
        var candidates: [Date] = []
        if let grace = tracker.graceEnds(), grace > now { candidates.append(grace) }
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
        apply(reason: "configure", allowWindowOpened: wasConfigured)
    }

    /// IMMEDIATE; idempotent (calling twice == once).
    func playerDidAppear() {
        tracker.playerOpened()
        apply(reason: "player appeared")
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
        apply(reason: "free space")
    }

    /// Wake, timezone/clock change, heartbeat tick, manual.
    func reevaluate(reason: String) { apply(reason: reason) }

    // MARK: Evaluation

    /// Authoritative read: recomputes from inputs + `now()` (cheap, pure).
    func evaluateNow() -> DownloadGateState {
        guard configured else { return .closedOutsideWindow(opensAt: nil) }
        var i = inputs
        let now = nowProvider()
        i.isWatching = tracker.isWatching(at: now)
        return DownloadGateEvaluator.evaluate(i, now: now, calendar: calendarProvider())
    }

    private func apply(reason: String, allowWindowOpened: Bool = true) {
        let new = evaluateNow()
        inputs.isWatching = tracker.isWatching(at: nowProvider())
        let old = state
        if new != old {
            state = new
            AppLogger.info("Gate: \(Self.describe(old).kind) -> \(Self.describe(new).kind) (\(reason))")
            onStateChange?(old, new)
            if allowWindowOpened, case .closedOutsideWindow = old, case .open = new {
                onWindowOpened?()
            }
        }
        if started { armTimer() }
    }

    // MARK: Timer (boundary + heartbeat in one)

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
            MainActor.assumeIsolated { self?.reevaluate(reason: "tick") }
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
        if let grace = tracker.graceEnds(), grace > now { out["graceEndsAt"] = iso.string(from: grace) }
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
