#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The files one Library drag carries, and the image drawn under the pointer while it moves.
struct LibraryPhotoDrag {
    let providers: [NSFilePromiseProvider]
    let preview: NSImage?
}

/// AppKit counts physical clicks before main-actor delivery. A thumbnail publication or slow
/// selection callback must not reset a SwiftUI double-tap recognizer between the two clicks.
struct LibraryCellClickSurface: NSViewRepresentable {
    /// Shared `EventModifiers` delivery; the NSView translates flags at the press.
    let onSelect: (EventModifiers) -> Void
    let onOpen: () -> Void
    /// Receives the cell's thumbnail-square origin and size in SwiftUI window coordinates just
    /// before `onOpen`, so the Edit handoff can start from the clicked cell.
    var onOpenFrame: ((CGRect?) -> Void)?
    /// Whether the cell is in the Library selection. A plain press on a selected cell applies its
    /// selection on release instead, so a press that becomes a drag keeps the whole selection.
    var isSelected = false
    /// The files a drag from this cell carries. Nil leaves the cell without a drag, as in the Edit
    /// filmstrip, and its presses then select immediately as before.
    var makeDrag: (() -> LibraryPhotoDrag)?

    func makeNSView(context: Context) -> LibraryCellClickNSView {
        let view = LibraryCellClickNSView(frame: .zero)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: LibraryCellClickNSView, context: Context) {
        view.onSelect = onSelect
        view.onOpen = onOpen
        view.onOpenFrame = onOpenFrame
        view.isSelected = isSelected
        view.makeDrag = makeDrag
    }
}

final class LibraryCellClickNSView: NSView {
    var onSelect: ((EventModifiers) -> Void)?
    var onOpen: (() -> Void)?
    var onOpenFrame: ((CGRect?) -> Void)?
    var isSelected = false
    var makeDrag: (() -> LibraryPhotoDrag)?

    /// How far, in points, a press must travel before it becomes a drag. AppKit publishes no
    /// constant for the system drag threshold, so this is the conventional drag slop.
    static let dragThreshold: CGFloat = 4

    /// Where the current press began, in window coordinates. Nil when no press is in progress.
    private var pressOrigin: NSPoint?
    /// The modifiers of a plain press on a selected cell, whose selection waits for the release.
    private var deferredSelectionModifiers: NSEvent.ModifierFlags?
    private var dragBegan = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        pressOrigin = nil
        deferredSelectionModifiers = nil
        dragBegan = false
        if event.clickCount == 2 {
            // Opening establishes focus once, without replaying Command/Shift selection toggles.
            onOpenFrame?(windowTopLeftFrame())
            onOpen?()
        } else if event.clickCount == 1 {
            pressOrigin = event.locationInWindow
            let modifiers = event.modifierFlags
            if isSelected, makeDrag != nil, modifiers.intersection([.command, .shift]).isEmpty {
                deferredSelectionModifiers = modifiers
            } else {
                onSelect?(EventModifiers(modifiers))
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = pressOrigin, !dragBegan,
            Self.exceedsDragThreshold(from: origin, to: event.locationInWindow)
        else { return }
        dragBegan = true
        // The drag carries the selection as it stands, so the press must leave it alone.
        deferredSelectionModifiers = nil
        guard let drag = makeDrag?(), !drag.providers.isEmpty else { return }
        // The preview covers the square thumbnail at the top of the cell, not its caption.
        let side = min(bounds.width, bounds.height)
        let frame = NSRect(x: bounds.minX, y: bounds.maxY - side, width: side, height: side)
        let contents = drag.preview ?? NSWorkspace.shared.icon(for: .jpeg)
        let items = drag.providers.map { provider -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: provider)
            item.setDraggingFrame(frame, contents: contents)
            return item
        }
        beginDraggingSession(with: items, event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        let modifiers = deferredSelectionModifiers
        let dragged = dragBegan
        pressOrigin = nil
        deferredSelectionModifiers = nil
        guard !dragged, let modifiers else { return }
        onSelect?(EventModifiers(modifiers))
    }

    /// Whether a press has moved far enough, from `origin` to `point`, to be a drag.
    static func exceedsDragThreshold(from origin: NSPoint, to point: NSPoint) -> Bool {
        hypot(point.x - origin.x, point.y - origin.y) >= dragThreshold
    }

    /// This view's bounds in top-left window coordinates, matching SwiftUI's global space.
    private func windowTopLeftFrame() -> CGRect? {
        guard let contentHeight = window?.contentView?.bounds.height else { return nil }
        let rect = convert(bounds, to: nil)
        return CGRect(x: rect.minX, y: contentHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}

extension LibraryCellClickNSView: NSDraggingSource {
    /// Dropping a photo copies it: the destination receives its own JPEG and the Library is unchanged.
    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }
}
#endif
