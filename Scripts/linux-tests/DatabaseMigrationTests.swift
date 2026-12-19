import Foundation
import SQLite3

// Migration 10 against REAL SQLite: build a genuine v9 database (migrations
// 1-9 only), put rows in it, upgrade, and check nothing was lost, defaults
// are right, the new table works, running again is a no-op, and a failure
// rolls everything back leaving user_version at 9 (PS-16).

private func dbmTempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lt-dbmig-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func dbmRawOpen(_ path: String) -> OpaquePointer? {
    var handle: OpaquePointer?
    guard sqlite3_open(path, &handle) == SQLITE_OK else { return nil }
    sqlite3_exec(handle, "PRAGMA foreign_keys=ON;", nil, nil, nil)
    return handle
}

@discardableResult
private func dbmExec(_ db: OpaquePointer, _ sql: String) -> Bool {
    var err: UnsafeMutablePointer<CChar>?
    let rc = sqlite3_exec(db, sql, nil, nil, &err)
    if rc != SQLITE_OK {
        print("  dbmExec error: \(err.map { String(cString: $0) } ?? "?") for: \(sql)")
        sqlite3_free(err)
    }
    return rc == SQLITE_OK
}

private func dbmScalarInt(_ db: OpaquePointer, _ sql: String) -> Int {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return -1 }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
    return Int(sqlite3_column_int64(stmt, 0))
}

private func dbmColumns(_ db: OpaquePointer, table: String) -> Set<String> {
    var stmt: OpaquePointer?
    var names = Set<String>()
    guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else { return names }
    defer { sqlite3_finalize(stmt) }
    while sqlite3_step(stmt) == SQLITE_ROW {
        if let c = sqlite3_column_text(stmt, 1) { names.insert(String(cString: c)) }
    }
    return names
}

private func dbmObjectExists(_ db: OpaquePointer, type: String, name: String) -> Bool {
    dbmScalarInt(db, "SELECT count(*) FROM sqlite_master WHERE type='\(type)' AND name='\(name)';") == 1
}

func runDatabaseMigrationTests() async {
    let newColumns: Set<String> = ["attempt_count", "last_attempt_at", "next_attempt_at", "error_kind"]

    suite("latestVersion is 10")
    checkEqual(DatabaseMigrations.latestVersion, 10)

    // ---- v9 fixture -> v10 --------------------------------------------------
    suite("v9 database upgrades to v10 without losing data")
    do {
        let dir = dbmTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("library.sqlite").path
        let backups = dir.appendingPathComponent("backups", isDirectory: true)

        let channelId = UUID()
        let readyId = UUID(), downloadingId = UUID(), errorId = UUID()

        let v9 = DatabaseService(path: path, backupsDirectory: backups, migrateUpTo: 9)
        do {
            try await v9.open()
            let v1 = try await v9.schemaVersion()
            checkEqual(v1, 9)
            try await v9.insertChannel(Channel(id: channelId, displayName: "Science", type: .custom, folderName: "science", sortOrder: 3))
        } catch { check(false, "v9 setup failed: \(error)") }
        await v9.close()

        // Videos at v9 shape (no retry columns) inserted with raw SQL, exactly
        // as a v9 build would have written them.
        if let raw = dbmRawOpen(path) {
            check(!dbmColumns(raw, table: "videos").contains("attempt_count"), "v9 must not have attempt_count yet")
            check(!dbmObjectExists(raw, type: "table", name: "channel_exclusions"))
            let sql = """
            INSERT INTO videos (id, channel_id, youtube_video_id, title, local_file_path, thumbnail_path,
              downloaded_at, duration_seconds, resume_position_seconds, download_state, download_progress,
              download_error, sort_order, thumbnail_version) VALUES
            ('\(readyId.uuidString)','\(channelId.uuidString)','aaaaaaaaaaa','Ready one','/lib/a.mp4','/lib/a.jpg',1000,61.5,12.25,'ready',1.0,NULL,0,2),
            ('\(downloadingId.uuidString)','\(channelId.uuidString)','bbbbbbbbbbb','Half way','/lib/b.mp4','',1001,0,0,'downloading',0.45,NULL,1,0),
            ('\(errorId.uuidString)','\(channelId.uuidString)','ccccccccccc','Broken','','',1002,0,0,'error',0,'HTTP Error 404',2,0);
            """
            check(dbmExec(raw, sql))
            sqlite3_close(raw)
        } else { check(false, "could not open raw handle") }

        let latest = DatabaseService(path: path, backupsDirectory: backups)
        do {
            try await latest.open()
            let v2 = try await latest.schemaVersion()
            checkEqual(v2, 10)

            let vids = try await latest.fetchVideos(forChannelId: channelId)
            checkEqual(vids.count, 3)
            let ready = vids.first { $0.id == readyId }
            checkEqual(ready?.title ?? "", "Ready one")
            checkEqual(ready?.localFilePath ?? "", "/lib/a.mp4")
            checkEqual(ready?.durationSeconds ?? 0, 61.5)
            checkEqual(ready?.resumePositionSeconds ?? 0, 12.25)
            checkEqual(ready?.thumbnailVersion ?? -1, 2)
            let dl = vids.first { $0.id == downloadingId }
            check(dl?.downloadState == .downloading)
            checkEqual(dl?.downloadProgress ?? 0, 0.45)
            let err = vids.first { $0.id == errorId }
            checkEqual(err?.downloadError ?? "", "HTTP Error 404")
            // New-column defaults on pre-existing rows.
            for v in vids {
                checkEqual(v.attemptCount, 0)
                check(v.lastAttemptAt == nil)
                check(v.nextAttemptAt == nil)
                check(v.downloadErrorKind == nil)
            }
            let channels = try await latest.fetchAllChannels()
            checkEqual(channels.count, 1)
            checkEqual(channels.first?.sortOrder ?? -1, 3)
        } catch { check(false, "upgrade failed: \(error)") }
        await latest.close()

        // Schema shape, checked independently of the service.
        if let raw = dbmRawOpen(path) {
            check(newColumns.isSubset(of: dbmColumns(raw, table: "videos")), "new columns present")
            check(dbmObjectExists(raw, type: "index", name: "idx_videos_state_retry"))
            check(dbmObjectExists(raw, type: "table", name: "channel_exclusions"))
            checkEqual(dbmColumns(raw, table: "channel_exclusions"), ["channel_id", "youtube_video_id", "deleted_at"])
            checkEqual(dbmScalarInt(raw, "PRAGMA user_version;"), 10)
            // Older tables untouched.
            check(dbmObjectExists(raw, type: "table", name: "playlists"))
            check(dbmObjectExists(raw, type: "table", name: "profile_hidden_channels"))
            // NOT NULL DEFAULT 0 on attempt_count: a v9-style INSERT (omits it) must still work.
            check(dbmExec(raw, "INSERT INTO videos (id, channel_id, youtube_video_id, title, downloaded_at) VALUES ('\(UUID().uuidString)','\(channelId.uuidString)','ddddddddddd','Old-build insert',5);"),
                  "an older build's INSERT must keep working after migration (rollback contract)")
            sqlite3_close(raw)
        }

        // AUDIT H4: the pre-migration snapshot is still taken for v9 -> v10.
        let snaps = (try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? []
        check(snaps.contains { $0.contains("pre-migration-v9") && $0.hasSuffix(".sqlite") }, "pre-migration backup exists: \(snaps)")

        // ---- idempotency: reopen at v10 --------------------------------------
        suite("re-running migrations is a no-op")
        let again = DatabaseService(path: path, backupsDirectory: backups)
        do {
            try await again.open()
            let v3 = try await again.schemaVersion()
            checkEqual(v3, 10)
            let v4 = try await again.fetchVideos(forChannelId: channelId).count
            checkEqual(v4, 4)
        } catch { check(false, "reopen failed: \(error)") }
        await again.close()
        let snapsAfter = (try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? []
        checkEqual(snapsAfter.count, snaps.count, "no extra backup when already at latest")

        // Calling the migration body directly on an already-migrated schema
        // (what a re-run after a lost user_version write would do) must not
        // hit "duplicate column".
        if let raw = dbmRawOpen(path) {
            do {
                try DatabaseMigrations.migration10DownloadRetryState(db: raw)
                try DatabaseMigrations.migration10DownloadRetryState(db: raw)
                check(true)
            } catch { check(false, "direct re-run threw: \(error)") }
            checkEqual(dbmScalarInt(raw, "PRAGMA user_version;"), 10)
            checkEqual(dbmColumns(raw, table: "videos").intersection(newColumns).count, 4)
            do {
                try DatabaseMigrations.run(db: raw)
                try DatabaseMigrations.run(db: raw)
                check(true)
            } catch { check(false, "run() twice threw: \(error)") }
            sqlite3_close(raw)
        }
    }

    // ---- partial schema: migration tolerates columns that already exist -------
    suite("migration 10 tolerates a partially-present schema")
    do {
        let dir = dbmTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("library.sqlite").path
        let v9 = DatabaseService(path: path, backupsDirectory: dir.appendingPathComponent("b"), migrateUpTo: 9)
        do { try await v9.open() } catch { check(false, "\(error)") }
        await v9.close()
        if let raw = dbmRawOpen(path) {
            // As if a previous attempt had added one column but user_version stayed 9.
            check(dbmExec(raw, "ALTER TABLE videos ADD COLUMN attempt_count INTEGER NOT NULL DEFAULT 0;"))
            do {
                try DatabaseMigrations.run(db: raw)
                check(true)
            } catch { check(false, "should not fail on duplicate column: \(error)") }
            checkEqual(dbmScalarInt(raw, "PRAGMA user_version;"), 10)
            checkEqual(dbmColumns(raw, table: "videos").intersection(newColumns).count, 4)
            sqlite3_close(raw)
        }
    }

    // ---- failure: everything rolls back, user_version stays 9 -----------------
    suite("failed migration 10 leaves the database at v9, untouched")
    do {
        let dir = dbmTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("library.sqlite").path
        let backups = dir.appendingPathComponent("backups", isDirectory: true)
        let v9 = DatabaseService(path: path, backupsDirectory: backups, migrateUpTo: 9)
        do { try await v9.open() } catch { check(false, "\(error)") }
        await v9.close()

        if let raw = dbmRawOpen(path) {
            // A TABLE squatting on the index name makes CREATE INDEX fail AFTER
            // the four ALTERs have already run inside the transaction.
            check(dbmExec(raw, "CREATE TABLE idx_videos_state_retry (x INTEGER);"))
            var threw = false
            do { try DatabaseMigrations.run(db: raw) } catch { threw = true }
            check(threw, "migration must fail on the name clash")
            checkEqual(dbmScalarInt(raw, "PRAGMA user_version;"), 9, "user_version must stay 9")
            check(dbmColumns(raw, table: "videos").intersection(newColumns).isEmpty, "ALTERs must be rolled back")
            check(!dbmObjectExists(raw, type: "table", name: "channel_exclusions"))
            // The connection must be usable again (no dangling transaction).
            check(dbmExec(raw, "BEGIN IMMEDIATE;") && dbmExec(raw, "ROLLBACK;"), "no transaction left open")
            sqlite3_close(raw)
        }

        // Through the service: open() throws, and once the obstacle is gone the
        // very next launch migrates cleanly (no "duplicate column" brick).
        let svc = DatabaseService(path: path, backupsDirectory: backups)
        var opened = true
        do { try await svc.open() } catch { opened = false }
        check(!opened, "open() must surface the migration failure")
        let svcOpen = await svc.isOpen
        check(!svcOpen)
        await svc.close()

        if let raw = dbmRawOpen(path) {
            check(dbmExec(raw, "DROP TABLE idx_videos_state_retry;"))
            sqlite3_close(raw)
        }
        let recovered = DatabaseService(path: path, backupsDirectory: backups)
        do {
            try await recovered.open()
            let v5 = try await recovered.schemaVersion()
            checkEqual(v5, 10)
        } catch { check(false, "recovery open failed: \(error)") }
        await recovered.close()
    }

    // ---- fresh install ----------------------------------------------------------
    suite("fresh database lands on v10 with no backup")
    do {
        let dir = dbmTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backups = dir.appendingPathComponent("backups", isDirectory: true)
        let fresh = DatabaseService(path: dir.appendingPathComponent("library.sqlite").path, backupsDirectory: backups)
        do {
            try await fresh.open()
            let v6 = try await fresh.schemaVersion()
            checkEqual(v6, 10)
        } catch { check(false, "\(error)") }
        await fresh.close()
        let snaps = (try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? []
        check(snaps.isEmpty, "a brand-new database has nothing worth backing up")
    }
}
