import ContainerAPIClient
import ContainerResource
import ContainerizationArchive
import ContainerizationEXT4
import Foundation
import SystemPackage
import Vapor

/// Extension to add convenience computed properties for EXT4.Inode
extension EXT4.Inode {
    /// Full 64-bit file size
    var size: Int64 {
        Int64(sizeLow) | (Int64(sizeHigh) << 32)
    }

    /// Full 32-bit user ID
    var fullUid: UInt32 {
        UInt32(uid) | (UInt32(uidHigh) << 16)
    }

    /// Full 32-bit group ID
    var fullGid: UInt32 {
        UInt32(gid) | (UInt32(gidHigh) << 16)
    }

    /// Check if this is a directory
    var isDirectory: Bool {
        (mode & 0xF000) == 0x4000
    }

    /// Check if this is a regular file
    var isRegularFile: Bool {
        (mode & 0xF000) == 0x8000
    }

    /// Check if this is a symbolic link
    var isSymlink: Bool {
        (mode & 0xF000) == 0xA000
    }

    /// Permission bits only (without file type)
    var permissions: UInt16 {
        mode & 0x0FFF
    }
}

/// Errors specific to archive operations
enum ClientArchiveError: Error, LocalizedError {
    case containerNotFound(id: String)
    case pathNotFound(path: String)
    case rootfsNotFound(id: String)
    case invalidPath(path: String)
    case notADirectory(path: String)
    /// The uploaded archive is corrupt or truncated: the client's fault.
    case invalidArchive(reason: String)
    case operationFailed(message: String)

    var errorDescription: String? {
        switch self {
        case .containerNotFound(let id):
            return "Container not found: \(id)"
        case .pathNotFound(let path):
            return "Path not found in container: \(path)"
        case .rootfsNotFound(let id):
            return "Rootfs not found for container: \(id)"
        case .invalidPath(let path):
            return "Invalid path: \(path)"
        case .notADirectory(let path):
            return "Extraction point is not a directory: \(path)"
        case .invalidArchive(let reason):
            return "Invalid archive: \(reason)"
        case .operationFailed(let message):
            return "Archive operation failed: \(message)"
        }
    }
}

extension ClientArchiveError {
    static func startedDuringCopy(containerId: String) -> ClientArchiveError {
        .operationFailed(message: "container \(containerId) started while the copy was prepared")
    }

    /// The HTTP error for a failed `exportRootfs` (export and commit).
    func exportAbort(action: String, container: String) -> Abort {
        switch self {
        case .rootfsNotFound: Abort(.notFound, reason: localizedDescription)
        default: Abort(.internalServerError, reason: "Error \(action) container \(container): \(localizedDescription)")
        }
    }
}

/// POSIX `st_mode` in Go's `os.FileMode` encoding, which is what the Docker API
/// carries: permission bits are shared, but Go keeps the file type in the high
/// bits rather than in `S_IFMT`.
func goFileMode(posixMode: UInt32) -> UInt32 {
    var mode = posixMode & 0o777
    switch posixMode & 0o170000 {
    case 0o040000: mode |= 1 << 31  // ModeDir
    case 0o120000: mode |= 1 << 27  // ModeSymlink
    case 0o020000: mode |= (1 << 26) | (1 << 21)  // ModeDevice | ModeCharDevice
    case 0o060000: mode |= 1 << 26  // ModeDevice
    case 0o010000: mode |= 1 << 25  // ModeNamedPipe
    case 0o140000: mode |= 1 << 24  // ModeSocket
    default: break  // regular files carry no type bit
    }
    if posixMode & 0o4000 != 0 { mode |= 1 << 23 }  // ModeSetuid
    if posixMode & 0o2000 != 0 { mode |= 1 << 22 }  // ModeSetgid
    if posixMode & 0o1000 != 0 { mode |= 1 << 20 }  // ModeSticky
    return mode
}

/// Go's RFC3339Nano in the daemon's own timezone, as Docker reports it. An ext4
/// inode holds whole seconds and Go omits a zero fraction, so only the offset
/// differs from RFC3339.
func dockerPathStatTimestamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone.current
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
    return formatter.string(from: date)
}

/// Subset of Apple Container's `runtime-configuration.json` (written at
/// container create time) containing the rootfs source reference.
private struct RuntimeConfiguration: Decodable {
    struct Filesystem: Decodable {
        let source: String
    }

    let containerRootFilesystem: Filesystem
}

/// File stat information for the X-Docker-Container-Path-Stat header
struct PathStat: Codable {
    let name: String
    let size: Int64
    let mode: UInt32
    let mtime: String
    let linkTarget: String

    enum CodingKeys: String, CodingKey {
        case name
        case size
        case mode
        case mtime
        case linkTarget
    }
}

/// Protocol for archive operations on containers
protocol ClientArchiveProtocol: Sendable {
    /// Get the path to a container's rootfs
    func getRootfsPath(containerId: String) -> URL

    /// Read a file or directory from a container's filesystem and return as tar data
    func getArchive(container: ContainerSnapshot, path: String) async throws -> (tarData: Data, stat: PathStat)

    /// Stat a path without reading it, for callers that only need the header
    func statPath(container: ContainerSnapshot, path: String) async throws -> PathStat

    /// Extract a tar archive into a container's filesystem at the specified path
    func putArchive(container: ContainerSnapshot, path: String, tarPath: URL, noOverwriteDirNonDir: Bool) async throws

    /// Export the container's entire root filesystem as an uncompressed tar
    /// (docker export), with the files copied in before its first start. The caller
    /// owns the returned file and deletes it when done. A running guest's page cache
    /// is flushed first.
    func exportRootfs(container: ContainerSnapshot) async throws -> URL
}

/// Service for performing archive operations on container filesystems
struct ClientArchiveService: ClientArchiveProtocol {
    /// Base configuration for the short-lived helper processes (sync, shell writes,
    /// preparation, guest commands). It inherits the container's init process, minus
    /// its rlimits: those are the user's limits for the workload (for example a low
    /// `RLIMIT_NOFILE` or `RLIMIT_NPROC`) and can make a helper fail to start or run.
    /// The container's own configuration keeps them.
    static func helperProcessConfiguration(from container: ContainerSnapshot) -> ProcessConfiguration {
        var processConfig = container.configuration.initProcess
        processConfig.rlimits = []
        return processConfig
    }

    private let appSupportPath: URL
    private let flushTimeout: Duration
    private let flushDeadline: @Sendable (Duration) async throws -> Void
    private let flushGuest: @Sendable (ContainerSnapshot) async throws -> Void
    private let flushBreaker: GuestFlushBreaker
    private let stagedFiles: @Sendable (String) async throws -> [PreStartInjectionStore.StagedFile]
    private let preStartInjections: PreStartInjectionStore
    private let adoptOwnedRootfs: @Sendable (ContainerSnapshot, String, Filesystem) async throws -> Void
    private let currentContainer: @Sendable (String) async throws -> ContainerSnapshot
    private let rootfsWrites = RootfsWriteAdmission()

    private static let log = Logger(label: "socktainer.archive")

    /// How long a read waits for the guest flush before it reads whatever is on disk.
    static let defaultFlushTimeout: Duration = .seconds(5)

    /// - Parameters:
    ///   - flushTimeout: upper bound on each flush; past it the read proceeds anyway.
    ///   - flushDeadline: waits out `flushTimeout` for one flush; the flush times out
    ///     when it returns. Defaults to `Task.sleep`; injectable so tests decide when a
    ///     flush times out instead of racing a wall-clock cap.
    ///   - flushGuest: writes a running guest's page cache back to its `rootfs.ext4`
    ///     before the image is read from the host. Defaults to running `sync` in the
    ///     guest; injectable so tests need no VM.
    ///   - flushBreaker: containers whose flush timed out and has not returned (see
    ///     `GuestFlushBreaker` for when that expires). A reference type, so copies of
    ///     this service share it; the server creates one service for its lifetime
    ///     (`configure.swift`), and each new service (each test) starts with an empty
    ///     breaker.
    ///   - stagedFiles: files copied into a container before its first start, by container id.
    ///   - preStartInjections: holds the files copied into a container before its first start.
    ///   - adoptOwnedRootfs: recreates a never-started container, still the one with the given
    ///     Docker ID, on the rootfs a directory upload was written into. Injectable so tests
    ///     need no apiserver.
    ///   - currentContainer: the container holding a native id right now.
    init(
        appSupportPath: URL,
        flushTimeout: Duration = ClientArchiveService.defaultFlushTimeout,
        flushDeadline: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        flushGuest: @escaping @Sendable (ContainerSnapshot) async throws -> Void = ClientArchiveService.syncGuest,
        flushBreaker: GuestFlushBreaker = GuestFlushBreaker(),
        stagedFiles: @escaping @Sendable (String) async throws -> [PreStartInjectionStore.StagedFile] = {
            try await PreStartInjectionStore.shared.pending(containerId: $0)
        },
        preStartInjections: PreStartInjectionStore = .shared,
        adoptOwnedRootfs: @escaping @Sendable (ContainerSnapshot, String, Filesystem) async throws -> Void = ClientContainerService.adoptOwnedRootfs,
        currentContainer: @escaping @Sendable (String) async throws -> ContainerSnapshot = ClientContainerService.currentContainer
    ) {
        self.appSupportPath = appSupportPath
        self.flushTimeout = flushTimeout
        self.flushDeadline = flushDeadline
        self.flushGuest = flushGuest
        self.flushBreaker = flushBreaker
        self.stagedFiles = stagedFiles
        self.preStartInjections = preStartInjections
        self.adoptOwnedRootfs = adoptOwnedRootfs
        self.currentContainer = currentContainer
    }

    func getRootfsPath(containerId: String) -> URL {
        ContainerRootfs(appSupport: appSupportPath).writablePath(containerId: containerId)
    }

    /// Resolve the ext4 file backing a container's rootfs.
    ///
    /// Apple Container provisions `containers/{id}/rootfs.ext4` only at first
    /// start, so a created-but-never-started container has no rootfs file
    /// (its `containers/{id}` directory holds runtime config only). Until the
    /// container boots, its filesystem is the image's shared snapshot
    /// referenced by `runtime-configuration.json` — read-only by construction
    /// (every container of an image points at the same file), so reads can
    /// safely serve from it.
    ///
    /// A container that has ever booted always has a private rootfs.ext4
    /// (provisioned at start, persists after stop), so absence of the file
    /// means "never started" — unless the rootfs was removed out-of-band, in
    /// which case falling back to the image snapshot would silently serve
    /// stale image content. `startedDate` is the runtime's ground truth for
    /// "has booted" and gates the fallback.
    private func resolveRootfsPath(container: ContainerSnapshot) throws -> URL {
        let rootfsPath = getRootfsPath(containerId: container.id)
        guard !FileManager.default.fileExists(atPath: rootfsPath.path) else {
            return rootfsPath
        }

        guard container.startedDate == nil else {
            throw ClientArchiveError.rootfsNotFound(id: container.id)
        }

        let configURL =
            appSupportPath
            .appendingPathComponent("containers")
            .appendingPathComponent(container.id)
            .appendingPathComponent("runtime-configuration.json")
        guard
            let data = try? Data(contentsOf: configURL),
            let config = try? JSONDecoder().decode(RuntimeConfiguration.self, from: data),
            !config.containerRootFilesystem.source.isEmpty
        else {
            throw ClientArchiveError.rootfsNotFound(id: container.id)
        }

        let snapshotURL = URL(fileURLWithPath: config.containerRootFilesystem.source)
        guard FileManager.default.fileExists(atPath: snapshotURL.path) else {
            throw ClientArchiveError.rootfsNotFound(id: container.id)
        }
        return snapshotURL
    }

    /// Make recent guest writes visible to a host-side read of `rootfs.ext4`.
    ///
    /// The reads below parse the ext4 image from the host while the guest VM owns
    /// it. A file the guest wrote recently sits in the guest page cache until it is
    /// written back, so reading it straight away reports "not found" (for example a
    /// step's `$GITHUB_OUTPUT` file read back by `docker cp`). Only a running
    /// container has a live guest; stopped and never-started ones are read as-is.
    ///
    /// Best effort: a failed or stalled flush is logged and the read goes ahead with
    /// whatever is already on disk, which is what happened before the flush existed.
    ///
    /// A flush that times out is abandoned, not killed (see `boundedFlush`). To keep a
    /// client polling a wedged guest from piling up abandoned work, the timeout trips
    /// the container in `flushBreaker`: reads skip the flush and read as-is (the same
    /// outcome as a timeout) until that flush returns or the trip expires, after which
    /// one probe flush is tried. Reads that arrive concurrently before the first
    /// timeout each start their own flush; the breaker bounds sequential and polling
    /// clients.
    private func flushIfRunning(_ container: ContainerSnapshot) async {
        guard container.status == .running else { return }
        let breaker = flushBreaker
        guard let attempt = breaker.begin(containerId: container.id) else {
            Self.log.debug(
                "Skipping guest sync before archive read for \(container.id): an earlier sync timed out; reading rootfs as-is until it returns or the trip expires"
            )
            return
        }
        if attempt.isProbe {
            Self.log.debug("Probing guest sync before archive read for \(container.id) after an earlier timeout")
        }
        let flushGuest = flushGuest
        let outcome = await Self.boundedFlush(timeout: flushTimeout, sleep: flushDeadline) {
            // Runs inside the work `runBounded` waits on, so it also runs when this
            // flush returns long after the read gave up on it.
            defer { breaker.finish(attempt) }
            try await flushGuest(container)
        }
        switch outcome {
        case .flushed:
            break
        case .failed(let error):
            Self.log.debug("Guest sync before archive read failed for \(container.id): \(error)")
        case .timedOut:
            breaker.abandon(attempt)
            Self.log.warning(
                "Guest sync before archive read did not finish within \(flushTimeout) for \(container.id); reading rootfs as-is and skipping guest syncs for this container until it returns or the trip expires"
            )
        }
    }

    enum FlushOutcome: Sendable {
        case flushed
        case failed(any Error)
        case timedOut
    }

    /// Runs `flush`, returning once it finishes or `timeout` passes, whichever is first.
    ///
    /// The guest flush is an exec over XPC (`createProcess`, `start`, `wait`), and none
    /// of those awaits react to task cancellation, so a task-group race would still wait
    /// for a stuck exec after the deadline. `StartupHousekeeping.runBounded` runs the work
    /// in an unstructured task and resumes on whichever finishes first; a flush still
    /// running at the deadline is abandoned, not killed. `sleep` is the deadline's wait
    /// (see `runBounded`).
    static func boundedFlush(
        timeout: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        _ flush: @escaping @Sendable () async throws -> Void
    ) async -> FlushOutcome {
        final class ErrorBox: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: (any Error)?
            var error: (any Error)? {
                get { lock.withLock { stored } }
                set { lock.withLock { stored = newValue } }
            }
        }
        let box = ErrorBox()
        let finished = await StartupHousekeeping.runBounded(timeout: timeout, sleep: sleep) {
            do {
                try await flush()
            } catch {
                box.error = error
            }
        }
        guard finished else { return .timedOut }
        if let error = box.error { return .failed(error) }
        return .flushed
    }

    struct GuestSyncExitError: Error, CustomStringConvertible {
        let status: Int32
        var description: String { "/bin/sync exited with status \(status)" }
    }

    /// Run `/bin/sync` as root in the guest, from `/` (the image's working directory
    /// may not exist). Throws if the exec cannot be created or started (for example
    /// an image without `/bin/sync`) or exits non-zero.
    static func syncGuest(container: ContainerSnapshot) async throws {
        var processConfig = Self.helperProcessConfiguration(from: container)
        processConfig.executable = "/bin/sync"
        processConfig.arguments = []
        processConfig.workingDirectory = "/"
        processConfig.terminal = false
        processConfig.user = .id(uid: 0, gid: 0)

        let process = try await ContainerClient().createProcess(
            containerId: container.id,
            processId: UUID().uuidString.lowercased(),
            configuration: processConfig,
            stdio: [nil, nil, nil]
        )
        try await process.start()
        let status = try await process.wait()
        guard status == 0 else { throw GuestSyncExitError(status: status) }
    }

    /// Read a file or directory from a container's filesystem and return as tar data
    /// This implementation reads only the requested path directly, avoiding full filesystem export.
    /// Stat a single path, reading the inode and nothing else.
    ///
    /// `getArchive` builds a tar of everything under the path before its caller
    /// discards it. For `/` that is the whole filesystem, which is why a HEAD
    /// against a large image took as long as reading it.
    func statPath(container: ContainerSnapshot, path: String) async throws -> PathStat {
        await flushIfRunning(container)
        let rootfsPath = try resolveRootfsPath(container: container)
        guard FileManager.default.fileExists(atPath: rootfsPath.path) else {
            throw ClientArchiveError.rootfsNotFound(id: container.id)
        }

        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(rootfsPath.path))
        let existsInRootfs = reader.exists(FilePath(normalizedPath))
        // The rootfs reader cannot see volume and bind mounts; a running
        // container answers through an exec in its own mount namespace.
        if readsThroughGuest(
            path: normalizedPath,
            isRunning: container.status == .running,
            mountDestinations: container.configuration.mounts.map(\.destination),
            existsInRootfs: existsInRootfs)
        {
            return try await statPathViaGuestShell(container: container, path: normalizedPath)
        }
        guard existsInRootfs else {
            throw ClientArchiveError.pathNotFound(path: normalizedPath)
        }

        let (_, inode) = try reader.stat(FilePath(normalizedPath))
        return PathStat(
            name: (normalizedPath as NSString).lastPathComponent,
            size: inode.size,
            mode: goFileMode(posixMode: UInt32(inode.mode)),
            mtime: dockerPathStatTimestamp(Date(timeIntervalSince1970: TimeInterval(inode.mtime))),
            linkTarget: (inode.isSymlink ? readSymlinkTarget(reader: reader, path: normalizedPath) : nil) ?? ""
        )
    }

    /// Serve GET /containers/{id}/archive: a tar of `path` and its stat. The
    /// path is read from the rootfs image, or through a guest exec when the
    /// container is running and the path is under a mount or missing from the
    /// rootfs (`readsThroughGuest`).
    func getArchive(container: ContainerSnapshot, path: String) async throws -> (tarData: Data, stat: PathStat) {
        await flushIfRunning(container)
        let rootfsPath = try resolveRootfsPath(container: container)

        guard FileManager.default.fileExists(atPath: rootfsPath.path) else {
            throw ClientArchiveError.rootfsNotFound(id: container.id)
        }

        // Normalize the path
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"

        // Open the ext4 filesystem
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(rootfsPath.path))

        // Check if path exists and get stat. Like moby's lstat-based path
        // resolution, a final-component symlink is reported as the symlink
        // itself (linkTarget + symlink tar entry, dangling included), while
        // intermediate symlink components are followed.
        let existsInRootfs =
            reader.exists(FilePath(normalizedPath)) || reader.exists(FilePath(normalizedPath), followSymlinks: false)
        // Paths on volume and bind mounts are invisible to the rootfs reader;
        // a running container serves them through a guest exec.
        if readsThroughGuest(
            path: normalizedPath,
            isRunning: container.status == .running,
            mountDestinations: container.configuration.mounts.map(\.destination),
            existsInRootfs: existsInRootfs)
        {
            return try await getArchiveViaGuestShell(container: container, path: normalizedPath)
        }
        guard existsInRootfs else {
            throw ClientArchiveError.pathNotFound(path: normalizedPath)
        }

        let (_, inode) =
            try (try? reader.stat(FilePath(normalizedPath), followSymlinks: false))
            ?? reader.stat(FilePath(normalizedPath))

        // Create PathStat for the response header
        let pathStat = PathStat(
            name: (normalizedPath as NSString).lastPathComponent,
            size: inode.size,
            mode: goFileMode(posixMode: UInt32(inode.mode)),
            mtime: dockerPathStatTimestamp(Date(timeIntervalSince1970: TimeInterval(inode.mtime))),
            linkTarget: (inode.isSymlink ? readSymlinkTarget(reader: reader, path: normalizedPath) : nil) ?? ""
        )

        // Create temporary directory for tar creation
        let tempDir = FileManager.default.temporaryDirectory
        let sessionId = UUID().uuidString
        let stagingDir = tempDir.appendingPathComponent("\(sessionId)-staging")
        let tarPath = tempDir.appendingPathComponent("\(sessionId).tar")

        defer {
            try? FileManager.default.removeItem(at: stagingDir)
            try? FileManager.default.removeItem(at: tarPath)
        }

        let baseName = (normalizedPath as NSString).lastPathComponent

        if inode.isDirectory {
            // Directories: stage the subtree, then archive it. Entries are
            // `./`-prefixed — accepted by docker cp.
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            // Extract the requested path to the staging directory
            try extractPathToDirectory(reader: reader, sourcePath: normalizedPath, destDir: stagingDir)

            // Create tar archive from the staging directory
            try ArchiveUtility.create(tarPath: tarPath, from: stagingDir)
        } else {
            // Single file or symlink: emit exactly one tar entry named after
            // the basename, matching moby's archivePath output (no `./`
            // directory entry). The directory-wrapped form breaks consumers
            // that take the first tar entry as the payload
            let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: tarPath)
            let entry = WriteEntry(writer)
            entry.path = baseName
            entry.fileType = inode.isRegularFile ? .regular : .symbolicLink
            entry.permissions = inode.permissions
            entry.owner = inode.fullUid
            entry.group = inode.fullGid
            entry.modificationDate = Date(timeIntervalSince1970: TimeInterval(inode.mtime))
            if inode.isSymlink {
                entry.symlinkTarget = readSymlinkTarget(reader: reader, path: normalizedPath)
            }
            let data = inode.isRegularFile ? try reader.readFile(at: FilePath(normalizedPath)) : nil
            if let data {
                entry.size = Int64(data.count)
                try writer.writeEntry(entry: entry, data: data)
            } else {
                try writer.writeEntry(entry: entry, data: nil as UnsafeRawBufferPointer?)
            }
            try writer.finishEncoding()
        }

        // Read the tar data
        let tarData = try Data(contentsOf: tarPath)

        return (tarData: tarData, stat: pathStat)
    }

    /// Reading rootfs.ext4 while the guest VM writes to it is a volatile
    /// snapshot — the same guarantee moby gives when exporting a running
    /// container's mounted layer. The export runs detached because it is
    /// synchronous I/O that can take minutes for large filesystems.
    func exportRootfs(container: ContainerSnapshot) async throws -> URL {
        let containerId = container.id
        // A never-started container has no rootfs.ext4 yet; it reads the image snapshot.
        let rootfsPath = try resolveRootfsPath(container: container)
        // Copies staged before first start stay mounts after it, outside the rootfs.
        // A copy at or under a mount the client asked for is left out, as moby leaves out volumes.
        // The merge checks again once the rootfs's symlinks are known.
        let staged: [PreStartInjectionStore.StagedFile]
        let clientMounts: [String]
        do {
            let all = try await stagedFiles(containerId)
            let mounts = container.configuration.mounts
            let visible = Set(
                ClientContainerService.exportedPreStartInjections(mounts, staged: all.map(\.mount)).map(\.destination))
            staged = all.filter { visible.contains($0.mount.destination) }
            clientMounts = ClientContainerService.clientMountDestinations(mounts, staged: all.map(\.mount))
        } catch {
            throw ClientArchiveError.operationFailed(message: "\(error)")
        }
        await flushIfRunning(container)
        let tarPath = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString).tar")
        let blockDevicePath = rootfsPath.path
        let archivePath = tarPath.path
        let rootfsTar = staged.isEmpty ? tarPath : tarPath.appendingPathExtension("rootfs")
        let rootfsTarPath = rootfsTar.path
        defer { if rootfsTar != tarPath { try? FileManager.default.removeItem(at: rootfsTar) } }
        do {
            try await Task.detached(priority: .utility) {
                let reader = try EXT4.EXT4Reader(blockDevice: FilePath(blockDevicePath))
                try reader.export(archive: FilePath(rootfsTarPath))
            }.value
        } catch {
            try? FileManager.default.removeItem(at: tarPath)
            throw ClientArchiveError.operationFailed(message: "failed to read rootfs of \(containerId): \(error)")
        }
        guard !staged.isEmpty else { return tarPath }
        do {
            try await Task.detached(priority: .utility) {
                try StagedCopyArchive.merge(
                    rootfsTar: rootfsTar, staged: staged, excluding: clientMounts, into: URL(fileURLWithPath: archivePath))
            }.value
        } catch {
            try? FileManager.default.removeItem(at: tarPath)
            throw ClientArchiveError.operationFailed(message: "failed to add files copied into \(containerId): \(error)")
        }
        return tarPath
    }

    /// Staging is instant whatever the image size, while a rootfs write repacks the whole
    /// ext4, so only what staging cannot carry (directories, symlinks) goes to the rootfs.
    /// A write beneath a mount point would also be hidden by the mount once the container
    /// boots; the staged per-file mounts land on top of it instead.
    private func shouldStageNeverStartedUpload(
        container: ContainerSnapshot, destinationPath: String, tarPath: URL
    ) throws -> Bool {
        guard container.startedDate == nil, !ContainerRootfs(appSupport: appSupportPath).hasBooted(containerId: container.id) else {
            return false
        }
        let entries = try parseArchiveEntries(tarPath: tarPath, destinationPath: destinationPath)
        let mountPoints = container.configuration.mounts.map(\.destination).filter { $0 != "/" }
        let landsUnderMount = entries.contains { entry in
            mountPoints.contains { entry.guestPath == $0 || entry.guestPath.hasPrefix($0 + "/") }
        }
        let carriesOnlyPlainFiles = entries.allSatisfy {
            if case .file = $0.kind { return true }
            return false
        }
        return landsUnderMount || carriesOnlyPlainFiles
    }

    /// Extract a tar archive into a container's filesystem at the specified path
    func putArchive(container: ContainerSnapshot, path: String, tarPath: URL, noOverwriteDirNonDir: Bool) async throws {
        // Normalize the destination path
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"

        // A running container's VM holds rootfs.ext4 open as its block device:
        // rewriting and swapping the file on the host is never seen by the guest
        // (and guest writes would diverge from the swapped file). Inject through
        // the live container instead.
        if container.status == .running {
            try await putArchiveViaCopyIn(
                container: container,
                destinationPath: normalizedPath,
                tarPath: tarPath,
                noOverwriteDirNonDir: noOverwriteDirNonDir
            )
            return
        }

        if try shouldStageNeverStartedUpload(container: container, destinationPath: normalizedPath, tarPath: tarPath) {
            try await stagePreStartInjection(container: container, destinationPath: normalizedPath, tarPath: tarPath)
            return
        }

        let hexId = DockerContainerID.hexId(for: container)
        try await rootfsWrites.withSlot(containerId: container.id) {
            try await whileStartIsHeldBack(containerId: container.id, hexId: hexId) {
                try await writeIntoRootfs(
                    container: container, hexId: hexId, destinationPath: normalizedPath, tarPath: tarPath,
                    noOverwriteDirNonDir: noOverwriteDirNonDir)
            }
        }
    }

    /// Replacing an image a guest has open would lose the upload, and the container may have
    /// started, or been replaced under the same name, since the client's request came in.
    private func whileStartIsHeldBack(containerId: String, hexId: String, _ write: () async throws -> Void) async throws {
        await PendingCopyUps.shared.waitUntilFinished(containerId: containerId)
        guard PendingCopyUps.shared.beginUnlessStarting(containerId: containerId) else {
            throw ClientArchiveError.startedDuringCopy(containerId: containerId)
        }
        defer { PendingCopyUps.shared.finish(containerId: containerId) }
        try ClientContainerService.requireStillStopped(try await currentContainer(containerId), hexId: hexId)
        try await write()
    }

    private func writeIntoRootfs(
        container: ContainerSnapshot, hexId: String, destinationPath: String, tarPath: URL, noOverwriteDirNonDir: Bool
    ) async throws {
        let rootfsPath = getRootfsPath(containerId: container.id)

        guard FileManager.default.fileExists(atPath: rootfsPath.path) else {
            if container.startedDate == nil {
                try await writeIntoNewOwnedRootfs(
                    container: container, hexId: hexId, destinationPath: destinationPath, tarPath: tarPath,
                    noOverwriteDirNonDir: noOverwriteDirNonDir)
                return
            }
            // Booted before and the rootfs is gone: a new one would quietly
            // resurrect the container carrying only these files.
            throw ClientArchiveError.rootfsNotFound(id: container.id)
        }

        try await writeArchive(
            intoRootfs: rootfsPath, destinationPath: destinationPath, tarPath: tarPath,
            noOverwriteDirNonDir: noOverwriteDirNonDir)
    }

    /// Apple Container builds a container's rootfs only at first boot, so a directory or
    /// symlink copied before then goes into a clone of the image the container now owns.
    private func writeIntoNewOwnedRootfs(
        container: ContainerSnapshot, hexId: String, destinationPath: String, tarPath: URL, noOverwriteDirNonDir: Bool
    ) async throws {
        let rootfs = ContainerRootfs(appSupport: appSupportPath)
        guard let imageSnapshot = rootfs.imageSnapshot(containerId: container.id) else {
            throw ClientArchiveError.rootfsNotFound(id: container.id)
        }
        try await rootfs.withProvisionedRootfs(
            hexId: hexId, cloning: imageSnapshot, readOnly: container.configuration.readOnly
        ) { owned in
            try await writeArchive(
                intoRootfs: URL(fileURLWithPath: owned.source), destinationPath: destinationPath, tarPath: tarPath,
                noOverwriteDirNonDir: noOverwriteDirNonDir)
            try await adoptOwnedRootfs(container, hexId, owned)
        }
    }

    private func writeArchive(
        intoRootfs rootfsPath: URL, destinationPath: String, tarPath: URL, noOverwriteDirNonDir: Bool
    ) async throws {
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(rootfsPath.path))
        try validateArchiveEntries(
            reader: reader,
            tarPath: tarPath,
            destinationPath: destinationPath,
            noOverwriteDirNonDir: noOverwriteDirNonDir
        )

        let archiveCarriesNothing = try parseArchiveEntries(tarPath: tarPath, destinationPath: destinationPath).isEmpty
        guard !archiveCarriesNothing else { return }

        try await putArchiveFallback(
            rootfsPath: rootfsPath,
            destinationPath: destinationPath,
            inputTarPath: tarPath
        )
    }

    /// Hold an archive uploaded before the container was ever started.
    ///
    /// Only regular files: a directory would need a whole-directory mount,
    /// which hides what the image put there, and a symlink has no mount that
    /// reproduces it. Both are refused while the copy can still be retried
    /// after start.
    private func stagePreStartInjection(
        container: ContainerSnapshot, destinationPath: String, tarPath: URL
    ) async throws {
        let plan = try parseArchiveEntries(tarPath: tarPath, destinationPath: destinationPath)
        for entry in plan {
            if case .symlink = entry.kind {
                throw ClientArchiveError.operationFailed(
                    message: "cannot copy a symlink into \(container.id) before it starts")
            }
            if case .directory = entry.kind {
                throw ClientArchiveError.operationFailed(
                    message: "cannot copy a directory into \(container.id) before it starts")
            }
        }

        // An empty tar carries nothing to stage, and `ArchiveReader.extractContents`
        // rejects an archive with no entries, so extracting it would turn a no-op
        // Docker answers with 200 into a 500. buildx's docker-container driver
        // sends exactly this when it has no buildkitd.toml to inject. Mirrors the
        // empty-plan return in the running-container path.
        guard !plan.isEmpty else { return }

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prestart-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: stagingDir) }
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try ArchiveUtility.extract(tarPath: tarPath, to: stagingDir)

        for entry in plan {
            guard case .file = entry.kind else { continue }
            let extracted = stagingDir.appendingPathComponent(entry.relativePath)
            guard FileManager.default.fileExists(atPath: extracted.path) else {
                throw ClientArchiveError.operationFailed(
                    message: "archive entry missing after extraction: \(entry.relativePath)")
            }
            try await preStartInjections.stage(
                containerId: container.id, guestPath: entry.guestPath,
                source: extracted, mode: entry.mode)
        }
    }

    /// One parsed entry of the uploaded archive.
    struct ArchiveEntryPlan {
        enum Kind {
            case directory
            case file
            case symlink(target: String)
        }
        let relativePath: String
        let guestPath: String
        let kind: Kind
        let mode: UInt32
        // Owner and mtime recorded in the tar, applied as Docker Engine does.
        var uid: UInt32? = nil
        var gid: UInt32? = nil
        var mtime: Int64? = nil
    }

    /// Inject the archive into a RUNNING container.
    ///
    /// Docker semantics require extracting *into* the destination without
    /// disturbing what already exists (e.g. a tar entry `tmp/foo` must not
    /// change the ownership/mode/sticky bit of an existing `/tmp`). So instead
    /// of pushing whole directories through copyIn (whose in-guest extraction
    /// applies archived directory metadata over existing directories), this:
    ///  1. runs ONE `/bin/sh` exec in the guest that validates the destination
    ///     (404/400/conflict semantics that copyIn cannot express) and creates
    ///     missing directories and symlinks (`mkdir` skips existing dirs), then
    ///  2. writes each regular file through its own exec (`fileWriteCommand`)
    ///     with the owner, mode and mtime recorded in the tar.
    private func putArchiveViaCopyIn(
        container: ContainerSnapshot,
        destinationPath: String,
        tarPath: URL,
        noOverwriteDirNonDir: Bool
    ) async throws {
        let plan = try parseArchiveEntries(tarPath: tarPath, destinationPath: destinationPath)

        try await prepareGuestForCopy(
            container: container,
            destinationPath: destinationPath,
            entries: plan,
            noOverwriteDirNonDir: noOverwriteDirNonDir
        )

        let files = plan.filter {
            if case .file = $0.kind { return true }
            return false
        }
        guard !files.isEmpty else { return }

        // Unpack the uploaded tar to a staging directory for the file contents
        // (modes are taken from the tar entries, not the staged files).
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("put-archive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: stagingDir) }
        try ArchiveUtility.extract(tarPath: tarPath, to: stagingDir)

        // Write file contents through an exec in the container instead of the
        // daemon's copyIn API. copyIn runs in the VM's init mount namespace,
        // where the container's volume and bind mounts are not visible: a file
        // destined for a path under a mount point lands on the rootfs beneath
        // the mount and never appears in the container (act's /var/run/act
        // volume is the motivating case). An exec runs in the container's own
        // mount namespace, so the write lands where the container reads it.
        for file in files {
            let stagedURL = stagingDir.appendingPathComponent(file.relativePath)
            guard FileManager.default.fileExists(atPath: stagedURL.path) else {
                throw ClientArchiveError.operationFailed(message: "archive entry missing after extraction: \(file.relativePath)")
            }
            try await writeFileViaGuestShell(
                container: container,
                file: file,
                source: stagedURL
            )
        }
    }

    /// The guest shell command that writes one regular file from stdin and
    /// applies the tar entry's owner, mode and mtime. `chown` runs before
    /// `chmod` because it clears setuid/setgid bits.
    func fileWriteCommand(for file: ArchiveEntryPlan) -> String {
        let quoted = shellSingleQuoted(file.guestPath)
        var steps = ["cat > \(quoted)"]
        if let uid = file.uid, let gid = file.gid {
            steps.append("chown \(uid):\(gid) \(quoted)")
        }
        steps.append("chmod \(String(format: "%04o", file.mode & 0o7777)) \(quoted)")
        if let mtime = file.mtime {
            steps.append("touch -c -d @\(mtime) \(quoted)")
        }
        return steps.joined(separator: " && ")
    }

    /// Write one regular file into the RUNNING container by exec-ing
    /// `fileWriteCommand` and feeding `source` over stdin. Runs in the
    /// container's mount namespace (unlike copyIn), so destinations under
    /// volume/bind mounts receive the file.
    private func writeFileViaGuestShell(
        container: ContainerSnapshot,
        file: ArchiveEntryPlan,
        source: URL
    ) async throws {
        let guestPath = file.guestPath
        var processConfig = Self.helperProcessConfiguration(from: container)
        processConfig.executable = "/bin/sh"
        processConfig.arguments = ["-c", fileWriteCommand(for: file)]
        processConfig.terminal = false
        // Write as root so restrictive permissions on parent directories
        // cannot mask the copy (matches Docker's daemon-side extraction).
        processConfig.user = .id(uid: 0, gid: 0)

        guard let pipes = StdioPipes.make([.stdin, .stderr]) else {
            throw ClientArchiveError.operationFailed(message: "Failed to create stdio pipes")
        }

        let process: ClientProcess
        do {
            process = try await ContainerClient().createProcess(
                containerId: container.id,
                processId: UUID().uuidString.lowercased(),
                configuration: processConfig,
                stdio: pipes.stdioArray
            )
        } catch {
            pipes.closeAll()
            throw ClientArchiveError.operationFailed(
                message: "Failed to exec file write into running container: \(error.localizedDescription)")
        }
        do {
            try await process.start()
        } catch {
            pipes.closeAfterHandoff()
            throw ClientArchiveError.operationFailed(
                message: "Failed to exec file write into running container: \(error.localizedDescription)")
        }

        let stdinWriter = pipes.stdin!.write
        let feedTask = Task.detached { try await Self.streamFileToStdin(writer: stdinWriter, source: source) }

        let stderrTask = Self.drainCapped(pipes.stderr!.read)

        let exitCode: Int32
        do {
            exitCode = try await process.wait()
        } catch {
            throw ClientArchiveError.operationFailed(
                message: "Failed waiting for file write in running container: \(error.localizedDescription)")
        }

        let stderrText =
            String(data: await stderrTask.value, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard exitCode == 0 else {
            let detail = stderrText.isEmpty ? "" : ": \(stderrText)"
            throw ClientArchiveError.operationFailed(
                message: "Failed to write \(guestPath) in running container (exit \(exitCode))\(detail)")
        }
        do {
            try await feedTask.value
        } catch {
            throw ClientArchiveError.operationFailed(
                message: "Failed to send \(guestPath) into running container: \(error.localizedDescription)")
        }
    }

    /// Read `reader` to EOF on a detached task, keeping at most about `limit`
    /// bytes, and close it when done. Draining to the end keeps a chatty guest
    /// process from blocking on a full stderr pipe; the cap keeps its output
    /// from growing daemon memory without bound.
    static func drainCapped(_ reader: FileHandle, limit: Int = 16 * 1024) -> Task<Data, Never> {
        Task.detached {
            defer { try? reader.close() }
            var collected = Data()
            while let chunk = try? reader.read(upToCount: 4096), !chunk.isEmpty {
                if collected.count < limit {
                    collected.append(chunk)
                }
            }
            return collected
        }
    }

    /// Stream the file at `source` to a guest process's stdin in 64 KiB chunks
    /// and close it. Throws when a read or a write fails, so a short write is
    /// never reported as a complete copy. stdin is closed on every path: the
    /// guest `cat` then sees EOF instead of waiting forever.
    static func streamFileToStdin(writer: FileHandle, source: URL, queue: DispatchQueue = stdinFeedQueue) async throws {
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let reader: FileHandle
        do {
            reader = try FileHandle(forReadingFrom: source)
        } catch {
            try? writer.close()
            throw error
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                defer {
                    try? reader.close()
                    try? writer.close()
                }
                do {
                    while let chunk = try reader.read(upToCount: 1 << 16), !chunk.isEmpty {
                        try writer.write(contentsOf: chunk)
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Refuse an uploaded archive whose stream failed while it was read, as
    /// `invalidArchive`, so the route answers 400 rather than 500.
    static func throwIfCorrupt(_ reader: ArchiveReader) throws {
        do {
            try reader.throwIfStreamFailed()
        } catch {
            throw ClientArchiveError.invalidArchive(reason: "\(error)")
        }
    }

    /// Parse the uploaded tar into a copy plan. The upload may be compressed.
    func parseArchiveEntries(tarPath: URL, destinationPath: String) throws -> [ArchiveEntryPlan] {
        let archiveReader = try ArchiveReader(
            format: .paxRestricted,
            filter: ArchiveUtility.compressionFilter(of: tarPath),
            file: tarPath
        )

        var plan: [ArchiveEntryPlan] = []
        for (entry, _) in archiveReader.makeStreamingIterator() {
            guard let entryPath = entry.path,
                let guestPath = ArchiveUtility.destinationPath(for: entryPath, under: destinationPath),
                guestPath != destinationPath
            else {
                continue
            }

            var relativePath = entryPath
            if relativePath.hasPrefix("./") {
                relativePath = String(relativePath.dropFirst(2))
            }

            let mode = UInt32(entry.permissions) & 0o7777
            let uid = entry.owner.map { UInt32($0) }
            let gid = entry.group.map { UInt32($0) }
            let mtime = entry.modificationDate.map { Int64($0.timeIntervalSince1970.rounded(.down)) }
            let kind: ArchiveEntryPlan.Kind
            switch entry.fileType {
            case .directory:
                kind = .directory
            case .regular:
                kind = .file
            case .symbolicLink:
                guard let target = entry.symlinkTarget else { continue }
                kind = .symlink(target: target)
            default:
                throw ClientArchiveError.operationFailed(
                    message: "unsupported archive entry type for copy into a running container: \(relativePath)")
            }
            plan.append(
                .init(
                    relativePath: relativePath, guestPath: guestPath, kind: kind, mode: mode,
                    uid: uid, gid: gid, mtime: mtime))
        }
        // A corrupt or truncated stream ends the iteration without throwing:
        // refuse it rather than copy the entries that happened to decode.
        try Self.throwIfCorrupt(archiveReader)
        return plan
    }

    /// The guest process that runs the preparation script, and the bytes to
    /// write to its stdin.
    ///
    /// The script holds one line per directory in the archive, so it grows
    /// without bound. A single argv string is capped at 128 KiB on Linux
    /// (MAX_ARG_STRLEN), and exec fails past that, so the script is fed over
    /// stdin (`sh -s`) and only the destination path travels in argv.
    struct GuestPreparationLaunch {
        let configuration: ProcessConfiguration
        let stdin: Data
    }

    /// Build the exact process configuration and stdin payload that
    /// `prepareGuestForCopy` launches in the guest.
    func makeGuestPreparationLaunch(
        container: ContainerSnapshot,
        destinationPath: String,
        entries: [ArchiveEntryPlan],
        noOverwriteDirNonDir: Bool
    ) -> GuestPreparationLaunch {
        let script = buildPreparationScript(
            entries: entries,
            noOverwriteDirNonDir: noOverwriteDirNonDir
        )

        var processConfig = Self.helperProcessConfiguration(from: container)
        processConfig.executable = "/bin/sh"
        processConfig.arguments = ["-s", destinationPath]
        processConfig.terminal = false
        // Validate as root so restrictive permissions on parent directories
        // cannot mask the existence checks.
        processConfig.user = .id(uid: 0, gid: 0)

        return GuestPreparationLaunch(configuration: processConfig, stdin: Data(script.utf8))
    }

    /// Queue that runs the blocking stdin writes of `feedStdin`.
    ///
    /// A dedicated GCD queue rather than a Swift task: the write can block for
    /// as long as the guest shell does not read, and a task blocked in write(2)
    /// would hold one of the Swift cooperative pool's threads (about one per
    /// core) for that whole time, so a few stuck uploads could stall every
    /// async route in the daemon.
    ///
    /// A stuck write still pins one GCD worker thread until the guest process
    /// exits and the pipe breaks; this only frees the cooperative pool. GCD
    /// caps its worker pool (about 64 threads), and saturating it would also
    /// delay other GCD work in the process, such as the DispatchIO-based exec
    /// and attach output pumping and upstream DNS forwarding. An asynchronous
    /// DispatchIO write would not pin a thread and is a possible follow-up.
    static let stdinFeedQueue = DispatchQueue(
        label: "socktainer.archive.prepare-stdin",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Write `data` to `writer` on `queue`, then close `writer`, then call
    /// `completion` with the write error, if any.
    ///
    /// Returns immediately. The payload can be larger than the pipe buffer, so
    /// the write blocks until the reader has consumed it; it runs on a GCD
    /// queue so it holds neither the caller nor a cooperative-pool thread
    /// (it does occupy one GCD worker thread while blocked).
    /// Closing the write end gives the reader (`sh -s`) its EOF. The reader may
    /// exit before consuming everything (e.g. exit 40 when the destination is
    /// missing), so SIGPIPE is suppressed on this fd before the write is
    /// queued, and the write fails with EPIPE instead of killing the daemon;
    /// the write end is closed in that case too. `writer` is owned by the
    /// queued work item; the caller must not close it.
    static func feedStdin(
        writer: FileHandle,
        data: Data,
        queue: DispatchQueue = stdinFeedQueue,
        completion: @escaping @Sendable (Error?) -> Void = { _ in }
    ) {
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        queue.async {
            let result: Error?
            do {
                try writer.write(contentsOf: data)
                result = nil
            } catch {
                result = error
            }
            try? writer.close()
            completion(result)
        }
    }

    /// Run Docker's PUT-archive validation inside the running guest and create
    /// the directory/symlink structure for the incoming archive: destination
    /// must exist (404) and be a directory (400), optional per-entry
    /// noOverwriteDirNonDir conflict checks, `mkdir` for missing directories
    /// (existing ones are left untouched), and `ln -sfn` for symlinks.
    private func prepareGuestForCopy(
        container: ContainerSnapshot,
        destinationPath: String,
        entries: [ArchiveEntryPlan],
        noOverwriteDirNonDir: Bool
    ) async throws {
        let launch = makeGuestPreparationLaunch(
            container: container,
            destinationPath: destinationPath,
            entries: entries,
            noOverwriteDirNonDir: noOverwriteDirNonDir
        )

        guard let pipes = StdioPipes.make([.stdin, .stderr]) else {
            throw ClientArchiveError.operationFailed(message: "Failed to create stdio pipes")
        }

        let process: ClientProcess
        do {
            process = try await ContainerClient().createProcess(
                containerId: container.id,
                processId: UUID().uuidString.lowercased(),
                configuration: launch.configuration,
                stdio: pipes.stdioArray
            )
        } catch {
            pipes.closeAll()
            throw ClientArchiveError.operationFailed(message: "Failed to exec into running container: \(error.localizedDescription)")
        }
        do {
            try await process.start()
        } catch {
            pipes.closeAfterHandoff()
            throw ClientArchiveError.operationFailed(message: "Failed to exec into running container: \(error.localizedDescription)")
        }

        // Feed the script over stdin; the write result is not needed because a
        // shell that stops reading early reports why through its exit code.
        Self.feedStdin(writer: pipes.stdin!.write, data: launch.stdin)

        // Drain stderr concurrently (capped at 16 KiB) while waiting.
        // collectOutput() is not used here because it reads unboundedly via
        // readDataToEndOfFile(); this capped reader prevents runaway memory growth.
        let stderrTask = Self.drainCapped(pipes.stderr!.read)

        let exitCode: Int32
        do {
            exitCode = try await process.wait()
        } catch {
            // Concurrent close(2) + read(2) on the same fd is unsafe (NSException risk).
            // Rethrow immediately; stderrTask exits naturally when the process terminates
            // and Apple closes the write end.
            throw ClientArchiveError.operationFailed(message: "Failed waiting for validation in running container: \(error.localizedDescription)")
        }

        let stderrText =
            String(data: await stderrTask.value, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        switch exitCode {
        case 0:
            return
        case 40:
            throw ClientArchiveError.pathNotFound(path: destinationPath)
        case 41:
            throw ClientArchiveError.notADirectory(path: destinationPath)
        default:
            let detail = stderrText.isEmpty ? "" : ": \(stderrText)"
            throw ClientArchiveError.operationFailed(message: "Validation in running container failed (exit \(exitCode))\(detail)")
        }
    }

    /// Build the validation/preparation shell script run inside the guest.
    /// Only `sh`, `mkdir`, `ln` and `test` are required. Existing directories
    /// are never modified, mirroring how tar treats implicit parents.
    func buildPreparationScript(
        entries: [ArchiveEntryPlan],
        noOverwriteDirNonDir: Bool
    ) -> String {
        var lines = [
            "set -u",
            "dest=\"$1\"",
            "if [ ! -e \"$dest\" ]; then echo \"destination does not exist: $dest\" >&2; exit 40; fi",
            "if [ ! -d \"$dest\" ]; then echo \"extraction point is not a directory: $dest\" >&2; exit 41; fi",
        ]

        if noOverwriteDirNonDir {
            for entry in entries {
                let quoted = shellSingleQuoted(entry.guestPath)
                if case .directory = entry.kind {
                    lines.append("if [ -e \(quoted) ] && [ ! -d \(quoted) ]; then echo \"refusing to overwrite non-directory with directory\" >&2; exit 43; fi")
                } else {
                    lines.append("if [ -d \(quoted) ]; then echo \"refusing to overwrite directory with non-directory\" >&2; exit 43; fi")
                }
            }
        }

        // Explicit directory entries: create missing ones with the archived
        // mode and owner (parents first); never touch directories that already exist.
        let directories =
            entries
            .filter {
                guard case .directory = $0.kind else { return false }
                return true
            }
            .sorted { $0.guestPath.count < $1.guestPath.count }
        for directory in directories {
            let quoted = shellSingleQuoted(directory.guestPath)
            let parent = shellSingleQuoted((directory.guestPath as NSString).deletingLastPathComponent)
            let octal = String(directory.mode, radix: 8)
            var create = "mkdir -p \(parent) && mkdir -m \(octal) \(quoted)"
            if let uid = directory.uid, let gid = directory.gid {
                create += " && chown \(uid):\(gid) \(quoted)"
            }
            lines.append(
                "if [ ! -d \(quoted) ]; then \(create) || { echo \"failed to create directory \(directory.guestPath)\" >&2; exit 44; }; fi")
        }

        // Implicit parents of file/symlink entries (mkdir -p is a no-op on
        // existing directories).
        var parents = Set<String>()
        for entry in entries {
            if case .directory = entry.kind { continue }
            let parent = (entry.guestPath as NSString).deletingLastPathComponent
            if !parent.isEmpty, parent != "/" {
                parents.insert(parent)
            }
        }
        for parent in parents.sorted() {
            lines.append("mkdir -p \(shellSingleQuoted(parent)) || { echo \"failed to create parent directory \(parent)\" >&2; exit 44; }")
        }

        for entry in entries {
            guard case .symlink(let target) = entry.kind else { continue }
            lines.append(
                "ln -sfn \(shellSingleQuoted(target)) \(shellSingleQuoted(entry.guestPath)) || { echo \"failed to create symlink \(entry.guestPath)\" >&2; exit 45; }")
        }

        lines.append("exit 0")
        return lines.joined(separator: "\n")
    }

    /// Quote `value` as one POSIX shell word, safe for any content.
    private func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Guest-exec reads for paths the rootfs reader cannot see

    /// Parsed `stat` output for a guest path.
    struct GuestPathProbe: Equatable {
        let rawMode: UInt32  // full st_mode (type bits + permissions)
        let size: UInt64
        let mtime: Int64
        let uid: UInt32
        let gid: UInt32
        let linkTarget: String
    }

    /// How GET /archive reads a guest path.
    enum GuestReadKind: Equatable {
        case directory
        case symlink
        case regular
        /// Device, FIFO or socket: archived as a header-only entry, its
        /// contents never read (`cat /dev/zero` never ends, a FIFO blocks).
        case special(URLFileResourceType)
    }

    /// What the guest `stat` probe's exit status says about the path.
    enum GuestProbeStatus: Equatable {
        case found
        case missing
        case failed
    }

    /// Whether a stat or archive read of `path` goes through a guest exec
    /// rather than the rootfs reader.
    /// A path at or under a mount point always goes to the guest: the rootfs
    /// only has the (usually empty) mount-point directory, and anything it
    /// holds beneath the mount is hidden from the container.
    func readsThroughGuest(path: String, isRunning: Bool, mountDestinations: [String], existsInRootfs: Bool) -> Bool {
        guard isRunning else { return false }
        return !existsInRootfs || mountDestinations.contains { isPath(path, atOrUnder: $0) }
    }

    /// Component-wise prefix test: `/data` covers `/data` and `/data/x`, not `/database`.
    func isPath(_ path: String, atOrUnder mountPoint: String) -> Bool {
        let mount = mountPoint.split(separator: "/")
        guard !mount.isEmpty else { return false }
        let components = path.split(separator: "/")
        return components.count >= mount.count && Array(components.prefix(mount.count)) == mount
    }

    /// The probe script: exit 40 when the path does not exist, otherwise one
    /// `stat` line, followed by the link target for a symlink. `stat` (GNU and
    /// busybox) does not follow a final-component symlink by default, matching
    /// the rootfs reader's lstat-like semantics.
    func guestStatScript(path: String) -> String {
        let quoted = shellSingleQuoted(path)
        return "p=\(quoted); if [ ! -e \"$p\" ] && [ ! -L \"$p\" ]; then exit 40; fi; "
            + "stat -c '%f %s %Y %u %g' \"$p\" || exit 41; if [ -L \"$p\" ]; then readlink \"$p\" || exit 41; fi"
    }

    /// Map the exit code of `guestStatScript` to found, missing or failed.
    func guestProbeStatus(exitCode: Int32) -> GuestProbeStatus {
        switch exitCode {
        case 0: return .found
        // 126/127: the shell could not run the probe (no /bin/sh or no stat in a
        // distroless or scratch image) — report what the rootfs reader would.
        case 40, 126, 127: return .missing
        default: return .failed
        }
    }

    /// Parse the probe's output; nil when it is not a `stat` line.
    func parseGuestStat(_ text: String) -> GuestPathProbe? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.first else { return nil }
        let fields = first.split(separator: " ")
        guard fields.count >= 5,
            let rawMode = UInt32(fields[0], radix: 16),
            let size = UInt64(fields[1]),
            let mtime = Int64(fields[2]),
            let uid = UInt32(fields[3]),
            let gid = UInt32(fields[4])
        else {
            return nil
        }
        let linkTarget = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return GuestPathProbe(rawMode: rawMode, size: size, mtime: mtime, uid: uid, gid: gid, linkTarget: linkTarget)
    }

    /// How GET /archive reads a guest path, from the file type bits of its
    /// `stat` mode: devices, FIFOs and sockets become header-only entries.
    func guestReadKind(rawMode: UInt32) -> GuestReadKind {
        switch rawMode & 0xF000 {
        case 0x4000: return .directory
        case 0xA000: return .symlink
        case 0x2000: return .special(.characterSpecial)
        case 0x6000: return .special(.blockSpecial)
        case 0x1000: return .special(.namedPipe)
        case 0xC000: return .special(.socket)
        default: return .regular
        }
    }

    /// The guest command that reads a regular file for GET /archive, bounded
    /// by the size the probe reported: a file that grows while it is read (a
    /// log being written) must not stream past the size in the tar header.
    func guestRegularFileReadCommand(path: String, size: UInt64) -> String {
        "head -c \(size) \(shellSingleQuoted(path))"
    }

    /// The guest command that archives a directory for GET /archive: entries
    /// are prefixed with the directory's own name, as the rootfs reader's
    /// (`extractPathToDirectory`) and Docker's are; the root is archived as `.`.
    func guestDirectoryArchiveCommand(path: String) -> String {
        let check = "command -v tar >/dev/null 2>&1 || exit 42; "
        let name = (path as NSString).lastPathComponent
        guard path != "/", !name.isEmpty, name != "/" else {
            return check + "tar -cf - -C '/' ."
        }
        let parent = (path as NSString).deletingLastPathComponent
        return check + "tar -cf - -C \(shellSingleQuoted(parent.isEmpty ? "/" : parent)) \(shellSingleQuoted(name))"
    }

    /// Run `/bin/sh -c <command>` in the RUNNING container as root, capturing
    /// stdout in full and stderr capped at 16 KiB.
    /// The exec in `runGuestCommand` could not be created or started.
    private struct GuestExecLaunchFailure: Error {
        let message: String
    }

    /// `runGuestCommand` for reads that must succeed: a launch failure is an
    /// operation failure.
    private func runGuestCommandOrFail(
        container: ContainerSnapshot,
        shellCommand: String
    ) async throws -> (exitCode: Int32, stdout: Data, stderr: String) {
        do {
            return try await runGuestCommand(container: container, shellCommand: shellCommand)
        } catch let failure as GuestExecLaunchFailure {
            throw ClientArchiveError.operationFailed(message: failure.message)
        }
    }

    /// Run `shellCommand` with `/bin/sh -c` as root in the running container
    /// and collect its exit code, stdout, and stderr (capped by `drainCapped`).
    private func runGuestCommand(
        container: ContainerSnapshot,
        shellCommand: String
    ) async throws -> (exitCode: Int32, stdout: Data, stderr: String) {
        var processConfig = Self.helperProcessConfiguration(from: container)
        processConfig.executable = "/bin/sh"
        processConfig.arguments = ["-c", shellCommand]
        processConfig.terminal = false
        processConfig.workingDirectory = "/"
        processConfig.user = .id(uid: 0, gid: 0)

        guard let pipes = StdioPipes.make([.stdout, .stderr]) else {
            throw ClientArchiveError.operationFailed(message: "Failed to create stdio pipes")
        }

        let process: ClientProcess
        do {
            process = try await ContainerClient().createProcess(
                containerId: container.id,
                processId: UUID().uuidString.lowercased(),
                configuration: processConfig,
                stdio: pipes.stdioArray
            )
        } catch {
            pipes.closeAll()
            throw GuestExecLaunchFailure(message: "Failed to exec into running container: \(error.localizedDescription)")
        }
        do {
            try await process.start()
        } catch {
            pipes.closeAfterHandoff()
            throw GuestExecLaunchFailure(message: "Failed to exec into running container: \(error.localizedDescription)")
        }

        let stdoutReader = pipes.stdout!.read
        let stdoutTask = Task.detached { () -> Data in
            defer { try? stdoutReader.close() }
            var collected = Data()
            while let chunk = try? stdoutReader.read(upToCount: 1 << 16), !chunk.isEmpty {
                collected.append(chunk)
            }
            return collected
        }
        let stderrTask = Self.drainCapped(pipes.stderr!.read)

        let exitCode: Int32
        do {
            exitCode = try await process.wait()
        } catch {
            throw ClientArchiveError.operationFailed(message: "Failed waiting for exec in running container: \(error.localizedDescription)")
        }
        let stdout = await stdoutTask.value
        let stderr =
            String(data: await stderrTask.value, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (exitCode, stdout, stderr)
    }

    /// Stat a path inside the running container's mount namespace.
    private func probeGuestPath(container: ContainerSnapshot, path: String) async throws -> GuestPathProbe {
        let result: (exitCode: Int32, stdout: Data, stderr: String)
        do {
            result = try await runGuestCommand(container: container, shellCommand: guestStatScript(path: path))
        } catch is GuestExecLaunchFailure {
            // The exec could not start (an image without /bin/sh fails here
            // rather than with exit 127): the path cannot be shown to exist.
            throw ClientArchiveError.pathNotFound(path: path)
        }
        let (exitCode, stdout, stderr) = result
        switch guestProbeStatus(exitCode: exitCode) {
        case .missing:
            throw ClientArchiveError.pathNotFound(path: path)
        case .failed:
            let detail = stderr.isEmpty ? "" : ": \(stderr)"
            throw ClientArchiveError.operationFailed(message: "guest stat of \(path) failed (exit \(exitCode))\(detail)")
        case .found:
            guard let text = String(data: stdout, encoding: .utf8), let probe = parseGuestStat(text) else {
                throw ClientArchiveError.operationFailed(message: "unparseable guest stat output for \(path)")
            }
            return probe
        }
    }

    /// The Docker path stat for a guest probe, in the shape the rootfs reader
    /// reports.
    private func pathStat(from probe: GuestPathProbe, path: String) -> PathStat {
        PathStat(
            name: (path as NSString).lastPathComponent,
            size: Int64(probe.size),
            mode: goFileMode(posixMode: probe.rawMode),
            mtime: dockerPathStatTimestamp(Date(timeIntervalSince1970: TimeInterval(probe.mtime))),
            linkTarget: probe.linkTarget
        )
    }

    /// Serve HEAD /containers/{id}/archive through a guest exec, for paths the
    /// rootfs reader cannot see.
    private func statPathViaGuestShell(container: ContainerSnapshot, path: String) async throws -> PathStat {
        let probe = try await probeGuestPath(container: container, path: path)
        return pathStat(from: probe, path: path)
    }

    /// Serve GET /containers/{id}/archive through a guest exec, for paths the
    /// rootfs reader cannot see (volume and bind mounts).
    private func getArchiveViaGuestShell(container: ContainerSnapshot, path: String) async throws -> (tarData: Data, stat: PathStat) {
        let probe = try await probeGuestPath(container: container, path: path)
        let stat = pathStat(from: probe, path: path)
        let kind = guestReadKind(rawMode: probe.rawMode)

        if kind == .directory {
            let (exitCode, stdout, stderr) = try await runGuestCommandOrFail(
                container: container,
                shellCommand: guestDirectoryArchiveCommand(path: path))
            if exitCode == 42 {
                throw ClientArchiveError.operationFailed(
                    message: "cannot archive mounted directory \(path): no tar binary in the container image")
            }
            guard exitCode == 0 else {
                let detail = stderr.isEmpty ? "" : ": \(stderr)"
                throw ClientArchiveError.operationFailed(message: "guest tar of \(path) failed (exit \(exitCode))\(detail)")
            }
            return (tarData: stdout, stat: stat)
        }

        // Single file or symlink: one tar entry named after the basename,
        // mirroring the rootfs reader's single-entry output.
        let tarPath = FileManager.default.temporaryDirectory.appendingPathComponent("guest-archive-\(UUID().uuidString).tar")
        defer { try? FileManager.default.removeItem(at: tarPath) }

        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: tarPath)
        let entry = WriteEntry(writer)
        entry.path = (path as NSString).lastPathComponent
        entry.permissions = UInt16(probe.rawMode & 0o7777)
        entry.owner = probe.uid
        entry.group = probe.gid
        entry.modificationDate = Date(timeIntervalSince1970: TimeInterval(probe.mtime))
        switch kind {
        case .symlink:
            entry.fileType = .symbolicLink
            entry.symlinkTarget = probe.linkTarget
            try writer.writeEntry(entry: entry, data: nil as UnsafeRawBufferPointer?)
        case .special(let fileType):
            entry.fileType = fileType
            entry.size = 0
            try writer.writeEntry(entry: entry, data: nil as UnsafeRawBufferPointer?)
        case .regular, .directory:
            entry.fileType = .regular
            let (exitCode, stdout, stderr) = try await runGuestCommandOrFail(container: container, shellCommand: guestRegularFileReadCommand(path: path, size: probe.size))
            guard exitCode == 0 else {
                let detail = stderr.isEmpty ? "" : ": \(stderr)"
                throw ClientArchiveError.operationFailed(message: "guest read of \(path) failed (exit \(exitCode))\(detail)")
            }
            entry.size = Int64(stdout.count)
            try writer.writeEntry(entry: entry, data: stdout)
        }
        try writer.finishEncoding()
        let tarData = try Data(contentsOf: tarPath)
        return (tarData: tarData, stat: stat)
    }

    /// Fallback PUT using full read-modify-write approach
    private func putArchiveFallback(
        rootfsPath: URL,
        destinationPath: String,
        inputTarPath: URL
    ) async throws {
        // Create temporary files for the operation
        let tempDir = FileManager.default.temporaryDirectory
        let sessionId = UUID().uuidString
        let exportedTarPath = tempDir.appendingPathComponent("\(sessionId)-export.tar")
        let newRootfsPath = tempDir.appendingPathComponent("\(sessionId)-rootfs.ext4")

        defer {
            try? FileManager.default.removeItem(at: exportedTarPath)
            try? FileManager.default.removeItem(at: newRootfsPath)
        }

        // Step 1: Export existing filesystem to tar
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(rootfsPath.path))
        try reader.export(archive: FilePath(exportedTarPath.path))

        // Step 2: Get the size of the existing rootfs to create a new one of similar size
        let rootfsAttributes = try FileManager.default.attributesOfItem(atPath: rootfsPath.path)
        let rootfsSize = (rootfsAttributes[.size] as? UInt64) ?? (2 * 1024 * 1024 * 1024)  // Default 2GB

        // Step 3: Create a new ext4 formatter
        // Use a minimum size that can accommodate the filesystem
        let minSize = max(rootfsSize, 256 * 1024)  // At least 256KB
        let formatter = try EXT4.Formatter(
            FilePath(newRootfsPath.path),
            blockSize: 4096,
            minDiskSize: minSize
        )

        // Step 4: Unpack the existing filesystem
        let existingReader = try ArchiveReader(
            format: .paxRestricted,
            filter: .none,
            file: exportedTarPath
        )
        try await formatter.unpack(reader: existingReader)

        // Step 5: Unpack the new tar at the specified destination path
        try ArchiveUtility.unpack(
            tarPath: inputTarPath,
            to: formatter,
            destinationPath: destinationPath
        )

        // Step 6: Finalize the new filesystem
        try formatter.close()

        // Step 7: Atomically replace the old rootfs with the new one
        let backupPath = rootfsPath.appendingPathExtension("backup")
        try? FileManager.default.removeItem(at: backupPath)

        // Move old rootfs to backup
        try FileManager.default.moveItem(at: rootfsPath, to: backupPath)

        do {
            // Move new rootfs into place
            try FileManager.default.moveItem(at: newRootfsPath, to: rootfsPath)
            // Remove backup on success
            try? FileManager.default.removeItem(at: backupPath)
        } catch {
            // Restore backup on failure
            try? FileManager.default.moveItem(at: backupPath, to: rootfsPath)
            throw ClientArchiveError.operationFailed(message: "Failed to replace rootfs: \(error.localizedDescription)")
        }
    }

    /// Read a symlink's target.
    ///
    /// EXT4.EXT4Reader has no public symlink API — `readFile(followSymlinks:
    /// false)` rejects symlink inodes with `notAFile`, and `followSymlinks:
    /// true` returns the *target file's* content. Fast symlinks (target < 60
    /// bytes, the overwhelming majority in practice) store the target inline
    /// in the inode block field, which is public; slow symlinks (>= 60 bytes)
    /// are not readable through the public API and report nil.
    private func readSymlinkTarget(reader: EXT4.EXT4Reader, path: String) -> String? {
        guard
            let inode = try? reader.stat(FilePath(path), followSymlinks: false).inode,
            inode.isSymlink
        else {
            return nil
        }
        let targetLength = inode.size
        guard targetLength > 0, targetLength < 60 else {
            return nil
        }
        let blockBytes = Mirror(reflecting: inode.block).children.map { $0.value as! UInt8 }
        return String(bytes: blockBytes.prefix(Int(targetLength)), encoding: .utf8)
    }

    private func validateArchiveEntries(
        reader: EXT4.EXT4Reader,
        tarPath: URL,
        destinationPath: String,
        noOverwriteDirNonDir: Bool
    ) throws {
        let archiveReader = try ArchiveReader(
            format: .paxRestricted,
            filter: ArchiveUtility.compressionFilter(of: tarPath),
            file: tarPath
        )

        for (entry, _) in archiveReader.makeStreamingIterator() {
            guard let fullPath = ArchiveUtility.destinationPath(for: entry.path, under: destinationPath) else {
                continue
            }

            guard noOverwriteDirNonDir, reader.exists(FilePath(fullPath)) else {
                continue
            }

            let (_, inode) = try reader.stat(FilePath(fullPath))
            let existingIsDirectory = inode.isDirectory
            let incomingIsDirectory = entry.fileType == .directory

            if existingIsDirectory != incomingIsDirectory {
                throw ClientArchiveError.operationFailed(
                    message: "Refusing to overwrite \(existingIsDirectory ? "directory" : "non-directory") at \(fullPath)"
                )
            }
        }  // A corrupt or truncated stream ends the iteration without throwing:
        // refuse it before the rootfs is rebuilt from a partial archive.
        try Self.throwIfCorrupt(archiveReader)
    }

    /// Extract a path from the ext4 filesystem to a local directory.
    /// Symlinks are reported as symlinks (non-following stat, matching moby's
    /// lstat semantics) — recursive children are only listed for real
    /// directories, never followed through symlinks.
    private func extractPathToDirectory(reader: EXT4.EXT4Reader, sourcePath: String, destDir: URL) throws {
        let (_, inode) =
            try (try? reader.stat(FilePath(sourcePath), followSymlinks: false))
            ?? reader.stat(FilePath(sourcePath))
        let baseName = sourcePath == "/" ? nil : (sourcePath as NSString).lastPathComponent

        if inode.isDirectory {
            let dirDest: URL
            if let baseName {
                dirDest = destDir.appendingPathComponent(baseName)
                try FileManager.default.createDirectory(at: dirDest, withIntermediateDirectories: true)
                try FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: inode.permissions)],
                    ofItemAtPath: dirDest.path
                )
            } else {
                dirDest = destDir
            }

            // Recursively extract contents
            let entries = try reader.listDirectory(FilePath(sourcePath))
            for entry in entries {
                let childPath = sourcePath == "/" ? "/\(entry)" : "\(sourcePath)/\(entry)"
                try extractPathToDirectory(reader: reader, sourcePath: childPath, destDir: dirDest)
            }
        } else if inode.isRegularFile {
            // Read file contents
            let fileData = try reader.readFile(at: FilePath(sourcePath))
            guard let baseName else {
                throw ClientArchiveError.invalidPath(path: sourcePath)
            }
            let fileDest = destDir.appendingPathComponent(baseName)

            // Write file
            try fileData.write(to: fileDest)

            // Set permissions and modification time
            let mtimeDate = Date(timeIntervalSince1970: TimeInterval(inode.mtime))
            try FileManager.default.setAttributes(
                [
                    .posixPermissions: NSNumber(value: inode.permissions),
                    .modificationDate: mtimeDate,
                ],
                ofItemAtPath: fileDest.path
            )
        } else if inode.isSymlink {
            // Read symlink target
            if let target = readSymlinkTarget(reader: reader, path: sourcePath) {
                guard let baseName else {
                    throw ClientArchiveError.invalidPath(path: sourcePath)
                }
                let linkDest = destDir.appendingPathComponent(baseName)
                try FileManager.default.createSymbolicLink(atPath: linkDest.path, withDestinationPath: target)
            }
        }
        // Skip other file types (devices, fifos, sockets)
    }

}

/// Per-container circuit breaker for the guest flush before archive reads.
///
/// A container trips when a flush times out and is abandoned. While it is tripped,
/// reads skip the flush and read rootfs as-is, so a client polling a wedged guest
/// does not start one abandoned flush per read.
///
/// A trip does not last forever: the XPC call behind an abandoned flush may never
/// return, and a container restarted with the same id would otherwise stay tripped
/// (and read stale data) for the life of the server. `reArmInterval` after the trip
/// was last renewed, `begin` grants one probe flush and renews the trip, so other
/// reads keep skipping while the probe runs. A probe that times out trips the
/// container again; one that returns untrips it. Abandoned work is therefore bounded
/// to about one flush per interval per container.
///
/// Each flush is an `Attempt`. The flush work calls `finish` when it returns; the read
/// calls `abandon` after it timed out. Both run under one lock, and `abandon` does
/// nothing for an attempt that already finished, so a flush that returns right at the
/// deadline cannot leave the container tripped. An attempt that returns without having
/// been abandoned proves the guest answers and clears the trip, including attempts
/// abandoned earlier that may never return. An abandoned attempt that returns late
/// only counts for the trip it was abandoned into: it untrips the container once no
/// other abandoned attempt of that trip is still out, and does nothing once that trip
/// has ended (a later trip is about a later timeout it says nothing about).
///
/// Limit: an entry lives until its trip ends, so a container removed while tripped
/// leaves one small entry behind (reused if a container with the same id is created
/// later). Only containers whose flush timed out get one, so the map is bounded by
/// the wedged containers the server has seen.
final class GuestFlushBreaker: @unchecked Sendable {
    /// How long a trip lasts before one probe flush is allowed.
    static let defaultReArmInterval: Duration = .seconds(60)

    final class Attempt: @unchecked Sendable {
        let containerId: String
        /// Whether this attempt was granted while the container was tripped.
        let isProbe: Bool
        // Guarded by the owning breaker's lock.
        fileprivate var finished = false
        /// Set by `abandon`; the attempt then sits in that trip's `pending`.
        fileprivate var abandoned = false

        fileprivate init(containerId: String, isProbe: Bool) {
            self.containerId = containerId
            self.isProbe = isProbe
        }
    }

    private struct Trip {
        /// Abandoned attempts that have not returned.
        var pending: Set<ObjectIdentifier>
        /// The last abandon, or the last probe granted.
        var renewedAt: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private let reArmInterval: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private var trips: [String: Trip] = [:]

    /// - Parameters:
    ///   - reArmInterval: how long after the last abandoned (or probe) flush a tripped
    ///     container gets one new flush attempt.
    ///   - now: the clock; injectable so tests can expire a trip without waiting.
    init(
        reArmInterval: Duration = GuestFlushBreaker.defaultReArmInterval,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.reArmInterval = reArmInterval
        self.now = now
    }

    /// Whether reads of `containerId` currently skip the flush: an abandoned flush
    /// has not returned and the trip has not expired yet.
    func isTripped(containerId: String) -> Bool {
        lock.withLock {
            guard let trip = trips[containerId] else { return false }
            return now() - trip.renewedAt < reArmInterval
        }
    }

    /// Starts a flush attempt for `containerId`, or returns `nil` if the container is
    /// tripped and the read should skip the flush. Once a trip has expired, the first
    /// caller gets a probe attempt and renews the trip, so concurrent callers skip.
    func begin(containerId: String) -> Attempt? {
        lock.withLock {
            guard var trip = trips[containerId] else {
                return Attempt(containerId: containerId, isProbe: false)
            }
            let instant = now()
            guard instant - trip.renewedAt >= reArmInterval else { return nil }
            trip.renewedAt = instant
            trips[containerId] = trip
            return Attempt(containerId: containerId, isProbe: true)
        }
    }

    /// The flush returned (in time or not).
    func finish(_ attempt: Attempt) {
        lock.withLock {
            attempt.finished = true
            let id = attempt.containerId
            guard var trip = trips[id] else { return }
            guard attempt.abandoned else {
                // Returned before the read gave up on it: the guest answers.
                trips[id] = nil
                return
            }
            // Abandoned: it only belongs to the trip whose `pending` holds it. If that
            // trip already ended, the current one is a later, unrelated timeout.
            guard trip.pending.remove(ObjectIdentifier(attempt)) != nil else { return }
            trips[id] = trip.pending.isEmpty ? nil : trip
        }
    }

    /// The read stopped waiting for the flush. Trips its container (renewing the trip)
    /// unless the flush already returned. Returns whether it tripped.
    @discardableResult
    func abandon(_ attempt: Attempt) -> Bool {
        lock.withLock {
            guard !attempt.finished else { return false }
            attempt.abandoned = true
            let id = attempt.containerId
            var trip = trips[id] ?? Trip(pending: [], renewedAt: now())
            trip.pending.insert(ObjectIdentifier(attempt))
            trip.renewedAt = now()
            trips[id] = trip
            return true
        }
    }
}
