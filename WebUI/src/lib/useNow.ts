import { useMemo, useSyncExternalStore } from 'react'

// One shared minute-ticker for every component that words things relative
// to "now" ("starts tonight at 11 PM"). A single interval serves all
// subscribers and stops when the last one unmounts, so a grid of download
// badges never owns a timer each.
const TICK_MS = 60_000
const listeners = new Set<() => void>()
let tick = Date.now()
let timer: ReturnType<typeof setInterval> | null = null

function subscribe(cb: () => void): () => void {
  listeners.add(cb)
  if (timer === null) {
    tick = Date.now() // may be stale after a long idle stretch
    timer = setInterval(() => {
      tick = Date.now()
      listeners.forEach(l => l())
    }, TICK_MS)
  }
  return () => {
    listeners.delete(cb)
    if (listeners.size === 0 && timer !== null) {
      clearInterval(timer)
      timer = null
    }
  }
}

function getSnapshot(): number {
  return tick
}

/** Current time, refreshed about once a minute. */
export function useNow(): Date {
  const ms = useSyncExternalStore(subscribe, getSnapshot, getSnapshot)
  return useMemo(() => new Date(ms), [ms])
}
