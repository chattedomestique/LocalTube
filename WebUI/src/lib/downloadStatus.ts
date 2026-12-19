// Pure helpers that turn the Swift-defined `downloadGate` object (PLAN §3.4)
// and a video's own state into the words a parent reads. No React, no DOM,
// no globals except `Intl` — everything takes `now` so it is unit-testable.
//
// Copy strings follow docs/research-2026-12/ux-design.md R2-R4. Where the
// UX report's names differ from the plan's wire contract the plan wins:
// kinds are open | outsideWindow | watching | libraryUnavailable |
// dependencies | lowDisk.

import type { Channel, DownloadGateInfo, DownloadGateKind, Video } from '../types'

// ─── Shared shapes ─────────────────────────────────────────────────────────
export type StatusTone = 'accent' | 'success' | 'neutral' | 'blue' | 'amber' | 'destructive'
export type StatusIcon = 'spinner' | 'moon' | 'pause' | 'warning' | 'clock' | 'dots' | 'alert' | 'check'

/** Actions the status card can offer. The caller maps them to bridge messages. */
export type GateActionKind = 'chooseLibraryFolder' | 'checkDependencies'

export interface GateAction {
  label: string
  kind: GateActionKind
}

/** Live counts, computed from `state.videos` by the caller (see `countDownloads`). */
export interface GateContext {
  /** Videos that are queued or downloading. */
  pending: number
  /** Videos downloading right now. */
  active: number
  /** Videos in the error state. */
  failed: number
  /** Force 12/24-hour clocks; undefined follows the Mac's locale. */
  hour12?: boolean
  /** True while the queue has work, the gate is open, and nothing has been
   *  running for a while: LocalTube is holding the queue (retry backoff /
   *  circuit breaker, D5). See `isQueueIdle` + `useSettledFor`. */
  stalled?: boolean
  /** True while a video is playing. Explicit `false` (nothing playing) turns
   *  the "watching" wording into the 2-minute release grace wording. */
  playing?: boolean
  /** How the last checks for new videos went (`summarizeChecks`). Absent =
   *  say nothing about checking. */
  check?: CheckSummary
}

export interface GateDescription {
  tone: StatusTone
  title: string
  body: string
  /** Text for the top-bar chip; null = nothing worth showing right now. */
  chip: { text: string; icon: StatusIcon } | null
  /** Second, red pill ("2 failed"); null when nothing failed. */
  failedLabel: string | null
  action?: GateAction
  /** The "last checked for new videos" part (CG-1); null/absent when there is
   *  no YouTube channel to check or the caller gave no `ctx.check`. */
  check?: CheckView | null
}

// ─── Small formatting helpers ──────────────────────────────────────────────
export const MINUTES_PER_DAY = 1440

/** Intl in newer ICU puts U+202F before AM/PM; normalise so strings are plain. */
function plainSpaces(s: string): string {
  return s.replace(/[\u202f\u00a0]/g, ' ')
}

function plural(n: number, one: string, many: string): string {
  return n === 1 ? one : many
}

/** "11:00 PM" for minutes-after-midnight. Follows the locale's 12/24-hour
 *  convention unless `hour12` is given. Built from a January date so DST
 *  never shifts the hour. */
export function formatClock(minutes: number, hour12?: boolean): string {
  const m = ((Math.round(minutes) % MINUTES_PER_DAY) + MINUTES_PER_DAY) % MINUTES_PER_DAY
  const d = new Date(2001, 0, 1, Math.floor(m / 60), m % 60, 0, 0)
  return clockOf(d, hour12)
}

function clockOf(d: Date, hour12?: boolean): string {
  const opts: Intl.DateTimeFormatOptions = { hour: 'numeric', minute: '2-digit' }
  if (hour12 !== undefined) opts.hour12 = hour12
  return plainSpaces(new Intl.DateTimeFormat(undefined, opts).format(d))
}

/** "11 PM" when the minutes are :00, else "11:30 PM" (chip wording). */
function clockShortOf(d: Date, hour12?: boolean): string {
  if (d.getMinutes() !== 0) return clockOf(d, hour12)
  const opts: Intl.DateTimeFormatOptions = { hour: 'numeric' }
  if (hour12 !== undefined) opts.hour12 = hour12
  return plainSpaces(new Intl.DateTimeFormat(undefined, opts).format(d))
}

/** Whole local calendar days from `now` to `date` (DST-safe). */
function dayDiff(date: Date, now: Date): number {
  const a = Date.UTC(date.getFullYear(), date.getMonth(), date.getDate())
  const b = Date.UTC(now.getFullYear(), now.getMonth(), now.getDate())
  return Math.round((a - b) / 86_400_000)
}

/** Length of the window in minutes (overnight aware). 0 when start === end. */
export function windowLengthMinutes(start: number, end: number): number {
  return (((end - start) % MINUTES_PER_DAY) + MINUTES_PER_DAY) % MINUTES_PER_DAY
}

function formatDuration(totalMinutes: number): string {
  const h = Math.floor(totalMinutes / 60)
  const m = totalMinutes % 60
  if (h === 0) return `${m} ${plural(m, 'minute', 'minutes')}`
  if (m === 0) return `${h} ${plural(h, 'hour', 'hours')}`
  return `${h} ${plural(h, 'hour', 'hours')} ${m} minutes`
}

/** "11:00 PM to 4:00 AM (5 hours, overnight)". */
export function windowSummary(start: number, end: number, hour12?: boolean): string {
  const range = `${formatClock(start, hour12)} to ${formatClock(end, hour12)}`
  const len = windowLengthMinutes(start, end)
  if (len === 0) return range
  const overnight = end < start ? ', overnight' : ''
  return `${range} (${formatDuration(len)}${overnight})`
}

/** True for a start time that is really "tonight" (9 PM or later). A daytime
 *  window (say 2 PM) must never be called night. */
function isTonightHour(hour: number): boolean {
  return hour >= 21
}

/** "tonight at 11:00 PM", "today at 1:00 AM", "today at 2:00 PM",
 *  "tomorrow at 1:00 AM", "Friday at 11:00 PM". */
export function formatOpensAt(date: Date, now: Date, hour12?: boolean): string {
  const clock = clockOf(date, hour12)
  const diff = dayDiff(date, now)
  if (diff === 0) return `${isTonightHour(date.getHours()) ? 'tonight' : 'today'} at ${clock}`
  if (diff === 1) return `tomorrow at ${clock}`
  if (diff > 1 && diff < 7) {
    return `${new Intl.DateTimeFormat(undefined, { weekday: 'long' }).format(date)} at ${clock}`
  }
  const day = new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric' }).format(date)
  return `${day} at ${clock}`
}

/** "today at 12:41 AM", "yesterday at 9:05 PM" — for past moments. */
export function formatDayTime(date: Date, now: Date, hour12?: boolean): string {
  const clock = clockOf(date, hour12)
  const diff = dayDiff(date, now)
  if (diff === 0) return `today at ${clock}`
  if (diff === -1) return `yesterday at ${clock}`
  const day = new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric' }).format(date)
  return `${day} at ${clock}`
}

/** "at 11:00 PM" / "tomorrow at 1:00 AM" — reads after "start downloading". */
function startsPhrase(date: Date, now: Date, hour12?: boolean): string {
  return formatOpensAt(date, now, hour12).replace(/^tonight /, '')
}

function parseIso(iso: string | undefined): Date | null {
  if (!iso) return null
  const t = Date.parse(iso)
  return Number.isFinite(t) ? new Date(t) : null
}

function minuteOfDay(d: Date): number {
  return d.getHours() * 60 + d.getMinutes()
}

/** Is `now` inside the configured window? Mirrors Swift's half-open
 *  [start, end) interval, overnight aware. Used only for wording while the
 *  gate says "watching" (Swift reports the highest-priority hold only). */
export function isInsideWindow(start: number, end: number, now: Date): boolean {
  const m = minuteOfDay(now)
  if (start === end) return false
  return start < end ? m >= start && m < end : m >= start || m < end
}

function formatGB(bytes: number | undefined): string | null {
  if (bytes === undefined || !Number.isFinite(bytes) || bytes < 0) return null
  const gb = bytes / 1_073_741_824
  if (gb >= 10 || Math.round(gb) === gb) return `${Math.round(gb)} GB`
  return `${gb.toFixed(1)} GB`
}

function joinNames(names: string[]): string {
  if (names.length <= 1) return names[0] ?? ''
  if (names.length === 2) return `${names[0]} and ${names[1]}`
  return `${names.slice(0, -1).join(', ')}, and ${names[names.length - 1]}`
}

// ─── Counting ──────────────────────────────────────────────────────────────
export function countDownloads(videos: Record<string, Video[]>): { pending: number; active: number; failed: number } {
  let pending = 0, active = 0, failed = 0
  for (const list of Object.values(videos)) {
    for (const v of list) {
      if (v.downloadState === 'downloading') { pending++; active++ }
      else if (v.downloadState === 'queued') pending++
      else if (v.downloadState === 'error') failed++
    }
  }
  return { pending, active, failed }
}

/** How long the queue must sit idle before the UI calls it "waiting to retry"
 *  (covers the gap between two downloads and the 1 s count debounce). */
export const QUEUE_STALL_AFTER_MS = 25_000

/** True when work is queued, the gate is open, and neither the videos nor
 *  Swift's own counter show anything running. Held for `QUEUE_STALL_AFTER_MS`
 *  (see `useSettledFor`) this means the retry backoff / circuit breaker is
 *  parking the queue (D5). */
export function isQueueIdle(
  gate: DownloadGateInfo | undefined,
  counts: { pending: number; active: number },
): boolean {
  if (!gate || gate.kind !== 'open') return false
  return counts.pending > 0 && counts.active === 0 && (gate.active ?? 0) === 0
}

/** When the last download finished. Swift keeps `lastFinishedAt` in memory
 *  only, so after a relaunch it is absent; the newest `downloadedAt` among
 *  the ready videos is the durable answer. Null only when neither exists. */
export function latestFinishedAt(
  gate: Pick<DownloadGateInfo, 'lastFinishedAt'> | undefined,
  videos: Record<string, Video[]>,
): Date | null {
  let best = 0
  const fromGate = gate?.lastFinishedAt ? Date.parse(gate.lastFinishedAt) : NaN
  if (Number.isFinite(fromGate) && fromGate > 0) best = fromGate
  for (const list of Object.values(videos)) {
    for (const v of list) {
      if (v.downloadState !== 'ready' || !v.downloadedAt) continue
      const t = Date.parse(v.downloadedAt)
      if (Number.isFinite(t) && t > best) best = t
    }
  }
  return best > 0 ? new Date(best) : null
}

// ─── Gate description (R2 status card + R3 chip) ───────────────────────────
function failedLabelFor(failed: number): string | null {
  return failed > 0 ? `${failed} failed` : null
}

const ALL_CAUGHT_UP = 'All caught up'

function describeOpen(gate: DownloadGateInfo, ctx: GateContext): GateDescription {
  const closes = parseIso(gate.closesAt)
  const failedLabel = failedLabelFor(ctx.failed)

  if (ctx.pending > 0) {
    const n = ctx.pending
    let tail = ''
    if (closes) tail = ` The window closes at ${clockOf(closes, ctx.hour12)}.`
    else if (!gate.scheduleEnabled) tail = ' Downloads can run any time, except while a video is playing.'
    // The retry backoff / circuit breaker (D5) parks the queue without
    // closing the gate: videos stay queued and nothing runs for minutes.
    // Say so instead of claiming a download is in progress.
    if (ctx.stalled) {
      return {
        tone: 'neutral',
        title: 'Waiting to retry',
        body: `${n} ${plural(n, 'video is', 'videos are')} waiting. LocalTube is pausing briefly after a problem and will try again on its own.${tail}`,
        chip: { text: `${n} waiting · retrying soon`, icon: 'dots' },
        failedLabel,
      }
    }
    return {
      tone: 'accent',
      title: 'Downloading now',
      body: `${n} ${plural(n, 'video', 'videos')} left.${tail}`,
      chip: { text: `Downloading · ${n} left`, icon: 'spinner' },
      failedLabel,
    }
  }
  if (!gate.scheduleEnabled) {
    return {
      tone: 'neutral',
      title: 'Downloads can run any time',
      body: 'They still pause whenever someone is watching a video.',
      chip: null,
      failedLabel,
    }
  }
  return {
    tone: 'success',
    title: ALL_CAUGHT_UP,
    body: 'Nothing is waiting. LocalTube checks your channels for new videos when it opens and when each download window starts.',
    chip: null,
    failedLabel,
  }
}

/** Compact start time for the chip: "11 PM", "tomorrow 1 AM", "Fri 11 PM". */
function chipStart(opens: Date, now: Date, hour12?: boolean): string {
  const clock = clockShortOf(opens, hour12)
  const diff = dayDiff(opens, now)
  if (diff <= 0) return clock
  if (diff === 1) return `tomorrow ${clock}`
  if (diff < 7) return `${new Intl.DateTimeFormat(undefined, { weekday: 'short' }).format(opens)} ${clock}`
  return `${new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric' }).format(opens)} ${clock}`
}

function describeOutside(gate: DownloadGateInfo, ctx: GateContext, now: Date): GateDescription {
  const opens = parseIso(gate.opensAt) ?? parseIso(gate.nextOpensAt)
  const failedLabel = failedLabelFor(ctx.failed)
  if (ctx.pending > 0) {
    const n = ctx.pending
    const noun = plural(n, 'video', 'videos')
    if (!opens) {
      return {
        tone: 'neutral',
        title: 'Waiting for the next download window',
        body: `${n} ${noun} will start downloading at the next scheduled time.`,
        chip: { text: `${n} waiting`, icon: 'moon' },
        failedLabel,
      }
    }
    const tonight = dayDiff(opens, now) === 0 && isTonightHour(opens.getHours())
    return {
      tone: 'neutral',
      title: tonight ? "Waiting for tonight's window" : 'Waiting for the next download window',
      body: `${n} ${noun} will start downloading ${startsPhrase(opens, now, ctx.hour12)}.`,
      chip: { text: `${n} waiting · starts ${chipStart(opens, now, ctx.hour12)}`, icon: 'moon' },
      failedLabel,
    }
  }
  return {
    tone: 'neutral',
    title: opens ? `Next download window: ${formatOpensAt(opens, now, ctx.hour12)}` : 'Waiting for the next download window',
    body: 'Nothing is waiting right now.',
    chip: null,
    failedLabel,
  }
}

/** The 120 s release grace: the player is closed but the gate still reads
 *  "watching". The page is hidden while a video plays (Playback Mode), so a
 *  person can only read the "watching" text once playback has stopped. */
export function isReleaseGrace(gate: DownloadGateInfo, now: Date, playing?: boolean): boolean {
  if (gate.kind !== 'watching') return false
  if (playing === false) return true
  const grace = parseIso(gate.graceEndsAt)
  return grace !== null && grace.getTime() > now.getTime()
}

function describeGrace(gate: DownloadGateInfo, ctx: GateContext, now: Date): GateDescription {
  const failedLabel = failedLabelFor(ctx.failed)
  const resumeAt = parseIso(gate.graceEndsAt)
  const future = resumeAt !== null && resumeAt.getTime() > now.getTime() ? resumeAt : null
  let body = future
    ? `Downloads start again at ${clockOf(future, ctx.hour12)}, about 2 minutes after a video ends.`
    : 'Downloads start again about 2 minutes after a video ends.'
  if (gate.scheduleEnabled) {
    const at = future ?? now
    if (isInsideWindow(gate.windowStartMinute, gate.windowEndMinute, at)) {
      body += ` They can run until ${formatClock(gate.windowEndMinute, ctx.hour12)}.`
    } else {
      const next = parseIso(gate.nextOpensAt)
      if (next) body += ` The next download window starts ${formatOpensAt(next, now, ctx.hour12)}.`
    }
  }
  return {
    tone: 'blue',
    title: 'Starting again soon',
    body,
    chip: ctx.pending > 0 ? { text: 'Resuming soon', icon: 'clock' } : null,
    failedLabel,
  }
}

function describeWatching(gate: DownloadGateInfo, ctx: GateContext, now: Date): GateDescription {
  if (isReleaseGrace(gate, now, ctx.playing)) return describeGrace(gate, ctx, now)
  const failedLabel = failedLabelFor(ctx.failed)
  let body = 'Downloads continue on their own when playback stops.'
  if (gate.scheduleEnabled) {
    if (isInsideWindow(gate.windowStartMinute, gate.windowEndMinute, now)) {
      body = `Downloads continue on their own when playback stops, until ${formatClock(gate.windowEndMinute, ctx.hour12)}.`
    } else {
      const next = parseIso(gate.nextOpensAt)
      if (next) body = `The next download window starts ${formatOpensAt(next, now, ctx.hour12)}.`
    }
  }
  return {
    tone: 'blue',
    title: 'Paused while a video is playing',
    body,
    chip: ctx.pending > 0 ? { text: 'Paused while watching', icon: 'pause' } : null,
    failedLabel,
  }
}

function describeLibrary(gate: DownloadGateInfo, ctx: GateContext): GateDescription {
  const where = gate.volumeName ? `"${gate.volumeName}"` : 'the library folder'
  return {
    tone: 'amber',
    title: 'Library folder not found',
    body: `Downloads are paused until LocalTube can reach ${where}.`,
    chip: { text: 'Library folder not found', icon: 'warning' },
    failedLabel: failedLabelFor(ctx.failed),
    action: { label: 'Locate Library…', kind: 'chooseLibraryFolder' },
  }
}

/** Nothing in the live app can install the tools; the parent has to. */
export const INSTALL_TOOLS_HINT = 'Install them in Terminal with: brew install yt-dlp ffmpeg'

function describeDependencies(gate: DownloadGateInfo, ctx: GateContext): GateDescription {
  const names = gate.missing && gate.missing.length > 0 ? gate.missing : []
  const what = names.length > 0 ? joinNames(names) : 'its download tools'
  const them = names.length === 1 ? 'it' : 'them'
  return {
    tone: 'amber',
    title: 'Download tools needed',
    body: `LocalTube needs ${what} to download videos, and can't find ${them}. ${INSTALL_TOOLS_HINT}`,
    chip: { text: 'Download tools missing', icon: 'warning' },
    failedLabel: failedLabelFor(ctx.failed),
    action: { label: 'Check Again', kind: 'checkDependencies' },
  }
}

function describeLowDisk(gate: DownloadGateInfo, ctx: GateContext): GateDescription {
  const free = formatGB(gate.freeBytes)
  const where = gate.volumeName ? ` on "${gate.volumeName}"` : ''
  const lead = free ? `Only ${free} free${where}.` : `Free space is low${where}.`
  return {
    tone: 'amber',
    title: 'Not enough free space',
    body: `${lead} Downloads are paused and will resume on their own when there is room.`,
    chip: ctx.pending > 0 ? { text: 'Low disk space · paused', icon: 'warning' } : null,
    failedLabel: failedLabelFor(ctx.failed),
  }
}

/**
 * The one place that decides what the status card and the top-bar chip say.
 * `gate.kind` is already priority-resolved by Swift (watching > library >
 * dependencies > disk > window), so this is a straight mapping.
 */
export function describeGate(gate: DownloadGateInfo, ctx: GateContext, now: Date): GateDescription {
  const base = describeKind(gate, ctx, now)
  if (!ctx.check) return base
  return withCheck(base, describeChecks(ctx.check, gate.scheduleEnabled, now, ctx.hour12))
}

/** Folds the "checking for new videos" facts into the download description.
 *  A green "All caught up" never survives a failing or overdue check: it
 *  becomes the amber problem. Any other headline stays (downloads are the
 *  news) and the problem is shown next to it. */
function withCheck(base: GateDescription, check: CheckView | null): GateDescription {
  if (!check) return { ...base, check: null }
  const problem = check.problem
  if (!problem) return { ...base, check }
  if (base.title === ALL_CAUGHT_UP) {
    return {
      ...base,
      tone: 'amber',
      title: problem.title,
      body: problem.body,
      chip: { text: problem.chip, icon: 'warning' },
      check: { ...check, problem: null },
    }
  }
  const idle = base.chip === null
  return {
    ...base,
    tone: idle && (base.tone === 'neutral' || base.tone === 'success') ? 'amber' : base.tone,
    chip: base.chip ?? { text: problem.chip, icon: 'warning' },
    check,
  }
}

function describeKind(gate: DownloadGateInfo, ctx: GateContext, now: Date): GateDescription {
  const kind: DownloadGateKind = gate.kind
  switch (kind) {
    case 'open':
      return describeOpen(gate, ctx)
    case 'outsideWindow':
      return describeOutside(gate, ctx, now)
    case 'watching':
      return describeWatching(gate, ctx, now)
    case 'libraryUnavailable':
      return describeLibrary(gate, ctx)
    case 'dependencies':
      return describeDependencies(gate, ctx)
    case 'lowDisk':
      return describeLowDisk(gate, ctx)
    default: {
      // A newer Swift build may add a kind this bundle has never heard of:
      // fall back to Swift's own English sentence instead of throwing.
      const unreachable: never = kind
      void unreachable
      return {
        tone: 'neutral',
        title: 'Downloads',
        body: gate.reason || 'Downloads are managed automatically.',
        chip: ctx.pending > 0 ? { text: `${ctx.pending} waiting`, icon: 'dots' } : null,
        failedLabel: failedLabelFor(ctx.failed),
      }
    }
  }
}

/** Placeholder description before the first gate payload has arrived. */
export function describeUnknownGate(ctx: GateContext): GateDescription {
  return {
    tone: 'neutral',
    title: ctx.pending > 0 ? 'Downloads are queued' : 'No downloads waiting',
    body: ctx.pending > 0
      ? `${ctx.pending} ${plural(ctx.pending, 'video', 'videos')} will download automatically.`
      : 'Videos you add will download automatically.',
    chip: ctx.pending > 0 ? { text: `${ctx.pending} waiting`, icon: 'dots' } : null,
    failedLabel: failedLabelFor(ctx.failed),
  }
}

// ─── Checking for new videos (CG-1) ────────────────────────────────────────
/** No successful check for this long (with the schedule on) is called out. The
 *  automatic check runs about daily, so a day and a half means it did not run. */
export const STALE_CHECK_MS = 36 * 3_600_000

/** What the source channels' own bookkeeping says about checking. */
export interface CheckSummary {
  /** Channels that mirror a YouTube channel and can be checked. */
  sourceCount: number
  /** Newest successful check over those channels; null = none ever. */
  lastCheckedAt: Date | null
  /** Channels whose latest check failed. */
  failedCount: number
  firstError: string | null
  /** Oldest creation time among them: the reference for "never checked". */
  oldestChannelAt: Date | null
}

type CheckChannel = Pick<Channel, 'type' | 'youtubeChannelId' | 'lastSyncedAt' | 'lastSyncError' | 'createdAt'>

export function summarizeChecks(channels: readonly CheckChannel[]): CheckSummary {
  let sourceCount = 0
  let last = 0
  let failedCount = 0
  let firstError: string | null = null
  let oldest = 0
  for (const c of channels) {
    if (c.type !== 'source' || !c.youtubeChannelId) continue
    sourceCount++
    const synced = c.lastSyncedAt ? Date.parse(c.lastSyncedAt) : NaN
    if (Number.isFinite(synced) && synced > last) last = synced
    if (c.lastSyncError) {
      failedCount++
      if (firstError === null) firstError = c.lastSyncError
    }
    const created = c.createdAt ? Date.parse(c.createdAt) : NaN
    if (Number.isFinite(created) && created > 0 && (oldest === 0 || created < oldest)) oldest = created
  }
  return {
    sourceCount,
    lastCheckedAt: last > 0 ? new Date(last) : null,
    failedCount,
    firstError,
    oldestChannelAt: oldest > 0 ? new Date(oldest) : null,
  }
}

/** A sync error as a parent can read it. Swift stores yt-dlp's own text
 *  ("Process exited 1: ERROR: [youtube:tab] ..."), which is not for people. */
export function plainSyncError(raw: string | null | undefined): string {
  const text = (raw ?? '').trim()
  if (!text) return 'Something went wrong while checking.'
  const t = text.toLowerCase()
  const has = (...words: string[]) => words.some(w => t.includes(w))
  if (has('binary not found', 'not executable', 'failed to launch')) {
    return "yt-dlp couldn't be started. Check Settings > Dependencies."
  }
  if (has('javascript runtime')) return 'yt-dlp needs a JavaScript runtime.'
  if (/\b429\b/.test(t) || has('too many requests')) return 'YouTube is limiting requests right now.'
  if (has('sign in to confirm', 'unable to extract', 'requested format is not available')) {
    return "yt-dlp couldn't read YouTube. It is probably out of date."
  }
  if (has('does not exist', 'http error 404', 'private', 'terminated', 'is not available')) {
    return "YouTube says this channel isn't available."
  }
  if (has('nodename nor servname', 'name resolution', 'network is unreachable', 'no route to host',
    'getaddrinfo', 'errno 8', 'errno -3', 'connection refused', 'connection reset', 'offline',
    'urlopen error', 'unable to download webpage')) {
    return "LocalTube couldn't reach YouTube. Check the internet connection."
  }
  if (has('timed out', 'produced no output')) return 'The check took too long. The connection may be slow.'
  // Unknown: the first sentence of the tool's own words, without the plumbing.
  const first = (text.split('\n').find(l => l.trim()) ?? text)
    .replace(/^process exited -?\d+:\s*/i, '')
    .replace(/^(error|warning):\s*/i, '')
    .replace(/^\[[^\]]+\]\s*[^:]*:\s*/, '')
    .trim()
  const clipped = first.length > 140 ? `${first.slice(0, 137)}...` : first
  return clipped || 'Something went wrong while checking.'
}

export interface CheckProblem {
  title: string
  body: string
  /** Short text for the top-bar chip. */
  chip: string
}

export interface CheckView {
  /** "Last checked for new videos: today at 11:02 PM" or "...: Not yet". */
  lastLine: string
  problem: CheckProblem | null
  /** "Check for new videos now", or "Check again" when something is wrong. */
  buttonLabel: string
}

/** What is wrong with checking, if anything. Failing checks come first (they
 *  say why); otherwise, with the schedule on, an overdue check. */
export function checkProblem(
  check: CheckSummary,
  scheduleEnabled: boolean,
  now: Date,
  hour12?: boolean,
): CheckProblem | null {
  if (check.sourceCount === 0) return null
  if (check.failedCount > 0) {
    const n = check.failedCount
    return {
      title: `Couldn't check ${n} ${plural(n, 'channel', 'channels')} for new videos`,
      body: `${plainSyncError(check.firstError)} LocalTube will try again on its own.`,
      chip: "Couldn't check for new videos",
    }
  }
  if (scheduleEnabled) {
    const since = check.lastCheckedAt ?? check.oldestChannelAt
    if (since && now.getTime() - since.getTime() > STALE_CHECK_MS) {
      return {
        title: check.lastCheckedAt
          ? `No check has run since ${formatDayTime(check.lastCheckedAt, now, hour12)}`
          : 'No check has run yet',
        body: 'LocalTube checks for new videos when it opens and when each download window starts. It may have been closed, or the Mac asleep, during the window.',
        chip: 'No recent check',
      }
    }
  }
  return null
}

export function describeChecks(
  check: CheckSummary,
  scheduleEnabled: boolean,
  now: Date,
  hour12?: boolean,
): CheckView | null {
  if (check.sourceCount === 0) return null
  const when = check.lastCheckedAt ? formatDayTime(check.lastCheckedAt, now, hour12) : 'Not yet'
  const problem = checkProblem(check, scheduleEnabled, now, hour12)
  return {
    lastLine: `Last checked for new videos: ${when}`,
    problem,
    buttonLabel: problem ? 'Check again' : 'Check for new videos now',
  }
}

// ─── Window validation (Settings) ──────────────────────────────────────────
export interface WindowValidation {
  level: 'error' | 'warning' | 'info'
  message: string
}

export function validateWindow(start: number, end: number): WindowValidation | null {
  if (start === end) {
    return { level: 'error', message: "Start and end can't be the same time." }
  }
  const len = windowLengthMinutes(start, end)
  if (len < 60) {
    return { level: 'warning', message: "That's a short window. Large videos may take several download windows to finish." }
  }
  if (len >= 12 * 60) {
    return { level: 'info', message: "That's a long window. Downloads may still be running in the evening." }
  }
  return null
}

/** 48 options, 30-minute steps from 12:00 AM (value = minutes after midnight). */
export function windowOptions(hour12?: boolean): { value: number; label: string }[] {
  const out: { value: number; label: string }[] = []
  for (let m = 0; m < MINUTES_PER_DAY; m += 30) out.push({ value: m, label: formatClock(m, hour12) })
  return out
}

/** Snap an arbitrary minute value to the 30-minute grid so a stored 23:15
 *  still has a matching <option>. */
export function snapToHalfHour(minutes: number): number {
  const m = ((Math.round(minutes / 30) * 30) % MINUTES_PER_DAY + MINUTES_PER_DAY) % MINUTES_PER_DAY
  return m
}

// ─── Per-item wording (R4) ─────────────────────────────────────────────────
export interface ItemStatus {
  tone: StatusTone
  /** Headline: "Downloading · 42%", "Starts at 11:00 PM", ... */
  label: string
  /** Small second line ("Will continue automatically", failure reason). */
  detail?: string
  icon: StatusIcon
  /** 0...1 when a progress bar belongs on the item. */
  progress?: number
  /** Darkness of the overlay on top of the thumbnail (0...1). */
  overlay: number
}

function percent(p: number): number {
  return Math.max(0, Math.min(100, Math.round((Number.isFinite(p) ? p : 0) * 100)))
}

/** Plain-language reason for a failed video, from Swift's failure kind. */
export function failureReason(video: Pick<Video, 'downloadErrorKind' | 'downloadError' | 'attemptCount'>): string {
  switch (video.downloadErrorKind) {
    case 'permanent':
      return 'This video is not available on YouTube (private, removed or restricted).'
    case 'scheduled':
      return "This video hasn't been released yet. LocalTube will check again later."
    case 'rateLimited':
      return 'YouTube is limiting downloads right now. LocalTube will try again later.'
    case 'environment':
      return "LocalTube couldn't save the file (the disk is full or the library folder is missing)."
    case 'toolOutdated':
      return 'The downloader (yt-dlp) may be out of date.'
    case 'corrupt':
      return 'The downloaded file was damaged, so it was discarded.'
    case 'cancelled':
      return 'This download was stopped.'
    case 'transient':
      return 'The download kept failing, possibly because of the connection.'
    default:
      return video.downloadError || 'Something went wrong while downloading.'
  }
}

/** What happens next to a failed video: retried automatically or parked. */
export function failureNextStep(video: Pick<Video, 'nextAttemptAt' | 'downloadErrorKind'>): string {
  if (video.downloadErrorKind === 'cancelled') return 'Use Try again to download it.'
  if (video.nextAttemptAt) return 'LocalTube will try again automatically.'
  return 'LocalTube stopped trying. Use Try again when you are ready.'
}

/**
 * Per-item wording and visuals. `gate` may be undefined before the first
 * payload (older Swift build): items then read as plain "waiting".
 * Returns null for ready videos (nothing to say).
 */
export function itemStatus(
  video: Pick<Video, 'downloadState' | 'downloadProgress' | 'downloadError' | 'downloadErrorKind' | 'nextAttemptAt' | 'attemptCount'>,
  gate: DownloadGateInfo | undefined,
  now: Date = new Date(),
  hour12?: boolean,
  playing?: boolean,
): ItemStatus | null {
  switch (video.downloadState) {
    case 'ready':
      return null
    case 'downloading':
      return {
        tone: 'accent',
        label: `Downloading · ${percent(video.downloadProgress)}%`,
        icon: 'spinner',
        progress: video.downloadProgress,
        overlay: 0.55,
      }
    case 'error':
      return {
        tone: 'destructive',
        label: "Couldn't download",
        detail: failureReason(video),
        icon: 'alert',
        overlay: 0.78,
      }
    case 'queued':
      return queuedStatus(video, gate, now, hour12, playing)
    default: {
      const unreachable: never = video.downloadState
      void unreachable
      return null
    }
  }
}

function queuedStatus(
  video: Pick<Video, 'downloadProgress'>,
  gate: DownloadGateInfo | undefined,
  now: Date,
  hour12?: boolean,
  playing?: boolean,
): ItemStatus {
  const pct = percent(video.downloadProgress)
  const hasPartial = pct > 0
  const waiting: ItemStatus = { tone: 'neutral', label: 'Waiting in line', icon: 'dots', overlay: 0.35 }
  if (!gate) return waiting

  switch (gate.kind) {
    case 'open':
      return waiting
    case 'outsideWindow': {
      if (hasPartial) {
        return { tone: 'blue', label: `Paused · ${pct}%`, detail: 'Will continue automatically', icon: 'pause', progress: video.downloadProgress, overlay: 0.45 }
      }
      const opens = parseIso(gate.opensAt) ?? parseIso(gate.nextOpensAt)
      return {
        tone: 'neutral',
        label: opens ? `Starts ${startsPhrase(opens, now, hour12)}` : 'Starts at the next download window',
        icon: 'clock',
        overlay: 0.35,
      }
    }
    case 'watching':
      if (hasPartial) {
        return { tone: 'blue', label: `Paused · ${pct}%`, detail: 'Will continue automatically', icon: 'pause', progress: video.downloadProgress, overlay: 0.45 }
      }
      // The player is closed and the 2-minute grace is running: nothing is
      // being watched any more, so do not say it is.
      if (isReleaseGrace(gate, now, playing)) {
        return { tone: 'blue', label: 'Starting again soon', detail: 'Will continue automatically', icon: 'clock', overlay: 0.45 }
      }
      return { tone: 'blue', label: 'Paused while watching', detail: 'Will continue automatically', icon: 'pause', overlay: 0.45 }
    case 'dependencies':
      return { tone: 'amber', label: 'Needs download tools', icon: 'warning', overlay: 0.45 }
    case 'lowDisk':
      return { tone: 'amber', label: 'Paused · low disk space', icon: 'warning', overlay: 0.45 }
    case 'libraryUnavailable':
      return { tone: 'amber', label: 'Paused · library folder not found', icon: 'warning', overlay: 0.45 }
    default: {
      const unreachable: never = gate.kind
      void unreachable
      return waiting
    }
  }
}

// ─── Admin summary lines ───────────────────────────────────────────────────
/** "12 ready · 3 waiting · 1 failed" (zero parts omitted). */
export function readinessSummary(ready: number, pending: number, failed: number): string {
  const parts = [`${ready} ready`]
  if (pending > 0) parts.push(`${pending} waiting`)
  if (failed > 0) parts.push(`${failed} failed`)
  return parts.join(' · ')
}

// ─── Tone → colour (existing tokens only) ──────────────────────────────────
export function toneColor(tone: StatusTone): string {
  switch (tone) {
    case 'accent': return 'var(--accent)'
    case 'success': return 'var(--success)'
    case 'blue': return 'var(--blue)'
    case 'amber': return '#fbbf24'
    case 'destructive': return 'var(--destructive)'
    case 'neutral': return 'var(--text-secondary)'
  }
}
