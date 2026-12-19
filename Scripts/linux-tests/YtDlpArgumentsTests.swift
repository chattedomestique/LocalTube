import Foundation

func runYtDlpArgumentsTests() {
    let id = "dQw4w9WgXcQ"
    let url = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
    let out = "/Volumes/Library/chan/videos/dQw4w9WgXcQ-1A2B3C4D.mp4"

    func assertCommon(_ a: [String], _ what: String) {
        // UP-1: the owner's own yt-dlp config (cookies, proxy, extractor args) keeps working.
        check(!a.contains("--ignore-config"), "\(what): --ignore-config is NOT passed")
        check(a.count >= 2 && a[a.count - 2] == "--", "\(what): -- immediately before the operand")
        check(a.last?.hasPrefix("https://www.youtube.com/") == true, "\(what): URL is last")
        check(a.filter { $0 == "--" }.count == 1, "\(what): exactly one --")
        check(a.dropLast(2).allSatisfy { !$0.hasPrefix("https://") }, "\(what): URL appears once, after --")
    }
    func value(after flag: String, in a: [String]) -> String? {
        guard let i = a.firstIndex(of: flag), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    suite("YtDlpArguments.download")
    for q in DownloadQuality.allCases {
        guard let a = try? YtDlpArguments.download(videoId: id, outputPath: out, quality: q) else { check(false, "builds for \(q)"); continue }
        assertCommon(a, "download \(q)")
        checkEqual(a.last ?? "", url)
        checkEqual(value(after: "-f", in: a) ?? "", q.ytDlpFormat, "format from DownloadQuality.ytDlpFormat")
        checkEqual(value(after: "-o", in: a) ?? "", out, "-o carries the fixed path")
        checkEqual(value(after: "--merge-output-format", in: a) ?? "", "mp4")
        checkEqual(value(after: "--remux-video", in: a) ?? "", "mp4")
        checkEqual(value(after: "--socket-timeout", in: a) ?? "", "30")
        checkEqual(value(after: "--retry-sleep", in: a) ?? "", "exp=1:30")
        checkEqual(value(after: "--sleep-requests", in: a) ?? "", "1")
        checkEqual(value(after: "--convert-thumbnails", in: a) ?? "", "jpg")
        for flag in ["--write-thumbnail", "--no-playlist", "--newline"] { check(a.contains(flag), "\(flag) kept") }
        check(!a.contains("--no-warnings"), "--no-warnings dropped for downloads")
        check(!a.contains("--progress-template") && !a.contains("--print") && !a.contains("--progress"), "no progress-template rewrite")
    }
    if let a = try? YtDlpArguments.download(videoId: id, outputPath: out, quality: .best) {
        // UP-1: with --ignore-config gone, -f is the first argument; it must still come before the -- separator.
        check(a.firstIndex(of: "-f").map { $0 < (a.firstIndex(of: "--") ?? -1) } == true, "-f precedes --")
    }
    // A '%' in a library path must not be read as a template field.
    if let a = try? YtDlpArguments.download(videoId: id, outputPath: "/Volumes/100%(id)s/v/x.mp4", quality: .best) {
        checkEqual(value(after: "-o", in: a) ?? "", "/Volumes/100%%(id)s/v/x.mp4", "percent escaped for the template engine")
    }
    checkEqual(YtDlpArguments.outputTemplate(forPath: "/a/b.mp4"), "/a/b.mp4")

    suite("YtDlpArguments: hostile ids cannot become flags")
    for bad in ["--exec", "--exec=touch x", "../../x", "ab/cdefghij", "a b c d e f ", "", "short", "dQw4w9WgXcQ&x=1",
                "dQw4w9WgXcQ\n--exec", "$(id)abcdefg", "%(id)s%(id)s"] {
        do { _ = try YtDlpArguments.download(videoId: bad, outputPath: out, quality: .best); check(false, "download accepted \(bad.debugDescription)") }
        catch { checkEqual(error as? YtDlpArgumentError, .invalidVideoId) }
        check((try? YtDlpArguments.title(videoId: bad)) == nil, "title rejects \(bad.debugDescription)")
        check((try? YtDlpArguments.thumbnail(videoId: bad, outputBase: "/x/y")) == nil, "thumbnail rejects \(bad.debugDescription)")
    }
    // Even a valid-looking id that starts with '-' is only ever a URL operand after '--'.
    if let a = try? YtDlpArguments.download(videoId: "-----------", outputPath: out, quality: .best) {
        assertCommon(a, "dash id")
        checkEqual(a.last ?? "", "https://www.youtube.com/watch?v=-----------")
        check(!a.contains("-----------"), "the bare id never appears as an argument")
    } else { check(false, "11 dashes is a syntactically valid id") }

    suite("YtDlpArguments.title / thumbnail / listChannel / banner")
    if let a = try? YtDlpArguments.title(videoId: id) {
        assertCommon(a, "title")
        check(a.contains("--skip-download") && a.contains("--no-playlist") && a.contains("--no-warnings"))
        checkEqual(value(after: "--print", in: a) ?? "", "%(title)s")
        checkEqual(a.last ?? "", url)
    } else { check(false, "title builds") }
    if let a = try? YtDlpArguments.thumbnail(videoId: id, outputBase: "/lib/thumbs/refresh_dQw4w9WgXcQ") {
        assertCommon(a, "thumbnail")
        check(a.contains("--skip-download") && a.contains("--write-thumbnail") && a.contains("--no-playlist"))
        checkEqual(value(after: "--convert-thumbnails", in: a) ?? "", "jpg")
        checkEqual(value(after: "-o", in: a) ?? "", "/lib/thumbs/refresh_dQw4w9WgXcQ")
    } else { check(false, "thumbnail builds") }
    let ucId = "UCuAXFkgsw1L7xaCfnd5JJOw"
    if let a = try? YtDlpArguments.listChannel(channelRef: ucId) {
        assertCommon(a, "listChannel")
        check(a.contains("--flat-playlist"))
        checkEqual(value(after: "--print", in: a) ?? "", "%(id)s\t%(title)s\t%(duration)s")
        checkEqual(a.last ?? "", "https://www.youtube.com/channel/\(ucId)/videos")
        check(!a.contains("--playlist-end"))
    } else { check(false, "listChannel builds") }
    if let a = try? YtDlpArguments.listChannel(channelRef: "@some.handle", limit: 50) {
        assertCommon(a, "listChannel handle")
        checkEqual(a.last ?? "", "https://www.youtube.com/@some.handle/videos")
        checkEqual(value(after: "--playlist-end", in: a) ?? "", "50")
        check((a.firstIndex(of: "--playlist-end") ?? 99) < a.count - 2, "limit goes before --")
    } else { check(false, "listChannel handle builds") }
    checkEqual((try? YtDlpArguments.channelURL(channelRef: "bare")) ?? "", "https://www.youtube.com/@bare/videos")
    // RB-8: only a well-formed 24-character id goes to /channel/; anything else that merely starts with UC/HC is a handle.
    checkEqual((try? YtDlpArguments.channelURL(channelRef: "HCabcdef")) ?? "", "https://www.youtube.com/@HCabcdef/videos",
               "a short HC token is a handle, not a channel id")
    checkEqual((try? YtDlpArguments.channelURL(channelRef: "UCLAathletics")) ?? "", "https://www.youtube.com/@UCLAathletics/videos",
               "a handle typed without its @ is not routed to /channel/")
    checkEqual((try? YtDlpArguments.channelURL(channelRef: "@UCLAathletics")) ?? "", "https://www.youtube.com/@UCLAathletics/videos")
    checkEqual((try? YtDlpArguments.channelURL(channelRef: ucId)) ?? "", "https://www.youtube.com/channel/\(ucId)/videos", "a real UC id")
    checkEqual((try? YtDlpArguments.channelURL(channelRef: "HCuAXFkgsw1L7xaCfnd5JJOw")) ?? "",
               "https://www.youtube.com/channel/HCuAXFkgsw1L7xaCfnd5JJOw/videos", "a real HC id")
    checkEqual((try? YtDlpArguments.channelURL(channelRef: "UCuAXFkgsw1L7xaCfnd5JJO.")) ?? "",
               "https://www.youtube.com/@UCuAXFkgsw1L7xaCfnd5JJO./videos", "24 characters but not id characters")
    checkEqual((try? YtDlpArguments.channelURL(channelRef: "UCuAXFkgsw1L7xaCfnd5JJOwX")) ?? "",
               "https://www.youtube.com/@UCuAXFkgsw1L7xaCfnd5JJOwX/videos", "25 characters is not an id")
    for bad in ["--exec", "UCx/../playlist?list=1", "", "a b c", "@ab", "https://evil.example/x", "-x-y-z"] {
        do { _ = try YtDlpArguments.listChannel(channelRef: bad); check(false, "accepted \(bad.debugDescription)") }
        catch { checkEqual(error as? YtDlpArgumentError, .invalidChannelRef) }
        check((try? YtDlpArguments.banner(channelRef: bad)) == nil)
    }
    if let a = try? YtDlpArguments.banner(channelRef: ucId) {
        assertCommon(a, "banner")
        check(a.contains("--dump-single-json") && a.contains("--flat-playlist"))
        checkEqual(value(after: "--playlist-items", in: a) ?? "", "1")
    } else { check(false, "banner builds") }
    checkEqual((try? YtDlpArguments.videoURL(videoId: id)) ?? "", url)
}
