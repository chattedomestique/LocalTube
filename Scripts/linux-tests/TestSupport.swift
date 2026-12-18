import Foundation

// Minimal assertion helpers for Scripts/typecheck-core.sh --test.
// A test file declares top-level `func runSomethingTests()` (optionally
// `async`); the script generates main.swift that calls every one it finds.

enum TestStats {
    nonisolated(unsafe) static var checks = 0
    nonisolated(unsafe) static var failures = 0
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
