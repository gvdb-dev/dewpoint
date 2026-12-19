import Foundation
import SQLite3
import Testing
@testable import ArchiveCore

private let t0 = utc("2026-12-17T09:00:00Z")
private let hour: TimeInterval = 3_600

private func item(_ id: String, kind: ItemKind = .photo, scope: String = "photos", fingerprint: String? = nil) -> SourceItem {
    SourceItem(id: id, kind: kind, scope: scope, name: "\(id).jpg", group: nil, date: t0, size: 10,
               fingerprint: fingerprint ?? "f-\(id)")
}

private func copy(_ path: String) -> WriteResult {
    WriteResult(relativePath: path, size: 10, sha256: "s", versionedPrevious: nil)
}

/// A failed file that is tried again by itself is nothing to look at, until it has kept failing.
@Suite struct QuietRetryTests {
    private let ledger: Ledger

    init() throws {
        ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        try ledger.recordScan([item("a")], scope: "photos", at: t0)
    }

    private func fail(_ id: String = "a", after hours: Double, needsUser: Bool = false) throws {
        try ledger.recordProblem(item(id), for: "A", reason: "Couldn't read it.", needsUser: needsUser,
                                 at: t0.addingTimeInterval(hours * hour))
    }

    private func needLook() throws -> Int {
        let count = try ledger.needsLookCountsByScope(for: "A").values.reduce(0, +)
        // The list says the same as the count.
        #expect(try ledger.problems(for: "A").filter(\.needsLook).count == count)
        return count
    }

    @Test func aFirstFailureIsQuietButListed() throws {
        try fail(after: 0)
        #expect(try needLook() == 0)
        #expect(try ledger.problemCount(for: "A") == 1)
    }

    @Test func threeTriesOverADayNeedALook() throws {
        try fail(after: 0)
        try fail(after: 12)
        #expect(try needLook() == 0)
        try fail(after: 24)
        #expect(try needLook() == 1)
    }

    @Test func manyTriesInLessThanADayStayQuiet() throws {
        for tries in 0..<10 { try fail(after: Double(tries)) }
        #expect(try needLook() == 0)
    }

    @Test func twoTriesOverALongTimeStayQuiet() throws {
        try fail(after: 0)
        try fail(after: 100)
        #expect(try needLook() == 0)
    }

    @Test func dismissingStartsTheCountAgain() throws {
        for hours in [0.0, 12, 24] { try fail(after: hours) }
        try ledger.dismissProblems(try ledger.problems(for: "A"), for: "A")
        try fail(after: 25)
        #expect(try needLook() == 0)
        try fail(after: 37)
        try fail(after: 49)
        #expect(try needLook() == 1)
    }

    @Test func aCopyStartsTheCountAgain() throws {
        for hours in [0.0, 12, 24] { try fail(after: hours) }
        try ledger.markCopied(item("a"), to: "A", result: copy("a.jpg"),
                              at: t0.addingTimeInterval(25 * hour))
        #expect(try needLook() == 0)
        try fail(after: 26)
        #expect(try needLook() == 0)
    }

    @Test func eachDestinationCountsItsOwnTries() throws {
        for hours in [0.0, 12, 24] { try fail(after: hours) }
        try ledger.recordProblem(item("a"), for: "B", reason: "Couldn't read it.", at: t0.addingTimeInterval(24 * hour))
        #expect(try needLook() == 1)
        #expect(try ledger.needsLookCountsByScope(for: "B").isEmpty)
    }

    @Test func whatOnlyTheUserCanFixNeedsALookAtOnce() throws {
        try fail(after: 0, needsUser: true)
        #expect(try needLook() == 1)
        // The latest failure decides.
        try fail(after: 1)
        #expect(try needLook() == 0)
    }

    @Test func aFailedItemGoneFromItsSourceNeedsALook() throws {
        try fail(after: 0)
        try ledger.recordScan([], scope: "photos", at: t0.addingTimeInterval(hour))
        #expect(try needLook() == 1)
    }

    @Test func aBadOrUnreadableCopyNeedsALookAtOnce() throws {
        try ledger.recordScan([item("a"), item("b")], scope: "photos", at: t0)
        for id in ["a", "b"] {
            try ledger.markCopied(item(id), to: "A", result: copy("\(id).jpg"), at: t0)
        }
        try ledger.markAudited(relativePath: "a.jpg", for: "A", ok: false, at: t0)
        try ledger.markUnreadable(relativePath: "b.jpg", for: "A", reason: "Couldn't be read to check it", at: t0)
        #expect(try needLook() == 2)
    }

    /// Its earlier version is on the NAS, and the one that failed no longer exists.
    @Test func aFailedEditOfACopiedItemGoneFromItsSourceIsNoProblem() throws {
        try ledger.markCopied(item("a"), to: "A", result: copy("a.jpg"), at: t0)
        try ledger.recordScan([item("a", fingerprint: "edited")], scope: "photos", at: t0)
        try ledger.recordProblem(item("a", fingerprint: "edited"), for: "A", reason: "Couldn't read it.", at: t0)
        #expect(try ledger.problemCount(for: "A") == 1)
        try ledger.recordScan([], scope: "photos", at: t0.addingTimeInterval(hour))
        #expect(try needLook() == 0)
        #expect(try ledger.problemCount(for: "A") == 0)
        #expect(try ledger.problemCountsByScope(for: "A").isEmpty)
    }

    /// The edit that failed was undone, so what is on the NAS is the current version.
    @Test func aFailedEditThatWasUndoneIsNoProblem() throws {
        try ledger.markCopied(item("a"), to: "A", result: copy("a.jpg"), at: t0)
        try ledger.recordScan([item("a", fingerprint: "edited")], scope: "photos", at: t0)
        try ledger.recordProblem(item("a", fingerprint: "edited"), for: "A", reason: "Couldn't read it.", at: t0)
        try ledger.recordScan([item("a")], scope: "photos", at: t0.addingTimeInterval(hour))
        #expect(try ledger.stats(for: "A").pending == 0)
        #expect(try ledger.problems(for: "A").isEmpty)
        #expect(try ledger.problemCount(for: "A") == 0)
    }

    /// Off and on again: its items aren't gone, only not scanned again yet.
    @Test func aSourceTurnedOffAndOnKeepsItsFailuresQuiet() throws {
        try fail(after: 0)
        try ledger.markSourceOff(scope: "photos", at: t0)
        #expect(try needLook() == 0)
        // The next scan knows which are really gone.
        try ledger.recordChunk([], scope: "photos", at: t0)
        try ledger.finishScan(scope: "photos", seen: [], kinds: nil, at: t0.addingTimeInterval(hour))
        #expect(try needLook() == 1)
    }

    @Test func eachProblemSaysWhyItNeedsALook() throws {
        func why() throws -> ItemProblem.Attention? { try ledger.problems(for: "A").first?.attention }
        try fail(after: 0)
        #expect(try why() == ItemProblem.Attention.none)
        try fail(after: 1, needsUser: true)
        #expect(try why() == .needsUser)
        try fail(after: 24)
        #expect(try why() == .keepsFailing)
        try ledger.recordScan([], scope: "photos", at: t0.addingTimeInterval(25 * hour))
        #expect(try why() == .gone)
        try ledger.markCopied(item("a"), to: "A", result: copy("a.jpg"), at: t0)
        try ledger.markAudited(relativePath: "a.jpg", for: "A", ok: false, at: t0)
        #expect(try why() == .badCopy)
    }

    /// A problem listed by a DewPoint that didn't count tries: quiet, and counted from now on.
    @Test func problemsFromAnOlderLedgerAreQuiet() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) } }
        var old: Ledger? = try Ledger(url: file)
        try old?.recordScan([item("a")], scope: "photos", at: t0)
        try old?.recordProblem(item("a"), for: "A", reason: "Couldn't read it.", at: t0)
        old = nil
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        // As 1.0 left it: the table and the triggers on it aren't there.
        #expect(sqlite3_exec(db, """
            DROP TRIGGER tries_cleared; DROP TRIGGER tries_deleted; DROP TABLE tries
            """, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let ledger = try Ledger(url: file)
        #expect(try ledger.problems(for: "A").map(\.needsLook) == [false])
        for hours in [1.0, 13, 25] {
            try ledger.recordProblem(item("a"), for: "A", reason: "Couldn't read it.", at: t0.addingTimeInterval(hours * hour))
        }
        #expect(try ledger.problems(for: "A").map(\.needsLook) == [true])
    }

    @Test func wordsForFilesTriedAgain() {
        let now = t0
        func words(_ n: Int, _ needsLook: Bool) -> String {
            StatusWords.text(.copiedAllBut(failed: n, lastCopy: nil), destination: "NAS", now: now, needsLook: needsLook)
        }
        #expect(words(3, true) == "Copied all but 3. See Problems.")
        #expect(words(3, false) == "Copied all but 3. They'll be tried again.")
        #expect(words(1, false) == "Copied all but 1. It'll be tried again.")
        #expect(StatusWords.toTryAgain(1) == "1 file to try again")
        #expect(StatusWords.toTryAgain(1_240) == "1,240 files to try again")
    }

    /// Not a warning, but never "all copied" either.
    @Test func filesTriedAgainAreNeitherAttentionNorCaughtUp() {
        let left = ArchiveStatus.copiedAllBut(failed: 1, lastCopy: nil)
        #expect(StatusWords.overall([left], hasProblems: false) == .waiting)
        #expect(StatusWords.overall([.caughtUp(lastCopy: nil), left], hasProblems: false) == .waiting)
        #expect(StatusWords.overall([left, .copying(remaining: 2, eta: nil)], hasProblems: false) == .copying)
        #expect(StatusWords.overall([left], hasProblems: true) == .needsAttention)
    }
}
