# LocalTube — UX / Design Research & Audit (role: ux-design)

Date: 2026-12-18. Repo: /home/user/LocalTube, branch claude/lucid-wozniak-aak0lk. Read-only audit of `WebUI/src/**`, `LocalTube_Parameters.md`, `EDITING_MODEL.md`, `AUDIT_2026-09.md`, plus the Swift bridge files needed to ground claims. No repo file was modified. `npm run build` could not be run (no `node_modules` in the sandbox; Node 22 exists, so the implementer can `npm ci && npm run build`).

---

## 1. Summary

1. **There is no download-management UI in the live (WebUI) app.** The only parent-facing signal is a tiny spinner + percentage chip in `EditorShell` (it shows nothing when downloads are merely waiting, paused or blocked). `QueueTray` is the "Up Next" watch playlist, not a download queue. A legacy SwiftUI `DownloadQueuePanel` exists, but nothing outside `Sources/LocalTube/Views/` references it. With a nightly window, "waiting" becomes the normal state for about 19 hours a day, so the parent needs a real status surface and the child must see nothing.
2. **Download noise leaks to the child viewer.** The Library top bar shows "title — 42%", channel cards say "3 of 12 ready" and show a spinner, and the Channel grid shows non-ready videos dimmed with "Queued", spinners, raw yt-dlp error text and a Retry button. With a nightly window these will be on screen all day. Recommendation: the viewer shows only ready videos and no download UI at all.
3. **Parent-dangerous flows:**
   - Video delete is one click, has no confirmation, and permanently removes the file (`removeItem`, not Trash).
   - On a mirrored (source) channel the deleted video is re-added and re-downloaded at the next sync, because sync only de-duplicates against videos still in the DB.
   - Failed videos in grid view cannot be deleted at all.
   - Adding videos gives zero feedback, which will become "why isn't it downloading?" once the window exists.
4. **Keyboard / focus / ten-foot rules from the project's own §3 are not met.** There are no `:focus-visible` styles, `outline: 'none'` is inline on about 13 buttons, and no card is focusable (no `tabIndex` anywhere in `src/`). The play affordance appears only on hover, modals have no Escape handling, and there is no `prefers-reduced-motion` handling (no match in `src/`).
5. **Contrast:** `--text-tertiary` (#55555f) is **2.64:1** on `--bg` and **2.35:1** on `--surface`. It is used for about 50 helper/description strings, so it fails WCAG AA. White on `--accent` buttons is 4.13:1, and 3.29:1 on hover.
6. **Type scale:** viewer text (17px titles, 14–17px meta, 13px top-bar buttons) is well under the project's own §3.1 and the tvOS body minimum (about 29pt at 1080p). Admin text is 11–14px and is never declared as a separate "near-field" tier in the docs.
7. The design spec for the new schedule is in §6. It uses a new `DownloadGate` wire object, a pure `describeGate()` helper, one `DownloadStatusChip`, one `DownloadsPopover` and a Settings "Download window" card.
8. §7 gives ten safe polish fixes. §8 lists the parent-confusing and dangerous items.

---

## 2. Method

- Read `AUDIT_2026-09.md`, `LocalTube_Parameters.md` (§3 ten-foot rules, §7 Editor, §9 conventions) and `EDITING_MODEL.md` (auto-lock deliberately removed, lines 25, 211, 237).
- Read the WebUI source directly: `index.css` (794 lines), `App.tsx`, `store.ts`, `types.ts`, `bridge.ts`, `Settings.tsx`, `Editor.tsx`, `EditorShell.tsx`, `QueueTray.tsx`, `VideoCard.tsx`, `ChannelCard.tsx`, `ToastHost.tsx`, `LibraryUnavailable.tsx`, `ProfilePicker.tsx`, `PINEntry.tsx`, `LtSelect.tsx`, `AmbientBackground.tsx`, and the relevant parts of `Library.tsx`, `Channel.tsx` and `PlayerScreen.tsx`. Skimmed `AddVideosModal` and `AddChannelModal` for copy and dismissal behaviour; not read in full: `Profiles.tsx`, `Onboarding.tsx`, `PINSetup.tsx`, `RelocateLibraryModal.tsx`, `IconPicker`, `ColorPicker`, `ProfileAvatar`, `MountWithExit` beyond its head. Took the Swift facts needed from `AppState.swift`, `BridgeEventEmitter.swift`, `LocalTubeBridge.swift`, `PlayerOverlayController.swift` and `LibraryMaintenanceService.swift`.
- Contrast ratios were computed with the WCAG relative-luminance formula (python), not estimated.
- External research (WebSearch) is cited in §3. Where a search returned only secondary sources, the source is marked as such.
- Nothing here was run on a Mac. Statements about macOS WebKit behaviour (compositing under the player panel) are marked as hypotheses.

---

## 3. Best practices (with sources)

| # | Practice | Rationale for LocalTube | Source |
|---|---|---|---|
| B1 | Keep UI inside a TV safe area (about 5% margin; Apple cites about 60pt top/bottom and 80pt sides). Do not clip backgrounds to it. | Library/Channel use 40–44px side padding and 80px top bar. That is acceptable on a Mac window, but the spec is TV. | Android TV layout guide https://developer.android.com/design/ui/tv/guides/styles/layouts ; Amazon Fire TV https://developer.amazon.com/docs/fire-tv/design-and-user-experience-guidelines.html ; Apple margins via Smashing https://smashingmagazine.com/2025/09/designing-tv-principles-patterns-practical-guidance/ (secondary) |
| B2 | Focus must always be visible and distinct. Focus is separate from selection (moving focus does not activate). | There is no focus indication anywhere. | Apple HIG focus and selection https://developer.apple.com/design/human-interface-guidelines/focus-and-selection ; Amazon Fire TV guide above |
| B3 | TV text floor: tvOS body about 29pt, secondary labels about 25pt, titles 48pt+. Light text on dark, chunked content. | The project's §3.1 (28pt body, 24pt label) matches this. The code does not. | Community tvOS summaries (secondary; verify against Apple Typography): https://raw.githubusercontent.com/ehmo/platform-design-skills/HEAD/skills/tvos/SKILL.md ; Android TV "large text, high contrast" https://developer.android.com/design/ui/tv/guides/foundations/design-for-tv |
| B4 | WCAG 2.2 AA: text contrast 4.5:1 (1.4.3), non-text/focus-indicator contrast 3:1 (1.4.11), target at least 24×24 CSS px (2.5.8). 2.4.13 Focus Appearance is AAA, 2.3.3 is AAA. | Defines the pass/fail used in §4. | W3C What's New in 2.2 https://w3.org/WAI/standards-guidelines/wcag/new-in-22/ ; Understanding Focus Appearance https://www.w3.org/WAI/WCAG22/Understanding/focus-appearance (1.4.3/1.4.11 levels from knowledge) |
| B5 | Use `:focus-visible` for keyboard focus rings; honour `prefers-reduced-motion`; keep focus rings even when motion is reduced. | There is neither a focus-visible rule nor a reduced-motion query. | MDN https://developer.mozilla.org/docs/Web/CSS/:focus-visible ; MDN https://developer.mozilla.org/en-US/docs/Web/CSS/@media/prefers-reduced-motion ; web.dev https://web.dev/articles/prefers-reduced-motion.md.txt |
| B6 | Children 3–12: simple clicks over dragging/small targets (under 9), self-explanatory interfaces, error prevention, familiar mental models. | Supports a viewer with no download/error vocabulary and big single-click cards. | NN/g https://www.nngroup.com/articles/children-ux-physical-development/ ; https://www.nngroup.com/articles/kids-cognition/ ; https://nngroup.com/articles/childrens-websites-usability-issues |
| B7 | Parent area behind a lock; kids see a calm, visible, non-punitive state (Netflix/YouTube Kids use a locked parent area and a visible timer). | Gating download status behind Admin, with nothing in the viewer, matches this. | YouTube Kids parent resources https://www.youtube.com/kids/parent-resources ; Netflix/Hulu/YT Kids comparison https://screenwiseapp.com/guides/ultimate-streaming-parental-controls-netflix-hulu-youtube-kids-comparison (third-party; no official wording found) |
| B8 | Destructive actions: prefer undo for reversible ones, confirm for irreversible ones. Name the action on the button ("Delete video", not "Yes"). | Video delete is irreversible (file removed) and has no confirmation. Undo is impossible, so confirm. | Smashing https://smashingmagazine.com/2024/09/how-manage-dangerous-actions-user-interfaces ; Intuit content design https://contentdesign.intuit.com/product-and-ui/confirmations/ ; pattern guide https://skill-wiki.github.io/atom/frontend-design/pattern-undo-over-confirm |
| B9 | Download-manager UX: name the reason an item is not moving (waiting for Wi-Fi/another task/storage) so a stalled item does not look broken. Put Retry/Resume/Cancel on the row. Pair row status with a queue-level summary. No fake percentages for non-transfer work. | The "waiting for 11 PM" and "paused while watching" states are exactly "named reasons". | https://screensdesign.com/articles/mobile-app-offline-download-management-ux/ (secondary) |
| B10 | Typographic hierarchy: limited scale, weight and size contrast carry hierarchy, comfortable line-height, short measure. | Admin text sits in 11–14px with 2.4:1 helper text. | `typography` skill / knowledge |

Search gaps (stated honestly): the searches did not return Apple's own typography page, Material's progress-indicator guidance, or official Netflix/YouTube Kids "time's up" wording. Those rows are marked secondary.

---

## 4. Findings

Severity: high = affects the owner's stated goals or the parent's data; medium = real usability/accessibility gap; low = polish.

### UX-01 (high) No download status/management UI; the existing chip hides every non-"active" state
- `EditorShell.tsx:104-123`: the only download indicator is a chip rendered only `{activeDownload && …}`, showing a spinner and `%`. There is no text, no count of waiting items, no reason, no schedule. The reducer clears `activeDownload` when an item completes (`store.ts:205-206`), so between items and while waiting the chip vanishes.
- `Settings.tsx:107-118` computes `pending` as the count of every non-ready, non-error video, and prints it as "· N pending" inside the *Verify Library* row description. That is the only place a count appears.
- `QueueTray.tsx` is the "Up Next" playlist (`aria-label="Up Next queue"`), shown only outside Admin (`App.tsx:~169`).
- Legacy `Views/Editor/DownloadQueuePanel.swift` has a full queue UI, but `grep` finds no references outside `Views/`; it is dead for the WebUI app.
- Impact: once downloads are gated, the parent cannot tell "waiting for tonight" from "stuck". It will be reported as a bug.
- Fix: §6 (chip, popover, Settings status card, per-item wording).

### UX-02 (high) Download state is visible to the child viewer
- `Library.tsx:~229-248`: the top-bar "Active download indicator" renders `activeDownload.title — NN%` for everyone, including kids. The title string comes from Swift and can be empty (then "Downloading…").
- `ChannelCard.tsx:436`: `{readyVideos.length} of {videos.length} ready` (e.g. "3 of 12 ready"), and `ChannelCard.tsx:~395-415` shows a spinner badge when any video is queued/downloading (`Library.tsx:400-408` computes it for all modes).
- `Channel.tsx:961-975`: the viewer grid maps every `pagedVideos` item (no ready filter, `filteredVideos` at `:230-237`). `VideoCard` dims non-ready cards to opacity 0.4 (`VideoCard.tsx:~108`) and overlays "Queued" or a spinner + %. On error it shows 11px red raw error text and a Retry button, because `onRetry={() => handleRetry(video.id)}` is passed unconditionally (`Channel.tsx:974`, `:1047` for the list view).
- `Channel.tsx:886-891`: empty-channel copy for viewers is "Videos will appear here once synced." ("synced" is jargon).
- `LocalTubeBridge.swift:368-371`: a click on a ready video whose file is gone toasts `"<title>" is missing from the library folder and has been re-queued for download.` (kind warning) to whoever clicked, which is the child. Under the schedule that video will not come back until 11 PM.
- Fix: P5 in §7, plus the child-visibility rules in §6.5.

### UX-03 (high) Video delete: one click, no confirm, permanent, comes back on sync, and unreachable for failed videos
- `VideoCard.tsx:~362-388`: the editor "Delete" button sends immediately (`Channel.tsx:207-209`, `Editor.tsx:60-62`). The channel delete, by contrast, has a confirm modal (`Channel.tsx:1056-1095`, `Editor.tsx:~395-440`).
- Swift: `AppState.removeVideo` (`AppState.swift:320-329`) calls `LibraryMaintenanceService.deleteFiles` (`LibraryMaintenanceService.swift:766-788`), which uses `FileManager.removeItem` (`:816-822`). It does not use the Trash, which the channel delete does (`trashOrRemove` at `:824`). There is no undo.
- Sync only skips videos whose `youtubeVideoId` is still in the library (`AppState.swift:472-476`, `existingSet`). A deleted video on a source channel is therefore re-added and re-downloaded at the next launch/midnight scan. The parent's "delete" does not stick. This needs a backend tombstone (note for the pipeline team); the UI needs honest copy meanwhile.
- The delete overlay is revealed only through `.lt-video-card:hover .lt-editor-overlay` (`index.css:~526-529`), and `.lt-video-card` is only applied when `isReady` (`VideoCard.tsx:~101`). Error and queued cards in grid view therefore have Retry (error only) but no Delete. A permanently failing video (private or removed on YouTube) can be removed only by deleting the whole channel.
- Fix: P6 in §7.

### UX-04 (high) No keyboard or focus support; hover-only controls (contradicts Parameters §3.2/§3.3)
- No `:focus-visible` rule exists. The only focus style in `index.css` is `.lt-input:focus` (`:281`).
- Inline `outline: 'none'` on buttons: `EditorShell.tsx:204,236`, `Library.tsx:489,857`, `Channel.tsx:785,1432`, `Profiles.tsx:191,391`, `ProfilePicker.tsx:132,185`, `LtSelect.tsx:77`, `Editor.tsx:176`. Tabbing to any of them gives no ring.
- `grep tabIndex` across `src/` finds nothing. `ChannelCard` (`<div className="lt-card" onClick>`, `ChannelCard.tsx:~108`) and `VideoCard` (`<div onClick>`, `VideoCard.tsx:~99-103`) are not focusable, so the library cannot be driven from a keyboard, remote or switch, contrary to §3.3 ("arrow key navigation between all major elements").
- `.lt-play-btn` is `opacity:0` until `:hover` (`index.css:~509-530`), contrary to §3.3 ("no hover-dependent reveals").
- Modals: no Escape handler in `AddVideosModal`, `AddChannelModal`, the `Channel.tsx`/`Editor.tsx` confirm dialogs, `QueueTray`'s clear confirm, or `PINEntry`. Only `PlayerScreen` and `LtSelect` handle Escape. `PINEntry` Cancel is the only exit. No focus trap or focus restore exists in any modal. `AddVideosModal.tsx:57` and `AddChannelModal.tsx:43` close on backdrop click, which loses pasted URLs.
- Fix: P1 and P7 in §7. Arrow-key spatial navigation is a larger task (P2 priority below).

### UX-05 (high) Contrast fails AA for helper text and primary buttons
Computed (WCAG relative luminance):

| Pair | Ratio | Verdict |
|---|---|---|
| `--text-tertiary` #55555f on `--bg` #0d0d0f | 2.64 | fail (needs 4.5) |
| `--text-tertiary` on `--surface` #1a1a1f | 2.35 | fail |
| `--text-secondary` #8e8e99 on `--bg` / `--surface` | 5.99 / 5.35 | pass |
| white on `--accent` #9b5de5 | 4.13 | borderline (18px/600 is not "large" under WCAG) |
| white on `--accent-hover` #b06ff0 | 3.29 | fail |
| `--accent` text on `--bg` | 4.71 | pass |
| `--destructive` on `--bg` | 7.02 | pass |

- `--text-tertiary` appears about 50 times, including Settings descriptions (`Settings.tsx:50`, 12px), the "Queued" label (`Channel.tsx:1346`, 11px), channel meta (`Editor.tsx`) and placeholders. At 12px and 2.35:1 it is effectively unreadable.
- Fix: P4 in §7.

### UX-06 (medium) Type scale does not follow §3.1; the admin/viewer tiers are undocumented
Measured px in the code, against §3.1 (body at least 28pt, label at least 24pt, titles 36–48pt; CSS px is roughly 1.33 per pt, but the tvOS floor is about 29pt at 1080p):

| Where | Size |
|---|---|
| Profile picker title | 48px (ok) |
| Library channel-card name | 26px |
| Channel-card subtitle | 17px |
| Video-card title | 17px |
| Duration badge | 15px |
| "Resume at" | 14px |
| Library TabBtn | 14px |
| TopBarButton / EditingBanner | 13px (`Library.tsx:853,879`) |
| Feed meta | 12px (`Library.tsx:741`) |
| Admin tabs | 13px |
| Settings label / description | 14 / 12px |
| Scan summary | 11px (`Settings.tsx:~418`) |
| Body default | 20px (`index.css:body`) |

- Viewer body text is about half the §3.1 floor. Admin is clearly designed near-field (parent at the Mac), which is reasonable, but that is not stated anywhere, so the docs and code disagree.
- Fix: P8, and log the two-tier decision in `LocalTube_Parameters.md` §3 (viewer ten-foot tier; admin near-field tier with a floor of 13px and 4.5:1 text).

### UX-07 (medium) No `prefers-reduced-motion`; heavy continuous animation
- No `prefers-reduced-motion` anywhere in `WebUI/src`. The Swift side honours reduce-motion (`AccessibilityHelpers.swift`), and Parameters §9 requires it.
- Continuous animations: `.spinner` (0.8s, infinite) on every queued/active item, `.pulse-glow`, `.lt-eq-bar`, `AmbientBackground` (9s timer, up to 4 stacked full-screen layers with `blur(64px)` and `blur(40px)` filters, `AmbientBackground.tsx:49,119,135`). Hover scales 1.03 on every card, and `modalIn` overshoots with a spring curve.
- Fix: P2.

### UX-08 (medium) The library WebView keeps animating underneath the player (plausible contributor to "laggy while watching")
- The player is an opaque `NSPanel` added as a child window above the main window (`PlayerOverlayController.swift:66-76, 105-114`). The library WebView underneath is not paused or hidden. `nowPlayingChanged` (`:84, :260`) reaches the React store (`nowPlayingVideoId`), but only `QueueTray` uses it.
- While a video plays, the library page keeps its 9s ambient rotation and blurred layers, spinners for any "downloading/queued" item, `backdrop-filter` on every `.lt-card`, etc. Whether macOS throttles WebKit rendering for a window covered by a child panel is unknown here (no Mac), so this is a **hypothesis with a verified mechanism**. The fix is cheap and risk-free (P3).
- This supports, but does not replace, the real fix: the download gate.

### UX-09 (medium) Jargon and technical copy in parent-facing surfaces
Verified strings: Settings "Dependencies" / "yt-dlp: YouTube download engine" / "ffmpeg: Audio/video processing" / "Check Dependencies" / "Check tools on launch: Verify yt-dlp and ffmpeg…" (`Settings.tsx:275-335`); "Verify Library", "Leftover partial files", "Unreferenced files" (`Settings.tsx:~395-402`); channel "Sync", "Syncing…", "Retry Sync", "Sync failed" plus a monospaced raw error line shown by default (`Channel.tsx:709-745`); "▶ Source" / "📂 Custom" badges (`Editor.tsx:~302`); "YouTube Channel ID" (`AddChannelModal.tsx:236`); the retry tooltip "Put every failed video back in the download queue" (`Channel.tsx:583`).
- "Queue" also names two different things: `QueueTray` / "Clear queue" (the watch list) and "download queue" / `VideoCard` "Queued" (downloads). A parent reading "Clear queue" can reasonably fear it cancels downloads.
- Fix: P9 gives replacement strings; reserve "Up Next" for watching and "Downloads" for fetching.

### UX-10 (medium) Silent success and transient errors
- `Editor.handleAddVideos` (`Editor.tsx:46-50`) and the Channel equivalent close the modal and send. There is no toast or confirmation of how many videos were accepted. Under a nightly schedule the parent gets no clue that nothing will happen until 11 PM.
- `ToastHost.tsx`: every toast auto-dismisses after 6s (`AUTO_DISMISS_MS`) and there is no pause on hover. Error and warning toasts such as "Banner upload failed: …" can be missed. `aria-live="polite"` is set on the container (ok).
- `Settings.tsx` save bar: "✓ Settings saved" is shown for 2s, which is fine.
- Fix: P10, plus the add-videos toast in §6.4.

### UX-11 (medium) Admin stays unlocked indefinitely (by design) — risk note, not a recommendation to revert
- `EDITING_MODEL.md:25,211,237` records that the auto-lock timer was deliberately removed at the owner's request, and `EditorShell.tsx:28` repeats it ("parents stay in admin until they hit Exit"). `editorAutoLockMinutes` is still stored and shown in types but has no UI.
- Consequence: if the parent walks away from the TV in Admin, a child can delete a channel (confirm-only, no PIN) and permanently delete videos with one click (UX-03).
- Mitigation that respects "no timer": leave Admin automatically when a video starts playing, and also on the Mac waking from sleep. That is a decision for the owner and is not specified further here.

### UX-12 (low) Smaller issues (verified)
- `ProfilePicker.tsx:34-72`: the "Admin" and "Settings" corner buttons are 13px and always visible to the kid. They are PIN-gated, so they are not dangerous, but they invite poking. `LocalTube_Parameters.md` §6.1 asks for a "subtle, hard-to-accidentally-trigger" entry. Consider an icon-only lock button plus a long-press.
- `QueueTray` toggle is a 44px-wide handle at right edge, always visible during viewing; row remove buttons are 28px (admin only).
- `ToastHost` and modals use `animation: modalIn` with spring overshoot.
- `PINEntry` message for a locked state is good (countdown). Escape does not dismiss.
- `LibraryUnavailable.tsx` copy is clear ("Nothing has been changed."). Good.
- `Settings.tsx` checkbox is 18px with no larger click target; the label is `htmlFor` linked, which helps.
- `Settings` page is `maxWidth: 640` in a full-width window, so it reads as a narrow centred column (fine).

---

## 5. Checked and clean (no action)

- `LibraryUnavailable.tsx`: plain-language explanation, two clear actions, auto-recovery note, mentions that downloads pause. Keep as is; add "Downloads resume automatically when the folder is back" only if the gate adds it.
- `PINEntry.tsx`: lockout countdown, no StrictMode double-submit, clear error copy, shake animation is short. Only Escape support is missing.
- Delete-channel confirmation (`Channel.tsx:1056-1095`, `Editor.tsx`): names the target, uses a destructive-styled button and explains consequences. Copy "permanently deleted" is slightly inaccurate (channel folders go to the Trash per `AUDIT_2026-09.md` L1), which is low severity.
- Download progress batching (`store.ts:~130-190`): rAF-coalesced, so the WebUI is not re-rendering per progress tick. Not a source of lag by itself. `VideoCard` is memoised with a custom comparator.
- Error boundary (`App.tsx`): recoverable. `LibraryLoadError` copy is clear.
- `ToastHost` has `role="status"` / `aria-live="polite"`.
- Text contrast of primary (17:1), secondary (5.99:1), destructive (7.02:1), blue (7.64:1) and amber (13.9:1) tokens passes AA.
- Navigation depth is two levels (Library → Channel → player), matching §3.3.
- Previously fixed per `AUDIT_2026-09.md` (not re-reported): retry de-dup, relocation flow, library-unavailable screen, PIN lockout persistence.

---

## 6. UI SPEC — Download schedule and status (viewer + parent)

### 6.1 Principles
1. The child sees nothing about downloading. Not in the top bar, not on cards, not in toasts, and nothing in the player.
2. The parent sees one calm, always-accurate sentence about why downloads are or are not moving, with the next time something will happen.
3. Name the reason and the time. Avoid words like "error", "stalled" or "queue" for normal waiting states.
4. Use existing tokens only: accent `--accent` for active, `--blue` for informational pause, amber `#fbbf24` (already used in `LibraryUnavailable.tsx`) for "needs attention", `--destructive` for failures, `--success` for done.

### 6.2 Data contract (what Swift must provide; a pure type in the Foundation-only core)

`types.ts` additions:
```ts
export type DownloadGateState =
  | 'open'                 // inside the window, nobody watching, tools + disk + library OK
  | 'closedOutsideWindow'  // outside the nightly window
  | 'pausedWhileWatching'  // inside window but a video is playing (or in the short resume delay)
  | 'libraryUnavailable'
  | 'needsTools'           // yt-dlp or ffmpeg missing
  | 'lowDisk'

export interface DownloadGate {
  state: DownloadGateState
  windowEnabled: boolean
  startMinutes: number          // minutes after local midnight, 0-1439
  endMinutes: number            // 0-1439; end <= start means overnight
  nextOpenAt?: string           // ISO; present when state === 'closedOutsideWindow'
  closesAt?: string             // ISO; present when 'open' | 'pausedWhileWatching'
  freeBytes?: number            // lowDisk
  volumeName?: string           // lowDisk, libraryUnavailable
  missingTools?: ('yt-dlp' | 'ffmpeg')[]   // needsTools
  lastFinishedAt?: string       // ISO of the last completed download, if any
}
```
- `AppSettings` gains `downloadWindowEnabled: boolean` (default `true`), `downloadWindowStartMinutes: number` (default `1380` = 11:00 PM), `downloadWindowEndMinutes: number` (default `240` = 4:00 AM). Tolerant decoding per `AUDIT_2026-09.md` R3. Add the three to `EditableSettings`/`pickEditable` in `Settings.tsx`.
- `AppState` gains `downloadGate: DownloadGate`. Emit it in `bridgePayload()` and on every transition as a diff event `downloadGateChanged` (add to `BridgeEvent`, reducer case in `store.ts`; a `stateUpdate` also works because the field is always present).
- Per-item "paused": do **not** add a DB state. A paused item stays `queued` with its `downloadProgress` kept (Swift must not reset it to 0 when pausing). The UI derives "Paused · 42%" from `downloadState === 'queued' && downloadProgress > 0 && gate.state !== 'open'`.
- Keep schedule logic in a pure Swift struct (e.g. `DownloadSchedule { isOpen(at:), nextOpen(after:), closesAt(after:), isValid }`) so it is unit-testable in the Linux harness. DST: evaluate in `Calendar.current`.
- TS formatting is a pure function `describeGate(gate, ctx, now): { tone, chip?, title, body, action? }` in a new `WebUI/src/lib/downloadStatus.ts`. Time strings come from `Intl.DateTimeFormat(undefined, { hour: 'numeric', minute: '2-digit' })` so they follow the Mac's 12/24-hour setting. Examples below are en-US.

### 6.3 Settings → Downloads → "Download window" (parent)

Placement: top of the existing **Downloads** panel in `Settings.tsx` (before "Download Quality"). The existing Save bar semantics apply (changes are staged until "Save Settings"). A live **status card** sits above the rows and is not part of the staged edits.

New components (all in `WebUI/src/components/`): `DownloadStatusCard.tsx`, `DownloadWindowRows.tsx` (or inline in `Settings.tsx` using the existing `SettingRow`). Reuse `PANEL_STYLE`, `SettingRow` and `Divider`.

**Status card** (full-width inside the panel, padding 16/20, 1px bottom divider; left 4px accent bar coloured by tone):
- Title 15px/600 `--text-primary`; body 13px `--text-secondary`; optional action as `lt-btn-secondary` with 13px text; optional last line 12px→13px `--text-tertiary` (after P4 contrast fix): `Last download finished: today at 12:41 AM` or `No downloads have finished yet.`

| Gate state | Tone (bar) | Title | Body | Action |
|---|---|---|---|---|
| `open`, downloading, n left | accent | `Downloading now` | `{n} {video/videos} left. The window closes at 4:00 AM.` | none |
| `open`, nothing waiting | success | `All caught up` | `Nothing is waiting. LocalTube checks your channels for new videos when it opens and at midnight.` (confirm that statement against `AppDelegate`'s scan before shipping) | `Check for new videos` (existing sync-all, only if one exists; otherwise omit) |
| `closedOutsideWindow`, n waiting | neutral | `Waiting for tonight's window` | `{n} {video/videos} will start downloading at 11:00 PM.` (variants: `tomorrow at 1:00 AM` when `nextOpenAt` is on a later calendar day) | none |
| `closedOutsideWindow`, none waiting | neutral | `Next download window: tonight at 11:00 PM` | `Nothing is waiting right now.` | none |
| `pausedWhileWatching` | blue | `Paused while a video is playing` | `Downloads continue on their own when playback stops, until 4:00 AM.` | none |
| `libraryUnavailable` | amber | `Library folder not found` | `Downloads are paused until LocalTube can reach "{volume}".` | `Locate Library…` (sends `chooseLibraryFolder`) |
| `needsTools` | amber | `Download tools needed` | `LocalTube needs {yt-dlp and ffmpeg / yt-dlp / ffmpeg} to download videos, and can't find {it/them}.` | `Check Again` (sends `checkDependencies`) |
| `lowDisk` | amber | `Not enough free space` | `Only {4.2 GB} free on "{volume}". Downloads are paused and will resume on their own when there is room.` | none |
| `windowEnabled === false`, open | neutral | `Downloads can run any time` | `They still pause whenever someone is watching a video.` | none |

Precedence when several apply: `libraryUnavailable` > `needsTools` > `lowDisk` > `closedOutsideWindow` > `pausedWhileWatching` > `open`. (If it is outside the window, "watching" is irrelevant to the parent.)

**Row 1: toggle**
- Label: `Only download at night`
- Description: `Videos download only inside the window below, so playback stays smooth the rest of the day.`
- Control: checkbox, 20px (use the existing style; `htmlFor` linked). When off, the description becomes: `Downloads can run at any time, except while a video is playing.` and Row 2 is disabled and dimmed to 0.5 opacity (`aria-disabled`).

**Row 2: window pickers**
- Label: `Download window`
- Description (dynamic, 13px): `11:00 PM to 4:00 AM (5 hours, overnight)`; the helper line beneath, 13px `--text-secondary`: `Your Mac needs to be awake and LocalTube open during this time. Downloads pause whenever someone is watching a video and continue afterwards.`
- Controls (right column): two native `<select className="lt-input">` (same pattern as the existing Quality select, which scrolls natively; 48 options of 30 minutes starting at 12:00 AM), width 128px each, with a muted `to` between. Accessible names: `Window start`, `Window end`. Option values are minutes after midnight as strings.
- Defaults: start `11:00 PM` (1380), end `4:00 AM` (240).
- Validation (inline under Row 2, 13px, `role="alert"`):
  - start equals end: error `Start and end can't be the same time.` (destructive colour). Disables Save.
  - window shorter than 60 minutes: warning, amber `That's a short window. Large videos may take several nights to finish.` Save stays enabled.
  - window of 12 hours or more: info (blue): `That's a long window. Downloads may still be running in the evening.` Optional.
- When end is earlier than start the summary says "overnight"; never show "next day" on the select itself.

**Do not add a "Download now" override in v1.** The owner said downloads happen only in the window. If an override is wanted later, the only acceptable form is a confirmed one-night action: `Download now until a video starts?`; leave it out.

### 6.4 Admin top bar: status chip + Downloads popover (parent)

**`DownloadStatusChip.tsx`** replaces the current chip in `EditorShell.tsx:104-123`. Height 28px, 13px/600 text (up from 11px), pill, border `1px solid var(--border)`, background `--surface-el`. It is a `<button>`; click toggles `DownloadsPopover`. It is hidden when there is nothing to say (gate `open`/`closed` and zero pending and zero failed).

| Situation | Chip text | Icon / tone |
|---|---|---|
| open, downloading | `Downloading · {n} left` | spinner, accent |
| closed, pending > 0 | `{n} waiting · starts 11 PM` | moon, neutral |
| paused while watching, pending > 0 | `Paused while watching` | pause, blue |
| needs tools | `Download tools missing` | warning, amber |
| low disk | `Low disk space · paused` | warning, amber |
| library unavailable | (not reachable; the screen replaces the shell) | |
| any, failed > 0 | extra red pill `{k} failed` | click opens popover on "Needs attention" |

The chip's `title`/`aria-label` is the status card title + body sentence.

**`DownloadsPopover.tsx`** (anchored under the chip, 420px wide, max-height 70vh, uses `.modal-panel` surface tokens, closes on Escape/outside click):
1. Header: `Downloads` (16px/700) and the status sentence from the same `describeGate()` (13px secondary).
2. Section `Downloading now` (only when active): row with a 64×36 thumbnail, title (1 line, ellipsis), progress bar and `42%`.
3. Section `Up next ({n})`: up to 50 rows (title and, on the right, `Starts at 11:00 PM` / `Waiting in line` / `Paused · 42%`). Beyond 50: a muted row `…and {m} more`.
4. Section `Needs attention ({k})`: rows with title, plain-language reason (see 6.6), `Try again` (`lt-btn-xs primary`) and `Remove` (`lt-btn-xs secondary`, goes through the confirm in P6).
5. Footer: `Download window: 11:00 PM to 4:00 AM` and a link-styled button `Change…` (navigates to Settings).
6. Empty state (no pending, no failed): centred 14px: `No downloads waiting.` and 13px secondary: `Add videos to a channel and they'll download during the night window.` (when the window is disabled: `…they'll download soon.`)

Data comes only from `state.videos` (grouped by `downloadState`) plus `state.downloadGate`; no new bridge command is needed, except an optional `retryFailedDownloads` (already exists) for a "Try all again" header action.

### 6.5 Per-item wording and visuals (parent surfaces: Editor grid, Channel in Admin, popover)

Replace the "+" circle / "Queued" overlay (`VideoCard.tsx:~140-160`). Use one `DownloadBadge` helper that picks text and icon from `(video, gate)`:

| Item state | Text | Icon (24px) | Overlay |
|---|---|---|---|
| downloading | `Downloading · 42%` | spinner (accent) + progress bar | `rgba(0,0,0,0.55)` (as now) |
| queued, gate closed | `Starts at 11:00 PM` (or `Starts tomorrow at 1:00 AM`) | clock | `rgba(0,0,0,0.35)`; thumbnail stays visible |
| queued, gate open, waiting turn | `Waiting in line` | three dots | `rgba(0,0,0,0.35)` |
| queued with progress > 0 and gate not open (pausedWhileWatching/closed) | `Paused · 42%` plus small `Will continue automatically` | pause (blue) | `rgba(0,0,0,0.45)` |
| queued, `needsTools` | `Needs download tools` | warning (amber) | `rgba(0,0,0,0.45)` |
| queued, `lowDisk` | `Paused · low disk space` | warning (amber) | `rgba(0,0,0,0.45)` |
| error | `Couldn't download` + reason (see below) | alert (destructive) | `rgba(0,0,0,0.78)` (as now) |

- Spinner only for the single actively downloading item (cheaper, and avoids dozens of spinners).
- Error row: reason line is 12–13px, max 2 lines, from `downloadError` (already human-readable per `AUDIT_2026-09.md` P8); add the line `Will be retried after the next channel check.` only where `requeueMissingAndFailed` applies (source channels, per `AppState.swift` post-sync). Buttons: `Try again` (existing Retry) and, new, `Remove` (see P6). Use `font-size` 13px for the buttons (currently `.lt-btn-retry` is 15px, fine).
- List rows (`VideoListRow`, `Channel.tsx:~1250-1360`): right-aligned status text, 13px (currently 11px), same strings as above.
- `Channel.tsx` header "N of M ready" for admin: `{ready} ready · {pending} waiting · {failed} failed` (omit zero parts).

### 6.6 Messages and toasts (parent only)

| Trigger | Where | Copy |
|---|---|---|
| Videos added (from Add Videos modal), window closed | toast, kind success, 8s | `Added {n} {video/videos}. They'll start downloading at 11:00 PM.` (tomorrow variant: `tomorrow at 1:00 AM`) |
| Videos added, window open and idle | toast, success | `Added {n} {video/videos}. Downloading now.` |
| Videos added, `needsTools`/`lowDisk` | toast, warning | `Added {n} {video/videos}. Downloads are paused: {reason}.` |
| Some URLs rejected | existing modal copy | keep `{k} skipped (not YouTube)`; add it to the toast: `{k} skipped.` |
| Channel check finished | existing | `Found {n} new {video/videos}.` (Swift) |
| Gate state change | none | state changes are silent; the chip is the surface. No toast spam. |
| Window closes mid-download | none | Swift stops/pauses the item; chip becomes `{n} waiting · starts 11 PM`. `.part` is resumed next window (`AUDIT_2026-09.md` P1). |

### 6.7 What the child sees (recommendation: nothing)

- Remove the Library top-bar download indicator for viewers (`Library.tsx:~229-248`); it may remain in the Edit layer (adult) as a small chip.
- Channel card subtitle: `{ready} {video/videos}` (viewer) and `{ready} of {total} ready` only in the edit layer. A channel with zero ready videos but pending items shows `Coming soon` in the subtitle. No spinner badge for viewers.
- Channel screen (viewer): render only `downloadState === 'ready'` videos, with no Queued/spinner/error/Retry. If none: heading `Nothing here yet`, body `Check back soon!`. (Replace the "once synced" copy at `Channel.tsx:886-891`.)
- Player: no download UI at all (already true). Swift should not emit any download-related toast while the player is open or while in viewer mode.
- Missing-file click toast (`LocalTubeBridge.swift:368`): when in viewer mode use `That video isn't ready yet. Try another one!` (kind info) and keep the technical text for the parent in the log, or show the technical copy only in Admin.
- Nothing else. No timer, no countdown, no "downloads paused" banner. The kid-facing tone is "everything is just there".

### 6.8 Components that change

| Component | Change |
|---|---|
| `types.ts` | add `DownloadGate`, `DownloadGateState`, three settings fields, `downloadGate` on `AppState`; `downloadGateChanged` event |
| `store.ts` | default state + reducer case |
| `lib/downloadStatus.ts` (new) | pure `describeGate`, `formatClock(minutes)`, `formatOpensAt`, `windowSummary` |
| `components/DownloadStatusChip.tsx` (new) | replaces chip in `EditorShell.tsx` |
| `components/DownloadsPopover.tsx` (new) | list per 6.4 |
| `components/DownloadStatusCard.tsx` (new) | Settings status card per 6.3 |
| `components/DownloadBadge.tsx` (new) | per-item overlay text/icon per 6.5; used by `VideoCard` and `VideoListRow` (`Channel.tsx`) |
| `screens/Settings.tsx` | Downloads panel: status card + toggle + window pickers; extend `EditableSettings`; plain-language renames (P9) |
| `components/EditorShell.tsx` | use `DownloadStatusChip`; chip 13px |
| `components/VideoCard.tsx` | queued/paused overlay; `Remove` in error overlay |
| `screens/Library.tsx`, `components/ChannelCard.tsx`, `screens/Channel.tsx` | hide download UI in viewer (6.7) |
| `screens/Editor.tsx`, `screens/Channel.tsx` | add-videos toast; video delete confirm |
| `components/ToastHost.tsx` | longer persistence for warnings/errors |

---

## 7. Top 10 safe polish fixes (CSS/TSX, verifiable with `npm run build`), ranked by impact

**P1. Visible keyboard focus and focusable cards.**
- `WebUI/src/index.css`: append
  ```css
  :focus-visible { outline: 3px solid var(--accent-hover) !important; outline-offset: 3px; }
  .lt-input:focus-visible { outline: none !important; }  /* inputs already have a ring */
  .lt-card:focus-visible, .lt-video-card:focus-visible { transform: scale(1.03); box-shadow: var(--glass-shadow); z-index: 1; }
  .lt-video-card:focus-visible .lt-play-btn, .lt-video-card:focus-within .lt-play-btn { opacity: 1; transform: scale(1); }
  ```
  `!important` is used because about 13 inline styles set `outline: 'none'`; this single rule overrides them without touching 8 files.
- `ChannelCard.tsx` (root `div.lt-card`, line ~108) and `VideoCard.tsx` (root, line ~99): add `role="button"`, `tabIndex={0}` (only when activatable: `!isEditing` / `isReady`), `aria-label={channel.displayName}` / `video.title`, and `onKeyDown` that calls `onClick`/`onPlay` on Enter or Space.
- Arrow-key grid navigation is the larger follow-up (a `useGridNav` hook in `lib/`), not required for this round.

**P2. Reduced motion and calmer defaults.**
- `index.css`: append a `@media (prefers-reduced-motion: reduce)` block that sets `animation: none` for `.pulse-glow, .lt-eq-bar, .screen-enter, .screen-slide-in, .reveal, .lt-panel-in, .modal-panel, .modal-backdrop, .lt-overlay-fade-in`, sets `.spinner { animation-duration: 2.4s }` (a slow spinner still shows activity), and sets `.lt-card:hover, .lt-video-card:hover { transform: none }`.
- `AmbientBackground.tsx:49`: skip the rotation interval when `window.matchMedia('(prefers-reduced-motion: reduce)').matches`.

**P3. Stop WebUI work while a video plays.**
- `App.tsx` `AppContent`: `useEffect(() => { document.documentElement.toggleAttribute('data-playing', !!state.nowPlayingVideoId) }, [state.nowPlayingVideoId])`.
- `index.css`: `html[data-playing] *, html[data-playing] *::before, html[data-playing] *::after { animation-play-state: paused !important; }` and `html[data-playing] [data-lt-ambient] { visibility: hidden; }`.
- `AmbientBackground.tsx`: add `data-lt-ambient` to the outermost element, and in the rotation interval return early when `document.documentElement.hasAttribute('data-playing')`.
- Hypothesis-level benefit (needs a Mac to measure); zero functional risk.

**P4. Fix contrast tokens.**
- `index.css :root`: `--text-secondary: #a9a9b4` (8.3:1 on `--bg`), `--text-tertiary: #8a8a96` (5.1:1 on `--surface`, 4.6:1 on `--surface-el`). Hierarchy is kept: primary 17:1, secondary 8.3:1, tertiary 5.1:1.
- Add `--accent-strong: #8a45da` (white text 5.32:1). Set `.lt-btn-primary`, `.lt-btn-xs.primary` background to `var(--accent-strong)`, and the `:hover` background to `#9450e0` (white 4.68:1), instead of `--accent-hover` (3.29:1). `--accent`/`--accent-hover` stay for borders, glows and text on dark.
- Replace the hard-coded 11–12px tertiary text in `Settings.tsx` (descriptions 12→13px) in P8.

**P5. Hide download noise from the child viewer.**
- `Library.tsx:~229-248`: wrap the top-bar download indicator in `{showEditAffordances && activeDownload && …}`.
- `Library.tsx:400-408`: pass `isDownloading={showEditAffordances && isDownloading}`.
- `ChannelCard.tsx:436`: render `{readyVideos.length} {readyVideos.length === 1 ? 'video' : 'videos'}` and, when `isEditing`, `{ready} of {total} ready`; show `Coming soon` when `readyVideos.length === 0 && videos.length > 0` and not editing.
- `Channel.tsx`: add `const isEditLayer = state.isEditing`; in the `sortedVideos`/`filteredVideos` memo, when `!isEditor && !isEditLayer`, filter to `downloadState === 'ready'`. Pass `onRetry` only when `isEditor || isEditLayer` (`:974`, `:1047`). Change the copy at `:886-891` per §6.7.

**P6. Make video delete safe and reachable.**
- `Channel.tsx` and `Editor.tsx`: replace `handleDeleteVideo` with a confirm modal, state `deleteVideoId`, reusing the existing channel-delete modal structure (`Channel.tsx:1056-1095`). Copy: title `Delete "{title}"?`; body `The video file is removed from this Mac and can't be restored.` plus, for source channels, `LocalTube may add it back the next time this channel is checked for new videos.` (drop the second sentence once the tombstone ships); buttons `Cancel` / `Delete Video`.
- `VideoCard.tsx` error overlay (`:~170-215`): add a `Remove` button (`lt-btn-xs secondary`) next to Retry when `onDelete` is provided, so failed videos can be removed without hover.
- Backend dependency (flag for pipeline team): a tombstone list (removed `youtubeVideoId`s per channel) so sync does not resurrect deleted videos.

**P7. Escape and safer dismissal for modals.**
- New `WebUI/src/lib/useEscapeKey.ts` (a `keydown` listener that calls `onClose` for `Escape` while mounted). Use it in `AddVideosModal`, `AddChannelModal`, `RelocateLibraryModal`, the delete confirms in `Channel.tsx`/`Editor.tsx`, and the clear confirm in `QueueTray.tsx`; in `PINEntry` Escape sends `dismissPINEntry`.
- `AddVideosModal.tsx:57` and `AddChannelModal.tsx:43`: set the backdrop `onClick` to `undefined` when the textarea/name field is non-empty, so a stray click does not discard pasted URLs.
- Add `autoFocus` to each modal's primary input, and `aria-labelledby` pointing at the heading.

**P8. Raise the worst text sizes (viewer first, then admin floor).**
- Viewer: `VideoCard.tsx` title 17→20 (info box line-height unchanged); duration badge 15→16; "Resume at" 14→16; `ChannelCard.tsx` subtitle 17→20; `Library.tsx` `TabBtn` 14→18 and height 38→48; `TopBarButton` 13→16 and height 34→44 (target size); `EditingBanner` 13→15; feed meta `Library.tsx:741` 12→14.
- Admin floor 13px: `Settings.tsx` description 12→13, scan summary labels 11→12 (uppercase), values 14→15; `Channel.tsx:1346` "Queued" 11→13; `Editor.tsx` sidebar meta 11→12.
- Needs visual QA at 1920×1080; none of these change layout structure.

**P9. Plain-language copy pass (strings only).**

| Now | Replace with |
|---|---|
| Settings "Dependencies" (section) | `Download tools` |
| `yt-dlp` / "YouTube download engine" | `yt-dlp` / `Downloads videos from YouTube` |
| `ffmpeg` / "Audio/video processing" | `ffmpeg` / `Converts and prepares videos` |
| "Check Dependencies" / "Checking..." | `Check Again` / `Checking…` |
| "Check tools on launch" + description | `Check download tools at startup` / `Make sure the downloader (yt-dlp) and converter (ffmpeg) are installed every time LocalTube opens.` |
| "Verify Library" | `Check Library Files` / `Makes sure every video file is where LocalTube expects it, repairs paths after a move, and puts anything missing back in the download list.`; button `Verify Now` → `Check Now` |
| Scan labels "Missing files" / "Leftover partial files" / "Unreferenced files" / "Thumbnails rebuilt" | `Missing videos` / `Unfinished downloads` / `Extra files in the folder` / `Previews rebuilt` |
| Channel button "Sync" / "Syncing…" / "Retry Sync" | `Check for New Videos` / `Checking…` / `Try Again` |
| Banner "Sync failed" + raw monospaced error | `Couldn't check for new videos` + `Details` disclosure holding the raw error |
| Badges "▶ Source" / "📂 Custom" | `YouTube channel` / `Custom mix` |
| AddChannelModal "YouTube Channel ID" helper | keep label; helper `The part of the channel's web address after /channel/ or @` |
| "Put every failed video back in the download queue" | `Try every failed video again` |
| VideoCard "Queued" | `Waiting` (admin) / nothing (viewer) |
| QueueTray "Clear queue" / "Your queue is empty." | `Clear Up Next` / `Nothing in Up Next yet.` (keep "Up Next" as the only name for the watch list) |
| Channel viewer empty "Videos will appear here once synced." | `Nothing here yet. Check back soon!` |
| `ChannelCard` "N of M ready" (viewer) | `N videos` |
| Delete channel body "permanently deleted" | `The channel's videos and files are moved to the Trash.` (matches L1: `AUDIT_2026-09.md`) |

**P10. Toasts that can be read.**
- `ToastHost.tsx`: dismiss delay 6000 → 12000 ms for `warning`/`error`, 8000 for `success`, 6000 for `info`; pause the timer on `onMouseEnter`; keep click-to-dismiss. Add `role="alert"` for `error`.
- Optional follow-up: viewer-mode filter so download-related toasts are never shown to kids (§6.7).

---

## 8. Confusing or dangerous for a parent (flow review)

Admin flow as built: Profile picker corner buttons (13px, always visible) → PIN (4 digits, hidden input) → Admin shell (Channels / Profiles / Settings tabs + Exit Admin) → Channel list → Add Videos → Settings. Viewer flow: Profile picker → Library → Channel → Player. Both are structurally sound and two levels deep. The following items hurt parents.

| # | Issue | Evidence | Risk | Remedy |
|---|---|---|---|---|
| D1 | Deleting a video is permanent and unconfirmed; on mirrored channels it returns | UX-03 | data loss, then "ghost" re-downloads | P6 + tombstone |
| D2 | Failed videos cannot be deleted from the grid | UX-03 | parent stuck with a permanent red card | P6 Remove button |
| D3 | Add Videos gives no feedback; with the schedule, nothing happens until 11 PM | `Editor.tsx:46-50` | "it's broken" reports | §6.6 toast + chip |
| D4 | Mac asleep or off at 11 PM means nothing downloads and nothing says why | not surfaced anywhere | videos silently never arrive | `Last download finished …` line in status card (needs `lastFinishedAt`); helper text in 6.3; backend keep-awake during the window (pipeline team) |
| D5 | Admin never locks (deliberate) plus one-click deletes | UX-11 | a child in Admin can destroy content | mitigation options only; owner decision |
| D6 | Word "queue" means two things | UX-09 | "Clear queue" feels like it cancels downloads | P9 vocabulary |
| D7 | Raw yt-dlp text and "Sync failed" exposed on the channel page | `Channel.tsx:709-745`, `VideoCard.tsx:~190` | confusion | P9 + Details disclosure |
| D8 | Settings save is staged; changing the schedule without pressing Save does nothing | `Settings.tsx` save bar | schedule silently unchanged | status card must show the *saved* window; the unsaved bar already says "You have unsaved changes"; keep it |
| D9 | Window edge cases: a very short window; start equals end | not handled (new feature) | downloads never finish or never run | validation in §6.3 |
| D10 | Profile-picker "Admin"/"Settings" buttons are always visible to kids | `ProfilePicker.tsx:34-72` | curiosity, lockout countdown | low-contrast icon button + long press (optional) |

Open decisions for the coordinator (do not block implementation):
1. Whether to keep the `Only download at night` toggle (recommended, default on) or hard-wire the window.
2. Whether `Resume` after watching should be immediate or after a short delay (a 60-second delay avoids thrash between consecutive videos; this is a gate-logic choice for the pipeline team and does not change the copy).
3. Whether to leave Admin automatically when playback starts (D5).

---

## 9. Recommendations (implementation targets)

| ID | Priority | Title | Files |
|---|---|---|---|
| R1 | P0 | Add `DownloadGate` contract, settings fields and pure `describeGate` | `WebUI/src/types.ts`, `store.ts`, `lib/downloadStatus.ts` (new); Swift: `Models/AppSettings.swift`, `Bridge/BridgeEventEmitter.swift` `bridgePayload()`, new pure `DownloadSchedule` in the Foundation core |
| R2 | P0 | Settings "Download window" (status card, toggle, pickers, validation) | `screens/Settings.tsx`, `components/DownloadStatusCard.tsx` (new) |
| R3 | P0 | Parent chip + Downloads popover; remove old chip | `components/EditorShell.tsx`, `components/DownloadStatusChip.tsx`, `components/DownloadsPopover.tsx` (new) |
| R4 | P0 | Per-item wording (`DownloadBadge`) and viewer-hide rules | `components/VideoCard.tsx`, `screens/Channel.tsx`, `screens/Library.tsx`, `components/ChannelCard.tsx` |
| R5 | P0 | Safe delete (confirm + Remove on failed) and add-videos toast | `screens/Channel.tsx`, `screens/Editor.tsx`, `components/VideoCard.tsx`; backend tombstone: `State/AppState.swift` `syncChannel` |
| R6 | P1 | Focus ring, focusable cards, Escape for modals | `index.css`, `components/ChannelCard.tsx`, `components/VideoCard.tsx`, new `lib/useEscapeKey.ts`, all modals |
| R7 | P1 | Contrast tokens and reduced motion | `index.css`, `components/AmbientBackground.tsx` |
| R8 | P1 | Pause UI work during playback | `App.tsx`, `index.css`, `components/AmbientBackground.tsx` |
| R9 | P2 | Type-size pass, copy pass, toast timing | `screens/Library.tsx`, `components/*`, `screens/Settings.tsx`, `components/ToastHost.tsx`, `LocalTube_Parameters.md` §3 two-tier note |
| R10 | P2 | Kid-safe wording for missing-file toast | `Sources/LocalTube/Bridge/LocalTubeBridge.swift:368` |

---

## 10. Verification notes for implementers

- `cd WebUI && npm ci && npm run build` (runs `tsc -b && vite build`). `npm run lint` already has pre-existing errors in untouched files (`AUDIT_2026-09.md`), so lint only the files you change.
- `describeGate`, `formatClock` and the window validation are pure and can be unit-tested without a DOM.
- Visual QA targets: Settings at 1280×800; Library/Channel at 1920×1080; check keyboard Tab order and the focus ring on a ChannelCard, the profile picker and the Admin tabs.
- No text claims here depend on a Mac except UX-08, which is labelled a hypothesis.
