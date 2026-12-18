import WebKit
import Foundation

// MARK: - Thumbnail URL Scheme Handler
//
// Serves local thumbnail / banner images via the `localtube-thumb://` custom
// URL scheme. This sidesteps WKWebView's file:// cross-origin restrictions
// that would block loading images from arbitrary filesystem paths.
//
// URL format: localtube-thumb:///absolute/path/to/thumbnail.jpg?v=N
//             (path is percent-encoded by BridgeEventEmitter)
//
// Hardening: only image files that live inside one of the library roots
// (current download folder + any previous folder the library lived in)
// are served. Symlinks are resolved FIRST and the real file must still be an
// image inside a (resolved) root, so a link planted in the library cannot
// expose files elsewhere (security SEC-14). The rules live in the pure
// `ThumbnailPathResolver`, which is unit-tested on Linux.

final class ThumbnailURLSchemeHandler: NSObject, WKURLSchemeHandler {

    /// Returns the folders images may be served from. Called on the main
    /// thread for every request (WebKit invokes scheme handlers there).
    private let allowedRoots: () -> [String]

    init(allowedRoots: @escaping () -> [String]) {
        self.allowedRoots = allowedRoots
        super.init()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL))
            return
        }
        let filePath = resolveFilePath(from: url)

        guard !filePath.isEmpty else {
            urlSchemeTask.didFailWithError(
                NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist)
            )
            return
        }

        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: filePath))
            let mimeType = mimeType(for: filePath)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type":   mimeType,
                    "Content-Length": "\(data.count)",
                    "Cache-Control":  "max-age=86400",
                ]
            )!
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } catch {
            urlSchemeTask.didFailWithError(error)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        // Nothing to cancel for synchronous file reads
    }

    // MARK: - Helpers

    /// The real file to serve for `url`, or "" when the request is refused or
    /// there is nothing there.
    private func resolveFilePath(from url: URL) -> String {
        // localtube-thumb:///path/to/file.jpg  → path = /path/to/file.jpg
        // `URL.path` already percent-decodes; decoding a second time would
        // corrupt any path that legitimately contains a '%'.
        let path = url.path
        guard !path.isEmpty else { return "" }

        let roots = allowedRoots().filter { !$0.isEmpty }
        switch ThumbnailPathResolver.resolve(requestPath: path, roots: roots) {
        case .serve(let resolved):
            return resolved
        case .missing:
            // A thumbnail that has not been generated yet: not worth a log line.
            return ""
        case .refuse(let reason):
            AppLogger.error("ThumbnailURLSchemeHandler: refused \(path) (\(reason))")
            return ""
        }
    }

    private func mimeType(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg": return "image/jpeg"
        case "png":         return "image/png"
        case "webp":        return "image/webp"
        case "gif":         return "image/gif"
        default:            return "image/jpeg"
        }
    }
}
