import Observation

/// Views that own the workspace and tools, which the router asks instead of the view model. The
/// Mac has none: its window follows `navigation` and the inspector state.
@MainActor
protocol KeyboardCommandHost: AnyObject {
    var showsLibrary: Bool { get }
    /// Brings the view model in line with what is on screen before a command reads it.
    func prepareForCommand()
    func showLibrary()
    func showEditor()
    func openRetouch()
    func closeCanvasTool()
    func export()
}

/// Why keyboard shortcuts must not reach the photo. Text entry wins over a covering sheet, so
/// Undo and the pasteboard keys still reach a field inside one.
enum KeyboardSuspension: Equatable, Sendable {
    case textEntry
    case covered

    init?(isEnteringText: Bool, isCovered: Bool) {
        if isEnteringText {
            self = .textEntry
        } else if isCovered {
            self = .covered
        } else {
            return nil
        }
    }
}

/// The text fields now being edited. A set, because focus moving between two fields may report
/// the second one before the first ends.
@MainActor
@Observable
final class TextEntryFocus {
    private var fields: Set<ObjectIdentifier> = []

    var isActive: Bool { !fields.isEmpty }

    func began(_ field: AnyObject) { fields.insert(ObjectIdentifier(field)) }
    func ended(_ field: AnyObject) { fields.remove(ObjectIdentifier(field)) }
}

/// The mobile shell's two places, and what a command asks of the editor's own views.
@MainActor
@Observable
final class MobileWorkspaceModel: KeyboardCommandHost {
    enum Stage: Equatable, Sendable {
        case library
        case edit
    }

    /// Something only the editor's local state can do. The editor takes it and clears it.
    enum EditorRequest: Equatable, Sendable {
        case openRetouch
        case closeCanvasTool
        case export
        case toggleInformation
    }

    var stage: Stage = .library
    var editorShowsInformation = false
    var editorRequest: EditorRequest?
    /// Set by the views that present their own sheets.
    var editorIsCovered = false
    var libraryIsCovered = false
    /// The Library's Export, which belongs to the shell.
    @ObservationIgnored var exportSelection: () -> Void = {}
    @ObservationIgnored private weak var viewModel: AppViewModel?

    func bind(_ viewModel: AppViewModel) {
        guard self.viewModel !== viewModel else { return }
        self.viewModel = viewModel
        // Another library has its own composition and selection; it opens on its grid.
        stage = .library
        editorRequest = nil
        editorIsCovered = false
        libraryIsCovered = false
    }

    var showsLibrary: Bool { stage == .library }

    /// Opening or importing a photo moves `navigation` to Edit while the Library is still shown.
    func prepareForCommand() {
        guard stage == .library, let viewModel, viewModel.navigation.isEdit else { return }
        _ = viewModel.navigate(to: .grid)
    }

    func open(_ assetID: PhotoAssetID, showsInformation: Bool = false) {
        guard let viewModel else { return }
        viewModel.openLibraryImageForEditing(assetID: assetID)
        // A refused open reports its own error and stays in the Library.
        guard viewModel.navigation.isEdit,
            viewModel.collection.selectedItem?.id == assetID
        else { return }
        editorShowsInformation = showsInformation
        stage = .edit
    }

    func showEditor() {
        guard stage == .library, let id = viewModel?.collection.selectedItem?.id else { return }
        open(id)
    }

    func showLibrary() {
        _ = viewModel?.navigate(to: .grid)
        stage = .library
    }

    func openRetouch() { request(.openRetouch) }
    func closeCanvasTool() { request(.closeCanvasTool) }
    func toggleInformation() { request(.toggleInformation) }

    func export() {
        if stage == .library { exportSelection() } else { request(.export) }
    }

    private func request(_ request: EditorRequest) {
        guard stage == .edit else { return }
        editorRequest = request
    }
}
