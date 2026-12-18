import Foundation
import Observation

// MARK: - Download Event

enum DownloadEvent: Sendable {
    case progress(UUID, Double)
    case completed(UUID)
    case error(UUID, String)
    /// The download was stopped on purpose (gate closed, player opened, quit,
    /// wake). NOT an error: the video is back to `queued` with its progress
    /// and `.part` kept, and resumes by itself. Never toast this.
    case paused(UUID)
}

// MARK: - Test / tool seams

/// Explicit tool locations. nil = resolve through `which` / the usual
/// Homebrew prefixes. Tests point these at fakes.
struct DownloadToolOverrides {
    var ytDlp: String?
    var ffprobe: String?
    var ffmpeg: String?
}

/// A failed attempt that has already been classified.
struct DownloadAttemptFailure: Error {
    let kind: DownloadFailureKind
    let message: String
}

// MARK: - Download Service
//
// Owns the in-session download queue and drives yt-dlp. Everything here is
// main-actor confined; the only off-main work is the processes themselves
// (ShellRunner) whose callbacks hop back via Task { @MainActor }.
//
// How the pieces fit (PLAN_2026-12 §3.2):
//
//  • The gate (`appState.downloadGate`) decides whether anything may run.
//    `processNext()` asks `evaluateNow()` before starting anything and again
//    in its loop; `checkpoint(_:)` asks it at every step of one download.
//  • Pausing is NOT failing. `suspendActiveDownloads` sets a stop request on
//    the item and only then kills the process tree; the Task's catch maps
//    that to "item waiting, video queued, progress + .part kept, no error".
//  • An item keeps its concurrency slot until its Task has ended, and a
//    video id with a running Task is never started twice.
//  • Failures are classified once (DownloadFailureClassifier), counted,
//    scheduled (RetryPolicy) and fed to the circuit breaker. There are no
//    in-process retry loops; `requeueEligible` is the only automatic retry.
//  • Download-state writes go through LibraryStore's ordered, column-scoped
//    methods and mutate the CURRENT stored video, never a stale snapshot.
//  • A database error after the file is on disk is never a download failure.

@Observable
@MainActor
final class DownloadService {
    weak var appState: AppState?

    /// Optional event hook — set by WebWindowController to forward events to the JS bridge.
    var eventHandler: (@MainActor (DownloadEvent) -> Void)?

    // MARK: Configuration

    /// Parallel yt-dlp processes. Each one also spawns ffmpeg for the final
    /// mux, so this is effectively 2× the process count.
    private let maxConcurrent = 2
    /// Finished queue entries (completed/failed/cancelled) are kept around
    /// for the queue panel but trimmed so the array can't grow unbounded
    /// across a long-running session.
    private let maxFinishedEntries = 100
    /// Terminate a download that has produced no output for this long
    /// (a stuck network connection, a hung ffmpeg). yt-dlp resumes the
    /// `.part` file on the next retry so nothing is lost. (AUDIT P9)
    @ObservationIgnored
    var downloadInactivityTimeout: TimeInterval = 10 * 60
    /// How long a mux that is already running may finish after the schedule
    /// window closed (never applies to "watching").
    @ObservationIgnored
    var mergeGraceSeconds: TimeInterval = 120
    /// Minimum spacing of free-space samples fed to the gate.
    @ObservationIgnored
    private let freeSpaceSampleInterval: TimeInterval = 60
    /// Delays between background retries of a success write that failed.
    @ObservationIgnored
    var finalizationRetryDelays: [TimeInterval] = [30, 120, 600, 1800]

    // MARK: Test seams

    @ObservationIgnored var toolOverrides = DownloadToolOverrides()
    /// nil = `FileManager.attributesOfFileSystem` of the library root.
    @ObservationIgnored var freeBytesProvider: (@MainActor (String) -> Int64?)?
    /// Wall clock for backoff / breaker / sampling (the gate has its own).
    @ObservationIgnored var clock: () -> Date = { Date() }
    /// nil = `ActiveProcessStore.shared`. Tests inject a temp-file store so
    /// nothing touches Application Support.
    @ObservationIgnored var processStoreOverride: ActiveProcessStore?

    // MARK: Policy

    @ObservationIgnored var policy = RetryPolicy()
    private(set) var breaker = DownloadCircuitBreaker()

    // MARK: State

    /// When the last download finished successfully (gate payload).
    private(set) var lastFinishedAt: Date?

    private var activeDownloadCount = 0
    /// Video ids that still have a running Task. A video in here is never
    /// started again, even if its item is already `.cancelled` or `.waiting`.
    private var runningVideoIds: Set<UUID> = []
    /// Set by `suspendAll`: nothing starts until `resumePendingDownloads()`
    /// / `resumeAfterSuspend()`. Without it the Tasks' tails would restart
    /// the items that were just suspended for a relocation or quit.
    private var holdStarts = false
    private var lastFreeSample: Date?
    private var loggedGateKind: String?
    private var loggedFolderUnavailable = false
    @ObservationIgnored private var breakerWakeTask: Task<Void, Never>?
    @ObservationIgnored private var finalizationRetryTask: Task<Void, Never>?
    @ObservationIgnored private var pendingFinalizations: [UUID: PendingFinalization] = [:]
    /// Helpers the service itself spawns outside any item (adoption probes).
    @ObservationIgnored private let serviceProcesses = ProcessRegistry()

    private struct PendingFinalization {
        var path: String
        var thumbnailPath: String
        var duration: Double
        var thumbnailVersion: Int
    }

    /// Everything one run needs, captured before the Task starts so it still
    /// works after the video or its channel was deleted.
    private struct RunContext {
        let videoId: UUID
        let youtubeVideoId: String
        let channelId: UUID
        let rootFolder: String
        let videosDir: String
        let thumbsDir: String
        let thumbnailPath: String
        let uuid8: String
        let quality: DownloadQuality
    }

    init(appState: AppState? = nil) {
        self.appState = appState
    }

    private var processStore: ActiveProcessStore { processStoreOverride ?? .shared }

    // MARK: - Counts (gate payload helpers)

    /// Items waiting for or holding a slot.
    var pendingCount: Int { appState?.downloadQueue.filter { $0.isLive }.count ?? 0 }
    var activeCount: Int { appState?.downloadQueue.filter { $0.state == .active }.count ?? 0 }
    /// Videos currently in the `error` state (including parked / cancelled).
    var failedCount: Int {
        guard let appState else { return 0 }
        return appState.channels.reduce(0) { total, channel in
            total + appState.videosForChannel(channel.id).filter { $0.downloadState == .error }.count
        }
    }

    // MARK: - Queue Management

    func enqueue(video: Video, channel: Channel) async {
        await enqueue(videos: [video], channel: channel)
    }

    /// Bulk enqueue: ONE set of live ids, ONE trim, ONE `processNext()`.
    /// Finished entries never block a re-enqueue; live entries de-duplicate.
    func enqueue(videos: [Video], channel: Channel) async {
        guard let appState = appState, !videos.isEmpty else { return }

        // Drop finished entries for these videos so a retry after a failure
        // isn't blocked by the stale row; then de-duplicate against live ones.
        let incoming = Set(videos.map { $0.id })
        appState.downloadQueue.removeAll { incoming.contains($0.videoId) && !$0.isLive }
        var liveIds = Set(appState.downloadQueue.filter { $0.isLive }.map { $0.videoId })

        var added: [DownloadQueueItem] = []
        for video in videos {
            guard !liveIds.contains(video.id) else { continue }
            liveIds.insert(video.id)
            added.append(DownloadQueueItem(
                videoId: video.id,
                videoTitle: video.title,
                channelName: channel.displayName
            ))
            // Reflect "queued" in memory + DB so a relaunch picks it back up.
            if let v = appState.videoById(video.id), v.downloadState != .queued {
                // A download that was mid-flight keeps its progress and path.
                appState.library.persistDownloadQueued(id: v.id, keepProgress: v.downloadState == .downloading)
            }
        }
        appState.downloadQueue.append(contentsOf: added)
        trimFinishedEntries()

        await processNext()
    }

    /// Stops one queue entry for good (user cancel): the video is parked as
    /// `error(cancelled)` and never auto-requeued; "Try again" resets it.
    func cancelDownload(itemId: UUID) {
        guard let appState = appState,
              let item = appState.downloadQueue.first(where: { $0.id == itemId }),
              item.isLive else { return }
        if runningVideoIds.contains(item.videoId) {
            item.requestStop(.cancel)
            item.processes.terminateAll()
        } else {
            item.state = .cancelled
            parkCancelled(videoId: item.videoId)
        }
    }

    /// Stops any live download for the given videos because the videos are
    /// being removed (video/channel delete): the process tree is killed and
    /// the video's files are cleaned up once the Task has ended. Never
    /// resurrects a row or recreates a folder.
    func cancelDownloads(forVideoIds ids: Set<UUID>) {
        guard let appState = appState else { return }
        for item in appState.downloadQueue where ids.contains(item.videoId) && item.isLive {
            if runningVideoIds.contains(item.videoId) {
                item.requestStop(.delete)
                item.processes.terminateAll()
            } else {
                item.state = .cancelled
            }
        }
    }

    /// Deprecated: use `suspendAll(reason:)`. Kept so existing call sites
    /// compile. Behaviour is the pause semantics: videos return to `queued`
    /// with progress kept, nothing is marked failed.
    @available(*, deprecated, message: "Use suspendAll(reason:)")
    func cancelAll() {
        suspendAll(reason: "cancelAll")
    }

    /// Stops every running download without marking anything failed (library
    /// relocation, maintenance). Non-blocking: the trees are signalled now,
    /// the Tasks unwind afterwards and leave their videos `queued`. Nothing
    /// starts again until `resumePendingDownloads()` / `resumeAfterSuspend()`.
    func suspendAll(reason: String) {
        guard let appState = appState else { return }
        holdStarts = true
        var killed = 0
        for item in appState.downloadQueue where item.state == .active {
            item.requestStop(.suspend(reason: reason))
            killed += item.processes.terminateAll()
        }
        AppLogger.info("suspendAll(\(reason)): signalled \(killed) process(es)")
    }

    /// Lifts the hold set by `suspendAll` and starts whatever is waiting.
    func resumeAfterSuspend() async {
        holdStarts = false
        await processNext()
    }

    /// Quit path (`applicationWillTerminate`). Synchronous: marks every live
    /// item stopped, kills the trees and BLOCKS (≤ ~1.5 s per registry) until
    /// they are dead, then puts the videos back to `queued` in memory. A
    /// survivor would race the resumed download on the next launch (AUDIT P12).
    func suspendAllForQuit() {
        guard let appState = appState else { return }
        holdStarts = true
        let live = appState.downloadQueue.filter { $0.isLive }
        for item in live { item.requestStop(.suspend(reason: "quit")) }
        // SIGTERM everything first so all trees die in parallel...
        for item in live { item.processes.terminateAll(grace: 0.5) }
        serviceProcesses.terminateAll(grace: 0.5)
        // ...then wait for them (and SIGKILL stragglers, since the deferred
        // escalation would never run in a dying process).
        for item in live where !item.processes.isEmpty { item.processes.terminateAllAndWait(timeout: 1.5) }
        if !serviceProcesses.isEmpty { serviceProcesses.terminateAllAndWait(timeout: 1.5) }

        for item in live {
            if let v = appState.videoById(item.videoId), v.downloadState == .downloading {
                appState.library.persistDownloadQueued(id: item.videoId, keepProgress: true)
            }
            item.state = .waiting
            item.phase = .waiting
        }
        AppLogger.info("suspendAllForQuit: stopped \(live.count) item(s)")
    }

    /// After the Mac woke from sleep: connections are dead, so stop the
    /// running trees now instead of waiting for the 10-minute stall watchdog.
    /// The Tasks unwind to `waiting` and restart themselves if the gate is open.
    func restartActiveDownloadsAfterWake() {
        guard let appState = appState else { return }
        var killed = 0
        for item in appState.downloadQueue where item.state == .active {
            item.requestStop(.suspend(reason: "wake"))
            killed += item.processes.terminateAll()
        }
        AppLogger.info("Wake: stopped \(killed) process(es) for restart")
        Task { [weak self] in await self?.processNext() }
    }

    // MARK: - Gate reaction

    /// Wired by `AppState.setup()` to `downloadGate.onStateChange`. Fired for
    /// ANY verdict change, including `.open(closesAt:)` → `.open(closesAt:)`
    /// with a different `closesAt`: compare kinds before doing anything.
    func gateStateDidChange(from old: DownloadGateState, to new: DownloadGateState) {
        if new.allowsDownloads {
            guard !old.allowsDownloads else { return }
            Task { [weak self] in await self?.processNext() }
            return
        }
        suspendActiveDownloads(reason: new)
    }

    /// Stops every active download IMMEDIATELY and synchronously: the stop
    /// request is recorded BEFORE the trees are killed, so the catch block
    /// reads "pause", never "failure". For `closedOutsideWindow` only, an
    /// item that is already merging/finalizing gets up to `mergeGraceSeconds`
    /// (a mux is seconds of local I/O; killing it costs the video a whole day).
    /// Never for watching / library / dependencies / disk.
    private func suspendActiveDownloads(reason: DownloadGateState) {
        guard let appState = appState else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        let label = DownloadGate.describe(reason).kind
        var allowGrace = false
        if case .closedOutsideWindow = reason { allowGrace = true }

        var killed = 0
        var graced: [(DownloadQueueItem, Int)] = []
        for item in appState.downloadQueue where item.state == .active {
            if allowGrace, item.stopRequest.isNone, item.phase == .merging || item.phase == .finalizing {
                graced.append((item, item.runGeneration))
                continue
            }
            item.requestStop(.suspend(reason: label))
            killed += item.processes.terminateAll()
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        AppLogger.info("Gate pause: killed \(killed) process(es) in \(Int(ms.rounded())) ms (\(label))")

        guard !graced.isEmpty else { return }
        AppLogger.info("Gate pause: \(graced.count) item(s) finishing a merge, up to \(Int(mergeGraceSeconds)) s")
        let grace = mergeGraceSeconds
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, grace) * 1_000_000_000))
            guard let self, let appState = self.appState else { return }
            // Re-opened meanwhile: nothing to kill.
            if appState.downloadGate.evaluateNow().allowsDownloads { return }
            for (item, generation) in graced where item.state == .active && item.runGeneration == generation {
                item.requestStop(.suspend(reason: "merge grace expired"))
                let n = item.processes.terminateAll()
                AppLogger.info("Gate pause: merge grace expired, killed \(n) process(es)")
            }
        }
    }

    // MARK: - Retry / resume

    /// Re-queues a video that previously failed, stalled, or was cancelled.
    /// An admin's "Try again": removes any stale queue entry, RESETS the
    /// attempt counter, schedule and failure kind (un-parks it) and enqueues.
    func retryDownload(video: Video, channel: Channel) async {
        guard let appState = appState else { return }

        // A live entry for this video means it's already being handled.
        if let live = appState.downloadQueue.first(where: { $0.videoId == video.id && $0.isLive }) {
            AppLogger.info("retryDownload: \(video.title) already \(live.state) — ignoring")
            return
        }
        appState.downloadQueue.removeAll { $0.videoId == video.id }

        // Reset on the CURRENT stored copy (never the caller's snapshot) and
        // persist it ordered behind every earlier write.
        guard var reset = appState.videoById(video.id) else { return }
        reset.downloadState = .queued
        reset.downloadProgress = 0
        reset.downloadError = nil
        reset.downloadErrorKind = nil
        reset.attemptCount = 0
        reset.lastAttemptAt = nil
        reset.nextAttemptAt = nil
        appState.updateVideoAndPersist(reset, context: "retry reset")

        await enqueue(video: reset, channel: channel)
    }

    /// Retries every failed video (optionally scoped to one channel) — a
    /// manual action, so parked and cancelled ones are un-parked too.
    /// Returns the number of videos re-queued.
    @discardableResult
    func retryFailedDownloads(channelId: UUID? = nil) async -> Int {
        guard let appState = appState else { return 0 }
        var count = 0
        for channel in appState.channels where channelId == nil || channel.id == channelId {
            for video in appState.videosForChannel(channel.id) where video.downloadState == .error {
                await retryDownload(video: video, channel: channel)
                count += 1
            }
        }
        return count
    }

    /// The automatic retry: re-queues every `.error` video whose failure kind,
    /// attempt count and `nextAttemptAt` say it is due (RetryPolicy), unless
    /// the circuit breaker is holding the queue. Parked videos, permanent
    /// failures that are not yet due and cancelled ones are left alone.
    /// Returns the number of videos re-queued.
    @discardableResult
    func requeueEligible(now: Date = Date()) async -> Int {
        guard let appState = appState else { return 0 }
        if breaker.isOpen(now: now) {
            AppLogger.info("requeueEligible: circuit breaker is open, nothing re-queued")
            return 0
        }
        let liveIds = Set(appState.downloadQueue.filter { $0.isLive }.map { $0.videoId })
        var count = 0
        for channel in appState.channels {
            var batch: [Video] = []
            for video in appState.videosForChannel(channel.id)
            where video.downloadState == .error && !liveIds.contains(video.id) {
                let kind = video.downloadErrorKind.flatMap(DownloadFailureKind.init(rawValue:))
                guard policy.isEligible(kind: kind, attemptCount: video.attemptCount,
                                        nextAttemptAt: video.nextAttemptAt, now: now) else { continue }
                // A rejected file is gone, so there is no progress to keep.
                appState.library.persistDownloadQueued(id: video.id, keepProgress: kind != .corrupt)
                batch.append(appState.videoById(video.id) ?? video)
            }
            if !batch.isEmpty {
                await enqueue(videos: batch, channel: channel)
                count += batch.count
            }
        }
        if count > 0 { AppLogger.info("requeueEligible: re-queued \(count) video(s)") }
        return count
    }

    /// One-time migration of pre-taxonomy failures: `.error` rows with no
    /// `error_kind` get a kind from their stored `download_error` text, an
    /// attempt count and a schedule, persisted. Idempotent (a classified row
    /// is never touched again). Returns how many rows were classified.
    @discardableResult
    func classifyLegacyFailures() -> Int {
        guard let appState = appState else { return 0 }
        let now = clock()
        var count = 0
        for channel in appState.channels {
            for video in appState.videosForChannel(channel.id)
            where video.downloadState == .error && video.downloadErrorKind == nil {
                let text = video.downloadError ?? ""
                let kind = DownloadFailureClassifier.classify(
                    errorLines: text.isEmpty ? [] : [text], exitCode: nil, wasStalled: false)
                let attempts = max(1, video.attemptCount)
                let next = policy.nextAttempt(kind: kind, attemptCount: attempts, now: now)
                let message = text.isEmpty ? DownloadFailureClassifier.userMessage(for: kind, errorLines: []) : text
                appState.library.persistDownloadFailed(
                    id: video.id, kind: kind.rawValue, message: message,
                    attemptCount: attempts, lastAttemptAt: video.lastAttemptAt ?? now, nextAttemptAt: next)
                count += 1
            }
        }
        if count > 0 { AppLogger.info("classifyLegacyFailures: classified \(count) legacy failure(s)") }
        return count
    }

    /// Re-enqueues every video the database still marks as queued or
    /// downloading and lifts any `suspendAll` hold. Called once after the
    /// library loads. Ordered by channel then sort order so the queue
    /// mirrors what the user sees.
    @discardableResult
    func resumePendingDownloads() async -> Int {
        guard let appState = appState else { return 0 }
        holdStarts = false
        var count = 0
        for channel in appState.channels {
            let pending = appState.videosForChannel(channel.id)
                .filter { $0.downloadState == .queued || $0.downloadState == .downloading }
                .sorted { $0.sortOrder < $1.sortOrder }
            guard !pending.isEmpty else { continue }
            await enqueue(videos: pending, channel: channel)
            count += pending.count
        }
        if count > 0 {
            AppLogger.info("Resumed \(count) pending download(s) from a previous session")
        } else {
            await processNext()
        }
        return count
    }

    // MARK: - Adoption of finished files (D9)

    /// A non-ready video whose file is already on disk (the success write
    /// failed, the app was killed between "file renamed" and "DB updated", or
    /// an old-scheme file survived) is finalized as ready when the file passes
    /// `MediaValidator`. Safe to call at launch and from verify; skips
    /// videos that have a running download. Spawns ffprobe only while nobody
    /// is watching. Returns how many videos were adopted.
    @discardableResult
    func adoptFinishedDownloads() async -> Int {
        guard let appState = appState,
              let root = appState.settings.downloadFolderPath,
              SettingsService.isDirectory(atPath: root) else { return 0 }
        let mode = ValidationMode(quality: appState.settings.downloadQuality)
        var adopted = 0

        for channel in appState.channels {
            let videosDir = channel.videosPath(rootFolder: root)
            for video in appState.videosForChannel(channel.id)
            where video.downloadState != .ready && !runningVideoIds.contains(video.id) {
                if appState.downloadGate.isWatching { return adopted }

                var candidate: String?
                if !video.localFilePath.isEmpty, LibraryPaths.isPath(video.localFilePath, under: root) {
                    candidate = video.localFilePath
                } else if let found = OutputNaming.adoptExisting(in: videosDir, uuid8: OutputNaming.uuid8(of: video.id)) {
                    candidate = found
                }
                guard let path = candidate,
                      let size = Self.fileSize(atPath: path), size >= MediaValidator.minimumBytes else { continue }

                let verdict = await probe(path: path, registry: serviceProcesses,
                                          expectedDuration: video.durationSeconds > 0 ? video.durationSeconds : nil,
                                          mode: mode)
                guard case .ok(let duration)? = verdict else { continue }
                // The player may have opened during the probe.
                if appState.downloadGate.isWatching { return adopted }
                guard appState.videoById(video.id) != nil else { continue }

                let thumbnailPath = ThumbnailService.thumbnailPath(for: video, channel: channel, rootFolder: root)
                if !FileManager.default.fileExists(atPath: thumbnailPath) {
                    try? FileManager.default.createDirectory(
                        atPath: channel.thumbnailsPath(rootFolder: root), withIntermediateDirectories: true)
                    await extractThumbnail(videoPath: path, outputPath: thumbnailPath, registry: serviceProcesses)
                }
                let hasThumb = FileManager.default.fileExists(atPath: thumbnailPath)
                let version = (appState.videoById(video.id)?.thumbnailVersion ?? 0) + 1
                appState.library.updateVideoDownloadFields(id: video.id) { $0.downloadedAt = Date() }
                do {
                    let applied = try await appState.library.persistDownloadFinalized(
                        id: video.id, path: path, thumbnailPath: hasThumb ? thumbnailPath : "",
                        duration: duration, thumbnailVersion: version, retryDelays: [])
                    guard applied else { continue }
                } catch {
                    AppLogger.error("adoptFinishedDownloads: could not persist \(video.title): \(error.localizedDescription)")
                    pendingFinalizations[video.id] = PendingFinalization(
                        path: path, thumbnailPath: hasThumb ? thumbnailPath : "",
                        duration: duration, thumbnailVersion: version)
                    scheduleFinalizationRetry()
                }
                adopted += 1
                AppLogger.info("Adopted finished download: \(video.title)")
                // A waiting queue entry for it has nothing left to do.
                for item in appState.downloadQueue where item.videoId == video.id && item.state == .waiting {
                    item.state = .completed
                }
                eventHandler?(.completed(video.id))
            }
        }
        return adopted
    }

    // MARK: - Processing Loop

    /// Fills all available download slots up to `maxConcurrent`.
    /// Each slot runs independently — when one finishes it calls back here
    /// to immediately pull the next waiting item off the queue.
    private func processNext() async {
        guard let appState = appState else { return }
        guard !holdStarts else { return }

        // The gate is authoritative and fails closed. Items stay `.waiting`
        // and videos `.queued`; nothing is written.
        guard gateAllowsStart(appState) else { return }

        // No library folder (unplugged drive, offline share): leave items
        // waiting rather than failing them all. The gate's library input
        // (W5b) and `recheckLibraryFolder` call back here once it returns.
        guard let rootFolder = appState.settings.downloadFolderPath,
              SettingsService.isDirectory(atPath: rootFolder) else {
            if !loggedFolderUnavailable {
                AppLogger.error("Downloads paused: library folder is unavailable")
                loggedFolderUnavailable = true
            }
            return
        }
        loggedFolderUnavailable = false

        await sampleFreeSpaceIfNeeded(rootFolder)
        // Re-check after the await: the player may have opened, the window
        // closed, or a suspendAll landed while we were sampling.
        guard !holdStarts, gateAllowsStart(appState) else { return }

        while activeDownloadCount < maxConcurrent {
            if holdStarts || !gateAllowsStart(appState) { break }
            guard let item = appState.downloadQueue.first(where: {
                $0.state == .waiting && !runningVideoIds.contains($0.videoId)
            }) else { break }

            guard let video = appState.videoById(item.videoId),
                  let channel = appState.channelById(video.channelId)
            else {
                // The video was deleted while it sat in the queue.
                item.state = .cancelled
                continue
            }

            // Nothing to do for a video that is already ready (adopted).
            if video.downloadState == .ready {
                item.state = .completed
                continue
            }

            // An id that cannot be a YouTube id never reaches a path or a URL:
            // fail it as permanent without spawning anything.
            guard OutputNaming.isValidYouTubeId(video.youtubeVideoId) else {
                item.state = .failed(error: "Invalid video id")
                applyFailure(videoId: video.id, kind: .permanent, message: "Invalid video id")
                eventHandler?(.error(video.id, "Invalid video id"))
                continue
            }

            // Circuit breaker: asked right before starting, because a granted
            // half-open probe is consumed.
            guard breaker.allowAttempt(now: clock()) else {
                scheduleBreakerWake()
                break
            }

            let ctx = RunContext(
                videoId: video.id,
                youtubeVideoId: video.youtubeVideoId,
                channelId: channel.id,
                rootFolder: rootFolder,
                videosDir: channel.videosPath(rootFolder: rootFolder),
                thumbsDir: channel.thumbnailsPath(rootFolder: rootFolder),
                thumbnailPath: ThumbnailService.thumbnailPath(for: video, channel: channel, rootFolder: rootFolder),
                uuid8: OutputNaming.uuid8(of: video.id),
                quality: appState.settings.downloadQuality
            )
            item.state = .active
            item.phase = .waiting
            item.stopRequest = .none
            item.runGeneration += 1
            item.progress = video.downloadProgress
            activeDownloadCount += 1
            runningVideoIds.insert(video.id)
            item.task = Task { [weak self] in
                await self?.run(item, ctx: ctx)
            }
        }
    }

    private func gateAllowsStart(_ appState: AppState) -> Bool {
        let verdict = appState.downloadGate.evaluateNow()
        if verdict.allowsDownloads {
            loggedGateKind = nil
            return true
        }
        let kind = DownloadGate.describe(verdict).kind
        if loggedGateKind != kind {
            AppLogger.info("Downloads held: \(kind)")
            loggedGateKind = kind
        }
        return false
    }

    /// Free-space sample for the gate: at most once per minute, off the main
    /// thread (a hung network volume must not freeze the UI).
    private func sampleFreeSpaceIfNeeded(_ root: String) async {
        let now = clock()
        if let last = lastFreeSample, now.timeIntervalSince(last) < freeSpaceSampleInterval { return }
        lastFreeSample = now
        let free: Int64?
        if let provider = freeBytesProvider {
            free = provider(root)
        } else {
            free = await Task.detached(priority: .utility) { Self.freeBytes(atPath: root) }.value
        }
        appState?.downloadGate.setFreeBytes(free)
    }

    private nonisolated static func freeBytes(atPath path: String) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path),
              let free = attrs[.systemFreeSize] as? NSNumber else { return nil }
        return free.int64Value
    }

    /// When the breaker is open, nothing is waiting on a timer: arm one so the
    /// queue resumes by itself when the probe becomes due.
    private func scheduleBreakerWake() {
        guard let until = breaker.opensAgainAt() else { return }
        breakerWakeTask?.cancel()
        let delay = max(1, until.timeIntervalSince(clock()))
        breakerWakeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.processNext()
        }
    }

    private func trimFinishedEntries() {
        guard let appState = appState else { return }
        let finished = appState.downloadQueue.filter { !$0.isLive }
        guard finished.count > maxFinishedEntries else { return }
        let excess = finished.count - maxFinishedEntries
        var removed = 0
        appState.downloadQueue.removeAll { item in
            guard !item.isLive, removed < excess else { return false }
            removed += 1
            return true
        }
    }

    // MARK: - One run (Task body)

    /// The body of an item's Task: runs the download, maps every way it can
    /// end onto exactly one outcome, releases the slot, then fills it.
    private func run(_ item: DownloadQueueItem, ctx: RunContext) async {
        var cleanup = false
        do {
            try await downloadVideo(item: item, ctx: ctx)
        } catch {
            cleanup = handleRunError(error, item: item, ctx: ctx)
        }

        item.task = nil
        item.phase = .waiting
        if item.state == .active { item.state = .waiting }   // defensive: never leave a slot-less "active"
        runningVideoIds.remove(ctx.videoId)
        activeDownloadCount = max(0, activeDownloadCount - 1)
        trimFinishedEntries()

        // A delete request that arrived after the work was done (during the
        // final write) still has to clean up.
        if cleanup || item.stopRequest == .delete {
            await cleanupArtifacts(ctx)
        }
        await processNext() // fill the freed slot immediately
    }

    /// Maps a thrown error to its outcome. Returns true when the video's
    /// files must be cleaned up (the video is gone).
    private func handleRunError(_ error: Error, item: DownloadQueueItem, ctx: RunContext) -> Bool {
        let request: DownloadStopRequest
        if !item.stopRequest.isNone {
            request = item.stopRequest
        } else if let stopped = error as? DownloadStopped {
            request = stopped.request
        } else {
            request = .none
        }

        switch request {
        case .suspend(let reason):
            // Pause is not failure: item waiting, video queued, progress and
            // `.part` kept, NO error, NO toast.
            item.state = .waiting
            item.phase = .waiting
            breaker.recordFailure(.cancelled, now: clock())   // releases a half-open probe
            guard appState?.library.persistDownloadQueued(id: ctx.videoId, keepProgress: true) == true else {
                item.state = .cancelled
                return true
            }
            AppLogger.info("Download paused (\(reason)): \(item.videoTitle)")
            eventHandler?(.paused(ctx.videoId))
            return false

        case .cancel:
            item.state = .cancelled
            breaker.recordFailure(.cancelled, now: clock())
            parkCancelled(videoId: ctx.videoId)
            AppLogger.info("Download cancelled: \(item.videoTitle)")
            return false

        case .delete:
            item.state = .cancelled
            breaker.recordFailure(.cancelled, now: clock())
            AppLogger.info("Download stopped, video removed: \(item.videoTitle)")
            return true

        case .none:
            let failure = (error as? DownloadAttemptFailure) ?? Self.classifyUnexpected(error)
            return handleFailure(failure, item: item, ctx: ctx)
        }
    }

    private static func classifyUnexpected(_ error: Error) -> DownloadAttemptFailure {
        let text = error.localizedDescription
        let kind = DownloadFailureClassifier.classify(errorLines: [text], exitCode: nil, wasStalled: false)
        return DownloadAttemptFailure(kind: kind, message: DownloadFailureClassifier.userMessage(for: kind, errorLines: [text]))
    }

    /// Failure bookkeeping for one finished attempt. Returns true when the
    /// video no longer exists (its files should be cleaned).
    private func handleFailure(_ failure: DownloadAttemptFailure, item: DownloadQueueItem, ctx: RunContext) -> Bool {
        let now = clock()
        AppLogger.error("Download failed [\(failure.kind.rawValue)]: \(item.videoTitle) — \(failure.message)")

        if failure.kind == .environment {
            // The machine is at fault (disk full, volume gone, tool missing),
            // not the video: it stays queued, the breaker holds the queue.
            breaker.recordFailure(.environment, now: now)
            item.state = .waiting
            guard appState?.library.persistDownloadQueued(id: ctx.videoId, keepProgress: true) == true else {
                item.state = .cancelled
                return true
            }
            scheduleBreakerWake()
            eventHandler?(.paused(ctx.videoId))
            return false
        }

        item.state = .failed(error: failure.message)
        if failure.kind == .corrupt {
            appState?.library.updateVideoDownloadFields(id: ctx.videoId) { $0.downloadProgress = 0 }
        }
        guard applyFailure(videoId: ctx.videoId, kind: failure.kind, message: failure.message) else {
            return true
        }
        eventHandler?(.error(ctx.videoId, failure.message))
        return false
    }

    /// Counts the attempt, schedules the retry (RetryPolicy), persists it and
    /// feeds the breaker. False when the video is gone.
    @discardableResult
    private func applyFailure(videoId: UUID, kind: DownloadFailureKind, message: String) -> Bool {
        guard let appState = appState else { return false }
        let now = clock()
        let attempts = (appState.videoById(videoId)?.attemptCount ?? 0) + 1
        let next = policy.nextAttempt(kind: kind, attemptCount: attempts, now: now)
        breaker.recordFailure(kind, now: now)
        return appState.library.persistDownloadFailed(
            id: videoId, kind: kind.rawValue, message: message,
            attemptCount: attempts, lastAttemptAt: now, nextAttemptAt: next)
    }

    private func parkCancelled(videoId: UUID) {
        guard let appState = appState else { return }
        let attempts = appState.videoById(videoId)?.attemptCount ?? 0
        appState.library.persistDownloadFailed(
            id: videoId, kind: DownloadFailureKind.cancelled.rawValue,
            message: DownloadFailureClassifier.userMessage(for: .cancelled, errorLines: []),
            attemptCount: attempts, lastAttemptAt: clock(), nextAttemptAt: nil)
    }

    /// Removes everything a download of this video left behind (`.part`,
    /// `.ytdl`, fragments, the final file, thumbnails). Only touches files that
    /// belong to the video's uuid8 and pass the containment/regular-file check;
    /// never creates a directory (a deleted channel folder stays deleted).
    private func cleanupArtifacts(_ ctx: RunContext) async {
        let videosDir = ctx.videosDir, thumbnailPath = ctx.thumbnailPath
        let uuid8 = ctx.uuid8, roots = [ctx.rootFolder]
        let removed = await Task.detached(priority: .utility) { () -> Int in
            var count = 0
            if let names = try? FileManager.default.contentsOfDirectory(atPath: videosDir) {
                for name in names where OutputNaming.belongsToVideo(fileName: name, uuid8: uuid8) {
                    let path = (videosDir as NSString).appendingPathComponent(name)
                    if LibraryPaths.isSafeToDelete(path: path, roots: roots),
                       (try? FileManager.default.removeItem(atPath: path)) != nil { count += 1 }
                }
            }
            if LibraryPaths.isSafeToDelete(path: thumbnailPath, roots: roots),
               (try? FileManager.default.removeItem(atPath: thumbnailPath)) != nil { count += 1 }
            return count
        }.value
        AppLogger.info("Cleaned \(removed) leftover file(s) of a removed download")
    }

    // MARK: - Checkpoints

    /// Throws `DownloadStopped` when this item must stop. Called before the
    /// title fetch, after it, before `createDirectory`, immediately before and
    /// after spawning, after exit, before ffprobe, before thumbnail work and
    /// before finalizing (D4). Also re-reads the gate, so a timer that lagged
    /// can never let work continue outside the window.
    private func checkpoint(_ item: DownloadQueueItem) throws {
        if !item.stopRequest.isNone { throw DownloadStopped(request: item.stopRequest) }
        guard let appState = appState else {
            item.requestStop(.suspend(reason: "service released"))
            throw DownloadStopped(request: item.stopRequest)
        }
        // The video was removed behind our back.
        if appState.videoById(item.videoId) == nil {
            item.requestStop(.delete)
            throw DownloadStopped(request: item.stopRequest)
        }
        let verdict = appState.downloadGate.evaluateNow()
        if verdict.allowsDownloads { return }
        // A running mux may finish when only the window closed.
        if case .closedOutsideWindow = verdict, item.phase == .merging || item.phase == .finalizing { return }
        item.requestStop(.suspend(reason: DownloadGate.describe(verdict).kind))
        throw DownloadStopped(request: item.stopRequest)
    }

    // MARK: - Single Video Download

    /// One attempt. Returns normally only after the video is ready (state
    /// `.completed`, event sent). Every other ending is a throw that
    /// `handleRunError` maps.
    private func downloadVideo(item: DownloadQueueItem, ctx: RunContext) async throws {
        guard let appState = appState else { throw DownloadStopped(request: .suspend(reason: "service released")) }
        let library = appState.library

        try checkpoint(item)
        guard let video = appState.videoById(ctx.videoId) else {
            item.requestStop(.delete)
            throw DownloadStopped(request: .delete)
        }

        // ── Title: ONLY for the "Video <id>" placeholder ─────────────────────
        // Sync supplies real titles; a redundant extraction doubles the request
        // count (more 429s). The title never affects the file name.
        var fetchedTitle: String?
        if Self.isPlaceholderTitle(video.title, youtubeId: ctx.youtubeVideoId) {
            item.phase = .fetchingTitle
            let title = await fetchVideoTitle(videoId: ctx.youtubeVideoId, registry: item.processes)
            try checkpoint(item)
            if !title.isEmpty, title != video.title {
                fetchedTitle = title
                item.videoTitle = title
            }
        }

        // ── Reserve the output path ONCE (D6) ────────────────────────────────
        // adopted in-flight old-scheme file > previously reserved path under
        // this channel's videos folder > the planned `<id>-<uuid8>.mp4`.
        let outputPath: String
        if let adopted = OutputNaming.adoptExisting(in: ctx.videosDir, uuid8: ctx.uuid8) {
            outputPath = adopted
        } else if !video.localFilePath.isEmpty, LibraryPaths.isPath(video.localFilePath, under: ctx.videosDir) {
            outputPath = video.localFilePath
        } else if let planned = OutputNaming.plannedPath(youtubeId: ctx.youtubeVideoId, uuid: ctx.videoId, in: ctx.videosDir) {
            outputPath = planned
        } else {
            throw DownloadAttemptFailure(kind: .permanent, message: "Invalid video id")
        }
        // Memory first, then the ordered column-scoped write: the reserved
        // path survives a crash from here on.
        guard library.persistDownloadStarted(id: ctx.videoId, reservedPath: outputPath, title: fetchedTitle) else {
            item.requestStop(.delete)
            throw DownloadStopped(request: .delete)
        }
        item.phase = .downloading

        // ── Directories ──────────────────────────────────────────────────────
        try checkpoint(item)
        // Never recreate a vanished library root (unplugged volume).
        guard SettingsService.isDirectory(atPath: ctx.rootFolder) else {
            throw DownloadAttemptFailure(kind: .environment, message: "Library folder not found")
        }
        do {
            try FileManager.default.createDirectory(atPath: ctx.videosDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: ctx.thumbsDir, withIntermediateDirectories: true)
        } catch {
            throw DownloadAttemptFailure(kind: .environment, message: "Cannot create the channel folder: \(error.localizedDescription)")
        }

        // ── Spawn yt-dlp ─────────────────────────────────────────────────────
        let ytDlp = findYtDlp()
        let arguments: [String]
        do {
            arguments = try YtDlpArguments.download(videoId: ctx.youtubeVideoId, outputPath: outputPath, quality: ctx.quality)
        } catch {
            throw DownloadAttemptFailure(kind: .permanent, message: "Invalid video id")
        }
        let errorLines = ErrorLineCollector()
        let progress = ProgressTracker()
        let inactivityTimeout = downloadInactivityTimeout
        let generation = item.runGeneration
        let store = processStore
        let registry = item.processes

        try checkpoint(item)   // immediately before spawning

        var trackedPid: pid_t?
        let exitCode: Int32 = await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
            let once = ExitOnce(cont)
            let process = ShellRunner.stream(
                ytDlp, args: arguments,
                inactivityTimeout: inactivityTimeout,
                registry: registry
            ) { [weak self, weak item] line in
                errorLines.record(line)
                guard let update = progress.consume(line) else { return }
                Task { @MainActor in
                    self?.applyProgress(update, item: item, generation: generation)
                }
            } onCompletion: { code in
                once.resume(code)
            }
            // `processIdentifier` of a process that never launched is invalid:
            // only a running one is tracked (and untracked after the await).
            if process.isRunning {
                trackedPid = process.processIdentifier
                store.track(process, outputPath: outputPath)
                Self.watchForMissedCompletion(of: process, once: once)
            }
            // A stop that arrived while we were spawning: terminate at once.
            if !item.stopRequest.isNone || !appState.downloadGate.evaluateNow().allowsDownloads {
                registry.terminateAll()
            }
        }
        if let pid = trackedPid { store.remove(pid: pid) }

        // ── After exit ───────────────────────────────────────────────────────
        // Past this point only local work remains (probe, thumbnail, write):
        // for the window-closing grace that counts as finalizing.
        if exitCode == 0 { item.phase = .finalizing }
        try checkpoint(item)

        if exitCode != 0 {
            let lines = errorLines.lines
            let kind = DownloadFailureClassifier.classify(
                errorLines: lines, exitCode: exitCode, wasStalled: exitCode == ShellRunner.stalledExitCode)
            throw DownloadAttemptFailure(kind: kind, message: DownloadFailureClassifier.userMessage(for: kind, errorLines: lines))
        }
        guard FileManager.default.fileExists(atPath: outputPath) else {
            throw DownloadAttemptFailure(kind: .transient, message: "yt-dlp reported success but no file was written")
        }

        // ── Validation (D8) ──────────────────────────────────────────────────
        try checkpoint(item)   // before ffprobe
        let current = appState.videoById(ctx.videoId) ?? video
        let verdict = try await validate(
            path: outputPath, item: item,
            expectedDuration: current.durationSeconds > 0 ? current.durationSeconds : nil,
            mode: ValidationMode(quality: ctx.quality))
        try checkpoint(item)
        let duration: Double
        switch verdict {
        case .ok(let probed):
            duration = probed
        case .rejected:
            removeRejectedFile(at: outputPath, ctx: ctx)
            throw DownloadAttemptFailure(kind: .corrupt, message: verdict.failureMessage ?? "Downloaded file failed validation")
        }

        // ── Thumbnail (never fails the download) ─────────────────────────────
        try checkpoint(item)   // before thumbnail work
        // yt-dlp writes the thumbnail next to the video as <videoBase>.<ext>.
        // Move it to thumbnailPath so the UI can find it via the standard path.
        // YouTube serves WebP; --convert-thumbnails jpg converts it, but we
        // check both extensions in case ffmpeg wasn't available for conversion.
        let videoBase = (outputPath as NSString).deletingPathExtension
        let ytThumbCandidates = [videoBase + ".jpg", videoBase + ".webp", videoBase + ".png"]
        for src in ytThumbCandidates where FileManager.default.fileExists(atPath: src) {
            try? FileManager.default.removeItem(atPath: ctx.thumbnailPath) // clear any old thumbnail
            try? FileManager.default.moveItem(atPath: src, toPath: ctx.thumbnailPath)
            AppLogger.info("Thumbnail moved from yt-dlp for \(ctx.youtubeVideoId)")
            break
        }
        // Remove any leftover sibling thumbnails so the videos folder only
        // holds videos.
        for src in ytThumbCandidates where FileManager.default.fileExists(atPath: src) {
            try? FileManager.default.removeItem(atPath: src)
        }
        // Fall back to ffmpeg frame extraction only if yt-dlp didn't produce a
        // thumbnail (killable; a failure here is ignored).
        if !FileManager.default.fileExists(atPath: ctx.thumbnailPath) {
            AppLogger.info("Falling back to ffmpeg thumbnail for \(ctx.youtubeVideoId)")
            await extractThumbnail(videoPath: outputPath, outputPath: ctx.thumbnailPath, registry: item.processes)
        }

        // ── Finalize (D9) ────────────────────────────────────────────────────
        try checkpoint(item)   // before finalize
        item.phase = .finalizing
        let hasThumbnail = FileManager.default.fileExists(atPath: ctx.thumbnailPath)
        let thumbnailVersion = (appState.videoById(ctx.videoId)?.thumbnailVersion ?? 0) + 1
        let thumbnailPath = hasThumbnail ? ctx.thumbnailPath : ""
        library.updateVideoDownloadFields(id: ctx.videoId) { $0.downloadedAt = Date() }
        do {
            // Mutates the CURRENT stored video (PS-05), flips memory to ready
            // first, then awaits the ordered write (retries 1/2/4 s).
            let applied = try await library.persistDownloadFinalized(
                id: ctx.videoId, path: outputPath, thumbnailPath: thumbnailPath,
                duration: duration, thumbnailVersion: thumbnailVersion)
            guard applied else {
                item.requestStop(.delete)
                throw DownloadStopped(request: .delete)
            }
        } catch let stopped as DownloadStopped {
            throw stopped
        } catch {
            // The file is good and memory says ready. A database error is NOT a
            // download failure: keep everything, retry the write in the
            // background, adopt the file at the next launch otherwise.
            AppLogger.error("Finalizing \(item.videoTitle): database write failed (\(error.localizedDescription)); will retry")
            pendingFinalizations[ctx.videoId] = PendingFinalization(
                path: outputPath, thumbnailPath: thumbnailPath, duration: duration, thumbnailVersion: thumbnailVersion)
            scheduleFinalizationRetry()
        }

        item.progress = 1.0
        item.state = .completed
        item.phase = .waiting
        lastFinishedAt = clock()
        breaker.recordSuccess()
        AppLogger.info("Download completed: \(item.videoTitle)")
        eventHandler?(.completed(ctx.videoId))
    }

    /// ShellRunner reports completion only after the process exited AND both
    /// pipes reached EOF. On swift-corelibs-foundation (Linux) a process that
    /// exits almost immediately can miss that EOF and the report arrives only
    /// at ShellRunner's 15 s safety net. A slot must not be held that long for
    /// a process that is already dead, so if the process has been gone for a
    /// few seconds without a completion we report its exit status ourselves
    /// (the first report wins, the late one is dropped).
    private nonisolated static func watchForMissedCompletion(of process: Process, once: ExitOnce) {
        Task.detached {
            var exitedAt: Date?
            while !once.isResumed {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if process.isRunning { exitedAt = nil; continue }
                let since = exitedAt ?? Date()
                exitedAt = since
                if Date().timeIntervalSince(since) > 3 {
                    once.resume(process.terminationStatus)
                    return
                }
            }
        }
    }

    /// Applies one progress/phase update on the main actor. Late updates from
    /// an earlier run, or after a stop was requested, are dropped (PS-21).
    private func applyProgress(_ update: ProgressTracker.Update, item: DownloadQueueItem?, generation: Int) {
        guard let item, item.runGeneration == generation,
              item.state == .active, item.stopRequest.isNone else { return }
        if update.merging, item.phase == .downloading || item.phase == .fetchingTitle { item.phase = .merging }
        guard let p = update.progress else { return }
        item.progress = p
        appState?.library.updateVideoDownloadFields(id: item.videoId) { v in
            if v.downloadState == .downloading { v.downloadProgress = p }
        }
        eventHandler?(.progress(item.videoId, p))
    }

    // MARK: - Validation

    /// ffprobe + `MediaValidator` for the item's file. Killable through the
    /// item's registry. A probe that was killed on purpose is a stop, never a
    /// verdict; a timeout or missing ffprobe is not evidence of a bad file.
    private func validate(path: String, item: DownloadQueueItem, expectedDuration: Double?,
                          mode: ValidationMode) async throws -> MediaValidator.Verdict {
        do {
            let output = try await ShellRunner.run(
                findFfprobe(), args: MediaValidator.ffprobeArguments(for: path),
                timeout: 15, registry: item.processes)
            return MediaValidator.evaluate(ffprobeOutput: Data(output.utf8), expectedDuration: expectedDuration, mode: mode)
        } catch ShellError.nonZeroExit {
            // ffprobe could not read the file: that IS a rejection.
            return MediaValidator.evaluate(ffprobeOutput: nil, expectedDuration: expectedDuration, mode: mode)
        } catch ShellError.launchFailed {
            throw DownloadAttemptFailure(kind: .environment, message: "ffprobe could not be launched. Check Settings → Dependencies.")
        } catch ShellError.timedOut {
            throw DownloadAttemptFailure(kind: .transient, message: "Could not verify the downloaded file (ffprobe timed out).")
        } catch {
            // Killed (cancelled) or any other interruption: if a stop was
            // requested this throws it; otherwise it is inconclusive and the
            // file is kept for the next attempt.
            try checkpoint(item)
            throw DownloadAttemptFailure(kind: .transient, message: "Verification was interrupted.")
        }
    }

    /// ffprobe for adoption (not tied to an item). nil = inconclusive.
    private func probe(path: String, registry: ProcessRegistry, expectedDuration: Double?,
                       mode: ValidationMode) async -> MediaValidator.Verdict? {
        do {
            let output = try await ShellRunner.run(
                findFfprobe(), args: MediaValidator.ffprobeArguments(for: path),
                timeout: 15, registry: registry)
            return MediaValidator.evaluate(ffprobeOutput: Data(output.utf8), expectedDuration: expectedDuration, mode: mode)
        } catch ShellError.nonZeroExit {
            return MediaValidator.evaluate(ffprobeOutput: nil, expectedDuration: expectedDuration, mode: mode)
        } catch {
            return nil
        }
    }

    /// Deletes a file that failed validation, plus zero-byte leftovers of the
    /// same video, so the next attempt starts clean.
    private func removeRejectedFile(at path: String, ctx: RunContext) {
        if LibraryPaths.isSafeToDelete(path: path, roots: [ctx.rootFolder]) {
            try? FileManager.default.removeItem(atPath: path)
        }
        if let names = try? FileManager.default.contentsOfDirectory(atPath: ctx.videosDir) {
            for name in names where OutputNaming.belongsToVideo(fileName: name, uuid8: ctx.uuid8) {
                let leftover = (ctx.videosDir as NSString).appendingPathComponent(name)
                if Self.fileSize(atPath: leftover) == 0, LibraryPaths.isSafeToDelete(path: leftover, roots: [ctx.rootFolder]) {
                    try? FileManager.default.removeItem(atPath: leftover)
                }
            }
        }
    }

    private nonisolated static func fileSize(atPath path: String) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = attrs[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    // MARK: - Deferred success write

    private func scheduleFinalizationRetry() {
        guard finalizationRetryTask == nil else { return }
        let delays = finalizationRetryDelays
        finalizationRetryTask = Task { [weak self] in
            for delay in delays {
                try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
                guard let self else { return }
                await self.retryPendingFinalizations()
                if self.pendingFinalizations.isEmpty { break }
            }
            self?.finalizationRetryTask = nil
        }
    }

    /// Re-attempts every success write that failed earlier. A pending write
    /// that still fails stays pending (and is adopted at the next launch).
    func retryPendingFinalizations() async {
        guard let appState = appState else { return }
        for (id, record) in pendingFinalizations {
            do {
                _ = try await appState.library.persistDownloadFinalized(
                    id: id, path: record.path, thumbnailPath: record.thumbnailPath,
                    duration: record.duration, thumbnailVersion: record.thumbnailVersion, retryDelays: [])
                pendingFinalizations[id] = nil
                AppLogger.info("Deferred finalize written for video \(id)")
            } catch {
                AppLogger.error("Deferred finalize still failing for video \(id): \(error.localizedDescription)")
            }
        }
    }

    /// Number of success writes still waiting for the database (tests, diagnostics).
    var pendingFinalizationCount: Int { pendingFinalizations.count }

    // MARK: - Helpers

    /// `Video <id>` (what bulk add and the bridge store before a real title is
    /// known) or empty.
    private static func isPlaceholderTitle(_ title: String, youtubeId: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t == "Video \(youtubeId)"
    }

    // M4 fix: Resolve via `which` (honors $PATH, MacPorts, nix, custom prefixes)
    // and cache the result. Cache is seeded eagerly by resolveToolPaths() and
    // populated lazily otherwise; sync findX() returns the cached value or the
    // fallback path so call sites inside downloadVideo() stay synchronous.
    private var cachedYtDlpPath: String?
    private var cachedFfprobePath: String?
    private var cachedFfmpegPath: String?

    private func findYtDlp() -> String {
        if let override = toolOverrides.ytDlp { return override }
        if let cached = cachedYtDlpPath { return cached }
        let fallback = ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp"]
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "yt-dlp"
        cachedYtDlpPath = fallback
        return fallback
    }

    private func findFfprobe() -> String {
        if let override = toolOverrides.ffprobe { return override }
        if let cached = cachedFfprobePath { return cached }
        let fallback = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"]
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "ffprobe"
        cachedFfprobePath = fallback
        return fallback
    }

    private func findFfmpeg() -> String {
        if let override = toolOverrides.ffmpeg { return override }
        if let cached = cachedFfmpegPath { return cached }
        let fallback = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "ffmpeg"
        cachedFfmpegPath = fallback
        return fallback
    }

    /// Resolves yt-dlp / ffprobe / ffmpeg through `which` so non-standard
    /// installs (pipx, MacPorts, nix) work. Called at launch and after a
    /// dependency check; safe to call repeatedly.
    func resolveToolPaths() async {
        cachedYtDlpPath = await ShellRunner.resolveBinary("yt-dlp", fallbacks: [
            "/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp",
        ])
        cachedFfprobePath = await ShellRunner.resolveBinary("ffprobe", fallbacks: [
            "/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe",
        ])
        cachedFfmpegPath = await ShellRunner.resolveBinary("ffmpeg", fallbacks: [
            "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg",
        ])
    }

    /// ffmpeg single-frame thumbnail, killable through `registry`. Same
    /// arguments as `ThumbnailService.extract` (seek 1 s so sub-5-second clips
    /// work); inlined here because that type's spawn cannot be registered.
    /// Failure is ignored: a missing thumbnail never fails a download.
    private func extractThumbnail(videoPath: String, outputPath: String, registry: ProcessRegistry) async {
        _ = try? await ShellRunner.run(findFfmpeg(), args: [
            "-y", "-i", videoPath, "-ss", "1", "-vframes", "1", "-q:v", "2", outputPath,
        ], timeout: 30, registry: registry)
    }

    /// Fetches the YouTube video title without downloading any video data.
    /// Returns "" on failure (or when stopped) so callers fall back to the
    /// existing title. Killable through `registry`.
    private func fetchVideoTitle(videoId: String, registry: ProcessRegistry) async -> String {
        guard let args = try? YtDlpArguments.title(videoId: videoId) else { return "" }
        let output = try? await ShellRunner.run(findYtDlp(), args: args, timeout: 90, registry: registry)
        let raw = output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // yt-dlp outputs "NA" when a field is unavailable
        guard !raw.isEmpty, raw != "NA" else { return "" }
        // Decode any residual HTML entities yt-dlp may leave in titles
        // (e.g. &amp; → & , &quot; → " , &#39; → ')
        return raw.htmlEntityDecoded
    }
}

// MARK: - Error line collector
//
// Keeps the last few "ERROR:" lines yt-dlp printed so a failed download
// shows *why* it failed ("Video unavailable", "Sign in to confirm your
// age", …) instead of a generic "yt-dlp download failed" — plus up to three
// WARNING lines that predict a stale yt-dlp (missing JavaScript runtime,
// nsig / signature trouble), which the classifier uses for `toolOutdated`.

final class ErrorLineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [String] = []
    private var warnings: [String] = []

    func record(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if trimmed.hasPrefix("ERROR") || lower.contains("error:") || lower.contains("no space left")
            || lower.contains("[errno") {
            lock.lock()
            errors.append(trimmed)
            if errors.count > 3 { errors.removeFirst(errors.count - 3) }
            lock.unlock()
        } else if trimmed.hasPrefix("WARNING"),
                  lower.contains("javascript runtime") || lower.contains("nsig") || lower.contains("signature") {
            lock.lock()
            warnings.append(trimmed)
            if warnings.count > 3 { warnings.removeFirst(warnings.count - 3) }
            lock.unlock()
        }
    }

    /// Warnings first, errors last (the classifier's user message prefers the
    /// last line).
    var lines: [String] {
        lock.lock(); defer { lock.unlock() }
        return warnings + errors
    }

    var summary: String {
        let all = lines
        if all.isEmpty { return "yt-dlp download failed" }
        return all.joined(separator: " · ").replacingOccurrences(of: "ERROR: ", with: "")
    }
}

/// Resumes a continuation exactly once, from whichever of the real completion
/// and the exited-process fallback arrives first.
final class ExitOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int32, Never>?

    init(_ continuation: CheckedContinuation<Int32, Never>) { self.continuation = continuation }

    var isResumed: Bool { lock.lock(); defer { lock.unlock() }; return continuation == nil }

    func resume(_ code: Int32) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: code)
    }
}

// MARK: - Progress tracker
//
// Thread-safe parser for yt-dlp output lines. Progress is monotonic within one
// attempt (a fresh tracker per attempt resets it): yt-dlp prints 0→100 % once
// per stream (video, then audio), which would otherwise make a bar run
// backwards. It is capped just below 100 % so "complete" is only ever shown
// once the file is validated and written. Emission is throttled to 2/sec
// because every update triggers a React re-render; merge markers always pass.

final class ProgressTracker: @unchecked Sendable {
    struct Update: Equatable {
        var progress: Double?
        var merging: Bool
    }

    static let maxDisplayedProgress = 0.99
    private let lock = NSLock()
    private var high = 0.0
    private var lastEmit: Date?
    private var announcedMerge = false
    private let minInterval: TimeInterval

    init(minInterval: TimeInterval = 0.5) { self.minInterval = minInterval }

    func consume(_ line: String, now: Date = Date()) -> Update? {
        let merging = Self.isMergeLine(line)
        let parsed = Self.parseProgress(from: line)
        guard merging || parsed != nil else { return nil }

        lock.lock(); defer { lock.unlock() }
        var update = Update(progress: nil, merging: false)
        if merging && !announcedMerge {
            announcedMerge = true
            update.merging = true
        }
        if let p = parsed {
            let capped = min(p, Self.maxDisplayedProgress)
            if capped > high, lastEmit.map({ now.timeIntervalSince($0) >= minInterval }) ?? true {
                high = capped
                lastEmit = now
                update.progress = capped
            }
        }
        return (update.merging || update.progress != nil) ? update : nil
    }

    /// yt-dlp format: "[download]  45.6% of ..." → 0.456.
    static func parseProgress(from line: String) -> Double? {
        guard line.contains("[download]"), line.contains("%") else { return nil }
        let parts = line.components(separatedBy: "%")
        guard let first = parts.first else { return nil }
        let digits = first.components(separatedBy: .whitespaces).last ?? ""
        guard let pct = Double(digits), pct.isFinite, pct >= 0 else { return nil }
        return min(pct / 100.0, 1.0)
    }

    /// Lines yt-dlp prints when it starts muxing/remuxing locally.
    static func isMergeLine(_ line: String) -> Bool {
        line.contains("[Merger]") || line.contains("[VideoRemuxer]")
            || line.contains("[ExtractAudio]") || line.contains("[FixupM3u8]")
    }
}
