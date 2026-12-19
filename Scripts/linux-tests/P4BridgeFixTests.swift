import Foundation

// Phase-4 fixes for the bridge, player supervision and event emitter (work
// package P4). Everything here is pure logic that the macOS-only files call:
// BridgeAuthorization (denial replies, relocation modes, pick freshness),
// BridgeCopy (child-safe wording), BridgeInputLimits.optionalUUID,
// PlaybackSuppression (end-of-playback nil, pass-through replies, overflow),
// PlayerSupervision (ResumeSavePolicy, StallEvidence) and the channel-ref rule.

private let p4AllMessageTypeNames: [String] = [
    "getState", "playVideo", "stopPlayer", "openFolderPicker", "validatePIN", "setPIN",
    "requestEditorMode", "exitEditorMode", "addChannel", "deleteChannel", "updateChannel",
    "addVideoURLs", "deleteVideo", "retryDownload", "saveSettings", "checkDependencies",
    "syncChannel", "syncAllChannels", "uploadChannelBanner", "setActiveProfile", "addProfile", "updateProfile",
    "deleteProfile", "setProfileChannels", "dismissPINEntry", "toggleFavorite",
    "requestEditMode", "endEditMode", "toggleChannelHidden", "createPlaylist", "renamePlaylist",
    "deletePlaylist", "setActivePlaylist", "addToPlaylist", "removeFromPlaylist",
    "reorderPlaylist", "clearPlaylist", "setAutoPlaybackMode", "chooseLibraryFolder",
    "relocateLibrary", "verifyLibrary", "revealLibraryFolder", "recheckLibraryFolder",
    "retryFailedDownloads", "checkForUpdates",
]

private let p4PlaylistMessages: [BridgeMessageType] = [
    .createPlaylist, .renamePlaylist, .deletePlaylist, .setActivePlaylist,
    .addToPlaylist, .removeFromPlaylist, .reorderPlaylist, .clearPlaylist,
]

func runP4BridgeFixTests() {
    typealias T = BridgeMessageType
    let types: [T] = p4AllMessageTypeNames.compactMap { T(rawValue: $0) }

    // MARK: BA-3 / RB-2 — every denied message is answered

    suite("P4 BA-3: the denial reply table covers every message type")
    checkEqual(types.count, p4AllMessageTypeNames.count, "every name is a BridgeMessageType")
    checkEqual(Set(types.map(\.rawValue)).count, 45, "all 45 message types are listed")
    // The two replies a WebUI flow actually waits on.
    checkEqual(BridgeAuthorization.denialReply(for: .relocateLibrary), .relocationRefused)
    checkEqual(BridgeAuthorization.denialReply(for: .chooseLibraryFolder), .folderPickCancelled)
    // Optimistic forms / stale first-run screens are resynchronised.
    checkEqual(BridgeAuthorization.denialReply(for: .saveSettings), .settingsResync)
    checkEqual(BridgeAuthorization.denialReply(for: .setPIN), .stateResync)
    checkEqual(BridgeAuthorization.denialReply(for: .openFolderPicker), .stateResync)
    // Everything else that can be denied has nothing waiting: the toast is the answer.
    let special: Set<T> = [.relocateLibrary, .chooseLibraryFolder, .saveSettings, .setPIN, .openFolderPicker]
    for t in types where !special.contains(t) {
        checkEqual(BridgeAuthorization.denialReply(for: t), .toastOnly, t.rawValue)
    }
    // A viewer really is denied the messages that have a special reply.
    for t in special {
        check(!BridgeAuthorization.isAllowed(t, isAdmin: false, needsPINSetup: false, isOnboarding: false),
              "\(t.rawValue) is denied for a viewer, so the reply matters")
    }
    checkEqual(BridgeCopy.deniedMessage, "Ask a grown-up to do that.")

    // MARK: BA-7 — playlist mutations are admin-only

    suite("P4 BA-7: playlist and queue mutations need the edit layer")
    for t in p4PlaylistMessages {
        checkEqual(BridgeAuthorization.access(for: t), .admin, t.rawValue)
        check(!BridgeAuthorization.isAllowed(t, isAdmin: false, needsPINSetup: false, isOnboarding: false),
              "viewer may NOT \(t.rawValue)")
        check(BridgeAuthorization.isAllowed(t, isAdmin: true, needsPINSetup: false, isOnboarding: false),
              "edit layer / editor may \(t.rawValue)")
    }
    // The kid-reachable messages stay open: playback and the autoplay button.
    for t in [T.playVideo, .stopPlayer, .setAutoPlaybackMode, .toggleFavorite, .setActiveProfile] {
        check(BridgeAuthorization.isAllowed(t, isAdmin: false, needsPINSetup: false, isOnboarding: false), t.rawValue)
    }

    // MARK: BA-2 — library-unavailable recovery is limited

    suite("P4 BA-2: no admin session may only run the safe relocation modes")
    for mode in [LibraryRelocationMode.move, .adopt, .switchOnly] {
        for hasVideos in [true, false] {
            check(BridgeAuthorization.isRelocationModeAllowed(mode, isAdmin: true, libraryHasVideos: hasVideos),
                  "admin may \(mode.rawValue) (library has videos: \(hasVideos))")
        }
    }
    check(BridgeAuthorization.isRelocationModeAllowed(.adopt, isAdmin: false, libraryHasVideos: true),
          "adopt re-points at files already there")
    check(!BridgeAuthorization.isRelocationModeAllowed(.move, isAdmin: false, libraryHasVideos: true))
    check(!BridgeAuthorization.isRelocationModeAllowed(.move, isAdmin: false, libraryHasVideos: false),
          "move never runs without the PIN")
    check(!BridgeAuthorization.isRelocationModeAllowed(.switchOnly, isAdmin: false, libraryHasVideos: true),
          "switch would re-point new downloads and orphan the videos")
    check(BridgeAuthorization.isRelocationModeAllowed(.switchOnly, isAdmin: false, libraryHasVideos: false),
          "an empty library has nothing to orphan, so first-run recovery still works")

    suite("P4 BA-2: a folder pick expires")
    check(BridgeAuthorization.isPickFresh(pickedAt: 1_000, now: 1_000))
    check(BridgeAuthorization.isPickFresh(pickedAt: 1_000, now: 1_000 + BridgeAuthorization.pickFreshnessSeconds))
    check(!BridgeAuthorization.isPickFresh(pickedAt: 1_000, now: 1_000 + BridgeAuthorization.pickFreshnessSeconds + 1))
    check(!BridgeAuthorization.isPickFresh(pickedAt: nil, now: 5), "no pick, no authority")
    check(!BridgeAuthorization.isPickFresh(pickedAt: 2_000, now: 1_999), "a timeline that went backwards is stale")
    // The relocation modes and the unavailable-library exception are unchanged.
    check(BridgeAuthorization.isAllowed(.relocateLibrary, isAdmin: false, needsPINSetup: false,
                                        isOnboarding: false, libraryUnavailable: true))
    check(!BridgeAuthorization.isAllowed(.relocateLibrary, isAdmin: false, needsPINSetup: false,
                                         isOnboarding: false, libraryUnavailable: false))

    // MARK: RB-3 / BA-8 / WU-8 — a child never sees download or queue wording

    suite("P4 RB-3: missing-file toast is neutral for a viewer")
    let forbidden = ["download", "queue", "library", "folder", "drive", "volume", "re-queued", "missing"]
    let viewer = BridgeCopy.missingFileToast(title: "Bluey: Camping", isAdmin: false)
    checkEqual(viewer.message, "That video isn't available right now.")
    checkEqual(viewer.kind, "info", "not a warning for a child")
    for word in forbidden {
        check(!viewer.message.lowercased().contains(word), "viewer toast must not say \"\(word)\"")
    }
    check(!viewer.message.contains("Bluey"), "not even the title: nothing machine-made")
    checkEqual(BridgeCopy.videoUnavailableForViewer, viewer.message)
    let adminToast = BridgeCopy.missingFileToast(title: "Bluey: Camping", isAdmin: true)
    check(adminToast.message.contains("Bluey: Camping") && adminToast.message.contains("re-queued"),
          "a parent gets the detail they can act on")
    checkEqual(adminToast.kind, "warning")

    // MARK: RB-5 — the refusal says what is true

    suite("P4 RB-5: relocation refusal wording follows the cause")
    let open = BridgeCopy.relocationRefusedWhileWatching(playerVisible: true)
    let grace = BridgeCopy.relocationRefusedWhileWatching(playerVisible: false)
    check(open.contains("Close the video first"))
    check(!grace.contains("Close the video first"), "the video is already closed")
    check(grace.lowercased().contains("try again"), "tells the parent what to do")
    check(open != grace)

    // MARK: RB-6 — a malformed optional id must not widen the scope

    suite("P4 RB-6: optionalUUID separates absent from invalid")
    let id = UUID()
    checkEqual(BridgeInputLimits.optionalUUID(nil), .absent)
    checkEqual(BridgeInputLimits.optionalUUID(NSNull()), .absent)
    checkEqual(BridgeInputLimits.optionalUUID(id.uuidString), .valid(id))
    checkEqual(BridgeInputLimits.optionalUUID(id.uuidString.lowercased()), .valid(id))
    checkEqual(BridgeInputLimits.optionalUUID("not-a-uuid"), .invalid)
    checkEqual(BridgeInputLimits.optionalUUID(""), .invalid, "an empty string is not 'all channels'")
    checkEqual(BridgeInputLimits.optionalUUID(42), .invalid)
    checkEqual(BridgeInputLimits.optionalUUID([id.uuidString]), .invalid)
    // The limits themselves are untouched (the WebUI mirrors the URL length).
    checkEqual(BridgeInputLimits.maxURLLength, 300)
    checkEqual(BridgeInputLimits.maxURLsPerRequest, 50)

    // MARK: RB-8 — a bare UC/HC handle is not a channel id

    suite("P4 RB-8: a typed bare handle starting with UC/HC needs its @")
    let realId = "UCuAXFkgsw1L7xaCfnd5JJOw"   // UC + 22
    check(realId.isAcceptableTypedYouTubeChannelRef, "a real 24-character channel id")
    check(String.isYouTubeChannelId(realId))
    check(("HC" + String(repeating: "a", count: 22)).isAcceptableTypedYouTubeChannelRef, "HC ids likewise")
    check(("UC-" + String(repeating: "_", count: 21)).isAcceptableTypedYouTubeChannelRef, "- and _ are id characters")
    for handle in ["UCLAathletics", "HCgames", "UCLA", "UC1", "UCuAXFkgsw1L7xaCfnd5JJO", "UCuAXFkgsw1L7xaCfnd5JJOwX"] {
        check(!handle.isAcceptableTypedYouTubeChannelRef, "\(handle) would be routed to /channel/ and cannot sync")
    }
    check(!("UC" + String(repeating: "a", count: 21) + ".").isAcceptableTypedYouTubeChannelRef, "24 characters but a dot: not an id")
    check(!String.isYouTubeChannelId("UC" + String(repeating: "a", count: 21) + "."))
    for handle in ["@UCLAathletics", "@HCgames", "@UCLA", "ucla", "hcgames", "Ucla", "uCLAathletics", "UbuntuTV", "H2Cgames",
                   "veritasium", "@veritasium", "@Some.Handle_1-2"] {
        check(handle.isAcceptableTypedYouTubeChannelRef, "\(handle) is a handle and stays acceptable")
    }
    // The shared sync-time check (YtDlpArguments) is deliberately unchanged:
    // channels stored before this fix keep working exactly as they did.
    check("HCabcdef".isValidYouTubeChannelRef && "UCLAathletics".isValidYouTubeChannelRef)
    // Everything the strict check accepts is also valid for the sync-time check
    // (it only ever removes candidates), and obvious garbage stays refused.
    for ref in ["UCuAXFkgsw1L7xaCfnd5JJOw", "@veritasium", "veritasium", "ucla"] {
        check(ref.isValidYouTubeChannelRef, ref)
    }
    for bad in ["", "@", "--exec", "UCx/../playlist?list=1", "a b c", "https://www.youtube.com/@x"] {
        check(!bad.isAcceptableTypedYouTubeChannelRef, "refused: \(bad.debugDescription)")
    }

    // MARK: RE-3 — the page is told playback ended, exactly once

    suite("P4 RE-3: reconcile-detected end asks for exactly one nowPlayingChanged(nil)")
    do {
        let v = UUID()
        // The player's own closing event: it already went out, nothing more to send.
        var normal = PlaybackSuppression()
        normal.playbackStarted(videoId: v)
        check(normal.pageShowsNowPlaying)
        normal.playbackEnded()
        check(!normal.pageShowsNowPlaying)
        checkEqual(normal.takeEndOfPlayback()?.sendNowPlayingEnd, false, "no duplicate nil")

        // The independent signal noticed first: the emitter must send the nil.
        var missed = PlaybackSuppression()
        missed.playbackStarted(videoId: v)
        _ = missed.admit(event: "stateUpdate")
        check(missed.pageShowsNowPlaying)
        check(missed.reconcile(playerVisible: false))
        check(missed.pageShowsNowPlaying, "the page has not been told yet")
        let end = missed.takeEndOfPlayback()
        checkEqual(end?.sendNowPlayingEnd, true)
        checkEqual(end?.fullSnapshot, true, "the flush still happens")
        check(!missed.pageShowsNowPlaying)
        check(missed.takeEndOfPlayback() == nil, "once only")

        // Same, with nothing held: the nil is still owed (this used to return nil).
        var quiet = PlaybackSuppression()
        quiet.playbackStarted(videoId: v)
        check(quiet.reconcile(playerVisible: false))
        let quietEnd = quiet.takeEndOfPlayback()
        checkEqual(quietEnd?.sendNowPlayingEnd, true)
        checkEqual(quietEnd?.fullSnapshot, false)
        checkEqual(quietEnd?.refreshVideoIds ?? [], [v])

        // A new video starts before the flush ran: nothing is handed out, the
        // nil is not sent into a playing page.
        var restarted = PlaybackSuppression()
        restarted.playbackStarted(videoId: v)
        check(restarted.reconcile(playerVisible: false))
        restarted.playbackStarted(videoId: UUID())
        check(restarted.takeEndOfPlayback() == nil)
        restarted.playbackEnded()
        checkEqual(restarted.takeEndOfPlayback()?.sendNowPlayingEnd, false, "the real nil went out with this end")

        // The emitter never started playback with an id: nothing to end.
        var idle = PlaybackSuppression()
        idle.playbackStarted(videoId: nil)
        check(!idle.pageShowsNowPlaying)
        check(idle.reconcile(playerVisible: false))
        check(idle.takeEndOfPlayback() == nil)
    }

    // MARK: RE-4 — one-shot replies are not lost while the player is up

    suite("P4 RE-4: replies that a snapshot cannot restore pass through playback")
    do {
        var s = PlaybackSuppression()
        s.playbackStarted(videoId: UUID())
        for event in ["libraryRelocated", "libraryFolderPicked", "pinValidated", "folderSelected",
                      "nowPlayingChanged", "autoPlaybackModeChanged"] {
            checkEqual(s.admit(event: event), .send, event)
        }
        check(!s.updateOwed, "passing through owes nothing")
        // State that a snapshot DOES carry is still held and coalesced.
        for event in ["libraryRelocationProgress", "libraryScanCompleted", "navigateTo", "videosUpserted", "toast"] {
            checkEqual(s.admit(event: event), .hold, event)
        }
        check(s.updateOwed)
    }

    // MARK: RP-2 — the resume position is only saved once it is real

    suite("P4 RP-2: ResumeSavePolicy")
    do {
        var r = ResumeSavePolicy()
        check(!r.isAnchored)
        // Closing before the item was ready and seeked: currentTime is a meaningless 0.
        check(!r.shouldSave(position: 0, duration: 0), "first play, duration unknown")
        check(!r.shouldSave(position: 0, duration: 3_600), "resume=1500 s video, seek not landed")
        check(!r.shouldSave(position: 1_500, duration: 3_600), "nothing is saved before the anchor")
        r.markAnchored()
        check(r.isAnchored)
        check(r.shouldSave(position: 1_500, duration: 3_600), "a real position after the seek")
        check(r.shouldSave(position: 42, duration: 0), "duration still unknown but anchored")
        check(!r.shouldSave(position: 3_599, duration: 3_600), "within 2 s of the end: reset instead")
        check(r.shouldSave(position: 3_597.9, duration: 3_600))
        check(!r.shouldSave(position: .nan, duration: 100), "no NaN")
        check(!r.shouldSave(position: .infinity, duration: 100))
        check(!r.shouldSave(position: -1, duration: 100))
        // A new item starts unanchored again (auto-advance, next show()).
        r.reset()
        check(!r.isAnchored)
        check(!r.shouldSave(position: 0, duration: 3_600))
        // The saved-at-stop rule of old (`duration <= 0 || pos < duration - 2`) is preserved.
        r.markAnchored()
        for (pos, dur, expected) in [(10.0, 0.0, true), (97.9, 100.0, true), (98.0, 100.0, false), (100.0, 100.0, false)] {
            checkEqual(r.shouldSave(position: pos, duration: dur), expected, "pos \(pos) of \(dur)")
        }
    }

    // MARK: RP-3 — a real stall versus a pause from outside

    suite("P4 RP-3: StallEvidence")
    do {
        var e = StallEvidence()
        check(!e.isStall, "nothing seen: a pause from outside")
        // Healthy buffer sampled twice (a media key pause): still no stall.
        e.noteBuffer(bufferEmpty: false, likelyToKeepUp: true)
        e.noteBuffer(bufferEmpty: false, likelyToKeepUp: true)
        check(!e.isStall)
        // An underrun: the empty buffer is remembered even after it refills.
        e.noteBuffer(bufferEmpty: true, likelyToKeepUp: false)
        check(e.isStall)
        e.noteBuffer(bufferEmpty: false, likelyToKeepUp: true)
        check(e.isStall, "evidence is sticky for the episode")
        e.reset()
        check(!e.isStall, "playing again clears it")

        var behind = StallEvidence()
        behind.noteBuffer(bufferEmpty: false, likelyToKeepUp: false)
        check(behind.isStall, "a buffer that cannot keep up is a stall too")

        var notified = StallEvidence()
        notified.noteStalledNotification()
        check(notified.isStall, "AVPlayerItemPlaybackStalled alone is enough")
        notified.reset()
        check(!notified.isStall)
    }

    // MARK: Contract: the relocation analysis payload carries currentRootReachable

    suite("P4 contract: libraryFolderPicked analysis includes currentRootReachable")
    do {
        var a = LibraryFolderAnalysis(path: "/Volumes/Kids/LocalTube")
        check(a.bridgePayload()["currentRootReachable"] as? Bool == false)
        a.currentRootReachable = true
        check(a.bridgePayload()["currentRootReachable"] as? Bool == true)
    }
}
