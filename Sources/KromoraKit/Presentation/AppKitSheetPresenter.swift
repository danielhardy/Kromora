#if os(macOS)
    import AppKit

    /// The Mac refinement of ``SheetPresenting``: the panel-configuring overloads that name AppKit
    /// panels and accessory views. The value-based requests of the shared seam forward to them, so a Mac
    /// presenter (the real one or a test double) implements only the native entry points.
    @MainActor
    protocol AppKitPanelPresenting: SheetPresenting {
        /// `configure` runs on the real panel just before it is shown; fakes need not call it.
        func chooseSaveURL(configure: (NSSavePanel) -> Void) async -> URL?
        func chooseOpenURLs(configure: (NSOpenPanel) -> Void) async -> [URL]?
        /// Export Step 1: shows `accessory` (target review and settings) with Continue and Cancel.
        /// `true` when the user chose Continue; nothing is started or written either way.
        func confirmExportSetup(title: String, message: String, accessory: NSView) async -> Bool
    }

    extension AppKitPanelPresenting {
        func chooseSaveURL(_ request: SaveURLRequest) async -> URL? {
            await chooseSaveURL { request.configure($0) }
        }

        func chooseOpenURLs(_ request: OpenURLRequest) async -> [URL]? {
            await chooseOpenURLs { request.configure($0) }
        }
    }

    extension SaveURLRequest {
        @MainActor func configure(_ panel: NSSavePanel) {
            panel.title = title
            if let suggestedName { panel.nameFieldStringValue = suggestedName }
            if let directoryURL { panel.directoryURL = directoryURL }
            if !allowedContentTypes.isEmpty { panel.allowedContentTypes = allowedContentTypes }
        }
    }

    extension OpenURLRequest {
        @MainActor func configure(_ panel: NSOpenPanel) {
            panel.title = title
            if let message { panel.message = message }
            if let prompt { panel.prompt = prompt }
            panel.canChooseFiles = canChooseFiles
            panel.canChooseDirectories = canChooseDirectories
            panel.canCreateDirectories = canCreateDirectories
            panel.allowsMultipleSelection = allowsMultipleSelection
            if !allowedContentTypes.isEmpty { panel.allowedContentTypes = allowedContentTypes }
            if let directoryURL { panel.directoryURL = directoryURL }
        }
    }

    extension ConfirmationStyle {
        var alertStyle: NSAlert.Style {
            switch self {
            case .informational: .informational
            case .warning: .warning
            case .critical: .critical
            }
        }
    }

    /// Production implementation: attaches to the key (else main) window as a sheet, and uses
    /// a free-standing alert window when none exists, without entering a nested modal run loop.
    @MainActor
    struct AppKitSheetPresenter: AppKitPanelPresenting {
        private var hostWindow: NSWindow? { NSApp.keyWindow ?? NSApp.mainWindow }

        func chooseSaveURL(configure: (NSSavePanel) -> Void) async -> URL? {
            let panel = NSSavePanel()
            configure(panel)
            let response = await present(panel)
            return response == .OK ? panel.url : nil
        }

        func chooseOpenURLs(configure: (NSOpenPanel) -> Void) async -> [URL]? {
            let panel = NSOpenPanel()
            configure(panel)
            let response = await present(panel)
            return response == .OK ? panel.urls : nil
        }

        func confirmExportSetup(title: String, message: String, accessory: NSView) async -> Bool {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Cancel")
            accessory.layoutSubtreeIfNeeded()
            accessory.setFrameSize(accessory.fittingSize)
            alert.accessoryView = accessory
            return await presentConfirmation(alert)
        }

        func confirm(
            message: String, informativeText: String, style: ConfirmationStyle, buttons: [String]
        ) async -> Bool {
            let alert = NSAlert()
            alert.messageText = message
            alert.informativeText = informativeText
            alert.alertStyle = style.alertStyle
            for title in buttons { alert.addButton(withTitle: title) }
            return await presentConfirmation(alert)
        }

        private func presentConfirmation(_ alert: NSAlert) async -> Bool {
            if let window = hostWindow {
                return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
            }
            // No window to attach to (a quit after the last window closed): show the alert's own window
            // without a nested run loop and route the buttons through `AlertButtonResponder`.
            NSApp.activate()
            return await withCheckedContinuation { continuation in
                let responder = AlertButtonResponder()
                responder.onChoose = { index in
                    alert.window.orderOut(nil)
                    responder.onChoose = nil
                    continuation.resume(returning: index == 0)
                }
                for (index, button) in alert.buttons.enumerated() {
                    button.tag = index
                    button.target = responder
                    button.action = #selector(AlertButtonResponder.choose(_:))
                }
                // Buttons hold their target weakly; `onChoose` captures the responder until it fires.
                alert.layout()
                alert.window.center()
                alert.window.makeKeyAndOrderFront(nil)
            }
        }

        private func present(_ panel: NSSavePanel) async -> NSApplication.ModalResponse {
            await withCheckedContinuation { continuation in
                if let window = hostWindow {
                    panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
                } else {
                    panel.begin { continuation.resume(returning: $0) }
                }
            }
        }
    }

    /// Target for the buttons of an alert shown without a host window.
    @MainActor
    private final class AlertButtonResponder: NSObject {
        var onChoose: ((Int) -> Void)?

        @objc func choose(_ sender: NSButton) { onChoose?(sender.tag) }
    }
#endif
