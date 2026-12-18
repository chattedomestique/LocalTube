import Foundation

// saveSettings validation of the five download-schedule keys (PLAN §3.4).

func runScheduleSettingsValidatorTests() {
    let current = AppSettings()        // 23:00 - 04:00, enabled, keep awake, 5 GB
    func validate(_ payload: [String: Any], _ settings: AppSettings = AppSettings()) -> ScheduleSettingsUpdate {
        ScheduleSettingsValidator.validate(payload, current: settings)
    }

    suite("ScheduleSettingsValidator: empty and unchanged payloads are no-ops")
    do {
        checkEqual(validate([:]), ScheduleSettingsUpdate())
        checkEqual(validate(["editorAutoLockMinutes": 5, "downloadQuality": "720p"]), ScheduleSettingsUpdate())
        // The WebUI re-sends the whole settings object: the stored, valid pair changes nothing.
        let echo = validate(["downloadWindowStartMinute": 1380, "downloadWindowEndMinute": 240])
        checkEqual(echo, ScheduleSettingsUpdate())
        check(echo.toastMessage == nil)
        // JSON null (NSNull) means "not provided".
        let nulls = validate(["downloadWindowStartMinute": NSNull(), "downloadWindowEndMinute": NSNull(), "minFreeDiskGB": NSNull()])
        checkEqual(nulls, ScheduleSettingsUpdate())
    }

    suite("ScheduleSettingsValidator: a valid new window")
    do {
        let u = validate(["downloadWindowStartMinute": 22 * 60, "downloadWindowEndMinute": 5 * 60 + 30])
        checkEqual(u.windowStartMinute, 1320)
        checkEqual(u.windowEndMinute, 330)
        check(!u.windowRejected)
        check(u.toastMessage == nil)
        var s = AppSettings()
        u.apply(to: &s)
        checkEqual(s.downloadWindowStartMinute, 1320)
        checkEqual(s.downloadWindowEndMinute, 330)
        // A window that does not cross midnight, and the extremes.
        checkEqual(validate(["downloadWindowStartMinute": 0, "downloadWindowEndMinute": 1439]).windowEndMinute, 1439)
        checkEqual(validate(["downloadWindowStartMinute": 60, "downloadWindowEndMinute": 120]).windowStartMinute, 60)
        // A Double with an integral value (JS numbers) is accepted.
        checkEqual(validate(["downloadWindowStartMinute": 1320.0, "downloadWindowEndMinute": 300.0]).windowStartMinute, 1320)
    }

    suite("ScheduleSettingsValidator: invalid windows leave BOTH minutes unchanged and warn")
    do {
        let message = "Start and end time must be different."
        let cases: [(String, [String: Any])] = [
            ("start == end", ["downloadWindowStartMinute": 600, "downloadWindowEndMinute": 600]),
            ("start == end == 0", ["downloadWindowStartMinute": 0, "downloadWindowEndMinute": 0]),
            ("start too large", ["downloadWindowStartMinute": 1440, "downloadWindowEndMinute": 100]),
            ("end negative", ["downloadWindowStartMinute": 100, "downloadWindowEndMinute": -1]),
            ("start is a string", ["downloadWindowStartMinute": "1380", "downloadWindowEndMinute": 240]),
            ("end is a fraction", ["downloadWindowStartMinute": 1380, "downloadWindowEndMinute": 240.5]),
            ("end is a bool-ish array", ["downloadWindowStartMinute": 1380, "downloadWindowEndMinute": [240]]),
            ("start is NaN", ["downloadWindowStartMinute": Double.nan, "downloadWindowEndMinute": 240]),
        ]
        for (name, payload) in cases {
            let u = validate(payload)
            check(u.windowRejected, name)
            check(u.windowStartMinute == nil && u.windowEndMinute == nil, "\(name): nothing applied")
            checkEqual(u.toastMessage, message, name)
            var s = AppSettings()
            u.apply(to: &s)
            checkEqual(s.downloadWindowStartMinute, 1380, "\(name): stored start unchanged")
            checkEqual(s.downloadWindowEndMinute, 240, "\(name): stored end unchanged")
        }
        // The other settings in the same save still apply.
        let mixed = validate(["downloadWindowStartMinute": 600, "downloadWindowEndMinute": 600,
                              "downloadScheduleEnabled": false, "keepAwakeWhileQueued": false, "minFreeDiskGB": 20])
        check(mixed.windowRejected)
        var s = AppSettings()
        mixed.apply(to: &s)
        check(!s.downloadScheduleEnabled)
        check(!s.keepAwakeWhileQueued)
        checkEqual(s.minFreeDiskGB, 20)
        checkEqual(s.downloadWindowStartMinute, 1380)
    }

    suite("ScheduleSettingsValidator: only one window key sent")
    do {
        // Only the end changes: the stored start is used for the pair check.
        let u = validate(["downloadWindowEndMinute": 300])
        checkEqual(u.windowStartMinute, 1380)
        checkEqual(u.windowEndMinute, 300)
        // Only the end, equal to the stored start: rejected.
        check(validate(["downloadWindowEndMinute": 1380]).windowRejected)
        // Only the start, equal to the stored end: rejected.
        check(validate(["downloadWindowStartMinute": 240]).windowRejected)
        // Out-of-range single key.
        check(validate(["downloadWindowStartMinute": 5000]).windowRejected)
    }

    suite("ScheduleSettingsValidator: booleans")
    do {
        checkEqual(validate(["downloadScheduleEnabled": false]).scheduleEnabled, false)
        checkEqual(validate(["downloadScheduleEnabled": true]).scheduleEnabled, true)
        checkEqual(validate(["keepAwakeWhileQueued": false]).keepAwakeWhileQueued, false)
        check(validate(["downloadScheduleEnabled": "yes"]).scheduleEnabled == nil, "a string is not a Bool")
        check(validate(["keepAwakeWhileQueued": NSNull()]).keepAwakeWhileQueued == nil)
        var s = AppSettings()
        validate(["downloadScheduleEnabled": false, "keepAwakeWhileQueued": false]).apply(to: &s)
        check(!s.downloadScheduleEnabled && !s.keepAwakeWhileQueued)
    }

    suite("ScheduleSettingsValidator: minFreeDiskGB is clamped to 1...500")
    do {
        checkEqual(validate(["minFreeDiskGB": 10]).minFreeDiskGB, 10)
        checkEqual(validate(["minFreeDiskGB": 0]).minFreeDiskGB, 1)
        checkEqual(validate(["minFreeDiskGB": -50]).minFreeDiskGB, 1)
        checkEqual(validate(["minFreeDiskGB": 1]).minFreeDiskGB, 1)
        checkEqual(validate(["minFreeDiskGB": 500]).minFreeDiskGB, 500)
        checkEqual(validate(["minFreeDiskGB": 501]).minFreeDiskGB, 500)
        checkEqual(validate(["minFreeDiskGB": 1_000_000]).minFreeDiskGB, 500)
        check(validate(["minFreeDiskGB": "20"]).minFreeDiskGB == nil, "a string is ignored")
        check(validate(["minFreeDiskGB": 12.5]).minFreeDiskGB == nil, "a fraction is ignored")
        var s = AppSettings()
        validate(["minFreeDiskGB": 9999]).apply(to: &s)
        checkEqual(s.minFreeDiskGB, 500)
        checkEqual(s.minFreeBytes, 500 * 1_073_741_824)
    }

    suite("ScheduleSettingsValidator: apply never produces an invalid schedule")
    do {
        // Whatever the payload, the resulting settings keep a valid window.
        let payloads: [[String: Any]] = [
            [:], ["downloadWindowStartMinute": 600, "downloadWindowEndMinute": 600],
            ["downloadWindowStartMinute": -5, "downloadWindowEndMinute": 99999],
            ["downloadWindowStartMinute": 1, "downloadWindowEndMinute": 2],
        ]
        for p in payloads {
            var s = current
            ScheduleSettingsValidator.validate(p, current: current).apply(to: &s)
            check(DownloadWindow(startMinute: s.downloadWindowStartMinute, endMinute: s.downloadWindowEndMinute) != nil)
        }
    }
}
