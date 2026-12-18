import Foundation

// MARK: - Keep-awake policy (PLAN §3.1, L17, scheduler-design 5.d)
//
// A Mac that idle-sleeps at 21:30 with a backlog never reaches the 23:00
// window. While work is queued we therefore hold a power assertion
// (`PowerActivity.downloads`), but only when holding it can help:
//
//   hold  iff  keepAwakeWhileQueued && pending work exists
//              && the gate is `.open` or merely waiting for the window
//
//   * watching  -> no (the player already holds its own display assertion
//                  and nothing downloads; PLAN: "not watching")
//   * library unavailable / dependencies missing / disk low -> no (nothing
//     can progress; let the Mac sleep)
//
// The decision is only as good as its triggers: the shell re-evaluates it on
// every gate verdict change, every queue mutation (`AppState.onQueueMayHaveChanged`:
// a manual check or an added channel queues videos while the gate is merely
// closed), wake and a 30 s guard tick (SC-1, RE-1, LC-4).
//
// The switch has no `default:` on purpose: a new gate state must be decided here.

enum KeepAwakePolicy {
    static func shouldHold(state: DownloadGateState, pending: Int, keepAwakeSetting: Bool) -> Bool {
        guard keepAwakeSetting, pending > 0 else { return false }
        switch state {
        case .open, .closedOutsideWindow:
            return true
        case .pausedWatching, .pausedLibraryUnavailable, .pausedDependencies, .pausedLowDisk:
            return false
        }
    }
}
