import Foundation

// MARK: - yt-dlp argument builders (PLAN D7)
//
// One pure place that builds every yt-dlp argv the app uses, so the safety
// properties are unit-testable instead of being re-typed at five call sites:
//
//  * The owner's own yt-dlp configuration (~/.config/yt-dlp/config,
//    /etc/yt-dlp.conf: cookies, proxy, extractor args) is HONOURED, exactly as
//    before this release: `--ignore-config` was dropped (UP-1) because a
//    silently ignored config makes every download fail the bot check. The
//    explicit `-o` below still wins over a config's output template.
//  * `--` immediately precedes the single URL operand and the URL is last,
//    so nothing after it can be parsed as an option (optparse honours `--`).
//  * Ids and channel references are validated here; a hostile value such as
//    "--exec" throws instead of becoming an argument.
//
// Behaviour is deliberately conservative (PLAN D7): same `-o <fixed path>`,
// same `[download] NN%` progress output (no progress-template rewrite), plus
// resilience flags. Nothing here can be verified against live YouTube from
// the Linux harness, so only flags documented in `yt-dlp --help` are used.

enum YtDlpArgumentError: Error, Equatable, Sendable {
    case invalidVideoId
    case invalidChannelRef
}

enum YtDlpArguments {

    // MARK: URLs

    /// `https://www.youtube.com/watch?v=<id>` for a validated id.
    static func videoURL(videoId: String) throws -> String {
        guard String.isValidYouTubeVideoId(videoId) else { throw YtDlpArgumentError.invalidVideoId }
        return "https://www.youtube.com/watch?v=\(videoId)"
    }

    /// The channel "videos" page for a validated reference:
    ///   a real channel id (`UC`/`HC` + 22 characters) -> /channel/<id>/videos,
    ///   @handle -> /@handle/videos, bare name -> /@name/videos.
    /// Only a well-formed id is routed to /channel/: a handle that merely
    /// starts with "UC" or "HC" (UCLAathletics) has no such page and would
    /// fail to sync for ever (RB-8).
    static func channelURL(channelRef: String) throws -> String {
        guard String.isValidYouTubeChannelRef(channelRef) else { throw YtDlpArgumentError.invalidChannelRef }
        if String.isYouTubeChannelId(channelRef) {
            return "https://www.youtube.com/channel/\(channelRef)/videos"
        } else if channelRef.hasPrefix("@") {
            return "https://www.youtube.com/\(channelRef)/videos"
        } else {
            return "https://www.youtube.com/@\(channelRef)/videos"
        }
    }

    // MARK: Builders

    /// Full video download into `outputPath` (a fixed, final `.mp4` path).
    ///
    /// `--no-warnings` is intentionally absent: the warnings that predict
    /// failure (missing JS runtime, nsig problems) must reach the log.
    /// `--remux-video mp4` turns a WebM/MKV fallback format into a real mp4
    /// (or fails loudly) instead of leaving WebM bytes under an .mp4 name.
    static func download(videoId: String, outputPath: String, quality: DownloadQuality) throws -> [String] {
        let url = try videoURL(videoId: videoId)
        return [
            "-f", quality.ytDlpFormat,
            "--merge-output-format", "mp4",
            "--remux-video", "mp4",
            // Written next to the video as <outputBase>.<ext>; the engine
            // moves it to the thumbnail folder after the download.
            "--write-thumbnail",
            "--convert-thumbnails", "jpg",
            "-o", outputTemplate(forPath: outputPath),
            "--no-playlist",
            "--newline",
            "--socket-timeout", "30",
            "--retry-sleep", "exp=1:30",
            "--sleep-requests", "1",
            "--",
            url,
        ]
    }

    /// Title only, no download. Used solely for the `Video <id>` placeholder.
    static func title(videoId: String) throws -> [String] {
        let url = try videoURL(videoId: videoId)
        return [
            "--skip-download",
            "--print", "%(title)s",
            "--no-playlist",
            "--no-warnings",
            "--socket-timeout", "30",
            "--",
            url,
        ]
    }

    /// Flat metadata listing of a channel: one `id<TAB>title<TAB>duration`
    /// line per entry. `limit` caps the entries (`--playlist-end`).
    static func listChannel(channelRef: String, limit: Int? = nil) throws -> [String] {
        let url = try channelURL(channelRef: channelRef)
        var args = [
            "--flat-playlist",
            "--print", "%(id)s\t%(title)s\t%(duration)s",
            "--no-warnings",
            "--socket-timeout", "30",
        ]
        if let limit, limit > 0 { args += ["--playlist-end", String(limit)] }
        args += ["--", url]
        return args
    }

    /// Thumbnail only (refresh for an already-downloaded video). yt-dlp
    /// appends the extension to `outputBase`.
    static func thumbnail(videoId: String, outputBase: String) throws -> [String] {
        let url = try videoURL(videoId: videoId)
        return [
            "--skip-download",
            "--write-thumbnail",
            "--convert-thumbnails", "jpg",
            "--no-playlist",
            "--no-warnings",
            "--socket-timeout", "30",
            "-o", outputTemplate(forPath: outputBase),
            "--",
            url,
        ]
    }

    /// Channel-level JSON (banner/avatar URLs) via one flat entry.
    static func banner(channelRef: String) throws -> [String] {
        let url = try channelURL(channelRef: channelRef)
        return [
            "--dump-single-json",
            "--flat-playlist",
            "--playlist-items", "1",
            "--no-warnings",
            "--socket-timeout", "30",
            "--",
            url,
        ]
    }

    // MARK: Helpers

    /// `-o` is an output *template*: `%(field)s` expands, so a literal `%` in
    /// a library path (or a root containing `%(`) would be rewritten. `%%` is
    /// the template's escape for a literal percent (verified with yt-dlp
    /// 2026.12.12: `%%` collapses to `%`).
    static func outputTemplate(forPath path: String) -> String {
        path.replacingOccurrences(of: "%", with: "%%")
    }
}
