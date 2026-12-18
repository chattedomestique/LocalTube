import Foundation

// LibraryPaths.isSafeToDelete on a real temp directory, plus the injectable
// probe form (security SEC-03).
func runLibraryPathsSafetyTests() {
    let fm = FileManager.default
    let base = NSTemporaryDirectory() + "lt-pathsafety-\(UUID().uuidString)"
    defer { try? fm.removeItem(atPath: base) }
    let root = base + "/Library"
    let chan = root + "/channel/videos"
    let outside = base + "/Outside"
    for d in [chan, outside, root + "/Bare Folder", outside + "/sub"] {
        try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
    }
    func write(_ path: String, _ text: String = "x") { _ = fm.createFile(atPath: path, contents: Data(text.utf8)) }
    write(chan + "/video-1A2B3C4D.mp4")
    write(chan + "/thumb.jpg")
    write(chan + "/we ird 'name' é.mp4")
    write(outside + "/secret.txt")
    write(outside + "/sub/deep.txt")
    // Symlinks: to an outside file, to an outside directory, and inside the library.
    try? fm.createSymbolicLink(atPath: chan + "/link-to-file.mp4", withDestinationPath: outside + "/secret.txt")
    try? fm.createSymbolicLink(atPath: root + "/link-to-dir", withDestinationPath: outside)
    try? fm.createSymbolicLink(atPath: chan + "/inside-link.mp4", withDestinationPath: chan + "/video-1A2B3C4D.mp4")
    // A channel folder that is itself a symlink out of the library.
    try? fm.createSymbolicLink(atPath: root + "/escaped-channel", withDestinationPath: outside)

    func safe(_ p: String, roots: [String]? = nil) -> Bool { LibraryPaths.isSafeToDelete(path: p, roots: roots ?? [root]) }

    suite("isSafeToDelete on a real directory")
    check(safe(chan + "/video-1A2B3C4D.mp4"), "regular file inside the root")
    check(safe(chan + "/thumb.jpg"))
    check(safe(chan + "/we ird 'name' é.mp4"), "odd file names are fine")
    check(safe(chan + "/video-1A2B3C4D.mp4", roots: [root + "/"]), "root with trailing slash")
    check(safe(chan + "/video-1A2B3C4D.mp4", roots: ["/nonexistent", root]), "any of several roots")
    check(!safe(root), "the root itself")
    check(!safe(root + "/"), "the root with a trailing slash")
    check(!safe(chan), "a directory")
    check(!safe(root + "/channel"), "a channel folder")
    check(!safe(root + "/Bare Folder"), "an empty directory")
    check(!safe(chan + "/link-to-file.mp4"), "symlink to an outside file")
    check(!safe(chan + "/inside-link.mp4"), "even a symlink to a file inside the library")
    check(!safe(root + "/link-to-dir"), "symlink to a directory")
    check(!safe(root + "/link-to-dir/secret.txt"), "file reached through a symlinked directory")
    check(!safe(root + "/escaped-channel/secret.txt"), "file in a channel folder symlinked out of the library")
    check(!safe(chan + "/does-not-exist.mp4"), "missing file")
    check(!safe(outside + "/secret.txt"), "a real file outside the roots")
    check(!safe(chan + "/../../../Outside/secret.txt"), ".. climbing out of the root")
    check(!safe(root + "/channel/../../Outside/sub/deep.txt"), ".. via a sibling")
    check(safe(root + "/channel/../channel/videos/thumb.jpg"), ".. that stays inside is normalised and allowed")
    check(!safe(root + "/../Library-evil/x"), "sibling directory sharing the prefix")
    check(!safe(root + "bc/x.mp4"), "string-prefix lookalike (/a/b vs /a/bc)")
    check(!safe(""), "empty path")
    check(!safe("/"), "filesystem root")
    check(!safe(chan + "/video\0.mp4"), "NUL byte")
    check(!safe(chan + "/video-1A2B3C4D.mp4", roots: []), "no roots known")
    check(!safe(chan + "/video-1A2B3C4D.mp4", roots: [""]), "empty root")
    check(!safe(chan + "/video-1A2B3C4D.mp4", roots: ["/"]), "'/' is never accepted as a root")
    check(!safe(chan + "/video-1A2B3C4D.mp4", roots: [outside]), "file is not under a different root")
    // The known-roots form: a path under an old root is accepted against that old root.
    check(safe(outside + "/sub/deep.txt", roots: [root, outside]), "second root in the list")
    check(!safe(outside, roots: [root, outside]), "a known root itself, even as the second root")

    suite("isSafeToDelete with injected probes (no disk)")
    var probed: [String] = []
    let kinds: [String: LibraryPaths.FileKind] = ["/lib/c/a.mp4": .regularFile, "/lib/c/dir": .directory,
                                                   "/lib/c/ln": .symlink, "/lib/c/fifo": .other]
    let probe: (String) -> LibraryPaths.FileKind = { p in probed.append(p); return kinds[p] ?? .missing }
    let ident: (String) -> String = { $0 }
    check(LibraryPaths.isSafeToDelete(path: "/lib/c/a.mp4", roots: ["/lib"], fileKind: probe, resolve: ident))
    check(!LibraryPaths.isSafeToDelete(path: "/lib/c/dir", roots: ["/lib"], fileKind: probe, resolve: ident))
    check(!LibraryPaths.isSafeToDelete(path: "/lib/c/ln", roots: ["/lib"], fileKind: probe, resolve: ident))
    check(!LibraryPaths.isSafeToDelete(path: "/lib/c/fifo", roots: ["/lib"], fileKind: probe, resolve: ident))
    check(!LibraryPaths.isSafeToDelete(path: "/lib/c/gone", roots: ["/lib"], fileKind: probe, resolve: ident))
    check(!LibraryPaths.isSafeToDelete(path: "/lib", roots: ["/lib"], fileKind: probe, resolve: ident))
    probed.removeAll()
    check(!LibraryPaths.isSafeToDelete(path: "/etc/passwd", roots: ["/lib"], fileKind: probe, resolve: ident))
    check(probed.isEmpty, "paths outside the roots are rejected before touching the disk")
    check(!LibraryPaths.isSafeToDelete(path: "/lib/c/a.mp4", roots: ["/lib"], fileKind: probe,
                                       resolve: { p in p == "/lib/c" ? "/elsewhere/c" : p }),
          "parent resolving outside the root is rejected")
    check(LibraryPaths.isSafeToDelete(path: "/lib/c/a.mp4", roots: ["/lib"], fileKind: probe,
                                      resolve: { p in p == "/lib/c" ? "/lib/real-c" : p }),
          "parent resolving to another place inside the root is fine")
    check(LibraryPaths.isSafeToDelete(path: "/lib/c/a.mp4", roots: ["/lib"], fileKind: probe,
                                      resolve: { p in "/private" + p }),
          "consistent symlinked-root resolution (e.g. /var -> /private/var) is accepted")
    check(!LibraryPaths.isSafeToDelete(path: "/lib/c/a.mp4", roots: ["/lib"], fileKind: probe, resolve: { _ in "/" }),
          "everything resolving to / is refused")
    checkEqual(LibraryPaths.lexicalNormalize("/a//b/./c/../d/"), "/a/b/d")
    checkEqual(LibraryPaths.lexicalNormalize("/../.."), "/")
    checkEqual(LibraryPaths.lexicalNormalize("relative/path"), "")

    suite("fileKind(atPath:) default probe")
    checkEqual(LibraryPaths.fileKind(atPath: chan + "/thumb.jpg"), .regularFile)
    checkEqual(LibraryPaths.fileKind(atPath: chan), .directory)
    checkEqual(LibraryPaths.fileKind(atPath: chan + "/link-to-file.mp4"), .symlink)
    checkEqual(LibraryPaths.fileKind(atPath: root + "/link-to-dir"), .symlink)
    checkEqual(LibraryPaths.fileKind(atPath: chan + "/nope"), .missing)
}
