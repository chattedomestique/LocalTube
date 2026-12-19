import AppKit
import AVKit
import AVFoundation
import SwiftUI
import Foundation

// MARK: - Player Overlay Controller
//
// Manages a floating NSPanel with two layers:
//
//   1. AVPlayerView      (bottom) — native AVKit video rendering
//   2. NSHostingView     (top)    — SwiftUI PlayerControlsOverlay
//
// SwiftUI's @Observable machinery drives reactivity automatically:
// PlayerState is observed directly by the SwiftUI view tree, so every
// time/play-pause/duration change re-renders the controls without any
// manual state-push plumbing.
//
// Keyboard events are handled by the PlayerPanel NSPanel subclass so
// they work reliably regardless of WKWebView or SwiftUI focus state.
//
// Supervision (PLAN_2026-12 D11, work package W6a):
//   • WATCHING — `show()` tells the download gate the player appeared
//     (first statement after the isPlayable guard); `dismiss()`, the single
//     funnel every close path ends in, tells it the player is gone. The
//     gate adds its own 120 s grace. Nothing here is ever driven from JS.
//   • IDLE — a 30 s timer asks `PlaybackIdlePolicy` (via the pure
//     `PlayerIdleTracker`) whether a forgotten panel must go away, so it
//     cannot hold the gate shut all night. Input = key/mouse/scroll/gesture
//     events on the panel (`PlayerPanel.sendEvent`) and user-initiated
//     control actions. An auto-advance is NOT input. No prompt UI.
//   • POWER — while the panel is up the display is kept awake
//     (`ProcessInfo.beginActivity`), ended in `dismiss()`. Independent of
//     `PowerActivity`, which is the downloads keep-awake.
//   • FAILURE — a file AVPlayer cannot play closes the panel with a toast.
//     Nothing is deleted, re-downloaded or marked as an error: the file is
//     still on disk and a transient volume hiccup must not cost a video.

@MainActor
final class PlayerOverlayController {

    private(set) var playerPanel: PlayerPanel?
    private var playerState: PlayerState?
    weak var parentWindow: NSWindow?
    weak var emitter: BridgeEventEmitter?

    /// Called when the player is dismissed (back button or video end).
    var onDismiss: (() -> Void)?

    // Single end-of-playback observer token. Re-used across show() calls so
    // we don't accumulate one observer per video played in a session.
    private var endObserverToken: NSObjectProtocol?

    // Playback context for auto-advance. Set by show(); read on
    // end-of-video to decide whether to advance (queue) or apply the
    // profile's playback mode (channel).
    private var playSource: PlaybackSource?
    private var currentVideoId: UUID?
    private weak var appState: AppState?

    // MARK: Supervision state (D11, W6a)

    /// True from `show()` until `dismiss()`: "the panel is up". The idle timer
    /// and the failure handler only act while it is set.
    private var isPresented = false
    /// Last user input, on the monotonic clock (`systemUptime`), plus the
    /// pure idle decision. Re-anchored at every `show()`.
    private var idleTracker = PlayerIdleTracker(now: ProcessInfo.processInfo.systemUptime)
    /// 30 s repeating timer (main run loop, .common). Exists only while presented.
    private var idleTimer: Timer?
    /// Display-sleep assertion held while the panel is up (never more than one).
    private var playbackActivity: NSObjectProtocol?

    private static let idleCheckInterval: TimeInterval = 30
    private static let unplayableToast = "That video can't be played right now."

    // MARK: - Show / Hide

    func show(video: Video, appState: AppState, source: PlaybackSource) {
        guard video.isPlayable else { return }

        // WATCHING (D11, AC-1): FIRST statement after the guard, before the
        // panel is built, so downloads are signalled to stop in this same
        // main-thread turn. A boolean on the gate's side, so a second show()
        // (switching video while the panel is up) is harmless; dismiss() is
        // the only release.
        appState.downloadGate.playerDidAppear()
        isPresented = true

        let panel: PlayerPanel
        let state: PlayerState

        if let existing = playerPanel, let existingState = playerState {
            panel = existing
            state = existingState
        } else {
            let built = buildPanel()
            playerPanel = built.panel
            playerState = built.state
            panel       = built.panel
            state       = built.state
        }

        state.appState = appState
        self.appState = appState
        self.playSource = source
        self.currentVideoId = video.id

        // Size panel to content area only — leaves title bar exposed for dragging
        if let parent = parentWindow, let contentView = parent.contentView {
            let contentScreenFrame = parent.convertToScreen(contentView.frame)
            panel.setFrame(contentScreenFrame, display: false)
            let alreadyChild = parent.childWindows?.contains { $0 === panel } ?? false
            if !alreadyChild {
                parent.addChildWindow(panel, ordered: .above)
            }
        }

        panel.makeKeyAndOrderFront(nil)

        // Showing a video is the user's own action: it restarts the idle clock.
        // Both helpers are idempotent (no second timer / assertion per show()).
        noteUserInput()
        startIdleTimer()
        beginPlaybackActivity()

        let startSeconds = video.resumePositionSeconds > 10 ? video.resumePositionSeconds : 0
        state.play(video: video, startSeconds: startSeconds)

        observePlayerStop(state: state)
        emitter?.emitNowPlayingChanged(videoId: video.id)
    }

    /// Plays the next video in the existing panel without rebuilding it.
    /// An auto-advance is NOT user input: it must not restart the idle clock,
    /// or a TV left on repeat-one would never release the download gate.
    private func playNext(_ video: Video, state: PlayerState) {
        currentVideoId = video.id
        state.play(video: video, startSeconds: 0)
        emitter?.emitNowPlayingChanged(videoId: video.id)
    }

    /// Advances the active profile's channel-playback mode to the next
    /// option (exit → sequential → repeatOne → random → …) and keeps the
    /// React side in sync. Invoked from the player overlay's autoplay
    /// button. No-op when no profile is active (nowhere to persist).
    private func cycleAutoplayMode() {
        noteUserInput()
        guard let appState, let pid = appState.activeProfileId else { return }
        let next = appState.activeProfileAutoPlaybackMode.next
        appState.setAutoPlaybackMode(profileId: pid, mode: next)
        emitter?.emitAutoPlaybackModeChanged(profileId: pid, mode: next.rawValue)
    }

    /// Closes the player and saves the resume position. Reached from Esc, the
    /// back button, the bridge's `stopPlayer` and the idle policy; ends in
    /// `dismiss()`, the single funnel.
    func hide() {
        playerState?.stop()
        dismiss()
    }

    // MARK: - Private

    private func buildPanel() -> (panel: PlayerPanel, state: PlayerState) {
        // ── NSPanel ──────────────────────────────────────────────────────────
        let panel = PlayerPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
            styleMask:   [.borderless, .nonactivatingPanel],
            backing:     .buffered,
            defer:       false
        )
        panel.isOpaque                    = true
        panel.backgroundColor             = .black
        panel.level                       = .floating
        panel.collectionBehavior          = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate           = false

        // ── PlayerState ──────────────────────────────────────────────────────
        let state = PlayerState()
        panel.playerState = state

        // Wire the panel's close action
        panel.onClose = { [weak self] in self?.hide() }
        // Every key / mouse / scroll / gesture event on the panel is user
        // input for the idle policy (PlayerPanel.sendEvent).
        panel.onInput = { [weak self] in self?.noteUserInput() }

        // User-initiated control actions (play/pause, skip, volume, loop)
        // count as input too; a file AVPlayer cannot play closes the panel.
        state.onUserInteraction = { [weak self] in self?.noteUserInput() }
        state.onPlaybackFailed = { [weak self] video, detail in
            self?.handlePlaybackFailure(video: video, detail: detail)
        }

        // ── AVPlayerView (bottom layer) ──────────────────────────────────────
        let avView = AVPlayerView()
        avView.player        = state.player
        avView.controlsStyle = .none
        avView.videoGravity  = .resizeAspect
        avView.translatesAutoresizingMaskIntoConstraints = false

        // ── SwiftUI controls overlay (top layer) ─────────────────────────────
        // PlayerControlsOverlay is already written — it reads PlayerState via
        // @Environment and uses SwiftUI .onHover for reliable hover detection.
        let overlayView = NSHostingView(
            rootView: PlayerControlsOverlay(
                onBack: { [weak self] in self?.hide() },
                onCycleAutoplay: { [weak self] in self?.cycleAutoplayMode() }
            )
            .environment(state)
        )
        overlayView.translatesAutoresizingMaskIntoConstraints = false

        // ── Container ────────────────────────────────────────────────────────
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor

        container.addSubview(avView)
        container.addSubview(overlayView)   // SwiftUI on top

        NSLayoutConstraint.activate([
            avView.topAnchor.constraint(equalTo: container.topAnchor),
            avView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            avView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            avView.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            overlayView.topAnchor.constraint(equalTo: container.topAnchor),
            overlayView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            overlayView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])

        panel.contentView = container
        return (panel, state)
    }

    private func observePlayerStop(state: PlayerState) {
        // Tear down any prior registration so repeated show() calls don't
        // accumulate observers that all fire on the next end-of-playback.
        if let token = endObserverToken {
            NotificationCenter.default.removeObserver(token)
            endObserverToken = nil
        }
        endObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self, weak state] _ in
            Task { @MainActor [weak self, weak state] in
                guard let self, let state, !state.isLooping else { return }
                self.advanceOrDismiss()
            }
        }
    }

    // MARK: - Auto-advance

    /// Called at natural end-of-playback. Picks the next video to play
    /// based on the playback source + the profile's playback mode; if
    /// there's nothing to advance to, tears the panel down.
    private func advanceOrDismiss() {
        guard let state = playerState,
              let appState,
              let source = playSource,
              let currentId = currentVideoId,
              let next = nextVideo(after: currentId, source: source, appState: appState)
        else {
            // Natural end with nothing to follow: reset the resume position and
            // release the finished item (PL-16) before the panel goes away.
            playerState?.finishAfterNaturalEnd()
            dismiss()
            return
        }
        playNext(next, state: state)
    }

    /// Resolves what should play after `videoId`. Returns nil to signal
    /// "stop" — end of a queue, channel mode `.exit`, or nothing playable
    /// remains.
    ///
    ///   • Queue source: always advances to the next *playable* queued item,
    ///     ignoring the profile's channel-playback mode.
    ///   • Channel source: applies the active profile's `PlaybackMode`.
    private func nextVideo(after videoId: UUID, source: PlaybackSource, appState: AppState) -> Video? {
        switch source {
        case .queue(let playlistId):
            let ids = appState.playlistVideos[playlistId] ?? []
            guard let idx = ids.firstIndex(of: videoId), idx + 1 < ids.count else { return nil }
            for nextId in ids[(idx + 1)...] {
                if let v = appState.videoById(nextId), v.isPlayable { return v }
            }
            return nil

        case .channel(let channelId):
            let playable = appState.videosForChannel(channelId)
                .filter { $0.isPlayable }
                .sorted { $0.sortOrder < $1.sortOrder }
            switch appState.activeProfileAutoPlaybackMode {
            case .exit:
                return nil
            case .repeatOne:
                return appState.videoById(videoId)
            case .sequential:
                guard let idx = playable.firstIndex(where: { $0.id == videoId }),
                      idx + 1 < playable.count else { return nil }
                return playable[idx + 1]
            case .random:
                let pool = playable.filter { $0.id != videoId }
                // If the channel has a single playable video, replay it
                // rather than dead-ending.
                return pool.randomElement() ?? (playable.count == 1 ? playable.first : nil)
            }
        }
    }

    /// THE single funnel: every way the panel can close (Esc, back button,
    /// bridge `stopPlayer`, natural end, idle policy, playback failure) ends
    /// here. It is safe to call more than once and when nothing is showing:
    /// each step below is idempotent.
    private func dismiss() {
        // 1. Tell the download gate first (D11): it starts its 120 s release
        //    grace. Idempotent on the gate's side (a second call does not
        //    extend the grace), so a double dismiss cannot confuse it.
        isPresented = false
        appState?.downloadGate.playerDidDisappear()

        // 2. Stop supervising and release power.
        stopIdleTimer()
        endPlaybackActivity()

        // 3. Release the item: a finished or abandoned video must not keep its
        //    file or a decoder open. The resume position was already settled
        //    by whoever got us here, so nothing is saved by this call.
        playerState?.stop(saveResume: false)

        if let token = endObserverToken {
            NotificationCenter.default.removeObserver(token)
            endObserverToken = nil
        }
        playSource = nil
        currentVideoId = nil
        emitter?.emitNowPlayingChanged(videoId: nil)
        if let panel = playerPanel, let parent = parentWindow {
            parent.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        onDismiss?()
    }

    // MARK: - Idle policy (D11)

    /// User input (panel event or control action). NOT called for an auto-advance.
    private func noteUserInput() {
        idleTracker.noteInput(at: ProcessInfo.processInfo.systemUptime)
    }

    private func startIdleTimer() {
        guard idleTimer == nil else { return }
        // `Timer(timeInterval:repeats:block:)` added to the main run loop in
        // .common mode so it also fires while the user drags or scrolls.
        let timer = Timer(timeInterval: Self.idleCheckInterval, repeats: true) { [weak self] timer in
            // Main run loop => main thread. A dead controller retires its timer.
            MainActor.assumeIsolated {
                guard let self else {
                    timer.invalidate()
                    return
                }
                self.idleTick()
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    private func stopIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = nil
    }

    /// Dismisses a forgotten panel (paused + 20 min / playing + 3 h without
    /// input) through the single funnel, so the gate is released and the
    /// resume position saved. No prompt (D11).
    private func idleTick() {
        guard isPresented, let state = playerState else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let playing = state.isPlaying
        guard idleTracker.decision(isPlaying: playing, at: now) == .dismiss else { return }
        let minutes = Int(idleTracker.secondsSinceInput(at: now) / 60)
        AppLogger.info("Player: closing after \(minutes) min without input (\(playing ? "playing" : "paused")) so downloads are not held off indefinitely")
        hide()
    }

    // MARK: - Power (PL-12)

    /// Keeps the display (and the system) awake while the panel is up. One
    /// assertion at most: a second `show()` while it is held does nothing.
    private func beginPlaybackActivity() {
        guard playbackActivity == nil else { return }
        playbackActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated],
            reason: "LocalTube playback"
        )
    }

    private func endPlaybackActivity() {
        guard let activity = playbackActivity else { return }
        playbackActivity = nil
        ProcessInfo.processInfo.endActivity(activity)
    }

    // MARK: - Unplayable item (PL-10)

    /// AVPlayer could not play the current file. Close the panel and say so;
    /// NEVER touch the video: the file is still on disk, and a transient
    /// volume hiccup must not cost a download. (A file that is genuinely
    /// gone is handled by the bridge's play-time check and by verify.)
    private func handlePlaybackFailure(video: Video, detail: String) {
        guard isPresented, currentVideoId == video.id else { return }
        let onDisk = FileManager.default.fileExists(atPath: video.localFilePath)
        AppLogger.error("Player: closing because \"\(video.title)\" cannot be played (\(detail)); file on disk: \(onDisk)")
        // dismiss() releases the item without saving a position: a failed
        // item's "position" is meaningless and must not overwrite a good resume point.
        dismiss()
        // After dismiss(): the emitter holds toasts while playback is on.
        emitter?.emitToast(Self.unplayableToast, kind: "warning")
    }

    deinit {
        if let token = endObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        if let activity = playbackActivity {
            ProcessInfo.processInfo.endActivity(activity)
        }
        idleTimer?.invalidate()
        // PlayerState owns its time/itemEnd observers; tear them down too so the
        // panel's AVPlayer stops emitting periodic callbacks after dismissal.
        playerState?.cleanup()
    }
}

// MARK: - PlayerPanel
//
// NSPanel subclass that handles keyboard shortcuts independently of
// SwiftUI focus or WKWebView event routing — the most reliable approach
// for key events in a floating, non-activating panel.

final class PlayerPanel: NSPanel {
    var playerState: PlayerState?
    var onClose: (() -> Void)?
    /// Called for every key / mouse / scroll / gesture event the panel
    /// receives: the idle policy's notion of "someone is there".
    var onInput: (() -> Void)?

    override var canBecomeKey: Bool  { true  }
    override var canBecomeMain: Bool { false }

    /// Every event of this window passes through here (also those a SwiftUI
    /// control or the AVPlayerView consumes), so it is the one place that sees
    /// all user input. Never consumes or alters the event: `super` always runs.
    override func sendEvent(_ event: NSEvent) {
        if Self.isUserInput(event.type) { onInput?() }
        super.sendEvent(event)
    }

    private static func isUserInput(_ type: NSEvent.EventType) -> Bool {
        switch type {
        case .keyDown, .keyUp,
             .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp,
             .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
             .mouseMoved, .scrollWheel,
             .magnify, .swipe, .rotate, .smartMagnify, .gesture:
            return true
        default:
            return false
        }
    }

    // .nonactivatingPanel intentionally prevents the panel from stealing app
    // activation, but the side effect is that clicking it doesn't promote it
    // to key window — so keyboard shortcuts (space, arrows) silently break
    // once focus drifts elsewhere. mouseDown reclaims key status explicitly.
    override func mouseDown(with event: NSEvent) {
        if !isKeyWindow { makeKey() }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch event.keyCode {
            case 53:  self.onClose?()                                            // Esc
            case 49:  self.playerState?.togglePlayPause()                        // Space
            case 123: self.playerState?.skip(seconds: -10)                       // ←
            case 124: self.playerState?.skip(seconds:  10)                       // →
            case 125: self.playerState?.setVolume(                               // ↓
                        (self.playerState?.player.volume ?? 1) - 0.1)
            case 126: self.playerState?.setVolume(                               // ↑
                        (self.playerState?.player.volume ?? 0) + 0.1)
            default:  break
            }
            self.playerState?.showControls()
        }
    }
}
