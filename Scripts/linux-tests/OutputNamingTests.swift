import Foundation

func runOutputNamingTests() {
    let fm = FileManager.default
    func tempDir() -> String {
        let d = NSTemporaryDirectory() + "lt-naming-\(UUID().uuidString)"
        try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        return d
    }
    func touch(_ dir: String, _ name: String, bytes: Int = 1) {
        _ = fm.createFile(atPath: dir + "/" + name, contents: Data(repeating: 0x41, count: bytes))
    }

    suite("OutputNaming ids and planned names")
    let uuid = UUID(uuidString: "1A2B3C4D-0000-4000-8000-000000000001")!
    checkEqual(OutputNaming.uuid8(of: uuid), "1A2B3C4D", "uuid8 is the upper-case uuidString prefix (existing files carry it)")
    checkEqual(OutputNaming.uuid8(of: uuid), String(uuid.uuidString.prefix(8)))
    checkEqual(OutputNaming.suffix(uuid8: "1A2B3C4D"), "-1A2B3C4D")
    checkEqual(OutputNaming.plannedFileName(youtubeId: "dQw4w9WgXcQ", uuid: uuid) ?? "", "dQw4w9WgXcQ-1A2B3C4D.mp4")
    checkEqual(OutputNaming.plannedPath(youtubeId: "dQw4w9WgXcQ", uuid: uuid, in: "/lib/chan/videos") ?? "",
               "/lib/chan/videos/dQw4w9WgXcQ-1A2B3C4D.mp4")
    check(OutputNaming.plannedFileName(youtubeId: "--exec", uuid: uuid) == nil)
    check(OutputNaming.plannedFileName(youtubeId: "../../etc/pa", uuid: uuid) == nil)
    check(OutputNaming.plannedPath(youtubeId: "short", uuid: uuid, in: "/x") == nil)
    // Id validation list from security SEC-04.
    for ok in ["dQw4w9WgXcQ", "a-_B1c2D3e4", "___________", "-----------"] { check(OutputNaming.isValidYouTubeId(ok), ok) }
    for bad in ["", "a", "dQw4w9WgXc", "dQw4w9WgXcQQ", "--exec", "../../x", "ab/cdefghij", "a b c d e f ", "dQw4w9WgXc\0",
                "dQw4w9WgXc.", "dQw4w9WgXcé", "$(whoami)ab", "%(id)s%(id)s"] {
        check(!OutputNaming.isValidYouTubeId(bad), "invalid \(bad.debugDescription)")
    }
    // The planned name is always a single, safe path component.
    for id in ["dQw4w9WgXcQ", "a-_B1c2D3e4", "-----------"] {
        let n = OutputNaming.plannedFileName(youtubeId: id, uuid: uuid) ?? ""
        check(LibraryPaths.isSafeComponent(n) && n.utf8.count == 11 + 9 + 4, "component \(n)")
    }

    suite("OutputNaming.belongsToVideo / isFinalFile (single suffix rule)")
    let u8 = "1A2B3C4D"
    for name in ["cartoon-1A2B3C4D.mp4", "cartoon-1A2B3C4D.mp4.part", "cartoon-1A2B3C4D.temp.mp4", "cartoon-1A2B3C4D.f137.mp4",
                 "cartoon-1A2B3C4D.f140.m4a.part", "cartoon-1A2B3C4D.webp", "cartoon-1A2B3C4D.jpg", "cartoon-1A2B3C4D.mp4.ytdl",
                 "dQw4w9WgXcQ-1A2B3C4D.mp4", "cartoon-1a2b3c4d.mp4", "cartoon-1A2B3C4D"] {
        check(OutputNaming.belongsToVideo(fileName: name, uuid8: u8), "belongs: \(name)")
    }
    for name in ["cartoon-1A2B3C4D-extra.mp4", "cartoon-1A2B3C4E.mp4", "x-1A2B3C4D-9F8E7D6C.mp4", "-1A2B3C4D.mp4", "1A2B3C4D.mp4",
                 "notes.txt", "", "cartoon-1A2B3C4D5.mp4"] {
        check(!OutputNaming.belongsToVideo(fileName: name, uuid8: u8), "does not belong: \(name)")
    }
    check(!OutputNaming.belongsToVideo(fileName: "a-1A2B3C4D.mp4", uuid8: "1A2B3C4"), "uuid8 must be 8 chars")
    let exts: Set<String> = ["mp4", "m4v", "mov"]
    check(OutputNaming.isFinalFile(fileName: "cartoon-1A2B3C4D.mp4", uuid8: u8, extensions: exts))
    check(OutputNaming.isFinalFile(fileName: "cartoon-1A2B3C4D.MP4", uuid8: u8, extensions: exts), "extension case-insensitive")
    check(!OutputNaming.isFinalFile(fileName: "cartoon-1A2B3C4D.mp4.part", uuid8: u8, extensions: exts), ".part is not final")
    check(!OutputNaming.isFinalFile(fileName: "cartoon-1A2B3C4D.temp.mp4", uuid8: u8, extensions: exts), ".temp.mp4 is not final")
    check(!OutputNaming.isFinalFile(fileName: "cartoon-1A2B3C4D.f137.mp4", uuid8: u8, extensions: exts), "fragment is not final")
    check(!OutputNaming.isFinalFile(fileName: "cartoon-1A2B3C4D.webp", uuid8: u8, extensions: exts))
    check(!OutputNaming.isFinalFile(fileName: "cartoon-1A2B3C4D", uuid8: u8, extensions: exts), "no extension")
    check(!OutputNaming.isFinalFile(fileName: "other-1A2B3C4E.mp4", uuid8: u8, extensions: exts))

    suite("OutputNaming.adoptExisting")
    do {
        let d = tempDir(); defer { try? fm.removeItem(atPath: d) }
        check(OutputNaming.adoptExisting(in: d, uuid8: u8) == nil, "empty directory")
        check(OutputNaming.adoptExisting(in: d + "/missing", uuid8: u8) == nil, "missing directory")
        touch(d, "unrelated-9F8E7D6C.mp4.part", bytes: 500)
        touch(d, "notes.txt")
        check(OutputNaming.adoptExisting(in: d, uuid8: u8) == nil, "other videos' files are ignored")
        // Old scheme: title-based .part from an earlier attempt.
        touch(d, "old-title-here-1A2B3C4D.mp4.part", bytes: 1000)
        checkEqual(OutputNaming.adoptExisting(in: d, uuid8: u8) ?? "", d + "/old-title-here-1A2B3C4D.mp4", ".part adopted, base .mp4 returned")
        // Thumbnails alone do not count as an in-flight download.
        let d2 = tempDir(); defer { try? fm.removeItem(atPath: d2) }
        touch(d2, "t-1A2B3C4D.webp", bytes: 100); touch(d2, "t-1A2B3C4D.jpg", bytes: 100)
        check(OutputNaming.adoptExisting(in: d2, uuid8: u8) == nil, "thumbnail-only is not adopted")
        // New scheme file.
        let d3 = tempDir(); defer { try? fm.removeItem(atPath: d3) }
        touch(d3, "dQw4w9WgXcQ-1A2B3C4D.mp4.part", bytes: 10)
        checkEqual(OutputNaming.adoptExisting(in: d3, uuid8: u8) ?? "", d3 + "/dQw4w9WgXcQ-1A2B3C4D.mp4")
        // Merge-phase leftovers adopt too.
        let d4 = tempDir(); defer { try? fm.removeItem(atPath: d4) }
        touch(d4, "slug-1A2B3C4D.f137.mp4", bytes: 50); touch(d4, "slug-1A2B3C4D.f140.m4a", bytes: 20)
        checkEqual(OutputNaming.adoptExisting(in: d4, uuid8: u8) ?? "", d4 + "/slug-1A2B3C4D.mp4")
        let d5 = tempDir(); defer { try? fm.removeItem(atPath: d5) }
        touch(d5, "slug-1A2B3C4D.temp.mp4", bytes: 50)
        checkEqual(OutputNaming.adoptExisting(in: d5, uuid8: u8) ?? "", d5 + "/slug-1A2B3C4D.mp4")
        // Case-insensitive uuid8.
        checkEqual(OutputNaming.adoptExisting(in: d3, uuid8: "1a2b3c4d") ?? "", d3 + "/dQw4w9WgXcQ-1A2B3C4D.mp4")
        // Two earlier titles: the finished .mp4 wins; otherwise the larger one; deterministic.
        let d6 = tempDir(); defer { try? fm.removeItem(atPath: d6) }
        touch(d6, "aaa-1A2B3C4D.mp4.part", bytes: 900)
        touch(d6, "zzz-1A2B3C4D.mp4", bytes: 10)
        checkEqual(OutputNaming.adoptExisting(in: d6, uuid8: u8) ?? "", d6 + "/zzz-1A2B3C4D.mp4", "finished file wins")
        let d7 = tempDir(); defer { try? fm.removeItem(atPath: d7) }
        touch(d7, "aaa-1A2B3C4D.mp4.part", bytes: 100)
        touch(d7, "zzz-1A2B3C4D.mp4.part", bytes: 900)
        checkEqual(OutputNaming.adoptExisting(in: d7, uuid8: u8) ?? "", d7 + "/zzz-1A2B3C4D.mp4", "bigger partial wins")
        let d8 = tempDir(); defer { try? fm.removeItem(atPath: d8) }
        touch(d8, "bbb-1A2B3C4D.mp4.part", bytes: 100)
        touch(d8, "aaa-1A2B3C4D.mp4.part", bytes: 100)
        checkEqual(OutputNaming.adoptExisting(in: d8, uuid8: u8) ?? "", d8 + "/aaa-1A2B3C4D.mp4", "tie breaks lexicographically")
        check(OutputNaming.adoptExisting(in: d8, uuid8: "short") == nil, "bad uuid8")
    }
}
