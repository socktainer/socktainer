import ContainerizationEXT4

extension EXT4.EXT4Reader {
    /// True from a journaled mount until its clean unmount: after a crash, the newest changes
    /// may exist only in the journal, which this reader doesn't replay.
    var needsJournalRecovery: Bool {
        superBlock.featureIncompat & 0x4 != 0  // needs_recovery
    }

    /// The journal this image was formatted with, or nil when it has none. Rebuilding an
    /// image without passing this on would leave it unjournaled.
    var journalConfig: EXT4.JournalConfig? {
        guard superBlock.featureCompat & 0x4 != 0 else { return nil }  // has_journal

        let mode: EXT4.JournalConfig.JournalMode? =
            switch superBlock.defaultMountOpts & 0x60 {
            case 0x20: .journal
            case 0x40: .ordered
            case 0x60: .writeback
            default: nil
            }
        // s_jnl_blocks ends with the high and low words of the journal inode's size.
        let size = UInt64(superBlock.journalBlocks.15) << 32 | UInt64(superBlock.journalBlocks.16)
        return EXT4.JournalConfig(size: size == 0 ? nil : size, defaultMode: mode)
    }

    /// The formatter's `minDiskSize` for a rebuild that keeps the file size: the formatter adds
    /// the journal on top of it.
    func rebuildMinDiskSize(fileSize: UInt64, atLeast minimum: UInt64) -> UInt64 {
        max(fileSize - min(journalConfig?.size ?? 0, fileSize), minimum)
    }
}
