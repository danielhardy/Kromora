#if os(macOS)
    import AppKit
    import StoreKit

    /// The Mac review request. On macOS the StoreKit API is scoped to a view controller, not a scene.
    @MainActor
    struct SystemReviewPromptPresenter: ReviewPromptPresenting {
        var isWindowCovered: Bool {
            !NSApp.isActive || NSApp.keyWindow == nil
                || NSApp.windows.contains { $0.attachedSheet != nil }
                || NSApp.modalWindow != nil
        }

        func requestReview() -> Bool {
            guard let controller = NSApp.keyWindow?.contentViewController else { return false }
            AppStore.requestReview(in: controller)
            return true
        }
    }
#endif
