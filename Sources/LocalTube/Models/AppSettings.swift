import Foundation

// MARK: - Download Quality
//
// Maps the Settings "Download Quality" picker to a yt-dlp format selector.
// H.264 (avc1) + AAC (m4a) is preferred everywhere because AVPlayer decodes
// it in hardware on every supported Mac; AV1/VP9 can stall on first frame and
// Opus in an mp4 can play silent. So: the first branches ask for exactly that,
// the middle branches keep AV1/VP9 out while ANY other codec exists (and fall
// back to H.264 even above the height cap before they would pick AV1/VP9), and
// the last two branches are unconstrained, so for every codec pair YouTube
// actually serves a download does not fail for format reasons (a codec pair
// mp4 cannot hold, such as VP8 + Vorbis, would still fail the remux). The
// validator does not judge codecs (a false reject loses a video); the
// selector is the whole policy (CG-5).
enum DownloadQuality: String, CaseIterable, Codable, Sendable {
    case best
    case p1080 = "1080p"
    case p720  = "720p"
    case p480  = "480p"
    case p360  = "360p"
    case audio

    /// The `-f` selector passed to yt-dlp. "Best" is capped at 1080p too: a
    /// family TV gains nothing from 4K and AV1/VP9 are what lags.
    var ytDlpFormat: String {
        switch self {
        case .best, .p1080: return Self.preferH264(maxHeight: 1080)
        case .p720:  return Self.preferH264(maxHeight: 720)
        case .p480:  return Self.preferH264(maxHeight: 480)
        case .p360:  return Self.preferH264(maxHeight: 360)
        case .audio:
            // Audio-only is still muxed into an .mp4 container (AAC in mp4)
            // so the player + thumbnail pipeline stay unchanged. The last
            // branch takes a muxed-only video (no separate audio stream) too:
            // it remuxes to a valid .mp4 and the audio-mode validator does
            // not require the absence of a video stream (FS-1).
            return "bestaudio[ext=m4a]/bestaudio/best"
        }
    }

    /// yt-dlp matches `vcodec` by substring: AV1 is "av01.…", VP9 is "vp09.…"
    /// (or the older "vp9"), so both spellings are excluded.
    private static let notAV1OrVP9 = "[vcodec!*=av01][vcodec!*=vp09][vcodec!*=vp9]"
    private static let aac = "[acodec^=mp4a]"

    /// Branches, best first (each is tried only when the ones before it find
    /// no format):
    ///  1. H.264 up to the cap, with AAC audio, then with any audio
    ///  2. anything but AV1/VP9 up to the cap (video + AAC, then muxed)
    ///  3. H.264 above the cap (AAC first) rather than AV1/VP9
    ///  4. AV1/VP9 within the cap, muxed within the cap
    ///  5. ANYTHING: the unconstrained tail
    private static func preferH264(maxHeight h: Int) -> String {
        let cap = "[height<=\(h)]"
        return [
            "bestvideo[vcodec^=avc1]\(cap)+bestaudio\(aac)",
            "bestvideo[vcodec^=avc1]\(cap)+bestaudio",
            "bestvideo\(notAV1OrVP9)\(cap)+bestaudio\(aac)",
            "best\(notAV1OrVP9)\(cap)",
            "bestvideo[vcodec^=avc1]+bestaudio\(aac)",
            "bestvideo[vcodec^=avc1]+bestaudio",
            "bestvideo\(cap)+bestaudio\(aac)",
            "bestvideo\(cap)+bestaudio",
            "best\(cap)",
            "bestvideo+bestaudio",
            "best",
        ].joined(separator: "/")
    }
}

// MARK: - App Settings
//
// Persisted as JSON in UserDefaults (see SettingsService). Decoding is
// deliberately tolerant: every field falls back to its default when the
// key is missing or malformed. Before this, adding *any* new property
// made `JSONDecoder` fail on older saved blobs, which reset settings to
// `AppSettings()` — i.e. `downloadFolderPath == nil` — and dropped users
// straight back into onboarding with an orphaned library. Older builds
// reading newer blobs simply ignore unknown keys, so rollback is safe.

struct AppSettings: Codable, Sendable {
    var downloadFolderPath: String?
    var editorAutoLockMinutes: Int
    var checkDepsOnLaunch: Bool
    /// yt-dlp quality preset for new downloads.
    var downloadQuality: DownloadQuality
    /// Every root folder the library has ever lived in (current one
    /// included). Used to (a) let the thumbnail scheme handler serve
    /// images from a previous root after a "keep files where they are"
    /// switch, and (b) heal stale absolute paths when the folder moves.
    var knownLibraryRoots: [String]

    // MARK: Download schedule (PLAN_2026-12 §3.4)
    /// When false the gate is open at any hour (it is still closed while watching).
    var downloadScheduleEnabled: Bool
    /// Window start / end as minutes after local midnight. The pair is always
    /// valid (both in 0..<1440 and different); anything else resets BOTH.
    var downloadWindowStartMinute: Int
    var downloadWindowEndMinute: Int
    /// Hold a power assertion while videos are waiting so the Mac does not
    /// idle-sleep through the window.
    var keepAwakeWhileQueued: Bool
    /// Downloads pause below this much free space (1...500 GB).
    var minFreeDiskGB: Int

    static let defaultWindowStartMinute = 23 * 60
    static let defaultWindowEndMinute = 4 * 60
    static let defaultMinFreeDiskGB = 5
    static let minFreeDiskGBRange = 1...500

    init(
        downloadFolderPath: String? = nil,
        editorAutoLockMinutes: Int = 10,
        checkDepsOnLaunch: Bool = true,
        downloadQuality: DownloadQuality = .best,
        knownLibraryRoots: [String] = [],
        downloadScheduleEnabled: Bool = true,
        downloadWindowStartMinute: Int = AppSettings.defaultWindowStartMinute,
        downloadWindowEndMinute: Int = AppSettings.defaultWindowEndMinute,
        keepAwakeWhileQueued: Bool = true,
        minFreeDiskGB: Int = AppSettings.defaultMinFreeDiskGB
    ) {
        self.downloadFolderPath = downloadFolderPath
        self.editorAutoLockMinutes = editorAutoLockMinutes
        self.checkDepsOnLaunch = checkDepsOnLaunch
        self.downloadQuality = downloadQuality
        self.knownLibraryRoots = knownLibraryRoots
        self.downloadScheduleEnabled = downloadScheduleEnabled
        (self.downloadWindowStartMinute, self.downloadWindowEndMinute) =
            Self.sanitizedWindow(start: downloadWindowStartMinute, end: downloadWindowEndMinute)
        self.keepAwakeWhileQueued = keepAwakeWhileQueued
        self.minFreeDiskGB = Self.clampedMinFreeDiskGB(minFreeDiskGB)
    }

    private enum CodingKeys: String, CodingKey {
        case downloadFolderPath
        case editorAutoLockMinutes
        case checkDepsOnLaunch
        case downloadQuality
        case knownLibraryRoots
        case downloadScheduleEnabled
        case downloadWindowStartMinute
        case downloadWindowEndMinute
        case keepAwakeWhileQueued
        case minFreeDiskGB
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        downloadFolderPath    = try? c.decodeIfPresent(String.self, forKey: .downloadFolderPath)
        editorAutoLockMinutes = (try? c.decodeIfPresent(Int.self, forKey: .editorAutoLockMinutes)) ?? 10
        checkDepsOnLaunch     = (try? c.decodeIfPresent(Bool.self, forKey: .checkDepsOnLaunch)) ?? true
        let qualityRaw        = (try? c.decodeIfPresent(String.self, forKey: .downloadQuality)) ?? nil
        downloadQuality       = qualityRaw.flatMap(DownloadQuality.init(rawValue:)) ?? .best
        knownLibraryRoots     = (try? c.decodeIfPresent([String].self, forKey: .knownLibraryRoots)) ?? []
        downloadScheduleEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .downloadScheduleEnabled)) ?? true
        let startRaw          = (try? c.decodeIfPresent(Int.self, forKey: .downloadWindowStartMinute)) ?? Self.defaultWindowStartMinute
        let endRaw            = (try? c.decodeIfPresent(Int.self, forKey: .downloadWindowEndMinute)) ?? Self.defaultWindowEndMinute
        (downloadWindowStartMinute, downloadWindowEndMinute) = Self.sanitizedWindow(start: startRaw, end: endRaw)
        keepAwakeWhileQueued  = (try? c.decodeIfPresent(Bool.self, forKey: .keepAwakeWhileQueued)) ?? true
        minFreeDiskGB         = Self.clampedMinFreeDiskGB(
            (try? c.decodeIfPresent(Int.self, forKey: .minFreeDiskGB)) ?? Self.defaultMinFreeDiskGB)
        // The current root is always a known root.
        if let root = downloadFolderPath, !root.isEmpty, !knownLibraryRoots.contains(root) {
            knownLibraryRoots.append(root)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(downloadFolderPath, forKey: .downloadFolderPath)
        try c.encode(editorAutoLockMinutes, forKey: .editorAutoLockMinutes)
        try c.encode(checkDepsOnLaunch, forKey: .checkDepsOnLaunch)
        try c.encode(downloadQuality.rawValue, forKey: .downloadQuality)
        try c.encode(knownLibraryRoots, forKey: .knownLibraryRoots)
        try c.encode(downloadScheduleEnabled, forKey: .downloadScheduleEnabled)
        try c.encode(downloadWindowStartMinute, forKey: .downloadWindowStartMinute)
        try c.encode(downloadWindowEndMinute, forKey: .downloadWindowEndMinute)
        try c.encode(keepAwakeWhileQueued, forKey: .keepAwakeWhileQueued)
        try c.encode(minFreeDiskGB, forKey: .minFreeDiskGB)
    }

    // MARK: - Download schedule helpers

    /// An invalid pair (out of range, or start == end) resets BOTH minutes so
    /// the window is never half-edited into something the parent did not pick.
    private static func sanitizedWindow(start: Int, end: Int) -> (Int, Int) {
        DownloadWindow(startMinute: start, endMinute: end) == nil
            ? (defaultWindowStartMinute, defaultWindowEndMinute)
            : (start, end)
    }

    private static func clampedMinFreeDiskGB(_ gb: Int) -> Int {
        min(max(gb, minFreeDiskGBRange.lowerBound), minFreeDiskGBRange.upperBound)
    }

    /// The validated schedule (falls back to the default window if the
    /// stored minutes were mutated into an invalid pair after init).
    var downloadSchedule: DownloadSchedule {
        DownloadSchedule(
            enabled: downloadScheduleEnabled,
            window: DownloadWindow(startMinute: downloadWindowStartMinute,
                                   endMinute: downloadWindowEndMinute) ?? .default)
    }

    /// Free-space floor in bytes for the gate's low-disk hold.
    var minFreeBytes: Int64 {
        Int64(Self.clampedMinFreeDiskGB(minFreeDiskGB)) * 1_073_741_824
    }

    /// The five schedule keys exactly as the WebUI `AppSettings` type expects them.
    var downloadScheduleBridgeFields: [String: Any] {
        [
            "downloadScheduleEnabled": downloadScheduleEnabled,
            "downloadWindowStartMinute": downloadWindowStartMinute,
            "downloadWindowEndMinute": downloadWindowEndMinute,
            "keepAwakeWhileQueued": keepAwakeWhileQueued,
            "minFreeDiskGB": minFreeDiskGB,
        ]
    }

    /// Records `root` as a library location (current or historical).
    mutating func rememberLibraryRoot(_ root: String) {
        let normalized = LibraryPaths.normalize(root)
        guard !normalized.isEmpty else { return }
        if !knownLibraryRoots.contains(normalized) {
            knownLibraryRoots.append(normalized)
        }
    }
}
