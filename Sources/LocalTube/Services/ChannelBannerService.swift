import Foundation

// MARK: - Channel Banner Service
//
// Fetches a YouTube channel's banner/header art using yt-dlp and downloads
// it to disk.  Only runs for Type A (source) channels that have a YouTube
// channel ID.

enum ChannelBannerService {

    /// Fetches the channel banner URL via yt-dlp --dump-single-json and
    /// downloads it to `<rootFolder>/<sanitizedFolderName>/banner.jpg`.
    /// Returns the local file path on success, nil on any failure (including
    /// "stopped because someone started watching": the caller retries with the
    /// next sync, the channel still has no banner). Use `fetchBanner` to tell
    /// those two apart.
    static func fetchAndDownload(
        youtubeChannelId: String,
        sanitizedFolderName: String,
        rootFolder: String,
        shouldLaunch: (@Sendable () -> Bool)? = nil
    ) async -> String? {
        do {
            return try await fetchBanner(
                youtubeChannelId: youtubeChannelId,
                sanitizedFolderName: sanitizedFolderName,
                rootFolder: rootFolder,
                shouldLaunch: shouldLaunch)
        } catch {
            return nil
        }
    }

    /// Same work as `fetchAndDownload`, but a helper that was stopped on purpose
    /// (`ProcessRegistry.maintenance.terminateAll()` when the player opens, or
    /// `shouldLaunch` saying no) throws `ShellError.cancelled` instead of
    /// returning nil. Every other failure still returns nil.
    ///
    /// The yt-dlp run is a class-B helper in `ProcessRegistry.maintenance`.
    /// `shouldLaunch` is asked twice: right before yt-dlp starts and again
    /// before the image is fetched, so nothing new starts once playback has.
    static func fetchBanner(
        youtubeChannelId: String,
        sanitizedFolderName: String,
        rootFolder: String,
        shouldLaunch: (@Sendable () -> Bool)? = nil
    ) async throws -> String? {
        guard LibraryPaths.isSafeComponent(sanitizedFolderName) else { return nil }
        let destDir = (rootFolder as NSString).appendingPathComponent(sanitizedFolderName)
        let destPath = (destDir as NSString).appendingPathComponent("banner.jpg")

        // Already cached — skip re-download. A zero-byte leftover from an
        // interrupted earlier attempt is not a banner (it used to be returned
        // forever).
        if let size = (try? FileManager.default.attributesOfItem(atPath: destPath))?[.size] as? NSNumber,
           size.int64Value > 0 {
            return destPath
        }

        // --playlist-items 1 fetches just one video entry but still includes
        // all channel-level thumbnail metadata (banner, avatar, etc.) in the
        // top-level JSON object. The builder validates the reference and adds
        // `--` before the URL.
        guard let arguments = try? YtDlpArguments.banner(channelRef: youtubeChannelId) else { return nil }
        let ytDlp = await ChannelResolverService.findYtDlp()
        let json: String?
        do {
            json = try await ShellRunner.run(
                ytDlp, args: arguments,
                registry: ProcessRegistry.maintenance, background: true, shouldLaunch: shouldLaunch)
        } catch ShellError.cancelled {
            throw ShellError.cancelled
        } catch {
            json = nil
        }
        guard let json, !json.isEmpty,
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        // Extract the best banner URL from the thumbnails array.
        // YouTube channel banners have very wide aspect ratios (≥ 4:1) or
        // IDs/preferences containing "banner" or "header".
        guard let bannerURL = extractBannerURL(from: obj) else { return nil }

        // Download to disk
        // https only: the URL comes out of yt-dlp's JSON, so nothing else
        // (file:, ftp:, http:) is ever fetched.
        guard let url = URL(string: bannerURL), url.scheme?.lowercased() == "https" else { return nil }
        // Nothing new may start once someone is watching: ask again before the
        // image request (the yt-dlp run above can take a while).
        if let shouldLaunch, !shouldLaunch() { throw ShellError.cancelled }
        do {
            try FileManager.default.createDirectory(
                atPath: destDir,
                withIntermediateDirectories: true
            )
            let (tmpURL, _) = try await URLSession.shared.download(from: url)
            // Move to final destination (overwrite if present from a prior partial download)
            if FileManager.default.fileExists(atPath: destPath) {
                try FileManager.default.removeItem(atPath: destPath)
            }
            try FileManager.default.moveItem(at: tmpURL, to: URL(fileURLWithPath: destPath))
            return destPath
        } catch {
            AppLogger.error("ChannelBannerService: download failed for \(bannerURL) — \(error)")
            return nil
        }
    }

    // MARK: - Private

    private static func extractBannerURL(from obj: [String: Any]) -> String? {
        guard let thumbnails = obj["thumbnails"] as? [[String: Any]] else { return nil }

        // Score each thumbnail — prefer banner-shaped wide images.
        // Priority order:
        //   1. ID or preference key contains "banner" or "header" (highest)
        //   2. width/height ratio ≥ 4 (wide banner shape)
        //   3. Largest total resolution as tiebreaker

        var best: (url: String, score: Int, area: Int)?

        for thumb in thumbnails {
            guard let urlStr = thumb["url"] as? String, !urlStr.isEmpty else { continue }
            let id = (thumb["id"] as? String ?? "").lowercased()
            let pref = thumb["preference"] as? Int ?? 0
            let width = thumb["width"] as? Int ?? 0
            let height = thumb["height"] as? Int ?? 1
            let area = width * height

            var score = 0
            if id.contains("banner") || id.contains("header") { score += 100 }
            if pref < -1 { score += 50 } // yt-dlp uses negative preferences for non-avatar art
            let ratio = height > 0 ? Double(width) / Double(height) : 0
            if ratio >= 4.0 { score += 80 }
            else if ratio >= 2.0 { score += 30 }

            if best == nil || score > best!.score || (score == best!.score && area > best!.area) {
                best = (urlStr, score, area)
            }
        }

        // Only accept something that looks genuinely banner-shaped (score > 0)
        // to avoid accidentally using the avatar as a banner.
        guard let result = best, result.score > 0 else { return nil }
        return result.url
    }
}
