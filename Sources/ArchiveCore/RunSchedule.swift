import Foundation

/// When DewPoint copies by itself. A destination that appears is copied to at once,
/// whatever the schedule, unless the schedule is manual.
public enum RunSchedule: Codable, Hashable, Sendable {
    case manual
    case hourly
    case everySixHours
    /// Once a day at this local time.
    case daily(hour: Int, minute: Int)

    public var runsOnItsOwn: Bool { self != .manual }

    /// When the next run is due: in the past if one is overdue (the Mac was asleep), now if
    /// none has run yet, nil if runs are manual. A last run in the future (the clock was
    /// put back) counts as now.
    public func nextRun(after lastRun: Date?, now: Date, calendar: Calendar = .current) -> Date? {
        let last = lastRun.map { min($0, now) }
        switch self {
        case .manual:
            return nil
        case .hourly:
            return last.map { $0.addingTimeInterval(3600) } ?? now
        case .everySixHours:
            return last.map { $0.addingTimeInterval(6 * 3600) } ?? now
        case let .daily(hour, minute):
            return calendar.nextDate(after: last ?? now, matching: DateComponents(hour: hour, minute: minute, second: 0),
                                     matchingPolicy: .nextTime)
        }
    }

    public func isDue(lastRun: Date?, now: Date, calendar: Calendar = .current) -> Bool {
        guard let next = nextRun(after: lastRun, now: now, calendar: calendar) else { return false }
        return next <= now
    }
}
