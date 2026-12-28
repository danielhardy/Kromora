import UIKit
import XCTest

/// Native launch smoke for the iPhone and iPad Library shell (P1-07, KRMA-1311; the
/// Library itself landed in P2-06, KRMA-1325).
///
/// The suite launches the real `KromoraMobile` app on whichever simulator the destination
/// names and asserts observable shell state: the shared Library grid opens the default
/// library behind the window (an empty library shows the grid's empty state, not a
/// placeholder), the collection list drives the flag filter, selection mode can be
/// entered and cancelled, and rotation/resizing only rearranges the split. It runs on a
/// phone and on an iPad with the same code, branching only where the layout differs (a
/// compact width is a navigation stack, a regular width shows the sidebar beside the
/// detail). The simulator container starts with no library, which is the point: opening
/// creates the default package there and nothing outside the container is touched.
@MainActor
final class KromoraMobileShellSmokeTests: XCTestCase {
    private enum Shell {
        static let emptyStateTitle = "No photos in this library"
        static let importButton = "Import photos…"
        static let collections = ["All Photos", "Picks", "Rejected"]
        static let selectButton = "Select photos"
        static let cancelSelectionButton = "Cancel selection"
        static let doneSelectionButton = "Done selecting"
        static let sortButton = "Sort order"
    }

    private let app = XCUIApplication()
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launch()
    }

    override func tearDown() async throws {
        XCUIDevice.shared.orientation = .portrait
        app.terminate()
        try await super.tearDown()
    }

    func testLaunchOpensTheLibraryGridWithItsEmptyState() throws {
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(
            app.staticTexts[Shell.emptyStateTitle].waitForExistence(timeout: 30),
            "The shell must open the default library into the shared grid; an empty library shows the grid's empty state."
        )
        XCTAssertFalse(app.alerts.firstMatch.exists, "A launch error alert must not cover the library.")

        let importButton = app.buttons[Shell.importButton]
        XCTAssertTrue(importButton.waitForExistence(timeout: 10))
        attachScreenshot(named: "library-empty-\(formFactor)")
    }

    func testCollectionsDriveTheGridFilterAtThisWidth() throws {
        XCTAssertTrue(app.staticTexts[Shell.emptyStateTitle].waitForExistence(timeout: 30))
        XCTAssertFalse(app.alerts.firstMatch.exists, "A launch error alert must not cover the library.")

        if isPad {
            // The system may initially collapse the split-view sidebar.
            let showSidebar = app.buttons["Show Sidebar"]
            if showSidebar.exists { showSidebar.tap() }
            for title in Shell.collections {
                XCTAssertTrue(
                    app.staticTexts[title].waitForExistence(timeout: 5),
                    "\(title) must be listed in the iPad sidebar.")
            }
        } else {
            // A compact width opens on the Library; the collection list is one Back away.
            let back = app.navigationBars.buttons.element(boundBy: 0)
            XCTAssertTrue(
                back.waitForExistence(timeout: 5),
                "A compact width must offer a way back to the list.")
            back.tap()
            for title in Shell.collections {
                XCTAssertTrue(
                    app.staticTexts[title].waitForExistence(timeout: 5),
                    "\(title) must be listed in the collection list.")
            }
            attachScreenshot(named: "collections-\(formFactor)")
        }

        // Selecting a collection retitles the detail: it is a real flag filter now.
        app.staticTexts["Picks"].tap()
        XCTAssertTrue(app.navigationBars["Picks"].waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.staticTexts[Shell.emptyStateTitle].exists,
            "The empty library stays empty under the Picks filter.")
        attachScreenshot(named: "picks-\(formFactor)")
    }

    func testSelectionModeCanBeEnteredAndCancelled() throws {
        XCTAssertTrue(app.staticTexts[Shell.emptyStateTitle].waitForExistence(timeout: 30))
        XCTAssertFalse(app.alerts.firstMatch.exists, "A launch error alert must not intercept selection.")

        let select = app.buttons[Shell.selectButton]
        XCTAssertTrue(select.waitForExistence(timeout: 10), "The shell must offer selection mode.")
        select.tap()

        let cancel = app.buttons[Shell.cancelSelectionButton]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "Selection mode must offer Cancel.")
        // A compact-width navigation bar moves Done into its overflow menu.
        if isPad { XCTAssertTrue(app.buttons[Shell.doneSelectionButton].exists) }
        attachScreenshot(named: "selection-mode-\(formFactor)")

        cancel.tap()
        XCTAssertTrue(
            app.buttons[Shell.selectButton].waitForExistence(timeout: 5),
            "Cancelling selection mode returns to the ordinary toolbar.")
        XCTAssertFalse(app.buttons[Shell.cancelSelectionButton].exists)
    }

    func testSortMenuIsOffered() throws {
        XCTAssertTrue(app.staticTexts[Shell.emptyStateTitle].waitForExistence(timeout: 30))
        XCTAssertFalse(app.alerts.firstMatch.exists, "A launch error alert must not cover the library.")
        XCTAssertTrue(
            app.buttons[Shell.sortButton].waitForExistence(timeout: 10),
            "The detail toolbar must offer the sort/order menu.")
    }

    func testRotationChangesLayoutButNeverTheProcessOrTheLibrary() throws {
        XCTAssertTrue(app.staticTexts[Shell.emptyStateTitle].waitForExistence(timeout: 30))
        XCTAssertFalse(app.alerts.firstMatch.exists, "A launch error alert must not cover the library.")
        let portrait = app.windows.firstMatch.frame
        XCTAssertGreaterThan(portrait.height, portrait.width)

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(
            app.staticTexts[Shell.emptyStateTitle].waitForExistence(timeout: 10),
            "Rotating must keep the Library on screen.")
        let landscape = app.windows.firstMatch.frame
        XCTAssertGreaterThan(
            landscape.width, landscape.height, "The window must follow the device orientation.")
        XCTAssertEqual(
            app.state, .runningForeground, "Rotation must not relaunch or suspend the app.")
        // `XCUIScreenshot` is not rotated in landscape, so this attachment records the state, not the pixels.
        attachScreenshot(named: "library-landscape-\(formFactor)")

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.staticTexts[Shell.emptyStateTitle].waitForExistence(timeout: 10))
        XCTAssertEqual(app.windows.count, 1, "One process has one window.")
    }

    private var formFactor: String { isPad ? "ipad" : "phone" }

    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
