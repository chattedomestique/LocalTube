import Foundation

func runPlaybackIdlePolicyTests() {
    suite("PlaybackIdlePolicy (D11)")
    let p = PlaybackIdlePolicy()
    checkEqual(p.pausedDismissAfter, 20 * 60)
    checkEqual(p.playingDismissAfter, 3 * 3600)

    // Paused: 20 min without input.
    checkEqual(p.decide(isPlaying: false, secondsSinceInput: 0), .keep)
    checkEqual(p.decide(isPlaying: false, secondsSinceInput: 20 * 60 - 1), .keep)
    checkEqual(p.decide(isPlaying: false, secondsSinceInput: 20 * 60), .dismiss)
    checkEqual(p.decide(isPlaying: false, secondsSinceInput: 5 * 3600), .dismiss)

    // Playing: 3 h without input.
    checkEqual(p.decide(isPlaying: true, secondsSinceInput: 20 * 60), .keep, "a 20 min film is not idle")
    checkEqual(p.decide(isPlaying: true, secondsSinceInput: 2 * 3600 + 59 * 60), .keep)
    checkEqual(p.decide(isPlaying: true, secondsSinceInput: 3 * 3600 - 1), .keep)
    checkEqual(p.decide(isPlaying: true, secondsSinceInput: 3 * 3600), .dismiss)
    checkEqual(p.decide(isPlaying: true, secondsSinceInput: 12 * 3600), .dismiss)

    // Defensive inputs (clock jumps) never dismiss.
    checkEqual(p.decide(isPlaying: false, secondsSinceInput: -5), .keep)
    checkEqual(p.decide(isPlaying: true, secondsSinceInput: .nan), .keep)

    // Custom thresholds are honoured.
    let tight = PlaybackIdlePolicy(pausedDismissAfter: 60, playingDismissAfter: 120)
    checkEqual(tight.decide(isPlaying: false, secondsSinceInput: 60), .dismiss)
    checkEqual(tight.decide(isPlaying: true, secondsSinceInput: 119), .keep)
    checkEqual(tight.decide(isPlaying: true, secondsSinceInput: 120), .dismiss)
}
