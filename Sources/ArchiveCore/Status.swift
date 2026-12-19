import Foundation

/// What the menu bar shows for one destination.
public enum ArchiveStatus: Equatable, Sendable {
    /// Only once everything is copied and the destination's lists (`SHA256SUMS`, albums)
    /// are written: it is then safe to switch the destination off.
    case caughtUp(lastCopy: Date?)
    /// Everything was tried and only items that failed in this run (each listed as a
    /// problem) are left. The lists and checksums are written and copies checked, as when
    /// caught up, but it is not caught up: not safe to switch off. The failed items are tried
    /// again on the next run; attention only once one needs a look (`ItemProblem.needsLook`).
    case copiedAllBut(failed: Int, lastCopy: Date?)
    /// Scanning the sources for new files, or (in a full run) checking every copy is still
    /// at the destination. Not yet known to be caught up.
    case checking
    /// `remaining` counts the items known to be pending; `soFar` while a scan may still find more.
    case copying(remaining: Int, eta: TimeInterval?, soFar: Bool = false)
    /// The destination is away (NAS off). Quiet: nothing for the user to do.
    case waiting(lastSeen: Date?)
    case pausedLowDisk(free: Int64)
    /// User-facing English text saying what to do.
    case needsAttention(String)
}

/// How complete one destination's copy is, shown beside its `ArchiveStatus`.
public struct DestinationReport: Equatable, Sendable {
    /// One per source scope, sorted by scope.
    public var scopeCounts: [ScopeCount]
    /// Copies not checked in the last 30 days (or never).
    public var auditDue: Int
    /// Items with a problem; `Ledger.problems(for:)` lists them.
    public var problemCount: Int
    /// Why `SHA256SUMS` could not be written at the last try, if it could not.
    public var checksumsError: String?

    public init(scopeCounts: [ScopeCount], auditDue: Int, problemCount: Int, checksumsError: String? = nil) {
        self.scopeCounts = scopeCounts
        self.auditDue = auditDue
        self.problemCount = problemCount
        self.checksumsError = checksumsError
    }
}

/// One source's items, as its latest scan saw them, and how many of those have a verified
/// copy of their current version at a destination.
public struct ScopeCount: Equatable, Sendable {
    public var scope: String
    public var total: Int
    public var verified: Int

    public init(scope: String, total: Int, verified: Int) {
        self.scope = scope
        self.total = total
        self.verified = verified
    }

    /// "12,345 of 12,345 copied and verified". The same on every Mac, whatever its region.
    public var summary: String {
        "\(Self.grouped(verified)) of \(Self.grouped(total)) copied and verified"
    }

    /// Where a source comes when sources are listed: Photos, then iCloud Drive, then folders.
    public static func sourceRank(_ scope: String) -> Int {
        if scope == "photos" { return 0 }
        if scope == "drive" { return 1 }
        return 2
    }

    /// Counts as they are listed: Photos, then iCloud Drive, then folders by name.
    public static func inSourceOrder(_ counts: [ScopeCount]) -> [ScopeCount] {
        counts.sorted { a, b in
            let (ra, rb) = (sourceRank(a.scope), sourceRank(b.scope))
            return ra != rb ? ra < rb : a.scope < b.scope
        }
    }

    /// The share of every source's items copied and verified, or nil when there is nothing
    /// to copy (an empty source isn't 0% done).
    public static func completion(_ counts: [ScopeCount]) -> Double? {
        let total = counts.reduce(0) { $0 + $1.total }
        guard total > 0 else { return nil }
        return Double(counts.reduce(0) { $0 + $1.verified }) / Double(total)
    }

    public static func grouped(_ n: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        // en_US_POSIX does not group digits by itself.
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        return formatter.string(from: NSNumber(value: n)) ?? String(n)
    }
}

/// An item that could not be copied to a destination, or whose copy there failed a check.
public struct ItemProblem: Equatable, Sendable {
    public var name: String
    public var scope: String
    /// Short English text saying what went wrong.
    public var reason: String
    public var when: Date
    /// Which item, for `Ledger.dismissProblem`.
    public var itemID: String
    public var kind: ItemKind
    /// Still in its source (so tried again on the next run), or gone from it.
    public var inSource: Bool
    public var attention: Attention
    /// Not just tried again by itself.
    public var needsLook: Bool { attention != .none }

    /// Why a problem needs a look. The numbers are only used within one query.
    public enum Attention: Int, Equatable, Sendable {
        /// It doesn't: the item is tried again by itself.
        case none = 0
        /// The copy at the destination is bad, missing or can't be read.
        case badCopy = 1
        /// Gone from its source and never copied, so it isn't tried again.
        case gone = 2
        /// Trying again won't help until the user does something: the destination is full.
        case needsUser = 3
        /// It has failed several times, over a day or more.
        case keepsFailing = 4
    }

    public init(name: String, scope: String, reason: String, when: Date, itemID: String, kind: ItemKind,
                inSource: Bool = true, attention: Attention = .keepsFailing) {
        self.attention = attention
        self.inSource = inSource
        self.name = name
        self.scope = scope
        self.reason = reason
        self.when = when
        self.itemID = itemID
        self.kind = kind
    }
}
