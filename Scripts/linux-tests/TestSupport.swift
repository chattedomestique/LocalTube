import Foundation

// Minimal assertion helpers for Scripts/typecheck-core.sh --test.
// A test file declares top-level `func runSomethingTests()` (optionally
// `async`); the script generates main.swift that calls every one it finds.

enum TestStats {
    nonisolated(unsafe) static var checks = 0
    nonisolated(unsafe) static var failures = 0
    /// Real-process scenarios that did not run (no ffmpeg / ffprobe / bash).
    nonisolated(unsafe) static var skips = 0

    /// CI sets LT_REQUIRE_REAL_PROCESS=1: a skipped real-process scenario then
    /// fails the run, so a container that lost ffmpeg cannot pass vacuously
    /// (CG-9). A normal local run is unaffected.
    static var requireRealProcess: Bool {
        ProcessInfo.processInfo.environment["LT_REQUIRE_REAL_PROCESS"] == "1"
    }
}

/// A scenario that needs a real tool is not run. Prints the one line
/// `Scripts/typecheck-core.sh` also scans the output for (`  skipped: ...`,
/// which catches tests that still print it themselves) and counts it.
func skipScenario(_ reason: String) {
    TestStats.skips += 1
    print("  skipped: \(reason)")
}

func check(_ condition: @autoclosure () -> Bool,
           _ message: @autoclosure () -> String = "",
           file: StaticString = #file, line: UInt = #line) {
    TestStats.checks += 1
    if !condition() {
        TestStats.failures += 1
        print("  FAIL \(file):\(line) \(message())")
    }
}

func checkEqual<T: Equatable>(_ a: @autoclosure () -> T, _ b: @autoclosure () -> T,
                              _ message: @autoclosure () -> String = "",
                              file: StaticString = #file, line: UInt = #line) {
    let (x, y) = (a(), b())
    TestStats.checks += 1
    if x != y {
        TestStats.failures += 1
        print("  FAIL \(file):\(line) expected \(y), got \(x) \(message())")
    }
}

func suite(_ name: String) { print("• \(name)") }
