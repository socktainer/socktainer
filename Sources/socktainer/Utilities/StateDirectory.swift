import Foundation
import Vapor

/// Where socktainer keeps the state of its own it persists: restart-policy overrides and
/// container lifecycle records (`RestartPolicyOverrideStore`), files staged for containers
/// not started yet and their create options (`PreStartInjectionStore`), and the generated
/// `/etc/hosts` files (`ExtraHostsFile`). By default, Apple Container's application support
/// directory, beside the containers they belong to. A second socktainer — a tool's private
/// instance, say — needs a directory of its own: each instance rewrites these files whole
/// from its own memory, so two sharing them would overwrite each other's records.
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

enum StateDirectoryError: Error, CustomStringConvertible, Equatable {
    case relativePath(path: String, source: String)

    var description: String {
        switch self {
        case .relativePath(let path, let source):
            return "Invalid \(source) '\(path)': the state directory must be absolute"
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
