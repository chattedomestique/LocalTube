import Foundation

// MARK: - Thumbnail path policy (security SEC-14)
//
// `localtube-thumb://` serves images to the WebView. The path in the URL is
// untrusted text, so before a byte is read it must be:
//
//   1. absolute, NUL-free and lexically normalised (`..` collapsed);
//   2. an image by extension (jpg/jpeg/png/webp/gif);
//   3. resolved through symlinks, and the RESOLVED file must lie inside a
//      RESOLVED library root: a `x.jpg -> /etc/passwd` link planted in the
//      library, or a symlinked channel folder pointing elsewhere, is refused;
//   4. still an image by extension after resolution;
//   5. a regular file (not a directory, device or dangling link).
//
// Valid thumbnails resolve exactly as before. Filesystem access is injectable
// so the rules are unit-tested on Linux with real temp dirs and symlinks.

enum ThumbnailPathResolver {

    static let allowedExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif"]

    enum Outcome: Equatable, Sendable {
        /// Safe to read: this is the real file (symlinks resolved).
        case serve(path: String)
        /// Policy says no (outside the library, not an image, a link out ...).
        case refuse(reason: String)
        /// Allowed by policy but nothing is there (the common "thumbnail not
        /// generated yet" case: not worth a log line).
        case missing
    }

    static func resolve(
        requestPath: String,
        roots: [String],
        fileKind: (String) -> LibraryPaths.FileKind = LibraryPaths.fileKind(atPath:),
        resolveSymlinks: (String) -> String = LibraryPaths.resolvingSymlinks
    ) -> Outcome {
        guard !requestPath.isEmpty, !requestPath.contains("\0") else {
            return .refuse(reason: "empty or invalid path")
        }
        let lexical = LibraryPaths.lexicalNormalize(requestPath)
        guard !lexical.isEmpty, lexical != "/" else { return .refuse(reason: "not an absolute file path") }
        guard hasImageExtension(lexical) else { return .refuse(reason: "not an image file") }

        let usableRoots = roots.filter { !$0.isEmpty }
        guard !usableRoots.isEmpty else { return .refuse(reason: "no library root") }

        // Resolve the request and every root the same way, then compare the
        // physical locations.
        let resolved = LibraryPaths.lexicalNormalize(resolveSymlinks(lexical))
        guard !resolved.isEmpty else { return .refuse(reason: "unresolvable path") }
        let inside = usableRoots.contains { root in
            let resolvedRoot = LibraryPaths.lexicalNormalize(resolveSymlinks(LibraryPaths.lexicalNormalize(root)))
            guard !resolvedRoot.isEmpty, resolvedRoot != "/" else { return false }
            return resolved.hasPrefix(resolvedRoot + "/")
        }
        guard inside else { return .refuse(reason: "outside the library roots") }
        guard hasImageExtension(resolved) else { return .refuse(reason: "link target is not an image file") }

        switch fileKind(resolved) {
        case .regularFile: return .serve(path: resolved)
        case .missing:     return .missing
        case .directory:   return .refuse(reason: "is a directory")
        case .symlink:     return .refuse(reason: "unresolved symbolic link")
        case .other:       return .refuse(reason: "not a regular file")
        }
    }

    static func hasImageExtension(_ path: String) -> Bool {
        allowedExtensions.contains((path as NSString).pathExtension.lowercased())
    }
}
