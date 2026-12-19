import Foundation
import Observation

// MARK: - LibraryStore
//
// Owns the in-memory channel and video catalog plus all CRUD that persists
// through DatabaseService. Extracted from AppState so the domain logic can
// be exercised in isolation (tests, future swap of persistence backend) and
// so AppState can shed responsibility for "everything."
//
// AppState retains forwarding helpers for back-compat — existing call sites
// like `appState.channels` and `appState.addChannel(_:)` continue to work
// while new code can call `appState.library.X` directly.
//
// This store never touches video files on disk. File deletion lives in
// AppState.removeVideo / removeChannel (which know the library root) and
// LibraryMaintenanceService.

@Observable
@MainActor
final class LibraryStore {
    var channels: [Channel] = []
    var videos: [UUID: [Video]] = [:]

    // Profiles — each profile carries a subset of channels it can see in
    // viewer mode. Empty `profiles` falls back to "all channels visible."
    var profiles: [Profile] = []
    var profileChannels: [UUID: Set<UUID>] = [:]  // profileId → channelIds
    /// Per-profile favorited video IDs. Two profiles assigned the same
    /// channel maintain independent favorite lists.
    var profileFavorites: [UUID: Set<UUID>] = [:]  // profileId → videoIds
    /// Per-profile hidden channels. Distinct from un-assignment: the
    /// channel stays in profile_channels but is filtered out of the
    /// viewer-mode library. Easy to unhide from the edit layer.
    var profileHiddenChannels: [UUID: Set<UUID>] = [:]  // profileId → channelIds

    // Playlists — profile-scoped ordered video lists. `playlists` holds
    // metadata; `playlistVideos` holds the ordered membership keyed by
    // playlist id. Each profile's active playlist id lives on the
    // Profile record (activePlaylistId).
    var playlists: [Playlist] = []
    var playlistVideos: [UUID: [UUID]] = [:]  // playlistId → ordered videoIds
    var activeProfileId: UUID? {
        didSet {
            if let id = activeProfileId {
                userDefaults.set(id.uuidString, forKey: Self.activeProfileKey)
            } else {
                userDefaults.removeObject(forKey: Self.activeProfileKey)
            }
        }
    }
    private static let activeProfileKey = "lt.activeProfileId"

    /// Set when the database could not be opened or read at launch. The
    /// UI surfaces this instead of showing an empty library that silently
    /// loses every subsequent edit.
    var loadError: String?
    private(set) var hasLoaded = false

    var undoManager: UndoManager?

    /// Deleted-from-source-channel tombstones (D10): channelId → youtube video
    /// ids that sync must not bring back. Mirrors `channel_exclusions`.
    var excludedVideoIds: [UUID: Set<String>] = [:]

    // MARK: - Init / ordered persistence
    //
    // Every write that touches a row another write may depend on (channel
    // insert before its videos, video insert before its download start, ...)
    // goes through ONE serial consumer, so database order == call order.
    // Independent `Task { await db.x() }` per write gave no such guarantee
    // (PS-15): a later `queued` could be overtaken by an earlier `downloading`.

    @ObservationIgnored private let database: DatabaseService
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let persistContinuation: AsyncStream<PersistOp>.Continuation
    @ObservationIgnored private let persistConsumer: Task<Void, Never>

    private struct PersistOp: Sendable {
        let context: String
        /// Failures are logged here and also reported to `completion`.
        let work: @Sendable (DatabaseService) async throws -> Void
        let retryDelays: [TimeInterval]
        let completion: (@Sendable (Error?) -> Void)?
    }

    init(database: DatabaseService = .shared, userDefaults: UserDefaults = .standard) {
        self.database = database
        self.userDefaults = userDefaults
        let (stream, continuation) = AsyncStream.makeStream(of: PersistOp.self)
        persistContinuation = continuation
        persistConsumer = Task.detached {
            for await op in stream {
                var failure: Error?
                var attempt = 0
                while true {
                    do {
                        try await op.work(database)
                        failure = nil
                        break
                    } catch {
                        failure = error
                        if attempt < op.retryDelays.count {
                            AppLogger.error("Persist [\(op.context)] failed (attempt \(attempt + 1)), retrying: \(error.localizedDescription)")
                            let ns = UInt64(max(0, op.retryDelays[attempt]) * 1_000_000_000)
                            try? await Task.sleep(nanoseconds: ns)
                            attempt += 1
                            continue
                        }
                        break
                    }
                }
                if let failure {
                    AppLogger.error("Persist [\(op.context)] failed: \(failure.localizedDescription)")
                }
                op.completion?(failure)
            }
        }
    }

    deinit {
        persistContinuation.finish()
    }

    /// Queues a database write behind every earlier one. Fire-and-forget:
    /// failures are logged by the consumer, never swallowed silently.
    func persistOrdered(
        _ context: String,
        _ work: @Sendable @escaping (DatabaseService) async throws -> Void
    ) {
        persistContinuation.yield(PersistOp(context: context, work: work, retryDelays: [], completion: nil))
    }

    /// Queues a write and waits for it. Retries after each delay in
    /// `retryDelays` (the consumer stays blocked meanwhile, so later writes
    /// keep their order) and throws the last error if it still fails.
    func persistOrderedAwaiting(
        _ context: String,
        retryDelays: [TimeInterval] = [],
        _ work: @Sendable @escaping (DatabaseService) async throws -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let op = PersistOp(context: context, work: work, retryDelays: retryDelays) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
            persistContinuation.yield(op)
        }
    }

    /// Resolves once every write queued before this call has been attempted.
    func flushPersistence() async {
        try? await persistOrderedAwaiting("flush") { _ in }
    }

    // MARK: - Lookup

    func videoById(_ id: UUID) -> Video? {
        for (_, vids) in videos {
            if let v = vids.first(where: { $0.id == id }) { return v }
        }
        return nil
    }

    func channelById(_ id: UUID) -> Channel? {
        channels.first { $0.id == id }
    }

    func videosForChannel(_ channelId: UUID) -> [Video] {
        videos[channelId] ?? []
    }

    func firstThumbnail(for channel: Channel) -> String? {
        videos[channel.id]?.first(where: { !$0.thumbnailPath.isEmpty })?.thumbnailPath
    }

    var allVideos: [Video] {
        videos.values.flatMap { $0 }
    }

    // MARK: - Load

    func load() async {
        do {
            try await database.open()
            let loaded = try await database.fetchAllChannels()
            channels = loaded
            for channel in channels {
                var vids = try await database.fetchVideos(forChannelId: channel.id)
                vids = await healInterruptedDownloads(vids)
                videos[channel.id] = vids
            }
            // Profiles + assignments + favorites
            profiles = try await database.fetchAllProfiles()
            profileChannels = try await database.fetchAllProfileChannels()
            profileFavorites = try await database.fetchAllProfileFavorites()
            profileHiddenChannels = try await database.fetchAllProfileHiddenChannels()
            playlists = try await database.fetchAllPlaylists()
            playlistVideos = try await database.fetchAllPlaylistVideos()
            excludedVideoIds = try await database.allExclusions()
            await ensureUpNextPlaylists()
            // Restore the persisted active profile if it still exists. If the
            // stored id refers to a deleted profile, fall back to nil so the
            // user picks again.
            if let stored = userDefaults.string(forKey: Self.activeProfileKey),
               let storedId = UUID(uuidString: stored),
               profiles.contains(where: { $0.id == storedId }) {
                activeProfileId = storedId
            } else {
                activeProfileId = nil
            }
            loadError = nil
            hasLoaded = true
        } catch {
            loadError = error.localizedDescription
            AppLogger.error("LibraryStore.load failed: \(error.localizedDescription)")
        }
    }

    /// Re-reads channels and videos from the database, replacing the
    /// in-memory copies. Used after bulk path rewrites (library
    /// relocation) so memory reflects exactly what was committed.
    func reloadFromDatabase() async {
        do {
            let loaded = try await database.fetchAllChannels()
            var fresh: [UUID: [Video]] = [:]
            for channel in loaded {
                fresh[channel.id] = try await database.fetchVideos(forChannelId: channel.id)
            }
            let exclusions = try await database.allExclusions()
            channels = loaded
            videos = fresh
            excludedVideoIds = exclusions
        } catch {
            AppLogger.error("LibraryStore.reloadFromDatabase failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Profile CRUD

    func addProfile(_ profile: Profile) {
        profiles.append(profile)
        profiles.sort { $0.sortOrder < $1.sortOrder }
        profileChannels[profile.id] = []
        // Every profile gets an "Up Next" system playlist as its active
        // queue from day one.
        let upNext = Playlist(profileId: profile.id, name: "Up Next", sortOrder: 0, isSystem: true)
        playlists.append(upNext)
        playlistVideos[upNext.id] = []
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx].activePlaylistId = upNext.id
        }
        persistOrdered("insertProfile") { database in
            try await database.insertProfile(profile)
            try await database.insertPlaylist(upNext)
            try await database.setActivePlaylist(profileId: profile.id, playlistId: upNext.id)
        }
    }

    // MARK: - Playlists

    /// Guarantees every profile has an "Up Next" system playlist set as
    /// active. Runs on load (covers profiles created before migration 9)
    /// and is idempotent.
    private func ensureUpNextPlaylists() async {
        for profile in profiles {
            let hasSystem = playlists.contains { $0.profileId == profile.id && $0.isSystem }
            if hasSystem {
                // Make sure something is active.
                if profile.activePlaylistId == nil,
                   let sys = playlists.first(where: { $0.profileId == profile.id && $0.isSystem }) {
                    if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
                        profiles[idx].activePlaylistId = sys.id
                    }
                    persistOrdered("seed active playlist") { database in
                        try await database.setActivePlaylist(profileId: profile.id, playlistId: sys.id)
                    }
                }
                continue
            }
            let upNext = Playlist(profileId: profile.id, name: "Up Next", sortOrder: 0, isSystem: true)
            playlists.append(upNext)
            playlistVideos[upNext.id] = []
            if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
                profiles[idx].activePlaylistId = upNext.id
            }
            persistOrdered("create Up Next") { database in
                try await database.insertPlaylist(upNext)
                try await database.setActivePlaylist(profileId: profile.id, playlistId: upNext.id)
            }
        }
    }

    func createPlaylist(profileId: UUID, name: String) -> Playlist {
        let count = playlists.filter { $0.profileId == profileId }.count
        let playlist = Playlist(profileId: profileId, name: name, sortOrder: count)
        playlists.append(playlist)
        playlistVideos[playlist.id] = []
        persistOrdered("createPlaylist") { database in
            try await database.insertPlaylist(playlist)
        }
        return playlist
    }

    func renamePlaylist(id: UUID, name: String) {
        guard let idx = playlists.firstIndex(where: { $0.id == id }), !playlists[idx].isSystem else { return }
        playlists[idx].name = name
        let snapshot = playlists[idx]
        persistOrdered("renamePlaylist") { database in
            try await database.updatePlaylist(snapshot)
        }
    }

    func deletePlaylist(id: UUID) {
        guard let pl = playlists.first(where: { $0.id == id }), !pl.isSystem else { return }
        playlists.removeAll { $0.id == id }
        playlistVideos.removeValue(forKey: id)
        // If it was the active playlist, fall back to the profile's Up Next.
        if let pIdx = profiles.firstIndex(where: { $0.activePlaylistId == id }) {
            let sys = playlists.first { $0.profileId == pl.profileId && $0.isSystem }
            profiles[pIdx].activePlaylistId = sys?.id
            let profileId = profiles[pIdx].id
            let fallback = sys?.id
            persistOrdered("reset active after delete") { database in
                try await database.setActivePlaylist(profileId: profileId, playlistId: fallback)
            }
        }
        persistOrdered("deletePlaylist") { database in
            try await database.deletePlaylist(id: id)
        }
    }

    func setActivePlaylist(profileId: UUID, playlistId: UUID?) {
        guard let idx = profiles.firstIndex(where: { $0.id == profileId }) else { return }
        profiles[idx].activePlaylistId = playlistId
        persistOrdered("setActivePlaylist") { database in
            try await database.setActivePlaylist(profileId: profileId, playlistId: playlistId)
        }
    }

    func setAutoPlaybackMode(profileId: UUID, mode: String) {
        guard let idx = profiles.firstIndex(where: { $0.id == profileId }) else { return }
        profiles[idx].autoPlaybackMode = mode
        persistOrdered("setAutoPlaybackMode") { database in
            try await database.setAutoPlaybackMode(profileId: profileId, mode: mode)
        }
    }

    func addToPlaylist(playlistId: UUID, videoId: UUID) {
        guard videoById(videoId) != nil else { return }   // FK would reject it anyway
        var list = playlistVideos[playlistId] ?? []
        guard !list.contains(videoId) else { return }   // dedupe
        let position = list.count
        list.append(videoId)
        playlistVideos[playlistId] = list
        persistOrdered("addToPlaylist") { database in
            try await database.addVideoToPlaylist(
                playlistId: playlistId, videoId: videoId, sortOrder: position
            )
        }
    }

    func removeFromPlaylist(playlistId: UUID, videoId: UUID) {
        playlistVideos[playlistId]?.removeAll { $0 == videoId }
        persistOrdered("removeFromPlaylist") { database in
            try await database.removeVideoFromPlaylist(
                playlistId: playlistId, videoId: videoId
            )
        }
    }

    func reorderPlaylist(playlistId: UUID, videoIds: [UUID]) {
        // Drop ids that don't exist (stale UI) and duplicates, preserving order.
        var seen = Set<UUID>()
        let cleaned = videoIds.filter { id in
            guard videoById(id) != nil, !seen.contains(id) else { return false }
            seen.insert(id)
            return true
        }
        playlistVideos[playlistId] = cleaned
        persistOrdered("reorderPlaylist") { database in
            try await database.setPlaylistVideos(playlistId: playlistId, videoIds: cleaned)
        }
    }

    func clearPlaylist(playlistId: UUID) {
        playlistVideos[playlistId] = []
        persistOrdered("clearPlaylist") { database in
            try await database.setPlaylistVideos(playlistId: playlistId, videoIds: [])
        }
    }

    func updateProfile(_ profile: Profile) {
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx] = profile
            persistOrdered("updateProfile") { database in
                try await database.updateProfile(profile)
            }
        }
    }

    func removeProfile(id: UUID) {
        profiles.removeAll { $0.id == id }
        profileChannels.removeValue(forKey: id)
        // The database cascades these; mirror that in memory so the bridge
        // payload doesn't keep advertising rows that no longer exist.
        profileFavorites.removeValue(forKey: id)
        profileHiddenChannels.removeValue(forKey: id)
        let ownedPlaylists = playlists.filter { $0.profileId == id }.map { $0.id }
        playlists.removeAll { $0.profileId == id }
        for plid in ownedPlaylists { playlistVideos.removeValue(forKey: plid) }
        if activeProfileId == id { activeProfileId = nil }
        persistOrdered("deleteProfile") { database in
            try await database.deleteProfile(id: id)
        }
    }

    func setProfileChannels(profileId: UUID, channelIds: [UUID]) {
        // Ignore ids for channels that don't exist (FK would reject them).
        var seen = Set<UUID>()
        let ids = channelIds.filter { cid in
            guard channelById(cid) != nil, !seen.contains(cid) else { return false }
            seen.insert(cid)
            return true
        }
        profileChannels[profileId] = Set(ids)
        persistOrdered("setProfileChannels") { database in
            try await database.setProfileChannels(
                profileId: profileId, channelIds: ids
            )
        }
    }

    /// Channels visible to the active profile in viewer mode. If there's no
    /// active profile (or no profiles at all), every channel is visible.
    func visibleChannels(for profileId: UUID?) -> [Channel] {
        guard let pid = profileId, let assigned = profileChannels[pid] else {
            return channels
        }
        return channels.filter { assigned.contains($0.id) }
    }

    // MARK: - Favorites

    func setChannelHidden(profileId: UUID, channelId: UUID, hidden: Bool) {
        var current = profileHiddenChannels[profileId] ?? []
        if hidden { current.insert(channelId) } else { current.remove(channelId) }
        profileHiddenChannels[profileId] = current
        persistOrdered("setChannelHidden") { database in
            if hidden {
                try await database.hideChannel(profileId: profileId, channelId: channelId)
            } else {
                try await database.unhideChannel(profileId: profileId, channelId: channelId)
            }
        }
    }

    func setFavorite(profileId: UUID, videoId: UUID, isFavorite: Bool) {
        var current = profileFavorites[profileId] ?? []
        if isFavorite { current.insert(videoId) } else { current.remove(videoId) }
        profileFavorites[profileId] = current
        persistOrdered("setFavorite") { database in
            if isFavorite {
                try await database.addFavorite(profileId: profileId, videoId: videoId)
            } else {
                try await database.removeFavorite(profileId: profileId, videoId: videoId)
            }
        }
    }

    /// A download that was mid-flight when the app last quit goes back to
    /// "queued" so `DownloadService.resumePendingDownloads()` picks it up
    /// automatically; yt-dlp resumes the .part file. Progress and the
    /// reserved `local_file_path` are KEPT (PS-23): the `.part` is still on
    /// disk, so showing 0 % and forgetting the path would be a lie and would
    /// let a title change orphan the partial file (PS-07).
    private func healInterruptedDownloads(_ vids: [Video]) async -> [Video] {
        var healed = vids
        var changed: [Video] = []
        for i in healed.indices where healed[i].downloadState == .downloading {
            healed[i].downloadState = .queued
            healed[i].downloadError = nil
            AppLogger.info("Re-queued interrupted download for video \(healed[i].id)")
            changed.append(healed[i])
        }
        if !changed.isEmpty {
            let snapshot = changed
            persistOrdered("heal interrupted") { database in
                try await database.persistVideos(snapshot)
            }
        }
        return healed
    }

    // MARK: - Channel CRUD

    /// Returns a folder name derived from `base` that no existing channel
    /// uses (appending -2, -3, … as needed). Two channels sharing a folder
    /// would otherwise share — and on delete, destroy — each other's files.
    func uniqueFolderName(base: String) -> String {
        let cleaned = base.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let root = cleaned.isEmpty ? "channel" : cleaned
        let taken = Set(channels.map { $0.sanitizedFolderName })
        if !taken.contains(root) { return root }
        var n = 2
        while taken.contains("\(root)-\(n)") { n += 1 }
        return "\(root)-\(n)"
    }

    func addChannel(_ channel: Channel) {
        channels.append(channel)
        channels.sort { $0.sortOrder < $1.sortOrder }
        videos[channel.id] = []

        undoManager?.registerUndo(withTarget: self) { [channelId = channel.id] target in
            Task { @MainActor in
                target.removeChannel(id: channelId, registerRedo: true)
            }
        }
        undoManager?.setActionName("Add Channel")

        persistOrdered("insertChannel") { database in
            try await database.insertChannel(channel)
        }
    }

    func removeChannel(id: UUID, registerRedo: Bool = false) {
        guard let channel = channelById(id) else { return }
        let channelVideos = videos[id] ?? []
        let removedVideoIds = Set(channelVideos.map { $0.id })

        channels.removeAll { $0.id == id }
        videos.removeValue(forKey: id)
        excludedVideoIds.removeValue(forKey: id)   // mirrors ON DELETE CASCADE
        pruneReferences(toChannel: id, videoIds: removedVideoIds)

        if registerRedo {
            undoManager?.registerUndo(withTarget: self) { [ch = channel, vids = channelVideos] target in
                Task { @MainActor in
                    target.addChannel(ch)
                    for v in vids { target.addVideo(v) }
                }
            }
        } else {
            undoManager?.registerUndo(withTarget: self) { [ch = channel, vids = channelVideos] target in
                Task { @MainActor in
                    target.channels.append(ch)
                    target.videos[ch.id] = vids
                    target.persistOrdered("undo deleteChannel") { database in
                        try await database.insertChannel(ch)
                        try await database.insertVideos(vids)
                    }
                }
            }
            undoManager?.setActionName("Delete Channel")
        }

        persistOrdered("deleteChannel") { database in
            try await database.deleteChannel(id: id)
        }
    }

    func updateChannel(_ channel: Channel) {
        if let idx = channels.firstIndex(where: { $0.id == channel.id }) {
            let old = channels[idx]
            channels[idx] = channel

            undoManager?.registerUndo(withTarget: self) { target in
                Task { @MainActor in target.updateChannel(old) }
            }
            undoManager?.setActionName("Rename Channel")

            persistOrdered("updateChannel") { database in
                try await database.updateChannel(channel)
            }
        }
    }

    func moveChannels(from source: IndexSet, to destination: Int) {
        channels.move(fromOffsets: source, toOffset: destination)
        for (i, var ch) in channels.enumerated() {
            ch.sortOrder = i
            channels[i] = ch
        }
        let reordered = channels
        persistOrdered("moveChannels") { database in
            try await database.updateChannelsBatched(reordered)
        }
    }

    // MARK: - Video CRUD

    /// Adding a video manually (or undoing a delete) lifts any tombstone for
    /// the same youtube id (D10); the sync path filters exclusions out
    /// before it ever calls this.
    func addVideo(_ video: Video) {
        var arr = videos[video.channelId] ?? []
        arr.append(video)
        videos[video.channelId] = arr
        clearExclusion(channelId: video.channelId, youtubeVideoId: video.youtubeVideoId)

        undoManager?.registerUndo(withTarget: self) { [vid = video] target in
            Task { @MainActor in target.removeVideo(id: vid.id) }
        }
        undoManager?.setActionName("Add Video")

        persistOrdered("insertVideo") { database in
            try await database.insertVideo(video)
        }
    }

    /// Bulk add for sync: one in-memory append and ONE database transaction
    /// (all rows or none). No per-video undo registration.
    func addVideos(_ newVideos: [Video]) {
        guard !newVideos.isEmpty else { return }
        for video in newVideos {
            videos[video.channelId, default: []].append(video)
            clearExclusion(channelId: video.channelId, youtubeVideoId: video.youtubeVideoId)
        }
        persistOrdered("insertVideos") { database in
            try await database.insertVideos(newVideos)
        }
    }

    func removeVideo(id: UUID) {
        guard let video = videoById(id) else { return }
        videos[video.channelId]?.removeAll { $0.id == id }
        pruneReferences(toChannel: nil, videoIds: [id])

        undoManager?.registerUndo(withTarget: self) { [v = video] target in
            Task { @MainActor in target.addVideo(v) }
        }
        undoManager?.setActionName("Remove Video")

        persistOrdered("deleteVideo") { database in
            try await database.deleteVideo(id: id)
        }
    }

    /// In-memory only. Callers that change anything worth surviving a
    /// relaunch must also persist (or use `updateVideoAndPersist`).
    func updateVideo(_ video: Video) {
        guard let idx = videos[video.channelId]?.firstIndex(where: { $0.id == video.id }) else { return }
        videos[video.channelId]?[idx] = video
    }

    /// Updates memory and writes the full row to the database.
    func updateVideoAndPersist(_ video: Video, context: String) {
        guard videos[video.channelId]?.contains(where: { $0.id == video.id }) == true else { return }
        updateVideo(video)
        persistOrdered(context) { database in
            try await database.updateVideo(video)
        }
    }

    // MARK: - Exclusions (D10: deleted source videos stay deleted)

    func isExcluded(channelId: UUID, youtubeVideoId: String) -> Bool {
        excludedVideoIds[channelId]?.contains(youtubeVideoId) == true
    }

    /// Remembers that the parent deleted this video so sync skips it. Call
    /// alongside `removeVideo` for videos of source channels.
    func excludeVideo(_ video: Video) {
        let channelId = video.channelId
        let youtubeId = video.youtubeVideoId
        guard excludedVideoIds[channelId]?.contains(youtubeId) != true else { return }
        excludedVideoIds[channelId, default: []].insert(youtubeId)
        let deletedAt = Date()
        persistOrdered("addExclusion") { database in
            try await database.addExclusion(channelId: channelId, youtubeVideoId: youtubeId, deletedAt: deletedAt)
        }
    }

    /// Lifts a tombstone (manual re-add of the same video). No-op if absent.
    func clearExclusion(channelId: UUID, youtubeVideoId: String) {
        guard excludedVideoIds[channelId]?.contains(youtubeVideoId) == true else { return }
        excludedVideoIds[channelId]?.remove(youtubeVideoId)
        if excludedVideoIds[channelId]?.isEmpty == true { excludedVideoIds.removeValue(forKey: channelId) }
        persistOrdered("removeExclusion") { database in
            try await database.removeExclusion(channelId: channelId, youtubeVideoId: youtubeVideoId)
        }
    }

    // MARK: - Download state transitions (ordered, column-scoped)
    //
    // Each method mutates the CURRENT stored copy in memory (never a caller's
    // stale snapshot, PS-05) and queues the matching column-scoped database
    // write behind everything queued before it, so a later `queued` can never
    // be overtaken by an earlier `downloading`. A video that is no longer in
    // memory (deleted mid-download) is skipped entirely: no resurrection and
    // no 0-row write error.

    /// Mutates the stored copy of a video in memory only (progress ticks,
    /// phase-derived fields). Returns the updated video, or nil if the video
    /// is gone. Use the `persistDownload*` methods for state that must
    /// survive a relaunch.
    @discardableResult
    func updateVideoDownloadFields(id: UUID, _ mutate: (inout Video) -> Void) -> Video? {
        for channelId in videos.keys {
            guard let idx = videos[channelId]?.firstIndex(where: { $0.id == id }) else { continue }
            guard var video = videos[channelId]?[idx] else { return nil }
            mutate(&video)
            videos[channelId]?[idx] = video
            return video
        }
        return nil
    }

    /// `queued → downloading` with the reserved output path persisted (D6).
    /// `title == nil` keeps the current title.
    @discardableResult
    func persistDownloadStarted(id: UUID, reservedPath: String, title: String? = nil) -> Bool {
        guard updateVideoDownloadFields(id: id, { v in
            v.downloadState = .downloading
            v.localFilePath = reservedPath
            if let title { v.title = title }
            v.downloadError = nil
            v.downloadErrorKind = nil
            v.nextAttemptAt = nil
        }) != nil else { return false }
        persistOrdered("markDownloadStarted") { database in
            try await database.markDownloadStarted(id: id, reservedPath: reservedPath, title: title)
        }
        return true
    }

    /// Back to `queued` (pause, interrupt, or retry eligibility). The reserved
    /// path stays; progress stays unless `keepProgress` is false.
    ///
    /// Progress ticks are memory-only (a write per tick would be a write storm),
    /// so the column-scoped `markQueued` can only keep the database's STALE
    /// value, normally 0. When progress is kept, the in-memory value is written
    /// right behind it, so a relaunch shows "Paused 40 %" for a `.part` that
    /// holds 40 % (LM-9/SC-7). Written from the CURRENT stored copy, ordered
    /// behind every earlier write, so it cannot revert anything.
    @discardableResult
    func persistDownloadQueued(id: UUID, keepProgress: Bool) -> Bool {
        guard let queued = updateVideoDownloadFields(id: id, { v in
            v.downloadState = .queued
            if !keepProgress { v.downloadProgress = 0 }
            v.downloadError = nil
            v.downloadErrorKind = nil
            v.nextAttemptAt = nil
        }) else { return false }
        let progressSnapshot: Video? = (keepProgress && queued.downloadProgress > 0) ? queued : nil
        persistOrdered("markQueued") { database in
            try await database.markQueued(id: id, keepProgress: keepProgress)
            if let progressSnapshot { try await database.updateVideo(progressSnapshot) }
        }
        return true
    }

    /// Failure bookkeeping + `error` state. `kind` is a `DownloadFailureKind`
    /// raw value; `nextAttemptAt == nil` means parked.
    @discardableResult
    func persistDownloadFailed(
        id: UUID, kind: String?, message: String,
        attemptCount: Int, lastAttemptAt: Date?, nextAttemptAt: Date?
    ) -> Bool {
        guard updateVideoDownloadFields(id: id, { v in
            v.downloadState = .error
            v.downloadError = message
            v.downloadErrorKind = kind
            v.attemptCount = attemptCount
            v.lastAttemptAt = lastAttemptAt
            v.nextAttemptAt = nextAttemptAt
        }) != nil else { return false }
        persistOrdered("markFailed") { database in
            try await database.markFailed(
                id: id, kind: kind, message: message, attemptCount: attemptCount,
                lastAttemptAt: lastAttemptAt, nextAttemptAt: nextAttemptAt
            )
        }
        return true
    }

    /// Success. Memory flips to `.ready` immediately (the file is on disk and
    /// playable); the database write is awaited and retried after each delay
    /// in `retryDelays` (D9: 1/2/4 s). Throws only if every attempt failed,
    /// which the caller must NOT treat as a download failure. Returns false
    /// without touching the database if the video was deleted meanwhile.
    @discardableResult
    func persistDownloadFinalized(
        id: UUID, path: String, thumbnailPath: String,
        duration: Double, thumbnailVersion: Int,
        retryDelays: [TimeInterval] = [1, 2, 4]
    ) async throws -> Bool {
        let finishedAt = Date()
        guard updateVideoDownloadFields(id: id, { v in
            v.downloadedAt = finishedAt
            v.downloadState = .ready
            v.downloadProgress = 1.0
            v.localFilePath = path
            v.thumbnailPath = thumbnailPath
            v.durationSeconds = duration
            v.thumbnailVersion = thumbnailVersion
            v.downloadError = nil
            v.downloadErrorKind = nil
            v.attemptCount = 0
            v.nextAttemptAt = nil
        }) != nil else { return false }
        try await persistOrderedAwaiting("finalizeDownload", retryDelays: retryDelays) { database in
            do {
                try await database.finalizeDownload(
                    id: id, path: path, thumbnailPath: thumbnailPath,
                    duration: duration, thumbnailVersion: thumbnailVersion,
                    downloadedAt: finishedAt
                )
            } catch DatabaseError.unexpectedRowCount(_, _, _, 0) {
                // Deleted after the memory check: nothing to persist, and
                // retrying would only stall the queue.
                AppLogger.info("finalizeDownload: video \(id) no longer in the database")
            }
        }
        return true
    }

    func moveVideos(in channelId: UUID, from source: IndexSet, to destination: Int) {
        guard var arr = videos[channelId] else { return }
        arr.move(fromOffsets: source, toOffset: destination)
        for (i, var v) in arr.enumerated() {
            v.sortOrder = i
            arr[i] = v
        }
        videos[channelId] = arr
        let updated = arr
        persistOrdered("moveVideos") { database in
            try await database.updateVideosBatched(updated)
        }
    }

    func updateResumePosition(videoId: UUID, seconds: Double) {
        if var video = videoById(videoId) {
            video.resumePositionSeconds = seconds
            updateVideo(video)
        }
        persistOrdered("updateResumePosition") { database in
            try await database.updateResumePosition(videoId: videoId, seconds: seconds)
        }
    }

    // MARK: - Reference pruning
    //
    // The database cascades deletes through playlist_videos,
    // profile_favorites, profile_channels and profile_hidden_channels.
    // Mirror that in memory so the next bridge payload doesn't reference
    // ids that no longer exist.

    private func pruneReferences(toChannel channelId: UUID?, videoIds: Set<UUID>) {
        if !videoIds.isEmpty {
            for (plid, list) in playlistVideos {
                let filtered = list.filter { !videoIds.contains($0) }
                if filtered.count != list.count { playlistVideos[plid] = filtered }
            }
            for (pid, favs) in profileFavorites {
                let filtered = favs.subtracting(videoIds)
                if filtered.count != favs.count { profileFavorites[pid] = filtered }
            }
        }
        if let cid = channelId {
            for (pid, set) in profileChannels where set.contains(cid) {
                profileChannels[pid] = set.subtracting([cid])
            }
            for (pid, set) in profileHiddenChannels where set.contains(cid) {
                profileHiddenChannels[pid] = set.subtracting([cid])
            }
        }
    }

    // MARK: - Persistence Helper

    func persist(
        _ context: String,
        _ op: @Sendable @escaping () async throws -> Void
    ) async {
        do { try await op() }
        catch { AppLogger.error("Persist [\(context)] failed: \(error.localizedDescription)") }
    }
}
