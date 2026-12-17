import ArchiveCore
import Foundation

/// iCloud Drive or a chosen folder. Scanning only reads metadata, so it never downloads
/// anything; export reads through a file coordinator, which downloads a cloud-only file,
/// and release gives such a file back (evicts it) afterwards.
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
        guard let walker = FileManager.default.enumerator(
            at: base, includingPropertiesForKeys: Self.resourceKeys,
            options: [.skipsHiddenFiles], errorHandler: { _, _ in true }) else {
            throw SourceError.accessDenied(root.path)
        }

        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        var items: [SourceItem] = []
        while let url = walker.nextObject() as? URL {
            if Task.isCancelled { throw CancellationError() }
            let name = url.lastPathComponent
            if name.hasPrefix(".") || name == "Icon\r" {
                walker.skipDescendants()
                continue
            }
            guard let values = try? url.resourceValues(forKeys: Set(Self.resourceKeys)) else { continue }
            if values.isDirectory == true {
                if url.pathExtension.lowercased() == "photoslibrary" { walker.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true else { continue }

            let full = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard full.hasPrefix(basePath) else { continue }
            let relative = String(full.dropFirst(basePath.count))
            let folder = relative.split(separator: "/").dropLast().joined(separator: "/")
            let size = Int64(values.fileSize ?? values.totalFileSize ?? 0)
            let modified = values.contentModificationDate ?? Date(timeIntervalSince1970: 0)
            items.append(SourceItem(
                id: "\(scope)/\(relative)", kind: kind, scope: scope, name: name,
                group: folder.isEmpty ? nil : folder, date: modified, size: size,
                fingerprint: "\(size)-\(modified.timeIntervalSince1970)"))
        }
        return items
    }

    public func export(_ item: SourceItem, to url: URL) async throws {
        let source = fileURL(for: item)
        let cloudOnly = (try? source.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?
            .ubiquitousItemDownloadingStatus == .notDownloaded
        lock.withLock {
            if cloudOnly { wasCloudOnly.insert(item.id) } else { wasCloudOnly.remove(item.id) }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .utility).async {
                var coordinationError: NSError?
                var copyError: Error?
                NSFileCoordinator(filePresenter: nil).coordinate(
                    readingItemAt: source, options: [], error: &coordinationError
                ) { readable in
                    do { try FileManager.default.copyItem(at: readable, to: url) } catch { copyError = error }
                }
                if let error = copyError ?? coordinationError {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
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
