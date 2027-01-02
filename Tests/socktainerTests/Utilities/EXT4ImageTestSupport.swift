import ContainerizationEXT4
import Foundation
import SystemPackage

/// Sets the superblock's `needs_recovery`, which a mounted image carries until a clean unmount.
func markJournalUnreplayed(_ image: URL) throws {
    let incompatFeatures = try EXT4.EXT4Reader(blockDevice: FilePath(image.path)).superBlock.featureIncompat
    let handle = try FileHandle(forUpdating: image)
    defer { try? handle.close() }
    try handle.seek(toOffset: 1024 + 0x60)  // superblock, s_feature_incompat
    try handle.write(contentsOf: withUnsafeBytes(of: (incompatFeatures | 0x4).littleEndian) { Data($0) })
}

/// What a rebuild of an ext4 image has to leave as it was, read straight from the superblock.
struct EXT4ImageLayout: Equatable {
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
