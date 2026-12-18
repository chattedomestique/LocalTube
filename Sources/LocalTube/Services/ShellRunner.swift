import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// MARK: - Shell Error

enum ShellError: Error, LocalizedError {
    case launchFailed(String)
    case nonZeroExit(Int32, String)
    case timedOut(Int)
    case stalled(Int)
    /// The process was stopped on purpose (task cancelled, registry
    /// `terminateAll`, pause) before it could finish. Distinct from
    /// `nonZeroExit` so callers never report a deliberate stop as a failure.
    case cancelled

    var errorDescription: String? {
        switch self {
        case .launchFailed(let msg):          return "Failed to launch process: \(msg)"
        case .nonZeroExit(let code, let out): return "Process exited \(code): \(out)"
        case .timedOut(let secs):             return "Process timed out after \(secs)s"
        case .stalled(let secs):              return "Process produced no output for \(secs)s and was stopped"
        case .cancelled:                      return "Process was stopped before it finished"
        }
    }
}

// MARK: - Shell Runner
//
// Two entry points:
//   • run(...)    — collect all output, return stdout on exit 0.
//   • stream(...) — deliver output line by line as it arrives.
//
// Both drain stdout and stderr *while the process runs*. The previous
// implementation of run() only read the pipes from the termination
// handler, which deadlocks as soon as a child writes more than the pipe
// buffer (~64 KB): the child blocks on write, never exits, the handler
// never fires. A yt-dlp --flat-playlist listing of a channel with a few
// hundred videos crosses that line easily, so large channel syncs "timed
// out" for no visible reason.
//
// Both also guarantee the process is actually killed on timeout/stall
// instead of being left running in the background.
//
// Process control (PLAN_2026-12 D2/D3):
//   • Stopping always means "terminate the whole process TREE" — yt-dlp
//     spawns ffmpeg for merges and is sometimes a PyInstaller parent+child
//     pair. `terminateTree` takes ONE `ps -A -o pid=,ppid=` snapshot BEFORE
//     any signal (children reparent to PID 1 once their parent dies),
//     SIGTERMs descendants deepest-first, then the root, then SIGKILLs the
//     stragglers after a grace period. `ps` rather than libproc so the same
//     code runs (and is tested) on Linux and macOS.
//   • SIGSTOP/SIGCONT "pause" was rejected on purpose (D2): yt-dlp has no
//     SIGTERM handler and a stopped process cannot act on a pending SIGTERM,
//     so a quit while stopped leaves orphans; the stopped sockets die
//     server-side and signed media URLs expire; the 10-minute inactivity
//     watchdog would kill a stopped child anyway. Pause = kill the tree, keep
//     the `.part`, respawn later.
//   • `ProcessRegistry` lets an owner (a download item) stop everything it
//     spawned — helper processes included — with one call, also at app quit.

enum ShellRunner {

    /// Exit code reported to `stream`'s completion handler when the
    /// process could not be launched at all.
    static let launchFailedExitCode: Int32 = -1
    /// Exit code reported when the inactivity watchdog stopped the process.
    static let stalledExitCode: Int32 = -2

    /// Runs a command to completion and returns its trimmed stdout.
    /// Throws on launch failure, non-zero exit, or timeout (the whole process
    /// tree is terminated — SIGTERM, then SIGKILL after a grace period).
    /// Honours Task cancellation (the tree is killed and `CancellationError`
    /// is thrown). A process stopped from outside (registry `terminateAll`)
    /// throws `ShellError.cancelled`, never a bogus `nonZeroExit`.
    ///
    /// - Parameters:
    ///   - registry: if set, the process is registered right after launch
    ///     and removed on every completion path, so the owner can kill it.
    ///   - background: run at `.background` quality of service (helpers that
    ///     must not compete with playback).
    static func run(
        _ launchPath: String,
        args: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval = 120,
        registry: ProcessRegistry? = nil,
        background: Bool = false
    ) async throws -> String {
        guard FileManager.default.isExecutableFile(atPath: launchPath) else {
            throw ShellError.launchFailed("Binary not found or not executable: \(launchPath)")
        }

        let process = makeProcess(launchPath, args: args, environment: environment, background: background)
        let collector = OutputCollector()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let timedOut = AtomicFlag()
        let cancelled = AtomicFlag()
        // Backstop for every exit path (launch failure, timeout, cancel); the
        // termination handler removes the process as soon as it exits.
        defer { registry?.remove(process) }

        let status: Int32 = try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Int32.self) { group in
                group.addTask {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int32, Error>) in
                        // Resume only once the process has exited AND both
                        // pipes hit EOF, so no trailing output is lost and no
                        // chunk can be appended out of order.
                        let exitStatus = AtomicValue<Int32>(0)
                        let gate = CompletionGate(count: 3) {
                            cont.resume(returning: exitStatus.get())
                        }
                        stdout.fileHandleForReading.readabilityHandler = { handle in
                            let data = handle.availableData
                            if data.isEmpty {
                                handle.readabilityHandler = nil
                                gate.signal()
                            } else {
                                collector.appendStdout(data)
                            }
                        }
                        stderr.fileHandleForReading.readabilityHandler = { handle in
                            let data = handle.availableData
                            if data.isEmpty {
                                handle.readabilityHandler = nil
                                gate.signal()
                            } else {
                                collector.appendStderr(data)
                            }
                        }
                        process.terminationHandler = { p in
                            registry?.remove(p)
                            exitStatus.set(p.terminationStatus)
                            gate.signal()
                            // If a grandchild (ffmpeg spawned by yt-dlp) inherited
                            // the pipes and is still running, EOF may lag behind
                            // the exit. Don't wait on it forever.
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) {
                                stdout.fileHandleForReading.readabilityHandler = nil
                                stderr.fileHandleForReading.readabilityHandler = nil
                                gate.force()
                            }
                        }

                        // Cancelled before launch: never start the process.
                        if cancelled.isSet || Task.isCancelled {
                            stdout.fileHandleForReading.readabilityHandler = nil
                            stderr.fileHandleForReading.readabilityHandler = nil
                            gate.cancel()
                            cont.resume(throwing: CancellationError())
                            return
                        }
                        do {
                            try launch(process)
                        } catch {
                            stdout.fileHandleForReading.readabilityHandler = nil
                            stderr.fileHandleForReading.readabilityHandler = nil
                            gate.cancel()
                            cont.resume(throwing: ShellError.launchFailed(error.localizedDescription))
                            return
                        }
                        registry?.register(process)
                        // Exited before we registered it: the termination handler
                        // already ran its remove(), so drop the stale entry.
                        if !process.isRunning { registry?.remove(process) }
                        // Cancel arrived between the check above and run():
                        // onCancel saw a process that was not running yet.
                        if cancelled.isSet { ShellRunner.terminateTree(process) }
                    }
                }

                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    timedOut.set()
                    ShellRunner.terminateTree(process)
                    throw ShellError.timedOut(Int(timeout))
                }

                let first = try await group.next()!
                group.cancelAll()
                return first
            }
        } onCancel: {
            cancelled.set()
            ShellRunner.terminateTree(process)
        }

        if timedOut.isSet {
            throw ShellError.timedOut(Int(timeout))
        }
        if cancelled.isSet {
            throw CancellationError()
        }

        let outStr = String(decoding: collector.stdout, as: UTF8.self)
        let errStr = String(decoding: collector.stderr, as: UTF8.self)
        if status == 0 {
            return outStr.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Killed by TERM/INT/KILL (registry.terminateAll, pause, quit): that is
        // a deliberate stop, not a failure of the command.
        if process.terminationReason == .uncaughtSignal,
           [SIGTERM, SIGINT, SIGKILL].contains(status) {
            throw ShellError.cancelled
        }
        let combined = (outStr + errStr).trimmingCharacters(in: .whitespacesAndNewlines)
        throw ShellError.nonZeroExit(status, combined)
    }

    /// Runs a command, streaming each line of stdout/stderr to `onLine`.
    /// Returns the Process for cancellation.
    ///
    /// `inactivityTimeout`: if the process emits nothing for this long it
    /// is terminated and `onCompletion` receives `stalledExitCode`. If the
    /// binary can't be launched, `onCompletion` receives
    /// `launchFailedExitCode` (previously the completion never fired and
    /// callers awaiting it hung forever).
    ///
    /// `registry` / `background`: see `run`. The process is registered right
    /// after launch and removed the moment it exits (also on watchdog stall).
    @discardableResult
    static func stream(
        _ launchPath: String,
        args: [String],
        environment: [String: String]? = nil,
        inactivityTimeout: TimeInterval? = nil,
        registry: ProcessRegistry? = nil,
        background: Bool = false,
        onLine: @escaping @Sendable (String) -> Void,
        onCompletion: @escaping @Sendable (Int32) -> Void
    ) -> Process {
        let process = makeProcess(launchPath, args: args, environment: environment, background: background)
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let lines = LineBuffer(onLine: onLine)
        let exitStatus = AtomicValue<Int32>(0)
        let stalled = AtomicFlag()
        let watchdog = AtomicValue<Task<Void, Never>?>(nil)

        let gate = CompletionGate(count: 3) {
            watchdog.get()?.cancel()
            lines.flush()
            onCompletion(stalled.isSet ? stalledExitCode : exitStatus.get())
        }

        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                gate.signal()
            } else {
                lines.append(data)
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                gate.signal()
            } else {
                lines.append(data)
            }
        }
        process.terminationHandler = { p in
            registry?.remove(p)
            exitStatus.set(p.terminationStatus)
            gate.signal()
            // Same grandchild safety net as run(): a lingering ffmpeg must
            // not keep the completion handler from ever firing.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) {
                stdout.fileHandleForReading.readabilityHandler = nil
                stderr.fileHandleForReading.readabilityHandler = nil
                gate.force()
            }
        }

        guard !launchPath.isEmpty, FileManager.default.isExecutableFile(atPath: launchPath) else {
            AppLogger.error("ShellRunner.stream: binary not found or not executable: \(launchPath)")
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            gate.cancel()
            onCompletion(launchFailedExitCode)
            return process
        }

        do {
            try launch(process)
        } catch {
            AppLogger.error("ShellRunner.stream: launch failed for \(launchPath): \(error.localizedDescription)")
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            gate.cancel()
            onCompletion(launchFailedExitCode)
            return process
        }
        registry?.register(process)
        // Already exited: the termination handler's remove() ran before we registered.
        if !process.isRunning { registry?.remove(process) }

        if let inactivityTimeout, inactivityTimeout > 0 {
            let interval = max(1, min(30, inactivityTimeout / 2))
            let task = Task.detached {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                    if Task.isCancelled || !process.isRunning { return }
                    if Date().timeIntervalSince(lines.lastActivity) > inactivityTimeout {
                        AppLogger.error("ShellRunner.stream: no output for \(Int(inactivityTimeout))s — terminating \(launchPath)")
                        stalled.set()
                        ShellRunner.terminateTree(process)
                        return
                    }
                }
            }
            watchdog.set(task)
        }

        return process
    }

    // MARK: - Process tree control

    /// Kills `root` and every process descended from it. Non-blocking:
    /// SIGTERMs happen before this returns, the SIGKILL pass for survivors
    /// runs `grace` seconds later on a background queue.
    ///
    /// Order matters: the descendant snapshot is taken BEFORE any signal
    /// (once the parent dies its children reparent to PID 1 and can no longer
    /// be found), descendants are signalled deepest-first, then the root.
    static func terminateTree(_ root: Process, grace: TimeInterval = 2) {
        guard root.isRunning else { return }
        let pid = root.processIdentifier
        let tree = descendants(of: pid)
        for child in tree.reversed() { kill(child, SIGTERM) }
        root.terminate()
        scheduleKill(survivorsOf: tree, root: pid, rootIsRunning: { root.isRunning && isProcessAlive(pid) }, after: grace)
    }

    /// Same as `terminateTree(_:)` for a pid we do not own a `Process` for
    /// (orphans found by the launch reaper). Non-blocking.
    static func terminateTree(pid: pid_t, grace: TimeInterval = 2) {
        guard pid > 1, isProcessAlive(pid) else { return }
        let tree = descendants(of: pid)
        for child in tree.reversed() { kill(child, SIGTERM) }
        kill(pid, SIGTERM)
        scheduleKill(survivorsOf: tree, root: pid, rootIsRunning: { isProcessAlive(pid) }, after: grace)
    }

    /// Synchronous variant for launch/quit: SIGTERM the tree, wait up to
    /// `timeout` for every pid to disappear, SIGKILL whatever is left, then
    /// give the kernel a moment to finish. Returns the number of pids signalled.
    @discardableResult
    static func terminateTreeAndWait(pid: pid_t, timeout: TimeInterval = 2) -> Int {
        guard pid > 1, isProcessAlive(pid) else { return 0 }
        let all = descendants(of: pid) + [pid]
        for p in all.reversed() { kill(p, SIGTERM) }
        waitUntilDead(all, timeout: timeout)
        killSurvivors(all)
        waitUntilDead(all, timeout: 0.3)
        return all.count
    }

    /// All transitive children of `pid`, parents before their children
    /// (breadth-first); reverse it for deepest-first signalling. Empty when
    /// the process has no children or `ps` is unavailable.
    ///
    /// One `ps -A -o pid=,ppid=` snapshot parsed in memory: portable (macOS
    /// and Linux), no libproc, and unit-testable with real process trees.
    static func descendants(of pid: pid_t) -> [pid_t] {
        guard let table = processTableSnapshot() else { return [] }
        return descendants(of: pid, in: table)
    }

    /// Pure tree walk over a parent → children table (cycle-safe).
    static func descendants(of root: pid_t, in childrenByParent: [pid_t: [pid_t]]) -> [pid_t] {
        var result: [pid_t] = []
        var seen: Set<pid_t> = [root]
        var frontier: [pid_t] = [root]
        while !frontier.isEmpty {
            var next: [pid_t] = []
            for parent in frontier {
                for child in (childrenByParent[parent] ?? []).sorted() where !seen.contains(child) {
                    seen.insert(child)
                    result.append(child)
                    next.append(child)
                }
            }
            frontier = next
        }
        return result
    }

    /// Parses the output of `ps -A -o pid=,ppid=` into parent → children.
    /// Malformed lines are skipped.
    static func parseProcessTable(_ text: String) -> [pid_t: [pid_t]] {
        var table: [pid_t: [pid_t]] = [:]
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2, let pid = pid_t(fields[0]), let ppid = pid_t(fields[1]) else { continue }
            table[ppid, default: []].append(pid)
        }
        return table
    }

    /// True while `pid` exists and is not a zombie (a dead process whose
    /// parent has not reaped it yet counts as gone — it can do nothing).
    static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) != 0 && errno != EPERM { return false }
        #if os(Linux)
        // kill(pid, 0) succeeds for zombies; /proc tells them apart. Read with
        // stdio: procfs files report size 0, which Foundation's file readers dislike.
        if let state = linuxProcessState(pid), state == "Z" || state == "X" { return false }
        #endif
        return true
    }

    #if os(Linux)
    /// Third field of /proc/<pid>/stat ("R", "S", "Z", ...), nil if unreadable.
    private static func linuxProcessState(_ pid: pid_t) -> Character? {
        guard let file = fopen("/proc/\(pid)/stat", "r") else { return nil }
        defer { fclose(file) }
        var buffer = [CChar](repeating: 0, count: 512)
        guard fgets(&buffer, Int32(buffer.count), file) != nil else { return nil }
        let line = String(cString: buffer)
        // "pid (comm) S ...": comm may contain spaces and ')', so split at the LAST ')'.
        guard let close = line.lastIndex(of: ")") else { return nil }
        return line[line.index(after: close)...].first(where: { $0 != " " })
    }
    #endif

    /// SIGTERM now, SIGKILL for the survivors 2 s later — for the whole tree.
    /// Kept so existing call sites compile unchanged.
    static func forceTerminate(_ process: Process) {
        terminateTree(process)
    }

    /// `process.run()` with an empty signal mask. A child inherits the mask of
    /// the thread that spawns it, and Swift-concurrency / dispatch worker
    /// threads can have signals blocked (observed on Linux: SIGTERM blocked
    /// in the child, so "terminate" silently did nothing until the SIGKILL
    /// escalation). Unblocking for the duration of the spawn makes SIGTERM
    /// reliable on every thread.
    static func launch(_ process: Process) throws {
        var empty = sigset_t()
        var previous = sigset_t()
        sigemptyset(&empty)
        let masked = pthread_sigmask(SIG_SETMASK, &empty, &previous) == 0
        defer { if masked { _ = pthread_sigmask(SIG_SETMASK, &previous, nil) } }
        try process.run()
    }

    // MARK: - Process tree internals

    private static func scheduleKill(
        survivorsOf tree: [pid_t],
        root: pid_t,
        rootIsRunning: @escaping @Sendable () -> Bool,
        after grace: TimeInterval
    ) {
        // Only pids from the pre-signal snapshot are ever escalated: a pid that
        // was never part of the tree could belong to an unrelated process by now.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, grace)) {
            for pid in tree where isProcessAlive(pid) { kill(pid, SIGKILL) }
            if rootIsRunning() { kill(root, SIGKILL) }
        }
    }

    private static func killSurvivors(_ pids: [pid_t]) {
        for pid in pids.reversed() where isProcessAlive(pid) { kill(pid, SIGKILL) }
    }

    /// Polls until every pid is gone or `timeout` elapses. Blocking; only for
    /// launch/quit paths.
    private static func waitUntilDead(_ pids: [pid_t], timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while pids.contains(where: { isProcessAlive($0) }) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// `ps -A -o pid=,ppid=` parsed into parent → children, or nil if `ps`
    /// could not run.
    private static func processTableSnapshot() -> [pid_t: [pid_t]]? {
        guard let ps = systemPS(),
              let result = captureSync("LC_ALL=C \(ps) -A -o pid=,ppid=") else { return nil }
        guard result.succeeded else { return nil }
        return parseProcessTable(result.output)
    }

    /// Path of `ps` (macOS: /bin/ps, most Linux: /bin/ps or /usr/bin/ps).
    static func systemPS() -> String? {
        ["/bin/ps", "/usr/bin/ps"].first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    /// Runs a trusted, fixed shell command line synchronously and returns its
    /// stdout. `command` must never contain untrusted text.
    ///
    /// Built on `Process` + a pipe read to EOF (not `popen`, which Swift marks
    /// unavailable on Darwin, and not `waitUntilExit()`, which can take ~0.5 s
    /// to notice an exit when called from threads that never spin a run loop —
    /// fatal for "tree dead within 500 ms"). EOF arrives the instant the child
    /// closes stdout, i.e. when it exits; the exit status is then confirmed with
    /// a short semaphore wait on the termination handler. `terminationStatus`
    /// is only read once Foundation reports the process as not running (reading
    /// it earlier raises on macOS). If the exit notification is lost or slow we
    /// fall back to "succeeded iff it printed something", which is all the
    /// callers (a `ps` snapshot / `ps -p` lookup) need.
    static func captureSync(_ command: String) -> (output: String, succeeded: Bool)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try launch(process) } catch { return nil }

        // The child holds the only write end we did not close ourselves.
        try? stdout.fileHandleForWriting.close()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()

        _ = exited.wait(timeout: .now() + 0.25)
        let output = String(decoding: data, as: UTF8.self)
        let succeeded: Bool
        if !process.isRunning {
            succeeded = process.terminationStatus == 0
        } else {
            succeeded = !data.isEmpty
        }
        return (output, succeeded)
    }

    // MARK: - Binary lookup

    /// Resolves the full path of a binary using `which`.
    static func which(_ name: String) async -> String? {
        guard let path = try? await run("/usr/bin/which", args: [name], timeout: 10),
              !path.isEmpty else { return nil }
        return path
    }

    /// Resolves a binary by preferring `which` (honors $PATH, MacPorts, nix,
    /// custom Homebrew prefixes), then falling back to the supplied candidate
    /// list. Returns `name` unchanged as a last resort so callers still get a
    /// usable string for error reporting via the launch validation in run().
    static func resolveBinary(_ name: String, fallbacks: [String]) async -> String {
        if let resolved = await which(name),
           FileManager.default.isExecutableFile(atPath: resolved) {
            return resolved
        }
        if let candidate = fallbacks.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return candidate
        }
        return name
    }

    // MARK: - Private

    private static func makeProcess(
        _ launchPath: String,
        args: [String],
        environment: [String: String]?,
        background: Bool = false
    ) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = args
        // A child must never read the app's stdin (ffmpeg does by default and
        // would swallow terminal input / block when launched from a shell).
        process.standardInput = FileHandle.nullDevice
        // Defence in depth for helpers that may run while someone watches a
        // video; the real guarantee for downloads is "no process at all".
        if background { process.qualityOfService = .background }

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (env["PATH"] ?? "")
        // Force UTF-8 I/O for Python-based tools (yt-dlp, etc.) so emoji
        // and non-ASCII characters are not garbled when the app process
        // has no locale set (common in .app bundles).
        env["PYTHONIOENCODING"] = "utf-8"
        env["PYTHONLEGACYWINDOWSSTDIO"] = "0"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["LC_ALL"] = env["LC_ALL"] ?? "en_US.UTF-8"
        env["LC_CTYPE"] = "UTF-8"
        if let extra = environment {
            env.merge(extra) { _, new in new }
        }
        process.environment = env
        return process
    }
}

// MARK: - Process Registry
//
// The set of processes one owner (the download service, one download item)
// has spawned and not yet seen exit. Lets "pause", "cancel", "delete" and app
// quit stop everything — including title-fetch / ffprobe / thumbnail helpers
// that used to be invisible — with a single call.

final class ProcessRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [ObjectIdentifier: Process] = [:]

    init() {}

    func register(_ process: Process) {
        lock.lock()
        processes[ObjectIdentifier(process)] = process
        lock.unlock()
    }

    func remove(_ process: Process) {
        lock.lock()
        processes[ObjectIdentifier(process)] = nil
        lock.unlock()
    }

    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return processes.isEmpty }
    var count: Int { lock.lock(); defer { lock.unlock() }; return processes.count }

    /// Pids of the registered root processes (for diagnostics / persistence).
    var pids: [pid_t] {
        lock.lock(); defer { lock.unlock() }
        return processes.values.filter { $0.isRunning }.map { $0.processIdentifier }
    }

    private func snapshot() -> [Process] {
        lock.lock(); defer { lock.unlock() }
        return Array(processes.values)
    }

    /// Signals the whole tree of every registered process (SIGTERM
    /// descendants-first, then the root; SIGKILL for anything still alive
    /// after `grace`). Non-blocking, safe to call repeatedly and from the
    /// main thread. Returns how many pids were signalled (roots + descendants).
    @discardableResult
    func terminateAll(grace: TimeInterval = 2) -> Int {
        var signalled = 0
        for process in snapshot() where process.isRunning {
            signalled += 1 + ShellRunner.descendants(of: process.processIdentifier).count
            ShellRunner.terminateTree(process, grace: grace)
        }
        return signalled
    }

    /// For app quit, where a deferred SIGKILL would never run: SIGTERM every
    /// tree, block up to `timeout` for all of it to exit, then SIGKILL the
    /// survivors. Returns how many pids were signalled.
    @discardableResult
    func terminateAllAndWait(timeout: TimeInterval = 1.5) -> Int {
        let roots = snapshot().filter { $0.isRunning }
        var trees: [(root: Process, descendants: [pid_t])] = []
        for process in roots {
            let tree = ShellRunner.descendants(of: process.processIdentifier)
            for child in tree.reversed() { kill(child, SIGTERM) }
            process.terminate()
            trees.append((process, tree))
        }
        func anyAlive() -> Bool {
            trees.contains { $0.root.isRunning || $0.descendants.contains(where: { ShellRunner.isProcessAlive($0) }) }
        }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while anyAlive() && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        for tree in trees {
            for pid in tree.descendants where ShellRunner.isProcessAlive(pid) { kill(pid, SIGKILL) }
            if tree.root.isRunning { kill(tree.root.processIdentifier, SIGKILL) }
        }
        // SIGKILL cannot be ignored; just let the kernel finish tearing down.
        let settle = Date().addingTimeInterval(0.3)
        while anyAlive() && Date() < settle { Thread.sleep(forTimeInterval: 0.02) }
        return trees.reduce(0) { $0 + 1 + $1.descendants.count }
    }
}

// MARK: - Thread-safe helpers
//
// Pipe readability handlers run on arbitrary GCD threads and the two
// pipes' handlers can fire concurrently, so every piece of shared state
// below is lock-protected. (The old `stream` shared one unguarded `Data`
// buffer between the stdout and stderr handlers.)

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private final class AtomicValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
}

/// Fires `onComplete` exactly once, after `signal()` has been called
/// `count` times. `cancel()` makes it never fire.
private final class CompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private var fired = false
    private let onComplete: @Sendable () -> Void

    init(count: Int, onComplete: @escaping @Sendable () -> Void) {
        self.remaining = count
        self.onComplete = onComplete
    }

    func signal() {
        lock.lock()
        remaining -= 1
        let shouldFire = remaining <= 0 && !fired
        if shouldFire { fired = true }
        lock.unlock()
        if shouldFire { onComplete() }
    }

    func cancel() {
        lock.lock()
        fired = true
        lock.unlock()
    }

    /// Fires immediately regardless of outstanding signals (used as a
    /// safety net when a grandchild process keeps a pipe open after the
    /// child has already exited).
    func force() {
        lock.lock()
        let shouldFire = !fired
        fired = true
        lock.unlock()
        if shouldFire { onComplete() }
    }
}

private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()

    func appendStdout(_ data: Data) { lock.lock(); out.append(data); lock.unlock() }
    func appendStderr(_ data: Data) { lock.lock(); err.append(data); lock.unlock() }
    var stdout: Data { lock.lock(); defer { lock.unlock() }; return out }
    var stderr: Data { lock.lock(); defer { lock.unlock() }; return err }
}

/// Splits an incoming byte stream into lines and records when output was
/// last seen (for the inactivity watchdog).
private final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var last = Date()
    private let onLine: @Sendable (String) -> Void

    init(onLine: @escaping @Sendable (String) -> Void) {
        self.onLine = onLine
    }

    var lastActivity: Date { lock.lock(); defer { lock.unlock() }; return last }

    func append(_ data: Data) {
        var ready: [String] = []
        lock.lock()
        last = Date()
        buffer.append(data)
        while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = buffer[buffer.startIndex..<newline]
            ready.append(String(decoding: lineData, as: UTF8.self))
            buffer = Data(buffer[(newline + 1)...])
        }
        lock.unlock()
        for line in ready { onLine(line) }
    }

    /// Delivers any trailing partial line (no terminating newline).
    func flush() {
        lock.lock()
        let rest = buffer
        buffer = Data()
        lock.unlock()
        if !rest.isEmpty {
            onLine(String(decoding: rest, as: UTF8.self))
        }
    }
}
