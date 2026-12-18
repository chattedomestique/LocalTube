# LocalTube — Download Gate (scheduler-design) research + implementable spec

Role: scheduler-design. Domain: "downloads only run 23:00-04:00 local AND never while a video is being watched".
Repo: /home/user/LocalTube, branch claude/lucid-wozniak-aak0lk (HEAD 9e425b6). No repo file was modified.
Prototype code that compiled and ran on the Swift 6.0.3 Linux toolchain (48 + 11 checks) lives in
/tmp/claude-0/s/447827868092/scratchpad/research/proto/ (DownloadSchedule.swift, Gate.swift, main.swift, main2.swift, q.swift).
The compiled-and-verified code is reproduced inline in section 4 so implementers do not need that directory.

---------------------------------------------------------------------------------------------------

## 1. Summary

1. There is NO gate today. `DownloadService.processNext()` (DownloadService.swift:179-251) starts up to 4 parallel yt-dlp processes (each followed by an ffmpeg mux) the moment anything is enqueued, at any hour, including while the player panel is up. The only existing "gate" is the library-folder-available guard (DownloadService.swift:185-193). Nothing in the player path (PlayerOverlayController / PlayerState / LocalTubeBridge.handlePlayVideo) tells the download side anything. That is the direct cause of "laggy and unusable while watching".
2. "Pause" cannot be built on top of the current `ShellRunner.forceTerminate` + catch block as is. Three verified defects must be fixed first: (a) termination signals only the direct child, so yt-dlp's ffmpeg mux child is orphaned and keeps running (SD-03); (b) a SIGTERM'd yt-dlp is reported as exit 15 -> `.nonZeroExit` -> video marked `.error` + toast (SD-04); (c) title fetch / ffprobe / ffmpeg-thumbnail go through `ShellRunner.run`, which exposes no process handle, so they cannot be stopped (SD-05).
3. Recommended pause mechanism: terminate the whole process tree (SIGTERM descendants-first, SIGKILL after 2 s), keep `.part` / `.fNNN` files, return the item to `.waiting` and the video to `.queued`, resume by re-spawning yt-dlp (it resumes by default: `--continue`). SIGSTOP/SIGCONT was evaluated and rejected (section 3.5).
4. Architecture: three pure Foundation-only types (`DownloadWindow`, `DownloadGateEvaluator`, `WatchingTracker`) + one `@MainActor @Observable DownloadGate` that owns inputs, the hysteresis tracker and the boundary/heartbeat timer; `DownloadService` consumes `gate.evaluateNow()` as the single source of truth and reacts to `onStateChange` synchronously (same main-thread turn as the player appearing, before `buildPanel()`), giving a ~100-300 ms kill target.
5. "Watching" = the player panel is on screen (paused video included) PLUS a 120 s release grace; entering is immediate, leaving is debounced. Because panel-up includes `.repeatOne`/`.random` autoplay modes and paused videos left overnight, a `PlaybackIdlePolicy` is REQUIRED or the gate will silently block downloads forever (SD-07).
6. 18 findings (SD-01..SD-18), 2 critical, 7 high. Most important non-obvious ones: orphaned ffmpeg after any terminate (SD-03), `enqueue` early-returns before `processNext` so waiting items can strand after the library folder returns (SD-09), `DependencyStatus` defaults to all-false so a naive "dependenciesOK" input would block downloads forever when `checkDepsOnLaunch == false` (SD-10), stale `PlayerState.currentVideo` after `advanceOrDismiss` means "watching" must be derived from the panel not the player state (SD-06).

---------------------------------------------------------------------------------------------------

## 2. Method

- Read in full: DownloadService.swift, ShellRunner.swift, DownloadQueueItem.swift, AppDelegate.swift, AppState.swift, AppSettings.swift, SettingsService.swift, PlayerOverlayController.swift, PlayerState.swift, BridgeEventEmitter.swift, BridgeMessage.swift, DependencyService.swift, ChannelSyncService/BannerService/ResolverService, ThumbnailService, relevant ranges of LocalTubeBridge.swift (handlers), WebWindowController.swift, LibraryMaintenanceService.swift (verify, scanFilesystem, thumbnail regen), DatabaseService.backupDatabase, Scripts/package_app.sh (Info.plist), WebUI main.tsx, store.ts, types.ts, Settings.tsx, Library.tsx, PlayerScreen.tsx (header); AUDIT_2026-09.md first (nothing re-reported unless incomplete).
- grep-verified: no `beginActivity`, `NSWorkspace` wake/sleep, `NSSystemClockDidChange`, `NSSystemTimeZoneDidChange`, `pgrep/pkill`, `qualityOfService`, `setpriority`, `taskpolicy` anywhere in Sources/; the only time observer is `.NSCalendarDayChanged` (AppDelegate.swift:127). `refreshThumbnails` has zero callers. `__playerMode` is never set by Swift. `ContentRootView` is referenced by nothing outside itself (SwiftUI tree is dead; only `PlayerControlsOverlay` from VideoPlayerView.swift is live, at PlayerOverlayController.swift:145).
- Executed on the Linux toolchain: DownloadWindow isOpen/nextOpen/nextClose against NY and London DST dates (section 4.1 tests), the gate evaluator and the hysteresis tracker, `Process.qualityOfService` compile check, and a process-tree enumeration + kill (descendants found via /proc, whole tree dead in ~100 ms incl. a 50 ms settle).
- External: WebSearch/WebFetch were available and used (sources in section 3). Where I could not confirm a statement from a source it is marked "knowledge" or "unverified".
- Not possible here: no Mac. AppKit/AVKit/WebKit/Sparkle behaviour is from reading code + docs only.

---------------------------------------------------------------------------------------------------

## 3. Best practices (with sources) and the decisions they drive

### 3.1 Wall-clock window across midnight and DST
- Decide "open?" purely from the LOCAL wall-clock minute-of-day (`Calendar.dateComponents([.hour,.minute], from:)`), never from 24 h arithmetic. A window [start,end) with start>end is open when `m >= start || m < end`. This is automatically correct on 23-hour and 25-hour days and in the repeated hour; verified on Linux: NY spring-forward 2026-03-08 window = [04:00Z, 08:00Z) = 4 h elapsed; fall-back 2026-11-01 window = [03:00Z, 09:00Z) = 6 h; London 2026-03-29 = 4 h, 2026-10-25 = 6 h.
- Use `Calendar.nextDate(after:matching:matchingPolicy:repeatedTimePolicy:direction:)` only to compute the NEXT boundary instant (for the timer and for UI text). Match `hour`,`minute`,`second` only: a swift-foundation bug makes `repeatedTimePolicy` ignored when `.nanosecond` is among the matched components.
  Sources: https://developer.apple.com/documentation/foundation/calendar/repeatedtimepolicy ; https://developer.apple.com/documentation/foundation/calendar/matchingpolicy ; https://forums.swift.org/t/repeatedtimepolicy-parameter-of-calendar-nextdate-not-working-when-matching-nanoseconds/82300 ; NSCalendar enumerateDates doc (skipped 2:37 -> next time preserving smaller units = 3:37) https://developer.apple.com/tutorials/data/documentation/foundation/nscalendar/enumeratedates(startingafter:matching:options:using:).md
- Measured nuance (Linux swift-foundation 6.0.3): a boundary that falls inside the spring-forward gap (window start 02:30 on 2026-03-08 NY) resolves to 03:00 EDT (07:00Z), not 03:30; macOS may differ -> tests must assert `>= end of gap`, not an exact minute. A boundary inside the fall-back repeated hour with `.first`: `nextClose(after:)` called AT the first occurrence returns the NEXT DAY, skipping the second occurrence (rep window 23:00-01:30, after 05:30Z returned 2026-11-02T06:30Z). Consequence: the boundary timer alone is not authoritative; always re-derive `isOpen(now)` and run a heartbeat (section 5.d). The default 23:00-04:00 is unaffected (no boundary in a transition hour in US/EU) but a custom 01:30 boundary would be.
- `start == end` is ambiguous (empty vs 24 h). Decision: not representable. `DownloadWindow(startMinute:endMinute:)` returns nil; tolerant decode falls back to the default; the bridge rejects it; "always allowed" is expressed by `scheduleEnabled = false`.

### 3.2 Clock, timezone, sleep/wake notifications
- DST changes are NOT "system clock changes": observe the time-zone notification too. Cocoa-dev guidance: observe NSSystemClockDidChange + NSSystemTimeZoneDidChange + NSCalendarDayChanged + wake, and re-arm timers for significant times. Sources: https://lists.apple.com/archives/cocoa-dev/2019/Dec/msg00040.html ; Apple mirror of NSSystemClockDidChange https://rusutikaa.github.io/docs/developer.apple.com/documentation/foundation/nssystemclockdidchangenotification.html
- Sleep/wake notifications must be registered on `NSWorkspace.shared.notificationCenter`, not `NotificationCenter.default`: https://developer.apple.com/documentation/appkit/nsworkspace/didwakenotification ; https://developer.apple.com/library/archive/qa/qa1340/_index.html . Forum reports they are unreliable in some unplugged-MacBook cases (https://developer.apple.com/forums/thread/796109) -> the heartbeat must backstop them.
- `Timer` runs on wall-delay while asleep (fires late on wake); never trust a single far-future timer. Arm `min(nextBoundary - now, 60 s)` repeatedly.

### 3.3 Background activity APIs
- `NSBackgroundActivityScheduler` is for deferrable maintenance; the system chooses the time and energy/thermal state can postpone it. It cannot guarantee "start at 23:00, stop at 04:00" and does not wake a sleeping Mac (knowledge). -> Use a `Timer` armed for the boundary + notifications. (Optional later use: daily opportunistic "check for new videos".) Source: https://developer.apple.com/library/content/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/SchedulingBackgroundActivity.html
- `ProcessInfo.beginActivity(options:reason:)` / `endActivity(_:)` disables App Nap and (with `.idleSystemSleepDisabled`) idle system sleep. `userInitiatedAllowingIdleSystemSleep` = `userInitiated` minus the sleep bit. Apple warns to end activities that disable sleep. Sources: https://developer.apple.com/documentation/foundation/processinfo/activityoptions ; https://developer.apple.com/documentation/foundation/processinfo/beginactivity(options:reason:) ; https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/PrioritizeWorkAtTheAppLevel.html
  Decision: hold `[.background, .idleSystemSleepDisabled]` only while there is pending work AND the gate could make progress (section 5.d). The display may still sleep (that flag is separate: `.idleDisplaySleepDisabled`).
- No unprivileged API wakes a sleeping Mac (`pmset schedule/repeat` needs root; knowledge). The app cannot reach a window the machine slept through. Mitigation = keep-awake while queued (default on) + documentation line in Settings.

### 3.4 Process priority
- Child processes inherit priority. `Process.qualityOfService = .background` compiles on macOS and Linux (verified on Linux; no-op there). `taskpolicy -b <cmd>` runs a program after `setpriority(PRIO_DARWIN_BG)`; `-b` is documented as the background-priority switch (CPU placement on efficiency cores per https://eclecticlight.co/2022/10/20/making-the-most-of-apple-silicon-power-5-user-control/ ; the I/O-throttle attribution to `-b` alone is NOT confirmed by the man page; `-d` is the explicit disk-policy option). Sources: https://keith.github.io/xcode-man-pages/taskpolicy.8.html ; https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/setpriority.2.html
  Decision: priority is DEFENCE IN DEPTH for helpers that are not killed on watch start (sync, banner, thumbnail regen); the real guarantee for downloads is "no process exists while watching", not "a low-priority process exists".

### 3.5 Pause = SIGSTOP or terminate-and-resume? (decision: terminate-and-resume)
Verified facts:
- yt-dlp has NO SIGTERM handler (searched yt_dlp/__init__.py: no `import signal`, no `signal.signal`) -> SIGTERM kills the Python interpreter immediately, no cleanup, `.part`/`.ytdl` files stay on disk. SIGINT -> `KeyboardInterrupt` -> "ERROR: Interrupted by user", exit 1. Source: https://github.com/yt-dlp/yt-dlp/blob/master/yt_dlp/__init__.py
- `--continue` (resume partial files/fragments) is the default; `.part` is the default. Source: https://man.archlinux.org/man/yt-dlp.1
- The merge step writes `prepend_extension(filename,'temp')` (i.e. `<base>.temp.mp4`, exact name unconfirmed) then `os.rename`s it over the final name. Source: https://github.com/yt-dlp/yt-dlp/blob/master/yt_dlp/postprocessor/ffmpeg.py . Killing mid-merge therefore never leaves a half-written FINAL file, but the format files (`.f137.mp4`, `.f140.m4a`) are complete, so the next run re-merges quickly (yt-dlp skips already-downloaded format files; knowledge).
- Rejected SIGSTOP/SIGCONT because: (1) the 10-min inactivity watchdog (ShellRunner.swift:228-243) would kill a stopped process; (2) the TCP connection to googlevideo goes idle for hours and will be closed by the server, so resume relies on yt-dlp's retry path (default socket timeout/retries) with a high chance of an error state; (3) a SIGSTOPped process does not act on a pending SIGTERM until SIGCONT, so `applicationWillTerminate -> cancelAll()` (AppDelegate.swift:184) can leave stopped yt-dlp/ffmpeg children alive after quit (SIGKILL fallback is a GCD asyncAfter that likely never runs in a terminating app); (4) stopped children still hold RAM, file handles and the .part lock; (5) signed media URLs expire after hours (knowledge). Terminate-and-resume costs ~3-8 s of yt-dlp re-extraction per resumed item, which is irrelevant at 3 am.
- Because yt-dlp is sometimes installed as a PyInstaller bundle (parent bootloader + child) and always spawns ffmpeg for merges, signalling only `process.processIdentifier` is insufficient -> signal the process TREE (SD-03). Verified approach on Linux: enumerate descendants (children of children) then SIGTERM all, descendants first.

### 3.6 Foreground-aware background work (general)
- Pattern: background work asks a single authority "may I run?" at (1) start, (2) every checkpoint, and (3) receives a synchronous callback to stop. Apple's guidance for discretionary work is to stop when the user is active (power-efficiency guide above). Debounce the release, not the acquire (hysteresis): enter immediately, leave after a grace, so back-to-back videos / autoplay don't thrash an expensive-to-restart worker.
- "Are you still watching?" idle policies (knowledge: streaming services) bound the length of a forgotten-playing state; we need the same because panel-up blocks downloads.

### 3.7 Sparkle (updates must not interrupt viewing)
- Standard driver with nil delegates is wired at AppDelegate.swift:22-23; Sparkle 2.9.1 resolved (Package.resolved); Info.plist has `SUFeedURL`, `SUPublicEDKey`, `SUEnableAutomaticChecks=true` (package_app.sh:65-67); no `SUScheduledCheckInterval` (default 86400 s, min 3600 s per docs) and no `SUAutomaticallyUpdate` (default NO -> download happens only after the user clicks Install). Scheduled alerts can still be presented in front of the user; Sparkle 2.2+ "gentle reminders" API exists: `supportsGentleScheduledUpdateReminders`, `standardUserDriverShouldHandleShowingScheduledUpdate(_:andInImmediateFocus:)`, `standardUserDriverWillHandleShowingUpdate`, `standardUserDriverDidReceiveUserAttention`. `SPUUpdaterDelegate` has a may-perform-check hook (Swift: `updater(_:mayPerform:) throws`; verify the exact signature against 2.9.1 at implementation time). Sources: https://sparkle-project.org/documentation/gentle-reminders/ ; https://sparkle-project.org/documentation/customization/ ; https://www.sparkle-project.org/documentation/api-reference/Protocols/SPUUpdaterDelegate.html
- Sparkle itself already avoids scheduled alerts when the app holds a display-sleep assertion (AVPlayer playback does; knowledge) so the residual risk is a PAUSED video or a freshly launched app -> low severity (SD-12) but cheap to close.

---------------------------------------------------------------------------------------------------

## 4. Specification

### 4.0 File map (two engineers, no overlap)

ENGINEER A — "core" (Foundation-only, compiles + tests on Linux via Scripts/typecheck-core.sh --test)
- NEW  Sources/LocalTube/Models/DownloadSchedule.swift   (DownloadWindow, DownloadGateInputs, DependencyHealth, DownloadGateState, DownloadGateEvaluator, WatchingTracker)
- NEW  Sources/LocalTube/State/DownloadGate.swift        (@MainActor @Observable DownloadGate)
- EDIT Sources/LocalTube/Models/AppSettings.swift        (4.4)
- EDIT Sources/LocalTube/Models/DownloadQueueItem.swift  (pauseRequested, phase, processes registry)
- EDIT Sources/LocalTube/Services/ShellRunner.swift      (ProcessRegistry, terminateTree, background priority, handles on run/stream)
- EDIT Sources/LocalTube/Services/DownloadService.swift  (gate consumption, 4.3)
- EDIT Sources/LocalTube/State/AppState.swift            (own `let downloadGate`, wire in setup(), feed libraryAvailable, gate-aware autoSync)
- EDIT Sources/LocalTube/Services/LibraryMaintenanceService.swift (watching checks in thumbnail regen loop / verify start)
- NEW  Scripts/linux-tests/DownloadScheduleTests.swift (`func runDownloadScheduleTests()`, `runDownloadGateTests()`, `runProcessTreeTests()`) — the harness auto-discovers `func run*Tests()`.

ENGINEER B — "shell + UI" (AppKit/WebKit/React; cannot be compiled here, so keep it thin and only call the contract below)
- EDIT App/AppDelegate.swift (observers, power activity, Sparkle delegate, onWindowOpened -> autoSync, remove midnight observer)
- EDIT Bridge/PlayerOverlayController.swift (gate hooks in show/dismiss, PlaybackIdlePolicy timer)
- EDIT Bridge/LocalTubeBridge.swift (saveSettings keys + validation, gate payload, refuse relocation while watching)
- EDIT Bridge/BridgeEventEmitter.swift (downloadGate payload, deferral while player visible)
- EDIT Bridge/WebWindowController.swift (nothing required; optionally forward gate change -> emitter)
- NEW  Player/PlaybackIdlePolicy.swift is pure -> put in Models/PlaybackIdlePolicy.swift and hand to A's test file if time allows.
- EDIT WebUI: types.ts, store.ts, screens/Settings.tsx, screens/Library.tsx (+ Editor header if desired)
- EDIT Scripts/package_app.sh (optional plist keys, 5.g)

THE CONTRACT between A and B is exactly the public surface of `DownloadGate` in 4.2 and the settings keys in 4.4. B may stub `DownloadGate` until A lands.

### 4.1 (a) Pure schedule type — `Models/DownloadSchedule.swift`

Compiled and run on Swift 6.0.3 Linux (swift-tools language mode 5). Copy as is:

```swift
import Foundation

/// Daily wall-clock window [startMinute, endMinute) in LOCAL time; may cross midnight.
/// Invariant: startMinute != endMinute, both in 0..<1440.
struct DownloadWindow: Equatable, Sendable {
    static let minutesPerDay = 1440
    static let `default` = DownloadWindow(uncheckedStart: 23 * 60, end: 4 * 60)

    let startMinute: Int
    let endMinute: Int

    private init(uncheckedStart: Int, end: Int) { startMinute = uncheckedStart; endMinute = end }

    /// nil when out of range or start == end.
    init?(startMinute: Int, endMinute: Int) {
        guard (0..<Self.minutesPerDay).contains(startMinute),
              (0..<Self.minutesPerDay).contains(endMinute),
              startMinute != endMinute else { return nil }
        self.startMinute = startMinute; self.endMinute = endMinute
    }

    var crossesMidnight: Bool { startMinute > endMinute }

    func isOpen(at date: Date, calendar: Calendar) -> Bool {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return crossesMidnight ? (m >= startMinute || m < endMinute)
                               : (m >= startMinute && m < endMinute)
    }

    /// Strictly after `date`. nil only if Calendar cannot resolve (caller falls back to now+60 s).
    func nextOpen(after date: Date, calendar: Calendar) -> Date? { next(startMinute, after: date, calendar) }
    func nextClose(after date: Date, calendar: Calendar) -> Date? { next(endMinute, after: date, calendar) }

    private func next(_ minute: Int, after date: Date, _ calendar: Calendar) -> Date? {
        calendar.nextDate(after: date,
                          matching: DateComponents(hour: minute / 60, minute: minute % 60, second: 0),
                          matchingPolicy: .nextTime,
                          repeatedTimePolicy: .first,
                          direction: .forward)
    }
}

struct DownloadSchedule: Equatable, Sendable {
    var enabled: Bool = true
    var window: DownloadWindow = .default
}

enum DependencyHealth: Equatable, Sendable {
    case unknown                  // never checked (checkDepsOnLaunch == false). Must NOT block.
    case ok
    case missing([String])        // e.g. ["yt-dlp"], ["ffmpeg"]
}

struct DownloadGateInputs: Equatable, Sendable {
    var schedule = DownloadSchedule()
    var isWatching = false        // tracker verdict INCLUDING the 120 s release grace
    var libraryAvailable = true
    var dependencies = DependencyHealth.unknown
    var freeBytes: Int64? = nil   // nil = unknown -> must NOT block
    var minFreeBytes: Int64 = 5 * 1_073_741_824
}

enum DownloadGateState: Equatable, Sendable {
    case open(closesAt: Date?)                              // closesAt nil when schedule disabled
    case closedOutsideWindow(opensAt: Date?)
    case pausedWatching
    case pausedLibraryUnavailable
    case pausedDependencies(missing: [String])
    case pausedLowDisk(freeBytes: Int64, neededBytes: Int64)

    var allowsDownloads: Bool { if case .open = self { return true } else { return false } }
}

enum DownloadGateEvaluator {
    /// Priority: watching > library > dependencies > disk > window. Pure and total.
    static func evaluate(_ i: DownloadGateInputs, now: Date, calendar: Calendar) -> DownloadGateState {
        if i.isWatching { return .pausedWatching }
        if !i.libraryAvailable { return .pausedLibraryUnavailable }
        if case .missing(let m) = i.dependencies { return .pausedDependencies(missing: m) }
        if let free = i.freeBytes, free < i.minFreeBytes {
            return .pausedLowDisk(freeBytes: free, neededBytes: i.minFreeBytes)
        }
        guard i.schedule.enabled else { return .open(closesAt: nil) }
        if i.schedule.window.isOpen(at: now, calendar: calendar) {
            return .open(closesAt: i.schedule.window.nextClose(after: now, calendar: calendar))
        }
        return .closedOutsideWindow(opensAt: i.schedule.window.nextOpen(after: now, calendar: calendar))
    }
}

/// Hysteresis: immediate on open, delayed on close. Pure; the clock is injected.
struct WatchingTracker: Equatable, Sendable {
    var graceSeconds: TimeInterval = 120
    private(set) var playerVisible = false
    private(set) var closedAt: Date?
    mutating func playerOpened() { playerVisible = true; closedAt = nil }
    mutating func playerClosed(at now: Date) { playerVisible = false; closedAt = now }
    func isWatching(at now: Date) -> Bool {
        if playerVisible { return true }
        if let c = closedAt { return now.timeIntervalSince(c) < graceSeconds }
        return false
    }
    /// When the grace ends (nil while the player is visible or never was).
    func graceEnds() -> Date? { playerVisible ? nil : closedAt?.addingTimeInterval(graceSeconds) }
}
```

Reason strings (`DownloadGateState.reason`, used by logs and as English fallback; the WebUI composes localized text from `kind` + ISO dates):
- `.open(closesAt)` "Downloading until 4:00 AM" / "Downloading (no schedule)"
- `.closedOutsideWindow(opensAt)` "Downloads start at 11:00 PM"
- `.pausedWatching` "Paused while a video is playing"
- `.pausedLibraryUnavailable` "Library folder not found"
- `.pausedDependencies(m)` "Missing tools: yt-dlp"
- `.pausedLowDisk(f,n)` "Only 2.1 GB free; needs 5 GB"

Unit tests that MUST pass (`Scripts/linux-tests/DownloadScheduleTests.swift`; use `checkEqual`). Helper: `cal(tz)`, `d("2026-03-08T04:00:00Z")` ISO parser, `local(cal,y,m,d,h,mi)`. All of these were executed and passed unless marked (info):

| # | Case | Expected |
|---|------|----------|
| 1 | NY 2026-01-15 22:59:59 | closed |
| 2 | 23:00:00 | open (start inclusive) |
| 3 | 2026-01-16 00:00:00 | open (midnight) |
| 4 | 03:59:59 | open |
| 5 | 04:00:00 | closed (end exclusive) |
| 6 | 12:00 | closed |
| 7 | nextOpen(after 12:00) | same day 23:00 |
| 8 | nextOpen(after exactly 23:00) | NEXT day 23:00 (strictly after) |
| 9 | nextClose(after 23:30) | next day 04:00; nextClose(after exactly 04:00) = following day 04:00; nextClose(after 02:00) = same day 04:00 |
| 10 | same-day window 13:00-15:30: 13:00 open, 15:29 open, 15:30 closed; `crossesMidnight == false` |
| 11 | init?(60,60), init?(1440,60), init?(-1,60) | nil |
| 12 | NY spring-forward 2026-03-08: 03:59:59Z closed; 04:00Z open (23:00 EST); 06:59:59Z open; 07:00Z open (03:00 EDT, gap skipped); 07:59:59Z open; 08:00Z closed (04:00 EDT) |
| 13 | NY spring: nextClose(after 2026-03-08T04:30Z) == 2026-03-08T08:00:00Z (3.5 h, NOT 4.5 h); nextOpen(after 2026-03-07T15:00Z) == 2026-03-08T04:00Z |
| 14 | NY fall-back 2026-11-01: 02:59:59Z closed; 03:00Z open; 06:30Z open (01:30 EDT); 07:30Z open (01:30 EST, repeated); 08:59:59Z open; 09:00Z closed; nextClose(after 03:30Z) == 09:00Z (6 h window) |
| 15 | London spring 2026-03-29: 2026-03-28T22:59:59Z closed; 23:00Z open; 2026-03-29T02:59:59Z open (03:59 BST); 03:00Z closed (04:00 BST); nextClose(after 2026-03-28T23:30Z) == 2026-03-29T03:00Z |
| 16 | London fall 2026-10-25: 2026-10-24T21:59:59Z closed; 22:00Z open (23:00 BST); 2026-10-25T03:59:59Z open; 04:00Z closed; nextClose(after 2026-10-24T22:30Z) == 2026-10-25T04:00Z |
| 17 | timezone change: same instant 2026-01-16T03:30Z -> NY closed (22:30 EST), London open (03:30) |
| 18 (info) | window start inside the spring gap (02:30-03:30 NY, 2026-03-08): `nextOpen` must be `>= 2026-03-08T07:00:00Z` (Linux returned exactly 07:00Z; do not assert an exact minute) |
| 19 (info) | window 23:00-01:30 NY on 2026-11-01: `nextClose(after: 04:00Z)` == 05:30Z (first 01:30 EDT); `nextClose(after: 05:30Z)` returns NEXT DAY -> documents why the heartbeat is mandatory; additionally assert `isOpen(at: 06:10Z) == true` (01:10 EST second pass) |
| 20 | Evaluator priority matrix: watching beats everything; library > deps > disk > window; `.unknown` deps and `nil` freeBytes never block; `schedule.enabled == false` -> `.open(closesAt: nil)`; closedOutsideWindow carries `opensAt == next 23:00`; open carries `closesAt == next 04:00` |
| 21 | WatchingTracker: never opened -> false; opened -> true immediately; closed at T -> true at T+119 s, false at T+120 s; re-open during grace cancels grace (`graceEnds() == nil`); opened twice then closed once is still closed (it is a boolean, not a counter — callers must pair them; see 4.2) |
| 22 | Settings round trip: legacy blob without the new keys decodes to defaults (23:00/04:00, enabled, keepAwake true, 5 GB); blob with start==end or 1440 decodes to the default window; blob with garbage types decodes to defaults; re-encode contains the new keys; the existing downloadFolderPath/knownLibraryRoots behaviour is unchanged |
| 23 | Process tree (Linux-capable): spawn `/bin/sh -c 'sleep 30 & sleep 30 & wait'`, register in a `ProcessRegistry`, call `terminateTree`; assert the shell and BOTH sleeps are dead within 500 ms; assert `registry.isEmpty` after the completion handler. Also: a process that ignores SIGTERM (`trap "" TERM`) is dead within 2.5 s via the SIGKILL escalation |

### 4.2 (b) `DownloadGate` — `State/DownloadGate.swift` (Engineer A implements, B calls)

```swift
@MainActor @Observable
final class DownloadGate {
    // ---- outputs (read by DownloadService, bridge, power activity) ----
    private(set) var state: DownloadGateState          // last published verdict (for observers/UI)
    private(set) var inputs: DownloadGateInputs        // last applied inputs (isWatching includes grace)
    /// True ONLY while the player panel is on screen (NO grace). Used for UI-event deferral.
    private(set) var isPlayerVisible: Bool
    /// Nearest time the verdict can change by itself (window boundary or grace end), for UI text.
    var nextTransition: Date? { get }
    /// First future window start, even while paused for another reason (for "starts at 11 PM" copy).
    var nextWindowOpen: Date? { get }

    /// Fired synchronously, on the main actor, inside the call that changed the verdict.
    var onStateChange: (@MainActor (_ old: DownloadGateState, _ new: DownloadGateState) -> Void)?
    /// Fired once each time the verdict transitions INTO .open from a window-closed state
    /// (used to trigger "check for new videos" at window open).
    var onWindowOpened: (@MainActor () -> Void)?

    // ---- clock injection (tests) ----
    init(now: @escaping @Sendable () -> Date = { Date() },
         calendar: @escaping @Sendable () -> Calendar = { Calendar.autoupdatingCurrent },
         graceSeconds: TimeInterval = 120,
         heartbeat: TimeInterval = 60)

    // ---- inputs ----
    func configure(settings: AppSettings)       // schedule + minFreeBytes; re-evaluates immediately
    func playerDidAppear()                      // IMMEDIATE; idempotent (calling twice == once)
    func playerDidDisappear()                   // starts the 120 s grace; idempotent
    func setLibraryAvailable(_ available: Bool)
    func setDependencies(_ health: DependencyHealth)
    func setFreeBytes(_ bytes: Int64?)
    func reevaluate(reason: String)             // wake, timezone/clock change, heartbeat, manual

    /// Authoritative read: recomputes from inputs + now() (cheap, pure). DownloadService
    /// must call THIS, not `state`, before starting anything, so a late/napped timer cannot
    /// let work start outside the window.
    func evaluateNow() -> DownloadGateState

    func start()                                // arm the timer after launch (idempotent)
    func stop()
}
```
Rules:
1. `playerDidAppear/Disappear` are idempotent booleans (tracker uses a bool, not a counter) so `show()` called while already shown (video switch) and `hide()` called twice cannot desync.
2. Every input setter calls `apply(reason:)`: compute `new = evaluateNow()`; if `new != state` store, log `Gate: <old> -> <new> (reason)`, call `onStateChange(old,new)`, and if `old` was not `.open` and `new` is `.open` call `onWindowOpened` only when `old` was `.closedOutsideWindow` (not after a watching/library pause, which is not a "window opening").
3. Timer: ONE `Timer`, tolerance 1 s, added to `RunLoop.main` in `.common` mode. After each `apply` re-arm to `min(nextTransition - now, heartbeat)`, never < 1 s, never > 60 s, falling back to 60 s if Calendar returned nil. The tick calls `reevaluate(reason: "tick")`. This is both the boundary timer and the heartbeat, which makes every Calendar edge case self-healing within 60 s.
4. The grace end is a transition: `nextTransition` includes `tracker.graceEnds()` so resume happens at grace end, not at the next heartbeat.
5. `evaluateNow()` builds inputs with `isWatching = tracker.isWatching(at: now())`.

Priority rationale: `pausedWatching` first because it is the hard owner rule; library/deps/disk are "cannot work" conditions and should be explained before "wrong time of day" because they need parent action; window last.

### 4.3 (c) How `DownloadService` consumes the gate (Engineer A)

New/changed members (exact names):

```swift
// DownloadQueueItem.swift
enum DownloadPhase: Equatable, Sendable { case waiting, fetchingTitle, downloading, merging, finalizing }
var pauseRequested = false            // set BEFORE terminating, read in the catch block
var phase: DownloadPhase = .waiting   // .merging when a "[Merger]" / "[ExtractAudio]" / "[VideoRemuxer]" line is seen
let processes = ProcessRegistry()     // replaces `activeProcess: Process?`

// ShellRunner.swift
final class ProcessRegistry: @unchecked Sendable {            // NSLock-protected Set<pid_t> + weak Process refs
    func register(_ p: Process); func remove(_ p: Process)
    var isEmpty: Bool { get }
    /// Signals the whole tree of every registered process: SIGTERM descendants-first, then the
    /// root, then SIGKILL anything still alive after `grace` (default 2 s). Returns how many
    /// pids were signalled. Safe to call repeatedly and from the main thread (no blocking).
    @discardableResult func terminateAll(grace: TimeInterval = 2) -> Int
}
static func terminateTree(_ root: Process, grace: TimeInterval = 2)     // replaces forceTerminate at every call site
static func descendants(of pid: pid_t) -> [pid_t]
//   #if canImport(Darwin): proc_listchildpids (libproc) recursively;  #else: scan /proc/*/stat for ppid (verified)
static func run(_:args:environment:timeout:registry: ProcessRegistry? = nil, background: Bool = false) async throws -> String
@discardableResult static func stream(_:args:environment:inactivityTimeout:registry: ProcessRegistry? = nil, background: Bool = false, onLine:onCompletion:) -> Process
//   background == true  =>  process.qualityOfService = .background  AND exec through `/usr/sbin/taskpolicy -b <binary> <args…>` (macOS only; keep launchFailed validation on the real binary path).
//   Register the Process in `registry` right after `process.run()` succeeds, remove it in the completion path.

// DownloadService.swift
struct DownloadPaused: Error {}
func gateStateDidChange(from old: DownloadGateState, to new: DownloadGateState)   // wired by AppState.setup()
private func suspendActiveDownloads(reason: DownloadGateState)
private func checkpoint(_ item: DownloadQueueItem) throws       // throws DownloadPaused when !gate.evaluateNow().allowsDownloads || item.pauseRequested
```

Behaviour:
1. `processNext()` — first statement after the appState guard: `guard appState.downloadGate.evaluateNow().allowsDownloads else { logOncePerState; return }`; re-evaluated inside the `while` loop each iteration. Items stay `.waiting`; videos stay `.queued` (nothing is written). The existing folder guard (lines 185-193) stays (the gate's `.pausedLibraryUnavailable` is the same condition, now also published to the UI).
2. `gateStateDidChange(from:to:)`: 
   - `new.allowsDownloads` -> `Task { await processNext() }` (this is the missing trigger; today nothing calls `processNext()` when conditions improve — see SD-09).
   - `.pausedWatching`, `.pausedLibraryUnavailable`, `.pausedDependencies`, `.pausedLowDisk` -> `suspendActiveDownloads(reason:)` IMMEDIATELY: for every `.active` item set `item.pauseRequested = true` then `item.processes.terminateAll()`. Log `Gate pause: killed N process(es) in X ms` (`ContinuousClock`).
   - `.closedOutsideWindow` -> same, EXCEPT items whose `phase == .merging || .finalizing` get a grace of at most 120 s to finish (a mux is seconds of local I/O; killing it only delays the video a whole day). After 120 s a `Task.sleep` check kills any survivor. NEVER applies to `.pausedWatching`.
3. Checkpoints (`try checkpoint(item)`) in `downloadVideo`: before `fetchVideoTitle`, after it, before spawning yt-dlp (both main-actor-atomic with the spawn: the `withCheckedThrowingContinuation` body runs synchronously on the main actor so `stream()` + registry registration cannot interleave with a pause), after yt-dlp exits, before `extractDuration`. `fetchVideoTitle` and the fallback thumbnail/ffprobe calls pass `registry: item.processes` so they are killable; `extractDuration` timeout 60 -> 15 s (SD-05).
4. The `catch` block in the `Task` at DownloadService.swift:229-244 becomes: `if item.state == .cancelled {...} else if item.pauseRequested || error is DownloadPaused { item.pauseRequested = false; item.state = .waiting; item.progress stays; video.downloadState = .queued (keep downloadProgress for the "paused at 63%" display, clear downloadError); updateVideoAndPersist(context: "download paused"); NO eventHandler(.error); NO toast } else { existing failure path }`. SIGTERM'd yt-dlp produces `exit 15` which currently falls to `default: nonZeroExit(...)` (line 361) — it must be recognised by `item.pauseRequested`, not by exit code.
5. `activeDownloadCount` bookkeeping is unchanged (decremented at the Task tail, line 246); the tail's `await processNext()` is now a no-op while the gate is closed.
6. Re-open: `onStateChange(.. -> .open)` calls `processNext()`; items resume in queue order; yt-dlp resumes the `.part` (outputPath is reused when `localFilePath` is already under `videosDir`, DownloadService.swift:299-301).
7. Concurrency default: unchanged (4) — the pipeline teammate owns that number; at night with the window closed to viewers it is not a lag issue.
8. Target latency: the call chain `PlayerOverlayController.show` -> `gate.playerDidAppear()` -> `apply` -> `onStateChange` -> `gateStateDidChange` -> `terminateAll()` runs synchronously on the main thread BEFORE `buildPanel()`/`panel.makeKeyAndOrderFront`. SIGTERM to a Python process with default disposition and to ffmpeg takes effect in single-digit ms; measured on Linux: whole tree dead ~50-100 ms including enumeration. Budget: <300 ms to "no yt-dlp/ffmpeg process exists".
9. Manual verification on the Mac (acceptance): start a download in-window with several items, press play on a video, run `pgrep -fl 'yt-dlp|ffmpeg'` within 300 ms -> empty; `ls` the channel `videos/` folder -> `.part` / `.fNNN` files still present; close the player, wait 120 s -> downloads restart and progress continues from the .part; kill-test mid-merge by starting playback when a "[Merger]" line is the last log line -> after resume the file completes, no `*.temp.*` leftover, ffprobe of the result passes.

### 4.4 (e) Settings fields, bridge messages and events

`Models/AppSettings.swift` — add (tolerant, identical pattern to existing keys; CodingKeys + decode + encode + init defaults):

| Key | Type | Default | Decode rule |
|-----|------|---------|-------------|
| `downloadScheduleEnabled` | Bool | true | `(try? decodeIfPresent(Bool))` ?? true |
| `downloadWindowStartMinute` | Int | 1380 (23:00) | |
| `downloadWindowEndMinute` | Int | 240 (04:00) | After decoding both: `if DownloadWindow(startMinute:endMinute:) == nil { reset BOTH to 1380/240 }` |
| `keepAwakeWhileQueued` | Bool | true | |
| `minFreeDiskGB` | Int | 5 | clamp to 1...500, default 5 on garbage |
| (computed) `downloadSchedule: DownloadSchedule` | | | not stored; builds from the three keys |

Existing blobs lack all four keys: they must decode to the defaults (test 22). Older builds ignore unknown keys (rollback safe, same property documented in AppSettings.swift:39-45).

`AppSettings.bridgePayload()` (BridgeEventEmitter.swift:417-427) adds the five keys. `WebUI/src/types.ts` `AppSettings` (lines 44-50) gains optional `downloadScheduleEnabled?: boolean; downloadWindowStartMinute?: number; downloadWindowEndMinute?: number; keepAwakeWhileQueued?: boolean; minFreeDiskGB?: number`; `store.ts` initial `settings` (lines 22-27) gets the defaults.

JS -> Swift: reuse `saveSettings` (LocalTubeBridge.swift:684-703), no new message type needed. Add keyed reads with validation: schedule bool; window minutes must both be Int in 0..<1440 AND differ — otherwise ignore BOTH and `emitToast("Start and end time must be different.", kind: "warning")`; `minFreeDiskGB` in 1...500. After `SettingsService.save`, call `appState.downloadGate.configure(settings: appState.settings)` and `emitter.emitSettingsUpdated`. (Settings.tsx `handleSave` sends `{...settings, ...local}`; add the new keys to `EditableSettings`/`pickEditable` at Settings.tsx:79-86.)

Swift -> JS: new event `downloadGateChanged` AND the same object under key `downloadGate` inside `bridgePayload()` (so `getState`/launch carry it; store.ts `stateUpdate` spreads unknown keys, store.ts:112-135):

```
downloadGate: {
  kind: "open" | "outsideWindow" | "watching" | "libraryUnavailable" | "dependencies" | "lowDisk",
  reason: string,                 // English fallback (DownloadGateState.reason)
  closesAt?: ISO8601,             // kind == open and schedule enabled
  opensAt?: ISO8601,              // kind == outsideWindow
  nextOpensAt?: ISO8601,          // ALWAYS present when schedule enabled (so "watching" can still say "next window 11 PM")
  graceEndsAt?: ISO8601,          // while the post-video grace is running
  scheduleEnabled: boolean, windowStartMinute: number, windowEndMinute: number,
  pending: number, active: number,
  missing?: string[], freeBytes?: number, neededBytes?: number
}
```
Mirror in `types.ts` (BridgeEvent union near line 225: `| { type: 'downloadGateChanged'; payload: DownloadGateInfo }`; `AppState.downloadGate?: DownloadGateInfo`) and `store.ts` `applyBridgeEvent`: `case 'downloadGateChanged': return { ...app, downloadGate: event.payload }`. Emit on every `onStateChange`, on queue count changes (debounced 1 s) and on settings changes. Do NOT send progress per tick; `downloadProgress` stays as is.

UI placement (copy strings; hierarchy follows LocalTube_Parameters.md ten-foot rules — status is secondary text, no new banners for kids):
- Library header (Library.tsx:241-257): when `activeDownload` is absent and `pendingDownloadCount > 0` and `appMode == 'editor'` show one muted line: `"12 videos waiting - downloads start at 11:00 PM"`; when watching: nothing (the header is hidden under the player anyway). Viewer mode shows nothing new.
- Settings > Downloads (Settings.tsx:255-290): toggle "Only download at night" (on), two time inputs "From 11:00 PM" / "Until 4:00 AM" (`<input type=time>` -> minutes), live status line from `downloadGate.reason`, toggle "Keep this Mac awake while videos are waiting" (on), and a muted help line: "Downloads never run while a video is playing. A sleeping Mac cannot download — leave it plugged in; LocalTube keeps it awake while videos are waiting." Disk threshold goes under an "Advanced" disclosure.

### 4.5 (d) Who owns the timer and the wake/clock notifications

- `DownloadGate` owns the single boundary+heartbeat `Timer` and the grace-end transition (all pure Foundation; unit-testable with an injected clock; tests call `reevaluate` instead of waiting).
- `AppDelegate` owns every OS notification observer (AppKit/NSWorkspace is not compilable on Linux and keeping them in one place keeps the core portable) and forwards to `gate.reevaluate(reason:)`:
  - `NSWorkspace.shared.notificationCenter`: `NSWorkspace.didWakeNotification` -> `reevaluate("wake")` plus `appState.refreshLibraryFolderAvailability()` (an external drive may have vanished while asleep); `NSWorkspace.willSleepNotification` -> `suspendActiveDownloads` is NOT needed (the kernel freezes everything; on wake the sockets are dead and yt-dlp fails/stalls) so instead on `didWake` call `downloadService.restartActiveDownloadsAfterWake()` = for each `.active` item `pauseRequested = true; terminateAll()` then let `processNext()` respawn (clean resume instead of waiting up to 10 min for the stall watchdog). Also `NSWorkspace.screensDidWakeNotification` is not needed.
  - `NotificationCenter.default`: `.NSSystemTimeZoneDidChange`, `.NSSystemClockDidChange`, `.NSCalendarDayChanged` -> `reevaluate`. REMOVE the current midnight auto-sync (AppDelegate.swift:125-143) and replace by `gate.onWindowOpened = { autoSyncSourceChannels(reason: "window opened") }` so the daily check happens at the start of whatever window the parent configured (it equals midnight only by accident of the default).
  - Launch: after `bootstrapAppState` (AppDelegate.swift:327-368) call `appState.downloadGate.configure(settings:)` (so the very first `resumePendingDownloads` is already gated correctly), after `loadLibrary` + `refreshLibraryFolderAvailability` call `gate.start()`.
- `AppDelegate` also owns the power activity (`PowerActivityController`, section 5.d) driven by `gate.onStateChange` + queue count.
- `PlayerOverlayController` calls `gate.playerDidAppear()` as the FIRST statement of `show()` after the `isPlayable` guard (line 47), and `gate.playerDidDisappear()` in `dismiss()` (line 253) — the single funnel reached by `hide()` (Esc, back button, `stopPlayer`) and by `advanceOrDismiss()` (end of video, mode `.exit`/end of queue).

### 4.6 What "watching" means — complete enumeration of player paths

Only ONE live player exists: the native `PlayerPanel` driven by `PlayerOverlayController`. Verified by grep:
- Start: `LocalTubeBridge.handlePlayVideo` (LocalTubeBridge.swift:352-391) -> `playerOverlayController?.show(...)` at :390 (the only call site of `show`). It returns early (no player, so NOT watching) when the file is missing (:361-374, which instead calls `markVideoMissing` -> `enqueue`) and `show()` itself returns early when `!video.isPlayable` (PlayerOverlayController.swift:47).
- Stay: `playNext(_:state:)` (:88-92) reuses the panel (watching continues, no gate call); `show()` while already visible (switch video) is idempotent.
- End: `hide()` (:105-108: `playerState.stop()` + `dismiss()`), reached from `PlayerPanel.onClose` (Esc, :132/:303), the overlay back button (:146), `LocalTubeBridge.handleStopPlayer` (:393-395); `advanceOrDismiss()` (:201-212) -> `dismiss()` directly (NO `state.stop()`, so `PlayerState.currentVideo` stays non-nil and the ended AVPlayerItem stays loaded — SD-06). `dismiss()` (:253-266) is the single funnel. `deinit` (:268) irrelevant (controller lives with the window); `windowWillClose` terminates the app.
- Paused video: `PlayerState.togglePlayPause` (:75-83) pauses but the panel stays -> STILL watching (decision confirmed). Controls even stay visible while paused (PlayerState.swift:119-125), i.e. the product treats a paused panel as "a child is in the middle of a video".
- Dead/second paths that are NOT players and need no hook: `WebUI/src/screens/PlayerScreen.tsx` (rendered only when `window.__playerMode` is set — main.tsx:7-14 — and Swift never sets it; `window.LocalTubePlayer` is never injected), `Views/Viewer/ViewerRootView.swift` + `Player/VideoPlayerView.swift` `VideoPlayerView`/`NativePlayerView` (only reachable from `ContentRootView`, which nothing instantiates). If anyone revives them they would bypass the gate -> delete them or hook `playerDidAppear/Disappear` (SD-16).
- Hysteresis: acquire = immediate, release = +120 s (`WatchingTracker.graceSeconds`). This covers "child finishes a video and picks another within a minute or two", quick re-open, and the gap during `advanceOrDismiss` -> new `show()`. Rationale for 120 s: a yt-dlp resume costs ~3-8 s of CPU/network re-extraction, so thrashing between videos is the thing to avoid; a longer grace delays catch-up for no benefit. Constant, not a user setting.
- `PlaybackIdlePolicy` (REQUIRED, SD-07), pure type in Models/: 
  ```swift
  struct PlaybackIdlePolicy: Sendable {
      var pausedDismissAfter: TimeInterval = 20 * 60      // paused, no input
      var stillWatchingAfterAutoAdvances = 3              // consecutive end-of-video advances/loops with no input
      var stillWatchingTimeout: TimeInterval = 10 * 60
      enum Decision: Equatable { case keep, askStillWatching, dismiss }
      func decide(isPlaying: Bool, secondsSinceInput: TimeInterval,
                  autoAdvancesSinceInput: Int, askingStillWatchingFor: TimeInterval?) -> Decision
  }
  ```
  `PlayerOverlayController` runs a 30 s timer while the panel is visible; input = `PlayerPanel.keyDown` / `mouseDown` (PlayerOverlayController.swift:294-315) and the SwiftUI overlay's hover/tap; counts `advanceOrDismiss` -> `playNext` and `.repeatOne` loops. `.dismiss` calls `hide()` so resume position is saved by `PlayerState.stop()`.

### 4.7 (f) Failure modes and how the design handles each

| Scenario | Behaviour |
|----------|-----------|
| App launched 23:30 with a persisted queue | `bootstrapAppState` -> `gate.configure` (state `.open`), `loadLibrary`, `resumePendingDownloads` -> `enqueue` -> `processNext` consults `evaluateNow()` = open -> downloads start; `.part` files resume. |
| App launched 09:00 with a queue | `.closedOutsideWindow(opensAt: tonight 23:00)`. `resumePendingDownloads` still enqueues (so the UI shows "N waiting"), `processNext` returns immediately, nothing spawns. Auto-sync at launch (a list fetch) is allowed (class B, not watching). Timer is armed for 23:00 (heartbeat 60 s). Keep-awake activity is held (if enabled) so the Mac does not idle-sleep with a backlog. |
| Mac asleep through the whole window | Nothing can run; on wake `gate.reevaluate("wake")` -> `.closedOutsideWindow(next night)`; queue is untouched and persisted (`.queued` in DB). Strict by owner rule: no catch-up outside the window. If it wakes at 02:00 the gate opens immediately. Mitigation is keep-awake-while-queued; document `pmset repeat wakeorpoweron` for admins who want a guaranteed wake (needs sudo; not done by the app). |
| Mac sleeps mid-download | On wake `restartActiveDownloadsAfterWake()` terminates the tree and requeues, replacing the 10-min stall wait. |
| Video playing when the window opens | `.pausedWatching` outranks the window; nothing starts at 23:00. When the player closes + 120 s, `onStateChange(.pausedWatching -> .open)` starts downloads. If the player is left up overnight, `PlaybackIdlePolicy` dismisses it (20 min paused / "Still watching?" after 3 unattended advances). |
| Video starts mid-merge | `playerDidAppear` -> `.pausedWatching` -> `terminateAll()` kills yt-dlp AND the ffmpeg child (tree). Final file never half-written (merge writes `*.temp.mp4` then renames). On resume yt-dlp sees complete format files and re-merges. Leftover `*.temp.*` is overwritten by ffmpeg `-y`; `verify()` reports it as partial/orphan only if the video never completes. |
| Window closes mid-download | `.closedOutsideWindow`: downloading items are terminated at the boundary (<= 1 s late with the activity held; <= 60 s late worst case via heartbeat), `.merging/.finalizing` items get <= 120 s to finish, everything returns to `.waiting`/`.queued` with progress kept; resume next window. |
| Clock manipulated / timezone travel / DST | Verdict is a pure function of `now()` + `Calendar.autoupdatingCurrent`; `NSSystemClockDidChange`/`TimeZoneDidChange` force re-evaluation; heartbeat bounds staleness at 60 s. It is intentionally not a security boundary: the window follows the wall clock. A parent changing the Mac's clock (admin password required in macOS) can open the window; accepted. |
| Player/gate input desync (show twice, hide twice) | Idempotent booleans, not counters. `dismiss()` is the sole release funnel. |
| Library folder vanishes mid-session | `AppState.refreshLibraryFolderAvailability` (:179-191) feeds `gate.setLibraryAvailable`; `.pausedLibraryUnavailable` kills active downloads (they would fail with I/O errors otherwise) and, because `onStateChange -> .open` calls `processNext()`, resumes when the folder returns — also fixes the strand in SD-09. The AppDelegate 5 s folder poll today starts only at launch/midnight (:101-108, :133-137), not when the folder disappears mid-session: also start polling from the gate transition. |
| yt-dlp/ffmpeg missing | `setDependencies(.missing([...]))` after each `checkAll` (AppDelegate.swift:73-76, LocalTubeBridge.swift:783-785). `.unknown` (check skipped) never blocks; a launch failure still surfaces through `launchFailedExitCode`. |
| Disk nearly full | `freeBytes` via `FileManager.attributesOfFileSystem(forPath:)[.systemFreeSize]` of the library root, refreshed before each item start and every 5 min; `< minFreeDiskGB` -> `.pausedLowDisk` (kills active, keeps queue) so a full disk can never corrupt a mux. |
| Crash/force-quit during download | Orphaned yt-dlp/ffmpeg keep running (SD-14). Add launch-time sweep (5.e) so the resumed download cannot race an orphan on the same `.part`. |
| Sparkle prompt during viewing | 5.g. |

---------------------------------------------------------------------------------------------------

## 5. Classification of every subprocess / network / heavy-I/O site

Legend: **A** = download-class: MUST be gated by BOTH watching and the window, killable on watch start. **B** = may run at any hour (manual "check for new videos" must keep working) but MUST NOT START while watching; either killable or low-priority. **C** = cheap, anytime.

| Site (file:line) | What it does | Class | Justification / required change |
|---|---|---|---|
| DownloadService.downloadVideo yt-dlp stream (DownloadService.swift:320) | download + ffmpeg mux, up to 4 parallel | **A** | The lag source. Gate in `processNext`, killable via `item.processes`. |
| DownloadService.fetchVideoTitle (:521-537, called :283) | yt-dlp --skip-download, Python start + network, 90 s timeout | **A** | Part of the download job; today uncancellable (SD-05). Pass `registry`, add checkpoint. |
| DownloadService.extractDuration ffprobe (:425-434, called :373) | local read, <1 s typical, 60 s timeout | A-finalize | Allowed to finish (bounded); reduce timeout to 15 s; registry so quit/cancel still reaps it. |
| ThumbnailService.extract fallback in downloadVideo (:398) | ffmpeg 1 frame | A-finalize | Same as above. |
| DownloadService.refreshThumbnails (:474-517) | yt-dlp per video, 30 s each, network | **A** if revived | DEAD CODE: no callers anywhere (SD-15). Delete, or if revived require `gate.evaluateNow().allowsDownloads`. |
| ChannelSyncService.fetchVideoList (ChannelSyncService.swift:21-32) via AppState.syncChannel (AppState.swift:418-517) | `yt-dlp --flat-playlist` of a whole channel, up to 180 s, CPU-heavy Python | **B** | Owner: manual check anytime. Callers: manual `handleSyncChannel` (LocalTubeBridge.swift:707), add-channel auto-sync (:566-576), `autoSyncSourceChannels` at launch and window-open. Rules: never START while `gate.isPlayerVisible`/watching (auto-sync defers until grace ends; a manual sync from the UI is by construction not during playback); run with `background: true` (taskpolicy -b + QoS). In-flight sync is NOT killed on watch start (a killed sync would write a bogus `lastSyncError`); it is bounded by its 180 s timeout and low priority. Enqueue inside sync is harmless (gated). |
| ChannelBannerService.fetchAndDownload (AppState.swift:503) | yt-dlp dump-json + URLSession download, first sync only | **B** | Small; background priority; skip while watching. |
| ChannelResolverService.resolve/fetchVideoURLs/extractChannelId (ChannelResolverService.swift) | yt-dlp network | **B** | Only reachable from the legacy SwiftUI NewChannelFlow/AddVideosView (not in the live WebUI path). If wired later: B. |
| DependencyService.checkAll (DependencyService.swift:49-60) | 3 short processes (`python3 --version`, `which`) | **C** | Cheap; but see SD-17 (CLT prompt) and SD-10. |
| DependencyService.installMissing (:62-91) | `brew install` x3, heavy network/CPU | **A-watching** | Admin-initiated; unreachable from the bridge today (only the dead SwiftUI DependencyCheckView calls it). If exposed: refuse while watching; window not required (admin intent). |
| LibraryMaintenanceService.verify -> scanFilesystem (LibraryMaintenanceService.swift:183-303, :368-501) | readdir + stat of every channel dir; NO hashing (verified), detached `.utility` | **B** | Read-only metadata I/O; do not START while watching (launch/recheck/menu/bridge all go through `verify`). Add `guard !gate.isPlayerVisible` -> return `lastScanResult` + toast "Will scan after the video". |
| Thumbnail regeneration loop (LibraryMaintenanceService.swift:305-340) | sequential ffmpeg per video (decodes first second) | **B** | Check `gate.isPlayerVisible` before EACH item (`while watching { await sleep 5 s }`), run `background: true`. |
| LibraryMaintenanceService.relocate (:564+, move across volumes) | heavy file I/O + DB snapshot | **B (admin)** | Refuse to START while watching (admin PIN flow and a player cannot normally coexist, but `playVideo` is reachable from the queue tray). |
| DatabaseService.backupDatabase (DatabaseService.swift:60-90) | SQLite online backup, only before migration/relocation | **C** | Rare, small. |
| deleteFiles / deleteFolder (LibraryMaintenanceService.swift:766-830) | Trash/remove | **C** | User-initiated admin action; light. |
| AppDelegate folder poll timer (AppDelegate.swift:145-162) | `isDirectory` stat every 5 s while unavailable | **C** | Trivial. |
| BridgeEventEmitter.emit of progress/state (BridgeEventEmitter.swift:16-53, :283-354) | main-thread JSON + base64 + JS eval; full state ~1.5 MB for 300 videos (comment at :120-122) | **B (heavy main-thread)** | While the panel is up the WebView is hidden: defer `downloadProgress` and coalesce `stateUpdate` while `gate.isPlayerVisible`, flush ONE `stateUpdate` in `playerDidDisappear`. Always let small diffs (`nowPlayingChanged`, `playlistVideosUpdated`, `autoPlaybackModeChanged`, `toast`) through. (SD-08) |
| Sparkle scheduled check (AppDelegate.swift:22-23, package_app.sh:65-67) | appcast fetch (small), may present UI | **B (UI)** | Do not present while watching (5.g). Update zip download/install is user-initiated only (`SUAutomaticallyUpdate` unset = NO). |
| PlayerState periodic observer / AVPlayer / thumbnail scheme handler | playback itself | **C** | Not background work. |

### 5.d Power activity (`PowerActivityController`, AppDelegate or a small class in State/)
Pure decision (testable): `func desired(state: DownloadGateState, pending: Int, keepAwakeSetting: Bool) -> Bool`:
`pending > 0 && state is one of {.open, .pausedWatching (cheap: the player already holds a display assertion), .closedOutsideWindow when keepAwakeSetting}`; false for `.pausedLibraryUnavailable/.pausedDependencies/.pausedLowDisk` (cannot progress; let the Mac sleep) and when `pending == 0`.
Apply: on true `activity = ProcessInfo.processInfo.beginActivity(options: [.background, .idleSystemSleepDisabled], reason: "LocalTube: downloading queued videos")`; on false `endActivity(activity); activity = nil`. Recompute on `onStateChange`, queue count change (observe `pendingDownloadCount` via the existing queue mutation points / 1 s debounce), and settings change. Rationale for holding while `.closedOutsideWindow`: otherwise the Mac idle-sleeps at 21:30 with a backlog and never reaches 23:00 (the owner's "airtight" concern). It costs idle power only while videos are waiting, and is a toggle. Not held when the queue is empty (task statement's "only while work exists").

### 5.e Orphan sweep (SD-14)
At launch, before `resumePendingDownloads`: `ShellRunner.sweepOrphanedChildren(libraryRoot:)` — find processes with ppid == 1 whose executable basename is yt-dlp/ffmpeg/ffprobe/python* and whose argv contains the library root path (Darwin: `proc_listallpids` + `proc_pidinfo`/`sysctl KERN_PROCARGS2`; fallback `pgrep -f`), SIGTERM then SIGKILL. Log how many were killed.

### 5.g Sparkle hardening (small)
- `AppDelegate` conforms to `SPUUpdaterDelegate` and `SPUStandardUserDriverDelegate`; construct `SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)`.
- `var supportsGentleScheduledUpdateReminders: Bool { true }`; `standardUserDriverShouldHandleShowingScheduledUpdate(_:andInImmediateFocus:)` returns `false` while `gate.isPlayerVisible` (or always false and instead emit a toast / Settings badge "Update available"); `updater(_:mayPerform:)` throws while watching so a scheduled check is simply skipped.
- Info.plist (package_app.sh:65-67): add `SUScheduledCheckInterval = 21600` (6 h) so a check suppressed while watching is retried soon; keep `SUAutomaticallyUpdate` unset (no silent install while a child is watching); optionally add `LSAppNapIsDisabled` (knowledge: Launch Services key) — not required because the activity assertion handles the working case.

---------------------------------------------------------------------------------------------------

## 6. Findings

Severity: critical / high / medium / low. Effort S/M/L.

**SD-01 (critical, M) No download gate of any kind.**
Location: DownloadService.swift:53-78, 179-251; AppDelegate.swift:115; LocalTubeBridge.swift:185, 434, 645.
Evidence: `enqueue` always ends in `await processNext()` (:77); `processNext` fills `maxConcurrent = 4` slots (:35, :195) with only the library-folder guard (:185-193). Callers at any hour: `resumePendingDownloads` at launch (AppDelegate.swift:115), sync results (`syncChannel` -> `enqueue`, AppState.swift:488), `requeueMissingAndFailed` (:522-548), add URLs (LocalTubeBridge.swift:645), retry, Verify -> `markVideoMissing` (AppState.swift:344-353), and `handlePlayVideo` for a missing file (LocalTubeBridge.swift:361-373) which starts a download at the moment someone tries to watch.
Fix: `DownloadGate` + `processNext` guard + `gateStateDidChange` (4.2/4.3).

**SD-02 (critical, S) Nothing connects playback to downloading; no process priority.**
Location: PlayerOverlayController.swift:46-85 (no call outside the player), ShellRunner.swift:284-308 (`makeProcess` sets environment only: no `qualityOfService`, no taskpolicy).
Evidence: grep for `qualityOfService|setpriority|taskpolicy|beginActivity` over Sources/ returns nothing. 4 yt-dlp + 4 ffmpeg run at default priority against AVPlayer reading the same disk.
Fix: `playerDidAppear()` at top of `show()`; `background: true` option in ShellRunner.

**SD-03 (high, M) Termination kills only the direct child; yt-dlp's ffmpeg survives as an orphan.**
Location: ShellRunner.swift:249-258 (`forceTerminate`: `process.terminate()` + `kill(pid, SIGKILL)` on that one pid), used by cancel (DownloadService.swift:93,106), stall watchdog (ShellRunner.swift:237), timeout (:122), quit (AppDelegate.swift:184).
Evidence: yt-dlp has no SIGTERM handler (yt_dlp/__init__.py) so Python dies instantly without terminating its subprocess; the merge ffmpeg is a separate process in the same process group (Foundation `Process` offers no setpgid). The comments at ShellRunner.swift:99-101 and :199-205 already acknowledge a lingering ffmpeg holding the pipes, and the 15 s `gate.force()` merely stops WAITING for it. Effects: after cancel/stall/quit/pause an ffmpeg keeps writing `<base>.temp.mp4` and burns I/O during playback; a resumed yt-dlp starts a second ffmpeg writing the same temp path (two writers, then `os.rename` onto the final name) -> a corrupt file that is then marked `.ready` (the integrity check only tests existence, DownloadService.swift:368).
Fix: `ShellRunner.terminateTree` + `ProcessRegistry` (4.3); Darwin `proc_listchildpids`, Linux `/proc` scan (verified working, whole tree dead ~100 ms). Replace every `forceTerminate` call.

**SD-04 (high, S) A terminated download is classified as a failure.**
Location: DownloadService.swift:352-364 (`default: nonZeroExit`), :229-244 (catch only special-cases `.cancelled`).
Evidence: SIGTERM -> `terminationStatus` 15 -> `.nonZeroExit(15, "yt-dlp download failed")` -> `item.state = .failed`, video `.error`, `eventHandler(.error)` + `emitStateUpdate` (AppDelegate.swift:360-362). For a gate pause that would flip every active video to Error and show failure UI each time a child presses play; `requeueMissingAndFailed` would then also re-try them on the next sync.
Fix: `item.pauseRequested` flag set before terminating and honoured in the catch (4.3 step 4).

**SD-05 (high, M) Title fetch, ffprobe and fallback thumbnail cannot be stopped.**
Location: DownloadService.swift:283, 373, 398 -> `ShellRunner.run` (ShellRunner.swift:49-142).
Evidence: `run` holds the `Process` privately; the timeout task is the only killer; `Task` cancellation of the caller is not propagated (no `withTaskCancellationHandler`). Title fetch is the first step of every download (90 s timeout) so a gate pause during it would leave a yt-dlp (Python start, network) running while a video plays.
Fix: `registry:` parameter on `run`, plus `withTaskCancellationHandler { ... } onCancel: { registry.terminateAll() }`.

**SD-06 (high, S) `PlayerState.currentVideo` is not a valid "watching" signal.**
Location: PlayerOverlayController.swift:201-212 -> `dismiss()` (:253-266) never calls `state.stop()`; `currentVideo = nil` happens only in `PlayerState.stop()` (PlayerState.swift:107).
Evidence: after natural end with mode `.exit`, the panel is ordered out but `currentVideo` stays set and the ended item stays loaded. A gate derived from player state would stay "watching" forever.
Fix: derive from the panel lifecycle: `playerDidAppear()` in `show()`, `playerDidDisappear()` in `dismiss()` (single funnel).

**SD-07 (high, M) A panel can stay up indefinitely, which would silently disable downloading under the new rule.**
Location: PlayerOverlayController.swift:221-251 (`.repeatOne` returns the same video; `.random` never returns nil with >1 playable), PlayerState.swift:75-83 and :119-125 (pause keeps controls and panel), no idle logic anywhere in Player/ or Bridge/.
Evidence: nothing ever dismisses the panel except user input or end-of-sequence. On a TV left on, "watching" is true all night; with the owner's rule, zero downloads, zero error. This is the biggest operational risk of the feature.
Fix: `PlaybackIdlePolicy` (4.6).

**SD-08 (medium, M) Download-driven main-thread and WebView load.**
Location: DownloadService.swift:337-351 (a `Task { @MainActor }` hop per yt-dlp output line before the 0.5 s throttle test, up to 4 processes), :346-350 (`updateVideo` + `eventHandler(.progress)` -> JS eval), AppDelegate.swift:359-363 (`emitStateUpdate` after EVERY completed/error), WebWindowController.swift:198-207 (two full `emitStateUpdate` per channel sync, i.e. 2 x channels at launch/midnight).
Evidence: `bridgePayload()` serialises the whole library (BridgeEventEmitter.swift:283-354; the file's own comment: ~1.5 MB for 300 videos), base64s it and `evaluateJavaScript`s it on the main thread (:16-53), the same thread that feeds AVPlayerView's periodic observer. Even after the gate stops downloads while watching, completions/syncs that race a playback start, and the unthrottled hops, are avoidable jank.
Fix: parse + time-throttle in the readability handler (lock-protected timestamp) and hop only when it will be applied; `BridgeEventEmitter` defers `downloadProgress` and coalesces `stateUpdate` while `gate.isPlayerVisible`, flushing once on dismiss.

**SD-09 (high, S) `enqueue` returns before `processNext`, so waiting items can strand; nothing triggers `processNext` when conditions improve.**
Location: DownloadService.swift:59 (`if ... contains(videoId) { return }`) before :77 (`await processNext()`); `processNext` only runs from `enqueue` (new items) and the tail of a finishing Task (:248).
Evidence: items enqueued while the folder is unreachable stay `.waiting` (processNext returns at :185-193). When the folder returns (`startLibraryServices`, AppDelegate.swift:115, or `handleRecheckLibraryFolder`, LocalTubeBridge.swift:185), `resumePendingDownloads` calls `enqueue` for each queued video, each hits the :59 early return, and `processNext` is never called -> stuck until an unrelated new `enqueue`. The AppDelegate poll starts only at launch/midnight (:101-108, :133-137), not on a mid-session drive loss, so this is reachable. Same strand would hit a closed gate unless the gate calls `processNext` on open (it does in the design).
Fix: `enqueue` early-return path must `await processNext()`; gate `onStateChange -> .open` calls `processNext()`.

**SD-10 (medium, S) A naive `dependenciesOK` input would block downloads forever; ffprobe is never checked.**
Location: DependencyService.swift (`DependencyStatus` defaults all false; `allSatisfied` requires python3 && ytDlp && ffmpeg), AppDelegate.swift:73-76 (status only populated when `settings.checkDepsOnLaunch`), AppState.swift:115.
Evidence: with `checkDepsOnLaunch == false` the status stays `{false,false,false}`. `checkFfmpeg` tests only `ffmpeg`, yet `extractDuration` needs `ffprobe` (DownloadService.swift:425-434) and silently returns 0 on failure (:433), so duration is stored as 0.
Fix: tri-state `DependencyHealth` (`.unknown` never blocks); python3 is not needed by the pipeline (yt-dlp brings its own interpreter or shebang) so only ytDlp/ffmpeg/ffprobe feed the gate; add ffprobe to `checkAll`.

**SD-11 (medium, S) Background maintenance runs regardless of playback.**
Location: LibraryMaintenanceService.swift:305-340 (thumbnail regeneration loop: sequential ffmpeg, no yield), :183-303 (`verify`, started from launch, recheck, menu, bridge).
Evidence: after a library move or a mass thumbnail loss the loop can run hundreds of ffmpeg decodes back to back; nothing checks playback.
Fix: class-B rules in section 5.

**SD-12 (low, S) Sparkle can present a scheduled alert at the wrong time.**
Location: AppDelegate.swift:22-23 (nil delegates), package_app.sh:65-67.
Evidence: Sparkle docs: scheduled alerts are favoured when the app just launched / system idle and no display-sleep assertion is held (a paused AVPlayer holds none). An "Install & Relaunch" click would end playback.
Fix: 5.g.

**SD-13 (medium, M) No sleep/wake/timezone/clock handling and no power assertion.**
Location: AppDelegate.swift (only `.NSCalendarDayChanged`, :127); grep finds no `beginActivity`, no NSWorkspace observers.
Evidence: a Mac that idle-sleeps never reaches 23:00; after wake, active yt-dlp sockets are dead and the 10-min stall watchdog (DownloadService.swift:44) is the only recovery; DST/timezone changes would go unnoticed by any schedule.
Fix: 4.5 + 5.d.

**SD-14 (medium, M) Orphaned yt-dlp/ffmpeg after a crash or force quit race the resumed download.**
Location: AppDelegate.swift:180-186 (graceful quit only); SingleInstanceGuard.swift (graceful `terminate()` of a previous instance); no sweep at launch.
Evidence: AUDIT P12 covers `applicationWillTerminate`. A crash/SIGKILL of LocalTube leaves children (not killed with the parent) downloading, possibly during a movie, and writing the same `.part` that the relaunch resumes.
Fix: 5.e launch sweep.

**SD-15 (low, S) `refreshThumbnails` is dead code with an inaccurate doc comment.**
Location: DownloadService.swift:471-517 ("Called after a channel sync" — zero callers, grep-verified).
Fix: delete, or gate as class A if revived.

**SD-16 (low, S) Dead alternative player paths could bypass the gate if revived.**
Location: WebUI/src/screens/PlayerScreen.tsx:296 + main.tsx:7-14 (`window.__playerMode` never set by Swift; `LocalTubePlayer` never injected); Views/ContentRootView.swift + Views/Viewer/ViewerRootView.swift + `VideoPlayerView` (unreferenced tree; only `PlayerControlsOverlay` is live).
Fix: delete, or document that a new player must call `playerDidAppear/Disappear`.

**SD-17 (low, S) `/usr/bin/python3 --version` at launch can raise the Xcode Command Line Tools install dialog on a Mac without CLT.**
Location: DependencyService.swift `checkPython3` (called by `checkAll` at AppDelegate.swift:74). Unverified here (knowledge of macOS' python3 stub behaviour). Python is not required by the pipeline.
Fix: drop python3 from required dependencies / check via `which` only.

**SD-18 (medium, S, cross-ref pipeline teammate) Permanently failing videos are retried on every sync and every launch.**
Location: AppState.swift:543-546 (`requeueMissingAndFailed` retries every `.error` video), called from each `syncChannel` (:496), which runs at launch and window open.
Evidence: private/removed videos burn a title fetch + yt-dlp spawn each window and re-appear as new errors; with a 5-hour window this competes with real work. Suggest attempt counter + backoff (outside this domain; flagged for the pipeline owner).

---------------------------------------------------------------------------------------------------

## 7. Recommendations (implementation order)

P0 (must ship for the owner's requirement)
1. R1 `DownloadWindow`/`DownloadGateEvaluator`/`WatchingTracker` + tests 1-21 (Models/DownloadSchedule.swift, Scripts/linux-tests/DownloadScheduleTests.swift).
2. R2 `DownloadGate` (State/DownloadGate.swift) + `AppState.downloadGate` wiring (`setup()`, `refreshLibraryFolderAvailability`).
3. R3 ShellRunner process-tree termination + `ProcessRegistry` + `registry:`/`background:` params + test 23.
4. R4 DownloadService consumption (4.3), including the SD-04 catch rewrite and the SD-09 `enqueue` fix.
5. R5 Player hooks (`show()` first line, `dismiss()`), `PlaybackIdlePolicy`.
6. R6 AppSettings fields + saveSettings validation + `downloadGate` payload/event + WebUI types/store/Settings/Library status line.
7. R7 AppDelegate: NSWorkspace wake/sleep, TZ/clock observers, remove midnight observer in favour of `onWindowOpened`, `gate.configure/start` ordering.
P1
8. R8 `PowerActivityController` (keep-awake while queued), orphan sweep, emitter deferral while the player is visible, gate checks in thumbnail regen / verify / relocate / auto-sync, Sparkle hardening.
P2
9. R9 optional "Download now" admin override (runtime-only, cleared the next time a video starts) — NOT in the owner's request; default off; skip unless asked. Delete dead code (SD-15/16/17). Backoff for permanently failing videos (SD-18).

---------------------------------------------------------------------------------------------------

## 8. Checked and clean

- No hashing/checksumming anywhere in `LibraryMaintenanceService.verify`/`scanFilesystem` (only `fileExists`, `contentsOfDirectory`, `attributesOfItem` for orphan sizes); it already runs detached at `.utility` and single-flight (`isScanning`).
- `DatabaseService.backupDatabase` is only invoked before migrations and relocations (no periodic timer); SQLite online backup is consistent in WAL mode.
- The folder poll timer (5 s `isDirectory`) is trivial and only runs while unavailable.
- `ShellRunner` pipe draining/EOF gating/completion-once semantics (H1-H3 in AUDIT) are correct as read; the 15 s `gate.force()` and 10-min stall watchdog are sound and are left as the backstop for network stalls.
- `PlayerState.stop()` saves the resume position correctly and `show()` reuses one panel/observer (no observer accumulation).
- `AppSettings` tolerant decoding pattern is sound and extends cleanly (new keys default; unknown keys ignored by older builds).
- `LocalTubeBridge.handleSaveSettings` is already key-by-key validated and ignores `downloadFolderPath`; adding keys follows the same pattern.
- `autoSyncSourceChannels` is already sequential (one yt-dlp at a time), so launch/window-open sync never bursts processes.
- The thumbnail URL scheme handler and WKWebView are not background work.
- No auto-installing Sparkle behaviour is enabled (`SUAutomaticallyUpdate` unset).
- `PlayerOverlayController.show` has exactly one caller (`handlePlayVideo`), so the "watching starts here" hook has no bypass in the live app.
