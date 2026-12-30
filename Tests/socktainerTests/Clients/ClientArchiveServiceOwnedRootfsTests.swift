import ContainerAPIClient
import ContainerResource
import ContainerizationArchive
import ContainerizationEXT4
import ContainerizationOCI
import Foundation
import Logging
import SystemPackage
import Testing
import os

@testable import socktainer

@Suite("ClientArchiveService on a never-started container that owns its rootfs")
struct ClientArchiveServiceOwnedRootfsTests {

    @Test("a directory tree with a symlink lands in the owned rootfs")
    func directoryUploadLandsInOwnedRootfs() async throws {
        let fixture = OwnedRootfsFixture()
        defer { fixture.cleanUp() }
        try fixture.writeOwnedRootfs(containerId: "sftp", files: ["/etc/passwd": "root:x:0:0:root\n"])
        let container = fixture.makeNeverStartedContainer(id: "sftp")
        let upload = try fixture.makeTar(
            directories: ["from_warehouse", "from_warehouse/archived"],
            files: ["from_warehouse/full.csv": "sku;promise\n"],
            links: ["from_warehouse/latest.csv": "full.csv"])

        try await fixture.service.putArchive(
            container: container, path: "/home/warehouse/live", tarPath: upload, noOverwriteDirNonDir: true)

        let (fileTar, fileStat) = try await fixture.service.getArchive(
            container: container, path: "/home/warehouse/live/from_warehouse/full.csv")
        #expect(fileStat.size == 12)
        #expect(try fixture.tarEntries(fileTar).map(\.path) == ["full.csv"])

        let (dirTar, _) = try await fixture.service.getArchive(
            container: container, path: "/home/warehouse/live/from_warehouse/archived")
        let dirEntries = try fixture.tarEntries(dirTar)
        #expect(dirEntries.contains { $0.path == "archived/" && $0.type == .directory })

        let (_, linkStat) = try await fixture.service.getArchive(
            container: container, path: "/home/warehouse/live/from_warehouse/latest.csv")
        #expect(linkStat.linkTarget == "full.csv")
    }

    @Test("an upload is refused when the container started since the request came in")
    func startedContainerIsRefused() async throws {
        let fixture = OwnedRootfsFixture(currentContainer: { OwnedRootfsFixture.makeContainer(id: $0, status: .running) })
        defer { fixture.cleanUp() }
        let container = try fixture.makeContainerOwningRootfs()
        let upload = try fixture.makeTar(directories: ["seed"], files: ["seed/orders.sql": "select 1;\n"], links: [:])

        await #expect(throws: ClientArchiveError.self) {
            try await fixture.service.putArchive(container: container, path: "/srv", tarPath: upload, noOverwriteDirNonDir: true)
        }

        await #expect(throws: ClientArchiveError.self) {
            try await fixture.service.statPath(container: container, path: "/srv/seed")
        }
    }

    @Test("an upload is refused while the container starts, and works again afterwards")
    func startingContainerIsRefused() async throws {
        let fixture = OwnedRootfsFixture()
        defer { fixture.cleanUp() }
        let container = try fixture.makeContainerOwningRootfs()
        let upload = try fixture.makeTar(directories: ["seed"], files: ["seed/orders.sql": "select 1;\n"], links: [:])

        await PendingCopyUps.shared.duringStart(containerId: container.id) {
            await #expect(throws: ClientArchiveError.self) {
                try await fixture.service.putArchive(container: container, path: "/srv", tarPath: upload, noOverwriteDirNonDir: true)
            }
        }

        try await fixture.service.putArchive(container: container, path: "/srv", tarPath: upload, noOverwriteDirNonDir: true)
        #expect(try await fixture.service.statPath(container: container, path: "/srv/seed/orders.sql").size == 10)
    }

    @Test("an upload never lands in a container created since under the same name")
    func replacedContainerIsLeftAlone() async throws {
        let fixture = OwnedRootfsFixture(currentContainer: { OwnedRootfsFixture.makeContainer(id: $0, createdAt: "1766500042.75") })
        defer { fixture.cleanUp() }
        let container = try fixture.makeContainerOwningRootfs()
        let upload = try fixture.makeTar(directories: ["seed"], files: ["seed/orders.sql": "select 1;\n"], links: [:])

        await #expect(throws: ClientArchiveError.self) {
            try await fixture.service.putArchive(container: container, path: "/srv", tarPath: upload, noOverwriteDirNonDir: true)
        }

        await #expect(throws: ClientArchiveError.self) {
            try await fixture.service.statPath(container: container, path: "/srv/seed")
        }
    }

    @Test("an empty tar before start is a no-op, as buildx's docker-container driver expects")
    func emptyTarIsANoOp() async throws {
        let fixture = OwnedRootfsFixture()
        defer { fixture.cleanUp() }
        try fixture.writeOwnedRootfs(containerId: "buildx_buildkit_default0", files: ["/etc/passwd": "root:x:0:0:root\n"])
        let container = fixture.makeNeverStartedContainer(id: "buildx_buildkit_default0")
        let rootfsBefore = try Data(contentsOf: fixture.service.getRootfsPath(containerId: "buildx_buildkit_default0"))
        let emptyTar = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString).tar")
        defer { try? FileManager.default.removeItem(at: emptyTar) }
        try Data(count: 1024).write(to: emptyTar)

        try await fixture.service.putArchive(container: container, path: "/etc", tarPath: emptyTar, noOverwriteDirNonDir: true)

        #expect(try Data(contentsOf: fixture.service.getRootfsPath(containerId: "buildx_buildkit_default0")) == rootfsBefore)
    }

    @Test("plain files before start are staged instead of repacking the whole rootfs")
    func plainFilesAreStagedNotRepacked() async throws {
        let fixture = OwnedRootfsFixture()
        defer { fixture.cleanUp() }
        await fixture.configureStaging()
        try fixture.writeOwnedRootfs(containerId: "localstack", files: ["/etc/passwd": "root:x:0:0:root\n"])
        let container = fixture.makeNeverStartedContainer(id: "localstack")
        let rootfsBefore = try Data(contentsOf: fixture.service.getRootfsPath(containerId: "localstack"))
        let upload = try fixture.makeTar(directories: [], files: ["init-s3.sh": "awslocal s3 mb s3://offers\n"], links: [:], roots: ["init-s3.sh"])

        try await fixture.service.putArchive(
            container: container, path: "/etc/localstack/init/ready.d", tarPath: upload, noOverwriteDirNonDir: true)

        #expect(try Data(contentsOf: fixture.service.getRootfsPath(containerId: "localstack")) == rootfsBefore)
        #expect(try await fixture.stagedContents(containerId: "localstack") == ["/etc/localstack/init/ready.d/init-s3.sh": "awslocal s3 mb s3://offers\n"])
    }

    @Test("a lone symlink before start lands in the rootfs, since no mount can carry it")
    func loneSymlinkLandsInRootfs() async throws {
        let fixture = OwnedRootfsFixture()
        defer { fixture.cleanUp() }
        try fixture.writeOwnedRootfs(containerId: "web", files: ["/etc/nginx/nginx.conf": "events {}\n"])
        let container = fixture.makeNeverStartedContainer(id: "web")
        let upload = try fixture.makeTar(directories: [], files: [:], links: ["default.conf": "nginx.conf"], roots: ["default.conf"])

        try await fixture.service.putArchive(container: container, path: "/etc/nginx", tarPath: upload, noOverwriteDirNonDir: true)

        let (_, stat) = try await fixture.service.getArchive(container: container, path: "/etc/nginx/default.conf")
        #expect(stat.linkTarget == "nginx.conf")
    }

    @Test("a file bound for a volume mount point is not written beneath the mount, where the container cannot see it")
    func fileUnderVolumeMountSkipsRootfs() async throws {
        let fixture = OwnedRootfsFixture()
        defer { fixture.cleanUp() }
        await fixture.configureStaging()
        try fixture.writeOwnedRootfs(containerId: "postgres", files: ["/etc/passwd": "root:x:0:0:root\n"])
        let container = fixture.makeNeverStartedContainer(
            id: "postgres", mounts: [.volume(name: "pgdata", format: "ext4", source: "/volumes/pgdata", destination: "/docker-entrypoint-initdb.d", options: [])])
        let rootfsBefore = try Data(contentsOf: fixture.service.getRootfsPath(containerId: "postgres"))
        let upload = try fixture.makeTar(directories: [], files: ["init.sql": "create table offers();\n"], links: [:], roots: ["init.sql"])

        try await fixture.service.putArchive(
            container: container, path: "/docker-entrypoint-initdb.d", tarPath: upload, noOverwriteDirNonDir: true)

        #expect(try Data(contentsOf: fixture.service.getRootfsPath(containerId: "postgres")) == rootfsBefore)
        #expect(try await fixture.stagedContents(containerId: "postgres") == ["/docker-entrypoint-initdb.d/init.sql": "create table offers();\n"])
    }

    @Test("reads of a never-started container serve its owned rootfs, not the shared image snapshot")
    func readsServeOwnedRootfs() async throws {
        let fixture = OwnedRootfsFixture()
        defer { fixture.cleanUp() }
        try fixture.writeOwnedRootfs(containerId: "web", files: ["/app/config.yml": "owned\n"])
        let container = fixture.makeNeverStartedContainer(id: "web")

        let (_, stat) = try await fixture.service.getArchive(container: container, path: "/app/config.yml")

        #expect(stat.size == 6)
    }

    @Test("export of a never-started container reads its owned rootfs")
    func exportReadsOwnedRootfs() async throws {
        let fixture = OwnedRootfsFixture()
        defer { fixture.cleanUp() }
        try fixture.writeOwnedRootfs(containerId: "web", files: ["/app/config.yml": "owned\n"])

        let exported = try await fixture.service.exportRootfs(container: fixture.makeNeverStartedContainer(id: "web"))
        defer { try? FileManager.default.removeItem(at: exported) }

        #expect(try fixture.tarEntries(Data(contentsOf: exported)).contains { $0.path.hasSuffix("app/config.yml") })
    }
}

@Suite("ClientArchiveService gives a never-started container its own rootfs on the first directory upload")
struct ClientArchiveServiceLazyRootfsTests {

    @Test("a directory upload clones the image, writes into the clone and adopts it")
    func directoryUploadAdoptsClonedRootfs() async throws {
        let adoptions = AdoptionLog()
        let fixture = OwnedRootfsFixture(adoptOwnedRootfs: adoptions.recordingAppleRecreate)
        adoptions.appSupport = fixture.appSupport
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.recordCreate(containerId: "sftp", imageSnapshot: snapshot)
        let snapshotBefore = try Data(contentsOf: URL(fileURLWithPath: snapshot.source))
        let container = fixture.makeNeverStartedContainer(id: "sftp")
        let upload = try fixture.makeTar(
            directories: ["from_warehouse"], files: ["from_warehouse/full.csv": "sku;promise\n"], links: [:])

        try await fixture.service.putArchive(
            container: container, path: "/home/warehouse/live", tarPath: upload, noOverwriteDirNonDir: true)

        let adopted = try #require(adoptions.adopted.first)
        #expect(adoptions.adopted.count == 1)
        #expect(adopted.containerId == "sftp")
        #expect(adopted.hexId == DockerContainerID.hexId(for: container))
        #expect(fixture.rootfs.ownedPath(containerId: "sftp")?.path == adopted.rootfs.source)
        let (_, uploaded) = try await fixture.service.getArchive(
            container: container, path: "/home/warehouse/live/from_warehouse/full.csv")
        #expect(uploaded.size == 12)
        let (_, fromImage) = try await fixture.service.getArchive(container: container, path: "/etc/passwd")
        #expect(fromImage.size == 16)
        #expect(try Data(contentsOf: URL(fileURLWithPath: snapshot.source)) == snapshotBefore)
    }

    @Test("a start waits until the first directory upload has given the container its rootfs")
    func startWaitsForAdoption() async throws {
        let isStarted = OSAllocatedUnfairLock(initialState: false)
        let startedDuringAdoption = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let fixture = OwnedRootfsFixture(adoptOwnedRootfs: { container, _, _ in
            Task { await PendingCopyUps.shared.duringStart(containerId: container.id) { isStarted.withLock { $0 = true } } }
            while !PendingCopyUps.shared.hasWaiters(containerId: container.id), !isStarted.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(5))
            }
            startedDuringAdoption.withLock { $0 = isStarted.withLock { $0 } }
        })
        defer { fixture.cleanUp() }
        let container = try fixture.makeContainerWithoutRootfs()
        let upload = try fixture.makeTar(directories: ["seed"], files: ["seed/orders.sql": "select 1;\n"], links: [:])

        try await fixture.service.putArchive(container: container, path: "/srv", tarPath: upload, noOverwriteDirNonDir: true)

        #expect(startedDuringAdoption.withLock { $0 } == false)
        while !isStarted.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test("the first directory upload is refused while the container starts")
    func firstUploadIsRefusedWhileStarting() async throws {
        let fixture = OwnedRootfsFixture()
        defer { fixture.cleanUp() }
        let container = try fixture.makeContainerWithoutRootfs()
        let upload = try fixture.makeTar(directories: ["seed"], files: ["seed/orders.sql": "select 1;\n"], links: [:])

        await PendingCopyUps.shared.duringStart(containerId: container.id) {
            _ = await #expect(throws: ClientArchiveError.self) {
                try await fixture.service.putArchive(container: container, path: "/srv", tarPath: upload, noOverwriteDirNonDir: true)
            }
        }
    }

    @Test("two simultaneous directory uploads into one never-started container both land")
    func simultaneousDirectoryUploadsBothLand() async throws {
        let adoptions = OverlappingAdoptions()
        let fixture = OwnedRootfsFixture(adoptOwnedRootfs: { container, _, rootfs in
            await adoptions.waitForAnotherAdoption()
            try await adoptions.recordAppleRecreate(container: container, rootfs: rootfs)
        })
        await adoptions.record(into: fixture.appSupport)
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.recordCreate(containerId: "web", imageSnapshot: snapshot)
        let container = fixture.makeNeverStartedContainer(id: "web")
        let templates = try fixture.makeTar(directories: ["templates"], files: ["templates/index.html": "<h1>Orders</h1>\n"], links: [:])
        let config = try fixture.makeTar(directories: ["conf.d"], files: ["conf.d/default.conf": "listen 80;\n"], links: [:])

        async let templatesUpload: Void = fixture.service.putArchive(
            container: container, path: "/srv", tarPath: templates, noOverwriteDirNonDir: true)
        async let configUpload: Void = fixture.service.putArchive(
            container: container, path: "/etc/nginx", tarPath: config, noOverwriteDirNonDir: true)
        _ = try await (templatesUpload, configUpload)

        let (_, template) = try await fixture.service.getArchive(container: container, path: "/srv/templates/index.html")
        #expect(template.size == 16)
        let (_, site) = try await fixture.service.getArchive(container: container, path: "/etc/nginx/conf.d/default.conf")
        #expect(site.size == 11)
    }

    @Test("a failed adoption leaves no rootfs behind and the container as it was")
    func failedAdoptionLeavesNothingBehind() async throws {
        let fixture = OwnedRootfsFixture(adoptOwnedRootfs: { _, _, _ in throw AdoptionRejected() })
        defer { fixture.cleanUp() }
        let snapshot = try fixture.writeImageSnapshot(files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.recordCreate(containerId: "sftp", imageSnapshot: snapshot)
        let container = fixture.makeNeverStartedContainer(id: "sftp")
        let upload = try fixture.makeTar(
            directories: ["from_warehouse"], files: ["from_warehouse/full.csv": "sku;promise\n"], links: [:])

        await #expect(throws: AdoptionRejected.self) {
            try await fixture.service.putArchive(
                container: container, path: "/home/warehouse/live", tarPath: upload, noOverwriteDirNonDir: true)
        }

        #expect(fixture.rootfs.ownedPath(containerId: "sftp") == nil)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: fixture.rootfs.ownedDirectory.path)) ?? []
        #expect(leftovers.isEmpty)
    }
}

private struct AdoptionRejected: Error {}

/// Stands in for Apple Container's recreate: records the adoption and writes the
/// override into the container's record, as `create` with `rootFsOverride` does.
private final class AdoptionLog: @unchecked Sendable {
    var appSupport: URL?
    private(set) var adopted: [(containerId: String, hexId: String, rootfs: Filesystem)] = []

    var recordingAppleRecreate: @Sendable (ContainerSnapshot, String, Filesystem) async throws -> Void {
        { [self] container, hexId, rootfs in
            adopted.append((container.id, hexId, rootfs))
            guard let appSupport else { return }
            let bundle = appSupport.appendingPathComponent("containers/\(container.id)")
            try JSONEncoder().encode(["options": ContainerCreateOptions(autoRemove: false, rootFsOverride: rootfs)])
                .write(to: bundle.appendingPathComponent("runtime-configuration.json"))
        }
    }
}

/// Holds each adoption long enough for a second one to overlap it, if nothing prevents that.
private actor OverlappingAdoptions {
    private static let overlapWindow: Duration = .milliseconds(500)
    private var arrived = 0
    private var appSupport: URL?

    func record(into appSupport: URL) {
        self.appSupport = appSupport
    }

    func waitForAnotherAdoption() async {
        arrived += 1
        let deadline = ContinuousClock.now + Self.overlapWindow
        while arrived < 2, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func recordAppleRecreate(container: ContainerSnapshot, rootfs: Filesystem) throws {
        guard let appSupport else { return }
        let bundle = appSupport.appendingPathComponent("containers/\(container.id)")
        try JSONEncoder().encode(["options": ContainerCreateOptions(autoRemove: false, rootFsOverride: rootfs)])
            .write(to: bundle.appendingPathComponent("runtime-configuration.json"))
    }
}

struct OwnedRootfsFixture {
    let appSupport: URL
    let service: ClientArchiveService
    let rootfs: ContainerRootfs
    private let preStartInjections = PreStartInjectionStore()

    init(
        adoptOwnedRootfs: @escaping @Sendable (ContainerSnapshot, String, Filesystem) async throws -> Void = { container, _, _ in
            Issue.record("unexpected rootfs adoption for \(container.id)")
        },
        currentContainer: @escaping @Sendable (String) async throws -> ContainerSnapshot = { OwnedRootfsFixture.makeContainer(id: $0) }
    ) {
        appSupport = FileManager.default.temporaryDirectory.appendingPathComponent("owned-rootfs-\(UUID().uuidString)")
        service = ClientArchiveService(
            appSupportPath: appSupport, flushGuest: { _ in }, preStartInjections: preStartInjections,
            adoptOwnedRootfs: adoptOwnedRootfs, currentContainer: currentContainer)
        rootfs = ContainerRootfs(appSupport: appSupport)
    }

    func makeContainerOwningRootfs() throws -> ContainerSnapshot {
        let container = makeNeverStartedContainer(id: "orders-\(UUID().uuidString.lowercased())")
        try writeOwnedRootfs(containerId: container.id, files: ["/etc/passwd": "root:x:0:0:root\n"])
        return container
    }

    func makeContainerWithoutRootfs() throws -> ContainerSnapshot {
        let container = makeNeverStartedContainer(id: "orders-\(UUID().uuidString.lowercased())")
        try recordCreate(containerId: container.id, imageSnapshot: writeImageSnapshot(files: ["/etc/passwd": "root:x:0:0:root\n"]))
        return container
    }

    func configureStaging() async {
        await preStartInjections.configure(storageDirectory: appSupport, logger: Logger(label: "test"))
    }

    func stagedContents(containerId: String) async throws -> [String: String] {
        let staged = try await preStartInjections.pending(containerId: containerId)
        return try Dictionary(uniqueKeysWithValues: staged.map { ($0.guestPath, try String(contentsOfFile: $0.hostPath, encoding: .utf8)) })
    }

    func writeImageSnapshot(files: [String: String]) throws -> Filesystem {
        let snapshot = appSupport.appendingPathComponent("snapshots/sha256-image/snapshot")
        try FileManager.default.createDirectory(at: snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
        let formatter = try EXT4.Formatter(FilePath(snapshot.path), minDiskSize: 4 * 1024 * 1024)
        for (path, contents) in files {
            let stream = InputStream(data: Data(contents.utf8))
            stream.open()
            try formatter.create(path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, 0o644), buf: stream, recursion: true)
            stream.close()
        }
        try formatter.close()
        return .block(format: "ext4", source: snapshot.path, destination: "/", options: [])
    }

    /// What Apple Container's create writes for a container that does not own its rootfs.
    func recordCreate(containerId: String, imageSnapshot: Filesystem) throws {
        struct Record: Encodable {
            let options: ContainerCreateOptions
            let containerRootFilesystem: Filesystem
        }
        let bundle = appSupport.appendingPathComponent("containers/\(containerId)")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try JSONEncoder().encode(Record(options: ContainerCreateOptions(autoRemove: false), containerRootFilesystem: imageSnapshot))
            .write(to: bundle.appendingPathComponent("runtime-configuration.json"))
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: appSupport)
    }

    func makeNeverStartedContainer(id: String, mounts: [Filesystem] = []) -> ContainerSnapshot {
        Self.makeContainer(id: id, mounts: mounts)
    }

    static func makeContainer(
        id: String, mounts: [Filesystem] = [], status: RuntimeStatus = .stopped, createdAt: String = "1766500000.25"
    ) -> ContainerSnapshot {
        let process = ProcessConfiguration(
            executable: "/entrypoint", arguments: [], environment: [],
            workingDirectory: "/", terminal: false, user: .id(uid: 0, gid: 0))
        let image = ImageDescription(
            reference: "atmoz/sftp:debian",
            descriptor: Descriptor(mediaType: "application/vnd.oci.image.index.v1+json", digest: "sha256:abc", size: 0))
        var configuration = ContainerConfiguration(id: id, image: image, process: process)
        configuration.mounts = mounts
        configuration.labels[AppleContainerTimestampResolver.legacyCreationTimestampLabel] = createdAt
        return ContainerSnapshot(configuration: configuration, status: status, networks: [], startedDate: nil)
    }

    /// Provision through `ContainerRootfs`, record the override the way Apple
    /// Container's create does, then fill the owned ext4 with `files`.
    func writeOwnedRootfs(containerId: String, files: [String: String]) throws {
        let placeholder = appSupport.appendingPathComponent("snapshot-placeholder")
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        try Data().write(to: placeholder)
        let override = try rootfs.provision(
            hexId: DockerContainerID.hexId(for: Self.makeContainer(id: containerId)),
            cloning: .block(format: "ext4", source: placeholder.path, destination: "/", options: []),
            readOnly: false)
        let bundle = appSupport.appendingPathComponent("containers/\(containerId)")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try JSONEncoder().encode(["options": ContainerCreateOptions(autoRemove: false, rootFsOverride: override)])
            .write(to: bundle.appendingPathComponent("runtime-configuration.json"))

        let path = URL(fileURLWithPath: override.source)
        try FileManager.default.removeItem(at: path)
        let formatter = try EXT4.Formatter(FilePath(path.path), minDiskSize: 4 * 1024 * 1024)
        for (filePath, contents) in files {
            let stream = InputStream(data: Data(contents.utf8))
            stream.open()
            try formatter.create(
                path: FilePath(filePath), mode: EXT4.Inode.Mode(.S_IFREG, 0o644), buf: stream, recursion: true)
            stream.close()
        }
        try formatter.close()
    }

    func makeTar(directories: [String], files: [String: String], links: [String: String], roots: [String]? = nil) throws -> URL {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        for directory in directories {
            try FileManager.default.createDirectory(
                at: staging.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        for (path, contents) in files {
            try contents.write(to: staging.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        for (path, target) in links {
            try FileManager.default.createSymbolicLink(
                atPath: staging.appendingPathComponent(path).path, withDestinationPath: target)
        }
        let tarPath = staging.appendingPathExtension("tar")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", tarPath.path, "-C", staging.path] + (roots ?? directories.filter { !$0.contains("/") })
        tar.environment = ["COPYFILE_DISABLE": "1"]
        try tar.run()
        tar.waitUntilExit()
        try FileManager.default.removeItem(at: staging)
        return tarPath
    }

    func tarEntries(_ data: Data) throws -> [(path: String, type: URLFileResourceType)] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("entries-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tarPath = dir.appendingPathComponent("archive.tar")
        try data.write(to: tarPath)
        let reader = try ArchiveReader(file: tarPath)
        return reader.makeStreamingIterator().map { entry, _ in (entry.path ?? "", entry.fileType) }
    }
}
