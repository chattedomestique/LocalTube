import { useEffect, useRef, type RefObject } from 'react'

// Escape-to-close for modals and popovers.
//
// Several overlays can be mounted at once (a confirm on top of a modal, the
// PIN prompt over the relocation sheet). Each active hook registers in a
// stack and only the most recently mounted one reacts, so one Escape press
// closes exactly one layer.
const stack: RefObject<() => void>[] = []

/**
 * Calls `onEscape` when Escape is pressed while this component is mounted
 * (and `enabled`). The latest `onEscape` is always used, so callers can pass
 * an inline arrow without re-registering.
 *
 * Skipped when something else already handled the key (`defaultPrevented`,
 * e.g. an open dropdown that closes itself) or during IME composition.
 */
export function useEscapeKey(onEscape: () => void, enabled = true): void {
  const handlerRef = useRef(onEscape)

  useEffect(() => {
    handlerRef.current = onEscape
  })

  useEffect(() => {
    if (!enabled) return
    const entry = handlerRef
    stack.push(entry)

    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key !== 'Escape' || e.defaultPrevented || e.isComposing) return
      if (stack[stack.length - 1] !== entry) return
      e.preventDefault()
      entry.current()
    }
    window.addEventListener('keydown', onKeyDown)

    return () => {
      window.removeEventListener('keydown', onKeyDown)
      const i = stack.indexOf(entry)
      if (i !== -1) stack.splice(i, 1)
    }
  }, [enabled])
}
