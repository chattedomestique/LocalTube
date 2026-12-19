import Foundation

// MARK: - Power activity (PLAN_2026-12 §3.1 keep-awake, SD-13)
//
// A Mac that idle-sleeps at 21:30 with a backlog never reaches the 23:00
// download window, so while work is queued we hold a
// `ProcessInfo.beginActivity` assertion. During playback a second assertion
// keeps the display awake.
//
// Everything goes through `ActivityProvider` so the begin/end pairing is
// unit-tested with a fake. `ProcessInfo.beginActivity`/`ActivityOptions`
// exist only in Apple's Foundation, hence the `#if canImport(Darwin)`: on
// Linux (the test harness) the system provider is a no-op.
//
// Note on pausing: we hold the assertion to *keep the machine awake*, we never
// SIGSTOP children to "pause" them. A stopped process cannot act on SIGTERM
// at quit and its sockets die (PLAN D2) — pause = kill the tree and respawn.

/// What the assertion is for.
enum PowerActivityKind: Equatable {
    /// Downloads queued: stay awake (system sleep disabled) without
    /// forcing the display on. `[.background, .idleSystemSleepDisabled]`.
    case downloads
    /// A video is playing: keep the display on.
    /// `[.idleDisplaySleepDisabled, .userInitiated]`.
    case playback
}

protocol ActivityProvider {
    /// Starts an assertion; the returned token is later passed to `end`.
    func begin(kind: PowerActivityKind, reason: String) -> AnyObject
    func end(_ token: AnyObject)
}

/// `ProcessInfo` on macOS; a no-op elsewhere (Linux test harness).
struct SystemActivityProvider: ActivityProvider {
    init() {}

    #if canImport(Darwin)
    func begin(kind: PowerActivityKind, reason: String) -> AnyObject {
        let options: ProcessInfo.ActivityOptions
        switch kind {
        case .downloads: options = [.background, .idleSystemSleepDisabled]
        case .playback:  options = [.idleDisplaySleepDisabled, .userInitiated]
        }
        return ProcessInfo.processInfo.beginActivity(options: options, reason: reason) as AnyObject
    }

    func end(_ token: AnyObject) {
        if let activity = token as? NSObjectProtocol {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }
    #else
    func begin(kind: PowerActivityKind, reason: String) -> AnyObject { NSObject() }
    func end(_ token: AnyObject) {}
    #endif
}

/// Holds at most one assertion of one kind. `update(shouldHold:reason:)` is
/// idempotent: repeated calls with the same state never begin a second
/// assertion and never end one that is not held, so it can be called from
/// every state-change observer without bookkeeping.
final class PowerActivity: @unchecked Sendable {
    let kind: PowerActivityKind
    private let provider: ActivityProvider
    private let lock = NSLock()
    private var token: AnyObject?

    init(kind: PowerActivityKind, provider: ActivityProvider = SystemActivityProvider()) {
        self.kind = kind
        self.provider = provider
    }

    /// Keep-awake while downloads are queued.
    static func downloads(provider: ActivityProvider = SystemActivityProvider()) -> PowerActivity {
        PowerActivity(kind: .downloads, provider: provider)
    }

    /// Display stays on while a video plays.
    static func playback(provider: ActivityProvider = SystemActivityProvider()) -> PowerActivity {
        PowerActivity(kind: .playback, provider: provider)
    }

    var isHolding: Bool {
        lock.lock(); defer { lock.unlock() }
        return token != nil
    }

    /// Begins the assertion when `shouldHold` turns true, ends it when it
    /// turns false; anything else is a no-op. `reason` is only used when a
    /// new assertion begins (shown in `pmset -g assertions`).
    func update(shouldHold: Bool, reason: String) {
        lock.lock()
        defer { lock.unlock() }
        if shouldHold {
            guard token == nil else { return }
            token = provider.begin(kind: kind, reason: reason)
        } else if let held = token {
            token = nil
            provider.end(held)
        }
    }

    /// Ends the assertion if held (quit, teardown).
    func release() {
        update(shouldHold: false, reason: "")
    }

    deinit {
        if let held = token { provider.end(held) }
    }
}
