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
//     pair. `terminateTrees` takes ONE `ps -A -o pid=,ppid=` snapshot (one
//     direct /bin/ps spawn, no `sh -c`, hard timeout) for ALL roots BEFORE
//     any signal (children reparent to PID 1 once their parent dies, so a
//     snapshot taken after the roots are signalled would miss them),
//     SIGTERMs the roots, then the descendants deepest-first, then SIGKILLs
//     the stragglers after a grace period on a background queue. The caller
//     (often the main thread, AC-1) is blocked for one `ps` run, not several.
//     `ps` rather than libproc so the same code runs (and is tested) on Linux
//     and macOS. If that one snapshot is missed (`ps` slow under load) the
//     roots are still SIGTERMed at once and the helpers are looked for again
//     in the background (`signalWithoutTable`, PS-2).
//   • SIGSTOP/SIGCONT "pause" was rejected on purpose (D2): yt-dlp has no
//     SIGTERM handler and a stopped process cannot act on a pending SIGTERM,
//     so a quit while stopped leaves orphans; the stopped sockets die
//     server-side and signed media URLs expire; the 10-minute inactivity
//     watchdog would kill a stopped child anyway. Pause = kill the tree, keep
//     the `.part`, respawn later.
//   • `ProcessRegistry` lets an owner (a download item) stop everything it
//     spawned — helper processes included — with one call, also at app quit.
//     A process is RESERVED in its registry before it is launched, so a
//     `terminateAll` that lands between "decided to launch" and "launched"
//     cannot miss it (it is killed the moment the launch returns). The
//     optional `shouldLaunch` closure is the last word before `exec`.

enum ShellRunner {

    /// Exit code reported to `stream`'s completion handler when the
    /// process could not be launched at all.
    static let launchFailedExitCode: Int32 = -1
    /// Exit code reported when the inactivity watchdog stopped the process.
    static let stalledExitCode: Int32 = -2
    /// Exit code reported when `shouldLaunch` said no: nothing was started.
    static let notLaunchedExitCode: Int32 = -3

    /// Runs a command to completion and returns its trimmed stdout.
    /// Throws on launch failure, non-zero exit, or timeout (the whole process
    /// tree is terminated — SIGTERM, then SIGKILL after a grace period).
    /// Honours Task cancellation (the tree is killed and `CancellationError`
    /// is thrown). A process stopped from outside (registry `terminateAll`)
    /// throws `ShellError.cancelled`, never a bogus `nonZeroExit` — whatever
    /// exit status the tool chose to report for being terminated.
    ///
    /// - Parameters:
    ///   - registry: if set, the process is reserved in it before launch,
    ///     counted as running right after, and removed on every completion
    ///     path, so the owner can kill it at any moment.
    ///   - background: run at `.background` quality of service (helpers that
    ///     must not compete with playback).
    ///   - shouldLaunch: evaluated on the spawning thread immediately before
    ///     the process is launched (pipes already built, process already
    ///     reserved in `registry`). Returning false throws
    ///     `ShellError.cancelled` without starting anything.
    static func run(
        _ launchPath: String,
        args: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval = 120,
        registry: ProcessRegistry? = nil,
        background: Bool = false,
        shouldLaunch: (@Sendable () -> Bool)? = nil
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
                        // Reserve BEFORE the last "may I start?" check and the
                        // launch: whoever flips the owner's state and then calls
                        // `terminateAll` either finds this process here (and it is
                        // killed as soon as the launch returns) or ran first, in
                        // which case `shouldLaunch` already sees the new state.
                        registry?.reserve(process)
                        if let shouldLaunch, !shouldLaunch() {
                            registry?.remove(process)
                            stdout.fileHandleForReading.readabilityHandler = nil
                            stderr.fileHandleForReading.readabilityHandler = nil
                            gate.cancel()
                            cont.resume(throwing: ShellError.cancelled)
                            return
                        }
                        do {
                            try launch(process)
                        } catch {
                            registry?.remove(process)
                            stdout.fileHandleForReading.readabilityHandler = nil
                            stderr.fileHandleForReading.readabilityHandler = nil
                            gate.cancel()
                            cont.resume(throwing: ShellError.launchFailed(error.localizedDescription))
                            return
                        }
                        // A registry kill that arrived while the process was only
                        // reserved could not signal it: do it now.
                        if registry?.markLaunched(process) == true { ShellRunner.terminateTree(process) }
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

        let killedByRegistry = registry?.consumeTerminationFlag(for: process) ?? false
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
        // Stopped through the registry: a deliberate stop even when the tool
        // answered the signal with an ordinary non-zero exit (a PyInstaller
        // bootloader exits 128+15, a wrapper may `exit 1`).
        if killedByRegistry { throw ShellError.cancelled }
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
    /// `registry` / `background` / `shouldLaunch`: see `run`. The process is
    /// reserved in the registry before launch, counted as running right after,
    /// and removed the moment it exits (also on watchdog stall). When
    /// `shouldLaunch` says no, nothing is started and `onCompletion` receives
    /// `notLaunchedExitCode`. (`shouldLaunch:` sits before the two closures, so
    /// existing trailing-closure call sites compile unchanged.)
    @discardableResult
    static func stream(
        _ launchPath: String,
        args: [String],
        environment: [String: String]? = nil,
        inactivityTimeout: TimeInterval? = nil,
        registry: ProcessRegistry? = nil,
        background: Bool = false,
        shouldLaunch: (@Sendable () -> Bool)? = nil,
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

        // Reserve first, then the last "may I start?" check, then launch: see run().
        registry?.reserve(process)
        if let shouldLaunch, !shouldLaunch() {
            registry?.remove(process)
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            gate.cancel()
            onCompletion(notLaunchedExitCode)
            return process
        }
        do {
            try launch(process)
        } catch {
            AppLogger.error("ShellRunner.stream: launch failed for \(launchPath): \(error.localizedDescription)")
            registry?.remove(process)
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            gate.cancel()
            onCompletion(launchFailedExitCode)
            return process
        }
        // A registry kill that landed while the process was only reserved.
        if registry?.markLaunched(process) == true { ShellRunner.terminateTree(process) }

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
    /// runs `grace` seconds later on a background queue. See `terminateTrees`.
    static func terminateTree(_ root: Process, grace: TimeInterval = 2) {
        terminateTrees(roots: [root], grace: grace)
    }

    /// Kills several process trees with ONE process-table snapshot (the
    /// download gate closes with every active item at once — AC-1 budget).
    /// Returns how many pids were signalled (roots + descendants).
    ///
    /// Order matters. The snapshot is taken BEFORE any signal: once a parent
    /// dies its children reparent to PID 1 and can no longer be found. After
    /// it, the roots are SIGTERMed first (the downloader stops writing right
    /// away), then the descendants deepest-first. One SIGKILL pass for every
    /// survivor follows `grace` seconds later on a background queue. The caller
    /// blocks for one `/bin/ps` run (hard-capped), nothing else.
    ///
    /// If `ps` is unavailable or too slow (PS-2) the roots are SIGTERMed at once
    /// anyway and their helpers are looked for again in the background; see
    /// `signalWithoutTable`.
    @discardableResult
    static func terminateTrees(roots: [Process], grace: TimeInterval = 2) -> Int {
        let live = uniqueRunning(roots)
        guard !live.isEmpty else { return 0 }
        let rootPids = live.map { $0.processIdentifier }
        guard let tree = descendantsOfAll(rootPids) else {
            let blind = signalWithoutTable(live)
            scheduleKill(survivorsOf: [], roots: blind.targets, groups: blind.groups, after: grace)
            DispatchQueue.global(qos: .utility).async {
                let found = recoverHelpers(blind)
                for pid in found.reversed() { kill(pid, SIGTERM) }
                scheduleKill(survivorsOf: found, roots: [], after: grace)
            }
            return rootPids.count
        }
        for process in live where process.isRunning { process.terminate() }
        for child in tree.reversed() { kill(child, SIGTERM) }
        scheduleKill(
            survivorsOf: tree,
            roots: zip(live, rootPids).map { KillTarget(pid: $1, process: $0) },
            after: grace
        )
        return rootPids.count + tree.count
    }

    /// Same as `terminateTree(_:)` for a pid we do not own a `Process` for
    /// (orphans found by the launch reaper). Non-blocking apart from the
    /// snapshot (one longer retry when `ps` was slow).
    static func terminateTree(pid: pid_t, grace: TimeInterval = 2) {
        guard pid > 1, isProcessAlive(pid) else { return }
        let tree = descendantsRetrying(of: pid)
        for child in tree.reversed() { kill(child, SIGTERM) }
        kill(pid, SIGTERM)
        scheduleKill(survivorsOf: tree, roots: [KillTarget(pid: pid, process: nil)], after: grace)
    }

    /// Synchronous variant for launch/quit: SIGTERM the tree, wait up to
    /// `timeout` for every pid to disappear, SIGKILL whatever is left, then
    /// give the kernel a moment to finish. Returns the number of pids signalled.
    @discardableResult
    static func terminateTreeAndWait(pid: pid_t, timeout: TimeInterval = 2) -> Int {
        guard pid > 1, isProcessAlive(pid) else { return 0 }
        let all = descendantsRetrying(of: pid) + [pid]
        for p in all.reversed() { kill(p, SIGTERM) }
        waitUntilDead(all, timeout: timeout)
        killSurvivors(all)
        waitUntilDead(all, timeout: 0.3)
        return all.count
    }

    /// Quit-time variant of `terminateTrees`: one snapshot, SIGTERM everything,
    /// block up to `timeout` for all of it to exit, SIGKILL the survivors, give
    /// the kernel a moment to finish. A deferred SIGKILL would never run at quit.
    /// Returns how many pids were signalled.
    @discardableResult
    static func terminateTreesAndWait(roots: [Process], timeout: TimeInterval = 1.5) -> Int {
        let live = uniqueRunning(roots)
        guard !live.isEmpty else { return 0 }
        let rootPids = live.map { $0.processIdentifier }
        let tree: [pid_t]
        var groups: [pid_t] = []
        if let known = descendantsOfAll(rootPids) {
            tree = known
            for process in live where process.isRunning { process.terminate() }
            for child in tree.reversed() { kill(child, SIGTERM) }
        } else {
            // No table: roots first, then one more look (blocking is fine here).
            let blind = signalWithoutTable(live)
            groups = blind.groups
            tree = recoverHelpers(blind)
            for child in tree.reversed() { kill(child, SIGTERM) }
        }

        // A root counts as gone as soon as EITHER Foundation or the kernel
        // (zombie-aware) says so; Process.isRunning can lag on Linux.
        func anyAlive() -> Bool {
            live.enumerated().contains { $0.element.isRunning && isProcessAlive(rootPids[$0.offset]) }
                || tree.contains(where: { isProcessAlive($0) })
        }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while anyAlive() && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        for pid in tree where isProcessAlive(pid) { kill(pid, SIGKILL) }
        for (index, process) in live.enumerated() where process.isRunning && isProcessAlive(rootPids[index]) {
            kill(rootPids[index], SIGKILL)
        }
        for group in groups where killpg(group, 0) == 0 { killpg(group, SIGKILL) }
        // SIGKILL cannot be ignored; just let the kernel finish tearing down.
        let settle = Date().addingTimeInterval(0.3)
        while anyAlive() && Date() < settle { Thread.sleep(forTimeInterval: 0.02) }
        return rootPids.count + tree.count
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

    /// Descendants of every pid in `roots` from ONE snapshot, de-duplicated,
    /// roots excluded. nil when the snapshot is unavailable: the caller then
    /// takes the no-table path (`signalWithoutTable`).
    private static func descendantsOfAll(_ roots: [pid_t]) -> [pid_t]? {
        guard let table = processTableSnapshot() else {
            AppLogger.error("ShellRunner: process table unavailable for \(roots.count) process(es) — signalling the roots, then looking again")
            return nil
        }
        var seen = Set(roots)
        var tree: [pid_t] = []
        for root in roots {
            for pid in descendants(of: root, in: table) where seen.insert(pid).inserted { tree.append(pid) }
        }
        return tree
    }

    /// `descendants(of:)` for callers that have signalled nothing yet and may
    /// block (launch reaper): a slow `ps` gets one more try with a longer cap.
    private static func descendantsRetrying(of pid: pid_t) -> [pid_t] {
        guard let table = processTableSnapshot() ?? processTableSnapshot(timeout: 1) else { return [] }
        return descendants(of: pid, in: table)
    }

    private static func uniqueRunning(_ processes: [Process]) -> [Process] {
        var seen = Set<ObjectIdentifier>()
        var seenPids = Set<pid_t>()
        var result: [Process] = []
        for process in processes where process.isRunning && seen.insert(ObjectIdentifier(process)).inserted {
            if seenPids.insert(process.processIdentifier).inserted { result.append(process) }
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

    /// A root to escalate to SIGKILL: the `Process` (when we own one) guards
    /// against a recycled pid, `isProcessAlive` against a zombie.
    private struct KillTarget: @unchecked Sendable {
        let pid: pid_t
        let process: Process?
        var isLive: Bool { (process?.isRunning ?? true) && isProcessAlive(pid) }
    }

    private static func scheduleKill(
        survivorsOf tree: [pid_t],
        roots: [KillTarget],
        groups: [pid_t] = [],
        after grace: TimeInterval
    ) {
        // Only pids from the pre-signal snapshot are ever escalated: a pid that
        // was never part of the tree could belong to an unrelated process by now.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, grace)) {
            for pid in tree where isProcessAlive(pid) { kill(pid, SIGKILL) }
            for root in roots where root.isLive { kill(root.pid, SIGKILL) }
            // A group id is not reused while the group has a member, and the
            // grace period is seconds, not a pid wrap-around.
            for group in groups where killpg(group, 0) == 0 { killpg(group, SIGKILL) }
        }
    }

    // MARK: Without a process table (PS-2)

    /// What a kill without a snapshot remembers about its roots, read BEFORE
    /// any signal: once a root dies its helpers reparent to PID 1 and the
    /// ppid chain no longer leads to it.
    private struct BlindKill: @unchecked Sendable {
        let targets: [KillTarget]
        /// Roots that lead their own process group (pgid == pid): the group is
        /// the root plus everything it spawned, reparented or not. Foundation on
        /// Linux starts every child in a group of its own; where it does not
        /// (the child shares our group) nothing is listed and no group is ever
        /// signalled.
        let groups: [pid_t]
        /// File stems named by the roots' arguments (see `fileStemHints`).
        let hints: [String]
    }

    /// SIGTERMs the roots (and their own process groups) right away — the AC-1
    /// latency never waits for `ps` — and returns what `recoverHelpers` needs.
    private static func signalWithoutTable(_ live: [Process]) -> BlindKill {
        let pids = live.map { $0.processIdentifier }
        let groups = pids.filter { $0 > 1 && getpgid($0) == $0 && $0 != getpgrp() }
        let hints = live.flatMap { fileStemHints(arguments: $0.arguments ?? []) }
        for process in live where process.isRunning { process.terminate() }
        for group in groups { killpg(group, SIGTERM) }
        return BlindKill(
            targets: zip(live, pids).map { KillTarget(pid: $1, process: $0) },
            groups: groups,
            hints: hints
        )
    }

    /// One more snapshot (1 s cap, with command lines) after a missed one, and
    /// the helpers it attributes to `blind`'s roots. Blocks up to that cap, so
    /// callers run it off the AC-1 path. Returns pids parents-first.
    private static func recoverHelpers(_ blind: BlindKill) -> [pid_t] {
        // Judged BEFORE the snapshot: a root alive now but dead a moment later
        // still shows as its helpers' parent in that snapshot.
        let liveRoots = blind.targets.filter { $0.isLive }.map { $0.pid }
        snapshotCounter.update { $0 += 1 }
        guard let text = psText(timeout: 1, withCommands: true) else {
            AppLogger.error("ShellRunner: process table still unavailable — helpers outside the roots' process groups are left to the launch sweep")
            return []
        }
        return attributeHelpers(
            entries: LegacyOrphanSweep.parse(psOutput: text),
            liveRoots: liveRoots,
            hints: blind.hints
        )
    }

    /// Pure core of `recoverHelpers`. A helper belongs to the roots when
    ///   * its ppid chain leads to a root that is still alive, or
    ///   * its parent is gone (`orphanParents`, launchd), it is one of our
    ///     download tools (`OrphanDecision.isDownloadTool`) and its command line
    ///     names one of the `hints` (a reparented ffmpeg merge still names the
    ///     file it writes); its own children follow it.
    /// Roots, `ownPid` and anything already listed are excluded.
    static func attributeHelpers(
        entries: [ProcessListEntry],
        liveRoots: [pid_t],
        hints: [String],
        orphanParents: Set<pid_t> = [1],
        ownPid: pid_t = getpid()
    ) -> [pid_t] {
        var children: [pid_t: [pid_t]] = [:]
        for entry in entries { children[entry.ppid, default: []].append(entry.pid) }
        var seen = Set(liveRoots)
        seen.insert(ownPid)
        var found: [pid_t] = []
        func addTree(below root: pid_t) {
            for pid in descendants(of: root, in: children) where seen.insert(pid).inserted { found.append(pid) }
        }
        for root in liveRoots { addTree(below: root) }
        for entry in entries where entry.pid > 1 && orphanParents.contains(entry.ppid) && !seen.contains(entry.pid)
            && OrphanDecision.isDownloadTool(executableName: LegacyOrphanSweep.executableName(ofCommand: entry.command))
            && hints.contains(where: { entry.command.contains($0) }) {
            seen.insert(entry.pid)
            found.append(entry.pid)
            addTree(below: entry.pid)
        }
        return found
    }

    /// `/a/b/<stem>.<ext>` arguments → `/a/b/<stem>.`: the yt-dlp `-o` path is
    /// the prefix of every file its ffmpeg merge touches (`<stem>.f137.mp4`,
    /// `<stem>.temp.mp4`). Stems under 8 characters are too common to name a
    /// process; `%%` is the output template's escape for a literal `%`.
    static func fileStemHints(arguments: [String]) -> [String] {
        var hints: [String] = []
        for argument in arguments where argument.hasPrefix("/") {
            let path = argument.replacingOccurrences(of: "%%", with: "%")
            guard let slash = path.lastIndex(of: "/"), let dot = path.lastIndex(of: "."), dot > slash else { continue }
            let stem = path[path.index(after: slash)..<dot]
            let ext = path[path.index(after: dot)...]
            guard stem.count >= 8, (1...5).contains(ext.count), ext.allSatisfy({ $0.isLetter || $0.isNumber }) else { continue }
            hints.append(String(path[...dot]))
        }
        return hints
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

    /// Number of process-table snapshots taken so far (tests assert that the
    /// kill path costs ONE per call, however many roots it kills).
    static var processTableSnapshotCount: Int { snapshotCounter.get() }
    private static let snapshotCounter = AtomicValue<Int>(0)

    /// `ps -A -o pid=,ppid=` parsed into parent → children, or nil if `ps`
    /// could not run (or took longer than the hard cap, 0.25 s by default). One
    /// direct `/bin/ps` spawn: no `sh -c`, no exit-status wait.
    static func processTableSnapshot(timeout: TimeInterval = 0.25) -> [pid_t: [pid_t]]? {
        snapshotCounter.update { $0 += 1 }
        guard let text = psText(timeout: timeout, withCommands: false) else { return nil }
        let table = parseProcessTable(text)
        return table.isEmpty ? nil : table
    }

    /// Where the process table comes from: `ps` text (pid, ppid and, when asked,
    /// the command), or nil when it could not be had within `timeout`.
    typealias PSTextProvider = @Sendable (_ timeout: TimeInterval, _ withCommands: Bool) -> String?
    private static let psTextOverride = AtomicValue<PSTextProvider?>(nil)

    /// Test seam: replaces the source of every process-table read; nil restores `ps`.
    static func setPSTextProvider(_ provider: PSTextProvider?) { psTextOverride.set(provider) }

    /// The real source behind `setPSTextProvider`.
    static func systemPSText(timeout: TimeInterval, withCommands: Bool) -> String? {
        guard let ps = systemPS() else { return nil }
        let arguments = withCommands ? ["-A", "-ww", "-o", "pid=,ppid=,command="] : ["-A", "-o", "pid=,ppid="]
        return captureDirect(ps, arguments: arguments, timeout: timeout)
    }

    private static func psText(timeout: TimeInterval, withCommands: Bool) -> String? {
        if let provider = psTextOverride.get() { return provider(timeout, withCommands) }
        return systemPSText(timeout: timeout, withCommands: withCommands)
    }

    /// Path of `ps` (macOS: /bin/ps, most Linux: /bin/ps or /usr/bin/ps).
    static func systemPS() -> String? {
        ["/bin/ps", "/usr/bin/ps"].first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    /// Runs a trusted executable directly (no shell) and returns its stdout,
    /// or nil if it could not be launched or did not finish within `timeout`
    /// (it is then killed). Launched with `LC_ALL=C`/`LANG=C` so `ps` output
    /// is locale-independent, stdin and stderr on /dev/null.
    ///
    /// The pipe is read on a short-lived thread so the wait has a hard cap and
    /// a wedged child can never freeze the caller (this runs on the main
    /// thread when the player opens). The exit status is not consulted: the
    /// callers (`ps` snapshots / `ps -p` lookups) treat empty output as "no
    /// answer", and Foundation reaps the child by itself.
    static func captureDirect(_ executable: String, arguments: [String], timeout: TimeInterval = 0.5) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        env["LANG"] = "C"
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try launch(process) } catch { return nil }

        // The child holds the only write end we did not close ourselves.
        try? pipe.fileHandleForWriting.close()
        let reader = pipe.fileHandleForReading
        let collected = AtomicValue<Data>(Data())
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            collected.set(reader.readDataToEndOfFile())
            finished.signal()
        }
        if finished.wait(timeout: .now() + max(0.05, timeout)) == .timedOut {
            // Closes the pipe, which also releases the reader thread.
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            return nil
        }
        return String(decoding: collected.get(), as: UTF8.self)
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
    /// callers need.
    ///
    /// Not used on the kill path any more (it costs an extra `sh` spawn and has
    /// no hard timeout): prefer `captureDirect`.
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

    /// Resolved binary paths, per name. Positive results only: a missing tool
    /// is looked up again next time so an install is noticed at once.
    private static let binaryCache = BinaryPathCache()

    /// Forgets every cached `resolveBinary` result. Call after installing or
    /// upgrading a tool (DependencyService) so the next lookup sees the new path.
    static func clearBinaryCache() {
        binaryCache.clear()
    }

    /// Resolves a binary by preferring `which` (honors $PATH, MacPorts, nix,
    /// custom Homebrew prefixes), then falling back to the supplied candidate
    /// list. Returns `name` unchanged as a last resort so callers still get a
    /// usable string for error reporting via the launch validation in run().
    ///
    /// Successful lookups are cached per `name` (and re-validated with one
    /// `stat` on every hit), so the spawn sites that run just after a
    /// "may I start?" check do not first pay a `which` round trip — a window in
    /// which a kid could press play (GB-8). A cached path that is no longer
    /// executable is dropped and resolved again.
    static func resolveBinary(_ name: String, fallbacks: [String]) async -> String {
        if let cached = binaryCache.get(name) {
            if FileManager.default.isExecutableFile(atPath: cached) { return cached }
            binaryCache.remove(name)
        }
        if let resolved = await which(name),
           FileManager.default.isExecutableFile(atPath: resolved) {
            binaryCache.set(name, resolved)
            return resolved
        }
        if let candidate = fallbacks.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            binaryCache.set(name, candidate)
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
//
// A process is RESERVED before it is launched (`reserve`) and marked launched
// right after (`markLaunched`). A `terminateAll` in between cannot signal a
// process that does not exist yet, so it flags the reservation instead and
// `markLaunched` tells the spawner to kill the new process at once: no kill
// request can slip through the gap between "decided to start" and "started".

final class ProcessRegistry: @unchecked Sendable {

    /// Class-B helpers (PLAN §4.6: channel listing, banner art, channel
    /// resolver, thumbnail regeneration, adoption probes). They may run at any
    /// hour, but must not run while someone watches: the download gate calls
    /// `ProcessRegistry.maintenance.terminateAll()` when the player opens and
    /// at quit. Spawn sites pass it as `registry:`; a helper stopped that way
    /// surfaces as `ShellError.cancelled`, never as a failure or an empty
    /// result. Its pids are also recorded in `ActiveProcessStore.shared`, so
    /// the launch reaper can stop helpers a crash left behind.
    static let maintenance = ProcessRegistry(tracking: ActiveProcessStore.shared)

    private final class Entry {
        let process: Process
        /// False while only reserved (not launched yet).
        var launched: Bool
        /// A `terminateAll` arrived while the process was only reserved.
        var killRequested = false
        /// Pid recorded in `store` (set once launched).
        var trackedPid: pid_t?
        init(process: Process, launched: Bool) {
            self.process = process
            self.launched = launched
        }
    }

    private let lock = NSLock()
    private var entries: [ObjectIdentifier: Entry] = [:]
    /// Processes a `terminateAll` signalled (or flagged). `run()` consumes its
    /// own flag after the exit to report `.cancelled`; `reserve`/`register`
    /// reset it, so a recycled object address can never inherit a stale one.
    private var terminated: Set<ObjectIdentifier> = []
    private let store: ActiveProcessStore?

    init() { store = nil }

    /// A registry that also records every running process in `store`
    /// (`outputPath` is empty: these are not file writers).
    init(tracking store: ActiveProcessStore?) { self.store = store }

    /// Registers an ALREADY LAUNCHED process.
    func register(_ process: Process) {
        let id = ObjectIdentifier(process)
        lock.lock()
        terminated.remove(id)
        if let entry = entries[id] {
            entry.launched = true
        } else {
            entries[id] = Entry(process: process, launched: true)
        }
        lock.unlock()
        track(process)
    }

    /// Registers a process that is about to be launched (see header).
    func reserve(_ process: Process) {
        let id = ObjectIdentifier(process)
        lock.lock()
        terminated.remove(id)
        entries[id] = Entry(process: process, launched: false)
        lock.unlock()
    }

    /// Call right after the launch succeeded. Returns true when a
    /// `terminateAll` ran while the process was only reserved: the caller must
    /// kill it now (`ShellRunner.terminateTree`). False when the process has
    /// already exited and been removed.
    func markLaunched(_ process: Process) -> Bool {
        lock.lock()
        guard let entry = entries[ObjectIdentifier(process)] else {
            lock.unlock()
            return false
        }
        entry.launched = true
        let mustKill = entry.killRequested
        entry.killRequested = false
        lock.unlock()
        track(process)
        return mustKill
    }

    func remove(_ process: Process) {
        lock.lock()
        let entry = entries.removeValue(forKey: ObjectIdentifier(process))
        let pid = entry?.trackedPid
        lock.unlock()
        if let pid { store?.remove(pid: pid) }
    }

    /// True once if a `terminateAll` stopped (or flagged) `process`; clears the flag.
    func consumeTerminationFlag(for process: Process) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return terminated.remove(ObjectIdentifier(process)) != nil
    }

    /// Processes that are launched. A reservation not yet launched is not
    /// counted (it has no pid), so this still means "running or about to exit".
    var isEmpty: Bool { count == 0 }
    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.values.filter { $0.launched }.count
    }

    /// Pids of the registered root processes (for diagnostics / persistence).
    var pids: [pid_t] {
        // `Process` properties are read outside the lock: the termination
        // handler (which takes the lock in `remove`) may run while Foundation
        // holds its own, and the two must never be taken in opposite orders.
        lock.lock()
        let launched = entries.values.filter { $0.launched }.map { $0.process }
        lock.unlock()
        return launched.filter { $0.isRunning }.map { $0.processIdentifier }
    }

    /// Records a launched process in the store once (callers hold no lock).
    private func track(_ process: Process) {
        guard let store else { return }
        let pid = process.processIdentifier
        lock.lock()
        guard let entry = entries[ObjectIdentifier(process)], entry.trackedPid == nil else {
            lock.unlock()
            return
        }
        entry.trackedPid = pid
        lock.unlock()
        store.track(process, outputPath: "")
    }

    /// Flags every reservation for `markLaunched` and returns the launched
    /// processes that are still running, all marked as terminated. (Process
    /// state is read outside the lock, see `pids`.)
    private func claimForTermination() -> [Process] {
        lock.lock()
        var launched: [(id: ObjectIdentifier, process: Process)] = []
        for (id, entry) in entries {
            if entry.launched {
                launched.append((id, entry.process))
            } else {
                entry.killRequested = true
                terminated.insert(id)
            }
        }
        lock.unlock()

        let running = launched.filter { $0.process.isRunning }
        if !running.isEmpty {
            lock.lock()
            for item in running { terminated.insert(item.id) }
            lock.unlock()
        }
        return running.map { $0.process }
    }

    /// Signals the whole tree of every registered process (roots first, then
    /// descendants deepest-first; SIGKILL for anything still alive after
    /// `grace`). Non-blocking apart from ONE process-table snapshot, safe to
    /// call repeatedly and from the main thread. A process that is only
    /// reserved (about to launch) is killed the moment its launch returns.
    /// Returns how many pids were signalled (roots + descendants).
    @discardableResult
    func terminateAll(grace: TimeInterval = 2) -> Int {
        ProcessRegistry.terminateAll([self], grace: grace)
    }

    /// `terminateAll` for several registries at once with ONE process-table
    /// snapshot for all of them — what the gate should call when the player
    /// opens with several active items (AC-1 kill budget).
    @discardableResult
    static func terminateAll(_ registries: [ProcessRegistry], grace: TimeInterval = 2) -> Int {
        var roots: [Process] = []
        for registry in registries { roots += registry.claimForTermination() }
        return ShellRunner.terminateTrees(roots: roots, grace: grace)
    }

    /// For app quit, where a deferred SIGKILL would never run: SIGTERM every
    /// tree, block up to `timeout` for all of it to exit, then SIGKILL the
    /// survivors. Returns how many pids were signalled.
    @discardableResult
    func terminateAllAndWait(timeout: TimeInterval = 1.5) -> Int {
        ProcessRegistry.terminateAllAndWait([self], timeout: timeout)
    }

    /// `terminateAllAndWait` for several registries with ONE process-table
    /// snapshot and one shared wait (app quit with several active items).
    @discardableResult
    static func terminateAllAndWait(_ registries: [ProcessRegistry], timeout: TimeInterval = 1.5) -> Int {
        var roots: [Process] = []
        for registry in registries { roots += registry.claimForTermination() }
        return ShellRunner.terminateTreesAndWait(roots: roots, timeout: timeout)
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
    func update(_ change: (inout T) -> Void) { lock.lock(); change(&value); lock.unlock() }
}

/// Name → resolved binary path, lock-protected (see `resolveBinary`).
private final class BinaryPathCache: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String: String] = [:]
    func get(_ name: String) -> String? { lock.lock(); defer { lock.unlock() }; return paths[name] }
    func set(_ name: String, _ path: String) { lock.lock(); paths[name] = path; lock.unlock() }
    func remove(_ name: String) { lock.lock(); paths[name] = nil; lock.unlock() }
    func clear() { lock.lock(); paths.removeAll(); lock.unlock() }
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
