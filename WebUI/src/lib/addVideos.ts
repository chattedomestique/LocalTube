// Pure helpers for the "Add Videos" flow: which pasted lines are YouTube
// video links, which of those are really new, and the toast that tells the
// parent what happened (and when the downloads will start).
//
// The id rules mirror Swift's `String.youtubeVideoId` so the number shown
// here is the number Swift will actually add: a `v=` query value, or the last
// path component of `/shorts/<id>` or of a `youtu.be/<id>` URL, and the id
// must be exactly 11 characters of [A-Za-z0-9_-].

import type { DownloadGateInfo, ToastKind } from '../types'
import { formatOpensAt } from './downloadStatus'

const VIDEO_ID = /^[A-Za-z0-9_-]{11}$/

/** Swift's `addVideoURLs` handler accepts at most this many URLs per message
 *  (M11); longer pastes are sent in several messages so none is dropped. */
export const MAX_URLS_PER_MESSAGE = 50

/** Swift's `BridgeInputLimits.acceptableVideoURL` silently drops a pasted
 *  line that is longer than this many characters (grapheme clusters) or that
 *  holds a control character (BA-9 / RB-7). Mirrored here so the number shown
 *  to the parent is the number Swift will really add. */
export const MAX_URL_LENGTH = 300
/** Cc (U+0000-001F, U+007F-009F) plus the line / paragraph separators. */
function hasControlCharacter(text: string): boolean {
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i)
    if (c <= 0x1f || (c >= 0x7f && c <= 0x9f) || c === 0x2028 || c === 0x2029) return true
  }
  return false
}

/** Swift's `String.count` counts grapheme clusters, never more than the UTF-16
 *  length, so a string of at most MAX_URL_LENGTH units is always fine. */
function characterCount(text: string): number {
  if (typeof Intl !== 'undefined' && typeof Intl.Segmenter === 'function') {
    return Array.from(new Intl.Segmenter(undefined, { granularity: 'grapheme' }).segment(text)).length
  }
  return Array.from(text).length
}

/** Would Swift accept this (already trimmed) line? */
export function isAcceptableUrlLength(text: string): boolean {
  // Swift also trims U+0085, which JS `trim()` leaves alone.
  const t = text.replace(/^\u0085+|\u0085+$/g, '')
  if (t === '' || hasControlCharacter(t)) return false
  return t.length <= MAX_URL_LENGTH || characterCount(t) <= MAX_URL_LENGTH
}

const HAS_SCHEME = /^[a-z][a-z0-9+.-]*:\/\//i
const BARE_YOUTUBE_HOST = /^(?:www\.|m\.)?(?:youtube\.com|youtu\.be)\//i

/** Pasted links often lack "https://". Add it for obvious YouTube hosts so
 *  Swift (which needs a host to read youtu.be links) accepts them. */
export function normalizeVideoUrl(raw: string): string {
  const text = raw.trim()
  if (!HAS_SCHEME.test(text) && BARE_YOUTUBE_HOST.test(text)) return `https://${text}`
  return text
}

function parseUrl(text: string): { url: URL; hasHost: boolean } | null {
  try {
    return { url: new URL(text), hasHost: true }
  } catch {
    // No scheme: Swift still reads a `v=` query, but there is no host to match
    // a `youtu.be/<id>` link against, so only the query / shorts paths work.
  }
  try {
    return { url: new URL(text, 'https://placeholder.invalid/'), hasHost: false }
  } catch {
    return null
  }
}

/** The 11-character video id inside a YouTube URL, or null. */
export function extractYouTubeVideoId(raw: string): string | null {
  const text = normalizeVideoUrl(raw)
  if (text === '') return null
  const parsed = parseUrl(text)
  if (!parsed) return null
  const { url, hasHost } = parsed

  const v = url.searchParams.get('v')
  if (v !== null) return VIDEO_ID.test(v) ? v : null

  // Swift's `URL.pathComponents` starts with "/" when the URL has a host, so
  // `youtu.be/<id>` already has two components there. Mirror that.
  const parts = url.pathname.split('/').filter(p => p !== '')
  const components = hasHost ? ['/', ...parts] : parts
  if (components.length >= 2) {
    const last = components[components.length - 1]
    const secondLast = components[components.length - 2]
    if (secondLast === 'shorts' || (hasHost && url.hostname === 'youtu.be')) {
      return VIDEO_ID.test(last) ? last : null
    }
  }
  return null
}

export interface AddVideosPlan {
  /** Pasted lines that are new YouTube videos for this channel, in order,
   *  de-duplicated. These are what gets sent. */
  urls: string[]
  /** Lines that are not YouTube video links. */
  notYouTube: number
  /** Links whose video is already in this channel. */
  alreadyInChannel: number
  /** Links repeated within the paste itself. */
  repeatedInPaste: number
  /** YouTube links Swift would refuse: over `MAX_URL_LENGTH` characters or
   *  holding a control character. Not sent, not counted as added. */
  tooLong: number
}

/** Splits `input` into lines and classifies each against the channel's
 *  existing YouTube ids. */
export function planAddVideos(input: string, existingIds: Iterable<string>): AddVideosPlan {
  const existing = new Set(existingIds)
  const seen = new Set<string>()
  const plan: AddVideosPlan = { urls: [], notYouTube: 0, alreadyInChannel: 0, repeatedInPaste: 0, tooLong: 0 }

  for (const line of input.split('\n')) {
    const text = line.trim()
    if (text === '') continue
    const id = extractYouTubeVideoId(text)
    if (id === null) { plan.notYouTube++; continue }
    if (existing.has(id)) { plan.alreadyInChannel++; continue }
    if (seen.has(id)) { plan.repeatedInPaste++; continue }
    // The string that is sent (with "https://" added where it was missing)
    // is what Swift measures. A refused link does not reserve its id: a
    // shorter link to the same video later in the paste still counts.
    const url = normalizeVideoUrl(text)
    if (!isAcceptableUrlLength(url)) { plan.tooLong++; continue }
    seen.add(id)
    plan.urls.push(url)
  }
  return plan
}

/** "1 link was too long to use." / "3 links were too long to use." */
export function tooLongSentence(n: number): string {
  return `${n} ${n === 1 ? 'link was' : 'links were'} too long to use.`
}

/** "2 new · 1 already added · 1 not a YouTube video" — live feedback while
 *  the parent pastes. */
export function planSummary(plan: AddVideosPlan): string {
  const parts: string[] = []
  const n = plan.urls.length
  parts.push(n === 0 ? 'No new videos' : `${n} new ${n === 1 ? 'video' : 'videos'}`)
  const dup = plan.alreadyInChannel + plan.repeatedInPaste
  if (dup > 0) parts.push(`${dup} already added`)
  if (plan.notYouTube > 0) parts.push(`${plan.notYouTube} not a YouTube video`)
  if (plan.tooLong > 0) parts.push(`${plan.tooLong} ${plan.tooLong === 1 ? 'link' : 'links'} too long to use`)
  return parts.join(' · ')
}

/** Splits URLs into messages of at most `MAX_URLS_PER_MESSAGE`. */
export function chunkUrls(urls: string[]): string[][] {
  const out: string[][] = []
  for (let i = 0; i < urls.length; i += MAX_URLS_PER_MESSAGE) {
    out.push(urls.slice(i, i + MAX_URLS_PER_MESSAGE))
  }
  return out
}

function skippedSentence(plan: AddVideosPlan): string {
  const parts: string[] = []
  const dup = plan.alreadyInChannel + plan.repeatedInPaste
  if (dup > 0) parts.push(`${dup} already added`)
  if (plan.notYouTube > 0) parts.push(`${plan.notYouTube} not a YouTube video`)
  const skipped = parts.length > 0 ? ` Skipped: ${parts.join(', ')}.` : ''
  return plan.tooLong > 0 ? `${skipped} ${tooLongSentence(plan.tooLong)}` : skipped
}

/** "at 11:00 PM" / "tomorrow at 1:00 AM" — reads after "start downloading". */
function startsPhrase(date: Date, now: Date): string {
  return formatOpensAt(date, now).replace(/^tonight /, '')
}

function parseIso(iso: string | undefined): Date | null {
  if (!iso) return null
  const t = Date.parse(iso)
  return Number.isFinite(t) ? new Date(t) : null
}

/**
 * The toast shown after the parent adds videos (ux-design 6.6). `gate` is
 * undefined on an older Swift build; the message then just says the videos
 * will download on their own.
 */
export function addVideosToast(
  plan: AddVideosPlan,
  gate: DownloadGateInfo | undefined,
  now: Date,
): { message: string; kind: ToastKind } {
  const toast = gateToast(plan, gate, now)
  // Links that were refused deserve more than a green "success" toast.
  if (plan.tooLong > 0 && (toast.kind === 'success' || toast.kind === 'info')) {
    return { message: toast.message, kind: 'warning' }
  }
  return toast
}

function gateToast(
  plan: AddVideosPlan,
  gate: DownloadGateInfo | undefined,
  now: Date,
): { message: string; kind: ToastKind } {
  const n = plan.urls.length
  const head = `Added ${n} ${n === 1 ? 'video' : 'videos'}.`
  const tail = skippedSentence(plan)

  if (!gate) return { message: `${head} They'll download automatically.${tail}`, kind: 'success' }

  const kind = gate.kind
  switch (kind) {
    case 'open':
      return { message: `${head} Downloading now.${tail}`, kind: 'success' }
    case 'outsideWindow': {
      const opens = parseIso(gate.opensAt) ?? parseIso(gate.nextOpensAt)
      const when = opens ? `They'll start downloading ${startsPhrase(opens, now)}.` : "They'll start downloading at the next download window."
      return { message: `${head} ${when}${tail}`, kind: 'success' }
    }
    case 'watching':
      return { message: `${head} Downloads are paused while a video is playing and continue afterwards.${tail}`, kind: 'info' }
    case 'libraryUnavailable':
      return { message: `${head} Downloads are paused: the library folder was not found.${tail}`, kind: 'warning' }
    case 'dependencies':
      return { message: `${head} Downloads are paused: the download tools are missing.${tail}`, kind: 'warning' }
    case 'lowDisk':
      return { message: `${head} Downloads are paused: free space is low.${tail}`, kind: 'warning' }
    default: {
      // A newer Swift build may add a gate kind this bundle has never heard of.
      const unreachable: never = kind
      void unreachable
      return { message: `${head} They'll download automatically.${tail}`, kind: 'success' }
    }
  }
}
