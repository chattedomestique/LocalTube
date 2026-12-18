import Foundation

// MARK: - Schedule settings validation (PLAN §3.4)
//
// JS writes the five download-schedule settings through the existing
// `saveSettings` message. The payload is untrusted, so Swift validates before
// anything reaches `AppSettings`:
//
//   downloadScheduleEnabled     Bool
//   downloadWindowStartMinute   Int  \  both must be Int, both in 0..<1440 and
//   downloadWindowEndMinute     Int  /  different, otherwise BOTH are ignored
//                                       (schedule unchanged) and the parent is
//                                       told "Start and end time must be different."
//   keepAwakeWhileQueued        Bool
//   minFreeDiskGB               Int  clamped to 1...500
//
// The WebUI sends its whole settings object on every save, so an unchanged,
// valid pair is a no-op and a window key that is absent (or JSON null) keeps
// the stored value. Pure: unit-tested on Linux.

struct ScheduleSettingsUpdate: Equatable, Sendable {
    var scheduleEnabled: Bool?
    var windowStartMinute: Int?
    var windowEndMinute: Int?
    var keepAwakeWhileQueued: Bool?
    var minFreeDiskGB: Int?
    /// The payload carried a window the app refused; both minutes were ignored.
    var windowRejected = false

    static let invalidWindowMessage = "Start and end time must be different."

    /// Toast text for the parent, or nil when everything was accepted.
    var toastMessage: String? { windowRejected ? Self.invalidWindowMessage : nil }

    /// Writes the accepted values into `settings` (the rest is untouched).
    func apply(to settings: inout AppSettings) {
        if let scheduleEnabled { settings.downloadScheduleEnabled = scheduleEnabled }
        if let windowStartMinute, let windowEndMinute {
            settings.downloadWindowStartMinute = windowStartMinute
            settings.downloadWindowEndMinute = windowEndMinute
        }
        if let keepAwakeWhileQueued { settings.keepAwakeWhileQueued = keepAwakeWhileQueued }
        if let minFreeDiskGB { settings.minFreeDiskGB = minFreeDiskGB }
    }
}

enum ScheduleSettingsValidator {

    static func validate(_ payload: [String: Any], current: AppSettings) -> ScheduleSettingsUpdate {
        var update = ScheduleSettingsUpdate()

        if let enabled = bool(payload["downloadScheduleEnabled"]) {
            update.scheduleEnabled = enabled
        }
        if let keepAwake = bool(payload["keepAwakeWhileQueued"]) {
            update.keepAwakeWhileQueued = keepAwake
        }
        if let raw = present(payload["minFreeDiskGB"]), let gb = int(raw) {
            let range = AppSettings.minFreeDiskGBRange
            update.minFreeDiskGB = min(max(gb, range.lowerBound), range.upperBound)
        }

        // The window is validated as a PAIR.
        let rawStart = present(payload["downloadWindowStartMinute"])
        let rawEnd = present(payload["downloadWindowEndMinute"])
        if rawStart != nil || rawEnd != nil {
            let start: Int? = rawStart == nil ? current.downloadWindowStartMinute : int(rawStart)
            let end: Int? = rawEnd == nil ? current.downloadWindowEndMinute : int(rawEnd)
            if let start, let end, DownloadWindow(startMinute: start, endMinute: end) != nil {
                if start != current.downloadWindowStartMinute || end != current.downloadWindowEndMinute {
                    update.windowStartMinute = start
                    update.windowEndMinute = end
                }
            } else {
                update.windowRejected = true
            }
        }
        return update
    }

    // MARK: Tolerant scalar readers

    /// nil for a missing key and for JSON null (`NSNull`), which both mean
    /// "not provided".
    private static func present(_ value: Any?) -> Any? {
        guard let value, !(value is NSNull) else { return nil }
        return value
    }

    private static func bool(_ value: Any?) -> Bool? {
        guard let value = present(value) else { return nil }
        return value as? Bool
    }

    /// An integral number. Fractions, strings and out-of-range doubles are
    /// not integers. (On Apple platforms a JS number arrives as `NSNumber`,
    /// which bridges to `Int` only when the value is integral.)
    private static func int(_ value: Any?) -> Int? {
        guard let value = present(value) else { return nil }
        if let i = value as? Int { return i }
        if let d = value as? Double, d.isFinite, d == d.rounded(), abs(d) < 1_000_000_000 {
            return Int(d)
        }
        return nil
    }
}
