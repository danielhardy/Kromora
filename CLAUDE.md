# CLAUDE.md — project guidance for AI agents

Kromora targets **macOS 26 (Tahoe) and later on Apple Silicon only**. Prefer current-platform APIs and simplicity over backwards compatibility. Do not implement fallbacks for earlier macOS releases or Intel hardware. Focus on exceptional code quality using the modern API, and recommend current best practices.

Kromora is a native RAW photo editor (**Swift 6 language mode**, SwiftUI + Core Image, **zero third-party dependencies**) with a package-backed Library/Edit/Export workflow. The open package owns library membership, originals, metadata, and edit revisions; folder, Photos, and removable-volume choices are import sources. Local indexes and caches are projections. Existing `EditStore*.store` files remain untouched and are not read as a library fallback. See the [`README`](README.md) for audience, workflow, and limits, [`docs/architecture/application.md`](docs/architecture/application.md) for current coordinator ownership, [`docs/architecture/storage.md`](docs/architecture/storage.md) for durable storage, and [`docs/architecture/package-format.md`](docs/architecture/package-format.md) for the on-disk format.

## Build architecture

SwiftPM is the primary development build system. All application functionality belongs in
`KromoraKit`. The SwiftPM `Kromora` executable is the development launcher, and the Xcode
`Kromora` target is the production launcher. The Xcode project exists only to package `KromoraKit`
as the signed, sandboxed Mac App Store app. Do not add implementation files to the Xcode target. The target's only file source is the synchronized
`Kromora/` folder, and `XcodeProjectInvariantTests` enforces that boundary by requiring
`KromoraApp.swift` to be its only Swift file and the project to list no files by hand. Verify the production app with
`scripts/app-store-build.sh`.

Binary distribution is through the Mac App Store, with TestFlight for prereleases; developers can
build from source using SwiftPM. We do not distribute DMGs or maintain an updater.

## Build / run / test

- Build: `swift build`
- Run (fast iteration; no sandbox/icon): `swift run`
- Production app (icon + App Sandbox): run `open Kromora.xcodeproj`, then run the
  `Kromora` scheme in Xcode.
- Tests: `swift test`. CI runs `scripts/ci-tests.sh fast` for deterministic/model/fake-engine tests
  in parallel and `scripts/ci-tests.sh serial` for Core Image/render and AppKit/UI tests serially.
  RAW-fixture and benchmark methods are opt-in through `scripts/ci-tests.sh optional`, then CI
  builds and verifies the packaged app.

### Test policy for agents (inner loop vs. gates)

The suite is large and the lane audit alone needs a full test-target build. Run focused local checks
in proportion to the change; leave full lanes to CI by default:

1. **While iterating:** `scripts/test-affected.sh`. It maps changed files (vs. `HEAD`, or `--base main`) to
   the covering suites and runs `swift test --filter` on just those. Use `--list` to preview, `--wide` to
   also include suites that only mention a changed type, or name suites/methods directly
   (`scripts/test-affected.sh CropTests/testFoo`). When a test fails, rerun only that
   `Suite/testMethod` until it passes; do not rerun the affected set each time.
2. **Before handoff:** run the affected set once and add focused suites or checks needed for the actual
   behavior and risks, including relevant render or persistence coverage. Inspect the selection: name
   and type matching cannot discover every dependency. Docs and `.dg/` changes need no Swift tests;
   verify scripts with checks relevant to their behavior.
3. **Verification:** independently assess the evidence and acceptance criteria. Verifiers may select
   additional focused tests, integration checks, or a broader lane when a concrete risk, finding, or
   explicit ticket requirement justifies it. Do not repeat an implementer's successful checks by
   default; rerun when independent confirmation or subsequent changes make that useful. Record checks
   actually run and any remaining verification gaps. For committed work, select suites using the
   implementation's base revision or explicit suite names; an empty diff against `HEAD` is not
   evidence that no verification is needed.
   **Simulator runs:** a verifier does not repeat a UI smoke or affected simulator run that already passed on
   the commit under review (check the handoff and `artifacts/mobile-ci/<sha>-*/steps.jsonl`, which must
   show every step `passed`). Run it again only if you changed code or tests it covers, the evidence is
   missing or incomplete, or you have a concrete concern that the run can answer; say which in the report.
4. **Leave to CI:** full `fast`, `serial`, `identity`, `optional`, and `warning-gate` lanes and the full
   suite by default. Run a full lane locally only when explicitly required or justified by a concrete
   risk, failure, or changes to the test infrastructure itself; explain why in the handoff.

Mobile checks follow the same proportion. The hosted `mobile` job owns the full portable plan, the plan audit
and the iPhone/iPad smoke; do not run `scripts/ci-mobile.sh test|smoke|audit|all` for an ordinary ticket. A Mac-only
change needs no mobile run. A change to portable code or tests adds `scripts/test-affected.sh --mobile`, which runs
the affected portable suites on the iPhone simulator in an incremental build, and adds the plan audit or the UI
smoke only when the change touches the plans, the project, the test file set or the iOS platform and mobile app
files. That run is also the per-ticket iOS compile check: run `scripts/ci-mobile.sh build` (device and simulator
Release) only when it ran no simulator step, or for a packaging ticket or phase gate. Run a full mobile
lane locally only for a ticket about the mobile gate itself or an integrated phase gate, and say why in the handoff.
While fixing a failing mobile UI test, rerun only that test with
`scripts/ci-mobile.sh affected --ui Class/testMethod`; run the UI smoke once after it passes and before handoff.

Simulator runs, full test lanes and the packaged build take a per-user lock (`scripts/heavy-job-lock.sh`), so a
second one waits and names the holder. Let it wait: do not bypass the lock, start raw `xcodebuild` beside it, or
restart the waiting job. Exit 75 (exit 3 from `ci-mobile.sh`) means it never ran, which is not a pass. Focused
`swift test --filter` runs and the host half of `test-affected.sh` do not wait.

Run the selected set once per change set, not after every small edit; rerun only failing tests while
fixing them. If `test-affected.sh` finds no covering suite for a new source file, add an appropriate
focused test or document why another targeted check covers it; do not fall back to the full suite. For such a file
the script runs only a small core set and prints a note; that note is a gap to close, not coverage.

Plan expensive builds and platform probes before running them: reuse a successful check when it
already covers the requirement, and batch related changes before the final run. Rerun only checks
affected by later changes; a comment-only or other non-behavioral edit does not invalidate an earlier
test run. When testing a probe's failure detection, prefer a small targeted negative check over
repeating the entire platform build where possible. Do not run a second copy of a slow check because
the first is quiet or outlasts a tool call: track its actual process or task and collect its exit status.
If a check times out, confirm it has stopped before retrying, preserve its results, and explain any
unverified requirement rather than repeatedly restarting expensive work.

CI runs on GitHub Actions' arm64 `xcode-27` image with Xcode 27 and the macOS 27 SDK. That hosted
image is currently in preview. The package, app bundle, and distributable still target **macOS 26
(Tahoe) on Apple Silicon**; keep product API usage compatible with that deployment floor. Do not add
`#available` branches, alternate code paths, or universal-binary support to keep an older OS or Intel
Mac working.

**Requires Xcode 27 or newer to build.** Symbols available in the macOS 26 SDK, such as
`CIRAWFilter.isHighlightRecoveryEnabled`, are part of the product baseline. An availability check cannot
supply a symbol the SDK never declared, and this project does not keep a fallback for that case.

## Display-bound benchmarks are rare and release-time

`scripts/run-kromora-capture.sh` (`last-known-frame`, `metal-presentation`, `concurrent-export-editing`)
mounts a real window and needs an unlocked, awake display, so it cannot run unattended and it takes
minutes. It is **release-qualification evidence, not a per-ticket check**:

- Do not run it to verify an ordinary change, a refactor, a fix, or a test. Use the deterministic
  lanes (`scripts/ci-tests.sh fast|serial|identity`) and structural assertions, and prefer a
  window-independent test (real engine and RAW, no `NSWindow`) when a number is needed.
- Cite the numbers already in `docs/research/measurements.md` instead of re-measuring.
  The harness fails fast on a locked or asleep display; that is not a defect to chase.
- Run it only when the ticket is an explicitly supervised performance task that must produce new
  numbers, at most one series of three runs per ticket, with `caffeinate -dimu`, one capture at a
  time. If a ticket's acceptance criteria ask for a capture on a change that cannot move those
  numbers, say so in the ticket and skip it rather than starting a capture.
- The script refuses a repeat run on an unchanged tree unless you pass `--force`; do not pass it to get
  around the guard. A wall-clock miss is a handoff with a profile, not a reason to open a ticket on
  every re-run (see `.dg/decisions/ADR-LKF-001`).

## Swift 6 language mode is on, for every target

`Package.swift` is a 6.2 tools version and declares `.swiftLanguageMode(.v6)` on `KromoraKit`, `Kromora`
and `KromoraKitTests`. Data-race safety is **errors, not warnings**, and the module compiles with **zero** diagnostics
and **zero** escape hatches: no `@unchecked Sendable`, no `nonisolated(unsafe)`, no
`@preconcurrency`. `PackageSettingsTests` fails if any of that changes, because none of it is
observable at runtime.

Practical consequences when writing code here:

- **`deinit` is `nonisolated`.** It can run on any thread, so it may not touch non-`Sendable` stored
  state even on a `@MainActor` class. Teardown that needs the main actor belongs in an explicit
  method the owner calls (a `stop()`/teardown the owning view or coordinator invokes).
- **Closures handed to an unstructured `Task` must be `@Sendable`.** Mark the parameter rather than
  reaching for an opt-out.
- **Keep Core Image graph construction inside `RenderEngine`** (a design rule, not a compiler fact).
  On the current SDK `CIImage` and `CIContext` are `Sendable`; `CIFilter` is not. `RenderEngine`
  still owns every `CIFilter`, `CIRAWFilter`, `CIContext`, and render cache, and Task closures that
  return a `CIImage` (the detached developed-source tasks) are valid because it is `Sendable`. The
  only `CIImage` that leaves the engine is the completed, GPU-backed `sending CIImage?` from
  `makeCIImage`. Otherwise values cross the boundary — `EditDocument`, `ImageSource`, `CubeLUT`,
  `WorkingSpace`, `RenderScale` — plus a `sending CGImage?` or `Data` on the way out.
- If something genuinely cannot be expressed safely, raise it rather than silencing it. The zero-opt-out
  property is what makes "Swift 6 mode is on" mean anything; the mode is trivially satisfiable file
  by file otherwise.

### Observation for UI state

Prefer Swift Observation for new UI-facing state: a `@MainActor @Observable final class`, not
Combine or `ObservableObject`. A view holds the model as a plain stored reference, uses `@Bindable`
where it needs `$model.property` bindings, and owns view-local models with `@State`. Mark stored
implementation details that views never read (tasks, caches, closures, injected collaborators) with
`@ObservationIgnored`. See [`docs/architecture/engineering.md`](docs/architecture/engineering.md#observation)
for the complete rules and rationale.

## Layout

The package is split so the app's code is testable (`@testable` can't import an executable target):

- `Sources/KromoraKit/` — everything of substance (Models, ViewModels, Views). `AppViewModel` remains
  the composition root; `EditorDocumentCoordinator`, `PhotosImportCoordinator`, `PreviewCoordinator`,
  `EditPersistenceCoordinator`, `ExportCoordinator`, `DeriveCoordinator`, Look coordinators, and
  `PhotoAnalysisCoordinator` own focused workflows. `ContentView`, `KromoraCommands`,
  `KromoraAppDelegate`, and `KromoraScene` are `public`; keep the rest internal.
- `Sources/Kromora/` — SwiftPM launcher only (`KromoraApp.swift`).
- `Kromora/` — production packaging inputs only (`KromoraApp.swift`, `Info.plist`, entitlements,
  asset catalog, and `Kromora.icon`). It is the Xcode target's file-system synchronized group, so
  everything in it is built or bundled; keep xcconfigs (`Config/`) and fixtures elsewhere.
  `Kromora.xcodeproj` is at the repo root; always pass `-project Kromora.xcodeproj` to `xcodebuild`.
- `Tests/KromoraKitTests/` — XCTest. **Most fixtures are generated, never committed** (`Fixtures.swift`
  builds `.cube` files and orientation-tagged JPEGs into a temp dir). A small
  set of AI-generated photo-intelligence JPEGs (≤ 5 MB total, each ≤ 500 KB) may be committed under
  the tests target resources with a provenance manifest. Local camera files for the opt-in RAW lane
  belong in the gitignored `realworldtest/` folder and are selected with `KROMORA_RAW_FIXTURE_DIR`
  when stored elsewhere. Keep them out of commits and document the workflow in its README.

When a test needs to exercise private behavior, first consider testing through the existing boundary.
Widen an implementation detail only when that makes the production boundary clearer and the test
needs the seam; document why, and keep test-only helpers in the test target when possible.

Constraints that must hold: **macOS 26 (Tahoe) and later, Apple Silicon only**, **zero third-party dependencies** (Apple frameworks only). Don't introduce SPM/CocoaPods/Carthage deps, and don't add compatibility shims for earlier macOS releases or Intel hardware.

## Agent and workflow safety

- Preserve the user's existing working-tree changes. At task start, inspect and distinguish
  pre-existing changes from work made for the task. Do not stash, reset, checkout over, or revert
  pre-existing changes unless the user explicitly directs you to. If ownership is unclear, leave
  them untouched.
- Tasks explicitly scoped as analysis/spec/review should not edit product source unless the active
  project workflow authorizes localized verification fixes. When parallel agents are explicitly
  requested, give research tasks read-only access; isolate delegated code edits in a separate
  worktree and review them before integration.
- Do not create branches, push, or open a PR unless the user or the active project workflow asks for
  it. Follow the current branch and commit rules below and any more specific instructions in
  `.dg/AGENTS.md` for DispatchGraph work.
- Do not rewrite history or discard work (`reset --hard`, force-push, `stash drop/clear`, deleting
  branches, or equivalent) without explicit user approval.

For an isolated checkout, `scripts/agent-worktree.sh create` prints a temporary worktree path;
remove it with `scripts/agent-worktree.sh remove <path>` after its work has been reviewed.

## Repo conventions

- Default branch is `main`; work on the branch already checked out unless the user or task workflow says otherwise. Keep commits focused and describe the change accurately. Do not add an agent-specific co-author trailer unless requested.
- Build artifacts (`.build/`, ~hundreds of MB), `.DS_Store`, and `.claude/` are gitignored. `CLAUDE.md` is the canonical source for shared project guidance; root `AGENTS.md` points agents to it so tools that discover `AGENTS.md` load the same source rather than maintaining a duplicate.
- [`docs/README.md`](docs/README.md) is the map. Current contracts live in `docs/architecture/` and `docs/product/`. How to build, test, and ship lives in `docs/operations/`. Dated measurements live in `docs/research/` and are not release promises.
- [`docs/architecture/engineering.md`](docs/architecture/engineering.md) records render, resource, persistence, masking, and contributor invariants. Per-change transcripts belong in the PR or DispatchGraph issue.
- [`docs/architecture/application.md`](docs/architecture/application.md) records coordinator ownership. [`docs/architecture/storage.md`](docs/architecture/storage.md) records what a backup must keep.
- [`docs/product/auto.md`](docs/product/auto.md) is the Auto contract. [`docs/research/auto-performance.md`](docs/research/auto-performance.md) is a dated baseline, not a speed promise. [`docs/product/comparison.md`](docs/product/comparison.md) is the comparison contract.
- [`docs/product/looks.md`](docs/product/looks.md), [`docs/operations/packaging.md`](docs/operations/packaging.md), and [`docs/operations/testing.md`](docs/operations/testing.md) are the Looks, release, and verification guides.
