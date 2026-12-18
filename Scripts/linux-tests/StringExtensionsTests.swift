import Foundation

// Golden tests for String.slugified() written BEFORE the 255-byte / NFC /
// trailing-hyphen hardening: ordinary titles must keep producing exactly the
// same slug, because channel folder names derived from them are persisted.
// Also covers the YouTube id / channel-ref allowlists (security SEC-04/05).
func runStringExtensionsTests() {
    suite("String.slugified() golden values (ordinary titles unchanged)")
    let golden: [(String, String)] = [
        ("Bluey Full Episodes | Season 1 - Best Moments!", "bluey-full-episodes-season-1-best-moments"),
        ("Cocomelon 🎵 Nursery Rhymes", "cocomelon-nursery-rhymes"),
        ("Peppa Pig: The Muddy Puddle (Episode #12)", "peppa-pig-the-muddy-puddle-episode-12"),
        ("Café Münchner Über Alles", "cafe-munchner-uber-alles"),
        ("LEARN COLORS with Trucks 4K", "learn-colors-with-trucks-4k"),
        ("Baby Shark Dance | #babyshark", "baby-shark-dance-babyshark"),
        ("What's New? It's \"Fun\" & Games / Part 2", "what-s-new-it-s-fun-games-part-2"),
        ("   leading and trailing   ", "leading-and-trailing"),
        ("Song_with_underscores-and-dashes", "song-with-underscores-and-dashes"),
        ("100% Real 100% Fun 2024", "100-real-100-fun-2024"),
        ("Mr. Rogers' Neighborhood S01E01", "mr-rogers-neighborhood-s01e01"),
        ("Video dQw4w9WgXcQ", "video-dqw4w9wgxcq"),
        ("A", "a"),
        ("🎵🎶🎵", "channel"),
        ("Ending with dot...", "ending-with-dot"),
        ("a/b\\c:d*e?f\"g<h>i|j", "a-b-c-d-e-f-g-h-i-j"),
    ]
    for (input, expected) in golden {
        checkEqual(input.slugified(), expected, "slug of \(input.debugDescription)")
    }

    suite("String.slugified() safety properties")
    let hostile = [
        "", " ", "..", "...", "///", "\0", "-rf", "--exec",
        String(repeating: "🎵", count: 300),
        String(repeating: "あ", count: 200),
        String(repeating: "word-", count: 100),
        String(repeating: "x", count: 1000),
        "Ⅻ roman ① circled ½ ²",
        "مرحبا بالعالم",
    ]
    for h in hostile {
        let s = h.slugified()
        check(!s.isEmpty, "non-empty for \(h.prefix(12).debugDescription)")
        check(!s.contains("/") && !s.contains("\0"), "no separators")
        check(s != "." && s != "..", "never dot components")
        check(s.utf8.count <= 200, "byte budget (\(s.utf8.count)) for \(h.prefix(12).debugDescription)")
        check(!s.hasSuffix("-") && !s.hasPrefix("-"), "no leading/trailing hyphen: \(s.debugDescription)")
        check(!s.hasSuffix(".") && !s.hasSuffix(" "), "no trailing dot/space")
        checkEqual(s.slugified(), s, "idempotent for \(h.prefix(12).debugDescription)")
    }
    // NFC and NFD spellings of the same title must produce the same slug.
    let nfc = "Caf\u{00E9} Cr\u{00E8}me"
    let nfd = "Cafe\u{0301} Cre\u{0300}me"
    checkEqual(nfc.slugified(), nfd.slugified(), "NFC == NFD")
    // A 50-character cut that lands on a hyphen must not leave it dangling.
    let cut = String(repeating: "a", count: 49) + " tail"
    checkEqual(cut.slugified(), String(repeating: "a", count: 49), "cut at 50 chars drops the dangling hyphen")

    suite("YouTube id validation (SEC-04)")
    for ok in ["dQw4w9WgXcQ", "a-_B1c2D3e4", "-----------", "___________", "00000000000"] {
        check(ok.isValidYouTubeVideoId, "valid id \(ok)")
        check(String.isValidYouTubeVideoId(ok), "static valid id \(ok)")
    }
    let badIds = ["", "short", "dQw4w9WgXcQ1", "dQw4w9WgXc", "--exec", "../../x", "abc/defghij", "a b c d e f ",
                  "dQw4w9WgXc\0", "dQw4w9WgXc%", "dQw4w9WgXcé", "dQw4w9WgXc\n", "ｄＱw4w9WgXcQ"]
    for bad in badIds { check(!bad.isValidYouTubeVideoId, "invalid id \(bad.debugDescription)") }

    suite("youtubeVideoId extraction returns only valid ids")
    checkEqual("https://www.youtube.com/watch?v=dQw4w9WgXcQ".youtubeVideoId, "dQw4w9WgXcQ")
    checkEqual("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s&list=PLabc".youtubeVideoId, "dQw4w9WgXcQ")
    checkEqual("https://youtu.be/dQw4w9WgXcQ".youtubeVideoId, "dQw4w9WgXcQ")
    checkEqual("https://youtu.be/dQw4w9WgXcQ?si=abc".youtubeVideoId, "dQw4w9WgXcQ")
    checkEqual("https://www.youtube.com/shorts/dQw4w9WgXcQ".youtubeVideoId, "dQw4w9WgXcQ")
    checkEqual("https://m.youtube.com/watch?v=a-_B1c2D3e4".youtubeVideoId, "a-_B1c2D3e4")
    // The six inputs from security SEC-04 (previously returned raw junk).
    check("https://www.youtube.com/watch?v=--exec".youtubeVideoId == nil, "--exec rejected")
    check("https://www.youtube.com/watch?v=..%2F..%2Fx".youtubeVideoId == nil, "traversal rejected")
    check("https://youtu.be/..".youtubeVideoId == nil, "youtu.be/.. rejected")
    check("https://www.youtube.com/shorts/ab%2Fcd".youtubeVideoId == nil, "encoded slash rejected")
    check("https://www.youtube.com/watch?v=a%20b".youtubeVideoId == nil, "space rejected")
    check("https://www.youtube.com/watch?v=tooShort".youtubeVideoId == nil, "short id rejected")
    check("not a url".youtubeVideoId == nil, "garbage rejected")
    check("https://www.youtube.com/watch?v=dQw4w9WgXcQ".isYouTubeVideoURL, "valid URL recognised")
    check(!"https://www.youtube.com/watch?v=--exec".isYouTubeVideoURL, "invalid id is not a video URL")
    check(!"https://example.com/watch?v=dQw4w9WgXcQ".isYouTubeVideoURL, "foreign host is not a video URL")

    suite("YouTube channel reference validation (SEC-05)")
    let channelIds = ["UCuAXFkgsw1L7xaCfnd5JJOw", "@veritasium", "@Some.Handle_1-2", "veritasium", "abc"]
    for ok in channelIds {
        check(ok.isValidYouTubeChannelRef, "valid channel ref \(ok)")
        check(String.isValidYouTubeChannelRef(ok), "static valid channel ref \(ok)")
    }
    let badRefs = ["", "@", "@ab", "ab", "--exec", "-x-y-z", "@--exec", "UCx/../playlist?list=1", "a b c", "has space",
                   "https://www.youtube.com/@x", "foo/bar", "foo?x=1", "foo#bar", "@" + String(repeating: "a", count: 31),
                   String(repeating: "a", count: 31), "...", "name\n", "naïve"]
    for bad in badRefs { check(!bad.isValidYouTubeChannelRef, "invalid channel ref \(bad.debugDescription)") }
    check(("@" + String(repeating: "a", count: 30)).isValidYouTubeChannelRef, "30-char handle ok")
    check(("@" + String(repeating: "a", count: 3)).isValidYouTubeChannelRef, "3-char handle ok")
}
