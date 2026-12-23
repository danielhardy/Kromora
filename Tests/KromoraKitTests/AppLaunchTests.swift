import AppKit
import XCTest
@testable import KromoraKit

@MainActor
final class AppLaunchTests: XCTestCase {
    private func makeStaleLibrary() throws -> (URL, PortablePackageLease) {
        let directory = try Fixtures.makeTempDirectory("AppLaunchTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let packageURL = directory.appendingPathComponent("Library.kromoralibrary")
        let session = try PortableLibrarySession(at: packageURL)
        try session.lease.release()
        return (packageURL, try PortablePackageLease.acquire(
            at: packageURL, deviceName: "killed-swift-run", processID: .max,
            writerHostID: "another-host", processStartedAt: "1:0", duration: -1
        ))
    }

    private func decision(_ sheets: FakeSheets, _ url: URL) async -> ResolvedLeaseRecoveryConfirmer? {
        await PortablePackageLeaseRecoveryPrompt(sheets: sheets).decision(for: url)
    }

    func testRecoveryPromptAcceptReportsTakeover() async throws {
        let (url, stale) = try makeStaleLibrary()
        let sheets = FakeSheets()
        sheets.confirmResult = true
        let answer = await decision(sheets, url)
        XCTAssertEqual(answer?.allowBreak, true)
        XCTAssertEqual(sheets.lastConfirmButtons, ["Take Over Library", "Not Now"])
        _ = stale
    }

    func testRecoveryPromptCancelDeclinesTakeover() async throws {
        let (url, stale) = try makeStaleLibrary()
        let sheets = FakeSheets()
        sheets.confirmResult = false
        let answer = await decision(sheets, url)
        XCTAssertEqual(answer?.allowBreak, false)
        _ = stale
    }

    func testRecoveryPromptSkipsWhenNoDecisionIsNeeded() async throws {
        let directory = try Fixtures.makeTempDirectory("AppLaunchTests")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Fresh.kromoralibrary")
        let sheets = FakeSheets()
        let answer = await decision(sheets, url)
        XCTAssertNil(answer)
        XCTAssertEqual(sheets.confirmCalls, 0)
    }

    private func launch(_ url: URL, sheets: FakeSheets) -> AppLaunch {
        let defaults = UserDefaults(suiteName: "AppLaunchTests-\(UUID().uuidString)")!
        return AppLaunch(
            settings: KromoraSettings(preferences: defaults),
            packageURL: url,
            native: .macOS(sheets: sheets),
            makeViewModel: { settings, packageURL in
                AppViewModel(
                    engine: RenderEngine.shared,
                    preferences: defaults,
                    includeBundledLooks: false,
                    portablePackageURL: packageURL,
                    settings: settings,
                    asynchronousPortableLibraryIndexLoading: true,
                    defersLibraryOpen: true
                )
            }
        )
    }

    func testLibraryPackageOverrideAcceptsOnlyAbsolutePaths() {
        let key = "KROMORA_LIBRARY_PACKAGE"
        XCTAssertEqual(
            AppLaunch.libraryPackageOverride(
                environment: [key: "/tmp/Disposable.kromoralibrary"], allowed: true)?.path,
            "/tmp/Disposable.kromoralibrary")
        XCTAssertNil(AppLaunch.libraryPackageOverride(environment: [:], allowed: true))
        XCTAssertNil(AppLaunch.libraryPackageOverride(environment: [key: ""], allowed: true))
        XCTAssertNil(AppLaunch.libraryPackageOverride(
            environment: [key: "Relative.kromoralibrary"], allowed: true))
    }

    func testLibraryPackageOverrideIsIgnoredUnlessBuildAllowsIt() {
        XCTAssertNil(AppLaunch.libraryPackageOverride(
            environment: ["KROMORA_LIBRARY_PACKAGE": "/tmp/Disposable.kromoralibrary"], allowed: false))
        XCTAssertFalse(AppLaunch.allowsLibraryOverride, "the test host is not a verification bundle")
    }

    func testProductionConfigurationExcludesOverrideAndVerificationBuildKeepsIt() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func text(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        XCTAssertTrue(try text("Config/Base.xcconfig").contains("\nKROMORA_ALLOW_LIBRARY_OVERRIDE =\n"))
        XCTAssertFalse(try text("Config/Release.xcconfig").contains("KROMORA_ALLOW_LIBRARY_OVERRIDE"))
        XCTAssertTrue(try text("Kromora/Info.plist").contains("$(KROMORA_ALLOW_LIBRARY_OVERRIDE)"))
        let build = try text("scripts/app-store-build.sh")
        XCTAssertTrue(build.contains("KROMORA_VERIFICATION_BUILD"))
        XCTAssertTrue(build.contains("KROMORA_ALLOW_LIBRARY_OVERRIDE=YES"))
        XCTAssertTrue(try text("scripts/disposable-app.sh").contains("KromoraAllowLibraryOverride"))
    }

    func testNoModelExistsUntilOpenIsRequested() throws {
        let (url, _) = try makeStaleLibrary()
        let appLaunch = launch(url, sheets: FakeSheets())
        XCTAssertNil(appLaunch.viewModel, "construction does no package work and builds no model")
    }

    func testDelegateTerminatesBeforeFirstFrameCreatesModel() {
        let delegate = KromoraAppDelegate()

        XCTAssertNil(delegate.launch.viewModel)
        XCTAssertEqual(delegate.applicationShouldTerminate(.shared), .terminateNow)
    }

    func testLaunchOpensLibraryWhenTakeoverAccepted() async throws {
        let (url, stale) = try makeStaleLibrary()
        let sheets = FakeSheets()
        sheets.confirmResult = true
        let appLaunch = launch(url, sheets: sheets)
        let model = appLaunch.open()
        XCTAssertEqual(model.libraryOpen.state, .opening, "the window does not wait for the open")
        XCTAssertFalse(model.canImportIntoPortableLibrary)
        await appLaunch.waitForLibraryOpen()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(sheets.confirmCalls, 1, "the takeover question is asked exactly once")
        XCTAssertEqual(model.libraryOpen.state, .ready)
        XCTAssertTrue(model.canImportIntoPortableLibrary)
        await model.shutdown()
        _ = stale
    }

    func testLaunchStaysClosedWhenTakeoverDeclined() async throws {
        let (url, stale) = try makeStaleLibrary()
        let sheets = FakeSheets()
        sheets.confirmResult = false
        let appLaunch = launch(url, sheets: sheets)
        let model = appLaunch.open()
        await appLaunch.waitForLibraryOpen()
        XCTAssertEqual(sheets.confirmCalls, 1)
        XCTAssertFalse(model.canImportIntoPortableLibrary)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(appLaunch.viewModel === model)
        await model.shutdown()
        _ = stale
    }

    func testReplaceLibraryDiscardsFailedFlushAndOpensTargetAfterOldShutdown() async throws {
        let directory = try Fixtures.makeTempDirectory("AppLaunchReplace")
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = LocalLibraryRegistry(rootURL: directory.appendingPathComponent("Registry"))
        let first = try registry.createInstance(displayName: "First")
        let second = try registry.createInstance(displayName: "Second")
        _ = try registry.setActiveInstance(first.instanceID)

        let defaults = UserDefaults(suiteName: "AppLaunchReplace-\(UUID().uuidString)")!
        var models: [AppViewModel] = []
        let appLaunch = AppLaunch(
            settings: KromoraSettings(preferences: defaults),
            packageURL: registry.packageURL(forInstanceID: first.instanceID),
            native: .macOS(sheets: FakeSheets()),
            instanceRegistry: registry,
            releaseLibrary: { model, _ in
                await model.shutdown()
                return .releasedWithoutSaving
            },
            makeViewModel: { settings, packageURL in
                let model = AppViewModel(
                    engine: RenderEngine.shared,
                    preferences: defaults,
                    includeBundledLooks: false,
                    portablePackageURL: packageURL,
                    settings: settings,
                    asynchronousPortableLibraryIndexLoading: true,
                    defersLibraryOpen: true
                )
                models.append(model)
                return model
            }
        )
        let oldModel = appLaunch.open()
        await appLaunch.waitForLibraryOpen()
        XCTAssertEqual(oldModel.libraryOpen.state, .ready)

        let original = appLaunch.open()
        await appLaunch.waitForLibraryOpen()
        let outcome = await appLaunch.replaceLibrary(with: second.instanceID) { _ in
            XCTFail("A clean library should not ask how to handle a failed flush")
            return .discard
        }

        XCTAssertEqual(outcome, .releasedWithoutSaving)
        XCTAssertTrue(original.isShuttingDown)
        XCTAssertEqual(appLaunch.viewModel?.libraryOpen.state, .ready)
        XCTAssertNotIdentical(appLaunch.viewModel, original)
        XCTAssertEqual(appLaunch.viewModel?.portableLibrary?.instanceID, second.instanceID)
        XCTAssertEqual(try registry.loadSnapshot().activeInstanceID, second.instanceID)
        await appLaunch.viewModel?.shutdown()
        _ = models
    }

    /// Exercise the production release flow against an actual package write failure. Retry
    /// repairs the old package and persists its pending culling state before replacement opens.
    func testReplaceLibraryRetriesFailedPackageFlushBeforeOpeningTarget() async throws {
        let directory = try Fixtures.makeTempDirectory("AppLaunchRetryReplace")
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = LocalLibraryRegistry(rootURL: directory.appendingPathComponent("Registry"))
        let first = try registry.createInstance(displayName: "First")
        let second = try registry.createInstance(displayName: "Second")
        let defaults = UserDefaults(suiteName: "AppLaunchRetryReplace-\(UUID().uuidString)")!
        var repair: (() throws -> Void)?
        var buildURLs: [URL] = []
        let launch = AppLaunch(
            settings: KromoraSettings(preferences: defaults),
            packageURL: registry.packageURL(forInstanceID: first.instanceID),
            native: .macOS(sheets: FakeSheets()), instanceRegistry: registry,
            makeViewModel: { settings, url in
                buildURLs.append(url)
                let model = AppViewModel(
                    engine: RenderEngine.shared, preferences: defaults, includeBundledLooks: false,
                    portablePackageURL: url, settings: settings,
                    asynchronousPortableLibraryIndexLoading: true, defersLibraryOpen: true)
                return model
            })
        let previous = launch.open()
        await launch.waitForLibraryOpen()
        let session = try XCTUnwrap(previous.portableLibrary)
        let assetURL = try Fixtures.writeJPEG(width: 20, height: 16, orientation: 1,
            named: "pending-cull.jpg", in: directory)
        let imported = try session.importURLs([assetURL])
        previous.collection.loadPortableAssets(try session.materializedAssets())
        previous.collection.select(at: 0)
        XCTAssertTrue(previous.setFocusedRating(4))
        repair = try corruptMembershipShard(session, imported.imported[0].assetID)

        var choices = 0
        let result = await launch.replaceLibrary(with: second.instanceID) { failure in
            choices += 1
            guard case .failure = failure else { return .cancel }
            try? repair?()
            return .retry
        }
        XCTAssertEqual(result, .released)
        XCTAssertEqual(choices, 1)
        XCTAssertTrue(previous.isShuttingDown)
        XCTAssertEqual(buildURLs.count, 2, "the target is built only after old flush and shutdown")
        let stored = try PortableLibraryPackage.open(at: registry.packageURL(forInstanceID: first.instanceID))
            .readMembershipShard(PortableLibraryPackage.shard(for: imported.imported[0].assetID))
            .entries.first { $0.assetID == imported.imported[0].assetID }
        XCTAssertEqual(stored?.summary.rating, 4)
        await launch.viewModel?.shutdown()
    }

    func testReplaceLibraryCancelAfterRealFlushFailureRestoresOldAdmission() async throws {
        let directory = try Fixtures.makeTempDirectory("AppLaunchCancelFlush")
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = LocalLibraryRegistry(rootURL: directory.appendingPathComponent("Registry"))
        let first = try registry.createInstance(displayName: "First")
        let second = try registry.createInstance(displayName: "Second")
        let defaults = UserDefaults(suiteName: "AppLaunchCancelFlush-\(UUID().uuidString)")!
        let launch = AppLaunch(
            settings: KromoraSettings(preferences: defaults),
            packageURL: registry.packageURL(forInstanceID: first.instanceID),
            native: .macOS(sheets: FakeSheets()), instanceRegistry: registry,
            makeViewModel: { settings, url in AppViewModel(
                engine: RenderEngine.shared, preferences: defaults, includeBundledLooks: false,
                portablePackageURL: url, settings: settings,
                asynchronousPortableLibraryIndexLoading: true, defersLibraryOpen: true) })
        let old = launch.open()
        await launch.waitForLibraryOpen()
        let session = try XCTUnwrap(old.portableLibrary)
        let assetURL = try Fixtures.writeJPEG(width: 20, height: 16, orientation: 1,
            named: "cancel-cull.jpg", in: directory)
        _ = try session.importURLs([assetURL])
        old.collection.loadPortableAssets(try session.materializedAssets())
        old.collection.select(at: 0)
        XCTAssertTrue(old.setFocusedFlag(.pick))
        let imported = try XCTUnwrap(session.materializedAssets().first)
        let repair = try corruptMembershipShard(session, PortablePhotoAssetID(
            uuid: try XCTUnwrap(UUID(uuidString: String(imported.id.raw.dropFirst("portable:".count))))))
        var choices = 0
        let result = await launch.replaceLibrary(with: second.instanceID) { failure in
            choices += 1
            if case .failure = failure { return .cancel }
            return .retry
        }
        XCTAssertEqual(result, .declined)
        XCTAssertEqual(choices, 1)
        XCTAssertTrue(launch.viewModel === old)
        XCTAssertTrue(old.applicationShell.isMutationAdmissionOpen)
        XCTAssertFalse(old.persistence.isMutationAdmissionSuspended)
        XCTAssertEqual(try registry.loadSnapshot().activeInstanceID, nil)
        try repair()
        await old.shutdown()
    }

    func testReplaceLibraryDiscardsRealFailedFlushAndDoesNotPersistOldCullingChange() async throws {
        let directory = try Fixtures.makeTempDirectory("AppLaunchDiscardFlush")
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = LocalLibraryRegistry(rootURL: directory.appendingPathComponent("Registry"))
        let first = try registry.createInstance(displayName: "First")
        let second = try registry.createInstance(displayName: "Second")
        let defaults = UserDefaults(suiteName: "AppLaunchDiscardFlush-\(UUID().uuidString)")!
        let launch = AppLaunch(
            settings: KromoraSettings(preferences: defaults),
            packageURL: registry.packageURL(forInstanceID: first.instanceID),
            native: .macOS(sheets: FakeSheets()), instanceRegistry: registry,
            makeViewModel: { settings, url in AppViewModel(
                engine: RenderEngine.shared, preferences: defaults, includeBundledLooks: false,
                portablePackageURL: url, settings: settings,
                asynchronousPortableLibraryIndexLoading: true, defersLibraryOpen: true) })
        let old = launch.open()
        await launch.waitForLibraryOpen()
        let session = try XCTUnwrap(old.portableLibrary)
        let assetURL = try Fixtures.writeJPEG(width: 20, height: 16, orientation: 1,
            named: "discard-cull.jpg", in: directory)
        let imported = try session.importURLs([assetURL])
        old.collection.loadPortableAssets(try session.materializedAssets())
        old.collection.select(at: 0)
        XCTAssertTrue(old.setFocusedFlag(.pick))
        let repair = try corruptMembershipShard(session, imported.imported[0].assetID)
        var choices = 0
        let result = await launch.replaceLibrary(with: second.instanceID) { failure in
            choices += 1
            if case .failure = failure { return .discard }
            return .cancel
        }
        XCTAssertEqual(result, .releasedWithoutSaving)
        XCTAssertEqual(choices, 1)
        XCTAssertTrue(old.isShuttingDown)
        try repair()
        let shard = try PortablePackageLease.acquire(
            at: registry.packageURL(forInstanceID: first.instanceID), deviceName: "test",
            processID: ProcessInfo.processInfo.processIdentifier, writerHostID: "test")
        let stored = try PortableLibraryPackage.open(at: registry.packageURL(forInstanceID: first.instanceID))
            .readMembershipShard(PortableLibraryPackage.shard(for: imported.imported[0].assetID))
            .entries.first { $0.assetID == imported.imported[0].assetID }
        XCTAssertNil(stored?.summary.flag)
        try shard.release()
        await launch.viewModel?.shutdown()
    }

    /// A culling change and a share job that ignores cancellation are in flight on the old model.
    /// Both are settled in the old package before the target is composed, and a callback captured
    /// from the old session cannot reach the replacement model after the switch.
    func testReplaceLibrarySettlesOldWorkBeforeTargetAndIsolatesStaleCallbacks() async throws {
        let directory = try Fixtures.makeTempDirectory("AppLaunchStale")
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = LocalLibraryRegistry(rootURL: directory.appendingPathComponent("Registry"))
        let first = try registry.createInstance(displayName: "First")
        let second = try registry.createInstance(displayName: "Second")
        let defaults = UserDefaults(suiteName: "AppLaunchStale-\(UUID().uuidString)")!
        var built: [AppViewModel] = []
        var atTargetBuild: (shuttingDown: Bool, shareJobs: Int, flag: String?)?
        var assetID: PortablePhotoAssetID?
        let firstPackage = registry.packageURL(forInstanceID: first.instanceID)
        let launch = AppLaunch(
            settings: KromoraSettings(preferences: defaults),
            packageURL: firstPackage,
            native: .macOS(sheets: FakeSheets()), instanceRegistry: registry,
            makeViewModel: { settings, url in
                if let previous = built.last, let assetID {
                    let entry = try? PortableLibraryPackage.open(at: firstPackage)
                        .readMembershipShard(PortableLibraryPackage.shard(for: assetID))
                        .entries.first { $0.assetID == assetID }
                    atTargetBuild = (
                        previous.isShuttingDown, previous.export.activeJobCount(of: .share),
                        entry?.summary.flag)
                }
                let model = AppViewModel(
                    engine: RenderEngine.shared, preferences: defaults, includeBundledLooks: false,
                    portablePackageURL: url, settings: settings,
                    asynchronousPortableLibraryIndexLoading: true, defersLibraryOpen: true)
                built.append(model)
                return model
            })
        let old = launch.open()
        await launch.waitForLibraryOpen()
        let session = try XCTUnwrap(old.portableLibrary)
        let assetURL = try Fixtures.writeJPEG(width: 20, height: 16, orientation: 1,
            named: "stale.jpg", in: directory)
        let imported = try session.importURLs([assetURL])
        assetID = imported.imported[0].assetID
        old.collection.loadPortableAssets(try session.materializedAssets())
        old.collection.select(at: 0)
        XCTAssertTrue(old.setFocusedFlag(.pick))

        let started = StaleGate()
        let release = StaleGate()
        let job = Task { @MainActor in
            try await old.export.runJob(.share) {
                started.open()
                await release.wait()
                return 1
            }
        }
        await started.wait()
        let staleStatus = try XCTUnwrap(old.export.onStatus)
        let staleError = try XCTUnwrap(old.export.onError)

        let replacement = Task { await launch.replaceLibrary(with: second.instanceID) { _ in .cancel } }
        while !old.export.isShuttingDown { await Task.yield() }
        XCTAssertNil(atTargetBuild, "the target is not built while the old job is still draining")
        release.open()
        _ = try? await job.value
        let result = await replacement.value
        XCTAssertEqual(result, .released)

        let target = try XCTUnwrap(launch.viewModel)
        XCTAssertNotIdentical(target, old)
        let observed = try XCTUnwrap(atTargetBuild)
        XCTAssertTrue(observed.shuttingDown)
        XCTAssertEqual(observed.shareJobs, 0)
        XCTAssertEqual(observed.flag, PhotoFlag.pick.rawValue, "the culling change is durable in the old package first")

        let statusBefore = target.statusMessage
        let errorBefore = target.errorMessage
        staleStatus("stale status")
        staleError("stale error")
        XCTAssertEqual(target.statusMessage, statusBefore)
        XCTAssertEqual(target.errorMessage, errorBefore)
        XCTAssertNil(old.export.onStatus)
        XCTAssertNil(old.export.onError)
        XCTAssertNil(old.library.onImported)
        XCTAssertNil(old.persistence.onFailure)
        await target.shutdown()
    }

    private func corruptMembershipShard(
        _ session: PortableLibrarySession, _ assetID: PortablePhotoAssetID
    ) throws -> () throws -> Void {
        let url = try session.package.membershipURL(for: PortableLibraryPackage.shard(for: assetID))
        let original = try Data(contentsOf: url)
        try Data("not json".utf8).write(to: url)
        return { try original.write(to: url) }
    }

    func testReplaceLibraryCancelKeepsOldModelAndAdmissionOpen() async throws {
        let directory = try Fixtures.makeTempDirectory("AppLaunchCancelReplace")
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = LocalLibraryRegistry(rootURL: directory.appendingPathComponent("Registry"))
        let first = try registry.createInstance(displayName: "First")
        let second = try registry.createInstance(displayName: "Second")
        let defaults = UserDefaults(suiteName: "AppLaunchCancelReplace-\(UUID().uuidString)")!
        let launch = AppLaunch(
            settings: KromoraSettings(preferences: defaults),
            packageURL: registry.packageURL(forInstanceID: first.instanceID),
            native: .macOS(sheets: FakeSheets()),
            instanceRegistry: registry,
            releaseLibrary: { _, _ in .declined },
            makeViewModel: { settings, packageURL in
                AppViewModel(
                    engine: RenderEngine.shared,
                    preferences: defaults,
                    includeBundledLooks: false,
                    portablePackageURL: packageURL,
                    settings: settings,
                    asynchronousPortableLibraryIndexLoading: true,
                    defersLibraryOpen: true
                )
            }
        )
        let old = launch.open()
        await launch.waitForLibraryOpen()
        let result = await launch.replaceLibrary(with: second.instanceID) { _ in .cancel }
        XCTAssertEqual(result, .declined)
        XCTAssertTrue(launch.viewModel === old)
        XCTAssertFalse(old.isShuttingDown)
        XCTAssertTrue(old.applicationShell.isMutationAdmissionOpen)
        XCTAssertEqual(try registry.loadSnapshot().activeInstanceID, nil)
        await old.shutdown()
    }

    func testReplaceLibraryTargetFailureReopensPreviousInstance() async throws {
        let directory = try Fixtures.makeTempDirectory("AppLaunchFailedTarget")
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = LocalLibraryRegistry(rootURL: directory.appendingPathComponent("Registry"))
        let first = try registry.createInstance(displayName: "First")
        let second = try registry.createInstance(displayName: "Second")
        _ = try registry.setActiveInstance(first.instanceID)
        let competingWriter = try PortableLibrarySession(
            at: registry.packageURL(forInstanceID: second.instanceID),
            instanceID: second.instanceID
        )
        let defaults = UserDefaults(suiteName: "AppLaunchFailedTarget-\(UUID().uuidString)")!
        var buildCount = 0
        let launch = AppLaunch(
            settings: KromoraSettings(preferences: defaults),
            packageURL: registry.packageURL(forInstanceID: first.instanceID),
            native: .macOS(sheets: FakeSheets()),
            instanceRegistry: registry,
            releaseLibrary: { model, _ in
                await model.shutdown()
                return .released
            },
            makeViewModel: { settings, packageURL in
                buildCount += 1
                let model = AppViewModel(
                    engine: RenderEngine.shared,
                    preferences: defaults,
                    includeBundledLooks: false,
                    portablePackageURL: packageURL,
                    settings: settings,
                    asynchronousPortableLibraryIndexLoading: true,
                    defersLibraryOpen: true
                )
                return model
            }
        )
        let old = launch.open()
        await launch.waitForLibraryOpen()
        let outcome = await launch.replaceLibrary(with: second.instanceID) { _ in .cancel }
        await launch.waitForLibraryOpen()

        XCTAssertEqual(outcome, .declined)
        XCTAssertTrue(old.isShuttingDown)
        XCTAssertEqual(launch.viewModel?.libraryOpen.state, .ready)
        XCTAssertEqual(launch.viewModel?.portablePackageURL, registry.packageURL(forInstanceID: first.instanceID))
        XCTAssertNotNil(launch.replacementError)
        await launch.viewModel?.shutdown()
        await competingWriter.shutdown()
    }

    private final class RecordingLifecycle: ApplicationLifecycleObserving {
        var isApplicationActive = true
        private var handler: (@MainActor (ApplicationLifecycleEvent) -> Void)?
        func observe(
            _ handler: @escaping @MainActor (ApplicationLifecycleEvent) -> Void
        ) -> any ApplicationLifecycleSubscription {
            self.handler = handler
            return Subscription { [weak self] in self?.handler = nil }
        }
        @MainActor func send(_ event: ApplicationLifecycleEvent) { handler?(event) }
        private final class Subscription: ApplicationLifecycleSubscription {
            private let onCancel: () -> Void
            init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
            func cancel() { onCancel() }
        }
    }

    /// The old session is fully shut down (lease released) before the replacement is composed,
    /// the registry pointer follows each successful open, instance identity is stable across a
    /// switch and back, and a backgrounding that arrived while the old shell was drained is
    /// handed to the replacement instead of being skipped.
    func testReplaceLibraryOrdersShutdownBeforeNewSessionAndRoundTripsInstanceIdentity() async throws {
        let directory = try Fixtures.makeTempDirectory("AppLaunchRoundTrip")
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = LocalLibraryRegistry(rootURL: directory.appendingPathComponent("Registry"))
        let first = try registry.createInstance(displayName: "First")
        let second = try registry.createInstance(displayName: "Second")
        _ = try registry.setActiveInstance(first.instanceID)
        let defaults = UserDefaults(suiteName: "AppLaunchRoundTrip-\(UUID().uuidString)")!
        let lifecycle = RecordingLifecycle()
        var models: [AppViewModel] = []
        var oldWasDownWhenNextWasBuilt: [Bool] = []
        var backgroundDuringRelease = false
        let launch = AppLaunch(
            settings: KromoraSettings(preferences: defaults),
            packageURL: registry.packageURL(forInstanceID: first.instanceID),
            native: .macOS(sheets: FakeSheets(), lifecycle: lifecycle),
            instanceRegistry: registry,
            releaseLibrary: { model, _ in
                if backgroundDuringRelease {
                    lifecycle.isApplicationActive = false
                    lifecycle.send(.didEnterBackground)
                }
                await model.shutdown()
                return .released
            },
            makeViewModel: { settings, packageURL in
                if let previous = models.last { oldWasDownWhenNextWasBuilt.append(previous.isShuttingDown) }
                let model = AppViewModel(
                    engine: RenderEngine.shared, preferences: defaults, includeBundledLooks: false,
                    portablePackageURL: packageURL, settings: settings,
                    asynchronousPortableLibraryIndexLoading: true, defersLibraryOpen: true,
                    native: .macOS(sheets: FakeSheets(), lifecycle: lifecycle))
                models.append(model)
                return model
            }
        )
        _ = launch.open()
        await launch.waitForLibraryOpen()
        XCTAssertEqual(launch.viewModel?.libraryOpen.state, .ready)

        let toSecond = await launch.replaceLibrary(with: second.instanceID) { _ in .cancel }
        XCTAssertEqual(toSecond, .released)
        XCTAssertEqual(oldWasDownWhenNextWasBuilt, [true])
        XCTAssertEqual(launch.viewModel?.portableLibrary?.instanceID, second.instanceID)
        XCTAssertEqual(try registry.loadSnapshot().activeInstanceID, second.instanceID)
        XCTAssertTrue(launch.viewModel?.applicationShell.isMutationAdmissionOpen == true)

        backgroundDuringRelease = true
        let toFirst = await launch.replaceLibrary(with: first.instanceID) { _ in .cancel }
        XCTAssertEqual(toFirst, .released)
        XCTAssertEqual(oldWasDownWhenNextWasBuilt, [true, true])
        XCTAssertEqual(launch.viewModel?.portableLibrary?.instanceID, first.instanceID)
        XCTAssertEqual(try registry.loadSnapshot().activeInstanceID, first.instanceID)
        XCTAssertTrue(launch.viewModel?.applicationShell.isBackgrounded == true)
        XCTAssertFalse(launch.viewModel?.applicationShell.isMutationAdmissionOpen == true)
        await launch.viewModel?.shutdown()
    }
}

@MainActor
private final class StaleGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
