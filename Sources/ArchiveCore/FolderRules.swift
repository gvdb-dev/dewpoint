import Foundation

/// Rules for the folders the user picks.
public enum FolderRules {
    private static let maxNameBytes = 255

    /// The name a newly added folder goes by. It names the folder's `Folders/<name>` in the
    /// archive and its source scope, so it must differ from every name used before, as the
    /// share writes it (made safe) and without case, as the share may compare. Never empty.
    public static func uniqueName(_ proposed: String, taken: [String]) -> String {
        var base = Paths.safeName(proposed)
        if base == "_" && proposed.allSatisfy({ $0 == "." || $0 == " " }) { base = "Folder" }
        let used = Set(taken.map { Paths.safeName($0).lowercased() })
        if !used.contains(base.lowercased()) { return base }
        var n = 2
        while true {
            let suffix = " (\(n))"
            var chars = Array(base)
            while !chars.isEmpty, String(chars).utf8.count + suffix.utf8.count > maxNameBytes { chars.removeLast() }
            let candidate = String(chars) + suffix
            if !used.contains(candidate.lowercased()) { return candidate }
            n += 1
        }
    }

    /// True if one folder is the other or inside it (compared without case, as the disk may
    /// be). A destination inside a source would copy the archive into itself, over and over.
    public static func overlap(_ a: URL, _ b: URL) -> Bool {
        let first = components(a)
        let second = components(b)
        let shorter = min(first.count, second.count)
        return Array(first.prefix(shorter)) == Array(second.prefix(shorter))
    }

    private static func components(_ url: URL) -> [String] {
        url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.filter { $0 != "/" }.map { $0.lowercased() }
    }
}
