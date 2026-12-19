import Foundation

// swift-corelibs-foundation has no UndoManager. API-compatible subset used by
// LibraryStore/AppState so they type-check off-Mac. Never executed for real.
final class UndoManager {
    func registerUndo<TargetType: AnyObject>(withTarget target: TargetType, handler: @escaping (TargetType) -> Void) {}
    func setActionName(_ actionName: String) {}
    var isUndoing: Bool { false }
    var isRedoing: Bool { false }
}
