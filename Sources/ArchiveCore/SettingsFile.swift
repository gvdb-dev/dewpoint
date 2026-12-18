import Foundation

/// Reads `settings.json` at startup. Only a file that was read but doesn't decode is
/// damaged: it is kept aside under a new name, and the app starts afresh. A file that can't
/// be read (no permission, a disk or iCloud hiccup) is tried again briefly; if it still
/// can't be read it is left where it is and the settings aren't saved over it, since the
/// next start may well read it.
public enum SettingsFile {
    public struct Loaded {
        public var settings: AppSettings
        /// False when saving could replace settings that are still there: nothing is saved.
        public var canSave: Bool
        /// For the menu, when the settings couldn't be used and nothing is saved.
        public var problem: String?
        /// For the log.
        public var logLine: String?

        public init(settings: AppSettings, canSave: Bool, problem: String? = nil, logLine: String? = nil) {
            self.settings = settings
            self.canSave = canSave
            self.problem = problem
            self.logLine = logLine
        }
    }

    /// Reads tried, a pause between each.
    static let attempts = 3
    static let pause: TimeInterval = 0.2

    public static let unreadableMessage =
        "DewPoint couldn't read its settings, so it won't copy anything or change them. Quit DewPoint and open it again."
    public static let notSetAsideMessage =
        "DewPoint's settings are damaged and couldn't be set aside, so it won't copy anything or change them."

    public static func load(from url: URL,
                            read: (URL) throws -> Data = { try Data(contentsOf: $0) },
                            moveAside: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) },
                            wait: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> Loaded {
        var data: Data?
        var lastError: Error?
        for attempt in 1...attempts {
            do {
                data = try read(url)
                break
            } catch where isMissing(error) {
                return Loaded(settings: AppSettings(), canSave: true)
            } catch {
                lastError = error
                if attempt < attempts { wait(pause) }
            }
        }
        guard let data else {
            return Loaded(settings: AppSettings(), canSave: false, problem: unreadableMessage,
                          logLine: "Couldn't read the settings (\(lastError.map { "\($0)" } ?? "")); left them as they are and won't save over them")
        }
        do {
            return Loaded(settings: try JSONDecoder().decode(AppSettings.self, from: data), canSave: true)
        } catch {
            let aside = url.deletingLastPathComponent()
                .appendingPathComponent("settings-unreadable-\(UUID().uuidString).json")
            do {
                try moveAside(url, aside)
            } catch let moveError {
                // Still at its own name: a save would replace it, so nothing is saved.
                return Loaded(settings: AppSettings(), canSave: false, problem: notSetAsideMessage,
                              logLine: "Couldn't read the settings (\(error)) or set them aside (\(moveError)); won't save over them")
            }
            return Loaded(settings: AppSettings(), canSave: true,
                          logLine: "Couldn't read the settings (\(error)); kept them as \(aside.lastPathComponent) and started afresh")
        }
    }

    /// No file there: not set up yet.
    static func isMissing(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == CocoaError.fileReadNoSuchFile.rawValue
            || ns.code == CocoaError.fileNoSuchFile.rawValue {
            return true
        }
        return ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT)
    }
}
