import AppKit
import CoreImage
import MetalKit
import SwiftUI
import XCTest
@testable import KromoraKit

@MainActor
final class EditorCanvasViewportTests: TempDirectoryTestCase {
    /// Keeps the hosted SwiftUI tree in a window, so its frame changes are laid out as they are in the app.
    private var hostWindow: NSWindow?
    private struct Scene: View {
        var model: AppViewModel
        var inset: CGFloat
        var body: some View {
            EditorCanvasViewport(surfaceSize: CGSize(width: 900, height: 700), bottomInset: inset) { _ in
                PreviewView(viewModel: model, surfaceHeight: 700)
            }
            .frame(width: 900, height: 700, alignment: .top)
        }
    }

    func testIntermediateInsetsKeepTheDrawableMountedAndReportOnlyTheStableRenderSize() throws {
        let model = makeAppViewModel(engine: FakeRenderEngine())
        XCTAssertTrue(model.previewSurface.present(
            CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 800, height: 600)),
            quality: .preview))
        let hosting = NSHostingView(rootView: Scene(model: model, inset: 130))
        hostWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless],
            backing: .buffered, defer: false)
        hostWindow?.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        let original = try XCTUnwrap(findPreview(in: hosting))
        var renderSizes: [CGSize] = []
        let coordinator = try XCTUnwrap(original.delegate as? PreviewSurfaceView.Coordinator)
        coordinator.onDrawableSizeChange = { renderSizes.append($0) }

        for crop in [true, false] {
            if crop { model.canvasState.beginCrop(using: .neutral) } else { model.canvasState.finishCrop() }
            // Crop animates its margin in over 0.3 s; let that settle before measuring the mode.
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            // The drawable's stable size is per mode: crop reserves its handle margin.
            renderSizes.removeAll()
            // Only crop reserves a handle margin on each side; ordinary Edit uses the whole surface.
            let margin: CGFloat = crop ? 8 : 0
            let insets = stride(from: CGFloat(0), through: 130, by: 10).map { crop ? 130 - $0 : $0 }
            for inset in insets {
                hosting.rootView = Scene(model: model, inset: inset)
                // The crop state is observed, so its margin lands on the next run-loop turn.
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                hosting.layoutSubtreeIfNeeded()
                let view = try XCTUnwrap(findPreview(in: hosting))
                XCTAssertTrue(view === original, "crop/edit must keep the same Metal destination")
                XCTAssertEqual(view.bounds.size, CGSize(width: 900 - 2 * margin, height: 700 - 2 * margin))
                XCTAssertEqual(
                    view.effectiveViewportSize,
                    CGSize(width: 900 - 2 * margin, height: 700 - inset - 2 * margin))
                // Exercise the native size callback too: quality admission receives the full
                // drawable, while navigation reconciles the intermediate visible viewport.
                coordinator.onDrawableSizeChange = { renderSizes.append($0) }
                coordinator.mtkView(view, drawableSizeWillChange: view.drawableSize)
                XCTAssertEqual(view.ignoresHits, crop)
            }
            XCTAssertFalse(renderSizes.isEmpty)
            XCTAssertTrue(renderSizes.allSatisfy { $0 == renderSizes.first },
                          "viewport animation must not drive render resolution")
        }
    }

    func testReducedMotionLayoutUsesEndpointViewportAndKeepsChromeMeasuredWhenHidden() throws {
        let model = makeAppViewModel(engine: FakeRenderEngine())
        model.previewSurface.present(
            CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 800, height: 600)))
        func scene(hidden: Bool) -> some View {
            EditorCanvasLayout(isChromeHidden: hidden, reduceMotion: true) { size in
                PreviewView(viewModel: model, surfaceHeight: size.height)
            } chrome: {
                Color.gray.frame(height: 130)
            }
        }
        let hosting = NSHostingView(rootView: scene(hidden: false))
        hosting.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        hosting.layoutSubtreeIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(findPreview(in: hosting))
        XCTAssertEqual(view.effectiveViewportSize.height, 570, accuracy: 0.001)
        hosting.rootView = scene(hidden: true)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(findPreview(in: hosting) === view)
        XCTAssertEqual(view.effectiveViewportSize.height, 700, accuracy: 0.001)
        hosting.rootView = scene(hidden: false)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.effectiveViewportSize.height, 570, accuracy: 0.001)
    }

    /// KRMA-1073: a handoff photo flies to the canvas while the chrome is hidden. If the hidden
    /// chrome gave its space back, the canvas would grow and then shrink again when the chrome
    /// arrived, so the photo would reverse direction.
    func testReservedChromeSpaceKeepsTheCanvasAtItsFinalSizeWhileHidden() throws {
        let model = makeAppViewModel(engine: FakeRenderEngine())
        model.previewSurface.present(
            CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 800, height: 600)))
        func scene(hidden: Bool, reserves: Bool) -> some View {
            EditorCanvasLayout(isChromeHidden: hidden, reservesChromeSpace: reserves, reduceMotion: true) { size in
                PreviewView(viewModel: model, surfaceHeight: size.height)
            } chrome: {
                Color.gray.frame(height: 130)
            }
        }
        let hosting = NSHostingView(rootView: scene(hidden: false, reserves: false))
        hosting.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        hosting.layoutSubtreeIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(findPreview(in: hosting))
        let final = view.effectiveViewportSize.height
        hosting.rootView = scene(hidden: true, reserves: true)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.effectiveViewportSize.height, final, accuracy: 0.001)
        hosting.rootView = scene(hidden: true, reserves: false)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(view.effectiveViewportSize.height, final, "crop mode still gives the space back")
    }

    private func findPreview(in view: NSView) -> PreviewMTKView? {
        if let preview = view as? PreviewMTKView { return preview }
        return view.subviews.compactMap { findPreview(in: $0) }.first
    }
}
