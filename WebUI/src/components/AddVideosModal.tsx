import type { FormEvent } from 'react'
import { useId, useMemo, useState } from 'react'
import { planAddVideos, type AddVideosPlan } from '../lib/addVideos'
import { useEscapeKey } from '../lib/useEscapeKey'
import FocusScope from './FocusScope'

interface Props {
  channelName: string
  /** YouTube ids already in this channel (so repeats are reported, not re-added). */
  existingYoutubeIds: string[]
  /** Called with the plan for the new videos; the caller sends them and
      shows the "Added N videos…" toast (see `useAddVideos`). */
  onAdd: (plan: AddVideosPlan) => void
  onClose: () => void
}

export default function AddVideosModal({ channelName, existingYoutubeIds, onAdd, onClose }: Props) {
  const [input, setInput] = useState('')
  const titleId = useId()

  useEscapeKey(onClose)

  // Same id rules as Swift, so "N new" here is what will actually be added.
  const plan = useMemo(() => planAddVideos(input, existingYoutubeIds), [input, existingYoutubeIds])
  const hasText = input.trim().length > 0
  const alreadyCount = plan.alreadyInChannel + plan.repeatedInPaste
  const canSubmit = plan.urls.length > 0

  const handleSubmit = (e: FormEvent) => {
    e.preventDefault()
    if (!canSubmit) return
    onAdd(plan)
    onClose()
  }

  const handlePaste = async () => {
    try {
      const text = await navigator.clipboard.readText()
      setInput(prev => prev ? prev + '\n' + text : text)
    } catch {
      // Clipboard not available
    }
  }

  return (
    // A click outside closes the sheet only while it is empty, so a stray
    // click never throws away pasted URLs.
    <FocusScope>
      <div className="modal-backdrop" onClick={hasText ? undefined : onClose} role="presentation">
        <div
          className="modal-panel"
          role="dialog"
          aria-modal="true"
          aria-labelledby={titleId}
          style={{ width: 520, padding: '28px' }}
          onClick={e => e.stopPropagation()}
        >
          {/* Header */}
          <div style={{
            display: 'flex',
            alignItems: 'flex-start',
            justifyContent: 'space-between',
            marginBottom: 20,
          }}>
            <div>
              <h2 id={titleId} style={{ fontSize: 18, marginBottom: 4 }}>Add Videos</h2>
              <p style={{ fontSize: 13, color: 'var(--text-secondary)' }}>
                Adding to <strong style={{ color: 'var(--text-primary)' }}>{channelName}</strong>
              </p>
            </div>
            <button
              type="button"
              className="lt-btn-ghost"
              aria-label="Close"
              onClick={onClose}
              style={{ padding: '6px 8px', color: 'var(--text-tertiary)' }}
            >
              <svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden>
                <path d="M3 3L13 13M13 3L3 13" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" />
              </svg>
            </button>
          </div>

          <form onSubmit={handleSubmit} style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>
            {/* URL input */}
            <div>
              <div style={{
                display: 'flex',
                alignItems: 'center',
                justifyContent: 'space-between',
                marginBottom: 8,
              }}>
                <label className="lt-label" htmlFor="add-videos-urls" style={{ marginBottom: 0 }}>YouTube URLs</label>
                <button
                  type="button"
                  className="lt-btn-ghost"
                  onClick={handlePaste}
                  style={{ padding: '3px 8px', fontSize: 12, gap: 4 }}
                >
                  <svg width="12" height="12" viewBox="0 0 12 12" fill="none">
                    <rect x="3" y="3" width="7" height="8" rx="1.5" stroke="currentColor" strokeWidth="1.3" fill="none" />
                    <path d="M2 9V2H8" stroke="currentColor" strokeWidth="1.3" strokeLinecap="round" strokeLinejoin="round" />
                  </svg>
                  Paste from clipboard
                </button>
              </div>
              <textarea
                id="add-videos-urls"
                autoFocus
                className="lt-input"
                value={input}
                onChange={e => setInput(e.target.value)}
                placeholder={"https://youtube.com/watch?v=dQw4w9WgXcQ\nhttps://youtube.com/watch?v=...\nhttps://youtu.be/..."}
                rows={8}
                style={{
                  fontFamily: 'ui-monospace, Menlo, monospace',
                  fontSize: 13,
                  lineHeight: 1.8,
                }}
              />
            </div>

            {/* Validation feedback */}
            {hasText && (
              <div role="status" style={{
                display: 'flex',
                flexWrap: 'wrap',
                gap: 12,
                padding: '10px 14px',
                borderRadius: 10,
                background: 'var(--surface-el)',
                border: '1px solid var(--border)',
              }}>
                <FeedbackDot
                  color={canSubmit ? 'var(--success)' : 'var(--text-tertiary)'}
                  glow={canSubmit ? 'rgba(52,211,153,0.5)' : undefined}
                  text={`${plan.urls.length} new video${plan.urls.length !== 1 ? 's' : ''}`}
                />
                {alreadyCount > 0 && (
                  <FeedbackDot color="var(--blue)" text={`${alreadyCount} already added`} />
                )}
                {plan.notYouTube > 0 && (
                  <FeedbackDot
                    color="var(--destructive)"
                    glow="rgba(248,113,113,0.5)"
                    text={`${plan.notYouTube} skipped (not YouTube)`}
                  />
                )}
                {plan.tooLong > 0 && (
                  <FeedbackDot
                    color="var(--destructive)"
                    glow="rgba(248,113,113,0.5)"
                    text={`${plan.tooLong} ${plan.tooLong === 1 ? 'link' : 'links'} too long to use`}
                  />
                )}
              </div>
            )}

            {/* Helper note */}
            <p style={{
              fontSize: 13,
              color: 'var(--text-tertiary)',
              lineHeight: 1.6,
            }}>
              Paste one URL per line. Supports youtube.com/watch, youtu.be/, and Shorts links.
              Videos are added right away and download on their own.
            </p>

            {/* Actions */}
            <div style={{ display: 'flex', gap: 10 }}>
              <button
                type="button"
                className="lt-btn-secondary"
                onClick={onClose}
                style={{ flex: 1, justifyContent: 'center' }}
              >
                Cancel
              </button>
              <button
                type="submit"
                className="lt-btn-primary"
                disabled={!canSubmit}
                style={{
                  flex: 2,
                  justifyContent: 'center',
                  opacity: canSubmit ? 1 : 0.4,
                  cursor: canSubmit ? 'pointer' : 'not-allowed',
                }}
              >
                <svg width="13" height="13" viewBox="0 0 13 13" fill="none" aria-hidden>
                  <path d="M6.5 1.5v7M3.5 5.5l3 3 3-3" stroke="white" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" />
                  <path d="M1.5 10.5h10" stroke="white" strokeWidth="1.6" strokeLinecap="round" />
                </svg>
                Queue {plan.urls.length} Download{plan.urls.length !== 1 ? 's' : ''}
              </button>
            </div>
          </form>
        </div>
      </div>
    </FocusScope>
  )
}

function FeedbackDot({ color, glow, text }: { color: string; glow?: string; text: string }) {
  return (
    <div style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
      <div aria-hidden style={{
        width: 8,
        height: 8,
        borderRadius: '50%',
        background: color,
        boxShadow: glow ? `0 0 6px ${glow}` : 'none',
      }} />
      <span style={{ fontSize: 13, color, fontWeight: 600 }}>{text}</span>
    </div>
  )
}
