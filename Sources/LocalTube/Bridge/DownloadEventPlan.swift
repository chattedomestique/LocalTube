import Foundation

// MARK: - Download event → bridge plan (PLAN D13, PS-09, PL-05)
//
// What the shell does with each `DownloadEvent`, as a pure value so the rules
// are unit-tested on Linux and the `switch` below is compile-checked there
// (adding a `DownloadEvent` case breaks THIS file, not just the AppKit shell):
//
//  * `.progress`   — one cheap `downloadProgress` tick, exactly as before.
//  * `.completed`  — `downloadCompleted` now, then ONE coalesced
//                    `videosUpserted` for that video (final path, duration,
//                    thumbnail) instead of a full-library snapshot.
//  * `.error`      — `downloadError` now, then the coalesced video refresh
//                    (carries `downloadErrorKind` / `nextAttemptAt` /
//                    `attemptCount`).
//  * `.paused`     — NOT an error: no error event, no toast. Only the video
//                    is refreshed (back to `queued`, progress kept).
//
// Every event may change the queue counters in the `downloadGate` payload.

struct DownloadEventPlan: Equatable, Sendable {

    /// The low-level event to forward right away.
    enum Immediate: Equatable, Sendable {
        case progress(videoId: UUID, progress: Double)
        case completed(videoId: UUID)
        case error(videoId: UUID, message: String)
    }

    var immediate: Immediate?
    /// The video whose full record is pushed (coalesced) afterwards.
    var refreshVideoId: UUID?
    /// The queue counters (pending / active / failed) may have changed.
    var countsChanged: Bool

    init(_ event: DownloadEvent) {
        switch event {
        case .progress(let videoId, let progress):
            immediate = .progress(videoId: videoId, progress: progress)
            refreshVideoId = nil
            countsChanged = true
        case .completed(let videoId):
            immediate = .completed(videoId: videoId)
            refreshVideoId = videoId
            countsChanged = true
        case .error(let videoId, let message):
            immediate = .error(videoId: videoId, message: message)
            refreshVideoId = videoId
            countsChanged = true
        case .paused(let videoId):
            immediate = nil
            refreshVideoId = videoId
            countsChanged = true
        }
    }
}
