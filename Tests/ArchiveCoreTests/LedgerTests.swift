import Foundation
import Testing
@testable import ArchiveCore

@Suite struct LedgerTests {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    func item(_ id: String, kind: ItemKind = .photo, name: String? = nil, group: String? = nil,
              daysOld: Int = 0, size: Int64 = 100, fingerprint: String = "f1",
              scope: String? = nil) -> SourceItem {
        SourceItem(id: id, kind: kind, scope: scope ?? Self.scope(for: kind), name: name ?? "\(id).jpg", group: group,
                   date: t0.addingTimeInterval(Double(-daysOld) * 86_400),
                   size: size, fingerprint: fingerprint)
    }

    func result(_ path: String, size: Int64 = 100, sha: String = "abc") -> WriteResult {
        WriteResult(relativePath: path, size: size, sha256: sha, versionedPrevious: nil)
    }

    static func scope(for kind: ItemKind) -> String {
        switch kind {
        case .photo, .sharedPhoto: "photos"
        case .driveFile: "drive"
        case .folderFile: "folder:F"
        }
    }

    func memory() throws -> Ledger { try Ledger(url: URL(fileURLWithPath: ":memory:")) }

    @Test func pendingIsNewestFirst() throws {
        let ledger = try memory()
        try ledger.recordScan([item("old", daysOld: 10), item("new", daysOld: 1), item("mid", daysOld: 5)],
                              scope: "photos", at: t0)
        let ids = try ledger.pending(for: "A", limit: 10).map(\.id)
        #expect(ids == ["new", "mid", "old"])
        #expect(try ledger.pending(for: "A", limit: 2).count == 2)
    }

    @Test func copiedItemIsNotPending() throws {
        let ledger = try memory()
        let a = item("a")
        try ledger.recordScan([a], scope: "photos", at: t0)
        try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg"), at: t0)
        #expect(try ledger.pending(for: "A", limit: 10).isEmpty)
        #expect(try ledger.stats(for: "A") == LedgerStats(copied: 1, pending: 0, pendingBytes: 0, removedAtSource: 0))
    }

    @Test func changedFingerprintIsPendingAgain() throws {
        let ledger = try memory()
        let a = item("a")
        try ledger.recordScan([a], scope: "photos", at: t0)
        try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg"), at: t0)
        try ledger.recordScan([item("a", size: 250, fingerprint: "f2")], scope: "photos", at: t0)
        let pending = try ledger.pending(for: "A", limit: 10)
        #expect(pending.map(\.id) == ["a"])
        #expect(try ledger.stats(for: "A").pendingBytes == 250)
    }

    @Test func missingFromScanIsRemovedNotDeleted() throws {
        let ledger = try memory()
        let a = item("a"), b = item("b")
        try ledger.recordScan([a, b], scope: "photos", at: t0)
        try ledger.assignPath("Photos/a.jpg", to: "a", kind: .photo)
        try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg"), at: t0)
        try ledger.recordScan([b], scope: "photos", at: t0.addingTimeInterval(60))
        let stats = try ledger.stats(for: "A")
        #expect(stats.removedAtSource == 1)
        #expect(stats.copied == 1)
        #expect(try ledger.assignedPath(for: "a", kind: .photo) == "Photos/a.jpg")
        // An item that reappears is no longer removed.
        try ledger.recordScan([a, b], scope: "photos", at: t0.addingTimeInterval(120))
        #expect(try ledger.stats(for: "A").removedAtSource == 0)
    }

    @Test func scanOfPhotosDoesNotTouchDriveItems() throws {
        let ledger = try memory()
        let d = item("d", kind: .driveFile, name: "d.pdf")
        try ledger.recordScan([d], scope: "drive", at: t0)
        try ledger.recordScan([item("p")], scope: "photos", at: t0.addingTimeInterval(60))
        let stats = try ledger.stats(for: "A")
        #expect(stats.removedAtSource == 0)
        #expect(stats.pending == 2)
    }

    @Test func pathIsStableAcrossScans() throws {
        let ledger = try memory()
        #expect(try ledger.assignedPath(for: "a", kind: .photo) == nil)
        try ledger.assignPath("Photos/2023/11/a.jpg", to: "a", kind: .photo)
        try ledger.recordScan([item("a")], scope: "photos", at: t0)
        try ledger.recordScan([item("a", fingerprint: "f2")], scope: "photos", at: t0)
        #expect(try ledger.assignedPath(for: "a", kind: .photo) == "Photos/2023/11/a.jpg")
        #expect(try ledger.assignedPath(for: "a", kind: .driveFile) == nil)
        try ledger.assignPath("Photos/2023/11/b.jpg", to: "b", kind: .photo)
        try ledger.assignPath("Photos/2023/10/c.jpg", to: "c", kind: .photo)
        try ledger.assignPath("Photos/2023/11/sub/d.jpg", to: "d", kind: .photo)
        #expect(try ledger.takenPaths(inDirectory: "Photos/2023/11")
                == ["Photos/2023/11/a.jpg", "Photos/2023/11/b.jpg"])
    }

    @Test func takenPathsHandlesDecomposedAccentsAndEmoji() throws {
        let ledger = try memory()
        let nfd = "Folders/Cafe\u{301} \u{1F600}"
        try ledger.assignPath("\(nfd)/a.jpg", to: "a", kind: .folderFile)
        try ledger.assignPath("\(nfd)/sub/b.jpg", to: "b", kind: .folderFile)
        #expect(try ledger.takenPaths(inDirectory: nfd) == ["\(nfd)/a.jpg"])
    }

    @Test func assignedPathNeverChanges() throws {
        let ledger = try memory()
        try ledger.assignPath("Photos/a.jpg", to: "a", kind: .photo)
        try ledger.assignPath("Photos/other.jpg", to: "a", kind: .photo)
        #expect(try ledger.assignedPath(for: "a", kind: .photo) == "Photos/a.jpg")
    }

    @Test func pathHeldByAnotherItemThrows() throws {
        let ledger = try memory()
        try ledger.assignPath("Photos/a.jpg", to: "a", kind: .photo)
        #expect(throws: LedgerError.self) { try ledger.assignPath("Photos/a.jpg", to: "b", kind: .photo) }
        #expect(throws: LedgerError.self) { try ledger.assignPath("photos/A.JPG", to: "b", kind: .photo) }
        #expect(try ledger.assignedPath(for: "b", kind: .photo) == nil)
    }

    @Test func twoDestinationsTrackedApart() throws {
        let ledger = try memory()
        let a = item("a")
        try ledger.recordScan([a], scope: "photos", at: t0)
        try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg"), at: t0)
        #expect(try ledger.pending(for: "A", limit: 10).isEmpty)
        #expect(try ledger.pending(for: "B", limit: 10).map(\.id) == ["a"])
        #expect(try ledger.stats(for: "B").copied == 0)
    }

    @Test func auditOldestFirst() throws {
        let ledger = try memory()
        let items = [item("a"), item("b"), item("c")]
        try ledger.recordScan(items, scope: "photos", at: t0)
        for i in items {
            try ledger.markCopied(i, to: "A", result: result("Photos/\(i.id).jpg", sha: "sha-\(i.id)"), at: t0)
        }
        try ledger.markAudited(relativePath: "Photos/a.jpg", for: "A", ok: true, at: t0.addingTimeInterval(100))
        try ledger.markAudited(relativePath: "Photos/b.jpg", for: "A", ok: true, at: t0.addingTimeInterval(50))
        let order = try ledger.auditCandidates(for: "A", limit: 10)
        #expect(order.map(\.relativePath) == ["Photos/c.jpg", "Photos/b.jpg", "Photos/a.jpg"])
        #expect(order.first?.sha256 == "sha-c")
        #expect(try ledger.auditCandidates(for: "A", limit: 1).count == 1)
    }

    @Test func failedAuditMakesItemPendingAgain() throws {
        let ledger = try memory()
        let a = item("a")
        try ledger.recordScan([a], scope: "photos", at: t0)
        try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg"), at: t0)
        try ledger.markCopied(a, to: "B", result: result("Photos/a.jpg"), at: t0)
        try ledger.markAudited(relativePath: "Photos/a.jpg", for: "A", ok: false, at: t0)
        #expect(try ledger.pending(for: "A", limit: 10).map(\.id) == ["a"])
        #expect(try ledger.auditCandidates(for: "A", limit: 10).isEmpty)
        #expect(try ledger.pending(for: "B", limit: 10).isEmpty)
        try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg"), at: t0)
        #expect(try ledger.pending(for: "A", limit: 10).isEmpty)
    }

    @Test func survivesReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ledger.sqlite")
        let before: LedgerStats
        do {
            let ledger = try Ledger(url: url)
            let a = item("a"), b = item("b", size: 40)
            try ledger.recordScan([a, b], scope: "photos", at: t0)
            try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg"), at: t0)
            try ledger.assignPath("Photos/a.jpg", to: "a", kind: .photo)
            before = try ledger.stats(for: "A")
        }
        let reopened = try Ledger(url: url)
        #expect(try reopened.stats(for: "A") == before)
        #expect(before.copied == 1 && before.pending == 1 && before.pendingBytes == 40)
        #expect(try reopened.assignedPath(for: "a", kind: .photo) == "Photos/a.jpg")
    }

    @Test func lastCopyIsLatestCopiedAt() throws {
        let ledger = try memory()
        #expect(try ledger.lastCopy(for: "A") == nil)
        try ledger.recordScan([item("a"), item("b")], scope: "photos", at: t0)
        try ledger.markCopied(item("a"), to: "A", result: result("Photos/a.jpg"), at: t0.addingTimeInterval(60))
        try ledger.markCopied(item("b"), to: "A", result: result("Photos/b.jpg"), at: t0.addingTimeInterval(30))
        try ledger.markCopied(item("b"), to: "B", result: result("Photos/b.jpg"), at: t0.addingTimeInterval(90))
        #expect(try ledger.lastCopy(for: "A") == t0.addingTimeInterval(60))
        #expect(try ledger.lastCopy(for: "B") == t0.addingTimeInterval(90))
        #expect(try ledger.lastCopy(for: "C") == nil)
    }

    @Test func twoFolderSourcesDoNotRemoveEachOther() throws {
        let ledger = try memory()
        let a1 = item("a1", kind: .folderFile, scope: "folder:A")
        let a2 = item("a2", kind: .folderFile, scope: "folder:A")
        let b1 = item("b1", kind: .folderFile, scope: "folder:B")
        try ledger.recordScan([a1, a2], scope: "folder:A", at: t0)
        try ledger.recordScan([b1], scope: "folder:B", at: t0.addingTimeInterval(60))
        #expect(try ledger.stats(for: "X").removedAtSource == 0)
        #expect(try ledger.pending(for: "X", limit: 10).count == 3)

        try ledger.recordScan([a1], scope: "folder:A", at: t0.addingTimeInterval(120))
        #expect(try ledger.stats(for: "X").removedAtSource == 1)
        #expect(Set(try ledger.pending(for: "X", limit: 10).map(\.id)) == ["a1", "b1"])
        #expect(try ledger.pending(for: "X", limit: 10).first { $0.id == "b1" }?.scope == "folder:B")
    }
}
