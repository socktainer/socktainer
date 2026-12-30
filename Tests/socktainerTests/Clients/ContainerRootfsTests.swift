import ContainerResource
import Foundation
import Testing

@testable import socktainer

@Suite("ContainerRootfs — socktainer-owned rootfs provisioned at create")
struct ContainerRootfsTests {
    private static let webId = DockerContainerID.hexId(nativeId: "web", createdAt: Date(timeIntervalSince1970: 1_766_500_000))
    private static let recreatedWebId = DockerContainerID.hexId(nativeId: "web", createdAt: Date(timeIntervalSince1970: 1_766_500_042))
    private static let apiId = DockerContainerID.hexId(nativeId: "api", createdAt: Date(timeIntervalSince1970: 1_766_500_000))
    private static let siblingId = DockerContainerID.hexId(nativeId: "web-2", createdAt: Date(timeIntervalSince1970: 1_766_500_000))

    @Test("provisioning clones the image snapshot into a new owned file and leaves the snapshot untouched")
    func provisionClonesSnapshotIntoOwnedFile() throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")

        let override = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)

        let owned = URL(fileURLWithPath: override.source)
        #expect(owned.deletingLastPathComponent().resolvingSymlinksInPath() == fixture.rootfs.ownedDirectory.resolvingSymlinksInPath())
        #expect(override.destination == "/")
        #expect(override.isBlock)
        #expect(!override.options.contains("ro"))
        #expect(try String(contentsOf: owned, encoding: .utf8) == "image-ext4")
        #expect(try String(contentsOf: URL(fileURLWithPath: snapshot.source), encoding: .utf8) == "image-ext4")
    }

    @Test("a read-only container's override is mounted ro, like Apple's own clone")
    func readOnlyProvisionMountsRo() throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")

        let override = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: true)

        #expect(override.options.contains("ro"))
    }

    @Test("provisioning twice for one name never touches the file the first container owns")
    func duplicateNameProvisionKeepsExistingFile() throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let first = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: "web", override: first)
        try "written by docker cp".write(toFile: first.source, atomically: true, encoding: .utf8)

        let second = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)

        #expect(second.source != first.source)
        #expect(try String(contentsOfFile: first.source, encoding: .utf8) == "written by docker cp")
    }

    @Test("the writable rootfs is the recorded owned file, Apple's bundle file for a legacy container")
    func writablePathFollowsRecordedOverride() throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        try fixture.recordCreate(containerId: "legacy", override: nil)
        #expect(fixture.rootfs.writablePath(containerId: "legacy") == fixture.bundleRootfs(containerId: "legacy"))

        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let override = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: "web", override: override)
        #expect(fixture.rootfs.writablePath(containerId: "web").path == override.source)
    }

    @Test("an override outside socktainer's folder is not treated as owned")
    func foreignOverrideIsNotOwned() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let machineFile = fixture.appSupport.appendingPathComponent("machines/dev/rootfs.ext4")
        try FileManager.default.createDirectory(at: machineFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("machine".utf8).write(to: machineFile)
        let machineRootfs = Filesystem.block(format: "ext4", source: machineFile.path, destination: "/", options: [])
        try fixture.recordCreate(containerId: "machine-dev", override: machineRootfs)

        #expect(fixture.rootfs.override(containerId: "machine-dev") == nil)
        try await fixture.rootfs.deleting(containerId: "machine-dev") {}
        #expect(FileManager.default.fileExists(atPath: machineFile.path))
    }

    @Test("an owned rootfs does not make a container look booted; Apple's rootfs.json does")
    func hasBootedFollowsBundleRootfsDescription() throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let override = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: "web", override: override)

        #expect(!fixture.rootfs.hasBooted(containerId: "web"))

        try fixture.writeBundleFile(containerId: "web", name: "rootfs.json")
        #expect(fixture.rootfs.hasBooted(containerId: "web"))
    }

    @Test("a legacy container that booted before this change still counts as booted")
    func legacyBundleRootfsCountsAsBooted() throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        try fixture.writeBundleFile(containerId: "legacy", name: "rootfs.ext4")

        #expect(fixture.rootfs.hasBooted(containerId: "legacy"))
    }

    @Test("a rebuilt container gets back the exact recorded override, ro included")
    func overrideIsTheRecordedOne() throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let override = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: true)
        try fixture.recordCreate(containerId: "web", override: override)

        let recorded = try #require(fixture.rootfs.override(containerId: "web"))
        #expect(recorded.source == override.source)
        #expect(recorded.options == override.options)
        #expect(recorded.type == override.type)
        #expect(fixture.rootfs.override(containerId: "unknown") == nil)
    }

    @Test("a failed adoption removes the rootfs it provisioned and rethrows")
    func failedAdoptionRemovesProvisionedRootfs() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")

        var provisioned: String?
        await #expect(throws: NativeCallRejected.self) {
            try await fixture.rootfs.withProvisionedRootfs(hexId: Self.webId, cloning: snapshot, readOnly: false) { override in
                provisioned = override.source
                throw NativeCallRejected()
            }
        }
        let source = try #require(provisioned)
        #expect(!FileManager.default.fileExists(atPath: source))
    }

    @Test("a successful adoption hands over the owned rootfs and keeps it")
    func successfulAdoptionKeepsRootfs() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")

        var received: Filesystem?
        try await fixture.rootfs.withProvisionedRootfs(hexId: Self.webId, cloning: snapshot, readOnly: false) { override in
            received = override
        }

        let override = try #require(received)
        #expect(FileManager.default.fileExists(atPath: override.source))
    }

    @Test("the image snapshot to clone is the one Apple Container recorded at create")
    func imageSnapshotComesFromTheRecord() throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        try fixture.recordCreate(containerId: "web", override: nil, imageSnapshot: snapshot)

        #expect(fixture.rootfs.imageSnapshot(containerId: "web")?.source == snapshot.source)
        #expect(fixture.rootfs.imageSnapshot(containerId: "unknown") == nil)
    }

    @Test("deleting a container removes the owned rootfs its record named before the bundle went away")
    func deletingRemovesRecordedFile() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let override = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: "web", override: override)

        try await fixture.rootfs.deleting(containerId: "web") {
            try FileManager.default.removeItem(at: fixture.appSupport.appendingPathComponent("containers/web"))
        }

        #expect(!FileManager.default.fileExists(atPath: override.source))
    }

    @Test("a failed native delete keeps the rootfs the container still owns")
    func failedDeleteKeepsRootfs() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let override = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: "web", override: override)

        await #expect(throws: NativeCallRejected.self) {
            try await fixture.rootfs.deleting(containerId: "web") { throw NativeCallRejected() }
        }

        #expect(FileManager.default.fileExists(atPath: override.source))
    }

    @Test("a --rm container reaped by Apple loses its rootfs even though its record is gone")
    func reapedContainerLosesItsRootfs() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let reaped = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        let sibling = try fixture.rootfs.provision(hexId: Self.siblingId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: "web-2", override: sibling)

        await fixture.rootfs.releaseReaped(hexId: Self.webId, retries: 0)

        #expect(!FileManager.default.fileExists(atPath: reaped.source))
        #expect(FileManager.default.fileExists(atPath: sibling.source))
    }

    @Test("a reaped --rm container never takes the rootfs a renamed container still owns under its old name")
    func reapedNameReuseKeepsRenamedContainersRootfs() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let renamedFromWeb = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: "api", override: renamedFromWeb)
        let reaped = try fixture.rootfs.provision(hexId: Self.recreatedWebId, cloning: snapshot, readOnly: false)

        await fixture.rootfs.releaseReaped(hexId: Self.recreatedWebId, retries: 0)

        #expect(FileManager.default.fileExists(atPath: renamedFromWeb.source))
        #expect(!FileManager.default.fileExists(atPath: reaped.source))
    }

    @Test("a late --rm cleanup keeps the rootfs being filled for a container created since under the same name")
    func reapedKeepsReplacementsRootfs() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let reaped = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        let notRecordedYet = try fixture.rootfs.provision(hexId: Self.recreatedWebId, cloning: snapshot, readOnly: false)

        await fixture.rootfs.releaseReaped(hexId: Self.webId, retries: 0)

        #expect(!FileManager.default.fileExists(atPath: reaped.source))
        #expect(FileManager.default.fileExists(atPath: notRecordedYet.source))
    }

    @Test("a --rm container renamed after its upload loses its rootfs once reaped")
    func reapedAfterRenameLosesItsRootfs() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let owned = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)

        await ContainerAutoRemoveCleanup.perform(
            hexId: Self.webId, nativeId: "api", fallbackImage: "nginx:1.27", fallbackLabels: [:],
            dnsServer: nil, broadcaster: nil, rootfs: fixture.rootfs, removeVolumes: { _ in }
        ).value

        #expect(!FileManager.default.fileExists(atPath: owned.source))
    }

    @Test("--rm cleanup returns without waiting for Apple to delete the record, and the rootfs goes once it has")
    func cleanupDoesNotWaitForTheRecord() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let nativeId = "web-\(UUID().uuidString.lowercased())"
        let hexId = DockerContainerID.hexId(nativeId: nativeId, createdAt: Date(timeIntervalSince1970: 1_766_500_000))
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let owned = try fixture.rootfs.provision(hexId: hexId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: nativeId, override: owned)
        await ContainerInfoCache.shared.set(hexId: hexId, nativeId: nativeId, image: "nginx:1.27", labels: [:])

        let rootfsRelease = await ContainerAutoRemoveCleanup.perform(
            hexId: hexId, nativeId: nativeId, fallbackImage: "nginx:1.27", fallbackLabels: [:],
            dnsServer: nil, broadcaster: nil, rootfs: fixture.rootfs, removeVolumes: { _ in })
        #expect(await ContainerInfoCache.shared.get(id: hexId) == nil)
        #expect(FileManager.default.fileExists(atPath: owned.source))
        try FileManager.default.removeItem(at: fixture.appSupport.appendingPathComponent("containers/\(nativeId)"))
        await rootfsRelease.value

        #expect(!FileManager.default.fileExists(atPath: owned.source))
    }

    @Test("a --rm container's rootfs goes once Apple deletes its record")
    func releaseWaitsForAppleToDeleteTheRecord() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let owned = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: "web", override: owned)
        let bundle = fixture.rootfs.appSupport.appendingPathComponent("containers/web")

        async let appleReap: Void = {
            try await Task.sleep(for: .milliseconds(50))
            try FileManager.default.removeItem(at: bundle)
        }()
        await fixture.rootfs.releaseReaped(hexId: Self.webId, retryDelay: .milliseconds(20))
        try await appleReap

        #expect(!FileManager.default.fileExists(atPath: owned.source))
    }

    @Test("a --rm container's rootfs that cannot be deleted at first is tried again")
    func releaseRetriesFailedDeletion() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let owned = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        let directory = fixture.rootfs.ownedDirectory.path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)

        async let writableAgain: Void = {
            try await Task.sleep(for: .milliseconds(50))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
        }()
        await fixture.rootfs.releaseReaped(hexId: Self.webId, retryDelay: .milliseconds(20))
        try await writableAgain

        #expect(!FileManager.default.fileExists(atPath: owned.source))
    }

    @Test("releasing a container that still has its record keeps the file it owns")
    func releaseKeepsRecordedFile() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let recreated = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: "web", override: recreated)

        await fixture.rootfs.releaseReaped(hexId: Self.webId, retries: 0)

        #expect(FileManager.default.fileExists(atPath: recreated.source))
    }

    @Test("disk usage counts the owned rootfs Apple's bundle measurement cannot see")
    func ownedRootfsCountsTowardDiskUsage() throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: String(repeating: "x", count: 1_048_576))
        let override = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: "web", override: override)

        #expect(fixture.rootfs.ownedAllocatedSize(containerId: "web") >= 1_048_576)
        #expect(fixture.rootfs.ownedAllocatedSize(containerId: "legacy") == 0)
    }

    @Test("a record socktainer cannot read makes the sweep delete nothing rather than guess")
    func unreadableRecordStopsSweep() async throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let owned = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.writeBundleFile(containerId: "web", name: "runtime-configuration.json", data: Data("{\"options\":".utf8))

        #expect(fixture.rootfs.sweep().isEmpty)
        await fixture.rootfs.releaseReaped(hexId: Self.webId, retries: 0)
        #expect(FileManager.default.fileExists(atPath: owned.source))
    }

    @Test("a record whose create options moved elsewhere makes the sweep delete nothing")
    func recordWithoutOptionsStopsSweep() throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let owned = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.writeBundleFile(containerId: "web", name: "runtime-configuration.json", data: Data("{\"runtimeData\":\"\"}".utf8))

        #expect(fixture.rootfs.sweep().isEmpty)
        #expect(FileManager.default.fileExists(atPath: owned.source))
    }

    @Test("the startup sweep deletes owned files no container record names and keeps the rest")
    func sweepRemovesUnreferencedFiles() throws {
        let fixture = RootfsFixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(contents: "image-ext4")
        let web = try fixture.rootfs.provision(hexId: Self.webId, cloning: snapshot, readOnly: false)
        try fixture.recordCreate(containerId: "web", override: web)
        let reaped = try fixture.rootfs.provision(hexId: Self.apiId, cloning: snapshot, readOnly: false)

        let removed = fixture.rootfs.sweep()

        #expect(removed.map(\.lastPathComponent) == [URL(fileURLWithPath: reaped.source).lastPathComponent])
        #expect(FileManager.default.fileExists(atPath: web.source))
        #expect(!FileManager.default.fileExists(atPath: reaped.source))
    }
}

private struct NativeCallRejected: Error {}

private struct RootfsFixture {
    let appSupport: URL
    let rootfs: ContainerRootfs

    init() {
        appSupport = FileManager.default.temporaryDirectory.appendingPathComponent("rootfs-\(UUID().uuidString)")
        rootfs = ContainerRootfs(appSupport: appSupport)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: appSupport)
    }

    func writeImageSnapshot(contents: String) throws -> Filesystem {
        let dir = appSupport.appendingPathComponent("snapshots/sha256-image")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let snapshot = dir.appendingPathComponent("snapshot")
        try contents.write(to: snapshot, atomically: true, encoding: .utf8)
        return .block(format: "ext4", source: snapshot.path, destination: "/", options: [])
    }

    func bundleRootfs(containerId: String) -> URL {
        appSupport.appendingPathComponent("containers/\(containerId)/rootfs.ext4")
    }

    /// What Apple Container's create writes in runtime-configuration.json: the options, override
    /// included, and the image snapshot it would clone at first boot.
    func recordCreate(containerId: String, override: Filesystem?, imageSnapshot: Filesystem? = nil) throws {
        struct Record: Encodable {
            let options: ContainerCreateOptions
            let containerRootFilesystem: Filesystem?
        }
        let record = Record(
            options: ContainerCreateOptions(autoRemove: false, rootFsOverride: override),
            containerRootFilesystem: imageSnapshot)
        try writeBundleFile(containerId: containerId, name: "runtime-configuration.json", data: JSONEncoder().encode(record))
    }

    func writeBundleFile(containerId: String, name: String, data: Data = Data("{}".utf8)) throws {
        let dir = appSupport.appendingPathComponent("containers/\(containerId)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: dir.appendingPathComponent(name))
    }
}
