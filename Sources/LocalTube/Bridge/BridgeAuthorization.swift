import Foundation

// MARK: - Bridge authorization (security SEC-01, PLAN D14)
//
// The WebUI is not a trust boundary: nothing in the Swift bridge used to check
// who was asking, so any script able to post a message could delete channels,
// rewrite settings or reset the PIN. This pure policy table is enforced at
// the single dispatch point in `LocalTubeBridge.userContentController`
// before any handler runs.
//
// Admin means `appState.appMode == .editor || appState.isEditing` (the PIN-
// gated editor session or the inline edit layer). The switch below has no
// `default:` on purpose: adding a `BridgeMessageType` case without deciding
// its access level is a compile error.

enum BridgeAuthorization {

    enum Access: Sendable, Equatable {
        /// Viewer-safe: navigation, playback, per-profile kid features, and
        /// the authentication messages themselves.
        case anyone
        /// Mutates the library, settings, files, dependencies or updates.
        case admin
        /// Only during first-run setup (or, for the folder picker, admin).
        case setupOnly
    }

    static func access(for type: BridgeMessageType) -> Access {
        switch type {
        // Viewer-safe. The playlist/queue mutations are NOT here: the WebUI
        // only sends them from the PIN-gated edit layer (QueueTray, Channel),
        // and `isEditing` counts as admin, so a viewer cannot wipe "Up Next".
        case .getState, .playVideo, .stopPlayer,
             .validatePIN, .dismissPINEntry, .requestEditorMode, .exitEditorMode,
             .requestEditMode, .endEditMode,
             .setActiveProfile, .toggleFavorite, .setAutoPlaybackMode,
             .recheckLibraryFolder:
            return .anyone

        // First-run only: the PIN may be set only while none exists, and the
        // folder picker is part of onboarding (admins may use it too).
        case .setPIN, .openFolderPicker:
            return .setupOnly

        // Everything that mutates the library, settings, files, dependencies
        // or updates.
        case .addChannel, .deleteChannel, .updateChannel,
             .addVideoURLs, .deleteVideo, .retryDownload,
             .saveSettings, .checkDependencies,
             .syncChannel, .syncAllChannels, .uploadChannelBanner,
             .addProfile, .updateProfile, .deleteProfile, .setProfileChannels,
             .toggleChannelHidden,
             .createPlaylist, .renamePlaylist, .deletePlaylist, .setActivePlaylist,
             .addToPlaylist, .removeFromPlaylist, .reorderPlaylist, .clearPlaylist,
             .chooseLibraryFolder, .relocateLibrary, .verifyLibrary,
             .revealLibraryFolder, .retryFailedDownloads, .checkForUpdates:
            return .admin
        }
    }

    /// Whether the bridge may dispatch `type` right now.
    ///
    /// - `isAdmin`: `appMode == .editor || isEditing`.
    /// - `needsPINSetup`: no PIN exists yet (`setPIN` is refused otherwise,
    ///   so a PIN can never be replaced unauthenticated).
    /// - `isOnboarding`: no library folder chosen yet.
    /// - `libraryUnavailable`: the configured library folder cannot be
    ///   reached. The "Library folder not found" screen replaces the whole UI
    ///   (no PIN prompt is reachable), yet its "Locate Library..." button must
    ///   keep working: it sends `chooseLibraryFolder`, then `relocateLibrary`
    ///   with the picked folder. Those two are therefore allowed in that
    ///   state; the bridge still binds `relocateLibrary` to the native picker
    ///   result, so no arbitrary path can be supplied, and the handler limits
    ///   which modes an unauthenticated caller may run
    ///   (`isRelocationModeAllowed`). Defaults to false so existing
    ///   four-argument call sites keep the strict table.
    static func isAllowed(_ type: BridgeMessageType,
                          isAdmin: Bool,
                          needsPINSetup: Bool,
                          isOnboarding: Bool,
                          libraryUnavailable: Bool = false) -> Bool {
        switch access(for: type) {
        case .anyone:
            return true
        case .admin:
            if isAdmin { return true }
            if libraryUnavailable && (type == .chooseLibraryFolder || type == .relocateLibrary) { return true }
            return false
        case .setupOnly:
            if type == .setPIN { return needsPINSetup }     // never once a PIN exists
            return isOnboarding || isAdmin                  // openFolderPicker
        }
    }

    // MARK: Denied messages still get an answer (BA-3, RB-2)

    /// What the bridge sends back when the dispatcher denies a message, so a
    /// WebUI flow that waits for a reply (a modal in its busy state, a form)
    /// is never left spinning. The table has no `default:` on purpose: a new
    /// message type must decide how a denial is answered.
    enum DenialReply: Equatable, Sendable {
        /// Nothing waits for an answer: the "Ask a grown-up" toast is enough.
        case toastOnly
        /// `chooseLibraryFolder`: answer `libraryFolderPicked {cancelled}`.
        case folderPickCancelled
        /// `relocateLibrary`: answer `libraryRelocated {ok: false}`; that closes
        /// the modal and raises the error toast itself (no second toast).
        case relocationRefused
        /// `saveSettings`: toast plus `settingsUpdated` with the real settings,
        /// so the form drops the edits that were not saved.
        case settingsResync
        /// `setPIN` / `openFolderPicker`: toast plus a fresh `stateUpdate`, so
        /// a stale first-run screen sees the real state.
        case stateResync
    }

    static func denialReply(for type: BridgeMessageType) -> DenialReply {
        switch type {
        case .chooseLibraryFolder:
            return .folderPickCancelled
        case .relocateLibrary:
            return .relocationRefused
        case .saveSettings:
            return .settingsResync
        case .setPIN, .openFolderPicker:
            return .stateResync
        case .getState, .playVideo, .stopPlayer,
             .validatePIN, .dismissPINEntry, .requestEditorMode, .exitEditorMode,
             .requestEditMode, .endEditMode,
             .setActiveProfile, .toggleFavorite, .setAutoPlaybackMode,
             .recheckLibraryFolder,
             .addChannel, .deleteChannel, .updateChannel,
             .addVideoURLs, .deleteVideo, .retryDownload,
             .checkDependencies, .syncChannel, .syncAllChannels, .uploadChannelBanner,
             .addProfile, .updateProfile, .deleteProfile, .setProfileChannels,
             .toggleChannelHidden,
             .createPlaylist, .renamePlaylist, .deletePlaylist, .setActivePlaylist,
             .addToPlaylist, .removeFromPlaylist, .reorderPlaylist, .clearPlaylist,
             .verifyLibrary, .revealLibraryFolder, .retryFailedDownloads, .checkForUpdates:
            return .toastOnly
        }
    }

    // MARK: Library-unavailable recovery is limited (BA-2)

    /// Which relocation modes the caller may run. An admin session may run any
    /// of them. Without one (the "Library folder not found" screen, where no
    /// PIN prompt is reachable) only the safe recoveries are allowed:
    /// `adopt` re-points the library at channel folders that are already in
    /// the picked folder, and `switch` is fine for a library with no videos
    /// (nothing can be orphaned). `move`, and a `switch` over existing
    /// videos, re-point or rewrite the whole library and need the PIN.
    static func isRelocationModeAllowed(_ mode: LibraryRelocationMode,
                                        isAdmin: Bool,
                                        libraryHasVideos: Bool) -> Bool {
        if isAdmin { return true }
        switch mode {
        case .adopt:      return true
        case .switchOnly: return !libraryHasVideos
        case .move:       return false
        }
    }

    /// How long a native folder pick stays usable for `relocateLibrary`
    /// (monotonic seconds). A pick abandoned in a cancelled modal must not
    /// authorise a relocation much later.
    static let pickFreshnessSeconds: TimeInterval = 10 * 60

    /// True when a pick recorded at `pickedAt` may still be used at `now`.
    /// Both are `ProcessInfo.systemUptime` values; no pick, or a timeline that
    /// went backwards, is stale (the user simply chooses the folder again).
    static func isPickFresh(pickedAt: TimeInterval?, now: TimeInterval) -> Bool {
        guard let pickedAt, now >= pickedAt else { return false }
        return now - pickedAt <= pickFreshnessSeconds
    }
}
