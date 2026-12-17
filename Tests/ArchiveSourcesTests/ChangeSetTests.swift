import Testing
@testable import ArchiveSources

@Test func plainDeleteIsGone() {
    let plan = ChangeSet.plan(changed: [], deleted: ["a"], fetchable: [], foundWithItems: [])
    #expect(plan == ChangeSet.Plan(reread: [], gonePrefixes: ["a#"], keepAsIs: []))
}

@Test func deletedButFetchableIsReadAgainNotGone() {
    // Found with files: its items are exactly those read again.
    let found = ChangeSet.plan(changed: [], deleted: ["a"], fetchable: ["a"], foundWithItems: ["a"])
    #expect(found == ChangeSet.Plan(reread: ["a"], gonePrefixes: ["a#"], keepAsIs: []))
    // Found without files: left as it is.
    let empty = ChangeSet.plan(changed: [], deleted: ["a"], fetchable: ["a"], foundWithItems: [])
    #expect(empty == ChangeSet.Plan(reread: ["a"], gonePrefixes: [], keepAsIs: ["a"]))
}

@Test func changedButUnfetchableIsLeftAsItIs() {
    let plan = ChangeSet.plan(changed: ["a"], deleted: [], fetchable: [], foundWithItems: [])
    #expect(plan == ChangeSet.Plan(reread: [], gonePrefixes: [], keepAsIs: ["a"]))
}

@Test func changedWithEmptyResourcesIsLeftAsItIs() {
    let plan = ChangeSet.plan(changed: ["a", "b"], deleted: [], fetchable: ["a", "b"], foundWithItems: ["b"])
    #expect(plan == ChangeSet.Plan(reread: ["a", "b"], gonePrefixes: ["b#"], keepAsIs: ["a"]))
}

@Test func idThatIsAPrefixOfAnotherGetsItsOwnPrefix() {
    // "c" deleted, "c2" changed but empty this time: "c#" does not begin any of "c2"'s ids.
    let plan = ChangeSet.plan(changed: ["c2"], deleted: ["c"], fetchable: ["c2"], foundWithItems: [])
    #expect(plan == ChangeSet.Plan(reread: ["c2"], gonePrefixes: ["c#"], keepAsIs: ["c2"]))
    #expect(!"c2#1".hasPrefix(plan.gonePrefixes.first!))
    #expect(plan.gonePrefixes.allSatisfy { $0.hasSuffix("#") })
}

@Test func fetchedOrFoundIdsTheFeedDidNotNameAreIgnored() {
    let plan = ChangeSet.plan(changed: ["a"], deleted: [], fetchable: ["a", "z"], foundWithItems: ["a", "z"])
    #expect(plan == ChangeSet.Plan(reread: ["a"], gonePrefixes: ["a#"], keepAsIs: []))
}
