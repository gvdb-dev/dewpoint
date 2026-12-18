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

extension DestinationProblem {
    /// A bookmark that didn't resolve at all. Only the clear cases need the folder chosen
    /// again: data that isn't a bookmark, or a folder on a disk of this Mac's that is
    /// plugged in (the same disk) while the folder isn't there. Anything else, a NAS above
    /// all (switched off, or a share that can't be mounted now), is away, as before: a
    /// failure to resolve can't tell a NAS that is off from a folder deleted on it.
    public static func unresolved(_ bookmark: Data, error: Error) -> DestinationProblem {
        let ns = error as NSError
        guard ns.domain == NSCocoaErrorDomain else { return .away }
        let stored = URL.resourceValues(forKeys: [.volumeURLKey, .volumeUUIDStringKey, .volumeIsLocalKey],
                                        fromBookmarkData: bookmark)
        switch ns.code {
        case CocoaError.fileReadCorruptFile.rawValue:
            // Not even what it stores can be read: the data itself is damaged.
            return stored == nil ? .stale : .away
        case CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue:
            guard let stored, stored.volumeIsLocal == true, let volume = stored.volume,
                  let uuid = stored.volumeUUIDString,
                  (try? volume.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString == uuid
            else { return .away }
            return .stale
        default:
            return .away
        }
    }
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
