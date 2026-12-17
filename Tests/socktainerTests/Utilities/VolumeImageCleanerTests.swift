import ContainerizationEXT4
import Foundation
import Logging
import SystemPackage
import Testing

@testable import socktainer

/// Tests for VolumeImageCleaner — removing `/lost+found` from fresh EXT4 volumes.
final class VolumeImageCleanerTests {
    let tempDir: URL
    let logger = Logger(label: "test.volume-clean")

    init() {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("vol-clean-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// Formats a fresh EXT4 image the way Apple Container does — which always
    /// creates `/lost+found` at the root.
    private func freshExt4Image(name: String = "vol.img", journal: EXT4.JournalConfig? = nil) throws -> URL {
        let path = tempDir.appendingPathComponent(name)
        let formatter = try EXT4.Formatter(FilePath(path.path), blockSize: 4096, minDiskSize: 16 * 1024 * 1024, journal: journal)
        try formatter.close()
        return path
    }

    @Test("A freshly-formatted EXT4 image contains /lost+found (baseline)")
    func freshImageHasLostFound() throws {
        let img = try freshExt4Image()
        let editor = try EXT4Editor(devicePath: FilePath(img.path))
        #expect(editor.exists(path: "/lost+found") == true)
    }

    @Test("removeLostFound deletes /lost+found and leaves a readable filesystem")
    func removesLostFound() throws {
        let img = try freshExt4Image()
        VolumeImageCleaner.removeLostFound(imagePath: img.path, logger: logger)

        let editor = try EXT4Editor(devicePath: FilePath(img.path))
        #expect(editor.exists(path: "/lost+found") == false)
        // Root remains a valid, readable ext4 filesystem.
        #expect(editor.exists(path: "/") == true)
    }

    @Test("removeLostFound keeps the volume's journal and size")
    func keepsJournal() throws {
        let img = try freshExt4Image(journal: .init(defaultMode: .ordered))
        let before = try VolumeImageLayout(img)
        #expect(before.hasJournal)

        VolumeImageCleaner.removeLostFound(imagePath: img.path, logger: logger)

        #expect(try VolumeImageLayout(img) == before)
        #expect(try EXT4Editor(devicePath: FilePath(img.path)).exists(path: "/lost+found") == false)
    }

    @Test("removeLostFound does not add a journal to a volume without one")
    func addsNoJournal() throws {
        let img = try freshExt4Image()
        let before = try VolumeImageLayout(img)
        VolumeImageCleaner.removeLostFound(imagePath: img.path, logger: logger)
        #expect(try VolumeImageLayout(img) == before)
        #expect(!before.hasJournal)
    }

    @Test("Skips a path that is not a regular file (never wipes a directory)")
    func skipsNonRegularFile() {
        // Must not throw or touch anything when handed a directory.
        VolumeImageCleaner.removeLostFound(imagePath: tempDir.path, logger: logger)
        #expect(FileManager.default.fileExists(atPath: tempDir.path))
    }

    @Test("Skips a missing path")
    func skipsMissingPath() {
        VolumeImageCleaner.removeLostFound(imagePath: tempDir.appendingPathComponent("nope.img").path, logger: logger)
    }

    @Test("Skips a regular file that is not an EXT4 image (never reformats it)")
    func skipsNonExt4File() throws {
        let junk = tempDir.appendingPathComponent("junk.img")
        try Data(repeating: 0, count: 1024 * 1024).write(to: junk)  // 1 MB of zeros — not ext4
        VolumeImageCleaner.removeLostFound(imagePath: junk.path, logger: logger)
        // The file must be left untouched — not reformatted into a valid ext4 fs.
        #expect((try? EXT4Editor(devicePath: FilePath(junk.path))) == nil)
    }

    @Test("Is idempotent — safe to call on a volume already without /lost+found")
    func idempotentOnCleanVolume() throws {
        let img = try freshExt4Image()
        VolumeImageCleaner.removeLostFound(imagePath: img.path, logger: logger)
        // Second call must not wipe the volume — /lost+found is already gone.
        VolumeImageCleaner.removeLostFound(imagePath: img.path, logger: logger)
        let editor = try EXT4Editor(devicePath: FilePath(img.path))
        #expect(editor.exists(path: "/") == true)
        #expect(editor.exists(path: "/lost+found") == false)
    }

    @Test("User files written after the initial clean are preserved on subsequent calls")
    func userFilesPreservedOnSubsequentCalls() throws {
        // Safety guarantee: once /lost+found is gone the cleaner is a no-op,
        // so data written after the first clean (e.g. by initdb) is never wiped.
        let img = try freshExt4Image()
        VolumeImageCleaner.removeLostFound(imagePath: img.path, logger: logger)

        let editor = try EXT4Editor(devicePath: FilePath(img.path))
        try editor.createDirectory(path: "/userdata", uid: 0, gid: 0)
        try editor.sync()

        VolumeImageCleaner.removeLostFound(imagePath: img.path, logger: logger)  // must be no-op

        let verifier = try EXT4Editor(devicePath: FilePath(img.path))
        #expect(verifier.exists(path: "/userdata") == true)
        #expect(verifier.exists(path: "/lost+found") == false)
    }

    @Test("Never reformats a volume holding data, even when /lost+found exists")
    func keepsDataWhenLostFoundReappears() throws {
        // e2fsck recreates /lost+found on a repaired volume, and users can create it.
        // The next container create must not erase the volume to remove it.
        let img = try freshExt4Image()
        let editor = try EXT4Editor(devicePath: FilePath(img.path))
        try editor.createDirectory(path: "/18", uid: 0, gid: 0)
        try editor.addFile(path: "/18/PG_VERSION", data: Data("18\n".utf8))
        try editor.sync()

        VolumeImageCleaner.removeLostFound(imagePath: img.path, logger: logger)

        let verifier = try EXT4Editor(devicePath: FilePath(img.path))
        #expect(verifier.exists(path: "/18/PG_VERSION") == true)
        #expect(verifier.exists(path: "/lost+found") == true)
    }

    @Test("Never reformats a volume whose /lost+found holds recovered files")
    func keepsRecoveredFiles() throws {
        let img = try freshExt4Image()
        let editor = try EXT4Editor(devicePath: FilePath(img.path))
        try editor.addFile(path: "/lost+found/#12", data: Data("recovered".utf8))
        try editor.sync()

        VolumeImageCleaner.removeLostFound(imagePath: img.path, logger: logger)

        let verifier = try EXT4Editor(devicePath: FilePath(img.path))
        #expect(verifier.exists(path: "/lost+found/#12") == true)
    }

    @Test("isPostgresDataVolume detects PGDATA regardless of its value")
    func isPostgresDataVolume() {
        // Any PGDATA value (postgres:16 path, postgres:18 path, custom) signals Postgres.
        #expect(VolumeImageCleaner.isPostgresDataVolume(mergedEnv: ["PGDATA=/var/lib/postgresql/data", "PATH=/usr/bin"]) == true)
        #expect(VolumeImageCleaner.isPostgresDataVolume(mergedEnv: ["PGDATA=/var/lib/postgresql/18/docker"]) == true)
        #expect(VolumeImageCleaner.isPostgresDataVolume(mergedEnv: ["PGDATA=/custom/path"]) == true)
        // No PGDATA → not a Postgres container (MySQL, MongoDB, alpine, …)
        #expect(VolumeImageCleaner.isPostgresDataVolume(mergedEnv: ["PATH=/usr/bin", "MYSQL_ROOT_PASSWORD=x"]) == false)
        #expect(VolumeImageCleaner.isPostgresDataVolume(mergedEnv: []) == false)
    }

    @Test("Opt-out via env var and per-volume label")
    func optOut() {
        #expect(VolumeImageCleaner.isEnabled(labels: [:], environment: ["SOCKTAINER_CLEAN_VOLUMES": "false"]) == false)
        #expect(VolumeImageCleaner.isEnabled(labels: [:], environment: ["SOCKTAINER_CLEAN_VOLUMES": "FALSE"]) == false)
        #expect(VolumeImageCleaner.isEnabled(labels: ["socktainer.clean-volumes": "false"], environment: [:]) == false)
        #expect(VolumeImageCleaner.isEnabled(labels: [:], environment: [:]) == true)
        #expect(VolumeImageCleaner.isEnabled(labels: ["socktainer.clean-volumes": "true"], environment: [:]) == true)
    }
}

/// What a rebuild of a volume image has to leave as it was, read straight from the superblock.
struct VolumeImageLayout: Equatable {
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
