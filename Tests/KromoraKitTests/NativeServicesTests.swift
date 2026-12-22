import XCTest

@testable import KromoraKit

/// P1-05: the shared composition takes its native services through `NativeServices`. A platform
/// without an implementation gets fail-closed services, and the shell reacts to value events from
/// whatever lifecycle source the platform root supplies.
@MainActor
final class NativeServicesTests: TempDirectoryTestCase {
    // MARK: - Fail-closed services

    func testUnavailableSheetsCancelEveryRequest() async {
        let sheets = NativeServices.unavailable.sheets
        let save = await sheets.chooseSaveURL(SaveURLRequest(title: "Save"))
        let open = await sheets.chooseOpenURLs(OpenURLRequest(title: "Open"))
        let confirmed = await sheets.confirm(
            message: "Take over?", informativeText: "", style: .warning, buttons: ["Yes", "No"])
        XCTAssertNil(save)
        XCTAssertNil(open)
        XCTAssertFalse(confirmed, "an unavailable presenter must never accept a confirmation")
    }

    func testUnavailableFileDialogChoosesNothing() async {
        let dialog = NativeServices.unavailable.fileDialog
        let images = await dialog.chooseImages(startingAt: nil)
        let folder = await dialog.chooseFolder(
            title: "Folder", prompt: "Choose", startingAt: nil, canCreateDirectories: false)
        let library = await dialog.chooseLibraryPackage(
            title: "Library", prompt: "Use", startingAt: nil)
        XCTAssertNil(images)
        XCTAssertNil(folder)
        XCTAssertNil(library)
    }

    func testUnavailableExportDeliveryReportsNothingDelivered() async {
        let delivery = NativeServices.unavailable.exportDelivery
        let file = await delivery.chooseExternalEditorFile(
            suggestedName: "Photo.tiff", directory: nil)
        let bundle = await delivery.chooseOriginalBundleLocation(directory: nil)
        let metadata = await delivery.confirmOriginalBundleMetadata(
            message: "", informativeText: "", buttons: ["Keep", "Strip"])
        XCTAssertNil(file)
        XCTAssertNil(bundle)
        XCTAssertFalse(metadata)
        XCTAssertFalse(
            delivery.writeToPasteboard([Data([1])]), "the clipboard refuses, so no copy is claimed")
        let share = ExportShare(
            directory: tempDirectory, files: [], copy: {}, finish: {})
        XCTAssertFalse(
            delivery.presentShare(share), "there is nowhere to show Share, so the session ends")
    }

    func testUnavailableLifecycleIsInactiveAndSilent() {
        let lifecycle = NativeServices.unavailable.lifecycle
        var events: [ApplicationLifecycleEvent] = []
        let subscription = lifecycle.observe { events.append($0) }
        subscription.cancel()
        subscription.cancel()
        XCTAssertFalse(
            lifecycle.isApplicationActive, "speculative work never runs without a real signal")
        XCTAssertEqual(events, [])
    }

    func testUnavailableReviewPresenterNeverAsks() {
        let presenter = NativeServices.unavailable.reviewPresenter
        XCTAssertTrue(presenter.isWindowCovered)
        XCTAssertFalse(presenter.requestReview())
    }

    func testPlatformServicesOnTheMacAreTheAppKitRoot() {
        let services = NativeServices.platform
        XCTAssertTrue(services.sheets is AppKitSheetPresenter)
        XCTAssertTrue(services.exportDelivery is AppKitExportDelivery)
        XCTAssertTrue(services.lifecycle is AppKitApplicationLifecycle)
        XCTAssertTrue(services.reviewPresenter is SystemReviewPromptPresenter)
    }

    // MARK: - Shell over a value event source

    func testShellReactsToValueEventsAndStopsAfterShutdown() async throws {
        let lifecycle = FakeLifecycle()
        let scheduler = ImageWorkScheduler()
        let shell = ApplicationShellCoordinator(
            lifecycle: lifecycle, scheduler: scheduler,
            maintenance: PortablePackageMaintenance(scheduler: scheduler),
            packageURL: nil, packageLease: nil, idleDelay: .milliseconds(10))
        var activated = 0
        var deactivated = 0
        var mediaChanged = 0
        shell.onApplicationActivated = { activated += 1 }
        shell.onApplicationDeactivated = { deactivated += 1 }
        shell.onMediaChanged = { mediaChanged += 1 }

        shell.start()
        shell.start()
        XCTAssertEqual(lifecycle.subscribeCount, 1, "starting twice subscribes once")

        lifecycle.isApplicationActive = true
        XCTAssertTrue(shell.isApplicationActive, "the shell reports the platform's activity")
        lifecycle.send(.didResignActive)
        lifecycle.send(.didBecomeActive)
        XCTAssertEqual(deactivated, 1)
        XCTAssertEqual(activated, 1)
        lifecycle.send(.mediaVolumesChanged)
        lifecycle.send(.mediaVolumesChanged)
        try await waitUntil("debounced media refresh") { mediaChanged == 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(mediaChanged, 1, "activation and two media events coalesce into one refresh")

        await shell.shutdown()
        XCTAssertEqual(lifecycle.cancelCount, 1)
        lifecycle.send(.didResignActive)
        lifecycle.send(.mediaVolumesChanged)
        XCTAssertEqual(deactivated, 1, "no event is delivered after the subscription is cancelled")
        XCTAssertEqual(mediaChanged, 1)
    }

    // MARK: - Composition

    func testComposedModelUsesTheSuppliedLifecycleOnceAndReleasesItOnShutdown() async throws {
        let lifecycle = FakeLifecycle()
        let model = makeAppViewModel(lifecycle: lifecycle)
        XCTAssertEqual(
            lifecycle.subscribeCount, 1, "the composition root starts one shell subscription")
        XCTAssertEqual(lifecycle.cancelCount, 0)
        await model.shutdown()
        XCTAssertEqual(lifecycle.cancelCount, 1, "shutdown cancels the subscription it started")
        await model.shutdown()
        XCTAssertEqual(lifecycle.cancelCount, 1)
    }

    func testComposedModelTakesEveryNativeServiceFromTheSuppliedSet() throws {
        let sheets = FakeSheets()
        let delivery = UnavailableExportDelivery()
        let defaults = makeTestUserDefaults()
        let model = AppViewModel(
            engine: FakeRenderEngine(), editStore: makeInMemoryEditStore(), preferences: defaults,
            portablePackageURL: tempDirectory.appendingPathComponent(
                "Native.kromoralibrary", isDirectory: true),
            projectionRoot: fixtureProjectionRoot,
            native: NativeServices(
                sheets: sheets, fileDialog: UnavailableFileDialog(), exportDelivery: delivery,
                lifecycle: FakeLifecycle(), reviewPresenter: FakeReviewPresenter()))
        XCTAssertTrue(
            model.exportDelivery === delivery, "export delivery comes from the supplied set")
        XCTAssertNil(model.appKitExportDelivery, "the Mac accessor is nil for another delivery")
        addTeardownBlock { await model.shutdown() }
    }

    func testAppLaunchReturnsTheSameModelOnRepeatedOpen() async throws {
        let directory = try Fixtures.makeTempDirectory("NativeServicesTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let packageURL = directory.appendingPathComponent("Library.kromoralibrary")
        try PortableLibrarySession(at: packageURL).lease.release()
        let defaults = makeTestUserDefaults()
        var built = 0
        let launch = AppLaunch(
            settings: KromoraSettings(preferences: defaults), packageURL: packageURL,
            native: .macOS(sheets: FakeSheets(), lifecycle: FakeLifecycle()),
            makeViewModel: { settings, url in
                built += 1
                return AppViewModel(
                    engine: FakeRenderEngine(), preferences: defaults, portablePackageURL: url,
                    projectionRoot: self.fixtureProjectionRoot, settings: settings,
                    asynchronousPortableLibraryIndexLoading: true, defersLibraryOpen: true,
                    native: .macOS(sheets: FakeSheets(), lifecycle: FakeLifecycle()))
            })
        let first = launch.open()
        let second = launch.open()
        XCTAssertTrue(first === second, "repeated open returns the one composition root")
        XCTAssertEqual(built, 1)
        await launch.waitForLibraryOpen()
        XCTAssertEqual(first.libraryOpen.state, .ready)
        await first.shutdown()
        XCTAssertNil(
            PortablePackageLease.existingInfo(at: packageURL),
            "the lease is released only after the model drained")
    }

    private func waitUntil(
        _ description: String, timeout: Duration = .seconds(5),
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                return XCTFail("timed out waiting for \(description)")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// A scripted lifecycle source that counts its subscriptions and delivers the events a test sends.
@MainActor
final class FakeLifecycle: ApplicationLifecycleObserving {
    var isApplicationActive = false
    private(set) var subscribeCount = 0
    private(set) var cancelCount = 0
    private var handlers: [UUID: @MainActor (ApplicationLifecycleEvent) -> Void] = [:]

    func observe(
        _ handler: @escaping @MainActor (ApplicationLifecycleEvent) -> Void
    ) -> any ApplicationLifecycleSubscription {
        subscribeCount += 1
        let id = UUID()
        handlers[id] = handler
        return Subscription(owner: self, id: id)
    }

    func send(_ event: ApplicationLifecycleEvent) {
        for handler in handlers.values { handler(event) }
    }

    private final class Subscription: ApplicationLifecycleSubscription {
        private let owner: FakeLifecycle
        private let id: UUID
        init(owner: FakeLifecycle, id: UUID) {
            self.owner = owner
            self.id = id
        }

        func cancel() {
            guard owner.handlers.removeValue(forKey: id) != nil else { return }
            owner.cancelCount += 1
        }
    }
}
