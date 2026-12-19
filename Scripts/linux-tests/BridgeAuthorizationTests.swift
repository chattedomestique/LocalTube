import Foundation

func runBridgeAuthorizationTests() {
    typealias T = BridgeMessageType
    func allowed(_ t: T, admin: Bool = false, pinSetup: Bool = false, onboarding: Bool = false, libUnavailable: Bool = false) -> Bool {
        BridgeAuthorization.isAllowed(t, isAdmin: admin, needsPINSetup: pinSetup, isOnboarding: onboarding, libraryUnavailable: libUnavailable)
    }

    // Every message type, with its expected access level (security R1 table).
    // BA-7: the playlist/queue mutations are admin (PIN-gated edit layer);
    // a viewer sends none of them.
    let anyone: [T] = [.getState, .playVideo, .stopPlayer, .validatePIN, .dismissPINEntry, .requestEditorMode, .exitEditorMode,
                       .requestEditMode, .endEditMode, .setActiveProfile, .toggleFavorite, .setAutoPlaybackMode,
                       .recheckLibraryFolder]
    let setupOnly: [T] = [.setPIN, .openFolderPicker]
    let admin: [T] = [.addChannel, .deleteChannel, .updateChannel, .addVideoURLs, .deleteVideo, .retryDownload, .saveSettings,
                      .checkDependencies, .syncChannel, .syncAllChannels, .uploadChannelBanner, .addProfile, .updateProfile, .deleteProfile,
                      .setProfileChannels, .toggleChannelHidden, .chooseLibraryFolder, .relocateLibrary, .verifyLibrary,
                      .revealLibraryFolder, .retryFailedDownloads, .checkForUpdates,
                      .createPlaylist, .renamePlaylist, .deletePlaylist, .setActivePlaylist, .addToPlaylist,
                      .removeFromPlaylist, .reorderPlaylist, .clearPlaylist]

    suite("BridgeAuthorization: table is complete and disjoint")
    let listed = anyone + setupOnly + admin
    checkEqual(listed.count, 13 + 2 + 30)
    checkEqual(Set(listed.map(\.rawValue)).count, listed.count, "no message listed twice")
    // The enum has 45 cases today; if a case is added this list is stale and
    // the switch in BridgeAuthorization already fails to compile.
    checkEqual(listed.count, 45, "all BridgeMessageType cases are covered by the table")
    for t in anyone { checkEqual(BridgeAuthorization.access(for: t), .anyone, t.rawValue) }
    for t in setupOnly { checkEqual(BridgeAuthorization.access(for: t), .setupOnly, t.rawValue) }
    for t in admin { checkEqual(BridgeAuthorization.access(for: t), .admin, t.rawValue) }

    suite("BridgeAuthorization: viewer")
    for t in anyone { check(allowed(t), "viewer may \(t.rawValue)") }
    for t in admin { check(!allowed(t), "viewer may NOT \(t.rawValue)") }
    check(!allowed(.deleteChannel) && !allowed(.saveSettings) && !allowed(.relocateLibrary), "headline destructive messages denied")
    check(!allowed(.setPIN), "setPIN denied once a PIN exists")
    check(!allowed(.openFolderPicker), "viewer cannot open the folder picker")
    check(allowed(.playVideo) && allowed(.toggleFavorite) && allowed(.setActiveProfile))

    suite("BridgeAuthorization: admin (PIN editor session or inline edit layer)")
    for t in anyone + admin { check(allowed(t, admin: true), "admin may \(t.rawValue)") }
    check(allowed(.openFolderPicker, admin: true), "admin may open the folder picker")
    check(!allowed(.setPIN, admin: true), "even an admin cannot reset the PIN unauthenticated")

    suite("BridgeAuthorization: first-run setup")
    check(allowed(.setPIN, pinSetup: true), "setPIN while no PIN exists")
    check(allowed(.setPIN, admin: true, pinSetup: true))
    check(allowed(.openFolderPicker, onboarding: true), "onboarding may pick the library folder")
    check(!allowed(.setPIN, onboarding: true), "onboarding alone does not allow setPIN")
    check(!allowed(.openFolderPicker, pinSetup: true), "PIN setup alone does not allow the folder picker")
    for t in admin { check(!allowed(t, pinSetup: true, onboarding: true), "setup does not grant \(t.rawValue)") }
    for t in anyone { check(allowed(t, pinSetup: true, onboarding: true), "setup may still \(t.rawValue)") }

    suite("BridgeAuthorization: library-unavailable recovery (deviation from security R1)")
    check(allowed(.chooseLibraryFolder, libUnavailable: true), "Locate Library... works with no admin session")
    check(allowed(.relocateLibrary, libUnavailable: true))
    check(!allowed(.chooseLibraryFolder), "...but not otherwise")
    check(!allowed(.relocateLibrary))
    for t in admin where t != .chooseLibraryFolder && t != .relocateLibrary {
        check(!allowed(t, libUnavailable: true), "recovery does not unlock \(t.rawValue)")
    }
    check(!allowed(.setPIN, libUnavailable: true) && !allowed(.openFolderPicker, libUnavailable: true))
    // Four-argument form (as in the security snippet) keeps compiling and stays strict.
    check(!BridgeAuthorization.isAllowed(.deleteChannel, isAdmin: false, needsPINSetup: false, isOnboarding: false))
    check(BridgeAuthorization.isAllowed(.deleteChannel, isAdmin: true, needsPINSetup: false, isOnboarding: false))

    suite("BridgeAuthorization: raw type names decode")
    for t in listed { check(BridgeMessageType(rawValue: t.rawValue) == t, t.rawValue) }
    check(BridgeMessageType(rawValue: "notAMessage") == nil)
}
