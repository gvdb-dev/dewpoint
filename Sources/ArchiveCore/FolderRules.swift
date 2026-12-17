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

    /// The path to keep for a folder just picked (it is there now): symlinks resolved, so
    /// later checks can compare paths as text.
    public static func storedPath(for picked: URL) -> String {
        picked.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// True if the folder just picked is a stored folder or inside it, or holds it (compared
    /// without case, as the disk may be). A destination inside a source would copy the
    /// archive into itself, over and over. Only `picked` is resolved (through `resolve`); a
    /// stored path is compared as text and never touched, since it may be on a NAS that is
    /// switched off, and this runs on the main thread.
    public static func overlap(_ picked: URL, storedPath: String,
                               resolve: (URL) -> String = storedPath(for:)) -> Bool {
        let first = components(resolve(picked))
        let second = components(storedPath)
        let shorter = min(first.count, second.count)
        return Array(first.prefix(shorter)) == Array(second.prefix(shorter))
    }

    /// Text only: `standardizingPath` can look at the disk (it resolves symlinks for "..").
    /// Stored paths were resolved when picked, so they hold no "." or "..".
    static func components(_ path: String) -> [String] {
        path.split(separator: "/").filter { $0 != "." }.map { $0.lowercased() }
    }
}
