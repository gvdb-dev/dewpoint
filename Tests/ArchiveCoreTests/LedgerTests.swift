import Foundation
import SQLite3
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

    /// `freePath` looks up one name instead of reading the folder: it must give the same
    /// path the folder check gave, for every kind of name.
    @Test func freePathMatchesTheFolderCheck() throws {
        let ledger = try memory()
        let taken = ["Photos/2023/11/IMG_0001.HEIC", "Photos/2023/11/img_0002.heic", "Photos/2023/11/IMG_0002 (2).HEIC",
                     "Photos/2023/11/sub/IMG_0003.HEIC", "Photos/2023/10/IMG_0004.HEIC",
                     "Drive/Caf\u{E9}/r\u{E9}sum\u{E9}.pdf", "Drive/Caf\u{E9}/\u{C9}T\u{C9}.txt",
                     "Drive/Cafe\u{301}/notes.txt", "Drive/\u{1F600}/a.txt", "top.txt"]
        for (index, path) in taken.enumerated() {
            try ledger.assignPath(path, to: "t\(index)", kind: .driveFile)
        }
        let wanted = ["Photos/2023/11/IMG_0001.HEIC", "Photos/2023/11/img_0001.heic", "Photos/2023/11/IMG_0002.HEIC",
                      "Photos/2023/11/IMG_0003.HEIC", "Photos/2023/11/IMG_0004.HEIC", "Photos/2023/11/new.jpg",
                      "Photos/2023/11/sub/img_0003.HEIC", "Photos/2023/10/IMG_0004.heic",
                      "Drive/Caf\u{E9}/r\u{E9}sum\u{E9}.pdf", "Drive/Caf\u{E9}/RE\u{301}SUME\u{301}.PDF",
                      "Drive/Caf\u{E9}/\u{E9}t\u{E9}.txt", "Drive/Caf\u{E9}/notes.txt", "Drive/Cafe\u{301}/NOTES.txt",
                      "Drive/Cafe\u{301}/notes.txt", "Drive/\u{1F600}/A.TXT", "Drive/\u{1F600}/b.txt",
                      "TOP.txt", "other.txt", String(repeating: "x", count: 252) + ".txt"]
        for path in wanted {
            let directory = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
            let before = Paths.deduplicated(path, taken: try ledger.takenPaths(inDirectory: directory))
            #expect(try ledger.freePath(path) == before, "\(path)")
        }
        #expect(try ledger.freePath("Photos/2023/11/IMG_0002.HEIC") == "Photos/2023/11/IMG_0002 (3).HEIC")
        #expect(try ledger.freePath("Drive/Caf\u{E9}/\u{E9}t\u{E9}.txt") == "Drive/Caf\u{E9}/\u{E9}t\u{E9} (2).txt")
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

    // MARK: Nothing missed

    @Test func problemCountsBySource() throws {
        let ledger = try memory()
        let a = item("a"), b = item("b"), d = item("d", kind: .driveFile)
        try ledger.recordScan([a, b], scope: "photos", at: t0)
        try ledger.recordScan([d], scope: "drive", at: t0)
        try ledger.recordProblem(a, for: "A", reason: "x", at: t0)
        try ledger.recordProblem(b, for: "A", reason: "x", at: t0)
        try ledger.recordProblem(d, for: "A", reason: "x", at: t0)
        try ledger.recordProblem(d, for: "B", reason: "x", at: t0)
        #expect(try ledger.problemCountsByScope(for: "A") == ["photos": 2, "drive": 1])
        #expect(try ledger.problemCountsByScope(for: "B") == ["drive": 1])
        #expect(try ledger.problemCountsByScope(for: "C").isEmpty)
    }

    @Test func problemsAreRecordedAndClearedOnSuccess() throws {
        let ledger = try memory()
        let a = item("a"), b = item("b"), gone = item("gone")
        try ledger.recordScan([a, b, gone], scope: "photos", at: t0)
        try ledger.recordProblem(a, for: "A", reason: "Gone from the source before it could be copied.", at: t0)
        try ledger.recordProblem(b, for: "A", reason: "first", at: t0)
        try ledger.recordProblem(b, for: "A", reason: "second", at: t0.addingTimeInterval(60))
        try ledger.recordProblem(gone, for: "A", reason: "nope", at: t0)
        #expect(try ledger.problems(for: "B").isEmpty)
        // A problem is not a copy: still pending, not counted, not in the sums, not the last copy.
        #expect(try ledger.pending(for: "A", limit: 10).count == 3)
        #expect(try ledger.stats(for: "A").copied == 0)
        #expect(try ledger.checksums(for: "A").isEmpty)
        #expect(try ledger.lastCopy(for: "A") == nil)
        #expect(try ledger.auditCandidates(for: "A", limit: 10).isEmpty)

        // An item gone from the source keeps its problem: it never got copied.
        try ledger.recordScan([a, b], scope: "photos", at: t0.addingTimeInterval(1))
        #expect(try ledger.problems(for: "A") == [
            ItemProblem(name: "b.jpg", scope: "photos", reason: "second", when: t0.addingTimeInterval(60),
                        itemID: "b", kind: .photo, attention: .none),
            ItemProblem(name: "a.jpg", scope: "photos", reason: "Gone from the source before it could be copied.",
                        when: t0, itemID: "a", kind: .photo, attention: .none),
            ItemProblem(name: "gone.jpg", scope: "photos", reason: "nope", when: t0, itemID: "gone", kind: .photo,
                        inSource: false, attention: .gone),
        ])
        #expect(try ledger.problemCount(for: "A") == 3)

        // Until the user dismisses it.
        let seen = try #require(try ledger.problems(for: "A").first { $0.name == "gone.jpg" })
        try ledger.dismissProblem(seen, for: "A")
        #expect(try ledger.problems(for: "A").map(\.name) == ["b.jpg", "a.jpg"])
        #expect(try ledger.problemCount(for: "B") == 0)

        try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg"), at: t0.addingTimeInterval(120))
        #expect(try ledger.problems(for: "A").map(\.name) == ["b.jpg"])
        #expect(try ledger.problemCount(for: "A") == 1)

        // Many at once.
        try ledger.recordProblem(a, for: "A", reason: "again", at: t0.addingTimeInterval(180))
        try ledger.dismissProblems(try ledger.problems(for: "A"), for: "A")
        #expect(try ledger.problems(for: "A").isEmpty)
        #expect(try ledger.pending(for: "A", limit: 10).map(\.id) == ["b"])
        #expect(try ledger.lastCopy(for: "A") == t0.addingTimeInterval(120))

        // A failed copy of a newer version keeps the older copy as it was.
        try ledger.recordScan([item("a", fingerprint: "f2"), b], scope: "photos", at: t0.addingTimeInterval(130))
        try ledger.recordProblem(item("a", fingerprint: "f2"), for: "A", reason: "changed", at: t0.addingTimeInterval(140))
        #expect(try ledger.checksums(for: "A").map(\.relativePath) == ["Photos/a.jpg"])
        #expect(try ledger.auditCandidates(for: "A", limit: 10).map(\.relativePath) == ["Photos/a.jpg"])
    }

    @Test func auditProblemsAreListedUntilTheFileChecksOut() throws {
        let ledger = try memory()
        let a = item("a"), b = item("b")
        try ledger.recordScan([a, b], scope: "photos", at: t0)
        try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg"), at: t0)
        try ledger.markCopied(b, to: "A", result: result("Photos/b.jpg"), at: t0)

        // Unreadable: listed, not re-queued, not marked checked, so still due.
        try ledger.markUnreadable(relativePath: "Photos/a.jpg", for: "A", reason: "Couldn't be read to check it.", at: t0)
        #expect(try ledger.problems(for: "A").map(\.reason) == ["Couldn't be read to check it."])
        #expect(try ledger.pending(for: "A", limit: 10).isEmpty)
        #expect(try ledger.auditDueCount(for: "A", before: t0.addingTimeInterval(1)) == 2)

        // Bad: listed and re-queued.
        try ledger.markAudited(relativePath: "Photos/b.jpg", for: "A", ok: false, reason: "Missing.", at: t0)
        #expect(Set(try ledger.problems(for: "A").map(\.reason)) == ["Couldn't be read to check it.", "Missing."])
        #expect(try ledger.pending(for: "A", limit: 10).map(\.id) == ["b"])

        // Even once its item is gone from the source, a bad archived copy stays listed.
        try ledger.recordScan([a], scope: "photos", at: t0.addingTimeInterval(1))
        #expect(Set(try ledger.problems(for: "A").map(\.name)) == ["a.jpg", "b.jpg"])

        try ledger.markAudited(relativePath: "Photos/a.jpg", for: "A", ok: true, at: t0.addingTimeInterval(2))
        #expect(try ledger.problems(for: "A").map(\.name) == ["b.jpg"])
    }

    @Test func goodAuditKeepsACopyProblem() throws {
        let ledger = try memory()
        let a = item("a")
        try ledger.recordScan([a], scope: "photos", at: t0)
        try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg"), at: t0)
        let newer = item("a", fingerprint: "f2")
        try ledger.recordScan([newer], scope: "photos", at: t0.addingTimeInterval(1))
        try ledger.recordProblem(newer, for: "A", reason: "Timed out while copying.", at: t0.addingTimeInterval(2))
        // The older copy checks out; the newer version still is not copied.
        try ledger.markAudited(relativePath: "Photos/a.jpg", for: "A", ok: true, at: t0.addingTimeInterval(3))
        #expect(try ledger.problems(for: "A").map(\.reason) == ["Timed out while copying."])
    }

    @Test func scopeCountsCountWhatTheLastScanSaw() throws {
        let ledger = try memory()
        let photos = [item("p1"), item("p2"), item("p3"), item("p4")]
        let drive = [item("d1", kind: .driveFile, name: "d1.pdf"), item("d2", kind: .driveFile, name: "d2.pdf")]
        try ledger.recordScan(photos, scope: "photos", at: t0)
        try ledger.recordScan(drive, scope: "drive", at: t0)
        for p in photos { try ledger.markCopied(p, to: "A", result: result("Photos/\(p.id).jpg"), at: t0) }
        try ledger.markCopied(drive[0], to: "A", result: result("Drive/d1.pdf"), at: t0)
        try ledger.recordProblem(drive[1], for: "A", reason: "x", at: t0)
        // p4 is gone from the source; p3 changed and is not copied again yet; p2 failed its check.
        try ledger.recordScan([photos[0], photos[1], item("p3", fingerprint: "f2")], scope: "photos", at: t0.addingTimeInterval(1))
        try ledger.markAudited(relativePath: "Photos/p2.jpg", for: "A", ok: false, at: t0)

        #expect(try ledger.scopeCounts(for: "A") == [
            ScopeCount(scope: "drive", total: 2, verified: 1),
            ScopeCount(scope: "photos", total: 3, verified: 1),
        ])
        // A copy the audit could not read is not counted until it reads fine again.
        try ledger.markUnreadable(relativePath: "Drive/d1.pdf", for: "A", reason: "x", at: t0)
        #expect(try ledger.scopeCounts(for: "A").first == ScopeCount(scope: "drive", total: 2, verified: 0))
        try ledger.markAudited(relativePath: "Drive/d1.pdf", for: "A", ok: true, at: t0)
        #expect(try ledger.scopeCounts(for: "A").first == ScopeCount(scope: "drive", total: 2, verified: 1))
        #expect(try ledger.scopeCounts(for: "B") == [
            ScopeCount(scope: "drive", total: 2, verified: 0),
            ScopeCount(scope: "photos", total: 3, verified: 0),
        ])
    }

    @Test func scopeCountSummaryGroupsDigits() {
        #expect(ScopeCount(scope: "photos", total: 12_345, verified: 12_345).summary
                == "12,345 of 12,345 copied and verified")
        #expect(ScopeCount(scope: "drive", total: 1_234_567, verified: 999).summary
                == "999 of 1,234,567 copied and verified")
        #expect(ScopeCount(scope: "drive", total: 0, verified: 0).summary == "0 of 0 copied and verified")
    }

    @Test func auditIsDue30DaysAfterTheLastCheckOrTheCopy() throws {
        let ledger = try memory()
        let items = [item("never"), item("recent"), item("old"), item("fresh")]
        try ledger.recordScan(items, scope: "photos", at: t0)
        let day: TimeInterval = 86_400
        let now = t0.addingTimeInterval(100 * day)
        for i in items.prefix(3) {
            try ledger.markCopied(i, to: "A", result: result("Photos/\(i.id).jpg", sha: "sha-\(i.id)"), at: t0)
        }
        // Read back when it was written, a day ago: not due until 30 days after that.
        try ledger.markCopied(items[3], to: "A", result: result("Photos/fresh.jpg"), at: now.addingTimeInterval(-day))
        try ledger.markAudited(relativePath: "Photos/recent.jpg", for: "A", ok: true, at: now.addingTimeInterval(-29 * day))
        try ledger.markAudited(relativePath: "Photos/old.jpg", for: "A", ok: true, at: now.addingTimeInterval(-31 * day))
        let cutoff = now.addingTimeInterval(-Auditor.recheckInterval)
        let due = try ledger.auditDue(for: "A", before: cutoff, limit: 10)
        #expect(due.map(\.relativePath) == ["Photos/never.jpg", "Photos/old.jpg"])
        #expect(due.first?.sha256 == "sha-never")
        #expect(try ledger.auditDueCount(for: "A", before: cutoff) == 2)
        #expect(try ledger.auditDueCount(for: "B", before: cutoff) == 0)
        // A copy that failed its check is copied again, not checked again.
        try ledger.markAudited(relativePath: "Photos/never.jpg", for: "A", ok: false, at: now)
        #expect(try ledger.auditDueCount(for: "A", before: cutoff) == 1)
    }

    @Test func unreadableCopiesAreCheckedAfterTheOthers() throws {
        let ledger = try memory()
        let items = [item("a"), item("b"), item("c")]
        try ledger.recordScan(items, scope: "photos", at: t0)
        for i in items { try ledger.markCopied(i, to: "A", result: result("Photos/\(i.id).jpg"), at: t0) }
        let now = t0.addingTimeInterval(40 * 86_400)
        try ledger.markUnreadable(relativePath: "Photos/a.jpg", for: "A", reason: "x", at: now)
        let cutoff = now.addingTimeInterval(-Auditor.recheckInterval)
        // Still due, but behind the files not yet tried.
        #expect(try ledger.auditDue(for: "A", before: cutoff, limit: 10).map(\.relativePath)
                == ["Photos/b.jpg", "Photos/c.jpg", "Photos/a.jpg"])
        #expect(try ledger.auditDue(for: "A", before: cutoff, limit: 1).map(\.relativePath) == ["Photos/b.jpg"])
    }

    @Test func appFilesAreRemembered() throws {
        let ledger = try memory()
        #expect(try ledger.appFile(for: "A", path: "SHA256SUMS") == nil)
        try ledger.recordAppFile(for: "A", path: "SHA256SUMS", sha256: "one", size: 3)
        try ledger.recordAppFile(for: "A", path: "SHA256SUMS", sha256: "two", size: 5)
        #expect(try ledger.appFile(for: "A", path: "SHA256SUMS")?.sha256 == "two")
        #expect(try ledger.appFile(for: "A", path: "SHA256SUMS")?.size == 5)
        #expect(try ledger.appFile(for: "B", path: "SHA256SUMS") == nil)
    }

    @Test func checksumsAreEveryStoredHashByPath() throws {
        let ledger = try memory()
        let items = [item("b"), item("a"), item("c"), item("d")]
        try ledger.recordScan(items, scope: "photos", at: t0)
        try ledger.markCopied(items[0], to: "A", result: result("Photos/b.jpg", sha: "sha-b"), at: t0)
        try ledger.markCopied(items[1], to: "A", result: result("Drive/a.jpg", sha: "sha-a"), at: t0)
        try ledger.markCopied(items[2], to: "A", result: result("Photos/c.jpg", sha: "sha-c"), at: t0)
        try ledger.markCopied(items[2], to: "B", result: result("Photos/c.jpg", sha: "sha-c"), at: t0)
        try ledger.recordProblem(items[3], for: "A", reason: "x", at: t0)
        // Gone from the source: still in the archive, so still listed.
        try ledger.recordScan([items[1], items[2], items[3]], scope: "photos", at: t0.addingTimeInterval(1))
        let sums = try ledger.checksums(for: "A")
        #expect(sums.map(\.relativePath) == ["Drive/a.jpg", "Photos/b.jpg", "Photos/c.jpg"])
        #expect(sums.map(\.sha256) == ["sha-a", "sha-b", "sha-c"])
    }

    /// What `SHA256SUMS` is made from (each copy's hash and path at a destination) is
    /// counted on every change, so the file is only built again when it could differ. Also
    /// a change made by other code, such as an older DewPoint, through its own connection.
    @Test func checksumInputsCountEveryChangeOfAHashOrPath() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ledger.sqlite")
        let ledger = try Ledger(url: url)
        let a = item("a"), b = item("b")
        try ledger.recordScan([a, b], scope: "photos", at: t0)
        var last = try ledger.checksumInputs(for: "A")
        func changed() throws -> Bool {
            let now = try ledger.checksumInputs(for: "A")
            defer { last = now }
            return now != last
        }
        // A failure with no copy, and what only concerns the check of a copy: no change.
        try ledger.recordProblem(a, for: "A", reason: "x", at: t0)
        #expect(try !changed())
        try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg", sha: "s1"), at: t0)
        #expect(try changed())
        try ledger.recordProblem(a, for: "A", reason: "y", at: t0)
        try ledger.markAudited(relativePath: "Photos/a.jpg", for: "A", ok: false, at: t0)
        try ledger.markUnreadable(relativePath: "Photos/a.jpg", for: "A", reason: "z", at: t0)
        try ledger.markAudited(relativePath: "Photos/a.jpg", for: "A", ok: true, at: t0)
        #expect(try !changed())
        // Copied again at the same moment: a new hash, or a new path, is a change.
        try ledger.markCopied(a, to: "A", result: result("Photos/a.jpg", sha: "s2"), at: t0)
        #expect(try changed())
        try ledger.markCopied(a, to: "A", result: result("Photos/a (2).jpg", sha: "s2"), at: t0)
        #expect(try changed())
        // Another destination's copies are not this one's.
        try ledger.markCopied(b, to: "B", result: result("Photos/b.jpg", sha: "s3"), at: t0)
        #expect(try !changed())
        // Written through another connection.
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw POSIXError(.EIO) }
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "UPDATE copies SET sha256 = 's4' WHERE destination = 'A'", nil, nil, nil) == SQLITE_OK)
        #expect(try changed())
        #expect(sqlite3_exec(db, "DELETE FROM copies WHERE destination = 'A'", nil, nil, nil) == SQLITE_OK)
        #expect(try changed())
        // Remembered with the file, and across a reopen.
        #expect(try ledger.checksumsWritten(for: "A") == nil)
        try ledger.recordChecksumsWritten(for: "A", inputs: last)
        let reopened = try Ledger(url: url)
        #expect(try reopened.checksumsWritten(for: "A") == last)
        #expect(try reopened.checksumInputs(for: "A") == last)
        #expect(try reopened.checksumsWritten(for: "B") == nil)
    }

    @Test func copiedPathsOfManyItemsAtOnce() throws {
        let ledger = try memory()
        let items = ["a", "b", "c", "d"].map { item($0) } + [item("a", kind: .sharedPhoto)]
        try ledger.recordScan(items, scope: "photos", at: t0)
        try ledger.markCopied(items[0], to: "A", result: result("Photos/a.jpg"), at: t0)
        try ledger.markCopied(items[1], to: "A", result: result("Photos/b.jpg"), at: t0)
        try ledger.markCopied(items[2], to: "B", result: result("Photos/c.jpg"), at: t0)
        try ledger.markCopied(items[4], to: "A", result: result("Shared Albums/a.jpg"), at: t0)
        try ledger.recordProblem(items[3], for: "A", reason: "x", at: t0)
        let ids = ["a", "b", "c", "d", "missing", "a"]
        let paths = try ledger.copiedPaths(for: ids, kind: .photo, destination: "A")
        #expect(paths == ["a": "Photos/a.jpg", "b": "Photos/b.jpg"])
        // The same answer as asking one at a time.
        for id in ids {
            #expect(paths[id] == (try ledger.copiedPath(for: id, kind: .photo, destination: "A")))
        }
        #expect(try ledger.copiedPaths(for: [], kind: .photo, destination: "A").isEmpty)
    }

    @Test func upgradesAVersionZeroLedger() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ledger.sqlite")

        // The schema as first written, with no user_version set.
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        let old = """
            CREATE TABLE items(
                id TEXT NOT NULL, kind TEXT NOT NULL, scope TEXT NOT NULL, name TEXT NOT NULL, grp TEXT,
                date REAL NOT NULL, size INTEGER NOT NULL, fingerprint TEXT NOT NULL,
                last_seen REAL NOT NULL, removed_at REAL,
                PRIMARY KEY(id, kind));
            CREATE TABLE copies(
                item_id TEXT NOT NULL, kind TEXT NOT NULL, destination TEXT NOT NULL,
                fingerprint TEXT, path TEXT NOT NULL, sha256 TEXT NOT NULL,
                copied_at REAL NOT NULL, audited_at REAL, audit_ok INTEGER,
                PRIMARY KEY(item_id, kind, destination));
            CREATE TABLE paths(
                item_id TEXT NOT NULL, kind TEXT NOT NULL, path TEXT NOT NULL,
                PRIMARY KEY(item_id, kind));
            INSERT INTO items VALUES('a', 'photo', 'photos', 'a.jpg', NULL, 1700000000, 100, 'f1', 1700000000, NULL);
            INSERT INTO items VALUES('b', 'photo', 'photos', 'b.jpg', NULL, 1700000000, 100, 'f1', 1700000000, NULL);
            INSERT INTO copies VALUES('a', 'photo', 'A', 'f1', 'Photos/a.jpg', 'sha-a', 1700000000, NULL, NULL);
            INSERT INTO paths VALUES('a', 'photo', 'Photos/a.jpg');
            """
        #expect(sqlite3_exec(db, old, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        do {
            let ledger = try Ledger(url: url)
            #expect(try ledger.stats(for: "A").copied == 1)
            #expect(try ledger.checksums(for: "A").map(\.sha256) == ["sha-a"])
            try ledger.recordProblem(item("b"), for: "A", reason: "x", at: t0)
            #expect(try ledger.problems(for: "A").map(\.name) == ["b.jpg"])
        }
        #expect(try userVersion(of: url) == Ledger.schemaVersion)
        // Opening an up-to-date ledger again changes nothing.
        let reopened = try Ledger(url: url)
        #expect(try reopened.problems(for: "A").map(\.name) == ["b.jpg"])
        #expect(try userVersion(of: url) == Ledger.schemaVersion)
    }

    @Test func refusesALedgerFromANewerVersion() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ledger.sqlite")
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "CREATE TABLE future(x); PRAGMA user_version = 99;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let before = try Data(contentsOf: url)

        #expect(throws: LedgerError.newerVersion) { _ = try Ledger(url: url) }
        #expect(LedgerError.newerVersion.localizedDescription
                == "This ledger was made by a newer DewPoint. Update DewPoint.")
        // Nothing migrated down or written.
        #expect(try userVersion(of: url) == 99)
        #expect(try Data(contentsOf: url) == before)
        #expect(!FileManager.default.fileExists(atPath: url.path + "-wal"))
    }

    @Test func newerLedgersWALIsLeftInPlace() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let copy = dir.appendingPathComponent("copy", isDirectory: true)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ledger.sqlite")
        // A newer DewPoint's ledger with changes still in its WAL, as after a crash: copied
        // while its writer is open, so nothing has been checkpointed.
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, """
            PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0;
            CREATE TABLE future(x); INSERT INTO future VALUES(1); PRAGMA user_version = 99;
            """, nil, nil, nil) == SQLITE_OK)
        for suffix in ["", "-wal", "-shm"] {
            try FileManager.default.copyItem(atPath: url.path + suffix,
                                             toPath: copy.appendingPathComponent("ledger.sqlite").path + suffix)
        }
        sqlite3_close(db)
        let target = copy.appendingPathComponent("ledger.sqlite")
        let before = try Data(contentsOf: target)
        let wal = try Data(contentsOf: URL(fileURLWithPath: target.path + "-wal"))
        #expect(!wal.isEmpty)

        #expect(throws: LedgerError.newerVersion) { _ = try Ledger(url: target) }
        #expect(try Data(contentsOf: target) == before)
        #expect(try Data(contentsOf: URL(fileURLWithPath: target.path + "-wal")) == wal)
    }

    @Test func upgradesAVersionTwoLedger() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ledger.sqlite")
        do {
            let ledger = try Ledger(url: url)
            try ledger.recordScan([item("a")], scope: "photos", at: t0)
        }
        // As the last release left it: version 2, no state table.
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "DROP TABLE state; PRAGMA user_version = 2;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        #expect(try userVersion(of: url) == 2)

        let ledger = try Ledger(url: url)
        #expect(try userVersion(of: url) == Ledger.schemaVersion)
        #expect(Ledger.schemaVersion == 3)
        #expect(try ledger.pending(for: "A", limit: 10).map(\.id) == ["a"])
        #expect(try ledger.scanState(scope: "photos").changeToken == nil)
        try ledger.recordScanState(scope: "photos", changeToken: Data([0, 1, 2]), fullScanStarted: t0)
        #expect(try ledger.scanState(scope: "photos").changeToken == Data([0, 1, 2]))
        #expect(try ledger.scanState(scope: "photos").lastFullScan == t0)
    }

    @Test func chunksOnlyAddAndFinishRemovesWhatWasNotSeen() throws {
        let ledger = try memory()
        try ledger.recordScan([item("a"), item("b"), item("c"), item("d", kind: .driveFile)], scope: "photos", at: t0)
        // A new scan records "a" and a new "e" only: nothing is removed yet.
        try ledger.recordChunk([item("a"), item("e")], scope: "photos", at: t0.addingTimeInterval(1))
        #expect(try ledger.stats(for: "A").removedAtSource == 0)
        #expect(try ledger.pending(for: "A", limit: 10).count == 5)
        try ledger.finishScan(scope: "photos", seen: ["a", "e"], kinds: nil, at: t0.addingTimeInterval(2))
        #expect(Set(try ledger.pending(for: "A", limit: 10).map(\.id)) == ["a", "e"])
        #expect(try ledger.stats(for: "A").removedAtSource == 3)
    }

    @Test func finishScanTouchesOnlyItsScopeKindsAndPrefixes() throws {
        let ledger = try memory()
        try ledger.recordScan([item("x#1"), item("x#5"), item("y#1"), item("s#1", kind: .sharedPhoto)],
                              scope: "photos", at: t0)
        try ledger.recordScan([item("d", kind: .driveFile)], scope: "drive", at: t0)
        // Changes only: "x" was read again and now has only x#1; Shared Albums were read in full and are empty.
        try ledger.recordChunk([item("x#1", fingerprint: "f2")], scope: "photos", at: t0)
        try ledger.finishScan(scope: "photos", seen: ["x#1"], kinds: [.sharedPhoto], idPrefixes: ["x#"], at: t0)
        #expect(Set(try ledger.pending(for: "A", limit: 10).map(\.id)) == ["x#1", "y#1", "d"])
        // No kinds and no prefixes: nothing at all.
        try ledger.finishScan(scope: "photos", seen: [], kinds: [], at: t0)
        #expect(try ledger.stats(for: "A").removedAtSource == 2)
        // A prefix is a prefix, not a pattern.
        try ledger.recordChunk([item("x%1")], scope: "photos", at: t0)
        try ledger.finishScan(scope: "photos", seen: [], kinds: [], idPrefixes: ["x%", "y_"], at: t0)
        #expect(Set(try ledger.pending(for: "A", limit: 10).map(\.id)) == ["x#1", "y#1", "d"])
    }

    @Test func finishScanKeepsWhatWasSeenByPrefix() throws {
        let ledger = try memory()
        try ledger.recordScan([item("x#1"), item("x#9"), item("x2#1"), item("y#1"), item("s#1", kind: .sharedPhoto)],
                              scope: "photos", at: t0)
        try ledger.recordScan([item("x#1", kind: .driveFile)], scope: "drive", at: t0)
        // A full scan that recorded nothing, but saw "x" and "s" without their files: only
        // what starts with "x#" or "s#" stays, in its own scope. "x2#1" is not "x".
        try ledger.finishScan(scope: "photos", seen: [], kinds: nil, seenIDPrefixes: ["x#", "s#"], at: t0)
        #expect(Set(try ledger.pending(for: "A", limit: 10).map { "\($0.scope):\($0.id)" })
                == ["photos:x#1", "photos:x#9", "photos:s#1", "drive:x#1"])
        #expect(try ledger.stats(for: "A").removedAtSource == 2)
        // A prefix seen also wins over the same prefix said to be gone.
        try ledger.finishScan(scope: "photos", seen: [], kinds: [], idPrefixes: ["x#"], seenIDPrefixes: ["x#"], at: t0)
        #expect(try ledger.stats(for: "A").removedAtSource == 2)
    }

    /// A rescan of a source with no change feed (iCloud Drive, a chosen folder) hands over
    /// every item each time. Only what is new or changed is written: an hourly run must not
    /// rewrite the whole scope. What is written is what a full upsert would have stored.
    @Test func rescanWritesOnlyWhatChanged() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ledger.sqlite")
        let ledger = try Ledger(url: url)
        let watcher = try LedgerWatcher(url)
        func drive(_ id: String, name: String? = nil, group: String? = "Docs", daysOld: Int = 0,
                   size: Int64 = 100, fingerprint: String = "f1", scope: String = "drive") -> SourceItem {
            item(id, kind: .driveFile, name: name, group: group, daysOld: daysOld, size: size,
                 fingerprint: fingerprint, scope: scope)
        }
        let all = ["a", "b", "c", "d", "e", "g"].map { drive($0) }
        try ledger.recordChunk(all, scope: "drive", at: t0)
        // "f" was recorded by another source first.
        try ledger.recordChunk([drive("f", scope: "folder:F")], scope: "folder:F", at: t0)
        // "g" went away, then came back as it was.
        try ledger.finishScan(scope: "drive", seen: Set(all.dropLast().map(\.id)), kinds: nil, at: t0)
        #expect(try ledger.stats(for: "A").removedAtSource == 1)

        let before = try watcher.version()
        try ledger.recordChunk(Array(all.dropLast()), scope: "drive", at: t0.addingTimeInterval(3600))
        #expect(try watcher.version() == before, "an unchanged rescan wrote to the ledger")

        let changed = [drive("a", name: "A.jpg"), drive("b", group: nil), drive("c", daysOld: 1),
                       drive("d", size: 101), drive("e", fingerprint: "f2"), drive("f"), drive("g")]
        try ledger.recordChunk(changed, scope: "drive", at: t0.addingTimeInterval(7200))
        #expect(try watcher.version() != before)
        #expect(try ledger.stats(for: "A").removedAtSource == 0)
        // Every field as given, the scope as recorded, and seen at the time of the change.
        let rows = try watcher.items()
        for item in changed {
            #expect(rows[item.id] == ItemRow(scope: "drive", name: item.name, group: item.group,
                                             date: item.date.timeIntervalSince1970, size: item.size,
                                             fingerprint: item.fingerprint, lastSeen: t0.timeIntervalSince1970 + 7200,
                                             removed: false))
        }
    }

    @Test func pendingCanLeaveOutScopes() throws {
        let ledger = try memory()
        try ledger.recordScan([item("p")], scope: "photos", at: t0)
        try ledger.recordScan([item("d", kind: .driveFile)], scope: "drive", at: t0)
        try ledger.recordScan([item("f", kind: .folderFile)], scope: "folder:F", at: t0)
        #expect(try ledger.pending(for: "A", limit: 10, excluding: ["photos", "folder:F"]).map(\.id) == ["d"])
        #expect(try ledger.pending(for: "A", limit: 10, excluding: []).count == 3)
    }

    private func userVersion(of url: URL) throws -> Int {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw POSIXError(.EIO) }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK else { throw POSIXError(.EIO) }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw POSIXError(.EIO) }
        return Int(sqlite3_column_int(stmt, 0))
    }
}

struct ItemRow: Equatable {
    var scope: String, name: String, group: String?, date: Double, size: Int64, fingerprint: String
    var lastSeen: Double, removed: Bool
}

/// A second connection to a ledger file, to see from outside what the ledger wrote.
final class LedgerWatcher {
    private var db: OpaquePointer?

    init(_ url: URL) throws {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw POSIXError(.EIO) }
    }

    deinit { sqlite3_close(db) }

    /// Changes whenever another connection commits a change to the file, and only then.
    func version() throws -> Int64 {
        try rows("PRAGMA data_version") { sqlite3_column_int64($0, 0) }.first ?? -1
    }

    func items() throws -> [String: ItemRow] {
        let all = try rows("SELECT id, scope, name, grp, date, size, fingerprint, last_seen, removed_at FROM items") { stmt in
            (String(cString: sqlite3_column_text(stmt, 0)),
             ItemRow(scope: String(cString: sqlite3_column_text(stmt, 1)), name: String(cString: sqlite3_column_text(stmt, 2)),
                     group: sqlite3_column_text(stmt, 3).map { String(cString: $0) }, date: sqlite3_column_double(stmt, 4),
                     size: sqlite3_column_int64(stmt, 5), fingerprint: String(cString: sqlite3_column_text(stmt, 6)),
                     lastSeen: sqlite3_column_double(stmt, 7), removed: sqlite3_column_type(stmt, 8) != SQLITE_NULL))
        }
        return Dictionary(uniqueKeysWithValues: all)
    }

    func rows<T>(_ sql: String, _ map: (OpaquePointer) -> T) throws -> [T] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw POSIXError(.EIO) }
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(map(stmt)) }
        return out
    }
}
