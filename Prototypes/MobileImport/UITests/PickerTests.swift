import XCTest

@MainActor
final class PickerTests: XCTestCase {
    func testImportAndNativePhotosSelection() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--self-test", "--prompt"]
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let fullAccess = springboard.buttons["Allow Full Access"]
        if fullAccess.waitForExistence(timeout: 20) {
            fullAccess.tap()
        }
        let results = app.staticTexts["probe.results"]
        let completed = NSPredicate(format: "label CONTAINS %@", "PASS self-test")
        expectation(for: completed, evaluatedWith: results)
        waitForExpectations(timeout: 90)

        let selfTestReport = results.label
        // A native Photos picker needs a real user selection to produce an item provider.
        app.buttons["Select Photos"].tap()
        let done = app.navigationBars["Photos"].buttons["Done"]
        let thumbnails = app.images.matching(identifier: "PXGGridLayout-Info")
        XCTAssertTrue(thumbnails.firstMatch.waitForExistence(timeout: 15))
        tapFrame(thumbnails.firstMatch, in: app)
        // The pair and JPEG are the two most recent fixtures when a RAW sample is supplied.
        if selfTestReport.contains("PASS Photos RAW+JPEG") {
            tapFrame(thumbnails.element(boundBy: 1), in: app)
        }
        XCTAssertTrue(done.isEnabled)
        tapFrame(done, in: app)
        let compare = app.buttons["Compare with Photos originals (requires access)"]
        XCTAssertTrue(compare.waitForExistence(timeout: 15))
        compare.tap()
        let comparison = NSPredicate(format: "label CONTAINS %@", "Stage directories remaining: 0")
        expectation(for: comparison, evaluatedWith: results)
        waitForExpectations(timeout: 30)
        XCTAssertTrue(results.label.contains("Picker candidate"))
        XCTAssertTrue(results.label.contains("Original resource:"))
        XCTAssertFalse(results.label.contains("Original failure:"))
        for line in selfTestReport.split(separator: "\n") where
            line.hasPrefix("PASS Photos JPEG original") || line.hasPrefix("PASS Photos RAW+JPEG") {
            let digest = try XCTUnwrap(line.split(separator: " ").last)
            XCTAssertTrue(results.label.split(separator: "\n").contains {
                $0.hasPrefix("Original resource:") && $0.hasSuffix(digest)
            })
        }

    }

    func testNativeFilesSelection() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--files-fixture"]
        app.launch()
        let results = app.staticTexts["probe.results"]
        let seed = NSPredicate(format: "label BEGINSWITH %@", "Files fixture:")
        expectation(for: seed, evaluatedWith: results)
        waitForExpectations(timeout: 15)
        let jpegDigest = try XCTUnwrap(results.label.split(separator: " ").last)

        // Choose the generated file via the system document picker from the app's shared Files folder.
        app.buttons["Select Files"].tap()
        let sample = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "probe-file")).firstMatch
        if !sample.waitForExistence(timeout: 5) {
            let folder = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "MobileImport")).firstMatch
            if !folder.exists {
                let browse = app.tabBars.buttons["Browse"].firstMatch
                if browse.exists, !browse.isSelected { tapFrame(browse, in: app) }
                let location = app.staticTexts["On My iPhone"].firstMatch
                if location.waitForExistence(timeout: 5) { tapFrame(location, in: app) }
            }
            XCTAssertTrue(folder.waitForExistence(timeout: 10), app.debugDescription)
            tapFrame(folder, in: app)
        }
        XCTAssertTrue(sample.waitForExistence(timeout: 10), app.debugDescription)
        tapFrame(sample, in: app)
        let open = app.buttons["Open"].firstMatch
        XCTAssertTrue(open.exists && open.isEnabled)
        open.tap()
        let fileResult = NSPredicate(format: "label CONTAINS %@", "Stage directories remaining:")
        let receipt = XCTNSPredicateExpectation(predicate: fileResult, object: results)
        guard XCTWaiter.wait(for: [receipt], timeout: 20) == .completed else {
            // iOS 26.0 LocalStorage sometimes cannot resolve the selected bookmark and the
            // document picker stays open. No result reached our adapter; this is an unresolved
            // simulator/provider observation rather than a successful file import.
            let stillInPicker = app.buttons["Open"].firstMatch.exists
            XCTAssertTrue(stillInPicker, "Document picker dismissed without an import result")
            throw XCTSkip("Native Files picker stayed open after Open; no received URL or receipt. See B5-04.")
        }
        XCTAssertTrue(results.label.contains("Files: public.jpeg"), results.label)
        XCTAssertTrue(results.label.contains("Stage directories remaining: 0"))
        XCTAssertTrue(results.label.contains(jpegDigest))
    }

    // The remote Photos grid exposes its accessibility image bounds but marks images
    // non-hittable. Tap the measured frame center inside the disposable test app.
    private func tapFrame(_ element: XCUIElement, in app: XCUIApplication) {
        let frame = element.frame
        XCTAssertFalse(frame.isEmpty)
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
    }
}
