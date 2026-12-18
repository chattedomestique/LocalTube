import { useCallback } from 'react'
import { useAppStore } from '../store'
import { addVideosToast, chunkUrls, type AddVideosPlan } from './addVideos'

/**
 * Returns the function that carries out an "Add Videos" plan for one channel:
 * sends the new URLs (in chunks Swift accepts) and tells the parent what was
 * added and when the downloads will start. Uses only the existing
 * `addVideoURLs` bridge message — the toast is computed here from the plan
 * and the live download gate.
 */
export function useAddVideos(channelId: string | undefined): (plan: AddVideosPlan) => void {
  const { state, send, showToast } = useAppStore()
  const gate = state.downloadGate

  return useCallback((plan: AddVideosPlan) => {
    if (!channelId || plan.urls.length === 0) return
    for (const urls of chunkUrls(plan.urls)) {
      send({ type: 'addVideoURLs', payload: { channelId, urls } })
    }
    const toast = addVideosToast(plan, gate, new Date())
    showToast(toast.message, toast.kind)
  }, [channelId, gate, send, showToast])
}
