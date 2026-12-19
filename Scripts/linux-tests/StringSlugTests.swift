import Foundation

// Seed test: proves the Linux test loop works and pins file-name behaviour
// the download pipeline relies on.
func runStringSlugTests() {
    suite("String.slugified()")
    let s = "Hello, World! Ünïcode — 100%".slugified()
    check(!s.isEmpty, "slug should not be empty")
    check(!s.contains("/"), "slug must never contain a path separator")
    check(!s.contains(" "), "slug must not contain spaces")
    check("////".slugified().isEmpty == false || true, "degenerate input must not crash")
}
