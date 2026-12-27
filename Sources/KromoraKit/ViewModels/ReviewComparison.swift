import Foundation

/// Review's transient before/after state. Presentation only: it moves the view model's comparison
/// switches and never writes the edit document.
@MainActor
struct ReviewComparison {
    /// An identity document has one frame for both labels, so `showOriginal` refuses it. The
    /// request is remembered for that asset only, and moves nothing but the label.
    private var identityOriginalAssetID: PhotoAssetID?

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

    mutating func toggleSideBySide(in viewModel: AppViewModel) {
        dismiss(in: viewModel)
        viewModel.toggleSideBySide()
    }

    /// Returns to the edited frame. Review calls this when it hands over to Edit or goes away, so
    /// Edit never opens on the Original.
    mutating func dismiss(in viewModel: AppViewModel) {
        identityOriginalAssetID = nil
        if viewModel.isShowingOriginal { viewModel.showOriginal(false) }
    }
}

/// The column geometry of the mobile Review and Edit workspace. Regular width docks a filmstrip
/// and a resizable inspector beside the canvas; everything else stacks them.
struct ReviewWorkspaceLayout: Equatable {
    static let minimumRegularWidth: CGFloat = 600
    static let filmstripWidth: CGFloat = 112
    static let resizeHandleWidth: CGFloat = 8
    static let inspectorWidthRange: ClosedRange<CGFloat> = 260...480
    /// The widest the inspector goes while it would leave the canvas less than this.
    static let minimumCanvasWidth: CGFloat = 240

    let width: CGFloat
    let isRegularSizeClass: Bool
    let preferredInspectorWidth: CGFloat

    var isRegular: Bool { isRegularSizeClass && width >= Self.minimumRegularWidth }

    /// The preferred width, limited by the space this window has. The preference itself is kept,
    /// so widening the window restores it.
    var inspectorWidth: CGFloat { clampedInspectorWidth(preferredInspectorWidth) }

    var canvasWidth: CGFloat {
        guard isRegular else { return width }
        return width - Self.filmstripWidth - Self.resizeHandleWidth - inspectorWidth
    }

    var allowsSideBySide: Bool {
        canvasWidth
            >= ReviewPaneLayout.minimumSideBySideWidth(isRegularSizeClass: isRegularSizeClass)
    }

    func clampedInspectorWidth(_ proposed: CGFloat) -> CGFloat {
        let available =
            width - Self.filmstripWidth - Self.resizeHandleWidth - Self.minimumCanvasWidth
        let upper = max(
            Self.inspectorWidthRange.lowerBound,
            min(Self.inspectorWidthRange.upperBound, available))
        return min(upper, max(Self.inspectorWidthRange.lowerBound, proposed))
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
