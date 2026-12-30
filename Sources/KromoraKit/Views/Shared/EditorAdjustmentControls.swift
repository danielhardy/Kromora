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

/// Auto's progress while it runs, and how the last run ended. It floats over the photo, so showing
/// or clearing it never moves a control.
struct EditorAutoStatus: View {
    let viewModel: AppViewModel

    private var announcement: String? {
        viewModel.isAutoAdjustmentInProgress
            ? viewModel.autoLook.autoAdjustmentState.message : viewModel.autoNotice?.message
    }

    var body: some View {
        // The stack stays when empty, so it can announce whatever arrives next.
        VStack(spacing: 0) {
            if viewModel.isAutoAdjustmentInProgress {
                progress
            } else if let notice = viewModel.autoNotice {
                noticeButton(notice)
            }
        }
        .onChange(of: announcement) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }

    private var progress: some View {
        HStack(spacing: 12) {
            ProgressView(value: viewModel.autoLook.autoAdjustmentProgress)
                .tint(KromoraTheme.primaryAccent)
                .frame(width: 140)
                .accessibilityLabel("Auto adjustment progress")
            Button("Cancel") { viewModel.cancelAutoAdjustment() }
                .font(.subheadline)
                .tint(KromoraTheme.primaryAccent)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel("Cancel Auto adjustment")
        }
        .padding(.horizontal, 16)
        .background(.regularMaterial, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mobile-auto-progress")
    }

    private func noticeButton(_ notice: AutoNotice) -> some View {
        Button {
            viewModel.autoLook.dismissAutoOutcome()
        } label: {
            Label(notice.message, systemImage: notice.symbol)
                .font(.subheadline)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
                .contentShape(RoundedRectangle(cornerRadius: 22))
        }
        .buttonStyle(.plain)
        .accessibilityHint("Dismisses this message")
        .accessibilityIdentifier("mobile-auto-feedback")
        .task(id: notice) {
            guard notice.isTransient else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { viewModel.autoLook.dismissAutoOutcome() }
        }
    }
}
