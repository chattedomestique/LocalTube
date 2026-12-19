import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Orphan reaper: decision matrix, store tolerance, ps parsing, and one
// real-process end-to-end reap.

private func reaperTempDir() -> URL {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lt-reaper-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private struct FakeInspector: LiveProcessInspector {
    var table: [pid_t: LiveProcessInfo]
    func inspect(pid: pid_t) -> LiveProcessInfo? { table[pid] }
}

private final class PidLog: @unchecked Sendable {
    private let lock = NSLock()
    private var pids: [pid_t] = []
    func add(_ p: pid_t) { lock.lock(); pids.append(p); lock.unlock() }
    var all: [pid_t] { lock.lock(); defer { lock.unlock() }; return pids }
}

func runProcessReaperTests() {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let record = ActiveProcessRecord(pid: 4242, startTime: t0, executable: "yt-dlp", outputPath: "/tmp/x.mp4.part")

    suite("OrphanDecision matrix")
    func live(_ cmd: String, _ offset: TimeInterval = 0) -> LiveProcessInfo {
        LiveProcessInfo(startTime: t0.addingTimeInterval(offset), command: cmd)
    }
    check(OrphanDecision.shouldKill(record: record, live: live("/opt/homebrew/bin/yt-dlp --foo"), now: t0), "yt-dlp")
    check(OrphanDecision.shouldKill(record: record, live: live("/opt/homebrew/Cellar/python@3.12/3.12.4/bin/python3.12 /opt/homebrew/bin/yt-dlp url"), now: t0), "python running yt-dlp")
    check(OrphanDecision.shouldKill(record: record, live: live("/usr/bin/python3 yt-dlp"), now: t0), "python3")
    check(OrphanDecision.shouldKill(record: record, live: live("/opt/homebrew/bin/ffmpeg -i a b"), now: t0), "ffmpeg")
    check(OrphanDecision.shouldKill(record: record, live: live("/opt/homebrew/bin/ffprobe -v error"), now: t0), "ffprobe")
    check(OrphanDecision.shouldKill(record: record, live: live("/opt/homebrew/bin/yt-dlp_macos"), now: t0), "standalone yt-dlp_macos")
    check(OrphanDecision.shouldKill(record: record, live: live("/opt/homebrew/bin/FFMPEG -i a"), now: t0), "case-insensitive")
    check(!OrphanDecision.shouldKill(record: record, live: nil, now: t0), "dead pid")
    check(!OrphanDecision.shouldKill(record: record, live: live("/Applications/Safari.app/Contents/MacOS/Safari"), now: t0), "recycled pid, other program")
    check(!OrphanDecision.shouldKill(record: record, live: live("/bin/sh -c ffmpeg"), now: t0), "only the first token counts")
    check(!OrphanDecision.shouldKill(record: record, live: live("/usr/bin/ffmpeg", 5.1), now: t0), "start 5.1 s later")
    check(!OrphanDecision.shouldKill(record: record, live: live("/usr/bin/ffmpeg", -6), now: t0), "start 6 s earlier")
    check(OrphanDecision.shouldKill(record: record, live: live("/usr/bin/ffmpeg", 4.9), now: t0), "start 4.9 s later")
    check(OrphanDecision.shouldKill(record: record, live: live("/usr/bin/ffmpeg", -5), now: t0), "start exactly 5 s earlier")
    check(!OrphanDecision.shouldKill(record: record, live: live("/usr/bin/ffmpeg", 3600), now: t0), "recycled pid hours later")
    var init1 = record; init1.pid = 1
    check(!OrphanDecision.shouldKill(record: init1, live: live("/usr/bin/python3"), now: t0), "never pid 1")
    checkEqual(live("").executableName, "", "empty command")
    checkEqual(live("  /opt/x/Python3.12 a").executableName, "python3.12")

    suite("ps lstart/command parsing (locale-independent C format)")
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0) ?? cal.timeZone
    if let info = PsProcessInspector.parse(line: "Thu Dec 18 10:20:30 2026 /usr/bin/python3 /opt/homebrew/bin/yt-dlp -o /tmp/a b.mp4", calendar: cal) {
        checkEqual(info.startTime, Date(timeIntervalSince1970: 1_797_589_230), "Dec 18 2026 10:20:30 UTC")
        checkEqual(info.command, "/usr/bin/python3 /opt/homebrew/bin/yt-dlp -o /tmp/a b.mp4")
        checkEqual(info.executableName, "python3")
    } else { check(false, "parse failed") }
    if let info = PsProcessInspector.parse(line: "Tue Dec  8  1:02:03 2026   /bin/sleep 60  ", calendar: cal) {
        checkEqual(info.command, "/bin/sleep 60", "padded day, trimmed command")
        var c = DateComponents(); c.year = 2026; c.month = 12; c.day = 8; c.hour = 1; c.minute = 2; c.second = 3
        checkEqual(info.startTime, cal.date(from: c) ?? .distantPast)
    } else { check(false, "padded parse failed") }
    check(PsProcessInspector.parse(line: "", calendar: cal) == nil)
    check(PsProcessInspector.parse(line: "garbage", calendar: cal) == nil)
    check(PsProcessInspector.parse(line: "Thu Xyz 18 10:20:30 2026 cmd", calendar: cal) == nil, "bad month")
    check(PsProcessInspector.parse(line: "Thu Dec 18 10:20 2026 cmd", calendar: cal) == nil, "bad clock")
    check(PsProcessInspector.parse(line: "Thu Dec 18 10:20:30", calendar: cal) == nil, "missing year")

    suite("ActiveProcessStore")
    let dir = reaperTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("sub/active-downloads.json")   // parent dir does not exist yet
    let store = ActiveProcessStore(fileURL: file)
    checkEqual(store.all(), [], "missing file reads as empty")
    let a = ActiveProcessRecord(pid: 100, startTime: Date(timeIntervalSince1970: 1_700_000_000.5), executable: "yt-dlp", outputPath: "/v/a.mp4")
    let b = ActiveProcessRecord(pid: 200, startTime: Date(timeIntervalSince1970: 1_700_000_100), executable: "ffmpeg", outputPath: "/v/b.mp4")
    store.add(a); store.add(b)
    checkEqual(store.all(), [a, b], "round trip incl. fractional seconds")
    checkEqual(ActiveProcessStore(fileURL: file).all(), [a, b], "persisted to disk")
    var a2 = a; a2.outputPath = "/v/a2.mp4"
    store.add(a2)
    checkEqual(store.all(), [b, a2], "same pid replaces")
    store.remove(pid: 200)
    checkEqual(store.all(), [a2])
    store.remove(pid: 999)   // unknown: no-op
    checkEqual(store.all(), [a2])
    store.removeAll()
    checkEqual(store.all(), [])
    check(FileManager.default.fileExists(atPath: file.path), "file stays valid JSON after removeAll")

    suite("ActiveProcessStore tolerates corrupt files")
    for junk in ["", "{not json", "[1,2,3]", "{\"pid\": 1}", "\u{0}\u{1}\u{2}"] {
        try? Data(junk.utf8).write(to: file)
        checkEqual(ActiveProcessStore(fileURL: file).all(), [], "junk \(junk.debugDescription) reads as empty")
    }
    // A corrupt file must not wedge the store: the next add rewrites it.
    try? Data("{garbage".utf8).write(to: file)
    store.add(a)
    checkEqual(ActiveProcessStore(fileURL: file).all(), [a], "add after corruption recovers")
    // One damaged element must not lose its healthy neighbours.
    let mixed = "[{\"pid\":7,\"startTime\":1700000000,\"executable\":\"ffmpeg\",\"outputPath\":\"/x\"},{\"pid\":\"oops\"},{\"pid\":8,\"startTime\":1700000001,\"executable\":\"yt-dlp\",\"outputPath\":\"/y\"}]"
    try? Data(mixed.utf8).write(to: file)
    checkEqual(ActiveProcessStore(fileURL: file).all().map { $0.pid }, [7, 8], "lossy decode keeps good records")
    // Unwritable location: must not crash.
    let blocked = ActiveProcessStore(fileURL: URL(fileURLWithPath: "/proc/nonexistent/x/y.json"))
    blocked.add(a)
    check(true, "write failure is swallowed")

    suite("reapOrphans with fakes")
    do {
        let f = dir.appendingPathComponent("fake.json")
        let s = ActiveProcessStore(fileURL: f)
        let stale = ActiveProcessRecord(pid: 11, startTime: t0, executable: "yt-dlp", outputPath: "a")      // pid dead
        let match = ActiveProcessRecord(pid: 12, startTime: t0, executable: "ffmpeg", outputPath: "b")       // alive, ours
        let recycled = ActiveProcessRecord(pid: 13, startTime: t0, executable: "yt-dlp", outputPath: "c")    // alive, other program
        let wrongTime = ActiveProcessRecord(pid: 14, startTime: t0, executable: "yt-dlp", outputPath: "d")   // alive, much later start
        for r in [stale, match, recycled, wrongTime] { s.add(r) }
        let inspector = FakeInspector(table: [
            12: LiveProcessInfo(startTime: t0.addingTimeInterval(1), command: "/opt/homebrew/bin/ffmpeg -i x"),
            13: LiveProcessInfo(startTime: t0, command: "/usr/bin/vim notes.txt"),
            14: LiveProcessInfo(startTime: t0.addingTimeInterval(7200), command: "/usr/bin/python3 yt-dlp"),
        ])
        let log = PidLog()
        let killed = ProcessReaper.reapOrphans(store: s, inspector: inspector, terminate: { log.add($0) }, now: t0)
        checkEqual(killed, [12])
        checkEqual(log.all, [12], "terminate called only for the match")
        checkEqual(s.all(), [], "store cleared")
        checkEqual(ProcessReaper.reapOrphans(store: s, inspector: inspector, terminate: { log.add($0) }, now: t0), [], "second run is a no-op")
    }

    suite("reapOrphans end to end with a real process")
    do {
        // A binary named like one of ours: ps shows argv[0] of the symlink.
        let fakeFfmpeg = dir.appendingPathComponent("ffmpeg").path
        try? FileManager.default.removeItem(atPath: fakeFfmpeg)
        var linked = false
        for target in ["/bin/sleep", "/usr/bin/sleep"] where !linked {
            if (try? FileManager.default.createSymbolicLink(atPath: fakeFfmpeg, withDestinationPath: target)) != nil { linked = true }
        }
        check(linked, "could create the ffmpeg-named sleep")

        let victim = Process()
        victim.executableURL = URL(fileURLWithPath: fakeFfmpeg)
        victim.arguments = ["60"]
        victim.standardInput = FileHandle.nullDevice
        victim.standardOutput = FileHandle.nullDevice
        victim.standardError = FileHandle.nullDevice
        do { try ShellRunner.launch(victim) } catch { check(false, "spawn failed: \(error)") }
        let pid = victim.processIdentifier
        let e2e = ActiveProcessStore(fileURL: dir.appendingPathComponent("e2e.json"))
        let rec = e2e.track(victim, outputPath: "/tmp/e2e.mp4.part")
        checkEqual(rec.pid, pid)
        checkEqual(rec.executable, "ffmpeg")
        check(ShellRunner.isProcessAlive(pid), "victim alive before reap")

        // "Relaunch": a fresh store instance reads the file the previous run left behind.
        let afterRelaunch = ActiveProcessStore(fileURL: dir.appendingPathComponent("e2e.json"))
        checkEqual(afterRelaunch.all().map { $0.pid }, [rec.pid], "record survives a relaunch")
        let live = PsProcessInspector().inspect(pid: pid)
        check(live != nil, "real ps lookup finds the process")
        if let live {
            checkEqual(live.executableName, "ffmpeg")
            check(abs(live.startTime.timeIntervalSince(rec.startTime)) <= 5, "start time within tolerance: \(live.startTime) vs \(rec.startTime)")
        }
        let killed = ProcessReaper.reapOrphans(store: afterRelaunch)
        checkEqual(killed, [pid], "reaper killed the recorded process")
        let deadline = Date().addingTimeInterval(2)
        while victim.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        check(!victim.isRunning, "victim reaped by Foundation")
        check(!ShellRunner.isProcessAlive(pid), "victim dead")
        checkEqual(afterRelaunch.all(), [], "store cleared")
        check(PsProcessInspector().inspect(pid: pid) == nil || !ShellRunner.isProcessAlive(pid), "pid gone")
    }

    suite("reaper leaves an unrelated live process alone")
    do {
        let bystander = Process()
        bystander.executableURL = URL(fileURLWithPath: "/bin/sleep")
        bystander.arguments = ["60"]
        bystander.standardInput = FileHandle.nullDevice
        do { try ShellRunner.launch(bystander) } catch { check(false, "spawn failed") }
        let s = ActiveProcessStore(fileURL: dir.appendingPathComponent("bystander.json"))
        // Stale record that happens to reuse the bystander's pid.
        s.add(ActiveProcessRecord(pid: bystander.processIdentifier, startTime: Date(), executable: "yt-dlp", outputPath: "x"))
        let killed = ProcessReaper.reapOrphans(store: s)
        checkEqual(killed, [], "sleep is not a download tool")
        check(bystander.isRunning, "bystander untouched")
        bystander.terminate()
        let deadline = Date().addingTimeInterval(2)
        while bystander.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
    }
}
