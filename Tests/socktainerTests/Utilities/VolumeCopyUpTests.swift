import ContainerResource
import ContainerizationArchive
import ContainerizationEXT4
import Foundation
import Logging
import SystemPackage
import Testing
import os

@testable import socktainer

@Suite("VolumeCopyUp — Docker's copy-up onto an empty named volume")
final class VolumeCopyUpTests {
    private let logger = Logger(label: "test")

    @Test("a fresh volume counts as empty, one with contents does not")
    func recognisesAnEmptyVolume() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }

        try fixture.makeVolume()
        #expect(VolumeCopyUp.isEmpty(volumeImagePath: fixture.volume.path))

        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/seed.txt", "hello\n", mode: 0o640)
        }
        try VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        #expect(!VolumeCopyUp.isEmpty(volumeImagePath: fixture.volume.path))
    }

    @Test("a volume whose /lost+found holds recovered files is not empty, and create keeps them")
    func keepsRecoveredFiles() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makePostgresRootfs()
        try fixture.makeVolume()
        let editor = try EXT4Editor(devicePath: FilePath(fixture.volume.path))
        try editor.addFile(path: "/lost+found/#12", data: Data("recovered".utf8))
        try editor.sync()

        #expect(!VolumeCopyUp.isEmpty(volumeImagePath: fixture.volume.path))
        ContainerCreateRoute.copyUpBlocking(
            [(source: fixture.volume.path, destination: "/data", copyData: true)],
            fromRootfs: fixture.rootfs, logger: logger)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        #expect(try reader.readFile(at: FilePath("/lost+found/#12")) == Data("recovered".utf8))
    }

    @Test("a volume with an unreplayed journal is left as it is: its files may exist only there", arguments: [true, false])
    func keepsVolumeWithUnreplayedJournal(copyData: Bool) throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makePostgresRootfs()
        try fixture.makeVolume(size: 16 * 1024 * 1024, journal: EXT4.JournalConfig(defaultMode: .ordered))
        try fixture.markJournalUnreplayed()
        let before = try fixture.volumeFileNumber()

        ContainerCreateRoute.copyUpBlocking(
            [(source: fixture.volume.path, destination: "/data", copyData: copyData)],
            fromRootfs: fixture.rootfs, logger: logger)

        #expect(try fixture.volumeFileNumber() == before)
    }

    @Test("contents, ownership and permissions arrive at the volume root")
    func copiesOwnershipAndPermissions() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        try fixture.makeRootfs { formatter in
            try formatter.create(
                path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o750),
                uid: 1000, gid: 1000)
            try fixture.writeFile(formatter, "/data/seed.txt", "hello\n", mode: 0o640, uid: 1000, gid: 1000)
        }

        try VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        let (_, root) = try reader.stat(FilePath("/"))
        #expect(root.fullUid == 1000)
        #expect(root.fullGid == 1000)
        #expect(root.mode & 0o777 == 0o750)

        let (_, file) = try reader.stat(FilePath("/seed.txt"))
        #expect(file.fullUid == 1000)
        #expect(file.mode & 0o777 == 0o640)
        #expect(try reader.readFile(at: FilePath("/seed.txt")) == Data("hello\n".utf8))
    }

    @Test("the rebuild leaves no /lost+found behind")
    func dropsLostAndFound() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        #expect(
            try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
                .listDirectory(FilePath("/")).contains("lost+found"))

        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
        }
        try VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let entries = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
            .listDirectory(FilePath("/"))
        #expect(!entries.contains("lost+found"))
    }

    @Test(
        "the rebuild keeps the volume's journal mode, journal size and file size",
        arguments: [
            nil,
            EXT4.JournalConfig(defaultMode: .ordered),
            EXT4.JournalConfig(size: 8 * 1024 * 1024, defaultMode: .writeback),
            EXT4.JournalConfig(defaultMode: .journal),
            EXT4.JournalConfig(),
        ])
    func keepsJournal(journal: EXT4.JournalConfig?) throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume(size: 16 * 1024 * 1024, journal: journal)
        let before = try VolumeImageLayout(fixture.volume)
        #expect(before.hasJournal == (journal != nil))

        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/seed.txt", "hello\n", mode: 0o640)
        }
        try VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        #expect(try VolumeImageLayout(fixture.volume) == before)
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        #expect(try reader.readFile(at: FilePath("/seed.txt")) == Data("hello\n".utf8))
    }

    @Test("nested directories and symlinks survive the copy")
    func copiesTreeAndSymlinks() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try formatter.create(path: FilePath("/data/nested"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/nested/deep.txt", "deep\n", mode: 0o644)
            try formatter.create(
                path: FilePath("/data/link"), link: FilePath("/nested/deep.txt"),
                mode: EXT4.Inode.Mode(.S_IFLNK, 0o777))
        }

        // The fixture has to hold a symlink before the copy can be blamed for one.
        let sourceReader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.rootfs.path))
        #expect(try sourceReader.listDirectory(FilePath("/data")).contains("link"))

        try VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        #expect(try reader.readFile(at: FilePath("/nested/deep.txt")) == Data("deep\n".utf8))
        let (_, link) = try reader.stat(FilePath("/link"), followSymlinks: false)
        #expect(link.isSymlink)
    }

    @Test("a file larger than one read buffer arrives whole")
    func copiesLargeFileInChunks() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        let payload = String(repeating: "abcdefgh", count: 200_000)  // 1.6 MB
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/big.bin", payload, mode: 0o644)
        }

        try VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        #expect(try reader.readFile(at: FilePath("/big.bin")) == Data(payload.utf8))
    }

    @Test("a second name for a file stays a hard link, not a second copy")
    func copiesHardLinksAsLinks() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/original.txt", "shared\n", mode: 0o644)
            try formatter.link(link: FilePath("/data/second.txt"), target: FilePath("/data/original.txt"))
        }

        try VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        let (firstNumber, first) = try reader.stat(FilePath("/original.txt"))
        let (secondNumber, _) = try reader.stat(FilePath("/second.txt"))
        #expect(firstNumber == secondNumber)
        #expect(first.linksCount == 2)
        #expect(try reader.readFile(at: FilePath("/second.txt")) == Data("shared\n".utf8))
    }

    @Test("copy-up work runs on its own dispatch queue, off the cooperative thread pool")
    func populatesVolumesOnCopyUpQueue() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        let container = try fixture.makeContainerWithRootfs()
        try fixture.makeVolume()

        await confirmation("copy-up ran on its own queue") { ranOnCopyUpQueue in
            await ContainerCreateRoute.populateEmptyVolumes(
                [(source: fixture.volume.path, destination: "/var/lib/postgresql/data", copyData: true)],
                for: container, appSupportPath: fixture.directory, logger: logger, listContainers: { [] },
                copyUp: { _, _, _ in
                    let queueLabel = String(cString: __dispatch_queue_get_label(nil))
                    if queueLabel == VolumeCopyUp.copyUpQueueLabel { ranOnCopyUpQueue() }
                })
        }
    }

    @Test("a create waits for its copy-up to finish")
    func waitsForCopyUpToFinish() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        let container = try fixture.makeContainerWithRootfs()
        try fixture.makeVolume()

        await confirmation("copy-up finished before the create went on") { copyUpFinished in
            await ContainerCreateRoute.populateEmptyVolumes(
                [(source: fixture.volume.path, destination: "/var/lib/postgresql/data", copyData: true)],
                for: container, appSupportPath: fixture.directory, logger: logger, listContainers: { [] },
                copyUp: { _, _, _ in
                    Thread.sleep(forTimeInterval: 0.2)
                    copyUpFinished()
                })
        }
    }

    @Test("copy-ups of concurrent creates onto different volumes run in parallel")
    func runsConcurrentCopyUpsInParallel() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        let container = try fixture.makeContainerWithRootfs()
        let volumes = [try fixture.makeVolume(named: "first.img"), try fixture.makeVolume(named: "second.img")]
        let logger = logger
        let firstStarted = DispatchSemaphore(value: 0)
        let secondStarted = DispatchSemaphore(value: 0)

        await confirmation("each copy-up saw the other one running", expectedCount: 2) { sawOtherRunning in
            await withTaskGroup(of: Void.self) { creates in
                for (volume, started, otherStarted) in [(volumes[0], firstStarted, secondStarted), (volumes[1], secondStarted, firstStarted)] {
                    creates.addTask {
                        await ContainerCreateRoute.populateEmptyVolumes(
                            [(source: volume.path, destination: "/var/lib/postgresql/data", copyData: true)],
                            for: container, appSupportPath: fixture.directory, logger: logger, listContainers: { [] },
                            copyUp: { _, _, _ in
                                started.signal()
                                if otherStarted.wait(timeout: .now() + 10) == .success { sawOtherRunning() }
                            })
                    }
                }
            }
        }
    }

    @Test("no more copy-ups run at once than the limit allows")
    func capsConcurrentCopyUps() async {
        let running = RunningPeak()

        await withTaskGroup(of: Void.self) { creates in
            for _ in 0..<(VolumeCopyUp.maxConcurrentCopyUps * 3) {
                creates.addTask {
                    await VolumeCopyUp.run {
                        running.enter()
                        Thread.sleep(forTimeInterval: 0.05)
                        running.leave()
                    }
                }
            }
        }

        #expect(running.peak <= VolumeCopyUp.maxConcurrentCopyUps)
    }

    enum ContainerChange: CaseIterable {
        case none, deleted, replaced

        var expectedCopyUps: Int { self == .none ? 1 : 0 }
    }

    @Test(
        "a queued copy-up is skipped when its container is deleted or replaced meanwhile",
        .timeLimit(.minutes(1)), arguments: ContainerChange.allCases)
    func skipsQueuedCopyUpOfGoneContainer(change: ContainerChange) async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        let container = try fixture.makeContainerWithRootfs()
        try fixture.makeVolume()
        let logger = logger
        let queue = OperationQueue()
        // Lets the check for an empty volume through, and holds the copy-up itself.
        let suspendQueue: @Sendable () async throws -> [ContainerSnapshot] = {
            while queue.operationCount > 0 { try await Task.sleep(for: .milliseconds(5)) }
            queue.isSuspended = true
            return []
        }

        try await confirmation("copy-up ran", expectedCount: change.expectedCopyUps) { copyUpRan in
            async let create: Void = ContainerCreateRoute.populateEmptyVolumes(
                [(source: fixture.volume.path, destination: "/var/lib/postgresql/data", copyData: true)],
                for: container, appSupportPath: fixture.directory, logger: logger, queue: queue, listContainers: suspendQueue,
                copyUp: { _, _, _ in copyUpRan() })
            defer { queue.isSuspended = false }

            while !queue.isSuspended || queue.operationCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
            switch change {
            case .none: break
            case .deleted: try fixture.deleteContainer(container.id)
            case .replaced: try fixture.replaceRootfs(ofContainer: container.id)
            }
            queue.isSuspended = false
            await create
        }
    }

    @Test("a create without copy-up candidates never schedules copy-up work")
    func skipsCopyUpWithoutCandidates() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        let container = try fixture.makeContainerWithRootfs()

        await confirmation("copy-up skipped", expectedCount: 0) { copyUpRan in
            await ContainerCreateRoute.populateEmptyVolumes(
                [], for: container, appSupportPath: fixture.directory, logger: logger,
                copyUp: { _, _, _ in copyUpRan() })
        }
    }

    @Test("a create whose image filesystem cannot be found never schedules copy-up work")
    func skipsCopyUpWithoutImageFilesystem() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        let container = try makeContainerSnapshot(nativeId: "postgres", networks: [], labels: [:])
        try fixture.makeVolume()

        await confirmation("copy-up skipped", expectedCount: 0) { copyUpRan in
            await ContainerCreateRoute.populateEmptyVolumes(
                [(source: fixture.volume.path, destination: "/var/lib/postgresql/data", copyData: true)],
                for: container, appSupportPath: fixture.directory, logger: logger, listContainers: { [] },
                copyUp: { _, _, _ in copyUpRan() })
        }
    }

    @Test("a volume that already holds data is left untouched")
    func leavesPopulatedVolumeUntouched() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makePostgresRootfs()
        try fixture.makeVolume(holding: "existing database\n", at: "/PG_VERSION")
        let before = try Data(contentsOf: fixture.volume)

        ContainerCreateRoute.copyUpBlocking(
            [(source: fixture.volume.path, destination: "/data", copyData: true)],
            fromRootfs: fixture.rootfs, logger: logger)

        #expect(try Data(contentsOf: fixture.volume) == before)
    }

    @Test("a volume that cannot be prepared does not keep the next one from being filled")
    func fillsRemainingVolumesAfterFailure() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makePostgresRootfs()
        try fixture.makeVolume()
        let unwritableVolume = try fixture.makeVolumeInReadOnlyDirectory()
        defer { fixture.restoreWriteAccess(around: unwritableVolume) }

        ContainerCreateRoute.copyUpBlocking(
            [
                (source: unwritableVolume.path, destination: "/data", copyData: true),
                (source: fixture.volume.path, destination: "/data", copyData: true),
            ],
            fromRootfs: fixture.rootfs, logger: logger)

        #expect(VolumeCopyUp.isEmpty(volumeImagePath: unwritableVolume.path))
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        #expect(try reader.readFile(at: FilePath("/PG_VERSION")) == Data("17\n".utf8))
    }

    @Test("a nocopy volume loses /lost+found but gets nothing from the image", arguments: [true, false])
    func noCopyVolumeStaysEmpty(copyData: Bool) async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume(rootUid: 70)
        let container = try fixture.makeContainerWithRootfs()

        await ContainerCreateRoute.populateEmptyVolumes(
            [(source: fixture.volume.path, destination: "/data", copyData: copyData)],
            for: container, appSupportPath: fixture.directory, logger: logger, listContainers: { [] })

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        let entries = try reader.listDirectory(FilePath("/"))
        #expect(entries.filter { $0 != "." && $0 != ".." } == (copyData ? ["PG_VERSION"] : []))
        #expect(try reader.stat(FilePath("/")).inode.fullUid == (copyData ? 0 : 70))
    }

    @Test("only the image's filesystem is kept open, never a nocopy volume's own")
    func noCopyVolumeIsNotCached() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
        }
        let volumes = try fixture.makeVolumes(count: 2)
        let opened = OpenedPaths()
        let readers = FileReaderCache<EXT4.EXT4Reader>(capacity: 4, idleTimeout: .seconds(300)) { path in
            opened.append(path)
            return try EXT4.EXT4Reader(blockDevice: FilePath(path))
        }

        ContainerCreateRoute.copyUpBlocking(
            [
                (source: volumes[0].path, destination: "/data", copyData: false),
                (source: volumes[1].path, destination: "/data", copyData: true),
            ],
            fromRootfs: fixture.rootfs, logger: logger, readers: readers)

        #expect(opened.paths == [fixture.rootfs.path])
        for volume in volumes {
            let reader = try EXT4.EXT4Reader(blockDevice: FilePath(volume.path))
            #expect(try reader.listDirectory(FilePath("/")).contains("lost+found") == false)
        }
    }

    @Test("a volume another container set up while this copy-up waited is left alone", arguments: [true, false])
    func keepsVolumeSetUpWhileWaiting(otherContainerWroteData: Bool) throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/seed.txt", "from the image\n", mode: 0o644)
        }
        try fixture.makeVolume()
        var volumeOfOtherContainer: FileIdentity?
        let readers = FileReaderCache<EXT4.EXT4Reader>(capacity: 4, idleTimeout: .seconds(300)) { path in
            try FileManager.default.removeItem(at: fixture.volume)
            if otherContainerWroteData {
                try fixture.makeVolume(holding: "16\n", at: "/PG_VERSION")
            } else {
                try fixture.makeVolume()
            }
            volumeOfOtherContainer = try FileIdentity(path: fixture.volume.path)
            return try EXT4.EXT4Reader(blockDevice: FilePath(path))
        }

        ContainerCreateRoute.copyUpBlocking(
            [(source: fixture.volume.path, destination: "/data", copyData: true)],
            fromRootfs: fixture.rootfs, logger: logger, readers: readers)

        #expect(volumeOfOtherContainer != nil)
        #expect(try FileIdentity(path: fixture.volume.path) == volumeOfOtherContainer)
    }

    @Test("a nocopy volume that is not new is left alone", arguments: [true, false])
    func noCopyLeavesUsedVolume(recoveredFile: Bool) throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        let formatter = try EXT4.Formatter(FilePath(fixture.volume.path), blockSize: 4096, minDiskSize: 8 * 1024 * 1024)
        if recoveredFile {
            try fixture.writeFile(formatter, "/lost+found/#12", "data\n", mode: 0o644)
        } else {
            try formatter.unlink(path: FilePath("/lost+found"))
        }
        try formatter.close()
        try fixture.makeRootfs { _ in }
        let image = try Data(contentsOf: fixture.volume)

        ContainerCreateRoute.copyUpBlocking(
            [(source: fixture.volume.path, destination: "/data", copyData: false)],
            fromRootfs: fixture.rootfs, logger: logger)

        #expect(try Data(contentsOf: fixture.volume) == image)
    }

    @Test("an image with nothing at the mount path still yields a usable volume")
    func handlesMissingSourcePath() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume()
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/other"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
        }

        try VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let entries = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
            .listDirectory(FilePath("/"))
        #expect(!entries.contains("lost+found"))
    }

    @Test("copying a file reads its source once per MiB, not once per 4 KiB block")
    func readsSourceOncePerMiB() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume(size: 16 * 1024 * 1024)
        let payload = blockDistinctBytes(count: 8 * 1024 * 1024)
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/lib.jar", payload, mode: 0o644)
        }
        let sourceReads = ReadCounter()

        try VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger,
            fileContents: { reader, path, size in
                CountingStream(VolumeCopyUp.ext4FileContents(reader, path, size), counter: sourceReads)
            })

        #expect(sourceReads.count == 8)
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        #expect(try reader.readFile(at: FilePath("/lib.jar")) == payload)
    }

    @Test("files sized around the read buffer boundary arrive byte for byte")
    func copiesBufferBoundarySizesExactly() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeVolume(size: 16 * 1024 * 1024)
        let mebibyte = 1024 * 1024
        let files: [String: Data] = [
            "empty.txt": Data(),
            "one-byte.txt": blockDistinctBytes(count: 1),
            "just-under.bin": blockDistinctBytes(count: mebibyte - 1),
            "exact.bin": blockDistinctBytes(count: mebibyte),
            "just-over.bin": blockDistinctBytes(count: mebibyte + 1),
            "several.bin": blockDistinctBytes(count: 3 * mebibyte + mebibyte / 2),
        ]
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            for (name, contents) in files {
                try fixture.writeFile(formatter, "/data/\(name)", contents, mode: 0o644)
            }
        }

        try VolumeCopyUp.populate(
            volumeImagePath: fixture.volume.path, fromRootfs: fixture.rootfs.path,
            sourcePath: "/data", logger: logger)

        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(fixture.volume.path))
        for (name, contents) in files {
            #expect(try reader.readFile(at: FilePath("/\(name)")) == contents, "\(name)")
        }
    }

    @Test("repeated copy-ups from one image open its filesystem once")
    func opensRootfsOncePerImage() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/seed.txt", "hello\n", mode: 0o644)
        }
        let opens = ReadCounter()
        let readers = FileReaderCache<EXT4.EXT4Reader>(capacity: 4, idleTimeout: .seconds(300)) { path in
            opens.increment()
            return try EXT4.EXT4Reader(blockDevice: FilePath(path))
        }

        for volume in try fixture.makeVolumes(count: 3) {
            try VolumeCopyUp.populate(
                volumeImagePath: volume.path, fromRootfs: fixture.rootfs.path,
                sourcePath: "/data", logger: logger, readers: readers)
            let reader = try EXT4.EXT4Reader(blockDevice: FilePath(volume.path))
            #expect(try reader.readFile(at: FilePath("/seed.txt")) == Data("hello\n".utf8))
        }

        #expect(opens.count == 1)
    }

    @Test("parallel copy-ups from one image each get the full contents")
    func parallelCopyUpsShareTheReaderSafely() throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        let payload = blockDistinctBytes(count: 2 * 1024 * 1024 + 4097)
        try fixture.makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
            try fixture.writeFile(formatter, "/data/state.db", payload, mode: 0o644)
        }
        let volumes = try fixture.makeVolumes(count: 6)
        let readers = FileReaderCache<EXT4.EXT4Reader>(capacity: 4, idleTimeout: .seconds(300)) { path in
            try EXT4.EXT4Reader(blockDevice: FilePath(path))
        }
        let logger = self.logger

        DispatchQueue.concurrentPerform(iterations: volumes.count) { index in
            try? VolumeCopyUp.populate(
                volumeImagePath: volumes[index].path, fromRootfs: fixture.rootfs.path,
                sourcePath: "/data", logger: logger, readers: readers)
        }

        for volume in volumes {
            let reader = try EXT4.EXT4Reader(blockDevice: FilePath(volume.path))
            #expect(try reader.readFile(at: FilePath("/state.db")) == payload)
        }
    }

    @Test("create fills an empty volume only if no container may have it attached", arguments: [RuntimeStatus.running, .stopped])
    func createLeavesAttachedVolume(status: RuntimeStatus) async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        let created = try fixture.makeContainerWithRootfs()
        try fixture.makeVolume()
        let user = try fixture.makeVolumeUser(status: status)
        let attached = try fixture.volumeFileNumber()

        await ContainerCreateRoute.populateEmptyVolumes(
            [(source: fixture.volume.path, destination: "/data", copyData: true)],
            for: created, appSupportPath: fixture.directory, logger: logger,
            listContainers: { [created, user] })

        #expect(try (fixture.volumeFileNumber() == attached) == (status == .running))
        #expect(VolumeCopyUp.isEmpty(volumeImagePath: fixture.volume.path) == (status == .running))
    }

    @Test("a volume keeps what a container writes that started on it while another was being created", .timeLimit(.minutes(1)))
    func createLeavesVolumeOfStartingContainer() async throws {
        let fixture = CopyUpFixture()
        defer { fixture.cleanUp() }
        let created = try fixture.makeContainerWithRootfs()
        try fixture.makeVolume()
        let stopped = try fixture.makeVolumeUser(status: .stopped)
        let running = try fixture.makeVolumeUser(status: .running)
        let isRunning = OSAllocatedUnfairLock(initialState: false)
        let attached = try fixture.volumeFileNumber()
        let image = fixture.volume.path
        let (booted, boot) = AsyncStream.makeStream(of: Void.self)

        async let start: Void = VolumeImageGate.shared.whileStarting(stopped) {
            boot.finish()
            let createWaits = try? await pollUntil(timeoutSeconds: 10) { await VolumeImageGate.shared.waiting(for: image) == 1 }
            #expect(createWaits == true)
            isRunning.withLock { $0 = true }
        }
        for await _ in booted {}
        await ContainerCreateRoute.populateEmptyVolumes(
            [(source: fixture.volume.path, destination: "/data", copyData: true)],
            for: created, appSupportPath: fixture.directory, logger: logger,
            listContainers: { [created, isRunning.withLock { $0 } ? running : stopped] })
        await start

        #expect(try fixture.volumeFileNumber() == attached)
    }

}

// MARK: - Fixture

private struct CopyUpFixture {
    let directory: URL
    let volume: URL
    let rootfs: URL

    init() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("copyup-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        volume = directory.appendingPathComponent("volume.img")
        rootfs = directory.appendingPathComponent("rootfs.ext4")
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A volume as Apple Container hands it over: empty apart from /lost+found.
    func makeVolume(size: UInt64 = 8 * 1024 * 1024, journal: EXT4.JournalConfig? = nil, rootUid: UInt32 = 0) throws {
        try Self.formatEmptyVolume(at: volume, size: size, journal: journal, rootUid: rootUid)
    }

    func makeVolumes(count: Int) throws -> [URL] {
        try (0..<count).map { index in
            let url = directory.appendingPathComponent("volume-\(index).img")
            try Self.formatEmptyVolume(at: url, size: 16 * 1024 * 1024)
            return url
        }
    }

    func makeVolume(named name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Self.formatEmptyVolume(at: url, size: 8 * 1024 * 1024)
        return url
    }

    /// Tells whether the volume's image was replaced: a VM keeps the file it opened.
    func volumeFileNumber() throws -> UInt64? {
        try FileManager.default.attributesOfItem(atPath: volume.path)[.systemFileNumber] as? UInt64
    }

    /// Sets the superblock's `needs_recovery`, which a mounted volume carries until a clean unmount.
    func markJournalUnreplayed() throws {
        let incompatFeatures = try EXT4.EXT4Reader(blockDevice: FilePath(volume.path)).superBlock.featureIncompat
        let image = try FileHandle(forUpdating: volume)
        defer { try? image.close() }
        try image.seek(toOffset: 1024 + 0x60)  // superblock, s_feature_incompat
        try image.write(contentsOf: withUnsafeBytes(of: (incompatFeatures | 0x4).littleEndian) { Data($0) })
    }

    func makeVolumeUser(status: RuntimeStatus) throws -> ContainerSnapshot {
        var user = try makeContainerSnapshot(nativeId: "user", networks: [], labels: [:], status: status)
        user.configuration.mounts = [.volume(name: "data", format: "ext4", source: volume.path, destination: "/mnt", options: [])]
        return user
    }

    private static func formatEmptyVolume(at url: URL, size: UInt64, journal: EXT4.JournalConfig? = nil, rootUid: UInt32 = 0) throws {
        let formatter = try EXT4.Formatter(FilePath(url.path), blockSize: 4096, minDiskSize: size, journal: journal)
        if rootUid != 0 {
            try formatter.create(path: FilePath("/"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755), uid: rootUid)
        }
        try formatter.close()
    }

    func makeVolume(holding contents: String, at path: String) throws {
        let formatter = try EXT4.Formatter(FilePath(volume.path), blockSize: 4096, minDiskSize: 8 * 1024 * 1024)
        try writeFile(formatter, path, contents, mode: 0o600)
        try formatter.close()
    }

    func makeVolumeInReadOnlyDirectory() throws -> URL {
        let readOnlyDirectory = directory.appendingPathComponent("read-only")
        try FileManager.default.createDirectory(at: readOnlyDirectory, withIntermediateDirectories: true)
        let volume = readOnlyDirectory.appendingPathComponent("volume.img")
        try Self.formatEmptyVolume(at: volume, size: 8 * 1024 * 1024)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDirectory.path)
        return volume
    }

    func restoreWriteAccess(around volume: URL) {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: volume.deletingLastPathComponent().path)
    }

    func makePostgresRootfs() throws {
        try makeRootfs { formatter in
            try formatter.create(path: FilePath("/data"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o700))
            try writeFile(formatter, "/data/PG_VERSION", "17\n", mode: 0o600)
        }
    }

    func makeContainerWithRootfs() throws -> ContainerSnapshot {
        let container = try makeContainerSnapshot(nativeId: "postgres", networks: [], labels: [:])
        try makePostgresRootfs()
        try registerRootfs(rootfs, forContainer: container.id)
        return container
    }

    func deleteContainer(_ containerId: String) throws {
        try FileManager.default.removeItem(at: directory.appendingPathComponent("containers/\(containerId)"))
    }

    func replaceRootfs(ofContainer containerId: String) throws {
        let replacement = directory.appendingPathComponent("replacement-rootfs.ext4")
        try Data().write(to: replacement)
        try registerRootfs(replacement, forContainer: containerId)
    }

    /// Mirrors the file Apple Container writes at create time to say where the image's filesystem is.
    private func registerRootfs(_ rootfs: URL, forContainer containerId: String) throws {
        let containerDirectory = directory.appendingPathComponent("containers/\(containerId)")
        try FileManager.default.createDirectory(at: containerDirectory, withIntermediateDirectories: true)
        let configuration = ["containerRootFilesystem": ["source": rootfs.path]]
        try JSONEncoder().encode(configuration)
            .write(to: containerDirectory.appendingPathComponent("runtime-configuration.json"))
    }

    func makeRootfs(_ build: (EXT4.Formatter) throws -> Void) throws {
        let formatter = try EXT4.Formatter(FilePath(rootfs.path), blockSize: 4096, minDiskSize: 32 * 1024 * 1024)
        try build(formatter)
        try formatter.close()
    }

    func writeFile(
        _ formatter: EXT4.Formatter, _ path: String, _ contents: String,
        mode: UInt16, uid: UInt32 = 0, gid: UInt32 = 0
    ) throws {
        try writeFile(formatter, path, Data(contents.utf8), mode: mode, uid: uid, gid: gid)
    }

    func writeFile(
        _ formatter: EXT4.Formatter, _ path: String, _ contents: Data,
        mode: UInt16, uid: UInt32 = 0, gid: UInt32 = 0
    ) throws {
        let stream = InputStream(data: contents)
        stream.open()
        defer { stream.close() }
        try formatter.create(
            path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, mode),
            buf: stream, uid: uid, gid: gid)
    }
}

/// What a rebuild of a volume image has to leave as it was, read straight from the superblock.
private struct VolumeImageLayout: Equatable {
    let hasJournal: Bool
    let mountOptions: UInt32
    let journalSize: UInt64
    let fileSize: UInt64

    init(_ image: URL) throws {
        let superBlock = try EXT4.EXT4Reader(blockDevice: FilePath(image.path)).superBlock
        hasJournal = superBlock.featureCompat & 0x4 != 0
        mountOptions = superBlock.defaultMountOpts
        journalSize = UInt64(superBlock.journalBlocks.15) << 32 | UInt64(superBlock.journalBlocks.16)
        let attributes = try FileManager.default.attributesOfItem(atPath: image.path)
        fileSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    }
}

private func blockDistinctBytes(count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 12)) })
}

private final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }

    func increment() {
        lock.withLock { value += 1 }
    }
}

private final class OpenedPaths: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var paths: [String] { lock.withLock { recorded } }

    func append(_ path: String) {
        lock.withLock { recorded.append(path) }
    }
}

private final class RunningPeak: @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    private var highest = 0

    var peak: Int { lock.withLock { highest } }

    func enter() {
        lock.withLock {
            running += 1
            highest = max(highest, running)
        }
    }

    func leave() {
        lock.withLock { running -= 1 }
    }
}

private final class CountingStream: ReadableStream {
    private let base: any ReadableStream
    private let counter: ReadCounter

    init(_ base: any ReadableStream, counter: ReadCounter) {
        self.base = base
        self.counter = counter
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int {
        let read = base.read(buffer, maxLength: maxLength)
        if read > 0 { counter.increment() }
        return read
    }
}
