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

/// A source whose folder can't be reached (its bookmark no longer resolves). It takes the
/// source's place so the engine shows "Can't read ..." instead of quietly skipping it.
struct UnavailableSource: Source {
    let kinds: Set<ItemKind>
    let folderName: String?
    let scope: String

    func scan() async throws -> [SourceItem] { throw SourceError.accessDenied(scope) }
    func export(_ item: SourceItem, into sink: ByteSink) async throws { throw SourceError.accessDenied(scope) }
    func release(_ item: SourceItem) async {}
}

/// The sources the engine reads, built from the settings, with security-scoped access to
/// each picked folder held until the next build.
@MainActor
final class SourceAccess {
    private var held: [URL] = []
    private let log: ActivityLog

    init(log: ActivityLog) {
        self.log = log
    }

    /// Sources in the order of `AppSettings.activeScopes`. `renewed` is called with fresh
    /// bookmark data for a folder whose bookmark macOS called stale.
    func makeSources(_ settings: AppSettings, isPro: Bool,
                     renewed: (_ id: String, _ bookmark: Data) -> Void) -> [any Source] {
        var started: [URL] = []
        var sources: [any Source] = []
        if settings.photosOn {
            sources.append(PhotosSource(includeShared: settings.sharedAlbumsOn))
        }
        if settings.driveOn, let drive = settings.drive {
            if let url = open(drive, renewed: renewed) {
                started.append(url)
                sources.append(FolderSource(root: url, kind: .driveFile, folderName: nil))
            } else {
                sources.append(UnavailableSource(kinds: [.driveFile], folderName: nil, scope: "drive"))
            }
        }
        for folder in ProLimits.usableFolders(settings.folders, isPro: isPro) where folder.isOn {
            if let url = open(folder, renewed: renewed) {
                started.append(url)
                sources.append(FolderSource(root: url, kind: .folderFile, folderName: folder.name))
            } else {
                sources.append(UnavailableSource(kinds: [.folderFile], folderName: folder.name,
                                                 scope: "folder:\(folder.name)"))
            }
        }
        // Access to the new set is held before the old is let go.
        for url in held { url.stopAccessingSecurityScopedResource() }
        held = started
        return sources
    }

    private func open(_ folder: SourceFolder, renewed: (String, Data) -> Void) -> URL? {
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: folder.bookmark, options: [.withSecurityScope, .withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            guard url.startAccessingSecurityScopedResource() else {
                log.write("\(folder.name): access to \(url.path) wasn't granted")
                return nil
            }
            if stale, let data = try? FolderPicker.bookmark(for: url) {
                renewed(folder.id, data)
                log.write("\(folder.name): bookmark was stale and has been renewed")
            }
            return url
        } catch {
            log.write("\(folder.name): bookmark didn't resolve: \(error.localizedDescription)")
            return nil
        }
    }
}
