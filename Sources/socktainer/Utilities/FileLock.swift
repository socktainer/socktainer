import Foundation

/// An exclusive lock on a file, held for as long as this object lives. The system releases it
/// when the process ends, however it does; the file itself is left there, as removing it would
/// let two processes hold locks on different files at the same path.
final class FileLock: Sendable {
    let fd: Int32

    /// Creates the file at `path` if missing. Returns nil when the lock is already held.
    init?(path: String) throws {
        // O_CLOEXEC: a child process must not keep the lock past this one.
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            guard code == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            return nil
        }
        self.fd = fd
    }

    deinit {
        // Closing alone would leave it held by a child process being spawned at this moment,
        // which has a copy of the descriptor until it executes its program.
        flock(fd, LOCK_UN)
        close(fd)
    }
}
