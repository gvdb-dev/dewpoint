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

    func scan() async throws -> [SourceItem] {
        onScan.get()?()
        if let delay = scanDelay.get() { try await Task.sleep(for: delay) }
        if let error = scanError.get() { throw error }
        return items.get()
    }

    func export(_ item: SourceItem, into sink: ByteSink) async throws {
        let now = active.update { n -> Int in n += 1; return n }
        maxConcurrent.update { $0 = max($0, now) }
        defer { active.update { $0 -= 1 } }
        exported.update { $0.append(item.id) }
        try beforeExport.get()?(item)
        await duringExport.get()?(item)
        try await Task.sleep(for: .milliseconds(5))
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

final class FakeResolver: DestinationResolver, @unchecked Sendable {
    let result: Locked<Result<URL, DestinationProblem>>
    init(_ result: Result<URL, DestinationProblem>) { self.result = Locked(result) }
    func resolve(_ d: Destination) async -> Result<URL, DestinationProblem> { result.get() }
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
