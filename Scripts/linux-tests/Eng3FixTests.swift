import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Regression tests for the engine package of the final review (ENG-1, ENG-2, ENG-3, FS-1..FS-3).
//
//   ENG-1  a channel folder that cannot be created is that channel's problem (path-specific), the
//          classifier knows Foundation's wording, and a systemic failure on a half-open probe sends
//          the video to the back of the line so it can never own every probe
//   ENG-2  ffprobe misbehaving (crash, 126/127/134, dyld noise, hang, empty answer) never deletes a
//          good download; only ffprobe's clear "this file is bad" answer rejects
//   ENG-3  the listed length is enforced on the FIRST check only: a creator-trimmed video costs one
//          extra download, not five
//   FS-2   yt-dlp's own `<video>.mp4.jpg` thumbnail (audio mode, remux) is used, not thrown away
//
// Pure pieces first, then REAL flows: a fake yt-dlp and a fake ffprobe wrapper (bash), the real
// ffmpeg / ffprobe, a real temp SQLite database behind a LibraryStore, an AppState with injected
// clocks. Nothing touches Application Support. Helpers are prefixed `eng3` / `Eng3` because every
// test file is compiled into one module.

// MARK: - Fixtures

private final class Eng3Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ d: Date) { current = d }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
}

private let eng3UTC: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

private func eng3Date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    eng3UTC.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

private func eng3FindTool(_ name: String) -> String? {
    ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        .map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

@MainActor
private func eng3Wait(_ timeout: TimeInterval = 30, _ cond: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return cond()
}

@MainActor
private func eng3WaitCheck(_ message: @autoclosure () -> String = "", _ timeout: TimeInterval = 30,
                           file: StaticString = #file, line: UInt = #line, _ cond: () -> Bool) async {
    let ok = await eng3Wait(timeout, cond)
    check(ok, message(), file: file, line: line)
}

private func eng3Sleep(_ seconds: TimeInterval) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

/// Fake yt-dlp. Behaviour comes from `$CTL/mode` at each start:
///   normal / fail_transient / trunc / garbage / audio_thumb / thumb_both / thumb_webp
/// A video whose output path contains `envpoison` always dies with a systemic disk-full text. Every
/// start is recorded in `$CTL/starts.log`. It exits at once after a short sleep (a helper that exits
/// immediately can lose the pipe-EOF race in ShellRunner on Linux).
private let eng3FakeYtDlp = #"""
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
  echo "Fake Title"
  sleep 0.3
  exit 0
fi
echo "$out" >> "$CTL/starts.log"
case "$out" in
  *envpoison*)
    echo "ERROR: unable to write data: [Errno 28] No space left on device" >&2
    sleep 0.4
    exit 1;;
esac
case "$mode" in
  fail_transient)
    echo "ERROR: unable to download video data: HTTP Error 503: Service Unavailable" >&2
    sleep 0.4
    exit 1;;
  trunc)       head -c 30000 "$CTL/sample.mp4" > "$out";;
  garbage)     head -c 20000 /dev/urandom > "$out";;
  audio_thumb) cp "$CTL/audio.mp4" "$out"; printf 'THUMB-A' > "$out.jpg";;
  thumb_both)  cp "$CTL/sample.mp4" "$out"; printf 'FIRST' > "${out%.mp4}.jpg"; printf 'SECOND' > "$out.jpg";;
  thumb_webp)  cp "$CTL/sample.mp4" "$out"; printf 'WEBP' > "$out.webp";;
  *)           cp "$CTL/sample.mp4" "$out";;
esac
echo "[download] 100% of 10.00MiB in 00:01"
sleep 0.3
exit 0
"""#

/// Fake ffprobe wrapper. `$CTL/ffprobe_mode`: real (runs the real one) / abort (SIGABRT) / exit134 /
/// exit127 / dyld (exit 1 with loader noise) / invalid (exit 1, "Invalid data found") / empty (exit
/// 0, nothing printed) / sleep (hangs).
private let eng3FakeFfprobe = #"""
#!/bin/bash
CTL="__CTL__"
mode=$(cat "$CTL/ffprobe_mode" 2>/dev/null || echo real)
echo $$ >> "$CTL/pids"
case "$mode" in
  abort)    kill -ABRT $$;;
  exit134)  exit 134;;
  exit127)  echo "bash: ffprobe: command not found" >&2; exit 127;;
  dyld)     echo "dyld[4242]: Library not loaded: /opt/homebrew/opt/x264/lib/libx264.164.dylib" >&2; exit 1;;
  invalid)  echo "x.mp4: Invalid data found when processing input" >&2; exit 1;;
  empty)    exit 0;;
  sleep)    exec sleep 30;;
  *)        exec "__REAL__" "$@";;
esac
"""#

@MainActor
private final class Eng3Flow {
    let dir: URL
    let root: String
    let ctl: String
    /// The gate's clock: parked inside the 23:00-04:00 window.
    let gateClock: Eng3Clock
    /// The service's clock (breaker, backoff): the tests advance it.
    let svcClock: Eng3Clock
    let db: DatabaseService
    let defaults: UserDefaults
    let suiteName: String
    let appState: AppState
    let service: DownloadService
    let channel: Channel
    var events: [DownloadEvent] = []

    init(sampleMP4: String, audioMP4: String, realFfprobe: String) async {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-eng3-\(UUID().uuidString)", isDirectory: true)
        root = dir.appendingPathComponent("library").path
        ctl = dir.appendingPathComponent("ctl").path
        let fm = FileManager.default
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: ctl, withIntermediateDirectories: true)
        try? fm.copyItem(atPath: sampleMP4, toPath: ctl + "/sample.mp4")
        try? fm.copyItem(atPath: audioMP4, toPath: ctl + "/audio.mp4")
        try? "normal".write(toFile: ctl + "/mode", atomically: true, encoding: .utf8)
        try? "real".write(toFile: ctl + "/ffprobe_mode", atomically: true, encoding: .utf8)

        let script = dir.appendingPathComponent("fake-yt-dlp").path
        try? eng3FakeYtDlp.replacingOccurrences(of: "__CTL__", with: ctl).write(toFile: script, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        let probe = dir.appendingPathComponent("fake-ffprobe").path
        try? eng3FakeFfprobe.replacingOccurrences(of: "__CTL__", with: ctl)
            .replacingOccurrences(of: "__REAL__", with: realFfprobe).write(toFile: probe, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: probe)

        gateClock = Eng3Clock(eng3Date(18, 23, 30))
        svcClock = Eng3Clock(eng3Date(18, 23, 30))
        db = DatabaseService(path: dir.appendingPathComponent("library.sqlite").path,
                             backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true))
        suiteName = "lt.test.eng3.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let g = gateClock, s = svcClock
        let gate = DownloadGate(now: { g.now }, calendar: { eng3UTC }, graceSeconds: 120, heartbeat: 60)
        appState = AppState(library: LibraryStore(database: db, userDefaults: defaults), downloadGate: gate)
        service = appState.downloadService
        channel = Channel(displayName: "Eng3", type: .custom, folderName: "eng3a")

        appState.settings.downloadFolderPath = root
        appState.setup()
        service.toolOverrides = DownloadToolOverrides(ytDlp: script, ffprobe: probe, ffmpeg: eng3FindTool("ffmpeg"))
        service.processStoreOverride = ActiveProcessStore(fileURL: dir.appendingPathComponent("active.json"))
        service.freeBytesProvider = { _ in nil }
        service.clock = { s.now }
        service.wakeSettleDelay = 0
        service.eventHandler = { [weak self] e in self?.events.append(e) }

        await appState.library.load()
        appState.addChannel(channel)
        appState.downloadGate.configure(settings: appState.settings)
    }

    // -- control files --------------------------------------------------------

    func setMode(_ mode: String) { try? mode.write(toFile: ctl + "/mode", atomically: true, encoding: .utf8) }
    func setFfprobe(_ mode: String) { try? mode.write(toFile: ctl + "/ffprobe_mode", atomically: true, encoding: .utf8) }
    func lines(_ name: String) -> [String] {
        ((try? String(contentsOfFile: ctl + "/" + name, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }
    var starts: [String] { lines("starts.log") }
    var pids: [pid_t] { lines("pids").compactMap { pid_t($0) } }

    // -- library helpers --------------------------------------------------------

    func addChannel(_ folder: String) -> Channel {
        let c = Channel(displayName: folder, type: .custom, folderName: folder)
        appState.addChannel(c)
        return c
    }
    @discardableResult
    func addVideo(_ channel: Channel? = nil, ytId: String, title: String, duration: Double = 0) -> Video {
        var v = Video(channelId: (channel ?? self.channel).id, youtubeVideoId: ytId, title: title)
        v.durationSeconds = duration
        appState.addVideo(v)
        return v
    }
    func video(_ id: UUID) -> Video? { appState.videoById(id) }
    func item(_ id: UUID) -> DownloadQueueItem? { appState.downloadQueue.last { $0.videoId == id } }
    func dbVideo(_ id: UUID, in channel: Channel? = nil) async -> Video? {
        await appState.library.flushPersistence()
        return (try? await db.fetchVideos(forChannelId: (channel ?? self.channel).id))?.first { $0.id == id }
    }
    func videosDir(_ channel: Channel? = nil) -> String { (channel ?? self.channel).videosPath(rootFolder: root) }
    func planned(_ v: Video, in channel: Channel? = nil) -> String {
        OutputNaming.plannedPath(youtubeId: v.youtubeVideoId, uuid: v.id, in: videosDir(channel)) ?? "?"
    }
    var errorEvents: Int { events.filter { if case .error = $0 { return true } else { return false } }.count }
    /// No run in flight: every item's Task has ended.
    var idle: Bool { appState.downloadQueue.allSatisfy { $0.task == nil } && service.activeCount == 0 }
    func isReady(_ v: Video) -> Bool { video(v.id)?.downloadState == .ready }

    /// Never leaves a process or a Task behind.
    func teardown() async {
        service.suspendAll(reason: "test teardown")
        for item in appState.downloadQueue { item.processes.terminateAll(grace: 0.2) }
        _ = await eng3Wait(3) { self.appState.downloadQueue.allSatisfy { $0.task == nil } }
        for pid in pids where ShellRunner.isProcessAlive(pid) { kill(pid, SIGKILL) }
        await appState.library.flushPersistence()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }
}

// MARK: - Entry point

@MainActor
func runEng3FixTests() async {
    let fm = FileManager.default

    // ================================================================================
    // Pure pieces
    // ================================================================================

    suite("ENG3 ENG-1: Foundation's wording for a folder that cannot be created is path-specific")
    do {
        // Real texts FileManager gives (corelibs), plus the macOS wording, with both apostrophes.
        let texts = [
            "A file with the same name already exists.",
            "NSCocoaErrorDomain error 512",
            "The operation could not be completed. You don't have permission.",
            "The operation could not be completed. You don\u{2019}t have permission.",
            "You don't have permission to save the file \u{201C}videos\u{201D} in the folder \u{201C}eng3a\u{201D}.",
            "You don\u{2019}t have permission to save the file \u{201C}videos\u{201D} in the folder \u{201C}eng3a\u{201D}.",
            "The file \u{201C}videos\u{201D} couldn\u{2019}t be saved in the folder \u{201C}eng3a\u{201D}.",
            "NSCocoaErrorDomain error 513", "NSCocoaErrorDomain error 516",
            "[Errno 17] File exists: '/Volumes/Kids/eng3a/videos'", "[Errno 20] Not a directory: '/Volumes/Kids/eng3a/videos'",
            "[Errno 13] Permission denied",
        ]
        for t in texts {
            check(!DownloadFailureClassifier.isSystemicEnvironment(errorLines: [t]), "path-specific: \(t)")
        }
        check(!DownloadFailureClassifier.isSystemicEnvironment(errorLines: ["Cannot create the channel folder: " + texts[0]]),
              "with the engine's own prefix")
    }

    suite("ENG3 ENG-1: genuinely systemic texts stay systemic")
    do {
        let texts = [
            "No space left on device", "[Errno 28] No space left on device", "ERROR: unable to write data: [Errno 28] No space left on device",
            "Read-only file system", "[Errno 30] Read-only file system: '/Volumes/Kids'", "Device not configured",
            "[Errno 6] Device not configured", "The file \u{201C}videos\u{201D} couldn\u{2019}t be saved because there isn\u{2019}t enough space.",
            "The file \u{201C}videos\u{201D} couldn\u{2019}t be saved because the volume is read only.",
            "<urlopen error [Errno -3] Temporary failure in name resolution>", "Network is unreachable",
            "something nobody has seen before",
            // Both families in one text: the machine problem wins.
            "You don't have permission to save the file in the folder. No space left on device",
        ]
        for t in texts {
            check(DownloadFailureClassifier.isSystemicEnvironment(errorLines: [t]), "systemic: \(t)")
        }
    }

    suite("ENG3 ENG-2: only ffprobe's clear 'this file is bad' answer rejects (pure)")
    do {
        func v(_ status: Int32, _ out: String) -> MediaValidator.Verdict? {
            MediaValidator.ffprobeFailureVerdict(exitStatus: status, output: out)
        }
        let invalid = "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x55] moov atom not found\nx.mp4: Invalid data found when processing input"
        if case .rejected(.unreadable(let detail))? = v(1, invalid) {
            check(detail.contains("Invalid data found"), "the admin sees ffprobe's words: \(detail)")
        } else { check(false, "exit 1 + invalid data is a rejection: \(String(describing: v(1, invalid)))") }
        check(v(1, "x.mp4: Invalid data found when processing input")?.isValid == false, "invalid data alone")
        check(v(1, "[mov @ 0x1] moov atom not found")?.isValid == false, "moov atom alone")
        check(v(1, "[mov @ 0x1] error reading header")?.isValid == false, "error reading header")
        // Everything else says the TOOL is broken.
        check(v(6, "") == nil, "SIGABRT (status 6)")
        check(v(6, invalid) == nil, "a signal death is never a verdict, whatever it printed")
        check(v(134, "") == nil && v(127, "command not found") == nil && v(126, "Permission denied") == nil, "134 / 127 / 126")
        check(v(1, "dyld[1]: Library not loaded: /opt/homebrew/opt/x/lib/y.dylib\n  Reason: image not found") == nil, "dyld noise")
        check(v(1, "dyld[1]: Library not loaded: libz\nInvalid data found") == nil, "loader noise beats a stray marker")
        check(v(1, "error while loading shared libraries: libavcodec.so: cannot open shared object file") == nil, "ELF loader noise")
        check(v(1, "x.mp4: No such file or directory") == nil, "a vanished file is not 'bad data'")
        check(v(1, "") == nil && v(1, "something odd") == nil, "unknown or empty message")
        check(v(0, invalid) == nil, "status 0 is not a failure at all")
        check(v(2, invalid) == nil, "only status 1 is ffprobe's 'could not process' answer")
    }

    // ================================================================================
    // Real tools
    // ================================================================================

    guard let ffmpeg = eng3FindTool("ffmpeg"), let ffprobe = eng3FindTool("ffprobe"), fm.isExecutableFile(atPath: "/bin/bash") else {
        skipScenario("ENG3 flow scenarios need ffmpeg, ffprobe and /bin/bash")
        return
    }
    let sampleDir = fm.temporaryDirectory.appendingPathComponent("lt-eng3-sample-\(UUID().uuidString)")
    try? fm.createDirectory(at: sampleDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: sampleDir) }

    func make(_ name: String, _ args: [String]) -> String? {
        let path = sampleDir.path + "/" + name
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-nostdin", "-v", "error", "-y"] + args + [path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        return p.terminationStatus == 0 && fm.fileExists(atPath: path) ? path : nil
    }
    let testsrc = ["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25"]
    let sine = ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100"]
    guard let sample = make("sample.mp4", testsrc + sine + ["-t", "3", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "600k",
                                                          "-c:a", "aac", "-shortest"]),
          let audio = make("audio.mp4", sine + ["-t", "3", "-c:a", "aac", "-b:a", "128k", "-f", "ipod"]) else {
        skipScenario("ENG3 could not generate the sample clips")
        return
    }
    func newFlow() async -> Eng3Flow { await Eng3Flow(sampleMP4: sample, audioMP4: audio, realFfprobe: ffprobe) }

    // ================================================================================
    // ENG-1: a folder that cannot be created
    // ================================================================================

    suite("ENG3 ENG-1: a channel whose folder cannot be created fails ITSELF and starves nobody")
    do {
        let f = await newFlow()
        let chanA = f.channel                                   // `videos` is a regular file
        let chanC = f.addChannel("eng3c")                       // the channel folder itself is a regular file
        let chanB = f.addChannel("eng3b")                       // healthy
        try? fm.createDirectory(atPath: (chanA.videosPath(rootFolder: f.root) as NSString).deletingLastPathComponent,
                                withIntermediateDirectories: true)
        _ = fm.createFile(atPath: chanA.videosPath(rootFolder: f.root), contents: Data([1, 2, 3]))
        _ = fm.createFile(atPath: (chanC.videosPath(rootFolder: f.root) as NSString).deletingLastPathComponent, contents: Data([1]))

        let a = (0..<3).map { f.addVideo(chanA, ytId: "chanavid00\($0)", title: "A\($0)") }
        let c0 = f.addVideo(chanC, ytId: "chancvid000", title: "C0")
        let b = (0..<2).map { f.addVideo(chanB, ytId: "chanbvid00\($0)", title: "B\($0)") }
        // A is queued ahead of the healthy channel, and slots are limited: a poison head must not hold B back.
        await f.service.enqueue(videos: a, channel: chanA)
        await f.service.enqueue(video: c0, channel: chanC)
        await f.service.enqueue(videos: b, channel: chanB)

        await eng3WaitCheck("the healthy channel's videos become ready") { b.allSatisfy { f.isReady($0) } }
        await eng3WaitCheck("the failing ones are done") { f.idle }
        check(f.service.breaker.consecutiveFailures == 0 && !f.service.breaker.isOpen(now: f.svcClock.now),
              "a folder that cannot be created never opens the queue-wide breaker")
        for v in a + [c0] {
            let stored = f.video(v.id)
            check(stored?.downloadState == .error, "\(v.title) fails visibly: \(String(describing: stored?.downloadState))")
            checkEqual(stored?.downloadErrorKind ?? "", "transient", "\(v.title): charged like any per-video failure")
            checkEqual(stored?.attemptCount ?? 0, 1)
            check((stored?.downloadError ?? "").contains("Cannot create the channel folder"), "says what happened: \(stored?.downloadError ?? "")")
            check(stored?.nextAttemptAt != nil, "a retry is scheduled")
        }
        check(!f.starts.contains { $0.contains("chanavid") || $0.contains("chancvid") }, "yt-dlp never ran for the broken channels")
        checkEqual(f.starts.count, 2, "exactly the two healthy videos were downloaded")

        // The budget is the ordinary transient one: parked after five attempts, visibly.
        let t0 = f.svcClock.now
        for i in 1...4 {
            f.svcClock.advance(25 * 3600)
            let n = await f.service.requeueEligible(now: t0.addingTimeInterval(Double(i) * 25 * 3600))
            checkEqual(n, 4, "the four broken videos are retried (attempt \(i + 1))")
            await eng3WaitCheck("attempt \(i + 1) recorded") {
                (a + [c0]).allSatisfy { f.video($0.id)?.attemptCount == i + 1 && f.video($0.id)?.downloadState == .error } && f.idle
            }
        }
        for v in a + [c0] {
            check(f.video(v.id)?.nextAttemptAt == nil, "\(v.title) is parked after the fifth failure, not retried for ever")
        }
        await f.teardown()
    }

    suite("ENG3 ENG-1: a SYSTEMIC failure (disk full) still holds every video behind the breaker")
    do {
        let f = await newFlow()
        let chanB = f.addChannel("eng3b")
        let p0 = f.addVideo(f.channel, ytId: "envpoison01", title: "Poison 0")
        let p1 = f.addVideo(chanB, ytId: "envpoison02", title: "Poison 1")
        let h = f.addVideo(chanB, ytId: "healthyvid1", title: "Healthy, behind them")
        await f.service.enqueue(video: p0, channel: f.channel)
        await f.service.enqueue(videos: [p1, h], channel: chanB)
        await eng3WaitCheck("both slots fail with the disk-full text") { f.starts.count == 2 && f.idle }
        check(f.service.breaker.isOpen(now: f.svcClock.now), "the breaker holds the queue")
        await eng3Sleep(0.5)
        checkEqual(f.starts.count, 2, "the healthy video behind them does not start while the breaker is open")
        for v in [p0, p1, h] {
            let s = f.video(v.id)
            check(s?.downloadState == .queued && s?.downloadError == nil, "\(v.title) stays queued, no error: \(String(describing: s?.downloadState))")
            checkEqual(s?.attemptCount ?? -1, 0, "\(v.title): nothing charged")
        }
        checkEqual(f.errorEvents, 0, "no failure badge for a full disk")
        await f.teardown()
    }

    suite("ENG3 ENG-1: a systemic failure on the half-open probe sends the video to the back, so it cannot own every probe")
    do {
        let f = await newFlow()
        f.service.maintenanceInterval = 0.1
        let p0 = f.addVideo(f.channel, ytId: "envpoison01", title: "P0")
        let p1 = f.addVideo(f.channel, ytId: "envpoison02", title: "P1")
        let b0 = f.addVideo(f.channel, ytId: "healthyvid1", title: "B0")
        let b1 = f.addVideo(f.channel, ytId: "healthyvid2", title: "B1")
        await f.service.enqueue(videos: [p0, p1, b0, b1], channel: f.channel)
        await eng3WaitCheck("both slots die on the disk-full text") { f.starts.count == 2 && f.idle }
        check(f.service.breaker.isOpen(now: f.svcClock.now), "breaker open")

        var cycles = 0
        while !(f.isReady(b0) && f.isReady(b1)) && cycles < 8 {
            cycles += 1
            let n = f.starts.count
            f.svcClock.advance(5 * 3600)                        // past any breaker delay: one probe is due
            await eng3WaitCheck("cycle \(cycles): a probe starts", 10) { f.starts.count > n }
            await eng3WaitCheck("cycle \(cycles): it ends") { f.idle }
            await eng3Sleep(0.2)
        }
        check(f.isReady(b0) && f.isReady(b1), "the healthy videos got through after \(cycles) probe cycle(s)")
        let order = f.starts
        check(order.count > 4, "\(order)")
        if order.count > 4 {
            check(order[2].contains("envpoison01"), "probe 1 is the head of the queue: \(order[2])")
            check(order[3].contains("envpoison02"), "probe 2 is the NEXT video, the first was rotated back: \(order[3])")
            check(order[4].contains("healthyvid1"), "probe 3 is the healthy one: \(order[4])")
        }
        for v in [p0, p1] {
            let s = f.video(v.id)
            check(s?.downloadState == .queued && s?.downloadError == nil && s?.downloadErrorKind == nil,
                  "\(v.title) is still queued, not parked, no error: \(String(describing: s?.downloadState))")
            checkEqual(s?.attemptCount ?? -1, 0, "\(v.title): nothing charged")
        }
        checkEqual(f.errorEvents, 0)
        await f.teardown()
    }

    // ================================================================================
    // ENG-2: ffprobe misbehaving never deletes a good download
    // ================================================================================

    suite("ENG3 ENG-2: a crashing / missing / hanging / confused ffprobe never deletes a good download")
    do {
        let f = await newFlow()
        f.service.ffprobeTimeout = 1                            // the production value is 60 s (set per case below)
        let cases: [(mode: String, id: String, what: String)] = [
            ("abort", "probeabrt01", "ffprobe dies with SIGABRT"),
            ("exit134", "probe134001", "ffprobe exits 134"),
            ("exit127", "probe127001", "ffprobe exits 127"),
            ("dyld", "probedyld01", "dyld library-loading noise, exit 1"),
            ("empty", "probeempty1", "exit 0 with no output"),
            ("sleep", "probesleep1", "ffprobe hangs past the timeout"),
        ]
        var seen = 0
        for c in cases {
            f.service.ffprobeTimeout = c.mode == "sleep" ? 1 : 20
            f.setFfprobe(c.mode)
            let v = f.addVideo(ytId: c.id, title: c.what, duration: 3)
            await f.service.enqueue(video: v, channel: f.channel)
            await eng3WaitCheck("\(c.what): the video becomes ready (\(String(describing: f.video(v.id)?.downloadState)))", 40) { f.isReady(v) }
            seen += 1
            check(fm.fileExists(atPath: f.planned(v)), "\(c.what): the file is kept")
            checkEqual(f.video(v.id)?.attemptCount ?? -1, 0, "\(c.what): no attempt charged")
            check(f.video(v.id)?.downloadError == nil, "\(c.what): no error")
            checkEqual(f.starts.count, seen, "\(c.what): downloaded exactly once, never again")
        }
        checkEqual(f.errorEvents, 0, "no failure badge for a tool problem")
        check(!f.service.breaker.isOpen(now: f.svcClock.now) && f.service.breaker.consecutiveFailures == 0, "breaker untouched")
        await f.teardown()
    }

    suite("ENG3 ENG-2: ffprobe's clear 'bad file' answer still rejects (and a real truncated mp4 too)")
    do {
        let f = await newFlow()
        // 1. A fake ffprobe that says "Invalid data" about a file with a perfectly good header: structural
        //    checking alone would accept it, so only the rejection path can fail it.
        f.setFfprobe("invalid")
        let v1 = f.addVideo(ytId: "badfile0001", title: "ffprobe says invalid")
        await f.service.enqueue(video: v1, channel: f.channel)
        await eng3WaitCheck("rejected") { f.video(v1.id)?.downloadState == .error && f.idle }
        checkEqual(f.video(v1.id)?.downloadErrorKind ?? "", "corrupt")
        check((f.video(v1.id)?.downloadError ?? "").contains("Invalid data found"), "message: \(f.video(v1.id)?.downloadError ?? "")")
        check(!fm.fileExists(atPath: f.planned(v1)), "the rejected file is deleted")
        // 2. The REAL ffprobe on a header-valid but truncated mp4 (no moov atom): "moov atom not found".
        f.setFfprobe("real")
        f.setMode("trunc")
        let v2 = f.addVideo(ytId: "badfile0002", title: "truncated mp4")
        await f.service.enqueue(video: v2, channel: f.channel)
        await eng3WaitCheck("truncated mp4 rejected by the real ffprobe") { f.video(v2.id)?.downloadState == .error && f.idle }
        checkEqual(f.video(v2.id)?.downloadErrorKind ?? "", "corrupt")
        check(!fm.fileExists(atPath: f.planned(v2)), "deleted")
        // 3. Random bytes.
        f.setMode("garbage")
        let v3 = f.addVideo(ytId: "badfile0003", title: "garbage")
        await f.service.enqueue(video: v3, channel: f.channel)
        await eng3WaitCheck("garbage rejected") { f.video(v3.id)?.downloadState == .error && f.idle }
        checkEqual(f.video(v3.id)?.downloadErrorKind ?? "", "corrupt")
        check(!fm.fileExists(atPath: f.planned(v3)))
        await f.teardown()
    }

    suite("ENG3 ENG-2: adoption of a finished file survives a crashing or slow ffprobe, and still skips a bad one")
    do {
        let f = await newFlow()
        try? fm.createDirectory(atPath: f.videosDir(), withIntermediateDirectories: true)
        for (mode, id) in [("sleep", "adoptslow01"), ("abort", "adoptabrt01"), ("invalid", "adoptbad001")] {
            // Only the hanging fake needs the short limit; the others get a
            // generous one so a loaded box cannot turn a slow start into a timeout.
            f.service.ffprobeTimeout = mode == "sleep" ? 1 : 20
            f.setFfprobe(mode)
            let v = f.addVideo(ytId: id, title: "adopt \(mode)")       // added one at a time: the mode applies to this call only
            try? fm.copyItem(atPath: sample, toPath: f.planned(v))
            let n = await f.service.adoptFinishedDownloads()
            if mode == "invalid" {
                checkEqual(n, 0, "ffprobe called it bad: not adopted")
                check(!f.isReady(v) && fm.fileExists(atPath: f.planned(v)), "and never deleted by adoption")
            } else {
                checkEqual(n, 1, "\(mode): adopted by the structural check")
                check(f.isReady(v), "\(mode): ready")
            }
        }
        await f.teardown()
    }

    // ================================================================================
    // ENG-3: a creator-trimmed video
    // ================================================================================

    suite("ENG3 ENG-3: a video shorter than listed costs ONE extra download, then is accepted with its real length")
    do {
        let f = await newFlow()
        let v = f.addVideo(ytId: "trimmedvid1", title: "Trimmed after the sync", duration: 100)   // the sync said 100 s, the file has 3 s
        await f.service.enqueue(video: v, channel: f.channel)
        await eng3WaitCheck("attempt 1 is rejected") { f.video(v.id)?.downloadState == .error && f.idle }
        let first = f.video(v.id)
        checkEqual(first?.downloadErrorKind ?? "", "corrupt")
        checkEqual(first?.attemptCount ?? 0, 1)
        check((first?.downloadError ?? "").contains("of an expected 100 s"), "first check still enforces the listed length: \(first?.downloadError ?? "")")
        check(!fm.fileExists(atPath: f.planned(v)), "the short file is deleted once")
        checkEqual(f.starts.count, 1)

        let n = await f.service.requeueEligible(now: f.svcClock.now.addingTimeInterval(2 * 86400))
        checkEqual(n, 1)
        await eng3WaitCheck("attempt 2 is accepted") { f.isReady(v) }
        check(fm.fileExists(atPath: f.planned(v)), "kept")
        let d = f.video(v.id)?.durationSeconds ?? 0
        check(d > 2.5 && d < 3.6, "the probed length replaces the stale one: \(d)")
        let stored = await f.dbVideo(v.id)
        check((stored?.durationSeconds ?? 0) > 2.5 && (stored?.durationSeconds ?? 0) < 3.6, "and is persisted: \(stored?.durationSeconds ?? -1)")
        checkEqual(f.video(v.id)?.attemptCount ?? -1, 0)
        checkEqual(f.starts.count, 2, "two downloads in total, not five")
        await f.teardown()
    }

    suite("ENG3 ENG-3: a transient failure in between does not earn the waiver; a rejected length does")
    do {
        let f = await newFlow()
        f.setMode("fail_transient")
        let v = f.addVideo(ytId: "trimmedvid2", title: "Network first, then short", duration: 100)
        await f.service.enqueue(video: v, channel: f.channel)
        await eng3WaitCheck("attempt 1: network failure") { f.video(v.id)?.downloadState == .error && f.idle }
        checkEqual(f.video(v.id)?.downloadErrorKind ?? "", "transient")
        f.setMode("normal")
        var n = await f.service.requeueEligible(now: f.svcClock.now.addingTimeInterval(2 * 86400))
        checkEqual(n, 1)
        await eng3WaitCheck("attempt 2: the length is still enforced (nothing was ever rejected for it)") {
            f.video(v.id)?.attemptCount == 2 && f.video(v.id)?.downloadState == .error && f.idle
        }
        checkEqual(f.video(v.id)?.downloadErrorKind ?? "", "corrupt")
        n = await f.service.requeueEligible(now: f.svcClock.now.addingTimeInterval(4 * 86400))
        checkEqual(n, 1)
        await eng3WaitCheck("attempt 3: accepted after the rejection") { f.isReady(v) }
        checkEqual(f.starts.count, 3)
        await f.teardown()
    }

    suite("ENG3 ENG-3: only the length is waived: a file that is not an mp4 is still rejected on the retry")
    do {
        let f = await newFlow()
        let v = f.addVideo(ytId: "trimmedvid3", title: "Short, then garbage", duration: 100)
        await f.service.enqueue(video: v, channel: f.channel)
        await eng3WaitCheck("attempt 1 rejected (too short)") { f.video(v.id)?.downloadState == .error && f.idle }
        f.setMode("garbage")
        let n = await f.service.requeueEligible(now: f.svcClock.now.addingTimeInterval(2 * 86400))
        checkEqual(n, 1)
        await eng3WaitCheck("attempt 2 rejected again (not a video)") { f.video(v.id)?.attemptCount == 2 && f.video(v.id)?.downloadState == .error && f.idle }
        check(!f.isReady(v) && !fm.fileExists(atPath: f.planned(v)))
        await f.teardown()
    }

    // ================================================================================
    // FS-2: yt-dlp's own thumbnail after a remux / in audio mode
    // ================================================================================

    suite("ENG3 FS-2: audio mode keeps yt-dlp's <video>.mp4.jpg as the thumbnail (an audio-only file has no frame to extract)")
    do {
        let f = await newFlow()
        f.appState.settings.downloadQuality = .audio
        f.setMode("audio_thumb")
        let v = f.addVideo(ytId: "audiothumb1", title: "Audio only")
        await f.service.enqueue(video: v, channel: f.channel)
        await eng3WaitCheck("ready") { f.isReady(v) }
        let thumb = f.video(v.id)?.thumbnailPath ?? ""
        check(!thumb.isEmpty && fm.fileExists(atPath: thumb), "the video has a thumbnail: '\(thumb)'")
        checkEqual((try? String(contentsOfFile: thumb, encoding: .utf8)) ?? "", "THUMB-A", "it is yt-dlp's own image")
        let left = ((try? fm.contentsOfDirectory(atPath: f.videosDir())) ?? []).sorted()
        checkEqual(left.count, 1, "only the video is left in the videos folder: \(left)")
        check(left.first?.hasSuffix(".mp4") == true)
        await f.teardown()
    }

    suite("ENG3 FS-2: <video>.jpg wins over <video>.mp4.jpg, and every leftover is removed")
    do {
        let f = await newFlow()
        f.setMode("thumb_both")
        let v = f.addVideo(ytId: "thumbboth01", title: "Both thumbnails")
        await f.service.enqueue(video: v, channel: f.channel)
        await eng3WaitCheck("ready") { f.isReady(v) }
        let thumb = f.video(v.id)?.thumbnailPath ?? ""
        checkEqual((try? String(contentsOfFile: thumb, encoding: .utf8)) ?? "", "FIRST", "the normal name is the first choice")
        let left = (try? fm.contentsOfDirectory(atPath: f.videosDir())) ?? []
        checkEqual(left.count, 1, "no stray thumbnail left behind: \(left)")
        await f.teardown()

        let g = await newFlow()
        g.setMode("thumb_webp")
        let w = g.addVideo(ytId: "thumbwebp01", title: "Unconverted webp after a remux")
        await g.service.enqueue(video: w, channel: g.channel)
        await eng3WaitCheck("ready") { g.isReady(w) }
        let webp = g.video(w.id)?.thumbnailPath ?? ""
        checkEqual((try? String(contentsOfFile: webp, encoding: .utf8)) ?? "", "WEBP", "<video>.mp4.webp is a candidate too")
        checkEqual(((try? fm.contentsOfDirectory(atPath: g.videosDir())) ?? []).count, 1, "and nothing stray remains")
        await g.teardown()
    }
}
