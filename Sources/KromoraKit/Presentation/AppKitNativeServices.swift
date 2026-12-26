#if os(macOS)
    import Foundation

    extension NativeServices {
        /// The Mac native root: AppKit panels and alerts, the Share picker and pasteboard, workspace and
        /// application notifications, and the StoreKit review request. Everything defaults to the real
        /// service; tests replace the members they observe. The export delivery is built over `sheets` so
        /// the batch setup and the single-file panels go through the same presenter.
        static func macOS(
            sheets: any AppKitPanelPresenting = AppKitSheetPresenter(),
            fileDialog: (any FileDialogProviding)? = nil,
            exportDelivery: (any ExportDelivering)? = nil,
            lifecycle: (any ApplicationLifecycleObserving)? = nil,
            reviewPresenter: any ReviewPromptPresenting = SystemReviewPromptPresenter()
        ) -> NativeServices {
            NativeServices(
                sheets: sheets,
                fileDialog: fileDialog ?? AppKitFileDialog(sheets: sheets),
                exportDelivery: exportDelivery ?? AppKitExportDelivery(sheets: sheets),
                lifecycle: lifecycle ?? AppKitApplicationLifecycle(),
                reviewPresenter: reviewPresenter
            )
        }
    }

    /// Mac convenience construction: the coordinators that ask the user for a file take their presenter
    /// from the composition root, and these overloads supply the AppKit one for Mac callers and tests.
    extension DeriveCoordinator {
        convenience init(
            extractor: Extractor? = nil,
            authoringSpace: WorkingSpace = .current,
            scratchRoot: URL = FileManager.default.temporaryDirectory
        ) {
            self.init(
                extractor: extractor, authoringSpace: authoringSpace,
                sheets: AppKitSheetPresenter(),
                scratchRoot: scratchRoot)
        }
    }

    extension LookSaveCoordinator {
        convenience init(authoringSpace: WorkingSpace = .current) {
            let sheets = AppKitSheetPresenter()
            self.init(authoringSpace: authoringSpace, sheets: sheets, fileDialog: AppKitFileDialog(sheets: sheets))
        }
    }
#endif
