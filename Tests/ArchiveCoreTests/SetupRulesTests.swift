import Foundation
import Testing
@testable import ArchiveCore

@Suite struct SetupRulesTests {
    func settings(photos: Bool = true, drive: Bool = false, destination: Bool = true, folder: Bool = false) -> AppSettings {
        var settings = AppSettings()
        settings.photosOn = photos
        if drive {
            settings.drive = SourceFolder(id: "drive", name: "iCloud Drive", bookmark: Data(), isOn: true)
            settings.driveOn = true
        } else {
            settings.driveOn = false
        }
        if folder { settings.folders = [SourceFolder(id: "f", name: "Scans", bookmark: Data(), isOn: true)] }
        if destination { settings.destinations = [Destination(id: "d", name: "NAS", bookmark: Data())] }
        return settings
    }

    @Test func fullPhotosAccessIsEnough() {
        #expect(SetupRules.missing(settings(), photosAccess: .full, isPro: false) == nil)
    }

    @Test func limitedPhotosAloneIsNotASource() {
        #expect(SetupRules.missing(settings(), photosAccess: .limited, isPro: false)
            == "Photos access is limited to some photos. Allow full access in System Settings.")
    }

    @Test func limitedPhotosWithDriveCanFinish() {
        #expect(SetupRules.missing(settings(drive: true), photosAccess: .limited, isPro: false) == nil)
    }

    @Test func noSourceAsksForOne() {
        #expect(SetupRules.missing(settings(), photosAccess: .none, isPro: false) == "Allow Photos access or choose iCloud Drive.")
        #expect(SetupRules.missing(settings(photos: false), photosAccess: .full, isPro: false) == "Allow Photos access or choose iCloud Drive.")
    }

    @Test func foldersCountOnlyWithPro() {
        #expect(SetupRules.missing(settings(photos: false, folder: true), photosAccess: .none, isPro: true) == nil)
        #expect(SetupRules.missing(settings(photos: false, folder: true), photosAccess: .none, isPro: false) != nil)
    }

    @Test func aDestinationIsNeeded() {
        #expect(SetupRules.missing(settings(destination: false), photosAccess: .full, isPro: false) == "Choose a destination.")
    }
}
