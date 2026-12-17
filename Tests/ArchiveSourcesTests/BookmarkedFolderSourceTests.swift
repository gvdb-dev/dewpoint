import Foundation
import Testing
@testable import ArchiveCore
@testable import ArchiveSources

@Suite struct BookmarkedFolderSourceTests {
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ new: T) { lock.withLock { value = new } }
    }

    private func tempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bookmarked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url.appendingPathComponent("a.txt"))
        return url
    }

    @Test func notFoundIsGone() async {
        let source = BookmarkedFolderSource(kind: .folderFile, folderName: "Scans") {
            throw CocoaError(.fileNoSuchFile)
        }
        await #expect(throws: SourceError.gone("Scans")) { try await source.scan() }
    }

    @Test func otherResolveFailuresAreAccessDenied() async {
        let source = BookmarkedFolderSource(kind: .driveFile, folderName: nil) {
            throw CocoaError(.fileReadNoPermission)
        }
        await #expect(throws: SourceError.accessDenied("iCloud Drive")) { try await source.scan() }
    }

    @Test func worksOnceTheBookmarkResolvesAgain() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let answer = Box<URL?>(nil)
        let calls = Box(0)
        let source = BookmarkedFolderSource(kind: .folderFile, folderName: "Scans") {
            calls.set(calls.get() + 1)
            guard let url = answer.get() else { throw CocoaError(.fileNoSuchFile) }
            return url
        }
        await #expect(throws: SourceError.gone("Scans")) { try await source.scan() }
        answer.set(folder)
        #expect(try await source.scan().map(\.name) == ["a.txt"])
        // Resolved once it worked, not on every scan.
        _ = try await source.scan()
        #expect(calls.get() == 2)
        #expect(source.scope == "folder:Scans")
    }

    @Test func aFolderThatGoesMissingIsResolvedAgain() async throws {
        let first = try tempFolder()
        let moved = try tempFolder()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: moved)
        }
        let answer = Box(first)
        let source = BookmarkedFolderSource(kind: .folderFile, folderName: "Scans") { answer.get() }
        _ = try await source.scan()
        try FileManager.default.removeItem(at: first)
        await #expect(throws: SourceError.self) { try await source.scan() }
        // The bookmark now finds it somewhere else.
        answer.set(moved)
        #expect(try await source.scan().map(\.name) == ["a.txt"])
    }

    @Test func recognisesNotFoundErrors() {
        #expect(BookmarkedFolderSource.isNotFound(CocoaError(.fileNoSuchFile)))
        #expect(BookmarkedFolderSource.isNotFound(CocoaError(.fileReadNoSuchFile)))
        #expect(BookmarkedFolderSource.isNotFound(POSIXError(.ENOENT)))
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: 256,
                              userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOENT) as NSError])
        #expect(BookmarkedFolderSource.isNotFound(wrapped))
        #expect(!BookmarkedFolderSource.isNotFound(CocoaError(.fileReadNoPermission)))
    }
}
