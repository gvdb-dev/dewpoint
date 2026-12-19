import CryptoKit
import Foundation
import SQLite3
import Testing
@testable import ArchiveCore

private let t0 = utc("2026-12-17T09:00:00Z")
private let day: TimeInterval = 86_400

private func item(_ id: String, kind: ItemKind = .photo, scope: String = "photos") -> SourceItem {
    SourceItem(id: id, kind: kind, scope: scope, name: "\(id).jpg", group: nil, date: t0, size: 10, fingerprint: "f-\(id)")
}

private func makeFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("leftovers-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func setReadable(_ readable: Bool, _ url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: readable ? 0o644 : 0o000], ofItemAtPath: url.path)
}

/// Hangs as a read from a NAS that stopped answering does, until released (or 4 s, so code
/// with no time limit fails the test rather than never ending it).
private func hang(until release: Locked<Bool>) {
    let end = ContinuousClock.now + .seconds(4)
    while !release.get(), ContinuousClock.now < end { usleep(10_000) }
}

private let quick = StallLimits(quiet: .seconds(60), perMBBeforeFirstByte: .zero, write: .milliseconds(200))

/// "Copied all but N" when a source is off, and when problems are dismissed during a run.
@Suite struct CopiedAllButTests {
    /// Destinations A and B in folders of their own, photos a and b, and the engine for them.
    private struct Two {
        let roots: [String: URL]
        let ledger: Ledger
        let source = FakeSource(items: [item("a"), item("b")])
        let clock = Locked(t0)

        init() throws {
            roots = ["A": try makeFolder(), "B": try makeFolder()]
            ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        }

        func engine(_ ids: [String], sources: [any Source]? = nil) -> Engine {
            Engine(ledger: ledger, sources: sources ?? [source],
                   destinations: ids.map { Destination(id: $0, name: $0, bookmark: Data()) },
                   resolver: ClosureByID { [roots] in .success(roots[$0]!) }, disk: FakeDisk(100_000_000_000),
                   now: { [clock] in clock.get() })
        }

        func url(_ item: SourceItem, at id: String = "A") -> URL {
            roots[id]!.appendingPathComponent(Paths.relativePath(for: item, folderName: nil))
        }

        func cleanUp() { for root in roots.values { try? FileManager.default.removeItem(at: root) } }
    }

    /// A copy that can't be read back, from a source since turned off: its problem isn't
    /// listed, so it must not hold the destination at "Copied all but 1".
    @Test func aSourceThatIsOffDoesNotHoldTheDestination() async throws {
        let two = try Two()
        defer { two.cleanUp() }
        let file = item("d", kind: .driveFile, scope: "drive")
        let drive = FakeSource(kinds: [.driveFile], scope: "drive", items: [file])
        let both = two.engine(["A"], sources: [two.source, drive])
        await both.scanAndRun(full: false)
        two.clock.set(t0.addingTimeInterval(31 * day))
        try setReadable(false, two.url(file))
        defer { try? setReadable(true, two.url(file)) }
        await both.scanAndRun(full: false)
        #expect(await both.statuses["A"] == .copiedAllBut(failed: 1, lastCopy: t0))

        // Off, as the app does it: its items are marked removed and the engine is made without it.
        try two.ledger.recordScan([], scope: "drive", at: two.clock.get())
        let photosOnly = two.engine(["A"])
        await photosOnly.scanAndRun(full: false)
        #expect(await photosOnly.statuses["A"] == .caughtUp(lastCopy: t0))
        // On again, it counts again.
        #expect(try two.ledger.unreadableCount(for: "A", scopes: ["photos", "drive"]) == 1)
        #expect(try two.ledger.unreadableCount(for: "A", scopes: ["photos"]) == 0)
        #expect(try two.ledger.unreadableCount(for: "A", scopes: []) == 0)
    }

    /// A is done but for a copy that can't be read, and B is still being copied to (which can
    /// take days): dismissing A's problem counts at once, and still holds when the run ends.
    @Test(arguments: [true, false]) func dismissingWhileAnotherDestinationCopiesCounts(recountedAtOnce: Bool) async throws {
        let two = try Two()
        defer { two.cleanUp() }
        await two.engine(["A"]).scanAndRun(full: false)
        two.clock.set(t0.addingTimeInterval(31 * day))
        try setReadable(false, two.url(item("a")))
        defer { try? setReadable(true, two.url(item("a"))) }

        let engine = two.engine(["A", "B"])
        let ledger = two.ledger
        let seen = Locked<[ArchiveStatus?]>([])
        two.source.duringExport.set { item in
            guard item.id == "a" else { return }
            let before = await engine.statuses["A"]
            try? ledger.dismissProblems((try? ledger.problems(for: "A")) ?? [], for: "A")
            if recountedAtOnce { await engine.recountFinished() }
            let after = await engine.statuses["A"]
            seen.set([before, after])
        }
        await engine.scanAndRun(full: false)
        #expect(seen.get().first == .copiedAllBut(failed: 1, lastCopy: t0))
        if recountedAtOnce { #expect(seen.get().last == .caughtUp(lastCopy: t0)) }
        await engine.recountFinished()
        #expect(await engine.statuses["A"] == .caughtUp(lastCopy: t0))
    }

    private final class Albums: Source, AlbumListing, @unchecked Sendable {
        let inner: FakeSource
        let onLists = Locked<(@Sendable () async -> Void)?>(nil)
        init(_ inner: FakeSource) { self.inner = inner }
        var kinds: Set<ItemKind> { inner.kinds }
        var folderName: String? { inner.folderName }
        var scope: String { inner.scope }
        func scan(into sink: ScanSink) async throws { try await inner.scan(into: sink) }
        func export(_ item: SourceItem, into sink: ByteSink) async throws { try await inner.export(item, into: sink) }
        func release(_ item: SourceItem) async { await inner.release(item) }
        func albumLists() async -> [String: [String]] { await onLists.get()?(); return [:] }
    }

    /// Dismissed after N was counted but before it is shown, while the lists are written.
    @Test func dismissingWhileTheListsAreWrittenCounts() async throws {
        let two = try Two()
        defer { two.cleanUp() }
        let albums = Albums(two.source)
        let engine = two.engine(["A"], sources: [albums])
        await engine.scanAndRun(full: false)
        two.clock.set(t0.addingTimeInterval(31 * day))
        try setReadable(false, two.url(item("a")))
        defer { try? setReadable(true, two.url(item("a"))) }
        await engine.scanAndRun(full: false)
        #expect(await engine.statuses["A"] == .copiedAllBut(failed: 1, lastCopy: t0))

        let ledger = two.ledger
        albums.onLists.set {
            try? ledger.dismissProblems((try? ledger.problems(for: "A")) ?? [], for: "A")
            await engine.recountFinished()
        }
        let shown = Locked<[ArchiveStatus?]>([])
        await engine.setBeforeAuditCheck {
            let status = await engine.statuses["A"]
            shown.update { $0.append(status) }
        }
        await engine.scanAndRun(full: false)
        #expect(shown.get().first == .caughtUp(lastCopy: t0))
    }

    /// Dismissed while the copies are being checked, then the check finds another it can't
    /// read: not caught up, though N is what it was when the check began.
    @Test func anotherUnreadableCopyFoundAfterDismissingIsCounted() async throws {
        let two = try Two()
        defer { two.cleanUp() }
        let engine = two.engine(["A"])
        await engine.scanAndRun(full: false)
        two.clock.set(t0.addingTimeInterval(31 * day))
        try setReadable(false, two.url(item("a")))
        defer { for id in ["a", "b"] { try? setReadable(true, two.url(item(id))) } }
        await engine.scanAndRun(full: false)
        #expect(await engine.statuses["A"] == .copiedAllBut(failed: 1, lastCopy: t0))

        // A month on both are due again; now it is b that can't be read.
        two.clock.set(t0.addingTimeInterval(62 * day))
        try setReadable(true, two.url(item("a")))
        try setReadable(false, two.url(item("b")))
        let ledger = two.ledger
        let dismissed = Locked<ArchiveStatus?>(nil)
        await engine.setBeforeAuditCheck {
            guard dismissed.get() == nil else { return }
            try? ledger.dismissProblems((try? ledger.problems(for: "A")) ?? [], for: "A")
            await engine.recountFinished()
            dismissed.set(await engine.statuses["A"])
        }
        await engine.scanAndRun(full: false)
        #expect(dismissed.get() == .caughtUp(lastCopy: t0))
        #expect(await engine.statuses["A"] == .copiedAllBut(failed: 1, lastCopy: t0))
    }
}

/// An empty scan, when how many files the ledger has can't be read.
@Suite struct UncountedScanTests {
    private final class Source: ChangeTracking, @unchecked Sendable {
        let inner: FakeSource
        let onToken = Locked<(@Sendable () -> Void)?>(nil)
        init(_ inner: FakeSource) { self.inner = inner }
        var kinds: Set<ItemKind> { inner.kinds }
        var folderName: String? { inner.folderName }
        var scope: String { inner.scope }
        func scan(into sink: ScanSink) async throws { try await inner.scan(into: sink) }
        func export(_ item: SourceItem, into sink: ByteSink) async throws { try await inner.export(item, into: sink) }
        func release(_ item: SourceItem) async { await inner.release(item) }
        func changeToken() async -> Data? { onToken.get()?(); return nil }
        func scanChanges(since token: Data, into sink: ScanSink) async throws -> ScanSummary { ScanSummary() }
    }

    private static func run(_ sql: String, at file: URL) {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    @Test func nothingIsMarkedRemoved() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("ledger.sqlite")
        let ledger = try Ledger(url: file)
        let drive = FakeSource(kinds: [.driveFile], scope: "drive", items: [item("d", kind: .driveFile, scope: "drive")])
        let source = Source(drive)
        let engine = Engine(ledger: ledger, sources: [source],
                            destinations: [Destination(id: "A", name: "A", bookmark: Data())],
                            resolver: FakeResolver(.success(folder)), disk: FakeDisk(100_000_000_000), now: { t0 })
        await engine.scanAll()
        #expect(try ledger.liveItemCount(scope: "drive") == 1)

        // The items can't be read just when they are counted, and can by the time the scan ends.
        drive.items.set([])
        source.onToken.set { Self.run("ALTER TABLE items RENAME TO items_away", at: file) }
        drive.onScan.set { Self.run("ALTER TABLE items_away RENAME TO items", at: file) }
        await engine.scanAll()
        Self.run("ALTER TABLE items_away RENAME TO items", at: file)
        #expect(try ledger.liveItemCount(scope: "drive") == 1)
        guard case .needsAttention(let text) = await engine.statuses["A"] else {
            Issue.record("the scan that couldn't be trusted isn't shown")
            return
        }
        #expect(text.hasPrefix("Couldn't check iCloud Drive for new files"))

        // The next scan that works clears it.
        source.onToken.set(nil)
        drive.items.set([item("d", kind: .driveFile, scope: "drive")])
        await engine.scanAll()
        #expect(await engine.statuses["A"] == .checking)
    }
}

/// Reading a file that is already at the destination is given up on like a copy is.
@Suite struct ExistingFileStallTests {
    @Test func aFileInTheWay() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("a.jpg")
        try Data("old".utf8).write(to: target)
        let release = Locked(false), reads = Locked(0)
        defer { release.set(true) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = quick
        // The read-back is two reads (the bytes, then the end); the third is of the old file.
        writer.duringEachRead = { if reads.update({ n -> Int in n += 1; return n }) > 2 { hang(until: release) } }
        let askedAfter = Locked(false)
        writer.whenLookingForRoot = { if reads.get() > 2 { askedAfter.set(true) } }
        let started = ContinuousClock.now
        await #expect(throws: WriteError.destinationGone) {
            _ = try await writer.write(relativePath: "a.jpg", expectedSize: 3) { try $0.write(Data("new".utf8)) }
        }
        #expect(ContinuousClock.now - started < .seconds(2))
        // The old file's read is what was given up on, not the read-back's.
        #expect(reads.get() == 3)
        // Nor was anything more asked of the destination that stopped answering.
        #expect(!askedAfter.get())
        #expect(try Data(contentsOf: target) == Data("old".utf8))
        #expect(await eventually { (try? FileManager.default.contentsOfDirectory(atPath: root.path)) == ["a.jpg"] })
    }

    @Test func aListDewPointWrote() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("old".utf8).write(to: root.appendingPathComponent("SHA256SUMS"))
        let release = Locked(false)
        defer { release.set(true) }
        var writer = SafeWriter(root: root)
        writer.stallLimits = quick
        writer.duringEachRead = { hang(until: release) }
        let started = ContinuousClock.now
        await #expect(throws: WriteError.destinationGone) {
            _ = try await writer.writeIfChanged(relativePath: "SHA256SUMS", data: Data("new".utf8))
        }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    private func copied(_ root: URL) throws -> Ledger {
        let ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        let data = Data("abc".utf8)
        try data.write(to: root.appendingPathComponent("a.jpg"))
        try ledger.recordScan([item("a")], scope: "photos", at: t0)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try ledger.markCopied(item("a"), to: "A", result: WriteResult(relativePath: "a.jpg", size: 3, sha256: hash,
                                                                    versionedPrevious: nil), at: t0)
        return ledger
    }

    /// The check of old copies: the NAS stopped answering, which is no verdict on the copy.
    @Test func aCopyBeingChecked() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try copied(root)
        let release = Locked(false)
        defer { release.set(true) }
        var reader = SafeWriter(root: root)
        reader.stallLimits = quick
        reader.duringEachRead = { hang(until: release) }
        let auditor = Auditor(ledger: ledger, now: { t0.addingTimeInterval(31 * day) })
        let started = ContinuousClock.now
        await #expect(throws: WriteError.destinationGone) {
            _ = try await auditor.run(destination: "A", root: root, reader: reader)
        }
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(try ledger.problems(for: "A").isEmpty)
        #expect(try ledger.stats(for: "A").pending == 0)
    }

    /// Photos `ids` copied, and a month on the check of them with `onRead` before each read,
    /// given how many files the check has begun.
    private func monthlyCheck(_ ids: [String], onRead: @escaping @Sendable (Int) -> Void,
                              _ body: (Engine, Ledger, Locked<Int>) async throws -> Void) async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        let clock = Locked(t0)
        let engine = Engine(ledger: ledger, sources: [FakeSource(items: ids.map { item($0) })],
                            destinations: [Destination(id: "A", name: "A", bookmark: Data())],
                            resolver: FakeResolver(.success(root)), disk: FakeDisk(100_000_000_000),
                            now: { clock.get() })
        await engine.scanAndRun(full: false)
        #expect(await engine.statuses["A"] == .caughtUp(lastCopy: t0))
        clock.set(t0.addingTimeInterval(31 * day))
        let checks = Locked(0)
        await engine.setStallLimits(quick)
        await engine.setBeforeAuditCheck { checks.update { $0 += 1 } }
        await engine.setDuringEachRead { if checks.get() > 0 { onRead(checks.get()) } }
        await engine.scanAndRun(full: false)
        try await body(engine, ledger, checks)
    }

    /// One copy never answers but the NAS does: it is listed, and the rest are still checked,
    /// rather than every run's check ending at it without a word.
    @Test func oneStuckCopyDoesNotEndTheCheck() async throws {
        let release = Locked(false)
        defer { release.set(true) }
        try await monthlyCheck(["a", "b"], onRead: { if $0 == 1 { hang(until: release) } }) { engine, ledger, checks in
            #expect(checks.get() == 2)
            let reasons = try ledger.problems(for: "A").map(\.reason)
            #expect(reasons == ["Couldn't be read to check it: The NAS didn't answer in time for this file."])
            #expect(await engine.statuses["A"] == .copiedAllBut(failed: 1, lastCopy: t0))
            // It reads fine at the next check: no longer listed.
            await engine.scanAndRun(full: false)
            let problems = try ledger.problems(for: "A")
            #expect(problems.isEmpty)
            #expect(await engine.statuses["A"] == .caughtUp(lastCopy: t0))
        }
    }

    /// A read that stalls once (the NAS restarted, or the Mac slept) and is fine when tried
    /// again says nothing about the copy.
    @Test func aBriefStallListsNothing() async throws {
        let release = Locked(false), reads = Locked(0)
        defer { release.set(true) }
        try await monthlyCheck(["a", "b"], onRead: { _ in
            if reads.update({ n -> Int in n += 1; return n }) == 1 { hang(until: release) }
        }) { engine, ledger, checks in
            #expect(checks.get() == 2)
            let problems = try ledger.problems(for: "A")
            #expect(problems.isEmpty)
            #expect(await engine.statuses["A"] == .caughtUp(lastCopy: t0))
        }
    }

    /// The NAS takes the probe but no copy can be read: the check ends after a few, rather
    /// than listing the whole library.
    @Test func aCheckWhereNothingAnswersEndsEarly() async throws {
        let release = Locked(false)
        defer { release.set(true) }
        try await monthlyCheck(["a", "b", "c", "d", "e"], onRead: { _ in hang(until: release) }) { engine, ledger, checks in
            #expect(checks.get() == 3)
            let problems = try ledger.problems(for: "A")
            #expect(problems.count == 3)
            #expect(await engine.statuses["A"] == .copiedAllBut(failed: 3, lastCopy: t0))
        }
    }

    /// A read-back that fails with the network's own timeout, not given up on here.
    @Test func aTimedOutReadBackLeavesNoTempFile() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var writer = SafeWriter(root: root)
        writer.beforeReadBack = { _ in throw POSIXError(.ETIMEDOUT) }
        await #expect(throws: WriteError.destinationGone) {
            _ = try await writer.write(relativePath: "a.jpg", expectedSize: 3) { try $0.write(Data("new".utf8)) }
        }
        #expect(await eventually { (try? FileManager.default.contentsOfDirectory(atPath: root.path)) == [] })
    }

    /// Cancelled part way through a file: that is no verdict on the copy either.
    @Test func cancellingACheckListsNoProblem() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try copied(root)
        let release = Locked(false), reading = Locked(false)
        defer { release.set(true) }
        var reader = SafeWriter(root: root)
        reader.duringEachRead = { reading.set(true); hang(until: release) }
        let auditor = Auditor(ledger: ledger, now: { t0.addingTimeInterval(31 * day) })
        let task = Task { [reader] in try await auditor.run(destination: "A", root: root, reader: reader) }
        #expect(await eventually { reading.get() })
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(try ledger.problems(for: "A").isEmpty)
        #expect(try ledger.stats(for: "A").pending == 0)
    }
}
