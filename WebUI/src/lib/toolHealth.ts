// Pure helpers for the parent's tool-health messages (CG-2): how old the
// installed yt-dlp is, and whether the failures LocalTube has seen mean the
// downloader needs an update or a JavaScript runtime. No React, no DOM.
//
// All of it is for the parent (Settings and the downloads popover). A child
// never sees these screens (AC-6).

import type { Channel, Video } from '../types'

/** yt-dlp changes every few weeks; YouTube breaks old versions. */
export const YT_DLP_OLD_DAYS = 90

/** Whole UTC calendar days since the `YYYY.MM.DD[.HHMMSS]` release date in a
 *  `yt-dlp --version` string; null when it is not one. Negative for a version
 *  dated in the future (clock skew). */
export function ytDlpAgeDays(version: string | null | undefined, now: Date): number | null {
  if (!version) return null
  const m = /^(\d{4})\.(\d{2})\.(\d{2})(?!\d)/.exec(version.trim())
  if (!m) return null
  const year = Number(m[1])
  const month = Number(m[2])
  const day = Number(m[3])
  if (year < 2000 || year > 2100 || month < 1 || month > 12 || day < 1 || day > 31) return null
  const released = Date.UTC(year, month - 1, day)
  const today = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate())
  return Math.round((today - released) / 86_400_000)
}

export interface YtDlpHealth {
  /** The version to show, or null when unknown. */
  version: string | null
  ageDays: number | null
  /** Older than `YT_DLP_OLD_DAYS`. */
  old: boolean
  /** "yt-dlp is 120 days old - an update is recommended", when `old`. */
  warning: string | null
}

export function ytDlpHealth(version: string | null | undefined, now: Date): YtDlpHealth {
  const shown = version && version.trim() ? version.trim() : null
  const ageDays = ytDlpAgeDays(shown, now)
  const old = ageDays !== null && ageDays > YT_DLP_OLD_DAYS
  return {
    version: shown,
    ageDays,
    old,
    warning: old ? `yt-dlp is ${ageDays} days old - an update is recommended` : null,
  }
}

// ─── What the failures say ─────────────────────────────────────────────────
export type ToolAdviceKind = 'outdated' | 'jsRuntime'

export interface ToolAdvice {
  kind: ToolAdviceKind
  /** The sentence in parts so the UI can set the command in monospace. */
  lead: string
  command: string
  tail: string
  /** The whole sentence, `lead + command + tail`. */
  text: string
}

const OUTDATED_SIGNATURES = ['unable to extract', 'requested format is not available', 'sign in to confirm']

function advice(kind: ToolAdviceKind, lead: string, command: string, tail: string): ToolAdvice {
  return { kind, lead, command, tail, text: `${lead}${command}${tail}` }
}

function classify(text: string | null | undefined): ToolAdviceKind | null {
  const t = (text ?? '').toLowerCase()
  if (!t) return null
  if (t.includes('javascript runtime')) return 'jsRuntime'
  if (OUTDATED_SIGNATURES.some(sig => t.includes(sig))) return 'outdated'
  return null
}

/**
 * Looks at every failed (or waiting to retry) video and every source channel's
 * last check error. A missing JavaScript runtime is a different fix from an old
 * yt-dlp and is reported alone when both appear; null when neither does.
 */
export function toolAdvice(
  videos: Record<string, readonly Video[]>,
  channels: readonly Pick<Channel, 'type' | 'lastSyncError'>[],
): ToolAdvice | null {
  let outdated = false
  let jsRuntime = false
  const note = (kind: ToolAdviceKind | null) => {
    if (kind === 'jsRuntime') jsRuntime = true
    else if (kind === 'outdated') outdated = true
  }
  for (const list of Object.values(videos)) {
    for (const v of list) {
      if (v.downloadState === 'ready') continue
      // A bot check ("sign in to confirm") is YouTube rate limiting, not an old
      // yt-dlp, so for a video only Swift's own `toolOutdated` verdict counts;
      // the one thing its text can still add is the missing JavaScript runtime.
      if (classify(v.downloadError) === 'jsRuntime') note('jsRuntime')
      else if (v.downloadErrorKind === 'toolOutdated') note('outdated')
    }
  }
  for (const c of channels) {
    if (c.type === 'source') note(classify(c.lastSyncError))
  }
  if (jsRuntime) {
    return advice('jsRuntime', 'yt-dlp needs a JavaScript runtime. In Terminal run: ', 'brew install deno', '')
  }
  if (outdated) {
    return advice('outdated', 'yt-dlp looks out of date. In Terminal run: ', 'brew upgrade yt-dlp', ' - then press Try again.')
  }
  return null
}
