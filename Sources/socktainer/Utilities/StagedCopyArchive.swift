import ContainerizationArchive
import Darwin.membership
import Foundation
import Logging

/// Adds files copied into a container before its first start to a tar of its rootfs.
///
/// Those copies are mounted over the rootfs at start and never written into it
/// (see `PreStartInjectionStore`), so an export of the rootfs alone would miss
/// them. As at runtime, a staged copy shadows the rootfs entry where its mount
/// lands, through the rootfs's symlinks, and everything under it.
enum StagedCopyArchive {
    private static let chunkSize = 1 << 20
    private static let log = Logger(label: "socktainer.archive")
    /// Serializes snapshots: concurrent exports of one container would otherwise
    /// restore each other's ACL grants, and a copy of a file whose ACL changes fails.
    private static let snapshotLock = NSLock()

    /// One entry to add, with its path relative to the rootfs root.
    struct Entry {
        enum Kind {
            case directory
            case file(URL)
            case symlink(target: String)
            case fifo
        }
        let path: String
        let kind: Kind
        let permissions: mode_t
        let modificationDate: Date?
        /// A staged copy itself, kept in socktainer's own storage: its loss fails the merge.
        var required = false
    }

    /// Write `rootfsTar` to `output` with the staged copies added, except those at or
    /// under a `clientMounts` destination once both are resolved. Contents are
    /// streamed; nothing is held in memory whole. `onSnapshot` is called with each
    /// staged file and its snapshot before the snapshot is read (a test hook).
    static func merge(
        rootfsTar: URL, staged: [PreStartInjectionStore.StagedFile], excluding clientMounts: [String] = [],
        into output: URL,
        onSnapshot: (_ file: URL, _ snapshot: URL) throws -> Void = { _, _ in }
    ) throws {
        // The rootfs's links, from the headers alone.
        var symlinks: [String: String] = [:]
        var hardlinks: [(path: String, link: String)] = []
        let scan = try ArchiveReader(file: rootfsTar)
        for (entry, _) in scan.makeStreamingIterator() {
            guard let path = entry.path.map(normalize) else { continue }
            if let link = entry.hardlink.map(normalize) {
                hardlinks.append((path, link))
            } else if entry.fileType == .symbolicLink, let target = entry.symlinkTarget {
                symlinks[path] = target
            }
        }
        try scan.throwIfStreamFailed()

        // A mount whose destination cannot be resolved fails at start; it covers its own path.
        let covering = clientMounts.map { (try? resolve($0, symlinks: symlinks)) ?? normalize($0) }
        var added: [String: Entry] = [:]
        for file in staged {
            let path = try resolve(file.guestPath, symlinks: symlinks)
            if covering.contains(where: { $0.isEmpty || path == $0 || path.hasPrefix($0 + "/") }) { continue }
            for entry in try entries(guestPath: path, hostPath: file.hostPath) {
                added[entry.path] = entry
            }
        }
        let shadowed = Set(added.keys)
        func isShadowed(_ path: String) -> Bool {
            ancestors(of: path).contains(where: shadowed.contains) || shadowed.contains(path)
        }

        // A rootfs entry other paths hardlink to keeps its content under the first
        // of those paths not shadowed itself; the rest link there instead.
        var replacement: [String: String] = [:]
        for (path, link) in hardlinks where isShadowed(link) && replacement[link] == nil && !isShadowed(path) {
            replacement[link] = path
        }

        // Parents of the staged copies the rootfs lacks are added as directories.
        var missingParents = Set(added.keys.flatMap(ancestors(of:))).subtracting(shadowed)

        let writer = try ArchiveWriter(
            configuration: ArchiveWriterConfiguration(
                format: .paxRestricted, filter: .none, options: [.xattrformat(.schily)]))
        try writer.open(file: output)
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let reader = try ArchiveReader(file: rootfsTar)
        for (entry, entryReader) in reader.makeStreamingIterator() {
            guard let rawPath = entry.path else { continue }
            let path = normalize(rawPath)
            if let link = entry.hardlink.map(normalize) {
                if isShadowed(path) { continue }
                if let target = replacement[link] {
                    if target == path { continue }
                    entry.hardlink = target
                }
            } else if isShadowed(path) {
                guard let target = replacement[path] else { continue }
                entry.path = target
            }
            missingParents.remove(normalize(entry.path ?? rawPath))
            let transaction = writer.makeTransactionWriter()
            try transaction.writeHeader(entry: entry)
            while true {
                let read = buffer.withUnsafeMutableBufferPointer { entryReader.read($0.baseAddress!, maxLength: $0.count) }
                guard read > 0 else {
                    if read < 0 { throw ArchiveUtilityError.entryReadFailed(rawPath) }
                    break
                }
                try buffer.withUnsafeBytes { try transaction.writeChunk(data: UnsafeRawBufferPointer(rebasing: $0.prefix(read))) }
            }
            try transaction.finish()
        }
        try reader.throwIfStreamFailed()

        for parent in missingParents.sorted() {
            try write(
                Entry(path: parent, kind: .directory, permissions: 0o755, modificationDate: nil), to: writer,
                onSnapshot: onSnapshot)
        }
        for path in added.keys.sorted() {
            try write(added[path]!, to: writer, onSnapshot: onSnapshot)
        }
        try writer.finishEncoding()
    }

    /// The entries for one staged copy: the copy itself and, for a directory,
    /// everything under it. Like moby's tar, what cannot be read under it (a
    /// directory's contents, an entry gone meanwhile) is logged and left out.
    static func entries(guestPath: String, hostPath: String) throws -> [Entry] {
        let root = normalize(guestPath)
        guard !root.isEmpty else { throw ArchiveUtilityError.invalidPath }
        guard var top = try entry(path: root, host: URL(fileURLWithPath: hostPath)) else { return [] }
        top.required = true
        var result = [top]
        // Symlinked directories are not descended into.
        func walk(_ path: String, _ host: URL) {
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: host.path).sorted()
            } catch {
                log.warning("leaving out the contents of \(host.path): \(error)")
                return
            }
            for name in names {
                let child = host.appendingPathComponent(name)
                do {
                    guard let entry = try entry(path: path + "/" + name, host: child) else { continue }
                    result.append(entry)
                    if case .directory = entry.kind { walk(entry.path, child) }
                } catch {
                    log.warning("leaving out \(child.path): \(error)")
                }
            }
        }
        if case .directory = top.kind { walk(root, URL(fileURLWithPath: hostPath)) }
        return result
    }

    /// Owned by root, as `docker cp` leaves a copy without `-a`. Nil for a socket,
    /// which moby's tar leaves out, and a device, whose numbers ArchiveWriter cannot write.
    private static func entry(path: String, host: URL) throws -> Entry? {
        // Not FileManager's attributes: they read the ACL, which a concurrent export may be changing.
        var info = stat()
        guard lstat(host.path, &info) == 0 else {
            throw ArchiveUtilityError.entryReadFailed("\(host.path): \(String(cString: strerror(errno)))")
        }
        let date = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
        let kind: Entry.Kind
        switch info.st_mode & S_IFMT {
        case S_IFDIR: kind = .directory
        case S_IFREG: kind = .file(host)
        case S_IFLNK: kind = .symlink(target: try FileManager.default.destinationOfSymbolicLink(atPath: host.path))
        case S_IFIFO: kind = .fifo
        default:
            log.info("leaving out \(host.path): a socket or device")
            return nil
        }
        return Entry(path: path, kind: kind, permissions: info.st_mode & 0o7777, modificationDate: date)
    }

    /// `path`'s `S_IFMT` bits, without following a final symlink; nil when it is gone.
    private static func fileType(_ path: String) -> mode_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    private static func write(
        _ entry: Entry, to writer: ArchiveWriter, onSnapshot: (_ file: URL, _ snapshot: URL) throws -> Void
    ) throws {
        // A file under a staged directory gone or replaced since it was listed is left out,
        // as moby's tar leaves out what it cannot read.
        var copy: URL?
        if case .file(let url) = entry.kind {
            guard fileType(url.path) == S_IFREG, let snapshot = try Self.snapshot(of: url) else {
                if entry.required { throw ArchiveUtilityError.entryReadFailed("\(url.path): no longer a file") }
                log.warning("leaving out \(url.path): no longer a file")
                return
            }
            copy = snapshot
        }
        defer { if let copy { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) } }
        let header = WriteEntry()
        header.path = entry.path
        header.permissions = entry.permissions
        header.owner = 0
        header.group = 0
        header.modificationDate = entry.modificationDate ?? Date()
        let transaction = writer.makeTransactionWriter()
        switch entry.kind {
        case .directory:
            header.fileType = .directory
            try transaction.writeHeader(entry: header)
        case .symlink(let target):
            header.fileType = .symbolicLink
            header.symlinkTarget = target
            try transaction.writeHeader(entry: header)
        case .fifo:
            header.fileType = .namedPipe
            try transaction.writeHeader(entry: header)
        case .file(let url):
            let snapshot = copy!
            try onSnapshot(url, snapshot)
            let handle = try FileHandle(forReadingFrom: snapshot)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
            header.fileType = .regular
            header.size = Int64(size)
            try transaction.writeHeader(entry: header)
            var remaining = size
            while remaining > 0 {
                guard let chunk = try handle.read(upToCount: Int(min(remaining, UInt64(chunkSize)))), !chunk.isEmpty else {
                    throw ArchiveUtilityError.entryReadFailed("\(url.path) ended before its \(size) bytes")
                }
                try chunk.withUnsafeBytes { try transaction.writeChunk(data: $0) }
                remaining -= UInt64(chunk.count)
            }
        }
        try transaction.finish()
    }

    /// Linux's limit on symlinks followed in one path lookup.
    private static let maxSymlinks = 40

    /// `path` as a tar member path, with the rootfs's `symlinks` followed the way the
    /// guest resolves a mount destination: in every component, the last one too.
    /// Relative targets start at the link's directory, absolute ones at the rootfs
    /// root, and `..` never leaves the rootfs.
    static func resolve(_ path: String, symlinks: [String: String]) throws -> String {
        try resolve(path) { symlinks[$0] }
    }

    /// `symlinkTarget` gives the target of the symlink at a resolved path, nil for anything else.
    static func resolve(_ path: String, symlinkTarget: (String) throws -> String?) throws -> String {
        var resolved: [Substring] = []
        var pending = Array(path.split(separator: "/").reversed())
        var followed = 0
        while let component = pending.popLast() {
            switch component {
            case ".":
                continue
            case "..":
                _ = resolved.popLast()
            default:
                guard let target = try symlinkTarget((resolved + [component]).joined(separator: "/")) else {
                    resolved.append(component)
                    continue
                }
                followed += 1
                guard followed <= maxSymlinks else {
                    throw ArchiveUtilityError.archiveWriteFailed("too many levels of symbolic links in \(path)")
                }
                if target.hasPrefix("/") { resolved = [] }
                pending.append(contentsOf: target.split(separator: "/").reversed())
            }
        }
        return resolved.joined(separator: "/")
    }

    /// A private copy of `file` in a new directory, which the caller removes. After the
    /// first start a staged file is mounted into the guest, which may rewrite it while
    /// it is read; the copy keeps the size in the entry's header. A clone where the
    /// volume allows, a copy of the data elsewhere. Nil when `file` is gone.
    private static func snapshot(of file: URL) throws -> URL? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        let directory = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file, create: true)
        let copy = directory.appendingPathComponent(file.lastPathComponent)
        // Data and mode only: copying the ACL or xattrs, as COPYFILE_CLONE does when it
        // falls back to a copy, can fail (ERANGE) on an ACL our grant has just changed.
        func clone() -> Int32 {
            if clonefile(file.path, copy.path, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY)) == 0 { return 0 }
            guard errno == ENOTSUP || errno == EXDEV else { return errno }
            return copyfile(file.path, copy.path, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 ? 0 : errno
        }
        var code = clone()
        if code == EACCES {
            // No owner read bit, as `docker cp` of a mode 000 file leaves it. The failed
            // copy may leave a partial file behind.
            do {
                code = try withReadAccess(to: file.path) {
                    try? FileManager.default.removeItem(at: copy)
                    return clone()
                }
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
        // The clone keeps the mode but not the ACL grant.
        if code == 0, chmod(copy.path, 0o600) != 0 { code = errno }
        guard code == 0 else {
            try? FileManager.default.removeItem(at: directory)
            if code == ENOENT { return nil }
            throw ArchiveUtilityError.entryReadFailed("\(file.path): \(String(cString: strerror(code)))")
        }
        return copy
    }

    /// Runs `body` with an ACL entry that lets this process read `path`, then puts
    /// back the ACL `path` had. Unlike a chmod, this leaves the mode bits, which a
    /// running guest sees through the mount and may change meanwhile, untouched.
    private static func withReadAccess<T>(to path: String, _ body: () -> T) throws -> T {
        func failure(_ step: String) -> Error {
            ArchiveUtilityError.entryReadFailed("\(path): \(step): \(String(cString: strerror(errno)))")
        }
        let original: acl_t? = acl_get_link_np(path, ACL_TYPE_EXTENDED)  // nil without an ACL
        defer { if let original { acl_free(UnsafeMutableRawPointer(original)) } }
        var acl: acl_t? = original.map { acl_dup($0) } ?? acl_init(1)
        defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
        var entry: acl_entry_t?
        var permset: acl_permset_t?
        var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        guard acl != nil, acl_create_entry_np(&acl, &entry, ACL_FIRST_ENTRY.rawValue) == 0,
            acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0,
            mbr_uid_to_uuid(geteuid(), &uuid) == 0,
            withUnsafeMutableBytes(of: &uuid, { acl_set_qualifier(entry, $0.baseAddress) }) == 0,
            acl_get_permset(entry, &permset) == 0
        else { throw failure("building a read ACL") }
        // Read data alone does not let clonefile(2) through.
        for perm in [ACL_READ_DATA, ACL_READ_ATTRIBUTES, ACL_READ_EXTATTRIBUTES, ACL_READ_SECURITY] {
            acl_add_perm(permset, perm)
        }
        guard acl_set_permset(entry, permset) == 0, acl_set_link_np(path, ACL_TYPE_EXTENDED, acl) == 0 else {
            throw failure("granting read access")
        }
        defer {
            // An empty ACL removes it.
            let previous = original ?? acl_init(0)
            if acl_set_link_np(path, ACL_TYPE_EXTENDED, previous) != 0 {
                log.warning("failed to remove the read grant from \(path): \(String(cString: strerror(errno)))")
            }
            if original == nil, let previous { acl_free(UnsafeMutableRawPointer(previous)) }
        }
        return body()
    }

    /// A tar member path as the rootfs export writes it: relative, without `./` or a trailing `/`.
    static func normalize(_ path: String) -> String {
        path.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
    }

    /// `a/b/c` → `a`, `a/b`.
    private static func ancestors(of path: String) -> [String] {
        let components = path.split(separator: "/")
        guard components.count > 1 else { return [] }
        return (1..<components.count).map { components[..<$0].joined(separator: "/") }
    }
}
