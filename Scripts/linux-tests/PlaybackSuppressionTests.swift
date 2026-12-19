import Foundation

// PlaybackSuppression (PLAN D13): which bridge events are held while a video
// plays, the one flush afterwards, and the "never stuck" cross-check.

func runPlaybackSuppressionTests() {
    let a = UUID(), b = UUID()

    suite("PlaybackSuppression: idle passes everything")
    do {
        var s = PlaybackSuppression()
        for event in ["stateUpdate", "downloadProgress", "toast", "videosUpserted", "nowPlayingChanged", "downloadGateChanged"] {
            checkEqual(s.admit(event: event), .send, event)
        }
        check(!s.updateOwed)
        check(s.takeEndOfPlayback() == nil, "nothing to flush")
    }

    suite("PlaybackSuppression: while playing, only the pass-through events are sent")
    do {
        var s = PlaybackSuppression()
        s.playbackStarted(videoId: a)
        check(s.isPlaying)
        checkEqual(s.admit(event: "nowPlayingChanged"), .send)
        checkEqual(s.admit(event: "autoPlaybackModeChanged"), .send)
        check(!s.updateOwed, "pass-through events owe nothing")
        for event in ["stateUpdate", "downloadProgress", "downloadCompleted", "downloadError", "videosUpserted",
                      "downloadGateChanged", "toast", "channelUpserted", "settingsUpdated", "libraryScanCompleted"] {
            checkEqual(s.admit(event: event), .hold, event)
        }
        check(s.updateOwed)
        check(s.needsWatchdog, "an owed update during playback needs the watchdog")
        check(s.takeEndOfPlayback() == nil, "nothing flushes while still playing")
    }

    suite("PlaybackSuppression: exactly one full snapshot when playback ends")
    do {
        var s = PlaybackSuppression()
        s.playbackStarted(videoId: a)
        _ = s.admit(event: "downloadProgress")
        _ = s.admit(event: "stateUpdate")
        _ = s.admit(event: "toast")
        s.playbackEnded()
        check(!s.isPlaying)
        check(!s.needsWatchdog)
        checkEqual(s.takeEndOfPlayback(), PlaybackSuppression.EndOfPlayback(fullSnapshot: true, refreshVideoIds: []))
        check(s.takeEndOfPlayback() == nil, "the flush is handed out once")
        checkEqual(s.admit(event: "stateUpdate"), .send, "events flow again")
    }

    suite("PlaybackSuppression: nothing held -> only the watched videos are refreshed")
    do {
        var s = PlaybackSuppression()
        s.playbackStarted(videoId: a)
        s.playbackStarted(videoId: b)       // switched video in the same panel
        s.playbackStarted(videoId: a)       // back to a: still one entry, most recent last
        _ = s.admit(event: "nowPlayingChanged")
        s.playbackEnded()
        checkEqual(s.takeEndOfPlayback(), PlaybackSuppression.EndOfPlayback(fullSnapshot: false, refreshVideoIds: [b, a]))
        check(s.takeEndOfPlayback() == nil)
    }

    suite("PlaybackSuppression: video switch keeps suppression on")
    do {
        var s = PlaybackSuppression()
        s.playbackStarted(videoId: a)
        _ = s.admit(event: "videosUpserted")
        s.playbackStarted(videoId: b)       // nowPlayingChanged(b) while the panel stays open
        check(s.isPlaying)
        check(s.takeEndOfPlayback() == nil, "no flush between two videos")
        s.playbackEnded()
        checkEqual(s.takeEndOfPlayback()?.fullSnapshot, true)
    }

    suite("PlaybackSuppression: a restart before the flush keeps the update owed")
    do {
        var s = PlaybackSuppression()
        s.playbackStarted(videoId: a)
        _ = s.admit(event: "downloadError")
        s.playbackEnded()
        s.playbackStarted(videoId: b)       // next video starts before the flush task ran
        check(s.takeEndOfPlayback() == nil, "still playing -> nothing handed out")
        check(s.updateOwed, "still owed")
        s.playbackEnded()
        checkEqual(s.takeEndOfPlayback()?.fullSnapshot, true, "flushed once, after the second video")
    }

    suite("PlaybackSuppression: independent player signal (never stuck)")
    do {
        var s = PlaybackSuppression()
        // No signal: trust the events.
        s.playbackStarted(videoId: a)
        check(!s.reconcile(playerVisible: nil))
        check(s.isPlaying)
        // Signal says the player is still up.
        check(!s.reconcile(playerVisible: true))
        check(s.isPlaying)
        _ = s.admit(event: "stateUpdate")
        // The closing nowPlayingChanged(nil) never arrived, but the player is gone.
        check(s.reconcile(playerVisible: false), "reconcile reports it ended playback")
        check(!s.isPlaying)
        checkEqual(s.admit(event: "stateUpdate"), .send, "events flow again")
        checkEqual(s.takeEndOfPlayback()?.fullSnapshot, true, "the owed update is flushed")
        // Reconciling when idle does nothing.
        check(!s.reconcile(playerVisible: false))
    }

    suite("PlaybackSuppression: tracked videos are bounded (RE-5: overflow means one full snapshot)")
    do {
        // Up to the cap every watched video is remembered, in order.
        var s = PlaybackSuppression()
        let ids = (0..<PlaybackSuppression.maxTrackedVideos).map { _ in UUID() }
        for id in ids { s.playbackStarted(videoId: id) }
        s.playbackEnded()
        let end = s.takeEndOfPlayback()
        checkEqual(end?.fullSnapshot, false)
        checkEqual(end?.refreshVideoIds ?? [], ids, "all watched videos are refreshed")

        // Beyond the cap a forgotten video would keep a stale resume bar, so
        // the end-of-playback work is the full snapshot instead.
        var o = PlaybackSuppression()
        let many = (0..<(PlaybackSuppression.maxTrackedVideos + 12)).map { _ in UUID() }
        for id in many { o.playbackStarted(videoId: id) }
        check(o.playedVideoIds.count <= PlaybackSuppression.maxTrackedVideos, "memory stays bounded")
        o.playbackEnded()
        let overflow = o.takeEndOfPlayback()
        checkEqual(overflow?.fullSnapshot, true, "overflow falls back to a full snapshot")
        checkEqual(overflow?.refreshVideoIds ?? [UUID()], [], "no partial list when the snapshot covers everything")
        check(o.takeEndOfPlayback() == nil, "handed out once; the flag does not leak into the next playback")
        o.playbackStarted(videoId: a)
        o.playbackEnded()
        checkEqual(o.takeEndOfPlayback()?.fullSnapshot, false, "the next playback starts clean")
    }

    suite("PlaybackSuppression: playback without a video id")
    do {
        var s = PlaybackSuppression()
        s.playbackStarted(videoId: nil)
        check(s.isPlaying)
        s.playbackEnded()
        check(s.takeEndOfPlayback() == nil)
    }
}
