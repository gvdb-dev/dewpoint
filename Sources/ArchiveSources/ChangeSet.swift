/// What a scan of Photos changes does with each asset id the change feed named. Pure, so
/// the rule that nothing is wrongly marked gone can be tested without PhotoKit. Item ids are
/// "<asset id>#<resource type>", so an asset's items are those whose id starts with
/// "<asset id>#".
public enum ChangeSet {
    public struct Plan: Equatable, Sendable {
        /// Assets read again: every changed or deleted one that can still be fetched.
        public var reread: Set<String>
        /// Prefixes whose items not recorded by this scan are gone: each asset read again
        /// that listed at least one file (its items are now exactly those recorded), and
        /// each deleted asset that can't be fetched.
        public var gonePrefixes: Set<String>
        /// Assets left as they are: changed ones that can't be fetched (for the next full
        /// scan to settle), and ones fetched whose files came back empty.
        public var keepAsIs: Set<String>
    }

    /// - Parameters:
    ///   - changed: asset ids the feed says were added or updated.
    ///   - deleted: asset ids the feed says were deleted.
    ///   - fetchable: of those, the ones that can still be fetched.
    ///   - foundWithItems: of those fetched, the ones that listed at least one file.
    public static func plan(changed: Set<String>, deleted: Set<String>, fetchable: Set<String>,
                            foundWithItems: Set<String>) -> Plan {
        let named = changed.union(deleted)
        let reread = named.intersection(fetchable)
        let found = reread.intersection(foundWithItems)
        let reallyDeleted = deleted.subtracting(fetchable)
        return Plan(reread: reread,
                    gonePrefixes: Set(found.union(reallyDeleted).map(prefix)),
                    keepAsIs: named.subtracting(found).subtracting(reallyDeleted))
    }

    /// The prefix of every item of asset `id`.
    public static func prefix(_ id: String) -> String { "\(id)#" }
}
