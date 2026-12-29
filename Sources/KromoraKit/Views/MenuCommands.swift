import SwiftUI

// The menus and the notifications they post, shared by the Mac menu bar and the iPad one. These live in KromoraKit rather
// than beside `@main` so the executable target stays a thin entry point (and so
// the menu can be exercised from tests).

// MARK: - Commands

#if os(macOS)
/// Command-Z / Shift-Command-Z. A modified menu key equivalent fires even while a text field is
/// editing, so the menu action decides: a field editor undoes its own text, anything else undoes
/// the photo edit through the existing notifications.
@MainActor
enum UndoRedoRouting {
    enum Direction { case undo, redo }

    static func perform(_ direction: Direction, in window: NSWindow?) {
        if let editor = window?.firstResponder as? NSTextView, let manager = editor.undoManager {
            switch direction {
            case .undo: if manager.canUndo { manager.undo() }
            case .redo: if manager.canRedo { manager.redo() }
            }
            return
        }
        NotificationCenter.default.post(
            name: direction == .undo ? .undoEdit : .redoEdit, object: nil
        )
    }
}
#endif

/// Kromora's menus, replacing SwiftUI's default "New" group. On iPad they also give the hardware
/// keyboard its shortcuts and the list shown while Command is held.
///
/// One of two entry points KromoraKit exposes to the executable (the other is
/// `ContentView`). Commands that need a photo or selection run through the focused
/// `KeyboardCommandRouter` and are enabled by the focused `MenuCommandAvailability`; the remaining
/// items post a notification that `MenuCommandReceivers` picks up on the view side.
public struct KromoraCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @Bindable private var settings: KromoraSettings
    @FocusedValue(\.keyboardRouter) private var keyboardRouter
    @FocusedValue(\.keyboardContext) private var keyboardContext
    @FocusedValue(\.menuAvailability) private var availability
    @FocusedValue(\.keyboardSuspension) private var suspension

    public init(settings: KromoraSettings = KromoraSettings()) {
        _settings = Bindable(wrappedValue: settings)
    }

    public var body: some Commands {
        #if os(macOS)
            CommandGroup(replacing: .appInfo) {
                Button("About Kromora") { openWindow(id: KromoraAboutView.windowID) }
            }
        #endif

        // These editor commands belong in AppKit's View menu, with Enter Full Screen.
        CommandGroup(replacing: .sidebar) {
            #if os(macOS)
                Toggle("Show Photo Names", isOn: $settings.showPhotoNames)
                    .accessibilityLabel("Show Photo Names")

                Divider()
            #endif

            keyboardItems(.view)

            Button("Reset Rotation") { post(.resetRotation) }
                .accessibilityLabel("Reset Rotation")
                .disabled(isPhotoHidden)

            #if os(macOS)
                Button(settings.showClippingAlerts ? "Hide Clipping Alerts" : "Show Clipping Alerts") {
                    settings.showClippingAlerts.toggle()
                }
                .accessibilityLabel(
                    settings.showClippingAlerts ? "Hide Clipping Alerts" : "Show Clipping Alerts"
                )
            #endif

            Button("Info Inspector") { post(.toggleInspector) }
                .keyboardShortcut("i", modifiers: .command)
                .accessibilityLabel("Info Inspector")
                .disabled(isPhotoHidden)

            Divider()

            Button("Keyboard Shortcuts…") { post(.showKeyboardShortcuts) }
                .disabled(isSuspended)
        }

        CommandMenu("Photo") { keyboardItems(.photo) }

        CommandMenu("Tools") { keyboardItems(.tools) }

        // Undo/Redo live in the Edit menu. The items stay enabled: a focused text field can have
        // text to undo while the photo has none, so photo `canUndo` is not the whole answer. The
        // titles follow the focused window's action name.
        CommandGroup(replacing: .undoRedo) {
            Button(availability?.undoTitle ?? "Undo") {
                #if os(macOS)
                    UndoRedoRouting.perform(.undo, in: NSApp.keyWindow)
                #else
                    PadHistoryRouting.perform(.undo)
                #endif
            }
            .keyboardShortcut("z", modifiers: [.command])
            .disabled(suspension == .covered)
            Button(availability?.redoTitle ?? "Redo") {
                #if os(macOS)
                    UndoRedoRouting.perform(.redo, in: NSApp.keyWindow)
                #else
                    PadHistoryRouting.perform(.redo)
                #endif
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(suspension == .covered)
        }

        // The Mac's surface takes Command-C/V/A through the standard Edit commands. iPad has no
        // such hook, so these replace them and hand a focused text field its own action back.
        #if os(iOS)
            CommandGroup(replacing: .pasteboard) {
                Button("Cut") { _ = TextEntryResponder.send(.cut) }
                    .keyboardShortcut("x", modifiers: .command)
                    .disabled(suspension != .textEntry)
                Button("Copy") {
                    if !TextEntryResponder.send(.copy) { run(.selectiveCopy) }
                }
                .keyboardShortcut("c", modifiers: .command)
                .disabled(suspension != .textEntry && !isEnabled(.selectiveCopy))
                Button("Paste") {
                    if !TextEntryResponder.send(.paste) { run(.pasteEdits) }
                }
                .keyboardShortcut("v", modifiers: .command)
                .disabled(suspension != .textEntry && !isEnabled(.pasteEdits))
                Button("Select All") {
                    if !TextEntryResponder.send(.selectAll) { keyboardRouter?.selectAllInGrid() }
                }
                .keyboardShortcut("a", modifiers: .command)
                .disabled(suspension != .textEntry && keyboardContext?.isGrid != true)
            }
        #endif

        CommandGroup(replacing: .newItem) {
            #if os(macOS)
                Button("Export Library…") { openWindow(id: LocalLibraryManagerView.windowID) }
                    .disabled(!MenuCommandAvailability.isTransferAvailable(availability))
                Button("Import Library…") { openWindow(id: LocalLibraryManagerView.windowID) }
                    .disabled(!MenuCommandAvailability.isTransferAvailable(availability))
                Button("Manage Libraries…") { openWindow(id: LocalLibraryManagerView.windowID) }
            #else
                Button("Manage Libraries…") { post(.manageLibraries) }
                    .disabled(isSuspended)
            #endif
            Divider()

            Button("Open Image…") { post(.openImage) }
                .keyboardShortcut("o")
                .disabled(!MenuCommandAvailability.isLibraryReady(availability))

            #if os(macOS)
                Button("Choose Look Folder…") { post(.chooseLookFolder) }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
            #endif

            Button("Import Look…") { post(.importLook) }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(isSuspended)

            Divider()

            Button("Import from Photos…") { post(.importFromPhotos) }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(!MenuCommandAvailability.isLibraryReady(availability))

            Button("Import Folder…") { post(.openSourceFolder) }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(!MenuCommandAvailability.isLibraryReady(availability))

            Button("Import from Removable Media…") { post(.importFromRemovableMedia) }
                .disabled(!MenuCommandAvailability.isLibraryReady(availability))

            Button("Rebuild Library Index") { post(.refreshSourceFolder) }
                .keyboardShortcut("r", modifiers: [.command])

            Button("Delete Selected Photos") { run(.deleteSelectedPhotos) }
                .keyboardShortcut(.delete)
                .disabled(!isEnabled(.deleteSelectedPhotos))

            Divider()

            Button("Reset Photo") { run(.resetPhoto) }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!isEnabled(.resetPhoto))

            Button(KromoraAutoAdjustmentShortcut.menuTitle) { post(.applyAutoAdjustment) }
                .keyboardShortcut("a", modifiers: .shift)
                .disabled(keyboardContext?.canAutoAdjust != true)

            Divider()

            Button("Copy Edits…") { run(.selectiveCopy) }
                .disabled(!isEnabled(.selectiveCopy))
            Button("Copy All Edits") { run(.copyAllEdits) }
                .keyboardShortcut(
                    KromoraEditTransferShortcuts.copyKey,
                    modifiers: KromoraEditTransferShortcuts.modifiers
                )
                .disabled(!isEnabled(.copyAllEdits))
            Button("Paste Edits") { run(.pasteEdits) }
                .keyboardShortcut(
                    KromoraEditTransferShortcuts.pasteKey,
                    modifiers: KromoraEditTransferShortcuts.modifiers
                )
                .disabled(!isEnabled(.pasteEdits))

            Divider()

            #if os(macOS)
                Button("Derive Look from JPG…") { post(.deriveRecipe) }
                    .keyboardShortcut("d")
            #endif

            Button("Save as Look/LUT…") { run(.saveLook) }
                .disabled(!isEnabled(.saveLook))

            Divider()

            Button("Export…") { run(.export) }
                .keyboardShortcut("s")
                .disabled(!isEnabled(.export))

            // iPad offers the original bundle from inside Export.
            #if os(macOS)
                Button("Edit in External Editor…") { run(.editInExternalEditor) }
                    .keyboardShortcut("e", modifiers: [.command, .option])
                    .disabled(!isEnabled(.editInExternalEditor))

                Button("Export Original + Settings Bundle…") { run(.exportOriginalWithSettings) }
                    .keyboardShortcut("b", modifiers: [.command, .option])
                    .disabled(!isEnabled(.exportOriginalWithSettings))
            #endif
        }
    }

    /// Plain-key shortcuts as menu items, built from the catalog. The action goes through
    /// `KeyboardCommandRouter`, which is where precedence and context live. A disabled item still
    /// swallows its key (no alert), so greying a command out is silent as well as truthful.
    @ViewBuilder
    private func keyboardItems(_ menu: KeyboardShortcutSpec.Menu) -> some View {
        ForEach(KeyboardShortcutCatalog.menuItems(in: menu)) { binding in
            Button(binding.title) { keyboardRouter?.perform(binding.input) }
                .keyboardShortcut(binding.key, modifiers: binding.modifiers)
                .disabled(!isEnabled(binding.command))
        }
    }

    private func isEnabled(_ command: KeyboardCommand) -> Bool {
        guard keyboardRouter != nil, let keyboardContext else { return false }
        return command.isAvailable(in: keyboardContext)
    }

    private func run(_ command: MenuCommand) { keyboardRouter?.perform(command) }

    private func isEnabled(_ command: MenuCommand) -> Bool {
        availability?.isEnabled(command) ?? false
    }

    /// Commands with no availability of their own still stay off while a field or sheet has the
    /// keyboard. Always false on the Mac, where AppKit decides.
    private var isSuspended: Bool { suspension != nil }

    /// iPad only: no editor photo on screen for a command to change.
    private var isPhotoHidden: Bool {
        #if os(macOS)
            false
        #else
            keyboardContext?.hasImage != true
        #endif
    }

    private func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: nil)
    }
}

// MARK: - Receivers

/// Bridges the menu's notifications back to the view model.
struct MenuCommandReceivers: ViewModifier {
    let viewModel: AppViewModel

    func body(content: Content) -> some View {
        content
            .modifier(AutoAdjustmentCommandReceiver(viewModel: viewModel))
            .modifier(FileMenuCommandReceiver(viewModel: viewModel))
            .modifier(ViewMenuCommandReceivers(viewModel: viewModel))
    }
}

private struct FileMenuCommandReceiver: ViewModifier {
    let viewModel: AppViewModel

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .openImage)) { _ in
                viewModel.openImageDialog()
            }
            .onReceive(NotificationCenter.default.publisher(for: .chooseLookFolder)) { _ in
                viewModel.chooseLookFolder()
            }
            .onReceive(NotificationCenter.default.publisher(for: .importLook)) { _ in
                viewModel.chooseLookFile()
            }
            .onReceive(NotificationCenter.default.publisher(for: .importFromPhotos)) { _ in
                viewModel.importFromPhotos()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openSourceFolder)) { _ in
                viewModel.chooseSourceFolder()
            }
            .onReceive(NotificationCenter.default.publisher(for: .importFromRemovableMedia)) { _ in
                viewModel.importFromRemovableMedia()
            }
            .onReceive(NotificationCenter.default.publisher(for: .refreshSourceFolder)) { _ in
                viewModel.refreshSource()
            }
            .onReceive(NotificationCenter.default.publisher(for: .undoEdit)) { _ in
                // A pending culling change (pick/reject/rating) is undoable once edit history is empty.
                if viewModel.canUndo {
                    viewModel.undo()
                } else {
                    _ = viewModel.undoCullingChange()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .redoEdit)) { _ in
                viewModel.redo()
            }
            #if os(macOS)
                .onReceive(NotificationCenter.default.publisher(for: .deriveRecipe)) { _ in
                    viewModel.presentRecipeExtractor()
                }
            #endif
    }
}

private struct AutoAdjustmentCommandReceiver: ViewModifier {
    let viewModel: AppViewModel

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .applyAutoAdjustment)) { _ in
            viewModel.runAutoAdjustment()
        }
    }
}

/// Receivers for the editor actions exposed from the View menu. Keeping these separate from the
/// larger File-menu receiver chain keeps SwiftUI's modifier expression type-checkable.
private struct ViewMenuCommandReceivers: ViewModifier {
    let viewModel: AppViewModel

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .resetRotation)) { _ in
                viewModel.resetRotation()
            }
            // iPad's Info belongs to the editor's own views, so its shell receives this one.
            #if os(macOS)
                .onReceive(NotificationCenter.default.publisher(for: .toggleInspector)) { _ in
                    viewModel.toggleInspector()
                }
            #endif
    }
}
