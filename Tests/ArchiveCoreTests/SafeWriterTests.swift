import CryptoKit
import Foundation
import Testing
@testable import ArchiveCore

private func makeRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("safewriter-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func write(_ text: String) -> @Sendable (URL) async throws -> Void {
    { url in try Data(text.utf8).write(to: url) }
}

private func partials(in root: URL) -> [String] {
    let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
        .compactMap { ($0 as? URL)?.lastPathComponent } ?? []
    return files.filter { $0.hasPrefix(".partial-") }
}

private struct Boom: Error {}

@Suite struct SafeWriterTests {
    @Test func newFileLandsUnderRealName() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try await SafeWriter(root: root).write(relativePath: "Photos/2026/03/a.jpg", expectedSize: nil, produce: write("abc"))
        let target = root.appendingPathComponent("Photos/2026/03/a.jpg")
        #expect(try String(contentsOf: target, encoding: .utf8) == "abc")
        #expect(result.relativePath == "Photos/2026/03/a.jpg")
        #expect(result.size == 3)
        #expect(result.sha256 == SHA256.hash(data: Data("abc".utf8)).map { String(format: "%02x", $0) }.joined())
        #expect(result.versionedPrevious == nil)
        #expect(partials(in: root).isEmpty)
    }

    @Test func failedProduceLeavesNoRealFile() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: Boom.self) {
            try await SafeWriter(root: root).write(relativePath: "d/a.jpg", expectedSize: nil) { url in
                try Data([1, 2]).write(to: url)
                throw Boom()
            }
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("d/a.jpg").path))
        #expect(partials(in: root).isEmpty)
    }

    @Test func wrongSizeIsRejected() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: WriteError.sizeMismatch(expected: 10, got: 3)) {
            try await SafeWriter(root: root).write(relativePath: "a.jpg", expectedSize: 10, produce: write("abc"))
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("a.jpg").path))
        #expect(partials(in: root).isEmpty)
    }

    @Test func changedFileMovesOldToVersions() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = utc("2026-12-17T09:05:03Z")
        let writer = SafeWriter(root: root, now: { now })
        _ = try await writer.write(relativePath: "Drive/n.txt", expectedSize: nil, produce: write("old"))
        let result = try await writer.write(relativePath: "Drive/n.txt", expectedSize: nil, produce: write("new"))
        #expect(try String(contentsOf: root.appendingPathComponent("Drive/n.txt"), encoding: .utf8) == "new")
        let versioned = ".versions/Drive/n.txt/2026-12-17 090503 n.txt"
        #expect(result.versionedPrevious == versioned)
        #expect(try String(contentsOf: root.appendingPathComponent(versioned), encoding: .utf8) == "old")
        #expect(partials(in: root).isEmpty)
    }

    @Test func twoChangesInTheSameSecondKeepBothOldVersions() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = utc("2026-12-17T09:05:03Z")
        let writer = SafeWriter(root: root, now: { now })
        for text in ["one", "two", "three"] {
            _ = try await writer.write(relativePath: "n.txt", expectedSize: nil, produce: write(text))
        }
        let dir = root.appendingPathComponent(".versions/n.txt")
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .map { try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
        #expect(Set(contents) == ["one", "two"])
    }

    @Test func sameContentIsANoOp() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = SafeWriter(root: root)
        _ = try await writer.write(relativePath: "a.txt", expectedSize: nil, produce: write("abc"))
        let result = try await writer.write(relativePath: "a.txt", expectedSize: nil, produce: write("abc"))
        #expect(result.versionedPrevious == nil)
        #expect(result.size == 3)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".versions").path))
        #expect(partials(in: root).isEmpty)
    }

    @Test func missingRootIsDestinationGone() async throws {
        let root = try makeRoot()
        try FileManager.default.removeItem(at: root)
        await #expect(throws: WriteError.destinationGone) {
            try await SafeWriter(root: root).write(relativePath: "a.txt", expectedSize: nil, produce: write("abc"))
        }
    }

    @Test func rootVanishingDuringProduceIsDestinationGone() async throws {
        let root = try makeRoot()
        await #expect(throws: WriteError.destinationGone) {
            try await SafeWriter(root: root).write(relativePath: "a.txt", expectedSize: nil) { url in
                try Data("abc".utf8).write(to: url)
                try FileManager.default.removeItem(at: root)
            }
        }
    }

    @Test func networkErrorsAreDestinationGoneEvenIfRootExists() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for code in [ETIMEDOUT, ENOTCONN, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH] {
            // What a write to a switched-off NAS throws: Cocoa 512 wrapping the POSIX error.
            let nested = NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code))])
            await #expect(throws: WriteError.destinationGone) {
                try await SafeWriter(root: root).write(relativePath: "a.txt", expectedSize: nil) { _ in throw nested }
            }
        }
        #expect(FileManager.default.fileExists(atPath: root.path))
    }

    @Test func otherPosixErrorsAreNotDestinationGone() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))])
        do {
            _ = try await SafeWriter(root: root).write(relativePath: "a.txt", expectedSize: nil) { _ in throw nested }
            Issue.record("expected a throw")
        } catch {
            #expect(error as? WriteError != .destinationGone)
        }
    }

    @Test func longNamesStillGetATempFile() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = String(repeating: "a", count: 251) + ".jpg"
        _ = try await SafeWriter(root: root).write(relativePath: name, expectedSize: nil, produce: write("abc"))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path))
    }

    @Test func cleanupRemovesOnlyPartials() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("x"), withIntermediateDirectories: true)
        try Data("1".utf8).write(to: root.appendingPathComponent("a.jpg"))
        try Data("2".utf8).write(to: root.appendingPathComponent("x/.partial-1-b.jpg"))
        #expect(try SafeWriter(root: root).cleanupPartials() == 1)
        #expect(fm.fileExists(atPath: root.appendingPathComponent("a.jpg").path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("x/.partial-1-b.jpg").path))
    }
}
