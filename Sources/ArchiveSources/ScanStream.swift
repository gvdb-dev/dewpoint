import ArchiveCore
import Foundation

/// What a walk hands back as it goes.
enum ScanEvent: Sendable {
    case items([SourceItem])
    case gone([String])
    case seen([String])
}

enum WalkStep<Result: Sendable>: Sendable {
    case event(ScanEvent)
    case done(Result)
}

/// Runs `walk`, which blocks, on a utility queue, and hands what it emits to `sink` in
/// order, from this task, while it goes on. The walk is told to stop (through its
/// `CancelFlag`) when this task is cancelled or the sink throws. Returns the walk's result
/// only if the walk finished and every event it emitted reached the sink.
func runWalk<Result: Sendable>(
    into sink: ScanSink,
    _ walk: @escaping @Sendable (_ cancelled: CancelFlag, _ emit: @escaping @Sendable (ScanEvent) -> Void) throws -> Result
) async throws -> Result {
    let cancelled = CancelFlag()
    let (stream, continuation) = AsyncThrowingStream<WalkStep<Result>, Error>.makeStream()
    continuation.onTermination = { _ in cancelled.set() }
    DispatchQueue.global(qos: .utility).async {
        do {
            let result = try walk(cancelled) { continuation.yield(.event($0)) }
            continuation.yield(.done(result))
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }
    return try await withTaskCancellationHandler {
        var result: Result?
        for try await step in stream {
            switch step {
            case .event(.items(let items)): try await sink.record(items)
            case .event(.gone(let prefixes)): try await sink.gone(idPrefixes: prefixes)
            case .event(.seen(let prefixes)): try await sink.seen(idPrefixes: prefixes)
            case .done(let value): result = value
            }
        }
        // A cancelled task's stream ends early, without the walk's result.
        try Task.checkCancellation()
        guard let result else { throw CancellationError() }
        return result
    } onCancel: {
        cancelled.set()
    }
}

/// Gathers items into chunks of `ScanChunk.size` and emits each when full.
struct ChunkBuffer {
    private var items: [SourceItem] = []
    private let emit: @Sendable (ScanEvent) -> Void

    init(_ emit: @escaping @Sendable (ScanEvent) -> Void) {
        self.emit = emit
        items.reserveCapacity(ScanChunk.size)
    }

    mutating func append(_ item: SourceItem) {
        items.append(item)
        if items.count >= ScanChunk.size { flush() }
    }

    mutating func append(contentsOf more: [SourceItem]) {
        for item in more { append(item) }
    }

    /// Emits what is gathered, if anything.
    mutating func flush() {
        guard !items.isEmpty else { return }
        emit(.items(items))
        items.removeAll(keepingCapacity: true)
    }
}
