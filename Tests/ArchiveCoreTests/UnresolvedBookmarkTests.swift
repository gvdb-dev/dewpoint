import Foundation
import Testing
@testable import ArchiveCore

/// What a bookmark that didn't resolve at all counts as: only the clear cases ask for the
/// folder to be chosen again; the rest wait, as a NAS that is switched off does.
@Suite struct UnresolvedBookmarkTests {
    /// A bookmark to a folder on this Mac, and the error resolving it gives once the folder is gone.
    func deletedFolder() throws -> (Data, Error) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bookmark = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        try FileManager.default.removeItem(at: folder)
        var stale = false
        do {
            _ = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil,
                        bookmarkDataIsStale: &stale)
        } catch {
            return (bookmark, error)
        }
        Issue.record("resolved a deleted folder")
        return (bookmark, CocoaError(.fileNoSuchFile))
    }

    @Test func aFolderGoneFromThisMacIsChosenAgain() throws {
        let (bookmark, error) = try deletedFolder()
        #expect((error as NSError).code == CocoaError.fileNoSuchFile.rawValue)
        #expect(DestinationProblem.unresolved(bookmark, error: error) == .stale)
    }

    @Test func damagedBookmarkDataIsChosenAgain() throws {
        let data = Data("not a bookmark".utf8)
        var stale = false
        #expect(throws: (any Error).self) {
            _ = try URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
        }
        #expect(DestinationProblem.unresolved(data, error: CocoaError(.fileReadCorruptFile)) == .stale)
    }

    /// Anything not clearly one of those waits.
    @Test func everythingElseIsAway() throws {
        let (bookmark, _) = try deletedFolder()
        // Readable bookmark data said to be damaged, a timeout, a POSIX error, another code.
        #expect(DestinationProblem.unresolved(bookmark, error: CocoaError(.fileReadCorruptFile)) == .away)
        #expect(DestinationProblem.unresolved(bookmark, error: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))) == .away)
        #expect(DestinationProblem.unresolved(bookmark, error: CocoaError(.fileReadUnknown)) == .away)
        // Missing, with nothing known of the disk it was on: away.
        #expect(DestinationProblem.unresolved(Data("not a bookmark".utf8), error: CocoaError(.fileNoSuchFile)) == .away)
    }
}
