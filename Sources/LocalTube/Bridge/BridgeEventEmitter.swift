import WebKit
import Foundation

// MARK: - Bridge Event Emitter (Swift → JS)
//
// Calls window.LocalTubeBridge.dispatch(event, payload) in the WKWebView.
// All calls must happen on the main thread (WKWebView requirement).
// Mirror any new event in WebUI/src/types.ts (BridgeEvent).
//
// Playback suppression (PLAN D13): while the native player is up the WebView
// is hidden, so everything except the pass-through events
// (`PlaybackSuppression.passThroughEvents`: `nowPlayingChanged`,
// `autoPlaybackModeChanged` and a few one-shot replies) is held and coalesced
// into ONE fresh `stateUpdate` (or, if nothing was held, a tiny refresh of the
// watched videos) when playback ends. If the end is noticed through the
// independent player signal instead of the player's own closing event, the
// emitter sends `nowPlayingChanged(nil)` itself, exactly once, before that
// flush. The decision logic is the pure `PlaybackSuppression`; this class
// owns the timers and the WebKit calls.

@MainActor
final class BridgeEventEmitter {
    weak var webView: WKWebView?

    /// The app state used for deferred work (end-of-playback flush, coalesced
    /// video refreshes, the debounced gate event). Set by the bridge.
    weak var appState: AppState?

    /// Independent "is the player panel still on screen?" signal (the download
    /// gate's `isPlayerVisible`). The emitter learns about playback from its
    /// own `nowPlayingChanged` emissions; if this provider says the player is
    /// gone, suppression ends and the owed update is flushed, so a missed
    /// closing event can never leave the UI stale. nil = trust the events.
    var playerVisibleProvider: (@MainActor () -> Bool)?

    /// Called (at most about once a second) after queue/gate activity has
    /// settled: the shell uses it to refresh the keep-awake assertion.
    var onQueueSettled: (@MainActor () -> Void)?

    // MARK: Deferred-work state

    private var suppression = PlaybackSuppression()
    /// Toasts raised during playback; replayed after the flush (max 3).
    private var heldToasts: [(message: String, kind: String)] = []
    private static let maxHeldToasts = 3
    private var endOfPlaybackTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var gateTask: Task<Void, Never>?
    private var videoFlushTask: Task<Void, Never>?
    private var dirtyVideoIds: [UUID] = []
    /// Canonical JSON of the last `downloadGate` object the UI was given
    /// (event or snapshot): an unchanged object is not sent again.
    private var lastGateJSON: Data?

    /// Max spacing of `downloadGateChanged` events caused by counter changes.
    private static let gateDebounceNanos: UInt64 = 1_000_000_000
    /// Delay that merges a burst of per-video refreshes into one event per channel.
    private static let videoFlushNanos: UInt64 = 250_000_000
    /// How often an owed update re-checks that the player is still up.
    private static let watchdogNanos: UInt64 = 1_000_000_000

    // MARK: - Emit helpers

    func emit(_ event: String, payload: [String: Any] = [:]) {
        guard admit(event, payload: payload) else { return }
        send(event, payload: payload)
    }

    /// Like `emit`, but the payload is built only if the event is actually
    /// sent: a full snapshot is never assembled while it would be dropped.
    private func emitBuilt(_ event: String, build: () -> [String: Any]) {
        guard admit(event, payload: nil) else { return }
        send(event, payload: build())
    }

    /// Playback gate. True = send now. A held event owes the UI a fresh
    /// snapshot (toasts are additionally kept for replay).
    private func admit(_ event: String, payload: [String: Any]?) -> Bool {
        reconcilePlayback()
        switch suppression.admit(event: event) {
        case .send:
            return true
        case .hold:
            if event == "toast", let payload, let message = payload["message"] as? String {
                holdToast(message: message, kind: (payload["kind"] as? String) ?? "info")
            }
            startWatchdogIfNeeded()
            return false
        }
    }

    /// Asks the independent player signal whether playback is really still on.
    private func reconcilePlayback() {
        guard suppression.isPlaying else { return }
        if suppression.reconcile(playerVisible: playerVisibleProvider?()) {
            scheduleEndOfPlayback()
        }
    }

    /// The actual WebKit call (no gating).
    private func send(_ event: String, payload: [String: Any]) {
        guard let webView else { return }

        // Serialise the envelope to JSON, then convert to pure-ASCII by
        // replacing every non-ASCII UTF-8 sequence with its \uXXXX escape.
        // This is the key fix for emoji / curly-quote corruption:
        //   JSONSerialization emits raw UTF-8 bytes for non-ASCII characters.
        //   atob() in JS decodes base64 to a "binary string" where each byte
        //   becomes an individual JS char (code 0-255).  Feeding that binary
        //   string directly to JSON.parse() splits multi-byte sequences into
        //   garbage characters ("🥁" → four Latin-1 chars; """ → "â€œ").
        //   Converting to ASCII-first (all non-ASCII → \uXXXX / surrogates)
        //   makes the base64 payload pure ASCII, so atob() + JSON.parse()
        //   always round-trip correctly — no TextDecoder workaround needed.
        let envelope: [String: Any] = ["type": event, "payload": payload]
        guard JSONSerialization.isValidJSONObject(envelope),
              let jsonData = try? JSONSerialization.data(withJSONObject: envelope) else {
            AppLogger.error("BridgeEventEmitter [\(event)]: payload is not valid JSON")
            return
        }
        let asciiJSON = jsonData.asciiSafeJSONString
        let base64 = Data(asciiJSON.utf8).base64EncodedString()

        let js = """
        if (window.LocalTubeBridge) {
            try { window.LocalTubeBridge.dispatch(JSON.parse(atob('\(base64)'))); }
            catch(e) { console.error('Bridge decode error', e); }
        }
        """

        // Must use .page world — bootstrap script and React both run in the page's
        // default content world, not the isolated .defaultClient world.
        webView.evaluateJavaScript(js, in: nil, in: .page) { result in
            if case .failure(let err) = result {
                AppLogger.error("BridgeEventEmitter [\(event)] JS error: \(err)")
            }
        }
    }

    // MARK: - Playback suppression plumbing

    private func holdToast(message: String, kind: String) {
        guard !heldToasts.contains(where: { $0.message == message && $0.kind == kind }) else { return }
        heldToasts.append((message, kind))
        if heldToasts.count > Self.maxHeldToasts {
            heldToasts.removeFirst(heldToasts.count - Self.maxHeldToasts)
        }
    }

    /// While events are being held, re-check once a second that the player is
    /// still up: if it vanished without a closing `nowPlayingChanged(nil)`
    /// and no further event arrives, the owed update is still flushed.
    private func startWatchdogIfNeeded() {
        guard watchdogTask == nil, suppression.needsWatchdog, playerVisibleProvider != nil else { return }
        watchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: BridgeEventEmitter.watchdogNanos)
            guard let self else { return }
            self.watchdogTask = nil
            self.reconcilePlayback()
            self.startWatchdogIfNeeded()
        }
    }

    /// Runs the end-of-playback work on the next main-actor turn, so the
    /// player's own teardown (ordering the panel out) is not delayed by it.
    private func scheduleEndOfPlayback() {
        guard endOfPlaybackTask == nil else { return }
        endOfPlaybackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.endOfPlaybackTask = nil
            self.finishPlayback()
        }
    }

    private func finishPlayback() {
        if suppression.isPlaying {
            suppression.reconcile(playerVisible: playerVisibleProvider?())
        }
        guard let end = suppression.takeEndOfPlayback() else { return }
        // The end was noticed by the independent signal, not by the player's
        // own `nowPlayingChanged(nil)`: tell the page now (once), so it leaves
        // playback mode even if the snapshot below cannot (RE-3).
        if end.sendNowPlayingEnd { sendNowPlaying(videoId: nil) }
        guard let appState else {
            heldToasts.removeAll()
            return
        }
        if end.fullSnapshot {
            emitStateUpdate(appState)
        } else {
            // Nothing was held: only the watched videos changed (resume position).
            var byChannel: [UUID: [Video]] = [:]
            for id in end.refreshVideoIds {
                if let video = appState.videoById(id) { byChannel[video.channelId, default: []].append(video) }
            }
            for (channelId, videos) in byChannel {
                emitVideosUpserted(channelId: channelId, videos: videos)
            }
        }
        let toasts = heldToasts
        heldToasts.removeAll()
        for toast in toasts { emitToast(toast.message, kind: toast.kind) }
    }

    // MARK: - Convenience typed emitters

    /// Push the full app state snapshot to JS. While a video plays the
    /// snapshot is not even assembled: it is owed and sent once afterwards.
    /// Any snapshot may follow a queue change, so the debounced queue
    /// activity runs too: keep-awake and the gate counters refresh (RE-1).
    func emitStateUpdate(_ appState: AppState) {
        self.appState = appState
        emitBuilt("stateUpdate") {
            let payload = appState.bridgePayload()
            // The snapshot carries the gate object too: remember it so the
            // next identical `downloadGateChanged` is not sent again.
            if let gate = payload["downloadGate"] as? [String: Any] {
                lastGateJSON = Self.canonicalJSON(gate)
            }
            return payload
        }
        noteQueueActivity()
    }

    // MARK: - Download gate + queue counters

    /// `downloadGateChanged` (PLAN §3.4): the gate verdict, schedule and queue
    /// counters. Immediate; an object identical to the last one the UI was
    /// given is not sent again.
    func emitDownloadGateChanged(_ appState: AppState) {
        self.appState = appState
        guard admit("downloadGateChanged", payload: nil) else { return }
        let payload = appState.downloadGatePayload()
        let json = Self.canonicalJSON(payload)
        if let json, json == lastGateJSON { return }
        lastGateJSON = json
        send("downloadGateChanged", payload: payload)
    }

    /// The queue counters (or the schedule) may have changed. Debounced to at
    /// most one `downloadGateChanged` per second (trailing); also tells the
    /// shell (`onQueueSettled`) so it can refresh the keep-awake assertion.
    func noteQueueActivity() {
        guard gateTask == nil else { return }
        gateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: BridgeEventEmitter.gateDebounceNanos)
            guard let self else { return }
            self.gateTask = nil
            if let appState = self.appState { self.emitDownloadGateChanged(appState) }
            self.onQueueSettled?()
        }
    }

    /// Order-independent JSON bytes of a small payload, for change detection.
    private static func canonicalJSON(_ object: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    // MARK: - Download events

    /// Forwards one `DownloadEvent` the cheap way (see `DownloadEventPlan`):
    /// progress ticks stay single tiny events; completion, error and pause
    /// refresh just the affected video (coalesced) instead of re-sending the
    /// whole library. `.paused` is never an error and never a toast.
    func emitDownloadEvent(_ event: DownloadEvent, appState: AppState) {
        if self.appState !== appState { self.appState = appState }   // progress ticks arrive ~8x a second
        let plan = DownloadEventPlan(event)
        switch plan.immediate {
        case .progress(let videoId, let progress)?:
            emitDownloadProgress(videoId: videoId.uuidString, progress: progress)
        case .completed(let videoId)?:
            emitDownloadCompleted(videoId: videoId.uuidString)
        case .error(let videoId, let message)?:
            emitDownloadError(videoId: videoId.uuidString, error: message)
        case nil:
            break
        }
        if let videoId = plan.refreshVideoId { noteVideoChanged(videoId) }
        if plan.countsChanged { noteQueueActivity() }
    }

    /// Queues the video's full record for the next coalesced refresh (250 ms):
    /// a burst of completions, errors or pauses becomes one `videosUpserted`
    /// per channel.
    func noteVideoChanged(_ id: UUID) {
        if !dirtyVideoIds.contains(id) { dirtyVideoIds.append(id) }
        guard videoFlushTask == nil else { return }
        videoFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: BridgeEventEmitter.videoFlushNanos)
            guard let self else { return }
            self.videoFlushTask = nil
            self.flushDirtyVideos()
        }
    }

    private func flushDirtyVideos() {
        let ids = dirtyVideoIds
        dirtyVideoIds.removeAll()
        guard !ids.isEmpty, let appState else { return }
        var byChannel: [UUID: [Video]] = [:]
        for id in ids {
            // A video deleted meanwhile has already been announced by `videoRemoved`.
            if let video = appState.videoById(id) { byChannel[video.channelId, default: []].append(video) }
        }
        for (channelId, videos) in byChannel {
            emitVideosUpserted(channelId: channelId, videos: videos)
        }
    }

    func emitDownloadProgress(videoId: String, progress: Double) {
        emit("downloadProgress", payload: ["videoId": videoId, "progress": progress])
    }

    func emitDownloadCompleted(videoId: String) {
        emit("downloadCompleted", payload: ["videoId": videoId])
    }

    func emitDownloadError(videoId: String, error: String) {
        emit("downloadError", payload: ["videoId": videoId, "error": error])
    }

    func emitFolderSelected(path: String) {
        emit("folderSelected", payload: ["path": path])
    }

    /// `lockoutSeconds` > 0 means further attempts are refused for that
    /// long (rate limiting after repeated failures).
    func emitPINValidated(valid: Bool, lockoutSeconds: Int = 0) {
        emit("pinValidated", payload: ["valid": valid, "lockoutSeconds": max(0, lockoutSeconds)])
    }

    /// Transient, non-state message for the UI to show briefly.
    /// kind: "info" | "success" | "warning" | "error"
    func emitToast(_ message: String, kind: String = "info") {
        emit("toast", payload: ["message": message, "kind": kind])
    }

    // emitEditorTimerTick removed with the auto-lock timer.

    // MARK: - Library management emitters

    /// Reply to `chooseLibraryFolder`. `analysis == nil` means the user
    /// cancelled the picker.
    func emitLibraryFolderPicked(analysis: LibraryFolderAnalysis?) {
        if let analysis {
            emit("libraryFolderPicked", payload: ["cancelled": false, "analysis": analysis.bridgePayload()])
        } else {
            emit("libraryFolderPicked", payload: ["cancelled": true])
        }
    }

    func emitLibraryRelocationProgress(done: Int, total: Int, channel: String) {
        emit("libraryRelocationProgress", payload: ["done": done, "total": total, "channel": channel])
    }

    func emitLibraryRelocated(result: LibraryRelocationResult) {
        emit("libraryRelocated", payload: result.bridgePayload())
    }

    func emitLibraryScanStarted() {
        emit("libraryScanStarted")
    }

    func emitLibraryScanCompleted(result: LibraryScanResult) {
        emit("libraryScanCompleted", payload: result.bridgePayload())
    }

    // MARK: - Targeted diff emitters
    //
    // These let handlers push only the changed slice instead of the full
    // bridgePayload (~1.5 MB for a 300-video library). The React reducer
    // applies these as O(1) patches against its existing store.

    func emitChannelUpserted(_ channel: Channel) {
        emit("channelUpserted", payload: ["channel": channel.bridgePayload()])
    }

    func emitChannelRemoved(id: UUID) {
        emit("channelRemoved", payload: ["channelId": id.uuidString])
    }

    func emitVideosUpserted(channelId: UUID, videos: [Video]) {
        emitBuilt("videosUpserted") {
            let payload: [String: Any] = [
                "channelId": channelId.uuidString,
                "videos": videos.map { $0.bridgePayload() },
            ]
            return payload
        }
    }

    func emitVideoRemoved(id: UUID) {
        emit("videoRemoved", payload: ["videoId": id.uuidString])
    }

    func emitSettingsUpdated(_ settings: AppSettings) {
        emit("settingsUpdated", payload: ["settings": settings.bridgePayload()])
    }

    func emitAppModeChanged(mode: AppMode) {
        emit("appModeChanged", payload: [
            "appMode": mode == .editor ? "editor" : "viewer",
        ])
    }

    // MARK: - Profile diff emitters

    func emitProfileUpserted(_ profile: Profile) {
        emit("profileUpserted", payload: ["profile": profile.bridgePayload()])
    }

    func emitProfileRemoved(id: UUID) {
        emit("profileRemoved", payload: ["profileId": id.uuidString])
    }

    func emitProfileChannelsUpdated(profileId: UUID, channelIds: [UUID]) {
        emit("profileChannelsUpdated", payload: [
            "profileId": profileId.uuidString,
            "channelIds": channelIds.map { $0.uuidString },
        ])
    }

    func emitActiveProfileChanged(activeProfileId: UUID?) {
        emit("activeProfileChanged", payload: [
            "activeProfileId": activeProfileId?.uuidString as Any,
        ])
    }

    func emitIsEditingChanged(_ isEditing: Bool) {
        emit("isEditingChanged", payload: ["isEditing": isEditing])
    }

    func emitFavoriteChanged(profileId: UUID, videoId: UUID, isFavorite: Bool) {
        emit("favoriteChanged", payload: [
            "profileId":  profileId.uuidString,
            "videoId":    videoId.uuidString,
            "isFavorite": isFavorite,
        ])
    }

    func emitChannelHiddenChanged(profileId: UUID, channelId: UUID, hidden: Bool) {
        emit("channelHiddenChanged", payload: [
            "profileId": profileId.uuidString,
            "channelId": channelId.uuidString,
            "hidden":    hidden,
        ])
    }

    // MARK: - Playlist diff emitters

    func emitPlaylistUpserted(_ playlist: Playlist) {
        emit("playlistUpserted", payload: ["playlist": playlist.bridgePayload()])
    }

    func emitPlaylistRemoved(id: UUID) {
        emit("playlistRemoved", payload: ["playlistId": id.uuidString])
    }

    func emitPlaylistVideosUpdated(playlistId: UUID, videoIds: [UUID]) {
        emit("playlistVideosUpdated", payload: [
            "playlistId": playlistId.uuidString,
            "videoIds":   videoIds.map { $0.uuidString },
        ])
    }

    func emitActivePlaylistChanged(profileId: UUID, activePlaylistId: UUID?) {
        emit("activePlaylistChanged", payload: [
            "profileId":        profileId.uuidString,
            "activePlaylistId": activePlaylistId?.uuidString as Any,
        ])
    }

    // MARK: - Playback diff emitters

    /// The video currently playing in the floating player, or nil when the
    /// player closes. Drives the now-playing highlight in the queue tray.
    ///
    /// This is also how the emitter learns that playback started or ended
    /// (`PlaybackSuppression`): the event itself is always sent, and ending
    /// playback schedules the one-time flush of whatever was held.
    func emitNowPlayingChanged(videoId: UUID?) {
        if let videoId {
            suppression.playbackStarted(videoId: videoId)
        } else {
            suppression.playbackEnded()
        }
        // Always sent (pass-through): bypasses the admission check so the
        // independent player signal cannot veto the very event that starts playback.
        sendNowPlaying(videoId: videoId)
        if videoId == nil { scheduleEndOfPlayback() }
    }

    /// The raw `nowPlayingChanged` event (no gating, no suppression bookkeeping).
    private func sendNowPlaying(videoId: UUID?) {
        send("nowPlayingChanged", payload: [
            "videoId": videoId?.uuidString as Any,
        ])
    }

    /// The active profile's channel-playback mode changed (from the player
    /// overlay's autoplay button). Mirrors `setAutoPlaybackMode` so any
    /// open React surface stays in sync.
    func emitAutoPlaybackModeChanged(profileId: UUID, mode: String) {
        emit("autoPlaybackModeChanged", payload: [
            "profileId": profileId.uuidString,
            "mode":      mode,
        ])
    }
}

extension Playlist {
    func bridgePayload() -> [String: Any] {
        [
            "id":        id.uuidString,
            "profileId": profileId.uuidString,
            "name":      name,
            "sortOrder": sortOrder,
            "isSystem":  isSystem,
            "createdAt": sharedISO8601Formatter.string(from: createdAt),
        ]
    }
}

// MARK: - Shared Formatter
// M10 fix: Cache ISO8601DateFormatter to avoid re-creating on every bridgePayload call.
private let sharedISO8601Formatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    return f
}()

// MARK: - Thumbnail URL helper
//
// Builds a `localtube-thumb://` URL from an absolute file path. The path
// is percent-encoded so folders containing '#', '?', '%' or spaces don't
// break the URL (a root folder named "Kids #1" used to truncate every
// thumbnail path at the '#'). ThumbnailURLSchemeHandler decodes it back
// via `URL.path`.

private func thumbURL(forPath path: String, version: Int? = nil) -> String {
    guard !path.isEmpty else { return "" }
    let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
    if let version {
        return "localtube-thumb://\(encoded)?v=\(version)"
    }
    return "localtube-thumb://\(encoded)"
}

// MARK: - AppState → Bridge Payload

extension AppState {
    func bridgePayload() -> [String: Any] {
        var payload: [String: Any] = [
            "channels":  channels.map { $0.bridgePayload() },
            "appMode":   appMode == .editor ? "editor" : "viewer",
            "isEditing": isEditing,
            "isOnboarding": isOnboarding,
            "needsPINSetup": needsPINSetup,
            "showPINEntry":  showPINEntry,
            "editorRemainingSeconds": editorRemainingSeconds,
            "settings": settings.bridgePayload(),
            "dependencyStatus": [
                "ytDlp":  dependencyStatus.ytDlp,
                "ffmpeg": dependencyStatus.ffmpeg,
            ],
            "libraryFolderAvailable": libraryFolderAvailable,
            "isScanning": maintenance.isScanning,
            "isRelocating": maintenance.isRelocating,
            "appVersion": AppState.appVersion,
        ]
        if let err = libraryLoadError { payload["libraryLoadError"] = err }
        if let scan = maintenance.lastScanResult { payload["lastScan"] = scan.bridgePayload() }

        // Videos keyed by channelId
        var videosMap: [String: Any] = [:]
        for (channelId, vids) in videos {
            videosMap[channelId.uuidString] = vids.map { $0.bridgePayload() }
        }
        payload["videos"] = videosMap

        // Active download
        if let active = activeDownload {
            payload["activeDownload"] = [
                "videoId":  active.videoId.uuidString,
                "progress": active.progress,
                "title":    active.videoTitle,
            ]
        }
        payload["pendingDownloadCount"] = pendingDownloadCount

        // Download gate verdict + schedule + queue counters (PLAN §3.4)
        payload["downloadGate"] = downloadGatePayload()

        // Channels currently being synced
        payload["syncingChannelIds"] = syncingChannelIds.map { $0.uuidString }

        // Profiles
        payload["profiles"] = profiles.map { $0.bridgePayload() }
        var pcMap: [String: [String]] = [:]
        for (pid, cids) in profileChannels {
            pcMap[pid.uuidString] = cids.map { $0.uuidString }
        }
        payload["profileChannels"] = pcMap
        payload["activeProfileId"] = activeProfileId?.uuidString as Any

        var favMap: [String: [String]] = [:]
        for (pid, vids) in profileFavorites {
            favMap[pid.uuidString] = vids.map { $0.uuidString }
        }
        payload["profileFavorites"] = favMap

        var hiddenMap: [String: [String]] = [:]
        for (pid, cids) in profileHiddenChannels {
            hiddenMap[pid.uuidString] = cids.map { $0.uuidString }
        }
        payload["profileHiddenChannels"] = hiddenMap

        payload["playlists"] = playlists.map { $0.bridgePayload() }
        var plvMap: [String: [String]] = [:]
        for (plid, vids) in playlistVideos {
            plvMap[plid.uuidString] = vids.map { $0.uuidString }
        }
        payload["playlistVideos"] = plvMap

        return payload
    }
}

extension Profile {
    func bridgePayload() -> [String: Any] {
        var p: [String: Any] = [
            "id":        id.uuidString,
            "name":      name,
            "sortOrder": sortOrder,
            "createdAt": sharedISO8601Formatter.string(from: createdAt),
        ]
        if let emoji = emoji { p["emoji"] = emoji }
        if let icon  = icon  { p["icon"]  = icon  }
        if let color = color { p["color"] = color }
        if let apid  = activePlaylistId { p["activePlaylistId"] = apid.uuidString }
        if let apm   = autoPlaybackMode { p["autoPlaybackMode"] = apm }
        return p
    }
}

extension Channel {
    func bridgePayload() -> [String: Any] {
        var p: [String: Any] = [
            "id":          id.uuidString,
            "displayName": displayName,
            "type":        type.rawValue,
            "folderName":  folderName,
            "sortOrder":   sortOrder,
            "createdAt":   sharedISO8601Formatter.string(from: createdAt),
            "bannerPath":  thumbURL(forPath: bannerPath),
        ]
        if let emoji = emoji              { p["emoji"]            = emoji }
        if let ytId  = youtubeChannelId   { p["youtubeChannelId"] = ytId  }
        if let t = lastSyncedAt           { p["lastSyncedAt"]     = sharedISO8601Formatter.string(from: t) }
        if let err = lastSyncError        { p["lastSyncError"]    = err }
        return p
    }
}

extension Video {
    func bridgePayload() -> [String: Any] {
        var p: [String: Any] = [
            "id":                    id.uuidString,
            "channelId":             channelId.uuidString,
            "youtubeVideoId":        youtubeVideoId,
            "title":                 title,
            "localFilePath":         localFilePath,
            "downloadedAt":          sharedISO8601Formatter.string(from: downloadedAt),
            "durationSeconds":       durationSeconds,
            "resumePositionSeconds": resumePositionSeconds,
            "downloadState":         downloadState.rawValue,
            "downloadProgress":      downloadProgress,
            "sortOrder":             sortOrder,
            // Convert filesystem thumbnail path to our custom scheme URL for WKWebView.
            // Append ?v=N so WKWebView re-fetches when the file is replaced on disk.
            "thumbnailPath":         thumbURL(forPath: thumbnailPath, version: thumbnailVersion),
            "thumbnailVersion":      thumbnailVersion,
        ]
        if let err = downloadError { p["downloadError"] = err }
        // Retry bookkeeping (PLAN §3.4): the raw `DownloadFailureKind`, the
        // ISO time of the next automatic retry (absent = parked / none) and
        // the number of failed attempts.
        if let kind = downloadErrorKind { p["downloadErrorKind"] = kind }
        if let next = nextAttemptAt { p["nextAttemptAt"] = sharedISO8601Formatter.string(from: next) }
        p["attemptCount"] = attemptCount
        return p
    }
}

extension AppSettings {
    func bridgePayload() -> [String: Any] {
        var p: [String: Any] = [
            "editorAutoLockMinutes": editorAutoLockMinutes,
            "checkDepsOnLaunch":     checkDepsOnLaunch,
            "downloadQuality":       downloadQuality.rawValue,
        ]
        if let fp = downloadFolderPath { p["downloadFolderPath"] = fp }
        // Download schedule keys (PLAN §3.4): enabled, window start/end minute,
        // keep-awake, minimum free disk.
        for (key, value) in downloadScheduleBridgeFields { p[key] = value }
        return p
    }
}
