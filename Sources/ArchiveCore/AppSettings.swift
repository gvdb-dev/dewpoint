import Foundation

/// A folder the user picked to copy from: iCloud Drive, or another folder on the Mac.
public struct SourceFolder: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    /// For another folder, the name it goes by in the archive and in its scope. Set once
    /// (see `FolderRules.uniqueName`) and never changed.
    public let name: String
    /// Security-scoped bookmark to the folder.
    public var bookmark: Data
    public var isOn: Bool

    public init(id: String, name: String, bookmark: Data, isOn: Bool) {
        self.id = id
        self.name = name
        self.bookmark = bookmark
        self.isOn = isOn
    }
}

/// Everything the user set, and what the app remembers between launches.
public struct AppSettings: Codable, Sendable {
    /// The version of this file's format, saved in it so a later version can tell which it
    /// reads. A file without one is 1.0's, read as version 1. Version 2 (1.0.2) has the same
    /// keys, with a default disk floor of 10 GB instead of 20.
    public static let currentVersion = 2
    /// Always this version's: what is saved is in this version's format, whatever was read.
    public private(set) var version = AppSettings.currentVersion
    public var setupDone = false
    public var photosOn = true
    public var sharedAlbumsOn = true
    public var drive: SourceFolder?
    public var driveOn = true
    public var folders: [SourceFolder] = []
    /// Every name another folder has had, so a new folder never shares a folder in the archive.
    public var usedFolderNames: [String] = []
    public var destinations: [Destination] = []
    public var destinationsAdded: [DestinationID: Date] = [:]
    /// The path each destination and source folder had when it was picked, by its id, so a
    /// new pick can be checked against it without reaching a NAS that may be switched off.
    public var pickedPaths: [String: String] = [:]
    /// When each destination was last there, kept across launches.
    public var lastSeen: [DestinationID: Date] = [:]
    /// When a run last reached each destination and finished.
    public var lastChecked: [DestinationID: Date] = [:]
    /// When a "not seen" reminder was last sent for each destination.
    public var lastReminded: [DestinationID: Date] = [:]
    public var schedule: RunSchedule = .hourly
    public var reminderDays = 7
    /// Below about 12 GB free, macOS clears the originals Photos fetched, up to about 15 GB
    /// free. A floor above that can pause DewPoint before macOS clears anything, for good.
    public var diskFloorGB = 10
    /// When the last run started.
    public var lastRun: Date?
    /// Destinations whose every copy is to be checked in the next run that reaches them
    /// (one chosen again may be a different folder, or one restored from a backup).
    public var fullCheckDue: Set<DestinationID> = []

    public init() {}

    /// A destination that needed choosing again (moved or renamed) was chosen: the same
    /// destination, so what was copied to it still counts, but every copy there is checked
    /// in the next run that reaches it.
    public mutating func destinationChosenAgain(_ id: DestinationID, bookmark: Data, path: String) {
        guard let index = destinations.firstIndex(where: { $0.id == id }) else { return }
        destinations[index].bookmark = bookmark
        pickedPaths[id] = path
        fullCheckDue.insert(id)
    }

    /// A run checked every copy at these destinations. Only a run of the engine built from
    /// the settings as they are now counts: one that started before a destination was chosen
    /// again checked the folder as it was then.
    public mutating func fullChecksDone(_ ids: Set<DestinationID>, byCurrentEngine: Bool) {
        guard byCurrentEngine else { return }
        fullCheckDue.subtract(ids)
    }

    public var diskFloorBytes: Int64 { Int64(diskFloorGB) * 1_000_000_000 }

    /// The scopes of the sources copied from, in the order the engine is given them.
    public func activeScopes(isPro: Bool) -> [String] {
        var scopes: [String] = []
        if photosOn { scopes.append("photos") }
        if driveOn, drive != nil { scopes.append("drive") }
        for folder in ProLimits.usableFolders(folders, isPro: isPro) where folder.isOn {
            scopes.append("folder:\(folder.name)")
        }
        return scopes
    }

    /// Scopes of sources that are off, taken out or not usable without Pro. Their items
    /// are marked removed in the ledger, so they are not pending, nor listed as problems
    /// ("Its source is no longer set up"); turning the source on again brings them back.
    public func inactiveScopes(isPro: Bool) -> [String] {
        let active = Set(activeScopes(isPro: isPro))
        var all = ["photos", "drive"]
        for name in folders.map(\.name) + usedFolderNames where !all.contains("folder:\(name)") {
            all.append("folder:\(name)")
        }
        return all.filter { !active.contains($0) }
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case version, setupDone, photosOn, sharedAlbumsOn, drive, driveOn, folders, usedFolderNames, destinations,
             destinationsAdded, pickedPaths, lastSeen, lastChecked, lastReminded, schedule, reminderDays, diskFloorGB, lastRun,
             fullCheckDue
    }

    /// Missing keys take their defaults, so a file from an older version keeps its setup.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        setupDone = try c.decodeIfPresent(Bool.self, forKey: .setupDone) ?? d.setupDone
        photosOn = try c.decodeIfPresent(Bool.self, forKey: .photosOn) ?? d.photosOn
        sharedAlbumsOn = try c.decodeIfPresent(Bool.self, forKey: .sharedAlbumsOn) ?? d.sharedAlbumsOn
        drive = try c.decodeIfPresent(SourceFolder.self, forKey: .drive)
        driveOn = try c.decodeIfPresent(Bool.self, forKey: .driveOn) ?? d.driveOn
        folders = try c.decodeIfPresent([SourceFolder].self, forKey: .folders) ?? d.folders
        usedFolderNames = try c.decodeIfPresent([String].self, forKey: .usedFolderNames) ?? d.usedFolderNames
        destinations = try c.decodeIfPresent([Destination].self, forKey: .destinations) ?? d.destinations
        destinationsAdded = try c.decodeIfPresent([DestinationID: Date].self, forKey: .destinationsAdded) ?? d.destinationsAdded
        pickedPaths = try c.decodeIfPresent([String: String].self, forKey: .pickedPaths) ?? d.pickedPaths
        lastSeen = try c.decodeIfPresent([DestinationID: Date].self, forKey: .lastSeen) ?? d.lastSeen
        lastChecked = try c.decodeIfPresent([DestinationID: Date].self, forKey: .lastChecked) ?? d.lastChecked
        lastReminded = try c.decodeIfPresent([DestinationID: Date].self, forKey: .lastReminded) ?? d.lastReminded
        schedule = try c.decodeIfPresent(RunSchedule.self, forKey: .schedule) ?? d.schedule
        reminderDays = try c.decodeIfPresent(Int.self, forKey: .reminderDays) ?? d.reminderDays
        diskFloorGB = try c.decodeIfPresent(Int.self, forKey: .diskFloorGB) ?? d.diskFloorGB
        // The default before version 2, saved whether or not it was chosen.
        let savedVersion = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        if savedVersion < 2, diskFloorGB == 20 { diskFloorGB = d.diskFloorGB }
        lastRun = try c.decodeIfPresent(Date.self, forKey: .lastRun)
        fullCheckDue = try c.decodeIfPresent(Set<DestinationID>.self, forKey: .fullCheckDue) ?? d.fullCheckDue
    }
}
