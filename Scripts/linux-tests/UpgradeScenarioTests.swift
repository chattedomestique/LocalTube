import Foundation
import SQLite3
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// FIRST LAUNCH OF THIS BUILD OVER A 1.0.37 LIBRARY.
//
// What the installed 1.0.37 wrote is rebuilt faithfully, then this build's real
// launch-time code runs over it:
//   * a v9 database made by the REAL migrations 1-9 (DatabaseService with
//     migrateUpTo: 9), videos inserted with the old 14-column INSERT, rows in
//     every download state, source + custom channels, profiles, favourites,
//     playlists;
//   * a library folder laid out by the OLD naming scheme (`<slug(title)>-<uuid8>
//     .mp4`, yt-dlp's `.fNNN.<ext>.part` fragments, thumbnails named
//     `<video uuid>.jpg`), the slugs produced by 1.0.37's own `slugified()`
//     (copied verbatim below, because this build changed that function);
//   * a settings blob with only the five keys 1.0.37 knew.
// Then, in AppDelegate's order: open + migrate (backup first), load, heal,
// classify legacy failures, verify (which adopts finished downloads), resume.
// With the gate closed (noon) nothing may spawn; with it open (23:30) a fake
// yt-dlp records the `-o` path it is given, which must be the old-scheme base
// so the old `.part` fragments are resumed instead of orphaned.

// MARK: - 1.0.37's slugify, verbatim (this build changed String.slugified())

private func upgOldSlug(_ s: String) -> String {
    let decomposed = s.applyingTransform(.toLatin, reverse: false)?.applyingTransform(.stripCombiningMarks, reverse: false) ?? s
    let lowered = decomposed.lowercased()
    let cleaned = lowered.unicodeScalars
        .map { CharacterSet.alphanumerics.contains($0) ? Character($0) : Character("-") }
        .map { String($0) }
        .joined()
    let collapsed = cleaned
        .components(separatedBy: "-")
        .filter { !$0.isEmpty }
        .joined(separator: "-")
    let maxLen = 50
    if collapsed.count > maxLen { return String(collapsed.prefix(maxLen)) }
    return collapsed.isEmpty ? "channel" : collapsed
}

// MARK: - helpers

private func upgTempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lt-upg-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func upgFindTool(_ name: String) -> String? {
    ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        .map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

private let upgUTC: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

private func upgDate(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    upgUTC.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

private final class UPGClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ d: Date) { current = d }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func set(_ d: Date) { lock.lock(); current = d; lock.unlock() }
}

private func upgWrite(_ path: String, bytes: Int, fill: UInt8 = 0x41) {
    try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    _ = FileManager.default.createFile(atPath: path, contents: Data(repeating: fill, count: bytes))
}

private func upgExists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

private func upgRawOpen(_ path: String) -> OpaquePointer? {
    var h: OpaquePointer?
    guard sqlite3_open(path, &h) == SQLITE_OK else { return nil }
    sqlite3_exec(h, "PRAGMA foreign_keys=ON;", nil, nil, nil)
    return h
}

@discardableResult
private func upgExec(_ db: OpaquePointer, _ sql: String) -> Bool {
    var err: UnsafeMutablePointer<CChar>?
    let rc = sqlite3_exec(db, sql, nil, nil, &err)
    if rc != SQLITE_OK {
        print("  upgExec error: \(err.map { String(cString: $0) } ?? "?") for: \(sql.prefix(120))")
        sqlite3_free(err)
    }
    return rc == SQLITE_OK
}

private func upgScalar(_ db: OpaquePointer, _ sql: String) -> Int {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return -1 }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
    return Int(sqlite3_column_int64(stmt, 0))
}

private func upgSQLQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }

/// The 1.0.37 INSERT: exactly the 14 columns it knew, nothing else.
private func upgOldVideoInsert(
    id: UUID, channel: UUID, ytId: String, title: String, path: String = "", thumb: String = "",
    state: String, progress: Double = 0, error: String? = nil, sort: Int, downloadedAt: Double = 1_790_000_000
) -> String {
    """
    INSERT INTO videos (id, channel_id, youtube_video_id, title, local_file_path, thumbnail_path,
        downloaded_at, duration_seconds, resume_position_seconds, download_state, download_progress,
        download_error, sort_order, thumbnail_version)
    VALUES (\(upgSQLQuote(id.uuidString)), \(upgSQLQuote(channel.uuidString)), \(upgSQLQuote(ytId)), \(upgSQLQuote(title)),
        \(upgSQLQuote(path)), \(upgSQLQuote(thumb)), \(downloadedAt), 0, 0, \(upgSQLQuote(state)), \(progress),
        \(error.map(upgSQLQuote) ?? "NULL"), \(sort), 1);
    """
}

/// A fake yt-dlp that logs the `-o` path it was given and then behaves like a
/// download that waits for `$CTL/finish` (copies a real mp4 to `-o`).
private let upgFakeYtDlp = #"""
#!/bin/bash
CTL="__CTL__"
title=""
out=""
prev=""
for a in "$@"; do
  [ "$a" = "--skip-download" ] && title=1
  [ "$prev" = "-o" ] && out="$a"
  prev="$a"
done
if [ -n "$title" ]; then
  echo "title" >> "$CTL/titles.log"
  echo "Fake Title"
  sleep 0.3
  exit 0
fi
echo "$out" >> "$CTL/starts.log"
printf '[download]  60.0%% of 10.00MiB at 1.00MiB/s ETA 00:05\n'
while [ ! -f "$CTL/finish" ]; do sleep 0.05; done
cp "$CTL/sample.mp4" "$out"
printf '[download] 100%% of 10.00MiB in 00:01\n'
sleep 0.3
exit 0
"""#

// @MainActor: the polled closures read the main-actor library, and a poll from the
// global executor raced the engine's own writes (a rare dictionary-iteration crash).
@MainActor
private func upgWait(_ timeout: TimeInterval = 30, _ cond: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if cond() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return cond()
}

// MARK: - the scenario

@MainActor
func runUpgradeScenarioTests() async {
    guard let ffmpeg = upgFindTool("ffmpeg"), upgFindTool("ffprobe") != nil,
          FileManager.default.isExecutableFile(atPath: "/bin/bash") else {
        print("  skipped: UpgradeScenarioTests need ffmpeg, ffprobe and /bin/bash")
        return
    }
    let dir = upgTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sample = dir.appendingPathComponent("sample.mp4").path
    do {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-nostdin", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=640x360:rate=25",
                       "-f", "lavfi", "-i", "sine=frequency=440", "-t", "3", "-c:v", "libx264", "-preset", "ultrafast",
                       "-b:v", "600k", "-c:a", "aac", "-shortest", sample]
        p.standardInput = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
    } catch {}
    guard let sz = (try? FileManager.default.attributesOfItem(atPath: sample))?[.size] as? NSNumber, sz.int64Value > 70_000 else {
        print("  skipped: could not generate the sample mp4")
        return
    }

    // ============================================================================
    // 1. What 1.0.37 left behind
    // ============================================================================
    suite("upgrade: build a genuine 1.0.37 (v9) library on disk")
    let root = dir.appendingPathComponent("library").path
    let dbPath = dir.appendingPathComponent("library.sqlite").path
    let backups = dir.appendingPathComponent("backups", isDirectory: true)
    let ctl = dir.appendingPathComponent("ctl").path
    try? FileManager.default.createDirectory(atPath: ctl, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    try? FileManager.default.copyItem(atPath: sample, toPath: ctl + "/sample.mp4")
    let script = dir.appendingPathComponent("fake-yt-dlp").path
    try? upgFakeYtDlp.replacingOccurrences(of: "__CTL__", with: ctl).write(toFile: script, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)

    let source = Channel(displayName: "Peppa Pig", type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa",
                         folderName: "peppa-pig", sortOrder: 0, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    let custom = Channel(displayName: "Family", type: .custom, folderName: "family", sortOrder: 1,
                         createdAt: Date(timeIntervalSince1970: 1_700_000_100))
    let sVideos = source.videosPath(rootFolder: root), sThumbs = source.thumbnailsPath(rootFolder: root)
    let cVideos = custom.videosPath(rootFolder: root), cThumbs = custom.thumbnailsPath(rootFolder: root)

    // Titles chosen to stress the old slug: emoji, non-latin, punctuation, >50 chars.
    let readyTitles = ["Peppa Pig - Muddy Puddles! 🐷 (Full Episode)", "Zażółć gęślą jaźń", "ありがとう 日本語のタイトル"]
    let readyIds = readyTitles.map { _ in UUID() }
    let downloading1 = UUID()    // killed mid-download: only .fNNN .part fragments on disk
    let downloading2 = UUID()    // killed right after yt-dlp wrote the final file, DB never saw "ready"
    let queued = (0..<3).map { _ in UUID() }
    let twoBases = UUID()        // title fetch failed once -> two different old bases for one video
    let customReady = UUID(), customQueued = UUID()

    let long = "A very long title that goes on and on and on and on and on and on and more words"
    let errorRows: [(UUID, String)] = [
        (UUID(), "Process exited 1: [youtube] aaaaaaaaaaa: Video unavailable"),
        (UUID(), "Process exited 1: [youtube] bbbbbbbbbbb: Private video. Sign in if you've been granted access to this video"),
        (UUID(), "Process exited 1: [youtube] ccccccccccc: Sign in to confirm you’re not a bot. Use --cookies-from-browser or --cookies for the authentication."),
        (UUID(), "Process exited 1: unable to download video data: HTTP Error 403: Forbidden"),
        (UUID(), "Process produced no output for 600s and was stopped"),
        (UUID(), "Process exited 1: yt-dlp download failed"),
        (UUID(), "Process exited 1: [youtube] ddddddddddd: Requested format is not available. Use --list-formats for a list of available formats"),
        (UUID(), "Failed to launch process: yt-dlp could not be launched (yt-dlp). Check Settings → Dependencies."),
    ]
    let profileId = UUID(), playlistId = UUID()

    do {
        let v9 = DatabaseService(path: dbPath, backupsDirectory: backups, migrateUpTo: 9)
        try await v9.open()
        let v9Version = try await v9.schemaVersion()
        checkEqual(v9Version, 9)
        try await v9.insertChannel(source)
        try await v9.insertChannel(custom)
        try await v9.insertProfile(Profile(id: profileId, name: "Kid", emoji: "🐻", sortOrder: 0))
        try await v9.insertPlaylist(Playlist(id: playlistId, profileId: profileId, name: "Up Next", isSystem: true))
        try await v9.setActivePlaylist(profileId: profileId, playlistId: playlistId)
        try await v9.setProfileChannels(profileId: profileId, channelIds: [source.id])
        await v9.close()
    } catch { check(false, "v9 setup failed: \(error)") }

    var sort = 0
    func nextSort() -> Int { sort += 1; return sort }
    var rawSQL = ""
    for (i, title) in readyTitles.enumerated() {
        let id = readyIds[i]
        let name = "\(upgOldSlug(title))-\(OutputNaming.uuid8(of: id)).mp4"
        let path = sVideos + "/" + name
        try? FileManager.default.createDirectory(atPath: sVideos, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(atPath: sample, toPath: path)
        let thumb = sThumbs + "/\(id.uuidString).jpg"
        upgWrite(thumb, bytes: 2000)
        rawSQL += upgOldVideoInsert(id: id, channel: source.id, ytId: String(format: "ready%06d", i), title: title,
                                    path: path, thumb: thumb, state: "ready", progress: 1, sort: nextSort())
    }
    // downloading #1: fragments of the old scheme, DB local_file_path empty (1.0.37 never persisted it at start)
    let d1Title = "Bluey S01E02 \"Hide & Seek\""
    let d1Base = "\(upgOldSlug(d1Title))-\(OutputNaming.uuid8(of: downloading1))"
    upgWrite(sVideos + "/\(d1Base).f137.mp4.part", bytes: 4000)
    upgWrite(sVideos + "/\(d1Base).f140.m4a.part", bytes: 1000)
    upgWrite(sVideos + "/\(d1Base).f137.mp4.ytdl", bytes: 50)
    rawSQL += upgOldVideoInsert(id: downloading1, channel: source.id, ytId: "dl1AAAAAAAA", title: d1Title, state: "downloading", sort: nextSort())
    // downloading #2: finished file on disk, DB still says downloading
    let d2Title = "Cocomelon: Wheels on the Bus"
    let d2Final = sVideos + "/\(upgOldSlug(d2Title))-\(OutputNaming.uuid8(of: downloading2)).mp4"
    try? FileManager.default.copyItem(atPath: sample, toPath: d2Final)
    rawSQL += upgOldVideoInsert(id: downloading2, channel: source.id, ytId: "dl2BBBBBBBB", title: d2Title, state: "downloading", sort: nextSort())
    // queued, never started
    for (i, id) in queued.enumerated() {
        rawSQL += upgOldVideoInsert(id: id, channel: source.id, ytId: String(format: "queued%05d", i), title: "Video queued\(i)", state: "queued", sort: nextSort())
    }
    // two old bases for one video (the first attempt's title fetch failed => "video-<id>" slug)
    let tbA = "video-twobases001-\(OutputNaming.uuid8(of: twoBases))"
    let tbB = "\(upgOldSlug(long))-\(OutputNaming.uuid8(of: twoBases))"
    upgWrite(sVideos + "/\(tbA).f137.mp4.part", bytes: 100)
    upgWrite(sVideos + "/\(tbB).f137.mp4.part", bytes: 9000)
    rawSQL += upgOldVideoInsert(id: twoBases, channel: source.id, ytId: "twobases001", title: long, state: "queued", sort: nextSort())
    // legacy failures
    for (i, row) in errorRows.enumerated() {
        rawSQL += upgOldVideoInsert(id: row.0, channel: source.id, ytId: String(format: "err%08d", i), title: "Failed \(i)", state: "error", error: row.1, sort: nextSort())
    }
    // custom channel
    let crName = "\(upgOldSlug("Birthday 2024"))-\(OutputNaming.uuid8(of: customReady)).mp4"
    try? FileManager.default.createDirectory(atPath: cVideos, withIntermediateDirectories: true)
    try? FileManager.default.copyItem(atPath: sample, toPath: cVideos + "/" + crName)
    rawSQL += upgOldVideoInsert(id: customReady, channel: custom.id, ytId: "customready", title: "Birthday 2024", path: cVideos + "/" + crName,
                                thumb: "", state: "ready", progress: 1, sort: nextSort())
    rawSQL += upgOldVideoInsert(id: customQueued, channel: custom.id, ytId: "customqueue", title: "Video customqueue", state: "queued", sort: nextSort())
    rawSQL += "INSERT INTO playlist_videos (playlist_id, video_id, sort_order, added_at) VALUES (\(upgSQLQuote(playlistId.uuidString)), \(upgSQLQuote(readyIds[0].uuidString)), 0, 1);"
    rawSQL += "INSERT INTO profile_favorites (profile_id, video_id, created_at) VALUES (\(upgSQLQuote(profileId.uuidString)), \(upgSQLQuote(readyIds[1].uuidString)), 1);"
    if let raw = upgRawOpen(dbPath) {
        check(upgExec(raw, rawSQL), "legacy rows inserted with 1.0.37's 14-column INSERT")
        checkEqual(upgScalar(raw, "PRAGMA user_version;"), 9)
        checkEqual(upgScalar(raw, "SELECT count(*) FROM videos;"), 3 + 2 + 3 + 1 + errorRows.count + 2)
        sqlite3_close(raw)
    } else { check(false, "raw open") }

    // The settings blob 1.0.37 saved (five keys, nothing else).
    let legacySettings = """
    {"downloadFolderPath":"\(root)","editorAutoLockMinutes":10,"checkDepsOnLaunch":true,"downloadQuality":"best","knownLibraryRoots":["\(root)"]}
    """

    // ============================================================================
    // 2. First launch of THIS build
    // ============================================================================
    suite("upgrade: first launch at noon (window closed) — migrate, heal, classify, verify, resume")
    let clock = UPGClock(upgDate(18, 12, 0))
    let suiteName = "lt.test.upg.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let db = DatabaseService(path: dbPath, backupsDirectory: backups)
    let gate = DownloadGate(now: { clock.now }, calendar: { upgUTC }, graceSeconds: 120, heartbeat: 60)
    let appState = AppState(library: LibraryStore(database: db, userDefaults: defaults), downloadGate: gate)
    let service = appState.downloadService

    guard let decoded = try? JSONDecoder().decode(AppSettings.self, from: Data(legacySettings.utf8)) else {
        check(false, "legacy settings blob must decode"); return
    }
    appState.settings = decoded
    checkEqual(decoded.downloadFolderPath ?? "", root, "library folder survives")
    check(decoded.downloadScheduleEnabled, "schedule defaults ON for an upgraded install (deliberate behaviour change)")
    checkEqual(decoded.downloadWindowStartMinute, 23 * 60)
    checkEqual(decoded.downloadWindowEndMinute, 4 * 60)
    check(decoded.keepAwakeWhileQueued)
    checkEqual(decoded.minFreeDiskGB, 5)

    appState.setup()
    service.toolOverrides = DownloadToolOverrides(ytDlp: script, ffprobe: upgFindTool("ffprobe"), ffmpeg: upgFindTool("ffmpeg"))
    service.processStoreOverride = ActiveProcessStore(fileURL: dir.appendingPathComponent("active.json"))
    service.freeBytesProvider = { _ in nil }
    service.clock = { clock.now }
    var events: [DownloadEvent] = []
    service.eventHandler = { events.append($0) }
    appState.refreshLibraryFolderAvailability()
    // AppDelegate's order: bootstrapAppState configures the gate (fails closed
    // until then) BEFORE the launch task loads the library.
    gate.configure(settings: appState.settings)

    await appState.loadLibrary()                      // opens the DB: backup + migration 10 + load + heal
    check(appState.libraryLoadError == nil, "library loads: \(appState.libraryLoadError ?? "")")
    let migratedVersion = (try? await db.schemaVersion()) ?? -1
    checkEqual(migratedVersion, 10, "migrated to v10")

    // backup taken BEFORE the migration, and it really is the v9 file
    let snaps = (try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? []
    let snap = snaps.first { $0.contains("pre-migration-v9") }
    check(snap != nil, "pre-migration-v9 backup exists: \(snaps)")
    if let snap, let raw = upgRawOpen(backups.appendingPathComponent(snap).path) {
        checkEqual(upgScalar(raw, "PRAGMA user_version;"), 9, "backup is the v9 database")
        checkEqual(upgScalar(raw, "SELECT count(*) FROM videos;"), 3 + 2 + 3 + 1 + errorRows.count + 2, "backup holds every video")
        sqlite3_close(raw)
    }

    // everything the old app had is there
    checkEqual(appState.channels.count, 2)
    checkEqual(appState.videosForChannel(source.id).count, 3 + 2 + 3 + 1 + errorRows.count)
    checkEqual(appState.videosForChannel(custom.id).count, 2)
    checkEqual(appState.profiles.count, 1)
    check(appState.profileChannels[profileId]?.contains(source.id) == true, "profile -> channel assignment kept")
    check(appState.profileFavorites[profileId]?.contains(readyIds[1]) == true, "favourite kept")
    check(appState.playlistVideos[playlistId]?.contains(readyIds[0]) == true, "playlist membership kept")
    for id in readyIds { check(appState.videoById(id)?.downloadState == .ready, "ready stays ready") }
    // interrupted downloads: back to queued, nothing lost, nothing reset to error
    for id in [downloading1, downloading2] {
        check(appState.videoById(id)?.downloadState == .queued, "downloading -> queued by heal")
        check(appState.videoById(id)?.downloadError == nil)
    }
    check(appState.videoById(downloading1)?.localFilePath == "", "old row has no reserved path yet")
    // legacy error rows carry no kind yet
    for (id, _) in errorRows { check(appState.videoById(id)?.downloadErrorKind == nil && appState.videoById(id)?.downloadState == .error) }
    check(appState.library.excludedVideoIds.isEmpty, "no tombstones on a fresh upgrade")

    // classify legacy failures
    checkEqual(service.classifyLegacyFailures(), errorRows.count, "every legacy failure classified once")
    checkEqual(service.classifyLegacyFailures(), 0, "idempotent")
    func kindOf(_ i: Int) -> String { appState.videoById(errorRows[i].0)?.downloadErrorKind ?? "nil" }
    checkEqual(kindOf(0), "permanent", "Video unavailable")
    checkEqual(kindOf(1), "permanent", "Private video")
    checkEqual(kindOf(2), "rateLimited", "bot check is never permanent")
    checkEqual(kindOf(3), "rateLimited", "HTTP 403")
    checkEqual(kindOf(4), "transient", "stalled")
    checkEqual(kindOf(5), "transient", "generic")
    checkEqual(kindOf(6), "toolOutdated", "requested format")
    checkEqual(kindOf(7), "environment", "could not be launched")
    for (id, _) in errorRows {
        let v = appState.videoById(id)
        check(v?.nextAttemptAt != nil, "no legacy failure is parked forever by classification")
        check((v?.nextAttemptAt ?? .distantPast) > clock.now, "retry scheduled in the future")
    }

    // verify (adopts finished downloads), at launch order
    let scan = await appState.maintenance.verify(requeueMissing: true)
    checkEqual(scan.missingFiles, 0, "old-scheme ready files are not 'missing'")
    checkEqual(scan.requeued, 0)
    checkEqual(scan.healedPaths, 0, "ready paths need no healing")
    checkEqual(scan.orphanFiles, 0, "old-scheme files and thumbnails are not strays: \(scan.errors)")
    checkEqual(scan.partialFiles, 0, "queued videos' old .part fragments are protected")
    check(!scan.requeueHeld)
    checkEqual(scan.adoptedDownloads, 1, "the finished-but-unrecorded download is adopted")
    check(appState.videoById(downloading2)?.downloadState == .ready, "downloading2 adopted as ready")
    checkEqual(appState.videoById(downloading2)?.localFilePath ?? "", d2Final, "adopted at its OLD-scheme path")
    for id in readyIds { check(appState.videoById(id)?.downloadState == .ready) }
    check(appState.videoById(customReady)?.downloadState == .ready)

    // resume with the window closed: waiting items, no process
    let resumed = await service.resumePendingDownloads()
    checkEqual(resumed, 3 + 1 + 1 + 1, "downloading1 + 3 queued + twoBases + customQueued")
    try? await Task.sleep(nanoseconds: 300_000_000)
    check(!upgExists(ctl + "/starts.log"), "AC-2: nothing spawned outside the window on the first launch")
    check(appState.downloadQueue.allSatisfy { $0.state == .waiting }, "all waiting")
    check(!events.contains { if case .error = $0 { return true } else { return false } }, "no error events/toasts for the new schedule")
    check(!events.contains { if case .paused = $0 { return true } else { return false } })
    let verdict = gate.evaluateNow()
    if case .closedOutsideWindow(let opensAt) = verdict {
        check(opensAt != nil && upgUTC.component(.hour, from: opensAt!) == 23, "payload can tell the parent the window opens at 23:00")
    } else { check(false, "expected closedOutsideWindow, got \(verdict)") }

    // ============================================================================
    // 3. The window opens: old fragments are RESUMED, not orphaned
    // ============================================================================
    suite("upgrade: window opens — the old-scheme base is handed to yt-dlp so .part is resumed")
    clock.set(upgDate(18, 23, 5))
    gate.reevaluate(reason: "test: window opens")
    _ = await upgWait(10) { (try? String(contentsOfFile: ctl + "/starts.log", encoding: .utf8))?.split(separator: "\n").count ?? 0 >= 2 }
    func starts() -> [String] {
        ((try? String(contentsOfFile: ctl + "/starts.log", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    check(starts().count == 2, "maxConcurrent 2: \(starts().count) started")
    let want1 = sVideos + "/\(d1Base).mp4"
    check(starts().contains(want1), "downloading1 resumes at its OLD base \(want1) — got \(starts())")
    // let everything finish, one wave at a time
    FileManager.default.createFile(atPath: ctl + "/finish", contents: Data())
    let allDone = await upgWait(40) {
        ([downloading1, twoBases, customQueued] + queued).allSatisfy { appState.videoById($0)?.downloadState == .ready }
    }
    check(allDone, "everything queued reached ready: \((queued + [downloading1, twoBases, customQueued]).map { appState.videoById($0)?.downloadState.rawValue ?? "?" })")
    let allStarts = starts()
    let wantTwo = sVideos + "/\(tbB).mp4"
    check(allStarts.contains(wantTwo), "two old bases: the bigger .part is the one resumed (\(wantTwo)); got \(allStarts)")
    check(!allStarts.contains(sVideos + "/\(tbA).mp4"), "the 100-byte base is not")
    for id in queued {
        let want = OutputNaming.plannedPath(youtubeId: appState.videoById(id)!.youtubeVideoId, uuid: id, in: sVideos) ?? "?"
        check(allStarts.contains(want), "never-started video gets the new <id>-<uuid8> name")
    }
    let d1 = appState.videoById(downloading1)
    checkEqual(d1?.localFilePath ?? "", want1, "database keeps the old-scheme path of the resumed download")
    checkEqual(d1?.downloadErrorKind ?? "", "")
    check(d1?.downloadState == .ready)
    // the old downloaded files still resolve on the next scan
    let scan2 = await appState.maintenance.verify(requeueMissing: true)
    checkEqual(scan2.missingFiles, 0)
    checkEqual(scan2.requeued, 0)
    checkEqual(scan2.orphanFiles, 0, "no strays after the resumed downloads: \(scan2.errors)")
    // teardown
    service.suspendAll(reason: "test teardown")
    for item in appState.downloadQueue { item.processes.terminateAll(grace: 0.2) }
    _ = await upgWait(3) { appState.downloadQueue.allSatisfy { $0.task == nil } }
    await appState.library.flushPersistence()

    // ============================================================================
    // 4. Downgrade: 1.0.37's own SQL over the v10 database
    // ============================================================================
    suite("downgrade: 1.0.37's statements still work on the v10 database")
    await db.close()
    if let raw = upgRawOpen(dbPath) {
        checkEqual(upgScalar(raw, "PRAGMA user_version;"), 10)
        // 1.0.37's migration runner does nothing for user_version 10 (every `if currentVersion < N` is false);
        // its queries name columns explicitly, so the extra columns are invisible to it.
        let oldSelect = "SELECT id, channel_id, youtube_video_id, title, local_file_path, thumbnail_path, downloaded_at, duration_seconds, resume_position_seconds, download_state, download_progress, download_error, sort_order, thumbnail_version FROM videos WHERE channel_id=\(upgSQLQuote(source.id.uuidString));"
        var stmt: OpaquePointer?
        check(sqlite3_prepare_v2(raw, oldSelect, -1, &stmt, nil) == SQLITE_OK, "old SELECT prepares")
        var rows = 0
        while sqlite3_step(stmt) == SQLITE_ROW { rows += 1 }
        sqlite3_finalize(stmt)
        check(rows > 0)
        check(upgExec(raw, upgOldVideoInsert(id: UUID(), channel: source.id, ytId: "downgradeAAA", title: "added by old build", state: "queued", sort: 99)),
              "old 14-column INSERT succeeds against v10 (new NOT NULL column has a default)")
        check(upgExec(raw, "UPDATE videos SET title='x', local_file_path='', thumbnail_path='', duration_seconds=0, resume_position_seconds=0, download_state='queued', download_progress=0, download_error=NULL, sort_order=1, thumbnail_version=1 WHERE id=\(upgSQLQuote(downloading1.uuidString));"),
              "old full-row UPDATE succeeds")
        // Stale retry bookkeeping is what survives: a re-upgrade will see an 'error_kind' on a row the old app rewrote.
        sqlite3_close(raw)
    }
}
