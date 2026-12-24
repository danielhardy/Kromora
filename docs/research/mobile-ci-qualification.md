# Mobile CI and qualification strategy

**P0-11 / KRMA-1297 — 21 December 2026.** Proposed execution contract for the native iOS
target, test split, CI wiring, unsigned beta and physical release qualification. The current Mac
[testing guide](../operations/testing.md) and [packaging guide](../operations/packaging.md) remain
in force. This is a research and handoff document, based on the accepted v1.2 roadmap sections
7–9, the [P0-02 audit](ios-api-build-audit.md), and the [P0-08 prototype](mobile-editor-design.md).

## Decision and owners

Keep the existing hosted Mac workflow and add an independent, account-free, Apple Silicon mobile
job. Compile the native app and shared package for the device SDK and simulator SDK, then execute
the portable deterministic tests and native shell smoke on both form factors. Use a fixed known
runtime/model pair per CI run. Use generated fixtures in the required lane. Preserve real-device,
external-provider, signed-install and release-account validation for Phase 5.

| Issue | Required handoff |
| --- | --- |
| P1-01 / KRMA-1300, P1-06 / KRMA-1310 | iOS 26 deployment in SwiftPM, platform isolation, native `KromoraMobile` scheme/launcher, supported families 1 and 2, common resources and app identity. |
| P1-07 / KRMA-1311 | Portable/Mac XCTest partition, test inventory and runnable common/UI schemes, fixture and smoke coverage specified below. |
| P1-12 / KRMA-1312 | Implement local commands and hosted CI job, destination discovery and artifact reporting, including structural checks. Update operations guide, affected-test mapping and lane audit with actual scheme/target names. |
| P1-08 / KRMA-1313 | Run the integrated Mac and mobile gates on the landed foundation. |
| P2–P4 feature owners | Extend portable and native tests at the feature boundary, including negative cases, and update the cross-platform feature/compatibility matrix. |
| P4-15 / KRMA-1370 | Offline packaging, privacy and permission declaration audit of actual mobile bundles. |
| P4-17 / KRMA-1371 | Full workflow simulator and Mac regression gate, unsigned Release products for device and simulator, disposable qualification library, capability matrix and signed-beta run sheet. |
| B5-01–05 / KRMA-1372–1376; P5B / KRMA-1377 | Authorized signing, physical/device/provider checks and final release evidence on the distributed build. |

No account, Apple certificate, physical device, local camera photo or supervised Mac display is
a prerequisite to the P1–P4 required lanes. The P0-02 audits and isolated prototypes establish a
starting point for the integrated implementation, whose compilation, test discovery and runtime
behavior must be demonstrated by P1.

## Local and hosted commands for Phase 1

Use Xcode 27+ with Swift 6, arm64 host/device/simulator and the product deployment targets at 26.0.
Use the existing `xcode-27` runner label from `.github/workflows/ci.yml` initially. A hosted image
may have different installed runtimes from the development Mac. P1-12 must capture actual hosted
inventory and record an explicit available phone/tablet runtime pair in the workflow. Missing
destinations, runner acquisition/cancellation, unsupported runtime, failure to boot, zero tests,
or missing result bundle are incomplete gates. Report these distinctly from a failed assertion and
rerun the affected check after recovery. Do not infer test coverage from a successful build.

### Destination selection and artifact contract

Proposed single script entry point for P1-12: `scripts/ci-mobile.sh build|test|smoke|verify` (to be
created). Run from the project root. `build` runs the generic device and generic simulator Release
builds. `test` runs the portable Debug test plan for each selected device. `smoke` runs the native
Debug UI suite for each selected device. `verify` validates actual bundle and platform invariants
after build. All return nonzero on required failure and retain diagnostics. The equivalent direct
commands below define the behavior.

- Set `KROMORA_MOBILE_RUN_DIR` to a unique path below `artifacts/mobile-ci/` (ignored by Git),
  for example the commit + CI run attempt, or the DispatchGraph issue + local attempt. Create it
  before writing logs. A rerun uses a new directory so existing xcresult bundles remain intact.
- Print toolchain/host, `git rev-parse HEAD`, `swift package dump-package`,
  `xcrun simctl list -j devices available`, `xcrun simctl list runtimes`,
  and `xcodebuild -project Kromora.xcodeproj -list` / `-showdestinations -scheme KromoraMobile`
  in the run record. Record the selected simulator model, OS/build and ID.
- Provision dedicated disposable phone and iPad simulators from the configured runtime and model
  in CI (use `xcrun simctl create` after validating the runtime/type from `simctl list`). Local
  callers select dedicated simulator IDs via `KROMORA_PHONE_SIM_ID` and `KROMORA_PAD_SIM_ID`.
  The initial local pair is iPhone 17 Pro and iPad Pro 13-inch (M5), iOS/iPadOS 26.5.
  Explicitly check that each ID is available under the configured runtime and is an eligible
  Xcode destination. Boot if needed and use `xcrun simctl bootstatus "$sim_id" -b` before tests.
  Run simulator tests serially within a job, with separate derived data and result bundles per
  destination. Tear down only simulators created by that run. Never erase a person's simulator.
- Set the script's shell to fail on command errors and pipeline failures (`set -euo pipefail`).
  Capture complete command output to a corresponding log, record the real exit code and inspect
  result bundles using `xcrun xcresulttool get test-results summary --path <result.xcresult>` and
  `xcrun xcresulttool get test-results tests --path <result.xcresult>`. Expected test inventory,
  executed counts, assertions, failures and skips must be accounted for. No automatic retry that
  masks a failure. Retain initial and retry evidence for infrastructure or flake diagnosis.

### Generic build (unsigned)

Proposed production scheme and executable come from P1-06. These commands are for use once that
scheme exists. They deliberately avoid `-allowProvisioningUpdates` and account dependencies.
From the root, in a shell with the run directory configured:

```sh
set -euo pipefail
run_dir="${KROMORA_MOBILE_RUN_DIR:?set a fresh run directory}"
mkdir -p "$run_dir"
for sdk_kind in device simulator; do
  if [ "$sdk_kind" = device ]; then
    destination='generic/platform=iOS'
  else
    destination='generic/platform=iOS Simulator'
  fi
  xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile \
    -configuration Release -destination "$destination" \
    -derivedDataPath "$run_dir/$sdk_kind" \
    -resultBundlePath "$run_dir/$sdk_kind.xcresult" \
    CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES build \
    2>&1 | tee "$run_dir/$sdk_kind.log"
done
```

The expected products are in `device/Build/Products/Release-iphoneos/` and
`simulator/Build/Products/Release-iphonesimulator/` beneath the run directory. P1-12 captures
resolved build settings and uses the actual `TARGET_BUILD_DIR` and `FULL_PRODUCT_NAME` to find
the app, executable and resource bundles. Assert each product is arm64 and built for its actual
destination via `xcrun vtool -show-build` / `lipo -archs`, with minimum OS 26.0, matching bundle
identity and families, correct SwiftPM resources (Look manifest/payload, destination-specific
Metal libraries), and no AppKit-linked mobile code. Check loader-level resource/kernel tests on
simulator. Keep the warning budget for sources and tests: also inspect Swift diagnostic locations
in captured output for compiler warnings that escaped promotion, as in the host warning gate.

### Common simulator tests and mobile smoke

P1-07 supplies shared scheme `KromoraPortableTests` (or records the exact package-generated
test scheme/container if Xcode requires that) and `KromoraMobileUITests` in the native app
scheme. P1-12 uses those verified names. The planned commands for each of the selected IDs are:

```sh
for form in phone pad; do
  if [ "$form" = phone ]; then
    sim_id="${KROMORA_PHONE_SIM_ID:?select phone simulator}"
  else
    sim_id="${KROMORA_PAD_SIM_ID:?select iPad simulator}"
  fi
  xcrun simctl bootstatus "$sim_id" -b
  xcodebuild -project Kromora.xcodeproj -scheme KromoraPortableTests \
    -configuration Debug -destination "platform=iOS Simulator,id=$sim_id" \
    -derivedDataPath "$run_dir/common-$form" \
    -resultBundlePath "$run_dir/common-$form.xcresult" \
    -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO \
    SWIFT_TREAT_WARNINGS_AS_ERRORS=YES test 2>&1 | tee "$run_dir/common-$form.log"
  xcodebuild -project Kromora.xcodeproj -scheme KromoraMobile \
    -configuration Debug -destination "platform=iOS Simulator,id=$sim_id" \
    -derivedDataPath "$run_dir/smoke-$form" \
    -resultBundlePath "$run_dir/smoke-$form.xcresult" \
    -parallel-testing-enabled NO -only-testing:KromoraMobileUITests \
    CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES test \
    2>&1 | tee "$run_dir/smoke-$form.log"
done
```

Use each test invocation with `-enumerate-tests -test-enumeration-format json
-test-enumeration-output-path <inventory.json>` in a distinct enumeration run to compare plan
membership against the expected portable/smoke suites. P1-07 records the actual list and P1-12
checks discovery against the expected suite-method identities. Include all portable deterministic
tests as they become available. Keep real GPU/engine tests serialized and explicitly classified.
An app boot is necessary but insufficient for smoke: XCUITest must assert launch, adaptive shell
and observable workflow state with a disposable generated library. In P1, assert Library/Review/
Edit routing, selection restoration and an accessible shell control using the implemented shared
state or documented fixture injection. Advance the suite as actual features land:

- Import generated original through a deterministic staging adapter and verify membership,
  cancellation and partial failure. Test culling and restore of filter/selection.
- Navigate to Edit, change an adjustment, verify shared undo and persistence after relaunch;
  test orientation, compact/regular layout, compare and accessibility labels/numeric actions.
- On P4 beta, run actual mask/retouch, history, single/batch export and transfer/restore workflows,
  including interruption and retry. Inspect original hashes, stable asset/revision identity,
  export dimensions/profile and recoverability through shared assertions. Include denied/limited
  authorization and provider error paths via deterministic fakes and supported simulator UI.
- Record intentional form-specific skips individually. A skipped applicable critical workflow must
  have a repair or qualification dependency before its corresponding release gate passes.

Simulator tests use temporary directories/app containers and generated approved input. Set launch
arguments or fixture services only in a test harness; native UI tests must exercise normal shared
workflow operations. No real Photos library, permission approval, or production account is needed.

## Mac regression and test partition

Continue using the existing `.github/workflows/ci.yml` jobs (format, tests-fast, tests-resource,
package, manual smoke) and `scripts/test-affected.sh` under the test policy in `CLAUDE.md`.
For local edits, run affected suites once plus the existing required lane(s) based on the touched
code. For integrated P1/P4 gates and hosted CI, retain:

```sh
scripts/check-swift-format.sh
scripts/ci-tests.sh warning-gate
scripts/ci-tests.sh warning-gate-selftest
swift build
scripts/ci-tests.sh fast
scripts/ci-tests.sh serial
swift build -c release
scripts/app-store-build.sh verify
app_bundle=.build/xcode/Build/Products/Release/Kromora.app
scripts/verify-app-icon.sh "$app_bundle"
scripts/verify-app-signature.sh "$app_bundle"
scripts/verify-xcode-app.sh "$app_bundle"
git diff --check
```

The existing Mac packaging job also checks that packaging changes no tracked or unexpected
untracked files. Mac manual smoke uses the disposable profile with
`KROMORA_SMOKE_DISPOSABLE_PROFILE=1 scripts/smoke-macos-app.sh "$app_bundle"` on an accessible
WindowServer, per current policy. A display-unavailable exit 2 is deferred. Use the existing
identity/optional gates under their documented conditions, and real display/performance captures
only for release qualification according to `CLAUDE.md`.

P1-07 partitions the 359 Swift files presently in `Tests/KromoraKitTests/` by actual dependency
closure, following the [P0-02 blocker ledger](ios-api-build-audit.md) and
[shared architecture test design](shared-mobile-architecture.md#test-organization):

| Target | Scope and starting inventory |
| --- | --- |
| `KromoraKitTests` (SwiftPM, Mac + iOS simulator) | Value codecs, unknown field round-trip, identity, package/transaction/fault injection, selection, history, crop/mask math, fake-engine coordinators and portable render tests. Start with `EditDocumentTests`, `EditDocumentIdentityTests`, `PackagePathTests`, `RAWDevelopSettingsTests`, `RenderRequestTests`; port transitive fixture dependencies before moving suites. |
| `KromoraMacTests` (SwiftPM, host only) | AppKit scenes/windows, menu/keyboard routing, panels, desktop adapters, Mac security scope/lease/process policy, host source-tree/project/invariant checks, and host-only optional benchmarks. Include indirect dependencies and host subprocess or source-path consumers even if there is no AppKit import. Full-file platform guards keep Mac-only files out of iOS compilations. |
| `KromoraMobileUITests` (Xcode) | Native app launch, navigation/input, layout/orientation, app lifecycle and permission/transfer UI with controlled fixture state. |
| Test-only support | Extract portable fixture builders and fake collaborators from `Fixtures.swift`, `FakeRenderEngine.swift`, `FakeSheets.swift` as their dependencies permit. Share through test-only code and resources, keep internal-model-dependent helpers with consuming suites, preserve `Bundle.module` lookup. No duplicate canonical fixture or production API solely for testing. |

Save the before/after `swift test list` and `scripts/ci-tests.sh verify` output. Every original
suite/method remains discoverable on Mac exactly once in fast, serial or optional (existing
exclusions intact). Audit mixed suites at method granularity. Update `scripts/test-affected.sh`
to discover both test directories and map changed shared types to their dependent test targets,
and verify example filters from both. Mac-only tests stay out of the simulator plan. A real
simulator build of all portable test code verifies indirect platform dependencies; enumeration
and results verify actual execution. Extend the manifest/launcher/Swift 6/no concurrency escape
hatch checks in `PackageSettingsTests` and `XcodeProjectInvariantTests`, resource/kernel checks
and coordinator ownership gates as outlined in the shared architecture note.

### P1-07 outcome (KRMA-1311, 22 December 2026)

Implemented as the `KromoraPortableTests` and `KromoraMobileUITests` bundles in `Kromora.xcodeproj`; the commands,
exclusion rules and skip reasons are in [Testing](../operations/testing.md#portable-ios-tests-and-the-mobile-shell-smoke).
What differs from the proposal above, and what P1-12 inherits:

- **One SwiftPM test target, not two.** `KromoraMacTests` was not created. `Tests/KromoraKitTests` stays whole, so
  Mac discovery is identical (3,638 identifiers before; the same plus the 12 methods of `MobileTestPartitionTests`
  after; no duplicates; `scripts/ci-tests.sh verify` still partitions into disjoint lanes). The iOS side compiles the
  same folder minus a recorded exclusion list. A second SwiftPM target cannot share `Fixtures.swift` without a
  support library that `@testable import`s the module, which a release build cannot compile, and moving files would
  put each through the changed-files format gate. `scripts/test-affected.sh` therefore needed no change.
- **The package scheme was not usable.** A package's test targets are absent from the PIF graph when the package is a
  dependency of the project, so a project scheme cannot run them and `xcodebuild -scheme KromoraKit` produces an empty
  `xctestrun`. The Xcode unit-test bundle is the working route; its scheme and the two plans are shared.
- **Two plans.** `KromoraPortableTests` (default) is the value, codec and model lane, about eight minutes per form
  factor on a loaded host. `KromoraPortableRender` adds the real-engine serial lane. A required CI lane should run the
  default plan on both form factors and decide separately whether to run the render plan on a schedule.
- **Observed**, iOS 26.5, iPhone 17 Pro and iPad Pro 13-inch (M5): default plan 1,504 tests per form factor (1,502 passed,
  2 retired-scanner skips, 0 failed); shell smoke 3 of 3 on each; render plan's extra 364 tests on the iPhone only
  (361 passed, 3 skipped). Unsigned Release device and simulator builds and `scripts/verify-mobile-app.sh` still pass,
  as does `scripts/app-store-build.sh verify`.
- **For P1-12.** (1) The skip lists were generated once from the `serial_filter` and `optional_filter` expressions in
  `scripts/ci-tests.sh`; the lane audit should enumerate each plan (`test-without-building -enumerate-tests`) and fail
  when an optional-lane test is enabled or the plan names a test that no longer exists. (2) A simulator test can stall
  synchronously, and test timeouts do not interrupt that; run with a wall-clock limit around `xcodebuild` and treat an
  expired limit as an incomplete gate. (3) Never rerun a hung test silently: one race (`VirtualCopyMetadataCoordinatorTests`)
  and one 560 s stall are recorded as skips with reasons instead.
- **Open findings** for P1-09 and P3-01, with no device evidence yet: the tone-curve table-lookup kernel renders white
  and Vision cannot create an inference context on the simulator. (The tone-curve finding was later fixed by
  KRMA-1315: the kernel passed a pixel coordinate to `sample` without `samplerTransform`.)

### P1-12 outcome (KRMA-1312, 22 December 2026)

Implemented `scripts/ci-mobile.sh` as the single local/hosted entry point
(`build|verify|audit|test|smoke|all`) and the hosted `mobile` job in `.github/workflows/ci.yml`.
The Mac gates and `scripts/test-affected.sh` are unchanged. What P1-12 adds over the proposal
and the P1-07 inheritance:

- **Reproducible artifact paths.** Each run uses a fresh `artifacts/mobile-ci/<run>` directory
  (`KROMORA_MOBILE_RUN_DIR` in CI is `<sha>-<run_id>-<attempt>`), holding `environment.txt`,
  per-command logs, build settings, enumeration inventories, result bundles, `steps.jsonl` and
  `verification.json` with repository-relative paths. The hosted job uploads that allowlist
  (logs, JSON/text records, `.xcresult`) retained for 30 days.
- **Destination contract.** Provided `KROMORA_PHONE_SIM_ID`/`KROMORA_PAD_SIM_ID` simulators are
  validated and booted, never erased. Otherwise disposable simulators are provisioned from the
  pinned model pair on `KROMORA_MOBILE_RUNTIME_ID` when set, else the newest runtime >= 26.0
  offering both models; the workflow pins the models and records the selected pair in the run
  evidence. Only simulators the run created are deleted.
- **Lane audit.** `ci-mobile.sh audit` enumerates the full portable inventory and both plans and
  fails on stale `skippedTests` entries, serial-lane tests enabled in the default plan,
  optional-lane tests enabled in either plan, or loss of the roadmap common suites, comparing
  against the live `serial_filter`/`optional_filter` in `scripts/ci-tests.sh`.
- **Incomplete is not pass.** Every `xcodebuild` runs under a wall clock (the KRMA-1311 stall);
  expiry, a missing/ineligible destination, zero executed tests or a missing result bundle exit
  3 and are recorded as `incomplete` in `verification.json`. There is no automatic retry.
- **Verification breadth.** `build` runs the generic Release device/simulator builds unsigned
  with warnings as errors, a Swift-warning scan, resolved-settings checks (Swift 6.0,
  deployment 26.0) and `verify-mobile-app.sh` per bundle; `verify` re-checks the bundles and
  their linked libraries (no AppKit/Cocoa), the zero-dependency package manifest, and the host
  `MobileTestPartitionTests`/`XcodeProjectInvariantTests`/`PackageSettingsTests` suites.

Local CI-equivalent evidence (KRMA-1312, `scripts/ci-mobile.sh all` plus a test/smoke rerun in
the same owned run directory after the destination-cache fix, iOS 26.5, iPhone 17 Pro + iPad
Pro 13-inch (M5), unsigned, Xcode 27.2): generic device and simulator Release builds passed and
both bundles verified; host invariant suites passed (51 tests); the lane audit passed (1,876
portable tests enumerated; default plan enables 1,505, render plan 1,789) after it caught and
KRMA-1312 removed one stale skip (`RenderStackTests` in the default plan, whose file is
membership-excluded from the bundle); the portable default plan executed 1,504 tests on each
form factor (0 failed, 2 skipped, the retired scanner's `XCTSkip`); shell smoke passed 3 of 3
on each. Evidence under `artifacts/mobile-ci/krma-1312-local3/` (`verification.json`,
`steps.jsonl`, inventories, logs, result bundles); disposable simulators were deleted by the
script. The runtime-unset auto-selection path (the hosted default) was validated against the
captured simulator inventory and a live smoke run. The provided-simulator-ID path shares the
same ensure/validate/boot code as provisioning and was not separately executed; no existing
simulator was booted or modified for this ticket. Hosted execution on the `xcode-27` image is
not claimed: the first hosted run's inventory (recorded by the job's first step and
`environment.txt`) is where the runtime pair gets pinned.

### P1-08 outcome (KRMA-1313, 22 December 2026)

Integrated portable-foundation gate on revision `14f37df1` (the `scripts/ci-foundation.sh`
entry point below, on the landed KRMA-1312 foundation `fd3e73fa`), Xcode 27.2, macOS 27.2.1,
Swift 6.4.2, unsigned, iOS 26.5 simulators (iPhone 17 Pro + iPad Pro 13-inch (M5),
auto-selected runtime, disposable simulators deleted after the run — none remain). Evidence in
`artifacts/foundation-gate/krma-1313-14f37df1/` and
`artifacts/mobile-ci/krma-1313-14f37df1-mobile/` (`verification.json`, `steps.jsonl`, logs,
result bundles).

Reusable entry point for Phase 2 and later (new in this gate, orchestrates the existing scripts,
duplicates none of their logic; `MobileTestPartitionTests/testFoundationGateEntryPointStaysWired`
keeps it wired):

```sh
scripts/ci-foundation.sh mac      # Mac development + production gates
scripts/ci-foundation.sh mobile   # scripts/ci-mobile.sh all
scripts/ci-foundation.sh all      # mac, then mobile
```

Exact gate sequence run for this outcome (the wrapper's `mac` steps, then `mobile`; step
numbers are its steps in order):

```sh
scripts/check-swift-format.sh                    # 1 changed Swift file, clean
scripts/ci-tests.sh warning-gate                 # zero-warning build, clean
scripts/ci-tests.sh warning-gate-selftest        # pass
scripts/ci-tests.sh verify                       # 3,652 total: 2,644 fast / 893 serial / 115 optional, disjoint
scripts/ci-tests.sh fast                         # see host-load note below
scripts/ci-tests.sh serial                       # 893 tests, 1 skipped, 0 failures
scripts/app-store-build.sh verify                # Release production build + bundle verification, pass
scripts/verify-app-icon.sh .build/xcode/Build/Products/Release/Kromora.app
scripts/verify-app-signature.sh .build/xcode/Build/Products/Release/Kromora.app
git diff --check
scripts/ci-mobile.sh all                         # via `ci-foundation.sh mobile`
```

Mobile half (`ci-mobile.sh all`, exit 0): generic Release iOS device + iOS Simulator builds
passed unsigned with warnings as errors and both bundles verified by `verify-mobile-app.sh`;
`verify` passed (Swift 6.0/deployment 26.0 settings, no AppKit/Cocoa linked, zero package
dependencies, 52 host invariant tests incl. the new foundation-gate wiring test); lane audit
passed (1,876 portable tests enumerated; default plan enables 1,505, render plan 1,789); portable
default plan executed 1,504 tests on each form factor (0 failed, 2 skipped); shell smoke 3/3 on
each. Exit 3 was not reported.

Host-load note (fast lane): the single parallel `scripts/ci-tests.sh fast` execution on this
development host did not complete cleanly — 2,625 of 2,644 tests passed and 19 failed only after
307–804 s with package-writer lease expiry / heartbeat timeouts (suites in
`artifacts/foundation-gate/krma-1313-14f37df1/fast-failures.txt`). The host was saturated during
that run (load average 20–74 on 10 cores, ~4.8 GB swap used, Spotlight/media analysis consuming
multiple cores); the same 19 methods pass on a focused serial rerun in 0.6–30 s each
(`test-fast-rerun.log`, exit 0), i.e. every fast-lane test passes on this revision, but not in
one parallel execution on this loaded host. The clean parallel-lane pass is hosted-CI evidence
(`xcode-27` fast job) and is not claimed from this local run; no code defect was found and no
follow-up repair is owed. Do not raise lease TTLs or suppress these failures to make a loaded
local run green.

Not claimed: hosted `mobile`/`fast` execution (nothing was pushed; git mode is manual),
the provided-simulator-ID path in `ci-mobile.sh` (disposable simulators were used and deleted),
or the portable render plan (the gate runs the default plan on both form factors, as P1-12
defined; the two known simulator render divergences stay recorded under KRMA-1311/P3-01).
No build defect required a follow-up fix.

## Build and privacy checks

P1-12 adds bundle/setting verification to the mobile job, preserving the Mac entitlement and
signature checks. P4-15 fills in the final privacy and capability checks from the
[release preparation audit](mobile-release-preparation.md#capability-and-privacy-checklist):

- Read built Info.plist (`plutil -lint` and typed property-list checks), not just the source
  template: bundle ID `com.last8.kromora.photo`, marketing/build versions, iPhone/iPad family,
  deployment target, supported orientations, icons, package UTI, and used Photos read/add purpose
  strings. Verify package resources and that the macOS launcher/settings/entitlements are isolated.
- Inspect actual mobile executable dependencies, resources and source call sites including shared
  code and linked code. Start with preferences, file timestamp/attribute and capacity calls,
  uptime, and keyboard API audit in P0-01. Maintain a category / call site / purpose / derived data
  destination / approved reason ledger. Re-evaluate when an API or data flow changes.
- Check `PrivacyInfo.xcprivacy` at the built iOS app root and applicable linked bundles; syntax
  check each with `plutil -lint`, validate expected key types, allowed category/reason combinations,
  required categories and collection/tracking fields using the reviewed ledger. Empty declarations
  are valid only where supported by actual behavior. Keep timestamps and device observations
  appropriately local and avoid sensitive fields in test/CI evidence. See Apple's current
  [required reason policy](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api)
  and [manifest placement](https://developer.apple.com/documentation/bundleresources/adding-a-privacy-manifest-to-your-app-or-third-party-sdk).
- Test access requests in context, denial, limited/revoked grants and add-only behavior through
  feature tests; physical Photos and File Provider behavior belongs to B5-04. Audit actual
  background/capability needs against the checked-in mobile entitlements and usage descriptions.
  Unsigned build inspection validates declarations and product structure. At B5-01/P5B validate
  signed archive/profile and effective entitlements, distribution identity and no debug-only
  `get-task-allow`, generate and review Xcode's bundled privacy report, and reconcile both
  platforms' [App Store privacy answers](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy/).
  Inspect actual off-device data flows and encryption responses before owner-approved submission.

## Evidence and reporting

Hosted job retains logs and xcresult bundles on success or failure and uploads the explicit
evidence allowlist from the run directory under a unique run/attempt key. Retain for the same
period as the repository's CI artifacts (P1-12 sets an explicit retention period, proposed 30 days).
Store `environment.txt`, `build-settings-*.txt`, `inventory-*.json`, per-command logs and xcresult,
and a `verification.json` recording revision/configuration, toolchain/OS/model, command,
exit status and result path, test inventory, count of pass/fail/skip, failure attribution and
rerun outcome. Capture a screenshot of each critical shell state in UI result attachments. On
P4-17 retain the actual unsigned Release products and manifest/hash of approved beta fixtures,
with a reproducible unpack/sign/install/run guide. Preserve the final candidate and evidence
through P5 release qualification. Keep DerivedData/intermediates out of uploaded artifacts.

Use `docs/research/evidence/` for small stable summaries, approved comparison outputs and curated
screenshots when needed as durable research evidence. Store bulky local output under
`artifacts/mobile-ci/<run>/`; for supervised work use `artifacts/mobile-qualification/<build>/<B5-issue>/<device-tier>/`.
Report in the owning issue with project-relative locations, build hash and evidence reference.
Raw licensed files, personal Photos content, credentials, UDIDs/serials, account metadata and
private provider paths stay in controlled local storage; sanitize logs/screenshots and do not
upload them to shared CI. Report actual commands and exit codes, skipped reasons, known limits
and per-workflow results. A later revision or signed build must link its own evidence.

## Observed environment and inventory

Audited revision `8951fc52c0d3f7f9bd7cc7d1ea38f5ccbcb5f3f6`. Working host MacBookPro18,3
(Apple Silicon, 16 GiB), macOS 27.2.1 (26B131), Xcode 27.2 (27B52), Swift 6.4.2, macOS,
iphoneos and iphonesimulator SDKs 27.2. The product project currently lists the Kromora target
and Kromora/KromoraKit schemes; Package.swift declares macOS only. MobileEditor is an isolated
prototype with a MobileEditor and MobileEditorUITests target.

| Inventory (local, 2026-12-21) | Availability and implications |
| --- | --- |
| iOS/iPadOS simulators | Installed runtimes 26.0, 26.2, 26.4 (26.4.1), 26.5 and 27.0; older 18.1/18.2/18.5 installations fall below deployment. Eligible model types include iPhone 17/17 Pro/16e (26.0), iPhone 17 Pro/17e (26.5), iPhone 18 Pro (27.0), iPad (A16), iPad mini (A17 Pro), iPad Air (M3/M4) and iPad Pro (M4/M5). P0-08 ran 26.5 iPhone 17 Pro and 13-inch M5 iPad Pro. Use 26.0 and a current supported runtime for beta expansion. |
| Physical mobile | Read-only CoreDevice enumeration reported an available paired iPhone 17 Pro (OS build 24B156). Access, installation, exact OS marketing version, available storage, battery state and authorization to use it for beta remain unconfirmed. No physical iPad was listed. No physical tests executed here. |
| Physical Mac | Local Apple Silicon Mac host is available for unattended checks. Other Mac tiers/display calibration and a supervised capture session are to be arranged for release. |
| Accessories/services | Pencil, keyboard/trackpad, card reader, external SSD, camera card, spare test-device storage, Photos with limited/adjusted/cloud-only assets, iCloud/third-party provider accounts, developer signing and TestFlight access were not verified. Select and confirm at B5. |
| Checked-in deterministic inputs | Generated `Tests/KromoraKitTests/Fixtures.swift`, package compatibility helpers, 8 provenance-manifested AI photo-intelligence JPEGs and 12 Metal kernel RGBA goldens under `Tests/KromoraKitTests/Resources/`; shared StarterLooks resources. Prototypes generate their own chart, media and package samples. Available to required CI with repository checkout. |
| Local licensed inputs | In this worktree `realworldtest/` contains only README. Main checkout's ignored `realworldtest/` contains 5 ARW, 3 DNG, 1 JPEG and 1 cube file; `KROMORA_RAW_FIXTURE_DIR` unset. P0-04 previously tested `DSC00324.ARW`, `IMG_0206.DNG` (iPhone 14 Pro ProRAW) and `IMG_0695.DNG` (iPhone 17 Pro ProRAW). Inventory is presence by extension and prior probe identification, not a new decode. Use the opt-in fixture directory with the licensing policy in its README. |
| Fixture gaps for B5 | Need approved camera RAW families (e.g. CR2/CR3, NEF, RAF, ORF, RW2 as supported), mosaic and linear DNG, 48 MP ProRAW, 45–60+ MP RAW, representative HEIF/JPEG/TIFF/orientation/wide-gamut/alpha combinations, Photos RAW+JPEG/adjusted/cloud-only assets, large batches and versioned portable libraries. Some formats can be generated; actual camera/provider/large workload claims require representative real inputs. Qualify exact decoder/RAW family and record hashes, dimensions, camera and usage rights. |

Inventory commands were `sw_vers`, `uname -m`, `sysctl -n hw.model hw.memsize`,
`swift --version`, `xcodebuild -version`, `xcodebuild -showsdks`, `xcrun simctl list devices available`,
`xcrun simctl list runtimes`, `xcrun devicectl list devices`, `xcodebuild -project Kromora.xcodeproj -list`,
and `xcodebuild -project Prototypes/MobileEditor/MobileEditor.xcodeproj -list` and
`-scheme MobileEditor -showdestinations`. The generic iOS and simulator SDK destinations and
eligible arm64 simulator models were present. `xcodebuild -help` confirmed test-enumeration,
result-bundle and parallel-testing options. Source/fixture counts came from Git inventory and
local directory listing. Hosted image provisioning and full production mobile gates remain
P1-12 work.

## Observed build and simulator command check

To validate the xcodebuild/result-bundle pattern on the current tree, rerun the isolated editor
prototype rather than extrapolate from a production scheme that has yet to be implemented.
The following equivalent reproduction uses a fresh run directory and dedicated temporary
simulator (the test invocation boots the selected simulator itself):

```sh
set -euo pipefail
run_dir=artifacts/mobile-ci/krma-1297-repro
mkdir -p "$run_dir"
project=Prototypes/MobileEditor/MobileEditor.xcodeproj
xcodebuild -project "$project" -scheme MobileEditor -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$run_dir/device" \
  -resultBundlePath "$run_dir/device.xcresult" CODE_SIGNING_ALLOWED=NO build \
  2>&1 | tee "$run_dir/device.log"
xcodebuild -project "$project" -scheme MobileEditor -configuration Release \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$run_dir/simulator" \
  -resultBundlePath "$run_dir/simulator.xcresult" CODE_SIGNING_ALLOWED=NO build \
  2>&1 | tee "$run_dir/simulator.log"
sim_id=$(xcrun simctl create KRMA-1297-smoke-repro 'iPhone 17 Pro' \
  com.apple.CoreSimulator.SimRuntime.iOS-26-5)
trap 'xcrun simctl delete "$sim_id"' EXIT
xcodebuild -project "$project" -scheme MobileEditor -configuration Debug \
  -destination "platform=iOS Simulator,id=$sim_id" -derivedDataPath "$run_dir/test" \
  -resultBundlePath "$run_dir/smoke.xcresult" -parallel-testing-enabled NO \
  -only-testing:MobileEditorUITests/StateTests \
  -only-testing:MobileEditorUITests/WorkspaceTests/testAdaptiveWorkflow \
  CODE_SIGNING_ALLOWED=NO test 2>&1 | tee "$run_dir/smoke.log"
xcrun xcresulttool get test-results summary --path "$run_dir/smoke.xcresult"
xcrun xcresulttool get test-results tests --path "$run_dir/smoke.xcresult"
```

The actual run used `artifacts/mobile-ci/krma-1297/` and captured command logs and result bundles:

| Check | Observed result |
| --- | --- |
| Unsigned generic device Release | Passed, exit 0 on confirmation run (`device-confirm.xcresult`). Initial Xcode build result succeeded, but the surrounding zsh wrapper failed assigning its read-only status variable. Repeated with corrected shell exit handling. |
| Unsigned generic simulator Release | Passed, exit 0 (`simulator.xcresult`). |
| Product inspection | Both built Info.plists report minimum OS 26.0, families 1 and 2. Both executables arm64, `vtool` platform IOS and IOSSIMULATOR respectively, SDK 27.2 / min OS 26.0. Both build summaries report zero errors and zero indexed warnings; AppIntents metadata-skip notes appeared in logs, with no Swift source warnings. |
| iPhone 17 Pro simulator, iOS 26.5 (23F77), Debug | Passed, exit 0, five XCTest cases, 0 failures/skips (`smoke.xcresult`). All four StateTests (selection restore, exposure grouping, centroid resize, input policy) and WorkspaceTests/testAdaptiveWorkflow passed. xcresulttool summary and individual case results inspected. |

Deleted the disposable simulator after the test. Prior accepted P0-08
[verification evidence](evidence/mobile-editor-krma-1292/verification.json) reports six passed,
one expected iPad-only skip on iPhone 17 Pro and seven passed on iPad Pro 13-inch (M5), both on
26.5. The current run samples the phone workflow and does not repeat that full prototype matrix.
These results demonstrate the unsigned command path, destination-specific linking, test selection
and result reporting. Integrated KromoraPortableTests/KromoraMobile tests, Mac regression lanes
and production packaging are future implementation gates. No product sources changed for P0-11;
the existing repository policy requires no Swift test lanes for documentation-only edits.

## Physical qualification (Phase 5A)

Run on the exact signed beta (and final distributed build for P5B), using disposable test
libraries and approved fixtures. Record model/chip/memory tier, actual OS/build, app version/build,
revision, fixture manifest SHA-256, scenario and settings, environment (power, storage,
temperature, connection and peripherals as applicable), pass/fail/unavailable with logs and
evidence. Select actual model coverage and OS 26 minimum/current shipping coverage at B5-01:

| Required representative tier | Current readiness |
| --- | --- |
| Oldest supported or measured lowest-memory iPhone; typical iPhone; high-resolution/refresh Pro iPhone | One paired 17 Pro discovered. Older/typical device and OS 26 coverage unconfirmed. |
| Compact iPad, entry non-M iPad, M-series iPad Pro | Physical access missing from observed device list. Need Pencil-compatible units and keyboard/trackpad. |
| Apple Silicon Mac | Local control host available; exercise identical package, original and export comparisons. |

Select a reproducible set across each tier and OS floor/current OS. Record gaps before starting;
where access is absent at the B5 gate, the owner records a Human blocker for the precise device,
provider, fixture or other action (or split an independent tier into a linked qualification
issue). The simulator results and generic link builds do not satisfy physical qualification.
Do not change supported scope to get a passing report.

| Owning physical ticket | Procedure and pass evidence |
| --- | --- |
| **B5-01 / KRMA-1372** — signing/installation | Follow [release preparation checklist](mobile-release-preparation.md#b5-01-krma-1372-account-and-signed-beta-confirmation). Confirm team, existing record, app ID, eligibility and owner authorization; create separate signed archives, inspect actual provisioning and entitlements, validate archive/install/launch on iPhone, iPad and Mac and record exact TestFlight builds and OS/models. Verify Mac update/acquisition continuity and universal purchase eligibility, with purchase/redownload proof when available. Account and signing access pending. |
| **B5-02 / KRMA-1373** — render/resource | Follow [physical render procedure](mobile-render-feasibility.md#b5-02-physical-procedure-krma-1373). For every tier run identical approved RAW/ProRAW/standard source + document + Look/mask/retouch/crop matrix, compare full-resolution dimensions, tags, pixel/geometry/perceptual metrics within documented tolerances against Mac, ensure missing capabilities report explicit outcomes and preserve recipes. Measure cold/warm first/confirmed frame, input latency, peak footprint, export rates, cancellations, pressure, low power and thermal behavior in Release, establish conservative tier budgets with sample counts. Qualify background GPU specifically before enabling it. No device performance measured in Phase 0 CI. |
| **B5-03 / KRMA-1374** — lifecycle/recovery | Follow [physical durability procedure](mobile-package-durability.md#b5-03-physical-qualification-procedure-krma-1374). Seed a disposable library and checkpoint acknowledged revisions/hashes. Repeatedly lock, background, suspend, force quit, relaunch, interrupt import/export/transfer and journal steps; exercise protected data, low space/memory, update, lease expiry and any enabled background expiration. Verify exactly one valid writer, every acknowledged edit retained, stable identity/original hashes, actionable errors and retry without partial output promotion. Preserve before/after state and interruption logs. |
| **B5-04 / KRMA-1375** — Photos/Files/transfer | Follow [physical import protocol](mobile-original-import.md#b5-04-physical-qualification-protocol). Import real RAW+JPEG, ProRAW, adjusted/cloud-only/limited and denied/revoked Photos resources, compare explicit selected original SHA-256, metadata and RAW identity; cancel offline retrieval and retry. Exercise On My iPhone/iPad, iCloud Drive, approved third-party File Provider, card and external drive, including removal, insufficient space, rename/collision and cancel. Mac → iPad → iPhone → Mac transfer of package with all adjustment families, snapshots, virtual copies, trash, embedded LUTs, unknown fields and independent edits; compare IDs, hashes, revisions, render outputs; divergent copies detected/preserved and interrupted restore rolls back. Provider/account/accessory access pending. |
| **B5-05 / KRMA-1376** — input/accessibility | Follow [physical interaction checklist](mobile-editor-design.md#b5-05-physical-interaction-checklist-krma-1376). Exercise touch arbitration, real/coalesced/predicted Pencil samples, pressure/hover on supported hardware, interrupted stroke, keyboard focus and text entry, pointer/range selection, actual resize/orientation/multitasking, precise controls/compare and display scale/color. Check VoiceOver speech, focus order and adjustments, max Dynamic Type, Full Keyboard Access, Switch Control, contrast, Reduce Motion/Transparency and RTL. Record latency and task completion and defects per model/OS/peripheral. Simulated width preview and synthetic input are existing prototype evidence only. |

A B5 ticket passes when its applicable scenarios have physical evidence and no unresolved
release-blocking finding. Data loss, wrong asset, render corruption, privacy or crash failures,
and unqualified core workflows block the affected release gate. P5B repeats the critical workflow,
transfer, packaging, privacy and accessibility checks on the actual distribution builds, with
release-owner authorization for live App Store operations.
