import Foundation
import Testing
@testable import ArchiveCore
@testable import ArchiveSources

private func makeTree() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "folder-source-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func write(_ text: String, _ root: URL, _ path: String) throws {
    let url = root.appending(path: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

@Test func scanListsFilesWithRelativeGroups() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    try write("a", root, "top.txt")
    try write("bb", root, "Work/2025/deep.pdf")
    let source = FolderSource(root: root, kind: .driveFile, folderName: nil)
    let items = try await source.scan().sorted { $0.id < $1.id }
    #expect(items.map(\.id) == ["drive/Work/2025/deep.pdf", "drive/top.txt"])
    #expect(items[0].group == "Work/2025")
    #expect(items[0].size == 2)
    #expect(items[1].group == nil)
    #expect(items.allSatisfy { $0.kind == .driveFile && $0.scope == "drive" })
}

@Test func scanSkipsDSStoreDotfilesAndPhotosLibraries() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    try write("x", root, ".DS_Store")
    try write("x", root, "Icon\r")
    try write("x", root, ".hidden/inner.txt")
    try write("x", root, ".doc.pdf.icloud")
    try write("x", root, "Pictures/My.photoslibrary/original.jpg")
    try write("x", root, "Notes.pages/Index/Document.iwa")
    try write("x", root, "keep.txt")
    let source = FolderSource(root: root, kind: .folderFile, folderName: "Scans")
    let ids = try await source.scan().map(\.id).sorted()
    #expect(ids == ["folder:Scans/Notes.pages/Index/Document.iwa", "folder:Scans/keep.txt"])
}

@Test func fingerprintChangesWhenFileChanges() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    try write("one", root, "f.txt")
    let source = FolderSource(root: root, kind: .driveFile, folderName: nil)
    let before = try await source.scan()[0].fingerprint
    try write("three", root, "f.txt")
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 100)],
                                          ofItemAtPath: root.appending(path: "f.txt").path)
    let after = try await source.scan()[0].fingerprint
    #expect(before != after)
}

@Test func exportCopiesBytes() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    try write("hello", root, "Sub/f.txt")
    let source = FolderSource(root: root, kind: .driveFile, folderName: nil)
    let item = try await source.scan()[0]
    let out = root.appending(path: "copy.txt")
    try await source.export(item, to: out)
    #expect(try String(contentsOf: out, encoding: .utf8) == "hello")
    await source.release(item)
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "Sub/f.txt").path))
}

@Test func exportOfMissingFileThrows() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    try write("hello", root, "f.txt")
    let source = FolderSource(root: root, kind: .driveFile, folderName: nil)
    let item = try await source.scan()[0]
    try FileManager.default.removeItem(at: root.appending(path: "f.txt"))
    await #expect(throws: (any Error).self) {
        try await source.export(item, to: root.appending(path: "out.txt"))
    }
}

@Test func missingRootIsGone() async {
    let root = FileManager.default.temporaryDirectory.appending(path: "nope-\(UUID().uuidString)")
    let source = FolderSource(root: root, kind: .folderFile, folderName: "X")
    await #expect(throws: SourceError.gone(root.path)) { _ = try await source.scan() }
}

@Test func unreadableRootIsAccessDenied() async throws {
    let root = try makeTree()
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
    let source = FolderSource(root: root, kind: .folderFile, folderName: "X")
    await #expect(throws: SourceError.accessDenied(root.path)) { _ = try await source.scan() }
}

@Test func unreadableSubfolderFailsTheScan() async throws {
    let root = try makeTree()
    let locked = root.appending(path: "Locked")
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        try? FileManager.default.removeItem(at: root)
    }
    try write("a", root, "ok.txt")
    try write("b", root, "Locked/secret.txt")
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
    let source = FolderSource(root: root, kind: .folderFile, folderName: "Scans")
    await #expect(throws: SourceError.accessDenied("Scans: Locked")) { _ = try await source.scan() }
}
