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
    /// The destination's disk (or the user's quota on it) is full.
    case destinationFull(String)
    /// The bytes read back from the destination are not the bytes the source gave.
    case verifyFailed
    /// The destination can't be read with caching off, so a copy can't be checked there.
    case cachingUnsupported
}

/// The source could not hand over the item's bytes (a file gone or unreadable, iCloud or
/// Photos failing to download it). Not the destination's fault, so it never counts against it.
public struct SourceReadError: Error, LocalizedError {
    public let underlying: Error
    public init(_ underlying: Error) { self.underlying = underlying }
    public var errorDescription: String? { underlying.localizedDescription }
}

/// How long a copy waits on a source or a destination that has stopped answering before it
/// gives that file up (the run goes on with the rest, and the file is tried again later).
public struct StallLimits: Sendable {
    /// Longest the source may hand over nothing.
    public var quiet: Duration
    /// Added to `quiet` before the first byte, per MB the file is expected to be: Photos and
    /// iCloud Drive download a file in full before handing any of it over.
    public var perMBBeforeFirstByte: Duration
    /// Longest one write to the destination may take; also the flush and close after the
    /// last write, and each read of the read-back.
    public var write: Duration
    /// Before the first byte of a file whose size isn't known (Shared Album items, and
    /// library items Photos gave no size for).
    public var unknownSizeBeforeFirstByte: Duration

    public init(quiet: Duration, perMBBeforeFirstByte: Duration, write: Duration,
                unknownSizeBeforeFirstByte: Duration? = nil) {
        self.quiet = quiet
        self.perMBBeforeFirstByte = perMBBeforeFirstByte
        self.write = write
        self.unknownSizeBeforeFirstByte = unknownSizeBeforeFirstByte ?? quiet
    }

    /// 30 minutes, plus 4 s a MB (a download of 2 Mbit/s: 11 hours for a 10 GB video) before
    /// the first byte, or 4 hours if the size isn't known; 10 minutes for one write.
    public static let standard = StallLimits(quiet: .seconds(30 * 60), perMBBeforeFirstByte: .seconds(4),
                                             write: .seconds(10 * 60),
                                             unknownSizeBeforeFirstByte: .seconds(4 * 3600))
}

/// The source handed over nothing for longer than its `StallLimits` allow.
public struct SourceStalled: Error, LocalizedError {
    public let waited: Duration
    public var errorDescription: String? {
        let minutes = max(1, Int((Double(waited.components.seconds) / 60).rounded(.up)))
        return "Nothing came through for \(minutes) minute\(minutes == 1 ? "" : "s")."
    }
}

/// The only way files reach the destination. Content is written to a hidden temp file
/// next to the target, hashed as it is written, then read back from the destination with
/// caching off and hashed again. Only when both hashes match is the temp file renamed into
/// place, so a half-written or damaged file never has a real name. A file that is replaced
/// is moved to `.versions`, never deleted, unless it is a file the app made itself (an album
/// list, `SHA256SUMS`) and is still just as the app wrote it: that one is replaced in place.
public struct SafeWriter: Sendable {
    static let partialPrefix = ".partial-"
    static let chunkSize = 1_048_576
    private static let maxNameBytes = 255

    private let root: URL
    private let now: @Sendable () -> Date
    /// For tests: runs on the closed temp file just before it is read back.
    var beforeReadBack: (@Sendable (URL) throws -> Void)?
    /// Turns caching off on a descriptor about to be read back; -1 on failure, as `fcntl`.
    /// Replaceable so tests can make it fail.
    var turnOffCaching: @Sendable (Int32) -> Int32 = { fcntl($0, F_NOCACHE, 1) }
    /// When a copy gives up on a source or a destination that stopped answering.
    public var stallLimits = StallLimits.standard
    /// For tests: runs inside each write to the destination, as a write that hangs would.
    var duringEachWrite: (@Sendable () -> Void)?
    /// For tests: runs inside the flush after the last write, as an fsync that hangs would.
    var duringFinish: (@Sendable () -> Void)?
    /// For tests: runs before each read of a read-back, as a slow or stuck read would.
    var duringEachRead: (@Sendable () -> Void)?
    /// For tests: runs each time the destination's root is looked for, which can hang too.
    var whenLookingForRoot: (@Sendable () -> Void)?

    public init(root: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.root = root
        self.now = now
    }

    /// Writes what `produce` hands the sink to `relativePath`. Throws `.sizeMismatch` if the
    /// source gave other than `expectedSize` bytes, and `.verifyFailed` if the destination
    /// does not give back the bytes it was given. An error `produce` throws for its own
    /// reasons (not the sink's) comes back as `SourceReadError`, unless it is already a
    /// `SourceError` or a cancellation.
    public func write(relativePath: String, expectedSize: Int64?,
                      produce: @escaping @Sendable (ByteSink) async throws -> Void) async throws -> WriteResult {
        try await write(relativePath: relativePath, expectedSize: expectedSize, keepPrevious: true, produce: produce)
    }

    private func write(relativePath: String, expectedSize: Int64?, keepPrevious: Bool,
                       produce: @escaping @Sendable (ByteSink) async throws -> Void) async throws -> WriteResult {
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
        var sink: HashingFileSink?
        // Given up on while the flush or the read-back was stuck: that thread still has the file.
        var leftBehind = false
        do {
            let opened = try HashingFileSink(creating: temp, duringEachWrite: duringEachWrite,
                                             duringFinish: duringFinish)
            sink = opened
            do {
                try await watched(produce, into: opened, expectedSize: expectedSize)
            } catch let given as GivenUp {
                // The source may still be writing, or stuck in a write: the file is closed
                // once it lets go, not here, so nothing waits on it. A write that hung means
                // the destination isn't answering, so nothing more is asked of it here either.
                sink = nil
                if Self.isNetworkLoss(given.error) { leftBehind = true }
                throw given.error
            } catch {
                // A write to the destination that failed is the destination's error, whatever
                // the source made of it.
                if let written = opened.writeError { throw written }
                if error is SourceError || error is CancellationError { throw error }
                throw SourceReadError(error)
            }
            // The flush and the read-back each run on a thread of their own, given up on like
            // a write once the destination stops answering (see `offThread`).
            let written: FileHash
            let readBack: FileHash
            do {
                let limit = stallLimits.write
                written = try await Self.offThread(limit: limit) { _ in
                    let (hash, size) = try opened.finish()
                    return FileHash(hash: hash, size: size)
                }
                if let expectedSize, expectedSize != written.size {
                    throw WriteError.sizeMismatch(expected: expectedSize, got: written.size)
                }
                let hook = beforeReadBack
                readBack = try await self.readBack(temp, first: hook)
            } catch let given as GivenUp {
                sink = nil
                leftBehind = true
                throw given.error
            }
            guard readBack.size == written.size, readBack.hash == written.hash else {
                throw WriteError.verifyFailed
            }
            if !keepPrevious {
                // rename(2) swaps the checked temp file in at once, over the old one.
                guard rename(temp.path, target.path) == 0 else { throw POSIXError.current() }
                return WriteResult(relativePath: relativePath, size: written.size, sha256: written.hash,
                                   versionedPrevious: nil)
            }
            do {
                return try await place(temp: temp, at: target, relativePath: relativePath,
                                       size: written.size, hash: written.hash)
            } catch let given as GivenUp {
                sink = nil
                leftBehind = true
                throw given.error
            }
        } catch {
            if leftBehind || Self.isNetworkLoss(error) {
                // The destination isn't answering, so nothing more is asked of it on this
                // thread: the temp file is closed and removed from another (or by a later sweep).
                let open = sink
                DispatchQueue.global(qos: .utility).async {
                    open?.abandon()
                    try? FileManager.default.removeItem(at: temp)
                }
                throw Self.isNetworkLoss(error) ? WriteError.destinationGone : error
            }
            sink?.abandon()
            try? fm.removeItem(at: temp)
            throw failure(error)
        }
    }

    /// A hash and the size of what it was made from.
    private struct FileHash: Sendable {
        let hash: String
        let size: Int64
    }

    /// `uncachedSHA256` on a thread of its own, throwing `GivenUp` once a read has gone
    /// `stallLimits.write` without an answer, or when cancelled. `first` runs before it.
    private func readBack(_ url: URL, first: (@Sendable (URL) throws -> Void)? = nil) async throws -> FileHash {
        try await Self.offThread(limit: stallLimits.write) { progressed in
            try first?(url)
            let (hash, size) = try self.uncachedSHA256(of: url, progressed: progressed)
            return FileHash(hash: hash, size: size)
        }
    }

    /// The hash of a file already at the destination, read with caching off. A destination
    /// that stops answering part way is a timeout (a network loss), never an endless wait.
    func hashOfExisting(_ url: URL) async throws -> String {
        do {
            return try await readBack(url).hash
        } catch let given as GivenUp {
            throw given.error
        }
    }

    /// Runs `body` on a thread of its own, so a call that hangs on a destination that stopped
    /// answering (an fsync, a read) holds that thread, never the caller's. Gives up once
    /// `body` has gone `limit` without progress (it calls the closure it is handed after
    /// each step), throwing `GivenUp` with a timeout, or at once when this task is
    /// cancelled. `body` is left to end when it can, and what it returns then is dropped.
    private static func offThread<T: Sendable>(
        limit: Duration, _ body: @escaping @Sendable (_ progressed: @escaping @Sendable () -> Void) throws -> T
    ) async throws -> T {
        let pending = Pending<T>()
        let check = min(limit / 10, .seconds(30))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                pending.attach(continuation)
                DispatchQueue.global(qos: .utility).async {
                    pending.end(Result { try body { pending.progressed() } })
                }
                Task {
                    while !pending.isEnded {
                        try? await Task.sleep(for: check)
                        if pending.quietFor > limit { pending.end(.failure(GivenUp(error: POSIXError(.ETIMEDOUT)))) }
                    }
                }
            }
        } onCancel: {
            pending.end(.failure(GivenUp(error: CancellationError())))
        }
    }

    /// The end of an `offThread` call: the first of `body` ending, a stall and a cancellation.
    private final class Pending<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var result: Result<T, Error>?
        private var resumed = false
        private var lastProgress = ContinuousClock.now

        var isEnded: Bool { lock.withLock { result != nil } }
        var quietFor: Duration { lock.withLock { ContinuousClock.now - lastProgress } }

        func progressed() {
            lock.withLock { lastProgress = .now }
        }

        func attach(_ continuation: CheckedContinuation<T, Error>) {
            lock.withLock { self.continuation = continuation }
            resumeIfReady()
        }

        func end(_ outcome: Result<T, Error>) {
            lock.withLock {
                if result == nil { result = outcome }
            }
            resumeIfReady()
        }

        private func resumeIfReady() {
            let ready: (CheckedContinuation<T, Error>, Result<T, Error>)? = lock.withLock {
                guard !resumed, let continuation, let result else { return nil }
                resumed = true
                return (continuation, result)
            }
            if let (continuation, result) = ready { continuation.resume(with: result) }
        }
    }

    /// A copy given up on while its source may still be running: `error` is what to report.
    private struct GivenUp: Error { let error: Error }

    /// Runs `produce` until it ends, or until it stalls past `stallLimits` or this task is
    /// cancelled. Then it is cancelled and left behind (throwing `GivenUp`), since a PhotoKit
    /// request or a file read from iCloud may not stop when asked, and a write to a NAS that
    /// stopped answering does not return. The sink is closed once `produce` does end.
    private func watched(_ produce: @escaping @Sendable (ByteSink) async throws -> Void,
                         into sink: HashingFileSink, expectedSize: Int64?) async throws {
        let limits = stallLimits
        let started = ContinuousClock.now
        let task = Task { try await produce(sink) }
        let outcome = Outcome()
        let check = min(min(limits.quiet, limits.write) / 10, .seconds(30))
        // Once given up on, the source is told to stop and the file closed when it lets go;
        // this runs however the wait below ends, since a give-up ends it by throwing.
        defer {
            if outcome.gaveUp {
                task.cancel()
                Task {
                    _ = try? await task.value
                    sink.abandon()
                }
            }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                outcome.attach(continuation)
                Task {
                    do {
                        try await task.value
                        outcome.end(nil)
                    } catch {
                        outcome.end(error)
                    }
                }
                Task {
                    while !outcome.isEnded {
                        try? await Task.sleep(for: check)
                        if let stall = Self.stall(sink.progress, started: started, expectedSize: expectedSize,
                                                  limits: limits) {
                            outcome.end(GivenUp(error: stall))
                        }
                    }
                }
            }
        } onCancel: {
            outcome.end(GivenUp(error: CancellationError()))
        }
    }

    /// Why a copy with this progress should be given up on now, if it should.
    static func stall(_ progress: HashingFileSink.Progress, started: ContinuousClock.Instant,
                      expectedSize: Int64?, limits: StallLimits,
                      now: ContinuousClock.Instant = .now) -> Error? {
        if let writing = progress.writeStarted {
            return now - writing > limits.write ? POSIXError(.ETIMEDOUT) : nil
        }
        var allowed = limits.quiet
        if progress.bytes == 0 {
            if let expectedSize, expectedSize > 0 {
                allowed += limits.perMBBeforeFirstByte * (Double(expectedSize) / 1_000_000)
            } else {
                allowed = max(allowed, limits.unknownSizeBeforeFirstByte)
            }
        }
        let quietSince = progress.lastWrite ?? started
        return now - quietSince > allowed ? SourceReadError(SourceStalled(waited: allowed)) : nil
    }

    /// The end of a watched copy: the first of the source ending, a stall and a cancellation.
    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var result: Result<Void, Error>?
        private var resumed = false

        var isEnded: Bool { lock.withLock { result != nil } }
        var gaveUp: Bool {
            lock.withLock {
                if case .failure(let error) = result { return error is GivenUp }
                return false
            }
        }

        func attach(_ continuation: CheckedContinuation<Void, Error>) {
            lock.withLock { self.continuation = continuation }
            resumeIfReady()
        }

        func end(_ error: Error?) {
            lock.withLock {
                if result == nil { result = error.map { .failure($0) } ?? .success(()) }
            }
            resumeIfReady()
        }

        private func resumeIfReady() {
            let ready: (CheckedContinuation<Void, Error>, Result<Void, Error>)? = lock.withLock {
                guard !resumed, let continuation, let result else { return nil }
                resumed = true
                return (continuation, result)
            }
            if let (continuation, result) = ready { continuation.resume(with: result) }
        }
    }

    /// Writes a file the app makes itself (an album list, `SHA256SUMS`) through the same
    /// verified temp file as `write`, only if the file there now holds something else (or
    /// nothing). `previous` is what the app last wrote there, if anything:
    /// - if it is `data` and the file still has its size, nothing is read or written;
    /// - if the file on disk is still `previous`, it is replaced in place (the app can make
    ///   it again at any time, so it is not kept in `.versions`);
    /// - any other file there (say, the user's own) is moved to `.versions`, as with `write`.
    @discardableResult
    public func writeIfChanged(relativePath: String, data: Data,
                               previous: (sha256: String, size: Int64)? = nil) async throws -> WriteResult {
        guard rootExists() else { throw WriteError.destinationGone }
        let target = root.appendingPathComponent(relativePath)
        let hash = Self.hex(SHA256.hash(data: data))
        let size = Int64(data.count)
        let unchanged = WriteResult(relativePath: relativePath, size: size, sha256: hash, versionedPrevious: nil)
        var keepPrevious = true
        do {
            if let onDisk = try Self.sizeOfFile(at: target) {
                if let previous, previous.sha256 == hash, previous.size == size, onDisk == size { return unchanged }
                // Read only when the size says the file could be `data` or the app's last file.
                if onDisk == size || onDisk == previous?.size {
                    let diskHash = try await hashOfExisting(target)
                    if diskHash == hash { return unchanged }
                    keepPrevious = diskHash != previous?.sha256
                }
            }
        } catch {
            throw failure(error)
        }
        return try await write(relativePath: relativePath, expectedSize: size, keepPrevious: keepPrevious) { sink in
            try sink.write(data)
        }
    }

    /// The size of the file at `url`, or nil if there is none (ENOENT).
    private static func sizeOfFile(at url: URL) throws -> Int64? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return Int64(info.st_size) }
        if errno == ENOENT { return nil }
        throw POSIXError.current()
    }

    /// The size of the regular file at `relativePath`, or nil if there is none there (no
    /// file, something else, or it can't be looked at).
    func regularFileSize(_ relativePath: String) -> Int64? {
        var info = stat()
        guard lstat(root.appendingPathComponent(relativePath).path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Int64(info.st_size)
    }

    /// Whether something is at `relativePath` now.
    func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(relativePath).path)
    }

    /// Removes DewPoint's own temp files (`.partial-<uuid>-<name>`, regular files, over an
    /// hour old) left behind by a crash or a dropped connection. Only call it when this app
    /// is not writing to the destination. Stops early if its task is cancelled (see
    /// `PartialFiles.sweep`).
    public func cleanupPartials(wholeTree: Bool = true) throws -> PartialFiles.Sweep {
        guard rootExists() else { throw WriteError.destinationGone }
        return PartialFiles.sweep(root: root, now: now(), wholeTree: wholeTree, shouldStop: { Task.isCancelled })
    }

    // MARK: - Placing

    private func place(temp: URL, at target: URL, relativePath: String,
                       size: Int64, hash: String) async throws -> WriteResult {
        let fm = FileManager.default
        // Only if nothing is there, also one that appeared a moment ago.
        if try Self.moveExclusive(temp, to: target) {
            return WriteResult(relativePath: relativePath, size: size, sha256: hash, versionedPrevious: nil)
        }

        if try await readBack(target).hash == hash {
            try fm.removeItem(at: temp)
            return WriteResult(relativePath: relativePath, size: size, sha256: hash, versionedPrevious: nil)
        }

        let versioned = uniqueVersionPath(for: relativePath)
        let versionedURL = root.appendingPathComponent(versioned)
        try fm.createDirectory(at: versionedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: target, to: versionedURL)
        do {
            guard try Self.moveExclusive(temp, to: target) else {
                throw WriteError.io("Another file appeared at \(relativePath) while it was being copied")
            }
        } catch {
            // Put the old file back so the archive is not left without it (never over another).
            _ = try? Self.moveExclusive(versionedURL, to: target)
            throw error
        }
        return WriteResult(relativePath: relativePath, size: size, sha256: hash, versionedPrevious: versioned)
    }

    /// Moves `source` to `target` only if nothing is at `target`, in one step where the
    /// volume can (`RENAME_EXCL`); otherwise checks, then moves. Returns false, moving
    /// nothing, if something is there.
    /// Whether `renamex_np` failed with `code` because the volume can't rename exclusively.
    static func renameExclusiveUnsupported(_ code: Int32) -> Bool {
        [ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL].contains(code)
    }

    static func moveExclusive(_ source: URL, to target: URL) throws -> Bool {
        if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let code = errno
        if code == EEXIST { return false }
        guard renameExclusiveUnsupported(code) else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        // This volume can't rename exclusively. `moveItem` never replaces a file either.
        if FileManager.default.fileExists(atPath: target.path) { return false }
        try FileManager.default.moveItem(at: source, to: target)
        return true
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
        whenLookingForRoot?()
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// A vanished root wins over whatever error it caused, and so does a network error: a
    /// switched-off NAS stays listed as mounted, so its root still "exists" while writes time
    /// out. File system errors become `.io`; anything else (such as a `SourceReadError`) is
    /// passed through.
    private func failure(_ error: Error) -> Error {
        if error is CancellationError { return error }
        // The error first: looking for the root of a destination that isn't answering can hang.
        if Self.isNetworkLoss(error) || !rootExists() { return WriteError.destinationGone }
        if error is WriteError || error is SourceReadError { return error }
        guard error is POSIXError || error is CocoaError else { return error }
        if Self.isDiskFull(error) { return WriteError.destinationFull(error.localizedDescription) }
        return WriteError.io(error.localizedDescription)
    }

    /// True if the error, or any error under it, says the disk or the quota is full.
    static func isDiskFull(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 16 {
            if nsError.domain == NSPOSIXErrorDomain, [Int(ENOSPC), Int(EDQUOT)].contains(nsError.code) { return true }
            if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError { return true }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    private static let networkLossCodes: Set<Int> = [
        Int(ETIMEDOUT), Int(ENOTCONN), Int(EHOSTDOWN), Int(EHOSTUNREACH), Int(ENETDOWN), Int(ENETUNREACH),
    ]

    /// True if the error, or any error under it (NSUnderlyingErrorKey), is a POSIX network loss.
    static func isNetworkLoss(_ error: Error) -> Bool {
        if error is WriteError || error is CancellationError || error is SourceReadError { return false }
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

    /// Hashes the file through a fresh descriptor with caching off, so the bytes come from
    /// the destination rather than from what this Mac still remembers writing.
    /// `progressed` is called after each read.
    func uncachedSHA256(of url: URL, progressed: (() -> Void)? = nil) throws -> (hash: String, size: Int64) {
        let chunkSize = Self.chunkSize
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError.current() }
        defer { close(fd) }
        // Without this the read-back could come from this Mac's cache, so it would prove nothing.
        guard turnOffCaching(fd) != -1 else { throw WriteError.cachingUnsupported }
        var hasher = SHA256()
        var size: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            duringEachRead?()
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, chunkSize) }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError.current()
            }
            if count == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            size += Int64(count)
            progressed?()
        }
        return (Self.hex(hasher.finalize()), size)
    }

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

extension POSIXError {
    /// The error for the current `errno`.
    static func current() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// The sink `SafeWriter` hands a source: appends each chunk to the temp file and hashes it
/// on the way. Safe to call from any thread; calls are serialised, so chunks land in the
/// order they are given. Once finished or abandoned it refuses further writes, so a late
/// callback from a source cannot change a file that has been checked.
final class HashingFileSink: ByteSink, @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private var hasher = SHA256()
    private var size: Int64 = 0
    /// The first write error, thrown again by `finish` even if the source swallowed it.
    private var failed: Error?

    /// The first error writing to the file, if there was one.
    var writeError: Error? { lock.withLock { failed } }

    /// How far a copy has got, for `SafeWriter.stall`. Kept apart from `lock`, which a write
    /// holds for as long as it takes.
    struct Progress {
        var bytes: Int64 = 0
        var lastWrite: ContinuousClock.Instant?
        /// When the write under way began, if one is.
        var writeStarted: ContinuousClock.Instant?
    }

    private let progressLock = NSLock()
    private var current = Progress()
    var progress: Progress { progressLock.withLock { current } }
    private let duringEachWrite: (@Sendable () -> Void)?
    private let duringFinish: (@Sendable () -> Void)?

    init(creating url: URL, duringEachWrite: (@Sendable () -> Void)? = nil,
         duringFinish: (@Sendable () -> Void)? = nil) throws {
        self.duringEachWrite = duringEachWrite
        self.duringFinish = duringFinish
        fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError.current() }
        // Keep written pages out of the cache, so the read-back has less to find there.
        _ = fcntl(fd, F_NOCACHE, 1)
    }

    func write(_ data: Data) throws {
        try lock.withLock {
            if let failed { throw failed }
            guard fd >= 0 else { throw WriteError.io("Write after the file was closed") }
            progressLock.withLock { current.writeStarted = .now }
            defer {
                progressLock.withLock {
                    current.writeStarted = nil
                    current.lastWrite = .now
                }
            }
            duringEachWrite?()
            do {
                try data.withUnsafeBytes { bytes in
                    var offset = 0
                    while offset < bytes.count {
                        let count = Darwin.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                        if count < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError.current()
                        }
                        // Nothing written for a non-empty buffer would loop for ever.
                        if count == 0 { throw POSIXError(.EIO) }
                        offset += count
                    }
                }
            } catch {
                failed = error
                throw error
            }
            hasher.update(data: data)
            size += Int64(data.count)
            progressLock.withLock { current.bytes = size }
        }
    }

    /// Flushes the file to the destination and closes it. Returns the hash and size of
    /// everything the source handed over.
    func finish() throws -> (hash: String, size: Int64) {
        try lock.withLock {
            guard fd >= 0 else { throw WriteError.io("The file was already closed") }
            let descriptor = fd
            fd = -1
            if let failed {
                close(descriptor)
                throw failed
            }
            duringFinish?()
            guard fsync(descriptor) == 0 else {
                let error = POSIXError.current()
                close(descriptor)
                throw error
            }
            // On a network share, close can report a write the server refused.
            guard close(descriptor) == 0 else { throw POSIXError.current() }
            return (SafeWriter.hex(hasher.finalize()), size)
        }
    }

    /// Closes the file without checking anything, after a failure.
    func abandon() {
        lock.withLock {
            if fd >= 0 { close(fd) }
            fd = -1
        }
    }
}
