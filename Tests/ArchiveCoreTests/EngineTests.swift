import Foundation
import Testing
@testable import ArchiveCore

private let gb: Int64 = 1_000_000_000
private let t0 = utc("2026-12-17T09:00:00Z")

private func item(_ id: String, daysOld: Int, size: Int64 = 10, kind: ItemKind = .photo) -> SourceItem {
    SourceItem(id: id, kind: kind, name: "\(id).jpg", group: nil,
               date: t0.addingTimeInterval(Double(-daysOld) * 86_400), size: size, fingerprint: "f-\(id)")
}

/// a is newest, c oldest.
private func threeItems() -> [SourceItem] {
    [item("b", daysOld: 2), item("c", daysOld: 3), item("a", daysOld: 1)]
}

private func path(_ item: SourceItem) -> String { Paths.relativePath(for: item, folderName: nil) }

private struct Rig {
    let root: URL
    let ledger: Ledger
    let source: FakeSource
    let resolver: FakeResolver
    let disk: FakeDisk
    let clock = Locked(t0)
    let destination = Destination(id: "D", name: "Synology", bookmark: Data())
    let engine: Engine

    init(items: [SourceItem], sources extra: [FakeSource] = [], free: Int64 = 100 * gb) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        source = FakeSource(items: items)
        resolver = FakeResolver(.success(root))
        disk = FakeDisk(free)
        engine = Engine(ledger: ledger, sources: [source] + extra, destinations: [destination],
                        resolver: resolver, disk: disk, now: { [clock] in clock.get() })
    }

    func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(relativePath).path)
    }

    func status() async -> ArchiveStatus? { await engine.statuses[destination.id] }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

@Suite struct EngineTests {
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
        rig.source.beforeExport.set { item in
            guard item.id == "b" else { return }
            resolver.result.set(.failure(.away))
            throw NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))])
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
        #expect(!rig.exists(path(threeItems()[0])))
        #expect(rig.source.released.get().contains("b"))
        guard case .copying(remaining: 1, _) = await rig.status() else {
            Issue.record("expected copying with 1 remaining, got \(String(describing: await rig.status()))")
            return
        }

        rig.source.shortWrites.set([])
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func emptyPhotoSizeIsNotChecked() async throws {
        let shared = SourceItem(id: "s", kind: .sharedPhoto, name: "s.jpg", group: "Trip",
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

    @Test func photosAccessDeniedNeedsAttention() async throws {
        let rig = try Rig(items: threeItems())
        defer { rig.cleanUp() }
        rig.source.scanError.set(SourceError.accessDenied("Photos"))
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .needsAttention("Photos access is off. Turn it on in System Settings."))
    }

    @Test func otherSourceAccessDeniedNamesTheFolder() async throws {
        let folder = FakeSource(kinds: [.folderFile], folderName: "Scans")
        folder.scanError.set(SourceError.accessDenied("Scans"))
        let rig = try Rig(items: threeItems(), sources: [folder])
        defer { rig.cleanUp() }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .needsAttention("Can't read Scans."))
        // The other source still copies.
        #expect(rig.source.exported.get() == ["a", "b", "c"])
    }

    @Test func failedScanDoesNotMarkItemsRemoved() async throws {
        let drive = FakeSource(kinds: [.driveFile], items: [item("d", daysOld: 5, kind: .driveFile)])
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

        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get() == ["a", "b", "c"])

        await rig.engine.runOnce(full: true)
        #expect(rig.source.exported.get() == ["a", "b", "c", "b"])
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
        let one = SourceItem(id: "x1", kind: .photo, name: "IMG.jpg", group: nil, date: t0, size: 10, fingerprint: "1")
        let two = SourceItem(id: "x2", kind: .photo, name: "IMG.jpg", group: nil, date: t0, size: 10, fingerprint: "2")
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
        guard case .copying(remaining: 1, _) = await rig.status() else {
            Issue.record("expected copying with 1 remaining, got \(String(describing: await rig.status()))")
            return
        }
    }

    @Test func repeatedFailuresNeedAttention() async throws {
        let items = (1...7).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        rig.source.beforeExport.set { _ in throw CocoaError(.fileWriteOutOfSpace) }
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

        rig.source.beforeExport.set(nil)
        await rig.engine.runOnce(full: false)
        #expect(await rig.status() == .caughtUp(lastCopy: t0))
    }

    @Test func aSuccessResetsTheFailureCount() async throws {
        let items = (1...8).map { item("i\($0)", daysOld: $0) }
        let rig = try Rig(items: items)
        defer { rig.cleanUp() }
        rig.source.beforeExport.set { item in
            if item.id != "i5" { throw CocoaError(.fileWriteOutOfSpace) }
        }
        await rig.engine.scanAll()
        await rig.engine.runOnce(full: false)
        #expect(rig.source.exported.get().count == 8)
        if case .needsAttention = await rig.status() { Issue.record("four failures in a row is not enough") }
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
}
