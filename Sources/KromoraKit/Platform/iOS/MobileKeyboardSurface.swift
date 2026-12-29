#if os(iOS)
    import GameController
    import SwiftUI
    import UIKit

    // Hardware keyboard routing on iPad, the counterpart of the Mac's `KeyboardSurface`. Letters,
    // digits and modified keys are menu key equivalents (`KromoraCommands`). Arrows, Space,
    // Return, Escape, Delete and hold-to-compare reach `KeyboardPressView`, which is first
    // responder on iPad, or with a hardware keyboard, while nothing that types is focused.

    /// Publishes the shortcut targets for the shell's scene, or nothing while a text field or a
    /// sheet has the keyboard.
    struct MobileKeyboardSurface: ViewModifier {
        let viewModel: AppViewModel
        let workspace: MobileWorkspaceModel
        /// A sheet or dialog the shell presents.
        let isShellCovered: Bool
        @State private var router: KeyboardCommandRouter
        @State private var textEntry = TextEntryFocus()

        init(viewModel: AppViewModel, workspace: MobileWorkspaceModel, isShellCovered: Bool) {
            self.viewModel = viewModel
            self.workspace = workspace
            self.isShellCovered = isShellCovered
            _router = State(initialValue: KeyboardCommandRouter(viewModel: viewModel))
        }

        private var suspension: KeyboardSuspension? {
            KeyboardSuspension(
                isEnteringText: textEntry.isActive,
                isCovered: isShellCovered
                    || (workspace.showsLibrary
                        ? workspace.libraryIsCovered : workspace.editorIsCovered)
                    || KeyboardCommandRouter.isModalPresented(viewModel)
                    || viewModel.status.errorMessage != nil
                    || viewModel.libraryPresentation.deletionConfirmation != nil)
        }

        func body(content: Content) -> some View {
            let suspension = suspension
            let isActive = suspension == nil
            let showsLibrary = workspace.showsLibrary
            content
                .background(
                    KeyboardPressSurface(router: router, isActive: isActive)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                )
                .focusedSceneValue(\.keyboardRouter, isActive ? router : nil)
                .focusedSceneValue(
                    \.keyboardContext,
                    isActive ? KeyboardContext(viewModel, showsLibrary: showsLibrary) : nil
                )
                .focusedSceneValue(
                    \.menuAvailability,
                    isActive
                        ? MenuCommandAvailability(viewModel, showsLibrary: showsLibrary) : nil
                )
                .focusedSceneValue(\.keyboardSuspension, suspension)
                .onAppear { router.host = workspace }
                .onReceive(publisher(UITextField.textDidBeginEditingNotification)) { began($0) }
                .onReceive(publisher(UITextView.textDidBeginEditingNotification)) { began($0) }
                .onReceive(publisher(UITextField.textDidEndEditingNotification)) { ended($0) }
                .onReceive(publisher(UITextView.textDidEndEditingNotification)) { ended($0) }
                // A hold's key-up goes elsewhere once the app is no longer in front.
                .onReceive(publisher(UIApplication.willResignActiveNotification)) { _ in
                    router.releaseHolds()
                }
        }

        private func publisher(_ name: Notification.Name) -> NotificationCenter.Publisher {
            NotificationCenter.default.publisher(for: name)
        }

        private func began(_ note: Notification) {
            guard let field = note.object as? UIResponder else { return }
            router.releaseHolds()
            textEntry.began(field)
        }

        private func ended(_ note: Notification) {
            guard let field = note.object as? UIResponder else { return }
            textEntry.ended(field)
        }
    }

    /// What a focused text field does with the keys the app's menu items replaced.
    @MainActor
    enum TextEntryResponder {
        enum Action { case cut, copy, paste, selectAll }

        /// False when nothing that types is focused, so the caller acts on the photo.
        static func send(_ action: Action) -> Bool {
            guard UIResponder.kromoraCurrent() is any UITextInput else { return false }
            let selector: Selector =
                switch action {
                case .cut: #selector(UIResponderStandardEditActions.cut(_:))
                case .copy: #selector(UIResponderStandardEditActions.copy(_:))
                case .paste: #selector(UIResponderStandardEditActions.paste(_:))
                case .selectAll: #selector(UIResponderStandardEditActions.selectAll(_:))
                }
            UIApplication.shared.sendAction(selector, to: nil, from: nil, for: nil)
            return true
        }

        static func undoRedo(_ direction: PadHistoryRouting.Direction) -> Bool {
            guard let field = UIResponder.kromoraCurrent(), field is any UITextInput else {
                return false
            }
            if let manager = field.undoManager {
                switch direction {
                case .undo: if manager.canUndo { manager.undo() }
                case .redo: if manager.canRedo { manager.redo() }
                }
            }
            return true
        }
    }

    /// Command-Z / Shift-Command-Z, routed as `UndoRedoRouting` does on the Mac: a focused field
    /// undoes its own text, anything else undoes the photo edit.
    @MainActor
    enum PadHistoryRouting {
        enum Direction { case undo, redo }

        static func perform(_ direction: Direction) {
            guard !TextEntryResponder.undoRedo(direction) else { return }
            NotificationCenter.default.post(
                name: direction == .undo ? .undoEdit : .redoEdit, object: nil)
        }
    }

    extension UIResponder {
        private static weak var kromoraCaptured: UIResponder?

        fileprivate static func kromoraCurrent() -> UIResponder? {
            kromoraCaptured = nil
            UIApplication.shared.sendAction(
                #selector(kromoraCapture), to: nil, from: nil, for: nil)
            return kromoraCaptured
        }

        @objc private func kromoraCapture() { UIResponder.kromoraCaptured = self }
    }

    private struct KeyboardPressSurface: UIViewRepresentable {
        let router: KeyboardCommandRouter
        let isActive: Bool

        func makeUIView(context: Context) -> KeyboardPressView {
            KeyboardPressView(router: router)
        }

        func updateUIView(_ view: KeyboardPressView, context: Context) {
            view.isActive = isActive
            if isActive { view.claimKeyboard() } else { router.releaseHolds() }
        }
    }

    final class KeyboardPressView: UIView {
        private let router: KeyboardCommandRouter
        var isActive = true

        init(router: KeyboardCommandRouter) {
            self.router = router
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override var canBecomeFirstResponder: Bool { true }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            NotificationCenter.default.addObserver(
                self, selector: #selector(claimKeyboard), name: .GCKeyboardDidConnect, object: nil)
            claimKeyboard()
        }

        /// Deferred so a field or sheet that is taking over gets there first. A text field that
        /// is typing is never displaced. An iPhone without a keyboard claims nothing: there a
        /// first responder makes UIKit add its input window.
        @objc func claimKeyboard() {
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.window != nil,
                    UIDevice.current.userInterfaceIdiom == .pad || GCKeyboard.coalesced != nil,
                    !(UIResponder.kromoraCurrent() is any UITextInput)
                else { return }
                _ = self.becomeFirstResponder()
            }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = presses.filter { !claims($0, phase: .down) }
            if !rest.isEmpty { super.pressesBegan(rest, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = presses.filter { !claims($0, phase: .up) }
            if !rest.isEmpty { super.pressesEnded(rest, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            router.releaseHolds()
            super.pressesCancelled(presses, with: event)
        }

        private func claims(_ press: UIPress, phase: KeyInput.Phase) -> Bool {
            guard isActive, let key = press.key,
                let input = KeyInput(
                    usage: key.keyCode, modifiers: EventModifiers(key.modifierFlags), phase: phase)
            else { return false }
            return router.perform(input)
        }
    }

    extension KeyInput {
        /// The keys the surface owns; nil for everything the menu items or the system take.
        init?(usage: UIKeyboardHIDUsage, modifiers: EventModifiers, phase: Phase) {
            let key: Key
            switch usage {
            case .keyboardLeftArrow: key = .arrow(.left)
            case .keyboardRightArrow: key = .arrow(.right)
            case .keyboardUpArrow: key = .arrow(.up)
            case .keyboardDownArrow: key = .arrow(.down)
            case .keyboardSpacebar: key = .space
            case .keyboardReturnOrEnter, .keypadEnter: key = .return
            case .keyboardEscape: key = .escape
            case .keyboardDeleteOrBackspace: key = .delete
            case .keyboardDeleteForward: key = .forwardDelete
            case .keyboardBackslash: key = .character("\\")
            default: return nil
            }
            self.init(key, modifiers: modifiers, phase: phase)
        }
    }

    /// A tap that reports the modifier keys held with it, for additive and range selection from
    /// a keyboard and pointer.
    struct ModifierTapGesture: UIGestureRecognizerRepresentable {
        let action: (EventModifiers) -> Void

        func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
            UITapGestureRecognizer()
        }

        func handleUIGestureRecognizerAction(
            _ recognizer: UITapGestureRecognizer, context: Context
        ) {
            action(EventModifiers(recognizer.modifierFlags))
        }
    }
#endif
