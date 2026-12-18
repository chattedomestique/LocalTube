import { useEffect, useRef, useState, type ReactNode } from 'react'

const FOCUSABLE = [
  'a[href]',
  'button:not([disabled])',
  'input:not([disabled]):not([type="hidden"])',
  'select:not([disabled])',
  'textarea:not([disabled])',
  '[tabindex]:not([tabindex="-1"])',
].join(',')

function focusablesIn(root: HTMLElement): HTMLElement[] {
  return Array.from(root.querySelectorAll<HTMLElement>(FOCUSABLE))
    .filter(el => el.getClientRects().length > 0)
}

/**
 * Wrap a modal (the `.modal-backdrop` element) so Tab and Shift+Tab stay
 * inside it, focus moves in when it opens, and focus returns to whatever
 * opened it when it closes. Renders no box of its own (`display: contents`).
 *
 * Only acts while focus is already inside the scope, so a confirm sheet or
 * PIN prompt stacked on top of another modal keeps its own focus handling.
 * `ConfirmDialog` has its own trap and does not need this.
 */
export default function FocusScope({ children }: { children: ReactNode }) {
  const ref = useRef<HTMLDivElement>(null)
  // Read while rendering: an `autoFocus` field inside the modal takes focus
  // during the commit, before any effect runs, and would hide the opener.
  const [previous] = useState<HTMLElement | null>(
    () => (document.activeElement instanceof HTMLElement ? document.activeElement : null),
  )

  useEffect(() => {
    const root = ref.current
    if (!root) return

    // Move focus in unless something inside (an autoFocus field) already has it.
    if (!root.contains(document.activeElement)) {
      focusablesIn(root)[0]?.focus()
    }

    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key !== 'Tab' || e.defaultPrevented) return
      const active = document.activeElement
      if (!active || !root.contains(active)) return
      const items = focusablesIn(root)
      if (items.length === 0) return
      const first = items[0]
      const last = items[items.length - 1]
      if (e.shiftKey && active === first) {
        e.preventDefault()
        last.focus()
      } else if (!e.shiftKey && active === last) {
        e.preventDefault()
        first.focus()
      }
    }
    document.addEventListener('keydown', onKeyDown)

    return () => {
      document.removeEventListener('keydown', onKeyDown)
      // Give focus back, unless the person has already moved on elsewhere.
      const now = document.activeElement
      const lost = !now || now === document.body || root.contains(now)
      if (lost && previous && previous.isConnected) previous.focus()
    }
  }, [previous])

  return <div ref={ref} style={{ display: 'contents' }}>{children}</div>
}
