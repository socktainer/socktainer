import Foundation
import Testing

@testable import socktainer

@Suite("StateDirectory")
struct StateDirectoryTests {
    private let defaultDirectory = URL(fileURLWithPath: "/Users/test/Library/Application Support/com.apple.container")

    @Test("No flag nor env: Apple Container's application support directory")
    func defaultsToAppleContainerAppSupport() throws {
        #expect(try StateDirectory.resolve(flag: nil, environment: [:], defaultDirectory: defaultDirectory) == defaultDirectory)
    }

    @Test("SOCKTAINER_STATE_DIR moves it, an empty one is ignored")
    func envMovesIt() throws {
        let moved = try StateDirectory.resolve(
            flag: nil, environment: ["SOCKTAINER_STATE_DIR": "/tmp/skt-state"], defaultDirectory: defaultDirectory)
        #expect(moved.path == "/tmp/skt-state")
        let ignored = try StateDirectory.resolve(
            flag: nil, environment: ["SOCKTAINER_STATE_DIR": ""], defaultDirectory: defaultDirectory)
        #expect(ignored == defaultDirectory)
    }

    @Test("--state-dir wins over SOCKTAINER_STATE_DIR, and is standardized")
    func flagWinsOverEnv() throws {
        let resolved = try StateDirectory.resolve(
            flag: "/tmp/skt-flag/./sub/..", environment: ["SOCKTAINER_STATE_DIR": "/tmp/skt-env"],
            defaultDirectory: defaultDirectory)
        #expect(resolved.path == "/tmp/skt-flag")
    }

    @Test("A relative path is refused, naming its source")
    func relativePathRefused() {
        #expect(throws: StateDirectoryError.relativePath(path: "state", source: "--state-dir")) {
            try StateDirectory.resolve(flag: "state", environment: [:], defaultDirectory: defaultDirectory)
        }
        #expect(throws: StateDirectoryError.relativePath(path: "state", source: "SOCKTAINER_STATE_DIR")) {
            try StateDirectory.resolve(flag: nil, environment: ["SOCKTAINER_STATE_DIR": "state"], defaultDirectory: defaultDirectory)
        }
    }

    @Test("The default directory is recognized however it is spelled")
    func recognizesDefault() throws {
        let path = StateDirectory.appleContainerAppSupport.path
        #expect(StateDirectory.isDefault(try StateDirectory.resolve(flag: nil, environment: [:])))
        #expect(StateDirectory.isDefault(try StateDirectory.resolve(flag: path + "/", environment: [:])))
        #expect(!StateDirectory.isDefault(try StateDirectory.resolve(flag: "/tmp/skt-state", environment: [:])))
    }

    @Test("A missing state directory is created owner-only; an existing one is left as it is")
    func prepareCreatesOwnerOnly() throws {
        let directory = URL(fileURLWithPath: "/tmp/skt-state-\(UUID().uuidString.prefix(8))/nested")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }

        try StateDirectory.prepare(directory)
        let created = try FileManager.default.attributesOfItem(atPath: directory.path)
        #expect((created[.posixPermissions] as? NSNumber)?.intValue == 0o700)

        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: directory.path)
        try StateDirectory.prepare(directory)
        let kept = try FileManager.default.attributesOfItem(atPath: directory.path)
        #expect((kept[.posixPermissions] as? NSNumber)?.intValue == 0o750)
    }

    @Test("A state directory is held by one instance at a time, whatever path names it")
    func lockIsExclusive() throws {
        let parent = URL(fileURLWithPath: "/tmp/skt-lock-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appendingPathComponent("state")
        let link = parent.appendingPathComponent("link")

        var held: StateDirectoryLock? = try StateDirectoryLock(directory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        #expect(throws: StateDirectoryError.inUse(path: directory.path)) { try StateDirectoryLock(directory) }
        #expect(throws: StateDirectoryError.inUse(path: link.path)) { try StateDirectoryLock(link) }
        _ = try StateDirectoryLock(parent.appendingPathComponent("other"))

        // The lock file stays, and does not count once its holder is gone.
        withExtendedLifetime(held) {}
        held = nil
        _ = try StateDirectoryLock(directory)
    }

    @Test("A child process does not keep the state directory held")
    func lockIsNotInherited() throws {
        let directory = URL(fileURLWithPath: "/tmp/skt-lock-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: directory) }
        var held: StateDirectoryLock? = try StateDirectoryLock(directory)
        var child = pid_t()
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("30"), nil]
        defer { arguments.forEach { free($0) } }
        try #require(posix_spawn(&child, "/bin/sleep", nil, nil, &arguments, nil) == 0)
        defer {
            kill(child, SIGKILL)
            waitpid(child, nil, 0)
        }
        withExtendedLifetime(held) {}
        held = nil
        _ = try StateDirectoryLock(directory)
    }
}

/// `ExtraHostsFile.root` is process-wide, so its tests run one at a time and put the
/// default back.
@Suite("ExtraHostsFile state directory", .serialized)
struct ExtraHostsFileStateDirectoryTests {

    @Test("Generated hosts files go under the configured state directory")
    func generatedFilesFollowStateDirectory() throws {
        let stateDirectory = URL(fileURLWithPath: "/tmp/skt-hosts-\(UUID().uuidString.prefix(8))")
        ExtraHostsFile.configure(stateDirectory: stateDirectory)
        defer {
            ExtraHostsFile.configure(stateDirectory: StateDirectory.appleContainerAppSupport)
            try? FileManager.default.removeItem(at: stateDirectory)
        }

        #expect(ExtraHostsFile.root == stateDirectory.appendingPathComponent("socktainer-hosts"))
        let generated = try ExtraHostsFile.create(extraHosts: ["foo:10.1.2.3"], hostname: "web")
        let directory = stateDirectory.appendingPathComponent("socktainer-hosts").appendingPathComponent(generated.label)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("hosts").path))

        ExtraHostsFile.remove(labels: [ExtraHostsFile.label: generated.label])
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}
