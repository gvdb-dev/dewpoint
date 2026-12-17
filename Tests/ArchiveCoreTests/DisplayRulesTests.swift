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
        #expect(DisplayRules.reached(caughtUp))
        #expect(DisplayRules.reached(.copying(remaining: 1, eta: nil)))
        #expect(DisplayRules.reached(.pausedLowDisk(free: 1)))
        #expect(!DisplayRules.reached(.waiting(lastSeen: nil)))
        #expect(!DisplayRules.reached(.checking))
        #expect(!DisplayRules.reached(attention))
        #expect(!DisplayRules.reached(nil))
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
