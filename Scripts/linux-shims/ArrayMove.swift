import Foundation

// `move(fromOffsets:toOffset:)` is a SwiftUI extension on macOS. Same semantics.
extension Array {
    mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.map { self[$0] }
        let removedBefore = source.filter { $0 < destination }.count
        for i in source.reversed() { remove(at: i) }
        insert(contentsOf: moving, at: destination - removedBefore)
    }
}
