import Foundation

private func decodeSettings(_ json: String) -> AppSettings? {
    try? JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
}

func runAppSettingsScheduleTests() {
    suite("AppSettings schedule keys: defaults")
    let d = AppSettings()
    check(d.downloadScheduleEnabled)
    checkEqual(d.downloadWindowStartMinute, 1380)
    checkEqual(d.downloadWindowEndMinute, 240)
    check(d.keepAwakeWhileQueued)
    checkEqual(d.minFreeDiskGB, 5)
    checkEqual(d.minFreeBytes, 5 * 1_073_741_824)
    checkEqual(d.downloadSchedule, DownloadSchedule(enabled: true, window: .default))

    suite("AppSettings: legacy blob without the new keys")
    let legacy = """
    {"downloadFolderPath":"/Volumes/Media/LocalTube","editorAutoLockMinutes":7,"checkDepsOnLaunch":false,
     "downloadQuality":"720p","knownLibraryRoots":["/old/root"]}
    """
    if let s = decodeSettings(legacy) {
        check(s.downloadScheduleEnabled)
        checkEqual(s.downloadWindowStartMinute, 1380)
        checkEqual(s.downloadWindowEndMinute, 240)
        check(s.keepAwakeWhileQueued)
        checkEqual(s.minFreeDiskGB, 5)
        // Existing behaviour unchanged.
        checkEqual(s.downloadFolderPath, "/Volumes/Media/LocalTube")
        checkEqual(s.editorAutoLockMinutes, 7)
        check(!s.checkDepsOnLaunch)
        checkEqual(s.downloadQuality, .p720)
        checkEqual(s.knownLibraryRoots, ["/old/root", "/Volumes/Media/LocalTube"], "current root healed into known roots")
    } else {
        check(false, "legacy blob must decode")
    }
    if let empty = decodeSettings("{}") {
        checkEqual(empty.downloadWindowStartMinute, 1380)
        check(empty.downloadFolderPath == nil)
        check(empty.knownLibraryRoots.isEmpty)
    } else {
        check(false, "empty object must decode")
    }

    suite("AppSettings: invalid window resets BOTH minutes")
    for (name, blob) in [
        ("start == end", #"{"downloadWindowStartMinute":600,"downloadWindowEndMinute":600}"#),
        ("start 1440", #"{"downloadWindowStartMinute":1440,"downloadWindowEndMinute":60}"#),
        ("end 1440", #"{"downloadWindowStartMinute":60,"downloadWindowEndMinute":1440}"#),
        ("negative start", #"{"downloadWindowStartMinute":-5,"downloadWindowEndMinute":60}"#),
        ("only start present equal to default end", #"{"downloadWindowStartMinute":240}"#),
    ] {
        if let s = decodeSettings(blob) {
            checkEqual(s.downloadWindowStartMinute, 1380, "\(name): start reset")
            checkEqual(s.downloadWindowEndMinute, 240, "\(name): end reset")
        } else {
            check(false, "\(name) must decode")
        }
    }
    if let ok = decodeSettings(#"{"downloadWindowStartMinute":60,"downloadWindowEndMinute":120}"#) {
        checkEqual(ok.downloadWindowStartMinute, 60)
        checkEqual(ok.downloadWindowEndMinute, 120)
        checkEqual(ok.downloadSchedule.window, DownloadWindow(startMinute: 60, endMinute: 120))
    }
    // The initializer applies the same rule.
    let bad = AppSettings(downloadWindowStartMinute: 300, downloadWindowEndMinute: 300)
    checkEqual(bad.downloadWindowStartMinute, 1380)
    checkEqual(bad.downloadWindowEndMinute, 240)

    suite("AppSettings: garbage types decode to defaults")
    let garbage = """
    {"downloadScheduleEnabled":"yes","downloadWindowStartMinute":"late","downloadWindowEndMinute":[1],
     "keepAwakeWhileQueued":7,"minFreeDiskGB":"lots","editorAutoLockMinutes":"x"}
    """
    if let g = decodeSettings(garbage) {
        check(g.downloadScheduleEnabled)
        checkEqual(g.downloadWindowStartMinute, 1380)
        checkEqual(g.downloadWindowEndMinute, 240)
        check(g.keepAwakeWhileQueued)
        checkEqual(g.minFreeDiskGB, 5)
        checkEqual(g.editorAutoLockMinutes, 10)
    } else {
        check(false, "garbage blob must still decode")
    }
    if let frac = decodeSettings(#"{"downloadWindowStartMinute":1380.5,"minFreeDiskGB":2.5}"#) {
        checkEqual(frac.downloadWindowStartMinute, 1380)
        checkEqual(frac.minFreeDiskGB, 5, "non-integer is garbage -> default")
    }
    if let nul = decodeSettings(#"{"downloadScheduleEnabled":null,"downloadWindowStartMinute":null,"minFreeDiskGB":null}"#) {
        check(nul.downloadScheduleEnabled)
        checkEqual(nul.downloadWindowStartMinute, 1380)
        checkEqual(nul.minFreeDiskGB, 5)
    }

    suite("AppSettings: minFreeDiskGB clamp")
    checkEqual(decodeSettings(#"{"minFreeDiskGB":0}"#)?.minFreeDiskGB, 1)
    checkEqual(decodeSettings(#"{"minFreeDiskGB":-40}"#)?.minFreeDiskGB, 1)
    checkEqual(decodeSettings(#"{"minFreeDiskGB":1}"#)?.minFreeDiskGB, 1)
    checkEqual(decodeSettings(#"{"minFreeDiskGB":500}"#)?.minFreeDiskGB, 500)
    checkEqual(decodeSettings(#"{"minFreeDiskGB":501}"#)?.minFreeDiskGB, 500)
    checkEqual(decodeSettings(#"{"minFreeDiskGB":99999}"#)?.minFreeDiskGB, 500)
    checkEqual(AppSettings(minFreeDiskGB: 9999).minFreeDiskGB, 500)
    var m = AppSettings()
    m.minFreeDiskGB = 20
    checkEqual(m.minFreeBytes, 20 * 1_073_741_824)
    m.minFreeDiskGB = 100_000   // mutated past the range after init: the computed value still clamps
    checkEqual(m.minFreeBytes, 500 * 1_073_741_824)

    suite("AppSettings: round trip")
    var custom = AppSettings(
        downloadFolderPath: "/Volumes/Media/LocalTube",
        editorAutoLockMinutes: 3,
        checkDepsOnLaunch: false,
        downloadQuality: .p480,
        knownLibraryRoots: ["/a"],
        downloadScheduleEnabled: false,
        downloadWindowStartMinute: 22 * 60 + 30,
        downloadWindowEndMinute: 5 * 60,
        keepAwakeWhileQueued: false,
        minFreeDiskGB: 25)
    custom.rememberLibraryRoot("/b")
    if let data = try? JSONEncoder().encode(custom),
       let back = try? JSONDecoder().decode(AppSettings.self, from: data) {
        check(!back.downloadScheduleEnabled)
        checkEqual(back.downloadWindowStartMinute, 22 * 60 + 30)
        checkEqual(back.downloadWindowEndMinute, 300)
        check(!back.keepAwakeWhileQueued)
        checkEqual(back.minFreeDiskGB, 25)
        checkEqual(back.downloadFolderPath, "/Volumes/Media/LocalTube")
        checkEqual(back.downloadQuality, .p480)
        checkEqual(back.editorAutoLockMinutes, 3)
        check(!back.checkDepsOnLaunch)
        checkEqual(back.knownLibraryRoots, ["/a", "/b", "/Volumes/Media/LocalTube"], "decode heals the current root into known roots")
        // Re-encode contains the new keys, and old keys keep their wire shape.
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for k in ["downloadScheduleEnabled", "downloadWindowStartMinute", "downloadWindowEndMinute",
                      "keepAwakeWhileQueued", "minFreeDiskGB", "downloadQuality", "knownLibraryRoots"] {
                check(obj[k] != nil, "encoded blob has \(k)")
            }
            checkEqual(obj["downloadQuality"] as? String, "480p")
        } else {
            check(false, "encoded blob is a JSON object")
        }
    } else {
        check(false, "round trip must succeed")
    }
    // Default settings re-encode with the schedule keys too (older builds ignore them).
    if let data = try? JSONEncoder().encode(AppSettings()),
       let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
        checkEqual(obj["downloadWindowStartMinute"] as? Int, 1380)
        checkEqual(obj["minFreeDiskGB"] as? Int, 5)
    }

    suite("AppSettings: bridge fields")
    let f = custom.downloadScheduleBridgeFields
    checkEqual(f.count, 5)
    checkEqual(f["downloadScheduleEnabled"] as? Bool, false)
    checkEqual(f["downloadWindowStartMinute"] as? Int, 1350)
    checkEqual(f["downloadWindowEndMinute"] as? Int, 300)
    checkEqual(f["keepAwakeWhileQueued"] as? Bool, false)
    checkEqual(f["minFreeDiskGB"] as? Int, 25)
    check(JSONSerialization.isValidJSONObject(f))
    checkEqual(custom.downloadSchedule, DownloadSchedule(enabled: false, window: DownloadWindow(startMinute: 1350, endMinute: 300) ?? .default))
    // A window mutated invalid after init falls back to the default in the computed schedule.
    var broken = AppSettings()
    broken.downloadWindowStartMinute = 9; broken.downloadWindowEndMinute = 9
    checkEqual(broken.downloadSchedule.window, .default)
}
