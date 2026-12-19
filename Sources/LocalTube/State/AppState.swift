import Foundation
import Observation

// MARK: - App Mode

enum AppMode: Equatable {
    case viewer
    case editor
}

enum PendingPinAction: Sendable {
    /// PIN unlocks the global Admin shell.
    case admin
    /// PIN unlocks the inline edit layer (sets `isEditing = true`).
    case edit
}

/// What happens when a channel-initiated video ends. Per profile;
/// stored on `profiles.auto_playback_mode`. Queue playback ignores this
/// (it always advances to the next queued item).
enum PlaybackMode: String, CaseIterable, Sendable {
    case exit          // return to channel view (default)
    case sequential    // play the next video in the channel
    case repeatOne     // replay the same video
    case random        // play a random video from the channel

    var next: PlaybackMode {
        let all = PlaybackMode.allCases
        let idx = all.firstIndex(of: self) ?? 0
        return all[(idx + 1) % all.count]
    }
}

/// Where the current playback originated, which drives end-of-video
/// behaviour. Channel → apply PlaybackMode. Queue → advance the queue.
enum PlaybackSource: Sendable, Equatable {
    case channel(UUID)
    case queue(UUID)   // playlist id
}

// MARK: - Navigation Destination

enum ViewerDestination: Hashable {
    case channel(UUID)
    case player(UUID)
}

// MARK: - App State
//
// Root state container injected via `.environment(appState)`. Holds:
//   • Library data + CRUD (delegated to `library: LibraryStore`)
//   • UI navigation state (viewerPath, currentVideoId, editor selection)
//   • Mode + onboarding gates (viewer/editor, PIN, dependency checks)
//   • Service references with lifecycle (downloadService, dependencyService)
//
// LibraryStore was split out so the domain CRUD is testable in isolation.
// Forwarding helpers below preserve compatibility with existing call sites
// that go through `appState.channels`, `appState.addVideo(_:)`, etc.

@Observable
@MainActor
final class AppState {
    // MARK: - Library

    let library: LibraryStore

    // MARK: - Navigation

    var viewerPath: [ViewerDestination] = []
    var currentVideoId: UUID?

    // MARK: - Mode

    var appMode: AppMode = .viewer
    // editorRemainingSeconds remains as a computed always-zero so any
    // stale bridge payload reader still sees a sane value during the
    // migration. The auto-lock timer was removed in the editing-model
    // redesign — parents now have to explicitly Exit Admin / Exit Edit.
    var editorRemainingSeconds: Int { 0 }

    /// Inline edit layer flag (separate from `.editor` admin mode).
    /// When true, the active profile's Library/Channel page renders edit
    /// affordances (drag handles, remove buttons) and blocks navigation
    /// into deeper layers. Mutually exclusive with `.editor` admin mode —
    /// entering one clears the other.
    var isEditing: Bool = false

    /// Tracks what to do after a successful PIN entry — admin (the
    /// global editor) vs. edit (the inline edit layer). Defaults to
    /// `.admin` for back-compat with the existing picker flow.
    var pendingPinAction: PendingPinAction = .admin

    // MARK: - Onboarding / Gates

    var isOnboarding: Bool = false
    var needsPINSetup: Bool = false
    var showPINEntry: Bool = false

    /// False when a download folder is configured but currently
    /// unreachable (external drive unplugged, share offline). The UI shows
    /// a "library unavailable" screen with Retry / Locate instead of
    /// onboarding, and downloads pause until it comes back.
    var libraryFolderAvailable: Bool = true

    // MARK: - Downloads

    /// Any change to the queue (enqueue, retry, trim) tells the shell so it can
    /// re-evaluate keep-awake: a queue that grows while the window is closed
    /// would otherwise let the Mac idle-sleep through the night (SC-1, RE-1).
    var downloadQueue: [DownloadQueueItem] = [] {
        didSet { queueMayHaveChanged() }
    }

    /// Fired (main actor) whenever the queue may have grown or shrunk: after
    /// enqueue / requeue / sync / verify paths and on every queue mutation.
    /// The shell evaluates `KeepAwakePolicy` here. Cheap and idempotent.
    @ObservationIgnored var onQueueMayHaveChanged: (@MainActor () -> Void)?

    func queueMayHaveChanged() { onQueueMayHaveChanged?() }

    // MARK: - Settings

    var settings: AppSettings = AppSettings()

    // MARK: - Dependencies

    /// Assigning a status means a dependency check ran: the gate is told too
    /// (old call sites that assign after `dependencyService.checkAll()` keep
    /// working; new code uses `applyDependencyStatus(_:checked:)`).
    var dependencyStatus = DependencyStatus() {
        didSet {
            guard !applyingDependencyStatus else { return }
            dependenciesChecked = true
            downloadGate.setDependencies(dependencyStatus.gateHealth(checked: true))
        }
    }
    @ObservationIgnored private var applyingDependencyStatus = false
    /// False until a dependency check has actually run. Unchecked is "unknown"
    /// to the gate and never blocks downloads (SD-10).
    private(set) var dependenciesChecked = false

    // MARK: - Editor State

    var editorSelectedChannelId: UUID?

    // MARK: - Undo

    var undoManager: UndoManager? {
        didSet { library.undoManager = undoManager }
    }

    // MARK: - Sync State

    /// Channel IDs currently being synced; observed by the bridge to show/hide indicators.
    var syncingChannelIds: Set<UUID> = []

    /// Set by `verify()` when too many files looked missing to be believed
    /// (volume swap): `requeueMissingAndFailed` then leaves ready videos alone
    /// until a later verify finds a plausible count again (L12).
    var missingRequeueHeld = false

    /// Why an automatic sync was postponed because a video was being watched;
    /// replayed by `resumeDeferredWork()` (AC-1, PL-07).
    private(set) var deferredAutoSyncReason: String?
    /// How recent a sync the replay leaves alone (see `AutoCheckPolicy.shouldList`);
    /// the broadest of the postponed requests. nil while nothing is postponed.
    @ObservationIgnored private var deferredAutoSyncSkip: TimeInterval?
    @ObservationIgnored private var autoSyncRunning = false
    /// True while a sweep runs (tests wait on it).
    var isAutoSyncRunning: Bool { autoSyncRunning }
    /// The running sweep's freshness rule (see `AutoCheckPolicy.shouldList`).
    @ObservationIgnored private var currentSweepSkip: TimeInterval?
    /// A broader request (window edge, manual check) that arrived mid-sweep:
    /// it runs once the current sweep is done instead of being dropped.
    @ObservationIgnored private var broaderSweepRequest: (reason: String, skip: TimeInterval)?
    /// What the most recent sync did (log / diagnostics / tests).
    private(set) var lastSyncPlanSummary: String?

    /// A library verify postponed because a video was being watched (RA-5);
    /// replayed through `onDeferredVerifyReady` when watching ends.
    private(set) var verifyDeferred = false
    /// The shell runs its verify + UI refresh here (set by AppDelegate).
    @ObservationIgnored var onDeferredVerifyReady: (@MainActor () -> Void)?

    // MARK: Periodic work driven by the gate heartbeat
    //
    // All of it is cheap to decide (a few comparisons) and rate-limited, so it
    // can hang off a 60 s timer: the staleness catch-up for the automatic
    // check, the in-window retry of failed downloads and the re-check of
    // missing tools. Times come from the gate's clock so tests control them.

    /// When the last automatic sweep started (any reason).
    @ObservationIgnored private var lastAutoSweepAt: Date?
    /// Catch-up sweeps in a row that did not clear staleness (backoff).
    @ObservationIgnored private var staleAttemptStreak = 0
    @ObservationIgnored private var lastRetryTickAt: Date?
    @ObservationIgnored private var lastDependencyRecheckAt: Date?
    @ObservationIgnored private var dependencyRecheckRunning = false
    @ObservationIgnored var lastWakeAt: Date?
    /// Seconds after a wake before the catch-up sweep may run (network settle).
    @ObservationIgnored var wakeSettleSeconds: TimeInterval = AutoCheckPolicy.wakeSettleSeconds
    /// Test seam: replaces `dependencyService.checkAll()` in the re-check.
    @ObservationIgnored var dependencyRechecker: (@MainActor () async -> DependencyStatus)?
    /// Test seam: replaces the filesystem probe behind `probeLibraryFolderAvailability`.
    @ObservationIgnored var libraryAvailabilityProbe: (@Sendable (_ settings: AppSettings) -> Bool)?
    @ObservationIgnored private var libraryProbeInFlight = false

    /// Admin session = the PIN-gated Admin shell or the inline edit layer. The
    /// same rule as `BridgeAuthorization`; the main-menu commands use it so the
    /// menu cannot do what the bridge refuses (BA-4).
    var isAdminSession: Bool { appMode == .editor || isEditing }

    // Test seams: the real implementations spawn yt-dlp.
    @ObservationIgnored var channelListFetcher: (@Sendable (_ youtubeChannelId: String, _ limit: Int?, _ timeout: TimeInterval) async throws -> [ChannelSyncEntry])?
    @ObservationIgnored var bannerFetcher: (@Sendable (_ youtubeChannelId: String, _ folderName: String, _ root: String) async -> String?)?
    // Same seams, but they also see the launch check the real helpers get
    // (`launchLatch.mayLaunch`), so a test can play the helper that is stopped
    // right before it would spawn (PS-1).
    @ObservationIgnored var gatedChannelListFetcher: (@Sendable (_ youtubeChannelId: String, _ limit: Int?, _ timeout: TimeInterval, _ shouldLaunch: @Sendable () -> Bool) async throws -> [ChannelSyncEntry])?
    @ObservationIgnored var gatedBannerFetcher: (@Sendable (_ youtubeChannelId: String, _ folderName: String, _ root: String, _ shouldLaunch: @Sendable () -> Bool) async throws -> String?)?
    /// Test seam for the post-wake network settle sleep (the fake clock moves instead).
    @ObservationIgnored var settleSleeper: (@Sendable (_ seconds: TimeInterval) async -> Void)?
    @ObservationIgnored private var cachedVolumeName: (root: String, name: String)?

    // MARK: - Services (held here for lifecycle)

    let dependencyService = DependencyService()
    /// The single authority for "may we download right now?" (PLAN §3.1).
    /// `setup()` wires its verdict changes to the download service.
    let downloadGate: DownloadGate

    /// The shell's hook into gate verdict changes (bridge event, UI refresh).
    /// `setup()` owns `downloadGate.onStateChange` and calls this AFTER the
    /// download service has reacted, so the UI never shows a verdict the
    /// engine has not yet acted on. Set it; never replace the gate's closure.
    @ObservationIgnored var onGateVerdictChanged: (@MainActor (_ old: DownloadGateState, _ new: DownloadGateState) -> Void)?
    var downloadService = DownloadService()
    let maintenance = LibraryMaintenanceService()

    /// Thread-safe mirror of "a video is being watched" for the class-B helper
    /// spawns (channel listing, banner, thumbnail frames): handed to
    /// `ShellRunner` as `shouldLaunch`, which is read on the spawning thread
    /// right before `exec`, where the gate cannot be asked. Closed BEFORE the
    /// engine kills anything when the player appears, so a helper is either
    /// refused or already registered and killed; it can no longer slip in
    /// between "nobody is watching" and "spawned" (PS-1).
    let launchLatch = P1aLaunchGuard()

    /// Re-reads the gate into the latch. Cheap; called from every path that
    /// can change the watching verdict.
    func refreshLaunchLatch() {
        launchLatch.setBlocked(isQuitting || downloadGate.isWatching)
    }

    /// Set when the app starts quitting; the latch then stays closed whatever
    /// the gate does during the exit pump.
    private(set) var isQuitting = false
    func markQuitting() {
        isQuitting = true
        refreshLaunchLatch()
    }

    // MARK: - External hooks (set by WebWindowController)

    /// Called every second while editor mode is active with remaining lock seconds.
    var onEditorTimerTick: (@MainActor (Int) -> Void)?

    /// Triggers a Sparkle update check. Set by AppDelegate, invoked from the
    /// Settings → About button through the bridge.
    var checkForUpdatesHandler: (@MainActor () -> Void)?

    // MARK: - App info

    /// "1.0.34 (35)" — from the bundle's Info.plist. Shown in Settings → About.
    static let appVersion: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }()

    // MARK: - Init

    /// `library` and `downloadGate` are injectable so tests can use a temp
    /// database store and a fake clock; the app uses the defaults.
    init(library: LibraryStore? = nil, downloadGate: DownloadGate? = nil) {
        self.library = library ?? LibraryStore()
        self.downloadGate = downloadGate ?? DownloadGate()
    }

    // MARK: - Library Loading

    func setup() {
        downloadService.appState = self
        maintenance.appState = self
        // Every verdict change reaches the engine: open → resume, anything
        // else → suspend (synchronously, before the caller's next statement).
        downloadGate.onStateChange = { [weak self] old, new in
            guard let self else { return }
            // Before anything is killed: helpers about to spawn must see it (PS-1).
            self.refreshLaunchLatch()
            self.downloadService.gateStateDidChange(from: old, to: new)
            // Watching just ended (player closed and the grace is over):
            // replay what was postponed (sync, thumbnails).
            if case .pausedWatching = old, !self.downloadGate.isWatching {
                self.resumeDeferredWork()
            }
            self.onGateVerdictChanged?(old, new)
        }
        // The player opened but the verdict did not change (the published one
        // lagged): kill anything running all the same (SC-11).
        downloadGate.onPlayerAppeared = { [weak self] in
            self?.refreshLaunchLatch()
            self?.downloadService.gateStateDidChange(from: .pausedWatching, to: .pausedWatching)
        }
        downloadGate.onHeartbeat = { [weak self] in self?.gateHeartbeat() }
        library.undoManager = undoManager
    }

    func loadLibrary() async {
        await library.load()
    }

    /// Library database error from launch, if any (nil = healthy).
    var libraryLoadError: String? { library.loadError }

    /// The library loaded completely. A partial or failed load must never feed
    /// sync or the download queue: a channel whose videos did not load looks
    /// like a first sync and would re-download everything under new ids (LC-8).
    var libraryIsHealthy: Bool { library.hasLoaded && library.loadError == nil }

    /// Re-checks whether the configured download folder is reachable and
    /// updates `libraryFolderAvailable`. Returns the new value. The check is a
    /// synchronous stat: launch / bridge callers only. Timers and observers use
    /// `probeLibraryFolderAvailability()`, which keeps the stat off the main
    /// actor (a stalled SMB/NFS share must not freeze the UI).
    @discardableResult
    func refreshLibraryFolderAvailability() -> Bool {
        let available: Bool
        if settings.downloadFolderPath == nil {
            available = true   // nothing configured yet → onboarding, not "unavailable"
        } else {
            available = SettingsService.isDownloadFolderAvailable(settings)
        }
        applyLibraryAvailability(available)
        return available
    }

    /// Same as `refreshLibraryFolderAvailability`, but the stat runs on a
    /// background thread. `changed` is relative to the state when the answer
    /// arrives, so a concurrent synchronous refresh (the bridge's Retry button)
    /// is not reported twice. Only one probe is in flight at a time: a hung
    /// share does not pile up threads, callers just see the last known value.
    func probeLibraryFolderAvailability() async -> (available: Bool, changed: Bool) {
        guard !libraryProbeInFlight else { return (libraryFolderAvailable, false) }
        libraryProbeInFlight = true
        defer { libraryProbeInFlight = false }
        let snapshot = settings
        let probe = libraryAvailabilityProbe
        let available: Bool
        if snapshot.downloadFolderPath == nil {
            available = true
        } else {
            available = await Task.detached(priority: .utility) {
                probe?(snapshot) ?? SettingsService.isDownloadFolderAvailable(snapshot)
            }.value
        }
        // The folder was re-pointed while we looked: the answer is for another path.
        guard settings.downloadFolderPath == snapshot.downloadFolderPath else {
            return (libraryFolderAvailable, false)
        }
        return (available, applyLibraryAvailability(available))
    }

    /// Stores the availability, tells the gate (it pauses downloads and kills
    /// running ones while the folder is gone and reopens when it returns) and
    /// returns whether the value changed.
    @discardableResult
    private func applyLibraryAvailability(_ available: Bool) -> Bool {
        let changed = available != libraryFolderAvailable
        if changed {
            AppLogger.info("Library folder availability changed: \(available)")
        }
        libraryFolderAvailable = available
        downloadGate.setLibraryAvailable(available)
        return changed
    }

    // MARK: - Library Forwarders
    //
    // Keep existing call sites (views, bridge handlers, services) working by
    // proxying the channel/video accessors. New code can call `library.X`
    // directly; these forwarders are not deprecated yet because they read
    // cleanly enough at call sites.

    var channels: [Channel] {
        get { library.channels }
        set { library.channels = newValue }
    }

    var videos: [UUID: [Video]] {
        get { library.videos }
        set { library.videos = newValue }
    }

    func videoById(_ id: UUID) -> Video?        { library.videoById(id) }
    func channelById(_ id: UUID) -> Channel?    { library.channelById(id) }
    func videosForChannel(_ id: UUID) -> [Video] { library.videosForChannel(id) }
    func firstThumbnail(for ch: Channel) -> String? { library.firstThumbnail(for: ch) }

    // Profile forwarders
    var profiles: [Profile] {
        get { library.profiles }
        set { library.profiles = newValue }
    }
    var profileChannels: [UUID: Set<UUID>] {
        get { library.profileChannels }
        set { library.profileChannels = newValue }
    }
    var activeProfileId: UUID? {
        get { library.activeProfileId }
        set { library.activeProfileId = newValue }
    }
    func addProfile(_ p: Profile)            { library.addProfile(p) }
    func updateProfile(_ p: Profile)         { library.updateProfile(p) }
    func removeProfile(id: UUID)             { library.removeProfile(id: id) }
    func setProfileChannels(profileId: UUID, channelIds: [UUID]) {
        library.setProfileChannels(profileId: profileId, channelIds: channelIds)
    }

    // Favorites forwarders
    var profileFavorites: [UUID: Set<UUID>] {
        get { library.profileFavorites }
        set { library.profileFavorites = newValue }
    }
    func setFavorite(profileId: UUID, videoId: UUID, isFavorite: Bool) {
        library.setFavorite(profileId: profileId, videoId: videoId, isFavorite: isFavorite)
    }

    // Hidden-channel forwarders
    var profileHiddenChannels: [UUID: Set<UUID>] {
        get { library.profileHiddenChannels }
        set { library.profileHiddenChannels = newValue }
    }
    func setChannelHidden(profileId: UUID, channelId: UUID, hidden: Bool) {
        library.setChannelHidden(profileId: profileId, channelId: channelId, hidden: hidden)
    }

    // Playlist forwarders
    var playlists: [Playlist] {
        get { library.playlists }
        set { library.playlists = newValue }
    }
    var playlistVideos: [UUID: [UUID]] {
        get { library.playlistVideos }
        set { library.playlistVideos = newValue }
    }
    @discardableResult
    func createPlaylist(profileId: UUID, name: String) -> Playlist {
        library.createPlaylist(profileId: profileId, name: name)
    }
    func renamePlaylist(id: UUID, name: String)        { library.renamePlaylist(id: id, name: name) }
    func deletePlaylist(id: UUID)                      { library.deletePlaylist(id: id) }
    func setActivePlaylist(profileId: UUID, playlistId: UUID?) {
        library.setActivePlaylist(profileId: profileId, playlistId: playlistId)
    }
    func addToPlaylist(playlistId: UUID, videoId: UUID)      { library.addToPlaylist(playlistId: playlistId, videoId: videoId) }
    func removeFromPlaylist(playlistId: UUID, videoId: UUID) { library.removeFromPlaylist(playlistId: playlistId, videoId: videoId) }
    func reorderPlaylist(playlistId: UUID, videoIds: [UUID]) { library.reorderPlaylist(playlistId: playlistId, videoIds: videoIds) }
    func clearPlaylist(playlistId: UUID)                    { library.clearPlaylist(playlistId: playlistId) }

    /// The active profile's channel-playback mode (defaults to .exit).
    var activeProfileAutoPlaybackMode: PlaybackMode {
        guard let pid = activeProfileId,
              let p = profiles.first(where: { $0.id == pid }),
              let raw = p.autoPlaybackMode,
              let mode = PlaybackMode(rawValue: raw) else { return .exit }
        return mode
    }
    func setAutoPlaybackMode(profileId: UUID, mode: PlaybackMode) {
        library.setAutoPlaybackMode(profileId: profileId, mode: mode.rawValue)
    }

    func addChannel(_ channel: Channel)         { library.addChannel(channel) }

    /// Removes a channel from the library and deletes its folder
    /// (videos, thumbnails, banner) from disk. Any in-flight downloads for
    /// the channel are cancelled first so nothing keeps writing into the
    /// folder being removed.
    func removeChannel(id: UUID, registerRedo: Bool = false) {
        guard let channel = channelById(id) else { return }
        let channelVideoIds = Set(videosForChannel(id).map { $0.id })
        downloadService.cancelDownloads(forVideoIds: channelVideoIds)

        let others = channels.filter { $0.id != id }
        let root = settings.downloadFolderPath

        library.removeChannel(id: id, registerRedo: registerRedo)
        if editorSelectedChannelId == id { editorSelectedChannelId = nil }

        if let root, !root.isEmpty, SettingsService.isDirectory(atPath: root) {
            Task {
                _ = await LibraryMaintenanceService.deleteFolder(for: channel, rootFolder: root, otherChannels: others)
            }
        }
    }
    func updateChannel(_ channel: Channel)      { library.updateChannel(channel) }
    func moveChannels(from source: IndexSet, to destination: Int) {
        library.moveChannels(from: source, to: destination)
    }

    func addVideo(_ video: Video)               { library.addVideo(video) }

    /// Removes a video from the library and deletes its file, thumbnail
    /// and any partial download from disk. On a source channel the deletion
    /// is remembered (exclusion) so the next sync does not bring it back (D10).
    func removeVideo(id: UUID) {
        guard let video = videoById(id) else { return }
        downloadService.cancelDownloads(forVideoIds: [id])
        let channel = channelById(video.channelId)
        let root = settings.downloadFolderPath
        let knownRoots = settings.knownLibraryRoots
        if channel?.type == .source {
            library.excludeVideo(video)
        }
        library.removeVideo(id: id)
        Task {
            await LibraryMaintenanceService.deleteFiles(
                for: video, channel: channel, rootFolder: root, knownRoots: knownRoots)
        }
    }
    func updateVideo(_ video: Video)            { library.updateVideo(video) }
    func updateVideoAndPersist(_ video: Video, context: String) {
        library.updateVideoAndPersist(video, context: context)
    }
    func moveVideos(in channelId: UUID, from source: IndexSet, to destination: Int) {
        library.moveVideos(in: channelId, from: source, to: destination)
    }
    func updateResumePosition(videoId: UUID, seconds: Double) {
        library.updateResumePosition(videoId: videoId, seconds: seconds)
    }

    /// Marks a "ready" video whose file has disappeared as queued again and
    /// puts it back in the download queue. Returns the updated video.
    ///
    /// Honours the same holds as every other re-queue path (L12, LC-15): with
    /// the library folder gone, or after `verify()`/a sweep found so many files
    /// missing that a swapped volume is the likelier explanation, nothing
    /// changes state, so a child tapping videos cannot re-download the library
    /// one tap at a time. Returns nil then.
    @discardableResult
    func markVideoMissing(_ video: Video) async -> Video? {
        guard let v = videoById(video.id), let channel = channelById(v.channelId) else { return nil }
        guard libraryIsHealthy, libraryFolderAvailable, !missingRequeueHeld else {
            AppLogger.info("Video file missing but not re-queued (library unavailable or mass-missing hold): \(v.title)")
            return nil
        }
        AppLogger.info("Video file missing, re-queueing: \(v.title)")
        // Column-scoped, ordered write on the CURRENT stored copy.
        guard library.persistDownloadQueued(id: v.id, keepProgress: false),
              let queued = videoById(v.id) else { return nil }
        await downloadService.enqueue(video: queued, channel: channel)
        return videoById(v.id)
    }

    // Used by DownloadService / LocalTubeBridge for fire-and-forget DB writes
    // with consistent logging instead of `try?` swallowing.
    func persist(
        _ context: String,
        _ op: @Sendable @escaping () async throws -> Void
    ) async {
        await library.persist(context, op)
    }

    // MARK: - Admin Mode (formerly "Editor Mode")
    //
    // Internal names (requestEditorMode, enterEditorMode, exitEditorMode,
    // AppMode.editor) are kept to limit churn — they're not user-visible.
    // The user-facing label is "Admin" throughout the UI.
    //
    // The auto-lock timer was removed. Admin mode now stays open until
    // the parent explicitly clicks "Exit Admin". This matches the new
    // editing-model design (EDITING_MODEL.md) where editing is a
    // deliberate context the parent enters and leaves on purpose.

    /// Shows the PIN prompt for the Admin shell. Always resets the pending
    /// intent: a cancelled "Edit" prompt must not turn a later Admin request
    /// into the edit layer (BA-6).
    func requestEditorMode() {
        pendingPinAction = .admin
        showPINEntry = true
    }

    /// The shell's (menu) way into Admin, identical to the bridge's
    /// `requestEditorMode` message: a parent already in the edit layer is
    /// promoted without a second PIN, anyone else gets the prompt.
    func requestAdminFromShell() {
        if isEditing {
            enterEditorMode()
        } else {
            requestEditorMode()
        }
    }

    func enterEditorMode() {
        appMode = .editor
        isEditing = false   // mutual exclusion
        showPINEntry = false
        pendingPinAction = .admin
        AppLogger.info("Admin mode entered")
    }

    func exitEditorMode() {
        appMode = .viewer
        isEditing = false
        showPINEntry = false
        AppLogger.info("Admin mode exited")
    }

    /// Enter the inline edit layer (per-profile, page-contextual). Always
    /// keeps `appMode = .viewer` — edit layer overlays the viewer; it
    /// doesn't replace it with the Admin shell.
    func enterEditMode() {
        appMode = .viewer
        isEditing = true
        showPINEntry = false
        pendingPinAction = .admin
        AppLogger.info("Edit layer entered")
    }

    func endEditMode() {
        isEditing = false
        AppLogger.info("Edit layer exited")
    }

    // MARK: - Channel Sync

    /// Fetches the latest video list for a YouTube source channel and adds any
    /// new videos to the library. Also re-queues videos whose file has gone
    /// missing or whose last download failed (when their retry policy says it
    /// is due), and fetches the channel banner on first sync. Errors are
    /// caught and stored on Channel.lastSyncError so the UI can surface them.
    ///
    /// Class B work: allowed at any hour (this is the manual "check for new
    /// videos"), but the yt-dlp listing runs at background priority and the
    /// banner is skipped while a video is being watched. Automatic syncs go
    /// through `autoSyncSourceChannels`, which does not even start then.
    ///
    /// The whole listing is applied in ONE pass: duplicate ids, invalid ids,
    /// live/upcoming entries and ids the admin deleted (exclusions) are
    /// dropped by `SyncPlanner`, every remaining video is built once, written
    /// to the database in ONE transaction (`library.addVideos`) and handed to
    /// the download service in ONE bulk enqueue (PS-08, L15).
    func syncChannel(_ channel: Channel) async {
        guard let ytId = channel.youtubeChannelId, !ytId.isEmpty else { return }
        // A partial load leaves some channels without their videos: they would
        // look like a first sync and every listed video would be "new" (LC-8).
        guard libraryIsHealthy else {
            AppLogger.info("syncChannel: \(channel.displayName) skipped — the library did not load completely")
            return
        }
        guard !syncingChannelIds.contains(channel.id) else {
            AppLogger.info("syncChannel: \(channel.displayName) already syncing — ignoring")
            return
        }

        syncingChannelIds.insert(channel.id)
        NotificationCenter.default.post(name: .channelSyncStateChanged, object: nil)

        defer {
            syncingChannelIds.remove(channel.id)
            NotificationCenter.default.post(name: .channelSyncStateChanged, object: nil)
            // New videos may have been queued: keep-awake must see them.
            queueMayHaveChanged()
        }

        // A channel with no videos is listed from scratch: allow it far longer.
        // Every later sync lists only the newest uploads (SY-1).
        let isFirstSync = videosForChannel(channel.id).isEmpty
        let lastSynced = channelById(channel.id)?.lastSyncedAt ?? channel.lastSyncedAt
        let limit = AutoCheckPolicy.listingLimit(
            isFirstSync: isFirstSync, lastSyncedAt: lastSynced, now: downloadGate.now)
        let timeout = limit == nil ? ChannelSyncService.firstSyncTimeout : ChannelSyncService.defaultTimeout

        // Fetch video list from YouTube — store the failure reason on the
        // channel so the UI shows a banner instead of silently doing nothing.
        let entries: [ChannelSyncEntry]
        do {
            var listed = try await fetchListing(youtubeChannelId: ytId, limit: limit, timeout: timeout)
            // A capped listing in which nothing is known may have cut off new
            // uploads (a long absence, a bulk upload): list the whole channel.
            if let limit, listed.count >= limit {
                let known = Set(videosForChannel(channel.id).map { $0.youtubeVideoId })
                let channelId = channel.id
                let sawKnown = listed.contains {
                    known.contains($0.videoId) || library.isExcluded(channelId: channelId, youtubeVideoId: $0.videoId)
                }
                if !sawKnown {
                    AppLogger.info("syncChannel: \(channel.displayName) — capped listing has nothing known, listing everything")
                    listed = try await fetchListing(youtubeChannelId: ytId, limit: nil,
                                                    timeout: ChannelSyncService.firstSyncTimeout)
                }
            }
            entries = listed
        } catch ShellError.cancelled {
            // yt-dlp was stopped on purpose (the player opened): not a sync
            // failure. No error on the channel, no toast; the sweep is replayed
            // when watching ends.
            deferAutoSync(reason: "sync of \(channel.displayName) was interrupted", skip: replaySkip(), overwrite: false)
            AppLogger.info("syncChannel: \(channel.displayName) interrupted — will be replayed")
            return
        } catch is CancellationError {
            deferAutoSync(reason: "sync of \(channel.displayName) was interrupted", skip: replaySkip(), overwrite: false)
            AppLogger.info("syncChannel: \(channel.displayName) cancelled — will be replayed")
            return
        } catch {
            let msg = error.localizedDescription
            AppLogger.error("ChannelSyncService: \(msg)")
            if let idx = channels.firstIndex(where: { $0.id == channel.id }) {
                channels[idx].lastSyncError = msg
                let id = channel.id
                let syncedAt = channels[idx].lastSyncedAt
                library.persistOrdered("syncChannel error") { database in
                    try await database.updateChannelSyncState(id: id, lastSyncedAt: syncedAt, lastSyncError: msg)
                }
            }
            return
        }

        // The channel may have been deleted while yt-dlp was running.
        guard let idx = channels.firstIndex(where: { $0.id == channel.id }) else { return }

        // Success — clear any prior error and stamp lastSyncedAt. Direct field
        // write (no undo entry) + ordered column-scoped persist. The gate's
        // clock is the wall clock in the app; tests drive it.
        let now = downloadGate.now
        channels[idx].lastSyncedAt = now
        channels[idx].lastSyncError = nil
        let channelId = channel.id
        library.persistOrdered("syncChannel success") { database in
            try await database.updateChannelSyncState(id: channelId, lastSyncedAt: now, lastSyncError: nil)
        }

        // ── New uploads ─────────────────────────────────────────────────
        let current = videosForChannel(channel.id)
        let plan = SyncPlanner.plan(
            entries: entries,
            channelId: channel.id,
            existingYoutubeIds: Set(current.map { $0.youtubeVideoId }),
            isExcluded: { [library] id in library.isExcluded(channelId: channelId, youtubeVideoId: id) },
            startingSortOrder: (current.map { $0.sortOrder }.max() ?? -1) + 1
        )
        lastSyncPlanSummary = plan.summary
        if !plan.newVideos.isEmpty {
            library.addVideos(plan.newVideos)
            if let fresh = channelById(channel.id) {
                await downloadService.enqueue(videos: plan.newVideos, channel: fresh)
                // A channel's first listing is its whole catalogue and queues
                // behind what is already waiting; later uploads go first (SY-1).
                if !isFirstSync { promoteNewUploads(Set(plan.newVideos.map { $0.id })) }
            }
        }

        // ── Missing files + failed downloads ────────────────────────────
        // (a) A ready video whose file is gone from disk goes back in the
        //     queue (unless the whole library looks missing). (b) A failed
        //     video is retried only when its failure kind, attempt count and
        //     next-attempt time say so — never blindly.
        let requeued = await requeueMissingAndFailed(in: channelById(channel.id) ?? channel)
        AppLogger.info("Sync \(channel.displayName): \(plan.summary), \(requeued) re-queued (missing/failed)")

        // Fetch banner if not already present. Skipped while watching: it is
        // retried by the next sync (the channel still has no banner).
        if let fresh = channelById(channel.id), fresh.bannerPath.isEmpty,
           let rootFolder = settings.downloadFolderPath, !rootFolder.isEmpty {
            if downloadGate.isWatching {
                AppLogger.info("Sync \(channel.displayName): banner skipped while watching")
            } else {
                let bannerPath: String?
                let mayLaunch = launchLatch.mayLaunch
                do {
                    if let fetch = bannerFetcher {
                        bannerPath = await fetch(ytId, fresh.sanitizedFolderName, rootFolder)
                    } else if let fetch = gatedBannerFetcher {
                        bannerPath = try await fetch(ytId, fresh.sanitizedFolderName, rootFolder, mayLaunch)
                    } else {
                        bannerPath = try await ChannelBannerService.fetchBanner(
                            youtubeChannelId: ytId,
                            sanitizedFolderName: fresh.sanitizedFolderName,
                            rootFolder: rootFolder,
                            shouldLaunch: mayLaunch
                        )
                    }
                } catch {
                    // Stopped on purpose (the player opened): nothing is recorded,
                    // the next sync retries (the channel still has no banner).
                    AppLogger.info("Sync \(channel.displayName): banner interrupted while watching")
                    return
                }
                if let bannerPath, let i = channels.firstIndex(where: { $0.id == channel.id }) {
                    channels[i].bannerPath = bannerPath
                    library.persistOrdered("updateChannelBanner") { database in
                        try await database.updateChannelBanner(id: channelId, bannerPath: bannerPath)
                    }
                    NotificationCenter.default.post(name: .channelBannerUpdated, object: nil)
                }
            }
        }
    }

    /// Moves the waiting queue items of `videoIds` ahead of the older waiting
    /// backlog (see `AutoCheckPolicy.promotingNewUploads`). Items that already
    /// run are not touched; nothing is assigned when the order does not change.
    func promoteNewUploads(_ videoIds: Set<UUID>) {
        let reordered = AutoCheckPolicy.promotingNewUploads(
            downloadQueue, isWaiting: { $0.state == .waiting }, isNew: { videoIds.contains($0.videoId) })
        guard zip(reordered, downloadQueue).contains(where: { $0 !== $1 }) else { return }
        downloadQueue = reordered
    }

    /// One yt-dlp listing (or the test seam's answer).
    /// The helper is handed the launch latch (`shouldLaunch`): it is refused at
    /// the last moment when the player has appeared since the caller looked (PS-1).
    private func fetchListing(youtubeChannelId: String, limit: Int?, timeout: TimeInterval) async throws -> [ChannelSyncEntry] {
        if let fetch = channelListFetcher {
            return try await fetch(youtubeChannelId, limit, timeout)
        }
        let mayLaunch = launchLatch.mayLaunch
        if let fetch = gatedChannelListFetcher {
            return try await fetch(youtubeChannelId, limit, timeout, mayLaunch)
        }
        return try await ChannelSyncService.fetchVideoList(
            youtubeChannelId: youtubeChannelId, limit: limit, timeout: timeout, shouldLaunch: mayLaunch)
    }

    /// Re-queues a channel's videos whose file is missing on disk and, via the
    /// download service's retry policy, failed videos that are due. Returns
    /// how many were re-queued.
    ///
    ///  * Missing READY files: re-queued with the mass-missing guard — if more
    ///    than max(5, 25 %) of the channel's ready videos are missing, or the
    ///    last `verify()` held back (`missingRequeueHeld`), nothing is touched
    ///    (a swapped volume must not trigger a library-sized re-download).
    ///  * Failed videos: `downloadService.requeueEligible()`. Parked,
    ///    permanent-not-yet-due, cancelled and circuit-breaker-held videos are
    ///    left alone. That call covers the whole library, so the returned
    ///    count can include videos of other channels that were due.
    @discardableResult
    func requeueMissingAndFailed(in channel: Channel) async -> Int {
        guard libraryIsHealthy, libraryFolderAvailable,
              let root = settings.downloadFolderPath,
              SettingsService.isDirectory(atPath: root) else { return 0 }
        var count = 0

        if !missingRequeueHeld {
            let knownRoots = settings.knownLibraryRoots
            let readyPaths = videosForChannel(channel.id)
                .filter { $0.downloadState == .ready }
                .map { ($0.id, $0.localFilePath) }

            let missingIds: [UUID] = await Task.detached(priority: .utility) {
                readyPaths
                    .filter { !LibraryMaintenanceService.fileExists(forStored: $0.1, currentRoot: root, knownRoots: knownRoots) }
                    .map { $0.0 }
            }.value

            if !missingIds.isEmpty {
                if LibraryMaintenanceService.shouldHoldRequeue(missing: missingIds.count, ready: readyPaths.count) {
                    AppLogger.error("\(channel.displayName): \(missingIds.count) of \(readyPaths.count) ready files missing — not re-queueing (library volume changed?)")
                } else if await libraryLooksSwapped(root: root, knownRoots: knownRoots) {
                    // Each small channel looked fine on its own, but the library
                    // as a whole is mostly gone: a swapped / emptied volume.
                    // Hold exactly like verify() does, for every path (MM-1).
                    missingRequeueHeld = true
                    AppLogger.error("\(channel.displayName): the library as a whole is missing too many files — not re-queueing (library volume changed?)")
                } else {
                    var requeue: [Video] = []
                    for id in missingIds {
                        guard videoById(id) != nil,
                              library.persistDownloadQueued(id: id, keepProgress: false),
                              let v = videoById(id) else { continue }
                        requeue.append(v)
                    }
                    if !requeue.isEmpty, let fresh = channelById(channel.id) {
                        await downloadService.enqueue(videos: requeue, channel: fresh)
                        count += requeue.count
                    }
                }
            }
        }

        count += await downloadService.requeueEligible()
        return count
    }

    /// Library-wide version of the mass-missing test: stats every ready video
    /// (off the main actor) and applies the same limit as `verify()`. Only
    /// asked when a channel already has a missing file, so a healthy library
    /// never pays for it.
    private func libraryLooksSwapped(root: String, knownRoots: [String]) async -> Bool {
        let stored = library.allVideos.filter { $0.downloadState == .ready }.map { $0.localFilePath }
        guard !stored.isEmpty else { return false }
        let missing: Int = await Task.detached(priority: .utility) {
            stored.filter { !LibraryMaintenanceService.fileExists(forStored: $0, currentRoot: root, knownRoots: knownRoots) }.count
        }.value
        return LibraryMaintenanceService.shouldHoldRequeue(missing: missing, ready: stored.count)
    }

    /// Checks the source channels for newly uploaded videos, one at a time so we
    /// never spawn a burst of yt-dlp processes. Each `syncChannel` adds just the
    /// new videos, enqueues their downloads, and posts `.channelSyncStateChanged`
    /// so the UI keeps up. Driven at launch, when the download window opens, by
    /// the staleness catch-up and by the parent's "check now"; `reason` labels
    /// the log.
    ///
    /// Which channels are listed (GL-1): the window edge and the manual check
    /// list every channel (`skipSyncedWithin` 0); every other sweep (launch,
    /// reconnect, replay, catch-up) skips channels synced less than
    /// `AutoCheckPolicy.recentlySyncedSkip` ago, so one dead channel that keeps
    /// being retried does not re-list the healthy ones.
    ///
    /// NEVER runs while a video is being watched (AC-1): it records why it was
    /// postponed and `resumeDeferredWork()` replays it when watching ends. The
    /// check is repeated between channels, so a video started mid-sweep stops
    /// the sweep after the channel in flight.
    func autoSyncSourceChannels(reason: String, skipSyncedWithin: TimeInterval? = nil) async {
        var request: (reason: String, skip: TimeInterval)? =
            (reason, skipSyncedWithin ?? AutoCheckPolicy.defaultSkip(forReason: reason))
        while let current = request {
            request = nil
            // Only the call that ran the sweep owns what arrived meanwhile.
            guard await runAutoSyncSweep(reason: current.reason, skip: current.skip) else { return }
            // A broader request that arrived while the sweep ran (the window
            // edge during a launch sweep) is not dropped.
            request = broaderSweepRequest
            broaderSweepRequest = nil
        }
    }

    /// Returns true when this call ran the sweep (it may have been interrupted).
    private func runAutoSyncSweep(reason: String, skip: TimeInterval) async -> Bool {
        guard libraryIsHealthy else {
            AppLogger.info("Auto-sync (\(reason)) skipped: the library did not load completely")
            return false
        }
        guard libraryFolderAvailable else {
            AppLogger.info("Auto-sync (\(reason)) skipped: library folder unavailable")
            return false
        }
        if downloadGate.isWatching {
            deferAutoSync(reason: reason, skip: skip, overwrite: false)
            AppLogger.info("Auto-sync (\(reason)) deferred: a video is being watched")
            return false
        }
        guard !autoSyncRunning else {
            if let running = currentSweepSkip, skip < running {
                let broader = min(skip, broaderSweepRequest?.skip ?? skip)
                broaderSweepRequest = (reason, broader)
                AppLogger.info("Auto-sync (\(reason)) will run after the sweep in progress")
            } else {
                AppLogger.info("Auto-sync (\(reason)) skipped: a sweep is already running")
            }
            return false
        }
        // Without yt-dlp every listing fails and stamps an error on every
        // channel; the dependency re-check restarts the check once it is back.
        if case .missing(let tools) = downloadGate.inputs.dependencies, tools.contains("yt-dlp") {
            AppLogger.info("Auto-sync (\(reason)) skipped: yt-dlp is missing")
            return false
        }
        let sources = autoSyncSources
        guard !sources.isEmpty else {
            AppLogger.info("Auto-sync (\(reason)): no source channels")
            return false
        }
        autoSyncRunning = true
        lastAutoSweepAt = downloadGate.now
        currentSweepSkip = skip
        defer {
            autoSyncRunning = false
            currentSweepSkip = nil
            queueMayHaveChanged()
        }
        deferredAutoSyncReason = nil
        deferredAutoSyncSkip = nil
        AppLogger.info("Auto-sync (\(reason)): checking \(sources.count) source channel(s) for new uploads\(skip > 0 ? " (skipping those synced in the last \(Int(skip / 3600)) h)" : "")")
        for channel in sources {
            if downloadGate.isWatching {
                deferAutoSync(reason: reason, skip: replaySkip(), overwrite: true)
                AppLogger.info("Auto-sync (\(reason)) interrupted: a video is being watched")
                return true
            }
            // The channel may have been removed or changed since the snapshot;
            // one synced recently enough is left alone (GL-1).
            guard let latest = channelById(channel.id),
                  AutoCheckPolicy.shouldList(lastSyncedAt: latest.lastSyncedAt, now: downloadGate.now,
                                             skipSyncedWithin: skip) else { continue }
            await syncChannel(latest)
        }
        return true
    }

    /// Postpones a sweep until watching ends. The broadest request wins (the
    /// smallest skip); `overwrite` replaces the label (an interrupted sweep
    /// names itself), otherwise the first label is kept.
    private func deferAutoSync(reason: String, skip: TimeInterval, overwrite: Bool) {
        deferredAutoSyncReason = overwrite ? reason : (deferredAutoSyncReason ?? reason)
        deferredAutoSyncSkip = min(deferredAutoSyncSkip ?? skip, skip)
    }

    /// The freshness rule a replay of the running sweep keeps: the sweep's own.
    /// Outside a sweep (a single channel's manual sync) everything is due.
    private func replaySkip() -> TimeInterval { currentSweepSkip ?? 0 }

    /// Replays work that was postponed while a video was being watched: the
    /// auto-sync sweep, a library verify and thumbnail regeneration. Call it
    /// when the player closes / the watching grace ends. `setup()` already
    /// calls it when the gate leaves "watching"; calling it again, or while
    /// still watching, is harmless (it does nothing).
    func resumeDeferredWork() {
        guard !downloadGate.isWatching else { return }
        refreshLaunchLatch()
        maintenance.resumeDeferredWork()
        if verifyDeferred {
            verifyDeferred = false
            onDeferredVerifyReady?()
        }
        if let reason = deferredAutoSyncReason {
            let skip = deferredAutoSyncSkip ?? AutoCheckPolicy.recentlySyncedSkip
            deferredAutoSyncReason = nil
            deferredAutoSyncSkip = nil
            Task { [weak self] in
                await self?.autoSyncSourceChannels(reason: "after playback — \(reason)", skipSyncedWithin: skip)
            }
        }
    }

    /// The shell wanted to verify the library while a video was being watched:
    /// remember it and run it when watching ends (RA-5).
    func deferVerifyUntilIdle() {
        verifyDeferred = true
        AppLogger.info("Library verify deferred: a video is being watched")
    }

    // MARK: - Automatic check scheduling (AC-3)
    //
    // The nightly check is triggered by the window's opening edge, but a Mac
    // that sleeps through the window, a disabled schedule or an unreachable
    // library would lose it. The staleness catch-up below runs from wake, the
    // day rolling over and the gate heartbeat, so a source channel is never
    // left unchecked for much more than a day. Class B work: allowed at any
    // hour, never while a video is being watched.

    /// Source channels the automatic check covers.
    private var autoSyncSources: [Channel] {
        channels.filter { $0.type == .source && $0.youtubeChannelId?.isEmpty == false }
    }

    /// The download window opened (the gate's schedule edge, whatever else
    /// holds the gate): retry due failures across ALL channels (a library with
    /// only custom channels has no sync to piggy-back on, LC-3) and run the
    /// check for new videos. The sweep defers itself while a video plays.
    func windowDidOpen() async {
        guard libraryIsHealthy else {
            AppLogger.info("Download window opened: the library did not load completely — nothing to do")
            return
        }
        await requeueDueFailures()
        // A wake at 23:30 opens the window with the network not back yet: wait
        // out the rest of the settle, or the night's check fails on every
        // channel and the retry comes 30 minutes later (GL-2).
        guard await waitForWakeSettle() else { return }
        // The window edge lists every channel (the catch-up and the launch
        // sweep may skip the recently synced ones).
        await autoSyncSourceChannels(reason: "download window opened", skipSyncedWithin: 0)
        queueMayHaveChanged()
    }

    /// Sleeps what is left of `wakeSettleSeconds` after the last wake. False
    /// when the sleeping task was cancelled. A clock set back counts as settled.
    private func waitForWakeSettle() async -> Bool {
        guard let wake = lastWakeAt, wakeSettleSeconds > 0 else { return true }
        let remaining = wakeSettleSeconds - downloadGate.now.timeIntervalSince(wake)
        guard remaining > 0, remaining <= wakeSettleSeconds else { return true }
        return await settleSleep(remaining)
    }

    /// The network settle sleep (cancellable). False when cancelled.
    private func settleSleep(_ seconds: TimeInterval) async -> Bool {
        if let sleeper = settleSleeper {
            await sleeper(seconds)
        } else {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        return !Task.isCancelled
    }

    /// Re-queues every failed video whose retry is due (any channel kind). The
    /// gate decides whether it actually starts. Returns how many were queued.
    @discardableResult
    func requeueDueFailures() async -> Int {
        guard libraryIsHealthy, libraryFolderAvailable else { return 0 }
        let count = await downloadService.requeueEligible(now: downloadGate.now)
        if count > 0 { queueMayHaveChanged() }
        return count
    }

    /// True when the catch-up may start a sweep now: library ready, nobody
    /// watching, some source channel older than `AutoCheckPolicy.staleAfter`
    /// (or never synced) and the throttle open. Clears the failure streak when
    /// nothing is stale.
    func staleCheckDue(now: Date, after: TimeInterval = AutoCheckPolicy.staleAfter) -> Bool {
        guard libraryIsHealthy, libraryFolderAvailable, !autoSyncRunning, !downloadGate.isWatching else { return false }
        if case .missing(let tools) = downloadGate.inputs.dependencies, tools.contains("yt-dlp") { return false }
        let sources = autoSyncSources
        guard !sources.isEmpty else { return false }
        guard AutoCheckPolicy.isStale(lastSyncedAt: sources.map { $0.lastSyncedAt }, now: now, after: after) else {
            staleAttemptStreak = 0
            return false
        }
        return AutoCheckPolicy.mayAttempt(lastSweepAt: lastAutoSweepAt, consecutiveStaleAttempts: staleAttemptStreak, now: now)
    }

    /// Runs the automatic check if it is overdue (see `staleCheckDue`). Safe to
    /// call from anywhere, any time; most calls return immediately. Returns
    /// whether a sweep was started.
    @discardableResult
    func autoCheckIfStale(reason: String, after: TimeInterval = AutoCheckPolicy.staleAfter) async -> Bool {
        let now = downloadGate.now
        guard staleCheckDue(now: now, after: after) else { return false }
        staleAttemptStreak += 1
        lastAutoSweepAt = now
        AppLogger.info("Auto-check is overdue (\(reason)) — running the catch-up sweep")
        // Only the channels that are themselves overdue: the healthy ones were
        // checked at the window edge and one dead channel must not re-list them.
        await autoSyncSourceChannels(reason: "catch-up (\(reason))", skipSyncedWithin: after)
        return true
    }

    /// The Mac woke from sleep: due retries, tools that may have come back, and
    /// — once the network has had a moment — the overdue check.
    func systemDidWake() {
        lastWakeAt = downloadGate.now
        lastDependencyRecheckAt = nil
        Task { [weak self] in
            guard let self else { return }
            await self.requeueDueFailures()
            await self.recheckDependenciesIfMissing()
            if self.wakeSettleSeconds > 0 { _ = await self.settleSleep(self.wakeSettleSeconds) }
            await self.autoCheckIfStale(reason: "wake", after: AutoCheckPolicy.eventStaleAfter)
        }
    }

    /// The calendar day rolled over (also delivered on wake after a midnight
    /// sleep): the overdue check, after the same network settle as a wake.
    func calendarDayDidChange() {
        Task { [weak self] in
            guard let self else { return }
            if self.wakeSettleSeconds > 0 { _ = await self.settleSleep(self.wakeSettleSeconds) }
            await self.autoCheckIfStale(reason: "calendar day change", after: AutoCheckPolicy.eventStaleAfter)
        }
    }

    /// Called by the gate about every 60 s. Everything here decides cheaply
    /// and is rate-limited: the staleness catch-up (at most one sweep per 30
    /// minutes, backing off), the in-window retry of failed downloads (every 5
    /// minutes while the gate is open and something failed) and the re-check of
    /// missing tools (every 10 minutes while the gate says "dependencies").
    func gateHeartbeat() {
        // The launch latch follows the clock too: a grace that just ended opens it.
        refreshLaunchLatch()
        guard libraryIsHealthy else { return }
        let now = downloadGate.now

        // Work postponed while watching that no gate change replayed (a helper
        // refused by the latch a moment before the grace ended): do it now.
        if !downloadGate.isWatching, !autoSyncRunning,
           deferredAutoSyncReason != nil || maintenance.hasDeferredWork {
            resumeDeferredWork()
        }

        // Not right after a wake: the network is not back yet (the wake path
        // schedules its own check).
        let settled = lastWakeAt.map { now.timeIntervalSince($0) >= wakeSettleSeconds || now < $0 } ?? true
        if settled, staleCheckDue(now: now) {
            Task { [weak self] in await self?.autoCheckIfStale(reason: "heartbeat") }
        }

        let sinceRetry = lastRetryTickAt.map { now.timeIntervalSince($0) } ?? .infinity
        if sinceRetry >= AutoCheckPolicy.retryTickInterval || sinceRetry < 0 {
            lastRetryTickAt = now
            if downloadGate.evaluateNow().allowsDownloads, downloadService.failedCount > 0 {
                Task { [weak self] in await self?.requeueDueFailures() }
            }
        }

        if case .missing = downloadGate.inputs.dependencies {
            let sinceCheck = lastDependencyRecheckAt.map { now.timeIntervalSince($0) } ?? .infinity
            if sinceCheck >= AutoCheckPolicy.dependencyRecheckInterval || sinceCheck < 0 {
                Task { [weak self] in await self?.recheckDependenciesIfMissing() }
            }
        }
    }

    /// While yt-dlp / ffmpeg are reported missing, look again: a tool installed
    /// from Terminal (or relinked by an upgrade) must not cost the whole night
    /// (LC-14). Skipped while a video is being watched. When the tools are back
    /// the gate reopens by itself and the overdue check runs.
    func recheckDependenciesIfMissing() async {
        guard case .missing = downloadGate.inputs.dependencies,
              !dependencyRecheckRunning, !downloadGate.isWatching else { return }
        dependencyRecheckRunning = true
        lastDependencyRecheckAt = downloadGate.now
        defer { dependencyRecheckRunning = false }

        let status: DependencyStatus
        if let rechecker = dependencyRechecker {
            status = await rechecker()
        } else {
            await dependencyService.checkAll()
            status = dependencyService.status
        }
        applyDependencyStatus(status, checked: true)
        if case .missing = downloadGate.inputs.dependencies { return }
        AppLogger.info("Dependencies are back — downloads may resume")
        if dependencyRechecker == nil { await downloadService.resolveToolPaths() }
        await autoCheckIfStale(reason: "tools found", after: AutoCheckPolicy.eventStaleAfter)
    }

    // MARK: - Dependencies → gate

    /// Stores the dependency status and tells the gate. `checked == false`
    /// (no check ran, e.g. `checkDepsOnLaunch` off) is "unknown" to the gate
    /// and never blocks. Only yt-dlp and ffmpeg can block (see
    /// `DependencyStatus.gateHealth`).
    func applyDependencyStatus(_ status: DependencyStatus, checked: Bool) {
        applyingDependencyStatus = true
        dependencyStatus = status
        applyingDependencyStatus = false
        dependenciesChecked = checked
        downloadGate.setDependencies(status.gateHealth(checked: checked))
    }

    // MARK: - Download gate payload

    /// The `downloadGate` object of the wire contract (PLAN §3.4): the gate's
    /// verdict + schedule plus queue counters, the last finish time and the
    /// library volume's name. Cheap enough to call on every state update.
    func downloadGatePayload() -> [String: Any] {
        downloadGate.bridgePayload(
            pending: downloadService.pendingCount,
            active: downloadService.activeCount,
            failed: downloadService.failedCount,
            lastFinishedAt: downloadService.lastFinishedAt,
            volumeName: libraryVolumeName
        )
    }

    /// Display name of the volume the library lives on ("Backup Drive"), for
    /// "Library folder not found — connect <name>". While the volume is gone
    /// the last known name is kept.
    var libraryVolumeName: String? {
        guard let root = settings.downloadFolderPath, !root.isEmpty else { return nil }
        if let cached = cachedVolumeName, cached.root == root, !libraryFolderAvailable { return cached.name }
        let name = Self.volumeName(forLibraryRoot: root, available: libraryFolderAvailable)
        if libraryFolderAvailable { cachedVolumeName = (root, name) }
        return name
    }

    /// `/Volumes/<name>/...` → `<name>`; otherwise the volume's display name
    /// (`.volumeNameKey`) while the folder is reachable; otherwise the last
    /// path component of the library folder.
    static func volumeName(forLibraryRoot root: String, available: Bool) -> String {
        let parts = root.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count >= 2, parts[0] == "Volumes" { return String(parts[1]) }
        if available,
           let name = try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeNameKey]).volumeName,
           !name.isEmpty {
            return name
        }
        return (root as NSString).lastPathComponent
    }

    // MARK: - Download

    var activeDownload: DownloadQueueItem? {
        downloadQueue.first { $0.state == .active }
    }

    var pendingDownloadCount: Int {
        downloadQueue.filter { $0.state == .waiting || $0.state == .active }.count
    }
}

// MARK: - Notification Names

extension Notification.Name {
    static let channelBannerUpdated    = Notification.Name("LocalTube.channelBannerUpdated")
    static let channelSyncStateChanged = Notification.Name("LocalTube.channelSyncStateChanged")
    /// Posted when `libraryFolderAvailable` or the library load error changes.
    static let libraryStatusChanged    = Notification.Name("LocalTube.libraryStatusChanged")
}
