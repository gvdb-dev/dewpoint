import Foundation
import SQLite3

/// Identifies one destination (a UUID string, set when a destination is added).
public typealias DestinationID = String

public struct LedgerStats: Equatable, Sendable {
    public var copied: Int
    public var pending: Int
    public var pendingBytes: Int64
    public var removedAtSource: Int

    public init(copied: Int, pending: Int, pendingBytes: Int64, removedAtSource: Int) {
        self.copied = copied
        self.pending = pending
        self.pendingBytes = pendingBytes
        self.removedAtSource = removedAtSource
    }
}

public enum LedgerError: Error, Equatable {
    case sqlite(code: Int32, message: String)
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// The list, kept on the Mac, of what has been copied to which destination, so a run can
/// resume without rescanning a NAS that is often switched off. Items removed at the source
/// are marked, never forgotten. All access goes through one serial queue.
public final class Ledger: @unchecked Sendable {
    /// The schema this code writes, kept in `PRAGMA user_version`.
    static let schemaVersion = 1
    /// What takes a ledger from version n to n + 1, at index n. Only ever append.
    private static let migrations: [String] = [
        // 1: the last failure per item and destination. A row with an empty sha256 is a
        // failed attempt only, not a copy.
        """
        ALTER TABLE copies ADD COLUMN last_error TEXT;
        ALTER TABLE copies ADD COLUMN last_attempt REAL;
        """,
    ]

    private let queue = DispatchQueue(label: "dewpoint.ledger")
    private var db: OpaquePointer?

    /// Pass a file URL, or a URL whose last component is `:memory:` for a throwaway ledger.
    public init(url: URL) throws {
        let location = url.lastPathComponent == ":memory:" ? ":memory:" : url.path
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(location, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(handle)
            throw LedgerError.sqlite(code: rc, message: message)
        }
        db = handle
        do {
            try exec("PRAGMA journal_mode = WAL")
            try exec("PRAGMA synchronous = NORMAL")
            try exec("""
                CREATE TABLE IF NOT EXISTS items(
                    id TEXT NOT NULL, kind TEXT NOT NULL, scope TEXT NOT NULL, name TEXT NOT NULL, grp TEXT,
                    date REAL NOT NULL, size INTEGER NOT NULL, fingerprint TEXT NOT NULL,
                    last_seen REAL NOT NULL, removed_at REAL,
                    PRIMARY KEY(id, kind));
                CREATE TABLE IF NOT EXISTS copies(
                    item_id TEXT NOT NULL, kind TEXT NOT NULL, destination TEXT NOT NULL,
                    fingerprint TEXT, path TEXT NOT NULL, sha256 TEXT NOT NULL,
                    copied_at REAL NOT NULL, audited_at REAL, audit_ok INTEGER,
                    PRIMARY KEY(item_id, kind, destination));
                CREATE INDEX IF NOT EXISTS copies_path ON copies(destination, path);
                CREATE TABLE IF NOT EXISTS paths(
                    item_id TEXT NOT NULL, kind TEXT NOT NULL, path TEXT NOT NULL,
                    PRIMARY KEY(item_id, kind));
                CREATE INDEX IF NOT EXISTS paths_path ON paths(path);
                CREATE UNIQUE INDEX IF NOT EXISTS paths_unique ON paths(path COLLATE NOCASE);
                CREATE INDEX IF NOT EXISTS items_pending ON items(removed_at, date);
                CREATE INDEX IF NOT EXISTS items_scope ON items(scope, last_seen);
                """)
            try migrate()
        } catch {
            sqlite3_close(handle)
            db = nil
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    /// Brings a ledger made by older code up to `schemaVersion`, one step at a time, each
    /// step with its new version number in one transaction.
    private func migrate() throws {
        let version = Int(try query("PRAGMA user_version", []) { $0.int(0) }.first ?? 0)
        guard version < Self.migrations.count else { return }
        for step in version..<Self.migrations.count {
            try exec("BEGIN IMMEDIATE")
            do {
                try exec(Self.migrations[step])
                try exec("PRAGMA user_version = \(step + 1)")
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    // MARK: Scanning

    /// Upserts the items from one source's scan, stored under `scope` (the source's scope).
    /// Items of that scope that are not in the scan are marked removed at the source; an item
    /// that reappears stops being removed. Other sources' items are untouched.
    /// Items are keyed by id and kind, so ids must be unique across sources of the same kind.
    public func recordScan(_ items: [SourceItem], scope: String, at date: Date) throws {
        try queue.sync {
            try exec("BEGIN IMMEDIATE")
            do {
                let upsert = try prepare("""
                    INSERT INTO items(id, kind, scope, name, grp, date, size, fingerprint, last_seen, removed_at)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
                    ON CONFLICT(id, kind) DO UPDATE SET scope = excluded.scope, name = excluded.name, grp = excluded.grp,
                        date = excluded.date, size = excluded.size, fingerprint = excluded.fingerprint,
                        last_seen = excluded.last_seen, removed_at = NULL
                    """, [])
                defer { sqlite3_finalize(upsert) }
                for item in items {
                    try bind(upsert, [.text(item.id), .text(item.kind.rawValue), .text(scope), .text(item.name),
                                      item.group.map(Bind.text) ?? .null, .real(item.date.timeIntervalSince1970),
                                      .int(item.size), .text(item.fingerprint), .real(date.timeIntervalSince1970)])
                    guard sqlite3_step(upsert) == SQLITE_DONE else { throw failure() }
                    sqlite3_reset(upsert)
                }
                try run("""
                    UPDATE items SET removed_at = ?
                    WHERE scope = ? AND last_seen < ? AND removed_at IS NULL
                    """, [.real(date.timeIntervalSince1970), .text(scope), .real(date.timeIntervalSince1970)])
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    // MARK: Copying

    /// Not removed at the source, and either never copied to this destination or copied
    /// with a different fingerprint. Newest first.
    public func pending(for destination: DestinationID, limit: Int) throws -> [SourceItem] {
        try queue.sync {
            try query("""
                SELECT i.id, i.kind, i.scope, i.name, i.grp, i.date, i.size, i.fingerprint
                FROM items i LEFT JOIN copies c
                  ON c.item_id = i.id AND c.kind = i.kind AND c.destination = ?
                WHERE i.removed_at IS NULL AND (c.fingerprint IS NULL OR c.fingerprint != i.fingerprint)
                ORDER BY i.date DESC, i.id
                LIMIT ?
                """, [.text(destination), .int(Int64(limit))]) { row in
                SourceItem(id: row.text(0), kind: ItemKind(rawValue: row.text(1)) ?? .photo,
                           scope: row.text(2), name: row.text(3), group: row.optionalText(4),
                           date: Date(timeIntervalSince1970: row.real(5)), size: row.int(6),
                           fingerprint: row.text(7))
            }
        }
    }

    /// Records a verified copy, which also clears any problem the item had there.
    public func markCopied(_ item: SourceItem, to destination: DestinationID,
                           result: WriteResult, at date: Date) throws {
        try queue.sync {
            try run("""
                INSERT INTO copies(item_id, kind, destination, fingerprint, path, sha256, copied_at, audited_at, audit_ok,
                                   last_error, last_attempt)
                VALUES(?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL, ?7)
                ON CONFLICT(item_id, kind, destination) DO UPDATE SET fingerprint = excluded.fingerprint,
                    path = excluded.path, sha256 = excluded.sha256, copied_at = excluded.copied_at,
                    audited_at = NULL, audit_ok = NULL, last_error = NULL, last_attempt = excluded.last_attempt
                """, [.text(item.id), .text(item.kind.rawValue), .text(destination), .text(item.fingerprint),
                      .text(result.relativePath), .text(result.sha256), .real(date.timeIntervalSince1970)])
        }
    }

    /// Records why the item could not be copied to this destination. A copy already there
    /// (of an older version) is kept as it is; the item stays pending.
    public func recordProblem(_ item: SourceItem, for destination: DestinationID,
                              reason: String, at date: Date) throws {
        try queue.sync {
            try run("""
                INSERT INTO copies(item_id, kind, destination, fingerprint, path, sha256, copied_at, last_error, last_attempt)
                VALUES(?, ?, ?, NULL, '', '', 0, ?, ?)
                ON CONFLICT(item_id, kind, destination) DO UPDATE SET
                    last_error = excluded.last_error, last_attempt = excluded.last_attempt
                """, [.text(item.id), .text(item.kind.rawValue), .text(destination), .text(reason),
                      .real(date.timeIntervalSince1970)])
        }
    }

    /// Every item with a problem at this destination, latest first. An item gone from the
    /// source is left out (it will not be copied again), unless its copy failed a check:
    /// that copy may be the only one left.
    public func problems(for destination: DestinationID) throws -> [ItemProblem] {
        try queue.sync {
            try query("""
                SELECT i.name, i.scope, c.last_error, c.last_attempt
                FROM copies c JOIN items i ON c.item_id = i.id AND c.kind = i.kind
                WHERE c.destination = ? AND c.last_error IS NOT NULL AND (i.removed_at IS NULL OR c.audit_ok = 0)
                ORDER BY c.last_attempt DESC, i.name, i.id
                """, [.text(destination)]) { row in
                ItemProblem(name: row.text(0), scope: row.text(1), reason: row.text(2),
                            when: Date(timeIntervalSince1970: row.real(3)))
            }
        }
    }

    /// When the most recent copy to this destination was made, or nil if none was.
    public func lastCopy(for destination: DestinationID) throws -> Date? {
        try queue.sync {
            try query("SELECT MAX(copied_at) FROM copies WHERE destination = ? AND sha256 != ''", [.text(destination)]) {
                $0.optionalReal(0).map(Date.init(timeIntervalSince1970:))
            }.first ?? nil
        }
    }

    // MARK: Paths

    public func assignedPath(for itemID: String, kind: ItemKind) throws -> String? {
        try queue.sync {
            try query("SELECT path FROM paths WHERE item_id = ? AND kind = ?",
                      [.text(itemID), .text(kind.rawValue)]) { $0.text(0) }.first
        }
    }

    /// Assigned paths whose parent directory is exactly `directory`.
    public func takenPaths(inDirectory directory: String) throws -> Set<String> {
        try queue.sync {
            let prefix = directory.isEmpty ? "" : directory + "/"
            let all = try query("SELECT path FROM paths WHERE path >= ? AND path < ?",
                                [.text(prefix), .text(prefix + "\u{10FFFF}")]) { $0.text(0) }
            // Count UTF-8 bytes, never Characters: the stored text is compared byte for byte.
            let skip = prefix.utf8.count
            return Set(all.filter { !$0.utf8.dropFirst(skip).contains(UInt8(ascii: "/")) })
        }
    }

    /// An item's path is permanent: the first assignment is kept. Throws if another item
    /// already holds the path (compared case-insensitively, as the NAS may be).
    public func assignPath(_ path: String, to itemID: String, kind: ItemKind) throws {
        try queue.sync {
            try run("""
                INSERT INTO paths(item_id, kind, path) VALUES(?, ?, ?)
                ON CONFLICT(item_id, kind) DO NOTHING
                """, [.text(itemID), .text(kind.rawValue), .text(path)])
        }
    }

    // MARK: Auditing

    /// Copies that are believed good, never-audited first, then oldest audit first.
    public func auditCandidates(for destination: DestinationID, limit: Int) throws -> [(relativePath: String, sha256: String)] {
        try queue.sync {
            try query("""
                SELECT path, sha256 FROM copies
                WHERE destination = ? AND fingerprint IS NOT NULL
                ORDER BY audited_at IS NOT NULL, audited_at, copied_at, path
                LIMIT ?
                """, [.text(destination), .int(Int64(limit))]) { (relativePath: $0.text(0), sha256: $0.text(1)) }
        }
    }

    /// Copies that are believed good and due a check: never checked, or last checked
    /// before `cutoff`. Never-checked first, then oldest check first.
    public func auditDue(for destination: DestinationID, before cutoff: Date,
                         limit: Int = Int.max) throws -> [(relativePath: String, sha256: String)] {
        try queue.sync {
            try query("""
                SELECT path, sha256 FROM copies
                WHERE destination = ? AND fingerprint IS NOT NULL AND (audited_at IS NULL OR audited_at < ?)
                ORDER BY audited_at IS NOT NULL, audited_at, copied_at, path
                LIMIT ?
                """, [.text(destination), .real(cutoff.timeIntervalSince1970), .int(Int64(limit))]) {
                (relativePath: $0.text(0), sha256: $0.text(1))
            }
        }
    }

    public func auditDueCount(for destination: DestinationID, before cutoff: Date) throws -> Int {
        try queue.sync {
            Int(try query("""
                SELECT COUNT(*) FROM copies
                WHERE destination = ? AND fingerprint IS NOT NULL AND (audited_at IS NULL OR audited_at < ?)
                """, [.text(destination), .real(cutoff.timeIntervalSince1970)]) { $0.int(0) }.first ?? 0)
        }
    }

    /// A failed audit clears the copied fingerprint, so the item is pending again for
    /// this destination and the next run copies it afresh; `reason` is listed as its
    /// problem until then. A good audit clears a problem an earlier audit left.
    public func markAudited(relativePath: String, for destination: DestinationID, ok: Bool,
                            reason: String? = nil, at date: Date) throws {
        try queue.sync {
            if ok {
                try run("""
                    UPDATE copies SET audited_at = ?, audit_ok = 1,
                        last_error = CASE WHEN audit_ok = 0 THEN NULL ELSE last_error END
                    WHERE destination = ? AND path = ?
                    """, [.real(date.timeIntervalSince1970), .text(destination), .text(relativePath)])
            } else {
                try run("""
                    UPDATE copies SET audited_at = ?1, audit_ok = 0, fingerprint = NULL,
                        last_error = ?2, last_attempt = ?1
                    WHERE destination = ?3 AND path = ?4
                    """, [.real(date.timeIntervalSince1970), .text(reason ?? "Failed its check. Copying it again."),
                          .text(destination), .text(relativePath)])
            }
        }
    }

    /// A copy that could not be read to check it: listed as a problem, but neither counted
    /// as checked nor copied again (the file may be fine), so the next audit tries it again.
    public func markUnreadable(relativePath: String, for destination: DestinationID,
                               reason: String, at date: Date) throws {
        try queue.sync {
            try run("""
                UPDATE copies SET audit_ok = 0, last_error = ?, last_attempt = ?
                WHERE destination = ? AND path = ?
                """, [.text(reason), .real(date.timeIntervalSince1970), .text(destination), .text(relativePath)])
        }
    }

    // MARK: Completeness

    /// Per scope, the items the latest scan saw, and how many of them have a verified copy
    /// of their current version at this destination. Sorted by scope.
    public func scopeCounts(for destination: DestinationID) throws -> [ScopeCount] {
        try queue.sync {
            try query("""
                SELECT i.scope, COUNT(*),
                    COALESCE(SUM(CASE WHEN c.fingerprint = i.fingerprint AND c.sha256 != '' THEN 1 ELSE 0 END), 0)
                FROM items i LEFT JOIN copies c
                  ON c.item_id = i.id AND c.kind = i.kind AND c.destination = ?
                WHERE i.removed_at IS NULL
                GROUP BY i.scope
                ORDER BY i.scope
                """, [.text(destination)]) { ScopeCount(scope: $0.text(0), total: Int($0.int(1)), verified: Int($0.int(2))) }
        }
    }

    /// The stored hash of every file copied to this destination, by path (byte order).
    /// Items gone from the source are included: their copies are still in the archive.
    public func checksums(for destination: DestinationID) throws -> [(relativePath: String, sha256: String)] {
        try queue.sync {
            try query("""
                SELECT path, sha256 FROM copies
                WHERE destination = ? AND sha256 != '' AND path != ''
                ORDER BY path
                """, [.text(destination)]) { (relativePath: $0.text(0), sha256: $0.text(1)) }
        }
    }

    // MARK: Stats

    public func stats(for destination: DestinationID) throws -> LedgerStats {
        try queue.sync {
            let copied = try query("""
                SELECT COUNT(*) FROM copies c JOIN items i
                  ON c.item_id = i.id AND c.kind = i.kind
                WHERE c.destination = ? AND c.fingerprint = i.fingerprint
                """, [.text(destination)]) { $0.int(0) }.first ?? 0
            let pending = try query("""
                SELECT COUNT(*), COALESCE(SUM(i.size), 0)
                FROM items i LEFT JOIN copies c
                  ON c.item_id = i.id AND c.kind = i.kind AND c.destination = ?
                WHERE i.removed_at IS NULL AND (c.fingerprint IS NULL OR c.fingerprint != i.fingerprint)
                """, [.text(destination)]) { ($0.int(0), $0.int(1)) }.first ?? (0, 0)
            let removed = try query("SELECT COUNT(*) FROM items WHERE removed_at IS NOT NULL", []) { $0.int(0) }.first ?? 0
            return LedgerStats(copied: Int(copied), pending: Int(pending.0),
                               pendingBytes: pending.1, removedAtSource: Int(removed))
        }
    }

    // MARK: SQLite plumbing (call only on the queue, or during init)

    private enum Bind {
        case text(String), int(Int64), real(Double), null
    }

    private struct Row {
        let stmt: OpaquePointer
        func text(_ i: Int32) -> String { optionalText(i) ?? "" }
        func optionalText(_ i: Int32) -> String? {
            sqlite3_column_text(stmt, i).map { String(cString: $0) }
        }
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
        func real(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
        func optionalReal(_ i: Int32) -> Double? {
            sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, i)
        }
    }

    private func failure() -> LedgerError {
        .sqlite(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    private func prepare(_ sql: String, _ binds: [Bind]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw failure() }
        do { try bind(stmt, binds) } catch { sqlite3_finalize(stmt); throw error }
        return stmt
    }

    private func bind(_ stmt: OpaquePointer, _ binds: [Bind]) throws {
        for (index, bind) in binds.enumerated() {
            let i = Int32(index + 1)
            let rc: Int32
            switch bind {
            case .text(let s): rc = sqlite3_bind_text(stmt, i, s, -1, transient)
            case .int(let n): rc = sqlite3_bind_int64(stmt, i, n)
            case .real(let d): rc = sqlite3_bind_double(stmt, i, d)
            case .null: rc = sqlite3_bind_null(stmt, i)
            }
            guard rc == SQLITE_OK else { throw failure() }
        }
    }

    private func run(_ sql: String, _ binds: [Bind]) throws {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
    }

    private func query<T>(_ sql: String, _ binds: [Bind], _ map: (Row) -> T) throws -> [T] {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { out.append(map(Row(stmt: stmt))) }
            else if rc == SQLITE_DONE { return out }
            else { throw failure() }
        }
    }
}
