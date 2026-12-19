import Foundation
import SQLite3

// MARK: - Database Service

actor DatabaseService {
    private var db: OpaquePointer?
    static let shared = DatabaseService()

    /// nil for `shared` (Application Support). Set only by the test seam.
    private let customPath: String?
    private let customBackupsDirectory: URL?
    private let migrationTarget: Int

    private init() {
        customPath = nil
        customBackupsDirectory = nil
        migrationTarget = DatabaseMigrations.latestVersion
    }

    /// Test seam: a database at an explicit path (a temp file, or
    /// ":memory:") that never touches Application Support. `backupsDirectory`
    /// defaults to a "backups" folder next to the file. `migrateUpTo` caps the
    /// schema version so a test can build a historical (e.g. v9) database and
    /// reopen it later at the latest version.
    init(path: String, backupsDirectory: URL? = nil, migrateUpTo: Int = DatabaseMigrations.latestVersion) {
        customPath = path
        customBackupsDirectory = backupsDirectory
        migrationTarget = migrateUpTo
    }

    deinit {
        if let handle = db { sqlite3_close(handle) }
    }

    // MARK: - Setup

    private(set) var isOpen = false

    func open() throws {
        if isOpen { return }
        let dbPath = try customPath ?? AppSupportDirectory.databaseURL().path
        guard sqlite3_open(dbPath, &db) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown"
            if let handle = db { sqlite3_close(handle) }
            db = nil
            throw DatabaseError.openFailed(msg)
        }
        // Enable WAL mode and foreign keys
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA foreign_keys=ON;", nil, nil, nil)
        // Wait up to 5 s for a lock held by another process (a previous
        // instance still shutting down) instead of failing immediately.
        sqlite3_busy_timeout(db, 5000)
        guard let db = db else { throw DatabaseError.openFailed("db is nil") }

        // Snapshot the database before any schema migration so the user can
        // roll back to the previous build if this one misbehaves. A fresh
        // (version 0) database has nothing worth backing up.
        let onDisk = DatabaseMigrations.currentVersion(db: db)
        if onDisk > 0 && onDisk < migrationTarget {
            do {
                let url = try backupDatabase(label: "pre-migration-v\(onDisk)")
                AppLogger.info("Database backed up before migration: \(url.path)")
            } catch {
                // A failed backup must not block launch, but it must be loud.
                AppLogger.error("Database backup before migration failed: \(error.localizedDescription)")
            }
        }

        try DatabaseMigrations.run(db: db, upTo: migrationTarget)
        isOpen = true
    }

    /// Closes the connection. Production never calls this (the app holds the
    /// database for its whole life); tests use it to reopen a file at a
    /// different schema version.
    func close() {
        if let handle = db { sqlite3_close(handle) }
        db = nil
        isOpen = false
    }

    /// Schema version currently on disk.
    func schemaVersion() throws -> Int {
        guard let db else { throw DatabaseError.openFailed("Not opened") }
        return DatabaseMigrations.currentVersion(db: db)
    }

    private func resolveBackupsDirectory() throws -> URL {
        if let dir = customBackupsDirectory {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        if let path = customPath {
            let dir = path == ":memory:"
                ? FileManager.default.temporaryDirectory.appendingPathComponent("localtube-db-backups", isDirectory: true)
                : URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("backups", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        return try AppSupportDirectory.backupsDirectory()
    }

    // MARK: - Backups
    //
    // Uses SQLite's online backup API, which produces a consistent copy
    // even while in WAL mode (a plain file copy would miss the WAL tail).
    // Keeps the newest `maxBackups` snapshots and prunes the rest.

    private static let maxBackups = 10

    @discardableResult
    func backupDatabase(label: String) throws -> URL {
        guard let db else { throw DatabaseError.openFailed("Not opened") }
        let dir = try resolveBackupsDirectory()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let safeLabel = label.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let dest = dir.appendingPathComponent("library-\(safeLabel)-\(formatter.string(from: Date())).sqlite")

        var backupDb: OpaquePointer?
        guard sqlite3_open(dest.path, &backupDb) == SQLITE_OK, let backupHandle = backupDb else {
            let msg = backupDb.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown"
            if let handle = backupDb { sqlite3_close(handle) }
            throw DatabaseError.openFailed("backup target: \(msg)")
        }
        defer { sqlite3_close(backupHandle) }

        guard let backup = sqlite3_backup_init(backupHandle, "main", db, "main") else {
            throw DatabaseError.execFailed("backup init: \(String(cString: sqlite3_errmsg(backupHandle)))")
        }
        let stepRC = sqlite3_backup_step(backup, -1)
        let finishRC = sqlite3_backup_finish(backup)
        guard stepRC == SQLITE_DONE, finishRC == SQLITE_OK else {
            try? FileManager.default.removeItem(at: dest)
            throw DatabaseError.execFailed("backup step rc=\(stepRC) finish rc=\(finishRC)")
        }

        pruneBackups(in: dir)
        return dest
    }

    private func pruneBackups(in dir: URL) {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return }
        let snapshots = items
            .filter { $0.lastPathComponent.hasPrefix("library-") && $0.pathExtension == "sqlite" }
            .sorted { a, b in
                let dateA = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
                let dateB = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
                return dateA > dateB
            }
        guard snapshots.count > Self.maxBackups else { return }
        for old in snapshots[Self.maxBackups...] {
            try? FileManager.default.removeItem(at: old)
        }
    }

    // MARK: - Path relocation
    //
    // Rewrites every stored absolute path that begins with `oldPrefix` so
    // it begins with `newPrefix` instead. Both prefixes must end with "/"
    // so "/Volumes/Lib" never matches "/Volumes/Library". Uses substr()
    // rather than LIKE because paths routinely contain `_` and `%`.
    // Runs inside one transaction and returns the number of rows touched.

    func rewritePathPrefix(from oldPrefix: String, to newPrefix: String) throws -> Int {
        guard let db else { throw DatabaseError.openFailed("Not opened") }
        guard oldPrefix.hasSuffix("/"), newPrefix.hasSuffix("/") else {
            throw DatabaseError.execFailed("rewritePathPrefix: prefixes must end with '/'")
        }
        let statements = [
            "UPDATE videos SET local_file_path = ? || substr(local_file_path, length(?) + 1) WHERE substr(local_file_path, 1, length(?)) = ?;",
            "UPDATE videos SET thumbnail_path = ? || substr(thumbnail_path, length(?) + 1) WHERE substr(thumbnail_path, 1, length(?)) = ?;",
            "UPDATE channels SET banner_path = ? || substr(banner_path, length(?) + 1) WHERE substr(banner_path, 1, length(?)) = ?;",
        ]
        var total = 0
        try beginTransaction()
        do {
            for sql in statements {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
                }
                bind(stmt: stmt!, index: 1, text: newPrefix)
                bind(stmt: stmt!, index: 2, text: oldPrefix)
                bind(stmt: stmt!, index: 3, text: oldPrefix)
                bind(stmt: stmt!, index: 4, text: oldPrefix)
                let rc = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
                guard rc == SQLITE_DONE else {
                    throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
                }
                total += Int(sqlite3_changes(db))
            }
            try commitTransaction()
        } catch {
            rollbackTransaction()
            throw error
        }
        return total
    }

    /// Updates only the two file-location columns of a video. Used by the
    /// verify/heal pass so it doesn't clobber live download progress.
    func updateVideoPaths(id: UUID, localFilePath: String, thumbnailPath: String) throws {
        guard let db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "UPDATE videos SET local_file_path=?, thumbnail_path=? WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: localFilePath)
        bind(stmt: stmt!, index: 2, text: thumbnailPath)
        bind(stmt: stmt!, index: 3, text: id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Bulk-persists a set of videos in one transaction. Same as
    /// `updateVideosBatched` but tolerant of an empty input.
    func persistVideos(_ videos: [Video]) throws {
        guard !videos.isEmpty else { return }
        try updateVideosBatched(videos)
    }

    // H5 fix: Transaction helpers for multi-step writes
    func beginTransaction() throws {
        guard let db else { throw DatabaseError.openFailed("Not opened") }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "Unknown"
            sqlite3_free(errMsg)
            throw DatabaseError.execFailed(msg)
        }
    }

    func commitTransaction() throws {
        guard let db else { throw DatabaseError.openFailed("Not opened") }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, "COMMIT;", nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "Unknown"
            sqlite3_free(errMsg)
            throw DatabaseError.execFailed(msg)
        }
    }

    func rollbackTransaction() {
        guard let db else { return }
        sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
    }

    // H5 fix: Batch helpers that wrap N writes in a single BEGIN/COMMIT so
    // reorder operations are atomic and ~10× faster (one fsync vs. N fsyncs).

    func updateChannelsBatched(_ channels: [Channel]) throws {
        try beginTransaction()
        do {
            for ch in channels { try updateChannel(ch) }
            try commitTransaction()
        } catch {
            rollbackTransaction()
            throw error
        }
    }

    func updateVideosBatched(_ videos: [Video]) throws {
        try beginTransaction()
        do {
            for v in videos { try updateVideo(v) }
            try commitTransaction()
        } catch {
            rollbackTransaction()
            throw error
        }
    }

    // MARK: - Channels

    func fetchAllChannels() throws -> [Channel] {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "SELECT id, display_name, emoji, type, youtube_channel_id, folder_name, sort_order, created_at, banner_path, last_synced_at, last_sync_error FROM channels ORDER BY sort_order ASC, created_at ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var channels: [Channel] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            channels.append(channelFromStatement(stmt!))
        }
        return channels
    }

    func insertChannel(_ channel: Channel) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "INSERT INTO channels (id, display_name, emoji, type, youtube_channel_id, folder_name, sort_order, created_at, banner_path) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        bind(stmt: stmt!, index: 1, text: channel.id.uuidString)
        bind(stmt: stmt!, index: 2, text: channel.displayName)
        bindNullable(stmt: stmt!, index: 3, text: channel.emoji)
        bind(stmt: stmt!, index: 4, text: channel.type.rawValue)
        bindNullable(stmt: stmt!, index: 5, text: channel.youtubeChannelId)
        bind(stmt: stmt!, index: 6, text: channel.folderName)
        sqlite3_bind_int64(stmt, 7, Int64(channel.sortOrder))
        sqlite3_bind_double(stmt, 8, channel.createdAt.timeIntervalSince1970)
        bind(stmt: stmt!, index: 9, text: channel.bannerPath)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func updateChannel(_ channel: Channel) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "UPDATE channels SET display_name=?, emoji=?, sort_order=?, banner_path=? WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        bind(stmt: stmt!, index: 1, text: channel.displayName)
        bindNullable(stmt: stmt!, index: 2, text: channel.emoji)
        sqlite3_bind_int64(stmt, 3, Int64(channel.sortOrder))
        bind(stmt: stmt!, index: 4, text: channel.bannerPath)
        bind(stmt: stmt!, index: 5, text: channel.id.uuidString)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func updateChannelBanner(id: UUID, bannerPath: String) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "UPDATE channels SET banner_path=? WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        bind(stmt: stmt!, index: 1, text: bannerPath)
        bind(stmt: stmt!, index: 2, text: id.uuidString)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func deleteChannel(id: UUID) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "DELETE FROM channels WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Videos

    /// Column order is what `videoFromStatement` reads; keep them in sync.
    private static let videoColumns = """
    id, channel_id, youtube_video_id, title, local_file_path, thumbnail_path, \
    downloaded_at, duration_seconds, resume_position_seconds, \
    download_state, download_progress, download_error, sort_order, thumbnail_version, \
    attempt_count, last_attempt_at, next_attempt_at, error_kind
    """

    func fetchVideos(forChannelId channelId: UUID) throws -> [Video] {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = """
        SELECT \(Self.videoColumns)
        FROM videos WHERE channel_id=? ORDER BY sort_order ASC, downloaded_at ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: channelId.uuidString)

        var videos: [Video] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            videos.append(videoFromStatement(stmt!))
        }
        return videos
    }

    func insertVideo(_ video: Video) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        try insertVideoRow(video, db: db)
    }

    /// Inserts many videos in ONE transaction: either every row lands or
    /// none does (a duplicate id or any other failing row rolls the batch
    /// back). Used by the first sync of a large channel.
    func insertVideos(_ videos: [Video]) throws {
        guard !videos.isEmpty else { return }
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        try beginTransaction()
        do {
            for v in videos { try insertVideoRow(v, db: db) }
            try commitTransaction()
        } catch {
            rollbackTransaction()
            throw error
        }
    }

    private func insertVideoRow(_ video: Video, db: OpaquePointer) throws {
        let sql = """
        INSERT INTO videos (id, channel_id, youtube_video_id, title, local_file_path,
            thumbnail_path, downloaded_at, duration_seconds, resume_position_seconds,
            download_state, download_progress, download_error, sort_order, thumbnail_version,
            attempt_count, last_attempt_at, next_attempt_at, error_kind)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        bind(stmt: stmt!, index: 1, text: video.id.uuidString)
        bind(stmt: stmt!, index: 2, text: video.channelId.uuidString)
        bind(stmt: stmt!, index: 3, text: video.youtubeVideoId)
        bind(stmt: stmt!, index: 4, text: video.title)
        bind(stmt: stmt!, index: 5, text: video.localFilePath)
        bind(stmt: stmt!, index: 6, text: video.thumbnailPath)
        sqlite3_bind_double(stmt, 7, video.downloadedAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 8, video.durationSeconds)
        sqlite3_bind_double(stmt, 9, video.resumePositionSeconds)
        bind(stmt: stmt!, index: 10, text: video.downloadState.rawValue)
        sqlite3_bind_double(stmt, 11, video.downloadProgress)
        bindNullable(stmt: stmt!, index: 12, text: video.downloadError)
        sqlite3_bind_int64(stmt, 13, Int64(video.sortOrder))
        sqlite3_bind_int64(stmt, 14, Int64(video.thumbnailVersion))
        sqlite3_bind_int64(stmt, 15, Int64(video.attemptCount))
        bindNullable(stmt: stmt!, index: 16, date: video.lastAttemptAt)
        bindNullable(stmt: stmt!, index: 17, date: video.nextAttemptAt)
        bindNullable(stmt: stmt!, index: 18, text: video.downloadErrorKind)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func updateVideo(_ video: Video) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = """
        UPDATE videos SET title=?, local_file_path=?, thumbnail_path=?,
            duration_seconds=?, resume_position_seconds=?,
            download_state=?, download_progress=?, download_error=?, sort_order=?,
            thumbnail_version=?, attempt_count=?, last_attempt_at=?, next_attempt_at=?,
            error_kind=?
        WHERE id=?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        bind(stmt: stmt!, index: 1, text: video.title)
        bind(stmt: stmt!, index: 2, text: video.localFilePath)
        bind(stmt: stmt!, index: 3, text: video.thumbnailPath)
        sqlite3_bind_double(stmt, 4, video.durationSeconds)
        sqlite3_bind_double(stmt, 5, video.resumePositionSeconds)
        bind(stmt: stmt!, index: 6, text: video.downloadState.rawValue)
        sqlite3_bind_double(stmt, 7, video.downloadProgress)
        bindNullable(stmt: stmt!, index: 8, text: video.downloadError)
        sqlite3_bind_int64(stmt, 9, Int64(video.sortOrder))
        sqlite3_bind_int64(stmt, 10, Int64(video.thumbnailVersion))
        sqlite3_bind_int64(stmt, 11, Int64(video.attemptCount))
        bindNullable(stmt: stmt!, index: 12, date: video.lastAttemptAt)
        bindNullable(stmt: stmt!, index: 13, date: video.nextAttemptAt)
        bindNullable(stmt: stmt!, index: 14, text: video.downloadErrorKind)
        bind(stmt: stmt!, index: 15, text: video.id.uuidString)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Column-scoped download writes (PS-05/06/07/15)
    //
    // Each statement touches only the columns its transition owns, so a
    // download finishing never reverts a concurrent edit (drag-reorder,
    // resume position, thumbnail version) the way a full-row write from a
    // stale snapshot does. Every one asserts exactly one row changed: 0 means
    // the row is gone (deleted mid-download) or was never inserted, and the
    // caller must know instead of believing the write landed.

    /// Persists the reserved output path together with the `downloading`
    /// state (D6/PS-07) so a relaunch reuses the same file. `title == nil`
    /// keeps the stored title. Progress is kept: this also resumes a paused
    /// download.
    func markDownloadStarted(id: UUID, reservedPath: String, title: String? = nil) throws {
        try runScopedUpdate(
            operation: "markDownloadStarted", id: id,
            sql: """
            UPDATE videos SET download_state='downloading', local_file_path=?,
                title=COALESCE(?, title), download_error=NULL, error_kind=NULL,
                next_attempt_at=NULL
            WHERE id=?;
            """
        ) { stmt in
            self.bind(stmt: stmt, index: 1, text: reservedPath)
            self.bindNullable(stmt: stmt, index: 2, text: title)
            self.bind(stmt: stmt, index: 3, text: id.uuidString)
        }
    }

    /// Back to `queued` (paused, interrupted, or eligible for retry). The
    /// reserved path and `.part` stay; progress is kept unless told
    /// otherwise. Clears the failure text/kind/schedule but not
    /// `attempt_count`, which the backoff still needs.
    func markQueued(id: UUID, keepProgress: Bool) throws {
        try runScopedUpdate(
            operation: "markQueued", id: id,
            sql: """
            UPDATE videos SET download_state='queued',
                download_progress = CASE WHEN ? THEN download_progress ELSE 0 END,
                download_error=NULL, error_kind=NULL, next_attempt_at=NULL
            WHERE id=?;
            """
        ) { stmt in
            sqlite3_bind_int64(stmt, 1, keepProgress ? 1 : 0)
            self.bind(stmt: stmt, index: 2, text: id.uuidString)
        }
    }

    /// Success: ready + final paths + duration, failure bookkeeping reset.
    /// `downloadedAt` is the moment the file finished, so "last download
    /// finished" survives a relaunch instead of showing the queue time.
    func finalizeDownload(
        id: UUID, path: String, thumbnailPath: String,
        duration: Double, thumbnailVersion: Int,
        downloadedAt: Date = Date()
    ) throws {
        try runScopedUpdate(
            operation: "finalizeDownload", id: id,
            sql: """
            UPDATE videos SET download_state='ready', download_progress=1.0,
                local_file_path=?, thumbnail_path=?, duration_seconds=?,
                thumbnail_version=?, download_error=NULL, error_kind=NULL,
                attempt_count=0, next_attempt_at=NULL, downloaded_at=?
            WHERE id=?;
            """
        ) { stmt in
            self.bind(stmt: stmt, index: 1, text: path)
            self.bind(stmt: stmt, index: 2, text: thumbnailPath)
            sqlite3_bind_double(stmt, 3, duration)
            sqlite3_bind_int64(stmt, 4, Int64(thumbnailVersion))
            sqlite3_bind_double(stmt, 5, downloadedAt.timeIntervalSince1970)
            self.bind(stmt: stmt, index: 6, text: id.uuidString)
        }
    }

    /// Failure: `error` state with the classified kind and retry schedule.
    /// `kind` is a `DownloadFailureKind` raw value; `nextAttemptAt == nil`
    /// means parked / never automatic. Progress and path are kept.
    func markFailed(
        id: UUID, kind: String?, message: String,
        attemptCount: Int, lastAttemptAt: Date?, nextAttemptAt: Date?
    ) throws {
        try runScopedUpdate(
            operation: "markFailed", id: id,
            sql: """
            UPDATE videos SET download_state='error', download_error=?, error_kind=?,
                attempt_count=?, last_attempt_at=?, next_attempt_at=?
            WHERE id=?;
            """
        ) { stmt in
            self.bind(stmt: stmt, index: 1, text: message)
            self.bindNullable(stmt: stmt, index: 2, text: kind)
            sqlite3_bind_int64(stmt, 3, Int64(attemptCount))
            self.bindNullable(stmt: stmt, index: 4, date: lastAttemptAt)
            self.bindNullable(stmt: stmt, index: 5, date: nextAttemptAt)
            self.bind(stmt: stmt, index: 6, text: id.uuidString)
        }
    }

    private func runScopedUpdate(
        operation: String, id: UUID, sql: String,
        bindings: (OpaquePointer) -> Void
    ) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(prepared) }
        bindings(prepared)
        guard sqlite3_step(prepared) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
        let changed = Int(sqlite3_changes(db))
        guard changed == 1 else {
            throw DatabaseError.unexpectedRowCount(
                operation: operation, id: id.uuidString, expected: 1, actual: changed
            )
        }
    }

    // MARK: - Channel exclusions (D10 tombstones)
    //
    // A video the parent deleted from a source channel is remembered by
    // (channel, youtube id) so the next sync does not resurrect it. Rows
    // cascade away with the channel.

    func addExclusion(channelId: UUID, youtubeVideoId: String, deletedAt: Date = Date()) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "INSERT OR REPLACE INTO channel_exclusions (channel_id, youtube_video_id, deleted_at) VALUES (?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: channelId.uuidString)
        bind(stmt: stmt!, index: 2, text: youtubeVideoId)
        sqlite3_bind_double(stmt, 3, deletedAt.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Idempotent: removing an exclusion that does not exist is not an error.
    func removeExclusion(channelId: UUID, youtubeVideoId: String) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "DELETE FROM channel_exclusions WHERE channel_id=? AND youtube_video_id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: channelId.uuidString)
        bind(stmt: stmt!, index: 2, text: youtubeVideoId)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func exclusions(forChannel channelId: UUID) throws -> Set<String> {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "SELECT youtube_video_id FROM channel_exclusions WHERE channel_id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: channelId.uuidString)
        var result = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW { result.insert(columnText(stmt!, 0)) }
        return result
    }

    func allExclusions() throws -> [UUID: Set<String>] {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "SELECT channel_id, youtube_video_id FROM channel_exclusions;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var result: [UUID: Set<String>] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cid = UUID(uuidString: columnText(stmt!, 0)) else { continue }
            result[cid, default: []].insert(columnText(stmt!, 1))
        }
        return result
    }

    func deleteVideo(id: UUID) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "DELETE FROM videos WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func updateResumePosition(videoId: UUID, seconds: Double) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "UPDATE videos SET resume_position_seconds=? WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, seconds)
        bind(stmt: stmt!, index: 2, text: videoId.uuidString)
        sqlite3_step(stmt)
    }

    // MARK: - Profiles

    func fetchAllProfiles() throws -> [Profile] {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "SELECT id, name, emoji, sort_order, created_at, icon, color, active_playlist_id, auto_playback_mode FROM profiles ORDER BY sort_order ASC, created_at ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var profiles: [Profile] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = UUID(uuidString: columnText(stmt!, 0)) ?? UUID()
            let name = columnText(stmt!, 1)
            let emoji = columnTextOptional(stmt!, 2)
            let sortOrder = Int(sqlite3_column_int64(stmt!, 3))
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt!, 4))
            let icon = columnTextOptional(stmt!, 5)
            let color = columnTextOptional(stmt!, 6)
            let activePlaylistId = columnTextOptional(stmt!, 7).flatMap(UUID.init(uuidString:))
            let autoPlaybackMode = columnTextOptional(stmt!, 8)
            profiles.append(Profile(
                id: id, name: name, emoji: emoji, icon: icon, color: color,
                sortOrder: sortOrder, createdAt: createdAt,
                activePlaylistId: activePlaylistId, autoPlaybackMode: autoPlaybackMode
            ))
        }
        return profiles
    }

    func setActivePlaylist(profileId: UUID, playlistId: UUID?) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "UPDATE profiles SET active_playlist_id=? WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bindNullable(stmt: stmt!, index: 1, text: playlistId?.uuidString)
        bind(stmt: stmt!, index: 2, text: profileId.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func setAutoPlaybackMode(profileId: UUID, mode: String) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "UPDATE profiles SET auto_playback_mode=? WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: mode)
        bind(stmt: stmt!, index: 2, text: profileId.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Playlists

    func fetchAllPlaylists() throws -> [Playlist] {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "SELECT id, profile_id, name, sort_order, created_at, is_system FROM playlists ORDER BY is_system DESC, sort_order ASC, created_at ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var result: [Playlist] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = UUID(uuidString: columnText(stmt!, 0)),
                  let pid = UUID(uuidString: columnText(stmt!, 1)) else { continue }
            result.append(Playlist(
                id: id, profileId: pid, name: columnText(stmt!, 2),
                sortOrder: Int(sqlite3_column_int64(stmt!, 3)),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt!, 4)),
                isSystem: sqlite3_column_int64(stmt!, 5) != 0
            ))
        }
        return result
    }

    /// Returns playlistId → ordered video ids.
    func fetchAllPlaylistVideos() throws -> [UUID: [UUID]] {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "SELECT playlist_id, video_id FROM playlist_videos ORDER BY playlist_id, sort_order ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var result: [UUID: [UUID]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let plid = UUID(uuidString: columnText(stmt!, 0)),
                  let vid = UUID(uuidString: columnText(stmt!, 1)) else { continue }
            result[plid, default: []].append(vid)
        }
        return result
    }

    func insertPlaylist(_ playlist: Playlist) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "INSERT INTO playlists (id, profile_id, name, sort_order, created_at, is_system) VALUES (?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: playlist.id.uuidString)
        bind(stmt: stmt!, index: 2, text: playlist.profileId.uuidString)
        bind(stmt: stmt!, index: 3, text: playlist.name)
        sqlite3_bind_int64(stmt, 4, Int64(playlist.sortOrder))
        sqlite3_bind_double(stmt, 5, playlist.createdAt.timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 6, playlist.isSystem ? 1 : 0)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func updatePlaylist(_ playlist: Playlist) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "UPDATE playlists SET name=?, sort_order=? WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: playlist.name)
        sqlite3_bind_int64(stmt, 2, Int64(playlist.sortOrder))
        bind(stmt: stmt!, index: 3, text: playlist.id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func deletePlaylist(id: UUID) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "DELETE FROM playlists WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Replaces a playlist's video membership atomically (used for
    /// reorder + clear). Single add/remove go through dedicated methods.
    func setPlaylistVideos(playlistId: UUID, videoIds: [UUID]) throws {
        try beginTransaction()
        do {
            guard let db = db else { throw DatabaseError.openFailed("Not opened") }
            var delStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM playlist_videos WHERE playlist_id=?;", -1, &delStmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            bind(stmt: delStmt!, index: 1, text: playlistId.uuidString)
            if sqlite3_step(delStmt) != SQLITE_DONE { sqlite3_finalize(delStmt); throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db))) }
            sqlite3_finalize(delStmt)

            let ins = "INSERT INTO playlist_videos (playlist_id, video_id, sort_order, added_at) VALUES (?, ?, ?, ?);"
            let now = Date().timeIntervalSince1970
            for (i, vid) in videoIds.enumerated() {
                var insStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, ins, -1, &insStmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
                }
                bind(stmt: insStmt!, index: 1, text: playlistId.uuidString)
                bind(stmt: insStmt!, index: 2, text: vid.uuidString)
                sqlite3_bind_int64(insStmt, 3, Int64(i))
                sqlite3_bind_double(insStmt, 4, now)
                if sqlite3_step(insStmt) != SQLITE_DONE { sqlite3_finalize(insStmt); throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db))) }
                sqlite3_finalize(insStmt)
            }
            try commitTransaction()
        } catch {
            rollbackTransaction()
            throw error
        }
    }

    /// Appends a video to the end of a playlist (or no-ops if already
    /// present). sortOrder is the count of existing rows.
    func addVideoToPlaylist(playlistId: UUID, videoId: UUID, sortOrder: Int) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "INSERT OR IGNORE INTO playlist_videos (playlist_id, video_id, sort_order, added_at) VALUES (?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: playlistId.uuidString)
        bind(stmt: stmt!, index: 2, text: videoId.uuidString)
        sqlite3_bind_int64(stmt, 3, Int64(sortOrder))
        sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func removeVideoFromPlaylist(playlistId: UUID, videoId: UUID) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "DELETE FROM playlist_videos WHERE playlist_id=? AND video_id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: playlistId.uuidString)
        bind(stmt: stmt!, index: 2, text: videoId.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func insertProfile(_ profile: Profile) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "INSERT INTO profiles (id, name, emoji, sort_order, created_at, icon, color) VALUES (?, ?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: profile.id.uuidString)
        bind(stmt: stmt!, index: 2, text: profile.name)
        bindNullable(stmt: stmt!, index: 3, text: profile.emoji)
        sqlite3_bind_int64(stmt, 4, Int64(profile.sortOrder))
        sqlite3_bind_double(stmt, 5, profile.createdAt.timeIntervalSince1970)
        bindNullable(stmt: stmt!, index: 6, text: profile.icon)
        bindNullable(stmt: stmt!, index: 7, text: profile.color)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func updateProfile(_ profile: Profile) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "UPDATE profiles SET name=?, emoji=?, sort_order=?, icon=?, color=? WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: profile.name)
        bindNullable(stmt: stmt!, index: 2, text: profile.emoji)
        sqlite3_bind_int64(stmt, 3, Int64(profile.sortOrder))
        bindNullable(stmt: stmt!, index: 4, text: profile.icon)
        bindNullable(stmt: stmt!, index: 5, text: profile.color)
        bind(stmt: stmt!, index: 6, text: profile.id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func deleteProfile(id: UUID) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "DELETE FROM profiles WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Returns a map of profileId → set of assigned channel ids.
    func fetchAllProfileChannels() throws -> [UUID: Set<UUID>] {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "SELECT profile_id, channel_id FROM profile_channels;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var result: [UUID: Set<UUID>] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let profileId = UUID(uuidString: columnText(stmt!, 0)),
                  let channelId = UUID(uuidString: columnText(stmt!, 1)) else { continue }
            result[profileId, default: []].insert(channelId)
        }
        return result
    }

    /// Replaces a profile's channel assignments atomically.
    func setProfileChannels(profileId: UUID, channelIds: [UUID]) throws {
        try beginTransaction()
        do {
            guard let db = db else { throw DatabaseError.openFailed("Not opened") }
            // Wipe existing assignments for this profile
            let del = "DELETE FROM profile_channels WHERE profile_id=?;"
            var delStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, del, -1, &delStmt, nil) == SQLITE_OK else {
                throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
            }
            bind(stmt: delStmt!, index: 1, text: profileId.uuidString)
            if sqlite3_step(delStmt) != SQLITE_DONE {
                sqlite3_finalize(delStmt)
                throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_finalize(delStmt)

            // Insert new ones, preserving the supplied order
            let ins = "INSERT INTO profile_channels (profile_id, channel_id, sort_order) VALUES (?, ?, ?);"
            for (i, cid) in channelIds.enumerated() {
                var insStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, ins, -1, &insStmt, nil) == SQLITE_OK else {
                    throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
                }
                bind(stmt: insStmt!, index: 1, text: profileId.uuidString)
                bind(stmt: insStmt!, index: 2, text: cid.uuidString)
                sqlite3_bind_int64(insStmt, 3, Int64(i))
                if sqlite3_step(insStmt) != SQLITE_DONE {
                    sqlite3_finalize(insStmt)
                    throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
                }
                sqlite3_finalize(insStmt)
            }
            try commitTransaction()
        } catch {
            rollbackTransaction()
            throw error
        }
    }

    // MARK: - Helpers

    // H4 fix: Safe column text reader that handles NULL without crashing.
    // sqlite3_column_text returns NULL for SQL NULL values; String(cString:)
    // would crash on a nil pointer.
    private func columnText(_ stmt: OpaquePointer, _ col: Int32) -> String {
        sqlite3_column_type(stmt, col) != SQLITE_NULL
            ? String(cString: sqlite3_column_text(stmt, col))
            : ""
    }

    private func columnTextOptional(_ stmt: OpaquePointer, _ col: Int32) -> String? {
        sqlite3_column_type(stmt, col) != SQLITE_NULL
            ? String(cString: sqlite3_column_text(stmt, col))
            : nil
    }

    private func columnDateOptional(_ stmt: OpaquePointer, _ col: Int32) -> Date? {
        sqlite3_column_type(stmt, col) != SQLITE_NULL
            ? Date(timeIntervalSince1970: sqlite3_column_double(stmt, col))
            : nil
    }

    private func channelFromStatement(_ stmt: OpaquePointer) -> Channel {
        let id = UUID(uuidString: columnText(stmt, 0)) ?? UUID()
        let displayName = columnText(stmt, 1)
        let emoji = columnTextOptional(stmt, 2)
        let typeRaw = columnText(stmt, 3)
        let type = ChannelType(rawValue: typeRaw) ?? .custom
        let youtubeChannelId = columnTextOptional(stmt, 4)
        let folderName = columnText(stmt, 5)
        let sortOrder = Int(sqlite3_column_int64(stmt, 6))
        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
        let bannerPath = columnText(stmt, 8)
        let lastSyncedAt: Date? = sqlite3_column_type(stmt, 9) != SQLITE_NULL
            ? Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9))
            : nil
        let lastSyncError = columnTextOptional(stmt, 10)
        return Channel(
            id: id, displayName: displayName, emoji: emoji, type: type,
            youtubeChannelId: youtubeChannelId, folderName: folderName,
            sortOrder: sortOrder, createdAt: createdAt, bannerPath: bannerPath,
            lastSyncedAt: lastSyncedAt, lastSyncError: lastSyncError
        )
    }

    // MARK: - Channel sync state

    func updateChannelSyncState(id: UUID, lastSyncedAt: Date?, lastSyncError: String?) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "UPDATE channels SET last_synced_at=?, last_sync_error=? WHERE id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        if let t = lastSyncedAt {
            sqlite3_bind_double(stmt, 1, t.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        bindNullable(stmt: stmt!, index: 2, text: lastSyncError)
        bind(stmt: stmt!, index: 3, text: id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Profile favorites

    /// Returns a map of profileId → set of favorited video IDs.
    func fetchAllProfileFavorites() throws -> [UUID: Set<UUID>] {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "SELECT profile_id, video_id FROM profile_favorites;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var result: [UUID: Set<UUID>] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let pid = UUID(uuidString: columnText(stmt!, 0)),
                  let vid = UUID(uuidString: columnText(stmt!, 1)) else { continue }
            result[pid, default: []].insert(vid)
        }
        return result
    }

    func addFavorite(profileId: UUID, videoId: UUID) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "INSERT OR IGNORE INTO profile_favorites (profile_id, video_id, created_at) VALUES (?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: profileId.uuidString)
        bind(stmt: stmt!, index: 2, text: videoId.uuidString)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Profile hidden channels

    /// Returns a map of profileId → set of channel ids the profile has
    /// hidden from view (while keeping the channel assignment).
    func fetchAllProfileHiddenChannels() throws -> [UUID: Set<UUID>] {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "SELECT profile_id, channel_id FROM profile_hidden_channels;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var result: [UUID: Set<UUID>] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let pid = UUID(uuidString: columnText(stmt!, 0)),
                  let cid = UUID(uuidString: columnText(stmt!, 1)) else { continue }
            result[pid, default: []].insert(cid)
        }
        return result
    }

    func hideChannel(profileId: UUID, channelId: UUID) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "INSERT OR IGNORE INTO profile_hidden_channels (profile_id, channel_id, hidden_at) VALUES (?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: profileId.uuidString)
        bind(stmt: stmt!, index: 2, text: channelId.uuidString)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func unhideChannel(profileId: UUID, channelId: UUID) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "DELETE FROM profile_hidden_channels WHERE profile_id=? AND channel_id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: profileId.uuidString)
        bind(stmt: stmt!, index: 2, text: channelId.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    func removeFavorite(profileId: UUID, videoId: UUID) throws {
        guard let db = db else { throw DatabaseError.openFailed("Not opened") }
        let sql = "DELETE FROM profile_favorites WHERE profile_id=? AND video_id=?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt: stmt!, index: 1, text: profileId.uuidString)
        bind(stmt: stmt!, index: 2, text: videoId.uuidString)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func videoFromStatement(_ stmt: OpaquePointer) -> Video {
        let id = UUID(uuidString: columnText(stmt, 0)) ?? UUID()
        let channelId = UUID(uuidString: columnText(stmt, 1)) ?? UUID()
        let youtubeVideoId = columnText(stmt, 2)
        let title = columnText(stmt, 3)
        let localFilePath = columnText(stmt, 4)
        let thumbnailPath = columnText(stmt, 5)
        let downloadedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
        let durationSeconds = sqlite3_column_double(stmt, 7)
        let resumePosition = sqlite3_column_double(stmt, 8)
        let stateRaw = columnText(stmt, 9)
        let state = DownloadState(rawValue: stateRaw) ?? .queued
        let progress = sqlite3_column_double(stmt, 10)
        let error = columnTextOptional(stmt, 11)
        let sortOrder = Int(sqlite3_column_int64(stmt, 12))
        let thumbnailVersion = Int(sqlite3_column_int64(stmt, 13))
        let attemptCount = Int(sqlite3_column_int64(stmt, 14))
        let lastAttemptAt = columnDateOptional(stmt, 15)
        let nextAttemptAt = columnDateOptional(stmt, 16)
        let errorKind = columnTextOptional(stmt, 17)
        return Video(
            id: id, channelId: channelId, youtubeVideoId: youtubeVideoId, title: title,
            localFilePath: localFilePath, thumbnailPath: thumbnailPath,
            downloadedAt: downloadedAt, durationSeconds: durationSeconds,
            resumePositionSeconds: resumePosition, downloadState: state,
            downloadProgress: progress, downloadError: error, sortOrder: sortOrder,
            thumbnailVersion: thumbnailVersion, attemptCount: attemptCount,
            lastAttemptAt: lastAttemptAt, nextAttemptAt: nextAttemptAt,
            downloadErrorKind: errorKind
        )
    }

    // MARK: - Bind Helpers

    // SQLITE_TRANSIENT (-1) tells SQLite to copy the string immediately so it
    // never holds a dangling pointer into a temporary Swift/NSString buffer.
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bind(stmt: OpaquePointer, index: Int32, text: String) {
        sqlite3_bind_text(stmt, index, text, -1, DatabaseService.sqliteTransient)
    }

    private func bindNullable(stmt: OpaquePointer, index: Int32, date: Date?) {
        if let date = date {
            sqlite3_bind_double(stmt, index, date.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindNullable(stmt: OpaquePointer, index: Int32, text: String?) {
        if let text = text {
            sqlite3_bind_text(stmt, index, text, -1, DatabaseService.sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }
}
