import Foundation

/// What the menu bar icon shows, for all destinations together.
public enum OverallState: Equatable, Sendable {
    /// No destination yet.
    case notSetUp
    /// Every destination that is there is caught up.
    case caughtUp
    case copying
    /// Nothing is there, a destination has not been checked yet, or copying is paused.
    case waiting
    case needsAttention
}

/// The words the menu uses. English, and the same on every Mac whatever its region.
public enum StatusWords {
    public static let caughtUp = "Caught up. Safe to switch off."
    public static let checking = "Checking for new files\u{2026}"

    /// One destination's status. `lastSeen` is when the app last saw the destination, which
    /// it remembers across launches; the later of it and the status's own date is shown.
    /// `needsLook` false when none of the destination's problems needs a look: what failed is
    /// only tried again.
    public static func text(_ status: ArchiveStatus, destination: String, lastSeen: Date? = nil, now: Date,
                            needsLook: Bool = true) -> String {
        switch status {
        case .caughtUp:
            return caughtUp
        case let .copiedAllBut(failed, _):
            // Only items still in a source are pending, so a dismissed one is tried again.
            return "Copied all but \(ScopeCount.grouped(failed))."
                + (needsLook ? " See Problems." : failed == 1 ? " It'll be tried again." : " They'll be tried again.")
        case .checking:
            return checking
        case let .copying(remaining, eta, soFar):
            guard remaining > 0 else { return "Copying" }
            let left = "Copying, \(ScopeCount.grouped(remaining)) left" + (soFar ? " so far" : "")
            return eta.map { "\(left), \(timeLeft($0))" } ?? left
        case let .waiting(seen):
            let latest = [seen, lastSeen].compactMap { $0 }.max()
            guard let latest else { return "Waiting for \(destination), not seen yet" }
            return "Waiting for \(destination), last seen \(ago(latest, now: now))"
        case let .pausedLowDisk(free):
            let gigabytes = free / 1_000_000_000
            return gigabytes < 1 ? "Paused: Mac has under 1 GB free" : "Paused: Mac has \(gigabytes) GB free"
        case let .needsAttention(text):
            return text
        }
    }

    /// "about 20 min", "about 5 hours", "about 3 days".
    public static func timeLeft(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        if minutes < 60 { return "about \(minutes) min" }
        let hours = Int(seconds / 3600)
        if hours < 48 { return hours == 1 ? "about 1 hour" : "about \(hours) hours" }
        return "about \(Int(seconds / 86_400)) days"
    }

    /// How long something took, for the log: "40 s", "6 min 40 s", "2 h 5 min".
    public static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total) s" }
        if total < 3600 { return "\(total / 60) min \(total % 60) s" }
        return "\(total / 3600) h \(total % 3600 / 60) min"
    }

    /// "just now", "5 min ago", "2 hours ago", "3 days ago".
    public static func ago(_ date: Date, now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        if seconds < 86_400 {
            let hours = Int(seconds / 3600)
            return hours == 1 ? "1 hour ago" : "\(hours) hours ago"
        }
        let days = Int(seconds / 86_400)
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }

    /// What a source scope is called in the menu.
    public static func scopeName(_ scope: String) -> String {
        if scope == "photos" { return "Photos" }
        if scope == "drive" { return "iCloud Drive" }
        if scope.hasPrefix("folder:") { return String(scope.dropFirst("folder:".count)) }
        return scope
    }

    public static func problems(_ count: Int) -> String {
        count == 1 ? "1 problem" : "\(ScopeCount.grouped(count)) problems"
    }

    /// Files that failed and are only tried again: nothing for the user to do.
    public static func toTryAgain(_ count: Int) -> String {
        count == 1 ? "1 file to try again" : "\(ScopeCount.grouped(count)) files to try again"
    }

    public static func auditDue(_ count: Int) -> String {
        count == 1 ? "1 copy due a re-check" : "\(ScopeCount.grouped(count)) copies due a re-check"
    }

    public static func checksumsError(_ reason: String) -> String {
        "Checksum file couldn't be written: \(reason)"
    }

    // Attention texts with a fix in reach (see `DisplayRules.fixes`).

    public static let photosAccessOff = "Photos access is off. Turn it on in System Settings."
    public static let photosAccessLimited = "Photos access is limited to some photos. Allow full access in System Settings."

    /// A source folder (or iCloud Drive) that can't be read.
    public static func cantRead(_ name: String) -> String { "Can't read \(name)." }

    /// A source folder that isn't there.
    public static func sourceGone(_ scope: String) -> String {
        "\(scopeName(scope)) can't be found. Was it moved or renamed?"
    }

    public static func chooseAgain(_ destination: String) -> String { "Choose the folder on \(destination) again" }

    public static func cantBeChecked(_ destination: String) -> String {
        "\(destination) can't be checked after copying, so DewPoint won't copy to it. Try a different share."
    }

    /// "37%": never 100% until every item is, so a near-complete copy shows 99%.
    public static func percent(_ fraction: Double) -> String {
        if fraction >= 1 { return "100%" }
        return "\(min(99, max(0, Int((fraction * 100).rounded(.down)))))%"
    }

    /// "Last checked 5 min ago", from the end of the last run that reached the destination.
    public static func lastChecked(_ date: Date?, now: Date) -> String {
        guard let date else { return "Not checked yet" }
        return "Last checked \(ago(date, now: now))"
    }

    /// Attention first (also for any problem that needs a look: `hasProblems`), then copying or
    /// checking; caught up only when every destination that is there is caught up and the rest
    /// are away. With only files to try again left, it waits.
    public static func overall(_ statuses: [ArchiveStatus?], hasProblems: Bool) -> OverallState {
        if statuses.isEmpty { return .notSetUp }
        if hasProblems { return .needsAttention }
        var anyCaughtUp = false
        var allCaughtUpOrAway = true
        var anyCopying = false
        for status in statuses {
            switch status {
            case .needsAttention: return .needsAttention
            case .copying, .checking: anyCopying = true; allCaughtUpOrAway = false
            case .caughtUp: anyCaughtUp = true
            case .waiting: break
            case .copiedAllBut, .pausedLowDisk, nil: allCaughtUpOrAway = false
            }
        }
        if anyCopying { return .copying }
        return anyCaughtUp && allCaughtUpOrAway ? .caughtUp : .waiting
    }
}
