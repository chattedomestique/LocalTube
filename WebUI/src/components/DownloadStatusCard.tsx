import { useAppStore } from '../store'
import {
  formatDayTime,
  latestFinishedAt,
  toneColor,
} from '../lib/downloadStatus'
import { useDownloadDescription } from '../lib/useDownloadDescription'
import CheckForVideosRow from './CheckForVideosRow'
import ToolAdviceBanner from './ToolAdviceBanner'

/**
 * Live "what are downloads doing and why" card at the top of Settings →
 * Downloads (ux-design R2). It always shows the SAVED, live gate from
 * Swift — never the staged, unsaved edits below it — so the parent can
 * trust it.
 */
export default function DownloadStatusCard() {
  const { state, send } = useAppStore()
  const { gate, counts, now, desc, advice } = useDownloadDescription()

  // Swift only remembers the last finish until it quits; fall back to the
  // newest finished video so a relaunch never claims nothing ever finished.
  const finished = latestFinishedAt(gate, state.videos)
  const lastLine = finished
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
        {desc.check && <CheckForVideosRow check={desc.check} />}
        <ToolAdviceBanner advice={advice} />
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
