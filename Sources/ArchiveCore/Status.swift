import Foundation

/// What the menu bar shows for one destination.
public enum ArchiveStatus: Equatable, Sendable {
    case caughtUp(lastCopy: Date?)
    case copying(remaining: Int, eta: TimeInterval?)
    /// The destination is away (NAS off). Quiet: nothing for the user to do.
    case waiting(lastSeen: Date?)
    case pausedLowDisk(free: Int64)
    /// User-facing English text saying what to do.
    case needsAttention(String)
}
