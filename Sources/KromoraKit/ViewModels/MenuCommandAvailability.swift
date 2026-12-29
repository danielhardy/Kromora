import Foundation

/// File-menu commands that act on the open photo or the library selection. The menu bar reaches
/// them through the focused `KeyboardCommandRouter` instead of a notification, so a command with
/// nothing to act on is disabled rather than silently doing nothing.
enum MenuCommand: Equatable, Sendable {
    case export
    case editInExternalEditor
    case exportOriginalWithSettings
    case resetPhoto
    case selectiveCopy
    case copyAllEdits
    case pasteEdits
    case saveLook
    case deleteSelectedPhotos
}

/// Maps app state to File/Edit menu enablement and titles. Pure value logic so every case is
/// testable without a window; `AppViewModel` is read only by `init(_:)`.
struct MenuCommandAvailability: Equatable, Sendable {
    var hasPhoto = false
    var isGrid = false
    var selectionCount = 0
    var canPaste = false
    var canUndo = false
    var canRedo = false
    /// False while the library package is opening or failed to open; every library-dependent
    /// command (import, open, export, delete) is disabled until it is true.
    var isLibraryReady = true
    /// True while a single export, batch, Share render, or original bundle is running; starting
    /// another is refused rather than queued.
    var isExportBusy = false
    var undoActionName: String?
    var redoActionName: String?

    init(
        hasPhoto: Bool = false,
        isGrid: Bool = false,
        selectionCount: Int = 0,
        canPaste: Bool = false,
        canUndo: Bool = false,
        canRedo: Bool = false,
        isLibraryReady: Bool = true,
        isExportBusy: Bool = false,
        undoActionName: String? = nil,
        redoActionName: String? = nil
    ) {
        self.hasPhoto = hasPhoto
        self.isGrid = isGrid
        self.selectionCount = selectionCount
        self.canPaste = canPaste
        self.canUndo = canUndo
        self.canRedo = canRedo
        self.isLibraryReady = isLibraryReady
        self.isExportBusy = isExportBusy
        self.undoActionName = undoActionName
        self.redoActionName = redoActionName
    }

    /// `showsLibrary` is the mobile shell's workspace (see `KeyboardContext`).
    @MainActor
    init(_ vm: AppViewModel, showsLibrary: Bool? = nil) {
        let selection = vm.collection.selection
        self.init(
            hasPhoto: showsLibrary != true && vm.sourceImage != nil,
            isGrid: showsLibrary ?? vm.navigation.isGrid,
            selectionCount: selection.selectedIDs.isEmpty
                ? (selection.activeID == nil ? 0 : 1) : selection.selectedIDs.count,
            canPaste: vm.canPasteEdits,
            canUndo: vm.canUndo,
            canRedo: vm.canRedo,
            isLibraryReady: vm.canImportIntoPortableLibrary,
            isExportBusy: vm.isExporting,
            undoActionName: vm.undoActionName,
            redoActionName: vm.redoActionName
        )
    }

    /// Menu commands must fail closed when no scene is focused and no availability was published.
    static func isLibraryReady(_ availability: Self?) -> Bool {
        availability?.isLibraryReady == true
    }

    static func isTransferAvailable(_ availability: Self?) -> Bool {
        guard let availability else { return false }
        return availability.isLibraryReady && !availability.isExportBusy
    }

    func isEnabled(_ command: MenuCommand) -> Bool {
        guard isLibraryReady else { return false }
        return switch command {
        case .export:
            (selectionCount > 0 || hasPhoto) && !isExportBusy
        case .editInExternalEditor, .exportOriginalWithSettings:
            hasPhoto && !isExportBusy
        case .resetPhoto, .selectiveCopy, .copyAllEdits, .saveLook:
            hasPhoto
        case .pasteEdits:
            canPaste && (hasPhoto || selectionCount > 0)
        case .deleteSelectedPhotos:
            isGrid && selectionCount > 0
        }
    }

    var undoTitle: String { Self.title("Undo", actionName: undoActionName) }
    var redoTitle: String { Self.title("Redo", actionName: redoActionName) }

    private static func title(_ verb: String, actionName: String?) -> String {
        guard let actionName, !actionName.isEmpty else { return verb }
        return "\(verb) \(actionName)"
    }
}
