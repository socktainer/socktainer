import ContainerAPIClient
import ContainerResource
import ContainerizationArchive
import ContainerizationEXT4
import ContainerizationOCI
import Foundation
import Logging
import SystemPackage
import Testing

@testable import socktainer

@Suite("ClientArchiveService.getArchive on never-started containers")
struct ClientArchiveServicePreStartTests {

    @Test("a created-never-started container serves image content from its shared snapshot")
    func neverStartedContainerServesImageContentFromSnapshot() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(
            digest: "abc123",
            files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")

        let (tarData, stat) = try await fixture.service.getArchive(container: container, path: "/etc/passwd")

        #expect(stat.name == "passwd")
        #expect(stat.size == 16)
        let extracted = try fixture.extractTar(tarData)
        defer { try? FileManager.default.removeItem(at: extracted) }
        let file = try #require(firstFile(named: "passwd", under: extracted))
        #expect(try String(contentsOf: file, encoding: .utf8) == "root:x:0:0:root\n")
    }

    @Test("exporting a created-never-started container reads its image snapshot")
    func neverStartedContainerExportsSnapshot() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")

        let tarURL = try await fixture.service.exportRootfs(container: container)
        defer { try? FileManager.default.removeItem(at: tarURL) }

        let extracted = try fixture.extractTar(try Data(contentsOf: tarURL))
        defer { try? FileManager.default.removeItem(at: extracted) }
        let file = try #require(firstFile(named: "passwd", under: extracted))
        #expect(try String(contentsOf: file, encoding: .utf8) == "root:x:0:0:root\n")
    }

    @Test("exporting a never-started container includes its staged copies over the image's files")
    func neverStartedContainerExportIncludesStagedCopies() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(
            digest: "abc123", files: ["/etc/passwd": "root:x:0:0:root\n", "/etc/app.conf": "image\n"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")
        try await expectStagedCopiesExported(fixture: fixture, container: container)
    }

    @Test("exporting a started container includes its staged copies over the rootfs files")
    func startedContainerExportIncludesStagedCopies() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeRootfs(
            containerId: "web", files: ["/etc/passwd": "root:x:0:0:root\n", "/etc/app.conf": "rootfs\n"])
        let container = try fixture.makeContainer(id: "web", status: .stopped, startedDate: Date())
        try await expectStagedCopiesExported(fixture: fixture, container: container)
    }

    /// Stages `/etc/app.conf` (also in the rootfs) and `/opt/app/run.sh` (whose
    /// parents are not), then checks the export holds both once, with the staged content.
    private func expectStagedCopiesExported(fixture: PreStartFixture, container: ContainerSnapshot) async throws {
        let staging = fixture.appSupport.appendingPathComponent("staged")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let conf = staging.appendingPathComponent("app.conf")
        let script = staging.appendingPathComponent("run.sh")
        try "staged\n".write(to: conf, atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: script.path)
        let staged: [PreStartInjectionStore.StagedFile] = [
            .init(guestPath: "/etc/app.conf", hostPath: conf.path),
            .init(guestPath: "/opt/app/run.sh", hostPath: script.path),
        ]
        let service = ClientArchiveService(
            appSupportPath: fixture.appSupport, flushGuest: { _ in }, stagedFiles: { _ in staged })

        let tarURL = try await service.exportRootfs(container: container)
        defer { try? FileManager.default.removeItem(at: tarURL) }
        #expect(!FileManager.default.fileExists(atPath: tarURL.appendingPathExtension("rootfs").path))

        let data = try Data(contentsOf: tarURL)
        let paths = try fixture.tarEntries(data).map { StagedCopyArchive.normalize($0.path) }
        #expect(paths.filter { $0 == "etc/app.conf" }.count == 1)
        #expect(paths.contains("opt"))
        #expect(paths.contains("opt/app"))

        let extracted = try fixture.extractTar(data)
        defer { try? FileManager.default.removeItem(at: extracted) }
        let root = extracted
        #expect(try String(contentsOf: root.appendingPathComponent("etc/app.conf"), encoding: .utf8) == "staged\n")
        #expect(try String(contentsOf: root.appendingPathComponent("etc/passwd"), encoding: .utf8) == "root:x:0:0:root\n")
        let runSh = root.appendingPathComponent("opt/app/run.sh")
        #expect(try String(contentsOf: runSh, encoding: .utf8) == "#!/bin/sh\n")
        let mode = try FileManager.default.attributesOfItem(atPath: runSh.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o750)
    }

    @Test("exporting leaves out a staged copy a client mount covers")
    func exportSkipsStagedCopyUnderClientMount() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeRootfs(containerId: "web", files: ["/etc/app.conf": "rootfs\n"])
        let staging = fixture.appSupport.appendingPathComponent("staged")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let conf = staging.appendingPathComponent("app.conf")
        let script = staging.appendingPathComponent("run.sh")
        try "staged\n".write(to: conf, atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(to: script, atomically: true, encoding: .utf8)
        let staged: [PreStartInjectionStore.StagedFile] = [
            .init(guestPath: "/etc/app.conf", hostPath: conf.path),
            .init(guestPath: "/opt/run.sh", hostPath: script.path),
        ]
        // Started: rebuilt with the client's mount at /etc/app.conf and the staged copy it left.
        var container = try fixture.makeContainer(id: "web", status: .stopped, startedDate: Date())
        container.configuration.mounts = [
            .virtiofs(source: "/tmp/client-app.conf", destination: "/etc/app.conf", options: []),
            staged[1].mount,
        ]
        let service = ClientArchiveService(
            appSupportPath: fixture.appSupport, flushGuest: { _ in }, stagedFiles: { _ in staged })

        let tarURL = try await service.exportRootfs(container: container)
        defer { try? FileManager.default.removeItem(at: tarURL) }

        let extracted = try fixture.extractTar(try Data(contentsOf: tarURL))
        defer { try? FileManager.default.removeItem(at: extracted) }
        #expect(try String(contentsOf: extracted.appendingPathComponent("etc/app.conf"), encoding: .utf8) == "rootfs\n")
        #expect(try String(contentsOf: extracted.appendingPathComponent("opt/run.sh"), encoding: .utf8) == "#!/bin/sh\n")
    }

    @Test("exporting leaves out a staged copy a client mount covers through a rootfs symlink")
    func exportSkipsStagedCopyUnderClientMountThroughSymlink() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/run/.keep": ""], links: ["/var/run": "/run"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let staging = fixture.appSupport.appendingPathComponent("staged")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let token = staging.appendingPathComponent("token")
        try "secret\n".write(to: token, atomically: true, encoding: .utf8)
        let staged: [PreStartInjectionStore.StagedFile] = [.init(guestPath: "/var/run/token", hostPath: token.path)]
        var container = try fixture.makeContainer(id: "web")
        container.configuration.mounts = [.virtiofs(source: "/tmp/client-run", destination: "/run", options: [])]
        let service = ClientArchiveService(
            appSupportPath: fixture.appSupport, flushGuest: { _ in }, stagedFiles: { _ in staged })

        let tarURL = try await service.exportRootfs(container: container)
        defer { try? FileManager.default.removeItem(at: tarURL) }

        let paths = try fixture.tarEntries(try Data(contentsOf: tarURL)).map { StagedCopyArchive.normalize($0.path) }
        #expect(paths.contains("run/.keep"))
        #expect(!paths.contains("run/token"))
        #expect(!paths.contains("var/run/token"))
    }

    @Test("a failed staged-file lookup during export is an archive error")
    func stagedFileLookupFailureIsArchiveError() async throws {
        struct LookupFailed: Error {}
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")
        let service = ClientArchiveService(
            appSupportPath: fixture.appSupport, flushGuest: { _ in }, stagedFiles: { _ in throw LookupFailed() })

        do {
            let tarURL = try await service.exportRootfs(container: container)
            try? FileManager.default.removeItem(at: tarURL)
            Issue.record("expected operationFailed")
        } catch let error as ClientArchiveError {
            guard case .operationFailed = error else {
                Issue.record("expected operationFailed, got \(error)")
                return
            }
        }
    }

    @Test("a path absent from the snapshot throws pathNotFound")
    func missingPathInSnapshotThrowsPathNotFound() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")

        do {
            _ = try await fixture.service.getArchive(container: container, path: "/nonexistent")
            Issue.record("expected pathNotFound")
        } catch let error as ClientArchiveError {
            guard case .pathNotFound = error else {
                Issue.record("expected pathNotFound, got \(error)")
                return
            }
        }
    }

    @Test("a container's own rootfs.ext4 wins over the image snapshot when both exist")
    func rootfsExt4WinsWhenBothExist() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/data.txt": "image-content\n"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        try fixture.writeRootfs(containerId: "web", files: ["/data.txt": "writable-content\n"])
        let container = try fixture.makeContainer(id: "web", status: .stopped, startedDate: Date())

        let (tarData, _) = try await fixture.service.getArchive(container: container, path: "/data.txt")

        let extracted = try fixture.extractTar(tarData)
        defer { try? FileManager.default.removeItem(at: extracted) }
        let file = try #require(firstFile(named: "data.txt", under: extracted))
        #expect(try String(contentsOf: file, encoding: .utf8) == "writable-content\n")
    }

    @Test("a started container without a rootfs.ext4 throws rootfsNotFound instead of falling back")
    func startedContainerWithoutRootfsThrowsRootfsNotFound() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web", status: .stopped, startedDate: Date())

        do {
            _ = try await fixture.service.getArchive(container: container, path: "/etc/passwd")
            Issue.record("expected rootfsNotFound for a started container whose rootfs is gone")
        } catch let error as ClientArchiveError {
            guard case .rootfsNotFound(let id) = error else {
                Issue.record("expected rootfsNotFound, got \(error)")
                return
            }
            #expect(id == "web")
        }
    }

    @Test("a running container is unaffected and reads its own rootfs.ext4")
    func runningContainerReadsRootfs() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeRootfs(containerId: "web", files: ["/live.txt": "live\n"])
        let container = try fixture.makeContainer(id: "web", status: .running, startedDate: Date())

        let (tarData, _) = try await fixture.service.getArchive(container: container, path: "/live.txt")

        let extracted = try fixture.extractTar(tarData)
        defer { try? FileManager.default.removeItem(at: extracted) }
        let file = try #require(firstFile(named: "live.txt", under: extracted))
        #expect(try String(contentsOf: file, encoding: .utf8) == "live\n")
    }

    @Test("a missing runtime-configuration.json throws rootfsNotFound, not a crash")
    func missingRuntimeConfigThrowsRootfsNotFound() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        let container = try fixture.makeContainer(id: "web")

        do {
            _ = try await fixture.service.getArchive(container: container, path: "/etc/passwd")
            Issue.record("expected rootfsNotFound")
        } catch let error as ClientArchiveError {
            guard case .rootfsNotFound = error else {
                Issue.record("expected rootfsNotFound, got \(error)")
                return
            }
        }
    }

    @Test("a malformed runtime-configuration.json throws rootfsNotFound, not a crash")
    func malformedRuntimeConfigThrowsRootfsNotFound() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeRawRuntimeConfig(containerId: "web", contents: "not json at all")
        let container = try fixture.makeContainer(id: "web")

        do {
            _ = try await fixture.service.getArchive(container: container, path: "/etc/passwd")
            Issue.record("expected rootfsNotFound")
        } catch let error as ClientArchiveError {
            guard case .rootfsNotFound = error else {
                Issue.record("expected rootfsNotFound, got \(error)")
                return
            }
        }
    }

    @Test("a runtime-config source pointing at a missing snapshot throws rootfsNotFound")
    func missingSnapshotSourceThrowsRootfsNotFound() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "nonexistent-digest")
        let container = try fixture.makeContainer(id: "web")

        do {
            _ = try await fixture.service.getArchive(container: container, path: "/etc/passwd")
            Issue.record("expected rootfsNotFound")
        } catch let error as ClientArchiveError {
            guard case .rootfsNotFound = error else {
                Issue.record("expected rootfsNotFound, got \(error)")
                return
            }
        }
    }

    @Test("a directory is served from the snapshot with its full tree")
    func directoryFromSnapshot() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(
            digest: "abc123",
            files: ["/etc/passwd": "root:x:0:0:root\n", "/etc/hostname": "web\n"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")

        let (tarData, stat) = try await fixture.service.getArchive(container: container, path: "/etc")

        #expect(stat.name == "etc")
        let extracted = try fixture.extractTar(tarData)
        defer { try? FileManager.default.removeItem(at: extracted) }
        let passwd = try #require(firstFile(named: "passwd", under: extracted))
        let hostname = try #require(firstFile(named: "hostname", under: extracted))
        #expect(try String(contentsOf: passwd, encoding: .utf8) == "root:x:0:0:root\n")
        #expect(try String(contentsOf: hostname, encoding: .utf8) == "web\n")
    }

    @Test("a file archive is exactly one basename entry, like moby — no ./ directory entry")
    func singleEntryTarForFile() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")

        let (tarData, _) = try await fixture.service.getArchive(container: container, path: "/etc/passwd")

        // Regression guard for the OpenShell first-entry bug: the tar must
        // contain exactly one entry named after the basename — the previous
        // directory-wrapped form ("./" entry first) made first-entry
        // consumers extract an empty directory instead of the file.
        let entries = try fixture.tarEntries(tarData)
        #expect(entries.count == 1)
        #expect(entries[0].path == "passwd")
        #expect(entries[0].type == .regular)
    }

    @Test("a symlink archive is exactly one symlink entry, like moby")
    func singleEntryTarForSymlink() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/etc/passwd": "root:x:0:0:root\n"], links: ["/etc/passwd-link": "/etc/passwd"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")

        let (tarData, _) = try await fixture.service.getArchive(container: container, path: "/etc/passwd-link")

        let entries = try fixture.tarEntries(tarData)
        #expect(entries.count == 1)
        #expect(entries[0].path == "passwd-link")
        #expect(entries[0].type == .symbolicLink)
    }

    @Test("a symlink in the snapshot is served as a symlink, dangling included")
    func symlinkFromSnapshot() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(
            digest: "abc123",
            files: ["/etc/passwd": "root:x:0:0:root\n"],
            links: ["/etc/passwd-link": "/etc/passwd", "/etc/dangling-link": "/nonexistent"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")

        let (tarData, stat) = try await fixture.service.getArchive(container: container, path: "/etc/passwd-link")

        #expect(stat.linkTarget == "/etc/passwd")
        let extracted = try fixture.extractTar(tarData)
        defer { try? FileManager.default.removeItem(at: extracted) }
        let link = try #require(firstFile(named: "passwd-link", under: extracted))
        let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil
        #expect(isLink, "tar entry must be a symlink, not a regular file")

        let (danglingTar, danglingStat) = try await fixture.service.getArchive(container: container, path: "/etc/dangling-link")
        #expect(danglingStat.linkTarget == "/nonexistent")
        let danglingExtracted = try fixture.extractTar(danglingTar)
        defer { try? FileManager.default.removeItem(at: danglingExtracted) }
        let danglingLink = try #require(firstFile(named: "dangling-link", under: danglingExtracted))
        let danglingIsLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: danglingLink.path)) != nil
        #expect(danglingIsLink, "a dangling symlink must still be served as a symlink, like moby")
    }

    @Test("the snapshot root can be served")
    func rootFromSnapshot() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")

        let (tarData, _) = try await fixture.service.getArchive(container: container, path: "/")

        let extracted = try fixture.extractTar(tarData)
        defer { try? FileManager.default.removeItem(at: extracted) }
        let passwd = try #require(firstFile(named: "passwd", under: extracted))
        #expect(try String(contentsOf: passwd, encoding: .utf8) == "root:x:0:0:root\n")
    }

    @Test("an empty file in the snapshot is served")
    func emptyFileFromSnapshot() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/empty.txt": ""])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")

        let (tarData, stat) = try await fixture.service.getArchive(container: container, path: "/empty.txt")

        #expect(stat.size == 0)
        let extracted = try fixture.extractTar(tarData)
        defer { try? FileManager.default.removeItem(at: extracted) }
        let file = try #require(firstFile(named: "empty.txt", under: extracted))
        #expect(try String(contentsOf: file, encoding: .utf8).isEmpty)
    }

    @Test("a path is named after what it resolves to, not `..`, which would be used as a folder name on the host")
    func statOfParent() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }
        try fixture.writeSnapshot(digest: "abc123", files: ["/etc/ssl/passwd": "x"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")

        #expect(try await fixture.service.statPath(container: container, path: "/etc/ssl/..").name == "etc")
        #expect(try await fixture.service.statPath(container: container, path: "/etc/../..").name == "/")
        // `docker cp web:/etc/. dir` relies on the trailing dot.
        #expect(try await fixture.service.statPath(container: container, path: "/etc/ssl/../.").name == ".")
    }

    @Test("path traversal resolves inside the rootfs, mirroring moby's path cleaning")
    func traversalResolvesInsideRootfs() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.writeRuntimeConfig(containerId: "web", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "web")

        let (tarData, stat) = try await fixture.service.getArchive(container: container, path: "/../etc/passwd")

        #expect(stat.name == "passwd")
        let extracted = try fixture.extractTar(tarData)
        defer { try? FileManager.default.removeItem(at: extracted) }
        let file = try #require(firstFile(named: "passwd", under: extracted))
        #expect(try String(contentsOf: file, encoding: .utf8) == "root:x:0:0:root\n")
    }
}

@Suite("ClientArchiveService.putArchive on never-started containers")
struct ClientArchiveServicePreStartPutTests {

    /// buildx's docker-container driver uploads an empty tar to the builder
    /// container before starting it whenever it has no buildkitd.toml to
    /// inject. Docker answers 200; `ArchiveReader.extractContents` rejects an
    /// archive with no entries, so extracting it unconditionally turned the
    /// whole driver into a 500.
    @Test("an empty tar is a no-op, not an error")
    func emptyTarIsANoOp() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }

        try fixture.writeSnapshot(digest: "abc123", files: ["/etc/passwd": "root:x:0:0:root\n"])
        try fixture.writeRuntimeConfig(containerId: "builder", snapshotDigest: "abc123")
        let container = try fixture.makeContainer(id: "builder")

        // Two zeroed 512-byte blocks: a valid, empty tar.
        let tarPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("empty-\(UUID().uuidString).tar")
        defer { try? FileManager.default.removeItem(at: tarPath) }
        try Data(count: 1024).write(to: tarPath)

        try await fixture.service.putArchive(
            container: container, path: "/etc", tarPath: tarPath, noOverwriteDirNonDir: true)
    }

    @Test(
        "a copy stays inside the container's staging folder, `..` at the root staying there",
        arguments: [
            ("/etc/../../../../outside", "/outside/k"), ("../../../outside", "/outside/k"), ("/etc/./x/../y/", "/etc/y/k"),
            // A combining mark hides the slash from a comparison by Character.
            ("/../\u{301}a/../../\u{301}a/../../outside", "/outside/k"),
        ])
    func stagesInsideFolder(path: String, guestPath: String) async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }
        let store = try await fixture.makeStore()
        let container = try fixture.makeContainer(id: "web")

        try await fixture.putFile(named: "k", contents: "key", into: container, at: path)

        let staged = try #require(try await store.pending(containerId: "web").first)
        #expect(staged.guestPath == guestPath)
        #expect(staged.hostPath == fixture.staging.appendingPathComponent("web/files").path + guestPath)
        #expect(try String(contentsOfFile: staged.hostPath, encoding: .utf8) == "key")
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.state.path) == ["socktainer-prestart"])
    }

    @Test("a path with a NUL is refused")
    func nulInPath() async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.makeStore()
        let container = try fixture.makeContainer(id: "web")

        await #expect(throws: ClientArchiveError.self) {
            try await fixture.putFile(named: "k", contents: "key", into: container, at: "/a\0b/../c")
        }
        #expect(throws: ClientArchiveError.self) { try ArchiveUtility.cleanedForReading("/a\0b/.") }
    }

    @Test("an absolute archive entry can't leave the destination, and an empty one is the destination")
    func entryDestination() throws {
        #expect(try ArchiveUtility.destinationPath(for: "/../k", under: "/etc/") == "/etc/k")
        #expect(try ArchiveUtility.destinationPath(for: "./", under: "/etc") == "/etc")
        #expect(try ArchiveUtility.destinationPath(for: "", under: "/") == "/")
    }

    @Test(
        "a path to read keeps a trailing slash or dot",
        arguments: [
            ("/etc", "/etc"), ("etc/", "/etc/"), ("/etc/.", "/etc/."), ("/etc/./", "/etc/."), ("/etc/.//", "/etc/."),
            ("/a/../etc/..", "/"), ("..", "/"), ("/", "/"), ("/.", "/."), ("", "/"), ("/../etc/", "/etc/"),
        ])
    func cleanedForReading(path: String, expected: String) throws {
        #expect(try ArchiveUtility.cleanedForReading(path) == expected)
    }

    @Test("an archive entry that leaves the destination is refused", arguments: ["../k", "a/../../k", "./../k"])
    func refusesEscapingEntry(name: String) async throws {
        let fixture = PreStartFixture()
        defer { fixture.cleanUp() }
        let store = try await fixture.makeStore()
        let container = try fixture.makeContainer(id: "web")

        await #expect {
            try await fixture.putFile(named: name, contents: "key", into: container)
        } throws: { error in
            guard case ClientArchiveError.invalidArchive = error else { return false }
            return true
        }
        #expect(try await store.pending(containerId: "web").isEmpty)
    }

    @Test("a file that a later symlink of the archive replaces is not read from where that leads", arguments: [("f", "f", "../f"), ("d/f", "d", "..")])
    func refusesExtractedSymlink(path: String, link: String, target: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extracted-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("plain"), withIntermediateDirectories: true)
        try Data("host".utf8).write(to: root.appendingPathComponent("f"))
        try Data("mine".utf8).write(to: directory.appendingPathComponent("plain/f"))
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent(link).path, withDestinationPath: target)

        #expect(throws: ClientArchiveError.self) { try ArchiveUtility.extractedFile(path, in: directory) }
        #expect(try Data(contentsOf: ArchiveUtility.extractedFile("./plain/f", in: directory)) == Data("mine".utf8))
    }
}

// MARK: - Fixture

private struct PreStartFixture {
    let appSupport: URL
    let service: ClientArchiveService
    let store = PreStartInjectionStore()

    init() {
        appSupport = FileManager.default.temporaryDirectory.appendingPathComponent("prestart-\(UUID().uuidString)")
        // No real guest sync: a unit test must not reach XPC (the running-container
        // test would otherwise exec /bin/sync through ContainerClient).
        service = ClientArchiveService(appSupportPath: appSupport, flushGuest: { _ in }, injectionStore: store)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: appSupport)
    }

    /// Nested, so that what leaves the staging folder by a few levels is still removed.
    var state: URL { appSupport.appendingPathComponent("a/b/c/state") }
    var staging: URL { state.appendingPathComponent("socktainer-prestart") }

    /// The service's store of staged files, ready for use.
    func makeStore() async throws -> PreStartInjectionStore {
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        await store.configure(storageDirectory: state, logger: Logger(label: "test"))
        return store
    }

    func makeContainer(id: String, status: RuntimeStatus = .stopped, startedDate: Date? = nil) throws -> ContainerSnapshot {
        let proc = ProcessConfiguration(
            executable: "/bin/sh", arguments: [], environment: [],
            workingDirectory: "/", terminal: false, user: .id(uid: 0, gid: 0)
        )
        let img = ImageDescription(
            reference: "busybox:latest",
            descriptor: Descriptor(mediaType: "application/vnd.oci.image.index.v1+json", digest: "sha256:abc", size: 0)
        )
        let config = ContainerConfiguration(id: id, image: img, process: proc)
        return ContainerSnapshot(configuration: config, status: status, networks: [], startedDate: startedDate)
    }

    /// Build an ext4 snapshot under snapshots/<digest>/snapshot (the layout
    /// Apple Container produces at image create time).
    func writeSnapshot(digest: String, files: [String: String], links: [String: String] = [:]) throws {
        let dir = appSupport.appendingPathComponent("snapshots/\(digest)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = try EXT4.Formatter(FilePath(dir.appendingPathComponent("snapshot").path))
        for (path, contents) in files {
            let stream = InputStream(data: Data(contents.utf8))
            stream.open()
            try formatter.create(path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, 0o644), buf: stream, recursion: true)
            stream.close()
        }
        for (path, target) in links {
            try formatter.create(path: FilePath(path), link: FilePath(target), mode: EXT4.Inode.Mode(.S_IFLNK, 0o777), recursion: true)
        }
        try formatter.close()
    }

    /// Write a container's runtime-configuration.json pointing at the snapshot.
    func writeRuntimeConfig(containerId: String, snapshotDigest: String) throws {
        let source =
            appSupport
            .appendingPathComponent("snapshots/\(snapshotDigest)")
            .appendingPathComponent("snapshot")
            .path
        let json = """
            {"containerRootFilesystem":{"source":"\(source)","type":{"block":{"cache":{"on":{}},"format":"ext4","sync":{"fsync":{}}}},"options":[],"destination":"/","attachments":[]}}
            """
        try writeRawRuntimeConfig(containerId: containerId, contents: json)
    }

    func writeRawRuntimeConfig(containerId: String, contents: String) throws {
        let dir = appSupport.appendingPathComponent("containers/\(containerId)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try contents.write(
            to: dir.appendingPathComponent("runtime-configuration.json"),
            atomically: true,
            encoding: .utf8)
    }

    /// Write a container's private rootfs.ext4 (as Apple provisions it at start).
    func writeRootfs(containerId: String, files: [String: String]) throws {
        let dir = appSupport.appendingPathComponent("containers/\(containerId)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = try EXT4.Formatter(FilePath(dir.appendingPathComponent("rootfs.ext4").path))
        for (path, contents) in files {
            let stream = InputStream(data: Data(contents.utf8))
            stream.open()
            try formatter.create(path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, 0o644), buf: stream, recursion: true)
            stream.close()
        }
        try formatter.close()
    }

    /// Upload one file, as `docker cp` does.
    func putFile(
        named name: String, contents: String, mode: mode_t = 0o644, into container: ContainerSnapshot, at path: String = "/etc"
    ) async throws {
        let tarPath = appSupport.appendingPathComponent("upload.tar")
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: tarPath)
        let entry = WriteEntry()
        entry.path = name
        entry.fileType = .regular
        entry.permissions = mode
        entry.size = Int64(contents.utf8.count)
        try writer.writeEntry(entry: entry, data: Data(contents.utf8))
        try writer.finishEncoding()
        try await service.putArchive(
            container: container, path: path, tarPath: tarPath, noOverwriteDirNonDir: true)
    }

    /// Parse a tar's entries (path + file type) via ArchiveReader — unlike
    /// filesystem extraction this sees the raw entry list, so it can assert
    /// there is no leading "./" directory entry.
    func tarEntries(_ data: Data) throws -> [(path: String, type: URLFileResourceType)] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("entries-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tarPath = dir.appendingPathComponent("archive.tar")
        try data.write(to: tarPath)
        let reader = try ArchiveReader(file: tarPath)
        return reader.makeStreamingIterator().map { entry, _ in (entry.path ?? "", entry.fileType) }
    }

    func extractTar(_ data: Data) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("extract-\(UUID().uuidString)")
        let tarPath = dir.appendingPathComponent("archive.tar")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: tarPath)
        let out = dir.appendingPathComponent("out")
        try ArchiveUtility.extract(tarPath: tarPath, to: out)
        return out
    }
}

private func firstFile(named name: String, under directory: URL) -> URL? {
    guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
        return nil
    }
    return enumerator.compactMap { $0 as? URL }.first { $0.lastPathComponent == name }
}
