# Pipeline-files audit: download file management, yt-dlp invocation and integrity

Role: pipeline-files. Repo: /home/user/LocalTube, branch claude/lucid-wozniak-aak0lk (HEAD 9e425b6). Date: 2026-12-18.
No repo files were modified. Scratch and evidence: /tmp/claude-0/s/447827868092/scratchpad/research/ytdlp (yt-dlp experiments) and /slug (slugified experiment).

## 1. Summary

The pipeline is better than the Sept-2026 baseline (resume on relaunch, persisted state, inactivity watchdog, pipe draining). The code does not yet meet "nothing downloads while a video is watched" or "airtight, we never lose a video". Three problems are the most important, and I reproduced each against a real yt-dlp 2026.12.12 and ffmpeg/ffprobe, not just by reading:

1. **Pause is leaky.** `cancel()` only stops a download once `item.activeProcess` exists. The first thing `downloadVideo` does is an un-cancellable `fetchVideoTitle` (up to 90 s). A pause during that window is ignored and yt-dlp is spawned afterwards. A quick pause then resume also creates two concurrent tasks for the same video and the same `.part` file (F1). Every other yt-dlp, ffmpeg and ffprobe call (sync, banner, thumbnail refresh, title fetch) is outside the queue and cannot be paused at all (F6).
2. **Killing yt-dlp does not kill its ffmpeg.** `forceTerminate` signals only the leader PID with SIGTERM. Reproduced: SIGTERM to yt-dlp during a merge leaves ffmpeg running, reparented to PID 1, still writing `.temp.mp4`. SIGINT cleans up correctly. The SIGKILL fallback can never run at app quit. The AUDIT claim P12 is only half true (F2).
3. **`ready` means nothing.** After exit 0 the code checks only `fileExists`. ffprobe failure becomes duration 0 and the video is marked ready. I reproduced a WebM-in-`.mp4` file (yt-dlp exit 0, correct name, unplayable by AVPlayer), a header-complete truncated mp4, and a 0-byte `.mp4` left by a failed post-processor (F3).

Q1 is confirmed: the output filename depends on a title re-fetched every attempt, and `localFilePath` is not persisted until completion. If the title differs between attempts, yt-dlp starts again from 0 and the old `.part` is orphaned (verified, F4). Pause/resume every night makes this hit far more often than before, so a stable name is a hard prerequisite for the scheduler design.

Also found: no disk-space preflight and no handling of environmental failures (F7); every `.error` video is retried after every sync with no permanent/transient classification (F8); no yt-dlp version or JS-runtime awareness, and `--no-warnings` hides the staleness warnings (F9); `verify()` can mass-requeue the whole library when a volume is empty or wrong (F10); the relocation merge branch can delete a good source file when a truncated destination copy exists (F11); the completion write clobbers concurrent edits (F12).

## 2. Method

- Read in full: DownloadService, ShellRunner, ThumbnailService, StringExtensions, LibraryPaths, LibraryMaintenanceService, DependencyService, ChannelBannerService, Channel.swift, AppSettings.swift (DownloadQuality), DownloadQueueItem, ChannelSyncService. Read the relevant parts of AppState, LibraryStore, DatabaseService (updateVideo, rewritePathPrefix), LocalTubeBridge (verify/resume call sites), AppDelegate (terminate), AddVideosView and the bridge add-URLs path (placeholder titles).
- Read AUDIT_2026-09.md first and checked H1/H2/P9/P12 against ShellRunner (section 7).
- Installed yt-dlp 2026.12.12 via pip into the scratchpad, plus the system ffmpeg/ffprobe. Used `--load-info-json` with local HTTP servers (one throttled, with Range support) to test download and post-process behaviour offline. Compiled the real `slugified()` body with the Linux Swift toolchain (/opt/swift/usr/bin/swiftc) on 28 inputs. The Linux ICU `.toLatin` result may differ slightly from macOS Foundation; the structural findings do not depend on it.
- Not possible here: running the app, AVPlayer behaviour (marked "needs Mac check" where it matters), and macOS-specific Process QoS.
- Web sources are cited in section 3. Anything marked "knowledge" is from memory and was not re-verified.

## 3. Best practices (with sources)

1. **Learn the real output path from yt-dlp instead of predicting it.** Use `--print after_move:filepath` and a template ending in `.%(ext)s`. Verified: prints the final path after merge and move. Note `--print` implies quiet, so progress needs `--progress`. Source: yt-dlp README, "Output template" and "--print" (https://github.com/yt-dlp/yt-dlp#readme), plus local `--help` of 2026.12.12 and my tests.
2. **Keep partial and intermediate files out of the library folder.** `-P home:<dir> -P temp:<dir>` keeps `.part`, `.fNNN` fragments and merge temps in a separate directory on the same volume, so the final move is a rename. Verified `-P` home/temp parsing. Source: yt-dlp README "Filesystem options".
3. **A stable filename is what makes resume work.** yt-dlp resumes a `.part` only when the output name is identical (verified: "Resuming download at byte 848487" with the same path; a different slug created a second `.part` from 0). `--continue` is already the default. Source: local `--help`, my test.
4. **Validate media after download.** Container sniff with ffprobe (`format_name` contains `mp4`), duration > 0 and close to the expected value, a video stream present (except audio-only mode), and a short tail decode to catch truncation. Source: knowledge, supported by my experiments (section 5, F3).
5. **Be gentle with YouTube.** yt-dlp's own wiki gives default limits of about 300 videos/hour for guests and recommends 5-10 s between downloads (the `-t sleep` preset = `--sleep-requests 0.75 --sleep-interval 10 --max-sleep-interval 20`). One concurrent download is appropriate for an overnight job on a household connection. Source: https://github.com/yt-dlp/yt-dlp/wiki/Extractors and `--help`.
6. **HTTP 429/403 means IP-level blocking.** Stop retrying, back off, and tell the admin. Source: https://github.com/yt-dlp/yt-dlp/wiki/FAQ.
7. **YouTube extraction now needs an external JS runtime (Deno by default, min 2.3.0) plus yt-dlp-ejs.** Missing runtime means missing formats or failures. Source: https://github.com/yt-dlp/yt-dlp/wiki/EJS and https://github.com/yt-dlp/yt-dlp/issues/15012. Homebrew's `yt-dlp` formula lists `deno` as a dependency (checked https://formulae.brew.sh/api/formula/yt-dlp.json, stable 2026.12.12), so the brew install path is covered; pipx or standalone installs are not.
8. **APFS names.** APFS is normalization-preserving and (since High Sierra) normalization-insensitive, so NFC and NFD names refer to the same file. The documented length limit is unclear (255 UTF-8 characters per Wikipedia and ownCloud; Apple forum thread says NAME_MAX is wrong for APFS and no official figure). Be conservative and treat 255 bytes as the limit. Sources: https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/APFS_Guide/FAQ/FAQ.html and https://developer.apple.com/forums/thread/726970.
9. **Background work on macOS.** Background QoS and `taskpolicy -b` confine work to efficiency cores and throttle disk I/O (IOPOL_THROTTLE); useful for metadata and thumbnail jobs. Sources: https://git.saurik.com/apple/system_cmds.git/blob_plain/HEAD:/taskpolicy.tproj/taskpolicy.8, https://eclecticlight.co/2026/03/28/explainer-i-o-throttling/. Process-group management is POSIX knowledge, verified by experiment.
10. **Free-space checks.** Use `volumeAvailableCapacityForImportantUsageKey` (accounts for purgeable space on APFS). Source: knowledge (Apple URLResourceKey docs, not fetched).
11. **Post-processing failure leaves junk.** Verified: failed `--remux-video` left a 0-byte final `.mp4` and exit 1. Cleanup of the final name before retry is required.

## 4. Answers to the specific questions

### Q1. Filename stability (confirmed; see F4)
- Path is computed at DownloadService.swift:296-306 as `<slug(updatedVideo.title)>-<uuid8>.mp4`, unless `video.localFilePath` is non-empty and under `videosDir` (299-301).
- `localFilePath` is NOT persisted before completion. Line 278 persists `updatedVideo` whose `localFilePath` is whatever the video already had (empty for first-time downloads). The only assignment is line 401, after success. Grep confirms no other writer except `verify()` healing and the DB read.
- The title is re-fetched every attempt (283) and written back whenever it differs (284-288). So the path changes when: (a) attempt 1's `fetchVideoTitle` failed (offline, 90 s timeout, 429) and used the `Video <id>` placeholder while the download still progressed, and attempt 2 gets the real title (placeholder is how every manually added video starts: AddVideosView.swift:229, LocalTubeBridge.swift:632, NewChannelFlow.swift:532); (b) the creator edits the title between attempts (likely for new uploads, and the nightly pause/resume widens the gap to days); (c) anything else changes `video.title`.
- Reproduced: SIGTERM mid-download of `Video-abc-1234abcd.mp4` left `.part` (848,487 bytes). Re-running with `Real-Title-1234abcd.mp4` started a second `.part` at 0. Re-running with the original path printed "Resuming download at byte 848487".
- Consequences: whole download restarts; old `.part`, `.fNNN.*`, `.webp` remain until a human deletes them (verify only counts them); `deleteFiles` does clean them via the id suffix match.
- Cases where the path IS stable: `localFilePath` already set (re-queued missing video), and the title fetched on attempt 1 was persisted (287) so attempt 2 reads it back.
- **Proposed scheme:** `<youtubeId>-<uuid8>.<ext>` (ids validated against `^[A-Za-z0-9_-]{11}$`), with the display title kept only in the DB. Compute once, persist `localFilePath` (planned path) in the "download start" write and never recompute while state != ready. Keep `-<uuid8>` as the suffix so `verify()` healing (`base.hasSuffix("-" + uuid8)`, LibraryMaintenanceService.swift:417-426) and `deleteFiles` (`base.contains(suffix)`, 783) keep working unchanged. Existing videos keep their old names (do not rename on disk). One-time adoption of in-flight `.part` files created under the old scheme: before choosing the path, glob `videosDir` for `*-<uuid8>.mp4.part` / `*-<uuid8>.mp4` and reuse that base.
- Fallback if you prefer readable names: freeze the slug on first attempt by persisting `localFilePath` immediately; do not re-derive from the title afterwards.

### Q2. Slug safety (F15)
Test run of the real `slugified()` (28 inputs; ICU on Linux). Results:
| Input | Slug | Note |
|---|---|---|
| `🎵🎶🎵` | `channel` | emoji-only falls back to the word "channel" (written for folders; wrong for videos, harmless because of uuid8) |
| `..`, `...`, `///`, `"  "` | `channel` | safe |
| `Café` NFC and NFD | `cafe` both | NFC/NFD equal, good |
| `日本語のタイトル かな` | `ri-ben-yunotaitoru-kana` | transliterated |
| `مرحبا بالعالم` | `mrhba-balʿalm` | non-ASCII modifier letter `ʿ` survives (CharacterSet.alphanumerics includes it) |
| `Ⅻ roman ① circled ½ ²` | `ⅻ-roman-numeral-①-circled-½-fraction-²` | 44 bytes for 38 chars: non-ASCII survives |
| 200x `あ` | 50x `a` | length cap 50 chars; can end mid-word or on `-` |
| `Title 1`, `Title #1`, `Title: 1`, `Title / 1` | all `title-1` | collisions by design; uuid8 prevents file collisions |
| `a/b\c:d*e?f"g<h>i\|j` | `a-b-c-d-e-f-g-h-i-j` | all reserved characters replaced |
Byte budget: worst case 50 chars x 4 bytes = 200 + `-xxxxxxxx` (9) + `.mp4` (4) = 213; yt-dlp extras (`.f137.mp4.part` +14, `.info.json`) stay under 255. Max cap is fine. Lowercasing destroys YouTube-id case in the placeholder slug (cosmetic). The fixed-length id-based scheme removes all of this. Concrete tests for Scripts/linux-tests: the 28 inputs above (plus NUL, 300 emoji, a 1000-char title, leading dash) asserting: non-empty, no `/` or NUL, `utf8.count <= 60`, idempotent, NFC == NFD, never `.` or `..`.

### Q3. Integrity (F3)
After exit 0 the code does: `fileExists(outputPath)` (368) then `extractDuration` (373). `extractDuration` uses `try?`; ffprobe non-zero exit throws in `ShellRunner.run`, result 0, and the video is marked `.ready` with `durationSeconds = 0`. Reproduced with ffprobe: truncated mp4 / 0-byte / random bytes -> "moov atom not found", non-zero exit -> duration 0 -> accepted. A WebM written to `x.mp4` by yt-dlp (single-format fallback `best`) -> yt-dlp exit 0, file exists, `format_name=matroska,webm`, duration 3.0 -> accepted. A truncated mp4 with moov at the front (`+faststart`) reports the full duration, so duration alone does not prove completeness.
**Validation step (new pure type `MediaValidator`, ffprobe JSON plus one ffmpeg call):**
1. regular file, size >= 64 KB (and, when `filesize_approx` is known, >= 50% of it);
2. `ffprobe -v error -print_format json -show_entries format=format_name,duration,size:stream=codec_type,codec_name <file>` parses;
3. `format_name` contains `mp4` (reject matroska/webm);
4. `duration` finite and > 1 s, and within max(3 s, 2%) of the expected duration (sync gives `ChannelSyncEntry.durationSeconds`, `before_dl` print gives `%(duration)s`);
5. a video stream exists (unless quality is `.audio`); no audio stream is a warning, not a failure;
6. tail decode: `ffmpeg -v error -sseof -3 -i <file> -f null -`; fail if stderr is non-empty (tested: clean file prints nothing, truncated file prints "partial file" and decoder errors; the exit code is 0 both times, so check stderr). Takes about 0.07 s.
**On failure:** delete the final file (yt-dlp already considers it complete; a `.part` no longer exists), also delete any 0-byte file at the final name before a retry, mark `.error` with "Downloaded file failed validation: <reason>", count the failure (see F8), and never persist `.ready`. Keep `.part` and fragments only for transient errors (network, stall, pause, quit). Also persist duration from the probe, and re-run the same validation lightly (size + ffprobe) in `verify()` for videos not yet validated.

### Q4. yt-dlp flags (current args: DownloadService.swift:320-332)
Verified against `yt-dlp --help` 2026.12.12:
- Already default and fine: `--retries 10`, `--fragment-retries 10`, `--extractor-retries 3`, `--file-access-retries 3`, `--concurrent-fragments 1`, `--continue`, `--no-mtime` (default; no need to pass), `--no-overwrites` is NOT default and is not needed.
- Worth adding: `--ignore-config` (a user's ~/.config/yt-dlp/config could change `-o`, format or output behaviour); `--socket-timeout 30`; `--retry-sleep exp=1:30`; `--sleep-requests 1 --sleep-interval 5 --max-sleep-interval 15` (nightly only); optional `--limit-rate` driven by a setting; `--print "before_dl:LTMETA\t%(id)s\t%(title)s\t%(duration)s\t%(filesize_approx)s"` and `--print after_move:filepath` (replaces the separate `fetchVideoTitle` process, halves YouTube extraction requests); `--progress --newline` (required because `--print` implies quiet; without it the progress lines the UI and the 10-minute watchdog depend on disappear: verified); preferably `--progress-template "download:LTP|%(info.format_id)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s"` (tested, gives per-stream bytes so overall progress can be made monotonic; the current percent parse goes 0->100 twice for video+audio streams: F14); `--remux-video mp4` (verified: VP9/Opus webm remuxes to a valid mp4; VP8/Vorbis fails loudly with exit 1, which is better than a misnamed file, but leaves a 0-byte final file, so pre-clean); `-P home:<videosDir> -P temp:<channelFolder>/.partial` (same volume) and `-o "<ytid>-<uuid8>.%(ext)s"` (no `%` issues, no absolute path in the template).
- `--write-info-json`: works (tested, `-P home`), but 1.7 KB for a toy and typically hundreds of KB for real videos, contains signed URLs and "may contain personal information" per `--help`. Prefer an app-written compact sidecar: `--print-to-file 'after_move:%(.{id,title,duration,upload_date,channel_id,uploader})j' <path>` (tested: `%(.{id,title,...})j` yields compact JSON) or write it in Swift after validation. Needed for the TODO.md "import unreferenced files" item.
- Drop `--no-warnings` on the download call; capture WARNING lines into AppLogger (hides the JS-runtime / nsig / format warnings that predict failure).
- `--write-thumbnail --convert-thumbnails jpg` is fine. Optionally route thumbnails directly to the thumbnails folder with `-P thumbnail:<thumbsDir> -o "thumbnail:<videoUUID>.%(ext)s"` (not tested; needs Mac check). That removes the move/rename step and the failure-path `.webp` leftovers in the videos folder.
- `--windows-filenames`, `--trim-filenames`, `--restrict-filenames`: unnecessary once the filename is app-generated.
- `--user-agent`, cookies: only if the admin hits the bot check (F8); `--cookies-from-browser` is a Settings feature, not a default.
- Format strings (AppSettings.swift:19-35): the trailing `/best` (and `bestaudio` fallback for the audio preset) can select a non-MP4 container; with `-o x.mp4` yt-dlp then writes WebM bytes into an `.mp4` name (reproduced). `--remux-video mp4` plus validation closes this. `.audio` mode produces an mp4-named m4a with no video stream; the validator must know the mode.

### Q5. Process hygiene (F2, F6, F13)
- `forceTerminate` (ShellRunner.swift:249-258): `process.terminate()` (SIGTERM, leader PID only), then `kill(pid, SIGKILL)` after 3 s on `DispatchQueue.global`. Foundation `Process` does not create a process group, so children share the app's group; `kill(-pgid)` would hit the app itself. There is no process-tree handling anywhere.
- Reproduced: during a yt-dlp ffmpeg merge, SIGTERM to the yt-dlp PID left ffmpeg (PPID 1) running and still growing `slug.temp.mp4`; the `.f137.mp4`/`.f140.m4a` fragments were intact. A relaunch would start a second ffmpeg onto the same `.temp.mp4`. SIGINT to yt-dlp killed ffmpeg cleanly (yt-dlp handles KeyboardInterrupt) and left `.part`/`.temp` files.
- At quit (AppDelegate.swift:180-185) `cancelAll()` sends SIGTERM and schedules the SIGKILL 3 s later; the app exits before it fires. yt-dlp (Python) dies on SIGTERM, ffmpeg survives (above).
- **Fix:** spawn yt-dlp and ffmpeg in their own process group via `posix_spawn` with a pgroup attribute (new `ProcessSpawner` wrapper, Foundation `Process` cannot do it), and terminate with `kill(-pgid, SIGINT)`, wait up to 5 s, `kill(-pgid, SIGTERM)`, wait 3 s, `kill(-pgid, SIGKILL)`. Fallback if posix_spawn is too invasive: collect descendants with `proc_listchildpids` (libproc, macOS) or `pgrep -P` recursively and signal them first. At quit return `.terminateLater` from `applicationShouldTerminate` and reply after the group is gone (bounded 4 s). Note: `Process.interrupt()` sends SIGINT. Group SIGTERM alone was not enough in my artificial 4K "placebo" encode (ffmpeg took > 10 s to exit), so escalate to SIGKILL.
- QoS: none set (`makeProcess` ShellRunner.swift:284-308 sets only environment). No `qualityOfService`, no nice, no taskpolicy. For the nightly window nobody watches, so CPU/disk priority is secondary; the real fix for lag is "no downloads while watching" (F1/F6). Still set `process.qualityOfService = .background` for yt-dlp, ffmpeg, ffprobe (knowledge: Foundation maps it to the spawn QoS class; verify on a Mac) and `process.standardInput = FileHandle.nullDevice` (currently inherits the app's stdin; harmless from Finder, risky from a terminal because ffmpeg reads stdin; also add `-nostdin` to ffmpeg calls).
- Concurrency: `maxConcurrent = 4` (DownloadService.swift:35). Use 1 for YouTube, at most 2 for the whole overnight job.

### Q6. Disk, volume, atomic moves, leftovers (F7, F16)
- Disk preflight: none. `systemFreeSize` is read only in `analyzeFolder` (LibraryMaintenanceService.swift:542-546). Add `DiskSpaceGuard.canStart(root:expectedBytes:)`: free (important-usage capacity) >= max(5 GB, 2 x expected bytes) before starting; re-check between videos; < 2 GB hard stop.
- ENOSPC or vanished volume mid-write: yt-dlp exits non-zero with `[Errno 28] No space left on device` / `Input/output error`; code marks that one video `.error` (DownloadService.swift:229-243), then `processNext` immediately starts the next item, which fails the same way. After the next sync `requeueMissingAndFailed` retries them all (AppState.swift:~520-545). The `isDirectory(rootFolder)` check runs only when a slot is filled (185-193) and `createDirectory(..., withIntermediateDirectories: true)` (293-294) could recreate a path whose mount point vanished (only if the parent is writable).
- Thumbnail move is not atomic: `removeItem(thumbnailPath)` then `moveItem` (383-384); a failure between loses the old thumbnail (use `FileManager.replaceItemAt`). The moved file may be a `.webp` under a `.jpg` name (candidates loop 380); WKWebView sniffs, so this works but the extension lies.
- `.part` cleanup: nothing deletes leftovers. `verify()` reports `partialFiles` and `orphanFiles` only (TODO.md says as much). Classification gaps: `.temp.mp4`, `.fNNN.mp4`, `.fNNN.m4a`, `.webp`, `.info.json` are counted as orphans, not partials, because `libraryPartialExtensions` is `part, ytdl, tmp` and the partial test is `name.contains(".part")` (LibraryMaintenanceService.swift:152, 485). With `-P temp:` this goes away for new downloads.
- **Cleanup policy:** (a) before each attempt delete any zero-byte or invalid final file; (b) on success remove all `<base>.*` siblings except the final file and sidecar; (c) on delete (already done); (d) in a nightly maintenance step delete partials older than 14 days that belong to no queued/downloading video; (e) with `-P temp:<channel>/.partial`, delete the whole directory content when no video of that channel is queued/downloading.

### Q7. yt-dlp staleness (F9)
- The app never reads the yt-dlp version, never updates it, never checks for a JS runtime. `grep` for `--version`, `-U`, `--update`, `brew upgrade` in Sources finds only `python3 --version`. Failures surface as the last three `ERROR:` lines (DownloadService.swift:546-565), e.g. "Requested format is not available" or "Sign in to confirm you're not a bot", with no suggestion to update.
- `--no-warnings` on every call hides the warning that predicts these failures (missing JS runtime, nsig/n-challenge failures).
- `DependencyService.installMissing` (DependencyService.swift:50-77) is brew-only: it no longer does curl|bash. TODO.md "C3" is stale and should be ticked. yt-dlp updates only if the user runs brew; Homebrew's formula tracks releases quickly (2026.12.12 at time of check).
- `checkPython3()` runs `/usr/bin/python3 --version`, which on a Mac without Command Line Tools shows the system "install developer tools" dialog (knowledge). Brew's yt-dlp bundles its own Python; python3 is not needed. Remove it from the gate (security/UX teammate).
- **Proposal:** new `ToolHealthService` (Foundation-only): read `yt-dlp --version` (date string `YYYY.MM.DD`), flag "old" at > 45 days (admin banner) and run the update during the window when idle; detect `deno`/`node` on PATH when yt-dlp is not the brew one; add `YtDlpFailureClassifier` (F8) with a `.toolOutdated` class (patterns: "Requested format is not available", "nsig extraction failed", "Unable to extract", "JavaScript runtime", HTTP 403 on all videos). After 3 consecutive `.toolOutdated` failures in a night: run `brew upgrade yt-dlp` (or `yt-dlp -U` for the standalone binary; `--update-to nightly` exists) once, then retry once; if it still fails, stop and show the admin a banner.

### Q8. Side effects on failure paths
- Title: written to DB at 287 even if the download later fails. Good, but a failed fetch leaves the placeholder forever if the download then succeeds without a successful title fetch (the sync listing title overwrites only on new-video creation).
- Thumbnail: yt-dlp writes `<base>.webp` before the video bytes (with `--write-thumbnail`); a failed or paused download leaves it in the videos folder; only a later success moves/removes it (389-393); with a changed path it is orphaned.
- Duration: set only on success; failure keeps 0.
- Zero-byte final file after failed post-processing (reproduced) stays at the final name; a later `verify()` would treat a 0-byte file as present (it checks only existence).
- `downloadProgress` reset to 0 on error (239) and on pause (111); the UI shows a restart even though yt-dlp will resume.
- Completion write uses the stale snapshot (F12).

## 5. Findings

Severity scale: critical = data loss or defeats the owner's core requirement; high = defeats a stated requirement or silently corrupts; medium = real but narrower or recoverable; low = hygiene.

**F1 (high) Pause cannot stop a download before the process exists, and pause/resume can spawn two yt-dlp for one video.**
Location: DownloadService.swift:206-251 (Task spawn), 274-288 (`fetchVideoTitle`, up to 90 s via 521-537), 293-294, 313-365 (spawn), 365 (`item.activeProcess = process`); 105-114 (`cancel`).
Evidence: `cancel()` calls `forceTerminate` only `if let process = item.activeProcess`, then sets `.cancelled`. Between `item.state = .active` (206) and line 365 there is no check of `item.state`, `Task.isCancelled`, or any cancellation handler, and the Task is not stored. After the title fetch returns, `downloadVideo` continues and spawns yt-dlp anyway. The `catch` block only sees the cancellation if the process fails. Second effect: `enqueue()` removes non-live items (58) and appends a new `.waiting` item, so cancel then enqueue (a viewer starting then stopping a video within seconds, or the scheduler flipping) yields the old Task still running its title fetch/spawn plus a new Task for the same video: two yt-dlp on one `.part`, and `activeDownloadCount` is decremented only when each Task finishes.
Fix: store the Task on the item (`item.task`); check `try Task.checkCancellation()` plus `item.state != .cancelled` after every await in `downloadVideo` (after title fetch, after mkdir, before spawn, after spawn assign); add a `runningVideoIds: Set<UUID>` single-flight guard in `processNext` (do not start a video whose previous Task has not fully finished); route `fetchVideoTitle` through the same cancellable machinery or delete it (Q4).

**F2 (high) `forceTerminate` kills only the leader; ffmpeg grandchildren are orphaned; quit-time SIGKILL is unreachable. AUDIT P12 is incomplete.**
Location: ShellRunner.swift:249-258; AppDelegate.swift:180-185; ShellRunner.swift:284-308 (no process group).
Evidence: reproduced with yt-dlp 2026.12.12: SIGTERM to the yt-dlp PID mid-merge, ffmpeg survives with PPID 1 and keeps writing `*.temp.mp4`; SIGINT to the same PID kills ffmpeg. The SIGKILL is scheduled via `DispatchQueue.global.asyncAfter(3 s)` and never runs when the app exits right after `applicationWillTerminate`.
Fix: process group + SIGINT -> SIGTERM -> SIGKILL escalation on the whole group; `.terminateLater` at quit. See Q5.

**F3 (high) No integrity validation: ffprobe failure, wrong container and truncated files become `ready`.**
Location: DownloadService.swift:368-373, 401-408, 425-434; AppSettings.swift:19-35 (`/best` fallbacks); LibraryMaintenanceService.swift:402-447 (verify checks existence only).
Evidence: reproduced three ways (Q3): WebM bytes in a `.mp4` name after yt-dlp exit 0; truncated and random-byte mp4 give ffprobe non-zero and duration 0; 0-byte `.mp4` left by failed `--remux-video`. All pass `fileExists`. The audio preset also produces an `.mp4` with no video stream.
Fix: `MediaValidator` (Q3), `--remux-video mp4`, `.%(ext)s` template and `after_move:filepath`, pre-attempt cleanup of zero-byte finals, validate in `verify()` (size > 0 and ffprobe parses) for videos not marked validated.

**F4 (medium) Output filename depends on a re-fetched title and `localFilePath` is not persisted until completion, so a changed title restarts the download and orphans the `.part`.**
Location: DownloadService.swift:278, 283-288, 296-306, 401.
Evidence: reproduced (Q1). Triggers: failed title fetch on attempt 1, creator title edits, nightly pause/resume. `verify()` id-suffix healing (417-426) only covers finished files and picks `names.first` (non-deterministic if two matches).
Fix: id-based stable naming, persist planned `localFilePath` at "download start", adopt existing `*-<uuid8>.mp4.part` by glob; make the healing choose the largest/newest match deterministically.

**F5 (medium) Separate title fetch: one extra yt-dlp process (up to 90 s, un-cancellable, extra YouTube extraction request) per attempt, and the placeholder title can become permanent.**
Location: DownloadService.swift:521-537, 283-288.
Fix: obtain title/duration from `--print before_dl:` in the download call itself; update title only when it was a placeholder (`title.hasPrefix("Video ")` and equals `"Video " + youtubeVideoId`).

**F6 (medium) Non-queue yt-dlp/ffmpeg/ffprobe processes are ungoverned, and `ShellRunner.run` ignores Swift task cancellation.**
Location: ChannelSyncService.swift:29-34 (timeout 180), ChannelBannerService.swift:33, DownloadService.swift:474-517 (`refreshThumbnails`: serial, 30 s each, per video), ChannelResolverService.swift:18, 87; ThumbnailService.swift:15-22 (timeout 120); ShellRunner.run (49-142) has no `withTaskCancellationHandler`.
Evidence: a pause that only cancels `downloadQueue` items leaves sync listing, banner fetch, thumbnail refresh and title fetch running for up to 180 s each, all touching YouTube. `thumbnailRegenTask.cancel()` (LibraryMaintenanceService.swift:308) cannot stop an ffmpeg already running.
Fix: `ProcessRegistry` inside ShellRunner (category `.network` / `.local`), `terminateAll(category:)`, and `withTaskCancellationHandler { forceTerminate }` in `run`. The scheduler's "stop network work" calls that; gate `fetch*`, sync, banner, refresh through `NetworkGate.canUseNetwork`.

**F7 (medium) No disk-space preflight; ENOSPC / vanished volume treated as per-video failure.**
Location: DownloadService.swift:179-250, 229-243, 293-294; AppState.swift:~520-545.
Fix: `DiskSpaceGuard`; classify as `.environment` failure: do not mark the video `.error`, keep `.queued`, trip the gate (pause everything) and surface an admin alert.

**F8 (medium) No failure classification or backoff: every `.error` video is retried after every sync, and bot-check/403/429 are hammered.**
Location: AppState.swift `requeueMissingAndFailed` (loop over `.error`, ~line 540); DownloadService.swift:546-565 (collector keeps text only).
Evidence: a deleted/private video is retried forever (each retry = title fetch + full yt-dlp extraction). A "Sign in to confirm you're not a bot" or 429 state fails every video with 4 concurrent processes.
Fix: `YtDlpFailureClassifier` (pure) returning `.permanent` ("Video unavailable", "Private video", "removed", "copyright", "members-only", "not available in your country"), `.transient` (network, timeout, 5xx), `.rateLimited` (429/403/bot check), `.environment` (ENOSPC, EIO, EROFS), `.toolOutdated`. Persist `failureClass` and `attempts`; retry policy: permanent never auto-retried, transient exponential backoff capped at 5 attempts, rateLimited trips a night-wide circuit breaker (stop the run, resume next window), `.environment` pauses all.

**F9 (medium) yt-dlp staleness is invisible: no version/JS-runtime check, warnings suppressed, python3 gate unnecessary.**
Location: DownloadService.swift:331 (`--no-warnings`), DependencyService.swift:22-134, :82 (`/usr/bin/python3`).
Fix: `ToolHealthService` (Q7).

**F10 (medium) `verify()` can mass-requeue the whole library, and treats any non-empty file as ready.**
Location: LibraryMaintenanceService.swift:263-292, 402-447.
Evidence: if the root exists but is empty or a different volume is mounted at the same path, every ready video lands in `scan.missing` and is re-queued and downloaded again (hundreds of GB). The R2 guard (AUDIT) only handles an unreachable folder. 0-byte or truncated files pass.
Fix: sentinel file `<root>/.localtube-library-id` (UUID also stored in settings); refuse to requeue when the sentinel is missing; and a circuit breaker: if missing > max(5, 25% of ready), do not requeue, report "library looks empty or wrong volume" to the admin.

**F11 (medium, plausible) Relocation merge branch deletes the source when any file exists at the destination.**
Location: LibraryMaintenanceService.swift:712-715.
Evidence: `if fm.fileExists(atPath: to) { try? fm.removeItem(atPath: from) }`. After an interrupted cross-volume `moveItem` (quit mid-copy, disk full), `dst` exists with truncated files; the next Move run takes the merge path (700-723) and deletes the good source copies, keeping the truncated ones. I could not test cross-volume `FileManager.moveItem` failure semantics here (needs Mac check), but the delete-on-exists logic is unconditional.
Fix: delete the source only when size and mtime match (or a quick hash of first/last MB); otherwise move the source aside to `<name>.dup` and report.

**F12 (low-medium) Completion write overwrites concurrent edits with a stale snapshot.**
Location: DownloadService.swift:211-222 (`updatedVideo` from the start-of-download copy, written with `appState.updateVideo` and `DatabaseService.updateVideo`, which writes title, sort_order, resume position and all fields: DatabaseService.swift:382-407).
Evidence: an admin reorder, or a viewer's resume position change, during a long download is overwritten at completion.
Fix: at completion re-read the current video and apply only download fields (`localFilePath`, `thumbnailPath`, `thumbnailVersion`, `durationSeconds`, `downloadState`, `downloadProgress`, `downloadError`, `downloadedAt`); add a targeted `DatabaseService.updateVideoDownloadResult(...)`.

**F13 (low) Resource usage defaults are not gentle.**
Location: DownloadService.swift:35 (`maxConcurrent = 4`), ShellRunner.swift:284-308.
Fix: 1 concurrent (settings-driven, max 2), `--sleep-*` and optional `--limit-rate`, `qualityOfService = .background`, stdin = null device, `-nostdin` for ffmpeg.

**F14 (low) Progress is non-monotonic and fragile.**
Location: DownloadService.swift:415-423 (`parseProgress`), 336-351.
Evidence: video and audio streams each report 0-100%: reproduced two passes 6% -> 100% -> 3.7% -> 100%. Switching to `--print` without `--progress` removes all progress lines and the 10-minute watchdog would then kill healthy downloads (ShellRunner.swift:228-243 measures any output).
Fix: `--progress-template` with `info.format_id` and bytes; compute overall progress from summed bytes / `filesize_approx`, clamp monotonic; keep the watchdog on any output.

**F15 (low) Slug issues (emoji-only returns "channel", non-ASCII survives, cap and trailing hyphen).**
Location: StringExtensions.swift:6-26. Replaced by id-based names; keep `slugified` for folders and add a video-specific fallback if a readable name is ever used.

**F16 (low) Leftover and thumbnail hygiene.**
Location: DownloadService.swift:375-399; LibraryMaintenanceService.swift:152, 485; 417-426; 783.
Items: non-atomic thumbnail replace; `.webp` bytes under `.jpg`; leftovers misclassified as orphans; healing uses `names.first`; `deleteFiles` matches `base.contains("-<uuid8>")`, so a different video whose slug contains `-<8 hex chars>` could match (needs a title with such a token; negligible, tighten to `hasSuffix` or the `<base>.` prefix form).

**F17 (low) `youtubeVideoId` is unvalidated and is used in file names and process args.**
Location: StringExtensions.swift:29-46; DownloadService.swift:487 (`refresh_\(youtubeVideoId)`), 314, 523; `-o` templates containing `%(` expand as yt-dlp fields (tested: `x%(id)s` expanded; lone `%` is left alone).
Evidence: argv execution, so no shell injection; a crafted URL can still produce odd file names. Library roots containing `%(` would corrupt the template.
Fix: validate `^[A-Za-z0-9_-]{11}$` in `youtubeVideoId`; build final names from validated ids; use `-P`/plain filenames so the root path never goes through the template engine.

**F18 (low) TODO.md C3 is stale; the curl|bash path is gone.**
Location: TODO.md:224-228 vs DependencyService.swift:56-77 (brew required). Tick it. Remaining security notes for the security teammate: `brew install` runs with the app's environment and PATH; `ChannelBannerService` downloads any URL the yt-dlp JSON names with `URLSession.shared` (no scheme check, no size/type check, a cached bad/zero-byte banner is returned forever: ChannelBannerService.swift:23-25, 51-57).

## 6. Recommendations (exact targets)

**P0**
- R1 `DownloadService.downloadVideo` / `processNext` / `cancel`: cancellable per-item Task, cancellation checks after every await, single-flight guard per video, no spawn when cancelled. (F1)
- R2 `ShellRunner`: new `ProcessGroup` spawn (posix_spawn with pgroup) or tree kill; `forceTerminate` escalates SIGINT -> SIGTERM -> SIGKILL on the group; `applicationShouldTerminate` returns `.terminateLater` until the group is gone; `run` gets `withTaskCancellationHandler`; registry with `terminateAll(category:)`. (F2, F6)
- R3 New pure `MediaValidator` (Foundation-only, `Sources/LocalTube/Services/MediaValidator.swift`): `struct MediaProbeResult`, `static func evaluate(probe:, expectedDuration:, mode:) -> Verdict`, plus a thin runner that shells ffprobe/ffmpeg. Call it between yt-dlp exit and `.ready`. Delete invalid finals. Add Linux tests with the fixtures from my experiments (truncated, 0-byte, webm-named-mp4). (F3)
- R4 New pure `OutputNaming` (`Sources/LocalTube/Utilities/OutputNaming.swift`): `plannedFileName(ytId:uuid:)`, `isValidYouTubeId`, `adoptExisting(in:uuid8:)`. `downloadVideo` persists `localFilePath` at start and never recomputes. (F4, F17)
- R5 New pure `YtDlpArguments.download(...)` builder (`Sources/LocalTube/Services/YtDlpArguments.swift`) with the flag set from Q4, unit-testable in Linux tests (assert `--progress` present when `--print` is used, `-o` has no absolute path, `.%(ext)s` present). Parse `LTMETA` and `after_move:` lines in a pure `YtDlpOutputParser`. (F5, F14)
- R6 New pure `YtDlpFailureClassifier` + persisted `failureClass`/`attempts` (needs a migration owned by the data teammate; or keep it in memory for the first release and store only `downloadError`). Gate the F8 retry policy. (F8)

**P1**
- R7 `DiskSpaceGuard` and environmental pause (F7); `verify()` sentinel and mass-missing breaker (`LibraryMaintenanceService.verify`, lines 263-292) (F10); relocation merge fix (F11).
- R8 `ToolHealthService` for version/JS runtime; stop passing `--no-warnings` on download; drop python3 from `DependencyService.allSatisfied` (F9).
- R9 Completion write via a targeted DB update (F12).
- R10 `ProcessRegistry` and `NetworkGate` hooks for sync, banner, resolver, refreshThumbnails, ffmpeg thumbnail extraction (F6).
- R11 Nightly maintenance step: clean stale partials and `.partial` dirs, orphan classification fix (`libraryPartialExtensions` + `.temp.`, `.fNNN.`), `FileManager.replaceItemAt` for thumbnails (F16).

**P2**
- R12 `maxConcurrent` to 1 (setting), `--sleep-*`, `--limit-rate` setting, QoS background, stdin null (F13).
- R13 Compact sidecar `<base>.lt.json` for library recovery.
- R14 Tick TODO C3; update AUDIT P12 note (F18, F2).

## 7. AUDIT_2026-09.md claims versus ShellRunner.swift

- **H1 (drain pipes while running): correct.** Both `readabilityHandler`s drain continuously; `CompletionGate(count: 3)` requires exit + stdout EOF + stderr EOF; completion is exactly-once (`fired` flag under lock). No deadlock on > 64 KB output. Grandchild safety net (`asyncAfter` 10 s in `run`, 15 s in `stream`) calls `gate.force()` and nils the handlers so a lingering ffmpeg that holds the pipes cannot hang completion. No leak found: the pipes are released when the closures drop; the `Process` is reaped by Foundation.
- **H2 (SIGTERM then SIGKILL on timeout): correct for the direct child, incomplete for the tree.** `run`'s timeout task throws `timedOut` after `forceTerminate`; the thrown error is delivered only after the continuation task finishes (the group waits for its non-cancellable first child), so the caller may wait up to 3 s + EOF (<= 13 s) after the timeout. Acceptable. The group is not cancelled if the caller's Task is cancelled: no `withTaskCancellationHandler` (F6).
- **P9 (10-minute inactivity watchdog): correct.** Interval = min(30, timeout/2) = 30 s; `lastActivity` updates on any chunk from either pipe; the `stalled` flag selects `stalledExitCode` (-2) at completion. Small race: a process that exits 0 at the same moment may be reported as stalled; harmless. Hazard: the watchdog relies on output; changing yt-dlp to quiet mode without `--progress` would kill healthy downloads after 10 min (F14).
- **P12 (children cannot outlive the app): partially wrong.** The yt-dlp leader does die on SIGTERM (verified), but its ffmpeg child survives (verified), and the SIGKILL step cannot execute after the process exits (F2).
- **H3 (locked line buffer): correct** (`LineBuffer` lock; the `onLine` callback is called outside the lock). Only inefficiency: `buffer = Data(buffer[(newline+1)...])` copies per line.
- **P7 (`stream` reports launch failures): correct** (`launchFailedExitCode` -1 delivered once; handlers nilled; gate cancelled).

## 8. Checked and clean

- ShellRunner pipe draining, completion gate, double-fire protection, launch-failure paths, zombie reaping (see section 7).
- `ShellRunner.makeProcess`: PATH includes /opt/homebrew/bin (so deno next to yt-dlp is found), UTF-8 locale forced; no shell is involved, arguments are passed as argv (no injection through titles or URLs).
- `LibraryPaths`: `isPath` and `rebase` are boundary-safe (`/a/bc` is not under `/a/b`); `isSafeComponent` rejects `/`, NUL, `.`, `..`. Swift `String` equality/`hasPrefix` is canonical-equivalence aware, so NFC/NFD roots compare equal.
- `Channel.sanitizedFolderName`: strips `..`, separators and non-alphanumerics; empty falls back to `channel-<id8>`; `deleteFolder` refuses shared names and paths outside the root.
- `DatabaseService.rewritePathPrefix`: single transaction, prefixes must end in `/`, byte-consistent with how paths were built.
- yt-dlp writes `.part` and merge temps atomically: completed merges appear only via rename (observed `.temp.mp4` then final name); a killed merge does not leave a plausible-looking final file.
- `resumePendingDownloads` + `enqueue` de-duplication against live items: verify and resume both enqueue the same video safely.
- `deleteFiles` removes final, `.part`, `.fNNN`, `.temp`, thumbnail siblings by id suffix; `removeVideo` cancels live downloads first.
- `ChannelBannerService` extraction logic only returns banner-like images (score > 0).
- Persistence order for state transitions is FIFO through the main actor; relaunch heals `.downloading` to `.queued`.

## 9. Experiment log (reproducibility)

All under /tmp/claude-0/s/447827868092/scratchpad/research/ytdlp (yt-dlp 2026.12.12 installed to ./lib, run via `PYTHONPATH=./lib python3 -m yt_dlp`).
- `--load-info-json info_webm.json -f "best[ext=mp4]/best" --merge-output-format mp4 -o out1/slug-1234abcd.mp4` -> exit 0; ffprobe `format_name=matroska,webm`.
- `-o` paths with `%`: lone `%`, `%d`, `%s`, `%y` unchanged; `%(id)s` expands; `%%` collapses to `%`.
- Resume test with throttled Range server: same path resumes at byte 848487; different slug starts a second `.part`.
- `-P home: -P temp: --print after_move:filepath --write-info-json`: final path printed; `.info.json` next to the video.
- `--print` without `--progress`: no progress lines; with `--progress --newline`: two 0-100 passes for video+audio; `--progress-template` works with `%(info.format_id)s`.
- ffprobe on truncated, 0-byte, random bytes: non-zero exit, "moov atom not found". Truncated faststart mp4 reports full duration; `ffmpeg -v error -sseof -2 -i f -f null -` prints "partial file" errors with exit 0.
- Failed `--remux-video mp4` of VP8/Vorbis webm: exit 1, 0-byte `x.mp4` left behind; VP9/Opus remuxes fine.
- Process tree: SIGTERM to yt-dlp during merge orphans ffmpeg (PPID 1, keeps writing `.temp.mp4`); SIGINT does not.
- `slugified()` on 28 inputs (table in Q2).
