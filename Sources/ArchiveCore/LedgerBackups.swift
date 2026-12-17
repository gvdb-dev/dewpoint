import Foundation

/// Copies of the ledger kept on the Mac, so a damaged ledger does not mean copying
/// everything again. One is made after a run that ends caught up, at most once a day; the
/// newest three are kept.
public enum LedgerBackups {
    public static let keep = 3
    public static let interval: TimeInterval = 86_400
    private static let prefix = "ledger-"
    private static let suffix = ".sqlite"
    private static let tempPrefix = ".ledger-tmp-"

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// "ledger-2026-12-17-090000.sqlite" (UTC), so names sort by time.
    public static func fileName(at date: Date) -> String {
        let p = utcCalendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "\(prefix)%04d-%02d-%02d-%02d%02d%02d\(suffix)",
                      p.year ?? 0, p.month ?? 0, p.day ?? 0, p.hour ?? 0, p.minute ?? 0, p.second ?? 0)
    }

    /// The backups among `names` beyond the newest `keep`. Other files are never listed.
    public static func toRemove(_ names: [String], keep: Int = keep) -> [String] {
        let backups = names.filter(isBackupName).sorted(by: >)
        return Array(backups.dropFirst(keep))
    }

    /// True if no backup among `names` was made in the `interval` before `date`. A newest
    /// backup dated after `date` (the clock was put back) doesn't count as recent.
    public static func isDue(_ names: [String], at date: Date) -> Bool {
        guard let newest = names.filter(isBackupName).max(), let made = self.date(of: newest),
              made <= date else { return true }
        return date.timeIntervalSince(made) > interval
    }

    /// `backUp`, if one is due (see `isDue`); nil if not.
    @discardableResult
    public static func backUpIfDue(_ ledger: Ledger, into directory: URL, at date: Date) throws -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        guard isDue(names, at: date) else { return nil }
        return try backUp(ledger, into: directory, at: date)
    }

    private static func date(of name: String) -> Date? {
        let digits = name.dropFirst(prefix.count).dropLast(suffix.count).filter(\.isNumber).map { Int(String($0)) ?? 0 }
        guard digits.count == 14 else { return nil }
        func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }
        let parts = DateComponents(year: number(0..<4), month: number(4..<6), day: number(6..<8),
                                   hour: number(8..<10), minute: number(10..<12), second: number(12..<14))
        return utcCalendar.date(from: parts)
    }

    /// Writes a consistent copy of the ledger into `directory` and checks it opens and passes
    /// SQLite's integrity check. Only then are older backups beyond the newest `keep` removed.
    @discardableResult
    public static func backUp(_ ledger: Ledger, into directory: URL, at date: Date) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent("\(tempPrefix)\(UUID().uuidString)\(suffix)")
        defer { removeWithSidecars(temp) }
        try ledger.backUp(to: temp)
        guard Ledger.isIntact(temp) else {
            throw LedgerError.sqlite(code: 11, message: "The ledger backup failed its integrity check")
        }
        let target = directory.appendingPathComponent(fileName(at: date))
        // Same second as the last backup: that one is replaced by this newer one.
        removeWithSidecars(target)
        try fm.moveItem(at: temp, to: target)

        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in toRemove(names) {
            removeWithSidecars(directory.appendingPathComponent(name))
        }
        // Temp files left by a backup that was cut short.
        for name in names where name.hasPrefix(tempPrefix) && name != temp.lastPathComponent {
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
        return target
    }

    private static func isBackupName(_ name: String) -> Bool {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
        let stamp = name.dropFirst(prefix.count).dropLast(suffix.count)
        // yyyy-MM-dd-HHmmss
        return stamp.count == 17 && stamp.allSatisfy { $0.isASCII && ($0.isNumber || $0 == "-") }
    }

    private static func removeWithSidecars(_ url: URL) {
        for extra in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(atPath: url.path + extra)
        }
    }
}
