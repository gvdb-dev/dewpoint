import Foundation

public enum Reminder: Equatable, Sendable {
    case notSeen(destination: String, days: Int, newItems: Int, newBytes: Int64)
    /// For a destination checked but not copied to (without Pro): nothing new is waiting
    /// for it, but what is already there goes unchecked while it is away.
    case notSeenCheckOnly(destination: String, days: Int)
    case caughtUp(destination: String)

    public var text: String {
        switch self {
        case let .notSeen(destination, days, newItems, newBytes):
            let size = ByteCountFormatter.string(fromByteCount: newBytes, countStyle: .file)
            let dayText = days == 1 ? "1 day" : "\(days) days"
            let itemText = newItems == 1 ? "1 new item" : "\(newItems) new items"
            let verb = newItems == 1 ? "is" : "are"
            return "\(destination) not seen for \(dayText). \(itemText) (\(size)) \(verb) only in iCloud."
        case let .notSeenCheckOnly(destination, days):
            let dayText = days == 1 ? "1 day" : "\(days) days"
            return "\(destination) hasn't been seen for \(dayText). Files already there haven't been checked since."
        case let .caughtUp(destination):
            return "\(destination) is caught up. Safe to switch off."
        }
    }
}

public enum Reminders {
    private static let day: TimeInterval = 86_400

    /// A "not seen" reminder when the destination has been away for `days` awake days, there
    /// is something waiting for it, and none was shown in the last awake day. A `checkOnly`
    /// destination (not copied to without Pro) has nothing waiting for it: it is reminded of
    /// when it holds copies, which go unchecked, and new items are never counted.
    public static func due(lastSeen: Date?, firstAdded: Date, clock: AwakeClock, days: Int, now: Date,
                           pending: LedgerStats, destinationName: String, lastReminded: Date?,
                           checkOnly: Bool = false) -> Reminder? {
        guard checkOnly ? pending.copied > 0 : pending.pending > 0 else { return nil }
        let since = lastSeen ?? firstAdded
        guard clock.awakeTime(from: since, to: now) >= Double(days) * day else { return nil }
        if let lastReminded, clock.awakeTime(from: lastReminded, to: now) < day { return nil }
        if checkOnly { return .notSeenCheckOnly(destination: destinationName, days: days) }
        return .notSeen(destination: destinationName, days: days,
                        newItems: pending.pending, newBytes: pending.pendingBytes)
    }

    public static func caughtUp(destinationName: String) -> Reminder {
        .caughtUp(destination: destinationName)
    }

    /// Once per run that copied something and ended with nothing left to copy.
    public static func caughtUpDue(copiedThisRun: Int, pendingAfter: Int) -> Bool {
        copiedThisRun > 0 && pendingAfter == 0
    }
}
