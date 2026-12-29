import Foundation
import XCTest

@testable import KromoraKit

/// KRMA-1317 (P2-05): thumbnail/index demand and mobile storage budgets.
///
/// The production Mac path already reuses the packed frame/index projections, admits only a
/// bounded visible window (plus one prefetch page), fences stale generations, and releases
/// decoded pixels outside the working set. These deterministic tests pin those properties at
/// generated 1k/10k-library scale, prove `ThumbnailStorageBudget` bounds clean-cache retention
/// in the packed store (least-recently-used live records, regenerable on demand, identity and
/// colour tags preserved), and show bounded scheduler queues never lose accepted visible
/// demand: overflow rejects or evicts only lower-priority speculative work, and demand is
/// re-admitted as slots free.
@MainActor
final class ThumbnailDemandBudgetTests: TempDirectoryTestCase {

    private actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            let parked = waiters
            waiters.removeAll()
            for waiter in parked { waiter.resume() }
        }
    }

    private actor Recorder {
        private(set) var values: [String] = []
        func record(_ value: String) { values.append(value) }
        var count: Int { values.count }
    }

    // MARK: Budget values

    func testMacBudgetPreservesPreP2ValuesAndMobileTiersStayWithinP0Ceilings() {
        XCTAssertEqual(ThumbnailStorageBudget.macOS.memoryCacheMaxEntries, 256)
        XCTAssertEqual(ThumbnailStorageBudget.macOS.memoryCacheMaxCostBytes, 32 * 1024 * 1024)
        XCTAssertEqual(ThumbnailStorageBudget.macOS.packedMaxLiveEntries, 0)
        XCTAssertEqual(ThumbnailStorageBudget.macOS.packedMaxLiveBytes, 0)
        XCTAssertFalse(ThumbnailStorageBudget.macOS.hasPackedCap)
        #if os(macOS)
            XCTAssertEqual(ThumbnailStorageBudget.platform, .macOS)
        #endif

        // P0-09 total cache ceilings per tier (docs/research/mobile-resource-budgets.md):
        // thumbnails share the ceiling with analysis/mask/render caches, so the thumbnail
        // allowances alone must fit inside it.
        let tiers: [(ramBytes: UInt64, cacheCeilingBytes: Int64)] = [
            (6 * 1024 * 1024 * 1024, 300 * 1024 * 1024),
            (8 * 1024 * 1024 * 1024, 500 * 1024 * 1024),
            (12 * 1024 * 1024 * 1024, 900 * 1024 * 1024),
            (16 * 1024 * 1024 * 1024, 900 * 1024 * 1024),
        ]
        var previous: ThumbnailStorageBudget?
        for (ramBytes, ceiling) in tiers {
            let budget = ThumbnailStorageBudget.mobile(physicalMemory: ramBytes)
            XCTAssertLessThanOrEqual(
                Int64(budget.memoryCacheMaxCostBytes) + budget.packedMaxLiveBytes, ceiling,
                "tier \(ramBytes) thumbnail allowances must fit the P0-09 cache ceiling")
            XCTAssertLessThanOrEqual(budget.memoryCacheMaxCostBytes, 32 * 1024 * 1024)
            XCTAssertTrue(budget.hasPackedCap)
            if let previous {
                XCTAssertLessThanOrEqual(
                    previous.memoryCacheMaxCostBytes, budget.memoryCacheMaxCostBytes)
                XCTAssertLessThanOrEqual(
                    previous.packedMaxLiveBytes, budget.packedMaxLiveBytes)
            }
            previous = budget
        }
        // Below the smallest tier, P0-09 assigns the 6 GB tier rather than a larger allowance.
        XCTAssertEqual(
            ThumbnailStorageBudget.mobile(physicalMemory: 4 * 1024 * 1024 * 1024),
            ThumbnailStorageBudget.mobile(physicalMemory: 6 * 1024 * 1024 * 1024))

        let clamped = ThumbnailStorageBudget(
            memoryCacheMaxEntries: -1, memoryCacheMaxCostBytes: -1,
            packedMaxLiveEntries: -1, packedMaxLiveBytes: -1)
        XCTAssertEqual(clamped.memoryCacheMaxEntries, 0)
        XCTAssertEqual(clamped.packedMaxLiveBytes, 0)
        XCTAssertFalse(clamped.exceedsPackedCap(liveEntries: 1_000_000, liveBytes: UInt64.max))
    }

    // MARK: Packed-store clean retention

    func testPackedRetentionEvictsLeastRecentlyUsedBeyondEntryCapAndRegenerates() async throws {
        let directory = tempDirectory.appendingPathComponent("retention-entries")
        let budget = ThumbnailStorageBudget(
            memoryCacheMaxEntries: 0, memoryCacheMaxCostBytes: 0,
            packedMaxLiveEntries: 4, packedMaxLiveBytes: 0)
        let store = ThumbnailFrameStore(directory: directory, storageBudget: budget)
        let identities = (0..<6).map { FrameFixtures.identity(content: "retention-\($0)") }
        for identity in identities {
            await store.enqueueWrite(
                try thumbnailFrame(identity: identity, kind: .originalThumbnail480))
        }
        await store.flush()
        let liveAfterEntryCapFlush = await store.liveEntryCount
        XCTAssertEqual(liveAfterEntryCapFlush, 4, "the entry cap must bind on flush")

        // The two oldest writes are clean misses; survivors keep asset identity, kind, and the
        // raster colour tag they were written with.
        for identity in identities[0..<2] {
            let hit = await store.read(.original, for: identity)
            XCTAssertNil(hit, "evicted frame for \(identity.assetID.raw) must be a clean miss")
        }
        for identity in identities[2...] {
            let storedHit = await store.read(.original, for: identity)
            let hit = try XCTUnwrap(storedHit)
            XCTAssertEqual(hit.frame.identity.assetID, identity.assetID)
            XCTAssertEqual(hit.frame.kind, .originalThumbnail480)
            XCTAssertEqual(hit.frame.metadata.rasterColorSpace, .sRGB)
        }

        // A read counts as use: touching the oldest survivor protects it when a fifth frame
        // lands, and the next-oldest is evicted instead.
        _ = await store.read(.original, for: identities[2])
        let extra = FrameFixtures.identity(content: "retention-extra")
        await store.enqueueWrite(try thumbnailFrame(identity: extra, kind: .originalThumbnail480))
        await store.flush()
        let liveAfterRecencyFlush = await store.liveEntryCount
        XCTAssertEqual(liveAfterRecencyFlush, 4)
        let protectedSurvivorHit = await store.read(.original, for: identities[2])
        XCTAssertNotNil(protectedSurvivorHit)
        let evictedAfterRecencyHit = await store.read(.original, for: identities[3])
        XCTAssertNil(evictedAfterRecencyHit)
        let newFrameHit = await store.read(.original, for: extra)
        XCTAssertNotNil(newFrameHit)

        // Eviction is lossless: re-writing the evicted frame (what regeneration from the package
        // original produces) makes it a hit again under the same stable key.
        let evicted = identities[0]
        await store.enqueueWrite(try thumbnailFrame(identity: evicted, kind: .originalThumbnail480))
        await store.flush()
        let regeneratedHit = await store.read(.original, for: evicted)
        let regenerated = try XCTUnwrap(regeneratedHit)
        XCTAssertEqual(regenerated.frame.identity.assetID, evicted.assetID)
    }

    func testPackedRetentionByteCapBoundsLiveBytes() async throws {
        let directory = tempDirectory.appendingPathComponent("retention-bytes")
        let store = ThumbnailFrameStore(
            directory: directory,
            storageBudget: ThumbnailStorageBudget(
                memoryCacheMaxEntries: 0, memoryCacheMaxCostBytes: 0,
                packedMaxLiveEntries: 0, packedMaxLiveBytes: 0))
        let identities = (0..<4).map { FrameFixtures.identity(content: "bytes-\($0)") }
        await store.enqueueWrite(
            try thumbnailFrame(identity: identities[0], kind: .originalThumbnail480))
        await store.flush()
        let singleFrameBytes = await store.livePackedByteCount
        XCTAssertGreaterThan(singleFrameBytes, 0)

        // Allow two frames' bytes (plus half a frame of envelope slack); a third must not stay live.
        let cap = Int64(singleFrameBytes * 2 + singleFrameBytes / 2)
        await store.updateStorageBudget(
            ThumbnailStorageBudget(
                memoryCacheMaxEntries: 0, memoryCacheMaxCostBytes: 0,
                packedMaxLiveEntries: 0, packedMaxLiveBytes: cap))
        for identity in identities[1...] {
            await store.enqueueWrite(
                try thumbnailFrame(identity: identity, kind: .originalThumbnail480))
        }
        await store.flush()
        let liveBytesAfterByteCap = await store.livePackedByteCount
        XCTAssertLessThanOrEqual(liveBytesAfterByteCap, UInt64(cap))
        let liveEntriesAfterByteCap = await store.liveEntryCount
        XCTAssertLessThanOrEqual(liveEntriesAfterByteCap, 3)
        let newestFrameHit = await store.read(.original, for: identities[3])
        XCTAssertNotNil(newestFrameHit)
    }

    func testTrimCleanCacheAppliesALaterBudget() async throws {
        let directory = tempDirectory.appendingPathComponent("retention-trim")
        let store = ThumbnailFrameStore(
            directory: directory,
            storageBudget: ThumbnailStorageBudget(
                memoryCacheMaxEntries: 0, memoryCacheMaxCostBytes: 0,
                packedMaxLiveEntries: 0, packedMaxLiveBytes: 0))
        let identities = (0..<6).map { FrameFixtures.identity(content: "trim-\($0)") }
        for identity in identities {
            await store.enqueueWrite(
                try thumbnailFrame(identity: identity, kind: .editedThumbnail480))
        }
        await store.flush()
        let liveBeforeTrim = await store.liveEntryCount
        XCTAssertEqual(liveBeforeTrim, 6)

        await store.updateStorageBudget(
            ThumbnailStorageBudget(
                memoryCacheMaxEntries: 0, memoryCacheMaxCostBytes: 0,
                packedMaxLiveEntries: 4, packedMaxLiveBytes: 0))
        let report = await store.trimCleanCache()
        XCTAssertEqual(report.evictedEntries, 2)
        XCTAssertEqual(report.liveEntriesAfter, 4)
        let liveAfterTrim = await store.liveEntryCount
        XCTAssertEqual(liveAfterTrim, 4)
        let budgetEvictedTotal = await store.budgetEvictedCount
        XCTAssertEqual(budgetEvictedTotal, 2)
        let trimmedOldestHit = await store.read(.edited, for: identities[0])
        XCTAssertNil(trimmedOldestHit)
        let newestSurvivorHit = await store.read(.edited, for: identities[5])
        XCTAssertNotNil(newestSurvivorHit)
    }

    func testUncappedAccessTrackingIsBoundedAndKeepsRecentOrder() async throws {
        let directory = tempDirectory.appendingPathComponent("retention-uncapped-tracking")
        let store = ThumbnailFrameStore(
            directory: directory,
            storageBudget: ThumbnailStorageBudget(
                memoryCacheMaxEntries: 0, memoryCacheMaxCostBytes: 0,
                packedMaxLiveEntries: 0, packedMaxLiveBytes: 0),
            uncappedAccessCapacity: 2)
        let identities = (0..<8).map { FrameFixtures.identity(content: "uncapped-\($0)") }
        for identity in identities {
            await store.enqueueWrite(
                try thumbnailFrame(identity: identity, kind: .editedThumbnail480))
            let tracked = await store.trackedAccessKeyCount
            XCTAssertLessThanOrEqual(tracked, 4)
        }
        await store.flush()

        await store.updateStorageBudget(
            ThumbnailStorageBudget(
                memoryCacheMaxEntries: 0, memoryCacheMaxCostBytes: 0,
                packedMaxLiveEntries: 2, packedMaxLiveBytes: 0))
        _ = await store.trimCleanCache()
        for identity in identities[6...] {
            let hit = await store.read(.edited, for: identity)
            XCTAssertNotNil(hit)
        }
        let liveEntries = await store.liveEntryCount
        XCTAssertEqual(liveEntries, 2)
    }

    func testTrimExemptsRecordsStillPendingAWrite() async throws {
        let directory = tempDirectory.appendingPathComponent("retention-pending")
        let store = ThumbnailFrameStore(
            directory: directory,
            storageBudget: ThumbnailStorageBudget(
                memoryCacheMaxEntries: 0, memoryCacheMaxCostBytes: 0,
                packedMaxLiveEntries: 0, packedMaxLiveBytes: 0))
        let identities = (0..<3).map { FrameFixtures.identity(content: "pending-\($0)") }
        await store.enqueueWrite(
            try thumbnailFrame(identity: identities[2], kind: .editedThumbnail480))
        await store.flush()
        let liveAfterFirstFlush = await store.liveEntryCount
        XCTAssertEqual(liveAfterFirstFlush, 1)

        // A replacement for the live key waits pending; a byte budget no live record fits must
        // not drop it, because pending writes are bounded separately and have not landed yet.
        let replacement = try thumbnailFrame(identity: identities[2], kind: .editedThumbnail480)
        await store.enqueueWrite(replacement)
        await store.updateStorageBudget(
            ThumbnailStorageBudget(
                memoryCacheMaxEntries: 0, memoryCacheMaxCostBytes: 0,
                packedMaxLiveEntries: 10, packedMaxLiveBytes: 1))
        _ = await store.trimCleanCache()
        let pendingCount = await store.pendingWriteCount
        XCTAssertEqual(pendingCount, 1)
        let pendingHit = await store.read(.edited, for: identities[2])
        XCTAssertEqual(pendingHit?.frame.rasterData, replacement.rasterData)
    }

    // MARK: Visible-first demand at library scale

    func testVisibleFirstDemandIsBoundedAndCompletesAt1KAnd10K() async throws {
        for count in [1_000, 10_000] {
            try await runDemandScenario(count: count)
        }
    }

    private func runDemandScenario(count: Int) async throws {
        let scheduler = ImageWorkScheduler()
        let gate = Gate()
        let recorder = Recorder()
        let provider: ImageCollection.OriginalThumbnailProvider = { _, _, _, identity, _, _, _ in
            await recorder.record(identity.assetID.raw)
            await gate.wait()
            return Fixtures.placeholderCGImage(width: 8, height: 8)
        }
        let collection = ImageCollection(
            scheduler: scheduler, originalThumbnailProvider: provider)
        let (items, _, identities) = makePortableItems(count: count)
        collection.items = items
        let visibleStart = count / 2
        let visibleIndices = Array(visibleStart..<(visibleStart + 30))
        let visibleIDs = visibleIndices.map { items[$0].id }
        let visibleAssets = Set(
            visibleIndices.map { items[$0].asset.source.portableIdentity.assetID.raw })
        // beginThumbnailDemand prepares the selection-adjacent window (selectedIndex 0).
        let adjacentAssets = Set(identities[0..<3].map(\.assetID.raw))

        collection.beginThumbnailDemand()
        collection.requestVisibleThumbnails(for: visibleIDs)

        // Only adjacent + visible decodes may start, and never more than the thumbnail lane admits.
        let maxConcurrent = ImageWorkScheduler.Configuration.default.maxConcurrentThumbnails
        try await waitUntil("the first thumbnail decodes to start at \(count)") {
            await recorder.count >= maxConcurrent
        }
        let startedDecodeCount = await recorder.count
        XCTAssertEqual(startedDecodeCount, maxConcurrent)
        for started in await recorder.values {
            XCTAssertTrue(
                visibleAssets.contains(started) || adjacentAssets.contains(started),
                "decode for \(started) started outside the demanded window at \(count)")
        }

        // Flood speculative background demand while decodes are gated: the queue must stay at its
        // cap and admitted visible work must be retained ahead of it.
        let floodIDs = items[..<200].map(\.id).filter { !visibleIDs.contains($0) }
        for id in floodIDs {
            collection.requestThumbnail(
                for: id, priority: .background, requestsEditedThumbnail: false)
        }
        XCTAssertLessThanOrEqual(
            scheduler.pendingThumbnailCount,
            ImageWorkScheduler.Configuration.default.maxQueuedThumbnails)
        XCTAssertLessThanOrEqual(
            scheduler.peakQueuedThumbnailCount,
            ImageWorkScheduler.Configuration.default.maxQueuedThumbnails)

        await gate.open()
        try await waitUntil("every visible thumbnail to land at \(count)") {
            visibleIDs.allSatisfy { id in
                guard let index = collection.itemIndex(for: id) else { return false }
                return collection.items[index].thumbnail != nil
            }
        }
        try await waitUntil("the scheduler to drain at \(count)") { scheduler.isIdle }

        // Demand, not library size, bounded the decode work.
        let totalDecodeCount = await recorder.count
        XCTAssertLessThan(totalDecodeCount, count)
        let totalDecodeCountAfterVisible = await recorder.count
        XCTAssertGreaterThan(totalDecodeCountAfterVisible, visibleIDs.count)

        // Clean reclamation: leaving the working set releases the decoded pixels, and a later
        // explicit request regenerates the same asset's thumbnail.
        for id in visibleIDs { collection.releaseThumbnail(for: id) }
        for index in visibleIndices {
            XCTAssertNil(items[index].thumbnail, "released pixels must be reclaimable at \(count)")
        }
        let callsBefore = await recorder.count
        collection.requestThumbnail(
            for: visibleIDs[0], priority: .visibleGrid, requestsEditedThumbnail: false)
        try await waitUntil("the released visible thumbnail to regenerate at \(count)") {
            items[visibleStart].thumbnail != nil
        }
        let decodeCountAfterRegenerationRequest = await recorder.count
        XCTAssertGreaterThan(decodeCountAfterRegenerationRequest, callsBefore)
        await collection.shutdown()
    }

    // MARK: Packed projections paint the visible window without source decodes

    func testPackedFramesPaintVisibleWindowWithoutSourceDecode() async throws {
        let count = 1_000
        let (items, _, _) = makePortableItems(count: count)
        let directory = tempDirectory.appendingPathComponent("packed-visible")
        let store = ThumbnailFrameStore(
            directory: directory,
            storageBudget: ThumbnailStorageBudget(
                memoryCacheMaxEntries: 0, memoryCacheMaxCostBytes: 0,
                packedMaxLiveEntries: 0, packedMaxLiveBytes: 0))
        let visibleStart = 500
        let visibleIndices = Array(visibleStart..<(visibleStart + 30))
        for index in visibleIndices {
            await store.enqueueWrite(
                try originalFrame(identity: items[index].asset.source.portableIdentity))
        }
        await store.flush()
        let recorder = Recorder()
        let provider: ImageCollection.OriginalThumbnailProvider = { _, _, _, identity, _, _, _ in
            await recorder.record(identity.assetID.raw)
            return Fixtures.placeholderCGImage(width: 8, height: 8)
        }
        let collection = ImageCollection(originalThumbnailProvider: provider)
        collection.thumbnailFrameStore = store
        collection.items = items
        collection.beginThumbnailDemand()
        collection.requestVisibleThumbnails(for: visibleIndices.map { items[$0].id })

        try await waitUntil("packed frames to paint the visible window") {
            visibleIndices.allSatisfy { items[$0].thumbnail != nil }
        }
        // Painted pixels are the packed 64x48 rasters, not the provider's 8x8 placeholders, and
        // no visible asset was decoded from source.
        for index in visibleIndices {
            let thumbnail = try XCTUnwrap(items[index].thumbnail)
            XCTAssertEqual(thumbnail.width, 64)
            XCTAssertEqual(thumbnail.height, 48)
        }
        let visibleAssets = Set(
            visibleIndices.map { items[$0].asset.source.portableIdentity.assetID.raw })
        for started in await recorder.values {
            XCTAssertFalse(
                visibleAssets.contains(started), "visible asset \(started) was decoded from source")
        }
        await collection.shutdown()
    }

    // MARK: Stale results never paint

    func testStaleThumbnailResultIsRejectedAfterWindowReload() async throws {
        let gate = Gate()
        let recorder = Recorder()
        let provider: ImageCollection.OriginalThumbnailProvider = { _, _, _, identity, _, _, _ in
            await recorder.record(identity.assetID.raw)
            await gate.wait()
            return Fixtures.placeholderCGImage(width: 8, height: 8)
        }
        let collection = ImageCollection(originalThumbnailProvider: provider)
        let (items, assets, identities) = makePortableItems(count: 10)
        collection.items = items
        collection.beginThumbnailDemand()
        let targetID = items[5].id
        let targetAsset = identities[5].assetID.raw
        collection.requestThumbnail(for: targetID, requestsEditedThumbnail: false)
        try await waitUntil("the gated decode to start") {
            await recorder.values.contains(targetAsset)
        }

        // Reload replaces every cell and cancels the in-flight generation. The gated result
        // completing afterwards belongs to the old generation and old cell objects.
        collection.loadPortableWindow(
            assets: assets, totalCount: assets.count, pageIndex: 0,
            pageSize: assets.count, query: .all)
        let reloaded = try XCTUnwrap(collection.items.first { $0.id == targetID })
        XCTAssertNil(reloaded.thumbnail)

        await gate.open()
        try await waitUntil("the reloaded demand to land") { reloaded.thumbnail != nil }
        XCTAssertNil(items[5].thumbnail, "the stale completion must not paint the replaced cell")
        XCTAssertEqual(reloaded.id, targetID)
        await collection.shutdown()
    }

    // MARK: Helpers

    private func makePortableItems(count: Int) -> (
        items: [ImageCollection.Item], assets: [PhotoAsset], identities: [PortablePhotoIdentity]
    ) {
        var items: [ImageCollection.Item] = []
        var assets: [PhotoAsset] = []
        var identities: [PortablePhotoIdentity] = []
        items.reserveCapacity(count)
        for index in 0..<count {
            let assetID = PortablePhotoAssetID()
            let identity = FrameFixtures.identity(asset: assetID, content: "scale-\(index)")
            let source = PhotoAssetSource(
                data: Data([UInt8(index & 0xff)]),
                id: PhotoAssetID(rawValue: "portable:\(assetID.raw)"),
                fingerprint: PhotoSourceFingerprint(
                    byteCount: 1, modificationDate: nil,
                    resourceIdentifier: assetID.raw, sampleDigest: assetID.raw),
                portableIdentity: identity)
            let asset = PhotoAsset(
                source: source, filename: "photo-\(index).jpg", fileType: "jpg")
            assets.append(asset)
            identities.append(identity)
            items.append(ImageCollection.Item(asset: asset))
        }
        return (items, assets, identities)
    }

    private func thumbnailFrame(
        identity: PortablePhotoIdentity, kind: PresentationFrameKind
    ) throws -> PresentationFrame {
        let base = try FrameFixtures.frame(identity: identity)
        let baseMetadata = base.metadata
        let metadata = PresentationFrameMetadata(
            identity: baseMetadata.identity,
            kind: kind,
            signature: baseMetadata.signature,
            geometry: baseMetadata.geometry,
            rasterColorSpace: baseMetadata.rasterColorSpace,
            perceptualDigest: baseMetadata.perceptualDigest,
            presentedAt: baseMetadata.presentedAt,
            pixelWidth: baseMetadata.pixelWidth,
            pixelHeight: baseMetadata.pixelHeight
        )
        return PresentationFrame(metadata: metadata, rasterData: base.rasterData)
    }

    private func originalFrame(identity: PortablePhotoIdentity) throws -> PresentationFrame {
        PresentationFrame(
            metadata: FrameFixtures.metadata(
                identity: identity,
                edit: OriginalThumbnailSignature.editHash,
                kind: .originalThumbnail480,
                width: 64, height: 48),
            rasterData: try FrameFixtures.jpeg(width: 64, height: 48))
    }

    private func waitUntil(
        _ description: String, timeout: Duration = .seconds(10),
        condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(description)")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
