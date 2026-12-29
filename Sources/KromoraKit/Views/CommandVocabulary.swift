import SwiftUI

// The command vocabulary shared by the Mac menu bar, the keyboard catalog and the notification
// routing in `KeyboardCommandRouter`. These are plain values with no native view or window API,
// so the iPad command surface can reuse them. The Mac `Commands` that post them live in
// `MenuCommands.swift`.

/// The edit-transfer shortcuts deliberately include Option so they do not compete with AppKit's
/// standard Command-C/Command-V actions when a text field owns the first responder.
enum KromoraEditTransferShortcuts {
    static let modifiers: EventModifiers = [.command, .option]
    static let copyKey: KeyEquivalent = "c"
    static let pasteKey: KeyEquivalent = "v"
}

/// Shift+A applies Auto. Plain A already toggles the retouch visualization, so the shifted
/// variant keeps both editor commands available without changing the existing gesture. The menu
/// item carries the key equivalent: AppKit offers it to a focused text field first, so typing a
/// capital A is never stolen, and it is the last chance before the system alert for other focus.
enum KromoraAutoAdjustmentShortcut {
    static let displayString = "⇧A"
    static let menuTitle = "Apply Auto Edits"
    static let referenceAction = "Apply Auto edits"
}

// MARK: - Notification names

extension Notification.Name {
    static let openImage = Notification.Name("Kromora.openImage")
    static let chooseLookFolder = Notification.Name("Kromora.chooseLookFolder")
    static let importLook = Notification.Name("Kromora.importLook")
    static let importFromPhotos = Notification.Name("Kromora.importFromPhotos")
    static let openSourceFolder = Notification.Name("Kromora.openSourceFolder")
    static let importFromRemovableMedia = Notification.Name("Kromora.importFromRemovableMedia")
    static let refreshSourceFolder = Notification.Name("Kromora.refreshSourceFolder")
    static let undoEdit = Notification.Name("Kromora.undoEdit")
    static let redoEdit = Notification.Name("Kromora.redoEdit")
    static let applyAutoAdjustment = Notification.Name("Kromora.applyAutoAdjustment")
    /// Notification used by the View menu command to clear a committed rotation.
    static let resetRotation = Notification.Name("Kromora.resetRotation")
    static let manageLibraries = Notification.Name("Kromora.manageLibraries")
    static let toggleInspector = Notification.Name("Kromora.toggleInspector")
    static let showKeyboardShortcuts = Notification.Name("Kromora.showKeyboardShortcuts")
    static let toggleCaptureMetadataOverlay = Notification.Name(
        "Kromora.toggleCaptureMetadataOverlay")
    static let deriveRecipe = Notification.Name("Kromora.deriveRecipe")
}
