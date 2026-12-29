import Foundation

/// The support report a user can read and then choose to share.
///
/// The report is built from an allow-list: fixed codes, numbers and booleans, plus two short
/// bundle strings that are checked character by character. ``DiagnosticSources`` carries live app
/// state, which holds paths, names and error text; only the case or count of each is read here, and
/// no free-form string from the sources is ever copied into the output. Nothing here sends anything.
struct DiagnosticSources: Sendable {
    enum DeviceClass: String, Sendable {
        case iPhone, iPad
        case mac = "Mac"

        var platform: String {
            switch self {
            case .iPhone: "iOS"
            case .iPad: "iPadOS"
            case .mac: "macOS"
            }
        }
    }

    var deviceClass: DeviceClass
    var operatingSystem = ProcessInfo.processInfo.operatingSystemVersion
    var appMetadata = KromoraAboutMetadata()
    /// Image I/O's encoder type identifiers.
    var outputDestinations: [String] = []
    var rawCapabilities: RAWCapabilities?
    var libraryOpen: LibraryOpenState = .idle
    var librarySwitchFailed = false
    var editStore: EditDocumentStore.Status = .ready
    var previewFailed = false
    var photosAccessDenied = false
    var exports: [LedgerExportJob] = []
    var transfers: [LedgerTransferJob] = []
}

/// The stable failure vocabulary. A code says what failed, never which photo or why in words.
enum DiagnosticFailureCode: String, Sendable, CaseIterable {
    case libraryOpenFailed = "library.open_failed"
    case librarySwitchFailed = "library.switch_failed"
    case editRecordCorrupt = "edits.record_corrupt"
    case packageReadFailed = "edits.package_read_failed"
    case editSaveFailed = "edits.save_failed"
    case previewRenderFailed = "render.preview_failed"
    case photosAccessDenied = "photos.access_denied"
    case exportRenderFailed = "export.render_failed"
    case exportPhotosDeliveryFailed = "export.photos_delivery_failed"
    case exportPhotosDeliveryUnconfirmed = "export.photos_delivery_unconfirmed"
    case libraryTransferFailed = "transfer.failed"
}

struct DiagnosticReport: Sendable, Equatable {
    static let formatVersion = 1

    struct Entry: Sendable, Equatable {
        let key: String
        let value: String
    }

    let app: [Entry]
    let capabilities: [Entry]
    let failures: [Entry]
    let versions: [Entry]

    @MainActor
    init(sources: DiagnosticSources) {
        app = Self.appEntries(sources)
        capabilities = Self.capabilityEntries(sources)
        failures = Self.failureEntries(sources)
        versions = Self.versionEntries()
    }

    /// Exactly what the preview shows and the share sheet receives.
    var text: String {
        var lines = ["Kromora diagnostic report", "report_format: \(Self.formatVersion)"]
        for (title, entries) in [
            ("app", app), ("capabilities", capabilities), ("failures", failures),
            ("versions", versions),
        ] {
            lines.append("")
            lines.append("[\(title)]")
            lines += entries.isEmpty ? ["none"] : entries.map { "\($0.key): \($0.value)" }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func appEntries(_ sources: DiagnosticSources) -> [Entry] {
        let os = sources.operatingSystem
        return [
            Entry(key: "version", value: token(sources.appMetadata.version)),
            Entry(key: "build", value: token(sources.appMetadata.commitIdentifier)),
            Entry(key: "platform", value: sources.deviceClass.platform),
            Entry(
                key: "os_version",
                value: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"),
            Entry(key: "device_class", value: sources.deviceClass.rawValue),
        ]
    }

    /// A bundle string is kept only if it looks like a version number, commit or short label.
    private static func token(_ value: String?) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .-+")
        guard let value, !value.isEmpty, value.count <= 40, value.allSatisfy(allowed.contains)
        else { return "unknown" }
        return value
    }

    private static func capabilityEntries(_ sources: DiagnosticSources) -> [Entry] {
        var entries = ExportFormat.allCases.map { format in
            let isAvailable =
                (try? RenderCapabilityContract.validateOutput(
                    .encoded(format: format, quality: 1),
                    destinations: sources.outputDestinations)) != nil
            return Entry(key: "export.encode.\(format.rawValue)", value: yesNo(isAvailable))
        }
        guard let raw = sources.rawCapabilities else {
            return entries + [Entry(key: "raw.probed", value: yesNo(false))]
        }
        entries.append(Entry(key: "raw.probed", value: yesNo(true)))
        entries += DevelopControl.allCases.map {
            Entry(key: "raw.\($0.rawValue)", value: yesNo(raw.supports($0)))
        }
        return entries
    }

    private static func yesNo(_ value: Bool) -> String { value ? "yes" : "no" }

    private static func failureEntries(_ sources: DiagnosticSources) -> [Entry] {
        var counts: [DiagnosticFailureCode: Int] = [:]
        func record(_ code: DiagnosticFailureCode) { counts[code, default: 0] += 1 }

        if case .failed = sources.libraryOpen { record(.libraryOpenFailed) }
        if sources.librarySwitchFailed { record(.librarySwitchFailed) }
        switch sources.editStore {
        case .ready, .opening, .relinked: break
        case .corrupt: record(.editRecordCorrupt)
        case .packageFailure: record(.packageReadFailed)
        case .writeFailure: record(.editSaveFailed)
        }
        if sources.previewFailed { record(.previewRenderFailed) }
        if sources.photosAccessDenied { record(.photosAccessDenied) }
        for item in sources.exports.flatMap(\.items) {
            switch item.state {
            case .failed: record(.exportRenderFailed)
            case .photosFailed: record(.exportPhotosDeliveryFailed)
            case .needsConfirmation: record(.exportPhotosDeliveryUnconfirmed)
            case .pending, .staged, .addingToPhotos, .inPhotos, .photosSkipped, .cancelled: break
            }
        }
        for transfer in sources.transfers where transfer.failure != nil {
            record(.libraryTransferFailed)
        }
        return DiagnosticFailureCode.allCases.compactMap { code in
            counts[code].map { Entry(key: code.rawValue, value: String($0)) }
        }
    }

    @MainActor
    private static func versionEntries() -> [Entry] {
        [
            ("library_format", PortablePackageManifest.currentFormatVersion),
            ("edit_sidecar_schema", PortablePackageEditRevision.currentSchemaVersion),
            ("edit_intent_schema", EditPersistenceIntent.currentSchemaVersion),
            ("settings_schema", KromoraSettings.currentSchemaVersion),
            ("export_ledger", ExportJobLedger.currentVersion),
            ("render_policy", RenderPipeline.pixelEpoch),
            ("mask_renderer", LocalMaskRenderer.version),
        ].map { Entry(key: $0.0, value: String($0.1)) }
    }
}
