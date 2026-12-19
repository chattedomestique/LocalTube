import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Proc3: the process-control findings of the final review.
//   PS-2  a missed process-table snapshot no longer strands the helpers
//   PS-3  the launch sweep matches only our own leftovers
//   PS-4  a `ps` that does not answer is not "no such process"
// (DS-3 is the wider streaming-completion wait in P1bProcessControlTests.)
// Top-level names carry the Proc3 prefix: every test file is one module.

// MARK: helpers

private final class Proc3Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

/// Every call the process-table seam / inspector / capture received.
private final class Proc3Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [(timeout: TimeInterval, withCommands: Bool)] = []
    /// Records a call and returns how many calls there have been (this one included).
    @discardableResult
    func record(_ timeout: TimeInterval, _ withCommands: Bool = false) -> Int {
        lock.lock(); defer { lock.unlock() }
        log.append((timeout, withCommands))
        return log.count
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return log.count }
    var timeouts: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return log.map { $0.timeout } }
    var commandFlags: [Bool] { lock.lock(); defer { lock.unlock() }; return log.map { $0.withCommands } }
}

/// A process-table source whose first `nilFirst` answers are "ps did not answer
/// in time"; later ones are the real `ps` (given a generous cap of its own, so a
/// loaded box cannot turn a scripted success into a real timeout; the caps the
/// code under test ASKED for are what gets recorded).
private func Proc3Provider(nilFirst: Int, _ calls: Proc3Calls) -> ShellRunner.PSTextProvider {
    return { timeout, withCommands in
        let n = calls.record(timeout, withCommands)
        if n <= nilFirst { return nil }
        return ShellRunner.systemPSText(timeout: max(timeout, 10), withCommands: withCommands)
    }
}

/// The real process list with a generous cap, for sweeps that must not depend on box load.
private struct Proc3Lister: ProcessLister {
    func list() -> [ProcessListEntry]? {
        guard let text = ShellRunner.systemPSText(timeout: 10, withCommands: true) else { return nil }
        return LegacyOrphanSweep.parse(psOutput: text)
    }
}

/// The real `ps -p` lookup with a generous cap.
private func Proc3PatientInspector() -> PsProcessInspector {
    PsProcessInspector(capture: { path, args, timeout in
        ShellRunner.captureDirect(path, arguments: args, timeout: max(timeout, 10))
    })
}

private func Proc3Spawn(_ script: String, arguments: [String] = []) -> Process? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", script] + arguments
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try ShellRunner.launch(p) } catch { return nil }
    return p
}

private func Proc3Alive(_ pid: pid_t) -> Bool { ShellRunner.isProcessAlive(pid) }

/// `setsid` starts a helper outside its parent's process group and session.
private let Proc3HasSetsid = ["/usr/bin/setsid", "/bin/setsid"].contains { FileManager.default.isExecutableFile(atPath: $0) }

/// Polls every 10 ms; returns the elapsed seconds, or nil on timeout.
private func Proc3WaitFor(timeout: TimeInterval, _ condition: () -> Bool) async -> TimeInterval? {
    let start = Date()
    while Date().timeIntervalSince(start) < timeout {
        if condition() { return Date().timeIntervalSince(start) }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition() ? Date().timeIntervalSince(start) : nil
}

private func Proc3SleepMs(_ ms: Int) async {
    try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
}

/// Descendants straight from `ps`, past the process-table seam (which a test may have replaced).
private func Proc3Kids(of pid: pid_t) -> [pid_t] {
    guard let text = ShellRunner.systemPSText(timeout: 10, withCommands: false) else { return [] }
    return ShellRunner.descendants(of: pid, in: ShellRunner.parseProcessTable(text))
}

private func Proc3ParentOf(_ pid: pid_t) -> pid_t? {
    guard let ps = ShellRunner.systemPS(),
          let text = ShellRunner.captureDirect(ps, arguments: ["-o", "ppid=", "-p", "\(pid)"], timeout: 2) else { return nil }
    return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// SIGKILLs whatever a scenario left behind (a failed check must not leak sleeps).
private func Proc3Cleanup(_ pids: [pid_t]) {
    for pid in pids where Proc3Alive(pid) { kill(pid, SIGKILL) }
}

private func Proc3Entry(_ pid: pid_t, _ ppid: pid_t, _ command: String) -> ProcessListEntry {
    ProcessListEntry(pid: pid, ppid: ppid, command: command)
}

// MARK: PS-4 scripted inspector

/// Answers `lookup` from a script (per pid, consumed in order, the last answer repeats)
/// and remembers every question.
private final class Proc3Inspector: LiveProcessInspector, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [pid_t: [LiveProcessLookup]]
    private(set) var asked: [(pid: pid_t, timeout: TimeInterval)] = []
    init(_ script: [pid_t: [LiveProcessLookup]]) { self.script = script }

    func inspect(pid: pid_t) -> LiveProcessInfo? {
        if case .alive(let info) = lookup(pid: pid, timeout: 0.5) { return info }
        return nil
    }

    func lookup(pid: pid_t, timeout: TimeInterval) -> LiveProcessLookup {
        lock.lock(); defer { lock.unlock() }
        asked.append((pid, timeout))
        guard var answers = script[pid], !answers.isEmpty else { return .gone }
        let answer = answers.count > 1 ? answers.removeFirst() : answers[0]
        script[pid] = answers
        return answer
    }

    func timeouts(for pid: pid_t) -> [TimeInterval] {
        lock.lock(); defer { lock.unlock() }
        return asked.filter { $0.pid == pid }.map { $0.timeout }
    }
    var totalAsked: Int { lock.lock(); defer { lock.unlock() }; return asked.count }
}

private final class Proc3PidLog: @unchecked Sendable {
    private let lock = NSLock()
    private var pids: [pid_t] = []
    func add(_ p: pid_t) { lock.lock(); pids.append(p); lock.unlock() }
    var all: [pid_t] { lock.lock(); defer { lock.unlock() }; return pids }
}

// MARK: tests

func runProc3Tests() async {
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("lt-proc3-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    defer { ShellRunner.setPSTextProvider(nil) }

    // ===== PS-2: pure attribution =========================================================
    suite("Proc3 PS-2 attributeHelpers: ppid chain from live roots, orphans by file stem")
    do {
        let hint = "/lib/Chan/abc12345678-1234abcd."
        let entries = [
            Proc3Entry(100, 50, "/usr/bin/yt-dlp -o \(hint)mp4 url"),                  // root
            Proc3Entry(101, 100, "/usr/bin/ffmpeg -i file:\(hint)f137.mp4"),            // child of the root
            Proc3Entry(102, 101, "sleep 1"),                                           // grandchild
            Proc3Entry(200, 1, "/usr/bin/ffmpeg -i file:\(hint)f140.m4a -c copy file:\(hint)temp.mp4"), // reparented merge
            Proc3Entry(201, 200, "ffmpeg-helper"),                                      // its child
            Proc3Entry(300, 1, "/usr/bin/ffmpeg -i /other/Chan/zzz12345678-9999aaaa.f137.mp4"), // orphan, other file
            Proc3Entry(400, 555, "/usr/bin/ffmpeg -i file:\(hint)f137.mp4"),             // names the file but has a live parent
            Proc3Entry(450, 1, "/Applications/Player.app/Contents/MacOS/Player \(hint)mp4"), // orphan naming the file, not a download tool
            Proc3Entry(500, 1, "/sbin/launchd"),
        ]
        checkEqual(ShellRunner.attributeHelpers(entries: entries, liveRoots: [100], hints: [hint]), [101, 102, 200, 201],
                   "chain first, then the reparented merge and its child; unrelated and parented-elsewhere processes untouched")
        checkEqual(ShellRunner.attributeHelpers(entries: entries, liveRoots: [100], hints: []), [101, 102],
                   "without a hint only the ppid chain counts")
        checkEqual(ShellRunner.attributeHelpers(entries: entries, liveRoots: [], hints: [hint]), [200, 201],
                   "roots already dead: the reparented merge is still found by its file stem")
        checkEqual(ShellRunner.attributeHelpers(entries: entries, liveRoots: [], hints: []), [], "nothing known, nothing attributed")
        checkEqual(ShellRunner.attributeHelpers(entries: entries, liveRoots: [100], hints: [hint], orphanParents: [777]), [101, 102],
                   "orphan parents are configurable (a Linux subreaper)")
        checkEqual(ShellRunner.attributeHelpers(entries: entries, liveRoots: [100], hints: [hint], ownPid: 101), [102, 200, 201],
                   "never ourselves")
        checkEqual(ShellRunner.attributeHelpers(entries: [], liveRoots: [100], hints: [hint]), [])
    }

    suite("Proc3 PS-2 fileStemHints")
    do {
        checkEqual(ShellRunner.fileStemHints(arguments: ["-f", "best", "-o", "/lib/Chan/abc12345678-1234abcd.mp4", "--", "https://x/y.z"]),
                   ["/lib/Chan/abc12345678-1234abcd."], "the -o path up to its extension")
        checkEqual(ShellRunner.fileStemHints(arguments: ["-o", "/lib/100%%/abc12345678-1234abcd.mp4"]), ["/lib/100%/abc12345678-1234abcd."],
                   "%% is a literal % in the output template")
        checkEqual(ShellRunner.fileStemHints(arguments: ["-o", "/tmp/a.mp4"]), [], "short stems name too many processes")
        checkEqual(ShellRunner.fileStemHints(arguments: ["/lib/Chan/noextensionhere", "/lib.d/noextensionhere"]), [], "no extension")
        checkEqual(ShellRunner.fileStemHints(arguments: ["relative/abc12345678.mp4", "abc12345678.mp4"]), [], "absolute paths only")
        checkEqual(ShellRunner.fileStemHints(arguments: ["/lib/abc12345678.mp4.verylongext"]), [], "an extension longer than 5 characters is not one")
        checkEqual(ShellRunner.fileStemHints(arguments: []), [])
    }

    // ===== PS-2: real processes, process table missed =====================================
    // The group-leader property the group layer relies on (Foundation on Linux starts every
    // child in its own group); where it does not hold the group layer is simply inactive.
    let groupLeader: Bool
    do {
        if let probe = Proc3Spawn("sleep 30") {
            groupLeader = getpgid(probe.processIdentifier) == probe.processIdentifier
            kill(probe.processIdentifier, SIGKILL)
        } else { groupLeader = false }
    }
    check(groupLeader, "children are started in a process group of their own")

    suite("Proc3 PS-2: first snapshot missed -> roots SIGTERMed at once, helpers found by the retry (AC-1 latency kept)")
    firstMissed: do {
        guard Proc3HasSetsid else { skipScenario("setsid is not installed"); break firstMissed }
        // The root ignores TERM and so do its helpers (ignored signals are inherited), so the
        // escalation is what ends them. `setsid` puts one helper out of the root's process group
        // and session: only the ppid chain of the retry can find that one.
        let reg = ProcessRegistry()
        if let root = Proc3Spawn("trap '' TERM; setsid sleep 60 & sleep 60 & wait") {
            reg.register(root)
            _ = await Proc3WaitFor(timeout: 5) { Proc3Kids(of: root.processIdentifier).count >= 2 }
            let kids = Proc3Kids(of: root.processIdentifier)
            checkEqual(kids.count, 2, "two helpers under the root")
            let calls = Proc3Calls()
            ShellRunner.setPSTextProvider(Proc3Provider(nilFirst: 1, calls))
            let before = ShellRunner.processTableSnapshotCount
            let t0 = DispatchTime.now()
            let signalled = reg.terminateAll(grace: 1)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000
            check(ms < 250, "no waiting for the retry on the calling thread (took \(ms) ms)")
            checkEqual(signalled, 1, "only the root could be signalled without a table")
            let retried = await Proc3WaitFor(timeout: 3) { calls.count >= 2 }
            check(retried != nil, "the table is asked for again")
            checkEqual(calls.timeouts, [0.25, 1.0], "first look capped at 0.25 s, the single retry at 1 s")
            checkEqual(calls.commandFlags, [false, true], "the retry also asks for command lines")
            let dead = await Proc3WaitFor(timeout: 4) { !Proc3Alive(root.processIdentifier) && !kids.contains(where: { Proc3Alive($0) }) }
            check(dead != nil, "root and BOTH helpers (including the one outside the process group) died via the escalation")
            await Proc3SleepMs(150)
            checkEqual(calls.count, 2, "retried once, not again")
            checkEqual(ShellRunner.processTableSnapshotCount - before, 2, "the retry counts as a snapshot")
            ShellRunner.setPSTextProvider(nil)
            Proc3Cleanup(kids + [root.processIdentifier])
        } else { check(false, "could not spawn /bin/sh") }
    }

    suite("Proc3 PS-2: ps never answers -> the roots' process groups are signalled, nothing else is touched")
    do {
        let reg = ProcessRegistry()
        var roots: [Process] = []
        for _ in 0..<2 { if let p = Proc3Spawn("sleep 60 & sleep 60 & wait") { reg.register(p); roots.append(p) } }
        checkEqual(roots.count, 2)
        _ = await Proc3WaitFor(timeout: 5) { roots.allSatisfy { Proc3Kids(of: $0.processIdentifier).count >= 2 } }
        let kids = roots.flatMap { Proc3Kids(of: $0.processIdentifier) }
        checkEqual(kids.count, 4)
        // A bystander in the test's own group must survive: only the roots' groups are signalled.
        let bystander = Proc3Spawn("sleep 60")
        let calls = Proc3Calls()
        ShellRunner.setPSTextProvider(Proc3Provider(nilFirst: Int.max, calls))
        reg.terminateAll(grace: 1)
        let dead = await Proc3WaitFor(timeout: 2) {
            !roots.contains(where: { Proc3Alive($0.processIdentifier) }) && !kids.contains(where: { Proc3Alive($0) })
        }
        check(dead != nil, "roots and every helper in their groups died although no table was ever available")
        if let bystander { check(Proc3Alive(bystander.processIdentifier), "an unrelated process is left alone") }
        let settled = await Proc3WaitFor(timeout: 3) { calls.count >= 2 }
        check(settled != nil)
        await Proc3SleepMs(1300)   // past the retry's own 1 s cap: it must not try a third time
        checkEqual(calls.count, 2, "one retry, then give up")
        ShellRunner.setPSTextProvider(nil)
        Proc3Cleanup(kids + roots.map { $0.processIdentifier } + (bystander.map { [$0.processIdentifier] } ?? []))
    }

    suite("Proc3 PS-2: a reparented helper is found by the file stem its root was given")
    do {
        // Pre-flight: where does an orphan go on this machine? (launchd / init = 1; a
        // subreaper elsewhere would make the stem rule inapplicable, not wrong.)
        var reparentTarget: pid_t?
        if let probe = Proc3Spawn("sleep 60 >/dev/null 2>&1 & echo $! > '\(tmp.path)/probe.pid'; exit 0") {
            _ = await Proc3WaitFor(timeout: 3) { !Proc3Alive(probe.processIdentifier) }
            if let text = try? String(contentsOfFile: tmp.appendingPathComponent("probe.pid").path, encoding: .utf8),
               let sleeper = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                await Proc3SleepMs(100)
                reparentTarget = Proc3ParentOf(sleeper)
                kill(sleeper, SIGKILL)
            }
        }
        if reparentTarget == 1 && !Proc3HasSetsid {
            skipScenario("setsid is not installed")
        } else if reparentTarget == 1 {
            let chan = tmp.appendingPathComponent("Chan", isDirectory: true)
            try? FileManager.default.createDirectory(at: chan, withIntermediateDirectories: true)
            // An ffmpeg-named shell as the helper: only download tools are attributed by file stem.
            // Its own path has no extension, so only the media stem can name it.
            let helper = tmp.appendingPathComponent("ffmpeg").path
            try? FileManager.default.removeItem(atPath: helper)
            try? FileManager.default.createSymbolicLink(atPath: helper, withDestinationPath: "/bin/sh")
            let media = chan.appendingPathComponent("abc12345678-1234abcd.mp4").path
            let reg = ProcessRegistry()
            // The root starts the helper in a session of its own (outside any group kill), with the
            // merge-style name next to the file the root was told to write, then waits and dies on TERM.
            let script = "setsid \"$0\" -c 'sleep 60; :' merge \"${1%.mp4}.f137.mp4\" & wait"
            let root = Proc3Spawn(script, arguments: [helper, media])
            if let root {
                reg.register(root)
                _ = await Proc3WaitFor(timeout: 5) { Proc3Kids(of: root.processIdentifier).count >= 2 }   // helper + its sleep
                let kids = Proc3Kids(of: root.processIdentifier)
                check(kids.count >= 2, "the merge stand-in and its sleep are running (\(kids.count))")
                let calls = Proc3Calls()
                ShellRunner.setPSTextProvider(Proc3Provider(nilFirst: 1, calls))
                reg.terminateAll(grace: 1)
                let dead = await Proc3WaitFor(timeout: 4) { !Proc3Alive(root.processIdentifier) && !kids.contains(where: { Proc3Alive($0) }) }
                check(dead != nil, "the helper that reparented to launchd, and its child, were stopped")
                ShellRunner.setPSTextProvider(nil)
                Proc3Cleanup(kids + [root.processIdentifier])
            } else { check(false, "could not spawn /bin/sh") }
        } else {
            print("    (reparent target is \(reparentTarget.map { String($0) } ?? "unknown"), not 1: file-stem scenario covered by the attributeHelpers checks)")
        }
    }

    suite("Proc3 PS-2: ps answers on the first try -> one snapshot, no retry, no group signal needed")
    do {
        let reg = ProcessRegistry()
        var roots: [Process] = []
        for _ in 0..<2 { if let p = Proc3Spawn("sleep 60 & sleep 60 & wait") { reg.register(p); roots.append(p) } }
        _ = await Proc3WaitFor(timeout: 5) { roots.allSatisfy { Proc3Kids(of: $0.processIdentifier).count >= 2 } }
        let kids = roots.flatMap { Proc3Kids(of: $0.processIdentifier) }
        let calls = Proc3Calls()
        ShellRunner.setPSTextProvider(Proc3Provider(nilFirst: 0, calls))
        let signalled = reg.terminateAll(grace: 1)
        checkEqual(signalled, 6, "2 roots + 4 descendants")
        let dead = await Proc3WaitFor(timeout: 2) {
            !roots.contains(where: { Proc3Alive($0.processIdentifier) }) && !kids.contains(where: { Proc3Alive($0) })
        }
        check(dead != nil)
        await Proc3SleepMs(1300)
        checkEqual(calls.count, 1, "exactly one snapshot on the fast path")
        checkEqual(calls.commandFlags, [false], "and it is the cheap pid/ppid one")
        ShellRunner.setPSTextProvider(nil)
        Proc3Cleanup(kids + roots.map { $0.processIdentifier })
    }

    suite("Proc3 PS-2: quit path (terminateAllAndWait) also finds the helpers after a missed snapshot")
    quitPath: do {
        guard Proc3HasSetsid else { skipScenario("setsid is not installed"); break quitPath }
        let reg = ProcessRegistry()
        if let root = Proc3Spawn("trap '' TERM; setsid sleep 60 & sleep 60 & wait") {
            reg.register(root)
            _ = await Proc3WaitFor(timeout: 5) { Proc3Kids(of: root.processIdentifier).count >= 2 }
            let kids = Proc3Kids(of: root.processIdentifier)
            checkEqual(kids.count, 2)
            let calls = Proc3Calls()
            ShellRunner.setPSTextProvider(Proc3Provider(nilFirst: 1, calls))
            let n = reg.terminateAllAndWait(timeout: 1)
            checkEqual(n, 3, "root + both helpers")
            check(!Proc3Alive(root.processIdentifier), "root dead on return")
            check(!kids.contains(where: { Proc3Alive($0) }), "both helpers dead on return")
            checkEqual(calls.count, 2)
            ShellRunner.setPSTextProvider(nil)
            Proc3Cleanup(kids + [root.processIdentifier])
        } else { check(false, "could not spawn /bin/sh") }
    }

    suite("Proc3 PS-2: terminateTreeAndWait(pid:) (launch reaper) retries a slow snapshot before signalling")
    do {
        if let root = Proc3Spawn("sleep 60 & sleep 60 & wait") {
            _ = await Proc3WaitFor(timeout: 5) { Proc3Kids(of: root.processIdentifier).count >= 2 }
            let kids = Proc3Kids(of: root.processIdentifier)
            checkEqual(kids.count, 2)
            let calls = Proc3Calls()
            ShellRunner.setPSTextProvider(Proc3Provider(nilFirst: 1, calls))
            let n = ShellRunner.terminateTreeAndWait(pid: root.processIdentifier, timeout: 2)
            checkEqual(n, 3, "root + both helpers signalled")
            checkEqual(calls.timeouts, [0.25, 1.0], "second try with the longer cap")
            check(!Proc3Alive(root.processIdentifier) && !kids.contains(where: { Proc3Alive($0) }), "all dead on return")
            ShellRunner.setPSTextProvider(nil)
            Proc3Cleanup(kids + [root.processIdentifier])
        } else { check(false, "could not spawn /bin/sh") }
    }

    // ===== PS-3: the launch sweep ==========================================================
    let roots = ["/Volumes/My Drive/LocalTube", "/Users/dad/Movies/LocalTube"]
    func sweep(_ line: String, roots rs: [String] = roots) -> Bool? {
        guard let e = LegacyOrphanSweep.parse(psOutput: line).first else { return nil }
        return LegacyOrphanSweep.isLegacyOrphan(e, libraryRoots: rs, ownPid: 99999)
    }

    suite("Proc3 PS-3: genuine leftovers of our downloader are still stopped")
    do {
        let lib = "/Volumes/My Drive/LocalTube/Cars/videos"
        checkEqual(sweep("  4242     1 /opt/homebrew/Cellar/python@3.13/3.13.1/Frameworks/Python.framework/Versions/3.13/Resources/Python.app/Contents/MacOS/Python /opt/homebrew/bin/yt-dlp -o \(lib)/abc-1234.mp4 -- https://www.youtube.com/watch?v=abcdefghijk"),
                   true, "python running the yt-dlp script, root with a space")
        checkEqual(sweep("  4243     1 /opt/homebrew/bin/ffmpeg -y -loglevel repeat+info -i file:\(lib)/x.f137.mp4 -i file:\(lib)/x.f140.m4a -c copy file:\(lib)/x.temp.mp4"),
                   true, "the merge: inputs .fNNN. and output .temp.")
        checkEqual(sweep("  4244     1 /opt/homebrew/bin/ffmpeg -y -loglevel repeat+info -i file:\(lib)/x.mp4 -c copy -movflags +faststart file:\(lib)/x.temp.mp4"),
                   true, "a post-processing output .temp. behind file:")
        checkEqual(sweep("  4245     1 /opt/homebrew/bin/ffmpeg -i file:\(lib)/x.mp4.part-Frag3 -c copy y.mp4"), true, ".part-Frag<n>")
        checkEqual(sweep("  4246     1 /opt/homebrew/bin/ffmpeg -i file:\(lib)/x.mp4.part -c copy y.mp4"), true, ".part at the end of an argument")
        checkEqual(sweep("  4247     1 /opt/homebrew/bin/ffmpeg -i \(lib)/x.mp4.ytdl -c copy y.mp4"), true, ".ytdl")
        checkEqual(sweep("  4248     1 /Users/dad/bin/yt-dlp_macos -o /Users/dad/Movies/LocalTube/a.mp4 u"), true, "PyInstaller build")
        checkEqual(sweep("  4249     1 /Users/dad/bin/yt-dlp_macos_legacy -o /Users/dad/Movies/LocalTube/a.mp4 u"), true, "legacy PyInstaller build")
        checkEqual(sweep("  4250     1 /usr/bin/python3 -m yt_dlp -o /Users/dad/Movies/LocalTube/a.mp4 u"), true, "python -m yt_dlp")
        checkEqual(sweep("  4251     1 /opt/homebrew/bin/yt-dlp --paths=/Users/dad/Movies/LocalTube/Chan u"), true, "root after '='")
        checkEqual(sweep("  4252     1 /opt/homebrew/bin/yt-dlp --paths home:/Users/dad/Movies/LocalTube/Chan u"), true, "root after ':'")
        checkEqual(sweep("4253\t1\t/opt/homebrew/bin/yt-dlp -o /Users/dad/Movies/LocalTube/a.mp4 u"), true, "tab separated ps columns")
    }

    suite("Proc3 PS-3: the owner's own work is left alone (probe3 rows)")
    do {
        checkEqual(sweep("  5000   800 /opt/homebrew/bin/ffmpeg -i /Volumes/My Drive/LocalTube/Cars/videos/x.mp4 -c copy /tmp/out.part1.mp4"), false,
                   "Terminal job: its parent is a shell")
        checkEqual(sweep("  5002     1 /opt/homebrew/bin/ffmpeg -i /Volumes/My Drive/LocalTube/Birthdays/Kids.Party/clip.mp4 -vf scale=1280:-2 /tmp/small.mp4"), false,
                   "'.part' inside 'Kids.Party' is not a .part file")
        checkEqual(sweep("  5003     1 /opt/homebrew/bin/ffmpeg -i /Volumes/My Drive/LocalTube/Sports/Race.F1.2026.mp4 -c copy /tmp/race.mkv"), false,
                   "'.F1.2026' is not a format id")
        checkEqual(sweep("  5004     1 /opt/homebrew/bin/ffmpeg -i /Volumes/My Drive/LocalTube/Misc/movie.temp.mp4 -an /tmp/mute.mp4"), false,
                   "'.temp.' as an INPUT is somebody's own file")
        checkEqual(sweep("  5004     1 /opt/homebrew/bin/ffmpeg -i /Volumes/My Drive/LocalTube/Misc/movie.mp4 -an /Volumes/My Drive/LocalTube/Misc/movie.temp.mp4"), false,
                   "a '.temp.' output without yt-dlp's file: prefix is not ours either")
        checkEqual(sweep("  5005     1 /usr/bin/python3 /Users/dad/Movies/LocalTube/scripts/yt-dlp-wrapper.py"), false,
                   "a script whose NAME merely contains yt-dlp")
        checkEqual(sweep("  5006     1 /opt/homebrew/bin/yt-dlp -o /Volumes/Backup/Users/dad/Movies/LocalTube/x.mp4 https://youtu.be/abcdefghijk"), false,
                   "another volume's copy of the path: the root must start a path")
        checkEqual(sweep("  5007     1 /usr/local/bin/yt-dlp-wrapper -o /Users/dad/Movies/LocalTube/a.mp4 u"), false, "a program NAMED yt-dlp-wrapper")
        checkEqual(sweep("  5008     1 /usr/bin/python3 /Users/dad/yt-dlp-nightly.py /Users/dad/Movies/LocalTube/a.mp4"), false, "python script yt-dlp-nightly.py")
        checkEqual(sweep("  5009     1 /opt/homebrew/bin/ffmpeg -i /Users/dad/Movies/LocalTube/x.part1.mp4 /tmp/o.mp4"), false, "'.part1' is not '.part'")
        checkEqual(sweep("  5010     1 /opt/homebrew/bin/ffmpeg -i /Users/dad/Movies/LocalTube/a.mp4 /tmp/o.f1.2026.mp4"), false, "'.f1.2026.mp4'")
        checkEqual(sweep("  5011     1 /opt/homebrew/bin/ffprobe -v error /Users/dad/Movies/LocalTube/a.mp4.part"), false, "ffprobe is never matched")
        checkEqual(sweep("  5012     1 /opt/homebrew/bin/yt-dlp -o /Users/dad/Movies/LocalTubeBackup/a.mp4 u"), false, "sibling folder with the same prefix")
        checkEqual(sweep("  5013   123 /opt/homebrew/bin/yt-dlp -o /Users/dad/Movies/LocalTube/a.mp4 u"), false, "parent alive")
        // The prefix check in the middle of a path, for either root.
        checkEqual(sweep("  5014     1 /opt/homebrew/bin/yt-dlp -o /mnt/Volumes/My Drive/LocalTube/a.mp4 u"), false, "root preceded by more path")
    }

    suite("Proc3 PS-3: the legacy sweep end to end still stops a real leftover, and only that")
    do {
        let lib = tmp.appendingPathComponent("Library/Chan", isDirectory: true)
        try? FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        let fake = tmp.appendingPathComponent("ffmpeg").path
        try? FileManager.default.removeItem(atPath: fake)
        try? FileManager.default.createSymbolicLink(atPath: fake, withDestinationPath: "/bin/sh")
        func spawnFake(_ out: String) -> Process? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: fake)
            p.arguments = ["-c", "sleep 60; : \(out)"]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try ShellRunner.launch(p) } catch { return nil }
            return p
        }
        let mine = spawnFake("file:\(lib.path)/abc-1234abcd.temp.mp4")
        let owners = spawnFake("\(lib.path)/Kids.Party/clip.mp4")
        if let mine, let owners {
            await Proc3SleepMs(200)
            let libRoot = tmp.appendingPathComponent("Library").path
            let stopped = ProcessReaper.sweepLegacyOrphans(libraryRoots: [libRoot], lister: Proc3Lister(), orphanParents: [getpid()])
            check(stopped.contains(mine.processIdentifier), "our merge output was stopped: \(stopped)")
            check(!stopped.contains(owners.processIdentifier), "the owner's ffmpeg on Kids.Party was not")
            let gone = await Proc3WaitFor(timeout: 3) { !Proc3Alive(mine.processIdentifier) }
            check(gone != nil)
            check(Proc3Alive(owners.processIdentifier), "still running")
        } else { check(false, "could not spawn the ffmpeg-named shells") }
        for p in [mine, owners].compactMap({ $0 }) { kill(p.processIdentifier, SIGKILL) }
    }

    // ===== PS-4: a ps that does not answer ================================================
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func rec(_ pid: pid_t, _ exe: String = "yt-dlp") -> ActiveProcessRecord {
        ActiveProcessRecord(pid: pid, startTime: t0, executable: exe, outputPath: "/v/\(pid).mp4.part")
    }
    let ours = LiveProcessInfo(startTime: t0.addingTimeInterval(1), command: "/opt/homebrew/bin/yt-dlp -o /v/x.mp4")
    let recycled = LiveProcessInfo(startTime: t0.addingTimeInterval(7200), command: "/usr/bin/vim notes.txt")

    suite("Proc3 PS-4 reapOrphans: unknown is retried once with a longer cap, then the record is KEPT")
    do {
        let store = ActiveProcessStore(fileURL: tmp.appendingPathComponent("ps4-a.json"))
        store.add(rec(12))
        let inspector = Proc3Inspector([12: [.unknown, .unknown]])
        let log = Proc3PidLog()
        let killed = ProcessReaper.reapOrphans(store: store, inspector: inspector, terminate: { log.add($0) }, now: t0)
        checkEqual(killed, [], "nothing is known, nothing is killed")
        checkEqual(inspector.timeouts(for: 12), [0.5, 2.0], "quick look, then one retry with a 2 s cap")
        checkEqual(store.all().map { $0.pid }, [12], "the record survives for the next launch")

        // Next launch: ps answers, the orphan is still running -> it is reaped and the record goes.
        let next = Proc3Inspector([12: [.alive(ours)]])
        checkEqual(ProcessReaper.reapOrphans(store: store, inspector: next, terminate: { log.add($0) }, now: t0), [12], "tried again, and killed")
        checkEqual(log.all, [12])
        checkEqual(store.all(), [], "now the record is removed")
    }

    suite("Proc3 PS-4 reapOrphans: the retry can answer; gone and recycled records are removed")
    do {
        let store = ActiveProcessStore(fileURL: tmp.appendingPathComponent("ps4-b.json"))
        for r in [rec(21), rec(22), rec(23), rec(24)] { store.add(r) }
        let inspector = Proc3Inspector([
            21: [.unknown, .alive(ours)],      // slow first, answers on the retry: killed
            22: [.gone],                       // really gone
            23: [.alive(recycled)],            // pid reused by another program
            24: [.unknown, .gone],             // slow first, gone on the retry
        ])
        let log = Proc3PidLog()
        let killed = ProcessReaper.reapOrphans(store: store, inspector: inspector, terminate: { log.add($0) }, now: t0)
        checkEqual(killed, [21])
        checkEqual(log.all, [21], "terminate only for the match")
        checkEqual(inspector.timeouts(for: 21), [0.5, 2.0])
        checkEqual(inspector.timeouts(for: 22), [0.5], "a definite answer is not retried")
        checkEqual(store.all(), [], "every record was resolved")
    }

    suite("Proc3 PS-4 reapOrphans: with ps down the retries do not pile up (launch stays short)")
    do {
        let store = ActiveProcessStore(fileURL: tmp.appendingPathComponent("ps4-c.json"))
        for r in [rec(31), rec(32), rec(33)] { store.add(r) }
        let inspector = Proc3Inspector([31: [.unknown], 32: [.unknown], 33: [.alive(ours)]])
        let log = Proc3PidLog()
        let killed = ProcessReaper.reapOrphans(store: store, inspector: inspector, terminate: { log.add($0) }, now: t0)
        checkEqual(inspector.timeouts(for: 31), [0.5, 2.0], "the first record gets the one retry")
        checkEqual(inspector.timeouts(for: 32), [0.5], "after that ps is treated as down: one quick try each")
        checkEqual(inspector.timeouts(for: 33), [0.5])
        checkEqual(killed, [33], "a record that does get an answer is still handled")
        checkEqual(store.all().map { $0.pid }.sorted(), [31, 32], "both unanswered records are kept")
    }

    suite("Proc3 PS-4 reapOrphans: an inspector that only knows inspect(pid:) keeps its old meaning")
    do {
        struct Legacy: LiveProcessInspector {
            var table: [pid_t: LiveProcessInfo]
            func inspect(pid: pid_t) -> LiveProcessInfo? { table[pid] }
        }
        let store = ActiveProcessStore(fileURL: tmp.appendingPathComponent("ps4-d.json"))
        store.add(rec(41)); store.add(rec(42))
        let log = Proc3PidLog()
        let killed = ProcessReaper.reapOrphans(store: store, inspector: Legacy(table: [41: ours]), terminate: { log.add($0) }, now: t0)
        checkEqual(killed, [41])
        checkEqual(store.all(), [], "nil from inspect is 'gone'")
    }

    suite("Proc3 PS-4 reapOrphans: records added meanwhile are not wiped (per-record removal)")
    do {
        let store = ActiveProcessStore(fileURL: tmp.appendingPathComponent("ps4-e.json"))
        store.add(rec(51))
        let inspector = Proc3Inspector([51: [.gone]])
        // A helper spawned by this run records itself while the reaper is working.
        final class Adding: LiveProcessInspector, @unchecked Sendable {
            let inner: Proc3Inspector, store: ActiveProcessStore, extra: ActiveProcessRecord
            init(_ i: Proc3Inspector, _ s: ActiveProcessStore, _ e: ActiveProcessRecord) { inner = i; store = s; extra = e }
            func inspect(pid: pid_t) -> LiveProcessInfo? { inner.inspect(pid: pid) }
            func lookup(pid: pid_t, timeout: TimeInterval) -> LiveProcessLookup {
                store.add(extra)
                return inner.lookup(pid: pid, timeout: timeout)
            }
        }
        let fresh = rec(52)
        ProcessReaper.reapOrphans(store: store, inspector: Adding(inspector, store, fresh), terminate: { _ in }, now: t0)
        checkEqual(store.all().map { $0.pid }, [52], "only the handled record was removed")
    }

    suite("Proc3 PS-4 PsProcessInspector: a ps that times out is .unknown, a pid that does not exist is .gone")
    do {
        let me = getpid()
        let line = "Fri Dec 18 10:20:30 2026 /opt/homebrew/bin/yt-dlp -o /v/x.mp4"
        let asked = Proc3Calls()
        func inspector(_ answer: @escaping @Sendable () -> String?) -> PsProcessInspector {
            PsProcessInspector(capture: { _, _, timeout in asked.record(timeout); return answer() })
        }
        checkEqual(inspector { nil }.lookup(pid: me, timeout: 0.5), .unknown, "timeout / launch failure")
        checkEqual(inspector { "" }.lookup(pid: me, timeout: 0.5), .gone, "ps ran and printed nothing")
        checkEqual(inspector { "  \n" }.lookup(pid: me, timeout: 0.5), .gone, "blank output")
        checkEqual(inspector { "garbage\n" }.lookup(pid: me, timeout: 0.5), .unknown, "an answer we cannot read is not 'gone'")
        if case .alive(let info) = inspector({ line + "\n" }).lookup(pid: me, timeout: 0.5) {
            checkEqual(info.executableName, "yt-dlp")
        } else { check(false, "a readable line is .alive") }
        check(inspector { nil }.inspect(pid: me) == nil, "inspect(pid:) is nil when unknown")

        let before = asked.count
        checkEqual(inspector { nil }.lookup(pid: 0x7ffffff0, timeout: 0.5), .gone, "no such pid: the kernel says so, ps is not needed")
        checkEqual(inspector { nil }.lookup(pid: 0, timeout: 0.5), .gone)
        checkEqual(asked.count, before, "ps was not even started for a pid that does not exist")

        let timeouts = Proc3Calls()
        _ = PsProcessInspector(capture: { _, _, t in timeouts.record(t); return "" }).lookup(pid: me, timeout: 2)
        checkEqual(timeouts.timeouts, [2.0], "the caller's cap reaches ps")
    }

    suite("Proc3 PS-4 end to end: the first ps run times out, the retry finds the orphan, it is reaped")
    do {
        let named = tmp.appendingPathComponent("ffmpeg").path   // argv[0] shows as ffmpeg
        try? FileManager.default.removeItem(atPath: named)
        var linked = false
        for target in ["/bin/sleep", "/usr/bin/sleep"] where !linked {
            if (try? FileManager.default.createSymbolicLink(atPath: named, withDestinationPath: target)) != nil { linked = true }
        }
        check(linked, "could create the ffmpeg-named sleep")
        let victim = Process()
        victim.executableURL = URL(fileURLWithPath: named)
        victim.arguments = ["60"]
        victim.standardInput = FileHandle.nullDevice
        victim.standardOutput = FileHandle.nullDevice
        victim.standardError = FileHandle.nullDevice
        if (try? ShellRunner.launch(victim)) != nil {
            let pid = victim.processIdentifier
            let store = ActiveProcessStore(fileURL: tmp.appendingPathComponent("ps4-e2e.json"))
            store.track(victim, outputPath: "/tmp/ps4.mp4.part")
            let calls = Proc3Calls()
            let flaky = PsProcessInspector(capture: { path, args, timeout in
                if calls.record(timeout) == 1 { return nil }   // ps "did not answer"
                return ShellRunner.captureDirect(path, arguments: args, timeout: max(timeout, 10))
            })
            let killed = ProcessReaper.reapOrphans(store: store, inspector: flaky)
            checkEqual(killed, [pid], "the orphan was not forgotten after one slow ps")
            checkEqual(calls.timeouts, [0.5, 2.0])
            let dead = await Proc3WaitFor(timeout: 3) { !Proc3Alive(pid) }
            check(dead != nil, "victim dead")
            checkEqual(store.all(), [], "record removed once the orphan is dead")

            // And when ps never answers, the live orphan's record is kept.
            let second = Process()
            second.executableURL = URL(fileURLWithPath: named)
            second.arguments = ["60"]
            second.standardInput = FileHandle.nullDevice
            second.standardOutput = FileHandle.nullDevice
            second.standardError = FileHandle.nullDevice
            if (try? ShellRunner.launch(second)) != nil {
                store.track(second, outputPath: "/tmp/ps4b.mp4.part")
                let down = PsProcessInspector(capture: { _, _, _ in nil })
                checkEqual(ProcessReaper.reapOrphans(store: store, inspector: down), [], "cannot tell: nothing killed")
                checkEqual(store.all().map { $0.pid }, [second.processIdentifier], "record kept")
                check(Proc3Alive(second.processIdentifier), "and the process was not touched")
                checkEqual(ProcessReaper.reapOrphans(store: store, inspector: Proc3PatientInspector()), [second.processIdentifier], "next launch, ps works: reaped")
                _ = await Proc3WaitFor(timeout: 3) { !Proc3Alive(second.processIdentifier) }
                checkEqual(store.all(), [])
                Proc3Cleanup([second.processIdentifier])
            } else { check(false, "could not spawn the second victim") }
            Proc3Cleanup([pid])
        } else { check(false, "could not spawn the ffmpeg-named sleep") }
    }

    // Leave nothing behind for the next suite.
    ShellRunner.setPSTextProvider(nil)
    _ = ProcessRegistry.maintenance.terminateAll(grace: 0.1)
    await Proc3SleepMs(50)
}
