import ContainerResource
import Foundation
import Testing

@testable import socktainer

@Suite("DockerEnvFile")
struct DockerEnvFileTests {

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dockerenv-test-\(UUID().uuidString)")
    }

    @Test("Adds a read-only /.dockerenv mount backed by an empty host file")
    func addsMarkerMount() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let mount = try #require(try DockerEnvFile.mount(existing: [], readOnlyRootfs: false, root: root))

        #expect(mount.isVirtiofs)
        #expect(mount.destination == "/.dockerenv")
        #expect(mount.options.readonly)
        let file = root.appendingPathComponent(DockerEnvFile.fileName)
        #expect(mount.source == file.path)
        #expect(try Data(contentsOf: file).isEmpty)
    }

    @Test("Reuses the existing host file across containers")
    func reusesHostFile() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let first = try DockerEnvFile.ensureFile(in: root)
        let second = try DockerEnvFile.ensureFile(in: root)

        #expect(first == second)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [DockerEnvFile.fileName])
    }

    @Test("Adds the marker next to unrelated mounts")
    func injectsAlongsideOtherMounts() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let existing: [Filesystem] = [
            .virtiofs(source: "/tmp/host-dir", destination: "/mnt/host", options: []),
            .virtiofs(source: "/tmp/docker.sock", destination: "/var/run/docker.sock", options: []),
            .tmpfs(destination: "/run", options: []),
        ]
        #expect(try DockerEnvFile.mount(existing: existing, readOnlyRootfs: false, root: root)?.destination == "/.dockerenv")
    }

    @Test("Leaves a client-supplied /.dockerenv in place")
    func clientMountWins() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let own = Filesystem.virtiofs(source: "/tmp/my-dockerenv", destination: "/.dockerenv", options: [])
        #expect(try DockerEnvFile.mount(existing: [own], readOnlyRootfs: false, root: root) == nil)
        let ownWithSlash = Filesystem.virtiofs(source: "/tmp/my-dockerenv", destination: "/.dockerenv/", options: [])
        #expect(try DockerEnvFile.mount(existing: [ownWithSlash], readOnlyRootfs: false, root: root) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("Honours a client /.dockerenv written with . and .. components")
    func clientMountWithDotComponentsWins() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        for destination in ["/var/../.dockerenv", "//.dockerenv", "/./.dockerenv", "/../.dockerenv", "/a/./b/../../.dockerenv"] {
            let own = Filesystem.virtiofs(source: "/tmp/my-dockerenv", destination: destination, options: [])
            #expect(try DockerEnvFile.mount(existing: [own], readOnlyRootfs: false, root: root) == nil, "\(destination)")
        }
    }

    @Test("Normalizes guest paths without following host symlinks")
    func normalizesLexically() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        // On the host, `link/..` resolves through the symlink to `real`; lexically it is `root`.
        let real = root.appendingPathComponent("real/deep")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: real)
        try Data().write(to: root.appendingPathComponent("real/file"))

        #expect(DockerEnvFile.normalized(root.path + "/link/../file") == root.path + "/file")
    }

    @Test("Skips the marker for a read-only root filesystem")
    func skipsReadOnlyRootfs() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(try DockerEnvFile.mount(existing: [], readOnlyRootfs: true, root: root) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("Hides only the marker from reported mounts")
    func reportsClientMountsOnly() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let marker = try #require(try DockerEnvFile.mount(existing: [], readOnlyRootfs: false, root: root))
        let own = Filesystem.virtiofs(source: "/tmp/my-dockerenv", destination: "/.dockerenv", options: [])
        let data = Filesystem.virtiofs(source: "/tmp/host-dir", destination: "/mnt/host", options: [])

        #expect(DockerEnvFile.isMarker(marker, root: root))
        #expect(!DockerEnvFile.isMarker(own, root: root))
        #expect(!DockerEnvFile.isMarker(data, root: root))
        #expect(DockerEnvFile.reported([data, markerAtDefaultRoot, own]).map(\.source) == ["/tmp/host-dir", "/tmp/my-dockerenv"])
    }

    @Test("Recreates a deleted host file before a container that mounts it starts")
    func restoresDeletedHostFile() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let marker = try #require(try DockerEnvFile.mount(existing: [], readOnlyRootfs: false, root: root))
        let file = root.appendingPathComponent(DockerEnvFile.fileName)
        try FileManager.default.removeItem(at: root)

        try DockerEnvFile.restore(for: [marker], root: root)

        #expect(try Data(contentsOf: file).isEmpty)
    }

    @Test("Creates no host file for a container without the marker")
    func restoreIgnoresContainersWithoutMarker() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let own = Filesystem.virtiofs(source: "/tmp/my-dockerenv", destination: "/.dockerenv", options: [])
        try DockerEnvFile.restore(for: [own], root: root)

        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    private var markerAtDefaultRoot: Filesystem {
        .virtiofs(
            source: DockerEnvFile.root.appendingPathComponent(DockerEnvFile.fileName).path,
            destination: DockerEnvFile.guestPath, options: ["ro"])
    }

    @Test("A file copied to /.dockerenv before start replaces the marker")
    func stagedFileReplacesMarker() throws {
        let data = Filesystem.virtiofs(source: "/tmp/host-dir", destination: "/mnt/host", options: [])
        let stagedMarker = Filesystem.virtiofs(source: "/tmp/staged/.dockerenv", destination: "/.dockerenv", options: [])
        let stagedOther = Filesystem.virtiofs(source: "/tmp/staged/etc/app.conf", destination: "/etc/app.conf", options: [])

        let mounts = try #require(
            ClientContainerService.mountsWithPreStartInjections(
                [data, markerAtDefaultRoot], staged: [stagedMarker, stagedOther]))

        #expect(mounts.map(\.source) == ["/tmp/host-dir", "/tmp/staged/.dockerenv", "/tmp/staged/etc/app.conf"])
        #expect(!mounts.contains(where: { DockerEnvFile.isMarker($0) }))
    }

    @Test("The marker stays when no staged file targets /.dockerenv")
    func markerKeptForUnrelatedStagedFiles() throws {
        let stagedOther = Filesystem.virtiofs(source: "/tmp/staged/etc/app.conf", destination: "/etc/app.conf", options: [])

        let mounts = try #require(
            ClientContainerService.mountsWithPreStartInjections([markerAtDefaultRoot], staged: [stagedOther]))

        #expect(mounts.map(\.destination) == ["/.dockerenv", "/etc/app.conf"])
        #expect(DockerEnvFile.isMarker(mounts[0]))
    }

    @Test("The staged files a guest sees exclude those under a client mount, before and after the rebuild")
    func exportedStagedFiles() {
        let client = Filesystem.virtiofs(source: "/tmp/my-conf", destination: "/etc/app.conf/", options: [])
        let covered = Filesystem.virtiofs(source: "/tmp/staged/etc/app.conf", destination: "/etc/app.conf", options: [])
        let marker = Filesystem.virtiofs(source: "/tmp/staged/.dockerenv", destination: "/.dockerenv", options: [])
        let other = Filesystem.virtiofs(source: "/tmp/staged/opt/run.sh", destination: "/opt/run.sh", options: [])
        let staged = [covered, marker, other]

        let unstarted = [client, markerAtDefaultRoot]
        let rebuilt = ClientContainerService.mountsWithPreStartInjections(unstarted, staged: staged) ?? []
        for mounts in [unstarted, rebuilt] {
            let visible = ClientContainerService.exportedPreStartInjections(mounts, staged: staged)
            #expect(visible.map(\.destination) == ["/.dockerenv", "/opt/run.sh"])
        }
    }

    @Test("Exports leave out staged files under a client mount's directory, on component boundaries")
    func stagedFilesUnderClientMount() {
        let volume = Filesystem.virtiofs(source: "/tmp/volumes/data", destination: "/data/", options: [])
        let under = Filesystem.virtiofs(source: "/tmp/staged/data/x", destination: "/data/x", options: [])
        let beside = Filesystem.virtiofs(source: "/tmp/staged/database/y", destination: "/database/y", options: [])
        let staged = [under, beside]

        let rebuilt = ClientContainerService.mountsWithPreStartInjections([volume], staged: staged) ?? []
        // At runtime the staged file is still mounted over the volume.
        #expect(rebuilt.map(\.destination) == ["/data/", "/data/x", "/database/y"])
        for mounts in [[volume], rebuilt] {
            let exported = ClientContainerService.exportedPreStartInjections(mounts, staged: staged)
            #expect(exported.map(\.destination) == ["/database/y"])
        }
    }

    @Test("Exports keep staged files under a tmpfs mount, as moby copies them into the layer")
    func stagedFilesUnderTmpfs() {
        let tmpfs = Filesystem.tmpfs(destination: "/scratch", options: [])
        let under = Filesystem.virtiofs(source: "/tmp/staged/scratch/x", destination: "/scratch/x", options: [])

        #expect(ClientContainerService.clientMountDestinations([tmpfs], staged: [under]).isEmpty)
        let rebuilt = ClientContainerService.mountsWithPreStartInjections([tmpfs], staged: [under]) ?? []
        for mounts in [[tmpfs], rebuilt] {
            let exported = ClientContainerService.exportedPreStartInjections(mounts, staged: [under])
            #expect(exported.map(\.destination) == ["/scratch/x"])
        }
    }

    @Test("A client mount at /.dockerenv still wins over a staged file")
    func clientMountBeatsStagedFile() {
        let own = Filesystem.virtiofs(source: "/tmp/my-dockerenv", destination: "/.dockerenv", options: [])
        let stagedMarker = Filesystem.virtiofs(source: "/tmp/staged/.dockerenv", destination: "/.dockerenv", options: [])

        #expect(ClientContainerService.mountsWithPreStartInjections([own], staged: [stagedMarker]) == nil)
    }

    @Test("A client mount wins over a staged file even when its path is spelled differently")
    func clientMountBeatsStagedFileWithUnnormalizedPath() {
        let stagedMarker = Filesystem.virtiofs(source: "/tmp/staged/.dockerenv", destination: "/.dockerenv", options: [])
        let stagedOther = Filesystem.virtiofs(source: "/tmp/staged/etc/app.conf", destination: "/etc/app.conf", options: [])

        for destination in ["/.dockerenv/", "//.dockerenv", "/./.dockerenv"] {
            let own = Filesystem.virtiofs(source: "/tmp/my-dockerenv", destination: destination, options: [])
            #expect(ClientContainerService.mountsWithPreStartInjections([own], staged: [stagedMarker]) == nil, "\(destination)")
        }
        let ownConf = Filesystem.virtiofs(source: "/tmp/my-app.conf", destination: "/etc//app.conf/", options: [])
        #expect(ClientContainerService.mountsWithPreStartInjections([ownConf], staged: [stagedOther]) == nil)
    }
}
