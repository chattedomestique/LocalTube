import { test } from 'node:test'
import assert from 'node:assert/strict'
import {
  INSTALL_TOOLS_HINT,
  QUEUE_STALL_AFTER_MS,
  STALE_CHECK_MS,
  describeChecks,
  describeGate,
  formatOpensAt,
  isQueueIdle,
  isReleaseGrace,
  itemStatus,
  latestFinishedAt,
  plainSyncError,
  summarizeChecks,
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

// ── CG-1: honest "checking for new videos" status ──────────────────────────
const HOUR = 3_600_000
const iso = (ms) => new Date(ms).toISOString()
const channel = (over = {}) => ({
  id: 'c',
  type: 'source',
  youtubeChannelId: '@kids',
  createdAt: iso(NOW.getTime() - 90 * 24 * HOUR),
  ...over,
})
const checked = (hoursAgo, over = {}) => channel({ lastSyncedAt: iso(NOW.getTime() - hoursAgo * HOUR), ...over })

test('summarizeChecks counts only YouTube source channels and takes the newest check', () => {
  const s = summarizeChecks([
    checked(30),
    checked(5),
    channel({ type: 'custom', lastSyncedAt: iso(NOW.getTime() - HOUR) }), // curated mix: not checked
    channel({ youtubeChannelId: undefined }), // no reference: cannot be checked
  ])
  assert.equal(s.sourceCount, 2)
  assert.equal(s.lastCheckedAt.getTime(), NOW.getTime() - 5 * HOUR)
  assert.equal(s.failedCount, 0)
  assert.equal(s.firstError, null)
  const none = summarizeChecks([])
  assert.deepEqual([none.sourceCount, none.lastCheckedAt, none.failedCount], [0, null, 0])
  assert.equal(summarizeChecks([channel({ lastSyncedAt: 'garbage' })]).lastCheckedAt, null)
})

test('summarizeChecks reports failures with the first error', () => {
  const s = summarizeChecks([checked(2), checked(50, { lastSyncError: 'first' }), channel({ lastSyncError: 'second' })])
  assert.equal(s.failedCount, 2)
  assert.equal(s.firstError, 'first')
})

test('a caught-up library says when it last checked', () => {
  const check = summarizeChecks([checked(2)])
  const d = describeGate(gate(), ctx({ check }), NOW)
  assert.equal(d.title, 'All caught up')
  assert.equal(d.tone, 'success')
  assert.equal(d.check.lastLine, 'Last checked for new videos: today at 9:10 PM')
  assert.equal(d.check.problem, null)
  assert.equal(d.check.buttonLabel, 'Check for new videos now')
})

test('never checked: "Not yet", and a new channel is not called overdue', () => {
  const check = summarizeChecks([channel({ createdAt: iso(NOW.getTime() - HOUR) })])
  const d = describeGate(gate(), ctx({ check }), NOW)
  assert.equal(d.check.lastLine, 'Last checked for new videos: Not yet')
  assert.equal(d.check.problem, null)
  assert.equal(d.title, 'All caught up')
})

test('no YouTube channel, nothing to check: the check line and button are absent', () => {
  const check = summarizeChecks([channel({ type: 'custom' })])
  const d = describeGate(gate(), ctx({ check }), NOW)
  assert.equal(d.check, null)
  assert.equal(d.title, 'All caught up')
})

test('a failing check replaces the green "All caught up"', () => {
  const check = summarizeChecks([
    checked(2),
    checked(26, { lastSyncError: 'Process exited 1: ERROR: [youtube:tab] x: Unable to download webpage: <urlopen error [Errno 8] nodename nor servname provided, or not known>' }),
  ])
  const d = describeGate(gate(), ctx({ check }), NOW)
  assert.notEqual(d.title, 'All caught up')
  assert.equal(d.tone, 'amber')
  assert.equal(d.title, "Couldn't check 1 channel for new videos")
  assert.match(d.body, /couldn't reach YouTube/)
  assert.match(d.body, /try again on its own/)
  assert.doesNotMatch(d.body, /Errno|urlopen|Process exited/)
  assert.equal(d.chip.icon, 'warning')
  assert.equal(d.check.problem, null) // it IS the headline now: not said twice
  assert.equal(d.check.buttonLabel, 'Check again')
  assert.match(d.check.lastLine, /^Last checked for new videos: today at 9:10 PM$/)

  const two = summarizeChecks([checked(2, { lastSyncError: 'a' }), checked(3, { lastSyncError: 'b' })])
  assert.equal(describeGate(gate(), ctx({ check: two }), NOW).title, "Couldn't check 2 channels for new videos")
})

test('a failing check next to real download news keeps the download headline and adds the problem', () => {
  const check = summarizeChecks([checked(2, { lastSyncError: 'Process exited 1: ERROR: Unable to extract uploader id' })])
  const d = describeGate(gate(), ctx({ pending: 4, active: 1, check }), NOW)
  assert.equal(d.title, 'Downloading now')
  assert.equal(d.chip.icon, 'spinner')
  assert.match(d.check.problem.title, /Couldn't check 1 channel/)
  assert.match(d.check.problem.body, /probably out of date/)
  assert.equal(d.check.buttonLabel, 'Check again')
})

test('a failing check outside the window still reaches the chip', () => {
  const check = summarizeChecks([checked(2, { lastSyncError: 'boom' })])
  const g = gate({ kind: 'outsideWindow', opensAt: new Date(2026, 11, 18, 23, 0, 0).toISOString() })
  const d = describeGate(g, ctx({ check }), new Date(2026, 11, 18, 12, 0, 0))
  assert.match(d.title, /^Next download window/)
  assert.equal(d.tone, 'amber')
  assert.equal(d.chip.icon, 'warning')
  assert.ok(d.check.problem)
})

test('with the schedule on, a check older than 36 hours is called out', () => {
  assert.equal(STALE_CHECK_MS, 36 * HOUR)
  const old = summarizeChecks([checked(40)])
  const d = describeGate(gate(), ctx({ check: old }), NOW)
  assert.equal(d.tone, 'amber')
  assert.match(d.title, /^No check has run since yesterday at 7:10 AM$/)
  assert.match(d.body, /closed, or the Mac asleep/)

  const older = summarizeChecks([checked(72)])
  assert.match(describeGate(gate(), ctx({ check: older }), NOW).title, /^No check has run since Dec 15 at 11:10 PM$/)

  const fresh = summarizeChecks([checked(35)])
  assert.equal(describeGate(gate(), ctx({ check: fresh }), NOW).title, 'All caught up')
  // The schedule off: the daily catch-up is not what the parent configured.
  assert.equal(describeGate(gate({ scheduleEnabled: false }), ctx({ check: old }), NOW).check.problem, null)
})

test('a channel that has existed for days and was never checked is called out', () => {
  const check = summarizeChecks([channel({ createdAt: iso(NOW.getTime() - 72 * HOUR) })])
  const d = describeGate(gate(), ctx({ check }), NOW)
  assert.equal(d.title, 'No check has run yet')
  assert.equal(d.check.lastLine, 'Last checked for new videos: Not yet')
})

test('describeChecks on its own', () => {
  assert.equal(describeChecks(summarizeChecks([]), true, NOW), null)
  const v = describeChecks(summarizeChecks([checked(1)]), true, NOW, true)
  assert.equal(v.lastLine, 'Last checked for new videos: today at 10:10 PM')
})

test('without a check summary nothing about checking is added (older callers)', () => {
  const d = describeGate(gate(), ctx(), NOW)
  assert.equal(d.title, 'All caught up')
  assert.equal(d.check, undefined)
})

test('sync errors are put in plain words', () => {
  assert.match(plainSyncError('Process exited 1: ERROR: Unable to extract initial data'), /out of date/)
  assert.match(plainSyncError("Process exited 1: ERROR: Sign in to confirm you're not a bot"), /out of date/)
  assert.match(plainSyncError('ERROR: [youtube:tab] x: HTTP Error 429: Too Many Requests'), /limiting requests/)
  assert.match(plainSyncError('Process timed out after 180s'), /took too long/)
  assert.match(plainSyncError('Failed to launch process: Binary not found or not executable: /usr/local/bin/yt-dlp'), /couldn't be started/)
  assert.match(plainSyncError('WARNING: No supported JavaScript runtime could be found'), /JavaScript runtime/)
  assert.match(plainSyncError('ERROR: [youtube:tab] @gone: This channel does not exist.'), /isn't available/)
  assert.match(plainSyncError('urlopen error [Errno 8] nodename nor servname provided'), /internet connection/)
  assert.equal(plainSyncError("This channel's YouTube identifier is not valid. Remove the channel and add it again."),
    "This channel's YouTube identifier is not valid. Remove the channel and add it again.")
  assert.equal(plainSyncError('Process exited 2: ERROR: [youtube:tab] weird: something new happened\nsecond line'), 'something new happened')
  assert.equal(plainSyncError(''), 'Something went wrong while checking.')
  assert.equal(plainSyncError(undefined), 'Something went wrong while checking.')
  assert.ok(plainSyncError('x'.repeat(500)).length <= 140)
})

// ── CG-2: the missing-tools hold says how to fix it ────────────────────────
test('the missing-tools hold tells the parent what to type', () => {
  const g = gate({ kind: 'dependencies', missing: ['yt-dlp', 'ffmpeg'] })
  const d = describeGate(g, ctx(), NOW)
  assert.equal(d.title, 'Download tools needed')
  assert.match(d.body, /LocalTube needs yt-dlp and ffmpeg to download videos, and can't find them\./)
  assert.ok(d.body.endsWith('Install them in Terminal with: brew install yt-dlp ffmpeg'))
  assert.equal(INSTALL_TOOLS_HINT, 'Install them in Terminal with: brew install yt-dlp ffmpeg')
  assert.equal(d.action.kind, 'checkDependencies')
})

// ── AC-6: the status machinery never talks to a child ─────────────────────
test('only the parent-facing descriptions carry check text (no check object when none is asked for)', () => {
  const g = gate({ kind: 'lowDisk', freeBytes: 2_000_000_000 })
  const d = describeGate(g, ctx({ pending: 1 }), NOW)
  assert.equal(d.check, undefined)
})
