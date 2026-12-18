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
        // Viewer-safe.
        case .getState, .playVideo, .stopPlayer,
             .validatePIN, .dismissPINEntry, .requestEditorMode, .exitEditorMode,
             .requestEditMode, .endEditMode,
             .setActiveProfile, .toggleFavorite, .setAutoPlaybackMode,
             .createPlaylist, .renamePlaylist, .deletePlaylist, .setActivePlaylist,
             .addToPlaylist, .removeFromPlaylist, .reorderPlaylist, .clearPlaylist,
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
             .syncChannel, .uploadChannelBanner,
             .addProfile, .updateProfile, .deleteProfile, .setProfileChannels,
             .toggleChannelHidden,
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
    ///   result, so no arbitrary path can be supplied. Defaults to false so
    ///   existing four-argument call sites keep the strict table.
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
}
