# Kromora for iPhone and iPad — universal app proposal and implementation plan

**Date:** 2026-12-17

**Status:** Proposed, unticketed roadmap. Implementation begins after the Phase 0 product and technical decisions. The current macOS product contracts remain authoritative until the corresponding changes ship.

## 1. Product vision

Make Kromora a native photo library and RAW editor for iPhone, iPad, and Mac. A photographer should recognize the same library, adjustments, Looks, and rendered results on every device, with an interface that feels at home on the device they are using.

- **iPhone:** import camera or phone photos, cull a shoot, make precise edits, and share finished images anywhere. One-handed browsing and editing should be comfortable, with the photograph taking priority over the controls.
- **iPad:** a full editing workstation for travel and studio work, with a resizable library, large canvas, inspector, hardware keyboard, trackpad, and Apple Pencil support.
- **Mac:** retain the existing native SwiftUI/AppKit editing experience and package-based workflow. Improvements to the shared engine, library, and workflow coordinators benefit all three platforms.
- **Every device:** offline editing, non-destructive originals, reliable saves, independently verifiable exports, accessible controls, and clear ownership of imported photos.

The target customer is the individual photographer already described in the [product README](../../README.md). The mobile app should cover real photographic work from import through delivery. Feature parity should mean that the same edit document can be understood and faithfully rendered across platforms, with controls adapted to each interface.

### Distribution and platform decisions

| Decision | Recommendation |
| --- | --- |
| Universal iOS app | One native iOS target and binary distribution supporting iPhone and iPad, with device families 1 and 2. |
| Universal purchase | Add iOS to the existing Kromora App Store Connect record if the account and record are eligible. Use the existing bundle ID `com.last8.kromora.photo` on both platform targets and preserve the Mac listing and purchases. Apple supports a single purchase with separate native targets and platform-specific builds. Confirm the record before making the irreversible distribution choice. [Apple: Add platforms](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-platforms) |
| Deployment | iOS 26 and iPadOS 26 minimum, alongside macOS 26 on Apple Silicon. Use Xcode 27+ and Swift 6 language mode. Support the compatible A-series and M-series iPhone and iPad hardware, with workload budgets calibrated on physical devices. |
| Implementation | Keep the native Mac target and add a SwiftUI iOS/iPadOS target in the same Xcode project. Share the Swift package implementation. |
| Libraries | Identical portable library format, with a device-local package as the authoritative writable library on each device. Provide explicit library transfer at launch. |
| Sync | Design mobile storage and identity for the existing [CloudKit proposal](2026-10-03-icloud-sync-plan.md). Treat automatic synchronization as a separately qualified release milestone. |
| Dependencies | Apple frameworks only, Swift Observation for UI state, Swift 6 concurrency checking, and the existing Core Image/Metal pipeline. |

Universal purchase and a universal iOS target address distribution and device support respectively. Library synchronization requires its own data replication design. Communicate the availability of transfer and sync in App Store metadata and onboarding.

## 2. A native Apple design language

### Principles

- Make the photograph the focal point. Use restrained system typography, neutral canvas surroundings, SF Symbols with meaningful labels, and carefully considered contrast in light and dark appearance. Preserve Kromora's identity through its icon, photographic content, and a restrained accent color.
- Use system navigation, toolbars, menus, sheets, popovers, context menus, selection patterns, `searchable`, and native pickers. Use the system's Liquid Glass treatment for navigation and floating controls. Keep photo pixels, scopes, curves, and adjustment surfaces visually stable so their appearance can be judged accurately. Avoid manual copies of the system's materials and effects. [Apple HIG: Layout](https://developer.apple.com/design/human-interface-guidelines/layout), [Materials](https://developer.apple.com/design/human-interface-guidelines/materials), [Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars)
- Prioritize frequently used actions and progressively reveal advanced controls. A photographer should reach Auto, exposure, white balance, Looks, crop, undo, and export without searching through a long list of settings.
- Adapt to the available window size, effective text size, keyboard, safe areas, and orientation. Resizing or rotating the editor preserves the current asset, document, tool, selection, interaction state, and canvas position where geometry permits.
- Keep the editing vocabulary and numerical ranges consistent across devices. A touch interaction, keyboard command, and Mac inspector action all invoke the same editing operation and undo semantics.
- Use subtle, purposeful system animations and feedback. Respect Reduce Motion, Reduce Transparency, Increase Contrast, Dynamic Type, and VoiceOver. Aim for at least 44 × 44 pt activation areas on touch screens, even when visual symbols are smaller. [Apple HIG: Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility)

### Adaptive information architecture

Use SwiftUI `NavigationStack` and `NavigationSplitView`, with navigation expressed using stable library and asset IDs. Use native toolbars and an inspector presentation appropriate to the available space. The choice of layout should follow the effective window size, so compact iPad windows and landscape iPhones remain usable. [Apple: NavigationSplitView](https://developer.apple.com/documentation/swiftui/navigationsplitview)

| Workspace | iPhone and compact iPad window | Roomy iPad window |
| --- | --- | --- |
| Library | Launch into a responsive thumbnail grid. Navigation title, filter/search, Import, Select, and system menu. Show counts and active filters with accessible labels. | Collapsible leading sidebar with library filters and metadata facets. The grid fills remaining width. Support keyboard and pointer selection and drag and drop. |
| Photo review | Tap to open the photo. Swipe between members of the current filtered ordering. Show pick/reject, stars, Info, compare, Edit, and Share. A back action restores the grid scroll anchor and selection. | Grid and selected-photo review can coexist where space permits. Provide a full canvas review mode for culling and comparison. |
| Edit | Large image canvas, navigation and undo/redo controls, and bottom tool selector. The active tool opens a compact adjustment panel with expandable space for controls. Full-screen image inspection is always reachable. | Centered canvas with a collapsible trailing inspector, optional filmstrip, configurable toolbar, and mode controls. Hide the library sidebar during focused editing when needed. |
| Compare | Before/after using a labeled accessible toggle and an optional split handle. Offer side-by-side in landscape or sufficient space. | Side-by-side with synchronized zoom/pan, single-image toggle, and keyboard commands. |
| Import / export | Native Photos and Files picker, followed by an import review or export options sheet. Present errors and progress within the workflow. | Same workflow and option models, using a popover for short choices and a sheet for substantial tasks. |
| Settings and library management | Accessible from the Library toolbar. Use a grouped `Form` for library, storage, preferences, help, and privacy. | Same settings with a layout that adapts to the window. |

Library, review, and Edit are stages of a single workflow. Avoid permanent navigation destinations for contextual edit tools. Use the system back gesture, selection mode, and sheet dismissal consistently. Returning from Edit keeps the user's place in Library.

### Editor interaction specification

| Tool | Touch and iPad interaction |
| --- | --- |
| Adjustment controls | Use system `Slider` and accessible adjustment actions where suitable. A purpose-built precision slider may provide a center reset, value readout, and direct numeric entry, with the same range and step rules as Mac. Long dragging coalesces preview requests and forms one undo group. |
| Canvas | Pinch around the touch centroid, double-tap between fit and inspection zoom, and pan when zoomed. Distinguish photo navigation from horizontal tool scrolling and brush gestures. Keep the image anchored across tool and sheet transitions. |
| Crop and rotate | Direct manipulation of spacious crop handles, straighten slider, familiar aspect ratio choices, and explicit Done/Cancel. Retain the full-resolution source and existing normalized crop geometry. |
| Curves and color | Large draggable control points, reset and numeric alternatives, channel labels and a readable histogram. Expand the graph on compact windows as needed. Offer fine precision for white balance, HSL, and grading. |
| White balance sampling | Place a sample loupe at an offset from the finger or Pencil, show the sample position, and commit once. Provide Cancel and a non-gesture route into and out of the mode. |
| Local masks | Reuse brush/erase, gradient, radial, semantic, and range recipes. Use generous handles, overlay visibility controls, brush size/feather settings, and a clear distinction between painting and navigating. |
| Retouch | Brush over small defects with Heal or Clone, display the source/target geometry and provide undo. Allow source placement and precise zoom through touch and Pencil. |
| Looks | Scrollable thumbnails with clear selection and intensity. Previews are cancellable and bounded. Offer import from Files and reuse the existing Look library and embedded LUT semantics. |
| History | Undo/redo visible in Edit, with a history/snapshots sheet or inspector. Preserve the existing distinction between resident undo and durable revision history. Show saving status when a commit is pending or failed. |

### iPad input and windows

- Provide selection with touch, pointer, Shift range selection, and Command additive selection where appropriate. Route keyboard shortcuts through the shared command catalog and focused SwiftUI actions. Provide a discoverable shortcut menu and preserve text entry focus.
- Support Apple Pencil for mask and retouch strokes. Build a small UIKit input surface using `UITouch` for precise source-coordinate samples, coalesced events, and pressure where the brush model supports it. Choose Pencil-only drawing or finger drawing as a user preference, with pinch/pan reserved for navigation. Treat predicted samples as provisional visuals and discard them when actual events arrive. Finalized samples enter the existing durable mask/retouch recipe. Pressure, hover, double-tap, squeeze, and other Pencil features are enhancements for supporting hardware. Finger and keyboard-accessible controls remain available. [Apple: Apple Pencil](https://developer.apple.com/documentation/applepencil), [Handling input](https://developer.apple.com/documentation/uikit/handling-input-from-apple-pencil), [Predicted touches](https://developer.apple.com/documentation/uikit/minimizing-latency-with-predicted-touches)
- Adopt native resizable windows, system multitasking, and both orientations from the beginning. Initial release supports one editable library workspace per app process. Additional simultaneous editor windows are a later milestone with explicit per-scene selection, document ownership, and shared writer coordination. Keep transient tool state scoped to each scene. Test narrow windows, external keyboard use, and interrupted gestures.
- Design for visual accessibility throughout. Give every meaningful photo cell a concise label and selection/culling state, expose slider values and adjustments to VoiceOver, use shape and text as well as color for selections or clipping indicators, and ensure all actions have a discoverable control. Provide numeric alternatives where spatial precision is required. Audit at maximum supported Dynamic Type and with Full Keyboard Access and Switch Control.

## 3. Current architecture and porting assessment

The current package already establishes useful boundaries. `EditDocument` is a `Codable`, `Sendable` value. `RenderEngine` owns Core Image graph construction and evaluates `RenderRequest` for both preview and export. The portable package owns originals, edit revisions, metadata, and library membership. Swift Observation and focused coordinators already separate much of the application workflow from presentation. See [Application architecture](../../docs/architecture/application.md), [Engineering](../../docs/architecture/engineering.md), and [Package format](../../docs/architecture/package-format.md).

At the date of this proposal, 48 of 300 Swift files in `Sources/KromoraKit` explicitly import AppKit. Other files use Mac-specific APIs indirectly, so a compile and API inventory is required. The largest work involves the platform boundaries in `AppViewModel`, presentation, import/export, canvas, and lifecycle code. The durable edit model is already designed for reuse.

| Existing area | Assessment and required work |
| --- | --- |
| [`Package.swift`](../../Package.swift), [`Kromora.xcodeproj`](../../Kromora.xcodeproj), and [`Kromora/KromoraApp.swift`](../../Kromora/KromoraApp.swift) | Declare iOS 26 in SwiftPM and add a native iOS application target. Retain Mac-specific development launcher, app delegate, app bundle settings, and verification. |
| `EditDocument`, adjustment values, `PhotoAsset`, `PortablePhotoAssetID`, render identity, mask and crop geometry, history, export/naming values | Reuse as common code. Add cross-platform fixtures and serialization compatibility coverage. Identify any platform UI or bookmark representations that have leaked into the types. |
| `RenderEngine`, `RenderPipeline`, `ImageDecoder`, `RenderEngineResources`, `CIKernelLibrary`, `WorkingSpace`, `ExportRasterizer` | Reuse one pipeline and kernel library. Audit Core Image RAW properties, Metal pixel formats and resource limits, Vision requests, ImageIO codecs, color spaces, and compiler availability on the iOS 26 deployment floor. |
| `PortableLibraryPackage`, `PortablePackageTransaction`, `PortableLibrarySession`, edit sidecars and index | Reuse package format, transaction and recovery semantics. Validate iOS filesystem operations, data protection, backup boundaries, lease fencing and lifecycle under suspension/termination. |
| `AppViewModel`, `AppLaunch`, `ApplicationShellCoordinator`, `KromoraAppDelegate`, `KromoraScene` | Extract platform service dependencies and separate launch/lifecycle UI from shared workflow sequencing. Mac quit and relaunch remain valid Mac actions. iOS gets scene-based activation, recovery and durable checkpointing. |
| `ImageCollectionPresentationModel`, `Thumbnails`, `PhotosThumbnailLoader`, `EditedThumbnailCoordinator` | Replace AppKit bitmap publication with a platform-neutral raster/thumbnail contract such as `CGImage` plus color and identity values. Construct native display objects at the view boundary. Reuse packed frame stores, visible-demand scheduling, and selection logic. |
| [`PreviewSurface.swift`](../../Sources/KromoraKit/Views/PreviewSurface.swift), `EditorCanvasViewport`, `CanvasInteractionState` | Share Metal drawing, completed-frame textures, revision/freshness policy, color management, and viewport mapping. Extract the `NSViewRepresentable` and AppKit display/event handling from the drawing code. Add `UIViewRepresentable` wrapping an `MTKView` for iOS. |
| `FileDialogProviding`, `AppKitFileDialogAdapter`, `ActiveLibraryChooser`, `PackageSourceImportCoordinator`, `ImageDrop`, `MediaVolume` | Keep managed import plans and package writers common. Use Photos/Files import, item providers and user-selected security-scoped directories for iOS. Move mounted-volume discovery and Mac file-promise receiving to their Mac adapter. |
| `PhotosImportCoordinator`, `PhotosPickerImportProvider`, `PhotosDelivery` | Reuse import/review and delivery protocols. Make large original transfer file-backed, independently qualify original-format selection and permissions, and add iOS picker/delivery adapters. |
| `ExportCoordinator`, `ExportWorkflowCoordinator`, `ExportFormatAccessoryView`, `ExportSetupAccessory` | Extract AppKit export panel, save accessory, sharing/pasteboard, and external-editor invocation. Share job ownership, snapshot resolution, rasterization, naming, metadata and format policy. Build iOS SwiftUI export options, Files/Photos/share destinations, and background job handling. |
| `KromoraStorage`, `KromoraSettings`, `ActiveLibrarySelection`, `LUTLibrary`, `DeviceName` | Inject platform directory/access policy. Keep Mac Pictures and bookmark behavior. Audit `.withSecurityScope`, `SystemConfiguration`, process inspection and host identification. Use iOS container locations and approved system APIs. |
| `ContentView`, `LibraryGridView`, `FilmstripView`, inspectors, mask/pointer surfaces, `KeyboardCommandRouter`, `MenuCommands`, settings/onboarding | Reuse view components with genuinely shared behavior and value contracts. Build iOS navigation and tool presentation around those components, and adapt cursor, pointer, gesture, focus, keyboard and window services. |

### Target source organization

Keep the existing `KromoraKit` module and its internal APIs initially. Introduce clear folders and file-level platform boundaries around presentation and adapters. Use platform-qualified compilation for actual OS differences, and decide on additional SwiftPM targets only when the dependency boundaries justify the access and migration cost.

```text
Kromora.xcodeproj
  Kromora                   native macOS packaging target (existing)
  KromoraMobile             native iOS target, iPhone + iPad (proposed)
       |                   |
       +------- KromoraKit package -------+
                 shared value models
                 portable packages / persistence / index
                 RenderEngine / GPU resources / analysis
                 application coordinators / workflows
                 shared SwiftUI controls and presentation values
                 platform adapters and UI shells
                   macOS: AppKit services, native Mac UI
                   iOS:   UIKit services, adaptive SwiftUI UI
```

- Keep launchers thin and implementation in the package. Mac `swift build`/`swift run` remain the development path. Use Xcode building and testing against iOS Simulator and iOS device SDKs for mobile.
- Keep domain imports free of AppKit, UIKit, SwiftUI, and Combine. Preserve the existing value and actor boundaries, narrow service protocols, and `@MainActor @Observable` UI models. Use `@ObservationIgnored` for implementation state, with no concurrency safety escape hatches.
- Reuse the existing `AppViewModel` facade and coordinator seams during incremental migration. Extract platform collaborators by observed responsibilities, such as file access, native presentation, lifecycle, and interaction. Maintain one active edit-document owner and one mutation scheduler per library. Avoid increasing public package API solely to satisfy target layout.
- Add test-target separation for AppKit-dependent tests, common behavior tests, and iOS integration/UI tests. Update `PackageSettingsTests`, `XcodeProjectInvariantTests`, and packaging scripts so every new target retains Swift 6 and the thin launcher invariant.

## 4. Library, file access, and durability

### Device-local storage and portability

Keep `PortableLibraryPackage` as the canonical authority with the same format version, IDs, revision history, embedded Looks, metadata, and original bytes. The shared writer preserves unknown JSON members and checks schema compatibility as today.

| Storage | iOS/iPadOS policy |
| --- | --- |
| Active library | App-owned durable container, proposed `Application Support/Kromora/Libraries/<library-id>.kromoralibrary`. Resolve URLs from `FileManager` on launch. Stage and validate a library import on the same local volume before publication. |
| Index, launch hints and preferences | Container Application Support and UserDefaults. Rebuildable index and transient state excluded from library transfer and treated as device-local. |
| Thumbnail, preview, analysis, mask and render data | Device-local bounded caches. Where the existing frame store lives under package `Derived/`, verify cache exclusion from backups or provide an injected equivalent cache root while preserving identity and portable format behavior. Enable reclamation under disk pressure and memory warnings. |
| Imported resources and transfer staging | App-owned scratch directory with predictable cleanup. Retain only until verified package import or user-approved job retry. Use file-backed access and bounded batches. |
| Delivered photos, Looks and library copies | System Files picker/exporter, share sheet/AirDrop, and Photos delivery for finished photos. Give users an explicit way to retrieve durable content and understand how app deletion affects the locally stored library. |

The first mobile release should include a **Library Transfer** workflow for library creation, verified portable copy export, and import of a Mac or mobile library via Files or AirDrop. Wire and adapt the existing `PortableLibraryBackup` and `PortableLibraryRestore` implementation for explicit verified transfer on Mac and mobile. Provide a Mac export/import entry point alongside its existing quit-and-copy workflow. Define one active local package and support choosing between imported libraries through a simple library manager. Package copies must exclude transient recovery state, locks, projections, caches, and staging, while preserving all required records and original bytes. Validate checksums, feature flags, minimum-reader version, path containment, and restore space before opening. Exercise Mac → iPad → iPhone → Mac, including an edited asset and trash/snapshot recovery. Transfer creates a point-in-time copy. Tell users which copy is being opened and when local changes persist.

Use the existing exported package UTType `com.kromora.kromoralibrary` and extension. Qualify directory-package transfer through `UIDocumentPickerViewController`/SwiftUI and third-party File Providers. If a provider cannot reliably represent a directory package, offer a verified explicit archive transport that unpacks into a normal package with path and decompression limits. Select the transport during Phase 0. Treat external and iCloud Drive locations as import/export sources. Live writable packages remain within the app's local filesystem so atomic renames, locks, and transaction durability hold.

### Imports, original fidelity and Photos permissions

- Support Photos selection, Files multi-select and folder access, and camera cards/USB storage exposed through Files (especially on iPad). Use the native Photos picker as the ordinary selection surface and `fileImporter` or `UIDocumentPickerViewController` for files. Open security-scoped URLs only for the necessary operation, stop access after copy, and coordinate reads with the provider as appropriate. Missing or detached files are retryable per item. [Apple: fileImporter](https://developer.apple.com/documentation/swiftui/view/fileimporter%28ispresented%3Aallowedcontenttypes%3Aoncompletion%3A%29)
- Existing Photos import explicitly resolves original `PHAssetResource` values and the provider surface currently returns `Data` in places. Add a file-backed original-transfer contract for large RAW files and batches. Evaluate picker `Transferable`/`FileRepresentation` with current-format selection and verify actual content type and RAW identity. Where the picker does not provide the original (for example, RAW+JPEG pairs or adjusted assets), request PhotoKit read access with a clear purpose and use the existing original-resource policy. Expose limited-access, unavailable original, cloud download, denied, cancellation and partial-batch outcomes clearly. [Apple: Photos picker sample](https://developer.apple.com/documentation/photokit/bringing-photos-picker-to-your-swiftui-app)
- Support Apple ProRAW DNG, camera RAW and supported standard stills using actual decoder capability. Test RAW+JPEG pairs, modified Photos assets, iCloud-only assets, EXIF orientations, wide-gamut HEIF/JPEG, large images, duplicate content, and corrupt/unsupported files. Preserve original bytes and metadata through the package's managed import. Confirm the actual type before presenting an asset as RAW.
- Preserve source files and Photos assets on library removal. Use package trash, restore, and existing confirmation semantics. Surface required space on import and virtual copy. The existing virtual-copy contract stores a complete original copy.
- Provide optional Photos delivery after export using add-only permission when sufficient, with consent requested at the point of action. A person who denies access can still use Files and sharing. Retain GPS exclusion by default and current metadata/format options.

### Mobile lifecycle and crash recovery

The Mac currently flushes on source switches and runs a coordinated quit sequence. iOS can suspend or terminate the process without a corresponding graceful quit. Applying the existing Mac quit model alone leaves a durability gap.

1. Reuse async package opening and first-ready shell. Restore last asset, filter, navigation and workspace state using stable IDs after a successful library open. UI restoration is independent of durable edit persistence. [Apple: SwiftUI restoration](https://developer.apple.com/documentation/swiftui/restoring-your-app-s-state-with-swiftui)
2. Treat completion of an edit gesture, accepted history/snapshot action, culling change, and source switch as checkpoints. Explicitly distinguish in-memory, pending and acknowledged durable revisions. Coalesce high-frequency live updates and ensure the accepted final gesture value reaches the persistence coordinator before reporting it saved. If the flush cannot complete, preserve a recoverable intent or pending snapshot with its asset ID and expected base revision. Replay only after validating the package and revision ancestry. Preserve newer revisions and report conflicts or failed recovery.
3. On `scenePhase` inactive, end or cancel open gesture transactions under their established semantics and pause nonessential presentation. On app background, close new foreground work admission, cancel speculative prefetch/analysis, and checkpoint pending writes using bounded system execution time if needed. Observe aggregate application activity for shared work and per-scene activity for display. [Apple: ScenePhase](https://developer.apple.com/documentation/swiftui/scenephase)
4. Release the writer lease only after accepted mutations are drained or durably checkpointed and the relevant work has stopped. An authorized background job may retain needed ownership while it runs. On foregrounding, verify or reacquire the lease and revalidate state before writes resume. A failed lease or data-protection error pauses editing with clear recovery UI.
5. Validate `PortablePackageLease` on iOS. It currently has a 180-second duration, heartbeat, `flock` fencing, and Mac host/PID/start-time checks (`sysctlbyname`, `proc_pidinfo`). Suspension makes heartbeat expiry insufficient evidence of owner death. Use a platform writer-identity and liveness policy with conservative recovery. Spike a session-lifetime OS-held lock on app-local storage, paired with the existing transaction fences and a process-local lease registry, to distinguish suspension from process termination without private APIs or device fingerprinting. Confirm atomic acquisition, stale-owner recovery, and compatibility with transferred Mac copies. Expiration alone must never allow two writers. Test OS support and documented behavior before choosing the implementation.
6. Recover journaled transactions and validate all acknowledged changes on next launch. Test suspension longer than the lease duration, force termination at each transaction fault boundary, lock screen/data protection, loss of disk space during flush, restart after app update, and foreground return during ongoing transfer/export.

Protect library assets and recovery data with an appropriate iOS data-protection class chosen and verified against the background export requirements. Keep canonical originals and accepted edit data eligible for user backup under the selected documented backup policy. Provide explicit portable backup/export before relying on device backups. Re-evaluate large backup/storage behavior in the feasibility phase.

### Cross-device sync integration

Use the existing [CloudKit design](2026-10-03-icloud-sync-plan.md) as the basis for a follow-on multi-platform sync milestone. Each device owns a local package. CloudKit coordinates semantic record changes, conflict resolution, and media transfer. Preserve stable IDs, causal edit revisions and content-addressed Looks. Do not assume device-local source URLs, bookmarks, caches, or Photos local identifiers are valid on another device.

The mobile product adds requirements for selective/offline downloads, constrained networks, queued user-visible media progress, available storage, iCloud-account changes, app suspension, and a meaningful locally available-photo state. Decide the policy for metadata/thumbnail availability when an original is remote, editing/export when it is unavailable, and eventual disk reclamation of downloaded originals. These changes require explicit authority and format decisions in the sync plan. Offer automatic sync only after convergence, data-loss recovery, account isolation and interrupted transfers are qualified on Mac and both mobile form factors. Prioritize it before marketing Kromora as a seamless continuously synchronized Apple-device workflow.

## 5. Rendering, touch performance, and resource management

- Keep one `RenderEngine` actor and shared render graph. Reuse the RAW routing, crop transforms, mask scaling, retouch, Look evaluation, quality variants, completed-frame textures, export path, and revision fences. Pass sendable value requests and completed render outputs to the UI. Maintain working-space tags on preview, thumbnails and export. Preserve color-correct SDR rendering, orientation, crop, and alpha handling. Any HDR expansion is a separate decision.
- Extract common Metal drawing from the current Mac `PreviewSurfaceView` while retaining the stable drawable, request/adoption policy, and drawable-presentation acknowledgement. The mobile `MTKView` should render on demand and release resources when detached or backgrounded. Test native screen scale, drawable resizing, orientation, external displays, split-window resize, and 60 Hz/high-refresh hardware where available.
- Reuse the existing last-known-frame/refinement behavior and source/document/display identities. Show the correct asset's persisted frame immediately when eligible and refine as resources permit. The latest interaction wins. Frame identity checks prevent obsolete frames from overwriting newer edits or crossing an asset switch. Compare and histogram consume the same current snapshot.
- Run a real A-series and M-series feasibility matrix across `CIRAWFilter`, highlight recovery, camera-specific white balance/noise, custom Core Image kernels, working-space conversion, Vision semantic masks, and export codecs. Where hardware, decoder, or format capabilities differ, report the constraint and retain the stored document values. Never silently turn a RAW into a JPEG or discard an unsupported edit field when saving.
- Use runtime memory and thermal feedback to tune the existing `ImageWorkScheduler` and render cache/admission policies. Prioritize visible frames and active gestures over warming, thumbnails, analysis, and export. Limit expensive work in-flight, downsample at the decoder, reuse appropriate textures, and keep import/export file-backed. Adapt preview budgets by actual drawable/viewport pixel demand and device resources. Preserve committed edits and final export resolution when reducing preview fidelity.
- Make editor session retention device-sensitive. The current Mac budget is 32 sessions / 192 MiB, separate from graphics caches. Qualify smaller limits on iPhone and measure them on iPad. Dirty or in-flight sessions remain pinned until written successfully. Evict clean sessions, speculative CPU/GPU buffers and disposable caches on memory warnings or serious thermal pressure. Set a process-wide resource budget that accounts for every cache and visible window.
- Keep full-resolution exports snapshot-based and bounded. Queue output one item or a qualified small number at a time. Reuse ROI/tile-aware logic when applicable. A batch import or export cannot starve foreground interaction. Measure 48 MP phone RAW and high-resolution camera RAW, mask-heavy and retouch-heavy edits, and long continuous sessions.

### Initial performance qualification targets

These are provisional engineering targets for Phase 0 measurements and acceptance refinement. Existing [Mac measurements](../../docs/research/measurements.md) are baseline evidence for Mac. Mobile numbers must come from physical hardware. Record model, OS/SDK, input format/dimensions, library size, thermal state, display refresh, sample count, p50/p95, process memory/peak graphics allocations, and failure rate.

| Scenario | Proposed qualification target |
| --- | --- |
| Cold/warm library launch | First usable native shell within 1 second on warm launch. The first visible page progressively loads with no long main-thread file I/O. Measure cold readiness at 1k, 10k and a 50k stress library. |
| Warm grid scrolling | Sustain a responsive 60 Hz baseline on minimum-tier hardware with visible-first thumbnails. Quantify missed frames, memory and read amplification. |
| Warm photo selection | Correct cached fit frame in ≤250 ms p95 where present. Record uncached RAW first-frame and refinement latency separately by fixture/device. |
| Interactive slider, pan, crop, brush | Aim for a 60 Hz interaction frame budget (16.7 ms). Record input-to-present p95, completed-image cadence, and convergence latency. Maintain responsive controls even when expensive RAW refinement takes longer than one refresh. |
| Full-quality refinement | On representative workloads, target a stable final fit rendition within 500 ms p95 of gesture end where the developed source is cached. Establish separate RAW redevelopment and large retouch baselines in Phase 0. |
| Memory, heat and disk | Zero memory-pressure terminations in qualified foreground sessions, zero lost acknowledged edits, and bounded cache/job growth. Derive device-tier memory limits from measured process headroom. On serious thermal or memory pressure, reduce disposable work and recover. |
| Export under interaction | Correct full-resolution output, predictable progress and cancellation, responsive editing, and bounded working memory. Set per-format throughput targets after real-device data. |

### Background user jobs

iOS/iPadOS 26 provides `BGContinuedProcessingTask` for user-initiated work that may continue after backgrounding. Evaluate it for explicitly started large batch exports or transfers, register the required identifiers, report progress and cancellation, and connect expiration to the existing `ExportJob` ownership. The system can interrupt or decline work. GPU continuation requires the background GPU capability and a runtime resource check. Prefer foreground completion when unsupported, and retain durable job state where a safe retry is possible. [Apple: Performing long-running tasks on iOS and iPadOS](https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados)

Persist a resumable job descriptor (stable asset IDs, edit revisions/Look identities, options, completed item receipts, output naming and, where applicable, staged-file or access information). Check that a selected external destination is still accessible before resuming. Commit each finished file before acknowledging delivery. Reconcile ambiguous Photos delivery using a safe receipt or request user action to avoid duplicates. Clean partial outputs and show per-item results. Keep share-sheet files valid until the destination consumes them. Optional background support must never be needed to make an already acknowledged edit durable.

## 6. Feature delivery matrix

The proposed mobile 1.0 is a complete import → edit → export editor on both devices. The foundation alpha deliberately validates one vertical workflow before exposing the full feature set. The table distinguishes interaction work required for a polished launch from functionality requiring a further product/engineering milestone.

| Capability | Mobile 1.0 (iPhone + iPad) | Follow-on |
| --- | --- | --- |
| Library | Photos/Files import, multiple selection, folders/card import through Files, duplicate handling, grid, ratings/picks/rejects, filters/facets and Info, trash/restore, sample library, library transfer | Additional management/organization features as justified by user workflows |
| Global editing | RAW and supported stills, Develop, Light, Color, curves, HSL, grading, Effects/Detail, crop/rotate, content-aware Auto | New edit capabilities shared with Mac |
| Looks | Bundled Looks, `.cube` import, apply, preview, intensity, save and organize, subject to qualification of mobile resource budget | Derive from RAW/JPG pair workflow if its source-selection and performance work is still outstanding |
| Local adjustments | Brush/erase, linear/radial and qualified semantic/range masks, overlay and adjustment controls, with native Pencil input on supported iPad | Further Pencil shortcuts, hover enhancements and precision refinements |
| Retouch | Existing Heal/Clone and brush source selection. Ship automatic dust suggestions once qualified within device budgets | More advanced retouch tooling under the existing product scope |
| Review/history | Before/after and adaptive side-by-side, histogram/metadata, copy/paste edits, undo/redo, durable history, named snapshots and virtual copies | Additional review windows and external-display workspace |
| Delivery | JPEG, HEIF, TIFF and PNG where validated, single/batch export, existing sharpening and metadata controls, Files/Photos/share, original-plus-settings bundle | Expanded export options and external editing integrations where useful |
| Continuity | Universal purchase, explicit verified package transfer including edit history, and fully offline local work | CloudKit sync, optimized storage, Handoff/deep links when the referenced asset is available on both devices |
| iPad | Responsive sidebar/canvas/inspector, touch, Pencil, keyboard, trackpad, system window resizing and multitasking | Multiple independent editing windows after per-asset session arbitration is qualified |

Edits made by a Mac containing any deferred control still have to decode, render and survive a mobile save and a return to Mac. Commit to a published supported-device and feature matrix before external TestFlight. If a render stage cannot be faithfully supported on a device, determine a safe supported behavior and communicate its limitation before enabling edits/export for those documents. Prioritize finishing existing workflow capabilities ahead of platform-specific feature expansion.

## 7. Phased implementation and acceptance criteria

Each phase is a prospective group of DispatchGraph issues. File the issues and dependencies after approving the scope, then promote this proposal to `.context/plans/`. Implement in small, reviewable changes to shared code with Mac regression coverage. Phase numbers describe dependency order and release gates, and can be refined after the feasibility measurements.

### Phase 0 — product decisions and technical feasibility (go/no-go)

**Work:** Confirm universal purchase eligibility, deployment floor and compatible device matrix. Design compact and regular-width navigation/editor prototypes in native SwiftUI. Audit the complete source and test tree for AppKit/macOS-only imports, implicit APIs, platform-specific linker settings and filesystem/process capabilities. Compile representative shared render and storage code against the iOS 26 minimum. Build a throwaway iOS harness to develop RAW → display Metal frame → export, and exercise package transaction/recovery, Photos original retrieval, and Files package transfer on physical devices. Measure low-tier iPhone, mainstream iPhone, non-M iPad, and M-series iPad workloads, including memory/thermal behavior and GPU background support. Inventory required privacy reasons and SDK capabilities.

**Exit:** Document the API compatibility ledger with an owner and resolution for each blocking API, viable package/lease policy and transfer format, original-fidelity import results, color/render parity observations, task-execution limits, device support and measured budget proposal. Review native design prototypes in portrait, landscape, and narrow/wide iPad windows. Confirm launch scope and sync milestone. No unsupported foundational dependency remains unexplained.

### Phase 1 — portable application and build foundation

**Depends on:** Phase 0. Create a native SwiftUI `KromoraMobile` packaging target and scheme with iPhone/iPad destinations, platform-specific xcconfigs/entitlements/Info.plist, icons, resources and Swift package import. Add iOS support in SwiftPM. Separate Mac platform files/services from shared domain, stores and coordinator logic incrementally. Make common image and thumbnail types platform-independent. Build mobile launch and lifecycle owners against the shared package. Establish tests on simulator and physical device, plus packaging and architectural invariants for both targets.

**Exit:** Mac development and production build remain healthy. iOS builds for generic device and simulator, and runs a native shell on both devices. Common fixtures decode identically across platforms. No duplicate renderer, persistence queue, or durable model appears. Swift 6 compiles without diagnostics and the Mac packaging verifier still passes.

### Phase 2 — library and durable mobile lifecycle

**Depends on:** Phase 1. Implement container storage, local package creation/opening, writer-liveness and suspend/recovery policies, durable edit checkpoints and launch restoration. Adapt the packed thumbnails and index for mobile budgets. Build adaptive Library navigation, accessible culling/selection/filtering, native Photos original and Files import, progress/error review, package trash/restore, and verified portable transfer/import on Mac and mobile. Keep file-stage and resource ownership explicit.

**Exit:** Import representative RAWs and standard images from Photos/Files/card, browse a substantial library, cull and reopen reliably. Original checksums and IDs match, with no silent conversion or duplicate import. Real-device termination and expired-lease scenarios recover acknowledged work consistently. Mac ↔ iOS transfer preserves required package content. Insufficient space, provider failure and newer-schema libraries fail safely. Navigation remains responsive during import.

### Phase 3 — vertical editor and export (internal alpha)

**Depends on:** Phases 1–2. Integrate the shared `RenderEngine`, mobile Metal canvas, revision/freshness and resource scheduling policies. Implement photo review, interactive canvas gestures, Develop/Light/Color basics, Auto, crop/rotation, Look selection, undo/redo and durable edits. Provide native export options and Files/Photos/share delivery for a single image.

**Exit:** A user can import → cull → RAW edit → undo/redo → switch asset → background/relaunch → compare → export on both iPhone and iPad. Canonical snapshots and rendered output agree with Mac within agreed codec/RAW tolerances. Retain current edits through rotation and window resize. Meet the measured interaction and memory targets on the approved device floor. Distribute signed internal TestFlight builds when this gate passes.

### Phase 4 — full editing and native iPad workflows

**Depends on:** Phase 3. Add remaining global controls, curves, scope/Info, custom Looks and the editing history workflows. Implement local masks and retouch using touch and Pencil input, numeric alternatives, overlays and the shared source-coordinate geometry. Add adaptive comparison, iPad inspector/filmstrip, keyboard shortcuts, focus, trackpad and drag/drop, and macOS-compatible document/Look copy interchange. Build batch export, sharpening/metadata controls, original-plus-settings transfer, restartable job ledger and qualified background processing.

**Exit:** All committed 1.0 capabilities work on both mobile form factors with appropriate UI. Mask and retouch fixtures match orientation/crop/zoom behavior across devices. All exported formats have been reopened and validated. Pencil has accurate real samples, bounded latency and correct undo. Keyboard and touch actions target the intended asset. Exports and imports are cancellable and withstand interruptions. Deferred capabilities have explicit support/round-trip tests.

### Phase 5 — release qualification and universal App Store launch

**Depends on:** Phases 2–4. Complete accessibility and native design review, localization-ready strings and units, onboarding, in-app storage and recovery guidance, App Store configuration, permission prompts, privacy manifests, release packaging and device qualification. Test the same signed builds distributed through TestFlight on real iPhone, iPad, and Mac. Include existing Kromora users transferring a library with ongoing edits. Resolve release-blocking findings before submission.

**Exit:** No known data-loss, wrong-asset, render-corruption, privacy or crash blockers. All supported device tiers pass critical workflows, resource and accessibility gates. Both platform builds pass signing/package checks and App Store Connect validation. The listing clearly explains iPhone/iPad support, universal purchase, library portability, supported RAW workflows, and whether sync is available.

### Phase 6 — optional CloudKit sync and additional iPad windows

**Depends on:** Stable device-local editing and transfer in Phases 2–5, and approved sync product/architecture decisions. Revisit the CloudKit proposal to incorporate mobile lifecycle, media/storage policy and on-demand availability. Deliver metadata, edits and originals replication with conflict-safe recovery. Add additional iPad windows with one shared library/session owner, per-scene navigation/selection, active-asset editing arbitration and consistent undo/persistence semantics. Qualify Handoff and Spotlight only when they resolve stable asset identities and enforce library access.

**Exit:** Simultaneous edits, offline edits, deletion, account change, restore and media interruptions converge under the sync contract. Multiple windows cannot create competing package writers or overwrite the latest active document. Each window correctly restores its own UI while shared durable state stays coherent.

## 8. Testing and release qualification

Reuse the existing Mac test strategy from [Testing](../../docs/operations/testing.md) and [CLAUDE.md](../../CLAUDE.md), including affected-suite iteration and the appropriate CI gates. Add mobile coverage as part of implementation and preserve deterministic tests wherever possible. Separate simulator correctness from on-device performance and GPU/Photos/Files validation.

| Test layer | Coverage and gate |
| --- | --- |
| Common deterministic suites | Value codecs and unknown fields, document/render identities, orientation and transforms, import deduplication, naming, edit history/undo, masking math, culling/selection, index, lease, transactions and fault injection. Build/run on Mac and on a selected iOS simulator through Xcode. |
| Cross-platform package fixtures | Construct a library with all adjustment families, metadata, embedded Looks, named snapshots, virtual copies and trash. Import, edit one field and export on iPhone/iPad/Mac. Compare original hashes, IDs, revisions, unknown fields and expected edit semantics. Confirm a Mac can reopen the transferred result. |
| Rendering | Shared reference fixtures with actual supported RAWs, ProRAW DNG, JPEG, HEIF, TIFF, orientation tags, wide-gamut samples, masks, retouch and crop. Compare full-resolution output dimensions, tags, alpha, geometry, and color/perceptual error. Use measured tolerances for OS decoder/codec differences with documented exception review. Test stale-frame rejection and export/preview parity. |
| Lifecycle/storage | Real-device and deterministic fault injection around edit acknowledgement, journal rename, lease expiry, suspension, termination, restore, disk-full, file-provider removal, protected data, permission revocation, memory warnings, app update and resume. No acknowledged data loss or surprise deletion. |
| UI and accessibility | XCUITest critical flows in compact and regular layouts, rotations, narrow/tall iPad windows, split-window use, search/selection, undo, error and retry states. Audit VoiceOver reading order and adjustable actions, Full Keyboard Access, Switch Control, large Dynamic Type, contrast, reduced motion/transparency, and right-to-left layout. |
| Physical-device interaction | Touch gesture arbitration, Pencil real/estimated touch behavior, hover where present, trackpad and keyboard focus, effective display scale/color, GPU memory pressure, low power/thermal conditions, background job expiration, iCloud Photos and external storage. |
| Packaging | Build Release for generic iOS device, iPhone/iPad simulators and generic macOS device. Archive and validate each platform as a release gate. Check bundle ID, device family, deployment target, signing, resource bundles/Looks, UTI, usage descriptions, privacy manifest, icon and supported orientations. |

Initial on-device matrix (select actual hardware from the supported OS list in Phase 0): oldest supported or lowest measured memory iPhone, typical current iPhone, high-refresh/high-resolution Pro iPhone, compact iPad, entry non-M iPad and M-series iPad Pro with Pencil and keyboard/trackpad. Also retain current Apple Silicon Mac qualification. Test minimum OS 26 and current shipping OS, including relevant SDK/decoder differences. Exercise low-storage, offline, locked/backgrounded, high temperature and battery-constrained sessions. Treat Simulator as a functional UI and contract check. Qualify RAW support, GPU results, resource budgets, input latency, Photos/File Providers and background behavior on actual devices.

## 9. Packaging, privacy and App Store preparation

- Keep the native Mac target's synchronized `Kromora/` folder as its packaging inputs. Add a separate synchronized folder for mobile launcher, assets, plist, privacy manifest and mobile entitlements. Reuse shared resources and version/identity configuration where appropriate. Isolate Mac-specific architectures, App Sandbox settings, principal class, Pictures entitlements and verification overrides. Keep a separate iOS signing and capability verification script. Configure the `KromoraMobile` target for iPhone and iPad, native scene lifecycle, supported orientations, and correct icon appearances using current Apple asset tooling. Validate the actual archived app and resource bundle contents for both targets. See [Packaging](../../docs/operations/packaging.md).
- Audit shared and mobile code for required-reason API categories (including preferences and relevant filesystem attributes) and put accurate approved reasons in the mobile `PrivacyInfo.xcprivacy`. Include actual data collection and tracking declarations and verify the bundled privacy report. Configure Photos read/add usage descriptions for the features used. Use opt-in permission requests when the action requires access. Confer no additional network, iCloud, extension, or background capabilities until the corresponding feature and signing configuration require them. [Apple: Privacy manifests](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files), [Required-reason APIs](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api)
- Register the additional iOS platform on the existing record, matching bundle ID, and maintain a platform-specific release checklist. Choose a consistent version/build strategy compatible with separate platform builds. Confirm price, universal purchase implications, and any future StoreKit entitlement policy with the release owner. Test iPhone+iPad install, Mac purchase entitlement as applicable, and platform-specific TestFlight groups. [Apple: Universal purchase](https://developer.apple.com/help/glossary/universal-purchase)
- Prepare iPhone and iPad screenshots, descriptions, privacy answers, accessibility information where supported, review walkthrough, and representative starter photos. Verify all visible data and permissions claims against the signed build. Update the public [App Store submission guide](../../docs/operations/app-store-submission.md) when the mobile platform ships.

## 10. Risks, decisions and research backlog

| Risk or decision | Phase and resolution |
| --- | --- |
| Mac-specific code leaks into shared models or tests | Phase 0 inventory and Phase 1 extraction with a dual-platform compilation gate. Choose narrow adapter boundaries and keep internal APIs. |
| RAW decoder or Metal/Vision differences on iOS hardware | Phase 0 API/format/device matrix, with real RAWs and ProRAW. Define minimum supported capabilities and documented per-source behavior. Test cross-device document and color/geometry parity all the way to exported files. |
| Files provider cannot guarantee package-directory transfer semantics | Phase 0 file-provider spike. Use app-local active storage, secure coordinated staging, checksums, and potentially a verified archive transport. |
| App suspension expires a writer lease or interrupts a commit | Phase 2 conservative ownership proof, durable checkpoints, fault injection and physical termination tests. Any loss of writer ownership stops mutation. |
| Large RAW batches, virtual copies and caches outrun available storage | Phases 2–4 space estimates, bounded file-backed pipelines, cleanable caches, transparent space use and recovery/retry. |
| GPU texture memory, thermal throttling or retained sessions trigger termination | Phase 0 budgets and Phase 3–4 adaptive scheduler and on-device memory/performance gates. Reduce previews and speculative work as needed. |
| Extra iPad scenes race writes or interfere with focus | Single writable workspace in 1.0. Qualify scene ownership and per-asset arbitration in Phase 6. |
| Universal purchase is irreversible after approval of multiple platform versions | Phase 0 review of the current App Store record, bundle ID and business decision. Phase 5 release owner approves the addition before submission. |
| Users expect the same library to appear on all devices | Provide reliable explicit transfer in 1.0, explain local copies, and qualify CloudKit before promising continuous sync. Confirm whether commercial launch should wait for sync at Phase 0. |
| Compact UI obscures precision or accessibility | Early interactive design reviews on actual phones and iPads, access to numeric values and alternate controls, and formal accessibility and window-resizing acceptance. |

Open decisions to close during Phase 0: whether cloud sync is needed for the first public universal release, which lowest-memory device tier meets the complete editing workflow, the exact library transfer container and backup policy, the initial mobile Look/retouch feature qualification, and whether simultaneous iPad editing windows warrant moving forward in scope. Record decisions and issue dependencies before implementation so release claims remain aligned with what has been demonstrated.

## 11. Project documentation to update as phases ship

- `CLAUDE.md` and `AGENTS.md`: shared supported-platform, build, concurrency, packaging and test instructions. Retain their single canonical source arrangement.
- `README.md` and `docs/README.md`: product platform and behavior, supported hardware, development instructions and working-note status.
- `docs/architecture/application.md`, `engineering.md`, `storage.md`, `package-format.md` and `editor-sessions.md`: actual shared/platform ownership, device storage, lease and lifecycle policies, documented compatibility and measured budgets.
- `docs/product/`: touch, keyboard/Pencil behavior, onboarding, editing and interchange contracts where changed.
- `docs/operations/`: iOS build/signing, privacy, TestFlight, real-device qualification and App Store acceptance and submission.
- `docs/research/`: dated mobile feasibility and performance evidence with repeatable methods, fixture characteristics and named hardware.

## 12. References

Primary project references are [application architecture](../../docs/architecture/application.md), [engineering guide](../../docs/architecture/engineering.md), [storage policy](../../docs/architecture/storage.md), [package format](../../docs/architecture/package-format.md), [editor session retention](../../docs/architecture/editor-sessions.md), [macOS packaging](../../docs/operations/packaging.md), and the [iCloud sync proposal](2026-10-03-icloud-sync-plan.md). Apple developer and Human Interface Guidelines references are linked alongside the relevant proposed decisions and were reviewed for this proposal. Phase 0 must verify the exact API availability, SDK behavior, and signing requirements against the deployment targets and physical-device matrix.
