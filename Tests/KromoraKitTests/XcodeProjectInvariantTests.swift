import XCTest
@testable import KromoraKit

/// Keeps the standalone Xcode project as a packaging layer over the Swift package.
final class XcodeProjectInvariantTests: XCTestCase {

    private static let invariant = "All application functionality belongs in KromoraKit"

    private var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    func testSandboxEntitlementsAllowPhotoKit() throws {
        guard let text = readText(at: packageRoot.appendingPathComponent("Kromora/Kromora.entitlements")) else { return }
        XCTAssertTrue(text.contains("com.apple.security.personal-information.photos-library"),
                      "PhotoKit is denied in the sandbox without the Photos library entitlement.")
    }

    // MARK: Strict entitlement checker contract

    private static let intendedEntitlements: [String: Bool] = [
        "com.apple.security.app-sandbox": true,
        "com.apple.security.files.user-selected.read-write": true,
        "com.apple.security.files.bookmarks.app-scope": true,
        "com.apple.security.assets.pictures.read-write": true,
        "com.apple.security.personal-information.photos-library": true,
    ]

    func testEntitlementCheckerAcceptsSourceEntitlementsAndIntendedSet() throws {
        let source = packageRoot.appendingPathComponent("Kromora/Kromora.entitlements")
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        XCTAssertEqual(try runEntitlementChecker(on: source).status, 0)
        XCTAssertEqual(try runEntitlementChecker(on: writeEntitlements(Self.intendedEntitlements)).status, 0)
    }

    func testEntitlementCheckerRejectsUnexpectedMissingAndFalseEntitlements() throws {
        var extra = Self.intendedEntitlements
        extra["com.apple.security.network.client"] = true
        let unexpected = try runEntitlementChecker(on: writeEntitlements(extra))
        XCTAssertNotEqual(unexpected.status, 0)
        XCTAssertTrue(unexpected.output.contains("network.client"))

        var missing = Self.intendedEntitlements
        missing["com.apple.security.personal-information.photos-library"] = nil
        XCTAssertNotEqual(try runEntitlementChecker(on: writeEntitlements(missing)).status, 0)

        var disabled = Self.intendedEntitlements
        disabled["com.apple.security.personal-information.photos-library"] = false
        XCTAssertNotEqual(try runEntitlementChecker(on: writeEntitlements(disabled)).status, 0)
    }

    private func writeEntitlements(_ entitlements: [String: Bool]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kromora-entitlements-\(UUID().uuidString).plist")
        try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func runEntitlementChecker(on plist: URL) throws -> (status: Int32, output: String) {
        let script = packageRoot.appendingPathComponent("scripts/check-sandbox-entitlements.py")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", script.path, plist.path, "test"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The two native app targets and the one folder each owns. The Mac target is `Kromora`; the
    /// iPhone and iPad target is `KromoraMobile`.
    private static let appTargets: [(target: String, folder: String)] = [
        ("Kromora", "Kromora"), ("KromoraMobile", "KromoraMobile"),
    ]

    func testSynchronizedFolderIsEachTargetsOnlySourceOfFiles() throws {
        guard let project = readText(at: xcodeProjectURL) else { return }
        for (targetName, folder) in Self.appTargets {
            guard
                let nativeTargets = section("PBXNativeTarget", in: project),
                let targetID = try captures(
                    "(?m)^\\s*([A-F0-9]+)\\s+/\\* \(targetName) \\*/ = \\{",
                    in: nativeTargets
                ).first,
                let target = try objectBody(targetID, in: nativeTargets, isa: "PBXNativeTarget"),
                let synchronizedGroups = try firstCapture(
                    #"(?s)fileSystemSynchronizedGroups\s*=\s*\((.*?)\);"#,
                    in: target
                ),
                let rootGroups = section("PBXFileSystemSynchronizedRootGroup", in: project)
            else {
                XCTFail("\(Self.invariant): the \(targetName) target must use a file-system synchronized group.")
                continue
            }

            let groupIDs = try captures(#"\b[A-F0-9]{24}\b"#, in: synchronizedGroups, captureGroup: 0)
            XCTAssertEqual(
                groupIDs.count, 1, "\(Self.invariant): \(targetName) may own exactly one synchronized group.")
            for groupID in groupIDs {
                guard let group = try objectBody(groupID, in: rootGroups, isa: "PBXFileSystemSynchronizedRootGroup") else {
                    XCTFail("\(Self.invariant): the synchronized group must resolve.")
                    continue
                }
                XCTAssertEqual(
                    try firstCapture(#"\bpath\s*=\s*"?([^";\n]+)"?;"#, in: group),
                    folder,
                    "\(Self.invariant): \(targetName)'s synchronized group must be the \(folder)/ folder."
                )
            }
        }

        // Hand-added file entries would bypass the folder-content invariant, so only each app target's
        // KromoraKit framework link, plus the one link of the portable iOS test bundle (KRMA-1311), may
        // appear as a build file, and no phase may list sources.
        let buildFileLines = (section("PBXBuildFile", in: project) ?? "")
            .split(whereSeparator: \.isNewline)
            .filter { $0.contains("isa = PBXBuildFile") }
        XCTAssertEqual(
            buildFileLines.count,
            Self.appTargets.count + 1,
            "\(Self.invariant): project.pbxproj may list only each target's KromoraKit package product as a build file."
        )
        XCTAssertTrue(buildFileLines.allSatisfy { $0.contains("productRef") })
        for phase in ["PBXSourcesBuildPhase", "PBXResourcesBuildPhase"] {
            guard let phaseSection = section(phase, in: project) else { continue }
            for files in try captures(#"(?s)files\s*=\s*\((.*?)\);"#, in: phaseSection) {
                XCTAssertTrue(
                    files.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "\(Self.invariant): \(phase) must stay empty; the synchronized folders supply files."
                )
            }
        }
        let fileReferences = section("PBXFileReference", in: project) ?? ""
        XCTAssertFalse(
            fileReferences.contains(".swift"),
            "\(Self.invariant): project.pbxproj may not reference Swift files directly."
        )
    }

    func testXcodeDependsOnlyOnTheKromoraKitPackageProduct() throws {
        guard let project = readText(at: xcodeProjectURL) else { return }
        for (targetName, _) in Self.appTargets {
            guard
                let nativeTargets = section("PBXNativeTarget", in: project),
                let targetID = try captures(
                    "(?m)^\\s*([A-F0-9]+)\\s+/\\* \(targetName) \\*/ = \\{",
                    in: nativeTargets
                ).first,
                let target = try objectBody(targetID, in: nativeTargets, isa: "PBXNativeTarget"),
                let dependencies = try firstCapture(#"(?s)packageProductDependencies\s*=\s*\((.*?)\);"#, in: target),
                let productSection = section("XCSwiftPackageProductDependency", in: project)
            else {
                XCTFail("\(Self.invariant): could not find \(targetName)'s Swift package dependencies.")
                continue
            }

            let dependencyIDs = try captures(#"\b[A-F0-9]{24}\b"#, in: dependencies, captureGroup: 0)
            var productNames: [String] = []
            for dependencyID in dependencyIDs {
                guard
                    let dependency = try objectBody(
                        dependencyID,
                        in: productSection,
                        isa: "XCSwiftPackageProductDependency"
                    ),
                    let productName = try firstCapture(#"\bproductName\s*=\s*([^;\s]+)\s*;"#, in: dependency)
                else {
                    XCTFail("\(Self.invariant): every package dependency must resolve to a product name.")
                    continue
                }
                productNames.append(productName)
            }

            XCTAssertEqual(
                productNames,
                ["KromoraKit"],
                "\(Self.invariant): KromoraKit must be \(targetName)'s only Swift package product."
            )
        }
    }

    func testEveryAppLauncherRemainsThin() throws {
        for relativePath in [
            "Sources/Kromora/KromoraApp.swift", "Kromora/KromoraApp.swift", "KromoraMobile/KromoraApp.swift",
        ] {
            guard let source = readText(at: packageRoot.appendingPathComponent(relativePath)) else { continue }
            let lineCount = source.split(whereSeparator: \.isNewline).count
            XCTAssertLessThanOrEqual(
                lineCount,
                30,
                "\(Self.invariant): \(relativePath) must remain at most 30 lines."
            )
        }
    }

    func testAppFoldersContainNoOtherSwiftFiles() throws {
        for (_, folder) in Self.appTargets {
            let appURL = packageRoot.appendingPathComponent(folder, isDirectory: true)
            guard let appSwiftFiles = swiftFiles(under: appURL) else { continue }

            XCTAssertEqual(
                appSwiftFiles,
                ["KromoraApp.swift"],
                "\(Self.invariant): \(folder)/ may contain no Swift source except KromoraApp.swift."
            )
        }
    }

    func testXcodeConfigurationExistsAndTargetsMacOS26Arm64() throws {
        let configDirectory = packageRoot.appendingPathComponent("Config", isDirectory: true)
        for name in ["Base.xcconfig", "Debug.xcconfig", "Release.xcconfig"] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: configDirectory.appendingPathComponent(name).path),
                "\(Self.invariant): Config/\(name) must exist."
            )
        }

        guard let baseConfig = readText(at: configDirectory.appendingPathComponent("Base.xcconfig")) else { return }
        let assignments = baseConfig.split(whereSeparator: \.isNewline).compactMap { line -> (String, String)? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"), let equals = trimmed.firstIndex(of: "=") else { return nil }
            let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: equals)...]
                .split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            return (key, value)
        }

        XCTAssertEqual(
            assignments.filter { $0.0 == "MACOSX_DEPLOYMENT_TARGET" }.map(\.1),
            ["26.0"],
            "\(Self.invariant): Base.xcconfig must set MACOSX_DEPLOYMENT_TARGET = 26.0."
        )
        XCTAssertEqual(
            assignments.filter { $0.0 == "ARCHS" }.map(\.1),
            ["arm64"],
            "\(Self.invariant): Base.xcconfig must set ARCHS = arm64."
        )
    }

    // MARK: Native iPhone and iPad target (KromoraMobile)

    /// Every `NAME = value` assignment in an xcconfig, in file order. A `//` that starts a comment is
    /// stripped from the value; a path such as `$(SRCROOT)/KromoraMobile/Info.plist` is not a comment.
    private func xcconfigAssignments(_ text: String) -> [(name: String, value: String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else {
                return nil
            }
            let name = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
            var value = String(trimmed[trimmed.index(after: equals)...])
            if let comment = value.range(of: " //") { value = String(value[..<comment.lowerBound]) }
            return (name, value.trimmingCharacters(in: .whitespaces))
        }
    }

    private func xcconfigValues(_ name: String, in text: String) -> [String] {
        xcconfigAssignments(text).filter { $0.name == name }.map(\.value)
    }

    func testMobileTargetIsNativeIPhoneAndIPadWithTheMacAppsIdentity() throws {
        let config = packageRoot.appendingPathComponent("Config", isDirectory: true)
        for name in ["MobileBase.xcconfig", "MobileDebug.xcconfig", "MobileRelease.xcconfig"] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: config.appendingPathComponent(name).path),
                "\(Self.invariant): Config/\(name) must exist.")
        }
        guard
            let mobile = readText(at: config.appendingPathComponent("MobileBase.xcconfig")),
            let mac = readText(at: config.appendingPathComponent("Base.xcconfig"))
        else { return }

        func single(_ name: String) -> String? {
            let values = xcconfigValues(name, in: mobile)
            XCTAssertEqual(values.count, 1, "MobileBase.xcconfig must assign \(name) exactly once.")
            return values.first
        }
        XCTAssertEqual(single("SDKROOT"), "iphoneos")
        XCTAssertEqual(single("SUPPORTED_PLATFORMS"), "iphoneos iphonesimulator", "No Mac Catalyst, no Mac.")
        XCTAssertEqual(single("TARGETED_DEVICE_FAMILY"), "1,2", "iPhone and iPad.")
        XCTAssertEqual(single("IPHONEOS_DEPLOYMENT_TARGET"), "26.0")
        XCTAssertEqual(single("ARCHS"), "arm64")
        XCTAssertEqual(single("SWIFT_VERSION"), "6.0")
        XCTAssertEqual(single("INFOPLIST_FILE"), "$(SRCROOT)/KromoraMobile/Info.plist")

        // Universal purchase needs one bundle identifier across platforms. Versions and builds come from
        // the shared file (testBothAppsTakeTheirVersionAndBuildFromOneFile).
        XCTAssertEqual(
            single("PRODUCT_BUNDLE_IDENTIFIER"), xcconfigValues("PRODUCT_BUNDLE_IDENTIFIER", in: mac).first,
            "The mobile app must carry the Mac app's bundle identifier.")

        // Orientations: iPhone has no upside-down portrait, iPad has all four, and iPad windows resize.
        let phone = Set((single("INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone") ?? "").split(separator: " "))
        XCTAssertEqual(
            phone,
            ["UIInterfaceOrientationPortrait", "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"])
        XCTAssertEqual(
            (single("INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad") ?? "").split(separator: " ").count, 4)
        XCTAssertTrue(
            xcconfigValues("INFOPLIST_KEY_UIRequiresFullScreen", in: mobile).isEmpty,
            "iPad windows must stay resizable.")

        // Each configuration file includes the mobile base and nothing from the Mac configuration.
        for name in ["MobileDebug.xcconfig", "MobileRelease.xcconfig"] {
            guard let text = readText(at: config.appendingPathComponent(name)) else { continue }
            let includes = text.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("#include") }
            XCTAssertEqual(includes.map(String.init), ["#include \"MobileBase.xcconfig\""], name)
        }
        let baseIncludes = mobile.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("#include") }
        XCTAssertEqual(
            baseIncludes.map(String.init), ["#include \"Version.xcconfig\"", "#include? \"Local.xcconfig\""],
            "MobileBase.xcconfig may include only the shared version file and the optional per-developer "
                + "file, never the Mac configuration.")
    }

    func testBothAppsTakeTheirVersionAndBuildFromOneFile() throws {
        let config = packageRoot.appendingPathComponent("Config", isDirectory: true)
        let version = try String(contentsOf: config.appendingPathComponent("Version.xcconfig"), encoding: .utf8)
        XCTAssertEqual(
            xcconfigAssignments(version).map(\.name), ["MARKETING_VERSION", "CURRENT_PROJECT_VERSION"],
            "Version.xcconfig carries the version and build and nothing platform-specific.")
        for name in ["Base.xcconfig", "MobileBase.xcconfig"] {
            let text = try String(contentsOf: config.appendingPathComponent(name), encoding: .utf8)
            XCTAssertTrue(text.contains("\n#include \"Version.xcconfig\"\n"), name)
            XCTAssertTrue(xcconfigValues("MARKETING_VERSION", in: text).isEmpty, name)
            XCTAssertTrue(xcconfigValues("CURRENT_PROJECT_VERSION", in: text).isEmpty, name)
        }
    }

    /// The privacy manifest must declare exactly the required-reason API categories the shared code and
    /// launcher use, so a new use of one fails here until the manifest and its reason are reviewed.
    func testMobilePrivacyManifestDeclaresTheRequiredReasonAPIsTheCodeUses() throws {
        let patterns = [
            "UserDefaults": #"UserDefaults|@AppStorage|@SceneStorage"#,
            "FileTimestamp":
                #"modificationDate|creationDate(Key)?\b|contentModificationDate|attributesOfItem|\b[fl]?stat(at)?\(|getattrlist"#,
            "SystemBootTime": #"systemUptime|mach_absolute_time"#,
            "DiskSpace": #"volume(Available|Total)Capacity|systemFreeSize|systemSize\b|\bf?stat(v)?fs\("#,
            "ActiveKeyboards": #"activeInputModes"#,
        ]
        var sources = ""
        for folder in ["Sources/KromoraKit", "KromoraMobile"] {
            let root = packageRoot.appendingPathComponent(folder)
            for path in try XCTUnwrap(swiftFiles(under: root)) {
                sources += try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            }
        }
        let used = try patterns.filter { _, pattern in
            try NSRegularExpression(pattern: pattern).firstMatch(
                in: sources, range: NSRange(sources.startIndex..., in: sources)) != nil
        }.map { "NSPrivacyAccessedAPICategory" + $0.key }

        let data = try Data(contentsOf: packageRoot.appendingPathComponent("KromoraMobile/PrivacyInfo.xcprivacy"))
        let manifest = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let declared = try XCTUnwrap(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        XCTAssertEqual(
            declared.compactMap { $0["NSPrivacyAccessedAPIType"] as? String }.sorted(), used.sorted())
        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((manifest["NSPrivacyCollectedDataTypes"] as? [Any])?.count, 0)
    }

    func testMacOnlySettingsStayOutOfTheMobileTargetAndIOSSettingsOutOfTheMacTarget() throws {
        guard
            let project = readText(at: xcodeProjectURL),
            let mobile = readText(at: packageRoot.appendingPathComponent("Config/MobileBase.xcconfig")),
            let mac = readText(at: packageRoot.appendingPathComponent("Config/Base.xcconfig"))
        else { return }

        let macOnly = [
            "MACOSX_DEPLOYMENT_TARGET", "ENABLE_APP_SANDBOX", "ENABLE_HARDENED_RUNTIME", "CODE_SIGN_ENTITLEMENTS",
            "CODE_SIGN_INJECT_BASE_ENTITLEMENTS", "INFOPLIST_KEY_NSPrincipalClass", "KROMORA_ALLOW_LIBRARY_OVERRIDE",
        ]
        let mobileNames = Set(xcconfigAssignments(mobile).map(\.name))
        XCTAssertEqual(
            mobileNames.intersection(macOnly), [],
            "Mac sandbox, entitlement, principal-class and verification-override settings belong only to Base.xcconfig.")
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(atPath: packageRoot.appendingPathComponent("KromoraMobile").path)
                .allSatisfy { !$0.hasSuffix(".entitlements") },
            "The mobile shell needs no entitlements; do not inherit the Mac sandbox set.")

        let iosNames = ["IPHONEOS_DEPLOYMENT_TARGET", "TARGETED_DEVICE_FAMILY", "SUPPORTED_PLATFORMS"]
        let macNames = Set(xcconfigAssignments(mac).map(\.name))
        XCTAssertEqual(macNames.intersection(iosNames), [], "Base.xcconfig is the macOS-only configuration.")

        // Platform and device settings come from the configuration files, never the project's own
        // build settings, except the Mac target's explicit macOS-only pin.
        XCTAssertFalse(project.contains("iphoneos"), "project.pbxproj must not name an iOS platform.")
        XCTAssertFalse(project.contains("TARGETED_DEVICE_FAMILY"))
        XCTAssertEqual(
            project.components(separatedBy: "SUPPORTED_PLATFORMS = macosx;").count - 1, 2,
            "The Mac target must be macOS only in both configurations.")
    }

    func testMobileInfoPlistDeclaresOneSceneAndTheSharedPackageTypes() throws {
        func plist(_ path: String) throws -> [String: Any] {
            let data = try Data(contentsOf: packageRoot.appendingPathComponent(path))
            return try XCTUnwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], path)
        }
        let mobile = try plist("KromoraMobile/Info.plist")
        let mac = try plist("Kromora/Info.plist")

        // Xcode's generated scene manifest always allows multiple scenes, so the plist carries it. One
        // process has one window and one writable workspace.
        let manifest = try XCTUnwrap(mobile["UIApplicationSceneManifest"] as? [String: Any])
        XCTAssertEqual(manifest["UIApplicationSupportsMultipleScenes"] as? Bool, false)

        // Same exported package types as the Mac app, so a transferred package opens in either.
        func identifiers(_ plist: [String: Any]) -> [String] {
            (plist["UTExportedTypeDeclarations"] as? [[String: Any]] ?? [])
                .compactMap { $0["UTTypeIdentifier"] as? String }
        }
        XCTAssertEqual(identifiers(mobile), identifiers(mac))
        XCTAssertFalse(identifiers(mobile).isEmpty)

        // The library override exists only in a Mac verification build; a mobile bundle never opts in.
        XCTAssertNil(mobile["KromoraAllowLibraryOverride"])
        XCTAssertNil(mobile["NSPrincipalClass"])
        XCTAssertNil(mobile["NSPhotoLibraryUsageDescription"], "Photos strings are generated from build settings.")
    }

    func testBothAppSchemesAreSharedAndEachBuildsItsOwnTarget() throws {
        for (targetName, _) in Self.appTargets {
            let url = packageRoot.appendingPathComponent(
                "Kromora.xcodeproj/xcshareddata/xcschemes/\(targetName).xcscheme")
            guard let scheme = readText(at: url) else { continue }
            XCTAssertEqual(
                scheme.components(separatedBy: "BlueprintName = \"\(targetName)\"").count - 1, 3,
                "\(targetName).xcscheme must build, run and profile its own target.")
            XCTAssertFalse(
                scheme.contains("BlueprintName = \"\(targetName == "Kromora" ? "KromoraMobile" : "Kromora")\""),
                "\(targetName).xcscheme must not reference the other app target.")
        }
    }

    func testMobileLauncherNamesOnlyTheSharedPackageEntryPoints() throws {
        guard let source = readText(at: packageRoot.appendingPathComponent("KromoraMobile/KromoraApp.swift")) else { return }
        XCTAssertTrue(source.contains("import KromoraKit"))
        XCTAssertTrue(source.contains("KromoraMobileAppDelegate"))
        XCTAssertTrue(source.contains("KromoraMobileScene(delegate: appDelegate)"))
        for forbidden in ["AppKit", "NSApplication", "KromoraAppDelegate", "AppLaunch", "RenderEngine", "PortableLibrary"] {
            XCTAssertFalse(source.contains(forbidden), "The mobile launcher must not name \(forbidden).")
        }
    }

    func testAppStoreBuildLimitsThePackageTargetToArm64() throws {
        guard let script = readText(at: packageRoot.appendingPathComponent("scripts/app-store-build.sh")) else { return }
        XCTAssertTrue(
            script.contains("ARCHS=arm64"),
            "\(Self.invariant): app-store-build.sh must pass ARCHS=arm64. The xcconfig architecture setting does not apply to the Swift package target, so Release otherwise compiles an Intel slice."
        )
        XCTAssertTrue(script.contains("bump_current_project_version \"$version_config\""))
        XCTAssertTrue(script.contains("--keep-build-number"))
    }

    func testArchiveBuildNumberIncrementsASingleIntegerAssignment() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kromora-build-number-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("Base.xcconfig")
        try """
        MARKETING_VERSION = 0.1
        CURRENT_PROJECT_VERSION = 5
        // CURRENT_PROJECT_VERSION = 9
        PRODUCT_NAME = Kromora

        """.write(to: config, atomically: true, encoding: .utf8)

        let bumped = try runBuildNumberFunction("bump_current_project_version \(shellQuote(config.path))")
        XCTAssertEqual(bumped.status, 0, bumped.output)
        XCTAssertTrue(bumped.output.contains("CURRENT_PROJECT_VERSION is now 6"))
        XCTAssertEqual(
            try String(contentsOf: config, encoding: .utf8),
            """
            MARKETING_VERSION = 0.1
            CURRENT_PROJECT_VERSION = 6
            // CURRENT_PROJECT_VERSION = 9
            PRODUCT_NAME = Kromora

            """
        )

        let again = try runBuildNumberFunction("bump_current_project_version \(shellQuote(config.path))")
        XCTAssertEqual(again.status, 0, again.output)
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains("CURRENT_PROJECT_VERSION = 7\n"))
    }

    func testArchiveBuildNumberRejectsAMissingOrDuplicateAssignment() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kromora-build-number-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let missing = directory.appendingPathComponent("Missing.xcconfig")
        try "MARKETING_VERSION = 0.1\n".write(to: missing, atomically: true, encoding: .utf8)
        let missingResult = try runBuildNumberFunction("bump_current_project_version \(shellQuote(missing.path))")
        XCTAssertNotEqual(missingResult.status, 0)
        XCTAssertEqual(try String(contentsOf: missing, encoding: .utf8), "MARKETING_VERSION = 0.1\n")

        let duplicate = directory.appendingPathComponent("Duplicate.xcconfig")
        try """
        CURRENT_PROJECT_VERSION = 5
        CURRENT_PROJECT_VERSION = 6

        """.write(to: duplicate, atomically: true, encoding: .utf8)
        let duplicateResult = try runBuildNumberFunction(
            "bump_current_project_version \(shellQuote(duplicate.path))"
        )
        XCTAssertNotEqual(duplicateResult.status, 0)
        XCTAssertTrue(try String(contentsOf: duplicate, encoding: .utf8).contains("CURRENT_PROJECT_VERSION = 5\n"))
        XCTAssertTrue(try String(contentsOf: duplicate, encoding: .utf8).contains("CURRENT_PROJECT_VERSION = 6\n"))
    }

    func testCheckedInBuildNumberStaysPutUnlessArchiveBumpsIt() throws {
        let config = packageRoot.appendingPathComponent("Config/Version.xcconfig")
        let before = try String(contentsOf: config, encoding: .utf8)
        let read = try runBuildNumberFunction("current_project_version \(shellQuote(config.path))")
        XCTAssertEqual(read.status, 0, read.output)
        XCTAssertFalse(read.output.isEmpty)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), before)

        let verify = try runAppStoreBuild(["verify", "--keep-build-number"])
        XCTAssertEqual(verify.status, 2, verify.output)
        XCTAssertTrue(verify.output.contains("--keep-build-number applies only to archive."))
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), before)

        let unknown = try runAppStoreBuild(["--no-such-flag"])
        XCTAssertEqual(unknown.status, 2, unknown.output)
    }

    func testBundleIdentityIsThrowawayOnlyInVerificationBuilds() throws {
        let config = packageRoot.appendingPathComponent("Config/Base.xcconfig")
        let read = try runAppStoreFunction(
            "xcconfig_setting PRODUCT_BUNDLE_IDENTIFIER \(shellQuote(config.path))")
        XCTAssertEqual(read.status, 0, read.output)
        let production = read.output.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(
            production.isEmpty, "Base.xcconfig must set the production bundle identifier.")

        func identity(_ environment: [String: String]) throws -> (status: Int32, output: String) {
            let result = try runAppStoreFunction(
                "bundle_identity_arg \(shellQuote(production))",
                environment: environment
            )
            return (result.status, result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let throwaway = "com.example.kromora.smoke"
        let verification = ["KROMORA_VERIFICATION_BUILD": "1"]

        // A standard build keeps the configured identity, so no identifier reaches xcodebuild.
        let standard = try identity([:])
        XCTAssertEqual(standard.status, 0, standard.output)
        XCTAssertEqual(standard.output, "")
        let explicitProduction = try identity(["PRODUCT_BUNDLE_IDENTIFIER": production])
        XCTAssertEqual(explicitProduction.status, 0, explicitProduction.output)
        XCTAssertEqual(explicitProduction.output, "")

        // A throwaway identifier without the verification flag is refused, not silently replaced by production.
        let ignoredOverride = try identity(["PRODUCT_BUNDLE_IDENTIFIER": throwaway])
        XCTAssertNotEqual(ignoredOverride.status, 0)
        XCTAssertTrue(
            ignoredOverride.output.contains("applies only to a verification build"),
            ignoredOverride.output)

        // A verification build passes the throwaway identifier on the command line.
        let accepted = try identity(
            verification.merging(["PRODUCT_BUNDLE_IDENTIFIER": throwaway]) { _, new in new })
        XCTAssertEqual(accepted.status, 0, accepted.output)
        XCTAssertEqual(accepted.output, "PRODUCT_BUNDLE_IDENTIFIER=\(throwaway)")

        // A verification build never carries the production identity, a missing identifier, or a malformed one.
        XCTAssertNotEqual(try identity(verification).status, 0)
        let onProduction = try identity(
            verification.merging(["PRODUCT_BUNDLE_IDENTIFIER": production]) { _, new in new })
        XCTAssertNotEqual(onProduction.status, 0)
        let malformed = try identity(
            verification.merging(["PRODUCT_BUNDLE_IDENTIFIER": "not an id!"]) { _, new in new })
        XCTAssertNotEqual(malformed.status, 0)
        XCTAssertTrue(malformed.output.contains("reverse-DNS"), malformed.output)
    }

    func testBundleIdentityRefusalsHappenBeforeAnyBuildOrVersionBump() throws {
        let config = packageRoot.appendingPathComponent("Config/Version.xcconfig")
        let before = try String(contentsOf: config, encoding: .utf8)
        let throwaway = "com.example.kromora.smoke"

        // Each refusal exits before xcodebuild runs, and before archive mode could bump CURRENT_PROJECT_VERSION.
        let overrideWithoutFlag = try runAppStoreBuild(
            ["verify"],
            environment: cleanEnvironment(["PRODUCT_BUNDLE_IDENTIFIER": throwaway])
        )
        XCTAssertEqual(overrideWithoutFlag.status, 1, overrideWithoutFlag.output)
        XCTAssertTrue(
            overrideWithoutFlag.output.contains("applies only to a verification build"),
            overrideWithoutFlag.output)

        let verificationArchive = try runAppStoreBuild(
            ["archive", "--keep-build-number"],
            environment: cleanEnvironment([
                "KROMORA_VERIFICATION_BUILD": "1", "PRODUCT_BUNDLE_IDENTIFIER": throwaway,
            ])
        )
        XCTAssertEqual(verificationArchive.status, 1, verificationArchive.output)
        XCTAssertTrue(
            verificationArchive.output.contains("not allowed for archive builds"),
            verificationArchive.output)

        let overrideArchive = try runAppStoreBuild(
            ["archive", "--keep-build-number"],
            environment: cleanEnvironment(["PRODUCT_BUNDLE_IDENTIFIER": throwaway])
        )
        XCTAssertEqual(overrideArchive.status, 1, overrideArchive.output)
        XCTAssertTrue(
            overrideArchive.output.contains("applies only to a verification build"),
            overrideArchive.output)

        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), before)
    }

    private func runBuildNumberFunction(_ invocation: String) throws -> (
        status: Int32, output: String
    ) {
        try runAppStoreFunction(invocation)
    }

    /// Sources the build wrapper, which returns before running a build, then runs one of its functions.
    private func runAppStoreFunction(
        _ invocation: String,
        environment: [String: String] = [:]
    ) throws -> (status: Int32, output: String) {
        let script = packageRoot.appendingPathComponent("scripts/app-store-build.sh")
        return try runZsh(
            "source \(shellQuote(script.path))\n\(invocation)",
            environment: cleanEnvironment(environment)
        )
    }

    private func runAppStoreBuild(
        _ arguments: [String],
        environment: [String: String]? = nil
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = packageRoot.appendingPathComponent("scripts/app-store-build.sh")
        process.arguments = arguments
        process.environment = environment
        return try run(process)
    }

    /// A minimal environment, so a developer's own PRODUCT_BUNDLE_IDENTIFIER or KROMORA_VERIFICATION_BUILD
    /// cannot leak into a case; each case states the variables it depends on.
    private func cleanEnvironment(_ overrides: [String: String]) -> [String: String] {
        ["PATH": "/usr/bin:/bin"].merging(overrides) { _, new in new }
    }

    private func runZsh(
        _ script: String,
        environment: [String: String]? = nil
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", script]
        process.environment = environment
        return try run(process)
    }

    private func run(_ process: Process) throws -> (status: Int32, output: String) {
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private var xcodeProjectURL: URL {
        packageRoot.appendingPathComponent("Kromora.xcodeproj/project.pbxproj")
    }

    private func readText(at url: URL) -> String? {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            XCTFail("\(Self.invariant): could not read \(url.path): \(error)")
            return nil
        }
    }

    private func swiftFiles(under directoryURL: URL) -> [String]? {
        guard let enumerator = FileManager.default.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ) else {
            XCTFail("\(Self.invariant): could not scan \(directoryURL.path) for Swift files.")
            return nil
        }

        var swiftFiles: [String] = []
        while let item = enumerator.nextObject() as? URL {
            guard item.pathExtension == "swift" else { continue }
            swiftFiles.append(String(item.path.dropFirst(directoryURL.path.count + 1)))
        }
        return swiftFiles.sorted()
    }

    private func section(_ name: String, in text: String) -> String? {
        let opening = "/* Begin \(name) section */"
        let closing = "/* End \(name) section */"
        guard
            let start = text.range(of: opening),
            let end = text.range(of: closing, range: start.upperBound..<text.endIndex)
        else {
            XCTFail("\(Self.invariant): project.pbxproj is missing its \(name) section.")
            return nil
        }
        return String(text[start.upperBound..<end.lowerBound])
    }

    private func objectBody(_ id: String, in section: String, isa: String) throws -> String? {
        let escapedID = NSRegularExpression.escapedPattern(for: id)
        // Xcode may emit nested dictionaries inline (for example, `explicitFileTypes = {};`).
        let pattern = "(?s)(?:^|\\n)\\s*\(escapedID)(?:\\s+/\\*[^\\n]*?\\*/)?\\s*=\\s*\\{((?:[^{}]|\\{[^{}]*\\})*)\\};"
        guard
            let body = try firstCapture(pattern, in: section),
            body.contains("isa = \(isa);")
        else { return nil }
        return body
    }

    private func firstCapture(_ pattern: String, in text: String) throws -> String? {
        try captures(pattern, in: text).first
    }

    private func captures(
        _ pattern: String,
        in text: String,
        captureGroup: Int = 1
    ) throws -> [String] {
        let expression = try NSRegularExpression(pattern: pattern)
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { match in
            guard captureGroup < match.numberOfRanges,
                  let range = Range(match.range(at: captureGroup), in: text) else { return nil }
            return String(text[range])
        }
    }
}
