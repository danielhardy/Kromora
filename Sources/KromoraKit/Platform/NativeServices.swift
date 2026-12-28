import Foundation
import UniformTypeIdentifiers

/// The native services the shared composition root needs, supplied once by the platform root.
///
/// `AppViewModel`, `AppLaunch` and the coordinators they build depend on these protocols only, so no
/// shared file names a window, panel, workspace or review API. A platform root builds the set from
/// its own types (``macOS(sheets:fileDialog:exportDelivery:lifecycle:reviewPresenter:)`` in
/// `Presentation/AppKitNativeServices.swift`) and a test or alternate shell replaces any member.
@MainActor
struct NativeServices {
    /// Confirmations and file choices attached to the active window.
    var sheets: any SheetPresenting
    /// Opening images, folders and library packages.
    var fileDialog: any FileDialogProviding
    /// Export panels, Share, the clipboard and file hand-off.
    var exportDelivery: any ExportDelivering
    /// Activation and removable-volume events, and whether the app is the one in use.
    var lifecycle: any ApplicationLifecycleObserving
    /// The system's review request and whether it would interrupt the user.
    var reviewPresenter: any ReviewPromptPresenting
    /// Background time for user-started jobs, where the platform offers it.
    var continuedProcessing: (any ContinuedProcessingScheduling)? = nil

    /// The set for the destination this module was compiled for. Each destination declares exactly
    /// one native root; a destination whose services are not implemented yet gets ``unavailable``.
    static var platform: NativeServices {
        #if os(macOS)
            .macOS()
        #elseif os(iOS)
            .iOS(fileDialog: UIKitFileDialog())
        #else
            .unavailable
        #endif
    }

    /// Fail-closed services for a capability that has no native implementation yet. Every choice is
    /// a cancellation and every delivery reports that nothing was delivered, so no workflow can
    /// claim a success the platform did not perform.
    static var unavailable: NativeServices {
        NativeServices(
            sheets: UnavailableSheetPresenter(),
            fileDialog: UnavailableFileDialog(),
            exportDelivery: UnavailableExportDelivery(),
            lifecycle: UnavailableApplicationLifecycle(),
            reviewPresenter: UnavailableReviewPromptPresenter()
        )
    }
}

/// Answers every request as a cancellation: no URL is chosen and no confirmation is accepted.
@MainActor
struct UnavailableSheetPresenter: SheetPresenting {
    func chooseSaveURL(_ request: SaveURLRequest) async -> URL? { nil }
    func chooseOpenURLs(_ request: OpenURLRequest) async -> [URL]? { nil }
    func confirm(
        message: String, informativeText: String, style: ConfirmationStyle, buttons: [String]
    ) async -> Bool { false }
}

/// Offers nothing to open, so a workflow that needs a file or folder ends as a cancellation.
@MainActor
struct UnavailableFileDialog: FileDialogProviding {
    func chooseFiles(
        title: String, allowedContentTypes: [UTType], allowsMultipleSelection: Bool,
        startingAt directoryURL: URL?
    ) async -> [URL]? { nil }

    func chooseFolder(
        title: String, prompt: String, startingAt directoryURL: URL?, canCreateDirectories: Bool
    ) async -> URL? { nil }

    func chooseSaveFile(
        title: String, suggestedName: String, allowedContentTypes: [UTType],
        startingAt directoryURL: URL?
    ) async -> URL? { nil }
}

/// Delivers nothing: setup and destination choices are cancellations, and Share, the clipboard and
/// external editors report that there was nowhere to deliver to, which ends the session.
@MainActor
final class UnavailableExportDelivery: ExportDelivering {
    func chooseBatchExport(_ setup: BatchExportSetup) async -> BatchExportChoice? { nil }
    func chooseExternalEditorFile(suggestedName: String, directory: URL?) async -> URL? { nil }
    func confirmOriginalBundleMetadata(
        message: String, informativeText: String, buttons: [String]
    ) async -> Bool { false }
    func chooseOriginalBundleLocation(directory: URL?) async -> URL? { nil }
    func openInExternalEditor(_ url: URL) {}
    func presentShare(_ share: ExportShare) -> Bool { false }
    func writeToPasteboard(_ images: [Data]) -> Bool { false }
}

/// Reports an application that is never in use and never changes, so nothing runs speculatively.
@MainActor
final class UnavailableApplicationLifecycle: ApplicationLifecycleObserving {
    var isApplicationActive: Bool { false }

    func observe(
        _ handler: @escaping @MainActor (ApplicationLifecycleEvent) -> Void
    ) -> any ApplicationLifecycleSubscription {
        InertSubscription()
    }

    private final class InertSubscription: ApplicationLifecycleSubscription {
        func cancel() {}
    }
}

/// Never asks: the window counts as covered and no request is made.
@MainActor
struct UnavailableReviewPromptPresenter: ReviewPromptPresenting {
    var isWindowCovered: Bool { true }
    func requestReview() -> Bool { false }
}
