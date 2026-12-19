# LocalTube — Playback-lag audit (role: playback-lag)

Date: 2026-12-18. Repo: /home/user/LocalTube, branch claude/lucid-wozniak-aak0lk (HEAD 9e425b6). Read-only audit; nothing in the repo was modified.

## 1. Summary

The owner's symptom ("super laggy and unusable while downloading") has one dominant cause and several amplifiers. All of it is confirmed from code; nothing was run (no Mac).

**Dominant cause.** Up to 4 `yt-dlp` processes, each followed by an `ffmpeg` merge and thumbnail conversion, run at default priority. There is no `qualityOfService`, `nice` or I/O policy anywhere (`ShellRunner.makeProcess`, ShellRunner.swift:289-310), and no link between "a video is playing" and "children are running". They share CPU, disk and network with the player. The player is configured with `automaticallyWaitsToMinimizeStalling = false` (PlayerState.swift:154). Per Apple's docs, a buffer underrun then drops `rate` to 0 and does not auto-resume, while `PlayerState.isPlaying` stays `true` (PL-02). A disk-I/O hiccup can therefore freeze the video and the UI can still show "playing".

**Amplifiers.**
- The React UI is never paused during playback. The native player panel deliberately leaves the title bar exposed (PlayerOverlayController.swift:68), so WebKit still sees its window as visible and does not throttle the page. Behind the player the page keeps re-rendering the whole tree on every progress tick, cross-fading eight full-screen blurred layers every 9 s (AmbientBackground), running infinite CSS spinners, and decoding every thumbnail.
- Every download completion, error and channel-sync state change pushes a full library snapshot through a JSON → ASCII-escape → base64 → `evaluateJavaScript` pipeline on the main actor.
- Launch and midnight maintenance (verify scan, ffmpeg thumbnail regeneration, yt-dlp channel sync, banner fetch) is not gated by playback either.

**Beyond downloads.**
- A failed `AVPlayerItem` (corrupt or unsupported file) shows a black screen with no message and no error state (PL-10).
- The yt-dlp format strings can fall through to AV1/VP9. Nothing verifies playability after download (PL-11).
- No display-sleep or idle-sleep assertion is taken by the app (PL-12).
- A scheduled Sparkle update alert can steal key focus mid-video (PL-13).
- Resume-position persistence is clean: about 1.1 DB writes per 5 s, no bridge emit, no store churn. It does leave the "Resume at" label stale (PL-17).

**Deliverables below.**
- Ranked load table (section 4).
- Findings PL-01 to PL-24 (section 5).
- A concrete Playback Mode design with exact Swift and TS targets and code sketches (section 6).
- Verification checklist for a Mac (section 8).

## 2. Method

- Read: `Player/PlayerState.swift`, `Player/VideoPlayerView.swift`, `Bridge/PlayerOverlayController.swift`, `Bridge/BridgeEventEmitter.swift`, `Bridge/WebWindowController.swift`, `Bridge/ThumbnailURLSchemeHandler.swift`, `Bridge/LocalTubeBridge.swift` (play and state paths), `App/AppDelegate.swift`, `State/AppState.swift` (sync, resume), `State/LibraryStore.swift` (resume), `Services/DownloadService.swift`, `ShellRunner.swift`, `ThumbnailService.swift`, `ChannelSyncService.swift`, `LibraryMaintenanceService.swift` (verify and thumbnail regeneration), `Database/DatabaseService.swift`, `Models/AppSettings.swift`, `Utilities/AppLogger.swift`, `StringExtensions.swift`, `Scripts/package_app.sh`.
- WebUI: `store.ts`, `bridge.ts`, `App.tsx`, `main.tsx`, `index.css`, `AmbientBackground.tsx`, `Library.tsx`, `Channel.tsx` (ambient and observers), `QueueTray.tsx`, `VideoCard.tsx`, `lib/useThumbnailPreloader.ts`. Also greps across the WebUI for `backdrop-filter`, `infinite`, `setInterval`, `requestAnimationFrame`, `IntersectionObserver`, `console.*`.
- Payload-size estimate: a Python script (scratch only) built representative `Video.bridgePayload()` objects.
- Read `AUDIT_2026-09.md` first. Nothing from it is re-reported except where the fix is incomplete (the 0.5 s progress throttle exists but the JS side defeats it, PL-06).
- External claims are grounded with web searches. Where a search was inconclusive it is marked "knowledge" or "unverified". Items that need a Mac to prove are listed in section 8.

## 3. Best practices (with sources)

| # | Practice | Rationale | Source |
|---|---|---|---|
| BP1 | Mark all non-interactive child work as background QoS (`Process.qualityOfService = .background`). | Background QoS throttles CPU, disk and network I/O. The user-visible player keeps its priority. | Apple, Energy Efficiency Guide for Mac Apps, "Prioritize Work at the Task Level / with QoS": https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/PrioritizeWorkAtTheAppLevel.html |
| BP2 | Local playback should observe `timeControlStatus`, `reasonForWaitingToPlay` and `AVPlayerItem.status` and surface failures. With `automaticallyWaitsToMinimizeStalling = false`, a stall sets `timeControlStatus = .paused` and `rate = 0`. | App state must derive from the player, not from a local boolean. | Apple docs: https://developer.apple.com/documentation/avfoundation/avplayer/automaticallywaitstominimizestalling and https://developer.apple.com/documentation/avfoundation/controlling-the-transport-behavior-of-a-player; forum confirmation: https://developer.apple.com/forums/thread/649391 |
| BP3 | Hold an activity assertion while video plays: `ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason:)`. Check with `pmset -g assertions`. The API does not stop the screen saver. | A child's show must not be interrupted by display sleep. | https://developer.apple.com/documentation/foundation/processinfo/activityoptions (NSProcessInfo activity options); forum https://developer.apple.com/forums/thread/26776 |
| BP4 | Pages that are not visible should not run animation. rAF is paused in hidden pages; CSS can pause everything under a root flag. A parent should also hide the WKWebView (`isHidden`) while a native layer covers it. | WebKit pauses rAF and throttles timers when the page is not visible. `NSWindow.occlusionState` stays visible if any part of the window is visible, which is the case here. | MDN `requestAnimationFrame` ("paused in background tabs / hidden iframes"): https://developer.mozilla.org/docs/Web/API/Window/requestAnimationFrame; Apple `NSWindow.OcclusionState` (knowledge). WebKit has no public API to pause animations (bug 248020 discusses private API): https://auto-bugs.webkit.org/show_bug.cgi?id=248020 |
| BP5 | Smooth seeking: don't issue a new zero-tolerance seek per drag event. Chase seeks (one in flight, then the latest target). Use non-zero tolerance for ±10 s jumps. | Zero-tolerance seeks on long-GOP H.264 decode from the previous keyframe each time. | Apple QA1820 "Smooth seeking": https://developer.apple.com/library/archive/qa/qa1820/_index.html (knowledge) |
| BP6 | yt-dlp: choose codecs with explicit filters (`-S vcodec:h264,res,acodec:m4a` or `[vcodec^=avc1]`). Default sort ranks av01 and vp9 above h264. Always cap fallbacks. | Hardware decode on every Mac is H.264 and HEVC. AV1 hardware decode is M3 and later. M1/M2 behaviour is unresolved in the sources found (software path or failure). | yt-dlp format sorting docs (mirror): https://yt-dlp-docs.netlify.app/docs/basic-usage/sorting-formats; AV1 on Apple silicon: https://developer.apple.com/forums/thread/739953 and https://trac.ffmpeg.org/ticket/10642 |
| BP7 | Sparkle: suppress scheduled alerts while the app is busy. Use `SPUUpdaterDelegate.updaterMayCheck(forUpdates:)` and `SPUStandardUserDriverDelegate.supportsGentleScheduledUpdateReminders` with `standardUserDriverShouldHandleShowingScheduledUpdate(_:andInImmediateFocus:)` (Sparkle 2.2+). | A modal alert must not take focus from a kids' video. | https://sparkle-project.org/documentation/gentle-reminders/ and https://sparkle-project.org/documentation/api-reference/Protocols/SPUStandardUserDriverDelegate.html |
| BP8 | SQLite WAL with `synchronous=NORMAL` is the documented performance setting: commits are not fsynced individually, and the database is still consistent after a crash (it can lose the most recent commits on power loss). | Fine for resume positions and download-state writes. | https://www.sqlite.org/wal.html (knowledge) |
| BP9 | Keep high-frequency state out of broad React context. Use an external store with selectors (`useSyncExternalStore`) or split contexts. `backdrop-filter` is expensive over animated content. | A new context value re-renders every consumer. | React docs "useContext" caveats and `useSyncExternalStore`: https://react.dev/reference/react/useSyncExternalStore; web.dev on `backdrop-filter` and composited animations (knowledge) |
| BP10 | Prefer `WKWebView.callAsyncJavaScript(_:arguments:in:contentWorld:)` for passing data into JS. Arguments are serialised by WebKit with no string building, no base64 and no ASCII escaping. | Removes three copies of a large payload. | Apple `WKWebView.callAsyncJavaScript` docs (knowledge) |
| BP11 | `AVPlayerView.allowsVideoFrameAnalysis = false` (macOS 13+) unless Live Text on paused frames is wanted. | Avoids VisionKit work on paused frames. | Apple AVKit docs (knowledge) |

## 4. Ranked list of every background load source

"Impact" is the estimated effect on smooth playback while a video is on screen (S = severe, H = high, M = medium, L = low, none = checked, not a problem). Numeric estimates are reasoning from code, not measurements.

| Rank | Source | Where | Resource | Impact | Fix (defer / throttle / pause / remove) |
|---|---|---|---|---|---|
| 1 | Up to 4 concurrent yt-dlp plus ffmpeg merge and `--convert-thumbnails` (also ffmpeg, per video), at default QoS | DownloadService.swift:35, 195-209, 319-351; ShellRunner.swift:289-310 | CPU, disk (external HDD seek thrash), network | S | Hard gate: no start while watching; terminate and re-queue running ones on play (not SIGSTOP, see PL-01). `qualityOfService = .background`. Concurrency 1 (2 at most). `-threads 1/2` for ffmpeg. |
| 2 | Disk contention plus `automaticallyWaitsToMinimizeStalling = false`: stall yields `rate = 0` with `isPlaying == true` | PlayerState.swift:154, 42 | Disk to player | H (the "freeze") | Observe `timeControlStatus`; derive `isPlaying`; auto-resume or surface "buffering". Remove downloads from the picture (rank 1). |
| 3 | WebKit page stays "visible" behind the panel: no rAF, timer or animation throttling | PlayerOverlayController.swift:68-72; WebWindowController.swift:129-139 | WebContent plus GPU process CPU/GPU | H (enables ranks 4-9) | Playback Mode: `data-playback` CSS flag plus `webView.isHidden = true`. |
| 4 | AmbientBackground: 4 layers x 2 `<img>`, each `blur(64px)/(40px) saturate()`, scale 1.3, `mix-blend-mode: screen`, 1.4 s cross-fade every 9 s, runs for as long as Library is mounted (the whole watch) | AmbientBackground.tsx:44-60, 112-143; Library.tsx:96-111, 193 | GPU (raster of new blurred layer every 9 s), GPU memory (est. up to ~450 MB of backing store on a 4K output, ~110 MB at 1080p) | H (periodic frame drops) | Unmount layers and clear the interval in Playback Mode. Cap `MAX_LAYERS` at 2. |
| 5 | Full-library `stateUpdate` snapshots: on every download complete or error, twice per channel sync, on banner update, scan complete, library-status change | AppDelegate.swift:353-361; WebWindowController.swift:187-217; AppState.syncChannel (posts at start and end); LocalTubeBridge.swift (19 sites) | Main actor (JSONSerialization + per-byte ASCII loop + base64), WebKit IPC, JS `atob` + `JSON.parse` + React reconcile | M-H (main thread freeze of tens to hundreds of ms per emit at 300-3000 videos) | Suppress and coalesce while playing (design, 6.3). Replace string building with `callAsyncJavaScript`. |
| 6 | Progress events: 4 yt-dlp x 2/s = 8 `evaluateJavaScript` calls/s, each producing a whole-tree React render | DownloadService.swift:337-351; store.ts:115-160, 515-535, 587-605 | WebContent CPU, main-actor hops | M | Dropped while playing. Also fix store identity (PL-06). Becomes moot once downloads cannot run during playback, but still matters at 11pm-4am when the admin browses. |
| 7 | Launch and midnight maintenance: `verify()` scan (detached utility), sequential ffmpeg thumbnail regeneration, `autoSyncSourceChannels` (a yt-dlp per source channel, sequential), banner fetches, `resumePendingDownloads` | AppDelegate.swift:101-120, 138-142; LibraryMaintenanceService.swift:211, 305-340; AppState.swift:~440-510 | CPU, disk, network at launch, plus midnight | M (high if a kid starts a video within a minute of launch) | Route through the same `PlaybackGate`. Run only when not watching. Pause the regeneration task on play. |
| 8 | Infinite CSS animations: `.spinner` (VideoCard.tsx:184, ChannelCard.tsx:459, EditorShell.tsx:139, Library.tsx:250), `.lt-eq-bar` (QueueTray.tsx:370), `pulse-glow` (PIN screens) | index.css:343-370 | Keeps WebContent and compositor producing 60 fps frames | M | `html[data-playback] * { animation: none !important }`. Hidden WKWebView. `prefers-reduced-motion` (none exists in index.css). |
| 9 | 54 `backdrop-filter` sites. Several sit over animated content (ambient cross-fade, spinners, progress bars), so each re-blurs per frame | index.css:111-128, 195-578; Library.tsx:205, 338, 577; Channel.tsx:461-756; ChannelCard.tsx:46-452; VideoCard.tsx:298, 342 | GPU | M | Disabled in Playback Mode. Long-term: replace with solid translucent fills on the 10-foot UI. |
| 10 | SwiftUI controls overlay: 4 `.ultraThinMaterial` discs and shadows (radius up to 28) always in the tree, `opacity` 0 when hidden. `currentTime` (2 Hz) invalidates `ScrubBar` even when hidden | VideoPlayerView.swift:168-244, 313-350, 380-441; PlayerState.swift:158-166 | GPU (backdrop blur of live video while visible), main (2 Hz) | M while visible, L hidden | Mount controls only when `controlsVisible`. Replace materials with plain translucent fills. Update `currentTime` only when visible. |
| 11 | Full thumbnail decode of every video at launch (`useThumbnailPreloader`) plus main-thread synchronous file reads in the scheme handler | useThumbnailPreloader.ts:30-41; ThumbnailURLSchemeHandler.swift:36-38 | Main actor I/O, WebContent decode, memory | L-M at launch/library mount | Preload only visible channels (or drop it); scheme handler reads off-main via a utility queue. |
| 12 | Sparkle scheduled check, alert window, and later download/relaunch | AppDelegate.swift:22-23; package_app.sh:67 | Focus theft, network | L frequency, high consequence | Delegates (BP7) gated on playback. |
| 13 | Resume-position saves: ~1.1 per 5 s, main hop plus in-memory update plus DB actor write (WAL, FULL sync) | PlayerState.swift:158-166, 144-147; LibraryStore.swift:606-616; DatabaseService.swift:428-438 | Trivial | none | Optional `synchronous=NORMAL`; skip the redundant `Task` hop. |
| 14 | Logging (os.Logger plus serial file queue) | AppLogger.swift | Trivial | none | No change. Nothing logs per frame or per tick during playback. |
| 15 | 5 s folder poll timer and midnight observer | AppDelegate.swift:146-163, ~125-142 | Trivial | none | Poll timer exists only while the folder is unavailable. Midnight handler is a one-shot sync (rank 7). |
| 16 | `ShellRunner` per-line `Task { @MainActor }` hops (all lines, not just progress lines) | DownloadService.swift:333-351 | Main actor wake-ups (~40/s at 4 processes) | L | Filter and throttle off-main before hopping. |

## 5. Findings

Severity scale: critical, high, medium, low. Effort S/M/L.

### PL-01 [critical] Downloads and all other child processes run at default priority and are not tied to playback

- Where: DownloadService.swift:35 (`maxConcurrent = 4`), 195-209 (`processNext` fills slots), 319-351 (`ShellRunner.stream`); ShellRunner.swift:289-310 (`makeProcess` sets no `qualityOfService`; grep for `qualityOfService`, `nice`, `taskpolicy` in Sources finds nothing); also ThumbnailService.swift:16 (ffmpeg), DownloadService.swift:425 (ffprobe), 521 (yt-dlp title), ChannelSyncService.swift:28 (yt-dlp flat-playlist), DownloadService.swift:474 (`refreshThumbnails`).
- Evidence: nothing in the download or process layer references playback state. `PlayerOverlayController.show/hide` only emit `nowPlayingChanged` to JS (PlayerOverlayController.swift:84, 260).
- Impact: this is the owner's reported lag. Each video costs two yt-dlp spawns (title, then download), an ffmpeg merge that reads and writes the whole file, an ffmpeg thumbnail conversion, and an ffprobe, with 4 in parallel. All inherit the app's QoS.
- Fix:
  1. Add a central `PlaybackGate` (pure Foundation type) and consult it before every `Process` launch (section 6.1).
  2. On play, terminate live children and re-queue their videos to `.queued`; do not SIGSTOP. A stopped process emits no output, so the 10-minute inactivity watchdog (ShellRunner.swift:223-236) would SIGTERM it, which stays pending for a stopped process, then SIGKILL after 3 s. The video would then be marked `error: stalled` (PL-01a). yt-dlp resumes the `.part`. Terminate and re-queue is safe.
  3. Set `process.qualityOfService = .background` in `makeProcess` for every non-interactive caller. Add an `interactive: Bool` parameter for the few that must be responsive. Pass `-threads 2` to ffmpeg.
  4. Drop `maxConcurrent` to 1 or 2.
- Effort: M.

### PL-02 [high] `automaticallyWaitsToMinimizeStalling = false` with no `timeControlStatus` observation

- Where: PlayerState.swift:154 (setting), 42 (`isPlaying = true` set before ready), 77-83 (`togglePlayPause` flips a local boolean).
- Evidence: Apple documents that with the property false and an empty playback buffer, `timeControlStatus` becomes `.paused` and `rate` 0, and nothing resumes it (sources in BP2). `PlayerState` never observes `rate`, `timeControlStatus`, `AVPlayerItem.isPlaybackBufferEmpty`, or `AVPlayerItemPlaybackStalled`. The play button keeps showing "pause" over a frozen frame, and the user has no way to know to press play except by guessing.
- Impact: under disk contention (rank 1) the video freezes and may not recover on its own. This is the likely mechanical meaning of "unusable", beyond just slowness.
- Fix: keep the setting false only if you add observation. Otherwise delete the line (default true is fine for local files; Apple's own advice for file playback is the default). Add KVO on `player.timeControlStatus` (via Combine `publisher(for:)`) and derive `isPlaying = status != .paused`. If the status is `.paused` while `isPlaying` was intended true and `currentTime < duration - 1`, call `player.play()` after a short delay (stall recovery). Surface `.waitingToPlayAtSpecifiedRate` as a visual spinner.
- Effort: S-M.

### PL-03 [high] The WebKit page is never paused during playback

- Where: PlayerOverlayController.swift:68-77 (panel sized to the content view only, "leaves title bar exposed"); WebWindowController.swift:129-139 (titled window, `webView` is the content view); React has no playback flag except `nowPlayingVideoId`, used only at QueueTray.tsx:263.
- Evidence: a titled window with a visible 28 pt title strip is never fully occluded, so `occlusionState` stays visible (knowledge; unverified on Mac). WebKit therefore keeps the page visible and unthrottled. Library, Channel or Editor stays mounted behind the opaque panel with every animation and store subscription alive.
- Fix: Playback Mode (section 6.2): a CSS flag plus an AppKit hide of the web view.
- Effort: M.

### PL-04 [high] AmbientBackground: heavy GPU layers on a timer for as long as Library is mounted

- Where: AmbientBackground.tsx:44-60 (9 s interval, `MAX_LAYERS` 4), 112-143 (two blurred images per layer, scale 1.3, screen blend, opacity transitions); Library.tsx:193.
- Evidence: up to 8 filtered images, each larger than the viewport. A new layer must rasterize two large blurs every 9 s, and any `backdrop-filter` above them (top bar Library.tsx:205, cards) re-blurs during the 1.4 s fade. Memory estimate: 3840x2160x4 B x 1.69 (scale) is about 56 MB per image, so about 450 MB for 8 on a 4K output; about 112 MB at 1080p (assumption: layers are backed at screen size times scale).
- Bug: the rotation effect depends on `[sources, cycleMs]` (line 60), and `ambientSources` (Library.tsx:96) is a `useMemo` over `visibleChannels` and `videos`. Every download progress tick replaces `videos`, which creates a new array and resets the interval. During downloads the ambient never rotates; with downloads off it rotates for the whole watch.
- Fix: gate on a `paused` prop (Playback Mode). Depend on `sourcesSig` rather than array identity. Reduce `MAX_LAYERS` to 2 with the same visual.
- Effort: S.

### PL-05 [medium-high] Full snapshot emits on the main actor

- Where: BridgeEventEmitter.swift:15-47 (`emit`), 297-345 (`bridgePayload`); triggers: AppDelegate.swift:353-361 (every download completed and error), WebWindowController.swift:187-217 (sync-state, banner, library-status), AppState.syncChannel (start and end of every channel), LocalTubeBridge.swift (19 call sites of `emitStateUpdate`).
- Evidence: `Video.bridgePayload()` is about 0.66 KB of JSON per video (measured on a representative object in a Python script; the code comment at BridgeEventEmitter.swift:~125 claims "~1.5 MB for 300 videos", which looks too high). A 300-video library is about 0.2 MB JSON (0.27 MB base64); 3000 videos about 2 MB (2.7 MB base64). Cost chain: `JSONSerialization` (main) → `asciiSafeJSONString` (per-byte `Character` append, StringExtensions.swift:118-155) → `base64EncodedString` → `evaluateJavaScript` string → in JS `atob` + `JSON.parse` + reducer replaces `videos` for every channel → full re-render. A 100-channel sync during watch means 200+ of these.
- Fix: suppress and coalesce while playing (6.3). Use `callAsyncJavaScript` with the dictionary as an argument (BP10), which removes the ASCII-escape and base64 steps entirely. Only send a changed-channel diff on completion (`videosUpserted`) instead of the whole snapshot.
- Effort: M.

### PL-06 [medium] Download progress defeats the React optimisations; the whole tree re-renders per tick

- Where: store.ts:515-535 (rAF coalescing), 115-160 (reducers), 587-605 (provider value).
- Evidence:
  - The Swift side already throttles to 0.5 s per video (DownloadService.swift:341-344), so at most ~8 events/s arrive, below the 60 Hz frame cap. rAF batching therefore merges nothing in practice (the comment "6-12 events/sec into ≤1 per frame" describes a problem that does not exist at that rate).
  - Each tick builds a new `videos` object (and arrays per channel); `store` is a fresh object on every provider render (store.ts:587), so every `useAppStore()` consumer re-renders. `VideoCard` is memoized, but `Library` and `Channel` recompute `useMemo`s keyed on `videos`, including `channelActivity` sorting when `sort === 'recent'` (Library.tsx:77-79). `useThumbnailPreloader(state.videos)` (App.tsx:140) walks every video on each tick.
  - `ambientSources` identity changes (PL-04).
- Fix: during playback drop progress events entirely (6.3). Longer term, hold progress outside the main store (a tiny external store with per-video subscriptions, `useSyncExternalStore`) so only the card that shows the percentage renders.
- Effort: S for the drop, M for the store split.

### PL-07 [medium] Launch and midnight maintenance is not gated

- Where: AppDelegate.swift:101-120 (`startLibraryServices`: `verify`, `resumePendingDownloads`, `autoSyncSourceChannels`); 138-142 (midnight); LibraryMaintenanceService.swift:305-340 (`scheduleThumbnailRegeneration`: sequential ffmpeg per missing thumbnail); AppState.swift:~446-515 (sync plus banner download).
- Evidence: none consults playback. At launch the app is exactly when a child presses play within seconds.
- Fix: all go through `PlaybackGate.runWhenIdle`; the thumbnail regeneration task checks `PlaybackGate.isWatching` per item and pauses; sync (metadata-only) is allowed only outside watch time. This is complementary to the download-window agent's scheduling work.
- Effort: S-M.

### PL-08 [medium] Infinite CSS animations keep the compositor awake

- Where: index.css:343-370; usages listed in the ranking table (rank 8).
- Evidence: `.spinner` is used for every downloading card and for the sync indicator; `lt-eq` runs for the now-playing queue row for the entire video (QueueTray.tsx:370). There is no `prefers-reduced-motion` rule in index.css (grep: none).
- Fix: Playback Mode CSS pauses all; add `@media (prefers-reduced-motion: reduce)`.
- Effort: S.

### PL-09 [medium] Backdrop blurs over animated layers

- Where: 54 occurrences (`grep -rn backdrop-filter`). Examples: Library.tsx:205 (top bar over the ambient), VideoCard.tsx:298/342, ChannelCard.tsx:46/209/293/360/452, index.css:195-273.
- Fix: Playback Mode disables them. Prefer solid translucent backgrounds on the TV UI.
- Effort: S (CSS), M (design pass).

### PL-10 [medium] A failed or corrupt item shows a silent black screen

- Where: PlayerState.swift:49-61. `try? await asset.load(.duration, .tracks)` swallows load errors; the loop `while item.status != .readyToPlay && waited < 100` never checks `.failed`, so it polls for the full 10 s; at line 61 `guard item.status == .readyToPlay else { return }` exits silently. `isPlaying` was already set true (line 42).
- User sees: a black panel with controls and a "pause" icon. There is no toast, no state change on the video, and no re-queue. A file that exists but is corrupt, truncated, or in a codec AVFoundation rejects behaves this way. `handlePlayVideo` checks `fileExists` only (LocalTubeBridge.swift:~361).
- Fix: replace polling with `await asset.load(.isPlayable, .duration)` inside do/catch, and observe `item.publisher(for: \.status)`. On `.failed` or `isPlayable == false`: stop, dismiss the panel, emit a toast ("That video can't be played. It was marked for re-download."), flip the video to `.error` with `downloadError = "Unplayable file"`, and let the admin retry (do not auto-re-queue in a loop; cap at one automatic re-download per video).
- Effort: M.

### PL-11 [medium] Codec policy can still select AV1/VP9, and the result is never verified

- Where: AppSettings.swift:8-33 (`ytDlpFormat`). `.best`: `bestvideo[vcodec^=avc1][height<=1080]+bestaudio[ext=m4a]` / `bestvideo[vcodec^=avc1]+bestaudio` / `bestvideo[ext=mp4]+bestaudio[ext=m4a]` / `best[ext=mp4]` / `best`. DownloadService.swift:319-368 only checks that the output file exists.
- Evidence and risks:
  1. Branch 1 is sound (H.264 plus AAC plays in hardware on every supported Mac).
  2. Branch 2 has no height cap and `bestaudio` may be Opus/webm, which gets muxed into `.mp4`. AVFoundation playback of Opus-in-MP4 is unverified. Result is a possibly silent file.
  3. Branch 3 `bestvideo[ext=mp4]` matches AV1 (av01) in MP4. yt-dlp's default sort ranks av01 above h264 (BP6), so for any video with no avc1 stream (and for 1440p/4K) this picks AV1. AV1 hardware decode is M3 and later (BP6 sources); M1/M2 behaviour is unresolved. That is the "AV1 stalls on first frame" comment at PlayerState.swift:46-48. Software decode of 4K AV1 would produce exactly the lag the owner describes.
  4. Fallback `best` can be a webm; with `-o <name>.mp4` the file keeps the webm payload under an `.mp4` name and AVPlayer cannot play it.
  5. No post-download check of codec, container or playability, so these land as `ready`.
- Fix: (a) add a post-download gate: `ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,pix_fmt,width,height -of json` and `AVURLAsset.load(.isPlayable)`. Accept h264/hevc (8-bit, yuv420p) with aac/mp4a. Otherwise mark `error: unsupported codec (<name>)` and retry with a strict format. (b) Tighten all fallbacks: `[vcodec!*=av01][vcodec!*=vp9]` on each branch, cap height on all of them, and use `[acodec^=mp4a]` for audio. A single clean option: `-S "vcodec:h264,res:1080,acodec:m4a"` with `-f "bv*[vcodec^=avc1]+ba[acodec^=mp4a]/b[ext=mp4][vcodec^=avc1]"`. (c) Add `--remux-video mp4` only if the strict path fails. Never fall through to bare `best`.
- Effort: M.

### PL-12 [medium] No display-sleep / idle-sleep assertion anywhere

- Where: grep across Sources and Scripts for `beginActivity`, `IOPMAssertion`, `idleDisplaySleepDisabled` returns nothing. Only `NSSupportsAutomaticTermination=false` appears (package_app.sh:61).
- Evidence: AVFoundation may take an internal wake assertion while video plays (knowledge, ~80%), but that is undocumented and unverified for a non-activating child panel, and it does nothing while paused (fine) or between autoplay items (a gap of a few hundred ms is also fine). The app should not depend on it. Idle system sleep during the 11pm-4am download window is a separate gap: nothing keeps the Mac awake while the download queue is draining (cross-reference for the download-window agent).
- Fix: `PlaybackActivity` helper. On `show()`: `token = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Playing video")`. On `hide()/dismiss()`: `endActivity(token)`. During active download windows: `[.idleSystemSleepDisabled, .background]` (never `.idleDisplaySleepDisabled`). The screen saver is not blocked by these options (forum result in BP3). On a TV Mac the screen saver should be disabled in macOS settings by the owner, or LocalTube can call `IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep)`, which also covers it in practice (unverified).
- Effort: S.

### PL-13 [medium] Sparkle can interrupt playback

- Where: AppDelegate.swift:22-23 (`SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)`); package_app.sh:67 (`SUEnableAutomaticChecks=true`, so the default daily scheduled check runs with no permission prompt).
- Evidence: a scheduled check finding an update shows the standard alert window and activates the app. The panel is `.nonactivatingPanel` (PlayerOverlayController.swift:116), so key focus moves; space and arrow shortcuts then stop working until a click (the code already works around this at lines 292-295). Return on the alert defaults to "Install Update", which relaunches the app mid-video.
- Fix: implement `SPUUpdaterDelegate.updaterMayCheck(forUpdates:)` returning `!PlaybackGate.isWatching`, and `SPUStandardUserDriverDelegate` with `supportsGentleScheduledUpdateReminders = true` and `standardUserDriverShouldHandleShowingScheduledUpdate(_:andInImmediateFocus:)` returning `false` while watching or not in admin mode (and post a badge to the admin UI instead). Manual "Check for Updates…" stays available.
- Effort: S-M.

### PL-14 [low-medium] Seeking: zero-tolerance seek per drag event; delta computed from a stale `currentTime`

- Where: PlayerState.swift:85-90 (`skip`: `toleranceBefore: .zero, toleranceAfter: .zero`); VideoPlayerView.swift:287-295 (the drag calls `skip(seconds: frac * duration - currentTime)` on every `onChanged`).
- Evidence: each mouse-move starts a new exact seek with no chasing (BP5). `currentTime` is refreshed only every 0.5 s (PlayerState.swift:158), so while playing the computed delta is up to 0.5 s off from the live player time. Held-down arrow keys do the same at key-repeat rate. On H.264 (YouTube keyframes every ~2-5 s), each exact seek decodes from the previous keyframe.
- Fix: absolute-target API `seek(toFraction:)` with a single in-flight seek and a pending target (chase). Use ±1 s tolerance for ±10 s skip buttons and keys; zero tolerance only on scrub release.
- Effort: S.

### PL-15 [low-medium] The play task is not tied to its item

- Where: PlayerState.swift:49-72. The `Task` is not stored or cancelled. It captures `item` and `asset`. On rapid next/previous or autoplay (`playNext`, PlayerOverlayController.swift:88-92) the older task can still write `self.duration` from the old asset (line 53) and issue `seek` and `play` on the player after it holds the new item.
- Fix: keep `playTask`, cancel it in `play()`, and guard `player.currentItem === item` before every mutation.
- Effort: S.

### PL-16 [low] Natural end-of-playback does not release the item

- Where: PlayerOverlayController.swift:253-266 (`dismiss()` does not call `playerState.stop()`; only `hide()` does, line 105-108). After the last video ends in `.exit` mode the panel is ordered out but `AVPlayerItem` and its file handle remain until the next play. On an external drive this can block eject; the decoded last frame also stays resident.
- Fix: call `state.stop()` (or `player.replaceCurrentItem(with: nil)` without saving resume) in `dismiss()` when `advanceOrDismiss` finds nothing next.
- Effort: S.

### PL-17 [low] Resume label is stale; near-end resume not normalized

- Where: the resume write path emits nothing to the bridge (PlayerState.swift:144-147 → AppState.swift:337 → LibraryStore.swift:606-616). `dismiss()` emits only `nowPlayingChanged(nil)` (PlayerOverlayController.swift:260). VideoCard's "Resume at …" label (VideoCard.tsx:~495) keeps the old value until some later full `stateUpdate`.
- Edge: `stop()` saves unless `pos >= duration - 2` (PlayerState.swift:98-106), so quitting at 97% resumes into the credits; `show()` resumes when `> 10` (PlayerOverlayController.swift:79).
- Fix: on dismiss emit `videosUpserted` for the watched video. Treat `pos / duration >= 0.95` as watched (reset to 0). Optionally also persist on `applicationWillTerminate`.
- Effort: S.

### PL-18 [low] Controls overlay renders while hidden; `AVPlayerView.allowsVideoFrameAnalysis` default

- Where: VideoPlayerView.swift:380-441 (every group uses `.opacity(controlsVisible ? 1 : 0)` rather than removal); 168-244 (`Circle().fill(.ultraThinMaterial)`, shadow radius 28); PlayerOverlayController.swift:135-139 (`AVPlayerView` built without setting `allowsVideoFrameAnalysis`, default true on macOS 13+).
- Evidence: opacity-0 SwiftUI subtrees are still laid out and evaluated; `ScrubBar` re-evaluates at 2 Hz from `currentTime`. Whether Core Animation culls hidden `CABackdropLayer`s is unverified. The comment at VideoPlayerView.swift:471-474 ("the time labels re-render the overlay every 0.5 s") is wrong for `@Observable`: only `ScrubBar` reads `currentTime`, so `PlayerControlsOverlay.body` is not invalidated, and the volume slider and autoplay label can be stale.
- Fix: `if playerState.controlsVisible { controlsGroup.transition(.opacity) }`; replace materials with `Color.black.opacity(0.35)` discs; set `avView.allowsVideoFrameAnalysis = false`.
- Effort: S.

### PL-19 [low] Database: default `synchronous=FULL`

- Where: DatabaseService.swift:26-30 (WAL on, no `synchronous`). `updateResumePosition` (428-438) is one autocommit statement; `sqlite3_step` result is ignored.
- Evidence: DB is an `actor` (off main), a single connection; not on the playback path. Each commit fsyncs the WAL. Under download I/O this can take tens of ms on the actor thread but cannot block the main actor.
- Fix: `PRAGMA synchronous=NORMAL;` (BP8). Check the step result and log.
- Effort: S.

### PL-20 [low] Thumbnails: synchronous main-thread reads; decode-everything preload

- Where: ThumbnailURLSchemeHandler.swift:36-38 (`Data(contentsOf:)` on the main thread, WebKit calls scheme handlers there); useThumbnailPreloader.ts:30-41 (`new Image(); img.decode()` for every video in the catalog at hydrate, and for newly appearing ones on each progress tick). The `Image` objects are not retained, so the decoded data may be discarded again by WebKit's cache.
- Fix: read in a `DispatchQueue.global(qos: .utility)` and complete the task from there; preload only the current channel and visible rows, or drop the preloader and rely on `decoding="async"` plus `loading="lazy"`.
- Effort: S-M.

### PL-21 [low] ASCII-escape converter is per-byte

- Where: StringExtensions.swift:118-155 appends a `Character` per ASCII byte and formats `String(format:)` per non-ASCII scalar. Covered by the BP10 fix in PL-05.

### PL-22 [low] Volume is not persisted and the slider can be stale

- Where: PlayerState.swift:93-96 (`setVolume`), 41-49 (no restore); VideoPlayerView.swift:421-427 (`Slider` reads `player.volume`, which is not observable). The `AVPlayer` is created once per app run, so volume persists within a run only. On a TV the TV or Mac system volume is normally what is used.
- Fix: store `volume` on `PlayerState` (observable), persist in settings, apply on init.
- Effort: S.

### PL-23 [low] Per-line main-actor hops

- Where: DownloadService.swift:333-351 creates `Task { @MainActor in guard let p = progress else { return } ... }` for every stdout/stderr line, including the many non-progress lines. PlayerState.swift:158-166 wraps a main-queue observer callback in a `Task { @MainActor }` again.
- Fix: check `progress != nil` and the per-video 0.5 s throttle in a lock-protected structure before hopping.
- Effort: S.

### PL-24 [info] Dead code ships

- `PlayerScreen.tsx` (536 lines) and its `__playerMode` switch (main.tsx:10-14): Swift never sets `__playerMode` (grep: no other occurrence), so it is dead. The legacy SwiftUI `Views/*` (including `VideoPlayerView` hosting use, `ViewerRootView`) are not instantiated by `WebWindowController`. They add bundle size only; delete during cleanup.

## 6. Design

### 6.1 `PlaybackGate` (Foundation-only core, pure, testable)

New file `Sources/LocalTube/Services/PlaybackGate.swift`. It compiles on the Linux typecheck harness (no AppKit).

```swift
@MainActor @Observable
final class PlaybackGate {
    /// Reference-counted: panel visible, even between autoplay items.
    private(set) var watchingCount = 0
    var isWatching: Bool { watchingCount > 0 }
    /// Called by the download service / ShellRunner registry / maintenance.
    var onWatchingChanged: [(Bool) -> Void] = []

    func beginWatching() { watchingCount += 1; if watchingCount == 1 { notify(true) } }
    func endWatching()   { watchingCount = max(0, watchingCount - 1); if watchingCount == 0 { notify(false) } }
}
```

Rules:
- `PlayerOverlayController.show()` calls `beginWatching()` once (guard re-entry with `playerPanel.isVisible`); `playNext()` must not touch the count; `dismiss()` and `hide()` call `endWatching()` exactly once. Use a Bool `watchingToken` in the controller, not a counter, so a double-hide cannot underflow.
- Add a grace period before resuming (`resumeDelay = 30 s`) so a child hopping between videos or autoplay does not thrash start/stop.
- `DownloadService.processNext` first line: `guard !gate.isWatching, DownloadWindow.isOpen(now) else { return }`. On `onWatchingChanged(true)`: `pauseForPlayback()`: for each active item `ShellRunner.forceTerminate(process)`, set `item.state = .waiting`, video `.queued` (DB-persisted via `updateVideoAndPersist`); `activeDownloadCount` is decremented by the existing completion path (the Task's `catch` currently treats a `.cancelled` item as a no-op; use a new `.paused` case so the log and error paths stay accurate). On `false`: `Task { try await sleep(resumeDelay); await processNext() }` if the window is open.
- `ShellRunner.stream/run`: add `LiveProcessRegistry` (lock-protected set of `Process`) and an `isBackground: Bool = true` parameter. `makeProcess` sets `process.qualityOfService = .background` when `isBackground`. `PlaybackGate` can then terminate any non-interactive child, so the maintenance paths (ffmpeg regeneration, sync) are covered without each caller knowing. Callers that must run while watching (none today) opt out.
- Unit tests under `Scripts/linux-tests`: nested begin/end, double end, notify order, a fake `DownloadService` that must not start while watching.

### 6.2 WebUI Playback Mode

Signal: the existing `nowPlayingChanged` event. Nothing new is needed on the wire. Store: derive `playbackActive = state.nowPlayingVideoId !== undefined`.

1. `store.ts`: in the reducer for `nowPlayingChanged` (line 386) nothing changes. In `AppStoreProvider` (line ~483) add `useEffect(() => { document.documentElement.dataset.playback = nowPlayingVideoId ? 'on' : 'off' }, [nowPlayingVideoId])`.
2. `index.css`: add

```css
html[data-playback='on'] *,
html[data-playback='on'] *::before,
html[data-playback='on'] *::after {
  animation-play-state: paused !important;
  transition: none !important;
  backdrop-filter: none !important;
  -webkit-backdrop-filter: none !important;
}
html[data-playback='on'] #root { visibility: hidden; }   /* keeps layout + scroll, stops painting */
@media (prefers-reduced-motion: reduce) {
  *, *::before, *::after { animation-duration: 0.01ms !important; animation-iteration-count: 1 !important; transition-duration: 0.01ms !important; }
}
```

   Use `visibility: hidden`, not `display: none` or unmount, so scroll position, tab state, search text and pagination in Library/Channel survive the video. `will-change` layers on `.lt-video-card` stay but nothing paints.
3. `AmbientBackground.tsx`: read `playbackActive` (via a small `useAppStore` selector) and `return null` while active. Gate the rotation `useEffect` on it (deps `[sourcesSig, cycleMs, paused]`) so the interval is cleared. On resume the seed effect picks a fresh random index. This also frees the ~450 MB (4K) of layer backing store.
4. `Library.tsx:96`: key the `useMemo` for `ambientSources` on a content signature (`join('|')`) so it keeps identity across progress ticks.
5. `QueueTray.tsx:370`: bars get a static style when `playbackActive` (the CSS rule above already covers it).
6. Event drop in `initBridge` callback (store.ts:~505-535): when `playbackActiveRef.current`, drop `downloadProgress*` and `toast` (toasts are queued to a ref and shown on resume). Everything else (diff events) is also dropped, with `dirtyRef.current = true`; on `nowPlayingChanged(null)` call `sendBridge({type:'getState'})` once. This is the simplest correct coalescing: one fresh snapshot instead of N diffs. The Swift side makes the same suppression (6.3), so JS-side dropping is a belt-and-braces guard.
7. AppKit side (phase 2, needs a Mac check): in `WebWindowController` expose `setContentHidden(_:)` and call `webView.isHidden = true` when the panel appears, `false` before the panel is ordered out. Hiding the `NSView` marks the page not visible to WebKit (rAF stops, timers throttle to 1 Hz). Evaluate JS still works. Expected remaining risk: a brief flash on dismiss; order: unhide, then `panel.orderOut` on the next runloop turn. Fall back to the CSS-only mode if the flash is visible.
8. Unmount candidates if memory is a concern: only `AmbientBackground` layers (done in step 3). Everything else stays mounted to preserve state.

### 6.3 Bridge suppression and coalescing (Swift)

`BridgeEventEmitter` gets `var playbackActive = false` and a `dirty` flag:
- `emit(_:payload:)`: if `playbackActive` and the event is not in the allow-list `["nowPlayingChanged", "autoPlaybackModeChanged"]`, set `dirty = true`, drop, and return. (`emitStateUpdate` is dropped the same way.)
- `emitNowPlayingChanged(videoId: nil)` sets `playbackActive = false`; if `dirty`, send one `stateUpdate`, clear `dirty`. `emitNowPlayingChanged(videoId: someId)` sets `playbackActive = true`.
- Also on dismiss emit `videosUpserted` for the watched video (PL-17), or let the single stateUpdate cover it.
- Replace the JS string in `emit` with `callAsyncJavaScript("window.LocalTubeBridge.dispatch(envelope)", arguments: ["envelope": envelope], in: nil, in: .page)`; delete `asciiSafeJSONString` use here. Keep `JSONSerialization.isValidJSONObject` as a guard.

### 6.4 AVPlayer smoothness (Swift, `PlayerState`)

- Replace the ready-wait loop: `try await asset.load(.isPlayable, .duration)`; handle `isPlayable == false` and thrown errors with the PL-10 flow; observe `item.status` for `.failed` and `item.error`.
- `automaticallyWaitsToMinimizeStalling`: remove the line (default true; for local files the player starts instantly anyway) or keep false with `timeControlStatus` KVO and auto-resume (PL-02).
- Add `preferredForwardBufferDuration = 10` (seconds; the default 0 lets the system decide) — Apple docs say it is a hint; useful on slow external drives. Unverified benefit for local files; low priority.
- Keep the 1 s tolerance on resume (good). Make `skip` tolerance 1 s (PL-14).
- `allowsVideoFrameAnalysis = false` on the `AVPlayerView`.
- `beginActivity` / `endActivity` (PL-12) in `PlayerOverlayController.show` and `dismiss`.
- Call `state.stop()` from `dismiss()` when playback ended naturally (PL-16).
- Remove the redundant `Task { @MainActor }` hop and the `truncatingRemainder` window: keep a `lastSavedAt: Double` and save when `seconds - lastSavedAt >= 5` (deterministic one write per 5 s instead of the 1-2 per window of the current modulo trick).
- Sparkle delegates (PL-13).

## 7. Recommendations (exact targets)

| ID | Priority | Title | Files / functions |
|---|---|---|---|
| R1 | P0 | Playback gate core type | New `Services/PlaybackGate.swift`; owned by `AppState`; wired in `PlayerOverlayController.show/dismiss/hide` |
| R2 | P0 | Gate and pause downloads on play | `DownloadService.processNext` (first guard), new `pauseForPlayback()` / `resumeAfterPlayback()`, `DownloadQueueItem.state` gains `.paused`; terminate + re-queue, never SIGSTOP |
| R3 | P0 | Background QoS and process registry | `ShellRunner.makeProcess` (`qualityOfService = .background`), new `LiveProcessRegistry`, `ThumbnailService.extract` `-threads 2`, downloads concurrency 1-2 (`DownloadService.maxConcurrent`) |
| R4 | P0 | Playback Mode (WebUI) | `store.ts` (`data-playback`, event drop, `getState` on resume), `index.css`, `AmbientBackground.tsx`, `Library.tsx:96`, `QueueTray.tsx:370` |
| R5 | P0 | Bridge suppression and cheaper emit | `BridgeEventEmitter.emit` (`playbackActive`, `dirty`, `callAsyncJavaScript`), `PlayerOverlayController.show/dismiss` toggles it |
| R6 | P1 | Stall and failure handling in the player | `PlayerState.play` (load `isPlayable`, KVO `status`, `timeControlStatus`), toast + `markVideo(.error)` on failure via `PlayerOverlayController` callback |
| R7 | P1 | Codec policy and post-download verification | `DownloadQuality.ytDlpFormat` (`AppSettings.swift:8-33`), `DownloadService.downloadVideo` (ffprobe + `isPlayable` gate before `.ready`) |
| R8 | P1 | Power assertions | New `PlaybackActivity` in `PlayerOverlayController`; download-window activity in `DownloadService` |
| R9 | P1 | Sparkle gating | `AppDelegate.swift:22-23` (delegates), `PlaybackGate.isWatching` |
| R10 | P1 | Gate maintenance | `AppDelegate.startLibraryServices`, midnight observer, `LibraryMaintenanceService.scheduleThumbnailRegeneration` |
| R11 | P2 | Seek chase, tolerance | `PlayerState.skip`, `VideoPlayerView.ScrubBar` |
| R12 | P2 | Controls overlay diet | `VideoPlayerView.swift:168-244, 380-441`; `AVPlayerView.allowsVideoFrameAnalysis = false` |
| R13 | P2 | Store identity and progress isolation | `store.ts` (`useMemo` on `store`, or external store with selectors), `useThumbnailPreloader` |
| R14 | P2 | Resume UX | `PlayerOverlayController.dismiss` emits `videosUpserted`; 95% watched rule; save cadence by `lastSavedAt` |
| R15 | P2 | Small items | `PRAGMA synchronous=NORMAL`; scheme handler off-main read; delete dead `PlayerScreen.tsx` and legacy SwiftUI views; volume persistence |

Cross-agent notes: the download-window agent owns the 11pm-4am schedule (`DownloadWindow.isOpen`). `PlaybackGate` should be the only other input to the "may a process start" decision, and `PlaybackGate` plus `DownloadWindow` should live in the Foundation-only core so both are covered by the Linux harness.

## 8. Mac verification checklist (cannot be done here)

1. `pmset -g assertions` while a video plays and while paused: does AVFoundation hold `PreventUserIdleDisplaySleep` on its own?
2. Activity Monitor and Instruments (Core Animation, Time Profiler): WebContent and GPU process CPU with a video playing on the Library screen, before and after Playback Mode. Look for the 9 s ambient spike.
3. Does `webView.isHidden = true` actually stop rAF (log `document.visibilityState` and a rAF counter via a test emit)?
4. Hold a 4K AV1-only test video on an M1/M2: does `AVURLAsset.load(.isPlayable)` return false, or does it play in software?
5. Reproduce a stall: write a large file to the same external drive while playing with `automaticallyWaitsToMinimizeStalling = false`; confirm `rate == 0` and no auto-recovery; confirm the fix.
6. Sparkle: with a newer appcast item, leave a video playing past the scheduled check and confirm no alert appears after R9.
7. `Debug → Slow Animations` and Quartz Debug "Flash screen updates" on the player panel to confirm the controls overlay does not repaint when hidden.

## 9. Checked and clean

- **Resume persistence cadence.** `addPeriodicTimeObserver` at 0.5 s with the `< 0.55` window gives about 1.1 saves per 5 s (1 or 2, never more). Each save is an in-memory update plus one actor write. There is no bridge emit and no store churn, so it cannot cause lag (its only issue is the stale label, PL-17).
- **Database concurrency.** `DatabaseService` is an `actor` with one connection, WAL mode and `busy_timeout` 5000. It is never touched synchronously from the main actor on the playback path. Writes from downloads (start, title, complete) are autocommit single statements.
- **Folder poll timer.** `startFolderPolling` is only started when the library folder is unavailable (AppDelegate.swift:105, 136) and stops on reconnect. It does not run during normal playback.
- **Midnight observer.** A one-shot `.NSCalendarDayChanged` handler, not a polling timer (load is the sync in PL-07).
- **Logging volume.** `AppLogger` logs events, not ticks. The ConsoleMessageHandler relays only `console.*`, and the WebUI has two `console` call sites (bridge timeout and error boundary). There is no per-frame or per-tick logging. Log file rotation at 10 MB is correct.
- **JS-side polling.** The only `setInterval` in the WebUI are AmbientBackground and the PIN lockout countdown (PINEntry.tsx:17, only on that screen). Channel's IntersectionObservers are scroll-driven and idle while the player is up.
- **End-of-playback observers.** There are two `AVPlayerItemDidPlayToEndTime` observers (PlayerState and the controller). They are registered once per object, and the controller removes its token before re-adding (PlayerOverlayController.swift:179-183), so there is no observer accumulation across videos.
- **Keyboard handling.** `PlayerPanel.keyDown` plus the `mouseDown` key-reclaim is correct for a non-activating panel. Esc closes, space toggles.
- **Thumbnail scheme handler security** (root restriction, extension allow-list, no `..`) is already fixed per AUDIT_2026-09 H5. Not re-reported.
- **Resume start tolerance.** The 1 s tolerance on resume seek is the right call.
- **Dead SwiftUI player path.** `VideoPlayerView` as a full view is not instantiated, so its `onDisappear`/`stop()` paths do not run.
