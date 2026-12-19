import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// P1b: process control and background helpers.
//   * shouldLaunch + reserve-before-launch: a registry kill can never miss a process
//   * ProcessRegistry.maintenance: class-B helpers die as ShellError.cancelled
//   * AC-1 kill budget: ONE process-table snapshot for any number of roots
//   * resolveBinary cache, captureDirect hard timeout
//   * ProcessReaper: -ww command, DST-repeated hour, UP-7 legacy orphan sweep

// MARK: helpers (names prefixed P1b: every test file is one module)

private func P1bSpawn(_ script: String) -> Process? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", script]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try ShellRunner.launch(p) } catch { return nil }
    return p
}

private func P1bSleepMs(_ ms: Int) async {
    try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
}

/// Polls every 10 ms; returns the elapsed seconds, or nil on timeout.
private func P1bWaitFor(timeout: TimeInterval, _ condition: () -> Bool) async -> TimeInterval? {
    let start = Date()
    while Date().timeIntervalSince(start) < timeout {
        if condition() { return Date().timeIntervalSince(start) }
        await P1bSleepMs(10)
    }
    return condition() ? Date().timeIntervalSince(start) : nil
}

private final class P1bBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

private final class P1bCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func hit() { lock.lock(); n += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
}

private func P1bTempDir(_ tag: String) -> URL {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("lt-p1b-\(tag)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func P1bAlive(_ pid: pid_t) -> Bool { ShellRunner.isProcessAlive(pid) }

/// Writes an executable script and returns its path.
private func P1bScript(_ dir: URL, _ name: String, _ body: String) -> String {
    let url = dir.appendingPathComponent(name)
    try? Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url.path
}

private func P1bReadPid(_ path: String) -> pid_t? {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// Calendar in a DST zone for the ambiguous-hour tests.
private func P1bCalendar(_ zone: String) -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: zone) ?? TimeZone(secondsFromGMT: 0)!
    return cal
}

private func P1bUTC(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int) -> Date {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    var c = DateComponents()
    c.year = y; c.month = mo; c.day = d; c.hour = h; c.minute = mi; c.second = s
    return cal.date(from: c) ?? .distantPast
}

func runP1bProcessControlTests() async {
    let tmp = P1bTempDir("main")
    defer { try? FileManager.default.removeItem(at: tmp) }

    // ===== (a) shouldLaunch ==============================================================
    suite("P1b run(): shouldLaunch == false throws .cancelled and starts nothing")
    do {
        let marker = tmp.appendingPathComponent("run-no-launch").path
        let r = ProcessRegistry()
        let asked = P1bCounter()
        var kind = "none"
        do {
            _ = try await ShellRunner.run("/bin/sh", args: ["-c", "touch '\(marker)'"], registry: r,
                                          shouldLaunch: { asked.hit(); return false })
        } catch ShellError.cancelled { kind = "cancelled" } catch { kind = "other:\(error)" }
        checkEqual(kind, "cancelled")
        checkEqual(asked.count, 1, "evaluated exactly once")
        await P1bSleepMs(150)
        check(!FileManager.default.fileExists(atPath: marker), "process was never started")
        check(r.isEmpty, "registry empty")
    }

    suite("P1b run(): shouldLaunch == true runs normally")
    do {
        let asked = P1bCounter()
        let out = try? await ShellRunner.run("/bin/sh", args: ["-c", "sleep 0.2; echo ok"], shouldLaunch: { asked.hit(); return true })
        checkEqual(out ?? "", "ok")
        checkEqual(asked.count, 1)
    }

    // ===== GB-5 / LC-12(a): registry kill between "reserved" and "launched" ==============
    suite("P1b run(): a registry kill issued after reservation, before launch, is not missed")
    do {
        let r = ProcessRegistry()
        let pidFile = tmp.appendingPathComponent("run-window.pid").path
        var kind = "none"
        let t0 = Date()
        do {
            // The closure runs after reserve() and right before launch: the exact
            // window the finding describes. A real gate close lands here.
            _ = try await ShellRunner.run(
                "/bin/sh", args: ["-c", "echo $$ > '\(pidFile)'; sleep 30"], timeout: 60, registry: r,
                shouldLaunch: { r.terminateAll(grace: 1); return true })
        } catch ShellError.cancelled { kind = "cancelled" } catch { kind = "other:\(error)" }
        checkEqual(kind, "cancelled", "surfaces as .cancelled")
        check(Date().timeIntervalSince(t0) < 5, "returned promptly, not after the 30 s sleep")
        if let pid = P1bReadPid(pidFile) {
            let dead = await P1bWaitFor(timeout: 2) { !P1bAlive(pid) }
            check(dead != nil, "the process that started inside the window was killed")
        } else {
            // The shell died before writing its pid file: it was killed even earlier.
            check(true)
        }
        check(r.isEmpty, "registry empty")
    }

    suite("P1b stream(): shouldLaunch == false, and a kill in the reservation window")
    do {
        let marker = tmp.appendingPathComponent("stream-no-launch").path
        let r = ProcessRegistry()
        let code = P1bBox<Int32?>(nil)
        ShellRunner.stream("/bin/sh", args: ["-c", "touch '\(marker)'"], registry: r, shouldLaunch: { false },
                           onLine: { _ in }, onCompletion: { code.value = $0 })
        checkEqual(code.value ?? 99, ShellRunner.notLaunchedExitCode, "completion reports 'not launched'")
        await P1bSleepMs(150)
        check(!FileManager.default.fileExists(atPath: marker), "never started")
        check(r.isEmpty)

        let code2 = P1bBox<Int32?>(nil)
        let pidFile = tmp.appendingPathComponent("stream-window.pid").path
        ShellRunner.stream("/bin/sh", args: ["-c", "echo $$ > '\(pidFile)'; sleep 30"], registry: r,
                           shouldLaunch: { r.terminateAll(grace: 1); return true },
                           onLine: { _ in }, onCompletion: { code2.value = $0 })
        // 20 s: on swift-corelibs a pipe EOF can be missed, and then stream's completion
        // only arrives at ShellRunner's 15 s safety net (loaded boxes, DS-3).
        let done = await P1bWaitFor(timeout: 20) { code2.value != nil }
        check(done != nil, "the process started inside the window was killed (completion fired)")
        check((code2.value ?? 0) != 0, "non-zero exit")
        if let pid = P1bReadPid(pidFile) { check(!P1bAlive(pid), "dead") }
        check(r.isEmpty)
    }

    suite("P1b registry: reserve/markLaunched contract")
    do {
        let r = ProcessRegistry()
        if let p = P1bSpawn("sleep 30") {
            r.reserve(p)
            check(r.isEmpty, "a reservation is not a launched process")
            checkEqual(r.terminateAll(grace: 1), 0, "nothing running to signal yet")
            check(P1bAlive(p.processIdentifier), "terminateAll did not touch the unreserved-launch process")
            check(r.markLaunched(p), "launch after a kill request: spawner must kill it now")
            check(!r.markLaunched(p), "the request is delivered once")
            ShellRunner.terminateTree(p, grace: 1)
            _ = await P1bWaitFor(timeout: 2) { !P1bAlive(p.processIdentifier) }
            r.remove(p)
            check(r.isEmpty)
            check(r.consumeTerminationFlag(for: p), "the stop is remembered for run()")
            check(!r.consumeTerminationFlag(for: p), "...once")
        }
        // A fresh reservation without a kill is not flagged.
        if let q = P1bSpawn("sleep 30") {
            r.reserve(q)
            check(!r.markLaunched(q))
            check(r.count == 1)
            r.terminateAll(grace: 1)
            _ = await P1bWaitFor(timeout: 2) { !P1bAlive(q.processIdentifier) }
            r.remove(q)
        }
    }

    // ===== (b) a stopped helper is .cancelled whatever it exits with =====================
    suite("P1b run(): registry kill is .cancelled even when the tool answers TERM with exit 143")
    do {
        let r = ProcessRegistry()
        let task = Task { () -> String in
            // A wrapper (PyInstaller bootloader style) that turns SIGTERM into an ordinary exit code.
            try await ShellRunner.run("/bin/sh", args: ["-c", "trap 'exit 143' TERM; sleep 30 & wait"], timeout: 60, registry: r)
        }
        let up = await P1bWaitFor(timeout: 3) { r.count == 1 }
        check(up != nil)
        await P1bSleepMs(150)   // let the shell install its trap
        r.terminateAll(grace: 1)
        var kind = "none"
        do { _ = try await task.value }
        catch ShellError.cancelled { kind = "cancelled" }
        catch ShellError.nonZeroExit(let c, _) { kind = "nonZeroExit(\(c))" }
        catch { kind = "other:\(error)" }
        checkEqual(kind, "cancelled")
    }

    suite("P1b run(): an ordinary failure with a registry is still nonZeroExit")
    do {
        let r = ProcessRegistry()
        var kind = "none"
        do { _ = try await ShellRunner.run("/bin/sh", args: ["-c", "exit 7"], registry: r) }
        catch ShellError.nonZeroExit(let c, _) { kind = "nonZeroExit(\(c))" }
        catch { kind = "other:\(error)" }
        checkEqual(kind, "nonZeroExit(7)")
    }

    // ----- class-B entry points through the shared maintenance registry -----
    let fakeBin = tmp.appendingPathComponent("bin", isDirectory: true)
    try? FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
    let pidFile = tmp.appendingPathComponent("fake-ytdlp.pid").path
    let startedFile = tmp.appendingPathComponent("fake-ytdlp.started").path
    let fakeYtDlp = P1bScript(fakeBin, "yt-dlp", "echo $$ > '\(pidFile)'\ntouch '\(startedFile)'\nsleep 30 & wait")
    // Seed the binary cache with the stand-in: `which yt-dlp` finds nothing on a
    // machine without yt-dlp, so resolveBinary falls back to the candidate list.
    // (Not via PATH: swift-corelibs readability handlers can lose the EOF of a
    // fast-exiting child on Linux, which would stall a real `which` for 10 s.)
    ShellRunner.clearBinaryCache()
    let resolved = await ShellRunner.resolveBinary("yt-dlp", fallbacks: [fakeYtDlp])
    let canUseFake = resolved == fakeYtDlp
    if !canUseFake { print("    (skipped: a real yt-dlp is installed at \(resolved))") }

    if canUseFake {
        suite("P1b ChannelSyncService.fetchVideoList: maintenance kill surfaces as ShellError.cancelled")
        do {
            try? FileManager.default.removeItem(atPath: pidFile)
            let task = Task { () -> [ChannelSyncEntry] in
                try await ChannelSyncService.fetchVideoList(youtubeChannelId: "@P1bTestChan", timeout: 60)
            }
            let up = await P1bWaitFor(timeout: 5) { ProcessRegistry.maintenance.count == 1 && P1bReadPid(pidFile) != nil }
            check(up != nil, "listing registered in the maintenance registry")
            let helperPid = P1bReadPid(pidFile) ?? 0
            _ = await P1bWaitFor(timeout: 3) { !ShellRunner.descendants(of: helperPid).isEmpty }
            let helperKids = ShellRunner.descendants(of: helperPid)
            let killed = ProcessRegistry.maintenance.terminateAll(grace: 1)
            check(killed >= 1, "terminateAll signalled the helper (\(killed))")
            var kind = "none"
            do { _ = try await task.value }
            catch ShellError.cancelled { kind = "cancelled" }
            catch { kind = "other:\(error)" }
            checkEqual(kind, "cancelled", "never a generic failure, never an empty list")
            if let pid = P1bReadPid(pidFile) {
                let dead = await P1bWaitFor(timeout: 2) { !P1bAlive(pid) && !helperKids.contains(where: { P1bAlive($0) }) }
                check(dead != nil, "yt-dlp stand-in and its children are dead")
                check(!helperKids.isEmpty, "the stand-in had a child process to kill")
            }
            check(ProcessRegistry.maintenance.isEmpty, "maintenance registry empties")
        }

        suite("P1b ChannelSyncService.fetchVideoList: shouldLaunch == false never spawns")
        do {
            try? FileManager.default.removeItem(atPath: startedFile)
            var kind = "none"
            do { _ = try await ChannelSyncService.fetchVideoList(youtubeChannelId: "@P1bTestChan", shouldLaunch: { false }) }
            catch ShellError.cancelled { kind = "cancelled" } catch { kind = "other:\(error)" }
            checkEqual(kind, "cancelled")
            await P1bSleepMs(150)
            check(!FileManager.default.fileExists(atPath: startedFile), "yt-dlp was not started")
        }

        suite("P1b ChannelBannerService: maintenance kill is .cancelled (fetchBanner) / nil (fetchAndDownload)")
        do {
            try? FileManager.default.removeItem(atPath: pidFile)
            let root = tmp.appendingPathComponent("lib").path
            let task = Task { () -> String? in
                try await ChannelBannerService.fetchBanner(youtubeChannelId: "@P1bTestChan", sanitizedFolderName: "Chan", rootFolder: root)
            }
            let up = await P1bWaitFor(timeout: 5) { ProcessRegistry.maintenance.count == 1 && P1bReadPid(pidFile) != nil }
            check(up != nil, "banner helper registered")
            ProcessRegistry.maintenance.terminateAll(grace: 1)
            var kind = "none"
            do { _ = try await task.value } catch ShellError.cancelled { kind = "cancelled" } catch { kind = "other:\(error)" }
            checkEqual(kind, "cancelled")

            try? FileManager.default.removeItem(atPath: startedFile)
            let plain = await ChannelBannerService.fetchAndDownload(
                youtubeChannelId: "@P1bTestChan", sanitizedFolderName: "Chan", rootFolder: root, shouldLaunch: { false })
            check(plain == nil, "fetchAndDownload keeps returning nil")
            await P1bSleepMs(100)
            check(!FileManager.default.fileExists(atPath: startedFile), "shouldLaunch == false: no yt-dlp")
        }

        suite("P1b ChannelResolverService: resolve / fetchVideoURLs stopped by the gate are .cancelled")
        do {
            try? FileManager.default.removeItem(atPath: pidFile)
            let resolveTask = Task { () -> ResolvedChannel in
                try await ChannelResolverService.resolve(youtubeURL: "https://www.youtube.com/@P1bTestChan")
            }
            let up = await P1bWaitFor(timeout: 5) { ProcessRegistry.maintenance.count == 1 && P1bReadPid(pidFile) != nil }
            check(up != nil, "resolver helper registered")
            ProcessRegistry.maintenance.terminateAll(grace: 1)
            var kind = "none"
            do { _ = try await resolveTask.value } catch ShellError.cancelled { kind = "cancelled" } catch { kind = "other:\(error)" }
            checkEqual(kind, "cancelled")

            try? FileManager.default.removeItem(atPath: pidFile)
            let result = P1bBox<String>("pending")
            _ = ChannelResolverService.fetchVideoURLs(
                ytDlpPath: fakeYtDlp, channelURL: "https://www.youtube.com/@P1bTestChan",
                onProgress: { _ in },
                onCompletion: { res in
                    switch res {
                    case .success: result.value = "success"
                    case .failure(let e):
                        if case ShellError.cancelled = e { result.value = "cancelled" } else { result.value = "failure:\(e)" }
                    }
                })
            let up2 = await P1bWaitFor(timeout: 5) { ProcessRegistry.maintenance.count == 1 && P1bReadPid(pidFile) != nil }
            check(up2 != nil, "streaming lister registered")
            ProcessRegistry.maintenance.terminateAll(grace: 1)
            // 20 s, not 5: the completion can arrive only at ShellRunner.stream's 15 s
            // missed-EOF safety net when the box is loaded (swift-corelibs, DS-3).
            let done = await P1bWaitFor(timeout: 20) { result.value != "pending" }
            check(done != nil, "completion fired")
            checkEqual(result.value, "cancelled")

            // A genuine failure (not stopped by the gate) is still a failure.
            let result2 = P1bBox<String>("pending")
            let failing = P1bScript(fakeBin, "yt-dlp-fails", "exit 3")
            _ = ChannelResolverService.fetchVideoURLs(
                ytDlpPath: failing, channelURL: "https://www.youtube.com/@P1bTestChan",
                onProgress: { _ in },
                onCompletion: { res in
                    if case .failure(let e) = res, case ChannelResolverError.fetchFailed(3) = e { result2.value = "fetchFailed" }
                    else { result2.value = "other" }
                })
            _ = await P1bWaitFor(timeout: 20) { result2.value != "pending" }   // same safety net as above
            checkEqual(result2.value, "fetchFailed", "a real failure keeps its own error")
        }
    }
    ShellRunner.clearBinaryCache()

    suite("P1b resolver arguments no longer pass --ignore-config (UP-1)")
    for build in [
        { try ChannelResolverService.resolveArguments(youtubeURL: "https://www.youtube.com/@abc") },
        { try ChannelResolverService.videoURLsArguments(channelURL: "https://www.youtube.com/@abc", cap: 200) },
        { try ChannelResolverService.channelIdArguments(videoURL: "https://www.youtube.com/watch?v=dQw4w9WgXcQ") },
    ] {
        let args = (try? build()) ?? []
        check(!args.isEmpty && !args.contains("--ignore-config"), "\(args)")
        check(args.count >= 2 && args[args.count - 2] == "--" && args.last?.hasPrefix("https://") == true, "`--` kept before the URL")
    }

    // ===== (c) AC-1 kill budget ==========================================================
    suite("P1b AC-1: 4 roots x 3 descendants die with ONE snapshot and a short main-thread call")
    do {
        let reg = ProcessRegistry()
        var roots: [Process] = []
        for _ in 0..<4 {
            if let p = P1bSpawn("sleep 30 & sleep 30 & sleep 30 & wait") { reg.register(p); roots.append(p) }
        }
        checkEqual(roots.count, 4)
        func allKids() -> [pid_t] { roots.flatMap { ShellRunner.descendants(of: $0.processIdentifier) } }
        _ = await P1bWaitFor(timeout: 5) { allKids().count >= 12 }
        let kids = allKids()
        checkEqual(kids.count, 12, "three sleeps under each of four shells")

        let before = ShellRunner.processTableSnapshotCount
        let t0 = DispatchTime.now()
        let signalled = reg.terminateAll(grace: 1)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000
        let snapshots = ShellRunner.processTableSnapshotCount - before
        print("    terminateAll(4 roots, 12 descendants): \(Int(ms.rounded())) ms, \(snapshots) snapshot(s)")
        checkEqual(snapshots, 1, "one process-table snapshot for all roots")
        check(ms < 250, "main-thread time well under the 300 ms budget (took \(ms) ms)")
        checkEqual(signalled, 16, "4 roots + 12 descendants signalled")
        let dead = await P1bWaitFor(timeout: 0.5) {
            !roots.contains(where: { P1bAlive($0.processIdentifier) }) && !kids.contains(where: { P1bAlive($0) })
        }
        check(dead != nil, "whole forest dead within 500 ms")
        check(reg.consumeTerminationFlag(for: roots[0]), "roots are remembered as stopped by the registry")
    }

    suite("P1b AC-1: several registries (several active items) share one snapshot")
    do {
        let a = ProcessRegistry(), b = ProcessRegistry()
        var all: [Process] = []
        for reg in [a, b, a] {
            if let p = P1bSpawn("sleep 30 & sleep 30 & wait") { reg.register(p); all.append(p) }
        }
        _ = await P1bWaitFor(timeout: 5) { all.allSatisfy { ShellRunner.descendants(of: $0.processIdentifier).count >= 2 } }
        let kids = all.flatMap { ShellRunner.descendants(of: $0.processIdentifier) }
        let before = ShellRunner.processTableSnapshotCount
        let n = ProcessRegistry.terminateAll([a, b], grace: 1)
        checkEqual(ShellRunner.processTableSnapshotCount - before, 1, "one snapshot for both registries")
        checkEqual(n, 9, "3 roots + 6 descendants")
        let dead = await P1bWaitFor(timeout: 0.5) {
            !all.contains(where: { P1bAlive($0.processIdentifier) }) && !kids.contains(where: { P1bAlive($0) })
        }
        check(dead != nil)
        // Nothing running: no snapshot at all.
        let before2 = ShellRunner.processTableSnapshotCount
        checkEqual(ProcessRegistry.terminateAll([a, b]), 0)
        checkEqual(ShellRunner.processTableSnapshotCount - before2, 0, "empty registries cost no ps run")
    }

    suite("P1b AC-1: terminateAllAndWait also takes one snapshot (single and multi registry)")
    do {
        let reg = ProcessRegistry()
        var roots: [Process] = []
        for _ in 0..<3 { if let p = P1bSpawn("sleep 30 & wait") { reg.register(p); roots.append(p) } }
        _ = await P1bWaitFor(timeout: 5) { roots.allSatisfy { !ShellRunner.descendants(of: $0.processIdentifier).isEmpty } }
        let kids = roots.flatMap { ShellRunner.descendants(of: $0.processIdentifier) }
        let before = ShellRunner.processTableSnapshotCount
        let n = reg.terminateAllAndWait(timeout: 1)
        checkEqual(ShellRunner.processTableSnapshotCount - before, 1)
        checkEqual(n, 6)
        check(!roots.contains(where: { P1bAlive($0.processIdentifier) }), "roots dead on return")
        check(!kids.contains(where: { P1bAlive($0) }), "descendants dead on return")

        let a = ProcessRegistry(), b = ProcessRegistry()
        var more: [Process] = []
        for r in [a, b] { if let p = P1bSpawn("sleep 30 & wait") { r.register(p); more.append(p) } }
        _ = await P1bWaitFor(timeout: 5) { more.allSatisfy { !ShellRunner.descendants(of: $0.processIdentifier).isEmpty } }
        let moreKids = more.flatMap { ShellRunner.descendants(of: $0.processIdentifier) }
        let before2 = ShellRunner.processTableSnapshotCount
        let n2 = ProcessRegistry.terminateAllAndWait([a, b], timeout: 1)
        checkEqual(ShellRunner.processTableSnapshotCount - before2, 1, "one snapshot for both registries")
        checkEqual(n2, 4)
        check(!more.contains(where: { P1bAlive($0.processIdentifier) }) && !moreKids.contains(where: { P1bAlive($0) }), "all dead on return")
    }

    suite("P1b AC-1: a TERM-ignoring forest still dies via the single SIGKILL pass")
    do {
        let reg = ProcessRegistry()
        var roots: [Process] = []
        for _ in 0..<2 {
            if let p = P1bSpawn("trap '' TERM; while true; do sleep 1; done") { reg.register(p); roots.append(p) }
        }
        _ = await P1bWaitFor(timeout: 5) { roots.allSatisfy { !ShellRunner.descendants(of: $0.processIdentifier).isEmpty } }
        let kids = roots.flatMap { ShellRunner.descendants(of: $0.processIdentifier) }
        let t0 = Date()
        reg.terminateAll(grace: 1)
        let dead = await P1bWaitFor(timeout: 2.5) {
            !roots.contains(where: { P1bAlive($0.processIdentifier) }) && !kids.contains(where: { P1bAlive($0) })
        }
        check(dead != nil, "dead after KILL escalation (\(Date().timeIntervalSince(t0)) s)")
    }

    suite("P1b captureDirect: no shell, hard timeout")
    do {
        checkEqual(ShellRunner.captureDirect("/bin/echo", arguments: ["hi there"]) ?? "", "hi there\n")
        check(ShellRunner.captureDirect("/nonexistent/binary", arguments: []) == nil)
        let t0 = Date()
        let out = ShellRunner.captureDirect("/bin/sleep", arguments: ["30"], timeout: 0.2)
        check(out == nil, "wedged child gives nil")
        check(Date().timeIntervalSince(t0) < 1.5, "returned within the cap (\(Date().timeIntervalSince(t0)) s)")
        // Locale-independent output requested.
        checkEqual((ShellRunner.captureDirect("/bin/sh", arguments: ["-c", "echo $LC_ALL"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines), "C")
    }

    // ===== (d) resolveBinary cache =======================================================
    suite("P1b resolveBinary: positive results cached per name, clearBinaryCache(), stale entries dropped")
    do {
        ShellRunner.clearBinaryCache()
        let name = "lt-p1b-no-such-tool-\(UUID().uuidString.prefix(8))"
        let missing = await ShellRunner.resolveBinary(name, fallbacks: [])
        checkEqual(missing, name, "unresolved: the name itself, as before")
        let found = await ShellRunner.resolveBinary(name, fallbacks: ["/bin/sh"])
        checkEqual(found, "/bin/sh", "a negative result was NOT cached")
        let cached = await ShellRunner.resolveBinary(name, fallbacks: [])
        checkEqual(cached, "/bin/sh", "positive result served from the cache")
        ShellRunner.clearBinaryCache()
        let afterClear = await ShellRunner.resolveBinary(name, fallbacks: [])
        checkEqual(afterClear, name, "clearBinaryCache() forgets it")

        // A cached tool that was uninstalled is dropped, not returned.
        let tool = P1bScript(tmp, "lt-p1b-tool", "exit 0")
        let first = await ShellRunner.resolveBinary("lt-p1b-tool", fallbacks: [tool])
        checkEqual(first, tool)
        try? FileManager.default.removeItem(atPath: tool)
        let second = await ShellRunner.resolveBinary("lt-p1b-tool", fallbacks: [])
        checkEqual(second, "lt-p1b-tool", "stale cache entry dropped")
        ShellRunner.clearBinaryCache()
    }

    // ===== LC-11: maintenance pids are recorded so the launch reaper can find them ======
    suite("P1b registry tracking: running pids are recorded and removed on exit")
    do {
        let store = ActiveProcessStore(fileURL: tmp.appendingPathComponent("tracked.json"))
        let r = ProcessRegistry(tracking: store)
        let task = Task { () -> String in try await ShellRunner.run("/bin/sleep", args: ["30"], timeout: 60, registry: r) }
        let up = await P1bWaitFor(timeout: 3) { r.count == 1 && store.all().count == 1 }
        check(up != nil, "recorded while running")
        let pid = r.pids.first ?? 0
        checkEqual(store.all().first?.pid ?? -1, pid)
        checkEqual(store.all().first?.executable ?? "", "sleep")
        r.terminateAll(grace: 1)
        _ = try? await task.value
        let gone = await P1bWaitFor(timeout: 3) { store.all().isEmpty }
        check(gone != nil, "record removed after exit")
    }

    // ===== (e) ProcessReaper =============================================================
    let tmpRoot = tmp.appendingPathComponent("Library", isDirectory: true)
    try? FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)

    suite("P1b reaper: -ww keeps a long command line intact (LC-7a)")
    do {
        let fakeFfmpeg = tmp.appendingPathComponent("ffmpeg").path
        try? FileManager.default.removeItem(atPath: fakeFfmpeg)
        try? FileManager.default.createSymbolicLink(atPath: fakeFfmpeg, withDestinationPath: "/bin/sh")
        let longTail = String(repeating: "x", count: 400) + "/END-OF-COMMAND"
        let victim = Process()
        victim.executableURL = URL(fileURLWithPath: fakeFfmpeg)
        victim.arguments = ["-c", "sleep 60; : \(longTail)"]
        victim.standardInput = FileHandle.nullDevice
        victim.standardOutput = FileHandle.nullDevice
        victim.standardError = FileHandle.nullDevice
        if (try? ShellRunner.launch(victim)) != nil {
            let pid = victim.processIdentifier
            await P1bSleepMs(100)
            let info = PsProcessInspector().inspect(pid: pid)
            check(info != nil, "ps lookup found it")
            check(info?.command.hasSuffix("END-OF-COMMAND") == true, "command not truncated: \(info?.command.suffix(40) ?? "")")
            checkEqual(info?.executableName ?? "", "ffmpeg")
            check(info?.alternateStartTime == nil, "no DST ambiguity right now")
            ShellRunner.terminateTree(pid: pid, grace: 1)
            _ = await P1bWaitFor(timeout: 3) { !P1bAlive(pid) }
        } else { check(false, "could not spawn the ffmpeg-named shell") }
        check(PsProcessInspector().inspect(pid: 0x7ffffff0) == nil, "unknown pid -> nil")
    }

    suite("P1b reaper: the repeated DST hour matches either reading (LC-7b)")
    do {
        let ny = P1bCalendar("America/New_York")
        let line = "Sun Nov  1  1:30:00 2026 /opt/homebrew/bin/yt-dlp -o /v/x.mp4"
        let first = P1bUTC(2026, 11, 1, 5, 30, 0)    // 01:30 EDT
        let second = P1bUTC(2026, 11, 1, 6, 30, 0)   // 01:30 EST, an hour later
        if let info = PsProcessInspector.parse(line: line, calendar: ny), let alt = info.alternateStartTime {
            checkEqual(Set([info.startTime, alt]), Set([first, second]), "both readings reported")
            for start in [first, second] {
                let rec = ActiveProcessRecord(pid: 500, startTime: start.addingTimeInterval(2), executable: "yt-dlp", outputPath: "x")
                check(OrphanDecision.shouldKill(record: rec, live: info), "a process started at \(start) is recognised")
            }
            let wrong = ActiveProcessRecord(pid: 500, startTime: P1bUTC(2026, 11, 1, 8, 30, 0), executable: "yt-dlp", outputPath: "x")
            check(!OrphanDecision.shouldKill(record: wrong, live: info), "two hours off is still a different process")
        } else {
            check(false, "ambiguous local time must carry an alternate reading")
        }
        // Unambiguous times carry none.
        let plain = PsProcessInspector.parse(line: "Thu Dec 18 10:20:30 2026 /bin/x", calendar: ny)
        check(plain != nil && plain?.alternateStartTime == nil)
        let spring = PsProcessInspector.parse(line: "Sun Mar  8  3:30:00 2026 /bin/x", calendar: ny)
        check(spring != nil && spring?.alternateStartTime == nil, "no repeat after spring forward")
        // The old matrix is unchanged when there is no alternate.
        let rec = ActiveProcessRecord(pid: 9, startTime: P1bUTC(2026, 12, 18, 10, 0, 0), executable: "ffmpeg", outputPath: "x")
        let l = LiveProcessInfo(startTime: P1bUTC(2026, 12, 18, 10, 0, 4), command: "/usr/bin/ffmpeg -i a")
        check(OrphanDecision.shouldKill(record: rec, live: l))
        let l2 = LiveProcessInfo(startTime: P1bUTC(2026, 12, 18, 11, 0, 0), command: "/usr/bin/ffmpeg -i a")
        check(!OrphanDecision.shouldKill(record: rec, live: l2), "an hour later without an alternate: recycled pid")
    }

    suite("P1b legacy orphan sweep: matcher (UP-7)")
    do {
        let root = "/Users/kid/Movies/LocalTube"
        func e(_ pid: pid_t, _ ppid: pid_t, _ cmd: String) -> ProcessListEntry { ProcessListEntry(pid: pid, ppid: ppid, command: cmd) }
        func m(_ entry: ProcessListEntry, roots: [String] = [root]) -> Bool {
            LegacyOrphanSweep.isLegacyOrphan(entry, libraryRoots: roots, ownPid: 4242)
        }
        let merge = "/opt/homebrew/bin/ffmpeg -y -loglevel repeat+info -i file:\(root)/Chan/abc.f137.mp4 -i file:\(root)/Chan/abc.f140.m4a -c copy file:\(root)/Chan/abc.temp.mp4"
        check(m(e(900, 1, merge)), "yt-dlp's merge ffmpeg, parent gone")
        check(!m(e(900, 777, merge)), "still has a live parent: not an orphan")
        check(m(e(901, 1, "/opt/homebrew/bin/yt-dlp -o \(root)/Chan/abc-1234abcd.mp4 -- https://www.youtube.com/watch?v=abc")), "orphan yt-dlp")
        check(m(e(902, 1, "/opt/homebrew/Cellar/python@3.12/3.12.7/bin/python3.12 /opt/homebrew/bin/yt-dlp -o \(root)/Chan/a.mp4 url")), "python running yt-dlp")
        check(!m(e(903, 1, "/usr/bin/python3 /Users/kid/script.py \(root)/Chan/a.mp4")), "python doing something else")
        check(!m(e(904, 1, "/opt/homebrew/bin/ffmpeg -i \(root)/Chan/a.mp4 -c:v libx264 /tmp/out.mkv")), "the user's own ffmpeg reading a library file")
        check(!m(e(905, 1, "/opt/homebrew/bin/ffprobe -v error \(root)/Chan/a.mp4.part")), "ffprobe is never matched")
        check(!m(e(906, 1, "/opt/homebrew/bin/yt-dlp -o /Users/kid/Downloads/a.mp4 url")), "outside every library root")
        check(!m(e(907, 1, "/opt/homebrew/bin/yt-dlp -o /Users/kid/Movies/LocalTubeBackup/a.mp4 url")), "root prefix must end at a path boundary")
        check(!m(e(1, 0, "/opt/homebrew/bin/yt-dlp \(root)/x")), "never pid 1")
        check(!m(e(4242, 1, "/opt/homebrew/bin/yt-dlp -o \(root)/x.mp4 url")), "never ourselves")
        check(!m(e(908, 1, merge), roots: []), "no roots, no kills")
        check(!m(e(908, 1, merge), roots: ["", "/"]), "empty or root-of-disk roots match nothing")
        check(m(e(909, 1, "/usr/local/bin/ffmpeg -i x.part -o \(root)/Chan/a.mp4"), roots: [root + "/"]), "trailing slash tolerated")
        check(m(e(910, 1, "/opt/homebrew/bin/ffmpeg -i x -c copy \(root)/My Chan/a.f399.mp4"), roots: [root]), "paths with spaces")
        let parsed = LegacyOrphanSweep.parse(psOutput: "  1     0 /sbin/launchd\n 900     1 \(merge)\nbad line\n 12 x y\n 13 1 \n")
        checkEqual(parsed.map { $0.pid }, [1, 900], "ps output parsed, junk skipped")
        checkEqual(parsed.last?.ppid ?? -1, 1)
        check(parsed.last?.command == merge)
    }

    suite("P1b legacy orphan sweep: end to end with a real process (UP-7)")
    do {
        let fakeFfmpeg = tmp.appendingPathComponent("ffmpeg").path   // symlink created above (/bin/sh)
        let part = tmpRoot.appendingPathComponent("Chan/abc-1234abcd.temp.mp4").path
        let victim = Process()
        victim.executableURL = URL(fileURLWithPath: fakeFfmpeg)
        victim.arguments = ["-c", "sleep 60; : file:\(part)"]
        victim.standardInput = FileHandle.nullDevice
        victim.standardOutput = FileHandle.nullDevice
        victim.standardError = FileHandle.nullDevice
        if (try? ShellRunner.launch(victim)) != nil {
            let pid = victim.processIdentifier
            await P1bSleepMs(150)
            // With the real parent (us) it is not an orphan: untouched.
            let none = ProcessReaper.sweepLegacyOrphans(libraryRoots: [tmpRoot.path])
            check(!none.contains(pid), "a process with a live parent is left alone")
            check(P1bAlive(pid))
            // Pretend we are launchd: it is stopped, whole tree.
            let kids = ShellRunner.descendants(of: pid)
            let killed = ProcessReaper.sweepLegacyOrphans(libraryRoots: [tmpRoot.path], orphanParents: [getpid()])
            check(killed.contains(pid), "swept: \(killed)")
            let dead = await P1bWaitFor(timeout: 3) { !P1bAlive(pid) && !kids.contains(where: { P1bAlive($0) }) }
            check(dead != nil, "tree dead")
            // Wrong root: not touched.
            if let v2 = P1bSpawn("sleep 60") {
                let other = ProcessReaper.sweepLegacyOrphans(libraryRoots: ["/nonexistent/root"], orphanParents: [getpid()])
                check(!other.contains(v2.processIdentifier))
                v2.terminate()
            }
        } else { check(false, "could not spawn the ffmpeg-named shell") }
        checkEqual(ProcessReaper.sweepLegacyOrphans(libraryRoots: []), [], "no roots: nothing to do")
    }

    // Leave nothing behind for the next suite.
    _ = ProcessRegistry.maintenance.terminateAll(grace: 0.1)
    await P1bSleepMs(50)
}
