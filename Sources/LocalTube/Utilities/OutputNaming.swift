import Foundation

// MARK: - Stable, id-based download file names (PLAN D6)
//
// Old scheme: `<slug(title)>-<uuid8>.mp4`, recomputed every attempt from a
// title that is re-fetched every attempt. If the title differed between
// attempts yt-dlp restarted from byte 0 and orphaned the `.part`
// (pipeline-files.md F4, reproduced). New scheme: `<youtubeId>-<uuid8>.mp4`,
// computed once, persisted at download start and never recomputed. Titles
// live only in the database.
//
// The `-<uuid8>` suffix convention is unchanged and this type is its single
// source of truth: library healing (find a renamed final file), `deleteFiles`
// (remove a video's leftovers) and in-flight adoption all match through
// `belongsToVideo` / `isFinalFile` instead of re-deriving the rule.
//
// Pure string and directory-listing logic. No file is ever created, moved or
// deleted here.

enum OutputNaming {

    // MARK: Ids

    /// `^[A-Za-z0-9_-]{11}$`: the only ids that may reach a file name or URL.
    static func isValidYouTubeId(_ id: String) -> Bool {
        String.isValidYouTubeVideoId(id)
    }

    /// The 8-character suffix key for a video row: the first 8 characters of
    /// `UUID.uuidString` (upper-case hex), exactly what existing files on
    /// disk carry.
    static func uuid8(of uuid: UUID) -> String {
        String(uuid.uuidString.prefix(8))
    }

    /// `"-" + uuid8`, the marker every file belonging to a video carries.
    static func suffix(uuid8: String) -> String { "-" + uuid8 }

    // MARK: Planned names

    /// `<id>-<uuid8>.mp4`, or nil when the id is not a valid YouTube id (the
    /// caller must fail the download as "Invalid video id" instead of
    /// building any name from it).
    static func plannedFileName(youtubeId: String, uuid: UUID) -> String? {
        guard isValidYouTubeId(youtubeId) else { return nil }
        return "\(youtubeId)-\(uuid8(of: uuid)).mp4"
    }

    /// `directory/<id>-<uuid8>.mp4`, or nil for an invalid id.
    static func plannedPath(youtubeId: String, uuid: UUID, in directory: String) -> String? {
        guard let name = plannedFileName(youtubeId: youtubeId, uuid: uuid) else { return nil }
        return (directory as NSString).appendingPathComponent(name)
    }

    // MARK: Matching (the shared suffix rule)

    /// The part of a file name before its first dot. Slugs and ids never
    /// contain a dot, so this is the "base" in `<base>.mp4.part`,
    /// `<base>.temp.mp4`, `<base>.f137.mp4`, `<base>.webp`, ...
    static func stem(of fileName: String) -> String {
        guard let dot = fileName.firstIndex(of: ".") else { return fileName }
        return String(fileName[..<dot])
    }

    /// True when `fileName` is one of the files a download of the video with
    /// this `uuid8` produces or leaves behind: the final `.mp4`, `.part`,
    /// `.ytdl`, `.temp.mp4`, `.fNNN.*` fragments, thumbnails. Anchored on the
    /// base name ending in `-<uuid8>`, so another video whose title merely
    /// contains `-<8 hex>` somewhere does not match. Case-insensitive (APFS
    /// is, and old names were written from `uuidString`).
    ///
    /// `youtubeId` (LM-6): uuid8 is only 32 random bits, so two videos of one
    /// channel can share it. A file named `<otherId>-<uuid8>` whose id is a
    /// DIFFERENT valid YouTube id then belongs to that other video and is not
    /// ours. Old title-slug names are lower-case, so only an id that carries an
    /// upper-case letter or `_` is treated as certainly foreign; slug names
    /// (and every name when `youtubeId` is nil) keep matching.
    static func belongsToVideo(fileName: String, uuid8: String, youtubeId: String? = nil) -> Bool {
        guard uuid8.count == 8 else { return false }
        let stemName = stem(of: fileName)
        let base = stemName.lowercased()
        let tail = suffix(uuid8: uuid8).lowercased()
        guard base.count > tail.count && base.hasSuffix(tail) else { return false }
        return !belongsToOtherId(base: stemName, youtubeId: youtubeId)
    }

    /// True when `base` is exactly `<11-char valid id>-<8 chars>` with an id
    /// that cannot be an old title slug and is not `youtubeId`.
    private static func belongsToOtherId(base: String, youtubeId: String?) -> Bool {
        guard let youtubeId, isValidYouTubeId(youtubeId), base.utf8.count == 11 + 9 else { return false }
        let prefix = String(base.prefix(11))
        guard prefix != youtubeId, isValidYouTubeId(prefix) else { return false }
        return prefix.utf8.contains { ($0 >= 65 && $0 <= 90) || $0 == 95 }   // A-Z or "_"
    }

    /// True when `fileName` is the video's *final* media file: base ends in
    /// `-<uuid8>` and the whole remainder is a single allowed extension (so
    /// `x-ID.mp4` qualifies, `x-ID.mp4.part` and `x-ID.temp.mp4` do not).
    static func isFinalFile(fileName: String, uuid8: String, extensions: Set<String>, youtubeId: String? = nil) -> Bool {
        guard belongsToVideo(fileName: fileName, uuid8: uuid8, youtubeId: youtubeId) else { return false }
        let remainder = fileName.dropFirst(stem(of: fileName).count)   // ".mp4"
        guard remainder.hasPrefix(".") else { return false }
        let ext = remainder.dropFirst().lowercased()
        return !ext.contains(".") && extensions.contains(ext)
    }

    // MARK: Adoption of in-flight old-scheme files

    /// One listing of a directory, indexed by the 8-character key every video
    /// file carries (`<base>-<uuid8>`), so N videos cost one `contentsOfDirectory`
    /// plus N dictionary lookups instead of N listings (UP-4/GB-9). Value type,
    /// safe to build off the main actor.
    struct DirectorySnapshot: Sendable {
        let directory: String
        /// lower-cased last 8 characters of the base name -> file names
        fileprivate let namesByKey: [String: [String]]
        /// Every entry name of the directory, in listing order.
        let allNames: [String]
        var isEmpty: Bool { allNames.isEmpty }
    }

    /// nil when the directory cannot be listed (missing, unreadable).
    static func snapshot(of directory: String) -> DirectorySnapshot? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return nil }
        var index: [String: [String]] = [:]
        for name in names {
            let base = stem(of: name).lowercased()
            guard base.count > 9 else { continue }
            index[String(base.suffix(8)), default: []].append(name)
        }
        return DirectorySnapshot(directory: directory, namesByKey: index, allNames: names)
    }

    /// Looks in `directory` for files left by an earlier attempt for this
    /// video under the old title-based scheme (or the new one) and returns
    /// the base `.mp4` path to continue with, so yt-dlp resumes the existing
    /// `.part` instead of starting over under a new name. Nil when nothing of
    /// this video is there.
    ///
    /// Recognised: `<x>-<uuid8>.mp4`, `.mp4.part`, `.mp4.ytdl`, `.mp4.temp`,
    /// `.temp.mp4`, and `.fNNN.<ext>[.part]` format fragments. If several
    /// different bases exist (e.g. two earlier titles), the one with a
    /// finished `.mp4` wins, else the one with the most bytes on disk, else
    /// the lexicographically smallest, so the choice is deterministic.
    static func adoptExisting(in directory: String, uuid8: String, youtubeId: String? = nil) -> String? {
        guard uuid8.count == 8, let snap = snapshot(of: directory) else { return nil }
        return adoptExisting(in: snap, uuid8: uuid8, youtubeId: youtubeId)
    }

    /// `adoptExisting` over an already-taken listing (see `snapshot(of:)`).
    static func adoptExisting(in snapshot: DirectorySnapshot, uuid8: String, youtubeId: String? = nil) -> String? {
        guard uuid8.count == 8,
              let candidates = snapshot.namesByKey[uuid8.lowercased()] else { return nil }
        let directory = snapshot.directory

        var basesByLower: [String: String] = [:]   // lowercased base -> actual base
        var bytes: [String: Int64] = [:]
        var hasFinal: Set<String> = []

        for name in candidates where belongsToVideo(fileName: name, uuid8: uuid8, youtubeId: youtubeId) {
            let rest = String(name.dropFirst(stem(of: name).count)).lowercased()   // e.g. ".mp4.part"
            guard isDownloadArtifact(rest) else { continue }
            let base = stem(of: name)
            let key = base.lowercased()
            basesByLower[key] = basesByLower[key] ?? base
            let path = (directory as NSString).appendingPathComponent(name)
            let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
            bytes[key, default: 0] += size
            if rest == ".mp4" && size > 0 { hasFinal.insert(key) }
        }
        guard !basesByLower.isEmpty else { return nil }

        let winner = basesByLower.keys.sorted { a, b in
            let fa = hasFinal.contains(a), fb = hasFinal.contains(b)
            if fa != fb { return fa }
            let ba = bytes[a] ?? 0, bb = bytes[b] ?? 0
            if ba != bb { return ba > bb }
            return a < b
        }.first
        guard let key = winner, let base = basesByLower[key] else { return nil }
        return (directory as NSString).appendingPathComponent(base + ".mp4")
    }

    /// Names (from `names`) of this video's PARTIAL download artefacts that are
    /// not part of the finished `finalFileName`: `.part`, `.ytdl`, `.temp`,
    /// `.temp.mp4`, `.fNNN.*` fragments, under the winning base or under an
    /// earlier title's base (UP-3). Never a finished `.mp4`, a thumbnail or
    /// another video's file. Pure; the caller deletes with the containment check.
    static func staleArtifactNames(in names: [String], uuid8: String, youtubeId: String?,
                                   keepingFinalFileName finalFileName: String) -> [String] {
        let keep = finalFileName.lowercased()
        return names.filter { name in
            guard belongsToVideo(fileName: name, uuid8: uuid8, youtubeId: youtubeId),
                  name.lowercased() != keep else { return false }
            let rest = String(name.dropFirst(stem(of: name).count)).lowercased()
            guard rest != ".mp4", isDownloadArtifact(rest) else { return false }
            return true
        }
    }

    /// The suffix after the base that marks a yt-dlp download artefact of an
    /// mp4 download (not a thumbnail, sidecar or unrelated file).
    private static func isDownloadArtifact(_ rest: String) -> Bool {
        switch rest {
        case ".mp4", ".mp4.part", ".mp4.ytdl", ".mp4.temp", ".temp.mp4": return true
        default: break
        }
        // Per-format fragments: ".f137.mp4", ".f140.m4a.part", ".f251.webm", ...
        guard rest.hasPrefix(".f") else { return false }
        let parts = rest.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0].count >= 2,
              parts[0].dropFirst().allSatisfy({ $0.isNumber || $0 == "-" || $0.isLetter }) else { return false }
        let ext = parts[1]
        guard ["mp4", "m4a", "webm", "opus", "mkv", "mov"].contains(String(ext)) else { return false }
        return parts.count == 2 || (parts.count == 3 && (parts[2] == "part" || parts[2] == "ytdl"))
    }
}
