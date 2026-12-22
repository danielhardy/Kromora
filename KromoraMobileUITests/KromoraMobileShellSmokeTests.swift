import UIKit
import XCTest

/// Native launch smoke for the iPhone and iPad shell (P1-07, KRMA-1311).
///
/// The suite launches the real `KromoraMobile` app on whichever simulator the destination names and
/// asserts observable shell state: the placeholder Library and its disabled Import control, the
/// collection list, and the layout through rotation. It runs on a phone and on an iPad with the same
/// code, so each assertion states what is true on both and branches only where the layout is meant
/// to differ (a compact width is a navigation stack, a regular width shows the sidebar beside the
/// detail).
///
/// The shell opens no library and has no writer (see `KromoraMobileAppDelegate`), so the test needs no
/// fixture, no launch argument and no permission. It reads and writes nothing outside the app's own
/// container. Workflow smoke (import, edit, export) belongs to the features that add those flows.
@MainActor
final class KromoraMobileShellSmokeTests: XCTestCase {
    private enum Shell {
        static let unavailableTitle = "Library Not Available Yet"
        static let importButton = "Import"
        static let collections = ["All Photos", "Picks", "Edited"]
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

    func testLaunchShowsThePlaceholderLibraryAndADisabledImport() throws {
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(
            app.staticTexts[Shell.unavailableTitle].waitForExistence(timeout: 20),
            "The shell must say the Library is not available, not show an empty-but-working grid.")

        let importButton = app.buttons[Shell.importButton]
        XCTAssertTrue(importButton.waitForExistence(timeout: 5))
        XCTAssertFalse(importButton.isEnabled, "No library can be opened on this platform yet.")
        attachScreenshot(named: "shell-portrait-\(formFactor)")
    }

    func testCollectionsAreReachableAtThisWidth() throws {
        XCTAssertTrue(app.staticTexts[Shell.unavailableTitle].waitForExistence(timeout: 20))

        if isPad {
            // A regular width lists the collections beside the detail.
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

        // Selecting a collection changes the detail's title and nothing else: the placeholder, and a
        // disabled Import, remain.
        app.staticTexts["Picks"].tap()
        XCTAssertTrue(app.navigationBars["Picks"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[Shell.unavailableTitle].exists)
        XCTAssertFalse(app.buttons[Shell.importButton].isEnabled)
        attachScreenshot(named: "picks-\(formFactor)")
    }

    func testRotationChangesLayoutButNeverTheProcessOrTheShell() throws {
        XCTAssertTrue(app.staticTexts[Shell.unavailableTitle].waitForExistence(timeout: 20))
        let portrait = app.windows.firstMatch.frame
        XCTAssertGreaterThan(portrait.height, portrait.width)

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(
            app.staticTexts[Shell.unavailableTitle].waitForExistence(timeout: 10),
            "Rotating must keep the shell on screen.")
        let landscape = app.windows.firstMatch.frame
        XCTAssertGreaterThan(
            landscape.width, landscape.height, "The window must follow the device orientation.")
        XCTAssertEqual(
            app.state, .runningForeground, "Rotation must not relaunch or suspend the app.")
        XCTAssertFalse(app.buttons[Shell.importButton].isEnabled)
        // `XCUIScreenshot` is not rotated in landscape, so this attachment records the state, not the pixels.
        attachScreenshot(named: "shell-landscape-\(formFactor)")

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.staticTexts[Shell.unavailableTitle].waitForExistence(timeout: 10))
        XCTAssertEqual(app.windows.count, 1, "One process has one window.")
    }

    private var formFactor: String { isPad ? "ipad" : "iphone" }

    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
