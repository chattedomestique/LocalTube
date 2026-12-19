import Foundation

// MARK: - Player supervision (pure)
//
// Decision logic for the native player panel (PLAN_2026-12 D11, W6a), kept
// Foundation-only so it is unit-tested on Linux. The AppKit/AVFoundation
// side (PlayerOverlayController, PlayerState) only feeds events in and acts
// on the verdicts.
//
// Both types run on a MONOTONIC timeline (`ProcessInfo.systemUptime`, in
// seconds) that the caller supplies. A wall-clock change (manual clock edit,
// NTP step, time-zone travel) can therefore never dismiss a player that is in
// use, nor keep a forgotten one on screen.

/// "How long since anyone touched the player?" + the dismiss decision.
///
/// Input = a key / mouse / scroll / gesture event on the panel, or a
/// user-initiated control action. An auto-advance to the next video is NOT
/// input: it never calls `noteInput`, so a TV left on repeat-one or random
/// still reaches the idle limit and releases the download gate (SD-07).
struct PlayerIdleTracker: Equatable, Sendable {
    var policy: PlaybackIdlePolicy
    private(set) var lastInputAt: TimeInterval

    init(now: TimeInterval, policy: PlaybackIdlePolicy = PlaybackIdlePolicy()) {
        self.policy = policy
        self.lastInputAt = now
    }

    /// Records user input at `now`.
    mutating func noteInput(at now: TimeInterval) {
        lastInputAt = now
    }

    /// Seconds since the last input; never negative.
    func secondsSinceInput(at now: TimeInterval) -> TimeInterval {
        let elapsed = now - lastInputAt
        return elapsed > 0 ? elapsed : 0
    }

    /// Asks the policy. If `now` is earlier than the last input (a timeline
    /// that should be monotonic went backwards) the anchor moves back to
    /// `now`, so the idle clock restarts instead of freezing until the
    /// timeline catches up again.
    mutating func decision(isPlaying: Bool, at now: TimeInterval) -> PlaybackIdlePolicy.Decision {
        if now < lastInputAt { lastInputAt = now }
        return policy.decide(isPlaying: isPlaying,
                             secondsSinceInput: secondsSinceInput(at: now))
    }
}

/// Caps how often a stalled video is nudged with `play()` (PL-02): at most
/// `maxAttempts` nudges inside any sliding `window`. A video that keeps
/// stalling therefore costs a handful of cheap `play()` calls per window
/// instead of an unbounded retry loop, and the caller logs the refusal once.
struct StallRecoveryLimiter: Equatable, Sendable {
    var maxAttempts: Int
    var window: TimeInterval
    private(set) var attempts: [TimeInterval] = []

    init(maxAttempts: Int = 3, window: TimeInterval = 30) {
        self.maxAttempts = maxAttempts
        self.window = window
    }

    /// True when a nudge may be sent at `now`; the attempt is recorded.
    /// False when the cap for the current window is used up (nothing recorded).
    mutating func registerAttempt(at now: TimeInterval) -> Bool {
        // Drop attempts that left the window, and any "from the future"
        // (a timeline that went backwards must not pin old entries).
        attempts.removeAll { $0 > now || now - $0 >= window }
        guard attempts.count < maxAttempts else { return false }
        attempts.append(now)
        return true
    }

    /// Forget everything (a new item starts with a clean slate).
    mutating func reset() {
        attempts.removeAll()
    }
}

/// When the playing position may be saved as the resume point (RP-2).
///
/// Between `play(video:)` and the moment the item is ready AND positioned at
/// its start/resume point, `player.currentTime()` is 0 and means nothing: a
/// save in that window (the child pressed Back before the picture appeared)
/// would overwrite a 25-minute resume position with 0. The position is only
/// trustworthy once the player has been `anchored`.
struct ResumeSavePolicy: Equatable, Sendable {
    private(set) var isAnchored = false

    init() {}

    /// A new item starts: nothing is trustworthy yet.
    mutating func reset() {
        isAnchored = false
    }

    /// The item is ready and (if it resumes) the seek has landed.
    mutating func markAnchored() {
        isAnchored = true
    }

    /// True when `position` may replace the stored resume point. Never before
    /// the anchor; never a non-finite or negative position; never within the
    /// last 2 s of a known duration (the video is finished and its resume
    /// position is reset instead).
    func shouldSave(position: Double, duration: Double) -> Bool {
        guard isAnchored, position.isFinite, position >= 0 else { return false }
        return duration <= 0 || position < duration - 2
    }
}

/// Tells a real playback stall from a pause that came from outside the app
/// (a media key, an audio-route change; RP-3).
///
/// With `automaticallyWaitsToMinimizeStalling == false` a stall leaves the
/// player `.paused`, and so does someone else pausing it. The stall is the
/// only one the app may "fix" by calling `play()` again; resuming a video the
/// parent just paused would fight them. Evidence of a stall is sticky for the
/// episode (the buffer may have refilled by the time the first nudge is due):
///   * the item's buffer was empty or unable to keep up when sampled, or
///   * `AVPlayerItemPlaybackStalled` was posted.
/// No evidence at the first nudge = an outside pause: follow it.
struct StallEvidence: Equatable, Sendable {
    private(set) var isStall = false

    init() {}

    /// A sample of the item's buffer (`isPlaybackBufferEmpty`,
    /// `isPlaybackLikelyToKeepUp`).
    mutating func noteBuffer(bufferEmpty: Bool, likelyToKeepUp: Bool) {
        if bufferEmpty || !likelyToKeepUp { isStall = true }
    }

    /// `AVPlayerItemPlaybackStalled` for the current item.
    mutating func noteStalledNotification() {
        isStall = true
    }

    /// Playing again, a new item, or a deliberate user action.
    mutating func reset() {
        isStall = false
    }
}
