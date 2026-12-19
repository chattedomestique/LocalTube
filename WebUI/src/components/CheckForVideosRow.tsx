import { useEffect, useRef, useState } from 'react'
import { useAppStore } from '../store'
import { toneColor, type CheckView } from '../lib/downloadStatus'

/** How long the button stays "Checking…" after a press if Swift has not yet
 *  reported a channel as syncing (it replies with a toast if it refuses). */
const PRESSED_MS = 4_000

/**
 * "Last checked for new videos: ..." plus the "Check for new videos now" /
 * "Check again" button (CG-1, CG-3). Used by the Settings status card and the
 * Downloads popover, both parent-only. The button sends the single
 * `syncAllChannels` message: Swift checks the channels one after another, so
 * the page never starts one listing per channel.
 */
export default function CheckForVideosRow({ check, compact = false }: { check: CheckView; compact?: boolean }) {
  const { state, send } = useAppStore()
  const [pressed, setPressed] = useState(false)
  const timerRef = useRef<number | undefined>(undefined)

  // The reset timer must not outlive the row.
  useEffect(() => () => window.clearTimeout(timerRef.current), [])

  const busy = pressed || state.syncingChannelIds.length > 0
  const press = () => {
    setPressed(true)
    window.clearTimeout(timerRef.current)
    timerRef.current = window.setTimeout(() => setPressed(false), PRESSED_MS)
    send({ type: 'syncAllChannels' })
  }

  return (
    <div style={{ marginTop: compact ? 8 : 6 }}>
      <div style={{ fontSize: 13, color: 'var(--text-tertiary)' }}>{check.lastLine}</div>
      {check.problem && (
        <div style={{ fontSize: 13, color: toneColor('amber'), marginTop: 6, lineHeight: 1.45 }}>
          <div style={{ fontWeight: 600 }}>{check.problem.title}</div>
          <div>{check.problem.body}</div>
        </div>
      )}
      <button
        type="button"
        className={compact ? 'lt-btn-xs secondary' : 'lt-btn-secondary'}
        style={compact ? { flex: 'none', fontSize: 13, padding: '5px 12px', marginTop: 8 } : { fontSize: 13, marginTop: 8 }}
        disabled={busy}
        onClick={press}
      >
        {busy ? 'Checking…' : check.buttonLabel}
      </button>
    </div>
  )
}
