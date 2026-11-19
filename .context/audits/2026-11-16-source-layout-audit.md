# Kromora source layout and module structure audit — 2026-11-16

Planning audit of `main` at `b7c25749`. It is the input for a future series of tickets; it changes no
application code, tests, scripts, configuration, or issue records. The working tree was **not clean**
when this was written (uncommitted edits in `Views/*Inspector*`, `MaskingWorkspace.swift`,
`NeutralOriginSlider.swift`, `TemperatureSlider.swift`, two test files, and `.dg/`). Nothing here
depends on those edits, but Phase 1 moves must not start until they are committed or isolated.

The question audited: **how should `Sources/` and the repo be organized to follow Apple's guidance
for Swift packages and Mac apps, and what exactly would each change touch?** The output is meant to
be cut directly into tickets: every work package below names its inputs, mechanics, acceptance checks,
dependencies, risks, and whether a runner (a Sonnet-class agent) can execute it from the ticket alone.

## Summary

The package-level structure is already close to Apple's recommended shape: a library target holding
all application code, a thin executable, Swift 6 mode, one platform floor, and a separate Xcode
packaging target. The problems are **inside `KromoraKit`**, and they are narrower than a first look
suggests.

1. **The type-based top-level split (`Models` / `ViewModels` / `Views` / `Presentation` / `Platform`
   / `Support`) is the wrong grouping.** `Models/` holds 177 files and 56,881 lines that include the
   render engine, the package transaction code, the Vision analysis stack, and Core Image kernels.
   Nothing in the name tells a contributor what lives there. The project's own architecture note
   already calls it "the package's historical source grouping".
2. **The layering underneath is better than the folder names imply.** Of 734 file-to-file references
   inside `Models/`, only **14** point upward at a view model, a view, or an AppKit adapter, and some
   of those are false positives. Zero `Models` files import SwiftUI. Four import AppKit and are
   allow-listed by `ModelDependencyTests`. The UI-free "core" is one fix list away from being real.
3. **Extracting several SwiftPM modules is not a file-move task.** The core files contain a
   **66-file dependency cycle** spanning render, analysis, masks, edit model, and package I/O. A
   split into `Render`, `Analysis`, `Package`, and `Edit` modules needs real untangling. A **single
   UI-free `KromoraCore` target** is achievable after the 14 upward edges are fixed, and it is the
   only extraction worth planning now. Its cost is mostly access-control work: 263 core types are
   referenced from UI-side code, plus their members.
4. **Moving files is cheap only after one preparatory step.** 17 test files hard-code 29 source
   paths, and 45 test files derive the package root from `#filePath`. A rename-only ticket fails
   unless the tests stop depending on layout first. This is the highest-leverage ticket in the plan.
5. **Several recommendations I made in conversation before this audit were wrong or overstated.**
   They are corrected in the next section so that nobody tickets them.

Recommended order: prepare tests, move files by feature, clean the 14 upward edges, split the four
easiest oversized files, then decide on `KromoraCore` using measured build times. The rest is
optional.

## Corrections to earlier conversation advice

| Earlier suggestion | Finding | Decision |
| --- | --- | --- |
| Stop tracking `.dg/.project/events.jsonl` and `runs.jsonl` because they churn. | `.dg/` is the DispatchGraph ticket store, tracked on purpose, with its own `.gitignore` and `.gitattributes`. The two files are 0.2 MB and 1.9 MB. | **Do not ignore.** No action. |
| Replace committed `.metallib` files with built ones; use `.process` for shaders. | `scripts/build-metal-libraries.sh` documents the rationale: SwiftPM has no Metal build rule for these files, and the app must not compile shaders at runtime. The libraries include Core Image kernels (`.ci.metal`) that need dedicated compiler flags. `MetalKernelParityTests` verifies freshness by checksum. | **Keep as is.** Revisit only if SwiftPM gains a CI-kernel rule. |
| "18 MB of sample photos live in the code target." | `Resources/` is 18 MB, but 17 MB is `StarterLooks` (`.cube` LUTs). `SamplePhotos` is 604 KB. | Size is a repo-weight note, not a structure problem. |
| "Four `Models` files import SwiftUI/AppKit, so `Models` is polluted." | They import AppKit only, and `ModelDependencyTests` already allow-lists exactly those four names. The guard exists. | Replace the name list with a folder rule (T3.7), not a cleanup crusade. |
| "Models is full of misfiled views and coordinators." | Largely true for naming but mostly harmless at runtime. One file is genuinely misnamed (`AutoAnalysisView.swift` declares `AutoCandidateEvaluation`, not a view). Several coordinators sit in `Models/` but are UI-free and belong in a core layer anyway. | Fixed by the feature/role move; one rename ticket. |
| Mirror the layout in `Tests/`. | `scripts/test-affected.sh` globs the test directory flat (`$tests_dir/${stem}*Tests.swift`), and many tests derive the package root by counting `deletingLastPathComponent()` calls. | Do it, but only after T0.2 and T2.1. Lower priority than source moves. |

## Evidence and method

- **Layout facts** come from `find`, `wc`, `git ls-files`, and reading `Package.swift`,
  `docs/architecture/application.md`, `scripts/test-affected.sh`, `scripts/ci-tests.sh`,
  `scripts/build-metal-libraries.sh`, `Tests/.../ModelDependencyTests.swift`, and
  `Tests/.../PackageSettingsTests.swift`.
- **Dependency facts** come from a static, regex-based type-reference graph
  ([`type-reference-graph.py`](evidence/2026-11-16-source-layout/type-reference-graph.py)): every
  top-level `struct/class/enum/protocol/actor/typealias` is mapped to its file, and a file depends
  on another when it mentions one of that file's type names outside `//` comments.
  **Limits:** it over-approximates (type names inside string literals count, as with `LaunchHints`
  in `KromoraStorage` and `Observability`), it ignores extensions-only coupling, and it cannot see
  member-level use. Every edge named in a ticket must be re-confirmed by the compiler.
- **Not done:** no build, no test run, no timing of clean or incremental builds (so there is **no
  measured compile-time baseline**, which Phase 4 requires), no Instruments, no packaged-app check.
- Evidence files, all under [`evidence/2026-11-16-source-layout/`](evidence/2026-11-16-source-layout/):
  - [`file-moves.csv`](evidence/2026-11-16-source-layout/file-moves.csv): all 300 files with current
    path, proposed path, role, line count, and flags (cycle membership, UI import, test-pinned,
    split candidate).
  - [`model-to-upper-layer-edges.csv`](evidence/2026-11-16-source-layout/model-to-upper-layer-edges.csv):
    the 14 upward edges, with the symbols involved.
  - [`folder-dependency-matrix.csv`](evidence/2026-11-16-source-layout/folder-dependency-matrix.csv):
    file-edge counts between proposed feature folders.
  - [`test-pinned-paths.json`](evidence/2026-11-16-source-layout/test-pinned-paths.json): source
    paths hard-coded by tests, and which test files do it.
  - [`filename-declaration-mismatches.txt`](evidence/2026-11-16-source-layout/filename-declaration-mismatches.txt):
    43 files whose name matches no top-level declaration (input to T3.9).
  - [`type-reference-graph.py`](evidence/2026-11-16-source-layout/type-reference-graph.py): the
    generator. It writes JSON to a scratch directory (`S` environment variable).

## Current state

| Item | Value |
| --- | --- |
| Swift files in `Sources/KromoraKit` | 300 (100,054 lines) |
| `Models/` (incl. `PhotoAnalysis/`, `RetouchAnalysis/`) | 174 files |
| `ViewModels/` / `Views/` / `Presentation/` / `Platform/` / `Support/` | 59 / 52 / 12 / 1 / 2 files |
| "Core" layers (`Models` + `Platform` + `Support`) | 177 files, 56,881 lines |
| UI-side layers (`ViewModels` + `Views` + `Presentation`) | 123 files, 43,198 lines |
| Subfolders under `Models/` | 2 (`PhotoAnalysis` 28 files, `RetouchAnalysis` 4 files) |
| Largest files | `AppViewModel` 5,120; `RenderEngine` 3,058; `MaskingWorkspace` 2,366; `PreviewSurface` 2,363; `PortableLibrarySession` 2,256; `RenderPipeline` 1,836; `PortablePackageTransaction` 1,722; `ImageCollection` 1,598 |
| Core top-level types / referenced by UI-side code | 635 / 263 |
| `public` declarations / `package` declarations | 96 / 3 |
| Test files / using `@testable import KromoraKit` | 350 / 344 |
| Test files pinning a `Sources/KromoraKit/<layer>/…` path / distinct pinned source files | 17 / 29 |
| Test files using `#filePath` (mostly to find the package root) | 45 |
| SwiftPM targets | `KromoraKit` (library), `Kromora` (launcher), `KromoraKitTests`; Swift 6 mode on all three |
| Third-party dependencies | none |

Upward dependencies from the core layers (symbols in the CSV):

| Core file | Depends on | Symbol(s) | Real? |
| --- | --- | --- | --- |
| `PhotosImportNaming` | `PhotosImportCoordinator` (ViewModels) | `PhotosImportSelection`, `PhotosImportProviding` | yes |
| `PortableLibraryBackup`, `PortableLibrarySession` | `AppViewModel` | `PersistenceFlushResult` | yes |
| `RenderEngine` | `EditedThumbnailCoordinator` | `EditedThumbnailRendering` | yes |
| `ReviewPromptPolicy` | `ExportCoordinator` | `ExportCoordinator` | check |
| `KromoraSettings` | `KromoraWindowAppearanceController` | `KromoraAppearanceMode` | yes |
| `RenderEngine`, `ThumbnailFrameStore`, `OriginalThumbnailLoader`, `PortableLibraryValidation`, `PortablePackageMaintenance`, `PortablePackageTransaction` | `Thumbnails` (AppKit) | `PlatformThumbnailProvider`, `Thumbnails` | yes (cache and eviction live behind an AppKit type) |
| `KromoraStorage`, `Observability` | `LaunchHints` | `LaunchHints` | **false positive** (string literals) |

## Findings

Severity reflects value to the project, not risk of the current code.

### S1. `Models/` is a catch-all and says nothing about ownership (high value)

174 files in one folder, plus two subfolders, mix domain values, engines, persistence, analysis,
coordinators, and four AppKit-facing types. Apple's own sample projects and the Swift package guide
group by feature or module and keep a model/view split inside each. Cost today: slow navigation,
hard-to-review diffs, and a layering rule enforced only by a hand-maintained file-name list.

Recommendation: feature folders, each with `Model/`, `ViewModel/`, `View/`, and `Platform/`
subfolders where a feature has more than one role. The proposed placement for all 300 files is in
`file-moves.csv`. The role subfolders matter because they are the seam for any later module split
(core = every `Model/`, `Package`, `Render`, `Shared`, `Diagnostics`).

### S2. `ViewModels/` (59) and `Views/` (52) are flat (medium)

Feature-adjacent files (for example `LibraryGridView`, `LibraryBrowsingCoordinator`,
`LibraryFacetSidebar`, `LibraryQueryController`) sit in three different folders. Fixed by S1.

### S3. `Presentation/`, `Platform/`, `Support/` are three tiny, overlapping folders (low)

12 + 1 + 2 files. `Presentation/` is app shell (delegate, scene, launch) plus AppKit adapters.
`Platform/` is one ImageIO adapter. `Support/` is resource lookup plus the Core Image kernel loader.
Fixed by S1: shell goes to `App/`, adapters go to the owning feature's `Platform/`, resource lookup
goes to `Shared/`, the kernel loader goes to `Render/`.

### S4. Core code reaches up into UI-side code in 14 places (high value, small)

See the table above. Each is a single symbol or protocol that was defined next to its first user
instead of next to its contract. None needs new design. Fixing them makes "core is UI-free" true and
checkable, which is the precondition for any module split. Also five edges run from view models up
into views (`SliderTrackStyle` in `NeutralOriginSlider`, `LookPreviewProviding` in
`LookInspectorView`, `PreviewFrameIdentity` in `PreviewSurface`, `KeyboardCommand` and
`KeyboardShortcutCatalog` in `Views`); they block nothing but invert the intended direction.

### S5. A 66-file cycle ties render, analysis, masks, edit model, and package I/O together (informational; blocks multi-module split)

Strongly connected component among core files (cluster sizes: Analysis 29, Render 25, edit model 10,
mask models 5, package edit I/O 2). The heaviest feedback edges, with the minimum change that
removes each:

| Edge | Cause | Break by |
| --- | --- | --- |
| `Observability` → `ImageSource`, `RenderRequest`, `PresentationFrame`, `RegionMask` | The logging/signpost hub also defines domain records (`FrameLookupRecord`, `FrameRejectionReason`, `MaskQuality` use). Everything depends on the hub, so every dependency of the hub becomes everyone's. | Split infrastructure (loggers, signposts, trace context) from domain event records; pass primitives or move records beside their domain. |
| `EditDocument`, `EditClipboard`, `ExportOptions` → `ImageRotation`, `RAWDevelopSettings`, `WorkingSpace`, `LUTSettings` → `CubeLUT` | Value types that the edit model owns sit in the render layer (these import Core Image for conversion helpers). | Move the pure values down to an edit/shared layer; keep Core Image conversions as extensions in render. |
| `DurableEditIdentity`, `BrushStrokeDigest`, `AutoEnhancementResult` → `RenderCacheKey` | A general hasher (`RenderCacheHash`) is defined with render cache keys. | Move `RenderCacheHash` to `Shared/`. |
| `RenderEngine`, `LocalMaskRendering`, `Histogram`, `LocalMaskRenderer` → analysis (`NormalizedMask`, `RegionMask`, `MaskOperations`, `PhotoAnalysisCoordinator`, `RetouchSourcePicker`) | The renderer calls the analysis coordinator directly; mask value types live in the analysis folder. | Move mask value types down; inject analysis through a protocol the renderer owns. |
| `PortablePackageTransaction` → `Thumbnails`; `RenderEngine` → `Thumbnails` | AppKit-typed cache API (see S4). | Split cache (CGImage) from NSImage adapter. |
| `PortableLibraryValidation` → `PhotoAnalysis`, `AnalysisCacheKey` | Package validation reads analysis types. | Put the persisted analysis shapes in a lower layer, or validate through a protocol. |
| Identity trio `PhotoAsset` ↔ `PortableLibraryPackage` ↔ `PortablePhotoIdentity` | Mutual references among identity types and the package type. | Keep identity in `Shared/Identity`; remove the package-type reference from identity files. |

These are real design changes. Treat them as optional Phase 5 work, not ticket-sized refactors.

### S6. Tests pin source layout (blocks cheap moves; high value to fix first)

- 17 test files read source files by hard-coded path (29 distinct files), for example
  `MenuCommandTests` (10+ paths), `KromoraAboutTests`, `OnboardingTests`, `PresentationBudgetTests`,
  `PhotosDeliveryTests`, `ImageSourceResolutionTests`, `RenderEngineProcessingPrefixAcceptanceTests`,
  `RAWCapabilitiesTests`, `ThumbnailTests`, `ObservationAuxiliaryStateTests`.
- `ModelDependencyTests` encodes the layering rule as a file list under `Models/` and allow-lists four
  AppKit-importing files by name.
- `PackageSettingsTests` scans `Sources/` recursively (move-safe) but asserts that
  `AppViewModel.swift` stays under a 5,120-line ceiling at its current path.
- `FilmLookStructureTests` derives `Views/` from the StarterLooks path.
- 45 test files use `#filePath`; about 49 contain `deletingLastPathComponent()` chains that assume
  the test file sits exactly three levels below the package root. Mirroring tests into subfolders
  breaks all of them.
- `scripts/ci-tests.sh` selects suites by **class name** (safe). `scripts/test-affected.sh` matches
  **flat** `Tests/KromoraKitTests/<stem>*Tests.swift` (breaks on mirrored tests) and matches source
  paths with `Sources/KromoraKit/*.swift` (works for nested sources, because `*` crosses `/`).

### S7. Oversized files (medium, independent of structure)

Nine files exceed 1,500 lines. Declaration seams (from the file contents) are in the Phase 6
packages. Four are easy type-level splits (`PreviewSurface`, `MaskingWorkspace`,
`PortablePackageTransaction`, `ImageCollection`'s helpers). `AppViewModel`, `RenderEngine`,
`RenderPipeline`, and `PortableLibrarySession` are single large types and need design, because
`private` members block extension files.

### S8. Resources and manifest (low; mostly keep)

- `.copy("Resources")` plus `KromoraKitResourceBundle` manual lookups is awkward but deliberate; see
  corrections. If a `KromoraCore` target is created, **resources move with the code that loads them**
  (`BundledLookLibrary`, `CIKernelLibrary`, `KromoraKitResourceBundle`), and the packaged-app lookup
  of `Kromora_KromoraKit.bundle` must change. That is a Phase 4 risk, not a standalone cleanup.
- `Package.swift` runs ~100 lines of Foundation-only StarterLook validation at manifest evaluation.
  It is intentional ("fail-closed even if only `swift build` runs"). Leave it. If StarterLooks move
  between targets, its `resourceDirectory` path must change with them.
- `Resources/` has no internal structure (`.metal`, `.metallib`, `.sha256`, `LICENSE.txt`, two
  folders). Group as `Metal/`, `StarterLooks/`, `SamplePhotos/` only when touching resources anyway;
  scripts and tests that hard-code the paths are listed in Phase 4.

### S9. Repo root (low)

`AGENTS.md`, `CLAUDE.md`, `BRANDING.md`, `Config/`, `Kromora/`, `Kromora.xcodeproj`, `Package.swift`,
`Sources/`, `Tests/`, `docs/`, `scripts/`, `.github/`, `.dg/`, and `.context/` are well placed.
`build/`, `artifacts/`, and `realworldtest/` are ignored. `kromora_logo.arvo` is a tracked design
bundle at the root; moving it under `docs/` or `Kromora/` is optional and nothing depends on the
path. No action needed beyond a note in `docs/README.md` if desired.

### S10. Public and package API surface (informational; matters only for Phase 4)

96 `public` declarations in about 11 files (the app, scene, commands, settings, and chooser types the
launcher needs) and only 3 `package` declarations. A multi-target package would use `package`
access for anything crossing a target boundary, which Apple's access-level guidance recommends over
`public` for intra-package sharing.

## Target structure

```text
Sources/KromoraKit/
  App/            composition root and shell: AppViewModel (+ extensions), ContentView, MenuCommands,
                  KromoraAppDelegate, KromoraScene, AppLaunch, TerminationGuard, SheetPresenting,
                  keyboard routing, theme, window-appearance controller        (35 files)
  Shared/         leaf utilities: BoundedCache, HexEncoding, NumericClamping, DeviceName,
                  ImageWorkScheduler, KromoraStorage, KromoraKitResourceBundle, SliderFill
    Identity/     PhotoAsset, PortablePhotoIdentity, PackagePath, PackageJSONCoder
    Metadata/     ImageMetadata, PhotoAssetImageMetadataAdapter
  Diagnostics/    Observability, ObservationInstrumentation, LiveEditTelemetry
  Render/         RenderEngine*, RenderPipeline, RenderRequest, ImageSource/Decoder, RAW*, CubeLUT,
                  kernels, Histogram, WorkingSpace                              (27 files, flat)
  Package/        Portable* package/transaction/session/backup, SecurityScopedResourceAccess
                                                                                 (17 files, flat)
  Analysis/       Model/ (PhotoAnalysis stack + Auto*), ViewModel/, View/ (debug panel)
  Edit/           Model/ (EditDocument, adjustments, history, clipboard, store),
                  ViewModel/ (coordinators), View/ (inspectors, sliders, crop overlay)
  Library/        Model/ ViewModel/ View/ Platform/
  Import/         Model/ ViewModel/ View/     (Photos, removable media, package/folder sources)
  Export/         Model/ ViewModel/ Platform/
  Looks/          Model/ ViewModel/ View/     (LUT library, Look coordinators, recipe extractor)
  Masking/        Model/ ViewModel/ View/ Platform/
  Retouch/        Model/ ViewModel/ View/
  Preview/        Model/ ViewModel/ View/     (presentation frames, coordinators, Metal surface)
  Thumbnails/     Model/ ViewModel/ Platform/
  Settings/       Model/ View/ Platform/
  Onboarding/     Model/ View/
  Resources/      unchanged until Phase 4
```

Placement rules to record in `CLAUDE.md` once adopted:

1. A file lives in the feature that owns its behavior, then in the role folder for what it is:
   `Model/` is UI-free (no `SwiftUI`, `AppKit`, `Combine`), `ViewModel/` holds `@MainActor
   @Observable` state and workflow coordinators, `View/` holds SwiftUI/AppKit views, `Platform/`
   holds adapters to AppKit, ImageIO, Photos, and window services.
2. A feature with files in only one role stays flat (`Render/`, `Package/`, `Diagnostics/`).
3. A protocol lives with its **consumer's contract**, not with its first implementation. This is the
   rule S4 breaks today.
4. A type that crosses features (identity, hashing, storage roots) lives in `Shared/`.
5. `ModelDependencyTests` becomes folder-based: no file under any `**/Model/`, `Render/`,
   `Package/`, `Shared/`, or `Diagnostics/` imports `SwiftUI`, `AppKit`, or `Combine`.

Open naming choice for the owner: this audit uses `Model`/`ViewModel`/`View`/`Platform` (Apple and
existing vocabulary). Alternatives are feature-only folders with no role subfolders (simpler tree, no
module seam) or `Domain`/`Application`/`UI`. The role subfolders are what make a later core
extraction a folder-glob operation, so they are recommended.

## Plan

Phases are ordered by dependency. Each work package (`T<phase>.<n>`) is sized to be one ticket. The
last line of each states runner suitability: **Runner-OK** (a well-specified ticket is enough),
**Runner + review** (mechanical, but a human checks the diff or the packaged app), or **Human-led**
(design decisions throughout).

### Phase 0 — Preconditions

**T0.1 Clean baseline.** Commit or shelve the in-flight working-tree edits. Record on a clean tree:
`swift build` warning count (expected zero), the Swift file count (300), and a green
`scripts/test-affected.sh --list` for the suites named in S6. **Pause DispatchGraph pickup and drain
in-flight tickets** (see "Coordination with DispatchGraph pickup" in Phase 7), because pickup edits
the shared working tree.
*Done when:* the base commit hash is recorded in each later ticket. *Runner-OK.*

**T0.2 Build-time baseline.** Measure (a) clean `swift build`, (b) incremental rebuild after touching
one leaf `Model` file, (c) after touching one `View` file, (d) after touching `AppViewModel.swift`,
three runs each, on the same machine, same Xcode. Record in `docs/research/measurements.md` as dated
numbers. This is the evidence gate for Phase 4; without it the extraction is unjustified.
*Runner-OK* (follow `docs/operations` build conventions; do not run display-bound benchmarks).

**T0.3 Make tests layout-independent.** *Must land before any Phase 1 move.*
- Add a test-target helper (for example `Tests/KromoraKitTests/Support/SourceTree.swift`) with
  `packageRoot`, `url(ofSourceFile name: String)` (searches `Sources/KromoraKit` recursively and
  fails if the name is missing or ambiguous), and `swiftSources()`.
- Replace the 29 hard-coded source paths in the 17 test files and the `deletingLastPathComponent()`
  chains in the 45 `#filePath` users with the helper. `test-pinned-paths.json` lists every file.
- Keep assertions identical; only the way the file is located changes.
- Rewrite `ModelDependencyTests` to the folder rule above **only in T3.7**; here keep its current
  file lists but locate them through the helper.
*Done when:* `rg "Sources/KromoraKit/(Models|ViewModels|Views|Presentation|Platform|Support)" Tests`
returns nothing, and `scripts/test-affected.sh` over the 17 files passes.
*Runner + review* (large mechanical edit across many test files; reviewer checks no assertion changed).

### Phase 1 — Move files (rename only)

Contract for every Phase 1 ticket (put this in the ticket verbatim):

- Move exactly the rows of `file-moves.csv` whose `new_path` starts with the listed folders, using
  `git mv`. **No edits to file contents, names, or declarations.** If a move needs a code edit, stop
  and report instead of editing.
- Delete legacy directories that become empty (`Models/`, `ViewModels/`, `Views/`, `Presentation/`,
  `Platform/`, `Support/`) in the last ticket only.
- Verification, all required: `swift build` with zero new warnings; `git diff -M --stat` shows only
  renames (100% similarity, 0 insertions, 0 deletions); `git ls-files Sources | wc -l` unchanged;
  `rg` finds no remaining reference to a moved path outside `.dg/` history and `.context/`; the
  affected test set (`scripts/test-affected.sh`) is green once.
- Do **not** run bare `swift test` or whole CI lanes (project policy).
- No filename collisions exist across the plan (checked); a collision means the CSV is stale.

| Ticket | Folders | Files | Notes |
| --- | --- | --- | --- |
| **T1.1** | `Shared/` (+`Identity`, `Metadata`), `Diagnostics/`, `Render/`, `Package/` | 60 | Core files with no UI roles. Most pinned source paths live here, so T0.3 must be done. |
| **T1.2** | `Analysis/`, `Retouch/`, `Masking/` | 62 | `PhotoAnalysis/` and `RetouchAnalysis/` subfolders dissolve into `Analysis/Model` and `Retouch/Model`. |
| **T1.3** | `Edit/`, `Looks/`, `Export/` | 76 | The working-tree edits to inspectors must already be committed. |
| **T1.4** | `Library/`, `Import/`, `Thumbnails/`, `Preview/` | 60 | `ImageCollection`, `CollectionProjection` go to `Library/ViewModel`; `Thumbnails.swift` and `PhotosThumbnailLoader.swift` go to `Thumbnails/Platform`. |
| **T1.5** | `App/`, `Settings/`, `Onboarding/`; remove empty legacy folders | 42 | Last, so the legacy folders can be deleted. Then run T7.1 and T7.2. |

All five are *Runner-OK* given the CSV and the contract. They touch disjoint files, so they can run
in separate worktrees, but merging order should still follow the table to keep `git log --follow`
readable. Per-ticket **what changes outside `Sources/`:**

- `docs/operations/app-store-submission.md` links four source files by path and line anchor
  (`PhotoAsset`, `RenderCacheKey`, `OriginalSettingsBundle`, `PortablePackageTransaction`); line
  anchors stay valid because contents do not change, only the path portion. Update in T1.1.
- `docs/architecture/engineering.md:620-624` links `EditDocument`, `RenderPipeline`, `RenderEngine`,
  `AppViewModel`, `EditDocumentStore`. Update in T1.1/T1.3/T1.5 as those files move.
- `docs/product/keyboard.md:6` names `Views/KeyboardShortcutCatalog.swift`. Update in T1.5.
- `docs/architecture/application.md` mentions `ViewModels/SourcePresentationState.swift` (line 131)
  and the "`Models/` is the package's historical source grouping" paragraph (around line 499).
  Rewrite in T7.2, after T1.5.
- `scripts/test-affected.sh` needs **no** change for nested sources.
- `scripts/build-metal-libraries.sh`, `scripts/generate-p3-starter-looks.swift`, and
  `Package.swift` reference `Sources/KromoraKit/Resources/…`, which does not move in Phase 1.
- `.github/workflows/ci.yml` has no source-layout references. `.dg/issues/*` and `.context/*`
  mention old paths historically; leave them.
- Xcode project: unaffected (`Kromora/` synchronized folder; `XcodeProjectInvariantTests` does not
  look at `Sources/`).

### Phase 2 — Tests and scripts follow the layout

**T2.1 Update `scripts/test-affected.sh`.** Match test files by name at any depth
(`$tests_dir/**/${stem}*Tests.swift(N)`), keep the per-name mention search recursive, and add a test
for the script's selection logic if one exists. Dry-run with `--list` against five moved source files.
*Runner-OK.*

**T2.2 Mirror the test tree.** Move test files to match the source folders, using the same
rename-only contract as Phase 1. Preconditions: T0.3 and T2.1. Keep `Tests/KromoraKitTests/Support`
and `Resources` where they are; `Package.swift` test resources (`PerformanceBaselines`, `Resources`)
are directory-relative and stay valid. `Tests/KromoraKitTests/README.md` and `docs/operations/testing.md`
describe layout and need a sentence each. Value: moderate (navigation); risk: low after T0.3.
*Runner-OK*, split into 3–4 tickets by feature group if the diff is too large to review.

### Phase 3 — Make the core layer genuinely UI-free (in-module, no module changes)

Independent tickets; each is a type or protocol relocation plus any signature adjustment the
compiler requires. All are *Runner + review* unless noted. Re-confirm each edge with the compiler
before editing (graph limits).

| Ticket | Change | Files affected |
| --- | --- | --- |
| **T3.1** | Move `PersistenceFlushResult` out of `AppViewModel.swift` into `Package/` (it is the package flush contract). | `AppViewModel.swift`, `PortableLibrarySession.swift`, `PortableLibraryBackup.swift` |
| **T3.2** | Define `PhotosImportSelection` and `PhotosImportProviding` in `Import/Model`; the coordinator conforms. | `PhotosImportNaming.swift`, `PhotosImportCoordinator.swift` |
| **T3.3** | Define `EditedThumbnailRendering` in `Thumbnails/Model`; `EditedThumbnailCoordinator` and `RenderEngine` both depend on it. | `RenderEngine.swift`, `EditedThumbnailCoordinator.swift` |
| **T3.4** | Remove `ReviewPromptPolicy`'s reference to `ExportCoordinator` (take plain inputs or move the policy to `Export/ViewModel`). Needs a quick read first to see which of the two is right. | `ReviewPromptPolicy.swift`, `ExportCoordinator.swift`, `ReviewPromptCoordinator.swift` |
| **T3.5** | Split `PlatformThumbnailProvider`: a UI-free `CGImage` thumbnail cache (with `evictForMemoryPressure`, `invalidateCache`) in `Thumbnails/Model`; the AppKit `NSImage` wrapper stays in `Thumbnails/Platform`. Update the six core callers. Keep the `Thumbnails` typealias or delete it with its callers. | `Thumbnails.swift`, `RenderEngine.swift`, `ThumbnailFrameStore.swift`, `OriginalThumbnailLoader.swift`, `PortableLibraryValidation.swift`, `PortablePackageMaintenance.swift`, `PortablePackageTransaction.swift`. *Human-led for the API split; runner for call sites.* |
| **T3.6** | Move `KromoraAppearanceMode` into `Settings/Model`; the window controller imports it from there. | `KromoraSettings.swift`, `KromoraWindowAppearanceController.swift` |
| **T3.7** | Replace the allow-list in `ModelDependencyTests` with the folder rule (placement rule 5), and add the reverse check: no `Model/`, `Render/`, `Package/`, `Shared/`, or `Diagnostics/` file mentions a `ViewModel`, `View`, `Platform`, or `App` type. Fix `ModelDependencyTests.testPlatformResponsibilitiesHaveExplicitOwners` paths through the helper. *Runner + review.* |
| **T3.8** | Re-home the five view-model → view dependencies (`SliderTrackStyle`, `LookPreviewProviding`, `PreviewFrameIdentity`, `KeyboardCommand`, `KeyboardShortcutCatalog`) next to their contract. Low priority. |
| **T3.9** | Rename `AutoAnalysisView.swift` to match its declaration (`AutoCandidateEvaluation`), and review the other 42 files in [`filename-declaration-mismatches.txt`](evidence/2026-11-16-source-layout/filename-declaration-mismatches.txt) whose name does not match a top-level declaration (many are legitimate multi-type or extension files). Rename only where the mismatch misleads. *Runner-OK.* |

*Done when:* the evidence script reports **zero** `Model → ViewModel/View/Platform/App` edges (apart
from documented string-literal false positives), `ModelDependencyTests` enforces it by folder, and
`swift build` is clean.

### Phase 4 — Extract one `KromoraCore` target (decision gate)

**Gate:** proceed only if T0.2 shows that edits to UI-side files are the common case and that a core
target would measurably shorten incremental builds, and the owner accepts the access-control churn.
If T0.2 shows a small gain, stop at Phase 3; the folder structure alone delivers most of the value.

Scope: every `Model/`, `Render/`, `Package/`, `Shared/`, `Diagnostics/` file and the core
`Platform/` adapters whose dependencies are UI-free (about 177 files, 56,881 lines). **Not**
`Render`, `Analysis`, `Package`, `Edit` as separate modules (see S5 and Phase 5).

What changes:

| Area | Change |
| --- | --- |
| `Package.swift` | New library target `KromoraCore` (Swift 6 mode, same settings); `KromoraKit` depends on it. Linker frameworks move to the target that imports them (`Accelerate`, `Photos`, `PhotosUI`, `Vision` are used by core files; `PhotosUI` is imported by two files, check which side). Add new targets to `PackageSettingsTests`'s Swift 6 and escape-hatch assertions. |
| Access control | The 263 referenced core types and the members UI-side code uses move from `internal` to `package`; only what the `Kromora` launcher needs stays `public`. Compile-driven, one feature at a time. Estimated low thousands of annotations (upper bound: ~11,000 member declaration lines in core). |
| Resources | `Resources/` moves to `Sources/KromoraCore/Resources`; `KromoraKitResourceBundle` must resolve `Kromora_KromoraCore.bundle` in the packaged app. Update `scripts/build-metal-libraries.sh`, `scripts/generate-p3-starter-looks.swift`, the manifest validation path in `Package.swift`, and tests that hard-code the path (`FilmLookStructureTests`, `RAWColorHeadroomBenchmark`, `SlideLookGeneratorTests`, `MetalKernelParityTests`) via the T0.3 helper. |
| Xcode packaging | The production target consumes the `KromoraKit` product; confirm the transitive resource bundle is copied into the signed app. Verify with `scripts/app-store-build.sh`, `scripts/verify-xcode-app.sh`, `scripts/verify-app-signature.sh`, and a launch check (kernels load, StarterLooks present). |
| Tests | 344 test files `@testable import KromoraKit`; core types need `@testable import KromoraCore` as well. Test-target dependencies change. Optionally split `KromoraCoreTests` later. |
| Performance | Cross-module calls lose some inlining and specialization. The hot paths (`RenderEngine`, `RenderPipeline`) stay inside core; call-boundary generics from UI code are the risk. Check with the existing deterministic and window-independent suites only; do **not** run display-bound captures (project policy). |
| Docs | Rewrite `docs/architecture/application.md` build/target sections, `CLAUDE.md` build architecture and layout sections, `docs/operations/packaging.md`. |
| `docs/architecture/engineering.md` / `CLAUDE.md` rules | Re-state: "all application functionality belongs in `KromoraKit`" becomes "in `KromoraKit` and `KromoraCore`"; `XcodeProjectInvariantTests` stays valid because the Xcode target still lists no implementation files. |

Staging, because the module can only be extracted whole (core is cyclic) but the mechanics can be
rehearsed cheaply:

- **T4.1 Tracer target `KromoraShared`.** Extract only `Shared/` and `Shared/Identity` (≈13 leaf
  files) into their own target, with no resources. Purpose: prove the access-control workflow, test
  imports, `PackageSettingsTests` updates, Xcode packaging, and CI warning gate work with a tiny
  module. Keep it if it is useful (identity types are a natural bottom layer), otherwise fold it into
  core in T4.2. *Runner + review.*
- **T4.2 Resources and manifest relocation plan.** Decide the resource owner and bundle name and
  update scripts/tests, verified against the packaged app, before moving code. *Human-led.*
- **T4.3 Extract `KromoraCore`.** Move all core files and resources; fix access control; fix imports.
  Run `scripts/ci-tests.sh fast` and `serial` once each (render/Core Image code moved), plus
  `scripts/app-store-build.sh`. *Human-led for the first compile-error triage; a runner can finish
  the mechanical `package` annotations afterward in per-feature tickets.*

### Phase 5 — Optional: break the 66-file cycle and split core further

Only after Phase 4 and only with evidence that finer modules pay off (they help when `Render`,
`Analysis`, and `Package` change at different rates, or when a hot path needs its own optimization
settings). The cycle breakers are the S5 table: split `Observability`, move edit values out of render,
move `RenderCacheHash` and mask value types to a lower layer, invert the renderer→analysis calls,
separate package edit I/O from render thumbnails. Proposed layering if pursued:
`Shared` < `Edit` (values) < `Render` < `Analysis` < `Package` < `KromoraKit`. Each breaker is a
design change with its own tests. *Human-led.* Do not ticket speculatively.

### Phase 6 — Split oversized files (independent; run after Phase 1 so paths are final)

Each ticket: one file, moves declarations into new files in the same folder, **no behavior change**,
build and affected tests green, `rg` shows each declaration exactly once. `private` members used
across the split must be widened to `internal`; list every widening in the PR. A runner may widen
`private` to `fileprivate` only when the extension stays in the same file; across files it must be
`internal`.

| Ticket | File (lines) | Seams from the file | Fit |
| --- | --- | --- | --- |
| **T6.1** | `PreviewSurface.swift` (2,363) | `PreviewFrameIdentity` + `PreviewSurface` (≈16–1280), `PreviewSurfaceView` `NSViewRepresentable` (≈1280–2180), `PreviewMTKView` (≈2180–end) | Runner-OK |
| **T6.2** | `MaskingWorkspace.swift` (2,366) | `MaskingWorkspace` (10–908), row/value views (908–1470), `MaskCanvasOverlay` (1479–2355) | Runner-OK |
| **T6.3** | `PortablePackageTransaction.swift` (1,722) | error/boundary/fault-injector (7–186), `PortablePackageLease` (186–577), journal and rollback types (577–739), `PortablePackageTransaction` (755–end) | Runner + review (crash-safety code) |
| **T6.4** | `RenderPipeline.swift` (1,836) | `// MARK:` sections (Source, Adjustments, Color, HSL, Effects, Three-way grading, LUT) as `RenderPipeline+<Section>.swift` extensions of the enum | Runner + review (private helpers; render golden tests) |
| **T6.5** | `RenderEngine.swift` (3,058) | `RenderEngining` protocol and plan/statistics types (≈1–520), the actor with MARK sections Rendering, Cache, Private, Developed-source cache; follow the existing `RenderEngine+*.swift` pattern | Human-led |
| **T6.6** | `AppViewModel.swift` (5,120) | MARK sections: Photo import, Removable media import, Look selection, Copy/paste, Undo/reset, Export, Image loading, etc. Prefer moving behavior into existing coordinators over `AppViewModel+X.swift` extensions. **Update the 5,120-line ceiling in `PackageSettingsTests` downward** in the same ticket. | Human-led |
| **T6.7** | `PortableLibrarySession.swift` (2,256), `ImageCollection.swift` (1,598) | Single large type each; read first and propose seams | Human-led |

### Phase 7 — Open-ticket and documentation migration

Moving files strands every artifact that names the old paths. Two kinds need updating; completed
work does not.

**Out of scope, do not edit:** `done` DispatchGraph tickets (178 of 234), `.dg/archive/`,
`.dg/.project/events.jsonl` and `runs.jsonl` (append-only history), and `.context/` audits and
plans (dated records). They describe the code as it was.

**T7.1 Migrate open DispatchGraph tickets.** Scan on 2026-11-16 found **56 open tickets** (48
`backlog`, 3 `ready`, 1 `claimed`, 2 `review`, 2 `verification`); **33** name a file that moves
(29 by full `Sources/KromoraKit/<old-layer>/…` path, 4 by bare filename only). Their paths appear in
two places: the `context.files:` frontmatter list that `dg context` serves to the runner, and prose
(acceptance criteria, notes, backticked or linked paths). Twelve open tickets also name
`Tests/KromoraKitTests/…` paths, which matter only if T2.2 mirrors the test tree.

- Rewrite every old `Sources/KromoraKit/<layer>/<File>.swift` to its `new_path` in
  [`file-moves.csv`](evidence/2026-11-16-source-layout/file-moves.csv), using a script (path-exact
  match, longest path first, idempotent) rather than hand edits. Apply to `status != done` only.
- Bare filenames stay valid because filenames are unique and Phase 1 does not rename. They need
  attention only if T3.9 renames a file or Phase 6 splits one.
- **Judgement items, not mechanical:** a ticket that cites a line number
  (`File.swift:123`) or a declaration inside a file that Phase 6 splits; a ticket whose scope
  overlaps a Phase 3 or Phase 6 change (for example a ticket that plans to edit `AppViewModel.swift`
  while T6.6 splits it); directory-level mentions (`Models/`, `Views/`); and any ticket whose
  acceptance criteria describe the old layout. List these for a human or a reviewing agent to
  rewrite, and re-check the new `context.files` still point at real files (`test -f` each entry).
- Re-run after each phase that moves or splits files (Phase 1, then after T2.2, T4.3, and the
  Phase 6 tickets that were done), because the script is cheap and idempotent. **Also re-run
  immediately before closing Phase 1**, since new tickets keep being authored against the old
  layout until the move lands.
- Prefer the `dg` tooling for edits if it exposes an update command; otherwise edit the markdown
  carefully (frontmatter is canonical) and update the `updated:` field per `.dg/AGENTS.md`. Do not
  touch `events.jsonl`.
- Acceptance: a scan of non-`done` tickets finds zero old-layer `Sources/KromoraKit/` paths
  (except in prose that is explicitly historical); every `context.files` entry exists on disk;
  `dg doctor` still passes; a list of judgement items is attached to the ticket.
  *Runner + review* (script is mechanical, judgement list needs a human).

**T7.2 Update documentation.** After T1.5, and again after any later phase that changes layout:
rewrite the `Models/` paragraph in `docs/architecture/application.md`, the "Layout" section of
`CLAUDE.md`, and the file links in `docs/architecture/engineering.md`,
`docs/operations/app-store-submission.md`, and `docs/product/keyboard.md`; add the five placement
rules from "Target structure" and a "where does a new file go" table; update `docs/operations/testing.md`
and `Tests/KromoraKitTests/README.md` if T2.2 happens, `docs/operations/packaging.md` if Phase 4
happens; update `AGENTS.md` only if it names paths; add the audit to `docs/README.md` if it indexes
audits. Done when `rg "Sources/KromoraKit/(Models|ViewModels|Views|Presentation|Platform|Support)" docs README.md CLAUDE.md AGENTS.md scripts`
returns nothing. *Runner-OK.*

**Coordination with DispatchGraph pickup.** `.dg/AGENTS.md` says worktree isolation is disabled and
pickup works in the shared tree. At scan time one ticket was `claimed` (KRMA-1195), two were in
`verification` (KRMA-1193, KRMA-1194), one in `review` (KRMA-1154), and three `ready` (KRMA-1196,
KRMA-1223, KRMA-1224). A runner editing `Views/TemperatureSlider.swift` while Phase 1 renames it
would corrupt the move. So before T1.1: pause pickup, let claimed and verification tickets finish or
release, and commit. Keep pickup paused for Phases 1 and 7.1 (they are short), or run Phase 1 in a
worktree off a clean commit and merge once pickup is drained. Resume pickup only after T7.1 has
rewritten the open tickets, so no runner is handed a ticket whose `context.files` point at nothing.

### Phase 8 — Housekeeping (optional, small)

- **T8.1** Group `Resources/` into `Metal/`, `StarterLooks/`, `SamplePhotos/` (do this inside T4.2 if
  Phase 4 happens; standalone otherwise). Update `build-metal-libraries.sh` paths, the four tests
  above, `Package.swift`, and docs that link `SamplePhotos/manifest.json`. Re-run T7.1 and T7.2
  afterwards. *Runner + review.*
- **T8.2** Move `kromora_logo.arvo` under `docs/` or `Kromora/` if wanted. No dependents. *Runner-OK.*
- **T8.3** Revisit the manifest-time StarterLook validation only if build-graph evaluation time
  becomes a measured problem. Currently *no action*.

## Dependencies between work packages

```text
T0.1 ── T0.3 ── T1.1 ─ T1.2 ─ T1.3 ─ T1.4 ─ T1.5 ── T7.1 ── T7.2
T0.2 ─────────────────────────────────────────────── (gate for Phase 4)
                  T1.5 ── T2.1 ── T2.2
                  T1.5 ── T3.1…T3.9 ── T4.1 ── T4.2 ── T4.3 ── T5.x (optional)
                  T1.5 ── T6.1…T6.7 (any order; independent of Phase 3)
```

Phase 3 tickets are independent of each other except T3.7, which asserts the result of the others.
Phase 6 tickets can run in parallel with Phase 3 because they touch different declarations, but two
tickets must not edit the same file concurrently.

## Risks

| Risk | Where | Mitigation |
| --- | --- | --- |
| A rename-only ticket quietly edits content (renames `private` to `internal`, fixes imports). | Phase 1, 2 | Require `git diff -M` to show 100% similarity; reviewer rejects any hunk. |
| Tests that read source text fail after moves, hiding a real regression behind a path error. | Phase 1 | T0.3 first; helper fails loudly on missing or ambiguous names. |
| The type-reference graph misses member-level or generic coupling. | Phase 3–5 | Treat the CSVs as leads; the compiler is the oracle. |
| A DispatchGraph runner edits a file while it is being renamed, or picks up a ticket whose `context.files` no longer exist. | Phase 1, 7 | Pause pickup before T1.1; resume only after T7.1. |
| In-flight edits conflict with moves. | Phase 1 | T0.1; run Phase 1 in a worktree off a clean commit (`scripts/agent-worktree.sh create`). |
| Packaged-app resource lookup breaks after a target split, visible only in the signed app. | Phase 4 | T4.2 before code moves; `scripts/app-store-build.sh` and a launch check are acceptance criteria. |
| Cross-module boundary reduces render performance. | Phase 4 | Keep hot paths inside core; run deterministic/serial lanes; no display-bound captures. |
| `package` access annotations balloon diffs and invite `public` creep. | Phase 4 | Ticket per feature; default to `package`; reviewer greps for new `public`. |
| `AppViewModel` ceiling test blocks the split or is silently raised. | T6.6 | Ratchet the ceiling down in the same ticket; never raise it. |
| Over-splitting modules harms navigation and adds API ceremony with no build-time gain. | Phase 4–5 | Gate on T0.2 numbers; stop at the layer split. |

## What a ticket author should copy from this audit

1. For every Phase 1 and 2 ticket: the contract block, the CSV rows for its folders (attach the
   filtered slice), the verification list, and the "what changes outside `Sources/`" bullets.
2. For Phase 3: the specific row from the upward-edge table, the CSV symbols, and the instruction to
   confirm with the compiler.
3. For Phase 4: the gate, the change table, and the staging order. Do not hand the whole phase to a
   runner as one ticket.
4. Always state the base commit, the "do not run bare `swift test`" policy, and the rename-only
   rule where it applies.

## Open decisions for the owner

1. **Role subfolders** (`Model`/`ViewModel`/`View`/`Platform`) versus feature-only folders.
   Recommended: role subfolders.
2. **Test mirroring** (Phase 2): worth the churn now, or defer until after Phase 3?
3. **Phase 4 appetite**: commit to `KromoraCore` only if T0.2 shows a worthwhile gain; otherwise
   record the decision and stop.
4. Whether `Shared/Identity` should become its own tiny module (`KromoraShared`, T4.1) or fold into
   core.
5. `Presentation/ExportSetupAccessory` and similar AppKit adapters: confirm they belong in the
   owning feature's `Platform/` folder rather than a single top-level `Platform/`.
