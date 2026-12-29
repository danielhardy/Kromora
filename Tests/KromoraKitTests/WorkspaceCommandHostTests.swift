import CoreImage
import UniformTypeIdentifiers
import XCTest

@testable import KromoraKit

/// The mobile shell's command host and item-provider drops over a real view model. The code is
/// shared, so the Mac host exercises it; `makeAppViewModel` is Mac-only.
@MainActor
final class WorkspaceCommandHostTests: TempDirectoryTestCase {
    private func makeViewModel() -> AppViewModel {
        makeAppViewModel(
            engine: FakeRenderEngine(),
            editStore: makeInMemoryEditStore(),
            portablePackageURL: tempDirectory.appendingPathComponent(
                "Host.kromoralibrary", isDirectory: true))
    }

    /// A shell showing the Library over a photo left open in the editor, as after an import.
    private func makeLibraryWorkspace() -> (
        AppViewModel, MobileWorkspaceModel, KeyboardCommandRouter
    ) {
        let viewModel = makeViewModel()
        viewModel.sourceImage = CIImage(color: .gray)
            .cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        viewModel.navigation.move(to: .edit)
        let workspace = MobileWorkspaceModel()
        workspace.bind(viewModel)
        let router = KeyboardCommandRouter(viewModel: viewModel)
        router.host = workspace
        return (viewModel, workspace, router)
    }

    func testLibraryStageOffersNothingThatWouldChangeTheHiddenPhoto() {
        let (viewModel, _, _) = makeLibraryWorkspace()

        let context = KeyboardContext(viewModel, showsLibrary: true)
        XCTAssertFalse(context.hasImage)
        XCTAssertFalse(context.canAutoAdjust)
        XCTAssertTrue(context.isGrid)
        XCTAssertFalse(KeyboardCommand.toggleCrop.isAvailable(in: context))
        XCTAssertFalse(KeyboardCommand.toggleRetouch.isAvailable(in: context))

        let availability = MenuCommandAvailability(viewModel, showsLibrary: true)
        for command in [MenuCommand.resetPhoto, .selectiveCopy, .copyAllEdits, .saveLook] {
            XCTAssertFalse(availability.isEnabled(command), "\(command)")
        }
        XCTAssertTrue(MenuCommandAvailability(viewModel, showsLibrary: false).isEnabled(.resetPhoto))
    }

    func testCropKeyInTheLibraryIsAClaimedNoOpAndSyncsNavigation() {
        let (viewModel, workspace, router) = makeLibraryWorkspace()
        XCTAssertTrue(router.perform(KeyInput(.character("c"))))
        XCTAssertFalse(viewModel.isCropToolActive)
        XCTAssertEqual(workspace.stage, .library)
    }

    func testRetouchAndExportGoToTheViewsThatOwnThem() {
        let (_, workspace, router) = makeLibraryWorkspace()
        var exportedSelection = 0
        workspace.exportSelection = { exportedSelection += 1 }

        workspace.export()
        XCTAssertEqual(exportedSelection, 1)
        workspace.openRetouch()
        XCTAssertNil(workspace.editorRequest, "no editor to take it")

        workspace.stage = .edit
        XCTAssertTrue(router.perform(KeyInput(.character("q"))))
        XCTAssertEqual(workspace.editorRequest, .openRetouch)
        router.perform(MenuCommand.export)
        XCTAssertEqual(workspace.editorRequest, .export)
        XCTAssertEqual(exportedSelection, 1)
    }

    func testLibraryKeyAndEscapeLeaveTheEditor() {
        let (_, workspace, router) = makeLibraryWorkspace()
        workspace.stage = .edit
        XCTAssertTrue(router.perform(KeyInput(.character("g"))))
        XCTAssertEqual(workspace.stage, .library)

        workspace.stage = .edit
        XCTAssertTrue(router.perform(KeyInput(.escape)))
        XCTAssertEqual(workspace.stage, .library)
    }

    func testAnotherLibraryOpensOnItsGrid() {
        let (_, workspace, _) = makeLibraryWorkspace()
        workspace.stage = .edit
        workspace.editorIsCovered = true
        workspace.bind(makeViewModel())
        XCTAssertEqual(workspace.stage, .library)
        XCTAssertFalse(workspace.editorIsCovered)
    }

    func testARefusedDropChangesNothing() {
        let viewModel = makeViewModel()
        let status = viewModel.statusMessage
        let text = NSItemProvider(object: "not a photo" as NSString)
        XCTAssertFalse(viewModel.handleDrop(providers: [text]))
        XCTAssertFalse(viewModel.handleDrop(providers: []))
        XCTAssertEqual(viewModel.statusMessage, status)
        XCTAssertTrue(viewModel.collection.items.isEmpty)
    }

    func testAFailedDropImportsNothing() async throws {
        let viewModel = makeViewModel()
        let failing = NSItemProvider()
        failing.registerFileRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier, visibility: .all
        ) { completion in
            completion(nil, false, CocoaError(.fileReadNoPermission))
            return nil
        }
        XCTAssertTrue(viewModel.handleDrop(providers: [failing]))
        try await waitUntil("the drop to report") {
            viewModel.statusMessage.hasPrefix("Photos drop")
        }
        XCTAssertTrue(viewModel.collection.items.isEmpty)
    }

    func testPartiallyFailedDropImportsNothing() async throws {
        let viewModel = makeViewModel()
        let url = try Fixtures.writeGradientPNG(
            width: 16, height: 12, named: "good.png", in: tempDirectory)
        let good = NSItemProvider()
        good.registerFileRepresentation(
            forTypeIdentifier: UTType.png.identifier, visibility: .all
        ) { completion in
            completion(url, false, nil)
            return nil
        }
        let failing = NSItemProvider()
        failing.suggestedName = "broken"
        failing.registerFileRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier, visibility: .all
        ) { completion in
            completion(nil, false, CocoaError(.fileReadNoPermission))
            return nil
        }

        XCTAssertTrue(viewModel.handleDrop(providers: [good, failing]))
        try await waitUntil("the drop failure to be reported") {
            viewModel.statusMessage.hasPrefix("Photos drop")
        }
        XCTAssertTrue(viewModel.statusMessage.contains("1 failed"))
        XCTAssertTrue(viewModel.collection.items.isEmpty)
    }

    func testADroppedImageIsImported() async throws {
        let viewModel = makeViewModel()
        let url = try Fixtures.writeGradientPNG(
            width: 16, height: 12, named: "dropped.png", in: tempDirectory)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.png.identifier, visibility: .all
        ) { completion in
            completion(url, false, nil)
            return nil
        }
        XCTAssertTrue(viewModel.handleDrop(providers: [provider]))
        try await waitUntil("the photo to arrive") { viewModel.collection.items.count == 1 }
    }

    /// The provider answers off the main actor, then the folder takes the Files import path.
    func testADroppedFolderOpensItsImportReview() async throws {
        let viewModel = makeViewModel()
        let folder = tempDirectory.appendingPathComponent("card", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Fixtures.writeGradientPNG(width: 8, height: 8, named: "a.png", in: folder)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.folder.identifier, fileOptions: .openInPlace,
            visibility: .all
        ) { completion in
            DispatchQueue.global().async { completion(folder, true, nil) }
            return nil
        }
        XCTAssertTrue(viewModel.handleDrop(providers: [provider]))
        try await waitUntil("the folder review") { viewModel.isRemovableMediaSelectorPresented }
    }

    private func waitUntil(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else {
                throw TestSynchronizationError.timedOut(description, "state did not settle")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
