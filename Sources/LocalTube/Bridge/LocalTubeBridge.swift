import WebKit
import AppKit
import Foundation

// MARK: - LocalTube JS Bridge
//
// Handles all messages arriving from the WKWebView via
//   window.webkit.messageHandlers.LocalTubeBridge.postMessage({ type, payload })
//
// Each message is decoded into a BridgeMessage and dispatched to the appropriate handler.

@MainActor
final class LocalTubeBridge: NSObject, WKScriptMessageHandler {

    // MARK: - Dependencies

    weak var appState: AppState? {
        didSet { wireEmitter() }
    }
    weak var playerOverlayController: PlayerOverlayController?
    let emitter = BridgeEventEmitter()

    /// The folder the human last chose in the native picker this session
    /// (security SEC-02). `relocateLibrary` is only accepted for exactly that
    /// path, once.
    private var pickedFolder = PickedFolderBinding()
    /// When that pick was made (`ProcessInfo.systemUptime`): a pick abandoned
    /// in a cancelled modal expires (`BridgeAuthorization.isPickFresh`).
    private var pickedFolderAt: TimeInterval?

    private func recordPickedFolder(_ path: String) {
        pickedFolder.record(path)
        pickedFolderAt = ProcessInfo.processInfo.systemUptime
    }

    /// An admin session ended: whatever was picked during it is spent.
    private func forgetPickedFolder() {
        pickedFolder.clear()
        pickedFolderAt = nil
    }

    /// Gives the emitter what it needs for deferred work and for the playback
    /// suppression cross-check. The player-visible signal is the download
    /// gate's `isPlayerVisible`, which `PlayerOverlayController` drives from
    /// `show()` / `dismiss()`; it is Swift-owned and never comes from JS.
    private func wireEmitter() {
        emitter.appState = appState
        emitter.playerVisibleProvider = { [weak state = appState] in
            state?.downloadGate.isPlayerVisible ?? false
        }
    }

    // MARK: - WKScriptMessageHandler

    // M7 fix: Dispatch using BridgeMessageType enum instead of raw strings.
    // This ensures a single source of truth for valid message types.
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any],
              let typeStr = body["type"] as? String else {
            // Keys only: the body of a malformed message could contain a PIN.
            let keys = (message.body as? [String: Any])?.keys.sorted().joined(separator: ",") ?? "<not a dictionary>"
            AppLogger.error("Bridge: malformed message body (keys: \(keys))")
            return
        }

        guard let messageType = BridgeMessageType(rawValue: typeStr) else {
            AppLogger.error("Bridge: unknown message type: \(typeStr)")
            return
        }

        let payloadDict = body["payload"] as? [String: Any] ?? [:]

        // Never log PIN payloads.
        if messageType != .validatePIN && messageType != .setPIN {
            AppLogger.info("Bridge ← JS: \(typeStr)")
        } else {
            AppLogger.info("Bridge ← JS: \(typeStr) (payload redacted)")
        }

        // The single authorization point (security SEC-01, PLAN D14). The
        // WebUI is not a trust boundary: whatever the admin-only handlers
        // below do, they only run for an admin session (PIN-gated editor
        // mode or the inline edit layer), the first-run setup, or the narrow
        // "library unavailable" recovery. A denied message is answered with a
        // friendly toast and otherwise ignored.
        guard let appState else {
            AppLogger.error("Bridge: \(typeStr) ignored — app state is gone")
            return
        }
        let isAdmin = appState.isAdminSession
        guard BridgeAuthorization.isAllowed(
            messageType,
            isAdmin: isAdmin,
            needsPINSetup: appState.needsPINSetup,
            isOnboarding: appState.isOnboarding,
            libraryUnavailable: !appState.libraryFolderAvailable
        ) else {
            AppLogger.error("Bridge: \(typeStr) denied — needs an admin session")
            replyToDenied(messageType, appState: appState)
            return
        }

        switch messageType {
        case .getState:          handleGetState()
        case .playVideo:         handlePlayVideo(payloadDict)
        case .stopPlayer:        handleStopPlayer()
        case .openFolderPicker:  handleOpenFolderPicker()
        case .validatePIN:       handleValidatePIN(payloadDict)
        case .setPIN:            handleSetPIN(payloadDict)
        case .requestEditorMode: handleRequestEditorMode()
        case .exitEditorMode:    handleExitEditorMode()
        case .addChannel:        handleAddChannel(payloadDict)
        case .deleteChannel:     handleDeleteChannel(payloadDict)
        case .updateChannel:     handleUpdateChannel(payloadDict)
        case .addVideoURLs:      handleAddVideoURLs(payloadDict)
        case .deleteVideo:       handleDeleteVideo(payloadDict)
        case .retryDownload:     handleRetryDownload(payloadDict)
        case .saveSettings:      handleSaveSettings(payloadDict)
        case .checkDependencies: handleCheckDependencies()
        case .syncChannel:         handleSyncChannel(payloadDict)
        case .syncAllChannels:     handleSyncAllChannels()
        case .uploadChannelBanner: handleUploadChannelBanner(payloadDict)
        case .setActiveProfile:    handleSetActiveProfile(payloadDict)
        case .addProfile:          handleAddProfile(payloadDict)
        case .updateProfile:       handleUpdateProfile(payloadDict)
        case .deleteProfile:       handleDeleteProfile(payloadDict)
        case .setProfileChannels:  handleSetProfileChannels(payloadDict)
        case .dismissPINEntry:     handleDismissPINEntry()
        case .toggleFavorite:      handleToggleFavorite(payloadDict)
        case .requestEditMode:     handleRequestEditMode()
        case .endEditMode:         handleEndEditMode()
        case .toggleChannelHidden: handleToggleChannelHidden(payloadDict)
        case .createPlaylist:      handleCreatePlaylist(payloadDict)
        case .renamePlaylist:      handleRenamePlaylist(payloadDict)
        case .deletePlaylist:      handleDeletePlaylist(payloadDict)
        case .setActivePlaylist:   handleSetActivePlaylist2(payloadDict)
        case .addToPlaylist:       handleAddToPlaylist(payloadDict)
        case .removeFromPlaylist:  handleRemoveFromPlaylist(payloadDict)
        case .reorderPlaylist:     handleReorderPlaylist(payloadDict)
        case .clearPlaylist:       handleClearPlaylist(payloadDict)
        case .setAutoPlaybackMode: handleSetAutoPlaybackMode(payloadDict)
        case .chooseLibraryFolder: handleChooseLibraryFolder()
        case .relocateLibrary:     handleRelocateLibrary(payloadDict)
        case .verifyLibrary:       handleVerifyLibrary()
        case .revealLibraryFolder: handleRevealLibraryFolder()
        case .recheckLibraryFolder: handleRecheckLibraryFolder()
        case .retryFailedDownloads: handleRetryFailedDownloads(payloadDict)
        case .checkForUpdates:      handleCheckForUpdates()
        }
    }

    /// A denied message is never just dropped: whatever the WebUI is waiting
    /// for (a busy modal, an unsaved form) gets an answer (BA-3, RB-2). The
    /// per-message choice is the pure `BridgeAuthorization.denialReply`.
    private func replyToDenied(_ type: BridgeMessageType, appState: AppState) {
        let reply = BridgeAuthorization.denialReply(for: type)
        // `libraryRelocated` carries its own error toast; every other denial
        // gets the friendly one.
        if reply != .relocationRefused {
            emitter.emitToast(BridgeCopy.deniedMessage, kind: "warning")
        }
        switch reply {
        case .toastOnly:
            break
        case .folderPickCancelled:
            emitter.emitLibraryFolderPicked(analysis: nil)
        case .relocationRefused:
            emitter.emitLibraryRelocated(result: LibraryRelocationResult(
                mode: .switchOnly, newRoot: "", message: BridgeCopy.deniedMessage))
        case .settingsResync:
            emitter.emitSettingsUpdated(appState.settings)
        case .stateResync:
            emitter.emitStateUpdate(appState)
        }
    }

    // MARK: - Updates

    private func handleCheckForUpdates() {
        guard let appState else { return }
        if let handler = appState.checkForUpdatesHandler {
            handler()
        } else {
            AppLogger.error("checkForUpdates: no updater wired up")
            emitter.emitToast("Update checking is not available in this build.", kind: "warning")
        }
    }

    // MARK: - Library management

    /// Settings → Change… Picks a folder and returns an analysis so the UI
    /// can offer Move / Adopt / Switch. Never changes settings by itself.
    private func handleChooseLibraryFolder() {
        guard let appState else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Library Folder"
        panel.message = "Select the folder where LocalTube should keep downloaded videos."
        if let current = appState.settings.downloadFolderPath, SettingsService.isDirectory(atPath: current) {
            panel.directoryURL = URL(fileURLWithPath: current).deletingLastPathComponent()
        }
        panel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self, let appState = self.appState else { return }
                guard response == .OK, let url = panel.url else {
                    self.emitter.emitLibraryFolderPicked(analysis: nil)
                    return
                }
                // Only THIS folder can be relocated to (SEC-02).
                self.recordPickedFolder(url.path)
                let analysis = await appState.maintenance.analyzeFolder(url.path)
                self.emitter.emitLibraryFolderPicked(analysis: analysis)
            }
        }
    }

    private func handleRelocateLibrary(_ payload: [String: Any]) {
        guard let appState,
              let path = payload["path"] as? String, BridgeInputLimits.isAcceptablePath(path),
              let modeRaw = payload["mode"] as? String,
              let mode = LibraryRelocationMode(rawValue: modeRaw) else {
            AppLogger.error("Bridge: relocateLibrary rejected — invalid payload")
            emitter.emitLibraryRelocated(result: LibraryRelocationResult(
                mode: .switchOnly, newRoot: "", message: "Invalid relocation request."))
            return
        }
        // Without an admin session (only possible on the "library not found"
        // screen) just the safe recoveries run (BA-2).
        guard BridgeAuthorization.isRelocationModeAllowed(
            mode,
            isAdmin: appState.isAdminSession,
            libraryHasVideos: !appState.library.allVideos.isEmpty
        ) else {
            AppLogger.error("Bridge: relocateLibrary refused — \(mode.rawValue) needs an admin session")
            emitter.emitLibraryRelocated(result: LibraryRelocationResult(
                mode: mode, newRoot: "", message: BridgeCopy.deniedMessage))
            return
        }
        // Never while a video is being watched (player open, or its 120 s
        // grace). Swift's own gate decides; nothing from JS is consulted.
        // `libraryRelocated` makes the UI close its modal and show the text
        // as a toast.
        if appState.downloadGate.isWatching {
            AppLogger.info("Bridge: relocateLibrary refused — a video is being watched")
            emitter.emitLibraryRelocated(result: LibraryRelocationResult(
                mode: mode, newRoot: "",
                message: BridgeCopy.relocationRefusedWhileWatching(
                    playerVisible: appState.downloadGate.isPlayerVisible)))
            return
        }
        // Only the folder the human chose in the native picker, once, and
        // recently (SEC-02).
        if !BridgeAuthorization.isPickFresh(pickedAt: pickedFolderAt, now: ProcessInfo.processInfo.systemUptime) {
            pickedFolder.clear()
        }
        guard pickedFolder.consume(path) else {
            AppLogger.error("Bridge: relocateLibrary rejected — the path was not chosen in the folder picker")
            emitter.emitLibraryRelocated(result: LibraryRelocationResult(
                mode: mode, newRoot: "", message: "Choose the new library folder again to continue."))
            return
        }
        Task { [weak self] in
            guard let self, let appState = self.appState else { return }
            let result = await appState.maintenance.relocate(to: path, mode: mode)
            self.emitter.emitLibraryRelocated(result: result)
            self.emitter.emitStateUpdate(appState)
        }
    }

    private func handleVerifyLibrary() {
        guard let appState else { return }
        // Class B work (file scan, ffmpeg follow-ups): never starts while the
        // player is up. The panel covers the UI, so this only trips on a stray
        // or forged message.
        guard !appState.downloadGate.isPlayerVisible else {
            AppLogger.info("Bridge: verifyLibrary deferred — the player is open")
            emitter.emitToast("The library check will be available once the video is closed.", kind: "info")
            return
        }
        emitter.emitLibraryScanStarted()
        Task { [weak self] in
            guard let self, let appState = self.appState else { return }
            let result = await appState.maintenance.verify(requeueMissing: true)
            self.emitter.emitLibraryScanCompleted(result: result)
            self.emitter.emitStateUpdate(appState)
        }
    }

    private func handleRevealLibraryFolder() {
        guard let appState,
              let path = appState.settings.downloadFolderPath, !path.isEmpty else { return }
        if SettingsService.isDirectory(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } else {
            AppLogger.error("revealLibraryFolder: folder not reachable: \(path)")
        }
    }

    private func handleRecheckLibraryFolder() {
        guard let appState else { return }
        let wasAvailable = appState.libraryFolderAvailable
        let available = appState.refreshLibraryFolderAvailability()
        if available {
            Task { [weak self] in
                guard let self, let appState = self.appState else { return }
                self.emitter.emitStateUpdate(appState)
                // Same order as launch: reconcile files first (it adopts
                // finished downloads), then resume what is still queued. The
                // gate decides whether anything may actually start.
                appState.downloadService.classifyLegacyFailures()
                if appState.downloadGate.isWatching {
                    // Verify stats every file on the disk a video is playing
                    // from: it runs when watching ends (RA-5).
                    appState.deferVerifyUntilIdle()
                } else {
                    let result = await appState.maintenance.verify(requeueMissing: true)
                    self.emitter.emitLibraryScanCompleted(result: result)
                }
                await appState.downloadService.resumePendingDownloads()
                self.emitter.emitStateUpdate(appState)
                // This press noticed the reconnect before the shell's poll did,
                // so the poll will see no change and skip its "library
                // reconnected" sweep for new uploads (RB-4). Same entry, class B:
                // it defers itself while a video is being watched.
                if !wasAvailable {
                    await appState.autoSyncSourceChannels(reason: "library reconnected")
                    self.emitter.emitStateUpdate(appState)
                }
            }
        } else {
            emitter.emitStateUpdate(appState)
        }
    }

    /// Un-parks and re-queues every failed video (optionally one channel's).
    /// A manual action: it resets attempts, so parked/cancelled ones come back
    /// too. Whether anything starts is the gate's decision.
    private func handleRetryFailedDownloads(_ payload: [String: Any]) {
        guard appState != nil else { return }
        // Absent = every channel (Settings' button). A channel id that is
        // present but unusable must NOT widen to "every channel" (RB-6).
        let channelId: UUID?
        switch BridgeInputLimits.optionalUUID(payload["channelId"]) {
        case .absent:
            channelId = nil
        case .valid(let id):
            channelId = id
        case .invalid:
            AppLogger.error("Bridge: retryFailedDownloads rejected — invalid channelId")
            return
        }
        Task { [weak self] in
            guard let self, let appState = self.appState else { return }
            let n = await appState.downloadService.retryFailedDownloads(channelId: channelId)
            AppLogger.info("retryFailedDownloads: re-queued \(n) video(s)")
            self.emitter.emitStateUpdate(appState)
            self.emitter.noteQueueActivity()
        }
    }

    // MARK: - Playback

    private func handleSetAutoPlaybackMode(_ payload: [String: Any]) {
        guard let appState,
              let pidStr = payload["profileId"] as? String,
              let pid = UUID(uuidString: pidStr),
              let modeStr = payload["mode"] as? String,
              let mode = PlaybackMode(rawValue: modeStr) else { return }
        appState.setAutoPlaybackMode(profileId: pid, mode: mode)
        emitter.emitAutoPlaybackModeChanged(profileId: pid, mode: mode.rawValue)
    }

    // MARK: - Playlists

    private func handleCreatePlaylist(_ payload: [String: Any]) {
        guard let appState,
              let pidStr = payload["profileId"] as? String,
              let pid = UUID(uuidString: pidStr),
              let rawName = payload["name"] as? String,
              let name = BridgeInputLimits.cleanName(rawName, maxLength: BridgeInputLimits.maxPlaylistNameLength) else { return }
        let playlist = appState.createPlaylist(profileId: pid, name: name)
        emitter.emitPlaylistUpserted(playlist)
    }

    private func handleRenamePlaylist(_ payload: [String: Any]) {
        guard let appState,
              let idStr = payload["playlistId"] as? String,
              let id = UUID(uuidString: idStr),
              let rawName = payload["name"] as? String,
              let name = BridgeInputLimits.cleanName(rawName, maxLength: BridgeInputLimits.maxPlaylistNameLength) else { return }
        appState.renamePlaylist(id: id, name: name)
        if let pl = appState.playlists.first(where: { $0.id == id }) {
            emitter.emitPlaylistUpserted(pl)
        }
    }

    private func handleDeletePlaylist(_ payload: [String: Any]) {
        guard let appState,
              let idStr = payload["playlistId"] as? String,
              let id = UUID(uuidString: idStr),
              let pl = appState.playlists.first(where: { $0.id == id }) else { return }
        let profileId = pl.profileId
        appState.deletePlaylist(id: id)
        emitter.emitPlaylistRemoved(id: id)
        // Active may have fallen back to Up Next.
        if let p = appState.profiles.first(where: { $0.id == profileId }) {
            emitter.emitActivePlaylistChanged(profileId: profileId, activePlaylistId: p.activePlaylistId)
        }
    }

    private func handleSetActivePlaylist2(_ payload: [String: Any]) {
        guard let appState,
              let pidStr = payload["profileId"] as? String,
              let pid = UUID(uuidString: pidStr) else { return }
        let playlistId = (payload["playlistId"] as? String).flatMap(UUID.init(uuidString:))
        appState.setActivePlaylist(profileId: pid, playlistId: playlistId)
        emitter.emitActivePlaylistChanged(profileId: pid, activePlaylistId: playlistId)
    }

    private func handleAddToPlaylist(_ payload: [String: Any]) {
        guard let appState,
              let plidStr = payload["playlistId"] as? String,
              let plid = UUID(uuidString: plidStr),
              let vidStr = payload["videoId"] as? String,
              let vid = UUID(uuidString: vidStr) else { return }
        appState.addToPlaylist(playlistId: plid, videoId: vid)
        emitter.emitPlaylistVideosUpdated(playlistId: plid, videoIds: appState.playlistVideos[plid] ?? [])
    }

    private func handleRemoveFromPlaylist(_ payload: [String: Any]) {
        guard let appState,
              let plidStr = payload["playlistId"] as? String,
              let plid = UUID(uuidString: plidStr),
              let vidStr = payload["videoId"] as? String,
              let vid = UUID(uuidString: vidStr) else { return }
        appState.removeFromPlaylist(playlistId: plid, videoId: vid)
        emitter.emitPlaylistVideosUpdated(playlistId: plid, videoIds: appState.playlistVideos[plid] ?? [])
    }

    private func handleReorderPlaylist(_ payload: [String: Any]) {
        guard let appState,
              let plidStr = payload["playlistId"] as? String,
              let plid = UUID(uuidString: plidStr),
              let rawIds = payload["videoIds"] as? [String],
              let ids = BridgeInputLimits.uuidList(rawIds) else { return }
        appState.reorderPlaylist(playlistId: plid, videoIds: ids)
        emitter.emitPlaylistVideosUpdated(playlistId: plid, videoIds: appState.playlistVideos[plid] ?? [])
    }

    private func handleClearPlaylist(_ payload: [String: Any]) {
        guard let appState,
              let plidStr = payload["playlistId"] as? String,
              let plid = UUID(uuidString: plidStr) else { return }
        appState.clearPlaylist(playlistId: plid)
        emitter.emitPlaylistVideosUpdated(playlistId: plid, videoIds: [])
    }

    private func handleToggleChannelHidden(_ payload: [String: Any]) {
        guard let appState,
              let pidStr = payload["profileId"] as? String,
              let pid = UUID(uuidString: pidStr),
              let cidStr = payload["channelId"] as? String,
              let cid = UUID(uuidString: cidStr),
              let hidden = payload["hidden"] as? Bool else { return }
        appState.setChannelHidden(profileId: pid, channelId: cid, hidden: hidden)
        emitter.emitChannelHiddenChanged(profileId: pid, channelId: cid, hidden: hidden)
    }

    private func handleToggleFavorite(_ payload: [String: Any]) {
        guard let appState,
              let pidStr = payload["profileId"] as? String,
              let pid = UUID(uuidString: pidStr),
              let vidStr = payload["videoId"] as? String,
              let vid = UUID(uuidString: vidStr),
              let isFavorite = payload["isFavorite"] as? Bool else { return }
        appState.setFavorite(profileId: pid, videoId: vid, isFavorite: isFavorite)
        emitter.emitFavoriteChanged(profileId: pid, videoId: vid, isFavorite: isFavorite)
    }

    // MARK: - PIN entry dismissal
    //
    // Closes the PIN modal without mutating appMode. The bridge only emits
    // appModeChanged on exit; that event doesn't carry showPINEntry, so a
    // raw exitEditorMode call leaves React with the modal still open.
    // This dedicated handler emits a full state update so React sees the
    // showPINEntry: false transition.

    private func handleDismissPINEntry() {
        guard let appState else { return }
        appState.showPINEntry = false
        // A cancelled "Edit" prompt must not turn the next PIN entry into the
        // edit layer.
        appState.pendingPinAction = .admin
        emitter.emitStateUpdate(appState)
    }

    // MARK: - State

    private func handleGetState() {
        guard let appState else { return }
        emitter.emitStateUpdate(appState)
    }

    // MARK: - Player

    private func handlePlayVideo(_ payload: [String: Any]) {
        guard let videoIdStr = payload["videoId"] as? String,
              let videoId    = UUID(uuidString: videoIdStr),
              let appState,
              let video      = appState.videoById(videoId) else { return }

        // A "ready" video whose file vanished (drive swapped, deleted in
        // Finder) would otherwise open a black player. Put it back in the
        // download queue SILENTLY: the person who tapped is usually a child,
        // so the toast is neutral; only an admin session gets the detail
        // (AC-6). When the whole library folder is gone it is the volume that
        // is missing, not this video: nothing is re-queued.
        if video.isPlayable, !FileManager.default.fileExists(atPath: video.localFilePath) {
            AppLogger.error("playVideo: file missing for \(video.title) at \(video.localFilePath)")
            let libraryReachable = appState.refreshLibraryFolderAvailability()
            let isAdmin = appState.isAdminSession
            guard libraryReachable else {
                emitter.emitStateUpdate(appState)
                emitter.emitToast(BridgeCopy.videoUnavailableForViewer, kind: "info")
                return
            }
            Task { [weak self] in
                guard let self, let appState = self.appState else { return }
                // nil = the app declined to re-queue it (library not fully
                // loaded, folder gone, or a mass-missing hold): the parent's
                // toast must not claim it was.
                let updated = await appState.markVideoMissing(video)
                if let updated {
                    self.emitter.emitVideosUpserted(channelId: updated.channelId, videos: [updated])
                }
                let toast = BridgeCopy.missingFileToast(title: video.title, isAdmin: isAdmin, requeued: updated != nil)
                self.emitter.emitToast(toast.message, kind: toast.kind)
            }
            return
        }

        // Resolve the playback source. `source` is "queue" or "channel" and
        // `contextId` is the playlist/channel UUID. Falls back to the
        // video's own channel so older call sites keep working.
        let source: PlaybackSource = {
            let sourceStr = payload["source"] as? String
            let contextId = (payload["contextId"] as? String).flatMap(UUID.init(uuidString:))
            switch sourceStr {
            case "queue":   if let id = contextId { return .queue(id) }
            case "channel": if let id = contextId { return .channel(id) }
            default: break
            }
            return .channel(video.channelId)
        }()

        playerOverlayController?.show(video: video, appState: appState, source: source)
    }

    private func handleStopPlayer() {
        playerOverlayController?.hide()
    }

    // MARK: - Folder Picker (onboarding)

    /// First-run folder choice. Sets the download folder directly and ends
    /// onboarding. (Settings uses `chooseLibraryFolder` instead, which
    /// goes through the relocation flow so existing videos aren't
    /// orphaned.) Previously `isOnboarding` never flipped to false here,
    /// so a fresh install stayed on the welcome screen until relaunch.
    private func handleOpenFolderPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Download Folder"
        panel.message = "Select the folder where LocalTube will save downloaded videos."
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in
                guard let self, let appState = self.appState else { return }
                let path = LibraryPaths.normalize(url.path)
                let hadLibrary = !appState.library.allVideos.isEmpty
                if hadLibrary, let current = appState.settings.downloadFolderPath,
                   LibraryPaths.normalize(current) != path {
                    // Not onboarding — an existing library is being moved.
                    // Route through the relocation flow instead of silently
                    // re-pointing new downloads and orphaning the old files.
                    // The pick is what authorises the relocation (SEC-02).
                    self.recordPickedFolder(path)
                    let analysis = await appState.maintenance.analyzeFolder(path)
                    self.emitter.emitLibraryFolderPicked(analysis: analysis)
                    return
                }
                appState.settings.downloadFolderPath = path
                appState.settings.rememberLibraryRoot(path)
                SettingsService.save(appState.settings)
                appState.isOnboarding = false
                appState.refreshLibraryFolderAvailability()
                self.emitter.emitFolderSelected(path: path)
                self.emitter.emitStateUpdate(appState)
                await appState.downloadService.resumePendingDownloads()
            }
        }
    }

    // MARK: - PIN

    // M11 fix: Validate PIN length and character set at the handler boundary.
    private func handleValidatePIN(_ payload: [String: Any]) {
        guard let pin = payload["pin"] as? String,
              pin.count >= 4, pin.count <= 8,
              pin.allSatisfy({ $0.isNumber }) else {
            AppLogger.error("Bridge: validatePIN rejected — invalid PIN format")
            emitter.emitPINValidated(valid: false, lockoutSeconds: Int(PINService.lockoutRemaining.rounded(.up)))
            return
        }
        if PINService.isLockedOut {
            emitter.emitPINValidated(valid: false, lockoutSeconds: Int(PINService.lockoutRemaining.rounded(.up)))
            return
        }
        let valid = PINService.verify(pin)
        if valid, let appState {
            // Dispatch on the pending intent so the same PIN modal can
            // unlock either Admin shell or the inline edit layer.
            switch appState.pendingPinAction {
            case .admin: appState.enterEditorMode()
            case .edit:  appState.enterEditMode()
            }
        }
        emitter.emitPINValidated(valid: valid, lockoutSeconds: Int(PINService.lockoutRemaining.rounded(.up)))
        if let appState { emitter.emitStateUpdate(appState) }
    }

    // M11 fix: Validate PIN format before saving.
    private func handleSetPIN(_ payload: [String: Any]) {
        // First-run only (SEC-01): a PIN can never be replaced through the
        // bridge. The dispatcher already requires `needsPINSetup`; this is the
        // belt to that brace, checked against the stored PIN itself.
        guard !PINService.hasPIN() else {
            AppLogger.error("Bridge: setPIN rejected — a PIN already exists")
            return
        }
        guard let pin = payload["pin"] as? String,
              pin.count >= 4, pin.count <= 8,
              pin.allSatisfy({ $0.isNumber }) else {
            AppLogger.error("Bridge: setPIN rejected — invalid PIN format")
            return
        }
        let recovery = PINService.generateRecoveryPhrase()
        do {
            try PINService.savePin(pin, recoveryPhrase: recovery)
        } catch {
            AppLogger.error("Bridge: setPIN savePin failed: \(error.localizedDescription)")
            return
        }
        if let appState {
            appState.needsPINSetup = false
            emitter.emitStateUpdate(appState)
        }
    }

    private func handleRequestEditorMode() {
        guard let appState else { return }
        // Session continuation: if the parent is already in the edit
        // layer (PIN'd in), promote straight to Admin without re-PIN.
        if appState.isEditing {
            appState.enterEditorMode()
            emitter.emitIsEditingChanged(false)
            emitter.emitAppModeChanged(mode: .editor)
            return
        }
        appState.pendingPinAction = .admin
        appState.requestEditorMode()
        emitter.emitStateUpdate(appState)
    }

    // Inline edit layer entry. Same PIN-session continuation: if the
    // parent is already in Admin, drop them into edit layer (which
    // implies viewer mode) without re-PIN.
    private func handleRequestEditMode() {
        guard let appState else { return }
        if appState.appMode == .editor {
            appState.enterEditMode()
            emitter.emitAppModeChanged(mode: .viewer)
            emitter.emitIsEditingChanged(true)
            return
        }
        appState.pendingPinAction = .edit
        appState.showPINEntry = true
        emitter.emitStateUpdate(appState)
    }

    private func handleEndEditMode() {
        guard let appState else { return }
        forgetPickedFolder()
        appState.endEditMode()
        emitter.emitIsEditingChanged(false)
    }

    private func handleExitEditorMode() {
        guard let appState else { return }
        forgetPickedFolder()
        appState.exitEditorMode()
        emitter.emitAppModeChanged(mode: appState.appMode)
    }

    // MARK: - Channel CRUD

    /// The YouTube reference typed for a source channel: nil when empty,
    /// `.invalid` when it is not a real `UC…` id or a handle (a bare "UCLA…"
    /// handle without its "@" counts as invalid: it would be routed to a
    /// channel page that does not exist). Saying so now is kinder than a sync
    /// error later.
    private enum ChannelRefInput {
        case absent
        case valid(String)
        case invalid
    }

    private static func channelRef(from raw: String?) -> ChannelRefInput {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return .absent }
        return trimmed.isAcceptableTypedYouTubeChannelRef ? .valid(trimmed) : .invalid
    }

    private static let invalidChannelRefMessage =
        "That YouTube channel ID doesn't look right. Use the @handle or the UC… ID from the channel's address."

    // M11 fix: Validate displayName length (+ control characters, SEC-15).
    private func handleAddChannel(_ payload: [String: Any]) {
        guard let appState,
              let rawName     = payload["displayName"] as? String,
              let displayName = BridgeInputLimits.cleanName(rawName, maxLength: BridgeInputLimits.maxChannelNameLength),
              let typeStr     = payload["type"] as? String,
              let channelType = ChannelType(rawValue: typeStr) else {
            AppLogger.error("Bridge: addChannel rejected — invalid payload")
            return
        }

        let emoji = (payload["emoji"] as? String).flatMap(BridgeInputLimits.cleanEmoji).flatMap { $0.isEmpty ? nil : $0 }
        let ytId: String?
        switch Self.channelRef(from: payload["youtubeChannelId"] as? String) {
        case .absent:
            ytId = nil
        case .valid(let ref):
            ytId = ref
        case .invalid:
            // The channel is still created (the parent typed a name); only the
            // unusable reference is left out so no sync can start from it.
            ytId = nil
            emitter.emitToast(Self.invalidChannelRefMessage, kind: "warning")
        }
        // Folder name: slug of the display name, made unique across the
        // library so two channels never share (and never delete) each
        // other's files.
        let folderName = appState.library.uniqueFolderName(base: displayName.slugified())

        let channel = Channel(
            displayName: displayName,
            emoji: emoji,
            type: channelType,
            youtubeChannelId: ytId,
            folderName: folderName,
            sortOrder: (appState.channels.map { $0.sortOrder }.max() ?? -1) + 1
        )
        appState.addChannel(channel)
        emitter.emitChannelUpserted(channel)

        // A "source" channel exists to mirror a YouTube channel, so grab its
        // videos immediately instead of leaving an empty channel that needs a
        // separate, easily-missed manual Sync. syncChannel awaits the network
        // video-list fetch before inserting any rows, so the channel's own DB
        // insert (kicked off just above) always lands first — no FK race.
        // It also posts .channelSyncStateChanged, which drives the live
        // "Syncing…" indicator; we emit a full state update when it finishes.
        // Class B work: not started while the player is up (the panel covers
        // the UI, so this only trips on a stray message); the channel's next
        // sync picks it up.
        if channelType == .source, ytId != nil {
            if appState.downloadGate.isPlayerVisible {
                AppLogger.info("addChannel: first sync skipped — the player is open")
            } else {
                Task { [weak self] in
                    guard let self, let appState = self.appState else { return }
                    await appState.syncChannel(channel)
                    self.emitter.emitStateUpdate(appState)
                }
            }
        }
    }

    private func handleDeleteChannel(_ payload: [String: Any]) {
        guard let appState,
              let channelIdStr = payload["channelId"] as? String,
              let channelId    = UUID(uuidString: channelIdStr) else { return }
        appState.removeChannel(id: channelId)
        emitter.emitChannelRemoved(id: channelId)
        // Playlists / favorites may have lost members.
        emitter.emitStateUpdate(appState)
    }

    // M11 fix: Validate displayName length on update (+ control characters, SEC-15).
    private func handleUpdateChannel(_ payload: [String: Any]) {
        guard let appState,
              let idStr       = payload["id"] as? String,
              let channelId   = UUID(uuidString: idStr),
              var channel     = appState.channelById(channelId) else { return }

        if let rawName = payload["displayName"] as? String,
           let name = BridgeInputLimits.cleanName(rawName, maxLength: BridgeInputLimits.maxChannelNameLength) {
            channel.displayName = name
        }
        if let rawEmoji = payload["emoji"] as? String, let emoji = BridgeInputLimits.cleanEmoji(rawEmoji) {
            channel.emoji = emoji.isEmpty ? nil : emoji
        }
        if let rawRef = payload["youtubeChannelId"] as? String {
            switch Self.channelRef(from: rawRef) {
            case .absent:
                channel.youtubeChannelId = nil
            case .valid(let ref):
                channel.youtubeChannelId = ref
            case .invalid:
                // The WebUI re-sends the stored value on every edit: only a
                // CHANGED, unusable reference is worth a message.
                if rawRef.trimmingCharacters(in: .whitespacesAndNewlines) != channel.youtubeChannelId {
                    emitter.emitToast(Self.invalidChannelRefMessage, kind: "warning")
                }
            }
        }

        appState.updateChannel(channel)
        emitter.emitChannelUpserted(channel)
    }

    // MARK: - Video Management

    private func handleAddVideoURLs(_ payload: [String: Any]) {
        guard let appState,
              let channelIdStr = payload["channelId"] as? String,
              let channelId    = UUID(uuidString: channelIdStr),
              let urls         = payload["urls"] as? [String] else { return }
        // The channel may have been deleted (here or in another window) while
        // the parent was pasting: say so instead of dropping the paste.
        guard let channel = appState.channelById(channelId) else {
            AppLogger.info("addVideoURLs: channel \(channelIdStr) no longer exists")
            emitter.emitToast("That channel no longer exists, so the videos were not added.", kind: "warning")
            return
        }

        // M11 fix: Cap the number of URLs per request to prevent abuse, and
        // bound each URL (SEC-15). Anything that is not a plausible, clean URL
        // is skipped, exactly like a URL that is not a YouTube video.
        let cappedURLs = urls.prefix(BridgeInputLimits.maxURLsPerRequest)
        var addedVideos: [Video] = []
        // Video ids already in the channel, plus the ones accepted so far in
        // this request (duplicates inside one paste are added once).
        var knownIds = Set(appState.videosForChannel(channelId).map { $0.youtubeVideoId })
        var nextSortOrder = (appState.videosForChannel(channelId).map { $0.sortOrder }.max() ?? -1) + 1
        var rejectedByLimits = 0
        for raw in cappedURLs {
            guard let url = BridgeInputLimits.acceptableVideoURL(raw) else {
                rejectedByLimits += 1
                continue
            }
            guard let videoId = url.youtubeVideoId,
                  !videoId.isEmpty, knownIds.insert(videoId).inserted else { continue }
            addedVideos.append(Video(
                channelId: channelId,
                youtubeVideoId: videoId,
                title: "Video \(videoId)",
                downloadState: .queued,
                sortOrder: nextSortOrder
            ))
            nextSortOrder += 1
        }
        if rejectedByLimits > 0 || urls.count > cappedURLs.count {
            AppLogger.info("addVideoURLs: \(rejectedByLimits) of \(cappedURLs.count) pasted URL(s) rejected as unusable text (too long or control characters), \(urls.count - cappedURLs.count) over the per-request cap of \(BridgeInputLimits.maxURLsPerRequest)")
        }
        guard !addedVideos.isEmpty else { return }

        // ONE database transaction for the whole paste (it also lifts a
        // source-channel exclusion when a deleted video is added back by hand),
        // then ONE bulk enqueue. Whether anything starts is the gate's call.
        appState.library.addVideos(addedVideos)
        emitter.emitVideosUpserted(channelId: channelId, videos: addedVideos)
        let toEnqueue = addedVideos
        Task { [weak self] in
            await appState.downloadService.enqueue(videos: toEnqueue, channel: channel)
            self?.emitter.noteQueueActivity()
        }
    }

    private func handleDeleteVideo(_ payload: [String: Any]) {
        guard let appState,
              let videoIdStr = payload["videoId"] as? String,
              let videoId    = UUID(uuidString: videoIdStr) else { return }
        appState.removeVideo(id: videoId)
        emitter.emitVideoRemoved(id: videoId)
    }

    /// Retry goes through `retryDownload`, which clears the stale failed
    /// queue entry first. Calling `enqueue` directly (as this used to)
    /// was a no-op after a failure because the dead entry still matched
    /// the de-duplication check — the Retry button did nothing.
    private func handleRetryDownload(_ payload: [String: Any]) {
        guard let appState,
              let videoIdStr = payload["videoId"] as? String,
              let videoId    = UUID(uuidString: videoIdStr),
              let video      = appState.videoById(videoId),
              let channel    = appState.channelById(video.channelId) else { return }
        Task { [weak self] in
            guard let self, let appState = self.appState else { return }
            await appState.downloadService.retryDownload(video: video, channel: channel)
            if let updated = appState.videoById(videoId) {
                self.emitter.emitVideosUpserted(channelId: updated.channelId, videos: [updated])
            }
            self.emitter.noteQueueActivity()
        }
    }

    // MARK: - Settings

    /// Applies the editable settings. The download folder is deliberately
    /// NOT accepted here — changing it must go through the relocation
    /// flow (`chooseLibraryFolder` → `relocateLibrary`) so existing files
    /// are moved or adopted rather than orphaned.
    private func handleSaveSettings(_ payload: [String: Any]) {
        guard let appState else { return }
        if let mins = payload["editorAutoLockMinutes"] as? Int, (1...120).contains(mins) {
            appState.settings.editorAutoLockMinutes = mins
        }
        if let check = payload["checkDepsOnLaunch"] as? Bool {
            appState.settings.checkDepsOnLaunch = check
        }
        if let qualityRaw = payload["downloadQuality"] as? String,
           let quality = DownloadQuality(rawValue: qualityRaw) {
            appState.settings.downloadQuality = quality
        }
        if let fp = payload["downloadFolderPath"] as? String,
           let current = appState.settings.downloadFolderPath,
           LibraryPaths.normalize(fp) != LibraryPaths.normalize(current) {
            AppLogger.error("Bridge: saveSettings ignored downloadFolderPath change — use the relocation flow")
        }

        // Download schedule (PLAN §3.4): validated as a whole. A bad window
        // (out of range, or start == end) is ignored — BOTH minutes — and the
        // parent is told; the other settings in the same save still apply.
        let schedule = ScheduleSettingsValidator.validate(payload, current: appState.settings)
        schedule.apply(to: &appState.settings)

        SettingsService.save(appState.settings)
        // A schedule change takes effect immediately: raising or lowering the
        // window while downloads run pauses or resumes them through the gate.
        appState.downloadGate.configure(settings: appState.settings)
        emitter.emitSettingsUpdated(appState.settings)
        emitter.emitDownloadGateChanged(appState)
        if let message = schedule.toastMessage {
            emitter.emitToast(message, kind: "warning")
        }
        // Keep-awake follows the new setting within a second.
        emitter.noteQueueActivity()
    }

    // MARK: - Channel Sync

    private func handleSyncChannel(_ payload: [String: Any]) {
        guard let appState,
              let channelIdStr = payload["channelId"] as? String,
              let channelId    = UUID(uuidString: channelIdStr),
              let channel      = appState.channelById(channelId) else { return }
        // A manual check may run at any hour, but (class B) it never starts
        // while the player is up. The panel covers the UI, so this only trips
        // on a stray message.
        guard !appState.downloadGate.isPlayerVisible else {
            AppLogger.info("syncChannel: skipped — the player is open")
            emitter.emitToast("Checking for new videos will work once the video is closed.", kind: "info")
            return
        }
        Task { [weak self] in
            guard let self, let appState = self.appState else { return }
            await appState.syncChannel(channel)
            self.emitter.emitStateUpdate(appState)
        }
    }

    /// Settings status card: "Check for new videos now". ONE sequential sweep
    /// over every source channel (`autoSyncSourceChannels` already checks one
    /// channel at a time and postpones itself while a video is watched), never
    /// one listing per channel from JS. Like every class-B manual action it is
    /// refused while the player is up.
    private func handleSyncAllChannels() {
        guard let appState else { return }
        guard !appState.downloadGate.isPlayerVisible else {
            AppLogger.info("syncAllChannels: skipped — the player is open")
            emitter.emitToast("Checking for new videos will work once the video is closed.", kind: "info")
            return
        }
        // Inside the 2-minute grace after a video closed the sweep is
        // postponed (and replayed by `resumeDeferredWork`): say so.
        let postponed = appState.downloadGate.isWatching
        if postponed { emitter.emitToast(BridgeCopy.manualCheckPostponed, kind: "info") }
        let startedAt = appState.downloadGate.now
        let videosBefore = appState.library.allVideos.count
        Task { [weak self] in
            guard let self, let appState = self.appState else { return }
            await appState.autoSyncSourceChannels(reason: "manual", skipSyncedWithin: 0)
            self.emitter.emitStateUpdate(appState)
            // Postponed, interrupted by a video, or another sweep still
            // running: no verdict yet.
            guard !postponed, !appState.downloadGate.isWatching, appState.syncingChannelIds.isEmpty else { return }
            // The sweep can outlast the grown-up's Admin session: the verdict
            // talks about downloads, so a child must never see it.
            guard appState.isAdminSession else { return }
            let found = max(0, appState.library.allVideos.count - videosBefore)
            let toast = BridgeCopy.manualCheckToast(channels: appState.channels, startedAt: startedAt, newVideos: found)
            self.emitter.emitToast(toast.message, kind: toast.kind)
        }
    }

    // MARK: - Banner Upload

    private func handleUploadChannelBanner(_ payload: [String: Any]) {
        guard let appState,
              let channelIdStr = payload["channelId"] as? String,
              let channelId    = UUID(uuidString: channelIdStr),
              let channel      = appState.channelById(channelId),
              let rootFolder   = appState.settings.downloadFolderPath,
              !rootFolder.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.jpeg, .png, .gif, .bmp, .tiff]
        panel.prompt = "Choose Banner Image"
        panel.message = "Select an image to use as the channel banner."

        panel.begin { [weak self] response in
            guard response == .OK, let sourceURL = panel.url else { return }
            Task { @MainActor [weak self] in
                guard let self, let appState = self.appState else { return }

                let destDir  = channel.folderPath(rootFolder: rootFolder)
                let destPath = (destDir as NSString).appendingPathComponent("banner.jpg")

                do {
                    try FileManager.default.createDirectory(
                        atPath: destDir, withIntermediateDirectories: true
                    )
                    if FileManager.default.fileExists(atPath: destPath) {
                        try FileManager.default.removeItem(atPath: destPath)
                    }
                    try FileManager.default.copyItem(
                        at: sourceURL,
                        to: URL(fileURLWithPath: destPath)
                    )

                    // Update in-memory state
                    if let idx = appState.channels.firstIndex(where: { $0.id == channelId }) {
                        appState.channels[idx].bannerPath = destPath
                    }

                    // Persist to DB
                    try await DatabaseService.shared.updateChannelBanner(
                        id: channelId, bannerPath: destPath
                    )

                    self.emitter.emitStateUpdate(appState)
                    AppLogger.info("Banner uploaded for channel \(channel.displayName)")
                } catch {
                    AppLogger.error("Banner upload failed: \(error.localizedDescription)")
                    self.emitter.emitToast("Banner upload failed: \(error.localizedDescription)", kind: "error")
                }
            }
        }
    }

    // MARK: - Dependencies

    private func handleCheckDependencies() {
        guard let appState else { return }
        // Cheap, but it still launches a few processes: not while the player is up.
        guard !appState.downloadGate.isPlayerVisible else {
            AppLogger.info("checkDependencies: skipped — the player is open")
            return
        }
        Task { [weak self] in
            guard let self, let appState = self.appState else { return }
            await appState.dependencyService.checkAll()
            // Stores the status AND tells the gate: missing tools pause
            // downloads, found tools lift that pause.
            appState.applyDependencyStatus(appState.dependencyService.status, checked: true)
            await appState.downloadService.resolveToolPaths()
            self.emitter.emitStateUpdate(appState)
        }
    }

    // MARK: - Profiles

    private func handleSetActiveProfile(_ payload: [String: Any]) {
        guard let appState else { return }
        // payload.profileId is either a UUID string or null (clear).
        if let raw = payload["profileId"] as? String, let id = UUID(uuidString: raw),
           appState.profiles.contains(where: { $0.id == id }) {
            appState.activeProfileId = id
        } else {
            appState.activeProfileId = nil
        }
        emitter.emitActiveProfileChanged(activeProfileId: appState.activeProfileId)
    }

    private func handleAddProfile(_ payload: [String: Any]) {
        guard let appState,
              let rawName = payload["name"] as? String,
              let name = BridgeInputLimits.cleanName(rawName, maxLength: BridgeInputLimits.maxProfileNameLength) else {
            AppLogger.error("Bridge: addProfile rejected — invalid name")
            return
        }
        // Optional decorations: a value that fails validation is simply not applied.
        let emoji = (payload["emoji"] as? String).flatMap(BridgeInputLimits.cleanEmoji).flatMap { $0.isEmpty ? nil : $0 }
        let icon  = (payload["icon"]  as? String)
            .flatMap { BridgeInputLimits.cleanToken($0, maxLength: BridgeInputLimits.maxIconLength) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let color = (payload["color"] as? String)
            .flatMap { BridgeInputLimits.cleanToken($0, maxLength: BridgeInputLimits.maxColorLength) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let channelIds: [UUID]
        if let rawIds = payload["channelIds"] as? [String] {
            guard let parsed = BridgeInputLimits.uuidList(rawIds) else {
                AppLogger.error("Bridge: addProfile rejected — too many channel ids")
                return
            }
            channelIds = parsed
        } else {
            channelIds = []
        }
        let profile = Profile(
            name: name,
            emoji: emoji,
            icon: icon,
            color: color,
            sortOrder: (appState.profiles.map { $0.sortOrder }.max() ?? -1) + 1
        )
        appState.addProfile(profile)
        if !channelIds.isEmpty {
            appState.setProfileChannels(profileId: profile.id, channelIds: channelIds)
        }
        emitter.emitProfileUpserted(profile)
        if !channelIds.isEmpty {
            emitter.emitProfileChannelsUpdated(
                profileId: profile.id,
                channelIds: Array(appState.profileChannels[profile.id] ?? [])
            )
        }
        // Profile creation also seeds an "Up Next" playlist.
        if let upNext = appState.playlists.first(where: { $0.profileId == profile.id && $0.isSystem }) {
            emitter.emitPlaylistUpserted(upNext)
            emitter.emitActivePlaylistChanged(profileId: profile.id, activePlaylistId: upNext.id)
        }
    }

    private func handleUpdateProfile(_ payload: [String: Any]) {
        guard let appState,
              let raw = payload["id"] as? String,
              let id = UUID(uuidString: raw),
              var profile = appState.profiles.first(where: { $0.id == id }) else { return }

        if let rawName = payload["name"] as? String,
           let name = BridgeInputLimits.cleanName(rawName, maxLength: BridgeInputLimits.maxProfileNameLength) {
            profile.name = name
        }
        if let rawEmoji = payload["emoji"] as? String, let emoji = BridgeInputLimits.cleanEmoji(rawEmoji) {
            profile.emoji = emoji.isEmpty ? nil : emoji
        }
        // Use NSNull / explicit empty string as "clear" semantics from JS:
        // present-and-empty → nil, present-and-nonempty → set, absent → unchanged.
        if let rawIcon = payload["icon"] as? String,
           let icon = BridgeInputLimits.cleanToken(rawIcon, maxLength: BridgeInputLimits.maxIconLength) {
            profile.icon = icon.isEmpty ? nil : icon
        }
        if let rawColor = payload["color"] as? String,
           let color = BridgeInputLimits.cleanToken(rawColor, maxLength: BridgeInputLimits.maxColorLength) {
            profile.color = color.isEmpty ? nil : color
        }
        appState.updateProfile(profile)
        emitter.emitProfileUpserted(profile)
    }

    private func handleDeleteProfile(_ payload: [String: Any]) {
        guard let appState,
              let raw = payload["profileId"] as? String,
              let id = UUID(uuidString: raw) else { return }
        let wasActive = appState.activeProfileId == id
        appState.removeProfile(id: id)
        emitter.emitProfileRemoved(id: id)
        if wasActive {
            emitter.emitActiveProfileChanged(activeProfileId: nil)
        }
        // Owned playlists went with it.
        emitter.emitStateUpdate(appState)
    }

    private func handleSetProfileChannels(_ payload: [String: Any]) {
        guard let appState,
              let raw = payload["profileId"] as? String,
              let id = UUID(uuidString: raw),
              let rawIds = payload["channelIds"] as? [String],
              let channelIds = BridgeInputLimits.uuidList(rawIds) else { return }
        appState.setProfileChannels(profileId: id, channelIds: channelIds)
        // Echo back the cleaned list (unknown/duplicate ids dropped) in the
        // order the UI sent so drag-reorder stays exact.
        let accepted = appState.profileChannels[id] ?? []
        var seen = Set<UUID>()
        let ordered = channelIds.filter { accepted.contains($0) && seen.insert($0).inserted }
        emitter.emitProfileChannelsUpdated(profileId: id, channelIds: ordered)
    }
}
