import { useEffect, useLayoutEffect, useRef, useSyncExternalStore } from 'react'
import type { AppState } from '../types'

// ─── Playback Mode (PLAN D13, playback-lag PL-03/04/08/09) ──────────────────
//
// While a video plays, the native player panel covers this page, but WebKit
// still believes the page is visible, so it keeps compositing, running CSS
// animations, re-blurring `backdrop-filter` layers and rotating the ambient
// background. That work competes with AVPlayer for the GPU.
//
// Playback Mode is `<html data-playback="on">`. index.css reacts to it by
// pausing animations, dropping blurs/shadows and hiding `#root`
// (`visibility: hidden`, so scroll position, tab state and search text all
// survive). Components that own timers or heavy layers read
// `usePlaybackActive()` and stop their own work.
//
// The single source of truth is the store's `nowPlayingVideoId` (Swift emits
// `nowPlayingChanged { videoId | null }`). Everything below exists to make
// sure the page can never stay hidden by mistake.

/** The slices of app state that only change through events Swift holds back
 *  while a video plays (everything except `nowPlayingChanged` and
 *  `autoPlaybackModeChanged`, which touches `profiles` and is not listed).
 *  Download progress also rewrites `videos` but is not held back on the JS
 *  side of the bridge (it waits for an animation frame), so store.ts ignores
 *  it while `nowPlayingVideoId` is set — keep that guard in step with this. */
export type PlaybackWitness = Pick<AppState, 'videos' | 'channels' | 'downloadGate' | 'settings'>

type Listener = () => void

const UNSET = Symbol('unset')

const listeners = new Set<Listener>()
let active = false

function apply(next: boolean): void {
  // Always write the attribute (it repairs a diverged DOM); only notify
  // subscribers on a real change.
  const el = document.documentElement
  if (next) el.dataset.playback = 'on'
  else delete el.dataset.playback
  if (next === active) return
  active = next
  listeners.forEach(l => l())
}

function subscribe(listener: Listener): () => void {
  listeners.add(listener)
  return () => { listeners.delete(listener) }
}

function getSnapshot(): boolean {
  return active
}

function getServerSnapshot(): boolean {
  return false
}

/** True while Playback Mode is in effect (a video is playing and the page has
 *  not been interacted with since). Heavy / timer-driven components use this
 *  to unmount their work. */
export function usePlaybackActive(): boolean {
  return useSyncExternalStore(subscribe, getSnapshot, getServerSnapshot)
}

/**
 * Mirrors `nowPlayingVideoId` to `<html data-playback>`. Call once, from the
 * app root. Safety nets, because a hidden UI with no way back would need an
 * app restart:
 *  - the attribute is applied in a layout effect, so it flips in the same
 *    frame as the state change in both directions;
 *  - when the window regains focus or the document becomes visible and the
 *    store says nothing is playing, the attribute is removed;
 *  - Swift holds every event except `nowPlayingChanged` / `autoPlaybackModeChanged`
 *    while a video plays and flushes them afterwards. So if one of the
 *    `witness` slices changes while we believe a video is playing, Swift has
 *    already decided playback is over (its own reconcile path) and the stop
 *    event never reached us: leave Playback Mode;
 *  - a real pointer press on the page proves the page is visible and nothing
 *    is covering it (the native panel sits above it while playing), so
 *    Playback Mode is left for that video even if a stop event was missed.
 *    The next `nowPlayingChanged` re-arms it.
 */
export function usePlaybackMode(nowPlayingVideoId: string | undefined, witness: PlaybackWitness): void {
  const playing = nowPlayingVideoId !== undefined
  const playingRef = useRef(playing)
  const lastIdRef = useRef<string | undefined | typeof UNSET>(UNSET)
  const witnessRef = useRef(witness)
  const { videos, channels, downloadGate, settings } = witness

  // One layout effect decides everything, so the attribute flips in the same
  // frame as the state change. A new / different video id (or the first run)
  // applies the flag — that also re-arms Playback Mode after a pointer-press
  // override. With the same id, a change of a witness slice means Swift
  // stopped holding events back, i.e. playback is over and we missed the stop.
  useLayoutEffect(() => {
    const idChanged = lastIdRef.current !== nowPlayingVideoId
    lastIdRef.current = nowPlayingVideoId
    const prev = witnessRef.current
    witnessRef.current = { videos, channels, downloadGate, settings }
    playingRef.current = playing

    if (idChanged) {
      apply(playing)
      return
    }
    const witnessChanged = prev.videos !== videos || prev.channels !== channels
      || prev.downloadGate !== downloadGate || prev.settings !== settings
    if (playing && active && witnessChanged) apply(false)
  }, [nowPlayingVideoId, playing, videos, channels, downloadGate, settings])

  useEffect(() => {
    const resync = () => {
      if (!playingRef.current) apply(false)
    }
    const onPointerDown = (e: PointerEvent) => {
      if (e.isTrusted && active) apply(false)
    }
    window.addEventListener('focus', resync)
    document.addEventListener('visibilitychange', resync)
    window.addEventListener('pointerdown', onPointerDown, true)
    return () => {
      window.removeEventListener('focus', resync)
      document.removeEventListener('visibilitychange', resync)
      window.removeEventListener('pointerdown', onPointerDown, true)
      // Never leave the page hidden behind if the app root unmounts.
      apply(false)
    }
  }, [])
}
