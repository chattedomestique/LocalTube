import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// MARK: - Orphan reaper (PLAN_2026-12 L2, PS-02, SD-14)
//
// A crash, force-quit or `kill -9` of LocalTube does not stop its children:
// yt-dlp / ffmpeg are reparented to launchd and keep writing the same `.part`
// the relaunch is about to resume (two writers = corrupt file), possibly
// while someone watches a video. So every spawned download process is
// recorded in `active-downloads.json` right after launch and removed on
// exit; at the next launch — BEFORE `resumePendingDownloads` — the reaper
// kills the tree of every record that still points at the same process.
//
// "Still the same process" is decided by `OrphanDecision` (pure): the pid is
// alive, its executable looks like one of ours, and its start time is within
// 5 s of the recorded one (pids are recycled; the start time is what makes a
// match trustworthy).
//
// Why the process is killed rather than paused (SIGSTOP): see PLAN D2 and the
// header of ShellRunner.swift.

/// One persisted "we started this child" record.
struct ActiveProcessRecord: Codable, Equatable {
    var pid: pid_t
    var startTime: Date
    /// Basename of the binary we launched (yt-dlp, ffmpeg, ...). Informational:
    /// a Python-script yt-dlp shows up as `python3` in `ps`.
    var executable: String
    /// The file the process is writing (for logs / diagnostics).
    var outputPath: String
}

// MARK: Store

/// JSON file with the processes that are currently running on our behalf.
/// Atomic writes; a missing or corrupt file reads as "no records" (never
/// throws, never blocks a launch).
final class ActiveProcessStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// `Application Support/LocalTube/active-downloads.json`. Falls back to
    /// the temp directory when Application Support is unavailable so
    /// tracking degrades instead of failing.
    static func defaultFileURL() -> URL {
        if let dir = try? AppSupportDirectory.localtubeDirectory() {
            return dir.appendingPathComponent("active-downloads.json")
        }
        return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("localtube-active-downloads.json")
    }

    static let shared = ActiveProcessStore(fileURL: ActiveProcessStore.defaultFileURL())

    func all() -> [ActiveProcessRecord] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    /// Adds `record`, replacing any record for the same pid.
    func add(_ record: ActiveProcessRecord) {
        lock.lock(); defer { lock.unlock() }
        var records = load().filter { $0.pid != record.pid }
        records.append(record)
        save(records)
    }

    func remove(pid: pid_t) {
        lock.lock(); defer { lock.unlock() }
        let records = load()
        let kept = records.filter { $0.pid != pid }
        if kept.count != records.count { save(kept) }
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        save([])
    }

    /// Records a just-launched process (call right after `process.run()`
    /// succeeded, i.e. from the code that owns the spawn).
    @discardableResult
    func track(_ process: Process, outputPath: String, now: Date = Date()) -> ActiveProcessRecord {
        let record = ActiveProcessRecord(
            pid: process.processIdentifier,
            startTime: now,
            executable: process.executableURL?.lastPathComponent ?? "",
            outputPath: outputPath
        )
        add(record)
        return record
    }

    func untrack(_ process: Process) {
        remove(pid: process.processIdentifier)
    }

    // MARK: Persistence (callers hold `lock`)

    /// Decodes record by record so one damaged entry does not lose the rest;
    /// a file that is not a JSON array at all yields no records.
    private func load() -> [ActiveProcessRecord] {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let lossy = try? decoder.decode([Lossy].self, from: data) else {
            AppLogger.error("ActiveProcessStore: unreadable \(fileURL.lastPathComponent), ignoring it")
            return []
        }
        return lossy.compactMap { $0.value }
    }

    private func save(_ records: [ActiveProcessRecord]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(records).write(to: fileURL, options: .atomic)
        } catch {
            // Losing the record only costs the crash-safety net for one
            // process; never fail a download over it.
            AppLogger.error("ActiveProcessStore: could not write \(fileURL.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private struct Lossy: Decodable {
        let value: ActiveProcessRecord?
        init(from decoder: Decoder) throws {
            value = try? ActiveProcessRecord(from: decoder)
        }
    }
}

// MARK: Live process lookup

/// What we learn about a pid that is alive right now.
struct LiveProcessInfo: Equatable {
    var startTime: Date
    /// Full command line as `ps` prints it (executable path first).
    var command: String

    /// Lower-cased basename of the first command token, e.g. `python3.12`.
    var executableName: String {
        let first = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        return (first.split(separator: "/").last.map(String.init) ?? first).lowercased()
    }
}

protocol LiveProcessInspector {
    /// nil when no process with that pid exists.
    func inspect(pid: pid_t) -> LiveProcessInfo?
}

/// `ps -p <pid> -o lstart=,command=` with a fixed C locale so `lstart` is
/// always `Thu Dec 18 10:20:30 2026` regardless of the user's language.
struct PsProcessInspector: LiveProcessInspector {
    func inspect(pid: pid_t) -> LiveProcessInfo? {
        // pid is an Int32 we format ourselves: no untrusted text reaches the shell.
        guard pid > 0, let ps = ShellRunner.systemPS(),
              let result = ShellRunner.captureSync("LC_ALL=C LANG=C \(ps) -p \(pid) -o lstart=,command="),
              result.succeeded   // ps exits 1 when the pid does not exist
        else { return nil }
        let text = result.output
        guard let line = text.split(whereSeparator: { $0 == "\n" }).first else { return nil }
        return Self.parse(line: String(line))
    }

    private static let months = ["jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
                                 "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12]

    /// Parses `Thu Dec  8 10:20:30 2026 /usr/bin/python3 script.py` (the day
    /// may be space-padded, the command keeps its original spacing).
    /// `lstart` is local time. Returns nil for anything that does not look
    /// like that.
    static func parse(line: String, calendar: Calendar = .current) -> LiveProcessInfo? {
        var rest = Substring(line)
        var fields: [String] = []
        while fields.count < 5 {
            rest = rest.drop(while: { $0 == " " || $0 == "\t" })
            guard !rest.isEmpty else { return nil }
            let token = rest.prefix(while: { $0 != " " && $0 != "\t" })
            fields.append(String(token))
            rest = rest.dropFirst(token.count)
        }
        // fields: weekday, month, day, hh:mm:ss, year
        guard let month = months[fields[1].lowercased()],
              let day = Int(fields[2]),
              let year = Int(fields[4])
        else { return nil }
        let clock = fields[3].split(separator: ":").compactMap { Int($0) }
        guard clock.count == 3 else { return nil }
        var comps = DateComponents()
        comps.year = year; comps.month = month; comps.day = day
        comps.hour = clock[0]; comps.minute = clock[1]; comps.second = clock[2]
        guard let start = calendar.date(from: comps) else { return nil }
        let command = rest.drop(while: { $0 == " " || $0 == "\t" }).trimmingCharacters(in: .whitespaces)
        return LiveProcessInfo(startTime: start, command: command)
    }
}

// MARK: Decision (pure)

enum OrphanDecision {
    /// Max difference between the recorded and the live start time. `ps`
    /// reports whole seconds (and on Linux derives them from boot time), our
    /// record is taken right after `run()` returns.
    static let startTimeTolerance: TimeInterval = 5

    /// Binary names we ever spawn for a download (script yt-dlp runs as python*).
    static func isDownloadTool(executableName: String) -> Bool {
        let name = executableName.lowercased()
        return name.hasPrefix("yt-dlp") || name.hasPrefix("python")
            || name.hasPrefix("ffmpeg") || name.hasPrefix("ffprobe")
    }

    /// True only when `record` still describes `live`: the pid is alive, runs a
    /// download tool and started within 5 s of the record. Anything else is a
    /// recycled pid (or a process that already ended) and must be left alone.
    /// `now` is accepted for call-site symmetry and future use; the decision
    /// itself is clock-independent so a clock change cannot cause a wrong kill.
    static func shouldKill(record: ActiveProcessRecord, live: LiveProcessInfo?, now: Date = Date()) -> Bool {
        guard let live, record.pid > 1 else { return false }
        guard isDownloadTool(executableName: live.executableName) else { return false }
        return abs(live.startTime.timeIntervalSince(record.startTime)) <= startTimeTolerance
    }
}

// MARK: Reaper

enum ProcessReaper {
    /// Kills the process tree of every stored record that still matches a live
    /// process, then clears the store. Returns the pids that were killed.
    /// Run at launch before downloads resume; blocks (≤ ~2.5 s per orphan)
    /// until they are gone so the resumed yt-dlp cannot race them.
    ///
    /// `terminate` defaults to a synchronous tree kill; tests inject a fake.
    @discardableResult
    static func reapOrphans(
        store: ActiveProcessStore = .shared,
        inspector: LiveProcessInspector = PsProcessInspector(),
        terminate: (pid_t) -> Void = { ShellRunner.terminateTreeAndWait(pid: $0, timeout: 2) },
        now: Date = Date()
    ) -> [pid_t] {
        var killed: [pid_t] = []
        for record in store.all() {
            let live = inspector.inspect(pid: record.pid)
            if OrphanDecision.shouldKill(record: record, live: live, now: now) {
                AppLogger.info("ProcessReaper: killing orphan \(record.executable) pid \(record.pid) (\(record.outputPath))")
                terminate(record.pid)
                killed.append(record.pid)
            }
        }
        store.removeAll()
        return killed
    }
}
