import Foundation

// Linux lacks security-scoped bookmarks (macOS-only). Signature-compatible
// stand-ins so SettingsService type-checks off-Mac. Never executed for real.
extension URL {
    struct BookmarkCreationOptions: OptionSet {
        let rawValue: UInt
        static let withSecurityScope = BookmarkCreationOptions(rawValue: 1 << 11)
    }
    struct BookmarkResolutionOptions: OptionSet {
        let rawValue: UInt
        static let withSecurityScope = BookmarkResolutionOptions(rawValue: 1 << 10)
    }
    func bookmarkData(options: BookmarkCreationOptions = [],
                      includingResourceValuesForKeys keys: Set<URLResourceKey>? = nil,
                      relativeTo url: URL? = nil) throws -> Data { Data() }
    init(resolvingBookmarkData data: Data,
         options: BookmarkResolutionOptions = [],
         relativeTo url: URL? = nil,
         bookmarkDataIsStale: inout Bool) throws {
        self.init(fileURLWithPath: "/")
    }
}
