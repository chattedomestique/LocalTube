import Foundation

struct DownloadSchedule: Equatable, Sendable {
    var enabled: Bool = true
    var window: DownloadWindow = .default
}

enum DependencyHealth: Equatable, Sendable {
    case unknown                    // never checked (checkDepsOnLaunch == false) -> do NOT block
    case ok
    case missing([String])
}

struct DownloadGateInputs: Equatable, Sendable {
    var schedule = DownloadSchedule()
    var isWatching = false              // already includes the resume grace
    var libraryAvailable = true
    var dependencies = DependencyHealth.unknown
    var freeBytes: Int64? = nil         // nil = unknown -> do NOT block
    var minFreeBytes: Int64 = 5 * 1_073_741_824
}

enum DownloadGateState: Equatable, Sendable {
    case open(closesAt: Date?)
    case closedOutsideWindow(opensAt: Date?)
    case pausedWatching
    case pausedLibraryUnavailable
    case pausedDependencies(missing: [String])
    case pausedLowDisk(freeBytes: Int64, neededBytes: Int64)
    var allowsDownloads: Bool { if case .open = self { return true } else { return false } }
}

enum DownloadGateEvaluator {
    static func evaluate(_ i: DownloadGateInputs, now: Date, calendar: Calendar) -> DownloadGateState {
        if i.isWatching { return .pausedWatching }
        if !i.libraryAvailable { return .pausedLibraryUnavailable }
        if case .missing(let m) = i.dependencies { return .pausedDependencies(missing: m) }
        if let free = i.freeBytes, free < i.minFreeBytes { return .pausedLowDisk(freeBytes: free, neededBytes: i.minFreeBytes) }
        guard i.schedule.enabled else { return .open(closesAt: nil) }
        if i.schedule.window.isOpen(at: now, calendar: calendar) {
            return .open(closesAt: i.schedule.window.nextClose(after: now, calendar: calendar))
        }
        return .closedOutsideWindow(opensAt: i.schedule.window.nextOpen(after: now, calendar: calendar))
    }
}

/// Pure hysteresis: immediate on open, delayed on close.
struct WatchingTracker: Equatable, Sendable {
    var graceSeconds: TimeInterval = 120
    private(set) var playerVisible = false
    private(set) var closedAt: Date?
    mutating func playerOpened() { playerVisible = true; closedAt = nil }
    mutating func playerClosed(at now: Date) { playerVisible = false; closedAt = now }
    func isWatching(at now: Date) -> Bool {
        if playerVisible { return true }
        if let c = closedAt { return now.timeIntervalSince(c) < graceSeconds }
        return false
    }
    func graceEnds() -> Date? { (playerVisible ? nil : closedAt?.addingTimeInterval(graceSeconds)) }
}
