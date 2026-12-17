import CryptoKit
import Foundation

public struct WriteResult: Sendable {
    public let relativePath: String
    public let size: Int64
    public let sha256: String
    /// Where the file that was replaced went (relative to the root), if one was.
    public let versionedPrevious: String?
}

public enum WriteError: Error, Equatable {
    case destinationGone
    case sizeMismatch(expected: Int64, got: Int64)
    case io(String)
}

/// The only way files reach the destination. Content is written to a hidden temp file
/// next to the target and renamed into place once complete, so a half-written file never
/// has a real name. A file that is replaced is moved to `.versions`, never deleted.
public struct SafeWriter: Sendable {
    static let partialPrefix = ".partial-"
    private static let maxNameBytes = 255

    private let root: URL
    private let now: @Sendable () -> Date

    public init(root: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.root = root
        self.now = now
    }

    public func write(relativePath: String, expectedSize: Int64?,
                      produce: (URL) async throws -> Void) async throws -> WriteResult {
        guard rootExists() else { throw WriteError.destinationGone }
        let fm = FileManager.default
        let target = root.appendingPathComponent(relativePath)
        let directory = target.deletingLastPathComponent()

        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw failure(error)
        }

        let temp = directory.appendingPathComponent(Self.tempName(for: target.lastPathComponent))
        do {
            try await produce(temp)
            let size = try Self.fileSize(temp)
            if let expectedSize, expectedSize != size {
                throw WriteError.sizeMismatch(expected: expectedSize, got: size)
            }
            let hash = try Self.sha256(of: temp)
            return try place(temp: temp, at: target, relativePath: relativePath, size: size, hash: hash)
        } catch {
            try? fm.removeItem(at: temp)
            throw failure(error)
        }
    }

    /// Removes temp files left behind by a crash or a dropped connection. Returns how many.
    public func cleanupPartials() throws -> Int {
        guard rootExists() else { throw WriteError.destinationGone }
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return 0 }
        var removed = 0
        for case let url as URL in walker where url.lastPathComponent.hasPrefix(Self.partialPrefix) {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            do {
                try FileManager.default.removeItem(at: url)
                removed += 1
            } catch {
                throw failure(error)
            }
        }
        return removed
    }

    // MARK: - Placing

    private func place(temp: URL, at target: URL, relativePath: String,
                       size: Int64, hash: String) throws -> WriteResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: target.path) else {
            try fm.moveItem(at: temp, to: target)
            return WriteResult(relativePath: relativePath, size: size, sha256: hash, versionedPrevious: nil)
        }

        if try Self.sha256(of: target) == hash {
            try fm.removeItem(at: temp)
            return WriteResult(relativePath: relativePath, size: size, sha256: hash, versionedPrevious: nil)
        }

        let versioned = uniqueVersionPath(for: relativePath)
        let versionedURL = root.appendingPathComponent(versioned)
        try fm.createDirectory(at: versionedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: target, to: versionedURL)
        do {
            try fm.moveItem(at: temp, to: target)
        } catch {
            // Put the old file back so the archive is not left without it.
            try? fm.moveItem(at: versionedURL, to: target)
            throw error
        }
        return WriteResult(relativePath: relativePath, size: size, sha256: hash, versionedPrevious: versioned)
    }

    /// Two changes within the same second must not overwrite each other's old version.
    private func uniqueVersionPath(for relativePath: String) -> String {
        let base = Paths.versionPath(for: relativePath, at: now())
        var taken: Set<String> = []
        var candidate = base
        while FileManager.default.fileExists(atPath: root.appendingPathComponent(candidate).path) {
            taken.insert(candidate)
            candidate = Paths.deduplicated(base, taken: taken)
        }
        return candidate
    }

    // MARK: - Helpers

    private func rootExists() -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// A vanished root wins over whatever error it caused, and so does a network error: a
    /// switched-off NAS stays listed as mounted, so its root still "exists" while writes time
    /// out. File system errors become `.io`; anything else (such as the caller's own error
    /// from `produce`) is passed through.
    private func failure(_ error: Error) -> Error {
        if !rootExists() || Self.isNetworkLoss(error) { return WriteError.destinationGone }
        if error is WriteError || error is CancellationError { return error }
        return error is POSIXError || error is CocoaError ? WriteError.io(error.localizedDescription) : error
    }

    private static let networkLossCodes: Set<Int> = [
        Int(ETIMEDOUT), Int(ENOTCONN), Int(EHOSTDOWN), Int(EHOSTUNREACH), Int(ENETDOWN), Int(ENETUNREACH),
    ]

    /// True if the error, or any error under it (NSUnderlyingErrorKey), is a POSIX network loss.
    private static func isNetworkLoss(_ error: Error) -> Bool {
        if error is WriteError || error is CancellationError { return false }
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 16 {
            if nsError.domain == NSPOSIXErrorDomain, networkLossCodes.contains(nsError.code) { return true }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    /// `.partial-<uuid>-<name>`, with the name cut so the whole thing stays within 255 bytes.
    private static func tempName(for leaf: String) -> String {
        let prefix = "\(partialPrefix)\(UUID().uuidString)-"
        var chars = Array(leaf)
        while !chars.isEmpty, prefix.utf8.count + String(chars).utf8.count > maxNameBytes {
            chars.removeLast()
        }
        return prefix + String(chars)
    }

    private static func fileSize(_ url: URL) throws -> Int64 {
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
