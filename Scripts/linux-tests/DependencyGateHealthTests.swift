import Foundation

// Dependency status -> download gate (PLAN W5b, SD-10, SD-17):
//  * `gateHealth(checked:)`: unknown never blocks, only yt-dlp / ffmpeg can block;
//  * Python probing never runs the Xcode CLT stub and skips python for a
//    standalone yt-dlp;
//  * `AppState.applyDependencyStatus` / `refreshLibraryFolderAvailability`
//    really drive the gate, and `downloadGatePayload()` carries the counters.

private func dghTempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lt-dgh-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private final class DGHClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ d: Date) { current = d }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
}

private let dghUTC: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

@MainActor
func runDependencyGateHealthTests() async {

    // ---- gate health mapping ------------------------------------------------------
    suite("DependencyStatus.gateHealth: unchecked is unknown and never blocks")
    checkEqual(DependencyStatus().gateHealth(checked: false), .unknown, "all-false default must not block")
    checkEqual(DependencyStatus(python3: true, ytDlp: true, ffmpeg: true).gateHealth(checked: false), .unknown)

    suite("DependencyStatus.gateHealth: only yt-dlp and ffmpeg block")
    checkEqual(DependencyStatus(python3: true, ytDlp: true, ffmpeg: true, ffprobe: true).gateHealth(checked: true), .ok)
    checkEqual(DependencyStatus(python3: false, ytDlp: true, ffmpeg: true, ffprobe: false).gateHealth(checked: true), .ok,
               "python3 and ffprobe are not required to download")
    checkEqual(DependencyStatus(python3: true, ytDlp: false, ffmpeg: true).gateHealth(checked: true), .missing(["yt-dlp"]))
    checkEqual(DependencyStatus(python3: true, ytDlp: true, ffmpeg: false).gateHealth(checked: true), .missing(["ffmpeg"]))
    checkEqual(DependencyStatus().gateHealth(checked: true), .missing(["yt-dlp", "ffmpeg"]),
               "checked + nothing found lists exactly the two blocking tools, never Python 3")
    let nothing = DependencyStatus().gateHealth(checked: true)
    if case .missing(let names) = nothing {
        check(!names.contains("Python 3") && !names.contains("python3") && !names.contains("ffprobe"))
    } else { check(false, "expected .missing") }

    // ---- python probing (never the CLT stub) --------------------------------------
    suite("PythonProbe.plan")
    checkEqual(PythonProbe.plan(ytDlpIsStandalone: true, resolvedPath: "/usr/bin/python3", commandLineToolsInstalled: false),
               .skipNotRequired, "standalone yt-dlp: do not even look")
    checkEqual(PythonProbe.plan(ytDlpIsStandalone: false, resolvedPath: "/usr/bin/python3", commandLineToolsInstalled: false),
               .skipStubOnly, "the stub without CLT must never be run (it opens the installer dialog)")
    checkEqual(PythonProbe.plan(ytDlpIsStandalone: false, resolvedPath: "/usr/bin/python3", commandLineToolsInstalled: true),
               .run(path: "/usr/bin/python3"))
    checkEqual(PythonProbe.plan(ytDlpIsStandalone: false, resolvedPath: "/opt/homebrew/bin/python3", commandLineToolsInstalled: false),
               .run(path: "/opt/homebrew/bin/python3"), "a real interpreter is fine without CLT")
    checkEqual(PythonProbe.plan(ytDlpIsStandalone: false, resolvedPath: nil, commandLineToolsInstalled: true), .notFound)
    checkEqual(PythonProbe.plan(ytDlpIsStandalone: false, resolvedPath: "", commandLineToolsInstalled: true), .notFound)

    suite("PythonProbe.isStandaloneExecutable")
    check(!PythonProbe.isStandaloneExecutable(headBytes: Data("#!/usr/bin/env python3".utf8)), "script needs python")
    check(PythonProbe.isStandaloneExecutable(headBytes: Data([0xCF, 0xFA, 0xED, 0xFE])), "Mach-O")
    check(PythonProbe.isStandaloneExecutable(headBytes: Data([0x7F, 0x45, 0x4C, 0x46])), "ELF")
    check(!PythonProbe.isStandaloneExecutable(headBytes: Data()), "unreadable => assume it needs python")
    check(!PythonProbe.isStandaloneExecutable(headBytes: Data([0x23])))

    suite("PythonProbe.commandLineToolsInstalled uses file existence only")
    var asked: [String] = []
    check(!PythonProbe.commandLineToolsInstalled(fileExists: { asked.append($0); return false }))
    check(asked.contains("/Library/Developer/CommandLineTools/usr/bin/python3"))
    check(PythonProbe.commandLineToolsInstalled(fileExists: { $0 == "/Library/Developer/CommandLineTools/usr/bin/python3" }))
    check(PythonProbe.commandLineToolsInstalled(fileExists: { $0.hasPrefix("/Applications/Xcode.app") }))

    // ---- AppState drives the gate --------------------------------------------------
    let dir = dghTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = DatabaseService(path: dir.appendingPathComponent("library.sqlite").path,
                             backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true))
    let suiteName = "lt.test.dgh.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let clock = DGHClock(dghUTC.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12))!)
    let gate = DownloadGate(now: { clock.now }, calendar: { dghUTC }, graceSeconds: 120, heartbeat: 60)
    let appState = AppState(library: LibraryStore(database: db, userDefaults: defaults), downloadGate: gate)
    appState.setup()
    await appState.library.load()

    var settings = AppSettings()
    settings.downloadScheduleEnabled = false      // gate is open at any hour
    settings.downloadFolderPath = dir.appendingPathComponent("library").path
    try? FileManager.default.createDirectory(atPath: settings.downloadFolderPath ?? "", withIntermediateDirectories: true)
    appState.settings = settings
    gate.configure(settings: settings)
    if case .open = gate.evaluateNow() {} else { check(false, "baseline: schedule off => open, got \(gate.evaluateNow())") }

    suite("applyDependencyStatus feeds the gate")
    appState.applyDependencyStatus(DependencyStatus(), checked: false)
    check(!appState.dependenciesChecked)
    if case .open = gate.evaluateNow() {} else { check(false, "unchecked must not block: \(gate.evaluateNow())") }

    appState.applyDependencyStatus(DependencyStatus(python3: true, ytDlp: false, ffmpeg: true), checked: true)
    check(appState.dependenciesChecked)
    checkEqual(gate.evaluateNow(), .pausedDependencies(missing: ["yt-dlp"]))
    checkEqual(appState.dependencyStatus.ytDlp, false, "status stored on AppState too")

    appState.applyDependencyStatus(DependencyStatus(python3: false, ytDlp: true, ffmpeg: true), checked: true)
    if case .open = gate.evaluateNow() {} else { check(false, "python3 alone must not block: \(gate.evaluateNow())") }

    appState.applyDependencyStatus(DependencyStatus(python3: true, ytDlp: false, ffmpeg: false), checked: false)
    if case .open = gate.evaluateNow() {} else { check(false, "checked:false overrides a missing status: \(gate.evaluateNow())") }

    suite("plain assignment of dependencyStatus (older call sites) also reaches the gate")
    appState.dependencyStatus = DependencyStatus(python3: true, ytDlp: true, ffmpeg: false)
    check(appState.dependenciesChecked)
    checkEqual(gate.evaluateNow(), .pausedDependencies(missing: ["ffmpeg"]))
    appState.dependencyStatus = DependencyStatus(python3: true, ytDlp: true, ffmpeg: true)
    if case .open = gate.evaluateNow() {} else { check(false, "all present => open: \(gate.evaluateNow())") }

    suite("refreshLibraryFolderAvailability feeds the gate")
    appState.settings.downloadFolderPath = dir.appendingPathComponent("not-mounted").path
    check(!appState.refreshLibraryFolderAvailability())
    checkEqual(gate.evaluateNow(), .pausedLibraryUnavailable)
    appState.settings.downloadFolderPath = dir.appendingPathComponent("library").path
    check(appState.refreshLibraryFolderAvailability())
    if case .open = gate.evaluateNow() {} else { check(false, "folder back => open: \(gate.evaluateNow())") }

    suite("downloadGatePayload carries the wire-contract fields")
    var payload = appState.downloadGatePayload()
    checkEqual(payload["kind"] as? String ?? "", "open")
    check(payload["pending"] as? Int == 0 && payload["active"] as? Int == 0 && payload["failed"] as? Int == 0)
    check(payload["scheduleEnabled"] as? Bool == false)
    check(payload["volumeName"] as? String == "library", "plain folder: last path component, got \(String(describing: payload["volumeName"]))")

    let channel = Channel(displayName: "Src", type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa", folderName: "src")
    appState.addChannel(channel)
    var failed = Video(channelId: channel.id, youtubeVideoId: "failedAAAAA", title: "f", downloadState: .error)
    failed.downloadErrorKind = DownloadFailureKind.permanent.rawValue
    appState.addVideo(failed)
    payload = appState.downloadGatePayload()
    check(payload["failed"] as? Int == 1, "failed counter from the videos, got \(String(describing: payload["failed"]))")

    appState.applyDependencyStatus(DependencyStatus(python3: true, ytDlp: false, ffmpeg: true), checked: true)
    payload = appState.downloadGatePayload()
    checkEqual(payload["kind"] as? String ?? "", "dependencies")
    check((payload["missing"] as? [String]) == ["yt-dlp"], "missing list in the payload")

    suite("volume name")
    checkEqual(AppState.volumeName(forLibraryRoot: "/Volumes/Backup Drive/LocalTube", available: false), "Backup Drive")
    checkEqual(AppState.volumeName(forLibraryRoot: "/Volumes/Backup Drive/LocalTube", available: true), "Backup Drive")
    checkEqual(AppState.volumeName(forLibraryRoot: "/Users/me/Movies/LocalTube", available: false), "LocalTube")
    appState.settings.downloadFolderPath = "/Volumes/Seagate/LocalTube"
    appState.libraryFolderAvailable = false
    checkEqual(appState.libraryVolumeName ?? "", "Seagate", "name stays available while the drive is unplugged")

    await appState.library.flushPersistence()
}
