import Foundation

/// Free space on the Mac's own disk (iCloud files are downloaded there before copying).
public protocol DiskSpace: Sendable {
    func freeBytes() -> Int64
}

/// Copies pending items to each destination that is present: one file at a time, newest
/// first. Waits quietly while a destination is away, pauses when the Mac is low on disk,
/// and never deletes anything at a destination.
public actor Engine {
    static let batchSize = 50
    /// Once paused for low disk, copying resumes only at floor plus this.
    static let resumeMargin: Int64 = 5_000_000_000
    /// Files in the moving average used for the time estimate.
    static let rateWindow = 20
    /// Write failures in a row (no success between) that stop a destination's run.
    static let failureLimit = 5

    private let ledger: Ledger
    private let sources: [any Source]
    private let destinations: [Destination]
    private let resolver: any DestinationResolver
    private let disk: any DiskSpace
    private let floor: Int64
    private let now: @Sendable () -> Date

    public private(set) var statuses: [DestinationID: ArchiveStatus] = [:]
    public private(set) var lastSeen: [DestinationID: Date] = [:]
    /// Attention text by source index, for sources that could not be read.
    private var sourceProblems: [Int: String] = [:]
    private var pausedForDisk = false
    private var stopRequested = false
    private var running = false
    private var recent: [(bytes: Int64, seconds: TimeInterval)] = []

    private enum Outcome {
        case copied
        /// Not copied for a reason on the source side; retried next run.
        case skipped
        /// The write failed at the destination for a reason other than it being gone.
        case failed(Error)
        case destinationGone
    }

    private struct ItemKey: Hashable {
        let id: String
        let kind: ItemKind
        init(_ item: SourceItem) { id = item.id; kind = item.kind }
    }

    public init(ledger: Ledger, sources: [any Source], destinations: [Destination],
                resolver: any DestinationResolver, disk: any DiskSpace,
                floor: Int64 = 20_000_000_000,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.ledger = ledger
        self.sources = sources
        self.destinations = destinations
        self.resolver = resolver
        self.disk = disk
        self.floor = floor
        self.now = now
    }

    // MARK: Scanning

    /// Scans each source and records it separately, so one failed source does not affect
    /// another. A scan that throws is never recorded: that would mark everything removed.
    public func scanAll() async {
        for (index, source) in sources.enumerated() {
            do {
                let items = try await source.scan()
                try ledger.recordScan(items, kinds: source.kinds, at: now())
                sourceProblems[index] = nil
            } catch SourceError.accessDenied {
                sourceProblems[index] = Self.accessMessage(for: source)
            } catch {
                // Keep what the ledger already knows; the next scan tries again.
            }
        }
        if let problem = currentSourceProblem {
            for destination in destinations { statuses[destination.id] = .needsAttention(problem) }
        }
    }

    // MARK: Running

    /// One pass over every destination. `full` also re-checks that every copied file is
    /// still at the destination and queues missing ones again. A call made while a run is
    /// in progress returns at once, so there is never more than one file copying.
    public func runOnce(full: Bool) async {
        guard !running else { return }
        running = true
        stopRequested = false
        defer { running = false }

        for destination in destinations {
            if stopRequested { break }
            let status = await run(destination, full: full)
            if case .needsAttention = status {
                statuses[destination.id] = status
            } else {
                statuses[destination.id] = currentSourceProblem.map(ArchiveStatus.needsAttention) ?? status
            }
        }
    }

    /// Lets the current file finish, then stops the run.
    public func stop() {
        stopRequested = true
    }

    private func run(_ destination: Destination, full: Bool) async -> ArchiveStatus {
        let root: URL
        switch await resolver.resolve(destination) {
        case .failure(.away):
            return .waiting(lastSeen: lastSeen[destination.id])
        case .failure(.stale), .failure(.accessDenied):
            return .needsAttention("Choose the folder on \(destination.name) again")
        case .success(let url):
            root = url
        }
        lastSeen[destination.id] = now()
        let writer = SafeWriter(root: root, now: now)

        do {
            _ = try writer.cleanupPartials()
        } catch WriteError.destinationGone {
            return .waiting(lastSeen: lastSeen[destination.id])
        } catch {
            // A leftover temp file is harmless; carry on copying.
        }

        if full, !requeueMissing(for: destination.id, root: root) {
            return .waiting(lastSeen: lastSeen[destination.id])
        }

        var skipped: Set<ItemKey> = []
        var failuresInARow = 0
        while !stopRequested {
            let batch: [SourceItem]
            do {
                batch = try ledger.pending(for: destination.id, limit: Self.batchSize + skipped.count)
                    .filter { !skipped.contains(ItemKey($0)) }
            } catch {
                break
            }
            if batch.isEmpty { break }

            for item in batch {
                if stopRequested { break }
                if let paused = checkDisk() { return paused }
                statuses[destination.id] = copyingStatus(for: destination.id)
                switch await copy(item, to: destination.id, with: writer) {
                case .copied:
                    failuresInARow = 0
                case .skipped:
                    skipped.insert(ItemKey(item))
                case .failed(let error):
                    skipped.insert(ItemKey(item))
                    failuresInARow += 1
                    if failuresInARow >= Self.failureLimit {
                        return .needsAttention("Copying to \(destination.name) keeps failing: \(Self.shortReason(error)). Is it full?")
                    }
                case .destinationGone:
                    // A network error can come from the source too (iCloud timing out), so ask
                    // the resolver, which probes the destination, before calling it gone.
                    guard case .success = await resolver.resolve(destination) else {
                        return .waiting(lastSeen: lastSeen[destination.id])
                    }
                    skipped.insert(ItemKey(item))
                }
            }
        }

        if let stats = try? ledger.stats(for: destination.id), stats.pending == 0 {
            return .caughtUp(lastCopy: (try? ledger.lastCopy(for: destination.id)) ?? nil)
        }
        return copyingStatus(for: destination.id)
    }

    /// Copies one item. It stays pending unless the copy fully succeeds.
    private func copy(_ item: SourceItem, to destination: DestinationID,
                      with writer: SafeWriter) async -> Outcome {
        guard let index = sources.firstIndex(where: { $0.kinds.contains(item.kind) }) else { return .skipped }
        let source = sources[index]
        let relativePath: String
        do {
            relativePath = try path(for: item, folderName: source.folderName)
        } catch {
            return .skipped
        }

        let started = now()
        let outcome: Outcome
        do {
            let result = try await writer.write(relativePath: relativePath,
                                                expectedSize: item.size > 0 ? item.size : nil) { url in
                try await source.export(item, to: url)
            }
            let finished = now()
            try ledger.markCopied(item, to: destination, result: result, at: finished)
            recordRate(bytes: result.size, seconds: finished.timeIntervalSince(started))
            outcome = .copied
        } catch WriteError.destinationGone {
            outcome = .destinationGone
        } catch SourceError.accessDenied {
            sourceProblems[index] = Self.accessMessage(for: source)
            outcome = .skipped
        } catch is SourceError {
            outcome = .skipped
        } catch WriteError.sizeMismatch {
            // Changed at the source while copying.
            outcome = .skipped
        } catch is CancellationError {
            outcome = .skipped
        } catch {
            outcome = .failed(error)
        }
        await source.release(item)
        return outcome
    }

    /// The item's permanent path: reused if assigned, otherwise the natural path made
    /// unique among the paths already given out in that folder.
    private func path(for item: SourceItem, folderName: String?) throws -> String {
        if let assigned = try ledger.assignedPath(for: item.id, kind: item.kind) { return assigned }
        let wanted = Paths.relativePath(for: item, folderName: folderName)
        let directory = wanted.lastIndex(of: "/").map { String(wanted[..<$0]) } ?? ""
        func claim() throws -> String {
            let candidate = Paths.deduplicated(wanted, taken: try ledger.takenPaths(inDirectory: directory))
            try ledger.assignPath(candidate, to: item.id, kind: item.kind)
            return candidate
        }
        let claimed: String
        do {
            claimed = try claim()
        } catch {
            // Another item took the same path in the meantime: pick again, once.
            claimed = try claim()
        }
        return try ledger.assignedPath(for: item.id, kind: item.kind) ?? claimed
    }

    /// Queues copies whose file is missing at the destination. Returns false if the
    /// destination disappeared while checking (nothing is queued from then on).
    private func requeueMissing(for destination: DestinationID, root: URL) -> Bool {
        guard let copies = try? ledger.auditCandidates(for: destination, limit: Int.max) else { return true }
        let fm = FileManager.default
        for copy in copies where !fm.fileExists(atPath: root.appendingPathComponent(copy.relativePath).path) {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                return false
            }
            try? ledger.markAudited(relativePath: copy.relativePath, for: destination, ok: false, at: now())
        }
        return true
    }

    // MARK: Disk and progress

    /// Nil if there is room to copy; otherwise the paused status.
    private func checkDisk() -> ArchiveStatus? {
        let free = disk.freeBytes()
        let needed = pausedForDisk ? floor + Self.resumeMargin : floor
        if free < needed {
            pausedForDisk = true
            return .pausedLowDisk(free: free)
        }
        pausedForDisk = false
        return nil
    }

    private func copyingStatus(for destination: DestinationID) -> ArchiveStatus {
        guard let stats = try? ledger.stats(for: destination) else { return .copying(remaining: 0, eta: nil) }
        let bytes = recent.reduce(Int64(0)) { $0 + $1.bytes }
        let seconds = recent.reduce(0) { $0 + $1.seconds }
        let eta: TimeInterval? = seconds > 0 && bytes > 0
            ? Double(stats.pendingBytes) / (Double(bytes) / seconds)
            : nil
        return .copying(remaining: stats.pending, eta: eta)
    }

    private func recordRate(bytes: Int64, seconds: TimeInterval) {
        recent.append((bytes: bytes, seconds: max(0, seconds)))
        if recent.count > Self.rateWindow { recent.removeFirst(recent.count - Self.rateWindow) }
    }

    // MARK: Attention text

    private var currentSourceProblem: String? {
        sourceProblems.keys.sorted().first.flatMap { sourceProblems[$0] }
    }

    /// The error's description, at most 80 characters.
    private static func shortReason(_ error: Error) -> String {
        let text: String
        if case WriteError.io(let message) = error { text = message } else { text = error.localizedDescription }
        return String(text.prefix(80))
    }

    private static func accessMessage(for source: any Source) -> String {
        if source.kinds.contains(.photo) || source.kinds.contains(.sharedPhoto) {
            return "Photos access is off. Turn it on in System Settings."
        }
        if let folderName = source.folderName { return "Can't read \(folderName)." }
        return source.kinds.contains(.driveFile) ? "Can't read iCloud Drive." : "Can't read the folder."
    }
}
