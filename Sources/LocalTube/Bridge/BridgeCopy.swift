import Foundation

// MARK: - Bridge wording (AC-6, RB-3 / BA-8 / WU-8, RB-5)
//
// The words the bridge puts in toasts, as pure functions so the child-facing
// rules are unit-tested on Linux. A child sees no download or queue wording at
// all: only a parent's session (admin) gets the machinery text.

enum BridgeCopy {

    /// Shown whenever the dispatcher denies a message.
    static let deniedMessage = "Ask a grown-up to do that."

    /// What a viewer sees when a ready video's file is gone. The video is put
    /// back in the download queue silently; the card simply disappears.
    static let videoUnavailableForViewer = "That video isn't available right now."

    /// Toast for a tap on a "ready" video whose file is missing.
    /// - viewer: neutral wording, no mention of folders, queues or downloads.
    /// - admin session: the detail a parent can act on. `requeued` is false
    ///   when the app refused to put the video back in the queue (library
    ///   folder gone, library not fully loaded, or so many files missing that
    ///   a swapped drive is the likelier cause): saying "re-queued" then would
    ///   be untrue.
    static func missingFileToast(title: String, isAdmin: Bool, requeued: Bool = true) -> (message: String, kind: String) {
        if isAdmin {
            if requeued {
                return ("\"\(title)\" is missing from the library folder and has been re-queued for download.", "warning")
            }
            return ("\"\(title)\" is missing from the library folder and was not re-queued. Open Settings and use Verify Library to find out why.", "warning")
        }
        return (videoUnavailableForViewer, "info")
    }

    /// Toast after the parent pressed "Check for new videos now" and the sweep
    /// returned. `startedAt` is when the sweep began: a channel counts as
    /// checked when it was stamped successful since then. `newVideos` is how
    /// many videos the sweep added to the library. Nothing attempted (the
    /// library is not ready, yt-dlp is missing, or a sweep was already
    /// running) is said plainly instead of claiming success.
    static func manualCheckToast(channels: [Channel], startedAt: Date, newVideos: Int = 0) -> (message: String, kind: String) {
        let sources = channels.filter { $0.type == .source && ($0.youtubeChannelId?.isEmpty == false) }
        guard !sources.isEmpty else {
            return ("There are no YouTube channels to check.", "info")
        }
        let failed = sources.filter { $0.lastSyncError != nil }.count
        let checked = sources.filter { $0.lastSyncError == nil && ($0.lastSyncedAt ?? .distantPast) >= startedAt }.count
        let noun = sources.count == 1 ? "channel" : "channels"
        let found = newVideos > 0
            ? " Found \(newVideos) new \(newVideos == 1 ? "video; it" : "videos; they") will download automatically."
            : ""
        if failed > 0 {
            return ("Couldn't check \(failed) of \(sources.count) \(noun) for new videos. Open Settings > Downloads for details.\(found)", "warning")
        }
        if checked == 0 {
            return ("LocalTube couldn't check for new videos just now. Open Settings > Downloads for details.", "warning")
        }
        return ("Checked \(checked) \(checked == 1 ? "channel" : "channels") for new videos.\(found.isEmpty ? " Nothing new." : found)", "success")
    }

    /// Said when the manual check was asked for inside the release grace after
    /// a video closed: the sweep is postponed, not lost.
    static let manualCheckPostponed =
        "A video was just closed. LocalTube will check for new videos in a couple of minutes."

    /// Why a relocation is refused while the gate says "watching". The gate's
    /// verdict includes the 120 s grace after the player closed, so the
    /// player may already be gone: say what is true.
    static func relocationRefusedWhileWatching(playerVisible: Bool) -> String {
        if playerVisible {
            return "Close the video first, then move the library."
        }
        return "A video was just closed. Library changes can start a couple of minutes after a video closes. Try again shortly."
    }
}
