import Foundation

public enum Reminder: Equatable, Sendable {
    case notSeen(destination: String, days: Int, newItems: Int, newBytes: Int64)
    case caughtUp(destination: String)

    public var text: String {
        switch self {
        case let .notSeen(destination, days, newItems, newBytes):
            let size = ByteCountFormatter.string(fromByteCount: newBytes, countStyle: .file)
            let dayText = days == 1 ? "1 day" : "\(days) days"
            let itemText = newItems == 1 ? "1 new item" : "\(newItems) new items"
            let verb = newItems == 1 ? "is" : "are"
            return "\(destination) not seen for \(dayText). \(itemText) (\(size)) \(verb) only in iCloud."
        case let .caughtUp(destination):
            return "\(destination) is caught up. Safe to switch off."
        }
    }
}

public enum Reminders {
    private static let day: TimeInterval = 86_400

    /// A "not seen" reminder when the destination has been away for `days` awake days, there
    /// is something waiting for it, and none was shown in the last awake day.
    public static func due(lastSeen: Date?, firstAdded: Date, clock: AwakeClock, days: Int, now: Date,
                           pending: LedgerStats, destinationName: String, lastReminded: Date?) -> Reminder? {
        guard pending.pending > 0 else { return nil }
        let since = lastSeen ?? firstAdded
        guard clock.awakeTime(from: since, to: now) >= Double(days) * day else { return nil }
        if let lastReminded, clock.awakeTime(from: lastReminded, to: now) < day { return nil }
        return .notSeen(destination: destinationName, days: days,
                        newItems: pending.pending, newBytes: pending.pendingBytes)
    }

    /// The destinations a "not seen" reminder may be due for: those copied to that aren't
    /// there now. Without Pro that is the first destination only; the others are left alone.
    public static func candidates(_ destinations: [Destination], isPro: Bool,
                                  present: Set<DestinationID>) -> [Destination] {
        ProLimits.usableDestinations(destinations, isPro: isPro).filter { !present.contains($0.id) }
    }

    public static func caughtUp(destinationName: String) -> Reminder {
        .caughtUp(destination: destinationName)
    }

    /// Once per run that copied something and ended with nothing left to copy.
    public static func caughtUpDue(copiedThisRun: Int, pendingAfter: Int) -> Bool {
        copiedThisRun > 0 && pendingAfter == 0
    }
}
