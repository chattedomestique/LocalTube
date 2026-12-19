import Foundation

// Reference prototype (NOT in repo): pure, Foundation-only types for the download
// failure taxonomy, retry/backoff policy, and circuit breaker.

enum DownloadFailureKind: String, Codable, Sendable, Equatable {
    case permanent      // video-specific, will not fix itself (private/removed/geo/members/age/DRM)
    case scheduled      // video exists but is not available yet (premiere / upcoming live)
    case transient      // network/server hiccup, stalled, unknown -> bounded retries with backoff
    case environmental  // not the video's fault (429/bot-check/disk full/tool missing/folder gone)
    case cancelled      // user stopped it
}

struct DownloadFailure: Equatable, Sendable {
    var kind: DownloadFailureKind
    var userMessage: String
}

enum DownloadFailureClassifier {
    /// `text` = last ERROR lines from yt-dlp (+ our own synthetic messages).
    static func classify(_ text: String) -> DownloadFailure {
        let t = text.lowercased()
        func has(_ needles: [String]) -> Bool { needles.contains { t.contains($0) } }

        // environmental first: a 429 / bot check must never be blamed on the video
        if has(["http error 429", "too many requests", "rate-limited", "ip is likely being blocked",
                "not a bot", "no supported javascript runtime"]) {
            return .init(kind: .environmental, userMessage: "YouTube is limiting requests. Will retry later.")
        }
        if has(["no space left on device", "errno 28", "disk full"]) {
            return .init(kind: .environmental, userMessage: "The library disk is full.")
        }
        if has(["unable to open for writing", "read-only file system", "input/output error",
                "errno 5", "permission denied", "no such file or directory: '/volumes"]) {
            return .init(kind: .environmental, userMessage: "Cannot write to the library folder.")
        }
        if has(["could not be launched", "ffmpeg not found", "ffmpeg is not installed",
                "binary not found"]) {
            return .init(kind: .environmental, userMessage: "A required tool (yt-dlp/ffmpeg) is missing.")
        }
        if has(["premieres in", "premiere will begin", "this live event will begin",
                "live event will begin", "is upcoming"]) {
            return .init(kind: .scheduled, userMessage: "Not released yet.")
        }
        if has(["private video", "this video is private", "has been removed", "video unavailable",
                "no longer available", "account associated with this video has been terminated",
                "blocked it", "not made this video available in your country",
                "members-only", "join this channel", "members of this channel",
                "confirm your age", "age-restricted", "drm", "copyright", "this video is not available"]) {
            return .init(kind: .permanent, userMessage: "This video is not available on YouTube.")
        }
        return .init(kind: .transient, userMessage: String(text.prefix(200)))
    }
}

struct RetryPolicy: Sendable {
    var maxTransientAttempts = 5
    var transientBase: TimeInterval = 15 * 60       // 15 min
    var transientCap: TimeInterval = 24 * 3600      // 24 h
    var permanentReprobe: TimeInterval = 30 * 86400 // 30 d, single re-probe
    var scheduledRetry: TimeInterval = 6 * 3600

    /// Full-jitter exponential backoff (AWS Architecture Blog). `random` in 0...1 is injected for tests.
    func nextAttemptAt(kind: DownloadFailureKind, attemptCount: Int, now: Date,
                       random: Double = Double.random(in: 0...1)) -> Date? {
        switch kind {
        case .permanent:     return now.addingTimeInterval(permanentReprobe)
        case .scheduled:     return now.addingTimeInterval(scheduledRetry)
        case .cancelled:     return nil   // nil + errorKind == cancelled -> never auto
        case .environmental: return nil   // queue-level breaker owns the delay, not the video
        case .transient:
            guard attemptCount < maxTransientAttempts else { return nil } // parked: manual only
            let exp = min(transientCap, transientBase * pow(2, Double(max(0, attemptCount - 1))))
            return now.addingTimeInterval(max(60, exp * random))
        }
    }

    /// Whether the auto-requeue (after sync / at window open) may retry this video now.
    func isEligible(state: DownloadState, kind: DownloadFailureKind?, nextAttemptAt: Date?, now: Date) -> Bool {
        guard state == .error else { return true }
        guard let kind else { return true }           // legacy rows (pre-migration 10): treat as transient once
        if kind == .cancelled { return false }
        guard let at = nextAttemptAt else { return false }  // parked
        return at <= now
    }
}

enum DownloadState: String, Codable, Sendable { case queued, downloading, ready, error }

/// Queue-level circuit breaker: environmental failures (or N consecutive failures across
/// DIFFERENT videos with no success between) open it; one probe download is allowed after the delay.
struct DownloadCircuitBreaker: Sendable {
    private(set) var consecutiveFailures = 0
    private(set) var openUntil: Date?
    private(set) var trips = 0
    var threshold = 3
    let delays: [TimeInterval] = [15*60, 30*60, 60*60, 2*3600, 4*3600]

    mutating func recordSuccess() { consecutiveFailures = 0; openUntil = nil; trips = 0 }
    mutating func recordFailure(_ k: DownloadFailureKind, now: Date, random: Double = 1) {
        switch k {
        case .cancelled: return
        case .environmental: consecutiveFailures = max(consecutiveFailures + 1, threshold)
        default: consecutiveFailures += 1
        }
        if consecutiveFailures >= threshold && openUntil == nil {
            let d = delays[min(trips, delays.count - 1)]
            openUntil = now.addingTimeInterval(d * (0.5 + 0.5 * random)); trips += 1
        }
    }
    func isOpen(now: Date) -> Bool { openUntil.map { now < $0 } ?? false }
    /// After the delay passes, half-open: allow exactly one probe; its outcome closes or re-trips.
    mutating func halfOpenIfDue(now: Date) { if let u = openUntil, now >= u { openUntil = nil; consecutiveFailures = threshold - 1 } }
}

// ---- window -----------------------------------------------------------------------------
struct DownloadWindow: Sendable, Equatable {
    var startMinute = 23 * 60   // 23:00
    var endMinute = 4 * 60      // 04:00 (exclusive)
    func contains(_ date: Date, calendar: Calendar) -> Bool {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return startMinute <= endMinute ? (m >= startMinute && m < endMinute) : (m >= startMinute || m < endMinute)
    }
    /// Next instant the open/closed status flips (DST-safe: asks Calendar, never adds 86400).
    func nextTransition(after date: Date, calendar: Calendar) -> Date {
        let target = contains(date, calendar: calendar) ? endMinute : startMinute
        var dc = DateComponents(); dc.hour = target / 60; dc.minute = target % 60; dc.second = 0
        return calendar.nextDate(after: date, matching: dc, matchingPolicy: .nextTime) ?? date.addingTimeInterval(3600)
    }
}

enum DownloadHold: Equatable, Sendable {
    case starting, playback, userPaused, libraryUnavailable, dependencyMissing, lowDisk
    case outsideWindow(opensAt: Date), backoff(until: Date)
}

struct DownloadGateInputs: Sendable {
    var now: Date
    var window: DownloadWindow
    var scheduleEnabled = true
    var started = true
    var playbackActive = false
    var userPaused = false
    var libraryAvailable = true
    var toolsOK = true
    var freeBytes: Int64 = .max
    var minFreeBytes: Int64 = 10 << 30
    var breaker: DownloadCircuitBreaker = .init()
}

enum DownloadGate {
    /// Ordered by display priority; all that apply are enforced. Empty == open.
    static func holds(_ i: DownloadGateInputs, calendar: Calendar) -> [DownloadHold] {
        var h: [DownloadHold] = []
        if !i.started { h.append(.starting) }
        if i.playbackActive { h.append(.playback) }
        if i.userPaused { h.append(.userPaused) }
        if !i.libraryAvailable { h.append(.libraryUnavailable) }
        if !i.toolsOK { h.append(.dependencyMissing) }
        if i.freeBytes < i.minFreeBytes { h.append(.lowDisk) }
        if i.scheduleEnabled, !i.window.contains(i.now, calendar: calendar) {
            h.append(.outsideWindow(opensAt: i.window.nextTransition(after: i.now, calendar: calendar)))
        }
        if let u = i.breaker.openUntil, i.breaker.isOpen(now: i.now) { h.append(.backoff(until: u)) }
        return h
    }
}
