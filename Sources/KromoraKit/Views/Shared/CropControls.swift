import SwiftUI

/// The crop values that share the dial.
enum CropDialItem: String, CaseIterable, Sendable {
    case straighten = "Straighten"
    case vertical = "Vertical"
    case horizontal = "Horizontal"
}

extension AdjustmentValue {
    /// A value of the transient crop draft. Nothing reaches the document until Done, so a drag
    /// needs no undo step of its own.
    static func crop(_ item: CropDialItem, in model: AppViewModel) -> Self {
        let source = model.activeAssetID
        let isCurrent = { model.activeAssetID == source && model.canvasState.isCropToolActive }
        let state = model.canvasState
        let isStraighten = item == .straighten
        let limit = isStraighten ? 45 : CropAdjustments.maximumPerspective * 100
        let read: @MainActor () -> Double = {
            switch item {
            case .straighten: state.cropStraightenAngle
            case .vertical: state.cropVerticalPerspective * 100
            case .horizontal: state.cropHorizontalPerspective * 100
            }
        }
        let write: @MainActor (Double) -> Void = { value in
            guard isCurrent() else { return }
            let clamped = min(max(value, -limit), limit)
            switch item {
            case .straighten: model.setCropStraightenAngle(clamped)
            case .vertical: model.setCropVerticalPerspective(clamped / 100)
            case .horizontal: model.setCropHorizontalPerspective(clamped / 100)
            }
        }
        var control = Self(
            id: "crop.\(item.rawValue.lowercased())",
            sourceKey: source.map(String.init(describing:)) ?? "",
            title: item.rawValue, range: -limit...limit, neutral: 0,
            step: isStraighten ? 0.1 : 1,
            value: Binding(get: read, set: write),
            reset: { write(0) },
            beginInteraction: { guard isCurrent() else { return }; model.beginPreviewInteraction() },
            endInteraction: { guard isCurrent() else { return }; model.endPreviewInteraction() },
            captureRestore: {
                let start = read()
                let frame = state.cropDraft
                return {
                    write(start)
                    // Straightening reframes the crop, so the value alone does not put it back.
                    if isCurrent(), let frame { model.updateCropDraft(frame) }
                }
            })
        control.unit = isStraighten ? "°" : "%"
        // A tilted horizon is often under a degree, which the usual snap would swallow.
        if isStraighten { control.snapRadius = 0.003 }
        return control
    }
}

/// The non-drag way to move and resize the crop frame, for VoiceOver.
enum CropFrameAdjustment: CaseIterable, Sendable {
    case moveLeft, moveRight, moveUp, moveDown, enlarge, shrink

    static let moveStep: CGFloat = 0.05
    static let scaleStep: CGFloat = 1.1
    static let minimumSide: CGFloat = 0.04

    var title: String {
        switch self {
        case .moveLeft: "Move Left"
        case .moveRight: "Move Right"
        case .moveUp: "Move Up"
        case .moveDown: "Move Down"
        case .enlarge: "Enlarge"
        case .shrink: "Shrink"
        }
    }

    /// `rect` is normalized with its origin at the bottom left. Resizing keeps the center and the
    /// shape, so a locked ratio stays locked, and the result stays inside the photo.
    func applied(to rect: CGRect) -> CGRect {
        var next = rect
        switch self {
        case .moveLeft: next.origin.x -= Self.moveStep
        case .moveRight: next.origin.x += Self.moveStep
        case .moveUp: next.origin.y += Self.moveStep
        case .moveDown: next.origin.y -= Self.moveStep
        case .enlarge, .shrink:
            let shortest = min(rect.width, rect.height)
            let longest = max(rect.width, rect.height)
            guard shortest > 0 else { return rect }
            let factor = self == .enlarge
                ? min(Self.scaleStep, 1 / longest)
                : max(1 / Self.scaleStep, min(1, Self.minimumSide / shortest))
            let size = CGSize(width: rect.width * factor, height: rect.height * factor)
            next = CGRect(
                x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                width: size.width, height: size.height)
        }
        next.origin.x = min(max(next.origin.x, 0), 1 - next.width)
        next.origin.y = min(max(next.origin.y, 0), 1 - next.height)
        return next
    }

    static func describe(_ rect: CGRect) -> String {
        func percent(_ value: CGFloat) -> String { "\(Int((value * 100).rounded())) percent" }
        return "Width \(percent(rect.width)), height \(percent(rect.height)), "
            + "from left \(percent(rect.minX)), from top \(percent(1 - rect.maxY))"
    }
}

/// Makes the crop overlay one VoiceOver element that moves and resizes the frame.
struct CropFrameAccessibility: ViewModifier {
    let viewModel: AppViewModel

    private var frame: CGRect { viewModel.canvasState.cropDraft ?? CropAdjustments.unitRect }

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Crop frame")
            .accessibilityValue(CropFrameAdjustment.describe(frame))
            .accessibilityHint("Swipe up or down to resize. Use the actions to move the frame.")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: apply(.enlarge)
                case .decrement: apply(.shrink)
                @unknown default: break
                }
            }
            .accessibilityActions {
                ForEach(CropFrameAdjustment.allCases, id: \.self) { adjustment in
                    Button(adjustment.title) { apply(adjustment) }
                }
            }
    }

    private func apply(_ adjustment: CropFrameAdjustment) {
        viewModel.updateCropDraft(adjustment.applied(to: frame))
    }
}

/// Cancel, Reset and Done. Callers keep it outside anything that scrolls.
struct CropActionBar: View {
    let viewModel: AppViewModel

    var body: some View {
        HStack {
            button("Cancel", action: viewModel.cancelCrop)
                .keyboardShortcut(.cancelAction)
                .accessibilityHint("Discard crop changes")
                .accessibilityIdentifier("crop-cancel")
            Spacer(minLength: 4)
            button("Reset", action: viewModel.resetCrop)
                .foregroundStyle(.secondary)
                .accessibilityHint("Return the crop frame to the full image")
                .accessibilityIdentifier("crop-reset")
            Spacer(minLength: 4)
            Button(action: viewModel.commitCrop) {
                Text("Done")
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(Color.black.opacity(0.9))
                    .padding(.horizontal, 18)
                    .frame(minWidth: 72, minHeight: 44)
                    .background(KromoraTheme.primaryAccent, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Apply crop changes as one undoable edit")
            .accessibilityIdentifier("crop-done")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .padding(.horizontal, 8)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The dial, the ratios, then what else the dial can show and the quarter turns and flips.
struct CropControls: View {
    let viewModel: AppViewModel
    /// Wraps the ratios in a narrow panel instead of scrolling them.
    var wraps = false
    @State private var dialItem = CropDialItem.straighten

    /// The order the redesign lists them in.
    static let ratios: [CropAspectRatio] = [
        .original, .freeform, .square, .fourToFive, .fiveToSeven, .threeToFive, .sixteenToNine,
        .fourToThree, .threeToTwo, .custom,
    ]

    private var state: CanvasInteractionState { viewModel.canvasState }

    private var orientation: CropAspectRatioOrientation {
        state.cropOrientation.resolved(for: state.cropAspectRatio, imageSize: viewModel.cropSourceSize)
    }

    var body: some View {
        VStack(spacing: 8) {
            AdjustmentDial(control: .crop(dialItem, in: viewModel))
                .padding(.horizontal, wraps ? 0 : 14)
            ratioRow
            dialItemRow
            transformRow
        }
    }

    @ViewBuilder
    private var ratioRow: some View {
        if wraps {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 4)], spacing: 4) {
                ratioChips
            }
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: 4) { ratioChips }
            }
            .contentMargins(.horizontal, 10, for: .scrollContent)
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.center, for: .alignment)
            .frame(minHeight: 44)
        }
    }

    private var ratioChips: some View {
        ForEach(Self.ratios, id: \.self) { ratio in
            let isSelected = state.cropAspectRatio == ratio
            // Named for the frame it will make, so portrait 4:5 and landscape 5:4 differ.
            let title = ratio.supportsOrientationSelection
                ? ratio.shapeLabel(for: orientation) : ratio.label
            chip(title, isSelected: isSelected) {
                viewModel.selectCropAspectRatio(
                    ratio,
                    orientation: ratio.supportsOrientationSelection ? orientation : .automatic)
            }
            .accessibilityLabel("\(title) crop ratio")
            .accessibilityIdentifier("crop-ratio-\(ratio.rawValue.lowercased())")
        }
    }

    // A row wider than a narrow column would widen everything above it too, so these wrap.
    private var dialItemRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) { dialItemChips() }
            HStack(spacing: 0) { dialItemChips(padding: 6) }
            VStack(spacing: 4) { dialItemChips() }
        }
    }

    private func dialItemChips(padding: CGFloat = 12) -> some View {
        ForEach(CropDialItem.allCases, id: \.self) { item in
            let control = AdjustmentValue.crop(item, in: viewModel)
            chip(
                item.rawValue, isSelected: dialItem == item, isChanged: control.isChanged,
                padding: padding
            ) {
                dialItem = item
            }
            .accessibilityLabel(
                item == .straighten ? "Straighten" : "\(item.rawValue) perspective")
            .accessibilityValue(control.isChanged ? control.readout : "")
            .accessibilityIdentifier("crop-item-\(item.rawValue.lowercased())")
        }
    }

    private var transformRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                turnButtons
                orientationButtons
            }
            VStack(spacing: 4) {
                HStack(spacing: 4) { turnButtons }
                HStack(spacing: 4) { orientationButtons }
            }
        }
    }

    @ViewBuilder
    private var turnButtons: some View {
        iconButton("Rotate 90 degrees counterclockwise", systemImage: "rotate.left") {
            viewModel.rotateCounterClockwise()
        }
        iconButton("Rotate 90 degrees clockwise", systemImage: "rotate.right") {
            viewModel.rotateClockwise()
        }
        iconButton(
            "Flip horizontal", systemImage: "flip.horizontal", isOn: state.cropFlipHorizontal
        ) { viewModel.toggleCropFlip(horizontal: true) }
        .accessibilityValue(state.cropFlipHorizontal ? "On" : "Off")
        iconButton(
            "Flip vertical", systemImage: "flip.horizontal", rotation: .degrees(90),
            isOn: state.cropFlipVertical
        ) { viewModel.toggleCropFlip(horizontal: false) }
        .accessibilityValue(state.cropFlipVertical ? "On" : "Off")
    }

    @ViewBuilder
    private var orientationButtons: some View {
        if state.cropAspectRatio.supportsOrientationSelection {
            orientationButton(
                .landscape, "Landscape",
                systemImage: CropInspectorView.landscapeOrientationSymbol)
            orientationButton(
                .portrait, "Portrait",
                systemImage: CropInspectorView.portraitOrientationSymbol)
        }
    }

    private func orientationButton(
        _ value: CropAspectRatioOrientation, _ title: String, systemImage: String
    ) -> some View {
        let isSelected = orientation == value
        return iconButton(title, systemImage: systemImage, isOn: isSelected) {
            viewModel.selectCropAspectRatio(state.cropAspectRatio, orientation: value)
        }
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func chip(
        _ title: String, isSelected: Bool, isChanged: Bool = false, padding: CGFloat = 12,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(
                    isSelected
                        ? Color.primary : isChanged ? KromoraTheme.primaryAccent : .secondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, padding)
                .frame(minWidth: 44, minHeight: 44)
                .background(isSelected ? Color.secondary.opacity(0.22) : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func iconButton(
        _ title: String, systemImage: String, rotation: Angle = .zero, isOn: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 19))
                .rotationEffect(rotation)
                .foregroundStyle(isOn ? KromoraTheme.primaryAccent : .primary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}
