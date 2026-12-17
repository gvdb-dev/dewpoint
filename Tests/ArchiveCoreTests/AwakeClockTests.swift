import Foundation
import Testing
@testable import ArchiveCore

@Suite struct AwakeClockTests {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    func days(_ n: Double) -> Date { t0.addingTimeInterval(n * 86_400) }

    @Test func subtractsSleep() {
        var clock = AwakeClock()
        clock.didSleep(at: days(1)); clock.didWake(at: days(4))
        #expect(clock.awakeTime(from: t0, to: days(8)) == 5 * 86_400)
    }

    @Test func partialOverlapIsClipped() {
        var clock = AwakeClock()
        clock.didSleep(at: days(1)); clock.didWake(at: days(3))
        #expect(clock.awakeTime(from: days(2), to: days(4)) == 86_400)
    }

    @Test func openSleepCountsUpToNow() {
        var clock = AwakeClock()
        clock.didSleep(at: days(2))
        #expect(clock.awakeTime(from: t0, to: days(5)) == 2 * 86_400)
    }

    @Test func strayWakeAndRepeatedSleepAreIgnored() {
        var clock = AwakeClock()
        clock.didWake(at: days(1))
        clock.didSleep(at: days(2)); clock.didSleep(at: days(3)); clock.didWake(at: days(4))
        #expect(clock.awakeTime(from: t0, to: days(5)) == 3 * 86_400)
    }

    @Test func keepsOnlySixtyDaysAndRoundTrips() throws {
        var clock = AwakeClock()
        for i in 0..<100 {
            clock.didSleep(at: days(Double(i))); clock.didWake(at: days(Double(i) + 0.5))
        }
        let copy = try JSONDecoder().decode(AwakeClock.self, from: JSONEncoder().encode(clock))
        #expect(copy == clock)
        // Old intervals are gone (counted as awake); recent ones remain.
        #expect(clock.awakeTime(from: t0, to: days(10)) == 10 * 86_400)
        #expect(clock.awakeTime(from: days(90), to: days(92)) == 1 * 86_400)
    }
}
