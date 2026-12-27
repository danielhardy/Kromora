import SwiftUI

/// Presents the selective-copy sheet by observing the edit clipboard directly, so dialog and
/// category changes never invalidate the app's root observers.
struct SelectiveCopySheetModifier: ViewModifier {
    let viewModel: AppViewModel

    func body(content: Content) -> some View {
        @Bindable var clipboard = viewModel.editClipboardWorkflow
        return content.sheet(isPresented: $clipboard.isSelectiveCopyDialogPresented) {
            SelectiveCopySheet(
                categories: $clipboard.selectiveCopyCategories,
                sourceName: clipboard.selectiveCopySource?.name ?? viewModel.sourceName,
                onCopy: clipboard.confirmSelectiveCopy,
                onCancel: clipboard.cancelSelectiveCopy
            )
        }
    }
}
