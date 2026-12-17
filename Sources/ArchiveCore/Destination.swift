import Foundation

/// A folder on a NAS (or any volume) that items are copied to.
public struct Destination: Codable, Identifiable, Sendable {
    public let id: DestinationID
    public var name: String
    /// Security-scoped bookmark to the chosen folder.
    public var bookmark: Data

    public init(id: DestinationID, name: String, bookmark: Data) {
        self.id = id
        self.name = name
        self.bookmark = bookmark
    }
}

public enum DestinationProblem: Error, Equatable {
    /// Not there right now (the NAS is switched off). Not a problem to report.
    case away
    /// The bookmark no longer resolves to the folder; the user must choose it again.
    case stale
    case accessDenied
}

/// Turns a destination into a folder URL that can be written to right now.
///
/// Contract for real implementations: resolving the bookmark is not proof the destination
/// is there. When a NAS is switched off, macOS keeps the SMB share listed as mounted, the
/// bookmark resolves at once and `checkResourceIsReachable` says true, yet writes fail with
/// ETIMEDOUT. So an implementation must prove presence by writing and deleting a small probe
/// file under a timeout, and return `.away` if that does not succeed in time.
public protocol DestinationResolver: Sendable {
    func resolve(_ d: Destination) async -> Result<URL, DestinationProblem>
}
