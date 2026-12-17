import CryptoKit
import Foundation
import Testing
@testable import ArchiveCore

@Suite struct AuditorTests {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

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

        let result = try await Auditor(ledger: env.ledger).run(destination: "A", root: env.root)
        #expect(result.checked == 2)
        #expect(result.bad == [bad])
        #expect(try env.ledger.pending(for: "A", limit: 10).map(\.id) == ["bad"])
        _ = good
    }

    @Test func missingFileWithRootPresentIsBad() async throws {
        let env = try Env()
        let path = try add(env, "gone", Data(repeating: 3, count: 10))
        try FileManager.default.removeItem(at: env.root.appendingPathComponent(path))
        let result = try await Auditor(ledger: env.ledger).run(destination: "A", root: env.root)
        #expect(result.bad == [path])
    }

    @Test func auditStopsAtBudget() async throws {
        let env = try Env()
        for i in 0..<4 { try add(env, "f\(i)", Data(repeating: UInt8(i), count: 1000)) }
        let result = try await Auditor(ledger: env.ledger, budgetBytes: 2500).run(destination: "A", root: env.root)
        #expect(result.checked == 2)
        // The rest is checked next time, oldest audit first.
        let next = try await Auditor(ledger: env.ledger, budgetBytes: 2500).run(destination: "A", root: env.root)
        #expect(next.checked == 2)
    }

    @Test func alwaysChecksAtLeastOneFile() async throws {
        let env = try Env()
        try add(env, "big", Data(repeating: 1, count: 1000))
        let result = try await Auditor(ledger: env.ledger, budgetBytes: 10).run(destination: "A", root: env.root)
        #expect(result.checked == 1)
    }

    @Test func auditStopsWhenNASGoes() async throws {
        let env = try Env()
        try add(env, "a", Data(repeating: 1, count: 10))
        try FileManager.default.removeItem(at: env.root)
        await #expect(throws: WriteError.destinationGone) {
            try await Auditor(ledger: env.ledger).run(destination: "A", root: env.root)
        }
        #expect(try env.ledger.pending(for: "A", limit: 10).isEmpty)
    }
}
