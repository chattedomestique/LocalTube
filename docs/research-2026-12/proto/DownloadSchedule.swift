import Foundation

/// Daily wall-clock window [startMinute, endMinute) in LOCAL time, may cross midnight.
struct DownloadWindow: Equatable, Sendable {
    static let minutesPerDay = 1440
    static let `default` = DownloadWindow(uncheckedStart: 23 * 60, end: 4 * 60)
    let startMinute: Int
    let endMinute: Int

    private init(uncheckedStart: Int, end: Int) { startMinute = uncheckedStart; endMinute = end }

    /// nil when out of range or start == end (empty/ambiguous).
    init?(startMinute: Int, endMinute: Int) {
        guard (0..<Self.minutesPerDay).contains(startMinute),
              (0..<Self.minutesPerDay).contains(endMinute),
              startMinute != endMinute else { return nil }
        self.startMinute = startMinute; self.endMinute = endMinute
    }

    var crossesMidnight: Bool { startMinute > endMinute }

    private static func minuteOfDay(_ date: Date, _ cal: Calendar) -> Int {
        let c = cal.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    func isOpen(at date: Date, calendar: Calendar) -> Bool {
        let m = Self.minuteOfDay(date, calendar)
        return crossesMidnight ? (m >= startMinute || m < endMinute)
                               : (m >= startMinute && m < endMinute)
    }

    private func next(minute: Int, after date: Date, calendar: Calendar) -> Date? {
        let comps = DateComponents(hour: minute / 60, minute: minute % 60, second: 0)
        return calendar.nextDate(after: date, matching: comps,
                                 matchingPolicy: .nextTime,
                                 repeatedTimePolicy: .first,
                                 direction: .forward)
    }

    func nextOpen(after date: Date, calendar: Calendar) -> Date? { next(minute: startMinute, after: date, calendar: calendar) }
    func nextClose(after date: Date, calendar: Calendar) -> Date? { next(minute: endMinute, after: date, calendar: calendar) }
}
