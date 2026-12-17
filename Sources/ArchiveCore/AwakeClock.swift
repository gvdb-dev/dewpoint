import Foundation

/// Counts time the Mac was awake. A reminder that waits "7 days" must not fire after a week
/// of a closed lid, so sleep intervals are subtracted.
public struct AwakeClock: Codable, Sendable, Equatable {
    private struct Interval: Codable, Sendable, Equatable {
        var start: Date
        var end: Date
    }

    private static let keepSeconds: TimeInterval = 60 * 86_400

    private var sleeps: [Interval] = []
    private var asleepSince: Date?

    public init() {}

    public mutating func didSleep(at date: Date) {
        if asleepSince == nil { asleepSince = date }
    }

    public mutating func didWake(at date: Date) {
        guard let start = asleepSince else { return }
        asleepSince = nil
        guard date > start else { return }
        sleeps.append(Interval(start: start, end: date))
        let cutoff = date.addingTimeInterval(-Self.keepSeconds)
        sleeps.removeAll { $0.end < cutoff }
    }

    /// Wall time between the two dates minus the time spent asleep. A sleep that has not
    /// ended yet counts as asleep up to `to`.
    public func awakeTime(from: Date, to: Date) -> TimeInterval {
        guard to > from else { return 0 }
        var all = sleeps
        if let asleepSince { all.append(Interval(start: asleepSince, end: .distantFuture)) }
        let asleep = all.reduce(0.0) { total, interval in
            let start = max(interval.start, from)
            let end = min(interval.end, to)
            return end > start ? total + end.timeIntervalSince(start) : total
        }
        return max(0, to.timeIntervalSince(from) - asleep)
    }
}
