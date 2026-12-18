import Foundation
import SQLite3
@testable import ArchiveCore

/// A ledger at real size (a library of hundreds of thousands of items) in a temporary
/// folder, for the scale tests. Rows go in through SQL in one transaction, so a 300k-item
/// ledger takes about a second to make rather than minutes through the ledger's own calls.
final class ScaleLedger {
    static let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    static let photosScope = "photos"
    static let driveScope = "drive"

    let folder: URL
    let url: URL
    private(set) var ledger: Ledger

    /// `photos` photos in the photos scope, newest first by index (one a minute), and
    /// `drive` files spread over 100 folders of iCloud Drive. Every item has its path
    /// assigned, and is copied to each of `destinations` except the `pending` newest photos.
    init(photos: Int, drive: Int = 0, copiedTo destinations: [DestinationID] = [], pending: Int = 0) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("scale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent("ledger.sqlite")
        // Made by the ledger first, so the schema is exactly the app's.
        _ = try Ledger(url: url)
        try Self.fill(url, photos: photos, drive: drive, destinations: destinations, pending: pending)
        ledger = try Ledger(url: url)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// The id of photo `index`, shaped like a Photos resource id ("UUID/L0/001#1"). Not in
    /// date order, as real ids aren't.
    static func photoID(_ index: Int) -> String { changePrefix(index) + "1" }

    /// What the Photos change feed passes for a changed or gone asset: every item of it.
    static func changePrefix(_ index: Int) -> String {
        String(format: "%08X-0000-4000-8000-000000000000/L0/001#", UInt32(truncatingIfNeeded: index &* 2_654_435_761))
    }

    static func photo(_ index: Int) -> SourceItem {
        SourceItem(id: photoID(index), kind: .photo, scope: photosScope, name: String(format: "IMG_%06d.HEIC", index),
                   group: nil, date: t0.addingTimeInterval(Double(-index) * 60), size: 2_000_000, fingerprint: "f1")
    }

    /// Drive file `index`, as the ledger holds it.
    static func driveFile(_ index: Int) -> SourceItem {
        SourceItem(id: String(format: "drive-%07d", index), kind: .driveFile, scope: driveScope,
                   name: String(format: "Document %07d.pdf", index), group: String(format: "Folder %03d", index % 100),
                   date: t0.addingTimeInterval(-86400 * 365 - Double(index) * 60), size: 500_000, fingerprint: "f1")
    }

    private static func fill(_ url: URL, photos: Int, drive: Int, destinations: [DestinationID], pending: Int) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else { throw ScaleError.sql("open") }
        defer { sqlite3_close(db) }
        func exec(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw ScaleError.sql(String(cString: sqlite3_errmsg(db)))
            }
        }
        let t0 = Int(Self.t0.timeIntervalSince1970)
        try exec("BEGIN")
        try exec("""
            INSERT INTO items(id, kind, scope, name, grp, date, size, fingerprint, last_seen, removed_at)
            WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i + 1 < \(photos))
            SELECT printf('%08X-0000-4000-8000-000000000000/L0/001#1', (i * 2654435761) % 4294967296),
                   'photo', '\(photosScope)', printf('IMG_%06d.HEIC', i), NULL, \(t0) - i * 60, 2000000, 'f1', \(t0), NULL
            FROM n WHERE \(photos) > 0
            """)
        try exec("""
            INSERT INTO items(id, kind, scope, name, grp, date, size, fingerprint, last_seen, removed_at)
            WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i + 1 < \(drive))
            SELECT printf('drive-%07d', i), 'driveFile', '\(driveScope)', printf('Document %07d.pdf', i),
                   printf('Folder %03d', i % 100), \(t0) - 86400 * 365 - i * 60, 500000, 'f1', \(t0), NULL
            FROM n WHERE \(drive) > 0
            """)
        try exec("""
            INSERT INTO paths(item_id, kind, path)
            SELECT id, kind, CASE kind WHEN 'photo' THEN strftime('Photos/%Y/%m/', date, 'unixepoch') || name
                                       ELSE 'Drive/' || grp || '/' || name END
            FROM items
            """)
        for destination in destinations {
            try exec("""
                INSERT INTO copies(item_id, kind, destination, fingerprint, path, sha256, copied_at)
                SELECT i.id, i.kind, '\(destination)', i.fingerprint, p.path, lower(hex(randomblob(32))), \(t0)
                FROM items i JOIN paths p ON p.item_id = i.id AND p.kind = i.kind
                WHERE NOT (i.kind = 'photo' AND i.date > \(t0) - \(pending) * 60)
                """)
        }
        try exec("COMMIT")
    }

    enum ScaleError: Error { case sql(String) }
}

/// How long `body` takes, in seconds.
func seconds(_ body: () throws -> Void) rethrows -> Double {
    let started = ContinuousClock.now
    try body()
    let elapsed = ContinuousClock.now - started
    return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
}

func seconds(_ body: () async throws -> Void) async rethrows -> Double {
    let started = ContinuousClock.now
    try await body()
    let elapsed = ContinuousClock.now - started
    return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
}
