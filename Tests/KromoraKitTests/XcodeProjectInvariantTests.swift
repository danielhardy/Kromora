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

    func testSynchronizedKromoraFolderIsTheTargetsOnlySourceOfFiles() throws {
        guard let project = readText(at: xcodeProjectURL) else { return }
        guard
            let nativeTargets = section("PBXNativeTarget", in: project),
            let targetID = try captures(
                #"(?m)^\s*([A-F0-9]+)\s+/\* Kromora \*/ = \{"#,
                in: nativeTargets
            ).first,
            let target = try objectBody(targetID, in: nativeTargets, isa: "PBXNativeTarget"),
            let synchronizedGroups = try firstCapture(
                #"(?s)fileSystemSynchronizedGroups\s*=\s*\((.*?)\);"#,
                in: target
            ),
            let rootGroups = section("PBXFileSystemSynchronizedRootGroup", in: project)
        else {
            XCTFail("\(Self.invariant): the Kromora target must use a file-system synchronized group.")
            return
        }

        let groupIDs = try captures(#"\b[A-F0-9]{24}\b"#, in: synchronizedGroups, captureGroup: 0)
        XCTAssertEqual(groupIDs.count, 1, "\(Self.invariant): the target may own exactly one synchronized group.")
        for groupID in groupIDs {
            guard let group = try objectBody(groupID, in: rootGroups, isa: "PBXFileSystemSynchronizedRootGroup") else {
                XCTFail("\(Self.invariant): the synchronized group must resolve.")
                continue
            }
            XCTAssertEqual(
                try firstCapture(#"\bpath\s*=\s*"?([^";\n]+)"?;"#, in: group),
                "Kromora",
                "\(Self.invariant): the synchronized group must be the Kromora/ folder."
            )
        }

        // Hand-added file entries would bypass the folder-content invariant, so only the
        // KromoraKit framework link may appear as a build file, and no phase may list sources.
        let buildFileLines = (section("PBXBuildFile", in: project) ?? "")
            .split(whereSeparator: \.isNewline)
            .filter { $0.contains("isa = PBXBuildFile") }
        XCTAssertEqual(
            buildFileLines.count,
            1,
            "\(Self.invariant): project.pbxproj may list only the KromoraKit package product as a build file."
        )
        XCTAssertTrue(buildFileLines.allSatisfy { $0.contains("productRef") })
        for phase in ["PBXSourcesBuildPhase", "PBXResourcesBuildPhase"] {
            guard let phaseSection = section(phase, in: project) else { continue }
            let files = try firstCapture(#"(?s)files\s*=\s*\((.*?)\);"#, in: phaseSection) ?? ""
            XCTAssertTrue(
                files.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "\(Self.invariant): \(phase) must stay empty; the synchronized folder supplies files."
            )
        }
        let fileReferences = section("PBXFileReference", in: project) ?? ""
        XCTAssertFalse(
            fileReferences.contains(".swift"),
            "\(Self.invariant): project.pbxproj may not reference Swift files directly."
        )
    }

    func testXcodeDependsOnlyOnTheKromoraKitPackageProduct() throws {
        guard let project = readText(at: xcodeProjectURL) else { return }
        guard
            let nativeTargets = section("PBXNativeTarget", in: project),
            let targetID = try captures(
                #"(?m)^\s*([A-F0-9]+)\s+/\* Kromora \*/ = \{"#,
                in: nativeTargets
            ).first,
            let target = try objectBody(targetID, in: nativeTargets, isa: "PBXNativeTarget"),
            let dependencies = try firstCapture(#"(?s)packageProductDependencies\s*=\s*\((.*?)\);"#, in: target),
            let productSection = section("XCSwiftPackageProductDependency", in: project)
        else {
            XCTFail("\(Self.invariant): could not find the Kromora target's Swift package dependencies.")
            return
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
            "\(Self.invariant): KromoraKit must be the Xcode target's only Swift package product."
        )
    }

    func testBothAppLaunchersRemainThin() throws {
        for relativePath in ["Sources/Kromora/KromoraApp.swift", "Kromora/KromoraApp.swift"] {
            guard let source = readText(at: packageRoot.appendingPathComponent(relativePath)) else { continue }
            let lineCount = source.split(whereSeparator: \.isNewline).count
            XCTAssertLessThanOrEqual(
                lineCount,
                30,
                "\(Self.invariant): \(relativePath) must remain at most 30 lines."
            )
        }
    }

    func testAppFolderContainsNoOtherSwiftFiles() throws {
        let appURL = packageRoot.appendingPathComponent("Kromora", isDirectory: true)
        guard let appSwiftFiles = swiftFiles(under: appURL) else { return }

        XCTAssertEqual(
            appSwiftFiles,
            ["KromoraApp.swift"],
            "\(Self.invariant): Kromora/ may contain no Swift source except KromoraApp.swift."
        )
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
        let config = packageRoot.appendingPathComponent("Config/Base.xcconfig")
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
        let config = packageRoot.appendingPathComponent("Config/Base.xcconfig")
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
