import CryptoKit
import Foundation
import SQLite3
import Testing
@testable import ArchiveCore

private let gb: Int64 = 1_000_000_000
private let t0 = utc("2026-12-17T09:00:00Z")

private func item(_ id: String, daysOld: Int, size: Int64 = 10, kind: ItemKind = .photo,
                  scope: String = "photos") -> SourceItem {
    SourceItem(id: id, kind: kind, scope: scope, name: "\(id).jpg", group: nil,
               date: t0.addingTimeInterval(Double(-daysOld) * 86_400), size: size, fingerprint: "f-\(id)")
}

/// a is newest, c oldest.
private func threeItems() -> [SourceItem] {
    [item("b", daysOld: 2), item("c", daysOld: 3), item("a", daysOld: 1)]
}

private func path(_ item: SourceItem) -> String { Paths.relativePath(for: item, folderName: nil) }

/// Makes the destination fail the write of each item whose id `fails` says, after the
/// source has handed it over (as a full NAS or a dropped share does).
private func failWrites(_ engine: Engine, _ fails: @escaping @Sendable (String) -> Error?) async {
    await engine.setBeforeReadBack { url in
        // Temp files are named ".partial-<uuid>-<id>.jpg".
        let name = url.lastPathComponent
        guard let dash = name.lastIndex(of: "-"), name.hasSuffix(".jpg") else { return }
        let id = String(name[name.index(after: dash)...].dropLast(".jpg".count))
        if let error = fails(id) { throw error }
    }
}

/// What a write to a NAS that has stopped answering throws.
private func timedOut() -> Error {
    NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [
        NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))])
}

/// Makes every later insert into the ledger's copies table fail, through a second connection.
private func breakCopiesTable(at file: URL) throws {
    var db: OpaquePointer?
    guard sqlite3_open(file.path, &db) == SQLITE_OK else { throw POSIXError(.EIO) }
    defer { sqlite3_close(db) }
    let sql = "CREATE TRIGGER fail_copies BEFORE INSERT ON copies BEGIN SELECT RAISE(ABORT, 'broken'); END;"
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw POSIXError(.EIO) }
}

/// A source with albums, copying through a `FakeSource`. Its scope is "albums", so it
/// does not share one with the rig's own source; `albumItems()` are in that scope.
private final class FakeAlbumSource: Source, AlbumListing, @unchecked Sendable {
    let inner: FakeSource
    let lists: Locked<[String: [String]]>
    init(items: [SourceItem], lists: [String: [String]]) {
        inner = FakeSource(scope: "albums", items: items)
        self.lists = Locked(lists)
    }
    var kinds: Set<ItemKind> { inner.kinds }
    var folderName: String? { inner.folderName }
    var scope: String { inner.scope }
    func scan(into sink: ScanSink) async throws { try await inner.scan(into: sink) }
    func export(_ item: SourceItem, into sink: ByteSink) async throws { try await inner.export(item, into: sink) }
    func release(_ item: SourceItem) async { await inner.release(item) }
    func albumLists() async -> [String: [String]] { lists.get() }
}

/// `threeItems()` in the "albums" scope.
private func albumItems() -> [SourceItem] {
    threeItems().map { var item = $0; item.scope = "albums"; return item }
}

private struct Rig {
    let root: URL
    let ledger: Ledger
    let source: FakeSource
    let resolver: FakeResolver
    let disk: FakeDisk
    let clock = Locked(t0)
    /// When set, the engine's existence check throws ETIMEDOUT, as on a NAS that just dropped.
    let statFails = Locked(false)
    let destination = Destination(id: "D", name: "Synology", bookmark: Data())
    let engine: Engine

    /// Every line the engine logs, in order.
    let logged = Locked<[String]>([])

    init(items: [SourceItem], sources extra: [any Source] = [], free: Int64 = 100 * gb,
         floor: Int64 = 20 * gb) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        source = FakeSource(items: items)
        resolver = FakeResolver(.success(root))
        disk = FakeDisk(free)
        engine = Engine(ledger: ledger, sources: [source] + extra, destinations: [destination],
                        resolver: resolver, disk: disk, floor: floor, now: { [clock] in clock.get() },
                        fileExists: { [statFails] url in
                            if statFails.get() { throw POSIXError(.ETIMEDOUT) }
                            return try Engine.fileExists(url)
                        },
                        log: { [logged] line in logged.update { $0.append(line) } })
    }

    func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(relativePath).path)
    }

    func status() async -> ArchiveStatus? { await engine.statuses[destination.id] }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

@Suite struct EngineTests {
    /// Writes a `.partial-<uuid>-<name>` file under the rig's root, last changed two hours before t0.
    private func oldPartial(_ rig: Rig, _ dir: String = "", name: String? = nil) throws -> String {
        let relative = dir + (name ?? ".partial-\(UUID().uuidString)-old.jpg")
        let url = rig.root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: t0.addingTimeInterval(-7200)], ofItemAtPath: url.path)
        return relative
    }

    @Test func sweepRunsBeforeCopiesOnly() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let before = try oldPartial(rig, "Photos/")
        // Written by a copy during the run (after the sweep): must survive it.
        let root = rig.root
        let during = Locked("")
        rig.source.beforeExport.set { item in
            guard item.id == "a" else { return }
            let name = "Photos/.partial-\(UUID().uuidString)-live.jpg"
            let url = root.appendingPathComponent(name)
            try? Data("x".utf8).write(to: url)
            try? FileManager.default.setAttributes([.modificationDate: t0.addingTimeInterval(-7200)], ofItemAtPath: url.path)
            during.set(name)
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(!rig.exists(before))
        #expect(rig.exists(during.get()))
        #expect(rig.logged.get().contains { $0.contains("removed 1 old temp file") })
    }

    @Test func usersOwnPartialLookalikeIsKept() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let mine = try oldPartial(rig, name: ".partial-foo")
        let theirs = try oldPartial(rig, "Photos/", name: ".partial-notes.txt")
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.exists(mine))
        #expect(rig.exists(theirs))
    }

    @Test func copiesNewestFirstOneAtATime() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "c"])
        #expect(rig.source.maxConcurrent.get() == 1)
        for i in threeItems() { #expect(rig.exists(path(i))) }
        #expect(Set(rig.source.released.get()) == ["a", "b", "c"])
    }

    @Test func concurrentRunsStillCopyOneAtATime() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        async let one: Void = rig.engine.runOnce(full: false)
        async let two: Void = rig.engine.runOnce(full: false)
        _ = await (one, two)
        #expect(rig.source.maxConcurrent.get() == 1)
        #expect(rig.source.exported.get() == ["a", "b", "c"])
    }

    @Test func awayDestinationWaitsQuietly() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.resolver.result.set(.failure(.away))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .waiting(lastSeen: nil))
        #expect(rig.source.exported.get().isEmpty)
        #expect(await rig.engine.lastSeen[rig.destination.id] == nil)
    }

    @Test func destinationLostMidRunKeepsItemPending() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let away = rig.root.deletingLastPathComponent().appendingPathComponent("away-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: away) }
        let root = rig.root, resolver = rig.resolver
        rig.source.beforeExport.set { item in
            guard item.id == "b" else { return }
            try FileManager.default.moveItem(at: root, to: away)
            resolver.result.set(.failure(.away))
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)

        #expect(rig.source.exported.get() == ["a", "b"])
        let stats = try rig.ledger.stats(for: rig.destination.id)
        #expect(stats.copied == 1)
        #expect(stats.pending == 2)
        #expect(await rig.status() == .waiting(lastSeen: t0))
        let b = threeItems()[0]
        #expect(!FileManager.default.fileExists(atPath: away.appendingPathComponent(path(b)).path))
        #expect(rig.source.released.get().contains("b"))

        rig.source.beforeExport.set(nil)
        try FileManager.default.moveItem(at: away, to: root)
        rig.resolver.result.set(.success(root))
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "b", "c"])
        #expect(try rig.ledger.stats(for: rig.destination.id).pending == 0)
        for i in threeItems() { #expect(rig.exists(path(i))) }
    }

    @Test func networkTimeoutDuringWriteWaitsQuietly() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let resolver = rig.resolver
        // The NAS is switched off: the share still looks mounted, writes time out, the probe fails.
        await failWrites(rig.engine) { id in
            guard id == "b" else { return nil }
            resolver.result.set(.failure(.away))
            return timedOut()
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b"])
        #expect(await rig.status() == .waiting(lastSeen: t0))
        #expect(try rig.ledger.stats(for: rig.destination.id).pending == 2)
    }

    @Test func sourceChangedMidCopyIsRetried() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.shortWrites.set(["b"])
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "c"])
        #expect(try rig.ledger.pending(for: rig.destination.id, limit: 10).map(\.id) == ["b"])
        #expect(try rig.ledger.problems(for: rig.destination.id).map(\.reason)
                == ["Changed at the source while it was being copied."])
        #expect(!rig.exists(path(threeItems()[0])))
        #expect(rig.source.released.get().contains("b"))
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))

        rig.source.shortWrites.set([])
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func emptyPhotoSizeIsNotChecked() async throws {
        let shared = SourceItem(id: "s", kind: .sharedPhoto, scope: "photos", name: "s.jpg", group: "Trip",
                                date: t0, size: 0, fingerprint: "f")
        let rig = try Rig(items: [])
        defer { rig.cleanUp() }
        let source = FakeSource(kinds: [.sharedPhoto], items: [shared])
        source.actualSizes.set(["s": 42])
        let engine = Engine(ledger: rig.ledger, sources: [source], destinations: [rig.destination],
                            resolver: rig.resolver, disk: rig.disk, now: { t0 })
        await engine.scanAll()
        await engine.runOnce(full: false)
        #expect(await engine.statuses[rig.destination.id] == .caughtUp(lastCopy: t0))
        #expect(rig.exists("Shared Albums/Trip/s.jpg"))
    }

    /// A new disk floor from Settings reaches the engine as it is, with no new engine.
    @Test func aNewFloorAppliesToTheSameEngine() async throws {
        let rig = try Rig(items: threeItems(), free: 19 * gb)
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .pausedLowDisk(free: 19 * gb))
        // Paused, so resuming still needs the margin above the new floor: 13 GB.
        await rig.engine.setFloor(10 * gb)
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "c"])
        #expect(await rig.status() == .caughtUp(lastCopy: t0))

        let raised = try Rig(items: threeItems(), free: 25 * gb)
        defer { raised.cleanUp() }
        await raised.engine.setFloor(30 * gb)
        await raised.engine.scanAll()
        await raised.engine.runOnce(full: false)
        #expect(await raised.status() == .pausedLowDisk(free: 25 * gb))
        #expect(raised.source.exported.get().isEmpty)
    }

    /// The floor lowered while the run copies to another destination: the destination it
    /// paused for low disk is run again before the run ends, not left paused until the next.
    @Test func aFloorLoweredDuringARunResumesADestinationItPaused() async throws {
        let roots = try ["A", "B"].map { name -> URL in
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("engine-\(name)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        defer { roots.forEach { try? FileManager.default.removeItem(at: $0) } }
        let ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        let source = FakeSource(items: threeItems())
        let engine = Locked<Engine?>(nil)
        let lowered = Locked(false)
        // Settings lowers the floor as the run reaches B (A has paused by then).
        let resolver = FloorLoweringResolver(roots: roots, engine: engine, lowered: lowered)
        let made = Engine(ledger: ledger, sources: [source],
                          destinations: [Destination(id: "A", name: "Synology", bookmark: Data()),
                                         Destination(id: "B", name: "Backup Disk", bookmark: Data())],
                          resolver: resolver, disk: FakeDisk(19 * gb), floor: 20 * gb, now: { t0 })
        engine.set(made)
        await made.scanAll()
        await made.runOnce(full: false)
        #expect(lowered.get())
        for root in roots {
            #expect(threeItems().allSatisfy { FileManager.default.fileExists(atPath: root.appendingPathComponent(path($0)).path) })
        }
        #expect(await made.statuses["A"] == .caughtUp(lastCopy: t0))
        #expect(await made.statuses["B"] == .caughtUp(lastCopy: t0))

        // Raised, or lowered with no run going: nothing is run by the engine itself.
        let idle = try Rig(items: threeItems(), free: 19 * gb)
        defer { idle.cleanUp() }
        await idle.engine.scanAll()
        await idle.engine.runOnce(full: false)
        await idle.engine.setFloor(10 * gb)
        #expect(idle.source.exported.get().isEmpty)
        #expect(await idle.status() == .pausedLowDisk(free: 19 * gb))
    }

    @Test func lowDiskPausesAndResumes() async throws {
        let rig = try Rig(items: threeItems(), free: 19 * gb)
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .pausedLowDisk(free: 19 * gb))
        #expect(rig.source.exported.get().isEmpty)

        rig.disk.free.set(21 * gb)
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .pausedLowDisk(free: 21 * gb))
        #expect(rig.source.exported.get().isEmpty)

        rig.disk.free.set(26 * gb)
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "c"])
        #expect(await rig.status() == .caughtUp(lastCopy: t0))

        // Once running again, the plain floor applies.
        rig.source.items.update { $0.append(item("d", daysOld: 0)) }
        rig.disk.free.set(21 * gb)
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().last == "d")
    }

    /// macOS clears space only up to about 14.8 GB free, so a pause at the default floor has
    /// to end by then, or it never does.
    @Test func aPauseAtTheDefaultFloorEndsWhereMacOSStopsClearing() async throws {
        let rig = try Rig(items: threeItems(), free: 9 * gb, floor: AppSettings().diskFloorBytes)
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .pausedLowDisk(free: 9 * gb))

        rig.disk.free.set(12 * gb)
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .pausedLowDisk(free: 12 * gb))

        rig.disk.free.set(14_800_000_000)
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "c"])
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func photosAccessDeniedNeedsAttention() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.scanError.set(SourceError.accessDenied("Photos"))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .needsAttention("Photos access is off. Turn it on in System Settings."))
    }

    @Test func otherSourceAccessDeniedNamesTheFolder() async throws {
        let folder = FakeSource(kinds: [.folderFile], folderName: "Scans", scope: "folder:Scans")
        folder.scanError.set(SourceError.accessDenied("Scans"))
        let rig = try Rig(items: threeItems(), sources: [folder])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .needsAttention("Can't read Scans."))
        // The other source still copies.
        #expect(rig.source.exported.get() == ["a", "b", "c"])
    }

    @Test func missingSourceFolderNeedsAttention() async throws {
        let folder = FakeSource(kinds: [.folderFile], folderName: "Scans", scope: "folder:Scans")
        folder.scanError.set(SourceError.gone("/Users/guy/Scans"))
        let drive = FakeSource(kinds: [.driveFile], scope: "drive")
        drive.scanError.set(SourceError.gone("/Users/guy/Library/Mobile Documents/com~apple~CloudDocs"))
        let rig = try Rig(items: threeItems(), sources: [folder, drive])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .needsAttention("Scans can't be found. Was it moved or renamed?"))
        // The other source still copies.
        #expect(rig.source.exported.get() == ["a", "b", "c"])

        // Found again: the next scan clears it, and the other missing source shows.
        folder.scanError.set(nil)
        await rig.engine.scanAll()
        #expect(await rig.status() == .needsAttention("iCloud Drive can't be found. Was it moved or renamed?"))
        drive.scanError.set(nil)
        await rig.engine.scanAll()
        #expect(await rig.status() == .checking)
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func scanFailureBlocksCaughtUp() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))

        rig.source.scanError.set(POSIXError(.EIO))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let text = "Couldn't check Photos for new files: \(POSIXError(.EIO).localizedDescription)"
        #expect(await rig.status() == .needsAttention(text))
        #expect(rig.logged.get().contains { $0.hasPrefix("Couldn't scan Photos: ") })
        // What the ledger knew is kept.
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 0)

        rig.source.scanError.set(nil)
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func caughtUpOnlyAfterListsAreWritten() async throws {
        let photos = FakeAlbumSource(items: albumItems(), lists: ["Trip": ["a"]])
        let rig = try Rig(items: [], sources: [photos])
        defer { rig.cleanUp() }
        // At each status published: was it caught up, and were the lists there then?
        let seen = Locked<[(caughtUp: Bool, sums: Bool, album: Bool)]>([])
        let root = rig.root
        await rig.engine.setOnPublish { _, status in
            let fm = FileManager.default
            var caughtUp = false
            if case .caughtUp = status { caughtUp = true }
            seen.update { $0.append((caughtUp: caughtUp,
                                     sums: fm.fileExists(atPath: root.appendingPathComponent("SHA256SUMS").path),
                                     album: fm.fileExists(atPath: root.appendingPathComponent("Albums/Trip.txt").path))) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let caughtUps = seen.get().filter(\.caughtUp)
        #expect(!caughtUps.isEmpty)
        #expect(caughtUps.allSatisfy { $0.sums && $0.album })
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func listsNotWrittenMeansNotCaughtUp() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let published = Locked<[ArchiveStatus]>([])
        // The destination goes away after the last copy, before the lists are written.
        let resolves = Locked(0)
        let root = rig.root
        let engine = Engine(ledger: rig.ledger, sources: [rig.source], destinations: [rig.destination],
                            resolver: ClosureResolver {
                                resolves.update { n -> Int in n += 1; return n } == 1 ? .success(root) : .failure(.away)
                            }, disk: rig.disk, now: { t0 })
        await engine.setOnPublish { _, status in published.update { $0.append(status) } }
        await engine.scanAll()
        await engine.runOnce(full: false)
        #expect(!rig.exists("SHA256SUMS"))
        #expect(!published.get().contains { if case .caughtUp = $0 { return true } else { return false } })
        #expect(await engine.statuses[rig.destination.id] == .waiting(lastSeen: t0))
    }

    @Test func scanningIsNeverShownAsCaughtUp() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))

        // During the next scan, and after it, until the run decides.
        rig.source.scanDelay.set(.milliseconds(200))
        let engine = rig.engine
        let scan = Task { await engine.scanAll() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await rig.status() == .checking)
        await scan.value
        #expect(await rig.status() == .checking)
        rig.source.scanDelay.set(nil)

        // A full run's check of every copy is checking too, never the old caught up.
        let published = Locked<[ArchiveStatus]>([])
        await engine.setOnPublish { _, status in published.update { $0.append(status) } }
        await engine.scanAll()
        await engine.runOnce(full: true)
        let all = published.get()
        #expect(all.first == .checking)
        #expect(all.last == .caughtUp(lastCopy: t0))
        #expect(all.filter { if case .caughtUp = $0 { return true } else { return false } }.count == 1)
    }

    @Test func failedScanDoesNotMarkItemsRemoved() async throws {
        let drive = FakeSource(kinds: [.driveFile], scope: "drive",
                               items: [item("d", daysOld: 5, kind: .driveFile, scope: "drive")])
        let rig = try Rig(items: threeItems(), sources: [drive])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        drive.scanError.set(SourceError.gone("iCloud Drive"))
        rig.source.items.update { $0.append(item("e", daysOld: 0)) }
        await rig.engine.scanAll()
        let stats = try rig.ledger.stats(for: rig.destination.id)
        #expect(stats.removedAtSource == 0)
        #expect(stats.pending == 5)
    }

    @Test func staleBookmarkNeedsAttention() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.resolver.result.set(.failure(.stale))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .needsAttention("Choose the folder on Synology again"))
        #expect(rig.source.exported.get().isEmpty)
    }

    @Test func allCopiedIsCaughtUp() async throws {
        let copyTime = utc("2026-12-17T10:30:00Z")
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let engine = Engine(ledger: rig.ledger, sources: [rig.source], destinations: [rig.destination],
                            resolver: rig.resolver, disk: rig.disk, now: { copyTime })
        await engine.scanAll()
        await engine.runOnce(full: false)
        #expect(await engine.statuses[rig.destination.id] == .caughtUp(lastCopy: copyTime))
        #expect(await engine.lastSeen[rig.destination.id] == copyTime)
    }

    @Test func fullRunRequeuesMissingFiles() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let b = threeItems()[0]
        try FileManager.default.removeItem(at: rig.root.appendingPathComponent(path(b)))

        // A normal run's spot check finds it (see AuditFixTests); a full run checks every copy.
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "c", "b"])
        try FileManager.default.removeItem(at: rig.root.appendingPathComponent(path(b)))

        await rig.engine.runOnce(full: true)
        #expect(rig.source.exported.get() == ["a", "b", "c", "b", "b"])
        #expect(rig.exists(path(b)))
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func nothingIsEverDeleted() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.source.items.update { $0.removeAll { $0.id == "a" } }
        rig.clock.set(t0.addingTimeInterval(60))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: true)
        #expect(rig.exists(path(item("a", daysOld: 1))))
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 1)
    }

    @Test func stopLetsTheCurrentFileFinish() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let engine = rig.engine
        rig.source.duringExport.set { item in
            if item.id == "a" { await engine.stop() }
        }
        await engine.scanAll()
        await engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a"])
        #expect(rig.exists(path(item("a", daysOld: 1))))
        #expect(try rig.ledger.stats(for: rig.destination.id).pending == 2)
    }

    @Test func sameNameGetsANumberedPath() async throws {
        let one = SourceItem(id: "x1", kind: .photo, scope: "photos", name: "IMG.jpg", group: nil, date: t0, size: 10, fingerprint: "1")
        let two = SourceItem(id: "x2", kind: .photo, scope: "photos", name: "IMG.jpg", group: nil, date: t0, size: 10, fingerprint: "2")
        let rig = try Rig(items: [one, two])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.exists("Photos/2026/12/IMG.jpg"))
        #expect(rig.exists("Photos/2026/12/IMG (2).jpg"))
    }

    @Test func sourceTimeoutIsNotDestinationGone() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        // iCloud timing out inside export, while the destination is still there.
        rig.source.beforeExport.set { item in
            guard item.id == "b" else { return }
            throw NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))])
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "c"])
        #expect(try rig.ledger.pending(for: rig.destination.id, limit: 10).map(\.id) == ["b"])
        #expect(rig.source.released.get().contains("b"))
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
    }

    @Test func repeatedFailuresNeedAttention() async throws {
        let items = (1...7).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        await failWrites(rig.engine) { _ in POSIXError(.ENOSPC) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["i1", "i2", "i3", "i4", "i5"])
        guard case .needsAttention(let text) = await rig.status() else {
            Issue.record("expected needsAttention, got \(String(describing: await rig.status()))")
            return
        }
        #expect(text.hasPrefix("Copying to Synology keeps failing: "))
        #expect(text.hasSuffix(". Is it full?"))
        let reason = text.dropFirst("Copying to Synology keeps failing: ".count).dropLast(". Is it full?".count)
        #expect(!reason.isEmpty && reason.count <= 80)
        // A full NAS is the user's to fix, so each file says so at once.
        #expect(try rig.ledger.problems(for: rig.destination.id).map(\.needsLook) == Array(repeating: true, count: 5))

        await rig.engine.setBeforeReadBack(nil)
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func sourceFailuresDontStopTheRun() async throws {
        let items = (1...7).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        // The five newest can't be read at the source (gone, or iCloud not handing them over).
        rig.source.beforeExport.set { item in
            if ["i1", "i2", "i3", "i4", "i5"].contains(item.id) { throw CocoaError(.fileReadNoSuchFile) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == items.map(\.id))
        #expect(rig.exists(path(items[5])) && rig.exists(path(items[6])))
        if case .needsAttention(let text) = await rig.status() { Issue.record("unexpected attention: \(text)") }
        let reasons = try rig.ledger.problems(for: rig.destination.id).map(\.reason)
        #expect(reasons.count == 5)
        #expect(reasons.allSatisfy { $0.hasPrefix("Couldn't read it from Photos: ") })
        #expect(await rig.status() == .copiedAllBut(failed: 5, lastCopy: t0))

        // Tried again on each run, so nothing to look at until they have failed for a day.
        func needLook() throws -> Int {
            try rig.ledger.needsLookCountsByScope(for: rig.destination.id).values.reduce(0, +)
        }
        #expect(try needLook() == 0)
        for hours in [12.0, 24] {
            rig.clock.set(t0.addingTimeInterval(hours * 3_600))
            await rig.engine.runOnce(full: false)
            #expect(try needLook() == (hours < 24 ? 0 : 5))
        }
    }

    @Test func timedOutCopiesNeedAttention() async throws {
        // The NAS answers the probe but never takes a write.
        let items = (1...7).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        await failWrites(rig.engine) { _ in timedOut() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["i1", "i2", "i3", "i4", "i5"])
        #expect(await rig.status() == .needsAttention(
            "Copying to Synology keeps timing out. It answers, but doesn't take files."))
    }

    @Test func aSuccessResetsTheFailureCount() async throws {
        let items = (1...8).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        await failWrites(rig.engine) { id in id == "i5" ? nil : POSIXError(.ENOSPC) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().count == 8)
        if case .needsAttention = await rig.status() { Issue.record("four failures in a row is not enough") }
    }

    @Test func verifyFailureIsRetriedOnce() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let corrupted = Locked(0)
        await rig.engine.setBeforeReadBack { url in
            guard url.lastPathComponent.hasSuffix("-b.jpg"), corrupted.update({ n -> Int in n += 1; return n }) == 1 else { return }
            try flipFirstByte(url)
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "b", "c"])
        #expect(rig.source.released.get().filter { $0 == "b" }.count == 1)
        for i in threeItems() { #expect(rig.exists(path(i))) }
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func itemThatFailsVerifyTwiceStaysPending() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.setBeforeReadBack { url in
            if url.lastPathComponent.hasSuffix("-b.jpg") { try flipFirstByte(url) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "b", "c"])
        #expect(try rig.ledger.pending(for: rig.destination.id, limit: 10).map(\.id) == ["b"])
        #expect(!rig.exists(path(threeItems()[0])))
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
    }

    @Test func repeatedVerifyFailuresNeedAttention() async throws {
        let items = (1...5).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        await rig.engine.setBeforeReadBack { url in try flipFirstByte(url) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        // i1 and its retry, then i2: three in one run.
        #expect(rig.source.exported.get() == ["i1", "i1", "i2"])
        #expect(await rig.status() == .needsAttention(
            "Copies to Synology don't match after writing. The NAS may have a disk problem."))
        for i in items { #expect(!rig.exists(path(i))) }
        #expect(try rig.ledger.stats(for: rig.destination.id).pending == 5)

        // The count starts again with each run.
        await rig.engine.setBeforeReadBack(nil)
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func cachingUnsupportedStopsWithClearText() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.setTurnOffCaching { _ in -1 }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        // Stopped at the first item, without a retry.
        #expect(rig.source.exported.get() == ["a"])
        #expect(await rig.status() == .needsAttention(
            "Synology can't be checked after copying, so DewPoint won't copy to it. Try a different share."))
        for i in threeItems() { #expect(!rig.exists(path(i))) }
        #expect(try rig.ledger.stats(for: rig.destination.id).pending == 3)
    }

    @Test func verifyFailuresAreNotCountedAsAFullDestination() async throws {
        let items = (1...6).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        await rig.engine.setBeforeReadBack { url in
            let name = url.lastPathComponent
            if ["i1", "i2", "i3", "i4"].contains(where: { name.hasSuffix("-\($0).jpg") }) { throw POSIXError(.ENOSPC) }
            if name.hasSuffix("-i5.jpg") { try flipFirstByte(url) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["i1", "i2", "i3", "i4", "i5", "i5", "i6"])
        #expect(rig.exists(path(items[5])))
        if case .needsAttention(let text) = await rig.status() { Issue.record("unexpected attention: \(text)") }
    }

    @Test func caughtUpSurvivesARestart() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let later = t0.addingTimeInterval(3600)
        let restarted = Engine(ledger: rig.ledger, sources: [rig.source], destinations: [rig.destination],
                               resolver: rig.resolver, disk: rig.disk, now: { later })
        await restarted.scanAll()
        await restarted.runOnce(full: false)
        #expect(await restarted.statuses[rig.destination.id] == .caughtUp(lastCopy: t0))
    }

    @Test func attentionStaysVisibleDuringARun() async throws {
        let folder = FakeSource(kinds: [.folderFile], folderName: "Scans", scope: "folder:Scans")
        folder.scanError.set(SourceError.accessDenied("Scans"))
        let rig = try Rig(items: threeItems(), sources: [folder])
        defer { rig.cleanUp() }
        let engine = rig.engine, id = rig.destination.id
        let seen = Locked<[ArchiveStatus?]>([])
        rig.source.duringExport.set { _ in
            let status = await engine.statuses[id]
            seen.update { $0.append(status) }
        }
        await engine.scanAll()
        await engine.runOnce(full: false)
        #expect(seen.get() == Array(repeating: .needsAttention("Can't read Scans."), count: 3))
    }

    @Test func fullCheckDoesNotRequeueWhenNASDrops() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        try FileManager.default.removeItem(at: rig.root.appendingPathComponent(path(threeItems()[0])))

        // Present when the run starts, gone when asked again; every stat times out.
        let calls = Locked(0)
        let root = rig.root
        let dropping = ClosureResolver {
            calls.update { n -> Int in n += 1; return n } == 1 ? .success(root) : .failure(.away)
        }
        let engine = Engine(ledger: rig.ledger, sources: [rig.source], destinations: [rig.destination],
                            resolver: dropping, disk: rig.disk, now: { t0 },
                            fileExists: { _ in throw POSIXError(.ETIMEDOUT) })
        await engine.runOnce(full: true)
        #expect(await engine.statuses[rig.destination.id] == .waiting(lastSeen: t0))
        #expect(try rig.ledger.stats(for: rig.destination.id).pending == 0)
        #expect(rig.source.exported.get() == ["a", "b", "c"])
    }

    @Test func fullCheckGoesOnWhenStatFailsButNASIsThere() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.statFails.set(true)
        rig.source.items.update { $0.append(item("d", daysOld: 0)) }
        rig.clock.set(t0.addingTimeInterval(60))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: true)
        // The check stopped, nothing was re-queued, and copying carried on.
        #expect(rig.source.exported.get() == ["a", "b", "c", "d"])
        #expect(await rig.status() == .caughtUp(lastCopy: t0.addingTimeInterval(60)))
    }

    @Test func itemsRouteToTheirOwnFolderSource() async throws {
        let a = FakeSource(kinds: [.folderFile], folderName: "A", scope: "folder:A",
                           items: [item("a1", daysOld: 1, kind: .folderFile, scope: "folder:A")])
        let b = FakeSource(kinds: [.folderFile], folderName: "B", scope: "folder:B",
                           items: [item("b1", daysOld: 2, kind: .folderFile, scope: "folder:B")])
        let rig = try Rig(items: [], sources: [a, b])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(a.exported.get() == ["a1"])
        #expect(b.exported.get() == ["b1"])
        #expect(b.released.get() == ["b1"])
        #expect(rig.exists("Folders/A/a1.jpg"))
        #expect(rig.exists("Folders/B/b1.jpg"))
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 0)
    }

    @Test func lastSeenMovesWithEachCopy() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let clock = rig.clock
        rig.source.duringExport.set { _ in clock.update { $0 = $0.addingTimeInterval(10) } }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.engine.lastSeen[rig.destination.id] == t0.addingTimeInterval(30))
    }

    @Test func ledgerFailureIsNotAFullDestination() async throws {
        let items = (1...6).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: [])
        defer { rig.cleanUp() }
        let file = rig.root.deletingLastPathComponent().appendingPathComponent("ledger-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) } }
        let ledger = try Ledger(url: file)
        try breakCopiesTable(at: file)
        let source = FakeSource(items: items)
        let engine = Engine(ledger: ledger, sources: [source], destinations: [rig.destination],
                            resolver: rig.resolver, disk: rig.disk, now: { t0 })
        await engine.scanAll()
        await engine.runOnce(full: false)
        #expect(source.exported.get().count == 6)
        if case .needsAttention = await engine.statuses[rig.destination.id] {
            Issue.record("ledger failures must not read as a full destination")
        }
        #expect(try ledger.stats(for: rig.destination.id).pending == 6)
    }

    @Test func overlappingScansReturnAtOnce() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let gate = Locked(0)
        rig.source.scanDelay.set(.milliseconds(30))
        rig.source.onScan.set { gate.update { $0 += 1 } }
        async let one: Void = rig.engine.scanAll()
        async let two: Void = rig.engine.scanAll()
        _ = await (one, two)
        #expect(gate.get() == 1)
    }

    @Test func fullRunAskedForDuringARunIsDoneAfterIt() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let engine = rig.engine
        await engine.scanAll()
        await engine.runOnce(full: false)
        try FileManager.default.removeItem(at: rig.root.appendingPathComponent(path(item("a", daysOld: 1))))
        rig.source.items.update { $0.append(item("d", daysOld: 0)) }
        rig.clock.set(t0.addingTimeInterval(60))
        await engine.scanAll()
        rig.source.duringExport.set { item in
            if item.id == "d" { await engine.runOnce(full: true) }
        }
        await engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "c", "d", "a"])
        #expect(rig.exists(path(item("a", daysOld: 1))))
    }

    @Test func etaFromRecentRate() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let engine = rig.engine, id = rig.destination.id, clock = rig.clock
        let seen = Locked<[String: ArchiveStatus?]>([:])
        rig.source.duringExport.set { item in
            let status = await engine.statuses[id]
            seen.update { $0[item.id] = status }
            clock.update { $0 = $0.addingTimeInterval(2) }   // each 10-byte file takes 2 s
        }
        await engine.scanAll()
        await engine.runOnce(full: false)
        #expect(seen.get()["a"] == .copying(remaining: 3, eta: nil))
        // 10 bytes in 2 s is 5 bytes/s; b and c are 20 bytes.
        #expect(seen.get()["b"] == .copying(remaining: 2, eta: 4))
        #expect(seen.get()["c"] == .copying(remaining: 1, eta: 2))
    }

    @Test func statsCountedOnceThenCountedDown() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let engine = rig.engine, id = rig.destination.id
        let seen = Locked<[ArchiveStatus?]>([])
        rig.source.duringExport.set { _ in
            let status = await engine.statuses[id]
            seen.update { $0.append(status) }
        }
        await engine.scanAll()
        await engine.runOnce(full: false)
        // The clock never moves, so the ledger is counted once, and each copy takes one off.
        #expect(seen.get() == [.copying(remaining: 3, eta: nil), .copying(remaining: 2, eta: nil),
                               .copying(remaining: 1, eta: nil)])
    }

    @Test func vanishedMountDoesNotRequeueEverything() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)

        // The share is unmounted at the first file checked: from then on every lstat is
        // ENOENT, root included, and the probe fails.
        let root = rig.root
        let away = root.deletingLastPathComponent().appendingPathComponent("unmounted-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: away) }
        let resolves = Locked(0)
        let probe = ClosureResolver {
            resolves.update { n -> Int in n += 1; return n } == 1 ? .success(root) : .failure(.away)
        }
        let unmounted = Locked(false)
        let engine = Engine(ledger: rig.ledger, sources: [rig.source], destinations: [rig.destination],
                            resolver: probe, disk: rig.disk, now: { t0 },
                            fileExists: { url in
                                if !unmounted.get() {
                                    try FileManager.default.moveItem(at: root, to: away)
                                    unmounted.set(true)
                                }
                                return try Engine.fileExists(url)
                            })
        await engine.runOnce(full: true)
        #expect(await engine.statuses[rig.destination.id] == .waiting(lastSeen: t0))
        #expect(try rig.ledger.stats(for: rig.destination.id).pending == 0)
        #expect(rig.source.exported.get() == ["a", "b", "c"])
    }

    @Test func missingTopFolderIsRequeued() async throws {
        let drive = FakeSource(kinds: [.driveFile], scope: "drive",
                               items: [item("d1", daysOld: 4, kind: .driveFile, scope: "drive")])
        let rig = try Rig(items: threeItems(), sources: [drive])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        // The root is there (the probe just worked), so a missing top folder means its files are missing.
        try FileManager.default.removeItem(at: rig.root.appendingPathComponent("Photos"))
        await rig.engine.runOnce(full: true)
        #expect(rig.logged.get().contains("Synology: Photos is missing, copying it again"))
        #expect(rig.source.exported.get() == ["a", "b", "c", "a", "b", "c"])
        for i in threeItems() { #expect(rig.exists(path(i))) }
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func fullCheckOfADestinationChosenAgain() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let b = threeItems()[0]
        try FileManager.default.removeItem(at: rig.root.appendingPathComponent(path(b)))
        // Chosen again: the new engine checks every copy there in its next run, full or not.
        let engine = Engine(ledger: rig.ledger, sources: [rig.source], destinations: [rig.destination],
                            resolver: rig.resolver, disk: rig.disk, now: { t0 }, fullCheck: [rig.destination.id])
        await engine.scanAll()
        await engine.runOnce(full: false)
        #expect(rig.exists(path(b)))
        #expect(await engine.fullChecksDone == [rig.destination.id])
        // Once only: the same engine's next run is not a check anyone asked for.
        await engine.runOnce(full: false)
        #expect(await engine.fullChecksDone.isEmpty)
    }

    @Test func fullChecksDoneAreOnlyThoseAskedForAndOnlyThisRun() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        // An ordinary full run is not a check anyone asked this engine for.
        await rig.engine.runOnce(full: true)
        #expect(await rig.engine.fullChecksDone.isEmpty)

        let engine = Engine(ledger: rig.ledger, sources: [rig.source], destinations: [rig.destination],
                            resolver: rig.resolver, disk: rig.disk, now: { t0 }, fullCheck: [rig.destination.id])
        await engine.runOnce(full: false)
        #expect(await engine.fullChecksDone == [rig.destination.id])
        await engine.runOnce(full: true)
        #expect(await engine.fullChecksDone.isEmpty)
    }

    @Test func topFolderThatCantBeCheckedCutsTheCheckShort() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        try FileManager.default.removeItem(at: rig.root.appendingPathComponent(path(threeItems()[0])))
        // The top folder can't be looked at (a timeout): not the same as missing.
        let root = rig.root
        let engine = Engine(ledger: rig.ledger, sources: [rig.source], destinations: [rig.destination],
                            resolver: rig.resolver, disk: rig.disk, now: { t0 }, fullCheck: [rig.destination.id],
                            fileExists: { url in
                                if url.path == root.appendingPathComponent("Photos").path { throw POSIXError(.ETIMEDOUT) }
                                return try Engine.fileExists(url)
                            },
                            log: { [logged = rig.logged] line in logged.update { $0.append(line) } })
        await engine.runOnce(full: false)
        #expect(try rig.ledger.stats(for: rig.destination.id).pending == 0)
        #expect(!rig.logged.get().contains { $0.contains("is missing") || $0.contains("copying it again") })
        #expect(await engine.fullChecksDone.isEmpty)
    }

    @Test func fullCheckOfADestinationChosenAgainWaitsForIt() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.resolver.result.set(.failure(.away))
        let engine = Engine(ledger: rig.ledger, sources: [rig.source], destinations: [rig.destination],
                            resolver: rig.resolver, disk: rig.disk, now: { t0 }, fullCheck: [rig.destination.id])
        await engine.runOnce(full: false)
        #expect(await engine.fullChecksDone.isEmpty)
    }

    @Test func clearedSourceProblemClearsAttention() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.scanError.set(SourceError.accessDenied("Photos"))
        await rig.engine.scanAll()
        #expect(await rig.status() == .needsAttention("Photos access is off. Turn it on in System Settings."))
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .needsAttention("Photos access is off. Turn it on in System Settings."))

        rig.source.scanError.set(nil)
        await rig.engine.scanAll()
        #expect(await rig.status() == .checking)
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }
    @Test func albumListsAreWritten() async throws {
        let photos = FakeAlbumSource(items: albumItems(), lists: [
            "Trip": ["c", "a", "notCopied"],
            "trip": ["b"],
            "Plans: 2027": ["a"],
            "Nothing yet": ["notCopied"],
        ])
        let rig = try Rig(items: [], sources: [photos])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
        func read(_ path: String) throws -> String {
            try String(contentsOf: rig.root.appendingPathComponent(path), encoding: .utf8)
        }
        let a = path(item("a", daysOld: 1)), b = path(item("b", daysOld: 2)), c = path(item("c", daysOld: 3))
        #expect(try read("Albums/Trip.txt") == [a, c].sorted().map { $0 + "\n" }.joined())
        #expect(try read("Albums/trip (2).txt") == "\(b)\n")
        #expect(try read("Albums/Plans_ 2027.txt") == "\(a)\n")
        #expect(!rig.exists("Albums/Nothing yet.txt"))
        #expect(!rig.exists(".versions"))

        // A second run with the same lists leaves them alone.
        await rig.engine.runOnce(full: false)
        #expect(!rig.exists(".versions"))
    }

    @Test func albumListsWaitForTheDestination() async throws {
        let photos = FakeAlbumSource(items: albumItems(), lists: ["Trip": ["a"]])
        let rig = try Rig(items: [], sources: [photos])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        try FileManager.default.removeItem(at: rig.root.appendingPathComponent("Albums"))
        rig.resolver.result.set(.failure(.away))
        await rig.engine.runOnce(full: false)
        #expect(!rig.exists("Albums"))
    }

    @Test func albumListsWaitUntilCaughtUp() async throws {
        let photos = FakeAlbumSource(items: albumItems(), lists: ["Trip": ["a", "b"]])
        let rig = try Rig(items: [], sources: [photos])
        defer { rig.cleanUp() }
        // Copying stops for low disk after "a": more is still to be copied.
        let disk = rig.disk
        photos.inner.beforeExport.set { item in
            if item.id == "a" { disk.free.set(19 * gb) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.exists(path(item("a", daysOld: 1))))
        #expect(await rig.status() == .pausedLowDisk(free: 19 * gb))
        #expect(!rig.exists("Albums"))

        // Once "b" is copied too, the run is caught up and the list is written.
        photos.inner.beforeExport.set(nil)
        rig.disk.free.set(100 * gb)
        await rig.engine.runOnce(full: false)
        #expect(rig.exists("Albums/Trip.txt"))
    }

    @Test func albumListsWrittenWhenOnlyFailedItemsRemain() async throws {
        let photos = FakeAlbumSource(items: albumItems(), lists: ["Trip": ["a", "b"]])
        photos.inner.beforeExport.set { item in
            if item.id == "b" { throw SourceError.gone(item.id) }
        }
        let rig = try Rig(items: [], sources: [photos])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
        let list = try String(contentsOf: rig.root.appendingPathComponent("Albums/Trip.txt"), encoding: .utf8)
        #expect(list == path(item("a", daysOld: 1)) + "\n")
    }

    // MARK: Nothing missed

    @Test func problemsListedAndCleared() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.beforeExport.set { item in
            if item.id == "b" { throw SourceError.gone(item.id) }
        }
        await rig.engine.setBeforeReadBack { url in
            if url.lastPathComponent.hasSuffix("-a.jpg") { try flipFirstByte(url) }
            if url.lastPathComponent.hasSuffix("-c.jpg") { throw POSIXError(.ENOSPC) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let reasons = Dictionary(uniqueKeysWithValues: try rig.ledger.problems(for: rig.destination.id).map { ($0.name, $0.reason) })
        #expect(reasons == [
            "a.jpg": "Didn't match after writing to Synology.",
            "b.jpg": "Gone from the source before it could be copied.",
            "c.jpg": String(POSIXError(.ENOSPC).localizedDescription.prefix(80)),
        ])
        #expect(try rig.ledger.problems(for: rig.destination.id).allSatisfy { $0.scope == "photos" && $0.when == t0 })
        #expect(await rig.engine.reports[rig.destination.id]?.problemCount == 3)

        rig.source.beforeExport.set(nil)
        await rig.engine.setBeforeReadBack(nil)
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
        #expect(try rig.ledger.problems(for: rig.destination.id).isEmpty)
        #expect(await rig.engine.reports[rig.destination.id]?.problemCount == 0)
    }

    @Test func destinationWideStopsRecordNoItemProblems() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.setTurnOffCaching { _ in -1 }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        guard case .needsAttention = await rig.status() else { Issue.record("expected attention"); return }
        #expect(try rig.ledger.problems(for: rig.destination.id).isEmpty)

        await rig.engine.setTurnOffCaching(nil)
        let resolver = rig.resolver
        await failWrites(rig.engine) { _ in
            resolver.result.set(.failure(.away))
            return timedOut()
        }
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .waiting(lastSeen: t0))
        #expect(try rig.ledger.problems(for: rig.destination.id).isEmpty)
    }

    @Test func scopeCountsMatch() async throws {
        let drive = FakeSource(kinds: [.driveFile], scope: "drive", items: [
            item("d1", daysOld: 4, kind: .driveFile, scope: "drive"),
            item("d2", daysOld: 5, kind: .driveFile, scope: "drive"),
        ])
        drive.beforeExport.set { item in
            if item.id == "d2" { throw SourceError.gone(item.id) }
        }
        let rig = try Rig(items: threeItems(), sources: [drive])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        // Counts are there before anything is copied.
        #expect(await rig.engine.reports[rig.destination.id]?.scopeCounts == [
            ScopeCount(scope: "drive", total: 2, verified: 0),
            ScopeCount(scope: "photos", total: 3, verified: 0),
        ])
        await rig.engine.runOnce(full: false)
        let report = await rig.engine.reports[rig.destination.id]
        #expect(report?.scopeCounts == [
            ScopeCount(scope: "drive", total: 2, verified: 1),
            ScopeCount(scope: "photos", total: 3, verified: 3),
        ])
        #expect(report?.scopeCounts.map(\.summary) == ["1 of 2 copied and verified", "3 of 3 copied and verified"])

        drive.beforeExport.set(nil)
        await rig.engine.runOnce(full: false)
        #expect(await rig.engine.reports[rig.destination.id]?.scopeCounts == [
            ScopeCount(scope: "drive", total: 2, verified: 2),
            ScopeCount(scope: "photos", total: 3, verified: 3),
        ])
    }

    // MARK: Without Pro, destinations beyond the free one are left alone

    @Test func lockedDestinationIsNotInTheEngine() async throws {
        let roots = try ["A", "B"].map { name -> URL in
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("engine-\(name)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        defer { roots.forEach { try? FileManager.default.removeItem(at: $0) } }
        let destinations = [Destination(id: "A", name: "Synology", bookmark: Data()),
                            Destination(id: "B", name: "Backup Disk", bookmark: Data())]
        let ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        let source = FakeSource(items: threeItems())
        let clock = Locked(t0)
        let asked = Locked<[DestinationID]>([])
        let resolver = ClosureByID { id in
            asked.update { $0.append(id) }
            return .success(roots[id == "A" ? 0 : 1])
        }
        func engine(isPro: Bool) -> Engine {
            Engine(ledger: ledger, sources: [source],
                   destinations: ProLimits.usableDestinations(destinations, isPro: isPro),
                   resolver: resolver, disk: FakeDisk(100 * gb), now: { clock.get() })
        }

        // With Pro, both get every copy and a SHA256SUMS.
        let pro = engine(isPro: true)
        await pro.scanAll()
        await pro.runOnce(full: false)
        let sumsB = roots[1].appendingPathComponent("SHA256SUMS")
        #expect(threeItems().allSatisfy { FileManager.default.fileExists(atPath: roots[1].appendingPathComponent(path($0)).path) })
        #expect(FileManager.default.fileExists(atPath: sumsB.path))

        // Pro is refunded. A month later something new waits, a copy on B has gone bad and
        // B's SHA256SUMS was deleted by hand: B is neither copied to, checked nor rewritten.
        let free = engine(isPro: false)
        asked.set([])
        let e = item("e", daysOld: 0)
        source.items.update { $0.append(e) }
        try flipFirstByte(roots[1].appendingPathComponent(path(threeItems()[0])))
        try FileManager.default.removeItem(at: sumsB)
        clock.set(t0.addingTimeInterval(31 * 86_400))
        await free.scanAndRun(full: true)

        #expect(asked.get().allSatisfy { $0 == "A" })
        #expect(FileManager.default.fileExists(atPath: roots[0].appendingPathComponent(path(e)).path))
        #expect(!FileManager.default.fileExists(atPath: roots[1].appendingPathComponent(path(e)).path))
        #expect(!FileManager.default.fileExists(atPath: sumsB.path))
        #expect(await free.statuses["B"] == nil)
        #expect(await free.reports["B"] == nil)
        #expect(await free.lastSeen["B"] == nil)
        #expect(try ledger.problems(for: "B").isEmpty)
        #expect(await free.reports["A"]?.auditDue == 0)
    }

    @Test func dueFilesAuditedWhenCaughtUp() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 0)

        // A month later, one file has gone bad on the NAS.
        let b = threeItems()[0]
        try flipFirstByte(rig.root.appendingPathComponent(path(b)))
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        await rig.engine.scanAll()
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 3)
        await rig.engine.runOnce(full: false)
        // Found, copied again at once, the damaged file kept as an old version.
        #expect(rig.source.exported.get() == ["a", "b", "c", "b"])
        #expect(try Data(contentsOf: rig.root.appendingPathComponent(path(b))) == Data(repeating: 7, count: 10))
        #expect(rig.exists(".versions/\(path(b))"))
        #expect(await rig.status() == .caughtUp(lastCopy: t0.addingTimeInterval(31 * 86_400)))
        #expect(try rig.ledger.problems(for: rig.destination.id).isEmpty)
        // All checked; the new copy of b was read back when written, so it is not due either.
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 0)
    }

    @Test func noAuditUntilCaughtUp() async throws {
        // No audit while copying is still making progress: here it is paused for low disk
        // with a new item still to copy.
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        rig.source.items.update { $0.append(item("d", daysOld: 0)) }
        rig.disk.free.set(19 * gb)
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .pausedLowDisk(free: 19 * gb))
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 3)
    }

    @Test func auditRunsWhenOnlyFailedItemsRemain() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.beforeExport.set { item in
            if item.id == "b" { throw SourceError.gone(item.id) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 0)
    }

    @Test func auditThatFindsABadCopyThenLosesTheDestinationIsNotCaughtUp() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        for i in threeItems() { try flipFirstByte(rig.root.appendingPathComponent(path(i))) }
        let later = t0.addingTimeInterval(31 * 86_400)
        rig.clock.set(later)
        // The first copy checked is bad; then the NAS goes away.
        let away = rig.root.deletingLastPathComponent().appendingPathComponent("away-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: away) }
        let checks = Locked(0)
        let root = rig.root, resolver = rig.resolver
        await rig.engine.setBeforeAuditCheck {
            guard checks.update({ n -> Int in n += 1; return n }) == 2 else { return }
            try? FileManager.default.moveItem(at: root, to: away)
            resolver.result.set(.failure(.away))
        }
        await rig.engine.runOnce(full: false)
        #expect(try rig.ledger.stats(for: rig.destination.id).pending == 1)
        #expect(await rig.status() == .waiting(lastSeen: later))
    }

    @Test func unreadableCopyIsAProblemAfterTheAudit() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let a = rig.root.appendingPathComponent(path(item("a", daysOld: 1)))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: a.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: a.path) }
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        await rig.engine.runOnce(full: false)
        #expect(try rig.ledger.problems(for: rig.destination.id).map(\.name) == ["a.jpg"])
        #expect(rig.source.exported.get() == ["a", "b", "c"])
        #expect(await rig.engine.reports[rig.destination.id]?.problemCount == 1)
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 1)
    }

    @Test func auditOnAShareThatCantBeReadUncachedNeedsAttention() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        await rig.engine.setTurnOffCaching { _ in -1 }
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .needsAttention(
            "Synology can't be checked after copying, so DewPoint won't copy to it. Try a different share."))
        // Nothing judged: no problems, nothing copied again, all still due.
        #expect(try rig.ledger.problems(for: rig.destination.id).isEmpty)
        #expect(try rig.ledger.stats(for: rig.destination.id).pending == 0)
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 3)
    }

    @Test func fullCheckListsMissingFilesUntilCopiedAgain() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let b = threeItems()[0]
        try FileManager.default.removeItem(at: rig.root.appendingPathComponent(path(b)))
        // Low on disk: the check runs, then copying pauses before b is copied again.
        rig.disk.free.set(19 * gb)
        await rig.engine.runOnce(full: true)
        #expect(await rig.status() == .pausedLowDisk(free: 19 * gb))
        #expect(try rig.ledger.problems(for: rig.destination.id).map(\.reason)
                == ["Missing at the destination. Copying it again."])
        rig.disk.free.set(100 * gb)
        await rig.engine.runOnce(full: false)
        #expect(try rig.ledger.problems(for: rig.destination.id).isEmpty)
        #expect(rig.exists(path(b)))
    }

    /// Copies all three, then "b" is deleted from the source and its copy goes missing.
    private func rigWithRemovedItemMissing() async throws -> Rig {
        let rig = try Rig(items: threeItems())
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.source.items.update { $0.removeAll { $0.id == "b" } }
        await rig.engine.scanAll()
        try FileManager.default.removeItem(at: rig.root.appendingPathComponent(path(threeItems()[0])))
        return rig
    }

    @Test func fullCheckDoesNotPromiseToCopyAnItemRemovedAtTheSource() async throws {
        let rig = try await rigWithRemovedItemMissing()
        defer { rig.cleanUp() }
        await rig.engine.runOnce(full: true)
        #expect(try rig.ledger.problems(for: rig.destination.id).map(\.reason)
                == ["Missing at the destination; no longer in the source, so not copied again."])
        #expect(!rig.logged.get().contains { $0.contains("copying it again") })
        #expect(rig.source.exported.get() == ["a", "b", "c"])
    }

    @Test func auditDoesNotPromiseToCopyAnItemRemovedAtTheSource() async throws {
        let rig = try await rigWithRemovedItemMissing()
        defer { rig.cleanUp() }
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        await rig.engine.runOnce(full: false)
        #expect(try rig.ledger.problems(for: rig.destination.id).map(\.reason)
                == ["Missing at the destination; no longer in the source, so not copied again."])
        #expect(!rig.logged.get().contains { $0.contains("copying it again") })
        #expect(rig.source.exported.get() == ["a", "b", "c"])
    }

    @Test func sumsFileListsEveryCopy() async throws {
        let odd = SourceItem(id: "odd", kind: .photo, scope: "photos", name: "new\nline My Photo.jpg", group: nil,
                             date: t0, size: 12, fingerprint: "f-odd")
        let drive = FakeSource(kinds: [.driveFile], scope: "drive", items: [
            item("d1", daysOld: 4, kind: .driveFile, scope: "drive"),
        ])
        let rig = try Rig(items: threeItems() + [odd], sources: [drive])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))

        let text = try String(contentsOf: rig.root.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        #expect(text.hasSuffix("\n"))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        let copies = try rig.ledger.checksums(for: rig.destination.id)
        #expect(lines.count == 5)
        #expect(copies.allSatisfy { !$0.relativePath.contains("\n") && !$0.relativePath.contains("\r") })
        #expect(lines == copies.map { "\($0.sha256)  \($0.relativePath)" })
        #expect(lines.map { Array($0.dropFirst(66).utf8) } == lines.map { Array($0.dropFirst(66).utf8) }.sorted { $0.lexicographicallyPrecedes($1) })
        for line in lines {
            #expect(line.wholeMatch(of: /[0-9a-f]{64}  [^\n]+/) != nil, "\(line)")
            let hash = String(line.prefix(64)), relative = String(line.dropFirst(66))
            let writer = SafeWriter(root: rig.root)
            #expect(try writer.uncachedSHA256(of: rig.root.appendingPathComponent(relative)).hash == hash)
        }
        #expect(lines.contains { $0.hasSuffix("  Drive/d1.jpg") })
        #expect(lines.contains { $0.hasSuffix("  Photos/2026/12/new_line My Photo.jpg") })

        // The standard tool agrees, when it is there.
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/shasum") {
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
            check.arguments = ["-a", "256", "-c", "SHA256SUMS"]
            check.currentDirectoryURL = rig.root
            check.standardOutput = FileHandle.nullDevice
            check.standardError = FileHandle.nullDevice
            try check.run()
            check.waitUntilExit()
            #expect(check.terminationStatus == 0)
        }

        // Unchanged, it is left alone; a new copy rewrites it, keeping the old one.
        await rig.engine.runOnce(full: false)
        #expect(!rig.exists(".versions"))
        rig.source.items.update { $0.append(item("e", daysOld: 0)) }
        rig.clock.set(t0.addingTimeInterval(60))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let updated = try String(contentsOf: rig.root.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        #expect(updated.split(separator: "\n").count == 6)
        #expect(!rig.exists(".versions"))
    }

    /// SHA256SUMS is not built again while nothing it is made from has changed, but every
    /// change shows, even a copy made again at the same moment, and the file is always
    /// byte for byte what the ledger's copies make.
    @Test func checksumsFollowEveryChange() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let file = rig.root.appendingPathComponent("SHA256SUMS")
        func expected() throws -> Data {
            Data(try rig.ledger.checksums(for: rig.destination.id).map { "\($0.sha256)  \($0.relativePath)\n" }.joined().utf8)
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(try Data(contentsOf: file) == (try expected()))
        let written = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date

        // Nothing changed: left as it is.
        await rig.engine.runOnce(full: false)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date == written)

        // "a" changed and is copied again, the clock not having moved.
        var changed = item("a", daysOld: 1, size: 20)
        changed.fingerprint = "f-a2"
        rig.source.items.update { items in items = items.map { $0.id == "a" ? changed : $0 } }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
        #expect(try Data(contentsOf: file) == (try expected()))
        #expect(try String(contentsOf: file, encoding: .utf8).contains(SafeWriter.hex(SHA256.hash(data: Data(repeating: 7, count: 20)))))

        // Replaced at the destination by something else: written again, theirs kept.
        try Data("someone else's\n".utf8).write(to: file)
        await rig.engine.runOnce(full: false)
        #expect(try Data(contentsOf: file) == (try expected()))
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.root.appendingPathComponent(".versions/SHA256SUMS").path).count == 1)

        // Deleted at the destination: written again.
        try FileManager.default.removeItem(at: file)
        await rig.engine.runOnce(full: false)
        #expect(try Data(contentsOf: file) == (try expected()))
    }

    /// An iCloud Drive scan that finds nothing (on a new Mac, still syncing) marks nothing
    /// removed and touches nothing at the destination; found again as they were, nothing is
    /// copied again. A scan that finds some is taken as it is: no floor, unlike Photos.
    @Test func emptyDriveScanLeavesTheDestinationAlone() async throws {
        let files = [item("d1", daysOld: 4, kind: .driveFile, scope: "drive"),
                     item("d2", daysOld: 5, kind: .driveFile, scope: "drive")]
        let drive = FakeSource(kinds: [.driveFile], scope: "drive", items: files)
        let rig = try Rig(items: threeItems(), sources: [drive])
        defer { rig.cleanUp() }
        func snapshot() throws -> [String: Date] {
            var found: [String: Date] = [:]
            let walker = FileManager.default.enumerator(at: rig.root, includingPropertiesForKeys: [.contentModificationDateKey])
            while let url = walker?.nextObject() as? URL {
                found[url.path] = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            return found
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
        let before = try snapshot()

        drive.items.set([])
        rig.clock.set(t0.addingTimeInterval(3600))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 0)
        #expect(try rig.ledger.liveItemCount(scope: "drive") == 2)
        #expect(rig.logged.get().contains("iCloud Drive: full scan found 0 of 2 items, so nothing was marked removed"))
        #expect(try snapshot() == before)

        drive.items.set(files)
        rig.clock.set(t0.addingTimeInterval(7200))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 0)
        #expect(try rig.ledger.liveItemCount(scope: "drive") == 2)
        #expect(drive.exported.get().sorted() == ["d1", "d2"])
        #expect(try snapshot() == before)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))

        drive.items.set([files[0]])
        await rig.engine.scanAll()
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 1)
        #expect(try rig.ledger.liveItemCount(scope: "drive") == 1)
    }

    @Test func sumsWaitUntilCaughtUp() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let disk = rig.disk
        rig.source.beforeExport.set { item in
            if item.id == "a" { disk.free.set(19 * gb) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .pausedLowDisk(free: 19 * gb))
        #expect(!rig.exists("SHA256SUMS"))
    }

    @Test func checksumsWrittenWhenOnlyFailedItemsRemain() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.beforeExport.set { item in
            if item.id == "b" { throw SourceError.gone(item.id) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
        let sums = try String(contentsOf: rig.root.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        let paths = sums.split(separator: "\n").map { String($0.split(separator: " ").last ?? "") }
        #expect(paths == [item("a", daysOld: 1), item("c", daysOld: 3)].map(path).sorted())
    }

    @Test func notCopiedAllButWhileUntriedItemsRemain() async throws {
        // A source that can't be read leaves its items untried: not "all but".
        let drive = FakeSource(kinds: [.driveFile], scope: "drive",
                               items: [item("d1", daysOld: 4, kind: .driveFile, scope: "drive")])
        let rig = try Rig(items: threeItems(), sources: [drive])
        defer { rig.cleanUp() }
        rig.source.beforeExport.set { item in
            if item.id == "b" { throw SourceError.gone(item.id) }
        }
        await rig.engine.scanAll()
        drive.scanError.set(CocoaError(.fileReadUnknown))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        guard case .needsAttention = await rig.status() else {
            Issue.record("expected the source's attention, got \(String(describing: await rig.status()))")
            return
        }
        #expect(!rig.exists("SHA256SUMS"))
    }

    @Test func emptiedAlbumIsWritten() async throws {
        let photos = FakeAlbumSource(items: albumItems(), lists: ["Trip": ["a"], "Nothing yet": ["notCopied"]])
        let rig = try Rig(items: [], sources: [photos])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.exists("Albums/Trip.txt"))
        #expect(!rig.exists("Albums/Nothing yet.txt"))

        photos.lists.set(["Trip": ["notCopied"], "Nothing yet": []])
        await rig.engine.runOnce(full: false)
        #expect(try Data(contentsOf: rig.root.appendingPathComponent("Albums/Trip.txt")).isEmpty)
        #expect(!rig.exists(".versions"))
        #expect(!rig.exists("Albums/Nothing yet.txt"))
    }

    @Test func newCopiesAreNotDueForThirtyDays() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let reads = Locked(0)
        await rig.engine.setBeforeAuditCheck { reads.update { $0 += 1 } }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 0)
        rig.clock.set(t0.addingTimeInterval(29 * 86_400))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(reads.get() == 0)
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 0)

        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        await rig.engine.scanAll()
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 3)
        await rig.engine.runOnce(full: false)
        #expect(reads.get() == 3)
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 0)
    }

    @Test func auditRunsInSlices() async throws {
        let items = (1...5).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        // Each file takes 6 minutes to check, so a 15-minute slice holds three.
        let clock = rig.clock
        let checked = Locked(0)
        await rig.engine.setBeforeAuditCheck {
            checked.update { $0 += 1 }
            clock.update { $0 = $0.addingTimeInterval(6 * 60) }
        }
        await rig.engine.runOnce(full: false)
        #expect(checked.get() == 3)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 2)

        // New items are copied first, then the check goes on with the files still due.
        rig.source.items.update { $0.append(item("new", daysOld: 0)) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().last == "new")
        #expect(checked.get() == 5)
        #expect(await rig.engine.reports[rig.destination.id]?.auditDue == 0)
    }

    @Test func stopDuringAuditStopsTheEngine() async throws {
        let other = Destination(id: "E", name: "Other", bookmark: Data())
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let otherRoot = rig.root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        let roots = [rig.destination.id: rig.root, other.id: otherRoot]
        let engine = Engine(ledger: rig.ledger, sources: [rig.source], destinations: [rig.destination, other],
                            resolver: ByIDResolver(roots: roots), disk: rig.disk, now: { [clock = rig.clock] in clock.get() })
        await engine.scanAll()
        await engine.runOnce(full: false)
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        let checked = Locked(0)
        await engine.setBeforeAuditCheck {
            if checked.update({ n -> Int in n += 1; return n }) == 2 { await engine.stop() }
        }
        await engine.runOnce(full: false)
        // One file checked, then the stop: the rest of D and all of E stay due.
        let cutoff = t0.addingTimeInterval(31 * 86_400 - Auditor.recheckInterval)
        #expect(try rig.ledger.auditDueCount(for: rig.destination.id, before: cutoff) == 2)
        #expect(try rig.ledger.auditDueCount(for: other.id, before: cutoff) == 3)
        #expect(checked.get() == 2)

        // The next run carries on.
        await engine.setBeforeAuditCheck(nil)
        await engine.runOnce(full: false)
        #expect(try rig.ledger.auditDueCount(for: rig.destination.id, before: cutoff) == 0)
        #expect(try rig.ledger.auditDueCount(for: other.id, before: cutoff) == 0)
    }

    @Test func unreadableFilesDontStarveTheAudit() async throws {
        let items = ["a1", "a2", "b1", "b2", "b3"].enumerated().map { item($1, daysOld: $0 + 1) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let locked = ["a1", "a2"].map { id in rig.root.appendingPathComponent(path(items.first { $0.id == id }!)) }
        for url in locked { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path) }
        defer { for url in locked { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) } }
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        // Each check takes 10 minutes: two per 15-minute slice.
        let clock = rig.clock
        await rig.engine.setBeforeAuditCheck { clock.update { $0 = $0.addingTimeInterval(10 * 60) } }
        for _ in 0..<3 { await rig.engine.runOnce(full: false) }
        // The unreadable pair went first once, then waited behind the rest: all of b got checked.
        let cutoff = clock.get().addingTimeInterval(-Auditor.recheckInterval)
        let due = try rig.ledger.auditDue(for: rig.destination.id, before: cutoff, limit: 10).map(\.relativePath)
        #expect(due.count == 2)
        #expect(due.allSatisfy { $0.hasSuffix("/a1.jpg") || $0.hasSuffix("/a2.jpg") })
        #expect(await rig.engine.reports[rig.destination.id]?.problemCount == 2)
        #expect(await rig.engine.reports[rig.destination.id]?.scopeCounts
                == [ScopeCount(scope: "photos", total: 5, verified: 3)])
    }

    @Test func existingUserFileIsVersionedNotReplaced() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        try Data("the user's own list\n".utf8).write(to: rig.root.appendingPathComponent("SHA256SUMS"))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        // Theirs is kept as an old version; ours takes the name.
        let versions = rig.root.appendingPathComponent(".versions/SHA256SUMS")
        let kept = try FileManager.default.contentsOfDirectory(atPath: versions.path)
        #expect(kept.count == 1)
        #expect(try String(contentsOf: versions.appendingPathComponent(kept[0]), encoding: .utf8) == "the user's own list\n")
        #expect(try String(contentsOf: rig.root.appendingPathComponent("SHA256SUMS"), encoding: .utf8).hasSuffix("c.jpg\n"))

        // From then on it is ours: replaced in place, and not even read while unchanged.
        let reads = Locked(0)
        await rig.engine.setTurnOffCaching { fd in reads.update { $0 += 1 }; return fcntl(fd, F_NOCACHE, 1) }
        await rig.engine.runOnce(full: false)
        #expect(reads.get() == 0)
        rig.source.items.update { $0.append(item("d", daysOld: 0)) }
        rig.clock.set(t0.addingTimeInterval(60))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: versions.path).count == 1)
        #expect(try String(contentsOf: rig.root.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
            .split(separator: "\n").count == 4)
    }

    @Test func checksumsFailureIsReported() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        // Something the writer can't replace sits where the file goes.
        try FileManager.default.createDirectory(at: rig.root.appendingPathComponent("SHA256SUMS"),
                                                withIntermediateDirectories: true)
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let error = await rig.engine.reports[rig.destination.id]?.checksumsError
        // The reason alone: the menu puts it in its own words.
        #expect(error?.isEmpty == false)
        #expect(error?.contains("SHA256SUMS") == false)
        // Not caught up without its checksum file.
        #expect(await rig.status() == .needsAttention(StatusWords.checksumsError(error ?? "")))

        try FileManager.default.removeItem(at: rig.root.appendingPathComponent("SHA256SUMS"))
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
        #expect(await rig.engine.reports[rig.destination.id]?.checksumsError == nil)
        #expect(rig.exists("SHA256SUMS"))
    }

    @Test func itemWhoseSourceIsGoneIsAProblem() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        // Scanned by a folder source that has since been taken out of the settings.
        try rig.ledger.recordScan([item("f", daysOld: 1, kind: .folderFile, scope: "folder:Old")],
                                  scope: "folder:Old", at: t0)
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(try rig.ledger.problems(for: rig.destination.id).map(\.reason) == ["Its source is no longer set up."])
    }

    @Test func itemThatCantBeNamedIsAProblem() async throws {
        let rig = try Rig(items: [])
        defer { rig.cleanUp() }
        let file = rig.root.deletingLastPathComponent().appendingPathComponent("ledger-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) } }
        let ledger = try Ledger(url: file)
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "CREATE TRIGGER fail_paths BEFORE INSERT ON paths BEGIN SELECT RAISE(ABORT, 'broken'); END;",
                             nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let source = FakeSource(items: [item("a", daysOld: 1)])
        let engine = Engine(ledger: ledger, sources: [source], destinations: [rig.destination],
                            resolver: rig.resolver, disk: rig.disk, now: { t0 })
        await engine.scanAll()
        await engine.runOnce(full: false)
        #expect(try ledger.problems(for: rig.destination.id).map(\.reason) == ["Couldn't give it a name in the archive."])
    }

    @Test func limitedPhotosAccessNeedsAttentionAndRemovesNothing() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        rig.source.scanError.set(SourceError.accessLimited("Photos"))
        await rig.engine.scanAll()
        let limited = ArchiveStatus.needsAttention(
            "Photos access is limited to some photos. Allow full access in System Settings.")
        #expect(await rig.status() == limited)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 0)
        #expect(try rig.ledger.stats(for: rig.destination.id).pending == 3)
    }

    @Test func limitedPhotosAccessDuringACopyListsNoItems() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.beforeExport.set { _ in throw SourceError.accessLimited("Photos") }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .needsAttention(
            "Photos access is limited to some photos. Allow full access in System Settings."))
        #expect(try rig.ledger.problems(for: rig.destination.id).isEmpty)
    }

    @Test func sourceAccessDeniedListsNoItems() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.beforeExport.set { _ in throw SourceError.accessDenied("Photos") }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .needsAttention("Photos access is off. Turn it on in System Settings."))
        #expect(try rig.ledger.problems(for: rig.destination.id).isEmpty)
    }

    // MARK: Log

    @Test func logSaysWhatWasCopiedAndChecked() async throws {
        let rig = try Rig(items: [item("a", daysOld: 1)])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let lines = rig.logged.get()
        let copied = lines.filter { $0.hasPrefix("Copied to Synology: Photos/") }
        #expect(copied.count == 1)
        #expect(copied.first?.contains("10 bytes") == true)
        #expect(copied.first?.contains("matched on reading back") == true)
        #expect(lines.contains("Synology: Copying, 1 left"))
        #expect(lines.last == "Synology: Caught up. Safe to switch off.")
    }

    @Test func logSaysWhenACopyDidNotMatch() async throws {
        let rig = try Rig(items: [item("a", daysOld: 1)])
        defer { rig.cleanUp() }
        await rig.engine.setBeforeReadBack { url in try flipFirstByte(url) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let mismatches = rig.logged.get().filter { $0.hasPrefix("Didn't match on reading back from Synology: ") }
        #expect(mismatches.count == 2)
    }

    @Test func logSaysWhyAnItemWasSkipped() async throws {
        let rig = try Rig(items: [item("a", daysOld: 1)])
        defer { rig.cleanUp() }
        rig.source.shortWrites.set(["a"])
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.logged.get().contains("Not copied to Synology: a.jpg: Changed at the source while it was being copied."))
    }

    @Test func logSaysWhatTheAuditFound() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        try Data("damaged".utf8).write(to: rig.root.appendingPathComponent(path(threeItems()[0])))
        await rig.engine.runOnce(full: false)
        #expect(rig.logged.get().contains("Checked 3 copies at Synology: 1 bad, 0 unreadable"))
    }

    @Test func logSaysWhenTheDestinationIsAway() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.resolver.result.set(.failure(.away))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        await rig.engine.runOnce(full: false)
        // Logged once, when it changes (the scan logs its own start and end).
        #expect(rig.logged.get() == ["Synology: Checking for new files\u{2026}",
                                     "Photos: full scan started", "Photos: full scan, 3 items in 0 s",
                                     "Synology: Waiting for Synology, not seen yet"])
    }

    @Test func unreadableSourceIsLoggedOnceNotPerItem() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.beforeExport.set { _ in throw SourceError.accessDenied("Photos") }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let lines = rig.logged.get()
        #expect(lines.filter { $0.hasPrefix("Not copied") }.isEmpty)
        #expect(lines.last == "Synology: Photos access is off. Turn it on in System Settings.")
    }

    @Test func reportsCanBeReadBeforeAnyRun() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        try rig.ledger.recordScan(threeItems(), scope: "photos", at: t0)
        #expect(await rig.engine.reports[rig.destination.id] == nil)
        await rig.engine.refreshReports()
        let report = await rig.engine.reports[rig.destination.id]
        #expect(report?.scopeCounts == [ScopeCount(scope: "photos", total: 3, verified: 0)])
    }
}
/// Resolves each destination to its own folder.
private struct ByIDResolver: DestinationResolver {
    let roots: [DestinationID: URL]
    func resolve(_ d: Destination) async -> Result<URL, DestinationProblem> {
        roots[d.id].map { .success($0) } ?? .failure(.away)
    }
}

/// Scans that run alongside copying (`Engine.scanAndRun`), record in chunks, and for a
/// source that can report its changes, scan only those between full scans.
@Suite struct ScanningTests {
    private func isCaughtUp(_ status: ArchiveStatus?) -> Bool {
        if case .caughtUp = status { return true }
        return false
    }

    @Test func copyingStartsBeforeAllScansFinish() async throws {
        let drive = FakeSource(kinds: [.driveFile], scope: "drive",
                               items: [item("d", daysOld: 0, kind: .driveFile, scope: "drive")])
        let gate = Gate()
        drive.beforeHanding.set { try await gate.wait() }
        let rig = try Rig(items: threeItems(), sources: [drive])
        defer { rig.cleanUp() }
        let engine = rig.engine
        let run = Task { await engine.scanAndRun(full: false) }

        // Photos' items are copied, newest first, while iCloud Drive is still being scanned.
        #expect(await eventually { rig.source.exported.get().count == 3 })
        #expect(rig.source.exported.get() == ["a", "b", "c"])
        #expect(gate.waiting == 1)
        #expect(drive.exported.get().isEmpty)
        // Nothing known is left, but a scan is still going.
        #expect(await eventually { await rig.status() == .checking })

        gate.open()
        await run.value
        #expect(drive.exported.get() == ["d"])
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func notCaughtUpWhileAScanIsRunning() async throws {
        let drive = FakeSource(kinds: [.driveFile], scope: "drive")
        let rig = try Rig(items: threeItems(), sources: [drive])
        defer { rig.cleanUp() }
        let engine = rig.engine
        await engine.scanAndRun(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))

        // Next run: everything known is copied, but iCloud Drive's scan is held.
        let gate = Gate()
        drive.beforeHanding.set { try await gate.wait() }
        let scanEnded = Locked(false)
        let caughtUpBeforeScanEnded = Locked(false)
        let published = Locked<[ArchiveStatus]>([])
        await engine.setOnPublish { _, status in
            published.update { $0.append(status) }
            if case .caughtUp = status, !scanEnded.get() { caughtUpBeforeScanEnded.set(true) }
        }
        let run = Task { await engine.scanAndRun(full: false) }
        #expect(await eventually { gate.waiting == 1 })
        #expect(await eventually { await rig.status() == .checking })
        try await Task.sleep(for: .milliseconds(30))
        #expect(await rig.status() == .checking)

        scanEnded.set(true)
        gate.open()
        await run.value
        #expect(!caughtUpBeforeScanEnded.get())
        #expect(published.get().first == .checking)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func outerCancellationNeverEndsCaughtUp() async throws {
        let drive = FakeSource(kinds: [.driveFile], scope: "drive")
        let scanGate = Gate()
        drive.beforeHanding.set { try await scanGate.wait() }
        let rig = try Rig(items: threeItems(), sources: [drive])
        defer { rig.cleanUp() }
        // The last of Photos' items is held part way through its copy, and then finishes
        // even though the run was cancelled meanwhile.
        let copyHeld = Locked(false)
        let copyGo = Locked(false)
        rig.source.exportIgnoresCancellation.set(true)
        rig.source.duringExport.set { item in
            guard item.id == "c" else { return }
            copyHeld.set(true)
            while !copyGo.get() { await Task.yield() }
        }
        let caughtUp = Locked(false)
        await rig.engine.setOnPublish { _, status in
            if case .caughtUp = status { caughtUp.set(true) }
        }
        let engine = rig.engine
        let run = Task { await engine.scanAndRun(full: false) }
        #expect(await eventually { copyHeld.get() && scanGate.waiting == 1 })

        // The task running the run is cancelled, not stopped through `stop()`. iCloud Drive's
        // scan is cancelled with it and so ends, but it never finished: once the copy under
        // way is done and nothing is left, the run must still not end caught up.
        run.cancel()
        #expect(await eventually {
            rig.logged.get().contains("iCloud Drive: full scan stopped after 0 items; nothing marked removed")
        })
        copyGo.set(true)
        await run.value
        #expect(rig.source.exported.get() == ["a", "b", "c"])
        #expect(!caughtUp.get())
        #expect(!isCaughtUp(await rig.status()))
    }

    @Test func cancelledScanRemovesNothing() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let engine = rig.engine
        await engine.scanAndRun(full: false)
        #expect(try rig.ledger.stats(for: rig.destination.id).copied == 3)

        // Only "a" is handed over before the run is stopped: b and c were not seen, but the
        // scan didn't finish, so they are not taken as gone.
        rig.source.items.set([item("a", daysOld: 1), item("b", daysOld: 2), item("c", daysOld: 3)])
        rig.source.chunkSize.set(1)
        let gate = Gate()
        rig.source.afterChunk.set { _ in try await gate.wait() }
        let run = Task { await engine.scanAndRun(full: false) }
        #expect(await eventually { gate.waiting == 1 })
        await engine.stop()
        await run.value
        #expect(gate.waiting == 0)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 0)
        #expect(rig.logged.get().contains("Photos: full scan stopped after 1 item; nothing marked removed"))
        #expect(!isCaughtUp(await rig.status()))

        // The same for a scan that fails part way: what it recorded is kept, nothing removed.
        rig.source.afterChunk.set(nil)
        rig.source.items.set([item("e", daysOld: 0)])
        rig.source.failAfterChunks.set((count: 1, error: POSIXError(.EIO)))
        await engine.scanAndRun(full: false)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 0)
        #expect(try rig.ledger.scopeCounts(for: rig.destination.id).map(\.total) == [4])
        let text = "Couldn't check Photos for new files: \(POSIXError(.EIO).localizedDescription)"
        #expect(await rig.status() == .needsAttention(text))

        // A scan that completes does mark what it didn't see as gone.
        rig.source.failAfterChunks.set(nil)
        rig.source.items.set([item("a", daysOld: 1)])
        await engine.scanAndRun(full: false)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 3)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func chunkedRecordingKeepsNewestFirst() async throws {
        // Handed over newest first, two at a time, as Photos does.
        let items = (0..<7).map { item("p\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        rig.source.chunkSize.set(2)
        let chunks = Locked(0)
        rig.source.afterChunk.set { n in chunks.set(n) }
        await rig.engine.scanAndRun(full: false)
        #expect(chunks.get() == 4)
        #expect(rig.source.exported.get() == items.map(\.id))
        #expect(await rig.status() == .caughtUp(lastCopy: t0))

        // Chunks that come in any order still leave the ledger newest first, nothing removed.
        let other = try Rig(items: [items[3], items[6], items[0], items[5], items[1], items[4], items[2]])
        defer { other.cleanUp() }
        other.source.chunkSize.set(3)
        await other.engine.scanAll()
        #expect(try other.ledger.pending(for: other.destination.id, limit: 10).map(\.id) == items.map(\.id))
        #expect(try other.ledger.stats(for: other.destination.id).removedAtSource == 0)
    }

    /// An item of a Photos-like source: "<asset>#<resource type>" (1 is a photo).
    private func asset(_ id: String, type: Int = 1, daysOld: Int) -> SourceItem {
        item("\(id)#\(type)", daysOld: daysOld)
    }

    /// Assets a (newest), b and c, one photo each.
    private func threeAssets() -> [SourceItem] {
        [asset("b", daysOld: 2), asset("c", daysOld: 3), asset("a", daysOld: 1)]
    }

    /// A rig whose only source can report its changes.
    private func trackingRig(_ items: [SourceItem]) throws -> (Rig, FakeTrackingSource) {
        let photos = FakeTrackingSource(scope: "library", items: items)
        let rig = try Rig(items: [], sources: [photos])
        return (rig, photos)
    }

    @Test func fullPhotosScanThatFindsTooLittleRemovesNothing() async throws {
        let four = threeAssets() + [asset("d", daysOld: 4)]
        let (rig, photos) = try trackingRig(four)
        defer { rig.cleanUp() }
        await rig.engine.scanAll(full: true)
        #expect(try rig.ledger.scanState(scope: "library").changeToken == Data("t1".utf8))
        // A library that comes back with under half its photos (or none) is more likely a
        // Photos hiccup than a mass deletion.
        for found in [[asset("a", daysOld: 1)], []] {
            photos.inner.items.set(found)
            photos.token.set(Data("t2".utf8))
            await rig.engine.scanAll(full: true)
            #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 0)
            #expect(try rig.ledger.scanState(scope: "library").changeToken == Data("t1".utf8))
        }
        #expect(rig.logged.get().contains("library: full scan found 1 of 4 items, so nothing was marked removed"))
        #expect(rig.logged.get().contains("library: full scan found 0 of 4 items, so nothing was marked removed"))
        // Half or more is taken as it is.
        photos.inner.items.set(Array(four.prefix(2)))
        await rig.engine.scanAll(full: true)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 2)
        #expect(try rig.ledger.scanState(scope: "library").changeToken == Data("t2".utf8))
    }

    @Test func changesOnlyScanUpsertsAndRemoves() async throws {
        let (rig, photos) = try trackingRig(threeAssets())
        defer { rig.cleanUp() }
        await rig.engine.scanAndRun(full: false)
        #expect(photos.inner.fullScans.get() == 1)
        #expect(try rig.ledger.scanState(scope: "library").changeToken == Data("t1".utf8))
        #expect(try rig.ledger.scanState(scope: "library").lastFullScan == t0)

        // A day later: "d" is new, "b" was edited, "c" was deleted. A full scan would now
        // find nothing at all, so anything it did would show.
        rig.clock.set(t0.addingTimeInterval(86_400))
        photos.inner.items.set([])
        photos.token.set(Data("t2".utf8))
        var edited = asset("b", daysOld: 2)
        edited.fingerprint = "f-b2"
        photos.changes.set((changed: [asset("d", daysOld: 0), edited], goneIDPrefixes: ["c#"]))
        await rig.engine.scanAndRun(full: false)

        #expect(photos.inner.fullScans.get() == 1)
        #expect(photos.askedSince.get() == [Data("t1".utf8)])
        #expect(photos.inner.exported.get() == ["a#1", "b#1", "c#1", "d#1", "b#1"])
        let stats = try rig.ledger.stats(for: rig.destination.id)
        #expect(stats.removedAtSource == 1)
        #expect(stats.pending == 0)
        #expect(try rig.ledger.scopeCounts(for: rig.destination.id) == [ScopeCount(scope: "library", total: 3, verified: 3)])
        // The token taken before this scan is kept; the full scan's date is not moved.
        #expect(try rig.ledger.scanState(scope: "library").changeToken == Data("t2".utf8))
        #expect(try rig.ledger.scanState(scope: "library").lastFullScan == t0)
        #expect(rig.logged.get().contains("library: scan of changes, 2 items in 0 s"))
        #expect(await rig.status() == .caughtUp(lastCopy: t0.addingTimeInterval(86_400)))

        // A scan of changes that fails removes nothing, and the token stays where it was.
        photos.changes.set((changed: [], goneIDPrefixes: ["a#"]))
        photos.changesError.set(POSIXError(.EIO))
        await rig.engine.scanAndRun(full: false)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 1)
        #expect(try rig.ledger.scanState(scope: "library").changeToken == Data("t2".utf8))
    }

    @Test func goneAssetLeavesAssetsWhoseIdItBeginsAlone() async throws {
        // "c" is a Live Photo (photo and paired video); "c2" is another asset whose id
        // starts with "c".
        let (rig, photos) = try trackingRig([asset("c", daysOld: 1), asset("c", type: 9, daysOld: 1),
                                             asset("c2", daysOld: 2)])
        defer { rig.cleanUp() }
        await rig.engine.scanAndRun(full: false)
        #expect(try rig.ledger.stats(for: rig.destination.id).copied == 3)

        rig.clock.set(t0.addingTimeInterval(3_600))
        photos.changes.set((changed: [], goneIDPrefixes: ["c#"]))
        await rig.engine.scanAndRun(full: false)
        #expect(photos.askedSince.get().count == 1)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 2)
        #expect(try rig.ledger.scopeCounts(for: rig.destination.id) == [ScopeCount(scope: "library", total: 1, verified: 1)])
    }

    @Test func assetsWithNoFilesListedAreLeftAsTheyWere() async throws {
        let (rig, photos) = try trackingRig(threeAssets())
        defer { rig.cleanUp() }
        await rig.engine.scanAndRun(full: false)
        #expect(try rig.ledger.stats(for: rig.destination.id).copied == 3)

        // A full scan finds "b" but its resources come back empty, and doesn't find "c" at
        // all: only "c" is gone.
        photos.inner.items.set([asset("a", daysOld: 1)])
        photos.noFilesListed.set(["b"])
        await rig.engine.scanAndRun(full: true)
        #expect(photos.inner.fullScans.get() == 2)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 1)
        #expect(try rig.ledger.scopeCounts(for: rig.destination.id) == [ScopeCount(scope: "library", total: 2, verified: 2)])
        #expect(rig.logged.get().contains("library: 1 item had no files listed this time and was left as it was"))

        // The same in a scan of changes, counted once per scan.
        photos.noFilesListed.set(["a", "b"])
        photos.changes.set((changed: [], goneIDPrefixes: []))
        await rig.engine.scanAndRun(full: false)
        #expect(photos.askedSince.get().count == 1)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 1)
        #expect(rig.logged.get().contains("library: 2 items had no files listed this time and were left as they were"))
    }

    @Test func expiredTokenFallsBackToFullScan() async throws {
        let (rig, photos) = try trackingRig(threeAssets())
        defer { rig.cleanUp() }
        await rig.engine.scanAndRun(full: false)

        photos.changesError.set(ChangesUnavailable("expired"))
        photos.inner.items.set([asset("a", daysOld: 1), asset("b", daysOld: 2), asset("e", daysOld: 0)])
        photos.token.set(Data("t2".utf8))
        rig.clock.set(t0.addingTimeInterval(3_600))
        await rig.engine.scanAndRun(full: false)

        #expect(photos.askedSince.get() == [Data("t1".utf8)])
        #expect(photos.inner.fullScans.get() == 2)
        #expect(try rig.ledger.stats(for: rig.destination.id).removedAtSource == 1)
        #expect(photos.inner.exported.get().last == "e#1")
        #expect(rig.logged.get().contains(
            "library: changes since the last scan aren't available (expired), scanning in full"))
        #expect(try rig.ledger.scanState(scope: "library").changeToken == Data("t2".utf8))
        #expect(try rig.ledger.scanState(scope: "library").lastFullScan == t0.addingTimeInterval(3_600))
        #expect(await rig.status() == .caughtUp(lastCopy: t0.addingTimeInterval(3_600)))

        // A token that couldn't be had before a scan is not kept, so the scan after it is a full one.
        photos.changesError.set(nil)
        photos.token.set(nil)
        await rig.engine.scanAndRun(full: false)
        #expect(photos.askedSince.get() == [Data("t1".utf8), Data("t2".utf8)])
        #expect(try rig.ledger.scanState(scope: "library").changeToken == nil)
        await rig.engine.scanAndRun(full: false)
        #expect(photos.inner.fullScans.get() == 3)
        #expect(photos.askedSince.get().count == 2)
    }

    @Test func fullScanAtLeastWeekly() async throws {
        let (rig, photos) = try trackingRig(threeAssets())
        defer { rig.cleanUp() }
        await rig.engine.scanAndRun(full: false)
        #expect(photos.inner.fullScans.get() == 1)

        // Within the week: changes only.
        rig.clock.set(t0.addingTimeInterval(7 * 86_400 - 60))
        await rig.engine.scanAndRun(full: false)
        #expect(photos.inner.fullScans.get() == 1)
        #expect(photos.askedSince.get().count == 1)

        // A week after the last full scan: in full, whatever the token.
        rig.clock.set(t0.addingTimeInterval(7 * 86_400))
        await rig.engine.scanAndRun(full: false)
        #expect(photos.inner.fullScans.get() == 2)
        #expect(photos.askedSince.get().count == 1)
        #expect(try rig.ledger.scanState(scope: "library").lastFullScan == t0.addingTimeInterval(7 * 86_400))

        // "Check everything" scans in full.
        await rig.engine.scanAndRun(full: true)
        #expect(photos.inner.fullScans.get() == 3)

        // A clock set back before the last full scan can't be trusted: in full.
        rig.clock.set(t0)
        await rig.engine.scanAndRun(full: false)
        #expect(photos.inner.fullScans.get() == 4)
        #expect(photos.askedSince.get().count == 1)

        // Turning the source off forgets its token, so it starts again with a full scan.
        try rig.ledger.recordScan([], scope: "library", at: t0)
        #expect(try rig.ledger.scanState(scope: "library").changeToken == nil)
        await rig.engine.scanAndRun(full: false)
        #expect(photos.inner.fullScans.get() == 5)
        #expect(photos.askedSince.get().count == 1)
    }

    @Test func copyingSaysSoFarWhileAScanIsRunning() async throws {
        let drive = FakeSource(kinds: [.driveFile], scope: "drive")
        let gate = Gate()
        drive.beforeHanding.set { try await gate.wait() }
        let rig = try Rig(items: threeItems(), sources: [drive])
        defer { rig.cleanUp() }
        let copying = Locked<[ArchiveStatus]>([])
        await rig.engine.setOnPublish { _, status in
            if case .copying = status { copying.update { $0.append(status) } }
        }
        let engine = rig.engine
        let run = Task { await engine.scanAndRun(full: false) }
        #expect(await eventually { rig.source.exported.get().count == 3 })
        gate.open()
        await run.value
        #expect(copying.get().first == .copying(remaining: 3, eta: nil, soFar: true))
        #expect(copying.get().allSatisfy { if case .copying(_, _, true) = $0 { return true } else { return false } })

        // Without a scan going (copying only), no "so far".
        copying.set([])
        rig.source.items.update { $0.append(item("e", daysOld: 0)) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(copying.get() == [.copying(remaining: 1, eta: nil)])
    }
}

extension ScanningTests {
    @Test func destinationThatComesBackMidRunIsResumed() async throws {
        let drive = FakeSource(kinds: [.driveFile], scope: "drive",
                               items: [item("d", daysOld: 0, kind: .driveFile, scope: "drive")])
        let gate = Gate()
        drive.beforeHanding.set { try await gate.wait() }
        let rig = try Rig(items: threeItems(), sources: [drive])
        defer { rig.cleanUp() }
        // Away at the run's start and for two more probes, then there.
        let resolves = Locked(0)
        let root = rig.root
        let engine = Engine(ledger: rig.ledger, sources: [rig.source, drive], destinations: [rig.destination],
                            resolver: ClosureResolver {
                                resolves.update { n -> Int in n += 1; return n } <= 3 ? .failure(.away) : .success(root)
                            }, disk: rig.disk, now: { t0 },
                            log: { [logged = rig.logged] line in logged.update { $0.append(line) } })
        await engine.setReprobeInterval(0.02)
        let run = Task { await engine.scanAndRun(full: false) }

        // The slow scan is still going when the destination comes back, and copying resumes.
        #expect(await eventually { rig.source.exported.get().count == 3 })
        #expect(gate.waiting == 1)
        #expect(rig.source.exported.get() == ["a", "b", "c"])
        #expect(rig.logged.get().contains("Synology: back, carrying on"))
        #expect(resolves.get() >= 4)
        #expect(await eventually { await engine.statuses[rig.destination.id] == .checking })

        gate.open()
        await run.value
        #expect(drive.exported.get() == ["d"])
        #expect(rig.exists("SHA256SUMS"))
        #expect(await engine.statuses[rig.destination.id] == .caughtUp(lastCopy: t0))

        // Once the run has ended, it is no longer looked for.
        let after = resolves.get()
        try await Task.sleep(for: .milliseconds(80))
        #expect(resolves.get() == after)
    }

    @Test func awayDestinationIsNotProbedOnceScansEnd() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.resolver.result.set(.failure(.away))
        await rig.engine.setReprobeInterval(0.01)
        await rig.engine.scanAndRun(full: false)
        #expect(await rig.status() == .waiting(lastSeen: nil))
        #expect(!rig.logged.get().contains { $0.hasSuffix("back, carrying on") })
    }
}

/// Fixes from the pattern audit of 18 Dec 2026 (group A).
@Suite struct AuditFixTests {
    @Test func stuckNewestItemsDontBlockOlderOnes() async throws {
        let stuck = (1...5).map { item("p\($0)", daysOld: $0) }
        let old = (1...10).map { item("o\($0)", daysOld: 10 + $0) }
        let rig = try Rig(items: stuck + old)
        defer { rig.cleanUp() }
        await failWrites(rig.engine) { id in id.hasPrefix("p") ? POSIXError(.EIO) : nil }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(old.allSatisfy { rig.exists(path($0)) })
        #expect(await rig.status() == .copiedAllBut(failed: 5, lastCopy: t0))
        #expect(try rig.ledger.problems(for: "D").count == 5)
    }

    @Test func itemsWithProblemsAreTriedLast() async throws {
        let stuck = (1...5).map { item("p\($0)", daysOld: $0) }
        let rig = try Rig(items: stuck)
        defer { rig.cleanUp() }
        await failWrites(rig.engine) { id in id.hasPrefix("p") ? POSIXError(.EIO) : nil }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        // An older item arrives: it goes before the five that failed last time.
        rig.source.items.update { $0.append(item("n", daysOld: 30)) }
        rig.source.exported.set([])
        rig.clock.set(t0.addingTimeInterval(3600))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().first == "n")
        #expect(rig.exists(path(item("n", daysOld: 30))))
    }

    @Test func endlessFailuresStillNeedAttention() async throws {
        let items = (1...40).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        await failWrites(rig.engine) { _ in POSIXError(.EIO) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().count == Engine.itemFailureLimit)
        guard case .needsAttention(let text) = await rig.status() else {
            Issue.record("expected needsAttention, got \(String(describing: await rig.status()))")
            return
        }
        #expect(text.hasPrefix("Copying to Synology keeps failing: "))
        #expect(!text.contains("full"))
    }

    @Test func aGoneDestinationAtTheLimitWaits() async throws {
        let items = (1...7).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        let resolver = rig.resolver
        await failWrites(rig.engine) { id in
            if id == "i5" { resolver.result.set(.failure(.away)) }
            return POSIXError(.EIO)
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().count == 5)
        guard case .waiting = await rig.status() else {
            Issue.record("expected waiting, got \(String(describing: await rig.status()))")
            return
        }
    }

    @Test func oneTimeoutAfterRefusedFilesDoesntStopTheRun() async throws {
        let refused = (1...5).map { item("p\($0)", daysOld: $0) }
        let slow = item("t", daysOld: 6)
        let old = (1...4).map { item("o\($0)", daysOld: 10 + $0) }
        let rig = try Rig(items: refused + [slow] + old)
        defer { rig.cleanUp() }
        await failWrites(rig.engine) { id in
            id.hasPrefix("p") ? POSIXError(.EIO) : id == "t" ? timedOut() : nil
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(old.allSatisfy { rig.exists(path($0)) })
        #expect(await rig.status() == .copiedAllBut(failed: 6, lastCopy: t0))
    }

    @Test func afterTheHardLimitTheNewestAreTriedAgainFirst() async throws {
        let items = (1...40).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        await failWrites(rig.engine) { _ in POSIXError(.EIO) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.source.exported.set([])
        rig.clock.set(t0.addingTimeInterval(3600))
        await rig.engine.runOnce(full: false)
        // Not walking on to i26...i50: the same newest ones again.
        #expect(rig.source.exported.get().first == "i1")
        #expect(!rig.source.exported.get().contains("i26"))
        // And the run after that goes on past them, in case they are what fails.
        rig.source.exported.set([])
        rig.clock.set(t0.addingTimeInterval(7200))
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().first == "i26")
    }

    @Test func fullAmongOtherErrorsStillSaysFull() async throws {
        let items = (1...7).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        await failWrites(rig.engine) { id in ["i1", "i3", "i5"].contains(id) ? POSIXError(.ENOSPC) : POSIXError(.EIO) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        guard case .needsAttention(let text) = await rig.status() else {
            Issue.record("expected needsAttention, got \(String(describing: await rig.status()))")
            return
        }
        #expect(text.hasSuffix("Is it full?"))
        #expect(rig.source.exported.get().count == 5)
    }

    @Test func spotCheckStartsAFullCheckAtMostDaily() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        for hour in 1...2 {
            for i in threeItems() { try? FileManager.default.removeItem(at: rig.root.appendingPathComponent(path(i))) }
            rig.clock.set(t0.addingTimeInterval(Double(hour) * 3600))
            await rig.engine.scanAll()
            await rig.engine.runOnce(full: false)
            #expect(threeItems().allSatisfy { rig.exists(path($0)) })
        }
        #expect(rig.logged.get().filter { $0.hasSuffix("so checking every copy") }.count == 1)
    }

    @Test func aSourceThatKeepsFailingIsPausedNotListedItemByItem() async throws {
        let photos = (1...60).map { item("p\($0)", daysOld: $0) }
        let rig = try Rig(items: photos)
        defer { rig.cleanUp() }
        // Photos refuses every one with the same error, as iCloud Photos did with 1005.
        rig.source.beforeExport.set { _ in
            throw SourceReadError(NSError(domain: "CloudPhotoLibraryErrorDomain", code: 1005))
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().count == Engine.sourceFailureLimit)
        #expect(try rig.ledger.problems(for: "D").count == Engine.sourceFailureLimit)
        guard case .needsAttention(let text) = await rig.status() else {
            Issue.record("expected needsAttention, got \(String(describing: await rig.status()))")
            return
        }
        #expect(text.hasPrefix("Photos isn't handing over files just now: "))
        // The next run tries again.
        rig.source.beforeExport.set(nil)
        rig.clock.set(t0.addingTimeInterval(3600))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(photos.allSatisfy { rig.exists(path($0)) })
        #expect(await rig.status() == .caughtUp(lastCopy: t0.addingTimeInterval(3600)))
    }

    @Test func differentReadErrorsDontPauseTheSource() async throws {
        let photos = (1...40).map { item("p\($0)", daysOld: $0) }
        let rig = try Rig(items: photos)
        defer { rig.cleanUp() }
        // Each file has its own reason (gone, unreadable): those are the files, not the source.
        rig.source.beforeExport.set { item in
            if item.id != "p40" { throw SourceReadError(NSError(domain: "Test", code: Int(item.id.dropFirst())!)) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().count == 40)
        #expect(rig.exists(path(photos[39])))
    }

    @Test func missingCopiesAreFoundOnANormalRun() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        for i in threeItems() { try FileManager.default.removeItem(at: rig.root.appendingPathComponent(path(i))) }
        try? FileManager.default.removeItem(at: rig.root.appendingPathComponent("SHA256SUMS"))
        rig.clock.set(t0.addingTimeInterval(3600))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().count == 6)
        #expect(threeItems().allSatisfy { rig.exists(path($0)) })
        #expect(await rig.status() == .caughtUp(lastCopy: t0.addingTimeInterval(3600)))
    }

    @Test func theNewestMissingCopyIsFound() async throws {
        let items = (1...60).map { item("i\($0)", daysOld: $0 + 1) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        let newest = item("new", daysOld: 0)
        rig.source.items.update { $0.append(newest) }
        rig.clock.set(t0.addingTimeInterval(3600))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        // As after a NAS goes back to a snapshot taken before the last copy.
        try FileManager.default.removeItem(at: rig.root.appendingPathComponent(path(newest)))
        rig.clock.set(t0.addingTimeInterval(7200))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.exists(path(newest)))
        #expect(rig.source.exported.get().count == 62)
    }

    @Test func spotCheckSkipsWhenNothingIsMissing() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.clock.set(t0.addingTimeInterval(3600))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().count == 3)
        #expect(!rig.logged.get().contains { $0.contains("copying it again") })
    }

    @Test func spotCheckOnAGoneShareQueuesNothing() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.statFails.set(true)
        rig.clock.set(t0.addingTimeInterval(3600))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(try rig.ledger.stats(for: "D").pending == 0)
        #expect(rig.source.exported.get().count == 3)
    }

    @Test func anUnreadableCopyIsNotCaughtUp() async throws {
        let rig = try Rig(items: [item("a", daysOld: 1), item("b", daysOld: 2)])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        let url = rig.root.appendingPathComponent(path(item("b", daysOld: 2)))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
        // The next run doesn't check it again yet, and still doesn't call it caught up.
        rig.clock.set(t0.addingTimeInterval(31 * 86_400 + 3600))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
        // Readable again: the next check finds it good, and it is caught up straight away.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        rig.clock.set(t0.addingTimeInterval(31 * 86_400 + 7200))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
        #expect(try rig.ledger.problems(for: "D").isEmpty)
    }
}

/// Audit findings 4 to 6 (F6, F5, F7 in the audit's proofs).
@Suite struct UncheckedCaseTests {
    /// F5: a full check that finds missing copies but can't record them is not done, so the
    /// app keeps it due and the next run checks again.
    @Test func aFullCheckThatCantRecordMissingCopiesIsNotDone() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("f5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ledger.sqlite")
        let ledger = try Ledger(url: file)
        let root = dir.appendingPathComponent("nas")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = FakeSource(items: threeItems())
        let destination = Destination(id: "D", name: "Synology", bookmark: Data())
        let logged = Locked<[String]>([])
        func engine(fullCheck: Set<DestinationID>) -> Engine {
            Engine(ledger: ledger, sources: [source], destinations: [destination],
                   resolver: FakeResolver(.success(root)), disk: FakeDisk(100 * gb), now: { t0 },
                   fullCheck: fullCheck, log: { line in logged.update { $0.append(line) } })
        }
        let first = engine(fullCheck: [])
        await first.scanAll()
        await first.runOnce(full: false)
        for item in threeItems() { try FileManager.default.removeItem(at: root.appendingPathComponent(path(item))) }

        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        let breakIt = "CREATE TRIGGER fail_upd BEFORE UPDATE ON copies BEGIN SELECT RAISE(ABORT, 'broken'); END;"
        #expect(sqlite3_exec(db, breakIt, nil, nil, nil) == SQLITE_OK)
        let broken = engine(fullCheck: ["D"])
        await broken.scanAll()
        await broken.runOnce(full: false)
        #expect(await !broken.fullChecksDone.contains("D"))
        #expect(!logged.get().contains { $0.contains("copying it again") })
        #expect(logged.get().contains { $0.contains("couldn't record it") })

        #expect(sqlite3_exec(db, "DROP TRIGGER fail_upd;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let mended = engine(fullCheck: ["D"])
        await mended.scanAll()
        await mended.runOnce(full: false)
        #expect(await mended.fullChecksDone.contains("D"))
        for item in threeItems() { #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(path(item)).path)) }
    }

    /// F6: a library photo Photos gives no size for can only be checked by its read-back, so
    /// the run says so in the log, once. Shared Album photos never have a size: not logged.
    @Test func libraryPhotosWithNoSizeAreLogged() async throws {
        let unsized = item("u", daysOld: 1, size: 0)
        let shared = SourceItem(id: "s", kind: .sharedPhoto, scope: "photos", name: "s.jpg", group: "Trip",
                                date: t0, size: 0, fingerprint: "f")
        let rig = try Rig(items: [unsized, shared, item("v", daysOld: 2, size: 0), item("w", daysOld: 3)])
        defer { rig.cleanUp() }
        rig.source.actualSizes.set(["u": 5, "s": 6, "v": 7])
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
        let lines = rig.logged.get().filter { $0.contains("gave no file size") }
        #expect(lines == ["Photos gave no file size for 2 library items copied this run, so each was checked only by reading it back"])

        rig.clock.set(t0.addingTimeInterval(3600))
        await rig.engine.runOnce(full: false)
        #expect(rig.logged.get().filter { $0.contains("gave no file size") }.count == 1)
    }

    /// F7: an export that hands over nothing is given up on, and the run goes on to the rest.
    @Test func aStuckExportIsGivenUpOnAndTheRunGoesOn() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let release = Locked(false)
        defer { release.set(true) }
        rig.source.exportIgnoresCancellation.set(true)
        rig.source.duringExport.set { item in
            guard item.id == "a" else { return }
            while !release.get() { try? await Task.sleep(for: .milliseconds(10)) }
        }
        await rig.engine.setStallLimits(StallLimits(quiet: .milliseconds(200), perMBBeforeFirstByte: .zero,
                                                    write: .seconds(60)))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.exists(path(item("b", daysOld: 2))))
        #expect(rig.exists(path(item("c", daysOld: 3))))
        #expect(!rig.exists(path(item("a", daysOld: 1))))
        let problems = try rig.ledger.problems(for: "D")
        #expect(problems.map(\.reason) == ["Couldn't read it from Photos: Nothing came through for 1 minute."])
    }
}

/// Audit items 18 and 19: where Needs a look leads, and counts that keep up.
@Suite struct AttentionTests {
    /// Each attention text the engine gives for a source or destination it can't use leads
    /// to the place that fixes it.
    @Test func sourceAndDestinationTextsLeadToTheirFix() async throws {
        func fix(_ source: FakeSource, _ error: Error?, resolver: Result<URL, DestinationProblem>? = nil)
            async throws -> AttentionFix? {
            let rig = try Rig(items: [], sources: [source])
            defer { rig.cleanUp() }
            rig.source.scanError.set(nil)
            source.scanError.set(error)
            if let resolver { rig.resolver.result.set(resolver) }
            await rig.engine.scanAll()
            await rig.engine.runOnce(full: false)
            guard case .needsAttention(let text) = await rig.status() else { return nil }
            return DisplayRules.fix(forAttention: text, destinationNames: [rig.destination.name],
                                    scopes: [rig.source.scope, source.scope])
        }
        let photos = { FakeSource(kinds: [.photo], scope: "pics") }
        let folder = { FakeSource(kinds: [.folderFile], folderName: "Scans", scope: "folder:Scans") }
        let drive = { FakeSource(kinds: [.driveFile], scope: "drive") }
        #expect(try await fix(photos(), SourceError.accessDenied("x")) == .photosAccess)
        #expect(try await fix(photos(), SourceError.accessLimited("x")) == .photosAccess)
        #expect(try await fix(folder(), SourceError.accessDenied("x")) == .sources)
        #expect(try await fix(drive(), SourceError.accessDenied("x")) == .sources)
        #expect(try await fix(folder(), SourceError.gone("x")) == .sources)
        #expect(try await fix(drive(), SourceError.gone("x")) == .sources)
        #expect(try await fix(folder(), nil, resolver: .failure(.stale)) == .destinations)
        #expect(try await fix(folder(), nil, resolver: .failure(.accessDenied)) == .destinations)
        // A scan that failed for another reason has nothing to fix: it is tried again.
        #expect(try await fix(folder(), CocoaError(.fileReadUnknown)) == nil)
    }

    /// A copy that couldn't be read back, once its problem is dismissed, counts as good
    /// (as the next run would say): the status says so at once, rather than "Copied all
    /// but 1" pointing at an empty list until then.
    @Test func dismissingTheLastUnreadableCopyIsCaughtUp() async throws {
        let rig = try Rig(items: [item("a", daysOld: 1), item("b", daysOld: 2)])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        let url = rig.root.appendingPathComponent(path(item("b", daysOld: 2)))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
        // Nothing dismissed: nothing changes.
        await rig.engine.recountFinished()
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
        try rig.ledger.dismissProblems(try rig.ledger.problems(for: "D"), for: "D")
        await rig.engine.recountFinished()
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
        // Still unreadable at the next run's check: listed again, as any dismissed problem
        // that happens again is.
        rig.clock.set(t0.addingTimeInterval(31 * 86_400 + 3600))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
        #expect(try rig.ledger.problems(for: "D").count == 1)
    }

    /// Items a later scan found never failed: dismissing the copies that couldn't be read
    /// leaves "Copied all but N" as it was (not N of the new items), and isn't caught up.
    @Test func newItemsAreNotCountedAsFailedWhenDismissing() async throws {
        let rig = try Rig(items: [item("a", daysOld: 1), item("b", daysOld: 2)])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        let urls = ["a", "b"].map { rig.root.appendingPathComponent(path(item($0, daysOld: $0 == "a" ? 1 : 2))) }
        for url in urls { try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path) }
        defer {
            for url in urls { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .copiedAllBut(failed: 2, lastCopy: t0))
        // A scan that ended after the run (as in the app, where the run can end first) found one.
        try rig.ledger.recordScan([item("a", daysOld: 1), item("b", daysOld: 2), item("n", daysOld: 0)],
                                  scope: "photos", at: t0.addingTimeInterval(31 * 86_400))
        #expect(try rig.ledger.stats(for: "D").pending == 1)
        try rig.ledger.dismissProblems(try rig.ledger.problems(for: "D"), for: "D")
        await rig.engine.recountFinished()
        #expect(await rig.status() == .copiedAllBut(failed: 2, lastCopy: t0))
    }

    /// Of "Copied all but 2" (one copy that couldn't be read, one item that failed to copy),
    /// dismissing the failed one leaves 2; dismissing the unreadable one then leaves 1.
    @Test func dismissingLowersTheCountOnlyByUnreadableCopies() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.beforeExport.set { item in
            if item.id == "c" { throw SourceError.gone(item.id) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        rig.clock.set(t0.addingTimeInterval(31 * 86_400))
        let url = rig.root.appendingPathComponent(path(item("a", daysOld: 1)))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .copiedAllBut(failed: 2, lastCopy: t0))
        let problems = try rig.ledger.problems(for: "D")
        try rig.ledger.dismissProblems(problems.filter { $0.itemID == "c" }, for: "D")
        await rig.engine.recountFinished()
        #expect(await rig.status() == .copiedAllBut(failed: 2, lastCopy: t0))
        try rig.ledger.dismissProblems(problems.filter { $0.itemID == "a" }, for: "D")
        await rig.engine.recountFinished()
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
        // The log doesn't point at Problems once none is listed.
        #expect(!rig.logged.get().last { $0.contains("Copied all but") }!.contains("See Problems"))
    }

    /// An item that failed is still not copied when its problem is dismissed: still
    /// Copied all but 1, tried again on the next run.
    @Test func dismissingAFailedItemLeavesItNotCopied() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.beforeExport.set { item in
            if item.id == "b" { throw SourceError.gone(item.id) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
        try rig.ledger.dismissProblems(try rig.ledger.problems(for: "D"), for: "D")
        await rig.engine.recountFinished()
        #expect(await rig.status() == .copiedAllBut(failed: 1, lastCopy: t0))
    }

    /// The ring and source counts are counted again during a run, at the pace of the
    /// remaining count (each `progressInterval`), not only when a scan or the run ends.
    @Test func countsKeepUpDuringARun() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let engine = rig.engine, id = rig.destination.id, clock = rig.clock
        let verified = Locked<[String: Int]>([:])
        let expected = ["a": 0, "b": 1, "c": 2]
        rig.source.duringExport.set { item in
            // Counted off the engine, so it may land a moment after the copy starts.
            func count() async -> Int { await engine.reports[id]?.scopeCounts.reduce(0) { $0 + $1.verified } ?? -1 }
            _ = await eventually { await count() == expected[item.id] }
            let seen = await count()
            verified.update { $0[item.id] = seen }
            clock.update { $0 = $0.addingTimeInterval(31) }
        }
        await engine.scanAll()
        await engine.runOnce(full: false)
        #expect(verified.get() == expected)
    }

    /// Within `progressInterval` the counts are not redone for every file.
    @Test func countsAreNotRedoneForEveryFile() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        let engine = rig.engine, id = rig.destination.id
        let verified = Locked<[String: Int]>([:])
        rig.source.duringExport.set { item in
            let report = await engine.reports[id]
            verified.update { $0[item.id] = report?.scopeCounts.reduce(0) { $0 + $1.verified } ?? -1 }
        }
        await engine.scanAll()
        await engine.runOnce(full: false)
        #expect(verified.get() == ["a": 0, "b": 0, "c": 0])
        #expect(await engine.reports[id]?.scopeCounts.first?.verified == 3)
    }
}

/// Resolves A and B to their folders; the first time B is resolved, lowers the engine's
/// floor to 10 GB first, as Settings would during a run.
private struct FloorLoweringResolver: DestinationResolver {
    let roots: [URL]
    let engine: Locked<Engine?>
    let lowered: Locked<Bool>

    func resolve(_ d: Destination) async -> Result<URL, DestinationProblem> {
        if d.id == "B", !lowered.get() {
            lowered.set(true)
            await engine.get()?.setFloor(10 * gb)
        }
        return .success(roots[d.id == "A" ? 0 : 1])
    }
}
