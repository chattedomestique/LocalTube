import Foundation
import AVFoundation
import Observation

@Observable
@MainActor
final class PlayerState {
    let player = AVPlayer()

    var currentVideo: Video?
    var isPlaying: Bool = false
    var controlsVisible: Bool = true
    var isLooping: Bool = false
    var duration: Double = 0
    var currentTime: Double = 0

    private var hideControlsTask: Task<Void, Never>?
    private var timeObserverToken: Any?
    private var itemEndObserver: Any?
    weak var appState: AppState?   // internal so ViewerRootView can wire it post-init

    // MARK: Supervision hooks (set by PlayerOverlayController; PLAN W6a)

    /// Called on the main actor, at most once per `play(video:)`, when the
    /// current item cannot be played (failed status, or never became ready).
    /// The owner decides what to do (stop, dismiss, toast). Nothing here
    /// ever deletes, re-downloads or marks the video: a transient volume
    /// hiccup must not cost a file.
    @ObservationIgnored var onPlaybackFailed: ((_ video: Video, _ detail: String) -> Void)?
    /// Called for every user-initiated control action (play/pause, skip,
    /// volume, loop). Auto-advance and `play(video:)` do NOT call it.
    @ObservationIgnored var onUserInteraction: (() -> Void)?

    // MARK: Item monitoring state

    /// Observes the CURRENT item's `status` (failure detection).
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    /// Observes the player's `timeControlStatus` (stall detection).
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    /// The task that loads the asset and starts playback of the current item.
    @ObservationIgnored private var playTask: Task<Void, Never>?
    /// Pending stall recovery (at most one).
    @ObservationIgnored private var stallRecoveryTask: Task<Void, Never>?
    @ObservationIgnored private var stallLimiter = StallRecoveryLimiter()
    @ObservationIgnored private var stallRefusalLogged = false
    /// True once `player.play()` was issued for the current item. Before that
    /// the player is legitimately paused (loading, seeking to the resume
    /// position) and must not be mistaken for a stall.
    @ObservationIgnored private var playbackStarted = false
    /// Set when this item's failure was reported (dedupes the two detectors).
    @ObservationIgnored private var failureReported = false
    /// Whether the playing position may be saved as the resume point: not
    /// before the item is ready and has been positioned (RP-2).
    @ObservationIgnored private var resumePolicy = ResumeSavePolicy()
    /// Tells a real stall from a pause made outside the app (RP-3).
    @ObservationIgnored private var stallEvidence = StallEvidence()
    @ObservationIgnored private var stalledObserver: Any?

    /// Delays before the 1st, 2nd, 3rd... nudge of one stall episode. They
    /// span the limiter's 30 s window, so a slow drive spin-up gets time to
    /// recover instead of burning all attempts in the first seconds.
    private static let stallNudgeDelaysNanos: [UInt64] = [1_000_000_000, 4_000_000_000, 10_000_000_000]

    /// How long a new item may take to become ready (100 ms steps = 30 s). It
    /// covers a slow decoder AND a drive that is still spinning up; a volume
    /// that never answers ends in `reportFailure`, not in a black panel that
    /// holds the download gate for hours (RP-5).
    private static let readyWaitSteps = 300

    init(appState: AppState? = nil) {
        self.appState = appState
        setupPlayer()
    }

    // MARK: - Playback

    /// Begin playback of `video` from an explicit position.
    /// Pass `startSeconds: 0` to play from the beginning, or the saved
    /// `video.resumePositionSeconds` to resume. The resume/start decision
    /// is made by the caller (VideoPlayerView) based on the saved position.
    func play(video: Video, startSeconds: Double) {
        guard video.isPlayable else { return }

        // A new item supersedes everything the previous one was doing: a late
        // task from the old item must never touch the new one (PL-15).
        playTask?.cancel()
        playTask = nil
        cancelStallRecovery()
        stallLimiter.reset()
        stallRefusalLogged = false
        playbackStarted = false
        failureReported = false
        resumePolicy.reset()
        stallEvidence.reset()
        // A stale duration/position from the previous item must not gate
        // anything (the resume save, the end-of-item check) for this one.
        duration = 0
        currentTime = 0

        currentVideo = video

        let url  = URL(fileURLWithPath: video.localFilePath)
        let asset = AVURLAsset(url: url)
        let item  = AVPlayerItem(asset: asset)
        observeStatus(of: item, videoId: video.id)
        player.replaceCurrentItem(with: item)

        isPlaying = true
        showControls()

        // Wait for the item to reach .readyToPlay before calling play().
        // This is important for codecs like AV1 that need the hardware
        // decoder to initialise before the first frame can be displayed.
        // Without this, AVPlayerView shows a gray placeholder until ready.
        playTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.prepareAndStart(item: item, asset: asset, video: video, startSeconds: startSeconds)
        }
    }

    /// Waits for the item, reads its duration, seeks to the resume position
    /// and starts playback. Every step re-checks that `item` is still the current
    /// item, so a superseded or stopped load ends silently. A failed or
    /// never-ready item is reported (PL-10) instead of leaving a black panel.
    private func prepareAndStart(item: AVPlayerItem, asset: AVURLAsset, video: Video, startSeconds: Double) async {
        // Wait for the item to be ready FIRST (it loads its asset on its own);
        // a failed item ends the wait immediately. This wait is the deadline
        // for the whole start: nothing before it can block without limit, so a
        // hung or sleeping volume ends in `reportFailure` (RP-5).
        var waited = 0
        while item.status == .unknown && waited < Self.readyWaitSteps {
            try? await Task.sleep(nanoseconds: 100_000_000) // 100 ms
            guard !Task.isCancelled, player.currentItem === item else { return }
            waited += 1
        }

        if item.status == .failed {
            reportFailure(video: video, detail: describePlayerError(item.error))
            return
        }
        guard item.status == .readyToPlay else {
            reportFailure(video: video, detail: "the file did not become ready to play within \(Self.readyWaitSteps / 10) s")
            return
        }

        // The asset is loaded by now, so this returns at once. An error here
        // is not fatal by itself: the item's own status/error is authoritative.
        let (dur, _) = (try? await asset.load(.duration, .tracks)) ?? (nil, nil)
        guard !Task.isCancelled, player.currentItem === item else { return }
        if let dur, dur.isValid, !dur.isIndefinite {
            self.duration = CMTimeGetSeconds(dur)
        }

        if startSeconds > 0 {
            let time = CMTime(seconds: startSeconds, preferredTimescale: 600)
            let tol  = CMTime(seconds: 1, preferredTimescale: 600)
            await player.seek(to: time, toleranceBefore: tol, toleranceAfter: tol)
            guard !Task.isCancelled, player.currentItem === item else { return }
        }
        // Ready and positioned: from here on the position is the real one and
        // may be saved as the resume point (RP-2).
        resumePolicy.markAnchored()

        // The user may have paused while the file was loading: honour it.
        guard isPlaying else { return }
        playbackStarted = true
        player.play()
    }

    func togglePlayPause() {
        onUserInteraction?()
        if isPlaying {
            // Intent first: the timeControlStatus observer must never read a
            // deliberate pause as a stall.
            isPlaying = false
            cancelStallRecovery()
            player.pause()
        } else {
            isPlaying = true
            playbackStarted = true
            stallEvidence.reset()
            player.play()
        }
        showControls()
    }

    func skip(seconds: Double) {
        onUserInteraction?()
        let current = CMTimeGetSeconds(player.currentTime())
        let target = max(0, current + seconds)
        let time = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        showControls()
    }

    func setVolume(_ volume: Float) {
        onUserInteraction?()
        player.volume = max(0, min(1, volume))
        showControls()
    }

    /// Stops playback and releases the item (and with it the file handle and
    /// the decoder). `saveResume: false` for paths where the position is
    /// meaningless (a failed item) or already settled (natural end).
    func stop(saveResume: Bool = true) {
        playTask?.cancel()
        playTask = nil
        cancelStallRecovery()

        // `saveResumePosition` refuses a position before the item was ready
        // (RP-2) and one at the end of the video (it was reset to 0 instead).
        if saveResume {
            saveResumePosition()
        }

        isPlaying = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        playbackStarted = false
        resumePolicy.reset()
        stallEvidence.reset()
        currentVideo = nil
        duration = 0
        currentTime = 0
    }

    /// The last video ended on its own and nothing follows: forget the
    /// position (the next play starts from the beginning) and release the item
    /// so a finished video does not hold its file or a decoder open (PL-16).
    /// Deterministic regardless of the order the two end-of-item observers run in.
    func finishAfterNaturalEnd() {
        if let video = currentVideo, !isLooping {
            appState?.updateResumePosition(videoId: video.id, seconds: 0)
        }
        stop(saveResume: false)
    }

    // MARK: - Controls Visibility

    func showControls() {
        controlsVisible = true
        scheduleControlsHide()
    }

    private func scheduleControlsHide() {
        hideControlsTask?.cancel()
        // Keep controls visible while paused — a child who pauses and looks
        // away shouldn't return to a blank video with no obvious way to
        // resume. The hide timer resumes whenever playback resumes.
        guard isPlaying else { return }
        hideControlsTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.isPlaying else { return }
                self.controlsVisible = false
            }
        }
    }

    func toggleLoop() {
        onUserInteraction?()
        isLooping.toggle()
        // .none keeps the player at the last frame; our itemEndObserver handles seek-back
        player.actionAtItemEnd = .none
    }

    // MARK: - Resume Position

    private func saveResumePosition() {
        guard let video = currentVideo else { return }
        let pos = CMTimeGetSeconds(player.currentTime())
        guard resumePolicy.shouldSave(position: pos, duration: duration) else { return }
        appState?.updateResumePosition(videoId: video.id, seconds: pos)
    }

    // MARK: - Failure detection (PL-10)

    private func observeStatus(of item: AVPlayerItem, videoId: UUID) {
        itemStatusObservation?.invalidate()
        // KVO callbacks arrive on an arbitrary thread: touch no isolated
        // state here, only hop to the main actor with plain values.
        itemStatusObservation = item.observe(\.status, options: [.new]) { @Sendable [weak self] observed, _ in
            guard observed.status == .failed else { return }
            let detail = describePlayerError(observed.error)
            let itemId = ObjectIdentifier(observed)
            Task { @MainActor [weak self] in
                self?.itemDidFail(videoId: videoId, itemId: itemId, detail: detail)
            }
        }
    }

    private func itemDidFail(videoId: UUID, itemId: ObjectIdentifier, detail: String) {
        guard let video = currentVideo, video.id == videoId,
              let item = player.currentItem, ObjectIdentifier(item) == itemId else { return }
        reportFailure(video: video, detail: detail)
    }

    private func reportFailure(video: Video, detail: String) {
        guard !failureReported else { return }
        failureReported = true
        cancelStallRecovery()
        isPlaying = false
        AppLogger.error("Player: cannot play \"\(video.title)\": \(detail)")
        onPlaybackFailed?(video, detail)
    }

    // MARK: - Stall recovery (PL-02)
    //
    // `automaticallyWaitsToMinimizeStalling` is false (instant start for local
    // files). With it off, an emptied buffer leaves the player `.paused` with
    // rate 0 and nothing resumes it. So: when the player is paused although
    // the user did not pause, and the item is not at its end, nudge `play()`
    // again after a delay, capped by `StallRecoveryLimiter` (3 per 30 s), and
    // log when giving up.

    private func timeControlStatusDidChange() {
        // Playing again: whatever stalled is over.
        if player.timeControlStatus == .playing { stallEvidence.reset() }
        guard stallRecoveryTask == nil, isStalled() else { return }
        // Sample the buffer at the moment the pause is seen: after a real
        // underrun it is empty (or cannot keep up), and by the time the first
        // nudge is due it may have refilled.
        sampleBufferForStallEvidence()
        stallRecoveryTask = Task { @MainActor [weak self] in
            var attempt = 0
            while true {
                let delays = PlayerState.stallNudgeDelaysNanos
                try? await Task.sleep(nanoseconds: delays[min(attempt, delays.count - 1)])
                guard let self, !Task.isCancelled else { return }
                // Recovered, paused by the user, ended, or failed meanwhile.
                guard self.isStalled() else {
                    self.stallRecoveryTask = nil
                    return
                }
                if attempt == 0 {
                    self.sampleBufferForStallEvidence()
                    if !self.stallEvidence.isStall {
                        // Paused with a healthy buffer and no stall signal:
                        // someone else paused the player (a media key, an
                        // audio-route change). Follow it, do not resume it (RP-3).
                        self.stallRecoveryTask = nil
                        self.followExternalPause()
                        return
                    }
                }
                guard self.stallLimiter.registerAttempt(at: ProcessInfo.processInfo.systemUptime) else {
                    if !self.stallRefusalLogged {
                        self.stallRefusalLogged = true
                        AppLogger.error("Player: playback keeps stalling; giving up on automatic recovery for now")
                    }
                    self.stallRecoveryTask = nil
                    // No more nudges: show the truth (paused) so the icon and
                    // the idle policy match what the viewer sees, and one key
                    // press resumes (RP-3, RP-5).
                    self.isPlaying = false
                    self.showControls()
                    return
                }
                self.stallRefusalLogged = false
                AppLogger.info("Player: playback stalled; resuming (attempt \(attempt + 1))")
                self.player.play()
                attempt += 1
            }
        }
    }

    private func sampleBufferForStallEvidence() {
        guard let item = player.currentItem else { return }
        stallEvidence.noteBuffer(bufferEmpty: item.isPlaybackBufferEmpty,
                                 likelyToKeepUp: item.isPlaybackLikelyToKeepUp)
    }

    /// The player was paused from outside the app while the user wanted
    /// playback: the intent follows reality (icon, idle policy), and the
    /// pause counts as someone being there.
    private func followExternalPause() {
        AppLogger.info("Player: paused from outside the app; following it instead of resuming")
        isPlaying = false
        onUserInteraction?()
        showControls()
    }

    /// `AVPlayerItemPlaybackStalled` for the current item: unmistakable stall evidence.
    private func itemDidStall(itemId: ObjectIdentifier) {
        guard let item = player.currentItem, ObjectIdentifier(item) == itemId else { return }
        stallEvidence.noteStalledNotification()
    }

    /// Paused although the user wants playback, mid-item, and healthy.
    private func isStalled() -> Bool {
        guard isPlaying, playbackStarted, !failureReported,
              let item = player.currentItem, item.status == .readyToPlay,
              player.timeControlStatus == .paused else { return false }
        // At (or within a second of) the end the item simply finished.
        let position = CMTimeGetSeconds(player.currentTime())
        if duration > 0, position.isFinite, position >= duration - 1 { return false }
        return true
    }

    private func cancelStallRecovery() {
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
    }

    // MARK: - Setup

    private func setupPlayer() {
        // Local files don't need adaptive buffering — disabling this removes
        // the artificial startup stall AVPlayer adds for network streams.
        // The price is no automatic recovery from an emptied buffer, which
        // `timeControlStatusDidChange` provides.
        player.automaticallyWaitsToMinimizeStalling = false

        // Stall detection (see above). Hop to the main actor with no payload.
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { @Sendable [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.timeControlStatusDidChange()
            }
        }

        // The item's own "I ran out of data" signal, kept as stall evidence.
        stalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let stalledItem = note.object as? AVPlayerItem else { return }
            let itemId = ObjectIdentifier(stalledItem)
            Task { @MainActor [weak self] in
                self?.itemDidStall(itemId: itemId)
            }
        }

        // Periodic observer: update currentTime + persist resume position every 5 s
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self else { return }
            let seconds = CMTimeGetSeconds(time)
            Task { @MainActor in
                self.currentTime = seconds
                // Save resume position every 5 seconds
                if seconds > 0 && seconds.truncatingRemainder(dividingBy: 5) < 0.55 {
                    self.saveResumePosition()
                }
            }
        }

        // Loop: proper item-end notification instead of polling the time observer
        itemEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isLooping {
                    self.player.seek(to: .zero)
                    self.player.play()
                } else {
                    self.isPlaying = false
                    self.cancelStallRecovery()
                    // Reset resume position so the video starts from the beginning next time
                    if let video = self.currentVideo {
                        self.appState?.updateResumePosition(videoId: video.id, seconds: 0)
                    }
                }
            }
        }
    }

    nonisolated func cleanup() {
        let (timeToken, endObserver, stalledToken) = MainActor.assumeIsolated {
            (timeObserverToken, itemEndObserver, stalledObserver)
        }
        if let timeToken {
            player.removeTimeObserver(timeToken)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let stalledToken {
            NotificationCenter.default.removeObserver(stalledToken)
        }
        MainActor.assumeIsolated {
            tearDownMonitoring()
        }
    }

    /// Cancels the tasks and invalidates the KVO observations (cleanup path).
    private func tearDownMonitoring() {
        playTask?.cancel()
        playTask = nil
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
    }
}

/// "Domain code: description" for a player error, safe from any thread
/// (a free function, so it is not tied to the main actor).
private func describePlayerError(_ error: Error?) -> String {
    guard let error else { return "unknown error" }
    let ns = error as NSError
    return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
}
