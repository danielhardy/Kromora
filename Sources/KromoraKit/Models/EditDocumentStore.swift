import Foundation

/// The source information needed to address one edit revision.
struct EditSourceReference: Codable, Sendable, Equatable {
    private enum CodingKeys: String, CodingKey {
        case assetID, portableAssetID, url
    }

    let assetID: PhotoAssetID
    /// The package-owned identity. `assetID` remains at this boundary for editor compatibility;
    /// it is never used as the package key when an explicit portable identity is available.
    let portableAssetID: PortablePhotoAssetID
    let url: URL?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let assetID = try container.decode(PhotoAssetID.self, forKey: .assetID)
        self.assetID = assetID
        portableAssetID =
            try container.decodeIfPresent(PortablePhotoAssetID.self, forKey: .portableAssetID)
            ?? PortablePhotoAssetID.compatibility(from: assetID)
        url = try container.decodeIfPresent(URL.self, forKey: .url)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(assetID, forKey: .assetID)
        try container.encode(portableAssetID, forKey: .portableAssetID)
        try container.encodeIfPresent(url, forKey: .url)
    }

    init(
        assetID: PhotoAssetID,
        portableIdentity: PortablePhotoIdentity? = nil,
        url: URL? = nil
    ) {
        self.assetID = assetID
        portableAssetID =
            portableIdentity?.assetID ?? PortablePhotoAssetID.compatibility(from: assetID)
        self.url = url
    }

    init(
        portableIdentity: PortablePhotoIdentity,
        assetID: PhotoAssetID? = nil,
        url: URL? = nil
    ) {
        self.assetID = assetID ?? PhotoAssetID(rawValue: "portable:\(portableIdentity.assetID.raw)")
        portableAssetID = portableIdentity.assetID
        self.url = url
    }
}

/// The result of looking up one source in the edit store.
struct EditDocumentLoadResult: Sendable, Equatable {
    let document: EditDocument
    let found: Bool
    let status: EditDocumentStore.Status
    /// The Look identity of the current package revision, taken from its content-addressed
    /// `PortablePackageLookReference` rather than from the Look browser. It is durable and does not
    /// depend on scan timing; `.none` for a neutral fallback or a revision with no Look. The blob
    /// is not read or copied — the hash was recorded when the revision was written.
    let lookSignature: LookSignature

    init(
        document: EditDocument, found: Bool, status: EditDocumentStore.Status,
        lookSignature: LookSignature = .none
    ) {
        self.document = document
        self.found = found
        self.status = status
        self.lookSignature = lookSignature
    }

    /// A speculative preview may use a healthy missing record as identity, but must not use the
    /// neutral fallback returned when persistence could not establish what the stored state was.
    var isUsableForPrefetch: Bool {
        if !found { return !status.isActionable }
        if case .corrupt = status { return false }
        return true
    }
}

/// The actor that reads and writes package edit revisions.
///
/// The store keeps no decoded edit values between calls. Every `load` reads the asset record and the
/// native/XMP revision pair and validates them, then returns the document that read decoded. A
/// retained copy could only skip decoding that the validating read has already done, so it would
/// add memory without saving work. Every write appends an immutable package revision before it
/// returns.
actor EditDocumentStore {
    enum Status: Sendable, Equatable {
        case ready
        /// The store has not been bound to a package yet. Operations fail closed, but this is a
        /// transient startup state, not an actionable package failure.
        case opening
        case relinked
        case corrupt(String)
        case packageFailure(String)
        case writeFailure(String)

        var message: String? {
            switch self {
            case .ready:
                return nil
            case .opening:
                return "Opening the library…"
            case .relinked:
                return "Restored edits after the source photo moved."
            case .corrupt(let detail):
                return "Could not read edit record (\(detail)); using neutral edits until the record is repaired."
            case .packageFailure(let detail):
                return "Could not read the library package (\(detail)); edits were not replaced."
            case .writeFailure(let detail):
                return "Could not save edit records: \(detail)"
            }
        }

        var isActionable: Bool {
            switch self {
            case .ready, .opening: return false
            case .relinked, .corrupt, .packageFailure, .writeFailure: return true
            }
        }

        var severity: Int {
            switch self {
            case .ready, .opening: return 0
            case .relinked: return 1
            case .corrupt: return 2
            case .packageFailure: return 3
            case .writeFailure: return 4
            }
        }
    }

    enum StoreError: Error, LocalizedError, Equatable {
        case cannotWrite(String)
        /// The package moved off the revision an intent-carrying save was based on
        /// (KRMA-1320). The proposed document was not committed; the newer revision stands.
        case conflictingBase(expected: UInt64, actual: UInt64)

        var errorDescription: String? {
            switch self {
            case .cannotWrite(let detail): return detail
            case .conflictingBase(let expected, let actual):
                return
                    "This edit was based on revision \(expected), but the package is at revision \(actual); the newer revision was preserved"
            }
        }
    }

    /// Test evidence retained because it also verifies that package I/O never runs on the main
    /// actor. These counters do not participate in persistence decisions.
    private(set) var lastIOWasMainThread = false
    private(set) var writeCount = 0
    private(set) var saveAttemptCount = 0
    /// Completed `load` calls, each of which validated the package. Tests use it to observe warming.
    private(set) var loadCount = 0
    private(set) var status: Status = .ready
    private(set) var worstActionableStatus: Status?

    private var packageRoot: URL?
    private var packageLease: PortablePackageLease?
    /// True for a store created by `makeUnboundStore()` until `bind(package:lease:)` runs.
    private var awaitsBinding = false
    private var embeddedLookBytes: [String: Data] = [:]
    /// Each asset's current stored Look, published for synchronous main-actor readers. See
    /// `StoredLookRegistry`, which bounds the parsed tables it keeps resident. The package, not the
    /// external Look browser, is its source.
    nonisolated let storedLooks = StoredLookRegistry()
    /// Parsed tables shared by content hash, so assets that use one Look parse it once. This is a
    /// separate bound from the registry's resident working set, so at most two bounded sets of
    /// tables are retained.
    private var parsedEmbeddedLooks: [EmbeddedLookKey: CubeLUT] = [:]
    private var parsedEmbeddedLookOrder: [EmbeddedLookKey] = []
    private var embeddedLookTask: Task<Void, Never>?
    private var embeddedLookGeneration: UInt64 = 0
    /// Receives the membership entry a package transaction committed beside an edit, so the
    /// disposable library index can carry the same `presentedAspectRatio` without a rebuild.
    private var membershipObserver: (@Sendable (PortablePackageMembershipEntry) -> Void)?
    private var artificialWriteDelay: Duration
    private var failuresRemaining: Int
    /// Injected intent-persistence failures remaining (disk-full model for KRMA-1320 tests).
    private var intentFailuresRemaining: Int
    /// Test synchronization point immediately before the atomic package edit transaction.
    private let beforeEditCommitGate: (@Sendable () async -> Void)?
    private let writeAcknowledgementGate: (@Sendable () async -> Void)?

    private init(awaitsBinding: Bool = false) {
        self.awaitsBinding = awaitsBinding
        packageRoot = nil
        packageLease = nil
        artificialWriteDelay = .zero
        failuresRemaining = 0
        intentFailuresRemaining = 0
        beforeEditCommitGate = nil
        writeStartSignal = nil
        writeAcknowledgementGate = nil
    }

    /// Opens the canonical package edit store.
    init(
        package: PortableLibraryPackage,
        lease: PortablePackageLease,
        artificialWriteDelay: Duration = .zero,
        failuresBeforeSuccess: Int = 0,
        intentFailuresBeforeSuccess: Int = 0,
        beforeEditCommitGate: (@Sendable () async -> Void)? = nil,
        writeStartSignal: AsyncStream<Void>.Continuation? = nil,
        writeAcknowledgementGate: (@Sendable () async -> Void)? = nil
    ) {
        packageRoot = package.rootURL
        packageLease = lease
        self.artificialWriteDelay = artificialWriteDelay
        self.failuresRemaining = max(0, failuresBeforeSuccess)
        self.intentFailuresRemaining = max(0, intentFailuresBeforeSuccess)
        self.beforeEditCommitGate = beforeEditCommitGate
        self.writeStartSignal = writeStartSignal
        self.writeAcknowledgementGate = writeAcknowledgementGate
        storedLooks.setReloader(Self.embeddedLookReloader(packageRoot: package.rootURL))
    }

    /// Convenience form for integration boundaries that retain only the package URL.
    init(
        packageRoot: URL,
        lease: PortablePackageLease,
        artificialWriteDelay: Duration = .zero,
        failuresBeforeSuccess: Int = 0,
        intentFailuresBeforeSuccess: Int = 0,
        beforeEditCommitGate: (@Sendable () async -> Void)? = nil,
        writeStartSignal: AsyncStream<Void>.Continuation? = nil,
        writeAcknowledgementGate: (@Sendable () async -> Void)? = nil
    ) throws {
        try self.init(
            package: PortableLibraryPackage.openForQuery(at: packageRoot), lease: lease,
            artificialWriteDelay: artificialWriteDelay,
            failuresBeforeSuccess: failuresBeforeSuccess,
            intentFailuresBeforeSuccess: intentFailuresBeforeSuccess,
            beforeEditCommitGate: beforeEditCommitGate, writeStartSignal: writeStartSignal,
            writeAcknowledgementGate: writeAcknowledgementGate
        )
    }

    /// A package-backed store has no separate edit database.
    var onDiskFileURL: URL? { nil }

    /// Unavailable projection store for isolated coordinator composition. It holds no persistence
    /// authority and reports the same actionable package failure as a failed package open.
    static func makeInMemoryProjectionStore() -> EditDocumentStore {
        EditDocumentStore()
    }

    /// Store whose package is not open yet. Reads and writes fail closed with `Status.opening`
    /// (not an actionable package failure) until `bind(package:lease:)` supplies the package.
    static func makeUnboundStore() -> EditDocumentStore {
        EditDocumentStore(awaitsBinding: true)
    }

    /// Binds an unbound store to its opened package. Allowed exactly once; a second call, or a call
    /// on a store that was constructed bound, is rejected and leaves the store unchanged.
    @discardableResult
    func bind(package: PortableLibraryPackage, lease: PortablePackageLease) -> Bool {
        guard awaitsBinding, packageRoot == nil else { return false }
        packageRoot = package.rootURL
        packageLease = lease
        awaitsBinding = false
        storedLooks.setReloader(Self.embeddedLookReloader(packageRoot: package.rootURL))
        status = .ready
        return true
    }

    private var unavailableStatus: Status {
        awaitsBinding
            ? .opening : .packageFailure("the canonical edit package is unavailable")
    }

    private var unavailableDetail: String {
        awaitsBinding ? "the library is still opening" : "the canonical edit package is unavailable"
    }

    func setEmbeddedLookBytes(_ values: [String: Data]) {
        _ = cancelPendingEmbeddedLookLoading()
        embeddedLookBytes = values
    }

    /// Loads Look bytes off the actor's caller and installs them only if no newer snapshot, cancel, or
    /// direct `setEmbeddedLookBytes` has superseded this one. `save` awaits the latest pending load,
    /// so an edit written right after a Look import still embeds that Look's bytes.
    func loadEmbeddedLooks(
        _ sources: [EmbeddedLookSource],
        retaining accesses: [SecurityScopedResourceAccess],
        reader: @escaping EmbeddedLookLoader.Reader = EmbeddedLookLoader.fileReader
    ) {
        embeddedLookTask?.cancel()
        embeddedLookGeneration &+= 1
        let generation = embeddedLookGeneration
        embeddedLookTask = Task { [weak self] in
            let values = await EmbeddedLookLoader.load(sources, retaining: accesses, reader: reader)
            guard !Task.isCancelled else { return }
            await self?.installEmbeddedLooks(values, generation: generation)
        }
    }

    /// Cancels pending Look loading; nothing already in flight can publish afterwards.
    func cancelEmbeddedLookLoading() -> Task<Void, Never>? {
        cancelPendingEmbeddedLookLoading()
    }

    private func cancelPendingEmbeddedLookLoading() -> Task<Void, Never>? {
        let task = embeddedLookTask
        task?.cancel()
        embeddedLookTask = nil
        embeddedLookGeneration &+= 1
        return task
    }

    /// Suspends until the newest Look snapshot has been installed (or cancelled), including one
    /// that supersedes the load that was pending on entry.
    func awaitEmbeddedLooks() async {
        while let pending = embeddedLookTask { await pending.value }
    }

    private func installEmbeddedLooks(_ values: [String: Data], generation: UInt64) {
        guard generation == embeddedLookGeneration else { return }
        embeddedLookBytes = values
        embeddedLookTask = nil
    }

    func setMembershipObserver(_ observer: (@Sendable (PortablePackageMembershipEntry) -> Void)?) {
        membershipObserver = observer
    }

    func load(for source: EditSourceReference) async -> EditDocumentLoadResult {
        markIO()
        loadCount += 1
        guard let packageRoot else {
            return finishLoad(document: EditDocument(), found: false, status: unavailableStatus)
        }

        do {
            let package = try PortableLibraryPackage.openForQuery(at: packageRoot)
            let record = try package.readAssetRecord(for: source.portableAssetID)
            guard record.currentRevision > 0 else {
                return finishLoad(document: EditDocument(), found: false, status: .ready)
            }

            // Every load validates the immutable native/XMP pair, so a damaged or replaced sidecar
            // is reported on the read that finds it, not hidden behind an earlier success.
            let sidecar = try package.readEditSidecar(for: source.portableAssetID, record: record)
            let document = sidecar.native.document
            publishStoredLook(of: sidecar.native, in: package)
            return finishLoad(
                document: document, found: true, status: .ready,
                lookSignature: LookSignature(
                    settings: document.lut, reference: sidecar.native.lookReferences.first
                )
            )
        } catch {
            let failure = Self.status(for: error)
            return finishLoad(document: EditDocument(), found: false, status: failure)
        }
    }

    func load(for assetID: PhotoAssetID) async -> EditDocumentLoadResult {
        await load(for: EditSourceReference(assetID: assetID))
    }

    func load(for sources: [EditSourceReference]) async -> [EditDocumentLoadResult] {
        var results: [EditDocumentLoadResult] = []
        results.reserveCapacity(sources.count)
        for source in sources {
            results.append(await load(for: source))
        }
        return results
    }

    func document(for source: EditSourceReference) async -> EditDocument? {
        let result = await load(for: source)
        return result.found ? result.document : nil
    }

    /// Loads immutable package edit revisions for the editor's history browser.
    func history(for source: EditSourceReference) async throws -> [PortablePackageEditRevision] {
        guard let packageRoot else {
            throw StoreError.cannotWrite(unavailableDetail)
        }
        let package = try PortableLibraryPackage.openForQuery(at: packageRoot)
        return try package.readEditHistory(for: source.portableAssetID)
    }

    /// History and the selected revision from one read. The body never suspends, so no commit or
    /// revision move on this actor can land between the two values.
    func historySnapshot(for source: EditSourceReference) async throws -> PortablePackageEditHistorySnapshot {
        guard let packageRoot else {
            throw StoreError.cannotWrite(unavailableDetail)
        }
        let package = try PortableLibraryPackage.openForQuery(at: packageRoot)
        return try package.readEditHistorySnapshot(for: source.portableAssetID)
    }

    func currentRevision(for source: EditSourceReference) async throws -> UInt64 {
        guard let packageRoot else {
            throw StoreError.cannotWrite(unavailableDetail)
        }
        let package = try PortableLibraryPackage.openForQuery(at: packageRoot)
        return try package.readAssetRecord(for: source.portableAssetID).editHistory.currentRevision
    }

    func selectRevision(_ revision: UInt64, for source: EditSourceReference) async throws {
        guard let packageRoot, let packageLease else {
            throw StoreError.cannotWrite(unavailableDetail)
        }
        let package = try PortableLibraryPackage.openForQuery(at: packageRoot)
        if let membership = try package.selectEditRevision(
            for: source.portableAssetID, revision: revision, lease: packageLease
        ) {
            membershipObserver?(membership)
        }
        storedLooks.endAdoption(for: source.portableAssetID)
        if let selected = try? package.readEditRevision(
            for: source.portableAssetID, revision: revision
        ) {
            publishStoredLook(of: selected, in: package)
        }
    }

    func save(_ document: EditDocument, for source: EditSourceReference) async throws {
        try await save(document, for: source, snapshotName: nil)
    }

    /// Stores `document` as a named snapshot in the edit history without changing which revision is
    /// current, so a snapshot captured earlier can never replace a newer accepted edit.
    func saveSnapshot(_ document: EditDocument, named name: String, for source: EditSourceReference) async throws {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { throw StoreError.cannotWrite("snapshot name cannot be empty") }
        try await save(document, for: source, snapshotName: normalized, preservingCurrent: true)
    }

    /// Saves the first edit of a virtual copy the package just created from `source`. The copy has
    /// no revision to inherit a Look from, so it pins the reference the source's current revision
    /// names, rather than whatever file the Look browser holds under that ID.
    func saveVirtualCopy(
        _ document: EditDocument,
        for copy: EditSourceReference,
        copiedFrom source: EditSourceReference
    ) async throws {
        try await save(document, for: copy, snapshotName: nil, copiedFrom: source.portableAssetID)
    }

    /// The acknowledgement-carrying save (KRMA-1320): commits `document` only while the asset
    /// remains at `expectedBaseRevision`, stamps `operationID` into the committed revision, and
    /// returns the new current revision. Retrying with the same operation ID after an ambiguous
    /// failure returns the revision the first attempt applied instead of writing a second one.
    func saveAcknowledged(
        _ document: EditDocument, for source: EditSourceReference,
        expectedBaseRevision: UInt64, operationID: UUID
    ) async throws -> UInt64 {
        do {
            return try await save(
                document, for: source, snapshotName: nil,
                expectedBaseRevision: expectedBaseRevision, operationID: operationID)
        } catch let error as PortablePackageError {
            if case .conflictingEditBase(_, let expected, let actual) = error {
                throw StoreError.conflictingBase(expected: expected, actual: actual)
            }
            throw error
        }
    }

    /// Whether the store is bound to a package (vs. the opening/projection placeholders).
    /// Recovery waits for a bound store instead of treating "no package yet" as "no intents".
    var isBoundToPackage: Bool { packageRoot != nil }

    /// Durably persists one accepted edit as a recoverable intent (KRMA-1320) and returns the
    /// persisted record. The expected base is read from the package here, inside the store
    /// actor, so it names the revision the document sits on at acceptance time; a caller that
    /// already resolved a base (superseding its own earlier failed attempt) passes it back and
    /// a mismatch throws `StoreError.conflictingBase` without touching the file. A store with
    /// no package (unbound or projection) has no durability authority: the intent is returned
    /// unresolved and unwritten, and the following save fails exactly as it did before intents.
    func persistEditIntent(
        _ document: EditDocument, for source: EditSourceReference,
        operationID: UUID, expectedBaseRevision: UInt64? = nil
    ) async throws -> EditPersistenceIntent {
        guard let packageRoot else {
            return EditPersistenceIntent(
                operationID: operationID, assetID: source.portableAssetID,
                editorAssetID: source.assetID,
                expectedBaseRevision: expectedBaseRevision ?? 0, document: document)
        }
        if intentFailuresRemaining > 0 {
            intentFailuresRemaining -= 1
            let failure = StoreError.cannotWrite("injected intent persistence failure")
            status = .writeFailure(failure.localizedDescription)
            throw failure
        }
        let package = try PortableLibraryPackage.openForQuery(at: packageRoot)
        let record: PortablePackageAssetRecord
        do {
            record = try package.readAssetRecord(for: source.portableAssetID)
        } catch {
            let failure = StoreError.cannotWrite(error.localizedDescription)
            status = .writeFailure(failure.localizedDescription)
            throw failure
        }
        let liveBase = record.editHistory.currentRevision
        if let expectedBaseRevision, expectedBaseRevision != liveBase {
            throw StoreError.conflictingBase(expected: expectedBaseRevision, actual: liveBase)
        }
        let intentURL = EditPersistenceIntents.fileURL(
            for: source.portableAssetID, in: packageRoot)
        if let data = try? Data(contentsOf: intentURL),
            let existing = try? EditPersistenceIntent.decoded(from: data),
            existing.operationID != operationID,
            existing.expectedBaseRevision != liveBase
        {
            // An operation that already committed (a superseded in-flight save leaves its
            // intent behind) is obsolete, not a conflict; only an unapplied intent whose base
            // moved is preserved.
            let applied: UInt64? =
                (try? package.appliedRevision(
                    forOperation: existing.operationID, assetID: existing.assetID)) ?? nil
            if applied == nil {
                do {
                    try EditPersistenceIntents.quarantine(existing, in: packageRoot)
                } catch {
                    let failure = StoreError.cannotWrite(error.localizedDescription)
                    status = .writeFailure(failure.localizedDescription)
                    throw failure
                }
            }
        }
        let intent = EditPersistenceIntent(
            operationID: operationID, assetID: source.portableAssetID,
            editorAssetID: source.assetID,
            expectedBaseRevision: expectedBaseRevision ?? liveBase, document: document)
        do {
            try EditPersistenceIntents.persist(intent, in: packageRoot)
        } catch {
            let failure = StoreError.cannotWrite(error.localizedDescription)
            status = .writeFailure(failure.localizedDescription)
            throw failure
        }
        return intent
    }

    /// Durably removes one asset's persisted intent after its operation is acknowledged,
    /// replayed, proven already applied, or explicitly discarded.
    func discardEditIntent(for assetID: PortablePhotoAssetID) async throws {
        guard let packageRoot else { return }
        try EditPersistenceIntents.remove(for: assetID, in: packageRoot)
    }

    /// Replays every persisted edit intent against the package (KRMA-1320), after transaction
    /// recovery and under the writer lease. An intent whose operation already committed is
    /// acknowledged by removing its file; an intent still sitting on its expected base is
    /// applied exactly once through the acknowledged-save path (so Look pinning matches a live
    /// save) and only then removed; anything else — moved base, missing asset, unsupported
    /// schema, damaged file — is retained and reported as a conflict. Replaying against a
    /// newer revision never overwrites it.
    func replayPersistedEditIntents() async -> EditIntentReplayReport {
        var report = EditIntentReplayReport()
        guard let packageRoot else { return report }
        let (intents, malformed) = EditPersistenceIntents.readAll(in: packageRoot)
        report.conflicts.append(contentsOf: malformed)
        for intent in intents {
            func retain(_ reason: EditIntentConflict.Reason) {
                report.conflicts.append(EditIntentConflict(
                    operationID: intent.operationID, assetID: intent.assetID,
                    editorAssetID: intent.editorAssetID, reason: reason))
            }
            guard intent.schemaVersion <= EditPersistenceIntent.currentSchemaVersion else {
                retain(.unsupportedSchema(found: intent.schemaVersion))
                continue
            }
            guard intent.isIntact else {
                retain(.checksumMismatch)
                continue
            }
            let package: PortableLibraryPackage
            let record: PortablePackageAssetRecord
            do {
                package = try PortableLibraryPackage.openForQuery(at: packageRoot)
                record = try package.readAssetRecord(for: intent.assetID)
            } catch {
                retain(.missingAsset)
                continue
            }
            let applied: UInt64? =
                (try? package.appliedRevision(
                    forOperation: intent.operationID, assetID: intent.assetID)) ?? nil
            if applied != nil {
                try? EditPersistenceIntents.remove(for: intent.assetID, in: packageRoot)
                report.alreadyAppliedOperationIDs.append(intent.operationID)
                continue
            }
            guard record.editHistory.currentRevision == intent.expectedBaseRevision else {
                retain(.conflictingBase(
                    expected: intent.expectedBaseRevision,
                    actual: record.editHistory.currentRevision))
                continue
            }
            let reference = EditSourceReference(
                assetID: intent.editorAssetID, portableIdentity: record.identity)
            do {
                _ = try await saveAcknowledged(
                    intent.document, for: reference,
                    expectedBaseRevision: intent.expectedBaseRevision,
                    operationID: intent.operationID)
                try? EditPersistenceIntents.remove(for: intent.assetID, in: packageRoot)
                report.replayedOperationIDs.append(intent.operationID)
            } catch let error as StoreError {
                if case .conflictingBase(let expected, let actual) = error {
                    retain(.conflictingBase(expected: expected, actual: actual))
                } else {
                    retain(.replayFailed(error.localizedDescription))
                }
            } catch {
                retain(.replayFailed(error.localizedDescription))
            }
        }
        return report
    }

    @discardableResult
    private func save(
        _ document: EditDocument, for source: EditSourceReference, snapshotName: String?,
        preservingCurrent: Bool = false, copiedFrom origin: PortablePhotoAssetID? = nil,
        expectedBaseRevision: UInt64? = nil, operationID: UUID? = nil
    ) async throws -> UInt64 {
        markIO()
        await awaitEmbeddedLooks()
        // Encode before incrementing attempt counters or publishing a Look. An invalid value must
        // not make a failed save look like a dirty durable revision.
        _ = try JSONEncoder().encode(document)
        guard let packageRoot, let packageLease else {
            let failure = StoreError.cannotWrite(unavailableDetail)
            status = awaitsBinding ? .opening : .writeFailure(failure.localizedDescription)
            throw failure
        }

        saveAttemptCount += 1
        do {
            if failuresRemaining > 0 {
                failuresRemaining -= 1
                throw StoreError.cannotWrite("injected persistence failure")
            }
            let package = try PortableLibraryPackage.openForQuery(at: packageRoot)
            // Idempotent retry (KRMA-1320): if this operation already committed — the process
            // may have died or the acknowledgement been lost after the canonical commit —
            // acknowledge that revision instead of appending a duplicate.
            var appliedRevision: UInt64?
            if let operationID {
                appliedRevision =
                    (try? package.appliedRevision(
                        forOperation: operationID, assetID: source.portableAssetID)) ?? nil
            }
            if let appliedRevision {
                if !preservingCurrent,
                   let applied = try? package.readEditRevision(
                       for: source.portableAssetID, revision: appliedRevision) {
                    publishStoredLook(of: applied, in: package)
                }
                status = .ready
                return appliedRevision
            }
            await beforeEditCommitGate?()
            let adoption = storedLooks.adoption(for: source.portableAssetID)
            let pin = lookPin(
                for: document, source: source.portableAssetID, adopted: adoption,
                copiedFrom: origin, in: package
            )
            let commit = try package.commitEditRevision(
                for: source.portableAssetID, document: document,
                snapshotName: snapshotName, preservingCurrent: preservingCurrent,
                lookBytes: pin.bytes, carriedLookReferences: pin.carriedReferences,
                lease: packageLease, expectedBaseRevision: expectedBaseRevision,
                operationID: operationID
            )
            let sidecar = commit.sidecar
            if let membership = commit.membership { membershipObserver?(membership) }
            // A snapshot leaves the current revision, and the Look it publishes, untouched.
            if !preservingCurrent {
                if let adoption, adoption.look.lutID == document.lut.lutID {
                    storedLooks.endAdoption(for: source.portableAssetID, matching: adoption)
                }
                publishStoredLook(of: sidecar.native, in: package)
            }
            writeCount += 1
            status = .ready
            writeStartSignal?.yield(())
            await writeAcknowledgementGate?()
            await delayIfNeeded()
            return commit.sidecar.native.revision
        } catch {
            status = .writeFailure(error.localizedDescription)
            throw error
        }
    }

    func save(_ document: EditDocument, for assetID: PhotoAssetID, url: URL? = nil) async throws {
        try await save(document, for: EditSourceReference(assetID: assetID, url: url))
    }

    /// Called when a library membership is removed. The store holds no per-asset memory to drop, and
    /// package edit revisions are immutable and remain recoverable, so this only clears the status.
    func delete(for source: EditSourceReference) async throws {
        markIO()
        status = .ready
    }

    func delete(for assetID: PhotoAssetID, url: URL? = nil) async throws {
        try await delete(for: EditSourceReference(assetID: assetID, url: url))
    }

    private(set) var writeStartSignal: AsyncStream<Void>.Continuation?

    /// The Look a save pins for `document`. An ordinary save of an unchanged Look keeps the
    /// revision's reference: verified embedded bytes are carried forward, and a reference that cannot
    /// be verified is carried as written, so neither a missing nor a replaced external file can
    /// change or drop it. A document that returns to an earlier Look, by undo for example, pins the
    /// reference this asset used for it before. A virtual copy has no revision yet, so it pins the
    /// reference its source's current revision names. A Look the user chose (`adoptLook`) embeds
    /// those bytes, or keeps their reference when they could not be loaded.
    private func lookPin(
        for document: EditDocument,
        source: PortablePhotoAssetID,
        adopted: AdoptedLook?,
        copiedFrom origin: PortablePhotoAssetID?,
        in package: PortableLibraryPackage
    ) -> LookPin {
        guard let lutID = document.lut.lutID else { return LookPin() }
        let external = embeddedLookBytes[lutID.raw]
        var chosenReference: PortablePackageLookReference?
        if let adopted, adopted.look.lutID == lutID {
            let contentHash = adopted.look.contentHash
            if let external, Self.isLook(external, contentHash: contentHash) {
                return LookPin(bytes: [external])
            }
            if case .embedded(let look) = adopted.look,
               let browsed = try? Data(contentsOf: look.url),
               Self.isLook(browsed, contentHash: contentHash) {
                return LookPin(bytes: [browsed])
            }
            if adopted.reference?.contentHash == contentHash { chosenReference = adopted.reference }
        }
        var pinned = chosenReference
        if pinned == nil {
            let current = try? package.readEditRevision(for: source)
            if let current, current.document.lut.lutID == lutID {
                // A revision that names the Look without bytes predates embedding.
                pinned = current.lookReferences.first
            } else {
                pinned =
                    storedLooks.reference(for: lutID, of: source)
                    ?? historicalLookReference(for: lutID, of: source, in: package)
            }
        }
        if pinned == nil, let origin {
            pinned = pinnedLookReference(for: lutID, of: origin, in: package)
        }
        guard let reference = pinned else {
            return LookPin(bytes: external.map { [$0] } ?? [])
        }
        if let bytes = try? package.readEmbeddedLook(reference) {
            return LookPin(bytes: [bytes])
        }
        // The external file may restore a missing blob. An existing blob that fails verification is
        // immutable, so the commit could not replace it; the reference is carried instead.
        let blobMissing = !embeddedLookBlobExists(reference, in: package)
        if blobMissing, let external, Self.isLook(external, contentHash: reference.contentHash) {
            return LookPin(bytes: [external])
        }
        return LookPin(carriedReferences: [reference])
    }

    /// The reference the newest readable revision that pinned `lutID` for `assetID` names.
    private func historicalLookReference(
        for lutID: LUTID, of assetID: PortablePhotoAssetID, in package: PortableLibraryPackage
    ) -> PortablePackageLookReference? {
        guard let record = try? package.readAssetRecord(for: assetID) else { return nil }
        for edit in record.editHistory.edits.sorted(by: { $0.revision > $1.revision }) {
            guard let revision = try? package.readEditRevision(for: assetID, revision: edit.revision),
                  revision.document.lut.lutID == lutID,
                  let reference = revision.lookReferences.first
            else { continue }
            return reference
        }
        return nil
    }

    private static func isLook(_ bytes: Data, contentHash: String) -> Bool {
        PortablePackageLookReference(data: bytes).contentHash == contentHash
    }

    /// The Look reference `assetID`'s current revision pins for `lutID`. Nil when that revision has
    /// no Look, names a different one, or does not exist yet.
    private func pinnedLookReference(
        for lutID: LUTID, of assetID: PortablePhotoAssetID, in package: PortableLibraryPackage
    ) -> PortablePackageLookReference? {
        guard let revision = try? package.readEditRevision(for: assetID) else { return nil }
        guard revision.document.lut.lutID == lutID else { return nil }
        return revision.lookReferences.first
    }

    private func embeddedLookBlobExists(
        _ reference: PortablePackageLookReference, in package: PortableLibraryPackage
    ) -> Bool {
        guard let url = try? package.packageURL(for: reference.relativePath) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// What a save writes for a Look: bytes to store, and references the package already pins that
    /// are recorded without being staged.
    private struct LookPin {
        var bytes: [Data] = []
        var carriedReferences: [PortablePackageLookReference] = []
    }

    /// Records that the user chose `look` for this asset, from the Look browser or a paste. It is
    /// the asset's stored Look immediately, and the next save embeds its bytes, so an intentional
    /// re-selection after the external file changed produces a new edit rather than being ignored.
    /// Synchronous, so a save queued right after the choice cannot run ahead of it.
    nonisolated func adoptLook(_ adoption: AdoptedLook, for source: EditSourceReference) {
        storedLooks.adopt(adoption, for: source.portableAssetID)
    }

    private struct EmbeddedLookKey: Hashable {
        let contentHash: String
        let lutID: LUTID
    }

    private static let parsedEmbeddedLookCapacity = 32

    /// Publishes the Look `revision` was written with. A revision without an embedded reference
    /// (no Look, or written before Looks were embedded) leaves nothing to pin, so readers use the
    /// Look library for it as before. A resident table for the same reference is already current,
    /// so it is not reparsed. A released one is parsed again, which makes it resident.
    private func publishStoredLook(of revision: PortablePackageEditRevision, in package: PortableLibraryPackage) {
        guard let lutID = revision.document.lut.lutID,
              let reference = revision.lookReferences.first
        else {
            if let lutID = revision.document.lut.lutID {
                storedLooks.forgetReference(for: lutID, of: revision.assetID)
            }
            storedLooks.set(nil, for: revision.assetID)
            return
        }
        if storedLooks.isResident(lutID, reference: reference, for: revision.assetID) { return }
        storedLooks.set(
            loadEmbeddedLook(lutID: lutID, reference: reference, in: package),
            for: revision.assetID, reference: reference
        )
    }

    /// Reader for Looks the registry has released. It runs on whichever thread reads the Look, so it
    /// opens the package anew and never touches the actor's caches.
    private static func embeddedLookReloader(packageRoot: URL) -> StoredLookRegistry.Reloader {
        { lutID, reference in
            guard let package = try? PortableLibraryPackage.openForQuery(at: packageRoot) else {
                return .unavailable(id: lutID, contentHash: reference.contentHash)
            }
            return Self.parseEmbeddedLook(lutID: lutID, reference: reference, in: package)
        }
    }

    /// Reads the reference's blob, verifies it against the stored hash, and parses it under the
    /// document's own `LUTID` so every cache and signature keyed on that ID sees the same Look.
    /// Any failure is `.unavailable`, and the stored hash is the only thing that makes a table
    /// `.embedded`.
    private static func parseEmbeddedLook(
        lutID: LUTID, reference: PortablePackageLookReference, in package: PortableLibraryPackage
    ) -> StoredLook {
        do {
            let url = try package.embeddedLookURL(reference)
            let name = URL(fileURLWithPath: lutID.raw).deletingPathExtension().lastPathComponent
            let look = try CubeLUT(
                url: url, category: "Embedded",
                source: lutID.raw.hasPrefix("kromora.starter.") ? .bundled : .user,
                displayName: name, stableID: lutID.raw
            )
            guard look.contentHash == reference.contentHash else {
                return .unavailable(id: lutID, contentHash: reference.contentHash)
            }
            return .embedded(look)
        } catch {
            return .unavailable(id: lutID, contentHash: reference.contentHash)
        }
    }

    /// The actor's shared parse cache in front of `parseEmbeddedLook`. Only verified tables are
    /// cached, so an `.unavailable` result is retried on the next publish, as before.
    private func loadEmbeddedLook(
        lutID: LUTID, reference: PortablePackageLookReference, in package: PortableLibraryPackage
    ) -> StoredLook {
        let key = EmbeddedLookKey(contentHash: reference.contentHash, lutID: lutID)
        if let cached = parsedEmbeddedLooks[key] { return .embedded(cached) }
        let look = Self.parseEmbeddedLook(lutID: lutID, reference: reference, in: package)
        guard case .embedded(let parsed) = look else { return look }
        parsedEmbeddedLooks[key] = parsed
        parsedEmbeddedLookOrder.append(key)
        if parsedEmbeddedLookOrder.count > Self.parsedEmbeddedLookCapacity {
            parsedEmbeddedLooks.removeValue(forKey: parsedEmbeddedLookOrder.removeFirst())
        }
        return look
    }

    private func delayIfNeeded() async {
        guard artificialWriteDelay > .zero else { return }
        let delay = artificialWriteDelay
        // Deliberately detached: the artificial write delay must run its full length even when the
        // caller is cancelled, which is what the slow-write tests model.
        await Task.detached {
            try? await Task.sleep(for: delay)
        }.value
    }

    private func markIO() {
        lastIOWasMainThread = Thread.isMainThread
    }

    private func finishLoad(
        document: EditDocument, found: Bool, status loadStatus: Status,
        lookSignature: LookSignature = .none
    ) -> EditDocumentLoadResult {
        status = loadStatus
        if loadStatus.isActionable {
            retainWorstActionableStatus(loadStatus)
        }
        return EditDocumentLoadResult(
            document: document, found: found, status: loadStatus, lookSignature: lookSignature
        )
    }

    private func retainWorstActionableStatus(_ candidate: Status) {
        guard candidate.isActionable else { return }
        guard let current = worstActionableStatus else {
            worstActionableStatus = candidate
            return
        }
        if candidate.severity >= current.severity { worstActionableStatus = candidate }
    }

    private static func status(for error: Error) -> Status {
        switch error {
        case let error as PortablePackageError:
            switch error {
            case .invalidEditRevision, .malformedXMP, .invalidLookReference,
                 .lookChecksumMismatch, .missingLook:
                return .corrupt(error.localizedDescription)
            default:
                return .packageFailure(error.localizedDescription)
            }
        case is DecodingError:
            return .corrupt(error.localizedDescription)
        default:
            return .packageFailure(error.localizedDescription)
        }
    }
}
