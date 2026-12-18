import Foundation
import AppKit

enum ThumbnailService {
    /// Extracts a thumbnail frame from a video file using ffmpeg.
    /// Seeks to 1s rather than 5s so the frame extraction succeeds for short
    /// clips (intros, shorts, sub-5-second videos) that would otherwise hit
    /// EOF and produce a black image.
    ///
    /// This is a "class B" background spawn (PLAN §4.6): it is not tied to a
    /// download item, so it runs in the shared `ProcessRegistry.maintenance`.
    /// The download gate stops that registry when the player opens; an ffmpeg
    /// stopped that way makes `extract` throw `ShellError.cancelled` (callers
    /// treat it as "later", not as a failed thumbnail). It is also kept harmless:
    ///   • `-nostdin` — ffmpeg never reads the terminal/stdin;
    ///   • `background: true` — the process runs at `.background` quality of
    ///     service so it cannot compete with a playing video;
    ///   • `timeout: 120` — bounded runtime, the whole process tree is killed
    ///     when it expires.
    /// Callers that must not run while a video plays (the thumbnail
    /// regeneration loop in `LibraryMaintenanceService`) check
    /// `downloadGate.isWatching` between items and may pass `shouldLaunch` for
    /// the last check right before ffmpeg starts (false throws `.cancelled`
    /// without spawning). `ShellRunner.run` also kills the process when the
    /// calling Task is cancelled, so cancelling the Task that awaits `extract`
    /// stops the ffmpeg child as well.
    @discardableResult
    static func extract(
        videoPath: String,
        outputPath: String,
        shouldLaunch: (@Sendable () -> Bool)? = nil
    ) async throws -> String {
        let ffmpegPath = await findFfmpeg()
        _ = try await ShellRunner.run(ffmpegPath, args: [
            "-nostdin",
            "-y",
            "-i", videoPath,
            "-ss", "1",
            "-vframes", "1",
            "-q:v", "2",
            outputPath
        ], timeout: 120, registry: ProcessRegistry.maintenance, background: true, shouldLaunch: shouldLaunch)
        return outputPath
    }

    /// Loads a thumbnail image from disk. Returns nil if file doesn't exist.
    static func image(atPath path: String) -> NSImage? {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
        return NSImage(contentsOfFile: path)
    }

    // MARK: - Path Helpers

    static func thumbnailPath(
        for video: Video,
        channel: Channel,
        rootFolder: String
    ) -> String {
        let dir = channel.thumbnailsPath(rootFolder: rootFolder)
        return (dir as NSString).appendingPathComponent("\(video.id.uuidString).jpg")
    }

    private static func findFfmpeg() async -> String {
        await ShellRunner.resolveBinary("ffmpeg", fallbacks: [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
        ])
    }
}
