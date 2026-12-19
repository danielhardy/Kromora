import Foundation
import os.log
import CryptoKit

enum FrameLookupSurface: String, Sendable, CaseIterable {
    case editPreview
    case gridOriginal
    case gridEdited
    case filmstrip
    case launchHint
    case idleWarm
}

enum FrameLookupOutcome: Sendable, Equatable {
    case missingFile
    case corrupt
    case rejected(FrameRejectionReason)
    case staleCompatible
    case provisionalOnly
    case exact

    var label: String {
        switch self {
        case .missingFile: "missingFile"
        case .corrupt: "corrupt"
        case .rejected(let reason): "rejected.\(reason.rawValue)"
        case .staleCompatible: "staleCompatible"
        case .provisionalOnly: "provisionalOnly"
        case .exact: "exact"
        }
    }
}

struct FrameLookupRecord: Sendable, Equatable {
    let surface: FrameLookupSurface
    let outcome: FrameLookupOutcome
    let timestampNanoseconds: UInt64
}

/// In-memory diagnostics for persisted presentation frame reads. Records contain no paths or
/// image bytes and use a monotonic clock so ordering is meaningful across wall-clock changes.
actor FrameLookupLedger {
    static let shared = FrameLookupLedger()

    static let maximumRetainedRecords = 256

    private struct SurfaceTotals {
        var count = 0
        var outcomes: [String: Int] = [:]
        var rejections: [String: Int] = [:]
    }

    /// The most recent lookups. Summaries read `totals`, which keep counting after old records drop.
    private var records: [FrameLookupRecord] = []
    private var totals: [FrameLookupSurface: SurfaceTotals] = [:]

    func record(surface: FrameLookupSurface, outcome: FrameLookupOutcome) {
        records.append(FrameLookupRecord(
            surface: surface, outcome: outcome,
            timestampNanoseconds: DispatchTime.now().uptimeNanoseconds
        ))
        if records.count > Self.maximumRetainedRecords {
            records.removeFirst(records.count - Self.maximumRetainedRecords)
        }
        var surfaceTotals = totals[surface, default: SurfaceTotals()]
        surfaceTotals.count += 1
        surfaceTotals.outcomes[outcome.label, default: 0] += 1
        if case .rejected(let reason) = outcome {
            surfaceTotals.rejections[reason.rawValue, default: 0] += 1
        }
        totals[surface] = surfaceTotals
    }

    func snapshot() -> [FrameLookupRecord] { records }

    /// Cumulative lookups for a surface, including records no longer retained.
    func totalCount(for surface: FrameLookupSurface) -> Int { totals[surface]?.count ?? 0 }

    func summary(for surface: FrameLookupSurface) -> String {
        let surfaceTotals = totals[surface] ?? SurfaceTotals()
        let countsText = surfaceTotals.outcomes.keys.sorted().compactMap { key in
            surfaceTotals.outcomes[key].map { "\(key)=\($0)" }
        }.joined(separator: ",")
        let topReason = surfaceTotals.rejections
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .first.map { "\($0.key):\($0.value)" } ?? "none"
        return "FrameLookup surface=\(surface.rawValue) count=\(surfaceTotals.count) "
            + "outcomes={\(countsText)} topRejection=\(topReason)"
    }

    func logSummary(for surface: FrameLookupSurface) {
        KromoraObservability.event(.frameLookupSummary, detail: summary(for: surface))
    }
}

/// The stable vocabulary used by the Points of Interest instrument.
///
/// Keep these names static: Instruments groups intervals by signpost name, and a stable vocabulary
/// makes captures comparable across builds. The values attached to an interval are intentionally
/// coarse and private-safe; they never contain a filename, URL, or metadata dictionary.
enum KromoraWorkflowStage: CaseIterable {
    case launch
    case libraryIndex
    case launchHints
    case scan
    case decode
    case render
    case cache
    case photoSwitch
    case histogram
    case export
    case liveEdit
    case photoTransfer
    case photoThumbnail
    case photoCollectionInsert
    case analysisImagePreparation
    case analysisGlobalTone
    case analysisSubjectMask
    case analysisFaceMask
    case analysisForegroundMask
    case analysisBackgroundMask
    case analysisPersonMask
    case analysisMaskedStatistics
    case analysisAssembly
    case analysisTotal
    case autoTotal
    case autoAnalysis
    case autoCandidateRender
    case maskOverlayResolve
    case maskSemanticResolve
    case maskSemanticApply

    var name: StaticString {
        switch self {
        case .launch: return "Launch"
        case .libraryIndex: return "LibraryIndex"
        case .launchHints: return "LaunchHints"
        case .scan: return "Scan"
        case .decode: return "Decode"
        case .render: return "Render"
        case .cache: return "Cache"
        case .photoSwitch: return "PhotoSwitch"
        case .histogram: return "Histogram"
        case .export: return "Export"
        case .liveEdit: return "LiveEdit"
        case .photoTransfer: return "PhotoTransfer"
        case .photoThumbnail: return "PhotoThumbnail"
        case .photoCollectionInsert: return "PhotoCollectionInsert"
        case .analysisImagePreparation: return "PhotoAnalysisImagePreparation"
        case .analysisGlobalTone: return "PhotoAnalysisGlobalTone"
        case .analysisSubjectMask: return "PhotoAnalysisSubjectMask"
        case .analysisFaceMask: return "PhotoAnalysisFaceMask"
        case .analysisForegroundMask: return "PhotoAnalysisForegroundMask"
        case .analysisBackgroundMask: return "PhotoAnalysisBackgroundMask"
        case .analysisPersonMask: return "PhotoAnalysisPersonMask"
        case .analysisMaskedStatistics: return "PhotoAnalysisMaskedStatistics"
        case .analysisAssembly: return "PhotoAnalysisAssembly"
        case .analysisTotal: return "PhotoAnalysisTotal"
        case .autoTotal: return "AutoTotal"
        case .autoAnalysis: return "AutoAnalysis"
        case .autoCandidateRender: return "AutoCandidateRender"
        case .maskOverlayResolve: return "MaskOverlayResolve"
        case .maskSemanticResolve: return "MaskSemanticResolve"
        case .maskSemanticApply: return "MaskSemanticApply"
        }
    }
}

enum KromoraWorkflowEvent: CaseIterable {
    case cacheHit
    case cacheMiss
    case cancellation
    case coalesced
    case pointerInput
    case renderStart
    case renderEnd
    case gpuComplete
    case presentationMaterialized
    case presentationEncoded
    case drawablePresented
    case staleRevision
    case maskOverlayPointerInput
    case maskOverlayPresentationEncoded
    case maskOverlayGPUComplete
    case maskOverlayDrawablePresented
    case libraryIndexWarm
    case libraryIndexRebuild
    case libraryIndexRepaired
    case libraryIndexWriteFailed
    case launchHintsValidation
    case launchFirstIndexPage
    case launchHintsSuperseded
    case launchHydrationComplete
    case frameLookupSummary
    case frameWriteSkippedPlaceholder
    case frameWriteFailed
    case cellGeometryReflow
    case maskResolutionState
    case maskResolveTiming
    case thumbnailFrameRead
    case thumbnailOriginalLoad
    case thumbnailFrameWriteFailed
    case photoSwitchPhase

    var name: StaticString {
        switch self {
        case .cacheHit: return "CacheHit"
        case .cacheMiss: return "CacheMiss"
        case .cancellation: return "Cancellation"
        case .coalesced: return "Coalesced"
        case .pointerInput: return "PointerInput"
        case .renderStart: return "RenderStart"
        case .renderEnd: return "RenderEnd"
        case .gpuComplete: return "GPUComplete"
        case .presentationMaterialized: return "PresentationMaterialized"
        case .presentationEncoded: return "PresentationEncoded"
        case .drawablePresented: return "DrawablePresented"
        case .staleRevision: return "StaleRevision"
        case .maskOverlayPointerInput: return "MaskOverlayPointerInput"
        case .maskOverlayPresentationEncoded: return "MaskOverlayPresentationEncoded"
        case .maskOverlayGPUComplete: return "MaskOverlayGPUComplete"
        case .maskOverlayDrawablePresented: return "MaskOverlayDrawablePresented"
        case .libraryIndexWarm: return "LibraryIndexWarm"
        case .libraryIndexRebuild: return "LibraryIndexRebuild"
        case .libraryIndexRepaired: return "LibraryIndexRepaired"
        case .libraryIndexWriteFailed: return "LibraryIndexWriteFailed"
        case .launchHintsValidation: return "LaunchHintsValidation"
        case .launchFirstIndexPage: return "LaunchFirstIndexPage"
        case .launchHintsSuperseded: return "LaunchHintsSuperseded"
        case .launchHydrationComplete: return "LaunchHydrationComplete"
        case .frameLookupSummary: return "FrameLookupSummary"
        case .frameWriteSkippedPlaceholder: return "FrameWriteSkippedPlaceholder"
        case .frameWriteFailed: return "FrameWriteFailed"
        case .cellGeometryReflow: return "CellGeometryReflow"
        case .maskResolutionState: return "MaskResolutionState"
        case .maskResolveTiming: return "MaskResolveTiming"
        case .thumbnailFrameRead: return "ThumbnailFrameRead"
        case .thumbnailOriginalLoad: return "ThumbnailOriginalLoad"
        case .thumbnailFrameWriteFailed: return "ThumbnailFrameWriteFailed"
        case .photoSwitchPhase: return "PhotoSwitchPhase"
        }
    }
}

/// Safe identifiers for signpost arguments.
///
/// A source token is a truncated SHA-256 digest of the existing cache fingerprint. It helps match
/// events for one photo within a trace while ensuring that a user's path is never emitted to the
/// unified log. Quality remains a human-readable enum so interactive, settled, and export work can
/// be separated in Instruments.
struct KromoraTraceContext: Sendable, Equatable {
    let sourceToken: String
    let quality: String

    init(source: ImageSource, quality: RenderQuality) {
        self.init(sourceToken: source.traceToken, quality: quality.rawValue)
    }

    init(sourceFingerprint: String, quality: String) {
        let digest = SHA256.hash(data: Data(sourceFingerprint.utf8)).hexString
        self.sourceToken = String(digest.prefix(16))
        self.quality = quality
    }

    init(sourceToken: String, quality: String) {
        self.sourceToken = sourceToken
        self.quality = quality
    }

    static let unknown = Self(sourceFingerprint: "unknown", quality: "unknown")
}

/// A small wrapper that makes begin/end pairing explicit at every early return and throw site.
/// Callers hold it as a local variable and use `defer { interval.end() }`.
struct KromoraSignpostInterval {
    private let signposter: OSSignposter
    private let stage: KromoraWorkflowStage
    private let state: OSSignpostIntervalState
    private var isEnded = false

    init(_ stage: KromoraWorkflowStage, context: KromoraTraceContext = .unknown) {
        self.signposter = OSSignposter(subsystem: "com.kromora.app", category: "workflow")
        self.stage = stage
        self.state = signposter.beginInterval(
            stage.name,
            "source=\(context.sourceToken, privacy: .public) quality=\(context.quality, privacy: .public)"
        )
    }

    mutating func end() {
        guard !isEnded else { return }
        isEnded = true
        signposter.endInterval(stage.name, state)
    }
}

enum KromoraObservability {
    private static let signposter = OSSignposter(subsystem: "com.kromora.app", category: "workflow")

    static func begin(
        _ stage: KromoraWorkflowStage,
        source: ImageSource? = nil,
        quality: RenderQuality? = nil
    ) -> KromoraSignpostInterval {
        KromoraSignpostInterval(
            stage,
            context: source.map { KromoraTraceContext(source: $0, quality: quality ?? .preview) }
                ?? .unknown
        )
    }

    /// Photo-analysis quality is deliberately kept separate from render quality. The overload
    /// keeps the common signpost context format while ensuring Instruments can distinguish fast,
    /// standard, and detailed mask work without exposing a Vision type.
    static func begin(
        _ stage: KromoraWorkflowStage,
        source: ImageSource,
        maskQuality: MaskQuality
    ) -> KromoraSignpostInterval {
        KromoraSignpostInterval(
            stage,
            context: KromoraTraceContext(sourceToken: source.traceToken, quality: maskQuality.rawValue)
        )
    }

    /// Mask-resolution diagnostics also go to the regular log: signposts are invisible to a plain
    /// `log stream` (they need `--signpost`), and these are the events used to triage a hang. They
    /// log at `.debug`, so they are not persisted; use `log stream --level debug` to see them.
    private static let maskLog = KromoraDiagnosticLog(category: "mask-resolution")

    private static let thumbnailLog = KromoraDiagnosticLog(category: "thumbnail-frames")

    private static let frameCacheLog = KromoraDiagnosticLog(category: "frame-cache")

    /// A rate-limited report that a disposable frame-cache write was lost. The detail carries only
    /// counts and fixed reason labels, never a URL or path, so it is safe for the regular log. It
    /// is logged at `.error` because it is the one place a full or read-only cache becomes visible.
    static func frameWriteFailure(detail: String) {
        frameCacheLog.logger.error("FrameWriteFailed \(detail, privacy: .public)")
        event(.frameWriteFailed, detail: detail)
    }

    /// Library thumbnail load diagnostics, mirrored to the regular log for the same reason as
    /// `maskDiagnostic`: a plain `log stream` cannot see signposts. `detail` is only evaluated
    /// when the log or the signpost stream is being observed.
    static func thumbnailDiagnostic(_ event: KromoraWorkflowEvent, detail: @autoclosure () -> String) {
        guard thumbnailLog.isEnabled || signposter.isEnabled else { return }
        let detail = detail()
        thumbnailLog.debug(event, detail: detail)
        Self.event(event, detail: detail)
    }

    private static let photoSwitchLog = KromoraDiagnosticLog(category: "photo-switch")

    /// One line per phase of a Library to Edit (or photo to photo) switch, timed from the moment
    /// the selection began. `since` is the `DispatchTime` uptime the presentation session already
    /// uses as its clock, so these numbers line up with `PresentationFirstPixel` / `Confirmed`.
    /// `detail` is only evaluated when the log or the signpost stream is being observed.
    static func photoSwitchPhase(_ phase: String, since uptime: UInt64?, detail: @autoclosure () -> String = "") {
        guard photoSwitchLog.isEnabled || signposter.isEnabled else { return }
        let elapsed = uptime.map { Double(DispatchTime.now().uptimeNanoseconds &- $0) / 1_000_000 }
        let ms = elapsed.map { String(format: "%.1f", $0) } ?? "?"
        let detail = detail()
        photoSwitchLog.debug("PhotoSwitchPhase phase=\(phase) ms=\(ms) \(detail)")
        event(.photoSwitchPhase, detail: "phase=\(phase) ms=\(ms) \(detail)")
    }

    static func maskDiagnostic(_ event: KromoraWorkflowEvent, source: ImageSource? = nil,
                               quality: RenderQuality? = nil, detail: @autoclosure () -> String) {
        guard maskLog.isEnabled || signposter.isEnabled else { return }
        let detail = detail()
        maskLog.debug(event, detail: detail)
        Self.event(event, source: source, quality: quality, detail: detail)
    }

    static func maskOverlayError(_ error: any Error, source: ImageSource) {
        let underlying = error as NSError
        maskLog.logger.error("MaskResolutionState overlayError code=\(underlying.code) domain=\(underlying.domain, privacy: .private) description=\(String(describing: error), privacy: .private)")
        Self.event(
            .maskResolutionState, source: source,
            detail: "overlayError code=\(underlying.code)"
        )
    }

    static func event(
        _ event: KromoraWorkflowEvent,
        source: ImageSource? = nil,
        quality: RenderQuality? = nil,
        detail: String = ""
    ) {
        let context = source.map { KromoraTraceContext(source: $0, quality: quality ?? .preview) }
            ?? .unknown
        signposter.emitEvent(
            event.name,
            "source=\(context.sourceToken, privacy: .public) quality=\(context.quality, privacy: .public) detail=\(detail, privacy: .public)"
        )
    }

    static func event(
        _ event: KromoraWorkflowEvent,
        source: ImageSource,
        maskQuality: MaskQuality,
        detail: String = ""
    ) {
        let context = KromoraTraceContext(
            sourceToken: source.traceToken, quality: maskQuality.rawValue
        )
        signposter.emitEvent(
            event.name,
            "source=\(context.sourceToken, privacy: .public) quality=\(context.quality, privacy: .public) detail=\(detail, privacy: .public)"
        )
    }

    /// Hash an input name without ever passing it to an OSLog interpolation. Used before an
    /// `ImageSource` exists, during the eager open-time decode.
    static func sourceToken(forInput input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8)).hexString
        return String(digest.prefix(16))
    }

    static func liveEdit(_ event: KromoraWorkflowEvent, source: ImageSource, quality: RenderQuality,
                         revision: UInt64, detail: String = "") {
        self.event(event, source: source, quality: quality,
                   detail: "revision=\(revision) \(detail)")
    }
}

/// A `Logger` for one diagnostic category whose detail strings are built only when the level is
/// enabled. `isEnabled` and `emit` are injectable so tests can prove the closure stays unevaluated.
struct KromoraDiagnosticLog: Sendable {
    let logger: Logger
    private let enabledCheck: @Sendable () -> Bool
    private let sink: @Sendable (String) -> Void

    init(category: String) {
        let logger = Logger(subsystem: "com.kromora.app", category: category)
        let log = OSLog(subsystem: "com.kromora.app", category: category)
        self.logger = logger
        self.enabledCheck = { log.isEnabled(type: .debug) }
        self.sink = { logger.debug("\($0, privacy: .public)") }
    }

    init(isEnabled: @escaping @Sendable () -> Bool, emit: @escaping @Sendable (String) -> Void) {
        self.logger = Logger(subsystem: "com.kromora.app", category: "injected")
        self.enabledCheck = isEnabled
        self.sink = emit
    }

    var isEnabled: Bool { enabledCheck() }

    /// Logs `message` at `.debug`; the autoclosure is not evaluated when debug logging is off.
    func debug(_ message: @autoclosure () -> String) {
        guard enabledCheck() else { return }
        sink(message())
    }

    func debug(_ event: KromoraWorkflowEvent, detail: @autoclosure () -> String) {
        debug("\(event.name.description) \(detail())")
    }
}
