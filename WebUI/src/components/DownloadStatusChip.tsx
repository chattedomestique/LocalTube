import { useCallback, useRef, useState } from 'react'
import { toneColor } from '../lib/downloadStatus'
import { useDownloadDescription } from '../lib/useDownloadDescription'
import { StatusGlyph } from './DownloadBadge'
import DownloadsPopover from './DownloadsPopover'

/**
 * Top-bar download status for parents (ux-design R3). Replaces the old
 * spinner + percentage chip. Hidden when there is nothing to say (gate
 * open/closed with nothing waiting and nothing failed). Click opens the
 * Downloads popover. Never mounted for the child viewer.
 */
export default function DownloadStatusChip({
  onChangeSchedule,
}: {
  /** Shown as a "Change…" link in the popover footer when provided. */
  onChangeSchedule?: () => void
}) {
  const { desc } = useDownloadDescription()
  const [open, setOpen] = useState(false)
  const wrapRef = useRef<HTMLDivElement>(null)
  const chipRef = useRef<HTMLButtonElement>(null)
  const failedRef = useRef<HTMLButtonElement>(null)
  const lastTrigger = useRef<'chip' | 'failed'>('chip')

  // Return focus to whichever control opened the popover.
  const close = useCallback(() => {
    setOpen(false)
    const el = lastTrigger.current === 'failed' ? failedRef.current : chipRef.current
    el?.focus()
  }, [])
  // Outside click: just close, never steal focus from what was clicked.
  const dismiss = useCallback(() => setOpen(false), [])

  // The chip disappears when the queue drains. `open` must not outlive it, or
  // the popover would re-open by itself (and take focus) the next time the
  // chip comes back.
  const visible = !!(desc.chip || desc.failedLabel)
  if (!visible && open) setOpen(false)
  if (!visible) return null

  const toggle = (which: 'chip' | 'failed') => {
    lastTrigger.current = which
    setOpen(o => !o)
  }

  const a11y = `Downloads: ${desc.title}. ${desc.body}`

  return (
    <div ref={wrapRef} style={{ position: 'relative', display: 'flex', alignItems: 'center', gap: 6 }}>
      {desc.chip && (
        <button
          ref={chipRef}
          type="button"
          onClick={() => toggle('chip')}
          aria-haspopup="dialog"
          aria-expanded={open}
          aria-label={a11y}
          title={`${desc.title}. ${desc.body}`}
          style={{
            display: 'flex',
            alignItems: 'center',
            gap: 7,
            height: 28,
            padding: '0 11px',
            borderRadius: 99,
            background: 'var(--surface-el)',
            border: '1px solid var(--border)',
            color: desc.tone === 'accent' ? 'var(--text-primary)' : 'var(--text-secondary)',
            fontSize: 13,
            fontWeight: 600,
            whiteSpace: 'nowrap',
            cursor: 'pointer',
          }}
        >
          <StatusGlyph icon={desc.chip.icon} tone={desc.tone} size={14} />
          <span style={{ color: desc.tone === 'amber' ? toneColor('amber') : undefined }}>{desc.chip.text}</span>
        </button>
      )}
      {desc.failedLabel && (
        <button
          ref={failedRef}
          type="button"
          onClick={() => toggle('failed')}
          aria-haspopup="dialog"
          aria-expanded={open}
          aria-label={`${desc.failedLabel}. Show downloads that need attention.`}
          title="Some videos couldn't be downloaded"
          style={{
            display: 'flex',
            alignItems: 'center',
            height: 28,
            padding: '0 11px',
            borderRadius: 99,
            background: 'rgba(248,113,113,0.12)',
            border: '1px solid rgba(248,113,113,0.32)',
            color: 'var(--destructive)',
            fontSize: 13,
            fontWeight: 600,
            whiteSpace: 'nowrap',
            cursor: 'pointer',
          }}
        >
          {desc.failedLabel}
        </button>
      )}
      {open && (
        <DownloadsPopover
          anchorRef={wrapRef}
          onClose={close}
          onDismiss={dismiss}
          onChangeSchedule={onChangeSchedule ? () => { setOpen(false); onChangeSchedule() } : undefined}
        />
      )}
    </div>
  )
}
