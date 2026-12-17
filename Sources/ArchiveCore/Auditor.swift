import CryptoKit
import Foundation

/// A slow checksum pass over files already copied. A file that reads fine but no longer
/// matches, or has gone missing while the destination is present, is marked bad, which
/// makes the item pending again. A destination that goes away stops the audit instead:
/// nothing is marked bad because of a switched-off NAS.
public struct Auditor: Sendable {
    private let ledger: Ledger
    private let budgetBytes: Int64
    private let now: @Sendable () -> Date

    public init(ledger: Ledger, budgetBytes: Int64 = 2_000_000_000, now: @escaping @Sendable () -> Date = Date.init) {
        self.ledger = ledger
        self.budgetBytes = budgetBytes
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

    public func run(destination: DestinationID,
                    root: URL) async throws -> (checked: Int, bad: [String], unreadable: [String]) {
        guard Self.rootExists(root) else { throw WriteError.destinationGone }
        var checked = 0
        var bad: [String] = []
        var unreadable: [String] = []
        var bytesRead: Int64 = 0

        for candidate in try ledger.auditCandidates(for: destination, limit: 100_000) {
            try Task.checkCancellation()
            let url = root.appendingPathComponent(candidate.relativePath)
            var outcome: Bool
            var readable = true
            do {
                let size = try Self.size(of: url)
                if checked + unreadable.count > 0, bytesRead + size > budgetBytes { break }
                bytesRead += size
                outcome = try Self.sha256(of: url) == candidate.sha256
            } catch {
                switch Self.classify(error, rootExists: Self.rootExists(root)) {
                case .destinationGone: throw WriteError.destinationGone
                case .missing: outcome = false
                case .unreadable: outcome = true; readable = false
                }
            }
            // The share can drop between the read and now; do not record a verdict then.
            guard Self.rootExists(root) else { throw WriteError.destinationGone }
            // An unreadable file is recorded as attempted (re-queues nothing) so it moves to
            // the back of the queue instead of stalling every later audit.
            try ledger.markAudited(relativePath: candidate.relativePath, for: destination, ok: outcome, at: now())
            if !readable {
                unreadable.append(candidate.relativePath)
                continue
            }
            checked += 1
            if !outcome { bad.append(candidate.relativePath) }
        }
        return (checked, bad, unreadable)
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

    private static func size(of url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
