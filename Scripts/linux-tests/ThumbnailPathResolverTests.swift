import Foundation

// The thumbnail scheme handler's path policy, against a real directory tree
// with real symlinks (security SEC-14).

func runThumbnailPathResolverTests() {
    let fm = FileManager.default
    let base = NSTemporaryDirectory() + "lt-thumbs-\(UUID().uuidString)"
    let library = base + "/Library"
    let channel = library + "/kids-show/thumbnails"
    let elsewhere = base + "/elsewhere"
    defer { try? fm.removeItem(atPath: base) }

    func write(_ path: String, _ text: String = "x") {
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: path, contents: Data(text.utf8))
    }
    func link(_ path: String, to target: String) {
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: path, withDestinationPath: target)
    }
    func resolve(_ path: String, roots: [String]? = nil) -> ThumbnailPathResolver.Outcome {
        ThumbnailPathResolver.resolve(requestPath: path, roots: roots ?? [library])
    }
    func served(_ outcome: ThumbnailPathResolver.Outcome) -> String? {
        if case .serve(let p) = outcome { return p } else { return nil }
    }
    func refused(_ outcome: ThumbnailPathResolver.Outcome) -> Bool {
        if case .refuse = outcome { return true } else { return false }
    }

    write(channel + "/abc.jpg")
    write(channel + "/abc.PNG")
    write(channel + "/note.txt")
    write(elsewhere + "/secret.jpg")
    write(elsewhere + "/secret.txt")
    try? fm.createDirectory(atPath: channel + "/folder.jpg", withIntermediateDirectories: true)

    suite("ThumbnailPathResolver: ordinary thumbnails are served exactly as before")
    checkEqual(served(resolve(channel + "/abc.jpg")), channel + "/abc.jpg")
    checkEqual(served(resolve(channel + "/abc.PNG")), channel + "/abc.PNG", "extension is case-insensitive")
    checkEqual(served(resolve(channel + "/abc.jpg", roots: ["/nonexistent", library])), channel + "/abc.jpg", "any root may match")
    // A root spelled with a trailing slash or dots still matches.
    checkEqual(served(resolve(channel + "/abc.jpg", roots: [library + "/"])), channel + "/abc.jpg")
    checkEqual(served(resolve(library + "/./kids-show/thumbnails/../thumbnails/abc.jpg")), channel + "/abc.jpg", "lexical ..")

    suite("ThumbnailPathResolver: missing file is not a refusal")
    check(resolve(channel + "/not-generated-yet.jpg") == .missing)

    suite("ThumbnailPathResolver: policy refusals")
    check(refused(resolve(channel + "/note.txt")), "not an image")
    check(refused(resolve(elsewhere + "/secret.jpg")), "outside the library")
    check(refused(resolve(library + "/../elsewhere/secret.jpg")), "climbing out with ..")
    check(refused(resolve(channel + "/abc.jpg", roots: [])), "no roots")
    check(refused(resolve(channel + "/abc.jpg", roots: [""])), "empty root")
    check(refused(resolve(channel + "/abc.jpg", roots: ["/"])), "the filesystem root is never a library root")
    check(refused(resolve("")), "empty")
    check(refused(resolve("relative/path.jpg")), "relative")
    check(refused(resolve(channel + "/a\u{0}.jpg")), "NUL")
    check(refused(resolve(channel + "/folder.jpg")), "a directory named like an image")
    // A sibling folder whose name merely starts with the root's name.
    write(base + "/Library-evil/x.jpg")
    check(refused(resolve(base + "/Library-evil/x.jpg")), "prefix-sibling of the root")

    suite("ThumbnailPathResolver: dots in a legitimate name are fine")
    write(channel + "/Wait...jpg")
    checkEqual(served(resolve(channel + "/Wait...jpg")), channel + "/Wait...jpg", "the old substring '..' test is gone")

    suite("ThumbnailPathResolver: symbolic links")
    // x.jpg inside the library pointing at an image outside it.
    link(channel + "/out.jpg", to: elsewhere + "/secret.jpg")
    check(refused(resolve(channel + "/out.jpg")), "link to a file outside the library")
    // Link to a non-image outside (the classic /etc/passwd).
    link(channel + "/passwd.jpg", to: elsewhere + "/secret.txt")
    check(refused(resolve(channel + "/passwd.jpg")), "link to a non-image")
    // Link INSIDE the library to a non-image inside it.
    link(channel + "/inner-note.jpg", to: channel + "/note.txt")
    check(refused(resolve(channel + "/inner-note.jpg")), "link to a non-image inside the library")
    // Link inside the library to an image inside it: allowed, and the REAL path is returned.
    link(channel + "/alias.jpg", to: channel + "/abc.jpg")
    let aliasServed = served(resolve(channel + "/alias.jpg"))
    check(aliasServed != nil, "in-library alias is served")
    check(aliasServed.map { $0.hasSuffix("/abc.jpg") } ?? false, "the real file is read, not the link")
    // A symlinked channel folder pointing out of the library.
    link(library + "/escape", to: elsewhere)
    check(refused(resolve(library + "/escape/secret.jpg")), "symlinked folder leading outside")
    // Dangling link.
    link(channel + "/dangling.jpg", to: base + "/does-not-exist.jpg")
    check(!(served(resolve(channel + "/dangling.jpg")) != nil), "a dangling link is never served")

    suite("ThumbnailPathResolver: a symlinked library root still works")
    let realRoot = base + "/RealLib"
    write(realRoot + "/chan/thumbnails/t.jpg")
    let rootLink = base + "/LinkedLib"
    link(rootLink, to: realRoot)
    let viaLink = served(resolve(rootLink + "/chan/thumbnails/t.jpg", roots: [rootLink]))
    check(viaLink != nil, "path and root both go through the link")
    check(viaLink.map { $0.hasSuffix("/chan/thumbnails/t.jpg") } ?? false)
    check(served(resolve(realRoot + "/chan/thumbnails/t.jpg", roots: [rootLink])) != nil, "real path vs linked root")
    check(served(resolve(rootLink + "/chan/thumbnails/t.jpg", roots: [realRoot])) != nil, "linked path vs real root")

    suite("ThumbnailPathResolver: injected filesystem (pure rules)")
    do {
        let identity: (String) -> String = { $0 }
        func outcome(_ kind: LibraryPaths.FileKind) -> ThumbnailPathResolver.Outcome {
            ThumbnailPathResolver.resolve(requestPath: "/lib/c/t.jpg", roots: ["/lib"],
                                          fileKind: { _ in kind }, resolveSymlinks: identity)
        }
        check(outcome(.regularFile) == .serve(path: "/lib/c/t.jpg"))
        check(outcome(.missing) == .missing)
        check(refused(outcome(.directory)))
        check(refused(outcome(.symlink)))
        check(refused(outcome(.other)))
        // A resolver that maps the request outside the root.
        let out = ThumbnailPathResolver.resolve(requestPath: "/lib/c/t.jpg", roots: ["/lib"],
                                                fileKind: { _ in .regularFile },
                                                resolveSymlinks: { $0 == "/lib/c/t.jpg" ? "/etc/shadow.jpg" : $0 })
        check(refused(out), "link target outside the root")
        // A resolver that maps to a non-image inside the root.
        let nonImage = ThumbnailPathResolver.resolve(requestPath: "/lib/c/t.jpg", roots: ["/lib"],
                                                     fileKind: { _ in .regularFile },
                                                     resolveSymlinks: { $0 == "/lib/c/t.jpg" ? "/lib/c/secret.db" : $0 })
        check(refused(nonImage), "link target is not an image")
    }
}
