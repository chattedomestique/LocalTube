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
    /// - admin session: the detail a parent can act on.
    static func missingFileToast(title: String, isAdmin: Bool) -> (message: String, kind: String) {
        if isAdmin {
            return ("\"\(title)\" is missing from the library folder and has been re-queued for download.", "warning")
        }
        return (videoUnavailableForViewer, "info")
    }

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
