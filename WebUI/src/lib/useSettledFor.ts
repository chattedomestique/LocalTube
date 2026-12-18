import { useEffect, useState } from 'react'

/**
 * `value`, but only once it has been continuously true for `ms`. Flips back
 * to false the moment `value` does. Used so a state that is normal for a
 * moment (the gap between two downloads) is not announced as a problem.
 */
export function useSettledFor(value: boolean, ms: number): boolean {
  const [settled, setSettled] = useState(false)

  useEffect(() => {
    if (!value) return
    const id = window.setTimeout(() => setSettled(true), ms)
    return () => {
      window.clearTimeout(id)
      setSettled(false)
    }
  }, [value, ms])

  return value && settled
}
