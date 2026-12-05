import XCTest
@testable import KromoraKit

final class KromoraAboutTests: XCTestCase {
    func testAboutMetadataUsesBundleValues() {
        let metadata = KromoraAboutMetadata(infoDictionary: [
            "CFBundleShortVersionString": "0.1.4",
            "KromoraGitCommit": "0123456789ab",
        ])

        XCTAssertEqual(metadata.version, "0.1.4")
        XCTAssertEqual(metadata.commitIdentifier, "0123456789ab")
        XCTAssertEqual(metadata.versionLabel, "Version 0.1.4 · 0123456789ab")
    }

    func testAboutMetadataFallsBackForMissingOrBlankDevelopmentValues() {
        let metadata = KromoraAboutMetadata(infoDictionary: [
            "CFBundleShortVersionString": "  ",
            "KromoraGitCommit": " \n",
        ])

        XCTAssertEqual(metadata.version, "Development build")
        XCTAssertNil(metadata.commitIdentifier)
        XCTAssertEqual(metadata.versionLabel, "Version Development build")
    }

    func testPackagedAboutLicenseMatchesTheRepositoryLicense() throws {
        let resourceURL = try XCTUnwrap(
            KromoraKitResourceBundle.url(forResource: "LICENSE", withExtension: "txt")
        )
        let packagedText = try String(contentsOf: resourceURL, encoding: .utf8)
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceText = try String(
            contentsOf: packageRoot.appendingPathComponent("LICENSE"),
            encoding: .utf8
        )

        XCTAssertEqual(packagedText, sourceText)
    }

    func testAboutMenuAndWindowArePresentForEveryBuildConfiguration() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let menuCommands = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/KromoraKit/Views/MenuCommands.swift"),
            encoding: .utf8
        )
        let scene = try String(
            contentsOf: packageRoot.appendingPathComponent(
                "Sources/KromoraKit/Presentation/KromoraScene.swift"
            ),
            encoding: .utf8
        )
        let app = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/Kromora/KromoraApp.swift"),
            encoding: .utf8
        )
        let appDelegate = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/KromoraKit/Presentation/KromoraAppDelegate.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(menuCommands.contains("CommandGroup(replacing: .appInfo)"))
        XCTAssertTrue(menuCommands.contains("Button(\"About Kromora\") { openWindow(id: KromoraAboutView.windowID) }"))
        XCTAssertTrue(scene.contains("Window(\"About Kromora\", id: KromoraAboutView.windowID)"))
        XCTAssertTrue(app.contains("@NSApplicationDelegateAdaptor(KromoraAppDelegate.self)"))
        XCTAssertTrue(appDelegate.contains("appearanceController.start()"))
    }

    func testAboutShowsConciseLUTLicenseDisclosureWithoutInventory() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let aboutView = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/KromoraKit/Views/KromoraAboutView.swift"),
            encoding: .utf8
        )
        let xcodeProject = try String(
            contentsOf: packageRoot.appendingPathComponent("Kromora.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )
        let xcodeConfig = try String(
            contentsOf: packageRoot.appendingPathComponent("Config/Base.xcconfig"),
            encoding: .utf8
        )
        let appInfoPlist = try String(
            contentsOf: packageRoot.appendingPathComponent("Kromora/Info.plist"),
            encoding: .utf8
        )
        let buildLauncher = try String(
            contentsOf: packageRoot.appendingPathComponent("scripts/app-store-build.sh"),
            encoding: .utf8
        )

        XCTAssertTrue(aboutView.contains("Image(nsImage: NSApplication.shared.applicationIconImage)"))
        XCTAssertTrue(aboutView.contains("Text(\"Kromora\")"))
        XCTAssertFalse(aboutView.contains("look.attribution"))
        XCTAssertTrue(xcodeProject.contains("path = Kromora;"))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: packageRoot.appendingPathComponent("Kromora/Kromora.icon/icon.json").path
        ))
        XCTAssertTrue(xcodeConfig.contains("ASSETCATALOG_COMPILER_APPICON_NAME = Kromora"))
        XCTAssertTrue(xcodeConfig.contains("KROMORA_GIT_COMMIT ="))
        XCTAssertTrue(appInfoPlist.contains("<string>$(KROMORA_GIT_COMMIT)</string>"))
        XCTAssertTrue(buildLauncher.contains("git rev-parse --short=12 HEAD"))
        XCTAssertTrue(buildLauncher.contains("KROMORA_GIT_COMMIT=$git_commit"))
    }

    func testAcknowledgementsAndLicenseContent() throws {
        let acknowledgement = KromoraAboutContent.starterLooksAcknowledgement()
        XCTAssertTrue(acknowledgement.contains("Starter Looks are original Kromora assets"))
        XCTAssertTrue(KromoraAboutContent.lutzyCredit.contains("LUTzy by tsvb"))
        XCTAssertTrue(KromoraAboutContent.copyright.contains("Last8 LLC"))

        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let repoLicense = try String(
            contentsOf: packageRoot.appendingPathComponent("LICENSE"), encoding: .utf8
        )
        XCTAssertEqual(KromoraAboutContent.licenseText(), repoLicense)
    }

    func testAboutOffersBothModalEntryPoints() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let aboutView = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/KromoraKit/Views/KromoraAboutView.swift"),
            encoding: .utf8
        )
        let scene = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/KromoraKit/Presentation/KromoraScene.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(aboutView.contains("Button(\"Acknowledgements\")"))
        XCTAssertTrue(aboutView.contains("Button(\"Open Source License\")"))
        XCTAssertTrue(aboutView.contains("KromoraAboutModal(title: \"Acknowledgements\")"))
        XCTAssertTrue(aboutView.contains("KromoraAboutModal(title: \"Open Source License\")"))
        XCTAssertTrue(aboutView.contains("Button(\"Done\")"))
        XCTAssertTrue(scene.contains(".frame(width: 532, height: 260)"))
        XCTAssertTrue(scene.contains(".windowResizability(.contentSize)"))
    }
}
