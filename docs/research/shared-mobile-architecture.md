# Shared architecture and migration design (P0-03, KRMA-1293)

## Scope and decision

Design against revision `e97b86fb5580fbf51e139d1f384934e8c2cc4060`, using the approved
[universal app roadmap](../../.context/plans/2026-12-17-ios-ipados-universal-app-plan.md)
(sections 1–11), the [P0-02 API and build audit](ios-api-build-audit.md), and the
[current application ownership guide](../architecture/application.md). This is the P1 execution
brief. Current product contracts continue to describe the shipping Mac application.

Keep one SwiftPM implementation target, `KromoraKit`, at Swift 6 language mode. Adopt iOS/iPadOS
26 alongside macOS 26, arm64, Xcode 27+, Apple frameworks only. Use a second native Xcode application
target in the existing project for iPhone and iPad. Retain the current Mac SwiftPM development
executable and Xcode production launcher. The architecture deliberately uses existing internal
types and protocols, so extraction does not require a public API expansion or a second package.
SwiftPM target decomposition can be evaluated later if a concrete dependency or build issue
requires it.

Initial mobile scope is one writable workspace per process, with a device-local authoritative
package, offline original-fidelity import/edit/export, and explicit verified library transfer.
Multiple editable scenes and CloudKit synchronization have their own follow-on milestones.
The storage registry, lease algorithm, format compatibility, resource budgets and native feature
implementations are owned by the downstream P0/P2/P3 issues. P1 establishes their boundaries.

## Evidence at this revision

Host macOS 27.2.1 (26B131), arm64, Xcode 27.2 (27B52), Swift 6.4.2
(`swift-driver 1.168.6`); Mac, iOS device and simulator SDKs 27.2. Commands
`git rev-parse HEAD`, `sw_vers`, `uname -m`, `xcodebuild -version`, `swift --version`,
`xcodebuild -showsdks`, `swift package dump-package`, and source/issue searches with
`rg` and `awk` succeeded. The roadmap was absent in the isolated checkout and read from the
main checkout. The manifest declares macOS 26, a single library target, the
Mac executable and one XCTest target, all explicit Swift 6. The source inspections below identify
actual entry points and dependencies at that revision; refresh them on each extraction base.

P0-02 independently compiled real storage/RAW-setting and frame/metadata units, plus the Metal
libraries, for both iOS SDKs. It documented missing bookmark options, process inspection and
AppKit APIs. Those findings and its ownership inventory are prerequisites for this brief.

**Additional compile check.** Emitted arm64 Mach-O objects on all three destinations (exit 0,
no warnings) from the unchanged real files named below together with a temporary prototype
of a MainActor presentation dependency and a Sendable CGImage publication. The prototype tests
language/SDK feasibility of the seam, including construction of the native image at the adapter
boundary. It is not a new product model or proposed second publication owner.

Reproduction from the project root, writing temporary outputs outside the checkout:

```sh
probe_dir=$(mktemp -d)
cat > "$probe_dir/PublicationProbe.swift" <<'SWIFT'
import Foundation
import CoreGraphics
import Observation

struct RasterPublication: Sendable {
    let image: CGImage
    let assetID: UUID
    let revision: UInt64
}

@MainActor protocol ConfirmationPresenting {
    func confirm(message: String) async -> Bool
}

@MainActor @Observable final class PublicationOwner {
    private(set) var frame: RasterPublication?
    @ObservationIgnored private let confirmation: any ConfirmationPresenting

    init(confirmation: any ConfirmationPresenting) {
        self.confirmation = confirmation
    }

    func accept(_ incoming: RasterPublication, for assetID: UUID, revision: UInt64) {
        guard incoming.assetID == assetID, incoming.revision == revision else { return }
        frame = incoming
    }
}

#if os(macOS)
import AppKit
@MainActor func nativeImage(_ publication: RasterPublication) -> NSImage {
    NSImage(cgImage: publication.image, size: .zero)
}
#elseif os(iOS)
import UIKit
@MainActor func nativeImage(_ publication: RasterPublication) -> UIImage {
    UIImage(cgImage: publication.image)
}
#endif
SWIFT
for platform in macosx iphoneos iphonesimulator; do
  case "$platform" in
    macosx) target=arm64-apple-macos26.0 ;;
    iphoneos) target=arm64-apple-ios26.0 ;;
    iphonesimulator) target=arm64-apple-ios26.0-simulator ;;
  esac
  sdk=$(xcrun --sdk "$platform" --show-sdk-path)
  xcrun --sdk "$platform" swiftc -swift-version 6 -warnings-as-errors \
    -target "$target" -sdk "$sdk" -whole-module-optimization -emit-object \
    -module-name KromoraDesignProbe -o "$probe_dir/$platform.o" \
    "$probe_dir/PublicationProbe.swift" \
    Sources/KromoraKit/Models/{PackageJSONCoder,PackagePath,SecurityScopedResourceAccess,WorkingSpace,RenderScale,RAWCapabilities,NumericClamping,RAWDevelopSettings,HexEncoding}.swift \
    || exit 1
  file "$probe_dir/$platform.o"
done
```

**Minimal package build check.** In a temporary package-only directory, copied those same nine
real model files into `Sources/KromoraKit/`, plus a `Resources/probe.txt` containing
`probe`, a common resource-accessor type and a guarded Mac adapter and launcher. Manifest shape:

```swift
// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "BuildProbe",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "KromoraKit", targets: ["KromoraKit"]),
        .executable(name: "Kromora", targets: ["Kromora"]),
    ],
    targets: [
        .target(name: "KromoraKit", resources: [.copy("Resources")],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "Kromora", dependencies: ["KromoraKit"],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
    ]
)
```

Added `Sources/KromoraKit/Resources.swift` with
`import Foundation` and `enum Resources { static let bundle = Bundle.module }`;
`Sources/KromoraKit/MacAdapter.swift` contained `import AppKit` and
`@MainActor func macApplication() -> NSApplication { NSApplication.shared }`,
both inside `#if os(macOS)`. The fixture's `Sources/Kromora/KromoraApp.swift`
contained `import AppKit`, `import KromoraKit`, and
`@main struct App { static func main() {} }`, also inside `#if os(macOS)`.

Commands executed in that isolated package (scratch/derived-data directories below are temporary):

```sh
swift build --scratch-path build-macosx --triple arm64-apple-macos26.0 \
  --sdk "$(xcrun --sdk macosx --show-sdk-path)" -Xswiftc -warnings-as-errors
swift build --scratch-path build-iphoneos --target KromoraKit \
  --triple arm64-apple-ios26.0 --sdk "$(xcrun --sdk iphoneos --show-sdk-path)" \
  -Xswiftc -warnings-as-errors
swift build --scratch-path build-iphonesimulator --target KromoraKit \
  --triple arm64-apple-ios26.0-simulator --sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
  -Xswiftc -warnings-as-errors
xcodebuild -list
xcodebuild -scheme KromoraKit -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath xcbuild-simulator ARCHS=arm64 CODE_SIGNING_ALLOWED=NO \
  SWIFT_TREAT_WARNINGS_AS_ERRORS=YES build
xcodebuild -scheme KromoraKit -destination 'generic/platform=iOS' \
  -derivedDataPath xcbuild-device ARCHS=arm64 CODE_SIGNING_ALLOWED=NO \
  SWIFT_TREAT_WARNINGS_AS_ERRORS=YES build
```

Observed SwiftPM Mac build exit 0 (8.50 s) and device library target exit 0 (3.91 s).
Standalone SwiftPM simulator library build exited 1 at resource-bundle signing
(`bundle format unrecognized, invalid, or unsuitable`) with the default Swift Build engine.
`xcodebuild -list` exposed the independent library scheme `KromoraKit`.
Both signing-disabled Xcode library builds exited 0, with `BUILD SUCCEEDED`. This supports
an unsigned Xcode scheme as the portable library build gate, including the SwiftPM resource
accessor and platform-guarded native source. The fixture contains neither complete app UI
nor the full real library; packaging/Metal/resource runtime and test-plan behavior still require
P1-06/P1-07/P1-12.

This confirms selected independent units and an isolation pattern. The actual dependency closures,
resource loading, display, filesystem durability, import/export, integrated iOS target and test
destinations still require implementation and verification. No simulator, signing, physical
device or display-bound benchmark was required for this design. No product source was changed.

## Dependency model and source ownership

```text
       Mac launcher (SwiftPM / Xcode)    iPhone/iPad launcher (Xcode)
                   |                                 |
        Mac shell + native adapters        Mobile shell + native adapters
                   |                                 |
                   +------ shared AppLaunch ---------+
                              |
                         AppViewModel
                              |
                  application coordinators
                     /                  \
       package/session/persistence      render/decode/analysis
                     \                  /
                       shared domain values
```

The arrows represent allowed knowledge/dependencies. Native services are supplied at composition
through shared contracts. Processing and persistence exchange typed values (e.g. source and document
snapshot), and application coordinates both. Presentation can consume value and observable
application interfaces. Platform files can implement shared contracts; shared files cannot refer to
their concrete implementations. Keep the same module and use named file groups.

| Area | Allowed dependencies after extraction |
| --- | --- |
| Domain | Foundation, CoreGraphics value geometry, other pure value frameworks; no AppKit, UIKit, SwiftUI, Combine, native resource ownership, platform path defaults or service construction. Persisted fields retain their existing encoding. |
| Persistence | Domain, Foundation, CryptoKit, filesystem/Darwin operations proven available, and explicit storage/access/owner policy inputs. No native dialog, window, picker or observable presentation dependency. |
| Processing | Domain/source values, Core Image, Core Graphics, ImageIO, Metal, Vision, Accelerate, other required shared Apple processing frameworks. Resource selection and capability discovery may use dedicated adapters. No application/UI coordinator dependency. |
| Application | Domain, persistence, processing, shared scheduling, Foundation and Observation; use narrow platform contracts, never native object storage or construction. UI-facing state is MainActor. |
| Shared presentation | SwiftUI controls whose requirements hold on both SDKs, value geometry, normalized input and application state. No native event, host window, picker, pasteboard or SDK-specific image type in common signatures. |
| Platform | Each platform can depend on all lower areas and its own frameworks. No Mac-to-mobile or mobile-to-Mac dependencies. Host display, system UI, device permissions and lifecycle messages originate here. |

Proposed incremental grouping (within `Sources/KromoraKit/`):

```text
Models/                 Existing shared value, storage and processing implementations
ViewModels/             Shared AppViewModel, application coordinators
Support/                Shared resource access and policy contracts
Presentation/           Shared presentation values, service contracts, launch sequencing
Views/                  Shared value-driven views and interaction geometry
Platform/
  macOS/                AppKit services, native shell/views/events/display host
  iOS/                  UIKit/SwiftUI services, mobile shell/events/display host
Resources/              One source/resource tree and platform-qualified compiled shaders
Sources/Kromora/        Outside KromoraKit: Mac development shim
Kromora/                Mac app packaging inputs only
KromoraMobile/          iOS app packaging inputs only
```

In the tree above the last three are root-relative. Preserve historical paths for shared files
where possible. The platform folders are for genuinely exclusive implementations, moved **with**
an ownership change, without a wholesale file shuffle. SwiftPM discovers all target sources.
Wrap native-exclusive files from their first import through their last declaration in
`#if os(macOS)` or `#if os(iOS)`; folder names alone do not exclude compilation. For mixed
files extract common types before wrapping the native part. Keep platform branching at file,
resource lookup and native factory boundaries. The package manifest runs on the build host, so
host OS tests in `Package.swift` cannot distinguish iOS device and simulator targets.

### One composition, one workspace, one durable mutation route

- **Native composition:** the Mac delegate (currently `Presentation/KromoraAppDelegate.swift`)
  creates its platform dependencies and shared `AppLaunch`. The mobile package entry view will
  create the mobile dependencies and the same `AppLaunch` once per process. Only the entry
  views/delegates needed by thin launchers are public. Use explicit platform factory methods
  on the native side, passing services into the internal common initializer. Remove concrete
  AppKit default arguments from shared constructors. Keep existing Mac initializer conveniences
  for unchanged callers in Mac-exclusive extensions where needed.
- **Shared composition:** `AppLaunch.open()` remains idempotent and deferred until the first view
  calls it. It resolves the active package and access lifetime, invokes its existing
  `makeViewModel` seam once, retains the scope through use and starts
  `AppViewModel.beginOpeningLibrary`. `LibraryOpenCoordinator` / `PackageOpening` own async
  off-main open and recovery, bind at MainActor, and reject late/cancelled opens by releasing the
  unbound lease. Before ready the shell cannot admit library mutations. Reuse the current
  Mac override guard and native chooser/relaunch behavior in the Mac factory.
- **Shared application:** `AppViewModel.init` and `wireCoordinators()` still compose a single
  coordinator graph, including one package I/O `ImageWorkScheduler`, one
  `PortableLibrarySession` for the active package and lease, `EditDocumentStore`,
  `EditPersistenceCoordinator`, `EditorDocumentCoordinator`, `PreviewCoordinator`,
  analysis and export. Existing separately budgeted Look/thumbnail and background render lanes
  remain valid; all use the one processing implementation. Mobile layout changes and view
  recreation must preserve this graph. Scene-local focus, navigation chrome and gesture
  state may vary, but an additional scene cannot open a second writer graph.
- **Editing and persistence:** both native UIs call the existing facade commands and
  `updateDocument` overloads (ordinary edits) or `applyHistoryDocument` (restoration).
  `EditorDocumentCoordinator` owns per-photo resident sessions and undo/redo, while the root
  publishes the active document and advises preview admission. `EditPersistenceCoordinator.enqueue`
  coalesces snapshots keyed by asset/reference. `EditHistoryCoordinator` owns accepted durable
  history/snapshot/copy operations and drains them on shutdown. Package membership and edit
  sidecars are canonical; `PortableLibrarySession`, `EditDocumentStore` and package
  transactions use that same session's writer lease/fences. Do not create a mobile persistence
  store, independent undo group, or secondary edit document. Selection/index/thumbnail state
  may be discarded and rebuilt independently of canonical data.
- **Transition sequencing:** preserve `load` → `requestPersistenceFlush` → `beginLoad` →
  `SourceSessionCoordinator.begin`; a source switch bumps the request/source generation,
  gates stored-edit adoption behind the previous flush, permits independent preparation,
  then reconciles `adoptStoredDocumentValues` / `adoptStoredEdits`. A failed write remains
  attached to the outgoing dirty session; retry uses its original reference. On shutdown close
  admission, cancel open/source/preview work, drain accepted history and writes, cancel/await
  registered export jobs, await scheduler barrier, release lease and only then discard explicit
  abandoned snapshots. Mac quit/relaunch uses `LibraryReleaseFlow.flushAndRelease` and its
  retry/cancel/discard choices. Mobile life cycle calls the same flush/admission seams and can
  stop speculative work; suspension is not a Mac quit and cannot imply that a flush succeeded.
  P2-13 specifies checkpoints, protected-data handling and resume; P2-02 specifies writer
  reclamation/fencing. P1 preserves current behavior and the seams for those additions.
- **Identity:** source asset, edit revision, source generation, document revision, display
  revision and comparison revision remain distinct. The P2-01 instance registry will carry
  a local instance identifier separately from the package logical ID and namespace projections
  accordingly. Do not alter existing package encodings or infer identity from device paths.

## Shared service and rendering seams

The table defines contract shapes to implement through current protocols or narrow extensions.
New names below describe roles, with names and exact parameter lists to be settled in the owning
P1 patch. All UI interactions, cancellations and native object conversion are MainActor; worker
access and immutable requests/results crossing executors conform to Sendable. No native types
are smuggled through Any, type erasure, unchecked Sendable or unstructured callbacks.

| Contract and entry point | Shared interface and ownership | Native implementation / owner |
| --- | --- | --- |
| Storage/access policy (`KromoraStorage`, `ActiveLibrarySelection.resolve`, `KromoraSettings.setDefaultFolder`, `PhotoAssetSource.bookmarkData`, `LUTLibrary`, `MediaVolume.resolvedAccessURL`) | Supply durable root, cache/projection roots, export/Look defaults and an access policy accepting URLs and opaque bookmark data, returning scoped URL, stale/revoked status or typed failure. Balance `SecurityScopedResourceAccess` lifetime through the operation/session. Keep bookmark encoding opaque; resolved grant never establishes portable asset identity. | Mac keeps security scope bookmark options, Pictures defaults and legacy migration. iOS uses container roots and valid provider grants; no iOS security-scope bookmark option. P1-02, with real mobile registry/access in P2-01/P2-07. |
| Writer identity / liveness (`DeviceName.current`, `PortablePackageLeaseInfo.localWriterState`, `currentHostID`, `processStartTime`, `currentProcessIdentity`) | Explicit host/process identity observation and live/dead/indeterminate result passed to lease code. Any unproven state fails closed. Leave acquire, fences, renew, journal/rollback and release in common transaction code. | Mac process inspection/host naming stays in adapter. iOS uses P0-05/P2-02 chosen local installation/session identity and writer lock; expiry alone cannot steal a suspended live writer. P1-02 supplies seam. |
| Source selection and import (`FileDialogProviding`, `MediaVolumeProviding`, `SourceImportPlan`, `PackageSourceImportDestination`) | Reuse existing URL/value methods for selection; move protocol definitions out of native files. Keep import plan, original validation, deduplication, selection fence, progress/partial results and cancellation in shared coordinator. A file-promise adapter receives/stages files and calls shared URL/file-backed import; owns temp scope until staging is complete. | AppKit panels, mount observers and file promises in Mac adapter. iOS Photos/Files pickers and coordinated provider access arrive P2-07/08/18. P1-04 supplies fake-service-compilable boundary. |
| Confirmation (`SheetPresenting.confirm`, `PortablePackageLeaseRecoveryConfirming`, `QuitConfirmationPresenting`) | MainActor typed confirmation request with message, detail, severity and choices/result; cancel distinct from success, no `NSAlert.Style`. Preserve current lease decision, explicit denial and asynchronous sheet flow. Keep native save/accessory overloads on the Mac side. | Mac alerts/panels, eventual mobile alert/sheet. P1-04 owns general/file confirmation; P1-10 owns export-specific panel/accessory. |
| Export setup and delivery (`ExportWorkflowDestination`, `ExportSingleRequest`, `ExportBatchRequest`, `ExportOptions`, `PhotosDelivery`) | Shared immutable export snapshots (source/reference, document, Look, options/layout and destination policy), planned names, cancellable job and per-item results. UI returns options, choice, destination or cancel; deliver a completed staged file with explicit success/failure and cleanup ownership. No configure-native-panel closure or host view in common service signature. | Mac save/folder panels, Share anchoring, clipboard, external editor and file promises remain native. Mobile activity/Files/Photos add-only delivery P3-15/16. P1-10 extracts. |
| App lifecycle (`ApplicationShellCoordinator.start/shutdown`, `AppLaunch`, `LibraryReleaseFlow`, `ReviewPromptPresenting`) | Supply value events (e.g. media changes, activation/wake, memory pressure, background/resume) or callbacks with explicit unsubscribe/cancellation. Common shell retains maintenance admission, renew/refresh sequencing and drain order. Confirmation and review requests are MainActor. | Mac NSWorkspace/NSApplication/StoreKit, quit/relaunch; mobile scene events and eventual lifecycle checkpoints. P1-05 consumes P1-11 event surfaces. |
| Thumbnail publication (`ImageCollection.OriginalThumbnailProvider`, `PhotosThumbnailProviding`, `EditedThumbnailCoordinator`) | Common raster based on immutable CGImage plus existing asset/revision/source identity, pixel dimensions/orientation state and colour-space tag. Use existing identity and frame types where possible. Keep current CGImage cache, alpha, colour and orientation transformations, cost and memory-pressure accounting; apply publication only to the expected asset, request generation and revision. | Native image or SwiftUI image construction at display boundary; PhotoKit callback adapts native thumbnail to CGImage within platform adapter, preserves orientation and completion/cancel-once semantics. P1-03. |
| Preview presentation (`PreviewPublicationDestination`, `PreviewSurface`, `PreviewSurfaceView.Coordinator`) | Accept completed render/texture and display configuration values; surface responds through typed display request and drawable/presentation acknowledgment. Common viewport geometry, comparison/refinement, shader/pipeline draw and stale-frame checks. UI supplies size/scale, color format, visibility and normalized gestures; it does not create filters or recompute edit values. | AppKit MTKView host and display observer / UIKit MTKView host. P1-11 isolates host and common interaction values; P3-03 fully implements native mobile presentation. |

### Processing and frame publication

```text
AppViewModel / export snapshot
  -> RenderRequest (source, document, LUT, quality, output, identity)
  -> RenderEngining / RenderEngine [actor, CI graph + resource owner]
  -> completed frame or encoded output
     preview -> PreviewCoordinator.Publication -> PreviewPublicationCoordinator.publish
             -> PreviewPresentationCoordinator.admitsPublication/confirmRenderedFrame
             -> PreviewSurface -> common Metal drawing -> platform drawable host
     thumbnail -> EditedThumbnailCoordinator / OriginalThumbnailLoader -> collection
     export -> ExportCoordinator -> staged file -> native delivery
```

`RenderEngine.makeCIImage` returns a completed GPU-backed `sending CIImage?` for preview;
`render`, `renderThumbnail` and `encode` carry the existing output/result contracts.
`CompletedFrameTexture` retains GPU resource lifetime. Preserve render keys and the distinct
source/document/display identities, stored-frame provisional vs confirmed state, and actual
drawable presentation acknowledgments. A cached first frame is not proof that a current
revision is rendered. Keep previous-frame/generation invalidation, source geometry reconciliation
and histogram fences. `PreviewSurface.attachDisplayView/requestDisplay` currently takes an MTKView;
split the display request callback and shared state from the native lifecycle at that seam.
`PreviewSurfaceView.Coordinator.draw(in:)` owns draw submission and completion; extract the
drawing core together with pipeline state from its NSWindow/NSApplication display observers and
`PreviewMTKView` event subclass. Retain `drawableReportedPresentation` and
`drawableDidPresent` semantics, including late completion rejection. P1-11 isolates shared preview state from the Mac view. P3-03 implements the mobile drawable.

Continue to use `RenderEngineResources`, `RenderPipeline`, `ImageDecoder`, `WorkingSpace`,
`RAWDevelopSettings`, `ExportRasterizer`, Vision providers and existing kernel sources.
Keep CIContext/CIFilter/CIRAWFilter and cache ownership inside RenderEngine, using Sendable
value snapshots; no UI-built Core Image graph, duplicated adjustment ranges or platform-specific
render ordering. Device codec/capability unavailability is a typed failure preserving source
and edit values. P3-01 validates real capability/output behavior, P3-02 measures admission and
memory budgets, P3-03 validates display, B5-02 verifies hardware fidelity. Compilation alone
cannot qualify any of those.

## Build, resource and test design

### Minimal dual-platform build

P1-01 adds `.iOS(.v26)` to `Package.swift`, retaining macOS 26, Swift tools 6.2 or newer
and explicit Swift 6 language mode on every target. Keep the Mac executable product for
`swift build` / `swift run` on Mac. Guard its AppKit entry point with `#if os(macOS)`
and select only KromoraKit or the native mobile application when building for iOS.
The native Xcode mobile app depends only on the library product. Link only Apple frameworks whose
declarations are valid for the destination; use destination conditions on linker settings if a
platform needs an exclusive framework. The starter Look manifest validation still runs during
manifest evaluation and reads the single resource tree.

P1-09 with P0-04 changes shader artifact selection. Compile
`Resources/KromoraCIKernels.ci.metal`, `PreviewSurface.metal` and `MaskDiscovery.metal`
from the same sources once per macOS, iOS device and iOS simulator SDK using the correct floor
(`scripts/build-metal-libraries.sh`; see P0-02 commands). Distinguish SDK artifacts by
subdirectory or filename and select only the exact build destination at the resource loader
(`Support/KromoraKitResourceBundle.swift`, `CIKernelLibrary.swift`). Retain current
source/hash freshness checks, Mac packaging and starter-Look validation. Do not use the Mac
metallib on a mobile destination. Keep one resource bundle with common resources; copying the
platform sidecars into it is acceptable for P1, pruning distribution artifacts later only if
bundle verification establishes selection and freshness. Validate expected symbols and format
for each destination; fail explicitly on missing or stale kernel input.

P1-06 adds thin `KromoraMobile/KromoraApp.swift` (public package entry view), synchronized
folder, its own Info.plist/asset/entitlement inputs and shared scheme `KromoraMobile`.
Use platform-specific xcconfigs under `Config/` with existing Mac configs untouched for
the Mac target. Retain bundle ID `com.last8.kromora.photo`, device families 1 and 2, orientations
per P0-08, iOS 26 floor, Swift 6, unsigned verification settings and local package product link
only. Honor P0-01's version/build/privacy and account-free build plan. The placeholder Library
shell must mount through shared launch/composition and survive resizing without making a new
writer; label unsupported placeholder actions honestly until their P2/P3 implementations.

Commands for the integrated foundation (proposed, **not executed in P0-03**):

```sh
swift build
scripts/app-store-build.sh verify
xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath artifacts/mobile-device \
  CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath artifacts/mobile-simulator \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
```

For runtime tests select installed 26+ runtime and iPhone/iPad device IDs from
`xcrun simctl list devices available` and `xcodebuild -showdestinations` for each shared scheme.
Boot the required simulator, test with an explicit ID and unique derived-data/result-bundle path;
install/launch the built app via simctl or the smoke test. A generic simulator build cannot prove
launch or adaptive layout. P0-11 and P1-12 own the exact script entrypoints and artifact paths.
Mac verify remains `scripts/app-store-build.sh verify` (no App Store account action or signed
archive).

### Test organization

Keep common XCTest cases runnable on host Mac and iOS simulator. At P1-07 partition from the
existing `Tests/KromoraKitTests/` into:

- `KromoraKitTests` (SwiftPM test target) for portable model/codec/package path/edit/identity/
  scheduler and fake-service workflow tests and shared processing tests that compile. A
  simulator-specific scheme/test plan selects the deterministic common cases (start with
  `EditDocumentTests`, `EditDocumentIdentityTests`, `PackagePathTests`,
  `RAWDevelopSettingsTests`, `RenderRequestTests`). The Mac lanes also run these suites.
- `KromoraMacTests` (SwiftPM test target) for AppKit-dependent presentation, file panels,
  process/host packaging tests, Mac-specific integration and opt-in benchmarks. Wrap
  native/host-exclusive test files at file level to keep them out of iOS compilations.
  `@testable import KromoraKit` in both XCTest targets retains internal testing. Native test
  target does not appear in the mobile test plan and is not executed there. The P0-02 ledger
  of explicit and indirect matches is the input; compile the full test dependency closure,
  including fakes and fixtures, to confirm each classification.
- `KromoraMobileUITests` (Xcode test-only target, mobile app host) for native shell launch,
  orientation/navigation, permission/picker integration or fake application services as
  appropriate. No production implementation goes in the target or app launcher.
- Shared generated fixture files/resources have one canonical owner. Extract portable
  fixture builders using Foundation/CoreGraphics/ImageIO public types into test-only support
  available to both SwiftPM test targets. For model-internal fixtures, colocate the dependent
  suites with their helpers during the split and refactor through existing test boundaries
  before migrating. Do not duplicate fixtures, create production public APIs solely for
  fixture reuse, or copy application implementations. Keep generated temp isolation,
  `KROMORA_RAW_FIXTURE_DIR` policy, optional performance
  and native-window requirements. Move resources with the consuming test bundle and keep
  `Bundle.module` resolution explicit.

P1-07 updates lane discovery, paths and fixture support when splitting; P1-12 finalizes CI scripts.
Keep each existing suite/method discoverable in Mac `fast`, `serial` or `optional` exactly
once. Compare the pre/post XCTest suite-method inventory with the lane audit, retaining lane
exclusions and existing test policy. Source-tree/manifest/project tests that read files via
`#filePath` or launch host subprocesses stay Mac-host checks, even with no AppKit import.
Use the approved simulator runtime from P0-11, with generated fixtures in writable temp locations.
Proposed Xcode test scheme `KromoraPortableTests` includes the shared SwiftPM test target;
P1-07 verifies its test entries and the shared app scheme's UI test plan. One possible final
invocation (run for both selected device IDs, with result paths distinct):

```sh
xcodebuild -project Kromora.xcodeproj -scheme KromoraPortableTests \
  -destination "platform=iOS Simulator,id=$sim_id" \
  -derivedDataPath artifacts/mobile-tests \
  -resultBundlePath "artifacts/common-$sim_id.xcresult" CODE_SIGNING_ALLOWED=NO test
xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile \
  -destination "platform=iOS Simulator,id=$sim_id" \
  -derivedDataPath artifacts/mobile-ui \
  -resultBundlePath "artifacts/shell-$sim_id.xcresult" CODE_SIGNING_ALLOWED=NO \
  -only-testing:KromoraMobileUITests test
```

### Enforce the architecture

Add progressive checks in existing host invariant tests and CI, with an initial audited set
of slices and tracked exceptions only for files still awaiting extraction.

| Gate | Rule and verification |
| --- | --- |
| Package and launcher ownership | P1-01/P1-06 extend `PackageSettingsTests.testEveryTargetIsInSwift6LanguageMode` and `XcodeProjectInvariantTests` for both deployment floors and Swift 6. Specify targets by name or parse resolved manifest/project, avoiding a fixed count when P1-07 adds tests. Assert each app has only one launcher Swift file, synchronized group, package dependency KromoraKit only, correct device/arch settings, no production code in app or test targets. Preserve Mac-only entitlement/identity/release checks. |
| Platform boundaries | P1-01 establishes initial shared and platform path classification using P0-02 ledger. P1-02/03/04/09/10/11/05 remove their exceptions. Check all shared durable/processing/application files for forbidden imports and native references in declarations (including indirect AppKit/UIKit names, concrete adapters, bookmark/host/process APIs). Distinguish comments/strings and conditional platform files; explicit named exceptions have owning ticket and removal phase. Check platform folder full-file guards and cross-platform references. Full compilation for both destinations is authoritative for indirect APIs and dependency closure. No new exceptions beyond intentional isolated platform policies. |
| Concurrency | Extend `PackageSettingsTests.testTheModuleUsesNoConcurrencyEscapeHatches` to both launchers, entire package and all test targets, and `testTaskDetachedStaysWithinTheAllowList` to moved file locations and explicit stored-task ownership. Swift 6 build with warnings as errors in both app configurations and test destinations; no preconcurrency import, unchecked Sendable, nonisolated(unsafe), unsafe lock bypass, or new detached work without recorded owner/cancellation. Preserve Observation/MainActor and Sendable boundaries. |
| Single edit pipeline | Use `CoordinatorBoundaryTests`, `EditPersistenceIntegrationTests`, `EditHistoryCoordinatorTests`, `EditorSessionEvictionTests`; assert both native adjustment/undo actions route existing AppViewModel operations using injected fakes. No native shell constructs EditDocumentStore, PortableLibrarySession, scheduler or RenderEngine or calls package mutation directly. Check composition root and durable edit-store construction sites against audited legitimate package/test/batch entry points. One workspace, one active document; history and accepted import/export work drain correctly. |
| Single render and defaults | Assert both app targets link same KromoraKit product; native views call shared edit commands/ranges/defaults, no native filter construction or alternative render graph. Exercise `RenderRequestTests`, `RenderPipelineTests`, `ExportColorTaggingTests`, shared frame/crop/identity tests and P3 qualification. Verify shared inputs produce same document/render identity through UI command adapters, and reject stale frames. Retain `testAppViewModelDoesNotRegrow` and existing engine/resource assertions. |
| Build artifacts and test coverage | P1-07/P1-12 prove Mac suite inventory preserved and simulator test plan excludes host tests. Verify unsigned device + sim build settings, resources, Looks, destination-correct Metal binaries/hash and launcher/app identity. Check both builds independently; no warning filtering. P1-08 performs end-to-end gate. |

Structural rules catch known dependency regressions early; running the complete target build
on each SDK resolves actual symbol availability. Behavior tests prove mutation and render parity
where static checks cannot. Avoid a single giant regex claiming to prove ownership.

## P1 extraction order and execution briefs

The live DispatchGraph dependency records define readiness. The numbers in the roadmap are
identifiers, not a linear sequence. Recommended integration order, allowing independent work
only where file ownership does not collide:

```text
P1-01 (1300)
  |-- P1-02 (1302) --+-- P1-04 (1306) --+
  |                  +-- P1-10 (1307) --+-- P1-11 (1308) --+
  |-- P1-03 (1303) ---------------------+                 +-- P1-05 (1309)
  +-- P1-09 (1304) ---------------------------------------+        |
                                                                  P1-06 (1310)
                                                                    |
                                                                  P1-07 (1311)
                                                                    |
                                                                  P1-12 (1312)
                                                                    |
                                                                  P1-08 (1313)
```

Additional P0 prerequisites are recorded in each row below. P1-09 may start with independently
compilable processing after P1-01/P0-04; its full source/file-access closure must consume P1-02
when necessary. If the closure cannot compile without an unlanded P1-02 seam, declare that
dependency in DispatchGraph. Do not reimplement storage policy inside processing. P1-03 and
P1-04/10 modify portions of AppViewModel and its view callers. Limit each patch to its own
method/parameter boundaries and make native bridges temporary and platform-guarded if needed
for Mac callers; use footprint coordination if patches touch the same file. P1-05 removes the
remaining platform defaults and assembles the full dependency graph after all ports of those
interfaces land. P1-07 can update test scripts for discovery during the test split, with final
CI wiring in P1-12. P1-08 gates the integrated revision.

For all commands below run from the project root. The Mac commands name current covering
XCTest suites, with target partition names to be updated on landing P1-07.
Use this shell function for the named regression commands, preserving the optional-lane exclusion
even when selecting suites explicitly. It mirrors the current affected-script filter:

```sh
mac_regressions() {
  local filter optional
  filter=$(IFS='|'; printf '(%s)' "$*")
  optional=$(sed -n "s/^optional_filter='\(.*\)'$/\1/p" scripts/ci-tests.sh)
  [ -n "$optional" ] || return 1
  swift test --no-parallel --filter "$filter" --skip "$optional"
}
```

Run the affected set
once at handoff, with repository-required `fast` for shared model/coordinator/persistence changes
and `serial` for render/AppKit/UI work. Use method-level reruns for fixes per CLAUDE.md.
Before P1-05, compile real changed common source dependency closures for both iOS destinations;
do not substitute stubs for missing product types. Native service fakes may exercise common
protocols and behavior. The following proposed pattern (use the explicit source paths from that
ticket) is independent of full-product build support:

```sh
for platform in iphoneos iphonesimulator; do
  target=arm64-apple-ios26.0
  if [ "$platform" = iphonesimulator ]; then target=arm64-apple-ios26.0-simulator; fi
  xcrun --sdk "$platform" swiftc -swift-version 6 -warnings-as-errors \
    -target "$target" -sdk "$(xcrun --sdk "$platform" --show-sdk-path)" \
    -typecheck -module-name KromoraKit "${common_sources[@]}" || exit 1
done
```

Populate `common_sources` from the named files and their actual transitive common dependencies
and include the SwiftPM-generated resource accessor where required. After composition,
use the actual package/library target on both SDKs, then native Xcode builds at P1-06.
For the library-only P1-05 check, stage the current `Package.swift`, `Sources/` and `Tests/`
in a temporary package-only directory (outside the checkout, without the Mac xcodeproj) and run
the two `xcodebuild -scheme KromoraKit ... CODE_SIGNING_ALLOWED=NO` commands from the successful
fixture above. This compiles real current sources and generated resource accessors without a
temporary mobile launcher or requiring the future app scheme. Confirm the actual generated
scheme with `xcodebuild -list`. Prefer this unsigned path over standalone SwiftPM simulator
build given the observed resource-bundle signing failure.
Record exact commands, outputs/exit statuses and limitations per issue. Source paths below beginning with Models/, ViewModels/, Presentation/, Views/, Support/ or
Platform/ are relative to `Sources/KromoraKit/`. All other paths are project-root relative.

### P1-01 · KRMA-1300 — SwiftPM deployment and platform ownership

Prerequisites P0-02, P0-03. Edit `Package.swift` (deployment list, products/targets and
linker settings, retain `validateStarterLookPackage`), `Sources/Kromora/KromoraApp.swift`,
`Tests/KromoraKitTests/PackageSettingsTests.swift` and resource ownership checks. Establish
platform guard convention and shared dependency-check starting inventory. Before: Mac-only
manifest and unconditional Mac launcher. After: both deployment floors, one Swift 6 library,
Mac executable selected only on Mac, no native implementation moved into a launcher; resource
location and Look validation effective. P1-09 owns Metal generation/selection and P1-06 owns
the Xcode app target. Use `swift package dump-package` to inspect both floors, target
products/settings and resource ownership. Run `swift build` and
`mac_regressions PackageSettingsTests XcodeProjectInvariantTests RenderKernelAvailabilityTests`.
Build only currently independent common iOS units until later extractions make the full library
buildable. Verify platform guards are destination-based, not manifest-host-based.

### P1-02 · KRMA-1302 — Portable domain and filesystem policy

Prerequisites P1-01, P0-05. Extract filesystem roots/defaults from
`Models/KromoraStorage.swift` (`applicationSupportRoot`, `cachesRoot`, `projectionRoot`,
`picturesDirectory`, `defaultExportDirectory`, `defaultUserLookDirectory`). Route
`ActiveLibrarySelection.resolve`/bookmark creation, `PhotoAssetSource.bookmarkData`,
`KromoraSettings.setDefaultFolder`/restoration/migration, `LUTLibrary` restoration/imported
Look bookmark creation, and `MediaVolume.resolvedAccessURL` via injected access policy.
Coordinate `ExportCoordinator.resolveScopedURL` with P1-10. Split
`DeviceName.current` and `PortablePackageLeaseInfo.localWriterState/currentHostID/processStartTime`
from `PortablePackageTransaction.swift`; thread policy through acquire/recovery and
`PackageOpening`/`PortableLibrarySession.acquire`. Keep `PackageJSONCoder`,
`PackagePath`, EditDocument/asset IDs, transaction journal, ownership fence, content validation,
atomic publication and errors common. Before: portable values/storage reference Mac grant and
host functions. After: value/lease operations depend on explicit policy, existing Mac directories,
bookmark fallback, legacy field compatibility and liveness unchanged. P2-01/P2-02 implement
the local registry and mobile fencing design. Compile codec/lease-info/access closures on both
iOS SDKs. Run `mac_regressions PackagePathTests EditDocumentTests EditDocumentIdentityTests ActiveLibrarySelectionTests KromoraSettingsTests DeviceNameTests PortablePackageTransactionTests PortableLibrarySessionTests`.
Cover stale/revoked/missing sources, opaque legacy bookmarks and uncertain owner as well as
Mac recovery and paths.

### P1-03 · KRMA-1303 — Portable thumbnail and raster publication

Prerequisites P1-01, P0-04. Replace NSImage-returning APIs in `Models/Thumbnails.swift`
(`generate`, `memoryCachedImage`, `primeMemoryCache`; build from existing `generateCGImage`
and cache), `PhotosThumbnailLoader.swift` (`PhotosThumbnailState`, `PhotosThumbnailProviding.thumbnail`,
`PhotoKitThumbnailProvider.thumbnail`), `ImageCollection.swift` (`OriginalThumbnailProvider`,
`applyThumbnail`, `applyEditedThumbnail`, stored frame application), and
`Models/OriginalThumbnailLoader.swift`. Move native conversion to platform display files.
Update `EditedThumbnailCoordinator`, `LibraryHandoffState`, `SourceSessionCoordinator.begin`
and first-frame callbacks, `AppViewModel.init`'s `embeddedFirstFrameProvider` and existing
thumbnail/first-frame properties/forwarders. Adapt existing grid/filmstrip/Photos review view
call sites through common raster + native display conversion. Before: native bitmap enters cache
and workflow API. After: common CGImage/identity publication, native image created only at the
last presentation boundary. Keep packed stores/geometry, generation fences, orientation,
color tags, budget and demand scheduling; no new cache or decode policy.
Compile publication/state/provider contracts, value fixtures and fake provider on iOS.
Run `mac_regressions ThumbnailTests PhotosThumbnailLoaderTests EditedThumbnailCoordinatorTests FilmstripThumbnailTests ImageCollectionFrameLookupTests ThumbnailSwitchLifecycleTests LibraryHandoffStateTests EmbeddedFirstFrameTests SourceSessionCoordinatorTests`.
Assert cache hit identity, orientation/colour parity, cancellation and late thumbnail/first-frame
rejection. P1-11 moves native views; P2-05 scales demand.

### P1-04 · KRMA-1306 — Import and file-access service boundary

Prerequisites P1-02, P0-07. Split shared protocol/value declarations from
`Presentation/AppKitFileDialogAdapter.swift` (choose files/folder/library and lease
confirmation), `AppKitSettingsFolderAdapter.swift`, `SheetPresenting.swift` (general
confirmation), `Models/MediaVolume.swift` (provider, streaming scan vs mount discovery),
`Presentation/ImageDrop.swift` / `Views/ImageDropDelegate.swift` (file-promise reception).
`ViewModels/LibraryMediaWorkflowCoordinator.chooseSourceFolder/openFolder/handleDroppedURL(s)/requestAccess`
keeps source handling with injected service. Route
`PackageSourceImportCoordinator.openSourceFolder/importRemovableMedia/importDroppedPromises`
through file-backed values accepted by `SourceImportPlan`, keeping native promise tasks
in the Mac adapter. Preserve `PackageSourceImportDestination` and `ImportOpenFence`.
Move `AppViewModel.handleDrop` native payload parsing to a Mac extension, retaining URL entry
point and root import handoff. Keep `ActiveLibraryChooser` native relaunch route and preserve
security access lifetime from P1-02. Before: shared import types depend on panel,
NSFilePromiseReceiver and native discovery. After: common import planning/publishing uses
URLs/data identity, policy and typed confirmation; native presentation/scan discovery uses Mac
service contracts. No mobile picker yet.
Compile common source-plan/coordinator closure plus fakes for both iOS SDKs. Run
`mac_regressions CoordinatorBoundaryTests FileIntegrationBoundaryTests LibraryImportCoordinatorTests PackageSourceImportCoordinatorTests LibraryMediaWorkflowCoordinatorTests MediaVolumeSelectionTests MediaVolumeStreamingModelTests MediaVolumeImportTests ImageDropTests PhotosImportTests PortablePackageImportTests`.
Assert duplicate and cancellation behavior, grant lifetime, temporary receipt cleanup,
and late selection/open fence. P1-10 owns export-specific sheet APIs; P1-11 consumes native import adapters.

### P1-09 · KRMA-1304 — Processing API platform boundary

Prerequisites P1-01, P0-04. Use P1-02 file/access values when needed (coordinate before editing
those files). Target `Models/ImageDecoder.prepareStandard/load/developRAWNeutral`,
`ImageSource.resolve/classify`, `RAWDevelopSettings.apply`, `RenderEngine.makeCIImage/render/encode`
and `RenderEngineResources` CI/Metal initialization, Vision semantic providers and
`ExportRasterizer`. Isolate platform-specific allocation/capability/resource-selection operations.
Move only genuinely unavailable helpers into adapters. Retain graph construction/cache ownership
and actual render values. Update `Support/KromoraKitResourceBundle`/`CIKernelLibrary`,
`scripts/build-metal-libraries.sh` and resource hashes/paths as specified above.
Before: macOS-only precompiled shaders and unstated platform dependencies.
After: common graph and decoder/analysis APIs with destination-specific artifact selection,
explicit capability/failure seam. Use P0-04's tested resource output and RAW policies. Compile
actual processing closures on both iOS SDKs, compile Metal libraries and verify binary kind,
symbols and hash; loading test when runtime harness is available. Run
`mac_regressions ImageLoadingTests RAWDevelopSettingsTests RenderRequestTests RenderPipelineTests RenderKernelAvailabilityTests PhotoAnalysisCoordinatorTests BackgroundRenderIsolationTests ExportColorTaggingTests`.
Preserve all Mac render stages, RAW handling, color and export bits. P3-01 qualifies the full
mobile pipeline; P1-11/P3-03 own host presentation.

### P1-10 · KRMA-1307 — Export and native delivery service boundary

Prerequisites P1-02, P0-03. Extract panels/format accessory from
`ViewModels/ExportCoordinator.batchExportDialog` and `ExportFormatAccessoryView`;
retain `performExport`, `performBatchExport`, `renderEncodedOutput`, options/naming,
job tracking, per-item error summary and staging. Route `resolveScopedURL` through P1-02.
`ExportWorkflowCoordinator.shareDialog/exportDialog/batchExportDialog/editInExternalEditor/exportOriginalWithSettings`
keeps snapshot orchestration via `ExportWorkflowDestination`; move Mac host setup,
`presentSharePicker/copyToPasteboard/libraryDragProviders` to native delivery adapter.
`Presentation/ExportSetupAccessory`, `SheetPresenting.chooseSaveURL/chooseOpenURLs/confirmExportSetup`,
`Views/ShareAnchorView`, `ViewModels/LibraryPhotoPromise` and
`AppViewModelContextMenu.libraryDragProviders` become native adapters/extensions. Update
Look/derive dialog callers to use typed request or native-owned presentation; keep their work
and Look resolution common. Preserve `AppViewModel` facade and immutable request building.
Keep `Models/PhotosDelivery` typed delivery outcomes/options common with PhotoKit implementer,
including album/permission/partial-result distinction, awaiting P0-07 for new mobile flows.
Before: export job/admission and options depend on NSView and NS panels.
After: common request/result and staged file ownership, native destination setup and publication.
Compile common workflow/Photos contract plus fake service for both iOS SDKs.
Run `mac_regressions ExportCoordinatorTests ExportWorkflowCoordinatorTests ExportOptionsTests ExportJobOwnershipTests PhotosDeliveryTests ExportColorTaggingTests OriginalSettingsBundleTests LibraryPhotoPromiseTests ShareCopyMemoryTests`.
Cover cancel, no job after shutdown, staged-file cleanup, partial errors and unchanged Mac
invocation. P3-10 implements mobile single export; P3-15/16 deliver to mobile destinations.

### P1-11 · KRMA-1308 — Mac presentation and input isolation

Prerequisites P1-03, P1-04, P1-10, P0-03. Use the exhaustive P0-02 source list for all native
views and presentation files, including implicit native class/scene use. Move
`Presentation/KromoraScene`, `KromoraAppDelegate`, platform chooser, appearance controller,
`Views/ContentView`, `MenuCommands`, `KeyboardSurface`, `LibraryCellClickSurface`,
`MaskPointerSurface`, native color/theme, native inspector/accessory and other Mac-only
view implementations into guarded Mac files. Keep shared values (keyboard command catalog,
selection modifiers, normalized geometry, mask/retouch interaction state) separate.
Convert NSEvent at native input boundary in `AppViewModel+Masking`,
`MaskingWorkflowCoordinator`, `RetouchWorkflowCoordinator`, crop/canvas views; shared gesture
operations take normalized points, modifiers, interaction phase and operation values. Extract
`PreviewSurface` state/draw logic from `PreviewSurfaceView.makeNSView/updateNSView/dismantleNSView`,
`Coordinator.draw(in:)` vs display configuration/observer callbacks, and `PreviewMTKView`;
`MaskDiscoveryOverlay`, `PreviewView` native screen/color and presenter host follow the same
boundary. Use P1-03 raster publications and P1-10 native sharing adapter; preserve the Mac
view/command facade. Before: shared state/command/workflow depends on native view/event APIs.
After: common geometry/actions/state and renderer draw seam, Mac-specific host and event
translation. No new mobile tool UI. Compile common presentation/input/preview state on iOS.
Run `mac_regressions MenuCommandTests KeyboardCommandRouterTests KeyboardSurfaceWindowTests LibraryGridTests LibraryCellClickTests KromoraThemeTests MaskingWorkspaceTests RetouchWorkflowCoordinatorTests CanvasViewportGeometryTests PreviewSurfaceTests PreviewCutoverTests`.
Check native focus, modifiers, gesture grouping, presentation ack and stale frame rejection.
Coordinate remaining composition calls with P1-05 and reserve mobile display host for P3-03.

### P1-05 · KRMA-1309 — Shared composition/application lifecycle

Prerequisites P1-03, P1-09, P1-10, P1-11, P0-03 (transitively P1-02/P1-04).
Change `ViewModels/AppViewModel.init/wireCoordinators/bindPortableLibrary`,
`Presentation/AppLaunch.init/open`, `ApplicationShellCoordinator.start/shutdown`,
`ReviewPromptCoordinator`, `TerminationGuard`, and `LibraryReleaseFlow` in
`KromoraAppDelegate.swift` as needed. Separate native event observers, adapter defaults and
factories from common maintenance, launch and teardown. Make mandatory common dependency
injection explicit; maintain Mac convenience construction for tests/callers in native extension.
Keep `LibraryOpenCoordinator`/ `PackageOpening` async sequencing and lease recovery;
`AppViewModel.load/updateDocument/applyHistoryDocument/requestPersistenceFlush/flushPendingWrites/shutdown`
retain cross-feature ordering. Before: shared composition directly constructs AppKit services,
depends on workspace notifications/NSApplication, native sheet styles and images.
After: native roots supply services once; common root owns the same document, session,
scheduler and render graph. Use a fail-closed placeholder native service only for a P1 capability
not yet implemented, with an explicit unavailability result so UI cannot claim success. No
duplicated state. Compile all common KromoraKit, including resource-accessor code, for both
iOS SDKs with Swift 6. P1-06 provides the app packaging/build scheme.
Run `mac_regressions AppLaunchTests ApplicationShellCoordinatorTests ActiveLibrarySelectionTests CoordinatorBoundaryTests AppViewModelTests EditPersistenceIntegrationTests EditHistoryCoordinatorTests EditorSessionEvictionTests ExportJobOwnershipTests PackageSettingsTests`.
Use existing tests for failed A-save then B-switch and retry, cancellation while opening,
accepted history writes during shutdown, failed quit flush / relaunch cancel. Add fake-native
composition check that obtains the same model on repeated open and drains before lease release.

### P1-06 · KRMA-1310 — Native mobile target and adaptive shell

Prerequisites P0-01, P0-08, P1-05. Add `KromoraMobile/` packaging shim, Xcode target and
scheme, local package reference to the same KromoraKit product, `Config/` mobile settings,
native entry view in package `Platform/iOS/`. Consume shared AppLaunch from one process-level
owner; use native adaptive shell with stable selection/navigation state, no duplicate store.
Before: Mac launcher and NSApplication lifecycle only.
After: one native iOS app supports both device families, selects correct resources, compiles
unsigned with common code, retains Mac launcher invariant. Build generic device and generic
simulator commands above. On two selected simulator IDs, launch and inspect Library shell in
portrait/landscape/roomy and compact iPad width; record observed state/resize evidence.
Run `swift build`, `mac_regressions PackageSettingsTests XcodeProjectInvariantTests AppLaunchTests`,
`scripts/app-store-build.sh verify`. P1-07 adds automated native smoke tests; P2/P3 implement
real feature UI.

### P1-07 · KRMA-1311 — Portable tests and simulator smoke

Prerequisites P0-11, P1-06. Partition `Tests/KromoraKitTests/` and test support, including
`Fixtures.swift`, `FakeSheets.swift`, `FakeRenderEngine.swift` and native window harnesses,
according to test design above. Change `Package.swift`, test targets/schemes, lane inventory
and `scripts/test-affected.sh` path selection together. Classify by actual dependency, move
common deterministic suites and their fixture dependencies, preserve Mac suite-method names and
optional controls. Before: all XCTest files in a Mac target. After: common target runnable on
both Mac and simulator, Mac-native target only executed on host, mobile UI smoke independently
runnable. Validate `xcodebuild -list` and test plan membership; if the package-generated
test scheme is used instead of the proposed named shared scheme, record that exact
`xcodebuild` project/package invocation in P1-07 and P1-12. No placeholder that silently
skips common tests. Use explicit common and UI test commands above on selected iPhone/iPad
simulator destinations and inspect executed case counts/results. Run
`mac_regressions EditDocumentTests EditDocumentIdentityTests PackagePathTests RAWDevelopSettingsTests RenderRequestTests PackageSettingsTests XcodeProjectInvariantTests`,
verify Mac lane inventory with `scripts/ci-tests.sh verify`,
Mac fast/serial gates per changed paths, and confirm existing filters resolve across both targets.

### P1-12 · KRMA-1312 — Unsigned build CI/local verification

Prerequisites P1-07, P0-11. Implement repeatable unsigned build/test/smoke invocations
in `scripts/` and `.github/workflows/`, local testing docs, and destination-correct
resource/launcher checks. Extend `scripts/test-affected.sh` and `scripts/ci-tests.sh` as needed
for partition, preserving Mac behavior. Before: Mac-only gated build/scripts. After:
host regression lanes and production Mac verify plus unsigned generic-device build,
arm64 simulator build and per-device common/UI tests with deterministic results and artifacts.
Verify `swift package dump-package`, `mac_regressions PackageSettingsTests XcodeProjectInvariantTests RenderKernelAvailabilityTests`,
`scripts/test-affected.sh --list` on a representative changed-file set, lane audit and Mac
packaging check. Execute the device/simulator build and test invocations above through new
scripts; record outputs and result bundle paths. Keep local/CI execution account-free.

### P1-08 · KRMA-1313 — Portable foundation integration gate

Prerequisite P1-12. On landed integrated revision run `swift build`, affected contract checks,
Mac `fast` and `serial` lanes and `scripts/app-store-build.sh verify`; run P1-12's
generic unsigned iOS build, both simulator launch/test destinations, common codec/domain
tests, architecture checks and per-destination resource checks. The final gate verifies that
both native launchers reach their intended shell and the shared application graph builds with
no concurrency escape hatches, duplicate implementation or missing Mac suite. Record commands,
results, exact revision and SDK environment, regressions and any focused fix/follow-up. No
product feature parity, physical performance, account signing or actual provider/RAW hardware
qualification is implied by this gate.

## Prerequisites and remaining qualification

The roadmap is authoritative for P0 prerequisites and ticket dependencies. Use P0-04 results
for RAW/pixel formats/kernels, P0-05 for lock and suspension semantics, P0-07 for source and Photos
fidelity, P0-08 for native interaction, P0-11 for CI destinations and the shared suite
classification. P0-06/P0-10 define transfer, local instance and schema policy. P0-09 provides
bounded resource and job admission policies. The Mac baseline remains canonical throughout
extraction. Update [application](../architecture/application.md),
[engineering](../architecture/engineering.md), [storage](../architecture/storage.md),
[package format](../architecture/package-format.md), [testing](../operations/testing.md)
and [packaging](../operations/packaging.md) contracts as each implementation lands.

Open risks are full-target dependency closure and test scheme/fixture partition, destination-correct
resource loading, provider copy/lifetime, protection state and lease recovery, memory/thermal
limits, supported camera formats, real render/export/color parity and native touch/display
behavior. P1 resolves build/test structure, P2/P3 exercise deterministic/simulator behavior and
B5 physical qualification handles hardware-dependent results before public release. The existing
P0 evidence supports proceeding with incremental extraction and no human action.
