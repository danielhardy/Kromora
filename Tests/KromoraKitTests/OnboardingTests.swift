import XCTest
@testable import KromoraKit

final class OnboardingTests: XCTestCase {
    func testBundledSampleLibraryHasThreeReadablePhotosAndMatchingManifest() throws {
        let urls = StarterSampleLibrary.urls
        XCTAssertEqual(urls.count, 3)
        for url in urls {
            XCTAssertTrue(FileManager.default.isReadableFile(atPath: url.path))
            XCTAssertGreaterThan(try Data(contentsOf: url).count, 10_000)
        }
        let manifestURL = KromoraKitResourceBundle.bundle.url(
            forResource: "manifest", withExtension: "json", subdirectory: "KromoraResources/SamplePhotos")
        XCTAssertNotNil(manifestURL)
        let manifest = try XCTUnwrap(manifestURL)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        let photos = try XCTUnwrap(json["photos"] as? [[String: Any]])
        XCTAssertEqual(photos.compactMap { $0["resource"] as? String }, urls.map(\.lastPathComponent))
    }

    @MainActor
    func testGuidedEditStepsMakeBoundedSingleDocumentAdjustments() {
        XCTAssertEqual(GuidedEditStep.all.map(\.id), ["exposure", "shadows", "contrast"])
        var document = EditDocument()
        for step in GuidedEditStep.all { step.apply(&document) }
        XCTAssertEqual(document.light.exposure, 0.35, accuracy: 0.0001)
        XCTAssertEqual(document.light.shadows, 22, accuracy: 0.0001)
        XCTAssertEqual(document.light.contrast, 0.12, accuracy: 0.0001)
    }

    func testLightControlsHaveContextualExplanations() {
        for control in LightControl.allCases {
            XCTAssertFalse(control.explanation.isEmpty, "Missing help for \(control.title)")
        }
    }

    func testResetReplaysWelcomeWithoutTouchingOtherDefaults() {
        let suiteName = "KromoraKitTests.Onboarding-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("keep", forKey: "unrelated")
        defaults.set(true, forKey: FirstRunOnboarding.hasSeenWelcomeKey)

        FirstRunOnboarding.reset(in: defaults)

        XCTAssertFalse(defaults.bool(forKey: FirstRunOnboarding.hasSeenWelcomeKey))
        XCTAssertEqual(defaults.string(forKey: "unrelated"), "keep")

        XCTAssertTrue(FirstRunOnboarding.shouldPresentWelcome(in: defaults))

        // ContentView presents on appear via shouldPresentWelcome and calls markWelcomeSeen on dismiss.
        FirstRunOnboarding.markWelcomeSeen(in: defaults)
        XCTAssertFalse(FirstRunOnboarding.shouldPresentWelcome(in: defaults))
        XCTAssertEqual(defaults.string(forKey: "unrelated"), "keep")

        FirstRunOnboarding.reset(in: defaults)
        XCTAssertTrue(FirstRunOnboarding.shouldPresentWelcome(in: defaults))
    }

    func testWelcomeHeaderUsesApplicationIconInsteadOfApertureSymbol() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/KromoraKit/Views/OnboardingViews.swift"),
            encoding: .utf8
        )
        let welcome = try XCTUnwrap(source.components(separatedBy: "struct WelcomeView").last)

        XCTAssertTrue(welcome.contains("Image(nsImage: NSApplication.shared.applicationIconImage)"))
        XCTAssertTrue(welcome.contains(".accessibilityHidden(true)"))
        XCTAssertFalse(welcome.contains("camera.aperture"))
    }
}

@MainActor
final class QuickTourPreparationTests: TempDirectoryTestCase {
    private func prepareTour(_ viewModel: AppViewModel) async -> Bool {
        await withCheckedContinuation { continuation in
            StarterSampleLibrary.prepareTour(viewModel: viewModel) {
                continuation.resume(returning: $0)
            }
        }
    }

    func testEmptyLibraryImportsSamplesBeforeStartingTour() async throws {
        let packageURL = tempDirectory.appendingPathComponent("Tour.kromoralibrary")
        let scheduler = ImageWorkScheduler()
        let session = try PortableLibrarySession(
            at: packageURL, indexURL: tempDirectory.appendingPathComponent("index.sqlite"),
            scheduler: scheduler)
        let viewModel = makeAppViewModel(portablePackageURL: packageURL, portableLibrarySession: session)

        let ready = await prepareTour(viewModel)

        XCTAssertTrue(ready, viewModel.statusMessage)
        XCTAssertEqual(viewModel.portableLibrary?.assetCount, StarterSampleLibrary.urls.count)
        XCTAssertNotNil(viewModel.collection.selectedItem)

        XCTAssertTrue(viewModel.navigate(to: .grid))
        viewModel.inspectorState.isPresented = false
        WorkflowTourView.showEdit(viewModel: viewModel)
        XCTAssertTrue(viewModel.navigation.isEdit)
        XCTAssertTrue(viewModel.inspectorState.isPresented)
    }

    func testPopulatedLibraryDoesNotImportSamples() async throws {
        let packageURL = tempDirectory.appendingPathComponent("Tour.kromoralibrary")
        let scheduler = ImageWorkScheduler()
        let session = try PortableLibrarySession(
            at: packageURL, indexURL: tempDirectory.appendingPathComponent("index.sqlite"),
            scheduler: scheduler)
        let viewModel = makeAppViewModel(portablePackageURL: packageURL, portableLibrarySession: session)
        let photo = try Fixtures.writeGradientPNG(
            width: 16, height: 16, named: "existing.png", in: tempDirectory)
        await viewModel.openImagesAndWait(urls: [photo])

        let ready = await prepareTour(viewModel)

        XCTAssertTrue(ready, viewModel.statusMessage)
        XCTAssertEqual(viewModel.portableLibrary?.assetCount, 1)
    }

    func testWelcomeSamplesOpenWithEditSidebar() async throws {
        let packageURL = tempDirectory.appendingPathComponent("Samples.kromoralibrary")
        let scheduler = ImageWorkScheduler()
        let session = try PortableLibrarySession(
            at: packageURL, indexURL: tempDirectory.appendingPathComponent("index.sqlite"),
            scheduler: scheduler)
        let viewModel = makeAppViewModel(portablePackageURL: packageURL, portableLibrarySession: session)
        viewModel.inspectorState.isPresented = false

        let outcome: ImportOutcomeSummary? = await withCheckedContinuation { continuation in
            StarterSampleLibrary.openForEditing(viewModel: viewModel) {
                continuation.resume(returning: $0)
            }
        }

        XCTAssertEqual(outcome?.imported, StarterSampleLibrary.urls.count)
        XCTAssertTrue(viewModel.navigation.isEdit)
        XCTAssertNotNil(viewModel.collection.selectedItem)
        XCTAssertTrue(viewModel.inspectorState.isPresented)
    }

    func testUnavailableLibraryDoesNotStartTour() async {
        let viewModel = makeAppViewModel(defersLibraryOpen: true)

        let ready = await prepareTour(viewModel)

        XCTAssertFalse(ready)
    }
}
