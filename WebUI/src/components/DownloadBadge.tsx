import type { CSSProperties } from 'react'
import type { DownloadGateInfo, Video } from '../types'
import {
  failureNextStep,
  itemStatus,
  toneColor,
  type StatusIcon,
  type StatusTone,
} from '../lib/downloadStatus'
import { useNow } from '../lib/useNow'

/** Small status glyph shared by the chip, the popover and the card overlay. */
export function StatusGlyph({
  icon,
  tone,
  size = 16,
}: {
  icon: StatusIcon
  tone: StatusTone
  size?: number
}) {
  const color = toneColor(tone)
  const common = { width: size, height: size, 'aria-hidden': true as const, focusable: false as const }
  switch (icon) {
    case 'spinner':
      return (
        <svg {...common} className="spinner" viewBox="0 0 16 16" fill="none">
          <circle cx="8" cy="8" r="6" stroke="rgba(255,255,255,0.2)" strokeWidth="2" />
          <path d="M8 2A6 6 0 0 1 14 8" stroke={color} strokeWidth="2" strokeLinecap="round" />
        </svg>
      )
    case 'moon':
      return (
        <svg {...common} viewBox="0 0 16 16" fill="none">
          <path d="M13 9.6A5.6 5.6 0 0 1 6.4 3 5.6 5.6 0 1 0 13 9.6Z" stroke={color} strokeWidth="1.5" strokeLinejoin="round" />
        </svg>
      )
    case 'pause':
      return (
        <svg {...common} viewBox="0 0 16 16" fill="none">
          <rect x="4" y="3" width="3" height="10" rx="1" fill={color} />
          <rect x="9" y="3" width="3" height="10" rx="1" fill={color} />
        </svg>
      )
    case 'warning':
      return (
        <svg {...common} viewBox="0 0 16 16" fill="none">
          <path d="M8 2L14.5 13.5H1.5L8 2Z" stroke={color} strokeWidth="1.5" strokeLinejoin="round" />
          <path d="M8 6.5V9.5" stroke={color} strokeWidth="1.5" strokeLinecap="round" />
          <circle cx="8" cy="11.6" r="0.8" fill={color} />
        </svg>
      )
    case 'clock':
      return (
        <svg {...common} viewBox="0 0 16 16" fill="none">
          <circle cx="8" cy="8" r="6" stroke={color} strokeWidth="1.5" />
          <path d="M8 4.6V8L10.3 9.4" stroke={color} strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
        </svg>
      )
    case 'dots':
      return (
        <svg {...common} viewBox="0 0 16 16" fill="none">
          <circle cx="3.5" cy="8" r="1.4" fill={color} />
          <circle cx="8" cy="8" r="1.4" fill={color} />
          <circle cx="12.5" cy="8" r="1.4" fill={color} />
        </svg>
      )
    case 'alert':
      return (
        <svg {...common} viewBox="0 0 16 16" fill="none">
          <circle cx="8" cy="8" r="6.2" stroke={color} strokeWidth="1.5" />
          <path d="M8 4.8V8.4" stroke={color} strokeWidth="1.5" strokeLinecap="round" />
          <circle cx="8" cy="11" r="0.8" fill={color} />
        </svg>
      )
    case 'check':
      return (
        <svg {...common} viewBox="0 0 16 16" fill="none">
          <path d="M3.5 8.5L6.5 11.5L12.5 4.5" stroke={color} strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" />
        </svg>
      )
  }
}

/**
 * The text/icon overlay laid over a not-yet-ready video thumbnail
 * (ux-design R4). Parent surfaces only: VideoCard renders this for the
 * admin / edit layer and renders nothing at all for the child viewer.
 * Absolutely positioned — the parent must be `position: relative`.
 */
export default function DownloadBadge({
  video,
  gate,
  playing,
  onRetry,
  onRemove,
}: {
  video: Video
  gate: DownloadGateInfo | undefined
  /** A video is playing right now (the store's `nowPlayingVideoId`). */
  playing?: boolean
  onRetry?: () => void
  onRemove?: () => void
}) {
  const now = useNow()
  const status = itemStatus(video, gate, now, undefined, playing)
  if (!status) return null

  const isError = video.downloadState === 'error'
  const color = toneColor(status.tone)

  const overlay: CSSProperties = {
    position: 'absolute',
    inset: 0,
    background: `rgba(0,0,0,${status.overlay})`,
    display: 'flex',
    flexDirection: 'column',
    alignItems: 'center',
    justifyContent: 'center',
    gap: 8,
    padding: 12,
    textAlign: 'center',
  }

  const pct = Math.max(0, Math.min(1, status.progress ?? 0))

  return (
    // Not a live region: a grid of 50 queued thumbnails would announce 50
    // changes at once. The Downloads status card is the one live region.
    <div style={overlay}>
      <StatusGlyph icon={status.icon} tone={status.tone} size={isError ? 28 : 30} />
      <span style={{ fontSize: 15, fontWeight: 600, color: isError ? '#fca5a5' : 'rgba(255,255,255,0.92)', lineHeight: 1.25 }}>
        {status.label}
      </span>
      {status.progress !== undefined && (
        <div
          aria-hidden
          style={{ width: 120, maxWidth: '80%', height: 5, background: 'rgba(255,255,255,0.15)', borderRadius: 2, overflow: 'hidden' }}
        >
          <div style={{
            height: '100%',
            width: '100%',
            transformOrigin: 'left center',
            transform: `scaleX(${pct})`,
            background: `linear-gradient(90deg, ${color}, var(--accent-hover))`,
            borderRadius: 2,
            transition: 'transform 300ms ease',
          }} />
        </div>
      )}
      {status.detail && (
        <span
          title={isError ? video.downloadError : undefined}
          style={{
            fontSize: 13,
            lineHeight: 1.35,
            color: isError ? '#fca5a5' : 'rgba(255,255,255,0.7)',
            display: '-webkit-box',
            WebkitLineClamp: 2,
            WebkitBoxOrient: 'vertical',
            overflow: 'hidden',
            maxWidth: '100%',
          }}
        >
          {status.detail}
        </span>
      )}
      {isError && (
        <span style={{ fontSize: 12, lineHeight: 1.3, color: 'rgba(255,255,255,0.6)', maxWidth: '100%' }}>
          {failureNextStep(video)}
        </span>
      )}
      {isError && (onRetry || onRemove) && (
        <div style={{ display: 'flex', gap: 8, marginTop: 2 }}>
          {onRetry && (
            <button
              type="button"
              className="lt-btn-retry"
              onClick={(e) => { e.stopPropagation(); onRetry() }}
              style={{ fontSize: 13 }}
            >
              Try again
            </button>
          )}
          {onRemove && (
            <button
              type="button"
              className="lt-btn-xs secondary"
              onClick={(e) => { e.stopPropagation(); onRemove() }}
              style={{ flex: 'none', fontSize: 13, padding: '5px 12px' }}
            >
              Remove
            </button>
          )}
        </div>
      )}
    </div>
  )
}
