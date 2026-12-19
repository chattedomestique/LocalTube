import Foundation
import SQLite3
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// P1a regression tests: the download engine after the Phase 4 review.
//
//   LC-1 / GB-1 / SC-3 / LM-1 / LD-1 / RA-1 / RB-1  a low-disk hold lifts by itself; the floor holds mid-download
//   SC-8 / UP-2 / LM-11                              a missing ffprobe never fails or stalls a download
//   UP-1                                             the owner's yt-dlp config is honoured
//   HB-1                                             a poison video cannot starve the queue
//   SC-2                                             wake settle, requeueEligible is cheap and idempotent
//   LM-4 / LM-5 / LM-6 / LM-7 / LM-8 / LM-9 / LM-10  completion, adoption, naming, validator, persistence, counters
//   UP-3 / UP-4 / GB-9                               leftovers swept, one directory listing per channel
//   SC-9 / AC-1                                      helpers die with the player and never launch after a stop
//   LC-6                                             a yanked volume is a pause, not a failure
//   ENG1 pass 2: CG-12 (an offline night is a hold, no attempt spent), LC-8 (nothing starts before the
//   library has loaded), LC-10 (quit: one snapshot, no stale process record)
//
// Pure pieces first, then REAL flows: a fake yt-dlp script (with extra modes), the real ffprobe /
// ffmpeg when present, a real temp SQLite database behind a LibraryStore, an AppState with an
// injected gate clock. Nothing touches Application Support. Helpers are prefixed `p1a` / `P1a`
// because every test file is compiled into one module.

// MARK: - Fixtures

private final class P1aClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ d: Date) { current = d }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
    func set(_ d: Date) { lock.lock(); current = d; lock.unlock() }
}

/// What the stubbed free-space sampler reports.
private final class P1aFree {
    var value: Int64?
    init(_ value: Int64?) { self.value = value }
}

private let p1aUTC: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

private func p1aDate(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    p1aUTC.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

private let p1aGB: Int64 = 1_073_741_824

private func p1aFindTool(_ name: String) -> String? {
    ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        .map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

@MainActor
// Generous default: see dsfWait in DownloadServiceFlowTests (the Linux pipe-EOF race can add 10-15 s).
private func p1aWait(_ timeout: TimeInterval = 30, _ cond: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return cond()
}

@MainActor
private func p1aWaitCheck(_ message: @autoclosure () -> String = "", _ timeout: TimeInterval = 30,
                          file: StaticString = #file, line: UInt = #line, _ cond: () -> Bool) async {
    let ok = await p1aWait(timeout, cond)
    check(ok, message(), file: file, line: line)
}

private func p1aSleep(_ seconds: TimeInterval) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

/// Fake yt-dlp. Mode is read from `$CTL/mode` at each start:
///   normal / fail_transient / fail_permanent / fail_tool / exit1_file / yank / offline
/// A video whose output path contains `poisonvid01` always dies with a
/// permission error (a root-owned leftover). A download counts to 60 % writing
/// the percentage into `<out>.part`, then waits for `$CTL/finish`.
private let p1aFakeYtDlp = #"""
#!/bin/bash
CTL="__CTL__"
LIB="__LIB__"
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
  *poisonvid01*)
    echo "ERROR: unable to open for writing: [Errno 13] Permission denied: '$out.part'" >&2
    sleep 0.4
    exit 1;;
esac
case "$mode" in
  fail_permanent)
    echo "ERROR: [youtube] xxxxxxxxxxx: Private video. Sign in if you've been granted access to this video" >&2
    sleep 0.4
    exit 1;;
  fail_transient)
    echo "ERROR: unable to download video data: HTTP Error 503: Service Unavailable" >&2
    sleep 0.4
    exit 1;;
  fail_tool)
    echo "ERROR: Requested format is not available. Use --list-formats for a list of available formats" >&2
    sleep 0.4
    exit 1;;
  offline)
    echo "ERROR: [youtube] abcdefghijk: Unable to download webpage: <urlopen error [Errno -3] Temporary failure in name resolution> (caused by URLError(gaierror(-3, 'Temporary failure in name resolution')))" >&2
    sleep 0.4
    exit 1;;
  yank)
    rm -rf "$LIB"
    echo "ERROR: unable to download video data: HTTP Error 503: Service Unavailable" >&2
    sleep 0.4
    exit 1;;
esac
bash -c 'sleep 300 & echo $! >> "$0"; echo $! > "$1"; wait' "$CTL/pids" "$CTL/sleep.$$" &
HELPER=$!
echo $HELPER >> "$CTL/pids"
pct=0
[ -f "$out.part" ] && pct=$(cat "$out.part" 2>/dev/null)
case "$pct" in ''|*[!0-9]*) pct=0;; esac
[ -f "$CTL/lowresume" ] && pct=0    # a resumed stream that counts from its own zero again
while [ "$pct" -lt 60 ]; do
  pct=$((pct+10))
  echo "$pct" > "$out.part"
  printf '[download]  %d.0%% of 10.00MiB at 1.00MiB/s ETA 00:05\n' "$pct"
  sleep 0.2
done
printf '[download]  %d.0%% of 10.00MiB at 1.00MiB/s ETA 00:05\n' "$pct"
while [ ! -f "$CTL/finish" ]; do sleep 0.05; done
cp "$CTL/sample.mp4" "$out"
rm -f "$out.part"
kill "$(cat "$CTL/sleep.$$" 2>/dev/null)" 2>/dev/null
wait $HELPER 2>/dev/null
if [ "$mode" = "exit1_file" ]; then
  echo "x" > "$out.webp"
  echo "ERROR: Preprocessing: Conversion failed!" >&2
  sleep 0.3
  exit 1
fi
echo "[download] 100% of 10.00MiB in 00:01"
exit 0
"""#

/// A fake ffprobe that hangs (an adoption probe still running when the player opens).
private let p1aSlowProbe = #"""
#!/bin/bash
echo $$ >> "__CTL__/pids"
sleep 30 &
echo $! >> "__CTL__/pids"
wait
"""#

@MainActor
private final class P1aFlow {
    let dir: URL
    let root: String
    let ctl: String
    let clock: P1aClock
    let db: DatabaseService
    let defaults: UserDefaults
    let suiteName: String
    let appState: AppState
    let service: DownloadService
    let channel: Channel
    let free = P1aFree(nil)
    var events: [DownloadEvent] = []

    var gate: DownloadGate { appState.downloadGate }

    /// `open == true` starts the fake gate clock inside the 23:00-04:00 window.
    init(open: Bool, sampleMP4: String, ffprobe: String? = nil) async {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-p1a-\(UUID().uuidString)", isDirectory: true)
        root = dir.appendingPathComponent("library").path
        ctl = dir.appendingPathComponent("ctl").path
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: ctl, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(atPath: sampleMP4, toPath: ctl + "/sample.mp4")
        try? "normal".write(toFile: ctl + "/mode", atomically: true, encoding: .utf8)

        let script = dir.appendingPathComponent("fake-yt-dlp").path
        try? p1aFakeYtDlp
            .replacingOccurrences(of: "__CTL__", with: ctl)
            .replacingOccurrences(of: "__LIB__", with: root)
            .write(toFile: script, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)

        clock = P1aClock(open ? p1aDate(18, 23, 30) : p1aDate(18, 12, 0))
        db = DatabaseService(path: dir.appendingPathComponent("library.sqlite").path,
                             backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true))
        suiteName = "lt.test.p1a.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let c = clock
        let gate = DownloadGate(now: { c.now }, calendar: { p1aUTC }, graceSeconds: 120, heartbeat: 60)
        appState = AppState(library: LibraryStore(database: db, userDefaults: defaults), downloadGate: gate)
        service = appState.downloadService
        channel = Channel(displayName: "P1a", type: .custom, folderName: "p1a")

        appState.settings.downloadFolderPath = root
        appState.setup()
        service.toolOverrides = DownloadToolOverrides(
            ytDlp: script, ffprobe: ffprobe ?? p1aFindTool("ffprobe"), ffmpeg: p1aFindTool("ffmpeg"))
        service.processStoreOverride = ActiveProcessStore(fileURL: dir.appendingPathComponent("active.json"))
        let freeValue = free
        service.freeBytesProvider = { _ in freeValue.value }
        service.clock = { c.now }
        service.wakeSettleDelay = 0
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
    func addVideo(ytId: String = "abcdefghijk", title: String? = nil, id: UUID = UUID()) -> Video {
        let v = Video(id: id, channelId: channel.id, youtubeVideoId: ytId, title: title ?? "Video \(ytId)")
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
    func planned(_ v: Video) -> String {
        OutputNaming.plannedPath(youtubeId: v.youtubeVideoId, uuid: v.id, in: videosDir) ?? "?"
    }
    var errorEvents: Int { events.filter { if case .error = $0 { return true } else { return false } }.count }
    var pausedEvents: Int { events.filter { if case .paused = $0 { return true } else { return false } }.count }
    var completedEvents: Int { events.filter { if case .completed = $0 { return true } else { return false } }.count }
    var isLowDisk: Bool { if case .pausedLowDisk = gate.evaluateNow() { return true } else { return false } }

    /// Never leaves a process or a Task behind.
    func teardown() async {
        service.suspendAll(reason: "test teardown")
        for item in appState.downloadQueue { item.processes.terminateAll(grace: 0.2) }
        _ = await p1aWait(3) { self.appState.downloadQueue.allSatisfy { $0.task == nil } }
        for pid in pids where ShellRunner.isProcessAlive(pid) { kill(pid, SIGKILL) }
        await appState.library.flushPersistence()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }
}

// Raw SQLite access, to break and repair the database behind the engine's back.
private func p1aRawExec(_ path: String, _ sql: String) -> Bool {
    var handle: OpaquePointer?
    guard sqlite3_open(path, &handle) == SQLITE_OK, let h = handle else { return false }
    defer { sqlite3_close(h) }
    sqlite3_busy_timeout(h, 2000)
    return sqlite3_exec(h, sql, nil, nil, nil) == SQLITE_OK
}

// MARK: - Entry point

@MainActor
func runP1aEngineFixTests() async {
    let fm = FileManager.default

    // ================================================================================
    // Pure pieces
    // ================================================================================

    suite("P1a UP-1: yt-dlp is NOT told to ignore the owner's config (cookies, proxy, extractor args)")
    do {
        let id = "dQw4w9WgXcQ"
        var all: [[String]] = []
        all.append((try? YtDlpArguments.download(videoId: id, outputPath: "/l/x.mp4", quality: .best)) ?? [])
        all.append((try? YtDlpArguments.title(videoId: id)) ?? [])
        all.append((try? YtDlpArguments.thumbnail(videoId: id, outputBase: "/l/x")) ?? [])
        all.append((try? YtDlpArguments.listChannel(channelRef: "UCuAXFkgsw1L7xaCfnd5JJOw")) ?? [])
        all.append((try? YtDlpArguments.banner(channelRef: "UCuAXFkgsw1L7xaCfnd5JJOw")) ?? [])
        for args in all {
            check(!args.isEmpty && !args.contains("--ignore-config"), "no --ignore-config: \(args)")
            check(args.filter { $0 == "--" }.count == 1 && args.last?.hasPrefix("https://www.youtube.com/") == true,
                  "the -- separator and the URL-last rule stay")
        }
    }

    suite("P1a LM-7: valid short and tiny files are videos; only implausible stubs are rejected")
    do {
        func probe(duration: Double?, size: Int64?, format: String = "mov,mp4,m4a,3gp,3g2,mj2",
                   streams: [(String, String)] = [("video", "h264"), ("audio", "aac")]) -> MediaProbe {
            MediaProbe(formatName: format, duration: duration, sizeBytes: size,
                       streams: streams.map { MediaProbe.Stream(codecType: $0.0, codecName: $0.1) })
        }
        func v(_ p: MediaProbe, mode: ValidationMode = .video, expected: Double? = nil) -> MediaValidator.Verdict {
            MediaValidator.evaluate(probe: p, expectedDuration: expected, mode: mode)
        }
        // The four files the review probed with the real ffprobe.
        checkEqual(v(probe(duration: 1.2, size: 40_688)), .ok(duration: 1.2), "1.2 s 360p+audio, 40 KB")
        checkEqual(v(probe(duration: 2.0, size: 16_970)), .ok(duration: 2.0), "2 s 180p, 17 KB")
        checkEqual(v(probe(duration: 3.0, size: 48_415, streams: [("audio", "aac")]), mode: .audio), .ok(duration: 3.0), "3 s audio-only, 48 KB")
        checkEqual(v(probe(duration: 1.0, size: 70_000)), .ok(duration: 1.0), "exactly 1.0 s")
        checkEqual(v(probe(duration: 0.5, size: 20_000)), .ok(duration: 0.5), "0.5 s is the shortest accepted")
        // Still rejected: nothing, stubs, and files far too small for their claimed length.
        checkEqual(v(probe(duration: 60, size: 0)), .rejected(.tooSmall(bytes: 0)))
        checkEqual(v(probe(duration: 60, size: 1_023)), .rejected(.tooSmall(bytes: 1_023)), "under the hard floor")
        checkEqual(v(probe(duration: 60, size: 65_535)), .rejected(.tooSmall(bytes: 65_535)), "60 s in 64 KB is a stub")
        checkEqual(v(probe(duration: 600, size: 40_000)), .rejected(.tooSmall(bytes: 40_000)), "10 min in 40 KB is a stub")
        checkEqual(v(probe(duration: 0.4, size: 70_000)), .rejected(.invalidDuration))
        check(MediaValidator.minimumBytesPerSecond < 8_485, "the floor sits below the lightest probed real clip")
    }

    suite("P1a SC-8: structural verdict when ffprobe is absent (ftyp box / EBML header, non-trivial size)")
    do {
        var mp4 = Data([0, 0, 0, 0x20]); mp4.append(Data("ftypisom".utf8)); mp4.append(Data(count: 20))
        let webm = Data([0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81, 0x01, 0x42, 0xF7, 0x81])
        checkEqual(MediaValidator.structuralVerdict(head: mp4, fileSize: 5_000_000, expectedDuration: 212), .ok(duration: 212),
                   "keeps the duration the sync knew")
        checkEqual(MediaValidator.structuralVerdict(head: mp4, fileSize: 5_000_000, expectedDuration: nil), .ok(duration: 0),
                   "duration 0, as 1.0.37 stored")
        checkEqual(MediaValidator.structuralVerdict(head: webm, fileSize: 5_000_000, expectedDuration: nil), .ok(duration: 0),
                   "WebM / Matroska header is plausible")
        checkEqual(MediaValidator.structuralVerdict(head: mp4, fileSize: 40_000, expectedDuration: nil), .ok(duration: 0),
                   "a small file is fine (LM-7)")
        checkEqual(MediaValidator.structuralVerdict(head: mp4, fileSize: 900, expectedDuration: nil), .rejected(.tooSmall(bytes: 900)))
        checkEqual(MediaValidator.structuralVerdict(head: mp4, fileSize: 0, expectedDuration: nil), .rejected(.tooSmall(bytes: 0)))
        let junk = Data((0..<64).map { UInt8(($0 &* 37) & 0xFF) })
        checkEqual(MediaValidator.structuralVerdict(head: junk, fileSize: 200_000, expectedDuration: nil),
                   .rejected(.wrongContainer(name: "unrecognised file header")), "random bytes are not a video")
        checkEqual(MediaValidator.structuralVerdict(head: Data(), fileSize: 200_000, expectedDuration: nil),
                   .rejected(.wrongContainer(name: "unrecognised file header")), "empty head")
        checkEqual(MediaValidator.structuralVerdict(head: mp4, fileSize: 10_000, expectedDuration: .nan), .ok(duration: 0), "NaN expected is ignored")
    }

    suite("P1a SC-8: ffprobe is recommended, never required")
    do {
        let s = DependencyStatus(python3: true, ytDlp: true, ffmpeg: true, ffprobe: false)
        checkEqual(s.gateHealth(checked: true), .ok, "gate does not block on ffprobe")
        check(s.allSatisfied && s.missingNames.isEmpty, "not 'missing'")
        checkEqual(s.recommendedMissingNames, ["ffprobe"], "reported as a recommendation")
        checkEqual(DependencyStatus(python3: true, ytDlp: true, ffmpeg: true, ffprobe: true).recommendedMissingNames, [])
        checkEqual(DependencyStatus(python3: true, ytDlp: true, ffmpeg: false, ffprobe: false).gateHealth(checked: true),
                   .missing(["ffmpeg"]), "ffprobe is never listed as missing")
    }

    suite("P1a HB-1 / LC-6: systemic vs path-specific environment failures")
    do {
        func systemic(_ lines: [String]) -> Bool { DownloadFailureClassifier.isSystemicEnvironment(errorLines: lines) }
        func kind(_ lines: [String]) -> DownloadFailureKind { DownloadFailureClassifier.classify(errorLines: lines, exitCode: 1, wasStalled: false) }
        for text in ["ERROR: unable to write data: [Errno 28] No space left on device",
                     "ERROR: [Errno 30] Read-only file system: '/Volumes/X/a.part'",
                     "OSError: [Errno 6] Device not configured",
                     "OSError: [Errno 19] No such device",
                     "ERROR: Postprocessing: ffprobe and ffmpeg not found",
                     "ERROR: yt-dlp could not be launched",
                     "ERROR: No such file or directory: '/Volumes/Library/a.part'"] {
            checkEqual(kind([text]), .environment, "environment: \(text)")
            check(systemic([text]), "systemic: \(text)")
        }
        for text in ["ERROR: [Errno 13] Permission denied: '/Volumes/Lib/a/x.mp4'",
                     "ERROR: [Errno 5] Input/output error",
                     "ERROR: unable to open for writing: 'x.part'"] {
            checkEqual(kind([text]), .environment)
            check(!systemic([text]), "path-specific: \(text)")
        }
        check(systemic(["ERROR: Permission denied", "ERROR: No space left on device"]), "a disk-full line wins")
        check(systemic([]), "no text at all (a launch failure) holds the queue")
        checkEqual(kind(["ERROR: [Errno 54] Connection reset by peer"]), .transient, "errno 54 is not errno 5")
        checkEqual(kind(["OSError: [Errno 60] Operation timed out"]), .transient, "errno 60 is not errno 6")
    }

    suite("P1a LM-6: a file named for ANOTHER video id that shares our uuid8 is not ours")
    do {
        let u8 = "1A2B3C4D"
        let mine = "dQw4w9WgXcQ", other = "AbCdEfGhIjK"
        check(OutputNaming.belongsToVideo(fileName: "\(mine)-\(u8).mp4", uuid8: u8, youtubeId: mine), "own id-named file")
        check(!OutputNaming.belongsToVideo(fileName: "\(other)-\(u8).mp4", uuid8: u8, youtubeId: mine), "other id-named file")
        check(!OutputNaming.belongsToVideo(fileName: "\(other)-\(u8).mp4.part", uuid8: u8, youtubeId: mine), "its .part too")
        check(OutputNaming.belongsToVideo(fileName: "\(other)-\(u8).mp4", uuid8: u8), "without an id the old rule applies")
        check(OutputNaming.belongsToVideo(fileName: "my-new-song-\(u8).mp4", uuid8: u8, youtubeId: mine), "an 11-character old title slug stays ours")
        check(OutputNaming.belongsToVideo(fileName: "cartoon-\(u8).mp4", uuid8: u8, youtubeId: mine), "old slug names stay ours")
        check(!OutputNaming.belongsToVideo(fileName: "under_score-\(u8).mp4", uuid8: u8, youtubeId: mine), "an id with '_' is certainly another video's")
        check(!OutputNaming.isFinalFile(fileName: "\(other)-\(u8).mp4", uuid8: u8, extensions: ["mp4"], youtubeId: mine))
        check(OutputNaming.isFinalFile(fileName: "\(mine)-\(u8).mp4", uuid8: u8, extensions: ["mp4"], youtubeId: mine))

        let d = NSTemporaryDirectory() + "lt-p1a-naming-\(UUID().uuidString)"
        try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: d) }
        fm.createFile(atPath: d + "/\(other)-\(u8).mp4", contents: Data(repeating: 1, count: 4000))   // A's finished file
        check(OutputNaming.adoptExisting(in: d, uuid8: u8, youtubeId: mine) == nil, "B does not adopt A's finished file")
        checkEqual(OutputNaming.adoptExisting(in: d, uuid8: u8, youtubeId: other) ?? "", d + "/\(other)-\(u8).mp4", "A still does")
        checkEqual(OutputNaming.adoptExisting(in: d, uuid8: u8) ?? "", d + "/\(other)-\(u8).mp4", "no id: the old behaviour")
    }

    suite("P1a UP-4: one directory snapshot answers every adoption lookup")
    do {
        let d = NSTemporaryDirectory() + "lt-p1a-snap-\(UUID().uuidString)"
        try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: d) }
        check(OutputNaming.snapshot(of: d + "/missing") == nil, "unreadable directory")
        for i in 0..<300 {
            fm.createFile(atPath: d + String(format: "/some-title-%08X.mp4.part", 0xA0000000 + i), contents: Data(repeating: 1, count: 10 + i))
        }
        fm.createFile(atPath: d + "/slug-1A2B3C4D.mp4.part", contents: Data(repeating: 1, count: 500))
        fm.createFile(atPath: d + "/notes.txt", contents: Data())
        fm.createFile(atPath: d + "/x.mp4", contents: Data())
        guard let snap = OutputNaming.snapshot(of: d) else { check(false, "snapshot"); return }
        checkEqual(snap.allNames.count, 303)
        for u8 in ["1A2B3C4D", "A0000000", "A000012B", "DEADBEEF", "1a2b3c4d"] {
            checkEqual(OutputNaming.adoptExisting(in: snap, uuid8: u8), OutputNaming.adoptExisting(in: d, uuid8: u8),
                       "snapshot and directory lookups agree for \(u8)")
        }
        checkEqual(OutputNaming.adoptExisting(in: snap, uuid8: "1A2B3C4D") ?? "", d + "/slug-1A2B3C4D.mp4")
        check(OutputNaming.adoptExisting(in: snap, uuid8: "short") == nil)
    }

    suite("P1a UP-3: staleArtifactNames picks only partial leftovers of this video")
    do {
        let u8 = "1A2B3C4D", id = "dQw4w9WgXcQ"
        let names = [
            "oldslug-\(u8).mp4",                  // the final file we keep
            "othertitle-\(u8).f137.mp4.part",     // loser base partials
            "othertitle-\(u8).f140.m4a.part",
            "othertitle-\(u8).mp4.part",
            "othertitle-\(u8).mp4.ytdl",
            "othertitle-\(u8).temp.mp4",
            "othertitle-\(u8).mp4",               // a finished file of another base: never swept
            "oldslug-\(u8).jpg",                  // thumbnail: never swept
            "unrelated-9F8E7D6C.mp4.part",        // another video
            "AbCdEfGhIjK-\(u8).mp4.part",         // a uuid8 collision with another id
            "notes.txt",
        ]
        let stale = Set(OutputNaming.staleArtifactNames(in: names, uuid8: u8, youtubeId: id, keepingFinalFileName: "oldslug-\(u8).mp4"))
        checkEqual(stale, ["othertitle-\(u8).f137.mp4.part", "othertitle-\(u8).f140.m4a.part", "othertitle-\(u8).mp4.part",
                           "othertitle-\(u8).mp4.ytdl", "othertitle-\(u8).temp.mp4"])
        check(OutputNaming.staleArtifactNames(in: [], uuid8: u8, youtubeId: id, keepingFinalFileName: "x.mp4").isEmpty)
    }

    suite("P1a SC-9: a stop request latches the item's launch guard before anything is killed")
    do {
        let item = DownloadQueueItem(videoId: UUID(), videoTitle: "t", channelName: "c")
        check(item.launchGuard.mayLaunch(), "fresh item may launch")
        item.requestStop(.suspend(reason: "x"))
        check(!item.launchGuard.mayLaunch(), "suspend blocks launches")
        item.beginRun()
        check(item.launchGuard.mayLaunch() && item.stopRequest.isNone && item.runGeneration == 1, "a new run starts clean")
        item.requestStop(.delete)
        check(!item.launchGuard.mayLaunch(), "delete blocks launches")
        item.requestStop(.suspend(reason: "weaker"))
        check(!item.launchGuard.mayLaunch(), "a weaker request never unlatches")
        let g = P1aLaunchGuard()
        check(g.mayLaunch()); g.setBlocked(true); check(!g.mayLaunch()); g.setBlocked(false); check(g.mayLaunch())
    }

    // ================================================================================
    // Real files (tiny valid clips through the real ffprobe)
    // ================================================================================

    let ffmpeg = p1aFindTool("ffmpeg"), ffprobe = p1aFindTool("ffprobe")
    guard let ffmpeg, let ffprobe, fm.isExecutableFile(atPath: "/bin/bash") else {
        print("  skipped: P1a flow scenarios need ffmpeg, ffprobe and /bin/bash")
        return
    }
    let sampleDir = fm.temporaryDirectory.appendingPathComponent("lt-p1a-sample-\(UUID().uuidString)")
    try? fm.createDirectory(at: sampleDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: sampleDir) }

    @discardableResult
    func run(_ exe: String, _ args: [String]) -> (status: Int32, out: Data) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, Data()) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, data)
    }
    func make(_ name: String, _ args: [String]) -> String? {
        let path = sampleDir.path + "/" + name
        let r = run(ffmpeg, ["-nostdin", "-v", "error", "-y"] + args + [path])
        return r.status == 0 && fm.fileExists(atPath: path) ? path : nil
    }
    func validate(_ path: String, mode: ValidationMode = .video) -> MediaValidator.Verdict {
        let r = run(ffprobe, MediaValidator.ffprobeArguments(for: path))
        return MediaValidator.evaluate(ffprobeOutput: r.status == 0 ? r.out : nil, expectedDuration: nil, mode: mode)
    }
    let testsrc = ["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25"]
    let sine = ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100"]

    suite("P1a LM-7: REAL tiny clips (real ffprobe) validate")
    if let clip = make("short-360p.mp4", testsrc + sine + ["-t", "1.2", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "200k",
                                                          "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "48k", "-shortest"]) {
        let size = ((try? fm.attributesOfItem(atPath: clip))?[.size] as? NSNumber)?.int64Value ?? 0
        check(validate(clip).isValid, "1.2 s clip (\(size) bytes) must be a valid video: \(validate(clip))")
    } else { check(false, "ffmpeg could not make the 1.2 s clip") }
    if let clip = make("short-180p.mp4", ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=12", "-t", "2", "-c:v", "libx264",
                                          "-preset", "ultrafast", "-b:v", "50k", "-pix_fmt", "yuv420p"]) {
        check(validate(clip).isValid, "2 s 180p clip must be valid: \(validate(clip))")
    } else { check(false, "ffmpeg could not make the 2 s clip") }
    if let clip = make("audio-3s.mp4", sine + ["-t", "3", "-c:a", "aac", "-b:a", "128k", "-f", "ipod"]) {
        check(validate(clip, mode: .audio).isValid, "3 s audio-only clip is valid in audio mode: \(validate(clip, mode: .audio))")
    } else { check(false, "ffmpeg could not make the audio clip") }

    // The 3 s sample every flow downloads.
    guard let sample = make("sample.mp4", testsrc + sine + ["-t", "3", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "600k",
                                                          "-c:a", "aac", "-shortest"]),
          let sampleSize = (try? fm.attributesOfItem(atPath: sample))?[.size] as? NSNumber, sampleSize.int64Value > 70_000 else {
        print("  skipped: could not generate the sample mp4 (flow scenarios not run)")
        return
    }

    // ================================================================================
    // LC-1 family: low disk
    // ================================================================================

    suite("P1a LC-1: free space is sampled even while the window is closed, and a low sample is the verdict")
    do {
        let f = await P1aFlow(open: false, sampleMP4: sample)
        f.free.value = 1 * p1aGB
        let v = f.addVideo(title: "Low disk, closed window")
        await f.service.enqueue(video: v, channel: f.channel)
        checkEqual(f.gate.inputs.freeBytes ?? -1, 1 * p1aGB, "sampled BEFORE the gate check, not only when the gate is open")
        check(f.isLowDisk, "lowDisk outranks the closed window: \(f.gate.evaluateNow())")
        check(f.starts.isEmpty && f.item(v.id)?.state == .waiting)
        await f.teardown()
    }

    suite("P1a LC-1: low sample -> paused; plenty of space -> within one tick the queued item starts")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        f.service.maintenanceInterval = 0.1
        f.free.value = 1 * p1aGB
        let v = f.addVideo(title: "Waits for room")
        await f.service.enqueue(video: v, channel: f.channel)
        check(f.isLowDisk, "1 GB free < the 5 GB floor: \(f.gate.evaluateNow())")
        await p1aSleep(0.5)
        check(f.starts.isEmpty && f.item(v.id)?.state == .waiting, "nothing starts while the disk is low")
        check(f.video(v.id)?.downloadState == .queued && f.errorEvents == 0, "queued, not failed")

        f.free.value = 100 * p1aGB                       // the parent emptied the Trash
        await p1aWaitCheck("the hold lifts by itself and the item starts", 5) { f.starts.count == 1 }
        check(!f.isLowDisk, "verdict is open again: \(f.gate.evaluateNow())")
        checkEqual(f.gate.inputs.freeBytes ?? -1, 100 * p1aGB, "the gate holds the fresh sample")
        f.touch("finish")
        await p1aWaitCheck("") { f.video(v.id)?.downloadState == .ready }
        checkEqual(f.errorEvents, 0)
        await f.teardown()
    }

    suite("P1a LC-1: the floor is enforced WHILE a download runs (suspended, kept, not failed)")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        f.service.maintenanceInterval = 0.1
        f.free.value = 100 * p1aGB
        let v = f.addVideo(title: "Fills the disk")
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("download running") { f.starts.count == 1 && (f.video(v.id)?.downloadProgress ?? 0) >= 0.3 }
        let path = f.starts.first ?? ""

        f.free.value = 1 * p1aGB                         // the download itself ate the disk
        await p1aWaitCheck("the tick pushes the gate to lowDisk and the whole tree dies", 4) { f.isLowDisk && f.allDead }
        await p1aWaitCheck("item back to waiting, slot released") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        let paused = f.video(v.id)
        check(paused?.downloadState == .queued, "video queued, not error: \(String(describing: paused?.downloadState))")
        check((paused?.downloadProgress ?? 0) >= 0.3, "progress kept: \(paused?.downloadProgress ?? -1)")
        check(paused?.downloadError == nil)
        check(fm.fileExists(atPath: path + ".part"), ".part kept")
        checkEqual(f.errorEvents, 0, "NO error event")
        check(f.pausedEvents >= 1, ".paused emitted")
        check(!f.service.breaker.isOpen(now: f.clock.now), "a pause never trips the breaker")

        f.free.value = 100 * p1aGB
        await p1aWaitCheck("resumes on the SAME path once space is back", 5) { f.starts.count == 2 }
        checkEqual(f.starts.last ?? "", path)
        f.touch("finish")
        await p1aWaitCheck("") { f.video(v.id)?.downloadState == .ready }
        checkEqual(f.errorEvents, 0)
        await f.teardown()
    }

    suite("P1a LC-1: relocation / resume entry points re-sample at once (no waiting for the tick)")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)      // tick stays at 60 s
        f.free.value = 1 * p1aGB
        let v = f.addVideo(title: "New volume")
        await f.service.enqueue(video: v, channel: f.channel)
        check(f.isLowDisk && f.starts.isEmpty)
        f.free.value = 500 * p1aGB                               // the library moved to a big drive
        f.service.suspendAll(reason: "relocation")
        await f.service.resumeAfterSuspend()
        await p1aWaitCheck("resumeAfterSuspend re-read the new volume and started the item", 3) { f.starts.count == 1 }
        f.free.value = 1 * p1aGB
        await f.service.refreshFreeSpace()
        check(f.isLowDisk, "refreshFreeSpace() is the public re-sample hook")
        f.free.value = 500 * p1aGB
        _ = await f.service.resumePendingDownloads()
        check(!f.isLowDisk, "resumePendingDownloads re-samples too")
        await f.teardown()
    }

    // ================================================================================
    // SC-8 / UP-2 / LM-11: no ffprobe
    // ================================================================================

    suite("P1a SC-8: a missing ffprobe never fails or stalls a download — structural check, ready")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample, ffprobe: "/nonexistent/ffprobe")
        let v = f.addVideo(title: "No ffprobe on this Mac")
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("") { f.starts.count == 1 }
        f.touch("finish")
        await p1aWaitCheck("ready even though ffprobe cannot launch: \(String(describing: f.video(v.id)?.downloadState))") {
            f.video(v.id)?.downloadState == .ready && f.item(v.id)?.state == .completed
        }
        check(FileManager.default.fileExists(atPath: f.planned(v)), "file kept")
        checkEqual(f.errorEvents, 0, "no error")
        checkEqual(f.completedEvents, 1)
        check(!f.service.breaker.isOpen(now: f.clock.now), "breaker closed")
        check(f.video(v.id)?.downloadError == nil && f.item(v.id)?.state == .completed)
        let stored = await f.dbVideo(v.id)
        check(stored?.downloadState == .ready, "database agrees")

        // Next video goes straight through too (nothing was left stalled).
        let w = f.addVideo(ytId: "secondvid01", title: "Second")
        await f.service.enqueue(video: w, channel: f.channel)
        await p1aWaitCheck("") { f.video(w.id)?.downloadState == .ready }
        await f.teardown()
    }

    suite("P1a SC-8: without ffprobe a file that is not a video at all is still rejected (and never silently kept)")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample, ffprobe: "/nonexistent/ffprobe")
        // Seed a garbage final file at the planned path; the early check rejects it, yt-dlp then writes the real one.
        let v = f.addVideo(title: "Garbage first")
        try? fm.createDirectory(atPath: f.videosDir, withIntermediateDirectories: true)
        try? Data((0..<5000).map { UInt8(($0 &* 31) & 0xFF) }).write(to: URL(fileURLWithPath: f.planned(v)))
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("garbage is not adopted: yt-dlp runs") { f.starts.count == 1 }
        f.touch("finish")
        await p1aWaitCheck("") { f.video(v.id)?.downloadState == .ready }
        let size = ((try? fm.attributesOfItem(atPath: f.planned(v)))?[.size] as? NSNumber)?.int64Value ?? 0
        check(size == sampleSize.int64Value, "the real download replaced the garbage")
        await f.teardown()
    }

    // ================================================================================
    // HB-1: poison video
    // ================================================================================

    suite("P1a HB-1: a poison video (permission error) is counted per video, parked, and starves nobody")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        let poison = f.addVideo(ytId: "poisonvid01", title: "Root-owned leftover")
        let healthy = f.addVideo(ytId: "healthyvid1", title: "Healthy")
        await f.service.enqueue(videos: [poison, healthy], channel: f.channel)
        await p1aWaitCheck("poison fails per video") {
            f.video(poison.id)?.downloadState == .error && f.item(poison.id)?.task == nil
        }
        let pv = f.video(poison.id)
        checkEqual(pv?.downloadErrorKind ?? "", "transient", "counted like any per-video failure")
        checkEqual(pv?.attemptCount ?? 0, 1)
        check(pv?.nextAttemptAt != nil, "backoff scheduled")
        check((pv?.downloadError ?? "").contains("Permission denied"), "says what the tool said: \(pv?.downloadError ?? "")")
        checkEqual(f.errorEvents, 1)
        check(!f.service.breaker.isOpen(now: f.clock.now), "a path-specific failure never opens the queue-wide breaker")
        checkEqual(f.service.breaker.consecutiveFailures, 0, "and counts as no pipeline failure")
        // The healthy video was never held up.
        await p1aWaitCheck("healthy video is running", 3) { f.starts.contains { $0.contains("healthyvid1") } }
        f.touch("finish")
        await p1aWaitCheck("healthy video completes") { f.video(healthy.id)?.downloadState == .ready }

        // Retries are bounded: parked after the transient budget (5 attempts), the breaker stays closed.
        var attempts = 1
        let farFuture = f.clock.now
        for i in 1...4 {
            let n = await f.service.requeueEligible(now: farFuture.addingTimeInterval(Double(i) * 25 * 3600))
            checkEqual(n, 1, "poison re-queued (attempt \(i + 1))")
            let dup = await f.service.requeueEligible(now: farFuture.addingTimeInterval(Double(i) * 25 * 3600))
            checkEqual(dup, 0, "requeueEligible is idempotent: nothing left to re-queue the second time")
            attempts += 1
            await p1aWaitCheck("attempt \(attempts) recorded") {
                f.video(poison.id)?.attemptCount == attempts && f.video(poison.id)?.downloadState == .error && f.item(poison.id)?.task == nil
            }
            check(!f.service.breaker.isOpen(now: f.clock.now), "breaker still closed after \(attempts) poison failures")
        }
        checkEqual(f.video(poison.id)?.attemptCount ?? 0, 5)
        check(f.video(poison.id)?.nextAttemptAt == nil, "parked after the fifth failure")
        let n = await f.service.requeueEligible(now: farFuture.addingTimeInterval(400 * 86400))
        checkEqual(n, 0, "parked is never auto-retried")
        await f.teardown()
    }

    suite("P1a LC-6: a yanked library volume is a pause (queued, breaker), even when yt-dlp's text looks transient")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        f.setMode("yank")                                   // the script removes the library root, then dies with a 503 text
        let v = f.addVideo(title: "Cable pulled")
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("run ended") { f.starts.count == 1 && f.item(v.id)?.task == nil }
        check(f.video(v.id)?.downloadState == .queued, "queued, not error: \(String(describing: f.video(v.id)?.downloadState))")
        check(f.video(v.id)?.downloadError == nil)
        checkEqual(f.errorEvents, 0, "no failure badge")
        check(f.pausedEvents >= 1)
        check(f.service.breaker.isOpen(now: f.clock.now), "breaker holds the queue until the volume is back")
        await f.teardown()
    }

    // ================================================================================
    // LM-4 / LM-5
    // ================================================================================

    suite("P1a LM-4: a non-zero exit after a COMPLETE valid file (thumbnail conversion failed) is a success")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        f.setMode("exit1_file")
        let v = f.addVideo(title: "Bad thumbnail")
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("") { f.starts.count == 1 }
        f.touch("finish")
        await p1aWaitCheck("ready despite exit 1: \(String(describing: f.video(v.id)?.downloadState))") {
            f.video(v.id)?.downloadState == .ready && f.item(v.id)?.state == .completed
        }
        checkEqual(f.errorEvents, 0, "no failure recorded")
        checkEqual(f.completedEvents, 1)
        check(!f.service.breaker.isOpen(now: f.clock.now) && f.service.breaker.consecutiveFailures == 0)
        checkEqual(f.video(v.id)?.attemptCount ?? -1, 0)
        check(!fm.fileExists(atPath: f.planned(v) + ".webp"), "the stray <video>.mp4.webp is removed")
        check(fm.fileExists(atPath: f.planned(v)))
        checkEqual(f.starts.count, 1, "never re-downloaded")
        await f.teardown()
    }

    suite("P1a LM-5: a finished file at the reserved path is validated and finalized WITHOUT a second yt-dlp run")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Stopped before the DB write")
        try? fm.createDirectory(atPath: f.videosDir, withIntermediateDirectories: true)
        try? fm.copyItem(atPath: sample, toPath: f.planned(v))
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("ready straight away") { f.video(v.id)?.downloadState == .ready && f.item(v.id)?.state == .completed }
        check(f.starts.isEmpty, "yt-dlp was never spawned: \(f.starts)")
        check((f.video(v.id)?.durationSeconds ?? 0) > 2.5, "duration probed")
        checkEqual(f.errorEvents, 0)
        checkEqual(f.completedEvents, 1)
        await f.teardown()
    }

    // ================================================================================
    // LM-6 end to end, UP-3
    // ================================================================================

    suite("P1a LM-6: video B sharing uuid8 with ready video A downloads its own file and leaves A's alone")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        let idA = UUID(uuidString: "1A2B3C4D-0000-4000-8000-0000000000A1")!
        let idB = UUID(uuidString: "1A2B3C4D-0000-4000-8000-0000000000B2")!
        var a = f.addVideo(ytId: "AbCdEfGhIjK", title: "A (ready)", id: idA)
        a.downloadState = .ready
        a.localFilePath = f.planned(a)
        try? fm.createDirectory(atPath: f.videosDir, withIntermediateDirectories: true)
        try? fm.copyItem(atPath: sample, toPath: a.localFilePath)
        f.appState.updateVideoAndPersist(a, context: "test A")
        let b = f.addVideo(ytId: "zyxwvutsrqp", title: "B", id: idB)
        checkEqual(OutputNaming.uuid8(of: idA), OutputNaming.uuid8(of: idB), "the two share a uuid8")
        await f.service.enqueue(video: b, channel: f.channel)
        await p1aWaitCheck("B is downloaded by yt-dlp") { f.starts.count == 1 }
        checkEqual(f.starts.first ?? "", f.planned(b), "B's own <id>-<uuid8> name, not A's file")
        f.touch("finish")
        await p1aWaitCheck("") { f.video(b.id)?.downloadState == .ready }
        checkEqual(f.video(b.id)?.localFilePath ?? "", f.planned(b))
        check(fm.fileExists(atPath: a.localFilePath), "A's file is untouched")
        check(f.video(a.id)?.downloadState == .ready)
        await f.teardown()
    }

    suite("P1a UP-3: after a success, the partial files of an earlier title's base are swept")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Two bases")
        let u8 = OutputNaming.uuid8(of: v.id)
        try? fm.createDirectory(atPath: f.videosDir, withIntermediateDirectories: true)
        try? "50".write(toFile: f.videosDir + "/oldslug-\(u8).mp4.part", atomically: true, encoding: .utf8)      // wins: more bytes
        try? "x".write(toFile: f.videosDir + "/othertitle-\(u8).f137.mp4.part", atomically: true, encoding: .utf8)   // loses
        try? "y".write(toFile: f.videosDir + "/othertitle-\(u8).mp4.ytdl", atomically: true, encoding: .utf8)
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("") { f.starts.count == 1 }
        checkEqual(f.starts.first ?? "", f.videosDir + "/oldslug-\(u8).mp4", "the bigger base is the one resumed")
        f.touch("finish")
        await p1aWaitCheck("") { f.video(v.id)?.downloadState == .ready }
        await p1aWaitCheck("leftovers swept", 4) { f.filesOf(v) == ["oldslug-\(u8).mp4"] }
        checkEqual(f.filesOf(v), ["oldslug-\(u8).mp4"], "only the final file remains")
        await f.teardown()
    }

    // ================================================================================
    // LM-8 / LM-9 / LM-10
    // ================================================================================

    suite("P1a LM-9: pausing writes the kept progress to the database (a relaunch shows 'Paused NN %')")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Pause me")
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("") { f.starts.count == 1 && (f.video(v.id)?.downloadProgress ?? 0) >= 0.4 }
        f.gate.playerDidAppear()
        await p1aWaitCheck("paused") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        let memory = f.video(v.id)?.downloadProgress ?? 0
        check(memory >= 0.4, "memory progress \(memory)")
        let stored = await f.dbVideo(v.id)
        check(stored?.downloadState == .queued, "queued in the database")
        check(abs((stored?.downloadProgress ?? 0) - memory) < 0.0001, "database progress \(stored?.downloadProgress ?? -1) == memory \(memory)")
        check(!(stored?.localFilePath ?? "").isEmpty, "reserved path kept")
        await f.teardown()
    }

    suite("P1a LM-8: the deferred success write keeps retrying until the database is healthy again")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        f.service.finalizationRetryDelays = [0.1, 0.1]       // the OLD loop gave up after these two
        let v = f.addVideo(title: "DB goes away")
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("") { f.starts.count == 1 && (f.video(v.id)?.downloadProgress ?? 0) >= 0.3 }
        await f.appState.library.flushPersistence()
        let dbPath = f.dir.appendingPathComponent("library.sqlite").path
        check(p1aRawExec(dbPath, "ALTER TABLE videos RENAME TO videos_hidden;"), "break the table")
        f.touch("finish")
        await p1aWaitCheck("memory says ready, the write is pending (after the 1/2/4 s in-line retries)", 60) {
            f.video(v.id)?.downloadState == .ready && f.service.pendingFinalizationCount == 1
        }
        checkEqual(f.errorEvents, 0, "a database error is never a download failure")
        await p1aSleep(1.0)                                   // far more than the two configured delays
        checkEqual(f.service.pendingFinalizationCount, 1, "still pending while the table is gone")
        check(p1aRawExec(dbPath, "ALTER TABLE videos_hidden RENAME TO videos;"), "repair the table")
        await p1aWaitCheck("the background retry lands without a relaunch", 5) { f.service.pendingFinalizationCount == 0 }
        let stored = await f.dbVideo(v.id)
        check(stored?.downloadState == .ready && stored?.localFilePath == f.planned(v), "database row is ready: \(String(describing: stored?.downloadState))")
        await f.teardown()
    }

    suite("P1a LM-10: a different cause starts its own attempt count (permanent keeps its 30-day re-probe)")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        f.setMode("fail_transient")
        let v = f.addVideo(title: "Flaky then gone")
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("transient #1") { f.video(v.id)?.downloadErrorKind == "transient" && f.item(v.id)?.task == nil }
        checkEqual(f.video(v.id)?.attemptCount ?? 0, 1)
        f.setMode("fail_permanent")
        let n = await f.service.requeueEligible(now: f.clock.now.addingTimeInterval(16 * 60))
        checkEqual(n, 1)
        await p1aWaitCheck("permanent") { f.video(v.id)?.downloadErrorKind == "permanent" && f.item(v.id)?.task == nil && f.starts.count == 2 }
        let pv = f.video(v.id)
        checkEqual(pv?.attemptCount ?? 0, 1, "an earlier transient failure does not eat the permanent re-probe")
        if let next = pv?.nextAttemptAt {
            check(abs(next.timeIntervalSince(f.clock.now) - 30 * 86400) < 5, "re-probe in ~30 days, not parked")
        } else { check(false, "nextAttemptAt must be set (not parked)") }
        await f.teardown()
    }
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        f.setMode("fail_tool")
        let v = f.addVideo(title: "Tool outage")
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("toolOutdated #1") { f.video(v.id)?.downloadErrorKind == "toolOutdated" && f.item(v.id)?.task == nil }
        let n = await f.service.requeueEligible(now: f.clock.now.addingTimeInterval(7 * 3600))
        checkEqual(n, 1)
        await p1aWaitCheck("toolOutdated #2") { f.item(v.id)?.task == nil && f.starts.count == 2 && f.video(v.id)?.downloadState == .error }
        checkEqual(f.video(v.id)?.attemptCount ?? -1, 0, "failures that never park draw on no budget")
        f.setMode("fail_transient")
        let n2 = await f.service.requeueEligible(now: f.clock.now.addingTimeInterval(14 * 3600))
        checkEqual(n2, 1)
        await p1aWaitCheck("first transient failure after the tool outage") {
            f.video(v.id)?.downloadErrorKind == "transient" && f.item(v.id)?.task == nil && f.starts.count == 3
        }
        checkEqual(f.video(v.id)?.attemptCount ?? 0, 1, "tool-outage failures do not eat the transient budget")
        check(f.video(v.id)?.nextAttemptAt != nil, "not parked")
        await f.teardown()
    }

    // ================================================================================
    // SC-2: wake settle
    // ================================================================================

    suite("P1a SC-2: after a wake the stopped downloads wait for the network, then restart by themselves")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        f.service.wakeSettleDelay = 0.9
        let v = f.addVideo(title: "Slept")
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("") { f.starts.count == 1 && (f.video(v.id)?.downloadProgress ?? 0) >= 0.2 }
        f.service.restartActiveDownloadsAfterWake()
        await p1aWaitCheck("tree stopped", 1) { f.allDead }
        await p1aWaitCheck("") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        await p1aSleep(0.45)
        checkEqual(f.starts.count, 1, "NOT restarted into a dead network (settle delay)")
        check(f.video(v.id)?.downloadState == .queued && f.errorEvents == 0)
        await p1aWaitCheck("restarted after the settle delay", 4) { f.starts.count == 2 }
        checkEqual(f.starts.first ?? "", f.starts.last ?? "x", "same path")
        f.touch("finish")
        await p1aWaitCheck("") { f.video(v.id)?.downloadState == .ready }
        await f.teardown()
    }

    // ================================================================================
    // AC-1: helpers die with the player; nothing launches after the stop
    // ================================================================================

    suite("P1a AC-1: an adoption probe (class-B helper) dies the moment the player opens")
    do {
        let f = await P1aFlow(open: false, sampleMP4: sample)
        let slow = f.dir.appendingPathComponent("slow-ffprobe").path
        try? p1aSlowProbe.replacingOccurrences(of: "__CTL__", with: f.ctl).write(toFile: slow, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slow)
        f.service.toolOverrides = DownloadToolOverrides(ytDlp: f.service.toolOverrides.ytDlp, ffprobe: slow, ffmpeg: p1aFindTool("ffmpeg"))
        let v = f.addVideo(title: "Adopt me")
        try? fm.createDirectory(atPath: f.videosDir, withIntermediateDirectories: true)
        try? fm.copyItem(atPath: sample, toPath: f.planned(v))
        let adoption = Task { @MainActor in await f.service.adoptFinishedDownloads() }
        await p1aWaitCheck("probe running", 3) { f.pids.count >= 1 && f.anyAlive }
        let t0 = Date()
        f.gate.playerDidAppear()
        await p1aWaitCheck("probe tree dead within 500 ms", 0.5) { f.allDead }
        check(Date().timeIntervalSince(t0) < 0.6)
        let adopted = await adoption.value
        checkEqual(adopted, 0, "nothing adopted while watching")
        check(f.video(v.id)?.downloadState == .queued)

        suite("P1a AC-1: the maintenance registry (channel listing, banners, ...) dies with the player too")
        f.gate.playerDidDisappear()
        f.clock.advance(130)
        f.gate.reevaluate(reason: "test: grace over")
        let sleeper = Task { () -> String in
            do {
                _ = try await ShellRunner.run("/bin/sleep", args: ["30"], timeout: 40, registry: ProcessRegistry.maintenance)
                return "finished"
            } catch ShellError.cancelled { return "cancelled" } catch { return "other: \(error)" }
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let t1 = Date()
        f.gate.playerDidAppear()
        let outcome = await sleeper.value
        checkEqual(outcome, "cancelled", "maintenance helper stopped by the gate, reported as cancelled")
        check(Date().timeIntervalSince(t1) < 1.0, "within a second of the player opening")
        await f.teardown()
    }

    // ================================================================================
    // UP-4 / GB-9: a big backlog costs one listing per channel
    // ================================================================================

    suite("P1a UP-4: adopting over a 400-video backlog and a 5,000-file folder is quick and adopts nothing wrongly")
    do {
        let f = await P1aFlow(open: false, sampleMP4: sample)
        try? fm.createDirectory(atPath: f.videosDir, withIntermediateDirectories: true)
        for i in 0..<5000 {
            fm.createFile(atPath: f.videosDir + String(format: "/other-title-%08X.mp4.part", 0xB0000000 + i), contents: Data([1]))
        }
        var videos: [Video] = []
        for i in 0..<400 { videos.append(Video(channelId: f.channel.id, youtubeVideoId: String(format: "bk%09d", i), title: "Backlog \(i)")) }
        f.appState.library.addVideos(videos)
        let t0 = Date()
        let adopted = await f.service.adoptFinishedDownloads()
        let elapsed = Date().timeIntervalSince(t0)
        checkEqual(adopted, 0)
        check(elapsed < 1.5, "400 x 5,000 took \(elapsed) s (one listing, not 400)")
        check(f.pids.isEmpty, "no process spawned")
        await f.teardown()
    }

    suite("P1a HB-1: requeueEligible is cheap and idempotent")
    do {
        let f = await P1aFlow(open: false, sampleMP4: sample)       // gate closed: re-queued items just wait
        var failed: [Video] = []
        for i in 0..<3 {
            var v = f.addVideo(ytId: String(format: "failvid%04d", i), title: "F\(i)")
            v.downloadState = .error
            v.downloadErrorKind = "transient"
            v.attemptCount = 1
            v.nextAttemptAt = f.clock.now.addingTimeInterval(60)
            f.appState.updateVideoAndPersist(v, context: "test failed")
            failed.append(v)
        }
        let notYet = await f.service.requeueEligible(now: f.clock.now)
        checkEqual(notYet, 0, "nothing due")
        let first = await f.service.requeueEligible(now: f.clock.now.addingTimeInterval(120))
        checkEqual(first, 3)
        let second = await f.service.requeueEligible(now: f.clock.now.addingTimeInterval(120))
        checkEqual(second, 0, "second call finds nothing")
        checkEqual(f.appState.downloadQueue.filter { $0.isLive }.count, 3, "no duplicate queue entries")
        for v in failed { check(f.video(v.id)?.downloadState == .queued) }
        await f.teardown()
    }

    // ================================================================================
    // ENG1 pass 2: CG-12 offline, LC-8 library health, LC-10 quit
    // ================================================================================

    suite("ENG1 CG-12: an offline night holds the queue; nothing is failed, no attempt is spent; it resumes by itself")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        f.setMode("offline")
        let a = f.addVideo(ytId: "offline0001", title: "Night one")
        let b = f.addVideo(ytId: "offline0002", title: "Night one, second")
        await f.service.enqueue(videos: [a, b], channel: f.channel)
        await p1aWaitCheck("both attempts ended") {
            f.starts.count == 2 && f.item(a.id)?.task == nil && f.item(b.id)?.task == nil && f.pausedEvents == 2
        }
        for v in [a, b] {
            let seen = f.video(v.id)
            check(seen?.downloadState == .queued, "\(v.title): queued, not error: \(String(describing: seen?.downloadState))")
            check(seen?.downloadError == nil && seen?.downloadErrorKind == nil && seen?.nextAttemptAt == nil, "\(v.title): nothing recorded against it")
            checkEqual(seen?.attemptCount ?? -1, 0, "\(v.title): no attempt spent")
            check(f.item(v.id)?.state == .waiting, "\(v.title): still waiting its turn")
        }
        checkEqual(f.errorEvents, 0, "no failure badge for a night without internet")
        check(f.service.breaker.isOpen(now: f.clock.now), "the breaker holds the queue (one probe at a time, later)")
        await p1aSleep(0.5)
        checkEqual(f.starts.count, 2, "no retry loop while the breaker is open")
        let stored = await f.dbVideo(a.id)
        check(stored?.downloadState == .queued && stored?.attemptCount == 0 && stored?.downloadErrorKind == nil, "database agrees")

        // Wi-Fi is back; the breaker's first probe is due.
        f.setMode("normal")
        f.touch("finish")
        f.clock.advance(16 * 60)
        _ = await f.service.resumePendingDownloads()
        await p1aWaitCheck("both download once the probe got through", 40) {
            f.video(a.id)?.downloadState == .ready && f.video(b.id)?.downloadState == .ready
        }
        check(!f.service.breaker.isOpen(now: f.clock.now), "breaker closed again")
        checkEqual(f.video(a.id)?.attemptCount ?? -1, 0)
        checkEqual(f.errorEvents, 0)
        await f.teardown()
    }

    suite("ENG1 CG-12: an offline hold is bounded: past the limit the video fails visibly, as a connection failure")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        f.service.maxOfflineHolds = 1                     // production: 6 (about one fully offline night)
        f.setMode("offline")
        let v = f.addVideo(ytId: "offlinebnd1", title: "A router that blocks YouTube at night")
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("held once") { f.starts.count == 1 && f.item(v.id)?.task == nil && f.pausedEvents == 1 }
        check(f.video(v.id)?.downloadState == .queued && f.errorEvents == 0, "first offline failure: a silent hold")
        checkEqual(f.video(v.id)?.attemptCount ?? -1, 0)

        f.clock.advance(16 * 60)                          // the breaker's probe is due
        _ = await f.service.resumePendingDownloads()
        await p1aWaitCheck("the second offline failure is shown") { f.video(v.id)?.downloadState == .error && f.item(v.id)?.task == nil }
        let seen = f.video(v.id)
        checkEqual(seen?.downloadErrorKind ?? "", "transient", "worded and budgeted as a connection failure")
        checkEqual(seen?.attemptCount ?? -1, 1)
        checkEqual(seen?.downloadError ?? "", "No internet connection. Will retry later.")
        check(seen?.nextAttemptAt != nil, "retried automatically, not parked")
        checkEqual(f.errorEvents, 1, "the parent sees it")
        check(f.service.breaker.isOpen(now: f.clock.now), "and the breaker still treats it as the machine's problem")

        // The network is back: the automatic retry downloads it and clears the books.
        f.setMode("normal")
        f.touch("finish")
        f.clock.advance(25 * 3600)
        let n = await f.service.requeueEligible(now: f.clock.now)
        checkEqual(n, 1)
        await p1aWaitCheck("downloaded") { f.video(v.id)?.downloadState == .ready }
        checkEqual(f.video(v.id)?.attemptCount ?? -1, 0)
        await f.teardown()
    }

    suite("ENG1 LC-8: nothing starts while the library has not loaded; it starts once it has")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "No library yet")
        f.appState.library.loadError = "database is locked"
        check(!f.appState.libraryIsHealthy)
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aSleep(0.4)
        check(f.starts.isEmpty && f.pids.isEmpty, "yt-dlp was not spawned")
        check(f.item(v.id)?.state == .waiting && f.video(v.id)?.downloadState == .queued, "item waits, video queued")
        checkEqual(f.errorEvents, 0)

        f.appState.library.loadError = nil
        check(f.appState.libraryIsHealthy)
        _ = await f.service.resumePendingDownloads()
        await p1aWaitCheck("starts once the library is healthy") { f.starts.count == 1 }
        f.touch("finish")
        await p1aWaitCheck("") { f.video(v.id)?.downloadState == .ready }
        await f.teardown()
    }

    suite("ENG1 LC-10: quitting stops every tree and leaves no process record behind (synchronously)")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        let a = f.addVideo(ytId: "quitvideo01", title: "Quit one")
        let b = f.addVideo(ytId: "quitvideo02", title: "Quit two")
        await f.service.enqueue(videos: [a, b], channel: f.channel)
        await p1aWaitCheck("both running and recorded") {
            f.starts.count == 2 && (f.service.processStoreOverride?.all().count ?? 0) >= 2
                && (f.video(a.id)?.downloadProgress ?? 0) >= 0.3 && (f.video(b.id)?.downloadProgress ?? 0) >= 0.3
        }
        f.service.suspendAllForQuit()
        check(f.allDead, "every tree dead on return (no await since the call)")
        check(f.service.processStoreOverride?.all().isEmpty == true,
              "active-downloads.json holds no record of a dead process: \(String(describing: f.service.processStoreOverride?.all()))")
        for v in [a, b] {
            check(f.video(v.id)?.downloadState == .queued, "\(v.title) queued in memory")
            check((f.video(v.id)?.downloadProgress ?? 0) >= 0.3, "progress kept in memory")
        }
        let stored = await f.dbVideo(a.id)
        check(stored?.downloadState == .queued && (stored?.downloadProgress ?? 0) >= 0.3, "and written: \(stored?.downloadProgress ?? -1)")
        await f.teardown()
    }

    suite("ENG1 SC-7: a resumed stream that restarts at a lower percent never moves the bar backwards")
    do {
        let f = await P1aFlow(open: true, sampleMP4: sample)
        let v = f.addVideo(title: "Audio stream restarts")
        await f.service.enqueue(video: v, channel: f.channel)
        await p1aWaitCheck("running to 60 %") { f.starts.count == 1 && (f.video(v.id)?.downloadProgress ?? 0) >= 0.6 }
        f.gate.playerDidAppear()
        await p1aWaitCheck("paused") { f.item(v.id)?.state == .waiting && f.item(v.id)?.task == nil }
        let kept = f.video(v.id)?.downloadProgress ?? 0
        check(kept >= 0.6, "progress kept: \(kept)")
        f.touch("lowresume")                              // the next run prints 10 %, 20 %, ... again
        let eventsBefore = f.events.count
        f.gate.playerDidDisappear()
        f.clock.advance(130)
        f.gate.reevaluate(reason: "test: grace over")
        await p1aWaitCheck("resumed") { f.starts.count == 2 }
        await p1aSleep(1.6)                                // several progress lines of the low-restarting stream
        var lowest = 1.0
        for case .progress(_, let p) in f.events[eventsBefore...] { lowest = min(lowest, p) }
        check(lowest >= kept, "no progress event below the kept value: lowest \(lowest) < \(kept)")
        check((f.video(v.id)?.downloadProgress ?? 0) >= kept, "stored progress never dipped: \(f.video(v.id)?.downloadProgress ?? -1)")
        f.touch("finish")
        await p1aWaitCheck("") { f.video(v.id)?.downloadState == .ready }
        await f.teardown()
    }
}
