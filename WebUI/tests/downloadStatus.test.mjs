import { test } from 'node:test'
import assert from 'node:assert/strict'
import {
  QUEUE_STALL_AFTER_MS,
  describeGate,
  formatOpensAt,
  isQueueIdle,
  isReleaseGrace,
  itemStatus,
  latestFinishedAt,
  validateWindow,
} from '../src/lib/downloadStatus.ts'

const NOW = new Date(2026, 11, 18, 23, 10, 0) // local 11:10 PM
const gate = (over = {}) => ({
  kind: 'open',
  reason: '',
  scheduleEnabled: true,
  windowStartMinute: 1380,
  windowEndMinute: 240,
  pending: 0,
  active: 0,
  failed: 0,
  ...over,
})
const ctx = (over = {}) => ({ pending: 0, active: 0, failed: 0, hour12: true, ...over })
const video = (over = {}) => ({
  downloadState: 'ready',
  downloadProgress: 1,
  downloadedAt: '',
  ...over,
})

// ── WU-4: breaker / backoff ────────────────────────────────────────────────
test('open gate with work and something running says Downloading now', () => {
  const d = describeGate(gate(), ctx({ pending: 5, active: 1 }), NOW)
  assert.equal(d.title, 'Downloading now')
  assert.equal(d.chip.icon, 'spinner')
})

test('open gate, work queued, nothing running for a while: Waiting to retry, no spinner', () => {
  const d = describeGate(gate(), ctx({ pending: 5, stalled: true }), NOW)
  assert.equal(d.title, 'Waiting to retry')
  assert.notEqual(d.chip.icon, 'spinner')
  assert.match(d.body, /5 videos are waiting/)
  assert.match(d.body, /try again on its own/)
  assert.match(d.chip.text, /5 waiting/)
  assert.equal(describeGate(gate(), ctx({ pending: 1, stalled: true }), NOW).body.startsWith('1 video is waiting'), true)
})

test('isQueueIdle needs an open gate, queued work, and nothing active in videos OR Swift', () => {
  assert.equal(isQueueIdle(gate(), { pending: 3, active: 0 }), true)
  assert.equal(isQueueIdle(gate({ active: 1 }), { pending: 3, active: 0 }), false) // Swift is mid title fetch
  assert.equal(isQueueIdle(gate(), { pending: 3, active: 1 }), false)
  assert.equal(isQueueIdle(gate(), { pending: 0, active: 0 }), false)
  assert.equal(isQueueIdle(gate({ kind: 'outsideWindow' }), { pending: 3, active: 0 }), false)
  assert.equal(isQueueIdle(undefined, { pending: 3, active: 0 }), false)
  assert.ok(QUEUE_STALL_AFTER_MS >= 10_000) // long enough to ride out the gap between two downloads
})

// ── WU-5: release grace ────────────────────────────────────────────────────
test('after the player closes the gate says it will resume, not that a video is playing', () => {
  const g = gate({ kind: 'watching', graceEndsAt: new Date(NOW.getTime() + 120_000).toISOString() })
  const d = describeGate(g, ctx({ pending: 3, playing: false }), NOW)
  assert.equal(d.title, 'Starting again soon')
  assert.match(d.body, /start again at 11:12 PM/)
  assert.match(d.body, /2 minutes after a video ends/)
  assert.doesNotMatch(d.title + d.body, /playing|watching/i)
  assert.equal(d.chip.text, 'Resuming soon')
})

test('grace wording works without graceEndsAt (it may not reach the page)', () => {
  const d = describeGate(gate({ kind: 'watching' }), ctx({ pending: 3, playing: false }), NOW)
  assert.equal(d.title, 'Starting again soon')
  assert.match(d.body, /about 2 minutes after a video ends/)
})

test('while a video is actually playing the old wording is kept', () => {
  const d = describeGate(gate({ kind: 'watching' }), ctx({ pending: 3, playing: true }), NOW)
  assert.equal(d.title, 'Paused while a video is playing')
  assert.equal(d.chip.text, 'Paused while watching')
  const unknown = describeGate(gate({ kind: 'watching' }), ctx({ pending: 3 }), NOW)
  assert.equal(unknown.title, 'Paused while a video is playing')
})

test('grace may end after the window closes: say when the next window starts', () => {
  const late = new Date(2026, 11, 19, 3, 59, 0) // 3:59 AM, grace ends 4:01 AM (outside)
  const g = gate({
    kind: 'watching',
    graceEndsAt: new Date(late.getTime() + 120_000).toISOString(),
    nextOpensAt: new Date(2026, 11, 19, 23, 0, 0).toISOString(),
  })
  const d = describeGate(g, ctx({ pending: 2, playing: false }), late)
  assert.match(d.body, /next download window starts/)
})

test('isReleaseGrace', () => {
  assert.equal(isReleaseGrace(gate({ kind: 'open' }), NOW, false), false)
  assert.equal(isReleaseGrace(gate({ kind: 'watching' }), NOW, false), true)
  assert.equal(isReleaseGrace(gate({ kind: 'watching' }), NOW, true), false)
  assert.equal(isReleaseGrace(gate({ kind: 'watching' }), NOW, undefined), false)
  const future = new Date(NOW.getTime() + 60_000).toISOString()
  const past = new Date(NOW.getTime() - 60_000).toISOString()
  assert.equal(isReleaseGrace(gate({ kind: 'watching', graceEndsAt: future }), NOW, undefined), true)
  assert.equal(isReleaseGrace(gate({ kind: 'watching', graceEndsAt: past }), NOW, undefined), false)
})

test('queued items do not claim "watching" during the grace', () => {
  const v = { downloadState: 'queued', downloadProgress: 0 }
  const g = gate({ kind: 'watching' })
  assert.equal(itemStatus(v, g, NOW, true, true).label, 'Paused while watching')
  assert.equal(itemStatus(v, g, NOW, true, false).label, 'Starting again soon')
  // partial progress keeps its wording either way
  const partial = { downloadState: 'queued', downloadProgress: 0.4 }
  assert.equal(itemStatus(partial, g, NOW, true, false).label, 'Paused · 40%')
})

// ── WU-6 / UP-5: last finished ─────────────────────────────────────────────
test('after a relaunch the newest ready video answers "when did the last download finish"', () => {
  const videos = {
    a: [
      video({ downloadedAt: '2026-12-17T01:10:00.000Z' }),
      video({ downloadedAt: '2026-12-17T03:40:00.000Z' }),
      video({ downloadState: 'queued', downloadedAt: '2026-12-18T00:00:00.000Z' }), // not ready: ignored
    ],
    b: [video({ downloadedAt: '' })],
  }
  assert.equal(latestFinishedAt(undefined, videos).toISOString(), '2026-12-17T03:40:00.000Z')
  assert.equal(latestFinishedAt(gate(), videos).toISOString(), '2026-12-17T03:40:00.000Z')
})

test('the in-memory value wins when it is newer, the stored one when it is not', () => {
  const videos = { a: [video({ downloadedAt: '2026-12-17T03:40:00.000Z' })] }
  assert.equal(latestFinishedAt({ lastFinishedAt: '2026-12-18T02:00:00.000Z' }, videos).toISOString(), '2026-12-18T02:00:00.000Z')
  assert.equal(latestFinishedAt({ lastFinishedAt: '2026-12-16T02:00:00.000Z' }, videos).toISOString(), '2026-12-17T03:40:00.000Z')
})

test('null only when nothing at all is known', () => {
  assert.equal(latestFinishedAt(undefined, {}), null)
  assert.equal(latestFinishedAt({}, { a: [video({ downloadedAt: '' }), video({ downloadedAt: 'garbage' })] }), null)
  assert.equal(latestFinishedAt({ lastFinishedAt: 'nope' }, { a: [video({ downloadState: 'queued' })] }), null)
})

// ── WU-11: no "night" for a daytime window ─────────────────────────────────
test('a daytime window is never called tonight', () => {
  const noon = new Date(2026, 11, 18, 12, 0, 0)
  const twoPm = new Date(2026, 11, 18, 14, 0, 0)
  const sixPm = new Date(2026, 11, 18, 18, 0, 0)
  const elevenPm = new Date(2026, 11, 18, 23, 0, 0)
  assert.match(formatOpensAt(twoPm, noon, true), /^today at/)
  assert.match(formatOpensAt(sixPm, noon, true), /^today at/)
  assert.match(formatOpensAt(elevenPm, noon, true), /^tonight at/)

  const outside = gate({ kind: 'outsideWindow', opensAt: twoPm.toISOString(), windowStartMinute: 840, windowEndMinute: 960 })
  const d = describeGate(outside, ctx({ pending: 2 }), noon)
  assert.doesNotMatch(d.title + d.body + d.chip.text, /night/i)
  const night = describeGate(gate({ kind: 'outsideWindow', opensAt: elevenPm.toISOString() }), ctx({ pending: 2 }), noon)
  assert.equal(night.title, "Waiting for tonight's window")
})

test('window validation copy does not talk about nights', () => {
  const v = validateWindow(840, 870) // 2:00 PM to 2:30 PM
  assert.equal(v.level, 'warning')
  assert.doesNotMatch(v.message, /night/i)
})
