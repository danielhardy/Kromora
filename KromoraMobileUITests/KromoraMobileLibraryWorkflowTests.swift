import UIKit
import XCTest

/// Imports, culls and relaunches the real app against a throwaway library. The launch argument
/// stands in for the system Files picker; import, grid actions and persistence are the app's own.
@MainActor
final class KromoraMobileLibraryWorkflowTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        app.terminate()
        try await super.tearDown()
    }

    func testFilesImportCullingAndRelaunch() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48))
        let image = renderer.image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        let library = ["-kromora-ui-test-library", UUID().uuidString]

        app.launchArguments =
            library + ["-kromora-ui-test-import-jpeg", jpeg.base64EncodedString()]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import"])
        XCTAssertTrue(
            photo.waitForExistence(timeout: 30),
            "Files import should add the generated fixture to the library.")
        XCTAssertFalse(app.alerts.firstMatch.exists, "Import must not present an error alert.")

        choose("Pick", from: "Flag", on: photo)
        choose("4 Stars", from: "Rating", on: photo)
        let culled = gridElement(
            containing: ["kromora-ui-test-import", "rated 4 of 5", "picked"])
        XCTAssertTrue(
            culled.waitForExistence(timeout: 10),
            "The grid item should expose its rating and pick flag after culling.")

        // Relaunch without the fixture, so only the library can supply the photo.
        app.terminate()
        app.launchArguments = library
        app.launch()
        XCTAssertTrue(
            culled.waitForExistence(timeout: 30),
            "The imported photo and its culling state must survive relaunch.")
        XCTAssertFalse(app.alerts.firstMatch.exists, "Relaunch must not present an error alert.")
    }

    func testLibraryReviewEditAndBackRestoresSelection() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48))
        let image = renderer.image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()

        let photo = gridElement(containing: ["kromora-ui-test-import"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        photo.tap()
        let edit = app.buttons["Edit Photo"]
        XCTAssertTrue(
            edit.waitForExistence(timeout: 10),
            "Opening a photo enters Review and exposes the Edit action.")
        edit.tap()
        XCTAssertTrue(
            app.buttons["Inspect"].waitForExistence(timeout: 10),
            "Review hands off to Edit without opening another document.")

        let back = app.buttons["Library"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(
            photo.waitForExistence(timeout: 10),
            "Returning from Edit restores the selected photo in the Library.")
    }

    private func gridElement(containing fragments: [String]) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSCompoundPredicate(
                andPredicateWithSubpredicates: fragments.map {
                    NSPredicate(format: "label CONTAINS %@", $0)
                })
        ).firstMatch
    }

    private func choose(_ action: String, from menu: String, on photo: XCUIElement) {
        photo.press(forDuration: 1)
        let menuButton = app.buttons[menu]
        XCTAssertTrue(menuButton.waitForExistence(timeout: 5), "Missing context menu \(menu)")
        menuButton.tap()
        // The culling bar has its own Pick button, so look only inside the presented menu.
        let actionButton = app.collectionViews.buttons[action]
        XCTAssertTrue(actionButton.waitForExistence(timeout: 5), "Missing action \(action)")
        actionButton.tap()
    }
}
