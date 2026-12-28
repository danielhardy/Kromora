import CoreImage
import SwiftUI

/// The photographer-facing controls in the global Color stage.
enum ColorGlobalControl: String, CaseIterable, Hashable, Sendable {
    case vibrance
    case saturation

    var title: String {
        switch self {
        case .vibrance: return "Vibrance"
        case .saturation: return "Saturation"
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .vibrance: return ColorAdjustments.vibranceRange
        case .saturation: return ColorAdjustments.saturationRange
        }
    }

    /// The value at which this control does nothing — the slider's fill baseline, and what
    /// `resetColor(_:)` writes.
    var neutral: Double { 0 }

    var trackStyle: SliderTrackStyle {
        switch self {
        case .vibrance: return .vibrance
        case .saturation: return .saturation
        }
    }
}

enum ColorMixerControl: String, CaseIterable, Hashable, Sendable {
    case hue
    case saturation
    case luminance

    var title: String {
        switch self {
        case .hue: return "Hue"
        case .saturation: return "Saturation"
        case .luminance: return "Luminance"
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .hue: return ColorMixerChannel.hueRange
        case .saturation: return ColorMixerChannel.saturationRange
        case .luminance: return ColorMixerChannel.luminanceRange
        }
    }

    /// Every mixer row is signed about an untouched channel.
    var neutral: Double { 0 }

    /// Default semantic tracks when no channel context is available (tests / shared rows).
    /// The mixer panel uses ``trackStyle(for:)`` so Hue/Saturation match the selected neighborhood.
    var trackStyle: SliderTrackStyle {
        switch self {
        case .hue: return .hue
        case .saturation: return .saturation
        case .luminance: return .neutral
        }
    }

    /// Channel-aware tracks: local ±``ColorMixerChannel.hueEndpointDegrees`` hue ramp, and
    /// gray → fully saturated chip colour for saturation.
    func trackStyle(for channel: ColorMixerChannelName) -> SliderTrackStyle {
        switch self {
        case .hue:
            return .localizedHue(
                center: channel.hueCenter,
                halfSpan: ColorMixerChannel.hueEndpointDegrees / 360.0
            )
        case .saturation:
            return .channelSaturation(hue: channel.hueCenter)
        case .luminance:
            return .neutral
        }
    }
}

enum ColorMixerChannelName: String, CaseIterable, Hashable, Sendable {
    case red, orange, yellow, green, cyan, blue, purple, magenta

    var title: String { rawValue.capitalized }

    /// Fractional hue centers matching `bandWeights` in the HSL mixer kernel
    /// (R/O/Y/G/C/B/P/M at 0°, 30°, 60°, 120°, 180°, 225°, 270°, 315°).
    var hueCenter: Double {
        switch self {
        case .red: return 0
        case .orange: return 1.0 / 12.0
        case .yellow: return 1.0 / 6.0
        case .green: return 1.0 / 3.0
        case .cyan: return 0.5
        case .blue: return 5.0 / 8.0
        case .purple: return 0.75
        case .magenta: return 7.0 / 8.0
        }
    }

    /// The channel whose hue center is closest to an encoded RGB color; `nil` for near-gray.
    static func nearest(red: Double, green: Double, blue: Double) -> Self? {
        let high = max(red, green, blue)
        let spread = high - min(red, green, blue)
        guard high > 0.04, spread / high >= 0.08 else { return nil }
        let sector: Double
        if high == red {
            sector = (green - blue) / spread
        } else if high == green {
            sector = (blue - red) / spread + 2
        } else {
            sector = (red - green) / spread + 4
        }
        let hue = (sector / 6).truncatingRemainder(dividingBy: 1)
        func distance(_ channel: Self) -> Double {
            let apart = abs(channel.hueCenter - (hue < 0 ? hue + 1 : hue))
            return min(apart, 1 - apart)
        }
        return allCases.min { distance($0) < distance($1) }
    }

    /// Saturated chip fill for the mixer channel strip.
    var swatchColor: Color {
        Color(hue: hueCenter, saturation: 0.88, brightness: 0.92)
    }
}

enum ColorGradingZone: String, CaseIterable, Hashable, Sendable {
    case shadows, midtones, highlights

    static let displayOrder: [Self] = [.highlights, .midtones, .shadows]

    var title: String { rawValue.capitalized }
}

enum ColorGradingControl: String, CaseIterable, Hashable, Sendable {
    case hue
    case saturation

    var title: String {
        switch self {
        case .hue: return "Hue"
        case .saturation: return "Saturation"
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .hue: return ColorGradingWheel.hueRange
        case .saturation: return ColorGradingWheel.saturationRange
        }
    }

    /// Both wheel rows are unipolar: hue is an absolute 0…360 bearing and saturation an amount, so
    /// the baseline is the bottom of the track and the fill runs from the left as usual.
    var neutral: Double { range.lowerBound }

    var trackStyle: SliderTrackStyle {
        switch self {
        case .hue: return .hue
        case .saturation: return .saturation
        }
    }
}

enum ColorGradingGlobalControl: String, CaseIterable, Hashable, Sendable {
    case blending
    case balance

    var title: String { rawValue.capitalized }

    var range: ClosedRange<Double> {
        switch self {
        case .blending: return ColorGradingAdjustments.blendingRange
        case .balance: return ColorGradingAdjustments.balanceRange
        }
    }

    /// **Blending's default is 50, not 0** — `ColorGradingAdjustments`' own initializer says so, and
    /// its clamp falls back to it. Its track is centred even though its range is unsigned; taking
    /// the lower bound here would draw an untouched Blending row as fully un-filled while the
    /// grading it describes is already half-applied.
    var neutral: Double {
        switch self {
        case .blending: return 50
        case .balance: return 0
        }
    }
}

extension AppViewModel {
    // MARK: - White balance

    func applyWhiteBalancePreset(_ preset: WhiteBalancePreset) {
        guard !sourceIsRAW || capabilities.rawCapabilities != nil else { return }
        cancelWhiteBalanceSampling()
        switch preset {
        case .asShot:
            resetWhiteBalance()
        case .custom:
            break
        case .auto:
            guard let image = previewSurface.image else { return }
            let extent = image.extent
            guard let values = whiteBalanceSampleValues(
                from: extent, image: image, loupeSide: 0
            ) else { return }
            commitWhiteBalanceSample(values.sample)
        case .daylight, .cloudy, .shade, .tungsten, .fluorescent, .flash:
            guard let target = preset.temperature else { return }
            // The standard-image node stores filter-native Kelvin, whose axis is reflected
            // around D65. RAW's decoder setting is already in photographic Kelvin.
            let temperature = sourceIsRAW ? target : 13000 - target
            setWhiteBalance(temperature: temperature, tint: 0)
        }
    }

    func beginWhiteBalanceSampling() {
        guard sourceImage != nil, (!sourceIsRAW || capabilities.rawCapabilities != nil) else { return }
        whiteBalance.begin()
    }

    func cancelWhiteBalanceSampling() {
        whiteBalance.end()
    }

    /// The sampler's fixed 11 × 11 display-pixel square is averaged on the currently rendered
    /// preview. That makes the visible loupe and the committed correction refer to the same edit.
    func updateWhiteBalanceSample(at point: CGPoint, viewportSize: CGSize, commit: Bool) {
        guard whiteBalance.isSampling else { return }
        guard let area = previewSampleArea(at: point, viewportSize: viewportSize) else {
            whiteBalance.clearSample()
            return
        }
        guard let values = whiteBalanceSampleValues(
            from: area.rect, image: area.image, loupeSide: area.side * 3
        ) else { return }
        whiteBalance.sample = values.sample
        whiteBalance.samplerPoint = point
        whiteBalance.loupeImage = values.loupe
        if commit { commitWhiteBalanceSampling() }
    }

    /// The mixer channel nearest the color under a canvas point. `nil` outside the photo, or where
    /// it is too close to gray to have a color.
    func mixerChannel(at point: CGPoint, viewportSize: CGSize) -> ColorMixerChannelName? {
        guard let area = previewSampleArea(at: point, viewportSize: viewportSize),
              let sample = whiteBalanceSampleValues(
                  from: area.rect, image: area.image, loupeSide: 0)?.sample
        else { return nil }
        return ColorMixerChannelName.nearest(
            red: sample.red, green: sample.green, blue: sample.blue)
    }

    /// The preview pixels under an 11 × 11 display-pixel square centered on a canvas point.
    private func previewSampleArea(
        at point: CGPoint, viewportSize: CGSize
    ) -> (rect: CGRect, image: CIImage, side: CGFloat)? {
        guard let image = previewSurface.image,
              let virtualExtent = previewSurface.presentationImageExtent,
              viewportSize.width > 0, viewportSize.height > 0
        else { return nil }
        let layoutExtent = previewSurface.layoutImageExtent ?? virtualExtent
        guard let samplePoint = WhiteBalanceSampleMapping.normalizedPoint(
            at: point,
            virtualExtent: virtualExtent,
            layoutExtent: layoutExtent,
            viewportSize: viewportSize,
            navigation: canvasNavigation
        ) else { return nil }
        let center = CGPoint(
            x: image.extent.minX + samplePoint.x * image.extent.width,
            y: image.extent.maxY - samplePoint.y * image.extent.height
        )
        let displayTransform = canvasNavigation.transform(
            imageExtent: virtualExtent, viewportSize: viewportSize)
        let displayPixels = 11.0
        let sampleSide = max(1, displayPixels * image.extent.width
            / (layoutExtent.width * displayTransform.scale))
        let sampleRect = CGRect(
            x: center.x - sampleSide / 2, y: center.y - sampleSide / 2,
            width: sampleSide, height: sampleSide
        ).intersection(image.extent)
        return (sampleRect, image, sampleSide)
    }

    /// Applies the sample the loupe is showing as one edit. Without a sample nothing changes.
    func commitWhiteBalanceSampling() {
        guard whiteBalance.isSampling, let sample = whiteBalance.sample else { return }
        commitWhiteBalanceSample(sample)
        cancelWhiteBalanceSampling()
    }

    private func setWhiteBalance(temperature: Double, tint: Double) {
        endUndoGrouping()
        if sourceIsRAW {
            updateDocument { document in
                document.rawDevelop.neutralTemperature = temperature.clamped(
                    to: DevelopControl.whiteBalance.range,
                    default: developNeutral(for: .whiteBalance))
                document.rawDevelop.neutralTint = tint.clamped(
                    to: DevelopControl.tintRange, default: developTintNeutral)
                document.adjustments.removeAll { $0.slot == .temperatureTint }
            }
        } else {
            updateDocument { document in
                document.adjustments = AdjustmentControl.temperature.setting(
                    temperature.clamped(to: AdjustmentControl.temperature.range, default: 6500),
                    in: document.adjustments)
                document.adjustments = AdjustmentControl.tint.setting(
                    tint.clamped(to: AdjustmentControl.tint.range, default: 0),
                    in: document.adjustments)
            }
        }
    }

    private func commitWhiteBalanceSample(_ sample: WhiteBalanceSample) {
        let estimate = WhiteBalanceEstimator.correction(
            red: sample.red, green: sample.green, blue: sample.blue)
        let temperature = sourceIsRAW ? estimate.temperature : 13000 - estimate.temperature
        setWhiteBalance(temperature: temperature, tint: estimate.tint)
    }

    private func whiteBalanceSampleValues(
        from rect: CGRect, image: CIImage, loupeSide: CGFloat
    ) -> (sample: WhiteBalanceSample, loupe: CGImage?)? {
        let crop = rect.intersection(image.extent)
        guard !crop.isNull, crop.width >= 1, crop.height >= 1 else { return nil }
        let context = RenderEngine.presentationContext
        guard let sampleImage = context.createCGImage(
            image.cropped(to: crop), from: crop,
            format: .RGBA8, colorSpace: WorkingSpace.current.cgColorSpace
        ) else {
            return nil
        }
        let width = sampleImage.width
        let height = sampleImage.height
        guard width > 0, height > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        // The estimator is calibrated on encoded sRGB, regardless of the canvas working space.
        let colorSpace = PhotoAnalysis.referenceSpace.cgColorSpace
        let rendered = bytes.withUnsafeMutableBytes { storage -> Bool in
            guard let bitmap = CGContext(
                data: storage.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            bitmap.draw(sampleImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }
        var red = 0.0, green = 0.0, blue = 0.0, count = 0.0
        for offset in stride(from: 0, to: bytes.count, by: 4) where bytes[offset + 3] > 0 {
            red += Double(bytes[offset]) / 255
            green += Double(bytes[offset + 1]) / 255
            blue += Double(bytes[offset + 2]) / 255
            count += 1
        }
        guard count > 0 else { return nil }
        let loupe: CGImage?
        if loupeSide > 1 {
            let loupeRect = CGRect(
                x: crop.midX - loupeSide / 2, y: crop.midY - loupeSide / 2,
                width: loupeSide, height: loupeSide
            ).intersection(image.extent)
            loupe = context.createCGImage(image.cropped(to: loupeRect), from: loupeRect)
        } else {
            loupe = nil
        }
        return (
            WhiteBalanceSample(red: red / count, green: green / count, blue: blue / count), loupe)
    }

    /// Whether the Color inspector's white-balance rows have a non-neutral value.
    ///
    /// A RAW stores an override in `rawDevelop`; standard images store the post-render fallback in
    /// the legacy temperature/tint node. Include both forms so an older per-photo session can be
    /// reset even when it was created before RAW-aware white balance was introduced.
    var hasWhiteBalanceAdjustments: Bool {
        document.rawDevelop.neutralTemperature != nil || document.rawDevelop.neutralTint != nil ||
            AdjustmentControl.temperature.value(in: document.adjustments) != AdjustmentControl.temperature.neutral ||
            AdjustmentControl.tint.value(in: document.adjustments) != AdjustmentControl.tint.neutral
    }

    func whiteBalanceBinding(for control: AdjustmentControl) -> Binding<Double> {
        precondition(control == .temperature || control == .tint)
        if sourceIsRAW {
            return control == .temperature
                ? developBinding(for: .whiteBalance)
                : developTintBinding()
        }
        return adjustmentBinding(for: control)
    }

    /// Reset one white-balance row. RAW decoders expose the pair as one neutral/default operation;
    /// standard images can reset the temperature and tint nodes independently.
    func resetWhiteBalance(_ control: AdjustmentControl) {
        precondition(control == .temperature || control == .tint)
        if sourceIsRAW {
            resetWhiteBalance()
        } else {
            endUndoGrouping()
            resetAdjustment(control)
        }
    }

    // MARK: - Global Color

    func colorValue(for control: ColorGlobalControl) -> Double {
        switch control {
        case .vibrance: return document.color.vibrance
        case .saturation: return document.color.saturation
        }
    }

    func colorBinding(for control: ColorGlobalControl) -> Binding<Double> {
        Binding(
            get: { self.colorValue(for: control) },
            set: { value in
                self.updateDocument(debounced: true) { document in
                    switch control {
                    case .vibrance: document.color.vibrance = value
                    case .saturation: document.color.saturation = value
                    }
                }
            }
        )
    }

    func resetColor(_ control: ColorGlobalControl) {
        endUndoGrouping()
        updateDocument { document in
            switch control {
            case .vibrance: document.color.vibrance = 0
            case .saturation: document.color.saturation = 0
            }
        }
    }

    func resetAllColor() {
        endUndoGrouping()
        updateDocument { document in
            document.color.vibrance = 0
            document.color.saturation = 0
        }
    }

    var hasColorAdjustments: Bool {
        document.color.vibrance != 0 || document.color.saturation != 0
    }

    // MARK: - Color Mixer

    func mixerChannelValue(_ channel: ColorMixerChannelName) -> ColorMixerChannel {
        switch channel {
        case .red: return document.color.mixer.red
        case .orange: return document.color.mixer.orange
        case .yellow: return document.color.mixer.yellow
        case .green: return document.color.mixer.green
        case .cyan: return document.color.mixer.cyan
        case .blue: return document.color.mixer.blue
        case .purple: return document.color.mixer.purple
        case .magenta: return document.color.mixer.magenta
        }
    }

    func mixerValue(for channel: ColorMixerChannelName, control: ColorMixerControl) -> Double {
        let value = mixerChannelValue(channel)
        switch control {
        case .hue: return value.hue
        case .saturation: return value.saturation
        case .luminance: return value.luminance
        }
    }

    func mixerBinding(
        for channel: ColorMixerChannelName, control: ColorMixerControl
    ) -> Binding<Double> {
        Binding(
            get: { self.mixerValue(for: channel, control: control) },
            set: { value in
                self.updateDocument(debounced: true) { document in
                    var channelValue = self.mixerChannelValue(channel)
                    switch control {
                    case .hue: channelValue.hue = value
                    case .saturation: channelValue.saturation = value
                    case .luminance: channelValue.luminance = value
                    }
                    Self.setMixerChannel(channel, to: channelValue, in: &document.color.mixer)
                }
            }
        )
    }

    func resetMixer(_ channel: ColorMixerChannelName) {
        endUndoGrouping()
        updateDocument { document in
            Self.setMixerChannel(channel, to: .neutral, in: &document.color.mixer)
        }
    }

    func resetMixer(_ channel: ColorMixerChannelName, _ control: ColorMixerControl) {
        endUndoGrouping()
        updateDocument { document in
            var value = self.mixerChannelValue(channel)
            switch control {
            case .hue: value.hue = 0
            case .saturation: value.saturation = 0
            case .luminance: value.luminance = 0
            }
            Self.setMixerChannel(channel, to: value, in: &document.color.mixer)
        }
    }

    func resetAllMixer() {
        endUndoGrouping()
        updateDocument { $0.color.mixer = .neutral }
    }

    var hasMixerAdjustments: Bool { !document.color.mixer.isIdentity }

    // MARK: - Color Grading

    func gradingWheelValue(_ zone: ColorGradingZone) -> ColorGradingWheel {
        switch zone {
        case .shadows: return document.color.grading.shadows
        case .midtones: return document.color.grading.midtones
        case .highlights: return document.color.grading.highlights
        }
    }

    func gradingValue(for zone: ColorGradingZone, control: ColorGradingControl) -> Double {
        let value = gradingWheelValue(zone)
        switch control {
        case .hue: return value.hue
        case .saturation: return value.saturation
        }
    }

    func gradingBinding(
        for zone: ColorGradingZone, control: ColorGradingControl
    ) -> Binding<Double> {
        Binding(
            get: { self.gradingValue(for: zone, control: control) },
            set: { value in
                self.updateDocument(debounced: true) { document in
                    var wheel = self.gradingWheelValue(zone)
                    switch control {
                    case .hue: wheel.hue = value
                    case .saturation: wheel.saturation = value
                    }
                    Self.setGradingWheel(zone, to: wheel, in: &document.color.grading)
                }
            }
        )
    }

    /// The visual wheel changes hue and saturation together, so it needs one binding rather than
    /// composing the two numeric bindings. It still takes the normal debounced render path and
    /// therefore remains pixel-identical to precise numeric entry.
    func gradingWheelBinding(for zone: ColorGradingZone) -> Binding<ColorGradingWheel> {
        Binding(
            get: { self.gradingWheelValue(zone) },
            set: { wheel in
                self.updateDocument(debounced: true) { document in
                    Self.setGradingWheel(zone, to: wheel, in: &document.color.grading)
                }
            }
        )
    }

    func gradingGlobalValue(for control: ColorGradingGlobalControl) -> Double {
        switch control {
        case .blending: return document.color.grading.blending
        case .balance: return document.color.grading.balance
        }
    }

    func gradingGlobalBinding(for control: ColorGradingGlobalControl) -> Binding<Double> {
        Binding(
            get: { self.gradingGlobalValue(for: control) },
            set: { value in
                self.updateDocument(debounced: true) { document in
                    switch control {
                    case .blending: document.color.grading.blending = value
                    case .balance: document.color.grading.balance = value
                    }
                }
            }
        )
    }

    func resetGrading(_ zone: ColorGradingZone) {
        endUndoGrouping()
        updateDocument { document in
            Self.setGradingWheel(zone, to: .neutral, in: &document.color.grading)
        }
    }

    func resetGrading(_ zone: ColorGradingZone, _ control: ColorGradingControl) {
        endUndoGrouping()
        updateDocument { document in
            var value = self.gradingWheelValue(zone)
            switch control {
            case .hue: value.hue = 0
            case .saturation: value.saturation = 0
            }
            Self.setGradingWheel(zone, to: value, in: &document.color.grading)
        }
    }

    func resetGrading(_ control: ColorGradingGlobalControl) {
        endUndoGrouping()
        updateDocument { document in
            switch control {
            case .blending: document.color.grading.blending = ColorGradingAdjustments.neutral.blending
            case .balance: document.color.grading.balance = ColorGradingAdjustments.neutral.balance
            }
        }
    }

    func resetAllGrading() {
        endUndoGrouping()
        updateDocument { $0.color.grading = .neutral }
    }

    var hasGradingAdjustments: Bool { !document.color.grading.isIdentity }

    /// Put back the grading from before a drag the system cancelled. Call it inside the drag's
    /// undo group, so ending the group records nothing.
    func restoreGradingAfterCancelledDrag(from original: EditDocument) {
        // Preserving Auto state keeps the restore from counting as a manual edit of its own.
        updateDocument(
            debounced: true, invalidatesComparisonBaseline: false, preservingAutoResult: true
        ) {
            $0.color.grading = original.color.grading
            $0.lastAutoRunFingerprint = original.lastAutoRunFingerprint
        }
    }

    // MARK: - Nested value helpers

    private static func setMixerChannel(
        _ channel: ColorMixerChannelName,
        to value: ColorMixerChannel,
        in mixer: inout ColorMixerAdjustments
    ) {
        switch channel {
        case .red: mixer.red = value
        case .orange: mixer.orange = value
        case .yellow: mixer.yellow = value
        case .green: mixer.green = value
        case .cyan: mixer.cyan = value
        case .blue: mixer.blue = value
        case .purple: mixer.purple = value
        case .magenta: mixer.magenta = value
        }
    }

    private static func setGradingWheel(
        _ zone: ColorGradingZone,
        to value: ColorGradingWheel,
        in grading: inout ColorGradingAdjustments
    ) {
        switch zone {
        case .shadows: grading.shadows = value
        case .midtones: grading.midtones = value
        case .highlights: grading.highlights = value
        }
    }
}
