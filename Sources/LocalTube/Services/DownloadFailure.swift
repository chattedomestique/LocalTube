import Foundation

// MARK: - Download failure taxonomy, retry policy and circuit breaker
//
// Pure and Foundation-only (compiled and unit-tested on Linux). Evidence and
// rationale: docs/research-2026-12/pipeline-state.md (PS-03) and
// pipeline-files.md (F8, F9). Everything here is a value computation; the
// download engine owns the side effects (persisting counters, requeueing).
//
// Why one taxonomy: before this, every `.error` video was retried after every
// sync, private/removed videos forever, and a YouTube bot-check failed the
// whole queue. Now each failure is classified once, and the class decides
// whether, when and how often it is retried.

/// Why a download failed. The raw values are persisted (`videos.error_kind`)
/// and sent to the WebUI as `downloadErrorKind`; do not rename them.
enum DownloadFailureKind: String, Sendable, Codable, Equatable, CaseIterable {
    /// Video-specific and will not fix itself: private, removed, geo-blocked,
    /// members-only, age-gated, DRM. Re-probed once after 30 days.
    case permanent
    /// Exists but is not available yet (premiere / upcoming live stream).
    case scheduled
    /// Network hiccup, server error, stall, or anything we do not recognise.
    /// Bounded retries with backoff, then parked.
    case transient
    /// YouTube is limiting us (HTTP 429/403, bot check). Not the video's
    /// fault; opens the circuit breaker.
    case rateLimited
    /// The machine is at fault: disk full, library volume gone, read-only,
    /// binary missing. Not the video's fault; opens the circuit breaker.
    case environment
    /// yt-dlp is too old / lacks a JS runtime ("Requested format is not
    /// available", nsig extraction failed, ...). Surface to the admin.
    case toolOutdated
    /// The download "succeeded" but the file failed `MediaValidator`.
    case corrupt
    /// The user stopped it. Never retried automatically.
    case cancelled
}

// MARK: - Classifier

enum DownloadFailureClassifier {

    // Mirror ShellRunner.launchFailedExitCode / notLaunchedExitCode. Duplicated
    // on purpose so this file stays free of any dependency on the runner (a
    // test pins that the values still agree).
    static let launchFailedExitCode: Int32 = -1
    /// `ShellRunner.stream`'s report when `shouldLaunch` said no: nothing ran.
    static let notLaunchedExitCode: Int32 = -3

    /// Classifies a failed yt-dlp run from its collected ERROR (and a few
    /// WARNING) lines. Matching is case-insensitive substring matching with
    /// curly apostrophes folded to straight ones, in this priority order:
    ///
    ///   environment > rateLimited > scheduled > permanent > toolOutdated
    ///
    /// Environment and rate-limit signatures come first so that a 429, a disk
    /// error or "Sign in to confirm you're not a bot" is never blamed on the
    /// video (and so never parks it as `permanent`). Unknown text is
    /// `transient`: a wrong guess then costs a capped retry, never a lost
    /// video. `wasStalled` (inactivity watchdog) is transient unless the
    /// output says something more specific.
    static func classify(errorLines: [String], exitCode: Int32?, wasStalled: Bool) -> DownloadFailureKind {
        // The runner refused the spawn (the player opened, the window closed):
        // nothing ran, so this is a pause and never a failure. The engine maps
        // it to a suspend before classifying; this keeps any other caller from
        // counting it against a video or the breaker.
        if exitCode == notLaunchedExitCode && errorLines.isEmpty { return .cancelled }

        let text = normalized(errorLines)
        func has(_ needles: [String]) -> Bool { needles.contains { text.contains($0) } }

        if has(environmentSignatures) || has(offlineSignatures) { return .environment }
        if has(rateLimitSignatures) { return .rateLimited }
        if has(scheduledSignatures) { return .scheduled }
        if has(permanentSignatures) { return .permanent }
        if has(toolOutdatedSignatures) { return .toolOutdated }

        // Nothing recognisable. A process that never started is a machine
        // problem (missing/non-executable yt-dlp), not the video's.
        if exitCode == launchFailedExitCode && errorLines.isEmpty && !wasStalled { return .environment }
        return .transient
    }

    /// For a failure classified `.environment`: true when the whole machine is
    /// at fault (disk full, volume gone/read-only, tool missing), false when
    /// only this video's path is (permission denied, I/O error on its file).
    /// Unknown text is systemic: holding the queue is the safe default. A
    /// systemic failure keeps the video queued and opens the breaker; a
    /// path-specific one is counted against the video and parks it after the
    /// transient budget, so one poison file cannot starve the queue (HB-1).
    static func isSystemicEnvironment(errorLines: [String]) -> Bool {
        let text = normalized(errorLines)
        if systemicEnvironmentSignatures.contains(where: { text.contains($0) }) { return true }
        if pathSpecificEnvironmentSignatures.contains(where: { text.contains($0) }) { return false }
        return true
    }

    /// True when the run died because the Mac has no working internet (DNS
    /// cannot resolve, no route): an offline night must not be blamed on the
    /// video. Such a failure is `.environment` and systemic: the video stays
    /// queued with its attempt budget untouched and the breaker holds the queue
    /// until a probe gets through (CG-12). A line that ALSO names a disk or
    /// permission problem is that problem instead.
    static func isOffline(errorLines: [String]) -> Bool {
        let text = normalized(errorLines)
        guard offlineSignatures.contains(where: { text.contains($0) }) else { return false }
        return !environmentSignatures.contains(where: { text.contains($0) })
    }

    private static func normalized(_ lines: [String]) -> String {
        lines.joined(separator: "\n")
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .lowercased()
    }

    /// Short English message for the card / log. The WebUI localises by kind;
    /// this is the fallback and what lands in `download_error`.
    static func userMessage(for kind: DownloadFailureKind, errorLines: [String]) -> String {
        switch kind {
        case .permanent:    return "This video is not available on YouTube."
        case .scheduled:    return "Not released yet. Will try again later."
        case .rateLimited:  return "YouTube is limiting requests. Will retry later."
        case .environment:
            return isOffline(errorLines: errorLines)
                ? "No internet connection. Will retry later."
                : "Cannot write to the library folder, or a required tool is missing."
        case .toolOutdated:
            // A missing JavaScript runtime is not fixed by updating yt-dlp, so
            // say which one it is; the parent UI keys its advice off this text.
            let jsMissing = errorLines.contains { $0.lowercased().contains("javascript runtime") }
            return jsMissing
                ? "yt-dlp needs a JavaScript runtime (such as Deno or Node) to read this video."
                : "yt-dlp looks out of date. Update it and try again."
        case .corrupt:      return "The downloaded file failed validation."
        case .cancelled:    return "Cancelled."
        case .transient:
            let last = errorLines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
            let cleaned = last.replacingOccurrences(of: "ERROR: ", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? "Download failed. Will retry later." : String(cleaned.prefix(200))
        }
    }

    // Signature tables. Substrings, already lowercased, straight apostrophes.
    // The yt-dlp-sourced strings are verified against yt-dlp source (see
    // pipeline-state.md Q1); the private/removed family is from knowledge,
    // which is why unknown text defaults to transient and never to permanent.

    private static let environmentSignatures = [
        "no space left on device", "[errno 28]", "disk full",
        "unable to open for writing", "read-only file system", "[errno 30]",
        "input/output error", "[errno 5]", "[errno 13]", "permission denied",
        "no such file or directory: '/volumes",
        // A yanked volume: macOS reports ENXIO / ENODEV once the node is gone
        // (LC-6) before the unmount notification reaches the app.
        "[errno 6]", "device not configured", "[errno 19]", "no such device",
        "could not be launched", "ffmpeg not found", "ffmpeg is not installed",
        "ffprobe and ffmpeg not found", "binary not found",
    ]

    /// Environment failures that say the MACHINE is at fault for every video
    /// (disk full, library volume gone or read-only, a tool missing). Only
    /// these may open the queue-wide circuit breaker (HB-1).
    private static let systemicEnvironmentSignatures = [
        "no space left on device", "[errno 28]", "disk full",
        "read-only file system", "[errno 30]",
        "no such file or directory: '/volumes",
        "[errno 6]", "device not configured", "[errno 19]", "no such device",
        "could not be launched", "ffmpeg not found", "ffmpeg is not installed",
        "ffprobe and ffmpeg not found", "binary not found",
    ] + offlineSignatures

    /// The Mac is offline: DNS cannot resolve or there is no route. Python's
    /// resolver errors are `[Errno -2/-3/-5]` on Linux and `[Errno 8]`
    /// ("nodename nor servname provided") on macOS; the socket errors carry
    /// their own text. Anything flakier than that (resets, timeouts, refused
    /// connections) stays an ordinary per-video `transient`.
    private static let offlineSignatures = [
        "temporary failure in name resolution", "name or service not known",
        "nodename nor servname", "no address associated with hostname",
        "getaddrinfo failed", "failed to resolve", "could not resolve host",
        "network is unreachable", "network is down", "no route to host",
        "[errno -2]", "[errno -3]", "[errno -5]", "[errno 8]",
    ]

    /// Environment failures that are specific to one video's path: a root-
    /// owned leftover, a bad sector, a folder that cannot be created. Retrying
    /// the same video cannot help the others, and the same video must not
    /// starve them. Python/POSIX wording first, then what Foundation's
    /// FileManager says for the same problems (the app's own mkdir): "A file
    /// with the same name already exists.", "You don't have permission to
    /// save the file ... in the folder ...", `NSCocoaErrorDomain error 512`.
    /// (Typographic apostrophes are folded before matching.) A genuinely
    /// systemic text is matched first by `isSystemicEnvironment`, so none of
    /// these can turn a full disk or a read-only volume into a per-video
    /// failure.
    private static let pathSpecificEnvironmentSignatures = [
        "input/output error", "[errno 5]", "[errno 13]", "permission denied",
        "unable to open for writing",
        "[errno 17]", "file exists", "[errno 20]", "not a directory",
        "already exists", "don't have permission", "couldn't be saved in the folder",
        "nscocoaerrordomain error 512", "nscocoaerrordomain error 513",
        "nscocoaerrordomain error 516", "nscocoaerrordomain error 517",
    ]

    private static let rateLimitSignatures = [
        "http error 429", "too many requests", "rate-limited", "rate limited",
        "ip is likely being blocked", "not a bot", "http error 403",
        // YouTube's soft block: "Video unavailable. This content isn't
        // available, try again later." Looks permanent, is not.
        "isn't available, try again later", "try again later",
    ]

    private static let scheduledSignatures = [
        "premieres in", "premiere will begin", "this live event will begin",
        "live event will begin", "is upcoming",
    ]

    private static let permanentSignatures = [
        "private video", "this video is private", "has been removed",
        "video unavailable", "no longer available", "this video is not available",
        "account associated with this video has been terminated",
        "blocked it", "not made this video available in your country",
        "members-only", "join this channel", "members of this channel",
        "confirm your age", "age-restricted", "drm protected", "drm-protected",
        "copyright",
    ]

    private static let toolOutdatedSignatures = [
        "requested format is not available", "nsig extraction failed",
        "unable to extract", "no supported javascript runtime", "javascript runtime",
        "confirm you are on the latest version", "please report this issue",
    ]
}

// MARK: - Retry policy

/// When a failed video may be tried again. Value type; all randomness is
/// injected so the math is testable.
struct RetryPolicy: Sendable, Equatable {
    /// Transient/corrupt failures allowed before the video is parked.
    var maxTransientAttempts = 5
    /// Full-jitter exponential backoff: delay ~ U(0, min(cap, base * 2^(n-1))).
    var transientBase: TimeInterval = 15 * 60
    var transientCap: TimeInterval = 24 * 3600
    /// Never sooner than this, so a lucky ~0 draw cannot hot-loop.
    var minimumDelay: TimeInterval = 60
    /// One re-probe of a permanent failure after 30 days, then manual only.
    var permanentReprobe: TimeInterval = 30 * 86400
    var permanentMaxAttempts = 1
    var scheduledRetry: TimeInterval = 6 * 3600
    /// Safety valve if the engine counts scheduled probes (it need not).
    var scheduledMaxAttempts = 40
    /// Rate limiting: 1-2 h (jittered). The circuit breaker holds the queue;
    /// this only spaces the individual video's next try.
    var rateLimitedRetry: TimeInterval = 3600
    var environmentRetry: TimeInterval = 30 * 60
    var toolOutdatedRetry: TimeInterval = 6 * 3600

    /// The earliest moment an automatic retry may start, or nil when the
    /// video must not be retried automatically ("parked": only an admin's
    /// "Try again" resets it). `attemptCount` includes the attempt that just
    /// failed. `random` is a draw in 0...1.
    func nextAttempt(kind: DownloadFailureKind,
                     attemptCount: Int,
                     now: Date,
                     random: Double = Double.random(in: 0...1)) -> Date? {
        let r = min(1, max(0, random))
        switch kind {
        case .cancelled:
            return nil
        case .permanent:
            return attemptCount <= permanentMaxAttempts ? now.addingTimeInterval(permanentReprobe) : nil
        case .scheduled:
            return attemptCount < scheduledMaxAttempts ? now.addingTimeInterval(scheduledRetry) : nil
        case .transient, .corrupt:
            guard attemptCount < maxTransientAttempts else { return nil }   // parked
            let exponent = Double(max(0, attemptCount - 1))
            let ceiling = min(transientCap, transientBase * pow(2, exponent))
            return now.addingTimeInterval(max(minimumDelay, ceiling * r))
        case .rateLimited:
            return now.addingTimeInterval(rateLimitedRetry * (1 + r))
        case .environment:
            return now.addingTimeInterval(environmentRetry)
        case .toolOutdated:
            return now.addingTimeInterval(toolOutdatedRetry)
        }
    }

    /// Whether the auto-requeue (after sync / at window open) may retry a
    /// failed video now. `kind == nil` is a legacy pre-migration row: eligible
    /// so the engine can classify it once. A nil `nextAttemptAt` with a known
    /// kind means parked.
    func isEligible(kind: DownloadFailureKind?,
                    attemptCount: Int,
                    nextAttemptAt: Date?,
                    now: Date) -> Bool {
        guard let kind else { return true }
        switch kind {
        case .cancelled:
            return false
        case .transient, .corrupt:
            guard attemptCount < maxTransientAttempts else { return false }
        case .permanent, .scheduled, .rateLimited, .environment, .toolOutdated:
            break
        }
        guard let nextAttemptAt else { return false }
        return nextAttemptAt <= now
    }
}

// MARK: - Circuit breaker

/// Queue-level breaker. One rate-limit or environment failure, or three
/// consecutive failures with no success in between, opens it for 15/30/60/
/// 120/240 minutes (escalating per trip, jittered 50-100 %). After the delay
/// it is half-open: exactly one probe download may run; success closes it
/// (and resets the escalation), failure re-trips with the next delay.
///
/// Video-specific outcomes (`permanent`, `scheduled`) and `cancelled` say
/// nothing about the health of the pipeline: they neither count as failures
/// nor reset the streak; they only release a half-open probe slot.
///
/// Time and randomness are injected (`now`, `random`), so the lifecycle is
/// deterministic in tests.
struct DownloadCircuitBreaker: Sendable, Equatable {
    enum State: Sendable, Equatable {
        case closed
        case open(until: Date)
        case halfOpen(probeInFlight: Bool)
    }

    private(set) var state: State = .closed
    private(set) var consecutiveFailures = 0
    private(set) var trips = 0
    var threshold = 3
    var delays: [TimeInterval] = [15 * 60, 30 * 60, 60 * 60, 2 * 3600, 4 * 3600]

    init(threshold: Int = 3) { self.threshold = threshold }

    /// True while new downloads must not start (open and not yet due, or a
    /// half-open probe is already running). Pure; does not transition.
    func isOpen(now: Date) -> Bool {
        switch state {
        case .closed: return false
        case .open(let until): return now < until
        case .halfOpen(let inFlight): return inFlight
        }
    }

    /// When the breaker next allows a probe, if it is currently open.
    func opensAgainAt() -> Date? {
        if case .open(let until) = state { return until }
        return nil
    }

    /// Ask permission to start one download. Closed: yes. Open and due:
    /// becomes half-open and grants the single probe. Half-open with the
    /// probe not yet handed out: grants it. Otherwise no.
    mutating func allowAttempt(now: Date) -> Bool {
        switch state {
        case .closed:
            return true
        case .open(let until):
            guard now >= until else { return false }
            state = .halfOpen(probeInFlight: true)
            return true
        case .halfOpen(let inFlight):
            guard !inFlight else { return false }
            state = .halfOpen(probeInFlight: true)
            return true
        }
    }

    mutating func recordSuccess() {
        state = .closed
        consecutiveFailures = 0
        trips = 0
    }

    mutating func recordFailure(_ kind: DownloadFailureKind, now: Date, random: Double = Double.random(in: 0...1)) {
        switch kind {
        case .cancelled, .permanent, .scheduled:
            releaseProbe()
            return
        case .rateLimited, .environment:
            consecutiveFailures = max(consecutiveFailures + 1, threshold)
        case .transient, .toolOutdated, .corrupt:
            consecutiveFailures += 1
        }
        switch state {
        case .closed:
            if consecutiveFailures >= threshold { trip(now: now, random: random) }
        case .halfOpen:
            trip(now: now, random: random)          // the probe failed
        case .open:
            break                                   // already open; a stray in-flight failure
        }
    }

    private mutating func releaseProbe() {
        if case .halfOpen = state { state = .halfOpen(probeInFlight: false) }
    }

    private mutating func trip(now: Date, random: Double) {
        let r = min(1, max(0, random))
        let base = delays[min(trips, delays.count - 1)]
        state = .open(until: now.addingTimeInterval(base * (0.5 + 0.5 * r)))
        trips += 1
    }
}
