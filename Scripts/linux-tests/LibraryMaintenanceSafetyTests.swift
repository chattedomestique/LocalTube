import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Library maintenance safety (PLAN W5b: SEC-03, F10/L12, F11/L13, F16, PS-07):
//  * `deleteFiles` only removes regular files inside a library root that
//    belong to the video (real temp dirs: symlink, directory, outside root);
//  * the mass-missing threshold is a pure function;
//  * the relocation merge never deletes a source file unless the destination
//    is verified (pure decision + real directories);
//  * `verify()` end to end: hold on mass-missing, requeue below the limit,
//    partial/fragment files, queued videos' `.part` is not a stray, id-suffix
//    healing, adoption of a finished file at a reserved path.

private func lmsTempDir(_ tag: String = "lms") -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lt-\(tag)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func lmsWrite(_ path: String, _ bytes: Int = 16, fill: UInt8 = 0x41) {
    try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    _ = FileManager.default.createFile(atPath: path, contents: Data(repeating: fill, count: bytes))
}

private func lmsExists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

private func lmsFindTool(_ name: String) -> String? {
    ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        .map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

@MainActor
func runLibraryMaintenanceSafetyTests() async {

    // ===== mass-missing threshold =======================================================
    suite("massMissing: pure threshold max(5, 25 % of ready)")
    typealias LM = LibraryMaintenanceService
    check(LM.massMissingLimit(readyCount: 0) == 5)
    check(LM.massMissingLimit(readyCount: 10) == 5)
    check(LM.massMissingLimit(readyCount: 20) == 5)
    check(LM.massMissingLimit(readyCount: 100) == 25)
    check(!LM.shouldHoldRequeue(missing: 0, ready: 0))
    check(!LM.shouldHoldRequeue(missing: 5, ready: 10), "exactly the floor is believed")
    check(LM.shouldHoldRequeue(missing: 6, ready: 10))
    check(LM.shouldHoldRequeue(missing: 10, ready: 10), "everything missing")
    check(!LM.shouldHoldRequeue(missing: 25, ready: 100))
    check(LM.shouldHoldRequeue(missing: 26, ready: 100))
    check(!LM.shouldHoldRequeue(missing: 250, ready: 1000))
    check(LM.shouldHoldRequeue(missing: 251, ready: 1000))
    check(LM.shouldHoldRequeue(missing: 6, ready: 0))
    let message = LM.massMissingMessage(missing: 12)
    checkEqual(message, "12 files are missing — looks like the library volume changed; not re-downloading automatically. Run Verify again after checking the drive.")

    // ===== file-name rules ===============================================================
    suite("isPartialArtifact / uuid8Key")
    for name in ["abc-ABCDEF12.mp4.part", "abc-ABCDEF12.mp4.ytdl", "abc-ABCDEF12.temp.mp4", "abc-ABCDEF12.f137.mp4",
                 "abc-ABCDEF12.f140.m4a.part", "x.tmp", "abc-ABCDEF12.mp4.part-Frag3", "abc-ABCDEF12.TEMP.MP4"] {
        check(LM.isPartialArtifact(fileName: name), "\(name) is a partial artifact")
    }
    for name in ["abc-ABCDEF12.mp4", "abc-ABCDEF12.jpg", "banner.jpg", "my.video-ABCDEF12.mp4x", "abc-ABCDEF12.webp"] {
        check(!LM.isPartialArtifact(fileName: name), "\(name) is not")
    }
    checkEqual(LM.uuid8Key(ofFileName: "dQw4w9WgXcQ-abcdef12.mp4.part") ?? "", "ABCDEF12")
    checkEqual(LM.uuid8Key(ofFileName: "some-title-ABCDEF12.mp4") ?? "", "ABCDEF12")
    check(LM.uuid8Key(ofFileName: "short.mp4") == nil)
    check(LM.uuid8Key(ofFileName: "bannerbanner.jpg") == nil)

    // ===== deleteFiles containment ======================================================
    suite("deleteFiles: only this video's regular files inside a library root")
    let base = lmsTempDir("del")
    defer { try? FileManager.default.removeItem(at: base) }
    let root = base.appendingPathComponent("library").path
    let outside = base.appendingPathComponent("outside").path
    let oldRoot = base.appendingPathComponent("old-library").path
    try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)

    let channel = Channel(displayName: "Chan", type: .custom, folderName: "chan")
    let vid = UUID(uuidString: "ABCDEF12-0000-0000-0000-000000000001")!
    let video0 = Video(id: vid, channelId: channel.id, youtubeVideoId: "dQw4w9WgXcQ", title: "T")
    let vdir = channel.videosPath(rootFolder: root)
    let tdir = channel.thumbnailsPath(rootFolder: root)

    let main = vdir + "/dQw4w9WgXcQ-ABCDEF12.mp4"
    let part = vdir + "/dQw4w9WgXcQ-ABCDEF12.mp4.part"
    let temp = vdir + "/dQw4w9WgXcQ-ABCDEF12.temp.mp4"
    let frag = vdir + "/dQw4w9WgXcQ-ABCDEF12.f137.mp4"
    let sideThumb = vdir + "/dQw4w9WgXcQ-ABCDEF12.jpg"
    let oldScheme = vdir + "/my-old-title-ABCDEF12.mp4"
    let thumb = tdir + "/\(vid.uuidString).jpg"
    let other = vdir + "/dQw4w9WgXcQ-ABCDEF99.mp4"                      // another video
    let lookalike = vdir + "/prefix-ABCDEF12-tail.mp4"                  // contains the suffix but does not END with it
    let nested = vdir + "/dir-ABCDEF12.mp4"                              // a directory with a matching name
    let secret = outside + "/secret.mp4"
    let linkTarget = outside + "/linked-target.mp4"
    for p in [main, part, temp, frag, sideThumb, oldScheme, thumb, other, lookalike, secret, linkTarget] { lmsWrite(p) }
    try? FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
    lmsWrite(nested + "/inner.txt")
    // A symlink that matches the video's suffix and points outside.
    let link = vdir + "/link-ABCDEF12.mp4"
    try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: linkTarget)

    var v = video0
    v.localFilePath = main
    v.thumbnailPath = thumb
    await LibraryMaintenanceService.deleteFiles(for: v, channel: channel, rootFolder: root)
    for p in [main, part, temp, frag, sideThumb, oldScheme, thumb] { check(!lmsExists(p), "removed \(p)") }
    check(lmsExists(other), "another video's file is untouched")
    check(lmsExists(lookalike), "'contains' is not 'belongs to': suffix-in-the-middle file untouched")
    check(lmsExists(nested + "/inner.txt"), "a directory is never removed (removeItem would be recursive)")
    check((try? FileManager.default.destinationOfSymbolicLink(atPath: link)) == linkTarget, "symlink itself kept")
    check(lmsExists(linkTarget), "the symlink's outside target is untouched")
    check(lmsExists(secret))

    suite("deleteFiles: a stored path outside the library, the root, or a directory is refused")
    var evil = video0
    evil.localFilePath = secret                       // outside every root
    evil.thumbnailPath = base.path                    // an ancestor directory
    await LibraryMaintenanceService.deleteFiles(for: evil, channel: channel, rootFolder: root)
    check(lmsExists(secret), "outside-root path refused")
    check(lmsExists(base.path))
    evil.localFilePath = root                         // the root itself
    evil.thumbnailPath = channel.folderPath(rootFolder: root)    // the channel folder
    await LibraryMaintenanceService.deleteFiles(for: evil, channel: channel, rootFolder: root)
    check(lmsExists(root) && lmsExists(vdir) && lmsExists(other), "root and channel folder survive")
    evil.localFilePath = "../../../etc/passwd"
    evil.thumbnailPath = root + "/../outside/secret.mp4"      // lexical escape
    await LibraryMaintenanceService.deleteFiles(for: evil, channel: channel, rootFolder: root)
    check(lmsExists(secret), "'..' escape refused")
    evil.localFilePath = link                         // a symlink stored as the video path
    evil.thumbnailPath = ""
    await LibraryMaintenanceService.deleteFiles(for: evil, channel: channel, rootFolder: root)
    check(lmsExists(linkTarget), "stored symlink path refused")

    suite("deleteFiles: no known root => nothing is deleted")
    var noRoot = video0
    noRoot.localFilePath = other
    await LibraryMaintenanceService.deleteFiles(for: noRoot, channel: channel, rootFolder: nil)
    check(lmsExists(other))
    await LibraryMaintenanceService.deleteFiles(for: noRoot, channel: channel, rootFolder: "")
    check(lmsExists(other))

    suite("deleteFiles: files under a previous (known) root are removed")
    let oldMain = channel.videosPath(rootFolder: oldRoot) + "/dQw4w9WgXcQ-ABCDEF12.mp4"
    lmsWrite(oldMain)
    var oldVideo = video0
    oldVideo.localFilePath = oldMain
    await LibraryMaintenanceService.deleteFiles(for: oldVideo, channel: channel, rootFolder: root)
    check(lmsExists(oldMain), "an unknown old root is not trusted")
    await LibraryMaintenanceService.deleteFiles(for: oldVideo, channel: channel, rootFolder: root, knownRoots: [oldRoot, root])
    check(!lmsExists(oldMain), "known root: deleted")

    suite("deleteFiles: a channel folder that is a symlink out of the library is not followed")
    let escapeChannel = Channel(displayName: "Esc", type: .custom, folderName: "esc")
    let escVideoDir = escapeChannel.videosPath(rootFolder: root)
    let outsideVideos = outside + "/esc-videos"
    try? FileManager.default.createDirectory(atPath: outsideVideos, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: (escVideoDir as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try? FileManager.default.createSymbolicLink(atPath: escVideoDir, withDestinationPath: outsideVideos)
    lmsWrite(outsideVideos + "/x-ABCDEF12.mp4")
    var escVideo = video0
    escVideo.localFilePath = escVideoDir + "/x-ABCDEF12.mp4"     // lexically inside, physically outside
    await LibraryMaintenanceService.deleteFiles(for: escVideo, channel: escapeChannel, rootFolder: root)
    check(lmsExists(outsideVideos + "/x-ABCDEF12.mp4"), "physical containment: the symlinked parent is refused")

    // ===== relocation merge: pure decision ==============================================
    suite("mergeAction: the source is dropped only when the destination is proven")
    checkEqual(LM.mergeAction(sourceSize: 100, destinationSize: 100, contentsIdentical: true, destinationValid: false), .removeSource)
    checkEqual(LM.mergeAction(sourceSize: 100, destinationSize: 100, contentsIdentical: false, destinationValid: false), .keepBoth)
    checkEqual(LM.mergeAction(sourceSize: 100, destinationSize: 60, contentsIdentical: false, destinationValid: true), .keepBoth,
               "a smaller (truncated) destination never replaces the source, even if its header is valid")
    checkEqual(LM.mergeAction(sourceSize: 100, destinationSize: 100, contentsIdentical: false, destinationValid: true), .removeSource)
    checkEqual(LM.mergeAction(sourceSize: 100, destinationSize: 120, contentsIdentical: false, destinationValid: true), .removeSource)
    checkEqual(LM.mergeAction(sourceSize: 100, destinationSize: 0, contentsIdentical: true, destinationValid: true), .keepBoth)
    checkEqual(LM.mergeAction(sourceSize: 0, destinationSize: 0, contentsIdentical: true, destinationValid: false), .removeSource,
               "two empty files are identical")
    checkEqual(LM.mergeAction(sourceSize: 5, destinationSize: -1, contentsIdentical: false, destinationValid: true), .keepBoth,
               "unreadable destination")

    suite("filesLookIdentical: whole file up to 1 MB, first+last 64 KB above")
    let cmp = lmsTempDir("cmp")
    defer { try? FileManager.default.removeItem(at: cmp) }
    func fill(_ path: String, size: Int, patch: [(Int, UInt8)] = []) {
        var d = Data(repeating: 0x11, count: size)
        for (i, b) in patch where i < size { d[i] = b }
        _ = FileManager.default.createFile(atPath: path, contents: d)
    }
    fill(cmp.path + "/s1", size: 1000); fill(cmp.path + "/s2", size: 1000)
    check(LM.filesLookIdentical(cmp.path + "/s1", cmp.path + "/s2"))
    fill(cmp.path + "/s3", size: 1000, patch: [(500, 0x22)])
    check(!LM.filesLookIdentical(cmp.path + "/s1", cmp.path + "/s3"), "small files are compared whole")
    fill(cmp.path + "/s4", size: 999)
    check(!LM.filesLookIdentical(cmp.path + "/s1", cmp.path + "/s4"), "different size")
    fill(cmp.path + "/b1", size: 3_000_000); fill(cmp.path + "/b2", size: 3_000_000)
    check(LM.filesLookIdentical(cmp.path + "/b1", cmp.path + "/b2"))
    fill(cmp.path + "/b3", size: 3_000_000, patch: [(10, 0x22)])
    check(!LM.filesLookIdentical(cmp.path + "/b1", cmp.path + "/b3"), "head differs")
    fill(cmp.path + "/b4", size: 3_000_000, patch: [(2_999_990, 0x22)])
    check(!LM.filesLookIdentical(cmp.path + "/b1", cmp.path + "/b4"), "tail differs (truncated/overwritten end)")
    check(!LM.filesLookIdentical(cmp.path + "/b1", cmp.path + "/missing"))
    fill(cmp.path + "/b5", size: 3_000_000, patch: [(100_000, 0x22), (200_000, 0x22)])   // untouched by design
    check(LM.filesLookIdentical(cmp.path + "/b1", cmp.path + "/b5"), "by design only the ends are compared above 1 MB")

    // ===== relocation merge: real directories ==========================================
    suite("moveChannelFolder: destination absent => plain move")
    let mv = lmsTempDir("mv")
    defer { try? FileManager.default.removeItem(at: mv) }
    lmsWrite(mv.path + "/old/chan/videos/a.mp4", 2000)
    var out = LM.moveChannelFolder(from: mv.path + "/old/chan", to: mv.path + "/new/chan", destinationValidator: { _ in false })
    check(out.error == nil && out.conflicts.isEmpty)
    check(lmsExists(mv.path + "/new/chan/videos/a.mp4") && !lmsExists(mv.path + "/old/chan"))

    suite("moveChannelFolder: merge keeps both when contents differ; removes proven duplicates")
    lmsWrite(mv.path + "/s/chan/videos/same.mp4", 5000)                 // identical in dst
    lmsWrite(mv.path + "/d/chan/videos/same.mp4", 5000)
    lmsWrite(mv.path + "/s/chan/videos/differs.mp4", 5000, fill: 0x01)  // good source, different (truncated) dst
    lmsWrite(mv.path + "/d/chan/videos/differs.mp4", 3000, fill: 0x02)
    lmsWrite(mv.path + "/s/chan/videos/only-src.mp4", 100)              // not in dst: moved
    lmsWrite(mv.path + "/d/chan/videos/only-dst.mp4", 100)
    var validatorCalls: [String] = []
    out = LM.moveChannelFolder(from: mv.path + "/s/chan", to: mv.path + "/d/chan", destinationValidator: { validatorCalls.append($0); return true })
    check(out.error == nil, "conflicts are not errors: \(String(describing: out.error))")
    checkEqual(out.conflicts, ["videos/differs.mp4"], "reported")
    check(!lmsExists(mv.path + "/s/chan/videos/same.mp4"), "proven identical source dropped")
    check(lmsExists(mv.path + "/s/chan/videos/differs.mp4"), "good source kept although the destination 'validates' (it is smaller)")
    check(lmsExists(mv.path + "/d/chan/videos/differs.mp4"), "destination kept")
    check(lmsExists(mv.path + "/d/chan/videos/only-src.mp4") && !lmsExists(mv.path + "/s/chan/videos/only-src.mp4"))
    check(lmsExists(mv.path + "/d/chan/videos/only-dst.mp4"))
    check(lmsExists(mv.path + "/s/chan"), "a source tree that still holds a conflict is not removed")
    check(!validatorCalls.contains(where: { $0.hasSuffix("same.mp4") }), "ffprobe is not needed for identical files")

    suite("moveChannelFolder: a larger valid destination lets the source go")
    lmsWrite(mv.path + "/s2/chan/videos/v.mp4", 4000, fill: 0x01)
    lmsWrite(mv.path + "/d2/chan/videos/v.mp4", 4000, fill: 0x02)       // same size, different, validator says valid
    out = LM.moveChannelFolder(from: mv.path + "/s2/chan", to: mv.path + "/d2/chan", destinationValidator: { _ in true })
    check(out.conflicts.isEmpty && out.error == nil)
    check(!lmsExists(mv.path + "/s2/chan"), "empty source tree cleaned up")
    lmsWrite(mv.path + "/s3/chan/videos/v.mp4", 4000, fill: 0x01)
    lmsWrite(mv.path + "/d3/chan/videos/v.mp4", 4000, fill: 0x02)
    out = LM.moveChannelFolder(from: mv.path + "/s3/chan", to: mv.path + "/d3/chan", destinationValidator: { _ in false })
    checkEqual(out.conflicts, ["videos/v.mp4"], "an unvalidated, different destination is a conflict")
    check(lmsExists(mv.path + "/s3/chan/videos/v.mp4"))

    suite("moveChannelFolder: nothing to move")
    out = LM.moveChannelFolder(from: mv.path + "/does-not-exist", to: mv.path + "/x", destinationValidator: { _ in false })
    check(out.error == nil && out.conflicts.isEmpty)

    // ===== verify() end to end ==========================================================
    @MainActor func fixture() async -> (AppState, URL, String, DatabaseService, UserDefaults, String) {
        let dir = lmsTempDir("ver")
        let db = DatabaseService(path: dir.appendingPathComponent("library.sqlite").path,
                                 backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true))
        let suiteName = "lt.test.lms.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let state = AppState(library: LibraryStore(database: db, userDefaults: defaults))
        let libRoot = dir.appendingPathComponent("library").path
        try? FileManager.default.createDirectory(atPath: libRoot, withIntermediateDirectories: true)
        state.settings.downloadFolderPath = libRoot
        state.setup()
        await state.library.load()
        return (state, dir, libRoot, db, defaults, suiteName)
    }

    suite("verify: mass-missing hold (volume swap) changes nothing and explains itself")
    do {
        let (state, dir, libRoot, _, defaults, suiteName) = await fixture()
        defer { defaults.removePersistentDomain(forName: suiteName); try? FileManager.default.removeItem(at: dir) }
        let ch = Channel(displayName: "Src", type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa", folderName: "src")
        state.addChannel(ch)
        let vd = ch.videosPath(rootFolder: libRoot)
        try? FileManager.default.createDirectory(atPath: vd, withIntermediateDirectories: true)
        for i in 1...30 {
            let v = Video(channelId: ch.id, youtubeVideoId: String(format: "id%09d", i), title: "v\(i)",
                          localFilePath: vd + "/id\(String(format: "%09d", i))-\(String(format: "%08X", i)).mp4",
                          downloadState: .ready, downloadProgress: 1)
            state.addVideo(v)
            if i <= 7 { lmsWrite(v.localFilePath, 70_000) }                 // 23 of 30 missing
        }
        let result = await state.maintenance.verify(requeueMissing: true)
        checkEqual(result.missingFiles, 23)
        checkEqual(result.requeued, 0)
        check(result.requeueHeld)
        check(result.errors.contains(LM.massMissingMessage(missing: 23)), "message in errors: \(result.errors)")
        check(state.videosForChannel(ch.id).allSatisfy { $0.downloadState == .ready }, "no video changed state")
        check(state.missingRequeueHeld, "sync path is told to hold too")
        check(state.downloadQueue.isEmpty)
        check(result.bridgePayload()["requeueHeld"] as? Bool == true)

        // Fewer missing => believed.
        for i in 8...25 { lmsWrite(vd + "/id\(String(format: "%09d", i))-\(String(format: "%08X", i)).mp4", 70_000) }   // 5 missing of 30
        let again = await state.maintenance.verify(requeueMissing: true)
        checkEqual(again.missingFiles, 5)
        checkEqual(again.requeued, 5)
        check(!again.requeueHeld && !state.missingRequeueHeld)
        checkEqual(state.videosForChannel(ch.id).filter { $0.downloadState == .queued }.count, 5)
        await state.library.flushPersistence()
        state.downloadService.suspendAll(reason: "test")
    }

    suite("verify: requeueMissing == false parks the missing ones instead (relocation path)")
    do {
        let (state, dir, libRoot, _, defaults, suiteName) = await fixture()
        defer { defaults.removePersistentDomain(forName: suiteName); try? FileManager.default.removeItem(at: dir) }
        let ch = Channel(displayName: "Src", type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa", folderName: "src")
        state.addChannel(ch)
        let vd = ch.videosPath(rootFolder: libRoot)
        try? FileManager.default.createDirectory(atPath: vd, withIntermediateDirectories: true)
        for i in 1...10 {
            let v = Video(channelId: ch.id, youtubeVideoId: String(format: "id%09d", i), title: "v\(i)",
                          localFilePath: vd + "/id\(String(format: "%09d", i))-\(String(format: "%08X", i)).mp4",
                          downloadState: .ready, downloadProgress: 1)
            state.addVideo(v)
            if i > 2 { lmsWrite(v.localFilePath, 70_000) }
        }
        let result = await state.maintenance.verify(requeueMissing: false)
        checkEqual(result.missingFiles, 2)
        checkEqual(result.requeued, 0)
        let errs = state.videosForChannel(ch.id).filter { $0.downloadState == .error }
        checkEqual(errs.count, 2)
        check(errs.allSatisfy { $0.downloadErrorKind == "environment" && $0.nextAttemptAt == nil },
              "parked (kind environment, no automatic retry)")
        check(state.downloadQueue.isEmpty)
        await state.library.flushPersistence()
    }

    suite("verify: partial files, fragments and reserved .part of non-ready videos")
    do {
        let (state, dir, libRoot, _, defaults, suiteName) = await fixture()
        defer { defaults.removePersistentDomain(forName: suiteName); try? FileManager.default.removeItem(at: dir) }
        let ch = Channel(displayName: "Src", type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa", folderName: "src")
        state.addChannel(ch)
        let vd = ch.videosPath(rootFolder: libRoot)
        try? FileManager.default.createDirectory(atPath: vd, withIntermediateDirectories: true)
        // A paused download: queued with a reserved path; its .part must not be reported.
        let pausedId = UUID(uuidString: "11111111-0000-0000-0000-000000000001")!
        let reserved = vd + "/dQw4w9WgXcQ-11111111.mp4"
        state.addVideo(Video(id: pausedId, channelId: ch.id, youtubeVideoId: "dQw4w9WgXcQ", title: "paused",
                             localFilePath: reserved, downloadState: .queued, downloadProgress: 0.4))
        lmsWrite(reserved + ".part", 2000)
        lmsWrite(vd + "/dQw4w9WgXcQ-11111111.f137.mp4.part", 2000)
        lmsWrite(vd + "/dQw4w9WgXcQ-11111111.jpg", 100)                      // its side thumbnail: not an orphan either
        // A ready video with a healthy file.
        let okId = UUID(uuidString: "22222222-0000-0000-0000-000000000002")!
        let okPath = vd + "/aaaaaaaaaaa-22222222.mp4"
        state.addVideo(Video(id: okId, channelId: ch.id, youtubeVideoId: "aaaaaaaaaaa", title: "ok",
                             localFilePath: okPath, thumbnailPath: vd + "/aaaaaaaaaaa-22222222.jpg",
                             downloadState: .ready, downloadProgress: 1))
        lmsWrite(okPath, 70_000)
        lmsWrite(vd + "/aaaaaaaaaaa-22222222.jpg", 100)
        // Strays nobody owns.
        lmsWrite(vd + "/zzzzzzzzzzz-99999999.temp.mp4", 500)                 // partial (temp)
        lmsWrite(vd + "/zzzzzzzzzzz-99999999.f251.webm", 500)                // partial (fragment)
        lmsWrite(vd + "/zzzzzzzzzzz-99999999.mp4.part", 500)                 // partial (.part)
        lmsWrite(vd + "/notes.txt", 700)                                     // orphan
        let result = await state.maintenance.verify(requeueMissing: true)
        checkEqual(result.partialFiles, 3, "only the three unowned partials: \(result.partialFiles)")
        checkEqual(result.orphanFiles, 1)
        checkEqual(result.orphanBytes, 700)
        checkEqual(result.missingFiles, 0, "a queued video with a reserved path is never 'missing'")
        checkEqual(state.videoById(pausedId)?.downloadState, .queued)
        checkEqual(state.videoById(pausedId)?.downloadProgress ?? 0, 0.4, "progress untouched")
        await state.library.flushPersistence()
    }

    suite("verify: id-suffix healing picks the final file, never a temp/fragment, deterministically")
    do {
        let (state, dir, libRoot, db, defaults, suiteName) = await fixture()
        defer { defaults.removePersistentDomain(forName: suiteName); try? FileManager.default.removeItem(at: dir) }
        let ch = Channel(displayName: "Src", type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa", folderName: "src")
        state.addChannel(ch)
        let vd = ch.videosPath(rootFolder: libRoot)
        try? FileManager.default.createDirectory(atPath: vd, withIntermediateDirectories: true)
        let id = UUID(uuidString: "33333333-0000-0000-0000-000000000003")!
        state.addVideo(Video(id: id, channelId: ch.id, youtubeVideoId: "bbbbbbbbbbb", title: "renamed",
                             localFilePath: vd + "/old-title-33333333.mp4", downloadState: .ready, downloadProgress: 1))
        lmsWrite(vd + "/new-title-33333333.temp.mp4", 90_000)              // bigger, but a partial
        lmsWrite(vd + "/new-title-33333333.f137.mp4", 95_000)
        lmsWrite(vd + "/new-title-33333333.mp4", 70_000)                   // the final
        lmsWrite(vd + "/a-small-33333333.mp4", 10_000)                     // also final, smaller
        let result = await state.maintenance.verify(requeueMissing: true)
        checkEqual(result.healedPaths, 1)
        checkEqual(result.missingFiles, 0)
        checkEqual(state.videoById(id)?.localFilePath ?? "", LibraryPaths.normalize(vd + "/new-title-33333333.mp4"),
                   "largest FINAL file wins, partials ignored")
        await state.library.flushPersistence()
        let stored = (try? await db.fetchVideos(forChannelId: ch.id))?.first
        checkEqual(stored?.localFilePath ?? "", LibraryPaths.normalize(vd + "/new-title-33333333.mp4"))
    }

    suite("verify: a finished file at a reserved path is adopted (L5), once, by the download service")
    if let ffmpeg = lmsFindTool("ffmpeg"), lmsFindTool("ffprobe") != nil {
        let (state, dir, libRoot, db, defaults, suiteName) = await fixture()
        defer { defaults.removePersistentDomain(forName: suiteName); try? FileManager.default.removeItem(at: dir) }
        let ch = Channel(displayName: "Src", type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa", folderName: "src")
        state.addChannel(ch)
        state.downloadService.toolOverrides = DownloadToolOverrides(ytDlp: nil, ffprobe: lmsFindTool("ffprobe"), ffmpeg: ffmpeg)
        let vd = ch.videosPath(rootFolder: libRoot)
        try? FileManager.default.createDirectory(atPath: vd, withIntermediateDirectories: true)
        let id = UUID(uuidString: "44444444-0000-0000-0000-000000000004")!
        let reserved = vd + "/ccccccccccc-44444444.mp4"
        var made = false
        do {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = ["-nostdin", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=640x360:rate=25",
                           "-f", "lavfi", "-i", "sine=frequency=440", "-t", "3", "-c:v", "libx264", "-preset", "ultrafast",
                           "-b:v", "600k", "-c:a", "aac", "-shortest", reserved]
            p.standardInput = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            made = ((try? FileManager.default.attributesOfItem(atPath: reserved))?[.size] as? NSNumber)?.int64Value ?? 0 > 70_000
        } catch {}
        if made {
            // The app died after the file was complete but before the success write.
            state.addVideo(Video(id: id, channelId: ch.id, youtubeVideoId: "ccccccccccc", title: "finished",
                                 localFilePath: reserved, downloadState: .downloading, downloadProgress: 0.99))
            // And a truncated file at another reserved path must NOT be adopted.
            let badId = UUID(uuidString: "55555555-0000-0000-0000-000000000005")!
            let badPath = vd + "/ddddddddddd-55555555.mp4"
            lmsWrite(badPath, 80_000)
            state.addVideo(Video(id: badId, channelId: ch.id, youtubeVideoId: "ddddddddddd", title: "garbage",
                                 localFilePath: badPath, downloadState: .downloading, downloadProgress: 0.5))
            let result = await state.maintenance.verify(requeueMissing: true)
            checkEqual(result.adoptedDownloads, 1)
            checkEqual(state.videoById(id)?.downloadState, .ready, "adopted")
            check((state.videoById(id)?.durationSeconds ?? 0) > 1, "duration from ffprobe")
            checkEqual(state.videoById(badId)?.downloadState, .downloading, "invalid file not adopted")
            check(lmsExists(badPath), "and not deleted")
            await state.library.flushPersistence()
            let stored = (try? await db.fetchVideos(forChannelId: ch.id))?.first { $0.id == id }
            checkEqual(stored?.downloadState, .ready, "persisted")
        } else {
            skipScenario("could not generate a sample mp4 with ffmpeg")
        }
    } else {
        skipScenario("needs ffmpeg and ffprobe")
    }

    suite("verify: thumbnails regenerate only while nobody is watching; the rest waits for resumeDeferredWork")
    do {
        let (state, dir, libRoot, _, defaults, suiteName) = await fixture()
        defer { defaults.removePersistentDomain(forName: suiteName); try? FileManager.default.removeItem(at: dir) }
        let ch = Channel(displayName: "Src", type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa", folderName: "src")
        state.addChannel(ch)
        let vd = ch.videosPath(rootFolder: libRoot)
        try? FileManager.default.createDirectory(atPath: vd, withIntermediateDirectories: true)
        for i in 1...3 {
            let v = Video(channelId: ch.id, youtubeVideoId: String(format: "id%09d", i), title: "v\(i)",
                          localFilePath: vd + "/id\(String(format: "%09d", i))-\(String(format: "%08X", i)).mp4",
                          downloadState: .ready, downloadProgress: 1)
            state.addVideo(v)
            lmsWrite(v.localFilePath, 70_000)
        }
        state.downloadGate.playerDidAppear()
        let result = await state.maintenance.verify(requeueMissing: true)
        checkEqual(result.thumbnailsQueuedForRegeneration, 3)
        var waited = 0
        while !state.maintenance.hasDeferredWork && waited < 200 { try? await Task.sleep(nanoseconds: 10_000_000); waited += 1 }
        check(state.maintenance.hasDeferredWork, "watching: the loop parked itself with all three items left")
        state.maintenance.resumeDeferredWork()           // still watching => nothing happens
        check(state.maintenance.hasDeferredWork)
        state.downloadGate.playerDidDisappear()          // grace (real clock) => still watching
        state.maintenance.resumeDeferredWork()
        check(state.maintenance.hasDeferredWork, "the 120 s grace still counts as watching")
        await state.library.flushPersistence()
    }

    // ===== DS-1 / LM-6: two videos of one channel that share the 8-char uuid8 =============
    // uuid8 is only 32 bits. The download engine already passes the video's id; the two
    // maintenance sites (deleteFiles, verify's heal by glob) must too.
    let collideA = UUID(uuidString: "DEADBEEF-1111-4111-8111-111111111111")!
    let collideB = UUID(uuidString: "DEADBEEF-2222-4222-8222-222222222222")!
    check(OutputNaming.uuid8(of: collideA) == OutputNaming.uuid8(of: collideB), "the fixture really collides")

    suite("LM-6: deleting video A leaves video B's files alone when both share a uuid8")
    do {
        let dir = lmsTempDir("lm6del")
        defer { try? FileManager.default.removeItem(at: dir) }
        let libRoot = dir.appendingPathComponent("library").path
        try? FileManager.default.createDirectory(atPath: libRoot, withIntermediateDirectories: true)
        let ch = Channel(displayName: "C", type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa", folderName: "c")
        let vd = ch.videosPath(rootFolder: libRoot)
        let fileA = vd + "/aaaaaaaaaaa-DEADBEEF.mp4"
        let partA = vd + "/aaaaaaaaaaa-DEADBEEF.mp4.part"
        let slugA = vd + "/an-old-title-DEADBEEF.mp4"                // old scheme: lower-case slug, still A's (ambiguous)
        let fileB = vd + "/BbBbBbBbBbB-DEADBEEF.mp4"
        let partB = vd + "/BbBbBbBbBbB-DEADBEEF.mp4.part"
        let fragB = vd + "/CcCcCcCcCcC-DEADBEEF.f137.mp4"
        let underscoreB = vd + "/dd_dd_dd_dd-DEADBEEF.mp4"            // '_' in the id: also certainly another video's
        for p in [fileA, partA, slugA, fileB, partB, fragB, underscoreB] { lmsWrite(p, 70_000) }
        let vA = Video(id: collideA, channelId: ch.id, youtubeVideoId: "aaaaaaaaaaa", title: "A",
                       localFilePath: fileA, downloadState: .ready, downloadProgress: 1)
        await LibraryMaintenanceService.deleteFiles(for: vA, channel: ch, rootFolder: libRoot, knownRoots: [libRoot])
        check(!lmsExists(fileA), "A's own file is deleted")
        check(!lmsExists(partA), "A's own .part is deleted")
        check(!lmsExists(slugA), "an old-scheme name (lower-case slug) is still matched for A")
        check(lmsExists(fileB), "B's final file survives deletion of A")
        check(lmsExists(partB), "B's .part survives deletion of A")
        check(lmsExists(fragB), "another id's fragment survives")
        check(lmsExists(underscoreB), "an id with '_' is recognised as another video's")

        // And deleting B afterwards removes B's files (the id check does not protect forever).
        let vB = Video(id: collideB, channelId: ch.id, youtubeVideoId: "BbBbBbBbBbB", title: "B",
                       localFilePath: fileB, downloadState: .ready, downloadProgress: 1)
        await LibraryMaintenanceService.deleteFiles(for: vB, channel: ch, rootFolder: libRoot, knownRoots: [libRoot])
        check(!lmsExists(fileB) && !lmsExists(partB), "B's files go with B")
    }

    suite("LM-6: verify() heals A by glob but never onto a file that belongs to B")
    do {
        let (state, dir, libRoot, _, defaults, suiteName) = await fixture()
        defer { defaults.removePersistentDomain(forName: suiteName); try? FileManager.default.removeItem(at: dir) }
        let ch = Channel(displayName: "C", type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa", folderName: "c")
        state.addChannel(ch)
        let vd = ch.videosPath(rootFolder: libRoot)
        try? FileManager.default.createDirectory(atPath: vd, withIntermediateDirectories: true)
        let fileA = vd + "/aaaaaaaaaaa-DEADBEEF.mp4"                 // A's file is gone
        let fileB = vd + "/BbBbBbBbBbB-DEADBEEF.mp4"                 // B's file, same uuid8
        lmsWrite(fileB, 80_000)
        state.addVideo(Video(id: collideA, channelId: ch.id, youtubeVideoId: "aaaaaaaaaaa", title: "A",
                             localFilePath: fileA, downloadState: .ready, downloadProgress: 1))
        state.addVideo(Video(id: collideB, channelId: ch.id, youtubeVideoId: "BbBbBbBbBbB", title: "B",
                             localFilePath: fileB, downloadState: .ready, downloadProgress: 1))
        let scan = await state.maintenance.verify(requeueMissing: true)
        let a = state.videoById(collideA)
        check(a?.localFilePath != fileB && a?.localFilePath != LibraryPaths.normalize(fileB), "A must not be pointed at B's file: \(a?.localFilePath ?? "nil")")
        checkEqual(scan.healedPaths, 0, "nothing was healed")
        checkEqual(scan.missingFiles, 1, "A is missing")
        checkEqual(scan.requeued, 1, "and is queued for a fresh download instead of playing B's video")
        checkEqual(a?.downloadState, .queued)
        checkEqual(state.videoById(collideB)?.localFilePath ?? "", fileB, "B keeps its own file")
        checkEqual(state.videoById(collideB)?.downloadState, .ready)
        check(lmsExists(fileB), "and the file is still there")
        state.downloadService.suspendAll(reason: "test")
        await state.library.flushPersistence()
    }

    suite("LM-6: a file another video of the channel already points at is never adopted by heal (ids that look alike)")
    do {
        // Both ids are all lower-case, so the foreign-id rule cannot tell B's file from an old
        // title slug: only 'B already references it' protects it.
        let (state, dir, libRoot, _, defaults, suiteName) = await fixture()
        defer { defaults.removePersistentDomain(forName: suiteName); try? FileManager.default.removeItem(at: dir) }
        let ch = Channel(displayName: "C", type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa", folderName: "c")
        state.addChannel(ch)
        let vd = ch.videosPath(rootFolder: libRoot)
        try? FileManager.default.createDirectory(atPath: vd, withIntermediateDirectories: true)
        let fileA = vd + "/aaaaaaaaaaa-DEADBEEF.mp4"                 // gone
        let fileB = vd + "/bbbbbbbbbbb-DEADBEEF.mp4"
        lmsWrite(fileB, 80_000)
        state.addVideo(Video(id: collideA, channelId: ch.id, youtubeVideoId: "aaaaaaaaaaa", title: "A",
                             localFilePath: fileA, downloadState: .ready, downloadProgress: 1))
        // B is downloading: its reserved path is that very file, so it is not even 'ready'.
        state.addVideo(Video(id: collideB, channelId: ch.id, youtubeVideoId: "bbbbbbbbbbb", title: "B",
                             localFilePath: fileB, downloadState: .queued))
        let scan = await state.maintenance.verify(requeueMissing: true)
        let a = state.videoById(collideA)
        check(a?.localFilePath != fileB && a?.localFilePath != LibraryPaths.normalize(fileB), "A not healed onto B's referenced file")
        checkEqual(scan.healedPaths, 0)
        checkEqual(a?.downloadState, .queued, "A is re-queued")

        // Control: with nobody else pointing at a renamed file, the heal still works (same uuid8, old name).
        let renamed = vd + "/a-renamed-title-DEADBEEF.mp4"
        lmsWrite(renamed, 70_000)
        // B is gone (row and file), A is 'ready' again at a stale path.
        state.library.removeVideo(id: collideB)
        try? FileManager.default.removeItem(atPath: fileB)
        var again = state.videoById(collideA)!
        again.downloadState = .ready
        again.localFilePath = fileA
        state.updateVideo(again)
        let scan2 = await state.maintenance.verify(requeueMissing: true)
        checkEqual(scan2.healedPaths, 1, "heal by glob still works for a file nobody else owns")
        checkEqual(state.videoById(collideA)?.localFilePath ?? "", LibraryPaths.normalize(renamed))
        state.downloadService.suspendAll(reason: "test")
        await state.library.flushPersistence()
    }
}
