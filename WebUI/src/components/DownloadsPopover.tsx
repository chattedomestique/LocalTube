import { useEffect, useMemo, useRef, useState, type ReactNode, type RefObject } from 'react'
import { useAppStore } from '../store'
import type { Video } from '../types'
import {
  failureNextStep,
  failureReason,
  formatClock,
  itemStatus,
} from '../lib/downloadStatus'
import { useDownloadDescription } from '../lib/useDownloadDescription'
import { Thumb } from './VideoCard'
import { StatusGlyph } from './DownloadBadge'
import CheckForVideosRow from './CheckForVideosRow'
import ToolAdviceBanner from './ToolAdviceBanner'

const MAX_UP_NEXT_ROWS = 50

interface Row {
  video: Video
  channelName: string
}

/**
 * Downloads list that hangs under the top-bar chip (ux-design R3). Fed only
 * from `state.videos` + `state.downloadGate`; "Try again" and "Remove" use
 * the existing `retryDownload` / `deleteVideo` messages. Remove asks first,
 * inline, because a delete can't be undone.
 *
 * Closes on Escape (focus goes back to the chip via `onClose`) and on a
 * click outside (`onDismiss`, no focus change).
 */
export default function DownloadsPopover({
  anchorRef,
  onClose,
  onDismiss,
  onChangeSchedule,
}: {
  anchorRef: RefObject<HTMLElement | null>
  onClose: () => void
  onDismiss: () => void
  onChangeSchedule?: () => void
}) {
  const { state, send } = useAppStore()
  const { videos, channels } = state
  const { gate, now, playing, desc, advice } = useDownloadDescription()
  const panelRef = useRef<HTMLDivElement>(null)
  const [confirmId, setConfirmId] = useState<string | null>(null)

  // Escape + outside click. Listeners live only while the popover is mounted.
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== 'Escape') return
      e.stopPropagation()
      onClose()
    }
    const onDown = (e: MouseEvent) => {
      const target = e.target as Node | null
      if (!target) return
      if (panelRef.current?.contains(target)) return
      if (anchorRef.current?.contains(target)) return // the chip toggles itself
      onDismiss()
    }
    document.addEventListener('keydown', onKey, true)
    document.addEventListener('mousedown', onDown)
    return () => {
      document.removeEventListener('keydown', onKey, true)
      document.removeEventListener('mousedown', onDown)
    }
  }, [anchorRef, onClose, onDismiss])

  // Move focus into the popover so keyboard users land in it.
  useEffect(() => {
    panelRef.current?.focus()
  }, [])

  const { active, upNext, failed } = useMemo(() => {
    const order = new Map(channels.map((c, i) => [c.id, i] as const))
    const names = new Map(channels.map(c => [c.id, c.displayName] as const))
    const act: Row[] = []
    const next: Row[] = []
    const bad: Row[] = []
    for (const [channelId, list] of Object.entries(videos)) {
      for (const video of list) {
        const row = { video, channelName: names.get(channelId) ?? '' }
        if (video.downloadState === 'downloading') act.push(row)
        else if (video.downloadState === 'queued') next.push(row)
        else if (video.downloadState === 'error') bad.push(row)
      }
    }
    const cmp = (a: Row, b: Row) => {
      const ca = order.get(a.video.channelId) ?? 0
      const cb = order.get(b.video.channelId) ?? 0
      return ca !== cb ? ca - cb : a.video.sortOrder - b.video.sortOrder
    }
    // Partly downloaded videos resume first, so show them first.
    next.sort((a, b) => (b.video.downloadProgress > 0 ? 1 : 0) - (a.video.downloadProgress > 0 ? 1 : 0) || cmp(a, b))
    return { active: act.sort(cmp), upNext: next, failed: bad.sort(cmp) }
  }, [videos, channels])

  const isEmpty = active.length === 0 && upNext.length === 0 && failed.length === 0
  const scheduleOn = gate?.scheduleEnabled ?? true

  return (
    <div
      ref={panelRef}
      role="dialog"
      aria-label="Downloads"
      tabIndex={-1}
      className="modal-panel"
      style={{
        position: 'absolute',
        top: 'calc(100% + 8px)',
        left: 0,
        zIndex: 60,
        width: 420,
        maxWidth: 'calc(100vw - 32px)',
        maxHeight: '70vh',
        overflowY: 'auto',
        borderRadius: 16,
        padding: 0,
        outline: 'none',
        animation: 'none',
        textAlign: 'left',
      }}
    >
      {/* Header */}
      <div style={{ padding: '14px 18px 12px', borderBottom: '1px solid var(--border)' }}>
        <div style={{ fontSize: 16, fontWeight: 700, color: 'var(--text-primary)' }}>Downloads</div>
        <div style={{ fontSize: 13, fontWeight: 600, color: 'var(--text-primary)', marginTop: 6 }}>{desc.title}</div>
        <div style={{ fontSize: 13, color: 'var(--text-secondary)', marginTop: 2, lineHeight: 1.45 }}>{desc.body}</div>
        {desc.check && <CheckForVideosRow check={desc.check} compact />}
        <ToolAdviceBanner advice={advice} />
      </div>

      {isEmpty && (
        <div style={{ padding: '26px 18px', textAlign: 'center' }}>
          <div style={{ fontSize: 14, color: 'var(--text-primary)' }}>No downloads waiting.</div>
          <div style={{ fontSize: 13, color: 'var(--text-secondary)', marginTop: 4 }}>
            {scheduleOn
              ? "Add videos to a channel and they'll download during the download window."
              : "Add videos to a channel and they'll download soon."}
          </div>
        </div>
      )}

      {active.length > 0 && (
        <Section title="Downloading now">
          {active.map(({ video, channelName }) => (
            <DownloadRow key={video.id} video={video} channelName={channelName}>
              <div style={{ display: 'flex', alignItems: 'center', gap: 8, marginTop: 6 }}>
                <div aria-hidden style={{ flex: 1, height: 5, borderRadius: 2, background: 'rgba(255,255,255,0.12)', overflow: 'hidden' }}>
                  <div style={{
                    height: '100%',
                    width: '100%',
                    transformOrigin: 'left center',
                    transform: `scaleX(${Math.max(0, Math.min(1, video.downloadProgress))})`,
                    background: 'var(--accent)',
                    borderRadius: 2,
                  }} />
                </div>
                <span style={{ fontSize: 13, color: 'var(--text-secondary)', minWidth: 34, textAlign: 'right' }}>
                  {Math.round(video.downloadProgress * 100)}%
                </span>
              </div>
            </DownloadRow>
          ))}
        </Section>
      )}

      {upNext.length > 0 && (
        <Section title={`Up next (${upNext.length})`}>
          {upNext.slice(0, MAX_UP_NEXT_ROWS).map(({ video, channelName }) => {
            const status = itemStatus(video, gate, now, undefined, playing)
            return (
              <DownloadRow
                key={video.id}
                video={video}
                channelName={channelName}
                right={status && (
                  <span style={{ display: 'flex', alignItems: 'center', gap: 6, fontSize: 13, color: 'var(--text-secondary)', whiteSpace: 'nowrap' }}>
                    <StatusGlyph icon={status.icon} tone={status.tone} size={13} />
                    {status.label}
                  </span>
                )}
              />
            )
          })}
          {upNext.length > MAX_UP_NEXT_ROWS && (
            <div style={{ padding: '8px 18px', fontSize: 13, color: 'var(--text-tertiary)' }}>
              …and {upNext.length - MAX_UP_NEXT_ROWS} more
            </div>
          )}
        </Section>
      )}

      {failed.length > 0 && (
        <Section title={`Needs attention (${failed.length})`}>
          {failed.map(({ video, channelName }) => (
            <DownloadRow key={video.id} video={video} channelName={channelName}>
              <div
                title={video.downloadError}
                style={{ fontSize: 13, color: '#fca5a5', marginTop: 4, lineHeight: 1.4 }}
              >
                {failureReason(video)}
              </div>
              <div style={{ fontSize: 12, color: 'var(--text-tertiary)', marginTop: 2 }}>
                {failureNextStep(video)}
              </div>
              {confirmId === video.id ? (
                <div role="group" aria-label={`Remove ${video.title}?`} style={{ display: 'flex', alignItems: 'center', gap: 8, marginTop: 8 }}>
                  <span style={{ fontSize: 13, color: 'var(--text-primary)' }}>Remove this video?</span>
                  <button
                    type="button"
                    className="lt-btn-retry"
                    style={{ fontSize: 13, padding: '4px 10px' }}
                    onClick={() => { send({ type: 'deleteVideo', payload: { videoId: video.id } }); setConfirmId(null) }}
                  >
                    Remove
                  </button>
                  <button
                    type="button"
                    className="lt-btn-xs secondary"
                    style={{ flex: 'none', fontSize: 13, padding: '4px 10px' }}
                    onClick={() => setConfirmId(null)}
                  >
                    Keep
                  </button>
                </div>
              ) : (
                <div style={{ display: 'flex', gap: 8, marginTop: 8 }}>
                  <button
                    type="button"
                    className="lt-btn-xs primary"
                    style={{ flex: 'none', fontSize: 13, padding: '5px 12px' }}
                    onClick={() => send({ type: 'retryDownload', payload: { videoId: video.id } })}
                  >
                    Try again
                  </button>
                  <button
                    type="button"
                    className="lt-btn-xs secondary"
                    style={{ flex: 'none', fontSize: 13, padding: '5px 12px' }}
                    onClick={() => setConfirmId(video.id)}
                  >
                    Remove
                  </button>
                </div>
              )}
            </DownloadRow>
          ))}
        </Section>
      )}

      {/* Footer */}
      <div style={{
        display: 'flex',
        alignItems: 'center',
        justifyContent: 'space-between',
        gap: 12,
        padding: '12px 18px',
        borderTop: '1px solid var(--border)',
        fontSize: 13,
        color: 'var(--text-secondary)',
      }}>
        <span>
          {gate && gate.scheduleEnabled
            ? `Download window: ${formatClock(gate.windowStartMinute)} to ${formatClock(gate.windowEndMinute)}`
            : 'Downloads can run any time'}
        </span>
        {onChangeSchedule && (
          <button
            type="button"
            onClick={onChangeSchedule}
            style={{
              background: 'none',
              border: 'none',
              padding: 0,
              color: 'var(--accent)',
              fontSize: 13,
              fontWeight: 600,
              cursor: 'pointer',
            }}
          >
            Change…
          </button>
        )}
      </div>
    </div>
  )
}

function Section({ title, children }: { title: string; children: ReactNode }) {
  return (
    <div style={{ padding: '10px 0 4px' }}>
      <div style={{ padding: '0 18px 6px', fontSize: 12, fontWeight: 700, letterSpacing: '0.05em', textTransform: 'uppercase', color: 'var(--text-secondary)' }}>
        {title}
      </div>
      {children}
    </div>
  )
}

function DownloadRow({
  video,
  channelName,
  right,
  children,
}: {
  video: Video
  channelName: string
  right?: ReactNode
  children?: ReactNode
}) {
  return (
    <div style={{ display: 'flex', gap: 12, padding: '8px 18px', alignItems: 'flex-start' }}>
      <div style={{
        width: 64,
        height: 36,
        borderRadius: 6,
        overflow: 'hidden',
        background: 'var(--surface-el)',
        flexShrink: 0,
      }}>
        {video.thumbnailPath && (
          <Thumb video={video} style={{ width: '100%', height: '100%', objectFit: 'cover' }} />
        )}
      </div>
      <div style={{ flex: 1, minWidth: 0 }}>
        <div style={{ display: 'flex', alignItems: 'baseline', justifyContent: 'space-between', gap: 10 }}>
          <div
            title={video.title}
            style={{
              fontSize: 14,
              fontWeight: 500,
              color: 'var(--text-primary)',
              overflow: 'hidden',
              textOverflow: 'ellipsis',
              whiteSpace: 'nowrap',
              minWidth: 0,
            }}
          >
            {video.title}
          </div>
          {right}
        </div>
        {channelName && (
          <div style={{ fontSize: 12, color: 'var(--text-tertiary)', marginTop: 1 }}>{channelName}</div>
        )}
        {children}
      </div>
    </div>
  )
}
