import Foundation

// MARK: - Auto-check policy (pure)
//
// The automatic "check for new videos" must never be lost (AC-3). The window
// opening is one trigger; it is missed when the Mac sleeps through the
// window, when the schedule is switched off, or when the library was
// unreachable at that moment. A staleness catch-up covers all of them: if
// any source channel was last synced more than `staleAfter` ago (or never),
// the next opportunity (wake, day change, gate heartbeat) runs the sweep.
//
// The catch-up is throttled so a channel that can never be listed (deleted on
// YouTube, no network) does not make every 60 s heartbeat spawn yt-dlp, and a
// sweep that is not the window edge or a manual check lists only the channels
// that are due (`shouldList`), so one dead channel is retried alone.

enum AutoCheckPolicy {
    /// A source channel not synced for this long is stale to the 60 s
    /// HEARTBEAT. Longer than the 24 h cadence of the window edge, so an
    /// always-on Mac never goes stale between two edges (no second sweep in the
    /// evening).
    static let staleAfter: TimeInterval = 26 * 3600
    /// The same test for the EVENT-driven catch-ups (wake, day change, tools
    /// found): such an event proves the Mac was away, so a Mac that wakes once a
    /// day at the same time is listed at every wake instead of every other day.
    static let eventStaleAfter: TimeInterval = 20 * 3600
    /// A sweep that is neither the window edge nor a manual check (launch,
    /// reconnect, replay after playback) skips channels synced more recently.
    static let recentlySyncedSkip: TimeInterval = 6 * 3600
    /// The reason label of the parent's "check now" sweep (lists everything).
    static let manualSweepReason = "manual"
    /// Minimum gap between two sweeps started by the catch-up.
    static let minAttemptInterval: TimeInterval = 30 * 60
    /// The gap doubles for every catch-up sweep that did not clear staleness, up to this.
    static let maxAttemptInterval: TimeInterval = 6 * 3600
    /// In-window retry of failed downloads while the gate is open.
    static let retryTickInterval: TimeInterval = 5 * 60
    /// Re-check of missing tools while the gate says "dependencies".
    static let dependencyRecheckInterval: TimeInterval = 10 * 60
    /// After a wake the network needs a moment: no catch-up sweep before this.
    static let wakeSettleSeconds: TimeInterval = 45

    /// An ordinary sync lists only the newest uploads (`--playlist-end`): the
    /// whole channel is re-listed at every launch / window / reconnect
    /// otherwise, and a long listing blows the 180 s limit (SY-1).
    static let incrementalListLimit = 150
    /// A channel not synced for this long is listed in full again: more than
    /// `incrementalListLimit` uploads may have appeared meanwhile.
    static let fullListingAfter: TimeInterval = 7 * 86_400

    /// nil = the whole channel (first sync, never synced, long absence).
    static func listingLimit(isFirstSync: Bool, lastSyncedAt: Date?, now: Date) -> Int? {
        if isFirstSync { return nil }
        guard let last = lastSyncedAt else { return nil }
        if now.timeIntervalSince(last) > fullListingAfter { return nil }
        return incrementalListLimit
    }

    /// Queue order after a sync found new uploads of a channel that was
    /// already synced: the new items take the first `waiting` slots, the older
    /// waiting backlog keeps its order behind them, and anything that is not
    /// waiting (running, finished) stays exactly where it is. A parent who sees
    /// "3 new videos" expects them tonight, not after a year of back catalogue
    /// (SY-1).
    static func promotingNewUploads<T>(_ items: [T], isWaiting: (T) -> Bool, isNew: (T) -> Bool) -> [T] {
        let slots = items.indices.filter { isWaiting(items[$0]) }
        let waiting = slots.map { items[$0] }
        let ordered = waiting.filter(isNew) + waiting.filter { !isNew($0) }
        var out = items
        for (slot, item) in zip(slots, ordered) { out[slot] = item }
        return out
    }

    /// `lastSyncedAt` of every source channel (nil = never synced). No source
    /// channels means nothing to check.
    static func isStale(lastSyncedAt: [Date?], now: Date, after: TimeInterval = staleAfter) -> Bool {
        lastSyncedAt.contains { last in
            guard let last else { return true }
            return now.timeIntervalSince(last) > after
        }
    }

    /// Whether a sweep lists a channel last synced at `lastSyncedAt`.
    /// `skipSyncedWithin` is how recent a sync must be to be left alone (0 =
    /// list everything: the window edge and the manual check). Never-synced
    /// channels and a clock set back are always listed.
    static func shouldList(lastSyncedAt: Date?, now: Date, skipSyncedWithin: TimeInterval) -> Bool {
        guard skipSyncedWithin > 0, let last = lastSyncedAt else { return true }
        let elapsed = now.timeIntervalSince(last)
        return elapsed < 0 || elapsed >= skipSyncedWithin
    }

    /// Default for a sweep whose caller did not say: the manual check lists
    /// everything, every other reason skips what was just synced.
    static func defaultSkip(forReason reason: String) -> TimeInterval {
        reason == manualSweepReason ? 0 : recentlySyncedSkip
    }

    /// Gap required since the last sweep before the catch-up may start another,
    /// given how many catch-up sweeps in a row already failed to clear staleness.
    static func attemptInterval(consecutiveStaleAttempts n: Int) -> TimeInterval {
        let doublings = min(max(0, n - 1), 12)
        return min(maxAttemptInterval, minAttemptInterval * Double(1 << doublings))
    }

    /// True when the catch-up may start a sweep now.
    static func mayAttempt(lastSweepAt: Date?, consecutiveStaleAttempts n: Int, now: Date) -> Bool {
        guard let last = lastSweepAt else { return true }
        // A clock set back must not lock the catch-up out for hours.
        let elapsed = now.timeIntervalSince(last)
        if elapsed < 0 { return true }
        return elapsed >= attemptInterval(consecutiveStaleAttempts: n)
    }
}
