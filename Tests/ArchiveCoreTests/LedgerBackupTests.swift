import Foundation
import Testing
@testable import ArchiveCore

@Suite struct LedgerBackupTests {
    let t0 = utc("2026-12-17T09:00:00Z")

    private func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("backups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func files(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    private func item(_ id: String) -> SourceItem {
        SourceItem(id: id, kind: .photo, scope: "photos", name: "\(id).jpg", group: nil,
                   date: t0, size: 10, fingerprint: "f-\(id)")
    }

    @Test func namesSortByTime() {
        #expect(LedgerBackups.fileName(at: t0) == "ledger-2026-12-17-090000.sqlite")
        #expect(LedgerBackups.fileName(at: t0.addingTimeInterval(61)) == "ledger-2026-12-17-090101.sqlite")
    }

    @Test func keepsTheNewestThree() {
        let names = ["ledger-2026-12-14-090000.sqlite", "ledger-2026-12-17-090000.sqlite",
                     "ledger-2026-12-15-090000.sqlite", "ledger-2026-12-16-090000.sqlite"]
        #expect(LedgerBackups.toRemove(names) == ["ledger-2026-12-14-090000.sqlite"])
        #expect(LedgerBackups.toRemove(Array(names.prefix(3))).isEmpty)
    }

    @Test func leavesOtherFilesAlone() {
        let names = ["notes.txt", "ledger.sqlite", "ledger-2026-12-14-090000.sqlite-wal", ".ledger-tmp-x.sqlite",
                     "ledger-2026-12-14-090000.sqlite", "ledger-2026-12-15-090000.sqlite",
                     "ledger-2026-12-16-090000.sqlite", "ledger-2026-12-17-090000.sqlite"]
        #expect(LedgerBackups.toRemove(names) == ["ledger-2026-12-14-090000.sqlite"])
    }

    @Test func aBackupHoldsEverything() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try Ledger(url: directory.appendingPathComponent("ledger.sqlite"))
        try ledger.recordScan([item("a"), item("b")], scope: "photos", at: t0)

        let backupDirectory = directory.appendingPathComponent("ledger-backups")
        let url = try LedgerBackups.backUp(ledger, into: backupDirectory, at: t0)
        #expect(url.lastPathComponent == "ledger-2026-12-17-090000.sqlite")
        #expect(Ledger.isIntact(url))

        let copy = try Ledger(url: url)
        #expect(try copy.pending(for: "D", limit: 10).map(\.id).sorted() == ["a", "b"])
    }

    @Test func rotationKeepsTheLastThreeCopies() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        try ledger.recordScan([item("a")], scope: "photos", at: t0)
        for hour in 0..<5 {
            try LedgerBackups.backUp(ledger, into: directory, at: t0.addingTimeInterval(Double(hour) * 3600))
        }
        #expect(try files(in: directory) == ["ledger-2026-12-17-110000.sqlite", "ledger-2026-12-17-120000.sqlite",
                                             "ledger-2026-12-17-130000.sqlite"])
    }

    @Test func twoBackupsInOneSecondKeepTheLater() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        try LedgerBackups.backUp(ledger, into: directory, at: t0)
        try ledger.recordScan([item("a")], scope: "photos", at: t0)
        let url = try LedgerBackups.backUp(ledger, into: directory, at: t0)
        #expect(try files(in: directory) == ["ledger-2026-12-17-090000.sqlite"])
        #expect(try Ledger(url: url).pending(for: "D", limit: 10).map(\.id) == ["a"])
    }

    @Test func aDamagedFileIsNotIntact() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("broken.sqlite")
        try Data(repeating: 0x41, count: 4096).write(to: url)
        #expect(!Ledger.isIntact(url))
        #expect(!Ledger.isIntact(directory.appendingPathComponent("missing.sqlite")))
    }
}
