import ArchiveCore
import Foundation

/// Demo mode, for screenshots: Debug builds launched with `-demo` show made-up destinations,
/// counts and a problem. Nothing real is read or written: no ledger is opened, no engine
/// is built (so no source is read and no destination is touched), and the app's own files
/// (settings, log) go to a new temporary folder, never to the real ones.
/// Add `-demo-shots <folder>` to render the screenshots there and quit (see `DemoShots`).
enum DemoMode {
    /// Always false in a Release build.
    static let isOn: Bool = {
        #if DEBUG
        return CommandLine.arguments.contains("-demo")
        #else
        return false
        #endif
    }()

    /// The temporary folder the app's own files go to in demo mode; nil otherwise.
    static let folder: URL? = {
        guard isOn else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DewPoint-demo-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// The time demo mode is set at, so every date shown agrees with the screenshots' clock:
    /// Thursday 17 December 2026, 09:41, in the Mac's time zone. Nil outside demo mode.
    static let now: Date? = {
        guard isOn else { return nil }
        return Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 9, minute: 41))
    }()

    /// Stops the app if any of its own files would be outside the demo's temporary folder.
    static func checkFilesAreTemporary() {
        guard let folder else { return }
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.path
        precondition(folder.standardizedFileURL.path.hasPrefix(temporary + "/"),
                     "Demo mode's folder isn't in the temporary folder: \(folder.path)")
        for url in [AppFiles.support, AppFiles.ledger, AppFiles.ledgerBackups, AppFiles.settings,
                    AppFiles.awakeClock, AppFiles.log] {
            precondition(url.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/"),
                         "Demo mode would use a real file: \(url.path)")
        }
    }
}

#if DEBUG
/// What demo mode shows. Every name and number is made up.
struct DemoState {
    static let synology: DestinationID = "demo-synology"
    static let backupDisk: DestinationID = "demo-backup-disk"

    var settings = AppSettings()
    var statuses: [DestinationID: ArchiveStatus] = [:]
    var reports: [DestinationID: DestinationReport] = [:]
    var presence: [DestinationID: Presence] = [:]
    var problems: [DestinationID: [ItemProblem]] = [:]

    /// Synology copying, with three problems, the latest found at 09:12; a backup disk switched off for three days.
    init(now: Date) {
        let hour: TimeInterval = 3600
        let day: TimeInterval = 86_400
        settings.setupDone = true
        settings.photosOn = true
        settings.sharedAlbumsOn = true
        settings.drive = SourceFolder(id: "drive", name: "iCloud Drive", bookmark: Data(), isOn: true)
        settings.driveOn = true
        settings.folders = [SourceFolder(id: "demo-scans", name: "Scans", bookmark: Data(), isOn: true)]
        settings.usedFolderNames = ["Scans"]
        settings.destinations = [
            Destination(id: Self.synology, name: "Synology", bookmark: Data()),
            Destination(id: Self.backupDisk, name: "Backup Disk", bookmark: Data()),
        ]
        settings.destinationsAdded = [Self.synology: now - 90 * day, Self.backupDisk: now - 60 * day]
        settings.pickedPaths = [
            "drive": "~/Library/Mobile Documents/com~apple~CloudDocs",
            "demo-scans": "~/Documents/Scans",
            Self.synology: "/Volumes/Archive/DewPoint",
            Self.backupDisk: "/Volumes/Backup Disk/DewPoint",
        ]
        settings.lastSeen = [Self.synology: now, Self.backupDisk: now - 3 * day - 2 * hour]
        settings.lastChecked = [Self.synology: now - hour, Self.backupDisk: now - 3 * day - 2 * hour]
        settings.schedule = .hourly
        settings.lastRun = now - 4 * 60

        statuses = [
            Self.synology: .copying(remaining: 106, eta: 25 * 60),
            Self.backupDisk: .waiting(lastSeen: now - 3 * day - 2 * hour),
        ]
        presence = [Self.synology: .present, Self.backupDisk: .away]
        reports = [
            Self.synology: DestinationReport(scopeCounts: [
                ScopeCount(scope: "drive", total: 2_422, verified: 2_316),
                ScopeCount(scope: "folder:Scans", total: 318, verified: 318),
                ScopeCount(scope: "photos", total: 12_480, verified: 12_480),
            ], auditDue: 0, problemCount: 3),
            Self.backupDisk: DestinationReport(scopeCounts: [
                ScopeCount(scope: "drive", total: 2_422, verified: 2_290),
                ScopeCount(scope: "folder:Scans", total: 318, verified: 318),
                ScopeCount(scope: "photos", total: 12_480, verified: 12_397),
            ], auditDue: 0, problemCount: 0),
        ]
        problems = [Self.synology: [
            ItemProblem(name: "Garden plan.pdf", scope: "drive",
                        reason: "Didn't match its checksum when checked. Copying it again.",
                        when: now - 29 * 60, itemID: "demo-garden-plan", kind: .driveFile, attention: .badCopy),
            // Worded by the engine itself, from the errors Photos and the file system give.
            ItemProblem(name: "IMG_2041.HEIC", scope: "photos",
                        reason: Engine.sourceReadReason(scope: "photos",
                                                        error: NSError(domain: "PHPhotosErrorDomain", code: 3164)),
                        when: now - 52 * 60, itemID: "demo-img-2041", kind: .photo),
            ItemProblem(name: "Lease signed.pdf", scope: "folder:Scans",
                        reason: Engine.sourceReadReason(scope: "folder:Scans", error: NSError(
                            domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
                            userInfo: [NSFilePathErrorKey: "/Users/demo/Documents/Scans/Lease signed.pdf"])),
                        when: now - 2 * 3600 - 8 * 60, itemID: "demo-lease", kind: .folderFile),
        ]]
    }
}

/// Demo mode shows Pro, so both destinations and the other folder are in use.
struct DemoEntitlements: Entitlements {
    var isPro: Bool { true }
}
#endif
