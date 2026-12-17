import Foundation
import Testing
@testable import ArchiveCore

@Suite struct StatusWordsTests {
    let now = utc("2026-12-17T09:00:00Z")
    func ago(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(-seconds) }

    func words(_ status: ArchiveStatus, lastSeen: Date? = nil) -> String {
        StatusWords.text(status, destination: "Synology", lastSeen: lastSeen, now: now)
    }

    @Test func caughtUp() {
        #expect(words(.caughtUp(lastCopy: nil)) == "Caught up. Safe to switch off.")
        #expect(words(.caughtUp(lastCopy: ago(60))) == "Caught up. Safe to switch off.")
    }

    @Test func checking() {
        #expect(words(.checking) == "Checking for new files\u{2026}")
        #expect(!words(.checking).contains("..."))
    }

    @Test func lastChecked() {
        #expect(StatusWords.lastChecked(ago(5 * 60), now: now) == "Last checked 5 min ago")
        #expect(StatusWords.lastChecked(ago(3), now: now) == "Last checked just now")
        #expect(StatusWords.lastChecked(nil, now: now) == "Not checked yet")
    }

    @Test func checkingIsBusy() {
        #expect(StatusWords.overall([.caughtUp(lastCopy: nil), .checking], hasProblems: false) == .copying)
    }

    @Test func copyingWithCountAndTimeLeft() {
        #expect(words(.copying(remaining: 1_240, eta: 20 * 60)) == "Copying, 1,240 left, about 20 min")
        #expect(words(.copying(remaining: 1_240, eta: nil)) == "Copying, 1,240 left")
        #expect(words(.copying(remaining: 0, eta: nil)) == "Copying")
    }

    @Test func soFarWords() {
        #expect(words(.copying(remaining: 1_240, eta: 20 * 60, soFar: true)) == "Copying, 1,240 left so far, about 20 min")
        #expect(words(.copying(remaining: 1_240, eta: nil, soFar: true)) == "Copying, 1,240 left so far")
        #expect(words(.copying(remaining: 0, eta: nil, soFar: true)) == "Copying")
        #expect(words(.checking) == "Checking for new files\u{2026}")
    }

    @Test func scanDurations() {
        #expect(StatusWords.duration(0.4) == "0 s")
        #expect(StatusWords.duration(40) == "40 s")
        #expect(StatusWords.duration(400) == "6 min 40 s")
        #expect(StatusWords.duration(7_500) == "2 h 5 min")
    }

    @Test func timeLeft() {
        #expect(StatusWords.timeLeft(5) == "about 1 min")
        #expect(StatusWords.timeLeft(19 * 60 + 1) == "about 20 min")
        #expect(StatusWords.timeLeft(59 * 60) == "about 59 min")
        #expect(StatusWords.timeLeft(60 * 60) == "about 1 hour")
        #expect(StatusWords.timeLeft(5 * 3600 + 1200) == "about 5 hours")
        #expect(StatusWords.timeLeft(47 * 3600) == "about 47 hours")
        #expect(StatusWords.timeLeft(3.4 * 86_400) == "about 3 days")
    }

    @Test func waitingSaysWhenLastSeen() {
        #expect(words(.waiting(lastSeen: ago(3 * 86_400 + 100))) == "Waiting for Synology, last seen 3 days ago")
        #expect(words(.waiting(lastSeen: ago(86_400))) == "Waiting for Synology, last seen 1 day ago")
        #expect(words(.waiting(lastSeen: ago(2 * 3600))) == "Waiting for Synology, last seen 2 hours ago")
        #expect(words(.waiting(lastSeen: ago(3600))) == "Waiting for Synology, last seen 1 hour ago")
        #expect(words(.waiting(lastSeen: ago(5 * 60))) == "Waiting for Synology, last seen 5 min ago")
        #expect(words(.waiting(lastSeen: ago(10))) == "Waiting for Synology, last seen just now")
        #expect(words(.waiting(lastSeen: nil)) == "Waiting for Synology, not seen yet")
    }

    @Test func waitingUsesTheLatestOfBothDates() {
        // The engine forgets when it last saw a destination when the app quits; the app remembers.
        #expect(words(.waiting(lastSeen: nil), lastSeen: ago(2 * 86_400)) == "Waiting for Synology, last seen 2 days ago")
        #expect(words(.waiting(lastSeen: ago(3600)), lastSeen: ago(2 * 86_400)) == "Waiting for Synology, last seen 1 hour ago")
        #expect(words(.waiting(lastSeen: ago(2 * 86_400)), lastSeen: ago(3600)) == "Waiting for Synology, last seen 1 hour ago")
    }

    @Test func clockGoneBackwardsIsJustNow() {
        #expect(words(.waiting(lastSeen: now.addingTimeInterval(500))) == "Waiting for Synology, last seen just now")
    }

    @Test func pausedForDisk() {
        #expect(words(.pausedLowDisk(free: 18_400_000_000)) == "Paused: Mac has 18 GB free")
        #expect(words(.pausedLowDisk(free: 400_000_000)) == "Paused: Mac has under 1 GB free")
        #expect(words(.pausedLowDisk(free: -1)) == "Paused: Mac has under 1 GB free")
    }

    @Test func attentionIsShownAsIs() {
        #expect(words(.needsAttention("Choose the folder on Synology again")) == "Choose the folder on Synology again")
    }

    @Test func scopeNames() {
        #expect(StatusWords.scopeName("photos") == "Photos")
        #expect(StatusWords.scopeName("drive") == "iCloud Drive")
        #expect(StatusWords.scopeName("folder:Scans") == "Scans")
        #expect(StatusWords.scopeName("other") == "other")
    }

    @Test func problemCount() {
        #expect(StatusWords.problems(1) == "1 problem")
        #expect(StatusWords.problems(1_204) == "1,204 problems")
    }

    @Test func checksumFile() {
        #expect(StatusWords.checksumsError("No space left") == "Checksum file couldn't be written: No space left")
    }

    @Test func auditDue() {
        #expect(StatusWords.auditDue(1) == "1 copy due a re-check")
        #expect(StatusWords.auditDue(2_500) == "2,500 copies due a re-check")
    }

    // MARK: Menu bar state

    @Test func noDestinationsIsNotSetUp() {
        #expect(StatusWords.overall([], hasProblems: false) == .notSetUp)
    }

    @Test func attentionComesFirst() {
        let all: [ArchiveStatus?] = [.copying(remaining: 3, eta: nil), .needsAttention("x"), .caughtUp(lastCopy: nil)]
        #expect(StatusWords.overall(all, hasProblems: false) == .needsAttention)
    }

    @Test func problemsNeedAttention() {
        #expect(StatusWords.overall([.caughtUp(lastCopy: nil)], hasProblems: true) == .needsAttention)
    }

    @Test func copyingBeforeCaughtUp() {
        #expect(StatusWords.overall([.caughtUp(lastCopy: nil), .copying(remaining: 3, eta: nil)], hasProblems: false) == .copying)
    }

    @Test func caughtUpWhenEveryPresentDestinationIs() {
        #expect(StatusWords.overall([.caughtUp(lastCopy: nil), .waiting(lastSeen: nil)], hasProblems: false) == .caughtUp)
        #expect(StatusWords.overall([.caughtUp(lastCopy: nil)], hasProblems: false) == .caughtUp)
    }

    @Test func lockedDestinationAddsOnlyAttention() {
        let caughtUp: [ArchiveStatus?] = [.caughtUp(lastCopy: nil)]
        let waiting: [ArchiveStatus?] = [.waiting(lastSeen: nil)]
        // Its problems or its own attention show.
        #expect(StatusWords.overall(caughtUp, hasProblems: false, locked: [.caughtUp(lastCopy: nil)],
                                    lockedHasProblems: true) == .needsAttention)
        #expect(StatusWords.overall(caughtUp, hasProblems: false, locked: [.needsAttention("Choose the folder on B again")],
                                    lockedHasProblems: false) == .needsAttention)
        // Anything else changes nothing: its "caught up" never makes the whole caught up,
        // and its checking or being away never holds the whole back.
        #expect(StatusWords.overall(waiting, hasProblems: false, locked: [.caughtUp(lastCopy: nil)],
                                    lockedHasProblems: false) == .waiting)
        #expect(StatusWords.overall(caughtUp, hasProblems: false, locked: [.checking, .waiting(lastSeen: nil), nil],
                                    lockedHasProblems: false) == .caughtUp)
        #expect(StatusWords.overall([], hasProblems: false, locked: [.needsAttention("x")],
                                    lockedHasProblems: true) == .notSetUp)
    }

    @Test func waitingWhenNonePresentOrNotYetRun() {
        #expect(StatusWords.overall([.waiting(lastSeen: nil)], hasProblems: false) == .waiting)
        #expect(StatusWords.overall([nil], hasProblems: false) == .waiting)
        #expect(StatusWords.overall([.caughtUp(lastCopy: nil), nil], hasProblems: false) == .waiting)
        #expect(StatusWords.overall([.caughtUp(lastCopy: nil), .pausedLowDisk(free: 1)], hasProblems: false) == .waiting)
    }
}
