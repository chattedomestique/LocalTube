import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Library relocation safety (Phase 4 package P3: BA-1, RM-1, RM-2, RM-3/LC-13,
// MM-2, GB-6):
//  * `currentRootReachable` is part of the analysis; `canMove` needs it, and
//    `relocate(.move)` refuses an unreachable old root WITHOUT touching the
//    database or the settings;
//  * the database is rewritten only for channel folders that really moved (or
//    whose destination already holds the files);
//  * the merge never deletes a source whose destination is the same physical
//    file (symlinked folders, hard links), routes removals through
//    `isSafeToDelete`, keeps the good source row for conflicts and replaces a
//    destination that is a byte-exact unfinished copy;
//  * both roots are saved before the first move; a video opened mid-move stops
//    the loop between channels; the mass-missing hold can be overridden.

private func p3TempDir(_ tag: String = "p3") -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("lt-\(tag)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// Deterministic, non-uniform bytes; `salt` makes a different file of the same size.
private func p3Bytes(_ count: Int, salt: Int = 0) -> Data {
    Data((0..<count).map { UInt8(($0 &+ salt) % 251) })
}

private func p3Write(_ path: String, _ count: Int = 16, salt: Int = 0) {
    try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    _ = FileManager.default.createFile(atPath: path, contents: p3Bytes(count, salt: salt))
}

private func p3Exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
private func p3Size(_ path: String) -> Int? { LibraryPaths.fileSize(atPath: path).map { Int($0) } }
private func p3Read(_ path: String) -> Data? { FileManager.default.contents(atPath: path) }

private func p3Symlink(_ link: String, to target: String) {
    try? FileManager.default.createDirectory(atPath: (link as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
}

private func p3IsSymlink(_ path: String) -> Bool { LibraryPaths.fileKind(atPath: path) == .symlink }

private final class P3Box: @unchecked Sendable {
    var saved: [AppSettings] = []
}

@MainActor
private final class P3Fixture {
    let dir: URL
    let oldRoot: String
    let newRoot: String
    let state: AppState
    let db: DatabaseService
    let defaults: UserDefaults
    let suiteName: String
    let box = P3Box()

    init(createOldRoot: Bool) async {
        dir = p3TempDir("reloc")
        db = DatabaseService(path: dir.appendingPathComponent("library.sqlite").path,
                             backupsDirectory: dir.appendingPathComponent("backups", isDirectory: true))
        suiteName = "lt.test.p3.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
        state = AppState(library: LibraryStore(database: db, userDefaults: defaults))
        oldRoot = dir.path + "/old-drive/Library"
        newRoot = dir.path + "/new-drive/Library"
        if createOldRoot { try? FileManager.default.createDirectory(atPath: oldRoot, withIntermediateDirectories: true) }
        try? FileManager.default.createDirectory(atPath: newRoot, withIntermediateDirectories: true)
        state.settings.downloadFolderPath = oldRoot
        state.setup()
        await state.library.load()
        let database = db
        state.maintenance.databaseProvider = { database }
        let saved = box
        state.maintenance.settingsSaver = { saved.saved.append($0) }
    }

    func cleanup() {
        state.downloadGate.playerDidDisappear()
        state.downloadService.suspendAll(reason: "test")
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }

    /// A source channel with `videos` ready videos (file + thumbnail each) under `root`.
    func addChannel(_ name: String, folder: String, order: Int, videos ids: [String], root: String,
                    size: Int = 5000, banner: Bool = false, files: Bool = true) -> (Channel, [Video]) {
        var ch = Channel(displayName: name, type: .source, youtubeChannelId: "UCaaaaaaaaaaaaaaaaaaaaaa",
                         folderName: folder, sortOrder: order)
        if banner { ch.bannerPath = ch.bannerFilePath(rootFolder: root) }
        state.addChannel(ch)
        var out: [Video] = []
        for ytid in ids {
            let id = UUID()
            let base = "\(ytid)-\(OutputNaming.uuid8(of: id))"
            let v = Video(id: id, channelId: ch.id, youtubeVideoId: ytid, title: ytid,
                          localFilePath: ch.videosPath(rootFolder: root) + "/\(base).mp4",
                          thumbnailPath: ch.thumbnailsPath(rootFolder: root) + "/\(base).jpg",
                          downloadState: .ready, downloadProgress: 1)
            state.addVideo(v)
            if files {
                p3Write(v.localFilePath, size)
                p3Write(v.thumbnailPath, 200)
            }
            out.append(v)
        }
        if files && banner { p3Write(ch.bannerPath, 300) }
        return (ch, out)
    }

    func rows(_ channelId: UUID) async -> [String: Video] {
        await state.library.flushPersistence()
        let vids = (try? await db.fetchVideos(forChannelId: channelId)) ?? []
        return Dictionary(vids.map { ($0.youtubeVideoId, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func bannerInDB(_ channelId: UUID) async -> String? {
        await state.library.flushPersistence()
        return ((try? await db.fetchAllChannels()) ?? []).first { $0.id == channelId }?.bannerPath
    }
}

@MainActor
func runP3RelocationSafetyTests() async {
    typealias LM = LibraryMaintenanceService
    let fm = FileManager.default

    // ===== analysis contract ==================================================================
    suite("P3 analysis: currentRootReachable is part of canMove and of the bridge payload")
    var a = LibraryFolderAnalysis(path: "/x")
    check(!a.currentRootReachable && !a.canMove, "defaults are the safe ones")
    a.exists = true; a.writable = true
    check(!a.canMove, "a writable target alone is not enough when the old root is gone")
    a.currentRootReachable = true
    check(a.canMove)
    check(a.bridgePayload()["currentRootReachable"] as? Bool == true)
    check(a.bridgePayload()["canMove"] as? Bool == true)
    a.currentRootReachable = false
    check(a.bridgePayload()["currentRootReachable"] as? Bool == false)
    check(a.bridgePayload()["canMove"] as? Bool == false)
    a.currentRootReachable = true
    a.isCurrentRoot = true
    check(!a.canMove)
    a.isCurrentRoot = false; a.isInsideCurrentRoot = true
    check(!a.canMove)
    a.isInsideCurrentRoot = false; a.containsCurrentRoot = true
    check(!a.canMove)

    // ===== LibraryPaths: same-file protection =================================================
    suite("LibraryPaths.isSamePhysicalFile / fileIdentity: symlinks, hard links, different files")
    let lp = p3TempDir("lp")
    defer { try? fm.removeItem(at: lp) }
    p3Write(lp.path + "/real/a.bin", 100)
    p3Write(lp.path + "/real/b.bin", 100)
    p3Symlink(lp.path + "/link-a.bin", to: lp.path + "/real/a.bin")
    p3Symlink(lp.path + "/link-dir", to: lp.path + "/real")
    try? fm.linkItem(atPath: lp.path + "/real/a.bin", toPath: lp.path + "/hard-a.bin")
    check(LibraryPaths.fileIdentity(atPath: lp.path + "/real/a.bin") != nil)
    check(LibraryPaths.fileIdentity(atPath: lp.path + "/missing") == nil)
    check(LibraryPaths.fileIdentity(atPath: "") == nil)
    check(LibraryPaths.isSamePhysicalFile(lp.path + "/real/a.bin", lp.path + "/real/a.bin"))
    check(LibraryPaths.isSamePhysicalFile(lp.path + "/real/a.bin", lp.path + "/link-a.bin"), "a symlink to the file")
    check(LibraryPaths.isSamePhysicalFile(lp.path + "/real", lp.path + "/link-dir"), "a symlinked folder")
    check(LibraryPaths.isSamePhysicalFile(lp.path + "/real/a.bin", lp.path + "/link-dir/a.bin"), "a file reached through a symlinked folder")
    check(LibraryPaths.isSamePhysicalFile(lp.path + "/real/a.bin", lp.path + "/hard-a.bin"), "a hard link is one inode")
    check(!LibraryPaths.isSamePhysicalFile(lp.path + "/real/a.bin", lp.path + "/real/b.bin"), "same size and bytes, different file")
    check(!LibraryPaths.isSamePhysicalFile(lp.path + "/real/a.bin", lp.path + "/missing"))
    check(!LibraryPaths.isSamePhysicalFile(lp.path + "/missing", lp.path + "/missing"), "two missing paths are not 'the same file'")

    suite("LibraryPaths.isLeadingPortion: only a byte-exact unfinished copy qualifies")
    p3Write(lp.path + "/whole.bin", 5000)
    p3Write(lp.path + "/part-ok.bin", 3000)                  // same pattern, shorter
    p3Write(lp.path + "/part-bad.bin", 3000, salt: 1)         // shorter but different bytes
    p3Write(lp.path + "/empty.bin", 0)
    p3Write(lp.path + "/same-size.bin", 5000)
    p3Write(lp.path + "/longer.bin", 6000)
    check(LibraryPaths.isLeadingPortion(ofFile: lp.path + "/whole.bin", partial: lp.path + "/part-ok.bin"))
    check(!LibraryPaths.isLeadingPortion(ofFile: lp.path + "/whole.bin", partial: lp.path + "/part-bad.bin"))
    check(LibraryPaths.isLeadingPortion(ofFile: lp.path + "/whole.bin", partial: lp.path + "/empty.bin"), "an empty file is a prefix of anything")
    check(LibraryPaths.isLeadingPortion(ofFile: lp.path + "/whole.bin", partial: lp.path + "/same-size.bin"), "equal files are trivially a prefix")
    check(!LibraryPaths.isLeadingPortion(ofFile: lp.path + "/whole.bin", partial: lp.path + "/longer.bin"), "a longer file is not a leading portion")
    check(!LibraryPaths.isLeadingPortion(ofFile: lp.path + "/whole.bin", partial: lp.path + "/missing"))
    check(!LibraryPaths.isLeadingPortion(ofFile: lp.path + "/missing", partial: lp.path + "/part-ok.bin"))
    check(!LibraryPaths.isLeadingPortion(ofFile: lp.path + "/whole.bin", partial: lp.path + "/real"), "a directory")
    check(!LibraryPaths.isLeadingPortion(ofFile: lp.path + "/whole.bin", partial: lp.path + "/link-a.bin"), "a symlink is not a regular file")
    // Several 1 MB chunks, a single flipped byte in the middle of the second.
    p3Write(lp.path + "/big.bin", 2_600_000)
    p3Write(lp.path + "/big-part.bin", 1_700_000)
    check(LibraryPaths.isLeadingPortion(ofFile: lp.path + "/big.bin", partial: lp.path + "/big-part.bin"))
    if var d = p3Read(lp.path + "/big-part.bin") {
        d[1_400_000] = d[1_400_000] &+ 1
        _ = fm.createFile(atPath: lp.path + "/big-part.bin", contents: d)
    }
    check(!LibraryPaths.isLeadingPortion(ofFile: lp.path + "/big.bin", partial: lp.path + "/big-part.bin"), "flipped byte beyond the first chunk")

    // ===== mergeAction ========================================================================
    suite("P3 mergeAction: same file is never touched; an unfinished copy is replaced; defaults unchanged")
    checkEqual(LM.mergeAction(sourceSize: 100, destinationSize: 100, contentsIdentical: true, destinationValid: true, sameFile: true),
               .alreadyInPlace, "identical AND valid, but it is the same file")
    checkEqual(LM.mergeAction(sourceSize: 100, destinationSize: 100, contentsIdentical: true, destinationValid: false),
               .removeSource, "old call shape still works")
    checkEqual(LM.mergeAction(sourceSize: 5000, destinationSize: 3000, contentsIdentical: false, destinationValid: false,
                              destinationIsPartialCopy: true), .replaceDestination)
    checkEqual(LM.mergeAction(sourceSize: 5000, destinationSize: 0, contentsIdentical: false, destinationValid: false,
                              destinationIsPartialCopy: true), .replaceDestination, "an empty leftover")
    checkEqual(LM.mergeAction(sourceSize: 5000, destinationSize: 3000, contentsIdentical: false, destinationValid: false),
               .keepBoth, "smaller and unproven is a conflict")
    checkEqual(LM.mergeAction(sourceSize: 5000, destinationSize: 5000, contentsIdentical: false, destinationValid: false,
                              destinationIsPartialCopy: true), .keepBoth, "a 'partial' claim for an equal-size file is ignored")
    checkEqual(LM.mergeAction(sourceSize: 3000, destinationSize: 5000, contentsIdentical: false, destinationValid: false,
                              destinationIsPartialCopy: true), .keepBoth, "a larger destination is never replaced")
    checkEqual(LM.mergeAction(sourceSize: 5000, destinationSize: 3000, contentsIdentical: false, destinationValid: false,
                              sameFile: true, destinationIsPartialCopy: true), .alreadyInPlace)

    // ===== pure rewrite decision ==============================================================
    suite("P3 shouldRewritePaths: only a folder that moved, or a destination that holds the files")
    var mo = LM.MergeOutcome()
    check(LM.shouldRewritePaths(outcome: mo, destinationHoldsFiles: false), "source existed and moved")
    mo.conflicts = ["videos/x.mp4"]
    check(LM.shouldRewritePaths(outcome: mo, destinationHoldsFiles: false), "a merge with conflicts still rewrites (conflicts are restored afterwards)")
    mo = LM.MergeOutcome(); mo.error = "disk full"
    check(!LM.shouldRewritePaths(outcome: mo, destinationHoldsFiles: true), "a failed move never rewrites")
    mo = LM.MergeOutcome(); mo.sourceMissing = true
    check(!LM.shouldRewritePaths(outcome: mo, destinationHoldsFiles: false), "no source folder and nothing at the destination: leave the rows alone")
    check(LM.shouldRewritePaths(outcome: mo, destinationHoldsFiles: true), "no source folder but the destination has the files: repair")

    // ===== moveChannelFolder with symlinks / hard links (RM-2) ================================
    suite("P3 merge: a symlinked destination VIDEOS folder pointing back at the source loses nothing")
    let sl = p3TempDir("sl")
    defer { try? fm.removeItem(at: sl) }
    p3Write(sl.path + "/old/chan/videos/a.mp4", 5000)
    p3Write(sl.path + "/old/chan/thumbnails/a.jpg", 300)
    try? fm.createDirectory(atPath: sl.path + "/new/chan", withIntermediateDirectories: true)
    p3Symlink(sl.path + "/new/chan/videos", to: sl.path + "/old/chan/videos")
    var validatorCalls = 0
    var out = LM.moveChannelFolder(from: sl.path + "/old/chan", to: sl.path + "/new/chan",
                                   destinationValidator: { _ in validatorCalls += 1; return true })
    check(out.error == nil, "no error: \(String(describing: out.error))")
    check(out.conflicts.isEmpty, "the same file is not a conflict: \(out.conflicts)")
    check(p3Exists(sl.path + "/old/chan/videos/a.mp4"), "THE ONLY COPY IS STILL THERE")
    checkEqual(p3Size(sl.path + "/old/chan/videos/a.mp4"), 5000)
    check(p3Exists(sl.path + "/new/chan/videos/a.mp4"), "and reachable through the new path")
    check(p3Exists(sl.path + "/new/chan/thumbnails/a.jpg"), "the unrelated thumbnail was moved normally")
    checkEqual(validatorCalls, 0, "ffprobe is not needed for the same file")

    suite("P3 merge: a symlinked destination CHANNEL folder pointing back at the source loses nothing")
    p3Write(sl.path + "/old2/chan/videos/a.mp4", 5000)
    try? fm.createDirectory(atPath: sl.path + "/new2", withIntermediateDirectories: true)
    p3Symlink(sl.path + "/new2/chan", to: sl.path + "/old2/chan")
    out = LM.moveChannelFolder(from: sl.path + "/old2/chan", to: sl.path + "/new2/chan", destinationValidator: { _ in true })
    check(out.error == nil && out.conflicts.isEmpty && !out.sourceMissing)
    checkEqual(p3Size(sl.path + "/old2/chan/videos/a.mp4"), 5000, "file intact")
    check(p3Exists(sl.path + "/new2/chan/videos/a.mp4"))

    suite("P3 merge: a symlink to a folder elsewhere that already holds the same bytes does not make the source the only copy")
    p3Write(sl.path + "/old3/chan/videos/a.mp4", 5000)
    p3Write(sl.path + "/elsewhere/videos/a.mp4", 5000)                       // a real, separate copy
    try? fm.createDirectory(atPath: sl.path + "/new3/chan", withIntermediateDirectories: true)
    p3Symlink(sl.path + "/new3/chan/videos", to: sl.path + "/elsewhere/videos")
    out = LM.moveChannelFolder(from: sl.path + "/old3/chan", to: sl.path + "/new3/chan", destinationValidator: { _ in false })
    check(out.error == nil && out.conflicts.isEmpty)
    check(!p3Exists(sl.path + "/old3/chan/videos/a.mp4"), "a distinct identical copy exists: the duplicate may go")
    checkEqual(p3Size(sl.path + "/elsewhere/videos/a.mp4"), 5000)

    suite("P3 merge: a hard link in the destination is the same file and is never removed")
    p3Write(sl.path + "/old4/chan/videos/a.mp4", 5000)
    try? fm.createDirectory(atPath: sl.path + "/new4/chan/videos", withIntermediateDirectories: true)
    try? fm.linkItem(atPath: sl.path + "/old4/chan/videos/a.mp4", toPath: sl.path + "/new4/chan/videos/a.mp4")
    out = LM.moveChannelFolder(from: sl.path + "/old4/chan", to: sl.path + "/new4/chan", destinationValidator: { _ in true })
    check(out.error == nil && out.conflicts.isEmpty)
    check(p3Exists(sl.path + "/old4/chan/videos/a.mp4") && p3Exists(sl.path + "/new4/chan/videos/a.mp4"))

    suite("P3 merge: removals go through isSafeToDelete (a symlink 'duplicate' is not removed)")
    let outsideTarget = sl.path + "/outside/real.bin"
    p3Write(outsideTarget, outsideTarget.utf8.count, salt: 7)                // size == length of the link text
    p3Symlink(sl.path + "/old5/chan/videos/a.mp4", to: outsideTarget)
    p3Write(sl.path + "/new5/chan/videos/a.mp4", outsideTarget.utf8.count, salt: 7)
    out = LM.moveChannelFolder(from: sl.path + "/old5/chan", to: sl.path + "/new5/chan", destinationValidator: { _ in false })
    check(out.error == nil)
    check(p3IsSymlink(sl.path + "/old5/chan/videos/a.mp4"), "the symlink stays")
    check(p3Exists(outsideTarget), "and so does its target")

    suite("P3 merge: a real duplicate is still removed (the guard does not over-block)")
    p3Write(sl.path + "/old6/chan/videos/a.mp4", 5000)
    p3Write(sl.path + "/new6/chan/videos/a.mp4", 5000)
    out = LM.moveChannelFolder(from: sl.path + "/old6/chan", to: sl.path + "/new6/chan", destinationValidator: { _ in false })
    check(out.error == nil && out.conflicts.isEmpty)
    check(!p3Exists(sl.path + "/old6/chan"), "source tree cleaned up")
    checkEqual(p3Size(sl.path + "/new6/chan/videos/a.mp4"), 5000)

    // ===== RM-1: interrupted copy / conflicts =================================================
    suite("P3 merge: a byte-exact unfinished destination copy is replaced by the complete source")
    p3Write(sl.path + "/old7/chan/videos/a.mp4", 5000)
    p3Write(sl.path + "/new7/chan/videos/a.mp4", 3000)                       // same leading bytes
    p3Write(sl.path + "/old7/chan/videos/b.mp4", 4000)
    p3Write(sl.path + "/new7/chan/videos/b.mp4", 0)                          // created, never written
    out = LM.moveChannelFolder(from: sl.path + "/old7/chan", to: sl.path + "/new7/chan", destinationValidator: { _ in false })
    check(out.error == nil, "\(String(describing: out.error))")
    check(out.conflicts.isEmpty, "nothing left to report: \(out.conflicts)")
    check(p3Read(sl.path + "/new7/chan/videos/a.mp4") == p3Bytes(5000), "destination now holds the whole file")
    check(p3Read(sl.path + "/new7/chan/videos/b.mp4") == p3Bytes(4000))
    check(!p3Exists(sl.path + "/old7/chan"), "source tree gone only after both files arrived")

    suite("P3 merge: a smaller destination that is NOT a prefix is a conflict, both copies kept")
    p3Write(sl.path + "/old8/chan/videos/a.mp4", 5000)
    p3Write(sl.path + "/new8/chan/videos/a.mp4", 3000, salt: 1)
    p3Write(sl.path + "/old8/chan/videos/b.mp4", 5000)
    p3Write(sl.path + "/new8/chan/videos/b.mp4", 6000)                       // larger, not valid
    out = LM.moveChannelFolder(from: sl.path + "/old8/chan", to: sl.path + "/new8/chan", destinationValidator: { _ in false })
    check(out.error == nil)
    checkEqual(Set(out.conflicts), Set(["videos/a.mp4", "videos/b.mp4"]))
    check(p3Read(sl.path + "/old8/chan/videos/a.mp4") == p3Bytes(5000), "source untouched")
    checkEqual(p3Size(sl.path + "/new8/chan/videos/a.mp4"), 3000, "destination untouched")
    check(p3Exists(sl.path + "/old8/chan/videos/b.mp4") && p3Exists(sl.path + "/new8/chan/videos/b.mp4"))

    suite("P3 merge: nothing at the source is reported as sourceMissing")
    out = LM.moveChannelFolder(from: sl.path + "/nope/chan", to: sl.path + "/new9/chan", destinationValidator: { _ in false })
    check(out.error == nil && out.sourceMissing && out.conflicts.isEmpty)
    check(!p3Exists(sl.path + "/new9"), "nothing was created")
    out = LM.moveChannelFolder(from: sl.path + "/new7/chan", to: sl.path + "/new77/chan", destinationValidator: { _ in false })
    check(out.error == nil && !out.sourceMissing, "an existing source is not 'missing'")

    suite("P3 destinationHoldsReferencedFiles / storedPaths")
    p3Write(sl.path + "/dst-has/chan/videos/a.mp4", 10)
    check(LM.destinationHoldsReferencedFiles(storedPaths: ["", sl.path + "/src-gone/chan/videos/a.mp4"],
                                             src: sl.path + "/src-gone/chan", dst: sl.path + "/dst-has/chan"))
    check(!LM.destinationHoldsReferencedFiles(storedPaths: [sl.path + "/src-gone/chan/videos/zzz.mp4"],
                                              src: sl.path + "/src-gone/chan", dst: sl.path + "/dst-has/chan"))
    check(!LM.destinationHoldsReferencedFiles(storedPaths: ["/elsewhere/chan/videos/a.mp4"],
                                              src: sl.path + "/src-gone/chan", dst: sl.path + "/dst-has/chan"), "not under the source: not ours")
    check(!LM.destinationHoldsReferencedFiles(storedPaths: [], src: "/a", dst: "/b"))

    // ===== currentRootState / analysis with symlinked folders ================================
    suite("P3 currentRootState: reachable, same place, inside, around (symlinks included)")
    let cr = p3TempDir("cr")
    defer { try? fm.removeItem(at: cr) }
    try? fm.createDirectory(atPath: cr.path + "/lib/chan", withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: cr.path + "/other", withIntermediateDirectories: true)
    p3Symlink(cr.path + "/alias-of-lib", to: cr.path + "/lib")
    p3Symlink(cr.path + "/alias-inside", to: cr.path + "/lib/chan")
    p3Symlink(cr.path + "/alias-of-parent", to: cr.path)
    var st = LM.currentRootState(current: cr.path + "/lib", candidate: cr.path + "/other", candidateExists: true)
    check(st.reachable && !st.samePlace && !st.insideCurrent && !st.containsCurrent)
    st = LM.currentRootState(current: cr.path + "/lib", candidate: cr.path + "/alias-of-lib", candidateExists: true)
    check(st.reachable && st.samePlace, "an alias of the library folder is the library folder")
    st = LM.currentRootState(current: cr.path + "/lib", candidate: cr.path + "/alias-inside", candidateExists: true)
    check(st.reachable && st.insideCurrent && !st.samePlace, "an alias of a folder inside the library")
    st = LM.currentRootState(current: cr.path + "/lib", candidate: cr.path + "/alias-of-parent", candidateExists: true)
    check(st.reachable && st.containsCurrent && !st.samePlace, "an alias of a folder around the library")
    st = LM.currentRootState(current: cr.path + "/gone/Library", candidate: cr.path + "/other", candidateExists: true)
    check(!st.reachable && !st.samePlace && !st.insideCurrent && !st.containsCurrent, "an unplugged drive is not reachable")
    st = LM.currentRootState(current: "", candidate: cr.path + "/other", candidateExists: true)
    check(!st.reachable, "no library folder configured")
    p3Write(cr.path + "/file-not-dir", 1)
    st = LM.currentRootState(current: cr.path + "/file-not-dir", candidate: cr.path + "/other", candidateExists: true)
    check(!st.reachable, "a plain file is not a library root")

    // ===== BA-1 end to end: the old root is gone ==============================================
    suite("P3 BA-1: Move with an unreachable old root is refused, nothing is rewritten, nothing is saved")
    do {
        let fx = await P3Fixture(createOldRoot: false)
        defer { fx.cleanup() }
        let (ch, vids) = fx.addChannel("Offline", folder: "off", order: 0, videos: ["aaaaaaaaaa1", "aaaaaaaaaa2"],
                                       root: fx.oldRoot, banner: true, files: false)
        await fx.state.library.flushPersistence()
        let before = await fx.rows(ch.id)
        let analysis = await fx.state.maintenance.analyzeFolder(fx.newRoot)
        check(analysis.exists && analysis.writable, "the new folder itself is fine")
        check(!analysis.currentRootReachable, "the library drive is not there")
        check(!analysis.canMove, "so Move is not offered")
        check(analysis.bridgePayload()["currentRootReachable"] as? Bool == false)
        check(analysis.bridgePayload()["canMove"] as? Bool == false)

        let result = await fx.state.maintenance.relocate(to: fx.newRoot, mode: .move)
        check(!result.ok)
        checkEqual(result.message, "The current library folder can't be reached, so it can't be moved.")
        checkEqual(result.movedChannels, 0)
        checkEqual(result.rewrittenPaths, 0)
        check(result.failedChannels.isEmpty && result.conflicts.isEmpty)
        let after = await fx.rows(ch.id)
        checkEqual(after.count, 2)
        for v in vids {
            checkEqual(after[v.youtubeVideoId]?.localFilePath ?? "?", before[v.youtubeVideoId]?.localFilePath ?? "!", "path unchanged in the database")
            check(after[v.youtubeVideoId]?.localFilePath.hasPrefix(fx.oldRoot + "/") == true)
            check(after[v.youtubeVideoId]?.downloadState == .ready, "still ready")
        }
        let bannerDB = await fx.bannerInDB(ch.id)
        check(bannerDB?.hasPrefix(fx.oldRoot + "/") == true, "banner untouched")
        checkEqual(fx.state.settings.downloadFolderPath ?? "", fx.oldRoot, "the library root did not change")
        check(fx.box.saved.isEmpty, "no settings were saved")
        check(!fx.state.settings.knownLibraryRoots.contains(fx.newRoot), "the new root was not registered")
        check(!fx.state.maintenance.isRelocating)
        let backups = (try? fm.contentsOfDirectory(atPath: fx.dir.path + "/backups")) ?? []
        check(!backups.contains { $0.contains("pre-relocate") }, "refused before anything was snapshotted: \(backups)")

        // Adopt (the user moved the files by hand) is still allowed with the old drive gone.
        suite("P3 BA-1: Adopt still works when the old root is unreachable (the files are already in the new folder)")
        for v in vids {
            p3Write(v.localFilePath.replacingOccurrences(of: fx.oldRoot, with: fx.newRoot), 5000)
            p3Write(v.thumbnailPath.replacingOccurrences(of: fx.oldRoot, with: fx.newRoot), 200)
        }
        p3Write(fx.newRoot + "/off/banner.jpg", 300)
        let adopt = await fx.state.maintenance.relocate(to: fx.newRoot, mode: .adopt)
        check(adopt.ok, "adopt: \(adopt.message)")
        let adopted = await fx.rows(ch.id)
        for v in vids {
            check(adopted[v.youtubeVideoId]?.localFilePath.hasPrefix(fx.newRoot + "/") == true, "re-pointed at the new folder")
            check(adopted[v.youtubeVideoId].map { p3Exists($0.localFilePath) } == true)
        }
        checkEqual(fx.state.settings.downloadFolderPath ?? "", fx.newRoot)
        await fx.state.library.flushPersistence()
    }

    // ===== a normal Move still works, saves both roots first, backs up ========================
    suite("P3 Move: files and rows move together; both roots are saved BEFORE the first file moves (RM-3 / LC-13)")
    do {
        let fx = await P3Fixture(createOldRoot: true)
        defer { fx.cleanup() }
        let (ch, vids) = fx.addChannel("Alpha", folder: "alpha", order: 0, videos: ["bbbbbbbbbb1", "bbbbbbbbbb2"],
                                       root: fx.oldRoot, banner: true)
        await fx.state.library.flushPersistence()
        var atFirstProgress: (known: Bool, saved: Bool, rootStillOld: Bool, oldFileThere: Bool)?
        fx.state.maintenance.onRelocationProgress = { [unowned fx] done, _, _ in
            if done == 0, atFirstProgress == nil {
                atFirstProgress = (
                    fx.state.settings.knownLibraryRoots.contains(fx.newRoot) && fx.state.settings.knownLibraryRoots.contains(fx.oldRoot),
                    fx.box.saved.last?.knownLibraryRoots.contains(fx.newRoot) == true,
                    fx.state.settings.downloadFolderPath == fx.oldRoot,
                    p3Exists(vids[0].localFilePath)
                )
            }
        }
        let analysis = await fx.state.maintenance.analyzeFolder(fx.newRoot)
        check(analysis.currentRootReachable && analysis.canMove)
        let result = await fx.state.maintenance.relocate(to: fx.newRoot, mode: .move)
        check(result.ok, result.message)
        checkEqual(result.movedChannels, 1)
        check(result.rewrittenPaths >= 5, "2 videos + 2 thumbnails + banner: \(result.rewrittenPaths)")
        check(result.conflicts.isEmpty && result.failedChannels.isEmpty)
        check(result.message.hasPrefix("Moved 1 channel folder(s)"), result.message)
        check(atFirstProgress?.known == true, "both roots known before any file moved")
        check(atFirstProgress?.saved == true, "and persisted")
        check(atFirstProgress?.rootStillOld == true, "while the library root is still the old one")
        check(atFirstProgress?.oldFileThere == true)
        let rows = await fx.rows(ch.id)
        for v in vids {
            let r = rows[v.youtubeVideoId]
            check(r?.localFilePath.hasPrefix(fx.newRoot + "/") == true && r.map { p3Exists($0.localFilePath) } == true, "row follows the file")
            check(r?.thumbnailPath.hasPrefix(fx.newRoot + "/") == true && r.map { p3Exists($0.thumbnailPath) } == true)
            check(!p3Exists(v.localFilePath), "gone from the old root")
        }
        let bannerDB = await fx.bannerInDB(ch.id)
        check(bannerDB?.hasPrefix(fx.newRoot + "/") == true)
        checkEqual(fx.state.settings.downloadFolderPath ?? "", fx.newRoot)
        check(fx.state.settings.knownLibraryRoots.contains(fx.oldRoot) && fx.state.settings.knownLibraryRoots.contains(fx.newRoot))
        check(fx.box.saved.count >= 2, "saved before the move and after it")
        check(fx.state.videosForChannel(ch.id).allSatisfy { $0.localFilePath.hasPrefix(fx.newRoot + "/") }, "memory matches the database")
        let backups = (try? fm.contentsOfDirectory(atPath: fx.dir.path + "/backups")) ?? []
        check(backups.contains { $0.contains("pre-relocate-move") }, "database snapshot taken first: \(backups)")
        await fx.state.library.flushPersistence()
    }

    // ===== BA-1: channel without a folder / resume after an interrupted Move ==================
    suite("P3 BA-1: a channel whose folder is missing everywhere keeps its paths; an interrupted Move is repaired by running it again")
    do {
        let fx = await P3Fixture(createOldRoot: true)
        defer { fx.cleanup() }
        let (chA, vidsA) = fx.addChannel("Alpha", folder: "alpha", order: 0, videos: ["cccccccccc1"], root: fx.oldRoot)
        let (chB, vidsB) = fx.addChannel("Beta", folder: "beta", order: 1, videos: ["dddddddddd1"], root: fx.oldRoot, files: false)   // never on disk
        // Gamma: the folder was already moved by an interrupted run (rows still old).
        let (chG, vidsG) = fx.addChannel("Gamma", folder: "gamma", order: 2, videos: ["eeeeeeeeee1"], root: fx.oldRoot, files: false)
        for v in vidsG {
            p3Write(v.localFilePath.replacingOccurrences(of: fx.oldRoot, with: fx.newRoot), 5000)
            p3Write(v.thumbnailPath.replacingOccurrences(of: fx.oldRoot, with: fx.newRoot), 200)
        }
        await fx.state.library.flushPersistence()
        let result = await fx.state.maintenance.relocate(to: fx.newRoot, mode: .move)
        check(result.ok, result.message)
        checkEqual(result.movedChannels, 2, "Alpha moved, Gamma repaired; Beta had nothing to move")
        let rowsA = await fx.rows(chA.id)
        let rowsB = await fx.rows(chB.id)
        let rowsG = await fx.rows(chG.id)
        check(rowsA[vidsA[0].youtubeVideoId]?.localFilePath.hasPrefix(fx.newRoot + "/") == true)
        checkEqual(rowsB[vidsB[0].youtubeVideoId]?.localFilePath ?? "?", vidsB[0].localFilePath, "Beta's row was NOT rewritten")
        check(rowsG[vidsG[0].youtubeVideoId]?.localFilePath.hasPrefix(fx.newRoot + "/") == true, "Gamma's row now points at the files that are already there")
        check(rowsG[vidsG[0].youtubeVideoId].map { p3Exists($0.localFilePath) } == true)
        await fx.state.library.flushPersistence()
    }

    // ===== RM-1 end to end =====================================================================
    suite("P3 RM-1: a conflicting file keeps its row on the good source copy; the rest of the channel still moves")
    do {
        let fx = await P3Fixture(createOldRoot: true)
        defer { fx.cleanup() }
        let (ch, vids) = fx.addChannel("Alpha", folder: "alpha", order: 0, videos: ["ffffffffff1", "ffffffffff2"], root: fx.oldRoot, banner: true)
        // A leftover of an earlier attempt: smaller AND different bytes (not a prefix) for video 1;
        // an unfinished (prefix) copy for video 2.
        let conflicted = vids[0], unfinished = vids[1]
        p3Write(conflicted.localFilePath.replacingOccurrences(of: fx.oldRoot, with: fx.newRoot), 3000, salt: 9)
        p3Write(unfinished.localFilePath.replacingOccurrences(of: fx.oldRoot, with: fx.newRoot), 3000)
        // The banner also clashes.
        p3Write(fx.newRoot + "/alpha/banner.jpg", 100, salt: 3)
        await fx.state.library.flushPersistence()
        let result = await fx.state.maintenance.relocate(to: fx.newRoot, mode: .move)
        check(result.ok, result.message)
        checkEqual(Set(result.conflicts.map { ($0 as NSString).lastPathComponent }),
                   Set([(conflicted.localFilePath as NSString).lastPathComponent, "banner.jpg"]),
                   "video 1 and the banner are conflicts; the unfinished copy of video 2 healed: \(result.conflicts)")
        check(result.message.contains("both copies were kept"), result.message)
        check(result.message.contains("still play from the previous folder"), result.message)
        let rows = await fx.rows(ch.id)
        let r1 = rows[conflicted.youtubeVideoId], r2 = rows[unfinished.youtubeVideoId]
        checkEqual(r1?.localFilePath ?? "?", conflicted.localFilePath, "the row stays on the intact source copy")
        checkEqual(p3Size(conflicted.localFilePath) ?? -1, 5000, "which is complete")
        check(r1?.thumbnailPath.hasPrefix(fx.newRoot + "/") == true, "its thumbnail (no conflict) did move")
        check(r2?.localFilePath.hasPrefix(fx.newRoot + "/") == true, "video 2 moved")
        check(p3Read(r2?.localFilePath ?? "") == p3Bytes(5000), "and its destination is the complete file, not the unfinished one")
        check(!p3Exists(unfinished.localFilePath), "its source is gone")
        let bannerDB = await fx.bannerInDB(ch.id)
        checkEqual(bannerDB ?? "?", ch.bannerPath, "banner row restored to the source banner")
        // The follow-up verify must not undo that by 'preferring' the truncated copy.
        let live = fx.state.videosForChannel(ch.id).first { $0.id == conflicted.id }
        checkEqual(live?.localFilePath ?? "?", conflicted.localFilePath, "after verify and reload too")
        check(live?.downloadState == .ready)
        await fx.state.library.flushPersistence()
    }

    // ===== RM-2 end to end =====================================================================
    suite("P3 RM-2: Move into a library whose channel folders alias the old ones destroys nothing")
    do {
        let fx = await P3Fixture(createOldRoot: true)
        defer { fx.cleanup() }
        let (chA, vidsA) = fx.addChannel("Alpha", folder: "alpha", order: 0, videos: ["gggggggggg1"], root: fx.oldRoot)
        let (chB, vidsB) = fx.addChannel("Beta", folder: "beta", order: 1, videos: ["hhhhhhhhhh1"], root: fx.oldRoot)
        // Alpha: only its videos folder is an alias; Beta: the whole channel folder is.
        try? fm.createDirectory(atPath: fx.newRoot + "/alpha", withIntermediateDirectories: true)
        p3Symlink(fx.newRoot + "/alpha/videos", to: fx.oldRoot + "/alpha/videos")
        p3Symlink(fx.newRoot + "/beta", to: fx.oldRoot + "/beta")
        await fx.state.library.flushPersistence()
        let result = await fx.state.maintenance.relocate(to: fx.newRoot, mode: .move)
        check(result.ok, result.message)
        check(result.conflicts.isEmpty, "\(result.conflicts)")
        for v in vidsA + vidsB {
            checkEqual(p3Size(v.localFilePath) ?? -1, 5000, "the original is still on disk: \(v.localFilePath)")
        }
        let rowsA = await fx.rows(chA.id)
        let rowsB = await fx.rows(chB.id)
        for (rows, vids) in [(rowsA, vidsA), (rowsB, vidsB)] {
            let r = rows[vids[0].youtubeVideoId]
            check(r.map { p3Exists($0.localFilePath) } == true, "the stored path resolves to a real file")
            check(r.map { LibraryPaths.isSamePhysicalFile($0.localFilePath, vids[0].localFilePath) } == true, "and it is the original")
        }
        await fx.state.library.flushPersistence()
    }

    suite("P3 RM-2: the folder picker's analysis recognises an alias of the current library")
    do {
        let fx = await P3Fixture(createOldRoot: true)
        defer { fx.cleanup() }
        let (_, vids) = fx.addChannel("Alpha", folder: "alpha", order: 0, videos: ["iiiiiiiiii1"], root: fx.oldRoot)
        let alias = fx.dir.path + "/alias-of-library"
        p3Symlink(alias, to: fx.oldRoot)
        await fx.state.library.flushPersistence()
        let analysis = await fx.state.maintenance.analyzeFolder(alias)
        check(analysis.currentRootReachable && analysis.exists)
        check(analysis.isCurrentRoot || analysis.isInsideCurrentRoot || analysis.containsCurrentRoot, "treated as the library itself")
        check(!analysis.canMove)
        let result = await fx.state.maintenance.relocate(to: alias, mode: .move)
        check(!result.ok)
        checkEqual(p3Size(vids[0].localFilePath) ?? -1, 5000, "the file is untouched")
        check(fx.box.saved.isEmpty, "settings untouched")
    }

    // ===== GB-6: a video opened mid-move =======================================================
    suite("P3 GB-6: a video opened during a Move stops the loop between channels; the rest stays put and is reported")
    do {
        let fx = await P3Fixture(createOldRoot: true)
        defer { fx.cleanup() }
        let (chA, vidsA) = fx.addChannel("Alpha", folder: "alpha", order: 0, videos: ["jjjjjjjjjj1"], root: fx.oldRoot)
        let (chB, vidsB) = fx.addChannel("Beta", folder: "beta", order: 1, videos: ["kkkkkkkkkk1"], root: fx.oldRoot)
        await fx.state.library.flushPersistence()
        fx.state.maintenance.onRelocationProgress = { [unowned fx] done, _, _ in
            if done == 1 { fx.state.downloadGate.playerDidAppear() }
        }
        let result = await fx.state.maintenance.relocate(to: fx.newRoot, mode: .move)
        check(!result.ok)
        checkEqual(result.failedChannels, ["Beta"], "the channel that did not get its turn is listed")
        checkEqual(result.movedChannels, 1)
        check(result.message.hasPrefix("Stopped because a video was opened."), result.message)
        check(result.message.contains("Choose Move again to finish."), result.message)
        let rowsA = await fx.rows(chA.id)
        let rowsB = await fx.rows(chB.id)
        check(rowsA[vidsA[0].youtubeVideoId]?.localFilePath.hasPrefix(fx.newRoot + "/") == true, "Alpha moved before the player opened")
        check(rowsA[vidsA[0].youtubeVideoId].map { p3Exists($0.localFilePath) } == true)
        checkEqual(rowsB[vidsB[0].youtubeVideoId]?.localFilePath ?? "?", vidsB[0].localFilePath, "Beta's row is unchanged")
        checkEqual(p3Size(vidsB[0].localFilePath) ?? -1, 5000, "and so is its file")
        check(fx.state.settings.knownLibraryRoots.contains(fx.oldRoot), "the old root stays known so Beta's videos keep playing")
        check(!fx.state.maintenance.isRelocating)
    }

    // ===== MM-2: explicit override of the mass-missing hold ====================================
    suite("P3 MM-2: verify(overrideMassMissingHold:) re-queues even an implausible missing count; the default still holds")
    do {
        let fx = await P3Fixture(createOldRoot: true)
        defer { fx.cleanup() }
        let (ch, vids) = fx.addChannel("Alpha", folder: "alpha", order: 0,
                                       videos: (1...30).map { String(format: "mmmmmmm%04d", $0) },
                                       root: fx.oldRoot, files: false)
        for v in vids.prefix(7) { p3Write(v.localFilePath, 70_000); p3Write(v.thumbnailPath, 200) }   // 23 of 30 missing
        for v in vids.dropFirst(7) { p3Write(v.thumbnailPath, 200) }
        await fx.state.library.flushPersistence()
        let held = await fx.state.maintenance.verify(requeueMissing: true)
        check(held.requeueHeld && held.requeued == 0 && fx.state.missingRequeueHeld, "default: held")
        check(fx.state.videosForChannel(ch.id).allSatisfy { $0.downloadState == .ready })
        let forced = await fx.state.maintenance.verify(requeueMissing: true, overrideMassMissingHold: true)
        check(!forced.requeueHeld, "no hold when overridden")
        checkEqual(forced.missingFiles, 23)
        checkEqual(forced.requeued, 23)
        check(!fx.state.missingRequeueHeld)
        checkEqual(fx.state.videosForChannel(ch.id).filter { $0.downloadState == .queued }.count, 23)
        await fx.state.library.flushPersistence()
    }
}
