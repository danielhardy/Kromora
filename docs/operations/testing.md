# Testing and profiling

> How-to. Release bar, lanes, and manual checks.

This document is authoritative for the release bar, verification commands, and lane requirements.

## Release bar

The app is ready to release when the ordinary Library → Edit → Export loop is dependable and these
properties hold:

- Imports and exports report partial failures honestly, preserve the user's source files, and leave
  recoverable package state after interrupted operations.
- Edits survive navigation, relaunch, undo/redo, and a quit-and-copy of the package. A corrupt or
  unsupported edit is reported instead of silently replaced with a blank edit.
- Preview and full-resolution export use one ordered rendering pipeline; supported crop, masks,
  Looks, and retouch recipes stay aligned across both.
- Library membership and canonical data live in the package. Indexes, previews, thumbnails, masks,
  and analysis caches are disposable and can be rebuilt.
- The `fast` and `serial` lanes below pass on the supported toolchain. Hardware and licensed-camera
  checks (the `optional` lane) are reported separately when their environment is unavailable; skipped
  work is not described as a pass.
- Distribution follows the signed-app and entitlement process in [`packaging.md`](packaging.md).

Performance numbers in the dated diagnostics below are evidence for their recorded machines and
methods, not universal release claims.

The required checks are deterministic build/test lanes. Hardware, AppKit, RAW, and Instruments
work is opt-in because it needs a logged-in display or licensed local fixtures.

The `xcode-app` CI job runs `scripts/app-store-build.sh` in verify mode to build the Release app
through the Xcode project and verify the resulting app bundle, catching project-reference, asset,
entitlement, Info.plist, and SwiftPM-versus-Xcode issues. It runs on pushes to `main` and manual
workflow dispatches, not on pull requests.

## Photos permission verification

Use the packaged `Kromora` Xcode scheme to verify PhotoKit-backed Photos thumbnails and filenames.
`swift run` launches the SwiftPM executable without the app bundle's `NSPhotoLibraryUsageDescription`
and sandbox configuration, so its PhotosPicker transfer behavior does not verify the shipping app's
PhotoKit authorization path. In the packaged app, grant Photos access when prompted; test denied access
and Limited access through the tile's failure tooltip and retry behavior.

## Required lanes

```sh
scripts/ci-tests.sh warning-gate
swift build
swift test
swift build -c release
scripts/ci-tests.sh fast
scripts/ci-tests.sh serial
scripts/ci-tests.sh identity
git diff --check
dg validate
```

`warning-gate` runs `swift build --build-tests -Xswiftc -warnings-as-errors` over both `KromoraKit`
and `KromoraKitTests`, then scans the build output for Swift source diagnostics
(`path:line:col: warning:`). Both halves are needed: on Xcode 27 / Swift 6.4,
`-warnings-as-errors` promotes ordinary warnings but not diagnostics the compiler downgrades from
errors (the XCTest lifecycle actor-isolation warnings in `PhotosReviewTransferCacheTests` built and
exited 0). The scan matches only compiler source locations, so linker, SDK, and packaging notes
(such as the AppIntents metadata note) cannot trip it, and it runs only after a zero exit, so it can
never mask a failing build. All output stays visible. Because the compiler only reports on files it
recompiles, CI's clean checkout is the authoritative run; a warm local build may skip unchanged files.

`scripts/ci-tests.sh warning-gate-selftest` (also a CI step, and run by `PackageSettingsTests`)
proves the gate with disposable stub builders: clean passes, source and test warnings fail, an
ordinary compiler failure fails, and a non-Swift linker warning passes. Do not add warning
suppressions or Swift 6 opt-outs to make the gate pass.

`fast` covers deterministic model, coordinator, and fake-engine tests in parallel. `serial` covers
Core Image, render, and AppKit/UI-sensitive tests. `scripts/ci-tests.sh optional` runs RAW-fixture,
benchmark, and packaging checks when their inputs are available. Procedural fixtures are created by
the tests and are not committed; the photo-intelligence resource exception is documented below.

`PresentationBudgetTests` is part of `serial`. It uses generated package fixtures and two distinct
`AppViewModel` lifetimes for the exact-frame relaunch cases; the cold canonical-write case uses the
real renderer. When the suite had ten tests it took 6.3 seconds to execute on an Apple M4 Pro running macOS 27.2
(targeted serialized run, excluding build time); it has since grown to 17 and has not been re-timed.

Keyboard routing is tested at three levels (KRMA-920): `KeyboardCommandRouterTests` covers the
dispatch table and focus ownership without AppKit, `KeyboardShortcutCatalogTests` keeps the menu
bar, reference sheet and key surface in agreement (and fails if an `NSEvent` monitor returns), and
`KeyboardInventoryMatrixTests` (every inventory key × canvas, workspace picker, popup, button, list,
text field, slider, stepper × with/without a photo), `KeyboardSurfaceWindowTests`,
`FocusedSceneValueTests` and `KeyRoutingProbeTests` synthesize key events into a real `NSWindow` and
assert none reach `NSWindow.noResponder(for:)`, the call that plays the system alert (text fields
and slider/stepper arrows are deliberately left to the control). All three
need no unlocked display and run in the serial lane. Silence of the sound itself is a by-ear check.

The photo-intelligence corpus has two intentionally separate checks. The fast
`PhotoIntelligenceDecisionLogicTests` suite uses deterministic fakes to test scene/Auto decision
logic. The serial `PhotoIntelligenceRealCorpusTests` suite writes deterministic procedural PNGs to
a temporary directory, opens them as file-backed sources, and measures them through the production
`RenderEngine` and Vision mask provider. It writes a disposable stats manifest beside the report;
the test fails when a declared procedural target band drifts. Run the visual review with:

```sh
scripts/photo-intelligence-report.sh
```

The report is gitignored and contains real original/Auto-rendered pixels, a computed 4× pixel
difference, and the returned subject mask when Vision provides one. AI-generated photo-intelligence
fixtures (KRMA-459 Part C) may be committed under the tests target resources within a ≤ 5 MB budget,
with a provenance manifest recording generator, model, date, and prompt. Procedural tone fixtures
remain generated at test time. Local camera RAWs in the gitignored `realworldtest/` folder are used
only by the opt-in RAW lane.

The Auto pixel evaluator, report value, artifact writer, and Vision-aesthetics probe are test-target
support code under `Tests/KromoraKitTests/Support`. `KromoraKit` keeps only the small
`AutoCandidateEvaluation` document/geometry transform needed by runtime measurement; a package
settings test guards this shipping boundary.

The standing identity regression gate is IdentityRegressionGateTests. It generates a disposable
1,000-asset library and verifies full-library relocation, duplicate/collision handling, render and
thumbnail mask supersession, preview publication supersession, and direct edit-store recovery. It
is included in serial and can also be run directly with scripts/ci-tests.sh identity.

`LaunchHintsTests` covers schema and ID bounds, atomic persistence, library scoping, unsupported
versions, and corrupt records. `LibraryBrowsingCoordinatorTests` verifies that actual viewport IDs
are persisted without restoring selection from the hint.

The pre-package folder-backed library baseline is documented in
[Library baseline](../research/library-baseline.md). Its opt-in harness runs in the
optional lane with `KROMORA_LIBRARY_BASELINE_BENCHMARK=1` and emits the stable JSON report shape
described there.

## Optional RAW and performance work

Use local RAW fixtures in `realworldtest/` by default, or set `KROMORA_RAW_FIXTURE_DIR` to another
fixture directory. The real drawable benchmark requires a logged-in display:

```sh
KROMORA_METAL_BENCHMARK=1 \
swift test -c release --filter MetalPresentationBenchmark/testRealMetalPresentationBenchmark

KROMORA_TRACE_BENCHMARK=1 \
swift test --filter TracingOverheadBenchmark/testMeasureTracingOverhead

KROMORA_PHOTOS_BENCHMARK=1 \
KROMORA_PHOTOS_RAW=/absolute/path/to/representative.dng \
swift test --filter PhotosImportPerformanceTests
```

Share Copy peak memory (KRMA-1048) is measured through the real engine and pasteboard path, one process
per selection size:

```sh
KROMORA_SHARE_COPY_MEMORY=1 KROMORA_SHARE_COPY_COUNT=32 \
swift test --filter ShareCopyMemoryTests/testMeasurePeakFootprintForMultiPhotoCopy
```

Measured 2026-10-19 on an Apple Silicon host, debug build, using a private local RAW/DNG fixture set at
the 4096-pixel JPEG share size. Fixture names and source metadata are omitted. `phys_footprint` peak:

| Photos | Peak footprint | Result |
| ---: | ---: | --- |
| 1 | 3,720.75 MiB | copied |
| 8 | 3,889.35 MiB | copied |
| 24 | 4,373.02 MiB | copied |
| 32 | 4,635.14 MiB | copied |
| 48 | 4,437.30 MiB | rejected, clipboard untouched |

The peak is set by one RAW render's Core Image intermediates and does not grow with the selection;
retained encoded JPEGs add at most the 256 MiB cap, and the pasteboard server's copy is the same size
again outside the app. The cap therefore
bounds the part that scales with selection size and is kept. The production cap is also exercised
deterministically by `ShareCopyMemoryTests`.

Folder-import peak memory (KRMA-1139) is measured through the real package importer (copy, hash,
metadata, commit) with no window or grid, one process per batch size, cycling a folder of full-size RAWs:

```sh
KROMORA_IMPORT_MEMORY=1 KROMORA_IMPORT_MEMORY_DIR=/absolute/path/to/raw-folder \
KROMORA_IMPORT_MEMORY_COUNT=240 \
swift test --filter PortablePackageImportMemoryTests/testImportFootprintStaysFlatAcrossABatch
```

Cause: `FileHandle.read(upToCount:)` returns autoreleased chunks, and the importer reads every source
inside a single worker job, so no autorelease pool drained until the whole batch finished. Footprint
rose by about 2x the batch size (one read to stage or hash, one to verify), about 185 MB per
real RAW, reaching 38 GB for 240 files. Each chunk loop on the import path now drains its own pool.
Each source is also processed inside its own autorelease pool (KRMA-1140, below).

Measured 2026-10-27 on an Apple M1 Pro with 16 GB, macOS 27.0.1, debug build, four real ARW sources
(47 to 122 MB) repeated with unique trailing bytes. `phys_footprint` at the end of the import:

| RAW files | Before | After |
| ---: | ---: | ---: |
| 40 | 7,480 MiB (still climbing) | 40 MiB |
| 120 | not run | 75 MiB |
| 240 | about 38,000 MiB (see KRMA-1139) | 124 MiB |

Ceiling for a 16 GB Mac: the importer should stay under 1 GiB for a 240-file batch.

Residual growth (KRMA-1140). After the chunk fix, footprint still rose about 0.45 MiB per imported
file (12 to 124 MiB over 240 files, linear). It is now attributed and fixed. Each importer stage
was run alone over 240 unique-path clones of the same four ARWs, one process per stage
(`PortablePackageImportMemoryTests/testAttributeResidualFootprintByStage`, with
`KROMORA_IMPORT_MEMORY_PHASE=clone|metadata|fingerprint|begin|stage|commit|full`; add
`KROMORA_IMPORT_MEMORY_VMMAP=1`, and `MallocStackLogging=1` for stacks, to dump `vmmap`, `heap`
and `malloc_history` at the end). Last-half slope per file:

| Stage | Slope |
| --- | ---: |
| clone, metadata read, source fingerprint | 1 KiB |
| begin and abort a transaction | 26 KiB |
| stage a RAW and abort | 60 KiB |
| stage a RAW and commit | 140 KiB |
| full importer | 447 KiB |

`heap` at the end of a full 240-file run listed 108,000 live `NSPathStore2` (43 MB), 78,000
`CFString`, 54,000 Swift string storages and 3,200 10 KB `NSConcreteData` blocks, plus
autorelease-pool pages. `malloc_history` put the path strings under `PackagePath.url(in:)`
(`standardizedFileURL`, `resolvingSymlinks`) in `PortablePackageTransaction.commit` and under the
catalog and lease work between stages. The cause is the same mechanism as the chunk growth: those
Foundation calls return autoreleased temporaries and the whole batch runs in one worker job, so
nothing drained until it returned. It is not live per-item state (the catalog, hash index and
result arrays are a few KiB per file), not ImageIO caching (metadata alone is flat) and not
allocator high-water behavior (footprint is flat once the pool drains). The importer now runs each
source inside its own `autoreleasepool`; control flow leaves the pool as a value, so identity,
transaction durability, cancellation and per-item failure handling are unchanged.

Measured 2026-10-27, same host and fixtures as above, debug build, `phys_footprint` after N commits:

| RAW files | Before | After |
| ---: | ---: | ---: |
| 10 | 27 MiB | 24 MiB |
| 120 | 71 MiB | 20 MiB |
| 240 | 124 MiB | 20 MiB |
| 1,000 | about 450 MiB (projected) | 24 MiB (slope 3 KiB per file) |

The 1,000-file checkpoints were 20, 21, 22, 22 and 24 MiB at 100, 250, 500, 750 and 1,000 files.
The budget is therefore a flat working set of about 25 MiB plus a few KiB of per-item index and result
state, against 16 GB of physical memory. No batching or backpressure is needed: a bounded batch size
would only hide a leak, and the per-item pool makes the footprint independent of batch size. The
ceiling is enforced by `testImportDoesNotRetainPerItemTemporariesAcrossABatch`, which imports 120
small files and fails above 16 MiB of growth (it measured 39 MiB without the pool and passes with it;
the retention is per item, so file size does not matter).

This measures the importer alone. The supervised app-level re-run is recorded in KRMA-1016: all 240
full-size ARWs imported; scan peak was 4.1 GB, import peak 2.8 GB, and footprint settled to 565 MB. It
used the unsandboxed development build, and a parallel test run overlapped later GUI steps, so this is
import evidence rather than completion of the full 16 GB soak, and it predates the per-item pool.
The chunk guard is `PortablePackageImportMemoryTests/testStagingDoesNotRetainSourceChunksAcrossABatch`,
which imports 16 sparse 48 MiB files in both copy modes and fails if footprint grows by more than a
quarter of the batch (it measured 1,554 MiB before the KRMA-1139 fix).

For a reproducible `xctrace` run, use the supported wrapper with an explicit mode:

```sh
KROMORA_RAW_FIXTURE_DIR=/absolute/path/to/fixtures \
scripts/run-kromora-capture.sh --benchmark metal-presentation \
  --source /absolute/path/to/fixtures/DSC07826.ARW

scripts/run-kromora-capture.sh --benchmark concurrent-export-editing \
  --source /absolute/path/to/fixtures/DSC07826.ARW

scripts/run-kromora-capture.sh --benchmark last-known-frame \
  --source /absolute/path/to/fixtures/DSC01019.ARW --iterations 30
```

`last-known-frame` mounts the shipping `ContentView` in an onscreen window, imports 29 generated grid
sources plus the selected licensed RAW (a 30-cell grid) into a temporary test package, and warms the
actual visible thumbnail rows before its warm grid samples. Every warm grid sample leaves Edit,
waits for `LibraryGridView` to unmount, re-enters Library, waits for a new grid mount and populated
visible cells, then forces one AppKit layout and display pass; the sample is the time from the
navigation request to that pass. Every warm Edit sample does the reverse and selects the RAW again
through `AppViewModel`, so the Edit surface remounts. First-pixel and confirmed latencies come from
the presentation session's own drawable-callback clock (which starts at the top of
`selectCollectionImage`), re-based to a timestamp taken before the call; no sleep or polling
interval is inside a reported number. Each wait requires a session created after that timestamp,
so a confirmation left over from the previous selection cannot satisfy it. The synchronous
selection call is the measured main-actor work before its first asynchronous task can run. Exact
and stale cases assert their frame and render-count requirements. Renderer admissions and
crossfade counts come from the production owners, and the harness never infers a presentation from
a published `CIImage`.

Each output line is JSON prefixed with `LAST_KNOWN_FRAME_BENCHMARK`, and the wrapper also writes
the same records to `<capture>-report.jsonl` so a consumer need not parse them out of interleaved
xctest output. Records carry machine, OS, commit, source format/dimensions, viewport points,
backing pixels, cold/warm and cache state, sample count, p50/p95 (nearest-rank), confirmed-frame
p95, provisional/confirmed frame counts, render admissions, crossfades, thumbnail swaps, grid
mounts, SwiftUI body evaluations, p95 main-actor time before first suspension, and
`criteriaPassed`. A final `LAST_KNOWN_FRAME_BUDGET_SUMMARY exact=… stale=… grid=… edit=…` line gives
the four verdicts. The default is 30 warm samples (5...100) so p95 does not collapse to the
maximum. `KROMORA_LAST_KNOWN_FRAME_ENFORCE_BUDGETS=1` turns a wall-clock miss into a test failure;
without it the test fails only for harness errors and the structural exact/stale criteria, so a
green run is **not** evidence that the budgets pass. Check the summary line. Keep the benchmark
opt-in; KRMA-734 targets are unchanged.

Requirements and behavior of the capture host:

- The display must be unlocked and awake (`caffeinate -d` for a long session). xctest is a
  background process that only spins the run loop, and AppKit delivers activation and window-state
  events through its own event queue, so the harness calls `finishLaunching()` and drains that
  queue (`settle`) at every wait. Without both, the app never activates and its window stays
  occluded (`occlusionState=8192`, `appActive=false`) however often `activate` or `orderFront` is
  called. If the window is still not onscreen after five seconds the test skips with the occlusion
  state; it also skips, rather than failing, if the window is occluded mid-run (locked or asleep
  display, another window covering it).
- Metal reports `presentedTime == 0` for a drawable the compositor skipped, and `PreviewSurface`
  then withholds confirmation and stops retrying after a bounded number of skips. That is correct
  for an occluded product window but strands the session at `provisional` in a capture. The harness
  sets `zeroPresentedTimeFallback` (as `ConcurrentExportEditingBenchmark` does) and reports how
  often it was used as `zeroPresentedTimeFallbacks`; one or two per run is normal. Latencies are
  therefore handler time, not scan-out time, and are diagnostic in the same sense as
  `metal-presentation`.
- Run one capture at a time. Concurrent runs share `.build`, the capture directory, and window
  activation, and one will be occluded or rebuilt under the other.

Record hardware, OS, commit, source format/dimensions, viewport/backing pixels, decoder, and
cold/warm state. Points of Interest under `com.kromora.app` / `workflow` distinguish input, render,
GPU completion, and actual drawable presentation.
Mask editing adds `MaskOverlayResolve`, `MaskSemanticResolve` and `MaskSemanticApply` intervals plus
`MaskResolutionState` (loading/ready/unavailable/cancelled) and `MaskResolveTiming` events (lookup,
resize and apply milliseconds with source/target sizes). To triage a stuck "Analyzing mask…", stream
them with `log stream --predicate 'subsystem == "com.kromora.app"' --level debug`: a `loading` with no
following `ready`/`unavailable`/`cancelled` is a hung or torn-down task; large `resizeMs`/`applyMs`
points at the CPU passes. The mask, thumbnail and photo-switch mirrors log at `.debug`, so they are
not persisted in release and appear only with `--level debug`; their detail strings are built lazily,
only while a log or signpost stream is attached. Fake-renderer timings are orchestration checks,
not product latency claims.

## Manual UI checks

When changing inspectors, masking, appearance, or packaging, exercise the packaged app in a real
macOS UI session. Check light/dark appearance, Settings transitions, keyboard/focus/VoiceOver
behavior, inspector disclosure state, mask overlay and export parity, and icon/signature outputs.
The app-level smoke test and the verification scripts under `scripts/` are the executable checks;
the source and test names are the authoritative coverage map.

### Live checks on a disposable library

`scripts/disposable-app.sh start <package.kromoralibrary>` builds the development launcher, wraps it
in an ad hoc signed bundle with its own bundle id (`com.kromora.disposable`) and preferences, and
launches it on an APFS clone of the package through `KROMORA_LIBRARY_PACKAGE` (the bundle opts in with
`KromoraAllowLibraryOverride`; the App Store configuration does not). The variable replaces
the stored library choice and the default for that launch only and writes nothing to preferences.
`stop` quits the app and deletes the clone and its preferences. This is the unsandboxed development
launcher, so it is not evidence about the sandboxed App Store build: use it to exercise UI and
export behavior, and use `scripts/app-store-build.sh` and the packaged-app smoke for the signed app.
KRMA-1086 used this setup to show that the unsandboxed launcher and the signed app export identical
pixels.

### Packaged-app UI smoke

`scripts/smoke-macos-app.sh [Kromora.app]` (default `.build/xcode/Build/Products/Release/Kromora.app`,
built by `scripts/app-store-build.sh`) drives the packaged app through System Events: launch, first-run
welcome dismissal when needed, Open Image import of a generated `000-Kromora-Smoke.png` (256 x 256),
Settings, File menu readiness
(File > Export… enabled), then the one-photo export workflow: the "Export 1 Photo" setup sheet
(selected settings kept; the script reads the sheet's "Example filename" text, Continue), the folder chooser (a throwaway folder entered with Go to Folder,
Export Here). It passes only when the file named by that example (the persisted prefix, suffix, and Append Look
choice, so `000-Kromora-Smoke.jpg` under default naming) exists in that folder as a decodable 256 x 256
JPEG (checked with `sips`). On a fresh profile it locates the empty-library welcome action by its stable
accessibility identifier and waits for the sheet to close before opening the import panel. Native
file-dialog stages wait for their actionable controls, including the Go to Folder path field.
The script never rewrites preferences; a profile whose remembered format is not JPEG fails the format
check.

The app imports into its own current library, so run it only in a disposable macOS profile or VM and set
`KROMORA_SMOKE_DISPOSABLE_PROFILE=1` to confirm. CI sets it for the ephemeral hosted runner. Do not run it
against a real photo library. The script quits only the instance it launched (matched by pid and
executable path), removes only its own temporary fixtures, and bounds every wait; a failure names the stage.

To run the signed sandboxed app without a second user or VM, build it under a throwaway bundle id
(`PRODUCT_BUNDLE_IDENTIFIER=com.example.kromora.smoke`, ad hoc signed, separate derived data), then clone a
library package into that bundle's own container (`~/Library/Containers/<id>/Data/Documents/Lib.kromoralibrary`,
`cp -cR`, without `manifest.lock`) and pass it as `KROMORA_LIBRARY_PACKAGE`. The standard App Store build
ignores that variable: build the throwaway bundle with `KROMORA_VERIFICATION_BUILD=1 scripts/app-store-build.sh`
(verify mode only; archive refuses it), which sets the `KromoraAllowLibraryOverride` Info.plist key. The
sandbox honors the override only inside its container, and a container's `Pictures` is a symlink to the real `~/Pictures`, so a different
bundle id alone does not isolate the default library. Seed a persisted naming policy for the second pass by
writing `export.batchFilenamePolicy` (JSON data) into the container's own preferences plist
(`<container>/Data/Library/Preferences/<id>.plist`), never the user-level domain. Delete the clone and plist
afterwards.

| Exit | Meaning |
| --- | --- |
| 0 | Executed and passed |
| 1 | Failed; stderr names the failed stage |
| 2 | Deferred: no accessible UI session, automation refused, or the running terminal/app lacks Accessibility access. Not a pass; CI logs a warning |
| 3 | Refused: disposable-profile confirmation missing |

To isolate the unsandboxed development bundle, point the harness at the bundle from
`scripts/disposable-app.sh` and pass its clone through `KROMORA_LIBRARY_PACKAGE`, which the script
forwards to the launched app. For the packaged sandboxed app, that override only works for a package
inside the app's own container; external paths are denied by the sandbox. Use the throwaway
bundle-ID/container-clone procedure above, or a disposable profile or VM. A different bundle ID alone
is not sufficient because the container's `Pictures` directory links to the real `~/Pictures`.

```bash
scripts/disposable-app.sh start "<package.kromoralibrary>"   # builds the bundle and clones; launches the app
osascript -e 'tell application id "com.kromora.disposable" to quit'   # keep the clone and preferences
KROMORA_SMOKE_DISPOSABLE_PROFILE=1 \
  KROMORA_LIBRARY_PACKAGE="$PWD/.build/disposable-app/Library.kromoralibrary" \
  scripts/smoke-macos-app.sh .build/disposable-app/KromoraDisposable.app
scripts/disposable-app.sh stop
```

KRMA-1067 ran both passes this way on macOS 27: default naming exported `000-Kromora-Smoke.jpg` and
seeded `pre-`/`-sfx` naming exported `pre-000-Kromora-Smoke-sfx.jpg`, each a 256 x 256 JPEG. The
running terminal or app (for Claude Code, its separate `claude.app`) needs Accessibility access.

For the persisted-naming run, seed the disposable domain before the second run, for example
`defaults write com.kromora.disposable export.batchFilenamePolicy -data "$(printf '{"appendsLook":true,"prefix":"pre-","suffix":"-sfx"}' | xxd -p | tr -d '\n')"`.

Manual sandbox acceptance remains in `app-store-acceptance.md` (KRMA-1058).

## Measured state

Dated captures live in [Measured state](../research/measurements.md): last-known-frame, RAW routing,
the large-library grid, render-key hashing, and the other machine-specific tables. Cite those tables
instead of re-running a display-bound capture.
