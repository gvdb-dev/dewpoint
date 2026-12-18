import Foundation
import Testing
@testable import ArchiveCore

/// The ledger's main operations at the size of a real library, each with a time limit.
/// The limits are many times what each operation takes, so a slow or busy laptop passes;
/// what they catch is work that grows with the whole library (or folder) per item, which
/// at this size takes from tens of seconds to minutes.
@Suite(.serialized) struct ScaleTests {
    let t0 = ScaleLedger.t0

    /// The Photos change feed after 1,000 photos changed. Each changed asset is one id range,
    /// which must be looked up, not found by reading all 200,000 photos (44 s here before).
    @Test(.timeLimit(.minutes(5))) func finishScanAfterABigPhotosImport() throws {
        let scale = try ScaleLedger(photos: 200_000)
        let ledger = scale.ledger
        let gone = (0..<500).map { ScaleLedger.changePrefix($0 * 7) }
        let seen = (500..<1_000).map { ScaleLedger.changePrefix($0 * 7) }
        // Both gone and seen: seen wins, as it always has.
        let both = ScaleLedger.changePrefix(3)
        let time = try seconds {
            try ledger.finishScan(scope: ScaleLedger.photosScope, seen: [], kinds: [],
                                  idPrefixes: gone + [both], seenIDPrefixes: seen + [both], at: t0)
        }
        #expect(time < 2, "took \(time) s")
        #expect(try ledger.liveItemCount(scope: ScaleLedger.photosScope) == 200_000 - 500)
        #expect(try ledger.stats(for: "A").removedAtSource == 500)
    }

    /// 10,000 new files in one folder, each given its path as the engine does. Reading the
    /// whole folder for each one made this quadratic (5,000 took 17 s here before).
    @Test(.timeLimit(.minutes(5))) func pathsForManyNewFilesInOneFolder() throws {
        let scale = try ScaleLedger(photos: 100_000)
        let ledger = scale.ledger
        let count = 10_000
        var claimed: [String] = []
        let time = try seconds {
            for index in 0..<count {
                // Every tenth has the name of the one before it in other case, so is numbered.
                let name = index % 10 == 9 ? String(format: "SCAN %05d.PDF", index - 1) : String(format: "Scan %05d.pdf", index)
                let path = try ledger.freePath("Drive/Downloads/\(name)")
                try ledger.assignPath(path, to: "new-\(index)", kind: .driveFile)
                claimed.append(path)
            }
        }
        #expect(time < 4, "took \(time) s")
        #expect(Set(claimed.map { $0.lowercased() }).count == count)
        #expect(claimed[9] == "Drive/Downloads/SCAN 00008 (2).PDF")
        // In a month that already holds thousands of photos: a name taken (in any case) is
        // numbered, a new one kept.
        #expect(try ledger.freePath("Photos/2023/11/img_000001.heic") == "Photos/2023/11/img_000001 (2).heic")
        #expect(try ledger.freePath("Photos/2023/11/IMG_999999.HEIC") == "Photos/2023/11/IMG_999999.HEIC")
    }

    /// The hourly rescan of an iCloud Drive of 100,000 files that has not changed, in the
    /// scan's chunks, then its end. Nothing is written for files that did not change (every
    /// row and its items_scope entry was rewritten before), and what is gone is still marked
    /// removed.
    @Test(.timeLimit(.minutes(5))) func unchangedDriveRescan() throws {
        let scale = try ScaleLedger(photos: 0, drive: 100_000)
        let ledger = scale.ledger
        let watcher = try LedgerWatcher(scale.url)
        let files = (0..<100_000).map(ScaleLedger.driveFile)
        let before = try watcher.version()
        let later = t0.addingTimeInterval(3600)
        let time = try seconds {
            for start in stride(from: 0, to: files.count, by: 1_000) {
                try ledger.recordChunk(Array(files[start..<start + 1_000]), scope: ScaleLedger.driveScope, at: later)
            }
        }
        #expect(try watcher.version() == before, "an unchanged rescan wrote to the ledger")
        #expect(time < 3, "took \(time) s")
        // Ten were not found this time.
        let seen = Set(files.dropFirst(10).map(\.id))
        let finish = try seconds {
            try ledger.finishScan(scope: ScaleLedger.driveScope, seen: seen, kinds: nil, at: later)
        }
        #expect(finish < 3, "took \(finish) s")
        #expect(try ledger.liveItemCount(scope: ScaleLedger.driveScope) == 100_000 - 10)
        print("unchangedDriveRescan: record \(time) s, finish \(finish) s")
    }

    /// A caught-up run at a destination with 300,000 copies: SHA256SUMS (about 30 MB) is
    /// built and hashed once, then not again while nothing it is made from has changed
    /// (0.27 s here on a local disk before, each caught-up run). A change makes it again,
    /// exactly as before.
    @Test(.timeLimit(.minutes(5))) func checksumsOfALibraryAreBuiltOnlyWhenChanged() async throws {
        let scale = try ScaleLedger(photos: 200_000, drive: 100_000, copiedTo: ["A"])
        let ledger = scale.ledger
        let root = scale.folder.appendingPathComponent("NAS", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let engine = Engine(ledger: ledger, sources: [], destinations: [], resolver: FakeResolver(.success(root)),
                            disk: FakeDisk(1_000_000_000_000), now: { [t0] in t0 })
        let writer = SafeWriter(root: root)
        let file = root.appendingPathComponent("SHA256SUMS")
        func expected() throws -> Data {
            Data(try ledger.checksums(for: "A").map { "\($0.sha256)  \($0.relativePath)\n" }.joined().utf8)
        }
        var ok = false
        let first = try await seconds { ok = await engine.writeChecksums(for: "A", with: writer) }
        #expect(ok)
        #expect(try Data(contentsOf: file) == (try expected()))
        let again = try await seconds { ok = await engine.writeChecksums(for: "A", with: writer) }
        #expect(ok)
        #expect(again < 0.1, "took \(again) s")
        #expect(try Data(contentsOf: file) == (try expected()))

        try ledger.markCopied(ScaleLedger.photo(5), to: "A",
                              result: WriteResult(relativePath: "Photos/new.heic", size: 1, sha256: String(repeating: "a", count: 64),
                                                  versionedPrevious: nil), at: t0)
        let changed = try await seconds { ok = await engine.writeChecksums(for: "A", with: writer) }
        #expect(ok)
        #expect(try Data(contentsOf: file) == (try expected()))
        print("checksums: first \(first) s, unchanged \(again) s, changed \(changed) s")
    }

    /// Check Everything on a slow NAS (2 ms a file looked at): the engine still answers at
    /// once, and a stop ends the check at once. Each chunk of 500 lstats ran on the engine
    /// before, so both waited up to a second here (minutes on a NAS that hangs).
    @Test(.timeLimit(.minutes(5))) func aFullCheckOnASlowNASLeavesTheEngineFree() async throws {
        let scale = try ScaleLedger(photos: 5_000, copiedTo: ["A"])
        let root = scale.folder.appendingPathComponent("NAS", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let looked = Locked(0)
        let engine = Engine(ledger: scale.ledger, sources: [],
                            destinations: [Destination(id: "A", name: "NAS", bookmark: Data())],
                            resolver: FakeResolver(.success(root)), disk: FakeDisk(1_000_000_000_000),
                            now: { [t0] in t0 },
                            fileExists: { [looked] _ in
                                looked.update { $0 += 1 }
                                usleep(2_000)
                                return true
                            })
        let run = Task { await engine.runOnce(full: true) }
        while looked.get() < 50 { try await Task.sleep(for: .milliseconds(5)) }
        let status = try await seconds { _ = await engine.statuses }
        #expect(status < 0.25, "took \(status) s")
        let stop = try await seconds {
            await engine.stop()
            await run.value
        }
        #expect(stop < 0.5, "took \(stop) s")
        // Cut short: far from every copy was looked at.
        #expect(looked.get() < 5_000)
        print("full check on a slow NAS: status \(status) s, stop \(stop) s")
    }

    /// What the menu shows beside a destination (the ring, source counts, copies due a check,
    /// problems), counted at a library of 300,000. A run counts it again every
    /// `progressInterval` (30 s), so it must stay a small share of that.
    @Test(.timeLimit(.minutes(5))) func reportOfALibrary() async throws {
        let scale = try ScaleLedger(photos: 250_000, drive: 50_000, copiedTo: ["A"], pending: 1_000)
        let engine = Engine(ledger: scale.ledger, sources: [],
                            destinations: [Destination(id: "A", name: "NAS", bookmark: Data())],
                            resolver: FakeResolver(.failure(.away)), disk: FakeDisk(1_000_000_000_000),
                            now: { [t0] in t0 })
        await engine.refreshReports()
        let time = try await seconds { await engine.refreshReports() }
        #expect(time < 3, "took \(time) s")
        let counts = await engine.reports["A"]?.scopeCounts ?? []
        #expect(counts.reduce(0) { $0 + $1.total } == 300_000)
        #expect(counts.reduce(0) { $0 + $1.verified } == 299_000)
        print("report of a library: \(time) s")
    }

    /// Album lists for 100 albums of 1,000 photos each, of a library of 200,000: their
    /// photos' paths are looked up together, not one query per photo (1.6 s here before,
    /// 0.55 s after, most of it writing the lists).
    @Test(.timeLimit(.minutes(5))) func albumListsOfALibrary() async throws {
        let scale = try ScaleLedger(photos: 200_000, copiedTo: ["A"], pending: 5_000)
        let ledger = scale.ledger
        let root = scale.folder.appendingPathComponent("NAS", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let engine = Engine(ledger: ledger, sources: [], destinations: [], resolver: FakeResolver(.success(root)),
                            disk: FakeDisk(1_000_000_000_000), now: { [t0] in t0 })
        let albums = (0..<100).map { album in
            (file: "Album \(album).txt", ids: (0..<1_000).map { ScaleLedger.photoID(album * 1_000 + $0) } + ["not-a-photo"])
        }
        var ok = false
        let time = try await seconds { ok = await engine.writeAlbumLists(albums, to: "A", with: SafeWriter(root: root)) }
        #expect(ok)
        #expect(time < 1.5, "took \(time) s")
        // The first 5,000 photos aren't copied yet, so the first five albums are left out.
        for album in [0, 4, 5, 99] {
            let url = root.appendingPathComponent("Albums/Album \(album).txt")
            guard album >= 5 else {
                #expect(!FileManager.default.fileExists(atPath: url.path))
                continue
            }
            let expected = try albums[album].ids.compactMap {
                try ledger.copiedPath(for: $0, kind: .photo, destination: "A")
            }.sorted().map { $0 + "\n" }.joined()
            #expect(try String(contentsOf: url, encoding: .utf8) == expected)
        }
        print("album lists: \(time) s")
    }

    /// Ten items left to copy of 300,000. Each call still reads every item (about 0.4 s
    /// here), as finding the few without a copy needs; the limit catches anything worse.
    @Test(.timeLimit(.minutes(5))) func pendingWhenFewAreLeft() throws {
        let scale = try ScaleLedger(photos: 200_000, drive: 100_000, copiedTo: ["A"], pending: 10)
        let ledger = scale.ledger
        // Three of the ten have failed before, so come last.
        for index in [1, 4, 7] {
            try ledger.recordProblem(ScaleLedger.photo(index), for: "A", reason: "Couldn't read", at: t0)
        }
        var batch: [SourceItem] = []
        let time = try seconds { batch = try ledger.pending(for: "A", limit: 50) }
        let skipping = try seconds { _ = try ledger.pending(for: "A", limit: 5_050) }
        #expect(time < 5, "took \(time) s")
        #expect(skipping < 5, "took \(skipping) s")
        #expect(batch.map(\.id) == [0, 2, 3, 5, 6, 8, 9, 1, 4, 7].map(ScaleLedger.photoID))
    }
}
