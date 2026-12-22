import Foundation

/// Provisional per-platform storage budgets for thumbnail caches (P2-05 / KRMA-1317).
///
/// The mobile tiers come from the P0-09 device-tier budgets
/// (`docs/research/mobile-resource-budgets.md`): thumbnail caches are one class inside the
/// per-tier total cache ceiling (300 MiB on the 6 GB tier, 500 MiB at 8 GB, 900 MiB at 12 GB+),
/// shared with analysis, mask, and render caches, so the packed-thumbnail cap below stays well
/// under the ceiling. Every value is a hypothesis for B5-02/B5-03 device measurement, not a
/// measurement; raise them only with that evidence.
///
/// macOS keeps the values that predate this type (256 entries / 32 MiB in-memory, packed store
/// unbounded on disk), so Mac behavior is unchanged. A zero packed cap means unbounded.
struct ThumbnailStorageBudget: Sendable, Equatable {
    var memoryCacheMaxEntries: Int
    var memoryCacheMaxCostBytes: Int
    /// Live packed-frame records retained on disk. Zero means unbounded.
    var packedMaxLiveEntries: Int
    /// Bytes addressed by the live packed index. Pack files may briefly hold more until
    /// maintenance compaction reclaims the unaddressed bytes. Zero means unbounded.
    var packedMaxLiveBytes: Int64

    init(
        memoryCacheMaxEntries: Int,
        memoryCacheMaxCostBytes: Int,
        packedMaxLiveEntries: Int,
        packedMaxLiveBytes: Int64
    ) {
        self.memoryCacheMaxEntries = max(0, memoryCacheMaxEntries)
        self.memoryCacheMaxCostBytes = max(0, memoryCacheMaxCostBytes)
        self.packedMaxLiveEntries = max(0, packedMaxLiveEntries)
        self.packedMaxLiveBytes = max(0, packedMaxLiveBytes)
    }

    /// The budget that predates P2-05, retained verbatim on macOS.
    static let macOS = Self(
        memoryCacheMaxEntries: 256,
        memoryCacheMaxCostBytes: 32 * 1024 * 1024,
        packedMaxLiveEntries: 0,
        packedMaxLiveBytes: 0
    )

    /// The budget for this process's platform and physical memory.
    static var platform: Self {
        #if os(iOS)
            mobile(physicalMemory: ProcessInfo.processInfo.physicalMemory)
        #else
            .macOS
        #endif
    }

    /// iOS tier selected from physical RAM, per P0-09. Devices below 6 GB use the 6 GB tier and
    /// rely on the caps binding earlier, never on a larger one.
    static func mobile(physicalMemory: UInt64) -> Self {
        if physicalMemory >= 12 * 1024 * 1024 * 1024 {
            Self(
                memoryCacheMaxEntries: 192, memoryCacheMaxCostBytes: 24 * 1024 * 1024,
                packedMaxLiveEntries: 4_000, packedMaxLiveBytes: 192 * 1024 * 1024
            )
        } else if physicalMemory >= 8 * 1024 * 1024 * 1024 {
            Self(
                memoryCacheMaxEntries: 128, memoryCacheMaxCostBytes: 16 * 1024 * 1024,
                packedMaxLiveEntries: 3_000, packedMaxLiveBytes: 128 * 1024 * 1024
            )
        } else {
            Self(
                memoryCacheMaxEntries: 96, memoryCacheMaxCostBytes: 12 * 1024 * 1024,
                packedMaxLiveEntries: 2_000, packedMaxLiveBytes: 96 * 1024 * 1024
            )
        }
    }

    var hasPackedCap: Bool { packedMaxLiveEntries > 0 || packedMaxLiveBytes > 0 }

    func exceedsPackedCap(liveEntries: Int, liveBytes: UInt64) -> Bool {
        if packedMaxLiveEntries > 0, liveEntries > packedMaxLiveEntries { return true }
        if packedMaxLiveBytes > 0, liveBytes > UInt64(packedMaxLiveBytes) { return true }
        return false
    }
}
