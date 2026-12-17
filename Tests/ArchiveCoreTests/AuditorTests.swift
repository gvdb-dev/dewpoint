import CryptoKit
import Foundation
import Testing
@testable import ArchiveCore

@Suite struct AuditorTests {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    /// When files copied at t0 are first due a check.
    var later: Date { t0.addingTimeInterval(31 * 86_400) }

    final class Env {
        let root: URL
        let ledger: Ledger
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        }
        deinit { try? FileManager.default.removeItem(at: root) }
    }

    func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    @discardableResult
    func add(_ env: Env, _ id: String, _ data: Data) throws -> String {
        let path = "Photos/\(id).jpg"
        let url = env.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        let item = SourceItem(id: id, kind: .photo, scope: "photos", name: "\(id).jpg", group: nil,
                              date: t0, size: Int64(data.count), fingerprint: "f")
        try env.ledger.recordScan([item], scope: "photos", at: t0)
        try env.ledger.markCopied(item, to: "A", result: WriteResult(relativePath: path, size: Int64(data.count),
                                                                      sha256: sha(data), versionedPrevious: nil), at: t0)
        return path
    }

    @Test func auditFindsChangedFile() async throws {
        let env = try Env()
        let good = try add(env, "good", Data(repeating: 1, count: 100))
        let bad = try add(env, "bad", Data(repeating: 2, count: 100))
        var flipped = try Data(contentsOf: env.root.appendingPathComponent(bad))
        flipped[10] ^= 0xFF
        try flipped.write(to: env.root.appendingPathComponent(bad))

        let result = try await Auditor(ledger: env.ledger, now: { later }).run(destination: "A", root: env.root)
        #expect(result.checked == 2)
        #expect(result.bad == [bad])
        #expect(try env.ledger.pending(for: "A", limit: 10).map(\.id) == ["bad"])
        _ = good
    }

    @Test func missingFileWithRootPresentIsBad() async throws {
        let env = try Env()
        let path = try add(env, "gone", Data(repeating: 3, count: 10))
        try FileManager.default.removeItem(at: env.root.appendingPathComponent(path))
        let result = try await Auditor(ledger: env.ledger, now: { later }).run(destination: "A", root: env.root)
        #expect(result.bad == [path])
    }

    @Test func onlyDueFilesAreChecked() async throws {
        let env = try Env()
        let day: TimeInterval = 86_400
        let never = try add(env, "never", Data(repeating: 1, count: 10))
        let recent = try add(env, "recent", Data(repeating: 2, count: 10))
        let old = try add(env, "old", Data(repeating: 3, count: 10))
        let now = t0.addingTimeInterval(100 * day)
        try env.ledger.markAudited(relativePath: recent, for: "A", ok: true, at: now.addingTimeInterval(-29 * day))
        try env.ledger.markAudited(relativePath: old, for: "A", ok: true, at: now.addingTimeInterval(-31 * day))
        // Damaged, but checked recently: left for its next turn.
        try flipFirstByte(env.root.appendingPathComponent(recent))

        let result = try await Auditor(ledger: env.ledger, now: { now }).run(destination: "A", root: env.root)
        #expect(result.checked == 2)
        #expect(result.bad.isEmpty)
        #expect(try env.ledger.auditDueCount(for: "A", before: now.addingTimeInterval(-Auditor.recheckInterval)) == 0)
        _ = never
    }

    @Test func checksEveryDueFileInOnePass() async throws {
        let env = try Env()
        for i in 0..<20 { try add(env, "f\(i)", Data(repeating: UInt8(i), count: 100_000)) }
        let result = try await Auditor(ledger: env.ledger, now: { later }).run(destination: "A", root: env.root)
        #expect(result.checked == 20)
    }

    @Test(.timeLimit(.minutes(1))) func fetchesDueFilesInPages() async throws {
        let env = try Env()
        let locked = try add(env, "a-locked", Data(repeating: 9, count: 10))
        for i in 0..<6 { try add(env, "f\(i)", Data(repeating: UInt8(i), count: 10)) }
        let lockedURL = env.root.appendingPathComponent(locked)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: lockedURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lockedURL.path) }
        var auditor = Auditor(ledger: env.ledger, now: { later })
        auditor.fetchSize = 2
        // Every file once, the unreadable one included, and the pass ends although it stays due.
        let result = try await auditor.run(destination: "A", root: env.root)
        #expect(result.checked == 6)
        #expect(result.unreadable == [locked])
    }

    @Test func newCopiesAreNotDueForThirtyDays() async throws {
        let env = try Env()
        try add(env, "a", Data(repeating: 1, count: 10))
        let early = try await Auditor(ledger: env.ledger, now: { t0.addingTimeInterval(29 * 86_400) })
            .run(destination: "A", root: env.root)
        #expect(early.checked == 0)
        let due = try await Auditor(ledger: env.ledger, now: { later }).run(destination: "A", root: env.root)
        #expect(due.checked == 1)
    }

    @Test func auditStopsAtTheEndOfItsSlice() async throws {
        let env = try Env()
        for i in 0..<5 { try add(env, "f\(i)", Data(repeating: UInt8(i), count: 10)) }
        let clock = Locked(later)
        let auditor = Auditor(ledger: env.ledger, now: { clock.get() })
        // Each file takes 6 minutes: a 15-minute slice starts three.
        let first = try await auditor.run(destination: "A", root: env.root, timeLimit: 15 * 60) {
            clock.update { $0 = $0.addingTimeInterval(6 * 60) }
            return false
        }
        #expect(first.checked == 3)
        let second = try await auditor.run(destination: "A", root: env.root, timeLimit: 15 * 60) { false }
        #expect(second.checked == 2)
    }

    @Test func auditStopsWhenAsked() async throws {
        let env = try Env()
        for i in 0..<4 { try add(env, "f\(i)", Data(repeating: UInt8(i), count: 10)) }
        let asked = Locked(0)
        let result = try await Auditor(ledger: env.ledger, now: { later }).run(destination: "A", root: env.root) {
            asked.update { n -> Int in n += 1; return n } > 2
        }
        #expect(result.checked == 2)
        #expect(try env.ledger.auditDueCount(for: "A", before: later.addingTimeInterval(-Auditor.recheckInterval)) == 2)
    }

    @Test func readsWithCachingOff() async throws {
        let env = try Env()
        try add(env, "a", Data(repeating: 1, count: 10))
        var reader = SafeWriter(root: env.root)
        reader.turnOffCaching = { _ in -1 }
        await #expect(throws: WriteError.cachingUnsupported) {
            try await Auditor(ledger: env.ledger, now: { later }).run(destination: "A", root: env.root, reader: reader)
        }
        // Nothing is judged when the destination can't be read uncached.
        #expect(try env.ledger.problems(for: "A").isEmpty)
        #expect(try env.ledger.auditDueCount(for: "A", before: later) == 1)
    }

    @Test func auditStopsWhenNASGoes() async throws {
        let env = try Env()
        try add(env, "a", Data(repeating: 1, count: 10))
        try FileManager.default.removeItem(at: env.root)
        await #expect(throws: WriteError.destinationGone) {
            try await Auditor(ledger: env.ledger, now: { later }).run(destination: "A", root: env.root)
        }
        #expect(try env.ledger.pending(for: "A", limit: 10).isEmpty)
    }

    @Test func unreadableFileIsAProblemNotOK() async throws {
        let env = try Env()
        let locked = try add(env, "a-locked", Data(repeating: 1, count: 10))
        try add(env, "b-fine", Data(repeating: 2, count: 10))
        let lockedURL = env.root.appendingPathComponent(locked)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: lockedURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lockedURL.path) }

        let first = try await Auditor(ledger: env.ledger, now: { later }).run(destination: "A", root: env.root)
        #expect(first.unreadable == [locked])
        #expect(first.checked == 1)
        #expect(first.bad.isEmpty)
        // Not copied again (the copy may be fine), but listed, and still due.
        #expect(try env.ledger.pending(for: "A", limit: 10).isEmpty)
        let problems = try env.ledger.problems(for: "A")
        #expect(problems.map(\.name) == ["a-locked.jpg"])
        #expect(problems.first?.reason.hasPrefix("Couldn't be read to check it") == true)
        #expect(try env.ledger.auditDueCount(for: "A", before: later.addingTimeInterval(-Auditor.recheckInterval)) == 1)

        // Once it can be read and matches, the problem goes.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lockedURL.path)
        let second = try await Auditor(ledger: env.ledger, now: { later }).run(destination: "A", root: env.root)
        #expect(second.checked == 1)
        #expect(try env.ledger.problems(for: "A").isEmpty)
    }

    @Test func badFilesAreListedAsProblems() async throws {
        let env = try Env()
        let changed = try add(env, "changed", Data(repeating: 1, count: 10))
        let gone = try add(env, "gone", Data(repeating: 2, count: 10))
        try flipFirstByte(env.root.appendingPathComponent(changed))
        try FileManager.default.removeItem(at: env.root.appendingPathComponent(gone))
        let result = try await Auditor(ledger: env.ledger, now: { later }).run(destination: "A", root: env.root)
        #expect(Set(result.bad) == [changed, gone])
        let reasons = Dictionary(uniqueKeysWithValues: try env.ledger.problems(for: "A").map { ($0.name, $0.reason) })
        #expect(reasons["changed.jpg"] == "Didn't match its checksum when checked. Copying it again.")
        #expect(reasons["gone.jpg"] == "Missing at the destination. Copying it again.")
    }

    @Test func classifiesReadErrors() {
        let timeout = POSIXError(.ETIMEDOUT)
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: 512,
                              userInfo: [NSUnderlyingErrorKey: timeout as NSError])
        #expect(Auditor.classify(timeout, rootExists: true) == .destinationGone)
        #expect(Auditor.classify(wrapped, rootExists: true) == .destinationGone)
        #expect(Auditor.classify(POSIXError(.EIO), rootExists: false) == .destinationGone)
        #expect(Auditor.classify(POSIXError(.ENOENT), rootExists: true) == .missing)
        #expect(Auditor.classify(CocoaError(.fileReadNoSuchFile), rootExists: true) == .missing)
        #expect(Auditor.classify(POSIXError(.EACCES), rootExists: true) == .unreadable)
        #expect(Auditor.classify(POSIXError(.EIO), rootExists: true) == .unreadable)
    }
}
