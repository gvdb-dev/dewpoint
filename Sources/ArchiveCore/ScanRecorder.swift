import Foundation

/// Records one scan of one source in the ledger as it goes: each chunk is upserted at once
/// (so it can be copied while the scan goes on), and the ids seen are kept, so that once
/// the scan has completed, `finish` marks removed only what it did not see. A scan that
/// fails or is cancelled never reaches `finish`, and so removes nothing.
final class ScanRecorder: ScanSink, @unchecked Sendable {
    private let ledger: Ledger
    private let scope: String
    private let now: @Sendable () -> Date
    private let onRecorded: @Sendable () async -> Void
    private let lock = NSLock()
    private var seen: Set<String> = []
    private var goneIDPrefixes: [String] = []
    private var seenIDPrefixes: Set<String> = []
    private var recorded = 0

    init(ledger: Ledger, scope: String, now: @escaping @Sendable () -> Date,
         onRecorded: @escaping @Sendable () async -> Void) {
        self.ledger = ledger
        self.scope = scope
        self.now = now
        self.onRecorded = onRecorded
    }

    /// Items recorded so far.
    var count: Int { lock.withLock { recorded } }

    func record(_ items: [SourceItem]) async throws {
        guard !items.isEmpty else { return }
        try ledger.recordChunk(items, scope: scope, at: now())
        lock.withLock {
            for item in items { seen.insert(item.id) }
            recorded += items.count
        }
        await onRecorded()
    }

    func gone(idPrefixes prefixes: [String]) async throws {
        lock.withLock { goneIDPrefixes += prefixes }
    }

    func seen(idPrefixes prefixes: [String]) async throws {
        lock.withLock { seenIDPrefixes.formUnion(prefixes) }
    }

    /// How many things the source found but could not list the files of (prefixes seen
    /// without items), and so left as they were.
    var leftAsTheyWere: Int { lock.withLock { seenIDPrefixes.count } }

    /// Ends a scan that completed: marks removed the scope's items it did not see that are
    /// of `kinds` (nil: any kind, for a full scan), or whose id starts with a prefix the scan
    /// said is gone. Items whose id starts with a prefix the scan said it saw are left alone.
    func finish(kinds: Set<ItemKind>?, at date: Date) throws {
        let (seen, prefixes, kept) = lock.withLock { (self.seen, goneIDPrefixes, seenIDPrefixes) }
        try ledger.finishScan(scope: scope, seen: seen, kinds: kinds, idPrefixes: prefixes,
                              seenIDPrefixes: kept.sorted(), at: date)
    }
}
