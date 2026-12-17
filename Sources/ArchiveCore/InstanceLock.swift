import Foundation

/// An exclusive `flock` on a file, held for as long as this object lives, so that only one
/// copy of the app at a time uses its ledger and copies to its destinations.
public final class InstanceLock: @unchecked Sendable {
    private let fd: Int32

    /// Takes the lock, or returns nil if another holder has it. Throws if the lock file
    /// can't be opened.
    public init?(url: URL) throws {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError.current() }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        self.fd = fd
    }

    deinit { close(fd) }
}
