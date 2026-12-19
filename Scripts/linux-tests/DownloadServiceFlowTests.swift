import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// End-to-end flow tests for the download engine (PLAN W5a) with REAL
// processes: a fake `yt-dlp` shell script (honours `-o`, prints
// "[download]  NN.N% of ..." lines, keeps a `.part`, spawns a child tree, and
// when released produces a real mp4 made with /usr/bin/ffmpeg), the real
// ffprobe for validation, a real temp SQLite database behind a LibraryStore
// and an AppState with an injected gate clock. Nothing touches Application
// Support or DatabaseService.shared: the process store is a temp file, free
// space is stubbed, tool paths are overridden.
//
// Scenarios: (a) gate closed starts nothing, (b) gate opens and the download
// runs to ready, (c) player opens mid-download, (d) resume after the grace on
// the SAME path, (e) pause during the title fetch, (f) window closes mid-
// download, (k) merge grace, (g) corrupt output, (h) failure kinds + retry
// policy + breaker, (i) delete mid-download, (j) never two processes per
// video, plus quit / wake / bulk enqueue / adoption / legacy classification.

// MARK: - Fixtures

private final class DSFClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ d: Date) { current = d }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
    func set(_ d: Date) { lock.lock(); current = d; lock.unlock() }
}

private let dsfUTC: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

private func dsfDate(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    dsfUTC.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

private func dsfFindTool(_ name: String) -> String? {
    ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        .map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

@MainActor
// The default is generous on purpose: on Linux a helper that exits at once (ffprobe, ffmpeg) can lose the
// pipe-EOF race in ShellRunner and only report at its 10-15 s safety net (see watchForMissedCompletion), so a
// loaded runner needs far more than a few seconds for "eventually" conditions. Kill-speed checks pass 0.5.
private func dsfWait(_ timeout: TimeInterval = 30, _ cond: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return cond()
}

/// Polls `cond`, then records one check (an autoclosure cannot contain `await`).
@MainActor
private func waitCheck(_ message: @autoclosure () -> String = "", _ timeout: TimeInterval = 30, file: StaticString = #file, line: UInt = #line,
                       _ cond: () -> Bool) async {
    let ok = await dsfWait(timeout, cond)
    check(ok, message(), file: file, line: line)
}

/// `DSF_ONLY=h,i` runs just those flow scenarios (debugging aid; unset = all).
private func dsfRun(_ tag: String) -> Bool {
    guard let only = ProcessInfo.processInfo.environment["DSF_ONLY"] else { return true }
    return only.split(separator: ",").contains(Substring(tag))
}

private func dsfSleep(_ seconds: TimeInterval) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

/// The fake yt-dlp. Behaviour is chosen by `$CTL/mode` at each start:
///   normal / zero / garbage / merge_slow / fail_permanent / fail_transient /
///   fail_env / slow_title
/// It records every start in `$CTL/starts.log` (the `-o` path), every pid
/// (itself, a `bash -c` child and that child's `sleep`) in `$CTL/pids`, and
/// title calls in `$CTL/titles.log`. A download counts up to 60 % writing the
/// percentage into `<out>.part`, then waits for `$CTL/finish`.
private let dsfFakeYtDlp = #"""
#!/bin/bash
CTL="__CTL__"
mode=$(cat "$CTL/mode" 2>/dev/null || echo normal)
echo $$ >> "$CTL/pids"
title=""
out=""
prev=""
for a in "$@"; do
  [ "$a" = "--skip-download" ] && title=1
  [ "$prev" = "-o" ] && out="$a"
  prev="$a"
done
if [ -n "$title" ]; then
  echo "title" >> "$CTL/titles.log"
  if [ "$mode" = "slow_title" ]; then
    sleep 30 &
    echo $! >> "$CTL/pids"
    wait
  fi
  echo "Fake Title"
  sleep 0.3   # exiting right after the last write can lose the pipe-EOF race in ShellRunner on Linux
  exit 0
fi
echo "$out" >> "$CTL/starts.log"
case "$mode" in
  fail_permanent)
    echo "ERROR: [youtube] xxxxxxxxxxx: Private video. Sign in if you've been granted access to this video" >&2
    sleep 0.4
    exit 1;;
  fail_transient)
    echo "ERROR: unable to download video data: HTTP Error 503: Service Unavailable" >&2
    sleep 0.4
    exit 1;;
  fail_env)
    echo "ERROR: unable to write data: [Errno 28] No space left on device" >&2
    sleep 0.4
    exit 1;;
esac
# A grandchild tree like yt-dlp -> ffmpeg.
bash -c 'sleep 300 & echo $! >> "$0"; echo $! > "$1"; wait' "$CTL/pids" "$CTL/sleep.$$" &
HELPER=$!
echo $HELPER >> "$CTL/pids"
pct=0
[ -f "$out.part" ] && pct=$(cat "$out.part")
while [ "$pct" -lt 60 ]; do
  pct=$((pct+10))
  echo "$pct" > "$out.part"
  printf '[download]  %d.0%% of 10.00MiB at 1.00MiB/s ETA 00:05\n' "$pct"
  sleep 0.2
done
printf '[download]  %d.0%% of 10.00MiB at 1.00MiB/s ETA 00:05\n' "$pct"
while [ ! -f "$CTL/finish" ]; do sleep 0.05; done
if [ "$mode" = "merge_slow" ]; then
  echo "[Merger] Merging formats into \"$out\""
  while [ ! -f "$CTL/mergedone" ]; do sleep 0.05; done
fi
case "$mode" in
  zero) : > "$out" ;;
  garbage) head -c 200000 /dev/urandom > "$out" ;;
  *) cp "$CTL/sample.mp4" "$out" ;;
esac
rm -f "$out.part"
# The helper must not outlive us holding the output pipes open.
kill "$(cat "$CTL/sleep.$$" 2>/dev/null)" 2>/dev/null
wait $HELPER 2>/dev/null
echo "[download] 100% of 10.00MiB in 00:01"
exit 0
"""#

@MainActor
private final class DSFlow {
    let dir: URL
    let root: String
    let ctl: String
    let clock: DSFClock
    let db: DatabaseService
    let defaults: UserDefaults
    let suiteName: String
    let appState: AppState
    let service: DownloadService
    let channel: Channel
    var events: [DownloadEvent] = []

    var gate: DownloadGate { appState.downloadGate }

    /// `open == true` starts the fake gate clock inside the 23:00–04:00 window.
    init(open: Bool, sampleMP4: String) async {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-dsf-\(UUID().uuidString)", isDirectory: true)
        root = dir.appendingPathComponent("library").path
        ctl = dir.appendingPathComponent("ctl").path
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: ctl, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(atPath: sampleMP4, toPath: ctl + "/sample.mp4")
        try? "normal".write(toFile: ctl + "/mode", atomically: true, encoding: .utf8)

        let script = dir.appendingPathComponent("fake-yt-dlp").path
        try? dsfFakeYtDlp.replacingOccurrences(of: "__CTL__", with: ctl).write(toFile: script, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)

        clock = DSFClock(open ? dsfDate(18, 23, 30) : dsfDate(18, 12, 0))
        db = DatabaseService(path: dir.appendingPathComponent("library.sqlite").path,
                             backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true))
        suiteName = "lt.test.dsf.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let c = clock
        let gate = DownloadGate(now: { c.now }, calendar: { dsfUTC }, graceSeconds: 120, heartbeat: 60)
        appState = AppState(library: LibraryStore(database: db, userDefaults: defaults), downloadGate: gate)
        service = appState.downloadService
        channel = Channel(displayName: "Flow", type: .custom, folderName: "flow")

        appState.settings.downloadFolderPath = root
        appState.setup()
        service.toolOverrides = DownloadToolOverrides(
            ytDlp: script, ffprobe: dsfFindTool("ffprobe"), ffmpeg: dsfFindTool("ffmpeg"))
        service.processStoreOverride = ActiveProcessStore(fileURL: dir.appendingPathComponent("active.json"))
        service.freeBytesProvider = { _ in nil }
        service.clock = { c.now }
        service.wakeSettleDelay = 0     // production default is 15 s (SC-2)
        service.eventHandler = { [weak self] e in self?.events.append(e) }

        await appState.library.load()
        appState.addChannel(channel)
        appState.downloadGate.configure(settings: appState.settings)
    }

    // -- control files --------------------------------------------------------

    func setMode(_ mode: String) { try? mode.write(toFile: ctl + "/mode", atomically: true, encoding: .utf8) }
    func touch(_ name: String) { FileManager.default.createFile(atPath: ctl + "/" + name, contents: Data()) }
    func lines(_ name: String) -> [String] {
        ((try? String(contentsOfFile: ctl + "/" + name, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }
    var starts: [String] { lines("starts.log") }
    var pids: [pid_t] { lines("pids").compactMap { pid_t($0) } }
    var anyAlive: Bool { pids.contains { ShellRunner.isProcessAlive($0) } }
    var allDead: Bool { !anyAlive }

    // -- library helpers --------------------------------------------------------

    @discardableResult
    func addVideo(ytId: String = "abcdefghijk", title: String? = nil) -> Video {
        let v = Video(channelId: channel.id, youtubeVideoId: ytId, title: title ?? "Video \(ytId)")
        appState.addVideo(v)
        return v
    }
    func video(_ id: UUID) -> Video? { appState.videoById(id) }
    func item(_ id: UUID) -> DownloadQueueItem? { appState.downloadQueue.last { $0.videoId == id } }
    func dbVideo(_ id: UUID) async -> Video? {
        await appState.library.flushPersistence()
        return (try? await db.fetchVideos(forChannelId: channel.id))?.first { $0.id == id }
    }
    var videosDir: String { channel.videosPath(rootFolder: root) }
    func filesOf(_ v: Video) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: videosDir)) ?? [])
            .filter { OutputNaming.belongsToVideo(fileName: $0, uuid8: OutputNaming.uuid8(of: v.id)) }
    }
    var errorEvents: Int { events.filter { if case .error = $0 { return true } else { return false } }.count }
    var pausedEvents: Int { events.filter { if case .paused = $0 { return true } else { return false } }.count }
    var completedEvents: Int { events.filter { if case .completed = $0 { return true } else { return false } }.count }

    /// Never leaves a process or a Task behind.
    func teardown() async {
        service.suspendAll(reason: "test teardown")
        for item in appState.downloadQueue { item.processes.terminateAll(grace: 0.2) }
        _ = await dsfWait(3) { self.appState.downloadQueue.allSatisfy { $0.task == nil } }
        for pid in pids where ShellRunner.isProcessAlive(pid) { kill(pid, SIGKILL) }
        await appState.library.flushPersistence()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }
}

// MARK: - Entry point

@MainActor
func runDownloadServiceFlowTests() async {
    // ---- pure pieces ------------------------------------------------------------
    suite("ProgressTracker: parsing, monotonic, capped, merge markers")
    checkEqual(ProgressTracker.parseProgress(from: "[download]  45.6% of 10MiB at 1MiB/s"), 0.456)
    checkEqual(ProgressTracker.parseProgress(from: "[download] 100% of 3.00MiB in 00:00:00"), 1.0)
    check(ProgressTracker.parseProgress(from: "[download] Destination: /x/y.mp4") == nil)
    check(ProgressTracker.parseProgress(from: "ERROR: 50% broke") == nil, "needs the [download] prefix")
    do {
        let t = ProgressTracker(minInterval: 0)
        let t0 = Date()
        checkEqual(t.consume("[download]  20.0% of x", now: t0)?.progress, 0.2)
        check(t.consume("[download]  10.0% of x", now: t0) == nil, "never goes backwards within an attempt")
        check(t.consume("[download]  20.0% of x", now: t0) == nil, "no repeat")
        checkEqual(t.consume("[download] 100% of x", now: t0)?.progress, ProgressTracker.maxDisplayedProgress, "capped below 100")
        let m = t.consume("[Merger] Merging formats into \"x.mp4\"", now: t0)
        check(m?.merging == true && m?.progress == nil)
        check(t.consume("[Merger] Merging formats into \"x.mp4\"", now: t0) == nil, "merge announced once")
        check(ProgressTracker.isMergeLine("[VideoRemuxer] Remuxing video from webm to mp4"))
        check(ProgressTracker.isMergeLine("[ExtractAudio] Destination: x.m4a"))
        check(ProgressTracker.isMergeLine("[FixupM3u8] Fixing MPEG-TS in MP4 container"))
        check(!ProgressTracker.isMergeLine("[download] Destination: x"))
        let fresh = ProgressTracker(minInterval: 0)
        checkEqual(fresh.consume("[download]  5.0% of x", now: t0)?.progress, 0.05, "a new attempt starts from zero")
        let throttled = ProgressTracker(minInterval: 0.5)
        _ = throttled.consume("[download]  5.0% of x", now: t0)
        check(throttled.consume("[download]  6.0% of x", now: t0.addingTimeInterval(0.1)) == nil, "throttled")
        checkEqual(throttled.consume("[download]  7.0% of x", now: t0.addingTimeInterval(0.6))?.progress, 0.07)
    }

    suite("ErrorLineCollector: errors, plus a few staleness warnings")
    do {
        let c = ErrorLineCollector()
        c.record("[download]  10% of x")
        c.record("WARNING: [youtube] No supported JavaScript runtime could be found")
        c.record("WARNING: something unrelated")
        c.record("WARNING: nsig extraction failed")
        c.record("ERROR: [youtube] abc: Video unavailable")
        checkEqual(c.lines.count, 3)
        check(c.lines.last?.hasPrefix("ERROR") == true, "errors last")
        check(c.lines.contains { $0.contains("JavaScript runtime") })
        check(!c.lines.contains { $0.contains("unrelated") })
        check(DownloadFailureClassifier.classify(errorLines: c.lines.dropLast().map { $0 }, exitCode: 1, wasStalled: false) == .toolOutdated)
    }

    suite("DownloadQueueItem: stop requests only ever escalate")
    do {
        let item = DownloadQueueItem(videoId: UUID(), videoTitle: "t", channelName: "c")
        check(item.stopRequest.isNone)
        item.requestStop(.suspend(reason: "a"))
        checkEqual(item.stopRequest, .suspend(reason: "a"))
        item.requestStop(.cancel)
        checkEqual(item.stopRequest, .cancel)
        item.requestStop(.suspend(reason: "b"))
        checkEqual(item.stopRequest, .cancel, "a suspend never downgrades a cancel")
        item.requestStop(.delete)
        item.requestStop(.cancel)
        checkEqual(item.stopRequest, .delete)
        check(item.isLive && item.phase == .waiting)
    }

    // ---- real flows ---------------------------------------------------------------
    guard let ffmpeg = dsfFindTool("ffmpeg"), dsfFindTool("ffprobe") != nil, FileManager.default.isExecutableFile(atPath: "/bin/bash") else {
        print("  skipped: DownloadServiceFlowTests need ffmpeg, ffprobe and /bin/bash (flow scenarios not run)")
        return
    }
    let sampleDir = FileManager.default.temporaryDirectory.appendingPathComponent("lt-dsf-sample-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: sampleDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: sampleDir) }
    let sample = sampleDir.appendingPathComponent("sample.mp4").path
    do {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-nostdin", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=640x360:rate=25",
                       "-f", "lavfi", "-i", "sine=frequency=440", "-t", "3", "-c:v", "libx264", "-preset", "ultrafast",
                       "-b:v", "600k", "-c:a", "aac", "-shortest", sample]
        p.standardInput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
    } catch {}
    guard let sampleSize = (try? FileManager.default.attributesOfItem(atPath: sample))?[.size] as? NSNumber,
          sampleSize.int64Value > 70_000 else {
        print("  skipped: could not generate the sample mp4 with ffmpeg (flow scenarios not run)")
        return
    }

    // ===== (a) gate closed => nothing starts; (b) gate opens => runs to ready =====
    suite("(a) gate closed: enqueue starts nothing")
    if dsfRun("a") {
        let f = await DSFlow(open: false, sampleMP4: sample)
        let v = f.addVideo(title: "A Real Title")
        await f.service.enqueue(video: v, channel: f.channel)
        await dsfSleep(0.4)
        check(f.starts.isEmpty && f.pids.isEmpty, "no yt-dlp spawned while the window is closed")
        check(f.item(v.id)?.state == .waiting)
        check(f.video(v.id)?.downloadState == .queued)
        check(f.events.isEmpty, "no events")
        check(!f.gate.evaluateNow().allowsDownloads)

        suite("(b) gate opens: download runs to ready, validated, event sent")
        f.clock.set(dsfDate(18, 23, 5))
        f.gate.reevaluate(reason: "test: window opens")
        await waitCheck("the open verdict starts the waiting item by itself") { f.starts.count == 1 }
        f.touch("finish")
        await waitCheck("completed: \(String(describing: f.item(v.id)?.state))") { f.item(v.id)?.state == .completed }
        let done = f.video(v.id)
        check(done?.downloadState == .ready)
        checkEqual(done?.downloadProgress ?? 0, 1.0)
        check((done?.durationSeconds ?? 0) > 2.5, "probed duration persisted: \(done?.durationSeconds ?? -1)")
        let expectedPath = OutputNaming.plannedPath(youtubeId: v.youtubeVideoId, uuid: v.id, in: f.videosDir)
        checkEqual(done?.localFilePath ?? "", expectedPath ?? "?", "stable <id>-<uuid8>.mp4 path")
        check(FileManager.default.fileExists(atPath: expectedPath ?? ""), "file on disk")
        check(!FileManager.default.fileExists(atPath: (expectedPath ?? "") + ".part"), ".part gone")
        check(!(done?.thumbnailPath ?? "").isEmpty && FileManager.default.fileExists(atPath: done?.thumbnailPath ?? ""),
              "thumbnail made (ffmpeg fallback)")
        checkEqual(f.completedEvents, 1)
        checkEqual(f.errorEvents, 0)
        check(f.lines("titles.log").isEmpty, "no title fetch for a real title")
        check(f.service.lastFinishedAt != nil)
        await waitCheck("no process left") { f.allDead }
        let fromDB = await f.dbVideo(v.id)
        check(fromDB?.downloadState == .ready && fromDB?.localFilePath == expectedPath, "database agrees")
        check(f.service.processStoreOverride?.all().isEmpty == true, "process records untracked")
        await f.teardown()
    }

    // ===== (c) player opens mid-download; (d) resume on the SAME path =====
    suite("(c) mid-download playerDidAppear kills the whole tree <= 500 ms, no error, progress + .part kept")
    if dsfRun("c") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Pausable")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("download is running") { f.starts.count == 1 && (f.video(v.id)?.downloadProgress ?? 0) >= 0.3 }
        let firstPath = f.starts.first ?? ""
        let alivePids = f.pids
        check(alivePids.count >= 3, "tree has script + bash + sleep: \(alivePids)")
        check(f.anyAlive)
        check(f.item(v.id)?.state == .active)

        let t0 = Date()
        f.gate.playerDidAppear()      // synchronous kill
        await waitCheck("whole tree dead within 500 ms", 0.5) { f.allDead }
        check(Date().timeIntervalSince(t0) < 0.5)
        await waitCheck("item back to waiting, slot released") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        let paused = f.video(v.id)
        check(paused?.downloadState == .queued, "video back to queued: \(String(describing: paused?.downloadState))")
        check((paused?.downloadProgress ?? 0) >= 0.3, "progress kept: \(paused?.downloadProgress ?? -1)")
        check(paused?.downloadError == nil)
        check(FileManager.default.fileExists(atPath: firstPath + ".part"), ".part still on disk")
        checkEqual(f.errorEvents, 0, "NO error event")
        check(f.pausedEvents >= 1, ".paused emitted")
        let q = await f.dbVideo(v.id)
        check(q?.downloadState == .queued && q?.localFilePath == firstPath,
              "database: queued and the reserved path kept (\(String(describing: q?.downloadState)))")
        await dsfSleep(0.3)
        checkEqual(f.starts.count, 1, "nothing restarts while the player is open")
        check(f.item(v.id)?.state == .waiting)

        suite("(d) after playerDidDisappear + grace: resumes on the SAME path and completes")
        f.gate.playerDidDisappear()
        f.clock.advance(60)
        f.gate.reevaluate(reason: "test: inside grace")
        await dsfSleep(0.3)
        checkEqual(f.starts.count, 1, "still held during the 120 s grace")
        f.clock.advance(65)
        f.gate.reevaluate(reason: "test: grace over")
        await waitCheck("resumed") { f.starts.count == 2 }
        checkEqual(f.starts.last ?? "", firstPath, "same output path (never recomputed)")
        f.touch("finish")
        await waitCheck("completed after resume") { f.item(v.id)?.state == .completed }
        check(f.video(v.id)?.downloadState == .ready)
        check(FileManager.default.fileExists(atPath: firstPath) && !FileManager.default.fileExists(atPath: firstPath + ".part"))
        checkEqual(f.errorEvents, 0)
        checkEqual(f.completedEvents, 1)
        await f.teardown()
    }

    // ===== (e) suspend during the title fetch =====
    suite("(e) pause during the title fetch leaks nothing and spawns no download")
    if dsfRun("e") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        f.setMode("slow_title")
        let v = f.addVideo()    // placeholder title "Video abcdefghijk"
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("title helper running") { f.lines("titles.log").count == 1 && f.pids.count >= 2 }
        check(f.anyAlive)
        check(f.item(v.id)?.phase == .fetchingTitle)
        f.gate.playerDidAppear()
        await waitCheck("title helper tree dead within 500 ms", 0.5) { f.allDead }
        await waitCheck("") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        check(f.starts.isEmpty, "yt-dlp download never spawned")
        check(f.video(v.id)?.downloadState == .queued)
        checkEqual(f.errorEvents, 0)
        check(!FileManager.default.fileExists(atPath: f.videosDir), "no channel folder created for a paused item")

        // Resume: the title is fetched again, stored column-scoped, never part of the name.
        f.setMode("normal")
        f.gate.playerDidDisappear()
        f.clock.advance(130)
        f.gate.reevaluate(reason: "test")
        await waitCheck("resumed after the title phase") { f.starts.count == 1 }
        f.touch("finish")
        await waitCheck("") { f.item(v.id)?.state == .completed }
        checkEqual(f.video(v.id)?.title ?? "", "Fake Title")
        check(!(f.video(v.id)?.localFilePath ?? "").contains("Fake"), "title never affects the file name")
        let t = await f.dbVideo(v.id)
        checkEqual(t?.title ?? "", "Fake Title", "title persisted")
        await f.teardown()
    }

    // ===== (f) window closes mid-download; (k) merge grace =====
    suite("(f) window closing mid-download stops it (no error), resumes next night")
    if dsfRun("f") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Night Owl")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.starts.count == 1 && (f.video(v.id)?.downloadProgress ?? 0) >= 0.2 }
        f.clock.set(dsfDate(19, 4, 5))
        f.gate.reevaluate(reason: "test: window closed")
        await waitCheck("tree dead within 500 ms of the boundary", 0.5) { f.allDead }
        await waitCheck("") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        check(f.video(v.id)?.downloadState == .queued && f.video(v.id)?.downloadError == nil)
        checkEqual(f.errorEvents, 0)
        if case .closedOutsideWindow = f.gate.evaluateNow() {} else { check(false, "gate is closed") }
        await dsfSleep(0.2)
        checkEqual(f.starts.count, 1)
        f.clock.set(dsfDate(19, 23, 1))
        f.gate.reevaluate(reason: "test: next window")
        await waitCheck("next window resumes") { f.starts.count == 2 }
        f.touch("finish")
        await waitCheck("") { f.item(v.id)?.state == .completed }
        await f.teardown()
    }

    suite("(k) merge grace: a running mux may finish after the window closed")
    if dsfRun("k") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        f.setMode("merge_slow")
        f.touch("finish")
        let v = f.addVideo(title: "Muxing")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("merge marker seen") { f.item(v.id)?.phase == .merging }
        f.clock.set(dsfDate(19, 4, 5))
        f.gate.reevaluate(reason: "test: window closed during merge")
        await dsfSleep(0.4)
        check(f.anyAlive && f.item(v.id)?.state == .active, "mux not killed at the boundary")
        f.touch("mergedone")
        await waitCheck("finished inside the grace: \(String(describing: f.item(v.id)?.state))") { f.item(v.id)?.state == .completed }
        check(f.video(v.id)?.downloadState == .ready)
        checkEqual(f.errorEvents, 0)
        await f.teardown()
    }

    suite("(k2) merge grace expires: survivors are killed, nothing lost")
    if dsfRun("k2") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        f.service.mergeGraceSeconds = 1.0
        f.setMode("merge_slow")
        f.touch("finish")
        let v = f.addVideo(title: "Stuck mux")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.item(v.id)?.phase == .merging }
        f.clock.set(dsfDate(19, 4, 5))
        f.gate.reevaluate(reason: "test: window closed during merge")
        await dsfSleep(0.4)
        check(f.anyAlive, "alive during the grace")
        await waitCheck("killed once the grace expired", 3) { f.allDead }
        await waitCheck("") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        check(f.video(v.id)?.downloadState == .queued)
        checkEqual(f.errorEvents, 0)
        await f.teardown()
    }

    suite("a watching verdict never gets the merge grace")
    if dsfRun("a-watching-ver") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        f.setMode("merge_slow")
        f.touch("finish")
        let v = f.addVideo(title: "Mux then watch")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.item(v.id)?.phase == .merging }
        f.gate.playerDidAppear()
        await waitCheck("killed immediately while watching", 0.5) { f.allDead }
        await waitCheck("") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        await f.teardown()
    }

    // ===== (g) corrupt output =====
    suite("(g) corrupt output (0 bytes / garbage, exit 0) => corrupt failure, file removed")
    if dsfRun("g") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        f.setMode("zero")
        f.touch("finish")
        let v = f.addVideo(title: "Zero")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("failed: \(String(describing: f.item(v.id)?.state))") { if case .failed(_)? = f.item(v.id)?.state { return true } else { return false } }
        let z = f.video(v.id)
        check(z?.downloadState == .error)
        checkEqual(z?.downloadErrorKind ?? "", "corrupt")
        check((z?.downloadError ?? "").contains("failed validation"), z?.downloadError ?? "")
        checkEqual(z?.attemptCount ?? 0, 1)
        check(z?.nextAttemptAt != nil, "transient-like backoff scheduled")
        check(f.filesOf(v).isEmpty, "0-byte file removed: \(f.filesOf(v))")
        checkEqual(f.errorEvents, 1)
        checkEqual(f.completedEvents, 0)
        let zdb = await f.dbVideo(v.id)
        check(zdb?.downloadState == .error && zdb?.downloadErrorKind == "corrupt")

        f.setMode("garbage")
        await f.service.retryDownload(video: z ?? v, channel: f.channel)
        await waitCheck("") { f.starts.count == 2 }
        await waitCheck("garbage rejected too") { f.video(v.id)?.downloadState == .error && f.item(v.id)?.task == nil }
        checkEqual(f.video(v.id)?.downloadErrorKind ?? "", "corrupt")
        checkEqual(f.video(v.id)?.attemptCount ?? 0, 1, "retryDownload reset the counter, then this failure counted once")
        check(f.filesOf(v).isEmpty, "garbage file removed: \(f.filesOf(v))")
        await f.teardown()
    }

    // ===== (h) failure kinds, retry policy, breaker =====
    suite("(h) permanent failure parks; transient backs off; requeueEligible respects both")
    if dsfRun("h") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        f.setMode("fail_permanent")
        let p = f.addVideo(ytId: "permanent01", title: "Gone")
        await f.service.enqueue(video: p, channel: f.channel)
        await waitCheck("permanent failure recorded") { f.video(p.id)?.downloadState == .error && f.item(p.id)?.task == nil }
        var pv = f.video(p.id)
        checkEqual(pv?.downloadErrorKind ?? "", "permanent")
        checkEqual(pv?.attemptCount ?? 0, 1)
        check(pv?.nextAttemptAt != nil, "one re-probe is scheduled")
        if let next = pv?.nextAttemptAt {
            check(abs(next.timeIntervalSince(f.clock.now) - 30 * 86400) < 5, "~30 days")
        }
        check((pv?.downloadError ?? "").contains("not available"), pv?.downloadError ?? "")
        check(!f.service.breaker.isOpen(now: f.clock.now), "a permanent failure never opens the breaker")
        checkEqual(f.errorEvents, 1)
        let n0 = await f.service.requeueEligible(now: f.clock.now)
        checkEqual(n0, 0, "permanent, not due: not retried")
        check(f.video(p.id)?.downloadState == .error)

        // Transient on a second video.
        f.setMode("fail_transient")
        let t = f.addVideo(ytId: "transient01", title: "Flaky")
        await f.service.enqueue(video: t, channel: f.channel)
        await waitCheck("") { f.video(t.id)?.downloadState == .error && f.item(t.id)?.task == nil }
        let tv = f.video(t.id)
        checkEqual(tv?.downloadErrorKind ?? "", "transient")
        checkEqual(tv?.attemptCount ?? 0, 1)
        if let next = tv?.nextAttemptAt {
            let d = next.timeIntervalSince(f.clock.now)
            check(d >= 60 && d <= 15 * 60 + 1, "backoff within (1 min ... 15 min]: \(d)")
        } else { check(false, "nextAttemptAt set") }
        check((tv?.downloadError ?? "").contains("503"), tv?.downloadError ?? "")
        let n1 = await f.service.requeueEligible(now: f.clock.now)
        checkEqual(n1, 0, "transient not due yet")

        // Due: let it succeed this time.
        f.setMode("normal")
        f.touch("finish")
        let startsBefore = f.starts.count
        let n2 = await f.service.requeueEligible(now: f.clock.now.addingTimeInterval(16 * 60))
        checkEqual(n2, 1, "only the due transient video is re-queued (permanent stays parked)")
        await waitCheck("") { f.starts.count == startsBefore + 1 }
        await waitCheck("second attempt succeeds") { f.video(t.id)?.downloadState == .ready }
        checkEqual(f.video(t.id)?.attemptCount ?? -1, 0, "success resets the counter")
        check(f.video(p.id)?.downloadState == .error, "permanent untouched")

        // The permanent re-probe after 30 days, then parked for good.
        f.setMode("fail_permanent")
        let later = f.clock.now.addingTimeInterval(31 * 86400)
        let n3 = await f.service.requeueEligible(now: later)
        checkEqual(n3, 1, "permanent re-probe is due after 30 days")
        await waitCheck("") { f.video(p.id)?.downloadState == .error && f.item(p.id)?.task == nil && f.starts.count == startsBefore + 2 }
        pv = f.video(p.id)
        checkEqual(pv?.attemptCount ?? 0, 2)
        check(pv?.nextAttemptAt == nil, "parked after the re-probe")
        let n4 = await f.service.requeueEligible(now: later.addingTimeInterval(400 * 86400))
        checkEqual(n4, 0, "parked is never auto-retried")
        // Admin "Try again" un-parks.
        f.setMode("normal")
        f.touch("finish")
        await f.service.retryDownload(video: pv ?? p, channel: f.channel)
        await waitCheck("Try again resets and works") { f.video(p.id)?.downloadState == .ready }
        checkEqual(f.video(p.id)?.attemptCount ?? -1, 0)
        await f.teardown()
    }

    suite("(h2) environment failure (disk full): video stays queued, no error, breaker holds the queue")
    if dsfRun("h2") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        f.setMode("fail_env")
        let v = f.addVideo(title: "No space")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil && f.starts.count == 1 }
        check(f.video(v.id)?.downloadState == .queued, "stays queued: \(String(describing: f.video(v.id)?.downloadState))")
        check(f.video(v.id)?.downloadError == nil)
        checkEqual(f.errorEvents, 0)
        check(f.service.breaker.isOpen(now: f.clock.now), "breaker opened")
        await dsfSleep(0.5)
        checkEqual(f.starts.count, 1, "no retry loop while the breaker is open")
        let n = await f.service.requeueEligible(now: f.clock.now)
        checkEqual(n, 0)
        await f.teardown()
    }

    // ===== (i) delete mid-download =====
    suite("(i) deleting the video mid-download leaves no files and no resurrected row")
    if dsfRun("i") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Doomed")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.starts.count == 1 && FileManager.default.fileExists(atPath: (f.starts.first ?? "") + ".part") }
        let path = f.starts.first ?? ""
        f.service.cancelDownloads(forVideoIds: [v.id])
        f.appState.library.removeVideo(id: v.id)
        await waitCheck("tree dead", 0.5) { f.allDead }
        await waitCheck("Task ended") { f.item(v.id)?.task == nil }
        await waitCheck("all files of the video removed: \(f.filesOf(v))") { f.filesOf(v).isEmpty }
        check(!FileManager.default.fileExists(atPath: path + ".part"))
        check(f.video(v.id) == nil, "not resurrected in memory")
        let gone = await f.dbVideo(v.id)
        check(gone == nil, "not resurrected in the database")
        checkEqual(f.errorEvents, 0)
        checkEqual(f.completedEvents, 0)
        check(f.item(v.id)?.state == .cancelled)
        await f.teardown()
    }

    suite("(i2) delete during the title fetch: no process, no folder re-created")
    if dsfRun("i2") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        f.setMode("slow_title")
        let v = f.addVideo()
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.lines("titles.log").count == 1 && f.pids.count >= 2 }
        f.service.cancelDownloads(forVideoIds: [v.id])
        f.appState.library.removeVideo(id: v.id)
        await waitCheck("title helper dead", 0.5) { f.allDead }
        await waitCheck("") { f.item(v.id)?.task == nil }
        check(f.starts.isEmpty, "the download never spawned")
        check(!FileManager.default.fileExists(atPath: f.channel.folderPath(rootFolder: f.root)), "channel folder not created")
        check(f.video(v.id) == nil)
        await f.teardown()
    }

    suite("(i3) a vanished channel folder is not re-created by a running download")
    if dsfRun("i3") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Folder goes away")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.starts.count == 1 }
        f.service.cancelDownloads(forVideoIds: [v.id])
        f.appState.library.removeVideo(id: v.id)
        try? FileManager.default.removeItem(atPath: f.channel.folderPath(rootFolder: f.root))
        await waitCheck("") { f.item(v.id)?.task == nil }
        await waitCheck("", 0.5) { f.allDead }
        check(!FileManager.default.fileExists(atPath: f.channel.folderPath(rootFolder: f.root)), "folder stays deleted")
        await f.teardown()
    }

    // ===== (j) never two processes for one video =====
    suite("(j) two enqueues (and a retry) for one video never run two processes")
    if dsfRun("j") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Once")
        async let a: Void = f.service.enqueue(video: v, channel: f.channel)
        async let b: Void = f.service.enqueue(video: v, channel: f.channel)
        _ = await (a, b)
        await f.service.enqueue(video: v, channel: f.channel)
        await f.service.retryDownload(video: v, channel: f.channel)
        await waitCheck("") { f.starts.count >= 1 }
        await dsfSleep(0.4)
        checkEqual(f.starts.count, 1, "exactly one yt-dlp")
        checkEqual(f.appState.downloadQueue.filter { $0.videoId == v.id }.count, 1, "one queue entry")

        // Pause and re-open again within the same main-actor turn: the Task is
        // still unwinding, so the item must not be started a second time yet.
        f.gate.playerDidAppear()
        f.gate.playerDidDisappear()
        f.clock.advance(130)
        f.gate.reevaluate(reason: "test: immediate reopen")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("restarted exactly once after the first Task ended") { f.starts.count == 2 }
        await dsfSleep(0.4)
        checkEqual(f.starts.count, 2)
        f.touch("finish")
        await waitCheck("") { f.item(v.id)?.state == .completed }
        await waitCheck("") { f.allDead }
        checkEqual(f.starts.count, 2)
        await f.teardown()
    }

    // ===== concurrency, bulk enqueue =====
    suite("bulk enqueue: one processNext, maxConcurrent = 2, the rest wait their turn")
    if dsfRun("bulk-enqueue-o") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let videos = (0..<3).map { f.addVideo(ytId: "bulk00000\($0)x", title: "Bulk \($0)") }
        await f.service.enqueue(videos: videos, channel: f.channel)
        await waitCheck("") { f.starts.count == 2 }
        await dsfSleep(0.3)
        checkEqual(f.starts.count, 2, "only two at once")
        checkEqual(f.service.activeCount, 2)
        checkEqual(f.service.pendingCount, 3)
        f.touch("finish")
        await waitCheck("all three finish", 40) { videos.allSatisfy { f.video($0.id)?.downloadState == .ready } }
        checkEqual(f.starts.count, 3)
        // The video flips to .ready a moment before its queue item is retired.
        await waitCheck("queue drains after the last finalize") { f.service.pendingCount == 0 }
        checkEqual(f.service.pendingCount, 0)
        await f.teardown()
    }

    // ===== quit / wake / suspendAll =====
    suite("suspendAllForQuit: blocking, tree dead on return, videos queued in memory")
    if dsfRun("suspendallforq") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Quit me")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.starts.count == 1 && (f.video(v.id)?.downloadProgress ?? 0) >= 0.2 }
        f.service.suspendAllForQuit()
        check(f.allDead, "dead synchronously (no await since the call)")
        check(f.video(v.id)?.downloadState == .queued, "queued in memory synchronously")
        check((f.video(v.id)?.downloadProgress ?? 0) >= 0.2)
        check(f.item(v.id)?.state == .waiting)
        await dsfSleep(0.4)
        checkEqual(f.starts.count, 1, "nothing restarts after the quit hold")
        checkEqual(f.errorEvents, 0)
        check(!f.appState.launchLatch.mayLaunch(), "no sync/banner/thumbnail helper may launch while quitting")
        await f.teardown()
    }

    suite("suspendAll holds the queue until resumePendingDownloads; cancelAll is its alias")
    if dsfRun("suspendall-hol") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Relocating")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.starts.count == 1 }
        f.service.suspendAll(reason: "relocation")
        await waitCheck("", 0.5) { f.allDead }
        await waitCheck("") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        await dsfSleep(0.3)
        checkEqual(f.starts.count, 1, "held")
        let n = await f.service.resumePendingDownloads()
        checkEqual(n, 1)
        await waitCheck("resumed") { f.starts.count == 2 }
        f.touch("finish")
        await waitCheck("") { f.item(v.id)?.state == .completed }
        await f.teardown()
    }

    suite("restartActiveDownloadsAfterWake: tree stopped, restarted by itself on the same path")
    if dsfRun("restartactived") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Slept")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.starts.count == 1 && (f.video(v.id)?.downloadProgress ?? 0) >= 0.2 }
        f.service.restartActiveDownloadsAfterWake()
        await waitCheck("first tree stopped", 0.5) { f.pids.count >= 1 && !f.pids.prefix(3).contains { ShellRunner.isProcessAlive($0) } }
        await waitCheck("restarted") { f.starts.count == 2 }
        checkEqual(f.starts.first ?? "", f.starts.last ?? "x", "same path")
        checkEqual(f.errorEvents, 0)
        f.touch("finish")
        await waitCheck("") { f.item(v.id)?.state == .completed }
        await f.teardown()
    }

    // ===== adoption, legacy classification =====
    suite("adoptFinishedDownloads: a valid file at the reserved path of a non-ready video is finalized")
    if dsfRun("adoptfinishedd") {
        let f = await DSFlow(open: false, sampleMP4: sample)    // gate closed: adoption is class B
        var v = f.addVideo(title: "Orphaned success")
        let path = OutputNaming.plannedPath(youtubeId: v.youtubeVideoId, uuid: v.id, in: f.videosDir) ?? ""
        try? FileManager.default.createDirectory(atPath: f.videosDir, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(atPath: sample, toPath: path)
        v.localFilePath = path
        f.appState.updateVideoAndPersist(v, context: "test reserve")
        // A second video with a 0-byte file must NOT be adopted.
        let bad = f.addVideo(ytId: "badfile0001", title: "Bad")
        let badPath = OutputNaming.plannedPath(youtubeId: bad.youtubeVideoId, uuid: bad.id, in: f.videosDir) ?? ""
        FileManager.default.createFile(atPath: badPath, contents: Data())
        var badStored = bad
        badStored.localFilePath = badPath
        f.appState.updateVideoAndPersist(badStored, context: "test reserve")

        let adopted = await f.service.adoptFinishedDownloads()
        checkEqual(adopted, 1)
        check(f.video(v.id)?.downloadState == .ready, "adopted")
        check((f.video(v.id)?.durationSeconds ?? 0) > 2.5)
        check(f.video(bad.id)?.downloadState == .queued, "invalid file not adopted")
        let dbv = await f.dbVideo(v.id)
        check(dbv?.downloadState == .ready)
        checkEqual(f.completedEvents, 1)
        // While watching nothing is probed.
        var w = f.addVideo(ytId: "watching001", title: "W")
        let wPath = OutputNaming.plannedPath(youtubeId: w.youtubeVideoId, uuid: w.id, in: f.videosDir) ?? ""
        try? FileManager.default.copyItem(atPath: sample, toPath: wPath)
        w.localFilePath = wPath
        f.appState.updateVideoAndPersist(w, context: "test reserve")
        f.gate.playerDidAppear()
        let watchingAdopted = await f.service.adoptFinishedDownloads()
        checkEqual(watchingAdopted, 0, "no ffprobe while the player is open")
        check(f.pids.isEmpty)
        await f.teardown()
    }

    suite("classifyLegacyFailures: kind from the stored text, persisted, idempotent")
    if dsfRun("classifylegacy") {
        let f = await DSFlow(open: false, sampleMP4: sample)
        var a = f.addVideo(ytId: "legacy00001", title: "A")
        a.downloadState = .error
        a.downloadError = "Private video. Sign in if you've been granted access to this video"
        f.appState.updateVideoAndPersist(a, context: "test legacy")
        var b = f.addVideo(ytId: "legacy00002", title: "B")
        b.downloadState = .error
        b.downloadError = "HTTP Error 429: Too Many Requests"
        f.appState.updateVideoAndPersist(b, context: "test legacy")
        var c = f.addVideo(ytId: "legacy00003", title: "C")
        c.downloadState = .error
        c.downloadError = "yt-dlp download failed"
        f.appState.updateVideoAndPersist(c, context: "test legacy")
        checkEqual(f.service.classifyLegacyFailures(), 3)
        checkEqual(f.video(a.id)?.downloadErrorKind ?? "", "permanent")
        checkEqual(f.video(b.id)?.downloadErrorKind ?? "", "rateLimited")
        checkEqual(f.video(c.id)?.downloadErrorKind ?? "", "transient")
        check(f.video(a.id)?.nextAttemptAt != nil && f.video(a.id)?.attemptCount == 1)
        check(f.video(a.id)?.downloadError?.contains("Private video") == true, "stored text kept")
        checkEqual(f.service.classifyLegacyFailures(), 0, "idempotent")
        let dbA = await f.dbVideo(a.id)
        checkEqual(dbA?.downloadErrorKind ?? "", "permanent")
        check(dbA?.nextAttemptAt != nil, "persisted")
        // Counts for the gate payload.
        checkEqual(f.service.failedCount, 3)
        await f.teardown()
    }

    suite("invalid youtube id: permanent failure, nothing spawned")
    if dsfRun("invalid-youtub") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(ytId: "--exec=evil", title: "Hostile")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.video(v.id)?.downloadState == .error }
        checkEqual(f.video(v.id)?.downloadErrorKind ?? "", "permanent")
        checkEqual(f.video(v.id)?.downloadError ?? "", "Invalid video id")
        check(f.starts.isEmpty && f.pids.isEmpty, "nothing spawned")
        checkEqual(f.errorEvents, 1)
        await f.teardown()
    }

    suite("gate verdict open -> open (closesAt changes) suspends nothing")
    if dsfRun("gate-verdict-o") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Steady")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("") { f.starts.count == 1 }
        f.service.gateStateDidChange(from: .open(closesAt: dsfDate(19, 4)), to: .open(closesAt: dsfDate(19, 3)))
        await dsfSleep(0.3)
        check(f.anyAlive && f.item(v.id)?.state == .active && f.item(v.id)?.stopRequest.isNone == true)
        f.touch("finish")
        await waitCheck("") { f.item(v.id)?.state == .completed }
        await f.teardown()
    }

    // ===== CG-7: the non-watching holds, against a RUNNING download =====
    // (The low-disk latch and the floor mid-download are P1aEngineFixTests' LC-1 suites.)

    suite("CG-7b: the library volume goes away mid-download: tree dead, queued, .part kept, no error; back: same path")
    if dsfRun("cg7b") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Cable pulled")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("download is running") { f.starts.count == 1 && (f.video(v.id)?.downloadProgress ?? 0) >= 0.3 }
        let path = f.starts.first ?? ""

        f.gate.setLibraryAvailable(false)
        if case .pausedLibraryUnavailable = f.gate.evaluateNow() {} else { check(false, "gate: \(f.gate.evaluateNow())") }
        await waitCheck("whole tree dead within 500 ms", 0.5) { f.allDead }
        await waitCheck("item waiting, slot released") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        let held = f.video(v.id)
        check(held?.downloadState == .queued, "video queued, not error: \(String(describing: held?.downloadState))")
        check((held?.downloadProgress ?? 0) >= 0.3 && held?.downloadError == nil, "progress kept, no error text")
        check(FileManager.default.fileExists(atPath: path + ".part"), ".part kept")
        checkEqual(f.errorEvents, 0, "NO error event")
        check(f.pausedEvents >= 1, ".paused emitted")
        check(!f.service.breaker.isOpen(now: f.clock.now), "a hold is not a failure: the breaker stays closed")
        await dsfSleep(0.3)
        checkEqual(f.starts.count, 1, "nothing restarts while the volume is away")

        f.gate.setLibraryAvailable(true)
        await waitCheck("resumes by itself") { f.starts.count == 2 }
        checkEqual(f.starts.last ?? "", path, "on the SAME path")
        f.touch("finish")
        await waitCheck("completes") { f.item(v.id)?.state == .completed }
        check(f.video(v.id)?.downloadState == .ready && !FileManager.default.fileExists(atPath: path + ".part"))
        checkEqual(f.errorEvents, 0)
        checkEqual(f.completedEvents, 1)
        await f.teardown()
    }

    suite("CG-7c: a required tool goes missing mid-download: same hold, same resume")
    if dsfRun("cg7c") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Tool vanished")
        await f.service.enqueue(video: v, channel: f.channel)
        await waitCheck("download is running") { f.starts.count == 1 && (f.video(v.id)?.downloadProgress ?? 0) >= 0.3 }
        let path = f.starts.first ?? ""

        f.gate.setDependencies(.missing(["yt-dlp"]))
        if case .pausedDependencies = f.gate.evaluateNow() {} else { check(false, "gate: \(f.gate.evaluateNow())") }
        await waitCheck("whole tree dead within 500 ms", 0.5) { f.allDead }
        await waitCheck("item waiting, slot released") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        check(f.video(v.id)?.downloadState == .queued && f.video(v.id)?.downloadError == nil, "queued, no error")
        check((f.video(v.id)?.downloadProgress ?? 0) >= 0.3, "progress kept")
        check(FileManager.default.fileExists(atPath: path + ".part"), ".part kept")
        checkEqual(f.errorEvents, 0)
        check(f.pausedEvents >= 1)
        // New work does not slip through the hold either.
        let w = f.addVideo(ytId: "second0001a", title: "Queued during the hold")
        await f.service.enqueue(video: w, channel: f.channel)
        await dsfSleep(0.3)
        checkEqual(f.starts.count, 1, "nothing starts while a tool is missing")
        check(f.item(w.id)?.state == .waiting && f.video(w.id)?.downloadState == .queued)

        f.gate.setDependencies(.ok)
        await waitCheck("both resume by themselves", 5) { f.starts.count == 3 }
        check(f.starts.contains(path), "the interrupted download continues on its own path")
        f.touch("finish")
        await waitCheck("both complete", 40) { f.video(v.id)?.downloadState == .ready && f.video(w.id)?.downloadState == .ready }
        checkEqual(f.errorEvents, 0)
        await f.teardown()
    }

    suite("CG-7d: two active downloads: the synchronous player-appeared kill is fast and takes both trees")
    if dsfRun("cg7d") {
        let f = await DSFlow(open: true, sampleMP4: sample)
        let a = f.addVideo(ytId: "twoactive01", title: "First")
        let b = f.addVideo(ytId: "twoactive02", title: "Second")
        await f.service.enqueue(videos: [a, b], channel: f.channel)
        await waitCheck("both running") {
            f.starts.count == 2 && (f.video(a.id)?.downloadProgress ?? 0) >= 0.2 && (f.video(b.id)?.downloadProgress ?? 0) >= 0.2
        }
        check(f.pids.count >= 6, "two trees (script + bash + sleep each): \(f.pids)")
        checkEqual(f.service.activeCount, 2)

        let t0 = DispatchTime.now().uptimeNanoseconds
        f.gate.playerDidAppear()       // everything below is synchronous
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000
        check(ms < 150, "playerDidAppear() returned in \(Int(ms)) ms (budget 150 ms)")
        await waitCheck("both trees dead within 500 ms", 0.5) { f.allDead }
        await waitCheck("both items back to waiting") {
            f.item(a.id)?.state == .waiting && f.item(b.id)?.state == .waiting && f.item(a.id)?.task == nil && f.item(b.id)?.task == nil
        }
        check(f.video(a.id)?.downloadState == .queued && f.video(b.id)?.downloadState == .queued)
        checkEqual(f.errorEvents, 0)
        checkEqual(f.pausedEvents, 2, "one .paused each")
        await dsfSleep(0.3)
        checkEqual(f.starts.count, 2, "nothing restarts while the player is open")
        await f.teardown()
    }
}
