import ArchiveCore
import Foundation

/// Free space on the Mac's data volume, where iCloud files and photo originals are
/// downloaded before they are copied. "For important usage" counts space macOS can free
/// (purgeable files), as Finder does.
struct SystemDisk: DiskSpace {
    func freeBytes() -> Int64 {
        // The container's home is on the data volume.
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        if let free = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage {
            return free
        }
        if let free = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity {
            return Int64(free)
        }
        // Unknown counts as full: copying pauses and says so, rather than filling the disk.
        return 0
    }
}
