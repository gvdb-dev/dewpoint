import Foundation
import Testing
@testable import ArchiveCore

@Suite struct ProLimitsTests {
    @MainActor @Test func freeIsNotPro() {
        #expect(FreeEntitlements().isPro == false)
    }

    @MainActor @Test func freeOffersNothingToBuy() async throws {
        let free = FreeEntitlements()
        #expect(!free.canPurchase)
        #expect(free.price == nil)
        #expect(try await free.buy() == .cancelled)
        try await free.restore()
        #expect(!free.isPro)
    }

    @Test func freeGetsOneDestination() {
        #expect(ProLimits.canAddDestination(have: 0, isPro: false))
        #expect(!ProLimits.canAddDestination(have: 1, isPro: false))
        #expect(ProLimits.canAddDestination(have: 1, isPro: true))
        #expect(ProLimits.canAddDestination(have: 7, isPro: true))
    }

    @Test func otherFoldersAreProOnly() {
        #expect(!ProLimits.canAddFolder(isPro: false))
        #expect(ProLimits.canAddFolder(isPro: true))
    }

    @Test func withoutProOnlyTheFirstDestinationAndNoFoldersAreUsed() {
        #expect(ProLimits.usableDestinations(["a", "b", "c"], isPro: false) == ["a"])
        #expect(ProLimits.usableDestinations(["a", "b", "c"], isPro: true) == ["a", "b", "c"])
        #expect(ProLimits.usableDestinations([String](), isPro: false).isEmpty)
        #expect(ProLimits.usableFolders(["x", "y"], isPro: false).isEmpty)
        #expect(ProLimits.usableFolders(["x", "y"], isPro: true) == ["x", "y"])
    }

    @Test func destinationsBeyondTheFreeOneAreLockedWithoutPro() {
        #expect(ProLimits.lockedDestinations(["a", "b", "c"], isPro: false) == ["b", "c"])
        #expect(ProLimits.lockedDestinations(["a", "b", "c"], isPro: true).isEmpty)
        #expect(ProLimits.lockedDestinations(["a"], isPro: false).isEmpty)
        #expect(ProLimits.lockedDestination == "Copying here needs DewPoint Pro.")
    }

    @Test func pitchNamesThePrice() {
        #expect(ProLimits.pitch == "That's in DewPoint Pro, one payment of US$4.99.")
        #expect(ProLimits.pitch(price: nil) == "That's in DewPoint Pro, one payment of US$4.99.")
    }

    @Test func pitchUsesTheStorePriceWhenKnown() {
        #expect(ProLimits.pitch(price: "4,99 €") == "That's in DewPoint Pro, one payment of 4,99 €.")
    }
}

@Suite struct RunScheduleTests {
    let now = utc("2026-12-17T09:00:00Z")
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        return calendar
    }()

    @Test func manualNeverRunsByItself() {
        #expect(RunSchedule.manual.nextRun(after: nil, now: now, calendar: calendar) == nil)
        #expect(RunSchedule.manual.nextRun(after: now, now: now, calendar: calendar) == nil)
        #expect(!RunSchedule.manual.runsOnItsOwn)
        #expect(RunSchedule.hourly.runsOnItsOwn)
    }

    @Test func hourlyIsAnHourAfterTheLastRun() {
        let last = utc("2026-12-17T08:30:00Z")
        #expect(RunSchedule.hourly.nextRun(after: last, now: now, calendar: calendar) == utc("2026-12-17T09:30:00Z"))
        #expect(RunSchedule.everySixHours.nextRun(after: last, now: now, calendar: calendar) == utc("2026-12-17T14:30:00Z"))
    }

    @Test func neverRunIsDueNow() {
        #expect(RunSchedule.hourly.nextRun(after: nil, now: now, calendar: calendar) == now)
        #expect(RunSchedule.everySixHours.nextRun(after: nil, now: now, calendar: calendar) == now)
    }

    @Test func overdueStaysInThePast() {
        // Asleep for a day: the run is due at once on waking, not an hour later.
        let last = utc("2026-12-16T08:00:00Z")
        let next = RunSchedule.hourly.nextRun(after: last, now: now, calendar: calendar)
        #expect(next == utc("2026-12-16T09:00:00Z"))
        #expect(next! <= now)
    }

    @Test func lastRunInTheFutureCountsAsNow() {
        // The clock was put back: don't wait until the old time comes round again.
        let last = utc("2026-12-20T09:00:00Z")
        #expect(RunSchedule.hourly.nextRun(after: last, now: now, calendar: calendar) == utc("2026-12-17T10:00:00Z"))
    }

    @Test func dailyAtATime() {
        let daily = RunSchedule.daily(hour: 3, minute: 15)
        // Last ran yesterday at 03:15 London time (UTC in December): next is today 03:15.
        #expect(daily.nextRun(after: utc("2026-12-16T03:15:00Z"), now: now, calendar: calendar) == utc("2026-12-17T03:15:00Z"))
        // Last ran today after 03:15: next is tomorrow.
        #expect(daily.nextRun(after: utc("2026-12-17T08:00:00Z"), now: now, calendar: calendar) == utc("2026-12-18T03:15:00Z"))
        // Never run: the next 03:15 from now.
        #expect(daily.nextRun(after: nil, now: now, calendar: calendar) == utc("2026-12-18T03:15:00Z"))
    }

    @Test func dailyFollowsLocalTime() {
        // In summer London is UTC+1, so 03:15 local is 02:15 UTC.
        let summer = utc("2026-07-01T12:00:00Z")
        #expect(RunSchedule.daily(hour: 3, minute: 15).nextRun(after: summer, now: summer, calendar: calendar)
                == utc("2026-07-02T02:15:00Z"))
    }

    @Test func dueOnlyWhenTheTimeHasCome() {
        let last = utc("2026-12-17T08:30:00Z")
        #expect(!RunSchedule.hourly.isDue(lastRun: last, now: now, calendar: calendar))
        #expect(RunSchedule.hourly.isDue(lastRun: last, now: utc("2026-12-17T09:30:00Z"), calendar: calendar))
        #expect(RunSchedule.hourly.isDue(lastRun: nil, now: now, calendar: calendar))
        #expect(!RunSchedule.manual.isDue(lastRun: nil, now: now, calendar: calendar))
    }

    @Test func savesAndLoads() throws {
        for schedule in [RunSchedule.manual, .hourly, .everySixHours, .daily(hour: 22, minute: 5)] {
            let data = try JSONEncoder().encode(schedule)
            #expect(try JSONDecoder().decode(RunSchedule.self, from: data) == schedule)
        }
    }
}

@Suite struct FolderRulesTests {
    @Test func aNewNameIsKept() {
        #expect(FolderRules.uniqueName("Scans", taken: []) == "Scans")
        #expect(FolderRules.uniqueName("Scans", taken: ["Letters"]) == "Scans")
    }

    @Test func aTakenNameGetsANumber() {
        #expect(FolderRules.uniqueName("Scans", taken: ["Scans"]) == "Scans (2)")
        #expect(FolderRules.uniqueName("Scans", taken: ["Scans", "Scans (2)"]) == "Scans (3)")
    }

    @Test func comparedWithoutCase() {
        // The share may not tell "Scans" from "scans", and both would land in one folder.
        #expect(FolderRules.uniqueName("scans", taken: ["Scans"]) == "scans (2)")
    }

    @Test func comparedAsTheyAreWritten() {
        // "a:b" is written as "a_b", so it would share a folder with "a_b".
        #expect(FolderRules.uniqueName("a:b", taken: ["a_b"]) == "a_b (2)")
        #expect(FolderRules.uniqueName("a_b", taken: ["a:b"]) == "a_b (2)")
    }

    @Test func aDotIsNotAnExtension() {
        #expect(FolderRules.uniqueName("My.Stuff", taken: ["My.Stuff"]) == "My.Stuff (2)")
    }

    @Test func neverEmpty() {
        #expect(FolderRules.uniqueName("", taken: []) == "Folder")
        #expect(FolderRules.uniqueName("...", taken: []) == "Folder")
        #expect(FolderRules.uniqueName("", taken: ["Folder"]) == "Folder (2)")
    }

    @Test func longNamesStayWithinTheLimit() {
        let long = String(repeating: "x", count: 255)
        let name = FolderRules.uniqueName(long, taken: [long])
        #expect(name.hasSuffix(" (2)"))
        #expect(name.utf8.count <= 255)
    }

    @Test func overlappingFolders() {
        let drive = "/Users/guy/Library/Mobile Documents/com~apple~CloudDocs"
        let asIs: (URL) -> String = { $0.path }
        func overlap(_ picked: String, _ stored: String) -> Bool {
            FolderRules.overlap(URL(fileURLWithPath: picked), storedPath: stored, resolve: asIs)
        }
        #expect(overlap(drive, drive))
        #expect(overlap(drive + "/Archive", drive))
        #expect(overlap(drive, drive + "/Archive"))
        #expect(overlap("/Volumes/Media/", "/Volumes/Media"))
        #expect(overlap("/Volumes/media/Archive", "/Volumes/Media"))
        #expect(!overlap("/Volumes/Media", drive))
        // A shared prefix is not a parent folder.
        #expect(!overlap("/Volumes/Media", "/Volumes/Media2"))
    }

    @Test func overlapNeverTouchesStoredPaths() {
        // A stored path on a NAS that is switched off: only the picked folder is resolved.
        let stored = "/Volumes/NotMounted-\(UUID().uuidString)/Archive"
        let resolved = Locked<[String]>([])
        let picked = URL(fileURLWithPath: "/Volumes/Other/Archive")
        let result = FolderRules.overlap(picked, storedPath: stored) { url in
            resolved.update { $0.append(url.path) }
            return url.path
        }
        #expect(!result)
        #expect(resolved.get() == ["/Volumes/Other/Archive"])
        #expect(FolderRules.overlap(URL(fileURLWithPath: stored + "/Sub"), storedPath: stored) { $0.path })
    }

    @Test func componentsAreTextOnly() {
        #expect(FolderRules.components("/Volumes/Media//Archive/") == ["volumes", "media", "archive"])
        #expect(FolderRules.components("/Volumes/./Media") == ["volumes", "media"])
        // ".." is left as text, never looked up on disk.
        #expect(FolderRules.components("/Volumes/Gone/../Media") == ["volumes", "gone", "..", "media"])
    }

    @Test func storedPathResolvesSymlinks() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("link-\(UUID().uuidString)")
        let real = base.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(FolderRules.storedPath(for: link) == FolderRules.storedPath(for: real))
    }
}

@Suite struct AppSettingsTests {
    @Test func defaults() {
        let settings = AppSettings()
        #expect(settings.schedule == .hourly)
        #expect(settings.reminderDays == 7)
        #expect(settings.diskFloorGB == 10)
        #expect(settings.diskFloorBytes == 10_000_000_000)
        #expect(settings.photosOn && settings.sharedAlbumsOn && settings.driveOn)
        #expect(!settings.setupDone)
        #expect(settings.destinations.isEmpty && settings.folders.isEmpty)
    }

    @Test func savesAndLoads() throws {
        var settings = AppSettings()
        settings.setupDone = true
        settings.schedule = .daily(hour: 2, minute: 30)
        settings.destinations = [Destination(id: "D", name: "Synology", bookmark: Data([1, 2]))]
        settings.folders = [SourceFolder(id: "F", name: "Scans", bookmark: Data([3]), isOn: true)]
        settings.usedFolderNames = ["Scans"]
        settings.lastSeen = ["D": utc("2026-12-17T09:00:00Z")]
        settings.pickedPaths = ["D": "/Volumes/Media/Archive"]
        settings.lastChecked = ["D": utc("2026-12-17T08:00:00Z")]
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(back.setupDone)
        #expect(back.schedule == .daily(hour: 2, minute: 30))
        #expect(back.destinations.map(\.name) == ["Synology"])
        #expect(back.destinations.first?.bookmark == Data([1, 2]))
        #expect(back.folders == settings.folders)
        #expect(back.usedFolderNames == ["Scans"])
        #expect(back.lastSeen == settings.lastSeen)
        #expect(back.pickedPaths == settings.pickedPaths)
        #expect(back.lastChecked == settings.lastChecked)
    }

    @Test func missingKeysTakeTheirDefaults() throws {
        // A settings file from an older version must not lose the setup.
        let json = #"{"setupDone": true, "reminderDays": 3}"#
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        #expect(settings.setupDone)
        #expect(settings.reminderDays == 3)
        #expect(settings.schedule == .hourly)
        #expect(settings.diskFloorGB == 10)
    }

    /// Versions before 1.0.2 saved their default of 20 GB, where macOS doesn't clear space
    /// and a pause may never end. It moves to 10 GB once; anything else was chosen.
    @Test func theOldDefaultDiskFloorMovesOnce() throws {
        func floor(_ json: String) throws -> Int {
            try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)).diskFloorGB
        }
        #expect(try floor(#"{"diskFloorGB": 20}"#) == 10)
        #expect(try floor(#"{"version": 1, "diskFloorGB": 20}"#) == 10)
        #expect(try floor(#"{"version": 1, "diskFloorGB": 15}"#) == 15)
        #expect(try floor(#"{"version": 1, "diskFloorGB": 50}"#) == 50)
        #expect(try floor(#"{"version": 2, "diskFloorGB": 20}"#) == 20)

        // 20 GB chosen from now on is kept.
        var settings = AppSettings()
        settings.diskFloorGB = 20
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(back.diskFloorGB == 20)
    }

    /// The file says which version of its format it is. 1.0 reads it as before (it ignores
    /// keys it doesn't know) and saves without it; a file with none is 1.0's, read as version 1.
    @Test func settingsSayTheirVersion() throws {
        func savedVersion(_ settings: AppSettings) throws -> Int? {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any]
            return object?["version"] as? Int
        }
        var settings = AppSettings()
        settings.setupDone = true
        #expect(AppSettings.currentVersion == 2)
        #expect(try savedVersion(settings) == 2)
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(back.setupDone && back.version == 2)

        // A later version's file, with keys this one doesn't know, keeps its setup, and is
        // saved again as this version's, which it then is.
        let later = #"{"version": 3, "setupDone": true, "reminderDays": 3, "somethingNew": {"a": 1}}"#
        let read = try JSONDecoder().decode(AppSettings.self, from: Data(later.utf8))
        #expect(read.setupDone && read.reminderDays == 3)
        #expect(try savedVersion(read) == 2)
    }

    @Test func scopesThatAreOff() {
        var settings = AppSettings()
        settings.drive = SourceFolder(id: "drive", name: "iCloud Drive", bookmark: Data(), isOn: true)
        settings.folders = [SourceFolder(id: "A", name: "Scans", bookmark: Data(), isOn: true),
                            SourceFolder(id: "B", name: "Letters", bookmark: Data(), isOn: false)]
        settings.usedFolderNames = ["Scans", "Letters", "Removed"]
        #expect(settings.activeScopes(isPro: true) == ["photos", "drive", "folder:Scans"])
        #expect(settings.inactiveScopes(isPro: true) == ["folder:Letters", "folder:Removed"])
        // Without Pro no other folder is used.
        #expect(settings.inactiveScopes(isPro: false) == ["folder:Scans", "folder:Letters", "folder:Removed"])

        settings.photosOn = false
        settings.driveOn = false
        #expect(settings.activeScopes(isPro: true) == ["folder:Scans"])
        #expect(settings.inactiveScopes(isPro: true) == ["photos", "drive", "folder:Letters", "folder:Removed"])
    }

    @Test func choosingADestinationAgainAsksForAFullCheckOfIt() throws {
        var settings = AppSettings()
        settings.destinations = [Destination(id: "D", name: "Synology", bookmark: Data([1])),
                                 Destination(id: "E", name: "Disk", bookmark: Data([2]))]
        settings.destinationChosenAgain("D", bookmark: Data([9]), path: "/Volumes/New")
        #expect(settings.destinations.map(\.bookmark) == [Data([9]), Data([2])])
        #expect(settings.pickedPaths["D"] == "/Volumes/New")
        #expect(settings.fullCheckDue == ["D"])
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(back.fullCheckDue == ["D"])
        // Done once a run of the current engine has checked every copy there.
        settings.fullChecksDone(["D"], byCurrentEngine: true)
        #expect(settings.fullCheckDue.isEmpty)
    }

    @Test func chosenAgainDuringARunOfAnEngineThatAlreadyCheckedItKeepsItsFullCheck() {
        var settings = AppSettings()
        settings.destinations = [Destination(id: "D", name: "Synology", bookmark: Data([1]))]
        // Chosen again while engine A runs; A's own check of D says nothing about the new folder.
        settings.destinationChosenAgain("D", bookmark: Data([9]), path: "/Volumes/New")
        settings.fullChecksDone(["D"], byCurrentEngine: false)
        #expect(settings.fullCheckDue == ["D"])
    }

    @Test func driveNotChosenIsNotActive() {
        let settings = AppSettings()
        #expect(settings.activeScopes(isPro: false) == ["photos"])
        #expect(settings.inactiveScopes(isPro: false) == ["drive"])
    }
}

@Suite struct CoalescerTests {
    /// A burst of calls (a few switches flipped in a row) runs only the last, once, after it.
    @MainActor @Test func aBurstRunsOnceAfterTheLast() async throws {
        let coalescer = Coalescer(delay: .milliseconds(500))
        var runs: [Int] = []
        for index in 0..<5 {
            coalescer.schedule { runs.append(index) }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(runs.isEmpty)
        #expect(coalescer.isWaiting)
        try await Task.sleep(for: .milliseconds(1_000))
        #expect(runs == [4])
        #expect(!coalescer.isWaiting)
    }

    @MainActor @Test func callsFarApartEachRun() async throws {
        let coalescer = Coalescer(delay: .milliseconds(50))
        var runs = 0
        coalescer.schedule { runs += 1 }
        try await Task.sleep(for: .milliseconds(400))
        coalescer.schedule { runs += 1 }
        try await Task.sleep(for: .milliseconds(400))
        #expect(runs == 2)
    }

    @MainActor @Test func cancelledRunsNothing() async throws {
        let coalescer = Coalescer(delay: .milliseconds(50))
        var runs = 0
        coalescer.schedule { runs += 1 }
        coalescer.cancel()
        #expect(!coalescer.isWaiting)
        try await Task.sleep(for: .milliseconds(300))
        #expect(runs == 0)
    }
}
