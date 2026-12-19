import Foundation

/// A checksum pass over files already copied: every copy not checked (or, if never checked,
/// not copied) in the last 30 days is read back from the destination with caching off and
/// hashed. A file
/// that reads fine but no longer matches, or has gone missing while the destination is
/// present, is marked bad, which makes the item pending again. A file that can't be read
/// is listed as a problem and tried again next time. A destination that goes away stops the
/// audit instead: nothing is marked bad because of a switched-off NAS.
public struct Auditor: Sendable {
    /// How long a checked copy is trusted before it is checked again.
    public static let recheckInterval: TimeInterval = 30 * 86_400
    static let mismatchReason = "Didn't match its checksum when checked. Copying it again."
    static let missingReason = "Missing at the destination. Copying it again."
    /// For an item no longer in its source, which is not copied again.
    static let missingRemovedReason = "Missing at the destination; no longer in the source, so not copied again."

    /// The problem text for a copy found missing.
    static func missingReason(removedAtSource: Bool) -> String {
        removedAtSource ? missingRemovedReason : missingReason
    }

    private let ledger: Ledger
    private let now: @Sendable () -> Date
    /// Due copies fetched from the ledger at a time; tests make it small.
    var fetchSize = 1_000

    public init(ledger: Ledger, now: @escaping @Sendable () -> Date = Date.init) {
        self.ledger = ledger
        self.now = now
    }

    /// What a failed read means for the audit.
    enum ReadFailure: Equatable {
        /// The file is gone but the destination is there: the copy is bad.
        case missing
        /// The destination went away: stop, and judge nothing.
        case destinationGone
        /// Some other read error (permissions, a bad sector): not a verdict on the copy.
        case unreadable
    }

    static func classify(_ error: Error, rootExists: Bool) -> ReadFailure {
        if !rootExists || SafeWriter.isNetworkLoss(error) { return .destinationGone }
        return isMissing(error) ? .missing : .unreadable
    }

    /// Checks the copies due at this destination, oldest first. No file is started once
    /// `timeLimit` has passed since the start (by the injected clock), and `shouldStop` is
    /// asked before each file; the rest stays due for the next run. Throws
    /// `WriteError.destinationGone` if the destination goes, and
    /// `WriteError.cachingUnsupported` if it can't be read uncached; files already judged
    /// keep their verdicts.
    public func run(destination: DestinationID, root: URL, timeLimit: TimeInterval = .infinity,
                    shouldStop: @escaping @Sendable () async -> Bool = { false })
        async throws -> (checked: Int, bad: [String], unreadable: [String]) {
        try await run(destination: destination, root: root, reader: SafeWriter(root: root, now: now),
                      timeLimit: timeLimit, shouldStop: shouldStop)
    }

    /// As `run`, reading through `reader` (the engine's writer, so tests can change how it
    /// turns caching off).
    /// `stillAnswers` is asked when a read timed out: if the destination does answer, the file
    /// is read once more, and if that times out too it is listed and the rest are checked.
    /// After `timeoutLimit` such files in a row the check ends; the rest stay due.
    func run(destination: DestinationID, root: URL, reader: SafeWriter, timeLimit: TimeInterval = .infinity,
             stillAnswers: @escaping @Sendable () async -> Bool = { false },
             shouldStop: @escaping @Sendable () async -> Bool = { false })
        async throws -> (checked: Int, bad: [String], unreadable: [String]) {
        guard Self.rootExists(root) else { throw WriteError.destinationGone }
        var checked = 0
        var bad: [String] = []
        var unreadable: [String] = []
        let started = now()
        let cutoff = started.addingTimeInterval(-Self.recheckInterval)

        // Files tried in this pass. Unreadable ones stay due (sorted last), so a fetch that
        // brings back only these means every other due file has been seen.
        var attempted: Set<String> = []
        var timeoutsInARow = 0
        fetching: while true {
            let batch = try ledger.auditDue(for: destination, before: cutoff, limit: fetchSize)
                .filter { !attempted.contains($0.relativePath) }
            if batch.isEmpty { break }
            for candidate in batch {
                try Task.checkCancellation()
                if now().timeIntervalSince(started) >= timeLimit { break fetching }
                if await shouldStop() { break fetching }
                attempted.insert(candidate.relativePath)
                let url = root.appendingPathComponent(candidate.relativePath)
                var problem: String?
                var outcome = true
                do {
                    outcome = try await hash(url, reader, stillAnswers) == candidate.sha256
                    if !outcome { problem = Self.mismatchReason }
                } catch WriteError.cachingUnsupported {
                    throw WriteError.cachingUnsupported
                } catch let cancelled as CancellationError {
                    // Given up on part way: no verdict on the copy, which stays due.
                    throw cancelled
                } catch WriteError.destinationGone {
                    // Nothing more is asked of a destination that isn't answering: looking for
                    // its root can hang too.
                    throw WriteError.destinationGone
                } catch {
                    switch Self.classify(error, rootExists: Self.rootExists(root)) {
                    case .destinationGone:
                        throw WriteError.destinationGone
                    case .missing:
                        outcome = false
                        let removed = (try? ledger.isRemovedAtSource(relativePath: candidate.relativePath,
                                                                     for: destination)) ?? false
                        problem = Self.missingReason(removedAtSource: removed)
                    case .unreadable:
                        // Not a verdict on the copy, so it is not copied again; it stays due.
                        guard Self.rootExists(root) else { throw WriteError.destinationGone }
                        try ledger.markUnreadable(relativePath: candidate.relativePath, for: destination,
                                                  reason: Self.unreadableReason(error), at: now())
                        unreadable.append(candidate.relativePath)
                        timeoutsInARow = error is TimedOut ? timeoutsInARow + 1 : 0
                        if timeoutsInARow >= Self.timeoutLimit { break fetching }
                        continue
                    }
                }
                timeoutsInARow = 0
                // The share can drop between the read and now; do not record a verdict then.
                guard Self.rootExists(root) else { throw WriteError.destinationGone }
                try ledger.markAudited(relativePath: candidate.relativePath, for: destination, ok: outcome,
                                       reason: problem, at: now())
                checked += 1
                // One no longer in its source is not copied again, so it isn't counted as bad.
                if !outcome, problem != Self.missingRemovedReason { bad.append(candidate.relativePath) }
            }
        }
        return (checked, bad, unreadable)
    }

    /// Files in a row that time out, at a destination that answers, before the check ends.
    private static let timeoutLimit = 3

    /// A file that timed out twice at a destination that answers.
    private struct TimedOut: LocalizedError {
        var errorDescription: String? { "The NAS didn't answer in time for this file." }
    }

    /// The hash of the copy at `url`. A read that times out is tried once more if the
    /// destination answers (it may have restarted, or the Mac slept); otherwise throws
    /// `WriteError.destinationGone`.
    private func hash(_ url: URL, _ reader: SafeWriter, _ stillAnswers: @Sendable () async -> Bool) async throws -> String {
        for _ in 0..<2 {
            do {
                return try await reader.hashOfExisting(url)
            } catch where SafeWriter.isNetworkLoss(error) {
                guard await stillAnswers() else { throw WriteError.destinationGone }
                try Task.checkCancellation()
            }
        }
        throw TimedOut()
    }

    /// "Couldn't be read to check it: <reason>", kept short.
    private static func unreadableReason(_ error: Error) -> String {
        let detail = String(error.localizedDescription.prefix(80))
        return detail.isEmpty ? "Couldn't be read to check it." : "Couldn't be read to check it: \(detail)"
    }

    private static func rootExists(_ root: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func isMissing(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileNoSuchFileError || ns.code == NSFileReadNoSuchFileError { return true }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOENT) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOENT)
        }
        return false
    }
}
