import SwiftUI

/// Every kind of mask, for a new mask or a part added to or subtracted from one.
struct MaskChooser: View {
    let viewModel: AppViewModel
    let state: MaskEditorState
    let target: MaskChooserTarget
    /// How many of the five "Find in the photo" kinds fit across.
    var columns = 5
    /// The title and close button, which an editor with no masks yet does without.
    var showsHeader = true

    static let sections: [(title: String, kinds: [MaskCreationKind])] = [
        ("Find in the photo", MaskCreationKind.smartKinds),
        ("Draw", MaskCreationKind.canvasKinds),
        ("Select by", MaskCreationKind.rangeKinds),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsHeader {
                HStack {
                    Text(title)
                        .font(.title3.weight(.bold))
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button {
                        state.presentation = nil
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: 44, height: 44)
                            .background(.primary.opacity(0.09), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close mask chooser")
                    .accessibilityIdentifier("mask-chooser-close")
                }
            }
            ForEach(Self.sections, id: \.title) { section in
                Text(section.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(), spacing: 6),
                        count: min(columns, section.kinds.count)),
                    spacing: 6
                ) {
                    ForEach(section.kinds, id: \.self, content: button)
                }
            }
            if let reason = MaskEditorState.unavailableReason(for: .depth) {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var title: String {
        guard case .part(let maskID, let mode) = target,
            let name = viewModel.maskInspectorLayer(id: maskID)?.name
        else { return "Add Mask" }
        return mode == .subtract ? "Subtract from \(name)" : "Add to \(name)"
    }

    private func button(_ kind: MaskCreationKind) -> some View {
        let reason = MaskEditorState.unavailableReason(for: kind)
        return Button {
            state.add(kind, to: target, in: viewModel)
        } label: {
            VStack(spacing: 6) {
                Image(systemName: kind.iconName)
                    .font(.title3)
                    .foregroundStyle(reason == nil ? KromoraTheme.primaryAccent : .secondary)
                Text(kind.chooserTitle)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(reason != nil)
        .opacity(reason == nil ? 1 : 0.45)
        .accessibilityLabel(kind.title)
        .accessibilityHint(reason ?? "")
        .accessibilityIdentifier("mask-kind-\(kind.rawValue)")
    }
}

extension MaskCreationKind {
    /// Under "Select by" the range kinds need no second word.
    var chooserTitle: String {
        switch self {
        case .luminance: "Luminance"
        case .color: "Color"
        case .depth: "Depth"
        default: title
        }
    }
}

/// A smart mask being found, which takes the editor's place until it is done or cancelled.
struct MaskFindingView: View {
    let viewModel: AppViewModel
    let state: MaskEditorState
    let request: MaskDiscoveryState.Request

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("Finding \(request.title.lowercased())…")
                    .font(.title3.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                ProgressView()
                    .controlSize(.small)
            }
            Text("This can take a few seconds.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button {
                state.cancelFinding(in: viewModel)
            } label: {
                Text("Cancel")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(.primary.opacity(0.09), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel mask analysis")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mask analysis in progress")
    }
}

/// The pending gradient prompt, and why an analysis, a mask or the preview has nothing to show.
struct MaskStatusMessages: View {
    let viewModel: AppViewModel
    let state: MaskEditorState

    private var interaction: MaskInteractionState { viewModel.maskInteractionState }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if interaction.linearCreationPending {
                HStack(spacing: 8) {
                    Image(systemName: "hand.draw")
                        .foregroundStyle(KromoraTheme.primaryAccent)
                    Text("Drag on the photo from where the effect starts to where it is full.")
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Cancel") { viewModel.cancelMaskGesture() }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Cancel linear gradient creation")
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Linear gradient creation pending")
            }
            if let notice = state.notice {
                note(notice, "xmark.circle")
                    .accessibilityIdentifier("mask-analysis-notice")
            }
            switch interaction.resolutionState {
            case .empty:
                note("Nothing was found, so no mask was added.", "circle.dashed")
                    .accessibilityLabel("Selected mask is empty")
            case .unavailable(let message), .failed(let message):
                banner(
                    "Mask analysis unavailable", message, retry: "Retry mask analysis",
                    action: viewModel.retryMaskAnalysis)
            case .idle, .loading, .ready:
                EmptyView()
            }
            if case .failed = viewModel.previewState {
                banner(
                    "Preview unavailable", viewModel.status.message, retry: "Retry preview",
                    action: viewModel.retryPreview)
            }
        }
        .tint(KromoraTheme.primaryAccent)
    }

    private func note(_ message: String, _ symbol: String) -> some View {
        Label(message, systemImage: symbol)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func banner(
        _ title: String, _ message: String, retry: String, action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: "exclamationmark.triangle")
                .font(.footnote.weight(.semibold))
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(retry, action: action)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
    }
}
