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
        #expect(time < 2, "took \(time) s")
        #expect(skipping < 2, "took \(skipping) s")
        #expect(batch.map(\.id) == [0, 2, 3, 5, 6, 8, 9, 1, 4, 7].map(ScaleLedger.photoID))
    }
}
