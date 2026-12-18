import ArchiveCore
import Foundation

/// Free space on the Mac's data volume, where iCloud files and photo originals are
/// downloaded before they are copied. The space free right now, not "for important usage"
/// (what Finder shows), which counts purgeable files as free: originals that Photos keeps
/// after DewPoint asks for them are purgeable, so that figure stayed in the hundreds of GB
/// while the disk filled and Photos and iCloud Drive refused to download anything.
struct SystemDisk: DiskSpace {
    func freeBytes() -> Int64 {
        // The container's home is on the data volume.
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        if let free = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity {
            return Int64(free)
        }
        // Unknown counts as full: copying pauses and says so, rather than filling the disk.
        return 0
    }
}
