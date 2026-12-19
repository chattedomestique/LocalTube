import Foundation

// MARK: - Post-download media validation
//
// "ready" used to mean "the file exists". Reproduced against real yt-dlp and
// ffprobe (pipeline-files.md F3): a WebM written into an .mp4 name, a header-
// complete truncated mp4, and a 0-byte .mp4 left by a failed remux all passed.
//
// `MediaValidator` is a pure verdict over ffprobe's JSON (PLAN D8). It is
// deliberately lenient: a false reject loses a video the family wanted, so
// there is no tail-decode pass and no tight duration tolerance, and a valid
// 1-second clip is a video (LM-7). The engine runs ffprobe (see
// `ffprobeArguments(for:)`) and feeds the output in. When ffprobe is not
// installed, crashes, or hangs, the engine falls back to `structuralVerdict`:
// size and container header only (SC-8/UP-2, ENG-2), exactly as lenient as
// 1.0.37 was. Only ffprobe's clear "this file is bad" answer rejects a file.

/// What the file is expected to contain.
enum ValidationMode: Sendable, Equatable {
    /// A playable video (video stream required).
    case video
    /// Audio-only quality preset: still an mp4 container, no video stream.
    case audio

    init(quality: DownloadQuality) {
        self = quality == .audio ? .audio : .video
    }
}

/// The slice of ffprobe output the validator needs.
struct MediaProbe: Sendable, Equatable {
    struct Stream: Sendable, Equatable {
        var codecType: String?
        var codecName: String?
    }

    /// ffprobe `format.format_name`, e.g. "mov,mp4,m4a,3gp,3g2,mj2" or
    /// "matroska,webm".
    var formatName: String
    /// `format.duration` in seconds; nil when ffprobe reports "N/A"/absent.
    var duration: Double?
    /// `format.size` in bytes; nil when absent (then the size rule is skipped
    /// and the caller should have checked the file size itself).
    var sizeBytes: Int64?
    var streams: [Stream]

    init(formatName: String, duration: Double?, sizeBytes: Int64?, streams: [Stream]) {
        self.formatName = formatName
        self.duration = duration
        self.sizeBytes = sizeBytes
        self.streams = streams
    }

    var hasVideoStream: Bool { streams.contains { $0.codecType == "video" } }
    var hasAudioStream: Bool { streams.contains { $0.codecType == "audio" } }
}

enum MediaProbeError: Error, Equatable, Sendable {
    case invalidJSON
    case missingFormat
}

extension MediaProbe {
    /// Parses the output of
    /// `ffprobe -v error -print_format json -show_entries format=format_name,duration,size:stream=codec_type,codec_name <file>`.
    /// ffprobe prints numbers as JSON strings ("3.000000"); both forms are
    /// accepted. A file ffprobe cannot read produces no JSON at all (non-zero
    /// exit), which the caller maps to `Verdict.rejected(.unreadable)`.
    static func parse(ffprobeJSON: Data) throws -> MediaProbe {
        guard let root = (try? JSONSerialization.jsonObject(with: ffprobeJSON)) as? [String: Any] else {
            throw MediaProbeError.invalidJSON
        }
        guard let format = root["format"] as? [String: Any],
              let formatName = format["format_name"] as? String else {
            throw MediaProbeError.missingFormat
        }
        func number(_ any: Any?) -> Double? {
            switch any {
            case let s as String: return Double(s.trimmingCharacters(in: .whitespaces))
            case let n as NSNumber: return n.doubleValue
            default: return nil
            }
        }
        let duration = number(format["duration"])
        let size = number(format["size"]).flatMap { $0.isFinite && $0 >= 0 ? Int64($0) : nil }
        let streams: [Stream] = (root["streams"] as? [[String: Any]] ?? []).map {
            Stream(codecType: $0["codec_type"] as? String, codecName: $0["codec_name"] as? String)
        }
        return MediaProbe(formatName: formatName, duration: duration, sizeBytes: size, streams: streams)
    }
}

enum MediaValidator {

    /// A file this big needs no further size plausibility check.
    static let minimumBytes: Int64 = 64 * 1024
    /// Below this nothing can be a media file (an ftyp box plus a moov box
    /// alone is bigger). The only size rule for a file ffprobe cannot judge.
    static let absoluteMinimumBytes: Int64 = 1024
    /// A file between `absoluteMinimumBytes` and `minimumBytes` is a real
    /// (just very short) video when it holds at least this many bytes per
    /// second of its own duration: ~32 kbit/s, below the lightest audio
    /// stream YouTube serves. Probed real clips: 1.2 s 360p = 33 KB/s, 2 s
    /// 180p = 8.5 KB/s, 3 s audio-only = 16 KB/s.
    static let minimumBytesPerSecond: Double = 4_000
    /// Anything shorter than this is a stub, not a video.
    static let minimumDuration: Double = 0.5
    /// A download shorter than this fraction of the expected duration is
    /// treated as truncated (when the expected duration is known).
    static let minimumDurationRatio: Double = 0.5

    enum RejectReason: Sendable, Equatable {
        case tooSmall(bytes: Int64)
        case wrongContainer(name: String)
        case noVideoStream
        case invalidDuration
        case tooShort(actual: Double, expected: Double)
        case unreadable(detail: String)

        /// Admin-facing text for `download_error` / the log.
        var message: String {
            switch self {
            case .tooSmall(let bytes):
                return "file is only \(bytes) bytes"
            case .wrongContainer(let name):
                return "unexpected container \"\(name)\" (not mp4)"
            case .noVideoStream:
                return "no video stream"
            case .invalidDuration:
                return "missing or implausible duration"
            case .tooShort(let actual, let expected):
                return "only \(Int(actual)) s of an expected \(Int(expected)) s"
            case .unreadable(let detail):
                return detail.isEmpty ? "file could not be read" : "file could not be read (\(detail))"
            }
        }
    }

    enum Verdict: Sendable, Equatable {
        /// Valid; carries the probed duration (seconds) to persist.
        case ok(duration: Double)
        case rejected(RejectReason)

        var isValid: Bool { if case .ok = self { return true } else { return false } }

        /// "Downloaded file failed validation: <reason>" for rejected files.
        var failureMessage: String? {
            if case .rejected(let r) = self { return "Downloaded file failed validation: \(r.message)" }
            return nil
        }
    }

    /// The verdict, applying PLAN D8 in this order: size, container, video
    /// stream, duration, then (small files only) size against duration.
    static func evaluate(probe: MediaProbe, expectedDuration: Double?, mode: ValidationMode) -> Verdict {
        if let size = probe.sizeBytes, size < absoluteMinimumBytes {
            return .rejected(.tooSmall(bytes: size))
        }
        guard isMP4Family(formatName: probe.formatName) else {
            return .rejected(.wrongContainer(name: probe.formatName))
        }
        if mode == .video && !probe.hasVideoStream {
            return .rejected(.noVideoStream)
        }
        guard let duration = probe.duration, duration.isFinite, duration >= minimumDuration else {
            return .rejected(.invalidDuration)
        }
        // A small file is only a truncated stub when it is implausibly small
        // for the length it claims (LM-7: short clips are valid and small).
        if let size = probe.sizeBytes, size < minimumBytes, Double(size) < duration * minimumBytesPerSecond {
            return .rejected(.tooSmall(bytes: size))
        }
        if let expected = expectedDuration, expected.isFinite, expected > 0,
           duration < expected * minimumDurationRatio {
            return .rejected(.tooShort(actual: duration, expected: expected))
        }
        return .ok(duration: duration)
    }

    /// Convenience for the engine: ffprobe's stdout (nil/unparseable when
    /// ffprobe failed) straight to a verdict. An unreadable file is a
    /// rejection, never "duration 0 and ready" as before.
    static func evaluate(ffprobeOutput: Data?, expectedDuration: Double?, mode: ValidationMode) -> Verdict {
        guard let data = ffprobeOutput, !data.isEmpty else {
            return .rejected(.unreadable(detail: "ffprobe produced no output"))
        }
        do {
            let probe = try MediaProbe.parse(ffprobeJSON: data)
            return evaluate(probe: probe, expectedDuration: expectedDuration, mode: mode)
        } catch {
            return .rejected(.unreadable(detail: "ffprobe output was not understood"))
        }
    }

    /// The verdict when ffprobe cannot give an answer (not installed, crashed,
    /// timed out: `ffprobeFailureVerdict` is nil). A file is accepted when it
    /// is non-trivially sized and starts like an MP4 (`ftyp` box at bytes 4-8)
    /// or a WebM/Matroska file (EBML `1A 45 DF A3`).
    /// Nothing can be said about duration, so the expected one (or 0, as
    /// 1.0.37 stored) is carried. Never deletes anything: a missing or broken
    /// tool is not evidence of a bad file.
    static func structuralVerdict(head: Data, fileSize: Int64, expectedDuration: Double?) -> Verdict {
        if fileSize < absoluteMinimumBytes { return .rejected(.tooSmall(bytes: fileSize)) }
        let b = [UInt8](head.prefix(12))
        let isMP4 = b.count >= 8 && b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70   // "ftyp"
        let isMatroska = b.count >= 4 && b[0] == 0x1A && b[1] == 0x45 && b[2] == 0xDF && b[3] == 0xA3
        guard isMP4 || isMatroska else {
            return .rejected(.wrongContainer(name: "unrecognised file header"))
        }
        let expected = expectedDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        return .ok(duration: expected)
    }

    /// What a FAILED ffprobe run (non-zero exit) says about the file, when it
    /// says anything. A rejection (the file is deleted) only when ffprobe
    /// clearly ran and called the file bad: exit status 1 with an
    /// invalid-data / moov-missing style message. A crash (signal death),
    /// 126/127/134, dyld or library-loading noise, an unknown message or
    /// status are about the TOOL, not the file: nil, and the engine judges by
    /// `structuralVerdict` instead (ENG-2). `output` is ffprobe's stderr (and
    /// stdout).
    static func ffprobeFailureVerdict(exitStatus: Int32, output: String) -> Verdict? {
        guard exitStatus == 1 else { return nil }
        let text = output.lowercased()
        if ffprobeToolFailureMarkers.contains(where: { text.contains($0) }) { return nil }
        guard ffprobeBadFileMarkers.contains(where: { text.contains($0) }) else { return nil }
        let line = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last(where: { l in ffprobeBadFileMarkers.contains { l.lowercased().contains($0) } }) ?? ""
        let detail = line.components(separatedBy: ": ").last ?? line
        return .rejected(.unreadable(detail: String(detail.prefix(120))))
    }

    /// ffprobe's own words for a file it read and found bad.
    private static let ffprobeBadFileMarkers = [
        "invalid data found", "moov atom not found", "error reading header", "partial file",
    ]
    /// Loader / crash noise: the tool is broken, whatever the file is.
    private static let ffprobeToolFailureMarkers = [
        "dyld", "library not loaded", "image not found", "symbol not found",
        "error while loading shared libraries", "cannot open shared object file",
        "segmentation fault", "illegal instruction", "abort trap", "bus error",
    ]

    /// ffprobe's `format_name` lists the demuxer family, e.g.
    /// "mov,mp4,m4a,3gp,3g2,mj2". Accept anything in the ISO-BMFF family.
    static func isMP4Family(formatName: String) -> Bool {
        let names = formatName.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return names.contains { $0.contains("mp4") || $0.contains("mov") || $0.contains("m4a") }
    }

    /// Arguments for the ffprobe call whose stdout `MediaProbe.parse` reads.
    static func ffprobeArguments(for path: String) -> [String] {
        ["-v", "error", "-print_format", "json",
         "-show_entries", "format=format_name,duration,size:stream=codec_type,codec_name",
         path]
    }
}
