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

public enum LedgerError: Error, Equatable, LocalizedError {
    case sqlite(code: Int32, message: String)
    /// The ledger has a schema newer than this code knows: left as it is, unopened.
    case newerVersion

    public var errorDescription: String? {
        switch self {
        case let .sqlite(code, message): return "SQLite error \(code): \(message)"
        case .newerVersion: return "This ledger was made by a newer DewPoint. Update DewPoint."
        }
    }
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// The list, kept on the Mac, of what has been copied to which destination, so a run can
/// resume without rescanning a NAS that is often switched off. Items removed at the source
/// are marked, never forgotten. All access goes through one serial queue.
public final class Ledger: @unchecked Sendable {
    /// The schema this code writes, kept in `PRAGMA user_version`.
    static let schemaVersion = 3
    /// What takes a ledger from version n to n + 1, at index n. Only ever append.
    private static let migrations: [String] = [
        // 1: the last failure per item and destination. A row with an empty sha256 is a
        // failed attempt only, not a copy.
        """
        ALTER TABLE copies ADD COLUMN last_error TEXT;
        ALTER TABLE copies ADD COLUMN last_attempt REAL;
        """,
        // 2: what DewPoint last wrote to each file it makes itself (album lists, SHA256SUMS),
        // so it replaces only its own file in place, and can skip unchanged ones unread.
        """
        CREATE TABLE app_files(
            destination TEXT NOT NULL, path TEXT NOT NULL, sha256 TEXT NOT NULL, size INTEGER NOT NULL,
            PRIMARY KEY(destination, path));
        """,
        // 3: small values kept between runs, such as each source's change token and when
        // it was last scanned in full.
        """
        CREATE TABLE state(key TEXT NOT NULL PRIMARY KEY, value);
        """,
    ]

    private let queue = DispatchQueue(label: "dewpoint.ledger")
    private var db: OpaquePointer?

    /// Pass a file URL, or a URL whose last component is `:memory:` for a throwaway ledger.
    public init(url: URL) throws {
        let location = url.lastPathComponent == ":memory:" ? ":memory:" : url.path
        // Read-only first: closing a read-write connection would checkpoint a newer
        // DewPoint's WAL into its ledger.
        if location != ":memory:", FileManager.default.fileExists(atPath: location),
           let version = Self.userVersion(readOnlyAt: location), version > Self.schemaVersion {
            throw LedgerError.newerVersion
        }
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(location, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(handle)
            throw LedgerError.sqlite(code: rc, message: message)
        }
        db = handle
        do {
            // Before anything is written: a newer DewPoint's ledger is never migrated down.
            let version = try query("PRAGMA user_version", []) { $0.int(0) }.first ?? 0
            guard version <= Self.schemaVersion else { throw LedgerError.newerVersion }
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
            // Only an index, so no new schema version: a ledger with it still opens in 1.0.
            try exec("CREATE INDEX IF NOT EXISTS copies_problems ON copies(destination) WHERE last_error IS NOT NULL")
            // How often each listed problem was tried, and since when. Cleared by triggers when
            // the problem is (copied or dismissed), by an older DewPoint too. An extra table
            // the older one doesn't look at, so no new schema version either.
            try exec("""
                CREATE TABLE IF NOT EXISTS tries(
                    item_id TEXT NOT NULL, kind TEXT NOT NULL, destination TEXT NOT NULL,
                    first_failed REAL NOT NULL, tries INTEGER NOT NULL, needs_user INTEGER NOT NULL,
                    PRIMARY KEY(item_id, kind, destination));
                CREATE TRIGGER IF NOT EXISTS tries_cleared AFTER UPDATE OF last_error ON copies
                WHEN NEW.last_error IS NULL AND OLD.last_error IS NOT NULL
                BEGIN DELETE FROM tries WHERE item_id = OLD.item_id AND kind = OLD.kind
                    AND destination = OLD.destination; END;
                CREATE TRIGGER IF NOT EXISTS tries_deleted AFTER DELETE ON copies
                WHEN OLD.last_error IS NOT NULL
                BEGIN DELETE FROM tries WHERE item_id = OLD.item_id AND kind = OLD.kind
                    AND destination = OLD.destination; END;
                """)
            // Counts, per destination, each change to what SHA256SUMS is made from (a copy's
            // hash or path), so an unchanged file is not built again (see `checksumInputs`).
            // Triggers, so a change made through any code is counted, an older DewPoint's
            // too. Only triggers writing to the state table: a ledger with them opens in 1.0.
            try exec("""
                CREATE TRIGGER IF NOT EXISTS copies_sums_insert AFTER INSERT ON copies
                WHEN NEW.sha256 != '' AND NEW.path != ''
                BEGIN \(Self.countChecksumChange("NEW")) END;
                CREATE TRIGGER IF NOT EXISTS copies_sums_update AFTER UPDATE OF destination, path, sha256 ON copies
                WHEN OLD.destination IS NOT NEW.destination OR OLD.path IS NOT NEW.path OR OLD.sha256 IS NOT NEW.sha256
                BEGIN \(Self.countChecksumChange("OLD")) \(Self.countChecksumChange("NEW")) END;
                CREATE TRIGGER IF NOT EXISTS copies_sums_delete AFTER DELETE ON copies
                BEGIN \(Self.countChecksumChange("OLD")) END;
                """)
        } catch {
            sqlite3_close(handle)
            db = nil
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    /// The statement, in a trigger on copies, that counts a change at the destination of
    /// the `row` (NEW or OLD).
    private static func countChecksumChange(_ row: String) -> String {
        """
        INSERT INTO state(key, value) VALUES('checksumInputs:' || \(row).destination, 1)
            ON CONFLICT(key) DO UPDATE SET value = value + 1;
        """
    }

    /// Brings a ledger made by older code up to `schemaVersion`, one step at a time, each
    /// step with its new version number in one transaction.
    ///
    /// The `copies_sums_*` triggers live in the ledger file and write to `state`: a step that
    /// drops, rebuilds or renames `copies` or `state` (or their columns) must drop them first
    /// and let `init` make them again, or every copy write fails, in older builds too.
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

    /// Upserts the items from one source's whole scan, stored under `scope` (the source's scope).
    /// Items of that scope that are not in the scan are marked removed at the source; an item
    /// that reappears stops being removed. Other sources' items are untouched.
    /// Items are keyed by id and kind, so ids must be unique across sources of the same kind.
    public func recordScan(_ items: [SourceItem], scope: String, at date: Date) throws {
        try recordScan(items, scope: scope, isOff: false, at: date)
    }

    /// A source not copied from now: its items count as removed, but not as gone from it.
    public func markSourceOff(scope: String, at date: Date) throws {
        try recordScan([], scope: scope, isOff: true, at: date)
    }

    private func recordScan(_ items: [SourceItem], scope: String, isOff: Bool, at date: Date) throws {
        try queue.sync {
            try exec("BEGIN IMMEDIATE")
            do {
                try upsert(items, scope: scope, at: date)
                try run("""
                    UPDATE items SET removed_at = ?
                    WHERE scope = ? AND last_seen < ? AND removed_at IS NULL
                    """, [.real(date.timeIntervalSince1970), .text(scope), .real(date.timeIntervalSince1970)])
                // What is known now didn't come from the change feed, so the next scan of
                // this scope must be a full one.
                try forgetScanState(scope: scope)
                try run(isOff ? "INSERT OR REPLACE INTO state(key, value) VALUES(?, 1)" : "DELETE FROM state WHERE key = ?",
                        [.text("off:" + scope)])
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    /// Upserts part of a scan, stored under `scope`. Never marks anything removed: that is
    /// left to `finishScan`, once the scan has completed.
    public func recordChunk(_ items: [SourceItem], scope: String, at date: Date) throws {
        guard !items.isEmpty else { return }
        try queue.sync {
            try exec("BEGIN IMMEDIATE")
            do {
                try upsert(items, scope: scope, at: date, onlyChanged: true)
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    /// Ends a scan that completed without error or cancellation: of the items stored under
    /// `scope` and not removed, those whose id is not in `seen` are marked removed at the
    /// source if they are of one of `kinds` (nil: of any kind; a full scan), or if their id
    /// starts with one of `idPrefixes`. Items whose id starts with one of `seenIDPrefixes`
    /// count as seen, so are never marked removed. Nothing else is touched.
    public func finishScan(scope: String, seen: Set<String>, kinds: Set<ItemKind>?,
                           idPrefixes: [String] = [], seenIDPrefixes: [String] = [], at date: Date) throws {
        if let kinds, kinds.isEmpty, idPrefixes.isEmpty { return }
        try queue.sync {
            try exec("BEGIN IMMEDIATE")
            do {
                // A full scan has said which items are there.
                if kinds == nil { try run("DELETE FROM state WHERE key = ?", [.text("off:" + scope)]) }
                try exec("CREATE TEMP TABLE IF NOT EXISTS scan_seen(id TEXT NOT NULL PRIMARY KEY)")
                try exec("DELETE FROM temp.scan_seen")
                let insert = try prepare("INSERT OR IGNORE INTO temp.scan_seen(id) VALUES(?)", [])
                defer { sqlite3_finalize(insert) }
                for id in seen {
                    try bind(insert, [.text(id)])
                    guard sqlite3_step(insert) == SQLITE_DONE else { throw failure() }
                    sqlite3_reset(insert)
                }
                // The id range statements below run once per changed asset, so each must look
                // up its range in the primary key, not walk the whole scope. Without the unary
                // `+` (which keeps a term from choosing an index, and changes nothing else)
                // SQLite picks items_scope or items_pending and reads every item of the scope
                // each time: minutes after a big Photos import, with the ledger locked.
                for prefix in seenIDPrefixes where !prefix.isEmpty {
                    try run("INSERT OR IGNORE INTO temp.scan_seen(id) SELECT id FROM items WHERE +scope = ? AND id >= ? AND id < ?",
                            [.text(scope), .text(prefix), .text(prefix + "\u{10FFFF}")])
                }
                let removedAt = Bind.real(date.timeIntervalSince1970)
                let unseen = "scope = ? AND removed_at IS NULL AND id NOT IN (SELECT id FROM temp.scan_seen)"
                if let kinds {
                    let sorted = kinds.map(\.rawValue).sorted()
                    if !sorted.isEmpty {
                        let marks = Array(repeating: "?", count: sorted.count).joined(separator: ", ")
                        try run("UPDATE items SET removed_at = ? WHERE \(unseen) AND kind IN (\(marks))",
                                [removedAt, .text(scope)] + sorted.map(Bind.text))
                    }
                } else {
                    try run("UPDATE items SET removed_at = ? WHERE \(unseen)", [removedAt, .text(scope)])
                }
                let unseenInRange = "+scope = ? AND +removed_at IS NULL AND id NOT IN (SELECT id FROM temp.scan_seen)"
                for prefix in idPrefixes where !prefix.isEmpty {
                    try run("UPDATE items SET removed_at = ? WHERE \(unseenInRange) AND id >= ? AND id < ?",
                            [removedAt, .text(scope), .text(prefix), .text(prefix + "\u{10FFFF}")])
                }
                try exec("DELETE FROM temp.scan_seen")
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    /// With `onlyChanged`, an item already stored exactly as given (and not marked removed)
    /// is left as it is, `last_seen` included. iCloud Drive and chosen folders have no change
    /// feed, so each run hands over every file, and rewriting every row each hour wrote the
    /// whole scope to disk for nothing. Nothing reads `last_seen` but `recordScan`, which
    /// writes every row; what a chunked scan saw is kept by `ScanRecorder` for `finishScan`.
    private func upsert(_ items: [SourceItem], scope: String, at date: Date, onlyChanged: Bool = false) throws {
        let changed = onlyChanged ? """
            WHERE items.scope IS NOT excluded.scope OR items.name IS NOT excluded.name
                OR items.grp IS NOT excluded.grp OR items.date IS NOT excluded.date
                OR items.size IS NOT excluded.size OR items.fingerprint IS NOT excluded.fingerprint
                OR items.removed_at IS NOT NULL
            """ : ""
        let upsert = try prepare("""
            INSERT INTO items(id, kind, scope, name, grp, date, size, fingerprint, last_seen, removed_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
            ON CONFLICT(id, kind) DO UPDATE SET scope = excluded.scope, name = excluded.name, grp = excluded.grp,
                date = excluded.date, size = excluded.size, fingerprint = excluded.fingerprint,
                last_seen = excluded.last_seen, removed_at = NULL
            \(changed)
            """, [])
        defer { sqlite3_finalize(upsert) }
        for item in items {
            try bind(upsert, [.text(item.id), .text(item.kind.rawValue), .text(scope), .text(item.name),
                              item.group.map(Bind.text) ?? .null, .real(item.date.timeIntervalSince1970),
                              .int(item.size), .text(item.fingerprint), .real(date.timeIntervalSince1970)])
            guard sqlite3_step(upsert) == SQLITE_DONE else { throw failure() }
            sqlite3_reset(upsert)
        }
    }

    // MARK: Scan state

    /// What a scope's last scans left: the change token to ask for changes since, and when
    /// the last full scan started. Both nil until a full scan of it completes.
    public func scanState(scope: String) throws -> (changeToken: Data?, lastFullScan: Date?) {
        try queue.sync {
            let token = try query("SELECT value FROM state WHERE key = ?", [.text("changeToken:" + scope)]) {
                $0.blob(0)
            }.first ?? nil
            let date = try query("SELECT value FROM state WHERE key = ?", [.text("lastFullScan:" + scope)]) {
                $0.optionalReal(0)
            }.first ?? nil
            return (changeToken: token, lastFullScan: date.map(Date.init(timeIntervalSince1970:)))
        }
    }

    /// Items of `scope` not marked removed at the source.
    public func liveItemCount(scope: String) throws -> Int {
        try queue.sync {
            Int(try query("SELECT COUNT(*) FROM items WHERE scope = ? AND removed_at IS NULL",
                          [.text(scope)]) { $0.int(0) }.first ?? 0)
        }
    }

    /// Keeps the token taken before a scan of `scope` that completed and, for a full scan,
    /// when it started. A nil token is forgotten, so the next scan is a full one.
    public func recordScanState(scope: String, changeToken: Data?, fullScanStarted: Date?) throws {
        try queue.sync {
            try exec("BEGIN IMMEDIATE")
            do {
                if let changeToken {
                    try run("INSERT INTO state(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                            [.text("changeToken:" + scope), .blob(changeToken)])
                } else {
                    try run("DELETE FROM state WHERE key = ?", [.text("changeToken:" + scope)])
                }
                if let fullScanStarted {
                    try run("INSERT INTO state(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                            [.text("lastFullScan:" + scope), .real(fullScanStarted.timeIntervalSince1970)])
                }
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    /// Call only on the queue, inside a transaction.
    private func forgetScanState(scope: String) throws {
        try run("DELETE FROM state WHERE key IN (?, ?)", [.text("changeToken:" + scope), .text("lastFullScan:" + scope)])
    }

    // MARK: Copying

    /// Not removed at the source, and either never copied to this destination or copied
    /// with a different fingerprint. Newest first; with `problemsLast`, items with a problem
    /// here come after the rest, so a few that always fail don't hold up the others. Items
    /// of the scopes in `excluding` are left out (sources that can't be read just now).
    public func pending(for destination: DestinationID, limit: Int,
                        excluding scopes: Set<String> = [], problemsLast: Bool = true) throws -> [SourceItem] {
        try queue.sync {
            let sorted = scopes.sorted()
            let marks = Array(repeating: "?", count: sorted.count).joined(separator: ", ")
            let notIn = sorted.isEmpty ? "" : "AND i.scope NOT IN (\(marks))"
            func row(_ row: Row) -> SourceItem {
                SourceItem(id: row.text(0), kind: ItemKind(rawValue: row.text(1)) ?? .photo,
                           scope: row.text(2), name: row.text(3), group: row.optionalText(4),
                           date: Date(timeIntervalSince1970: row.real(5)), size: row.int(6),
                           fingerprint: row.text(7))
            }
            // Walks the items_pending index newest first and stops at the limit.
            let first = try query("""
                SELECT i.id, i.kind, i.scope, i.name, i.grp, i.date, i.size, i.fingerprint
                FROM items i LEFT JOIN copies c
                  ON c.item_id = i.id AND c.kind = i.kind AND c.destination = ?
                WHERE i.removed_at IS NULL AND (c.fingerprint IS NULL OR c.fingerprint != i.fingerprint)
                  \(problemsLast ? "AND c.last_error IS NULL" : "") \(notIn)
                ORDER BY i.date DESC, i.id
                LIMIT ?
                """, [.text(destination)] + sorted.map(Bind.text) + [.int(Int64(limit))], row)
            guard problemsLast, first.count < limit else { return first }
            // Then those with a problem, found through the copies_problems index.
            let rest = try query("""
                SELECT i.id, i.kind, i.scope, i.name, i.grp, i.date, i.size, i.fingerprint
                FROM copies c JOIN items i ON c.item_id = i.id AND c.kind = i.kind
                WHERE c.destination = ? AND c.last_error IS NOT NULL
                  AND i.removed_at IS NULL AND (c.fingerprint IS NULL OR c.fingerprint != i.fingerprint)
                  \(notIn)
                ORDER BY i.date DESC, i.id
                LIMIT ?
                """, [.text(destination)] + sorted.map(Bind.text) + [.int(Int64(limit - first.count))], row)
            return first + rest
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
    /// (of an older version) is kept as it is; the item stays pending. `needsUser`: trying
    /// again won't help until the user does something (see `attention`).
    public func recordProblem(_ item: SourceItem, for destination: DestinationID,
                              reason: String, needsUser: Bool = false, at date: Date) throws {
        try queue.sync {
            try exec("BEGIN IMMEDIATE")
            do {
                let key: [Bind] = [.text(item.id), .text(item.kind.rawValue), .text(destination)]
                try run("""
                    INSERT INTO copies(item_id, kind, destination, fingerprint, path, sha256, copied_at, last_error, last_attempt)
                    VALUES(?, ?, ?, NULL, '', '', 0, ?, ?)
                    ON CONFLICT(item_id, kind, destination) DO UPDATE SET
                        last_error = excluded.last_error, last_attempt = excluded.last_attempt
                    """, key + [.text(reason), .real(date.timeIntervalSince1970)])
                try run("""
                    INSERT INTO tries(item_id, kind, destination, first_failed, tries, needs_user)
                    VALUES(?, ?, ?, ?, 1, ?)
                    ON CONFLICT(item_id, kind, destination) DO UPDATE SET
                        tries = tries + 1, needs_user = excluded.needs_user
                    """, key + [.real(date.timeIntervalSince1970), .int(needsUser ? 1 : 0)])
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    /// A failed item is tried again on every run, so it needs a look only once it has failed
    /// this many times, over at least this long.
    static let quietTries = 3
    static let quietTime: TimeInterval = 86_400

    /// Whether an item's recorded problem (copies `c`, items `i`) still is one. Not once the
    /// version that failed no longer exists (the edit was undone, or the item is gone from its
    /// source) and an earlier one is safe at the destination: there is nothing left to copy.
    private static let isListed = """
        (c.last_error IS NOT NULL AND (COALESCE(c.audit_ok, 1) = 0 OR c.sha256 = ''
            OR (i.removed_at IS NULL AND c.fingerprint IS NOT i.fingerprint)))
        """
    /// Why a listed problem (with its tries `t`) needs a look: an `ItemProblem.Attention`, 0
    /// if it is only tried again. A source that was off marked its items removed, so until
    /// its next scan it isn't known which are really gone.
    private static let attention = """
        (CASE WHEN COALESCE(c.audit_ok, 1) = 0 THEN \(ItemProblem.Attention.badCopy.rawValue)
            WHEN i.removed_at IS NOT NULL AND NOT EXISTS (SELECT 1 FROM state WHERE key = 'off:' || i.scope)
                THEN \(ItemProblem.Attention.gone.rawValue)
            WHEN t.needs_user = 1 THEN \(ItemProblem.Attention.needsUser.rawValue)
            WHEN t.tries >= \(quietTries) AND c.last_attempt - t.first_failed >= \(Int(quietTime))
                THEN \(ItemProblem.Attention.keepsFailing.rawValue)
            ELSE \(ItemProblem.Attention.none.rawValue) END)
        """
    private static let joinTries =
        "LEFT JOIN tries t ON t.item_id = c.item_id AND t.kind = c.kind AND t.destination = c.destination"

    /// Every item with a problem at this destination, latest first. Items gone from the
    /// source stay listed (what never got copied is what the user must see) until a copy
    /// succeeds or the user dismisses the problem.
    public func problems(for destination: DestinationID) throws -> [ItemProblem] {
        try queue.sync {
            try query("""
                SELECT i.name, i.scope, c.last_error, c.last_attempt, c.item_id, c.kind, i.removed_at IS NULL,
                    \(Self.attention)
                FROM copies c JOIN items i ON c.item_id = i.id AND c.kind = i.kind
                \(Self.joinTries)
                WHERE c.destination = ? AND c.last_error IS NOT NULL AND \(Self.isListed)
                ORDER BY c.last_attempt DESC, i.name, i.id
                """, [.text(destination)]) { row in
                ItemProblem(name: row.text(0), scope: row.text(1), reason: row.text(2),
                            when: Date(timeIntervalSince1970: row.real(3)),
                            itemID: row.text(4), kind: ItemKind(rawValue: row.text(5)) ?? .photo,
                            inSource: row.int(6) != 0, attention: ItemProblem.Attention(rawValue: Int(row.int(7))) ?? .none)
            }
        }
    }

    public func problemCount(for destination: DestinationID) throws -> Int {
        try queue.sync {
            Int(try query("""
                SELECT COUNT(*) FROM copies c JOIN items i ON c.item_id = i.id AND c.kind = i.kind
                WHERE c.destination = ? AND c.last_error IS NOT NULL AND \(Self.isListed)
                """, [.text(destination)]) { $0.int(0) }.first ?? 0)
        }
    }

    /// Problems at this destination by the scope of their item's source.
    public func problemCountsByScope(for destination: DestinationID) throws -> [String: Int] {
        try queue.sync {
            let rows = try query("""
                SELECT i.scope, COUNT(*)
                FROM copies c JOIN items i ON c.item_id = i.id AND c.kind = i.kind
                WHERE c.destination = ? AND c.last_error IS NOT NULL AND \(Self.isListed)
                GROUP BY i.scope
                """, [.text(destination)]) { (scope: $0.text(0), count: Int($0.int(1))) }
            return Dictionary(uniqueKeysWithValues: rows.map { ($0.scope, $0.count) })
        }
    }

    /// Of those, the ones that need a look; the rest are only tried again. Scopes with none
    /// are left out.
    public func needsLookCountsByScope(for destination: DestinationID) throws -> [String: Int] {
        try queue.sync {
            let rows = try query("""
                SELECT i.scope, COUNT(*)
                FROM copies c JOIN items i ON c.item_id = i.id AND c.kind = i.kind
                \(Self.joinTries)
                WHERE c.destination = ? AND c.last_error IS NOT NULL AND \(Self.isListed)
                  AND \(Self.attention) != \(ItemProblem.Attention.none.rawValue)
                GROUP BY i.scope
                """, [.text(destination)]) { (scope: $0.text(0), count: Int($0.int(1))) }
            return Dictionary(uniqueKeysWithValues: rows.map { ($0.scope, $0.count) })
        }
    }

    /// The user has seen the problem. It comes back if the item fails again, its tries
    /// counted from the start.
    public func dismissProblem(_ problem: ItemProblem, for destination: DestinationID) throws {
        try queue.sync {
            try run("""
                UPDATE copies SET last_error = NULL
                WHERE item_id = ? AND kind = ? AND destination = ?
                """, [.text(problem.itemID), .text(problem.kind.rawValue), .text(destination)])
        }
    }

    /// When the most recent copy to this destination was made, or nil if none was.
    /// Dismisses many problems at once, in one transaction.
    public func dismissProblems(_ problems: [ItemProblem], for destination: DestinationID) throws {
        try queue.sync {
            try exec("BEGIN IMMEDIATE")
            do {
                for problem in problems {
                    try run("""
                        UPDATE copies SET last_error = NULL
                        WHERE item_id = ? AND kind = ? AND destination = ?
                        """, [.text(problem.itemID), .text(problem.kind.rawValue), .text(destination)])
                }
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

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

    /// Where the item's copy at this destination is, if it has one there (of any version).
    public func copiedPath(for itemID: String, kind: ItemKind, destination: DestinationID) throws -> String? {
        try queue.sync {
            try query("""
                SELECT path FROM copies
                WHERE item_id = ? AND kind = ? AND destination = ? AND sha256 != '' AND path != ''
                """, [.text(itemID), .text(kind.rawValue), .text(destination)]) { $0.text(0) }.first
        }
    }

    /// `copiedPath` for many items at once, by item id: those with no copy here are left
    /// out. One query for all of them (an album list of a big library asked one per photo).
    public func copiedPaths(for itemIDs: some Sequence<String>, kind: ItemKind,
                            destination: DestinationID) throws -> [String: String] {
        // The ids go in as one JSON array, which SQLite reads as rows: much faster than a
        // statement per id. CROSS JOIN keeps the ids the outer loop, so each is looked up in
        // the primary key; the other way round reads every copy once per id.
        let ids = String(decoding: try JSONEncoder().encode(Array(itemIDs)), as: UTF8.self)
        return try queue.sync {
            let rows = try query("""
                SELECT c.item_id, c.path FROM json_each(?) w CROSS JOIN copies c
                  ON c.item_id = w.value AND c.kind = ? AND c.destination = ?
                WHERE c.sha256 != '' AND c.path != ''
                """, [.text(ids), .text(kind.rawValue), .text(destination)]) { (id: $0.text(0), path: $0.text(1)) }
            return Dictionary(rows, uniquingKeysWith: { first, _ in first })
        }
    }

    /// Assigned paths whose parent directory is exactly `directory`.
    public func takenPaths(inDirectory directory: String) throws -> Set<String> {
        try queue.sync { try takenPathsOnQueue(inDirectory: directory) }
    }

    private func takenPathsOnQueue(inDirectory directory: String) throws -> Set<String> {
        let prefix = directory.isEmpty ? "" : directory + "/"
        let all = try query("SELECT path FROM paths WHERE path >= ? AND path < ?",
                            [.text(prefix), .text(prefix + "\u{10FFFF}")]) { $0.text(0) }
        // Count UTF-8 bytes, never Characters: the stored text is compared byte for byte.
        let skip = prefix.utf8.count
        return Set(all.filter { !$0.utf8.dropFirst(skip).contains(UInt8(ascii: "/")) })
    }

    /// `path` if no item holds it, otherwise the first free numbered name after it
    /// ("name (2).ext" and so on). Compared case-insensitively, as the NAS may be, with
    /// the paths given out in the same folder.
    public func freePath(_ path: String) throws -> String {
        try queue.sync {
            let slash = path.lastIndex(of: "/")
            let directory = slash.map { String(path[..<$0]) } ?? ""
            let leaf = slash.map { path[path.index(after: $0)...] } ?? path[...]
            // A plain ASCII name is looked up on its own in paths_unique, whose NOCASE folds
            // the same letters lowercased() folds in such a name. Reading the whole folder for
            // each new file instead made 20,000 new files in one folder take minutes.
            if leaf.utf8.allSatisfy({ $0 < 0x80 }) {
                return try Paths.deduplicated(path) { candidate in
                    try !query("SELECT 1 FROM paths WHERE path = ? COLLATE NOCASE LIMIT 1",
                               [.text(candidate)]) { $0.int(0) }.isEmpty
                }
            }
            // Any other name is compared as Swift compares it (the case of every letter, and
            // accents composed or not), which SQLite can't do, so the folder is read.
            return Paths.deduplicated(path, taken: try takenPathsOnQueue(inDirectory: directory))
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

    /// Whether the item copied to `relativePath` at this destination is no longer in its source.
    public func isRemovedAtSource(relativePath: String, for destination: DestinationID) throws -> Bool {
        try queue.sync {
            try query("""
                SELECT 1 FROM copies c JOIN items i ON c.item_id = i.id AND c.kind = i.kind
                WHERE c.destination = ? AND c.path = ? AND i.removed_at IS NOT NULL
                LIMIT 1
                """, [.text(destination), .text(relativePath)]) { $0.int(0) }.isEmpty == false
        }
    }

    /// A few copies believed good, for a quick look that they are still there: the
    /// `newest` copied last (lost first when a NAS goes back to an old snapshot) and
    /// `random` others. No path twice.
    public func spotCheckPaths(for destination: DestinationID, newest: Int, random: Int) throws -> [String] {
        try queue.sync {
            try query("""
                SELECT path FROM (SELECT path FROM copies WHERE destination = ?1 AND fingerprint IS NOT NULL
                                  ORDER BY copied_at DESC LIMIT ?2)
                UNION
                SELECT path FROM (SELECT path FROM copies WHERE destination = ?1 AND fingerprint IS NOT NULL
                                  ORDER BY RANDOM() LIMIT ?3)
                """, [.text(destination), .int(Int64(newest)), .int(Int64(random))]) { $0.text(0) }
        }
    }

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

    /// Copies that are believed good and due a check: last checked, or if never checked
    /// copied (a copy is read back as it is written), before `cutoff`. Oldest first, except
    /// that a copy that could not be read goes by its last attempt, so a few unreadable
    /// files can't hold up all the others.
    public func auditDue(for destination: DestinationID, before cutoff: Date,
                         limit: Int) throws -> [(relativePath: String, sha256: String)] {
        try queue.sync {
            try query("""
                SELECT path, sha256 FROM copies
                WHERE destination = ? AND fingerprint IS NOT NULL AND COALESCE(audited_at, copied_at) < ?
                ORDER BY CASE WHEN audit_ok = 0
                              THEN MAX(COALESCE(audited_at, copied_at), COALESCE(last_attempt, 0))
                              ELSE COALESCE(audited_at, copied_at) END,
                         path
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
                WHERE destination = ? AND fingerprint IS NOT NULL AND COALESCE(audited_at, copied_at) < ?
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

    /// Copies of the current version that the last audit could not read and whose problem
    /// is still listed: not known to be good, so not caught up. A dismissed one counts as good.
    /// Items gone from the source count too: their copy may be the only one left. Only items
    /// of `scopes` (the sources copied now) count, as only their problems are listed: one from
    /// a source that is off could not be dismissed.
    public func unreadableCount(for destination: DestinationID, scopes: Set<String>) throws -> Int {
        try queue.sync {
            let sorted = scopes.sorted()
            let marks = Array(repeating: "?", count: sorted.count).joined(separator: ", ")
            return Int(try query("""
                SELECT COUNT(*) FROM copies c JOIN items i ON c.item_id = i.id AND c.kind = i.kind
                WHERE c.destination = ? AND c.audit_ok = 0 AND c.last_error IS NOT NULL
                  AND c.fingerprint = i.fingerprint AND i.scope IN (\(marks))
                """, [.text(destination)] + sorted.map(Bind.text)) { $0.int(0) }.first ?? 0)
        }
    }

    // MARK: Completeness

    /// Per scope, the items the latest scan saw, and how many of them have a verified copy
    /// of their current version at this destination (one the last audit could not read does
    /// not count until it is read or copied again). Sorted by scope.
    public func scopeCounts(for destination: DestinationID) throws -> [ScopeCount] {
        try queue.sync {
            try query("""
                SELECT i.scope, COUNT(*),
                    COALESCE(SUM(CASE WHEN c.fingerprint = i.fingerprint AND c.sha256 != ''
                                      AND COALESCE(c.audit_ok, 1) != 0 THEN 1 ELSE 0 END), 0)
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

    /// Goes up with every change to what `checksums(for:)` returns for this destination (a
    /// copy's hash or path added, changed or removed), counted by triggers on copies. Equal
    /// values mean the same list.
    public func checksumInputs(for destination: DestinationID) throws -> Int64 {
        try queue.sync {
            try query("SELECT value FROM state WHERE key = ?", [.text("checksumInputs:" + destination)]) {
                $0.int(0)
            }.first ?? 0
        }
    }

    /// The `checksumInputs` that the SHA256SUMS last written at this destination was made
    /// at, or nil if none is on record.
    public func checksumsWritten(for destination: DestinationID) throws -> Int64? {
        try queue.sync {
            try query("SELECT value FROM state WHERE key = ?", [.text("checksumsWritten:" + destination)]) {
                $0.int(0)
            }.first
        }
    }

    public func recordChecksumsWritten(for destination: DestinationID, inputs: Int64) throws {
        try queue.sync {
            try run("INSERT INTO state(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    [.text("checksumsWritten:" + destination), .int(inputs)])
        }
    }

    // MARK: Files DewPoint makes

    /// What DewPoint last wrote at `relativePath` on this destination, if anything.
    public func appFile(for destination: DestinationID, path relativePath: String) throws -> (sha256: String, size: Int64)? {
        try queue.sync {
            try query("SELECT sha256, size FROM app_files WHERE destination = ? AND path = ?",
                      [.text(destination), .text(relativePath)]) { (sha256: $0.text(0), size: $0.int(1)) }.first
        }
    }

    public func recordAppFile(for destination: DestinationID, path relativePath: String,
                              sha256: String, size: Int64) throws {
        try queue.sync {
            try run("""
                INSERT INTO app_files(destination, path, sha256, size) VALUES(?, ?, ?, ?)
                ON CONFLICT(destination, path) DO UPDATE SET sha256 = excluded.sha256, size = excluded.size
                """, [.text(destination), .text(relativePath), .text(sha256), .int(size)])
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

    // MARK: Backups

    /// Writes a consistent copy of the whole ledger to `url`, which must not exist yet.
    public func backUp(to url: URL) throws {
        try queue.sync {
            try run("VACUUM INTO ?", [.text(url.path)])
        }
    }

    /// True if the file at `url` opens as SQLite and passes its integrity check. Read only.
    public static func isIntact(_ url: URL) -> Bool {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA integrity_check", -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return false }
        return String(cString: text) == "ok"
    }

    /// The ledger's `user_version`, read through a read-only connection (which never
    /// checkpoints), or nil if it can't be read that way.
    private static func userVersion(readOnlyAt path: String) -> Int64? {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }

    // MARK: SQLite plumbing (call only on the queue, or during init)

    private enum Bind {
        case text(String), int(Int64), real(Double), blob(Data), null
    }

    private struct Row {
        let stmt: OpaquePointer
        func text(_ i: Int32) -> String { optionalText(i) ?? "" }
        func optionalText(_ i: Int32) -> String? {
            sqlite3_column_text(stmt, i).map { String(cString: $0) }
        }
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
        func real(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
        func blob(_ i: Int32) -> Data? {
            guard sqlite3_column_type(stmt, i) == SQLITE_BLOB else { return nil }
            let count = Int(sqlite3_column_bytes(stmt, i))
            guard count > 0, let bytes = sqlite3_column_blob(stmt, i) else { return Data() }
            return Data(bytes: bytes, count: count)
        }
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
            case .blob(let d):
                rc = d.withUnsafeBytes { sqlite3_bind_blob(stmt, i, $0.baseAddress, Int32($0.count), transient) }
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
