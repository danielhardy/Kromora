import Foundation

/// Review's transient before/after state. Presentation only: it moves the view model's comparison
/// switches and never writes the edit document.
@MainActor
struct ReviewComparison {
    /// An identity document has one frame for both labels, so `showOriginal` refuses it. The
    /// request is remembered for that asset only, and moves nothing but the label.
    private var identityOriginalAssetID: PhotoAssetID?
    /// Set while a touch hold is showing the Original, and says whether it set side-by-side aside.
    private var holdSuspendedSideBySide: Bool?

    func showsOriginal(in viewModel: AppViewModel) -> Bool {
        if viewModel.isShowingOriginal { return true }
        guard let identityOriginalAssetID, !viewModel.isComparisonAvailable else { return false }
        return identityOriginalAssetID == viewModel.collection.selectedItem?.id
    }

    mutating func toggle(in viewModel: AppViewModel) {
        let show = !showsOriginal(in: viewModel)
        if viewModel.isSideBySide { viewModel.toggleSideBySide() }
        identityOriginalAssetID = nil
        if viewModel.isComparisonAvailable {
            viewModel.showOriginal(show)
        } else if show {
            identityOriginalAssetID = viewModel.collection.selectedItem?.id
        }
    }

    /// Shows the Original for as long as a touch stays on the photo. An identity photo is refused,
    /// and an Original that something else is already showing stays that owner's to release.
    mutating func beginHold(in viewModel: AppViewModel) {
        guard holdSuspendedSideBySide == nil, !viewModel.isShowingOriginal,
            viewModel.isComparisonAvailable
        else { return }
        // A window too narrow to split shows one photo while the preference is still on.
        let suspendsSideBySide = viewModel.isSideBySide
        if suspendsSideBySide { viewModel.toggleSideBySide() }
        viewModel.showOriginal(true)
        holdSuspendedSideBySide = suspendsSideBySide
    }

    /// Releases what `beginHold` showed. Safe to repeat.
    mutating func endHold(in viewModel: AppViewModel) {
        guard let suspendedSideBySide = holdSuspendedSideBySide else { return }
        holdSuspendedSideBySide = nil
        if viewModel.isShowingOriginal { viewModel.showOriginal(false) }
        guard suspendedSideBySide, !viewModel.isSideBySide else { return }
        // With no source loaded (a photo switch) only the preference can be put back.
        if !viewModel.toggleSideBySide() { viewModel.isSideBySide = true }
    }

    mutating func toggleSideBySide(in viewModel: AppViewModel) {
        dismiss(in: viewModel)
        viewModel.toggleSideBySide()
    }

    /// Returns to the edited frame. Review calls this when it hands over to Edit or goes away, so
    /// Edit never opens on the Original.
    mutating func dismiss(in viewModel: AppViewModel) {
        endHold(in: viewModel)
        identityOriginalAssetID = nil
        if viewModel.isShowingOriginal { viewModel.showOriginal(false) }
    }
}

/// The pane geometry of Review's canvas. Gestures arrive in canvas coordinates, while the shared
/// navigation is expressed in one pane's viewport.
struct ReviewPaneLayout: Equatable {
    /// Regular width accepts narrower panes: its docked columns leave less canvas.
    static func minimumSideBySideWidth(isRegularSizeClass: Bool) -> CGFloat {
        isRegularSizeClass ? 560 : 720
    }
    static let paneSpacing: CGFloat = 2
    static let dividerWidth: CGFloat = 1
    private static let gap = paneSpacing * 2 + dividerWidth

    let canvasSize: CGSize
    let isSplit: Bool

    var paneSize: CGSize {
        guard isSplit else { return canvasSize }
        return CGSize(width: max(0, (canvasSize.width - Self.gap) / 2), height: canvasSize.height)
    }

    /// The location inside whichever pane holds `canvasPoint`.
    func panePoint(for canvasPoint: CGPoint) -> CGPoint {
        let trailingPaneOrigin = paneSize.width + Self.gap
        guard isSplit, canvasPoint.x >= paneSize.width + Self.gap / 2 else { return canvasPoint }
        return CGPoint(x: canvasPoint.x - trailingPaneOrigin, y: canvasPoint.y)
    }
}
