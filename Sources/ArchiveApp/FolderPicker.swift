import AppKit
import ArchiveCore
import ArchiveSources
import Foundation

/// Open panels and security-scoped bookmarks for the folders the user picks.
@MainActor
enum FolderPicker {
    /// The user's real home folder (in the sandbox, NSHomeDirectory is the container).
    static let realHome: URL = {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return URL(fileURLWithPath: "/Users/\(NSUserName())", isDirectory: true)
    }()

    static let iCloudDrive = realHome.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)

    static func choose(message: String, prompt: String, startingAt start: URL?) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = message
        panel.prompt = prompt
        panel.directoryURL = start
        NSApp.activate()
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func bookmark(for url: URL) throws -> Data {
        try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
}

/// Security-scoped access to the source folders. Each folder's bookmark is resolved by its
/// `BookmarkedFolderSource` when the engine first scans it (and again after a failed scan),
/// on whatever thread the scan runs, so this is guarded by a lock. Access is held until the
/// next build of the sources.
final class SourceAccess: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [String: URL] = [:]
    private let log: ActivityLog

    init(log: ActivityLog) {
        self.log = log
    }

    /// Sources in the order of `AppSettings.activeScopes`. `renewed` is called with fresh
    /// bookmark data for a folder whose bookmark macOS called stale.
    func makeSources(_ settings: AppSettings, isPro: Bool,
                     renewed: @escaping @Sendable (_ id: String, _ bookmark: Data) -> Void) -> [any Source] {
        // The engine that used the old ones has stopped.
        let old: [URL] = lock.withLock {
            defer { held = [:] }
            return Array(held.values)
        }
        for url in old { url.stopAccessingSecurityScopedResource() }

        let log = log
        let logLine: @Sendable (String) -> Void = { line in log.write(line) }
        var sources: [any Source] = []
        if settings.photosOn {
            sources.append(PhotosSource(includeShared: settings.sharedAlbumsOn))
        }
        if settings.driveOn, let drive = settings.drive {
            sources.append(BookmarkedFolderSource(kind: .driveFile, folderName: nil, log: logLine) { [self] in
                try open(drive, label: "iCloud Drive", renewed: renewed)
            })
        }
        for folder in ProLimits.usableFolders(settings.folders, isPro: isPro) where folder.isOn {
            sources.append(BookmarkedFolderSource(kind: .folderFile, folderName: folder.name, log: logLine) { [self] in
                try open(folder, label: folder.name, renewed: renewed)
            })
        }
        return sources
    }

    private func open(_ folder: SourceFolder, label: String, renewed: @Sendable (String, Data) -> Void) throws -> URL {
        var stale = false
        let url: URL
        do {
            url = try URL(resolvingBookmarkData: folder.bookmark, options: [.withSecurityScope, .withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch {
            let ns = error as NSError
            log.write("\(label): bookmark didn't resolve: \(ns.domain) \(ns.code)")
            throw error
        }
        guard url.startAccessingSecurityScopedResource() else {
            log.write("\(label): access to \(url.path) wasn't granted")
            throw CocoaError(.fileReadNoPermission)
        }
        let previous: URL? = lock.withLock {
            defer { held[folder.id] = url }
            return held[folder.id]
        }
        previous?.stopAccessingSecurityScopedResource()
        if stale, let data = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil,
                                                   relativeTo: nil) {
            renewed(folder.id, data)
            log.write("\(label): bookmark was stale and has been renewed")
        }
        return url
    }
}
