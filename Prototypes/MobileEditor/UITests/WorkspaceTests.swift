import XCTest

@MainActor
final class WorkspaceTests: XCTestCase {
    func testAdaptiveWorkflow() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-fresh-workspace"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let golden = app.buttons["ai-golden-hour-landscape"]
        XCTAssertTrue(golden.waitForExistence(timeout: 10))
        capture("library", app)
        golden.tap()
        XCTAssertTrue(app.buttons["edit"].waitForExistence(timeout: 5))
        let canvas = app.descendants(matching: .any)["photoCanvas"].firstMatch
        XCTAssertTrue(canvas.exists)
        canvas.swipeLeft()
        XCTAssertTrue(app.navigationBars["Morning fog"].exists)
        // The opposite drag is a review action, not the system's full-content pop.
        canvas.swipeRight()
        XCTAssertTrue(app.navigationBars["Golden hour"].exists)
        capture("review", app)
        app.buttons["edit"].tap()

        let value = app.buttons["enterExposure"]
        XCTAssertTrue(value.waitForExistence(timeout: 5))
        value.tap()
        let field = app.textFields["numericExposure"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4) + "1.25")
        app.buttons["Apply"].tap()
        XCTAssertTrue(value.waitForExistence(timeout: 5))
        XCTAssertEqual(value.value as? String, "1.25 EV")
        app.buttons["increaseExposure"].tap()
        XCTAssertEqual(value.value as? String, "1.26 EV")
        app.buttons["Undo"].tap()
        XCTAssertEqual(value.value as? String, "1.25 EV")
        app.buttons["Redo"].tap()
        XCTAssertEqual(value.value as? String, "1.26 EV")
        XCTAssertTrue(app.sliders["exposureSlider"].exists)
        capture("edit-portrait", app)

        canvas.doubleTap()
        XCTAssertTrue((canvas.value as? String)?.hasPrefix("200 percent zoom") == true)
        let zoomBeforeRotation = canvas.value as? String
        app.buttons["compare"].tap()
        XCTAssertEqual(app.buttons["compare"].label, "Show edited")
        app.buttons["compare"].tap()
        XCTAssertEqual(app.buttons["compare"].label, "Show original")

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(value.waitForExistence(timeout: 5))
        XCTAssertEqual(value.value as? String, "1.26 EV")
        XCTAssertTrue(app.navigationBars["Golden hour"].exists)
        XCTAssertEqual(canvas.value as? String, zoomBeforeRotation)
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        capture("edit-landscape", app)

        let sideBySide = app.buttons["compareSideBySide"]
        sideBySide.tap()
        XCTAssertEqual(sideBySide.value as? String, "Side by side")
        capture("compare-landscape", app)
        sideBySide.tap()
        XCTAssertEqual(sideBySide.value as? String, "Edited")

        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertGreaterThan(canvas.frame.width, 400)
            app.buttons["photoMenu"].tap()
            app.buttons["resizePreview"].tap()
            XCTAssertEqual(value.value as? String, "1.26 EV")
            XCTAssertEqual(canvas.value as? String, zoomBeforeRotation)
            XCTAssertLessThanOrEqual(canvas.frame.width, 400)
            capture("ipad-narrow", app)
            app.buttons["photoMenu"].tap()
            app.buttons["resizePreview"].tap()
            XCTAssertGreaterThan(canvas.frame.width, 400)
        }

        XCUIDevice.shared.orientation = .portrait
        app.buttons["zoom"].tap()
        let mask = app.buttons["Mask"]
        XCTAssertTrue(mask.waitForExistence(timeout: 5))
        mask.tap()
        let count = app.staticTexts["strokeCount"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        XCTAssertEqual(count.label, "0 strokes")
        // Choose Pencil-only on either device: a simulated one-finger drag must not paint.
        if UIDevice.current.userInterfaceIdiom == .phone {
            app.buttons["drawingInput"].tap()
            app.buttons["Pencil only"].tap()
        }
        let start = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
        let end = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: end)
        XCTAssertEqual(count.label, "0 strokes")
        app.buttons["drawingInput"].tap()
        app.buttons["Finger + Pencil"].tap()
        start.press(forDuration: 0.1, thenDragTo: end)
        XCTAssertEqual(count.label, "1 stroke")
        canvas.pinch(withScale: 2, velocity: 1)
        XCTAssertEqual(count.label, "1 stroke")
        XCTAssertNotEqual(canvas.value as? String, "100 percent zoom")
        app.buttons["Undo"].tap()
        XCTAssertEqual(count.label, "0 strokes")
        app.buttons["zoom"].tap()
        app.buttons["Add center sample"].tap()
        XCTAssertEqual(count.label, "1 stroke")
        capture("mask", app)

        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["edit"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(golden.waitForExistence(timeout: 5))
        XCTAssertTrue(golden.isSelected)
        golden.tap()
        app.buttons["edit"].tap()
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        XCTAssertEqual(count.label, "1 stroke")
    }

    func testAccessibilitySize() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-fresh-workspace", "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let golden = app.buttons["ai-golden-hour-landscape"]
        XCTAssertTrue(golden.waitForExistence(timeout: 10))
        capture("large-type-library", app)
        golden.tap()
        app.buttons["edit"].tap()
        let value = app.buttons["enterExposure"]
        XCTAssertTrue(value.waitForExistence(timeout: 5))
        XCTAssertEqual(value.label, "Enter exposure")
        XCTAssertEqual(value.value as? String, "0.00 EV")
        capture("large-type-edit", app)
        value.tap()
        XCTAssertTrue(app.textFields["numericExposure"].waitForExistence(timeout: 5))
        capture("large-type-numeric", app)
        app.buttons["Cancel"].tap()
    }

    func testPointerKeyboardRoutes() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "iPad accessory route")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-fresh-workspace"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let golden = app.buttons["ai-golden-hour-landscape"]
        XCTAssertTrue(golden.waitForExistence(timeout: 10))
        golden.hover()
        golden.click()
        XCTAssertTrue(app.buttons["edit"].waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.rightArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(app.navigationBars["Morning fog"].waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.leftArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(
            app.navigationBars["Golden hour"].waitForExistence(timeout: 5),
            "Current navigation bars: \(app.navigationBars.allElementsBoundByIndex.map(\.identifier))"
        )
        app.typeKey("e", modifierFlags: [])
        let value = app.buttons["enterExposure"]
        XCTAssertTrue(value.waitForExistence(timeout: 5))
        app.buttons["increaseExposure"].click()
        XCTAssertEqual(value.value as? String, "0.01 EV")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(value.value as? String, "0.00 EV")
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(value.value as? String, "0.01 EV")
        let canvas = app.descendants(matching: .any)["photoCanvas"].firstMatch
        let comparison = app.buttons["compareSideBySide"]
        app.typeKey("v", modifierFlags: [])
        XCTAssertEqual(comparison.value as? String, "Side by side")
        app.typeKey("v", modifierFlags: [])
        XCTAssertEqual(comparison.value as? String, "Edited")
        app.typeKey("\\", modifierFlags: .command)
        XCTAssertEqual(comparison.value as? String, "Original")
        app.typeKey("\\", modifierFlags: .command)
        XCTAssertEqual(comparison.value as? String, "Edited")
        canvas.doubleClick()
        XCTAssertTrue((canvas.value as? String)?.hasPrefix("200 percent zoom") == true)
        let beforeDrag = canvas.value as? String
        let dragStart = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
        let dragEnd = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        dragStart.click(forDuration: 0.1, thenDragTo: dragEnd)
        XCTAssertNotEqual(canvas.value as? String, beforeDrag)
        let beforeScroll = canvas.value as? String
        canvas.scroll(byDeltaX: 80, deltaY: 120)
        XCTAssertNotEqual(canvas.value as? String, beforeScroll)
        XCTAssertTrue(app.navigationBars["Golden hour"].exists)
        capture("ipad-pointer-keyboard", app)

        value.click()
        let field = app.textFields["numericExposure"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("v")
        app.buttons["Cancel"].click()
        XCTAssertEqual(comparison.value as? String, "Edited")
        XCTAssertEqual(value.value as? String, "0.01 EV")
    }

    private func capture(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
