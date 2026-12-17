import Foundation
import Testing
@testable import ArchiveCore

@Suite struct RemindersTests {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    func days(_ n: Double) -> Date { t0.addingTimeInterval(n * 86_400) }
    let pending = LedgerStats(copied: 5, pending: 12, pendingBytes: 2_000_000_000, removedAtSource: 0)

    func due(clock: AwakeClock = AwakeClock(), now: Date, pending: LedgerStats? = nil,
             lastReminded: Date? = nil) -> Reminder? {
        Reminders.due(lastSeen: t0, firstAdded: t0, clock: clock, days: 7, now: now,
                      pending: pending ?? self.pending, destinationName: "Home NAS", lastReminded: lastReminded)
    }

    @Test func sleepTimeIsNotCounted() {
        var clock = AwakeClock()
        clock.didSleep(at: days(2)); clock.didWake(at: days(5))
        #expect(due(clock: clock, now: days(8)) == nil)
    }

    @Test func reminderAfterSevenAwakeDays() {
        let size = ByteCountFormatter.string(fromByteCount: 2_000_000_000, countStyle: .file)
        let reminder = due(now: days(7))
        #expect(reminder == .notSeen(destination: "Home NAS", days: 7, newItems: 12, newBytes: 2_000_000_000))
        #expect(reminder?.text == "Home NAS not seen for 7 days. 12 new items (\(size)) are only in iCloud.")
    }

    @Test func neverSeenCountsFromFirstAdded() {
        let r = Reminders.due(lastSeen: nil, firstAdded: t0, clock: AwakeClock(), days: 7, now: days(7),
                              pending: pending, destinationName: "Home NAS", lastReminded: nil)
        #expect(r != nil)
    }

    @Test func nothingPendingNoReminder() {
        let none = LedgerStats(copied: 5, pending: 0, pendingBytes: 0, removedAtSource: 0)
        #expect(due(now: days(30), pending: none) == nil)
    }

    @Test func onlyOncePerAwakeDay() {
        #expect(due(now: days(9), lastReminded: days(8.5)) == nil)
        #expect(due(now: days(9), lastReminded: days(8)) != nil)
        var clock = AwakeClock()
        clock.didSleep(at: days(8.2)); clock.didWake(at: days(8.9))
        #expect(due(clock: clock, now: days(9.4), lastReminded: days(8)) == nil)
    }

    @Test func pluralsFollowTheCount() {
        let size = ByteCountFormatter.string(fromByteCount: 500, countStyle: .file)
        #expect(Reminder.notSeen(destination: "N", days: 1, newItems: 1, newBytes: 500).text
                == "N not seen for 1 day. 1 new item (\(size)) is only in iCloud.")
        #expect(Reminder.notSeen(destination: "N", days: 7, newItems: 2, newBytes: 500).text
                == "N not seen for 7 days. 2 new items (\(size)) are only in iCloud.")
    }

    @Test func lockedDestinationGetsNoReminders() {
        let all = [Destination(id: "A", name: "Synology", bookmark: Data()),
                   Destination(id: "B", name: "Backup Disk", bookmark: Data()),
                   Destination(id: "C", name: "Office", bookmark: Data())]
        // Without Pro only the first, and only while it is away.
        #expect(Reminders.candidates(all, isPro: false, present: []).map(\.id) == ["A"])
        #expect(Reminders.candidates(all, isPro: false, present: ["A"]).isEmpty)
        // With Pro, every destination that is away.
        #expect(Reminders.candidates(all, isPro: true, present: ["B"]).map(\.id) == ["A", "C"])
    }

    @Test func caughtUpText() {
        #expect(Reminders.caughtUp(destinationName: "Home NAS").text == "Home NAS is caught up. Safe to switch off.")
        #expect(Reminders.caughtUpDue(copiedThisRun: 3, pendingAfter: 0))
        #expect(!Reminders.caughtUpDue(copiedThisRun: 0, pendingAfter: 0))
        #expect(!Reminders.caughtUpDue(copiedThisRun: 3, pendingAfter: 1))
    }
}
