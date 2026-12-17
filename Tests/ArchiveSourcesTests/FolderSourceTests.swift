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

/// Keeps every chunk it is given.
private final class RecordingSink: ByteSink, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []
    func write(_ data: Data) throws { lock.withLock { chunks.append(data) } }
    var received: [Data] { lock.withLock { chunks } }
}

private struct SinkFull: Error {}

private struct FailingSink: ByteSink {
    func write(_ data: Data) throws { throw SinkFull() }
}

@Test func exportStreamsTheExactBytes() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    // Two full chunks and a bit, so chunking and order both show.
    let bytes = Data((0..<(2 * 1_048_576 + 12_345)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 11) })
    try FileManager.default.createDirectory(at: root.appending(path: "Sub"), withIntermediateDirectories: true)
    try bytes.write(to: root.appending(path: "Sub/f.bin"))
    let source = FolderSource(root: root, kind: .driveFile, folderName: nil)
    let item = try await source.scan()[0]
    let sink = RecordingSink()
    try await source.export(item, into: sink)
    #expect(sink.received.map(\.count) == [1_048_576, 1_048_576, 12_345])
    #expect(sink.received.reduce(Data(), +) == bytes)
    await source.release(item)
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "Sub/f.bin").path))
}

@Test func exportThroughSafeWriterIsVerified() async throws {
    let root = try makeTree()
    let archive = try makeTree()
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: archive)
    }
    let bytes = Data((0..<1_500_000).map { UInt8(truncatingIfNeeded: $0 / 3) })
    try bytes.write(to: root.appending(path: "f.bin"))
    let source = FolderSource(root: root, kind: .driveFile, folderName: nil)
    let item = try await source.scan()[0]
    let result = try await SafeWriter(root: archive).write(relativePath: "Drive/f.bin", expectedSize: item.size) { sink in
        try await source.export(item, into: sink)
    }
    #expect(try Data(contentsOf: archive.appending(path: "Drive/f.bin")) == bytes)
    #expect(result.size == Int64(bytes.count))
}

@Test func sinkErrorEndsTheExport() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    try write("hello", root, "f.txt")
    let source = FolderSource(root: root, kind: .driveFile, folderName: nil)
    let item = try await source.scan()[0]
    await #expect(throws: SinkFull.self) { try await source.export(item, into: FailingSink()) }
}

@Test func exportOfMissingFileThrows() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    try write("hello", root, "f.txt")
    let source = FolderSource(root: root, kind: .driveFile, folderName: nil)
    let item = try await source.scan()[0]
    try FileManager.default.removeItem(at: root.appending(path: "f.txt"))
    await #expect(throws: (any Error).self) {
        try await source.export(item, into: RecordingSink())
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

/// Counts the chunks a scan hands over.
private final class ChunkCounter: ScanSink, @unchecked Sendable {
    let sizes = NSLock()
    private var counts: [Int] = []
    var chunkSizes: [Int] { sizes.withLock { counts } }
    func record(_ items: [SourceItem]) async throws { sizes.withLock { counts.append(items.count) } }
    func gone(idPrefixes prefixes: [String]) async throws {}
    func seen(idPrefixes prefixes: [String]) async throws {}
}

@Test func folderScanRecordsInChunks() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    for n in 0..<(2 * ScanChunk.size + 1) { try write("x", root, "f\(n).txt") }
    let source = FolderSource(root: root, kind: .driveFile, folderName: nil)
    let counter = ChunkCounter()
    try await source.scan(into: counter)
    #expect(counter.chunkSizes == [ScanChunk.size, ScanChunk.size, 1])
}

@Test func folderScanStopsWhenCancelled() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    for n in 0..<(2 * ScanChunk.size) { try write("x", root, "f\(n).txt") }
    let source = FolderSource(root: root, kind: .driveFile, folderName: nil)
    let task = Task { try await source.scan() }
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
}

@Test func relativePathIsUnderTheFolder() throws {
    #expect(try FolderSource.relativePath(of: "/base/Work/a.txt", under: "/base/") == "Work/a.txt")
}

@Test func fileOutsideTheFolderFailsRatherThanLosingItsFolders() {
    // Falling back to the bare name would copy it to the wrong place in the archive.
    #expect(throws: (any Error).self) { try FolderSource.relativePath(of: "/elsewhere/Work/a.txt", under: "/base/") }
}

@Test func scanLogsWhatItSkipped() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    try write("x", root, ".DS_Store")
    try write("x", root, "Icon\r")
    try write("x", root, ".hidden/inner.txt")
    try write("x", root, "flagged.txt")
    #expect(chflags(root.appending(path: "flagged.txt").path, UInt32(UF_HIDDEN)) == 0)
    try write("x", root, "Pictures/My.photoslibrary/original.jpg")
    try write("x", root, "keep.txt")
    try FileManager.default.createSymbolicLink(at: root.appending(path: "link.txt"),
                                               withDestinationURL: root.appending(path: "keep.txt"))
    let lines = LockedLines()
    let source = FolderSource(root: root, kind: .folderFile, folderName: "Scans", log: { lines.add($0) })
    let ids = try await source.scan().map(\.id)
    #expect(ids == ["folder:Scans/keep.txt"])
    #expect(lines.all == ["Scans: skipped 4 hidden files, 1 link, 1 package"])
}

@Test func scanWithNothingSkippedLogsNothing() async throws {
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    try write("x", root, "keep.txt")
    let lines = LockedLines()
    let source = FolderSource(root: root, kind: .driveFile, folderName: nil, log: { lines.add($0) })
    _ = try await source.scan()
    #expect(lines.all.isEmpty)
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    func add(_ line: String) { lock.withLock { lines.append(line) } }
}

@Test func skippedFileNeverHidesAFolderAfterIt() async throws {
    // A folder's custom icon file (Icon\r) is skipped; that must not skip the next folder.
    let root = try makeTree()
    defer { try? FileManager.default.removeItem(at: root) }
    let folders = ["A", "B", "C", "D", "E", "F", "G"]
    try write("x", root, "Icon\r")
    for folder in folders {
        try write("x", root, "\(folder)/Icon\r")
        try write("x", root, "\(folder)/\(folder).txt")
    }
    let source = FolderSource(root: root, kind: .folderFile, folderName: "Scans")
    let ids = try await source.scan().map(\.id).sorted()
    #expect(ids == folders.map { "folder:Scans/\($0)/\($0).txt" })
}
