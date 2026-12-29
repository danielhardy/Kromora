import Foundation
import Observation

/// Value snapshot of a selected destination; source classification stays at the library adapter.
struct EditClipboardTarget: Sendable {
    let sourceReference: EditSourceReference
    let isRAW: Bool
    /// The name the user knows the photo by. A package original's file name is not one.
    var displayName: String? = nil
}

/// The latest copy or paste result, for interfaces that have no status bar.
struct EditClipboardNotice: Equatable, Sendable, Identifiable {
    /// Advances with every result, so repeating an action is shown again.
    let id: Int
    let message: String
    /// Set when something could not be read, which must stay up until dismissed.
    let isFailure: Bool
}

/// The published document and application side effects stay at the composition root. The active
/// source reference describes the document on screen even while selection starts another load.
@MainActor
protocol EditClipboardDestination: AnyObject {
    var clipboardHasCopySource: Bool { get }
    var clipboardSourceName: String { get }
    var clipboardDocument: EditDocument { get }
    var clipboardActiveSourceReference: EditSourceReference? { get }
    var clipboardActiveDestinationIsRAW: Bool? { get }
    var clipboardSelectedTargets: [EditClipboardTarget] { get }

    func updateDocument(_ transform: (inout EditDocument) -> Void)
    func endUndoGrouping()
    func activateClipboardAsset(_ assetID: PhotoAssetID)
    func setClipboardStatus(_ message: String)
    func persistInactiveClipboardDocument(_ document: EditDocument, for reference: EditSourceReference)
    /// The durable edit for a destination with no resident session. Paste applies to this base so
    /// a category-limited paste never replaces the saved categories with neutral values.
    func loadClipboardBase(for reference: EditSourceReference) async -> EditDocumentLoadResult
    func flushClipboardPersistence()
    /// The Look `reference` renders with, or the hash of the one it saved when that cannot be
    /// loaded. The package may be the only place its bytes exist.
    func clipboardLook(_ id: LUTID, for reference: EditSourceReference) -> AdoptedLook?
    /// Makes `look` the destination's stored Look, so its next save embeds those bytes. True when
    /// that changes the Look the destination renders with.
    func adoptClipboardLook(_ look: AdoptedLook, for reference: EditSourceReference) -> Bool
    /// Saves and redraws a destination whose Look bytes changed while its document did not.
    func persistClipboardLookChange(_ document: EditDocument, for reference: EditSourceReference)
}

/// Owns clipboard values, selective-copy presentation/preferences, and single/batch paste routing.
/// Sessions and undo remain in `EditorDocumentCoordinator`; active edits always use updateDocument.
@MainActor
@Observable
final class EditClipboardCoordinator {
    private(set) var clipboard: EditClipboardPayload?
    private(set) var clipboardCategories: Set<EditClipboardPayload.Category> =
        Set(EditClipboardPayload.Category.allCases)
    /// The copy source's Look, held so a paste can embed bytes that only its package revision has.
    @ObservationIgnored private var clipboardLook: AdoptedLook?
    var isSelectiveCopyDialogPresented = false
    var selectiveCopyCategories: Set<EditClipboardPayload.Category>
    /// The photo the open dialog copies from. `nil` means the open photo's live document.
    private(set) var selectiveCopySource: (reference: EditSourceReference, name: String)?
    private(set) var notice: EditClipboardNotice?
    @ObservationIgnored private var noticeCount = 0

    @ObservationIgnored weak var destination: (any EditClipboardDestination)?
    @ObservationIgnored private let editor: EditorDocumentCoordinator
    @ObservationIgnored private let settings: KromoraSettings
    @ObservationIgnored private var pasteTask: Task<Void, Never>?
    @ObservationIgnored private var copyTask: Task<Void, Never>?

    init(
        editor: EditorDocumentCoordinator,
        settings: KromoraSettings,
        destination: (any EditClipboardDestination)? = nil
    ) {
        self.editor = editor
        self.settings = settings
        self.destination = destination
        self.selectiveCopyCategories = settings.lastCopyCategories
    }

    var canPaste: Bool { clipboard != nil }

    func presentSelectiveCopyDialog() {
        guard let destination else { return }
        guard destination.clipboardHasCopySource else {
            report("Open an image first")
            return
        }
        selectiveCopySource = nil
        selectiveCopyCategories = settings.lastCopyCategories
        isSelectiveCopyDialogPresented = true
    }

    /// Opens the dialog for a photo that may not be the open one (the context-menu source). The
    /// open photo still copies its live document; any other copies its durable edit on confirm.
    func presentSelectiveCopyDialog(for reference: EditSourceReference, name: String) {
        guard let destination else { return }
        if destination.clipboardActiveSourceReference == reference, destination.clipboardHasCopySource {
            presentSelectiveCopyDialog()
            return
        }
        selectiveCopySource = (reference, name)
        selectiveCopyCategories = settings.lastCopyCategories
        isSelectiveCopyDialogPresented = true
    }

    func confirmSelectiveCopy() {
        guard let destination else { return }
        if let source = selectiveCopySource {
            let categories = selectiveCopyCategories
            settings.lastCopyCategories = categories
            isSelectiveCopyDialogPresented = false
            selectiveCopySource = nil
            copy(from: source.reference, name: source.name, categories: categories)
            return
        }
        guard destination.clipboardHasCopySource else {
            isSelectiveCopyDialogPresented = false
            report("Open an image first")
            return
        }
        settings.lastCopyCategories = selectiveCopyCategories
        cancelPendingCopy()
        copy(
            document: destination.clipboardDocument, categories: selectiveCopyCategories,
            from: destination.clipboardActiveSourceReference)
        isSelectiveCopyDialogPresented = false
        let summary = categorySummary(allCategories: "all edits")
        report("Copied \(summary) from \(destination.clipboardSourceName)")
    }

    func dismissNotice(id: Int) {
        if notice?.id == id { notice = nil }
    }

    /// The status text goes to the destination; `noticeMessage` replaces it where the notice
    /// has to say more than the status does.
    private func report(_ status: String, noticeMessage: String? = nil, isFailure: Bool = false) {
        noticeCount += 1
        notice = EditClipboardNotice(
            id: noticeCount, message: noticeMessage ?? status, isFailure: isFailure)
        destination?.setClipboardStatus(status)
    }

    func cancelSelectiveCopy() {
        isSelectiveCopyDialogPresented = false
        selectiveCopySource = nil
    }

    /// Neutral optional RAW settings never transfer the source photo's as-shot decoder seed.
    func copyAllEdits() {
        guard let destination else { return }
        guard destination.clipboardHasCopySource else {
            report("Open an image first")
            return
        }
        cancelPendingCopy()
        copy(
            document: destination.clipboardDocument, categories: Set(EditClipboardPayload.Category.allCases),
            from: destination.clipboardActiveSourceReference)
        report("Copied all edits from \(destination.clipboardSourceName)")
    }

    /// Copies the durable edit of a photo that is not the open one (the context-menu source).
    /// The open photo copies its live document instead, so unsaved slider changes are included.
    func copyAllEdits(from reference: EditSourceReference, name: String) {
        copy(from: reference, name: name, categories: Set(EditClipboardPayload.Category.allCases))
    }

    private func copy(
        from reference: EditSourceReference, name: String, categories: Set<EditClipboardPayload.Category>
    ) {
        guard let destination else { return }
        cancelPendingCopy()
        if destination.clipboardActiveSourceReference == reference, destination.clipboardHasCopySource {
            copy(document: destination.clipboardDocument, categories: categories, from: reference)
            report("Copied \(categorySummary(categories, allCategories: "all edits")) from \(name)")
            return
        }
        copyTask = Task { @MainActor [weak self] in
            guard let self, let destination = self.destination else { return }
            destination.flushClipboardPersistence()
            let result = await destination.loadClipboardBase(for: reference)
            guard !Task.isCancelled else { return }
            switch result.status {
            case .ready, .relinked:
                self.copy(document: result.document, categories: categories, from: reference)
                report(
                    "Copied \(self.categorySummary(categories, allCategories: "all edits")) from \(name)")
            default:
                report("Could not read the edits of \(name)", isFailure: true)
            }
        }
    }

    /// A newer confirmed copy supersedes any durable read that has not completed yet.
    private func cancelPendingCopy() { copyTask?.cancel() }

    private func copy(
        document: EditDocument, categories: Set<EditClipboardPayload.Category>,
        from reference: EditSourceReference?
    ) {
        clipboard = EditClipboardPayload(document: document)
        clipboardCategories = categories
        clipboardLook = document.lut.lutID.flatMap { id in
            reference.flatMap { destination?.clipboardLook(id, for: $0) }
        }
    }

    /// Hands the copied Look to a destination about to be pasted. True when its pixels change.
    private func adoptCopiedLook(
        for reference: EditSourceReference, destination: any EditClipboardDestination
    ) -> Bool {
        guard clipboardCategories.contains(.lut), let clipboardLook else { return false }
        return destination.adoptClipboardLook(clipboardLook, for: reference)
    }

    /// Non-active destinations get their own session history and forced persistence snapshot,
    /// without opening a source or mutating the published active document.
    func pasteEdits() {
        guard let destination else { return }
        guard let clipboard else {
            report("Copy edits first")
            return
        }
        let targets = destination.clipboardSelectedTargets
        if targets.isEmpty {
            guard let isRAW = destination.clipboardActiveDestinationIsRAW else {
                report("Open an image first")
                return
            }
            destination.endUndoGrouping()
            applyToActiveDocument(clipboard, isRAW: isRAW, destination: destination)
            report(pasteCompletionMessage(photoCount: 1))
            return
        }

        destination.endUndoGrouping()
        var pastedCount = 0
        var deferred: [EditClipboardTarget] = []
        for target in targets {
            switch pasteOrDefer(target, clipboard: clipboard, destination: destination) {
            case .pasted: pastedCount += 1
            case .unchanged: break
            case .deferred: deferred.append(target)
            }
        }
        guard !deferred.isEmpty else {
            finishPaste(pastedCount: pastedCount, skipped: [], destination: destination)
            return
        }
        pasteTask = Task { [weak self] in
            var pasted = pastedCount
            var skipped: [EditClipboardTarget] = []
            for target in deferred {
                guard let self, let destination = self.destination else { return }
                let reference = target.sourceReference
                let result = await destination.loadClipboardBase(for: reference)
                guard !Task.isCancelled else { return }
                guard result.isUsableForPrefetch else {
                    skipped.append(target)
                    continue
                }
                // A session may have appeared (or the photo become active) while the read was
                // in flight; the resident value is newer than the durable one.
                switch self.pasteOrDefer(
                    target, clipboard: clipboard, destination: destination,
                    durableBase: result.found ? result.document : EditDocument()
                ) {
                case .pasted: pasted += 1
                case .unchanged, .deferred: break
                }
            }
            guard let self, let destination = self.destination else { return }
            self.finishPaste(pastedCount: pasted, skipped: skipped, destination: destination)
        }
    }

    private enum PasteOutcome { case pasted, unchanged, deferred }

    /// Paste to one target. With no `durableBase`, a target that has no resident session needs an
    /// asynchronous durable read first; a neutral or active-photo base is never substituted.
    private func pasteOrDefer(
        _ target: EditClipboardTarget, clipboard: EditClipboardPayload,
        destination: any EditClipboardDestination, durableBase: EditDocument? = nil
    ) -> PasteOutcome {
        let reference = target.sourceReference
        if destination.clipboardActiveSourceReference == reference {
            // Selection can advance before source preparation finishes. Restore the session
            // that owns the displayed source, rather than trusting the selected active ID.
            destination.activateClipboardAsset(reference.assetID)
            editor.activate(session: editor.session(for: reference.assetID), for: reference.assetID)
            applyToActiveDocument(clipboard, isRAW: target.isRAW, destination: destination)
            return .pasted
        }
        let base: EditDocument
        if let resident = editor.session(for: reference.assetID)?.document {
            base = resident
        } else if let durableBase {
            base = durableBase
        } else {
            return .deferred
        }
        let updated = clipboard.applying(
            to: base, destinationIsRAW: target.isRAW, categories: clipboardCategories)
        let lookChanged = adoptCopiedLook(for: reference, destination: destination)
        guard editor.apply(updated, to: reference.assetID, durableBase: base) else {
            guard lookChanged else { return .unchanged }
            destination.persistClipboardLookChange(updated, for: reference)
            return .pasted
        }
        destination.persistInactiveClipboardDocument(updated, for: reference)
        return .pasted
    }

    private func finishPaste(
        pastedCount: Int, skipped: [EditClipboardTarget], destination: any EditClipboardDestination
    ) {
        let completion = pasteCompletionMessage(photoCount: pastedCount)
        func withSkipped(_ message: String, name: (EditClipboardTarget) -> String) -> String {
            guard !skipped.isEmpty else { return message }
            return message + "; skipped \(skipped.count) whose saved edit could not be read: "
                + skipped.map(name).joined(separator: ", ")
        }
        func fileName(_ target: EditClipboardTarget) -> String {
            let reference = target.sourceReference
            return reference.url?.lastPathComponent ?? reference.assetID.description
        }
        report(
            withSkipped(completion, name: fileName),
            noticeMessage: withSkipped(pastedCount > 0 ? completion : "No photos changed") {
                $0.displayName ?? fileName($0)
            },
            isFailure: !skipped.isEmpty)
        destination.flushClipboardPersistence()
    }

    /// Suspends until a paste waiting on durable reads has finished.
    func waitForPendingPaste() async { await pasteTask?.value }

    /// Abandon a paste still waiting on durable reads; called by the owner during shutdown.
    func stop() {
        pasteTask?.cancel()
        pasteTask = nil
        copyTask?.cancel()
        copyTask = nil
    }

    private func applyToActiveDocument(
        _ clipboard: EditClipboardPayload, isRAW: Bool,
        destination: any EditClipboardDestination
    ) {
        let updated = clipboard.applying(
            to: destination.clipboardDocument, destinationIsRAW: isRAW,
            categories: clipboardCategories
        )
        let reference = destination.clipboardActiveSourceReference
        // Before the update, so the save it queues already sees the copied Look.
        let lookChanged = reference.map { adoptCopiedLook(for: $0, destination: destination) } ?? false
        let previous = destination.clipboardDocument
        destination.updateDocument { $0 = updated }
        if lookChanged, let reference, destination.clipboardDocument == previous {
            destination.persistClipboardLookChange(previous, for: reference)
        }
    }

    private func pasteCompletionMessage(photoCount: Int) -> String {
        let destination = photoCount == 1 ? "1 photo" : "\(photoCount) photos"
        let summary = categorySummary(allCategories: "edits")
        let result = photoCount > 0 ? "Pasted \(summary) to \(destination)" : "Pasted \(summary)"
        return clipboardCategories.contains(.retouch)
            ? "\(result); retouch sources resolve per photo" : result
    }

    private func categorySummary(allCategories: String) -> String {
        categorySummary(clipboardCategories, allCategories: allCategories)
    }

    private func categorySummary(
        _ categories: Set<EditClipboardPayload.Category>, allCategories: String
    ) -> String {
        if categories == Set(EditClipboardPayload.Category.allCases) { return allCategories }
        return categories.sorted { $0.title < $1.title }.map(\.title).joined(separator: ", ")
    }
}
