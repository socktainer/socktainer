import ContainerResource
import Foundation
import Logging
import Testing

@testable import socktainer

@Suite("PreStartInjectionStore reports what it cannot read")
struct PreStartInjectionStoreTests {

    private func temporaryStorage() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("socktainer-prestart-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("a container with nothing staged has no mounts")
    func nothingStagedIsNotAnError() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))

        #expect(try await store.mounts(containerId: "never-touched").isEmpty)
    }

    @Test("a staged file becomes one mount at its guest path")
    func stagedFileBecomesAMount() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let source = storage.appendingPathComponent("payload")
        try Data("key".utf8).write(to: source)

        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        try await store.stage(
            containerId: "c1", guestPath: "/etc/keys/service.key", source: source, mode: 0o600)

        let mounts = try await store.mounts(containerId: "c1")
        #expect(mounts.count == 1)
        #expect(mounts.first?.destination == "/etc/keys/service.key")
    }

    @Test("Staged files are kept owner-only in a state directory open to others", arguments: [true, false])
    func stagingIsOwnerOnly(alreadyExists: Bool) async throws {
        let storage = temporaryStorage()
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: storage.path)
        defer { try? FileManager.default.removeItem(at: storage) }
        let staging = storage.appendingPathComponent("socktainer-prestart")
        func mode(_ url: URL) throws -> Int? {
            (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        }
        if alreadyExists {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        }
        let source = storage.appendingPathComponent("source")
        try Data("secret".utf8).write(to: source)

        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        if alreadyExists { #expect(try mode(staging) == 0o700) }
        try await store.stage(containerId: "c1", guestPath: "/etc/k", source: source, mode: 0o644)

        #expect(try mode(staging) == 0o700)
        #expect(try mode(storage) == 0o755)
    }

    @Test("staging the same path again replaces it and keeps one entry")
    func restagingReplacesInPlace() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let first = storage.appendingPathComponent("first")
        let second = storage.appendingPathComponent("second")
        try Data("one".utf8).write(to: first)
        try Data("two".utf8).write(to: second)

        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        try await store.stage(containerId: "c1", guestPath: "/etc/k", source: first, mode: 0o600)
        try await store.stage(containerId: "c1", guestPath: "/etc/k", source: second, mode: 0o600)

        let staged = try await store.pending(containerId: "c1")
        #expect(staged.count == 1)
        let contents = try Data(contentsOf: URL(fileURLWithPath: staged[0].hostPath))
        #expect(String(decoding: contents, as: UTF8.self) == "two")
    }

    @Test("a file staged without a read grant gets one at startup, once", arguments: [nil, "everyone allow readattr"])
    func startupGrantsRead(otherACL: String?) async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let source = storage.appendingPathComponent("payload")
        try Data("hidden".utf8).write(to: source)
        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        try await store.stage(containerId: "c1", guestPath: "/etc/k", source: source, mode: 0o644)
        let file = try #require(try await store.pending(containerId: "c1").first).hostPath
        for arguments in [["-N"], otherACL.map { ["+a", $0] }].compactMap({ $0 }) {
            let chmod = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: arguments + [file])
            chmod.waitUntilExit()
            try #require(chmod.terminationStatus == 0)
        }
        func changeTime() throws -> [Int] {
            var info = stat()
            try #require(lstat(file, &info) == 0)
            return [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }

        await PreStartInjectionStore().configure(storageDirectory: storage, logger: Logger(label: "test"))

        // As a guest may do later.
        try #require(chmod(file, 0) == 0)
        #expect(access(file, R_OK) == 0)
        let granted = try changeTime()
        await PreStartInjectionStore().configure(storageDirectory: storage, logger: Logger(label: "test"))
        #expect(try changeTime() == granted)
    }

    @Test("a file can be staged where a failed copy left a directory, but not over staged files")
    func stageOverDirectory() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let source = storage.appendingPathComponent("payload")
        try Data("tool".utf8).write(to: source)
        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        await #expect(throws: (any Error).self) {
            try await store.stage(
                containerId: "c1", guestPath: "/opt/tool/d/cfg", source: storage.appendingPathComponent("missing"), mode: 0o644)
        }

        try await store.stage(containerId: "c1", guestPath: "/opt/tool", source: source, mode: 0o644)
        #expect(try await store.pending(containerId: "c1").map(\.guestPath) == ["/opt/tool"])

        try await store.stage(containerId: "c1", guestPath: "/etc/d/a", source: source, mode: 0o644)
        await #expect(throws: (any Error).self) {
            try await store.stage(containerId: "c1", guestPath: "/etc/d", source: source, mode: 0o644)
        }
        let staged = try await store.pending(containerId: "c1")
        #expect(staged.map(\.guestPath) == ["/opt/tool", "/etc/d/a"])
        #expect(staged.allSatisfy { FileManager.default.fileExists(atPath: $0.hostPath) })
    }

    @Test("an unreadable manifest is reported, not read as nothing staged")
    func unreadableManifestThrows() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let source = storage.appendingPathComponent("payload")
        try Data("key".utf8).write(to: source)

        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        try await store.stage(
            containerId: "c1", guestPath: "/etc/keys/service.key", source: source, mode: 0o600)

        let manifest =
            storage
            .appendingPathComponent("socktainer-prestart")
            .appendingPathComponent("c1")
            .appendingPathComponent("manifest.json")
        try Data("not json".utf8).write(to: manifest)

        await #expect(throws: PreStartInjectionError.self) {
            _ = try await store.mounts(containerId: "c1")
        }
    }

    @Test("clearing an earlier container keeps what a newer one has under the name, which gets none of its files")
    func clearKeepsNewerContainer() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let source = storage.appendingPathComponent("payload")
        try Data("key".utf8).write(to: source)
        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))

        await store.confirm(try await store.claimCreateOptions(containerId: "old-name", hexId: "old", autoRemove: false))
        try await store.stage(containerId: "old-name", guestPath: "/etc/old", source: source, mode: 0o600)
        try await store.move(from: "old-name", to: "web")
        await store.confirm(try await store.claimCreateOptions(containerId: "web", hexId: "new", autoRemove: true))
        #expect(try await store.mounts(containerId: "web").isEmpty)
        try await store.stage(containerId: "web", guestPath: "/etc/new", source: source, mode: 0o600)

        #expect(await store.claimAutoRemove(containerId: "web", hexId: "old") == .nameReused)
        try await store.clear(containerId: "web", hexId: "old")
        #expect(try await store.mounts(containerId: "web").map(\.destination) == ["/etc/new"])
        #expect(await store.createOptions(containerId: "web").autoRemove)
        try await store.clear(containerId: "web", hexId: "new")
        #expect(try await store.mounts(containerId: "web").isEmpty)
        #expect(await store.createOptions(containerId: "web").autoRemove == false)
    }

    @Test("a file copied into a re-created container before its create is confirmed stays, the earlier one's go")
    func keepsUploadBeforeConfirm() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let source = storage.appendingPathComponent("payload")
        try Data("key".utf8).write(to: source)
        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        await store.confirm(try await store.claimCreateOptions(containerId: "web", hexId: "old", autoRemove: true))
        try await store.stage(containerId: "web", hexId: "old", guestPath: "/etc/old", source: source, mode: 0o600)

        // Removed outside socktainer, then created again.
        let claim = try await store.claimCreateOptions(containerId: "web", hexId: "new", autoRemove: false)
        try await store.stage(containerId: "web", hexId: "new", guestPath: "/etc/new", source: source, mode: 0o600)
        #expect(await store.createOptions(containerId: "web").autoRemove == false)
        await store.confirm(claim)
        #expect(try await store.pending(containerId: "web").map(\.guestPath) == ["/etc/new"])
    }

    @Test("a container renamed without staged files doesn't get those an earlier one left under the name")
    func moveDropsStaleFiles() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let source = storage.appendingPathComponent("payload")
        try Data("key".utf8).write(to: source)
        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        try await store.stage(containerId: "web", guestPath: "/etc/k", source: source, mode: 0o600)

        try await store.move(from: "app", to: "web")
        #expect(try await store.pending(containerId: "web").isEmpty)
    }

    @Test("a container that ran is not rebuilt for staged files, which would discard its rootfs")
    func keepsContainerThatRan() throws {
        var container = try makeContainerSnapshot(nativeId: "staged-\(UUID().uuidString)", networks: [], labels: [:])
        let staged = [Filesystem.virtiofs(source: "/tmp/staged/k", destination: "/etc/k", options: [])]
        #expect(ClientContainerService.mountsForRebuild(of: container, staged: staged)?.map(\.destination) == ["/etc/k"])
        container.startedDate = Date()
        #expect(ClientContainerService.mountsForRebuild(of: container, staged: staged) == nil)
    }

    @Test("moving a container's staged files carries them and its create options to the new name")
    func moveFollowsRename() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let source = storage.appendingPathComponent("payload")
        try Data("key".utf8).write(to: source)

        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        try await store.stage(containerId: "tmp_web-1", guestPath: "/etc/k", source: source, mode: 0o600)
        await store.confirm(try await store.claimCreateOptions(containerId: "tmp_web-1", autoRemove: true))

        try await store.move(from: "tmp_web-1", to: "web-1")

        #expect(try await store.pending(containerId: "tmp_web-1").isEmpty)
        let staged = try await store.pending(containerId: "web-1")
        #expect(staged.count == 1)
        #expect(staged[0].hostPath.contains("/web-1/"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: staged[0].hostPath)) == Data("key".utf8))
        #expect(await store.createOptions(containerId: "web-1").autoRemove)
        #expect(await !store.createOptions(containerId: "tmp_web-1").autoRemove)
    }

    @Test("a create that fails on a taken name leaves the existing container's options and files")
    func failedCreateKeepsExistingOptions() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let source = storage.appendingPathComponent("payload")
        try Data("key".utf8).write(to: source)

        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        await store.confirm(try await store.claimCreateOptions(containerId: "foo", autoRemove: true))
        try await store.stage(containerId: "foo", guestPath: "/etc/k", source: source, mode: 0o600)

        let duplicate = try await store.claimCreateOptions(containerId: "foo", autoRemove: false)
        #expect(await store.createOptions(containerId: "foo").autoRemove)
        await store.withdraw(duplicate)

        #expect(await store.createOptions(containerId: "foo").autoRemove)
        #expect(try await store.pending(containerId: "foo").count == 1)
        let reloaded = PreStartInjectionStore()
        await reloaded.configure(storageDirectory: storage, logger: Logger(label: "test"))
        #expect(await reloaded.createOptions(containerId: "foo").autoRemove)
    }

    @Test(
        "of two creates racing for one name, the one that made the container keeps its options",
        arguments: [true, false])
    func racingCreatesKeepTheWinner(firstWins: Bool) async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))

        let first = try await store.claimCreateOptions(containerId: "foo", autoRemove: true)
        let second = try await store.claimCreateOptions(containerId: "foo", autoRemove: false)
        if firstWins {
            await store.confirm(first)
            await store.withdraw(second)
        } else {
            await store.confirm(second)
            await store.withdraw(first)
        }

        #expect(await store.createOptions(containerId: "foo").autoRemove == firstWins)
        let reloaded = PreStartInjectionStore()
        await reloaded.configure(storageDirectory: storage, logger: Logger(label: "test"))
        #expect(await reloaded.createOptions(containerId: "foo").autoRemove == firstWins)
    }

    @Test("a create in flight is on disk, so the container it makes keeps its options across a restart")
    func claimIsPersistedBeforeConfirmation() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))

        _ = try await store.claimCreateOptions(containerId: "foo", autoRemove: true)

        let reloaded = PreStartInjectionStore()
        await reloaded.configure(storageDirectory: storage, logger: Logger(label: "test"))
        #expect(await reloaded.createOptions(containerId: "foo").autoRemove)
    }

    @Test("a move that fails leaves staged files and create options under the old name")
    func failedMoveLeavesEverythingInPlace() async throws {
        let storage = temporaryStorage()
        let stagingRoot = storage.appendingPathComponent("socktainer-prestart")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagingRoot.path)
            try? FileManager.default.removeItem(at: storage)
        }
        let source = storage.appendingPathComponent("payload")
        try Data("key".utf8).write(to: source)

        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        try await store.stage(containerId: "tmp_web-1", guestPath: "/etc/k", source: source, mode: 0o600)
        await store.confirm(try await store.claimCreateOptions(containerId: "tmp_web-1", autoRemove: true))
        // No entry can be renamed inside a directory that cannot be written.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stagingRoot.path)

        await #expect(throws: (any Error).self) {
            try await store.move(from: "tmp_web-1", to: "web-1")
        }

        #expect(await store.createOptions(containerId: "tmp_web-1").autoRemove)
        #expect(await !store.createOptions(containerId: "web-1").autoRemove)
        #expect(try await store.pending(containerId: "tmp_web-1").count == 1)
        #expect(try await store.pending(containerId: "web-1").isEmpty)
        let reloaded = PreStartInjectionStore()
        await reloaded.configure(storageDirectory: storage, logger: Logger(label: "test"))
        #expect(await reloaded.createOptions(containerId: "tmp_web-1").autoRemove)
        #expect(await !reloaded.createOptions(containerId: "web-1").autoRemove)
    }

    @Test("moving back undoes a move, even over a record left by a container gone since")
    func movingBackUndoesAMove() async throws {
        let storage = temporaryStorage()
        defer { try? FileManager.default.removeItem(at: storage) }
        let source = storage.appendingPathComponent("payload")
        try Data("key".utf8).write(to: source)

        let store = PreStartInjectionStore()
        await store.configure(storageDirectory: storage, logger: Logger(label: "test"))
        try await store.stage(containerId: "tmp_web-1", guestPath: "/etc/k", source: source, mode: 0o600)
        await store.confirm(try await store.claimCreateOptions(containerId: "web-1", autoRemove: true))

        try await store.move(from: "tmp_web-1", to: "web-1")
        #expect(await !store.createOptions(containerId: "web-1").autoRemove)
        try await store.move(from: "web-1", to: "tmp_web-1")

        #expect(await !store.createOptions(containerId: "tmp_web-1").autoRemove)
        #expect(await !store.createOptions(containerId: "web-1").autoRemove)
        #expect(try await store.pending(containerId: "web-1").isEmpty)
        let staged = try await store.pending(containerId: "tmp_web-1")
        #expect(staged.count == 1)
        #expect(staged[0].hostPath.contains("/tmp_web-1/"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: staged[0].hostPath)) == Data("key".utf8))
    }
}
