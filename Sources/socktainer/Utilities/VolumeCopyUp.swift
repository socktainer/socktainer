import ContainerizationArchive
import ContainerizationEXT4
import Foundation
import Logging
import SystemPackage

/// Docker's copy-up: a named volume mounted over a path that exists in the image
/// starts out holding that path's contents, ownership and permissions, so an
/// image shipping a data directory owned by a non-root user can write to it.
///
/// A freshly formatted EXT4 volume is empty, root-owned and carries `/lost+found`
/// instead, which is why an image like Postgres cannot initialise its own data
/// directory on a new volume.
enum VolumeCopyUp {
    typealias FileContents = (EXT4.EXT4Reader, FilePath, UInt64) -> any ReadableStream

    static let fileCopyBufferSize = 1 << 20

    static let rootfsReaders = FileReaderCache<EXT4.EXT4Reader>(capacity: 4, idleTimeout: .seconds(300)) { path in
        try EXT4.EXT4Reader(blockDevice: FilePath(path))
    }

    static func ext4FileContents(_ reader: EXT4.EXT4Reader, _ path: FilePath, _ size: UInt64) -> any ReadableStream {
        EXT4FileStream(reader: reader, path: path, size: size)
    }

    static let copyUpQueueLabel = "socktainer.volume-copyup"

    static let maxConcurrentCopyUps = max(2, ProcessInfo.processInfo.activeProcessorCount)

    static let copyUpQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.underlyingQueue = DispatchQueue(label: copyUpQueueLabel, attributes: .concurrent)
        queue.maxConcurrentOperationCount = maxConcurrentCopyUps
        return queue
    }()

    static func run<Result: Sendable>(
        on queue: OperationQueue = copyUpQueue, _ work: @escaping @Sendable () -> Result
    ) async -> Result {
        await withCheckedContinuation { continuation in
            queue.addOperation { continuation.resume(returning: work()) }
        }
    }

    /// True when the volume holds nothing but what a freshly formatted EXT4 image
    /// always carries. Copy-up applies to empty volumes only: Docker leaves a
    /// volume that already has contents alone. Files `e2fsck` recovered into
    /// `/lost+found` are contents too.
    static func isEmpty(volumeImagePath: String) -> Bool {
        guard let reader = try? EXT4.EXT4Reader(blockDevice: FilePath(volumeImagePath)),
            let entries = try? reader.listDirectory(FilePath("/"))
        else {
            return false
        }
        return entries.isEmpty || isFreshlyFormatted(reader, entries: entries)
    }

    /// True when the volume holds only the empty `/lost+found` it was created with.
    static func isFreshlyFormatted(volumeImagePath: String) -> Bool {
        guard let reader = try? EXT4.EXT4Reader(blockDevice: FilePath(volumeImagePath)),
            let entries = try? reader.listDirectory(FilePath("/"))
        else {
            return false
        }
        return isFreshlyFormatted(reader, entries: entries)
    }

    private static func isFreshlyFormatted(_ reader: EXT4.EXT4Reader, entries: [String]) -> Bool {
        entries == ["lost+found"] && (try? reader.listDirectory(FilePath("/lost+found")))?.isEmpty == true
    }

    /// Where the image's filesystem lives for a container that has been created
    /// but never started. Apple Container writes the reference at create time;
    /// until the container runs there is no per-container rootfs to read.
    static func imageFilesystem(containerId: String, appSupportPath: URL) -> URL? {
        struct RuntimeConfiguration: Decodable {
            struct Filesystem: Decodable { let source: String }
            let containerRootFilesystem: Filesystem
        }
        let configURL =
            appSupportPath
            .appendingPathComponent("containers")
            .appendingPathComponent(containerId)
            .appendingPathComponent("runtime-configuration.json")
        guard let data = try? Data(contentsOf: configURL),
            let config = try? JSONDecoder().decode(RuntimeConfiguration.self, from: data),
            !config.containerRootFilesystem.source.isEmpty
        else {
            return nil
        }
        let source = URL(fileURLWithPath: config.containerRootFilesystem.source)
        return FileManager.default.fileExists(atPath: source.path) ? source : nil
    }

    /// Rebuilds an empty volume image so its root carries what the image holds at
    /// `sourcePath`. Runs even when the image has nothing there, because the
    /// rebuild is also what drops `/lost+found` — a Docker volume never has one,
    /// and Postgres refuses a data directory that does.
    static func populate(
        volumeImagePath: String,
        fromRootfs rootfsPath: String,
        sourcePath: String,
        logger: Logger,
        readers: FileReaderCache<EXT4.EXT4Reader> = rootfsReaders,
        fileContents: FileContents = ext4FileContents
    ) throws {
        let emptyVolume = try FileIdentity(path: volumeImagePath)
        guard isEmpty(volumeImagePath: volumeImagePath) else { return }
        try readers.withReader(at: rootfsPath) { reader in
            let changedWhileWaiting = try FileIdentity(path: volumeImagePath) != emptyVolume
            guard !changedWhileWaiting else {
                logger.info("[volume-copyup] \(volumeImagePath) was set up by another container; left as it is")
                return
            }
            try populate(
                volumeImagePath: volumeImagePath, from: reader, sourcePath: sourcePath,
                fileContents: fileContents, logger: logger)
        }
    }

    /// Rebuilds a new volume from its own empty root, which keeps the root's ownership.
    static func dropLostAndFound(volumeImagePath: String, logger: Logger) throws {
        try populate(
            volumeImagePath: volumeImagePath, from: EXT4.EXT4Reader(blockDevice: FilePath(volumeImagePath)),
            sourcePath: "/", fileContents: ext4FileContents, logger: logger)
    }

    private static func populate(
        volumeImagePath: String,
        from reader: EXT4.EXT4Reader,
        sourcePath: String,
        fileContents: FileContents,
        logger: Logger
    ) throws {
        let volume = try EXT4.EXT4Reader(blockDevice: FilePath(volumeImagePath))
        // It only looks empty: after a crash, its files may exist in the journal alone.
        guard !volume.needsJournalRecovery else {
            logger.warning("[volume-copyup] \(volumeImagePath) left as it is, without the image's files: its journal needs recovery, which the next mount does")
            return
        }
        let source = FilePath(sourcePath.hasPrefix("/") ? sourcePath : "/\(sourcePath)")

        var rootInode: EXT4.Inode?
        if reader.exists(source, followSymlinks: true) {
            let (_, inode) = try reader.stat(source)
            if inode.isDirectory { rootInode = inode }
        }

        let attributes = try FileManager.default.attributesOfItem(atPath: volumeImagePath)
        let currentSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let journal = volume.journalConfig
        let journalSize = min(journal?.size ?? 0, currentSize)
        let destination = URL(fileURLWithPath: volumeImagePath)
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent("copyup-\(UUID().uuidString).img")

        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: staging) } }

        let formatter = try EXT4.Formatter(
            FilePath(staging.path),
            blockSize: 4096,
            minDiskSize: max(currentSize - journalSize, 4 * 1024 * 1024),
            journal: journal
        )
        if let rootInode {
            let fileBuffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: fileCopyBufferSize)
            defer { fileBuffer.deallocate() }
            // The mount root carries ownership of its own: a directory the image
            // hands to a non-root user is unusable if only its children are copied.
            try formatter.create(
                path: FilePath("/"),
                mode: rootInode.mode,
                ts: timestamps(of: rootInode),
                uid: rootInode.fullUid,
                gid: rootInode.fullGid
            )
            var linkedInodes: [EXT4.InodeNumber: FilePath] = [:]
            try copyChildren(
                of: source, from: reader, into: formatter,
                at: FilePath("/"), linked: &linkedInodes,
                fileContents: fileContents, fileBuffer: fileBuffer, logger: logger)
        }
        try formatter.unlink(path: FilePath("/lost+found"))
        try formatter.close()

        _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
        completed = true
    }

    private static func copyChildren(
        of source: FilePath,
        from reader: EXT4.EXT4Reader,
        into formatter: EXT4.Formatter,
        at target: FilePath,
        linked: inout [EXT4.InodeNumber: FilePath],
        fileContents: FileContents,
        fileBuffer: UnsafeMutableBufferPointer<UInt8>,
        logger: Logger
    ) throws {
        for name in try reader.listDirectory(source) where name != "." && name != ".." {
            let child = source.join(name)
            let childTarget = target.join(name)
            let (inodeNumber, inode) = try reader.stat(child, followSymlinks: false)

            // A second name for an inode already written is a hard link, not a copy.
            if !inode.isDirectory, inode.linksCount > 1, let first = linked[inodeNumber] {
                try formatter.link(link: childTarget, target: first)
                continue
            }

            if inode.isDirectory {
                try formatter.create(
                    path: childTarget, mode: inode.mode, ts: timestamps(of: inode),
                    uid: inode.fullUid, gid: inode.fullGid)
                try copyChildren(
                    of: child, from: reader, into: formatter,
                    at: childTarget, linked: &linked,
                    fileContents: fileContents, fileBuffer: fileBuffer, logger: logger)
            } else if inode.isSymlink {
                guard let link = symlinkTarget(of: inode, at: child, from: reader) else {
                    logger.warning("[volume-copyup] unreadable symlink skipped: \(child)")
                    continue
                }
                try formatter.create(
                    path: childTarget, link: FilePath(link), mode: inode.mode,
                    ts: timestamps(of: inode), uid: inode.fullUid, gid: inode.fullGid)
            } else if inode.isRegularFile {
                let contents = fileContents(reader, child, UInt64(inode.size))
                try formatter.create(
                    path: childTarget, mode: inode.mode, ts: timestamps(of: inode),
                    buf: contents, uid: inode.fullUid, gid: inode.fullGid, fileBuffer: fileBuffer)
            } else {
                // Device nodes, FIFOs and sockets carry a device number the
                // formatter has no way to set, so they are reported rather than
                // written as something they are not.
                logger.warning("[volume-copyup] unsupported file type not copied: \(child)")
                continue
            }
            if inode.linksCount > 1 { linked[inodeNumber] = childTarget }
        }
    }

    /// A short target is stored in the inode's block array rather than in a data
    /// block, and only the longer form can be read back as file contents.
    private static func symlinkTarget(
        of inode: EXT4.Inode, at path: FilePath, from reader: EXT4.EXT4Reader
    ) -> String? {
        if inode.size < 60 {
            var block = inode.block
            let bytes = withUnsafeBytes(of: &block) { Array($0.prefix(Int(inode.size))) }
            return String(bytes: bytes, encoding: .utf8)
        }
        guard let data = try? reader.readFile(at: path, followSymlinks: false) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func timestamps(of inode: EXT4.Inode) -> FileTimestamps {
        // ext4 keeps creation time in crtime; ctime is the inode's own change
        // time and would be the wrong answer here. An image that never recorded
        // one leaves it at zero, where the formatter's default is better.
        FileTimestamps(
            access: Date(timeIntervalSince1970: TimeInterval(inode.atime)),
            modification: Date(timeIntervalSince1970: TimeInterval(inode.mtime)),
            creation: inode.crtime == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(inode.crtime))
        )
    }
}

/// Streams a file out of an EXT4 image so a copy never holds the whole file in
/// memory — an image's data directory can carry files of any size.
private final class EXT4FileStream: ReadableStream {
    private let reader: EXT4.EXT4Reader
    private let path: FilePath
    private let size: UInt64
    private var offset: UInt64 = 0

    init(reader: EXT4.EXT4Reader, path: FilePath, size: UInt64) {
        self.reader = reader
        self.path = path
        self.size = size
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int {
        guard offset < size, maxLength > 0 else { return 0 }
        let want = min(UInt64(maxLength), size - offset)
        let raw = UnsafeMutableRawBufferPointer(start: buffer, count: Int(want))
        do {
            let read = try reader.readFile(at: path, into: raw, offset: offset, followSymlinks: false)
            offset += UInt64(read)
            return read
        } catch {
            return -1
        }
    }
}
