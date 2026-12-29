import UIKit
import XCTest

/// Native launch smoke for the iPhone and iPad Library shell (P1-07, KRMA-1311; the
/// Library itself landed in P2-06, KRMA-1325).
///
/// The suite launches the real `KromoraMobile` app on whichever simulator the destination
/// names and asserts observable shell state: the shared Library grid opens the default
/// library behind the window (an empty library shows the grid's empty state, not a
/// placeholder), the floating bar drives the flag filter, selection mode can be
/// entered and cancelled, and rotation/resizing only rearranges the Library. It runs on a
/// phone and on an iPad with the same code. The simulator container starts with no library, which is the point: opening
/// creates the default package there and nothing outside the container is touched.
@MainActor
final class KromoraMobileShellSmokeTests: XCTestCase {
    private enum Shell {
        static let emptyStateTitle = "Your library is empty"
        static let importButton = "Import from Photos"
        static let collections = ["allPhotos", "picks", "rejected"]
        static let selectButton = "Select photos"
        static let cancelSelectionButton = "Cancel selection"
        static let doneSelectionButton = "Done selecting"
        static let libraryMenu = "mobile-library-menu"
    }

    private let app = XCUIApplication()
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        // The first-run welcome is tested in the workflow suite.
        app.launchArguments = ["-hasSeenWelcome", "YES"]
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

    /// The filters, Select and search belong to a library with photos, so these tests relaunch
    /// into a throwaway library holding one.
    private func launchWithOnePhoto() throws {
        app.terminate()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48)).image {
            UIColor.systemTeal.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        XCTAssertTrue(app.buttons[Shell.selectButton].waitForExistence(timeout: 30))
    }

    func testCollectionsDriveTheGridFilterAtThisWidth() throws {
        try launchWithOnePhoto()
        XCTAssertFalse(app.alerts.firstMatch.exists, "A launch error alert must not cover the library.")

        for title in Shell.collections {
            XCTAssertTrue(
                app.buttons["mobile-library-collection-\(title)"].waitForExistence(timeout: 5),
                "\(title) must be offered in the floating bar.")
        }

        // Selecting a collection is a real flag filter, with its own empty message.
        let picks = app.buttons["mobile-library-collection-picks"]
        picks.tap()
        XCTAssertTrue(app.staticTexts["No picks yet"].waitForExistence(timeout: 5))
        XCTAssertTrue(picks.isSelected)
        app.buttons["mobile-library-collection-rejected"].tap()
        XCTAssertTrue(app.staticTexts["Nothing rejected"].waitForExistence(timeout: 5))
        app.buttons["Show All Photos"].tap()
        XCTAssertTrue(app.staticTexts["Nothing rejected"].waitForNonExistence(timeout: 5))
        picks.tap()
        attachScreenshot(named: "picks-\(formFactor)")
    }

    func testSelectionModeCanBeEnteredAndCancelled() throws {
        try launchWithOnePhoto()
        XCTAssertFalse(app.alerts.firstMatch.exists, "A launch error alert must not intercept selection.")

        let select = app.buttons[Shell.selectButton]
        XCTAssertTrue(select.waitForExistence(timeout: 10), "The shell must offer selection mode.")
        select.tap()

        let cancel = app.buttons[Shell.cancelSelectionButton]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "Selection mode must offer Cancel.")
        let done = app.buttons[Shell.doneSelectionButton]
        XCTAssertTrue(done.isHittable, "Done must be in the bar, not behind a menu.")
        attachScreenshot(named: "selection-mode-\(formFactor)")

        cancel.tap()
        XCTAssertTrue(
            app.buttons[Shell.selectButton].waitForExistence(timeout: 5),
            "Cancelling selection mode returns to the ordinary toolbar.")
        app.buttons[Shell.selectButton].tap()
        done.tap()
        XCTAssertTrue(app.buttons[Shell.selectButton].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons[Shell.cancelSelectionButton].exists)
    }

    func testSearchOpensFromTheTopBarWithFilters() throws {
        try launchWithOnePhoto()
        app.buttons["Search"].tap()
        let field = app.textFields["Search photos"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Search offers a field.")
        attachScreenshot(named: "search-\(formFactor)")
        app.buttons["Filters"].tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5), "Filters open from search.")
        attachScreenshot(named: "filters-\(formFactor)")
        app.buttons["Done"].tap()
        app.buttons["Close search"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
    }

    func testLibraryMenuOffersLibrariesSortAndSettings() throws {
        XCTAssertTrue(app.staticTexts[Shell.emptyStateTitle].waitForExistence(timeout: 30))
        XCTAssertFalse(app.alerts.firstMatch.exists, "A launch error alert must not cover the library.")
        let menu = app.buttons[Shell.libraryMenu]
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "The title offers the Library menu.")
        menu.tap()
        for name in ["Manage Libraries", "Settings"] {
            XCTAssertTrue(app.buttons[name].waitForExistence(timeout: 5), "Missing \(name).")
        }
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Sort by"))
                .firstMatch.exists, "Sort by is in the menu.")
        attachScreenshot(named: "library-menu-\(formFactor)")
        app.collectionViews.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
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
        // One scene. On iPad, UIKit also adds its input window behind the first responder that
        // takes hardware arrow keys (`KeyboardPressView`); an iPhone without a keyboard has none.
        XCTAssertEqual(app.windows.count, isPad ? 2 : 1, "One process has one window.")
    }

    private var formFactor: String { isPad ? "ipad" : "phone" }

    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
