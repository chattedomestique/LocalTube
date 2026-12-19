import Foundation

// MARK: - Download State
enum DownloadState: String, Codable, Sendable, Equatable {
    case queued
    case downloading
    case ready
    case error
}

// MARK: - Video
struct Video: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let channelId: UUID
    let youtubeVideoId: String
    var title: String
    var localFilePath: String
    var thumbnailPath: String
    var downloadedAt: Date
    var durationSeconds: Double
    var resumePositionSeconds: Double
    var downloadState: DownloadState
    var downloadProgress: Double   // 0.0 – 1.0, used when state == .downloading
    var downloadError: String?     // set when state == .error
    var sortOrder: Int
    /// Incremented each time the thumbnail file is replaced on disk.
    /// Used as a cache-buster in the `localtube-thumb://` URL so WKWebView
    /// re-fetches the image instead of serving the stale cached bytes.
    var thumbnailVersion: Int

    // Retry bookkeeping (migration 10). Defaults mean "never failed / eligible".
    /// Failed attempts since the last success; drives the backoff schedule.
    var attemptCount: Int
    var lastAttemptAt: Date?
    /// When an automatic retry becomes eligible; nil on an `.error` row with
    /// a `downloadErrorKind` means "parked" (manual retry only).
    var nextAttemptAt: Date?
    /// Raw value of `DownloadFailureKind`; nil on legacy error rows.
    var downloadErrorKind: String?

    // MARK: - Computed

    // M2 fix: Removed FileManager.fileExists check to avoid TOCTOU race
    // and repeated filesystem I/O on every render tick. AVPlayerItem errors
    // are handled at playback time in PlayerOverlayController.
    var isPlayable: Bool {
        downloadState == .ready && !localFilePath.isEmpty
    }

    var formattedDuration: String {
        DurationFormatter.format(seconds: durationSeconds)
    }

    // MARK: - Init

    init(
        id: UUID = UUID(),
        channelId: UUID,
        youtubeVideoId: String,
        title: String,
        localFilePath: String = "",
        thumbnailPath: String = "",
        downloadedAt: Date = Date(),
        durationSeconds: Double = 0,
        resumePositionSeconds: Double = 0,
        downloadState: DownloadState = .queued,
        downloadProgress: Double = 0,
        downloadError: String? = nil,
        sortOrder: Int = 0,
        thumbnailVersion: Int = 0,
        attemptCount: Int = 0,
        lastAttemptAt: Date? = nil,
        nextAttemptAt: Date? = nil,
        downloadErrorKind: String? = nil
    ) {
        self.id = id
        self.channelId = channelId
        self.youtubeVideoId = youtubeVideoId
        self.title = title
        self.localFilePath = localFilePath
        self.thumbnailPath = thumbnailPath
        self.downloadedAt = downloadedAt
        self.durationSeconds = durationSeconds
        self.resumePositionSeconds = resumePositionSeconds
        self.downloadState = downloadState
        self.downloadProgress = downloadProgress
        self.downloadError = downloadError
        self.sortOrder = sortOrder
        self.thumbnailVersion = thumbnailVersion
        self.attemptCount = attemptCount
        self.lastAttemptAt = lastAttemptAt
        self.nextAttemptAt = nextAttemptAt
        self.downloadErrorKind = downloadErrorKind
    }

    // MARK: - Codable
    //
    // Hand-written decoding so blobs encoded before the retry fields existed
    // (and any future additive field) keep decoding: the synthesized
    // initializer would throw keyNotFound for a missing non-optional key.

    enum CodingKeys: String, CodingKey {
        case id, channelId, youtubeVideoId, title, localFilePath, thumbnailPath
        case downloadedAt, durationSeconds, resumePositionSeconds, downloadState
        case downloadProgress, downloadError, sortOrder, thumbnailVersion
        case attemptCount, lastAttemptAt, nextAttemptAt, downloadErrorKind
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        channelId = try c.decode(UUID.self, forKey: .channelId)
        youtubeVideoId = try c.decode(String.self, forKey: .youtubeVideoId)
        title = try c.decode(String.self, forKey: .title)
        localFilePath = try c.decode(String.self, forKey: .localFilePath)
        thumbnailPath = try c.decode(String.self, forKey: .thumbnailPath)
        downloadedAt = try c.decode(Date.self, forKey: .downloadedAt)
        durationSeconds = try c.decode(Double.self, forKey: .durationSeconds)
        resumePositionSeconds = try c.decode(Double.self, forKey: .resumePositionSeconds)
        downloadState = try c.decode(DownloadState.self, forKey: .downloadState)
        downloadProgress = try c.decode(Double.self, forKey: .downloadProgress)
        downloadError = try c.decodeIfPresent(String.self, forKey: .downloadError)
        sortOrder = try c.decode(Int.self, forKey: .sortOrder)
        thumbnailVersion = try c.decode(Int.self, forKey: .thumbnailVersion)
        attemptCount = try c.decodeIfPresent(Int.self, forKey: .attemptCount) ?? 0
        lastAttemptAt = try c.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        nextAttemptAt = try c.decodeIfPresent(Date.self, forKey: .nextAttemptAt)
        downloadErrorKind = try c.decodeIfPresent(String.self, forKey: .downloadErrorKind)
    }
}

// MARK: - Duration Formatter (used by Video.formattedDuration)
// Full implementation lives in Utilities/DurationFormatter.swift
// Forward declaration used here to avoid circular dependencies.
enum DurationFormatter {
    static func format(seconds: Double) -> String {
        guard seconds > 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}
