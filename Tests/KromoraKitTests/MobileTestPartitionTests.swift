import Foundation
import XCTest

/// P1-07 (KRMA-1311): the common/Mac test partition and the iOS test bundles.
///
/// `Tests/KromoraKitTests` is one SwiftPM test target, so `swift test` discovers every suite on the
/// Mac exactly as before. The Xcode project also compiles that same folder into a hostless iOS unit
/// bundle (`KromoraPortableTests`) minus a recorded exclusion list: the files that need AppKit, the
/// Mac composition, a host process, the source tree, a Mac-only API or a Mac GPU. The simulator build
/// is the authority on what compiles; these checks keep the recorded list honest and stop the
/// portable bundle from silently shrinking. They read the source tree, so this suite is itself on the
/// exclusion list and runs on the Mac host only.
final class MobileTestPartitionTests: XCTestCase {
    private static let bundleName = "KromoraPortableTests"
    private static let uiBundleName = "KromoraMobileUITests"

    /// Suites the roadmap names as the first common cases. They must stay in the portable bundle.
    private static let requiredPortableFiles = [
        "EditDocumentTests.swift", "EditDocumentIdentityTests.swift", "PackagePathTests.swift",
        "RAWDevelopSettingsTests.swift", "LibraryShellStateTests.swift",
    ]

    /// A floor under the number of Swift files the portable bundle compiles. It exists to catch an
    /// accidental mass exclusion, not to pin an exact count, so it is deliberately below the real one.
    private static let portableFileFloor = 120

    private var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private var testsRoot: URL {
        packageRoot.appendingPathComponent("Tests/KromoraKitTests", isDirectory: true)
    }

    private func read(_ relativePath: String) throws -> String {
        try String(contentsOf: packageRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// Every Swift file under the test folder, as a path relative to it.
    private func testSwiftFiles() throws -> [String] {
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: testsRoot, includingPropertiesForKeys: nil))
        return enumerator.compactMap { ($0 as? URL) }
            .filter { $0.pathExtension == "swift" }
            .map { String($0.path.dropFirst(testsRoot.path.count + 1)) }
            .sorted()
    }

    /// The paths the project excludes from the portable bundle.
    private func portableExclusions() throws -> [String] {
        let project = try read("Kromora.xcodeproj/project.pbxproj")
        let objects = try NSRegularExpression(
            pattern:
                #"(?s)isa = PBXFileSystemSynchronizedBuildFileExceptionSet;(.*?)\n\t\t\};"#)
        let range = NSRange(project.startIndex..., in: project)
        for match in objects.matches(in: project, range: range) {
            guard let bodyRange = Range(match.range(at: 1), in: project) else { continue }
            let body = String(project[bodyRange])
            guard body.contains("/* \(Self.bundleName) */") else { continue }
            let list = try XCTUnwrap(
                body.components(separatedBy: "membershipExceptions = (").last?
                    .components(separatedBy: ");").first)
            return list.split(whereSeparator: \.isNewline)
                .map {
                    $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t,\""))
                }
                .filter { !$0.isEmpty }
        }
        XCTFail("The project must define an exception set for \(Self.bundleName).")
        return []
    }

    func testPortableBundleCompilesTheSwiftPMTestFolderThroughOneSynchronizedGroup() throws {
        let project = try read("Kromora.xcodeproj/project.pbxproj")

        XCTAssertTrue(project.contains("path = Tests/KromoraKitTests;"))
        XCTAssertTrue(
            project.contains("productType = \"com.apple.product-type.bundle.unit-test\";"),
            "\(Self.bundleName) is a unit-test bundle with no host application.")
        XCTAssertTrue(
            project.contains("productType = \"com.apple.product-type.bundle.ui-testing\";"),
            "\(Self.uiBundleName) is a UI-test bundle.")
        XCTAssertFalse(
            project.contains("TEST_HOST"),
            "The portable bundle is hostless; only the UI bundle drives the app, through its target dependency."
        )

        let sources = try XCTUnwrap(
            project.components(separatedBy: "/* Begin PBXSourcesBuildPhase section */").last?
                .components(separatedBy: "/* End PBXSourcesBuildPhase section */").first)
        XCTAssertFalse(
            sources.contains(".swift"),
            "Test sources come from the synchronized folders, never hand-listed build files.")
    }

    func testExclusionListNamesOnlyFilesThatExist() throws {
        let exclusions = try portableExclusions()
        XCTAssertFalse(exclusions.isEmpty)
        XCTAssertEqual(exclusions.count, Set(exclusions).count, "An exclusion is listed once.")
        for path in exclusions {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: testsRoot.appendingPathComponent(path).path),
                "\(path) is excluded from \(Self.bundleName) but does not exist; remove the stale entry."
            )
        }
    }

    func testFilesThatNeedTheMacAreExcludedFromThePortableBundle() throws {
        let excluded = Set(try portableExclusions())
        let macOnly: [(needle: String, reason: String)] = [
            ("import AppKit", "AppKit is not on iOS"),
            ("import Cocoa", "Cocoa is not on iOS"),
            ("Process()", "a host subprocess cannot run in an iOS test bundle"),
            ("withSecurityScope", "security-scoped bookmarks are a Mac sandbox API"),
        ]
        for path in try testSwiftFiles() where path != "MobileTestPartitionTests.swift" {
            let text = try String(
                contentsOf: testsRoot.appendingPathComponent(path), encoding: .utf8)
            // A mention inside `#if os(macOS)` compiles out on iOS, and so does one inside `#if DEBUG`,
            // which the Xcode project's Debug configuration does not define. Only an unguarded file
            // that names one of these must be excluded.
            let isGuarded = text.contains("#if os(macOS)") || text.contains("#if DEBUG")
            for (needle, reason) in macOnly where text.contains(needle) && !isGuarded {
                XCTAssertTrue(
                    excluded.contains(path),
                    "\(path) uses \(needle) (\(reason)); exclude it from \(Self.bundleName).")
            }
        }
    }

    /// Test classes declared in a file.
    private func suites(in text: String) throws -> [String] {
        let pattern = try NSRegularExpression(
            pattern:
                #"(?m)^\s*(?:@MainActor\s+)?(?:final\s+)?class\s+(\w+)\s*:\s*(?:XCTestCase|TempDirectoryTestCase)"#
        )
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    func testSourceTreeScansAreExcludedOrSkippedByMethod() throws {
        // A test that builds a path to Sources/, scripts/ or docs/ from `#filePath` is a structural
        // check of the Mac checkout. It passes on a simulator only because the simulator shares the
        // host file system, so it stays a host check: the file is excluded, or the suite's source-scanning
        // methods are skipped by name in both plans.
        let excluded = Set(try portableExclusions())
        let plans = [
            try skippedTests(inPlan: Self.bundleName),
            try skippedTests(inPlan: "KromoraPortableRender"),
        ]
        // Fixtures.swift keeps a checkout path only to find the optional local RAW folder.
        for path in try testSwiftFiles() where path != "Fixtures.swift" && !excluded.contains(path)
        {
            let text = try String(
                contentsOf: testsRoot.appendingPathComponent(path), encoding: .utf8)
            guard text.contains("URL(fileURLWithPath: #filePath)") else { continue }
            let fileSuites = try suites(in: text)
            for plan in plans {
                XCTAssertTrue(
                    fileSuites.contains { suite in
                        plan.contains { $0 == suite || $0.hasPrefix("\(suite)/") }
                    },
                    "\(path) reads the source tree; skip its scanning methods in both plans or exclude the file."
                )
            }
        }
    }

    func testTheSourceTreeAndProjectInvariantSuitesStayOnTheMacHost() throws {
        let excluded = Set(try portableExclusions())
        for path in [
            "PackageSettingsTests.swift", "XcodeProjectInvariantTests.swift",
            "ModelDependencyTests.swift",
            "MobileTestPartitionTests.swift", "IOSPresentationProbeTests.swift",
        ] {
            XCTAssertTrue(
                excluded.contains(path), "\(path) reads the source tree or launches a host process."
            )
        }
    }

    func testTheFirstCommonSuitesAndAFloorOfFilesStayPortable() throws {
        let excluded = Set(try portableExclusions())
        for file in Self.requiredPortableFiles {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: testsRoot.appendingPathComponent(file).path),
                file)
            XCTAssertFalse(
                excluded.contains(file), "\(file) is a roadmap common suite; keep it portable.")
        }
        let portable = try testSwiftFiles().filter { !excluded.contains($0) }
        XCTAssertGreaterThanOrEqual(
            portable.count, Self.portableFileFloor,
            "Only \(portable.count) test files compile for iOS; a mass exclusion shrinks mobile coverage."
        )
    }

    func testResourceFoldersStayOutOfThePortableBundle() throws {
        // The SwiftPM target copies Resources/ and PerformanceBaselines/ and resolves them through
        // `Bundle.module`. The Xcode bundle has no equivalent, so every file in them is excluded rather
        // than being flattened into the test bundle, where two manifest.json files would collide.
        let excluded = Set(try portableExclusions())
        for folder in ["Resources", "PerformanceBaselines"] {
            let url = testsRoot.appendingPathComponent(folder, isDirectory: true)
            guard
                let enumerator = FileManager.default.enumerator(
                    at: url, includingPropertiesForKeys: [.isRegularFileKey])
            else { continue }
            for case let file as URL in enumerator
            where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                let path = String(file.path.dropFirst(testsRoot.path.count + 1))
                XCTAssertTrue(
                    excluded.contains(path), "\(path) must be excluded from \(Self.bundleName).")
            }
        }
    }

    /// The skipped identifiers of a test plan, as `Suite` or `Suite/method()` strings.
    private func skippedTests(inPlan name: String) throws -> Set<String> {
        let data = try Data(
            contentsOf: packageRoot.appendingPathComponent("Config/\(name).xctestplan"))
        let plan = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let targets = try XCTUnwrap(plan["testTargets"] as? [[String: Any]])
        XCTAssertEqual(targets.count, 1, "\(name) selects tests of one bundle.")
        let target = try XCTUnwrap(targets.first?["target"] as? [String: Any])
        XCTAssertEqual(target["name"] as? String, Self.bundleName)
        return Set(try XCTUnwrap(targets.first?["skippedTests"] as? [String]))
    }

    func testTheRequiredPlanSkipsEverythingTheRenderPlanSkipsAndMore() throws {
        let required = try skippedTests(inPlan: Self.bundleName)
        let render = try skippedTests(inPlan: "KromoraPortableRender")
        let uncovered = render.filter { entry in
            !required.contains(entry) && !required.contains(String(entry.split(separator: "/")[0]))
        }
        XCTAssertTrue(
            uncovered.isEmpty,
            "The render plan runs the real-engine lane on top of the required plan, so it may only skip less: \(uncovered.sorted())."
        )
        XCTAssertFalse(required.isEmpty)

        // Opt-in RAW-fixture and benchmark methods stay out of both plans, as they do on the Mac.
        for plan in [required, render] {
            XCTAssertTrue(plan.contains("LiveEditReleaseReplayTests"))
            XCTAssertTrue(plan.contains("RAWColorRoutingRenderTests"))
            // Mac process identity is unknown on iOS, so these three cannot pass until the mobile lease policy (P2-02).
            XCTAssertTrue(
                plan.contains(
                    "PortablePackageTransactionTests/testLiveRemoteAndReusedPIDIdentityClassification()"
                ))
        }
        // The required plan is the value, codec and model lane: it leaves the real Core Image and
        // render-engine suites to the render plan.
        XCTAssertTrue(required.contains("RenderEngineProcessingPrefixAcceptanceTests"))
        XCTAssertFalse(render.contains("RenderEngineProcessingPrefixAcceptanceTests"))
    }

    func testThePortableSchemeNamesTheRequiredPlanAsItsDefault() throws {
        let scheme = try read(
            "Kromora.xcodeproj/xcshareddata/xcschemes/\(Self.bundleName).xcscheme")
        let references = scheme.components(separatedBy: "<TestPlanReference").dropFirst()
        XCTAssertEqual(references.count, 2)
        let first = try XCTUnwrap(references.first)
        XCTAssertTrue(first.contains("Config/\(Self.bundleName).xctestplan"))
        XCTAssertTrue(first.contains("default = \"YES\""))
        XCTAssertTrue(
            try XCTUnwrap(references.last).contains("Config/KromoraPortableRender.xctestplan"))
    }

    func testIOSTestBundlesUseTheSimulatorConfigurationAndNoMacSettings() throws {
        let config = try read("Config/MobileTests.xcconfig")
        XCTAssertFalse(
            config.contains("#include"),
            "MobileTests.xcconfig must not inherit the Mac configuration.")
        let values = Dictionary(
            config.split(whereSeparator: \.isNewline).compactMap { line -> (String, String)? in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), let equals = trimmed.firstIndex(of: "=") else {
                    return nil
                }
                return (
                    trimmed[..<equals].trimmingCharacters(in: .whitespaces),
                    trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                )
            }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(values["SDKROOT"], "iphoneos")
        XCTAssertEqual(
            values["SUPPORTED_PLATFORMS"], "iphonesimulator",
            "Test bundles need no signing or device.")
        XCTAssertEqual(values["IPHONEOS_DEPLOYMENT_TARGET"], "26.0")
        XCTAssertEqual(values["ARCHS"], "arm64")
        XCTAssertEqual(values["SWIFT_VERSION"], "6.0")
        XCTAssertEqual(values["TARGETED_DEVICE_FAMILY"], "1,2")
        for macOnly in [
            "MACOSX_DEPLOYMENT_TARGET", "ENABLE_APP_SANDBOX", "ENABLE_HARDENED_RUNTIME",
            "CODE_SIGN_ENTITLEMENTS",
        ] {
            XCTAssertNil(values[macOnly], "\(macOnly) belongs only to Base.xcconfig.")
        }
        let appIdentifier = try read("Config/MobileBase.xcconfig")
        XCTAssertTrue(
            appIdentifier.contains("PRODUCT_BUNDLE_IDENTIFIER = com.last8.kromora.photo\n"),
            "Test bundles carry their own identifier; the app keeps the shared one.")
        XCTAssertNotEqual(values["PRODUCT_BUNDLE_IDENTIFIER"], "com.last8.kromora.photo")
    }

    func testSharedSchemesRunTheRightBundles() throws {
        let portable = try read(
            "Kromora.xcodeproj/xcshareddata/xcschemes/\(Self.bundleName).xcscheme")
        XCTAssertTrue(portable.contains("BlueprintName = \"\(Self.bundleName)\""))
        XCTAssertFalse(
            portable.contains("BlueprintName = \"KromoraMobile\""),
            "The portable scheme runs no app.")
        XCTAssertFalse(portable.contains("BlueprintName = \"Kromora\""))

        let mobile = try read("Kromora.xcodeproj/xcshareddata/xcschemes/KromoraMobile.xcscheme")
        XCTAssertTrue(
            mobile.contains("BlueprintName = \"\(Self.uiBundleName)\""),
            "KromoraMobile.xcscheme must run \(Self.uiBundleName).")
        let mac = try read("Kromora.xcodeproj/xcshareddata/xcschemes/Kromora.xcscheme")
        XCTAssertFalse(mac.contains("Tests\""), "The Mac scheme runs no iOS test bundle.")
    }

    func testMobileCIEntryPointAndHostedJobStayWired() throws {
        // KRMA-1312: scripts/ci-mobile.sh is the one local/hosted mobile entry point, and the
        // hosted `mobile` job runs it with explicit models and a retained evidence artifact.
        // The generic destinations must stay signing-disabled; a signed or device-install path
        // would add an account prerequisite to a lane that needs none.
        let script = try read("scripts/ci-mobile.sh")
        for needle in [
            "generic/platform=iOS'", "generic/platform=iOS Simulator",
            "CODE_SIGNING_ALLOWED=NO", "SWIFT_TREAT_WARNINGS_AS_ERRORS=YES",
            "KROMORA_PHONE_SIM_ID", "KROMORA_PAD_SIM_ID", "KROMORA_MOBILE_RUN_DIR",
            "KROMORA_MOBILE_RUNTIME_ID", "wall-clock", "verify-mobile-app.sh",
        ] {
            XCTAssertTrue(script.contains(needle), "ci-mobile.sh must contain \(needle)")
        }
        XCTAssertFalse(
            script.contains("-allowProvisioningUpdates"),
            "The unsigned lane must never provision.")
        let workflow = try read(".github/workflows/ci.yml")
        XCTAssertTrue(workflow.contains("\n  mobile:\n"), "ci.yml must define the mobile job.")
        for needle in [
            "scripts/ci-mobile.sh build", "scripts/ci-mobile.sh verify",
            "scripts/ci-mobile.sh audit", "scripts/ci-mobile.sh test",
            "scripts/ci-mobile.sh smoke", "KROMORA_PHONE_MODEL", "KROMORA_PAD_MODEL",
            "retention-days: 30", "upload-artifact",
        ] {
            XCTAssertTrue(workflow.contains(needle), "ci.yml mobile job must contain \(needle)")
        }
    }

    func testFoundationGateEntryPointStaysWired() throws {
        // KRMA-1313: scripts/ci-foundation.sh is the one integrated Mac + mobile gate entry
        // point Phase 2 reuses. It must orchestrate the existing entry points (never a copy
        // of their logic), keep the mobile half unsigned, and record evidence under
        // artifacts/foundation-gate/ with the mobile run in artifacts/mobile-ci/.
        let script = try read("scripts/ci-foundation.sh")
        for needle in [
            "scripts/check-swift-format.sh", "scripts/ci-tests.sh warning-gate",
            "scripts/ci-tests.sh warning-gate-selftest", "scripts/ci-tests.sh verify",
            "scripts/ci-tests.sh fast", "scripts/ci-tests.sh serial",
            "scripts/app-store-build.sh verify", "scripts/verify-app-icon.sh",
            "scripts/verify-app-signature.sh", "scripts/ci-mobile.sh all",
            "KROMORA_FOUNDATION_RUN_DIR", "artifacts/foundation-gate",
            "artifacts/mobile-ci",
        ] {
            XCTAssertTrue(script.contains(needle), "ci-foundation.sh must contain \(needle)")
        }
        XCTAssertFalse(
            script.contains("-allowProvisioningUpdates"),
            "The foundation gate must never provision a signing profile.")
        XCTAssertFalse(
            script.contains("CODE_SIGNING_ALLOWED=YES"),
            "The foundation gate must never re-enable signing.")
    }

    func testUITestBundleHoldsOnlyTestCodeAndNeverLinksTheKit() throws {
        let folder = packageRoot.appendingPathComponent(Self.uiBundleName, isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".swift") }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(
                text.contains("import KromoraKit"),
                "\(file): UI tests drive the app, not the module.")
            XCTAssertFalse(text.contains("@testable"), file)
            XCTAssertTrue(text.contains("XCUIApplication"), file)
        }
    }
}
