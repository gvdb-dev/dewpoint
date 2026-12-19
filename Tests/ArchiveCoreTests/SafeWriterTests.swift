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

private func write(_ text: String) -> @Sendable (ByteSink) async throws -> Void {
    { sink in try sink.write(Data(text.utf8)) }
}

private func hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
        do {
            _ = try await SafeWriter(root: root).write(relativePath: "d/a.jpg", expectedSize: nil) { sink in
                try sink.write(Data([1, 2]))
                throw Boom()
            }
            Issue.record("expected a throw")
        } catch let error as SourceReadError {
            #expect(error.underlying is Boom)
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("d/a.jpg").path))
        #expect(partials(in: root).isEmpty)
    }

    @Test func sourceNetworkErrorIsASourceReadError() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // iCloud timing out while it downloads the file: the destination is fine.
        let nested = NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))])
        do {
            _ = try await SafeWriter(root: root).write(relativePath: "a.txt", expectedSize: nil) { _ in throw nested }
            Issue.record("expected a throw")
        } catch let error as SourceReadError {
            #expect((error.underlying as NSError).code == 512)
        }
    }

    @Test func sourceErrorsAndCancellationPassThrough() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: SourceError.gone("x")) {
            try await SafeWriter(root: root).write(relativePath: "a.txt", expectedSize: nil) { _ in
                throw SourceError.gone("x")
            }
        }
        await #expect(throws: CancellationError.self) {
            try await SafeWriter(root: root).write(relativePath: "a.txt", expectedSize: nil) { _ in
                throw CancellationError()
            }
        }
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
            try await SafeWriter(root: root).write(relativePath: "a.txt", expectedSize: nil) { sink in
                try sink.write(Data("abc".utf8))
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
            var writer = SafeWriter(root: root)
            writer.beforeReadBack = { _ in throw nested }
            await #expect(throws: WriteError.destinationGone) {
                try await writer.write(relativePath: "a.txt", expectedSize: nil, produce: write("abc"))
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

    @Test func sourceHashMatchesReadBack() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // More than one read-back chunk, handed over in uneven pieces.
        let bytes = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 7) })
        let readBacks = Locked<[String]>([])
        var writer = SafeWriter(root: root)
        writer.beforeReadBack = { url in readBacks.update { $0.append(url.lastPathComponent) } }
        let result = try await writer.write(relativePath: "Photos/big.mov", expectedSize: Int64(bytes.count)) { sink in
            var offset = 0
            for size in [1, 700_000, 1_048_576, 3] + Array(repeating: 1_000_000, count: 3) where offset < bytes.count {
                let end = min(bytes.count, offset + size)
                try sink.write(bytes.subdata(in: offset..<end))
                offset = end
            }
        }
        #expect(result.sha256 == hex(bytes))
        #expect(result.size == Int64(bytes.count))
        #expect(try Data(contentsOf: root.appendingPathComponent("Photos/big.mov")) == bytes)
        #expect(readBacks.get().count == 1)
        #expect(readBacks.get().first?.hasPrefix(".partial-") == true)
        #expect(partials(in: root).isEmpty)
    }

    @Test func emptyFileIsVerified() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try await SafeWriter(root: root).write(relativePath: "e.txt", expectedSize: nil) { _ in }
        #expect(result.size == 0)
        #expect(result.sha256 == hex(Data()))
        #expect(try Data(contentsOf: root.appendingPathComponent("e.txt")).isEmpty)
    }

    @Test func mismatchIsNotRenamed() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var writer = SafeWriter(root: root)
        writer.beforeReadBack = { url in try flipFirstByte(url) }
        await #expect(throws: WriteError.verifyFailed) {
            try await writer.write(relativePath: "Photos/a.jpg", expectedSize: 3, produce: write("abc"))
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Photos/a.jpg").path))
        #expect(partials(in: root).isEmpty)
    }

    @Test func mismatchLeavesTheOldFileInPlace() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var writer = SafeWriter(root: root)
        _ = try await writer.write(relativePath: "n.txt", expectedSize: nil, produce: write("old"))
        writer.beforeReadBack = { url in try flipFirstByte(url) }
        await #expect(throws: WriteError.verifyFailed) {
            try await writer.write(relativePath: "n.txt", expectedSize: nil, produce: write("new"))
        }
        #expect(try String(contentsOf: root.appendingPathComponent("n.txt"), encoding: .utf8) == "old")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".versions").path))
        #expect(partials(in: root).isEmpty)
    }

    @Test func networkLossDuringReadBackIsDestinationGone() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var writer = SafeWriter(root: root)
        writer.beforeReadBack = { _ in
            throw NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))])
        }
        await #expect(throws: WriteError.destinationGone) {
            try await writer.write(relativePath: "a.txt", expectedSize: nil, produce: write("abc"))
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("a.txt").path))
        // Removed from another thread, as the destination may not be answering.
        #expect(await eventually { partials(in: root).isEmpty })
    }

    @Test func cachingThatCantBeTurnedOffIsItsOwnError() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var writer = SafeWriter(root: root)
        writer.turnOffCaching = { _ in -1 }
        await #expect(throws: WriteError.cachingUnsupported) {
            try await writer.write(relativePath: "a.txt", expectedSize: nil, produce: write("abc"))
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("a.txt").path))
        #expect(partials(in: root).isEmpty)
    }

    @Test func lateWritesAreRefused() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let kept = Locked<ByteSink?>(nil)
        _ = try await SafeWriter(root: root).write(relativePath: "a.txt", expectedSize: nil) { sink in
            kept.set(sink)
            try sink.write(Data("abc".utf8))
        }
        // A source callback that arrives after the export returned must not touch the file.
        #expect(throws: WriteError.self) { try kept.get()?.write(Data("x".utf8)) }
        #expect(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8) == "abc")
    }

    @Test func writeIfChangedSkipsSameContent() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = utc("2026-12-17T09:05:03Z")
        let readBacks = Locked(0)
        var writer = SafeWriter(root: root, now: { now })
        writer.beforeReadBack = { _ in readBacks.update { $0 += 1 } }

        let first = try await writer.writeIfChanged(relativePath: "Albums/Trip.txt", data: Data("a\n".utf8))
        #expect(first.sha256 == hex(Data("a\n".utf8)))
        #expect(readBacks.get() == 1)

        let same = try await writer.writeIfChanged(relativePath: "Albums/Trip.txt", data: Data("a\n".utf8))
        #expect(same.sha256 == first.sha256)
        #expect(same.versionedPrevious == nil)
        #expect(readBacks.get() == 1)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".versions").path))

        let changed = try await writer.writeIfChanged(relativePath: "Albums/Trip.txt", data: Data("a\nb\n".utf8),
                                                      previous: (first.sha256, first.size))
        #expect(readBacks.get() == 2)
        #expect(changed.versionedPrevious == nil)
        #expect(try String(contentsOf: root.appendingPathComponent("Albums/Trip.txt"), encoding: .utf8) == "a\nb\n")
        #expect(partials(in: root).isEmpty)
    }

    @Test func appFilesAreNotVersioned() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = SafeWriter(root: root, now: { utc("2026-12-17T09:05:03Z") })
        let first = try await writer.writeIfChanged(relativePath: "SHA256SUMS", data: Data("one\n".utf8))
        let changed = try await writer.writeIfChanged(relativePath: "SHA256SUMS", data: Data("one\ntwo\n".utf8),
                                                      previous: (first.sha256, first.size))
        // Replaced in place, still through a verified temp file, with no old version kept.
        #expect(changed.versionedPrevious == nil)
        #expect(try String(contentsOf: root.appendingPathComponent("SHA256SUMS"), encoding: .utf8) == "one\ntwo\n")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".versions").path))
        #expect(partials(in: root).isEmpty)

        // A user file at the same writer still keeps its old version.
        _ = try await writer.write(relativePath: "Drive/n.txt", expectedSize: 1) { try $0.write(Data("a".utf8)) }
        let user = try await writer.write(relativePath: "Drive/n.txt", expectedSize: 1) { try $0.write(Data("b".utf8)) }
        #expect(user.versionedPrevious == ".versions/Drive/n.txt/2026-12-17 090503 n.txt")
    }

    @Test func existingUserFileIsVersionedNotReplaced() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = SafeWriter(root: root, now: { utc("2026-12-17T09:05:03Z") })
        let target = root.appendingPathComponent("SHA256SUMS")
        try Data("mine\n".utf8).write(to: target)

        // Not what the app wrote last (nothing, or something else): kept as an old version.
        let first = try await writer.writeIfChanged(relativePath: "SHA256SUMS", data: Data("ours\n".utf8))
        #expect(first.versionedPrevious == ".versions/SHA256SUMS/2026-12-17 090503 SHA256SUMS")
        try Data("mine again\n".utf8).write(to: target)
        let second = try await writer.writeIfChanged(relativePath: "SHA256SUMS", data: Data("ours\n".utf8),
                                                     previous: (first.sha256, first.size))
        #expect(second.versionedPrevious != nil)
        let kept = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(".versions/SHA256SUMS").path)
        #expect(kept.count == 2)
        #expect(try String(contentsOf: target, encoding: .utf8) == "ours\n")
    }

    @Test func unchangedAppFileIsNotRead() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let reads = Locked(0)
        var writer = SafeWriter(root: root)
        writer.turnOffCaching = { fd in reads.update { $0 += 1 }; return fcntl(fd, F_NOCACHE, 1) }
        let data = Data("same\n".utf8)
        let first = try await writer.writeIfChanged(relativePath: "SHA256SUMS", data: data)
        let readsAfterWrite = reads.get()
        try await writer.writeIfChanged(relativePath: "SHA256SUMS", data: data, previous: (first.sha256, first.size))
        #expect(reads.get() == readsAfterWrite)
        // Gone, it is written again.
        try FileManager.default.removeItem(at: root.appendingPathComponent("SHA256SUMS"))
        try await writer.writeIfChanged(relativePath: "SHA256SUMS", data: data, previous: (first.sha256, first.size))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("SHA256SUMS").path))
    }

    @Test func writeIfChangedIsVerified() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var writer = SafeWriter(root: root)
        writer.beforeReadBack = { url in try flipFirstByte(url) }
        await #expect(throws: WriteError.verifyFailed) {
            try await writer.writeIfChanged(relativePath: "Albums/Trip.txt", data: Data("a\n".utf8))
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Albums/Trip.txt").path))
        #expect(partials(in: root).isEmpty)
    }

    @Test func volumesThatCantRenameExclusivelyFallBack() {
        for code in [ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL] { #expect(SafeWriter.renameExclusiveUnsupported(code)) }
        for code in [EEXIST, EACCES, EIO, ETIMEDOUT] { #expect(!SafeWriter.renameExclusiveUnsupported(code)) }
    }

    @Test func placingNeverReplacesAFileThatAppeared() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let temp = root.appendingPathComponent("temp"), target = root.appendingPathComponent("target")
        try Data("new".utf8).write(to: temp)
        try Data("theirs".utf8).write(to: target)
        #expect(try SafeWriter.moveExclusive(temp, to: target) == false)
        #expect(try Data(contentsOf: target) == Data("theirs".utf8))
        #expect(try Data(contentsOf: temp) == Data("new".utf8))
        try FileManager.default.removeItem(at: target)
        #expect(try SafeWriter.moveExclusive(temp, to: target) == true)
        #expect(try Data(contentsOf: target) == Data("new".utf8))
        #expect(!FileManager.default.fileExists(atPath: temp.path))
    }

    @Test func cleanupRemovesOnlyPartials() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("x"), withIntermediateDirectories: true)
        try Data("1".utf8).write(to: root.appendingPathComponent("a.jpg"))
        let name = "x/.partial-\(UUID().uuidString)-b.jpg"
        try Data("2".utf8).write(to: root.appendingPathComponent(name))
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)],
                             ofItemAtPath: root.appendingPathComponent(name).path)
        #expect(try SafeWriter(root: root).cleanupPartials().removed == 1)
        #expect(fm.fileExists(atPath: root.appendingPathComponent("a.jpg").path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent(name).path))
    }
}

/// F7: no copy waits for ever on a source or a destination that stopped answering.
@Suite struct SafeWriterStallTests {
    private static let quick = StallLimits(quiet: .milliseconds(200), perMBBeforeFirstByte: .milliseconds(300),
                                           write: .milliseconds(200))

    /// Waits, whatever cancellation says, until `release` is set.
    private static func hang(until release: Locked<Bool>) async {
        while !release.get() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func aSourceThatHandsOverNothingIsGivenUpOn() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let release = Locked(false)
        defer { release.set(true) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = Self.quick
        let started = ContinuousClock.now
        await #expect(throws: SourceReadError.self) {
            _ = try await writer.write(relativePath: "a.jpg", expectedSize: nil) { _ in await Self.hang(until: release) }
        }
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(partials(in: root).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("a.jpg").path))
    }

    @Test func aSourceThatGoesQuietPartWayIsGivenUpOn() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let release = Locked(false)
        defer { release.set(true) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = Self.quick
        await #expect(throws: SourceReadError.self) {
            _ = try await writer.write(relativePath: "a.jpg", expectedSize: 6) { sink in
                try sink.write(Data("abc".utf8))
                await Self.hang(until: release)
            }
        }
    }

    @Test func aSlowButSteadySourceIsNotGivenUpOn() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = Self.quick
        // Writes every 40 ms against a 200 ms limit: wide enough not to fail on a busy machine.
        let result = try await writer.write(relativePath: "a.jpg", expectedSize: 8) { sink in
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(40))
                try sink.write(Data("x".utf8))
            }
        }
        #expect(result.size == 8)
    }

    /// Before the first byte, a big file gets time to download: 300 ms a MB here.
    @Test func aBigFileGetsLongerBeforeItsFirstByte() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = Self.quick
        let result = try await writer.write(relativePath: "a.jpg", expectedSize: 2_000_000) { sink in
            try await Task.sleep(for: .milliseconds(500))
            try sink.write(Data(repeating: 1, count: 2_000_000))
        }
        #expect(result.size == 2_000_000)
    }

    /// A write to the destination that never returns is a timeout, which the engine treats
    /// as a destination that may have gone.
    @Test func aWriteThatHangsIsATimeout() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let release = Locked(false)
        defer { release.set(true) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = Self.quick
        writer.duringEachWrite = { while !release.get() { usleep(10_000) } }
        await #expect(throws: WriteError.destinationGone) {
            _ = try await writer.write(relativePath: "a.jpg", expectedSize: nil, produce: write("abc"))
        }
    }

    /// Given up on, the source is told to stop, and once it has, the file is closed.
    @Test func aSourceGivenUpOnIsToldToStop() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = Self.quick
        let stopped = Locked(false)
        let sinkAfter = Locked<ByteSink?>(nil)
        await #expect(throws: SourceReadError.self) {
            _ = try await writer.write(relativePath: "a.jpg", expectedSize: nil) { sink in
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
                sinkAfter.set(sink)
                stopped.set(true)
            }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !stopped.get(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(stopped.get())
        try await Task.sleep(for: .milliseconds(50))
        #expect(throws: (any Error).self) { try sinkAfter.get()?.write(Data("late".utf8)) }
    }

    /// With no size, the wait before the first byte is `unknownSizeBeforeFirstByte`.
    @Test func anUnknownSizeGetsItsOwnWaitBeforeTheFirstByte() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = StallLimits(quiet: .milliseconds(200), perMBBeforeFirstByte: .zero,
                                         write: .milliseconds(200), unknownSizeBeforeFirstByte: .milliseconds(600))
        let result = try await writer.write(relativePath: "a.jpg", expectedSize: nil) { sink in
            try await Task.sleep(for: .milliseconds(400))
            try sink.write(Data("abc".utf8))
        }
        #expect(result.size == 3)
    }

    /// The flush after the last write never returns: a timeout, and the file never gets its
    /// name, also once the flush does end.
    @Test func aFlushThatHangsIsATimeout() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let release = Locked(false)
        defer { release.set(true) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = Self.quick
        writer.duringFinish = { while !release.get() { usleep(10_000) } }
        let started = ContinuousClock.now
        await #expect(throws: WriteError.destinationGone) {
            _ = try await writer.write(relativePath: "a.jpg", expectedSize: nil, produce: write("abc"))
        }
        #expect(ContinuousClock.now - started < .seconds(2))
        release.set(true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("a.jpg").path))
        #expect(partials(in: root).isEmpty)
    }

    /// The read-back never returns: a timeout, and the file never gets its name.
    @Test func aReadBackThatHangsIsATimeout() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let release = Locked(false)
        defer { release.set(true) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = Self.quick
        writer.duringEachRead = { while !release.get() { usleep(10_000) } }
        let started = ContinuousClock.now
        await #expect(throws: WriteError.destinationGone) {
            _ = try await writer.write(relativePath: "a.jpg", expectedSize: nil, produce: write("abc"))
        }
        #expect(ContinuousClock.now - started < .seconds(2))
        release.set(true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("a.jpg").path))
        #expect(partials(in: root).isEmpty)
    }

    /// A read-back that is slow but keeps reading is not given up on, however long it takes
    /// in all: the limit is for each read.
    @Test func aSlowButSteadyReadBackIsNotGivenUpOn() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = Self.quick
        // Four reads of 1 MB (and the last, empty), 80 ms each against a 200 ms limit. Timed
        // by the clock, not a sleep: a sleep on a utility thread can be stretched.
        writer.duringEachRead = {
            let until = ContinuousClock.now + .milliseconds(80)
            while ContinuousClock.now < until {}
        }
        let data = Data(repeating: 7, count: 4 * SafeWriter.chunkSize)
        let result = try await writer.write(relativePath: "a.jpg", expectedSize: Int64(data.count)) { sink in
            try sink.write(data)
        }
        #expect(result.size == Int64(data.count))
        #expect(try Data(contentsOf: root.appendingPathComponent("a.jpg")) == data)
    }

    @Test func cancellingLetsGoOfAStuckSourceAtOnce() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let release = Locked(false)
        defer { release.set(true) }
        let writer = SafeWriter(root: root)
        let task = Task {
            try await writer.write(relativePath: "a.jpg", expectedSize: nil) { _ in await Self.hang(until: release) }
        }
        try await Task.sleep(for: .milliseconds(100))
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - started < .seconds(1))
    }
}
