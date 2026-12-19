import { useEffect, useId, useRef, type KeyboardEvent, type ReactNode } from 'react'
import { useEscapeKey } from '../lib/useEscapeKey'

/**
 * Confirmation sheet for destructive actions. The safe choice is the default:
 * focus starts on Cancel, Escape and a click outside both cancel, and Tab
 * stays inside the sheet. Focus returns to whatever opened it.
 */
export default function ConfirmDialog({
  title,
  children,
  confirmLabel,
  cancelLabel = 'Cancel',
  destructive = true,
  onConfirm,
  onCancel,
}: {
  title: string
  children?: ReactNode
  confirmLabel: string
  cancelLabel?: string
  destructive?: boolean
  onConfirm: () => void
  onCancel: () => void
}) {
  const titleId = useId()
  const bodyId = useId()
  const panelRef = useRef<HTMLDivElement>(null)
  const cancelRef = useRef<HTMLButtonElement>(null)

  useEscapeKey(onCancel)

  // Cancel gets focus; whatever had it before gets it back on close.
  useEffect(() => {
    const previous = document.activeElement instanceof HTMLElement ? document.activeElement : null
    cancelRef.current?.focus()
    return () => {
      if (previous && previous.isConnected) previous.focus()
    }
  }, [])

  // Keep Tab / Shift+Tab inside the two buttons.
  const trapTab = (e: KeyboardEvent<HTMLDivElement>) => {
    if (e.key !== 'Tab') return
    const buttons = panelRef.current?.querySelectorAll<HTMLButtonElement>('button:not([disabled])')
    if (!buttons || buttons.length === 0) return
    const first = buttons[0]
    const last = buttons[buttons.length - 1]
    if (e.shiftKey && document.activeElement === first) {
      e.preventDefault()
      last.focus()
    } else if (!e.shiftKey && document.activeElement === last) {
      e.preventDefault()
      first.focus()
    }
  }

  return (
    <div className="modal-backdrop" role="presentation" onClick={onCancel}>
      <div
        ref={panelRef}
        className="modal-panel"
        role="alertdialog"
        aria-modal="true"
        aria-labelledby={titleId}
        aria-describedby={children ? bodyId : undefined}
        onClick={e => e.stopPropagation()}
        onKeyDown={trapTab}
        style={{ width: 400, maxWidth: 'calc(100vw - 48px)', padding: 28 }}
      >
        <h2 id={titleId} style={{ fontSize: 18, marginBottom: 8, lineHeight: 1.3 }}>{title}</h2>
        {children && (
          <div id={bodyId} style={{ fontSize: 14, color: 'var(--text-secondary)', marginBottom: 22, lineHeight: 1.5 }}>
            {children}
          </div>
        )}
        <div style={{ display: 'flex', gap: 10, marginTop: children ? 0 : 20 }}>
          <button
            ref={cancelRef}
            type="button"
            className="lt-btn-secondary"
            onClick={onCancel}
            style={{ flex: 1, justifyContent: 'center' }}
          >
            {cancelLabel}
          </button>
          <button
            type="button"
            className={destructive ? 'lt-btn-destructive' : 'lt-btn-primary'}
            onClick={onConfirm}
            style={{ flex: 1, justifyContent: 'center' }}
          >
            {confirmLabel}
          </button>
        </div>
      </div>
    </div>
  )
}
