# Backlog triage — LocalTube (branch claude/lucid-wozniak-aak0lk @ 9e425b6)

## Summary
TODO.md is badly stale. Of ~45 open items, about 11 are already done in code, 6 are partial, about 20 are not started, and the legacy SwiftUI shell is dead code. Baseline: WebUI build passes and the committed bundle is fresh. ESLint reports 24 errors, not the 26 in AUDIT_2026-09.md. Only one lint finding is a real defect: the hook-order violation in `Channel.tsx`. The Linux core typecheck and tests pass (4 checks, 0 failures).

## Method
I read all root .md files, then checked every open item with grep and by reading the cited code. I ran `npm ci --legacy-peer-deps --no-audit --no-fund`, `npm run build` and `npx eslint . -f json`. I also ran `Scripts/typecheck-core.sh --test`. `git status` was clean afterwards.

Scratch output is in /tmp/claude-0/s/447827868092/scratchpad/research/eslint.json. Web search was not used for this domain. Sources are marked "knowledge".

## Baseline
- `npm ci`: 199 packages installed.
- `tsc -b && vite build`: PASS in 474 ms.
  - Bundle is `index-Vj9DQRXL.js` at 537.61 kB (145.23 kB gzip).
  - CSS is `index-BGCauS9Y.css` at 24.64 kB.
  - Vite warns that a chunk exceeds 500 kB.
- The committed bundle in `Sources/LocalTube/Resources/WebUI` is not stale. The rebuild produced identical hashed filenames, so `git status` showed no changes. No checkout was needed.
- `npx eslint .`: 24 errors, 0 warnings.
  - `react-hooks/rules-of-hooks`: 15 errors, all in `Channel.tsx` (lines 221, 225, 230, 235, 246, 257, 273, 274, 277, 285, 304, 305, 306, 310, 321).
  - `@typescript-eslint/no-unused-vars`: 5 errors.
    - `AddVideosModal.tsx:10` (`parseYouTubeUrls`).
    - `Channel.tsx:6` (`thumbUrl`), `Channel.tsx:30` (`COLLAPSE_DISTANCE`), `Channel.tsx:31` (`easeOutCubic`), `Channel.tsx:44` (`playlists`).
  - `react-hooks/set-state-in-effect`: 3 errors (`AmbientBackground.tsx:39`, `MountWithExit.tsx:36`, `PlayerScreen.tsx:342`).
  - `react-hooks/purity`: 1 error (`ChannelCard.tsx:103`, `Date.now()` in render).
  - The AUDIT's "26" is stale. The count is now 24.
- `Scripts/typecheck-core.sh --test`: OK, 4 checks, 0 failures. The only test file is `StringSlugTests.swift`.

## Lint, by real impact
- **Real bug: `Channel.tsx:164`.** `if (!channel) return <NotFound/>` sits before about 15 hooks (`useMemo`, `useState`, `useRef`, `useEffect`, `useCallback`). If `channel` goes from present to absent while mounted, the hook count changes and React throws, which blanks the screen.
  - `handleDeleteChannel` (Channel.tsx:182) calls `navigateTo({screen:'library'})` right after `send(deleteChannel)`. That usually avoids the crash.
  - Other removal paths remain: a `channelRemoved` event from a different window, or the stale-ID race on first render. The latent crash is real, but I did not reproduce it.
  - Fix: move the early return below all hooks, with null-safe `channel?.id` in `useMemo` and `useEffect`. Alternatively, split the component into `Channel` (guard) and `ChannelInner`. The split is the safest. It is a pure WebUI change and `npm run build` verifies it.
- Real but benign:
  - `ChannelCard.tsx:103`: `Date.now()` in render. The "new" badge can be stale until the next render.
  - `MountWithExit.tsx:36`: `setState` in an effect. This is the intended mount/unmount-with-exit pattern.
  - `AmbientBackground.tsx:39` and `PlayerScreen.tsx:342`: `setState` in an effect; style-only findings.
- Dead code only: the 5 unused variables. Removing them is trivial and safe.

## Backlog reconciliation (status with evidence)

### Features
| TODO item | Status | Evidence |
|---|---|---|
| Playlists / queue (tray, add-to-queue, reorder, clear, persist, named, auto-advance) | done (largely) | `components/QueueTray.tsx` (417 lines, clear confirm at :294); `Models/Playlist.swift`; `AppState.swift:270-274` (add/remove/reorder/clear); `PlayerOverlayController.swift:215-235` (queue advance). Named multiple playlists were not re-verified. TODO is stale. |
| Auto-playback modes | done | `AppState.swift:23` (`PlaybackMode`), `:277-285`; `PlayerOverlayController.swift:100,235`; `Library.tsx:350` (selector); `Profile.autoPlaybackMode`. |
| Verify favorites filtering | partial | `FavoritesFilterPill` at `Channel.tsx:830-843`; filter at `:237`. Search combined with filter works (`:240-243`). The 0-favorites empty-state wording is unconfirmed. |
| Refresh channel for missing/new videos | done | `AppState.requeueMissingAndFailed` (per AUDIT P5); TODO already ticks it. |
| Search tags | not-started | no `tags` column or migration in `DatabaseMigrations.swift`. |
| Sort videos | partial | `Channel.tsx:10-22,151-161` has default/newest/oldest/title/longest/shortest. It is saved in `localStorage` (`lt-video-sort`), globally rather than per profile. "Most recently viewed" is missing because there is no watch tracking. |
| Watch tracking (`profile_watches`) | not-started | no table. `resumePositionSeconds` is global per video (`Video.swift:21`, `LibraryStore.swift:608`), not per profile. Resume works (`PlayerOverlayController.swift:80`, threshold >10 s). |
| Hide a video | not-started | only `profile_hidden_channels` exists (`DatabaseMigrations.swift:267`, `Library.tsx:41,79,138`). Hidden channels are done; hidden videos are not. |
| Continue-watching rail | not-started | no match for "continue watching" in `WebUI/src`. Resume data exists (`VideoCard.tsx:107,430,496`: progress bar and "Resume at"). |
| Global favorites view | not-started | none. |
| Background channel sync | partial | launch plus midnight sync done. The interval setting is not started. It conflicts with the new 11pm–4am gate, so drop it as obsolete. |
| "Last synced" on channel cards | partial | shown on the channel page (`Channel.tsx:565`). `ChannelCard.tsx` has no `lastSyncedAt`. |
| Bulk operations | not-started | none. |
| Picture-in-picture | not-started | none. |

### Bugs and polish
| Item | Status | Evidence |
|---|---|---|
| Modal exits pop | not-started | `MountWithExit` is used only for the profile picker and PIN entry (`App.tsx:224,227`). Every other modal uses raw `modal-panel` markup (`Channel.tsx:1059,1103`, `Profiles.tsx:366,433`, `Editor.tsx:454`, `QueueTray.tsx:294`). |
| Active-download chip in the library top bar | done | `Library.tsx:240-256` (spinner, title and %). Also `EditorShell.tsx:128`. TODO is stale. |
| Search input loses focus | obsolete / unreproducible | `Channel.tsx:776` is a stable `<input>` in the same component, with no inner component definition. There is no remount path. Deprioritise. |
| Player volume persistence | not-started | `PlayerState.setVolume` (`PlayerState.swift:93`) is in-memory only. No volume code exists in the WebUI. It lives in AVKit, so I could not verify it. |
| Reduce-motion on the React side | not-started | 0 `prefers-reduced-motion` matches in `WebUI/src`. `index.css` has animations at lines 298, 313, 339, 349, 359, 369, 383, 399. Swift checks it only at `VideoPlayerView.swift:444`, which is dead code. |
| Empty-search wording | partial | `Channel.tsx:941-946` has "No videos found / Nothing matches "…" / Clear Search". It is functional but plain. |
| Channel file cleanup, queue trimming, banner toast | done | per AUDIT L1 and P11. |

### Accessibility
- Focus trap: not-started (no focus-trap code; `autoFocus` only at `AddChannelModal:175` and `Editor:184`).
- Restore focus on close: not-started.
- Picker keyboard navigation: not verified.
- ARIA: partial.
  - All dialogs have `role="dialog"` and `aria-modal`. Most use `aria-label`. Only `RelocateLibraryModal:64` uses `aria-labelledby`.
  - Only 2 `aria-hidden` uses against about 102 `<svg>`.

### Tech debt and release
- Swift 6 strict concurrency: not-started. `Package.swift:23-28` stays on `.v5`. Unverifiable here and high risk.
- Bridge typing: not-started.
- Unit tests: partial. There is a Linux harness (`Scripts/linux-tests`) with one test file. There are no tests for the DB, `LibraryPaths`, `rewritePathPrefix` or download gating.
- C3 (`curl | bash` installer): not re-verified; out of scope for this domain.
- Logging categories: not-started. `AppLogger` has `info`, `debug` and `error` with no category (`AppLogger.swift:38-48`). A Diagnostics viewer does not exist.
- `Scripts/setup-sparkle.sh` ellipsis: still present (`:23`, `:38`). Trivial fix.
- Bundle size: unchanged at 537 kB. It loads from local files in WKWebView, so there is no user impact.
- Verify `.part` cleanup: not-started. Leftovers are only reported (`LibraryMaintenanceService.swift:37,152,485-490`). `.part` of a live download is skipped (`:487`), which is the safe behaviour.
- Legacy SwiftUI shell: obsolete / dead.
  - `ContentRootView` is only referenced from itself, and `ViewerRootView`, `VideoPlayerView` and the `Views/*` tree are reachable only from it.
  - The app boots AppKit plus WKWebView (`LocalTubeApp.swift`).
  - Do not delete it in this release. It cannot be compiled here, and `PlayerState` shares the module.

## Candidate work items
Risk covers shipping blind. Verifiability: B = `npm run build`, T = `typecheck-core.sh --test`, R = review only.

| ID | Title | Status evidence | Value | Effort | Risk | Verif. | Release |
|---|---|---|---|---|---|---|---|
| B1 | Fix hook-order violation in `Channel.tsx` (split guard component) | lint rules-of-hooks x15 | High (latent blank-screen) | S | Low | B + lint | **now** |
| B2 | Delete 5 unused vars/imports | lint | Low | S | None | B + lint | now |
| B3 | Pure `DownloadWindow` and `ScheduleGate` logic in the Foundation core, with tests | no schedule code today | Critical (the owner's requirement) | M | Low in the core | T | **now** |
| B4 | Reduce-motion CSS (`@media (prefers-reduced-motion: reduce)` neutralising the animations in `index.css`) | 0 matches | Medium (kids, vestibular) | S | Very low | B | now |
| B5 | Add `aria-hidden` to decorative SVGs; align dialogs to `aria-labelledby` | 2 of about 102 | Low-medium | M | Low | B | next |
| B6 | Modal focus trap and restore (small `useModalFocus` hook in dialogs) | none | Medium (remote and keyboard use) | M | Medium (can steal focus) | B, plus manual | next |
| B7 | Last-synced timestamp on channel cards (`ChannelCard`) | channel page only | Low-medium | S | Low | B | now, optional |
| B8 | Friendlier empty-search copy | `Channel.tsx:941` | Low | S | None | B | now, optional |
| B9 | Modal exit animations (generic `Modal` using `MountWithExit`) | 2 of about 9 | Low | M | Medium (timing and focus) | B | next |
| B10 | Volume persistence | in-memory only | Medium | S | Medium (AVKit file) | R only | next |
| B11 | Verify cleanup of `.part` leftovers (opt-in button) | report only | Medium (disk space) | M | Medium (deletes files; must skip live and queued videos) | T for the pure part | next, only with the gate |
| B12 | Watch tracking, Continue-watching rail, "recently viewed" sort | none | High | L | High (migration 10, per-profile semantics) | Partial | next release |
| B13 | Logging categories and Diagnostics viewer | none | Medium (support, and debugging gate decisions) | M | Low for categories | T | categories now (additive overload, keep old signatures); viewer next |
| B14 | Hidden videos, search tags, bulk ops, PiP, global favorites | not-started | Low-medium | L each | High | none | next or never |
| B15 | Per-profile sort persistence | localStorage only | Low | S | Low | B | never (not needed) |
| B16 | Swift 6 mode | `.v5` | None for users | L | High | none | never (this release) |
| B17 | Delete the legacy SwiftUI shell | dead code | Hygiene | M | Medium (no compile check) | R | never now |
| B18 | Bundle split and phosphor per-icon imports | 537 kB | None (local files) | S | Low | B | never |
| B19 | Configurable auto-sync interval | not-started | Negative (conflicts with the 23:00–04:00 gate) | n/a | n/a | n/a | never (obsolete) |
| B20 | `setup-sparkle.sh` ellipsis | present | Low | S | None | R | now, optional |
| B21 | Update TODO.md to reflect reality (tick the stale items) | stale | Medium (team hygiene) | S | None | R | now |
| B22 | Unit tests for download gating, `LibraryPaths`, `rewritePathPrefix` | one test file | High (safe regression net) | M | None | T | now, with B3 |

## Recommendations (exact targets)
1. **Core gate (B3, B22).**
   - Add `Sources/LocalTube/Services/DownloadSchedule.swift`, Foundation-only: a pure `struct DownloadSchedule { startHour = 23, endHour = 4 }`. It wraps midnight and takes a `Calendar` and `Date`, so DST and tests are deterministic. Provide `isOpen(at:)` and `nextOpen(after:)`.
   - Add a pure `DownloadGate` decision type taking `(now, isWatching, libraryAvailable, userForcedAfterHours)`.
   - Wire it into `DownloadService`. It must pause new starts, and the player open/close hooks must call it. Verify with `Scripts/linux-tests`.
2. **Channel.tsx (B1, B2).** Wrap in a guard component. Remove `thumbUrl`, `COLLAPSE_DISTANCE`, `easeOutCubic` and `playlists`. Remove `parseYouTubeUrls` from `AddVideosModal.tsx`.
3. **Reduce-motion (B4).** Append a block to `WebUI/src/index.css` setting `animation-duration`, `transition-duration` and `scroll-behavior` to near-zero under the media query. Keep the spinner but slow it.
4. **UI status (needed for the schedule).** The library top-bar chip at `Library.tsx:240` already exists. Extend it with paused and scheduled states rather than adding new chrome: "Downloads resume at 11 PM" and "Paused while you watch".
5. **Docs (B21).** Rewrite TODO.md statuses and add the new items. Reconcile the lint number (24).
6. **Not now.** Migrations, watch tracking, Swift 6 and shell deletion all need a Mac build, which this release cannot get.

## Best practices (knowledge, no web search used)
- Quiet-hours scheduling should use local-calendar arithmetic and treat a window that wraps midnight as a single interval. Compute the next open instant from `Calendar` rather than adding 24 h, to survive DST.
- Pure decision functions plus thin side-effect adapters keep logic testable off-device.
- WCAG 2.2 SC 2.3.3 and the `prefers-reduced-motion` media query apply to the animated WebUI.
- WAI-ARIA Authoring Practices, dialog modal pattern: trap focus, restore it on close, and use `aria-labelledby`.
- React rules of hooks: never return early before hooks.

## Checked and clean
- Build: passes. Bundle: committed and fresh.
- Resume position is persisted and applied on playback (`LibraryStore.swift:608`, `PlayerOverlayController.swift:80`).
- Hidden-channels feature is implemented across DB, store and UI.
- `.part` handling: the verify scan correctly ignores a live download's `.part` (`LibraryMaintenanceService.swift:487`).
- The Linux harness works with no repo modifications. `git status` is clean.
