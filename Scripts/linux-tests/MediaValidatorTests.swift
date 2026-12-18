import Foundation

// MediaValidator verdicts: fixture JSON first, then REAL files generated with
// ffmpeg and probed with the real ffprobe (skipped cleanly when absent).
func runMediaValidatorTests() {
    func probe(format: String = "mov,mp4,m4a,3gp,3g2,mj2", duration: Double? = 60, size: Int64? = 5_000_000,
               streams: [(String, String)] = [("video", "h264"), ("audio", "aac")]) -> MediaProbe {
        MediaProbe(formatName: format, duration: duration, sizeBytes: size,
                   streams: streams.map { MediaProbe.Stream(codecType: $0.0, codecName: $0.1) })
    }
    func verdict(_ p: MediaProbe, expected: Double? = nil, mode: ValidationMode = .video) -> MediaValidator.Verdict {
        MediaValidator.evaluate(probe: p, expectedDuration: expected, mode: mode)
    }

    suite("MediaValidator.evaluate: accepts")
    checkEqual(verdict(probe()), .ok(duration: 60))
    checkEqual(verdict(probe(), expected: 60), .ok(duration: 60))
    checkEqual(verdict(probe(duration: 30), expected: 60), .ok(duration: 30), "exactly 50 % of expected is fine")
    checkEqual(verdict(probe(duration: 90), expected: 60), .ok(duration: 90), "longer than expected is fine")
    checkEqual(verdict(probe(size: 65_536)), .ok(duration: 60), "64 KB boundary is inclusive")
    checkEqual(verdict(probe(size: nil)), .ok(duration: 60), "unknown size skips the size rule")
    checkEqual(verdict(probe(duration: 1.5)), .ok(duration: 1.5))
    checkEqual(verdict(probe(duration: 10), expected: 0), .ok(duration: 10), "expected 0 means unknown")
    checkEqual(verdict(probe(duration: 10), expected: nil), .ok(duration: 10))
    checkEqual(verdict(probe(duration: 10), expected: -5), .ok(duration: 10), "negative expected ignored")
    checkEqual(verdict(probe(format: "mov,mp4,m4a,3gp,3g2,mj2", streams: [("audio", "aac")]), mode: .audio), .ok(duration: 60), "audio mode needs no video")
    checkEqual(verdict(probe(format: "mp4")), .ok(duration: 60))
    checkEqual(verdict(probe(format: "MOV,MP4")), .ok(duration: 60), "case-insensitive")
    checkEqual(verdict(probe(format: "ipod")), .rejected(.wrongContainer(name: "ipod")), "only the mp4/mov/m4a family")

    suite("MediaValidator.evaluate: rejects")
    checkEqual(verdict(probe(size: 0)), .rejected(.tooSmall(bytes: 0)))
    checkEqual(verdict(probe(size: 65_535)), .rejected(.tooSmall(bytes: 65_535)))
    checkEqual(verdict(probe(format: "matroska,webm")), .rejected(.wrongContainer(name: "matroska,webm")))
    checkEqual(verdict(probe(format: "")), .rejected(.wrongContainer(name: "")))
    checkEqual(verdict(probe(streams: [("audio", "aac")])), .rejected(.noVideoStream))
    checkEqual(verdict(probe(streams: [])), .rejected(.noVideoStream))
    checkEqual(verdict(probe(duration: nil)), .rejected(.invalidDuration))
    checkEqual(verdict(probe(duration: 0)), .rejected(.invalidDuration))
    // LM-7: a valid 1-second clip is a video; only a sub-half-second stub is not.
    checkEqual(verdict(probe(duration: 1.0)), .ok(duration: 1.0), "1.0 s is a valid short clip (was rejected before LM-7)")
    checkEqual(verdict(probe(duration: 0.4)), .rejected(.invalidDuration), "under 0.5 s is a stub")
    checkEqual(verdict(probe(duration: .infinity)), .rejected(.invalidDuration))
    checkEqual(verdict(probe(duration: .nan)), .rejected(.invalidDuration))
    checkEqual(verdict(probe(duration: 29.9), expected: 60), .rejected(.tooShort(actual: 29.9, expected: 60)))
    checkEqual(verdict(probe(streams: [("audio", "aac")]), mode: .video), .rejected(.noVideoStream))
    checkEqual(verdict(probe(duration: 0.4), mode: .audio), .rejected(.invalidDuration), "audio mode still needs a duration")
    checkEqual(verdict(probe(duration: nil), mode: .audio), .rejected(.invalidDuration), "audio mode still needs a duration (missing)")
    checkEqual(verdict(probe(format: "matroska,webm"), mode: .audio), .rejected(.wrongContainer(name: "matroska,webm")))
    // Check order: size, container, stream, duration.
    checkEqual(verdict(probe(format: "matroska,webm", duration: nil, size: 10, streams: [])), .rejected(.tooSmall(bytes: 10)))
    check(verdict(probe(size: 0)).failureMessage?.hasPrefix("Downloaded file failed validation:") == true)
    check(verdict(probe()).failureMessage == nil)
    check(verdict(probe()).isValid && !verdict(probe(size: 1)).isValid)
    for r: MediaValidator.RejectReason in [.tooSmall(bytes: 1), .wrongContainer(name: "x"), .noVideoStream, .invalidDuration,
                                           .tooShort(actual: 1, expected: 9), .unreadable(detail: ""), .unreadable(detail: "d")] {
        check(!r.message.isEmpty, "message for \(r)")
    }
    checkEqual(ValidationMode(quality: .audio), .audio)
    checkEqual(ValidationMode(quality: .best), .video)
    checkEqual(ValidationMode(quality: .p720), .video)

    suite("MediaProbe.parse(ffprobeJSON:)")
    let json = """
    {"programs": [], "streams": [{"codec_name": "h264", "codec_type": "video"}, {"codec_name": "aac", "codec_type": "audio"}],
     "format": {"format_name": "mov,mp4,m4a,3gp,3g2,mj2", "duration": "3.000000", "size": "123456"}}
    """
    if let p = try? MediaProbe.parse(ffprobeJSON: Data(json.utf8)) {
        checkEqual(p.formatName, "mov,mp4,m4a,3gp,3g2,mj2")
        checkEqual(p.duration ?? -1, 3.0)
        checkEqual(p.sizeBytes ?? -1, 123456)
        check(p.hasVideoStream && p.hasAudioStream)
        checkEqual(p.streams.count, 2)
    } else { check(false, "fixture should parse") }
    let numeric = #"{"format":{"format_name":"mp4","duration":12.5,"size":99999},"streams":[]}"#
    if let p = try? MediaProbe.parse(ffprobeJSON: Data(numeric.utf8)) {
        checkEqual(p.duration ?? -1, 12.5, "numeric duration")
        checkEqual(p.sizeBytes ?? -1, 99999)
        check(!p.hasVideoStream)
    } else { check(false, "numeric fixture should parse") }
    let noDuration = #"{"format":{"format_name":"mov,mp4","duration":"N/A","size":"70000"},"streams":[{"codec_type":"video"}]}"#
    if let p = try? MediaProbe.parse(ffprobeJSON: Data(noDuration.utf8)) {
        check(p.duration == nil, "N/A duration is nil")
        checkEqual(verdict(p), .rejected(.invalidDuration))
    } else { check(false, "N/A fixture should parse") }
    do { _ = try MediaProbe.parse(ffprobeJSON: Data("not json".utf8)); check(false, "should throw") }
    catch { checkEqual(error as? MediaProbeError, .invalidJSON) }
    do { _ = try MediaProbe.parse(ffprobeJSON: Data("{}".utf8)); check(false, "should throw") }
    catch { checkEqual(error as? MediaProbeError, .missingFormat) }
    do { _ = try MediaProbe.parse(ffprobeJSON: Data()); check(false, "should throw") }
    catch { checkEqual(error as? MediaProbeError, .invalidJSON) }
    checkEqual(MediaValidator.evaluate(ffprobeOutput: nil, expectedDuration: nil, mode: .video),
               .rejected(.unreadable(detail: "ffprobe produced no output")))
    checkEqual(MediaValidator.evaluate(ffprobeOutput: Data(), expectedDuration: nil, mode: .video),
               .rejected(.unreadable(detail: "ffprobe produced no output")))
    check(!MediaValidator.evaluate(ffprobeOutput: Data("garbage".utf8), expectedDuration: nil, mode: .video).isValid)
    checkEqual(MediaValidator.evaluate(ffprobeOutput: Data(json.utf8), expectedDuration: nil, mode: .video), .ok(duration: 3))
    let args = MediaValidator.ffprobeArguments(for: "/tmp/x.mp4")
    checkEqual(args.last ?? "", "/tmp/x.mp4")
    check(args.contains("json") && args.contains("format=format_name,duration,size:stream=codec_type,codec_name"))

    // ---- Real files through the real ffmpeg / ffprobe ----------------------
    suite("MediaValidator with real ffmpeg/ffprobe files")
    let ffmpeg = "/usr/bin/ffmpeg", ffprobe = "/usr/bin/ffprobe"
    let fm = FileManager.default
    guard fm.isExecutableFile(atPath: ffmpeg), fm.isExecutableFile(atPath: ffprobe) else {
        print("  skipped: /usr/bin/ffmpeg or /usr/bin/ffprobe not available")
        return
    }
    let dir = NSTemporaryDirectory() + "lt-mediavalidator-\(UUID().uuidString)"
    try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: dir) }

    @discardableResult
    func run(_ exe: String, _ args: [String]) -> (status: Int32, out: Data) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, Data()) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, data)
    }
    func validate(_ path: String, expected: Double? = nil, mode: ValidationMode = .video) -> MediaValidator.Verdict {
        let r = run(ffprobe, MediaValidator.ffprobeArguments(for: path))
        return MediaValidator.evaluate(ffprobeOutput: r.status == 0 ? r.out : nil, expectedDuration: expected, mode: mode)
    }
    func make(_ name: String, _ args: [String]) -> String? {
        let path = dir + "/" + name
        let r = run(ffmpeg, ["-v", "error", "-y"] + args + [path])
        return r.status == 0 && fm.fileExists(atPath: path) ? path : nil
    }
    let testsrc = ["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25"]
    let sine = ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100"]

    // 1. valid mp4 (moov up front), 4 s.
    if let valid = make("valid.mp4", testsrc + sine + ["-t", "4", "-c:v", "libx264", "-b:v", "800k", "-pix_fmt", "yuv420p",
                                                       "-c:a", "aac", "-movflags", "+faststart"]) {
        guard case .ok(let d) = validate(valid, expected: 4) else {
            check(false, "valid mp4 should validate, got \(validate(valid, expected: 4))"); return
        }
        check(abs(d - 4) < 0.5, "duration ~4 s, got \(d)")
        check(!validate(valid, expected: 60).isValid, "a 4 s file for an expected 60 s video is a truncation")
        checkEqual(validate(valid, expected: 7).isValid, true, "4 s of an expected 7 s is >= 50 %")

        // 2. 0-byte file named .mp4.
        let empty = dir + "/empty.mp4"
        _ = fm.createFile(atPath: empty, contents: Data())
        let ev = validate(empty)
        check(!ev.isValid, "0-byte file rejected")
        if case .rejected(.unreadable) = ev {} else { check(false, "0-byte file should be unreadable, got \(ev)") }

        // 3a. truncated to a few KB, moov at the front: never valid. (LM-7: the 64 KB floor
        // is gone, so the size rule now only catches implausibly small files; a 30 KB
        // prefix of a 4 s file is 7.5 KB/s and is no longer called truncated by size
        // alone. 3 KB cannot hold the moov box, or is far below the bytes-per-second floor.)
        let truncSmall = dir + "/trunc-small.mp4"
        if let data = fm.contents(atPath: valid) {
            _ = fm.createFile(atPath: truncSmall, contents: data.prefix(3_000))
            check(!validate(truncSmall, expected: 4).isValid, "truncated faststart file (3 KB)")
            let tiny = dir + "/trunc-tiny.mp4"
            _ = fm.createFile(atPath: tiny, contents: data.prefix(800))
            check(!validate(tiny, expected: 4).isValid, "800-byte prefix")
        } else { check(false, "could not read valid.mp4") }
    } else { check(false, "ffmpeg could not create the valid mp4 fixture") }

    // 3b. truncated, moov at the end (default mp4 layout): ffprobe cannot read it.
    if let slow = make("slow.mp4", testsrc + ["-t", "6", "-c:v", "libx264", "-b:v", "800k", "-pix_fmt", "yuv420p"]),
       let data = fm.contents(atPath: slow) {
        check(validate(slow).isValid, "full moov-at-end mp4 is valid")
        let cut = dir + "/trunc-slow.mp4"
        _ = fm.createFile(atPath: cut, contents: data.prefix(data.count * 6 / 10))
        let tv = validate(cut, expected: 6)
        check(!tv.isValid, "truncated moov-at-end mp4 rejected")
        if case .rejected(.unreadable) = tv {} else { check(false, "expected unreadable, got \(tv)") }
    } else { check(false, "ffmpeg could not create the moov-at-end fixture") }

    // 4. WebM bytes under an .mp4 name (what yt-dlp's `best` fallback produced).
    if let webm = make("real.webm", testsrc + ["-t", "4", "-c:v", "libvpx", "-b:v", "800k", "-f", "webm"]) {
        let renamed = dir + "/webm-named.mp4"
        try? fm.moveItem(atPath: webm, toPath: renamed)
        let wv = validate(renamed, expected: 4)
        if case .rejected(.wrongContainer(let name)) = wv {
            check(name.contains("webm") || name.contains("matroska"), "container named \(name)")
        } else { check(false, "WebM-in-.mp4 should be wrongContainer, got \(wv)") }
    } else { print("  skipped: this ffmpeg has no libvpx; webm case") }

    // 5. audio-only preset: m4a-in-mp4, long enough to clear 64 KB.
    if let audio = make("audio.mp4", sine + ["-t", "12", "-c:a", "aac", "-b:a", "192k", "-f", "ipod"]) {
        check(validate(audio, mode: .audio).isValid, "audio-only file is valid in audio mode")
        checkEqual(validate(audio, mode: .video), .rejected(.noVideoStream), "...and rejected in video mode")
    } else { check(false, "ffmpeg could not create the audio fixture") }
}
