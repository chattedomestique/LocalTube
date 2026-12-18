# LocalTube — Download State Machine & Persistence Audit (role: pipeline-state)

Date: 2026-12-18. Branch `claude/lucid-wozniak-aak0lk` (clean tree, nothing in the repo was modified).
Question answered: **can we lose a video, strand it, double-download it, or mark it ready when it isn't?** Yes to all four, in specific ways listed below. Each finding cites file:line from the code I read.

Reference prototype (compiled and run with the Swift 6.0.3 Linux toolchain; all assertions pass): `/tmp/claude-0/s/447827868092/scratchpad/research/proto/DownloadPolicy.swift` + `main.swift`. It holds the failure classifier, retry/backoff policy, circuit breaker, `DownloadWindow` (DST-safe) and `DownloadGate`. They are Foundation-only so they can move into `Sources/LocalTube/Services/` unchanged and be covered by `Scripts/linux-tests`.

---

## 1. Summary

The core queue loop is sound. `processNext` has no suspension points, so it cannot re-enter itself. `activeDownloadCount` is released on every exit I traced. Items cancelled while still `waiting` never start. A video deleted mid-download is not resurrected in memory or in the DB. Most of the September fixes (P1, P2, P3, P7, P8, P9) verify in code.

The pipeline still has these structural gaps, in priority order:

1. **Stop requests are not honoured before the process exists (PS-01).** `cancel`/`cancelDownloads` only kill `item.activeProcess`. For up to ~90 s (the `fetchVideoTitle` window) the process is nil, nothing re-checks `item.state`, and the download launches anyway. A "pause while watching" feature built on the current `cancel()` would leak a full download during playback. A deleted channel's folder is also re-created (`createDirectory` at DownloadService.swift:293) and the video is downloaded into it.
2. **There is no pause concept (PS-04).** The only stop primitive is `cancel()`, which writes `.queued` and zeroes progress. It conflates user-cancel, system-stop (quit, relocation, delete) and "wait". No UI path can reach it: the WebUI has no cancel message (BridgeMessage.swift has no `cancelDownload`; only the dead SwiftUI `DownloadQueuePanel` calls it). Section 4 gives the pause model.
3. **Failures are unclassified and retried forever (PS-03).** `AppState.requeueMissingAndFailed` (AppState.swift:543-546) retries *every* `.error` video after every successful sync (launch, midnight, manual Sync, addChannel). Private, removed, members-only, geo-blocked and age-gated videos get a fresh title fetch and a full yt-dlp run each time. A YouTube 429 or bot-check marks the whole queue failed, with no breaker.
4. **Orphaned yt-dlp/ffmpeg children after a crash or force-quit (PS-02, PS-17).** The P12 fix covers only the clean-quit path, and even there ffmpeg survives. After a crash or force-quit the relaunch resumes the video while the old yt-dlp may still hold the same `.part`.
5. **State is lost or wrong in the success path (PS-05/06/07/13).**
   - The success write is a full-row overwrite from a snapshot taken before the download, so it reverts `sortOrder` changes.
   - A DB failure after the file is on disk flips a finished video to `.error`.
   - The output path is only persisted at completion, so a title drift between attempts gives a different filename, a second full download and an orphan.
   - `.ready` is set with no validation: duration 0 and codec are never checked.
6. **A first sync of a big channel is unbounded (PS-08).** `fetchVideoList` fetches the whole channel under a 180 s timeout. The loop then does O(N²) main-thread work and N separate DB commits, and the app emits a full-library JSON snapshot on every completion and error (PS-09).
7. **Environment changes at runtime are not noticed (PS-10/11/22).** There is no volume mount monitor, no sleep/wake handling, no idle-sleep assertion, and no free-disk check. A Mac that sleeps at 11:30 pm downloads nothing, and unplugging the library mid-run strands the queue until midnight.

I also checked `verify()` and found it re-queues every missing file with no confirmation threshold (PS-12). A renamed channel folder would trigger a mass re-download at 11 pm.

---

## 2. Method

- Read in full: `DownloadService.swift`, `AppState.swift`, `LibraryStore.swift`, `DatabaseService.swift` (open, videos, migrations hooks), `DatabaseMigrations.swift`, `Video.swift`, `DownloadQueueItem.swift`, `LibraryMaintenanceService.swift` (verify, scanFilesystem, relocate, deleteFiles), `ChannelSyncService.swift`, `ShellRunner.swift`, `AppDelegate.swift` (launch/terminate/midnight/folder polling), the download-related handlers in `LocalTubeBridge.swift`, `BridgeEventEmitter.swift` (state and video payloads), `NewChannelFlow.swift` (tail), and the WebUI `types.ts`/`store.ts`/`VideoCard.tsx` download usage.
- Traced each transition of `Video.downloadState` × `DownloadQueueItem.state` × (in-memory write, `updateVideoAndPersist` Task, direct `DatabaseService` write) for the events listed in the brief. Tables are in section 3.
- Verified reachability with grep. `ContentRootView`/`EditorRootView`/`NewChannelFlow` (SwiftUI) are referenced nowhere else, so the WebUI is the only live UI. The WebUI sends no cancel message. `appState.undoManager` is never assigned, so undo is inert.
- Built and ran a reference prototype of the proposed pure types (above) to confirm the rules and DST arithmetic are consistent.
- Sources: yt-dlp README and extractor source, AWS Architecture Blog, SQLite WAL docs, Apple QA1340/ProcessInfo docs, AWS SQS DLQ docs (section 5).
- Not verified (no Mac): runtime behaviour of macOS process groups, `NSWorkspace` notifications, AVPlayer codec support. Where a claim rests on prior knowledge rather than code or a fetched source, it is marked *knowledge*.

---

## 3. State machine as it exists today

### 3.1 Transition table (video row × queue item × DB)

| # | Event | Video.downloadState (memory) | Queue item | DB write | File:line | Notes |
|---|---|---|---|---|---|---|
| T1 | `enqueue` (new/ retry / resume) | → `.queued`, progress 0, error nil (only written if it wasn't `.queued`) | new `.waiting` | `updateVideoAndPersist` (Task, fire-and-forget) | DownloadService.swift:53-78 | de-dups against live items only |
| T2 | `processNext` picks item | unchanged | `.waiting`→`.active`, count++ | none | :195-207 | folder check at :185 |
| T3 | `downloadVideo` start | → `.downloading` | | `updateVideoAndPersist` full row from stale `video` snapshot | :274-278 | **PS-05** |
| T4 | title fetched | title changed | | same, full row | :283-288 | yt-dlp spawn #1 per video (**PS-14**) |
| T5 | yt-dlp process runs | progress mutated in memory only | `item.progress` | none (progress never persisted) | :333-351 | late Tasks: **PS-21** |
| T6 | success | `.ready` + paths + duration, in memory first | `.completed` | **awaited** `DatabaseService.updateVideo` full row | :217-224 | if DB throws → **PS-06** |
| T7 | failure | `.error` + message | `.failed` | `updateVideoAndPersist` | :229-243 | no classification, no counters (**PS-03**) |
| T8 | stop/cancel via `cancel()` | → `.queued`, progress 0 | `.cancelled` | `updateVideoAndPersist` | :105-114 | **PS-04**, **PS-01** |
| T9 | delete during download | row removed | `.cancelled` (`cancelDownloads` sets state, kills process if present) | `deleteVideo`; files removed in a detached Task | AppState.swift:320-329, DownloadService.swift:90-96 | **PS-01** window |
| T10 | quit | `cancelAll()` → all live items `.queued`/`.cancelled`; persist Tasks may not land | | | AppDelegate.swift:180-186 | DB still says `.downloading`; heals on load |
| T11 | crash / force-quit / sleep | nothing runs | | DB row left `.downloading` or `.queued` | | children may outlive app (**PS-02**) |
| T12 | relaunch load | `.downloading`→`.queued`, progress 0 | | `persistVideos` | LibraryStore.swift:410-427 | clean |
| T13 | relaunch resume | `.queued` videos get `.waiting` items | | | DownloadService.swift:156-172 | AppDelegate.swift:115 |
| T14 | `verify` missing | `.ready`→`.queued` (path kept) | `enqueue` | `persistVideos` | LibraryMaintenanceService.swift:263-292 | **PS-12** |
| T15 | sync success | `.error` videos → `retryDownload`; `.ready`+missing → T14 | | | AppState.swift:522-548 | **PS-03** |

### 3.2 Per-scenario outcome

| Scenario | Outcome today | Verdict |
|---|---|---|
| Normal completion | Ready in memory, then DB write. Thumbnail moved, duration probed. | OK, but **PS-05/06/13** |
| Failure | `.error` + yt-dlp's last 3 ERROR lines. Retried at next sync. | Works, but never ends (**PS-03**) |
| User cancel | No UI path. `cancel()` → `.queued` → **resurrects on relaunch** (`resumePendingDownloads` picks every `.queued`). | Not intended as "cancel" (**PS-04**) |
| Quit (clean) | yt-dlp gets SIGTERM; ffmpeg child orphaned; the SIGKILL timer at ShellRunner.swift:253 never fires because the app is exiting. `.part` kept. | Mostly OK (**PS-17**) |
| Force-quit / crash | yt-dlp (and ffmpeg) keep running as orphans (*knowledge*: macOS reparents to launchd). Relaunch re-enqueues → two writers on one `.part`. | Real corruption/duplicate risk (**PS-02**) |
| Mac sleep mid-download | No handling. Sockets die, 10-min watchdog or yt-dlp errors → `.error`. Retry waits for next sync. | **PS-11** |
| Library unplugged mid-download | In-flight processes fail → `.error` (blamed on the video). No runtime monitor flips `libraryFolderAvailable`; waiting items stay waiting; after re-plug nothing calls `processNext`. Recovery at next midnight sync or restart. | **PS-10** |
| Delete during download | Process killed if it exists. `removeVideo` deletes files concurrently. If the download is in the title-fetch window it continues and re-creates the folder. | **PS-01** |
| Duplicate YouTube ids | DB index on `youtube_video_id` is non-unique (DatabaseMigrations.swift:122). The in-channel guard is check-then-act on the main actor (safe). The sync loop does not add ids to `existingSet`, so duplicate ids inside one yt-dlp listing duplicate rows. Cross-channel duplicates download twice. | **PS-18** (low) |
| Retry storm | `enqueue` de-dups live items. But every library-reconnect re-runs `startLibraryServices` → full sync → retry of all errors (AppDelegate.swift:158). | **PS-19** |

---

## 4. Answers to the six required questions

### Q1. Do permanently unavailable videos retry forever? **Yes.**

- **Evidence.** AppState.swift:543-546 loops `for video in videosForChannel(channel.id) where video.downloadState == .error { await downloadService.retryDownload(...) }` with no kind, count, or time check. `syncChannel` reaches it on every success (launch via `autoSyncSourceChannels` AppDelegate.swift:118, midnight AppDelegate.swift:139, the Sync button, new-channel add).
- **Cost per retry.** `retryDownload` resets `downloadError=nil` (the user loses the reason and the card flickers error→queued). Then comes a title spawn (≤90 s) and a full yt-dlp extraction. 30 dead videos × every launch is a lot of work inside a 5-hour window and a steady source of 429s.
- **Flip side.** If the sync's list fetch fails (offline at 11 pm), `syncChannel` returns before `requeueMissingAndFailed` (AppState.swift:451), so transient failures also wait for the next successful sync.

**Proposed classification** (prototype `DownloadFailureClassifier`, tested). The input is yt-dlp's last ERROR lines plus our own synthetic messages. Matching is case-insensitive substring, and environmental is checked first.

| Kind | Meaning | Matches (substring) | Per-video counter? | Next attempt |
|---|---|---|---|---|
| `permanent` | video-specific, won't fix itself | "private video", "has been removed", "video unavailable", "no longer available", "account … terminated", "blocked it", "not made this video available in your country", "members-only"/"join this channel", "confirm your age"/"age-restricted", "drm", "copyright" | attempt_count++ | one re-probe after 30 days; otherwise manual Retry only |
| `scheduled` | exists but not yet | "premieres in", "live event will begin" | no | +6 h (cap 4 tries) |
| `transient` | network/server/unknown/stall | "http error 5xx", timeouts, resets, our `.stalled`, anything unmatched | attempt_count++ | full-jitter exponential: base 15 min, cap 24 h, **max 5**, then parked (manual only) |
| `environmental` | not the video's fault | "http error 429", "too many requests", "rate-limited", "ip is likely being blocked", "not a bot", "no supported javascript runtime", "no space left", "unable to open for writing", read-only FS, "could not be launched", ffmpeg missing | **no** | queue-level circuit breaker, not per video |
| `cancelled` | user stopped it | n/a | no | never automatic |

- **Sourcing.** yt-dlp texts verified in yt-dlp source: "All player responses are invalid. Your IP is likely being blocked by Youtube" (expected=True), the session "has been rate-limited by YouTube for up to an hour", the geo message "The uploader has not made this video available in your country", the age-restriction warning "This video is age-restricted; some (or all) formats may be missing", "No supported JavaScript runtime could be found" (warning), and the bot-check "Sign in to confirm you're not a bot" (called out in the source comments). The private / removed / members-only strings are *knowledge* and need real-world confirmation. That is why unknown text defaults to `transient` with a cap, never to `permanent`.
- **"Sign in" trap.** "Sign in to confirm you're not a bot" must not be classified with the permanent "sign in to confirm your age" family. The prototype test checks this ("bot … must NOT be permanent even though 'sign in'").
- **Circuit breaker** (prototype `DownloadCircuitBreaker`). One environmental failure, or 3 consecutive failures with no success in between, opens it. Delays are 15 → 30 → 60 → 120 → 240 min with jitter. After the delay it goes half-open and allows one probe; success closes it, failure re-trips. This is the AWS "control and limit retry calls" pattern. Without it, a rate limit at 11:05 pm fails the entire queue in minutes and burns every video's retry budget.
- **Where to store.** Migration 10 (current `user_version` is 9, `DatabaseMigrations.latestVersion` at line 16; migrations are append-only and purely additive per the file header):

```sql
BEGIN IMMEDIATE;
ALTER TABLE videos ADD COLUMN attempt_count   INTEGER NOT NULL DEFAULT 0;
ALTER TABLE videos ADD COLUMN last_attempt_at REAL;
ALTER TABLE videos ADD COLUMN next_attempt_at REAL;      -- NULL = eligible now (or parked if error_kind set)
ALTER TABLE videos ADD COLUMN error_kind      TEXT;      -- permanent|scheduled|transient|environmental|cancelled
CREATE INDEX IF NOT EXISTS idx_videos_state_retry ON videos(download_state, next_attempt_at);
PRAGMA user_version = 10;
COMMIT;
```

- The whole migration goes in one transaction (see PS-16).
- Add `downloadErrorKind`, `attemptCount`, `nextAttemptAt` to `Video` (with defaults), to `insertVideo`/`updateVideo`/`fetchVideos`/`videoFromStatement` (DatabaseService.swift:326-412, 940-964) and to `Video.bridgePayload` (BridgeEventEmitter.swift:395-413).
- Rollback is safe: an older build ignores the columns, and its INSERTs omit them and get the defaults. No new `download_state` raw value is introduced; an older build maps unknown raw values to `.queued` anyway (DatabaseService.swift:951).
- **Legacy rows.** `error_kind IS NULL` on an `.error` row means "pre-migration". On load, run the classifier once over `download_error` and persist the result. Unknown → transient with `attempt_count = 1`.
- **Auto-requeue rule** (prototype `RetryPolicy.isEligible`): requeue an `.error` video only if `error_kind != cancelled && next_attempt_at != nil && next_attempt_at <= now`. This replaces AppState.swift:543-546. The same check runs when the window opens, not only after a sync.
- **UI.** Show permanent failures as "Not available on YouTube" with a neutral style and an admin-only "Remove" action. Never show red error cards to kids (UI teammates own this; the payload carries `downloadErrorKind`).

### Q2. Does a DB throw after the file is on disk orphan or re-download the file?

- **Path.** Success path at DownloadService.swift:217-224: `appState.updateVideo(updatedVideo)` sets `.ready` in memory, then `try await DatabaseService.shared.updateVideo(updatedVideo)`. If it throws, the catch at :229 runs. `item.state` is `.active`, not `.cancelled`, so it goes to `.failed`. `videoById` returns the in-memory video (still `.ready` with a path), which is set to `.error` and persisted through the Task path. `eventHandler?(.error)` fires.
- **File.** The file stays on disk. Not orphaned in the strict sense, and `verify` treats non-ready videos' paths as referenced (LibraryMaintenanceService.swift:402-408).
- **Re-download.** A later `retryDownload` calls `downloadVideo`. `video.localFilePath` is non-empty and under `videosDir`, so `outputPath` is reused (DownloadService.swift:299-301). yt-dlp then reports the file as already downloaded (*knowledge*; default `--no-overwrites`/`--continue` behaviour per README) and exits 0. So bytes are not re-downloaded, but it costs a title fetch plus a full yt-dlp extraction, and fails if YouTube is unavailable or rate-limiting that night. A finished video sits in `.error` until then.
- **Worse variant.** If the DB failure is persistent (disk full, locked), the in-memory `.ready` is lost on relaunch. The DB still says `.downloading` from T3, and the DB `local_file_path` is empty because the path was never persisted before completion. Relaunch recomputes the path from the title slug (DownloadService.swift:303-304). If the title fetch gave a different answer this time, the filename differs. That means a second full download plus an orphan (**PS-07**).
- **Fix** (R5): (a) persist the reserved `outputPath` in the `.downloading` row at start; (b) split "download" from "finalize": if the finalize DB write fails, retry it with backoff in-process (3×, 1/2/4 s) and, if it still fails, keep the item in a "finalizing" state and do not mark `.error`; (c) never re-run yt-dlp for a file that already exists and validates.

### Q3. Cancel sets the video to `.queued`, so a cancelled download resurrects on relaunch. Intended?

- **Verified.** cancel() at DownloadService.swift:105-114 writes `.queued` + progress 0; `resumePendingDownloads` re-enqueues every `.queued` video (:161). So a cancelled download resurrects after relaunch.
- **Not a user feature today.** `cancel` is reachable only from quit (AppDelegate.swift:184), relocation (LibraryMaintenanceService.swift:611) and the dead SwiftUI panel. For those system uses `.queued` is correct. It is wrong for a real user-cancel. The WebUI offers none.

**Proposed vocabulary:**

| Verb | Trigger | Process | Video state / DB | Queue item | Survives relaunch? |
|---|---|---|---|---|---|
| **Pause** (system, gate closed) | window closes, playback starts, folder unplugged, deps missing, low disk, breaker open | stop (SIGTERM tree) | stays `.queued`, **progress kept** (DB `download_progress` written once) | back to `.waiting` once the process is gone | yes (re-evaluated on launch) |
| **Cancel** (admin, per video) | new bridge message `cancelDownload` | stop | `.error` + `error_kind='cancelled'`, message "Stopped. Tap Retry" | `.cancelled` | stays stopped; never auto-requeued |
| **Remove** (delete) | existing delete | stop | row deleted, files deleted | `.cancelled` | gone |
| **Quit** | terminate | stop | nothing special (DB already says queued/downloading; load heals) | n/a | resumes |

Add `DownloadService.suspendAll(reason:)` (pause, quit, relocation) and keep `cancel(item:)` as the user verb with the semantics above.

### Q4. State model for PAUSE

**Principle: pause is a property of the queue controller, not of any video.** No new `Video.downloadState` raw value and no new `DownloadQueueState` case that is persisted.

- **Not failures.** They never touch `attempt_count`, `error_kind`, or the breaker (except `backoff`, which is itself the breaker).
- **Progress is kept.** DB `download_progress` and `localFilePath` (reserved path) persist, and `.part` stays on disk. yt-dlp's `--continue` is the default ("Resume partially downloaded files/fragments (default)", README).
- **Derived state in core** (prototype `DownloadGate.holds(inputs, calendar:)`, `DownloadHold` enum). Holds ordered by display priority; empty == open:
  `starting` (fail-closed before launch services start), `playback`, `userPaused` (persisted in `AppSettings`), `libraryUnavailable`, `dependencyMissing`, `lowDisk` (< 10 GB free default), `outsideWindow(opensAt:)`, `backoff(until:)`.
- **Persisted.** `AppSettings` (tolerant decoding already exists) gains `downloadSchedule {enabled, startMinute=1380, endMinute=240}` and `downloadsPausedByUser`. Videos persist `.queued` plus the migration-10 fields. Nothing else.
- **DownloadService changes** (the scheduler teammate wires the inputs, I define the contract):
  - `private(set) var holds: [DownloadHold]` (@Observable). `processNext()` returns immediately if `!holds.isEmpty`. It is the single choke point for starting work, so every start path (enqueue, resume, retry, verify, sync) is gated.
  - On the open→held edge call `suspendActive(reason:)`. For each active item set `item.stopRequest = .suspend(reason)`, then `ShellRunner.forceTerminate` on the whole process tree (PS-17). **The item stays `.active` and keeps its slot** until its Task ends, so a re-open cannot launch a second copy of the same video while the old process is dying. In the Task's catch, a `.suspend` request sets `item.state = .waiting`, persists `.queued` with progress kept, and does not emit `.error`. The same flag handles `.cancel` and `.delete`.
  - On held→open call `processNext()`.
  - `downloadVideo` must check `item.stopRequest` at checkpoints: before the title fetch, after it, before `createDirectory`, immediately before `ShellRunner.stream`, and right after the stream starts (the process handle can be terminated at once). This closes PS-01. Store the `Task` handle on the item so it can be cancelled.
  - Gate re-evaluation triggers: a timer set to `DownloadWindow.nextTransition(after:)` (use `Calendar.nextDate`, never `+86400`; DST nights are 4 h or 6 h, the prototype tests the spring-forward night), plus `NSWorkspace.didWakeNotification`, `NSSystemClockDidChange`, `NSSystemTimeZoneDidChange`, `didMount/didUnmount`, playback start/stop, dependency change, settings change.
  - Playback hook: set `playback` **before** the player opens (`handlePlayVideo` / `PlayerOverlayController.present`) and clear on stop and on any dismissal/teardown path. Use a reference-counted token so a crash in the overlay cannot leave downloads blocked forever. On release, wait ~5 s before resuming so rapid video-to-video navigation doesn't thrash processes.
  - **Fail-closed at launch.** Default `started = false` → hold `.starting`, so the `resumePendingDownloads`/`autoSync` calls in `startLibraryServices` (AppDelegate.swift:111-118) cannot start a process before the gate is evaluated.
- **What the UI sees** (additions to `AppState.bridgePayload`, BridgeEventEmitter.swift:283-320, plus a delta event `downloadGateChanged`):
  - `downloads.gate = { open, holds: ["playback", …], primary, opensAt?, closesAt?, backoffUntil? }`.
  - `downloads.counts = { queued, active, retryWaiting, unavailable, failed }`.
  - Per video: `downloadState` (unchanged 4 values) + `downloadErrorKind` + `nextAttemptAt`. A queued card renders "Waiting for tonight" / "Paused while watching" from `gate.primary`; no card is red.
  - WebUI `store.ts:145` and `:180` force `downloadState: 'downloading'` on every progress event. Change that to apply progress only when the video is `downloading` or `queued` **and** the gate is open, otherwise a late progress event shows a paused video as downloading (PS-21).
- **Relaunch.** Load heals `.downloading`→`.queued` (keep progress, change LibraryStore.swift:417 so progress isn't zeroed). `resumePendingDownloads` creates `.waiting` items. The gate decides whether anything starts. A `.part` left by a pause is picked up by the same reserved path.
- **Hard stop at 04:00.** The gate closes the process even at 98%. The cost is bounded, because yt-dlp resumes from `.part`, and merge restarts are cheap. Post-processing already started (ffprobe, thumbnail) may finish; they are short and it avoids a dangling half-state.

### Q5. First sync of a channel with thousands of videos

What happens (bridge `handleAddChannel` → `syncChannel`, LocalTubeBridge.swift:571-577 → AppState.swift:418-517):

1. `ChannelSyncService.fetchVideoList` (ChannelSyncService.swift:29-34) runs `--flat-playlist` for the **entire** channel under a 180 s `ShellRunner.run` timeout. A multi-thousand-video channel can exceed that and fail forever with `lastSyncError`. (The only cap is `ChannelResolverService.cap = 200` in the dead SwiftUI path.) The same unbounded fetch repeats on every launch and midnight.
2. The loop at AppState.swift:475-489 does, per entry on the main actor with no suspension: `addVideo` (array copy-on-write of the whole channel list, `Task`→1 DB insert = 1 commit) and `await enqueue` (`removeAll`, `contains`, `trimFinishedEntries` over the queue; `videoById` scans all videos). That is O(N²) main-thread work, a few seconds of UI freeze at N≈3000, plus N individual WAL commits. In WAL mode the default `synchronous` is FULL, so every commit syncs the WAL ([SQLite WAL docs](https://www.sqlite.org/wal.html)).
3. `activeDownloadCount` is not an issue (max 4), but the queue array and `downloadQueue` payload grow unbounded, and **every completion and every error emits a full-library state snapshot** (AppDelegate.swift:355-363 → `bridgePayload` serialises every video of every channel, BridgeEventEmitter.swift:305-310). 3000 completions × ~3000 videos is O(N²) JSON built on the main thread, plus a full React store replace each time. This is a plausible contributor to "laggy" during downloads.
4. The library UI gains thousands of "queued" cards at once, which is wrong for a children's library.

**Recommendations (R6):**
- P0: add `--playlist-end` (newest first; first sync 200, incremental syncs 60) to `fetchVideoList`, with a larger timeout only for the first sync. Insert and enqueue in **bulk**: `DatabaseService.insertVideos([Video])` in one transaction (reuse the `beginTransaction`/`commit` pattern at DatabaseService.swift:179-204) and `DownloadService.enqueue(videos:channel:)` that builds a `Set` of live ids once.
- P0: replace per-completion full snapshots with `videoUpdated`/`downloadGateChanged` delta events (`emitVideosUpserted` already exists, LocalTubeBridge.swift:641).
- P1: cap the first sync's *visible* backlog. Insert at most 50 newest rows; record the rest as known-but-not-imported in a `channel_backlog(channel_id, youtube_video_id, position, PRIMARY KEY(channel_id, youtube_video_id))` table (ON DELETE CASCADE, in migration 10). At each window open, if the queue is empty, promote the next 25. The admin chooses "latest 10 / 25 / 50 / all" when adding the channel. Without the table, later syncs would re-import the older videos as "new".
- P1: give the queue a priority (manual admin additions ahead of the backlog).

### Q6. Races, `Task {}` in `processNext`, `activeDownloadCount`, re-entrancy

Verified clean:
- **Re-entrancy.** `processNext` has no `await` before the loop and none inside it, so on the main actor it is atomic. Nested calls come only from Task completions and `enqueue`, each running to completion. The count is incremented before the Task is created (DownloadService.swift:206-207), so no double-start.
- **Accounting.** `activeDownloadCount -= 1` (:246) is reached on success, on throw before the process starts (title, `createDirectory`, path logic), on launch failure (`launchFailedExitCode` resumes the continuation with a throw, :356-358), on stall and on cancel. I found no early `return` inside the Task body. A waiting item that is cancelled never gets a slot, because only `.waiting` items are picked (:196).
- **Delete mid-download** with the process already running: killed, caught as `.cancelled`, silent (:231). A video deleted after completion but before the write is not resurrected (:219).

Problems found:
- **PS-01 (high):** no cancellation check before the process exists (see findings).
- **PS-21:** progress `Task { @MainActor }` hops can run after the item finished, so they write `downloadProgress` onto a ready video in memory (:346-349) and re-insert `lastProgressTime` (:344, leak). They are practically FIFO ahead of the completion, so this is low; but the JS side forces `downloading` (store.ts:145).
- **PS-15:** `updateVideoAndPersist` fires an independent `Task` per write (LibraryStore.swift:581). Ordering between two writes to the same row relies on actor mailbox FIFO, which Swift does not guarantee. `DatabaseService.updateVideo` also ignores `sqlite3_changes` (DatabaseService.swift:409), so an UPDATE racing ahead of its INSERT (`addVideo` → Task insert, then `enqueue` → "download start" Task) affects 0 rows and reports success. In practice FIFO holds, but a single ordered persistence queue makes it a guarantee (R5).
- **No `Task` handle retention:** `Task { … }` at :209 is unstructured and not stored, so there is no cooperative cancellation (feeds PS-01).

---

## 5. Best practices (with sources)

| Practice | Rationale | Source |
|---|---|---|
| Exponential backoff **with full jitter**, a hard maximum attempt count, and a retry budget | Avoids synchronized retry storms and stops retrying things that won't recover. AWS's simulation showed jitter more than halved call count vs plain backoff. | [AWS Architecture Blog: Exponential Backoff And Jitter](https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/); [AWS Well-Architected REL05-BP03](https://docs.aws.amazon.com/wellarchitected/latest/framework/rel_mitigate_interaction_failure_limit_retries.html) |
| Park poison items after N attempts (dead-letter) instead of retrying forever | A permanently failing item must not consume capacity or hide real failures. SQS default `maxReceiveCount` 10; AWS says ≥5 and never 1. We use 5 transient attempts then "parked". | [AWS SQS dead-letter queues](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/SQSDeadLetterQueue.html) |
| Lease/visibility semantics: an in-flight item is invisible to other consumers and returns on timeout | Same idea as our "item keeps its slot until its Task ends" and the 10-min stall watchdog; delivery is at-least-once so the work must be idempotent (reserved path + yt-dlp `--continue`). | [AWS SQS visibility timeout](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/AboutVT.html) |
| Circuit breaker for dependency-level failures (rate limit, IP block) | Per-item counters cannot tell "this video is broken" from "YouTube is limiting us". | [AWS Builders' Library: Timeouts, retries and backoff with jitter](https://aws.amazon.com/builders-library/timeouts-retries-and-backoff-with-jitter) |
| Application-crash durability is independent of `synchronous`; power-loss durability needs FULL | Our DB writes survive a crash; recent state-transition writes can be lost on power loss with NORMAL. Keep default FULL for the videos table; batch many inserts into one transaction to keep it cheap. | [SQLite WAL](https://www.sqlite.org/wal.html), [SQLite durability notes](https://www.agwa.name/blog/post/sqlite_durability) |
| Resume via `.part` + `--continue` (default); `--retries` default 10; `--print after_move:filepath` returns the final path | We rely on yt-dlp resume for pause. Use `after_move:filepath` instead of assuming the `-o` path, which can mismatch the container. | [yt-dlp README](https://github.com/yt-dlp/yt-dlp/blob/master/README.md) |
| Prevent **idle** system sleep while there is work, observe sleep/wake on `NSWorkspace`'s own notification center; forced sleep (lid close) cannot be prevented | Without `ProcessInfo.beginActivity(options: .idleSystemSleepDisabled…)` a TV Mac sleeps before 11 pm work finishes. | [Apple QA1340](https://developer.apple.com/library/archive/qa/qa1340/_index.html), [ProcessInfo.ActivityOptions](https://developer.apple.com/documentation/foundation/processinfo/activityoptions) |
| Idempotent, column-scoped writes; single-writer ordered persistence | Full-row writes from stale snapshots lose concurrent edits (PS-05). | knowledge |
| Atomic finalize: write final file/state only after validation (ffprobe) | "ready" should mean playable. | knowledge |
| Process-tree termination and PID registry for children that outlive the app | Child processes are not killed when the parent dies on macOS; reap on next launch. | knowledge (libproc `proc_listchildpids`, `kill`) |

---

## 6. Findings

Severity: critical / high / medium / low. Effort: S ≤ half a day, M ≈ a day, L multi-day.

### PS-01 (high, M) Stop requests are ignored before the yt-dlp process exists
- **Where:** DownloadService.swift:90-96, 105-114 (cancel only kills `item.activeProcess`), :274-311 (no checkpoints), :293-294, :319-366; AppState.swift:320-329.
- **Evidence:** `downloadVideo` runs `fetchVideoTitle` (timeout 90 s, :530), then `createDirectory`, then `ShellRunner.stream`. `item.activeProcess` is nil until :365. `cancel`/`cancelDownloads` set `item.state = .cancelled` but nothing in `downloadVideo` reads it. The unstructured `Task` (:209) is not retained, so it cannot be cancelled either.
- **Consequences:**
  - **Pause while watching fails** for any download that is in its title-fetch window when playback starts.
  - A deleted video or channel keeps downloading, and `createDirectory(withIntermediateDirectories:)` **re-creates the folder `removeChannel` just trashed** (AppState.swift:306-308).
  - On completion the video is gone, so `item.state = .cancelled` (:226) and the finished file stays on disk as an orphan (no cleanup).
- **Fix:** `DownloadQueueItem.stopRequest` enum plus checkpoints and a retained Task handle (Q4 / R2). On the delete path also remove files *after* the Task has ended, or re-run `deleteFiles` when a download for a deleted video ends.

### PS-02 (high, M) Orphan yt-dlp/ffmpeg after crash or force-quit race the resumed download on the same `.part`
- **Where:** DownloadService.swift:319-365; AppDelegate.swift:180-186 (the only guard); ShellRunner.swift:196-206, 249-258.
- **Evidence:** The September P12 fix is `applicationWillTerminate` → `cancelAll()`. `applicationWillTerminate` does not run on force-quit, crash, `kill -9`, or macOS shutdown-by-timeout. Child processes created through `Process` are not killed when the parent dies (*knowledge*: reparented to launchd). On relaunch, `healInterruptedDownloads` + `resumePendingDownloads` start a second yt-dlp on the same output path while the first may still be writing. yt-dlp opens `.part` for append; two writers give a corrupt `.part`. `SingleInstanceGuard` only guards the app.
- **Fix:** PID registry + launch-time reaper (R4).

### PS-03 (high, M) Permanently unavailable videos retry forever; no failure classification
See Q1. AppState.swift:543-546, DownloadService.swift:229-243 (no kind/count), DownloadService.swift:118-135 (retry clears `downloadError`). Fix: classifier + `RetryPolicy` + breaker + migration 10 (R3).

### PS-04 (high, M) No pause; `cancel()` conflates system-stop and user-cancel; no user cancel exists
See Q3/Q4. DownloadService.swift:105-114; BridgeMessage.swift has no cancel message; AppDelegate.swift:184 and LibraryMaintenanceService.swift:611 depend on the "stop → queued" meaning. Fix: `suspendAll(reason:)`, user `cancel` → `.error`/`cancelled`, gate (R1).

### PS-05 (medium, S) Success/start writes overwrite the whole row from a stale snapshot
- **Where:** DownloadService.swift:274-278 (`updatedVideo = video`, captured at :198 before the download), :217-224, :401-410; DatabaseService.swift:382-412 (`updateVideo` writes title, paths, duration, resume position, state, progress, error, **sort_order**, thumbnail_version).
- **Evidence:** An admin drag-reorder during the download (`moveVideos` → `updateVideosBatched`, LibraryStore.swift:588-604) is reverted for that video when the download completes: both the in-memory copy (`appState.updateVideo(updatedVideo)`) and the DB row get the old `sortOrder`. That can also produce duplicate `sort_order` values within a channel.
- **Fix:** column-scoped statements: `markDownloadStarted(id, reservedPath, title?)`, `markDownloadProgress` (not persisted), `finalizeDownload(id, path, thumb, duration, thumbVersion)`, `markFailed(id, kind, message, attempt, nextAttemptAt)`, `markQueued(id, keepProgress)`. In memory, mutate the current `videoById` copy, not the snapshot.

### PS-06 (medium, S) A DB failure after the file is on disk marks a finished download as failed
Q2. DownloadService.swift:217-224 → :229-243. Fix: finalize-with-retry, separate "finalizing" handling, don't mark `.error` for persistence failures (R5).

### PS-07 (medium, S) Output path is persisted only at completion; title drift causes duplicate downloads/orphans
- **Where:** DownloadService.swift:278 (start write has empty `localFilePath` on a first attempt), :283-288 (title may change), :296-306 (path derived from the *current* title slug), :401 (path persisted only at the end).
- **Evidence:** If the first attempt got title A (written by "download title") and the file is later retried with title B (title fetch failed or the video was renamed on YouTube), a new filename is derived. The old `.part`/file is orphaned; verify reports it as orphan/partial but never deletes (LibraryMaintenanceService.swift:473-499); the second attempt downloads from zero.
- **Fix:** compute the path once, persist `local_file_path = reserved path` with the `.downloading` row (after the title step), and reuse it (the reuse code at :299-301 already works once the path is in the DB). Verify's `-<uuid8>` suffix match then also protects renamed titles.

### PS-08 (high, M) First/incremental channel sync is unbounded
Q5. ChannelSyncService.swift:29-34; AppState.swift:473-489; LocalTubeBridge.swift:612-649 (cap 50 on manual URLs is fine). Fix: R6.

### PS-09 (medium, S) Full-library snapshot emitted on every completion and error
AppDelegate.swift:355-363; BridgeEventEmitter.swift:283-320. Fix: delta events (R6/R10). A visible lag source during download sessions.

### PS-10 (medium-high, M) No runtime detection of library unplug/replug; active downloads are blamed on the video and the queue can stall
- **Where:** AppDelegate.swift:145-162 (polling timer is started only when the folder is unavailable at launch or at midnight), DownloadService.swift:185-192 (`processNext` silently returns), AppState.swift:176-191.
- **Evidence:** Unplug mid-run: the 4 active yt-dlp processes fail with write errors → `.error` with the raw message (T7), counted against the videos, retried next sync. `libraryFolderAvailable` stays true, so the UI shows nothing. After re-plug no one calls `processNext`, so waiting items sit until the next midnight sync (AppDelegate.swift:139 → `syncChannel` → `enqueue` → `processNext`) or a restart.
- **Fix:** gate input `libraryUnavailable` fed by `NSWorkspace.didMount/didUnmountNotification` plus a 30 s poll while the queue is non-empty; an environmental failure when the folder is unavailable pauses instead of failing; reconnect calls `processNext` directly (R7).

### PS-11 (high for feature value, M) No sleep/wake handling and no idle-sleep assertion
- **Where:** no `willSleep`/`didWake`/`beginActivity`/IOPMAssertion anywhere in `Sources` (grep).
- **Evidence:** the owner wants downloads 11 pm–4 am on a TV Mac. A Mac with default Energy Saver sleeps when idle, so nothing downloads. After a lid-close/forced sleep sockets are dead and downloads fail or stall for the 10-minute watchdog. Apple's docs: idle sleep can be disabled by `ProcessInfo.beginActivity`, forced sleep cannot (source above).
- **Fix:** hold an `.idleSystemSleepDisabled` activity only while the gate is open **and** work is pending (plus `.userInitiated` flags so App Nap doesn't throttle yt-dlp's parent). On `didWake` re-evaluate the gate and treat connections that died with the sleep as transient without charging attempts. Document that the Mac must be on at 11 pm (`pmset repeat wakeorpoweron` needs admin and is out of app scope).

### PS-12 (medium, S) `verify()` re-queues every missing file with no confirmation threshold
LibraryMaintenanceService.swift:263-292; AppDelegate.swift:111; AppState.swift:532-541.
A channel folder renamed in Finder, a share that mounts with a different layout, or a transiently stale `stat` on a network volume makes every ready video `.queued` at launch. A large library then re-downloads next window with no human decision, and the `.ready` state (still playable elsewhere) is lost immediately. Fix: if missing > 20 videos or > 20 % of ready videos in a pass, **do not flip state**; report `needsAttention` (count, channels) for an admin "Re-download / Locate" choice. Below the threshold requeue as today. Require two consecutive missing observations.

### PS-13 (medium, M) "Ready" is declared with no validation
- **Where:** DownloadService.swift:368-373, 401-408, 425-434; AppSettings.swift:20, 33 (format ladders end in `/best`).
- **Evidence:** the only check is `fileExists(outputPath)`. `extractDuration` returns 0 on any ffprobe failure and the video is still `.ready` (`isPlayable` = ready + non-empty path, Video.swift:36-38). When no avc1+m4a pair exists the ladder falls to `best[ext=mp4]/best`. With `-o …mp4` and no merge, yt-dlp keeps the literal template name, so a webm/VP9 file named `.mp4` can be marked ready and fail in AVPlayer (*knowledge*; verify on a Mac). Likewise `bestvideo[vcodec^=avc1]+bestaudio` can select Opus audio in an MP4 (*knowledge*).
- **Fix:** capture the final path with `--print after_move:filepath` (README), parse `ffprobe -show_streams -of json`, and require duration > 1 s, a video stream, and codecs in an AVFoundation-safe set (h264/hevc + aac/mp3/ac3). On failure retry once with a conservative selector (`best[ext=mp4]` / `--remux-video mp4`), else classify `permanent: unsupported format`.

### PS-14 (low-medium, S) Extra yt-dlp spawn per download (title) and a source of drift
DownloadService.swift:283, 521-537. Sync already provides the title (ChannelSyncService.swift:45-46), so for synced videos the title fetch is a redundant extraction against YouTube, doubling request count (more 429s) and possibly changing the slug (PS-07). Fetch only when the title is the `"Video <id>"` placeholder (LocalTubeBridge.swift:632).

### PS-15 (medium-low, M) Fire-and-forget persistence: no ordering guarantee, silent failure, silent 0-row updates
LibraryStore.swift:578-586, 648-654; DatabaseService.swift:409, 438. `persist` logs and swallows errors; `updateVideo`/`updateResumePosition` never check `sqlite3_changes`/step result. A failed `insertVideo` leaves a video that exists only in memory: every later update is a silent no-op and the file becomes an orphan after relaunch. Fix: a single `AsyncStream<PersistOp>` consumer (FIFO), `changes()==0` ⇒ log + fall back to `INSERT OR REPLACE`, and surface a persistent "library save failed" banner after repeated failures.

### PS-16 (low-medium, S) Migration runner hazards for migration 10
DatabaseMigrations.swift:23-61, 78-85, 258-260, 283-285: `setUserVersion` ignores the exec result; migrations 7 and 9 run `ALTER TABLE` outside their `BEGIN/COMMIT`. If the app is killed between two ALTERs, the next launch re-runs the migration and hits "duplicate column" → `DatabaseError.execFailed` → blocking "database error" screen. Migration 10 must be one transaction including `PRAGMA user_version`, with `try` on every statement, and a unit test that opens a v9 fixture, migrates, and re-opens. Do **not** add a unique index on `(channel_id, youtube_video_id)` without a dedupe step in the same transaction: existing databases may already contain duplicates and the `CREATE UNIQUE INDEX` would fail and brick launch. Enforce uniqueness in `LibraryStore.addVideo` instead.

### PS-17 (medium, S) `forceTerminate` signals only the direct child; its SIGKILL fallback never fires at exit
ShellRunner.swift:249-258; AppDelegate.swift:180-186. yt-dlp's ffmpeg merge/convert child is not signalled, so during a pause (or after a quit) ffmpeg keeps burning CPU and disk (*knowledge*). That violates "nothing downloading/processing while watching" and leaves `.temp.mp4` files that verify counts as orphans (LibraryMaintenanceService.swift:494, since `.temp.mp4` is not `.part`). The 3 s `asyncAfter` SIGKILL is lost when the app exits right after `applicationWillTerminate`. Fix: collect the descendants (`proc_listchildpids`, *knowledge*) before signalling, SIGTERM the tree, SIGKILL survivors after 3 s using a blocking wait at quit, and clean `*.temp.*`/`*.part*` for the item's id suffix on suspend-for-delete.

### PS-18 (low, S) Sync does not skip live/upcoming items and does not de-dupe ids within a listing
ChannelSyncService.swift:27-28 (comment says NA-duration items are skipped) vs :36-56 (nothing is skipped); AppState.swift:472-489 (`existingSet` not updated in-loop). Live/premiere entries get queued and fail every night until classified `scheduled`/`permanent`. Duplicate ids in one listing create duplicate rows and double downloads. Fix: skip `duration == nil` entries unless the listing says it is a replay; insert ids into `existingSet` while looping.

### PS-19 (low-medium, S) Library reconnect re-runs the full launch pipeline
AppDelegate.swift:145-161 → :101-120. Every reconnect (flaky USB enclosure) runs `verify` + `resumePending` + a full sync of all channels + retry of all `.error` videos. With R3 the error retry becomes eligibility-based; still debounce reconnect handling (30 s) and skip the full sync if the last sync was < 1 h ago.

### PS-20 (low, S) Dead SwiftUI editor still contains unbounded enqueue and non-unique folder names
NewChannelFlow.swift:509, 522 (`slugified()` without `uniqueFolderName`; the L2 fix lives only in the bridge, LocalTubeBridge.swift:551), :527-537 (`Task` enqueue per URL, sortOrder unset). Unreachable at runtime (`ContentRootView` unreferenced; `NewChannelFlow` only used by `EditorRootView`). Delete the SwiftUI views or fix them; do not let anyone wire them back in unfixed.

### PS-21 (low-medium, S) Late progress events can show a stopped video as "downloading"
WebUI store.ts:145, 180 force `downloadState: 'downloading'`; DownloadService.swift:337-350 may still run progress hops after the item ended (lastProgressTime re-inserted at :344). Guard in both places (Q4).

### PS-22 (medium, S) No free-disk preflight
`attributesOfFileSystem` is used only for relocation analysis (LibraryMaintenanceService.swift:543-546). ENOSPC mid-download fails 4 videos at once, each retried each sync. Fix: gate input `lowDisk` (default hold < 10 GB free, resume at > 12 GB) and classify "No space left on device" as environmental.

### PS-23 (low, S) Interrupted-download heal zeroes progress
LibraryStore.swift:414-417 and DownloadService.swift:111, 129: the `.part` remains but the UI shows 0 %. Keep progress.

---

## 7. Recommendations (exact targets)

### P0 — required for the owner's requirements

**R1. Gate + suspend/resume in the queue (PS-01, PS-04; Q3/Q4).**
- New `Sources/LocalTube/Services/DownloadGate.swift` (Foundation-only): `DownloadWindow`, `DownloadHold`, `DownloadGateInputs`, `DownloadGate.holds` (prototype ready). A thin `DownloadGateController` (main actor) owns inputs and timers.
- `DownloadService`: `holds` property; early return in `processNext()` at the top (before :185); `suspendActive(reason:)`, `resumeIfOpen()`; `cancel` becomes the user verb; `cancelAll()` callers (AppDelegate.swift:184, LibraryMaintenanceService.swift:611) switch to `suspendAll(reason:)`. `DownloadQueueItem` gains `stopRequest`, `task: Task<Void,Never>?`. Add `DownloadQueueState` unchanged; internal only.
- Wiring owners: AppDelegate (start gate before `startLibraryServices`, i.e. before AppDelegate.swift:111), player overlay (playback token), `LocalTubeBridge` (`handlePlayVideo`/`stopPlayer`), `AppSettings` (schedule, `downloadsPausedByUser`).

**R2. Cancellation checkpoints (PS-01).** In `downloadVideo` (DownloadService.swift:268-366): `try checkStop(item)` before `fetchVideoTitle`, after it, before `createDirectory`, before `ShellRunner.stream`; right after `item.activeProcess = process` (:365) re-check and terminate. `checkStop` throws `DownloadStopped(reason)`; the catch at :229 maps it to suspend/cancel/delete handling. Re-run file deletion for deleted videos when their Task ends.

**R3. Failure taxonomy, retry policy, breaker, migration 10 (PS-03; Q1).**
- New core files: `DownloadFailure.swift` (classifier, `RetryPolicy`, `DownloadCircuitBreaker`) — start from the prototype.
- `DatabaseMigrations.swift`: `latestVersion = 10`, `migration10DownloadRetryState` (SQL in Q1) in one transaction (PS-16). `DatabaseService`: columns in insert/update/fetch/`videoFromStatement`; new column-scoped methods (R5). `Video`: `attemptCount`, `nextAttemptAt`, `downloadErrorKind`.
- `DownloadService.processNext` catch (:229-243): classify, update counters, compute `nextAttemptAt`, feed the breaker, never retry in-process.
- `AppState.requeueMissingAndFailed` (:543-546) → `downloadService.requeueEligible(channelId:now:)`, also called when the window opens. `retryFailedDownloads` (manual) resets counters and requeues only non-`cancelled`... manual Retry on an individual card always works.

**R4. Orphan reaper + PID registry (PS-02, PS-17).**
- New `Services/ProcessRegistry.swift`: record `{pid, startTime, executableName, outputPath}` to `Application Support/LocalTube/active-downloads.json` before `process.run()` returns control; remove on exit. Pure `OrphanDecision.shouldKill(record, liveProcessInfo)` is unit-testable; the live lookup (`proc_pidinfo`/`sysctl`) lives behind a protocol in an AppKit-side file.
- AppDelegate: reap **before** `resumePendingDownloads` (before AppDelegate.swift:115 and before `verify`). `ShellRunner.forceTerminate` signals the descendant tree.

**R5. Column-scoped, ordered, retried persistence (PS-05/06/07/15; Q2).**
- `DatabaseService`: `markDownloadStarted(id:reservedPath:title:)`, `markQueued(id:keepProgress:)`, `finalizeDownload(id:path:thumb:duration:thumbVersion:)`, `markFailed(id:kind:message:attempt:next:)`, each asserting `sqlite3_changes() == 1`; batched `insertVideos`.
- `LibraryStore`: replace `updateVideoAndPersist` Task-per-write (:578-586) for download transitions with an ordered `DownloadPersistence` actor/`AsyncStream`; the success path awaits `finalizeDownload` with 3 retries (1/2/4 s) before it concedes.
- `downloadVideo`: persist the reserved path with the `.downloading` row; stop doing full-row writes from `updatedVideo`.

**R6. Bounded sync and bulk enqueue (PS-08, PS-09, PS-18; Q5).**
- `ChannelSyncService.fetchVideoList(youtubeChannelId:limit:)` with `--playlist-end`; `AppState.syncChannel` bulk path; `DownloadService.enqueue(videos:channel:)`; backlog table for P1.

### P1 — hardening

**R7. Environment monitors (PS-10, PS-11, PS-19, PS-22).** `Services/DownloadEnvironment.swift` (AppKit side): mount/unmount, wake, clock/timezone, power activity, free space (30 s while work is pending). Feeds `DownloadGateController`.

**R8. Verify guard (PS-12).** `LibraryMaintenanceService.verify` at :263-292: threshold + `needsAttention` result field, bridge payload `lastScan.needsAttention`, admin confirm path via the existing `verifyLibrary` UI.

**R9. Post-download validation (PS-13, PS-14).** `DownloadValidator` (pure ffprobe-JSON parser, tested in `linux-tests`) and `--print after_move:filepath`; fetch the title only for placeholder titles.

**R10. Bridge/WebUI contract (Q4 UI, PS-21, PS-09).** Add `downloads` object and `downloadGateChanged` / `videoUpdated` events in `BridgeEventEmitter` + `types.ts`; fix `store.ts:145,180`; `cancelDownload`, `pauseDownloads`/`resumeDownloads` (admin-only) in `BridgeMessage.swift`.

### P2

**R11. Tests in `Scripts/linux-tests/`:** classifier table, `RetryPolicy` (including legacy NULL rows), breaker, `DownloadWindow` (23:00 in, 04:00 out, midnight in, DST spring/fall, timezone change), `DownloadGate` (priority/ordering, fail-closed), migration 10 (v9 fixture → v10, idempotent re-open, killed mid-migration), `OrphanDecision`, and a `DownloadService` fake-runner test for suspend-then-resume (item keeps its slot, no double launch, progress kept) using an injected `ProcessLauncher` protocol.
**R12. Remove or fix the dead SwiftUI editor views (PS-20).** Keep progress on heal (PS-23).

---

## 8. Checked and clean

- `processNext` re-entrancy: atomic on the main actor (no suspension in body or loop). Slot count is incremented before the Task is created (DownloadService.swift:206-207); decremented at :246 on every path I traced (success, throw before process, launch failure, stall, cancel).
- `ShellRunner.stream` always calls `onCompletion` exactly once: `CompletionGate` + 15 s grandchild safety net (ShellRunner.swift:172-226) and launch-failure branches (:208-226); watchdog cancelled at completion (:173).
- Cancelling a `.waiting` item: never started (`processNext` picks `.waiting` only, :196) and the stale item is trimmed later.
- A video deleted mid-download is not re-inserted into memory or the DB (:219-228); `deleteFiles` removes `.part`, `.f137.mp4.part`, `.ytdl` fragments by `-<uuid8>` suffix (LibraryMaintenanceService.swift:779-785).
- `enqueue` de-dups only against live items; `retryDownload` clears the stale item (September P2 verified, :56-59, :126).
- `resumePendingDownloads` + `verify`'s requeue overlap is safe (live-item de-dup at :59).
- `healInterruptedDownloads` re-queues rather than errors (September P1 verified, LibraryStore.swift:410-427) and persists in one transaction.
- `DatabaseService` is an actor and every method is synchronous, so multi-statement transactions (`updateVideosBatched`, `rewritePathPrefix`) cannot interleave (DatabaseService.swift:179-229).
- Pre-migration backup exists (DatabaseService.swift:36-45); WAL + FK on; `busy_timeout` 5 s.
- Unknown `download_state` raw values degrade to `.queued` (DatabaseService.swift:951), so rollback after adding new columns is safe.
- Relocation: `cancelAll()` → backup → move → `reloadFromDatabase` → `resumePendingDownloads` is ordered correctly (LibraryMaintenanceService.swift:611-670); a small window remains where a terminated yt-dlp is still dying while folders are moved (covered by R4/R2 once stops wait for process exit).
- `Video.bridgePayload`/`AppSettings.bridgePayload` carry nothing secret; PIN lockout is out of scope here.
- No unique index on `(channel_id, youtube_video_id)`, deliberately recommended against without dedupe (PS-16).
