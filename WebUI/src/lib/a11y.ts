import type { KeyboardEvent } from 'react'

/**
 * `onKeyDown` handler that makes a clickable `div role="button"` behave like
 * a button: Enter or Space activates it.
 *
 * Only reacts when the key press started on the element itself, so Enter on
 * a real button nested inside the card (favorite, add to queue, delete…)
 * activates that button and not the card as well.
 */
export function activateOnKey(activate: (() => void) | undefined) {
  return (e: KeyboardEvent<HTMLElement>): void => {
    if (!activate) return
    if (e.target !== e.currentTarget) return
    if (e.key !== 'Enter' && e.key !== ' ') return
    e.preventDefault()
    activate()
  }
}
