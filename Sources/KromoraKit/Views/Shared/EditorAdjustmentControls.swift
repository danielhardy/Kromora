import SwiftUI

/// The selected value's dial over its scrolling siblings. The caller supplies the controls and the
/// row's actions, so this view never owns edit policy.
struct EditorAdjustmentControls<Leading: View, Trailing: View>: View {
    let controls: [AdjustmentValue]
    @Binding var selection: String
    var density: AdjustmentDial.Density = .touch
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    private var selected: AdjustmentValue? {
        controls.first(where: { $0.id == selection }) ?? controls.first
    }

    var body: some View {
        VStack(spacing: 4) {
            if let selected {
                AdjustmentDial(control: selected, density: density)
                    .disabled(!selected.isEnabled)
                    .padding(.horizontal, 14)
            }
            AdjustmentItemRow(
                controls: controls,
                // The first value stands in until one is chosen, and the row must mark it.
                selection: Binding(get: { selected?.id ?? "" }, set: { selection = $0 }),
                leading: { leading }, trailing: { trailing })
            .contentMargins(.horizontal, 10, for: .scrollContent)
        }
    }
}

/// An action in the item row, shaped like the values beside it.
struct EditorItemChip: View {
    let title: String
    let systemImage: String

    var body: some View {
        Label(title, systemImage: systemImage)
            .labelStyle(.titleAndIcon)
            .font(.subheadline)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Capsule())
    }
}

/// White balance presets and sampling. The photo surface that samples belongs to each platform.
struct EditorWhiteBalanceActions: View {
    let viewModel: AppViewModel

    private var isUnreadable: Bool {
        viewModel.sourceIsRAW && viewModel.capabilities.rawCapabilities == nil
    }

    var body: some View {
        Menu {
            ForEach(WhiteBalancePreset.allCases) { preset in
                Button(preset.rawValue) { viewModel.applyWhiteBalancePreset(preset) }
            }
        } label: {
            EditorItemChip(title: "Preset", systemImage: "thermometer.medium")
        }
        .buttonStyle(.plain)
        .disabled(isUnreadable)
        .accessibilityLabel("White balance preset")
        .accessibilityIdentifier("editor-white-balance-presets")
        Button {
            if viewModel.whiteBalance.isSampling {
                viewModel.cancelWhiteBalanceSampling()
            } else {
                viewModel.beginWhiteBalanceSampling()
            }
        } label: {
            EditorItemChip(
                title: viewModel.whiteBalance.isSampling ? "Cancel Sample" : "Sample",
                systemImage: viewModel.whiteBalance.isSampling ? "xmark" : "eyedropper")
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.whiteBalance.isSampling
            && (viewModel.sourceImage == nil || isUnreadable))
        .accessibilityLabel(viewModel.whiteBalance.isSampling
            ? "Cancel white balance sample" : "Sample Neutral")
        .accessibilityIdentifier("white-balance-sample")
    }
}

/// Resets every Light control and both curves as one undo step.
struct EditorResetLightAction: View {
    let viewModel: AppViewModel

    var body: some View {
        Button(action: viewModel.resetAllLight) {
            EditorItemChip(title: "Reset Light", systemImage: "arrow.counterclockwise")
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.hasLightAdjustments)
        .accessibilityIdentifier("editor-reset-light")
    }
}

/// Resets Vibrance and Saturation as one undo step.
struct EditorResetColorAction: View {
    let viewModel: AppViewModel

    var body: some View {
        Button(action: viewModel.resetAllColor) {
            EditorItemChip(title: "Reset Color", systemImage: "arrow.counterclockwise")
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.hasColorAdjustments)
        .accessibilityIdentifier("editor-reset-color")
    }
}

/// Runs Auto, or cancels the run in progress.
struct EditorAutoAction: View {
    let viewModel: AppViewModel

    var body: some View {
        let isRunning = viewModel.isAutoAdjustmentInProgress
        Button {
            if isRunning {
                viewModel.cancelAutoAdjustment()
            } else {
                viewModel.runAutoAdjustment()
            }
        } label: {
            EditorItemChip(
                title: isRunning ? "Cancel Auto" : "Auto",
                systemImage: isRunning ? "hourglass" : "wand.and.stars")
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.canRunAutoAdjustment && !isRunning)
        .accessibilityLabel(isRunning ? "Cancel Auto adjustment" : "Auto photo adjustment")
        .accessibilityHint(viewModel.autoLook.autoAdjustmentState.accessibilityHint(
            isAvailable: viewModel.canRunAutoAdjustment))
        .accessibilityIdentifier("mobile-auto-adjustment")
    }
}

/// Auto's progress while it runs, and how the last run ended.
struct EditorAutoStatus: View {
    let viewModel: AppViewModel
    /// For layouts where the Auto action itself is out of sight.
    var showsCancel = false

    private var outcome: (message: String, symbol: String)? {
        let state = viewModel.autoLook.autoAdjustmentState
        return switch state {
        case .failed: (state.message, "exclamationmark.triangle")
        case .completed: (state.message, "wand.and.stars")
        case .cancelled: (state.message, "xmark.circle")
        case .unavailable where !viewModel.canRunAutoAdjustment: (state.message, "info.circle")
        default: nil
        }
    }

    var body: some View {
        if viewModel.isAutoAdjustmentInProgress {
            HStack(spacing: 10) {
                ProgressView(value: viewModel.autoLook.autoAdjustmentProgress)
                    .accessibilityLabel("Auto adjustment progress")
                Text(viewModel.autoAdjustmentHelp)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if showsCancel {
                    Button("Cancel") { viewModel.cancelAutoAdjustment() }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Cancel Auto adjustment")
                }
            }
            .padding(.horizontal, 16)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("mobile-auto-progress")
        } else if let outcome {
            Label(outcome.message, systemImage: outcome.symbol)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("mobile-auto-feedback")
        }
    }
}
