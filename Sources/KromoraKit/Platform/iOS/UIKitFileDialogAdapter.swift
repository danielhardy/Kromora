#if os(iOS)
    import UIKit
    import UniformTypeIdentifiers

    /// Production iOS implementation of ``FileDialogProviding`` (KRMA-1322, P2-07): the native
    /// Files document picker, in place, so a picked folder or album on a card, USB volume or
    /// File Provider stays at its scoped URL and the shared managed import copies it under
    /// scope. Returned URLs have security-scoped access started; the caller owns balancing it
    /// with `stopAccessingSecurityScopedResource` (the shared import wraps each URL in
    /// `SecurityScopedResourceAccess.systemGranted`, which stops exactly once). A URL whose
    /// scope cannot be started is retained when it remains readable, which covers
    /// files in the app container. A detached or revoked URL is dropped; a volume that detaches
    /// later fails per item inside the import instead.
    @MainActor
    public final class UIKitFileDialog: FileDialogProviding {
        private let presenterProvider: (@MainActor () -> UIViewController?)?
        private var activeDelegate: PickerDelegate?

        public init(
            presenterProvider: (@MainActor () -> UIViewController?)? = nil
        ) {
            self.presenterProvider = presenterProvider
        }

        public func chooseFiles(
            title: String,
            allowedContentTypes: [UTType],
            allowsMultipleSelection: Bool,
            startingAt directoryURL: URL?
        ) async -> [URL]? {
            let types = allowedContentTypes.isEmpty ? [.image] : allowedContentTypes
            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: types, asCopy: false)
            picker.allowsMultipleSelection = allowsMultipleSelection
            if let directoryURL { picker.directoryURL = directoryURL }
            return await present(picker)
        }

        public func chooseImagesResult(startingAt directoryURL: URL?) async -> ImageFileSelection {
            let types = ImageDecoder.supportedTypes.isEmpty ? [.image] : ImageDecoder.supportedTypes
            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: types, asCopy: false)
            picker.allowsMultipleSelection = true
            if let directoryURL { picker.directoryURL = directoryURL }
            return await presentSelection(picker)
        }

        public func chooseFolder(
            title: String,
            prompt: String,
            startingAt directoryURL: URL?,
            canCreateDirectories: Bool
        ) async -> URL? {
            // The iOS document picker cannot create directories; `canCreateDirectories` is a
            // Mac panel capability with no iOS equivalent and is ignored here.
            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: [.folder], asCopy: false)
            if let directoryURL { picker.directoryURL = directoryURL }
            return await present(picker)?.first
        }

        private func present(_ picker: UIDocumentPickerViewController) async -> [URL]? {
            switch await presentSelection(picker) {
            case .cancelled, .failed: return nil
            case .selected(let urls): return urls
            }
        }

        private func presentSelection(_ picker: UIDocumentPickerViewController) async
            -> ImageFileSelection
        {
            let provider = presenterProvider ?? UIKitFileDialog.defaultPresenter
            guard let presenter = provider() else { return .cancelled }
            // A second request supersedes a picker already on screen: finish it as a
            // cancellation so its awaiter never hangs.
            activeDelegate?.finish(.cancelled)
            return await withCheckedContinuation { continuation in
                let delegate = PickerDelegate { [weak self] result in
                    self?.activeDelegate = nil
                    continuation.resume(returning: result)
                }
                activeDelegate = delegate
                picker.delegate = delegate
                presenter.present(picker, animated: true)
            }
        }

        @MainActor
        static func defaultPresenter() -> UIViewController? {
            let scenes = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
            let windows = scenes.flatMap(\.windows)
            guard let window = windows.first(where: \.isKeyWindow) ?? windows.first
            else { return nil }
            var presenter = window.rootViewController
            while let presented = presenter?.presentedViewController {
                presenter = presented
            }
            return presenter
        }

        @MainActor
        private final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
            private var onFinish: (@MainActor (ImageFileSelection) -> Void)?

            init(onFinish: @escaping @MainActor (ImageFileSelection) -> Void) {
                self.onFinish = onFinish
            }

            func finish(_ result: ImageFileSelection) {
                guard let onFinish else { return }
                self.onFinish = nil
                onFinish(result)
            }

            func documentPicker(
                _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
            ) {
                // Start each available scope once here; the import owner balances successful
                // starts. A false start also describes ordinary in-container URLs, so retain
                // those when Foundation confirms they are still readable.
                let result = PickedFileURLPolicy.selection(
                    urls,
                    startAccessing: { $0.startAccessingSecurityScopedResource() },
                    isReadable: { FileManager.default.isReadableFile(atPath: $0.path) }
                )
                finish(result)
            }

            func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
                finish(.cancelled)
            }
        }
    }

    extension NativeServices {
        /// The iOS native set: the real Files picker and the `UIApplication` lifecycle
        /// (KRMA-1324), with presentation and delivery still unavailable until their owning
        /// tickets land. Fail-closed members answer cancellation, so nothing can claim a
        /// delivery that did not happen.
        static func iOS(fileDialog: any FileDialogProviding) -> NativeServices {
            NativeServices(
                sheets: UnavailableSheetPresenter(),
                fileDialog: fileDialog,
                exportDelivery: UnavailableExportDelivery(),
                lifecycle: UIKitApplicationLifecycle(),
                reviewPresenter: UnavailableReviewPromptPresenter(),
                continuedProcessing: UIKitContinuedProcessing()
            )
        }
    }
#endif
