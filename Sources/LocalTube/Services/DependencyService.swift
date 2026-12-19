import Foundation
import Observation

// MARK: - Dependency Status

struct DependencyStatus: Sendable, Equatable {
    var python3: Bool = false
    var ytDlp: Bool = false
    var ffmpeg: Bool = false
    /// Recommended, not required: ships with ffmpeg on Homebrew. Without it the
    /// engine validates downloads structurally (size + container header, see
    /// `MediaValidator.structuralVerdict`), logs a warning and still marks the
    /// video ready, as 1.0.37 did. It never blocks or fails a download.
    var ffprobe: Bool = false
    /// `yt-dlp --version` ("2026.11.30"), nil when the tool is missing or did
    /// not answer in time. Shown to the parent (Settings): an old downloader is
    /// the usual reason YouTube downloads and checks start failing.
    var ytDlpVersion: String?

    var allSatisfied: Bool { python3 && ytDlp && ffmpeg }

    /// Tools worth installing but not needed to download (shown as a warning,
    /// never as "missing", never part of the gate).
    var recommendedMissingNames: [String] { ffprobe ? [] : ["ffprobe"] }

    var missingNames: [String] {
        var missing: [String] = []
        if !python3 { missing.append("Python 3") }
        if !ytDlp { missing.append("yt-dlp") }
        if !ffmpeg { missing.append("ffmpeg") }
        return missing
    }

    /// What the download gate may conclude from this status (PLAN D1, SD-10).
    ///
    ///  * `.unknown` when the tools were never checked (`checkDepsOnLaunch`
    ///    off): an all-false default status must NOT block downloads forever.
    ///  * `.missing` lists ONLY tools the pipeline cannot run without:
    ///    yt-dlp and ffmpeg. Never python3 (a standalone yt-dlp does not need
    ///    it and a Mac without it would otherwise never download), never
    ///    ffprobe (recommended, see `ffprobe`) and never anything cosmetic.
    func gateHealth(checked: Bool) -> DependencyHealth {
        guard checked else { return .unknown }
        var missing: [String] = []
        if !ytDlp { missing.append("yt-dlp") }
        if !ffmpeg { missing.append("ffmpeg") }
        return missing.isEmpty ? .ok : .missing(missing)
    }
}

// MARK: - Tool health (CG-2)
//
// yt-dlp needs updating every few weeks. The parent sees the installed version
// and, once it is old, a plain instruction. The parsing and the "did the tools
// move?" decision are pure so they are unit-tested on Linux
// (Scripts/linux-tests/UIToolHealthTests.swift).

enum YtDlpVersion {
    /// The version out of `yt-dlp --version` output: the first non-empty line,
    /// which must start with the `YYYY.MM.DD` release date (nightly builds
    /// append `.HHMMSS`). Anything else (a warning, an error text, an empty
    /// answer) is nil, never shown to the parent as a version.
    static func parse(_ output: String) -> String? {
        let line = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        guard let line, line.utf8.count <= 40, releaseDate(of: line) != nil else { return nil }
        return line
    }

    /// The release date encoded in a version string, as year/month/day.
    static func releaseDate(of version: String) -> (year: Int, month: Int, day: Int)? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count >= 2,
              let y = Int(parts[0]), let m = Int(parts[1]),
              let d = Int(parts[2].prefix(2)),
              (2000...2100).contains(y), (1...12).contains(m), (1...31).contains(d) else { return nil }
        return (y, m, d)
    }

    /// Whole days between the release date and `now` (UTC calendar days, so a
    /// time zone cannot move it); nil for an unreadable version. Negative for
    /// a version dated in the future (clock skew): callers treat it as fresh.
    static func ageDays(version: String, now: Date) -> Int? {
        guard let (y, m, d) = releaseDate(of: version) else { return nil }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .current
        guard let released = utc.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
        return utc.dateComponents([.day], from: released, to: now).day
    }
}

/// Where the tools were found by a dependency check.
struct DependencyToolPaths: Equatable, Sendable {
    var ytDlp: String?
    var ffmpeg: String?
    var ffprobe: String?

    /// `ShellRunner` caches resolved binary paths. A check that finds a tool
    /// somewhere else (or finds, or loses, one) must make the next spawn look
    /// again; an unchanged answer keeps the cache. The first check ever has
    /// nothing to compare with and clears, which is harmless.
    static func cacheIsStale(previous: DependencyToolPaths?, current: DependencyToolPaths) -> Bool {
        previous != current
    }
}

extension DependencyStatus {
    /// The `dependencyStatus` object of the wire contract. Old keys unchanged;
    /// `ytDlpVersion` is always present (null when unknown) so the WebUI's
    /// merge never keeps a version after the tool is gone.
    var bridgePayload: [String: Any] {
        var payload: [String: Any] = ["ytDlp": ytDlp, "ffmpeg": ffmpeg]
        if let version = ytDlpVersion {
            payload["ytDlpVersion"] = version
        } else {
            payload["ytDlpVersion"] = NSNull()
        }
        return payload
    }
}

// MARK: - Python probing (SD-17)
//
// `/usr/bin/python3` on a Mac without the Xcode Command Line Tools is a stub
// that, when RUN, raises the "install the command line developer tools"
// dialog. The old check ran it unconditionally at launch. The decision of
// whether running it is safe is a pure function so it can be tested.

enum PythonCheckPlan: Equatable, Sendable {
    /// yt-dlp is a standalone executable: python is not needed, do not look.
    case skipNotRequired
    /// Only the CLT stub exists and the tools are not installed: running it
    /// would pop the install dialog. Report "no python" without running.
    case skipStubOnly
    /// A real interpreter: `<path> --version` is safe.
    case run(path: String)
    /// Nothing found at all.
    case notFound
}

enum PythonProbe {
    /// The macOS shim that triggers the CLT installer when no tools are present.
    static let systemStubPath = "/usr/bin/python3"

    static func plan(ytDlpIsStandalone: Bool,
                     resolvedPath: String?,
                     commandLineToolsInstalled: Bool) -> PythonCheckPlan {
        if ytDlpIsStandalone { return .skipNotRequired }
        guard let path = resolvedPath, !path.isEmpty else { return .notFound }
        if path == systemStubPath && !commandLineToolsInstalled { return .skipStubOnly }
        return .run(path: path)
    }

    /// True when the first bytes are NOT a `#!` script header, i.e. the file
    /// is a compiled/zipapp-free binary (Mach-O/ELF) that carries its own
    /// interpreter. A Homebrew or pip yt-dlp is a `#!` script and needs python.
    static func isStandaloneExecutable(headBytes: Data) -> Bool {
        guard headBytes.count >= 2 else { return false }
        let b = [UInt8](headBytes.prefix(2))
        return !(b[0] == 0x23 && b[1] == 0x21)   // "#!"
    }

    /// Developer tools whose presence makes `/usr/bin/python3` a working
    /// forwarder instead of an installer prompt.
    static func commandLineToolsInstalled(fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
        [
            "/Library/Developer/CommandLineTools/usr/bin/python3",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/python3",
        ].contains(where: fileExists)
    }
}

// MARK: - Dependency Service

@Observable
@MainActor
final class DependencyService {
    var status = DependencyStatus()
    var isChecking = false
    var isInstalling = false
    var installLog: [String] = []
    var installError: String?
    /// Paths the previous check found (see `DependencyToolPaths.cacheIsStale`).
    @ObservationIgnored private var lastToolPaths: DependencyToolPaths?

    // MARK: - Check

    /// Looks for the tools. Never runs `/usr/bin/python3` unless the Command
    /// Line Tools are installed (SD-17), and never runs python at all when
    /// yt-dlp is a standalone binary. The caller feeds the result to
    /// `AppState.applyDependencyStatus(_:checked:)`.
    func checkAll() async {
        isChecking = true
        defer { isChecking = false }

        async let ytPath = resolveTool("yt-dlp")
        async let ffPath = resolveTool("ffmpeg")
        async let fpPath = resolveTool("ffprobe")
        let (yt, ff, fp) = await (ytPath, ffPath, fpPath)
        async let version = probeYtDlpVersion(path: yt)
        let py = await checkPython3(ytDlpPath: yt)
        let ytVersion = await version

        status = DependencyStatus(python3: py, ytDlp: yt != nil, ffmpeg: ff != nil, ffprobe: fp != nil,
                                  ytDlpVersion: ytVersion)
        // A tool that moved (brew upgrade, a new prefix) must not keep being
        // launched from a cached old path.
        let paths = DependencyToolPaths(ytDlp: yt, ffmpeg: ff, ffprobe: fp)
        if DependencyToolPaths.cacheIsStale(previous: lastToolPaths, current: paths) {
            ShellRunner.clearBinaryCache()
        }
        lastToolPaths = paths
        AppLogger.info("DependencyService: python3=\(py) yt-dlp=\(yt != nil) (\(ytVersion ?? "version unknown")) ffmpeg=\(ff != nil) ffprobe=\(fp != nil)")
    }

    // MARK: - Install

    func installMissing() async {
        isInstalling = true
        installLog = []
        installError = nil
        defer { isInstalling = false }

        // C3 fix: Require Homebrew to be pre-installed instead of downloading
        // and piping arbitrary scripts through bash with no integrity check.
        let brewPath = await ShellRunner.which("brew")
        guard let brewPath else {
            installError = "Homebrew is not installed. Please install it from https://brew.sh and relaunch LocalTube."
            appendLog("ERROR: Homebrew not found.")
            appendLog("Visit https://brew.sh to install Homebrew, then relaunch LocalTube.")
            return
        }

        if !status.python3 {
            await installBrewPackage("python3", brewPath: brewPath)
        }
        if !status.ytDlp {
            await installBrewPackage("yt-dlp", brewPath: brewPath)
        }
        if !status.ffmpeg {
            await installBrewPackage("ffmpeg", brewPath: brewPath)
        }

        // A tool that was missing a moment ago is installed now: forget any
        // cached lookup so the next spawn finds it.
        ShellRunner.clearBinaryCache()
        await checkAll()
    }

    // MARK: - Private

    /// `true` when python is not needed or a safe interpreter answers.
    private func checkPython3(ytDlpPath: String?) async -> Bool {
        var standalone = false
        if let ytDlpPath, let handle = FileHandle(forReadingAtPath: ytDlpPath) {
            let head = handle.readData(ofLength: 2)
            try? handle.close()
            standalone = PythonProbe.isStandaloneExecutable(headBytes: head)
        }
        var resolved: String?
        if !standalone {
            resolved = await ShellRunner.which("python3")
            if resolved == nil {
                resolved = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
                    .first { FileManager.default.isExecutableFile(atPath: $0) }
            }
        }
        switch PythonProbe.plan(ytDlpIsStandalone: standalone,
                                resolvedPath: resolved,
                                commandLineToolsInstalled: PythonProbe.commandLineToolsInstalled()) {
        case .skipNotRequired:
            return true      // not needed: nothing is missing
        case .skipStubOnly, .notFound:
            return false
        case .run(let path):
            if let output = try? await ShellRunner.run(path, args: ["--version"], timeout: 15, background: true) {
                return output.contains("Python 3")
            }
            return false
        }
    }

    /// `yt-dlp --version`, background priority, 5 s. nil when yt-dlp is
    /// missing, slow to start or answers with something that is not a version.
    private func probeYtDlpVersion(path: String?) async -> String? {
        guard let path else { return nil }
        guard let output = try? await ShellRunner.run(path, args: ["--ignore-config", "--version"],
                                                      timeout: 5, background: true) else { return nil }
        return YtDlpVersion.parse(output)
    }

    /// Absolute path of a tool: the usual Homebrew locations first, then `which`.
    private func resolveTool(_ name: String) async -> String? {
        for dir in ["/opt/homebrew/bin", "/usr/local/bin"] {
            let path = dir + "/" + name
            if FileManager.default.fileExists(atPath: path) { return path }
        }
        return await ShellRunner.which(name)
    }

    private func installBrewPackage(_ name: String, brewPath: String) async {
        appendLog("Installing \(name) via Homebrew...")
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            _ = ShellRunner.stream(brewPath, args: ["install", name]) { [weak self] line in
                Task { @MainActor [weak self] in self?.appendLog(line) }
            } onCompletion: { [weak self] code in
                Task { @MainActor [weak self] in
                    if code != 0 {
                        self?.installError = "Failed to install \(name)"
                    } else {
                        self?.appendLog("✅ \(name) installed.")
                    }
                    cont.resume()
                }
            }
        }
    }

    private func appendLog(_ line: String) {
        guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        installLog.append(line)
        // Keep log from growing too large
        if installLog.count > 500 {
            installLog.removeFirst(100)
        }
    }
}
