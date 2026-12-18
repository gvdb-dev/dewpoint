import Foundation

public enum ItemKind: String, Codable, Sendable {
    case photo, sharedPhoto, driveFile, folderFile
}

public struct SourceItem: Hashable, Sendable {
    public var id: String
    public var kind: ItemKind
    /// Which source the item belongs to (see `Source.scope`).
    public var scope: String
    public var name: String
    /// Album name for shared photos, source-relative folder path for files.
    public var group: String?
    /// Capture date for photos, modification date for files.
    public var date: Date
    public var size: Int64
    /// Changes when the content changes.
    public var fingerprint: String

    public init(id: String, kind: ItemKind, scope: String, name: String, group: String?,
                date: Date, size: Int64, fingerprint: String) {
        self.id = id
        self.kind = kind
        self.scope = scope
        self.name = name
        self.group = group
        self.date = date
        self.size = size
        self.fingerprint = fingerprint
    }
}

public enum Paths {
    private static let maxNameBytes = 255
    private static let unsafe: Set<Character> = [":", "?", "*", "\"", "<", ">", "|", "\\", "/"]

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// One path component that is safe on SMB/NTFS shares: no reserved characters,
    /// no trailing dots or spaces, at most 255 UTF-8 bytes with the extension kept.
    public static func safeName(_ name: String) -> String {
        var cleaned = String(name.map { ch -> Character in
            if unsafe.contains(ch) { return "_" }
            if ch.unicodeScalars.contains(where: { $0.value < 32 }) { return "_" }
            return ch
        })
        while let last = cleaned.last, last == "." || last == " " { cleaned.removeLast() }
        if cleaned.isEmpty || cleaned == ".." { return "_" }

        cleaned = fit(cleaned, reserving: 0)
        return cleaned
    }

    public static func relativePath(for item: SourceItem, folderName: String?) -> String {
        let name = safeName(item.name)
        switch item.kind {
        case .photo:
            let parts = utcCalendar.dateComponents([.year, .month], from: item.date)
            let year = String(format: "%04d", parts.year ?? 0)
            let month = String(format: "%02d", parts.month ?? 0)
            return ["Photos", year, month, name].joined(separator: "/")
        case .sharedPhoto:
            return ["Shared Albums", safeName(item.group ?? "Unknown"), name].joined(separator: "/")
        case .driveFile:
            return (["Drive"] + components(of: item.group) + [name]).joined(separator: "/")
        case .folderFile:
            return (["Folders", safeName(folderName ?? "Unknown")] + components(of: item.group) + [name]).joined(separator: "/")
        }
    }

    public static func versionPath(for relativePath: String, at date: Date) -> String {
        let parts = utcCalendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let stamp = String(format: "%04d-%02d-%02d %02d%02d%02d",
                           parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                           parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
        let leaf = relativePath.split(separator: "/").last.map(String.init) ?? relativePath
        let prefix = "\(stamp) "
        return ".versions/\(relativePath)/\(prefix)\(fit(leaf, reserving: prefix.utf8.count))"
    }

    /// Case-insensitive, because the NAS share may be. The numbered name stays within 255 bytes.
    public static func deduplicated(_ path: String, taken: Set<String>) -> String {
        let takenFolded = Set(taken.map { $0.lowercased() })
        return deduplicated(path) { takenFolded.contains($0.lowercased()) }
    }

    /// The first of `path`, "name (2).ext", "name (3).ext" and so on that `isTaken` says is free.
    public static func deduplicated(_ path: String, isTaken: (String) throws -> Bool) rethrows -> String {
        guard try isTaken(path) else { return path }
        let slash = path.lastIndex(of: "/")
        let dir = slash.map { String(path[...$0]) } ?? ""
        let leaf = slash.map { String(path[path.index(after: $0)...]) } ?? path
        let (stem, ext) = split(leaf)
        var n = 2
        while true {
            let suffix = " (\(n))"
            let shortStem = fit(stem, reserving: suffix.utf8.count + ext.utf8.count)
            let candidate = "\(dir)\(shortStem)\(suffix)\(ext)"
            if try !isTaken(candidate) { return candidate }
            n += 1
        }
    }

    private static func components(of group: String?) -> [String] {
        (group ?? "").split(separator: "/").map { safeName(String($0)) }
    }

    /// Truncates the stem (by whole characters, extension kept) so the name plus
    /// `reserved` extra bytes fits in 255 bytes.
    private static func fit(_ leaf: String, reserving reserved: Int) -> String {
        guard leaf.utf8.count + reserved > maxNameBytes else { return leaf }
        let (stem, ext) = split(leaf)
        var chars = Array(stem)
        while !chars.isEmpty, String(chars).utf8.count + ext.utf8.count + reserved > maxNameBytes {
            chars.removeLast()
        }
        return String(chars) + ext
    }

    /// Splits "name.ext" into ("name", ".ext"); a leading dot is not an extension.
    private static func split(_ leaf: String) -> (String, String) {
        guard let dot = leaf.lastIndex(of: "."), dot != leaf.startIndex else { return (leaf, "") }
        return (String(leaf[..<dot]), String(leaf[dot...]))
    }
}
