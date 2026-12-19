import { memo, useLayoutEffect, useRef, type ReactNode } from 'react'
import type { Video } from '../types'
import { thumbUrl } from '../utils'
import { useAppStore } from '../store'
import DownloadBadge from './DownloadBadge'
import { activateOnKey } from '../lib/a11y'

/**
 * Thumbnail with an eager off-thread decode on mount.
 *
 * The previous "blinking as we scroll" was decoder lag, not decode-time
 * fade absence: browsers defer decoding off-screen images even with
 * loading="eager", so as scroll exposes a thumbnail the decoder runs at
 * that moment and pixels appear with a perceptible pop. A JS fade-in
 * actually made things worse — it exposed a 280 ms gray placeholder
 * before fading in, and stacked with the .reveal card-level fade.
 *
 * The real fix is HTMLImageElement.decode(): call it immediately on
 * mount and the browser eagerly decodes the image on a worker, so by
 * the time the user scrolls the card into view the pixels are ready
 * and the img element paints them on the next frame with no pop.
 *
 * No state, no transitions, no re-renders — the decode call is
 * fire-and-forget. The img element is otherwise identical to a plain
 * <img>; the wrapping .reveal card animation still does the
 * mount-time fade.
 */
export function Thumb({ video, style, className }: {
  video: Pick<Video, 'thumbnailPath' | 'thumbnailVersion'>
  style?: React.CSSProperties
  className?: string
}) {
  const url = thumbUrl(video)
  const imgRef = useRef<HTMLImageElement>(null)

  useLayoutEffect(() => {
    const img = imgRef.current
    if (!img) return
    // .decode() returns a promise that resolves when the image is loaded
    // AND decoded and ready for paint. Calling it without awaiting still
    // schedules the decode eagerly — by the time the img is scrolled
    // into view, it's already decoded so painting is instant.
    img.decode().catch(() => { /* ignore — onError handles real failures */ })
  }, [url])

  if (!url) return null

  return (
    <img
      ref={imgRef}
      src={url}
      alt=""
      className={className}
      loading="eager"
      decoding="async"
      onError={(e) => { (e.target as HTMLImageElement).style.display = 'none' }}
      style={style}
    />
  )
}

interface Props {
  video: Video
  isEditorMode: boolean
  isActiveDownload?: boolean
  /** undefined = no profile context (no heart shown). */
  isFavorite?: boolean
  /** When true, shows the "+ add to queue" button (edit layer only). */
  showAddToQueue?: boolean
  /** True if this video is already in the active queue (button shows ✓). */
  isInQueue?: boolean
  onPlay: () => void
  onDelete?: () => void
  onRetry?: () => void
  onToggleFavorite?: () => void
  onAddToQueue?: () => void
}

/** Props for the shared card body: `Props` plus the download status overlay
    that only parent-facing surfaces ever pass. */
interface BodyProps extends Props {
  statusOverlay?: ReactNode
}

function formatDuration(seconds: number): string {
  if (!seconds || seconds <= 0) return ''
  const total = Math.floor(seconds)
  const h = Math.floor(total / 3600)
  const m = Math.floor((total % 3600) / 60)
  const s = Math.floor(total % 60)
  if (h > 0) {
    return `${h}:${m.toString().padStart(2, '0')}:${s.toString().padStart(2, '0')}`
  }
  return `${m}:${s.toString().padStart(2, '0')}`
}

function VideoCardBody({
  video,
  isEditorMode,
  isFavorite,
  showAddToQueue,
  isInQueue,
  onPlay,
  onDelete,
  onToggleFavorite,
  onAddToQueue,
  statusOverlay,
}: BodyProps) {
  const isReady = video.downloadState === 'ready'
  const hasIssue = !isReady
  const duration = formatDuration(video.durationSeconds)
  const resume = video.resumePositionSeconds > 5

  return (
    <div
      className={isReady ? 'lt-video-card' : undefined}
      onClick={isReady ? onPlay : undefined}
      // Keyboard / remote: focusable, announced as a button, Enter or Space plays.
      role={isReady ? 'button' : undefined}
      tabIndex={isReady ? 0 : undefined}
      aria-label={isReady ? video.title : undefined}
      onKeyDown={isReady ? activateOnKey(onPlay) : undefined}
      style={{
        display: 'flex',
        flexDirection: 'column',
        borderRadius: 18,
        overflow: 'hidden',
        background: 'rgba(22,22,27,0.95)',
        border: '0.5px solid rgba(255,255,255,0.13)',
        cursor: isReady ? 'pointer' : 'default',
        position: 'relative',
        boxShadow: '0 4px 16px rgba(0,0,0,0.35), 0 1px 4px rgba(0,0,0,0.2)',
      }}
    >
      {/* Thumbnail area */}
      <div style={{
        position: 'relative',
        aspectRatio: '16/9',
        overflow: 'hidden',
        background: 'var(--surface-el)',
        flexShrink: 0,
      }}>
        {video.thumbnailPath ? (
          <Thumb
            video={video}
            className="lt-thumb"
            style={{
              width: '100%',
              height: '100%',
              objectFit: 'cover',
            }}
          />
        ) : (
          <div style={{
            width: '100%',
            height: '100%',
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'center',
            background: 'linear-gradient(135deg, var(--surface-el) 0%, #1e1e28 100%)',
          }}>
            <svg width="32" height="32" viewBox="0 0 32 32" fill="none">
              <rect x="2" y="5" width="28" height="22" rx="4" stroke="var(--text-tertiary)" strokeWidth="1.5" fill="none" />
              <polygon points="12,11 23,16 12,21" fill="var(--text-tertiary)" />
            </svg>
          </div>
        )}

        {/* Download status — parent-facing surfaces only (R4). The child
            viewer never gets an overlay (the card is not rendered at all). */}
        {statusOverlay}

        {/* Add-to-queue button — top-right. Edit layer only (adults
            curate). Shows + normally, ✓ when the video is already in
            the active queue. */}
        {showAddToQueue && isReady && (
          <button
            type="button"
            onClick={(e) => { e.stopPropagation(); onAddToQueue?.() }}
            aria-label={isInQueue ? 'In queue' : 'Add to queue'}
            title={isInQueue ? 'In queue' : 'Add to queue'}
            style={{
              position: 'absolute',
              top: 8,
              right: 8,
              width: 34,
              height: 34,
              borderRadius: '50%',
              background: isInQueue ? 'rgba(52,211,153,0.92)' : 'rgba(0,0,0,0.55)',
              border: `1px solid ${isInQueue ? 'rgba(255,255,255,0.4)' : 'rgba(255,255,255,0.18)'}`,
              backdropFilter: 'blur(10px)',
              WebkitBackdropFilter: 'blur(10px)',
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'center',
              cursor: 'pointer',
              padding: 0,
              zIndex: 2,
              transition: 'background 180ms ease, transform 180ms cubic-bezier(0.25,1,0.5,1)',
            }}
            onMouseEnter={e => { e.currentTarget.style.transform = 'scale(1.10)' }}
            onMouseLeave={e => { e.currentTarget.style.transform = 'scale(1)' }}
          >
            {isInQueue ? (
              <svg width="16" height="16" viewBox="0 0 16 16" fill="none">
                <path d="M3.5 8.5L6.5 11.5L12.5 5" stroke="white" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" />
              </svg>
            ) : (
              <svg width="16" height="16" viewBox="0 0 16 16" fill="none">
                <path d="M8 3.5V12.5M3.5 8H12.5" stroke="white" strokeWidth="1.8" strokeLinecap="round" />
              </svg>
            )}
          </button>
        )}

        {/* Favorite heart — top-left, only when a profile context is
            present (i.e. activeProfileId set). Doesn't show in editor
            mode (no profile selected). Click toggles for the active
            profile; two profiles maintain independent favorites. */}
        {isFavorite !== undefined && isReady && (
          <button
            type="button"
            onClick={(e) => { e.stopPropagation(); onToggleFavorite?.() }}
            aria-label={isFavorite ? 'Unfavorite' : 'Favorite'}
            title={isFavorite ? 'Unfavorite' : 'Favorite'}
            style={{
              position: 'absolute',
              top: 8,
              left: 8,
              width: 34,
              height: 34,
              borderRadius: '50%',
              background: isFavorite ? 'rgba(248,113,113,0.92)' : 'rgba(0,0,0,0.55)',
              border: `1px solid ${isFavorite ? 'rgba(255,255,255,0.4)' : 'rgba(255,255,255,0.18)'}`,
              backdropFilter: 'blur(10px)',
              WebkitBackdropFilter: 'blur(10px)',
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'center',
              cursor: 'pointer',
              padding: 0,
              transition: 'background 180ms ease, transform 180ms cubic-bezier(0.25,1,0.5,1), border-color 180ms ease',
              zIndex: 2,
            }}
            onMouseEnter={e => { e.currentTarget.style.transform = 'scale(1.10)' }}
            onMouseLeave={e => { e.currentTarget.style.transform = 'scale(1)' }}
          >
            <svg width="17" height="17" viewBox="0 0 17 17" fill="none">
              <path
                d="M8.5 14.5S2 11 2 6.5C2 4.6 3.6 3 5.5 3c1.3 0 2.4.7 3 1.7C9.1 3.7 10.2 3 11.5 3 13.4 3 15 4.6 15 6.5c0 4.5-6.5 8-6.5 8z"
                fill={isFavorite ? 'white' : 'none'}
                stroke={isFavorite ? 'white' : 'rgba(255,255,255,0.92)'}
                strokeWidth="1.6"
                strokeLinejoin="round"
              />
            </svg>
          </button>
        )}

        {/* Hover play button — CSS-driven visibility via .lt-play-btn */}
        {isReady && !isEditorMode && (
          <div style={{
            position: 'absolute',
            inset: 0,
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'center',
            pointerEvents: 'none',
          }}>
            <div
              className="lt-play-btn"
              style={{
                width: 72,
                height: 72,
                borderRadius: '50%',
                display: 'flex',
                alignItems: 'center',
                justifyContent: 'center',
                cursor: 'pointer',
                pointerEvents: 'auto',
              }}
            >
              <svg width="22" height="22" viewBox="0 0 16 16" fill="none">
                <polygon points="5,3 14,8 5,13" fill="white" />
              </svg>
            </div>
          </div>
        )}

        {/* Duration badge */}
        {duration && isReady && (
          <div style={{
            position: 'absolute',
            bottom: 7,
            right: 7,
            background: 'rgba(0,0,0,0.65)',
            border: '0.5px solid rgba(255,255,255,0.14)',
            borderRadius: 8,
            padding: '4px 10px',
            fontSize: 15,
            fontWeight: 700,
            color: 'white',
            letterSpacing: '0.02em',
            pointerEvents: 'none',
          }}>
            {duration}
          </div>
        )}

        {/* Resume position bar */}
        {isReady && resume && (
          <div style={{
            position: 'absolute',
            bottom: 0,
            left: 0,
            right: 0,
            height: 3,
            background: 'rgba(255,255,255,0.15)',
            pointerEvents: 'none',
          }}>
            <div style={{
              height: '100%',
              width: `${Math.min((video.resumePositionSeconds / video.durationSeconds) * 100, 100)}%`,
              background: 'var(--accent)',
            }} />
          </div>
        )}

        {/* Editor delete overlay */}
        {isEditorMode && onDelete && isReady && (
          <div className="lt-editor-overlay" style={{
            position: 'absolute',
            inset: 0,
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'center',
            background: 'rgba(0,0,0,0.4)',
            opacity: 0,
            transition: 'opacity 140ms ease',
            pointerEvents: 'none',
          }}>
            <button
              className="lt-btn-retry"
              onClick={(e) => { e.stopPropagation(); onDelete?.() }}
              style={{
                display: 'flex',
                alignItems: 'center',
                gap: 6,
                padding: '12px 20px',
                borderRadius: 12,
                background: 'rgba(248,113,113,0.2)',
                border: '1px solid rgba(248,113,113,0.4)',
                color: 'var(--destructive)',
                fontSize: 16,
                fontWeight: 600,
                cursor: 'pointer',
                pointerEvents: 'auto',
              }}
            >
              <svg width="18" height="18" viewBox="0 0 13 13" fill="none">
                <path d="M2 3.5H11M4.5 3.5V2.5A1 1 0 0 1 5.5 1.5H7.5A1 1 0 0 1 8.5 2.5V3.5M5 6V10M8 6V10" stroke="currentColor" strokeWidth="1.3" strokeLinecap="round" strokeLinejoin="round" />
                <path d="M3 3.5L3.5 11H9.5L10 3.5" stroke="currentColor" strokeWidth="1.3" strokeLinecap="round" strokeLinejoin="round" />
              </svg>
              Delete
            </button>
          </div>
        )}
      </div>

      {/* Info area — compact: just title + optional resume marker */}
      <div style={{ padding: '10px 14px 12px' }}>
        <p style={{
          fontSize: 17,
          fontWeight: 500,
          color: hasIssue ? 'var(--text-secondary)' : 'var(--text-primary)',
          lineHeight: 1.35,
          letterSpacing: '-0.01em',
          margin: 0,
        }} className="line-clamp-2">
          {video.title}
        </p>
        {resume && isReady && (
          <p style={{
            fontSize: 14,
            color: 'var(--blue)',
            fontWeight: 500,
            margin: '6px 0 0',
          }}>
            Resume at {formatDuration(video.resumePositionSeconds)}
          </p>
        )}
      </div>
    </div>
  )
}

/** Not-ready video. Only the parent (Admin or the profile edit layer) gets
 *  to see a download state; for the child viewer nothing is rendered, so no
 *  progress, failure or "waiting" text ever reaches the family TV. This is
 *  the only part of the card that reads the store, so ready cards keep their
 *  custom memo comparator. */
function PendingVideoCard(props: Props) {
  const { state } = useAppStore()
  const { downloadGate: gate } = state
  const parentView = props.isEditorMode || state.appMode === 'editor' || (state.isEditing && !!state.activeProfileId)
  if (!parentView) return null

  // `isActiveDownload` can lag a pause by a tick; only believe it while the
  // gate is open (or unknown on an older Swift build).
  const live = props.isActiveDownload === true
    && props.video.downloadState === 'queued'
    && (!gate || gate.kind === 'open')
  const video: Video = live ? { ...props.video, downloadState: 'downloading' } : props.video

  return (
    <VideoCardBody
      {...props}
      video={video}
      statusOverlay={(
        <DownloadBadge
          video={video}
          gate={gate}
          playing={state.nowPlayingVideoId !== undefined}
          onRetry={props.onRetry}
          onRemove={props.onDelete}
        />
      )}
    />
  )
}

function VideoCard(props: Props) {
  if (props.video.downloadState !== 'ready') return <PendingVideoCard {...props} />
  return <VideoCardBody {...props} />
}

// Only re-render when the video data itself or editor/active state changes.
// Callback refs (onPlay/onDelete/onRetry) are new arrows every parent render
// but stable in behaviour — excluding them prevents 16 cards re-rendering on
// every download progress tick.
export default memo(VideoCard, (prev, next) =>
  prev.video === next.video &&
  prev.isEditorMode === next.isEditorMode &&
  prev.isActiveDownload === next.isActiveDownload &&
  prev.isFavorite === next.isFavorite &&
  prev.showAddToQueue === next.showAddToQueue &&
  prev.isInQueue === next.isInQueue
)
