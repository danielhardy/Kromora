# Native mobile editor design — P0-08 (KRMA-1292)

## Scope and conclusion

An isolated native SwiftUI/UIKit app in [Prototypes/MobileEditor](../../Prototypes/MobileEditor) exercises the adaptive workflow with six existing synthetic photo-intelligence fixtures. The design is feasible on the iOS/iPadOS 26 floor with Swift 6 and Apple frameworks. The recommendation is to carry the navigation values, adaptive layout rules, precision-control transaction semantics, normalized viewport and input policy into the shared application incrementally. The existing macOS release target and package are untouched.

Research base: `67bb287390ee89cf1d1e845a9cbceade5b2e2bd1` (KRMA-1291). The tested prototype source is part of this issue's change set; the handoff records the commit. The approved roadmap is `.context/plans/2026-12-17-ios-ipados-universal-app-plan.md`, sections 1–11 (available in the main checkout when pickup omitted it). P0-08 establishes UI and input feasibility; the full product capabilities remain assigned to phases 1–4.

The prototype has a separate bundle ID, one native iPhone/iPad target and an unsigned simulator/device build. Its generated scene manifest permits mock scenes with independent in-memory state; P1-06 must enforce the product’s single writable workspace. It has no package writer, decoder, GPU renderer, permissions, accounts or external services. A white/black overlay visually approximates exposure changes on the fixture; brush samples are displayed as colored points/paths. This is interaction evidence only. The production app must display shared-engine output and use the actual `EditDocument` and mask/retouch recipes.

## Run the prototype

From the project root, with Xcode 27+ and an installed iOS 26+ runtime:

```sh
open Prototypes/MobileEditor/MobileEditor.xcodeproj
```

Select the **MobileEditor** scheme and an iPhone or iPad simulator. Build and run. The project references the existing JPEG resources at `Tests/KromoraKitTests/Resources/PhotoIntelligence/` directly, including their provenance manifest. No fixture acquisition, signing or Apple account is needed.

- In Library, select a category or enter a search, then tap a thumbnail. Review has a stable snapshot of the filtered ordering. Tap arrows or swipe across the fit photo to move through it; tap **Edit** to enter the inspector.
- In Edit, use Light's slider, plus/minus, Reset or tap the EV readout to enter a number. Undo and redo are available in the toolbar. Open the Mask tool and switch drawing input; try a single-finger stroke and two-finger pinch. The Add center sample button offers an accessible non-spatial sample operation. The overlay appears only on the edited photo.
- Double-tap to inspect, drag to pan when zoomed, pinch around the centroid, or use the zoom button. Use the labelled Original/Edited and Side by side controls on the canvas bar, or choose a mode in the toolbar menu. The inspector button hides/shows controls and the canvas keeps its normalized center.
- Rotate the simulator. On iPad, choose **Narrow preview** from the Library toolbar or photo menu and return with **Roomy preview**. This constrains the content to 390 pt in the same live scene, exercising the same geometry-driven layout branch that a narrower proposed width does. The surrounding system navigation retains the actual iPad window size. For genuine window geometry, resize the running app via iPadOS window controls where available.
- Return through Review to Library. The last selected photo remains selected and the grid scrolls to it. Reopening the same photo restores the resident prototype edit.

### Reproducible commands

```sh
project=Prototypes/MobileEditor/MobileEditor.xcodeproj
xcodebuild -project "$project" -scheme MobileEditor \
  -destination 'generic/platform=iOS' -configuration Release \
  -derivedDataPath build/mobile-editor-device build CODE_SIGNING_ALLOWED=NO
xcrun simctl list devices available
# The tested simulator IDs are listed here; substitute installed devices on other hosts.
phone_id=3F2BB72F-97A8-4B27-B415-C7BC094A56BB
pad_id=DD9B71C5-321F-4336-9FAE-ED3038D8C118
xcodebuild -project "$project" -scheme MobileEditor \
  -destination "platform=iOS Simulator,id=$phone_id" \
  -derivedDataPath build/mobile-editor-phone \
  -resultBundlePath build/mobile-editor-phone/phone.xcresult \
  -parallel-testing-enabled NO test CODE_SIGNING_ALLOWED=NO
xcodebuild -project "$project" -scheme MobileEditor \
  -destination "platform=iOS Simulator,id=$pad_id" \
  -derivedDataPath build/mobile-editor-pad \
  -resultBundlePath build/mobile-editor-pad/pad.xcresult \
  -parallel-testing-enabled NO test CODE_SIGNING_ALLOWED=NO
xcrun xcresulttool export attachments \
  --path build/mobile-editor-phone/phone.xcresult \
  --output-path build/mobile-editor-phone/attachments --filter '*.png'
scripts/check-swift-format.sh
```

Use a fresh result bundle path for each run. The UI tests use `-fresh-workspace` to start with a predictable Library and `-UIPreferredContentSizeCategoryName UICTContentSizeCategoryAccessibilityXXXL` for maximum accessibility text size. The deterministic state tests compile the same source file used by the app into the test runner. If rerunning a changed unsigned test bundle on an existing simulator unexpectedly executes earlier tests, uninstall only this prototype and its test runner (`com.last8.kromora.mobile-editor-prototype`, `com.last8.kromora.mobile-editor-prototype.uitests.xctrunner`) before rebuilding; use a fresh derived-data directory. This resolved an observed stale test-runner iteration.

## Adaptive information architecture

| Available workspace | Library | Review | Edit |
| --- | --- | --- | --- |
| Compact width / portrait phone | Native search, category menu, adaptive grid | Full canvas, explicit previous/next, Edit | Vertical canvas and scrollable bottom tool/adjustment panel, hide controls for inspection |
| Wide and short phone | Grid uses additional columns | Fit photo and navigation | Canvas with trailing scrollable controls; landscape gives space for synchronized side-by-side Compare |
| Roomy iPad | Leading library facet list, responsive grid | Large canvas and review actions | Center canvas, trailing 310 pt inspector, toolbar and collapse control |
| Narrow iPad window | Same compact grid, category menu | Same review actions | Same compact bottom controls; no dependence on device idiom for content layout |
| Accessibility text size | Larger one-column cells at narrow widths, category menu | VoiceOver-labelled photo and buttons | Scroll controls and menu tool selector; preserve numeric entry and hide/reveal controls |

The prototype uses one `NavigationStack` rooted at Library, with a width-adaptive facet list. Start from the actual available safe-area size. A leading list needs at least 760 pt, and a roomy inspector needs at least 760 × 420 pt at standard text sizes; a shorter, landscape-like area (at least 620 pt wide and width greater than 1.5 × height) also admits trailing controls. The bottom panel takes at most 48% of the content height at standard type, with tool-specific preferred heights, and 58% at accessibility sizes. These are provisional breakpoints for the prototype, to be tuned against the real inspector, safe-area insets and hardware. The iPad-only preview action is a research control.

For P1-06/P2-06 use native `NavigationSplitView` for the adaptive library if its collapsed selection can share the same path/IDs and retain the grid anchor. Keep the Review/Edit stages in one path and allow the leading sidebar to disappear during focused editing. Later add an optional filmstrip and concurrent grid/review on genuinely roomy windows. Native navigation/toolbars, icon labels, materials, system colors, search and sheets support the iOS design language without recreating desktop panes.

### Ownership and restoration

- The scene owns the stable selected asset ID, filter/search, ordered review IDs, current navigation stage, active tool, compare mode, inspector visibility and viewport. A layout change only changes placement/geometry.
- The prototype keeps the sample edits and their undo/redo histories keyed by asset ID. Exposure starts a transaction at slider begin, applies live values, and records one undo at gesture end if changed. Numeric commit, step and reset each record one operation. Cancelled numeric entry changes nothing.
- `SceneStorage` carries selected ID, category/search and stage; validated IDs reconstruct the path. The deterministic restore test covers the reconstruction. The grid uses the selected ID as a scroll anchor on return. Exact fractional scroll offset, cross-process edit/checkpoint restoration and real asset deletion/filter mutations remain implementation work.
- In production, scope restoration to the active **package instance** after successful open. Reconcile the last ID against existing assets and visible ordering; retain durable revisions in the package and keep transient layout/gesture state in the scene. Source switches and pending edits must use the existing coordinators. Finish an open adjustment transaction and cancel unfinished brush previews when the scene becomes inactive. Do not reset the session as a side effect of view replacement.

### Precision controls

The Light spike uses the existing exposure range of −5…+5 EV (see `Sources/KromoraKit/Models/LightAdjustments.swift`), with 0 as neutral and 0.01 EV touch/numeric steps corresponding to the existing two-decimal readout. Expose a native `Slider`, a labelled value button, direct locale-aware numeric entry with range validation, explicit increment/decrement and reset. Accessibility value includes the unit. Native touch and keyboard routes converge on the same mutation and undo operations. An editing control should never change the active asset.

P3-06 should extract common validated control descriptors, range/units, formatting and transaction semantics. Other tools should adopt the same approach for temperature, tint, straighten, curve points and local adjustments. Curves/crop need expanded surfaces and accessible numeric alternatives. Add Auto, Looks, crop, history and export as the corresponding workflows arrive, using the same command catalog and revision semantics.

### Canvas and input arbitration

| Context | Direct touch | Pencil | Pointer / keyboard |
| --- | --- | --- | --- |
| Fit Review | Horizontal drag moves within frozen filtered ordering | No paint | Prev/next buttons or arrows; Edit with E |
| Zoomed Review or Light | Drag pans; double-tap fits/inspects (the shipped editor now toggles full screen instead, KRMA-1506); pinch scales about centroid | No paint | Pointer drag/scroll pans when zoomed; visible zoom/compare controls |
| Mask, Pencil-only | One finger pans when zoomed; two-finger pinch navigates | One Pencil contact paints | Pointer never paints; scroll pans when zoomed |
| Mask, Finger + Pencil | One finger paints, second touch cancels unfinished stroke; two fingers navigate; visible zoom button | Pencil paints | Pointer never paints; numeric/accessible alternative |
| Original or side-by-side | Inspect or navigate according to stage/zoom | Painting disabled | V toggles comparison; Command-backslash toggles original; both visible canvas controls |
| Numeric sheet | System text field owns entry | System editing | Editor shortcuts are gated; text-field commands stay native |

Use a UIKit input bridge on the real mobile Metal view. Separate touch types via `UITouch.type` and `allowedTouchTypes`. Real/coalesced positions are converted from drawable geometry into oriented, normalized source coordinates and accumulated; predicted positions replace the provisional overlay and never enter a finalized recipe. Cancel provisional drawing on additional canvas contacts, layout changes, scene interruptions or asset/mode changes. A two-finger pan and pinch can recognize together; while the pinch is active it carries both centroid translation and scale, so pan must not apply the translation a second time.

A simulated pointer scroll initially left the viewport center unchanged. Applying pan translation on begin, change and end, and checking both pointer drag and diagonal scroll, produced measurable center changes with no asset switch. Physical scroll-wheel and trackpad behavior still needs B5-05 evidence.

The **iOS 26 full-content pop recognizer competed with the canvas** in a simulator test: a leading-to-trailing middle-of-photo drag unexpectedly left Edit. The spike locates the owning navigation controller and disables its public `interactiveContentPopGestureRecognizer` for its photo stack, preserving the system leading-edge gesture and visible Back button. Apple documents [interactiveContentPopGestureRecognizer](https://developer.apple.com/documentation/uikit/uinavigationcontroller/interactivecontentpopgesturerecognizer). In the integrated shell own this setting explicitly at the navigation boundary and restore it for screens that do not reserve content drags. Verify swipe arbitration in both review directions and all canvas tools, including RTL leading-edge behavior.

The viewport stores zoom relative to fit and a source-normalized center. Pinch computes the source point under the previous centroid, then solves the new center to keep that point beneath the new centroid. Resize re-evaluates fit scale and preserves the source center; clamp at bounds, reset to centered fit when scale reaches 1. Side-by-side uses a common viewport for both panels. The prototype clamps the center to source bounds; production needs crop/rotation transforms, tighter visible-region pan limits, and frame identity fences (P3-03/P3-05). A split handle is optional and should only be added if it can coexist with brush and pan sessions.

Default finger drawing on iPhone and Pencil-only on iPad in the spike. Make the latter a visible preference, especially for iPad owners without Pencil. A future per-tool brush can record pressure and estimate updates where supported. P4-05 must qualify coalescing, source transforms, prediction replacement, gesture exclusivity, pressure and interruption against the actual sample contract. Add crop handles, curves, white-balance loupe and retouch routing on that shared geometry boundary.

### Accessibility and interaction prerequisites

Use readable native labels, selected traits, exposure values/units, explicit zoom, compare and browse alternatives. The canvas exposes an adjustable accessibility element for zoom with the current normalized center in its value, and an explicit fit/inspect button. The prototype uses native keyboard shortcuts on visible review/control buttons, a focused Review canvas for arrow navigation, pointer hover/click on photo cells and a separate scroll recognizer. Initial simulator accessory testing exposed an unreliable return-arrow shortcut after changing selection, and a compare action declared inside a closed menu that did not run from its shortcut. A focused Review canvas and visible compare command buttons resolved both. Gate commands by active stage, tool, focus and sheet. Complete additive/range selection, pointer drag/drop, command discovery, keyboard focus ownership and accessible local-mask geometry under P4-10/P4-14. Preserve standard system text entry, switch access, contrast and motion settings. The prototype adds no custom motion or translucent photo treatment.

## Simulator and SDK evidence

Host macOS 27.2.1 (26B131), arm64, Xcode 27.2 (27B52), Apple Swift 6.4.2, iPhoneOS and iPhoneSimulator SDK 27.2, minimum deployment 26.0, Swift 6 mode with warnings as errors. Simulator runtimes used iOS/iPadOS 26.5 (23F77). The target compiles for arm64. Xcode's AppIntents metadata tool reports no AppIntents dependency; it is unrelated to Swift diagnostics.


### Observed final results (2026-12-20 local time)

| Check | Result |
| --- | --- |
| Generic iOS device Release build, signing disabled | Exit 0. Arm64 Mach-O binary, minimum OS 26.0, separate prototype bundle ID, device families 1 and 2, portrait and both landscape orientations (plus iPad upside-down). |
| iPhone 17 Pro, iOS 26.5 | Exit 0. Six passed, one expected skip (iPad-only pointer/keyboard test), zero failures. |
| iPad Pro 13-inch (M5), iPadOS 26.5 | Exit 0. Seven passed, zero failures/skips. |
| Repository Swift formatting | Exit 0, five new Swift files checked. |
| Project syntax and whitespace | `plutil -lint` and `git diff --check` exit 0. The Mac source, SwiftPM manifest and production Xcode project were untouched, so verification used the isolated prototype suite. |

The final simulator commands ran with separate derived-data directories and result bundles with the `-verified` suffix. [Verification manifest](evidence/mobile-editor-krma-1292/verification.json) records the exact tested source hashes, destinations, individual XCTest results and original screen-attachment hashes. Each image below is a final-run simulator capture, rotated to the displayed orientation where necessary and resized to a maximum of 1400 px before JPEG encoding.

| Evidence | Captures / observations |
| --- | --- |
| Phone compact portrait | [Library](evidence/mobile-editor-krma-1292/phone-library.jpg), [Review](evidence/mobile-editor-krma-1292/phone-review.jpg), [Edit](evidence/mobile-editor-krma-1292/phone-edit-portrait.jpg). Grid selection and both review swipe directions worked. Numeric application to 1.25 EV, increment to 1.26 EV, undo and redo passed. |
| Phone landscape and comparison | [Edit](evidence/mobile-editor-krma-1292/phone-edit-landscape.jpg), [Compare](evidence/mobile-editor-krma-1292/phone-compare-landscape.jpg). Rotation retained asset, value and 200% zoom/center. Compare displayed synchronized panels and retained the same state when returning to single image. |
| Brush and gesture arbitration | [Phone Mask](evidence/mobile-editor-krma-1292/phone-mask.jpg). Pencil-only rejected simulated one-finger drawing; Finger + Pencil committed one stroke; pinch changed zoom without adding a stroke; undo and Add center sample worked. Reopening from Library retained the resident stroke and selected cell. |
| Roomy iPad | [Library](evidence/mobile-editor-krma-1292/pad-library.jpg), [portrait Edit](evidence/mobile-editor-krma-1292/pad-edit-portrait.jpg), [landscape Edit](evidence/mobile-editor-krma-1292/pad-edit-landscape.jpg), [Compare](evidence/mobile-editor-krma-1292/pad-compare-landscape.jpg). Native leading facet list and trailing inspector adapted to the available width. |
| iPad narrow content preview | [Narrow Edit](evidence/mobile-editor-krma-1292/pad-narrow.jpg). The same scene's canvas went from greater than 400 pt wide to at most 400 pt, then back. Selection, 1.26 EV and the normalized viewport were retained. The test exercises an in-app width constraint; actual OS window-manager resizing remains a B5-05 check. |
| Accessibility type size | [Phone maximum-size Edit](evidence/mobile-editor-krma-1292/phone-large-type-edit.jpg), [phone numeric entry](evidence/mobile-editor-krma-1292/phone-large-type-numeric.jpg), [iPad maximum-size Edit](evidence/mobile-editor-krma-1292/pad-large-type-edit.jpg). Automated AX queries found the labelled exposure button with EV value and reachable numeric sheet. At maximum size the phone's native compact navigation title and search prompt have limited visible space; retain the asset name in the canvas accessibility label and tune the production toolbar. |
| iPad accessory routes | [Pointer/keyboard Edit](evidence/mobile-editor-krma-1292/pad-pointer-keyboard.jpg). Simulated hover/click, review arrows, E, Command-Z, Shift-Command-Z, V and Command-backslash passed. Pointer double-click set 200% inspection zoom; pointer click-drag and synthesized scroll changed the accessibility-reported normalized center without switching assets. Typing in the numeric field and cancelling preserved compare and edit state. |

Four deterministic tests per simulator covered filtered-order restoration and per-asset edit isolation, numeric clamping/quantization and grouped undo, centroid pinch and resize/pan math, Pencil/direct/pointer drawing policy and prediction replacement/cancellation. The state tests supply evidence for the sample policy where actual Pencil delivery is unavailable. The two UI tests on both simulators covered portrait, landscape, compare, grid return and accessibility text size; the accessory test ran on iPad.

These are functional SDK/simulator observations. Real Pencil samples, VoiceOver speech and focus traversal, hardware scrolling/latency, color fidelity, complete production controls and durable library checkpoint behavior are open qualification/implementation work. The checklist assigns these to the appropriate later phase.

## Implementation handoff and open limitations

| Consumer | Required prerequisite / deliverable from this research |
| --- | --- |
| P1-06 (KRMA-1310) native target and shell | Native SwiftUI scene, stable navigation state, measured-width layout, scene lifecycle and one writable workspace policy |
| P2-06 (KRMA-1325) Library | Apply adaptive grid/facet presentation to stable package asset IDs, filter ordering, scroll and selection restoration, culling and search |
| P3-03/P3-05 (KRMA-1318/KRMA-1336) canvas and review | Use shared Metal drawing, source/revision/display identity and normalized viewport math; explicit content-pop arbitration and viewport restoration; preserve native edge navigation |
| P3-06/P3-07 (KRMA-1338/KRMA-1339) precision and crop | Reuse validated control descriptors and edit transactions; numeric/adjustable actions, preview coalescing, normalized geometry and Done/Cancel |
| P4-05 (KRMA-1353) local input | Native sample/coalescing bridge and prediction lifecycle, pressure where supported, gesture cancellation and image-coordinate transforms; feed real shared recipes |
| P4-10/P4-14 (KRMA-1359/KRMA-1369) accessory and accessibility integration | Shared command catalog/focus, pointer actions, multiple selection, drag/drop; automated labels, adaptive sizing and accessibility audit across all delivered tools |
| P0-11 (KRMA-1297) and B5-05 (KRMA-1376) | Reproducible simulator matrix and the hardware qualification protocol below |

Open work for production: full control set, actual library/filtered-order and durable package integration, loading/error states, precise crop/mask/retouch math, synchronized frame tags, real pointer modifier selection and delivery workflows. This spike shows interaction routes and native view placement with representative Light and Mask controls. It uses fixed local fixtures, a mock exposure overlay, per-asset in-memory histories and no durable write. Actual window-manager resizing, external keyboard/trackpad, Pencil pressure/latency/hover/squeeze, VoiceOver speech/focus, Switch Control and calibrated color judgment require on-device qualification. The corresponding simulator and deterministic evidence is listed above; physical qualification remains B5-05.

## B5-05 physical interaction checklist (KRMA-1376)

Select actual qualified hardware during Phase 5A. At minimum execute on a minimum-tier iPhone and a current Pro iPhone, compact iPad, entry non-M iPad and M-series iPad with a supported Pencil plus keyboard/trackpad or mouse. Record device model, OS/build, app commit and build, Pencil/accessory model, display refresh, text size and accessibility settings, fixture IDs and source dimensions, and the expected/actual result or focused defect ticket for each row. Use iOS/iPadOS 26 and current shipping OS where feasible. Use the integrated signed beta with real RAW/standard photos and durable edits. Record a screenshot or screen recording and relevant trace for defects. Keep each case reproducible.

| Scenario | Procedure and pass condition |
| --- | --- |
| Library focus and restoration | Import representative portrait and landscape fixtures with distinct stable IDs. Filter/search a shoot, scroll off first row, select a photo and review neighbors. Enter Edit, change a value, back twice. Filter, selected ID, scroll anchor and culling remain correct. Reopen, suspend/foreground and relaunch; the acknowledged revision remains available. |
| Orientation / window resize | With zoom/pan offset, edited exposure, active brush tool and both compare modes, rotate phone/iPad in both directions. Resize iPad from full screen to narrow/tall width, through each breakpoint; resize again with keyboard and panel/sheet open. Inspector placement and photo bounds adapt, current asset/tool/revision and normalized focus persist. System controls never obscure required actions. Test safe-area edges and system edge back separately. |
| One-handed phone and large-screen iPad | Start Library → Review → Edit; reach Auto, exposure, WB, Looks, crop, undo and export, collapse/show controls. Use portrait, landscape and narrow iPad; no unreachable primary action or obstructed canvas. Check comfortable tap targets (aim for 44 × 44 pt) and keyboard dismissal. |
| Precision and undo | Drag exposure through neutral and endpoints, nudge one displayed step, enter 1.23 EV, invalid/out-of-range/localized numeric values and cancel. Check preview cadence, exactly one undo per continuous gesture, exact documented quantization, undo/redo, reset, and absence of asset switch. Repeat WB, color, crop, curves and local controls with direct numeric alternatives. |
| Gesture arbitration | At fit, swipe left and right in Review; at inspection zoom the same drag pans only. In Edit, drag horizontally across the canvas, controls and tool selector separately; verify no accidental photo change, full-content pop or stroke. Pinch off-center and translate both fingers; keep the sampled source point under the centroid and cancel unfinished drawing when a second touch arrives. Rotate during gesture, open a sheet, background/re-enter and interrupt via a system gesture; confirm no phantom stroke or acknowledged-edit loss. |
| Actual Pencil samples | On compatible iPad, paint with Pencil in Pencil-only mode while one finger pans; switch to Finger + Pencil and draw with either input. Paint at fit, at multiple zooms and after rotation/crop. Inspect recipe coordinates, real/coalesced sample count and pressure where supported; visual prediction is replaced by real events. Cancel/finalize exactly once, undo/redo, no predictions or wrong-asset points persist. Test palm rejection, disconnection, touch/Pencil handoff and retouch source/target placement. Qualify hover/double-tap/squeeze separately only if shipped and supported by the accessory. |
| Trackpad, mouse and keyboard | Hover and click thumbnail and toolbar controls; click-drag/pan and two-finger scroll on zoomed canvas. Test Shift range / Command additive selection and valid/invalid drop routes in beta. Use arrows in Review, E to Edit, Command-Z/Shift-Command-Z, V and Command-backslash. Hold Command or use the shortcut discovery surface. Focus search, numeric field, slider and sheets and repeat keys; native text editing and slider actions work without unrelated commands or asset changes. |
| Comparing and color viewing | Switch original/edited and synchronized side-by-side at the same crop/zoom/pan. Verify displayed source and revision during rapid selection/edit/resize. On hardware, record brightness, True Tone, Night Shift, color filters, Increase Contrast and SDR fixture tags; inspect with neutral surroundings and a known reference. Repeat with relevant display settings enabled to explain display effects. Validate output color from P3/B5 render qualification independently of subjective appearance. |
| VoiceOver / motor access | Start VoiceOver, traverse Library, selected cell, Review, toolbar, canvas and each inspector. Confirm useful labels, selected state, comparable Original/Edited labels, slider value/unit, adjustable zoom and numeric alternative, focus after Back/resize/sheet dismissal, and no duplicate or inaccessible actions. Test Switch Control, Full Keyboard Access, external keyboard focus, alternative crop/mask coordinate controls and all critical workflows through export. |
| Dynamic Type / appearance / localization | Exercise default, maximum standard and maximum accessibility Dynamic Type (including live changes), both appearances, Increase Contrast, Reduce Motion/Transparency, RTL and longest localized names. Check no clipped essential labels, scrollable inspector/graph/numeric controls, reachable Back/Done/Cancel, and consistent reading order. |
| Interaction performance | Measure on the actual device with representative 48 MP ProRAW and supported camera RAWs, mask/retouch heavy documents and concurrent export. Log input-to-present latency and completed frame cadence, p50/p95, 60 Hz/high-refresh screen configuration, thermal/power state, sample count and dropped frames. Aim at the roadmap 16.7 ms interactive frame budget at 60 Hz; report refinement separately. Route misses to focused implementation issues, preserving source/revision correctness and final export fidelity. |

B5-05 records passed, failed, and unavailable cases against actual hardware. Physical findings that affect launch scope or release qualification remain governed by the roadmap and the appropriate B5 dependency.
