#if os(macOS)
    import AppKit
    import UniformTypeIdentifiers

    /// Where the sharing picker opens: a rect in `view`'s coordinates, and the edge it prefers.
    @MainActor
    struct SharePickerPlacement {
        let view: NSView
        let rect: NSRect
        var edge: NSRectEdge = .minY

        /// Nil unless `anchor` is in a window, visible, and has real bounds, so a zero-size or hidden
        /// toolbar copy never positions the picker at the window edge.
        init?(anchor: NSView) {
            guard anchor.window != nil, !anchor.isHiddenOrHasHiddenAncestor,
                anchor.bounds.width > 0, anchor.bounds.height > 0
            else { return nil }
            self.view = anchor
            self.rect = anchor.bounds
        }

        init(view: NSView, rect: NSRect, edge: NSRectEdge = .minY) {
            self.view = view
            self.rect = rect
            self.edge = edge
        }
    }

    /// The AppKit half of Copy: the system Copy service's titles and the pasteboard type the Copy
    /// replacement writes. The encoding policy itself is `ShareCopyPolicy` in the workflow.
    extension ShareCopyPolicy {
        /// The Copy label the system uses in the current language, from AppKit's own strings.
        static var serviceTitle: String {
            Bundle(for: NSApplication.self).localizedString(
                forKey: "Copy", value: "Copy", table: "MenuCommands")
        }
        /// Titles that identify the system Copy service among the proposed ones.
        static var nativeTitles: Set<String> { [serviceTitle, "Copy"] }
        /// JPEG is the type every paste target decodes; the working-space profile is embedded.
        static let pasteboardType = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
    }

    enum SharePasteboardWriter {
        /// Replaces the pasteboard contents with one image item per encoded photo. Several photos
        /// become several pasteboard items; targets that accept only one image take the first.
        @MainActor
        static func write(_ images: [Data], to pasteboard: NSPasteboard) -> Bool {
            guard !images.isEmpty else { return false }
            let items = images.map { data -> NSPasteboardItem in
                let item = NSPasteboardItem()
                item.setData(data, forType: ShareCopyPolicy.pasteboardType)
                return item
            }
            pasteboard.clearContents()
            return pasteboard.writeObjects(items)
        }
    }

    /// Keeps a live sharing picker and its delegate alive until its session ends.
    @MainActor
    final class SharePickerSession {
        let picker: NSSharingServicePicker
        let delegate: SharePickerDelegate

        init(picker: NSSharingServicePicker, delegate: SharePickerDelegate) {
            self.picker = picker
            self.delegate = delegate
        }
    }

    /// Keeps temporary share files alive until the chosen service finishes, fails, or the picker is
    /// dismissed without a choice.
    @MainActor
    final class SharePickerDelegate: NSObject, @MainActor NSSharingServicePickerDelegate,
        @MainActor NSSharingServiceDelegate
    {
        private let onFinish: () -> Void
        private let copyService: (String) -> NSSharingService?
        private let nativeCopyTitles: Set<String>

        init(
            copyService: @escaping (String) -> NSSharingService? = { _ in nil },
            nativeCopyTitles: Set<String> = ShareCopyPolicy.nativeTitles,
            onFinish: @escaping () -> Void
        ) {
            self.copyService = copyService
            self.nativeCopyTitles = nativeCopyTitles
            self.onFinish = onFinish
        }

        /// Swaps the system Copy, which does not write image data, for the workflow's own.
        func sharingServicePicker(
            _ picker: NSSharingServicePicker, sharingServicesForItems items: [Any],
            proposedSharingServices proposedServices: [NSSharingService]
        ) -> [NSSharingService] {
            var services = proposedServices
            if let index = services.firstIndex(where: { nativeCopyTitles.contains($0.title) }) {
                guard let replacement = copyService(services[index].title) else { return services }
                services[index] = replacement
                return services
            }

            guard let replacement = copyService(ShareCopyPolicy.serviceTitle) else {
                return services
            }
            services.append(replacement)
            return services
        }

        func sharingServicePicker(
            _ picker: NSSharingServicePicker, didChoose service: NSSharingService?
        ) {
            guard let service else {
                onFinish()
                return
            }
            service.delegate = self
        }

        func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
            onFinish()
        }

        func sharingService(
            _ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error
        ) {
            onFinish()
        }
    }
#endif
