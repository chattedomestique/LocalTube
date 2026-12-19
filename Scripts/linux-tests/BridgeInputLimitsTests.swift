import Foundation

// Input bounds at the bridge (SEC-15) and the picker-bound relocation (SEC-02).

func runBridgeInputLimitsTests() {
    suite("BridgeInputLimits: control characters")
    check(!BridgeInputLimits.hasControlCharacters("Cocomelon 🎵"))
    check(!BridgeInputLimits.hasControlCharacters("Ünïcödé — ok “quotes”"))
    check(BridgeInputLimits.hasControlCharacters("a\nb"))
    check(BridgeInputLimits.hasControlCharacters("a\tb"))
    check(BridgeInputLimits.hasControlCharacters("a\u{0}b"))
    check(BridgeInputLimits.hasControlCharacters("esc\u{1B}[31m"))
    check(BridgeInputLimits.hasControlCharacters("del\u{7F}"))
    check(BridgeInputLimits.hasControlCharacters("line\u{2028}sep"))
    check(BridgeInputLimits.hasControlCharacters("para\u{2029}sep"))

    suite("BridgeInputLimits: cleanName")
    checkEqual(BridgeInputLimits.cleanName("  Bluey  ", maxLength: 100), "Bluey")
    check(BridgeInputLimits.cleanName("", maxLength: 100) == nil)
    check(BridgeInputLimits.cleanName("   \n ", maxLength: 100) == nil)
    check(BridgeInputLimits.cleanName("two\nlines", maxLength: 100) == nil, "inner newline rejected")
    check(BridgeInputLimits.cleanName("nul\u{0}byte", maxLength: 100) == nil)
    checkEqual(BridgeInputLimits.cleanName(String(repeating: "a", count: 100), maxLength: 100)?.count, 100)
    check(BridgeInputLimits.cleanName(String(repeating: "a", count: 101), maxLength: 100) == nil)
    check(BridgeInputLimits.cleanName(String(repeating: "a", count: 61), maxLength: BridgeInputLimits.maxProfileNameLength) == nil)
    // Length counts characters, not bytes: 60 emoji are fine.
    checkEqual(BridgeInputLimits.cleanName(String(repeating: "🎵", count: 60), maxLength: 60)?.count, 60)
    // Surrounding whitespace/newlines are trimmed, not rejected.
    checkEqual(BridgeInputLimits.cleanName("\nName\n", maxLength: 10), "Name")

    suite("BridgeInputLimits: cleanEmoji")
    checkEqual(BridgeInputLimits.cleanEmoji("🥁"), "🥁")
    checkEqual(BridgeInputLimits.cleanEmoji(""), "", "empty = clear")
    checkEqual(BridgeInputLimits.cleanEmoji("👨‍👩‍👧‍👦"), "👨‍👩‍👧‍👦", "a ZWJ family is one character")
    check(BridgeInputLimits.cleanEmoji(String(repeating: "a", count: 17)) == nil)
    check(BridgeInputLimits.cleanEmoji("a\nb") == nil)
    check(BridgeInputLimits.cleanEmoji(String(repeating: "👨‍👩‍👧‍👦", count: 8)) == nil, "bounded in bytes too")

    suite("BridgeInputLimits: cleanToken (icon / colour)")
    checkEqual(BridgeInputLimits.cleanToken("Heart", maxLength: 40), "Heart")
    checkEqual(BridgeInputLimits.cleanToken("lavender", maxLength: 24), "lavender")
    checkEqual(BridgeInputLimits.cleanToken("#FF8A80", maxLength: 24), "#FF8A80")
    checkEqual(BridgeInputLimits.cleanToken("sky-blue_2", maxLength: 24), "sky-blue_2")
    checkEqual(BridgeInputLimits.cleanToken("", maxLength: 24), "", "empty = clear")
    check(BridgeInputLimits.cleanToken("a b", maxLength: 24) == nil)
    check(BridgeInputLimits.cleanToken("a;b", maxLength: 24) == nil)
    check(BridgeInputLimits.cleanToken("<script>", maxLength: 24) == nil)
    check(BridgeInputLimits.cleanToken("../../x", maxLength: 24) == nil)
    check(BridgeInputLimits.cleanToken(String(repeating: "a", count: 25), maxLength: 24) == nil)
    check(BridgeInputLimits.cleanToken("é", maxLength: 24) == nil)

    suite("BridgeInputLimits: addVideoURLs bounds")
    checkEqual(BridgeInputLimits.maxURLsPerRequest, 50)
    checkEqual(BridgeInputLimits.acceptableVideoURL("  https://youtu.be/dQw4w9WgXcQ  "), "https://youtu.be/dQw4w9WgXcQ")
    check(BridgeInputLimits.acceptableVideoURL("") == nil)
    check(BridgeInputLimits.acceptableVideoURL("   ") == nil)
    check(BridgeInputLimits.acceptableVideoURL("https://youtu.be/dQw4w9WgXcQ\nhttps://evil") == nil, "two lines in one string")
    check(BridgeInputLimits.acceptableVideoURL("https://youtu.be/a\u{0}b") == nil)
    let longURL = "https://www.youtube.com/watch?v=dQw4w9WgXcQ&x=" + String(repeating: "a", count: 400)
    check(BridgeInputLimits.acceptableVideoURL(longURL) == nil, "over \(BridgeInputLimits.maxURLLength) characters")
    let okLong = "https://www.youtube.com/watch?v=dQw4w9WgXcQ&x=" + String(repeating: "a", count: 200)
    check(BridgeInputLimits.acceptableVideoURL(okLong) != nil)
    // A clean URL still goes through the video-id allowlist afterwards.
    check(BridgeInputLimits.acceptableVideoURL("https://youtu.be/dQw4w9WgXcQ")?.youtubeVideoId == "dQw4w9WgXcQ")

    suite("BridgeInputLimits: id lists and paths")
    let ids = (0..<3).map { _ in UUID() }
    checkEqual(BridgeInputLimits.uuidList(ids.map(\.uuidString)) ?? [], ids)
    checkEqual(BridgeInputLimits.uuidList(["not-a-uuid", ids[0].uuidString]) ?? [], [ids[0]], "bad entries dropped")
    checkEqual(BridgeInputLimits.uuidList([]) ?? [UUID()], [])
    let tooMany = Array(repeating: ids[0].uuidString, count: BridgeInputLimits.maxIdListCount + 1)
    check(BridgeInputLimits.uuidList(tooMany) == nil, "refused, not truncated")
    check(BridgeInputLimits.uuidList(Array(tooMany.dropLast())) != nil, "at the limit is fine")
    check(BridgeInputLimits.isAcceptablePath("/Volumes/Media/LocalTube"))
    check(!BridgeInputLimits.isAcceptablePath(""))
    check(!BridgeInputLimits.isAcceptablePath("/a\u{0}b"))
    check(!BridgeInputLimits.isAcceptablePath("/" + String(repeating: "a", count: 5000)))

    suite("PickedFolderBinding: relocation only to the picked folder, once")
    do {
        var b = PickedFolderBinding()
        check(b.pendingPath == nil)
        check(!b.consume("/Volumes/Media/LocalTube"), "nothing picked yet")
        b.record("/Volumes/Media/LocalTube/")
        checkEqual(b.pendingPath, "/Volumes/Media/LocalTube", "stored normalised")
        check(!b.consume("/etc"), "a different path is refused")
        check(!b.consume("/Volumes/Media"), "a parent is refused")
        check(!b.consume("/Volumes/Media/LocalTube/sub"), "a child is refused")
        check(!b.consume(""))
        check(b.pendingPath != nil, "a refusal does not spend the pick")
        check(b.consume("/Volumes/Media/LocalTube"), "the exact path is accepted")
        check(!b.consume("/Volumes/Media/LocalTube"), "single use")
        check(b.pendingPath == nil)

        // Equivalent spellings of the same folder are accepted.
        b.record("/Volumes/Media/./LocalTube")
        check(b.consume("/Volumes//Media/LocalTube/"), "normalised comparison")

        // The latest pick replaces the earlier one.
        b.record("/a/one")
        b.record("/a/two")
        check(!b.consume("/a/one"), "an older pick is gone")
        check(b.consume("/a/two"))

        b.record("/a/three")
        b.clear()
        check(!b.consume("/a/three"))
        b.record("")
        check(b.pendingPath == nil, "an empty pick records nothing")
    }
}
