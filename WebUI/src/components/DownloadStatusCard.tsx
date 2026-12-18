import { useMemo } from 'react'
import { useAppStore } from '../store'
import {
  countDownloads,
  describeGate,
  describeUnknownGate,
  formatDayTime,
  toneColor,
} from '../lib/downloadStatus'
import { useNow } from '../lib/useNow'

/**
 * Live "what are downloads doing and why" card at the top of Settings →
 * Downloads (ux-design R2). It always shows the SAVED, live gate from
 * Swift — never the staged, unsaved edits below it — so the parent can
 * trust it.
 */
export default function DownloadStatusCard() {
  const { state, send } = useAppStore()
  const { downloadGate: gate, videos } = state
  const now = useNow()

  const counts = useMemo(() => countDownloads(videos), [videos])
  const desc = gate ? describeGate(gate, counts, now) : describeUnknownGate(counts)

  const finished = gate?.lastFinishedAt ? new Date(gate.lastFinishedAt) : null
  const lastLine = finished && Number.isFinite(finished.getTime())
    ? `Last download finished: ${formatDayTime(finished, now)}`
    : 'No downloads have finished yet.'

  const accent = toneColor(desc.tone)
  const action = desc.action

  return (
    <div
      role="status"
      aria-live="polite"
      style={{
        display: 'flex',
        alignItems: 'stretch',
        gap: 14,
        padding: '16px 20px',
      }}
    >
      <div aria-hidden style={{ width: 4, borderRadius: 2, background: accent, flexShrink: 0 }} />
      <div style={{ flex: 1, minWidth: 0 }}>
        <div style={{ fontSize: 15, fontWeight: 600, color: 'var(--text-primary)', lineHeight: 1.3 }}>
          {desc.title}
        </div>
        <div style={{ fontSize: 13, color: 'var(--text-secondary)', marginTop: 3, lineHeight: 1.45 }}>
          {desc.body}
        </div>
        {desc.failedLabel && (
          <div style={{ fontSize: 13, color: 'var(--destructive)', marginTop: 6 }}>
            {counts.failed} {counts.failed === 1 ? 'video' : 'videos'} couldn't be downloaded.
          </div>
        )}
        <div style={{ fontSize: 13, color: 'var(--text-tertiary)', marginTop: 6 }}>
          {lastLine}
        </div>
      </div>
      {action && (
        <div style={{ flexShrink: 0, alignSelf: 'center' }}>
          <button
            type="button"
            className="lt-btn-secondary"
            style={{ fontSize: 13 }}
            onClick={() => send({ type: action.kind })}
          >
            {action.label}
          </button>
        </div>
      )}
    </div>
  )
}
