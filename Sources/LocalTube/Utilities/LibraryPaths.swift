import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// MARK: - Library Paths
//
// Pure path arithmetic for the download library. The database stores
// absolute paths (video file, thumbnail, banner); everything that needs
// to reason about "is this file inside the library?" or "what would this
// path be under a different root?" goes through here so the rules live
// in exactly one place.
//
// All functions are string-based and never touch the filesystem, except the
// clearly marked same-file and deletion-safety helpers below. The deletion
// helpers' filesystem access is injectable so they stay unit-testable.

enum LibraryPaths {

    /// Standardizes a path: resolves `..`/`.`, collapses duplicate
    /// separators, expands `~`, and strips any trailing slash.
    static func normalize(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let expanded = (path as NSString).expandingTildeInPath
        var standardized = (expanded as NSString).standardizingPath
        while standardized.count > 1 && standardized.hasSuffix("/") {
            standardized.removeLast()
        }
        return standardized
    }

    /// True when `path` is `root` itself or lives somewhere beneath it.
    /// Both sides are normalized first so "/a/b/" and "/a/b" compare equal
    /// and "/a/bc" is *not* considered inside "/a/b".
    static func isPath(_ path: String, under root: String) -> Bool {
        let p = normalize(path)
        let r = normalize(root)
        guard !p.isEmpty, !r.isEmpty else { return false }
        if p == r { return true }
        return p.hasPrefix(r + "/")
    }

    /// The portion of `path` after `root` (no leading slash), or nil when
    /// `path` isn't inside `root`.
    static func relativePath(of path: String, under root: String) -> String? {
        let p = normalize(path)
        let r = normalize(root)
        guard !p.isEmpty, !r.isEmpty else { return nil }
        if p == r { return "" }
        guard p.hasPrefix(r + "/") else { return nil }
        return String(p.dropFirst(r.count + 1))
    }

    /// Rewrites `path` from `oldRoot` to `newRoot`, or returns nil when
    /// `path` isn't inside `oldRoot`.
    static func rebase(_ path: String, from oldRoot: String, to newRoot: String) -> String? {
        guard let rel = relativePath(of: path, under: oldRoot) else { return nil }
        let n = normalize(newRoot)
        return rel.isEmpty ? n : (n as NSString).appendingPathComponent(rel)
    }

    /// Given a stored path and the set of roots the library has lived in,
    /// returns the root the path belongs to (longest match wins), if any.
    static func root(of path: String, among roots: [String]) -> String? {
        let candidates = roots
            .map(normalize)
            .filter { !$0.isEmpty && isPath(path, under: $0) }
        return candidates.max { $0.count < $1.count }
    }

    /// Candidate locations for `path` if the library has moved: the path
    /// itself first, then the same relative path under `currentRoot` for
    /// every historical root it could have belonged to.
    static func candidateLocations(for path: String, currentRoot: String, knownRoots: [String]) -> [String] {
        var out: [String] = []
        let normalized = normalize(path)
        guard !normalized.isEmpty else { return out }
        out.append(normalized)
        for old in knownRoots {
            guard let rebased = rebase(normalized, from: old, to: currentRoot),
                  !out.contains(rebased) else { continue }
            out.append(rebased)
        }
        return out
    }

    /// The folders a leftover download process of ours could be writing into,
    /// for `ProcessReaper.sweepLegacyOrphans` (UP-7): the current library root
    /// and every root the library has lived in. Each appears as stored AND
    /// normalized (an older build's command line carries the stored spelling),
    /// absolute, without trailing slashes or duplicates; "" and "/" are dropped
    /// because they would match every path.
    static func legacySweepRoots(current: String?, known: [String]) -> [String] {
        var out: [String] = []
        for raw in (current.map { [$0] } ?? []) + known {
            for candidate in [raw, normalize(raw)] {
                var trimmed = candidate
                while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
                guard trimmed.count > 1, trimmed.hasPrefix("/"), !out.contains(trimmed) else { continue }
                out.append(trimmed)
            }
        }
        return out
    }

    /// A filesystem-safe single path component. Rejects anything that
    /// could climb out of its parent directory.
    static func isSafeComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    // MARK: - Same-file protection (relocation merge, RM-2)

    /// Device and inode of the file `path` finally points at (every symlink
    /// followed), or nil when it does not exist. Two paths with the same
    /// identity are the same bytes on disk, however they are spelled: a
    /// symlinked folder, a case-variant path on a case-insensitive volume, a
    /// hard link.
    static func fileIdentity(atPath path: String) -> (device: UInt64, inode: UInt64)? {
        guard !path.isEmpty else { return nil }
        let resolved = resolvingSymlinks(path)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved),
              let device = (attrs[.systemNumber] as? NSNumber)?.uint64Value,
              let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value else { return nil }
        return (device, inode)
    }

    /// True when both paths exist and are physically the same file or folder.
    /// A merge must never delete "the source" when this holds: there is no
    /// second copy.
    static func isSamePhysicalFile(_ a: String, _ b: String) -> Bool {
        guard let x = fileIdentity(atPath: a), let y = fileIdentity(atPath: b) else { return false }
        return x.device == y.device && x.inode == y.inode
    }

    /// True when `partial` is a regular file that is not longer than `whole`
    /// and holds exactly the first `partial`-size bytes of `whole`: an
    /// unfinished copy of it (an interrupted move). Streams in 1 MB chunks;
    /// false on any read error or when either is not a regular file.
    static func isLeadingPortion(ofFile whole: String, partial: String) -> Bool {
        guard fileKind(atPath: whole) == .regularFile, fileKind(atPath: partial) == .regularFile,
              let wholeSize = fileSize(atPath: whole), let partialSize = fileSize(atPath: partial),
              partialSize <= wholeSize else { return false }
        guard let fw = fopen(whole, "rb") else { return false }
        defer { fclose(fw) }
        guard let fp = fopen(partial, "rb") else { return false }
        defer { fclose(fp) }
        let chunk = 1 << 20
        var bufW = [UInt8](repeating: 0, count: chunk)
        var bufP = [UInt8](repeating: 0, count: chunk)
        var remaining = partialSize
        while remaining > 0 {
            let want = Int(min(Int64(chunk), remaining))
            let gotP = fread(&bufP, 1, want, fp)
            let gotW = fread(&bufW, 1, want, fw)
            guard gotP == want, gotW == want else { return false }
            if memcmp(bufW, bufP, want) != 0 { return false }
            remaining -= Int64(want)
        }
        return true
    }

    /// Size in bytes (`lstat` semantics), nil when unreadable.
    static func fileSize(atPath path: String) -> Int64? {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value
    }

    // MARK: - Deletion safety (security SEC-03)

    /// What a path is on disk, as far as deletion safety cares. `lstat`
    /// semantics: a symlink is reported as `.symlink`, never as its target.
    enum FileKind: Equatable, Sendable {
        case regularFile, directory, symlink, other, missing
    }

    /// Default file-type probe (does not follow a final symlink).
    static func fileKind(atPath path: String) -> FileKind {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let type = attrs[.type] as? FileAttributeType else { return .missing }
        switch type {
        case .typeRegular:      return .regularFile
        case .typeDirectory:    return .directory
        case .typeSymbolicLink: return .symlink
        default:                return .other
        }
    }

    /// Default symlink resolver for the parent directory.
    static func resolvingSymlinks(_ path: String) -> String {
        (path as NSString).resolvingSymlinksInPath
    }

    /// Purely lexical normalisation for the deletion check: absolute paths
    /// only, `.`/`..`/duplicate separators collapsed, tilde expanded, and --
    /// unlike `normalize` -- NEVER resolves symlinks (`standardizingPath` may,
    /// which would make a link to a library file look like the file itself).
    /// Returns "" for a relative path.
    static func lexicalNormalize(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return "" }
        var parts: [Substring] = []
        for component in expanded.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(component)
        }
        return "/" + parts.joined(separator: "/")
    }

    /// True only when removing `path` cannot take anything but one library
    /// file with it: it lies strictly inside one of `roots` (not the root
    /// itself), it is a regular file (no directory -- `removeItem` is
    /// recursive -- and no symlink), and no directory above it escapes the
    /// root through a symlink. `fileKind` and `resolve` are injectable so the
    /// rules can be tested without touching a real disk.
    static func isSafeToDelete(
        path: String,
        roots: [String],
        fileKind: (String) -> FileKind = LibraryPaths.fileKind(atPath:),
        resolve: (String) -> String = LibraryPaths.resolvingSymlinks
    ) -> Bool {
        guard !path.isEmpty, !path.contains("\0") else { return false }
        let target = lexicalNormalize(path)
        guard target != "/", !target.isEmpty else { return false }
        // Lexical containment, strictly below a root.
        let validRoots = roots.map(lexicalNormalize).filter { !$0.isEmpty && $0 != "/" }
        guard let root = validRoots
            .filter({ target.hasPrefix($0 + "/") })
            .max(by: { $0.count < $1.count }) else { return false }
        // Only a regular file. A directory would be removed recursively and
        // a symlink would hide what is really being deleted.
        guard fileKind(target) == .regularFile else { return false }
        // Physical containment: a symlinked channel folder must not let a
        // lexically-inside path point outside the library.
        let parent = (target as NSString).deletingLastPathComponent
        let resolvedParent = lexicalNormalize(resolve(parent))
        let resolvedRoot = lexicalNormalize(resolve(root))
        guard !resolvedParent.isEmpty, !resolvedRoot.isEmpty, resolvedRoot != "/" else { return false }
        return resolvedParent == resolvedRoot || resolvedParent.hasPrefix(resolvedRoot + "/")
    }
}
