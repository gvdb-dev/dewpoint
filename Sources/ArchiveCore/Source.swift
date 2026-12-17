import Foundation

/// Somewhere items come from: Photos, iCloud Drive or a chosen folder.
public protocol Source: Sendable {
    /// The kinds this source produces. A scan replaces what the ledger knows about these kinds.
    var kinds: Set<ItemKind> { get }
    /// The user's name for a chosen folder; nil for Photos and iCloud Drive.
    var folderName: String? { get }
    /// Which source an item belongs to, unique among sources: "photos" for Photos, "drive"
    /// for iCloud Drive, "folder:<folderName>" for a chosen folder. Items carry it, a scan
    /// replaces only the ledger's items of this scope, and the engine routes by it.
    var scope: String { get }
    func scan() async throws -> [SourceItem]
    /// Hands the item's current content to `sink`, in order, in one or more chunks. Errors
    /// thrown by the sink must end the export and be thrown from it.
    func export(_ item: SourceItem, into sink: ByteSink) async throws
    /// Gives a cloud file back after copying (succeeded or not). A no-op for Photos.
    func release(_ item: SourceItem) async
}

/// Where a source puts an item's bytes. Writes may come from any thread, one at a time,
/// in the order the bytes belong in the file.
public protocol ByteSink: Sendable {
    func write(_ data: Data) throws
}

public enum SourceError: Error, Equatable {
    case accessDenied(String)
    case gone(String)
}

/// A source that knows albums (Photos). After each run that ends caught up, the engine
/// writes one list per album to `Albums/<album>.txt`: the archive path of each copied item, one per line.
public protocol AlbumListing: Sendable {
    /// Album title -> ids of `.photo` items, titles unique.
    func albumLists() async -> [String: [String]]
}
