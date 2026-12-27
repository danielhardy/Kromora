#if os(iOS)
    import Foundation
    import XCTest

    @testable import KromoraKit

    /// KRMA-1335: the shipping iOS composition (`AppLaunch`), a generated package and the grid's
    /// open action, which is what the mobile shell calls. The Mac twins of the ownership cases are
    /// in `EditPersistenceIntegrationTests`.
    @MainActor
    final class MobileDocumentOwnershipTests: TempDirectoryTestCase {
        func testSwitchingMidGestureKeepsEachPhotosEditThroughRelaunch() async throws {
            let packageURL = tempDirectory.appendingPathComponent("Ownership.kromoralibrary")
            let session = try PortableLibrarySession(at: packageURL)
            _ = try session.importURLs([
                try Fixtures.writeGradientPNG(
                    width: 32, height: 24, named: "a.png", in: tempDirectory),
                try Fixtures.writeGradientPNG(
                    width: 48, height: 24, named: "b.png", in: tempDirectory),
            ])
            await session.shutdown()

            let (launch, viewModel) = try await openLibrary(at: packageURL)
            XCTAssertTrue(launch.open() === viewModel, "one composition root per launch")
            let idA = try itemID(named: "a", in: viewModel)
            let idB = try itemID(named: "b", in: viewModel)
            try await openPhoto(idA, in: viewModel)

            viewModel.beginUndoGrouping()
            viewModel.updateDocument { $0.adjustments = [.exposure(ev: 0.5)] }
            try await openPhoto(idB, in: viewModel)
            viewModel.endUndoGrouping()

            XCTAssertEqual(viewModel.document, EditDocument(), "A's gesture must not reach B")
            XCTAssertFalse(viewModel.canUndo)
            try await openPhoto(idA, in: viewModel)
            XCTAssertEqual(viewModel.document.adjustments, [.exposure(ev: 0.5)])
            XCTAssertEqual(viewModel.undoDepth, 1, "the gesture is one undo step on A")
            let flushResult = await viewModel.flushPendingWrites()
            XCTAssertEqual(flushResult, .success)
            await viewModel.shutdown()

            let (_, relaunched) = try await openLibrary(at: packageURL)
            try await openPhoto(try itemID(named: "b", in: relaunched), in: relaunched)
            XCTAssertEqual(relaunched.document, EditDocument())
            try await openPhoto(try itemID(named: "a", in: relaunched), in: relaunched)
            try await waitUntil("A's stored edit") {
                relaunched.document.adjustments == [.exposure(ev: 0.5)]
            }
            await relaunched.shutdown()
        }

        func testAdjustmentDialRejectsLateWritesAfterPhotoSwitch() async throws {
            let packageURL = tempDirectory.appendingPathComponent("DialOwnership.kromoralibrary")
            let session = try PortableLibrarySession(at: packageURL)
            _ = try session.importURLs([
                try Fixtures.writeGradientPNG(width: 32, height: 24, named: "dial-a.png", in: tempDirectory),
                try Fixtures.writeGradientPNG(width: 48, height: 24, named: "dial-b.png", in: tempDirectory),
            ])
            await session.shutdown()

            let (_, viewModel) = try await openLibrary(at: packageURL)
            let idA = try itemID(named: "dial-a", in: viewModel)
            let idB = try itemID(named: "dial-b", in: viewModel)
            try await openPhoto(idA, in: viewModel)

            let outgoingControl = AdjustmentValue.light(.exposure, in: viewModel)
            var drag = AdjustmentDrag()
            drag.move(outgoingControl, to: 0.5)
            try await openPhoto(idB, in: viewModel)
            drag.move(outgoingControl, to: 1.5)
            drag.move(AdjustmentValue.light(.exposure, in: viewModel), to: 2)
            drag.end()

            XCTAssertEqual(viewModel.document.light.exposure, 0)
            XCTAssertFalse(viewModel.isPreviewInteractionActive)
            try await openPhoto(idA, in: viewModel)
            XCTAssertEqual(viewModel.document.light.exposure, 0.5)
            XCTAssertEqual(viewModel.undoDepth, 1)
        }

        private func openLibrary(at packageURL: URL) async throws -> (AppLaunch, AppViewModel) {
            let launch = AppLaunch(
                packageURL: packageURL,
                instanceRegistry: LocalLibraryRegistry(
                    rootURL: tempDirectory.appendingPathComponent("registry")))
            let viewModel = launch.open()
            addTeardownBlock { await viewModel.shutdown() }
            await launch.waitForLibraryOpen()
            try await waitUntil("both photos in the grid") { viewModel.collection.items.count == 2 }
            return (launch, viewModel)
        }

        private func itemID(named name: String, in viewModel: AppViewModel) throws -> PhotoAssetID {
            try XCTUnwrap(
                viewModel.collection.items.first { $0.displayName.hasPrefix(name) }
            ).id
        }

        private func openPhoto(_ id: PhotoAssetID, in viewModel: AppViewModel) async throws {
            viewModel.openLibraryImageForEditing(assetID: id)
            try await waitUntil("the opened photo") {
                viewModel.activeSourceReference?.assetID == id && viewModel.sourceImage != nil
                    && viewModel.admissionStoredEditsResolved
            }
        }

        private func waitUntil(
            _ description: String, _ condition: @MainActor () -> Bool
        ) async throws {
            let deadline = Date().addingTimeInterval(20)
            while !condition() {
                if Date() > deadline {
                    struct Timeout: Error { let waitingFor: String }
                    throw Timeout(waitingFor: description)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }
#endif
