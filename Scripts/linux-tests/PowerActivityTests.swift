import Foundation

// begin/end pairing of PowerActivity with a fake provider.

private final class FakeActivityProvider: ActivityProvider, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var begun: [(kind: PowerActivityKind, reason: String, token: AnyObject)] = []
    private(set) var ended: [AnyObject] = []

    func begin(kind: PowerActivityKind, reason: String) -> AnyObject {
        let token = NSObject()
        lock.lock(); begun.append((kind, reason, token)); lock.unlock()
        return token
    }
    func end(_ token: AnyObject) { lock.lock(); ended.append(token); lock.unlock() }

    /// Assertions begun and not yet ended.
    var outstanding: Int { begun.filter { b in !ended.contains(where: { $0 === b.token }) }.count }
}

func runPowerActivityTests() {
    suite("PowerActivity begin/end pairing")
    do {
        let fake = FakeActivityProvider()
        let a = PowerActivity.downloads(provider: fake)
        check(!a.isHolding)
        checkEqual(a.kind, .downloads)

        a.update(shouldHold: false, reason: "idle")        // releasing nothing is a no-op
        checkEqual(fake.begun.count, 0); checkEqual(fake.ended.count, 0)

        a.update(shouldHold: true, reason: "downloading")
        check(a.isHolding)
        checkEqual(fake.begun.count, 1)
        checkEqual(fake.begun.first?.reason ?? "", "downloading")
        checkEqual(fake.begun.first?.kind ?? .playback, .downloads)

        a.update(shouldHold: true, reason: "still downloading")   // idempotent
        a.update(shouldHold: true, reason: "again")
        checkEqual(fake.begun.count, 1, "double update begins only once")
        checkEqual(fake.ended.count, 0)

        a.update(shouldHold: false, reason: "done")
        check(!a.isHolding)
        checkEqual(fake.ended.count, 1)
        check(fake.ended.first === fake.begun.first?.token, "ended the token it began")

        a.update(shouldHold: false, reason: "done")        // idempotent
        checkEqual(fake.ended.count, 1, "double release ends only once")

        a.update(shouldHold: true, reason: "round two")
        checkEqual(fake.begun.count, 2, "can hold again after release")
        a.release()
        check(!a.isHolding)
        checkEqual(fake.outstanding, 0, "nothing leaked")
    }

    suite("PowerActivity never leaks on teardown")
    do {
        let fake = FakeActivityProvider()
        do {
            let a = PowerActivity.playback(provider: fake)
            checkEqual(a.kind, .playback)
            a.update(shouldHold: true, reason: "playing")
            checkEqual(fake.outstanding, 1)
        }   // a deallocated while holding
        checkEqual(fake.outstanding, 0, "deinit ends the held activity")
    }

    suite("kinds are independent")
    do {
        let fake = FakeActivityProvider()
        let dl = PowerActivity.downloads(provider: fake)
        let pb = PowerActivity.playback(provider: fake)
        dl.update(shouldHold: true, reason: "d")
        pb.update(shouldHold: true, reason: "p")
        checkEqual(fake.outstanding, 2)
        pb.update(shouldHold: false, reason: "p")
        check(dl.isHolding && !pb.isHolding)
        checkEqual(fake.outstanding, 1)
        dl.release()
        checkEqual(fake.outstanding, 0)
    }

    suite("SystemActivityProvider (no-op on Linux, real on macOS) pairs cleanly")
    do {
        let provider = SystemActivityProvider()
        let a = PowerActivity(kind: .downloads, provider: provider)
        a.update(shouldHold: true, reason: "test")
        check(a.isHolding)
        a.update(shouldHold: false, reason: "test")
        check(!a.isHolding)
    }
}
