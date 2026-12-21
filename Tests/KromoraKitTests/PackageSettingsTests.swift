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

    /// P1-01 starting inventory for platform boundaries. Each shared KromoraKit source that imports AppKit
    /// today is listed here until its owning P1 ticket moves the AppKit use behind a Mac-only boundary
    /// (ledger: docs/research/ios-api-build-audit.md; briefs: docs/research/shared-mobile-architecture.md).
    /// The check is exact in both directions: a new AppKit import fails, and an entry whose import has
    /// been removed must also leave this list, so the inventory never drifts from the source.
    func testAppKitImportsStayWithinTheTrackedInventory() throws {
        let inventory: Set<String> = [
            "Models/KromoraWindowAppearanceController.swift",
            "Platform/PhotoKitRasterBridge.swift",  // P1-09: `#if os(macOS)` AppKit arm; UIKit arm on iOS.
            "Presentation/ActiveLibraryChooser.swift",
            // P1-10: export panels, Share picker, and file promises.
            "Presentation/AppKitExportDelivery.swift",
            "Presentation/AppKitFileDialogAdapter.swift",
            "Presentation/AppKitRasterDisplay.swift",
            "Presentation/AppKitSettingsFolderAdapter.swift",
            // P1-10: Share picker sessions and the Copy service.
            "Presentation/AppKitSharePicker.swift",
            // P1-10: moved from ViewModels/ExportCoordinator.swift.
            "Presentation/ExportFormatAccessoryView.swift",
            "Presentation/ExportSetupAccessory.swift",
            "Presentation/ImageDropPasteboard.swift",
            "Presentation/KromoraAppDelegate.swift",
            "Presentation/MaskInteractionPresentationBridge.swift",
            "Presentation/SheetPresenting.swift",
            "Presentation/TerminationGuard.swift",
            "ViewModels/ApplicationShellCoordinator.swift",
            "ViewModels/AppViewModel.swift",
            "ViewModels/AppViewModel+Masking.swift",
            "ViewModels/AppViewModelContextMenu.swift",
            "ViewModels/CanvasWorkflowCoordinator.swift",
            "ViewModels/IdleFrameWarmerCoordinator.swift",
            "ViewModels/LibraryPhotoPromise.swift",
            "ViewModels/MaskingWorkflowCoordinator.swift",
            "ViewModels/PreviewAdmissionCoordinator.swift",
            "ViewModels/RetouchWorkflowCoordinator.swift",
            "ViewModels/ReviewPromptCoordinator.swift",
            "Views/AppearanceModePicker.swift",
            "Views/ContentView.swift",
            "Views/CropInspectorView.swift",
            "Views/FilmstripView.swift",
            "Views/ImageDropDelegate.swift",
            "Views/KromoraAboutView.swift",
            "Views/KromoraTheme.swift",
            "Views/LibraryCellClickSurface.swift",
            "Views/LibraryContextMenuItems.swift",
            "Views/LibraryGridView.swift",
            "Views/LightInspectorView.swift",
            "Views/MaskingWorkspace.swift",
            "Views/MaskPointerSurface.swift",
            "Views/NeutralOriginSlider.swift",
            "Views/RemovableMediaSelectorView.swift",
            "Views/RetouchCanvasOverlay.swift",
            "Views/ShareAnchorView.swift",
            "Views/SliderValueField.swift",
            "Views/SourceBrowserView.swift",
        ]
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/KromoraKit", isDirectory: true)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var importers: Set<String> = []
        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            let importsAppKit = text.split(separator: "\n").contains {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("import AppKit")
            }
            guard importsAppKit else { continue }
            importers.insert(String(url.path.dropFirst(root.path.count + 1)))
        }
        XCTAssertEqual(
            importers.subtracting(inventory), [],
            "New AppKit import in shared KromoraKit sources. Move it behind a Mac-only platform boundary, or list it here with its owning ticket."
        )
        XCTAssertEqual(
            inventory.subtracting(importers), [],
            "These inventory entries no longer import AppKit. Remove them from the P1-01 inventory."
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
