import Foundation

// MARK: - Channel Sync Service
//
// Fetches the full video list for a YouTube source channel using yt-dlp's
// --flat-playlist --print mode, which retrieves metadata only (no downloads).
// Returns one entry per video in the channel's /videos feed, validated and
// de-duplicated in listing order.
//
// Class B work (PLAN §4 / scheduler-design §5): may run at any hour so a
// manual "check for new videos" works, but never STARTS while a video is
// being watched (the caller checks, and may pass `shouldLaunch` for the last
// check) and always runs at background priority. The listing lives in
// `ProcessRegistry.maintenance`, so the download gate can stop it when the
// player opens; that surfaces as `ShellError.cancelled`.

struct ChannelSyncEntry: Sendable, Equatable {
    let videoId: String
    let title: String
    let durationSeconds: Double?
}

enum ChannelSyncError: Error, LocalizedError, Equatable {
    case invalidChannelReference

    var errorDescription: String? {
        switch self {
        case .invalidChannelReference:
            return "This channel's YouTube identifier is not valid. Remove the channel and add it again."
        }
    }
}

enum ChannelSyncService {

    /// Ordinary (incremental) listing.
    static let defaultTimeout: TimeInterval = 180
    /// A channel with no videos yet is being listed from scratch: thousands
    /// of entries need longer than 180 s (PS-08).
    static let firstSyncTimeout: TimeInterval = 600

    /// Fetches the video list for a YouTube channel. Throws on any failure
    /// (yt-dlp not found, network error, invalid channel reference) —
    /// callers capture the error message into Channel.lastSyncError so the UI
    /// can show it.
    ///
    /// The listing runs in `ProcessRegistry.maintenance`, so the download gate
    /// can stop it when the player opens. A listing stopped that way throws
    /// `ShellError.cancelled` — never a generic failure, never an empty
    /// result — so the caller can defer the sweep instead of recording a sync
    /// error against the channel.
    ///
    /// - Parameters:
    ///   - limit: cap on entries (`--playlist-end`); nil = the whole channel
    ///     (the previous behaviour).
    ///   - timeout: seconds before the yt-dlp process tree is killed.
    ///   - shouldLaunch: last check before yt-dlp is started (after the binary
    ///     lookup); false throws `ShellError.cancelled` without spawning.
    static func fetchVideoList(
        youtubeChannelId: String,
        limit: Int? = nil,
        timeout: TimeInterval = ChannelSyncService.defaultTimeout,
        shouldLaunch: (@Sendable () -> Bool)? = nil
    ) async throws -> [ChannelSyncEntry] {
        let arguments: [String]
        do {
            arguments = try YtDlpArguments.listChannel(channelRef: youtubeChannelId, limit: limit)
        } catch {
            throw ChannelSyncError.invalidChannelReference
        }
        let ytDlp = await ChannelResolverService.findYtDlp()
        AppLogger.info("ChannelSyncService: fetching video list for \(youtubeChannelId) (timeout \(Int(timeout)) s)")

        // --flat-playlist: metadata only, no actual video downloads.
        // --print: one tab-separated line per entry (built by YtDlpArguments,
        // `--` before the URL).
        let output = try await ShellRunner.run(
            ytDlp, args: arguments, timeout: timeout,
            registry: ProcessRegistry.maintenance, background: true, shouldLaunch: shouldLaunch)
        return parse(output: output)
    }

    // MARK: - Pure parsing

    /// `id<TAB>title<TAB>duration` lines → entries. Entries whose id is not a
    /// valid 11-character YouTube id are dropped (SEC-04: an id reaches file
    /// names and process arguments), and repeated ids keep their first
    /// occurrence (PS-18). Order is preserved.
    static func parse(output: String) -> [ChannelSyncEntry] {
        guard !output.isEmpty else { return [] }
        var seen = Set<String>()
        var entries: [ChannelSyncEntry] = []
        // `isNewline` also matches the single Character "\r\n", which
        // `components(separatedBy: "\n")` would not split on.
        for rawLine in output.split(whereSeparator: { $0.isNewline }) {
            let parts = String(rawLine).components(separatedBy: "\t")
            let videoId = parts[0].trimmingCharacters(in: .whitespaces)
            guard OutputNaming.isValidYouTubeId(videoId), seen.insert(videoId).inserted else { continue }

            let rawTitle = parts.count >= 2 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            let title = (rawTitle.isEmpty || rawTitle == "NA") ? "Video \(videoId)" : rawTitle.htmlEntityDecoded

            var duration: Double?
            if parts.count >= 3, let d = Double(parts[2].trimmingCharacters(in: .whitespaces)), d.isFinite, d >= 0 {
                duration = d
            }
            entries.append(ChannelSyncEntry(videoId: videoId, title: title, durationSeconds: duration))
        }
        return entries
    }
}

// MARK: - Sync planner (pure)
//
// Decides which listed entries become new library videos. No I/O, no state:
// everything it needs is passed in, so the rules are unit-tested.
//
//  1. an id appearing twice in one listing is added once;
//  2. ids that are not valid YouTube ids are never added;
//  3. ids already in the channel are not added again;
//  4. ids the admin deleted (channel_exclusions) are not brought back (D10);
//  5. live / upcoming / premiere / private placeholders are skipped: they
//     have no duration yet and would fail every night (PS-18). They are not
//     remembered, so a stream that becomes a normal video is picked up by a
//     later sync.

struct SyncPlan: Sendable {
    var newVideos: [Video] = []
    var skippedInvalid = 0
    var skippedDuplicate = 0
    var skippedExisting = 0
    var skippedExcluded = 0
    var skippedLive = 0

    var summary: String {
        "\(newVideos.count) new, \(skippedExisting) existing, \(skippedExcluded) excluded, "
        + "\(skippedLive) live/upcoming, \(skippedDuplicate) duplicate, \(skippedInvalid) invalid"
    }
}

enum SyncPlanner {

    /// Words that, together with a missing duration, mark an entry as a live
    /// stream, a premiere/upcoming broadcast or a placeholder row.
    private static let liveWords: Set<String> = [
        "live", "premiere", "premieres", "upcoming", "scheduled", "waiting",
    ]
    private static let placeholderTitles: Set<String> = [
        "[private video]", "[deleted video]", "[unavailable video]", "[unavailable]",
    ]

    /// True for an entry that has no duration (yt-dlp prints `NA`) AND whose
    /// title says it is live / upcoming / a placeholder. A normal-looking
    /// title without a duration is kept: skipping it would silently drop
    /// real uploads if yt-dlp ever stopped printing durations.
    static func isLiveOrUpcoming(title: String, durationSeconds: Double?) -> Bool {
        guard durationSeconds == nil else { return false }
        let lower = title.lowercased()
        if placeholderTitles.contains(lower.trimmingCharacters(in: .whitespaces)) { return true }
        if lower.contains("🔴") { return true }
        let words = lower
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        return words.contains { liveWords.contains($0) }
    }

    /// - Parameters:
    ///   - existingYoutubeIds: ids of every video already in the channel.
    ///   - isExcluded: tombstone lookup for this channel.
    ///   - startingSortOrder: `max(existing sortOrder) + 1`; new videos get a
    ///     running counter from it (bounded: one pass, no re-scan per entry).
    static func plan(
        entries: [ChannelSyncEntry],
        channelId: UUID,
        existingYoutubeIds: Set<String>,
        isExcluded: (String) -> Bool,
        startingSortOrder: Int
    ) -> SyncPlan {
        var plan = SyncPlan()
        var listed = Set<String>()
        var sortOrder = startingSortOrder
        plan.newVideos.reserveCapacity(entries.count)

        for entry in entries {
            guard OutputNaming.isValidYouTubeId(entry.videoId) else { plan.skippedInvalid += 1; continue }
            if !listed.insert(entry.videoId).inserted { plan.skippedDuplicate += 1; continue }
            if existingYoutubeIds.contains(entry.videoId) { plan.skippedExisting += 1; continue }
            if isExcluded(entry.videoId) { plan.skippedExcluded += 1; continue }
            if isLiveOrUpcoming(title: entry.title, durationSeconds: entry.durationSeconds) {
                plan.skippedLive += 1
                continue
            }
            plan.newVideos.append(Video(
                channelId: channelId,
                youtubeVideoId: entry.videoId,
                title: entry.title,
                durationSeconds: entry.durationSeconds ?? 0,
                downloadState: .queued,
                sortOrder: sortOrder
            ))
            sortOrder += 1
        }
        return plan
    }
}
