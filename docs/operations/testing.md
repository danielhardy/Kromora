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

Performance measurements are recorded in [Measured state](../research/measurements.md); they are
evidence for their recorded machines and methods, not universal release claims.

The required checks are deterministic build/test lanes. Hardware, AppKit, RAW, and Instruments
work is opt-in because it needs a logged-in display or licensed local fixtures.

The `package` CI job runs `scripts/app-store-build.sh` in verify mode to build the Release app through
the Xcode project, then verifies the bundle's icon, signature, and identity, catching project-reference,
asset, entitlement, Info.plist, and SwiftPM-versus-Xcode issues. It runs on every push and pull request.
The `smoke` job is a manual gate: it runs only on `workflow_dispatch`, not on pushes or pull requests,
and builds the app again only to launch it.

Reading a cancelled CI run (see the `concurrency` block in `.github/workflows/ci.yml`):

- A newer push to the same pull request cancels that pull request's running run. The concurrency
  policy does not cancel running runs for pushes to `main` or manual dispatches; a newer one takes
  the single pending slot, and the run it replaces is shown as cancelled with "Canceling since a
  higher priority waiting request".
- A job annotated "The job was not acquired by Runner of type hosted even after multiple attempts"
  never reached a runner and ran no steps. That is hosted-runner capacity, not a test result and not
  a manual cancel. The commit has no validation from that run; re-run the workflow before treating
  it as checked.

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
real renderer.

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

## iOS library build check

The shared `KromoraKit` library must build for both iOS destinations without a signing identity. The Mac
`Kromora.xcodeproj` at the repository root would be picked up by `xcodebuild`, so stage the package alone
in a scratch directory outside the checkout and build its generated `KromoraKit` scheme there. This
compiles the real sources and SwiftPM's generated resource accessor with Swift 6 and warnings as errors;
it does not run anything and needs no simulator.

```sh
stage="$(mktemp -d)"
cp Package.swift "$stage/" && cp -R Sources Tests "$stage/"
(cd "$stage" && for destination in 'generic/platform=iOS Simulator' 'generic/platform=iOS'; do
  xcodebuild -scheme KromoraKit -destination "$destination" -derivedDataPath "$stage/build" \
    ARCHS=arm64 CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES build || exit 1
done)
```

Prefer this over a standalone SwiftPM simulator build, which stops at resource-bundle signing.
`scripts/ios-presentation-probe.sh` is the faster diagnostic over the same sources: a bare `swiftc`
typecheck for both SDKs that fails on any error and, unlike the Xcode build, lists them all at once. It
substitutes a one-line stand-in for SwiftPM's generated `Bundle.module`.

## iPhone and iPad app build and launch

The `KromoraMobile` scheme builds the native iPhone and iPad app. The unsigned device and simulator build
commands, and `scripts/verify-mobile-app.sh` for the built bundle, are in
[Packaging](packaging.md#native-iphone-and-ipad-target). `XcodeProjectInvariantTests` (host `swift test`) keeps both
targets thin and separate: one launcher file and one synchronized folder per target, `KromoraKit` as the only package
product, mobile settings and the Mac-only settings in their own files, and a single-scene mobile manifest.
`PackageSettingsTests` keeps UIKit out of any branch the Mac compiles and wraps every `Platform/iOS/` file whole.

A generic build proves compilation and bundle shape only. To see the shell run, install the simulator build and
launch it by bundle identifier on the iOS 26 simulators `xcrun simctl list devices available` reports:

```sh
xcrun simctl boot "$SIM_ID" && xcrun simctl bootstatus "$SIM_ID" -b
xcrun simctl install "$SIM_ID" .build/mobile-verify/simulator/Build/Products/Release-iphonesimulator/Kromora.app
xcrun simctl launch "$SIM_ID" com.last8.kromora.photo
xcrun simctl io "$SIM_ID" screenshot shell.png
```

`simctl` cannot rotate a headless simulator, and `XCUIScreenshot` returns the framebuffer unrotated in landscape. To
check rotation, drive the installed app from an XCUITest with `XCUIApplication(bundleIdentifier:)` and
`XCUIDevice.shared.orientation`, assert on the elements and the window frame. The permanent `KromoraMobileUITests`
bundle does exactly that; see the next section. `scripts/ci-mobile.sh` wraps these commands,
the portable tests and the plan audit in one local/hosted entry point; see
[Mobile CI commands](#mobile-ci-commands-scriptsci-mobilesh) below.

## Portable iOS tests and the mobile shell smoke

`Tests/KromoraKitTests` is still one SwiftPM test target, so `swift test`, `scripts/test-affected.sh` and the
`scripts/ci-tests.sh` lanes discover every suite and method on the Mac exactly as before (3,638 identifiers before
this work, the same 3,638 plus the new `MobileTestPartitionTests` after). The Xcode project compiles the same folder a
second time as `KromoraPortableTests`, a hostless, simulator-only unit-test bundle, and leaves out what cannot run
there. The partition is a recorded exclusion list and two test plans, not a copy of any test:

- **Files** (`membershipExceptions` of the `KromoraPortableTests` synchronized group in `Kromora.xcodeproj`): 160 of
  370 Swift files, plus the 24 files under `Resources/` and `PerformanceBaselines/` that only SwiftPM's
  `Bundle.module` resolves. A file is excluded when the iOS compiler rejects it or it only makes sense on the Mac: it
  imports AppKit (55 files), builds the Mac composition through `makeAppViewModel`, `FakeSheets` or an AppKit
  adapter, names a Mac-only view, event or security-scope API, launches a host process, is wholly a structural scan of
  the source tree, or is a benchmark or performance harness. Every other file is portable by default, so a new test
  file joins the iOS bundle unless it is excluded.
- **Methods** (`Config/KromoraPortableTests.xctestplan` and `Config/KromoraPortableRender.xctestplan`, `skippedTests`).
  The default plan, `KromoraPortableTests`, is the value, codec and model lane: it skips the optional lane named in
  `scripts/ci-tests.sh` (real RAW fixtures and benchmarks stay opt-in) and the serial lane (real Core Image and
  render-engine suites). The `KromoraPortableRender` plan adds the serial lane back. Both skip the same recorded
  methods, each for one of these reasons:
  - *Mac process identity.* Three `PortablePackageTransactionTests` methods classify a local writer through
    `kern.uuid` and `proc_pidinfo`, which iOS reports as unknown, so every iOS lease is `.remoteOrUnknown`. The mobile
    lease policy is P2-02.
  - *Source-tree scans.* Methods that read `Sources/`, `scripts/` or the starter-Look sources through `#filePath`
    (for example `RAWDevelopSettingsTests/testEveryGatedAdjustmentIsAppliedOnlyBehindItsOwnSupportedFlag`) are host
    checks. They would pass on a simulator only because it shares the host file system.
  - *Simulator render divergence* (open finding): `VisionSemanticMaskProviderTests` fails with "Could not create
    inference context" in the render plan. Whether it also happens on a device is unknown until B5.
    (`ToneCurveEngineContextTests` was skipped here until KRMA-1315 fixed the tone-curve kernel's lookup coordinates;
    it now runs in both plans.)
  - *Simulator time.* `SlideLookGeneratorTests/testMalformedEncodingHeaderCannotFallBackToSRGBTransfer` took 560 s on
    the simulator and 1.1 s on the Mac host. Test timeouts do not interrupt that synchronous stall.
  - *A test-side race.* `VirtualCopyMetadataCoordinatorTests/testNoSourceClearsAndShutdownRejectsLatePublication`
    hung twice in sequence on the simulator and passes alone. `ReadGate.waitUntilStarted` is already satisfied by the
    cancelled first read, so `release` can run before the second read registers its continuation, and `shutdown`
    then waits forever. The Mac mostly wins that race.
- **Shared fixtures** keep one owner. `Fixtures.swift` compiles for both destinations; only `makeAppViewModel`, the Mac
  composition, sits in `#if os(macOS)` until the mobile Library (P2) supplies its own services. A second SwiftPM test
  target was not adopted: the two targets could not share `Fixtures.swift` without a support library that
  `@testable import`s `KromoraKit`, which `swift build -c release` cannot compile, and moving the files would put each
  one through the changed-files format gate (313 of 369 test files already fail it).

`MobileTestPartitionTests` (a host `swift test` suite, itself on the exclusion list) keeps the partition honest: every
excluded path exists, every unguarded file that imports AppKit or launches a host process is excluded, every
unexcluded file that scans the source tree is skipped by method in both plans, the render plan only skips less than the
default plan, the roadmap's first common suites and a floor of portable files stay in, and the host-only invariant suites
stay out.

Build and run the portable bundle on a simulator you select. Never erase a simulator that is not yours; create a
disposable one with `xcrun simctl create`. The commands are unsigned and serial:

```sh
SIM_ID=…   # iPhone or iPad simulator on iOS 26
xcodebuild -project Kromora.xcodeproj -scheme KromoraPortableTests -testPlan KromoraPortableTests \
  -configuration Debug -destination "platform=iOS Simulator,id=$SIM_ID" \
  -derivedDataPath artifacts/mobile-ci/<run> -resultBundlePath artifacts/mobile-ci/<run>/portable.xcresult \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES test
xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile -configuration Debug \
  -destination "platform=iOS Simulator,id=$SIM_ID" -derivedDataPath artifacts/mobile-ci/<run> \
  -resultBundlePath artifacts/mobile-ci/<run>/smoke.xcresult -parallel-testing-enabled NO \
  -only-testing:KromoraMobileUITests CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES test
```

Use `-testPlan KromoraPortableRender` for the real-engine lane, and add `-only-testing:@<file>` with one
`KromoraPortableTests/<Suite>` per line to split a long run: a foreground tool call and a hung simulator test are the
two reasons to. Add `-enumerate-tests -test-enumeration-style flat -test-enumeration-format json
-test-enumeration-output-path <file>` to `test-without-building` to list what a plan would run.
`xcrun xcresulttool get test-results summary --path <result.xcresult>` reports counts, failures and skips; do not
infer coverage from a successful build.

`KromoraMobileUITests` launches the real unsigned app. The shell smoke asserts the empty Library, its import
controls, the collection list (a navigation stack on a phone, a sidebar on an iPad) and that rotation changes layout
without relaunching or opening a second window, and attaches a screenshot per state. It needs no fixture, permission
or launch argument. `KromoraMobileLibraryWorkflowTests` imports a generated JPEG, applies Pick and 4 Stars from the
grid's context menu, terminates the app, relaunches it and asserts that the photo and both values survived with no
alert. It uses the one test hook in the app, `MobileUITestLaunch`, which exists only in Debug builds:
`-kromora-ui-test-library <UUID>` opens a private registry and app-local library in the app's temporary directory, and
`-kromora-ui-test-import-jpeg <base64>` hands an image to the import entry point the Files picker uses. The second
argument does nothing without the first, so the test never writes to the app's own library. Physical devices,
VoiceOver, accessories and narrow Stage Manager windows remain B5-05.

The Mac <-> simulator transfer round trip is
`PortableLibraryTransferArchiveTests/testCrossPlatformTransferRoundTripWhenConfigured`, driven by
`scripts/ci-mobile.sh smoke` for each destination: the Mac exports a two-photo library, the simulator imports it,
rates and flags one photo, reopens and exports it, and the Mac imports the result and checks library identity,
membership, original checksums and culling state. It skips unless the script supplies the exchange directory, and the
script counts a skipped or unmatched stage as an incomplete gate.

Observed at the KRMA-1311 revision on iOS 26.5 simulators (iPhone 17 Pro and iPad Pro 13-inch M5, Xcode 27.2, a
heavily loaded host): the default plan ran 1,504 tests on each, 1,502 passed, 0 failed and 2 skipped (the retired
folder scanner's `XCTSkip`), in about eight minutes; the shell smoke passed all three tests on each; the render plan's
additional 364 tests ran on the iPhone only (361 passed, 3 skipped). The simulator renders on its own Metal stack, so a
render test that passes here is not a device budget.

The first common value and codec suites run here: `EditDocumentTests`, `EditDocumentIdentityTests`,
`PackagePathTests`, `RAWDevelopSettingsTests` (minus its source scan) and the portable package, library-session,
history, mask and identity suites.

Mixed suites that are excluded whole today although only one or two methods need the Mac (`CropTests`,
`HistogramTests`, `ImageLoadingTests`, `LocalMaskRenderingTests`, `RenderEngineTests`, `LatestPreviewFrameStoreTests`,
`KeyboardShortcutCatalogTests`, `WorkingSpaceTests`) are KRMA-1381; guard the Mac methods rather than the file when a
feature needs that coverage on mobile.

## Mobile CI commands (`scripts/ci-mobile.sh`)

`scripts/ci-mobile.sh` is the single unsigned entry point for the mobile lanes, locally and in
the hosted `mobile` job in `.github/workflows/ci.yml`. It changes no Mac gate:
`scripts/ci-tests.sh` lanes, `scripts/app-store-build.sh` and `scripts/test-affected.sh` behave
exactly as before. Run it from the repository root:

```sh
scripts/ci-mobile.sh build    # Release generic iOS + generic iOS Simulator builds, signing disabled
scripts/ci-mobile.sh verify   # bundles, Swift 6/deployment settings, package deps, invariant suites
scripts/ci-mobile.sh audit    # portable plan lane audit (below)
scripts/ci-mobile.sh test     # portable default-plan tests (phone; KROMORA_MOBILE_PORTABLE_FORMS adds the iPad)
scripts/ci-mobile.sh smoke    # KromoraMobileUITests and the Mac transfer round trip on both destinations
scripts/ci-mobile.sh all      # all of the above in one run directory
scripts/ci-mobile.sh affected Suite ...   # inner loop: named portable suites, phone only, incremental build
```

- **One build per scheme.** The audit, the portable test run, the transfer stages and the smoke share one
  `build-for-testing` per scheme (`derived-<scheme>` in the run directory) and run with `test-without-building`. The
  products are for the iOS Simulator platform rather than one device, so the build made on the phone also runs on the
  iPad. Before this, every step had its own derived-data directory and recompiled the bundle: in the KRMA-1414
  verification run the transfer round trip spent about 3 minutes per device to execute a 1.6 s test, and the full
  gate built the portable bundle five times. A reused build is trusted only while no input under `Sources/`,
  `Tests/`, the app and UI-test folders, the project, `Config/` or `Package.swift` is newer than it; otherwise the next
  step rebuilds incrementally. `KROMORA_MOBILE_DERIVED_DIR` (below `artifacts/mobile-ci/`) moves the build
  directory out of the run directory.
- **Form factors.** The portable plan is hostless and does not depend on the device form, so `test` runs it on the
  phone by default (`KROMORA_MOBILE_PORTABLE_FORMS`, space separated). The hosted job runs it on phone and iPad for
  `main` pushes and manual dispatches and on the phone alone for `development` pushes and pull requests. The UI smoke checks layout and
  rotation, so `KROMORA_MOBILE_SMOKE_FORMS` defaults to `phone pad` everywhere.

- **Artifacts.** Every run writes to a fresh `artifacts/mobile-ci/<run>` directory
  (`KROMORA_MOBILE_RUN_DIR` overrides; the directory must be fresh or already owned by this
  script). It holds `environment.txt` (toolchain, revision, host, simulator inventory),
  per-command logs, `build-settings-<kind>.txt`, `inventory-<plan>.json`, result bundles,
  `steps.jsonl` and `verification.json` (revision, selected simulators, per-step status and
  test counts). Paths recorded there are relative to the repository root.
- **Destinations.** `KROMORA_PHONE_SIM_ID` / `KROMORA_PAD_SIM_ID` select existing simulators;
  they are validated against `simctl` and the schemes' destinations, booted, and never erased.
  Without them the script provisions disposable `KromoraCI-<form>-<pid>` simulators from
  `KROMORA_PHONE_MODEL` / `KROMORA_PAD_MODEL` on `KROMORA_MOBILE_RUNTIME_ID` when set, otherwise
  the newest runtime >= 26.0 offering both models, and deletes only the simulators it created.
  The workflow pins the model pair (iPhone 17 Pro, iPad Pro 13-inch (M5)) and leaves the runtime
  to that selection until a hosted inventory run pins one; the chosen pair is recorded in the
  run's `environment.txt`/`verification.json` either way.
- **Lane audit.** `audit` builds the portable bundle for testing, enumerates the full inventory
  and each plan (`-enumerate-tests`, flat JSON), and fails when a plan's `skippedTests` names a
  test that no longer exists, when the default plan enables a serial- or optional-lane test
  (the `serial_filter`/`optional_filter` expressions in `scripts/ci-tests.sh`), when the render
  plan enables an optional-lane test, or when the roadmap's common suites leave the default
  plan. `test` runs the audit first unless `KROMORA_MOBILE_SKIP_AUDIT=1`.
- **Limits and exit codes.** Each `xcodebuild` runs under a wall clock
  (`KROMORA_MOBILE_BUILD_TIMEOUT` 1800 s, `KROMORA_MOBILE_TEST_TIMEOUT` 2400 s,
  `KROMORA_MOBILE_SMOKE_TIMEOUT` 1800 s, `KROMORA_MOBILE_AUDIT_TIMEOUT` 1800 s) because a
  synchronous simulator stall is not interrupted by test timeouts (KRMA-1311); there is no
  automatic retry. Exit 0 is a pass, 1 a failed build/test/check, 2 usage, and 3 an incomplete
  gate (missing destination/runtime/model, timeout, zero executed tests, or a missing result
  bundle) — reported distinctly in `verification.json`, never as a pass. Simulator runs are
  serial, one result bundle per step with a shared build per scheme, and a Swift-warning
  scan backstops `SWIFT_TREAT_WARNINGS_AS_ERRORS=YES`.
- **One heavy job at a time.** `ci-mobile.sh`, the `ci-tests.sh` lanes and `app-store-build.sh` take one per-user lock
  (`scripts/heavy-job-lock.sh`). A second job waits, printing the holder each minute, for up to
  `KROMORA_HEAVY_JOB_WAIT` seconds (7200), then exits 75 (3 from `ci-mobile.sh`) without running. The kernel releases
  the lock when the owner exits, even if it is killed. Focused host tests do not take it.
- **Cleanup.** Simulator commands first delete `KromoraCI-*` simulators whose creating process is gone. A run directory
  the script named itself drops its build products at exit and keeps logs, summaries and result bundles;
  `KROMORA_MOBILE_KEEP_BUILDS=1` keeps them, and a `KROMORA_MOBILE_RUN_DIR` directory is never pruned.
- **Per-ticket runs (`affected`).** `scripts/test-affected.sh --mobile` runs the host suites first, then, only if they
  pass, sends the selected suites that are in the portable bundle to `scripts/ci-mobile.sh affected` on the phone.
  A suite is left on the host when its file is on the `KromoraPortableTests` exclusion list in `Kromora.xcodeproj`
  or the default plan skips it whole. The build lives in `artifacts/mobile-ci/derived-cache`, so a rerun compiles
  only what changed; run one at a time. The plan audit is added when `Config/*.xctestplan`, the project,
  `scripts/ci-tests.sh` or `scripts/ci-mobile.sh` changed, or a test file was added or removed. The phone UI smoke
  and the transfer round trip are added when `Sources/KromoraKit/Platform/iOS/`, a `+UIKit` or `Mobile` source,
  `KromoraMobile/`, `KromoraMobileUITests/`, the project or `scripts/ci-mobile.sh` changed. `--pad` adds the iPad.
  A change that touches none of those leaves mobile to the hosted job. `build` stays the compile check for shared
  views and services. The full `audit`, `test`, `smoke` and `all` commands are release and hosted gates, not
  per-ticket checks (see CLAUDE.md).
- **Hosted job.** The `mobile` job runs build, verify, audit, test and smoke on the `xcode-27`
  image and uploads the run directory's logs, JSON/text records and `.xcresult` bundles as a
  `mobile-ci-<run_id>-<attempt>` artifact retained for 30 days. The local `all` subcommand is
  the CI-equivalent execution.

## Portable foundation integration gate (`scripts/ci-foundation.sh`)

`scripts/ci-foundation.sh` is the integrated Mac + mobile gate Phase 2 and later reuse. It only
orchestrates the existing entry points and stops at the first failing step:

```sh
scripts/ci-foundation.sh mac      # Mac gates below
scripts/ci-foundation.sh mobile   # scripts/ci-mobile.sh all
scripts/ci-foundation.sh all      # mac, then mobile
```

`mac` runs, in order: `scripts/check-swift-format.sh`, `scripts/ci-tests.sh warning-gate`,
`scripts/ci-tests.sh warning-gate-selftest`, `scripts/ci-tests.sh verify`,
`scripts/ci-tests.sh fast`, `scripts/ci-tests.sh serial` (which includes the standing
`IdentityRegressionGateTests` identity gate), `scripts/app-store-build.sh verify`,
`scripts/verify-app-icon.sh` and `scripts/verify-app-signature.sh` on
`.build/xcode/Build/Products/Release/Kromora.app`, and `git diff --check`.

Evidence goes to a fresh `artifacts/foundation-gate/<run>` directory
(`KROMORA_FOUNDATION_RUN_DIR` overrides; the directory must be fresh or already owned by this
script): `environment.txt`, one log per Mac step, `steps.jsonl` and `verification.json`.
The mobile half writes its own evidence under `artifacts/mobile-ci/<run>-mobile/`; its
destination/timeout environment (`KROMORA_PHONE_SIM_ID`, `KROMORA_MOBILE_RUNTIME_ID`,
`KROMORA_MOBILE_*_TIMEOUT`, …) passes through unchanged. Exit 0 passed, 1 a step failed,
2 usage, 3 = the mobile half's incomplete gate. There are no retries.

P1-08 outcome (KRMA-1313, revision `14f37df1`, Xcode 27.2, iOS 26.5 simulators): every step
above passed, and the mobile half passed in full (generic unsigned device/simulator builds,
bundle/settings/dependency verification incl. 52 invariant tests, lane audit over 1,876
portable tests, default plan 1,504 tests on each form factor with 0 failures, smoke 3/3 on
each) — with one host caveat: the single parallel `fast` execution on the loaded development
host lost 19 package-lease heartbeats after 307–804 s (load average 20–74, ~4.8 GB swap used);
all 19 pass on a focused serial rerun (0.6–30 s each). Treat a clean parallel-lane pass as
hosted-CI (`xcode-27`) evidence, rerun only the failing suites locally, and do not raise lease
TTLs to make a loaded local run green. Details are recorded in the
[mobile CI qualification](../research/mobile-ci-qualification.md#p1-08-outcome-krma-1313-22-december-2026).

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

Share Copy peak memory is measured through the real engine and pasteboard path, one process per
selection size. The recorded results and their limits are in
[Measured state](../research/measurements.md#share-copy-peak-memory):

```sh
KROMORA_SHARE_COPY_MEMORY=1 KROMORA_SHARE_COPY_COUNT=32 \
swift test --filter ShareCopyMemoryTests/testMeasurePeakFootprintForMultiPhotoCopy
```

Folder-import peak memory measures the real package importer (copy, hash, metadata, commit) with no
window or grid, one process per batch size. The dated results, attribution, and limits are in
[Measured state](../research/measurements.md#folder-import-memory):

```sh
KROMORA_IMPORT_MEMORY=1 KROMORA_IMPORT_MEMORY_DIR=/absolute/path/to/raw-folder \
KROMORA_IMPORT_MEMORY_COUNT=240 \
swift test --filter PortablePackageImportMemoryTests/testImportFootprintStaysFlatAcrossABatch
```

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

### Live-edit windowless replay

`LiveEditReleaseReplayTests` drives the shipping `makeCIImage` path with distinct control values, cold
and warm, with no window. It is opt-in and never part of a required lane. Publishable numbers need a
Release bundle (`swift test -c release`) and nothing else building; the method and baseline are in
[Measured state](../research/measurements.md#live-edit-windowless-release-replay-krma-1262-2026-12-18).

```sh
swift test -c release --filter NoSuchTestForCompileOnly   # compile the Release bundle
KROMORA_LIVE_EDIT_REPLAY=1 KROMORA_LIVE_EDIT_REPLAY_OUTPUT=<path outside the repo>.json \
swift test -c release --skip-build --filter LiveEditReleaseReplayTests
```

Camera RAW and linear DNG come from `realworldtest/` or `KROMORA_RAW_FIXTURE_DIR` and are reported as
missing when absent.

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
(selected settings kept; the script reads the sheet's "Output filename" field and extension label, Continue), the folder chooser (a throwaway folder entered with Go to Folder,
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

The hosted `smoke` job runs only when dispatched manually from the Actions tab; run it, or the local
disposable-profile run below, before a release. A push or pull request never exercises the UI path. When
the script exits 2 (no accessible macOS UI session, no Accessibility grant, or UI automation refused) the
job fails with an `Application smoke deferred` error, so a green run always means the path executed
(the step log line `Application smoke passed:`). See [CI job review](../research/ci-job-review-2026-12.md).

To run the signed sandboxed app without a second user or VM, build a verification copy under a throwaway
bundle id:

```bash
KROMORA_VERIFICATION_BUILD=1 PRODUCT_BUNDLE_IDENTIFIER=com.example.kromora.smoke scripts/app-store-build.sh
```

This is verify mode only. The wrapper passes the identifier to `xcodebuild` on the command line, because an
environment variable does not override a setting that `Base.xcconfig` defines. The build sets the
`KromoraAllowLibraryOverride` Info.plist key to `YES`, ad hoc signs by default, and writes to
`.build/xcode-verification`, so the App Store products under `.build/xcode` are untouched. The wrapper refuses the
production identifier, a missing or malformed identifier, a `PRODUCT_BUNDLE_IDENTIFIER` without the verification flag,
and archive mode with the flag. The verifier then checks the app against the throwaway identifier and `YES`; a
standard build keeps the configured identifier and an empty override key.

The standard App Store build ignores `KROMORA_LIBRARY_PACKAGE`. For the verification copy, clone a library package
into the bundle's own container and pass that path. Do this before the first launch: a sandboxed app with no
override opens its default library, and a container's `Pictures` is a symlink to the real `~/Pictures`, so a different
bundle id alone does not isolate the default library.

```bash
KROMORA_VERIFICATION_BUILD=1 PRODUCT_BUNDLE_IDENTIFIER=com.example.kromora.smoke scripts/app-store-build.sh
CONTAINER="$HOME/Library/Containers/com.example.kromora.smoke/Data/Documents"
mkdir -p "$CONTAINER"
cp -cR "<package.kromoralibrary>" "$CONTAINER/Lib.kromoralibrary"
rm -f "$CONTAINER/Lib.kromoralibrary/manifest.lock"
KROMORA_SMOKE_DISPOSABLE_PROFILE=1 KROMORA_LIBRARY_PACKAGE="$CONTAINER/Lib.kromoralibrary" \
  scripts/smoke-macos-app.sh .build/xcode-verification/Build/Products/Release/Kromora.app
```

`smoke-macos-app.sh` refuses (exit 3) a `KROMORA_LIBRARY_PACKAGE` outside a sandboxed app's container, and it reads the
first-run flag from that container's own preferences, so a second pass against an onboarded container does not wait for a
welcome sheet that is not shown.

Seed a persisted naming policy for the second pass by writing `export.batchFilenamePolicy` (JSON data) into the
container's own preferences plist (`<container>/Data/Library/Preferences/<id>.plist`), never the user-level domain.
Delete the clone and plist afterwards.

| Exit | Meaning |
| --- | --- |
| 0 | Executed and passed |
| 1 | Failed; stderr names the failed stage |
| 2 | Deferred: no accessible UI session, automation refused, or the running terminal/app lacks Accessibility access. Not a pass; CI logs a warning |
| 3 | Refused: disposable-profile confirmation missing, or a library package outside a sandboxed app's container |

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
