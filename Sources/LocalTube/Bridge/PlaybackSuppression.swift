import Foundation

// MARK: - Playback suppression (PLAN D13, PL-05, SD-08)
//
// While the native player is up the WebView is hidden, so every bridge event
// the emitter would send is wasted main-thread work (JSON + base64 + JS eval
// + a React re-render nobody sees) competing with the video for the same
// thread. This pure state machine decides, for each outgoing event, whether
// it goes out now or is held; the emitter owns the I/O (timers, WebKit).
//
// Rules:
//  * Playback is "on" between `nowPlayingChanged(videoId != nil)` and
//    `nowPlayingChanged(nil)`.
//  * While on, every event except the pass-through ones (`nowPlayingChanged`,
//    `autoPlaybackModeChanged` and the few one-shot replies that have no
//    snapshot representation, see `passThroughEvents`) is held: dropped, and
//    "a fresh state update is owed". (The emitter additionally keeps the few
//    `toast` messages so they are not lost.)
//  * When playback ends, exactly ONE fresh `stateUpdate` is flushed if
//    anything was held. If nothing was held, only the watched videos are
//    refreshed with a tiny `videosUpserted` (their resume position changed
//    silently during playback). Watching more videos than can be tracked
//    falls back to the full snapshot.
//  * If playback ended WITHOUT the closing `nowPlayingChanged(nil)` having
//    been sent (the independent signal noticed first), the end-of-playback
//    work says so, and the emitter sends that nil exactly once.
//  * It must never get stuck "on": `reconcile(playerVisible:)` takes an
//    independent signal (the download gate's `isPlayerVisible`); when that
//    says the player is gone, playback is over even if the closing
//    `nowPlayingChanged(nil)` never arrived. No signal (`nil`) = trust the
//    events alone.
//
// Pure value type: unit-tested on Linux (Scripts/linux-tests/PlaybackSuppressionTests.swift).

struct PlaybackSuppression: Equatable, Sendable {

    /// The only events that are sent while a video plays. The last four are
    /// one-shot replies whose effect lives only in the page's transient state
    /// (a modal waiting for `libraryRelocated`, ...): a snapshot cannot
    /// restore them, so holding them would strand that UI (RE-4). They are
    /// rare and tiny.
    static let passThroughEvents: Set<String> = [
        "nowPlayingChanged", "autoPlaybackModeChanged",
        "libraryRelocated", "libraryFolderPicked", "pinValidated", "folderSelected",
    ]
    /// How many distinct watched videos are remembered for the end-of-playback
    /// refresh. Beyond this the end-of-playback work is one full snapshot
    /// instead (RE-5): forgetting a watched video would leave its resume bar stale.
    static let maxTrackedVideos = 50

    enum Admission: Equatable, Sendable {
        /// Send it now.
        case send
        /// Do not send it; an update is owed instead.
        case hold
    }

    /// What the emitter must do once playback has ended.
    struct EndOfPlayback: Equatable, Sendable {
        /// Something was held: send ONE fresh full snapshot.
        var fullSnapshot: Bool
        /// Nothing was held: refresh just these videos (resume position).
        /// Empty when `fullSnapshot` is true (the snapshot covers them).
        var refreshVideoIds: [UUID]
        /// Playback ended without `nowPlayingChanged(nil)` having gone out:
        /// send it now, before the flush, so the page leaves playback mode.
        var sendNowPlayingEnd = false
    }

    private(set) var isPlaying = false
    private(set) var updateOwed = false
    private(set) var playedVideoIds: [UUID] = []
    /// More distinct videos were watched than `maxTrackedVideos`.
    private var trackingOverflowed = false
    /// The page was told a video is playing and has not been told it ended.
    private(set) var pageShowsNowPlaying = false

    init() {}

    // MARK: Playback signal (from the emitter's own `nowPlayingChanged`)

    /// `nowPlayingChanged(videoId != nil)`. Switching videos inside the open
    /// panel calls this again; it stays on.
    mutating func playbackStarted(videoId: UUID?) {
        isPlaying = true
        guard let videoId else { return }
        pageShowsNowPlaying = true
        if let existing = playedVideoIds.firstIndex(of: videoId) { playedVideoIds.remove(at: existing) }
        playedVideoIds.append(videoId)
        if playedVideoIds.count > Self.maxTrackedVideos {
            playedVideoIds.removeFirst(playedVideoIds.count - Self.maxTrackedVideos)
            trackingOverflowed = true
        }
    }

    /// `nowPlayingChanged(nil)` (the emitter sends it right after this call).
    mutating func playbackEnded() {
        isPlaying = false
        pageShowsNowPlaying = false
    }

    /// Cross-checks the events against an independent "is the player panel
    /// still on screen" signal. Returns true when this call ended playback
    /// (the caller should then schedule the end-of-playback flush).
    /// `nil` = no signal available: nothing changes.
    @discardableResult
    mutating func reconcile(playerVisible: Bool?) -> Bool {
        guard isPlaying, let visible = playerVisible, !visible else { return false }
        isPlaying = false
        return true
    }

    // MARK: Admission

    /// Decides one outgoing event. Holding an event records that a fresh
    /// snapshot is owed.
    mutating func admit(event: String) -> Admission {
        guard isPlaying, !Self.passThroughEvents.contains(event) else { return .send }
        updateOwed = true
        return .hold
    }

    /// True while there is something owed during playback: the emitter runs a
    /// watchdog so an owed update is flushed even if no further event arrives
    /// after the player disappeared without a closing `nowPlayingChanged(nil)`.
    var needsWatchdog: Bool { isPlaying && updateOwed }

    // MARK: End of playback

    /// Returns the end-of-playback work exactly once, and only after playback
    /// is over. nil = nothing to do (or still playing).
    mutating func takeEndOfPlayback() -> EndOfPlayback? {
        guard !isPlaying else { return nil }
        guard updateOwed || trackingOverflowed || pageShowsNowPlaying || !playedVideoIds.isEmpty else { return nil }
        let full = updateOwed || trackingOverflowed
        let end = EndOfPlayback(
            fullSnapshot: full,
            refreshVideoIds: full ? [] : playedVideoIds,
            sendNowPlayingEnd: pageShowsNowPlaying)
        updateOwed = false
        trackingOverflowed = false
        pageShowsNowPlaying = false
        playedVideoIds = []
        return end
    }
}
