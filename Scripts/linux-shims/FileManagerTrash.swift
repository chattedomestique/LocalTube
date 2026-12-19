import Foundation

// Linux lacks FileManager.trashItem (macOS-only). Signature-compatible stand-in
// so LibraryMaintenanceService type-checks off-Mac.
extension FileManager {
    func trashItem(at url: URL, resultingItemURL outResultingURL: UnsafeMutablePointer<NSURL?>?) throws {
        try removeItem(at: url)
    }
}
