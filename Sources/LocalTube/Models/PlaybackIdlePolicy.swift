import Foundation

/// Decides when a forgotten player panel must be dismissed so it cannot hold
/// the download gate shut forever (PLAN D11, scheduler-design SD-07).
///
/// Pure: the controller feeds in "is it playing" and "seconds since the last
/// key/mouse input" from a ~30 s timer. There is deliberately no
/// "Still watching?" prompt.
struct PlaybackIdlePolicy: Equatable, Sendable {
    /// A paused panel nobody touched for this long goes away.
    var pausedDismissAfter: TimeInterval = 20 * 60
    /// A playing panel (repeat-one, random, a TV left on) with no input for this long goes away.
    var playingDismissAfter: TimeInterval = 3 * 60 * 60

    enum Decision: Equatable, Sendable { case keep, dismiss }

    func decide(isPlaying: Bool, secondsSinceInput: TimeInterval) -> Decision {
        // A negative or NaN value (clock jump) compares false and keeps playing.
        let limit = isPlaying ? playingDismissAfter : pausedDismissAfter
        return secondsSinceInput >= limit ? .dismiss : .keep
    }
}
