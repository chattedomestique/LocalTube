import Foundation

// MARK: - Library Maintenance
//
// Everything that reconciles the database with what is actually on disk:
//
//   • verify()   — "Rescan": confirm every ready video's file still exists,
//                  heal paths after a folder move, regenerate lost
//                  thumbnails, re-queue videos whose files vanished, and
//                  report orphaned / partial files.
//   • relocate() — move the library to a new folder (physically moving the
//                  files), adopt a folder the user already moved by hand,
//                  or simply switch the download target for new videos.
//   • delete helpers — remove a video's or a channel's files from disk when
//                  the user deletes them in the app (previously nothing was
//                  deleted and the UI merely claimed it was).
//
// Filesystem walking runs off the main actor; state mutation is applied
// back on the main actor through AppState / LibraryStore.

struct LibraryScanResult: Sendable {
    var scannedAt = Date()
    var folderAvailable = true
    var totalVideos = 0
    var readyVideos = 0
    /// Ready videos whose stored path was stale but whose file was found
    /// under the current root (folder moved) — paths rewritten.
    var healedPaths = 0
    /// Ready videos whose file could not be found anywhere (a stub too small
    /// to be media counts here too, see `damagedFiles`).
    var missingFiles = 0
    /// Ready videos whose file exists but is smaller than anything that could
    /// be media (a 0-byte leftover of a crash or a full disk). Counted in
    /// `missingFiles` as well, so they re-download like a vanished file and
    /// obey the same mass-missing hold (CG-6).
    var damagedFiles = 0
    /// Missing videos put back into the download queue.
    var requeued = 0
    var thumbnailsQueuedForRegeneration = 0
    /// Files inside channel folders that no video/channel references.
    var orphanFiles = 0
    var orphanBytes: Int64 = 0
    /// yt-dlp leftovers (.part / .ytdl) not belonging to a live download.
    var partialFiles = 0
    var bannersHealed = 0
    /// Non-ready videos whose finished file was found at its reserved path
    /// and promoted to ready (D9).
    var adoptedDownloads = 0
    /// True when too many files were missing to be believable (volume swap,
    /// renamed folder): nothing was re-queued and no state was changed.
    var requeueHeld = false
    var errors: [String] = []

    func bridgePayload() -> [String: Any] {
        [
            "scannedAt": ISO8601DateFormatter().string(from: scannedAt),
            "folderAvailable": folderAvailable,
            "totalVideos": totalVideos,
            "readyVideos": readyVideos,
            "healedPaths": healedPaths,
            "missingFiles": missingFiles,
            "damagedFiles": damagedFiles,
            "requeued": requeued,
            "thumbnailsQueuedForRegeneration": thumbnailsQueuedForRegeneration,
            "orphanFiles": orphanFiles,
            "orphanBytes": orphanBytes,
            "partialFiles": partialFiles,
            "bannersHealed": bannersHealed,
            "adoptedDownloads": adoptedDownloads,
            "requeueHeld": requeueHeld,
            "errors": errors,
        ]
    }
}

enum LibraryRelocationMode: String, Sendable {
    /// Physically move every channel folder into the new root.
    case move
    /// The files are already in the new root (user moved them in Finder).
    /// Re-point the database at them.
    case adopt
    /// Keep existing files where they are; only new downloads go to the
    /// new root. The old root stays a "known root" so its thumbnails keep
    /// serving.
    case switchOnly = "switch"
}

struct LibraryFolderAnalysis: Sendable {
    var path: String
    var exists = false
    var writable = false
    var isCurrentRoot = false
    var isInsideCurrentRoot = false
    var containsCurrentRoot = false
    /// Channel folders from this library already present in the folder.
    var matchingChannelFolders = 0
    var totalChannels = 0
    var libraryVideoCount = 0
    var libraryReadyCount = 0
    var freeBytes: Int64 = 0
    var libraryBytes: Int64 = 0
    /// True when the CURRENT library root exists and is a directory right now.
    /// A move needs it: with the drive unplugged there is nothing to move, and
    /// pretending otherwise would rewrite every stored path (BA-1).
    var currentRootReachable = false

    var canMove: Bool {
        exists && writable && currentRootReachable
            && !isCurrentRoot && !isInsideCurrentRoot && !containsCurrentRoot
    }
    var canAdopt: Bool { exists && matchingChannelFolders > 0 && !isCurrentRoot }

    func bridgePayload() -> [String: Any] {
        [
            "path": path,
            "exists": exists,
            "writable": writable,
            "isCurrentRoot": isCurrentRoot,
            "isInsideCurrentRoot": isInsideCurrentRoot,
            "containsCurrentRoot": containsCurrentRoot,
            "matchingChannelFolders": matchingChannelFolders,
            "totalChannels": totalChannels,
            "libraryVideoCount": libraryVideoCount,
            "libraryReadyCount": libraryReadyCount,
            "freeBytes": freeBytes,
            "libraryBytes": libraryBytes,
            "currentRootReachable": currentRootReachable,
            "canMove": canMove,
            "canAdopt": canAdopt,
        ]
    }
}

struct LibraryRelocationResult: Sendable {
    var ok = false
    var mode: LibraryRelocationMode
    var newRoot: String
    var movedChannels = 0
    var rewrittenPaths = 0
    var failedChannels: [String] = []
    /// Files that exist in both the old and the new folder with different
    /// contents. Both copies were kept (F11); at most 20 are listed.
    var conflicts: [String] = []
    var message = ""

    func bridgePayload() -> [String: Any] {
        [
            "ok": ok,
            "mode": mode.rawValue,
            "newRoot": newRoot,
            "movedChannels": movedChannels,
            "rewrittenPaths": rewrittenPaths,
            "failedChannels": failedChannels,
            "conflicts": conflicts,
            "message": message,
        ]
    }
}

enum LibraryMaintenanceError: Error, LocalizedError {
    case noLibraryFolder
    case folderUnavailable(String)
    case invalidTarget(String)
    case busy

    var errorDescription: String? {
        switch self {
        case .noLibraryFolder:            return "No library folder is configured."
        case .folderUnavailable(let p):   return "The library folder is not reachable: \(p)"
        case .invalidTarget(let why):     return why
        case .busy:                       return "Another library operation is still running."
        }
    }
}

// File-scope constants so the nonisolated filesystem scan can read them
// without touching main-actor state.
private let libraryVideoExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm", "m4a"]
private let libraryPartialExtensions: Set<String> = ["part", "ytdl", "tmp"]

@MainActor
final class LibraryMaintenanceService {
    weak var appState: AppState?

    /// Emits updated videos to interested parties (the bridge) as
    /// background thumbnail regeneration completes.
    var onVideosUpdated: (@MainActor ([Video]) -> Void)?
    /// Relocation progress: (done, total, current channel name).
    var onRelocationProgress: (@MainActor (Int, Int, String) -> Void)?

    private(set) var isScanning = false
    private(set) var isRelocating = false
    private(set) var lastScanResult: LibraryScanResult?
    private var thumbnailRegenTask: Task<Void, Never>?

    /// Test seams. The app always uses the shared database and the saved
    /// settings; tests point these at a temp database and a capture.
    var databaseProvider: () -> DatabaseService = { DatabaseService.shared }
    var settingsSaver: (AppSettings) -> Void = { SettingsService.save($0) }
    /// Test seam for the thumbnail loop: (video path, thumbnail path, the
    /// launch check `ThumbnailService.extract` gets). nil means the real ffmpeg
    /// frame grab (`ThumbnailService.extract`).
    var thumbnailExtractor: (@Sendable (String, String, @Sendable () -> Bool) async throws -> Void)?

    init(appState: AppState? = nil) {
        self.appState = appState
    }

    // MARK: - Mass-missing guard (L12, F10, PS-12)

    /// The most missing files a verify pass will believe: `max(5, 25 % of the
    /// ready videos)`. Above it the cause is almost certainly the volume
    /// (another disk mounted at the same path, a renamed folder, a share that
    /// is only half mounted), not hundreds of deleted files.
    nonisolated static func massMissingLimit(readyCount: Int) -> Double {
        max(5, 0.25 * Double(max(0, readyCount)))
    }

    /// True when re-queueing `missing` of `ready` videos must be held back.
    nonisolated static func shouldHoldRequeue(missing: Int, ready: Int) -> Bool {
        Double(missing) > massMissingLimit(readyCount: ready)
    }

    nonisolated static func massMissingMessage(missing: Int) -> String {
        "\(missing) files are missing — looks like the library volume changed; "
        + "not re-downloading automatically. Run Verify again after checking the drive."
    }

    nonisolated static let currentRootUnreachableMessage =
        "The current library folder can't be reached, so it can't be moved."

    // MARK: - Verify / Rescan

    /// Reconciles the database with the files on disk.
    ///
    /// - `requeueMissing`: put ready videos whose file is gone back in the
    ///   download queue (the TODO's "refresh channel for missing videos").
    ///   Held back entirely when the missing count is implausible
    ///   (`shouldHoldRequeue`): then no video changes state and `errors`
    ///   explains why.
    /// - `preferCurrentRoot`: when a file exists both at its stored path
    ///   and at the same relative path under the current root, prefer the
    ///   current root (used right after "adopt").
    /// - `overrideMassMissingHold`: believe the missing count even when it is
    ///   implausibly high (MM-2). Only an explicit admin choice ("I wiped the
    ///   library on purpose, download everything again") may set it.
    @discardableResult
    func verify(requeueMissing: Bool = true, preferCurrentRoot: Bool = false,
                overrideMassMissingHold: Bool = false) async -> LibraryScanResult {
        guard let appState else { return LibraryScanResult() }
        guard !isScanning else {
            return lastScanResult ?? LibraryScanResult()
        }
        isScanning = true
        defer { isScanning = false }

        var result = LibraryScanResult()
        guard let root = appState.settings.downloadFolderPath, !root.isEmpty else {
            result.folderAvailable = false
            result.errors.append("No library folder configured")
            lastScanResult = result
            return result
        }
        guard SettingsService.isDirectory(atPath: root) else {
            result.folderAvailable = false
            result.errors.append("Library folder is not reachable: \(root)")
            lastScanResult = result
            return result
        }

        // A finished file sitting at a reserved path of a non-ready video (the
        // success write failed, the app died between "renamed" and "saved")
        // becomes ready BEFORE the scan, so the scan sees the true state.
        // `adoptFinishedDownloads` validates with ffprobe, skips videos that
        // have a running download and does nothing while someone is watching.
        result.adoptedDownloads = await appState.downloadService.adoptFinishedDownloads()

        let channels = appState.channels
        let videosByChannel = appState.videos
        let knownRoots = appState.settings.knownLibraryRoots
        let liveDownloadIds = Set(appState.downloadQueue.filter { $0.isLive }.map { $0.videoId })

        // ── Filesystem pass (off the main actor) ─────────────────────────
        let scan = await Task.detached(priority: .utility) { () -> ScanOutcome in
            Self.scanFilesystem(
                root: root,
                knownRoots: knownRoots,
                channels: channels,
                videosByChannel: videosByChannel,
                liveDownloadIds: liveDownloadIds,
                preferCurrentRoot: preferCurrentRoot
            )
        }.value

        result.totalVideos = scan.totalVideos
        result.readyVideos = scan.readyVideos
        result.orphanFiles = scan.orphanFiles
        result.orphanBytes = scan.orphanBytes
        result.partialFiles = scan.partialFiles
        result.errors.append(contentsOf: scan.errors)

        // ── Apply healed paths ───────────────────────────────────────────
        var healedVideos: [Video] = []
        for heal in scan.healed {
            guard var v = appState.videoById(heal.videoId) else { continue }
            v.localFilePath = heal.localFilePath
            v.thumbnailPath = heal.thumbnailPath
            appState.updateVideo(v)
            healedVideos.append(v)
        }
        if !healedVideos.isEmpty {
            let snapshot = healedVideos
            appState.library.persistOrdered("verify heal paths") { database in
                for v in snapshot {
                    try await database.updateVideoPaths(
                        id: v.id, localFilePath: v.localFilePath, thumbnailPath: v.thumbnailPath
                    )
                }
            }
            result.healedPaths = healedVideos.count
            AppLogger.info("Verify: healed \(healedVideos.count) stale video path(s)")
        }

        // ── Banners ──────────────────────────────────────────────────────
        for heal in scan.healedBanners {
            guard let idx = appState.channels.firstIndex(where: { $0.id == heal.channelId }) else { continue }
            appState.channels[idx].bannerPath = heal.bannerPath
            let cid = heal.channelId
            let path = heal.bannerPath
            appState.library.persistOrdered("verify heal banner") { database in
                try await database.updateChannelBanner(id: cid, bannerPath: path)
            }
            result.bannersHealed += 1
        }

        // ── Missing files ────────────────────────────────────────────────
        result.missingFiles = scan.missing.count
        result.damagedFiles = scan.damaged.count
        if scan.missing.isEmpty {
            appState.missingRequeueHeld = false
        } else if !overrideMassMissingHold, Self.shouldHoldRequeue(missing: scan.missing.count, ready: scan.readyVideos) {
            // Hold: nothing changes state, nothing is queued. The videos stay
            // `ready` (still playable if the drive comes back).
            result.requeueHeld = true
            result.errors.append(Self.massMissingMessage(missing: scan.missing.count))
            appState.missingRequeueHeld = true
            AppLogger.error("Verify: \(scan.missing.count) of \(scan.readyVideos) ready files missing — requeue held back")
        } else {
            appState.missingRequeueHeld = false
            if overrideMassMissingHold, Self.shouldHoldRequeue(missing: scan.missing.count, ready: scan.readyVideos) {
                AppLogger.info("Verify: \(scan.missing.count) of \(scan.readyVideos) ready files missing — mass-missing hold overridden by the admin")
            }
            let now = Date()
            var toEnqueue: [UUID: [Video]] = [:]
            var stubsToRemove: [String] = []
            for videoId in scan.missing {
                guard appState.videoById(videoId) != nil else { continue }
                if requeueMissing {
                    // Column-scoped, ordered; keeps whatever the user did to
                    // the row meanwhile (PS-05).
                    guard appState.library.persistDownloadQueued(id: videoId, keepProgress: false),
                          let v = appState.videoById(videoId) else { continue }
                    toEnqueue[v.channelId, default: []].append(v)
                    if let stub = scan.damaged[videoId] { stubsToRemove.append(stub) }
                } else {
                    // Parked (no automatic retry): the admin decides.
                    appState.library.persistDownloadFailed(
                        id: videoId,
                        kind: DownloadFailureKind.environment.rawValue,
                        message: scan.damaged[videoId] != nil
                            ? "Video file in the library folder is damaged."
                            : "Video file is missing from the library folder.",
                        attemptCount: 0, lastAttemptAt: now, nextAttemptAt: nil
                    )
                }
            }
            // A stub left at the old path would make the re-download think the
            // file is already there; it cannot be media, so it goes (only a
            // regular file strictly inside a library root, like every delete).
            if !stubsToRemove.isEmpty {
                let roots = [root] + knownRoots
                let stubs = stubsToRemove
                let removed = await Task.detached(priority: .utility) { () -> Int in
                    var n = 0
                    for path in stubs where LibraryPaths.isSafeToDelete(path: path, roots: roots) {
                        // Still a stub right now (never remove a file that grew since the scan).
                        guard let size = LibraryPaths.fileSize(atPath: path), Self.isTooSmallToBeMedia(bytes: size) else { continue }
                        if (try? FileManager.default.removeItem(atPath: path)) != nil { n += 1 }
                    }
                    return n
                }.value
                if removed > 0 { AppLogger.info("Verify: removed \(removed) damaged stub file(s) before re-downloading") }
            }
            for (channelId, vids) in toEnqueue {
                guard let channel = appState.channelById(channelId) else { continue }
                await appState.downloadService.enqueue(videos: vids, channel: channel)
                result.requeued += vids.count
            }
            AppLogger.info("Verify: \(scan.missing.count) video file(s) missing (\(scan.damaged.count) damaged), \(result.requeued) re-queued")
        }

        // ── Thumbnails ───────────────────────────────────────────────────
        result.thumbnailsQueuedForRegeneration = scan.needsThumbnail.count
        if !scan.needsThumbnail.isEmpty {
            scheduleThumbnailRegeneration(videoIds: scan.needsThumbnail, root: root)
        }

        lastScanResult = result
        AppLogger.info("Verify complete: \(result.readyVideos)/\(result.totalVideos) ready, \(result.missingFiles) missing, \(result.orphanFiles) orphan file(s), \(result.partialFiles) partial file(s), \(result.adoptedDownloads) adopted")
        return result
    }

    // MARK: - Deferred background work (PL-07, SD-11)

    private var deferredThumbnailIds: [UUID] = []
    private var deferredThumbnailRoot: String?

    /// True while thumbnails are waiting for playback to end.
    var hasDeferredWork: Bool { !deferredThumbnailIds.isEmpty }

    /// Restarts background work that stopped because a video was being
    /// watched. Called from `AppState.resumeDeferredWork()` when the gate
    /// stops reporting "watching" (player closed + grace over). Does nothing
    /// while still watching.
    func resumeDeferredWork() {
        guard let appState, !appState.downloadGate.isWatching,
              !deferredThumbnailIds.isEmpty, let root = deferredThumbnailRoot else { return }
        let ids = deferredThumbnailIds
        deferredThumbnailIds = []
        scheduleThumbnailRegeneration(videoIds: ids, root: root)
    }

    /// Sequential ffmpeg frame grabs. The player's state is consulted before
    /// EVERY item: the moment someone starts watching, the loop stops, keeps
    /// what is left and waits for `resumeDeferredWork()`.
    private func scheduleThumbnailRegeneration(videoIds: [UUID], root: String) {
        thumbnailRegenTask?.cancel()
        // Anything that was already waiting is merged in (order kept, no dupes).
        var queue = deferredThumbnailIds
        let queued = Set(queue)
        queue.append(contentsOf: videoIds.filter { !queued.contains($0) })
        deferredThumbnailIds = []
        let work = queue
        thumbnailRegenTask = Task { [weak self] in
            guard let self, let appState = self.appState else { return }
            var updatedBatch: [Video] = []
            defer {
                if !updatedBatch.isEmpty { self.onVideosUpdated?(updatedBatch) }
            }
            for (index, id) in work.enumerated() {
                if Task.isCancelled { break }
                if appState.downloadGate.isWatching {
                    self.deferredThumbnailIds = Array(work[index...])
                    self.deferredThumbnailRoot = root
                    AppLogger.info("Thumbnail regeneration paused while watching: \(work.count - index) left")
                    return
                }
                guard let v = appState.videoById(id),
                      v.downloadState == .ready,
                      let channel = appState.channelById(v.channelId) else { continue }
                let thumbsDir = channel.thumbnailsPath(rootFolder: root)
                try? FileManager.default.createDirectory(atPath: thumbsDir, withIntermediateDirectories: true)
                let dest = ThumbnailService.thumbnailPath(for: v, channel: channel, rootFolder: root)
                do {
                    // The launch latch is the last word before ffmpeg starts: a
                    // video that opened since the check above refuses it (PS-1).
                    let mayLaunch = appState.launchLatch.mayLaunch
                    if let extractor = self.thumbnailExtractor {
                        try await extractor(v.localFilePath, dest, mayLaunch)
                    } else {
                        try await ThumbnailService.extract(videoPath: v.localFilePath, outputPath: dest,
                                                           shouldLaunch: mayLaunch)
                    }
                } catch ShellError.cancelled {
                    // ffmpeg was stopped on purpose (the player opened and the
                    // gate stopped class B work, or this pass was replaced):
                    // not a bad thumbnail. This item and the rest wait for the
                    // next window (`resumeDeferredWork`, or the next verify).
                    if !Task.isCancelled {
                        self.deferredThumbnailIds = Array(work[index...])
                        self.deferredThumbnailRoot = root
                        AppLogger.info("Thumbnail regeneration interrupted: \(work.count - index) left for later")
                    }
                    return
                } catch is CancellationError {
                    // This pass was replaced by a newer one (fresh scan): the
                    // newer pass owns whatever is still missing.
                    return
                } catch {
                    AppLogger.error("Thumbnail regeneration failed for \(v.title): \(error.localizedDescription)")
                    continue
                }
                guard FileManager.default.fileExists(atPath: dest),
                      var latest = appState.videoById(id) else { continue }
                latest.thumbnailPath = dest
                latest.thumbnailVersion += 1
                appState.updateVideoAndPersist(latest, context: "regen thumbnail")
                updatedBatch.append(latest)
                if updatedBatch.count >= 10 {
                    self.onVideosUpdated?(updatedBatch)
                    updatedBatch.removeAll()
                }
            }
        }
    }

    // MARK: - Filesystem scan (nonisolated)

    private struct HealedVideo: Sendable {
        let videoId: UUID
        let localFilePath: String
        let thumbnailPath: String
    }

    private struct HealedBanner: Sendable {
        let channelId: UUID
        let bannerPath: String
    }

    private struct ScanOutcome: Sendable {
        var totalVideos = 0
        var readyVideos = 0
        var healed: [HealedVideo] = []
        var healedBanners: [HealedBanner] = []
        var missing: [UUID] = []
        /// Subset of `missing` whose file exists but is a stub: id -> path.
        var damaged: [UUID: String] = [:]
        var needsThumbnail: [UUID] = []
        var orphanFiles = 0
        var orphanBytes: Int64 = 0
        var partialFiles = 0
        var errors: [String] = []
    }

    /// Lower-cased file names (last path component) of the files the other
    /// videos of a channel point at, whatever their state.
    private nonisolated static func referencedFileNames(of videos: [Video], except id: UUID) -> Set<String> {
        Set(videos.filter { $0.id != id && !$0.localFilePath.isEmpty }
            .map { ($0.localFilePath as NSString).lastPathComponent.lowercased() })
    }

    private nonisolated static func scanFilesystem(
        root: String,
        knownRoots: [String],
        channels: [Channel],
        videosByChannel: [UUID: [Video]],
        liveDownloadIds: Set<UUID>,
        preferCurrentRoot: Bool
    ) -> ScanOutcome {
        let fm = FileManager.default
        var outcome = ScanOutcome()
        var referenced = Set<String>()
        let channelsById = Dictionary(uniqueKeysWithValues: channels.map { ($0.id, $0) })

        func firstExisting(_ candidates: [String]) -> String? {
            candidates.first { !$0.isEmpty && fm.fileExists(atPath: $0) }
        }

        func resolve(_ stored: String) -> String? {
            guard !stored.isEmpty else { return nil }
            var candidates = LibraryPaths.candidateLocations(for: stored, currentRoot: root, knownRoots: knownRoots)
            if preferCurrentRoot, candidates.count > 1 {
                // Put the current-root candidates first so an adopted copy
                // wins over the original location.
                let underRoot = candidates.filter { LibraryPaths.isPath($0, under: root) }
                let others = candidates.filter { !LibraryPaths.isPath($0, under: root) }
                candidates = underRoot + others
            }
            return firstExisting(candidates)
        }

        for (channelId, videos) in videosByChannel {
            let channel = channelsById[channelId]
            for video in videos {
                outcome.totalVideos += 1
                guard video.downloadState == .ready else {
                    // Queued/downloading/error videos may have a .part on
                    // disk; those belong to them, don't count as orphans.
                    if !video.localFilePath.isEmpty {
                        referenced.insert(LibraryPaths.normalize(video.localFilePath))
                    }
                    continue
                }
                outcome.readyVideos += 1

                var resolvedVideo = resolve(video.localFilePath)
                if resolvedVideo == nil, let channel {
                    // Title changed between attempts (old naming) or the file
                    // was renamed: same 8-char id suffix. Only a FINAL media
                    // file qualifies (`x-<uuid8>.mp4`), never `.temp.mp4`,
                    // `.fNNN.mp4` or `.part`; with several candidates the
                    // largest wins, then the name, so the pick is stable.
                    let dir = channel.videosPath(rootFolder: root)
                    let uuid8 = OutputNaming.uuid8(of: video.id)
                    if let names = try? fm.contentsOfDirectory(atPath: dir) {
                        // uuid8 is only 32 bits: a file with another video's id, or
                        // one another video of the channel already points at, is
                        // that video's, never this one's (LM-6).
                        let finals = names.filter {
                            OutputNaming.isFinalFile(fileName: $0, uuid8: uuid8, extensions: libraryVideoExtensions,
                                                     youtubeId: video.youtubeVideoId)
                        }
                        let othersFiles = finals.isEmpty ? Set<String>() : referencedFileNames(of: videos, except: video.id)
                        let candidates = finals
                            .filter { !othersFiles.contains($0.lowercased()) }
                            .map { name -> (name: String, size: Int64) in
                                let full = (dir as NSString).appendingPathComponent(name)
                                let size = ((try? fm.attributesOfItem(atPath: full))?[.size] as? NSNumber)?.int64Value ?? 0
                                return (name, size)
                            }
                            .filter { LibraryPaths.fileKind(atPath: (dir as NSString).appendingPathComponent($0.name)) == .regularFile }
                            .sorted { $0.size != $1.size ? $0.size > $1.size : $0.name < $1.name }
                        if let match = candidates.first {
                            resolvedVideo = (dir as NSString).appendingPathComponent(match.name)
                        }
                    }
                }

                guard let videoPath = resolvedVideo else {
                    outcome.missing.append(video.id)
                    continue
                }
                referenced.insert(LibraryPaths.normalize(videoPath))

                // A file that exists but is smaller than anything that could be
                // media was "ready" only because 1.0.37 checked nothing but
                // existence. Treat it as missing so the normal re-queue (and
                // its mass-missing hold) repairs it. Regular files only: a
                // symlink's lstat size is the length of its target path (CG-6).
                if let attrs = try? fm.attributesOfItem(atPath: videoPath),
                   (attrs[.type] as? FileAttributeType) == .typeRegular,
                   let size = (attrs[.size] as? NSNumber)?.int64Value,
                   Self.isTooSmallToBeMedia(bytes: size) {
                    outcome.missing.append(video.id)
                    outcome.damaged[video.id] = videoPath
                    // Its thumbnail is still the video's, not a stray.
                    if let thumb = resolve(video.thumbnailPath) { referenced.insert(LibraryPaths.normalize(thumb)) }
                    continue
                }

                var thumbPath = resolve(video.thumbnailPath) ?? ""
                if thumbPath.isEmpty, let channel {
                    // Standard location for this video's thumbnail.
                    let standard = ThumbnailService.thumbnailPath(for: video, channel: channel, rootFolder: root)
                    if fm.fileExists(atPath: standard) { thumbPath = standard }
                }
                if thumbPath.isEmpty {
                    outcome.needsThumbnail.append(video.id)
                } else {
                    referenced.insert(LibraryPaths.normalize(thumbPath))
                }

                let normalizedVideo = LibraryPaths.normalize(videoPath)
                let normalizedThumb = LibraryPaths.normalize(thumbPath)
                if normalizedVideo != LibraryPaths.normalize(video.localFilePath)
                    || (!thumbPath.isEmpty && normalizedThumb != LibraryPaths.normalize(video.thumbnailPath)) {
                    outcome.healed.append(HealedVideo(
                        videoId: video.id,
                        localFilePath: normalizedVideo,
                        thumbnailPath: thumbPath.isEmpty ? video.thumbnailPath : normalizedThumb
                    ))
                }
            }
        }

        // Banners
        for channel in channels {
            let standard = channel.bannerFilePath(rootFolder: root)
            var resolved = resolve(channel.bannerPath)
            if resolved == nil, fm.fileExists(atPath: standard) { resolved = standard }
            if let resolved {
                referenced.insert(LibraryPaths.normalize(resolved))
                if LibraryPaths.normalize(resolved) != LibraryPaths.normalize(channel.bannerPath) {
                    outcome.healedBanners.append(HealedBanner(channelId: channel.id, bannerPath: LibraryPaths.normalize(resolved)))
                }
            }
        }

        // Orphans + partial files inside each channel folder.
        //
        // Files that belong to a video that is NOT ready (queued, paused,
        // downloading, failed) are never strays: its reserved `.part`,
        // `.temp.mp4`, `.fNNN.*` fragments and thumbnail are exactly what a
        // resumed download needs. Live downloads are covered by the same rule.
        var protectedKeys = Set(liveDownloadIds.map { OutputNaming.uuid8(of: $0).uppercased() })
        for (_, videos) in videosByChannel {
            for video in videos where video.downloadState != .ready {
                protectedKeys.insert(OutputNaming.uuid8(of: video.id).uppercased())
            }
        }
        for channel in channels {
            for dir in [channel.videosPath(rootFolder: root), channel.thumbnailsPath(rootFolder: root)] {
                guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for name in names where !name.hasPrefix(".") {
                    let full = (dir as NSString).appendingPathComponent(name)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
                    let normalized = LibraryPaths.normalize(full)
                    if referenced.contains(normalized) { continue }
                    if let key = uuid8Key(ofFileName: name), protectedKeys.contains(key) { continue }
                    if isPartialArtifact(fileName: name) {
                        outcome.partialFiles += 1
                    } else {
                        // Anything else nobody knows about.
                        outcome.orphanFiles += 1
                        let size = (try? fm.attributesOfItem(atPath: full)[.size] as? Int64) ?? 0
                        outcome.orphanBytes += size
                    }
                }
            }
        }

        return outcome
    }

    // MARK: - Integrity floor (pure)

    /// True for a file too small to be media at all: below
    /// `MediaValidator.absoluteMinimumBytes` (the same floor the download
    /// engine rejects with). Deliberately NOT the 64 KB plausibility size:
    /// short clips are legitimately small (LM-7), and a verify pass that
    /// re-downloaded them would flag the fresh copy again every time.
    nonisolated static func isTooSmallToBeMedia(bytes: Int64) -> Bool {
        bytes < MediaValidator.absoluteMinimumBytes
    }

    // MARK: - File-name rules (pure)

    /// yt-dlp / ffmpeg leftovers: `.part`, `.ytdl`, `.tmp`, `<base>.temp.mp4`
    /// and per-format fragments such as `<base>.f137.mp4`.
    nonisolated static func isPartialArtifact(fileName: String) -> Bool {
        let lower = fileName.lowercased()
        if libraryPartialExtensions.contains((lower as NSString).pathExtension) { return true }
        if lower.contains(".part") { return true }
        let rest = lower.dropFirst(OutputNaming.stem(of: lower).count)   // ".temp.mp4", ".f137.mp4", ".mp4"
        if rest == ".temp" || rest.hasPrefix(".temp.") { return true }
        if rest.hasPrefix(".f"), let next = rest.dropFirst(2).first, next.isNumber { return true }
        return false
    }

    /// The `<uuid8>` (upper case) a download file name ends its base with, or
    /// nil for names that do not follow `<base>-<uuid8>.<ext>`.
    nonisolated static func uuid8Key(ofFileName name: String) -> String? {
        let stem = OutputNaming.stem(of: name)
        guard stem.count > 9 else { return nil }
        let tail = stem.suffix(9)           // "-ABCD1234"
        guard tail.first == "-" else { return nil }
        return String(tail.dropFirst()).uppercased()
    }

    // MARK: - Relocation

    /// Inspects a candidate folder so the UI can offer Move / Adopt / Switch.
    func analyzeFolder(_ path: String) async -> LibraryFolderAnalysis {
        let normalized = LibraryPaths.normalize(path)
        var analysis = LibraryFolderAnalysis(path: normalized)
        guard let appState else { return analysis }
        let current = appState.settings.downloadFolderPath.map(LibraryPaths.normalize) ?? ""
        let channels = appState.channels
        let allVideos = appState.videos.values.flatMap { $0 }
        analysis.totalChannels = channels.count
        analysis.libraryVideoCount = allVideos.count
        analysis.libraryReadyCount = allVideos.filter { $0.downloadState == .ready }.count
        analysis.isCurrentRoot = !current.isEmpty && normalized == current
        analysis.isInsideCurrentRoot = !current.isEmpty && normalized != current && LibraryPaths.isPath(normalized, under: current)
        analysis.containsCurrentRoot = !current.isEmpty && normalized != current && LibraryPaths.isPath(current, under: normalized)

        let readyPaths = allVideos.filter { $0.downloadState == .ready }.map { $0.localFilePath }
        let folderNames = channels.map { $0.sanitizedFolderName }

        let (exists, writable, matching, free, libraryBytes, rootState) = await Task.detached(priority: .utility) {
            () -> (Bool, Bool, Int, Int64, Int64, CurrentRootState) in
            let fm = FileManager.default
            let exists = SettingsService.isDirectory(atPath: normalized)
            var writable = false
            if exists {
                let probe = (normalized as NSString).appendingPathComponent(".localtube-write-test-\(UUID().uuidString.prefix(8))")
                writable = fm.createFile(atPath: probe, contents: Data())
                if writable { try? fm.removeItem(atPath: probe) }
            }
            var matching = 0
            if exists {
                for name in folderNames {
                    let candidate = (normalized as NSString).appendingPathComponent(name)
                    if SettingsService.isDirectory(atPath: candidate) { matching += 1 }
                }
            }
            var free: Int64 = 0
            if exists,
               let attrs = try? fm.attributesOfFileSystem(forPath: normalized),
               let n = attrs[.systemFreeSize] as? NSNumber {
                free = n.int64Value
            }
            var bytes: Int64 = 0
            for p in readyPaths where !p.isEmpty {
                if let size = (try? fm.attributesOfItem(atPath: p)[.size] as? Int64) { bytes += size }
            }
            return (exists, writable, matching, free, bytes,
                    Self.currentRootState(current: current, candidate: normalized, candidateExists: exists))
        }.value

        analysis.exists = exists
        analysis.writable = writable
        analysis.matchingChannelFolders = matching
        analysis.freeBytes = free
        analysis.libraryBytes = libraryBytes
        analysis.currentRootReachable = rootState.reachable
        // A different spelling of the same place (symlinked folder, case-variant
        // path) counts exactly like the lexical comparisons above (RM-2).
        analysis.isCurrentRoot = analysis.isCurrentRoot || rootState.samePlace
        analysis.isInsideCurrentRoot = analysis.isInsideCurrentRoot || rootState.insideCurrent
        analysis.containsCurrentRoot = analysis.containsCurrentRoot || rootState.containsCurrent
        return analysis
    }

    /// How a picked folder relates to the current library root on disk.
    struct CurrentRootState: Sendable, Equatable {
        var reachable = false
        var samePlace = false
        var insideCurrent = false
        var containsCurrent = false
    }

    /// Filesystem look at the current root: is it reachable, and is the
    /// candidate physically the same folder, inside it, or around it (after
    /// symlinks and case folding), whatever its path string says?
    nonisolated static func currentRootState(current: String, candidate: String, candidateExists: Bool) -> CurrentRootState {
        var state = CurrentRootState()
        guard !current.isEmpty, SettingsService.isDirectory(atPath: current) else { return state }
        state.reachable = true
        guard candidateExists, !candidate.isEmpty else { return state }
        if LibraryPaths.isSamePhysicalFile(candidate, current) {
            state.samePlace = true
            return state
        }
        let resolvedCandidate = LibraryPaths.normalize(LibraryPaths.resolvingSymlinks(candidate))
        let resolvedCurrent = LibraryPaths.normalize(LibraryPaths.resolvingSymlinks(current))
        state.insideCurrent = LibraryPaths.isPath(resolvedCandidate, under: resolvedCurrent)
        state.containsCurrent = LibraryPaths.isPath(resolvedCurrent, under: resolvedCandidate)
        return state
    }

    /// Performs the relocation. Always snapshots the database first.
    func relocate(to newRootRaw: String, mode: LibraryRelocationMode) async -> LibraryRelocationResult {
        let newRoot = LibraryPaths.normalize(newRootRaw)
        var result = LibraryRelocationResult(mode: mode, newRoot: newRoot)
        guard let appState else { result.message = "App state unavailable"; return result }
        guard !isRelocating else {
            result.message = LibraryMaintenanceError.busy.localizedDescription
            return result
        }
        // Heavy file I/O: never start while someone is watching (class B).
        guard !appState.downloadGate.isWatching else {
            result.message = "Library changes can't start while a video is playing. Close the player and try again."
            return result
        }
        isRelocating = true
        defer { isRelocating = false }

        let analysis = await analyzeFolder(newRoot)
        guard analysis.exists else {
            result.message = "The chosen folder does not exist."
            return result
        }
        let oldRoot = appState.settings.downloadFolderPath.map(LibraryPaths.normalize) ?? ""

        switch mode {
        case .move:
            guard analysis.canMove else {
                if !analysis.currentRootReachable { result.message = Self.currentRootUnreachableMessage }
                else if analysis.isCurrentRoot { result.message = "That is already the library folder." }
                else if analysis.isInsideCurrentRoot { result.message = "The new folder cannot be inside the current library folder." }
                else if analysis.containsCurrentRoot { result.message = "The new folder cannot contain the current library folder." }
                else if !analysis.writable { result.message = "LocalTube cannot write to that folder." }
                else { result.message = "That folder cannot be used." }
                return result
            }
            if analysis.freeBytes > 0, analysis.libraryBytes > 0,
               analysis.freeBytes < analysis.libraryBytes,
               !Self.sameVolume(oldRoot, newRoot) {
                result.message = "Not enough free space in the new folder (\(Self.formatBytes(analysis.libraryBytes)) needed, \(Self.formatBytes(analysis.freeBytes)) free)."
                return result
            }
        case .adopt:
            guard !analysis.isCurrentRoot else {
                result.message = "That is already the library folder."
                return result
            }
        case .switchOnly:
            guard analysis.writable else {
                result.message = "LocalTube cannot write to that folder."
                return result
            }
        }

        // Stop in-flight downloads (progress and `.part` files are kept, nothing
        // is marked failed); they resume against the new root below. EVERY exit
        // after this point must lift the hold again: `resumePendingDownloads()`
        // on the normal path, `resumeAfterSuspend()` on the early return.
        appState.downloadService.suspendAll(reason: "relocation")
        await waitForDownloadsToStop(appState)

        do {
            try await databaseProvider().backupDatabase(label: "pre-relocate-\(mode.rawValue)")
        } catch {
            AppLogger.error("Relocation: database backup failed — \(error.localizedDescription)")
            result.message = "Could not back up the library database: \(error.localizedDescription)"
            await appState.downloadService.resumeAfterSuspend()
            return result
        }

        var stoppedForWatching = false
        var conflictTotal = 0
        if mode == .move, !oldRoot.isEmpty {
            // The drive may have gone while the downloads were stopping (BA-1).
            guard SettingsService.isDirectory(atPath: oldRoot) else {
                result.message = Self.currentRootUnreachableMessage
                await appState.downloadService.resumeAfterSuspend()
                return result
            }
            // Both roots are known and saved BEFORE the first file moves, so a
            // crash half-way leaves a library whose thumbnails, deletions and
            // path healing already understand the new root (RM-3, LC-13).
            var early = appState.settings
            early.rememberLibraryRoot(oldRoot)
            early.rememberLibraryRoot(newRoot)
            appState.settings = early
            settingsSaver(early)

            let database = databaseProvider()
            let channels = appState.channels
            let total = channels.count
            var done = 0
            for (index, channel) in channels.enumerated() {
                // Heavy file I/O must not run under someone's video (GB-6). The
                // channel in flight always finishes; the rest stay where they
                // are and a second Move picks them up.
                if appState.downloadGate.isWatching {
                    stoppedForWatching = true
                    result.failedChannels.append(contentsOf: channels[index...].map { $0.displayName })
                    AppLogger.info("Relocation: a video was opened, \(total - index) channel folder(s) left for later")
                    break
                }
                let name = channel.displayName
                onRelocationProgress?(done, total, name)
                let src = channel.folderPath(rootFolder: oldRoot)
                let dst = channel.folderPath(rootFolder: newRoot)
                let outcome = await Task.detached(priority: .utility) { () -> MergeOutcome in
                    Self.moveChannelFolder(from: src, to: dst)
                }.value
                conflictTotal += outcome.conflicts.count
                for conflict in outcome.conflicts where result.conflicts.count < 20 {
                    result.conflicts.append("\(name)/\(conflict)")
                }
                // Nothing at the source: only a destination that already holds
                // this channel's files (an earlier, interrupted Move) justifies
                // pointing the database at it. Otherwise the rows stay put.
                var destinationHoldsFiles = false
                if outcome.sourceMissing {
                    let stored = Self.storedPaths(of: channel, videos: appState.videos[channel.id] ?? [])
                    destinationHoldsFiles = await Task.detached(priority: .utility) {
                        Self.destinationHoldsReferencedFiles(storedPaths: stored, src: src, dst: dst)
                    }.value
                }
                if let moveError = outcome.error {
                    AppLogger.error("Relocation: failed to move \(name): \(moveError)")
                    result.failedChannels.append(name)
                } else if Self.shouldRewritePaths(outcome: outcome, destinationHoldsFiles: destinationHoldsFiles) {
                    do {
                        let n = try await database.rewritePathPrefix(from: src + "/", to: dst + "/")
                        result.rewrittenPaths += n
                        if !outcome.conflicts.isEmpty {
                            try await Self.restoreConflictPaths(channel: channel, src: src, dst: dst,
                                                                conflicts: outcome.conflicts, database: database)
                        }
                        result.movedChannels += 1
                    } catch {
                        AppLogger.error("Relocation: path rewrite failed for \(name): \(error.localizedDescription)")
                        result.failedChannels.append(name)
                    }
                } else {
                    AppLogger.info("Relocation: \(name) has no folder in the old library to move; its stored paths are left alone")
                }
                done += 1
                onRelocationProgress?(done, total, name)
            }
        }

        // Point the app at the new root, remembering the old one.
        var settings = appState.settings
        if !oldRoot.isEmpty { settings.rememberLibraryRoot(oldRoot) }
        settings.downloadFolderPath = newRoot
        settings.rememberLibraryRoot(newRoot)
        appState.settings = settings
        settingsSaver(settings)
        appState.refreshLibraryFolderAvailability()

        // Reload paths from the database so memory matches what was rewritten.
        // Writes still queued (a video put back to `queued` by the suspend
        // above, a resume position) are committed first: a reload that ran
        // before them would overwrite the in-memory rows with older ones (LC-10).
        await appState.library.flushPersistence()
        await appState.library.reloadFromDatabase()

        // Adopt / post-move: heal any path the prefix rewrite didn't cover
        // and pick up the copies under the new root. Only Adopt prefers the
        // new root: after a Move a file that exists in both folders is a
        // conflict whose good copy is the one the database still names (RM-1).
        if mode == .adopt || mode == .move {
            let scan = await verify(requeueMissing: false, preferCurrentRoot: mode == .adopt)
            result.rewrittenPaths += scan.healedPaths
        }

        await appState.downloadService.resumePendingDownloads()

        switch mode {
        case .move:
            result.ok = result.failedChannels.isEmpty
            if stoppedForWatching {
                result.message = "Stopped because a video was opened. Moved \(result.movedChannels) channel folder(s); \(result.failedChannels.count) not moved yet and still in the previous folder. Choose Move again to finish."
            } else if !result.ok {
                result.message = "Moved \(result.movedChannels) channel folder(s); \(result.failedChannels.count) could not be moved and still live in the previous folder."
            } else if result.movedChannels == 0 {
                result.message = "No channel folders needed moving. The library now points at \(newRoot)."
            } else {
                result.message = "Moved \(result.movedChannels) channel folder(s) to \(newRoot)."
            }
            if conflictTotal > 0 {
                result.message += " \(conflictTotal) file(s) existed in both folders with different contents; both copies were kept and those videos still play from the previous folder."
            }
        case .adopt:
            result.ok = true
            result.message = "Library now points at \(newRoot). \(result.rewrittenPaths) file path(s) updated."
        case .switchOnly:
            result.ok = true
            result.message = "New downloads will be saved to \(newRoot). Existing videos stay where they are."
        }
        AppLogger.info("Relocation (\(mode.rawValue)) finished: \(result.message)")
        return result
    }

    /// `suspendAll` is non-blocking: the download Tasks unwind afterwards. Folders
    /// must not be moved under a still-running yt-dlp, so wait (bounded) until
    /// no queue item holds a slot any more.
    private func waitForDownloadsToStop(_ appState: AppState) async {
        for _ in 0..<100 where appState.downloadQueue.contains(where: { $0.state == .active }) {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    // MARK: - Relocation merge (F11, L13)

    /// What to do with a source file whose destination already exists.
    enum MergeAction: Equatable, Sendable {
        /// The destination is a verified copy: the source duplicate may go.
        case removeSource
        /// Not provably the same: keep both, report it.
        case keepBoth
        /// The destination is physically the same file (a symlinked folder, a
        /// case-variant path, a hard link): there is no second copy, so
        /// nothing is moved and NOTHING is deleted (RM-2).
        case alreadyInPlace
        /// The destination is provably an unfinished copy of the source (its
        /// bytes are the first bytes of the source): drop it and move the
        /// complete source into its place (RM-1).
        case replaceDestination
    }

    /// Pure decision. The source is a copy the user may have no other copy
    /// of, so it is dropped ONLY when the destination is
    ///   • verified identical (`contentsIdentical`: same size and, above 1 MB,
    ///     equal first and last 64 KB; smaller files are compared whole), or
    ///   • a valid media file (`MediaValidator`) that is at least as big as
    ///     the source (a header-only check cannot see a truncated tail, but a
    ///     truncated copy is always smaller).
    /// The same physical file is never touched, and a destination that is a
    /// strict, byte-exact leading part of the source is an interrupted copy
    /// that the source replaces. Anything else, including "could not read one
    /// of them", keeps both.
    nonisolated static func mergeAction(sourceSize: Int64, destinationSize: Int64,
                                        contentsIdentical: Bool,
                                        destinationValid: Bool,
                                        sameFile: Bool = false,
                                        destinationIsPartialCopy: Bool = false) -> MergeAction {
        if sameFile { return .alreadyInPlace }
        if sourceSize == destinationSize && contentsIdentical { return .removeSource }
        if destinationValid && destinationSize >= sourceSize && destinationSize > 0 { return .removeSource }
        if destinationIsPartialCopy && destinationSize >= 0 && destinationSize < sourceSize { return .replaceDestination }
        return .keepBoth
    }

    /// Same size and equal content: whole file up to 1 MB, otherwise the
    /// first and last 64 KB. False on any read error.
    nonisolated static func filesLookIdentical(_ a: String, _ b: String) -> Bool {
        let fm = FileManager.default
        guard let sa = (try? fm.attributesOfItem(atPath: a))?[.size] as? NSNumber,
              let sb = (try? fm.attributesOfItem(atPath: b))?[.size] as? NSNumber,
              sa.int64Value == sb.int64Value else { return false }
        let size = sa.int64Value
        guard let fa = FileHandle(forReadingAtPath: a), let fb = FileHandle(forReadingAtPath: b) else { return false }
        defer { try? fa.close(); try? fb.close() }
        let chunk = 64 * 1024
        do {
            if size <= 1_048_576 {
                return try fa.readToEnd() == fb.readToEnd()
            }
            if try fa.read(upToCount: chunk) != fb.read(upToCount: chunk) { return false }
            let tailOffset = UInt64(size) - UInt64(chunk)
            try fa.seek(toOffset: tailOffset)
            try fb.seek(toOffset: tailOffset)
            return try fa.read(upToCount: chunk) == fb.read(upToCount: chunk)
        } catch {
            return false
        }
    }

    /// ffprobe + `MediaValidator` on a file, synchronously (used on a
    /// background thread by the merge). False when ffprobe is missing,
    /// fails or times out: the answer is "not proven valid".
    nonisolated static func fileValidatesAsMedia(_ path: String) -> Bool {
        guard let ffprobe = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe", "/usr/bin/ffprobe"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffprobe)
        process.arguments = MediaValidator.ffprobeArguments(for: path)
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .background
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try ShellRunner.launch(process) } catch { return false }
        let watchdog = DispatchWorkItem { if process.isRunning { ShellRunner.terminateTree(process) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: watchdog)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationStatus == 0 else { return false }
        return MediaValidator.evaluate(ffprobeOutput: data, expectedDuration: nil, mode: .video).isValid
    }

    struct MergeOutcome: Sendable {
        var error: String?
        /// Relative paths kept in both places because they differ.
        var conflicts: [String] = []
        /// There was no folder at the source: nothing was moved.
        var sourceMissing = false
    }

    /// Moves `src` → `dst`, merging into `dst` if it already exists.
    /// A source file is deleted only after `mergeAction` proves the
    /// destination holds the same data, never when the destination is the
    /// same physical file, and only through `LibraryPaths.isSafeToDelete`;
    /// files that differ stay in the source tree (which is then not removed)
    /// and are reported as conflicts.
    nonisolated static func moveChannelFolder(
        from src: String, to dst: String,
        destinationValidator: (String) -> Bool = LibraryMaintenanceService.fileValidatesAsMedia
    ) -> MergeOutcome {
        let fm = FileManager.default
        var outcome = MergeOutcome()
        guard SettingsService.isDirectory(atPath: src) else {   // nothing to move
            outcome.sourceMissing = true
            return outcome
        }
        do {
            if !fm.fileExists(atPath: dst) {
                try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try fm.moveItem(atPath: src, toPath: dst)
                return outcome
            }
            // The destination folder IS the source folder under another name
            // (symlink, case-variant path): the files are already "there".
            if LibraryPaths.isSamePhysicalFile(src, dst) {
                AppLogger.info("Relocation: \(dst) is the same folder as \(src); nothing to move")
                return outcome
            }
            // Merge: walk src recursively, move each file that isn't already present.
            guard let enumerator = fm.enumerator(atPath: src) else {
                outcome.error = "Cannot enumerate \(src)"
                return outcome
            }
            var failures: [String] = []
            var directories: [String] = []
            while let rel = enumerator.nextObject() as? String {
                let from = (src as NSString).appendingPathComponent(rel)
                let to = (dst as NSString).appendingPathComponent(rel)
                switch LibraryPaths.fileKind(atPath: from) {
                case .directory:
                    try? fm.createDirectory(atPath: to, withIntermediateDirectories: true)
                    directories.append(from)
                    continue
                case .missing:
                    continue
                default:
                    break
                }
                if fm.fileExists(atPath: to) {
                    let srcSize = LibraryPaths.fileSize(atPath: from) ?? 0
                    let dstSize = LibraryPaths.fileSize(atPath: to) ?? -1
                    let sameFile = LibraryPaths.isSamePhysicalFile(from, to)
                    // The expensive checks only run when they can change the answer.
                    let identical = sameFile ? false : filesLookIdentical(from, to)
                    let valid = (!sameFile && !identical && dstSize >= srcSize && dstSize > 0) ? destinationValidator(to) : false
                    let partial = (!sameFile && !identical && !valid && dstSize >= 0 && dstSize < srcSize)
                        ? LibraryPaths.isLeadingPortion(ofFile: from, partial: to) : false
                    switch mergeAction(sourceSize: srcSize, destinationSize: dstSize,
                                       contentsIdentical: identical, destinationValid: valid,
                                       sameFile: sameFile, destinationIsPartialCopy: partial) {
                    case .alreadyInPlace:
                        AppLogger.info("Relocation: \(rel) is the same file in both folders; leaving it")
                    case .removeSource:
                        guard LibraryPaths.isSafeToDelete(path: from, roots: [src]) else {
                            AppLogger.error("Relocation: \(rel) is already in the destination but is not safe to delete from the source; leaving it")
                            break
                        }
                        try? fm.removeItem(atPath: from)
                    case .replaceDestination:
                        // `to` is an unfinished copy of `from`: nothing in it is
                        // lost by dropping it, and `from` stays until it is moved.
                        guard LibraryPaths.isSafeToDelete(path: to, roots: [dst]) else {
                            AppLogger.error("Relocation: \(rel) is unfinished in the destination but not safe to replace; keeping both")
                            outcome.conflicts.append(rel)
                            break
                        }
                        do {
                            try fm.removeItem(atPath: to)
                            try fm.moveItem(atPath: from, toPath: to)
                            AppLogger.info("Relocation: replaced an unfinished copy of \(rel)")
                        } catch {
                            failures.append("\(rel): \(error.localizedDescription)")
                        }
                    case .keepBoth:
                        AppLogger.error("Relocation: \(rel) exists in both folders with different contents; keeping both")
                        outcome.conflicts.append(rel)
                    }
                    continue
                }
                do {
                    try fm.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                    try fm.moveItem(atPath: from, toPath: to)
                } catch {
                    failures.append("\(rel): \(error.localizedDescription)")
                }
            }
            if failures.isEmpty {
                // Remove only what is now EMPTY (deepest first). A tree that
                // still holds a conflicting source file stays as it is.
                for dir in directories.sorted(by: { $0.count > $1.count }) { removeIfEmpty(dir) }
                removeIfEmpty(src)
                return outcome
            }
            outcome.error = failures.prefix(3).joined(separator: "; ")
            return outcome
        } catch {
            outcome.error = error.localizedDescription
            return outcome
        }
    }

    // MARK: - Relocation database rewrite (BA-1, RM-1)

    /// Whether the channel-wide prefix rewrite may run. After a plain move or
    /// a merge it always may. With NO folder at the source it may only when
    /// the destination already holds this channel's files (an earlier Move
    /// that was interrupted before the rewrite); otherwise the rows still
    /// describe files that were never moved, and rewriting them would hide
    /// those files behind paths that do not exist.
    nonisolated static func shouldRewritePaths(outcome: MergeOutcome, destinationHoldsFiles: Bool) -> Bool {
        guard outcome.error == nil else { return false }
        return outcome.sourceMissing ? destinationHoldsFiles : true
    }

    /// Every file path the database stores for a channel (videos, thumbnails,
    /// banner).
    nonisolated static func storedPaths(of channel: Channel, videos: [Video]) -> [String] {
        var out = videos.flatMap { [$0.localFilePath, $0.thumbnailPath] }
        out.append(channel.bannerPath)
        return out.filter { !$0.isEmpty }
    }

    /// True when at least one stored path under `src` has a file at the same
    /// place under `dst`.
    nonisolated static func destinationHoldsReferencedFiles(storedPaths: [String], src: String, dst: String) -> Bool {
        let fm = FileManager.default
        return storedPaths.contains { stored in
            guard let rebased = LibraryPaths.rebase(stored, from: src, to: dst) else { return false }
            return fm.fileExists(atPath: rebased)
        }
    }

    /// After the channel-wide prefix rewrite: a file that exists in both
    /// folders with different contents was NOT moved, so the rows that name it
    /// go back to the source copy (the one the database vouched for). The
    /// other copy stays where it is, reported as a conflict.
    private nonisolated static func restoreConflictPaths(
        channel: Channel, src: String, dst: String, conflicts: [String], database: DatabaseService
    ) async throws {
        let conflictInDestination = Set(conflicts.map { LibraryPaths.normalize((dst as NSString).appendingPathComponent($0)) })
        let conflictInSource = Set(conflicts.map { LibraryPaths.normalize((src as NSString).appendingPathComponent($0)) })
        for video in try await database.fetchVideos(forChannelId: channel.id) {
            let local = video.localFilePath
            let thumb = video.thumbnailPath
            let backLocal = !local.isEmpty && conflictInDestination.contains(LibraryPaths.normalize(local))
            let backThumb = !thumb.isEmpty && conflictInDestination.contains(LibraryPaths.normalize(thumb))
            guard backLocal || backThumb else { continue }
            try await database.updateVideoPaths(
                id: video.id,
                localFilePath: backLocal ? (LibraryPaths.rebase(local, from: dst, to: src) ?? local) : local,
                thumbnailPath: backThumb ? (LibraryPaths.rebase(thumb, from: dst, to: src) ?? thumb) : thumb
            )
        }
        // The in-memory channel still has the pre-rewrite banner path.
        if !channel.bannerPath.isEmpty, conflictInSource.contains(LibraryPaths.normalize(channel.bannerPath)) {
            try await database.updateChannelBanner(id: channel.id, bannerPath: channel.bannerPath)
        }
    }

    /// Removes a directory only when it is empty (or holds just `.DS_Store`).
    private nonisolated static func removeIfEmpty(_ dir: String) {
        let fm = FileManager.default
        guard var names = try? fm.contentsOfDirectory(atPath: dir) else { return }
        if names == [".DS_Store"] {
            try? fm.removeItem(atPath: (dir as NSString).appendingPathComponent(".DS_Store"))
            names = []
        }
        if names.isEmpty { try? fm.removeItem(atPath: dir) }
    }

    private nonisolated static func sameVolume(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        let fm = FileManager.default
        let idA = (try? fm.attributesOfItem(atPath: a)[.systemNumber] as? NSNumber)?.intValue
        let idB = (try? fm.attributesOfItem(atPath: b)[.systemNumber] as? NSNumber)?.intValue
        guard let idA, let idB else { return false }
        return idA == idB
    }

    private nonisolated static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - Existence checks

    /// True when the stored path — or its equivalent under the current
    /// root after a folder move — exists on disk. Cheap enough to call
    /// per-video from a channel sync.
    nonisolated static func fileExists(forStored path: String, currentRoot: String?, knownRoots: [String]) -> Bool {
        guard !path.isEmpty else { return false }
        let fm = FileManager.default
        if fm.fileExists(atPath: path) { return true }
        guard let root = currentRoot, !root.isEmpty else { return false }
        return LibraryPaths.candidateLocations(for: path, currentRoot: root, knownRoots: knownRoots)
            .contains { fm.fileExists(atPath: $0) }
    }

    // MARK: - Deletion helpers

    /// Removes a video's file, thumbnail and any yt-dlp leftovers (`.part`,
    /// `.ytdl`, `.temp.mp4`, `.fNNN.*`, sibling thumbnails) from disk. Runs off
    /// the main actor.
    ///
    /// Containment (SEC-03): every path must pass `LibraryPaths.isSafeToDelete`
    /// against the library roots (`rootFolder` plus `knownRoots`): strictly
    /// inside a root, a regular file (no directory, no symlink), and no
    /// symlinked parent that escapes the root. Leftovers are matched by the
    /// shared suffix rule (`OutputNaming.belongsToVideo`: the base name ENDS in
    /// `-<uuid8>`), never "contains", so another video's file is never hit.
    /// With no known root nothing is deleted.
    nonisolated static func deleteFiles(
        for video: Video, channel: Channel?, rootFolder: String?, knownRoots: [String] = []
    ) async {
        var collected = knownRoots.filter { !$0.isEmpty }
        if let rootFolder, !rootFolder.isEmpty, !collected.contains(rootFolder) { collected.append(rootFolder) }
        let roots = collected
        guard !roots.isEmpty else {
            AppLogger.error("deleteFiles: no library root known, leaving files of \(video.title) alone")
            return
        }
        let storedPaths = [video.localFilePath, video.thumbnailPath].filter { !$0.isEmpty }
        let uuid8 = OutputNaming.uuid8(of: video.id)
        let youtubeId = video.youtubeVideoId
        let leftoverDirs: [String] = {
            guard let channel else { return [] }
            return Self.uniqueRoots(roots).flatMap { [channel.videosPath(rootFolder: $0), channel.thumbnailsPath(rootFolder: $0)] }
        }()
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            for p in storedPaths {
                guard LibraryPaths.isSafeToDelete(path: p, roots: roots) else {
                    if fm.fileExists(atPath: p) { AppLogger.error("deleteFiles: refusing to delete \(p) (outside the library or not a regular file)") }
                    continue
                }
                Self.remove(p)
            }
            for dir in leftoverDirs {
                guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for name in names where OutputNaming.belongsToVideo(fileName: name, uuid8: uuid8, youtubeId: youtubeId) {
                    let full = (dir as NSString).appendingPathComponent(name)
                    guard LibraryPaths.isSafeToDelete(path: full, roots: roots) else { continue }
                    Self.remove(full)
                }
            }
        }.value
        AppLogger.info("Deleted files for video \(video.title)")
    }

    private nonisolated static func uniqueRoots(_ roots: [String]) -> [String] {
        var seen = Set<String>()
        return roots.filter { seen.insert(LibraryPaths.normalize($0)).inserted }
    }

    /// Moves a channel's whole folder to the Trash (falling back to a
    /// permanent delete on volumes without a Trash). Refuses when another
    /// channel shares the same folder name.
    nonisolated static func deleteFolder(for channel: Channel, rootFolder: String, otherChannels: [Channel]) async -> Bool {
        let name = channel.sanitizedFolderName
        guard LibraryPaths.isSafeComponent(name) else { return false }
        if otherChannels.contains(where: { $0.id != channel.id && $0.sanitizedFolderName == name }) {
            AppLogger.error("Not deleting folder \(name): shared with another channel")
            return false
        }
        let folder = channel.folderPath(rootFolder: rootFolder)
        guard LibraryPaths.isPath(folder, under: rootFolder), LibraryPaths.normalize(folder) != LibraryPaths.normalize(rootFolder) else {
            return false
        }
        let removed = await Task.detached(priority: .utility) { () -> Bool in
            guard SettingsService.isDirectory(atPath: folder) else { return true }
            return Self.trashOrRemove(folder)
        }.value
        if removed {
            AppLogger.info("Deleted channel folder \(folder)")
        } else {
            AppLogger.error("Failed to delete channel folder \(folder)")
        }
        return removed
    }

    private nonisolated static func remove(_ path: String) {
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            AppLogger.error("Failed to delete \(path): \(error.localizedDescription)")
        }
    }

    private nonisolated static func trashOrRemove(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            return true
        } catch {
            do {
                try FileManager.default.removeItem(at: url)
                return true
            } catch {
                AppLogger.error("Failed to delete \(path): \(error.localizedDescription)")
                return false
            }
        }
    }
}
