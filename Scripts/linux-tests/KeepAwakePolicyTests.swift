import Foundation

// When LocalTube holds the "keep this Mac awake" assertion (PLAN §3.1, L17).

func runKeepAwakePolicyTests() {
    let open = DownloadGateState.open(closesAt: nil)
    let outside = DownloadGateState.closedOutsideWindow(opensAt: Date(timeIntervalSince1970: 1_000))

    suite("KeepAwakePolicy: hold while work waits for / runs in the window")
    check(KeepAwakePolicy.shouldHold(state: open, pending: 3, keepAwakeSetting: true), "downloading")
    check(KeepAwakePolicy.shouldHold(state: outside, pending: 1, keepAwakeSetting: true),
          "waiting for the window: the Mac must not sleep through to 11 PM")

    suite("KeepAwakePolicy: never without pending work or with the setting off")
    check(!KeepAwakePolicy.shouldHold(state: open, pending: 0, keepAwakeSetting: true))
    check(!KeepAwakePolicy.shouldHold(state: outside, pending: 0, keepAwakeSetting: true))
    check(!KeepAwakePolicy.shouldHold(state: open, pending: 5, keepAwakeSetting: false))
    check(!KeepAwakePolicy.shouldHold(state: outside, pending: 5, keepAwakeSetting: false))
    check(!KeepAwakePolicy.shouldHold(state: open, pending: -1, keepAwakeSetting: true))

    suite("KeepAwakePolicy: not while watching, or when nothing can progress")
    check(!KeepAwakePolicy.shouldHold(state: .pausedWatching, pending: 5, keepAwakeSetting: true))
    check(!KeepAwakePolicy.shouldHold(state: .pausedLibraryUnavailable, pending: 5, keepAwakeSetting: true))
    check(!KeepAwakePolicy.shouldHold(state: .pausedDependencies(missing: ["yt-dlp"]), pending: 5, keepAwakeSetting: true))
    check(!KeepAwakePolicy.shouldHold(state: .pausedLowDisk(freeBytes: 1, neededBytes: 5), pending: 5, keepAwakeSetting: true))

    // SC-1 / RE-1 / LC-4: work queued in the afternoon (a manual check, an added
    // channel) while the gate is merely waiting for the window must hold the
    // Mac awake the moment it is enqueued, not only once the window opens.
    suite("KeepAwakePolicy: enqueue while the window is closed holds immediately")
    let afternoon = DownloadGateState.closedOutsideWindow(opensAt: Date(timeIntervalSince1970: 1_000_000))
    check(!KeepAwakePolicy.shouldHold(state: afternoon, pending: 0, keepAwakeSetting: true), "empty queue: released")
    check(KeepAwakePolicy.shouldHold(state: afternoon, pending: 50, keepAwakeSetting: true), "50 videos just queued: held")
    check(KeepAwakePolicy.shouldHold(state: .closedOutsideWindow(opensAt: nil), pending: 1, keepAwakeSetting: true),
          "even before the next opening is known")
    check(KeepAwakePolicy.shouldHold(state: .open(closesAt: nil), pending: 1, keepAwakeSetting: true), "schedule off")
}
