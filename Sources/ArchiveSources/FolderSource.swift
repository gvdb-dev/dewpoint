import ArchiveCore
import Foundation

/// iCloud Drive or a chosen folder. Scanning only reads metadata, so it never downloads
/// anything; export streams the file through a file coordinator, which downloads a
/// cloud-only file, and release gives such a file back (evicts it) afterwards.
public final class FolderSource: Source, @unchecked Sendable {
    public let kinds: Set<ItemKind>
    public let folderName: String?
    public let scope: String

    private let root: URL
    private let kind: ItemKind
    /// Told, once per scan, what the scan left out, if anything.
    private let log: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    /// Ids of files that were cloud-only when export started.
    private var wasCloudOnly: Set<String> = []

    private static let resourceKeys: [URLResourceKey] = [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey, .fileSizeKey, .totalFileSizeKey,
        .contentModificationDateKey,
    ]

    public init(root: URL, kind: ItemKind, folderName: String?, log: (@Sendable (String) -> Void)? = nil) {
        precondition(kind != .folderFile || !(folderName ?? "").isEmpty, "a chosen folder needs a name")
        self.root = root
        self.kind = kind
        self.log = log
        self.folderName = folderName
        self.kinds = [kind]
        self.scope = kind == .driveFile ? "drive" : "folder:\(folderName ?? "")"
    }

    public func scan(into sink: ScanSink) async throws {
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: base.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SourceError.gone(root.path)
        }
        guard FileManager.default.isReadableFile(atPath: base.path),
              (try? FileManager.default.contentsOfDirectory(atPath: base.path)) != nil else {
            throw SourceError.accessDenied(root.path)
        }
        try await runWalk(into: sink) { cancelled, emit in
            try self.walk(base, cancelled: cancelled, emit: emit)
        }
    }

    /// Emits the files in chunks as it finds them. A scan that ends early would look like
    /// deletions, so any failure to read part of the folder fails the whole scan, after the
    /// walk (what was emitted is only ever added to the ledger, never taken from it).
    private func walk(_ base: URL, cancelled: CancelFlag, emit: @escaping @Sendable (ScanEvent) -> Void) throws {
        // The enumerator reports fully resolved paths (/private/var, not /var), so compare against those.
        let real = realpath(base.path, nil).map { ptr -> String in
            defer { free(ptr) }
            return String(cString: ptr)
        } ?? base.path
        let basePath = real.hasSuffix("/") ? real : real + "/"
        let label = folderName ?? "iCloud Drive"
        let firstFailure = FirstFailure()
        // Hidden files are left out here, not by the enumerator, so they can be counted.
        guard let walker = FileManager.default.enumerator(
            at: base, includingPropertiesForKeys: Self.resourceKeys,
            options: [], errorHandler: { url, _ in
                firstFailure.record((try? Self.relativePath(of: url.path, under: basePath)) ?? url.path)
                return true
            }) else {
            throw SourceError.accessDenied(root.path)
        }

        var chunk = ChunkBuffer(emit)
        var skipped = Skipped()
        while let url = walker.nextObject() as? URL {
            if cancelled.isSet { throw CancellationError() }
            let name = url.lastPathComponent
            if name.hasPrefix(".") || name == "Icon\r" {
                // Only ever for a folder: called after a file, the enumerator skips the
                // next folder it finds instead.
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { walker.skipDescendants() }
                skipped.hidden += 1
                continue
            }
            guard let values = try? url.resourceValues(forKeys: Set(Self.resourceKeys)) else {
                firstFailure.record((try? Self.relativePath(of: url.path, under: basePath)) ?? url.path)
                continue
            }
            if values.isHidden == true {
                if values.isDirectory == true { walker.skipDescendants() }
                skipped.hidden += 1
                continue
            }
            if values.isSymbolicLink == true {
                skipped.links += 1
                continue
            }
            if values.isDirectory == true {
                if url.pathExtension.lowercased() == "photoslibrary" {
                    walker.skipDescendants()
                    skipped.packages += 1
                }
                continue
            }
            guard values.isRegularFile == true else { continue }

            let relative = try Self.relativePath(of: url.path, under: basePath)
            let folder = relative.split(separator: "/").dropLast().joined(separator: "/")
            let size = Int64(values.fileSize ?? values.totalFileSize ?? 0)
            let modified = values.contentModificationDate ?? Date(timeIntervalSince1970: 0)
            chunk.append(SourceItem(
                id: "\(scope)/\(relative)", kind: kind, scope: scope, name: name,
                group: folder.isEmpty ? nil : folder, date: modified, size: size,
                fingerprint: "\(size)-\(modified.timeIntervalSince1970)"))
        }
        chunk.flush()
        if let summary = skipped.summary { log?("\(label): skipped \(summary)") }
        if let path = firstFailure.path { throw SourceError.accessDenied("\(label): \(path)") }
    }

    /// The path of a file the walk found, from the folder (`basePath` ends in "/"). Throws
    /// for one outside it: its place in the archive can't be known, and its bare name would
    /// put it in the wrong folder there.
    static func relativePath(of path: String, under basePath: String) throws -> String {
        guard path.hasPrefix(basePath), path.count > basePath.count else { throw OutsideTheFolder(path: path) }
        return String(path.dropFirst(basePath.count))
    }

    struct OutsideTheFolder: Error, LocalizedError {
        let path: String
        var errorDescription: String? { "a file was found outside the folder: \(path)" }
    }

    /// What a scan left out, for its one line in the log.
    private struct Skipped {
        var hidden = 0
        var links = 0
        var packages = 0

        /// "12 hidden files, 3 links", or nil if nothing was skipped.
        var summary: String? {
            let parts = [(hidden, "hidden file"), (links, "link"), (packages, "package")]
                .filter { $0.0 > 0 }
                .map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
    }

    /// Bytes read from the file per write to the sink.
    static let chunkSize = 1_048_576

    public func export(_ item: SourceItem, into sink: ByteSink) async throws {
        let source = fileURL(for: item)
        let cloudOnly = (try? source.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?
            .ubiquitousItemDownloadingStatus == .notDownloaded
        lock.withLock {
            if cloudOnly { wasCloudOnly.insert(item.id) } else { wasCloudOnly.remove(item.id) }
        }
        let cancelled = CancelFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    var coordinationError: NSError?
                    var readError: Error?
                    NSFileCoordinator(filePresenter: nil).coordinate(
                        readingItemAt: source, options: [], error: &coordinationError
                    ) { readable in
                        do { try Self.stream(readable, into: sink, cancelled: cancelled) } catch { readError = error }
                    }
                    if let error = readError ?? coordinationError {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    /// Hands the file's bytes to the sink in order, `chunkSize` at a time. Reads with POSIX
    /// `read` into one reused buffer: `FileHandle.read` returns autoreleased data, and on this
    /// queue nothing drains the pool until the file ends, so a large file would be held in
    /// memory whole.
    static func stream(_ url: URL, into sink: ByteSink, cancelled: CancelFlag) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            if cancelled.isSet { throw CancellationError() }
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, chunkSize) }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if count == 0 { return }
            try sink.write(Data(buffer[..<count]))
        }
    }

    public func release(_ item: SourceItem) async {
        let wasCloud = lock.withLock { wasCloudOnly.remove(item.id) != nil }
        guard wasCloud else { return }
        try? FileManager.default.evictUbiquitousItem(at: fileURL(for: item))
    }

    private func fileURL(for item: SourceItem) -> URL {
        var url = root
        for part in (item.group ?? "").split(separator: "/") { url.append(path: String(part)) }
        return url.appending(path: item.name)
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

private final class FirstFailure: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var path: String?
    func record(_ relative: String) { lock.withLock { if path == nil { path = relative } } }
}
