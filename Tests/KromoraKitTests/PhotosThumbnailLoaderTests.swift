import AppKit
import Photos
import XCTest
@testable import KromoraKit

final class PhotosThumbnailLoaderTests: XCTestCase {
    private struct Provider: PhotosThumbnailProviding {
        let result: @Sendable (String) throws -> CGImage
        func thumbnail(for localIdentifier: String) async throws -> CGImage { try result(localIdentifier) }
    }

    /// P1-09: the PhotoKit native-image conversion now lives in `Platform/PhotoKitRasterBridge.swift`.
    /// The macOS arm must keep handing back the same pixel extent PhotoKit delivered.
    func testNativeImageBridgeReturnsTheDeliveredBitmap() throws {
        let raster = Fixtures.placeholderCGImage(width: 6, height: 4)
        let native = NSImage(cgImage: raster, size: NSSize(width: 6, height: 4))
        let bridged = try XCTUnwrap(PhotoKitRasterBridge.cgImage(native))
        XCTAssertEqual(bridged.width, 6)
        XCTAssertEqual(bridged.height, 4)
    }

    func testLoadedWhenProviderReturnsImage() async {
        let loader = PhotosThumbnailLoader(provider: Provider { _ in Fixtures.placeholderCGImage(width: 4, height: 4) })
        guard case .loaded = await loader.load("a") else { return XCTFail("expected loaded") }
    }

    func testMissingIdentifierFailsWithoutCallingProvider() async {
        let loader = PhotosThumbnailLoader(provider: Provider { _ in XCTFail("unexpected call"); throw CancellationError() })
        guard case .failed(.missingIdentifier) = await loader.load(nil) else { return XCTFail("expected failure") }
    }

    func testProviderErrorsMapToFailed() async {
        struct Boom: LocalizedError { var errorDescription: String? { "boom" } }
        let loader = PhotosThumbnailLoader(provider: Provider { _ in throw Boom() })
        guard case .failed(.failed("boom")) = await loader.load("a") else { return XCTFail("expected failed") }
        let unavailable = PhotosThumbnailLoader(provider: Provider { _ in throw PhotosThumbnailFailure.assetUnavailable })
        guard case .failed(.assetUnavailable) = await unavailable.load("a") else { return XCTFail("expected unavailable") }
    }

    func testAccessDeniedIsDistinctAndActionable() async {
        let loader = PhotosThumbnailLoader(provider: Provider { _ in throw PhotosThumbnailFailure.accessDenied })
        guard case .failed(let failure) = await loader.load("a"), failure == .accessDenied else {
            return XCTFail("expected accessDenied")
        }
        XCTAssertTrue(failure.helpText.contains("System Settings"))
    }

    func testMissingAssetUnderLimitedAccessExplainsHowToGrantAccess() {
        let failure = PhotosThumbnailFailure.missingAssetFailure(for: .limited)
        XCTAssertEqual(failure, .limitedAccess)
        XCTAssertTrue(failure.helpText.contains("limited Photos access"))
        XCTAssertTrue(failure.helpText.contains("System Settings"))
        XCTAssertEqual(PhotosThumbnailFailure.missingAssetFailure(for: .authorized), .assetUnavailable)
    }

    @MainActor
    func testModelExposesLoadingLoadedAndFailedStates() async {
        let image = Fixtures.placeholderCGImage(width: 4, height: 4)
        let loaded = PhotosThumbnailModel(
            loader: PhotosThumbnailLoader(provider: Provider { _ in image })
        )
        guard case .loading = loaded.state else { return XCTFail("expected loading") }
        await loaded.load("a")
        guard case .loaded(let loadedImage) = loaded.state else { return XCTFail("expected loaded") }
        XCTAssertTrue(loadedImage === image, "the published raster is the provider's bitmap")

        let failed = PhotosThumbnailModel(
            loader: PhotosThumbnailLoader(provider: Provider { _ in throw PhotosThumbnailFailure.assetUnavailable })
        )
        guard case .loading = failed.state else { return XCTFail("expected loading") }
        await failed.load("a")
        guard case .failed(.assetUnavailable) = failed.state else { return XCTFail("expected failed") }
    }
}
