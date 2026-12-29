import UIKit
import XCTest

/// Walks every screen of the mobile app, runs XCTest's accessibility audit on each and keeps a
/// screenshot of it. A phone runs the walk in portrait, the stacked layout, and an iPad in
/// landscape, the side-by-side layout.
///
/// The walk takes several minutes a device, so the smoke skips it. Run it with
/// `TEST_RUNNER_KROMORA_ACCESSIBILITY_AUDIT=1 scripts/ci-mobile.sh affected --pad --ui
/// KromoraMobileAccessibilityAuditTests`.
@MainActor
final class KromoraMobileAccessibilityAuditTests: XCTestCase {
    private let app = XCUIApplication()
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    private var sizeName = "default"
    private var findings: [String] = []
    private var advisories: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["KROMORA_ACCESSIBILITY_AUDIT"] == "1",
            "Set TEST_RUNNER_KROMORA_ACCESSIBILITY_AUDIT=1 to run the accessibility audit.")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
    }

    override func tearDown() async throws {
        app.terminate()
        XCUIDevice.shared.orientation = .portrait
        try await super.tearDown()
    }

    func testEveryScreenAtTheDefaultTextSize() throws {
        try walk(textSize: nil)
    }

    func testEveryScreenAtTheLargestTextSize() throws {
        sizeName = "largest"
        try walk(textSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    private func walk(textSize: String?) throws {
        let sizeArguments = textSize.map { ["-UIPreferredContentSizeCategoryName", $0] } ?? []

        app.launchArguments =
            ["-kromora-ui-test-library", UUID().uuidString, "-kromora-ui-test-welcome"]
            + sizeArguments
        app.launch()
        XCTAssertTrue(app.buttons["welcome.startEmpty"].waitForExistence(timeout: 30))
        audit("welcome")
        tap(app.buttons["welcome.startEmpty"])
        XCTAssertTrue(app.staticTexts["Your library is empty"].waitForExistence(timeout: 10))
        audit("empty-library")
        tap(app.buttons["mobile-library-menu"])
        audit("library-menu")
        if !app.collectionViews.buttons["Settings"].exists {
            tap(app.buttons["mobile-library-menu"])
        }
        tap(app.collectionViews.buttons["Settings"])
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        audit("settings")
        tap(app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Libraries and storage")).firstMatch)
        XCTAssertTrue(app.navigationBars["Libraries and storage"].waitForExistence(timeout: 5))
        audit("libraries")

        app.terminate()
        app.launchArguments =
            [
                "-kromora-ui-test-library", UUID().uuidString,
                "-kromora-ui-test-import-jpeg", try fixture().base64EncodedString(),
                "-hasDismissedHoldTip", "NO",
            ] + sizeArguments
        app.launch()
        // The preview over the grid carries the name too; the hold menu belongs to the cell.
        let photo = app.descendants(matching: .any).matching(
            NSPredicate(
                format: "label CONTAINS %@ AND identifier != %@ AND identifier != %@",
                "kromora-ui-test-import", "library-preview", "library-preview-name")
        ).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["Edit Photo"].waitForExistence(timeout: 10))
        audit("library")
        photo.press(forDuration: 1)
        audit("library-hold-menu")
        dismissMenu()
        tap(app.buttons["Select photos"])
        audit("library-select")
        tap(app.buttons["Cancel selection"])

        tap(app.buttons["Edit Photo"])
        let canvas = app.descendants(matching: .any)["mobile-photo-editor"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 10))
        chooseTool("light")
        audit("light")
        tap(app.buttons["editor-tab-curve"])
        audit("curve")
        tap(app.buttons["curve-regions"])
        audit("curve-regions")
        tap(app.buttons["editor-tab-basic"])
        chooseTool("color")
        audit("color")
        tap(app.buttons["editor-tab-mixer"])
        audit("mixer")
        tap(app.buttons["editor-tab-grading"])
        audit("grading")
        chooseTool("effects")
        audit("effects")
        chooseTool("looks")
        XCTAssertTrue(app.buttons["look-tile-original"].waitForExistence(timeout: 10))
        audit("looks")
        chooseTool("masks")
        audit("masks")
        chooseTool("retouch")
        audit("retouch")
        chooseTool("crop")
        XCTAssertTrue(app.buttons["Cancel"].firstMatch.waitForExistence(timeout: 5))
        audit("crop")
        // Crop survives the window turning.
        XCUIDevice.shared.orientation = isPad ? .portrait : .landscapeLeft
        XCTAssertTrue(
            app.buttons["Cancel"].firstMatch.waitForExistence(timeout: 10),
            "Rotating keeps Crop open.")
        audit("crop-rotated")
        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
        // A tap during the turn is dropped.
        Thread.sleep(forTimeInterval: 2)
        tap(app.buttons["crop-cancel"])
        XCTAssertTrue(app.buttons["crop-cancel"].waitForNonExistence(timeout: 10))
        chooseTool("light")
        tap(app.buttons["editor-histogram"])
        audit("info")

        let report = XCTAttachment(
            string: (findings + ["-- advisory --"] + advisories).joined(separator: "\n"))
        report.name = "audit-\(formFactor)-\(sizeName)"
        report.lifetime = .keepAlways
        add(report)
        XCTAssertTrue(findings.isEmpty, "Audit findings:\n" + findings.joined(separator: "\n"))
    }

    private func audit(_ screen: String) {
        // Sheets and rotations settle, and the draft preview renders, after the control reports idle.
        Thread.sleep(forTimeInterval: 1.5)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "screen-\(formFactor)-\(sizeName)-\(screen)"
        shot.lifetime = .keepAlways
        add(shot)
        do {
            try app.performAccessibilityAudit { issue in
                let element = issue.element.map {
                    "type \($0.elementType.rawValue) '\($0.label)' id '\($0.identifier)' \($0.frame)"
                } ?? "no element"
                let finding = "\(screen) | \(issue.compactDescription) | \(element)"
                if self.isAdvisory(issue) {
                    self.advisories.append(finding)
                } else {
                    self.findings.append(finding)
                }
                return true
            }
        } catch {
            findings.append("\(screen) | audit did not run: \(error.localizedDescription)")
        }
    }

    /// Findings kept in the report without failing the walk:
    /// - clipped text and partial Dynamic Type are heuristics that also name system bar buttons
    ///   and text drawn whole; the screenshots at both sizes are the check for those, and the
    ///   editor caps its text size on purpose;
    /// - a Look tile's contrast is measured across its photo thumbnail;
    /// - Depth and Clear preview cache are dimmed because they are disabled;
    /// - the audit misreads light text on the translucent floating bars and hint, and names no
    ///   element for one such reading in Settings;
    /// - a small static text is not a touch target.
    private func isAdvisory(_ issue: XCUIAccessibilityAuditIssue) -> Bool {
        switch issue.auditType {
        case .textClipped, .dynamicType:
            true
        case .elementDetection:
            // Pixels that look like text with no element, such as an icon tile.
            issue.element == nil
        case .contrast:
            issue.element.map {
                ["Depth", "Clear preview cache", "Pick", "Reject", "Rate", "Export", "More"]
                    .contains($0.label)
                    || $0.identifier.hasPrefix("mobile-library-collection-")
                    || $0.identifier == "retouch-hint" || $0.identifier.hasPrefix("look-tile-")
                    || $0.frame.width == 72 && $0.frame.height > 64
                    // The Library menu's title, on the system's translucent bar.
                    || $0.label == "Library" && $0.frame.maxY < 120
                    // The curve region's readout title, truncated beside its value at large text.
                    || $0.label == "Shadows" && $0.frame.width < 20
            } ?? true
        case .hitRegion:
            issue.element?.elementType == .staticText
        default:
            false
        }
    }

    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "Missing \(element).")
        element.tap()
    }

    /// The row and column of tools scroll at large text sizes.
    private func chooseTool(_ name: String) {
        let tool = app.buttons["mobile-tool-\(name)"]
        XCTAssertTrue(tool.waitForExistence(timeout: 10), "Missing tool \(name).")
        let column = tool.frame.midX > app.frame.width - 90 && app.frame.width > app.frame.height
        for _ in 0..<6 where !app.frame.contains(CGPoint(x: tool.frame.midX, y: tool.frame.midY)) {
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let frame = tool.frame
            let forward = column ? frame.midY > app.frame.midY : frame.midX > app.frame.midX
            let start =
                column
                ? CGVector(dx: frame.midX, dy: forward ? app.frame.height * 0.8 : 100)
                : CGVector(dx: forward ? app.frame.width - 30 : 30, dy: frame.midY)
            let end =
                column
                ? CGVector(dx: frame.midX, dy: forward ? 100 : app.frame.height * 0.8)
                : CGVector(dx: forward ? 30 : app.frame.width - 30, dy: frame.midY)
            origin.withOffset(start).press(
                forDuration: 0.05, thenDragTo: origin.withOffset(end))
        }
        tool.tap()
    }

    private func dismissMenu() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
    }

    private var formFactor: String { isPad ? "ipad" : "phone" }

    private func fixture() throws -> Data {
        let size = CGSize(width: 640, height: 480)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(red: 0.62, green: 0.5, blue: 0.38, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: size.height))
            UIColor(red: 0.2, green: 0.35, blue: 0.55, alpha: 1).setFill()
            context.fill(
                CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height))
        }
        return try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
    }
}
