import Foundation
import XCTest
@testable import KromoraKit

/// Source-level guardrails for the domain/application/platform split. SwiftPM's single target means
/// an import-only dependency graph cannot enforce this boundary by itself, so the durable file list
/// is checked directly and the platform owners are named explicitly.
final class ModelDependencyTests: XCTestCase {
    private static var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testDurableValueFilesDoNotAcquireUIFrameworks() throws {
        let durableFiles = [
            "Sources/KromoraKit/Models/PhotoAsset.swift",
            "Sources/KromoraKit/Models/EditDocument.swift",
            "Sources/KromoraKit/Models/AdjustmentNode.swift",
            "Sources/KromoraKit/Models/ColorAdjustments.swift",
            "Sources/KromoraKit/Models/LibrarySelection.swift",
            "Sources/KromoraKit/Models/RenderRequest.swift",
        ]
        for relativePath in durableFiles {
            let url = Self.packageRoot.appendingPathComponent(relativePath)
            let source = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(source.contains("import AppKit"), relativePath)
            XCTAssertFalse(source.contains("import SwiftUI"), relativePath)
            XCTAssertFalse(source.contains("import Combine"), relativePath)
        }
    }

    func testModelsDirectoryAllowsUIImportsOnlyForNamedPresentationOwners() throws {
        let modelsURL = Self.packageRoot.appendingPathComponent("Sources/KromoraKit/Models")
        let allowed = Set([
            "ImageCollection.swift",
            "Thumbnails.swift",
            "KromoraWindowAppearanceController.swift",
        ])
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: modelsURL, includingPropertiesForKeys: nil)
        )
        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let source = try String(contentsOf: url, encoding: .utf8)
            let importsUI = source.contains("import AppKit") || source.contains("import SwiftUI")
            if importsUI {
                XCTAssertTrue(
                    allowed.contains(url.lastPathComponent),
                    "UI imports in Models must belong to an explicitly named presentation owner: " + url.path
                )
            }
        }
    }

    /// P1-09 (KRMA-1304): the decode, colour, render, kernel, and analysis closure must name no UI
    /// framework and no AppKit- or UIKit-only image or colour type, so one source compiles for macOS
    /// and iOS. Native conversions belong to `Platform/` or `Presentation/` owners. Comment lines are
    /// skipped so documentation can still name the Mac types it replaced.
    func testProcessingClosureNamesNoUIFrameworkOrNativeImageType() throws {
        let processingFiles = [
            "Models/ImageDecoder.swift",
            "Models/ImageSource.swift",
            "Models/ImageMetadata.swift",
            "Models/RAWDevelopSettings.swift",
            "Models/RAWCapabilities.swift",
            "Models/RenderEngine.swift",
            "Models/RenderEngine+Histogram.swift",
            "Models/RenderEngineResources.swift",
            "Models/RenderPipeline.swift",
            "Models/RenderStageFacade.swift",
            "Models/ExportRasterizer.swift",
            "Models/WorkingSpace.swift",
            "Models/CompletedFrameTexture.swift",
            "Models/ToneCurveFilterCache.swift",
            "Models/LUTFilterCache.swift",
            "Models/CubeLUT.swift",
            "Models/LocalMaskRenderer.swift",
            "Models/LocalMaskRendering.swift",
            "Models/RetouchRenderer.swift",
            "Models/PhotosThumbnailLoader.swift",
            "Support/CIKernelLibrary.swift",
        ]
        let analysisURL = Self.packageRoot.appendingPathComponent("Sources/KromoraKit/Models/PhotoAnalysis")
        let analysisFiles = try XCTUnwrap(
            FileManager.default.enumerator(at: analysisURL, includingPropertiesForKeys: nil)
        ).allObjects.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
            .map { "Models/PhotoAnalysis/" + $0.lastPathComponent }

        let uiImports = ["import AppKit", "import UIKit", "import SwiftUI"]
        let nativeTypes = ["NSImage", "NSBitmapImageRep", "NSColor", "NSScreen", "UIImage", "UIColor",
                           "AppKitRasterDisplay"]
        for relativePath in processingFiles + analysisFiles {
            let url = Self.packageRoot.appendingPathComponent("Sources/KromoraKit/" + relativePath)
            let codeLines = try String(contentsOf: url, encoding: .utf8)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.hasPrefix("//") }
            for line in codeLines {
                for prefix in uiImports {
                    XCTAssertFalse(line.hasPrefix(prefix), "\(relativePath) must not import UI frameworks: \(line)")
                }
                for name in nativeTypes {
                    XCTAssertNil(
                        line.range(of: "\\b\(name)\\b", options: .regularExpression),
                        "\(relativePath) names the native type \(name); convert at a Platform or Presentation owner: \(line)"
                    )
                }
            }
        }
    }

    func testPlatformResponsibilitiesHaveExplicitOwners() throws {
        let expectedMarkers = [
            ("Sources/KromoraKit/Models/ImageCollection.swift", "ImageCollectionPresentationModel"),
            ("Sources/KromoraKit/Models/Thumbnails.swift", "PlatformThumbnailProvider"),
            ("Sources/KromoraKit/Models/PhotosThumbnailLoader.swift", "PhotoKitThumbnailProvider"),
            ("Sources/KromoraKit/Models/KromoraWindowAppearanceController.swift", "AppKitWindowAppearanceController"),
            ("Sources/KromoraKit/Presentation/MaskInteractionPresentationBridge.swift", "extension MaskInteractionState"),
            ("Sources/KromoraKit/Platform/PhotoAssetImageMetadataAdapter.swift", "extension PhotoAsset"),
        ]
        for (relativePath, marker) in expectedMarkers {
            let url = Self.packageRoot.appendingPathComponent(relativePath)
            let source = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(source.contains(marker), relativePath + " should name " + marker)
        }
    }
}
