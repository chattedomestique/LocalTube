import Foundation

// Linux stand-in for Services/ThumbnailService.swift (AppKit-backed).
// Mirror any signature change in the real file here or the typecheck breaks.
enum ThumbnailService {
    @discardableResult
    static func extract(videoPath: String, outputPath: String, shouldLaunch: (@Sendable () -> Bool)? = nil) async throws -> String { outputPath }
    static func thumbnailPath(for video: Video, channel: Channel, rootFolder: String) -> String {
        (channel.thumbnailsPath(rootFolder: rootFolder) as NSString)
            .appendingPathComponent("\(video.id.uuidString).jpg")
    }
}
