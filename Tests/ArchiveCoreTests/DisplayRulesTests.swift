import Foundation
import Testing
@testable import ArchiveCore

@Suite struct DisplayRulesTests {
    let now = utc("2026-12-17T09:00:00Z")
    let seen = utc("2026-12-16T09:00:00Z")
    let caughtUp = ArchiveStatus.caughtUp(lastCopy: nil)
    let attention = ArchiveStatus.needsAttention("Photos access is off. Turn it on in System Settings.")

    func shown(_ engine: ArchiveStatus?, _ presence: Presence?, _ phase: RunPhase = .idle) -> ArchiveStatus? {
        DisplayRules.status(engine: engine, presence: presence, phase: phase, destinationName: "Synology", lastSeen: seen)
    }

    // MARK: What is shown

    @Test func presentShowsTheEngine() {
        #expect(shown(caughtUp, .present) == caughtUp)
        #expect(shown(.copying(remaining: 3, eta: nil), .present) == .copying(remaining: 3, eta: nil))
        #expect(shown(nil, .present) == nil)
        #expect(shown(caughtUp, nil) == caughtUp)
    }

    @Test func awayIsNeverAnOldCaughtUp() {
        #expect(shown(caughtUp, .away) == .waiting(lastSeen: seen))
        #expect(shown(.copying(remaining: 3, eta: nil), .away) == .waiting(lastSeen: seen))
        #expect(shown(nil, .away) == .waiting(lastSeen: seen))
        #expect(shown(.waiting(lastSeen: nil), .away) == .waiting(lastSeen: nil))
        #expect(shown(attention, .away) == attention)
    }

    @Test func aFolderToChooseAgainNeedsAttention() {
        let text = ArchiveStatus.needsAttention("Choose the folder on Synology again")
        #expect(shown(caughtUp, .problem(.stale)) == text)
        #expect(shown(nil, .problem(.accessDenied)) == text)
    }

    @Test func scanningIsCheckingNotCaughtUp() {
        #expect(shown(caughtUp, .present, .scanning) == .checking)
        #expect(shown(caughtUp, .away, .scanning) == .checking)
        #expect(shown(nil, nil, .scanning) == .checking)
        #expect(shown(attention, .present, .scanning) == attention)
    }

    @Test func laterInARunTheEngineIsFreshest() {
        #expect(shown(.copying(remaining: 3, eta: nil), .away, .copying) == .copying(remaining: 3, eta: nil))
        #expect(shown(caughtUp, .problem(.stale), .copying) == caughtUp)
        #expect(shown(nil, .present, .copying) == .checking)
    }

    @Test func checkingLeftFromAStoppedRunIsUnknown() {
        #expect(shown(.checking, .present) == nil)
        #expect(shown(.checking, .away) == .waiting(lastSeen: seen))
    }

    @Test func presenceFromTheEngine() {
        #expect(DisplayRules.presence(from: .waiting(lastSeen: nil)) == .away)
        #expect(DisplayRules.presence(from: caughtUp) == .present)
        #expect(DisplayRules.presence(from: .copying(remaining: 1, eta: nil)) == .present)
        #expect(DisplayRules.presence(from: .pausedLowDisk(free: 1)) == .present)
        #expect(DisplayRules.presence(from: .checking) == nil)
        #expect(DisplayRules.presence(from: attention) == nil)
        #expect(DisplayRules.presence(from: nil) == nil)
    }

    @Test func reachedMeansTheRunGotThere() {
        let started = now.addingTimeInterval(-300)
        #expect(DisplayRules.reached(lastSeen: now, runStarted: started))
        #expect(DisplayRules.reached(lastSeen: started, runStarted: started))
        // Seen only before this run: it didn't get there this time.
        #expect(!DisplayRules.reached(lastSeen: started.addingTimeInterval(-1), runStarted: started))
        #expect(!DisplayRules.reached(lastSeen: nil, runStarted: started))
    }

    @Test func reachedEvenUnderASourceProblem() async throws {
        // The engine shows a source's attention over the destination, yet it got there.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reached-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try Ledger(url: URL(fileURLWithPath: ":memory:"))
        let source = FakeSource(items: [])
        source.scanError.set(SourceError.accessDenied("Photos"))
        let destination = Destination(id: "D", name: "Synology", bookmark: Data())
        let engine = Engine(ledger: ledger, sources: [source], destinations: [destination],
                            resolver: ClosureResolver { .success(root) }, disk: FakeDisk(1 << 40), now: { [now] in now })
        let started = now.addingTimeInterval(-1)
        await engine.scanAll()
        await engine.runOnce(full: false)
        guard case .needsAttention = await engine.statuses["D"] else {
            Issue.record("expected the source's attention"); return
        }
        #expect(DisplayRules.reached(lastSeen: await engine.lastSeen["D"], runStarted: started))
    }

    // MARK: When to look

    @Test func awayIsLookedForEveryMinute() {
        #expect(!DisplayRules.checkDue(presence: .away, lastCheck: now.addingTimeInterval(-30), now: now))
        #expect(DisplayRules.checkDue(presence: .away, lastCheck: now.addingTimeInterval(-60), now: now))
        // The minute timer can fire a moment early.
        #expect(DisplayRules.checkDue(presence: .away, lastCheck: now.addingTimeInterval(-59), now: now))
        #expect(DisplayRules.checkDue(presence: .problem(.stale), lastCheck: now.addingTimeInterval(-60), now: now))
    }

    @Test func presentIsLookedForEveryTenMinutes() {
        // So the NAS's disks can sleep.
        #expect(!DisplayRules.checkDue(presence: .present, lastCheck: now.addingTimeInterval(-60), now: now))
        #expect(!DisplayRules.checkDue(presence: .present, lastCheck: now.addingTimeInterval(-540), now: now))
        #expect(DisplayRules.checkDue(presence: .present, lastCheck: now.addingTimeInterval(-600), now: now))
    }

    @Test func aSlowAwayCheckDoesNotSkipTheNextTick() {
        // A check of a NAS that is off starts at t and times out at t + 10 s. It is stamped
        // with its start, so the minute tick at t + 60 s checks again (not at t + 120 s).
        let started = now
        let tick = started.addingTimeInterval(60)
        #expect(DisplayRules.checkDue(presence: .away, lastCheck: started, now: tick))
        // Stamping the end would have skipped it.
        #expect(!DisplayRules.checkDue(presence: .away, lastCheck: started.addingTimeInterval(10), now: tick))
        // Even with the tick a little early.
        #expect(DisplayRules.checkDue(presence: .away, lastCheck: started, now: started.addingTimeInterval(58)))
    }

    @Test func unknownIsLookedForAtOnce() {
        #expect(DisplayRules.checkDue(presence: nil, lastCheck: now, now: now))
        #expect(DisplayRules.checkDue(presence: .present, lastCheck: nil, now: now))
        // The clock was put back.
        #expect(DisplayRules.checkDue(presence: .present, lastCheck: now.addingTimeInterval(3600), now: now))
    }

    // MARK: When to run

    @Test func appearingStartsARunUnlessManual() {
        #expect(DisplayRules.shouldStartRun(schedule: .hourly, appeared: true, anyPresent: true, lastRun: now, now: now))
        #expect(DisplayRules.shouldStartRun(schedule: .daily(hour: 3, minute: 0), appeared: true, anyPresent: true,
                                            lastRun: now, now: now))
        #expect(!DisplayRules.shouldStartRun(schedule: .manual, appeared: true, anyPresent: true, lastRun: nil, now: now))
    }

    @Test func theScheduleNeedsSomethingThere() {
        let hourAgo = now.addingTimeInterval(-3600)
        #expect(DisplayRules.shouldStartRun(schedule: .hourly, appeared: false, anyPresent: true, lastRun: hourAgo, now: now))
        #expect(!DisplayRules.shouldStartRun(schedule: .hourly, appeared: false, anyPresent: false, lastRun: hourAgo, now: now))
        #expect(!DisplayRules.shouldStartRun(schedule: .hourly, appeared: false, anyPresent: true,
                                             lastRun: now.addingTimeInterval(-60), now: now))
    }
}

@Suite struct AttentionNoticesTests {
    let photos = ArchiveStatus.needsAttention("Photos access is off. Turn it on in System Settings.")
    let stale = ArchiveStatus.needsAttention("Choose the folder on Synology again")

    @Test func eachTextOnce() {
        var notices = AttentionNotices()
        #expect(notices.update(["A": stale], destinations: ["A"]) == [stale.text])
        #expect(notices.update(["A": stale], destinations: ["A"]).isEmpty)
    }

    @Test func aSourceTextAtSeveralDestinationsIsNotifiedOnce() {
        var notices = AttentionNotices()
        #expect(notices.update(["A": photos, "B": photos], destinations: ["A", "B"]) == [photos.text])
    }

    @Test func notKnownForgetsNothing() {
        // The engine was rebuilt: nothing is known until the next run, which must not notify again.
        var notices = AttentionNotices()
        _ = notices.update(["A": stale], destinations: ["A"])
        let unknown: [DestinationID: ArchiveStatus?] = ["A": nil]
        #expect(notices.update(unknown, destinations: ["A"]).isEmpty)
        #expect(notices.update([:], destinations: ["A"]).isEmpty)
        #expect(notices.update(["A": stale], destinations: ["A"]).isEmpty)
    }

    @Test func checkingForgetsNothing() {
        // A rebuild or scan shows "checking" between two showings of the same problem.
        var notices = AttentionNotices()
        #expect(notices.update(["A": stale], destinations: ["A"]) == [stale.text])
        #expect(notices.update(["A": .checking], destinations: ["A"]).isEmpty)
        #expect(notices.update(["A": stale], destinations: ["A"]).isEmpty)
    }

    @Test func aTextThatReturnsIsNotifiedAgain() {
        var notices = AttentionNotices()
        _ = notices.update(["A": stale], destinations: ["A"])
        #expect(notices.update(["A": .caughtUp(lastCopy: nil)], destinations: ["A"]).isEmpty)
        #expect(notices.update(["A": stale], destinations: ["A"]) == [stale.text])
    }

    @Test func aNewTextAtTheSameDestinationIsNotified() {
        var notices = AttentionNotices()
        _ = notices.update(["A": stale], destinations: ["A"])
        #expect(notices.update(["A": photos], destinations: ["A"]) == [photos.text])
    }

    @Test func removedDestinationsAreForgotten() {
        var notices = AttentionNotices()
        _ = notices.update(["A": photos], destinations: ["A"])
        #expect(notices.update(["B": photos], destinations: ["B"]) == [photos.text])
    }
}

@Suite struct ProbeFilesTests {
    let now = utc("2026-12-17T09:00:00Z")
    let name = ".dewpoint-probe-\(UUID().uuidString)"

    @Test func onlyOurOwnOldProbes() {
        #expect(ProbeFiles.isLeftover(name: name, modified: now.addingTimeInterval(-3601), now: now))
        #expect(!ProbeFiles.isLeftover(name: name, modified: now.addingTimeInterval(-60), now: now))
        #expect(!ProbeFiles.isLeftover(name: ".dewpoint-probe-notauuid", modified: .distantPast, now: now))
        #expect(!ProbeFiles.isLeftover(name: "Photos", modified: .distantPast, now: now))
        #expect(!ProbeFiles.isLeftover(name: ".partial-x", modified: .distantPast, now: now))
    }
}

private extension ArchiveStatus {
    var text: String {
        if case .needsAttention(let text) = self { return text }
        return ""
    }
}

@Suite struct PartialFilesTests {
    let now = Date()
    let id = UUID().uuidString

    @Test func onlyOurOwnOldPartials() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("partials-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("Photos/2026/12"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func make(_ path: String, age: TimeInterval) throws {
            let url = root.appendingPathComponent(path)
            try Data("x".utf8).write(to: url)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        let old = ".partial-\(id)-IMG_1.jpg"
        try make(old, age: 7200)
        try make("Photos/2026/12/.partial-\(UUID().uuidString)-IMG_2.jpg", age: 7200)
        let fresh = ".partial-\(UUID().uuidString)-IMG_3.jpg"
        try make(fresh, age: 60)
        try make(".partial-notauuid-IMG_4.jpg", age: 7200)
        try make(".partial-\(id)", age: 7200)
        try make("IMG_5.jpg", age: 7200)
        try make("Photos/.dewpoint-probe-\(id)", age: 7200)
        let lookAlikeDir = ".partial-\(UUID().uuidString)-folder"
        try fm.createDirectory(at: root.appendingPathComponent(lookAlikeDir), withIntermediateDirectories: true)
        try make("\(lookAlikeDir)/.partial-\(UUID().uuidString)-inside.jpg", age: 7200)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent(".partial-\(UUID().uuidString)-link").path,
                                  withDestinationPath: root.appendingPathComponent("IMG_5.jpg").path)

        #expect(PartialFiles.sweep(root: root, now: now) == PartialFiles.Sweep(removed: 3, complete: true))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent(old).path))
        #expect(try fm.contentsOfDirectory(atPath: root.appendingPathComponent(lookAlikeDir).path).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("Photos/2026/12").path).isEmpty)
        #expect(fm.fileExists(atPath: root.appendingPathComponent(fresh).path))
        #expect(fm.fileExists(atPath: root.appendingPathComponent(".partial-notauuid-IMG_4.jpg").path))
        #expect(fm.fileExists(atPath: root.appendingPathComponent(".partial-\(id)").path))
        #expect(fm.fileExists(atPath: root.appendingPathComponent("IMG_5.jpg").path))
        #expect(fm.fileExists(atPath: root.appendingPathComponent(lookAlikeDir).path))
        #expect(fm.fileExists(atPath: root.appendingPathComponent("Photos/.dewpoint-probe-\(id)").path))
    }

    private func treeWithOldPartials() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("partials-\(UUID().uuidString)")
        for dir in ["Photos/2026/12", ".versions/Photos/2026/12", "Drive"] {
            let url = root.appendingPathComponent("\(dir)/.partial-\(UUID().uuidString)-a.jpg")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-7200)], ofItemAtPath: url.path)
        }
        return root
    }

    @Test func oldVersionsAreNotSwept() throws {
        let root = try treeWithOldPartials()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(PartialFiles.sweep(root: root, now: now) == PartialFiles.Sweep(removed: 2, complete: true))
        let kept = try FileManager.default.contentsOfDirectory(
            atPath: root.appendingPathComponent(".versions/Photos/2026/12").path)
        #expect(kept.count == 1)
    }

    @Test func sweepStopsWhenAsked() throws {
        let root = try treeWithOldPartials()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(PartialFiles.sweep(root: root, now: now, shouldStop: { true })
                == PartialFiles.Sweep(removed: 0, complete: false))
    }

    @Test func sweepStopsWhenTheRootGoes() throws {
        let root = try treeWithOldPartials()
        let away = root.deletingLastPathComponent().appendingPathComponent("away-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: away)
        }
        let asked = Locked(0)
        // The share is unmounted as the sweep starts.
        let result = PartialFiles.sweep(root: root, now: now, shouldStop: {
            if asked.update({ n -> Int in n += 1; return n }) == 1 {
                try? FileManager.default.moveItem(at: root, to: away)
            }
            return false
        })
        #expect(result == PartialFiles.Sweep(removed: 0, complete: false))
        #expect(asked.get() == 1)
    }

    @Test func namesMustParse() {
        let old = now.addingTimeInterval(-3601)
        #expect(PartialFiles.isLeftover(name: ".partial-\(id)-a b.jpg", modified: old, now: now))
        #expect(!PartialFiles.isLeftover(name: ".partial-\(id)-a", modified: now.addingTimeInterval(-60), now: now))
        #expect(!PartialFiles.isLeftover(name: ".partial-\(id)_a", modified: old, now: now))
        #expect(!PartialFiles.isLeftover(name: "partial-\(id)-a", modified: old, now: now))
    }

    @Test func sweepCadence() {
        #expect(PartialFiles.sweepDue(lastSweep: nil, now: now))
        #expect(!PartialFiles.sweepDue(lastSweep: now.addingTimeInterval(-600), now: now))
        #expect(!PartialFiles.sweepDue(lastSweep: now.addingTimeInterval(-86399), now: now))
        #expect(PartialFiles.sweepDue(lastSweep: now.addingTimeInterval(-86400), now: now))
        #expect(PartialFiles.sweepDue(lastSweep: now.addingTimeInterval(600), now: now))
    }
}

@Suite struct LateAnswerTests {
    let now = utc("2026-12-17T09:00:00Z")

    @Test func lateAnswerCountsAsThere() {
        #expect(DisplayRules.lateAnswerCountsAsThere(endedPresentAt: now.addingTimeInterval(-1), now: now))
        #expect(DisplayRules.lateAnswerCountsAsThere(endedPresentAt: now.addingTimeInterval(-120), now: now))
        #expect(!DisplayRules.lateAnswerCountsAsThere(endedPresentAt: now.addingTimeInterval(-121), now: now))
        #expect(!DisplayRules.lateAnswerCountsAsThere(endedPresentAt: nil, now: now))
        #expect(!DisplayRules.lateAnswerCountsAsThere(endedPresentAt: now.addingTimeInterval(5), now: now))
    }
}

/// Where the header's Needs a look leads (audit item 18), and what the Problems window
/// and the ring show (item 19).
@Suite struct AttentionFixTests {
    let caughtUp = ArchiveStatus.caughtUp(lastCopy: nil)
    let scopes = ["photos", "drive", "folder:Scans"]

    func fix(_ text: String) -> AttentionFix? {
        DisplayRules.fix(forAttention: text, destinationNames: ["Synology", "Disk"], scopes: scopes)
    }

    @Test func textsWithAFix() {
        #expect(fix(StatusWords.photosAccessOff) == .photosAccess)
        #expect(fix(StatusWords.photosAccessLimited) == .photosAccess)
        #expect(fix(StatusWords.cantRead("Scans")) == .sources)
        #expect(fix(StatusWords.cantRead("iCloud Drive")) == .sources)
        #expect(fix(StatusWords.sourceGone("folder:Scans")) == .sources)
        #expect(fix(StatusWords.chooseAgain("Synology")) == .destinations)
        #expect(fix(StatusWords.cantBeChecked("Synology")) == .destinations)
        // The same words as the presence check uses.
        if case .needsAttention(let text) = DisplayRules.status(engine: nil, presence: .problem(.stale), phase: .idle,
                                                                destinationName: "Synology", lastSeen: nil) {
            #expect(fix(text) == .destinations)
        } else {
            Issue.record("not attention")
        }
    }

    @Test func textsWithNoFix() {
        #expect(fix(StatusWords.checksumsError("disk full")) == nil)
        #expect(fix("Copying to Synology keeps timing out. It answers, but doesn't take files.") == nil)
        #expect(fix("Copies to Synology don't match after writing. The NAS may have a disk problem.") == nil)
        #expect(fix("Couldn't check Scans for new files: no") == nil)
        #expect(fix("Photos isn't handing over files just now: x Trying again at the next run.") == nil)
        // Only whole texts of the destinations and sources set up.
        #expect(fix(StatusWords.chooseAgain("Other NAS")) == nil)
        #expect(fix(StatusWords.cantRead("Letters")) == nil)
        #expect(fix(StatusWords.sourceGone("folder:Letters")) == nil)
        #expect(fix(StatusWords.chooseAgain("Synology") + " now") == nil)
        // An item's own reason is not a source's.
        #expect(fix("Couldn't read it from Photos: x") == nil)
    }

    func header(_ rows: [(DestinationID, ArchiveStatus?, Int)]) -> AttentionFix? {
        DisplayRules.attentionFix(rows.map { (id: $0.0, name: "Disk", status: $0.1, problems: $0.2) }, scopes: scopes)
    }

    @Test func theHeaderLeadsToTheFixFirstThenTheProblems() {
        let access = ArchiveStatus.needsAttention(StatusWords.photosAccessOff)
        let again = ArchiveStatus.needsAttention(StatusWords.chooseAgain("Disk"))
        let timeouts = ArchiveStatus.needsAttention("Copying to Disk keeps timing out. It answers, but doesn't take files.")
        #expect(header([("A", caughtUp, 0), ("B", caughtUp, 2)]) == .problems("B"))
        #expect(header([("A", caughtUp, 2), ("B", access, 0)]) == .photosAccess)
        #expect(header([("A", again, 0), ("B", access, 0)]) == .destinations)
        #expect(header([("A", timeouts, 3)]) == .problems("A"))
        // Nothing to click: the row says what to do.
        #expect(header([("A", timeouts, 0)]) == nil)
        #expect(header([("A", .copiedAllBut(failed: 2, lastCopy: nil), 0)]) == nil)
        #expect(header([("A", nil, 0)]) == nil)
        #expect(header([]) == nil)
    }

    /// Problems from sources that are off are not listed, as they are not counted: their
    /// items are marked removed, like every other count of a source that is off.
    @Test func problemsListedOnlyFromSourcesCopied() {
        func problem(_ id: String, _ scope: String) -> ItemProblem {
            ItemProblem(name: id, scope: scope, reason: "x", when: .distantPast, itemID: id, kind: .photo)
        }
        let all = [problem("1", "photos"), problem("2", "drive"), problem("3", "folder:Scans"), problem("4", "photos")]
        #expect(DisplayRules.listed(all, activeScopes: ["photos", "folder:Scans"]).map(\.itemID) == ["1", "3", "4"])
        #expect(DisplayRules.listed(all, activeScopes: []).isEmpty)
    }

    @Test func nothingToCopyHasNoPercentage() {
        #expect(ScopeCount.completion([]) == nil)
        #expect(ScopeCount.completion([ScopeCount(scope: "photos", total: 0, verified: 0)]) == nil)
        #expect(ScopeCount.completion([ScopeCount(scope: "photos", total: 4, verified: 1),
                                       ScopeCount(scope: "drive", total: 0, verified: 0)]) == 0.25)
        #expect(StatusWords.percent(1) == "100%")
        #expect(StatusWords.percent(0.999) == "99%")
        #expect(StatusWords.percent(0) == "0%")
        #expect(StatusWords.percent(0.5) == "50%")
    }
}
