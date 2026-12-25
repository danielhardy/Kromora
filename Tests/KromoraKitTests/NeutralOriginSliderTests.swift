import AppKit
import SwiftUI
import XCTest

@testable import KromoraKit

/// That the numbers `SliderFill` produces actually reach pixels, through the AppKit drawing path
/// the app really uses.
///
/// Worth its own suite rather than trusting the arithmetic: the whole approach rests on
/// `NSSliderCell.drawBar(inside:flipped:)` still being the method AppKit routes a linear slider's
/// bar through. If a future SDK stops calling it, `SliderFillTests` would keep passing while every
/// slider in the app silently reverted to a left-origin fill, which is the defect this issue was
/// filed about. `testTheCellsBarDrawingIsReachedWhenTheControlDraws` is the canary for that.
@MainActor
final class NeutralOriginSliderTests: XCTestCase {

    private let size = NSSize(width: 200, height: 24)

    // MARK: - Reachability

    func testTheCellsBarDrawingIsReachedWhenTheControlDraws() {
        let slider = makeSlider(range: -100...100, neutral: 0, value: 40)
        guard let cell = slider.cell as? NeutralOriginSliderCell else {
            return XCTFail("the slider is not using the neutral-origin cell")
        }
        XCTAssertEqual(cell.barDrawCount, 0)

        guard let rep = slider.bitmapImageRepForCachingDisplay(in: slider.bounds) else {
            return XCTFail("no bitmap for the slider's bounds")
        }
        slider.cacheDisplay(in: slider.bounds, to: rep)

        XCTAssertGreaterThan(
            cell.barDrawCount, 0,
            "AppKit no longer routes the bar through NSSliderCell.drawBar — the neutral-origin fill "
                + "is not being drawn, however correct SliderFill is"
        )
    }

    // MARK: - The three bipolar cases, in pixels

    func testABipolarSliderAtItsNeutralDrawsNoFill() {
        XCTAssertTrue(
            filledSpan(range: -100...100, neutral: 0, value: 0) == nil,
            "an untouched bipolar track must carry no accent fill at all"
        )
    }

    func testDraggingAboveNeutralFillsOnlyToTheRightOfTheBaseline() {
        let filled = filledSpan(range: -100...100, neutral: 0, value: 60)
        guard let filled else { return XCTFail("+60 drew no fill") }
        let baseline = baselinePoint(range: -100...100, neutral: 0)
        XCTAssertGreaterThanOrEqual(filled.lowerBound, baseline - tolerance)
        XCTAssertLessThanOrEqual(filled.upperBound, size.width)
    }

    func testDraggingBelowNeutralFillsOnlyToTheLeftOfTheBaseline() {
        let filled = filledSpan(range: -100...100, neutral: 0, value: -60)
        guard let filled else { return XCTFail("−60 drew no fill") }
        let baseline = baselinePoint(range: -100...100, neutral: 0)
        XCTAssertLessThanOrEqual(filled.upperBound, baseline + tolerance)
        XCTAssertGreaterThan(filled.lowerBound, 0)
    }

    /// Equal moves either way cover the same amount of track. The check that the baseline really is
    /// an origin rather than a place the fill happens to pass through.
    func testEqualAndOppositeValuesFillEqualAmountsOfTrack() {
        guard let up = filledSpan(range: -100...100, neutral: 0, value: 60),
            let down = filledSpan(range: -100...100, neutral: 0, value: -60)
        else { return XCTFail("±60 drew no fill") }
        XCTAssertEqual(
            up.upperBound - up.lowerBound, down.upperBound - down.lowerBound,
            accuracy: tolerance)
    }

    // MARK: - Unipolar controls keep the left-origin fill

    func testAUnipolarSliderAtItsFloorDrawsNoFill() {
        XCTAssertNil(filledSpan(range: 0...1, neutral: 0, value: 0))
    }

    func testAUnipolarSliderFillsFromTheLeftEdge() {
        let filled = filledSpan(range: 0...1, neutral: 0, value: 0.5)
        guard let filled else { return XCTFail("an amount of 0.5 drew no fill") }
        XCTAssertLessThanOrEqual(
            filled.lowerBound, baselinePoint(range: 0...1, neutral: 0) + tolerance
        )
        XCTAssertEqual(
            filled.upperBound, baselinePoint(range: 0...1, neutral: 0.5), accuracy: tolerance
        )
    }

    /// The one control whose neutral is its maximum: the fill can only ever run leftwards, and at
    /// the bottom of the track it covers the whole travel.
    func testAControlNeutralAtItsMaximumFillsLeftwards() {
        let control = AdjustmentControl.highlights
        XCTAssertNil(
            filledSpan(range: control.range, neutral: control.neutral, value: control.neutral)
        )
        let recovered = filledSpan(range: control.range, neutral: control.neutral, value: 0.3)
        guard let recovered else { return XCTFail("recovering highlights drew no fill") }
        XCTAssertEqual(
            recovered.upperBound, baselinePoint(range: control.range, neutral: control.neutral),
            accuracy: tolerance
        )
        XCTAssertLessThanOrEqual(
            recovered.lowerBound, baselinePoint(range: control.range, neutral: 0.3) + tolerance
        )
    }

    // MARK: - Semantic colour-track snapshots

    /// A raster assertion rather than a palette-only unit test: it proves that the colours survive
    /// the actual AppKit bar drawing, including the inactive-track veil used at neutral.
    func testTemperatureTrackRunsFromCoolBlueToWarmAmber() {
        let cool = trackColor(style: .temperature, at: 0.2)
        let warm = trackColor(style: .temperature, at: 0.8)

        XCTAssertGreaterThan(cool.blueComponent, cool.redComponent, "the cool end should read blue")
        XCTAssertGreaterThan(
            warm.redComponent, warm.blueComponent, "the warm end should read amber")
        XCTAssertGreaterThan(
            warm.greenComponent, warm.blueComponent, "the warm end should not read magenta")
    }

    func testTintTrackRunsFromGreenToMagenta() {
        let green = trackColor(style: .tint, at: 0.2)
        let magenta = trackColor(style: .tint, at: 0.8)

        XCTAssertGreaterThan(
            green.greenComponent, green.redComponent, "the negative tint end should read green")
        XCTAssertGreaterThan(
            magenta.redComponent, magenta.greenComponent,
            "the positive tint end should read magenta")
        XCTAssertGreaterThan(
            magenta.blueComponent, magenta.greenComponent,
            "the positive tint end should retain blue")
    }

    func testSaturationTrackRunsFromMutedLeftThroughCyanGreenToWarmColor() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let restrained = trackColor(style: .saturation, at: 0.2, appearance: appearance)
            let cyanGreen = trackColor(style: .saturation, at: 0.84, appearance: appearance)
            let warm = trackColor(style: .saturation, at: 0.98, appearance: appearance)

            XCTAssertLessThan(
                chroma(of: restrained), 0.25,
                "the reduced-saturation end should stay subdued in \(appearance)"
            )
            XCTAssertGreaterThan(cyanGreen.greenComponent, cyanGreen.redComponent)
            XCTAssertGreaterThan(cyanGreen.blueComponent, cyanGreen.redComponent)
            XCTAssertGreaterThan(chroma(of: cyanGreen), 0.30)
            XCTAssertGreaterThan(warm.redComponent, warm.blueComponent)
            XCTAssertGreaterThan(
                warm.greenComponent, warm.blueComponent,
                "the warm endpoint should remain amber rather than red in \(appearance)")
            XCTAssertGreaterThan(chroma(of: warm), 0.35)
        }
    }

    func testVibranceTrackRemainsChromaticFromBlueToMagenta() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let blue = trackColor(style: .vibrance, at: 0.84, appearance: appearance)
            let magenta = trackColor(style: .vibrance, at: 0.98, appearance: appearance)

            XCTAssertGreaterThan(blue.blueComponent, blue.redComponent)
            XCTAssertGreaterThan(blue.greenComponent, blue.redComponent)
            XCTAssertGreaterThan(
                chroma(of: blue), 0.35,
                "the blue range should be vivid in \(appearance)")
            XCTAssertGreaterThan(magenta.redComponent, magenta.greenComponent)
            XCTAssertGreaterThan(magenta.blueComponent, magenta.greenComponent)
            XCTAssertGreaterThan(
                chroma(of: magenta), 0.35,
                "the magenta end should be vivid in \(appearance)")
        }
    }

    func testSemanticTrackReachesBothEdgesOfTheBar() {
        let left = trackColor(style: .temperature, at: 0.02)
        let right = trackColor(style: .temperature, at: 0.98)

        XCTAssertGreaterThan(
            left.blueComponent, left.redComponent,
            "the colored track should reach the cool bar edge"
        )
        XCTAssertGreaterThan(
            right.redComponent, right.blueComponent,
            "the colored track should reach the warm bar edge"
        )
    }

    func testThumbGeometryIsCircularWithoutChangingNativeKnobGeometry() {
        let slider = makeSlider(range: -100...100, neutral: 0, value: 0)
        guard let cell = slider.cell as? NeutralOriginSliderCell else {
            return XCTFail("the slider is not using the neutral-origin cell")
        }

        let nativeKnob = cell.knobRect(flipped: false)
        let circle = NeutralOriginSliderCell.circularKnobRect(in: nativeKnob)
        XCTAssertEqual(circle.width, circle.height, accuracy: 0.001)
        XCTAssertEqual(circle.midX, nativeKnob.midX, accuracy: 0.001)
        XCTAssertEqual(circle.midY, nativeKnob.midY, accuracy: 0.001)
    }

    func testThumbVisualScaleDoesNotChangeNativeHitGeometry() {
        let slider = makeSlider(range: -100...100, neutral: 0, value: 0)
        guard let cell = slider.cell as? NeutralOriginSliderCell else {
            return XCTFail("the slider is not using the neutral-origin cell")
        }

        let nativeKnob = cell.knobRect(flipped: false)
        let circle = NeutralOriginSliderCell.circularKnobRect(in: nativeKnob)
        let nativeDiameter = min(nativeKnob.width, nativeKnob.height)

        XCTAssertEqual(
            circle.width,
            nativeDiameter * NeutralOriginSliderCell.knobVisualScale,
            accuracy: 0.001
        )
        XCTAssertEqual(circle.height, circle.width, accuracy: 0.001)
        XCTAssertEqual(cell.knobRect(flipped: false), nativeKnob)
    }

    /// The rendered picture, not the arithmetic: draws the whole control the way AppKit does and
    /// compares the vertical centre of the bar's rows with the thumb's rows. The bar is measured
    /// in a column well clear of the knob and the thumb in the knob's own column, so neither
    /// measurement is contaminated by the other.
    func testRenderedThumbIsVerticallyCenteredOnTheRenderedBar() {
        for controlSize in [NSControl.ControlSize.mini, .small, .regular] {
            let slider = makeSlider(range: -100...100, neutral: 0, value: 60)
            guard let cell = slider.cell as? NeutralOriginSliderCell else {
                return XCTFail("the slider is not using the neutral-origin cell")
            }
            cell.controlSize = controlSize
            guard let rep = slider.bitmapImageRepForCachingDisplay(in: slider.bounds) else {
                return XCTFail("could not build a bitmap for \(controlSize)")
            }
            slider.cacheDisplay(in: slider.bounds, to: rep)

            let scale = CGFloat(rep.pixelsWide) / slider.bounds.width
            let knob = cell.knobRect(flipped: slider.isFlipped)
            let thumbColumn = Int(knob.midX * scale)
            let barColumn = Int(slider.bounds.width * 0.15 * scale)

            func inkedRows(in column: Int) -> [Int] {
                (0..<rep.pixelsHigh).filter { y in
                    (rep.colorAt(x: column, y: y)?.alphaComponent ?? 0) > 0.05
                }
            }
            let barRows = inkedRows(in: barColumn)
            let thumbRows = inkedRows(in: thumbColumn)
            guard let barFirst = barRows.first, let barLast = barRows.last,
                let thumbFirst = thumbRows.first, let thumbLast = thumbRows.last
            else {
                return XCTFail("no bar or thumb pixels rendered for \(controlSize)")
            }
            let barCentre = CGFloat(barFirst + barLast + 1) / 2
            let thumbCentre = CGFloat(thumbFirst + thumbLast + 1) / 2
            XCTAssertEqual(
                thumbCentre, barCentre, accuracy: 1.0 / scale + 0.001,
                "rendered thumb must be centred on the rendered bar for \(controlSize)"
            )
        }
    }

    func testThumbUsesThePrimaryAccent() throws {
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let enabled = try renderThumb(diameter: 48, enabled: true, appearance: appearance)
            let upper = try sample(enabled, xFraction: 0.5, yFraction: 0.42)
            let middle = try sample(enabled, xFraction: 0.5, yFraction: 0.5)
            let lower = try sample(enabled, xFraction: 0.5, yFraction: 0.58)
            let accent = KromoraTheme.resolvedPrimaryAccentColor(
                for: NSAppearance(named: appearance)
            ).usingColorSpace(.sRGB)!

            XCTAssertEqual(middle.redComponent, accent.redComponent, accuracy: 0.03)
            XCTAssertEqual(middle.greenComponent, accent.greenComponent, accuracy: 0.03)
            XCTAssertEqual(middle.blueComponent, accent.blueComponent, accuracy: 0.03)
            XCTAssertEqual(
                luminance(of: upper), luminance(of: lower), accuracy: 0.04,
                "the face should be flat"
            )
        }

        let disabled = try renderThumb(diameter: 48, enabled: false)
        let disabledMiddle = try sample(disabled, xFraction: 0.5, yFraction: 0.5)
        XCTAssertLessThan(
            chroma(of: disabledMiddle), 0.08,
            "a disabled thumb should cool to grey"
        )
    }

    func testThumbVisualCanCorrectAnOffsetNativeKnobRectWithoutChangingItsHorizontalGeometry() {
        let nativeKnob = NSRect(x: 40, y: 3, width: 20, height: 16)
        let circle = NeutralOriginSliderCell.circularKnobRect(in: nativeKnob, centeredOn: 12)

        XCTAssertEqual(circle.midX, nativeKnob.midX, accuracy: 0.001)
        XCTAssertEqual(circle.midY, 12, accuracy: 0.001)
        XCTAssertEqual(
            circle.width,
            min(nativeKnob.width, nativeKnob.height) * NeutralOriginSliderCell.knobVisualScale,
            accuracy: 0.001
        )
    }

    func testVisualTrackEndsExactlyAtTheDiscAtBothExtremesAndStaysUnderItBetween() {
        let scenarios: [(ClosedRange<Double>, Double, [Double])] = [
            (0...100, 0, [0, 50, 100]),
            (-100...100, 0, [-100, 0, 100]),
            (0...100, 100, [0, 50, 100]),
        ]

        for width in [64.0, 120.0, 200.0, 360.0] {
            for (range, neutral, values) in scenarios {
                let slider = makeSlider(range: range, neutral: neutral, value: values[0])
                slider.setFrameSize(NSSize(width: width, height: size.height))
                guard let cell = slider.cell as? NeutralOriginSliderCell else {
                    return XCTFail("the slider is not using the neutral-origin cell")
                }

                for value in values {
                    slider.doubleValue = value
                    let nativeKnob = cell.knobRect(flipped: false)
                    let disc = NeutralOriginSliderCell.circularKnobRect(in: nativeKnob)
                    let track = NeutralOriginSliderCell.visualTrack(
                        in: slider.bounds, nativeKnob: nativeKnob
                    )

                    XCTAssertGreaterThanOrEqual(
                        disc.minX, track.minX - 0.001, "width \(width), value \(value)"
                    )
                    XCTAssertLessThanOrEqual(
                        disc.maxX, track.maxX + 0.001, "width \(width), value \(value)"
                    )
                    if value == range.lowerBound {
                        XCTAssertEqual(
                            disc.minX, track.minX, accuracy: 0.5,
                            "no track nub left of the disc at width \(width)"
                        )
                    }
                    if value == range.upperBound {
                        XCTAssertEqual(
                            disc.maxX, track.maxX, accuracy: 0.5,
                            "no track nub right of the disc at width \(width)"
                        )
                    }
                }
            }
        }
    }

    func testRenderedTrackHasNoEndpointNubAtDifferentWidthsAndEnabledStates() {
        for width in [64.0, 200.0, 360.0] {
            for enabled in [true, false] {
                let slider = makeSlider(range: 0...100, neutral: 0, value: 0)
                slider.setFrameSize(NSSize(width: width, height: size.height))
                slider.isEnabled = enabled
                // The track is a translucent label color: white in Dark Mode, black in light. Only the
                // dark one shows on the black backdrop, so do not inherit the machine's appearance.
                slider.appearance = NSAppearance(named: .darkAqua)
                guard let cell = slider.cell as? NeutralOriginSliderCell,
                    let rep = slider.bitmapImageRepForCachingDisplay(in: slider.bounds),
                    let context = NSGraphicsContext(bitmapImageRep: rep)
                else {
                    return XCTFail("could not build a drawing context for width \(width)")
                }

                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                NSColor.black.setFill()
                slider.bounds.fill()
                slider.effectiveAppearance.performAsCurrentDrawingAppearance {
                    cell.drawBar(inside: slider.bounds, flipped: false)
                }
                NSGraphicsContext.restoreGraphicsState()

                let nativeKnob = cell.knobRect(flipped: false)
                let track = NeutralOriginSliderCell.visualTrack(
                    in: slider.bounds, nativeKnob: nativeKnob
                )
                let scale = CGFloat(rep.pixelsWide) / slider.bounds.width
                let y = Int(cell.barRect(flipped: false).midY * scale)
                let leftProbe = slider.bounds.minX + (track.minX - slider.bounds.minX) / 2
                let rightProbe = slider.bounds.maxX - (slider.bounds.maxX - track.maxX) / 2
                let interiorProbe = slider.bounds.midX

                func sample(_ point: CGFloat) -> NSColor? {
                    rep.colorAt(x: Int(point * scale), y: y)?.usingColorSpace(.deviceRGB)
                }

                for (point, edge) in [(leftProbe, "left"), (rightProbe, "right")] {
                    let color = sample(point)
                    XCTAssertNotNil(color, "missing \(edge) edge pixel at width \(width)")
                    XCTAssertLessThan(
                        color?.redComponent ?? 1, 0.05,
                        "the \(edge) endpoint nub must be absent at width \(width), "
                            + "enabled \(enabled)"
                    )
                }

                let interior = sample(interiorProbe)
                XCTAssertNotNil(interior, "missing track pixel at width \(width)")
                XCTAssertGreaterThan(
                    interior?.redComponent ?? 0, 0.05,
                    "the track must remain visible at width \(width), enabled \(enabled)"
                )
            }
        }
    }

    func testColorControlsUseDocumentedSemanticTracks() {
        XCTAssertEqual(ColorGlobalControl.saturation.trackStyle, .saturation)
        XCTAssertEqual(ColorGlobalControl.vibrance.trackStyle, .vibrance)
        XCTAssertEqual(ColorMixerControl.hue.trackStyle, .hue)
        XCTAssertEqual(ColorMixerControl.saturation.trackStyle, .saturation)
        XCTAssertEqual(ColorMixerControl.luminance.trackStyle, .neutral)
        XCTAssertEqual(
            ColorMixerControl.hue.trackStyle(for: .cyan),
            .localizedHue(
                center: ColorMixerChannelName.cyan.hueCenter,
                halfSpan: ColorMixerChannel.hueEndpointDegrees / 360.0
            )
        )
        XCTAssertEqual(
            ColorMixerControl.saturation.trackStyle(for: .cyan),
            .channelSaturation(hue: ColorMixerChannelName.cyan.hueCenter)
        )
        XCTAssertEqual(ColorGradingControl.hue.trackStyle, .hue)
        XCTAssertEqual(ColorGradingControl.saturation.trackStyle, .saturation)
    }

    func testConfiguredStepSnapsSliderActionsBeforeUpdatingTheBinding() {
        var value = 0.0
        let binding = Binding<Double>(get: { value }, set: { value = $0 })
        let coordinator = NeutralOriginSlider.Coordinator(
            value: binding,
            step: 1,
            onEditingChanged: { _ in }
        )
        let slider = NSSlider()
        slider.minValue = -100
        slider.maxValue = 100
        slider.doubleValue = 37.4

        coordinator.sliderMoved(slider)

        XCTAssertEqual(value, 37)
        XCTAssertEqual(slider.doubleValue, 37)
    }

    func testRepeatedPresentationOfTheSameTargetDoesNotRestartAnimation() async throws {
        let coordinator = makeCoordinator()
        let slider = NSSlider()
        slider.minValue = 0
        slider.maxValue = 1
        slider.doubleValue = 0

        coordinator.present(1, on: slider, animated: true)
        try await Task.sleep(for: .milliseconds(180))
        let intermediateValue = slider.doubleValue
        XCTAssertGreaterThan(intermediateValue, 0)
        XCTAssertLessThan(intermediateValue, 1)

        coordinator.present(1, on: slider, animated: true)
        // Leave enough scheduling slack for the animation task to apply its exact endpoint while
        // keeping the deadline shorter than a restarted 380 ms animation.
        try await waitUntil("the original same-target animation to finish", timeout: 0.32) {
            abs(slider.doubleValue - 1) < 0.0001
        }

        XCTAssertEqual(slider.doubleValue, 1, accuracy: 0.0001)
    }

    func testSupersedingPresentationFinishesAtTheLatestTarget() async throws {
        let coordinator = makeCoordinator()
        let slider = NSSlider()
        slider.minValue = -1
        slider.maxValue = 1
        slider.doubleValue = 0

        coordinator.present(1, on: slider, animated: true)
        try await Task.sleep(for: .milliseconds(100))
        coordinator.present(-0.5, on: slider, animated: true)
        try await waitUntil("the superseding animation to reach its latest target") {
            abs(slider.doubleValue + 0.5) < 0.0001
        }

        XCTAssertEqual(slider.doubleValue, -0.5, accuracy: 0.0001)
    }

    func testKeyboardActionCancelsAnInFlightPresentationAnimation() async throws {
        let coordinator = makeCoordinator()
        let slider = NSSlider()
        slider.minValue = -1
        slider.maxValue = 1
        slider.doubleValue = 0

        coordinator.present(1, on: slider, animated: true)
        try await Task.sleep(for: .milliseconds(80))
        slider.doubleValue = -0.25
        coordinator.sliderMoved(slider)
        try await Task.sleep(for: .milliseconds(420))

        XCTAssertEqual(slider.doubleValue, -0.25, accuracy: 0.0001)
    }

    func testPhotoSwitchHoldsSliderAtOutgoingValueUntilIncomingDocumentArrives() async throws {
        let coordinator = makeCoordinator()
        let slider = NSSlider()
        slider.minValue = -1
        slider.maxValue = 1
        slider.doubleValue = 0.75
        _ = coordinator.updateAnimationAssetID(nil, isAwaitingDocument: true)

        coordinator.present(0, on: slider, animated: true, holdTarget: true)
        XCTAssertEqual(slider.doubleValue, 0.75)

        _ = coordinator.updateAnimationAssetID(nil, isAwaitingDocument: false)
        coordinator.present(-0.5, on: slider, animated: true)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertGreaterThan(slider.doubleValue, -0.5)
        XCTAssertLessThan(slider.doubleValue, 0.75)
        try await waitUntil("the incoming photo's slider animation to finish") {
            abs(slider.doubleValue + 0.5) < 0.0001
        }
        XCTAssertEqual(slider.doubleValue, -0.5, accuracy: 0.0001)
    }

    func testRetargetingAnAnimationPreservesItsCurrentValueAndVelocity() {
        var animation = SliderValueAnimation(from: 0, to: 1, at: 0, duration: 0.38)
        let retargetTime = 0.16
        let valueBeforeRetarget = animation.value(at: retargetTime)
        let velocityBeforeRetarget = animation.velocity(at: retargetTime)

        animation.retarget(to: 0.4, at: retargetTime, duration: 0.38)

        XCTAssertEqual(animation.value(at: retargetTime), valueBeforeRetarget, accuracy: 0.000_001)
        XCTAssertEqual(
            animation.velocity(at: retargetTime), velocityBeforeRetarget, accuracy: 0.000_001
        )
        XCTAssertEqual(animation.value(at: retargetTime + 0.38), 0.4, accuracy: 0.000_001)
        XCTAssertEqual(animation.velocity(at: retargetTime + 0.38), 0, accuracy: 0.000_001)
    }

    // MARK: - Harness

    /// Rasterised geometry lands within a pixel or two of the arithmetic, and the fill's rounded
    /// caps antialias at each end. Which side of the baseline it falls on is not a rounding matter.
    private let tolerance: CGFloat = 2

    // MARK: - Thumb double-click reset

    func testOnlyASecondPressOnTheThumbAfterAThumbPressIsAReset() {
        typealias Cell = NeutralOriginSliderCell
        XCTAssertTrue(Cell.isThumbReset(clickCount: 2, pressOnThumb: true, previousPressOnThumb: true))
        XCTAssertFalse(Cell.isThumbReset(clickCount: 1, pressOnThumb: true, previousPressOnThumb: true))
        XCTAssertFalse(Cell.isThumbReset(clickCount: 3, pressOnThumb: true, previousPressOnThumb: true))
        XCTAssertFalse(
            Cell.isThumbReset(clickCount: 2, pressOnThumb: false, previousPressOnThumb: true),
            "a double-click on the track is not a reset")
        XCTAssertFalse(
            Cell.isThumbReset(clickCount: 2, pressOnThumb: true, previousPressOnThumb: false),
            "a track click that moved the thumb under the pointer must not make its second press a reset")
    }

    func testDoubleClickingTheThumbResetsOnceAndDeclinesTheDrag() throws {
        let slider = makeSlider(range: -100...100, neutral: 0, value: 40)
        let cell = try XCTUnwrap(slider.cell as? NeutralOriginSliderCell)
        var resets = 0
        cell.hasThumbReset = true
        cell.thumbDoubleClicked = { _ in resets += 1 }
        let thumb = cell.knobRect(flipped: slider.isFlipped)
        let center = NSPoint(x: thumb.midX, y: thumb.midY)

        XCTAssertFalse(cell.consumesPress(at: center, in: slider, clickCount: 1))
        XCTAssertTrue(cell.consumesPress(at: center, in: slider, clickCount: 2))
        XCTAssertEqual(resets, 1)
        XCTAssertFalse(
            cell.consumesPress(at: center, in: slider, clickCount: 3), "a triple-click resets once")
        XCTAssertEqual(slider.doubleValue, 40, "the gesture itself never writes a value")
    }

    func testDoubleClickingTheTrackOrADisabledResetNeverResets() throws {
        let slider = makeSlider(range: -100...100, neutral: 0, value: 40)
        let cell = try XCTUnwrap(slider.cell as? NeutralOriginSliderCell)
        var resets = 0
        cell.thumbDoubleClicked = { _ in resets += 1 }
        let thumb = cell.knobRect(flipped: slider.isFlipped)
        let center = NSPoint(x: thumb.midX, y: thumb.midY)
        let track = NSPoint(x: 10, y: thumb.midY)

        cell.hasThumbReset = true
        XCTAssertFalse(cell.consumesPress(at: track, in: slider, clickCount: 1))
        XCTAssertFalse(cell.consumesPress(at: track, in: slider, clickCount: 2))

        cell.hasThumbReset = false
        XCTAssertFalse(cell.consumesPress(at: center, in: slider, clickCount: 1))
        XCTAssertFalse(cell.consumesPress(at: center, in: slider, clickCount: 2))
        XCTAssertEqual(resets, 0)
    }

    func testCoordinatorRunsTheCallersResetAction() {
        var resets = 0
        var value = 40.0
        let slider = makeSlider(range: -100...100, neutral: 0, value: value)
        let coordinator = NeutralOriginSlider.Coordinator(
            value: Binding(get: { value }, set: { value = $0 }),
            step: nil, onEditingChanged: { _ in }, onReset: { resets += 1; value = 0 }
        )
        coordinator.performReset(on: slider)
        XCTAssertEqual(resets, 1)
        XCTAssertEqual(slider.doubleValue, 0)
    }

    // MARK: - Native event dispatch

    /// Everything an event-driven scenario observes: the real `NSSlider` in an offscreen window,
    /// with counters wired through the same cell callbacks the coordinator uses.
    @MainActor private final class EventRig {
        let window: NSWindow
        let slider: NSSlider
        let cell: NeutralOriginSliderCell
        var resets = 0
        var trackingChanges: [Bool] = []
        var actions = 0
        var actionHandler: (() -> Void)?
        private let target = ActionCounter()

        init(slider: NSSlider, cell: NeutralOriginSliderCell) {
            self.slider = slider
            self.cell = cell
            window = NSWindow(
                contentRect: slider.frame, styleMask: [.borderless], backing: .buffered,
                defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = slider
            window.orderFrontRegardless()
            cell.hasThumbReset = true
            cell.thumbDoubleClicked = { [unowned self] _ in resets += 1 }
            cell.trackingDidChange = { [unowned self] in trackingChanges.append($0) }
            target.onAction = { [unowned self] in
                actions += 1
                actionHandler?()
            }
            slider.target = target
            slider.action = #selector(ActionCounter.fire)
            slider.isContinuous = true
        }

        func close() {
            window.close()
        }

        var thumbCenter: NSPoint {
            let thumb = cell.knobRect(flipped: slider.isFlipped)
            return NSPoint(x: thumb.midX, y: thumb.midY)
        }

        /// Dequeues a real mouse-down so `NSApp.currentEvent` is that event, pre-posts the
        /// mouse-up (and any drag) the cell's tracking loop will consume, then delivers the
        /// press through the view the way `NSWindow.sendEvent` does.
        func click(
            at point: NSPoint, clickCount: Int, dragTo dragPoint: NSPoint? = nil
        ) throws {
            func event(_ type: NSEvent.EventType, _ location: NSPoint) throws -> NSEvent {
                try XCTUnwrap(
                    NSEvent.mouseEvent(
                        with: type, location: location, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil,
                        eventNumber: 0, clickCount: clickCount, pressure: 1))
            }
            let down = try event(.leftMouseDown, point)
            NSApp.postEvent(down, atStart: false)
            var dequeued: NSEvent?
            for _ in 0..<50 {
                dequeued = NSApp.nextEvent(
                    matching: .leftMouseDown, until: Date(timeIntervalSinceNow: 0.05),
                    inMode: .default, dequeue: true)
                if dequeued?.type == .leftMouseDown || dequeued == nil { break }
            }
            XCTAssertEqual(dequeued?.type, .leftMouseDown)
            XCTAssertEqual(NSApp.currentEvent?.clickCount, clickCount)
            let drag = try dragPoint.map { try event(.leftMouseDragged, $0) }
            let up = try event(.leftMouseUp, drag?.locationInWindow ?? point)
            window.sendEvent(down)
            if let drag { window.sendEvent(drag) }
            window.sendEvent(up)
        }

    }

    private final class ActionCounter: NSObject {
        var onAction: (() -> Void)?
        @objc func fire() { onAction?() }
    }

    private func makeEventRig(value: Double = 40) -> EventRig {
        NSApplication.shared.finishLaunching()
        let slider = makeSlider(range: -100...100, neutral: 0, value: value)
        return EventRig(slider: slider, cell: slider.cell as! NeutralOriginSliderCell)
    }

    func testNativeThumbDoubleClickResetsOnceWithoutTrackingOrValueChange() throws {
        let rig = makeEventRig()
        defer { rig.close() }
        let center = rig.thumbCenter

        try rig.click(at: center, clickCount: 1)
        XCTAssertEqual(rig.resets, 0)
        XCTAssertEqual(rig.trackingChanges, [true, false])
        let afterFirst = rig.slider.doubleValue

        try rig.click(at: center, clickCount: 2)
        XCTAssertEqual(rig.resets, 1, "the second native press resets exactly once")
        XCTAssertEqual(rig.trackingChanges, [true, false], "the consumed press starts no tracking")
        XCTAssertEqual(rig.slider.doubleValue, afterFirst)
    }

    func testNativeResetIsNotOverwrittenByTheSliderAction() throws {
        var boundValue = 40.0
        let rig = makeEventRig(value: boundValue)
        defer { rig.close() }
        let coordinator = NeutralOriginSlider.Coordinator(
            value: Binding(get: { boundValue }, set: { boundValue = $0 }),
            step: nil,
            onEditingChanged: { _ in },
            onReset: { boundValue = 0 }
        )
        rig.cell.thumbDoubleClicked = { slider in coordinator.performReset(on: slider) }
        rig.actionHandler = { coordinator.sliderMoved(rig.slider) }

        try rig.click(at: rig.thumbCenter, clickCount: 1)
        try rig.click(at: rig.thumbCenter, clickCount: 2)

        XCTAssertEqual(
            boundValue, 0,
            "the consumed double-click must leave the reset binding at neutral"
        )

        let center = rig.thumbCenter
        try rig.click(
            at: center, clickCount: 1,
            dragTo: NSPoint(x: center.x + 40, y: center.y)
        )
        XCTAssertGreaterThan(boundValue, 0, "the following drag action must not be suppressed")
        XCTAssertEqual(rig.trackingChanges, [true, false, true, false])
    }

    func testNativeSingleClickOnTheThumbTracksWithoutReset() throws {
        let rig = makeEventRig()
        defer { rig.close() }
        try rig.click(at: rig.thumbCenter, clickCount: 1)
        XCTAssertEqual(rig.resets, 0)
        XCTAssertEqual(rig.trackingChanges, [true, false])
    }

    func testNativeTrackDoubleClickNeverResets() throws {
        let rig = makeEventRig(value: 40)
        defer { rig.close() }
        let track = NSPoint(x: 10, y: rig.thumbCenter.y)

        // The first press moves the thumb under the pointer, so the second lands on the thumb.
        try rig.click(at: track, clickCount: 1)
        try rig.click(at: track, clickCount: 2)
        XCTAssertEqual(rig.resets, 0, "a track press moved the thumb; the follow-up is not a reset")
    }

    func testNativeDragFromTheThumbTracksAndChangesTheValue() throws {
        let rig = makeEventRig(value: 0)
        defer { rig.close() }
        let center = rig.thumbCenter
        let target = NSPoint(x: center.x + 40, y: center.y)

        try rig.click(at: center, clickCount: 1, dragTo: target)
        XCTAssertEqual(rig.resets, 0)
        XCTAssertEqual(rig.trackingChanges, [true, false])
        XCTAssertGreaterThan(rig.slider.doubleValue, 0)
        XCTAssertGreaterThan(rig.actions, 0)
    }

    func testNativeThumbDoubleClickWithoutAResetActionTracksLikeAnyPress() throws {
        let rig = makeEventRig()
        defer { rig.close() }
        rig.cell.hasThumbReset = false
        try rig.click(at: rig.thumbCenter, clickCount: 1)
        try rig.click(at: rig.thumbCenter, clickCount: 2)
        XCTAssertEqual(rig.resets, 0)
        XCTAssertEqual(rig.trackingChanges, [true, false, true, false])
    }

    func testNativeDisabledSliderIgnoresPresses() throws {
        let rig = makeEventRig()
        defer { rig.close() }
        rig.slider.isEnabled = false
        let before = rig.slider.doubleValue
        try rig.click(at: rig.thumbCenter, clickCount: 1)
        try rig.click(at: rig.thumbCenter, clickCount: 2)
        XCTAssertEqual(rig.resets, 0)
        XCTAssertTrue(rig.trackingChanges.isEmpty)
        XCTAssertEqual(rig.slider.doubleValue, before)
    }

    /// Keyboard and accessibility adjustment never enter pointer tracking: they send the action
    /// only. A plain `NSSlider` takes arrow keys only under Full Keyboard Access, a system setting
    /// a test cannot rely on, so this drives the same non-pointer path through the accessibility
    /// increment, which AppKit routes through the cell's keyboard adjustment.
    func testNonPointerAdjustmentSendsTheActionWithoutTrackingOrReset() {
        let rig = makeEventRig(value: 0)
        defer { rig.close() }
        _ = rig.slider.accessibilityPerformIncrement()
        XCTAssertGreaterThan(rig.slider.doubleValue, 0)
        XCTAssertGreaterThan(rig.actions, 0)
        XCTAssertEqual(rig.resets, 0)
        XCTAssertTrue(rig.trackingChanges.isEmpty, "a non-pointer change is not a drag")
    }

    /// KRMA-1265: the preview admission path assumes that tracking begins before a press's first
    /// action. `beginInteraction` cancels any settled debounce queued before the gesture, so if the
    /// first action could arrive first, that value would be dropped rather than admitted.
    /// AppKit delivers tracking start first, and the first action carries the pressed value.
    func testTrackPressBeginsTrackingBeforeItsFirstActionWhichCarriesThePressedValue() throws {
        let rig = makeEventRig(value: 40)
        defer { rig.close() }
        var events: [String] = []
        var firstActionValue: Double?
        rig.cell.trackingDidChange = { events.append("tracking:\($0)") }
        rig.actionHandler = {
            if firstActionValue == nil { firstActionValue = rig.slider.doubleValue }
            events.append("action")
        }

        try rig.click(at: NSPoint(x: 10, y: rig.thumbCenter.y), clickCount: 1)

        XCTAssertEqual(Array(events.prefix(2)), ["tracking:true", "action"])
        XCTAssertEqual(events.filter { $0 == "tracking:false" }.count, 1)
        XCTAssertLessThan(firstActionValue ?? 0, 0, "the press moved the value to the left edge")
    }

    func testThumbDragBeginsTrackingBeforeItsFirstAction() throws {
        let rig = makeEventRig(value: 0)
        defer { rig.close() }
        var events: [String] = []
        rig.cell.trackingDidChange = { events.append("tracking:\($0)") }
        rig.actionHandler = { events.append("action") }
        let center = rig.thumbCenter

        try rig.click(
            at: center, clickCount: 1, dragTo: NSPoint(x: center.x + 40, y: center.y)
        )

        XCTAssertEqual(Array(events.prefix(2)), ["tracking:true", "action"])
        XCTAssertGreaterThan(events.filter { $0 == "action" }.count, 1, "the drag is continuous")
    }

    private func makeSlider(
        range: ClosedRange<Double>, neutral: Double, value: Double,
        trackStyle: SliderTrackStyle = .neutral
    ) -> NSSlider {
        let slider = NSSlider(frame: NSRect(origin: .zero, size: size))
        let cell = NeutralOriginSliderCell()
        cell.sliderType = .linear
        cell.controlSize = .regular
        slider.cell = cell
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.doubleValue = value
        cell.neutral = neutral
        cell.trackStyle = trackStyle
        return slider
    }

    private func makeCoordinator() -> NeutralOriginSlider.Coordinator {
        let binding = Binding<Double>(get: { 0 }, set: { _ in })
        return NeutralOriginSlider.Coordinator(
            value: binding,
            step: nil,
            onEditingChanged: { _ in }
        )
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 2,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func trackColor(
        style: SliderTrackStyle, at fraction: CGFloat, appearance: NSAppearance.Name = .aqua
    ) -> NSColor {
        let slider = makeSlider(range: -100...100, neutral: 0, value: 0, trackStyle: style)
        slider.appearance = NSAppearance(named: appearance)
        guard let cell = slider.cell as? NeutralOriginSliderCell,
            let rep = slider.bitmapImageRepForCachingDisplay(in: slider.bounds),
            let context = NSGraphicsContext(bitmapImageRep: rep)
        else {
            XCTFail("could not build a drawing context for the colour-track snapshot")
            return .clear
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.black.setFill()
        slider.bounds.fill()
        cell.drawBar(inside: slider.bounds, flipped: false)
        NSGraphicsContext.restoreGraphicsState()

        let track = NeutralOriginSliderCell.visualTrack(
            in: slider.bounds, nativeKnob: cell.knobRect(flipped: false))
        let point = track.minX + track.width * fraction
        let scale = CGFloat(rep.pixelsWide) / slider.bounds.width
        let x = min(max(Int(point * scale), 0), rep.pixelsWide - 1)
        let y = rep.pixelsHigh / 2
        guard let sampled = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
            XCTFail("could not sample the colour-track snapshot")
            return .clear
        }
        return sampled
    }

    private func chroma(of color: NSColor) -> CGFloat {
        let components = [color.redComponent, color.greenComponent, color.blueComponent]
        return components.max()! - components.min()!
    }

    private func luminance(of color: NSColor) -> CGFloat {
        0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
    }

    private func renderThumb(
        diameter: CGFloat, enabled: Bool, appearance: NSAppearance.Name = .darkAqua
    ) throws -> NSBitmapImageRep {
        let canvas = Int(ceil(diameter + 8))
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: canvas,
                pixelsHigh: canvas,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ), let context = NSGraphicsContext(bitmapImageRep: rep)
        else {
            struct RenderFailure: Error {}
            throw RenderFailure()
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor(srgbRed: 0.45, green: 0.45, blue: 0.46, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: CGFloat(canvas), height: CGFloat(canvas)).fill()
        let origin = (CGFloat(canvas) - diameter) / 2
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            NeutralOriginSliderCell.drawThumb(
                in: NSRect(x: origin, y: origin, width: diameter, height: diameter),
                enabled: enabled
            )
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// `yFraction` is measured from the top of the bitmap. `NSBitmapImageRep.colorAt` uses that
    /// origin here, opposite the unflipped drawing context.
    private func sample(
        _ rep: NSBitmapImageRep, xFraction: CGFloat, yFraction: CGFloat
    ) throws -> NSColor {
        let x = min(
            max(Int((CGFloat(rep.pixelsWide) * xFraction).rounded()), 0), rep.pixelsWide - 1)
        let y = min(
            max(Int((CGFloat(rep.pixelsHigh) * yFraction).rounded()), 0), rep.pixelsHigh - 1)
        guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else {
            struct SampleFailure: Error {}
            throw SampleFailure()
        }
        return color
    }

    /// The horizontal extent of the accent-coloured fill, in points, or `nil` when nothing is
    /// filled.
    ///
    /// Only the bar is drawn — `drawKnob` is skipped — so the knob cannot occlude the end of the
    /// fill at exactly the place these assertions measure. The fill is found by colour rather than
    /// by diffing two renders, so "no fill" is a positive statement about the picture rather than
    /// "indistinguishable from the render we are trying to validate".
    private func filledSpan(
        range: ClosedRange<Double>, neutral: Double, value: Double
    ) -> ClosedRange<CGFloat>? {
        let slider = makeSlider(range: range, neutral: neutral, value: value)
        guard let cell = slider.cell as? NeutralOriginSliderCell,
            let rep = slider.bitmapImageRepForCachingDisplay(in: slider.bounds),
            let context = NSGraphicsContext(bitmapImageRep: rep)
        else {
            XCTFail("could not build a drawing context for the slider")
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.black.setFill()
        slider.bounds.fill()
        cell.drawBar(inside: slider.bounds, flipped: false)
        NSGraphicsContext.restoreGraphicsState()

        guard let accent = KromoraTheme.primaryAccentNSColor.usingColorSpace(.deviceRGB) else {
            XCTFail("no device-RGB accent colour")
            return nil
        }
        let scale = CGFloat(rep.pixelsWide) / slider.bounds.width
        let y = rep.pixelsHigh / 2
        var columns: [Int] = []
        for x in 0..<rep.pixelsWide {
            guard let sampled = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                continue
            }
            let distance = max(
                abs(sampled.redComponent - accent.redComponent),
                max(
                    abs(sampled.greenComponent - accent.greenComponent),
                    abs(sampled.blueComponent - accent.blueComponent)
                )
            )
            if distance < 0.02 { columns.append(x) }
        }
        guard let first = columns.first, let last = columns.last else { return nil }
        XCTAssertEqual(
            columns.count, last - first + 1,
            "the fill must be one contiguous run, not two"
        )
        return (CGFloat(first) / scale)...(CGFloat(last + 1) / scale)
    }

    /// The point the knob's centre sits at for `value` — where a fill anchored there has to begin.
    private func baselinePoint(range: ClosedRange<Double>, neutral: Double) -> CGFloat {
        let slider = makeSlider(range: range, neutral: neutral, value: neutral)
        guard let cell = slider.cell as? NeutralOriginSliderCell else { return 0 }
        let knob = cell.knobRect(flipped: false)
        let travel = slider.bounds.width - knob.width
        let fraction = (neutral - range.lowerBound) / (range.upperBound - range.lowerBound)
        return knob.width / 2 + travel * CGFloat(fraction)
    }
}
