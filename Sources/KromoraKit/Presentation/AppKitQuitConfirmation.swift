#if os(macOS)
    import AppKit

    @MainActor
    struct AppKitQuitConfirmation: QuitConfirmationPresenting {
        var sheets: any SheetPresenting = AppKitSheetPresenter()

        func confirmQuit(message: String) async -> Bool {
            // Cancel is first so it is the default button; the seam reports the first button as true.
            let cancelled = await sheets.confirm(
                message: message,
                informativeText: "Work already finished is kept. Anything still running stops.",
                style: .warning,
                buttons: ["Cancel", "Quit"]
            )
            return !cancelled
        }
    }
#endif
