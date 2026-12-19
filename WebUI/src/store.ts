import React, {
  createContext,
  useContext,
  useEffect,
  useReducer,
  useCallback,
  useRef,
} from 'react'
import type {
  AppState, BridgeEvent, BridgeMessage, NavState, Video,
  LibraryFolderAnalysis, LibraryRelocationResult, ToastKind,
} from './types'
import { sendBridge, initBridge } from './bridge'

// ─── Default State ─────────────────────────────────────────────────────────
const defaultState: AppState = {
  channels: [],
  videos: {},
  appMode: 'viewer',
  isOnboarding: false,
  needsPINSetup: false,
  showPINEntry: false,
  settings: {
    downloadFolderPath: undefined,
    editorAutoLockMinutes: 15,
    downloadQuality: 'best',
    checkDepsOnLaunch: true,
    downloadScheduleEnabled: true,
    downloadWindowStartMinute: 1380, // 11:00 PM
    downloadWindowEndMinute: 240,    // 4:00 AM
    keepAwakeWhileQueued: true,
    minFreeDiskGB: 5,
  },
  dependencyStatus: {
    ytDlp: false,
    ffmpeg: false,
  },
  activeDownload: undefined,
  pendingDownloadCount: 0,
  downloadGate: undefined,
  syncingChannelIds: [],
  isEditing: false,
  profiles: [],
  profileChannels: {},
  profileFavorites: {},
  profileHiddenChannels: {},
  playlists: [],
  playlistVideos: {},
  activeProfileId: undefined,
  nowPlayingVideoId: undefined,
  libraryFolderAvailable: true,
  libraryLoadError: undefined,
  appVersion: undefined,
  isScanning: false,
  isRelocating: false,
  lastScan: undefined,
}

// ─── Transient UI state (not part of the Swift-owned AppState) ─────────────
export interface Toast {
  id: number
  message: string
  kind: ToastKind
}

export interface LibraryUIState {
  /** Set after `chooseLibraryFolder` returns; drives RelocateLibraryModal. */
  pendingFolderAnalysis: LibraryFolderAnalysis | null
  relocationProgress: { done: number; total: number; channel: string } | null
  lastRelocation: LibraryRelocationResult | null
}

const defaultLibraryUI: LibraryUIState = {
  pendingFolderAnalysis: null,
  relocationProgress: null,
  lastRelocation: null,
}

// ─── Store Shape ───────────────────────────────────────────────────────────
interface AppStore {
  state: AppState
  nav: NavState
  navigateTo: (nav: NavState) => void
  dispatch: (event: BridgeEvent) => void
  send: (msg: BridgeMessage) => void
  // Transient UI events (non-state)
  onFolderSelected?: (path: string) => void
  setOnFolderSelected: (fn: ((path: string) => void) | undefined) => void
  onPINValidated?: (valid: boolean, lockoutSeconds: number) => void
  setOnPINValidated: (fn: ((valid: boolean, lockoutSeconds: number) => void) | undefined) => void
  /** Where to land after the next successful PIN (e.g. the picker's
      "Settings" button). Consumed by App when admin mode starts; dropped by
      PINEntry on cancel. Lives here, not in a callback, because PINEntry owns
      the `onPINValidated` slot (BA-10). */
  postPinNav?: NavState
  setPostPinNav: (nav: NavState | undefined) => void
  toasts: Toast[]
  showToast: (message: string, kind?: ToastKind) => void
  dismissToast: (id: number) => void
  libraryUI: LibraryUIState
  clearPendingFolderAnalysis: () => void
  clearLastRelocation: () => void
}

// ─── State Reducer ─────────────────────────────────────────────────────────
type Action =
  | { kind: 'bridgeEvent'; event: BridgeEvent }
  | { kind: 'navigate'; nav: NavState }
  | { kind: 'setOnFolderSelected'; fn: ((path: string) => void) | undefined }
  | { kind: 'setOnPINValidated'; fn: ((valid: boolean, lockoutSeconds: number) => void) | undefined }
  | { kind: 'setPostPinNav'; nav: NavState | undefined }
  | { kind: 'toast'; toast: Toast }
  | { kind: 'dismissToast'; id: number }
  | { kind: 'clearPendingFolderAnalysis' }
  | { kind: 'clearLastRelocation' }

interface FullState {
  app: AppState
  nav: NavState
  onFolderSelected?: (path: string) => void
  onPINValidated?: (valid: boolean, lockoutSeconds: number) => void
  postPinNav?: NavState
  toasts: Toast[]
  libraryUI: LibraryUIState
}

/** True when a progress tick must be ignored: the video is merely queued
 *  (paused / waiting) and the download gate is known to be closed. With no
 *  gate yet (older Swift build) progress is always applied. */
function isStaleProgress(app: AppState, video: Video): boolean {
  return video.downloadState === 'queued'
    && app.downloadGate !== undefined
    && app.downloadGate.kind !== 'open'
}

export function applyBridgeEvent(app: AppState, event: BridgeEvent): AppState {
  switch (event.type) {
    case 'stateUpdate': {
      const updated = { ...app, ...event.payload }
      // Merge nested objects carefully
      if (event.payload.settings) {
        updated.settings = { ...app.settings, ...event.payload.settings }
      }
      if (event.payload.dependencyStatus) {
        updated.dependencyStatus = { ...app.dependencyStatus, ...event.payload.dependencyStatus }
      }
      if (event.payload.videos) {
        updated.videos = { ...app.videos, ...event.payload.videos }
      }
      // Optional keys that Swift omits when nil must clear, not linger.
      if (!('activeDownload' in event.payload)) updated.activeDownload = undefined
      if (!('libraryLoadError' in event.payload)) updated.libraryLoadError = undefined
      // A snapshot never carries `nowPlayingVideoId` (Swift reports playback
      // through `nowPlayingChanged` only, and holds snapshots while a video
      // plays), so a snapshot that reaches the page means nothing is playing.
      // Without this a lost `nowPlayingChanged(nil)` would leave the page in
      // Playback Mode. `?? undefined` also turns a stray JSON null into "not
      // playing": usePlaybackMode reads `null !== undefined` as "playing".
      updated.nowPlayingVideoId = event.payload.nowPlayingVideoId ?? undefined
      return updated
    }
    case 'downloadProgress': {
      // Swift holds everything while a video plays. A tick that was already in
      // flight must not rebuild `videos`: Playback Mode reads a changed
      // `videos` as "Swift stopped holding events, playback is over" and
      // un-hides the page under the player (WU-2 / RE-2).
      if (app.nowPlayingVideoId !== undefined) return app
      const { videoId, progress } = event.payload
      const videos = { ...app.videos }
      let found = false
      for (const channelId of Object.keys(videos)) {
        const list = videos[channelId]
        const idx = list.findIndex(v => v.id === videoId)
        if (idx !== -1) {
          // Late progress after a pause must not flip a queued video back
          // to 'downloading' (PS-21).
          if (isStaleProgress(app, list[idx])) continue
          found = true
          const updated = [...list]
          updated[idx] = {
            ...updated[idx],
            downloadProgress: progress,
            downloadState: 'downloading',
          }
          videos[channelId] = updated
        }
      }
      if (!found) return app
      return {
        ...app,
        videos,
        activeDownload: app.activeDownload
          ? { ...app.activeDownload, progress, videoId }
          : { videoId, progress, title: '' },
      }
    }
    // Batch variant: apply multiple progress updates in a single state change.
    // Reduces 12 dispatches/sec (6 downloads × 2 ticks) to ≤1 per anim frame.
    case 'downloadProgressBatch': {
      if (app.nowPlayingVideoId !== undefined) return app // see downloadProgress
      const entries = event.payload
      const videos = { ...app.videos }
      let lastVideoId = ''
      let lastProgress = 0
      let anyFound = false
      for (const [videoId, progress] of Object.entries(entries)) {
        for (const channelId of Object.keys(videos)) {
          const list = videos[channelId]
          const idx = list.findIndex(v => v.id === videoId)
          if (idx !== -1) {
            if (isStaleProgress(app, list[idx])) continue
            anyFound = true
            // Only clone the channel array once per channel
            if (list === app.videos[channelId]) {
              videos[channelId] = [...list]
            }
            videos[channelId][idx] = {
              ...videos[channelId][idx],
              downloadProgress: progress,
              downloadState: 'downloading',
            }
            lastVideoId = videoId
            lastProgress = progress
          }
        }
      }
      if (!anyFound) return app
      return {
        ...app,
        videos,
        activeDownload: lastVideoId
          ? { videoId: lastVideoId, progress: lastProgress, title: app.activeDownload?.title ?? '' }
          : app.activeDownload,
      }
    }
    case 'downloadCompleted': {
      const { videoId } = event.payload
      const videos = { ...app.videos }
      for (const channelId of Object.keys(videos)) {
        const list = videos[channelId]
        const idx = list.findIndex(v => v.id === videoId)
        if (idx !== -1) {
          const updated = [...list]
          updated[idx] = {
            ...updated[idx],
            downloadProgress: 1,
            downloadState: 'ready',
          }
          videos[channelId] = updated
        }
      }
      const active =
        app.activeDownload?.videoId === videoId ? undefined : app.activeDownload
      return { ...app, videos, activeDownload: active }
    }
    case 'downloadError': {
      const { videoId, error } = event.payload
      const videos = { ...app.videos }
      for (const channelId of Object.keys(videos)) {
        const list = videos[channelId]
        const idx = list.findIndex(v => v.id === videoId)
        if (idx !== -1) {
          const updated = [...list]
          updated[idx] = {
            ...updated[idx],
            downloadState: 'error',
            downloadError: error,
          }
          videos[channelId] = updated
        }
      }
      const active =
        app.activeDownload?.videoId === videoId ? undefined : app.activeDownload
      return { ...app, videos, activeDownload: active }
    }
    // ── Library maintenance ───────────────────────────────────────────────
    case 'libraryScanStarted': {
      return { ...app, isScanning: true }
    }
    case 'libraryScanCompleted': {
      return { ...app, isScanning: false, lastScan: event.payload }
    }
    case 'libraryRelocated': {
      return { ...app, isRelocating: false }
    }
    // editorTimerTick removed with the auto-lock timer.
    // ── Targeted diff events ──────────────────────────────────────────────
    case 'channelUpserted': {
      const { channel } = event.payload
      const idx = app.channels.findIndex(c => c.id === channel.id)
      const channels = idx === -1
        ? [...app.channels, channel].sort((a, b) => a.sortOrder - b.sortOrder)
        : app.channels.map((c, i) => (i === idx ? channel : c))
      const videos = app.videos[channel.id] ? app.videos : { ...app.videos, [channel.id]: [] }
      return { ...app, channels, videos }
    }
    case 'channelRemoved': {
      const { channelId } = event.payload
      const channels = app.channels.filter(c => c.id !== channelId)
      const videos = { ...app.videos }
      delete videos[channelId]
      return { ...app, channels, videos }
    }
    case 'videosUpserted': {
      const { channelId, videos: incoming } = event.payload
      const existing = app.videos[channelId] ?? []
      const byId = new Map(existing.map(v => [v.id, v] as const))
      for (const v of incoming) byId.set(v.id, v)
      const merged = Array.from(byId.values()).sort((a, b) => a.sortOrder - b.sortOrder)
      return { ...app, videos: { ...app.videos, [channelId]: merged } }
    }
    case 'videoRemoved': {
      const { videoId } = event.payload
      const videos: Record<string, Video[]> = {}
      for (const cid of Object.keys(app.videos)) {
        videos[cid] = app.videos[cid].filter(v => v.id !== videoId)
      }
      // Drop the id from every playlist / favorite list too.
      const playlistVideos: Record<string, string[]> = {}
      for (const plid of Object.keys(app.playlistVideos)) {
        playlistVideos[plid] = app.playlistVideos[plid].filter(id => id !== videoId)
      }
      const profileFavorites: Record<string, string[]> = {}
      for (const pid of Object.keys(app.profileFavorites)) {
        profileFavorites[pid] = app.profileFavorites[pid].filter(id => id !== videoId)
      }
      return { ...app, videos, playlistVideos, profileFavorites }
    }
    case 'downloadGateChanged': {
      return { ...app, downloadGate: event.payload }
    }
    case 'settingsUpdated': {
      return { ...app, settings: { ...app.settings, ...event.payload.settings } }
    }
    case 'appModeChanged': {
      return {
        ...app,
        appMode: event.payload.appMode,
      }
    }
    // ── Profile events ────────────────────────────────────────────────────
    case 'profileUpserted': {
      const { profile } = event.payload
      const idx = app.profiles.findIndex(p => p.id === profile.id)
      const profiles = idx === -1
        ? [...app.profiles, profile].sort((a, b) => a.sortOrder - b.sortOrder)
        : app.profiles.map((p, i) => (i === idx ? profile : p))
      const profileChannels = app.profileChannels[profile.id]
        ? app.profileChannels
        : { ...app.profileChannels, [profile.id]: [] }
      return { ...app, profiles, profileChannels }
    }
    case 'profileRemoved': {
      const { profileId } = event.payload
      const profiles = app.profiles.filter(p => p.id !== profileId)
      const profileChannels = { ...app.profileChannels }
      delete profileChannels[profileId]
      const activeProfileId =
        app.activeProfileId === profileId ? undefined : app.activeProfileId
      return { ...app, profiles, profileChannels, activeProfileId }
    }
    case 'profileChannelsUpdated': {
      const { profileId, channelIds } = event.payload
      return {
        ...app,
        profileChannels: { ...app.profileChannels, [profileId]: channelIds },
      }
    }
    case 'activeProfileChanged': {
      return {
        ...app,
        activeProfileId: event.payload.activeProfileId ?? undefined,
      }
    }
    case 'isEditingChanged': {
      return { ...app, isEditing: event.payload.isEditing }
    }
    case 'channelHiddenChanged': {
      const { profileId, channelId, hidden } = event.payload
      const current = new Set(app.profileHiddenChannels[profileId] ?? [])
      if (hidden) current.add(channelId)
      else current.delete(channelId)
      return {
        ...app,
        profileHiddenChannels: {
          ...app.profileHiddenChannels,
          [profileId]: Array.from(current),
        },
      }
    }
    // ── Playlist events ───────────────────────────────────────────────────
    case 'playlistUpserted': {
      const { playlist } = event.payload
      const idx = app.playlists.findIndex(p => p.id === playlist.id)
      const playlists = idx === -1
        ? [...app.playlists, playlist]
        : app.playlists.map((p, i) => (i === idx ? playlist : p))
      const playlistVideos = app.playlistVideos[playlist.id]
        ? app.playlistVideos
        : { ...app.playlistVideos, [playlist.id]: [] }
      return { ...app, playlists, playlistVideos }
    }
    case 'playlistRemoved': {
      const { playlistId } = event.payload
      const playlists = app.playlists.filter(p => p.id !== playlistId)
      const playlistVideos = { ...app.playlistVideos }
      delete playlistVideos[playlistId]
      return { ...app, playlists, playlistVideos }
    }
    case 'playlistVideosUpdated': {
      const { playlistId, videoIds } = event.payload
      return {
        ...app,
        playlistVideos: { ...app.playlistVideos, [playlistId]: videoIds },
      }
    }
    case 'activePlaylistChanged': {
      const { profileId, activePlaylistId } = event.payload
      return {
        ...app,
        profiles: app.profiles.map(p =>
          p.id === profileId
            ? { ...p, activePlaylistId: activePlaylistId ?? undefined }
            : p
        ),
      }
    }
    // ── Playback events ───────────────────────────────────────────────────
    case 'nowPlayingChanged': {
      return { ...app, nowPlayingVideoId: event.payload.videoId ?? undefined }
    }
    case 'autoPlaybackModeChanged': {
      const { profileId, mode } = event.payload
      return {
        ...app,
        profiles: app.profiles.map(p =>
          p.id === profileId ? { ...p, autoPlaybackMode: mode } : p
        ),
      }
    }
    case 'favoriteChanged': {
      const { profileId, videoId, isFavorite } = event.payload
      const current = new Set(app.profileFavorites[profileId] ?? [])
      if (isFavorite) current.add(videoId)
      else current.delete(videoId)
      return {
        ...app,
        profileFavorites: {
          ...app.profileFavorites,
          [profileId]: Array.from(current),
        },
      }
    }
    // folderSelected / pinValidated / toast / libraryFolderPicked /
    // libraryRelocationProgress are handled outside the AppState slice.
    default:
      return app
  }
}

let nextToastId = 1

/** The relocation sheet belongs to the parent. When the session is no longer an
 *  admin one and the library is reachable (the parent pressed Exit Admin or
 *  Done Editing while it was open), drop it: a child must never be left with a
 *  "Move the library" sheet on screen. With the library unreachable the sheet
 *  stays (the modal itself then offers a non-admin only the safe option). */
export function libraryUIForApp(app: AppState, ui: LibraryUIState): LibraryUIState {
  if (!ui.pendingFolderAnalysis) return ui
  const admin = app.appMode === 'editor' || app.isEditing
  if (admin || !app.libraryFolderAvailable) return ui
  return { ...ui, pendingFolderAnalysis: null }
}

function applyLibraryUI(ui: LibraryUIState, event: BridgeEvent): LibraryUIState {
  switch (event.type) {
    case 'libraryFolderPicked':
      return {
        ...ui,
        pendingFolderAnalysis: event.payload.cancelled ? null : (event.payload.analysis ?? null),
      }
    case 'libraryRelocationProgress':
      return { ...ui, relocationProgress: event.payload }
    case 'libraryRelocated':
      return { ...ui, relocationProgress: null, lastRelocation: event.payload, pendingFolderAnalysis: null }
    default:
      return ui
  }
}

function reducer(state: FullState, action: Action): FullState {
  switch (action.kind) {
    case 'bridgeEvent': {
      const event = action.event
      let toasts: Toast[] = state.toasts
      if (event.type === 'toast') {
        const toast: Toast = { id: nextToastId++, message: event.payload.message, kind: event.payload.kind ?? 'info' }
        toasts = [...toasts, toast].slice(-4)
      } else if (event.type === 'libraryRelocated') {
        const toast: Toast = {
          id: nextToastId++,
          message: event.payload.message,
          kind: event.payload.ok ? 'success' : 'error',
        }
        toasts = [...toasts, toast].slice(-4)
      }
      const app = applyBridgeEvent(state.app, event)
      return {
        ...state,
        app,
        libraryUI: libraryUIForApp(app, applyLibraryUI(state.libraryUI, event)),
        toasts,
      }
    }
    case 'navigate':
      return { ...state, nav: action.nav }
    case 'setOnFolderSelected':
      return { ...state, onFolderSelected: action.fn }
    case 'setOnPINValidated':
      return { ...state, onPINValidated: action.fn }
    case 'setPostPinNav':
      return { ...state, postPinNav: action.nav }
    case 'toast':
      return { ...state, toasts: [...state.toasts, action.toast].slice(-4) }
    case 'dismissToast':
      return { ...state, toasts: state.toasts.filter(t => t.id !== action.id) }
    case 'clearPendingFolderAnalysis':
      return { ...state, libraryUI: { ...state.libraryUI, pendingFolderAnalysis: null } }
    case 'clearLastRelocation':
      return { ...state, libraryUI: { ...state.libraryUI, lastRelocation: null } }
    default:
      return state
  }
}

// ─── Context ───────────────────────────────────────────────────────────────
const AppStoreContext = createContext<AppStore | null>(null)

// ─── Provider ──────────────────────────────────────────────────────────────
export function AppStoreProvider({ children }: { children: React.ReactNode }) {
  const [fullState, reducerDispatch] = useReducer(reducer, {
    app: defaultState,
    nav: { screen: 'library' },
    toasts: [],
    libraryUI: defaultLibraryUI,
  })

  // Keep callbacks in a ref so we can call them without triggering re-renders
  const callbacksRef = useRef({
    onFolderSelected: fullState.onFolderSelected,
    onPINValidated: fullState.onPINValidated,
  })
  callbacksRef.current = {
    onFolderSelected: fullState.onFolderSelected,
    onPINValidated: fullState.onPINValidated,
  }

  // rAF-batched download progress: accumulate per-video progress values and
  // flush them all in one dispatch on the next animation frame. This coalesces
  // 6-12 individual downloadProgress events/sec into ≤1 state update per frame,
  // dramatically reducing React re-renders during active downloads.
  const progressBufferRef = useRef<Record<string, number>>({})
  const progressRafRef = useRef<number | null>(null)

  // Set up the bridge on mount
  useEffect(() => {
    initBridge((event: BridgeEvent) => {
      // Dispatch side-effect callbacks for transient events
      if (event.type === 'folderSelected') {
        callbacksRef.current.onFolderSelected?.(event.payload.path)
      } else if (event.type === 'pinValidated') {
        callbacksRef.current.onPINValidated?.(event.payload.valid, event.payload.lockoutSeconds ?? 0)
      } else if (event.type === 'navigateTo') {
        reducerDispatch({ kind: 'navigate', nav: event.payload })
        return
      }

      // A video just started: ticks still waiting for their animation frame
      // belong to before it. Drop them rather than let them land under the
      // player (the reducer ignores any that arrive later).
      if (event.type === 'nowPlayingChanged' && event.payload.videoId) {
        progressBufferRef.current = {}
        if (progressRafRef.current !== null) {
          cancelAnimationFrame(progressRafRef.current)
          progressRafRef.current = null
        }
      }

      // Batch download progress events — coalesce into one dispatch per frame
      if (event.type === 'downloadProgress') {
        const { videoId, progress } = event.payload
        progressBufferRef.current[videoId] = progress
        if (progressRafRef.current === null) {
          progressRafRef.current = requestAnimationFrame(() => {
            progressRafRef.current = null
            const batch = progressBufferRef.current
            progressBufferRef.current = {}
            reducerDispatch({
              kind: 'bridgeEvent',
              event: { type: 'downloadProgressBatch', payload: batch },
            })
          })
        }
        return
      }

      reducerDispatch({ kind: 'bridgeEvent', event })
    })

    // Request initial state from Swift
    sendBridge({ type: 'getState' })
  }, [])

  const dispatch = useCallback((event: BridgeEvent) => {
    reducerDispatch({ kind: 'bridgeEvent', event })
  }, [])

  const send = useCallback((msg: BridgeMessage) => {
    sendBridge(msg)
  }, [])

  const navigateTo = useCallback((nav: NavState) => {
    reducerDispatch({ kind: 'navigate', nav })
  }, [])

  const setOnFolderSelected = useCallback(
    (fn: ((path: string) => void) | undefined) => {
      reducerDispatch({ kind: 'setOnFolderSelected', fn })
    },
    []
  )

  const setOnPINValidated = useCallback(
    (fn: ((valid: boolean, lockoutSeconds: number) => void) | undefined) => {
      reducerDispatch({ kind: 'setOnPINValidated', fn })
    },
    []
  )

  const setPostPinNav = useCallback((nav: NavState | undefined) => {
    reducerDispatch({ kind: 'setPostPinNav', nav })
  }, [])

  const showToast = useCallback((message: string, kind: ToastKind = 'info') => {
    reducerDispatch({ kind: 'toast', toast: { id: nextToastId++, message, kind } })
  }, [])

  const dismissToast = useCallback((id: number) => {
    reducerDispatch({ kind: 'dismissToast', id })
  }, [])

  const clearPendingFolderAnalysis = useCallback(() => {
    reducerDispatch({ kind: 'clearPendingFolderAnalysis' })
  }, [])

  const clearLastRelocation = useCallback(() => {
    reducerDispatch({ kind: 'clearLastRelocation' })
  }, [])

  const store: AppStore = {
    state: fullState.app,
    nav: fullState.nav,
    navigateTo,
    dispatch,
    send,
    onFolderSelected: fullState.onFolderSelected,
    setOnFolderSelected,
    onPINValidated: fullState.onPINValidated,
    setOnPINValidated,
    postPinNav: fullState.postPinNav,
    setPostPinNav,
    toasts: fullState.toasts,
    showToast,
    dismissToast,
    libraryUI: fullState.libraryUI,
    clearPendingFolderAnalysis,
    clearLastRelocation,
  }

  return React.createElement(AppStoreContext.Provider, { value: store }, children)
}

// ─── Hook ──────────────────────────────────────────────────────────────────
export function useAppStore(): AppStore {
  const ctx = useContext(AppStoreContext)
  if (!ctx) throw new Error('useAppStore must be used within AppStoreProvider')
  return ctx
}
