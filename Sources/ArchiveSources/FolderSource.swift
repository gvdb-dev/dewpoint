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
    private let lock = NSLock()
    /// Ids of files that were cloud-only when export started.
    private var wasCloudOnly: Set<String> = []

    private static let resourceKeys: [URLResourceKey] = [
        .isRegularFileKey, .isDirectoryKey, .fileSizeKey, .totalFileSizeKey, .contentModificationDateKey,
    ]

    public init(root: URL, kind: ItemKind, folderName: String?) {
        precondition(kind != .folderFile || !(folderName ?? "").isEmpty, "a chosen folder needs a name")
        self.root = root
        self.kind = kind
        self.folderName = folderName
        self.kinds = [kind]
        self.scope = kind == .driveFile ? "drive" : "folder:\(folderName ?? "")"
    }

    public func scan() async throws -> [SourceItem] {
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: base.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SourceError.gone(root.path)
        }
        guard FileManager.default.isReadableFile(atPath: base.path),
              (try? FileManager.default.contentsOfDirectory(atPath: base.path)) != nil else {
            throw SourceError.accessDenied(root.path)
        }
        let cancelled = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[SourceItem], Error>) in
                DispatchQueue.global(qos: .utility).async {
                    do { continuation.resume(returning: try self.walk(base, cancelled: cancelled)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    /// A partial list would look like deletions to the ledger, so any failure fails the scan.
    private func walk(_ base: URL, cancelled: CancelFlag) throws -> [SourceItem] {
        // The enumerator reports fully resolved paths (/private/var, not /var), so compare against those.
        let real = realpath(base.path, nil).map { ptr -> String in
            defer { free(ptr) }
            return String(cString: ptr)
        } ?? base.path
        let basePath = real.hasSuffix("/") ? real : real + "/"
        let label = folderName ?? "iCloud Drive"
        let firstFailure = FirstFailure()
        func relativePath(_ url: URL) -> String {
            url.path.hasPrefix(basePath) ? String(url.path.dropFirst(basePath.count)) : url.lastPathComponent
        }
        guard let walker = FileManager.default.enumerator(
            at: base, includingPropertiesForKeys: Self.resourceKeys,
            options: [.skipsHiddenFiles], errorHandler: { url, _ in
                firstFailure.record(relativePath(url))
                return true
            }) else {
            throw SourceError.accessDenied(root.path)
        }

        var items: [SourceItem] = []
        while let url = walker.nextObject() as? URL {
            if cancelled.isSet { throw CancellationError() }
            let name = url.lastPathComponent
            if name.hasPrefix(".") || name == "Icon\r" {
                walker.skipDescendants()
                continue
            }
            guard let values = try? url.resourceValues(forKeys: Set(Self.resourceKeys)) else {
                firstFailure.record(relativePath(url))
                continue
            }
            if values.isDirectory == true {
                if url.pathExtension.lowercased() == "photoslibrary" { walker.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true else { continue }

            let relative = relativePath(url)
            let folder = relative.split(separator: "/").dropLast().joined(separator: "/")
            let size = Int64(values.fileSize ?? values.totalFileSize ?? 0)
            let modified = values.contentModificationDate ?? Date(timeIntervalSince1970: 0)
            items.append(SourceItem(
                id: "\(scope)/\(relative)", kind: kind, scope: scope, name: name,
                group: folder.isEmpty ? nil : folder, date: modified, size: size,
                fingerprint: "\(size)-\(modified.timeIntervalSince1970)"))
        }
        if let path = firstFailure.path { throw SourceError.accessDenied("\(label): \(path)") }
        return items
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
