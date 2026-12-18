import { useState, useMemo, useEffect, useRef, useCallback } from 'react'
import { useAppStore } from '../store'
import VideoCard, { Thumb } from '../components/VideoCard'
import { StatusGlyph } from '../components/DownloadBadge'
import ConfirmDialog from '../components/ConfirmDialog'
import LtSelect from '../components/LtSelect'
import type { Channel as ChannelModel, Video } from '../types'
import { failureReason, itemStatus, readinessSummary } from '../lib/downloadStatus'
import { planAddVideos, planSummary } from '../lib/addVideos'
import { useAddVideos } from '../lib/useAddVideos'
import { activateOnKey } from '../lib/a11y'
import { useEscapeKey } from '../lib/useEscapeKey'
import { useNow } from '../lib/useNow'
import { usePlaybackActive } from '../lib/usePlaybackMode'
import FocusScope from '../components/FocusScope'

// Video sort modes for the channel grid/list. Persisted per-app in
// localStorage so the choice survives navigation.
type VideoSort = 'default' | 'newest' | 'oldest' | 'title' | 'longest' | 'shortest'
const VIDEO_SORT_KEY = 'lt-video-sort'
const VIDEO_SORT_OPTIONS: { value: VideoSort; label: string }[] = [
  { value: 'default',  label: 'Default order' },
  { value: 'newest',   label: 'Newest first' },
  { value: 'oldest',   label: 'Oldest first' },
  { value: 'title',    label: 'Title (A–Z)' },
  { value: 'longest',  label: 'Longest' },
  { value: 'shortest', label: 'Shortest' },
]
function readVideoSort(): VideoSort {
  const v = localStorage.getItem(VIDEO_SORT_KEY)
  return VIDEO_SORT_OPTIONS.some(o => o.value === v) ? (v as VideoSort) : 'default'
}
const videoDate = (v: Video) => (v.downloadedAt ? Date.parse(v.downloadedAt) : 0)

// The banner is natural scroll content of this fixed height (the collapse is
// done by the browser, see the long comment further down).
const BANNER_HEIGHT = 300

// Stable identity for "this channel has no videos yet" so memo deps below
// don't change on every render.
const NO_VIDEOS: Video[] = []

// Ambient bg tuning. A long fade plus a tighter rate limit means up to
// ~4 layers are in flight simultaneously at peak scroll — a continuous
// blend of recent picks rather than a sequence of discrete crossfades.
const BG_FADE_MS = 1200
const BG_SWAP_INTERVAL_MS = 220
const MAX_BG_LAYERS = 5

export default function Channel() {
  const { state, nav, navigateTo } = useAppStore()
  const channel = state.channels.find(c => c.id === nav.channelId)

  // BT-01: the "not found" guard lives here, in a parent, so ChannelScreen can
  // call all of its hooks unconditionally. It used to be an early return that
  // sat above ~15 hooks: when the channel disappeared while this screen was
  // mounted (a `channelRemoved` event, a stale id), the hook count changed
  // and React threw, blanking the screen.
  if (!channel) {
    return (
      <div style={{
        display: 'flex',
        flexDirection: 'column',
        alignItems: 'center',
        justifyContent: 'center',
        height: '100%',
        gap: 12,
      }}>
        <p style={{ color: 'var(--text-secondary)' }}>Channel not found.</p>
        <button className="lt-btn-secondary" onClick={() => navigateTo({ screen: 'library' })}>
          ← Back to Library
        </button>
      </div>
    )
  }
  return <ChannelScreen channel={channel} />
}

function ChannelScreen({ channel }: { channel: ChannelModel }) {
  const { state, navigateTo, send, showToast } = useAppStore()
  const {
    videos, appMode, activeDownload, activeProfileId,
    profileFavorites, isEditing, profiles, playlistVideos,
  } = state
  const playing = usePlaybackActive()

  // Active playlist + its membership, for the edit-layer add-to-queue
  // affordance. Adults curate via the edit layer; kids never see the +.
  const activeProfileObj = profiles.find(p => p.id === activeProfileId) ?? null
  const activePlaylistId = activeProfileObj?.activePlaylistId
  const queueMembership = useMemo(
    () => new Set(activePlaylistId ? (playlistVideos[activePlaylistId] ?? []) : []),
    [activePlaylistId, playlistVideos]
  )
  const showQueueAffordance = isEditing && !!activePlaylistId
  const [viewMode, setViewMode] = useState<'grid' | 'list'>('grid')
  const [favoritesOnly, setFavoritesOnly] = useState(false)
  const [showDeleteConfirm, setShowDeleteConfirm] = useState(false)
  const [showAddVideos, setShowAddVideos] = useState(false)
  const [urlInput, setUrlInput] = useState('')
  // The video the parent asked to remove; set → confirm dialog is up.
  const [pendingDeleteVideo, setPendingDeleteVideo] = useState<Video | null>(null)
  const [pageSize, setPageSize] = useState<number>(() => {
    const saved = localStorage.getItem('lt-page-size')
    return saved ? Number(saved) : 24
  })
  const [currentPage, setCurrentPage] = useState(0)
  const [searchQuery, setSearchQuery] = useState('')
  const [videoSort, setVideoSort] = useState<VideoSort>(readVideoSort)
  useEffect(() => { localStorage.setItem(VIDEO_SORT_KEY, videoSort) }, [videoSort])
  const scrollRef = useRef<HTMLDivElement>(null)

  // The banner lives inside the scroll container as the first child so it
  // scrolls away natively. The top bar + search bar use position:sticky so
  // they latch to the viewport top as the banner passes. The browser
  // handles the collapse 100% on the compositor.
  //
  // No JS parallax on the banner img. We tried both rAF-driven and
  // CSS-scroll-driven approaches; both ended up choppy on this WebKit:
  //   - CSS animation-timeline: scroll(...) isn't shipping yet → it
  //     played to its end keyframe and stuck there.
  //   - JS rAF reading scrollTop suffers from a fundamental compositor/
  //     main-thread split: the native scroll runs on the compositor,
  //     scrollTop exposed to JS lags by a frame or two. Our img
  //     transform was always trailing the actual scroll position, so
  //     even at 120 Hz rAF the img jittered against the silky scroll.
  // Letting the img scroll 1:1 with its container costs the subtle
  // sub-second parallax but every frame of the banner exit is rendered
  // by the compositor — perfectly smooth.
  //
  // The top-bar elevation shadow is the only thing left that needs to
  // change based on scroll position. We drive it from an
  // IntersectionObserver on the banner (set up further down once
  // `channel` is in scope): when intersectionRatio < 0.1 (banner is
  // essentially gone) we toggle a class that CSS-transitions the
  // box-shadow in. One DOM mutation per crossing, smooth via CSS.
  const bannerRef = useRef<HTMLDivElement>(null)
  const topBarRef = useRef<HTMLDivElement>(null)

  // Reset to first page whenever the channel changes or search changes
  useEffect(() => { setCurrentPage(0) }, [channel.id, searchQuery])

  // Scroll content area back to top on every page change and on channel
  // change — the rAF loop will pick up the new scrollTop on the next
  // frame and reset transform/shadow to their baselines automatically.
  useEffect(() => {
    scrollRef.current?.scrollTo({ top: 0, behavior: 'instant' })
  }, [currentPage, channel.id])

  // Ten-foot UX: wheel/trackpad scrolling should work anywhere on the
  // channel screen, not just when the cursor happens to be over the video
  // grid. We forward any wheel event whose target isn't already inside
  // scrollRef to the scroll container. Without this, scrolling while the
  // cursor is over the banner, header, or search bar does nothing — which
  // is exactly where the cursor is when the user *starts* to scroll down.
  const handleScreenWheel = useCallback((e: React.WheelEvent<HTMLDivElement>) => {
    const container = scrollRef.current
    if (!container) return
    if (container.contains(e.target as Node)) return  // already over scroll area
    container.scrollBy({ top: e.deltaY, left: e.deltaX, behavior: 'auto' })
  }, [])

  const channelVideos = videos[channel.id] ?? NO_VIDEOS
  const isEditor = appMode === 'editor'
  // Only the parent (Admin, or the active profile's edit layer) ever sees a
  // download state. This is the same rule VideoCard's PendingVideoCard uses;
  // the child viewer gets ready videos only, with no queued / paused / failed
  // wording, no error text, no retry and no sync chatter.
  const showDownloadState = isEditor || (isEditing && !!activeProfileId)
  const bannerPath = channel.bannerPath ?? ''

  // Top-bar elevation shadow — toggled when the banner is essentially
  // gone (intersectionRatio < 0.1). When there's no banner at all, keep
  // the shadow permanently on so the top bar always reads as elevated.
  useEffect(() => {
    if (!bannerPath) {
      topBarRef.current?.classList.add('lt-topbar-elevated')
      return
    }
    topBarRef.current?.classList.remove('lt-topbar-elevated')
    const banner = bannerRef.current
    const topBar = topBarRef.current
    const root = scrollRef.current
    if (!banner || !topBar || !root) return

    const observer = new IntersectionObserver(([entry]) => {
      topBar.classList.toggle(
        'lt-topbar-elevated',
        entry.intersectionRatio < 0.1
      )
    }, { root, threshold: [0, 0.1, 1] })
    observer.observe(banner)
    return () => observer.disconnect()
  }, [bannerPath])

  const visibleVideos = useMemo(
    () => (showDownloadState ? channelVideos : channelVideos.filter(v => v.downloadState === 'ready')),
    [channelVideos, showDownloadState]
  )

  const sortedVideos = useMemo(() => {
    const list = [...visibleVideos]
    switch (videoSort) {
      case 'newest':   return list.sort((a, b) => videoDate(b) - videoDate(a))
      case 'oldest':   return list.sort((a, b) => videoDate(a) - videoDate(b))
      case 'title':    return list.sort((a, b) => a.title.localeCompare(b.title, undefined, { sensitivity: 'base' }))
      case 'longest':  return list.sort((a, b) => (b.durationSeconds || 0) - (a.durationSeconds || 0))
      case 'shortest': return list.sort((a, b) => (a.durationSeconds || 0) - (b.durationSeconds || 0))
      default:         return list.sort((a, b) => a.sortOrder - b.sortOrder)
    }
  }, [visibleVideos, videoSort])
  const isSyncing = (state.syncingChannelIds ?? []).includes(channel.id)

  const { readyCount, pendingCount, failedCount } = useMemo(() => {
    let ready = 0, pending = 0, failed = 0
    for (const v of sortedVideos) {
      if (v.downloadState === 'ready') ready++
      else if (v.downloadState === 'error') failed++
      else pending++
    }
    return { readyCount: ready, pendingCount: pending, failedCount: failed }
  }, [sortedVideos])

  // What "Add Videos" would actually do with the pasted text (new / already
  // in this channel / not a YouTube video). Same id rules as Swift.
  const addPlan = useMemo(
    () => planAddVideos(urlInput, channelVideos.map(v => v.youtubeVideoId)),
    [urlInput, channelVideos]
  )

  const closeAddVideos = useCallback(() => {
    setShowAddVideos(false)
    setUrlInput('')
  }, [])

  // Escape closes whichever of these is open (the video confirm handles its
  // own Escape).
  useEscapeKey(() => setShowDeleteConfirm(false), showDeleteConfirm)
  useEscapeKey(closeAddVideos, showAddVideos)

  const handleDeleteChannel = () => {
    send({ type: 'deleteChannel', payload: { channelId: channel.id } })
    navigateTo({ screen: 'library' })
  }

  const addVideos = useAddVideos(channel.id)
  const handleAddVideos = () => {
    addVideos(addPlan)
    closeAddVideos()
  }

  // Removing deletes the file, so it always goes through the confirm dialog
  // (also the failed-card "Remove" button, which calls the same handler).
  const handleDeleteVideo = (videoId: string) => {
    const video = channelVideos.find(v => v.id === videoId)
    if (video) setPendingDeleteVideo(video)
  }

  const confirmDeleteVideo = () => {
    const video = pendingDeleteVideo
    if (!video) return
    send({ type: 'deleteVideo', payload: { videoId: video.id } })
    showToast(`Removed "${video.title}" from LocalTube.`, 'success')
    setPendingDeleteVideo(null)
  }

  const handleRetry = (videoId: string) => {
    send({ type: 'retryDownload', payload: { videoId } })
  }

  const handlePageSize = (size: number) => {
    setPageSize(size)
    setCurrentPage(0)
    localStorage.setItem('lt-page-size', String(size))
  }

  const favoriteIds = useMemo(
    () => new Set(activeProfileId ? (profileFavorites[activeProfileId] ?? []) : []),
    [activeProfileId, profileFavorites]
  )

  const filteredVideos = useMemo(() => {
    let list = sortedVideos
    if (favoritesOnly && activeProfileId) {
      list = list.filter(v => favoriteIds.has(v.id))
    }
    const q = searchQuery.trim().toLowerCase()
    if (q) list = list.filter(v => v.title.toLowerCase().includes(q))
    return list
  }, [sortedVideos, searchQuery, favoritesOnly, activeProfileId, favoriteIds])

  const totalPages = Math.ceil(filteredVideos.length / pageSize)
  const pagedVideos = useMemo(
    () => filteredVideos.slice(currentPage * pageSize, (currentPage + 1) * pageSize),
    [filteredVideos, currentPage, pageSize]
  )

  const hasBanner = !!channel.bannerPath

  // Pick a random thumbnail from this channel to use as the *initial* ambient
  // background. The scroll-driven crossfade below takes over once the user
  // starts scrolling.
  const hasVideos = sortedVideos.length > 0
  const initialBgThumb = useMemo(() => {
    const withThumb = sortedVideos.filter(v => v.thumbnailPath)
    if (withThumb.length === 0) return null
    return withThumb[Math.floor(Math.random() * withThumb.length)]
    // Deliberately keyed on "does this channel have videos at all" and not on
    // the list itself: the pick must stay put while the list changes.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [channel.id, hasVideos])

  // ── Ambient background: rolling N-layer stack ─────────────────────────────
  // Apple-quality "liquid" backgrounds work because they always show a
  // *blend* of several recent picks — not a binary A→B transition. We model
  // that with a rolling stack of up to MAX_BG_LAYERS layers. Each new pick
  // is appended; the newest is the only one with target opacity 1, all
  // older layers target opacity 0 with a long fade. The result: at any
  // moment the visible bg is a continuous blend of recent picks, and
  // because individual layers each have their own in-flight transition,
  // there are no discrete "crossfade events" the eye perceives as blinks.
  type BgLayer = { key: number; video: Video }
  const [bgLayers, setBgLayers] = useState<BgLayer[]>([])
  const nextBgKeyRef = useRef(0)

  // Seed the first layer with the initial random pick when entering the channel.
  useEffect(() => {
    if (initialBgThumb) {
      setBgLayers([{ key: nextBgKeyRef.current++, video: initialBgThumb }])
    } else {
      setBgLayers([])
    }
  }, [channel.id, initialBgThumb])

  const swapBg = useCallback((next: Video) => {
    setBgLayers(prev => {
      const last = prev[prev.length - 1]
      if (last?.video.id === next.id) return prev
      const layer: BgLayer = { key: nextBgKeyRef.current++, video: next }
      // Cap at MAX_BG_LAYERS — the oldest gets sliced once it's been
      // fading long enough to be effectively invisible.
      return [...prev, layer].slice(-MAX_BG_LAYERS)
    })
  }, [])

  // IntersectionObserver: watch all card wrappers, pick the middle visible
  // one and swap the bg AS the user scrolls — not after. We use a
  // leading-edge rate limit (one swap per fade duration) so back-to-back
  // intersection events during a fast scroll don't queue up overlapping
  // crossfades. A tiny trailing-edge settle (80 ms after the last
  // intersection event) guarantees the bg lands on the true center video
  // when the user stops scrolling — without the heavy trailing debounce
  // that previously made the bg only update after motion stopped.
  const visibleIdsRef = useRef<Set<string>>(new Set())
  const settleTimerRef = useRef<number | null>(null)
  const lastSwapAtRef = useRef(0)

  // Compute and commit the dominant visible video, respecting the rate limit.
  // `force` bypasses the rate limit so the trailing settle always fires.
  const commitDominant = useCallback((force: boolean) => {
    const now = performance.now()
    if (!force && now - lastSwapAtRef.current < BG_SWAP_INTERVAL_MS) return
    const inOrder = pagedVideos
      .filter(v => visibleIdsRef.current.has(v.id) && v.thumbnailPath)
    if (inOrder.length === 0) return
    const mid = inOrder[Math.floor(inOrder.length / 2)]
    lastSwapAtRef.current = now
    swapBg(mid)
  }, [pagedVideos, swapBg])

  useEffect(() => {
    const grid = scrollRef.current?.querySelector('[data-video-grid]')
    if (!grid) return
    const cards = grid.querySelectorAll<HTMLElement>('[data-video-id]')
    if (cards.length === 0) return

    const observer = new IntersectionObserver((entries) => {
      for (const entry of entries) {
        const id = (entry.target as HTMLElement).dataset.videoId
        if (!id) continue
        if (entry.isIntersecting) visibleIdsRef.current.add(id)
        else visibleIdsRef.current.delete(id)
      }
      // Leading-edge: swap right now if enough time has passed.
      commitDominant(false)
      // Trailing-edge settle: short timer (80 ms) so when scroll stops,
      // we re-pick the dominant once even if the rate-limit blocked the
      // last live update. Bypasses the rate limit (force=true).
      if (settleTimerRef.current !== null) {
        window.clearTimeout(settleTimerRef.current)
      }
      settleTimerRef.current = window.setTimeout(() => {
        settleTimerRef.current = null
        commitDominant(true)
      }, 80)
    }, {
      root: scrollRef.current,
      // Multiple thresholds = more frequent callbacks as cards drift across
      // the viewport, so the dominant pick can update during the scroll
      // rather than only when a card fully crosses the half-visible line.
      threshold: [0, 0.25, 0.5, 0.75, 1],
    })

    cards.forEach(el => observer.observe(el))
    const visibleIds = visibleIdsRef.current
    return () => {
      observer.disconnect()
      visibleIds.clear()
      if (settleTimerRef.current !== null) {
        window.clearTimeout(settleTimerRef.current)
        settleTimerRef.current = null
      }
    }
  }, [pagedVideos, commitDominant])

  return (
    <div className="screen-slide-in" onWheel={handleScreenWheel} style={{
      display: 'flex',
      flexDirection: 'column',
      height: '100%',
      position: 'relative',
      overflow: 'hidden',
      background: 'var(--bg)',
    }}>
      {/* ── Ambient background (rolling N-layer blend) ──────────────────────
          Not mounted while a video plays (Playback Mode): up to 5 layers of
          two full-screen blurred images are real GPU memory. */}
      {!playing && bgLayers.length > 0 && (
        <div style={{ position: 'absolute', inset: 0, zIndex: 0, pointerEvents: 'none' }}>
          {bgLayers.map(layer => (
            <BgBlurLayer
              key={layer.key}
              video={layer.video}
              fadeMs={BG_FADE_MS}
            />
          ))}
          {/* Dark scrim — kept outside the crossfade so legibility is constant. */}
          <div style={{
            position: 'absolute',
            inset: 0,
            background: 'rgba(13,13,15,0.68)',
          }} />
          {/* Monochromatic pixel noise — breaks the blur's banding at 10%. */}
          <div style={{
            position: 'absolute',
            inset: 0,
            opacity: 0.10,
            backgroundImage: `url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg'%3E%3Cfilter id='n'%3E%3CfeTurbulence type='fractalNoise' baseFrequency='0.85' numOctaves='1' stitchTiles='stitch'/%3E%3C/filter%3E%3Crect width='100%25' height='100%25' filter='url(%23n)'/%3E%3C/svg%3E")`,
            backgroundRepeat: 'repeat',
            backgroundSize: '96px 96px',
          }} />
        </div>
      )}

      {/* ── Scroll container ─ banner + sticky header + search + grid all
          live inside this one scrolling element. The browser handles the
          banner collapse natively as scroll content; the top bar and
          search bar use position:sticky so they latch to the viewport top
          once they reach it. The banner-img parallax and top-bar shadow
          are driven by CSS scroll-driven animations against this
          container's scroll position — no JS per frame. */}
      <div ref={scrollRef} style={{
        position: 'relative',
        zIndex: 1,
        flex: 1,
        overflowY: 'auto',
      }}>

      {/* Banner hero — natural scroll content, fixed height. Img scrolls
          1:1 with the container (no JS-driven parallax — see comment on
          the IntersectionObserver effect above for why). */}
      {hasBanner ? (
        <div ref={bannerRef} style={{
          position: 'relative',
          width: '100%',
          height: BANNER_HEIGHT,
          overflow: 'hidden',
        }}>
          <img
            src={channel.bannerPath}
            alt=""
            style={{
              position: 'absolute',
              inset: 0,
              width: '100%',
              height: BANNER_HEIGHT,
              objectFit: 'cover',
              filter: 'brightness(0.7) saturate(1.1)',
            }}
            onError={(e) => { (e.target as HTMLImageElement).style.display = 'none' }}
          />
          {/* Bottom gradient scrim so content below stays readable */}
          <div style={{
            position: 'absolute',
            inset: 0,
            background: 'linear-gradient(to bottom, transparent 40%, rgba(13,13,15,0.9) 100%)',
          }} />
        </div>
      ) : null}

      {/* Sticky top bar — latches to viewport top as banner scrolls past.
          Elevation shadow class is toggled by the IntersectionObserver
          effect above; CSS transition (see [data-lt-topbar]) fades it. */}
      <div ref={topBarRef} data-lt-topbar style={{
        position: 'sticky',
        top: 0,
        zIndex: 3,
        display: 'flex',
        alignItems: 'center',
        padding: '0 40px',
        height: 80,
        background: 'linear-gradient(135deg, rgba(255,255,255,0.07) 0%, rgba(255,255,255,0.04) 100%)',
        backgroundColor: initialBgThumb ? 'rgba(13,13,15,0.75)' : 'rgba(13,13,15,0.88)',
        backdropFilter: 'blur(28px) saturate(200%)',
        WebkitBackdropFilter: 'blur(28px) saturate(200%)',
        borderBottom: '0.5px solid rgba(255,255,255,0.1)',
        boxShadow: 'none',
        gap: 12,
      }}>
        {/* Back button */}
        <button
          className="lt-btn-ghost"
          onClick={() => navigateTo({ screen: 'library' })}
          style={{ padding: '6px 10px', gap: 6, color: 'var(--text-secondary)' }}
        >
          <svg width="20" height="20" viewBox="0 0 16 16" fill="none">
            <path d="M10 3L5 8L10 13" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" />
          </svg>
          Library
        </button>

        <div style={{ width: 1, height: 18, background: 'var(--border)' }} />

        {/* Channel name */}
        <div style={{ display: 'flex', alignItems: 'center', gap: 8, flex: 1 }}>
          {channel.emoji && (
            <span style={{ fontSize: 20 }}>{channel.emoji}</span>
          )}
          <div>
            <h1 style={{
              fontSize: 28,
              fontWeight: 800,
              letterSpacing: '-0.02em',
            }}>
              {channel.displayName}
            </h1>
          </div>
          <div style={{
            padding: '4px 14px',
            borderRadius: 99,
            background: 'linear-gradient(135deg, rgba(255,255,255,0.07) 0%, rgba(255,255,255,0.04) 100%)',
            border: '0.5px solid rgba(255,255,255,0.13)',
            backdropFilter: 'blur(16px) saturate(160%)',
            WebkitBackdropFilter: 'blur(16px) saturate(160%)',
            fontSize: 16,
            color: 'var(--text-secondary)',
            marginLeft: 4,
          }}>
            {showDownloadState
              ? readinessSummary(readyCount, pendingCount, failedCount)
              : `${readyCount} ${readyCount === 1 ? 'video' : 'videos'}`}
          </div>
        </div>

        {/* Right controls */}
        <div style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
          {/* Edit-layer toggle — viewer mode + active profile. Enters
              the edit layer so the parent can add videos to the queue.
              In edit layer it becomes a Done button. */}
          {!isEditor && activeProfileId && (
            isEditing ? (
              <button
                className="lt-btn-secondary"
                onClick={() => send({ type: 'endEditMode' })}
                style={{ padding: '6px 12px', fontSize: 16, background: 'rgba(155,93,229,0.16)', borderColor: 'rgba(155,93,229,0.36)', color: 'var(--accent)' }}
                title="Finish editing"
              >
                <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                  <path d="M2.5 6.5L5.5 9.5L10.5 3.5" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" />
                </svg>
                Done
              </button>
            ) : (
              <button
                className="lt-btn-secondary"
                onClick={() => send({ type: 'requestEditMode' })}
                style={{ padding: '6px 12px', fontSize: 16 }}
                title="Edit — add videos to the queue"
              >
                <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                  <path d="M9.5 1.5L11.5 3.5L4 11H2V9L9.5 1.5Z" stroke="currentColor" strokeWidth="1.5" strokeLinejoin="round" fill="none" />
                </svg>
                Edit
              </button>
            )
          )}

          {/* Syncing indicator — parent surfaces only (the child sees no
              machinery) while a sync is running */}
          {showDownloadState && isSyncing && (
            <div style={{ display: 'flex', alignItems: 'center', gap: 6, padding: '5px 10px', borderRadius: 8, background: 'rgba(155,93,229,0.1)', border: '0.5px solid rgba(155,93,229,0.3)' }}>
              <svg className="spinner" width="12" height="12" viewBox="0 0 12 12" fill="none">
                <circle cx="6" cy="6" r="4.5" stroke="rgba(155,93,229,0.3)" strokeWidth="1.5" />
                <path d="M6 1.5A4.5 4.5 0 0 1 10.5 6" stroke="var(--accent)" strokeWidth="1.5" strokeLinecap="round" />
              </svg>
              <span style={{ fontSize: 16, color: 'var(--accent)', fontWeight: 500 }}>Syncing…</span>
            </div>
          )}

          {/* Sync button — source channels in editor mode. Always
              visible (not just !isSyncing) so the user can see the
              current sync state and force a retry. Disabled while
              actively syncing; otherwise click to refresh. */}
          {isEditor && channel.type === 'source' && !isSyncing && (
            <button
              className={channel.lastSyncError ? "lt-btn-destructive" : "lt-btn-secondary"}
              onClick={() => send({ type: 'syncChannel', payload: { channelId: channel.id } })}
              style={{ padding: '6px 12px', fontSize: 16 }}
              title={channel.lastSyncError
                ? `Sync failed: ${channel.lastSyncError}`
                : channel.lastSyncedAt
                  ? `Last synced ${new Date(channel.lastSyncedAt).toLocaleString()}`
                  : 'Fetch latest videos from YouTube'}
            >
              <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                <path d="M1.5 6.5A5 5 0 0 1 11 3.5M11.5 6.5A5 5 0 0 1 2 9.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
                <path d="M9 1.5L11 3.5L9 5.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
                <path d="M4 7.5L2 9.5L4 11.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
              </svg>
              {channel.lastSyncError ? 'Retry Sync' : 'Sync'}
            </button>
          )}

          {/* Retry every failed download in this channel (editor) */}
          {isEditor && failedCount > 0 && (
            <button
              className="lt-btn-secondary"
              onClick={() => send({ type: 'retryFailedDownloads', payload: { channelId: channel.id } })}
              style={{ padding: '6px 12px', fontSize: 16 }}
              title="Put every failed video back in the download queue"
            >
              <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                <path d="M1.5 6.5A5 5 0 0 1 11 3.5M11.5 6.5A5 5 0 0 1 2 9.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
                <path d="M9 1.5L11 3.5L9 5.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
              </svg>
              Retry {failedCount} failed
            </button>
          )}

          {/* Upload banner (editor) */}
          {isEditor && (
            <button
              className="lt-btn-secondary"
              onClick={() => send({ type: 'uploadChannelBanner', payload: { channelId: channel.id } })}
              style={{ padding: '6px 12px', fontSize: 16 }}
              title={channel.type === 'source' ? 'Override banner with custom image' : 'Upload channel banner'}
            >
              <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                <path d="M6.5 9V3M6.5 3L4 5.5M6.5 3L9 5.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
                <path d="M2 10.5H11" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
              </svg>
              Banner
            </button>
          )}

          {/* Add videos (editor) */}
          {isEditor && (
            <button
              className="lt-btn-primary"
              onClick={() => setShowAddVideos(true)}
              style={{ padding: '6px 12px', fontSize: 16 }}
            >
              <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                <path d="M6.5 2V11M2 6.5H11" stroke="white" strokeWidth="1.8" strokeLinecap="round" />
              </svg>
              Add Videos
            </button>
          )}

          {/* Delete channel (editor) */}
          {isEditor && (
            <button
              className="lt-btn-destructive"
              onClick={() => setShowDeleteConfirm(true)}
              style={{ padding: '6px 12px', fontSize: 16 }}
            >
              <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                <path d="M2 3.5H11M4.5 3.5V2.5A1 1 0 0 1 5.5 1.5H7.5A1 1 0 0 1 8.5 2.5V3.5M5 6V10M8 6V10" stroke="currentColor" strokeWidth="1.3" strokeLinecap="round" strokeLinejoin="round" />
                <path d="M3 3.5L3.5 11H9.5L10 3.5" stroke="currentColor" strokeWidth="1.3" strokeLinecap="round" strokeLinejoin="round" />
              </svg>
              Delete
            </button>
          )}

          {/* Page size selector — editor only */}
          {isEditor && (
            <div style={{
              display: 'flex',
              background: 'linear-gradient(135deg, rgba(255,255,255,0.07) 0%, rgba(255,255,255,0.04) 100%)',
              border: '0.5px solid rgba(255,255,255,0.13)',
              backdropFilter: 'blur(16px) saturate(160%)',
              WebkitBackdropFilter: 'blur(16px) saturate(160%)',
              borderRadius: 8,
              padding: 2,
              gap: 1,
            }}>
              {[16, 24, 36, 48].map(size => (
                <button
                  key={size}
                  onClick={() => handlePageSize(size)}
                  style={{
                    padding: '4px 9px',
                    borderRadius: 6,
                    border: 'none',
                    fontSize: 14,
                    fontWeight: 600,
                    cursor: 'pointer',
                    background: pageSize === size
                      ? 'linear-gradient(135deg, rgba(255,255,255,0.14) 0%, rgba(255,255,255,0.09) 100%)'
                      : 'transparent',
                    color: pageSize === size ? 'var(--text-primary)' : 'var(--text-tertiary)',
                    transition: 'all 140ms ease',
                  }}
                >
                  {size}
                </button>
              ))}
            </div>
          )}

          {/* View mode toggle */}
          <div style={{
            display: 'flex',
            background: 'linear-gradient(135deg, rgba(255,255,255,0.07) 0%, rgba(255,255,255,0.04) 100%)',
            border: '0.5px solid rgba(255,255,255,0.13)',
            backdropFilter: 'blur(16px) saturate(160%)',
            WebkitBackdropFilter: 'blur(16px) saturate(160%)',
            borderRadius: 8,
            padding: 2,
          }}>
            {(['grid', 'list'] as const).map(mode => (
              <button
                key={mode}
                className={`lt-view-toggle-btn${viewMode === mode ? ' active' : ''}`}
                onClick={() => setViewMode(mode)}
              >
                {mode === 'grid' ? (
                  <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                    <rect x="1" y="1" width="4.5" height="4.5" rx="1" fill="currentColor" opacity="0.8" />
                    <rect x="7.5" y="1" width="4.5" height="4.5" rx="1" fill="currentColor" opacity="0.8" />
                    <rect x="1" y="7.5" width="4.5" height="4.5" rx="1" fill="currentColor" opacity="0.8" />
                    <rect x="7.5" y="7.5" width="4.5" height="4.5" rx="1" fill="currentColor" opacity="0.8" />
                  </svg>
                ) : (
                  <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                    <path d="M1 3H12M1 6.5H12M1 10H12" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
                  </svg>
                )}
              </button>
            ))}
          </div>
        </div>
      </div>

      {/* Sync error banner — visible when the last sync attempt failed.
          Shows the actual error message so the parent can debug. */}
      {showDownloadState && channel.lastSyncError && (
        <div style={{
          padding: '12px 44px',
          background: 'rgba(248,113,113,0.10)',
          borderBottom: '1px solid rgba(248,113,113,0.30)',
          display: 'flex',
          alignItems: 'center',
          gap: 10,
          flexShrink: 0,
        }}>
          <svg width="18" height="18" viewBox="0 0 18 18" fill="none" style={{ flexShrink: 0 }}>
            <circle cx="9" cy="9" r="7.5" fill="none" stroke="#f87171" strokeWidth="1.6" />
            <path d="M9 5V10" stroke="#f87171" strokeWidth="1.6" strokeLinecap="round" />
            <circle cx="9" cy="12.5" r="0.9" fill="#f87171" />
          </svg>
          <div style={{ flex: 1, minWidth: 0 }}>
            <div style={{ fontSize: 13, fontWeight: 600, color: '#fca5a5', marginBottom: 2 }}>
              Sync failed
            </div>
            <div style={{
              fontSize: 12,
              color: 'rgba(252,165,165,0.85)',
              fontFamily: 'ui-monospace, monospace',
              whiteSpace: 'nowrap',
              overflow: 'hidden',
              textOverflow: 'ellipsis',
            }}
            title={channel.lastSyncError}
            >
              {channel.lastSyncError}
            </div>
          </div>
        </div>
      )}

      {/* Sticky search bar — latches under the top bar (top: 80) once it
          has scrolled into position. */}
      {sortedVideos.length > 0 && (
        <div style={{
          position: 'sticky',
          top: 80,
          zIndex: 2,
          padding: '12px 44px',
          background: 'rgba(13,13,15,0.55)',
          backdropFilter: 'blur(16px)',
          WebkitBackdropFilter: 'blur(16px)',
          borderBottom: '0.5px solid rgba(255,255,255,0.07)',
        }}>
          <div style={{ display: 'flex', alignItems: 'center', gap: 12, justifyContent: 'space-between' }}>
          <div style={{
            display: 'flex',
            alignItems: 'center',
            gap: 10,
            flex: 1,
            background: 'rgba(255,255,255,0.06)',
            border: `0.5px solid ${searchQuery ? 'rgba(155,93,229,0.5)' : 'rgba(255,255,255,0.1)'}`,
            borderRadius: 10,
            padding: '8px 14px',
            maxWidth: 480,
            transition: 'border-color 150ms ease',
          }} className="lt-search">
            <svg width="15" height="15" viewBox="0 0 15 15" fill="none" style={{ flexShrink: 0, color: 'var(--text-tertiary)' }}>
              <circle cx="6.5" cy="6.5" r="5" stroke="currentColor" strokeWidth="1.4" />
              <path d="M10.5 10.5L13.5 13.5" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
            </svg>
            <input
              type="text"
              value={searchQuery}
              onChange={e => setSearchQuery(e.target.value)}
              placeholder="Search videos…"
              aria-label="Search videos"
              style={{
                flex: 1,
                background: 'none',
                border: 'none',
                outline: 'none',
                fontSize: 15,
                color: 'var(--text-primary)',
                caretColor: 'var(--accent)',
              }}
            />
            {searchQuery && (
              <button
                type="button"
                aria-label="Clear search"
                onClick={() => setSearchQuery('')}
                style={{
                  background: 'none',
                  border: 'none',
                  cursor: 'pointer',
                  color: 'var(--text-tertiary)',
                  padding: 2,
                  display: 'flex',
                  alignItems: 'center',
                }}
              >
                <svg width="13" height="13" viewBox="0 0 13 13" fill="none">
                  <path d="M2 2L11 11M11 2L2 11" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
                </svg>
              </button>
            )}
          </div>
          {/* Video sorter — visible to everyone, latches in the sticky bar */}
          <LtSelect
            value={videoSort}
            options={VIDEO_SORT_OPTIONS}
            onChange={(v) => setVideoSort(v as VideoSort)}
            label="Sort"
            minWidth={172}
            align="right"
            icon={(
              <svg width="14" height="14" viewBox="0 0 14 14" fill="none">
                <path d="M3 3.5H11M3.5 7H10.5M5 10.5H9" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
              </svg>
            )}
          />
          </div>
          {searchQuery && (
            <p style={{ margin: '8px 0 0', fontSize: 13, color: 'var(--text-tertiary)' }}>
              {filteredVideos.length} result{filteredVideos.length !== 1 ? 's' : ''} for "{searchQuery}"
            </p>
          )}
          {/* Favorites filter pill — only shown when a profile is
              active (favorites are per-profile). Acts as a toggle:
              All / Favorites. */}
          {activeProfileId && (
            <div style={{ display: 'flex', gap: 6, marginTop: 10 }}>
              <FavoritesFilterPill
                active={!favoritesOnly}
                label={`All (${sortedVideos.length})`}
                onClick={() => setFavoritesOnly(false)}
              />
              <FavoritesFilterPill
                active={favoritesOnly}
                label={`Favorites (${sortedVideos.filter(v => favoriteIds.has(v.id)).length})`}
                onClick={() => setFavoritesOnly(true)}
                accent
              />
            </div>
          )}
        </div>
      )}

      {/* Content area — block child of the scroll container. min-height
          keeps the empty state centered nicely without the old flex:1. */}
      <div style={{
        padding: '44px',
        minHeight: 'calc(100vh - 200px)',
      }}>
        {sortedVideos.length === 0 ? (
          <div style={{
            display: 'flex',
            flexDirection: 'column',
            alignItems: 'center',
            justifyContent: 'center',
            minHeight: 480,
            gap: 12,
          }}>
            <div style={{
              width: 96,
              height: 96,
              borderRadius: 26,
              background: 'var(--surface)',
              border: '1px solid var(--border)',
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'center',
            }}>
              <svg width="44" height="44" viewBox="0 0 28 28" fill="none">
                <rect x="2" y="4" width="24" height="20" rx="3.5" stroke="var(--text-tertiary)" strokeWidth="1.5" fill="none" />
                <polygon points="11,10 21,14 11,18" fill="var(--text-tertiary)" />
              </svg>
            </div>
            <h2 style={{ fontSize: 30 }}>
              {showDownloadState ? `No videos in ${channel.displayName}` : 'Nothing here yet'}
            </h2>
            <p style={{ fontSize: 18, color: 'var(--text-secondary)', textAlign: 'center', maxWidth: 380 }}>
              {!showDownloadState
                ? 'Check back soon!'
                : isSyncing
                  ? 'Fetching video list from YouTube…'
                  : channel.type === 'source' && isEditor
                    ? 'Hit Sync to pull the latest videos from this YouTube channel, or add individual URLs below.'
                    : channel.type === 'source'
                      ? 'Videos will appear here once synced.'
                      : isEditor
                        ? 'Add YouTube video URLs to start downloading.'
                        : 'Videos will appear here when they\'re added.'}
            </p>
            {isEditor && channel.type === 'source' && !isSyncing && (
              <button
                className="lt-btn-primary"
                onClick={() => send({ type: 'syncChannel', payload: { channelId: channel.id } })}
                style={{ marginTop: 4, display: 'flex', alignItems: 'center', gap: 6 }}
              >
                <svg width="14" height="14" viewBox="0 0 14 14" fill="none">
                  <path d="M1.5 7A5.5 5.5 0 0 1 12 4M12.5 7A5.5 5.5 0 0 1 2 10" stroke="white" strokeWidth="1.6" strokeLinecap="round" />
                  <path d="M10 2L12 4L10 6" stroke="white" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" />
                  <path d="M4 8L2 10L4 12" stroke="white" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" />
                </svg>
                Sync Channel
              </button>
            )}
            {isEditor && channel.type !== 'source' && (
              <button
                className="lt-btn-primary"
                onClick={() => setShowAddVideos(true)}
                style={{ marginTop: 4 }}
              >
                Add Videos
              </button>
            )}
          </div>
        ) : filteredVideos.length === 0 ? (
          <div style={{
            display: 'flex',
            flexDirection: 'column',
            alignItems: 'center',
            justifyContent: 'center',
            minHeight: 360,
            gap: 12,
          }}>
            <div style={{
              width: 80,
              height: 80,
              borderRadius: 22,
              background: 'var(--surface)',
              border: '1px solid var(--border)',
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'center',
            }}>
              <svg width="36" height="36" viewBox="0 0 15 15" fill="none">
                <circle cx="6.5" cy="6.5" r="5" stroke="var(--text-tertiary)" strokeWidth="1.2" />
                <path d="M10.5 10.5L13.5 13.5" stroke="var(--text-tertiary)" strokeWidth="1.2" strokeLinecap="round" />
              </svg>
            </div>
            <h2 style={{ fontSize: 24 }}>No videos found</h2>
            <p style={{ fontSize: 16, color: 'var(--text-secondary)' }}>
              Nothing matches "{searchQuery}"
            </p>
            <button className="lt-btn-secondary" onClick={() => setSearchQuery('')}>
              Clear Search
            </button>
          </div>
        ) : viewMode === 'grid' ? (
          <>
            <div data-video-grid style={{
              display: 'grid',
              gridTemplateColumns: 'repeat(auto-fill, minmax(280px, 1fr))',
              gap: 22,
            }}>
              {pagedVideos.map(video => {
                const isFav = activeProfileId ? favoriteIds.has(video.id) : undefined
                const inQueue = queueMembership.has(video.id)
                return (
                  <div key={video.id} data-video-id={video.id} className="reveal">
                    <VideoCard
                      video={video}
                      isEditorMode={isEditor}
                      isActiveDownload={activeDownload?.videoId === video.id}
                      isFavorite={isFav}
                      showAddToQueue={showQueueAffordance}
                      isInQueue={inQueue}
                      onPlay={() => {
                        // Block playback while editing the queue.
                        if (showQueueAffordance) return
                        send({ type: 'playVideo', payload: { videoId: video.id, source: 'channel', contextId: channel.id } })
                      }}
                      onDelete={isEditor ? () => handleDeleteVideo(video.id) : undefined}
                      onRetry={showDownloadState ? () => handleRetry(video.id) : undefined}
                      onToggleFavorite={
                        activeProfileId
                          ? () => send({
                              type: 'toggleFavorite',
                              payload: {
                                profileId: activeProfileId,
                                videoId: video.id,
                                isFavorite: !isFav,
                              },
                            })
                          : undefined
                      }
                      onAddToQueue={
                        showQueueAffordance && activePlaylistId
                          ? () => {
                              if (inQueue) {
                                send({ type: 'removeFromPlaylist', payload: { playlistId: activePlaylistId, videoId: video.id } })
                              } else {
                                send({ type: 'addToPlaylist', payload: { playlistId: activePlaylistId, videoId: video.id } })
                              }
                            }
                          : undefined
                      }
                    />
                  </div>
                )
              })}
            </div>

            {/* Pagination */}
            {totalPages > 1 && (
              <div style={{
                display: 'flex',
                alignItems: 'center',
                justifyContent: 'center',
                gap: 10,
                marginTop: 44,
                paddingBottom: 8,
              }}>
                <button
                  className="lt-btn-secondary"
                  onClick={() => setCurrentPage(p => Math.max(0, p - 1))}
                  disabled={currentPage === 0}
                  style={{ padding: '8px 20px', fontSize: 16, opacity: currentPage === 0 ? 0.35 : 1 }}
                >
                  ← Prev
                </button>
                <span style={{ fontSize: 16, color: 'var(--text-secondary)', minWidth: 100, textAlign: 'center' }}>
                  {currentPage + 1} / {totalPages}
                </span>
                <button
                  className="lt-btn-secondary"
                  onClick={() => setCurrentPage(p => Math.min(totalPages - 1, p + 1))}
                  disabled={currentPage === totalPages - 1}
                  style={{ padding: '8px 20px', fontSize: 16, opacity: currentPage === totalPages - 1 ? 0.35 : 1 }}
                >
                  Next →
                </button>
              </div>
            )}
          </>
        ) : (
          // List view
          <div style={{ display: 'flex', flexDirection: 'column', gap: 2 }}>
            {filteredVideos.map(video => (
              <VideoListRow
                key={video.id}
                video={video}
                isEditorMode={isEditor}
                showDownloadState={showDownloadState}
                isActiveDownload={activeDownload?.videoId === video.id}
                onPlay={() => send({ type: 'playVideo', payload: { videoId: video.id, source: 'channel', contextId: channel.id } })}
                onDelete={isEditor ? () => handleDeleteVideo(video.id) : undefined}
                onRetry={showDownloadState ? () => handleRetry(video.id) : undefined}
              />
            ))}
          </div>
        )}
      </div>

      </div>{/* /scroll container */}

      {/* Delete channel confirm modal */}
      {showDeleteConfirm && (
        <FocusScope>
          <div className="modal-backdrop" role="presentation">
            <div className="modal-panel" role="dialog" aria-modal="true" aria-label="Confirm delete channel" style={{ width: 480, padding: '44px 40px' }}>
              <div style={{
                width: 72,
                height: 72,
                borderRadius: 20,
                background: 'rgba(248,113,113,0.1)',
                border: '1px solid rgba(248,113,113,0.25)',
                display: 'flex',
                alignItems: 'center',
                justifyContent: 'center',
                marginBottom: 16,
              }}>
                <svg width="36" height="36" viewBox="0 0 24 24" fill="none">
                  <path d="M3 6H21M8 6V4H16V6M10 11V17M14 11V17" stroke="#f87171" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" />
                  <path d="M5 6L6 20H18L19 6" stroke="#f87171" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" />
                </svg>
              </div>
              <h2 style={{ fontSize: 26, marginBottom: 8 }}>Delete "{channel.displayName}"?</h2>
              <p style={{ fontSize: 18, color: 'var(--text-secondary)', marginBottom: 24 }}>
                This will remove the channel and all its videos from LocalTube. Downloaded files will also be deleted.
              </p>
              <div style={{ display: 'flex', gap: 10 }}>
                <button
                  autoFocus
                  className="lt-btn-secondary"
                  onClick={() => setShowDeleteConfirm(false)}
                  style={{ flex: 1, justifyContent: 'center' }}
                >
                  Cancel
                </button>
                <button
                  className="lt-btn-destructive"
                  onClick={handleDeleteChannel}
                  style={{ flex: 1, justifyContent: 'center' }}
                >
                  Delete Channel
                </button>
              </div>
            </div>
          </div>
        </FocusScope>
      )}

      {/* Add videos modal */}
      {showAddVideos && (
        <FocusScope>
          <div className="modal-backdrop" role="presentation">
            <div className="modal-panel" role="dialog" aria-modal="true" aria-labelledby="channel-add-videos-title" style={{ width: 600, padding: '40px' }}>
              <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginBottom: 20 }}>
                <div>
                  <h2 id="channel-add-videos-title" style={{ fontSize: 26, marginBottom: 4 }}>Add Videos</h2>
                  <p style={{ fontSize: 18, color: 'var(--text-secondary)' }}>
                    Paste YouTube URLs, one per line.
                  </p>
                </div>
                <button
                  type="button"
                  className="lt-btn-ghost"
                  aria-label="Close"
                  onClick={closeAddVideos}
                  style={{ padding: '6px 8px' }}
                >
                  <svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden>
                    <path d="M3 3L13 13M13 3L3 13" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" />
                  </svg>
                </button>
              </div>
              <textarea
                autoFocus
                className="lt-input"
                aria-label="YouTube URLs"
                value={urlInput}
                onChange={e => setUrlInput(e.target.value)}
                placeholder={"https://youtube.com/watch?v=...\nhttps://youtube.com/watch?v=..."}
                rows={8}
                style={{ fontFamily: 'ui-monospace, monospace', fontSize: 17 }}
              />
              {urlInput.trim().length > 0 && (
                <p role="status" style={{ fontSize: 15, marginTop: 10, color: addPlan.urls.length > 0 ? 'var(--text-secondary)' : 'var(--destructive)' }}>
                  {planSummary(addPlan)}
                </p>
              )}
              <div style={{ display: 'flex', justifyContent: 'flex-end', gap: 10, marginTop: 16 }}>
                <button
                  type="button"
                  className="lt-btn-secondary"
                  onClick={closeAddVideos}
                >
                  Cancel
                </button>
                <button
                  type="button"
                  className="lt-btn-primary"
                  onClick={handleAddVideos}
                  disabled={addPlan.urls.length === 0}
                  style={{ opacity: addPlan.urls.length === 0 ? 0.4 : 1 }}
                >
                  Queue Downloads
                </button>
              </div>
            </div>
          </div>
        </FocusScope>
      )}

      {/* Remove video confirm — deleting removes the file, so ask first.
          Cancel has focus; Escape / clicking outside cancel. */}
      {pendingDeleteVideo && (
        <ConfirmDialog
          title="Remove this video from LocalTube?"
          confirmLabel="Remove Video"
          onConfirm={confirmDeleteVideo}
          onCancel={() => setPendingDeleteVideo(null)}
        >
          <strong style={{ color: 'var(--text-primary)', fontWeight: 600, wordBreak: 'break-word' }}>
            {pendingDeleteVideo.title}
          </strong>
          <br />
          Its file will be deleted.
        </ConfirmDialog>
      )}
    </div>
  )
}

// ─── Ambient blur layer ─────────────────────────────────────────────────────
// One layer of the rolling-stack background. Each new layer mounts at
// opacity 0 then transitions in to opacity 1 — and stays there. Older
// layers are *not* faded out: they sit at opacity 1 underneath newer
// layers and get covered as those newer layers reach full opacity.
//
// This eliminates the fade-to-black problem of crossfades — at no point
// during the transition does the cumulative visible opacity drop below
// 1, because a new layer at, say, opacity 0.5 sitting on top of a prior
// layer at opacity 1 composites to full intensity (the prior bleeds
// through everywhere the new is < 1). When the new layer hits opacity 1
// it fully obscures the layers beneath; they stay mounted but invisible
// until sliced from the array by the MAX_BG_LAYERS cap, at which point
// removing them is visually a no-op.
//
// The two-rAF "enter" pattern is important: rendering directly at the
// target opacity would skip the fade-in entirely. We pre-render at 0,
// wait for the browser to commit that frame, then flip to target so CSS
// interpolates between them.
function BgBlurLayer({ video, fadeMs }: {
  video: Video
  fadeMs: number
}) {
  const [entered, setEntered] = useState(false)
  useEffect(() => {
    let id2: number | null = null
    const id1 = requestAnimationFrame(() => {
      id2 = requestAnimationFrame(() => setEntered(true))
    })
    return () => {
      cancelAnimationFrame(id1)
      if (id2 !== null) cancelAnimationFrame(id2)
    }
  }, [])

  const opacity = entered ? 1 : 0

  return (
    <div style={{
      position: 'absolute',
      inset: 0,
      opacity,
      // cubic-bezier(0.4, 0, 0.2, 1) — Material's "standard" curve, slow
      // entry / fast middle / slow exit. Reads more naturally for ambient
      // motion than plain ease.
      transition: `opacity ${fadeMs}ms cubic-bezier(0.4, 0, 0.2, 1)`,
      pointerEvents: 'none',
      willChange: 'opacity',
    }}>
      {/* Layer 1 — primary blur */}
      <Thumb
        video={video}
        style={{
          position: 'absolute',
          inset: 0,
          width: '100%',
          height: '100%',
          objectFit: 'cover',
          filter: 'blur(64px) saturate(200%) contrast(1.12) brightness(0.85)',
          opacity: 0.52,
          transform: 'scale(1.3)',
          transformOrigin: 'center',
        }}
      />
      {/* Layer 2 — screen-blend overlay, breaks the primary's banding */}
      <Thumb
        video={video}
        style={{
          position: 'absolute',
          inset: 0,
          width: '100%',
          height: '100%',
          objectFit: 'cover',
          filter: 'blur(40px) saturate(240%) brightness(1.15) hue-rotate(22deg)',
          opacity: 0.18,
          transform: 'scale(1.3) rotate(180deg)',
          transformOrigin: 'center',
          mixBlendMode: 'screen',
        }}
      />
    </div>
  )
}

// ─── List Row ─────────────────────────────────────────────────────────────────
// `showDownloadState` is the same parent-only rule VideoCard uses: the child
// viewer sees a title, a duration and nothing else — no queued / paused /
// failed wording, no error text, no retry. (Channel already filters a
// viewer's list down to ready videos; this is the second lock on that door.)
function VideoListRow({
  video,
  isEditorMode,
  showDownloadState,
  isActiveDownload,
  onPlay,
  onDelete,
  onRetry,
}: {
  video: Video
  isEditorMode: boolean
  showDownloadState: boolean
  isActiveDownload?: boolean
  onPlay: () => void
  onDelete?: () => void
  onRetry?: () => void
}) {
  const [hovered, setHovered] = useState(false)
  const [focused, setFocused] = useState(false)
  const [deleteBtnHovered, setDeleteBtnHovered] = useState(false)
  const isReady = video.downloadState === 'ready'
  const isError = video.downloadState === 'error'
  // Controls that are normally revealed by hover must also appear for
  // keyboard focus.
  const revealControls = hovered || focused

  const duration = (() => {
    const s = video.durationSeconds
    if (!s) return ''
    const h = Math.floor(s / 3600)
    const m = Math.floor((s % 3600) / 60)
    const sec = s % 60
    if (h > 0) return `${h}:${m.toString().padStart(2, '0')}:${sec.toString().padStart(2, '0')}`
    return `${m}:${sec.toString().padStart(2, '0')}`
  })()

  return (
    <div
      role={isReady ? 'button' : undefined}
      tabIndex={isReady ? 0 : undefined}
      aria-label={isReady ? video.title : undefined}
      onKeyDown={isReady ? activateOnKey(onPlay) : undefined}
      onMouseEnter={() => setHovered(true)}
      onMouseLeave={() => setHovered(false)}
      onFocus={() => setFocused(true)}
      onBlur={e => {
        if (!e.currentTarget.contains(e.relatedTarget as Node | null)) setFocused(false)
      }}
      onClick={isReady ? onPlay : undefined}
      style={{
        display: 'flex',
        alignItems: 'center',
        gap: 14,
        padding: '8px 12px',
        borderRadius: 10,
        background: revealControls ? 'var(--surface)' : 'transparent',
        cursor: isReady ? 'pointer' : 'default',
        transition: 'background 140ms cubic-bezier(0.89,0,0.14,1)',
      }}
    >
      {/* Thumbnail */}
      <div style={{
        width: 80,
        height: 45,
        borderRadius: 6,
        overflow: 'hidden',
        flexShrink: 0,
        background: 'var(--surface-el)',
        position: 'relative',
      }}>
        {video.thumbnailPath && (
          <Thumb
            video={video}
            style={{ width: '100%', height: '100%', objectFit: 'cover' }}
          />
        )}
        {duration && (
          <div style={{
            position: 'absolute',
            bottom: 2,
            right: 2,
            background: 'rgba(0,0,0,0.8)',
            borderRadius: 3,
            padding: '1px 4px',
            fontSize: 11,
            fontWeight: 700,
            color: 'white',
          }}>
            {duration}
          </div>
        )}
      </div>

      {/* Title */}
      <div style={{ flex: 1, minWidth: 0 }}>
        <p style={{
          fontSize: 14,
          fontWeight: 500,
          color: isReady ? 'var(--text-primary)' : 'var(--text-secondary)',
          whiteSpace: 'nowrap',
          overflow: 'hidden',
          textOverflow: 'ellipsis',
          letterSpacing: '-0.01em',
        }}>
          {video.title}
        </p>
      </div>

      {/* State — parent surfaces only */}
      <div style={{ flexShrink: 0, display: 'flex', alignItems: 'center', gap: 8 }}>
        {showDownloadState && (
          <RowDownloadState
            video={video}
            isActiveDownload={isActiveDownload}
            onRetry={onRetry}
            onRemove={onDelete}
          />
        )}
        {isEditorMode && onDelete && !isError && (
          <button
            type="button"
            aria-label={`Remove ${video.title}`}
            title="Remove video"
            onMouseEnter={() => setDeleteBtnHovered(true)}
            onMouseLeave={() => setDeleteBtnHovered(false)}
            onClick={(e) => { e.stopPropagation(); onDelete() }}
            style={{
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'center',
              width: 28,
              height: 28,
              borderRadius: 6,
              border: `1px solid ${deleteBtnHovered ? 'rgba(248,113,113,0.55)' : 'rgba(248,113,113,0.3)'}`,
              background: deleteBtnHovered ? 'rgba(248,113,113,0.22)' : 'rgba(248,113,113,0.1)',
              color: 'var(--destructive)',
              cursor: 'pointer',
              opacity: revealControls ? 1 : 0,
              transform: revealControls ? 'scale(1)' : 'scale(0.8)',
              transition: 'opacity 140ms cubic-bezier(0.89,0,0.14,1), transform 180ms cubic-bezier(0.89,0,0.14,1), background 120ms cubic-bezier(0.89,0,0.14,1), border-color 120ms cubic-bezier(0.89,0,0.14,1)',
              pointerEvents: revealControls ? 'auto' : 'none',
            }}
          >
            <svg width="12" height="12" viewBox="0 0 11 11" fill="none" aria-hidden>
              <path d="M2 2.5H9M3.5 2.5V2A1 1 0 0 1 4.5 1H6.5A1 1 0 0 1 7.5 2V2.5M4 4.5V8.5M7 4.5V8.5" stroke="currentColor" strokeWidth="1.2" strokeLinecap="round" />
              <path d="M2.5 2.5L3 9.5H8L8.5 2.5" stroke="currentColor" strokeWidth="1.2" strokeLinecap="round" strokeLinejoin="round" />
            </svg>
          </button>
        )}
      </div>
    </div>
  )
}

// Download state for one list row — mounted only on parent surfaces, so the
// child viewer's rows never even subscribe to the clock.
function RowDownloadState({
  video,
  isActiveDownload,
  onRetry,
  onRemove,
}: {
  video: Video
  isActiveDownload?: boolean
  onRetry?: () => void
  onRemove?: () => void
}) {
  const { state } = useAppStore()
  const now = useNow()
  const gate = state.downloadGate

  // `isActiveDownload` can lag a pause by a tick; only believe it while the
  // gate is open (or unknown on an older Swift build). Same as VideoCard.
  const live = isActiveDownload === true
    && video.downloadState === 'queued'
    && (!gate || gate.kind === 'open')
  const shown: Video = live ? { ...video, downloadState: 'downloading' } : video
  const status = itemStatus(shown, gate, now, undefined, state.nowPlayingVideoId !== undefined)
  const isError = video.downloadState === 'error'

  if (video.downloadState === 'ready') {
    return (
      <svg width="14" height="14" viewBox="0 0 14 14" fill="none" aria-hidden>
        <circle cx="7" cy="7" r="5.5" fill="none" stroke="#34d399" strokeWidth="1.5" />
        <path d="M4.5 7L6.5 9L9.5 5" stroke="#34d399" strokeWidth="1.3" strokeLinecap="round" strokeLinejoin="round" />
      </svg>
    )
  }
  if (!status) return null

  return (
    <>
      <span
        title={isError ? failureReason(video) : status.detail}
        style={{
          display: 'flex',
          alignItems: 'center',
          gap: 6,
          fontSize: 13,
          whiteSpace: 'nowrap',
          color: isError
            ? '#fca5a5'
            : status.tone === 'accent' ? 'var(--accent)' : 'var(--text-secondary)',
        }}
      >
        <StatusGlyph icon={status.icon} tone={status.tone} size={14} />
        {status.label}
      </span>
      {isError && onRetry && (
        <button
          type="button"
          className="lt-btn-retry"
          onClick={(e) => { e.stopPropagation(); onRetry() }}
          style={{ fontSize: 13 }}
        >
          Try again
        </button>
      )}
      {isError && onRemove && (
        <button
          type="button"
          className="lt-btn-xs secondary"
          onClick={(e) => { e.stopPropagation(); onRemove() }}
          style={{ flex: 'none', fontSize: 13, padding: '5px 12px' }}
        >
          Remove
        </button>
      )}
    </>
  )
}

// ─── Favorites filter pill ────────────────────────────────────────────────────
function FavoritesFilterPill({
  active,
  label,
  accent,
  onClick,
}: {
  active: boolean
  label: string
  accent?: boolean
  onClick: () => void
}) {
  return (
    <button
      type="button"
      onClick={onClick}
      style={{
        display: 'inline-flex',
        alignItems: 'center',
        gap: 5,
        height: 28,
        padding: '0 12px',
        borderRadius: 99,
        background: active
          ? (accent ? 'rgba(248,113,113,0.18)' : 'var(--accent-dim)')
          : 'rgba(255,255,255,0.04)',
        border: `1px solid ${
          active
            ? (accent ? 'rgba(248,113,113,0.45)' : 'rgba(155,93,229,0.32)')
            : 'rgba(255,255,255,0.10)'
        }`,
        color: active
          ? (accent ? '#fca5a5' : 'var(--accent)')
          : 'var(--text-secondary)',
        fontSize: 12,
        fontWeight: 600,
        cursor: 'pointer',
        outline: 'none',
        transition: 'background 160ms ease, border-color 160ms ease, color 160ms ease',
      }}
    >
      {accent && (
        <svg width="10" height="10" viewBox="0 0 10 10" fill="none">
          <path d="M5 8.5S1 6.3 1 3.8C1 2.6 1.9 1.7 3 1.7c.7 0 1.3.4 1.7 1 .4-.6 1-1 1.7-1 1.1 0 2 .9 2 2.1 0 2.5-4 4.7-4 4.7z"
            fill={active ? '#fca5a5' : 'none'}
            stroke="currentColor"
            strokeWidth="1.2"
            strokeLinejoin="round"
          />
        </svg>
      )}
      {label}
    </button>
  )
}

