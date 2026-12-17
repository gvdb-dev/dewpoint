import Foundation

/// How much of the Photos library DewPoint may read, as Setup needs to know it.
public enum PhotosAccessLevel: Sendable {
    case full, limited, none
}

/// What Setup still needs before it can finish.
public enum SetupRules {
    /// What still has to be picked, or nil when Setup can finish. Limited Photos access
    /// isn't a source: the engine doesn't copy Photos with it.
    public static func missing(_ settings: AppSettings, photosAccess: PhotosAccessLevel, isPro: Bool) -> String? {
        let photos = settings.photosOn && photosAccess == .full
        let drive = settings.driveOn && settings.drive != nil
        let folders = isPro && settings.folders.contains { $0.isOn }
        if !photos && !drive && !folders {
            if settings.photosOn && photosAccess == .limited { return Engine.limitedAccessMessage }
            return "Allow Photos access or choose iCloud Drive."
        }
        if settings.destinations.isEmpty { return "Choose a destination." }
        return nil
    }
}
