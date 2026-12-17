import Foundation

/// A plain text log in the container's Documents folder, one line per event, each with
/// its local time and offset from UTC: status changes, copies, failed checks, audits, runs, presence and
/// notifications. When it passes 10 MB it is moved to `dewpoint.log.1` and started again.
final class ActivityLog: Sendable {
    static let maxBytes: UInt64 = 10_000_000

    let url: URL
    private let queue = DispatchQueue(label: "dewpoint.log", qos: .utility)

    init(url: URL) {
        self.url = url
    }

    /// Appends the line in the background; never blocks the caller.
    func write(_ line: String) {
        let stamped = "\(Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current))) \(line)\n"
        let url = url
        queue.async {
            Self.append(stamped, to: url)
        }
    }

    private static func append(_ text: String, to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? UInt64, size > maxBytes {
            let old = url.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        let data = Data(text.utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}
