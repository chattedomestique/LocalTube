import { test } from 'node:test'
import assert from 'node:assert/strict'
import { YT_DLP_OLD_DAYS, toolAdvice, ytDlpAgeDays, ytDlpHealth } from '../src/lib/toolHealth.ts'

const NOW = new Date(Date.UTC(2026, 11, 18, 12, 0, 0))

const video = (over = {}) => ({
  id: 'v',
  channelId: 'c',
  downloadState: 'error',
  downloadProgress: 0,
  ...over,
})

test('yt-dlp age is counted in whole UTC days from the release date', () => {
  assert.equal(ytDlpAgeDays('2026.12.18', NOW), 0)
  assert.equal(ytDlpAgeDays('2026.12.17', NOW), 1)
  assert.equal(ytDlpAgeDays('2026.09.19', NOW), 90)
  assert.equal(ytDlpAgeDays('2025.12.18', NOW), 365)
  assert.equal(ytDlpAgeDays('2026.12.18.050000', NOW), 0) // nightly build
  assert.ok(ytDlpAgeDays('2027.01.01', NOW) < 0) // clock skew: never "old"
  for (const bad of ['', '  ', 'garbage', '26.12.18', '2026.13.01', '2026.12.32', '1999.01.01', '2026.12', 'v2026.12.18']) {
    assert.equal(ytDlpAgeDays(bad, NOW), null, bad)
  }
  assert.equal(ytDlpAgeDays(null, NOW), null)
  assert.equal(ytDlpAgeDays(undefined, NOW), null)
})

test('an old yt-dlp is called out after 90 days, in the parent-facing words', () => {
  assert.equal(YT_DLP_OLD_DAYS, 90)
  const edge = ytDlpHealth('2026.09.19', NOW) // exactly 90 days
  assert.equal(edge.old, false)
  assert.equal(edge.warning, null)
  const old = ytDlpHealth('2026.09.18', NOW)
  assert.equal(old.ageDays, 91)
  assert.equal(old.old, true)
  assert.equal(old.warning, 'yt-dlp is 91 days old - an update is recommended')
  assert.equal(old.version, '2026.09.18')
  const fresh = ytDlpHealth('2026.12.01', NOW)
  assert.equal(fresh.old, false)
  assert.equal(fresh.version, '2026.12.01')
})

test('an unknown version says nothing', () => {
  for (const v of [null, undefined, '', '   ', 'oops']) {
    const h = ytDlpHealth(v, NOW)
    assert.equal(h.old, false)
    assert.equal(h.warning, null)
    assert.equal(h.ageDays, null)
  }
  assert.equal(ytDlpHealth(null, NOW).version, null)
  assert.equal(ytDlpHealth('oops', NOW).version, 'oops') // shown as given, but never judged
})

test('no failures, no advice', () => {
  assert.equal(toolAdvice({}, []), null)
  assert.equal(toolAdvice({ c: [video({ downloadState: 'ready' })] }, [{ type: 'source', lastSyncError: undefined }]), null)
})

test('a toolOutdated failure says to upgrade yt-dlp', () => {
  const a = toolAdvice({ c: [video({ downloadErrorKind: 'toolOutdated' })] }, [])
  assert.equal(a.kind, 'outdated')
  assert.equal(a.text, 'yt-dlp looks out of date. In Terminal run: brew upgrade yt-dlp - then press Try again.')
  assert.equal(a.command, 'brew upgrade yt-dlp')
  assert.equal(a.lead + a.command + a.tail, a.text)
})

test('only videos that still need work count (a stale kind on a ready video is ignored)', () => {
  assert.equal(toolAdvice({ c: [video({ downloadState: 'ready', downloadErrorKind: 'toolOutdated' })] }, []), null)
  const waiting = toolAdvice({ c: [video({ downloadState: 'queued', downloadErrorKind: 'toolOutdated' })] }, [])
  assert.equal(waiting.kind, 'outdated')
})

test('a bot check on a video is rate limiting, not an old yt-dlp', () => {
  const v = video({ downloadErrorKind: 'rateLimited', downloadError: "Sign in to confirm you're not a bot" })
  assert.equal(toolAdvice({ c: [v] }, []), null)
})

test('channel check errors with the staleness signatures say to upgrade', () => {
  for (const err of [
    'Process exited 1: ERROR: [youtube:tab] x: Unable to extract initial data',
    'ERROR: Requested format is not available',
    "ERROR: Sign in to confirm you're not a bot",
  ]) {
    const a = toolAdvice({}, [{ type: 'source', lastSyncError: err }])
    assert.equal(a.kind, 'outdated', err)
  }
  assert.equal(toolAdvice({}, [{ type: 'source', lastSyncError: 'Process timed out after 180s' }]), null)
  assert.equal(toolAdvice({}, [{ type: 'custom', lastSyncError: 'Unable to extract' }]), null)
})

test('a missing JavaScript runtime is its own fix, and wins', () => {
  const channelErr = [{ type: 'source', lastSyncError: 'WARNING: [youtube] No supported JavaScript runtime could be found' }]
  const a = toolAdvice({}, channelErr)
  assert.equal(a.kind, 'jsRuntime')
  assert.equal(a.text, 'yt-dlp needs a JavaScript runtime. In Terminal run: brew install deno')
  const both = toolAdvice({ c: [video({ downloadErrorKind: 'toolOutdated' })] }, channelErr)
  assert.equal(both.kind, 'jsRuntime')
  const fromVideo = toolAdvice({ c: [video({ downloadErrorKind: 'toolOutdated', downloadError: 'No supported JavaScript runtime found' })] }, [])
  assert.equal(fromVideo.kind, 'jsRuntime')
})
