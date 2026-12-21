# iOS API and build compatibility audit (P0-02, KRMA-1291)

## Scope and disposition

Audited `998106ed966cb82a994f2be2c3d3ff415e8e408a` (`KRMA-1290: clarify offline import limitation`), December 20, 2026 local time. The roadmap is `.context/plans/2026-12-17-ios-ipados-universal-app-plan.md`, sections 1–11. It was absent from the isolated checkout but readable in the main checkout. The target is native iPhone and iPad on iOS/iPadOS 26+, retaining the existing macOS 26+ arm64 app, using Xcode 27+, Swift 6 and Apple frameworks.

**Feasible to proceed with the planned incremental extraction.** The audited library target cannot currently compile as a whole on iOS. Real shared path validation, JSON coding, security-scope lifetime, render-scale calculation, working colour spaces and RAW settings (including the highlight-recovery setter) compiled to arm64 objects for both iOS destinations. The existing Metal sources compiled for both destinations as well. This supports reuse of one durable format and one processing implementation. Platform-native UI, bookmark/lease policy, resource packaging and composition require the concrete work below. No new account, signing, hardware or human blocker is necessary for P1.

## Executed checks

- Host: macOS 27.2.1 (26B131), arm64, Xcode 27.2 (27B52), Apple Swift 6.4.2 (`swift-driver 1.168.6`). `xcodebuild -showsdks` reported iPhoneOS, iPhoneSimulator and macOS 27.2. Targets below use deployment 26.0; the 27.2 SDK enforces declaration availability against that floor. `xcrun simctl list runtimes` reported iOS 26.0, 26.2, 26.4, 26.5 and 27.0 (also 18.x). No simulator was booted.
- Inventory: `find Sources/KromoraKit -name '*.swift'`, `find Tests/KromoraKitTests -name '*.swift'`, `rg -n '^import ' Sources Tests Kromora`, `rg -n` for AppKit classes, `nsImage:`, `nsColor:`, window/keyboard/scene modifiers, Darwin process/filesystem operations, bookmark options, Photos, Metal and Vision. Inspected manifest, Xcode project, config, launchers, CI/scripts, test settings/invariants and adapter entry points. See the file-level inventory below. Counts are source files, independent of test method count.
- **Pass:** emitted Swift module and Mach-O arm64 object from the following **unmodified repository files**, with Swift 6 and warnings as errors, for `arm64-apple-ios26.0` and `arm64-apple-ios26.0-simulator` (all four exit 0). No substitute types, stubs, or platform guards. The module deliberately selects independent representative units; adding `CubeLUT`/`ExportFormat` initially required dependent `RenderCacheHash`/`ExportOptions`/`PhotosExportOptions` types, so those are outside this compilation claim.

From the repository root (zsh or bash):

```sh
out=$(mktemp -d)
for platform in iphoneos iphonesimulator; do
  target=arm64-apple-ios26.0
  if [ "$platform" = iphonesimulator ]; then target=arm64-apple-ios26.0-simulator; fi
  sdk=$(xcrun --sdk "$platform" --show-sdk-path)
  xcrun --sdk "$platform" swiftc -swift-version 6 -warnings-as-errors \
    -target "$target" -sdk "$sdk" -emit-module -module-name KromoraAudit \
    -emit-module-path "$out/$platform.swiftmodule" \
    Sources/KromoraKit/Models/{PackageJSONCoder,PackagePath,SecurityScopedResourceAccess,WorkingSpace,RenderScale,RAWCapabilities,NumericClamping,RAWDevelopSettings,HexEncoding}.swift
  xcrun --sdk "$platform" swiftc -swift-version 6 -warnings-as-errors \
    -target "$target" -sdk "$sdk" -whole-module-optimization -emit-object \
    -module-name KromoraAudit -o "$out/$platform.o" \
    Sources/KromoraKit/Models/{PackageJSONCoder,PackagePath,SecurityScopedResourceAccess,WorkingSpace,RenderScale,RAWCapabilities,NumericClamping,RAWDevelopSettings,HexEncoding}.swift
done
file "$out"/*.o
```

- **Pass:** a second object build of unmodified `Models/CompletedFrameTexture.swift` (Objective-C associated object for GPU texture lifetime) and `Models/ImageMetadata.swift` (ImageIO read/metadata parsing) succeeded for both destinations, exit 0 with no Swift warnings. In the loop above use the same `swiftc` object command with `-module-name KromoraFrameAudit -o "$out/$platform-frame.o" Sources/KromoraKit/Models/{CompletedFrameTexture,ImageMetadata}.swift`.

- **Pass:** all four offline Metal compiler invocations below exited 0. `file` classified the CI output as a MetalLib core image library and presentation output as a MetalLib executable (version 1.2.9). Existing committed binaries are identified as MacOS by `file`. This is compile evidence; loading or executing those libraries in an iOS process remains P0-04/P3-01/P3-03's responsibility.

```sh
r=Sources/KromoraKit/Resources
xcrun --sdk iphoneos metal -fcikernel -mios-version-min=26.0 "$r/KromoraCIKernels.ci.metal" -o "$out/device-ci.metallib"
xcrun --sdk iphoneos metal -mios-version-min=26.0 "$r/PreviewSurface.metal" "$r/MaskDiscovery.metal" -o "$out/device-presentation.metallib"
xcrun --sdk iphonesimulator metal -fcikernel -mios-simulator-version-min=26.0 "$r/KromoraCIKernels.ci.metal" -o "$out/simulator-ci.metallib"
xcrun --sdk iphonesimulator metal -mios-simulator-version-min=26.0 "$r/PreviewSurface.metal" "$r/MaskDiscovery.metal" -o "$out/simulator-presentation.metallib"
```

- **Expected failures:** actual `Models/KromoraStorage.swift` (`picturesDirectory`) produced `'homeDirectoryForCurrentUser' is unavailable in iOS`; `Models/DeviceName.swift` produced a CFString bridging diagnostic in isolation, and a standalone SystemConfiguration call independently produced `'SCDynamicStoreCopyComputerName' is unavailable in iOS`; `Models/KromoraWindowAppearanceController.swift` produced `no such module 'AppKit'`. Each typecheck exited 1. A distinct API probe (below) reproduced unavailable bookmark options and SwiftUI scene/exit APIs, missing `proc_pidinfo`/`proc_bsdinfo`/`PROC_PIDTBSDINFO`, and Mac-specific review calls (deprecated on iOS). This confirms blockers even after changing imports.
- **Pass:** positive SDK API probe (below) typechecked under Swift 6 with warnings as errors on device and simulator targets (both exit 0). Its calls do not execute. In particular `mountedVolumeURLs`, `.picturesDirectory`, `flock`, `clonefile`, `F_FULLFSYNC`, `sysctlbyname`, `.menuIndicator`, `.defaultSize`, and `.windowResizability` do compile on the iOS 26 floor. Their mobile semantics/UX require policy; they should not be categorized as unavailable SDK declarations.

## Ownership ledger

Paths in the source tables are relative to `Sources/KromoraKit/`. Locations are pinned to the audited revision; refresh on the implementation base. Each row distinguishes confirmed SDK errors from Mac behavior and dependency issues inferred from inspection. The owner IDs are roadmap tickets, and arrows give the relevant prerequisite/consumer relationship (other existing predecessors remain in DispatchGraph). Follow the existing P1 sequence rather than trying to make the whole library compile merely by adding `.iOS(.v26)`.

### Durable, filesystem, import and delivery

| Source location and entry point | Blocking API or mobile policy | Required seam, owner and dependency |
| --- | --- | --- |
| `Models/KromoraStorage.swift:19–117` (`applicationSupportRoot`, `cachesRoot`, `projectionRoot`, `picturesDirectory`, default export/Look directories, `root`), `Models/ActiveLibrarySelection.swift:107` (`resolve`), `Models/PackageOpening.swift` | `homeDirectoryForCurrentUser` unavailable; Pictures default, folder choice, user preferences and projections keyed by logical library ID presume Mac filesystem. | Inject directory/access policy; keep Mac paths and migration, use container-scoped durable libraries and disposable projections on mobile. P1-02 KRMA-1302 (P1-01/P0-05) → P2-01 KRMA-1314 (P0-06/P0-10, P1-08) for instance registry, separate logical and local IDs. |
| `Models/PhotoAsset.swift:362` (`PhotoAssetSource.bookmarkData`), `ActiveLibrarySelection.swift:52,67–71,107–111` (`bookmark`, `resolve`), `KromoraSettings.swift:265–347,436–441` (`setDefaultFolder`, folder restoration and legacy migration), `LUTLibrary.swift:266–293,493–528` (`restoreFolder`, `saveBookmark`, `restoreImportedLUTs`, `persistImportedBookmarks`) | `.withSecurityScope` unavailable for both `URL.bookmarkData` and `URL(resolvingBookmarkData:)`. Encoded Mac bookmarks are device-local grants. | Move grant creation/resolution and stale/revoked access behind a platform service; keep value encoding and original identity; avoid granting authority from a transported path/bookmark. Mobile owned library lives in container; user-selected input scopes are transient and balanced. P1-02 KRMA-1302 (P0-05) → P1-04 KRMA-1306 (P0-07), P2-01 KRMA-1314 and P2-07 KRMA-1322. User Look import later KRMA-1347. `SecurityScopedResourceAccess` itself compiled unmodified. |
| `Models/DeviceName.swift:7–13` (`current`); `PortablePackageTransaction.swift:101–154` (`PortablePackageLeaseInfo.localWriterState`, `currentHostID`, `processStartTime`, `currentProcessIdentity`) | `SCDynamicStoreCopyComputerName` unavailable, `proc_bsdinfo`, `proc_pidinfo`, `PROC_PIDTBSDINFO` absent. `sysctlbyname("kern.uuid")` compiles, but its result/availability and cross-process inspection on iOS are unproven. PID reuse, protected data and suspension make elapsed lease expiry insufficient. | Inject display name and owner identity/liveness policy, retain Mac host + PID/start-time behavior; use persisted local installation identity, fresh process/session token and fenced app-local writer lock for mobile; fail closed on uncertain ownership. P1-02 KRMA-1302 (P0-05 KRMA-1295) → P2-02 KRMA-1316 (P2-01) implements lease algorithm. Existing optional fields remain readable. |
| `Models/PortablePackageTransaction.swift:271–275,965–984,1757–1765` (`flock` mutation gate, staged file clone/hash, `fullSync`, directory flush); `PortableLibrarySession.swift` (heartbeat/index/mutations); `PortableLibraryPackage.swift`, `PortablePackageEditSidecar.swift`, `PortablePackageImport.swift`, `PackageJSONCoder.swift`, `PackagePath.swift` | `flock`, `clonefile`, `fcntl(F_FULLFSYNC)` compile; APFS clone behavior, directory fsync/protection, atomic replacement and suspension recovery are open runtime questions. | Retain common transaction journal/rollback/content validation and bounded copy fallback, test each I/O boundary under injected failure; P0-05 → P2-02, P2-03 KRMA-1319 (format), P2-04 KRMA-1320 (durable edit checkpoint), P2-13 KRMA-1324 (lifecycle). No relaxed sync or success-on-failure. |
| `Models/MediaVolume.swift:44–51,304–405` (`resolvedAccessURL`, `MountedMediaVolumeProvider.discoverMountedVolumes`, `scanMountedVolume`), `ViewModels/LibraryMediaWorkflowCoordinator.swift:137–194,226,477` (`openFolder`, `handleDroppedURL[s]`, `requestAccess`) | Bookmark option unavailable; mounted-volume discovery and mount notifications are Mac UX even though enumeration API compiles; source access can disappear mid-import. | Keep selection, streaming scan/validation and plan common; Mac-specific mounted volume discovery/notifications, mobile document-picker URL and coordinated access with scope/staging. P1-02 → P1-04 KRMA-1306 (P0-07 KRMA-1296) → P2-07 KRMA-1322 / P2-09 KRMA-1332. |
| `Presentation/AppKitFileDialogAdapter.swift` (`FileDialogProviding`, `AppKitFileDialog`, lease recovery confirmation), `AppKitSettingsFolderAdapter.swift` (`WorkspaceRevealing`, `AppKitWorkspaceRevealer`), `ActiveLibraryChooser.swift` (`AppRelaunching`, `AppKitRelauncher`, `ActiveLibraryChooser`), `SheetPresenting.swift` (`AppKitSheetPresenter`) | `NSOpenPanel`, `NSSavePanel`, `NSAlert`, `NSWindow`, accessory `NSView`, `NSWorkspace`, quit/relaunch. Existing sheet/file protocol signatures include native types. | Make common selection/access/confirmation contracts value-only; isolate Mac callers/adapters, native picker, alert and in-process library selection on mobile. P1-04 KRMA-1306 and P1-11 KRMA-1308 feed P1-05 KRMA-1309; P2-01/P2-11 KRMA-1328 for mobile manager and P2-07 for picker. |
| `Presentation/ImageDrop.swift` (parse pasteboard, `NSFilePromiseReceiver`), `Views/ImageDropDelegate.swift`, `ViewModels/PackageSourceImportCoordinator.swift:253` (`importDroppedPromises`); `SourceImportPlan.swift` | `NSPasteboard`, AppKit file promises and bitmap types in input APIs. | Common plan takes validated file-backed originals or scoped URLs; inbound drop/promise resolution stays Mac adapter, mobile picker/item-provider temporary files staged before callback ends. P1-04 (P0-07) → P2-07. Keep existing `openSourceFolder`, duplicate and import-open fence paths. |
| `ViewModels/PhotosImportCoordinator.swift:95–218` (`PhotosPickerImportProvider`, read authorization and `PHAssetResourceManager.writeData`), `Models/PhotosThumbnailLoader.swift:97–176` (`PhotoKitThumbnailProvider`), `Views/PhotosImportReviewView.swift:162` | PhotosUI/Photos APIs compile in probe; PhotoKit `requestImage` returns platform-native image, picker access differs from read/write library authorization. Existing original-resource staging may still materialize bytes for downstream provider. | P1-03 common raster contract and P1-04 source adapter; P0-07 → P2-08 KRMA-1326 file-backed provider (RAW+JPEG and edited/cloud-only classification, no silent substitution), P2-18 KRMA-1331 native picker/permissions, then P2-09. |
| `ViewModels/ExportCoordinator.swift:513,931–1004,1100+` (`batchExportDialog`, `copyStagedFile`, `resolveScopedURL`, `ExportFormatAccessoryView`); `Presentation/ExportSetupAccessory.swift` (`ExportSetupAccessoryView`, `ExportBackAccessoryView`) | NS save/open dialog, accessory NSView/NSControl/NSTableView, bookmark option. | Separate options/naming/render/job snapshots and file publication from Mac dialogs, stage file then deliver via mobile destination. P1-10 KRMA-1307 (P1-02/P0-03) → P3-10 KRMA-1337, P3-15 KRMA-1341. |
| `ViewModels/ExportWorkflowCoordinator.swift:140–205` (`shareDialog`, `exportDialog`, `editInExternalEditor`, `exportOriginalWithSettings`) and sharing/copy helpers; `LibraryPhotoPromise.swift`, `AppViewModelContextMenu.swift:102–115` (`libraryDragRequest`, `libraryDragProviders`); `Views/ShareAnchorView.swift` | AppKit `NSSharingServicePicker`, `NSSharingService`, `NSPasteboard`, `NSFilePromiseProvider`, `NSWorkspace`, `NSView`; desktop external-app invocation. | Keep shared snapshot and job result contract, Mac delivery adapter, UIActivity/Files delivery for mobile; file-promise routing remains native. P1-10 → P1-11 / P3-15; P3-10 owns shared single export. Later KRMA-1359 owns iPad drag/drop. |
| `Models/PhotosDelivery.swift:87–159` (`PhotoKitDelivery`, authorization); `ExportOptions.swift`, `ExportRasterizer.swift`, `Models/OriginalSettingsBundle.swift` | Photos APIs compile; current read/write authorization and album selection cannot assume grant for add-only. | Preserve common format/snapshot, narrow destination contract, native add-only delivery and truthful partial outcomes. P1-10 → P3-16 KRMA-1342 (P3-10) and P0-07. Full output/metadata options later KRMA-1364. |

### Processing and publication

| Source location and entry point | Finding | Owner, proposed change and dependency |
| --- | --- | --- |
| `Models/Thumbnails.swift` (`PlatformThumbnailProvider`, `ThumbnailImageCache`), `PhotosThumbnailLoader.swift` (`PhotosThumbnailState`/provider), `ImageCollection.swift` (`ImageCollectionPresentationModel`), `ViewModels/EditedThumbnailCoordinator.swift`, `LibraryHandoffState.swift:14,107,181`, `SourceSessionCoordinator.swift:46,58,93,334`, `AppViewModel.swift:845–852,1033,2485` | AppKit `NSImage` stored, passed between coordinators, cached and used for first frame. On iOS the Photos callback yields UIImage; `Image(nsImage:)` unavailable. | Carry `CGImage` plus asset/revision, geometry and colour tag at publication boundary; create native display at view boundary, maintain first-frame and freshness behavior. P1-03 KRMA-1303 (P1-01/P0-04) feeds P1-11/P1-05 and P2-05 KRMA-1317; retain `ThumbnailFrameStore`, `ThumbnailFrameEncoding`, `OriginalThumbnailLoader` and demand scheduling. |
| `Models/ImageDecoder.swift:64–248` (`prepareStandard`, `load`, `developRAWNeutral`, `developedImage`), `ImageSource.swift` (`classify`, `resolve`), `RenderEngine.swift:3012–3173` (RAW session/capability defaults), `RAWDevelopSettings.swift:102–145` (`apply`) | RAW setting setters compiled, including `isHighlightRecoverySupported`/`isHighlightRecoveryEnabled`. No evidence that each camera codec, output extent or capability flag behaves identically; classification depends on actual ImageIO/RAW data and existing bookmark-bearing `PhotoAsset`. | P1-02 → P1-09 KRMA-1304 (P0-04 KRMA-1294); share decode policy and graph, qualify via fixture capability matrix and report unsupported features deterministically. P3-01 KRMA-1315 owns shared render capability/output contract. No separate mobile renderer. |
| `Models/RenderPipeline.swift`, `RenderEngineResources.swift:48–58,238–248` (`CIContext`/queue creation), `RenderEngine.swift:569–572` (presentation device/context), `WorkingSpace.swift`, `ExportRasterizer.swift:21–56` | Compile pass for colour spaces and raw settings, SDK probe for `CIContext`, `CIRenderDestination`, `.RGBA16` and `.rgba16Float`. CompletedFrameTexture attachment and ImageMetadata compiled as real source files. Full pipeline and device allocation are untested. Force-unwrapped Metal device/queue and unrestricted full-size raster require explicit capability/admission policy. Vision foreground/person/saliency/face requests compile, but `Models/PhotoAnalysis/VisionSemanticMaskProvider.swift:242,307,460,501,550` and retouch analysis require revision/runtime qualification. | P1-09 (P0-04) → P3-01 (P1-08, P0-04, P0-10); keep actor-owned CI/Metal and common working space; preserve output colour/bit-depth and render error contracts. P3-02 KRMA-1321 (P0-09) calibrates memory/admission, cache eviction, resource pressure; do not claim RAW support or output fidelity from typechecking. |
| `Support/CIKernelLibrary.swift:88–154` (`CIColorKernel`/`CIKernel` library loading), `Support/KromoraKitResourceBundle.swift` (`bundle`, `presentationMetallibData/URL`), `Resources/KromoraCIKernels.ci.metal`, `PreviewSurface.metal`, `MaskDiscovery.metal`; `scripts/build-metal-libraries.sh:26–58` | Existing precompiled libraries are macOS-targeted. Actual source compiles for device and simulator. Current loader assumes one basename and copy-only SwiftPM resources. | P1-01 KRMA-1300 (P0-02/P0-03) defines platform resource ownership; P1-09 (P0-04) ensures kernel selection/load and freshness; P1-12 KRMA-1312 adds per-platform artifact verification; P3-01/P3-03 KRMA-1318 qualify real kernel names and draws. Produce separate macOS/device/simulator artifacts from identical sources; select explicitly, fail closed on missing loader input, preserve freshness hash and no runtime source compilation. |
| `Views/PreviewSurface.swift:207–224,1419–1533,1678–1727,1915` (`attachDisplayView`, `requestDisplay`, `PreviewSurfaceView.make/update/dismantleNSView`, coordinator display lifecycle), `MaskDiscoveryOverlay.swift:85–233`, `PreviewView.swift:34,504` | `MTKView` itself cross-platform; AppKit `NSViewRepresentable`, NSWindow/NSApplication events, `setNeedsDisplay(rect)`, `effectiveAppearance`, `NSScreen.backingScaleFactor`, `Color(nsColor:)` are platform-specific. `MetalKit` and SwiftUI imports can mask these indirect dependencies. | P1-11 isolates Mac view wrapper/display events before composition; P3-03 (P3-01/P0-08; coordinates resource limits with P3-02) implements `UIViewRepresentable` + MTKView, shared draw and texture ownership/revision ledger, mobile scene/display scale and touch mapping. P3-05 KRMA-1336 consumes viewport; mask discovery visual/pointer integration later. Real GPU presentation and device memory limits remain B5-02. |

### Composition, lifecycle, presentation and input

| Source location and entry point | Finding | Owner and dependency |
| --- | --- | --- |
| `ViewModels/AppViewModel.swift:1013–1048,1185,1427,4930–4934` (init defaults, composition, idle activity); `Presentation/AppLaunch.swift:18–78` (default `AppKitSheetPresenter`, `open`, lease prompt); `ApplicationShellCoordinator.swift:49–75` (mount and active/inactive notifications); `IdleFrameWarmerCoordinator.swift` (activity/pressure scheduling) | Mac service types/defaults, NSWorkspace/NSApplication notifications, Mac modal coverage and activity gates. Some imports are unnecessary once dependencies are injected. | P1-05 KRMA-1309 (P1-03/09/10/11, P0-03) resolves native dependencies at shell and injects shared services, retains one mutation/session owner, Swift Observation and one render actor. P1-06 native scene follows; P2-13 handles inactive/background checkpoint and protected data; P3-02 tunes warmer/admission. |
| `Presentation/KromoraAppDelegate.swift` (`KromoraAppDelegate`, `LibraryReleaseFlow`, quit callbacks), `TerminationGuard.swift` (`TerminationGuard`, `AppKitQuitConfirmation`), `KromoraScene.swift:5–32` (`KromoraScene.body`), `Models/KromoraWindowAppearanceController.swift` | NSApplication delegate, windows, confirmation, `Window`, `.windowStyle(.titleBar)`, Mac Settings scene. `.defaultSize`/`.windowResizability` compile on iOS 26, but single adaptive workspace policy differs. | Mac shell remains exclusive; common dirty-work/cancellation decisions are injectable, mobile scene lifecycle and settings navigation native. P1-11 → P1-05 → P1-06 KRMA-1310 (P0-08), P2-13. |
| `ViewModels/ReviewPromptCoordinator.swift:14–36` (`SystemReviewPromptPresenter.requestReview`, `isWindowCovered`) | `NSApp.keyWindow?.contentViewController` and Mac modal gate; use `AppStore.requestReview(in: UIWindowScene)` (positive probe) with native scene/activity context and same policy. | P1-05 (P1-10/P1-11) isolates native review presenter and eligibility dependency; mobile shell P1-06 supplies it or defers presentation until eligible. |
| `Views/KeyboardSurface.swift:28–159` (`KeyboardSurface`, `KeyboardOwnership`, `WindowReader`, `KeyboardChainTail`), `MenuCommands.swift` (`KromoraCommands`, `UndoRedoRouting`), `ViewModels/KeyboardCommandRouter.swift` | NSResponder, selector `onCommand`, NSEvent, NSWindow, NSText field ownership, Mac command menu placement and `.onExitCommand` unavailable. Keep action/shortcut catalog and focus semantics; native iPad commands and focus, phone action affordances. | P1-11 (P1-03/04/10/P0-03), P1-05; richer command/pointer/drag drop integration KRMA-1359. |
| `Views/NeutralOriginSlider.swift`, `SliderValueField.swift`, `LibraryFacetSidebar.swift`, `CropInspectorView.swift`, `LightInspectorView.swift`, `LookInspectorView.swift`, `StatusBar.swift` | NSSlider/NSSliderCell, NSGraphicsContext, NSBezierPath, NSColor, NSWindow, NSText and `.onExitCommand`; `Color(nsColor:)` appears even without AppKit import. | P1-11 contains Mac-only controls; share adjustment binding/range/geometry/formatting values. Native precision controls P3-06 KRMA-1338, crop P3-07 KRMA-1339, Light/Color P3-12 KRMA-1343, Library P2-06 KRMA-1325, bundled Looks P3-14 KRMA-1345. |
| `ViewModels/AppViewModel+Masking.swift:151,161`, `MaskingWorkflowCoordinator.swift:1048,1187`, `RetouchWorkflowCoordinator.swift:102`; `Presentation/MaskInteractionPresentationBridge.swift`, `Views/MaskPointerSurface.swift`, `MaskingWorkspace.swift`, `RetouchCanvasOverlay.swift`, `CanvasWorkflowCoordinator.swift` | `NSEvent.ModifierFlags`, global modifier state, cursor, NSView pointer tracking, NSColor bridge. | Introduce value-only input (point, relative deltas, modifiers, pressure) at common coordinator boundary; P1-11 isolates Mac adapter and retains state/math. P3-03/05/07/13 use touch canvas; full Pencil, masking, retouch owners KRMA-1353/1354/1355. |
| `Views/ContentView.swift`, `LibraryCellClickSurface.swift`, `LibraryContextMenuItems.swift`, `LibraryGridView.swift`, `FilmstripView.swift`, `SourceBrowserView.swift`, `RemovableMediaSelectorView.swift`, `PhotosImportReviewView.swift` | NSWindow, NSEvent modifier/click routing, NSViewRepresentable, NSDraggingSource/NSFilePromiseProvider, `Image(nsImage:)`, Mac layout and context action assumptions. | P1-11 isolates native Mac views, P1-03 raster publication, P1-04 import, P1-10 delivery precede P1-05. P1-06 mobile shell, P2-06 browsing/P2-17 KRMA-1330 selection/culling, P2-09/P3-05 native navigation. |
| `ViewModels/DeriveCoordinator.swift:69`, `LookSaveCoordinator.swift:37`, `LookLibrarySheets.swift`, `Views/KromoraSettingsView.swift:19–20`, `RecipeExtractorSheet.swift:18`; `ViewModels/FirstFramePresentationCoordinator.swift`, `Views/AnalysisDebugPanel.swift`, `MaskingPanel.swift` | Indirect Mac adapter defaults, sheet protocol with native type parameters, or coupling to `PreviewSurface`. `FileDialogProviding`/`SheetPresenting` signatures need value-only entry points before calling from shared coordinators. | P1-04/P1-10 → P1-11/P1-05; route native sheet dependencies via composition, keep derived/save workflows and frame policy common. Mobile custom Look workflow later KRMA-1347; P3-03 handles canvas surface. |
| `Views/KromoraTheme.swift`, `AppearanceModePicker.swift`, `KromoraAboutView.swift`, `OnboardingViews.swift`, `StatusBar.swift` | NSColor/NSAppearance and named Mac system colours, `NSApplication.applicationIconImage`, `Color(nsColor:)`, Mac About window and keyboard hint. | P1-11 native Mac visual shell; common semantic tokens and onboarding values, mobile semantic UIKit/SwiftUI colours and asset image via P1-06. P4 onboarding/accessibility KRMA-1365/1369. |

## Build, resources and tests

| Location | Current boundary and action |
| --- | --- |
| `Package.swift` (`Package.platforms`, products, targets and starter Look validation) | Only `.macOS(.v26)`. One library, one Mac development executable, one mixed test target. Explicit Accelerate/Photos/PhotosUI/Vision links are Apple frameworks. Add `.iOS(.v26)` in P1-01, retain Swift 6 per target, zero dependencies, `.copy("Resources")` and fail-closed starter Look manifest. Mac executable remains a macOS-only destination; build the **library product** for iOS and the native mobile Xcode scheme when present. SwiftPM manifest runs on host. Define platform-specific source ownership/guards by file; avoid guarding away shared workflows. |
| `Sources/Kromora/KromoraApp.swift`, `Kromora/KromoraApp.swift` | Both have `@NSApplicationDelegateAdaptor(KromoraAppDelegate.self)` and `KromoraScene`. Both remain thin Mac launchers, development vs signed packaging. P1-06 KRMA-1310 adds one native iOS launcher (SwiftUI App/scene) with device families 1, 2; no Catalyst target or duplicate engine. Depends on P1-05 and P0-01/P0-08. |
| `Kromora.xcodeproj/project.pbxproj:160–190`, shared schemes, `Config/{Base,Debug,Release}.xcconfig`, `Kromora/Info.plist`, `Kromora/Kromora.entitlements`, asset catalog and `.icon` | Only Mac target/SDKROOT/SUPPORTED_PLATFORMS, `MACOSX_DEPLOYMENT_TARGET=26.0`, `ARCHS=arm64`, `EXCLUDED_ARCHS=x86_64`, `NSApplication` principal class, LS category, hardened runtime/App Sandbox/entitlements, bundle `com.last8.kromora.photo`; file-synchronized `Kromora/` contains only launcher Swift. P1-06 use separate configs, iOS deployment 26, `iphoneos iphonesimulator`, iPhone/iPad family, device orientation/window policy, generated iOS plist privacy keys (Photos read/add), correct icon/resource packaging and local library manager; same distribution identity as P0-01, no account changes. KRMA-1370 later packages beta. |
| `scripts/app-store-build.sh`, `verify-xcode-app.sh`, `verify-app-icon.sh`, `verify-app-signature.sh`, `check-sandbox-entitlements.py`, `smoke-macos-app.sh`, `disposable-app.sh`, `run-kromora-capture.sh` | Mac-specific macOS destination, `.app/Contents`, sandbox/signing, AppleScript, WindowServer, `xctest`/`xctrace` and physical display. Preserve Mac gates. Mobile unsigned generic device and simulator schemes, separate bundle layout/privacy/identity checks and simctl smoke in KRMA-1312 (P1-12), P0-11 KRMA-1297; no signing, display captures or archive required for P0–P4. |
| `scripts/build-metal-libraries.sh`, `scripts/ci-tests.sh`, `scripts/test-affected.sh`, `.github/workflows/ci.yml` | Metal build flag `-mmacosx-version-min`, one library per kind; Mac SwiftPM lanes, warning gate, affected filter, Mac Xcode package smoke on xcode-27. P1-01/P1-09 specify resources; P1-07 KRMA-1311 (P0-11/P1-06) partitions test targets; P1-12 adds unsigned generic iOS/simulator commands and equivalent checks. Preserve current Mac lanes; P1-08 KRMA-1313 integrated gate depends on P1-12. |
| `scripts/auto-evaluation-report.sh`, `auto-quality-report.sh`, `photo-intelligence-report.sh`, `photo-intelligence-derive.swift`, `generate-p3-starter-looks.swift`, `verify-library-package-metadata.sh`, `check-swift-format.sh`, `agent-worktree.sh`, `scripts/fixtures/` | Host developer commands and corpus/report generation. Keep as host tooling. Port only shared fixture inputs and deterministic models/corpus checks to mobile; no need to run host shell or render capture within app. P1-07/P1-12. |

### Test destination policy

There are 298 Swift files in `Sources/KromoraKit` and 359 Swift files in `Tests/KromoraKitTests`; 50 and 54 respectively explicitly import AppKit. Others reach Mac types through shared models or SwiftUI's Mac overlays. A grep-negative test is only a candidate for common tests. Retain the existing Mac suite names and coverage through extraction. Do not move every test that imports SwiftUI or XCTest automatically: test the common value/actor boundary where meaningful and keep Mac UI, responders, file promises and real windows in the Mac lane. The inventory below is a review queue for P1-07, not a final target allowlist.

- Common candidates: `PackagePathTests/testPackagePathRejectsAbsoluteTraversalAndDotComponents`, `RAWDevelopSettingsTests/testSettingsRoundTripAndOmitNilFields`, `RAWDevelopSettingsTests/testEveryGatedAdjustmentIsAppliedOnlyBehindItsOwnSupportedFlag`, `WorkingSpaceTests/testEveryCaseResolvesToARealColorSpace`; shared edit/crop/mask geometry, hash, options, naming, metadata, identity, transaction fault tests after their dependencies are portable. `PortablePackageTransactionTests/testInjectedFailureAtEveryTransactionBoundaryRecoversWithoutPartialFiles`, `testStaleCommitCannotPublishOrRecreateJournalAfterRecoveryTakesOver` and `testLiveRemoteAndReusedPIDIdentityClassification` should split portable ownership contract from Mac PID-specific evidence. Generated fixtures should be platform-neutral.
- Mixed suites: `ThumbnailTests`, `PhotosThumbnailLoaderTests`, `RenderPipelineTests`, `WorkingSpaceTests`, `AppViewModelTests`, `ExportWorkflowCoordinatorTests`, `MediaVolumeTests`, `SourceSessionCoordinatorTests` and `Fixtures.swift` use AppKit/native dependencies or indirectly call them. Extract common image/sidecar fixture construction and fake service tests; preserve native UI and existing assertions. `FakeSheets.swift` and `Support/BodyProbe.swift` depend on Mac sheet/view ownership. `PreviewSurfaceCoordinator+Testing.swift` is a Mac testing extension.
- Explicitly Mac-only: AppKit responder and window probes (`KeyboardSurfaceWindowTests`, `CropKeyboardWindowTests`, `KeyRoutingProbeTests`, library click/Grid/Chrome, `EditorCanvasViewportTests`, `MaskingWorkspaceTests` and Mac control suites), Mac-specific file promise/pasteboard and share tests, app launch/quit/relaunch adapters, Mac `NSImage` presentation tests pending shared raster extraction. Keep display-bound and optional capture tests (`LastKnownFrameReleaseBenchmark`, `MetalPresentationBenchmark`, `ConcurrentExportEditingBenchmark`, `LocalAdjustmentLatencyBenchmark`, `SingleViewLatencyBenchmark`, `WarmNavigationProfileBenchmark`) as host/release evidence. Real RAW/corpus and benchmark methods retain opt-in policy, with mobile physical qualification in B5. Do not treat simulator render throughput as a device budget.
- Host structural tests (`PackageSettingsTests`, `ModelDependencyTests`, `XcodeProjectInvariantTests`, script checks) read source tree/config or launch host processes. Remain host checks; update `testLauncherRemainsAThinShim`, `testEveryTargetIsInSwift6LanguageMode`, `testTheModuleUsesNoConcurrencyEscapeHatches`, `testDurableValueFilesDoNotAcquireUIFrameworks`, `testPlatformResponsibilitiesHaveExplicitOwners`, `testSynchronizedKromoraFolderIsTheTargetsOnlySourceOfFiles`, `testBothAppLaunchersRemainThin`, `testXcodeConfigurationExistsAndTargetsMacOS26Arm64` for added native target and file ownership. Preserve existing Mac assertions and add equivalent mobile checks. Mobile-specific integration exercises simulator app launch, scene restoration, native picker/fake permission flow and failure paths.

## Downstream execution brief and open evidence

- KRMA-1293 (P0-03, depends on this audit): use the ledger's P1 seams to define extraction order and exact protocols. Start with package/resource ownership, domain/file access and raster publication, then Mac services/import/export/presentation, then composition. No AppKit/UIKit/SwiftUI/Combine in durable values, no concurrency escape hatches or duplicated pipeline. Port only shared tests whose dependencies close; independently verify each Mac entry point. P1-01 and P1-05 consume its architecture brief.
- KRMA-1294 (P0-04): reuse the successful real Raw settings/Metal compile commands in the simulator harness. Load both shader libraries using the proper destination, enumerate kernel availability, decode RAW and standard fixtures including oriented images, compare colour/extent/metadata and failure output. Define P1-03/09 and P3-01/03 prerequisites. Compile evidence gives no assurance of a given camera, Vision revision, codec, GPU family, orientation or output fidelity.
- KRMA-1295 (P0-05): prototype container-local lock, fencing, process/session identity and transaction recovery with real paths and generated fault injection. `sysctlbyname`, `flock` and `F_FULLFSYNC` declaration availability do not prove durability. Use `PortablePackageTransactionTests` negative paths listed above. Feed P1-02/P2-02/P2-04/P2-13; do not attempt to read arbitrary process state on iOS.
- KRMA-1296 (P0-07): use the existing provider seams `PhotosImportProviding`, `MediaVolumeProviding`, `FileDialogProviding` and scope lifetime; document file-backed original/type/hash requirements from P2-07/08. Confirm denial, deauthorization, cloud retrieval, temporary file cleanup and no hidden edited-asset substitution using fakes/simulator; later B5-04 confirms actual provider/Photos behavior.
- KRMA-1297 (P0-11): use installed simulator runtimes and device compilation floor, add host and simulator test destination matrix, CI resource/launcher verification and explicit test partition from this inventory. P1-07/12 consume this strategy. After P1-06, verify with `xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build` and a selected iOS 26+ arm64 simulator destination (scheme is proposed, hence these are future commands). Current tested commands are the probes above. Keep Mac `swift build`, affected checks and `scripts/app-store-build.sh` packaging check on shared modifications following repository test policy.

Remaining limitations: no integrated iOS library or executable exists on this revision; no runtime on simulator or physical devices, file-provider semantics, actual RAW/ProRAW codec matrix, rendering parity, Metal loading, photo authorization, thermal/memory budgets or lifecycle durability were demonstrated. The corresponding P0 and P2/P3 tickets above own implementation and deterministic/simulator qualification, B5-02/03/04/05 own physical checks. No source, package settings, CI, generated binary, or distribution configuration was changed for this research deliverable.

## SDK probes (reproduction)

The following are diagnostic-only temporary Swift files. For each, use `xcrun --sdk iphoneos swiftc -swift-version 6 -target arm64-apple-ios26.0 -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -typecheck <probe.swift>`. Positive probe also used `-warnings-as-errors` and the corresponding simulator command (`iphonesimulator`, `arm64-apple-ios26.0-simulator`). Negative probe exits 1 by design. These use Apple SDK declarations directly and do not exercise runtime behavior.

Negative probe:

```swift
import Foundation
import SystemConfiguration
import Darwin
import SwiftUI
import StoreKit
import MetalKit

func bookmarks(_ url: URL) throws {
    _ = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    var stale = false
    _ = try URL(resolvingBookmarkData: Data(), options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
}
func storage() {
    _ = FileManager.default.homeDirectoryForCurrentUser
    _ = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)
    _ = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsRemovableKey, .volumeIsEjectableKey], options: [])
    _ = SCDynamicStoreCopyComputerName(nil, nil)
}
func writer() {
    var info = proc_bsdinfo()
    _ = proc_pidinfo(0, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
}
@MainActor func ui() {
    _ = Text("x").onExitCommand {}
    _ = Menu("x") { Text("x") }.menuIndicator(.hidden)
    _ = WindowGroup { Text("x") }.windowStyle(.titleBar).defaultSize(width: 100, height: 100).windowResizability(.contentSize)
    _ = Settings { Text("x") }
    _ = NSApplication.shared
    SKStoreReviewController.requestReview()
}
```

Positive probe:

```swift
import Foundation
import Darwin
import CoreImage
import ImageIO
import Metal
import Photos
import PhotosUI
import Vision
import SwiftUI
import StoreKit
import UIKit

func filesystem(_ url: URL, _ fd: Int32) throws {
    _ = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    var stale = false
    _ = try URL(resolvingBookmarkData: Data(), options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
    _ = url.startAccessingSecurityScopedResource()
    url.stopAccessingSecurityScopedResource()
    _ = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsRemovableKey, .volumeIsEjectableKey], options: [])
    _ = flock(fd, LOCK_EX | LOCK_NB)
    _ = fcntl(fd, F_FULLFSYNC)
    _ = clonefile("a", "b", 0)
    var size = 0
    _ = sysctlbyname("kern.uuid", nil, &size, nil, 0)
}
func processing(_ url: URL, _ image: CIImage, _ device: MTLDevice, _ buffer: UnsafeMutableRawPointer) throws {
    _ = CIRAWFilter(imageURL: url)
    _ = CGImageSourceCreateWithURL(url as CFURL, nil)
    _ = CGImageDestinationCopyTypeIdentifiers()
    let context = CIContext(mtlDevice: device)
    let destination = CIRenderDestination(bitmapData: buffer, width: 1, height: 1, bytesPerRow: 8, format: .RGBA16)
    _ = try context.startTask(toRender: image, to: destination).waitUntilCompleted()
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
    _ = device.makeTexture(descriptor: descriptor)
    _ = VNGenerateForegroundInstanceMaskRequest()
    _ = VNGeneratePersonSegmentationRequest()
    _ = VNGenerateAttentionBasedSaliencyImageRequest()
    _ = VNDetectFaceLandmarksRequest()
}
func photo(_ asset: PHAsset, _ resource: PHAssetResource, _ url: URL, _ item: PhotosPickerItem) async throws {
    _ = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    _ = PHPhotoLibrary.authorizationStatus(for: .addOnly)
    _ = item.itemIdentifier
    try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: nil)
    _ = PHAssetResource.assetResources(for: asset)
}
@MainActor func scene(_ scene: UIWindowScene) {
    AppStore.requestReview(in: scene)
    _ = Menu("x") { Text("x") }.menuIndicator(.hidden)
    _ = WindowGroup { Text("x") }.defaultSize(width: 100, height: 100).windowResizability(.contentSize)
}
```

## Source inventory appendix

The following static scan lists **every explicit AppKit import**, plus files with observed native API references even when AppKit is not imported (including SwiftUI bridging and Foundation/Darwin policy calls). First locations for each distinct spelling are given below; the ownership tables identify the seam/method and the relevant P2/P3 consumer. An import-only row requires checking the existing dependency graph and removing the import only if unused. `AppLaunch` and the look/settings coordinators/views are added explicitly because they reference Mac adapters or shared protocols coupled to native types. `Color(nsColor:)` and `Image(nsImage:)` are included as their own API spellings. Other framework imports alone are not availability judgments.

| File (under `Sources/KromoraKit/`) | AppKit import | Native API / first source line | Extraction ticket(s) |
| --- | --- | --- | --- |
| `Models/ActiveLibrarySelection.swift` | indirect | `.withSecurityScope`:52 | KRMA-1302 |
| `Models/DeviceName.swift` | indirect | `SCDynamicStoreCopyComputerName`:9 | KRMA-1302 |
| `Models/ImageCollection.swift` | yes | `NSImage`:61 | KRMA-1303 |
| `Models/KromoraSettings.swift` | indirect | `.withSecurityScope`:276 | KRMA-1302 |
| `Models/KromoraStorage.swift` | indirect | `.homeDirectoryForCurrentUser`:75 | KRMA-1302 |
| `Models/KromoraWindowAppearanceController.swift` | yes | `NSApp`:54, `NSAppearance`:24, `NSWindow`:44 | KRMA-1308 |
| `Models/LUTLibrary.swift` | indirect | `.withSecurityScope`:271 | KRMA-1302 |
| `Models/MediaVolume.swift` | indirect | `.withSecurityScope`:49, `mountedVolumeURLs`:359 | KRMA-1302 / KRMA-1306 |
| `Models/PhotoAsset.swift` | indirect | `.withSecurityScope`:364 | KRMA-1302 |
| `Models/PhotosThumbnailLoader.swift` | yes | `NSImage`:9 | KRMA-1303 |
| `Models/PortablePackageTransaction.swift` | indirect | `PROC_PIDTBSDINFO`:146, `proc_bsdinfo`:143, `proc_pidinfo`:146 | KRMA-1302 / KRMA-1316 |
| `Models/Thumbnails.swift` | yes | `NSImage`:70 | KRMA-1303 |
| `Presentation/ActiveLibraryChooser.swift` | yes | `NSApp`:28, `NSWorkspace`:25 | KRMA-1306 / KRMA-1309 |
| `Presentation/AppKitFileDialogAdapter.swift` | yes | `NSOpenPanel`:108 | KRMA-1306 |
| `Presentation/AppKitSettingsFolderAdapter.swift` | yes | `NSWorkspace`:17 | KRMA-1306 |
| `Presentation/AppLaunch.swift` | indirect | `AppKitSheetPresenter`:25, `PortablePackageLeaseRecoveryPrompt`:72 | KRMA-1309 |
| `Presentation/ExportSetupAccessory.swift` | yes | `NSButton`:160, `NSFont`:35, `NSImage`:127, `NSImageView`:95, `NSSavePanel`:182, `NSScrollView`:49, `NSTableCellView`:93, `NSTableColumn`:38, `NSTableView`:20, `NSTableViewDataSource`:16, `NSTableViewDelegate`:16, `NSTextField`:19, `NSView`:16 | KRMA-1307 |
| `Presentation/ImageDrop.swift` | yes | `NSFilePromiseReceiver`:14, `NSPasteboard`:30 | KRMA-1306 |
| `Presentation/KromoraAppDelegate.swift` | yes | `NSAlert`:145, `NSApp`:74, `NSApplication`:73, `NSApplicationDelegate`:41, `NSWindow`:54 | KRMA-1308 / KRMA-1309 |
| `Presentation/KromoraScene.swift` | indirect | `.windowStyle`:17 | KRMA-1308 / KRMA-1310 |
| `Presentation/MaskInteractionPresentationBridge.swift` | yes | `NSColor`:24 | KRMA-1308 |
| `Presentation/SheetPresenting.swift` | yes | `NSAlert`:17, `NSApp`:25, `NSApplication`:90, `NSButton`:106, `NSOpenPanel`:11, `NSSavePanel`:9, `NSView`:14, `NSWindow`:25 | KRMA-1306 / KRMA-1307 / KRMA-1309 |
| `Presentation/TerminationGuard.swift` | yes | Import only; inspect dependencies | KRMA-1308 / KRMA-1309 |
| `ViewModels/AppViewModel+Masking.swift` | yes | `NSEvent`:151 | KRMA-1308 / KRMA-1309 |
| `ViewModels/AppViewModel.swift` | yes | `NSApplication`:4934, `NSImage`:845, `NSWorkspace`:1014 | KRMA-1309 / KRMA-1303 |
| `ViewModels/AppViewModelContextMenu.swift` | yes | `NSFilePromiseProvider`:111 | KRMA-1307 / KRMA-1308 |
| `ViewModels/ApplicationShellCoordinator.swift` | yes | `NSApplication`:59, `NSWorkspace`:49 | KRMA-1309 |
| `ViewModels/CanvasWorkflowCoordinator.swift` | yes | Import only; inspect dependencies | KRMA-1308 / KRMA-1309 |
| `ViewModels/DeriveCoordinator.swift` | indirect | `AppKitSheetPresenter`:69 | KRMA-1309 / KRMA-1307 |
| `ViewModels/EditedThumbnailCoordinator.swift` | yes | `NSImage`:29 | KRMA-1303 |
| `ViewModels/ExportCoordinator.swift` | yes | `.withSecurityScope`:997, `NSButton`:1112, `NSPopUpButton`:1118, `NSSlider`:1110, `NSStackView`:1283, `NSTextField`:1111, `NSTextFieldDelegate`:1128, `NSView`:1108 | KRMA-1307 |
| `ViewModels/ExportWorkflowCoordinator.swift` | yes | `NSApp`:645, `NSApplication`:781, `NSFilePromiseProvider`:290, `NSImage`:590, `NSPasteboard`:75, `NSPasteboardItem`:809, `NSSharingService`:587, `NSSharingServiceDelegate`:835, `NSSharingServicePicker`:70, `NSSharingServicePickerDelegate`:835, `NSView`:57, `NSWorkspace`:106 | KRMA-1307 |
| `ViewModels/IdleFrameWarmerCoordinator.swift` | yes | Import only; inspect dependencies | KRMA-1309 / KRMA-1321 |
| `ViewModels/LibraryHandoffState.swift` | yes | `NSImage`:14 | KRMA-1303 |
| `ViewModels/LibraryMediaWorkflowCoordinator.swift` | yes | Import only; inspect dependencies | KRMA-1306 |
| `ViewModels/LibraryPhotoPromise.swift` | yes | `NSFilePromiseProvider`:48, `NSFilePromiseProviderDelegate`:31 | KRMA-1307 |
| `ViewModels/LookLibrarySheets.swift` | indirect | `SheetPresenting` protocol / sheet routing | KRMA-1309 / KRMA-1307 |
| `ViewModels/LookSaveCoordinator.swift` | indirect | `AppKitSheetPresenter`:37 | KRMA-1309 / KRMA-1307 |
| `ViewModels/MaskingWorkflowCoordinator.swift` | yes | `NSEvent`:1048 | KRMA-1308 |
| `ViewModels/PackageSourceImportCoordinator.swift` | yes | `NSFilePromiseReceiver`:44 | KRMA-1306 |
| `ViewModels/PreviewAdmissionCoordinator.swift` | yes | Import only; inspect dependencies | KRMA-1303 / KRMA-1309 / KRMA-1321 |
| `ViewModels/RetouchWorkflowCoordinator.swift` | yes | `NSEvent`:102 | KRMA-1308 |
| `ViewModels/ReviewPromptCoordinator.swift` | yes | `NSApp`:16 | KRMA-1309 |
| `ViewModels/SourceSessionCoordinator.swift` | yes | `NSImage`:46 | KRMA-1303 |
| `Views/AppearanceModePicker.swift` | yes | `NSAppearance`:68, `NSColor`:92, `nsColor:`:93 | KRMA-1308 |
| `Views/ContentView.swift` | yes | `NSWindow`:87, `nsImage:`:798 | KRMA-1308 |
| `Views/CropInspectorView.swift` | yes | `.onExitCommand`:63 | KRMA-1308 |
| `Views/FilmstripView.swift` | yes | `NSEvent`:22, `nsImage:`:125 | KRMA-1308 |
| `Views/ImageDropDelegate.swift` | yes | `NSPasteboard`:12 | KRMA-1306 / KRMA-1308 |
| `Views/KeyboardSurface.swift` | indirect | `.onCommand`:52, `.onExitCommand`:51, `NSApplication`:83, `NSComboBox`:107, `NSEvent`:184, `NSResponder`:52, `NSSlider`:107, `NSStepper`:107, `NSText`:58, `NSTextField`:101, `NSView`:131, `NSViewRepresentable`:127, `NSWindow`:74 | KRMA-1308 |
| `Views/KromoraAboutView.swift` | yes | `NSApplication`:81, `nsImage:`:81 | KRMA-1308 |
| `Views/KromoraSettingsView.swift` | indirect | `AppKitFileDialog`:19, `AppKitWorkspaceRevealer`:20 | KRMA-1308 / KRMA-1306 |
| `Views/KromoraTheme.swift` | yes | `NSAppearance`:49, `NSColor`:47, `nsColor:`:30 | KRMA-1308 |
| `Views/LibraryCellClickSurface.swift` | yes | `NSDraggingContext`:124, `NSDraggingItem`:91, `NSDraggingSession`:124, `NSDraggingSource`:121, `NSEvent`:14, `NSFilePromiseProvider`:7, `NSImage`:8, `NSView`:41, `NSViewRepresentable`:13, `NSWorkspace`:90 | KRMA-1308 |
| `Views/LibraryContextMenuItems.swift` | yes | `NSApp`:96, `NSEvent`:100, `NSView`:92, `NSViewRepresentable`:79 | KRMA-1308 |
| `Views/LibraryFacetSidebar.swift` | indirect | `NSSlider`:272, `NSSliderCell`:272, `nsColor:`:279 | KRMA-1308 |
| `Views/LibraryGridView.swift` | yes | `NSEvent`:193, `nsImage:`:460 | KRMA-1308 |
| `Views/LightInspectorView.swift` | yes | `NSWindow`:186 | KRMA-1308 |
| `Views/LookInspectorView.swift` | indirect | `.onExitCommand`:250, `nsColor:`:326 | KRMA-1308 |
| `Views/MaskDiscoveryOverlay.swift` | indirect | `NSApplication`:162, `NSView`:290, `NSViewRepresentable`:85, `NSWindow`:164 | KRMA-1308 / KRMA-1318 |
| `Views/MaskPointerSurface.swift` | yes | `NSCursor`:47, `NSEvent`:110, `NSView`:65, `NSViewRepresentable`:43 | KRMA-1308 |
| `Views/MaskingWorkspace.swift` | yes | `NSColor`:890, `NSEvent`:1714 | KRMA-1308 |
| `Views/MenuCommands.swift` | indirect | `NSApp`:106, `NSTextView`:35, `NSWindow`:34 | KRMA-1308 |
| `Views/NeutralOriginSlider.swift` | yes | `NSApp`:633, `NSBezierPath`:617, `NSColor`:404, `NSGraphicsContext`:667, `NSSlider`:137, `NSSliderCell`:495, `NSView`:529, `NSViewRepresentable`:88 | KRMA-1308 |
| `Views/OnboardingViews.swift` | indirect | `NSApplication`:48, `nsImage:`:48 | KRMA-1308 / KRMA-1310 |
| `Views/PhotosImportReviewView.swift` | indirect | `NSEvent`:90, `nsImage:`:162 | KRMA-1303 / KRMA-1308 |
| `Views/PreviewSurface.swift` | indirect | `NSAppearance`:2038, `NSApplication`:1685, `NSEvent`:2559, `NSView`:2561, `NSViewRepresentable`:1419, `NSWindow`:1683 | KRMA-1308 / KRMA-1318 |
| `Views/PreviewView.swift` | indirect | `NSScreen`:34, `nsColor:`:504 | KRMA-1308 / KRMA-1318 |
| `Views/RecipeExtractorSheet.swift` | indirect | `AppKitFileDialog`:18 | KRMA-1308 / KRMA-1306 |
| `Views/RemovableMediaSelectorView.swift` | yes | `NSEvent`:166, `NSImage`:231, `nsImage:`:236 | KRMA-1306 / KRMA-1308 |
| `Views/RetouchCanvasOverlay.swift` | yes | `NSEvent`:144 | KRMA-1308 |
| `Views/ShareAnchorView.swift` | yes | `NSView`:14, `NSViewRepresentable`:11 | KRMA-1307 / KRMA-1308 |
| `Views/SliderValueField.swift` | yes | `.onExitCommand`:79, `NSApp`:94, `NSText`:94 | KRMA-1308 |
| `Views/SourceBrowserView.swift` | yes | `NSEvent`:110, `nsImage:`:217 | KRMA-1308 |
| `Views/StatusBar.swift` | indirect | `nsColor:`:158 | KRMA-1308 |

Source import inventory (file import counts, inclusive of shared frameworks): `Foundation` 213, `SwiftUI` 65, `CoreGraphics` 64, `AppKit` 50, `CoreImage` 32, `UniformTypeIdentifiers` 20, `Observation` 18, `CryptoKit` 16, `ImageIO` 16, `Synchronization` 8, `Darwin` 6, `os` 5, `os.lock` 5, `simd` 4, `Photos` 4, `Metal` 3, `Dispatch` 2, `os.log` 2, `Vision` 2, `CoreImage.CIFilterBuiltins` 2, `PhotosUI` 2, `MetalKit` 2, `ObjectiveC` 1, `SystemConfiguration` 1, `QuartzCore` 1, `Accelerate` 1, `CoreVideo` 1, `StoreKit` 1, `MapKit` 1, `Combine` 1, `Charts` 1. The only explicit SystemConfiguration import is `DeviceName`. Darwin is used for real filesystem/lock and resource operations, so audit the actual calls instead of excluding that framework. `PhotosUI`, `CoreImage`, `MetalKit`, `Vision`, `CoreVideo`, `StoreKit`, `QuartzCore`, `ObjectiveC`, `MapKit`, `Charts`, `Observation`, `UniformTypeIdentifiers` and the other Apple frameworks also need normal full-target compilation at P1-08.

## Test inventory appendix

**54 explicit AppKit imports** under `Tests/KromoraKitTests/` (P1-07 reviews every file):

- `AppLaunchTests.swift`, `AppViewModelTests.swift`, `ApplicationShellCoordinatorTests.swift`, `CanvasROIEdgeCoverageTests.swift`, `CollectionProjectionPerformanceTests.swift`
- `ColorInspectorTests.swift`, `ConcurrentExportEditingBenchmark.swift`, `CropKeyboardWindowTests.swift`, `EditedThumbnailCoordinatorTests.swift`, `EditorCanvasViewportTests.swift`
- `EmbeddedFirstFrameTests.swift`, `ExportWorkflowCoordinatorTests.swift`, `FakeSheets.swift`, `FilmLookContactSheetTests.swift`, `FilmstripThumbnailTests.swift`
- `FocusedSceneValueTests.swift`, `ImageDropTests.swift`, `InfoInspectorPresentationTests.swift`, `InspectorScrollCrashPathTests.swift`, `KeyRoutingProbeTests.swift`
- `KeyboardInventoryMatrixTests.swift`, `KeyboardSurfaceWindowTests.swift`, `KromoraThemeTests.swift`, `KromoraWindowAppearanceControllerTests.swift`, `LastKnownFrameReleaseBenchmark.swift`
- `LibraryBrowsingCoordinatorTests.swift`, `LibraryCellClickTests.swift`, `LibraryChromeLayoutTests.swift`, `LibraryGridTests.swift`, `LibraryPhotoPromiseTests.swift`
- `LightInspectorTests.swift`, `LocalAdjustmentLatencyBenchmark.swift`, `LookInspectorViewTests.swift`, `MaskingWorkspaceTests.swift`, `MetalPresentationBenchmark.swift`
- `NeutralOriginSliderTests.swift`, `ObservationBodyBaselineTests.swift`, `ObservationInvalidationTests.swift`, `OriginalPresentationLifecycleTests.swift`, `PhotosThumbnailLoaderTests.swift`
- `PresentationBudgetTests.swift`, `PreviewCutoverTests.swift`, `PreviewSurfaceCoordinator+Testing.swift`, `PreviewSurfaceTests.swift`, `RelaunchParityTests.swift`
- `RenderPipelineTests.swift`, `RetouchWorkflowCoordinatorTests.swift`, `ShareCopyMemoryTests.swift`, `SingleViewLatencyBenchmark.swift`, `SourceSessionCoordinatorTests.swift`
- `Support/BodyProbe.swift`, `ThumbnailSwitchLifecycleTests.swift`, `ThumbnailTests.swift`, `WarmNavigationProfileBenchmark.swift`

**24 further static matches** for native API, policy or host process usage without an explicit AppKit import. Structural tests contain API names in source assertions, so a lexical hit alone does not imply that the suite requires AppKit. Check actual fake service, fixture and application type dependencies as well:

- `ActiveLibrarySelectionTests.swift`, `CropInspectorTests.swift`, `ExportOptionsTests.swift`, `Fixtures.swift`, `ImageLoadingTests.swift`
- `KeyboardCommandRouterTests.swift`, `KeyboardShortcutCatalogTests.swift`, `KromoraAboutTests.swift`, `KromoraSettingsTests.swift`, `LibraryContextMenuTests.swift`
- `LibraryFolderBaselinePerformanceTests.swift`, `LibraryHandoffStateTests.swift`, `LibraryIDLookupPerformanceTests.swift`, `LibraryScaleRegressionPerformanceTests.swift`, `MediaVolumeTests.swift`
- `MenuCommandTests.swift`, `ObservationAuxiliaryStateTests.swift`, `OnboardingTests.swift`, `PackageSettingsTests.swift`, `PackageSourceImportCoordinatorTests.swift`
- `PortablePackageImportMemoryTests.swift`, `RegionMaskTests.swift`, `ResettableInspectorTests.swift`, `XcodeProjectInvariantTests.swift`

Test import inventory: `KromoraKit` 349, `XCTest` 341, `Foundation` 117, `CoreGraphics` 104, `CoreImage` 93, `AppKit` 54, `ImageIO` 34, `SwiftUI` 33, `UniformTypeIdentifiers` 21, `Metal` 19, `os.lock` 15, `Darwin` 12, `Synchronization` 11, `os` 9, `simd` 8, `QuartzCore` 7, `CryptoKit` 6, `Combine` 4, `MetalKit` 4, `Observation` 3, `CoreMedia` 2, `Dispatch` 1, `CoreImage.CIFilterBuiltins` 1, `Photos` 1, `Vision` 1, `SwiftData` 1. The remaining files are common-test candidates; compile their dependency closure to confirm.
