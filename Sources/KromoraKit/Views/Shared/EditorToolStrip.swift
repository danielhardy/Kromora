import SwiftUI

/// The editor's tools. Crop is a workspace over the current tool, so it is never the selected one.
enum EditorTool: String, CaseIterable, Identifiable {
    case light = "Light"
    case color = "Color"
    case effects = "Effects"
    case looks = "Looks"
    case masks = "Masks"
    case crop = "Crop"
    case retouch = "Retouch"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .light: "sun.max"
        case .color: "drop"
        case .effects: "sparkle"
        case .looks: "camera.filters"
        case .masks: "square.circle"
        case .crop: "crop"
        case .retouch: "eraser"
        }
    }
}

/// The tools as a row under the controls or a column at the window's edge. A row shows every
/// tool where it can, closing up at iPhone width; both scroll where the window cannot hold them.
struct EditorToolStrip: View {
    let axis: Axis
    let selection: EditorTool
    /// The column's fixed width. A row's tools size to their titles.
    var columnWidth: CGFloat = 72
    let onChoose: (EditorTool) -> Void

    /// A row tool's least width with room to spare, and closed up so that all fit a phone.
    private static let roomyToolWidth: CGFloat = 60
    private static let closeToolWidth: CGFloat = 46

    var body: some View {
        if axis == .horizontal {
            ViewThatFits(in: .horizontal) {
                // Centered, as in a tall iPad window.
                row(minToolWidth: Self.roomyToolWidth)
                // Spread across the width, so every title shows without scrolling.
                row(minToolWidth: Self.closeToolWidth, maxToolWidth: .infinity)
                // Larger text.
                ScrollView(.horizontal) {
                    row(minToolWidth: Self.roomyToolWidth)
                }
                .scrollIndicators(.hidden)
            }
        } else {
            ScrollView {
                VStack(spacing: 2) { tools(minWidth: columnWidth) }
            }
            .frame(width: columnWidth)
        }
    }

    private func row(minToolWidth: CGFloat, maxToolWidth: CGFloat? = nil) -> some View {
        HStack(spacing: 2) { tools(minWidth: minToolWidth, maxWidth: maxToolWidth) }
            .padding(.horizontal, 4)
    }

    private func tools(minWidth: CGFloat, maxWidth: CGFloat? = nil) -> some View {
        ForEach(EditorTool.allCases) { tool in
            let isSelected = tool == selection
            Button {
                onChoose(tool)
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: tool.symbol)
                        .font(.system(size: 18))
                        .frame(height: 22)
                    title(tool, isSelected: isSelected)
                }
                .foregroundStyle(isSelected ? KromoraTheme.primaryAccent : .secondary)
                .frame(minWidth: minWidth, maxWidth: maxWidth, minHeight: 52)
                .contentShape(Rectangle())
                .pointerHighlight()
            }
            .buttonStyle(.plain)
            .accessibilityShowsLargeContentViewer()
            .accessibilityLabel(tool.rawValue)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("mobile-tool-\(tool.rawValue.lowercased())")
        }
    }

    @ViewBuilder
    private func title(_ tool: EditorTool, isSelected: Bool) -> some View {
        let text = Text(tool.rawValue)
            .font(.caption.weight(isSelected ? .semibold : .regular))
            .lineLimit(1)
        // A row grows sideways with larger text; a column shrinks it to stay one word.
        if axis == .horizontal {
            text.fixedSize()
        } else {
            text.minimumScaleFactor(0.6).frame(width: columnWidth)
        }
    }
}
