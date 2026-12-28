import Foundation
import Observation

/// Builds the composition root immediately and opens the library behind the first window. The
/// package opens off the main actor with an explicit "Opening library…" state; whether to take
/// over an expired writer lease is asked through the sheet seam once that open is under way.
@MainActor
@Observable
final class AppLaunch {
    /// Shared with the commands, appearance controller and the view model so they exist before the
    /// library does.
    @ObservationIgnored let settings: KromoraSettings
    private(set) var viewModel: AppViewModel?

    @ObservationIgnored private let packageURL: URL?
    /// Held for the session so a chosen library's security scope outlives every package read.
    @ObservationIgnored private var libraryAccess: SecurityScopedResourceAccess?
    @ObservationIgnored private let sheets: any SheetPresenting
    @ObservationIgnored let fileDialog: any FileDialogProviding
    @ObservationIgnored private let makeViewModel: @MainActor (KromoraSettings, URL) -> AppViewModel
    @ObservationIgnored private var libraryOpenTask: Task<Void, Never>?
    @ObservationIgnored private var replacementInProgress = false
    @ObservationIgnored private let instanceRegistry: LocalLibraryRegistry
    var localLibraryRegistry: LocalLibraryRegistry { instanceRegistry }
    /// Owned for the app's lifetime so a running transfer outlives the sheet that started it.
    @ObservationIgnored private(set) lazy var libraryTransfers = LibraryTransferService(
        registry: instanceRegistry, ledger: ExportJobLedger.appDefault)
    @ObservationIgnored private let releaseLibrary: @MainActor (
        AppViewModel, @escaping @MainActor (PersistenceFlushResult) -> SaveFailureChoice
    ) async -> LibraryReleaseOutcome
    private(set) var replacementError: String?

    /// - Parameters:
    ///   - native: the services the platform root supplies once. The launch asks its sheets the
    ///     launch-time questions, and the default composition hands the same set to the view model.
    ///   - makeViewModel: builds the composition root for the resolved package; tests substitute it.
    init(
        settings: KromoraSettings = KromoraSettings(),
        packageURL: URL? = nil,
        native: NativeServices = .platform,
        instanceRegistry: LocalLibraryRegistry = LocalLibraryRegistry(),
        releaseLibrary: (@MainActor (
            AppViewModel, @escaping @MainActor (PersistenceFlushResult) -> SaveFailureChoice
        ) async -> LibraryReleaseOutcome)? = nil,
        makeViewModel: (@MainActor (KromoraSettings, URL) -> AppViewModel)? = nil
    ) {
        self.settings = settings
        self.packageURL = packageURL
        self.sheets = native.sheets
        self.fileDialog = native.fileDialog
        self.instanceRegistry = instanceRegistry
        self.releaseLibrary = releaseLibrary ?? { model, choose in
            await LibraryReleaseFlow.flushAndRelease(
                flush: { await model.flushPendingWrites() },
                chooseAfterFailure: choose,
                discard: { await model.discardPendingWrites() },
                shutdown: { await model.shutdown() }
            )
        }
        self.makeViewModel = makeViewModel ?? { settings, packageURL in
            AppViewModel(
                engine: RenderEngine.shared,
                includeBundledLooks: true,
                portablePackageURL: packageURL,
                settings: settings,
                asynchronousPortableLibraryIndexLoading: true,
                defersLibraryOpen: true,
                native: native
            )
        }
    }

    /// Returns the composition root, creating it and starting the library open on first call.
    /// Nothing here blocks: the package opens in the background.
    @discardableResult
    func open() -> AppViewModel {
        if let viewModel { return viewModel }
        let packageURL: URL
        var notice: String?
        var launchInstanceID: UUID?
        var launchRegistry: LocalLibraryRegistry?
        if let injected = self.packageURL ?? Self.libraryPackageOverride() {
            packageURL = injected
            launchInstanceID = nil
            launchRegistry = nil
        } else {
            let resolution = settings.activeLibrary.resolve()
            var selectedURL = resolution.url
            libraryAccess = resolution.access
            notice = resolution.notice
#if os(iOS)
            if selectedURL.standardizedFileURL == KromoraStorage.defaultPortableLibraryPackageURL.standardizedFileURL {
                do {
                    if !FileManager.default.fileExists(atPath: selectedURL.path) {
                        _ = try PortableLibraryPackage.create(at: selectedURL)
                    }
                    let registered = try instanceRegistry.registerMobileDefaultPackage(at: selectedURL)
                    if try instanceRegistry.loadSnapshot().activeInstanceID == nil {
                        _ = try instanceRegistry.setActiveInstance(registered.instanceID)
                    }
                    let active = try instanceRegistry.resolveActive()
                    selectedURL = active.url
                    launchInstanceID = active.instanceID
                    launchRegistry = instanceRegistry
                } catch {
                    // The original path route remains fail-closed if registration cannot
                    // establish the precise default-package identity.
                    launchInstanceID = nil
                    launchRegistry = nil
                }
            } else if let active = try? instanceRegistry.resolveActive() {
                selectedURL = active.url
                launchInstanceID = active.instanceID
                launchRegistry = instanceRegistry
            } else {
                launchInstanceID = nil
                launchRegistry = nil
            }
#else
            launchInstanceID = nil
            launchRegistry = nil
#endif
            packageURL = selectedURL
        }
        let model = makeViewModel(settings, packageURL)
        viewModel = model
        libraryOpenTask = model.beginOpeningLibrary(takeOver: { [sheets] in
            if let notice {
                _ = await sheets.confirm(
                    message: "Opened the default library",
                    informativeText: notice, style: .warning, buttons: ["OK"])
            }
            return await PortablePackageLeaseRecoveryPrompt(sheets: sheets)
                .decision(for: packageURL)?.allowBreak == true
        }, instanceID: launchInstanceID, registry: launchRegistry)
        return model
    }

    /// Whether this bundle was built for verification. `Kromora/Info.plist` substitutes the
    /// `KROMORA_ALLOW_LIBRARY_OVERRIDE` build setting, which is empty unless
    /// `scripts/app-store-build.sh` is run with `KROMORA_VERIFICATION_BUILD=1`.
    static let allowsLibraryOverride: Bool =
        Bundle.main.object(forInfoDictionaryKey: "KromoraAllowLibraryOverride") as? String == "YES"

    /// The package named by `KROMORA_LIBRARY_PACKAGE`, for live verification against a disposable
    /// library (`scripts/disposable-app.sh`). It replaces the stored choice and the default for that
    /// launch only: nothing is written to preferences, so a normal launch is unaffected. Unset,
    /// empty and relative values are ignored. The override is honored only when the bundle opts in
    /// through `KromoraAllowLibraryOverride` (``allowsLibraryOverride``), which the App Store
    /// configuration leaves off, so an inherited environment variable cannot redirect that build.
    static func libraryPackageOverride(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowed: Bool = allowsLibraryOverride
    ) -> URL? {
        guard allowed, let path = environment["KROMORA_LIBRARY_PACKAGE"], path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Returns once the library open started by ``open()`` has bound or failed.
    func waitForLibraryOpen() async { await libraryOpenTask?.value }

    /// Replaces the complete library composition root. The old model is fully flushed and shut
    /// down before the new instance acquires its lease, so callbacks remain confined to their
    /// original model and cannot write into the replacement package.
    func replaceLibrary(
        with instanceID: UUID,
        chooseAfterFailure: @escaping @MainActor (PersistenceFlushResult) -> SaveFailureChoice
    ) async -> LibraryReleaseOutcome {
        guard !replacementInProgress, let oldModel = viewModel else { return .declined }
        replacementError = nil
        replacementInProgress = true
        defer { replacementInProgress = false }
        await libraryOpenTask?.value
        guard viewModel === oldModel else { return .declined }
        let previousPackageURL = oldModel.portablePackageURL
        let previousInstanceID = oldModel.portableLibrary?.instanceID

        let resolved: ResolvedLocalLibraryInstance
        do {
            resolved = try instanceRegistry.resolve(instanceID)
        } catch {
            replacementError = error.localizedDescription
            return .declined
        }

        let wasAdmissionSuspended = oldModel.persistence.isMutationAdmissionSuspended
        oldModel.applicationShell.beginLibraryReplacement()
        oldModel.persistence.isMutationAdmissionSuspended = true
        let release = await releaseLibrary(oldModel, chooseAfterFailure)
        guard release != .declined else {
            oldModel.persistence.isMutationAdmissionSuspended = wasAdmissionSuspended
            oldModel.applicationShell.cancelLibraryReplacement()
            return .declined
        }

        let replacement = makeViewModel(settings, resolved.url)
        let task = replacement.beginOpeningLibrary(takeOver: { [sheets, url = resolved.url] in
            await PortablePackageLeaseRecoveryPrompt(sheets: sheets).decision(for: url)?.allowBreak == true
        }, instanceID: instanceID, registry: instanceRegistry)
        await task?.value
        guard replacement.libraryOpen.state == .ready else {
            await replacement.shutdown()
            replacementError = "Kromora could not open the selected library. The previous library was reopened."
            reopen(packageURL: previousPackageURL, instanceID: previousInstanceID)
            return .declined
        }
        do {
            _ = try instanceRegistry.setActiveInstance(instanceID)
        } catch {
            await replacement.shutdown()
            replacementError = error.localizedDescription
            reopen(packageURL: previousPackageURL, instanceID: previousInstanceID)
            return .declined
        }
        // A backgrounding that arrived while the old shell was drained has no shell to checkpoint
        // it; hand the phase to the new one unless the application already returned.
        if oldModel.applicationShell.isBackgroundedForLibraryReplacement,
            !replacement.applicationShell.isApplicationActive
        {
            replacement.applicationShell.adoptBackgroundedPhase()
        }
        libraryAccess = resolved.access
        libraryOpenTask = task
        viewModel = replacement
        return release
    }

    private func reopen(packageURL: URL, instanceID: UUID?) {
        let restored = makeViewModel(settings, packageURL)
        viewModel = restored
        libraryOpenTask = restored.beginOpeningLibrary(
            takeOver: { [sheets, packageURL] in
                await PortablePackageLeaseRecoveryPrompt(sheets: sheets)
                    .decision(for: packageURL)?.allowBreak == true
            }, instanceID: instanceID, registry: instanceID == nil ? nil : instanceRegistry)
    }
}
