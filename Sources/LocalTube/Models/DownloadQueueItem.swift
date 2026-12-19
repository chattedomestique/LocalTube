import Foundation
import Observation

// MARK: - Download Queue State
enum DownloadQueueState: Equatable, Sendable {
    case waiting
    case active
    case completed
    case failed(error: String)
    case cancelled
}

// MARK: - Download phase
//
// What an `.active` item is doing right now. Drives the "merge grace" (a mux
// that is already running may finish when the window closes) and the status
// wording. `.waiting` is also the phase of an item that holds no slot.
enum DownloadPhase: Equatable, Sendable {
    case waiting
    case fetchingTitle
    case downloading
    case merging
    case finalizing
}

// MARK: - Stop request
//
// Set on an item BEFORE its processes are killed, read at every checkpoint
// and in the Task's catch block, so a deliberate stop is never mistaken for a
// failure (a SIGTERM'd yt-dlp exits 15, which looks like any other error).
//
//  • suspend  — gate closed / player opened / quit / wake: kill the tree, keep
//               the `.part`, video back to `queued`, NO error, resume later.
//  • cancel   — the user stopped this one: parked as `error(cancelled)`,
//               never auto-requeued.
//  • delete   — the video is being removed: stop, then clean its files for
//               good once the Task has ended. Never resurrects the row.
enum DownloadStopRequest: Equatable, Sendable {
    case none
    case suspend(reason: String)
    case cancel
    case delete

    var isNone: Bool { if case .none = self { return true } else { return false } }

    /// delete > cancel > suspend > none: a later, weaker request must never
    /// downgrade an earlier stronger one.
    fileprivate var rank: Int {
        switch self {
        case .none: return 0
        case .suspend: return 1
        case .cancel: return 2
        case .delete: return 3
        }
    }
}

// MARK: - Launch guard
//
// A thread-safe latch for `ShellRunner`'s `shouldLaunch`, which is evaluated on
// the spawning thread right before `exec`, where the main-actor `stopRequest`
// cannot be read. Set (on the main actor) BEFORE a registry's `terminateAll`,
// so a helper that is about to be spawned either sees the latch and never
// starts, or is already reserved in the registry and is killed on launch
// (SC-9): no helper can slip through between "checked" and "spawned".
final class P1aLaunchGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var blocked = false

    var isBlocked: Bool { lock.lock(); defer { lock.unlock() }; return blocked }
    func setBlocked(_ value: Bool) { lock.lock(); blocked = value; lock.unlock() }
    /// The `shouldLaunch` closure for `ShellRunner.run` / `stream`.
    var mayLaunch: @Sendable () -> Bool { { [self] in !self.isBlocked } }
}

/// Thrown by `checkpoint(_:)` (and mapped by the Task's catch) when the item
/// was asked to stop.
struct DownloadStopped: Error, Equatable, Sendable {
    let request: DownloadStopRequest
}

// MARK: - Download Queue Item
// H2 fix: Added @MainActor to eliminate @unchecked Sendable data race.
// All mutable state (progress, state, stopRequest, phase) is confined to the
// main actor, matching the rest of the app's convention. `processes` is the
// one thread-safe member: it is what lets any owner kill everything the item
// spawned (yt-dlp, its ffmpeg children, title/ffprobe/thumbnail helpers).
@Observable
@MainActor
final class DownloadQueueItem: Identifiable {
    let id: UUID
    let videoId: UUID
    var videoTitle: String
    var channelName: String
    var progress: Double   // 0.0 – 1.0
    var state: DownloadQueueState

    /// A deliberate stop that has been asked for but not yet acted on.
    var stopRequest: DownloadStopRequest = .none
    /// What the item is doing while `.active`.
    var phase: DownloadPhase = .waiting

    /// Every process this item spawned and has not yet seen exit.
    @ObservationIgnored
    let processes = ProcessRegistry()

    /// Mirror of "a stop was requested" readable off the main actor; see
    /// `P1aLaunchGuard`. Maintained by `requestStop` / `beginRun` only.
    @ObservationIgnored
    let launchGuard = P1aLaunchGuard()

    /// The running download Task (retained so it is never an orphan and so
    /// the service can tell "slot still held" from "item idle").
    @ObservationIgnored
    var task: Task<Void, Never>?

    /// Incremented every time a run starts. Late callbacks from an earlier
    /// run (a progress line that hops to the main actor after a pause) compare
    /// it and drop themselves (PS-21).
    @ObservationIgnored
    var runGeneration = 0

    /// True while the item still needs a download slot (waiting) or holds
    /// one (active). Finished entries — completed, failed, cancelled — are
    /// kept for display only and never block a re-enqueue.
    var isLive: Bool {
        switch state {
        case .waiting, .active: return true
        case .completed, .failed, .cancelled: return false
        }
    }

    init(
        videoId: UUID,
        videoTitle: String,
        channelName: String
    ) {
        self.id = UUID()
        self.videoId = videoId
        self.videoTitle = videoTitle
        self.channelName = channelName
        self.progress = 0
        self.state = .waiting
    }

    /// Records a stop request unless a stronger one is already pending.
    /// Returns true when the request was recorded or already satisfied.
    @discardableResult
    func requestStop(_ request: DownloadStopRequest) -> Bool {
        guard request.rank >= stopRequest.rank else { return false }
        if request.rank > stopRequest.rank || stopRequest.rank == 1 { stopRequest = request }
        // Latch BEFORE the caller kills the registry (see `P1aLaunchGuard`).
        if !stopRequest.isNone { launchGuard.setBlocked(true) }
        return true
    }

    /// A new run of this item starts: clears the previous run's stop request
    /// and latch and counts the run (late callbacks of an earlier run compare
    /// `runGeneration` and drop themselves).
    func beginRun() {
        stopRequest = .none
        launchGuard.setBlocked(false)
        runGeneration += 1
    }
}
