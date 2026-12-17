import Foundation

/// Somewhere items come from: Photos, iCloud Drive or a chosen folder.
public protocol Source: Sendable {
    /// The kinds this source produces. A full scan replaces what the ledger knows about these kinds.
    var kinds: Set<ItemKind> { get }
    /// The user's name for a chosen folder; nil for Photos and iCloud Drive.
    var folderName: String? { get }
    /// Which source an item belongs to, unique among sources: "photos" for Photos, "drive"
    /// for iCloud Drive, "folder:<folderName>" for a chosen folder. Items carry it, a scan
    /// replaces only the ledger's items of this scope, and the engine routes by it.
    var scope: String { get }
    /// A full scan: hands every item the source has to `sink`, in chunks, as they are found
    /// (Photos newest first). Returns only once every item has been handed over; an item
    /// not handed over by then is taken to be gone from the source. Throws if the scan
    /// could not finish, and must stop soon after its task is cancelled.
    func scan(into sink: ScanSink) async throws
    /// Hands the item's current content to `sink`, in order, in one or more chunks. Errors
    /// thrown by the sink must end the export and be thrown from it.
    func export(_ item: SourceItem, into sink: ByteSink) async throws
    /// Gives a cloud file back after copying (succeeded or not). A no-op for Photos.
    func release(_ item: SourceItem) async
}

/// Where a scan puts what it finds. Calls come one at a time, in order.
public protocol ScanSink: Sendable {
    /// Inserts or updates these items in the ledger at once, so they can be copied while the
    /// scan goes on. Never marks anything removed.
    func record(_ items: [SourceItem]) async throws
    /// For a scan of changes only: every item of this source whose id starts with one of
    /// `prefixes`, and that the scan does not record, is gone. Applied only once the scan
    /// has finished without error or cancellation.
    func gone(idPrefixes prefixes: [String]) async throws
    /// Every item of this source whose id starts with one of `prefixes` counts as seen by
    /// this scan though it was not recorded, so it is left as it is: marked gone neither by
    /// a full scan nor through `gone`. For something the source found but could not list
    /// the files of this time (a Photos asset whose resources came back empty).
    func seen(idPrefixes prefixes: [String]) async throws
}

/// A source that can also report only what changed since an earlier point (Photos). The
/// engine keeps the point (a change token) in the ledger, takes it before each scan, and
/// does a full scan when there is none, when it can't be used, on "Check everything" and
/// at least once every `Engine.fullScanInterval`.
public protocol ChangeTracking: Source {
    /// The library's position now, as data to keep; nil if it can't be had. Taken before a
    /// scan, so a change made during the scan is reported again by the next one.
    func changeToken() async -> Data?
    /// Records what changed since `token`: changed items through `sink.record`, and what
    /// is gone through `sink.gone`. Throws `ChangesUnavailable` if the token can't be used
    /// (expired or invalid), before recording anything. Returns the kinds it scanned in full.
    func scanChanges(since token: Data, into sink: ScanSink) async throws -> ScanSummary
}

/// How many items a source hands to a `ScanSink` at a time.
public enum ScanChunk {
    public static let size = 500
}

/// What a scan of changes only covered.
public struct ScanSummary: Equatable, Sendable {
    /// Kinds the scan read in full (Shared Albums, whose changes aren't reported): items of
    /// these kinds that it did not record are gone, as after a full scan.
    public var completeKinds: Set<ItemKind>

    public init(completeKinds: Set<ItemKind> = []) {
        self.completeKinds = completeKinds
    }
}

/// The change token can't be used (expired, invalid, or the history is unavailable).
public struct ChangesUnavailable: Error, Equatable {
    public var reason: String
    public init(_ reason: String) { self.reason = reason }
}

extension Source {
    /// Every item of one full scan, in the order found. For tests and small callers.
    public func scan() async throws -> [SourceItem] {
        let collector = CollectingSink()
        try await scan(into: collector)
        return collector.items
    }
}

/// Collects what a scan records.
final class CollectingSink: ScanSink, @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [SourceItem] = []
    var items: [SourceItem] { lock.withLock { collected } }
    func record(_ items: [SourceItem]) async throws { lock.withLock { collected += items } }
    func gone(idPrefixes prefixes: [String]) async throws {}
    func seen(idPrefixes prefixes: [String]) async throws {}
}

/// Where a source puts an item's bytes. Writes may come from any thread, one at a time,
/// in the order the bytes belong in the file.
public protocol ByteSink: Sendable {
    func write(_ data: Data) throws
}

public enum SourceError: Error, Equatable {
    case accessDenied(String)
    /// Access to only some of it (Photos "limited"): not scanned, since what it can't see
    /// would look deleted.
    case accessLimited(String)
    case gone(String)
}

/// A source that knows albums (Photos). After each run that ends caught up, the engine
/// writes one list per album to `Albums/<album>.txt`: the archive path of each copied item, one per line.
public protocol AlbumListing: Sendable {
    /// Album title -> ids of `.photo` items, titles unique.
    func albumLists() async -> [String: [String]]
}
