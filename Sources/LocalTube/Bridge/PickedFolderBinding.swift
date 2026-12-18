import Foundation

// MARK: - Picker-bound library relocation (security SEC-02)
//
// `relocateLibrary` re-points (or physically moves) the whole library, and the
// path it takes becomes a trusted root for the thumbnail handler and for
// folder deletion. A forged message must therefore never be able to supply an
// arbitrary path: the only acceptable target is the folder a human just chose
// in the NATIVE folder picker in this app session.
//
// The bridge calls `record(_:)` with every picker result and `consume(_:)`
// when `relocateLibrary` arrives. `consume` succeeds exactly once, for exactly
// that (normalised) path.

struct PickedFolderBinding: Equatable, Sendable {
    private(set) var pendingPath: String?

    init() {}

    /// Remembers the latest picker result (replacing any earlier one).
    mutating func record(_ path: String) {
        let normalized = LibraryPaths.normalize(path)
        pendingPath = normalized.isEmpty ? nil : normalized
    }

    /// True once, if `candidate` is the recorded path; the pick is spent.
    mutating func consume(_ candidate: String) -> Bool {
        guard let pending = pendingPath, !candidate.isEmpty,
              LibraryPaths.normalize(candidate) == pending else { return false }
        pendingPath = nil
        return true
    }

    /// Forgets the pick without using it.
    mutating func clear() {
        pendingPath = nil
    }
}
