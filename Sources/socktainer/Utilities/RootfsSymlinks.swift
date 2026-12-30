import ContainerizationArchive
import ContainerizationEXT4
import Foundation
import SystemPackage

/// Follows the symlinks of an ext4 rootfs read from the host, the way the guest would.
///
/// `EXT4.Formatter` does not follow them: an entry written below a symlink is lost.
struct RootfsSymlinks {
    private let rootfs: URL
    private let reader: EXT4.EXT4Reader
    /// Paths an upload has replaced so far, with the target of those that are now symlinks.
    private var replaced: [String: String?] = [:]

    init(rootfs: URL, reader: EXT4.EXT4Reader) {
        self.rootfs = rootfs
        self.reader = reader
    }

    /// `path` with every symlink followed, the last component included.
    func resolve(_ path: String) throws -> String {
        do {
            return "/"
                + (try StagedCopyArchive.resolve(path) { component in
                    if let replacement = replaced["/" + component] { return replacement }
                    return try target(of: "/" + component)
                })
        } catch ArchiveUtilityError.archiveWriteFailed(let reason) {
            throw ClientArchiveError.operationFailed(message: reason)
        }
    }

    /// Where an uploaded entry lands, after the entries placed before it. A directory merges
    /// into the one a symlink points to; anything else replaces the symlink itself.
    mutating func place(_ entry: WriteEntry, at path: String) throws -> String {
        guard entry.fileType != .directory else { return try resolve(path) }
        let parent = try resolve((path as NSString).deletingLastPathComponent)
        let landing = (parent as NSString).appendingPathComponent((path as NSString).lastPathComponent)
        replaced.updateValue(entry.fileType == .symbolicLink ? entry.symlinkTarget : nil, forKey: landing)
        return landing
    }

    /// The target of the symlink at `path`; nil when there is no symlink there.
    func target(of path: String) throws -> String? {
        guard let inode = try? reader.stat(FilePath(path), followSymlinks: false).inode, inode.isSymlink else {
            return nil
        }
        let bytes = inode.size < Self.inodeCapacity ? inode.blockBytes.prefix(Int(inode.size)) : try blockContents(of: inode)
        guard let target = String(bytes: bytes, encoding: .utf8), !target.isEmpty, !target.contains("\0") else {
            throw ClientArchiveError.operationFailed(message: "cannot read the target of the symlink \(path)")
        }
        return target
    }

    /// ext4 stores a shorter target in the inode itself, and a longer one in a single block.
    private static let inodeCapacity = 60
    private static let extentHeaderMagic: UInt16 = 0xF30A

    /// `EXT4Reader` offers no way to read a symlink's block: `readFile` accepts regular files only.
    private func blockContents(of inode: EXT4.Inode) throws -> Data {
        let extents = inode.blockBytes
        func field<T: FixedWidthInteger>(at offset: Int, as type: T.Type) -> T {
            extents.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
        }
        let magic = field(at: 0, as: UInt16.self)
        let depth = field(at: 6, as: UInt16.self)
        let blockSize = UInt64(reader.superBlock.blockSize)
        guard magic == Self.extentHeaderMagic, depth == 0, UInt64(inode.size) <= blockSize else { return Data() }
        let block = UInt64(field(at: 18, as: UInt16.self)) << 32 | UInt64(field(at: 20, as: UInt32.self))

        let handle = try FileHandle(forReadingFrom: rootfs)
        defer { try? handle.close() }
        try handle.seek(toOffset: block * blockSize)
        let contents = try handle.read(upToCount: Int(inode.size)) ?? Data()
        return contents.count == Int(inode.size) ? contents : Data()
    }
}

extension EXT4.Inode {
    fileprivate var blockBytes: Data {
        withUnsafeBytes(of: block) { Data($0) }
    }
}
