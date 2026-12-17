import Foundation

/// Somewhere items come from: Photos, iCloud Drive or a chosen folder.
public protocol Source: Sendable {
    /// The kinds this source produces. A scan replaces what the ledger knows about these kinds.
    var kinds: Set<ItemKind> { get }
    /// The user's name for a chosen folder; nil for Photos and iCloud Drive.
    var folderName: String? { get }
    func scan() async throws -> [SourceItem]
    /// Writes the item's current content to `url`.
    func export(_ item: SourceItem, to url: URL) async throws
    /// Gives a cloud file back after copying (succeeded or not). A no-op for Photos.
    func release(_ item: SourceItem) async
}

public enum SourceError: Error, Equatable {
    case accessDenied(String)
    case gone(String)
}
