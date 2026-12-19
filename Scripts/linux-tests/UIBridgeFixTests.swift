import Foundation

// Package UI bridge leftovers: the manual "check all channels" message, the
// honest missing-file / manual-check wording, and the pure rules behind them.

private func uiChannel(_ name: String, type: ChannelType = .source, ref: String? = "@kids",
                       syncedAt: Date? = nil, error: String? = nil) -> Channel {
    var c = Channel(displayName: name, type: type, youtubeChannelId: type == .source ? ref : nil, folderName: name)
    c.lastSyncedAt = syncedAt
    c.lastSyncError = error
    return c
}

func runUIBridgeFixTests() {
    typealias T = BridgeMessageType

    suite("UI CG-3: syncAllChannels is an admin-only message")
    checkEqual(T(rawValue: "syncAllChannels"), .syncAllChannels)
    checkEqual(BridgeAuthorization.access(for: .syncAllChannels), .admin)
    check(!BridgeAuthorization.isAllowed(.syncAllChannels, isAdmin: false, needsPINSetup: false, isOnboarding: false),
          "a child cannot start a sweep")
    check(BridgeAuthorization.isAllowed(.syncAllChannels, isAdmin: true, needsPINSetup: false, isOnboarding: false))
    check(!BridgeAuthorization.isAllowed(.syncAllChannels, isAdmin: false, needsPINSetup: false,
                                         isOnboarding: false, libraryUnavailable: true),
          "the library-unavailable recovery does not unlock it")
    check(!BridgeAuthorization.isAllowed(.syncAllChannels, isAdmin: false, needsPINSetup: true, isOnboarding: true),
          "first-run setup does not unlock it")
    checkEqual(BridgeAuthorization.denialReply(for: .syncAllChannels), .toastOnly, "nothing waits for an answer")

    suite("UI RB: a missing-file toast never claims a re-queue that did not happen")
    let queued = BridgeCopy.missingFileToast(title: "Bluey", isAdmin: true, requeued: true)
    check(queued.message.contains("re-queued for download"))
    checkEqual(BridgeCopy.missingFileToast(title: "Bluey", isAdmin: true).message, queued.message, "default is the old behaviour")
    let declined = BridgeCopy.missingFileToast(title: "Bluey", isAdmin: true, requeued: false)
    check(declined.message.contains("Bluey"), "names the video")
    check(!declined.message.contains("re-queued for download"), "no false claim")
    check(!declined.message.contains("has been re-queued"), "no false claim")
    check(declined.message.contains("not re-queued"), "says what happened")
    check(declined.message.contains("Verify Library"), "says what to do")
    checkEqual(declined.kind, "warning")
    for requeued in [true, false] {
        let child = BridgeCopy.missingFileToast(title: "Bluey", isAdmin: false, requeued: requeued)
        checkEqual(child.message, BridgeCopy.videoUnavailableForViewer)
        checkEqual(child.kind, "info")
    }

    suite("UI CG-3: the manual check reports what really happened")
    let started = Date(timeIntervalSince1970: 1_000_000)
    let before = started.addingTimeInterval(-3_600)
    let after = started.addingTimeInterval(30)
    let none = BridgeCopy.manualCheckToast(channels: [], startedAt: started)
    checkEqual(none.kind, "info")
    check(none.message.contains("no YouTube channels"))
    let customOnly = BridgeCopy.manualCheckToast(channels: [uiChannel("Mix", type: .custom)], startedAt: started)
    check(customOnly.message.contains("no YouTube channels"), "custom channels are not checked")
    let noRef = BridgeCopy.manualCheckToast(channels: [uiChannel("Empty", ref: "")], startedAt: started)
    check(noRef.message.contains("no YouTube channels"), "a source without a reference is not checked")

    let allGood = BridgeCopy.manualCheckToast(
        channels: [uiChannel("A", syncedAt: after), uiChannel("B", syncedAt: after), uiChannel("Mix", type: .custom)],
        startedAt: started)
    checkEqual(allGood.kind, "success")
    checkEqual(allGood.message, "Checked 2 channels for new videos. Nothing new.")
    let one = BridgeCopy.manualCheckToast(channels: [uiChannel("A", syncedAt: after)], startedAt: started)
    checkEqual(one.message, "Checked 1 channel for new videos. Nothing new.")
    let foundOne = BridgeCopy.manualCheckToast(channels: [uiChannel("A", syncedAt: after)], startedAt: started, newVideos: 1)
    checkEqual(foundOne.message, "Checked 1 channel for new videos. Found 1 new video; it will download automatically.")
    checkEqual(foundOne.kind, "success")
    let foundMany = BridgeCopy.manualCheckToast(channels: [uiChannel("A", syncedAt: after)], startedAt: started, newVideos: 3)
    checkEqual(foundMany.message, "Checked 1 channel for new videos. Found 3 new videos; they will download automatically.")

    let someFailed = BridgeCopy.manualCheckToast(
        channels: [uiChannel("A", syncedAt: after), uiChannel("B", syncedAt: before, error: "boom")], startedAt: started)
    checkEqual(someFailed.kind, "warning")
    check(someFailed.message.contains("Couldn't check 1 of 2 channels"), someFailed.message)
    let oneFailed = BridgeCopy.manualCheckToast(channels: [uiChannel("A", error: "boom")], startedAt: started)
    check(oneFailed.message.contains("Couldn't check 1 of 1 channel for"), oneFailed.message)
    let failedButFound = BridgeCopy.manualCheckToast(
        channels: [uiChannel("A", syncedAt: after), uiChannel("B", error: "boom")], startedAt: started, newVideos: 2)
    check(failedButFound.message.contains("Couldn't check 1 of 2 channels"), failedButFound.message)
    check(failedButFound.message.contains("Found 2 new videos"), "what was found is still reported")
    checkEqual(failedButFound.kind, "warning")
    let nothingRanButFound = BridgeCopy.manualCheckToast(channels: [uiChannel("A", syncedAt: before)], startedAt: started, newVideos: 5)
    check(!nothingRanButFound.message.contains("Found"), "no claim when nothing ran")

    let nothingRan = BridgeCopy.manualCheckToast(
        channels: [uiChannel("A", syncedAt: before), uiChannel("B", syncedAt: nil)], startedAt: started)
    checkEqual(nothingRan.kind, "warning", "stale stamps are not a success")
    check(nothingRan.message.contains("couldn't check"), nothingRan.message)
    for toast in [allGood, one, someFailed, nothingRan, none] {
        check(!toast.message.contains("\n"), "one line")
    }

    suite("UI CG-3: postponed wording")
    check(BridgeCopy.manualCheckPostponed.contains("couple of minutes"))
}
