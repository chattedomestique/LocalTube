import Foundation

// Pure policy tests for the engine's second fix pass (ENG1):
//
//   CG-5   the yt-dlp format presets: exact strings, H.264 + AAC first, AV1/VP9 kept out while
//          anything else exists, height caps kept, an unconstrained tail so that for every codec
//          pair YouTube serves a download does not fail for format reasons alone, and no codec
//          verdict anywhere in the validator.
//   CG-12  an offline night is an environment hold (no attempt budget, breaker), not per-video
//          failures, and says "No internet connection".
//   P1b    the runner's "not launched" exit code is mirrored in the classifier as a pause.
//
// Helpers are prefixed `eng1` / `Eng1`: every test file is compiled into one module.

func runEng1PolicyTests() {

    // =============================================================================================
    // CG-5: format presets
    // =============================================================================================

    suite("ENG1 CG-5: the format presets, pinned exactly")
    let g = "[vcodec!*=av01][vcodec!*=vp09][vcodec!*=vp9]"
    let a = "[acodec^=mp4a]"
    func ladder(_ h: Int) -> String {
        "bestvideo[vcodec^=avc1][height<=\(h)]+bestaudio\(a)/bestvideo[vcodec^=avc1][height<=\(h)]+bestaudio"
        + "/bestvideo\(g)[height<=\(h)]+bestaudio\(a)/best\(g)[height<=\(h)]"
        + "/bestvideo[vcodec^=avc1]+bestaudio\(a)/bestvideo[vcodec^=avc1]+bestaudio"
        + "/bestvideo[height<=\(h)]+bestaudio\(a)/bestvideo[height<=\(h)]+bestaudio/best[height<=\(h)]"
        + "/bestvideo+bestaudio/best"
    }
    // The literal strings (what yt-dlp is handed), written out so a typo in the builder cannot hide.
    checkEqual(DownloadQuality.p1080.ytDlpFormat,
               "bestvideo[vcodec^=avc1][height<=1080]+bestaudio[acodec^=mp4a]/bestvideo[vcodec^=avc1][height<=1080]+bestaudio/bestvideo[vcodec!*=av01][vcodec!*=vp09][vcodec!*=vp9][height<=1080]+bestaudio[acodec^=mp4a]/best[vcodec!*=av01][vcodec!*=vp09][vcodec!*=vp9][height<=1080]/bestvideo[vcodec^=avc1]+bestaudio[acodec^=mp4a]/bestvideo[vcodec^=avc1]+bestaudio/bestvideo[height<=1080]+bestaudio[acodec^=mp4a]/bestvideo[height<=1080]+bestaudio/best[height<=1080]/bestvideo+bestaudio/best")
    checkEqual(DownloadQuality.p720.ytDlpFormat,
               "bestvideo[vcodec^=avc1][height<=720]+bestaudio[acodec^=mp4a]/bestvideo[vcodec^=avc1][height<=720]+bestaudio/bestvideo[vcodec!*=av01][vcodec!*=vp09][vcodec!*=vp9][height<=720]+bestaudio[acodec^=mp4a]/best[vcodec!*=av01][vcodec!*=vp09][vcodec!*=vp9][height<=720]/bestvideo[vcodec^=avc1]+bestaudio[acodec^=mp4a]/bestvideo[vcodec^=avc1]+bestaudio/bestvideo[height<=720]+bestaudio[acodec^=mp4a]/bestvideo[height<=720]+bestaudio/best[height<=720]/bestvideo+bestaudio/best")
    checkEqual(DownloadQuality.p480.ytDlpFormat,
               "bestvideo[vcodec^=avc1][height<=480]+bestaudio[acodec^=mp4a]/bestvideo[vcodec^=avc1][height<=480]+bestaudio/bestvideo[vcodec!*=av01][vcodec!*=vp09][vcodec!*=vp9][height<=480]+bestaudio[acodec^=mp4a]/best[vcodec!*=av01][vcodec!*=vp09][vcodec!*=vp9][height<=480]/bestvideo[vcodec^=avc1]+bestaudio[acodec^=mp4a]/bestvideo[vcodec^=avc1]+bestaudio/bestvideo[height<=480]+bestaudio[acodec^=mp4a]/bestvideo[height<=480]+bestaudio/best[height<=480]/bestvideo+bestaudio/best")
    checkEqual(DownloadQuality.p360.ytDlpFormat,
               "bestvideo[vcodec^=avc1][height<=360]+bestaudio[acodec^=mp4a]/bestvideo[vcodec^=avc1][height<=360]+bestaudio/bestvideo[vcodec!*=av01][vcodec!*=vp09][vcodec!*=vp9][height<=360]+bestaudio[acodec^=mp4a]/best[vcodec!*=av01][vcodec!*=vp09][vcodec!*=vp9][height<=360]/bestvideo[vcodec^=avc1]+bestaudio[acodec^=mp4a]/bestvideo[vcodec^=avc1]+bestaudio/bestvideo[height<=360]+bestaudio[acodec^=mp4a]/bestvideo[height<=360]+bestaudio/best[height<=360]/bestvideo+bestaudio/best")
    checkEqual(DownloadQuality.best.ytDlpFormat, DownloadQuality.p1080.ytDlpFormat, "best is capped at 1080p too")
    checkEqual(DownloadQuality.audio.ytDlpFormat, "bestaudio[ext=m4a]/bestaudio/best",
               "audio-only prefers AAC, then any audio, then a muxed-only video (a remux still gives a valid .mp4)")
    for (q, h) in [(DownloadQuality.p1080, 1080), (.p720, 720), (.p480, 480), (.p360, 360)] {
        checkEqual(q.ytDlpFormat, ladder(h), "\(q) matches the documented ladder")
    }

    suite("ENG1 CG-5: what every video preset guarantees")
    for (q, h) in [(DownloadQuality.best, 1080), (.p1080, 1080), (.p720, 720), (.p480, 480), (.p360, 360)] {
        let branches = q.ytDlpFormat.split(separator: "/").map(String.init)
        checkEqual(branches.count, 11, "\(q): eleven branches")
        // 1. H.264 + AAC under the cap is the first choice, H.264 + anything the second.
        checkEqual(branches[0], "bestvideo[vcodec^=avc1][height<=\(h)]+bestaudio\(a)", "\(q): H.264 + AAC first")
        check(branches[1].hasPrefix("bestvideo[vcodec^=avc1][height<=\(h)]+bestaudio"), "\(q): H.264 + any audio second")
        // 2. Until the cap-only branches, nothing can be AV1 or VP9: every branch is H.264 or guarded.
        for i in 0..<6 {
            check(branches[i].contains("[vcodec^=avc1]") || branches[i].contains(g), "\(q) branch \(i) is H.264 or excludes AV1/VP9: \(branches[i])")
        }
        // 3. Middle branches keep the height cap; H.264 above the cap comes before any AV1/VP9.
        for i in [0, 1, 2, 3, 6, 7, 8] { check(branches[i].contains("[height<=\(h)]"), "\(q) branch \(i) keeps the cap") }
        check(branches[4].hasPrefix("bestvideo[vcodec^=avc1]+bestaudio") && branches[5].hasPrefix("bestvideo[vcodec^=avc1]+bestaudio"),
              "\(q): H.264 above the cap beats AV1/VP9 within it")
        // 4. AAC is asked for before "any audio" wherever there is a choice.
        check(branches[0].hasSuffix(a) && branches[2].hasSuffix(a) && branches[4].hasSuffix(a) && branches[6].hasSuffix(a), "\(q): AAC first")
        // 5. The unconstrained tail: for every codec pair YouTube serves, a download does not fail for format reasons alone.
        checkEqual(Array(branches.suffix(2)), ["bestvideo+bestaudio", "best"], "\(q): unconstrained tail")
        // 6. The old container shortcuts, which could pick AV1-in-mp4, are gone.
        check(!q.ytDlpFormat.contains("[ext=mp4]"), "\(q): no [ext=mp4] shortcut")
    }
    check(DownloadQuality.allCases.map { $0.rawValue } == ["best", "1080p", "720p", "480p", "360p", "audio"], "persisted raw values unchanged")

    suite("ENG1 CG-5: the validator never judges a codec")
    do {
        func probe(_ video: String, _ audio: String) -> MediaProbe {
            MediaProbe(formatName: "mov,mp4,m4a,3gp,3g2,mj2", duration: 120, sizeBytes: 5_000_000,
                       streams: [.init(codecType: "video", codecName: video), .init(codecType: "audio", codecName: audio)])
        }
        for (v, au) in [("h264", "aac"), ("av1", "opus"), ("vp9", "opus"), ("hevc", "ac3"), ("mpeg4", "mp3")] {
            checkEqual(MediaValidator.evaluate(probe: probe(v, au), expectedDuration: nil, mode: .video), .ok(duration: 120),
                       "\(v)/\(au) is a valid download: the selector is the policy")
        }
        let reasons = [MediaValidator.RejectReason.tooSmall(bytes: 1), .wrongContainer(name: "x"), .noVideoStream, .invalidDuration,
                       .tooShort(actual: 1, expected: 2), .unreadable(detail: "")]
        check(reasons.allSatisfy { !$0.message.lowercased().contains("codec") }, "no codec reject reason exists")
    }

    // =============================================================================================
    // CG-12: offline
    // =============================================================================================

    func classify(_ lines: [String], exit: Int32? = 1) -> DownloadFailureKind {
        DownloadFailureClassifier.classify(errorLines: lines, exitCode: exit, wasStalled: false)
    }

    suite("ENG1 CG-12: an offline Mac is an environment hold, worded as such")
    let offline = [
        // Linux wording (what the harness and a Linux user would see).
        "ERROR: [youtube] abcdefghijk: Unable to download webpage: <urlopen error [Errno -3] Temporary failure in name resolution> (caused by URLError(gaierror(-3, 'Temporary failure in name resolution')))",
        "ERROR: Unable to download webpage: <urlopen error [Errno -2] Name or service not known>",
        "ERROR: <urlopen error [Errno -5] No address associated with hostname>",
        // macOS wording.
        "ERROR: [youtube] abcdefghijk: Unable to download webpage: <urlopen error [Errno 8] nodename nor servname provided, or not known>",
        "ERROR: <urlopen error [Errno 51] Network is unreachable>",
        "ERROR: <urlopen error [Errno 65] No route to host>",
        "ERROR: <urlopen error [Errno 50] Network is down>",
        "ERROR: unable to download video data: [Errno 8]",
        // Other tools / platforms.
        "ERROR: getaddrinfo failed",
        "ERROR: Failed to resolve 'www.youtube.com' ([Errno -3])",
        "ERROR: Could not resolve host: www.youtube.com",
        "ERROR: [download] Got error: Temporary failure in name resolution",
    ]
    for line in offline {
        checkEqual(classify([line]), .environment, "environment: \(line)")
        check(DownloadFailureClassifier.isSystemicEnvironment(errorLines: [line]), "systemic (holds the queue): \(line)")
        check(DownloadFailureClassifier.isOffline(errorLines: [line]), "offline: \(line)")
        checkEqual(DownloadFailureClassifier.userMessage(for: .environment, errorLines: [line]),
                   "No internet connection. Will retry later.", "message: \(line)")
    }
    check(classify(["WARNING: retrying", offline[0]]) == .environment, "among other lines")

    suite("ENG1 CG-12: flakier network trouble stays an ordinary per-video failure")
    for line in ["ERROR: [Errno 54] Connection reset by peer", "OSError: [Errno 60] Operation timed out",
                 "ERROR: [Errno 61] Connection refused", "ERROR: unable to download video data: HTTP Error 503: Service Unavailable",
                 "ERROR: [download] Got error: The read operation timed out", "ERROR: [Errno 80] something else",
                 "ERROR: unable to download video data: [Errno 18] x", "ERROR: [Errno 28x] x"] {
        checkEqual(classify([line]), .transient, "transient: \(line)")
        check(!DownloadFailureClassifier.isOffline(errorLines: [line]), "not offline: \(line)")
    }
    // A disk or permission problem named in the same run wins: that is the thing to fix.
    do {
        let mixed = [offline[0], "ERROR: unable to write data: [Errno 28] No space left on device"]
        checkEqual(classify(mixed), .environment)
        check(!DownloadFailureClassifier.isOffline(errorLines: mixed), "disk full is not blamed on the network")
        check(DownloadFailureClassifier.userMessage(for: .environment, errorLines: mixed).contains("library folder"))
        check(DownloadFailureClassifier.isSystemicEnvironment(errorLines: mixed))
    }
    check(DownloadFailureClassifier.userMessage(for: .environment, errorLines: []).contains("library folder"), "no text: the old wording")
    check(!DownloadFailureClassifier.isOffline(errorLines: []))
    // Rate limiting and permanent failures still beat nothing they did not already beat.
    checkEqual(classify(["ERROR: [youtube] abc: Private video"]), .permanent)
    checkEqual(classify(["ERROR: unable to download video data: HTTP Error 429: Too Many Requests"]), .rateLimited)

    suite("ENG1 CG-12: an offline failure is retried later and costs no attempt")
    do {
        let policy = RetryPolicy()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        checkEqual(policy.nextAttempt(kind: .environment, attemptCount: 9, now: now, random: 0.5)?.timeIntervalSince(now) ?? -1, 30 * 60,
                   "environment: retried after 30 minutes, never parked")
        check(policy.isEligible(kind: .environment, attemptCount: 99, nextAttemptAt: now, now: now), "eligible however often it recurred")
        var breaker = DownloadCircuitBreaker()
        breaker.recordFailure(.environment, now: now, random: 1)
        check(breaker.isOpen(now: now), "the breaker holds the queue")
        check(!breaker.isOpen(now: now.addingTimeInterval(16 * 60)), "and offers a probe after 15 minutes")
    }

    // =============================================================================================
    // P1b: the runner's "not launched" report is a pause
    // =============================================================================================

    suite("ENG1 P1b: ShellRunner.notLaunchedExitCode is mirrored as a pause")
    checkEqual(DownloadFailureClassifier.notLaunchedExitCode, ShellRunner.notLaunchedExitCode, "mirror agrees with the runner")
    checkEqual(DownloadFailureClassifier.launchFailedExitCode, ShellRunner.launchFailedExitCode, "launch-failed mirror agrees too")
    checkEqual(classify([], exit: ShellRunner.notLaunchedExitCode), .cancelled, "nothing ran: neither a failure nor a retry")
    checkEqual(classify([], exit: ShellRunner.launchFailedExitCode), .environment, "a binary that cannot start is still the machine's problem")
    checkEqual(classify(["ERROR: something"], exit: ShellRunner.notLaunchedExitCode), .transient, "with output it is judged on its text")
    do {
        var breaker = DownloadCircuitBreaker()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for _ in 0..<10 { breaker.recordFailure(classify([], exit: ShellRunner.notLaunchedExitCode), now: now) }
        check(!breaker.isOpen(now: now) && breaker.consecutiveFailures == 0, "not-launched never counts toward the breaker")
    }
}
