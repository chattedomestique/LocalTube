import Foundation

// Tool health surfaced to the parent (CG-2, package UI): the yt-dlp version
// probe's parsing, the version age, the dependencyStatus wire object and the
// "did a tool move?" rule that clears ShellRunner's binary cache.

private func uiToolHealthDate(_ iso: String) -> Date {
    ISO8601DateFormatter().date(from: iso) ?? Date(timeIntervalSince1970: 0)
}

func runUIToolHealthTests() {
    suite("UI CG-2: yt-dlp --version output is parsed strictly")
    checkEqual(YtDlpVersion.parse("2026.11.30"), "2026.11.30")
    checkEqual(YtDlpVersion.parse("2026.11.30\n"), "2026.11.30", "trailing newline")
    checkEqual(YtDlpVersion.parse("  2025.01.15.232717 \n"), "2025.01.15.232717", "nightly build keeps its time part")
    checkEqual(YtDlpVersion.parse("\n\n2025.03.31\nWARNING: something\n"), "2025.03.31", "first non-empty line")
    checkEqual(YtDlpVersion.parse("2025.03.31\r\n"), "2025.03.31", "CRLF")
    for junk in ["", "   ", "\n", "WARNING: no config", "ERROR: Unable to run", "yt-dlp 2026.11.30",
                 "2026.13.01", "2026.00.10", "2026.12.32", "26.11.30", "2026.1.30", "1999.01.01",
                 "2026.11", "abcd.ef.gh", String(repeating: "2026.11.30.", count: 10)] {
        check(YtDlpVersion.parse(junk) == nil, "not a version: \(junk.debugDescription)")
    }

    suite("UI CG-2: the version's age in days")
    let now = uiToolHealthDate("2026-12-18T12:00:00Z")
    checkEqual(YtDlpVersion.ageDays(version: "2026.12.18", now: now), 0)
    checkEqual(YtDlpVersion.ageDays(version: "2026.12.17", now: now), 1)
    checkEqual(YtDlpVersion.ageDays(version: "2026.09.19", now: now), 90, "exactly 90 days")
    checkEqual(YtDlpVersion.ageDays(version: "2025.12.18", now: now), 365)
    checkEqual(YtDlpVersion.ageDays(version: "2026.12.18.050000", now: now), 0, "nightly: same day")
    if let future = YtDlpVersion.ageDays(version: "2027.01.01", now: now) {
        check(future < 0, "a future date (clock skew) is negative, never 'old'")
    } else {
        check(false, "a future date still has an age")
    }
    check(YtDlpVersion.ageDays(version: "garbage", now: now) == nil)

    suite("UI CG-2: dependencyStatus wire object keeps the old keys and adds ytDlpVersion")
    let withVersion = DependencyStatus(python3: true, ytDlp: true, ffmpeg: false, ffprobe: true, ytDlpVersion: "2026.11.30")
    let payload = withVersion.bridgePayload
    checkEqual(payload["ytDlp"] as? Bool, true)
    checkEqual(payload["ffmpeg"] as? Bool, false)
    checkEqual(payload["ytDlpVersion"] as? String, "2026.11.30")
    checkEqual(payload.count, 3, "only the three keys the WebUI reads")
    check(JSONSerialization.isValidJSONObject(payload))
    let none = DependencyStatus().bridgePayload
    check(none["ytDlpVersion"] is NSNull, "unknown version is an explicit null so the page never keeps a stale one")
    checkEqual(none["ytDlp"] as? Bool, false)
    check(JSONSerialization.isValidJSONObject(none))
    // A version never changes what the gate concludes.
    checkEqual(withVersion.gateHealth(checked: true), .missing(["ffmpeg"]))
    check(DependencyStatus(python3: true, ytDlp: true, ffmpeg: true, ytDlpVersion: "2020.01.01").gateHealth(checked: true) == .ok,
          "an old yt-dlp is advice, not a hold")
    check(DependencyStatus(ytDlp: true, ytDlpVersion: "a") != DependencyStatus(ytDlp: true, ytDlpVersion: "b"))

    suite("UI CG-2: a moved tool clears the binary cache")
    let a = DependencyToolPaths(ytDlp: "/opt/homebrew/bin/yt-dlp", ffmpeg: "/opt/homebrew/bin/ffmpeg", ffprobe: "/opt/homebrew/bin/ffprobe")
    check(DependencyToolPaths.cacheIsStale(previous: nil, current: a), "first check: nothing to compare with")
    check(!DependencyToolPaths.cacheIsStale(previous: a, current: a), "unchanged answer keeps the cache")
    var moved = a
    moved.ytDlp = "/usr/local/bin/yt-dlp"
    check(DependencyToolPaths.cacheIsStale(previous: a, current: moved), "yt-dlp moved")
    var lost = a
    lost.ffmpeg = nil
    check(DependencyToolPaths.cacheIsStale(previous: a, current: lost), "a tool disappeared")
    check(DependencyToolPaths.cacheIsStale(previous: lost, current: a), "a tool appeared")
    var noProbe = a
    noProbe.ffprobe = nil
    check(DependencyToolPaths.cacheIsStale(previous: a, current: noProbe), "ffprobe is a tool too")
}
