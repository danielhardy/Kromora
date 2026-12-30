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
        // An earlier run can leave a simulator turned, and these tests expect the stacked layout.
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() async throws {
        XCUIDevice.shared.orientation = .portrait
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

        choose("Pick", on: photo)
        choose("4 Stars", on: photo)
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

    func testWelcomeEmptyLibrarySamplesAndSettings() throws {
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString, "-kromora-ui-test-welcome",
        ]
        app.launch()
        let startEmpty = app.buttons["welcome.startEmpty"]
        XCTAssertTrue(startEmpty.waitForExistence(timeout: 30), "A fresh install is welcomed.")
        for choice in ["welcome.photos", "welcome.files", "welcome.samples"] {
            XCTAssertTrue(app.buttons[choice].isEnabled, "Missing \(choice).")
        }
        attachScreenshot("welcome")

        startEmpty.tap()
        XCTAssertTrue(app.staticTexts["Your library is empty"].waitForExistence(timeout: 10))
        for name in ["Import from Photos", "From Files", "Card or Drive"] {
            XCTAssertTrue(app.buttons[name].isHittable, "Missing \(name).")
        }
        attachScreenshot("empty-library")

        app.buttons["Try 3 sample photos"].tap()
        XCTAssertTrue(
            gridElement(containing: ["DSC01979"]).waitForExistence(timeout: 60),
            "The samples should arrive in the grid.")
        let tip = app.staticTexts["Hold a photo to rate, pick or reject it."]
        XCTAssertTrue(tip.waitForExistence(timeout: 10))
        attachScreenshot("first-photos")
        app.buttons["Dismiss tip"].tap()
        XCTAssertTrue(tip.waitForNonExistence(timeout: 5))

        app.buttons["mobile-library-menu"].tap()
        app.collectionViews.buttons["Settings"].tap()
        let pencil = app.switches["Draw with Apple Pencil only"]
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        attachScreenshot("settings")

        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Libraries and storage"))
            .firstMatch.tap()
        let clear = app.buttons["Clear preview cache"]
        XCTAssertTrue(app.navigationBars["Libraries and storage"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Export this library"].waitForExistence(timeout: 5))
        attachScreenshot("libraries")
        if !clear.isHittable { app.swipeUp() }
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        if clear.isEnabled { clear.tap() }
        app.navigationBars["Libraries and storage"].buttons.element(boundBy: 0).tap()

        let report = app.buttons["Diagnostic report"]
        if !report.isHittable { app.swipeUp() }
        XCTAssertTrue(report.waitForExistence(timeout: 5))
        report.tap()
        XCTAssertTrue(
            app.staticTexts["diagnostic-report-text"].waitForExistence(timeout: 10),
            "The report is shown before it can be shared.")
        XCTAssertTrue(app.buttons["Share report"].isEnabled)
        attachScreenshot("diagnostic report")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))

        if !pencil.isHittable { app.swipeUp() }
        XCTAssertTrue(pencil.waitForExistence(timeout: 5), "Pencil only is a setting.")
        let again = app.buttons["Show welcome again"]
        if !again.isHittable { app.swipeUp() }
        again.tap()
        XCTAssertTrue(startEmpty.waitForExistence(timeout: 10), "Settings replays the welcome.")
        startEmpty.tap()
        XCTAssertTrue(
            gridElement(containing: ["DSC01979"]).waitForExistence(timeout: 10),
            "Clearing the cache and replaying the welcome keep the photos.")
    }

    func testImportCullEditUndoRedoSwitchRelaunchCompareAndExport() throws {
        let library = ["-kromora-ui-test-library", UUID().uuidString]
        // Muted colors leave headroom, so a brighter export is measurable. The first fixture's
        // green channel is 0.3, or 77 of 255.
        let firstJPEG = try fixtureJPEG(color: UIColor(red: 0.2, green: 0.3, blue: 0.4, alpha: 1))
        let secondJPEG = try fixtureJPEG(color: UIColor(red: 0.5, green: 0.3, blue: 0.2, alpha: 1))

        app.launchArguments =
            library + [
                "-kromora-ui-test-import-jpeg", firstJPEG.base64EncodedString(),
                "-kromora-ui-test-import-jpeg", secondJPEG.base64EncodedString(),
            ]
        app.launch()
        let firstPhoto = gridElement(containing: ["kromora-ui-test-import-1"])
        XCTAssertTrue(firstPhoto.waitForExistence(timeout: 30), "First fixture should import.")
        choose("Pick", on: firstPhoto)
        choose("4 Stars", on: firstPhoto)

        let firstGridItem = gridElement(containing: ["rated 4 of 5", "picked"])
        XCTAssertTrue(
            firstGridItem.waitForExistence(timeout: 10), "Culling state should remain visible.")
        firstGridItem.tap()
        assertPreviewShows("kromora-ui-test-import-1")
        openPhotoInEditor()
        let initialState = try XCTUnwrap(element("mobile-photo-editor").value as? String)
        XCTAssertTrue(
            initialState.contains("asset "), "The editor exposes the selected asset identity.")
        XCTAssertEqual(value(after: "revision ", in: initialState), "0", "Nothing is edited yet.")
        XCTAssertEqual(value(after: "exposure ", in: initialState), "0.0")
        let firstAsset = try XCTUnwrap(value(after: "asset ", in: initialState))

        let initialEditorState = try XCTUnwrap(element("mobile-photo-editor").value as? String)
        XCTAssertFalse(app.buttons["mobile-edit-undo"].isEnabled)
        XCTAssertFalse(app.buttons["mobile-edit-redo"].isEnabled)
        attachEditorScreenshot(named: "KRMA-1463 Light stacked editor")
        chooseTool("Color")
        XCTAssertEqual(
            element("mobile-photo-editor").value as? String, initialEditorState,
            "Changing tools must preserve the photo and its edit state.")
        attachEditorScreenshot(named: "KRMA-1463 Color stacked editor")
        chooseTool("Light")
        let exposure = app.buttons["editor-value-light.exposure"]
        XCTAssertTrue(exposure.waitForExistence(timeout: 10))
        exposure.tap()
        let exposureField = app.textFields["Exposure"].firstMatch
        XCTAssertTrue(exposureField.waitForExistence(timeout: 5))
        exposureField.typeText("1.25")
        app.buttons["Done"].tap()
        wait(
            for: NSPredicate(format: "value == %@", "+1.25"), on: exposure,
            "The dial's exact value entry commits an edit.")
        let canvas = element("mobile-photo-editor")
        wait(
            for: NSPredicate(format: "value != %@", initialEditorState), on: canvas,
            "The edit must update the active asset's value.")
        let editedState = try XCTUnwrap(canvas.value as? String)
        XCTAssertTrue(editedState.contains(firstAsset))
        let editedRevision = try XCTUnwrap(value(after: "revision ", in: editedState))
        let editedExposure = try XCTUnwrap(value(after: "exposure ", in: editedState))
        XCTAssertNotEqual(editedExposure, "0.0", "Exposure must differ from its neutral value.")
        XCTAssertNotEqual(editedRevision, "0", "An edit advances the revision.")

        let undo = app.buttons["mobile-edit-undo"]
        wait(for: NSPredicate(format: "isEnabled == true"), on: undo, "An edit enables Undo.")
        undo.tap()
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "exposure 0.0,"), on: canvas,
            "Undo restores neutral exposure.")
        let undoneState = try XCTUnwrap(canvas.value as? String)
        XCTAssertTrue(undoneState.contains(firstAsset))
        XCTAssertNotEqual(value(after: "revision ", in: undoneState), editedRevision)

        let redo = app.buttons["mobile-edit-redo"]
        XCTAssertTrue(redo.isEnabled, "Undo enables Redo.")
        redo.tap()
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "exposure \(editedExposure),"),
            on: canvas, "Redo restores the edit.")
        let redoneState = try XCTUnwrap(canvas.value as? String)
        XCTAssertTrue(redoneState.contains(firstAsset))
        let redoneRevision = try XCTUnwrap(value(after: "revision ", in: redoneState))
        XCTAssertNotEqual(redoneRevision, value(after: "revision ", in: undoneState))

        let libraryButton = app.buttons["Library"]
        XCTAssertTrue(libraryButton.waitForExistence(timeout: 5))
        libraryButton.tap()
        openPhotoInEditor(firstGridItem)
        let secondCanvas = element("mobile-photo-editor")
        secondCanvas.swipeLeft()
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "exposure 0.0,"), on: secondCanvas,
            "Switching assets loads its own edit document.")
        let secondState = try XCTUnwrap(secondCanvas.value as? String)
        XCTAssertFalse(secondState.contains(firstAsset), "Asset switching changes identity.")
        XCTAssertEqual(
            value(after: "revision ", in: secondState), "0",
            "The untouched asset starts at revision zero.")
        XCTAssertEqual(value(after: "saved edit ", in: secondState), "0")
        secondCanvas.swipeRight()
        wait(
            for: NSPredicate(format: "value CONTAINS %@", firstAsset), on: secondCanvas,
            "Switching back restores the first asset.")
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "exposure \(editedExposure),"),
            on: secondCanvas, "Switching back restores its committed edit.")
        wait(
            for: NSPredicate(format: "NOT value CONTAINS %@", "saved edit 0,"), on: secondCanvas,
            "The edit reaches the package.")
        let switchedBackState = try XCTUnwrap(secondCanvas.value as? String)
        XCTAssertEqual(
            value(after: "revision ", in: switchedBackState), redoneRevision,
            "Switching assets must not create a revision.")
        let savedEdit = try XCTUnwrap(value(after: "saved edit ", in: switchedBackState))

        app.terminate()
        app.launchArguments = library
        app.launch()
        let persisted = gridElement(
            containing: ["kromora-ui-test-import-1", "rated 4 of 5", "picked"])
        XCTAssertTrue(persisted.waitForExistence(timeout: 30), "Culling state survives relaunch.")
        persisted.tap()
        assertPreviewShows("kromora-ui-test-import-1")
        XCTAssertFalse(app.alerts.firstMatch.exists, "Relaunch must not present an error alert.")
        openPhotoInEditor()
        let reopenedEditor = element("mobile-photo-editor")
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "saved edit \(savedEdit),"),
            on: reopenedEditor, "Relaunch restores the same saved revision.")
        let relaunchedState = try XCTUnwrap(reopenedEditor.value as? String)
        XCTAssertEqual(value(after: "asset ", in: relaunchedState), firstAsset)
        XCTAssertEqual(value(after: "exposure ", in: relaunchedState), editedExposure)
        let relaunchedRevision = try XCTUnwrap(value(after: "revision ", in: relaunchedState))
        XCTAssertTrue(
            app.buttons["mobile-editor-compare"].exists, "Compare is available in the editor.")
        chooseShareAction("Export Photo")
        let prepare = app.buttons["Prepare"]
        XCTAssertTrue(prepare.waitForExistence(timeout: 10))
        prepare.tap()
        XCTAssertTrue(app.navigationBars["Export Ready"].waitForExistence(timeout: 30))
        let reopenedOutput = element("mobile-export-reopened-image")
        XCTAssertTrue(reopenedOutput.waitForExistence(timeout: 10))
        let output = try XCTUnwrap(reopenedOutput.value as? String)
        XCTContext.runActivity(named: "Reopened export: \(output)") { _ in }
        XCTAssertTrue(
            output.hasPrefix("640 × 480 pixels, "),
            "The staged export must reopen at the source's full resolution: \(output)")
        let green = try XCTUnwrap(value(after: "green ", in: output).flatMap(Int.init))
        XCTAssertGreaterThan(green, 85, "The exposure edit must be in the exported pixels.")
        XCTAssertEqual(value(after: "asset ", in: output), firstAsset)
        XCTAssertEqual(value(after: "revision ", in: output), relaunchedRevision)
        XCTAssertFalse(
            app.alerts.firstMatch.exists, "The workflow must not present an error alert.")
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The spread between the strongest and weakest channel at the middle of an element.
    private func centerChroma(of element: XCUIElement) throws -> Int {
        let image = try XCTUnwrap(element.screenshot().image.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(
                CGContext(
                    data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                    bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let middle = CGRect(
                x: image.width / 2, y: image.height / 2, width: 1, height: 1)
            context.draw(
                try XCTUnwrap(image.cropping(to: middle)),
                in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let channels = pixel.prefix(3).map(Int.init)
        return (channels.max() ?? 0) - (channels.min() ?? 0)
    }

    private func fixtureJPEG(color: UIColor) throws -> Data {
        let size = CGSize(width: 640, height: 480)
        // Scale 1 keeps the fixture 640 × 480 pixels on every device.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return try XCTUnwrap(image.jpegData(compressionQuality: 0.95))
    }

    private func value(after marker: String, in text: String) -> String? {
        guard let range = text.range(of: marker) else { return nil }
        return text[range.upperBound...].split(separator: ",", maxSplits: 1).first.map(String.init)
    }

    func testLongPressOnThePhotoShowsTheOriginalUntilRelease() throws {
        let jpeg = try fixtureJPEG(color: .systemTeal)
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        photo.tap()
        openPhotoInEditor()
        let canvas = element("mobile-photo-editor")
        wait(for: NSPredicate(format: "value CONTAINS %@", ", Edited, "), on: canvas, "Edit opens.")

        canvas.press(forDuration: 1.2)
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "original holds 0,"), on: canvas,
            "An unedited photo has no Original to hold.")

        let exposure = app.buttons["editor-value-light.exposure"]
        XCTAssertTrue(exposure.waitForExistence(timeout: 10))
        exposure.tap()
        let exposureField = app.textFields["Exposure"].firstMatch
        XCTAssertTrue(exposureField.waitForExistence(timeout: 5))
        exposureField.typeText("1.25")
        app.buttons["Done"].tap()
        wait(
            for: NSPredicate(format: "NOT value CONTAINS %@", "revision 0,"), on: canvas,
            "The exposure entry edits the photo.")
        let edited = try XCTUnwrap(canvas.value as? String)
        // The press blocks this thread, so the app counts the holds that showed the Original.
        canvas.press(forDuration: 1.2)
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "original holds 1,"), on: canvas,
            "A long press shows the Original.")
        wait(
            for: NSPredicate(format: "value CONTAINS %@", ", Edited, "), on: canvas,
            "Lifting the finger restores the edit.")
        XCTAssertEqual(
            value(after: "revision ", in: try XCTUnwrap(canvas.value as? String)),
            value(after: "revision ", in: edited), "A hold changes no edit.")
    }

    func testLibraryPreviewEditAndBackRestoresSelection() throws {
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
        assertPreviewShows("kromora-ui-test-import")
        attachScreenshot(named: "library-preview")

        app.buttons["Show Full Grid"].tap()
        XCTAssertTrue(element("library-preview").waitForNonExistence(timeout: 5))
        attachScreenshot(named: "library-full-grid")
        app.buttons["Show Preview"].tap()
        assertPreviewShows("kromora-ui-test-import")

        photo.press(forDuration: 1)
        XCTAssertTrue(app.collectionViews.buttons["Edit"].waitForExistence(timeout: 5))
        attachScreenshot(named: "library-hold-menu")
        app.collectionViews.buttons["Info"].tap()
        XCTAssertTrue(
            element("review-photo-information").waitForExistence(timeout: 10),
            "Info presents metadata and the current histogram state.")
        XCTAssertTrue(
            element("Current photo color histogram").waitForExistence(timeout: 10),
            "Opening Information computes the histogram of the current photo.")
        app.buttons["info-close"].tap()
        XCTAssertTrue(
            photo.waitForExistence(timeout: 10), "Closing Info returns to the Library.")

        openPhotoInEditor()
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["mobile-tool-light"].waitForExistence(timeout: 10))
        attachScreenshot(named: "workspace-edit-landscape-light")
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertTrue(app.buttons["mobile-filmstrip-0"].waitForExistence(timeout: 5))
            let compare = app.buttons["mobile-editor-compare"]
            compare.press(forDuration: 1.2)
            let split = app.buttons["Side by Side"]
            XCTAssertTrue(split.waitForExistence(timeout: 5), "A wide editor offers Side by Side.")
            split.tap()
            wait(
                for: NSPredicate(format: "value CONTAINS %@", "side by side"),
                on: element("mobile-photo-editor"),
                "The editor presents Original and Edited together.")
            attachScreenshot(named: "workspace-edit-side-by-side")
            compare.tap()
            wait(
                for: NSPredicate(format: "value CONTAINS %@", ", Edited, "),
                on: element("mobile-photo-editor"),
                "A tap on compare returns to the single edited photo.")
        }

        app.buttons["Library"].tap()
        XCTAssertTrue(
            photo.waitForExistence(timeout: 10),
            "Returning from Edit restores the selected photo in the Library.")
        XCTAssertTrue(photo.isSelected)
        assertPreviewShows("kromora-ui-test-import")
        attachScreenshot(named: "library-preview-landscape")
    }

    func testDoubleTapOpensEditAndHoldingThePreviewShowsPhotoActions() throws {
        let first = try fixtureJPEG(color: .systemTeal)
        let second = try fixtureJPEG(color: .systemOrange)
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", first.base64EncodedString(),
            "-kromora-ui-test-import-jpeg", second.base64EncodedString(),
        ]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import-2"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))

        photo.doubleTap()
        XCTAssertTrue(
            element("mobile-photo-editor").waitForExistence(timeout: 10),
            "A double tap opens Edit.")
        app.buttons["Library"].tap()
        XCTAssertTrue(photo.waitForExistence(timeout: 10))
        XCTAssertTrue(photo.isSelected, "The double-tapped photo is the one that opened.")
        assertPreviewShows("kromora-ui-test-import-2")

        let preview = element("library-preview")
        preview.press(forDuration: 1)
        for action in ["1 Star", "Pick", "Reject", "Info", "Edit", "Copy Edits…", "Share…"] {
            XCTAssertTrue(
                app.collectionViews.buttons[action].waitForExistence(timeout: 5),
                "The preview's hold menu is missing \(action).")
        }
        attachScreenshot(named: "library-preview-hold-menu")
        app.collectionViews.buttons["Pick"].tap()
        XCTAssertTrue(
            gridElement(containing: ["kromora-ui-test-import-2", "picked"])
                .waitForExistence(timeout: 10),
            "The action applies to the previewed photo.")

        app.buttons["Select photos"].tap()
        photo.doubleTap()
        XCTAssertTrue(app.buttons["Done selecting"].exists)
        XCTAssertFalse(
            element("mobile-photo-editor").waitForExistence(timeout: 3),
            "In selection mode, two quick taps only toggle selection.")
    }

    func testEditorHistogramOpensInformationWithHistoryAndVirtualCopies() throws {
        let jpeg = try fixtureJPEG(color: .systemTeal)
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        photo.tap()
        openPhotoInEditor()

        let histogram = app.buttons["editor-histogram"]
        XCTAssertTrue(histogram.waitForExistence(timeout: 10), "The top bar holds the histogram.")
        attachScreenshot(named: "info-editor-header")
        histogram.tap()
        let information = app.descendants(matching: .any)["review-photo-information"]
        XCTAssertTrue(information.waitForExistence(timeout: 5))
        XCTAssertTrue(element("Current photo color histogram").waitForExistence(timeout: 10))
        attachScreenshot(named: "info-sheet")

        app.buttons["info-edit-history"].tap()
        XCTAssertTrue(app.textFields["Snapshot name"].waitForExistence(timeout: 5))
        app.buttons["info-edit-history"].tap()
        app.buttons["info-virtual-copies"].tap()
        XCTAssertTrue(app.buttons["Create Virtual Copy"].waitForExistence(timeout: 5))
        app.buttons["info-close"].tap()
        XCTAssertTrue(histogram.waitForExistence(timeout: 5))

        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(histogram.waitForExistence(timeout: 10))
        histogram.tap()
        XCTAssertTrue(information.waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.buttons["mobile-tool-light"].isHittable,
            "Side by side, information takes the panel and leaves the tools.")
        attachScreenshot(named: "info-panel-sideways")
        app.buttons["info-close"].tap()

        chooseTool("Crop")
        XCTAssertFalse(histogram.exists, "Crop has no histogram.")
    }

    func testCropDoneAndCancelUseExplicitWorkspaceActions() throws {
        let size = CGSize(width: 640, height: 480)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemCyan.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            // Marks the top left, so the attached screenshots show orientation and registration.
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        openPhotoInEditor(gridElement(containing: ["kromora-ui-test-import"]))
        chooseTool("Crop")
        XCTAssertTrue(element("mobile-crop-workspace").waitForExistence(timeout: 10))
        XCTAssertTrue(element("mobile-crop-overlay").exists)
        attachScreenshot(named: "crop-entry")
        let frame = element("mobile-crop-overlay")
        XCTAssertEqual(frame.label, "Crop frame")
        let fullFrame = try XCTUnwrap(frame.value as? String)
        for button in ["crop-cancel", "crop-reset", "crop-done"] {
            XCTAssertTrue(app.buttons[button].isHittable, "\(button) stays on screen.")
            XCTAssertGreaterThanOrEqual(app.buttons[button].frame.height, 44)
        }

        // Ratios, rotate, flip and perspective share the screen with the straighten dial.
        app.buttons["crop-ratio-1:1"].tap()
        wait(
            for: NSPredicate(format: "value != %@", fullFrame), on: frame,
            "A square ratio reframes the photo.")
        let rotate = app.buttons["Rotate 90 degrees clockwise"]
        XCTAssertGreaterThanOrEqual(rotate.frame.width, 44)
        rotate.tap()
        app.buttons["Flip horizontal"].tap()
        app.buttons["crop-item-vertical"].tap()
        XCTAssertTrue(element("editor-value-crop.vertical").waitForExistence(timeout: 5))
        attachScreenshot(named: "crop-rotated")
        app.buttons["crop-cancel"].tap()
        XCTAssertTrue(app.buttons["Crop"].waitForExistence(timeout: 10))
        let undo = app.buttons["mobile-edit-undo"]
        XCTAssertFalse(undo.isEnabled, "Cancel leaves nothing to undo.")

        chooseTool("Crop")
        XCTAssertTrue(element("mobile-crop-workspace").waitForExistence(timeout: 10))
        XCTAssertEqual(frame.value as? String, fullFrame, "Cancel restored the starting crop.")
        app.buttons["crop-ratio-1:1"].tap()
        app.buttons["crop-done"].tap()
        XCTAssertTrue(app.buttons["Crop"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        wait(for: NSPredicate(format: "isEnabled == true"), on: undo, "Done applies the crop.")
        undo.tap()
        wait(for: NSPredicate(format: "isEnabled == false"), on: undo, "Done was one undo step.")
    }

    func testAutoActionExposesAccessibleRunningAndCancelStates() throws {
        let size = CGSize(width: 64, height: 48)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        openPhotoInEditor(gridElement(containing: ["kromora-ui-test-import"]))

        let auto = app.buttons["mobile-auto-adjustment"]
        XCTAssertTrue(auto.waitForExistence(timeout: 10))
        XCTAssertEqual(auto.label, "Auto photo adjustment")
        XCTAssertTrue(auto.isEnabled)
        auto.tap()

        // A fast run can finish before the Cancel label is seen, and its notice does not stay, so
        // wait for whichever comes first.
        let feedback = app.descendants(matching: .any)["mobile-auto-feedback"]
        let deadline = Date(timeIntervalSinceNow: 10)
        while auto.label != "Cancel Auto adjustment", !feedback.exists, Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        if auto.label == "Cancel Auto adjustment" {
            XCTAssertTrue(app.descendants(matching: .any)["mobile-auto-progress"].exists)
            auto.tap()
        }
        XCTAssertTrue(
            feedback.waitForExistence(timeout: 2),
            "A finished or cancelled Auto run must say how it ended.")
        XCTAssertEqual(auto.label, "Auto photo adjustment")
        XCTAssertTrue(feedback.waitForNonExistence(timeout: 10), "A result leaves on its own.")
        XCTAssertTrue(auto.isEnabled)
    }

    /// Painting works as soon as Retouch is open and never moves the photo. Leaving Retouch hands
    /// the gestures back.
    func testRetouchPaintsSpotsAndFixesEyesWithoutMovingTheCanvas() throws {
        let jpeg = try fixtureJPEG(color: UIColor(red: 0.2, green: 0.3, blue: 0.4, alpha: 1))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        openPhotoInEditor(photo)
        let retouch = app.buttons["mobile-tool-retouch"]
        XCTAssertTrue(retouch.waitForExistence(timeout: 10))
        XCTAssertTrue(
            app.frame.contains(retouch.frame), "Every tool name shows without scrolling the row.")
        attachScreenshot(named: "retouch-tool-strip")
        chooseTool("Retouch")
        XCTAssertTrue(app.buttons["retouch-tool-heal"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["mobile-retouch-brush"].exists)
        XCTAssertTrue(app.staticTexts["Paint over a spot to remove it"].exists)

        let canvas = element("mobile-photo-editor")
        let center = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(
            forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 30, dy: 0)))
        let first = element("retouch-circle-spot-1")
        let second = element("retouch-circle-spot-2")
        XCTAssertTrue(first.waitForExistence(timeout: 10), "A drag adds one spot.")
        XCTAssertEqual(first.label, "Heal spot 1")
        XCTAssertFalse(second.exists)

        // The first tap paints and the second picks up the spot it made. The point is offset from
        // the center because an iPad canvas is tall enough to letterbox the photo.
        center.withOffset(CGVector(dx: -60, dy: -45)).doubleTap()
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        let afterDoubleTap = try XCTUnwrap(canvas.value as? String)
        XCTAssertTrue(
            afterDoubleTap.hasSuffix(", Fit"),
            "A double tap in Retouch must not zoom the canvas: \(afterDoubleTap)")
        XCTAssertFalse(element("retouch-circle-spot-3").exists)
        attachScreenshot(named: "retouch-spot-selected")

        // The selected spot can be given another source, hidden, nudged and deleted.
        XCTAssertTrue(app.buttons["retouch-next-source"].exists)
        app.buttons["retouch-hide"].tap()
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "Hidden"), on: second,
            "Hiding marks the circle.")
        app.buttons["retouch-nudge"].tap()
        let nudge = app.buttons["retouch-nudge-right"]
        XCTAssertTrue(nudge.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Source"].exists)
        let before = second.frame.midX
        nudge.tap()
        wait(
            for: NSPredicate { element, _ in (element as? XCUIElement)?.frame.midX != before },
            on: second, "An arrow moves the spot.")
        attachScreenshot(named: "retouch-nudge")
        app.buttons["retouch-delete"].tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 10))

        let undo = app.buttons["mobile-edit-undo"]
        undo.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 10), "One Undo restores the spot.")

        canvas.pinch(withScale: 2, velocity: 1)
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "of Fit"), on: canvas,
            "Two fingers still zoom in Retouch.")
        XCTAssertFalse(element("retouch-circle-spot-3").exists, "A pinch paints nothing.")

        // Leaving the tool stops painting.
        chooseTool("Light")
        XCTAssertFalse(first.exists)
        canvas.doubleTap()
        wait(
            for: NSPredicate(
                format: "value CONTAINS %@ AND value ENDSWITH %@", "Full screen", ", Fit"),
            on: canvas, "Outside Retouch a double tap goes full screen at Fit.")
        canvas.doubleTap()
        wait(
            for: NSPredicate(format: "NOT value CONTAINS %@", "Full screen"), on: canvas,
            "A second double tap restores the controls.")

        chooseTool("Retouch")
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        first.tap()
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "Selected"), on: first,
            "A tap on a circle selects it.")
        XCTAssertFalse(element("retouch-circle-spot-3").exists, "Selecting paints nothing.")

        // Turned sideways, the selection and its actions move beside the photo.
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(first.waitForExistence(timeout: 10), "Rotating keeps the circles.")
        XCTAssertTrue(app.buttons["retouch-next-source"].waitForExistence(timeout: 5))
        attachScreenshot(named: "retouch-landscape")
        XCTAssertGreaterThanOrEqual(
            app.buttons["retouch-tool-heal"].frame.minX, canvas.frame.maxX,
            "The controls stay beside the photo.")
        XCTAssertLessThanOrEqual(app.buttons["retouch-more"].frame.maxX, app.frame.maxX)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(first.waitForExistence(timeout: 10))

        app.buttons["retouch-tool-red-eye"].tap()
        XCTAssertTrue(app.staticTexts["Tap an eye to fix it"].waitForExistence(timeout: 5))
        XCTAssertFalse(first.exists, "Red Eye shows the eyes.")
        center.tap()
        let eye = element("retouch-circle-eye-1")
        XCTAssertTrue(eye.waitForExistence(timeout: 10), "A tap adds an eye fix.")
        let pet = app.buttons["retouch-eye-pet"]
        XCTAssertTrue(pet.waitForExistence(timeout: 5))
        pet.tap()
        XCTAssertTrue(pet.isSelected)
        attachScreenshot(named: "retouch-eye-selected")
        app.buttons["retouch-delete"].tap()
        XCTAssertTrue(eye.waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    /// A flat colour has no subject, and Vision does not run on the simulator at all. Either way
    /// the Masks panel has to say why no mask appeared; iOS has no status bar to carry it.
    func testSmartMaskThatCannotBeProducedSaysWhy() throws {
        let jpeg = try fixtureJPEG(color: UIColor(red: 0.2, green: 0.3, blue: 0.4, alpha: 1))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import-1"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        openPhotoInEditor(photo)

        chooseTool("Masks")
        let subject = app.buttons["mask-kind-subject"]
        XCTAssertTrue(subject.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["mask-kind-depth"].isEnabled, "This photo has no depth data.")
        attachScreenshot(named: "mask-chooser-empty")
        subject.tap()

        let retry = app.buttons["Retry mask analysis"]
        let empty = app.descendants(matching: .any)["Selected mask is empty"]
        let reported = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in retry.exists || empty.exists }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [reported], timeout: 60), .completed)
        XCTAssertFalse(app.buttons["Mask Subject"].exists, "No approximate mask is added.")
        attachScreenshot(named: "smart-mask-unavailable")
    }

    func testMaskBrushPaintsOnTheSelectedPhotoAndSurvivesPhotoSwitch() throws {
        let firstJPEG = try fixtureJPEG(color: UIColor(red: 0.2, green: 0.3, blue: 0.4, alpha: 1))
        let secondJPEG = try fixtureJPEG(color: UIColor(red: 0.5, green: 0.3, blue: 0.2, alpha: 1))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", firstJPEG.base64EncodedString(),
            "-kromora-ui-test-import-jpeg", secondJPEG.base64EncodedString(),
        ]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import-1"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        openPhotoInEditor(photo)

        chooseTool("Masks")
        let addMask = app.buttons["Add Mask"]
        XCTAssertTrue(addMask.waitForExistence(timeout: 10))
        // With no masks yet the chooser is already showing.
        let brushMask = app.buttons["mask-kind-brush"]
        XCTAssertTrue(brushMask.waitForExistence(timeout: 10))
        brushMask.tap()
        let brushTool = app.buttons["mask-tool-brush"]
        XCTAssertTrue(brushTool.waitForExistence(timeout: 10))
        brushTool.tap()

        let maskCanvas = app.otherElements["mobile-mask-canvas"]
        XCTAssertTrue(maskCanvas.waitForExistence(timeout: 10))
        let canvas = element("mobile-photo-editor")
        let start = maskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.43, dy: 0.5))
        start.press(
            forDuration: 0.05,
            thenDragTo: maskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.57, dy: 0.5)))
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "mask strokes 1"), on: canvas,
            "The mounted UIKit pointer surface commits a brush stroke.")

        // Changing arrangement must not discard the selected mask or its editing surface.
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(brushTool.waitForExistence(timeout: 10))
        XCTAssertTrue(maskCanvas.waitForExistence(timeout: 10))
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "mask strokes 1"), on: canvas,
            "Rotation preserves the selected photo and its open mask.")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(addMask.waitForExistence(timeout: 10))

        // A gradient chosen while the brush mask is selected stays pending until it is dragged out.
        addMask.tap()
        app.buttons["mask-kind-linear"].tap()
        let pendingGradient = app.buttons["Cancel linear gradient creation"]
        XCTAssertTrue(pendingGradient.waitForExistence(timeout: 10))
        maskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).press(
            forDuration: 0.05,
            thenDragTo: maskCanvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)))
        XCTAssertTrue(pendingGradient.waitForNonExistence(timeout: 10))
        let gradientMask = app.buttons["Mask Linear Gradient"]
        XCTAssertTrue(gradientMask.waitForExistence(timeout: 10))
        XCTAssertTrue(
            app.descendants(matching: .any)["Angle"].firstMatch.waitForExistence(timeout: 10),
            "The gradient's shape controls are available on iOS.")
        app.buttons["mobile-edit-undo"].tap()
        XCTAssertTrue(gradientMask.waitForNonExistence(timeout: 10))

        let firstAsset = try XCTUnwrap(value(after: "asset ", in: canvas.value as? String ?? ""))
        chooseTool("Light")
        canvas.swipeLeft()
        chooseTool("Masks")
        wait(
            for: NSPredicate(format: "NOT value CONTAINS %@", firstAsset), on: canvas,
            "The editor switches to the next asset.")
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "mask strokes 0"), on: canvas,
            "The second photo starts without the first photo's mask stroke.")
        brushMask.tap()
        brushTool.tap()
        let secondMaskCanvas = app.otherElements["mobile-mask-canvas"]
        XCTAssertTrue(secondMaskCanvas.waitForExistence(timeout: 10))
        let secondStart = secondMaskCanvas.coordinate(
            withNormalizedOffset: CGVector(dx: 0.42, dy: 0.5))
        secondStart.press(
            forDuration: 0.05,
            thenDragTo: secondMaskCanvas.coordinate(
                withNormalizedOffset: CGVector(dx: 0.58, dy: 0.5)))
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "mask strokes 1"), on: canvas,
            "Painting remains available after switching photos.")

        // With the overlay hidden nothing paints, so an armed brush must not also freeze the canvas.
        let overlay = app.descendants(matching: .any)["Show overlay"].firstMatch
        XCTAssertTrue(overlay.waitForExistence(timeout: 10))
        overlay.tap()
        XCTAssertTrue(secondMaskCanvas.waitForNonExistence(timeout: 10))
        wait(for: NSPredicate(format: "value ENDSWITH %@", ", Fit"), on: canvas, "Fitted.")
        canvas.doubleTap()
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "of Fit"), on: canvas,
            "Double tap zooms the canvas while the mask overlay is hidden.")
        overlay.tap()
        XCTAssertTrue(secondMaskCanvas.waitForExistence(timeout: 10))

        app.buttons["mask-list-button"].tap()
        // The mask's row comes ahead of its part's.
        let enable = app.buttons["Enable Brush"].firstMatch
        XCTAssertTrue(enable.waitForExistence(timeout: 10))
        XCTAssertEqual(enable.value as? String, "On")
        enable.tap()
        wait(for: NSPredicate(format: "value == %@", "Off"), on: enable, "The mask turns off.")
        app.buttons["Actions for Brush"].firstMatch.tap()
        app.buttons["Delete"].tap()
        app.buttons["Close masks"].tap()
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "mask strokes 0"), on: canvas,
            "Deleting the mask removes its stroke.")

        chooseTool("Light")
        // The canvas is still zoomed from above, where a drag pans. Full screen and back fits it.
        canvas.doubleTap()
        wait(for: NSPredicate(format: "value CONTAINS %@", "Full screen"), on: canvas, "Entered.")
        canvas.doubleTap()
        wait(for: NSPredicate(format: "value ENDSWITH %@", ", Fit"), on: canvas, "Fitted.")
        XCTAssertTrue(app.buttons["mobile-edit-undo"].waitForExistence(timeout: 5))
        canvas.swipeRight()
        chooseTool("Masks")
        wait(
            for: NSPredicate(format: "value CONTAINS %@", firstAsset), on: canvas,
            "Switching back restores the first photo.")
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "mask strokes 1"), on: canvas,
            "The first photo retains its own stroke.")
        app.buttons["mobile-edit-undo"].tap()
        wait(
            for: NSPredicate(format: "value CONTAINS %@", "mask strokes 0"), on: canvas,
            "Undo removes the first photo's painted stroke.")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testMaskPartSelectionChangesHowItCombines() throws {
        let jpeg = try fixtureJPEG(color: UIColor(red: 0.2, green: 0.3, blue: 0.4, alpha: 1))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import-1"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        openPhotoInEditor(photo)

        chooseTool("Masks")
        let addMask = app.buttons["Add Mask"]
        XCTAssertTrue(addMask.waitForExistence(timeout: 10))
        app.buttons["mask-kind-brush"].tap()
        XCTAssertTrue(app.buttons["mask-tool-brush"].waitForExistence(timeout: 10))
        attachScreenshot(named: "mask-brush")
        let subtract = app.buttons["Subtract from mask"]
        XCTAssertTrue(subtract.waitForExistence(timeout: 10))
        subtract.tap()
        XCTAssertTrue(app.buttons["mask-kind-luminance"].waitForExistence(timeout: 10))
        attachScreenshot(named: "mask-chooser-subtract")
        app.buttons["mask-kind-luminance"].tap()

        let subtracted = app.buttons["Part Luminance Range, Subtract, of Brush"]
        XCTAssertTrue(subtracted.waitForExistence(timeout: 10))
        XCTAssertEqual(subtracted.value as? String, "Selected")
        let intersect = app.buttons["mask-combine-intersect"]
        XCTAssertTrue(intersect.waitForExistence(timeout: 10))
        attachScreenshot(named: "mask-part")
        intersect.tap()
        let intersected = app.buttons["Part Luminance Range, Intersect, of Brush"]
        XCTAssertTrue(intersected.waitForExistence(timeout: 10))

        // Rotating keeps the selected part and the overlay.
        let overlay = app.buttons["Show overlay"]
        XCTAssertEqual(overlay.value as? String, "On")
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(intersect.waitForExistence(timeout: 10))
        XCTAssertEqual(overlay.value as? String, "On")
        attachScreenshot(named: "mask-part-sideways")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(intersected.waitForExistence(timeout: 10))
        XCTAssertEqual(intersected.value as? String, "Selected")

        // The first part has nothing to combine with.
        app.buttons["Part Brush of Brush"].tap()
        XCTAssertTrue(intersect.waitForNonExistence(timeout: 10))

        // The mask shows its adjustments, and a second tap opens its options.
        let mask = app.buttons["Mask Brush"]
        mask.tap()
        XCTAssertTrue(app.buttons["editor-control-mask.exposure"].waitForExistence(timeout: 10))
        attachScreenshot(named: "mask-adjustments")
        mask.tap()
        XCTAssertTrue(app.buttons["mask-options-close"].waitForExistence(timeout: 10))
        attachScreenshot(named: "mask-options")
        app.buttons["mask-options-close"].tap()
        app.buttons["mask-list-button"].tap()
        XCTAssertTrue(app.buttons["Close masks"].waitForExistence(timeout: 10))
        attachScreenshot(named: "mask-list")
    }

    func testColorMaskTakesSamplesFromThePhoto() throws {
        let jpeg = try fixtureJPEG(color: UIColor(red: 0.2, green: 0.3, blue: 0.4, alpha: 1))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import-1"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        openPhotoInEditor(photo)

        chooseTool("Masks")
        let color = app.buttons["mask-kind-color"]
        XCTAssertTrue(color.waitForExistence(timeout: 10))
        color.tap()
        let first = app.buttons["Color sample 1"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        let second = app.buttons["Color sample 2"]
        let canvas = element("mobile-photo-editor")

        // The first tap replaces the placeholder, and the next adds to it.
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5)).tap()
        XCTAssertFalse(second.waitForExistence(timeout: 2))
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5)).tap()
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        attachScreenshot(named: "mask-color")
        second.tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 10), "Tapping a swatch removes it.")
    }

    /// The sheet must show its form on the first presentation and stage a real render.
    func testBatchExportFromLibrarySelectionReportsEachPhoto() throws {
        let first = try fixtureJPEG(color: .systemIndigo)
        let second = try fixtureJPEG(color: .systemOrange)
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", first.base64EncodedString(),
            "-kromora-ui-test-import-jpeg", second.base64EncodedString(),
        ]
        app.launch()
        let one = gridElement(containing: ["kromora-ui-test-import-1"])
        let two = gridElement(containing: ["kromora-ui-test-import-2"])
        XCTAssertTrue(one.waitForExistence(timeout: 30))
        XCTAssertTrue(two.waitForExistence(timeout: 30))
        // The import leaves the first photo selected, and selection mode keeps it.
        app.buttons["Select photos"].tap()
        two.tap()
        XCTAssertTrue(app.buttons["Done selecting"].isHittable)
        app.buttons["library-selection-rate"].tap()
        app.buttons["3 Stars"].firstMatch.tap()
        for photo in ["kromora-ui-test-import-1", "kromora-ui-test-import-2"] {
            XCTAssertTrue(
                gridElement(containing: [photo, "rated 3 of 5"]).waitForExistence(timeout: 10),
                "Rate applies to every selected photo.")
        }
        attachScreenshot(named: "library-select-bar")

        let batch = app.buttons["mobile-batch-export"]
        XCTAssertTrue(batch.waitForExistence(timeout: 10), "Selection mode offers batch export.")
        // The button exists before the selection enables it, and a tap then does nothing.
        wait(for: NSPredicate(format: "isEnabled == true"), on: batch, "The selection enables it.")
        batch.tap()
        XCTAssertTrue(
            app.navigationBars["Export 2 Photos"].waitForExistence(timeout: 10),
            "Both selected photos are admitted.")
        app.buttons["Export"].tap()

        let summary = element("mobile-batch-summary")
        XCTAssertTrue(summary.waitForExistence(timeout: 60), "The batch should finish.")
        XCTAssertEqual(summary.label, "2 exported, 0 failed")
        // An iPad's half-height card ends inside the first row, and the lazy list has not built
        // the second one until the card is pulled up.
        if !element("mobile-batch-item-1").waitForExistence(timeout: 2) {
            // A swipe on the one-line summary is too short to move the card.
            let start = summary.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(
                forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -350)))
        }
        for index in 0..<2 {
            XCTAssertTrue(
                element("mobile-batch-item-\(index)").waitForExistence(timeout: 5),
                "Each photo has its own result.")
        }
        attachScreenshot(named: "batch-results")
        XCTAssertTrue(app.buttons["mobile-batch-add-to-photos"].isHittable)
        app.buttons["mobile-batch-deliver"].tap()
        XCTAssertTrue(
            app.cells["Save to Files"].waitForExistence(timeout: 10),
            "Files and sharing receive the rendered files.")

        // Killed with the files undelivered, the next launch offers them again without re-rendering.
        app.terminate()
        app.launchArguments = Array(app.launchArguments.prefix(2))
        app.launch()
        XCTAssertTrue(
            app.navigationBars["Batch Results"].waitForExistence(timeout: 60),
            "The unfinished export reappears.")
        XCTAssertEqual(element("mobile-batch-summary").label, "2 exported, 0 failed")
        XCTAssertTrue(app.buttons["mobile-batch-add-to-photos"].exists)
        app.buttons["Done"].tap()
    }

    func testSingleImageExportShowsOptionsAndStagesTheRender() throws {
        let size = CGSize(width: 640, height: 480)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        openPhotoInEditor(photo)
        chooseShareAction("Export Photo")

        let prepare = app.buttons["Prepare"]
        XCTAssertTrue(
            prepare.waitForExistence(timeout: 10),
            "The first presentation of the sheet shows the options form.")
        attachScreenshot(named: "export-options")
        let metadata = app.switches["Preserve Camera Metadata"]
        let location = app.switches["Include Location (GPS)"]
        for _ in 0..<4 where !(location.exists && location.isHittable) {
            app.swipeUp()
        }
        XCTAssertEqual(location.value as? String, "0", "Location is excluded by default.")
        metadata.switches.firstMatch.tap()
        XCTAssertFalse(location.isEnabled, "Stripped metadata cannot carry a location.")

        prepare.tap()
        XCTAssertTrue(
            app.navigationBars["Export Ready"].waitForExistence(timeout: 30),
            "Preparing stages the rendered file.")
        attachScreenshot(named: "export-ready")

        let deliver = app.buttons["mobile-single-image-deliver"]
        XCTAssertTrue(deliver.waitForExistence(timeout: 5))
        let addToPhotos = app.buttons["mobile-single-image-add-to-photos"]
        XCTAssertTrue(
            addToPhotos.isHittable && deliver.isHittable,
            "Photos, Files and sharing are all on screen in the half-height sheet.")
        deliver.tap()
        XCTAssertTrue(
            app.cells["Save to Files"].waitForExistence(timeout: 10),
            "The native activity sheet offers Files delivery for the staged file.")
        let sheetTop = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08))
        let sheetBottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92))
        sheetTop.press(forDuration: 0.1, thenDragTo: sheetBottom)
        XCTAssertTrue(
            app.navigationBars["Export Ready"].waitForExistence(timeout: 10),
            "Cancelling delivery keeps the staged export available.")
        XCTAssertTrue(deliver.exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["mobile-editor-share"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    /// The shared form's original + settings choice stages a verified bundle that goes to Files or
    /// sharing and is not offered to Photos.
    func testOriginalBundleExportStagesAVerifiedBundleForFiles() throws {
        let size = CGSize(width: 640, height: 480)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        openPhotoInEditor(photo)
        chooseShareAction("Export Photo")

        let content = element("mobile-export-content")
        XCTAssertTrue(content.waitForExistence(timeout: 10), "The form offers what to export.")
        content.tap()
        app.buttons["Original + Settings"].tap()
        app.buttons["Prepare"].tap()

        XCTAssertTrue(app.navigationBars["Export Ready"].waitForExistence(timeout: 60))
        let reopened = element("mobile-export-reopened-image")
        XCTAssertTrue(reopened.waitForExistence(timeout: 10))
        XCTAssertEqual(reopened.value as? String, "Verified bundle")
        XCTAssertFalse(app.buttons["mobile-single-image-add-to-photos"].exists)
        app.buttons["mobile-single-image-deliver"].tap()
        XCTAssertTrue(
            app.cells["Save to Files"].waitForExistence(timeout: 10),
            "Files accepts the bundle directory.")
    }

    private func attachScreenshot(named name: String) {
        // The draft preview renders after the control reports idle.
        Thread.sleep(forTimeInterval: 1.5)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Two generated photos: swipe and buttons step between them, a zoomed photo keeps the drag,
    /// rotation keeps the photo and zoom, and Edit and back keep the same selection.
    func testPreviewFollowsTapsAndEditorNavigationSurvivesRotation() throws {
        let library = ["-kromora-ui-test-library", UUID().uuidString]
        for (index, color) in [UIColor.systemIndigo, UIColor.systemOrange].enumerated() {
            let size = CGSize(width: 640, height: 480)
            let image = UIGraphicsImageRenderer(size: size).image { context in
                color.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
            app.terminate()
            app.launchArguments =
                library + ["-kromora-ui-test-import-jpeg", jpeg.base64EncodedString()]
            app.launch()
            let photos = app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS %@", "kromora-ui-test-import"))
            wait(
                for: NSPredicate { _, _ in photos.count > index }, on: photos.firstMatch,
                "Import \(index + 1) should reach the grid.")
        }
        defer { XCUIDevice.shared.orientation = .portrait }

        // Each launch imports one fixture numbered 1, so both cells carry the same name and
        // are told apart by position.
        let photos = app.descendants(matching: .any).matching(
            NSPredicate(
                format: "label CONTAINS %@ AND NOT identifier BEGINSWITH %@",
                "kromora-ui-test-import", "library-preview"))
        let one = photos.element(boundBy: 0)
        let two = photos.element(boundBy: 1)
        XCTAssertTrue(two.waitForExistence(timeout: 10))
        // Quick alternating taps only select: a double tap needs the same photo twice running.
        for _ in 0..<2 {
            two.tap()
            one.tap()
        }
        two.tap()
        XCTAssertTrue(two.isSelected)
        XCTAssertFalse(one.isSelected)
        assertPreviewShows("kromora-ui-test-import-1")
        one.tap()
        XCTAssertTrue(one.isSelected)
        XCTAssertFalse(two.isSelected)
        assertPreviewShows("kromora-ui-test-import-1")

        openPhotoInEditor()
        let canvas = element("mobile-photo-editor")
        let fitted = NSPredicate(format: "value ENDSWITH %@", ", Fit")
        wait(for: fitted, on: canvas, "The opened photo should be presented at Fit.")
        let firstAsset = try XCTUnwrap(value(after: "asset ", in: canvas.value as? String ?? ""))

        canvas.swipeLeft()
        wait(
            for: NSPredicate(format: "NOT value CONTAINS %@", firstAsset), on: canvas,
            "A swipe steps forward.")
        canvas.swipeRight()
        wait(
            for: NSPredicate(format: "value CONTAINS %@", firstAsset), on: canvas,
            "A swipe back returns.")

        wait(for: fitted, on: canvas, "The photo is presented again.")
        canvas.pinch(withScale: 2, velocity: 1)
        let zoomed = NSPredicate(format: "value ENDSWITH %@", "of Fit")
        wait(for: zoomed, on: canvas, "A pinch inspects the photo.")

        XCUIDevice.shared.orientation = .landscapeLeft
        wait(for: zoomed, on: canvas, "Rotation keeps the photo and its zoom.")
        canvas.doubleTap()
        wait(for: fitted, on: canvas, "A double tap fits the whole photo.")
        canvas.swipeLeft()
        wait(
            for: NSPredicate(
                format: "NOT value CONTAINS %@ AND value CONTAINS %@", firstAsset, "Full screen"),
            on: canvas, "A swipe at Fit still steps forward in full screen.")
        canvas.swipeRight()
        wait(for: NSPredicate(format: "value CONTAINS %@", firstAsset), on: canvas, "Back again.")
        canvas.doubleTap()
        wait(
            for: NSPredicate(format: "NOT value CONTAINS %@", "Full screen"), on: canvas,
            "The controls come back.")

        app.buttons["Library"].tap()
        XCTAssertTrue(one.waitForExistence(timeout: 10))
        XCTAssertTrue(one.isSelected, "The selection survives the editor.")
        XCTAssertFalse(app.alerts.firstMatch.exists, "Navigation must not present an error.")
    }

    /// Double tap slides the controls away over a fitted photo and brings them back to the same
    /// selection without writing an edit. Crop keeps its controls.
    func testDoubleTapEntersFullScreenFromAZoomedPhotoAndLeaves() throws {
        let jpeg = try fixtureJPEG(color: UIColor(red: 0.2, green: 0.3, blue: 0.4, alpha: 1))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        openPhotoInEditor(gridElement(containing: ["kromora-ui-test-import"]))
        chooseTool("Effects")
        let item = app.buttons["editor-control-effects.texture"]
        XCTAssertTrue(item.waitForExistence(timeout: 10))
        item.tap()
        let value = app.buttons["editor-value-effects.texture"]
        XCTAssertTrue(value.waitForExistence(timeout: 5))

        let canvas = element("mobile-photo-editor")
        let fitted = NSPredicate(format: "value ENDSWITH %@", ", Fit")
        wait(for: fitted, on: canvas, "Fitted.")
        let savedEdit = try XCTUnwrap(
            self.value(after: "saved edit ", in: canvas.value as? String ?? ""))
        let framedHeight = canvas.frame.height
        canvas.pinch(withScale: 2, velocity: 1)
        wait(for: NSPredicate(format: "value ENDSWITH %@", "of Fit"), on: canvas, "Zoomed.")

        let fullScreen = NSPredicate(
            format: "value CONTAINS %@ AND value ENDSWITH %@", "Full screen", ", Fit")
        canvas.doubleTap()
        wait(for: fullScreen, on: canvas, "A double tap goes full screen at Fit.")
        XCTAssertTrue(app.buttons["mobile-edit-undo"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Effects"].exists, "The tool strip is away.")
        XCTAssertFalse(value.exists, "The panel is away.")
        XCTAssertGreaterThan(canvas.frame.height, framedHeight)
        attachScreenshot(named: "editor-full-screen")

        canvas.pinch(withScale: 2, velocity: 1)
        wait(
            for: NSPredicate(format: "value ENDSWITH %@", "of Fit"), on: canvas,
            "A pinch still zooms in full screen.")
        canvas.doubleTap()
        wait(for: fitted, on: canvas, "Leaving fits the photo.")
        XCTAssertTrue(app.buttons["mobile-edit-undo"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Effects"].isSelected, "The same tool returns.")
        XCTAssertTrue(value.waitForExistence(timeout: 5), "The same control is selected.")
        XCTAssertEqual(
            canvas.frame.height, framedHeight, accuracy: 1,
            "The canvas, and its VoiceOver frame, return to their size.")
        XCTAssertFalse(app.buttons["mobile-edit-undo"].isEnabled, "No edit was written.")
        XCTAssertEqual(
            self.value(after: "saved edit ", in: canvas.value as? String ?? ""), savedEdit)

        chooseTool("Crop")
        XCTAssertTrue(element("mobile-crop-overlay").waitForExistence(timeout: 10))
        element("mobile-crop-overlay").doubleTap()
        XCTAssertTrue(element("mobile-crop-overlay").exists, "Crop keeps its controls.")
    }

    /// The panel picker must take taps while the canvas is live, and an exact value left
    /// uncommitted on one photo must not reach the next.
    func testAdjustmentPanelsSwitchAndDropUncommittedEntryOnPhotoChange() throws {
        let library = ["-kromora-ui-test-library", UUID().uuidString]
        for (index, color) in [UIColor.systemIndigo, UIColor.systemOrange].enumerated() {
            let size = CGSize(width: 640, height: 480)
            let image = UIGraphicsImageRenderer(size: size).image { context in
                color.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
            app.terminate()
            app.launchArguments =
                library + ["-kromora-ui-test-import-jpeg", jpeg.base64EncodedString()]
            app.launch()
            let photos = app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS %@", "kromora-ui-test-import"))
            wait(
                for: NSPredicate { _, _ in photos.count > index }, on: photos.firstMatch,
                "Import \(index + 1) should reach the grid.")
        }
        openPhotoInEditor(gridElement(containing: ["kromora-ui-test-import"]))

        let selected = NSPredicate(format: "isSelected == true")
        let color = app.buttons["Color"]
        XCTAssertTrue(color.waitForExistence(timeout: 10))
        chooseTool("Color")
        wait(for: selected, on: color, "Color should be selectable.")

        let effects = app.buttons["Effects"]
        chooseTool("Effects")
        wait(for: selected, on: effects, "Effects should be selectable.")
        let textureItem = app.buttons["editor-control-effects.texture"]
        XCTAssertTrue(textureItem.waitForExistence(timeout: 5))
        textureItem.tap()
        let texture = app.buttons["editor-value-effects.texture"]
        XCTAssertTrue(texture.waitForExistence(timeout: 5))
        texture.tap()
        let textureField = app.textFields["Texture"].firstMatch
        XCTAssertTrue(textureField.waitForExistence(timeout: 5))
        let keyboard = app.keyboards.firstMatch
        if UIDevice.current.userInterfaceIdiom == .phone,
            keyboard.waitForExistence(timeout: 5)
        {
            wait(
                for: NSPredicate { _, _ in textureField.frame.maxY <= keyboard.frame.minY },
                on: textureField, "The keyboard must not cover the value being typed.")
        }
        textureField.typeText("25\n")
        XCTAssertTrue(texture.waitForExistence(timeout: 5))
        XCTAssertEqual(texture.value as? String, "+25")
        app.buttons["mobile-edit-undo"].tap()
        wait(
            for: NSPredicate(format: "value == %@", "0"), on: texture,
            "One undo should remove the whole numeric entry.")
        openDetail("effects")
        // The toggle trait changes the element type, so match on the label alone.
        app.descendants(matching: .any)["Advanced Sharpening controls"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Masking"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Done"].tap()

        let light = app.buttons["Light"]
        chooseTool("Light")
        wait(for: selected, on: light, "Light should be selectable.")

        let exposure = app.buttons["editor-value-light.exposure"]
        XCTAssertTrue(exposure.waitForExistence(timeout: 5))
        exposure.tap()
        let field = app.textFields["Exposure"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("2")
        // The controls are raised over the lower photo while typing, so swipe its top.
        let canvas = element("mobile-photo-editor")
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.2)).press(
            forDuration: 0.05,
            thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.2)))

        XCTAssertTrue(
            field.waitForNonExistence(timeout: 10),
            "Changing photo closes the entry without committing it.")
        XCTAssertTrue(exposure.waitForExistence(timeout: 5))
        XCTAssertEqual(exposure.value as? String, "0.00")
    }

    /// Handles take double-taps only where they are drawn, so the last step also catches a handle
    /// that has drifted away from its point on the curve.
    func testToneCurvePointDragNumericEntryDoubleTapDeleteAndUndo() throws {
        let size = CGSize(width: 640, height: 480)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        let photo = gridElement(containing: ["kromora-ui-test-import"])
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        openPhotoInEditor(photo)
        XCTAssertTrue(app.buttons["Light"].waitForExistence(timeout: 10))
        chooseTool("Light")
        let canvas = element("mobile-photo-editor")
        let photoFrame = canvas.frame
        app.buttons["editor-tab-curve"].tap()

        let graph = element("tone-curve-graph")
        XCTAssertTrue(graph.waitForExistence(timeout: 5))
        XCTAssertEqual(canvas.frame, photoFrame, "The photo does not move between Basic and Curve.")
        XCTAssertEqual(graph.frame.width, graph.frame.height, accuracy: 1, "The plot is square.")
        let points = app.buttons.matching(NSPredicate(format: "label == %@", "Tone curve point"))
        XCTAssertEqual(points.count, 2)
        // The plot is inset sixteen points from the graph edge.
        func location(input: CGFloat, output: CGFloat) -> XCUICoordinate {
            let size = graph.frame.size
            return graph.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(
                    dx: 16 + input * (size.width - 32),
                    dy: 16 + (1 - output) * (size.height - 32)))
        }
        let undo = app.buttons["mobile-edit-undo"]
        let stateBefore = try XCTUnwrap(canvas.value as? String)
        location(input: 0.2, output: 0.8).press(
            forDuration: 0.05, thenDragTo: location(input: 0.7, output: 0.3))
        XCTAssertEqual(
            canvas.value as? String, stateBefore,
            "A swipe off the curve edits nothing and never pans or zooms the photo.")
        XCTAssertFalse(undo.isEnabled)

        location(input: 0.5, output: 0.5).tap()
        wait(
            for: NSPredicate { _, _ in points.count == 3 }, on: graph,
            "A tap on the curve adds a point.")
        location(input: 0.5, output: 0.5)
            .press(forDuration: 0.1, thenDragTo: location(input: 0.5, output: 0.75))
        let output = app.buttons["Tone curve point output"].firstMatch
        XCTAssertTrue(output.waitForExistence(timeout: 5))
        let dragged = try XCTUnwrap(Double(output.value as? String ?? ""))
        XCTAssertEqual(dragged, 0.75, accuracy: 0.05, "A finished drag keeps the new output.")
        attachScreenshot(named: "KRMA-1465 tone curve points")
        undo.tap()
        wait(
            for: NSPredicate(format: "value == %@", "0.50"), on: output,
            "One undo removes the whole drag.")

        output.tap()
        let field = app.textFields["Tone curve point output"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("0.7\n")
        wait(
            for: NSPredicate(format: "value == %@", "0.70"), on: output,
            "An exact output applies to the selected point.")
        location(input: 0.5, output: 0.7).doubleTap()
        wait(
            for: NSPredicate { _, _ in points.count == 2 }, on: graph,
            "A double tap on the drawn handle deletes the point.")

        app.buttons["curve-regions"].tap()
        let highlights = app.buttons["curve-region-highlights"]
        XCTAssertTrue(highlights.waitForExistence(timeout: 5))
        highlights.tap()
        let amount = app.buttons["editor-value-curve.region.highlights"]
        XCTAssertTrue(amount.waitForExistence(timeout: 5))
        amount.tap()
        let amountField = app.textFields["Highlights"].firstMatch
        XCTAssertTrue(amountField.waitForExistence(timeout: 5))
        amountField.typeText("45\n")
        wait(for: NSPredicate(format: "value == %@", "+45"), on: amount, "The amount applies.")
        let split = app.descendants(matching: .any)["Highlight split"].firstMatch
        let before = try XCTUnwrap(split.value as? String)
        location(input: 0.84, output: 0)
            .press(forDuration: 0.1, thenDragTo: location(input: 0.72, output: 0))
        wait(for: NSPredicate(format: "value != %@", before), on: split, "The split handle drags.")
        attachScreenshot(named: "KRMA-1465 tone curve regions")
        undo.tap()
        wait(
            for: NSPredicate(format: "value == %@", before), on: split,
            "One undo removes the whole split drag.")

        app.buttons["curve-visibility"].tap()
        XCTAssertTrue(graph.waitForNonExistence(timeout: 5), "The eye hides the curve.")
        app.buttons["editor-tab-basic"].tap()
        XCTAssertEqual(canvas.frame, photoFrame)

        // The side panel puts the graph inside a vertical scroll view. A swipe in the blank
        // upper-left plot area must scroll the panel instead of starting a curve edit.
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.buttons["editor-tab-curve"].tap()
        XCTAssertTrue(graph.waitForExistence(timeout: 5))
        XCTAssertEqual(graph.frame.width, graph.frame.height, accuracy: 1, "The plot is square.")
        let graphTop = graph.frame.minY
        graph.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.4)).press(
            forDuration: 0.05,
            thenDragTo: graph.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.08)))
        // An iPad's panel holds the whole tool, so there the swipe has nothing to scroll.
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertLessThan(
                graph.frame.minY, graphTop - 20,
                "A swipe off the curve scrolls the side panel past its graph.")
        }
    }

    func testDoubleTappingAnAdjustmentNameResetsOnlyThatControl() throws {
        let jpeg = try fixtureJPEG(color: UIColor(red: 0.2, green: 0.3, blue: 0.4, alpha: 1))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        openPhotoInEditor(gridElement(containing: ["kromora-ui-test-import"]))
        chooseTool("Light")

        func type(_ text: String, into id: String, title: String) -> XCUIElement {
            let value = app.buttons["editor-value-\(id)"]
            XCTAssertTrue(value.waitForExistence(timeout: 10))
            value.tap()
            let field = app.textFields[title].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.typeText(text)
            app.buttons["Done"].tap()
            XCTAssertTrue(value.waitForExistence(timeout: 5))
            return value
        }
        /// The iPad lists every value; the iPhone selects from the item row.
        func select(_ id: String) {
            let row = app.buttons["editor-control-\(id)"]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.tap()
        }

        let exposure = type("1.25", into: "light.exposure", title: "Exposure")
        wait(for: NSPredicate(format: "value == %@", "+1.25"), on: exposure, "Exposure is set.")
        select("light.contrast")
        let contrast = type("20", into: "light.contrast", title: "Contrast")
        wait(for: NSPredicate(format: "value == %@", "+20"), on: contrast, "Contrast is set.")

        let name = element("editor-label-light.contrast")
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        XCTAssertEqual(contrast.value as? String, "+20", "A single tap on the name writes nothing.")
        name.doubleTap()
        wait(for: NSPredicate(format: "value == %@", "0"), on: contrast, "Contrast is reset.")

        // One reset is one undo step, and resetting a neutral control adds none.
        name.doubleTap()
        app.buttons["mobile-edit-undo"].tap()
        wait(for: NSPredicate(format: "value == %@", "+20"), on: contrast, "Undo restores it.")

        if UIDevice.current.userInterfaceIdiom == .pad {
            // The value list is the side panel, which the iPad shows in landscape.
            XCUIDevice.shared.orientation = .landscapeLeft
            defer { XCUIDevice.shared.orientation = .portrait }
            // Contrast is selected, so Exposure is an unselected value-list row.
            let row = app.buttons["editor-control-light.exposure"]
            wait(for: NSPredicate(format: "value == %@", "+1.25"), on: row, "The list is shown.")
            let onName = row.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
                .withOffset(CGVector(dx: 20, dy: 0))
            onName.doubleTap()
            wait(for: NSPredicate(format: "value == %@", "0.00"), on: row, "Its row is reset.")
            XCTAssertEqual(contrast.value as? String, "+20", "Only that row's control resets.")
            onName.tap()
            XCTAssertTrue(
                exposure.waitForExistence(timeout: 5), "A single tap on the name selects the row.")
            XCTAssertEqual(exposure.value as? String, "0.00")
        } else {
            select("light.exposure")
            XCTAssertTrue(exposure.waitForExistence(timeout: 5))
            XCTAssertEqual(exposure.value as? String, "+1.25", "Only Contrast was reset.")
        }
    }

    func testLooksAndCropStayReachableInLandscape() throws {
        launchWithOnePhoto()
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        checkLooks(layout: "landscape")
        checkCrop(layout: "landscape")
    }

    /// Needs Windowed Apps (Settings > Multitasking & Gestures), which the test cannot assume.
    func testLooksAndCropStayReachableInANarrowPadWindow() throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad, "Windows are resized on iPad.")
        launchWithOnePhoto()
        let window = app.windows.firstMatch
        let fullWidth = window.frame.width
        dragCorner(of: window, by: 440 - fullWidth)
        // The size outlives the launch, so later tests get the full screen back.
        // Not `defer`, which a failed assertion skips.
        addTeardownBlock { @MainActor in self.dragCorner(of: window, by: fullWidth) }
        try XCTSkipUnless(
            window.frame.width < 700,
            "Windowed Apps is off, so the window stayed \(window.frame.width) points wide.")
        attachScreenshot(named: "narrow-window-editor")
        assertClearOfWindowControls(app.buttons["Library"], in: window)
        checkLooks(layout: "narrow-window")
        checkCrop(layout: "narrow-window")
        chooseTool("Crop")
        assertClearOfWindowControls(app.buttons["crop-cancel"], in: window)
        let crop = app.buttons["Crop"]
        tap(app.buttons["crop-cancel"], until: { crop.exists }, "Cancel closes the crop.")
    }

    private func dragCorner(of window: XCUIElement, by width: CGFloat) {
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
            .withOffset(CGVector(dx: -4, dy: -4))
        corner.press(
            forDuration: 0.3, thenDragTo: corner.withOffset(CGVector(dx: width, dy: 0)),
            withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    /// iPadOS draws its window controls over roughly the first 60 points of a window's top row.
    private func assertClearOfWindowControls(_ control: XCUIElement, in window: XCUIElement) {
        XCTAssertGreaterThanOrEqual(
            control.frame.minX - window.frame.minX, 60,
            "\(control.label) is covered by the window controls.")
    }

    private func launchWithOnePhoto() {
        let size = CGSize(width: 640, height: 480)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg",
            image.jpegData(compressionQuality: 0.9)?.base64EncodedString() ?? "",
        ]
        app.launch()
        openPhotoInEditor(gridElement(containing: ["kromora-ui-test-import"]))
    }

    private func checkLooks(layout: String) {
        chooseTool("Looks")
        let original = app.buttons["look-tile-original"]
        XCTAssertTrue(original.waitForExistence(timeout: 10))
        XCTAssertEqual(original.label, "Original")
        let starter = app.buttons
            .matching(NSPredicate(format: "label ENDSWITH %@", ", Starter Look, read-only"))
            .firstMatch
        XCTAssertTrue(starter.waitForExistence(timeout: 10), "Starter Looks are named.")
        assertReachable(original, "Original tile")
        assertReachable(starter, "A starter Look tile")
        attachScreenshot(named: "\(layout)-looks")
        let more = app.buttons["look-more"]
        reveal(more, scrollingAt: original.frame.midX)
        assertReachable(more, "More")
        XCTAssertEqual(more.label, "More Looks")
        more.tap()
        XCTAssertTrue(app.textFields["Search looks"].waitForExistence(timeout: 10))
        assertReachable(app.buttons["Import Look"], "Import Look")
        assertReachable(app.buttons["Save current edit as Look"], "Save current edit as Look")
        attachScreenshot(named: "\(layout)-looks-browser")
        // The list under the search field is short sideways, so choose a Look by scrolling it.
        let list = app.collectionViews.firstMatch
        let row = list.buttons
            .matching(NSPredicate(format: "label CONTAINS %@", "Starter Look"))
            .firstMatch
        for _ in 0..<4 where !(row.exists && list.frame.contains(row.frame)) {
            list.swipeUp(velocity: .slow)
        }
        assertReachable(row, "A starter Look in the browser")
        attachScreenshot(named: "\(layout)-looks-browser-scrolled")
        app.buttons["Done"].tap()
        XCTAssertTrue(original.waitForExistence(timeout: 5))
    }

    private func checkCrop(layout: String) {
        chooseTool("Crop")
        let workspace = app.scrollViews["mobile-crop-workspace"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 10))
        attachScreenshot(named: "\(layout)-crop")
        XCTAssertEqual(element("mobile-crop-overlay").label, "Crop frame")
        for id in ["crop-cancel", "crop-reset", "crop-done"] {
            assertReachable(app.buttons[id], id)
        }
        // Done ends the column: a row that is too wide stretches the scroll view's own frame, and
        // spills past both sides alike. The window controls move Cancel, so it marks no edge.
        func check(_ control: XCUIElement, _ name: String) {
            reveal(control, scrollingAt: workspace.frame.midX, within: workspace)
            assertReachable(control, name)
            XCTAssertLessThanOrEqual(
                control.frame.maxX, app.buttons["crop-done"].frame.maxX + 4,
                "\(name) is inside the column.")
        }
        check(app.buttons["editor-value-crop.straighten"], "Straighten value")
        for ratio in ["original", "freeform", "1:1", "16:9", "custom"] {
            let chip = app.buttons["crop-ratio-\(ratio)"]
            revealInRow(chip, in: workspace)
            check(chip, "crop-ratio-\(ratio)")
            XCTAssertTrue(chip.label.hasSuffix(" crop ratio"), "Ratio is named: \(chip.label)")
        }
        // A ratio with an orientation adds the two widest controls to the column.
        let wide = app.buttons["crop-ratio-16:9"]
        revealInRow(wide, in: workspace)
        tap(wide, until: { wide.isSelected }, "16:9 is chosen.")
        for (id, label) in [
            ("straighten", "Straighten"), ("vertical", "Vertical perspective"),
            ("horizontal", "Horizontal perspective"),
        ] {
            let chip = app.buttons["crop-item-\(id)"]
            check(chip, label)
            XCTAssertEqual(chip.label, label)
        }
        for name in [
            "Rotate 90 degrees counterclockwise", "Rotate 90 degrees clockwise",
            "Flip horizontal", "Flip vertical", "Landscape", "Portrait",
        ] {
            check(app.buttons[name], name)
        }
        attachScreenshot(named: "\(layout)-crop-scrolled")
        let crop = app.buttons["Crop"]
        tap(app.buttons["crop-cancel"], until: { crop.exists }, "Cancel closes the crop.")
    }

    /// The simulator now and then drops a tap on a side column, so one more is allowed.
    private func tap(_ control: XCUIElement, until done: () -> Bool, _ message: String) {
        for _ in 0..<2 {
            control.tap()
            for _ in 0..<10 {
                if done() { return }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        XCTFail(message)
    }

    private func assertReachable(_ control: XCUIElement, _ name: String) {
        XCTAssertTrue(control.waitForExistence(timeout: 10), "Missing \(name).")
        XCTAssertTrue(control.isHittable, "\(name) is reachable.")
    }

    /// Scrolls a panel vertically until the control's center is in view; one a lazy grid has not
    /// built yet is below. Reading a scrolled-off control's hittability is itself a failure, so
    /// this reads its frame.
    private func reveal(
        _ control: XCUIElement, scrollingAt x: CGFloat, within container: XCUIElement? = nil
    ) {
        let bounds = container?.frame ?? app.windows.firstMatch.frame
        for _ in 0..<6 {
            let centerY = control.exists ? control.frame.midY : .infinity
            if centerY >= bounds.minY, centerY <= bounds.maxY { return }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let reach = bounds.height * 0.3 * (centerY > bounds.maxY ? 1 : -1)
            origin.withOffset(CGVector(dx: x, dy: bounds.midY + reach)).press(
                forDuration: 0.05,
                thenDragTo: origin.withOffset(CGVector(dx: x, dy: bounds.midY - reach)),
                withVelocity: .slow, thenHoldForDuration: 0.2)
        }
    }

    /// Swipes a ratio strip either way until the chip is inside it. A panel that wraps its
    /// ratios has nothing to swipe.
    private func revealInRow(_ chip: XCUIElement, in container: XCUIElement) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        for _ in 0..<6 {
            let bounds = container.frame
            let frame = chip.frame
            if frame.minX >= bounds.minX, frame.maxX <= bounds.maxX { return }
            let y = app.buttons["crop-ratio-original"].frame.midY
            let reach = bounds.width * 0.3 * (frame.maxX > bounds.maxX ? 1 : -1)
            origin.withOffset(CGVector(dx: bounds.midX + reach, dy: y)).press(
                forDuration: 0.05,
                thenDragTo: origin.withOffset(CGVector(dx: bounds.midX - reach, dy: y)),
                withVelocity: .slow, thenHoldForDuration: 0.2)
        }
    }

    func testBundledLookAppliesAtAnIntensityAndResets() throws {
        let size = CGSize(width: 640, height: 480)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        openPhotoInEditor(gridElement(containing: ["kromora-ui-test-import"]))
        chooseTool("Looks")

        let original = app.buttons["look-tile-original"]
        XCTAssertTrue(original.waitForExistence(timeout: 10))
        XCTAssertEqual(original.value as? String, "Selected")
        let starter = app.buttons
            .matching(NSPredicate(format: "label ENDSWITH %@", ", Starter Look, read-only"))
            .firstMatch
        XCTAssertTrue(starter.waitForExistence(timeout: 10))
        XCTAssertTrue(starter.isHittable, "A starter Look shows without scrolling.")
        starter.tap()
        let selected = NSPredicate(format: "value == %@", "Selected")
        wait(for: selected, on: starter, "The tapped Look is applied.")
        let intensity = app.buttons["editor-value-look.intensity"]
        XCTAssertTrue(intensity.waitForExistence(timeout: 5))
        XCTAssertTrue(intensity.isHittable, "Intensity stays on screen beside the strip.")
        XCTAssertEqual(intensity.value as? String, "100%")
        // The dial is the adjustable element named after the applied Look.
        let name = String(starter.label.prefix { $0 != "," })
        // The value beside it shares its name and value, but is a button.
        let dial = app.otherElements
            .matching(NSPredicate(format: "label == %@ AND value == %@", name, "100%"))
            .firstMatch
        XCTAssertTrue(dial.waitForExistence(timeout: 5))
        dial.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).press(
            forDuration: 0.05,
            thenDragTo: dial.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)))
        wait(
            for: NSPredicate(format: "value != %@", "100%"), on: intensity,
            "Dragging the dial changes the intensity.")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "The drag moved the dial, not the value.")
        attachScreenshot(named: "mobile-look-panel")

        original.tap()
        wait(for: selected, on: original, "Original removes the Look.")
        wait(
            for: NSPredicate(format: "isEnabled == false"), on: intensity,
            "Intensity needs a Look.")

        // More opens the full browser, which keeps import, save and search.
        app.buttons["look-more"].tap()
        XCTAssertTrue(app.textFields["Search looks"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Import Look"].exists)
        XCTAssertTrue(app.buttons["Save current edit as Look"].exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(original.waitForExistence(timeout: 5))
    }

    func testSavedLookAppearsInMyLooksAndCanBeRemoved() throws {
        let size = CGSize(width: 640, height: 480)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        // The app container outlives one run, so the name keeps this run's Look distinct.
        let name = "UI \(UUID().uuidString.prefix(8))"
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        openPhotoInEditor(gridElement(containing: ["kromora-ui-test-import"]))
        chooseTool("Looks")
        app.buttons["look-more"].tap()

        let save = app.buttons["Save current edit as Look"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.tap()
        let field = app.textFields["Look name"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        let existing = field.value as? String ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
        field.typeText(name + "\n")
        let confirm = app.buttons["Save to My Looks"]
        wait(for: NSPredicate(format: "isEnabled == true"), on: confirm, "Conversion finishes.")
        attachScreenshot(named: "mobile-look-save-sheet")
        XCTAssertTrue(confirm.isHittable, "Save is on screen without resizing the sheet.")
        confirm.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 10), "Saving closes the sheet.")

        // Typing lands inside the suggested name, so match the typed part only.
        let saved = app.buttons
            .matching(
                NSPredicate(
                    format: "label BEGINSWITH %@ AND label ENDSWITH %@", name, ", User Look")
            )
            .firstMatch
        // The list is lazy and short on a phone, so the row exists only once scrolled to.
        let list = app.collectionViews.firstMatch
        for _ in 0..<4 where !saved.isHittable {
            list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).press(
                forDuration: 0.05,
                thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)),
                withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(saved.isHittable, "The saved Look is listed.")
        saved.tap()
        wait(for: NSPredicate(format: "value == %@", "Selected"), on: saved, "It applies.")

        app.buttons["Done"].tap()
        // The strip holds the saved Look too, after the starter Looks.
        XCTAssertTrue(app.buttons["look-tile-original"].waitForExistence(timeout: 10))
        let strip = app.buttons["look-tile-original"].frame.midY
        // A tall iPad window centers the strip at 700 pt wide, so drag inside it.
        let reach = min(app.frame.width, 700) / 2
        let origin = app.coordinate(withNormalizedOffset: .zero)
        // Asking a scrolled-off tile whether it is hittable is itself a failure, so read its frame.
        for _ in 0..<8
        where
            !(saved.exists
            && app.frame.contains(CGPoint(x: saved.frame.midX, y: saved.frame.midY)))
        {
            origin.withOffset(CGVector(dx: app.frame.midX + reach - 90, dy: strip)).press(
                forDuration: 0.05,
                thenDragTo: origin.withOffset(
                    CGVector(dx: app.frame.midX - reach + 20, dy: strip)),
                withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(saved.isHittable, "The saved Look is in the strip.")
        saved.press(forDuration: 1)
        let remove = app.buttons["Remove from My Looks"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertTrue(saved.waitForNonExistence(timeout: 10), "Removal unlists the Look.")
        XCTAssertTrue(
            app.buttons["editor-value-look.intensity"].isEnabled,
            "The photo keeps the removed Look from its embedded content.")
        attachScreenshot(named: "mobile-look-removed")
    }

    func testWhiteBalanceSamplingOffersAccessibleCommitAndCancel() throws {
        let size = CGSize(width: 640, height: 480)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            // Warm on the left and cool on the right, so the result names which half was sampled.
            UIColor(red: 0.62, green: 0.5, blue: 0.38, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: size.height))
            UIColor(red: 0.38, green: 0.5, blue: 0.62, alpha: 1).setFill()
            context.fill(
                CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        openPhotoInEditor(gridElement(containing: ["kromora-ui-test-import"]))
        chooseTool("Color")

        let temperature = app.buttons["Temperature"].firstMatch
        XCTAssertTrue(temperature.waitForExistence(timeout: 5))
        let original = try XCTUnwrap(temperature.value as? String)

        let start = app.buttons["white-balance-sample"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        let done = app.buttons["white-balance-sample-done"]
        let cancel = app.buttons["white-balance-sample-cancel"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertTrue(cancel.exists, "Sampling exposes an accessible Cancel action.")
        XCTAssertFalse(done.isEnabled, "Done stays disabled until the canvas has a sample.")
        let canvas = element("mobile-photo-editor")
        XCTAssertGreaterThanOrEqual(
            done.frame.minY, canvas.frame.maxY, "The controls must not cover the photo.")

        cancel.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertEqual(temperature.value as? String, original)

        // Opening Crop leaves sampling, so only one Done and Cancel pair is ever on screen.
        start.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        chooseTool("Crop")
        XCTAssertTrue(done.waitForNonExistence(timeout: 5), "Crop ends sampling.")
        app.buttons["Cancel"].firstMatch.tap()

        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        let sample = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5))
        sample.press(forDuration: 0, thenDragTo: sample.withOffset(CGVector(dx: 12, dy: 0)))
        wait(
            for: NSPredicate(format: "isEnabled == true"), on: done,
            "The canvas touch should enable Done while keeping sampling transient.")
        XCTAssertEqual(temperature.value as? String, original, "A sample is not yet an edit.")
        attachScreenshot(named: "white-balance-sampling")
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5), "Done commits and closes sampling.")
        XCTAssertNotEqual(temperature.value as? String, original, "Done applies the sample.")
    }

    /// Touch behaviour the host suites cannot see: a tap in the photo choosing a swatch, an open
    /// entry across a channel change, and one wheel or dial drag being one undo step.
    func testColorMixerChannelSwitchAndGradingWheelDrag() throws {
        let size = CGSize(width: 640, height: 480)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            // Orange on the left and blue on the right, so a tap names which half it read.
            UIColor(red: 0.85, green: 0.52, blue: 0.16, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: size.height))
            UIColor(red: 0.16, green: 0.32, blue: 0.85, alpha: 1).setFill()
            context.fill(
                CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        app.launchArguments = [
            "-kromora-ui-test-library", UUID().uuidString,
            "-kromora-ui-test-import-jpeg", jpeg.base64EncodedString(),
        ]
        app.launch()
        openPhotoInEditor(gridElement(containing: ["kromora-ui-test-import"]))
        chooseTool("Color")
        let selected = NSPredicate(format: "isSelected == true")
        let undo = app.buttons["mobile-edit-undo"]

        app.buttons["editor-tab-mixer"].tap()
        let red = app.buttons["mixer-channel-red"]
        let orange = app.buttons["mixer-channel-orange"]
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(red.frame.height, 44, "A swatch is a full-height touch target.")
        wait(for: selected, on: red, "Red is chosen first.")
        let canvas = element("mobile-photo-editor")
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
        wait(for: selected, on: orange, "A tap in the photo chooses its color.")

        app.buttons["editor-control-mixer.orange.saturation"].tap()
        let saturation = app.buttons["editor-value-mixer.orange.saturation"]
        XCTAssertTrue(saturation.waitForExistence(timeout: 5))
        // The scale sits just under the readout row.
        let middle = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: app.frame.midX, dy: saturation.frame.maxY + 30))
        middle.press(forDuration: 0.1, thenDragTo: middle.withOffset(CGVector(dx: -80, dy: 0)))
        wait(for: NSPredicate(format: "value != %@", "0"), on: saturation, "A drag sets the value.")
        attachEditorScreenshot(named: "mixer")
        undo.tap()
        wait(for: NSPredicate(format: "value == %@", "0"), on: saturation, "One undo per drag.")

        // An entry left open on one color closes without reaching the next.
        saturation.tap()
        let field = app.textFields["Orange Saturation"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("25")
        // The keyboard covers the swatches, so the photo chooses the next color.
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).tap()
        let blueSaturation = app.buttons["editor-value-mixer.blue.saturation"]
        XCTAssertTrue(blueSaturation.waitForExistence(timeout: 5))
        XCTAssertEqual(blueSaturation.value as? String, "0")
        red.tap()
        wait(for: selected, on: red, "A swatch chooses its color.")

        app.buttons["editor-tab-grading"].tap()
        let wheel = app.descendants(matching: .any)["Highlights color grading wheel"].firstMatch
        XCTAssertTrue(wheel.waitForExistence(timeout: 5))
        let neutral = try XCTUnwrap(wheel.value as? String)
        wheel.tap()
        let hue = app.buttons["editor-value-grading.highlights.hue"]
        XCTAssertTrue(hue.waitForExistence(timeout: 5), "A tap chooses the wheel.")
        XCTAssertEqual(wheel.value as? String, neutral, "A tap writes nothing.")
        let start = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.7))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -50)))
        XCTAssertNotEqual(wheel.value as? String, neutral, "A drag sets hue and saturation.")
        attachEditorScreenshot(named: "grading")
        let reset = app.buttons["editor-reset-grading"]
        XCTAssertTrue(reset.isEnabled)
        undo.tap()
        wait(
            for: NSPredicate(format: "value == %@", neutral), on: wheel,
            "One undo should remove the whole drag.")
        XCTAssertFalse(reset.isEnabled)
    }

    /// Copy, paste onto another photo and undo through the toolbar menu. The selective sheet must
    /// also keep its actions on screen in landscape, where the category list is taller than the
    /// window. `isHittable` stays true for a clipped button, so the frames are compared.
    func testEditTransferPastesOntoAnotherPhotoAndSelectiveSheetFitsLandscape() throws {
        let library = ["-kromora-ui-test-library", UUID().uuidString]
        for (index, color) in [UIColor.systemIndigo, UIColor.systemOrange].enumerated() {
            let jpeg = try fixtureJPEG(color: color)
            app.terminate()
            app.launchArguments =
                library + ["-kromora-ui-test-import-jpeg", jpeg.base64EncodedString()]
            app.launch()
            let photos = app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS %@", "kromora-ui-test-import"))
            wait(
                for: NSPredicate { _, _ in photos.count > index }, on: photos.firstMatch,
                "Import \(index + 1) should reach the grid.")
        }
        openPhotoInEditor(gridElement(containing: ["kromora-ui-test-import"]))
        chooseTool("Light")
        let exposure = app.buttons["editor-value-light.exposure"]
        XCTAssertTrue(exposure.waitForExistence(timeout: 5))
        exposure.tap()
        let field = app.textFields["Exposure"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("1\n")
        XCTAssertTrue(exposure.waitForExistence(timeout: 5))

        chooseShareAction("Copy All Edits")
        element("mobile-photo-editor").swipeLeft()
        wait(
            for: NSPredicate(format: "value == %@", "0.00"), on: exposure,
            "The second photo starts unedited.")
        chooseShareAction("Paste Edits")
        wait(
            for: NSPredicate(format: "value == %@", "+1.00"), on: exposure,
            "Paste applies the copied exposure.")
        app.buttons["mobile-edit-undo"].tap()
        wait(
            for: NSPredicate(format: "value == %@", "0.00"), on: exposure,
            "One undo removes the whole paste.")

        chooseShareAction("Copy Selected Edits…")
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        wait(
            for: NSPredicate { [app] _, _ in app.frame.width > app.frame.height }, on: app,
            "The app should rotate.")
        for button in [cancel, app.buttons["Copy"]] {
            wait(
                for: NSPredicate { [app] _, _ in
                    button.isHittable && app.frame.contains(button.frame)
                }, on: button, "The sheet actions stay on screen.")
        }
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
    }

    /// Hardware keys on iPad: shortcuts reach the current photo, and a focused text field keeps
    /// its keys. Escape and held-modifier taps are not covered here: XCTest delivers neither.
    func testPadKeyboardShortcutsAndTextEntry() throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad, "Keyboard shortcuts are checked on iPad.")
        let size = CGSize(width: 640, height: 480)
        var arguments = ["-kromora-ui-test-library", UUID().uuidString]
        for color in [UIColor.systemIndigo, UIColor.systemOrange] {
            let image = UIGraphicsImageRenderer(size: size).image { context in
                color.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
            arguments += ["-kromora-ui-test-import-jpeg", jpeg.base64EncodedString()]
        }
        app.launchArguments = arguments
        app.launch()

        let first = gridElement(containing: ["kromora-ui-test-import-1"])
        let second = gridElement(containing: ["kromora-ui-test-import-2"])
        XCTAssertTrue(second.waitForExistence(timeout: 30))
        first.tap()
        app.typeKey("5", modifierFlags: [])
        wait(
            for: NSPredicate(format: "label CONTAINS %@", "rated 5 of 5"), on: first,
            "A digit rates the selected photo.")

        app.typeKey(.rightArrow, modifierFlags: [])
        wait(
            for: NSPredicate(format: "label CONTAINS %@", "current photo"), on: second,
            "Right arrow selects the next photo.")

        app.buttons["Search"].tap()
        let search = app.textFields["Search photos"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        // P is Pick, and is in both names, so the grid keeps showing them.
        app.typeKey("p", modifierFlags: [])
        wait(
            for: NSPredicate(format: "value == %@", "p"), on: search,
            "A focused field keeps the letter.")
        XCTAssertFalse(second.label.contains("picked"), "No shortcut fires while typing.")
        app.buttons["Close search"].tap()
        wait(
            for: NSPredicate(format: "exists == false"), on: app.keyboards.firstMatch,
            "Closing search puts the keyboard away.")
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        // The placeholder is grey; both fixtures are saturated.
        for cell in [first, second] {
            XCTAssertGreaterThan(
                try centerChroma(of: cell), 60, "Closing search leaves the thumbnails showing.")
        }

        app.typeKey("e", modifierFlags: [])
        let editor = element("mobile-photo-editor")
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "E opens the selected photo.")
        app.typeKey("c", modifierFlags: [])
        let crop = element("mobile-crop-workspace")
        XCTAssertTrue(crop.waitForExistence(timeout: 10), "C starts cropping.")
        // XCTest's Escape never reaches the app on the simulator, so the crop is closed by touch.
        app.buttons["crop-cancel"].tap()
        wait(for: NSPredicate(format: "exists == false"), on: crop, "Cancel closes the crop.")
        app.typeKey("g", modifierFlags: [])
        XCTAssertTrue(
            app.buttons["Edit Photo"].waitForExistence(timeout: 10), "G returns to the Library.")
    }

    /// Selects a library photo when supplied, then enters its editor through the app action.
    @discardableResult
    private func openPhotoInEditor(_ photo: XCUIElement? = nil) -> XCUIElement {
        photo?.tap()
        let edit = app.buttons["Edit Photo"]
        XCTAssertTrue(
            edit.waitForExistence(timeout: 10), "The selected photo should offer Edit Photo.")
        edit.tap()
        let editor = element("mobile-photo-editor")
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "Edit Photo should open the editor.")
        return editor
    }

    /// Selects a named editor tool after waiting for the control to appear.
    private func chooseTool(_ name: String) {
        let tool = app.buttons[name].firstMatch
        XCTAssertTrue(tool.waitForExistence(timeout: 10), "Missing editor tool \(name).")
        tool.tap()
    }

    private func chooseShareAction(_ name: String) {
        let share = app.buttons["mobile-editor-share"]
        XCTAssertTrue(share.waitForExistence(timeout: 10), "The editor should offer Share.")
        share.tap()
        let action = app.buttons[name]
        XCTAssertTrue(action.waitForExistence(timeout: 5), "Missing share action \(name).")
        action.tap()
    }

    /// Opens a dial tool's full panel from the end of its item row.
    private func openDetail(_ tool: String) {
        let more = app.buttons["editor-more-\(tool)"]
        XCTAssertTrue(more.waitForExistence(timeout: 10), "Missing the \(tool) panel.")
        // It ends the item row, which scrolls sideways.
        let origin = app.coordinate(withNormalizedOffset: .zero)
        // Asking a scrolled-off chip whether it is hittable is itself a failure, so read its frame.
        for _ in 0..<6 where !app.frame.contains(CGPoint(x: more.frame.midX, y: more.frame.midY)) {
            let y = more.frame.midY
            origin.withOffset(CGVector(dx: app.frame.maxX - 30, dy: y)).press(
                forDuration: 0.05,
                thenDragTo: origin.withOffset(CGVector(dx: 30, dy: y)))
        }
        more.tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
    }

    private func attachEditorScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    private func wait(for predicate: NSPredicate, on element: XCUIElement, _ message: String) {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(
            XCTWaiter().wait(for: [expectation], timeout: 30), .completed,
            "\(message) Value: \(element.exists ? String(describing: element.value) : "missing")")
    }

    private func gridElement(containing fragments: [String]) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSCompoundPredicate(
                andPredicateWithSubpredicates: fragments.map {
                    NSPredicate(format: "label CONTAINS %@", $0)
                } + [NSPredicate(format: "NOT identifier BEGINSWITH %@", "library-preview")])
        ).firstMatch
    }

    private func choose(_ action: String, on photo: XCUIElement) {
        photo.press(forDuration: 1)
        // The preview row has its own Pick button, so look only inside the presented menu.
        let actionButton = app.collectionViews.buttons[action]
        XCTAssertTrue(actionButton.waitForExistence(timeout: 5), "Missing action \(action)")
        actionButton.tap()
    }

    private func assertPreviewShows(_ name: String) {
        let preview = element("library-preview")
        wait(
            for: NSPredicate(format: "label BEGINSWITH %@ AND value == %@", name, "Ready"),
            on: preview, "The preview shows the tapped photo.")
    }
}
