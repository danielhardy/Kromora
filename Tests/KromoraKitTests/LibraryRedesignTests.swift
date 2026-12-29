import CoreGraphics
import XCTest

@testable import KromoraKit

/// KRMA-1470 and KRMA-1471: the shared Library views' logic — window layout, grid settings, photo
/// and selection actions, filter and empty messages, and the preview loader.
@MainActor
final class LibraryRedesignTests: XCTestCase {
    private let first = PhotoAssetID(rawValue: "portable:11111111-1111-1111-1111-111111111111")
    private let second = PhotoAssetID(rawValue: "portable:22222222-2222-2222-2222-222222222222")

    // MARK: Layout

    func testWindowLayoutFollowsTheWindowsSizeAlone() {
        let phone = LibraryWindowLayout(size: CGSize(width: 390, height: 750), showsFullGrid: false)
        XCTAssertFalse(phone.isSideBySide)
        XCTAssertEqual(phone.columns, 3)
        XCTAssertFalse(phone.showsRatingControls)
        XCTAssertNotNil(phone.previewHeight)

        let tall = LibraryWindowLayout(size: CGSize(width: 834, height: 1120), showsFullGrid: false)
        XCTAssertEqual(tall.columns, 5)
        XCTAssertTrue(tall.showsRatingControls)

        let wide = LibraryWindowLayout(size: CGSize(width: 1194, height: 760), showsFullGrid: false)
        XCTAssertTrue(wide.isSideBySide)
        XCTAssertEqual(wide.columns, 3)
        XCTAssertEqual(wide.gridWidth, 390)

        let sideways = LibraryWindowLayout(
            size: CGSize(width: 750, height: 340), showsFullGrid: false)
        XCTAssertTrue(sideways.isSideBySide)
        XCTAssertLessThan(try XCTUnwrap(sideways.gridWidth), 390)
    }

    func testTheFullGridDropsThePreviewAndWidens() {
        let wide = LibraryWindowLayout(size: CGSize(width: 1194, height: 760), showsFullGrid: true)
        XCTAssertFalse(wide.showsPreview)
        XCTAssertEqual(wide.columns, 7)
        XCTAssertNil(wide.gridWidth)
        XCTAssertEqual(
            LibraryWindowLayout(size: CGSize(width: 834, height: 1120), showsFullGrid: true)
                .columns,
            5)
        XCTAssertEqual(
            LibraryWindowLayout(size: CGSize(width: 390, height: 750), showsFullGrid: true).columns,
            3)
    }

    // MARK: Grid settings

    func testTheStandardGridKeepsTheMacValues() {
        let style = LibraryGridStyle.standard
        XCTAssertEqual(style.layout, LibraryGridLayout())
        XCTAssertEqual(style.layout.minimumCellEdge, 200)
        XCTAssertEqual(style.layout.captionHeight, LibraryGridLayout.captionBlock)
        XCTAssertEqual(style.contentPadding, 16)
        XCTAssertEqual(style.cellStyle, .captioned)
        XCTAssertTrue(style.showsHeader)
        XCTAssertEqual(style.bottomInset, 0)
    }

    func testTheCompactGridFillsItsColumnsWithoutCaptions() {
        let layout = LibraryGridStyle.compact(columns: 3, bottomInset: 76).layout
        let metrics = layout.metrics(for: 390)
        XCTAssertEqual(metrics.columns, 3)
        XCTAssertEqual(metrics.cellEdge, (390.0 - 4) / 3, accuracy: 0.001)
        XCTAssertEqual(layout.rowHeight(for: metrics), metrics.cellEdge)
        // A wide column is not capped at the Mac's largest cell.
        XCTAssertEqual(
            LibraryGridStyle.compact(columns: 1, bottomInset: 0).layout.metrics(for: 500).cellEdge,
            500)
    }

    // MARK: Actions

    private func menuState(selectionCount: Int = 1) -> LibraryContextMenuState {
        let selected: Set<PhotoAssetID> = selectionCount == 1 ? [first] : [first, second]
        var state = LibraryContextMenuState(
            target: .resolve(contextID: first, selectedIDs: selected, activeID: first))
        state.isPackagePhoto = true
        return state
    }

    func testHoldMenuLeadsWithStarsFlagsInfoAndEdit() {
        let sections = PhotoAction.sections(
            flag: .pick, rating: 2, state: menuState(), includesExport: false)
        XCTAssertEqual(sections[0].map(\.kind), (1...5).map { .rating($0) })
        XCTAssertEqual(
            sections[0].map(\.symbol), ["star.fill", "star.fill", "star", "star", "star"])
        XCTAssertEqual(sections[1].map(\.title), ["Remove Pick", "Reject", "Info", "Edit"])
        XCTAssertEqual(sections[1].first?.kind, .flag(.none))

        let rest = sections.dropFirst(2).flatMap { $0 }.map(\.kind)
        XCTAssertEqual(
            rest,
            [
                .library(.copyImage), .library(.copyEditSettings),
                .library(.pasteEditSettings), .library(.createVirtualCopy), .library(.share),
                .library(.deleteFromLibrary),
            ])
        XCTAssertEqual(sections.last?.first?.isDestructive, true)
    }

    func testHoldMenuKeepsSelectionWideTitlesAndAvailability() {
        let sections = PhotoAction.sections(
            flag: .none, rating: 0, state: menuState(selectionCount: 2), includesExport: true)
        let actions = sections.flatMap { $0 }
        XCTAssertTrue(actions.contains { $0.title == "Delete 2 Photos from Library…" })
        XCTAssertTrue(actions.contains { $0.kind == .library(.export) })
        XCTAssertEqual(
            actions.first { $0.kind == .library(.pasteEditSettings) }?.isEnabled, false,
            "Nothing is copied yet.")
    }

    // MARK: Filters, empty messages and selection

    func testEmptyMessageNamesTheFilterThatEmptiedTheGrid() {
        var query = LibraryQuery.all
        XCTAssertNil(LibraryEmptyMessage(query: query), "An unfiltered library keeps its own.")

        query.filter.flag = .picks
        XCTAssertEqual(LibraryEmptyMessage(query: query), .noPicks)
        XCTAssertEqual(LibraryEmptyMessage.noPicks.title, "No picks yet")
        XCTAssertEqual(LibraryEmptyMessage.noPicks.actionTitle, "Show All Photos")

        query.filter.flag = .rejected
        XCTAssertEqual(LibraryEmptyMessage(query: query), .nothingRejected)
        XCTAssertEqual(LibraryEmptyMessage.nothingRejected.title, "Nothing rejected")
        XCTAssertEqual(LibraryEmptyMessage.nothingRejected.actionTitle, "Show All Photos")

        // Picking more would not help while something else is also narrowing the grid.
        query.searchText = "beach"
        XCTAssertEqual(LibraryEmptyMessage(query: query), .noMatches)
        query = .all
        query.filter.rating = .minimum(3)
        XCTAssertEqual(LibraryEmptyMessage(query: query), .noMatches)
    }

    func testFilterBarNamesItsThreeCollections() {
        XCTAssertEqual(
            LibraryShellState.Collection.allCases.map(LibraryFilterBar.title(for:)),
            ["All", "Picks", "Rejected"])
    }

    private func selectionActions(
        count: Int, hasSource: Bool = true, canPaste: Bool = false, isExportBusy: Bool = false
    ) -> PhotoSelectionActions {
        var menu = menuState(selectionCount: count)
        menu.canPaste = canPaste
        menu.isExportBusy = isExportBusy
        return PhotoSelectionActions(menu: menu, count: count, hasSource: hasSource)
    }

    func testSelectionBarOffersNothingWithoutASelection() {
        let actions = selectionActions(count: 0, hasSource: false, canPaste: true)
        XCTAssertTrue(PhotoSelectionActions.Action.allCases.allSatisfy { !actions.isEnabled($0) })
        XCTAssertEqual(PhotoSelectionActions.title(for: 0), "Select Photos")
        XCTAssertEqual(PhotoSelectionActions.title(for: 3), "3 Selected")
    }

    func testSelectionBarActsOnEverySelectedPhoto() {
        let actions = selectionActions(count: 2)
        for action: PhotoSelectionActions.Action in [
            .pick, .reject, .clearFlag, .rate, .export, .copyEdits, .copyImages, .share, .delete,
        ] {
            XCTAssertTrue(actions.isEnabled(action), "\(action)")
        }
        XCTAssertFalse(actions.isEnabled(.pasteEdits), "Nothing is copied yet.")
        XCTAssertFalse(actions.isEnabled(.virtualCopy), "One virtual copy at a time.")
        XCTAssertTrue(selectionActions(count: 1).isEnabled(.virtualCopy))
        XCTAssertTrue(selectionActions(count: 2, canPaste: true).isEnabled(.pasteEdits))

        let busy = selectionActions(count: 2, isExportBusy: true)
        XCTAssertFalse(busy.isEnabled(.export))
        XCTAssertFalse(busy.isEnabled(.share))
        XCTAssertTrue(busy.isEnabled(.pick))
    }

    // MARK: Preview

    private func document(exposure: Double) -> EditDocument {
        var document = EditDocument()
        document.light.exposure = exposure
        return document
    }

    private func plan(
        _ document: EditDocument, width: Int, gate: Gate? = nil
    ) -> LibraryPreviewPlan {
        let image = Self.image(width: width)
        return LibraryPreviewPlan(document: document, resolvesLook: true) {
            await gate?.wait()
            return image
        }
    }

    private static func image(width: Int) -> CGImage {
        CGContext(
            data: nil, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!.makeImage()!
    }

    func testASupersededLoadNeverPublishesItsPhoto() async {
        let gate = Gate()
        var requested: [PhotoAssetID] = []
        let model = LibraryPreviewModel { [first] id in
            requested.append(id)
            return self.plan(
                EditDocument(), width: id == first ? 1 : 2, gate: id == first ? gate : nil)
        }
        model.show(first, revision: nil)
        while requested.isEmpty { await Task.yield() }
        model.show(second, revision: nil)
        XCTAssertNil(model.image)
        await gate.open()
        await model.settle()

        XCTAssertEqual(model.assetID, second)
        XCTAssertEqual(model.image?.width, 2)
        XCTAssertFalse(model.isLoading)
    }

    func testPhotosPassedOverAreNotLoaded() async {
        var requested: [PhotoAssetID] = []
        let model = LibraryPreviewModel { id in
            requested.append(id)
            return self.plan(EditDocument(), width: 1)
        }
        model.show(first, revision: nil)
        model.show(second, revision: nil)
        await model.settle()
        XCTAssertEqual(requested, [second])
    }

    func testAnEditReplacesTheImageAndAnUnchangedDocumentDoesNot() async {
        var current = EditDocument()
        var width = 1
        var renders = 0
        let model = LibraryPreviewModel { _ in
            let document = current
            let image = Self.image(width: width)
            renders += 1
            return LibraryPreviewPlan(document: document, resolvesLook: true) { image }
        }
        model.show(first, revision: "a")
        await model.settle()
        XCTAssertTrue(model.isUnedited)

        width = 2
        model.show(first, revision: "b")
        await model.settle()
        XCTAssertEqual(model.image?.width, 1, "The same document keeps the rendered image.")

        current = document(exposure: 1)
        model.show(first, revision: "c")
        await model.settle()
        XCTAssertEqual(model.image?.width, 2)
        XCTAssertFalse(model.isUnedited)
        XCTAssertEqual(renders, 3)
    }

    private actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }
}
