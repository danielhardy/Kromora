import SwiftUI
import Synchronization
import UniformTypeIdentifiers
import XCTest

@testable import KromoraKit

/// The platform-neutral contracts behind iPad input: when shortcuts are off, what iPad offers,
/// what a held key means for selection, and what a drop accepts. Runs on the host and in the
/// simulator.
@MainActor
final class PadInputTests: XCTestCase {
    func testTextEntryStaysActiveWhileFocusMovesBetweenFields() {
        let focus = TextEntryFocus()
        let first = NSObject()
        let second = NSObject()
        XCTAssertFalse(focus.isActive)
        focus.began(first)
        focus.began(second)
        focus.ended(first)
        XCTAssertTrue(focus.isActive, "the second field is still being edited")
        focus.ended(second)
        XCTAssertFalse(focus.isActive)
    }

    func testTextEntryOutranksACoveringSheet() {
        XCTAssertNil(KeyboardSuspension(isEnteringText: false, isCovered: false))
        XCTAssertEqual(KeyboardSuspension(isEnteringText: false, isCovered: true), .covered)
        XCTAssertEqual(KeyboardSuspension(isEnteringText: true, isCovered: true), .textEntry)
    }

    func testPadCatalogOmitsOnlyOperationsItDoesNotHave() {
        let omitted = KeyboardShortcutCatalog.all.filter { !KeyboardShortcutCatalog.onPad.contains($0) }
        XCTAssertEqual(omitted.map(\.action), ["Toggle capture information overlay"])
    }

    func testHeldKeysChooseRangeOrAdditiveSelection() {
        let touch = LibraryGridView.touchModifiers
        XCTAssertEqual(touch([], false), [])
        XCTAssertEqual(touch([.shift], false), .shift)
        XCTAssertEqual(touch([.command], false), .command)
        XCTAssertEqual(touch([], true), .command, "selection mode toggles a bare tap")
        XCTAssertEqual(touch([.shift], true), .shift, "Shift still extends in selection mode")
        XCTAssertEqual(touch([.capsLock], false), [])
    }

    // MARK: - Drops

    private func imageProvider(named name: String, bytes: Data) throws -> NSItemProvider {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(name)
        try bytes.write(to: url)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier, visibility: .all
        ) { completion in
            completion(url, false, nil)
            return nil
        }
        return provider
    }

    private func dropDirectory() throws -> URL {
        let directory = try ImageDrop.makeDropDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testDropAcceptsImagesAndFoldersAndNothingElse() throws {
        let text = NSItemProvider(object: "not a photo" as NSString)
        XCTAssertTrue(ImageDrop.plan(for: [text]).isEmpty)
        XCTAssertTrue(ImageDrop.plan(for: []).isEmpty)

        let photo = try imageProvider(named: "a.jpg", bytes: Data([1]))
        let folder = NSItemProvider()
        folder.registerDataRepresentation(
            forTypeIdentifier: UTType.folder.identifier, visibility: .all
        ) { completion in
            completion(Data(), nil)
            return nil
        }
        let plan = ImageDrop.plan(for: [text, photo, folder])
        XCTAssertEqual(plan.images.count, 1)
        XCTAssertNotNil(plan.folder)
    }

    func testDroppedImagesAreCopiedEvenWhenTheyShareAName() async throws {
        let providers = [
            try imageProvider(named: "same.jpg", bytes: Data([1])),
            try imageProvider(named: "same.jpg", bytes: Data([2])),
        ]
        let result = await ImageDrop.receive(providers: providers, into: try dropDirectory())
        XCTAssertEqual(result.failures, [])
        XCTAssertEqual(try result.urls.map { try Data(contentsOf: $0) }, [Data([1]), Data([2])])
    }

    func testAFailedItemIsReportedAndTheRestArrive() async throws {
        let failing = NSItemProvider()
        failing.suggestedName = "broken"
        failing.registerFileRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier, visibility: .all
        ) { completion in
            completion(nil, false, CocoaError(.fileReadNoPermission))
            return nil
        }
        let good = try imageProvider(named: "good.jpg", bytes: Data([3]))
        let result = await ImageDrop.receive(providers: [failing, good], into: try dropDirectory())
        XCTAssertEqual(result.urls.map(\.lastPathComponent), ["good.jpg"])
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(result.failures.first?.hasPrefix("broken: ") == true)
    }

    func testCancellingADropStopsTheLoadAndKeepsNothing() async throws {
        let started = expectation(description: "load started")
        let cancelled = Mutex(false)
        let stalled = NSItemProvider()
        stalled.registerFileRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier, visibility: .all
        ) { completion in
            let progress = Progress(totalUnitCount: 1)
            progress.cancellationHandler = {
                cancelled.withLock { $0 = true }
                completion(nil, false, CocoaError(.userCancelled))
            }
            started.fulfill()
            return progress
        }
        let untouched = try imageProvider(named: "later.jpg", bytes: Data([4]))
        let directory = try dropDirectory()
        let task = Task { await ImageDrop.receive(providers: [stalled, untouched], into: directory) }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result.urls, [])
        XCTAssertTrue(cancelled.withLock { $0 })
    }

    // MARK: - Hardware keys

    #if os(iOS)
        func testOnlySurfaceKeysBecomeRouterInput() {
            XCTAssertEqual(
                KeyInput(usage: .keyboardLeftArrow, modifiers: [.shift, .numericPad], phase: .down),
                KeyInput(.arrow(.left), modifiers: .shift))
            XCTAssertEqual(
                KeyInput(usage: .keyboardBackslash, modifiers: .command, phase: .up),
                KeyInput(.character("\\"), modifiers: .command, phase: .up))
            XCTAssertEqual(
                KeyInput(usage: .keyboardEscape, modifiers: [], phase: .down)?.key, .escape)
            XCTAssertNil(
                KeyInput(usage: .keyboardP, modifiers: [], phase: .down),
                "letters are menu key equivalents, which a text field sees first")
        }
    #endif
}
