import Foundation
import Vapor

/// Where socktainer keeps the state of its own it persists: restart-policy overrides and
/// container lifecycle records (`RestartPolicyOverrideStore`), files staged for containers
/// not started yet and their create options (`PreStartInjectionStore`), and the generated
/// `/etc/hosts` files (`ExtraHostsFile`). By default, Apple Container's application support
/// directory, beside the containers they belong to. A second socktainer — a tool's private
/// instance, say — needs a directory of its own: each instance rewrites these files whole
/// from its own memory, so two sharing them would overwrite each other's records
/// (`StateDirectoryLock` keeps them from it).
enum StateDirectory {
    /// Apple Container's application support directory, where its own data lives.
    static var appleContainerAppSupport: URL {
        URL(fileURLWithPath: "\(NSHomeDirectory())/Library/Application Support/com.apple.container")
    }

    /// Compares paths: the URLs of a same directory differ by a trailing slash.
    static func isDefault(_ directory: URL) -> Bool {
        directory.standardizedFileURL.path == appleContainerAppSupport.standardizedFileURL.path
    }

    /// `--state-dir` > `SOCKTAINER_STATE_DIR` env > Apple Container's application support
    /// directory. Throws on a relative path in either source.
    static func resolve(
        flag: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaultDirectory: URL = appleContainerAppSupport
    ) throws -> URL {
        let custom: (path: String, source: String)?
        if let flag {
            custom = (flag, "--state-dir")
        } else if let env = environment["SOCKTAINER_STATE_DIR"], !env.isEmpty {
            custom = (env, "SOCKTAINER_STATE_DIR")
        } else {
            custom = nil
        }
        guard let custom else { return defaultDirectory }
        guard custom.path.hasPrefix("/") else {
            throw StateDirectoryError.relativePath(path: custom.path, source: custom.source)
        }
        return URL(fileURLWithPath: custom.path, isDirectory: true).standardizedFileURL
    }

    /// Creates a custom state directory, owner-only (0700), when it is missing: it holds files
    /// clients uploaded for their containers, secrets included. Not called for the default
    /// one, which is Apple Container's to create.
    static func prepare(_ directory: URL) throws {
        guard !FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
}

/// Holds a state directory for one instance, for as long as this object lives: instances
/// rewrite the files in it whole from their own memory. The system releases the lock when the
/// process ends, however it does; the lock file itself is left there.
final class StateDirectoryLock {
    static let fileName = "socktainer.lock"

    let fd: Int32

    /// Throws `StateDirectoryError.inUse` when another instance holds `directory`, which is
    /// created if missing (Apple Container's, before its service first ran).
    init(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // O_CLOEXEC: a child process must not keep the lock past this one.
        let fd = open(directory.appendingPathComponent(Self.fileName).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            guard code == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            throw StateDirectoryError.inUse(path: directory.path)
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

enum StateDirectoryError: Error, CustomStringConvertible, Equatable {
    case relativePath(path: String, source: String)
    case inUse(path: String)

    var description: String {
        switch self {
        case .relativePath(let path, let source):
            return "Invalid \(source) '\(path)': the state directory must be absolute"
        case .inUse(let path):
            return
                "another socktainer is running with the state directory \(path): stop it, "
                + "or give this one its own socket and state directory (--socket-path, --state-dir)"
        }
    }
}

struct StateDirectoryKey: StorageKey {
    typealias Value = URL
}

extension Application {
    /// The directory socktainer's own state is kept in (see `StateDirectory`); Apple
    /// Container's application support directory unless `--state-dir` moved it.
    var stateDirectory: URL {
        storage[StateDirectoryKey.self] ?? StateDirectory.appleContainerAppSupport
    }

    /// Whether this instance enforces restart policies: only the default one does. Every
    /// instance sees every container and its policy, but only the one a container is stopped
    /// through knows the stop was wanted, so a second one enforcing policies too would restart
    /// containers the user stopped. An instance with a state directory of its own refuses
    /// restart policies instead (see `RestartPolicyManager.validatePolicy`).
    var enforcesRestartPolicies: Bool {
        StateDirectory.isDefault(stateDirectory)
    }
}
