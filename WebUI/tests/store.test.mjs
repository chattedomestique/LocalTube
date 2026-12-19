import { test } from 'node:test'
import assert from 'node:assert/strict'
import { applyBridgeEvent, libraryUIForApp } from '../src/store.ts'

function appState(over = {}) {
  const video = { id: 'v1', channelId: 'c1', downloadState: 'downloading', downloadProgress: 0.2 }
  return {
    channels: [],
    videos: { c1: [video] },
    nowPlayingVideoId: undefined,
    downloadGate: undefined,
    settings: {},
    activeDownload: { videoId: 'v1', progress: 0.2, title: '' },
    ...over,
  }
}

test('progress is applied while nothing is playing', () => {
  const app = appState()
  const single = applyBridgeEvent(app, { type: 'downloadProgress', payload: { videoId: 'v1', progress: 0.5 } })
  assert.equal(single.videos.c1[0].downloadProgress, 0.5)
  const batch = applyBridgeEvent(app, { type: 'downloadProgressBatch', payload: { v1: 0.7 } })
  assert.equal(batch.videos.c1[0].downloadProgress, 0.7)
})

test('a progress tick that lands after playback started changes nothing (RE-2 / WU-2)', () => {
  const app = appState({ nowPlayingVideoId: 'v9' })
  const before = app.videos
  const single = applyBridgeEvent(app, { type: 'downloadProgress', payload: { videoId: 'v1', progress: 0.5 } })
  assert.equal(single, app)
  assert.equal(single.videos, before)
  const batch = applyBridgeEvent(app, { type: 'downloadProgressBatch', payload: { v1: 0.7 } })
  assert.equal(batch, app)
  assert.equal(batch.videos, before) // identity unchanged: Playback Mode's witness sees nothing
})

test('events Swift holds back still apply, so the page can leave Playback Mode', () => {
  const app = appState({ nowPlayingVideoId: 'v9' })
  const done = applyBridgeEvent(app, { type: 'downloadCompleted', payload: { videoId: 'v1' } })
  assert.notEqual(done.videos, app.videos)
  const ended = applyBridgeEvent(app, { type: 'nowPlayingChanged', payload: { videoId: null } })
  assert.equal(ended.nowPlayingVideoId, undefined)
})

// ── a snapshot means nothing is playing ────────────────────────────────────
test('a full state update without nowPlaying ends playback mode even if the stop event was lost', () => {
  const app = appState({ nowPlayingVideoId: 'v9' })
  const next = applyBridgeEvent(app, { type: 'stateUpdate', payload: { channels: [], videos: {} } })
  assert.equal(next.nowPlayingVideoId, undefined)
})

test('a stray JSON null never reads as "playing" (null !== undefined)', () => {
  const app = appState({ nowPlayingVideoId: 'v9' })
  const next = applyBridgeEvent(app, { type: 'stateUpdate', payload: { nowPlayingVideoId: null } })
  assert.strictEqual(next.nowPlayingVideoId, undefined)
  const stop = applyBridgeEvent(app, { type: 'nowPlayingChanged', payload: { videoId: null } })
  assert.strictEqual(stop.nowPlayingVideoId, undefined)
})

test('nothing playing stays nothing playing; a start event still sets the id', () => {
  const app = appState()
  assert.equal(applyBridgeEvent(app, { type: 'stateUpdate', payload: {} }).nowPlayingVideoId, undefined)
  assert.equal(applyBridgeEvent(app, { type: 'nowPlayingChanged', payload: { videoId: 'v1' } }).nowPlayingVideoId, 'v1')
})

// ── the relocation sheet is the parent's ───────────────────────────────────
const sheet = { path: '/Volumes/Big/LocalTube', exists: true }
const ui = (over = {}) => ({ pendingFolderAnalysis: sheet, relocationProgress: null, lastRelocation: null, ...over })
const session = (over = {}) => ({ appMode: 'viewer', isEditing: false, libraryFolderAvailable: true, ...over })

test('the relocation sheet is dropped when the session is no longer an admin one', () => {
  const dropped = libraryUIForApp(session(), ui())
  assert.equal(dropped.pendingFolderAnalysis, null)
  assert.equal(dropped.relocationProgress, null)
})

test('the relocation sheet stays for the admin shell and the edit layer', () => {
  const u = ui()
  assert.equal(libraryUIForApp(session({ appMode: 'editor' }), u), u)
  assert.equal(libraryUIForApp(session({ isEditing: true }), u), u)
})

test('with the library unreachable the sheet stays (the modal then offers only the safe choice)', () => {
  const u = ui()
  assert.equal(libraryUIForApp(session({ libraryFolderAvailable: false }), u), u)
})

test('no sheet, nothing to do (same object back, no re-render)', () => {
  const u = ui({ pendingFolderAnalysis: null })
  assert.equal(libraryUIForApp(session(), u), u)
})

// ── tool health: the yt-dlp version follows the latest snapshot ────────────
test('the yt-dlp version is replaced by each snapshot and cleared by an explicit null', () => {
  const app = appState({ dependencyStatus: { ytDlp: true, ffmpeg: true, ytDlpVersion: '2026.09.01' } })
  const newer = applyBridgeEvent(app, {
    type: 'stateUpdate',
    payload: { dependencyStatus: { ytDlp: true, ffmpeg: true, ytDlpVersion: '2026.12.01' } },
  })
  assert.equal(newer.dependencyStatus.ytDlpVersion, '2026.12.01')
  const gone = applyBridgeEvent(newer, {
    type: 'stateUpdate',
    payload: { dependencyStatus: { ytDlp: false, ffmpeg: true, ytDlpVersion: null } },
  })
  assert.equal(gone.dependencyStatus.ytDlp, false)
  assert.equal(gone.dependencyStatus.ytDlpVersion, null) // "unknown", never a stale version
  // An older Swift build sends no version key at all: the old keys still merge.
  const legacy = applyBridgeEvent(app, { type: 'stateUpdate', payload: { dependencyStatus: { ytDlp: false, ffmpeg: true } } })
  assert.equal(legacy.dependencyStatus.ytDlp, false)
})
