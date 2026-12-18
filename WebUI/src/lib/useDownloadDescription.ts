import { useMemo } from 'react'
import { useAppStore } from '../store'
import type { DownloadGateInfo } from '../types'
import {
  QUEUE_STALL_AFTER_MS,
  countDownloads,
  describeGate,
  describeUnknownGate,
  isQueueIdle,
  type GateDescription,
} from './downloadStatus'
import { useNow } from './useNow'
import { useSettledFor } from './useSettledFor'

/**
 * What the status card, the top-bar chip and the Downloads popover all say,
 * computed in one place so they can never disagree: the gate, the live
 * counts, and the two facts that only the live store knows (is a video
 * playing, has the queue been idle for a while).
 */
export function useDownloadDescription(): {
  gate: DownloadGateInfo | undefined
  counts: ReturnType<typeof countDownloads>
  now: Date
  playing: boolean
  desc: GateDescription
} {
  const { state } = useAppStore()
  const { downloadGate: gate, videos, nowPlayingVideoId } = state
  const now = useNow()
  const counts = useMemo(() => countDownloads(videos), [videos])
  const playing = nowPlayingVideoId !== undefined
  const stalled = useSettledFor(isQueueIdle(gate, counts), QUEUE_STALL_AFTER_MS)
  const ctx = { ...counts, stalled, playing }
  const desc = gate ? describeGate(gate, ctx, now) : describeUnknownGate(ctx)
  return { gate, counts, now, playing, desc }
}
