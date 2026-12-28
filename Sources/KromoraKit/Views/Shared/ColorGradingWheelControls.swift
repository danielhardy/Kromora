import SwiftUI

// The grading wheel, shared by the Mac inspector and the touch editor.

/// The rasterized hue field, with each pixel mapped through the persisted wheel convention.
struct ColorGradingWheelDisc: View {
    private static let rasterSide = 512
    private static let rasterImage = makeRasterImage()

    var body: some View {
        Canvas { context, size in
            let diameter = min(size.width, size.height)
            guard diameter > 0 else { return }

            let rect = CGRect(
                x: (size.width - diameter) / 2,
                y: (size.height - diameter) / 2,
                width: diameter,
                height: diameter
            )
            context.draw(Image(decorative: Self.rasterImage, scale: 1), in: rect)
        }
        .accessibilityHidden(true)
    }

    private static func makeRasterImage() -> CGImage {
        let side = rasterSide
        let center = Double(side) / 2
        let radius = center
        var pixels = [UInt8](repeating: 0, count: side * side * 4)

        for row in 0..<side {
            for column in 0..<side {
                let point = ColorGradingWheelPoint(
                    x: (Double(column) + 0.5 - center) / radius,
                    y: (center - Double(row) - 0.5) / radius
                )
                let wheel = ColorGradingWheelMapping.wheel(at: point)

                let distance = hypot(point.x, point.y)
                guard distance <= 1 else { continue }

                let hueColor = ColorGradingWheelPalette.rgb(forHueDegrees: wheel.hue)
                let neutral = 0.14 + 0.36 * distance
                let hueStrength = pow(distance, 0.35)
                let color = ColorGradingWheelRGB(
                    red: neutral + (hueColor.red - neutral) * hueStrength,
                    green: neutral + (hueColor.green - neutral) * hueStrength,
                    blue: neutral + (hueColor.blue - neutral) * hueStrength
                )
                let offset = (row * side + column) * 4
                pixels[offset] = UInt8((color.red * 255).rounded())
                pixels[offset + 1] = UInt8((color.green * 255).rounded())
                pixels[offset + 2] = UInt8((color.blue * 255).rounded())
                pixels[offset + 3] = 255
            }
        }

        // This is an authored UI palette, not a measurement of rendered photo pixels. Keep its
        // numeric sRGB colors and tag together when the photo working space changes.
        let colorSpace = WorkingSpace.sRGB.cgColorSpace
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData),
            let image = CGImage(
                width: side,
                height: side,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: side * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        else {
            preconditionFailure("Could not create the color-grading wheel palette image")
        }
        return image
    }
}

/// One wheel or arc drag: a single interaction, ended however the drag ends.
struct ColorGradingDrag: ViewModifier {
    let beginInteraction: () -> Void
    let endInteraction: () -> Void
    let cancellationRestore: () -> () -> Void
    /// Above zero, a tap starts no drag, so it cannot write a value.
    var minimumDistance: CGFloat = 0
    let update: (CGPoint) -> Void

    /// Non-nil while a drag is in progress.
    @State private var restore: (() -> Void)?
#if os(iOS)
    // Gesture state also resets when the system cancels a drag, which reports no end.
    @GestureState private var isDragActive = false
#endif

    func body(content: Content) -> some View {
        content
            .gesture(drag)
#if os(iOS)
            // A finished drag has already cleared its state in `onEnded`.
            .onChange(of: isDragActive) { _, active in
                if !active { cancel() }
            }
            // A photo change or a collapsed section removes the control mid-drag. Only end the
            // interaction: restoring here could write to the next photo.
            .onDisappear(perform: finish)
#endif
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: minimumDistance, coordinateSpace: .local)
#if os(iOS)
            .updating($isDragActive) { _, active, _ in active = true }
#endif
            .onChanged { gesture in
                if restore == nil {
                    restore = cancellationRestore()
                    beginInteraction()
                }
                update(gesture.location)
            }
            .onEnded { _ in finish() }
    }

#if os(iOS)
    private func cancel() {
        restore?()
        finish()
    }
#endif

    private func finish() {
        guard restore != nil else { return }
        restore = nil
        endInteraction()
    }
}

/// Shared bronze thumb — same accent family as `NeutralOriginSlider`'s knob.
struct ColorGradingControlThumb: View {
    var diameter: CGFloat = 10
    var fill = KromoraTheme.primaryAccent
    var ring = Color.black.opacity(0.35)

    var body: some View {
        Circle()
            .fill(fill)
            .frame(width: diameter, height: diameter)
            .overlay(
                Circle()
                    .stroke(
                        ring,
                        lineWidth: max(0.75, diameter * 0.045)
                    )
            )
            .shadow(color: .black.opacity(0.28), radius: 1)
            .allowsHitTesting(false)
    }
}

/// A compact hue/saturation wheel. The model owns the polar conversion so wheel and arc edits
/// always round-trip through the same stored values.
struct ColorGradingWheelControl: View {
    let title: String
    @Binding var wheel: ColorGradingWheel
    let reset: () -> Void
    let beginInteraction: () -> Void
    let endInteraction: () -> Void
    let cancellationRestore: () -> () -> Void
    var minimumDistance: CGFloat = 0
    /// A larger white-ringed thumb filled with the chosen color, for touch.
    var showsColorThumb = false
    var accessibilityHint =
        "Drag in the wheel to set hue and saturation. Use the left arc for saturation and the right arc for hue."

    var body: some View {
        GeometryReader { proxy in
            let diameter = min(proxy.size.width, proxy.size.height)
            let indicatorPoint = ColorGradingWheelMapping.point(for: wheel)
            let indicatorOffset = CGSize(
                width: indicatorPoint.x * diameter / 2,
                height: -indicatorPoint.y * diameter / 2
            )
            ZStack {
                ColorGradingWheelDisc()
                    .clipShape(Circle())
                Circle()
                    .stroke(.white.opacity(0.28), lineWidth: 0.75)
                Path { path in
                    path.move(to: CGPoint(x: diameter / 2 - 5, y: diameter / 2))
                    path.addLine(to: CGPoint(x: diameter / 2 + 5, y: diameter / 2))
                    path.move(to: CGPoint(x: diameter / 2, y: diameter / 2 - 5))
                    path.addLine(to: CGPoint(x: diameter / 2, y: diameter / 2 + 5))
                }
                .stroke(.white.opacity(0.35), lineWidth: 0.8)
                thumb
                    .offset(indicatorOffset)
            }
            .frame(width: diameter, height: diameter)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Circle())
            .modifier(
                ColorGradingDrag(
                    beginInteraction: beginInteraction,
                    endInteraction: endInteraction,
                    cancellationRestore: cancellationRestore,
                    minimumDistance: minimumDistance,
                    update: { location in
                        wheel = ColorGradingWheelMapping.wheel(
                            at: point(for: location, in: proxy.size)
                        )
                    }
                )
            )
            .accessibilityElement()
            .accessibilityLabel("\(title) color grading wheel")
            .accessibilityValue(ColorGradingWheelMapping.accessibilityValue(for: wheel))
            .accessibilityHint(accessibilityHint)
            .accessibilityAdjustableAction { direction in
                beginInteraction()
                let amount = direction == .increment
                    ? ColorGradingWheelMapping.accessibilityStep
                    : -ColorGradingWheelMapping.accessibilityStep
                wheel = ColorGradingWheelMapping.adjustingSaturation(wheel, by: amount)
                endInteraction()
            }
            .accessibilityAction(named: Text("Reset to neutral"), reset)
        }
    }

    private var thumb: ColorGradingControlThumb {
        guard showsColorThumb else { return ColorGradingControlThumb(diameter: 12) }
        let rgb = ColorGradingWheelPalette.rgb(forHueDegrees: wheel.hue)
        let amount = wheel.saturation / 100
        func mixed(_ component: Double) -> Double { 0.55 + (component - 0.55) * amount }
        return ColorGradingControlThumb(
            diameter: 22,
            fill: Color(red: mixed(rgb.red), green: mixed(rgb.green), blue: mixed(rgb.blue)),
            ring: .white)
    }

    private func point(for location: CGPoint, in size: CGSize) -> ColorGradingWheelPoint {
        let radius = max(min(size.width, size.height) / 2, 1)
        return ColorGradingWheelPoint(
            x: (location.x - size.width / 2) / radius,
            y: (size.height / 2 - location.y) / radius
        )
    }
}
