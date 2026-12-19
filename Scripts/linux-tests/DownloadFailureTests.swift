import Foundation

// Classifier signatures (PS-03 + pipeline-files F8/F9), retry/backoff math
// with injected randomness, and the circuit-breaker lifecycle.
func runDownloadFailureTests() {
    func kind(_ lines: [String], exit: Int32? = 1, stalled: Bool = false) -> DownloadFailureKind {
        DownloadFailureClassifier.classify(errorLines: lines, exitCode: exit, wasStalled: stalled)
    }

    suite("DownloadFailureKind raw values (WebUI contract)")
    checkEqual(DownloadFailureKind.permanent.rawValue, "permanent")
    checkEqual(DownloadFailureKind.scheduled.rawValue, "scheduled")
    checkEqual(DownloadFailureKind.transient.rawValue, "transient")
    checkEqual(DownloadFailureKind.rateLimited.rawValue, "rateLimited")
    checkEqual(DownloadFailureKind.environment.rawValue, "environment")
    checkEqual(DownloadFailureKind.toolOutdated.rawValue, "toolOutdated")
    checkEqual(DownloadFailureKind.corrupt.rawValue, "corrupt")
    checkEqual(DownloadFailureKind.cancelled.rawValue, "cancelled")
    checkEqual(DownloadFailureKind.allCases.count, 8)
    let encoded = (try? JSONEncoder().encode(DownloadFailureKind.rateLimited)).flatMap { String(data: $0, encoding: .utf8) }
    checkEqual(encoded ?? "", "\"rateLimited\"", "Codable uses the raw value")

    suite("Classifier: permanent")
    let permanent = [
        "ERROR: [youtube] abc: Private video. Sign in if you've been granted access to this video",
        "ERROR: [youtube] abc: This video is private",
        "ERROR: [youtube] abc: Video unavailable",
        "ERROR: [youtube] abc: This video has been removed by the uploader",
        "ERROR: [youtube] abc: This video is no longer available because the YouTube account associated with this video has been terminated.",
        "ERROR: [youtube] abc: The uploader has not made this video available in your country",
        "ERROR: [youtube] abc: Video unavailable. The uploader has blocked it in your country on copyright grounds",
        "ERROR: [youtube] abc: Join this channel to get access to members-only content like this video",
        "ERROR: [youtube] abc: This video is available to this channel's members on level: X. Join this channel to get access",
        "ERROR: [youtube] abc: Sign in to confirm your age. This video may be inappropriate for some users.",
        "ERROR: [youtube] abc: This video is age-restricted and only available on YouTube",
        "ERROR: [youtube] abc: This video is DRM protected",
        "ERROR: [youtube] abc: Video unavailable. This video contains content from X, who has blocked it on copyright grounds",
    ]
    for line in permanent { checkEqual(kind([line]), .permanent, line) }

    suite("Classifier: scheduled")
    checkEqual(kind(["ERROR: [youtube] abc: Premieres in 2 hours"]), .scheduled)
    checkEqual(kind(["ERROR: [youtube] abc: Premiere will begin shortly"]), .scheduled)
    checkEqual(kind(["ERROR: [youtube] abc: This live event will begin in 3 days."]), .scheduled)
    checkEqual(kind(["ERROR: [youtube] abc: Video unavailable. This live event will begin in 5 hours"]), .scheduled,
               "scheduled beats the generic 'video unavailable'")

    suite("Classifier: rateLimited (never permanent)")
    checkEqual(kind(["ERROR: [youtube] abc: Sign in to confirm you're not a bot. Use --cookies-from-browser"]), .rateLimited)
    checkEqual(kind(["ERROR: [youtube] abc: Sign in to confirm you\u{2019}re not a bot"]), .rateLimited, "curly apostrophe")
    checkEqual(kind(["ERROR: unable to download video data: HTTP Error 429: Too Many Requests"]), .rateLimited)
    checkEqual(kind(["ERROR: [youtube] abc: Too many requests"]), .rateLimited)
    checkEqual(kind(["ERROR: [youtube] abc: This content isn't available, try again later."]), .rateLimited)
    checkEqual(kind(["ERROR: [youtube] abc: Video unavailable. This content isn't available, try again later."]), .rateLimited,
               "soft-block wording is not 'video unavailable'")
    checkEqual(kind(["ERROR: [youtube] abc: The current session has been rate-limited by YouTube for up to an hour"]), .rateLimited)
    checkEqual(kind(["ERROR: [youtube] abc: All player responses are invalid. Your IP is likely being blocked by Youtube"]), .rateLimited)
    checkEqual(kind(["ERROR: unable to download video data: HTTP Error 403: Forbidden"]), .rateLimited)
    check(kind(["ERROR: [youtube] abc: Sign in to confirm you're not a bot"]) != .permanent, "bot check is never permanent")
    checkEqual(kind(["ERROR: Sign in to confirm you're not a bot", "ERROR: Video unavailable"]), .rateLimited,
               "rateLimited signature wins over a permanent one in the same run")

    suite("Classifier: environment")
    checkEqual(kind(["ERROR: unable to write data: [Errno 28] No space left on device"]), .environment)
    checkEqual(kind(["ERROR: unable to open for writing: [Errno 30] Read-only file system: '/Volumes/X/a.part'"]), .environment)
    checkEqual(kind(["ERROR: [Errno 5] Input/output error"]), .environment)
    checkEqual(kind(["ERROR: [Errno 13] Permission denied: '/Volumes/Lib/a.mp4'"]), .environment)
    checkEqual(kind(["ERROR: Postprocessing: ffprobe and ffmpeg not found. Please install"]), .environment)
    checkEqual(kind(["ERROR: yt-dlp could not be launched"]), .environment)
    checkEqual(kind([], exit: -1), .environment, "launch failure without output")
    checkEqual(kind(["ERROR: No space left on device", "ERROR: Video unavailable"]), .environment, "environment wins")
    check(kind(["ERROR: [Errno 54] Connection reset by peer"]) != .environment, "Errno 54 is not Errno 5")

    suite("Classifier: toolOutdated")
    checkEqual(kind(["ERROR: [youtube] abc: Requested format is not available. Use --list-formats for a list of available formats"]), .toolOutdated)
    checkEqual(kind(["ERROR: [youtube] abc: nsig extraction failed: Some formats may be missing"]), .toolOutdated)
    checkEqual(kind(["ERROR: [youtube] abc: Unable to extract initial player response; please report this issue on https://github.com/yt-dlp/yt-dlp/issues"]), .toolOutdated)
    checkEqual(kind(["WARNING: [youtube] No supported JavaScript runtime could be found. Only deno is enabled by default"]), .toolOutdated)
    checkEqual(kind(["ERROR: [youtube] abc: Private video", "ERROR: Unable to extract x"]), .permanent, "specific permanent wins over generic tool text")

    suite("Classifier: transient and unknown")
    checkEqual(kind(["ERROR: unable to download video data: HTTP Error 503: Service Unavailable"]), .transient)
    checkEqual(kind(["ERROR: [download] Got error: The read operation timed out"]), .transient)
    checkEqual(kind(["ERROR: [Errno 54] Connection reset by peer"]), .transient)
    checkEqual(kind(["ERROR: something nobody has seen before"]), .transient, "unknown defaults to transient, never permanent")
    checkEqual(kind([]), .transient, "no output, ordinary exit code")
    checkEqual(kind([], exit: -2, stalled: true), .transient, "stall")
    checkEqual(kind([], exit: nil, stalled: false), .transient)
    checkEqual(kind(["ERROR: No space left on device"], exit: -2, stalled: true), .environment, "specific text beats the stall flag")

    suite("userMessage")
    // A missing JavaScript runtime is not fixed by updating yt-dlp: the message says which it is.
    let jsMsg = DownloadFailureClassifier.userMessage(
        for: .toolOutdated, errorLines: ["ERROR: No supported JavaScript runtime could be found"])
    check(jsMsg.lowercased().contains("javascript runtime"), "JS-runtime failure names the runtime: \(jsMsg)")
    check(DownloadFailureClassifier.userMessage(for: .toolOutdated, errorLines: ["ERROR: nsig extraction failed"])
            .contains("out of date"), "other tool failures still say out of date")
    check(!DownloadFailureClassifier.userMessage(for: .transient, errorLines: []).isEmpty)
    checkEqual(DownloadFailureClassifier.userMessage(for: .transient, errorLines: ["ERROR: boom"]), "boom")
    check(DownloadFailureClassifier.userMessage(for: .transient, errorLines: [String(repeating: "x", count: 500)]).count <= 200)
    for k in DownloadFailureKind.allCases {
        check(!DownloadFailureClassifier.userMessage(for: k, errorLines: []).isEmpty, "message for \(k)")
    }

    // ---- RetryPolicy -------------------------------------------------------
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let policy = RetryPolicy()
    func delay(_ k: DownloadFailureKind, _ n: Int, _ r: Double) -> TimeInterval? {
        policy.nextAttempt(kind: k, attemptCount: n, now: now, random: r).map { $0.timeIntervalSince(now) }
    }

    suite("RetryPolicy: transient full-jitter exponential backoff")
    checkEqual(delay(.transient, 1, 1) ?? -1, 15 * 60, "attempt 1 ceiling 15 min")
    checkEqual(delay(.transient, 2, 1) ?? -1, 30 * 60)
    checkEqual(delay(.transient, 3, 1) ?? -1, 60 * 60)
    checkEqual(delay(.transient, 4, 1) ?? -1, 120 * 60, "attempt 4 ceiling 2 h")
    checkEqual(delay(.transient, 3, 0.5) ?? -1, 30 * 60, "full jitter scales the ceiling")
    checkEqual(delay(.transient, 2, 0) ?? -1, 60, "never sooner than the 60 s floor")
    check(delay(.transient, 5, 1) == nil, "5th failure parks the video")
    check(delay(.transient, 9, 0.3) == nil, "stays parked")
    var big = RetryPolicy(); big.maxTransientAttempts = 20
    checkEqual(big.nextAttempt(kind: .transient, attemptCount: 15, now: now, random: 1)?.timeIntervalSince(now) ?? -1,
               24 * 3600, "capped at 24 h")
    checkEqual(delay(.transient, 1, 7) ?? -1, 15 * 60, "random clamped to 0...1")
    checkEqual(delay(.corrupt, 1, 1) ?? -1, 15 * 60, "corrupt follows the transient curve")
    check(delay(.corrupt, 5, 1) == nil, "corrupt parks too")
    for _ in 0..<200 {
        let d = policy.nextAttempt(kind: .transient, attemptCount: 3, now: now)
        check(d != nil && d! >= now.addingTimeInterval(60) && d! <= now.addingTimeInterval(3600), "default RNG stays within the window")
    }

    suite("RetryPolicy: other kinds")
    checkEqual(delay(.permanent, 1, 0.5) ?? -1, 30 * 86400, "permanent re-probe after 30 d")
    check(delay(.permanent, 2, 0.5) == nil, "permanent is re-probed once, then manual only")
    checkEqual(delay(.scheduled, 1, 0.1) ?? -1, 6 * 3600, "scheduled +6 h")
    checkEqual(delay(.scheduled, 7, 0.9) ?? -1, 6 * 3600)
    check(delay(.scheduled, 40, 0.9) == nil, "scheduled safety valve")
    checkEqual(delay(.rateLimited, 1, 0) ?? -1, 3600)
    checkEqual(delay(.rateLimited, 1, 1) ?? -1, 7200)
    checkEqual(delay(.environment, 3, 0.5) ?? -1, 30 * 60)
    checkEqual(delay(.toolOutdated, 3, 0.5) ?? -1, 6 * 3600)
    check(delay(.cancelled, 1, 0.5) == nil, "cancelled is never automatic")

    suite("RetryPolicy.isEligible")
    let past = now.addingTimeInterval(-1), future = now.addingTimeInterval(1)
    check(policy.isEligible(kind: nil, attemptCount: 0, nextAttemptAt: nil, now: now), "legacy row (no kind) is eligible once")
    check(!policy.isEligible(kind: .cancelled, attemptCount: 0, nextAttemptAt: past, now: now), "cancelled never")
    check(!policy.isEligible(kind: .transient, attemptCount: 5, nextAttemptAt: past, now: now), "parked by attempt count")
    check(!policy.isEligible(kind: .transient, attemptCount: 2, nextAttemptAt: nil, now: now), "parked: no next attempt")
    check(!policy.isEligible(kind: .transient, attemptCount: 2, nextAttemptAt: future, now: now), "not yet due")
    check(policy.isEligible(kind: .transient, attemptCount: 2, nextAttemptAt: past, now: now), "due")
    check(policy.isEligible(kind: .transient, attemptCount: 2, nextAttemptAt: now, now: now), "due exactly now")
    check(policy.isEligible(kind: .permanent, attemptCount: 1, nextAttemptAt: past, now: now), "permanent re-probe due")
    check(!policy.isEligible(kind: .permanent, attemptCount: 1, nextAttemptAt: future, now: now), "permanent not yet")
    check(policy.isEligible(kind: .rateLimited, attemptCount: 1, nextAttemptAt: past, now: now))
    check(policy.isEligible(kind: .environment, attemptCount: 99, nextAttemptAt: past, now: now), "environment has no attempt budget")
    check(policy.isEligible(kind: .toolOutdated, attemptCount: 99, nextAttemptAt: past, now: now))

    // ---- Circuit breaker ----------------------------------------------------
    suite("DownloadCircuitBreaker lifecycle")
    do {
        var b = DownloadCircuitBreaker()
        check(!b.isOpen(now: now), "starts closed")
        check(b.allowAttempt(now: now))
        b.recordFailure(.transient, now: now, random: 1)
        b.recordFailure(.transient, now: now, random: 1)
        check(!b.isOpen(now: now), "two failures do not open it")
        b.recordSuccess()
        b.recordFailure(.transient, now: now, random: 1)
        b.recordFailure(.corrupt, now: now, random: 1)
        check(!b.isOpen(now: now), "success resets the streak")
        b.recordFailure(.toolOutdated, now: now, random: 1)
        check(b.isOpen(now: now), "three consecutive failures open it")
        check(!b.allowAttempt(now: now), "no attempts while open")
        checkEqual(b.opensAgainAt() ?? now, now.addingTimeInterval(15 * 60), "first delay 15 min (random 1)")
        check(b.isOpen(now: now.addingTimeInterval(14 * 60)))
        check(!b.allowAttempt(now: now.addingTimeInterval(14 * 60)))

        // Half-open: exactly one probe.
        let due = now.addingTimeInterval(15 * 60)
        check(!b.isOpen(now: due), "due")
        check(b.allowAttempt(now: due), "first probe granted")
        check(!b.allowAttempt(now: due), "second concurrent probe refused")
        check(b.isOpen(now: due), "queue held while the probe runs")
        // Probe fails -> re-trip with the next delay.
        b.recordFailure(.transient, now: due, random: 1)
        check(b.isOpen(now: due))
        checkEqual(b.opensAgainAt() ?? now, due.addingTimeInterval(30 * 60), "second delay 30 min")
        // Probe succeeds -> closed, escalation reset.
        let due2 = due.addingTimeInterval(30 * 60)
        check(b.allowAttempt(now: due2))
        b.recordSuccess()
        check(!b.isOpen(now: due2) && b.allowAttempt(now: due2) && b.allowAttempt(now: due2), "closed allows everything")
        checkEqual(b.trips, 0)
        checkEqual(b.consecutiveFailures, 0)
    }
    do {
        var b = DownloadCircuitBreaker()
        b.recordFailure(.rateLimited, now: now, random: 0)
        check(b.isOpen(now: now), "one rateLimited opens it")
        checkEqual(b.opensAgainAt() ?? now, now.addingTimeInterval(15 * 60 * 0.5), "jitter factor 0.5 at random 0")
    }
    do {
        var b = DownloadCircuitBreaker()
        b.recordFailure(.environment, now: now, random: 1)
        check(b.isOpen(now: now), "one environment failure opens it")
    }
    do {
        // Escalation: 15/30/60/120/240 then stays at 240.
        var b = DownloadCircuitBreaker()
        var t = now
        var observed: [TimeInterval] = []
        for _ in 0..<7 {
            b.recordFailure(.rateLimited, now: t, random: 1)
            let until = b.opensAgainAt() ?? t
            observed.append(until.timeIntervalSince(t) / 60)
            t = until
            check(b.allowAttempt(now: t), "probe after delay")
        }
        checkEqual(observed, [15, 30, 60, 120, 240, 240, 240])
    }
    do {
        // Video-specific outcomes neither trip nor reset, and free the probe.
        var b = DownloadCircuitBreaker()
        b.recordFailure(.transient, now: now, random: 1)
        b.recordFailure(.transient, now: now, random: 1)
        b.recordFailure(.permanent, now: now, random: 1)
        b.recordFailure(.scheduled, now: now, random: 1)
        b.recordFailure(.cancelled, now: now, random: 1)
        check(!b.isOpen(now: now), "permanent/scheduled/cancelled do not count")
        b.recordFailure(.transient, now: now, random: 1)
        check(b.isOpen(now: now), "the streak survived them")
        let due = now.addingTimeInterval(15 * 60)
        check(b.allowAttempt(now: due))
        b.recordFailure(.permanent, now: due, random: 1)    // probe turned out to be a dead video
        check(!b.isOpen(now: due), "probe slot released")
        check(b.allowAttempt(now: due), "another probe may run")
        b.recordFailure(.cancelled, now: due, random: 1)
        check(b.allowAttempt(now: due), "cancelled probe also releases the slot")
    }
    do {
        var b = DownloadCircuitBreaker()
        check(b == DownloadCircuitBreaker(), "Equatable")
        b.recordFailure(.rateLimited, now: now, random: 1)
        check(b != DownloadCircuitBreaker())
        let copy = b
        b.recordSuccess()
        check(copy.isOpen(now: now), "value semantics")
    }
}
