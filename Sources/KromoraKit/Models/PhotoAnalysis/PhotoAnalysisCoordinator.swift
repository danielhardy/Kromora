import Foundation
import os

/// The amount of photo understanding a caller is willing to request.
///
/// The coordinator keeps the level-to-stage mapping in one registry. Adding a later analysis
/// stage therefore changes that registry rather than changing the request and de-duplication
/// machinery.
enum PhotoAnalysisLevel: Sendable, Equatable, Hashable {
    case fast
    case standard
    case detailed
}

/// One optional mask stage in a full analysis request.
struct PhotoAnalysisStage: Sendable, Equatable, Hashable {
    let kind: SemanticMaskKind
    let quality: MaskQuality

    init(kind: SemanticMaskKind, quality: MaskQuality) {
        self.kind = kind
        self.quality = quality
    }
}

/// Coordinates source analysis for all consumers of photo intelligence.
///
/// The actor owns only transient in-flight work. Mask pixels remain in `MaskStore`, and the
/// persistent scalar analysis cache belongs to LUMO-196. A direct mask request consequently does
/// not create a `PhotoAnalysis` or pay for unrelated analysis stages.
actor PhotoAnalysisCoordinator {
    private struct AnalysisRequestKey: Hashable, Sendable {
        let identity: PortablePhotoIdentity
        let level: PhotoAnalysisLevel
    }

    private struct MaskRequestKey: Hashable, Sendable {
        let identity: PortablePhotoIdentity
        let kind: SemanticMaskKind
        let quality: MaskQuality
    }

    private let maskProvider: any SemanticMaskProviding
    let maskStore: MaskStore
    private let assembler: PhotoAnalysisAssembler
    private let cache: PhotoAnalysisCache
    /// Optional Vision scene labels used as scene evidence. Classification failures yield
    /// `nil` and only reduce scene confidence; they never fail the analysis.
    private let sceneClassifier: any SceneClassifierProviding
    private let stages: [PhotoAnalysisLevel: [PhotoAnalysisStage]]
    /// Wall clock for stage-failure backoff; injectable so tests do not sleep.
    private let now: @Sendable () -> Date

    /// `waiters` is the count of callers currently attached to `task`. The shared task is only
    /// cancelled once every attached waiter has cancelled — otherwise cancelling one of several
    /// concurrent callers (e.g. a thumbnail prefetch scrolled off-screen) would cancel the work
    /// out from under an unrelated caller (e.g. the editor) sharing the same in-flight request.
    private struct InFlightEntry<Value: Sendable> {
        let task: Task<Value, Error>
        var waiters: Int
    }

    private var inFlightAnalyses: [AnalysisRequestKey: InFlightEntry<PhotoAnalysis>] = [:]
    private var inFlightMasks: [MaskRequestKey: InFlightEntry<RegionMask>] = [:]
    private var isShutdown = false
    private var maintenanceTask: Task<Void, Never>?
    private var hasRunStartupMaintenance = false

    nonisolated private static let cacheLog = Logger(
        subsystem: "com.kromora.app", category: "photo-analysis-cache")

    init(
        engine: any RenderEngining = RenderEngine.shared,
        maskStore: MaskStore = MaskStore(),
        cache: PhotoAnalysisCache = PhotoAnalysisCache(),
        maskProvider: (any SemanticMaskProviding)? = nil,
        sceneClassifier: (any SceneClassifierProviding)? = nil,
        stages: [PhotoAnalysisLevel: [PhotoAnalysisStage]]? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.now = now
        self.maskStore = maskStore
        self.maskProvider = maskProvider ?? VisionSemanticMaskProvider(store: maskStore)
        self.sceneClassifier = sceneClassifier ?? VisionSceneClassifier()
        self.cache = cache
        self.assembler = PhotoAnalysisAssembler(
            globalToneAnalyzer: GlobalToneAnalyzer(engine: engine),
            maskedToneAnalyzer: MaskedToneAnalyzer(engine: engine, store: maskStore)
        )
        self.stages = stages ?? Self.defaultStages
    }

    /// Cancel shared analysis and mask work and wait for providers to quiesce. A caller that is
    /// deleting a test fixture must not rely on waiter cancellation alone: another consumer may
    /// still be attached to the same shared task.
    func shutdown() async {
        guard !isShutdown else { return }
        isShutdown = true
        let analysisTasks: [Task<PhotoAnalysis, Error>] = inFlightAnalyses.values.map { $0.task }
        let maskTasks: [Task<RegionMask, Error>] = inFlightMasks.values.map { $0.task }
        maintenanceTask?.cancel()
        for task in analysisTasks {
            task.cancel()
        }
        for task in maskTasks {
            task.cancel()
        }
        for task in analysisTasks {
            _ = try? await task.value
        }
        for task in maskTasks {
            _ = try? await task.value
        }
        await maintenanceTask?.value
        maintenanceTask = nil
        inFlightAnalyses.removeAll()
        inFlightMasks.removeAll()
    }

    /// Starts one low-priority trim of the analysis and mask caches: once for the first request
    /// of a session, then whenever enough has been written since the last trim to matter. A
    /// repeated export-quality masking session therefore plateaus at the cache budget instead of
    /// waiting for the next launch. The trim yields between asset directories and never touches
    /// the library package.
    private func scheduleMaintenanceIfNeeded() async {
        guard !isShutdown else { return }
        let due: Bool
        if hasRunStartupMaintenance {
            let masksDue = await maskStore.isTrimDue()
            let analysisDue = await cache.isTrimDue()
            due = masksDue || analysisDue
        } else {
            due = true
        }
        guard due, maintenanceTask == nil, !isShutdown else { return }
        hasRunStartupMaintenance = true
        maintenanceTask = Task(priority: .background) { [cache, maskStore, weak self] in
            _ = try? await cache.trim()
            _ = try? await maskStore.trim()
            await self?.maintenanceFinished()
        }
    }

    private func maintenanceFinished() {
        maintenanceTask = nil
    }

    /// Waits for any scheduled cache maintenance; used by tests and orderly teardown.
    func waitForCacheMaintenance() async {
        await maintenanceTask?.value
    }

    /// Analyze one source at the requested level. Concurrent identical requests await one task.
    ///
    /// A stored result satisfies the request only when its persisted stage coverage accounts for
    /// every stage of `level`; otherwise just the missing stages run and are merged into the stored
    /// result. Work for one source is serialized across levels, so the read-merge-write of the
    /// stored entry never races a request for another level.
    func analyze(
        assetID: PhotoAssetID,
        source: ImageSource,
        level: PhotoAnalysisLevel
    ) async throws -> PhotoAnalysis {
        guard !isShutdown else { throw CancellationError() }
        try Task.checkCancellation()
        let key = AnalysisRequestKey(
            identity: source.cacheIdentity,
            level: level
        )

        let cacheKey = AnalysisCacheKey(
            identity: key.identity,
            analysisVersion: .current
        )
        let required = stages[level, default: []]

        while true {
            try Task.checkCancellation()
            do {
                if let entry = try await cache.entry(for: cacheKey),
                   let coverage = entry.coverage {
                    if coverage.missingStages(in: required, now: now()).isEmpty {
                        KromoraObservability.event(
                            .cacheHit, source: source, maskQuality: .analysis,
                            detail: "photoAnalysis"
                        )
                        return entry.analysis
                    }
                    KromoraObservability.event(
                        .cacheMiss, source: source, maskQuality: .analysis,
                        detail: "photoAnalysisPartial"
                    )
                } else {
                    KromoraObservability.event(
                        .cacheMiss, source: source, maskQuality: .analysis, detail: "photoAnalysis"
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A damaged or unavailable cache must never prevent Tier 0 analysis.
            }

            let task: Task<PhotoAnalysis, Error>
            if let existing = inFlightAnalyses[key] {
                task = existing.task
                inFlightAnalyses[key]?.waiters += 1
            } else if let other = inFlightAnalysis(forIdentity: key.identity, otherThan: level) {
                // Another level is reading and rewriting this source's stored entry. Let it
                // finish, then re-evaluate: it may have covered this level already.
                _ = try? await other.value
                continue
            } else {
                task = Task { [self] in
                    do {
                        let result = try await performAnalysis(
                            assetID: assetID, source: source, level: level, cacheKey: cacheKey
                        )
                        inFlightAnalyses.removeValue(forKey: key)
                        await scheduleMaintenanceIfNeeded()
                        return result
                    } catch {
                        inFlightAnalyses.removeValue(forKey: key)
                        throw error
                    }
                }
                inFlightAnalyses[key] = InFlightEntry(task: task, waiters: 1)
            }

            let result = try await sharedValue(of: task) { [self] in
                await analysisWaiterCancelled(key)
            }
            try Task.checkCancellation()
            return result
        }
    }

    private func inFlightAnalysis(
        forIdentity identity: PortablePhotoIdentity, otherThan level: PhotoAnalysisLevel
    ) -> Task<PhotoAnalysis, Error>? {
        inFlightAnalyses.first { $0.key.identity == identity && $0.key.level != level }?.value.task
    }

    /// Request one semantic mask without assembling a full `PhotoAnalysis`.
    ///
    /// The provider owns the durable `MaskStore` lookup. The coordinator adds the in-memory
    /// request de-duplication layer, so simultaneous callers do not enter Vision more than once.
    func mask(
        assetID: PhotoAssetID,
        source: ImageSource,
        kind: SemanticMaskKind,
        quality: MaskQuality
    ) async throws -> RegionMask {
        guard !isShutdown else { throw CancellationError() }
        try Task.checkCancellation()
        let key = MaskRequestKey(
            identity: source.cacheIdentity,
            kind: kind,
            quality: quality
        )

        let task: Task<RegionMask, Error>
        if let existing = inFlightMasks[key] {
            task = existing.task
            inFlightMasks[key]?.waiters += 1
        } else {
            task = Task { [self] in
                do {
                    let result = try await performMask(
                        assetID: assetID, source: source, kind: kind, quality: quality
                    )
                    inFlightMasks.removeValue(forKey: key)
                    await scheduleMaintenanceIfNeeded()
                    return result
                } catch {
                    inFlightMasks.removeValue(forKey: key)
                    throw error
                }
            }
            inFlightMasks[key] = InFlightEntry(task: task, waiters: 1)
        }

        let result = try await sharedValue(of: task) { [self] in
            await maskWaiterCancelled(key)
        }
        try Task.checkCancellation()
        return result
    }

    /// Read a cached/provider-produced payload without exposing MaskStore to UI consumers. Pixel
    /// access remains behind the coordinator boundary, just like mask production itself.
    func pixels(for reference: RegionMaskReference) async -> NormalizedMask? {
        await maskStore.pixels(for: reference)
    }

    /// Deletes an asset's rebuildable analysis and mask entries once its library removal has
    /// committed, and fences the asset so pending analysis cannot write them back.
    ///
    /// Best effort: each store is attempted on its own, and a failure is logged rather than thrown.
    /// These entries can always be regenerated, so their cleanup must neither decide whether a
    /// removal happens nor stop the other store from being cleaned.
    func removeCaches(for assetID: PortablePhotoAssetID) async {
        do {
            try await cache.remove(for: assetID)
        } catch {
            Self.cacheLog.error("Could not remove cached analysis: \(error, privacy: .private)")
        }
        do {
            try await maskStore.remove(for: assetID)
        } catch {
            Self.cacheLog.error("Could not remove cached masks: \(error, privacy: .private)")
        }
    }

    /// Explicitly establish the face/foreground signals the person gate requires.
    ///
    /// The person gate is deliberately cache-only so speculative callers (Info panel prefetch,
    /// analysis stages) never pay for detection on a landscape. But that turns a cold mask store
    /// into a trap: `analyze()` can short-circuit on the disk analysis cache without repopulating
    /// the mask store, after which person resolution fails permanently. User-driven paths
    /// (creation, overlay recovery, retry) must call this first: it resolves face and
    /// foregroundInstance(0) directly — cheap cache hits when warm, Vision-backed computation
    /// when cold — swallowing individual failures so one missing signal never blocks the other.
    func preparePersonSignals(
        assetID: PhotoAssetID, source: ImageSource, quality: MaskQuality
    ) async {
        _ = try? await mask(assetID: assetID, source: source, kind: .face, quality: quality)
        _ = try? await mask(
            assetID: assetID, source: source, kind: .foregroundInstance(0), quality: quality
        )
    }

    /// Compose an inverted mask through the coordinator's shared store. Keeping this operation on
    /// the coordinator gives interactive consumers the same RegionMask-producing seam as semantic
    /// generation, rather than asking a view to manufacture a second mask representation from its
    /// preview pixels.
    func invertedMask(_ region: RegionMask) async throws -> RegionMask {
        try await MaskOperations.invert(region, using: maskStore)
    }

    // MARK: - Pipeline

    private func performAnalysis(
        assetID: PhotoAssetID,
        source: ImageSource,
        level: PhotoAnalysisLevel,
        cacheKey: AnalysisCacheKey
    ) async throws -> PhotoAnalysis {
        try Task.checkCancellation()
        let clock = ContinuousClock()
        let totalStart = clock.now
        var totalInterval = KromoraObservability.begin(
            .analysisTotal, source: source, maskQuality: .analysis
        )
        defer { totalInterval.end() }

        let preparationStart = clock.now
        var preparationInterval = KromoraObservability.begin(
            .analysisImagePreparation, source: source, maskQuality: .analysis
        )
        let image = try AnalysisImageFactory.make(from: source, assetID: assetID)
        preparationInterval.end()
        var timings = AnalysisTimings(
            imagePreparation: preparationStart.duration(to: clock.now)
        )

        // The authoritative read: the caller's cache check may predate a task that has since
        // finished for this source. Only an entry that records its coverage can be extended.
        let stored: PhotoAnalysisCacheEntry?
        do {
            stored = try await cache.entry(for: cacheKey)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            stored = nil
        }
        let retained = stored.flatMap { $0.coverage == nil ? nil : $0.analysis }
        var coverage = stored?.coverage ?? .empty
        let missing = coverage.missingStages(in: stages[level, default: []], now: now())
        if let retained, missing.isEmpty { return retained }

        var masks: [RegionMask] = []
        masks.reserveCapacity(missing.count)

        for stage in missing {
            try Task.checkCancellation()
            let stageStart = clock.now
            do {
                // Background is a coordinator-owned complement of the foreground union. Keep
                // this stage on that composition path instead of handing `.background` to the
                // Vision provider, which deliberately exposes only its source masks.
                let result: RegionMask
                if stage.kind == .background {
                    result = try await performMask(
                        assetID: assetID, source: source, kind: stage.kind, quality: stage.quality
                    )
                } else {
                    result = try await performMask(
                        image: image, kind: stage.kind, quality: stage.quality
                    )
                }
                try Task.checkCancellation()
                masks.append(result)
                coverage.recordProduced(stage)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Mask stages are optional. PhotoAnalysisAssembler still requires Tier 0 and
                // records the successfully populated mask tiers in its quality value. The
                // failure is recorded so a transient error is retried after a backoff, while a
                // deterministic "nothing there" answer is not asked again on every request.
                coverage.recordFailure(stage, error: error, at: now())
                timings = timings.adding(
                    duration: stageStart.duration(to: clock.now), for: stage.kind
                )
                continue
            }
            timings = timings.adding(
                duration: stageStart.duration(to: clock.now), for: stage.kind
            )
        }

        try Task.checkCancellation()
        // Scene labels are optional evidence: the classifier never throws, and a `nil` result
        // only reduces scene confidence downstream.
        let sceneObservations: [SceneClassificationObservation]?
        if let retained, !retained.sceneClassifications.isEmpty {
            sceneObservations = retained.sceneClassifications
        } else {
            sceneObservations = await sceneClassifier.classifications(for: image)
        }
        let result = try await assembler.assemble(
            image: image, masks: masks, timings: timings,
            classifications: sceneObservations,
            retainedRegions: retained?.regions ?? []
        )
        try Task.checkCancellation()
        let completed = result.withTimings(
            result.timings.replacing(total: totalStart.duration(to: clock.now))
        )
        do {
            try await cache.store(completed, coverage: coverage, for: cacheKey)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Persistence is an optimization. Return a valid analysis even when the cache cannot
            // be written (for example, a read-only application-support volume).
        }
        try Task.checkCancellation()
        return completed
    }

    private func performMask(
        assetID: PhotoAssetID,
        source: ImageSource,
        kind: SemanticMaskKind,
        quality: MaskQuality
    ) async throws -> RegionMask {
        try Task.checkCancellation()
        if kind == .background {
            // Background is the complement of the stable Foreground target. Going through the
            // coordinator's existing foreground request key means concurrent Foreground and
            // Background requests share one provider task, not merely one serialized Vision actor.
            do {
                let foreground = try await mask(
                    assetID: assetID, source: source, kind: .foreground, quality: quality
                )
                guard let foregroundPixels = await maskStore.pixels(for: foreground.reference) else {
                    throw RegionMaskError.missingPixels
                }
                let backgroundPixels = try MaskOperations.invert(foregroundPixels)
                let backgroundKey = foreground.reference.cacheKey.with(kind: .background, quality: quality)
                if let reference = await maskStore.mask(for: backgroundKey, quality: quality),
                   let cachedPixels = await maskStore.pixels(for: reference) {
                    return RegionMask(
                        kind: .background, bounds: normalizedBounds(of: cachedPixels), quality: quality,
                        reference: reference, confidence: foreground.confidence,
                        coverage: cachedPixels.coverage
                    )
                }
                let reference = try await maskStore.store(
                    backgroundPixels, for: backgroundKey, quality: quality
                )
                return RegionMask(
                    kind: .background, bounds: normalizedBounds(of: backgroundPixels), quality: quality,
                    reference: reference, confidence: foreground.confidence,
                    coverage: backgroundPixels.coverage
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Custom providers may own a native background mask but not expose a separate
                // foreground union. Preserve that provider contract as a fallback; Vision's
                // production provider takes the composed path above.
                let image = try AnalysisImageFactory.make(from: source, assetID: assetID)
                return try await performMask(image: image, kind: kind, quality: quality)
            }
        }
        var preparationInterval = KromoraObservability.begin(
            .analysisImagePreparation, source: source, maskQuality: quality
        )
        let image = try AnalysisImageFactory.make(from: source, assetID: assetID)
        preparationInterval.end()
        return try await performMask(image: image, kind: kind, quality: quality)
    }

    private func normalizedBounds(of mask: NormalizedMask) -> NormalizedRect {
        guard mask.size.width > 0, mask.size.height > 0 else {
            return NormalizedRect(x: 0, y: 0, width: 0, height: 0)
        }
        var minX = mask.size.width
        var minY = mask.size.height
        var maxX = -1
        var maxY = -1
        for y in 0..<mask.size.height {
            for x in 0..<mask.size.width where mask.values[y * mask.size.width + x] > 0.001 {
                minX = min(minX, x); minY = min(minY, y)
                maxX = max(maxX, x); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else {
            return NormalizedRect(x: 0, y: 0, width: 0, height: 0)
        }
        return NormalizedRect(
            x: Double(minX) / Double(max(1, mask.size.width - 1)),
            y: Double(minY) / Double(max(1, mask.size.height - 1)),
            width: Double(maxX - minX) / Double(max(1, mask.size.width - 1)),
            height: Double(maxY - minY) / Double(max(1, mask.size.height - 1))
        )
    }

    private func performMask(
        image: AnalysisImage,
        kind: SemanticMaskKind,
        quality: MaskQuality
    ) async throws -> RegionMask {
        try Task.checkCancellation()
        let result = try await maskProvider.mask(for: kind, image: image, quality: quality)
        try Task.checkCancellation()
        return result
    }

    /// A cancelled waiter detaches from the shared work; only once every attached waiter has
    /// cancelled does the underlying task itself get cancelled. This matches the app's
    /// cancel-on-supersede discipline while keeping one caller's cancellation (e.g. a scrolled-away
    /// thumbnail prefetch) from silently failing an unrelated caller (e.g. the editor) sharing the
    /// same in-flight request.
    private func sharedValue<Value: Sendable>(
        of task: Task<Value, Error>,
        onCancel detachWaiter: @escaping @Sendable () async -> Void
    ) async throws -> Value {
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await detachWaiter() }
        }
    }

    /// Decrement the analysis waiter count for `key`; cancel the shared task once none remain.
    /// The dictionary entry itself is only ever removed by the task's own completion handler
    /// above, so a late completion can't evict an unrelated later request that reused the key.
    private func analysisWaiterCancelled(_ key: AnalysisRequestKey) {
        guard var entry = inFlightAnalyses[key] else { return }
        entry.waiters -= 1
        if entry.waiters <= 0 {
            entry.task.cancel()
        }
        inFlightAnalyses[key] = entry
    }

    /// Mask-request counterpart of `analysisWaiterCancelled(_:)`.
    private func maskWaiterCancelled(_ key: MaskRequestKey) {
        guard var entry = inFlightMasks[key] else { return }
        entry.waiters -= 1
        if entry.waiters <= 0 {
            entry.task.cancel()
        }
        inFlightMasks[key] = entry
    }

    // MARK: - Stage registry and identity

    private static let defaultStages: [PhotoAnalysisLevel: [PhotoAnalysisStage]] = [
        .fast: [
            PhotoAnalysisStage(kind: .subject, quality: .analysis),
            PhotoAnalysisStage(kind: .face, quality: .analysis),
        ],
        .standard: [
            PhotoAnalysisStage(kind: .subject, quality: .analysis),
            PhotoAnalysisStage(kind: .foregroundInstance(0), quality: .analysis),
            PhotoAnalysisStage(kind: .background, quality: .analysis),
        ],
        .detailed: [
            PhotoAnalysisStage(kind: .subject, quality: .preview),
            PhotoAnalysisStage(kind: .foregroundInstance(0), quality: .preview),
            PhotoAnalysisStage(kind: .background, quality: .preview),
            PhotoAnalysisStage(kind: .face, quality: .preview),
            PhotoAnalysisStage(kind: .person, quality: .preview),
        ],
    ]

    static func sourceFingerprint(for source: ImageSource) -> PhotoSourceFingerprint {
        switch source.backing {
        case .url(let url):
            return .file(at: url)
        case .data(let data):
            return .data(data)
        }
    }

    private static func fingerprint(for source: ImageSource) -> PhotoSourceFingerprint {
        sourceFingerprint(for: source)
    }

    static func assetID(for source: ImageSource) -> PhotoAssetID {
        switch source.backing {
        case .url(let url):
            let fingerprint = PhotoSourceFingerprint.file(at: url)
            return .file(url, fingerprint: fingerprint)
        case .data(let data):
            return .data(data)
        }
    }

}
