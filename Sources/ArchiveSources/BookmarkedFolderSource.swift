import ArchiveCore
import Foundation

/// iCloud Drive or a chosen folder, reached through its bookmark. The bookmark is resolved
/// by `resolve` at the first scan, and again at the next scan after one fails, so a folder
/// whose bookmark didn't resolve (or that went missing) starts working again by itself once
/// it is back, without a relaunch. A bookmark that can't find its folder throws `.gone`
/// ("can't be found"); any other failure to resolve throws `.accessDenied`.
public final class BookmarkedFolderSource: Source, @unchecked Sendable {
    public let kinds: Set<ItemKind>
    public let folderName: String?
    public let scope: String

    private let kind: ItemKind
    private let resolve: @Sendable () throws -> URL
    private let log: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var folder: FolderSource?

    /// `resolve` resolves the bookmark (with its security-scoped access started) and
    /// returns the folder, or throws why not. `log` is told what each scan left out.
    public init(kind: ItemKind, folderName: String?, log: (@Sendable (String) -> Void)? = nil,
                resolve: @escaping @Sendable () throws -> URL) {
        self.log = log
        self.kind = kind
        self.folderName = folderName
        self.kinds = [kind]
        self.scope = kind == .driveFile ? "drive" : "folder:\(folderName ?? "")"
        self.resolve = resolve
    }

    private var label: String { folderName ?? "iCloud Drive" }

    public func scan(into sink: ScanSink) async throws {
        let folder = try current()
        do {
            try await folder.scan(into: sink)
        } catch SourceError.gone(let path) {
            // Resolve again next time: a bookmark follows a folder that was moved.
            lock.withLock { if self.folder === folder { self.folder = nil } }
            throw SourceError.gone(path)
        }
    }

    public func export(_ item: SourceItem, into sink: ByteSink) async throws {
        guard let folder = lock.withLock({ folder }) else { throw SourceError.accessDenied(label) }
        try await folder.export(item, into: sink)
    }

    public func release(_ item: SourceItem) async {
        await lock.withLock { folder }?.release(item)
    }

    private func current() throws -> FolderSource {
        if let folder = lock.withLock({ folder }) { return folder }
        let url: URL
        do {
            url = try resolve()
        } catch {
            throw Self.isNotFound(error) ? SourceError.gone(label) : SourceError.accessDenied(label)
        }
        let made = FolderSource(root: url, kind: kind, folderName: folderName, log: log)
        lock.withLock { folder = made }
        return made
    }

    /// File-not-found, from Foundation or POSIX, anywhere in the error's chain.
    static func isNotFound(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let ns = current, depth < 8 {
            if ns.domain == NSCocoaErrorDomain, ns.code == NSFileNoSuchFileError || ns.code == NSFileReadNoSuchFileError {
                return true
            }
            if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOENT) { return true }
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }
}
