import XCTest
@testable import KromoraKit

/// Phase 2 Step 8's ship gate, and the only thing that can hold it.
///
/// Step 8 *is* the build setting. If `.swiftLanguageMode(.v6)` comes off a target, or the manifest
/// drops back to a 5.x tools version, the compiler quietly stops enforcing everything Steps 4–7
/// were built to satisfy — and every test still passes, because nothing observable changes. That is
/// the same shape as the second `CIContext` in `RenderStackTests`: an invariant with no runtime
/// trace, which is exactly the kind that needs looking at rather than asserting.
///
/// Read as source text on purpose. There is no API that reports "which language mode was this module
/// compiled in", and `#if swift(>=6)` reports the *compiler* version, not the language mode — it is
/// true today under a 5.9 manifest too, so it would pass against the very regression this guards.
final class PackageSettingsTests: XCTestCase {

    func testLauncherRemainsAThinShim() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let launcherURL = packageRoot.appendingPathComponent("Sources/Kromora/KromoraApp.swift")
        let launcher = try String(contentsOf: launcherURL, encoding: .utf8)
        let lines = launcher.split(whereSeparator: \.isNewline)
        let imports = lines.compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("import ") else { return nil }
            return String(trimmed.dropFirst("import ".count))
        }

        XCTAssertLessThanOrEqual(
            lines.count,
            30,
            "Architecture rule: Sources/Kromora/KromoraApp.swift must remain a thin launcher shim."
        )
        XCTAssertEqual(
            imports,
            ["SwiftUI", "KromoraKit"],
            "Architecture rule: the launcher may import only SwiftUI and KromoraKit."
        )
    }

    /// The warning gate's enforcement (exit-0 compiler warnings must still fail) is a script
    /// behavior, so exercise it through its stub-builder self-test rather than the real build.
    func testWarningGateRejectsEmittedSwiftWarnings() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [
            packageRoot.appendingPathComponent("scripts/ci-tests.sh").path, "warning-gate-selftest"
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, text)
    }

    private static var manifest: String {
        get throws {
            let url = URL(fileURLWithPath: #filePath)   // Tests/KromoraKitTests/PackageSettingsTests.swift
                .deletingLastPathComponent()            // Tests/KromoraKitTests
                .deletingLastPathComponent()            // Tests
                .deletingLastPathComponent()            // package root
                .appendingPathComponent("Package.swift")
            return try String(contentsOf: url, encoding: .utf8)
        }
    }

    func testTheManifestDeclaresASwift6ToolsVersion() throws {
        let manifest = try Self.manifest
        let firstLine = try XCTUnwrap(manifest.split(separator: "\n").first)
        XCTAssertTrue(
            firstLine.hasPrefix("// swift-tools-version: 6"),
            """
            Step 8 raised the manifest to a Swift 6 tools version so `.swiftLanguageMode(.v6)` is \
            available. Found: \(firstLine)
            """
        )
    }

    /// P1-01: one manifest serves both deployment floors, so the iOS and iPadOS app can depend on the
    /// same library at the same floor as the Mac app. Kromora has no third-party package dependencies.
    func testManifestDeclaresTheMacOSAndIOSFloorsTogether() throws {
        let manifest = try Self.manifest
        XCTAssertTrue(
            manifest.contains("platforms: [.macOS(.v26), .iOS(.v26)]"),
            "Kromora targets macOS 26 and iOS/iPadOS 26 from one manifest. Found no matching platforms declaration."
        )
        XCTAssertFalse(
            manifest.contains(".package("),
            "Kromora has zero third-party dependencies; the manifest must not declare package dependencies."
        )
    }

    /// P1-01: the Mac `@main` scene and its AppKit delegate adaptor compile only for macOS. The iOS and
    /// iPadOS app has its own launcher, so this file must never reach `@main` on another destination.
    func testMacLauncherEntryPointIsCompiledOnlyForMacOS() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let launcher = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/Kromora/KromoraApp.swift"),
            encoding: .utf8
        )
        let lines = launcher.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let guardOpen = try XCTUnwrap(
            lines.firstIndex(of: "#if os(macOS)"),
            "Sources/Kromora/KromoraApp.swift must compile its @main scene only under #if os(macOS)."
        )
        let guardClose = try XCTUnwrap(lines.lastIndex(of: "#endif"))
        let entry = try XCTUnwrap(lines.firstIndex(of: "@main"))
        let adaptor = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("@NSApplicationDelegateAdaptor") })
        XCTAssertLessThan(guardOpen, entry)
        XCTAssertLessThan(entry, adaptor)
        XCTAssertLessThan(adaptor, guardClose)
    }

    /// P1-01: the starter-Look gate still runs during manifest evaluation, and the resource tree it
    /// validates is owned by KromoraKit, the one target both destinations build. A platform change must
    /// not silently drop either.
    func testStarterLookGateAndResourceOwnershipStayWired() throws {
        let manifest = try Self.manifest
        XCTAssertTrue(
            manifest.contains("try validateStarterLookPackage()"),
            "The manifest must validate the starter-Look package during evaluation."
        )
        XCTAssertTrue(
            manifest.contains("fatalError(\"Starter Look package validation failed"),
            "A failed starter-Look validation must stop manifest evaluation."
        )
        XCTAssertTrue(
            manifest.contains("resources: [.copy(\"KromoraResources\")]"),
            "KromoraKit must own the copied KromoraResources tree."
        )
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let starterManifest = packageRoot.appendingPathComponent(
            "Sources/KromoraKit/KromoraResources/StarterLooks/manifest.json"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: starterManifest.path),
            "The starter-Look manifest must stay in the KromoraKit resource tree."
        )
    }

    /// Platform boundary (P1-01, narrowed by P1-11, closed by P1-05). Shared KromoraKit sources may not
    /// import AppKit outside a `#if os(macOS)` region: native Mac views, windows, menus, input surfaces,
    /// adapters and the Mac composition services compile only for macOS, either as a whole guarded file
    /// or behind a guarded import. The composition root no longer builds AppKit services itself; the
    /// platform root supplies them through `NativeServices` (`Presentation/AppKitNativeServices.swift`).
    /// There is no inventory of exceptions left, so any unguarded importer fails.
    func testNoSharedSourceImportsAppKitOutsideAMacGuard() throws {
        var importers: Set<String> = []
        for (path, text) in try Self.kromoraKitSources() {
            if Self.unguardedLines(of: text).contains(where: {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("import AppKit")
            }) {
                importers.insert(path)
            }
        }
        XCTAssertEqual(
            importers, [],
            "AppKit is imported outside a `#if os(macOS)` region. Guard the file or the import, or inject the native service through NativeServices."
        )
    }

    /// P1-11, completed by P1-05: native AppKit-only types must not appear outside a `#if os(macOS)`
    /// region in shared presentation, workflow or composition sources, even in files that import only
    /// SwiftUI or MetalKit (both re-export AppKit on macOS, which hides such a use from the import
    /// check above). Gesture workflows take `EventModifiers` and normalized points; native event types
    /// stay in guarded adapters. No file is exempt.
    func testSharedSourcesDoNotNameAppKitOnlyTypesOutsideMacGuards() throws {
        let pattern = try NSRegularExpression(
            pattern: #"\b(NSEvent|NSWindow|NSView|NSViewRepresentable|NSColor|NSImage|NSApp|NSApplication|NSScreen|NSWorkspace|NSPasteboard|NSAlert|NSOpenPanel|NSSavePanel|NSSlider|NSSliderCell|NSCursor|NSResponder|NSHostingView|NSBezierPath|NSFilePromiseProvider|NSAppearance|NSGraphicsContext|NSTextView)\b|\bnsColor:|\bnsImage:"#
        )
        var offenders: [String] = []
        for (path, text) in try Self.kromoraKitSources() {
            for line in Self.unguardedLines(of: text) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { continue }
                let range = NSRange(trimmed.startIndex..., in: trimmed)
                if pattern.firstMatch(in: trimmed, range: range) != nil {
                    offenders.append("\(path): \(trimmed.prefix(100))")
                }
            }
        }
        XCTAssertEqual(
            offenders, [],
            "AppKit-only types appear outside a `#if os(macOS)` region in shared sources. Move them behind a Mac-only boundary."
        )
    }

    /// KRMA-1310: no UIKit import is compiled on macOS, and every file under `Platform/iOS/` is wholly
    /// inside `#if os(iOS)` (the guard opens the file and closes it). A UIKit import the Mac package
    /// compiles would stop `swift build`.
    func testUIKitIsNeverCompiledOnMacOSAndIOSFilesAreWhollyGuarded() throws {
        var offenders: [String] = []
        var iosFiles = 0
        for (path, text) in try Self.kromoraKitSources() {
            if path.hasPrefix("Platform/iOS/") {
                iosFiles += 1
                let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                if lines.first != "#if os(iOS)" || lines.last != "#endif" {
                    offenders.append("\(path): not wholly inside #if os(iOS)")
                }
            }
            if Self.macOSCompiledLines(of: text).contains(where: {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("import UIKit")
            }) {
                offenders.append("\(path): imports UIKit on a branch the Mac compiles")
            }
        }
        XCTAssertGreaterThan(iosFiles, 0, "expected the iOS launcher support under Platform/iOS/")
        XCTAssertEqual(offenders, [])
    }

    /// KRMA-1325 (P2-06): every file under `Views/` that is Mac-only as a whole — the
    /// `#if os(macOS)` fence opens the file and closes it, with no iOS branch — is
    /// listed here with the reason it cannot compile for iOS yet. The check runs both
    /// directions: a new whole-file fence fails until it is unfenced (the point of the
    /// mobile tickets) or recorded, and a stale entry fails once a file is unfenced.
    /// Later tickets shorten this list as surfaces land on iOS.
    func testMacOnlyViewFilesMatchTheRecordedInventory() throws {
        let macOnlyViews: [String: String] = [
            "AnalysisDebugPanel.swift": "Mac analysis panel over the AppKit preview",
            "AppearanceModePicker.swift": "Bound to NSApplication appearance",
            "ColorInspectorView.swift": "Mac Color panel; mobile panels in P3",
            "ContentView.swift": "Mac window shell; iOS shell is the mobile scene",
            "CropInspectorView.swift": "Mac Crop panel; mobile crop in P3-07",
            "CropOverlayView.swift": "Mac canvas overlay; mobile crop in P3-07",
            "DevelopInspectorView.swift": "Mac Develop panel; mobile panels in P3",
            "EffectsInspectorView.swift": "Mac Effects panel; mobile panels in P3",
            "FeatureSheetHosts.swift": "Mac AppKit sheet hosts; mobile sheets follow features",
            "FilmstripView.swift": "Mac filmstrip click/drag; mobile review in P3-05",
            "ImageDropDelegate.swift": "AppKit drag destination; mobile import in P2-09",
            "InfoInspectorView.swift": "Mac Info panel; mobile info in P4",
            "InspectorDisclosure.swift": "Desktop inspector chrome; mobile panels in P3",
            "InspectorSectionResetButton.swift": "Desktop inspector chrome; mobile panels in P3",
            "KeyboardSurface.swift": "NSWindow key routing; iPad keys in P4-10",
            "KromoraAboutView.swift": "NSApplication about window; no iOS surface yet",
            "KromoraSettingsView.swift": "Mac Settings window; mobile settings in P4-13",
            "LibraryCellClickSurface.swift": "NSView click/drag; iOS uses taps/selection mode",
            "LightInspectorView.swift": "Mac Light panel and curve editor; mobile in P3",
            "LookInspectorView.swift": "Mac Looks panel; mobile Looks in P3-14",
            "LookSaveSheet.swift": "Mac save-Look sheet; custom Looks in P4-08",
            "MaskDiscoveryOverlay.swift": "Mac MTKView overlay; mobile masks in P4",
            "MaskPointerSurface.swift": "NSEvent pointer surface; touch sampling in P4-05",
            "MaskingPanel.swift": "Mac masking panel; mobile masks in P4",
            "MaskingWorkspace.swift": "Mac masking workspace; mobile masks in P4",
            "MenuCommands.swift": "NSMenu commands; iPad commands in P4-10",
            "NeutralOriginSlider.swift": "NSSlider representable; iOS controls in P3-06",
            "OnboardingViews.swift": "Mac welcome/tour windows; mobile in P4-13",
            "PhotosImportReviewView.swift": "Mac Photos review; mobile import in P2-09",
            "PreviewSurfaceView.swift": "Mac NSView Metal surface; mobile canvas in P3-03",
            "PreviewView.swift": "Mac preview surface; mobile canvas in P3-03",
            "RecipeExtractorSheet.swift": "Mac extraction sheet; no mobile surface yet",
            "RemovableMediaSelectorView.swift": "Mac volume panel; mobile providers in P2-09",
            "ResetIconButton.swift": "Desktop inspector chrome; mobile panels in P3",
            "ResettableAdjustmentLabel.swift": "Mac label reset gesture; mobile in P3",
            "RetouchCanvasOverlay.swift": "Mac canvas overlay; mobile retouch in P4-07",
            "RetouchInspectorView.swift": "Mac Retouch panel; mobile retouch in P4-07",
            "ShareAnchorView.swift": "AppKit share anchor; iOS delivery in P3-15",
            "SliderValueField.swift": "AppKit value field; iOS input in P3-06",
            "SourceBrowserView.swift": "Mac source browser; mobile shell navigates itself",
            "StatusBar.swift": "Mac status bar; mobile status with editor tickets",
            "TemperatureSlider.swift": "Mac slider over AppKit slider; iOS in P3-06",
        ]
        XCTAssertTrue(
            macOnlyViews.values.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty },
            "Every Mac-only view file needs a recorded reason.")

        let viewsRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KromoraKit/Views", isDirectory: true)
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: viewsRoot, includingPropertiesForKeys: nil))
        var wholeFileMacOnly: Set<String> = []
        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let path = String(url.path.dropFirst(viewsRoot.path.count + 1))
            let lines = try String(contentsOf: url, encoding: .utf8)
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            // Wholly Mac-only means the opening fence has no iOS branch: an `#elseif` /
            // `#else` at the outer depth (the theme's shared-color file) is shared code.
            var depth = 0
            var hasOuterBranch = false
            for line in lines {
                if line.hasPrefix("#if ") {
                    depth += 1
                } else if (line.hasPrefix("#elseif") || line.hasPrefix("#else")), depth == 1 {
                    hasOuterBranch = true
                } else if line.hasPrefix("#endif") {
                    depth -= 1
                }
            }
            if lines.first == "#if os(macOS)", lines.last == "#endif", !hasOuterBranch {
                wholeFileMacOnly.insert(path)
            }
        }
        let recorded = Set(macOnlyViews.keys)
        XCTAssertEqual(
            wholeFileMacOnly.subtracting(recorded), [],
            """
            New whole-file Mac-only views under Views/. Unfence the file (keep only the             AppKit pieces Mac-only) or record it above with a reason.
            """)
        XCTAssertEqual(
            recorded.subtracting(wholeFileMacOnly), [],
            "Recorded Mac-only views no longer wholly fenced; remove the stale entries.")
    }

    func testMacOSCompiledLinesReaderExcludesIOSBranchesAndMacElse() {
        let source = """
            import Foundation
            #if os(iOS)
            import UIKit
            #else
            let macOnly = 1
            #endif
            #if os(macOS)
            let mac = 2
            #else
            import UIKit
            #endif
            let shared = 3
            """
        XCTAssertEqual(
            Self.macOSCompiledLines(of: source).map { $0.trimmingCharacters(in: .whitespaces) },
            ["import Foundation", "let macOnly = 1", "let mac = 2", "let shared = 3"]
        )
    }

    func testMacOSCompiledLinesReaderHonorsElseIfChains() {
        let source = """
            #if os(iOS)
            import UIKit
            #elseif os(macOS)
            let mac = 1
            #elseif os(iOS)
            import UIKit
            #else
            let fallback = 2
            #endif
            """
        XCTAssertEqual(
            Self.macOSCompiledLines(of: source).map { $0.trimmingCharacters(in: .whitespaces) },
            ["let mac = 1"]
        )
    }

    /// The lines the Mac compiles. Known OS conditions select the first matching branch. Any other
    /// condition leaves every remaining branch visible, so an unrecognized condition cannot hide an import.
    static func macOSCompiledLines(of text: String) -> [String] {
        enum Condition { case matched, notMatched, unknown }
        struct Frame {
            var isCompiled: Bool
            var conditionMatched: Bool
            var hasUnknownCondition: Bool
        }
        func evaluate(_ text: String) -> Condition {
            switch text.trimmingCharacters(in: .whitespaces) {
            case "os(macOS)": .matched
            case "os(iOS)": .notMatched
            default: .unknown
            }
        }

        var stack: [Frame] = []
        var result: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#if ") {
                let condition = evaluate(String(trimmed.dropFirst("#if ".count)))
                stack.append(
                    Frame(
                        isCompiled: condition != .notMatched,
                        conditionMatched: condition == .matched,
                        hasUnknownCondition: condition == .unknown
                    ))
                continue
            }
            if trimmed.hasPrefix("#elseif ") {
                if var top = stack.popLast() {
                    let condition = evaluate(String(trimmed.dropFirst("#elseif ".count)))
                    if top.hasUnknownCondition {
                        top.isCompiled = true
                    } else if top.conditionMatched {
                        top.isCompiled = false
                    } else {
                        top.isCompiled = condition != .notMatched
                        top.conditionMatched = condition == .matched
                        top.hasUnknownCondition = condition == .unknown
                    }
                    stack.append(top)
                }
                continue
            }
            if trimmed.hasPrefix("#else") {
                if var top = stack.popLast() {
                    top.isCompiled = top.hasUnknownCondition || !top.conditionMatched
                    top.conditionMatched = true
                    stack.append(top)
                }
                continue
            }
            if trimmed.hasPrefix("#endif") {
                _ = stack.popLast()
                continue
            }
            if stack.allSatisfy({ $0.isCompiled }) { result.append(String(line)) }
        }
        return result
    }

    /// P1-05: the shared composition root and launch name no Mac service type. Each is built by the
    /// macOS native root and reaches the root as a protocol through `NativeServices`.
    func testSharedCompositionNamesNoMacServiceType() throws {
        let macServices = [
            "AppKitSheetPresenter", "AppKitFileDialog", "AppKitExportDelivery", "AppKitApplicationLifecycle",
            "AppKitRelauncher", "SystemReviewPromptPresenter", "AppKitPanelPresenting",
        ]
        let shared = [
            "ViewModels/AppViewModel.swift", "Presentation/AppLaunch.swift",
            "ViewModels/ApplicationShellCoordinator.swift", "ViewModels/ReviewPromptCoordinator.swift",
            "Presentation/ActiveLibraryChooser.swift", "Presentation/SheetPresenting.swift",
            "ViewModels/LookSaveCoordinator.swift", "ViewModels/DeriveCoordinator.swift",
            "ViewModels/LookLibrarySheets.swift", "Platform/NativeServices.swift",
        ]
        let sources = Dictionary(uniqueKeysWithValues: try Self.kromoraKitSources().map { ($0.path, $0.text) })
        var offenders: [String] = []
        for path in shared {
            let text = try XCTUnwrap(sources[path], "\(path) moved; update this list")
            for line in Self.unguardedLines(of: text) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { continue }
                if let name = macServices.first(where: { trimmed.contains($0) }) {
                    offenders.append("\(path): \(name) in \(trimmed.prefix(100))")
                }
            }
        }
        XCTAssertEqual(
            offenders, [],
            "A shared composition file names a Mac service type. Take it from NativeServices instead."
        )
    }

    /// The `#if os(macOS)` guard reader used by the boundary checks: every line of `text` that is not
    /// inside a macOS-only branch. A nested `#if` is tracked, and `#else` flips a macOS branch to the
    /// shared one. A guard that is not exactly `os(macOS)` is treated as shared code.
    static func unguardedLines(of text: String) -> [String] {
        var stack: [Bool] = []  // true while the current branch of that `#if` is macOS-only
        var result: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#if ") {
                stack.append(trimmed == "#if os(macOS)")
                continue
            }
            if trimmed.hasPrefix("#else") || trimmed.hasPrefix("#elseif") {
                if !stack.isEmpty { stack[stack.count - 1] = false }
                continue
            }
            if trimmed.hasPrefix("#endif") {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            if !stack.contains(true) { result.append(String(line)) }
        }
        return result
    }

    /// Every Swift file in `Sources/KromoraKit`, keyed by its path relative to that directory.
    static func kromoraKitSources() throws -> [(path: String, text: String)] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KromoraKit", isDirectory: true)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var sources: [(path: String, text: String)] = []
        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let path = String(url.path.dropFirst(root.path.count + 1))
            sources.append((path, try String(contentsOf: url, encoding: .utf8)))
        }
        return sources.sorted { $0.path < $1.path }
    }

    /// P1-11: the guard reader treats `#else` as shared code and honors nesting, so a file cannot hide
    /// an AppKit use behind a guard that does not mean macOS only.
    func testUnguardedLinesReaderHonorsNestingAndElse() {
        let source = """
            import Foundation
            #if os(macOS)
            import AppKit
            #if DEBUG
            let debugOnly = NSWindow.self
            #endif
            let macOnly = NSEvent.self
            #else
            import UIKit
            #endif
            #if canImport(AppKit)
            let notAMacGuard = 1
            #endif
            let shared = 2
            """
        XCTAssertEqual(
            Self.unguardedLines(of: source).map { $0.trimmingCharacters(in: .whitespaces) },
            ["import Foundation", "import UIKit", "let notAMacGuard = 1", "let shared = 2"]
        )
    }

    /// The manifest evaluates the starter-Look gate on every build, so a trap there breaks `swift build`
    /// for everyone. Its comment strip must keep the empty piece: with empty pieces omitted, a bare `#`
    /// has nothing to index and `# 0.1 0.2 0.3` reads as a table row. The manifest cannot be imported
    /// by a test, so this reads its source, like the other manifest checks in this file.
    func testStarterLookGateKeepsTheEmptyCommentPiece() throws {
        let manifest = try Self.manifest
        let strips = manifest.split(separator: "\n").filter { $0.contains("separator: \"#\"") }
        XCTAssertEqual(
            strips.count, 1, "Expected one starter-Look comment strip, found \(strips.count)"
        )
        XCTAssertTrue(
            strips.allSatisfy { $0.contains("omittingEmptySubsequences: false") },
            "The starter-Look comment strip must keep empty pieces: \(strips)"
        )
    }

    /// Every target, not just the library. `KromoraKit` was clean before this step; the executable and
    /// the test target were never checked at all, and the test target is where the one remaining
    /// diagnostic actually lived.
    func testEveryTargetIsInSwift6LanguageMode() throws {
        let manifest = try Self.manifest
        let declared = manifest.components(separatedBy: ".swiftLanguageMode(.v6)").count - 1
        XCTAssertEqual(
            declared, 3,
            """
            All three targets — KromoraKit, Kromora, KromoraKitTests — must declare Swift 6 language mode. \
            A 6.x tools version already defaults to it, so dropping these would not fail the build \
            today; it would only make the next tools-version change silently load-bearing. Found \
            \(declared) declaration(s).
            """
        )
        for target in ["KromoraKit", "Kromora", "KromoraKitTests"] {
            XCTAssertTrue(manifest.contains("name: \"\(target)\""), "\(target) is missing from the manifest")
        }
    }

    /// The module compiles with no concurrency escape hatches. Steps 4–7 promised zero, and the
    /// promise is what makes "Swift 6 mode is on" mean something — the mode is trivially satisfiable
    /// by opting out file by file.
    func testTheModuleUsesNoConcurrencyEscapeHatches() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))

        var offenders: [String] = []
        var scanned = 0
        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                // Doc comments discuss these by name — only real code counts.
                guard !trimmed.hasPrefix("//") else { continue }
                for hatch in [
                    "@unchecked Sendable", "nonisolated(unsafe)", "@preconcurrency",
                    "uncheckedState", "withLockUnchecked"
                ]
                where trimmed.contains(hatch) {
                    offenders.append("\(url.lastPathComponent): \(trimmed)")
                }
            }
        }
        XCTAssertGreaterThan(scanned, 20, "expected to scan the whole module, saw \(scanned) files")
        XCTAssertEqual(offenders, [], "Swift 6 mode is only worth having without opt-outs")
    }

    /// `Task.detached { … }.value` drops cancellation and priority inheritance; use a `@concurrent`
    /// function instead. A detached task is only for work that is stored and cancelled explicitly
    /// (or fire-and-forget), and each such file is listed here with its remaining call count.
    func testTaskDetachedStaysWithinTheAllowList() throws {
        let allowed: [String: Int] = [
            "SourceSessionCoordinator.swift": 2,    // stored metadata / first-frame tasks
            "DeriveCoordinator.swift": 1,           // stored, cancelled workers
            "ImageCollection.swift": 1,             // stored metadata task
            "ImageWorkScheduler.swift": 1,          // scheduler-owned stored task
            "RenderEngine.swift": 1,                // shared developed-source flight, stored
            "EditDocumentStore.swift": 1,           // test-only write delay that must ignore cancellation
            "MountedMediaVolumeProvider.swift": 1,  // scan stream task cancelled on termination
            "PortableLibrarySession.swift": 5,      // stored backfill/repair tasks + fire-and-forget retry
        ]
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var counts: [String: Int] = [:]
        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), trimmed.contains("Task.detached") else { continue }
                counts[url.lastPathComponent, default: 0] += 1
            }
        }
        XCTAssertEqual(counts, allowed, "Use a @concurrent function instead of a new Task.detached")
    }

    func testEvaluationHarnessStaysOutOfShippingSources() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let forbidden = [
            "AutoCandidateEvaluator", "AutoEvaluatedRender", "AutoEvaluationReport",
            "VisionAestheticsDiagnostics", "writeArtifact("
        ]
        var offenders: [String] = []
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        )
        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for symbol in forbidden where text.contains(symbol) {
                offenders.append("\(url.path): \(symbol)")
            }
        }
        XCTAssertEqual(
            offenders, [],
            "file-writing evaluation and Vision-aesthetics harnesses belong to KromoraKitTests"
        )
    }

    /// Trend guard, not a goal: `AppViewModel.swift` stood at 5,117 lines after the KRMA-874…877, 884–887
    /// extractions. The ceiling leaves modest headroom; new workflows belong in a coordinator.
    func testAppViewModelDoesNotRegrow() throws {
        let ceiling = 5_120
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KromoraKit/ViewModels/AppViewModel.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let lineCount = source.isEmpty ? 0 :
            source.filter { $0 == "\n" }.count + (source.hasSuffix("\n") ? 0 : 1)
        XCTAssertLessThanOrEqual(
            lineCount,
            ceiling,
            """
            AppViewModel.swift has \(lineCount) lines (ceiling \(ceiling)). Extract the new workflow into \
            a focused coordinator instead of growing the composition root; see docs/architecture/application.md.
            """
        )
    }
}
