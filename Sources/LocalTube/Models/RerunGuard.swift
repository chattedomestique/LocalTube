import Foundation

// MARK: - Re-run guard (pure)
//
// "Run once at a time, but never drop a request": a second `begin` while a run
// is in flight is remembered and handed back by `finish()` so the owner runs
// once more. Used by the shell's library services (launch run + reconnect),
// where a plain boolean silently lost a reconnect that arrived mid-run.

struct RerunGuard: Equatable, Sendable {
    private(set) var running = false
    private(set) var pendingReason: String?

    /// True: the caller owns the run. False: a run is in flight and this
    /// request was queued (the latest reason wins; one re-run covers any
    /// number of requests).
    mutating func begin(reason: String) -> Bool {
        if running {
            pendingReason = reason
            return false
        }
        running = true
        return true
    }

    /// Call when a run ends. Returns the reason of a queued request (the
    /// guard stays `running`, the caller runs again), or nil when idle.
    mutating func finish() -> String? {
        if let next = pendingReason {
            pendingReason = nil
            return next
        }
        running = false
        return nil
    }
}
