import Foundation
import Vapor

public enum UnixSocketError: Error, CustomStringConvertible {
    case missingHomeDirectory
    case relativeSocketPath(path: String, source: String)
    case socketPathTooLong(path: String, source: String, maxBytes: Int)
    case socketDirectoryNotPrivate(directory: String, permissions: Int)
    case socketDirectoryGrantsAccess(directory: String)
    case notASocket(path: String)
    case socketInUse(path: String)
    case socketCheckFailed(path: String, reason: String)

    public var description: String {
        switch self {
        case .missingHomeDirectory:
            return "HOME is not set, so the default socket path ($HOME/.socktainer/container.sock) is unknown"
        case .relativeSocketPath(let path, let source):
            return "Invalid \(source) '\(path)': the socket path must be absolute"
        case .socketPathTooLong(let path, let source, let maxBytes):
            return "Invalid \(source) '\(path)': a Unix socket path is limited to \(maxBytes) bytes"
        case .socketDirectoryNotPrivate(let directory, let permissions):
            return
                "The socket's directory \(directory) is open to other users (mode \(String(permissions, radix: 8))): "
                + "the socket in it is open to all users, so the directory must be owner-only (chmod 700), or not exist yet"
        case .socketDirectoryGrantsAccess(let directory):
            return
                "The socket's directory \(directory) has an access control list that grants access to it: "
                + "the socket in it is open to all users, so the directory must be owner-only (chmod -N removes the list)"
        case .notASocket(let path):
            return "\(path) already exists and is not a socket: not replacing it"
        case .socketInUse(let path):
            return "another process, probably another socktainer, is serving on \(path): stop it, or use another path (--socket-path)"
        case .socketCheckFailed(let path, let reason):
            return "cannot tell whether a process is serving on \(path) (\(reason)): not replacing it, remove it if none is"
        }
    }
}

/// The longest path a Unix socket can be bound to: `sockaddr_un.sun_path` less its NUL.
let maxUnixSocketPathBytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

/// Where the API socket is bound, and whether that is the default path.
struct SocketPathChoice: Equatable {
    let path: String
    let isDefault: Bool
}

/// Resolves the path the API socket is bound to: `--socket-path` > `SOCKTAINER_SOCKET_PATH`
/// env > `$HOME/.socktainer/container.sock`. A custom path lets a second socktainer run
/// beside the default one (e.g. a tool's private instance) without taking its socket over,
/// as the default path is refused while an instance serves on it. Throws on a relative or
/// over-long path, in either source, rather than failing later at bind time.
func resolveSocketPath(
    flag: String?,
    environment: [String: String] = ProcessInfo.processInfo.environment
) throws -> SocketPathChoice {
    let custom: (path: String, source: String)?
    if let flag {
        custom = (flag, "--socket-path")
    } else if let env = environment["SOCKTAINER_SOCKET_PATH"], !env.isEmpty {
        custom = (env, "SOCKTAINER_SOCKET_PATH")
    } else {
        custom = nil
    }
    guard let custom else {
        guard let home = environment["HOME"], !home.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UnixSocketError.missingHomeDirectory
        }
        return SocketPathChoice(path: containerSocketPath(homeDirectory: home), isDefault: true)
    }
    guard custom.path.hasPrefix("/") else {
        throw UnixSocketError.relativeSocketPath(path: custom.path, source: custom.source)
    }
    let path = URL(fileURLWithPath: custom.path).standardizedFileURL.path
    guard path.utf8.count <= maxUnixSocketPathBytes else {
        throw UnixSocketError.socketPathTooLong(path: path, source: custom.source, maxBytes: maxUnixSocketPathBytes)
    }
    return SocketPathChoice(path: path, isDefault: false)
}

/// The path the API socket was bound to, set at startup; read where the socket's own path
/// is handed on (the docker.sock relay).
struct ControlSocketPathKey: StorageKey {
    typealias Value = String
}

/// Holds the API socket's path for this instance until the application shuts down.
private struct SocketLockKey: StorageKey {
    typealias Value = FileLock
}

extension Application {
    /// The path the API socket is bound to, once `prepareUnixSocket(for:socketPath:)` ran.
    var controlSocketPath: String? {
        storage[ControlSocketPathKey.self]
    }
}

func socketDirectory(homeDirectory: String) -> String {
    "\(homeDirectory)/.socktainer"
}

func containerSocketPath(homeDirectory: String) -> String {
    "\(socketDirectory(homeDirectory: homeDirectory))/container.sock"
}

public func prepareUnixSocket(for app: Application, homeDirectory: String? = nil) throws {
    guard let homeDir = homeDirectory else {
        throw UnixSocketError.missingHomeDirectory
    }
    try prepareUnixSocket(for: app, socketPath: containerSocketPath(homeDirectory: homeDir), isDefaultPath: true)
}

/// Binds the server to `socketPath`, replacing a stale socket file there, but not one
/// another process still serves on, which clients could no longer reach. The socket itself
/// is opened to all users (see `openSocketToAllUsers`), so its directory is what keeps other
/// host users out, and must be owner-only (0700). The default one, `~/.socktainer`, is
/// socktainer's own: it is created or corrected to 0700. A custom socket's directory is
/// created 0700 when missing, but an existing one is only checked — it may be a directory
/// the user relies on (their home, say), whose mode is not socktainer's to change.
func prepareUnixSocket(for app: Application, socketPath: String, isDefaultPath: Bool) throws {
    let socketDirectory = (socketPath as NSString).deletingLastPathComponent

    if isDefaultPath {
        try restrictDirectoryToOwner(at: socketDirectory)
    } else {
        try requireOwnerOnlyDirectory(at: socketDirectory)
    }

    if !isDefaultPath {
        // Before a lock file is created beside it.
        _ = try socketExists(at: socketPath)
    }
    // The socket is bound much later, once the app is configured: until then, only the lock
    // tells another instance starting on the same path that it is taken.
    guard let lock = try FileLock(path: socketPath + ".lock"), try !isSocketInUse(at: socketPath) else {
        throw UnixSocketError.socketInUse(path: socketPath)
    }
    if isDefaultPath {
        if FileManager.default.fileExists(atPath: socketPath) {
            try FileManager.default.removeItem(atPath: socketPath)
        }
    } else {
        try removeStaleSocket(at: socketPath)
    }

    app.http.server.configuration.hostname = ""
    app.http.server.configuration.port = 0
    app.http.server.configuration.address = .unixDomainSocket(path: socketPath)
    app.storage[ControlSocketPathKey.self] = socketPath
    app.storage[SocketLockKey.self] = lock
}

func restrictDirectoryToOwner(at path: String) throws {
    let fileManager = FileManager.default
    if fileManager.fileExists(atPath: path) {
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    } else {
        try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
}

/// Whether a process accepts connections on the socket at `path`. Only a refused connection
/// tells that the process it was bound by is gone: throws when the check fails otherwise,
/// rather than have a socket in use removed.
func isSocketInUse(at path: String) throws -> Bool {
    func checkFailed(_ code: Int32) -> UnixSocketError {
        .socketCheckFailed(path: path, reason: String(cString: strerror(code)))
    }
    // Too long for any process to be serving on it.
    guard path.utf8.count <= maxUnixSocketPathBytes else { return false }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw checkFailed(errno) }
    defer { close(fd) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if connected == 0 { return true }
    let code = errno
    // ENOTSOCK: a file or directory, which the caller deals with.
    guard code == ECONNREFUSED || code == ENOENT || code == ENOTSOCK else { throw checkFailed(code) }
    return false
}

/// Whether there is a socket at `path`. Throws when anything else is there: a custom path may
/// name a file or directory of the user's by mistake.
private func socketExists(at path: String) throws -> Bool {
    var info = stat()
    guard lstat(path, &info) == 0 else {
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return false
    }
    guard info.st_mode & S_IFMT == S_IFSOCK else {
        throw UnixSocketError.notASocket(path: path)
    }
    return true
}

/// Removes the socket left at `path`, if any. Throws when anything else is there.
func removeStaleSocket(at path: String) throws {
    guard try socketExists(at: path) else { return }
    guard unlink(path) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// Creates `path` owner-only (0700) when missing; throws when it is open to group or other
/// users, through its mode or its access control list (which a new directory may inherit).
func requireOwnerOnlyDirectory(at path: String) throws {
    let fileManager = FileManager.default
    guard fileManager.fileExists(atPath: path) else {
        var missing = [path]
        while let parent = missing.last.map({ ($0 as NSString).deletingLastPathComponent }), !fileManager.fileExists(atPath: parent) {
            missing.append(parent)
        }
        try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try requireNoAccessGrants(at: path)
        } catch {
            // Leave nothing behind; rmdir keeps a directory something was put in meanwhile.
            missing.forEach { rmdir($0) }
            throw error
        }
        return
    }
    // stat, not attributesOfItem, which reports a symlink's own mode (/tmp is one on macOS).
    var info = stat()
    guard stat(path, &info) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let permissions = Int(info.st_mode & 0o7777)
    guard permissions & 0o077 == 0 else {
        throw UnixSocketError.socketDirectoryNotPrivate(directory: path, permissions: permissions)
    }
    try requireNoAccessGrants(at: path)
}

/// Throws when the access control list of `path` grants anything: it applies on top of the
/// mode, which does not show it. Deny entries are fine, macOS puts one on home directories.
private func requireNoAccessGrants(at path: String) throws {
    guard let acl = acl_get_file(path, ACL_TYPE_EXTENDED) else {
        // ENOENT: no list, as the directory exists.
        guard errno == ENOENT || errno == ENOTSUP || errno == EOPNOTSUPP else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return
    }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    var entry: acl_entry_t?
    var position = ACL_FIRST_ENTRY
    while acl_get_entry(acl, Int32(position.rawValue), &entry) == 0 {
        position = ACL_NEXT_ENTRY
        var tag = ACL_UNDEFINED_TAG
        guard acl_get_tag_type(entry, &tag) == 0, tag == ACL_EXTENDED_DENY else {
            throw UnixSocketError.socketDirectoryGrantsAccess(directory: path)
        }
    }
}

/// The docker.sock relay mirrors this socket's mode onto the root-owned guest-side socket
/// (apple/container >= 1.1.0), so 0666 is what lets non-root guest processes connect; the
/// 0700 parent directory keeps other host users out despite the world-writable socket.
func openSocketToAllUsers(at path: String) throws {
    try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: path)
}
