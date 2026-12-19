import Foundation

// PlayerIdleTracker + StallRecoveryLimiter (PLAN D11, W6a). Pure value types;
// the timeline is a plain TimeInterval, so nothing here sleeps.

func runPlayerSupervisionTests() {
    suite("PlayerIdleTracker (D11)")
    do {
        let start: TimeInterval = 1_000
        let min20: TimeInterval = 20 * 60
        let hour3: TimeInterval = 3 * 3600
        var t = PlayerIdleTracker(now: start)
        checkEqual(t.lastInputAt, start)
        checkEqual(t.secondsSinceInput(at: start), 0)
        checkEqual(t.secondsSinceInput(at: start + 90), 90)

        // Fresh panel: nothing to dismiss.
        checkEqual(t.decision(isPlaying: false, at: start), .keep)
        checkEqual(t.decision(isPlaying: true, at: start), .keep)

        // Paused: 20 min without input dismisses, 1 s before does not.
        checkEqual(t.decision(isPlaying: false, at: start + min20 - 1), .keep)
        checkEqual(t.decision(isPlaying: false, at: start + min20), .dismiss)

        // Playing: the same 20 min is fine, 3 h is not.
        checkEqual(t.decision(isPlaying: true, at: start + min20), .keep)
        checkEqual(t.decision(isPlaying: true, at: start + hour3 - 1), .keep)
        checkEqual(t.decision(isPlaying: true, at: start + hour3), .dismiss)

        // Input restarts the clock (and is what a key/mouse event does).
        let lastInput: TimeInterval = start + 19 * 60
        t.noteInput(at: lastInput)
        checkEqual(t.decision(isPlaying: false, at: start + min20), .keep)
        checkEqual(t.decision(isPlaying: false, at: lastInput + min20 - 1), .keep)
        checkEqual(t.decision(isPlaying: false, at: lastInput + min20), .dismiss)
    }

    suite("PlayerIdleTracker: auto-advance is not input")
    do {
        // A TV on repeat-one: the controller never calls noteInput for the
        // auto-advance, so the tracker reaches the 3 h limit regardless of
        // how many videos played.
        var t = PlayerIdleTracker(now: 0)
        var advances = 0
        var now: TimeInterval = 0
        var verdict = PlaybackIdlePolicy.Decision.keep
        let limit: TimeInterval = 3 * 3600
        while now <= limit + 60 {
            now += 30                      // the 30 s controller tick
            if Int(now) % 300 == 0 { advances += 1 }   // a 5 min video ended, next one started
            verdict = t.decision(isPlaying: true, at: now)
            if verdict == .dismiss { break }
        }
        checkEqual(verdict, .dismiss, "repeat-one TV must eventually release the gate")
        check(now >= limit && now < limit + 60, "dismissed at the first tick past 3 h, got \(now)")
        check(advances > 20, "many auto-advances happened without resetting the clock")
    }

    suite("PlayerIdleTracker: timeline anomalies")
    do {
        var t = PlayerIdleTracker(now: 5_000)
        let earlier: TimeInterval = 4_000
        let twentyMinutes: TimeInterval = 20 * 60
        // Timeline goes backwards: never negative, never dismisses, and the
        // anchor follows so the idle clock restarts from the new `now`.
        checkEqual(t.secondsSinceInput(at: earlier), 0)
        checkEqual(t.decision(isPlaying: false, at: earlier), .keep)
        checkEqual(t.lastInputAt, earlier)
        checkEqual(t.decision(isPlaying: false, at: earlier + twentyMinutes), .dismiss,
                   "after re-anchoring, 20 min of silence dismisses a paused panel")

        // Custom policy is honoured.
        let tight = PlayerIdleTracker(now: 0, policy: PlaybackIdlePolicy(pausedDismissAfter: 60, playingDismissAfter: 120))
        var t2 = tight
        checkEqual(t2.decision(isPlaying: false, at: 59), .keep)
        checkEqual(t2.decision(isPlaying: false, at: 60), .dismiss)
        checkEqual(t2.decision(isPlaying: true, at: 119), .keep)
        checkEqual(t2.decision(isPlaying: true, at: 120), .dismiss)
    }

    suite("StallRecoveryLimiter (PL-02)")
    do {
        var l = StallRecoveryLimiter()           // 3 attempts / 30 s
        checkEqual(l.maxAttempts, 3)
        checkEqual(l.window, 30)

        // Three nudges inside 30 s are allowed, the fourth is refused.
        check(l.registerAttempt(at: 100), "1st")
        check(l.registerAttempt(at: 105), "2nd")
        check(l.registerAttempt(at: 110), "3rd")
        check(!l.registerAttempt(at: 111), "4th inside the window is refused")
        check(!l.registerAttempt(at: 129.9), "still refused until the oldest leaves the window")
        checkEqual(l.attempts.count, 3, "a refusal records nothing")

        // The window slides: at t=130 the t=100 attempt is out (>= 30 s old).
        check(l.registerAttempt(at: 130), "oldest attempt aged out")
        check(!l.registerAttempt(at: 131), "…and the cap applies again")

        // reset() (new video) starts from a clean slate.
        l.reset()
        checkEqual(l.attempts.count, 0)
        check(l.registerAttempt(at: 131), "after reset")
        check(l.registerAttempt(at: 132))
        check(l.registerAttempt(at: 133))
        check(!l.registerAttempt(at: 134))
    }

    suite("StallRecoveryLimiter: edge cases")
    do {
        // Spread-out stalls are never limited.
        var l = StallRecoveryLimiter()
        for i in 0..<20 {
            check(l.registerAttempt(at: TimeInterval(i) * 31), "stall #\(i) is 31 s after the previous")
        }

        // Zero / negative cap never nudges.
        var none = StallRecoveryLimiter(maxAttempts: 0)
        check(!none.registerAttempt(at: 1))
        var neg = StallRecoveryLimiter(maxAttempts: -2)
        check(!neg.registerAttempt(at: 1))

        // A timeline that went backwards must not pin entries from "the future".
        var b = StallRecoveryLimiter()
        check(b.registerAttempt(at: 1_000))
        check(b.registerAttempt(at: 1_001))
        check(b.registerAttempt(at: 1_002))
        check(b.registerAttempt(at: 10), "timeline moved back: the 'future' entries are discarded")
        checkEqual(b.attempts, [10])

        // Custom window / cap.
        var c = StallRecoveryLimiter(maxAttempts: 1, window: 5)
        check(c.registerAttempt(at: 0))
        check(!c.registerAttempt(at: 4.9))
        check(c.registerAttempt(at: 5))
    }
}
