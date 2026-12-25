import SwiftUI

/// The framing controls for the dedicated Crop workspace. Crop owns the inspector while it is
/// active, so none of the ordinary Edit tabs remain reachable behind the draft.
struct CropInspectorView: View {
    let aspectRatio: CropAspectRatio
    let orientation: CropAspectRatioOrientation
    let imageSize: CGSize
    let straightenAngle: Double
    let flipHorizontal: Bool
    let flipVertical: Bool
    let verticalPerspective: Double
    let horizontalPerspective: Double
    let onRotateCounterClockwise: () -> Void
    let onRotateClockwise: () -> Void
    let onBeginInteraction: () -> Void
    let onEndInteraction: () -> Void
    let onStraightenChange: (Double) -> Void
    let onFlipHorizontal: () -> Void
    let onFlipVertical: () -> Void
    let onVerticalPerspectiveChange: (Double) -> Void
    let onHorizontalPerspectiveChange: (Double) -> Void
    let onResetStraighten: () -> Void
    let onResetVerticalPerspective: () -> Void
    let onResetHorizontalPerspective: () -> Void
    let onAspectRatioChange: (CropAspectRatio, CropAspectRatioOrientation) -> Void
    let onReset: () -> Void
    /// Escape inside the inspector. Save and Cancel live in the window toolbar (`ContentView`),
    /// so the inspector carries only adjustments.
    let onCancel: () -> Void

    private var controlButtonSize: CGFloat {
        #if os(iOS)
            44
        #else
            32
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Crop")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Self.resetButton(action: onReset)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Divider()

            InspectorScrollingContent {
                VStack(alignment: .leading, spacing: 18) {
                    aspectSection
                    rotationAndFlipSection
                    straightenSection
                    perspectiveSection
                }
                .padding(16)
            }
        }
        // The enclosing SwiftUI inspector supplies the chrome material. A forced window fill here
        // would extend the crop pane into the toolbar's top edge.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Crop inspector")
        #if os(macOS)
            .onExitCommand(perform: onCancel)
        #endif
    }

    static func resetButton(action: @escaping () -> Void) -> ResetIconButton {
        ResetIconButton(
            "Reset",
            accessibilityLabel: "Reset crop",
            accessibilityHint: "Return the crop frame to the full image",
            appearance: .semanticLink,
            action: action
        )
    }

    private var aspectSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Aspect")
                .font(.headline)

            Menu {
                ForEach(aspectOptions, id: \.self) { ratio in
                    Button {
                        selectAspect(ratio)
                    } label: {
                        if ratio == aspectRatio {
                            Label(ratio.label, systemImage: "checkmark")
                        } else {
                            Text(ratio.label)
                        }
                    }
                }
            } label: {
                Label(displayedAspectLabel, systemImage: "aspectratio")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .menuStyle(.borderlessButton)
            .neutralMenu()
            .accessibilityLabel("Crop aspect ratio")
            .accessibilityValue(displayedAspectLabel)
            .accessibilityHint("Choose the crop frame ratio")

            if aspectRatio.supportsOrientationSelection {
                HStack(spacing: 8) {
                    orientationButton(
                        "Landscape",
                        systemImage: landscapeOrientationSystemImage,
                        isSelected: effectiveOrientation == .landscape,
                        action: { onAspectRatioChange(aspectRatio, .landscape) }
                    )
                    orientationButton(
                        "Portrait",
                        systemImage: portraitOrientationSystemImage,
                        rotation: portraitOrientationSymbolRotation,
                        isSelected: effectiveOrientation == .portrait,
                        action: { onAspectRatioChange(aspectRatio, .portrait) }
                    )
                }
                // Without `.contain`, these container modifiers propagate to the buttons and
                // replace their own "Landscape" / "Portrait" labels and selected values.
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Crop orientation")
                .accessibilityHint("Choose the orientation of the crop frame")
            }
        }
    }

    /// The current selection's label, tracking the effective orientation so the shown ratio
    /// (e.g. "5:4" vs "4:5") always matches the frame that results — otherwise the header
    /// would keep showing the raw preset name regardless of which orientation is active.
    private var displayedAspectLabel: String {
        aspectRatio.supportsOrientationSelection
            ? aspectRatio.shapeLabel(for: effectiveOrientation)
            : aspectRatio.label
    }

    private var aspectOptions: [CropAspectRatio] {
        [
            .original, .freeform, .square, .sixteenToNine, .fourToThree, .threeToTwo,
            .fiveToSeven, .fourToFive, .threeToFive, .custom,
        ]
    }

    private func selectAspect(_ ratio: CropAspectRatio) {
        let nextOrientation =
            ratio.supportsOrientationSelection
            ? effectiveOrientation
            : .automatic
        onAspectRatioChange(ratio, nextOrientation)
    }

    /// SF Symbols has `rectangle.portrait` but no `rectangle.landscape`; the landscape frame is
    /// plain `rectangle`. A name that does not exist draws nothing, which left the Landscape
    /// button blank. `CropInspectorTests` checks both resolve.
    static let landscapeOrientationSymbol = "rectangle"
    static let portraitOrientationSymbol = "rectangle.portrait"

    private var landscapeOrientationSystemImage: String { Self.landscapeOrientationSymbol }

    private var portraitOrientationSystemImage: String { Self.portraitOrientationSymbol }

    private var portraitOrientationSymbolRotation: Angle {
        .zero
    }

    /// Legacy documents can use automatic orientation. Resolve that state for the control from
    /// the same normalized geometry used by the crop overlay so the icon matches the frame.
    private var effectiveOrientation: CropAspectRatioOrientation {
        guard orientation == .automatic else { return orientation }
        guard imageSize.width > 0, imageSize.height > 0,
            let normalized = aspectRatio.normalizedRatio(for: imageSize),
            normalized.isFinite
        else { return .landscape }
        let pixelRatio = normalized * imageSize.width / imageSize.height
        return pixelRatio >= 1 ? .landscape : .portrait
    }

    private var rotationAndFlipSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Rotate and Flip")
                .font(.headline)

            HStack(spacing: 8) {
                transformButton(
                    "Rotate 90 degrees counterclockwise",
                    systemImage: "rotate.left",
                    help: "Rotate 90 degrees counterclockwise",
                    action: onRotateCounterClockwise
                )
                transformButton(
                    "Rotate 90 degrees clockwise",
                    systemImage: "rotate.right",
                    help: "Rotate 90 degrees clockwise",
                    action: onRotateClockwise
                )
                flipButton(
                    "Flip horizontal",
                    systemImage: flipHorizontalSystemImage,
                    help: "Flip horizontally",
                    isOn: flipHorizontal,
                    action: onFlipHorizontal
                )
                flipButton(
                    "Flip vertical",
                    systemImage: flipVerticalSystemImage,
                    rotation: .degrees(90),
                    help: "Flip vertically",
                    isOn: flipVertical,
                    action: onFlipVertical
                )
            }
        }
    }

    private var flipHorizontalSystemImage: String {
        "flip.horizontal"
    }

    private var flipVerticalSystemImage: String {
        "flip.horizontal"
    }

    private func orientationButton(
        _ title: String,
        systemImage: String,
        rotation: Angle = .zero,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .rotationEffect(rotation)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.bordered)
        .frame(width: controlButtonSize, height: controlButtonSize)
        .contentShape(Rectangle())
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .tint(isSelected ? KromoraTheme.primaryAccent : .secondary)
    }

    private var straightenSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ResettableAdjustmentLabel(title: "Straighten", reset: onResetStraighten)
                Spacer()
                SliderValueField(
                    title: "Straighten angle",
                    value: Binding(
                        get: { straightenAngle },
                        set: { value in onStraightenChange(value) }
                    ),
                    entry: SliderValueEntry(
                        range: -45...45, step: 0.1, fractionDigits: 1, unit: "°"
                    ),
                    readout: String(format: "%.1f°", straightenAngle),
                    font: .body.monospacedDigit(),
                    onEditingChanged: { editing in
                        if editing { onBeginInteraction() } else { onEndInteraction() }
                    }
                )
            }
            NeutralOriginSlider(
                value: Binding(
                    get: { straightenAngle },
                    set: { value in onStraightenChange(value) }
                ),
                in: -45...45,
                neutral: 0,
                step: 0.1,
                accessibilityTitle: "Straighten angle",
                accessibilityReadout: String(format: "%.1f degrees", straightenAngle),
                onEditingChanged: { editing in
                    if editing { onBeginInteraction() } else { onEndInteraction() }
                },
                onReset: onResetStraighten
            )
            .accessibilityLabel("Straighten angle")
            .accessibilityValue("\(straightenAngle, specifier: "%.1f") degrees")
            .accessibilityAction(named: Text("Reset to neutral"), onResetStraighten)
        }
    }

    private var perspectiveSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Perspective")
                .font(.headline)
            perspectiveSlider(
                title: "Vertical",
                value: Binding(
                    get: { verticalPerspective },
                    set: { value in onVerticalPerspectiveChange(value) }
                ),
                reset: onResetVerticalPerspective,
                onBeginInteraction: onBeginInteraction,
                onEndInteraction: onEndInteraction
            )
            perspectiveSlider(
                title: "Horizontal",
                value: Binding(
                    get: { horizontalPerspective },
                    set: { value in onHorizontalPerspectiveChange(value) }
                ),
                reset: onResetHorizontalPerspective,
                onBeginInteraction: onBeginInteraction,
                onEndInteraction: onEndInteraction
            )
        }
    }

    private func perspectiveSlider(
        title: String,
        value: Binding<Double>,
        reset: @escaping () -> Void,
        onBeginInteraction: @escaping () -> Void,
        onEndInteraction: @escaping () -> Void
    ) -> some View {
        let maxPerspective = CropAdjustments.maximumPerspective
        let perspectiveRange = -maxPerspective...maxPerspective
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                ResettableAdjustmentLabel(title: title, reset: reset)
                Spacer()
                SliderValueField(
                    title: "\(title) perspective",
                    value: value,
                    entry: SliderValueEntry(
                        range: perspectiveRange,
                        step: 0.01, displayScale: 100, unit: "%"
                    ),
                    readout: String(format: "%.0f%%", value.wrappedValue * 100),
                    font: .body.monospacedDigit(),
                    onEditingChanged: { editing in
                        if editing { onBeginInteraction() } else { onEndInteraction() }
                    }
                )
            }
            NeutralOriginSlider(
                value: value,
                in: -CropAdjustments.maximumPerspective...CropAdjustments.maximumPerspective,
                neutral: 0,
                step: 0.01,
                accessibilityTitle: "\(title) perspective",
                accessibilityReadout: String(
                    format: "%.0f percent", value.wrappedValue * 100
                ),
                onEditingChanged: { editing in
                    if editing { onBeginInteraction() } else { onEndInteraction() }
                },
                onReset: reset
            )
            .accessibilityLabel("\(title) perspective")
            .accessibilityValue("\(value.wrappedValue * 100, specifier: "%.0f") percent")
            .accessibilityAction(named: Text("Reset to neutral"), reset)
        }
    }

    private func flipButton(
        _ title: String,
        systemImage: String,
        rotation: Angle = .zero,
        help: String,
        isOn: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
                    .rotationEffect(rotation)
            }
        }
        .buttonStyle(.bordered)
        .labelStyle(.iconOnly)
        .frame(width: controlButtonSize, height: controlButtonSize)
        .contentShape(Rectangle())
        .help(help)
        .accessibilityLabel(title)
        .tint(isOn ? KromoraTheme.primaryAccent : nil)
        .accessibilityValue(isOn ? "On" : "Off")
    }

    private func transformButton(
        _ title: String,
        systemImage: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
        }
        // One-shot actions carry no state, so they stay neutral like an idle flip toggle; accent
        // colour is reserved for a flip that is on.
        .neutralActionButton()
        .frame(width: controlButtonSize, height: controlButtonSize)
        .contentShape(Rectangle())
        .help(help)
        .accessibilityLabel(title)
    }

}
