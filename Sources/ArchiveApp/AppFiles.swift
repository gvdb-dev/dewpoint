import ArchiveCore
import Foundation

/// Where the app keeps its own files, all inside its sandbox container. In demo mode they
/// are all in a temporary folder instead (see `DemoMode`).
enum AppFiles {
    /// `Library/Application Support/DewPoint` in the container.
    static let support: URL = {
        if let demo = DemoMode.folder { return demo.appendingPathComponent("DewPoint", isDirectory: true) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("DewPoint", isDirectory: true)
    }()

    static let ledger = support.appendingPathComponent("ledger.sqlite")
    static let ledgerBackups = support.appendingPathComponent("ledger-backups", isDirectory: true)
    static let settings = support.appendingPathComponent("settings.json")
    static let awakeClock = support.appendingPathComponent("awake.json")
    /// Held locked while the app runs, so a second copy of it quits (see `InstanceLock`).
    static let instanceLock = support.appendingPathComponent("running.lock")

    /// `Documents/dewpoint.log` in the container.
    static let log: URL = {
        if let demo = DemoMode.folder { return demo.appendingPathComponent("dewpoint.log") }
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("dewpoint.log")
    }()

    static func createSupportDirectory() throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    /// The saved settings, or the defaults if there are none (see `SettingsFile`).
    static func loadSettings(log: ActivityLog) -> SettingsFile.Loaded {
        let loaded = SettingsFile.load(from: settings)
        if let line = loaded.logLine { log.write(line) }
        return loaded
    }

    /// True if written.
    @discardableResult
    static func write(_ data: Data, to url: URL, log: ActivityLog) -> Bool {
        do {
            try createSupportDirectory()
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            log.write("Couldn't save \(url.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }

    static func save(_ value: some Encodable, to url: URL, log: ActivityLog) {
        do {
            try createSupportDirectory()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(value).write(to: url, options: .atomic)
        } catch {
            log.write("Couldn't save \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    static func loadAwakeClock() -> AwakeClock {
        guard let data = try? Data(contentsOf: awakeClock),
              let clock = try? JSONDecoder().decode(AwakeClock.self, from: data) else { return AwakeClock() }
        return clock
    }
}
