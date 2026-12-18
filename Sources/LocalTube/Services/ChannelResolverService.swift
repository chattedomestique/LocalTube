import Foundation

// MARK: - Resolved Channel Info

struct ResolvedChannel: Sendable {
    let channelId: String
    let displayName: String
}

// MARK: - Channel Resolver

enum ChannelResolverService {
    private static let cap = 200

    // MARK: - URL guard + argument builders (SEC-05)
    //
    // The three functions below take a caller-supplied string as yt-dlp's
    // final operand. It must be an https youtube URL and every argv gets `--`
    // before it, so nothing the caller typed can be parsed as an option
    // (`--exec`, `--proxy`, ...). `--ignore-config` is NOT passed: the owner's
    // own yt-dlp config (cookies, proxy) must keep working, as it did in 1.0.37.

    private static let youtubeHosts: Set<String> = [
        "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be",
    ]

    /// True for `https://<youtube host>/...` and nothing else.
    static func isYouTubeHTTPSURL(_ string: String) -> Bool {
        guard string == string.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: string),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return false }
        return youtubeHosts.contains(host)
    }

    static func resolveArguments(youtubeURL: String) throws -> [String] {
        guard isYouTubeHTTPSURL(youtubeURL) else { throw ChannelResolverError.invalidURL }
        return [
            "--dump-single-json",
            "--flat-playlist",
            "--playlist-items", "1",
            "--no-warnings",
            "--socket-timeout", "30",
            "--",
            youtubeURL,
        ]
    }

    static func videoURLsArguments(channelURL: String, cap: Int) throws -> [String] {
        guard isYouTubeHTTPSURL(channelURL) else { throw ChannelResolverError.invalidURL }
        return [
            "--flat-playlist",
            "--print", "url",
            "--no-warnings",
            "--socket-timeout", "30",
            "--playlist-end", "\(cap)",
            "--",
            channelURL,
        ]
    }

    static func channelIdArguments(videoURL: String) throws -> [String] {
        guard isYouTubeHTTPSURL(videoURL) else { throw ChannelResolverError.invalidURL }
        return [
            "--print", "channel_id",
            "--no-warnings",
            "--skip-download",
            "--socket-timeout", "30",
            "--",
            videoURL,
        ]
    }

    /// Resolves a YouTube channel URL to its channel ID and display name.
    /// Like every class-B helper it runs in `ProcessRegistry.maintenance`; one
    /// stopped by the download gate throws `ShellError.cancelled`.
    static func resolve(youtubeURL: String) async throws -> ResolvedChannel {
        let arguments = try resolveArguments(youtubeURL: youtubeURL)
        let ytDlp = await findYtDlp()
        let json = try await ShellRunner.run(ytDlp, args: arguments, registry: ProcessRegistry.maintenance, background: true)
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw ChannelResolverError.parseError("Could not parse yt-dlp response")
        }

        let channelId = (obj["channel_id"] as? String)
            ?? (obj["id"] as? String)
            ?? ""
        let rawName = (obj["uploader"] as? String)
            ?? (obj["channel"] as? String)
            ?? (obj["title"] as? String)
            ?? "Unknown Channel"
        // Decode residual HTML entities that yt-dlp can leave in channel names
        let displayName = rawName.htmlEntityDecoded

        guard !channelId.isEmpty else {
            throw ChannelResolverError.notAChannel
        }
        return ResolvedChannel(channelId: channelId, displayName: displayName)
    }

    /// Fetches all public video URLs from a channel (up to 200).
    /// Returns (videoURLs, process) — caller can cancel the process. The run
    /// is a class-B helper in `ProcessRegistry.maintenance`; when the download
    /// gate stops it, the completion receives `.failure(ShellError.cancelled)`.
    /// `ytDlpPath` must be a resolved binary path (use `findYtDlp()` to obtain).
    /// Resolving inside this function would force the API async, which would
    /// in turn force every Editor view to wrap calls in Task — the caller is
    /// already in an async context, so it can pre-resolve.
    @discardableResult
    static func fetchVideoURLs(
        ytDlpPath: String,
        channelURL: String,
        onProgress: @escaping @Sendable (Int) -> Void,
        onCompletion: @escaping @Sendable (Result<[String], Error>) -> Void
    ) -> Process {
        // Use a lock-protected collector to safely accumulate URLs from the
        // streaming callback (which runs on a background thread).
        let collector = URLCollector()

        guard let arguments = try? videoURLsArguments(channelURL: channelURL, cap: cap) else {
            // Not a youtube https URL: fail without ever handing it to
            // yt-dlp. A trivial real process keeps the return type honest
            // (callers may `terminate()` the Process they get back).
            return ShellRunner.stream("/usr/bin/true", args: [], onLine: { _ in }) { _ in
                onCompletion(.failure(ChannelResolverError.invalidURL))
            }
        }

        // The Process only exists once `stream` returns, but the completion
        // closure needs it to tell "stopped by the gate" from "yt-dlp failed".
        let launched = ProcessBox()
        let process = ShellRunner.stream(
            ytDlpPath, args: arguments, registry: ProcessRegistry.maintenance, background: true
        ) { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.hasPrefix("http") else { return }
            let count = collector.append(trimmed)
            onProgress(count)
        } onCompletion: { exitCode in
            if exitCode == 0 {
                onCompletion(.success(collector.all))
            } else if let process = launched.process,
                      ProcessRegistry.maintenance.consumeTerminationFlag(for: process) {
                onCompletion(.failure(ShellError.cancelled))
            } else {
                onCompletion(.failure(ChannelResolverError.fetchFailed(exitCode)))
            }
        }
        launched.process = process
        return process
    }

    /// Extracts the YouTube channel ID from a video URL.
    static func extractChannelId(fromVideoURL url: String) async throws -> String {
        let arguments = try channelIdArguments(videoURL: url)
        let ytDlp = await findYtDlp()
        return try await ShellRunner.run(ytDlp, args: arguments, registry: ProcessRegistry.maintenance, background: true)
    }

    // MARK: - Private

    static func findYtDlp() async -> String {
        await ShellRunner.resolveBinary("yt-dlp", fallbacks: [
            "/opt/homebrew/bin/yt-dlp",
            "/usr/local/bin/yt-dlp",
        ])
    }
}

// MARK: - Thread-safe URL collector

/// Hands the launched `Process` to the completion closure created before it.
private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _process: Process?
    var process: Process? {
        get { lock.lock(); defer { lock.unlock() }; return _process }
        set { lock.lock(); _process = newValue; lock.unlock() }
    }
}

/// Collects URL strings from concurrent callbacks using a lock.
private final class URLCollector: @unchecked Sendable {
    private var _urls: [String] = []
    private let lock = NSLock()

    /// Appends a URL and returns the new count.
    @discardableResult
    func append(_ url: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        _urls.append(url)
        return _urls.count
    }

    var all: [String] {
        lock.lock(); defer { lock.unlock() }
        return _urls
    }
}

enum ChannelResolverError: Error, LocalizedError {
    case parseError(String)
    case notAChannel
    case fetchFailed(Int32)
    case wrongChannel
    case invalidURL

    var errorDescription: String? {
        switch self {
        case .parseError(let m): return "Parse error: \(m)"
        case .notAChannel: return "URL doesn't appear to be a YouTube channel"
        case .fetchFailed(let c): return "yt-dlp exited with code \(c)"
        case .wrongChannel: return "This video doesn't belong to the selected channel"
        case .invalidURL: return "Only https://youtube.com links can be used here"
        }
    }
}
