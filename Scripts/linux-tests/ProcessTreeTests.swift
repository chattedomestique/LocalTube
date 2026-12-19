import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Real-process tests for ShellRunner tree control, ProcessRegistry and
// Task cancellation. Every spawned tree is killed (and its root awaited) by
// the test that created it. Grandchildren are reaped by init, not by us; the
// liveness helper treats zombies as dead.

private func spawnSh(_ script: String) -> Process? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", script]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try ShellRunner.launch(p) } catch { return nil }
    return p
}

private func sleepMs(_ ms: Int) async {
    try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
}

/// Polls `condition` every 10 ms; returns the elapsed seconds, or nil on timeout.
private func waitFor(timeout: TimeInterval, _ condition: () -> Bool) async -> TimeInterval? {
    let start = Date()
    while Date().timeIntervalSince(start) < timeout {
        if condition() { return Date().timeIntervalSince(start) }
        await sleepMs(10)
    }
    return condition() ? Date().timeIntervalSince(start) : nil
}

// Pid-based on purpose: Foundation reaps a killed child lazily, so Process.isRunning can
// lag behind the kernel; a zombie counts as dead for isProcessAlive.
private func treeAlive(root: Process, descendants: [pid_t]) -> Bool {
    ShellRunner.isProcessAlive(root.processIdentifier) || descendants.contains(where: { ShellRunner.isProcessAlive($0) })
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { lock.lock(); defer { lock.unlock() }; return v }
                   set { lock.lock(); v = newValue; lock.unlock() } }
}

func runProcessTreeTests() async {
    suite("ShellRunner process table parsing")
    let table = ShellRunner.parseProcessTable("  1     0\n  10   1\n 11  10\n  12 10 \nbogus line\n\n 13 11\n")
    checkEqual(ShellRunner.descendants(of: 10, in: table), [11, 12, 13], "BFS, parents before children")
    checkEqual(ShellRunner.descendants(of: 13, in: table), [], "leaf has none")
    checkEqual(ShellRunner.descendants(of: 99, in: table), [], "unknown pid")
    // A cycle in a bogus table must terminate.
    checkEqual(ShellRunner.descendants(of: 1, in: ShellRunner.parseProcessTable("1 2\n2 1\n")), [2])

    suite("descendants(of:) finds grandchildren (real ps)")
    if let tree = spawnSh("sleep 30 & (sleep 30 & wait) & wait") {
        var found: [pid_t] = []
        _ = await waitFor(timeout: 3) {
            found = ShellRunner.descendants(of: tree.processIdentifier)
            return found.count >= 3   // sleep, subshell, sleep
        }
        check(found.count >= 3, "expected >= 3 descendants, got \(found.count)")
        check(!found.contains(tree.processIdentifier), "root is not its own descendant")
        let elapsed = await waitFor(timeout: 3) { ShellRunner.terminateTree(tree); return !treeAlive(root: tree, descendants: found) }
        check(elapsed != nil, "grandchild tree died")
        let w1 = await waitFor(timeout: 2) { !ShellRunner.isProcessAlive(tree.processIdentifier) }
        check(w1 != nil, "root reaped")
    } else {
        check(false, "could not spawn /bin/sh")
    }

    suite("terminateTree kills the whole tree within 500 ms")
    if let tree = spawnSh("sleep 30 & sleep 30 & wait") {
        var kids: [pid_t] = []
        _ = await waitFor(timeout: 3) {
            kids = ShellRunner.descendants(of: tree.processIdentifier)
            return kids.count >= 2
        }
        checkEqual(kids.count, 2, "two sleeps under sh")
        let t0 = Date()
        ShellRunner.terminateTree(tree)
        let dead = await waitFor(timeout: 0.5) { !treeAlive(root: tree, descendants: kids) }
        check(dead != nil, "tree dead <= 500 ms (took \(Date().timeIntervalSince(t0))s)")
        check(!kids.contains(where: { ShellRunner.isProcessAlive($0) }), "no grandchild survived")
    } else {
        check(false, "could not spawn /bin/sh")
    }

    suite("terminateTree on a finished process is a no-op")
    if let done = spawnSh("exit 0") {
        _ = await waitFor(timeout: 3) { !ShellRunner.isProcessAlive(done.processIdentifier) }
        ShellRunner.terminateTree(done)   // must not trap on a dead Process
        check(true)
    }

    suite("TERM-ignoring tree dies via SIGKILL escalation <= 2.5 s")
    if let stubborn = spawnSh("trap '' TERM; while true; do sleep 1; done") {
        var kids: [pid_t] = []
        _ = await waitFor(timeout: 3) {
            kids = ShellRunner.descendants(of: stubborn.processIdentifier)
            return !kids.isEmpty
        }
        let t0 = Date()
        ShellRunner.terminateTree(stubborn, grace: 2)
        await sleepMs(500)
        check(ShellRunner.isProcessAlive(stubborn.processIdentifier), "still alive 0.5 s after SIGTERM (it ignores TERM)")
        let dead = await waitFor(timeout: 2.0) { !treeAlive(root: stubborn, descendants: kids) }
        let took = Date().timeIntervalSince(t0)
        check(dead != nil && took <= 2.5, "dead after KILL escalation (took \(took)s)")
    } else {
        check(false, "could not spawn /bin/sh")
    }

    suite("ProcessRegistry basics")
    let reg = ProcessRegistry()
    check(reg.isEmpty); checkEqual(reg.count, 0)
    if let p = spawnSh("sleep 30") {
        reg.register(p)
        reg.register(p)   // idempotent
        checkEqual(reg.count, 1)
        check(!reg.isEmpty)
        checkEqual(reg.pids, [p.processIdentifier])
        let signalled = reg.terminateAll(grace: 1)
        check(signalled >= 1, "terminateAll reports signalled pids")
        let w2 = await waitFor(timeout: 2) { !ShellRunner.isProcessAlive(p.processIdentifier) }
        check(w2 != nil, "registered process killed")
        reg.remove(p)
        check(reg.isEmpty)
    }
    checkEqual(reg.terminateAll(), 0, "empty registry")
    checkEqual(reg.terminateAllAndWait(timeout: 0.1), 0, "empty registry (sync)")

    suite("registry empties after stream() completion")
    do {
        let r = ProcessRegistry()
        let lines = Box<[String]>([])
        let code = Box<Int32?>(nil)
        ShellRunner.stream("/bin/sh", args: ["-c", "echo one; echo two 1>&2; sleep 0.3"], registry: r,
                           onLine: { lines.value.append($0) },
                           onCompletion: { code.value = $0 })
        let w3 = await waitFor(timeout: 5) { code.value != nil }
        check(w3 != nil, "completion fired")
        checkEqual(code.value ?? 99, 0)
        check(Set(lines.value) == ["one", "two"], "lines delivered: \(lines.value)")
        check(r.isEmpty, "registry empty after completion")
    }

    suite("registry is cleaned after launch failure")
    do {
        let r = ProcessRegistry()
        let code = Box<Int32?>(nil)
        ShellRunner.stream("/nonexistent/binary", args: [], registry: r,
                           onLine: { _ in }, onCompletion: { code.value = $0 })
        let w4 = await waitFor(timeout: 2) { code.value != nil }
        check(w4 != nil)
        checkEqual(code.value ?? 99, ShellRunner.launchFailedExitCode)
        check(r.isEmpty)
        var threw = false
        do { _ = try await ShellRunner.run("/nonexistent/binary", args: [], registry: r) } catch { threw = true }
        check(threw && r.isEmpty, "run() launch failure leaves registry empty")
    }

    suite("stream() child is killable through the registry")
    do {
        let r = ProcessRegistry()
        let code = Box<Int32?>(nil)
        ShellRunner.stream("/bin/sh", args: ["-c", "sleep 30 & sleep 30 & wait"], registry: r,
                           onLine: { _ in }, onCompletion: { code.value = $0 })
        let w5 = await waitFor(timeout: 3) { r.count == 1 }
        check(w5 != nil, "registered after launch")
        let rootPid = r.pids.first ?? 0
        _ = await waitFor(timeout: 3) { ShellRunner.descendants(of: rootPid).count >= 2 }
        let kids = ShellRunner.descendants(of: rootPid)
        r.terminateAll(grace: 1)
        let done = await waitFor(timeout: 1) { code.value != nil }
        check(done != nil, "completion fired after registry kill")
        check((code.value ?? 0) != 0, "killed process reports a non-zero exit")
        check(r.isEmpty, "registry empty after kill")
        check(!kids.contains(where: { ShellRunner.isProcessAlive($0) }), "helper children died too")
    }

    suite("terminateAllAndWait blocks until dead, escalates to SIGKILL")
    do {
        let r = ProcessRegistry()
        let code = Box<Int32?>(nil)
        ShellRunner.stream("/bin/sh", args: ["-c", "trap '' TERM; while true; do sleep 1; done"], registry: r,
                           onLine: { _ in }, onCompletion: { code.value = $0 })
        let w6 = await waitFor(timeout: 3) { r.count == 1 }
        check(w6 != nil)
        let rootPid = r.pids.first ?? 0
        _ = await waitFor(timeout: 3) { !ShellRunner.descendants(of: rootPid).isEmpty }
        let kids = ShellRunner.descendants(of: rootPid)
        let t0 = Date()
        let n = r.terminateAllAndWait(timeout: 0.5)
        let took = Date().timeIntervalSince(t0)
        check(n >= 1, "reports signalled pids")
        check(took < 1.5, "returns within timeout + settle (took \(took)s)")
        check(!ShellRunner.isProcessAlive(rootPid), "root dead on return")
        check(!kids.contains(where: { ShellRunner.isProcessAlive($0) }), "descendants dead on return")
    }

    suite("run() basics preserved")
    do {
        let out = try? await ShellRunner.run("/bin/sh", args: ["-c", "sleep 0.2; echo hello"])
        checkEqual(out ?? "", "hello")
        var code: Int32 = 0
        do { _ = try await ShellRunner.run("/bin/sh", args: ["-c", "echo boom 1>&2; sleep 0.2; exit 3"]) }
        catch ShellError.nonZeroExit(let c, let msg) { code = c; check(msg.contains("boom")) }
        catch { check(false, "unexpected \(error)") }
        checkEqual(code, 3)
        // stdin is /dev/null, so `cat` returns immediately instead of hanging on the app's stdin.
        let cat = try? await ShellRunner.run("/bin/cat", args: [], timeout: 5)
        checkEqual(cat ?? "x", "", "child stdin is /dev/null")
        var timedOut = false
        do { _ = try await ShellRunner.run("/bin/sleep", args: ["30"], timeout: 0.3) }
        catch ShellError.timedOut { timedOut = true } catch {}
        check(timedOut, "timeout still reported as timedOut")
        // Big output does not deadlock (H1).
        let big = try? await ShellRunner.run("/bin/sh", args: ["-c", "head -c 300000 /dev/zero | tr '\\0' 'a'; sleep 0.2"], timeout: 10)
        checkEqual(big?.count ?? 0, 300_000)
    }

    suite("run() cancels on Task cancellation within ~1 s")
    do {
        let r = ProcessRegistry()
        let started = Date()
        let task = Task { () -> String in
            try await ShellRunner.run("/bin/sh", args: ["-c", "sleep 30 & sleep 30 & wait"], timeout: 60, registry: r)
        }
        let w7 = await waitFor(timeout: 3) { r.count == 1 }
        check(w7 != nil, "run() registered its process")
        let rootPid = r.pids.first ?? 0
        _ = await waitFor(timeout: 3) { ShellRunner.descendants(of: rootPid).count >= 2 }
        let kids = ShellRunner.descendants(of: rootPid)
        let cancelAt = Date()
        task.cancel()
        var cancelledOK = false
        do { _ = try await task.value } catch is CancellationError { cancelledOK = true }
        catch ShellError.cancelled { cancelledOK = true } catch { check(false, "unexpected error \(error)") }
        let latency = Date().timeIntervalSince(cancelAt)
        check(cancelledOK, "threw CancellationError/ShellError.cancelled")
        check(latency < 1.0, "returned \(latency)s after cancel")
        check(r.isEmpty, "registry empty after cancellation")
        check(!ShellRunner.isProcessAlive(rootPid), "root dead")
        check(!kids.contains(where: { ShellRunner.isProcessAlive($0) }), "whole tree dead")
        check(Date().timeIntervalSince(started) < 5)
    }

    suite("run() on an already-cancelled task never launches")
    do {
        let marker = NSTemporaryDirectory() + "lt-cancel-\(UUID().uuidString)"
        let task = Task { () -> String in
            while !Task.isCancelled { try await Task.sleep(nanoseconds: 5_000_000) }
            return try await ShellRunner.run("/bin/sh", args: ["-c", "touch '\(marker)'"])
        }
        task.cancel()
        var threw = false
        do { _ = try await task.value } catch { threw = true }
        check(threw, "cancelled run() throws")
        await sleepMs(100)
        check(!FileManager.default.fileExists(atPath: marker), "process was never started")
        try? FileManager.default.removeItem(atPath: marker)
    }

    suite("run() killed from outside throws .cancelled, not nonZeroExit")
    do {
        let r = ProcessRegistry()
        let task = Task { () -> String in
            try await ShellRunner.run("/bin/sleep", args: ["30"], timeout: 60, registry: r)
        }
        let w8 = await waitFor(timeout: 3) { r.count == 1 }
        check(w8 != nil)
        r.terminateAll(grace: 1)
        var kind = "none"
        do { _ = try await task.value }
        catch ShellError.cancelled { kind = "cancelled" }
        catch ShellError.nonZeroExit { kind = "nonZeroExit" }
        catch { kind = "other:\(error)" }
        checkEqual(kind, "cancelled")
        check(r.isEmpty)
    }

    suite("forceTerminate remains a working wrapper")
    if let p = spawnSh("sleep 30 & wait") {
        _ = await waitFor(timeout: 3) { !ShellRunner.descendants(of: p.processIdentifier).isEmpty }
        let kids = ShellRunner.descendants(of: p.processIdentifier)
        ShellRunner.forceTerminate(p)
        let w9 = await waitFor(timeout: 1) { !treeAlive(root: p, descendants: kids) }
        check(w9 != nil)
    }

    suite("background: true does not break launching")
    do {
        let out = try? await ShellRunner.run("/bin/sh", args: ["-c", "sleep 0.2; echo bg"], background: true)
        checkEqual(out ?? "", "bg")
    }
}
