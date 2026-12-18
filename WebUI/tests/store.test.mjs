import { test } from 'node:test'
import assert from 'node:assert/strict'
import { applyBridgeEvent } from '../src/store.ts'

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
