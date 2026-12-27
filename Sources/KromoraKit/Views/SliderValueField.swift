import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// A slider's value readout that turns into a numeric field on click or tap.
///
/// Return commits; Escape, the keyboard's Cancel button or moving focus away cancels. Input is
/// validated by `SliderValueEntry`, which shares the slider's range and step, so an out-of-range
/// number is rejected with a visible message and never applied. A commit goes through the same binding and begin/end interaction
/// hooks as a slider drag, and typing the current value does nothing.
struct SliderValueField: View {
    let title: String
    @Binding var value: Double
    let entry: SliderValueEntry
    /// The text shown while not editing.
    let readout: String
    var width: CGFloat = 68
    var font: Font = .system(.caption, design: .monospaced)
    var foreground: Color?
    var alignment: Alignment = .trailing
    /// Grows the tappable readout on touch surfaces; `nil` keeps the text's own height.
    var minHeight: CGFloat?
    var onEditingChanged: (Bool) -> Void = { _ in }

    @State private var isEditing = false
    @State private var text = ""
    @State private var textAtStart = ""
    @State private var errorMessage: String?
    @FocusState private var isFocused: Bool
    #if !os(macOS)
        @State private var selection: TextSelection?
        @State private var refocusesAfterReturn = false
    #endif

    private static let errorLineHeight: CGFloat = 16

    var body: some View {
        Group {
            if isEditing {
                editor
            } else {
                Button(action: beginEditing) {
                    Text(readout)
                        .font(font)
                        .foregroundStyle(foreground.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
                        .frame(width: width, alignment: alignment)
                        .frame(minHeight: minHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(readout)
                .accessibilityHint("Type an exact value")
            }
        }
        .frame(width: width, alignment: alignment)
    }

    private var textAlignment: TextAlignment { alignment == .leading ? .leading : .trailing }

    private var input: some View {
        #if os(macOS)
            TextField(title, text: $text)
        #else
            TextField(title, text: $text, selection: $selection)
        #endif
    }

    private var editor: some View {
        input
            .textFieldStyle(.plain)
            .font(font)
            .multilineTextAlignment(textAlignment)
            .frame(width: width, alignment: alignment)
            .focused($isFocused)
            .overlay {
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(
                        errorMessage == nil ? Color.accentColor : .red, lineWidth: 1.5
                    )
                    .padding(-2)
            }
            .overlay(alignment: alignment == .leading ? .bottomLeading : .bottomTrailing) {
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize()
                        .padding(.horizontal, 4)
                        .background(.background, in: RoundedRectangle(cornerRadius: 3))
                        .offset(y: Self.errorLineHeight)
                        .allowsHitTesting(false)
                }
            }
            // Reserve a line under the field so the message lays out in its own space instead of
            // drawing over (and being covered by) the slider below the row.
            .padding(.bottom, errorMessage == nil ? 0 : Self.errorLineHeight)
            .zIndex(1)
            .accessibilityLabel(title)
            .onSubmit(submit)
            #if os(macOS)
                .onExitCommand(perform: cancel)
            #else
                // The decimal pad has no minus key, and most develop controls are signed.
                .keyboardType(.numbersAndPunctuation)
                .toolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        Button("Cancel", action: cancel)
                        Spacer()
                        Button("Done", action: commit)
                    }
                }
            #endif
            .onChange(of: text) { errorMessage = nil }
            .onChange(of: isFocused) { _, focused in
                if !focused { focusLost() }
            }
            #if !os(macOS)
                // The field places its cursor after focus arrives, so select once it has.
                .task(id: isFocused) {
                    guard isFocused, text == textAtStart else { return }
                    try? await Task.sleep(for: .milliseconds(50))
                    selection = TextSelection(range: text.startIndex..<text.endIndex)
                }
            #endif
    }

    private func submit() {
        commit()
        #if !os(macOS)
            // Return resigns the field even when the entry is rejected.
            refocusesAfterReturn = errorMessage != nil
        #endif
    }

    private func focusLost() {
        #if !os(macOS)
            if refocusesAfterReturn {
                refocusesAfterReturn = false
                Task { @MainActor in isFocused = true }
                return
            }
        #endif
        cancel()
    }

    private func beginEditing() {
        text = entry.editingText(for: value)
        textAtStart = text
        errorMessage = nil
        #if !os(macOS)
            selection = nil
        #endif
        isEditing = true
        Task { @MainActor in
            isFocused = true
            await Task.yield()
            #if os(macOS)
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
            #endif
        }
    }

    private func cancel() {
        guard isEditing else { return }
        isEditing = false
        errorMessage = nil
    }

    private func commit() {
        switch entry.change(from: text, startingText: textAtStart, current: value) {
        case .failure(let failure):
            errorMessage = failure.message
            AccessibilityNotification.Announcement(failure.message).post()
        case .success(let newValue):
            if let newValue {
                onEditingChanged(true)
                value = newValue
                onEditingChanged(false)
            }
            AccessibilityNotification.Announcement(
                "\(title) \(entry.announcement(for: newValue ?? value))"
            ).post()
            isEditing = false
            errorMessage = nil
        }
    }
}
