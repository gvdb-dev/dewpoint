import Foundation
@testable import ArchiveCore

/// A value guarded by a lock, for fakes shared between the test and the engine.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
    @discardableResult
    func update<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}

/// Flips the first byte of the file, as a disk that returns other bytes than it was given.
func flipFirstByte(_ url: URL) throws {
    let handle = try FileHandle(forUpdating: url)
    defer { try? handle.close() }
    let first = try handle.read(upToCount: 1) ?? Data()
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: Data([(first.first ?? 0) ^ 0xFF]))
    try handle.synchronize()
}

/// In-memory items. Export hands over `size` bytes (fewer for ids in `shortWrites`),
/// runs `beforeExport` first, and records call order and overlap.
final class FakeSource: Source, @unchecked Sendable {
    let kinds: Set<ItemKind>
    let folderName: String?
    let scope: String
    let items: Locked<[SourceItem]>
    let scanError = Locked<Error?>(nil)
    let scanDelay = Locked<Duration?>(nil)
    let onScan = Locked<(@Sendable () -> Void)?>(nil)
    let shortWrites = Locked<Set<String>>([])
    /// Bytes to write instead of `size`, by id (Shared Album photos report size 0).
    let actualSizes = Locked<[String: Int]>([:])
    let beforeExport = Locked<(@Sendable (SourceItem) throws -> Void)?>(nil)
    let duringExport = Locked<(@Sendable (SourceItem) async -> Void)?>(nil)
    /// Export goes on to the end even if its task is cancelled, as a copy that was already
    /// past its last cancellation check does.
    let exportIgnoresCancellation = Locked(false)
    let exported = Locked<[String]>([])
    let released = Locked<[String]>([])
    let maxConcurrent = Locked(0)
    private let active = Locked(0)

    init(kinds: Set<ItemKind> = [.photo], folderName: String? = nil, scope: String = "photos",
         items: [SourceItem] = []) {
        self.kinds = kinds
        self.folderName = folderName
        self.scope = scope
        self.items = Locked(items)
    }

    /// Items per chunk handed to the sink; `ScanChunk.size` unless a test sets it.
    let chunkSize = Locked(ScanChunk.size)
    /// Runs after each chunk is recorded, before the next (or before the scan ends).
    let afterChunk = Locked<(@Sendable (Int) async throws -> Void)?>(nil)
    /// Thrown after this many chunks have been recorded, if set.
    let failAfterChunks = Locked<(count: Int, error: Error)?>(nil)
    /// Full scans started.
    let fullScans = Locked(0)

    /// Awaited at the start of each full scan, before anything is handed over.
    let beforeHanding = Locked<(@Sendable () async throws -> Void)?>(nil)

    func scan(into sink: ScanSink) async throws {
        fullScans.update { $0 += 1 }
        onScan.get()?()
        if let delay = scanDelay.get() { try await Task.sleep(for: delay) }
        try await beforeHanding.get()?()
        if let error = scanError.get() { throw error }
        try await hand(items.get(), to: sink)
    }

    /// Hands `all` over in chunks of `chunkSize`, in order.
    func hand(_ all: [SourceItem], to sink: ScanSink) async throws {
        let size = max(1, chunkSize.get())
        var start = 0
        var chunks = 0
        while start < all.count {
            try Task.checkCancellation()
            try await sink.record(Array(all[start..<min(start + size, all.count)]))
            start += size
            chunks += 1
            if let fail = failAfterChunks.get(), chunks >= fail.count { throw fail.error }
            try await afterChunk.get()?(chunks)
        }
    }

    func export(_ item: SourceItem, into sink: ByteSink) async throws {
        let now = active.update { n -> Int in n += 1; return n }
        maxConcurrent.update { $0 = max($0, now) }
        defer { active.update { $0 -= 1 } }
        exported.update { $0.append(item.id) }
        try beforeExport.get()?(item)
        await duringExport.get()?(item)
        if !exportIgnoresCancellation.get() { try await Task.sleep(for: .milliseconds(5)) }
        let full = actualSizes.get()[item.id] ?? Int(item.size)
        let count = shortWrites.get().contains(item.id) ? max(0, full - 1) : full
        // In two chunks, as real sources hand over more than one.
        let data = Data(repeating: 7, count: count)
        try sink.write(data.prefix(count / 2))
        try sink.write(data.dropFirst(count / 2))
    }

    func release(_ item: SourceItem) async {
        released.update { $0.append(item.id) }
    }
}

/// Holds whoever waits on it until it is opened; a waiter whose task is cancelled stops
/// waiting with `CancellationError`, as a real scan does.
final class Gate: @unchecked Sendable {
    private let opened = Locked(false)
    private let waiters = Locked(0)
    /// How many are waiting now.
    var waiting: Int { waiters.get() }
    func open() { opened.set(true) }
    func wait() async throws {
        waiters.update { $0 += 1 }
        defer { waiters.update { $0 -= 1 } }
        while !opened.get() { try await Task.sleep(for: .milliseconds(2)) }
    }
}

/// Waits (up to 5 s) until `condition` holds; false if it never did.
@discardableResult
func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<2_500 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return await condition()
}

final class FakeResolver: DestinationResolver, @unchecked Sendable {
    let result: Locked<Result<URL, DestinationProblem>>
    init(_ result: Result<URL, DestinationProblem>) { self.result = Locked(result) }
    func resolve(_ d: Destination) async -> Result<URL, DestinationProblem> { result.get() }
}

/// Resolves each destination by its id, through `body`.
struct ClosureByID: DestinationResolver {
    let body: @Sendable (DestinationID) -> Result<URL, DestinationProblem>
    init(_ body: @escaping @Sendable (DestinationID) -> Result<URL, DestinationProblem>) { self.body = body }
    func resolve(_ d: Destination) async -> Result<URL, DestinationProblem> { body(d.id) }
}

struct ClosureResolver: DestinationResolver {
    let body: @Sendable () -> Result<URL, DestinationProblem>
    init(_ body: @escaping @Sendable () -> Result<URL, DestinationProblem>) { self.body = body }
    func resolve(_ d: Destination) async -> Result<URL, DestinationProblem> { body() }
}

final class FakeDisk: DiskSpace, @unchecked Sendable {
    let free: Locked<Int64>
    init(_ free: Int64) { self.free = Locked(free) }
    func freeBytes() -> Int64 { free.get() }
}

/// A `FakeSource` that can also report its changes, as Photos does, with Photos-shaped ids:
/// every item id is "<asset id>#<resource type>", and an asset's prefix is "<asset id>#".
/// `changes` is what the next scan of changes finds; `changesError` is thrown instead if
/// set (an expired token). `noFilesListed` are assets found whose resources came back
/// empty: every scan, full or of changes, reports them as seen without items.
final class FakeTrackingSource: ChangeTracking, @unchecked Sendable {
    let inner: FakeSource
    /// The token `changeToken()` returns; each scan of changes is asked since the last one kept.
    let token = Locked<Data?>(Data("t1".utf8))
    let changes = Locked<(changed: [SourceItem], goneIDPrefixes: [String])>((changed: [], goneIDPrefixes: []))
    let changesError = Locked<Error?>(nil)
    let noFilesListed = Locked<[String]>([])
    /// The tokens scans of changes were asked since, in order.
    let askedSince = Locked<[Data]>([])

    init(scope: String = "photos", items: [SourceItem]) {
        inner = FakeSource(scope: scope, items: items)
    }

    var kinds: Set<ItemKind> { inner.kinds }
    var folderName: String? { inner.folderName }
    var scope: String { inner.scope }
    func export(_ item: SourceItem, into sink: ByteSink) async throws { try await inner.export(item, into: sink) }
    func release(_ item: SourceItem) async { await inner.release(item) }

    func scan(into sink: ScanSink) async throws {
        Self.checkShapes(inner.items.get(), prefixes: [])
        try await inner.scan(into: sink)
        try await sink.seen(idPrefixes: noFilesListed.get().map { "\($0)#" })
    }

    func changeToken() async -> Data? { token.get() }

    func scanChanges(since token: Data, into sink: ScanSink) async throws -> ScanSummary {
        askedSince.update { $0.append(token) }
        if let error = changesError.get() { throw error }
        let found = changes.get()
        Self.checkShapes(found.changed, prefixes: found.goneIDPrefixes)
        try await inner.hand(found.changed, to: sink)
        try await sink.gone(idPrefixes: found.goneIDPrefixes)
        try await sink.seen(idPrefixes: noFilesListed.get().map { "\($0)#" })
        return ScanSummary()
    }

    /// Holds the fake to the real contract, so a test can't pass on ids Photos never makes.
    private static func checkShapes(_ items: [SourceItem], prefixes: [String]) {
        for item in items {
            let parts = item.id.split(separator: "#", omittingEmptySubsequences: false)
            precondition(parts.count == 2 && !parts[0].isEmpty && Int(parts[1]) != nil,
                         "\(item.id) is not shaped <asset id>#<resource type>")
        }
        for prefix in prefixes {
            precondition(prefix.count > 1 && prefix.last == "#" && prefix.dropLast().firstIndex(of: "#") == nil,
                         "\(prefix) is not shaped <asset id>#")
        }
    }
}
