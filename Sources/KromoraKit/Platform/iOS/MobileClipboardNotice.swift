#if os(iOS)
    import SwiftUI

    /// Shows the result of copying or pasting edits, which the Mac puts in its status bar. A
    /// success passes by itself; a failure stays until dismissed.
    struct MobileClipboardNotice: ViewModifier {
        let clipboard: EditClipboardCoordinator

        func body(content: Content) -> some View {
            content
                .overlay(alignment: .top) {
                    if let notice = clipboard.notice, !notice.isFailure {
                        Text(notice.message)
                            .font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .glassEffect(in: .rect(cornerRadius: 16))
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
                .animation(.default, value: clipboard.notice)
                .task(id: clipboard.notice) {
                    guard let notice = clipboard.notice, !notice.isFailure else { return }
                    AccessibilityNotification.Announcement(notice.message).post()
                    guard (try? await Task.sleep(for: .seconds(3))) != nil else { return }
                    clipboard.dismissNotice(id: notice.id)
                }
                .alert(
                    "Some edits could not be read",
                    isPresented: Binding(
                        get: { clipboard.notice?.isFailure == true },
                        set: { if !$0, let id = clipboard.notice?.id { clipboard.dismissNotice(id: id) } }
                    ),
                    presenting: clipboard.notice
                ) { _ in
                    Button("OK", role: .cancel) {}
                } message: { notice in
                    Text(notice.message)
                }
        }
    }
#endif
