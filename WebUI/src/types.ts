// ─── Download State ────────────────────────────────────────────────────────
export type DownloadState = 'queued' | 'downloading' | 'ready' | 'error'

// ─── Channel Type ──────────────────────────────────────────────────────────
export type ChannelType = 'source' | 'custom'

// ─── Core Models ───────────────────────────────────────────────────────────
export interface Video {
  id: string
  channelId: string
  youtubeVideoId: string
  title: string
  localFilePath: string
  thumbnailPath: string
  thumbnailVersion: number
  downloadedAt: string
  durationSeconds: number
  resumePositionSeconds: number
  downloadState: DownloadState
  downloadProgress: number
  downloadError?: string
  /** Swift `DownloadFailureKind` raw value (permanent, scheduled, transient,
      rateLimited, environment, toolOutdated, corrupt, cancelled). Open string
      so a newer Swift build never breaks an older bundle. */
  downloadErrorKind?: string
  /** ISO time of the next automatic retry. Absent on a failed video = parked
      (only the admin's "Try again" re-queues it). */
  nextAttemptAt?: string
  attemptCount?: number
  sortOrder: number
}

export interface Channel {
  id: string
  displayName: string
  emoji?: string
  type: ChannelType
  youtubeChannelId?: string
  folderName: string
  sortOrder: number
  createdAt: string
  bannerPath?: string
  /** ISO timestamp of last successful sync. Undefined = never synced. */
  lastSyncedAt?: string
  /** Last sync's error message, if it failed. Cleared on next success. */
  lastSyncError?: string
}

/** Mirrors Swift `DownloadQuality.rawValue`. */
export type DownloadQuality = 'best' | '1080p' | '720p' | '480p' | '360p' | 'audio'

export interface AppSettings {
  /** Read-only from the UI's point of view — changed via the relocation flow. */
  downloadFolderPath?: string
  editorAutoLockMinutes: number
  downloadQuality: DownloadQuality | string
  checkDepsOnLaunch?: boolean
  // Download schedule (PLAN §3.4). All optional so a settings payload from an
  // older Swift build still type-checks; Swift supplies the defaults.
  /** Only download inside the window below (default true). */
  downloadScheduleEnabled?: boolean
  /** Minutes after local midnight, 0..<1440 (default 1380 = 11:00 PM). */
  downloadWindowStartMinute?: number
  /** Minutes after local midnight, 0..<1440 (default 240 = 4:00 AM). */
  downloadWindowEndMinute?: number
  /** Hold a power assertion while videos are waiting (default true). */
  keepAwakeWhileQueued?: boolean
  /** Stop downloading when free space drops below this (default 5, 1...500). */
  minFreeDiskGB?: number
}

// ─── Download gate (PLAN §3.4 — Swift-defined wire contract) ───────────────
export type DownloadGateKind =
  | 'open'
  | 'outsideWindow'
  | 'watching'
  | 'libraryUnavailable'
  | 'dependencies'
  | 'lowDisk'

export interface DownloadGateInfo {
  kind: DownloadGateKind
  /** English fallback sentence from Swift. */
  reason: string
  /** ISO 8601 timestamps. */
  closesAt?: string
  opensAt?: string
  nextOpensAt?: string
  graceEndsAt?: string
  lastFinishedAt?: string
  scheduleEnabled: boolean
  windowStartMinute: number
  windowEndMinute: number
  pending: number
  active: number
  failed: number
  /** kind === 'dependencies': e.g. ["yt-dlp", "ffmpeg"]. */
  missing?: string[]
  freeBytes?: number
  neededBytes?: number
  volumeName?: string
}

export interface Profile {
  id: string
  name: string
  emoji?: string
  /** Phosphor icon name (e.g. "Heart") — see lib/profileIcons.ts */
  icon?: string
  /** Color key from lib/profileColors.ts (e.g. "coral") */
  color?: string
  sortOrder: number
  createdAt: string
  /** The playlist the tray shows / plays through. */
  activePlaylistId?: string
  /** Channel-playback end behaviour (Phase 4): repeat/sequential/random/exit */
  autoPlaybackMode?: string
}

export interface Playlist {
  id: string
  profileId: string
  name: string
  sortOrder: number
  isSystem: boolean
  createdAt: string
}

// ─── Library maintenance ───────────────────────────────────────────────────
/** Result of a "Verify Library" rescan (Swift `LibraryScanResult`). */
export interface LibraryScanResult {
  scannedAt: string
  folderAvailable: boolean
  totalVideos: number
  readyVideos: number
  healedPaths: number
  missingFiles: number
  requeued: number
  thumbnailsQueuedForRegeneration: number
  orphanFiles: number
  orphanBytes: number
  partialFiles: number
  bannersHealed: number
  errors: string[]
}

/** What Swift learned about a folder the user picked (Swift `LibraryFolderAnalysis`). */
export interface LibraryFolderAnalysis {
  path: string
  exists: boolean
  writable: boolean
  isCurrentRoot: boolean
  isInsideCurrentRoot: boolean
  containsCurrentRoot: boolean
  matchingChannelFolders: number
  totalChannels: number
  libraryVideoCount: number
  libraryReadyCount: number
  freeBytes: number
  libraryBytes: number
  canMove: boolean
  canAdopt: boolean
  /** False when the CURRENT library folder cannot be reached (unplugged
      drive), so nothing can be moved out of it. Absent on an older Swift
      build: treated as reachable. */
  currentRootReachable?: boolean
}

export type LibraryRelocationMode = 'move' | 'adopt' | 'switch'

export interface LibraryRelocationResult {
  ok: boolean
  mode: LibraryRelocationMode
  newRoot: string
  movedChannels: number
  rewrittenPaths: number
  failedChannels: string[]
  message: string
}

export type ToastKind = 'info' | 'success' | 'warning' | 'error'

// ─── App Mode ──────────────────────────────────────────────────────────────
export type AppMode = 'viewer' | 'editor'

// ─── App State ─────────────────────────────────────────────────────────────
export interface AppState {
  channels: Channel[]
  videos: Record<string, Video[]>
  appMode: AppMode
  isOnboarding: boolean
  needsPINSetup: boolean
  showPINEntry: boolean
  settings: AppSettings
  dependencyStatus: {
    ytDlp: boolean
    ffmpeg: boolean
    /** `yt-dlp --version` ("2026.11.30"); null/absent when unknown or not
        installed. Older Swift builds do not send it. */
    ytDlpVersion?: string | null
  }
  activeDownload?: {
    videoId: string
    progress: number
    title: string
  }
  /** Queue entries still waiting for / holding a download slot. */
  pendingDownloadCount?: number
  /** Whether downloads may run right now, and why not. Absent until the
      first payload from a Swift build that has the download gate. */
  downloadGate?: DownloadGateInfo
  // editorRemainingSeconds removed with the auto-lock timer in the
  // editing-model redesign. Kept on the wire payload as a constant 0
  // for transitional safety; not exposed in the React state shape.
  syncingChannelIds: string[]
  /** Inline edit layer flag (separate from Admin mode). When true,
      the active profile's pages show edit affordances and block
      navigation into deeper layers. */
  isEditing: boolean
  profiles: Profile[]
  /** profileId → list of channel ids assigned to that profile */
  profileChannels: Record<string, string[]>
  /** profileId → list of favorited video ids. Per-profile per-video. */
  profileFavorites: Record<string, string[]>
  /** profileId → list of channel ids hidden from this profile (assignment
      stays in profileChannels; just filtered out of the viewer-mode UI). */
  profileHiddenChannels: Record<string, string[]>
  /** All playlists across all profiles. */
  playlists: Playlist[]
  /** playlistId → ordered video ids. */
  playlistVideos: Record<string, string[]>
  activeProfileId?: string
  /** The video currently playing in the floating player (Phase 4). Drives
      the now-playing highlight in the queue tray. Undefined when the
      player is closed. */
  nowPlayingVideoId?: string
  /** False when a download folder is configured but currently unreachable
      (external drive unplugged). The app shows LibraryUnavailable. */
  libraryFolderAvailable: boolean
  /** Set when the SQLite database could not be opened at launch. */
  libraryLoadError?: string
  /** "1.0.34 (35)" from the bundle. */
  appVersion?: string
  isScanning?: boolean
  isRelocating?: boolean
  lastScan?: LibraryScanResult
}

// ─── Bridge Events (Swift → JS) ────────────────────────────────────────────
export type BridgeEvent =
  | { type: 'stateUpdate';       payload: Partial<AppState> }
  | { type: 'downloadProgress';  payload: { videoId: string; progress: number } }
  | { type: 'downloadProgressBatch'; payload: Record<string, number> }
  | { type: 'downloadCompleted'; payload: { videoId: string } }
  | { type: 'downloadError';     payload: { videoId: string; error: string } }
  | { type: 'folderSelected';    payload: { path: string } }
  | { type: 'pinValidated';      payload: { valid: boolean; lockoutSeconds?: number } }
  | { type: 'toast';             payload: { message: string; kind?: ToastKind } }
  // editorTimerTick removed with the auto-lock timer.
  | { type: 'navigateTo';        payload: NavState }
  // Library management
  | { type: 'libraryFolderPicked';       payload: { cancelled: boolean; analysis?: LibraryFolderAnalysis } }
  | { type: 'libraryRelocationProgress'; payload: { done: number; total: number; channel: string } }
  | { type: 'libraryRelocated';          payload: LibraryRelocationResult }
  | { type: 'libraryScanStarted';        payload: Record<string, never> }
  | { type: 'libraryScanCompleted';      payload: LibraryScanResult }
  // Targeted diff events — emitted instead of full stateUpdate when only
  // a single slice changed. The React reducer applies them as O(1) patches.
  | { type: 'channelUpserted';   payload: { channel: Channel } }
  | { type: 'channelRemoved';    payload: { channelId: string } }
  | { type: 'videosUpserted';    payload: { channelId: string; videos: Video[] } }
  | { type: 'videoRemoved';      payload: { videoId: string } }
  | { type: 'settingsUpdated';   payload: { settings: AppSettings } }
  | { type: 'downloadGateChanged'; payload: DownloadGateInfo }
  | { type: 'appModeChanged';    payload: { appMode: AppMode } }
  // Profile diff events
  | { type: 'profileUpserted';   payload: { profile: Profile } }
  | { type: 'profileRemoved';    payload: { profileId: string } }
  | { type: 'profileChannelsUpdated'; payload: { profileId: string; channelIds: string[] } }
  | { type: 'activeProfileChanged';   payload: { activeProfileId: string | null } }
  | { type: 'favoriteChanged';        payload: { profileId: string; videoId: string; isFavorite: boolean } }
  | { type: 'isEditingChanged';       payload: { isEditing: boolean } }
  | { type: 'channelHiddenChanged';   payload: { profileId: string; channelId: string; hidden: boolean } }
  | { type: 'playlistUpserted';       payload: { playlist: Playlist } }
  | { type: 'playlistRemoved';        payload: { playlistId: string } }
  | { type: 'playlistVideosUpdated';  payload: { playlistId: string; videoIds: string[] } }
  | { type: 'activePlaylistChanged';  payload: { profileId: string; activePlaylistId: string | null } }
  | { type: 'nowPlayingChanged';      payload: { videoId: string | null } }
  | { type: 'autoPlaybackModeChanged'; payload: { profileId: string; mode: string } }

// ─── Bridge Messages (JS → Swift) ─────────────────────────────────────────
export type BridgeMessage =
  | { type: 'getState' }
  | { type: 'playVideo';        payload: { videoId: string; source?: 'channel' | 'queue'; contextId?: string } }
  | { type: 'stopPlayer' }
  | { type: 'openFolderPicker' }
  | { type: 'validatePIN';      payload: { pin: string } }
  | { type: 'setPIN';           payload: { pin: string } }
  | { type: 'requestEditorMode' }
  | { type: 'exitEditorMode' }
  | { type: 'addChannel';       payload: { displayName: string; emoji?: string; type: ChannelType; youtubeChannelId?: string } }
  | { type: 'deleteChannel';    payload: { channelId: string } }
  | { type: 'updateChannel';    payload: Channel }
  | { type: 'addVideoURLs';     payload: { channelId: string; urls: string[] } }
  | { type: 'deleteVideo';      payload: { videoId: string } }
  | { type: 'retryDownload';    payload: { videoId: string } }
  | { type: 'saveSettings';     payload: AppSettings }
  | { type: 'checkDependencies' }
  | { type: 'syncChannel';         payload: { channelId: string } }
  /** Admin only. One sequential check of every source channel (Swift runs
      them one at a time); never loop `syncChannel` from JS. */
  | { type: 'syncAllChannels' }
  | { type: 'uploadChannelBanner'; payload: { channelId: string } }
  | { type: 'setActiveProfile';    payload: { profileId: string | null } }
  | { type: 'addProfile';          payload: { name: string; emoji?: string; icon?: string; color?: string; channelIds?: string[] } }
  | { type: 'updateProfile';       payload: { id: string; name?: string; emoji?: string; icon?: string; color?: string } }
  | { type: 'deleteProfile';       payload: { profileId: string } }
  | { type: 'setProfileChannels';  payload: { profileId: string; channelIds: string[] } }
  | { type: 'dismissPINEntry' }
  | { type: 'toggleFavorite';      payload: { profileId: string; videoId: string; isFavorite: boolean } }
  | { type: 'requestEditMode' }
  | { type: 'endEditMode' }
  | { type: 'toggleChannelHidden'; payload: { profileId: string; channelId: string; hidden: boolean } }
  | { type: 'createPlaylist';      payload: { profileId: string; name: string } }
  | { type: 'renamePlaylist';      payload: { playlistId: string; name: string } }
  | { type: 'deletePlaylist';      payload: { playlistId: string } }
  | { type: 'setActivePlaylist';   payload: { profileId: string; playlistId: string | null } }
  | { type: 'addToPlaylist';       payload: { playlistId: string; videoId: string } }
  | { type: 'removeFromPlaylist';  payload: { playlistId: string; videoId: string } }
  | { type: 'reorderPlaylist';     payload: { playlistId: string; videoIds: string[] } }
  | { type: 'clearPlaylist';       payload: { playlistId: string } }
  | { type: 'setAutoPlaybackMode'; payload: { profileId: string; mode: string } }
  // Library management
  | { type: 'chooseLibraryFolder' }
  | { type: 'relocateLibrary';     payload: { path: string; mode: LibraryRelocationMode } }
  | { type: 'verifyLibrary' }
  | { type: 'revealLibraryFolder' }
  | { type: 'recheckLibraryFolder' }
  | { type: 'retryFailedDownloads'; payload: { channelId?: string } }
  | { type: 'checkForUpdates' }

// ─── Navigation ────────────────────────────────────────────────────────────
export type NavScreen = 'library' | 'channel' | 'settings' | 'editor' | 'profiles'

export interface NavState {
  screen: NavScreen
  channelId?: string
}
