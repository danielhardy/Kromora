# Measured state

> Dated evidence for the machines and methods named in each section. Not a release promise, and not
> the procedure for running tests. How to run the lanes is in [Testing](../operations/testing.md).

## Library grid with a large cold import (KRMA-841)

`LargeImportLibraryGridBenchmark` is the window-independent, opt-in harness (no `NSWindow`, so it
measures model, scheduler and decode cost, not SwiftUI layout). It copies the `realworldtest/` RAW
files N times with unique trailing bytes (identity and the memory cache are content-keyed, so links
or plain copies would share one decode), drives a real `ImageCollection` with the real scheduler and
ImageIO/RAW decode, requests the first 30-cell window, simulates a fast scroll (one 6-cell row every
16 ms, request entering and release leaving cells as `LibraryGridView` does), then runs select-all and
a shift-click while decodes are in flight. A main-actor heartbeat (4 ms sleep) measures stalls.

```sh
KROMORA_LARGE_IMPORT_BENCHMARK=1 KROMORA_LARGE_IMPORT_COUNT=1500 \
KROMORA_LARGE_IMPORT_OUTPUT=/tmp/krma841.txt \
swift test -c release --filter LargeImportLibraryGridBenchmark
```

Measured state, Release, Apple M4 Pro, macOS 27.2, 8 local fixtures (two 126-129 MB ARW, six
3-17 MB DNG/HEIC) cycled to N cold files, on top of commit `3cba3952` plus the KRMA-841 index cache:

| Files | Fill first 30 cells | Heartbeat gap p50 / p99 / max | Gaps > 33 ms | Select-all | Shift-click | Peak RSS |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 300 | 396 ms | 4.8 / 6.0 / 17.8 ms | 0 of 512 | 0.14-0.42 ms | 0.16 ms | 1812 MB |
| 1500 | 2006 ms | 5.0 / 6.7 / 18.2 ms | 0 of 1291 | 0.57-1.10 ms | 0.76 ms | 1928 MB |

Counterpoint verification reran the 1,500-file Release case twice on 2026-10-11 after the
visible-window lookup was changed to use the collection's cached item index. The two runs filled
the first 30 cells in 2430 ms and 2052 ms. Heartbeat p50/p95/p99/max was 4.9 / 5.1 / 5.8 / 54.7
ms with 1 of 1451 gaps above 33 ms in the first run, then 4.8 / 5.1 / 5.5 / 19.6 ms with 0 of
1383 gaps above 33 ms in the second. Select-all samples were 1.41, 0.62, 0.97, 0.75, 0.54 ms
and 1.23, 0.60, 0.53, 0.62, 0.65 ms; shift-click was 0.66 and 0.85 ms; peak RSS was 1881 and
1991 MB. The single 54.7 ms model-heartbeat outlier did not reproduce. These runs still do not
mount SwiftUI or measure frame presentation; the owner waived that profile criterion on 2026-10-11
after reporting acceptable in-use behavior.

Root causes from the measurements:

- Rejected: main-actor starvation. During sustained cold RAW decode the heartbeat never exceeded
  18 ms (about 13 ms over its 4-5 ms cadence) and never missed a 33 ms frame. Selection costs
  about 1 ms at 1500 items. Decode concurrency is bounded (4 running / 24 queued) and
  `releaseThumbnail` cancels queued decodes when a cell leaves the viewport
  (`testLargeColdLibraryBoundsDecodeWorkAndReleaseCancelsQueuedDecodes`).
- Fixed earlier (92a5ea8f): per-arrival `items.firstIndex(where:)` scans and whole-library
  filtering/sorting in `fillThumbnailQueue`. These were quadratic on the main actor; the numbers
  above are with the `itemIndex(for:)` cache in place. Pre-change baseline (same harness and
  fixtures on `92a5ea8f~1`, Release, M4 Pro): 300 files fill 1042 ms, heartbeat p50/p99/max
  5.0 / 5.4 / 18.0 ms, 0 of 428 gaps > 33 ms, select-all 0.28-0.47 ms, shift-click 0.34 ms, peak
  RSS 1894 MB; 1500 files fill 1953 ms, heartbeat 5.0 / 6.1 / 15.8 ms, 0 of 1337 gaps > 33 ms,
  select-all 1.41-1.83 ms, shift-click 1.70 ms, peak RSS 1936 MB. The scans cost roughly 1 ms per
  selection operation at 1500 items (select-all and shift-click about 2x slower than after the
  fix) and did not produce frame-length stalls at the model level, so they were a real but small
  contributor; fill time and peak memory are unchanged within fixture-order noise.
- Fixed in counterpoint verification: `requestVisibleThumbnails` rebuilt an ID-to-index dictionary
  by scanning all loaded items on every viewport update. It now resolves only the requested
  visible IDs through `itemIndex(for:)`, reusing the cached index and keeping repeated admission
  work proportional to the viewport.
- Remaining cost is decode time and transient memory, not UI-thread work. Filling a 30-cell window
  of cold RAWs takes 0.4-2.0 s depending on which fixtures lead, and four concurrent full decodes
  push peak RSS to about 1.9 GB (resident 1.3-1.5 GB afterwards). `PlatformThumbnailProvider`
  creates thumbnails with `kCGImageSourceCreateThumbnailFromImageAlways`, which decodes the full
  RAW instead of the embedded preview. Moving to an embedded-preview tier changes thumbnail pixels
  and frame-store signatures, so it is a separate quality decision, not part of this change.
- Not measured here: SwiftUI body/layout cost per frame in a mounted `LibraryGridView`. That needs a
  supervised Instruments session (Instruments could not record on this machine, see KRMA-860's
  note above). The model-level result suggests it is not main-actor decode or scheduling work.
- Still open and worth measuring with a mounted grid: the grid body reads selection at grid and row
  level, so a selection change re-evaluates hosted rows; `applyThumbnail` re-signals edited demand
  for every visible id on each arrival.

## Last-known-frame qualification matrix

The deterministic frame qualification is split across model, store, coordinator, package, and UI
boundary suites so injected failures stay reproducible and do not depend on a screenshot:

| Scenario | Deterministic coverage |
| --- | --- |
| Freshness rows, unresolved Looks, source replacement, color-space mismatch, and pixel-epoch changes | `PresentationFrameClassifierTests`, `LookSignatureTests` |
| Truncated/overflow/corrupt preview envelopes, unsupported storage format, per-entry isolation, LRU cap and pinning | `PresentationFrameEnvelopeTests`, `LatestPreviewFrameStoreTests` |
| Canonical frame reaches a fresh store within the two-second settle-to-disk bound; interrupted atomic replacement preserves the prior complete frame | `LatestPreviewFrameStoreTests` |
| Exact/stale/missing stored frames, candidate ordering, renderer failure, and obsolete generations | `WarmReopenPresentationTests`, `PreviewPresentationCoordinatorTests`, `EmbeddedFirstFrameTests`, `PreviewCutoverTests` |
| Idle warming fills all three frame tiers in viewport/LaunchHints order, uses one background editor admission per photo, skips exact source reads, pauses for system conditions, fences cancellation, protects pinned frames at the preview low-water threshold, and survives a package relaunch | `IdleFrameWarmerCoordinatorTests`, `RelaunchParityTests.testIdleWarmFramesRemainExactAcrossPackageRelaunch` |
| Same-ID Look replacement and unchanged Look scans | `LUTLibraryTests`, `AppViewModelTests`, `EditedThumbnailCoordinatorTests` |
| Transactional edit plus presented geometry and rollback | `PortableLibraryPackageTests.testEditRevisionAndPresentedGeometryPublishOrRollbackTogether` |
| Packed-frame stable keys, read-window bounds, compaction, write interruptions, and retry | `ThumbnailFrameStoreTests`, `PortablePackageMaintenanceTests` |
| Launch-hint schema faults, wrong library, removed IDs, viewport supersession, and stale completion | `LaunchHintsTests`, `LibraryBrowsingCoordinatorTests` |
| Rapid selection, newest-pending work, stale render/thumbnail publication, and actual drawable callbacks | `FilmstripThumbnailTests`, `ThumbnailSwitchLifecycleTests`, `IdentityRegressionGateTests`, `PreviewSurfaceTests` |

Persisted presentation frame reads are recorded by `FrameLookupLedger` with their surface, outcome,
and monotonic timestamp; the ledger stores no paths or image data. The one-line `FrameLookupSummary`
signpost groups outcomes by surface and names the most frequent rejection reason for quick cache-miss triage.

Run this matrix with `swift test`, then `scripts/ci-tests.sh fast`, `serial`, and `identity`. These
assertions establish correctness and bounded work; fake renderer timings remain orchestration data
and do not count toward the release latency budgets.

### Canonical preview write bound

`LatestPreviewFrameStore` writes canonical preview envelopes at user-initiated task priority. The
named `maxSettleToDiskDelay` is two seconds from the first queued frame; newer frames for the same
asset coalesce into that pending write without moving its deadline. The store test polls fresh store
instances until the frame is readable and never calls `flush()` or `shutdown()`. Its interruption
test damages the staged bytes immediately before atomic replacement and verifies that the prior
complete envelope remains readable. Existing replacement coverage verifies that a successful
write exposes the new complete frame.

### Idle package frame warming

`IdleFrameWarmerCoordinatorTests` uses a deterministic renderer and a real package fixture to
verify original thumbnails, edited thumbnails, and canonical previews. It checks viewport distance
before LaunchHints recency, background editor admission one photo at a time, metadata-only exact
hits, pause gates for Low Power Mode/serious thermal/inactive app state, unresolved Look blocking,
late-result cancellation, and preservation of an existing pinned preview at the low-water mark.
`RelaunchParityTests.testIdleWarmFramesRemainExactAcrossPackageRelaunch` fills the stores through
the warmer, closes the package, then reopens an `AppViewModel` and verifies the grid and editor use
those pixels without a source decode or render.

### Packed thumbnail write batching

`ThumbnailFrameStore` batches settled thumbnail frames and rewrites `index.json` once per append
batch. It flushes after 250 ms of quiet, at 32 pending records, on an explicit flush, or when the
batch reaches its named two-second maximum pending age from the first queued write. The two-second
age deadline does not move as new records arrive; with successful cache writes, this is the maximum
in-memory loss window during a sustained write burst. Count-triggered flushes can publish a batch
earlier and are accounted for separately in the rewrite bound. `ThumbnailFrameStoreTests` drives the
timers with a manual clock, verifies a continuously active batch is readable from a fresh store after
its age deadline, bounds index rewrites for a 200-write burst, and checks a failed append preserves
the previous index and can recover on retry.

### KRMA-734 release qualification attempt (2026-09-30)

The required warning gate, debug and Release app builds, full test suite, fast lane, serial lane, and
identity lane passed. `scripts/ci-tests.sh optional` was also run with the local `IMG_0371.DNG`
(8064×6048). It reported two failing test methods with three failed assertions: `ImageLoadingTests.testLoadingARAWGoesThroughCIRAWFilter`
could not prepare that DNG through `RenderEngine`; `RAWCapabilitiesTests.testEveryPerImageSeedLandsStrictlyInsideItsSliderRange`
found the decoder's Sharpness and Local Tone Map seeds at the slider maximum. The remaining 32
optional methods skipped because their separate benchmark switches or matching RAW/JPEG pair were
not available.

The Release drawable capture was attempted on an Apple M4 Pro Mac mini (12 CPU cores, 48 GB RAM),
macOS 27.2 build 26B5091g, source commit `986e73b41e0be9e87a31522c91ef715183c3dcf6`, with the same
DNG and a 1280×800 drawable target, 30 requested samples. The Release app build passed, but the
Release XCTest bundle did not link with the installed Xcode 27.0 beta (build 27A5252f): its SDK
reported unresolved SwiftUI opaque descriptors and an unavailable `CoreAudioTypes` framework.
The capture process never launched, so it produced no latency samples or drawable/frame counts.
This attempt is not release-budget evidence. The warm Edit, 30-cell hydration, crossfade/swap, and
layout budgets remain unmeasured until the Release capture can run with a supported test toolchain.

### KRMA-734 stable-toolchain re-verification (2026-09-30)

Re-run on an Apple M1 Pro MacBook Pro (10 cores, 16 GB), macOS 27.0 build 26A428, stable Xcode 27.0
(build 27A266a, macOS 27.0 SDK), commit `0c567dfec94c61d457d3f91e3999a6c7c13dd08f`. The warning
gate, debug and Release builds, fast lane, identity lane, `git diff --check`, and `dg validate` passed.
The serial lane failed in `MetalKernelParityTests.testGrainKeepsGoldenStatistics` and
`testMigratedKernelsRenderOnTheSoftwareRenderer`: the `grain-seed` golden's worst byte delta was 34
against the 32 tolerance (mean and standard deviation checks passed), so the golden is sensitive to
the OS build. Across the two observed systems, both Metal and software rendering produced a worst
byte delta of 34 on macOS 27.0 build 26A428 and 29 on macOS 27.2 build 26B5091g. These are alternate
valid noise patterns from implementation-defined single-precision `sin` range reduction, not a
change in grain character. The grain golden therefore checks mean and standard deviation within 3
levels, along with repeatability for the same seed and a changed result for a different seed; it
does not compare individual grain bytes across OS builds. The other migrated kernels retain their
pixel comparisons.

`scripts/run-kromora-capture.sh --benchmark metal-presentation --source realworldtest/DSC01019.ARW
--iterations 30` still failed before launching: the Release `KromoraKitTests.xctest` bundle fails to
link on stable Xcode 27.0 with the same unresolved SwiftUI opaque type descriptors (`View.tag(_:includeOptional:)`,
`View.task(name:priority:file:line:_:)`) and missing `CoreAudioTypes` framework. The failure is
therefore not specific to the beta SDK. No latency samples, drawable counts, or budget results exist.

### KRMA-738 stable Release capture retry (2026-09-30)

Retried on the selected stable Xcode 27.0 (build 27A266a, macOS 27.0 SDK), Apple M1 Pro MacBook Pro
(10 cores, 16 GB), macOS 27.0 build 26A428, commit `2bb86786e08925ac7506016a6ec6900aeb9ca7f5`,
using `DSC01019.ARW` and 30 requested iterations. The Release test sources compiled, but linking
`KromoraKitTests.xctest` failed with unresolved SwiftUI opaque type descriptors for
`View.tag(_:includeOptional:)` and `View.task(name:priority:file:line:_:)`, unavailable `CoreAudioTypes`,
and an SDK diagnostic that `SwiftUICore.tbd` cannot be linked by this client. The benchmark process
did not launch. The harness's configured drawable is 1280×800, but it was not created or measured;
latencies, frame counts, render admissions, transitions, and KRMA-734 budgets remain unmeasured.
Capture summary: `/tmp/kromora-capture/KRMA-738-stable-xcode-27-DSC01019-20260930-185223-summary.txt`.

### KRMA-738 stable Release capture (2026-09-30)

After KRMA-741 removed the eager `MaskingPanel.body` evaluation from the test bundle, the Release
`KromoraKitTests.xctest` links on stable Xcode 27.0 (build 27A266a). `scripts/run-kromora-capture.sh`
looked for a stale `KromoraPackageTests.xctest` name and aborted before tracing; it now uses
`KromoraKitTests.xctest`.

`scripts/run-kromora-capture.sh --benchmark metal-presentation --source realworldtest/DSC01019.ARW
--iterations 30` ran on an Apple M1 Pro MacBook Pro (10 cores, 16 GB), macOS 27.0 build 26A428,
commit `dd70dfb9d9fcacc90caf611078978ddd724e6d33`, Release configuration, `DSC01019.ARW` (ARW,
6336×9504 source extent) decoded through `CIRAWFilter`, 1280×800 drawable. Single automated run:
a 30-iteration warm transform phase after a 529 ms completed-texture warm-up, plus 5 settled
adjustment iterations; the Core Image/preview caches were warm for the measured phase.

| Metric | Value |
| --- | --- |
| Input to present p50 / p95 / p99 | 24.4 / 24.5 / 25.2 ms |
| Release to settled p50 / p95 / p99 | 41.0 / 49.5 / 49.5 ms |
| Warm presentation encoding p50 / p95 | 0.79 / 6.96 ms |
| Warm drawable acquisition p50 / p95 | 0.08 / 0.16 ms |
| Warm GPU p95 | 0.30 ms |
| Peak memory delta | 65.0 MB |

Trace: `/tmp/kromora-capture/KRMA-738-verify-DSC01019-20260930-201225.trace`.

This harness measures single-photo drawable presentation only. It does not emit confirmed and
provisional frame counts, render admissions, crossfades, thumbnail swaps, layout changes, main-actor
time before first suspension, or 30-cell grid hydration, and nothing else in the test target does.
These KRMA-734 budgets therefore remain unmeasured: warm Edit navigation p95 <= 50 ms with <= 2 ms
main-actor work before first suspension, exact warm Edit zero renders and one confirmed frame, stale
warm Edit one provisional plus at most one confirmed frame, and warm 30-cell hydration p95 <= 100 ms.
No target was redefined. (Superseded: the KRMA-744 capture below measures all four.)

### KRMA-742 last-known-frame Release capture (2026-09-30)

Ran `scripts/run-kromora-capture.sh --benchmark last-known-frame --source
realworldtest/DSC01019.ARW --iterations 5` on stable Xcode 27.0 (27A266a), macOS 27.0 build
26A428, Apple M1 Pro MacBook Pro (10 cores, 16 GB), Release configuration, commit
`29496b3df7cea4bc9e1d6b24074f15b5551ccb9d`. The source is ARW, metadata dimensions 9504×6336,
decoded with `CIRAWFilter`; viewport 1440×897 points and 2880×1794 backing pixels. Exact and stale
warm scenarios each ran once; the 30-cell grid and warm Edit selection ran five samples each.
The first grid hydration was 1095.0 ms. KRMA-744 later found that the warm grid loop did not wait
for the Library view to mount or yield to SwiftUI, and that Edit latency used a timestamp stamped
inside selection. Therefore the warm grid p95 and all Edit first-pixel timings below are invalid
measurements and must not be used as budget evidence. The recorded drawable and render counts remain
historical observations from that run, but the harness did not assert its exact/stale criteria.

| Scenario | p50 / p95 first-pixel or hydration | Frames (provisional / confirmed) | Render admissions | Other counts |
| --- | ---: | ---: | ---: | --- |
| Exact warm Edit | 211.7 / 211.7 ms (1 sample) | 1 / 1 | 0 | 0 crossfades; 0 thumbnail swaps; 2 layout changes |
| Stale warm Edit | 182.3 / 182.3 ms (1 sample) | 1 / 1 | 1 | 0 crossfades; 0 thumbnail swaps; 2 layout changes |
| Warm 30-cell grid | 0.135 / 0.135 ms (5 samples, invalid) | 0 / 0 | 0 | 0 crossfades; 0 thumbnail swaps; 5 navigation flips |
| Warm Edit selection | 196.3 / 197.2 ms (5 samples, invalid timing) | 5 / 5 | 0 | 0 crossfades; 0 thumbnail swaps; 10 navigation flips |

The warm Edit main-actor selection call p95 was reported as 289.0 ms. The corrected harness measures
the first drawable from before the selection call and separately rechecks both budgets. KRMA-743
tracks the main-actor work improvement; no KRMA-734 target was changed.

Trace and full capture summary:
`/tmp/kromora-capture-krma742/KROMORA-last-known-frame-DSC01019-20260930-213520.trace` and
`/tmp/kromora-capture-krma742/KROMORA-last-known-frame-DSC01019-20260930-213520-summary.txt`.

### KRMA-743 diagnostic Release capture (2026-10-01)

The selection path previously performed a portable-library page query and requested an active
edited thumbnail before starting the source load. Those supporting operations are now deferred or
owned by the visible-grid demand path. Selection begins the source transition promptly, while the
stored-frame lookup cancels an older read after yielding; its generation check prevents an old read
from clearing or publishing over a newer selection. Presentation signpost tokens hash the opaque
portable asset UUID directly instead of JSON-encoding the full source fingerprint.

On the same M1 Pro / Xcode 27.0 / macOS 27.0 setup, a 20-iteration Release capture was attempted
with the display awake. The pre-suspension selection call measured 1.23 ms in the single warm-up
sample that ran. The harness then timed out waiting for the RAW preview to settle: it observed one
embedded-JPEG drawable callback at 1,132.7 ms from selection, but no confirmed RAW drawable, so it
did not reach the warm samples or produce a valid p50/p95. This is not a pass for either KRMA-734
latency budget. The warm-up/window harness repair and follow-up capture status are tracked in
KRMA-744. Targets remain unchanged.

Capture summary and trace:
`/tmp/kromora-capture-krma743/KRMA743-retry-DSC01019-20260930-235547-summary.txt` and
`/tmp/kromora-capture-krma743/KRMA743-retry-DSC01019-20260930-235547.trace`.

### KRMA-744 harness repair and first valid capture (2026-10-01)

The harness now measures what the budgets describe (see the method above). Before this, every
attempt either timed out waiting for a drawable or skipped with `occlusionState=8192`; none
produced a record. The cause was the capture host, not the product: xctest never finished
launching or drained AppKit's event queue, so the window was never composited. A scratch probe
showed an `NSApplication.run()` loop (or manually draining events) reaches `occlusionState=8194`,
`active=true` within a second, while a bare `RunLoop` never does. A second, intermittent failure
(about one run in three hung at `provisional`, in a different step each time) was the
`presentedTime == 0` skip described above; with `zeroPresentedTimeFallback` set it did not recur in
8 short runs, a full 30-sample run, and both runs of the rewritten harness (a 5-sample run and the capture below). A deferred perceptual-digest publish in
`AppViewModel.presentAdjustedFrame` was investigated and ruled out for this hang (it never fired in
a failing run).

First valid capture: `scripts/run-kromora-capture.sh --benchmark last-known-frame --source
realworldtest/DSC01019.ARW --iterations 30`, Release, Apple M1 Pro, macOS 27.0 (26A428), stable
Xcode 27.0, commit `a130e6b27c0a7c66a50c7d6772c46549e57e298a` plus the KRMA-744 harness changes,
`DSC01019.ARW` (126 MB, 9504×6336), viewport 1440×897 points / 2880×1794 backing pixels, 86 s,
0 failures. Records:
`/tmp/kromora-capture/KROMORA-last-known-frame-DSC01019-20261001-101504-report.jsonl` (trace and
summary beside it).

| Scenario | p50 / p95 first pixel or hydration | Confirmed p95 | Frames (prov / conf) | Renders | Budget |
| --- | ---: | ---: | ---: | ---: | --- |
| Exact warm Edit (1 sample) | 627 / 627 ms | 933 ms | 1 / 1 | 0 | zero renders, one confirmed: **pass** |
| Stale warm Edit (1 sample) | 651 / 651 ms | 1282 ms | 1 / 1 | 1 | one provisional, ≤ 1 confirmed: **pass** |
| Warm 30-cell grid (30) | 193 / 214 ms | — | — | 0 | p95 ≤ 100 ms: **miss** |
| Warm Edit navigation (30) | 652 / 664 ms | 1009 ms | 30 / 30 | 0 | p95 ≤ 50 ms: **miss** |
| Main-actor before first suspension | p95 72 ms | — | — | — | ≤ 2 ms: **miss** |

Cold grid hydration was 723 ms (one visit, not a budget). Warm grid: 30 mounts, 330 body
evaluations, 0 thumbnail swaps. Warm Edit: 0 crossfades, 0 thumbnail swaps, 870 body evaluations
over 30 samples. These supersede the invalid 2026-09-30 grid and Edit-latency figures above; the
earlier exact/stale one-sample counts agree with the asserted results here.

**Diagnosis of the warm Edit miss.** A 1 ms `sample` of the xctest main thread during a 100-sample
run attributes **37% of all main-thread time to `AccelerateCrypto_SHA256_compress`, every sample of
it under `ImageSource.makePortableIdentity`**. For a URL-backed source that calls
`PortablePhotoSourceFingerprint.file(at:)`, which does `Data(contentsOf:)` and a full SHA-256 of the
126 MB RAW, and `SourceImportPlan.source` is a computed property, so each access builds a new
`ImageSource` and hashes again. The hashing lands at four points of one selection, all on the main
actor: inside `selectCollectionImage` itself (9% of main-thread time; the ~70 ms pre-suspension
miss), `AppViewModel.load` (5%), `SourceSessionCoordinator.prepare` (14%), and
`EditedThumbnailCoordinator.request` after the yield (9%). Roughly half a second of every ~1.4 s
handoff cycle is this hash, which accounts for most of the ~650 ms first pixel even when the stored
frame is exact (627 ms with zero renders). Not attributed: the remainder of the first-pixel time
(SwiftUI Edit-surface mount and inspector construction) should be re-measured after the hash is
removed from the path. The remedy is the portable-identity design question, not a harness defect:
`existing` identity is passed in but the content hash is still recomputed, so reuse it while the
file-change signature (size, modification date, resource identifier) is unchanged, and construct
the plan's `ImageSource` once. Any such change must keep the in-place-replacement identity tests
(KRMA-734) passing.

**Diagnosis of the warm grid miss (partial).** None of the SHA-256 time sits under grid
mount or thumbnail demand. The main-thread profile is dominated by SwiftUI graph updates and layout
(`ViewLayoutEngine.sizeThatFits`, `AG::Graph::update_attribute`, `NSHostingView` transactions): about
11 body evaluations and one full layout per grid entry. The grid re-enters at ~190 ms against a
100 ms budget with nothing else competing, so this needs its own focused profile of grid mount
(cell body cost, whether the 30 cells are laid out eagerly, and the `.onAppear` thumbnail demand);
it is separate from the Edit hashing finding.

Re-run from the repository root with the display unlocked:

```sh
caffeinate -d -t 1800 &
scripts/run-kromora-capture.sh --benchmark last-known-frame \
  --source realworldtest/DSC01019.ARW --iterations 30
```

then read `…-report.jsonl` (or the `LAST_KNOWN_FRAME_BUDGET_SUMMARY` line), and set
`KROMORA_LAST_KNOWN_FRAME_ENFORCE_BUDGETS=1` when the budgets are expected to pass.

KRMA-745 profiling attempt (2026-10-01): a five-sample Release Time Profiler run reported warm-grid
p50/p95 of 205.7 / 206.7 ms, with zero thumbnail swaps and zero render admissions
(`/tmp/kromora-grid-time-profile.jsonl`; trace `/tmp/kromora-grid-time-profile.trace`). Its full
XCTest main-thread sample set contains SwiftUI graph/layout work (`AG::Graph::UpdateStack::update`,
`ForEachState.item(at:offset:)`, `ContentView.body.getter`, and
`LibraryMosaicRow.body.getter`). This profile spans setup, Edit handoffs, and grid re-entry, so those
samples do not isolate the grid interval or quantify a specific view's contribution. A separate
SwiftUI-template recording produced no SwiftUI update rows. The profiling request therefore remains
open. A subsequent 30-sample capture after changing the grid's `AppViewModel` property from
an observed-object wrapper to a plain reference (the `@Observable` migration is complete) was skipped before measurement because the capture window was
not onscreen (`occlusionState=8192`, `isVisible=false`, `keyWindow=false`, `appActive=false`); it
provides no performance evidence. Keep the KRMA-734 target unchanged and complete the capture from an
unlocked, awake display before claiming a pass.

KRMA-738 verification re-run (commit `8bb287a7`, same host, 30 iterations, 88 s, 0 failures) reproduced
the capture: exact and stale warm Edit pass; warm 30-cell grid p50/p95 197 / 202 ms (miss, KRMA-745);
warm Edit navigation p50/p95 676 / 694 ms with main-actor p95 74 ms before first suspension (miss,
KRMA-743). Records: `/tmp/kromora-capture-738v/KRMA738v-DSC01019-20261001-104724-report.jsonl`.
Targets are unchanged.

KRMA-734 verification capture (commit `1145f266` plus the verification fixes below, same host, Apple
M1 Pro, macOS 27.0 (26A428), Xcode 27.0 (27A266a), 30 iterations, 2880×1794 backing, source
`DSC01019.ARW` 9504×6336; records `/tmp/kromora-capture-734v1/KRMA734v1-DSC01019-20261001-150054-report.jsonl`).
Structural budgets pass: exact warm Edit 0 renders / 1 provisional / 1 confirmed; stale warm Edit
1 render / 1 provisional / 1 confirmed; warm Edit navigation 0 renders, 30 provisional / 30
confirmed, main-actor time before first suspension p95 1.86 ms (≤ 2 ms; 1.99 ms in the prior
capture). Per ADR-LKF-001 the wall-clock budgets are release evidence, not a KRMA-734 gate, and
remain **unmet** and unchanged under KRMA-750: warm Edit first pixel p50/p95 265 / 278 ms (target
p95 ≤ 50 ms) and warm 30-cell grid p50/p95 219 / 230 ms (target p95 ≤ 100 ms).

### Last-known-frame measured state after KRMA-746/747/751 (2026-10-01)

Three consecutive `scripts/run-kromora-capture.sh --benchmark last-known-frame --source
realworldtest/DSC01019.ARW --iterations 30` runs on commit `4bbc5c5f`, Release, Apple M1 Pro,
macOS 27.0 (26A428), `DSC01019.ARW` (126 MB, 9504×6336), viewport 1440×897 points, 30 warm samples
each. Values are the median across the three runs, with the three individual p95 values in
parentheses. Reports: `/tmp/kromora-capture/KROMORA-final-{1,2,3}-DSC01019-20261001-*-report.jsonl`.

| Scenario | p50 | p95 | Budget | Result |
| --- | ---: | ---: | --- | --- |
| Exact warm Edit | 293 ms | 293 ms (286/293/313) | zero renders, one confirmed frame | **pass** |
| Stale warm Edit | 275 ms | 275 ms (274/275/276) | one provisional, at most one confirmed | **pass** |
| Warm Edit first pixel | 279 ms | 293 ms (287/293/294) | p95 <= 50 ms | miss (was 664 ms before KRMA-746/747) |
| Main-actor before first suspension | — | 2.03 ms (2.03/2.19/2.00) | <= 2 ms target; median p95 <= 3 ms passes (ADR-LKF-001 amendment) | **pass** (0.03 ms over the 2 ms target; was 72 ms) |
| Warm 30-cell grid re-entry | 227 ms | 235 ms (235/238/235) | p95 <= 100 ms | miss (unchanged across attempts) |

The whole-file SHA-256 on the main actor is gone (KRMA-746, KRMA-747). The first-pixel and grid
misses are tracked, unchanged and non-gating, by KRMA-748 and KRMA-749 under KRMA-750 (see
ADR-LKF-001). Exact warm Edit paints at about 290 ms with zero renders, so the remaining first-pixel
time is Edit-surface mount and SwiftUI work, not rendering or hashing.

### Last-known-frame measured state on Apple M4 Pro (2026-10-10)

Three consecutive direct Release runs of `LastKnownFrameReleaseBenchmark/testReleaseLastKnownFrameBudgets`
with `KROMORA_LAST_KNOWN_FRAME_ITERATIONS=30` on commit `3cba3952`, Apple M4 Pro, macOS 27.2
(26B5101f), Xcode 27.0 beta, `DSC01019.ARW` (9504×6336), viewport 1440×1032 points, 30 warm samples
for the grid and Edit-navigation scenarios. **These are direct runs without `xctrace`**: Instruments
could not record on this machine (`DTServiceHub` connection failure), so there is no Metal System
Trace, and the table below is not a like-for-like comparison with the 2026-10-01 M1 Pro table (different
chip, OS, viewport, and no tracing overhead). Values are the median across the three runs, with the
individual p95 values in parentheses. Reports: `/tmp/kromora-capture/lkf-direct-{1,2,3}.jsonl`.

| Scenario | p50 | p95 | Budget | Result |
| --- | ---: | ---: | --- | --- |
| Exact warm Edit | 365 ms | 365 ms (365/375/363) | zero renders, one confirmed frame | **pass** |
| Stale warm Edit | 363 ms | 363 ms (364/362/363) | one provisional, at most one confirmed | **pass** |
| Warm Edit first pixel | 361 ms | 387 ms (389/387/387) | p95 <= 50 ms | miss |
| Main-actor before first suspension | — | 99.0 ms (99.2/99.0/99.0) | <= 2 ms target; median p95 <= 3 ms | **miss** |
| Warm 30-cell grid re-entry | 142 ms | 147 ms (147/147/147) | p95 <= 100 ms | miss |

Exact and stale warm Edit are single-sample scenarios by design (`sampleCount` 1); their p50 and p95
are that sample. One run recorded a single zero-presented-time fallback in each scenario; the other two
recorded none.

Compared with 2026-10-01 the grid re-entry p95 improved (235 to 147 ms) but still misses its 100 ms
budget. The main-actor time before the first suspension is about 99 ms, far above the 2.03 ms measured
after KRMA-746/747 and close to the 72 ms that fix removed. This is not explained by the
hardware change: a faster chip should lower it. KRMA-860 found the cause (below), so the 99 ms is a
regression that has since been fixed, not a baseline. The warm Edit first-pixel p95 (387 ms) was
inflated by the same main-thread starvation.

#### Post-fix state (KRMA-860, 2026-10-10)

Cause: whole-file SHA-256 hashing on the main actor while building an `ImageSource`, about 50 ms for a
126 MB ARW. Two paths: (1) `makePortableIdentity` compared the persisted file-change signature with
`==`, but package dates are whole seconds, so it never matched; (2) browsing assets carry a placeholder
signature, so edited-thumbnail requests, adjacent-preview prefetch, the idle warmer, and open all
rehashed (about 35 in a row at idle). Fixes: `2eaef446` (tolerant `isSameFileSnapshot`), `0b152709`
(keep the stored hash for a real identity with a browsing signature; legacy `browsing-v1` identities
still hash), `871d216d` (`wholeFileRehash` log line).

Post-fix evidence is a **dev-build** photo-switch timeline (three Library to Edit switches, KRMA-869
log), not the Release `last-known-frame` p95 series:

| Phase | Before | After |
| --- | ---: | ---: |
| `selectPortableItem` | 50.8 ms | 2.4 ms |
| `selectionSyncReturned` | 100.9 ms (303.8 in one run) | 2.8 ms |
| `loadSyncPrefix` `planMs` | 49-50 ms | 0 ms |
| `beginLoadScheduled` | 520 ms | 32 ms |
| First pixel, stored frame | 1,313-1,955 ms | 74 / 192 / 205 ms |

No `wholeFileRehash` runs on the main thread; the remaining ones are off-main in source preparation
(`hadStoredSignature=false`, 50-62 ms each).

**Release measurement (2026-10-11, KRMA-860):** three supervised `last-known-frame` runs on Apple M4 Pro /
macOS 27.2, DSC01019.ARW, 30 warm samples each, run with `--no-trace` because Instruments could not
record (`DTServiceHub` error). Run 1 used `873684f2`; runs 2 and 3 used `d2d1c72b`. Main-actor time
before first suspension p95 (warm Edit navigation) was 1.47, 1.52, and 1.48 ms, **median 1.48 ms**, inside
the <= 3 ms budget. Selection sync is about 1.4 ms per switch. For context, warm Edit first-pixel p95 was
187-197 ms and warm 30-cell grid p95 154-157 ms; both miss the old optional 50/100 ms budgets, which were
closed as won't-do after a release build felt fast (KRMA-748/749/750). Regression guard without a
window: `ImageSourceIdentityReuseTests` (the date round-trip test fails without the fix).

### Last-known-frame measured state on Apple M1 Pro (2026-10-14)

One `scripts/run-kromora-capture.sh --benchmark last-known-frame --source realworldtest/DSC01019.ARW --iterations 30`
run on commit `aef050e8`, Release, Apple M1 Pro (16 GB), macOS 27.0.1 (26A434), `DSC01019.ARW`
(9504×6336), viewport 1440×897 points, backing 2880×1794. Instruments recorded a Metal System Trace,
so this is comparable to the 2026-10-01 M1 Pro table above and not to the 2026-10-11 M4 Pro
`--no-trace` series. The XCTest passed (1 test, 0 failures, 44.7 s). Budgets were not enforced.
Report, summary, and trace:
`/tmp/kromora-capture/KROMORA-last-known-frame-DSC01019-20261014-084221-report.jsonl`,
`-summary.txt`, and `.trace`.

| Scenario | p50 | p95 | Samples | Budget | Result |
| --- | ---: | ---: | ---: | --- | --- |
| Exact warm Edit | 268 ms | 268 ms | 1 | zero renders, one confirmed frame | **pass** |
| Stale warm Edit | 228 ms | 228 ms | 1 | one provisional, at most one confirmed | **pass** |
| Warm Edit first pixel | 249 ms | 286 ms | 30 | p95 <= 50 ms | miss |
| Main-actor before first suspension | — | 1.32 ms | 30 | <= 2 ms; median p95 <= 3 ms passes | **pass** |
| Warm 30-cell grid re-entry | 210 ms | 247 ms | 30 | p95 <= 100 ms | miss |

`LAST_KNOWN_FRAME_BUDGET_SUMMARY exact=PASS stale=PASS grid=FAIL edit=FAIL`. Exact warm Edit had 0
render admissions, 1 provisional, and 1 confirmed frame. Stale warm Edit had 1 render admission,
1 provisional, and 1 confirmed frame. Warm Edit navigation had 0 render admissions, 0 crossfades,
0 thumbnail swaps, and 30 provisional / 30 confirmed frames. The grid had 30 mounts, 0 thumbnail
swaps, and 0 render admissions. Cold grid hydration was 1270 ms (one visit, not a budget).
`zeroPresentedTimeFallbacks` was 1 on exact warm Edit and 2 on the other three scenarios, which is
normal for this harness; the times are handler time.

Cite this capture for later M1 Pro traced runs. It sits in the same band as the 2026-10-01 three-run
median (Edit first-pixel p95 293 ms, grid p95 235 ms, main-actor p95 2.03 ms) after the Library and
Edit paths changed substantially. The 50 ms and 100 ms misses stay the closed won't-do work in
KRMA-748, KRMA-749, and KRMA-750. A wall-clock miss on an unchanged tree is a handoff with this
profile (ADR-LKF-001); do not start another capture to reproduce it.

### Warm navigation profile without a window (KRMA-1002, 2026-10-14)

`WarmNavigationProfileBenchmark` (optional lane; `KROMORA_WARM_NAVIGATION_PROFILE=1 swift test -c release --filter WarmNavigationProfileBenchmark`)
mounts the shipping `ContentView` in an `NSHostingView` that is never attached to an `NSWindow`,
lays it out by hand at 1440×897 points, and drives `selectCollectionImage` / `navigate(to:)`. It
uses the exact stored frame, so the warm Edit path is the zero-render case. Two runs, Release,
Apple M4 Pro (48 GB), macOS 27.2 (26B5112a), commit `6568ffbd`, `DSC01019.ARW` (9504×6336), 30
samples after 5 unmeasured warm-up opens, package library of 30 items, no window, no compositor.
These are **not** comparable to the M1 Pro capture above (different chip, no display path); the
only like-for-like context is the 2026-10-11 M4 Pro capture (Edit p95 187-197 ms, grid p95 154-157 ms).

| Phase (p50 / p95, run 1; run 2 in parentheses) | Library → Edit | Edit → Library |
| --- | ---: | ---: |
| State publication (`selectCollectionImage` / `navigate` return) | 0.33 / 0.35 ms (0.32 / 0.37) | 0.03 / 0.03 ms |
| View mount + layout (first synchronous `layoutSubtreeIfNeeded`) | 24.6 / 28.8 ms (25.0 / 27.3) | 28.4 / 29.9 ms (28.4 / 30.3) |
| All layout passes until settled | 30.6 / 35.7 ms (31.5 / 42.1) | same as first pass |
| Frame hydration (selection → `previewSurface.image` set) | 46.9 / 54.7 ms (46.5 / 58.1) | 28.4 / 29.9 ms (grid cells already hydrated) |
| Drawable presentation | not measurable without a window | not measurable without a window |

Counts: warm Edit admitted 1 and 2 renders over 30 samples (plus 1 in the 5 warm-ups) because with no
window the presentation session never confirms; the capture's zero-render result remains the
authority. Edit → Library admitted 0. Body evaluations per sample: about 10.5 (Edit) and 4.0 (grid).
`AppViewModel.document` published **0** Observation invalidations per sample in both directions.

The unattached hosting view has no SwiftUI App/Scene lifecycle. A counterpoint rerun on 2026-10-14
at `1633ec3f` emitted SwiftUI `SceneStorage` warnings from `LibraryGridView` and used the default
constant binding for `libraryFacetSidebarPresented`; the benchmark does not manipulate this
control. Treat this as a no-scene harness limitation when interpreting layout timings.

What this shows. On this machine the whole main-actor chain up to a hydrated frame is about 47-58 ms
for Edit and about 30 ms for the grid, and state publication is under 0.4 ms. Mounting and laying
out the hierarchy is a single synchronous pass of 25-29 ms and is the largest window-independent
piece. This breakdown does not attribute the remaining display-bound interval: the M4 window-free
profile and the 2026-10-11 M4 capture used different methods and commits, while the 2026-10-14 M1
capture is a different machine. Do not subtract these measurements to estimate a drawable,
compositor, or window-layout remainder. Some capture timestamps are callback-handler fallbacks,
which also limits attribution. The profile does **not** show `document` invalidation rebuilding
Light, Color, Effects, and the preview together on this path (document never published), so no
Observation-splitting ticket was filed.

Proposed targets (proposals only; nothing is adopted in code, and KRMA-952 decides):

| Target | Proposal | CI-assertable? |
| --- | --- | --- |
| First meaningful pixels (stored frame on canvas) | p95 ≤ 150 ms on M4-class, ≤ 250 ms on M1-class | Supervised capture only; window-free proxy: hydration p95 ≤ 100 ms (this benchmark, optional lane) |
| Usable controls (inspector sliders respond) | main-actor work before first suspension p95 ≤ 3 ms (already asserted); mount + layout pass p95 ≤ 40 ms | Pre-suspension is already structural; layout is optional-lane evidence |
| Final-quality settlement | confirmed full-quality frame p95 ≤ 1 s with ≤ 1 render | Render counts in CI (`WarmReopenPresentationTests`); time is supervised |
| p99 frame gaps during navigation | no gap > 50 ms after first pixel | Supervised capture only (needs a display link) |
| Cancellation under rapid navigation | N rapid selections leave one live session, 0 stale-generation presentations | Yes, fake-engine tests (`PreviewPresentationCoordinatorTests` style) |

Reproduce with the command above; do not run `scripts/run-kromora-capture.sh` for this question.

### Bundled Look load cost (KRMA-1113, 2026-10-26)

`BundledLookLibrary.load()` runs synchronously inside `LUTLibrary.init` on the main thread. Measured in a
release build (`swift test -c release -Xswiftc -enable-testing`, no window) on Apple M4 Pro with 20
generated 33^3 text cubes (35,937 rows each, ~750,000 lines):

| Loader | 20 x 33^3 cubes | Shipping set (14 cubes, one 33^3) |
| --- | --- | --- |
| Serial (before) | 0.748-0.753 s, main thread | 0.109 s |
| Parallel across cores (after) | 0.216-0.239 s, main thread | not re-measured |

About 37 ms per 33^3 cube serially, which is too much to add to launch for ~20 cubes. The fix parses the
independent cubes with `DispatchQueue.concurrentPerform` and folds results back in manifest order, so
duplicate detection, warnings, stable ids and Look output are unchanged. The load is still on the main
thread (~0.22 s for the full film family); moving it off the main actor or to a binary resource is the
next step if the budget is tightened.

### Render-key hashing baseline (KRMA-954, 2026-10-24)

`RenderKeyHashingBenchmark` (optional lane; `KROMORA_RENDER_KEY_BENCHMARK=1 swift test -c release
--filter RenderKeyHashingBenchmark`, `KROMORA_RENDER_KEY_ITERATIONS` defaults to 30) uses a real
`RenderEngine` and no window. It times the JSON + SHA-256 cache-identity digests in a warm
interactive request, one durable `editHash`, and the extra component hashes on a first mask-payload
cache miss, beside a 30-tick exposure drag. The warm request has 19 digests for five masks; the
first request has 24 because `DefaultLocalMaskResolver` hashes each component definition once more.
The real-engine drag recorded 150 payload-cache hits and five misses. Verification rerun on Release,
Apple M4 Pro, macOS 27.2, 30 iterations; medians:

| Recipe | Warm digests / ms | Cold digests / ms | `editHash` | Engine ms / warm request (p95) |
| --- | ---: | ---: | ---: | ---: |
| Plain document | 6 / 0.153 | 6 / 0.152 | 0.049 ms | 3.02 (3.64) |
| 5 brush masks (480 samples) | 19 / 4.763 | 24 / 5.483 | 0.810 ms | 168.62 (221.23) |
| 5 brush masks, large recipe (20,480 samples) | 19 / 173.573 | 24 / 202.743 | 29.204 ms | 636.64 (657.61) |

The shipped identity contract is in [Render identity](../architecture/engineering.md#render-identity). Child tickets record their before/after numbers below.

**KRMA-1098 main-actor identity (2026-10-24).** `markingManualEdits`, `AutoWorkflowCoordinator`'s
change check, and `PreviewFrameIdentity` now compare documents with `==` (Auto fingerprint cleared
via `EditDocument.visibleEditValue`) instead of `renderingHash`/`editHash`. The benchmark's
`main_actor_tick_ms` times one `markingManualEdits` plus one frame-identity construction. Before:
two `renderingHash` calls plus one `editHash` per presented frame (about 87.6 ms on the large
recipe at 29.204 ms each; plain about 0.15 ms). After (Release, M4 Pro, macOS 27.2, medians):

| Recipe | `main_actor_tick_ms` before | after |
| --- | ---: | ---: |
| Plain document | about 0.15 | 0.0005 |
| 5 brush masks | about 2.4 | 0.0007 |
| 5 brush masks, large recipe | about 87.6 | 0.0007 |

`EditDocumentIdentityTests` pins the durable `editHash` bytes for a fixture with a brush mask, a
Look, and an excluded Auto fingerprint.

**KRMA-1099 durable editHash memo (2026-10-24).** `EditDocument.editHash`/`renderingHash` read
`DurableEditIdentityMemo.shared`, a bounded (8) in-memory memo matched by `==` on `visibleEditValue`.
The bytes are unchanged (golden test), so no stored frame, revision, or cache is invalidated. Every
remaining consumer (preview classification and canonical writes, thumbnails, idle warmer, Look
strip, Auto fingerprint, measurement, Apple reference) now shares one digest per distinct document
value; `EditDocumentIdentityTests` asserts one computation per value over a 30-tick drag with six
consumers per tick (was six per tick). Concurrent first reads of one value coalesce on a per-value
slot, so simultaneous consumers share one computation (`testConcurrentMissesCoalesceIntoOneDigest`).
The Look preview cache key and async durable writes (canonical preview frame, idle-warmer write,
edited-thumbnail signature and revision, `storedFrameIsExact`) read `digestOffCaller(for:)`, which
computes a miss on the concurrent pool and never on the main actor. `testStoredFrameWithGoldenHashClassifiesExactAfterRoundTrip`
round-trips a frame signed with the golden pre-memo digest through `FrameClassifier` as `.exact`.
Remaining synchronous main-actor reads (open-time stored-frame classification and Auto) are not
per-tick paths.

First-miss cost over 30 distinct drag values (Release, M4 Pro, macOS 27.2, medians; "before" is the
digest computed on the caller, "after" is the work left on the calling actor, the memo lookup):

| Recipe | before: first miss on caller ms | after: main-actor ms | off-caller end to end ms |
| --- | ---: | ---: | ---: |
| Plain document | 0.050 | 0.0005 | 0.050 |
| 5 brush masks | 0.797 | 0.0006 | 0.797 |
| 5 brush masks, large recipe | 28.482 | 0.0018 | 28.439 |

Repeat reads of a memoized value cost an `==` (about 15 µs worst case, < 0.01 µs on shared storage).

**KRMA-1100 `RenderDocumentIdentity` and engine memo (2026-10-24).** Adds the session-tier
identity value and `RenderDocumentIdentityMemo` (owned by `RenderEngine.documentIdentity(for:source:)`)
with no production call-site change; KRMA-1101 threads it through the render path. The benchmark's
`identity_build_ms` reports a cold build and a memoized build after an exposure tick (Release,
M4 Pro, macOS 27.2, 30 iterations, medians; the render path today still pays the 19 warm digests
above until KRMA-1101 lands):

| Recipe | cold build ms | memoized after exposure tick ms (p95) |
| --- | ---: | ---: |
| Plain document | 0.069 | 0.056 (0.059) |
| 5 brush masks | 2.280 | 0.056 (0.059) |
| 5 brush masks, large recipe | 86.897 | 0.058 (0.066) |

`RenderDocumentIdentityTests` covers equal documents (including a JSON round trip), per-component
digest changes, memo miss versus cold build, a `NaN` field never reusing a digest, memo bounds,
and the `==` audit over representative `EditDocument` field edits.

**KRMA-1101 render path on `RenderDocumentIdentity` (2026-10-26).** `RenderEngine` builds the
identity once per request (`documentIdentity(for:source:)`) and threads it through `RenderBuildPlan`
(mask recipe fence and revision-ledger document key), the preview key, `DevelopedSourceCacheKey` and
the RAW `OutputKey`, both processing-prefix keys, `LocalMaskCacheKey.definitionHash`, and
`LocalMaskResolveRequest.definitionHash`. No `digest(document)`, `digest(rawDevelop)`,
`digest(localAdjustments)`, or `digest(component.source)` call remains in `RenderEngine.swift` or
`LocalMaskRendering.swift`. The benchmark's mirrored set is now the two memoized identity lookups a warm
request makes (an exposure-tick build plus a memo hit) and, for a first cache miss, one cold build.
Release, M4 Pro, macOS 27.2, 30 iterations, medians:

| Recipe | Warm digest ms/request before → after | First cache miss ms before → after |
| --- | ---: | ---: |
| Plain document | 0.153 → 0.064 | 0.153 → 0.067 |
| 5 brush masks | 4.7 → 0.068 | not baselined separately → 2.286 |
| 5 brush masks, large recipe | 173.573 → 0.067 | 202.743 → 85.204 |

`RenderCacheTests.testDocumentIdentityKeysReuseAndInvalidateTheRightCaches` proves an exposure tick
reuses the developed-source and mask-payload entries, and that a brush edit, a RAW-develop edit, and a
crop edit miss the mask, developed-source, and preview caches respectively.

**KRMA-1102 per-stroke brush identity (2026-10-26).** `BrushStrokeDigest` memoizes
`RenderCacheHash.digest(stroke)` per stroke ID and reuses it by `==` (O(1) for strokes that share
sample storage). A brush definition digest is SHA-256 over the ordered per-stroke digests.
`RenderDocumentIdentity` uses it for mask component digests, and for the `localAdjustments` and mask
recipe digests through `RenderCacheHash.sessionDigest`, a session-only encoding that substitutes the
composition for the samples; the durable `BrushMaskDefinition` encoding and `editHash` are unchanged.
`LocalMaskRenderer`'s stroke raster cache key reuses the same per-stroke digest. The benchmark's
`paint_tick_identity_ms` appends one sample to the last stroke of the last brush mask per tick and
times the memoized identity build. Release, M4 Pro, macOS 27.2, 30 iterations, medians:

| Recipe | Paint-tick identity ms before → after |
| --- | ---: |
| Plain document | not applicable (no brush) |
| 5 brush masks (48-sample active stroke) | 1.68 → 0.198 |
| 5 brush masks, large recipe (512-sample active stroke) | 61.9 → 0.839 |

The plain document's warm request is unchanged by this ticket (0.061 ms, two memoized lookups). The
first-miss identity build for brush recipes now reads about 0.17 ms in the benchmark only because the
process-wide stroke memo is already warm from earlier iterations; a truly cold process still encodes
each stroke once (about 56 ms for the large recipe).

### Persisted package identity hash reuse (KRMA-753, 2026-10-01)

Release last-known-frame capture after reusing the asset record's content hash for an unchanged
embedded original: `scripts/run-kromora-capture.sh --benchmark last-known-frame --source
realworldtest/DSC01019.ARW --iterations 30 --capture-id KRMA753 --output-dir
/tmp/kromora-capture-krma753`. One run on Apple M1 Pro / macOS 27.0 (26A428), Xcode 27.0,
9504×6336 DSC01019.ARW, 1440×897-point viewport, 30 warm navigation samples. The warm Edit
first-pixel p50/p95 was 264.3 / 283.0 ms, versus the three-run KRMA-746/747 baseline median p95
of 293 ms (about 10 ms lower in this run). The 50 ms p95 target remains unmet. Main-actor time
before first suspension was 1.96 ms p95. Exact and stale warm Edit structural checks passed; the
warm 30-cell grid p95 was 221.9 ms and remains over its 100 ms target. Capture records and trace:
`/tmp/kromora-capture-krma753/KRMA753-DSC01019-20261001-201014-report.jsonl` and
`/tmp/kromora-capture-krma753/KRMA753-DSC01019-20261001-201014.trace`.

Also fixed in this pass: a package-library photo selected from the filmstrip left the previous
photo's pixels on the canvas while its record resolved. `AppViewModel.openImage` now clears the
surface and resets the presentation session before that suspension, covered by
`LibraryBrowsingProjectionTests`. Full gate on `4bbc5c5f`: warning gate, `fast`, `serial` (455
tests), and `identity` (4 tests) all pass.

### Edit-panel stored-edit adoption (KRMA-755)

The Edit panel binds to `AppViewModel.document`. The stored edit document is a small read that now
starts in `SourceSessionCoordinator.begin` at selection and is published through
`onStoredDocumentLoaded` as soon as it is read; `AppViewModel.adoptStoredDocumentValues` puts it on
the panel. Before this change it was published only after `engine.prepareSource` returned, and
preparation is serialized behind the previous source, so the panel waited for the RAW to prepare
while the pixels (from the stored frame) did not. The source-dependent reconciliation
(`adoptStoredEdits`: source size, mask selection, corrective render, histogram, deferred preview)
is unchanged and still runs after preparation. If the stored document reached the panel before the
first render was scheduled, that render already uses it and no corrective render is queued.

`StoredEditAdoptionBenchmark` measures it without a window, so it needs no unlocked display:

```sh
KROMORA_STORED_EDIT_ADOPTION_BENCHMARK=1 KROMORA_STORED_EDIT_ADOPTION_ITERATIONS=10 \
swift test -c release --filter StoredEditAdoptionBenchmark
```

It reopens a package with a stored exposure edit for each sample (real `RenderEngine`, real RAW,
empty frame store, production browsing items) and prints one `STORED_EDIT_ADOPTION` line. Release,
Apple M1 Pro, macOS 27.0, `DSC01019.ARW` (126 MB), 10 samples each, milliseconds from selection:

| | Panel has stored values (p50 / p95) | Source prepared (p50) | Photo ready (p50 / p95) |
| --- | ---: | ---: | ---: |
| Before | 295 / 308 | 295 | 915 / 1354 |
| After | **154 / 197** | 292 | **703 / 740** |

Before the change the panel received its values at exactly the instant preparation finished (lead
0.0 ms). After it the panel leads preparation by about 138 ms at the median, and the photo settles
about 210 ms sooner because the redundant corrective render is gone. The panel now has its values
before first pixel (about 290 ms in the last-known-frame capture). What remains in the 154 ms is the
package-record resolution hop in `openImage` plus the edit read; it has not been profiled.

Deterministic coverage (`StoredEditAdoptionTests`, fake engine with source preparation held open):
the panel gets the stored values while preparation is pending; the first render uses the stored
document so no canvas render uses the identity document; and a superseded selection never publishes
the old photo's values. All three fail on the previous code.

#### Warm switch and histogram timing (KRMA-757)

The opt-in benchmark now reports both `relaunch` and `switch`. Relaunch retains the one-photo,
fresh-view-model setup above. Switch imports three copies of the RAW with distinct stored exposure
values, opens A and waits for its histogram, then measures B→C→B while the same view model remains
open; it returns to A between rounds. A histogram sample counts only when its `HistogramData` differs
from the previous photo's value, since the prior chart intentionally remains visible during a switch.

Release, Apple M4 Pro Mac mini, macOS 27.2, `DSC01019.ARW` (126 MB): 10 relaunch samples and 30 warm
switch samples (10 A→B→C→B rounds), milliseconds from selection. Histogram-after-ready is
`histogram - ready` at p50.

| Scenario | Panel stored values (p50 / p95) | Source prepared (p50 / p95) | Photo ready (p50 / p95) | Histogram (p50 / p95) | Panel lead p50 | Histogram after ready p50 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Relaunch (10) | 451 / 514 | 618 / 778 | 901 / 1111 | 916 / 1129 | 170 | 16 |
| Warm switch (30) | 95 / 296 | 188 / 424 | 188 / 684 | 244 / 697 | 93 | 56 |
| Warm switch after neighbour warming (KRMA-758, 30) | **92 / 140** | 182 / 268 | 182 / 649 | 237 / 662 | 91 | 54 |

On this run, the histogram followed ready by 15.8 ms at the relaunch median and 55.6 ms after a warm
switch. Warm-switch panel adoption was 95.1 ms at p50, below the cold relaunch's 450.9 ms.

KRMA-758 ran the same Release switch scenario on Apple M4 Pro, macOS 27.2, using 10 rounds and the
same 126 MB RAW. The warmed neighbour reached the panel in 91.6 ms at p50 (140.2 ms p95), compared
with the KRMA-757 baseline of 95.1 ms p50 (296 ms p95). The median improved by 3.5 ms but missed the
under-50 ms aim. The warmed path still measures selection through publication as a whole; the
remaining time in the document cache-hit validation and source handoff has not been separately
profiled, so no additional machinery was added.

#### Histogram delay investigation (KRMA-759)

The same Release `StoredEditAdoptionBenchmark` was run on an Apple M4 Pro Mac mini with macOS 27.2
and `DSC01019.ARW`. The KRMA-757 baseline was 54.1 ms histogram-after-ready p50 across 30 warm
switches. A 30-switch run that temporarily admitted histogram work at comparison priority before
the supporting comparison render measured 54.4 ms p50, so changing queue order did not improve the
result. The temporary scheduling change was removed.

To split the delay, a temporary monotonic timestamp probe recorded the confirmed-frame callback,
histogram enqueue, scheduler operation start, and completion of `engine.histogram` for 9 warm-switch
samples. At p50, confirmed frame to enqueue was 0.013 ms, scheduler queue wait was 0.075 ms, and the
histogram call took 53.3 ms. This is compute-bound; the histogram's bounded Core Image rasterization
accounts for essentially all of the roughly 55 ms after-ready delay. The probe was removed, and no
product change was retained. The previous chart remains visible while this computation runs by
design, which adds to the perceived delay after a photo switch.

## Package import throughput measured state (KRMA-840, 2026-10-09)

Use the window-independent package transport harness in **Release**. Debug builds inflate Swift
loop, JSON, path-validation, and observation costs and are not throughput evidence. The harness
creates fresh temporary packages and deterministic camera-sized byte payloads (not decoded images):
200 small files totaling 64 MiB (192 × 256 KiB plus 8 × 2 MiB), and 12 large files totaling
512 MiB (8 × 32 MiB plus 4 × 64 MiB). Source generation and package creation are outside the timer;
SHA-256, duplicate-catalog construction, lease renewal, staging, and each source's durable commit
are inside it. The disposable index delta/write is reported separately. No window is created.

```sh
KROMORA_IMPORT_BENCHMARK=1 swift test -c release \
  --filter PortablePackageImportPerformanceTests

# Optional read-only camera source; defaults to twelve non-hidden files in filename order.
KROMORA_IMPORT_BENCHMARK=1 \
KROMORA_IMPORT_SOURCE_DIR=/Volumes/Card/DCIM/100MSDCF \
swift test -c release --filter PortablePackageImportPerformanceTests
```

`KROMORA_IMPORT_SAMPLES` defaults to three. `KROMORA_IMPORT_SOURCE_COUNT` and
`KROMORA_IMPORT_SOURCE_OFFSET` select a bounded card sample; `KROMORA_IMPORT_CHUNK_SIZE` allows
chunk-size experiments. The optional suite is excluded from the required fast/serial lanes.
`IMPORT_THROUGHPUT` prints decimal MB/s, wall time, index time, and opt-in per-phase totals.
`read`, `hash`, and `write` are nested within `staging`; staging also includes record/membership
encoding and path work. `begin` includes lease renewal and the initial journal. `commit` includes
flushes, destination SHA-256 verification, durable publication journals, renames, and cleanup.

`F_NOCACHE` on the sequential reference prevents that pass from intentionally filling the cache;
it does **not** evict pages cached by an earlier import. Generated files start in the write cache,
so their read reference measures cache throughput, not physical SSD speed. For card evidence, use
files not previously imported/read in the session and report cold and warm results separately.
Do not interpret a subsequent multi-GB/s card result as reader throughput or purge global caches
to hide this distinction. The optional camera originals are only read and are never copied into
the repository.

Measurements used an Apple M4 Pro, 48 GB RAM, macOS 27.2 (26B5101f), Xcode 27.0 beta
(27A5252f), a temporary destination on the internal APFS SSD, and a 128 GB USB/ExFAT removable
card. The baseline was `32e3f688` plus timing-only instrumentation; all timed runs used streamed
copying (no APFS clone shortcut), 1 MiB chunks, and fresh empty packages. Generated results are
medians of three runs. A separate 4 MiB baseline experiment produced 2.68 MB/s small and
297.73 MB/s large, giving no reason to increase the default chunk or cancellation bound.

| Mix | Baseline MB/s | After MB/s | Change | Baseline / after wall time |
| --- | ---: | ---: | ---: | ---: |
| Generated small, cache resident | 2.74 | 4.23 | +54% | 24.52 / 15.85 s |
| Generated large, cache resident | 301.87 | 394.77 | +31% | 1.779 / 1.360 s |
| Camera RAWs, first cold pass | 84.51 | 87.12 | +3.1% indicative | 17.97 / 17.57 s |

The cold card baseline used twelve RAWs totaling 1,518,751,744 bytes; after used twelve different,
previously unread RAWs totaling 1,530,351,616 bytes (`KROMORA_IMPORT_SOURCE_OFFSET=24`). Their
sequential references were 93.77 and 94.86 MB/s. These are single cold observations of different
file groups, not a statistically established 3.1% card improvement. After import achieved **92%**
of its sequential reference. Subsequent cached card samples reached 561–565 MB/s before and
614–655 MB/s after; their 9.7–11.1 GB/s reference rates identify them as cached, and they are
excluded from cold-reader evidence.

Representative phase totals in seconds (the generated rows are the median-throughput runs):

| Mix / version | Catalog | Begin | Read | Hash | Write | Staging, inclusive | Commit | Index |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Small before | 0.0527 | 2.4118 | 0.0205 | 0.0385 | 0.0178 | 7.4853 | 14.5361 | 0.0049 |
| Small after | 0.0517 | 2.3815 | 0.0184 | 0.0366 | 0.0168 | 1.3842 | 12.0023 | 0.0055 |
| Large before | 0.0514 | 0.1245 | 0.0532 | 0.1873 | 0.0399 | 0.6838 | 0.9179 | 0.0003 |
| Large after | 0.0515 | 0.1245 | 0.0491 | 0.1794 | 0.0404 | 0.3076 | 0.8755 | 0.0003 |
| Cold card before | 0.0536 | 0.1240 | 15.4283 | 0.4910 | 0.1816 | 16.5022 | 1.2895 | 0.0004 |
| Cold card after | 0.0547 | 0.1208 | 15.3697 | 0.4965 | 0.1804 | 16.0927 | 1.2970 | 0.0003 |

The measured small-file bottleneck was fixed transaction overhead, not read chunking or SHA-256.
Staging no longer repeats durable file flushes and file-list journal writes that commit already
performs. Recovery discards all preparation under the durable initial journal; commit still
persists the complete list, flushes every file, verifies the destination hash/length in bounded
1 MiB chunks, and durably journals every publication boundary. One transaction per source,
lease renewal, duplicate policy, and already-committed successes survive cancellation unchanged.
Small files still pay approximately 60 ms/source in commit plus 12 ms/source to begin/renew: that
integrity floor explains why their throughput remains far below a reader's sequential bulk rate.

For cold RAWs, reading takes 15.37 of 17.57 seconds. Source SHA-256 (0.50 s), writes (0.18 s), and
commit/verification/publication (1.30 s) explain most of the remaining gap; the reference pass also
warms filesystem metadata and read timing varies. Overlapping hashes or adding parallel card reads
would address a small fraction of this workload and was not justified by these measurements.
The duplicate catalog is built once (about 53 ms for an empty library); this harness does not
establish its cost in a populated library. The asynchronous app path applies the final index delta
once and coalesces its disposable write rather than synchronously rewriting it per source.

The redundant per-selection readability/yield loop was removed: scanned selections go directly
to the worker, which isolates source-open failures if media disappears. The progress sink publishes
at most ten work snapshots/second plus preparation/final totals, starts staging immediately, and
buffers only the newest snapshot when the main actor is busy. Streamed sources report bytes each
chunk and retain partial byte totals through cancellation or a source failure. Recovery, corruption,
known SHA-256, duplicate policies, per-source failure isolation,
cancellation during copy/checksum, and bounded progress tests cover these contracts.

This harness excludes the selector's decode/EXIF scan and the post-import grid/thumbnail work;
it does not establish end-to-end UI import latency. Those remain KRMA-839/KRMA-841 work. No
display-bound capture was run.

Final verification passed the warnings-as-errors build, 1,572 fast tests, 500 serial tests, the
44-test focused Release run including the benchmark, packaged app build/verification, and
`git diff --check`. `dg validate` passed with existing model-registry warnings. The first fast run
hit two assertions in the unrelated
`ThumbnailSwitchLifecycleTests.testFilmstripSelectionSchedulesOriginalBeforeAdjustedDrawableConfirmation`;
its focused rerun and both subsequent full fast runs passed without changing that test or product
path. This is a synchronization caveat, not evidence of an import regression.

### Info color-gamut view (KRMA-1132)

The Info tab's collapsed-by-default "Color Gamut" disclosure measures the edited result. While
collapsed or hidden it does nothing. Expanded, `AppViewModel.measureGamut()` asks `RenderEngine`
(`gamutSample(presentedImage:maxDimension:)`) to rasterize the last presented frame, already
completed on the GPU so no graph is rebuilt, into a float sample of at most 512 px on the long
side. The sample is RGBAf in extended-linear Display P3, so out-of-range (beyond-P3) values
survive. The pure `GamutTally(linearDisplayP3:)` then runs on a detached utility task. The
disclosure's `task(id:)` is keyed on the histogram's `sampleIdentity`, so it re-measures once per
edit or image switch and a cancelled task discards its result. Cost is one 512-px render plus a
tally of at most ~262k pixels, only while the disclosure is open. The plot is a 64x64 CIE 1976
u'v' density with sRGB and Display P3 triangles.

Tests: `GamutTallyTests` (pure tally) and `GamutSampleTests`, which push a generated
extended-linear image with sRGB-safe, P3-only and beyond-P3 quadrants through the production
`gamutSample` then `GamutTally` path (outside sRGB 50%, outside P3 25%).
`GamutSampleLocalFixtureTests` is the opt-in local-fixture lane. On the default edit it measured
(outside sRGB / outside P3): Sony ARW 0% / 0% (both files); iPhone DNG 0% to 4.46% / 0%. The
Sony figures match KRMA-1114's 0%; the iPhone maximum differs from KRMA-1114's 4.39% by 0.07
percentage points, within a stated 0.1-point tolerance. This measures the edited, tone-mapped,
512 px preview sample, while KRMA-1114 used a one-off decode, so small differences are expected.
The HEIC fixture is not a RAW extension, so this lane does not cover it.

### Look after corrections (KRMA-1178)

The Look sits after the core corrections and before global finishing (see
[Looks](../product/looks.md#render-order)). Coverage:

- `RenderPipelineTests` (serial): pixel proofs with non-linear cubes and non-neutral tone/colour/nodes
  that distinguish `Look(corrections(x))` from the old order; nodes precede the Look and are not
  dropped; the Light → Color → nodes sub-order; intensity 0/intermediate/1 blends from the corrected
  image; an unresolved Look renders as no Look; Texture/Clarity/Detail follow the Look; and the full
  local → crop → vignette → grain sequence with local exposure acting on the Look's output.
- `LookAfterCorrectionsEngineTests` (serial; the RAW method is optional): the real engine evaluates
  that graph at full scale; the processing prefix misses on a Look change and on a correction change
  and hits on a revisit; vignette/grain edits reuse it; a Look candidate equals the canvas with that
  Look chosen and shares the developed source; Save as Look samples corrections then Look; RGB-only
  changes do not re-decode a RAW.
- `LookLUTExportTests`: the support matrix lists corrections before the Look.
- `LookOrderMeasurementBenchmark` (optional) prints the LUT-domain clipping table in `../product/looks.md` and the
  interaction costs below: `swift test --filter LookOrderMeasurementBenchmark`.

**Measured 2026-11-04 (macOS 27.2, Apple Silicon, debug test build, window-independent
`RenderEngine`, 1024 px box, median of 12 warm `.preview` renders after one priming render).** No RAW
decoder output was requested during any of these RGB-only interactions.

| Interaction | RAW DSC00324 | JPEG DSC00366 |
| --- | ---: | ---: |
| Look intensity tick | 3.1 ms | 3.6 ms |
| Look switch (A/B) | 1.9 ms | 1.9 ms |
| Saturation tick (a pre-Look correction) | 3.5 ms | 3.4 ms |
| Clarity tick (spatial effect) | 4.0 ms | 3.9 ms |
| Grain tick (outside the prefix) | 2.3 ms | 2.1 ms |

The graded prefix is still one materialized image, so a correction, Look or intensity tick rebuilds the
whole prefix (as it did when the Look headed the chain); a grain/vignette/local tick reuses it. The
Look-browser candidates share only the developed source. A separate shared "corrections only" prefix
across candidates was considered and not built: candidates render at thumbnail size, where the
corrections are cheap, and a second materialized prefix would add a cache tier and invalidation rule
for no measured gain. The display-bound release capture was not run (it is not affected by this change
and is release-qualification evidence only).

### RAW highlight headroom evaluation (KRMA-1176)

`RAWHighlightHeadroomBenchmark` (optional; `swift test --filter RAWHighlightHeadroomBenchmark`, about four
minutes) prints decoder defaults and fixed-region highlight statistics for recovery, EDR, boost, shadow
boost, local tone map and the RGB Light controls on every local RAW (five Sony ARWs plus an iPhone 14 Pro
ProRAW, an iPhone 17 Pro ProRAW and a Samsung DNG; point `KROMORA_RAW_FIXTURE_DIR` at a folder of just
the DNGs to run those in about 100 s). Results and the decision to keep
Highlights/Shadows/Whites/Blacks on RGB are in
[RAW pipeline inspection](raw-pipeline.md#follow-up-highlight-headroom-and-tone-controls-evaluated-rgb-retained-krma-1176).
`RAWExposureRoutingTests.testToneSlidersStayRGBAndNeverRedevelopTheRAW` (fast) guards the routing.

`RAWHighlightHeadroomBenchmark` timings are **single-pass characterization**: one develop and a CPU
float readback per variant, with no warmed caches. They are not interaction latency (its RGB timings
ranged from 4 to 302 ms between runs).

#### RAW highlight-control interaction latency (KRMA-1182)

`RAWHighlightInteractionBenchmark` (optional; `swift test --filter RAWHighlightInteractionBenchmark`,
about 20 s for the eight local RAWs) is the app-level measurement: a fresh `RenderEngine` per file and
control, a 1024 px box, one first `.interactive` frame, 4 discarded warm-up ticks, 40 measured
`.interactive` ticks, then a `.preview` settled frame at a new value and its repeat, with decoder output
requests, filter constructions, developed-source hits/misses and processing-prefix materializations
read from `workStatistics()` / `cacheStatistics()`. It covers Highlights, Shadows, Whites, Blacks and
Contrast, plus decoder-routed Exposure as a reference, and asserts nothing about wall-clock time.

**Measured 2026-11-05 (macOS 27.2, Apple Silicon, debug test build, window-independent; five Sony ARWs,
two ProRAW DNGs and a Samsung DNG).** Warm RGB tick p50 2.9–4.1 ms and p95 3.0–4.8 ms (about 3 ms on
five files, about 4 ms on `DSC01019` and `DSC01153`; the five controls differ by at most 0.6 ms on a
file); first frame 87–338 ms; settled new-value frame 3–4 ms, repeat 2–3 ms; decoder-routed Exposure
tick p50 4.5–6.3 ms, p95 4.6–6.9 ms. Counters: the first frame makes 1 decoder output request and 1
filter construction; the 40 RGB ticks and the settled frame make **0** decoder output requests, 0
constructions and no developed-source cache traffic (the interactive session does not use that cache),
and materialize the processing prefix 39 times; the 40 Exposure ticks make 40 output requests and no
prefix materialization. So no RGB highlight control re-develops the RAW and none costs more than about
5 ms warm. Per-file ranges and the reading are in
[RAW pipeline inspection](raw-pipeline.md#follow-up-app-level-latency-of-the-rgb-highlight-controls-krma-1182).
The display-bound release capture was not run. Single run per file and control (a second full run
agreed within about 0.5 ms on every p50); the first row measured in a process and some Highlights
first frames include cold-start cost.

### RAW colour headroom and Color controls (KRMA-1179)

`RAWColorHeadroomBenchmark` (optional; `swift test --filter RAWColorHeadroomBenchmark`, about six minutes
for eight RAWs, so run one file per process by pointing `KROMORA_RAW_FIXTURE_DIR` at a folder holding it)
develops each local RAW with gamut mapping off and EDR 1/2 and prints extended-linear Display P3
statistics: out-of-range channel fractions, a saturated-subject region and a grey reference region, and
the same measurements after Saturation, Vibrance, mixer and grading edits with the Look off and with two
starter Looks, plus extreme decoder white balance. `testPrintGamutOffOutOfGamutRegion` compares the pixels
gamut mapping off leaves outside Display P3 with the gamut-mapped decode after one output transform. It asserts
nothing. Results, the decision to keep the Color controls on RGB and the decoder at its defaults, and the
limits are in
[RAW pipeline inspection](raw-pipeline.md#follow-up-raw-colour-headroom-and-the-color-controls-krma-1179).

- `RAWColorRoutingTests` (fast): colour edits never reach the decoder settings or invalidate the
  developed-source key, a stored gamut/EDR/white balance survives them, each effective decoder colour
  setting has its own key, standard-image and masked colour are untouched, persistence and legacy
  documents, and the capability facts.
- `RAWColorRoutingRenderTests` (optional lane, needs a local RAW): real-`RenderEngine` interactive ticks
  cost one decoder output, colour edits reuse the developed source while gamut/EDR re-develop, a stored
  decoder setting plus a colour edit renders and caches coherently, interactive/settled agreement, and a
  deterministic export of the same document.

### RAW exposure routing (KRMA-1174)

Global Exposure on a RAW is applied by `CIRAWFilter.exposure` (see
[Engineering guide](../architecture/engineering.md#raw-exposure-routing)). Coverage:

- `RAWExposureRoutingTests` (fast): the routing rule, the per-decoder-family calibration (KRMA-1180),
  combination with an existing explicit decoder exposure, identity/cache-key consequences, Codable
  reopen, reset/undo, copy/paste, comparison.
- `RAWExposureRoutingRenderTests` (serial; RAW methods optional): real `RenderEngine` equivalence of
  the slider and the decoder spelling (applied once), exposure-before-Look, interactive vs settled
  brightness, histogram and encoded export parity, developed-source invalidation/revisit hits, one
  interactive filter across ticks, and the unchanged standard-image RGB path. KRMA-1180 runs each of
  these once per calibration family present locally and adds: calibrated-slider midtones against RGB
  with the Look off and on, a Look-candidate-sized render, a per-file calibration that does not leak
  across files, and a package-reopened edit holding Light exposure plus explicit RAW exposure.
- `RAWExposureCalibrationBenchmark`, `RAWExposureFamilyBenchmark` and `RAWExposureRoutingBenchmark`
  (optional) print the calibration table, the decoder-versus-RGB frame statistics and the cost
  comparison; run them with `swift test --filter RAWExposureCalibrationBenchmark` (about four minutes
  per three files), `swift test --filter RAWExposureFamilyBenchmark` (about four minutes for eight
  files) and `swift test --filter RAWExposureRoutingBenchmark`. Point `KROMORA_RAW_FIXTURE_DIR` at a
  directory of symlinks to isolate a family.

**Measured 2026-11-04 (macOS 27.2, Apple Silicon, debug test build, window-independent
`RenderEngine`, 1024 px box, 24 interactive exposure ticks then one new-value settled `.preview`).**
RGB is the previous path (an RGB exposure node on the developed source); decoder is the new path.

| RAW | path | first | tick p50 / p95 | settled (new value) | footprint |
| --- | --- | ---: | ---: | ---: | ---: |
| DSC00324 | RGB | 373 ms | 3.1 / 3.4 ms | 4 ms | 612 MB |
| DSC00324 | decoder | 177 ms | 5.1 / 5.5 ms | 5 ms | 594 MB |
| DSC01019 | RGB | 275 ms | 4.2 / 5.0 ms | 4 ms | 1063 MB |
| DSC01019 | decoder | 271 ms | 6.8 / 7.1 ms | 7 ms | 1041 MB |
| DSC01153 | RGB | 277 ms | 4.3 / 5.5 ms | 5 ms | 1081 MB |
| DSC01153 | decoder | 264 ms | 6.8 / 7.3 ms | 7 ms | 1049 MB |
| DSC04513 | RGB | 270 ms | 3.1 / 3.6 ms | 3 ms | 1007 MB |
| DSC04513 | decoder | 226 ms | 4.9 / 5.5 ms | 5 ms | 980 MB |

Reading: the interactive session reuses one `CIRAWFilter` (1 construction, 26 decoder outputs for 26
requests, no processing-prefix materializations), so a decoder tick costs roughly 2–3 ms more than an
RGB tick and stays far under the 16.7 ms frame budget; first-frame cost is not worse and memory is
equal within noise. The 102–113 ms cold-RAW figure from the standalone proxy came from a fresh filter
per tick and CPU readback and does not describe the app. Numbers are single runs per file on a debug
build, with no GPU-utilization trace; the footprint is process `phys_footprint`, shared by every
case in a run. No material regression was found, so no mitigation was added.

**Calibration table** (decoder exposure whose whole-frame median luminance matches RGB exposure at
the slider EV, 800 px, extended-linear sRGB luminance): −4→−2.98…−3.48, −3→−2.23…−2.54,
−2→−1.48…−1.64, −1→−0.73…−0.80, +1→+0.71…+1.12, +2→+1.45…+1.66 (unreachable on DSC00324, median 0.31),
+3→+2.16…+2.85 (unreachable on DSC00324), and +4→+2.97…+3.85 (only DSC01019 and DSC04513; unreachable
on DSC00324 and DSC01153). The upper-bound result from the binary search means the whole-frame median
target was not reached, not that +8 decoder stops is a calibrated value. The shipped 0.75 sits at the
lower edge for positive moves on dim files and at the center for negative ones. Per-camera differences
are therefore up to roughly ±0.15 EV at matched medians, and highlight-heavy scenes brighten less than
RGB at positive EV by design. Color and channel detail were not graded in that first pass; KRMA-1180 below does. The Sony-only
statement, and the unverified DNG calibration, are superseded by that section.

#### Calibration beyond Sony: DNG and per-family mapping (KRMA-1180)

**Files.** The four Sony ARWs above plus DSC01104.ARW, a Samsung SM-N960U1 Bayer DNG
(`20181011_181213.dng`, tone-curve decoder) and two Apple ProRAW DNGs (iPhone 14 Pro `IMG_0206.DNG`,
iPhone 17 Pro `IMG_0695.DNG`; TIFF PhotometricInterpretation 34892 LinearRaw). No other maker's RAW
was available, so Canon, Nikon, Fujifilm and the rest are **unmeasured** and use the Sony-derived
ratio. The two earlier DNG controls (IMG_0370, IMG_0797) in the [raw exposure experiment](raw-exposure.md) were equal-pixel at equal EV, which matches the ProRAW result below.

**Calibration (800 px, whole-frame median luminance, decoder exposure → ratio to slider; 2026-11-05).**

| file | −5 | −4 | −2 | −1 | −0.5 | −0.25 | +0.25 | +0.5 | +1 | +2 | +3 | +4 | +5 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Samsung DNG | .77 | .75 | .73 | .73 | .74 | .75 | .77 | .78 | .83 | .99 | unreach. | unreach. | unreach. |
| IMG_0206 ProRAW | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 |
| IMG_0695 ProRAW | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 | 1.00 |
| DSC00324 (Sony, bright) | .76 | .74 | .76 | .80 | .84 | .86 | .93 | .98 | 1.12 | unreach. | unreach. | unreach. | unreach. |
| DSC04513 (Sony, dark) | .94 | .87 | .82 | .79 | .78 | .77 | .76 | .75 | .74 | .72 | .72 | .74 | .83 |

("unreach." means the whole-frame median never matched, i.e. the decoder's shoulder; the search bound
is not a calibrated value.) The Samsung DNG behaves like the Sony family: 0.73–0.78 below neutral and
for small positive moves, rising toward 1 as the shoulder starts. The Sony rows show the same
shoulder effect where the scene is already bright, so near neutral the ratio spans roughly 0.75–0.98
by scene. Both Apple files sit exactly on 1.00 at every setting, ±5 included, with no shoulder.

**Decoder versus RGB frames, Looks off and on** (`RAWExposureFamilyBenchmark`, 1024 px, final
encoded Display P3 frames, ten slider settings from −3 to +3, Look = the DSC03293 Rec709 recipe cube).
Reading, not grading:

- *Apple ProRAW:* the decoder and RGB frames are the same to within 0.1 level of median/mean luma
  and chroma, 0.001 of channel balance, and equal clipping and edge energy, at every setting, with the
  Look off and on (for example IMG_0695
  +1 EV: p50 197.0/197.0, hi-clip 29.61%/29.57%; Look on, +2 EV: 213.0/213.0). The decoder offers no
  highlight shoulder, no recovery and no colour difference there; routing it is cost-neutral
  correctness, and the 1.00 mapping is what makes the slider equal the RGB response a JPEG gets.
- *Samsung DNG and the Sony ARWs (six tone-curve files), Look off:* within ±0.25 EV the decoder and
  RGB frames differ by at most 2.2 levels of median luma, 0.025 of R/G balance, 0.02 of B/G balance and
  8% of mid-luma chroma; within ±0.5 EV, at most 5.8 levels, 0.05, 0.04 and 16%. At +1 EV the
  median still agrees on the darker files (Samsung 145.8 decoder / 148.9 RGB; DSC01153 109.4 / 109.8)
  but not on the bright DSC00324 (189.7 / 206.4). From +2 EV the decoder is deliberately darker on
  bright scenes (Samsung +2: 184.0 / 201.0; DSC00324 +2: 221.9 / 253.6) and clips far less (Samsung
  +2 EV hi-clip 16.9% / 70.3%; DSC00324 +1 EV 0% / 12.2%, +2 EV 0.9% / 67.9%), which is the shoulder doing
  what it was kept for. Highlight edge energy is lower there (Samsung +2: 2.9 / 4.4, where RGB's higher
  figure comes largely from a clipped-plateau edge), so the frames differ in tone, **not** in
  demonstrated recovered sensor detail.
- *Colour, Look off:* on larger negative moves the decoder holds saturation where RGB EV desaturates
  (mid-luma chroma Samsung −1 EV 59.4 / 45.0, −3 EV 58.0 / 25.3; DSC01153 −1 EV 62.2 / 55.2) and the
  channel balance diverges most on the Samsung file (R/G 1.333 / 1.223 at −1 EV, 1.521 / 1.247 at −3 EV);
  on positive moves it is less saturated than RGB near the shoulder (DSC01153 +2 EV 73.6 / 102.9).
  This is a real, directional difference for negative moves on tone-curve RAWs. No hue rotation or
  channel-detail loss showed in these statistics, but only numbers were reviewed here, not a blind
  viewing.
- *Looks on:* the Look sits after exposure for both routes and compresses the differences. Within
  ±0.5 EV median luma differs by at most 3.0 levels, and within ±1 EV by at most 9.5 (DSC01153 −1 EV:
  133.4 / 142.9) with R/G and B/G balance within 0.011. Larger gaps remain at the extremes
  (DSC01019 +2 EV 189.5 / 173.5). `testCalibratedSliderMatchesRGBMidtonesWithLooksOffAndOn` asserts
  mean luma within 20% for −2, −1 and +1 EV with and without a Look.
- Very low-key files (DSC04513) show decoder highlight gradients inflated by a handful of bright
  pixels at −3…0 EV; the statistic is gradient *among* pixels above 200 and is noisy when few exist.

**Decision.** Two calibrations, chosen by the file's decoder family, because one ratio cannot serve
both: 0.75 (Sony ARW, Samsung Bayer DNG) and 1.0 (Apple ProRAW), where 0.75 would have made the
slider 25% too weak. `RAWExposureRouting.stopsPerSliderStop(decoder:)` selects by
`RAWCapabilities.isLocalToneMapSupported`, which is false on all five ARWs and the Samsung DNG and true
on both ProRAW files; any file whose family is unknown uses 0.75 (the safer, shoulder-preserving
default). This is an observed correlation over two camera makers, not a documented decoder contract:
if a future file reports local tone map yet behaves like a tone-curve decoder, the calibration
benchmark will show it and the selector is the one place to refine. No finer per-camera or
per-scene curve is added: the scene-dependent spread (about 0.75–0.98 near neutral on tone-curve
files) is the decoder's shoulder, and chasing it would remove the very roll-off that stops bright
highlights clipping.

**Intended slider relationship.** One Exposure control for every source. On a JPEG/HEIC, and on a
linear (ProRAW) RAW, a slider stop is a stop of RGB exposure and the two respond identically. On a
tone-curve RAW (most camera RAWs), a slider stop is calibrated to the same *midtone* brightness as the
RGB stop below the shoulder (±1 EV and small moves), and positive moves on bright scenes brighten less
and clip less than the JPEG would. It is a matched-midtone promise, not equal pixels, recovered
highlights, or identical colour on negative moves.

**Cost on the added families** (`RAWExposureRoutingBenchmark`, same method as above, three DNGs,
single debug run; RGB is the old path):

| RAW | path | first | tick p50 / p95 | settled (new value) | footprint |
| --- | --- | ---: | ---: | ---: | ---: |
| Samsung DNG | RGB | 260 ms | 2.6 / 3.0 ms | 3 ms | 344 MB |
| Samsung DNG | decoder | 110 ms | 4.2 / 4.5 ms | 4 ms | 346 MB |
| IMG_0206 ProRAW | RGB | 184 ms | 2.7 / 2.9 ms | 3 ms | 289 MB |
| IMG_0206 ProRAW | decoder | 208 ms | 4.7 / 4.8 ms | 5 ms | 264 MB |
| IMG_0695 ProRAW | RGB | 199 ms | 2.6 / 2.8 ms | 3 ms | 311 MB |
| IMG_0695 ProRAW | decoder | 238 ms | 4.3 / 4.5 ms | 4 ms | 283 MB |

Same shape as the Sony files: one `CIRAWFilter` (1 construction, 26 decoder outputs, 0 prefix
materializations), a tick about 1.6–2 ms dearer than an RGB tick and far under 16.7 ms, equal or lower
footprint. Choosing the calibration needs the file's decoder state before the first exposure frame.
The live interactive session supplies it at no cost (opening a photo already creates it). With no
session — an export, a Look candidate, another photo — routing reads it once per file from a
throwaway filter and caches it (`routingStateCache`); that read costs 28 ms (Samsung DNG), 44–52 ms
(ProRAW), 65–92 ms (Sony ARW) on a debug build (`testPrintDecoderFamilyReadCost`), once per file per
engine, against export renders that take seconds. The "first" column above includes it and shows no
material regression on the DNGs (a −150 ms to +40 ms spread is run-order warm-up noise). The display-bound
capture was not run. `pixelEpoch` is 42 because ProRAW frames and caches rendered at 0.75 are stale.

**Counterpoint verification (2026-11-05).** A repeat of `RAWExposureCalibrationBenchmark` on
`20181011_181213.dng`, `IMG_0206.DNG`, `IMG_0695.DNG` and bright-scene `DSC00324.ARW` agreed with the
table above: the Samsung ratios are 0.73–0.83 through +1 EV and 0.99 at +2 EV before the shoulder;
both ProRAW files remain 1.00 from −5 to +5; the bright Sony rises from 0.80 at −1 to 1.12 at +1
and cannot match RGB's median from +2. I also viewed matched 384 px decoder/RGB pairs at −2, −1, +1
and +2 EV with the Look off and on. ProRAW frames visually coincide. The Samsung's negative-stop
decoder frames are visibly more saturated, and the bright Sony decoder retains highlight gradation
that RGB exposure clips. I saw no unexpected hue shift or loss of visible subject detail. These tone
differences do not establish recovered sensor detail.

A repeat of `RAWExposureRoutingBenchmark` on the three DNGs produced the following single-run
debug-build values. Counters are filter constructions / RAW output requests / processing-prefix
materializations; interactive decoder routing uses one filter and one RAW output per exposure tick,
while RGB exposure reuses one RAW output and materializes the prefix for each tick.

| RAW | path | first | tick p50 / p95 | settled | footprint | filters / RAW outputs / prefixes |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Samsung DNG | RGB | 132 ms | 2.6 / 2.8 ms | 3 ms | 377 MB | 1 / 1 / 26 |
| Samsung DNG | decoder | 109 ms | 4.1 / 5.0 ms | 4 ms | 378 MB | 1 / 26 / 0 |
| IMG_0206 ProRAW | RGB | 186 ms | 2.6 / 2.7 ms | 3 ms | 313 MB | 1 / 1 / 26 |
| IMG_0206 ProRAW | decoder | 206 ms | 4.5 / 4.6 ms | 5 ms | 285 MB | 1 / 26 / 0 |
| IMG_0695 ProRAW | RGB | 193 ms | 2.5 / 2.7 ms | 3 ms | 331 MB | 1 / 1 / 26 |
| IMG_0695 ProRAW | decoder | 239 ms | 4.1 / 4.2 ms | 4 ms | 305 MB | 1 / 26 / 0 |

This repeat shows the same small per-tick decoder cost and similar footprint; first-frame timings
vary with run order and warm-up, so the two single runs are not averaged. Family-state reads were
28.3 ms (Samsung), 46.0 ms (`IMG_0206`) and 41.5 ms (`IMG_0695`) at p50 over five reads. The
`developedSource` hit/miss counters were 0/0 in these interactive measurements; render tests separately
assert settled cache reuse and reuse after exposure ticks.

### RAW noise-reduction routing (KRMA-1175)

Global Luminance NR on a RAW is applied by `CIRAWFilter.luminanceNoiseReductionAmount` (see
[Engineering guide](../architecture/engineering.md#raw-noise-reduction-routing)). Coverage:

- `RAWDetailRoutingTests` (fast): mapping bounds and monotonicity, per-control routing (Luminance only),
  explicit-amount base, unsupported/standard/no-decoder-state stay RGB, sharpening and local layers
  untouched, idempotence, cache-key consequences (a Luminance/Detail tick re-develops, a Sharpening
  tick does not), reopen, reset, undo and per-destination defaults for paste.
- `RAWDetailRoutingRenderTests` (serial; RAW methods optional): real `RenderEngine` equivalence of the
  slider and the spelled routed form (applied once), decoder amount changes the frame, interactive vs
  settled, encoded-export parity, developed-source invalidation/revisit/Sharpening-no-redevelop, one
  interactive filter across ticks, and a settled render of another photo not evicting the session.
- `RAWDetailRoutingBenchmark` (optional) prints the matched comparison, sharpness headroom and engine
  cost: `swift test --filter RAWDetailRoutingBenchmark` (about 35 s). Set
  `KROMORA_RAW_DETAIL_CROP_DIR` to also write 1:1 crops.

**Decoder defaults on the four local Sony ARWs** (per image; all report both NR controls and sharpness
supported): luminance NR 0.7125 (DSC00324, ISO 2000), 0.0015, 0.0029, 0.6764; colour NR 0.5 on all;
sharpness 0.8904, 1.0, 1.0, 0.8316, i.e. 0.11, 0, 0, 0.17 of headroom. That is why Sharpening stays
RGB. The routing reads support and defaults per file and falls back to RGB where unsupported. Three
local DNGs were added in KRMA-1183; see "Additional camera families" below (they change the
conclusion for DNG Luminance NR).

**Matched comparison (2026-11-05, macOS 27.2, 1:1 centre 1500×1000 window of the full-resolution
development, decoder at its defaults for everything else).** The RGB slider is bisected until its
flat-field noise equals the decoder's. *Noise* is the standard deviation of the 5×5 high-pass residual
in the flattest 48 px tile of the neutral frame; *edge* is mean gradient over the strongest 1% of
neutral pixels relative to neutral; *overshoot* is the mean excursion beyond the neutral 5×5 range
around those pixels (a halo proxy). Neutral luma noise: 0.00563, 0.00176, 0.00316, 0.00427.

| RAW | Luminance slider | decoder noise / edge / overshoot | matched RGB slider | RGB noise / edge / overshoot | RGB at 100 (reach) |
| --- | ---: | --- | ---: | --- | --- |
| DSC00324 (ISO 2000) | 50 | 0.00324 / 0.992 / 0.00000 | 54 | 0.00322 / 0.725 / 0.00006 | 0.00156 / 0.386 |
| DSC00324 | 100 | 0.00025 / 0.983 / 0.00000 | not reachable | | |
| DSC01019 | 50 | 0.00124 / 0.985 / 0.00000 | 36 | 0.00124 / 0.830 / 0.00001 | 0.00044 / 0.528 |
| DSC01019 | 100 | 0.00043 / 0.967 / 0.00000 | ≈100 | 0.00044 / 0.528 / 0.00000 | |
| DSC01153 | 50 | 0.00285 / 0.980 / 0.00000 | 14 | 0.00283 / 1.016 / 0.00015 | 0.00102 / 0.727 |
| DSC01153 | 100 | 0.00252 / 0.959 / 0.00001 | 26 | 0.00250 / 1.003 / 0.00035 | |
| DSC04513 | 50 | 0.00258 / 0.994 / 0.00000 | 49 | 0.00257 / 1.046 / 0.00437 | 0.00121 / 0.742 |
| DSC04513 | 100 | 0.00040 / 0.989 / 0.00000 | not reachable | | |

Reading: at matched noise the decoder keeps 96–99% of edge contrast with no overshoot on all four
files, while the RGB filter loses 17–27% of it where the two meet on DSC00324 and DSC01019 (DSC01153
and DSC04513 sit at ≈1.0 because the RGB path's built-in sharpening re-adds contrast along with
overshoot up to 0.0044, which shows as halos). Past slider ≈50 the decoder also goes further
than RGB at 100 on three files (0.00025, 0.00043, 0.00040 against 0.00156, 0.00044, 0.00121). The
exception is DSC01153 (a low-ISO file where the decoder has little noise to remove): decoder 100
reduces flat noise by 20% where RGB 100 reaches 68% at 27% edge loss, so strong Luminance settings on
such files are gentler than before. The comparison crops were removed with the experiment tree. The RGB column showed smeared feathers and isolated dark specks on DSC00324 that the decoder column did not. See [raw exposure evidence](raw-exposure.md).
These are single-patch, four-file measurements, not a perceptual study.

**Colour NR is not routed.** Decoder colour NR 0.5 → 0.5/1.0 (slider 50/100) changes flat-patch
chroma noise from 0.00064 to 0.00065/0.00064, 0.00061 to 0.00061/0.00061, 0.00346 to 0.00340/0.00338
and 0.00022 to 0.00022/0.00022. The RGB control reaches 0.00023, 0.00015, 0.00138 and 0.00020 at 100
(at the edge losses above). The decoder's range above its default does not serve the control's intent,
so Colour NR stays RGB. Both the old and current Colour NR run `CINoiseReduction` on all three
channels, so it also smooths luminance; that pre-existing behaviour is unchanged.

**Cost (debug build, window-independent `RenderEngine`, 1024 px box, 24 interactive ticks then one
new-value settled `.preview`).** The Colour NR (RGB) rows are the previous cost of a Luminance tick,
since both ran the same filter.

| RAW | control | first | tick p50 / p95 | settled |
| --- | --- | ---: | ---: | ---: |
| DSC00324 | Luminance NR (decoder) | 540 ms | 20.5 / 22.5 ms | 22 ms |
| DSC00324 | Colour NR (RGB) | 204 ms | 4.9 / 6.2 ms | 17 ms |
| DSC00324 | Sharpening (RGB) | 209 ms | 4.4 / 6.1 ms | 4 ms |
| DSC00324 | Exposure (decoder, KRMA-1174) | 193 ms | 7.0 / 8.9 ms | 6 ms |
| DSC01019 | Luminance NR (decoder) | 406 ms | 20.0 / 21.4 ms | 21 ms |
| DSC01019 | Colour NR (RGB) | 326 ms | 6.0 / 7.8 ms | 8 ms |
| DSC01153 | Luminance NR (decoder) | 403 ms | 19.3 / 21.0 ms | 22 ms |
| DSC01153 | Colour NR (RGB) | 321 ms | 6.0 / 7.3 ms | 8 ms |
| DSC04513 | Luminance NR (decoder) | 454 ms | 24.3 / 25.9 ms | 25 ms |
| DSC04513 | Colour NR (RGB) | 280 ms | 5.8 / 6.6 ms | 6 ms |

Reading: each interactive run used one `CIRAWFilter` and one property write per tick (26 outputs for
26 requests). A decoder NR tick costs about 20–24 ms, three to four times the RGB tick and about 3× decoder
exposure, because the decoder's denoise is real per-tick work. That is inside a 33 ms frame but over
the 16.7 ms budget, so a fast Luminance drag on a 120 Hz display will skip frames; the RGB Sharpening and
Colour ticks are unaffected. The first frame of a Luminance edit is 1.2–1.6× slower than the RGB control on three
files, and 2.6× on the first file measured (540 vs 204 ms, which includes process warm-up). Memory was not re-measured; the filter is
the existing session. Single runs, no GPU trace. No mitigation (such as holding the decoder amount
during a drag and applying it on release) was added; it would make the interactive frame disagree with
the settled one. If drag latency proves objectionable, that is the follow-up.

**Preview/export.** Decoder NR acts at sensor scale: at a 384 px preview the effect is nearly invisible
(delta 1/255) and at 1600 px it is partial, while 1:1 shows the full reduction. That is true of any NR
(and of the RGB path, which acts in output pixels) and the interactive and settled frames agree on mean
brightness; the full-resolution export applies the same decoder amount at scale 1. Existing RAW edits
with Luminance NR therefore render differently (`pixelEpoch` 41); no legacy path is kept.

#### Additional camera families (KRMA-1183, 2026-11-05)

Three local DNGs, all from one photographer's phones (no other maker's RAWs were available, so
CR3/NEF/RAF/ORF/RW2 remain unmeasured): `20181011_181213` (Samsung SM-N960U1, ISO 100), `IMG_0206`
(Apple iPhone 14 Pro, ISO 32) and `IMG_0695` (Apple iPhone 17 Pro, ISO 40). None is a high-ISO
sample; none is a pure-noise-limited frame, so the noise numbers below describe fine-grain
processing noise in flat tiles, not high-ISO sensor noise. Same harness, window, metrics and caveats
as the Sony run (single 1500×1000 window, one flat tile, no perceptual study). The local files stay
under `realworldtest/` and are not committed.

**Decoder support and defaults** (`testPrintSharpnessHeadroom`; per image):

| RAW | Luminance NR supported / default | Colour NR supported / default | Sharpening supported / default (headroom) | Routed | Stays RGB |
| --- | --- | --- | --- | --- | --- |
| 20181011_181213 | yes / 0.0000 | yes / 0.50 | yes / 0.5000 (0.50) | Luminance | Colour NR, Sharpening |
| IMG_0206 | yes / 0.0000 | yes / 0.50 | yes / 1.0000 (0.00) | Luminance | Colour NR, Sharpening |
| IMG_0695 | yes / 0.0000 | yes / 0.50 | yes / 1.0000 (0.00) | Luminance | Colour NR, Sharpening |

All three DNGs report every control supported, so the **unsupported-decoder fallback could not be
exercised on a real file**; it is covered by `RAWDetailRoutingTests` with synthetic capabilities
(`testAnUnsupportedControlStaysRGBAndWritesNothing`, `testWithoutDecoderStateNoiseReductionStaysRGB`).
Sharpening headroom is none on the two iPhone files, so keeping Sharpening in RGB is confirmed there;
the Samsung file has 0.50, which would still be a half-range control with no radius or edge mask, so
the earlier decision stands but is not strengthened. Colour NR: decoder 0.5 → 0.5/1.0 (slider 50/100)
moves flat-patch chroma noise 0.00343 → 0.00342/0.00340, 0.00181 → 0.00165/0.00158 (-9%/-13%) and
0.00035 → 0.00032/0.00034, against RGB at 100 reaching 0.00080, 0.00109 and 0.00018, so the decoder's
upward range is small again and Colour NR stays RGB.

**The DNG Luminance NR response is not monotonic** (`testPrintDecoderLuminanceResponseSweep`, which
writes the decoder amount directly and also through the slider mapping; flat-tile luma noise / edge
retention, overshoot is 0.00000 throughout):

| decoder amount | 20181011_181213 | IMG_0206 | IMG_0695 |
| ---: | --- | --- | --- |
| neutral (unset = explicit 0) | 0.00510 / 1.000 | 0.01418 / 1.000 | 0.00169 / 1.000 |
| 0.30 | 0.00239 / 1.000 | 0.01382 / 1.000 | 0.00145 / 1.000 |
| 0.49 | 0.00099 / 1.000 | 0.01370 / 1.000 | 0.00135 / 1.000 |
| **0.50** | **0.00731 / 1.000** | **0.01519 / 1.000** | **0.00211 / 1.000** |
| 0.51 | 0.00163 / 0.848 | 0.00965 / 0.674 | 0.00129 / 0.796 |
| 0.60 | 0.00196 / 0.866 | 0.01052 / 0.733 | 0.00138 / 0.841 |
| 0.75 | 0.00216 / 0.891 | 0.01194 / 0.829 | 0.00155 / 0.912 |
| 1.00 | 0.00153 / 0.939 | 0.01423 / 0.979 | 0.00184 / 1.021 |

Reading: on all three DNGs, amounts below 0.5 reduce flat noise smoothly with no edge loss; **amount
0.5 exactly is noisier than neutral** (+43%, +7%, +25%); above 0.5 the decoder switches to a regime
that loses 15–33% of edge contrast at 0.51, and then gives *less* noise reduction and *more* edge
retention as the amount rises to 1.0. The Sony files have no such step (e.g. DSC01019: 0.00124 at 0.50,
0.00043 at 1.0, edge 0.985 → 0.967). Because the DNG default is 0, the slider mapping
`amount = slider/100` passes straight through this: slider 50 asks for 0.5 (noisier than doing
nothing), slider 60 reduces more than slider 100 on all three files, and above 50 every DNG loses
edge contrast it would keep below it. The matched comparison against the RGB path (RGB slider bisected
to the decoder's noise) shows the same shape: on 20181011, decoder 100 matches RGB 87 at edge
0.939 vs 0.620; on IMG_0206, decoder 100 (0.01423) equals RGB 12 (edge 0.979 vs 1.034) and the
decoder at 50 cannot be matched at all (RGB at 1 is already 0.01422); on IMG_0695, decoder 100 is
no better than RGB 1. Edge retention is therefore not the problem at the extremes, but the decoder
removes little noise from IMG_0206 and IMG_0695 anywhere in its range (best 3% and 20% below neutral
below 0.5; on IMG_0206 32% at 0.51, with a 33% edge loss), where RGB at 100 reaches 0.00711 (-50%) and 0.00082
(-51%) at a 37–52% edge loss.

**Mapping decision.** No mapping change is made here. Every DNG tested shows the step, so a
DNG-specific rule (leave Luminance NR in RGB for DNG, or cap the decoder amount below 0.5) looks
warranted, but the choice is not clear from three files: capping at 0.49 is excellent on
20181011 (-81%, no edge loss) and nearly a no-op on the two iPhone files, and the discriminator does
not exist in `RAWCapabilities` (the decoder's support flag is true, so it cannot be expressed as
"unsupported" without misreporting the decoder panel). Treat Luminance NR on DNG as a known
limitation until that is decided; follow-up KRMA-1184, resolved in the next section.

**Cost on the DNGs** (same harness as above, debug build, 1024 px box; DNGs are 12 MP so absolute
numbers are not comparable to the 24–61 MP Sony files):

| RAW | control | first | tick p50 / p95 | settled |
| --- | --- | ---: | ---: | ---: |
| 20181011_181213 | Luminance NR (decoder) | 282 ms | 9.3 / 10.1 ms | 10 ms |
| 20181011_181213 | Colour NR (RGB) / Sharpening (RGB) / Exposure (decoder) | 87 / 87 / 112 ms | 2.9 / 2.7 / 4.1 ms | 5 / 3 / 4 ms |
| IMG_0206 | Luminance NR (decoder) | 234 ms | 12.2 / 12.7 ms | 12 ms |
| IMG_0206 | Colour NR (RGB) / Sharpening (RGB) / Exposure (decoder) | 163 / 162 / 205 ms | 3.0 / 2.7 / 4.6 ms | 4 / 3 / 5 ms |
| IMG_0695 | Luminance NR (decoder) | 244 ms | 10.9 / 12.0 ms | 11 ms |
| IMG_0695 | Colour NR (RGB) / Sharpening (RGB) / Exposure (decoder) | 198 / 196 / 237 ms | 3.1 / 2.7 / 4.2 ms | 4 / 3 / 4 ms |

Decoder Luminance ticks stay under the 16.7 ms frame budget on all three DNGs (9–12 ms, about 3–4× an
RGB tick, as on the Sony files). Each run used one `CIRAWFilter` and one property write per output
(26 for 26); RGB controls write none. Since all three DNGs report every control supported, no write
to an unsupported property is possible on them, and none was observed.

**Verification on the DNGs.** With the DNGs as the local fixtures, `RAWDetailRoutingRenderTests` (which
use the first two filename-sorted files, 20181011_181213 and IMG_0206) and `RAWDetailRoutingTests` pass
unchanged: slider equals the spelled routed form, the decoder amount changes the frame, interactive and
settled frames agree, encoded export matches the routed document, a noise tick re-develops while a
revisit hits and Sharpening never re-develops, one interactive filter serves the ticks, and a settled
render of another photo does not evict the session. Explicit `rawDevelop` amounts reach the decoder
(the sweep writes them directly). That the tests pass does not address the response shape above: they
assert routing is applied once and consistently, not that the decoder's response to the amount is
monotonic.

#### DNG Luminance NR routing decision (KRMA-1184, 2026-12-19)

**Decision.** DNG sources keep global Luminance NR in RGB. `RAWDetailRouting.needsDecoderState(_:isDNG:)`
and `EditDocument.routedForRendering(source:isDNG:decoder:)` leave a DNG's Luminance Amount, Detail and
Contrast on the RGB stage, so a DNG renders as a standard image does for this control. The decoder keeps
its Luminance flag, so `RAWCapabilities.isLuminanceNoiseReductionSupported` still reports true for a DNG
and the decoder panel is unaffected. Other RAW containers (Sony ARW and any unmeasured family) still route
to the decoder. `pixelEpoch` is 44. Existing DNG edits with Luminance NR render differently; no legacy path
is kept. The discriminator is `ImageSource.isDNG`: the `.dng` extension for a file, and the `{DNG}`
metadata for bytes with no filename, because the UTI alone can report a nameless payload as plain TIFF.

**Why not cap the decoder below the step.** Capping at 0.49 was the alternative. The decoder is monotonic
below 0.5 on all three files (0.30, 0.40, 0.45 and 0.49 measured), and at 0.49 it keeps edges, but it
removes little noise on phones. Capped, slider 100 would give:

| DNG | flat noise at 0.49 vs neutral | edge retention | RGB at slider 100: flat noise vs neutral | RGB edge |
| --- | --- | --- | --- | --- |
| 20181011_181213 (Samsung, tone-curve) | 0.00099 vs 0.00510 (−81%) | 1.000 | 0.00116 (−77%) | 0.552 |
| IMG_0206 (iPhone 14 Pro ProRAW) | 0.01370 vs 0.01418 (−3%) | 1.000 | 0.00711 (−50%) | 0.479 |
| IMG_0695 (iPhone 17 Pro ProRAW) | 0.00135 vs 0.00169 (−20%) | 1.000 | 0.00082 (−51%) | 0.631 |

On the two iPhone files a cap makes the control nearly inert, and two of the three local DNGs are iPhone
ProRAWs. The cap also rests on the decoder's behaviour below 0.5 at four points on three files,
and the step at exactly 0.5 shows that the decoder's response has a discontinuity there. Keeping DNG
in RGB avoids both problems.

**The cost, stated plainly.** On the Samsung, the RGB path softens edges at high amounts where the
decoder kept them: at matched flat noise (decoder 100, 0.00153) the decoder keeps edge 0.939 against
RGB's 0.620 (KRMA-1183 matched comparison). A Samsung DNG therefore loses that edge retention at the top
of the slider. The iPhone files gain a control that works. A per-family split (cap for tone-curve DNGs, RGB
for local-tone-map DNGs) would fit the three files, but it rests on one Samsung file and was not taken.

**Sweep (`RAWDetailRoutingBenchmark/testPrintDecoderLuminanceResponseSweep`, window-independent, 1500×1000
window of the full development, macOS 27.2, the three DNGs only).** Decoder rows write the amount directly.
`slider` rows are what the product now renders for a DNG: no decoder amount is written. `rgb-slider` rows
run the RGB Luminance stage on the neutral development. Flat-tile luma noise / edge retention, overshoot
at or below 0.00008 throughout.

| control | 20181011_181213 | IMG_0206 | IMG_0695 |
| --- | --- | --- | --- |
| neutral | 0.00510 / 1.000 | 0.01418 / 1.000 | 0.00169 / 1.000 |
| decoder 0.30 | 0.00239 / 1.000 | 0.01382 / 1.000 | 0.00145 / 1.000 |
| decoder 0.40 | 0.00156 / 1.000 | 0.01375 / 1.000 | 0.00139 / 1.000 |
| decoder 0.45 | 0.00120 / 1.000 | 0.01372 / 1.000 | 0.00137 / 1.000 |
| decoder 0.49 | 0.00099 / 1.000 | 0.01370 / 1.000 | 0.00135 / 1.000 |
| **decoder 0.50** | **0.00731 / 1.000** | **0.01519 / 1.000** | **0.00211 / 1.000** |
| decoder 0.51 | 0.00163 / 0.848 | 0.00965 / 0.674 | 0.00129 / 0.796 |
| decoder 1.00 | 0.00153 / 0.939 | 0.01423 / 0.979 | 0.00184 / 1.021 |
| rgb slider 10 | 0.00490 / 1.022 | 0.01439 / 1.026 | 0.00164 / 1.019 |
| rgb slider 20 | 0.00422 / 1.040 | 0.01315 / 1.051 | 0.00150 / 1.034 |
| rgb slider 30 | 0.00379 / 1.030 | 0.01183 / 1.058 | 0.00140 / 1.030 |
| rgb slider 40 | 0.00336 / 0.970 | 0.01099 / 0.992 | 0.00131 / 0.983 |
| rgb slider 50 | 0.00294 / 0.890 | 0.01024 / 0.867 | 0.00122 / 0.914 |
| rgb slider 60 | 0.00253 / 0.809 | 0.00952 / 0.745 | 0.00113 / 0.843 |
| rgb slider 75 | 0.00194 / 0.696 | 0.00851 / 0.614 | 0.00100 / 0.747 |
| rgb slider 100 | 0.00116 / 0.552 | 0.00711 / 0.479 | 0.00082 / 0.631 |

Reading: below 0.5 the decoder is monotonic and keeps edges on all three files. At exactly 0.5 it is
noisier than neutral (+43%, +7%, +25%), and the 0.51 to 1.00 regime loses edge contrast. The RGB path's
flat noise falls monotonically from slider 10 to 100 on all three. Its edge retention rises slightly below
slider 30 (the RGB stage's built-in sharpening re-adds contrast; the same effect appears on the Sony
files) and falls above it. Slider 50, which the decoder mapping used to send straight to 0.5, now gives
−42%, −28% and −28% flat noise on the three files with edge 0.89, 0.87 and 0.91.

**Cost.** The RGB Luminance tick is the RGB Colour NR tick in the KRMA-1183 cost table (about 3 ms
p50 on these DNGs), against 9–12 ms for the decoder tick. Those DNG ticks now stay well inside the
16.7 ms budget at any slider position.

**Scope, and what is still open.**
- *DNG-wide or device-specific.* The step is present on all three local DNGs: a Samsung SM-N960U1 Bayer
  DNG and two Apple ProRAW DNGs, which are both phones and ISO 32–100. No non-phone DNG and no high-ISO DNG
  is available locally, so whether the step is DNG-wide or specific to some devices or ISO ranges is not
  known when this section was written (measured in the follow-up below). The rule does not depend on the answer: DNG stays on the RGB path, and a DNG without the step would
  lose only the decoder's edge retention at high amounts.
- *macOS releases.* All measurements are on macOS 27.2. A DNG no longer depends on the decoder's Luminance
  behaviour, so changes in that behaviour cannot reach DNG renders. Sony ARWs still depend on it, and
  their behaviour has not been re-measured across releases.
- *Unmeasured containers.* CR3, NEF, RAF, ORF and RW2 remain unmeasured and still route to the decoder.

#### Follow-up: five more DNGs, including a high-ISO file (KRMA-1184, 2026-12-19)

The human blocker asked for a non-phone DNG and a high-ISO DNG. A search of the machine found files from
both groups; the sweep above was run on them unchanged (`KROMORA_RAW_FIXTURE_DIR=<folder of symlinks>`,
`RAWDetailRoutingBenchmark/testPrintDecoderLuminanceResponseSweep`, macOS 27.2, ISO from the file
metadata). Flat-tile luma noise / edge retention; overshoot is at or below 0.00062 on every row (the largest values are on the RGB rows).

**Provenance caveat.** The three Sony files are Lightroom outputs (two "Enhanced NR" DNGs and one HDR
merge), not camera-native raw. They are the only non-phone DNGs on the machine, so they answer "does a
non-phone DNG show the step", but not "does a camera-native non-phone DNG". A native one (Leica, Ricoh, or a
Sony ARW converted with the DNG converter) is still unmeasured.

| control | iPhone 17 Pro, ISO 500 | Samsung SM-N960U1, ISO 400 | Sony A7 II, ISO 100, HDR merge | Sony A7 II, ISO 2000, Enhanced NR | Sony A7R III, ISO 12800, Enhanced NR |
| --- | --- | --- | --- | --- | --- |
| decoder default | 0.0 | 0.1 | 0.0 | 0.7122 | 0.7296 |
| neutral | 0.00037 / 1.000 | 0.00504 / 1.000 | 0.00306 / 0.999 | 0.00469 / 1.000 | 0.00358 / 1.001 |
| decoder 0.30 | 0.00022 / 1.000 | 0.00295 / 0.995 | 0.00306 / 0.999 | 0.00765 / 1.011 | 0.00683 / 1.005 |
| decoder 0.49 | 0.00015 / 1.000 | 0.00141 / 0.991 | 0.00306 / 0.999 | 0.00629 / 1.006 | 0.00527 / 1.001 |
| **decoder 0.50** | **0.00062 / 1.000** | **0.00747 / 1.007** | 0.00306 / 0.999 | 0.00621 / 1.006 | 0.00519 / 1.001 |
| decoder 0.51 | 0.00031 / 0.800 | 0.00188 / 0.872 | 0.00306 / 0.999 | 0.00614 / 1.006 | 0.00511 / 1.001 |
| decoder 0.75 | 0.00026 / 0.925 | 0.00180 / 0.909 | 0.00306 / 0.999 | 0.00442 / 0.999 | 0.00345 / 1.001 |
| decoder 1.00 | 0.00022 / 1.049 | 0.00110 / 0.955 | 0.00306 / 0.999 | 0.00013 / 0.992 | 0.00002 / 0.966 |
| rgb slider 50 | 0.00025 / 0.910 | 0.00299 / 0.901 | 0.00246 / 0.853 | 0.00272 / 0.972 | 0.00213 / 0.950 |
| rgb slider 100 | 0.00016 / 0.659 | 0.00137 / 0.617 | 0.00195 / 0.710 | 0.00109 / 0.419 | 0.00092 / 0.873 |

What this shows:
- **The step is not low-ISO only.** The ISO 500 iPhone and the ISO 400 Samsung both repeat it: 0.50 is
  noisier than neutral (+68% and +48%), and 0.51 drops edge retention to 0.800 and 0.872. The decoder is
  monotonic and edge-preserving at 0.49 on both.
- **It is not DNG-wide.** None of the three Sony-derived DNGs has the step. Their decoder response is smooth
  through 0.50 (or, for the HDR merge, absent: every decoder amount renders identically to neutral).
  Every DNG that shows the step has a decoder default of 0.0–0.1; the two that behave smoothly have a
  default near 0.72. On this evidence the step is specific to the phone-DNG decoder profile, not to the
  container.
- **The RGB rule is the right call for the phone files and a poor one for the Sony-derived ones.** At slider 100
  the RGB path keeps edge 0.419 on the A7 II Enhanced-NR file, where decoder 1.00 removes about 97% of flat
  noise at edge 0.992. The same holds for the A7R III file (decoder 1.00: 0.00002 / 0.966, RGB 100:
  0.00092 / 0.873). Those files are pre-denoised linear DNGs and the decoder below its default is noisier
  than neutral (0.30 gives +63% on the A7 II), so mapping the slider straight through would also be wrong
  for them. A discriminator on the decoder default, or on the device, could separate the two groups. This is
  not done here: it rests on three Lightroom-derived files and no camera-native non-phone DNG.

Still open and not answerable on one machine: whether the decoder's behaviour changes between macOS
releases. All of the above is macOS 27.2. DNG renders no longer depend on it (the rule above), so this
matters only if the routing is later split by device.

## Engine actor contention (KRMA-1198)

Canonical preview frame production (2048 px readback, perceptual digest, JPEG encode) runs on the
concurrent pool with only the engine's `Sendable` `CIContext` and the completed `CIImage`, so a drag
that starts right after a settle no longer queues behind that encode. Remaining work on the
`RenderEngine` actor that serves the visible preview: RAW graph construction and encoding an RGBAh
intermediate into a private GPU texture on a cache miss for the *visible* photo (the preview needs
that developed source). GPU completion is awaited asynchronously, so this path no longer holds the
actor through a CPU bitmap readback. Look-browser candidates, histogram/Auto analysis, and mask
overlays also remain on the preview actor.

KRMA-1218 moved the rest off that actor by separate engine ownership, so each has its own `CIContext`,
queue, and caches. Full-resolution export already ran on `ExportCoordinator.exportEngine`. Edited
thumbnails and idle-warm (including their RAW development and `createCGImage` readback) now run on
`AppViewModel.backgroundEngine`. Costs: a second RAW developed-source cache and GPU context for
background photos, and a background photo that becomes the visible one is developed again on the
preview engine. `BackgroundRenderIsolationTests` holds export rasterization with a gated
`ExportRasterizer`, proves a preview request on an independent engine completes with identical
pixels, requests cancellation while the export is held, and verifies that the view model's production
background engine differs from its injected preview engine. `PreviewCoordinatorTests` covers stale
revision publication; `IdleFrameWarmerCoordinatorTests` covers cancellation fencing for late thumbnail
results. `EditedThumbnailCoordinatorTests` and `IdleFrameWarmerCoordinatorTests` each hold the production
coordinator's renderer mid-request (`testVisiblePreviewProgresses…`), prove a visible-preview render
on an independent engine completes with identical pixels meanwhile, and prove that releasing the
held render after shutdown/cancel publishes nothing. KRMA-1219 routes speculative
adjacent-photo prefetch (`PreviewAdmissionCoordinator.scheduleAdjacentPreviewPrefetch`) to the same
`backgroundEngine` through an injected `prefetchEngine`, so a neighbor's RAW cache-miss development and
RGBAh materialization no longer occupy the visible preview actor. Cost: prefetch now warms the
background engine's caches, not the preview engine's, so a neighbor the user navigates to is developed
again on the preview engine (the prefetch no longer shortens that first render; it only warms the
background engine, which also serves thumbnails and idle warming). `PreviewAdmissionCoordinatorTests`
(`testAdjacentPrefetch…`, `testVisiblePreviewCompletesWithPixelParity…`, `testCancellingHeldAdjacent…`,
`testStaleSourceRevisionRejects…`) drive the production scheduler with a gated fake prefetch engine:
requests reach only the prefetch engine, a visible-preview render on an independent engine completes with
identical pixels while prefetch is held, cancellation and a stale source revision stop further requests.
RAW cache-miss development is not exercised there (the fake engine returns no image); its isolation is
structural. The `createCGImage` readback itself is not
gated (it is not injectable); its isolation is structural. The `concurrent-export-editing` capture is deferred to a
supervised performance session; no new numbers are claimed here.

## Test suite execution duration

`PresentationBudgetTests` took 6.3 seconds to execute on an Apple M4 Pro running macOS 27.2 when the
suite had ten tests (targeted serialized run, excluding build time). The suite has since grown to 17
tests and has not been re-timed.

## Share Copy peak memory (KRMA-1048, 2026-10-19)

Measured on an Apple Silicon host in a debug build, using a private local RAW/DNG fixture set at the
4096-pixel JPEG share size. Fixture names and source metadata are omitted. `phys_footprint` peak:

| Photos | Peak footprint | Result |
| ---: | ---: | --- |
| 1 | 3,720.75 MiB | copied |
| 8 | 3,889.35 MiB | copied |
| 24 | 4,373.02 MiB | copied |
| 32 | 4,635.14 MiB | copied |
| 48 | 4,437.30 MiB | rejected, clipboard untouched |

The peak is set by one RAW render's Core Image intermediates and does not grow with the selection;
retained encoded JPEGs add at most the 256 MiB cap, and the pasteboard server's copy is the same size
again outside the app. The cap therefore bounds the part that scales with selection size. The
production cap is also exercised deterministically by `ShareCopyMemoryTests`.

## Folder import memory (KRMA-1139/1140, 2026-10-27)

The importer runs through copy, hash, metadata, and commit with no window or grid, one process per
batch size. The measurements used an Apple M1 Pro with 16 GB, macOS 27.0.1, a debug build, and four
real ARW sources (47 to 122 MB) repeated with unique trailing bytes. `phys_footprint` at the end of
the import:

| RAW files | Before | After |
| ---: | ---: | ---: |
| 40 | 7,480 MiB (still climbing) | 40 MiB |
| 120 | not run | 75 MiB |
| 240 | about 38,000 MiB | 124 MiB |

`FileHandle.read(upToCount:)` returns autoreleased chunks, and the importer reads every source inside
a single worker job, so no autorelease pool drained until the whole batch finished. Footprint rose by
about 2× the batch size (one read to stage or hash, one to verify), about 185 MB per real RAW. Each
chunk loop on the import path now drains its own pool, and each source is processed inside its own
autorelease pool. On a 16 GB Mac the target for a 240-file batch is under 1 GiB.

After the chunk fix, footprint still rose about 0.45 MiB per imported file (12 to 124 MiB over 240
files, linear). Each importer stage was run alone over 240 unique-path clones of the same four ARWs,
one process per stage. Last-half slope per file:

| Stage | Slope |
| --- | ---: |
| clone, metadata read, source fingerprint | 1 KiB |
| begin and abort a transaction | 26 KiB |
| stage a RAW and abort | 60 KiB |
| stage a RAW and commit | 140 KiB |
| full importer | 447 KiB |

The stage probe is `PortablePackageImportMemoryTests/testAttributeResidualFootprintByStage`, with
`KROMORA_IMPORT_MEMORY_PHASE=clone|metadata|fingerprint|begin|stage|commit|full`; set
`KROMORA_IMPORT_MEMORY_VMMAP=1` and `MallocStackLogging=1` to dump `vmmap`, `heap`, and
`malloc_history` at the end. The full 240-file `heap` output listed 108,000 live `NSPathStore2`
(43 MB), 78,000 `CFString`, 54,000 Swift string storages and 3,200 10 KB `NSConcreteData` blocks,
plus autorelease-pool pages. `malloc_history` put the path strings under `PackagePath.url(in:)`
(`standardizedFileURL`, `resolvingSymlinks`) in `PortablePackageTransaction.commit` and under the
catalog and lease work between stages. Those Foundation calls returned autoreleased temporaries and
the whole batch ran in one worker job, so nothing drained until it returned. This was not live
per-item state (the catalog, hash index and result arrays were a few KiB per file), ImageIO caching
(metadata alone was flat), or allocator high-water behavior (footprint flattened once the pool
drained).

The importer now runs each source inside its own `autoreleasepool`; identity, transaction durability,
cancellation, and per-item failure handling are unchanged.

After that fix, `phys_footprint` at the end of N commits was:

| RAW files | Before | After |
| ---: | ---: | ---: |
| 10 | 27 MiB | 24 MiB |
| 120 | 71 MiB | 20 MiB |
| 240 | 124 MiB | 20 MiB |
| 1,000 | about 450 MiB (projected) | 24 MiB (slope 3 KiB per file) |

The 1,000-file checkpoints were 20, 21, 22, 22 and 24 MiB at 100, 250, 500, 750 and 1,000 files.
The working set was about 25 MiB plus a few KiB of per-item index and result state. The ceiling is
enforced by `testImportDoesNotRetainPerItemTemporariesAcrossABatch`, which imports 120 small files
and fails above 16 MiB of growth (39 MiB without the pool); retention is per item, so file size does
not matter.

A supervised app-level rerun imported all 240 full-size ARWs; scan peak was 4.1 GB, import peak
2.8 GB, and footprint settled to 565 MB. It used the unsandboxed development build, and a parallel
test run overlapped later GUI steps, so this is import evidence rather than completion of the full
16 GB soak. It predates the per-item pool. The chunk guard is
`PortablePackageImportMemoryTests/testStagingDoesNotRetainSourceChunksAcrossABatch`, which imports
16 sparse 48 MiB files in both copy modes and fails if footprint grows by more than a quarter of the
batch (1,554 MiB before the chunk fix).

## Live-edit windowless Release replay (KRMA-1262, 2026-12-18)

Baseline for live-edit experiments, measured without a window. The replay drives the shipping
`RenderEngine.makeCIImage` path with the same distinct control values in every case, then renders each
result to a Metal texture so the presented pixels are paid for on the GPU. It is the harness behind
`LiveEditReleaseReplayTests`, opt-in with `KROMORA_LIVE_EDIT_REPLAY=1`. It does not replace the
supervised window capture, which measures drawable presentation and is release-time evidence only.

### Conditions

- **Host:** MacBook Pro (`MacBookPro18,3`), Apple M1 Pro (8 performance and 2 efficiency cores),
  16 GB, macOS 27.2.1 (26B131).
- **Toolchain:** Xcode 27.2 (27B52), Swift 6.4.2. The Release bundle is built with
  `swift test -c release`, so `@testable` imports are enabled. `swift build --build-tests` cannot build
  this target in Release.
- **Isolation:** no window and no display capture. The only DispatchGraph process was the pickup started
  with `--labels exclusive-baseline --maxConcurrency 1`. No `swift-build`, `swift-test`,
  `swift-frontend`, `xcodebuild`, or `xctest` process was running when the series started. The
  one-minute load average was 3.9 before the series and 5.1 after it, so the later reading includes the
  series itself. Free memory was 46% before and 36% after. Earlier exploratory runs ran under visible
  memory pressure, and their numbers are not reported here.
- **Series:** three independent processes, each one full replay. Each cell shows the median and the
  min–max range across the three.
- **Base:** `agent/krma-1262` on `a366b160`, with the KRMA-1262 change set. The change was uncommitted
  when measured.

### Fixtures

| Fixture | Source | Size | Subject |
| --- | --- | ---: | --- |
| `jpeg-4032x3024` | generated gradient, ImageIO JPEG | 4032 × 3024 | none |
| `heic-4032x3024` | generated gradient, ImageIO HEIC | 4032 × 3024 | none |
| `jpeg-portrait-1600x1066` | committed `ai-clear-backlit-portrait.jpg` | 1600 × 1066 | person |
| camera RAW, linear DNG | `realworldtest/` or `KROMORA_RAW_FIXTURE_DIR` | — | **missing** |

`realworldtest/` contained only its README and `KROMORA_RAW_FIXTURE_DIR` was unset, so no RAW or DNG
case ran. The semantic cases ran only on the portrait. The 16 semantic cases on the generated fixtures
were skipped rather than measured.

### Method

- **Views.** `fit` scales the whole frame into a 1600 × 1200 preview box, as the coordinator's
  interactive request does, so the engine's 1.5 MP interactive budget applies. `zoom100` asks for the
  native frame with a centred source crop, `min(box, source)` in size, as the coordinator does for a
  100% view. The generated fixtures return exactly the 1600 × 1200 crop at native scale. The portrait
  crop (1600 × 1066) is returned at 1,501,000 px, so its zoom row is not 1:1.
- **Values.** Twelve distinct, monotonic values per pass: Exposure 0 → +1.2 EV, Local Exposure
  0 → +1.2 EV on layer 0, Mixer Red Hue 0 → 60, Texture 0 → +60 and 0 → −60.
- **Stacks.** `none`, a linear gradient mask, a subject mask (semantic), and a gradient plus subject
  mixed stack. The `+look` rows add a 33³ identity `.cube`, a cheap stand-in for a real Look.
- **Passes.** `cold` is the first pass on a fresh `RenderEngine`, with the app's photo-analysis
  coordinator installed, so Vision runs inside it. `warm` repeats the identical sequence on that engine.
- **CPU** is the wall time of `await makeCIImage` on the calling thread. It includes the synchronous
  waits for prefix materialization, and the replay does not split out their GPU time.
- **Final** is the returned `CIImage` rendered into an RGBA16F texture on the default device. Wall time
  covers the whole round trip. GPU is the command buffer's own `gpuEndTime − gpuStartTime`.
- **Submissions/value** is `processingPrefixTextureSubmissions` per value. **Prefix** and **mask** are
  `processingPrefix` and `localMask` cache hits and misses per pass. **Footprint Δ** is the peak
  `phys_footprint` above the start of the pass.
- Values are in milliseconds. Effective pixels are the returned extent, so the engine's budget shows
  directly in that column.

### Results

| Fixture | View | Case | Pass | Effective px | CPU p50 ms | CPU p95 ms | GPU p50 ms | Final p50 ms | Final p95 ms | Submissions/value | Prefix hit/miss | Mask hit/miss | Footprint Δ MB | Failures |
|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|---|---|---:|---:|
| heic-4032x3024 | fit | exposure/gradient | cold | 1,501,315 | 4.4 (3.9–4.8) | 127.4 (122.3–155.5) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 14.5 (12.5–18.5) | 1.00 | 0/12 | 11/1 | 107 | 0 |
| heic-4032x3024 | fit | exposure/gradient | warm | 1,501,315 | 3.9 (3.5–4.3) | 6.0 (5.1–7.7) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.6 (5.6–5.9) | 1.00 | 0/12 | 12/0 | 9 | 0 |
| heic-4032x3024 | fit | exposure/none | cold | 1,501,315 | 2.9 (2.9–3.5) | 219.1 (183.4–225.0) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 8.6 (4.7–9.6) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| heic-4032x3024 | fit | exposure/none | warm | 1,501,315 | 2.9 (2.8–3.6) | 8.6 (3.3–9.2) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.4 (4.9–5.8) | 1.00 | 0/12 | 0/0 | 9 | 0 |
| heic-4032x3024 | fit | exposure/none+look | cold | 1,501,315 | 4.0 (3.9–5.2) | 148.3 (134.6–150.8) | 0.1 (0.1–0.2) | 0.5 (0.5–0.6) | 12.8 (9.4–14.6) | 1.00 | 0/12 | 0/0 | 76 | 0 |
| heic-4032x3024 | fit | exposure/none+look | warm | 1,501,315 | 3.4 (3.3–3.7) | 5.9 (3.8–7.4) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 6.0 (5.6–6.2) | 1.00 | 0/12 | 0/0 | 21 | 0 |
| heic-4032x3024 | fit | hue/none | cold | 1,501,315 | 4.5 (4.3–4.7) | 145.6 (126.4–149.7) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 9.4 (5.6–16.4) | 1.00 | 0/12 | 0/0 | 68 | 0 |
| heic-4032x3024 | fit | hue/none | warm | 1,501,315 | 4.3 (4.1–4.4) | 5.5 (5.4–6.2) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 5.6 (5.0–5.8) | 1.00 | 0/12 | 0/0 | 9 | 0 |
| heic-4032x3024 | fit | localExposure/gradient | cold | 1,501,315 | 2.6 (2.6–2.6) | 143.1 (129.8–198.4) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 8.3 (5.9–13.7) | 0.00 | 0/0 | 11/1 | 28 | 0 |
| heic-4032x3024 | fit | localExposure/gradient | warm | 1,501,315 | 2.3 (2.2–2.3) | 2.9 (2.8–3.8) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 5.9 (5.2–6.0) | 0.00 | 0/0 | 12/0 | 9 | 0 |
| heic-4032x3024 | fit | textureDown/none | cold | 1,501,315 | 3.8 (3.5–3.8) | 139.7 (130.9–181.0) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 12.5 (11.5–29.4) | 1.00 | 0/12 | 0/0 | 28 | 0 |
| heic-4032x3024 | fit | textureDown/none | warm | 1,501,315 | 3.4 (3.0–3.5) | 4.8 (3.9–5.2) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.5 (5.2–5.9) | 1.00 | 0/12 | 0/0 | 9 | 0 |
| heic-4032x3024 | fit | textureUp/none | cold | 1,501,315 | 3.9 (3.7–4.0) | 151.6 (143.0–177.7) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 10.8 (5.7–12.2) | 1.00 | 0/12 | 0/0 | 26 | 0 |
| heic-4032x3024 | fit | textureUp/none | warm | 1,501,315 | 3.5 (3.1–3.5) | 4.7 (3.9–4.9) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.8 (5.5–6.0) | 1.00 | 0/12 | 0/0 | 9 | 0 |
| heic-4032x3024 | fit | textureUp/none+look | cold | 1,501,315 | 4.4 (3.7–5.1) | 136.9 (133.0–150.1) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 22.8 (9.7–26.3) | 1.00 | 0/12 | 0/0 | 99 | 0 |
| heic-4032x3024 | fit | textureUp/none+look | warm | 1,501,315 | 3.3 (3.3–3.9) | 5.5 (4.3–7.1) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 5.7 (5.4–7.4) | 1.00 | 0/12 | 0/0 | 9 | 0 |
| heic-4032x3024 | zoom100 | exposure/gradient | cold | 1,920,000 | 4.2 (3.8–5.3) | 17.9 (16.8–20.3) | 0.1 (0.1–0.2) | 0.5 (0.5–0.6) | 9.2 (5.8–56.1) | 1.00 | 0/12 | 11/1 | 122 | 0 |
| heic-4032x3024 | zoom100 | exposure/gradient | warm | 1,920,000 | 4.9 (3.6–5.3) | 6.8 (4.3–9.0) | 0.1 (0.1–0.2) | 0.5 (0.4–0.6) | 5.6 (4.9–6.8) | 1.00 | 0/12 | 12/0 | 0 | 0 |
| heic-4032x3024 | zoom100 | exposure/none | cold | 1,920,000 | 3.5 (3.5–4.0) | 14.7 (13.4–15.9) | 0.2 (0.2–0.2) | 0.5 (0.5–0.5) | 10.9 (6.9–14.1) | 1.00 | 0/12 | 0/0 | 91 | 0 |
| heic-4032x3024 | zoom100 | exposure/none | warm | 1,920,000 | 3.5 (3.0–3.8) | 4.2 (3.6–5.5) | 0.2 (0.2–0.2) | 0.5 (0.5–0.5) | 6.5 (4.8–10.9) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| heic-4032x3024 | zoom100 | exposure/none+look | cold | 1,920,000 | 4.4 (3.6–4.6) | 15.8 (13.4–15.9) | 0.1 (0.1–0.2) | 0.5 (0.4–0.6) | 8.0 (6.6–12.7) | 1.00 | 0/12 | 0/0 | 78 | 0 |
| heic-4032x3024 | zoom100 | exposure/none+look | warm | 1,920,000 | 3.1 (3.0–4.1) | 4.5 (3.6–6.4) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.3 (5.2–6.0) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| heic-4032x3024 | zoom100 | hue/none | cold | 1,920,000 | 4.0 (3.5–4.2) | 16.0 (15.3–16.4) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 10.8 (9.4–11.1) | 1.00 | 0/12 | 0/0 | 78 | 0 |
| heic-4032x3024 | zoom100 | hue/none | warm | 1,920,000 | 3.5 (3.0–4.1) | 4.4 (3.4–6.5) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.7 (5.1–5.9) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| heic-4032x3024 | zoom100 | localExposure/gradient | cold | 1,920,000 | 3.7 (3.0–4.1) | 16.4 (13.6–16.9) | 0.2 (0.1–0.2) | 0.5 (0.5–0.6) | 10.8 (10.4–21.0) | 0.00 | 0/0 | 11/1 | 63 | 0 |
| heic-4032x3024 | zoom100 | localExposure/gradient | warm | 1,920,000 | 2.6 (2.6–3.4) | 3.7 (3.2–4.9) | 0.1 (0.1–0.2) | 0.5 (0.5–0.5) | 6.6 (6.1–6.7) | 0.00 | 0/0 | 12/0 | 0 | 0 |
| heic-4032x3024 | zoom100 | textureDown/none | cold | 1,920,000 | 4.6 (4.5–5.2) | 21.4 (19.3–22.7) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 14.1 (11.6–14.9) | 1.00 | 0/12 | 0/0 | 195 | 0 |
| heic-4032x3024 | zoom100 | textureDown/none | warm | 1,920,000 | 4.1 (3.9–4.9) | 5.9 (5.4–6.6) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.7 (5.1–7.2) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| heic-4032x3024 | zoom100 | textureUp/none | cold | 1,920,000 | 4.8 (4.8–5.7) | 25.7 (24.4–31.8) | 0.1 (0.1–0.2) | 0.4 (0.4–0.5) | 10.9 (9.9–13.5) | 1.00 | 0/12 | 0/0 | 215 | 0 |
| heic-4032x3024 | zoom100 | textureUp/none | warm | 1,920,000 | 4.7 (4.0–4.8) | 6.3 (6.2–8.7) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 6.5 (5.6–7.0) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| heic-4032x3024 | zoom100 | textureUp/none+look | cold | 1,920,000 | 5.0 (4.8–7.1) | 28.9 (27.3–34.4) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 18.0 (9.5–18.7) | 1.00 | 0/12 | 0/0 | 215 | 0 |
| heic-4032x3024 | zoom100 | textureUp/none+look | warm | 1,920,000 | 4.7 (4.3–9.2) | 6.4 (6.3–25.5) | 0.1 (0.1–0.2) | 0.4 (0.4–0.7) | 6.3 (5.4–16.2) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| jpeg-4032x3024 | fit | exposure/gradient | cold | 1,501,315 | 4.2 (3.8–4.6) | 41.2 (40.9–42.1) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.1 (4.3–5.4) | 1.00 | 0/12 | 11/1 | 100 | 0 |
| jpeg-4032x3024 | fit | exposure/gradient | warm | 1,501,315 | 4.0 (3.9–4.3) | 4.7 (4.2–4.8) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 4.9 (4.6–5.3) | 1.00 | 0/12 | 12/0 | 9 | 0 |
| jpeg-4032x3024 | fit | exposure/none | cold | 1,501,315 | 3.5 (3.2–3.5) | 43.3 (42.7–54.1) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 4.8 (4.2–5.4) | 1.00 | 0/12 | 0/0 | 79 | 0 |
| jpeg-4032x3024 | fit | exposure/none | warm | 1,501,315 | 3.4 (3.1–3.5) | 4.0 (3.9–4.1) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 4.6 (4.5–5.0) | 1.00 | 0/12 | 0/0 | 9 | 0 |
| jpeg-4032x3024 | fit | exposure/none+look | cold | 1,501,315 | 3.8 (3.4–4.0) | 37.1 (36.8–40.2) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.0 (4.6–5.3) | 1.00 | 0/12 | 0/0 | 64 | 0 |
| jpeg-4032x3024 | fit | exposure/none+look | warm | 1,501,315 | 3.4 (3.3–3.7) | 4.5 (3.9–4.7) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 4.8 (4.7–5.5) | 1.00 | 0/12 | 0/0 | 9 | 0 |
| jpeg-4032x3024 | fit | hue/none | cold | 1,501,315 | 4.3 (4.2–4.6) | 36.8 (36.6–40.4) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 4.7 (4.6–4.9) | 1.00 | 0/12 | 0/0 | 64 | 0 |
| jpeg-4032x3024 | fit | hue/none | warm | 1,501,315 | 3.9 (3.8–4.2) | 4.6 (4.5–5.0) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 4.7 (4.5–5.3) | 1.00 | 0/12 | 0/0 | 9 | 0 |
| jpeg-4032x3024 | fit | localExposure/gradient | cold | 1,501,315 | 3.1 (2.8–3.3) | 39.6 (37.9–41.7) | 0.1 (0.1–0.1) | 0.5 (0.4–0.6) | 5.9 (5.3–6.0) | 0.00 | 0/0 | 11/1 | 58 | 0 |
| jpeg-4032x3024 | fit | localExposure/gradient | warm | 1,501,315 | 3.0 (2.5–3.3) | 3.4 (3.3–4.1) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 4.7 (4.7–5.9) | 0.00 | 0/0 | 12/0 | 14 | 0 |
| jpeg-4032x3024 | fit | textureDown/none | cold | 1,501,315 | 3.6 (3.5–4.1) | 38.5 (38.4–40.1) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.5 (4.9–5.8) | 1.00 | 0/12 | 0/0 | 87 | 0 |
| jpeg-4032x3024 | fit | textureDown/none | warm | 1,501,315 | 3.5 (3.1–4.1) | 4.4 (3.8–4.5) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 4.6 (4.5–5.6) | 1.00 | 0/12 | 0/0 | 9 | 0 |
| jpeg-4032x3024 | fit | textureUp/none | cold | 1,501,315 | 3.7 (3.4–4.3) | 54.3 (48.8–63.4) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 4.7 (4.7–5.6) | 1.00 | 0/12 | 0/0 | 112 | 0 |
| jpeg-4032x3024 | fit | textureUp/none | warm | 1,501,315 | 3.5 (3.3–4.2) | 4.3 (3.6–5.3) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 4.5 (4.5–5.3) | 1.00 | 0/12 | 0/0 | 9 | 0 |
| jpeg-4032x3024 | fit | textureUp/none+look | cold | 1,501,315 | 3.9 (3.6–4.2) | 40.8 (40.6–43.8) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.1 (4.7–5.3) | 1.00 | 0/12 | 0/0 | 100 | 0 |
| jpeg-4032x3024 | fit | textureUp/none+look | warm | 1,501,315 | 3.5 (3.4–4.1) | 4.0 (3.9–4.6) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 4.7 (4.6–5.1) | 1.00 | 0/12 | 0/0 | 9 | 0 |
| jpeg-4032x3024 | zoom100 | exposure/gradient | cold | 1,920,000 | 5.7 (4.6–5.8) | 19.4 (17.2–20.2) | 0.1 (0.1–0.2) | 0.5 (0.5–0.5) | 7.6 (4.7–15.4) | 1.00 | 0/12 | 11/1 | 122 | 0 |
| jpeg-4032x3024 | zoom100 | exposure/gradient | warm | 1,920,000 | 5.1 (4.5–5.3) | 5.9 (5.0–6.2) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.8 (4.4–6.1) | 1.00 | 0/12 | 12/0 | 0 | 0 |
| jpeg-4032x3024 | zoom100 | exposure/none | cold | 1,920,000 | 3.6 (3.5–4.7) | 15.6 (14.4–15.8) | 0.1 (0.1–0.2) | 0.5 (0.4–0.5) | 4.8 (4.6–6.0) | 1.00 | 0/12 | 0/0 | 91 | 0 |
| jpeg-4032x3024 | zoom100 | exposure/none | warm | 1,920,000 | 3.4 (3.2–4.1) | 4.6 (3.9–5.1) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.1 (4.7–6.2) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| jpeg-4032x3024 | zoom100 | exposure/none+look | cold | 1,920,000 | 4.9 (3.9–5.6) | 15.9 (14.0–16.6) | 0.1 (0.1–0.2) | 0.5 (0.5–0.5) | 6.1 (5.3–8.1) | 1.00 | 0/12 | 0/0 | 77 | 0 |
| jpeg-4032x3024 | zoom100 | exposure/none+look | warm | 1,920,000 | 4.5 (3.7–4.9) | 6.1 (4.2–6.4) | 0.1 (0.1–0.2) | 0.5 (0.4–0.5) | 5.8 (4.6–6.5) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| jpeg-4032x3024 | zoom100 | hue/none | cold | 1,920,000 | 4.3 (4.0–5.0) | 15.1 (14.7–15.2) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 4.9 (4.7–5.1) | 1.00 | 0/12 | 0/0 | 77 | 0 |
| jpeg-4032x3024 | zoom100 | hue/none | warm | 1,920,000 | 3.9 (3.8–5.0) | 4.4 (4.3–6.0) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.1 (4.5–6.1) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| jpeg-4032x3024 | zoom100 | localExposure/gradient | cold | 1,920,000 | 3.4 (3.3–4.1) | 16.3 (15.8–16.6) | 0.2 (0.2–0.2) | 0.5 (0.5–0.6) | 9.7 (8.0–17.4) | 0.00 | 0/0 | 11/1 | 63 | 0 |
| jpeg-4032x3024 | zoom100 | localExposure/gradient | warm | 1,920,000 | 3.0 (2.9–3.6) | 4.1 (3.5–4.2) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.9 (5.1–6.0) | 0.00 | 0/0 | 12/0 | 0 | 0 |
| jpeg-4032x3024 | zoom100 | textureDown/none | cold | 1,920,000 | 5.9 (4.8–6.5) | 21.5 (19.6–24.2) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 8.0 (4.8–14.5) | 1.00 | 0/12 | 0/0 | 186 | 0 |
| jpeg-4032x3024 | zoom100 | textureDown/none | warm | 1,920,000 | 5.1 (4.4–5.4) | 6.3 (5.7–6.7) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.8 (5.5–6.3) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| jpeg-4032x3024 | zoom100 | textureUp/none | cold | 1,920,000 | 5.0 (4.5–5.8) | 24.2 (22.4–26.6) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.2 (5.0–12.2) | 1.00 | 0/12 | 0/0 | 203 | 0 |
| jpeg-4032x3024 | zoom100 | textureUp/none | warm | 1,920,000 | 5.3 (4.5–5.6) | 6.2 (6.2–9.8) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.5 (4.7–6.6) | 1.00 | 0/12 | 0/0 | 0 | 0 |
| jpeg-4032x3024 | zoom100 | textureUp/none+look | cold | 1,920,000 | 6.2 (4.9–6.8) | 30.0 (23.8–33.0) | 0.1 (0.1–0.2) | 0.5 (0.5–0.5) | 11.2 (5.0–22.8) | 1.00 | 0/12 | 0/0 | 215 | 0 |
| jpeg-4032x3024 | zoom100 | textureUp/none+look | warm | 1,920,000 | 6.1 (4.6–6.4) | 7.8 (6.5–8.9) | 0.1 (0.1–0.2) | 0.5 (0.4–0.5) | 7.8 (5.6–8.8) | 1.00 | 0/12 | 0/0 | 15 | 0 |
| jpeg-portrait-1600x1066 | fit | exposure/gradient | cold | 1,334,345 | 4.9 (4.3–5.2) | 29.6 (28.6–34.0) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 12.8 (10.9–12.8) | 1.00 | 0/12 | 11/1 | 78 | 0 |
| jpeg-portrait-1600x1066 | fit | exposure/gradient | warm | 1,334,345 | 5.2 (4.1–5.3) | 6.9 (6.5–7.7) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.6 (5.1–5.7) | 1.00 | 0/12 | 12/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | fit | exposure/mixed | cold | 1,334,345 | 112.6 (109.2–115.9) | 156.6 (144.2–163.7) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 8.1 (5.3–10.1) | 2.00 | 0/24 | 22/2 | 128 | 0 |
| jpeg-portrait-1600x1066 | fit | exposure/mixed | warm | 1,334,345 | 113.4 (109.6–113.9) | 118.9 (112.9–121.9) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 6.2 (5.5–6.5) | 2.00 | 0/24 | 24/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | fit | exposure/none | cold | 1,334,345 | 3.7 (3.6–4.9) | 27.3 (27.1–28.8) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 10.9 (10.8–12.6) | 1.00 | 0/12 | 0/0 | 42 | 0 |
| jpeg-portrait-1600x1066 | fit | exposure/none | warm | 1,334,345 | 3.4 (3.3–4.4) | 7.3 (4.2–7.4) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.8 (5.5–7.5) | 1.00 | 0/12 | 0/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | fit | exposure/none+look | cold | 1,334,345 | 4.1 (3.8–5.1) | 26.3 (26.2–26.7) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 9.9 (7.8–12.2) | 1.00 | 0/12 | 0/0 | 56 | 0 |
| jpeg-portrait-1600x1066 | fit | exposure/none+look | warm | 1,334,345 | 3.6 (3.4–3.8) | 6.1 (4.6–10.1) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 5.1 (4.9–5.9) | 1.00 | 0/12 | 0/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | fit | exposure/semantic | cold | 1,334,345 | 110.5 (107.9–111.9) | 148.4 (148.0–195.3) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 11.4 (9.0–31.5) | 2.00 | 0/24 | 11/1 | 113 | 0 |
| jpeg-portrait-1600x1066 | fit | exposure/semantic | warm | 1,334,345 | 111.5 (108.6–111.8) | 114.8 (109.4–117.8) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 5.2 (5.0–8.0) | 2.00 | 0/24 | 12/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | fit | hue/none | cold | 1,334,345 | 4.7 (4.6–4.8) | 27.4 (26.3–28.2) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 9.4 (8.9–17.0) | 1.00 | 0/12 | 0/0 | 29 | 0 |
| jpeg-portrait-1600x1066 | fit | hue/none | warm | 1,334,345 | 4.0 (3.5–5.1) | 4.6 (4.5–7.6) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 6.0 (5.8–6.5) | 1.00 | 0/12 | 0/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | fit | localExposure/gradient | cold | 1,334,345 | 3.3 (3.2–3.3) | 27.0 (26.2–27.3) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 10.5 (9.7–10.7) | 0.00 | 0/0 | 11/1 | 47 | 0 |
| jpeg-portrait-1600x1066 | fit | localExposure/gradient | warm | 1,334,345 | 2.8 (2.8–3.0) | 3.2 (3.0–3.7) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.8 (5.5–6.3) | 0.00 | 0/0 | 12/0 | 13 | 0 |
| jpeg-portrait-1600x1066 | fit | localExposure/mixed | cold | 1,334,345 | 110.1 (110.1–143.6) | 146.8 (146.7–186.1) | 0.1 (0.1–0.1) | 0.5 (0.5–0.6) | 12.3 (7.6–31.6) | 1.00 | 0/12 | 22/2 | 129 | 0 |
| jpeg-portrait-1600x1066 | fit | localExposure/mixed | warm | 1,334,345 | 107.7 (107.5–116.6) | 111.1 (110.1–134.8) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 6.9 (5.5–19.5) | 1.00 | 0/12 | 24/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | fit | localExposure/semantic | cold | 1,334,345 | 108.5 (107.2–111.3) | 140.2 (139.3–141.0) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 12.4 (12.1–13.1) | 1.00 | 0/12 | 11/1 | 93 | 0 |
| jpeg-portrait-1600x1066 | fit | localExposure/semantic | warm | 1,334,345 | 107.0 (106.1–109.6) | 111.1 (107.6–121.2) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 6.2 (5.8–7.2) | 1.00 | 0/12 | 12/0 | 24 | 0 |
| jpeg-portrait-1600x1066 | fit | textureDown/none | cold | 1,334,345 | 4.1 (4.0–4.7) | 28.9 (28.2–29.5) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 11.7 (9.5–13.2) | 1.00 | 0/12 | 0/0 | 77 | 0 |
| jpeg-portrait-1600x1066 | fit | textureDown/none | warm | 1,334,345 | 3.5 (3.4–3.8) | 11.7 (6.0–15.6) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 5.1 (5.0–5.7) | 1.00 | 0/12 | 0/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | fit | textureUp/none | cold | 1,334,345 | 4.4 (4.2–4.6) | 34.4 (28.1–35.9) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 13.9 (13.8–20.9) | 1.00 | 0/12 | 0/0 | 92 | 0 |
| jpeg-portrait-1600x1066 | fit | textureUp/none | warm | 1,334,345 | 3.6 (3.5–4.2) | 5.3 (4.9–5.8) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 5.4 (5.1–7.7) | 1.00 | 0/12 | 0/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | fit | textureUp/none+look | cold | 1,334,345 | 4.0 (3.7–4.7) | 29.2 (28.2–32.0) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 10.5 (9.1–29.5) | 1.00 | 0/12 | 0/0 | 73 | 0 |
| jpeg-portrait-1600x1066 | fit | textureUp/none+look | warm | 1,334,345 | 3.6 (3.3–3.8) | 4.3 (3.7–4.4) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 5.8 (4.8–5.9) | 1.00 | 0/12 | 0/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/gradient | cold | 1,501,000 | 5.8 (4.6–6.0) | 30.9 (30.6–38.0) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 11.5 (10.2–19.6) | 1.00 | 0/12 | 11/1 | 48 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/gradient | warm | 1,501,000 | 4.7 (4.5–5.4) | 7.1 (5.7–7.8) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.5 (5.0–6.8) | 1.00 | 0/12 | 12/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/mixed | cold | 1,501,000 | 124.6 (122.3–133.9) | 163.9 (162.1–164.9) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 11.2 (7.9–22.7) | 2.00 | 0/24 | 22/2 | 141 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/mixed | warm | 1,501,000 | 125.6 (124.8–128.5) | 148.0 (138.4–150.2) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 6.0 (5.3–9.3) | 2.00 | 0/24 | 24/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/none | cold | 1,501,000 | 4.4 (3.6–4.8) | 26.1 (25.0–31.7) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 9.4 (7.8–14.0) | 1.00 | 0/12 | 0/0 | 59 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/none | warm | 1,501,000 | 3.4 (3.2–3.6) | 4.3 (4.1–5.5) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 5.5 (4.9–6.8) | 1.00 | 0/12 | 0/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/none+look | cold | 1,501,000 | 4.2 (3.6–5.2) | 29.2 (26.4–29.6) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 8.1 (6.3–20.5) | 1.00 | 0/12 | 0/0 | 62 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/none+look | warm | 1,501,000 | 3.9 (3.2–6.4) | 5.0 (4.4–9.4) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.7 (5.2–7.4) | 1.00 | 0/12 | 0/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/semantic | cold | 1,501,000 | 122.6 (121.9–125.0) | 156.8 (154.9–166.6) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 20.4 (13.6–25.9) | 2.00 | 0/24 | 11/1 | 91 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/semantic | warm | 1,501,000 | 123.9 (122.0–125.2) | 127.7 (125.6–129.9) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 7.2 (6.3–7.8) | 2.00 | 0/24 | 12/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | hue/none | cold | 1,501,000 | 4.5 (4.1–5.3) | 26.9 (26.8–26.9) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 9.4 (8.2–9.7) | 1.00 | 0/12 | 0/0 | 56 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | hue/none | warm | 1,501,000 | 4.4 (3.6–4.9) | 5.3 (4.2–5.8) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 6.5 (6.4–7.6) | 1.00 | 0/12 | 0/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/gradient | cold | 1,501,000 | 3.7 (3.2–3.7) | 29.5 (27.7–31.0) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 9.3 (6.1–12.5) | 0.00 | 0/0 | 11/1 | 38 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/gradient | warm | 1,501,000 | 3.4 (3.1–3.9) | 4.5 (3.6–4.5) | 0.1 (0.1–0.1) | 0.5 (0.4–0.6) | 6.6 (5.5–7.5) | 0.00 | 0/0 | 12/0 | 14 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/mixed | cold | 1,501,000 | 125.8 (124.2–126.3) | 161.9 (156.8–169.1) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 17.4 (15.4–24.3) | 1.00 | 0/12 | 22/2 | 141 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/mixed | warm | 1,501,000 | 126.1 (123.8–127.0) | 134.8 (131.0–139.4) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 6.0 (5.9–8.3) | 1.00 | 0/12 | 24/0 | 20 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/semantic | cold | 1,501,000 | 127.2 (125.0–127.8) | 156.3 (155.3–162.4) | 0.1 (0.1–0.1) | 0.5 (0.5–0.5) | 15.7 (14.6–21.1) | 1.00 | 0/12 | 11/1 | 109 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/semantic | warm | 1,501,000 | 125.7 (122.8–126.4) | 165.8 (129.9–214.1) | 0.1 (0.1–0.1) | 0.5 (0.5–0.6) | 9.9 (6.0–15.0) | 1.00 | 0/12 | 12/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | textureDown/none | cold | 1,501,000 | 3.7 (3.6–4.5) | 29.1 (28.6–31.2) | 0.1 (0.1–0.1) | 0.4 (0.4–0.4) | 9.2 (8.7–14.7) | 1.00 | 0/12 | 0/0 | 86 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | textureDown/none | warm | 1,501,000 | 3.9 (3.4–4.3) | 6.8 (3.8–7.3) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 5.7 (5.7–6.0) | 1.00 | 0/12 | 0/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | textureUp/none | cold | 1,501,000 | 4.8 (4.0–5.3) | 34.7 (31.8–50.6) | 0.1 (0.1–0.1) | 0.4 (0.4–0.5) | 10.6 (8.3–22.0) | 1.00 | 0/12 | 0/0 | 110 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | textureUp/none | warm | 1,501,000 | 3.7 (3.4–4.1) | 5.6 (4.5–5.8) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.7 (4.9–6.6) | 1.00 | 0/12 | 0/0 | 8 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | textureUp/none+look | cold | 1,501,000 | 5.0 (4.2–6.6) | 34.4 (32.6–35.0) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 17.6 (7.0–27.5) | 1.00 | 0/12 | 0/0 | 98 | 0 |
| jpeg-portrait-1600x1066 | zoom100 | textureUp/none+look | warm | 1,501,000 | 4.5 (4.1–6.3) | 7.2 (5.4–11.8) | 0.1 (0.1–0.1) | 0.5 (0.4–0.5) | 5.5 (5.3–6.7) | 1.00 | 0/12 | 0/0 | 8 | 0 |

### Instrumentation overhead

- The live-edit telemetry costs **0.73–0.80 µs per value** in steady state: admission, two stage marks,
  and one presentation, over a full 256-value window (20 000 values, three runs). That is about 0.005%
  of a 16.7 ms frame.
- The render path has no telemetry hooks, so `makeCIImage` is identical with instrumentation on or
  off. The replay columns are unaffected by the coordinator and surface records.
- The first version rebuilt the revision index and shifted the window on every insert once full, and
  cost 35 µs per value. Batched trimming brought it to the figure above.

### Missing or not captured

- **Camera RAW and linear DNG.** No local fixtures, so decoder-changing gestures (Exposure on RAW, a
  zoomed RAW decode) are unmeasured. The audit names these as the largest open question.
- **Engine stage split.** Development, grade, mask resolution, and final composition are not timed
  separately. The replay gives total `makeCIImage` time and the final texture only. The engine's own
  `maskResolveTiming` diagnostic goes through unified logging and is not readable from a test.
- **Prefix GPU time.** Prefix materializations wait inside the CPU column and their GPU time is not
  separated.
- **Presentation.** Drawable acquisition, presentation time, and surface upload need a window, so
  action-to-drawable latency is not in this baseline.
- **Photographs.** One committed photo has a subject. The generated fixtures are gradients, so their
  crops contain no photographic detail.
- **Look.** An identity cube only. Costly Looks and the detail stack (sharpening, noise) are not in the
  matrix.
- **Subjectless semantic layers.** Not run on the generated fixtures, so what a subject layer does on a
  photo with no detected subject is not measured here.
- **Portrait zoom.** Not 1:1, as noted under Method.

### Observations

1. **Changed global value, no mask.** Each value costs one prefix submission and no prefix-cache hit
   (0/12 in every pass). Warm CPU p50 is 2.8–9.2 ms across fixtures and views, and final GPU is
   0.1–0.2 ms. This matches the audit's point that a changed global key forces a completion.
2. **Subject mask, warm.** With all 12 local-mask cache hits, a changed value still costs
   **about 108–112 ms of CPU p50** and two prefix submissions, against 3.3–4.4 ms with no mask on the same
   portrait. The cold pass adds Vision, and its p95 is 148–195 ms. The warm cost is therefore in the mask
   path. Vision is cached, and the replay records zero CPU readbacks and zero budget skips across all
   rows. Whether the 108 ms is GPU or CPU is not separated yet. The audit's "a payload hit alone says
   little about GPU mask cost" is borne out.
3. **Gradient mask.** Warm CPU stays at 4.1–5.3 ms with a single submission, so a cheap gradient costs
   about as much as no mask.
4. **Local Exposure on a gradient.** No prefix submission per value (0.00), so local edits did not
   materialize a global prefix. This is the behaviour the audit asks to keep. Local Exposure on a
   subject mask makes one submission per value and costs the same ~108 ms as the global semantic case.
5. **Harness wiring.** A plain `RenderEngine()` cannot resolve semantic definitions, because the default
   resolver throws `semanticMaskUnavailable`. The replay installs `PhotoAnalysisCoordinator` as the app
   does. Any future semantic harness has to do the same.

### Reproducing

```sh
# Compile the Release test bundle once (a filter that matches nothing).
swift test -c release --filter NoSuchTestForCompileOnly

KROMORA_LIVE_EDIT_REPLAY=1 KROMORA_LIVE_EDIT_REPLAY_OUTPUT=/path/outside/repo/replay.json \
swift test -c release --skip-build --filter LiveEditReleaseReplayTests
```

Run it with nothing else building, and keep the JSON outside the repository. Three runs give the spread.

## Live-edit stage timing and RAW replay (KRMA-1262, 2026-12-18)

This follow-up supersedes the fixture-availability statement in the preceding KRMA-1262 baseline.
It measures the stage-instrumented tree based on `a5213b3f`, using Xcode 27.2 and Swift 6.4.2
on the same M1 Pro / macOS 27.2.1 host. Two separate windowless Release replay processes ran
sequentially, first with stage tracing on and then off. No Swift builds or tests were running
when the first process started; pickup was stopped. No display capture was used. Each row covers
12 values. These are single-process samples, not a three-run range or a CI threshold.

The fixture set includes the generated JPEG and HEIC, the committed portrait,
`DSC00324.ARW` (Sony, 6000 × 4000), and `IMG_0206.DNG` (Apple ProRAW linear RAW,
4032 × 3024). The latter was designated subjectless after semantic resolution failed;
its semantic and mixed-mask cases are skipped, not represented as successful frames.
The generated gradients are also subjectless. Both runs recorded 192 rows and zero failed frames.

For each row the table reports p50/p95 wall milliseconds for development, grading, mask
resolution, final graph composition, and completed-texture production, followed by total
`makeCIImage` wall time. The stage boundaries use the same monotonic host clock as control
and presentation telemetry and carry a unique request ID; deferred and resolved frames are
stored separately. These are CPU-side elapsed intervals, including awaited work and any eager
GPU synchronization. Core Image evaluates graphs lazily: these values are not per-stage GPU
execution times, and the stages do not account for every part of the total. Drawable presentation
is unavailable in this headless replay.

In the one on/off comparison, the median of the 192 paired row-p50 differences was 0.24 ms
(range -5.12 to 3.74 ms); this includes timing-ID allocation and the actor
collection hop. The range includes normal run-to-run variation and does not establish a
per-frame overhead bound. The prior telemetry-only microbenchmark measured 0.94 µs/value in
each process. Repeat on an otherwise quiet machine before comparing performance changes.

Reproduce with two local fixtures in a directory and the following commands (set the subjectless
filename only after confirming that its semantic cases cannot resolve):

```sh
KROMORA_RAW_FIXTURE_DIR=/path/to/two-fixtures KROMORA_LIVE_EDIT_SUBJECTLESS_RAW=IMG_0206.DNG KROMORA_LIVE_EDIT_REPLAY=1 KROMORA_LIVE_EDIT_REPLAY_OUTPUT=/tmp/replay-on.json swift test -c release --filter LiveEditReleaseReplayTests
KROMORA_RAW_FIXTURE_DIR=/path/to/two-fixtures KROMORA_LIVE_EDIT_SUBJECTLESS_RAW=IMG_0206.DNG KROMORA_STAGE_TIMING=0 KROMORA_LIVE_EDIT_REPLAY=1 KROMORA_LIVE_EDIT_REPLAY_OUTPUT=/tmp/replay-off.json swift test -c release --filter LiveEditReleaseReplayTests
```

| Fixture | View | Control / masks | Pass | Pixels | Develop | Grade | Masks | Compose | Texture | Total |
| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| jpeg-4032x3024 | fit | exposure/none | cold | 1501315 | 0.12/33.38 | 1.60/20.15 | 0.00/0.04 | 0.12/0.16 | 0.88/3.02 | 3.97/59.74 |
| jpeg-4032x3024 | fit | exposure/none | warm | 1501315 | 0.11/0.14 | 1.39/3.68 | 0.00/0.00 | 0.13/0.18 | 0.93/1.36 | 3.76/6.26 |
| jpeg-4032x3024 | fit | hue/none | cold | 1501315 | 0.12/30.31 | 2.39/5.26 | 0.00/0.00 | 0.12/0.16 | 0.88/3.05 | 4.69/38.52 |
| jpeg-4032x3024 | fit | hue/none | warm | 1501315 | 0.12/0.13 | 1.58/2.60 | 0.00/0.00 | 0.12/0.21 | 0.90/1.35 | 4.18/5.03 |
| jpeg-4032x3024 | fit | textureUp/none | cold | 1501315 | 0.12/31.59 | 1.91/25.58 | 0.00/0.00 | 0.14/0.16 | 0.89/1.64 | 4.34/59.98 |
| jpeg-4032x3024 | fit | textureUp/none | warm | 1501315 | 0.12/0.19 | 1.65/1.86 | 0.00/0.00 | 0.12/0.16 | 1.06/1.54 | 4.11/5.05 |
| jpeg-4032x3024 | fit | textureDown/none | cold | 1501315 | 0.12/33.50 | 1.62/8.03 | 0.00/0.00 | 0.13/0.19 | 0.87/1.39 | 3.99/44.39 |
| jpeg-4032x3024 | fit | textureDown/none | warm | 1501315 | 0.12/0.13 | 1.52/2.37 | 0.00/0.00 | 0.13/0.14 | 0.96/1.51 | 3.96/4.45 |
| jpeg-4032x3024 | fit | exposure/none+look | cold | 1501315 | 0.12/31.59 | 1.73/6.11 | 0.00/0.03 | 0.13/0.14 | 0.99/1.54 | 4.15/40.52 |
| jpeg-4032x3024 | fit | exposure/none+look | warm | 1501315 | 0.11/0.13 | 1.38/2.10 | 0.00/0.00 | 0.13/0.18 | 0.97/1.63 | 3.85/4.67 |
| jpeg-4032x3024 | fit | textureUp/none+look | cold | 1501315 | 0.12/30.42 | 2.16/10.55 | 0.00/0.00 | 0.13/0.19 | 0.91/1.61 | 4.67/44.34 |
| jpeg-4032x3024 | fit | textureUp/none+look | warm | 1501315 | 0.12/0.16 | 1.74/2.40 | 0.00/0.00 | 0.12/0.16 | 0.88/2.30 | 4.24/5.16 |
| jpeg-4032x3024 | fit | exposure/gradient | cold | 1501315 | 0.13/32.73 | 1.81/5.71 | 0.75/1.48 | 0.16/0.42 | 1.40/4.91 | 5.65/46.75 |
| jpeg-4032x3024 | fit | exposure/gradient | warm | 1501315 | 0.12/0.14 | 1.50/3.92 | 0.85/0.91 | 0.15/0.23 | 1.44/2.15 | 5.60/7.75 |
| jpeg-4032x3024 | fit | localExposure/gradient | cold | 1501315 | 0.12/31.70 | 0.00/0.00 | 0.62/1.27 | 0.15/0.23 | 1.51/6.93 | 3.50/41.48 |
| jpeg-4032x3024 | fit | localExposure/gradient | warm | 1501315 | 0.12/0.13 | 0.00/0.00 | 0.59/0.71 | 0.15/0.18 | 1.32/1.65 | 3.32/3.69 |
| jpeg-4032x3024 | zoom100 | exposure/none | cold | 1920000 | 0.12/8.10 | 2.02/5.83 | 0.00/0.00 | 0.13/0.27 | 1.13/2.60 | 5.00/16.78 |
| jpeg-4032x3024 | zoom100 | exposure/none | warm | 1920000 | 0.12/0.14 | 1.61/3.32 | 0.00/0.00 | 0.12/0.14 | 1.19/1.98 | 4.25/5.90 |
| jpeg-4032x3024 | zoom100 | hue/none | cold | 1920000 | 0.12/13.21 | 2.38/7.67 | 0.00/0.00 | 0.13/0.14 | 1.16/1.56 | 4.99/23.88 |
| jpeg-4032x3024 | zoom100 | hue/none | warm | 1920000 | 0.11/0.13 | 1.96/3.07 | 0.00/0.00 | 0.13/0.20 | 1.21/1.57 | 4.72/5.73 |
| jpeg-4032x3024 | zoom100 | textureUp/none | cold | 1920000 | 0.13/7.87 | 3.10/17.93 | 0.00/0.01 | 0.13/0.28 | 1.27/2.24 | 6.07/28.85 |
| jpeg-4032x3024 | zoom100 | textureUp/none | warm | 1920000 | 0.12/0.12 | 2.77/3.44 | 0.00/0.00 | 0.12/0.14 | 1.30/2.94 | 5.54/8.08 |
| jpeg-4032x3024 | zoom100 | textureDown/none | cold | 1920000 | 0.12/8.35 | 2.61/12.17 | 0.00/0.01 | 0.13/0.15 | 1.21/3.11 | 5.73/25.10 |
| jpeg-4032x3024 | zoom100 | textureDown/none | warm | 1920000 | 0.12/0.17 | 2.61/7.40 | 0.00/0.00 | 0.12/0.18 | 1.18/2.29 | 5.08/11.05 |
| jpeg-4032x3024 | zoom100 | exposure/none+look | cold | 1920000 | 0.12/7.87 | 1.95/4.63 | 0.00/0.00 | 0.13/0.18 | 1.05/1.56 | 4.71/15.37 |
| jpeg-4032x3024 | zoom100 | exposure/none+look | warm | 1920000 | 0.12/0.16 | 1.80/2.26 | 0.00/0.00 | 0.12/0.14 | 1.01/1.47 | 4.32/5.08 |
| jpeg-4032x3024 | zoom100 | textureUp/none+look | cold | 1920000 | 0.12/7.90 | 3.15/19.65 | 0.00/0.00 | 0.13/0.31 | 1.19/1.77 | 6.03/30.19 |
| jpeg-4032x3024 | zoom100 | textureUp/none+look | warm | 1920000 | 0.12/0.16 | 2.81/4.55 | 0.00/0.01 | 0.12/0.15 | 1.17/2.76 | 5.61/7.77 |
| jpeg-4032x3024 | zoom100 | exposure/gradient | cold | 1920000 | 0.12/8.20 | 1.88/4.01 | 0.73/1.22 | 0.15/0.18 | 1.41/4.54 | 5.54/19.63 |
| jpeg-4032x3024 | zoom100 | exposure/gradient | warm | 1920000 | 0.12/0.14 | 1.72/2.00 | 0.65/0.76 | 0.15/0.19 | 1.34/2.08 | 5.18/5.79 |
| jpeg-4032x3024 | zoom100 | localExposure/gradient | cold | 1920000 | 0.12/8.03 | 0.00/0.00 | 0.60/1.17 | 0.15/0.20 | 2.00/7.59 | 4.01/18.12 |
| jpeg-4032x3024 | zoom100 | localExposure/gradient | warm | 1920000 | 0.11/0.13 | 0.00/0.00 | 0.55/1.47 | 0.13/0.24 | 1.83/3.59 | 3.87/5.45 |
| heic-4032x3024 | fit | exposure/none | cold | 1501315 | 0.07/274.94 | 1.39/5.87 | 0.00/0.00 | 0.07/0.19 | 0.96/3.22 | 3.31/283.77 |
| heic-4032x3024 | fit | exposure/none | warm | 1501315 | 0.07/0.08 | 1.31/8.15 | 0.00/0.01 | 0.07/0.15 | 0.97/2.56 | 3.27/11.71 |
| heic-4032x3024 | fit | hue/none | cold | 1501315 | 0.08/121.72 | 2.55/6.92 | 0.00/0.00 | 0.08/0.10 | 0.97/1.38 | 4.52/130.94 |
| heic-4032x3024 | fit | hue/none | warm | 1501315 | 0.07/0.08 | 2.37/4.22 | 0.00/0.02 | 0.08/0.09 | 1.03/2.59 | 4.48/6.21 |
| heic-4032x3024 | fit | textureUp/none | cold | 1501315 | 0.07/134.10 | 1.94/8.66 | 0.00/0.00 | 0.08/0.12 | 1.01/3.53 | 3.96/145.37 |
| heic-4032x3024 | fit | textureUp/none | warm | 1501315 | 0.07/0.18 | 1.74/2.00 | 0.00/0.00 | 0.07/0.09 | 1.06/3.06 | 3.78/5.83 |
| heic-4032x3024 | fit | textureDown/none | cold | 1501315 | 0.07/130.16 | 1.80/8.15 | 0.00/0.02 | 0.07/0.11 | 0.98/2.86 | 3.79/142.23 |
| heic-4032x3024 | fit | textureDown/none | warm | 1501315 | 0.06/0.07 | 1.51/2.22 | 0.00/0.01 | 0.07/0.08 | 1.04/4.71 | 3.37/7.30 |
| heic-4032x3024 | fit | exposure/none+look | cold | 1501315 | 0.07/127.46 | 1.62/4.38 | 0.00/0.00 | 0.07/0.15 | 0.93/1.75 | 3.41/134.84 |
| heic-4032x3024 | fit | exposure/none+look | warm | 1501315 | 0.07/0.11 | 1.66/4.39 | 0.00/0.01 | 0.07/0.09 | 1.06/1.72 | 3.67/6.49 |
| heic-4032x3024 | fit | textureUp/none+look | cold | 1501315 | 0.07/131.71 | 2.05/7.92 | 0.00/0.00 | 0.07/0.10 | 0.99/2.27 | 3.95/142.17 |
| heic-4032x3024 | fit | textureUp/none+look | warm | 1501315 | 0.07/0.08 | 1.69/2.06 | 0.00/0.00 | 0.06/0.08 | 0.94/3.19 | 3.58/6.26 |
| heic-4032x3024 | fit | exposure/gradient | cold | 1501315 | 0.07/127.35 | 1.53/4.06 | 0.36/0.68 | 0.09/0.22 | 1.18/3.93 | 3.95/136.54 |
| heic-4032x3024 | fit | exposure/gradient | warm | 1501315 | 0.07/0.08 | 1.42/2.25 | 0.43/0.51 | 0.11/0.13 | 1.23/3.69 | 4.11/6.64 |
| heic-4032x3024 | fit | localExposure/gradient | cold | 1501315 | 0.07/124.41 | 0.00/0.00 | 0.32/0.71 | 0.10/0.12 | 1.49/5.71 | 2.77/131.85 |
| heic-4032x3024 | fit | localExposure/gradient | warm | 1501315 | 0.07/0.08 | 0.00/0.00 | 0.34/0.56 | 0.09/0.17 | 1.25/2.33 | 2.42/3.68 |
| heic-4032x3024 | zoom100 | exposure/none | cold | 1920000 | 0.07/11.22 | 1.95/4.02 | 0.00/0.00 | 0.07/0.10 | 1.21/4.57 | 4.12/18.00 |
| heic-4032x3024 | zoom100 | exposure/none | warm | 1920000 | 0.07/0.14 | 1.75/2.62 | 0.00/0.00 | 0.07/0.12 | 1.22/2.18 | 3.91/4.67 |
| heic-4032x3024 | zoom100 | hue/none | cold | 1920000 | 0.07/9.00 | 1.99/5.81 | 0.00/0.00 | 0.07/0.11 | 1.16/1.69 | 4.36/15.21 |
| heic-4032x3024 | zoom100 | hue/none | warm | 1920000 | 0.06/0.09 | 1.91/2.52 | 0.00/0.00 | 0.06/0.07 | 1.13/1.38 | 3.82/4.50 |
| heic-4032x3024 | zoom100 | textureUp/none | cold | 1920000 | 0.07/9.16 | 2.89/20.81 | 0.00/0.00 | 0.07/0.13 | 1.15/2.39 | 5.03/32.02 |
| heic-4032x3024 | zoom100 | textureUp/none | warm | 1920000 | 0.07/0.08 | 2.72/6.48 | 0.00/0.00 | 0.07/0.09 | 1.41/2.26 | 5.21/8.85 |
| heic-4032x3024 | zoom100 | textureDown/none | cold | 1920000 | 0.07/9.39 | 2.85/9.41 | 0.00/0.00 | 0.08/0.09 | 1.32/3.37 | 5.41/21.56 |
| heic-4032x3024 | zoom100 | textureDown/none | warm | 1920000 | 0.06/0.09 | 2.32/3.47 | 0.00/0.01 | 0.07/0.08 | 1.22/1.57 | 4.41/5.66 |
| heic-4032x3024 | zoom100 | exposure/none+look | cold | 1920000 | 0.07/14.23 | 2.02/4.77 | 0.00/0.00 | 0.07/0.08 | 1.44/1.89 | 4.30/21.56 |
| heic-4032x3024 | zoom100 | exposure/none+look | warm | 1920000 | 0.06/0.07 | 1.78/2.63 | 0.00/0.00 | 0.07/0.10 | 1.12/1.41 | 3.69/4.40 |
| heic-4032x3024 | zoom100 | textureUp/none+look | cold | 1920000 | 0.06/10.16 | 3.24/20.15 | 0.00/0.00 | 0.08/0.15 | 1.74/2.13 | 5.95/32.53 |
| heic-4032x3024 | zoom100 | textureUp/none+look | warm | 1920000 | 0.06/0.10 | 2.70/3.22 | 0.00/0.00 | 0.07/0.08 | 1.23/1.61 | 4.84/5.65 |
| heic-4032x3024 | zoom100 | exposure/gradient | cold | 1920000 | 0.07/9.31 | 1.96/4.16 | 0.37/0.67 | 0.09/0.16 | 1.45/4.50 | 4.75/19.61 |
| heic-4032x3024 | zoom100 | exposure/gradient | warm | 1920000 | 0.06/0.07 | 1.60/2.48 | 0.36/0.50 | 0.09/0.11 | 1.38/3.39 | 4.25/7.07 |
| heic-4032x3024 | zoom100 | localExposure/gradient | cold | 1920000 | 0.07/10.04 | 0.00/0.01 | 0.32/0.72 | 0.10/0.18 | 1.89/6.08 | 2.99/17.86 |
| heic-4032x3024 | zoom100 | localExposure/gradient | warm | 1920000 | 0.06/0.07 | 0.00/0.00 | 0.32/0.34 | 0.11/0.15 | 1.53/2.74 | 2.69/3.96 |
| jpeg-portrait-1600x1066 | fit | exposure/none | cold | 1334345 | 0.12/20.47 | 1.42/4.99 | 0.00/0.00 | 0.12/0.17 | 0.90/2.47 | 3.78/28.48 |
| jpeg-portrait-1600x1066 | fit | exposure/none | warm | 1334345 | 0.12/0.16 | 1.44/2.26 | 0.00/0.00 | 0.13/0.15 | 0.92/1.46 | 3.81/5.17 |
| jpeg-portrait-1600x1066 | fit | hue/none | cold | 1334345 | 0.13/19.39 | 1.88/5.72 | 0.00/0.01 | 0.14/0.22 | 0.97/3.22 | 4.87/30.00 |
| jpeg-portrait-1600x1066 | fit | hue/none | warm | 1334345 | 0.13/1.72 | 1.93/3.51 | 0.00/0.01 | 0.13/0.37 | 1.11/11.57 | 4.61/15.59 |
| jpeg-portrait-1600x1066 | fit | textureUp/none | cold | 1334345 | 0.12/19.75 | 1.81/7.69 | 0.00/0.00 | 0.13/0.20 | 0.86/3.05 | 4.33/30.48 |
| jpeg-portrait-1600x1066 | fit | textureUp/none | warm | 1334345 | 0.12/0.19 | 1.60/2.22 | 0.00/0.00 | 0.12/0.17 | 0.88/1.30 | 4.03/5.06 |
| jpeg-portrait-1600x1066 | fit | textureDown/none | cold | 1334345 | 0.12/19.14 | 1.65/9.69 | 0.00/0.00 | 0.13/0.14 | 0.93/3.57 | 4.17/31.84 |
| jpeg-portrait-1600x1066 | fit | textureDown/none | warm | 1334345 | 0.12/0.18 | 1.54/2.06 | 0.00/0.00 | 0.12/0.14 | 0.95/1.59 | 3.98/5.07 |
| jpeg-portrait-1600x1066 | fit | exposure/none+look | cold | 1334345 | 0.13/18.56 | 1.68/6.66 | 0.00/0.00 | 0.13/0.24 | 0.97/1.96 | 4.20/26.87 |
| jpeg-portrait-1600x1066 | fit | exposure/none+look | warm | 1334345 | 0.12/0.20 | 1.41/2.38 | 0.00/0.01 | 0.13/0.15 | 0.89/2.80 | 3.76/5.66 |
| jpeg-portrait-1600x1066 | fit | textureUp/none+look | cold | 1334345 | 0.12/21.44 | 2.09/9.40 | 0.00/0.00 | 0.13/0.27 | 0.90/2.56 | 4.41/33.75 |
| jpeg-portrait-1600x1066 | fit | textureUp/none+look | warm | 1334345 | 0.12/0.15 | 1.75/1.95 | 0.00/0.00 | 0.13/0.18 | 1.08/3.70 | 4.22/8.76 |
| jpeg-portrait-1600x1066 | fit | exposure/gradient | cold | 1334345 | 0.14/19.44 | 1.37/5.23 | 0.75/2.03 | 0.16/0.18 | 1.16/3.77 | 4.81/30.90 |
| jpeg-portrait-1600x1066 | fit | exposure/gradient | warm | 1334345 | 0.12/0.19 | 1.36/1.51 | 0.64/2.41 | 0.14/0.30 | 1.09/1.53 | 4.70/6.46 |
| jpeg-portrait-1600x1066 | fit | exposure/semantic | cold | 1334345 | 0.12/22.15 | 1.52/4.93 | 104.63/119.67 | 4.08/9.52 | 0.99/5.30 | 113.73/162.86 |
| jpeg-portrait-1600x1066 | fit | exposure/semantic | warm | 1334345 | 0.12/0.13 | 1.39/2.89 | 104.17/105.04 | 3.72/7.62 | 1.00/2.09 | 112.82/115.44 |
| jpeg-portrait-1600x1066 | fit | exposure/mixed | cold | 1334345 | 0.12/18.23 | 1.47/4.88 | 105.05/113.33 | 4.38/9.76 | 0.96/1.62 | 114.15/149.61 |
| jpeg-portrait-1600x1066 | fit | exposure/mixed | warm | 1334345 | 0.12/0.13 | 1.50/3.23 | 105.48/108.99 | 4.12/6.97 | 1.12/2.94 | 114.95/120.50 |
| jpeg-portrait-1600x1066 | fit | localExposure/gradient | cold | 1334345 | 0.12/20.87 | 0.00/0.00 | 0.64/1.08 | 0.16/0.26 | 1.67/9.26 | 3.72/32.99 |
| jpeg-portrait-1600x1066 | fit | localExposure/gradient | warm | 1334345 | 0.12/0.16 | 0.00/0.00 | 0.59/0.63 | 0.14/0.22 | 1.21/2.54 | 3.10/4.49 |
| jpeg-portrait-1600x1066 | fit | localExposure/semantic | cold | 1334345 | 0.12/18.98 | 0.00/0.00 | 104.88/115.56 | 3.96/9.15 | 1.68/4.46 | 112.79/150.02 |
| jpeg-portrait-1600x1066 | fit | localExposure/semantic | warm | 1334345 | 0.12/0.16 | 0.00/0.00 | 104.56/105.49 | 3.71/7.23 | 1.31/4.10 | 111.28/116.29 |
| jpeg-portrait-1600x1066 | fit | localExposure/mixed | cold | 1334345 | 0.12/18.57 | 0.00/0.00 | 105.25/114.20 | 5.39/10.91 | 1.21/3.10 | 114.55/146.55 |
| jpeg-portrait-1600x1066 | fit | localExposure/mixed | warm | 1334345 | 0.12/0.25 | 0.00/0.01 | 105.55/106.98 | 4.41/10.85 | 1.15/5.80 | 113.31/119.09 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/none | cold | 1501000 | 0.13/18.73 | 1.50/5.07 | 0.00/0.00 | 0.13/0.32 | 1.26/3.21 | 4.59/27.69 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/none | warm | 1501000 | 0.12/0.29 | 1.43/3.46 | 0.00/0.00 | 0.13/0.16 | 0.91/1.16 | 3.79/5.89 |
| jpeg-portrait-1600x1066 | zoom100 | hue/none | cold | 1501000 | 0.12/21.09 | 1.80/5.48 | 0.00/0.00 | 0.13/0.20 | 1.17/1.96 | 4.21/30.04 |
| jpeg-portrait-1600x1066 | zoom100 | hue/none | warm | 1501000 | 0.12/0.16 | 1.57/2.22 | 0.00/0.01 | 0.14/0.18 | 1.00/1.94 | 4.38/5.95 |
| jpeg-portrait-1600x1066 | zoom100 | textureUp/none | cold | 1501000 | 0.13/19.72 | 2.11/9.36 | 0.00/0.00 | 0.14/0.24 | 0.95/2.38 | 4.66/31.95 |
| jpeg-portrait-1600x1066 | zoom100 | textureUp/none | warm | 1501000 | 0.12/0.13 | 1.85/3.32 | 0.00/0.03 | 0.13/0.18 | 0.97/1.76 | 4.53/5.87 |
| jpeg-portrait-1600x1066 | zoom100 | textureDown/none | cold | 1501000 | 0.12/18.87 | 1.86/8.00 | 0.00/0.00 | 0.13/0.19 | 0.95/2.06 | 4.31/29.71 |
| jpeg-portrait-1600x1066 | zoom100 | textureDown/none | warm | 1501000 | 0.12/0.23 | 1.62/2.49 | 0.00/0.00 | 0.13/0.18 | 0.93/1.23 | 4.18/5.13 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/none+look | cold | 1501000 | 0.12/19.54 | 1.95/5.63 | 0.00/0.00 | 0.14/0.22 | 0.97/3.52 | 4.74/28.18 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/none+look | warm | 1501000 | 0.11/0.15 | 1.46/2.42 | 0.00/0.00 | 0.12/0.14 | 0.95/1.18 | 3.83/4.71 |
| jpeg-portrait-1600x1066 | zoom100 | textureUp/none+look | cold | 1501000 | 0.12/21.77 | 3.45/9.48 | 0.00/0.00 | 0.14/0.37 | 1.04/3.09 | 6.77/35.88 |
| jpeg-portrait-1600x1066 | zoom100 | textureUp/none+look | warm | 1501000 | 0.12/0.14 | 1.83/2.95 | 0.00/0.00 | 0.12/0.14 | 1.07/1.69 | 4.36/5.82 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/gradient | cold | 1501000 | 0.13/19.20 | 1.44/5.55 | 0.77/1.77 | 0.16/0.17 | 1.09/3.44 | 4.61/30.13 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/gradient | warm | 1501000 | 0.12/0.15 | 1.44/2.86 | 0.69/1.38 | 0.15/0.25 | 1.28/1.89 | 4.93/6.87 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/semantic | cold | 1501000 | 0.12/20.07 | 2.37/5.01 | 117.50/126.63 | 4.28/6.74 | 1.32/3.05 | 126.40/161.73 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/semantic | warm | 1501000 | 0.13/0.18 | 2.25/3.34 | 118.55/119.92 | 4.05/5.47 | 1.08/3.56 | 127.43/130.90 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/mixed | cold | 1501000 | 0.13/18.87 | 2.30/4.83 | 119.10/154.57 | 5.10/10.52 | 1.08/2.54 | 129.98/165.35 |
| jpeg-portrait-1600x1066 | zoom100 | exposure/mixed | warm | 1501000 | 0.13/0.15 | 1.54/2.72 | 119.31/127.26 | 4.53/6.52 | 1.06/1.48 | 128.78/136.36 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/gradient | cold | 1501000 | 0.12/20.83 | 0.00/0.00 | 0.61/1.16 | 0.16/0.25 | 1.42/8.04 | 3.51/31.72 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/gradient | warm | 1501000 | 0.12/0.16 | 0.00/0.00 | 0.61/0.76 | 0.15/0.22 | 1.51/3.12 | 3.54/5.13 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/semantic | cold | 1501000 | 0.12/19.80 | 0.00/0.01 | 117.18/126.43 | 4.73/8.18 | 1.14/3.50 | 125.24/157.03 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/semantic | warm | 1501000 | 0.12/0.14 | 0.00/0.00 | 116.51/120.22 | 3.99/9.02 | 0.96/4.59 | 123.12/129.00 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/mixed | cold | 1501000 | 0.12/18.81 | 0.00/0.01 | 117.47/125.78 | 6.12/11.63 | 1.05/4.22 | 127.70/159.05 |
| jpeg-portrait-1600x1066 | zoom100 | localExposure/mixed | warm | 1501000 | 0.13/0.19 | 0.00/0.00 | 117.92/121.13 | 4.49/6.42 | 1.05/3.09 | 125.61/132.30 |
| raw-arw-6000x4000 | fit | exposure/none | cold | 1334345 | 3.48/425.55 | 0.00/0.00 | 0.00/0.00 | 0.08/0.17 | 0.92/1.69 | 5.44/530.69 |
| raw-arw-6000x4000 | fit | exposure/none | warm | 1334345 | 2.70/3.92 | 0.00/0.01 | 0.00/0.00 | 0.08/0.10 | 0.87/1.37 | 4.49/6.12 |
| raw-arw-6000x4000 | fit | hue/none | cold | 1334345 | 0.17/345.32 | 1.58/4.26 | 0.00/0.00 | 0.10/0.72 | 0.92/2.78 | 3.79/359.88 |
| raw-arw-6000x4000 | fit | hue/none | warm | 1334345 | 0.18/0.20 | 1.46/2.10 | 0.00/0.00 | 0.08/0.09 | 0.92/1.87 | 3.60/4.53 |
| raw-arw-6000x4000 | fit | textureUp/none | cold | 1334345 | 0.19/195.98 | 3.32/19.96 | 0.00/0.00 | 0.08/0.10 | 0.88/1.74 | 5.39/218.94 |
| raw-arw-6000x4000 | fit | textureUp/none | warm | 1334345 | 0.19/0.26 | 3.12/4.00 | 0.00/0.00 | 0.07/0.13 | 0.95/1.62 | 5.25/6.74 |
| raw-arw-6000x4000 | fit | textureDown/none | cold | 1334345 | 0.18/201.56 | 2.54/11.33 | 0.00/0.00 | 0.08/0.15 | 0.85/1.47 | 4.55/215.48 |
| raw-arw-6000x4000 | fit | textureDown/none | warm | 1334345 | 0.19/0.43 | 2.40/3.54 | 0.00/0.00 | 0.08/0.16 | 0.88/2.78 | 4.38/7.00 |
| raw-arw-6000x4000 | fit | exposure/none+look | cold | 1334345 | 3.52/200.89 | 1.45/3.71 | 0.00/0.00 | 0.08/1.88 | 0.84/2.15 | 6.66/295.27 |
| raw-arw-6000x4000 | fit | exposure/none+look | warm | 1334345 | 2.62/4.65 | 1.31/3.26 | 0.00/0.00 | 0.07/0.09 | 0.81/0.89 | 5.62/8.59 |
| raw-arw-6000x4000 | fit | textureUp/none+look | cold | 1334345 | 0.20/275.45 | 3.31/10.17 | 0.00/0.00 | 0.08/0.12 | 0.82/1.29 | 5.27/288.14 |
| raw-arw-6000x4000 | fit | textureUp/none+look | warm | 1334345 | 0.17/0.30 | 3.21/4.02 | 0.00/0.00 | 0.08/0.14 | 0.90/1.55 | 5.27/5.93 |
| raw-arw-6000x4000 | fit | exposure/gradient | cold | 1334345 | 3.28/219.38 | 0.00/0.00 | 0.53/0.87 | 0.11/0.21 | 1.03/4.42 | 5.82/313.09 |
| raw-arw-6000x4000 | fit | exposure/gradient | warm | 1334345 | 2.76/3.59 | 0.00/0.00 | 0.45/0.55 | 0.10/0.11 | 1.03/1.62 | 5.17/6.16 |
| raw-arw-6000x4000 | fit | exposure/semantic | cold | 1334345 | 5.09/222.64 | 0.00/0.00 | 107.42/121.07 | 3.90/6.04 | 1.04/2.91 | 119.62/444.35 |
| raw-arw-6000x4000 | fit | exposure/semantic | warm | 1334345 | 4.07/5.18 | 0.00/0.00 | 107.03/108.16 | 3.98/6.54 | 1.06/2.29 | 117.43/121.48 |
| raw-arw-6000x4000 | fit | exposure/mixed | cold | 1334345 | 4.23/322.55 | 0.00/0.01 | 109.50/124.74 | 4.36/18.02 | 1.02/1.85 | 121.12/554.87 |
| raw-arw-6000x4000 | fit | exposure/mixed | warm | 1334345 | 3.46/5.86 | 0.00/0.01 | 107.33/108.32 | 4.02/7.97 | 0.97/4.48 | 117.71/120.30 |
| raw-arw-6000x4000 | fit | localExposure/gradient | cold | 1334345 | 0.17/225.77 | 0.00/0.00 | 0.39/0.71 | 0.10/0.11 | 1.20/12.72 | 2.58/240.25 |
| raw-arw-6000x4000 | fit | localExposure/gradient | warm | 1334345 | 0.18/0.20 | 0.00/0.00 | 0.36/0.55 | 0.10/0.13 | 1.00/1.68 | 2.20/3.13 |
| raw-arw-6000x4000 | fit | localExposure/semantic | cold | 1334345 | 0.20/193.59 | 0.00/0.00 | 107.07/116.40 | 3.87/12.16 | 1.08/2.16 | 114.22/325.06 |
| raw-arw-6000x4000 | fit | localExposure/semantic | warm | 1334345 | 0.19/0.34 | 0.00/0.00 | 106.79/107.19 | 3.46/3.98 | 0.81/3.81 | 112.10/115.30 |
| raw-arw-6000x4000 | fit | localExposure/mixed | cold | 1334345 | 0.20/220.65 | 0.00/0.02 | 107.43/114.50 | 4.57/16.98 | 1.01/2.49 | 114.90/355.70 |
| raw-arw-6000x4000 | fit | localExposure/mixed | warm | 1334345 | 0.19/0.25 | 0.00/0.00 | 107.73/108.79 | 4.01/4.56 | 1.05/2.19 | 114.19/115.35 |
| raw-arw-6000x4000 | zoom100 | exposure/none | cold | 1920000 | 1.07/91.39 | 0.00/0.00 | 0.00/0.00 | 0.08/0.10 | 2.55/68.86 | 4.42/249.50 |
| raw-arw-6000x4000 | zoom100 | exposure/none | warm | 1920000 | 0.97/1.11 | 0.00/0.01 | 0.00/0.00 | 0.08/0.09 | 2.04/2.84 | 3.79/4.72 |
| raw-arw-6000x4000 | zoom100 | hue/none | cold | 1920000 | 0.63/92.39 | 2.68/36.85 | 0.00/0.00 | 0.08/0.10 | 1.09/2.35 | 5.26/133.67 |
| raw-arw-6000x4000 | zoom100 | hue/none | warm | 1920000 | 0.52/0.75 | 1.91/2.37 | 0.00/0.00 | 0.07/0.09 | 1.02/1.65 | 4.29/5.53 |
| raw-arw-6000x4000 | zoom100 | textureUp/none | cold | 1920000 | 0.57/91.93 | 4.59/120.09 | 0.00/0.00 | 0.08/0.11 | 1.16/1.84 | 7.36/214.16 |
| raw-arw-6000x4000 | zoom100 | textureUp/none | warm | 1920000 | 0.60/0.69 | 3.53/4.70 | 0.00/0.00 | 0.08/0.17 | 1.36/1.75 | 6.66/7.83 |
| raw-arw-6000x4000 | zoom100 | textureDown/none | cold | 1920000 | 0.55/92.93 | 4.00/76.44 | 0.00/0.00 | 0.08/0.10 | 1.28/2.57 | 6.89/172.19 |
| raw-arw-6000x4000 | zoom100 | textureDown/none | warm | 1920000 | 0.64/1.79 | 3.85/10.04 | 0.00/0.00 | 0.09/0.23 | 1.25/3.43 | 6.97/14.36 |
| raw-arw-6000x4000 | zoom100 | exposure/none+look | cold | 1920000 | 0.98/92.43 | 3.62/50.38 | 0.00/0.00 | 0.08/0.10 | 1.04/1.71 | 6.76/230.61 |
| raw-arw-6000x4000 | zoom100 | exposure/none+look | warm | 1920000 | 1.08/1.34 | 3.06/4.41 | 0.00/0.01 | 0.08/0.14 | 1.10/1.84 | 6.21/7.44 |
| raw-arw-6000x4000 | zoom100 | textureUp/none+look | cold | 1920000 | 0.64/90.29 | 4.90/81.92 | 0.00/0.00 | 0.08/1.06 | 1.24/2.48 | 8.24/174.37 |
| raw-arw-6000x4000 | zoom100 | textureUp/none+look | warm | 1920000 | 0.58/0.68 | 3.62/4.12 | 0.00/0.00 | 0.08/0.09 | 1.24/2.25 | 6.73/8.05 |
| raw-arw-6000x4000 | zoom100 | exposure/gradient | cold | 1920000 | 1.07/91.48 | 0.00/0.00 | 0.39/4.34 | 0.13/0.95 | 3.47/45.39 | 5.95/229.48 |
| raw-arw-6000x4000 | zoom100 | exposure/gradient | warm | 1920000 | 1.04/1.20 | 0.00/0.00 | 0.38/0.48 | 0.12/0.21 | 2.75/3.83 | 5.22/6.60 |
| raw-arw-6000x4000 | zoom100 | exposure/semantic | cold | 1920000 | 1.12/92.68 | 0.00/0.01 | 318.83/366.09 | 10.83/52.02 | 1.10/2.48 | 332.17/574.41 |
| raw-arw-6000x4000 | zoom100 | exposure/semantic | warm | 1920000 | 1.11/1.21 | 0.00/0.00 | 318.44/324.67 | 8.87/13.86 | 1.11/1.88 | 331.40/338.95 |
| raw-arw-6000x4000 | zoom100 | exposure/mixed | cold | 1920000 | 1.20/91.30 | 0.00/0.00 | 320.40/338.63 | 11.65/65.37 | 1.25/37.84 | 337.10/586.59 |
| raw-arw-6000x4000 | zoom100 | exposure/mixed | warm | 1920000 | 1.14/1.40 | 0.00/0.00 | 318.79/324.31 | 9.21/12.54 | 1.22/4.24 | 333.29/337.84 |
| raw-arw-6000x4000 | zoom100 | localExposure/gradient | cold | 1920000 | 0.57/95.22 | 0.00/0.00 | 0.37/2.76 | 0.11/0.20 | 2.83/45.52 | 4.74/144.62 |
| raw-arw-6000x4000 | zoom100 | localExposure/gradient | warm | 1920000 | 0.52/0.67 | 0.00/0.00 | 0.36/0.47 | 0.10/0.14 | 1.83/2.72 | 3.61/4.26 |
| raw-arw-6000x4000 | zoom100 | localExposure/semantic | cold | 1920000 | 0.63/91.11 | 0.00/0.00 | 318.20/331.32 | 8.59/42.22 | 1.17/1.92 | 329.63/466.67 |
| raw-arw-6000x4000 | zoom100 | localExposure/semantic | warm | 1920000 | 0.63/0.73 | 0.00/0.00 | 318.90/323.03 | 7.48/9.93 | 1.20/3.51 | 329.82/332.98 |
| raw-arw-6000x4000 | zoom100 | localExposure/mixed | cold | 1920000 | 0.66/92.96 | 0.00/0.00 | 318.76/332.41 | 10.13/57.29 | 1.11/2.22 | 331.20/485.27 |
| raw-arw-6000x4000 | zoom100 | localExposure/mixed | warm | 1920000 | 0.61/0.66 | 0.00/0.01 | 316.76/318.95 | 8.26/9.73 | 1.09/2.08 | 328.86/331.27 |
| raw-dng-4032x3024 | fit | exposure/none | cold | 844556 | 2.72/260.46 | 0.00/0.01 | 0.00/0.00 | 0.08/0.09 | 0.70/2.70 | 4.30/330.12 |
| raw-dng-4032x3024 | fit | exposure/none | warm | 844556 | 2.37/2.72 | 0.00/0.01 | 0.00/0.01 | 0.08/0.13 | 0.66/1.28 | 3.75/4.62 |
| raw-dng-4032x3024 | fit | hue/none | cold | 844556 | 0.16/168.84 | 1.27/3.72 | 0.00/0.00 | 0.07/0.13 | 0.60/1.21 | 2.80/175.04 |
| raw-dng-4032x3024 | fit | hue/none | warm | 844556 | 0.16/0.22 | 1.00/1.47 | 0.00/0.00 | 0.07/0.09 | 0.67/1.38 | 2.65/3.49 |
| raw-dng-4032x3024 | fit | textureUp/none | cold | 844556 | 0.19/171.44 | 2.68/6.11 | 0.00/0.00 | 0.07/0.09 | 0.65/1.21 | 4.42/179.82 |
| raw-dng-4032x3024 | fit | textureUp/none | warm | 844556 | 0.16/0.20 | 2.22/3.45 | 0.00/0.00 | 0.07/0.11 | 0.68/1.29 | 3.93/5.42 |
| raw-dng-4032x3024 | fit | textureDown/none | cold | 844556 | 0.18/164.57 | 1.98/6.92 | 0.00/0.00 | 0.08/0.09 | 0.64/1.85 | 3.72/174.34 |
| raw-dng-4032x3024 | fit | textureDown/none | warm | 844556 | 0.17/0.19 | 1.63/2.29 | 0.00/0.00 | 0.07/0.11 | 0.64/1.30 | 3.36/3.99 |
| raw-dng-4032x3024 | fit | exposure/none+look | cold | 844556 | 2.76/158.82 | 1.26/3.33 | 0.00/0.00 | 0.08/0.13 | 0.62/2.43 | 5.74/221.58 |
| raw-dng-4032x3024 | fit | exposure/none+look | warm | 844556 | 2.26/4.10 | 1.13/1.40 | 0.00/0.00 | 0.08/0.08 | 0.61/1.52 | 4.97/6.53 |
| raw-dng-4032x3024 | fit | textureUp/none+look | cold | 844556 | 0.16/167.21 | 2.83/8.01 | 0.00/0.00 | 0.08/0.35 | 0.77/1.29 | 4.84/177.56 |
| raw-dng-4032x3024 | fit | textureUp/none+look | warm | 844556 | 0.18/0.23 | 2.23/2.84 | 0.00/0.00 | 0.07/0.09 | 0.73/1.46 | 4.30/4.93 |
| raw-dng-4032x3024 | fit | exposure/gradient | cold | 844556 | 2.74/171.07 | 0.00/0.00 | 0.52/0.78 | 0.10/0.12 | 0.87/5.40 | 5.08/233.62 |
| raw-dng-4032x3024 | fit | exposure/gradient | warm | 844556 | 2.41/8.46 | 0.00/0.00 | 0.47/0.99 | 0.10/0.44 | 0.89/2.73 | 4.90/10.64 |
| raw-dng-4032x3024 | fit | localExposure/gradient | cold | 844556 | 0.18/182.86 | 0.00/0.01 | 0.36/0.82 | 0.09/0.16 | 1.01/3.46 | 2.31/188.19 |
| raw-dng-4032x3024 | fit | localExposure/gradient | warm | 844556 | 0.18/0.20 | 0.00/0.00 | 0.37/0.49 | 0.10/0.14 | 0.89/2.28 | 2.32/3.71 |
| raw-dng-4032x3024 | zoom100 | exposure/none | cold | 1080000 | 5.02/261.63 | 0.00/0.01 | 0.00/0.00 | 0.08/0.12 | 1.09/3.97 | 7.20/321.44 |
| raw-dng-4032x3024 | zoom100 | exposure/none | warm | 1080000 | 4.62/11.47 | 0.00/0.00 | 0.00/0.04 | 0.08/1.84 | 1.11/2.27 | 6.79/16.32 |
| raw-dng-4032x3024 | zoom100 | hue/none | cold | 1080000 | 0.18/202.24 | 1.32/3.61 | 0.00/0.00 | 0.09/0.31 | 0.81/1.27 | 3.63/206.88 |
| raw-dng-4032x3024 | zoom100 | hue/none | warm | 1080000 | 0.16/0.21 | 1.42/1.61 | 0.00/0.00 | 0.08/0.09 | 0.74/0.88 | 3.13/3.44 |
| raw-dng-4032x3024 | zoom100 | textureUp/none | cold | 1080000 | 0.19/193.67 | 3.93/19.93 | 0.00/0.00 | 0.07/0.12 | 0.80/2.00 | 6.31/215.84 |
| raw-dng-4032x3024 | zoom100 | textureUp/none | warm | 1080000 | 0.17/0.26 | 3.56/4.47 | 0.00/0.00 | 0.08/0.09 | 0.83/1.32 | 5.54/7.10 |
| raw-dng-4032x3024 | zoom100 | textureDown/none | cold | 1080000 | 0.20/186.56 | 3.43/7.44 | 0.00/0.00 | 0.09/0.19 | 0.79/1.38 | 5.93/196.62 |
| raw-dng-4032x3024 | zoom100 | textureDown/none | warm | 1080000 | 0.17/0.22 | 2.98/3.88 | 0.00/0.01 | 0.08/0.09 | 0.85/1.20 | 5.00/6.11 |
| raw-dng-4032x3024 | zoom100 | exposure/none+look | cold | 1080000 | 5.16/196.33 | 1.74/5.55 | 0.00/0.00 | 0.08/0.09 | 0.74/1.19 | 8.64/260.39 |
| raw-dng-4032x3024 | zoom100 | exposure/none+look | warm | 1080000 | 4.51/5.42 | 1.81/7.44 | 0.00/0.00 | 0.08/0.13 | 0.80/1.24 | 8.53/13.99 |
| raw-dng-4032x3024 | zoom100 | textureUp/none+look | cold | 1080000 | 0.19/197.78 | 4.45/8.61 | 0.00/0.00 | 0.09/0.10 | 0.84/2.09 | 7.23/209.27 |
| raw-dng-4032x3024 | zoom100 | textureUp/none+look | warm | 1080000 | 0.19/0.24 | 3.95/6.25 | 0.00/0.00 | 0.08/0.10 | 0.90/2.19 | 6.11/9.56 |
| raw-dng-4032x3024 | zoom100 | exposure/gradient | cold | 1080000 | 5.92/199.14 | 0.00/0.01 | 0.58/6.09 | 0.12/0.38 | 2.13/6.60 | 12.42/263.78 |
| raw-dng-4032x3024 | zoom100 | exposure/gradient | warm | 1080000 | 5.27/10.14 | 0.00/0.03 | 0.59/2.80 | 0.14/1.14 | 1.58/16.79 | 9.51/27.80 |
| raw-dng-4032x3024 | zoom100 | localExposure/gradient | cold | 1080000 | 0.22/208.86 | 0.00/0.01 | 0.45/0.86 | 0.11/0.18 | 1.38/3.17 | 3.44/213.85 |
| raw-dng-4032x3024 | zoom100 | localExposure/gradient | warm | 1080000 | 0.15/0.23 | 0.00/0.00 | 0.34/0.44 | 0.09/0.14 | 0.96/1.84 | 2.21/3.24 |

## Packed-thumbnail maintenance gate and streamed rewrite (KRMA-1249, 2026-12-18)

One windowless `swift test` run (debug test target, no `NSWindow`), 8 KiB payloads, keys spread over
all 256 shards. Single run, dated evidence for the gate and rewrite cost; not a release promise.
Times are wall clock per `PortablePackageMaintenance.run`. Bytes are pack-file sizes on disk (index
included). "Bytes read" is the live payload the rewrite looks up, computed from the index, not a counter.

| Records | Store | Reclaimable | Default gate | Forced rewrite (zero thresholds) | Pack bytes before → after | Peak RSS (process high-water) |
|---|---|---|---|---|---|---|
| 1,000 | clean | 0 | declined, 261 ms | no-op, 207 ms | 8.26 MB → 8.26 MB | 51 → 64 MB |
| 1,000 | every value replaced once | 8.19 MB | declined (below 16 MiB floor), 189 ms | rewrote, 14,962 ms | 16.45 MB → 8.26 MB | 67 → 98 MB |
| 4,000 | clean | 0 | declined, 211 ms | no-op, 186 ms | 33.03 MB → 33.03 MB | 98 → 98 MB |
| 4,000 | every value replaced once | 32.77 MB | admitted and rewrote, 11,974 ms | no-op after rewrite, 218 ms | 65.80 MB → 33.03 MB | 98 → 133 MB |

- **Gate.** A clean store is never read or rewritten, and a store below either bound is declined
  without touching a pack. The default admits a rewrite only at ≥ 16 MiB reclaimable and ≥ 25% of
  pack bytes.
- **Fixed cost.** A pass with nothing to reclaim costs about 190–260 ms here, regardless of store
  size. That is the package open, lease, and revision scan over all membership shards, not the thumbnail
  work.
- **Rewrite cost.** Most of the 12–15 s is commit's `F_FULLFSYNC` on each staged file (one per live
  shard pack plus the index), not the lookups. Fewer, larger packs would cut that cost.
- **Peak RSS.** Each rewrite raised the process high-water mark by 31–35 MB at both 8 MB and 32 MB of
  live payload. Streaming keeps transient memory at one record plus the index, so this constant is not
  attributed to payload size. The source of the constant is not identified. The high-water mark is
  process-wide and monotone, so the deltas are upper bounds.
- **Cancellation.** A 4,000-record churned rewrite requested to cancel 20 ms in threw
  `CancellationError` 82 ms after the request. This includes the transaction-begin step before the
  first record check, which was not decomposed.
- **Not measured.** Writer-lane stall, and bytes read and written as instrumented counters. Neither
  is instrumented, and the revision-scan cost of tracking a dirty shard set was not measured.

## Thumbnail store footprint and last-known-frame benchmark repair (2026-12-19, KRMA-1278)

Three supervised `last-known-frame` runs (`--no-trace`, 30 iterations, commit `0a79da45` plus the harness
repair below), Apple M1 Pro, macOS 27.2.1, `DSC01019.ARW` (9504×6336), viewport 1440×897 points, built-in
display. The benchmark had been unrunnable since KRMA-1073 (October 22): it synchronized on
`LibraryGridView` mount and unmount counts, but the Library layer now stays mounted behind the editor, so
the first wait never completed on a grid that had mounted during window setup, and the Edit wait never saw
an unmount. The waits now follow `navigation` mode and `libraryHandoff` state, and the benchmark prints
`LAST_KNOWN_FRAME_THUMBNAIL_STORE` (allocated bytes and file count under `Derived/Thumbnails`).

| Run | Store bytes | Store files | Cold grid hydration | Warm 30-cell grid p50 / p95 | Warm Edit p50 / p95 |
|---|---|---|---|---|---|
| 1 | 241,664 | 29 | 258.4 ms | 19.2 / 20.4 ms | 305.7 / 336.9 ms |
| 2 | 241,664 | 30 | 254.0 ms | 19.5 / 21.0 ms | 124.5 / 132.1 ms |
| 3 | 241,664 | 29 | 260.3 ms | 19.5 / 20.3 ms | 304.7 / 321.5 ms |

- **Store size:** 241,664 allocated bytes for the 30-photo library (29 generated 160×120 JPEGs plus one 9504×6336
  ARW), about 8 KiB per photo, identical across runs. Allocation is dominated by file-system block rounding
  of small pack files, so this is an upper bound for small thumbnails, not a measurement of real-library
  thumbnail sizes. Only one photo is a real RAW.
- **Regeneration cost:** a cold first visit hydrated the visible grid in 254-260 ms (16 visible cells, 30
  photos). Warm re-entry was about 20 ms.
- **Not measurable here:** growth of the store over a large real library and eviction behavior. The fixture
  is too small to set a byte budget; see the KRMA-1278 conclusion.
- **Warm Edit navigation is bimodal:** p50 was about 125 ms in run 2 and about 305 ms in runs 1 and 3. The
  cause is not attributed.
- **Criteria failures, not caused by this change:** `exact-warm-edit` admitted one preview render (expected
  zero) and `warm-edit-navigation` admitted a render on every sample (expected zero) in all three runs. Either
  the exact stored-frame path no longer serves these selections or the harness's stored frame no longer
  matches the package preview store. This needs its own investigation.

## Thumbnail decode: full-image path versus embedded preview (KRMA-1229, 2026-12-19)

`PlatformThumbnailProvider` passes `kCGImageSourceCreateThumbnailFromImageAlways`, so ImageIO decodes the
full image before scaling it. The question was whether an embedded-preview-first tier is cheaper and
equivalent enough to replace it. Method: a standalone ImageIO probe (not committed), one process per decode
so each sample starts from an empty in-process cache, three samples per cell. `always` is the current
options (`ThumbnailFromImageAlways`, `WithTransform`, max size); `embedded` is the same options without the
always flag, where ImageIO returns the embedded preview. Peak RSS is the maximum resident set size from
`/usr/bin/time -l` in a separate run. Apple M1 Pro, macOS 27.2.1. Fixtures are the five ARW and three DNG
files in the local, gitignored `realworldtest/` folder. Timings are warm-file-cache decodes.

| File | Max px | Mode | Median ms (range) | Median peak RSS | Output |
|---|---|---|---|---|---|
| DSC00324.ARW (6000×4000) | 240 | always | 206 (193–215) | 194 MB | 240×160 |
| DSC00324.ARW | 240 | embedded | 55 (51–56) | 26 MB | 240×160 |
| DSC00324.ARW | 1200 | always | 292 (233–307) | 215 MB | 1200×800 |
| DSC00324.ARW | 1200 | embedded | 73 (72–83) | 46 MB | 1200×802 |
| DSC01019.ARW (9504×6336, portrait) | 240 | always | 326 (324–448) | 416 MB | 160×240 |
| DSC01019.ARW | 240 | embedded | 62 (61–74) | 25 MB | 160×240 |
| DSC01019.ARW | 1200 | always | 414 (401–436) | 433 MB | 800×1200 |
| DSC01019.ARW | 1200 | embedded | 77 (66–79) | 43 MB | 802×1200 |
| DSC01104.ARW (9504×6336) | 240 | always | 330 (320–331) | 417 MB | 240×160 |
| DSC01104.ARW | 240 | embedded | 62 (54–68) | 26 MB | 240×160 |
| DSC01104.ARW | 1200 | always | 416 (390–417) | 461 MB | 1200×800 |
| DSC01104.ARW | 1200 | embedded | 76 (72–84) | 43 MB | 1200×802 |
| DSC01153.ARW (9504×6336, portrait) | 240 | always | 330 (322–337) | 416 MB | 160×240 |
| DSC01153.ARW | 240 | embedded | 64 (62–98) | 25 MB | 160×240 |
| DSC01153.ARW | 1200 | always | 400 (388–404) | 461 MB | 800×1200 |
| DSC01153.ARW | 1200 | embedded | 76 (74–161) | 43 MB | 802×1200 |
| DSC04513.ARW (7952×5304, portrait) | 240 | always | 265 (253–371) | 304 MB | 160×240 |
| DSC04513.ARW | 240 | embedded | 62 (56–66) | 25 MB | 160×240 |
| DSC04513.ARW | 1200 | always | 315 (289–320) | 330 MB | 800×1200 |
| DSC04513.ARW | 1200 | embedded | 81 (67–85) | 43 MB | 802×1200 |
| 20181011_181213.dng (4032×3024, portrait) | 240 | always | 279 (258–357) | 165 MB | 180×240 |
| 20181011_181213.dng | 240 | embedded | 175 (173–205) | 165 MB | 180×240 |
| 20181011_181213.dng | 1200 | always | 181 (168–186) | 192 MB | 900×1200 |
| 20181011_181213.dng | 1200 | embedded | 178 (174–190) | 192 MB | 900×1200 |
| IMG_0206.DNG (4032×3024, portrait) | 240 | always | 81 (78–124) | 39 MB | 180×240 |
| IMG_0206.DNG | 240 | embedded | 75 (74–90) | 39 MB | 180×240 |
| IMG_0206.DNG | 1200 | always | 76 (74–86) | 45 MB | 900×1200 |
| IMG_0206.DNG | 1200 | embedded | 83 (79–85) | 46 MB | 900×1200 |
| IMG_0695.DNG (4032×3024, portrait) | 240 | always | 76 (75–85) | 40 MB | 180×240 |
| IMG_0695.DNG | 240 | embedded | 74 (63–75) | 40 MB | 180×240 |
| IMG_0695.DNG | 1200 | always | 73 (70–86) | 47 MB | 900×1200 |
| IMG_0695.DNG | 1200 | embedded | 79 (71–85) | 47 MB | 900×1200 |

- **ARW:** the embedded tier decodes about 4–5× faster by median and peaks at roughly 5–17× less memory. The
  full-image decode peaks at 194–461 MB per file; the embedded tier at 25–46 MB.
- **DNG:** the two modes return identical pixels, and neither is consistently faster or smaller. The flag
  makes no difference for these files, so an embedded tier gains nothing on this sample.
- **Appearance (ARW):** both outputs were redrawn into the full-image size as 8-bit sRGB. The mean absolute
  difference per RGB channel was 1.7–10.1 levels at 240 px and 1.8–8.3 levels at 1200 px, with a mean luma
  shift of up to ±5 levels. The embedded JPEG is the camera's rendering, not Kromora's RAW develop, which is
  what the editor's canvas shows. Thumbnail pixels would change, and so would frame-store signatures.
- **Geometry (ARW):** every embedded output at 1200 px is 802 px on the long edge instead of 800 (the
  preview's own aspect ratio), so the library's 2:1 crop shifts by two pixels.
- **Orientation:** both modes returned the same orientation for every file. Portrait ARW (EXIF orientation 8)
  and portrait DNG (orientation 6) came out portrait in both.

Decision: keep the full-image decode. The embedded tier is a faster and smaller rendering with a visible
appearance and geometry change, so adopting it is a product decision and needs a pixel-epoch bump plus a
fallback for missing, too-small, or wrong-orientation previews. The comment in `Thumbnails.swift` now states
the decode path that ships.

## Maintenance lane yield, writer-lane stall, and I/O counters (KRMA-1279, 2026-12-19)

One windowless `swift test` run (debug test target, no `NSWindow`) against a package with 404 assets: 400
plain assets with no revision history and 4 assets with 25 edit revisions each, spread over all 256
membership shards. The harness was temporary and is not committed. It drove `PortablePackageMaintenanceRun`
unit by unit for the unit timings, and `PortablePackageMaintenance.enqueue` through `ImageWorkScheduler` for
the stall and cancellation numbers. Single run, dated evidence; not a release promise.

| Measurement | Result |
|---|---|
| Units per pass | 258: one quarantine sweep, 256 membership shards, one thumbnail unit |
| Unit duration, first pass | median 1.7 ms, max 1,194 ms. The max is the shard that publishes four revision compactions (20 revisions removed) |
| Uninterrupted pass, nothing to reclaim (3 runs) | 341–350 ms, median 346 ms. This is how long a waiting writer waited before the yield |
| Writer stall, import queued while the pass runs | 26.4 ms (scheduler queue wait), with one yield. The pass took 382 ms in total, and the import ran before the pass resumed |
| Cancel requested 20 ms into a pass | 7.6 ms until `CancellationError` is delivered, with no retries |
| Thumbnail rewrite, 4,000 × 8 KiB, every value replaced once (forced) | bytes read 32,768,000 (index estimate 32,768,000); bytes written 33,015,215, equal to bytes after; one unit, 1,229 ms |

- **Lane yield.** A pass yields only at a unit boundary where no package transaction is open, and only when
  another package-I/O job is queued. The pass then resumes from its cursor behind that job. A pass with no
  waiting work never yields (`testPassWithoutWaitingPackageWorkNeverYieldsTheLane`).
- **Stall bound.** The stall a waiting writer sees is now about one unit plus the job's start, not the whole
  pass. The 26 ms here includes the pass's setup and its first unit. The earlier draft of this change opened the
  package with the eager shard scan (`PortableLibraryPackage.open`), which added about 100 ms before the first
  boundary and set the stall at 118 ms and the cancel latency at 91 ms. The query-level open removes that step,
  because each revision unit already reads its own shard.
- **Not yieldable: the thumbnail rewrite.** Its replacement packs stay staged in one transaction until every
  shard is written, so it is one unit. A writer that arrives during a rewrite waits for all of it. This run
  measured 1.2 s at 4,000 records. The 2026-12-18 run recorded 12.0 s for the same 4,000-record churn, and this
  run did not isolate the difference. Treat the gap as unexplained until it is repeated on the same disk state.
- **Counters.** `bytesRead` is the live payload read from the old packs, counted per lookup. `bytesWritten` is the
  size of every staged file, packs and index, as the transaction reports it. They replace the index-derived
  estimate. The integrity re-reads inside the transaction (the staging checksum and commit verification) and the
  membership and asset-record JSON reads of the revision scan are not counted. Revision publications do not
  report bytes.
- **Not measured.** Dirty-shard or revision-cursor tracking (KRMA-1280). Peak RSS of the yielding pass. Writer
  stall under editor contention, which the scheduler already gates separately.

## Retained quad encode without per-quad buffers (KRMA-1210, 2026-12-19)

Paired, windowless Release measurement of the retained-texture quad path in `PreviewSurfaceView.Coordinator`
(`PreviewQuadPresentationBenchmark`, opt-in with `KROMORA_QUAD_BENCHMARK=1`). Each frame goes through
`commitRetainedTextureRender`, the same encoder that draws the drawable, into an offscreen `.bgra8Unorm` target. There is
no window and no presentation callback, so the figures are encode-and-commit CPU time and GPU time.

### Conditions

- **Host:** MacBook Pro (`MacBookPro18,3`), Apple M1 Pro, 16 GB, macOS 27.2.1 (26B131).
- **Toolchain:** Swift 6.4.2 (`swiftlang-6.4.2.1.9`), `swift test -c release`.
- **Base:** `agent/krma-1210` on `8e4ab3b9`. The baseline is that commit; the after-change tree adds the `setBytes`
  change, the two tests, and this section.
- **Isolation:** no window, no display capture, no concurrent Swift build or test process at the start of each series.
  The one-minute load average read 1.8–2.0 before and during the after-change series and 3.1–6.0 during the baseline
  series, so other desktop activity was present for the baseline.
- **Series:** three independent processes per build, each with 30 unmeasured warm-up frames and 600 measured frames,
  identical inputs. The baseline series ran first, then the after-change series. A first baseline series sampled device
  allocation after the wait, when the quad buffers were already released, and read 0 for the baseline. The harness was
  changed to sample before the wait and the baseline was re-run. The re-run is the paired baseline below. The first
  series gave CPU p50 0.0530–0.0538 ms, in line with the re-run.
- **Frames:** a 1600 × 1200 gradient presented once and then rendered alternately at fit and at 2× zoom into a
  1600 × 1200 target. Each frame has one quad (the detail frame; no underlay or transition). Allocation counts confirm
  this, see below.

### Results

| Measure (3 runs each; median, run range) | Baseline: two `MTLBuffer`s per quad | After: `setBytes` |
| --- | ---: | ---: |
| CPU encode + commit, p50 (ms) | 0.0549 (0.0531–0.0556) | **0.0470 (0.0460–0.0498)** |
| CPU encode + commit, p95 (ms) | 0.0642 (0.0632–0.0660) | 0.0559 (0.0535–0.0683) |
| CPU encode + commit, mean (ms) | 0.0554 (0.0540–0.0567) | 0.0482 (0.0466–0.0519) |
| GPU, p50 (ms) | 0.1437 (0.1429–0.1440) | 0.1437 (0.1436–0.1446) |
| GPU, p95 (ms) | 0.1881 (0.1879–0.1899) | 0.1892 (0.1891–0.1897) |
| `MTLBuffer` creations per quad | 2 | 0 |
| Per-quad bytes copied into the encoder | 0 (bytes copied into buffers: 64 + 56 + 56) | 176 (64 vertex + 56 vertex uniforms + 56 fragment uniforms) |
| Device allocation growth per in-flight frame (bytes, p50 and max) | 7,913,472 | 7,913,472 |

The baseline allocation count came from temporary instrumentation on the unchanged encode path, not committed:
260 `makeBuffer` calls over 130 renders (30 warm-up plus 100 measured), which is two per quad with one quad per
frame. The instrumentation was removed before the timed series. After the change the quad path has no `makeBuffer`
call, and the only remaining `makeBuffer` in `PreviewSurface.swift` is the histogram readback buffer, which is outside
this ticket.

The device allocation column does not separate the builds. The 7,680,000-byte offscreen target
(1600 × 1200 × 4) accounts for most of the 7.9 MB, and the two 64- and 56-byte buffers did not move
`MTLDevice.currentAllocatedSize` at this resolution. Bytes retained by the quad path are therefore not measurable
with this counter, and the figure is recorded only to show that the target dominates.

### Observations

- The CPU encode-and-commit p50 separates: the baseline runs were 0.0531–0.0556 ms, and the after-change runs were
  0.0460–0.0498 ms. That is roughly 8 µs (about 14%) per single-quad frame, the removed `MTLBuffer` creations.
- The p95 ranges overlap (baseline 0.0632–0.0660, after 0.0535–0.0683), so the tail is not shown to improve. The
  after-change run that reached 0.0683 is the source of the upper bound.
- GPU time is unchanged within run noise, as expected: the removed work is CPU-side allocation, and the shader and
  draw calls are identical. The change does not affect pixels; the quad geometry and uniforms are byte-identical.
- The saving scales with quads per frame (two buffer creations each). Frames with an underlay plus a detail quad
  should save more, but this series measured one quad and does not claim that.

### Decision

Retain the simpler implementation. Two buffer creations and their lifetimes per quad are gone, the vertex table is
constant, and the CPU p50 separates from the baseline across all three runs. The GPU figures show no regression.
The processing-texture and presentation-texture pool from finding 14 is not part of this result and remains separate
(KRMA-1029 declined pooling for engine output).

### Missing or not captured

- Multi-quad frames (underlay plus detail, or transition), which is where the saving should grow.
- A drawable and presentation path. This series is windowless by design; no display capture was run.
- A per-quad retained-bytes figure. `currentAllocatedSize` cannot see sub-page buffers.

### Reproducing

```sh
# Compile the Release test bundle once (a filter that matches nothing).
swift test -c release --filter NoSuchTestForCompileOnly

KROMORA_QUAD_BENCHMARK=1 KROMORA_QUAD_BENCHMARK_FRAMES=600 \
swift test -c release --skip-build --filter PreviewQuadPresentationBenchmark
```

The allocation count needs a temporary counter at the `makeBuffer` sites on the baseline tree, which is not committed.
Run the series with nothing else building, and repeat it three times to get the spread.

## Slider first-value ordering and per-tick main-actor work (KRMA-1265, 2026-12-19)

Ordering check for the first slider value, and review of the main-actor work done per slider tick before
admission. This is a source and event-ordering review, not a timing run. It makes no latency claim.

### Ordering: the first value is not lost

The ticket's hypothesis was that a press's first value could precede tracking, so `beginInteraction`
would cancel its queued debounce. Windowless event delivery through a real `NSWindow` (the `EventRig` in
`NeutralOriginSliderTests`) shows the opposite order on macOS 27.2:

| Gesture | Observed sequence of cell callbacks and actions |
| --- | --- |
| Track press, 40 to the left edge | `tracking:true`, `action` (−100), `tracking:false`, `action` (unchanged) |
| Thumb drag to +40 px | `tracking:true`, `action`, `action`, … (continuous), `tracking:false`, `action` (unchanged) |

`onEditingChanged(true)` runs before the first value is written, so that value takes the interactive path. The
trailing action after `tracking:false` writes an unchanged value and is a no-op. No lost-value fallback was added,
because no value is lost. The ordering is pinned by `testTrackPressBeginsTrackingBeforeItsFirstActionWhichCarriesThePressedValue`
and `testThumbDragBeginsTrackingBeforeItsFirstAction`. The admission side is pinned by
`PreviewCoordinatorTests/testAStationaryHoldAdmitsItsSingleValueOnceAndReleaseSettlesIt`: one interactive render
while the pointer rests, no re-admission, and one settled render on release at the same exposure.

### Per-tick work changed

Every `updateDocument` on the active photo, which is every slider tick, ran two linear scans of the library
before admission:

- `ImageCollectionPresentationModel.setPresentedCrop(_:rotation:for:)` used `items.first(where:)`.
- `AppViewModel.editedThumbnailItem(for:)` used `collection.items.first { … }`, and it is reached on each tick through
  `invalidateEditedThumbnailWork` → `markEditedThumbnailStale`.

Both now use the cached `itemIndex(for:)`, the same O(1) amortized lookup the thumbnail paths already use. Per
tick, the cost moves from O(library items) to O(1). The time saved has not been measured.

### Per-tick work reviewed and left unchanged

- **Look status** (`refreshLUTResolutionStatus`). A photo without a Look returns `.cleared` with no scan. A Look
  that is not embedded in the saved revision runs `library.allLUTs.first(matching:)`, a linear scan of the Look
  library, on each tick. Its result depends on scan state, so it cannot be skipped without a new invalidation path.
- **Persistence enqueue.** `EditPersistenceCoordinator.enqueue` replaces the pending snapshot in O(1) and starts a
  worker only when none is running. No disk I/O happens on the tick. The forced save that ends a gesture is the
  checkpoint described in `EditorDocumentCoordinator`, and it stays, including for a gesture that changed nothing.
- **Viewport planning** (`scheduleInteractivePreview`). `displayRequest` and `plan(for:)` run per value because each
  request depends on that value's document. They are not coalesced, so first feedback is unchanged.
- **Equal-value `@Observable` writes do not notify.** A guard on `AutoLookStatusState.setLUTResolutionStatus` was
  tried and removed. With the guard removed, a test that expected no notification on a repeated `nil` write still
  passed, so the guard changed nothing observable.

### Not run

- **Paired windowless Release A/B** (`LiveEditReleaseReplayTests`). That harness drives `RenderEngine.makeCIImage` and
  does not reach the main-actor `updateDocument` path changed here. `realworldtest/` holds no RAW fixture, so the
  masked RAW with a Look comparison could not run either. No p95, first-frame, or action-to-admission figure is
  reported.
- **Supervised display capture.** Release-time evidence only, not part of this change.

### Gates

- `scripts/test-affected.sh`: six suites, 141 tests, exit 0.
- `scripts/ci-tests.sh fast`: 2,546 tests, exit 0, about six minutes.
- `scripts/ci-tests.sh serial` was not run. The change touches no render, Core Image, Metal, or AppKit code. The only
  AppKit-side edit is test code.

## Draw-first histogram sampling and minified-only mip generation (KRMA-1267, 2026-12-20)

Paired, windowless Release measurement of the work the presenter queues ahead of a drawable. Each frame is an
engine-completed texture from `RenderEngine.makeCIImage`. `PreviewSurface.present` adopts it, the draw path
(`commitRetainedTextureRender`) draws it, and the histogram sample is encoded after that draw. Opt-in with
`KROMORA_HISTOGRAM_BENCHMARK=1`, in `PreviewHistogramPresentationBenchmark`. There is no window and no display capture,
so the figures are CPU encode time and GPU time. They are not drawable latency.

### Conditions

- **Host:** MacBook Pro (`MacBookPro18,3`), Apple M1 Pro, 16 GB, macOS 27.2.1 (26B131).
- **Toolchain:** Swift 6.4.2 (`swiftlang-6.4.2.1.9`), `swift test -c release`.
- **Base:** `0298d967`, the commit before KRMA-1267. It includes KRMA-1210 and KRMA-1265. It queues the mip blit and the
  histogram sample inside `present`.
- **Candidate:** the KRMA-1267 branch. Draw-first sampling and minified-only mip generation are in `96c6cc39`. The
  rework adds one guard in the sample encode for the test-only failure counter, plus tests and this benchmark. It changes
  no draw code.
- **Baseline hooks:** the same benchmark file was compiled into the base tree, with two inert hooks so it builds there:
  `displayViewInWindowOverride` and an empty `encodeDeferredPresentationHistogramSample()`. Base production code never reads
  them, so the base still samples inside `present`.
- **Series:** five independent processes per build, interleaved base, candidate, base, candidate, and so on. Each process
  runs two sources and two destinations, with 30 cold presents and 400 warm presents per destination. Inputs are identical
  across builds: an 8-value exposure ramp, rendered once before timing. The sources are a generated 4032 × 3024 JPEG
  gradient and the first RAW by name in `realworldtest/` (a DNG), with a gradient-masked local exposure. The run used
  `KROMORA_RAW_FIXTURE_DIR` to point at `realworldtest/`.
- **Destinations:** 1200 × 900, 1:1 with the engine frame, so the mip chain is not read. 600 × 450, minified 2×, so the
  mip chain is read.
- **Load:** not isolated. Other desktop processes ran throughout, including `mediaanalysisd`, `duetexpertd`,
  `corespotlightd`, `WindowServer`, and Arvo's thumbnail extension. The one-minute load average was 4.3 at the start of
  run 1, rose to 15–20 during runs 2–3, and reached 33–37 during runs 4–5. The pre-draw separation holds in every run,
  including the loaded ones. The cycle figures are the noisier of the two.

### Results

Warm phase, median of five runs, with the min–max range in parentheses. Times are milliseconds per frame.

| Source, destination | Pre-draw p50: base | Pre-draw p50: candidate | Cycle p50: base | Cycle p50: candidate | Draw GPU p50: base | Draw GPU p50: candidate |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| JPEG, 1200 × 900 | 4.611 (4.562–5.025) | **0.041** (0.025–0.070) | 5.248 (5.234–5.828) | **4.833** (4.604–5.527) | 0.103 (0.100–0.111) | 0.102 (0.098–0.115) |
| JPEG, 600 × 450 (minified) | 4.871 (4.581–4.929) | **0.051** (0.026–0.060) | 5.448 (5.184–5.566) | **5.162** (4.773–5.218) | 0.057 (0.054–0.065) | 0.194 (0.189–0.212) |
| RAW masked, 1200 × 900 | 4.648 (4.388–5.151) | **0.032** (0.027–0.056) | 5.341 (5.032–6.022) | **4.607** (4.573–4.947) | 0.095 (0.092–0.103) | 0.103 (0.103–0.104) |
| RAW masked, 600 × 450 (minified) | 4.440 (4.411–11.270) | **0.036** (0.027–0.054) | 5.012 (4.975–13.056) | **4.766** (4.655–5.080) | 0.054 (0.052–0.063) | 0.149 (0.144–0.155) |

Cold phase (first 30 presents) has the same shape. Pre-draw p50 is 4.4–4.9 ms in the base and 0.03–0.05 ms in the
candidate. Cycle p50 is 5.1–5.6 ms in the base and 4.7–4.9 ms in the candidate, with outliers under load as high as
10.8 ms.

Candidate-only components, warm phase medians: post-draw sample CPU encode 0.10–0.27 ms (the base encodes the same sample
inside `present`, where it is counted in present CPU of 0.12–0.27 ms). Draw CPU 0.06–0.13 ms, against 0.05–0.10 ms in the
base.

### Observations

- **The targeted pre-draw cost is removed.** Base pre-draw work is 4.4–5.2 ms per adopted frame in every run and cell. The
  candidate's is 0.03–0.07 ms. A single diagnostic run in Release, not part of the series, put the candidate's post-draw
  drain at about 4.4 ms and its draw wait at about 0.001 ms. So the work that moved out of the pre-draw path is almost all
  the histogram sample's GPU time, about 4.4 ms per adopted 1200 × 900 frame on this host. The mip blit was not timed on its
  own.
- **The cycle does not regress.** Cycle p50 (present through completion of the draw and its sample) is lower in the
  candidate in all eight warm and cold cells. The warm medians are 0.2–0.7 ms lower. The run ranges overlap in the 600 × 450
  cells, so the cycle gain is modest. The pre-draw gain is the decisive figure.
- **Minified draws pay for lazy mip generation in the draw.** Draw GPU rises by about 0.09–0.15 ms at 600 × 450, because the
  candidate generates the chain for each newly minified texture before the render encoder opens. The base generated it at
  adoption for every frame. This is the cost the ticket accepted for skipping 1:1 and magnified mip work. It is far smaller
  than the pre-draw cost removed, and 1:1 draw GPU is unchanged (0.10 ms in both builds).
- **The sample still runs when Info is hidden.** The sample is encoded for every adopted frame, whether or not the inspector
  is open. On this host that is about 4.4 ms of GPU per 1200 × 900 frame. Gating the sample on inspector visibility, or
  lowering its cost, would remove it, but that changes when the chart is computed. It is not changed here.
- **Sampling cadence is bounded by draws.** A deferred sample is kept only for the newest publication and is encoded once,
  after that revision's draw. A superseded publication never gets a sample. No timer or throttle is involved.

### Decision

Keep draw-first sampling and minified-only mip generation, as committed in `96c6cc39`. The pre-draw queue work the presenter
places ahead of the drawable falls by about 99 percent in every run and cell on this host, from 4.4–5.2 ms to 0.03–0.07 ms.
Cycle medians are lower in all eight cells. Minified draws take about 0.1 ms more draw GPU, which is well below the cost
removed. No change to the production code followed from this measurement.

### Missing or not captured

- Drawable and presentation latency. This series has no window. Visible latency claims wait for supervised release
  qualification.
- Pixel-level equality of the two builds' minified output. Mip-level reads are covered by
  `PreviewSurfaceTests.testMinifiedDrawOfAnEngineFrameReadsBuiltMipLevels` and the 4× minified check. This benchmark does not
  compare pixels across builds.
- Multi-quad frames (underlay plus detail or transition), the copy path for non-engine frames, and Info-open latency.
- Settle and memory deltas across a long live-edit session. The candidate keeps strong references to mip-generated textures
  for the current stack only.
- Overlap of draws, readbacks, and navigation beyond revision supersession. The rework covers the sample-failure path and
  the settled-refresh and hidden/live-Info consumers. It does not cover every overlap.

## Zoomed RAW Exposure decode area and ceiling candidate (KRMA-1264, 2026-12-20)

Supersedes the 2026-12-19 record. That record sized its interactive boxes in landscape, but the engine
budgets against the EXIF display extent. For the portrait-tagged ARWs its "36 MP" row decoded 16 MP and
its "16 MP" row decoded about 7 MP. The harness uses display-oriented boxes and reads the decoder's actual
output extent from a fresh `CIRAWFilter` at the case's scale factor. For every row below, that extent
matches the requested area (`decoderMP`).

Setup: windowless `swift test -c release` on an M1 Pro, macOS 27.2.1, Xcode 27.2, Swift 6.4.2. Three
separate processes ran on the same machine with identical inputs. Each ran
`RAWExposureRoutingBenchmark/testPrintZoomedExposureROIDecodeCost` against the local `realworldtest` folder
(8 RAWs plus the JPEG control) with `KROMORA_RAW_FIXTURE_DIR` set. `Sources/` matches f98b7a16. The harness
gained the cold column in the commit that records this section.

- **Cold**: a fresh `RenderEngine`'s first `makeCIImage`, including filter construction and the first decode.
  It is reported on its own.
- **Warm**: 24 distinct steps after the cold render. `ceiling36`, `box16` and `hue36-roi` render at
  `interactive`; the `preview36` rows render at `preview`. p50 and p95 come from these 24 ticks.
- **Cells** show the range across the three processes. Develop and final are per-process p50s of the stage
  split. Skips is `materializationBudgetSkips` per process.
- Times are CPU-side wall time including awaited GPU completion. None of these is a display-bound or
  visible-latency claim.

Case definitions:

- `ceiling36`: interactive, display-oriented native box, so the 36 MP shipping ceiling binds. 24 MP sources
  decode their full frame.
- `box16`: interactive, box sized to 16 MP in display orientation.
- `hue36-roi`: interactive ceiling box with a fixed-development RGB Hue ramp (decoder output reused).
- `preview36-roi` and `preview36-full`: settled `.preview` box of 36 MP, with and without the ROI.

### Three-process results

| Input | Case | Decoder MP | Cold ms | Warm p50 ms | Warm p95 ms | Develop p50 ms | Final p50 ms | Skips |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| DSC01153 ARW (60 MP, portrait) | ceiling36 | 36.0 | 220–222 | 4.5–4.7 | 6.1–6.5 | 0.8–0.9 | 2.9–3.1 | 25 |
| DSC01153 ARW (60 MP, portrait) | box16 | 16.0 | 427–432 | 13.9–14.5 | 15.8–16.7 | 11.8–12.2 | 1.3 | 0 |
| DSC01153 ARW (60 MP, portrait) | preview36-roi | 36.0 | 214–227 | 133.2–136.6 | 137.1–143.3 | 74.0–74.5 | 56.6–59.4 | 25 |
| DSC01153 ARW (60 MP, portrait) | preview36-full | 36.0 | 519–596 | 454.2–462.3 | 469.8–484.9 | 85.1–86.4 | 364.8–373.7 | 25 |
| DSC01153 ARW (60 MP, portrait) | hue36-roi | 36.0 | 162–172 | 5.7–6.3 | 7.7–8.0 | 0.5–0.6 | 1.4–1.5 | 25 |
| DSC01019 ARW (60 MP, portrait) | ceiling36 | 36.0 | 213–215 | 4.4–4.8 | 5.5–6.6 | 0.8–0.9 | 2.9–3.0 | 25 |
| DSC01019 ARW (60 MP, portrait) | box16 | 16.0 | 424–500 | 14.6–15.6 | 16.8–25.3 | 11.9–13.2 | 1.4–1.6 | 0 |
| DSC01019 ARW (60 MP, portrait) | preview36-roi | 36.0 | 208–220 | 131.9–136.9 | 138.3–142.8 | n/a | n/a | n/a |
| DSC01019 ARW (60 MP, portrait) | preview36-full | 36.0 | 662–683 | 430.9–442.1 | 449.7–456.7 | 76.0–77.8 | 351.7–361.0 | 25 |
| DSC01019 ARW (60 MP, portrait) | hue36-roi | 36.0 | 154–165 | 5.5 | 5.9–7.0 | 0.5 | 1.4 | 25 |
| DSC01104 ARW (60 MP, landscape) | ceiling36 | 36.0 | 206–216 | 4.6–4.7 | 5.7–6.2 | 0.9 | 3.0–3.1 | 25 |
| DSC01104 ARW (60 MP, landscape) | box16 | 16.0 | 432–440 | 14.0–14.8 | 15.9–16.9 | 11.9–12.3 | 1.3–1.5 | 0 |
| DSC01104 ARW (60 MP, landscape) | preview36-roi | 36.0 | 210–226 | 132.1–133.4 | 136.8–139.0 | 73.6–73.8 | 55.1–56.6 | 25 |
| DSC01104 ARW (60 MP, landscape) | preview36-full | 36.0 | 525–594 | 456.5–466.5 | 468.5–481.3 | 78.7–85.9 | 373.2–380.3 | 25 |
| DSC01104 ARW (60 MP, landscape) | hue36-roi | 36.0 | 159–164 | 5.6–7.1 | 6.3–11.2 | 0.5–0.7 | 1.3–1.7 | 25 |
| DSC04513 ARW (42 MP) | ceiling36 | 36.0 | 261–268 | 4.3–4.7 | 6.2–7.2 | 0.7–0.8 | 2.9–3.1 | 25 |
| DSC04513 ARW (42 MP) | box16 | 16.0 | 411–416 | 12.5–13.0 | 14.5–14.6 | 10.2–10.7 | 1.3–1.5 | 0 |
| DSC04513 ARW (42 MP) | preview36-roi | 36.0 | 257–263 | 154.8–157.1 | 159.1–163.1 | 99.6–100.5 | 51.9–54.9 | 25 |
| DSC04513 ARW (42 MP) | preview36-full | 36.0 | 504–534 | 392.3–401.5 | 399.8–427.7 | 106.8–107.5 | 281.1–289.0 | 25 |
| DSC04513 ARW (42 MP) | hue36-roi | 36.0 | 178–180 | 5.6–5.7 | 6.0–7.9 | 0.5 | 1.3–1.4 | 25 |
| DSC00324 ARW (24 MP) | ceiling36 | 24.0 | 209–210 | 4.0–4.2 | 4.7–4.9 | 0.8–0.9 | 2.5 | 25 |
| DSC00324 ARW (24 MP) | box16 | 16.0 | 336–364 | 14.0–15.4 | 16.1–18.9 | 11.7–12.7 | 1.4–1.7 | 0 |
| DSC00324 ARW (24 MP) | preview36-roi | 24.0 | 210–216 | 123.7–127.8 | 129.6–133.1 | 84.1–85.0 | 37.6–40.6 | 25 |
| DSC00324 ARW (24 MP) | preview36-full | 24.0 | 376–445 | 272.7–295.3 | 277.0–304.4 | 84.4–85.5 | 184.0–206.7 | 25 |
| DSC00324 ARW (24 MP) | hue36-roi | 24.0 | 137–149 | 4.7–5.0 | 5.1–6.5 | 0.5 | 1.0–1.1 | 25 |
| IMG_0206 DNG (12.2 MP) | ceiling36 | 12.2 | 277–280 | 8.2–8.3 | 8.9–9.3 | 6.4–6.5 | 1.1 | 0 |
| IMG_0206 DNG (12.2 MP) | box16 | 12.2 | 255–262 | 8.3 | 8.8–8.9 | 6.4–6.5 | 1.1 | 0 |
| IMG_0206 DNG (12.2 MP) | preview36-roi | 12.2 | 252–256 | 176.2–178.8 | 180.6–181.9 | 172.8–175.5 | 1.8–2.4 | 0 |
| IMG_0206 DNG (12.2 MP) | preview36-full | 12.2 | 261–262 | 182.9–183.3 | 186.4–190.8 | 174.4–174.8 | 7.2–7.7 | 0 |
| IMG_0206 DNG (12.2 MP) | hue36-roi | 12.2 | 207–215 | 2.5–2.6 | 3.8–4.5 | 0.2 | 0.7 | 0 |
| IMG_0695 DNG (12.2 MP) | ceiling36 | 12.2 | 286–298 | 8.0–9.5 | 9.4–13.5 | 6.2–6.9 | 1.0–1.4 | 0 |
| IMG_0695 DNG (12.2 MP) | box16 | 12.2 | 284–292 | 7.8–8.2 | 10.1–10.3 | 6.0–6.3 | 1.0–1.1 | 0 |
| IMG_0695 DNG (12.2 MP) | preview36-roi | 12.2 | 287–290 | 212.5–212.9 | 216.0–219.2 | 209.2–209.8 | 1.9 (n=2) | 0 (n=2) |
| IMG_0695 DNG (12.2 MP) | preview36-full | 12.2 | 289–295 | 217.0–218.3 | 223.0–227.1 | 209.1–209.9 | 6.8–7.2 | 0 |
| IMG_0695 DNG (12.2 MP) | hue36-roi | 12.2 | 241–247 | 2.5–2.6 | 3.7–4.6 | 0.2 | 0.7 | 0 |
| 20181011 DNG (12.2 MP) | ceiling36 | 12.2 | 148–156 | 10.5–10.7 | 12.1–12.8 | 8.5–8.7 | 1.2–1.3 | 0 |
| 20181011 DNG (12.2 MP) | box16 | 12.2 | 139–152 | 9.4–10.9 | 11.4–12.5 | 7.7–8.8 | 1.0–1.3 | 0 |
| 20181011 DNG (12.2 MP) | preview36-roi | 12.2 | 141–154 | 90.0–95.1 | 91.8–101.9 | 84.3–89.6 | 4.1–4.9 | 0 |
| 20181011 DNG (12.2 MP) | preview36-full | 12.2 | 150–159 | 95.5–100.3 | 99.3–111.4 | 85.0–88.7 | 8.7–10.0 | 0 |
| 20181011 DNG (12.2 MP) | hue36-roi | 12.2 | 115–128 | 2.6 | 3.5–4.6 | 0.2 | 0.7 | 0 |
| DSC00366 JPEG control (24 MP) | ceiling36 | 24.0 | 44–45 | 3.5–3.7 | 4.9–5.7 | 0.1 | 1.1–1.2 | 0 |
| DSC00366 JPEG control (24 MP) | box16 | 16.0 | 194–195 | 2.7–3.3 | 4.2–5.3 | 0.1 | 0.9–1.0 | 0 |
| DSC00366 JPEG control (24 MP) | preview36-roi | 24.0 | 31–32 | 4.1–4.9 | 5.3–7.3 | 0.1 | 1.6–1.8 | 0 |
| DSC00366 JPEG control (24 MP) | preview36-full | 24.0 | 38–42 | 14.2–16.5 | 18.6–19.5 | 0.1 | 13.0–15.2 | 25 |
| DSC00366 JPEG control (24 MP) | hue36-roi | 24.0 | 30–38 | 3.9–4.2 | 5.0–5.8 | 0.1 | 1.1–1.2 | 0 |

Redirected stdout split some rows at the same byte offset in every run. DSC01019 `preview36-roi` lost its
develop, final and skip fields in all three processes. IMG_0695 `preview36-roi` lost its final and skip
fields in one process, so those cells show `n=2`. Cold and warm p50/p95 survived for both rows. The lost
fields are not recoverable from the logs. The sibling 36 MP rows give the stage split.

### Baseline variation

Baseline variation here is the range of one row across the three processes. Against that range:

- **Lazy ARW ceiling against materialized 16 MP box.** Warm p50 does not overlap on any of the five ARWs:
  `ceiling36` 4.0–4.8 ms against `box16` 12.5–15.6 ms. Cold does not overlap either: 206–268 ms against
  336–500 ms. A lower ceiling is slower beyond run-to-run variation.
- **Settled ROI against full frame.** On the ARWs, `preview36-roi` p50 is 124–157 ms against 273–466 ms for
  `preview36-full`. Not overlapping.
- **12.2 MP DNGs.** `ceiling36` and `box16` decode the same area under both labels, so they should match.
  They overlap within the spread; IMG_0695 `ceiling36` alone spans 8.0–9.5 ms. Treat about ±1.5 ms on a
  12 MP warm p50 as noise.
- **JPEG control.** `box16` (2.7–3.3 ms) sits just below `ceiling36` (3.5–3.7 ms). The gap is small and is
  not a basis for any decision.
- **Hue control.** Warm p50 is 4.7–7.1 ms on the ARWs, against a `ceiling36` floor of 4.0–4.8 ms. The
  interactive floor is about 3–7 ms regardless of decoder routing.
- **24 MP against 36 MP lazy rows.** The `ceiling36` medians are 0.2–0.5 ms apart, close to the spread.
  Intermediate ceilings between 16.7 MP and 36 MP were not measured directly.

### Accounting

- **Decoder, materialization and final are not fully separable.** On materialized paths `develop` covers
  graph construction, decoder output and GPU materialization. `final` covers composition, the texture render
  and GPU completion (`commitAndWaitForCompletion`). On lazy paths the decoder work for the demanded region
  lands in `final`. Decoder-only cost is therefore not separated from final, and decoder cannot be split
  from materialization on the materialized path. An engine-side probe would separate them. This record does
  not add one.
- **Admission, not decode area alone, sets the cost cliff.** The developed-source budget is 256 MiB at
  16 B/px, so sources up to 16.7 MP are materialized and larger ones stay lazy. Each render that exceeds the
  budget refuses admission and is counted once in `materializationBudgetSkips`. That is 25 per process on the
  ARW `ceiling36` rows: one refusal for each of the 25 renders (cold plus 24 ticks). The 16 MP box is
  admitted, so its count is 0.
- **The earlier zero is explained.** The 2026-12-20 04:02 handoff reported `materializationBudgetSkips=0` for
  its "36 MP" row. That row decoded about 16 MP because of the landscape-box sizing bug. A 16 MP decode is
  admitted, so zero skips is correct for that row, and the corrected 36 MP rows show 25.
- **The ROI does not change decoder admission.** The RAW decoder path here returns the full frame. On the
  ARWs both `preview36` rows refuse admission 25 times. Develop is 74–100 ms with the ROI and 76–108 ms
  without it, but final is 38–59 ms with the ROI against 184–380 ms full-frame. The ROI reduces only the
  final stage.
- **The JPEG control differs.** Its ROI-cropped preview is admitted (0 skips), and its full 24 MP preview
  refuses (25 skips). The standard-image source is cropped before admission. The RAW path has no region
  input, so admission sees the full decoded frame.
- **Hue rows** admit the ROI-cropped RGB prefix (`materializations=25` in the harness output), while the full
  ARW decoder frame still refuses admission 25 times.

### Decision

No production change. The 36 MP interactive ceiling stays.

- Lowering the ceiling to 16 MP moves ARW sources of 24–60 MP from the lazy path (warm p50 4.0–4.8 ms) to
  the materialized path (12.5–15.6 ms). That is a regression beyond the spread, not a gain.
- A ceiling between 16.7 MP and 36 MP stays lazy. Intermediate values were not measured.
- Visual-quality review (matched crops, bright Look and feathered-edge checks, mask replay, release jumps)
  was not run. The ticket applies those checks to a candidate that would ship. This candidate fails on cost
  first, so no quality evidence was built for it.
- A future candidate must change admission (a materialization budget above 16.7 MP, or a decoder-side region
  path) and must carry its own crop, mask and release-jump evidence.

### Not run or not captured

- Matched inspection-zoom crops at fit, 100% and a small ROI, including a bright Look and a feathered mask
  edge. Not run, because no candidate ships.
- Mask replay (none, gradient, semantic, mixed), settled-versus-interactive release-jump replay, and EV ramps
  on linear DNG. Not run, for the same reason.
- Decoder-only timing separated from materialization and final on the lazy path. Needs an engine probe.
- DSC01019 `preview36-roi` develop, final, footprint and skips, and IMG_0695 `preview36-roi` final and skips
  in one process. Clipped in the logs (see above).
- No regression test was added. The existing RAW routing and benchmark suites cover the harness and pass.

### Verification

- Release: `RAWExposureRoutingBenchmark/testPrintZoomedExposureROIDecodeCost` passed in three separate processes.
  Each printed all 45 rows (9 inputs by 5 cases), with the two clipped rows noted above.
- Debug, with the fixture folder set: `scripts/test-affected.sh RAWExposureRoutingBenchmark
  RAWExposureRoutingRenderTests CropROITests`. 37 tests executed, 0 failures, 0 skipped. Debug timings are not
  recorded.
- No `Sources/` change.

### Reproducing

```sh
# Compile the Release test bundle once (a filter that matches nothing), then run each build's bundle.
swift test -c release --filter NoSuchTestForCompileOnly

KROMORA_HISTOGRAM_BENCHMARK=1 KROMORA_HISTOGRAM_BENCHMARK_FRAMES=400 \
KROMORA_RAW_FIXTURE_DIR=<folder with one RAW> \
swift test -c release --skip-build --filter PreviewHistogramPresentationBenchmark
```

The base tree needs the two inert hooks listed under Conditions, which are not committed. Run with nothing else building,
and alternate the two builds to get the spread. Keep the output outside the repository.

### Test coverage added with this entry

These tests check behavior, not timing.

- `PreviewSurfaceTests.testSettledPublicationRefreshesTheChartAtItsOwnDraw`: an interactive frame is sampled at its own
  draw. A settled frame published before the next draw has its sample encoded at its own draw, and its chart shows the
  settled frame.
- `PreviewSurfaceTests.testDrawnFrameSampleReachesLiveInfoAndIsRetainedWhileInfoIsHidden`: the sample is delivered to a live
  consumer after the draw, and it is retained on the surface with no consumer attached.
- `PreviewSurfaceTests.testHistogramSampleAllocationFailureKeepsTheAdoptedFrameAndRetrySucceeds`: an injected sample failure
  reports `.failed` without dropping the adopted texture, which still draws. The retry then succeeds.
- `PreviewAdmissionCoordinatorTests.testSampleArrivingWhileInspectorIsHiddenPublishesOnOpenWithoutResampling`: a sample that
  arrives while the inspector is hidden publishes nothing. Opening the inspector publishes it from the retained sample, with no
  new sample requested.

## Moving interactive grade and post-local prefixes composed lazily (KRMA-1263, 2026-12-20)

### Conditions

- Revision: `742e398f` plus the KRMA-1263 working-tree change. Baseline and candidate were one Release binary (`swift test -c release`) with an env toggle that made the moved-key rule return "eager" (the pre-change path). The toggle was removed before commit. Both arms were paired and alternated, three pairs, same process per run, Apple Silicon, windowless, Release.
- Replay: `LiveEditReleaseReplayTests`, JPEG 4032×3024, HEIC 4032×3024, and generated portrait JPEG 1600×1066. Fit and zoom100. Controls: Exposure, Mixer Hue, Texture ±, local Exposure. Masks: none, gradient, mixed, semantic (generated portrait source only). Camera RAW and linear DNG were not run because no local fixtures exist; the replay reported them missing.
- `cpuMS` is the engine's `makeCIImage` time per value, `gpuMS` is the final-texture command buffer. Numbers are medians across the three pairs of each run's p50 or p95.
- Not run: display capture, the supervised release qualification, and the `fast` lane.

### Results (warm pass)

| Case | Prefix submissions per value, eager→lazy | cpu p50 ms, eager→lazy | cpu p95 ms, eager→lazy |
| --- | ---: | ---: | ---: |
| JPEG 4032 Exposure, fit | 1→0 | 3.15→2.31 | 3.50→2.58 |
| JPEG 4032 Exposure, zoom100 | 1→0 | 3.28→2.34 | 3.76→2.56 |
| JPEG 4032 Hue, zoom100 | 1→0 | 3.52→2.52 | 3.98→2.71 |
| HEIC 4032 Texture up, fit | 1→0 | 3.48→2.37 | 3.90→2.85 |
| HEIC 4032 Exposure, zoom100 | 1→0 | 2.75→1.85 | 3.51→2.07 |
| JPEG 1600 portrait, global Exposure with semantic or mixed local layers | 2→1 | 108.1→107.2 | 112.8→110.1 |
| JPEG 4032 Exposure over a gradient layer (branched grade) | 1→1 | 3.74→3.76 | 4.16→4.31 |
| Local-only Exposure, gradient mask | 0→0 | 2.6→2.6 | 2.9→3.0 |

- Warm global-grade p50 is lower in each of the three pairs. For JPEG 4032 Exposure, eager runs were 3.01/3.15/3.18 ms and lazy runs 2.31/2.32/2.31 ms.
- Cold pass: no change in p50 beyond run spread, since development dominates. The cold p95 for JPEG 4032 Exposure was 43–45 ms in both arms.
- Local-only HEIC Exposure varied in lazy runs (2.2–3.6 ms p50) against eager (2.3–2.7 ms). The code path is identical there, since the grade is a cache hit and no post-local prefix is built, so treat this as noise.
- Peak footprint deltas are sampled per value and are noisy. One consistent pattern: on the warm 1600-px portrait JPEG cases with a textured or semantic layer, the lazy peak was about 5 MB higher in each pair (for example 12.8 vs 7.7 MB). The cold-pass footprint was generally lower. I did not run a control to resolve the warm increase.

### Completion and byte accounting

Per changed interactive value on a non-branched grade, a 4032×3024 frame has one completed grade texture of RGBA16Float, about 1.5 MP × 8 bytes ≈ 12 MB, before reads. That write, its command-buffer commit and its wait are gone. The final RGBA8 preview texture is unchanged. Post-local writes are not changed: the re-verification below reverted their lazy composition after it slowed semantic and mixed stacks. A visible local layer still completes the grade, because its blend reads that grade twice. The `exposure/gradient` row confirms that path is unchanged.

### Correctness

- Equal-scale interactive pixels, lazy against completed, on a 96×64 gradient with Exposure and contrast: maximum difference 1 (of 255) per channel. Test tolerance is 1. Settled `.preview` output after a run of moved interactive ticks matches a fresh settled render within tolerance 1.
- The branched `exposure/gradient` row moved 4.16→4.31 ms at p95 with no change in its code path, so treat it as noise. It is reported rather than hidden.
- Stable repeated keys still hit the processing-prefix cache. Settled, canonical, thumbnail and export renders never take the lazy path, since only `.interactive` requests are eligible.

### Decision

Superseded by the re-verification below, which reverts the post-local part and leaves the grade and the memory and tail questions open. Kept. Global Exposure, Hue and Texture on the non-branched path lose one prefix submission and about 0.6–1.0 ms warm p50 across three repeated pairs. Masked and local controls are unchanged. Open items: the warm peak-footprint increase on the 1600-px textured or semantic case, and no RAW or semantic-mask replay. The semantic post-local path needs a supervised replay with subject fixtures before release qualification.

### Reproducing

```
KROMORA_LIVE_EDIT_REPLAY=1 KROMORA_LIVE_EDIT_REPLAY_OUTPUT=<path outside the repo>.json \
  swift test -c release --filter LiveEditReleaseReplayTests
```

Compare the lazy path against the eager path by building a binary whose moved-key decision in `processingPrefix` returns `false`. The re-verification below used a temporary environment switch in one binary and did not commit it.

### Re-verification (2026-12-20)

This re-verification answers the open items from the verification blocker. It changes two things, and both are narrower than the earlier candidate:

- **Movement is tracked per photo and only by decisions.** The ledger (`InteractivePrefixMovementLedger`) keys the last grade key by photo, so another photo's requests cannot hide a move. A request that joins an in-flight prefix or hits the cache does not record a key, so shared-flight requests cannot change later decisions. Regressions: `testMovedInteractiveGradeIsDetectedAcrossAlternatingSources`, `testOverlappingSameKeyRequestDoesNotChangeLaterMovementDecisions`, and `InteractivePrefixMovementLedgerTests`.
- **Only the grade is composed lazily.** The post-local path is reverted to completion. The paired data below shows that its lazy composition slows semantic and mixed local stacks, and the grade path is identical in both arms on those rows, so the post-local change is the only cause.

**Conditions.** Same Apple Silicon host, windowless `swift test -c release`, `LiveEditReleaseReplayTests`. The baseline arm (every moved key completed, as before KRMA-1263) and the candidate ran in one Release binary, selected by a temporary environment switch that was removed before commit. The arms were alternated across three pairs (eager→lazy, lazy→eager, eager→lazy), each run a separate process, after a discarded warm-up run. The candidate measured below had both grade and post-local composed lazily. The reverted post-local path was not re-timed; it is the pre-change path.

**Fixtures.** Generated JPEG 4032×3024 and HEIC 4032×3024, the committed portrait JPEG 1600×1066 (semantic), and two local RAW files: a DNG 4032×3024 (marked subjectless, so its semantic cases were skipped) and an ARW 6000×4000. The RAW files come from the gitignored local fixture folder through `KROMORA_RAW_FIXTURE_DIR`; their paths are not recorded. The matrix is 18 cases × fit and zoom100 × cold and warm × 12 values, 276 rows per run. Controls added to the harness: grain-only, plain decoder Exposure (RAW develop exposure), a deep stack (four gradient layers), and semantic Hue and ±Texture.

**Harness anomaly.** Eager pair 1 recorded one failed frame (ARW zoom100 `textureDown/semantic`, warm). No other run did. It was not investigated.

**Targeted rows: grade composed lazily (warm pass, median of 3 pairs; ms).** Prefix submissions per value went from 1 to 0 in every pair. `cpu` is `makeCIImage`; `total` adds the final render.

| Fixture, view, case | submissions | cpu p50 eager→lazy | total p50 eager→lazy |
| --- | ---: | ---: | ---: |
| JPEG 4032, fit, Exposure | 1→0 | 2.86→2.25 | 3.20→2.65 |
| JPEG 4032, zoom100, Exposure | 1→0 | 3.62→2.52 | 4.07→2.96 |
| JPEG 4032, zoom100, Texture − | 1→0 | 4.94→2.76 | 5.34→3.19 |
| HEIC 4032, fit, Exposure | 1→0 | 2.94→1.82 | 3.39→2.24 |
| HEIC 4032, zoom100, Exposure | 1→0 | 3.78→2.56 | 4.29→3.01 |
| Portrait 1600, fit, Exposure | 1→0 | 2.79→1.98 | 3.12→2.32 |
| ARW 6000, fit, Hue | 1→0 | 2.49→1.70 | 2.81→2.02 |
| DNG 4032, zoom100, Texture + | 1→0 | 4.38→2.82 | — |

The final render changes by a median of +0.01 ms across the rows that lost a submission (range −0.08 to +0.08 ms). The cpu gain is therefore the total gain. On every row in the table except portrait fit Exposure, the cpu ranges of the two arms do not overlap; portrait fit Exposure touches (eager 2.78–2.91, lazy 1.92–2.88).

**Semantic and mixed local stacks: post-local lazy regressed, now reverted.** These are the only rows where the post-local path acts (its one submission per value is removed by the lazy composition), and they got slower end to end. Total p50, eager→lazy: portrait zoom100 Local Exposure/mixed 120.8→123.8 ms (pair ranges 119.3–121.5 and 122.1–123.3, not overlapping); ARW fit Local Exposure/mixed 109.2→112.2 ms (108.7–109.6 and 111.1–112.2, not overlapping); ARW zoom100 Exposure/mixed 320.3→332.3 ms (318.0–322.9 and 316.4–331.8). Local Exposure over a gradient, which has no post-local prefix, is unchanged at 0→0.

**Controls.** Grain-only (0→0), local-only Exposure over a gradient (0→0), and the deep stack (Exposure, four gradient layers, 1→1, branched grade still completed) show no change beyond run spread. Plain decoder Exposure on JPEG and portrait has no prefix submissions and no change beyond spread. On HEIC, decoder Exposure redevelops each value (median 225→319 ms, pair ranges 222–357 and 235–364, overlapping). It has no prefix path, so the change is not attributed to this work, but it was not re-measured. Exposure on RAW (DNG and ARW) stays at 1→1 per value. The RAW interactive output is completed by the decoder session (`developedSource` → `materializedPrefixImage`), a separate one-use write outside the grade and post-local scope. It is a follow-up candidate, not part of this change.

**Tail (warm p95 is effectively the 12th value).** On several fit rows, lazy p95 is higher than eager: JPEG 4032 Exposure 3.97→7.82 ms, HEIC Exposure 4.25→7.43 ms, JPEG Hue 3.63→7.88 ms, portrait Exposure 3.44→7.24 ms. The per-pair maxima show one frame of 7–10 ms in two of three lazy pairs on each of these rows, though not always the same pair (HEIC fit Exposure lazy 7.43, 9.65, 2.63 ms against eager 4.56, 4.25, 3.17 ms; portrait fit Exposure lazy 3.95, 7.34, 7.24 ms against eager 4.25, 3.44, 3.20 ms). The cause is not isolated. This is an open tail question, not a settled regression or non-regression.

**Warm peak footprint (MB, per pair eager | lazy).** The Portrait 1600 fit Texture Up row gives [0, 7.7, 7.7] | [12.8, 12.8, 12.8]. The JPEG 4032 fit Exposure row gives [8.8, 8.8, 8.8] | [14.5, 14.5, 14.5]. HEIC, DNG, and ARW fit Exposure are unchanged within 0.1 MB. The JPEG increase repeats exactly in all three pairs, but the figure is not a like-for-like peak. It is measured from the start of each warm pass, and the arms leave different amounts retained by the cold pass: eager keeps one completed grade texture per value in the prefix cache, lazy keeps none. The harness records no absolute footprint, so this data cannot settle whether the increase is material.

**Status and decision (superseded).** The decision below resolves the three open items. The text that follows is kept as the record of the earlier state. Not verified as a no-regression change. The improvement repeats (one submission per value and a cpu gain of about 0.5–1.5 ms on the targeted rows), and the post-local regression is removed. Three items remain open: the warm tail spike on lazy frames (two of three pairs), the repeatable +5–6 MB warm footprint delta on JPEG fit rows, and the missing absolute footprint. Closing them needs either absolute footprint sampling in the harness plus repeated JPEG pairs, or a human decision to accept the trade-off. The RAW decoder completion is a follow-up.

### Decision: grade-only lazy composition kept (KRMA-1263, 2026-12-20)

**Branch taken.** The keep branch of the decision rule. Grade-only lazy composition stays, with
the per-photo movement ledger it needs. Post-local composition stays eager, as in the reverted
re-verification above. The RAW developed-source write is out of scope and is tracked as KRMA-1285.

**Conditions.** Revision `b901a382`, plus the harness changes described below. Both arms came from one
Release binary (`swift test -c release`) with a temporary environment switch that forced the pre-change
eager completion. The switch was removed before commit, so `Sources/` matches `b901a382` exactly. Each
run was a separate process on the same Apple Silicon host, windowless. Arms alternated across five pairs.
Eager is labelled E and lazy is labelled L.

**Harness changes (test target only).** `LiveEditReleaseReplayTests` now records absolute `phys_footprint`
at the start, end and peak of each pass, as `footprintStartMB`, `footprintEndMB` and `footprintPeakMB`
in the JSON, next to the existing peak delta. Three environment selections narrow a run:
`KROMORA_LIVE_EDIT_REPLAY_FIXTURES`, `KROMORA_LIVE_EDIT_REPLAY_VIEWS` and `KROMORA_LIVE_EDIT_REPLAY_CASES`.
A case selection runs one case per process.

**Why the absolute footprint needed isolating.** In a single process the rows run in sequence, so the
absolute numbers carry history from earlier rows. In the control run, identical eager runs gave
148.7–150.6 MB on JPEG Exposure and 633.5–708.4 MB on the portrait row. The grain row, which never takes
the lazy path, differed by about 200 MB between arms only because of earlier rows. The one-case-per-process
series below removes that history.

**Two discarded attempts.** The first pass set the lazy arm's variable to an empty value. The switch
tests for presence, so both arms ran eager. Those ten runs are kept as an eager-vs-eager control and are
not used in any comparison. The results below come from the rerun with the variable unset for lazy.

#### Warm pass, JPEG 4032 and portrait 1600, fit view (5 pairs, medians)

Prefix submissions per value and cpu times in ms. The p95 of 12 values is the 12th value, so it is
effectively the maximum.

| Row | submissions E→L | cpu p50 E→L | cpu p95 E→L |
| --- | ---: | ---: | ---: |
| JPEG 4032, Exposure | 1→0 | 3.13→2.15 | 5.03→2.93 |
| JPEG 4032, Exposure + Look | 1→0 | 3.36→2.24 | 4.55→3.59 |
| JPEG 4032, Hue | 1→0 | 3.32→2.34 | 4.14→3.11 |
| JPEG 4032, Texture + | 1→0 | 3.34→2.37 | 4.48→2.94 |
| JPEG 4032, Texture − | 1→0 | 3.34→2.33 | 4.49→3.02 |
| JPEG 4032, Texture + + Look | 1→0 | 3.42→2.44 | 4.62→3.00 |
| Portrait 1600, Exposure | 1→0 | 2.96→2.17 | 4.29→2.76 |
| Portrait 1600, Hue | 1→0 | 3.18→2.42 | 4.54→2.97 |
| Portrait 1600, Texture + | 1→0 | 3.54→2.37 | 4.42→3.04 |
| Portrait 1600, Texture + + Look | 1→0 | 3.58→2.36 | 4.93→3.55 |
| JPEG 4032, Grain (control) | 0→0 | 2.28→2.28 | 4.23→2.95 |
| JPEG 4032, decoder Exposure (control) | 0→0 | 33.4→32.9 | 35.5→35.7 |
| JPEG 4032, Exposure over a gradient (control, branched) | 1→1 | 4.01→3.81 | 5.31→5.45 |

Masked and local-only controls match within run spread. The semantic and mixed Exposure rows on the
portrait stay at about 109 ms cpu with 2 submissions on both arms, as before.

#### Absolute footprint, one case per process (5 pairs each, MB)

| Row | warm start E→L | warm end E→L (range) | warm peak E→L | in-pass rise (peak − start) E→L |
| --- | ---: | ---: | ---: | ---: |
| JPEG 4032, Exposure | 141→105 | 150 (149.3–150.0) → 119 (119.0–119.6) | 150→119 | 8.7–9.5 → 14.5–15.5 |
| JPEG 4032, Texture + | 189→153 | 198 (197.2–198.4) → 168 (166.3–168.1) | 198→168 | 8.8–9.7 → 14.5–15.3 |
| Portrait 1600, Exposure | 132→101 | 141 (139.8–141.5) → 114 (112.8–114.3) | 141→114 | 7.7–8.7 → 12.8–13.1* |
| ARW 6000, Exposure + Look | 748→715 | 756 (754–756) → 724 (723–724) | 756→734 | 7.9–8.0 → 18.5 (exact) |
| JPEG 4032, Grain (control, no lazy path) | 92→91 | 106 (105.8–106.7) → 106 (105.8–106.5) | 106→106 | 14.5–15.1 → 14.5–15.3 |

\* Portrait Exposure pass 1 on the lazy arm rose 23.6 MB in-pass, from a warm start 12 MB lower than the
other lazy pairs. Memory had been reclaimed between passes. Its end-of-pass value, 112.8 MB, is inside the
other pairs' range, so this is not a retained increase.

The control row is identical across arms on every measure, so the harness is like-for-like when the path
does not change. On every lazy row the absolute warm peak is lower with lazy, by 21 to 32 MB. The eager
arm starts the warm pass about 36 MB higher, roughly three fit-size completed grade textures. That is
consistent with the cold pass leaving its completed prefixes in the cache. This was not traced directly.

#### Other rows, warm pass (5 pairs, medians)

| Row | submissions E→L | cpu p50 E→L | cpu p95 E→L | Notes |
| --- | ---: | ---: | ---: | --- |
| JPEG 4032 zoom100, Exposure | 1→0 | 3.60→2.52 | 4.29→3.06 | in-pass rise 0.6 → 0.0 |
| JPEG 4032 zoom100, Hue | 1→0 | 3.65→2.74 | 4.16→3.21 | in-pass rise 0.0 → 0.0 |
| JPEG 4032 zoom100, Texture + | 1→0 | 4.33→2.76 | 5.15→3.43 | in-pass rise 0.0 → 0.0 |
| Portrait 1600 zoom100, Exposure | 1→0 | 3.39→2.63 | 4.51→2.87 | in-pass rise 8.0 → 13.8 |
| Portrait 1600 zoom100, Texture − | 1→0 | 3.18→2.33 | 4.04→2.78 | in-pass rise 8.0 → 13.8 |
| ARW 6000 fit, Hue | 1→0 | 2.52→1.72 | 3.46→2.35 | in-pass rise 7.7 → 7.7 |
| ARW 6000 fit, Texture + | 1→0 | 3.85→2.86 | 4.64→3.42 | in-pass rise 7.7 → 7.7 |
| ARW 6000 fit, Texture − | 1→0 | 3.44→2.44 | 4.29→3.00 | in-pass rise 7.7 → 7.7 |
| ARW 6000 fit, Exposure (decoder, control) | 1→1 | 3.62→3.63 | 4.33→4.47 | RAW Exposure routes to the decoder |
| ARW 6000 fit, Exposure + Look | 2→1 | 4.42→3.76 | 5.50→4.32 | in-pass rise 8.0 → 18.5 |
| DNG 4032 fit, Hue | 1→0 | 2.12→1.54 | 2.70→2.11 | in-pass rise 5.0 → 5.1 |
| DNG 4032 fit, Texture + | 1→0 | 2.93→2.25 | 3.73→2.75 | in-pass rise 5.0 → 5.1 |
| DNG 4032 fit, Texture − | 1→0 | 2.55→1.92 | 3.25→2.54 | in-pass rise 5.0 → 5.0 |
| DNG 4032 fit, Exposure (decoder, control) | 1→1 | 2.85→2.77 | 3.44→3.28 | RAW Exposure routes to the decoder |
| DNG 4032 fit, Exposure + Look | 2→1 | 3.67→3.03 | 4.36→3.48 | in-pass rise 5.2 → 12.0 |

The RAW fixtures are two files from the local fixture folder, linked into a temporary folder. The DNG
was marked subjectless, so its semantic cases were skipped. The file names are not recorded.

The cold pass on JPEG fit shows submissions falling from 1.00 to 0.08 per value (the one cached first
value). cpu p50 falls by 0.6 to 1.0 ms and cpu p95 is unchanged, because development dominates it. Cold
in-pass peak rise is lower with lazy, for example 79→48 MB on JPEG Exposure.

#### Tail

A "spike" is a row's per-pair maximum cpu time of 7 ms or more in the warm pass.

| Rows | Eager | Lazy |
| --- | ---: | ---: |
| JPEG 4032 and portrait fit, Exposure, Hue and Texture rows where the lazy path runs (60 pair-maxima) | 3 | 0 |
| JPEG 4032 and portrait zoom100, same rows (60) | 1 | 0 |
| ARW and DNG fit, Hue and Texture rows (40) | 0 | 0 |

Rows where the lazy path never runs (deep stack, gradient, mixed, semantic, local-only, grain, decoder) show
7 to 12 ms single-frame maxima on both arms in comparable numbers. For example, JPEG deep-stack Exposure is
8.4, 10.4, 8.9, 7.6 and 12.2 ms on eager, and 8.0, 7.7, 9.5, 9.0 and 9.0 ms on lazy. One lazy value of 9.9 ms
occurred on the ARW Exposure row, which the lazy path does not touch. The eager arm had none there.

So the 7 to 10 ms tail appears on baseline frames across repeats, and not only on lazy frames. It is not a
lazy-only regression.

#### Correctness and tests

The regressions named in the verification blocker are unchanged: `testMovedInteractiveGradeIsDetectedAcrossAlternatingSources`,
`testOverlappingSameKeyRequestDoesNotChangeLaterMovementDecisions` and `InteractivePrefixMovementLedgerTests`.

#### Rule check

- **Absolute footprint.** No lazy row rises in absolute terms. The warm end and peak are 21 to 32 MB lower
  on every row where the path changes, and the control is identical.
- **In-pass rise.** Repeatable across five pairs. It is about 5.7 MB on JPEG fit, 5 to 6 MB on portrait fit
  and zoom100, 6.8 to 10.5 MB on RAW Exposure with a Look, and 0 on RAW and zoom100 Hue and Texture. The
  largest rise, 10.5 MB, is below one RGBA16F intermediate at fit size: 12.0 MB (1.5 MP × 8 bytes). The
  portrait zoom100 crop's intermediate is 13.6 MB, and its rise is 5.8 MB. This is bounded, not within spread. It was not traced to its allocation.
- **Tail.** Not lazy-only, per the table above.

**Decision.** Keep grade-only lazy composition, with the movement ledger. The per-photo ledger is needed
because the moved-key decision depends on it. The RAW developed-source one-use write is out of scope and
is tracked as KRMA-1285. Post-local composition stays eager.

#### Reproducing

Build the Release test bundle once. Then pick a series, for example:

```
KROMORA_LIVE_EDIT_REPLAY=1 KROMORA_LIVE_EDIT_REPLAY_FIXTURES=jpeg-4032x3024 \
  KROMORA_LIVE_EDIT_REPLAY_VIEWS=fit KROMORA_LIVE_EDIT_REPLAY_CASES=exposure/none \
  KROMORA_LIVE_EDIT_REPLAY_OUTPUT=<path outside the repo>.json \
  swift test -c release --skip-build --filter LiveEditReleaseReplayTests
```

The eager arm needs a temporary build that forces `movedInteractiveKey` to `false` in
`RenderEngine.processingPrefix`. That switch is not committed. Use one binary for both arms, and set it
for the eager arm only, so the variable must be unset rather than empty for the lazy arm.

mkdir -p /tmp/krma1264-raw
ln -s "<main checkout>/realworldtest/DSC01153.ARW" /tmp/krma1264-raw/DSC01153.ARW
ln -s "<main checkout>/realworldtest/DSC00324.ARW" /tmp/krma1264-raw/DSC00324.ARW

mkdir -p <fixture-dir>
ln -s "<main checkout>/realworldtest/DSC01153.ARW" <fixture-dir>/DSC01153.ARW
ln -s "<main checkout>/realworldtest/DSC00324.ARW" <fixture-dir>/DSC00324.ARW


KROMORA_RAW_FIXTURE_DIR=<fixture-dir> \
swift test -c release --filter RAWExposureRoutingBenchmark/testPrintZoomedExposureROIDecodeCost
```

`<fixture-dir>` is a folder of local RAWs and the JPEG control. Run each repetition as a separate process.
Redirected output can split a row at a buffer boundary. If a row is missing, read the `KRMA-1264-BENCH` lines
from a terminal run, or split the fixture folder per input. The tests print `KRMA-1264-BENCH` lines and
assert no timing. They skip when no local RAW or JPEG is present.

## Look checkpoint reused across Texture drags (KRMA-1268, 2026-12-20)

### Conditions

- Revision: `dd54215e`. The candidate was a temporary change and is not in the tree. Its design: an interactive request on a document with an active Look first looked up a checkpoint of core corrections and the Look, keyed without Texture, Clarity, Dehaze, or Detail, and including the development, geometry, reference extent, scale, working space, and Look identity. The checkpoint was completed only when its key repeated across consecutive interactive decisions. Texture, Clarity, Dehaze, and Detail then ran lazily on top. Settled, canonical, thumbnail, and export requests were unchanged.
- Both arms came from one Release test binary (`swift test -c release`) with a temporary environment switch (`KROMORA_LOOK_CHECKPOINT=0` for the baseline). Five pairs, arm order alternated, each run a separate process, windowless, Apple Silicon. Every run includes a cold and a warm pass.
- Replay: `LiveEditReleaseReplayTests`, generated JPEG 4032×3024, and the committed portrait JPEG 1600×1066. Fit and zoom100. Target case: Texture up with a Look. Controls: Exposure with a Look, and Exposure without one. The harness Look is an identity 33³ cube at intensity 1, so its lookup cost is that of a 33³ table, but its pixels are unchanged.
- Not run: RAW, semantic and mixed masks, deep stacks, negative-Texture blur reuse, positive sharpening, absolute footprint sampling, and display capture.

### Results (warm pass, median of five pairs, ms, baseline → candidate)

| Fixture, view, case | cpu p50 | cpu p95 |
| --- | ---: | ---: |
| JPEG 4032, fit, Texture up + Look | 2.44 → 3.49 | 5.37 → 6.20 |
| JPEG 4032, zoom100, Texture up + Look | 2.59 → 4.16 | 3.28 → 6.75 |
| Portrait 1600, fit, Texture up + Look | 2.31 → 3.37 | 5.00 → 5.06 |
| Portrait 1600, zoom100, Texture up + Look | 2.40 → 3.52 | 3.71 → 4.77 |
| JPEG 4032, fit, Exposure + Look (control) | 2.41 → 2.43 | 3.83 → 4.74 |
| JPEG 4032, zoom100, Exposure + Look (control) | 2.68 → 2.69 | 4.17 → 4.28 |
| Portrait 1600, fit, Exposure + Look (control) | 2.35 → 2.40 | 2.87 → 3.44 |
| Portrait 1600, zoom100, Exposure + Look (control) | 2.32 → 2.49 | 4.98 → 4.71 |
| JPEG 4032, fit, Exposure, no Look (control) | 2.40 → 2.23 | 6.81 → 5.99 |
| JPEG 4032, zoom100, Exposure, no Look (control) | 2.41 → 2.57 | 4.87 → 5.70 |

- Cold pass, Texture up + Look, cpu p50: JPEG fit 2.66 → 3.76, JPEG zoom100 2.74 → 4.31, portrait fit 2.54 → 3.51, portrait zoom100 2.68 → 3.83 ms.
- Prefix texture submissions per value, Texture up + Look: cold 0.08 → 0.17, warm 0 → 0. Exposure rows did not change.
- The final-texture GPU interval (command buffer time) was 0.07–0.14 ms in both arms on every row. It did not fall on the Texture rows.
- On each warm Texture-with-Look row, the per-pair ranges of the two arms do not overlap. For JPEG fit, baseline ran 2.35–2.49 and the candidate 3.37–4.06 ms.
- p95 over 12 values is effectively the maximum. Treat the p95 column as noisy, and the p50 column as the basis for the decision.

### Decision

Negative. The candidate is not kept. The tree carries no change from this entry, and no regression test was added, since there is no production behaviour to pin. The existing `RenderEngineProcessingPrefixAcceptanceTests` and `InteractivePrefixMovementLedgerTests` cover the moved-grade path that this work would have extended.

On the target rows, the reuse path raised warm `makeCIImage` p50 by about 0.8–1.5 ms. The goal was to lower it. The final-texture GPU interval did not fall either, which suggests the work the checkpoint could skip was small on this workload and hardware. The cause of the CPU cost was not isolated. Exposure with a Look shows no change, and that path does the same bookkeeping on each interactive miss, so the added bookkeeping alone does not explain it. The difference appears on ticks that hit the checkpoint, which then run the finishing stages on a texture-backed image. Isolating it would need per-stage timing from `LiveEditTelemetry` on the hit path.

Limits of this result: the only Look tested is a single cube pass. It does not test an expensive stacked Look, which is what the audit's premise rests on. Negative-Texture blur reuse depends on the checkpoint and was not tested separately. Retained bytes were not sampled. The decision applies to this workload and this build only.

## Earlier-layer input reuse for masked drags (KRMA-1266, 2026-12-20)

Paired, windowless Release measurement of a local edit on the last of four gradient layers, against the
same edit on the first layer, a single gradient, and a last layer with the earlier layers removed.
Decision: keep the earlier-layer input reuse for the interactive preview. It removes about 1.7 ms of CPU
from a last-layer masked tick. It does not change first-layer, middle-layer, or global ticks beyond
run-to-run noise.

### Conditions

- **Host:** the KRMA-1262 host, macOS 27.2.1 (26B131). Release test bundle (`swift test -c release`),
  windowless, no display capture.
- **Fixture:** `jpeg-4032x3024` (generated gradient). Views `fit` (1600 × 1200 box) and `zoom100`.
  Twelve monotonic values per pass, cold then warm, on a fresh engine per case.
- **Series:** five pairs. Each arm was a separate process, and the arm order alternated across pairs.
  The arms were one binary with a temporary `KROMORA_LOCAL_INPUT_SNAPSHOT=0` switch, removed before commit.
  The baseline arm is the pre-change lazy path exactly.
- **Stacks.** `deep` is four gradient layers at exposure +0.5 EV. `lastLayerOnly` is the same four layers with
  only the last visible, so prior-layer work is removed. The edited layer is the one named in the row.
- **Harness fix before the series.** Earlier runs recreated layer and component UUIDs on every value. Identity-keyed
  reuse then never hit, so those runs were discarded. The harness now keeps identities stable across a ramp, as the app does.

### Results (JPEG 4032 × 3024; CPU p50 in ms, warm pass)

| Row | Base CPU p50 (median, range) | Candidate CPU p50 | Paired Δ median (min–max) | Mask p50 base → cand | Hits per pass |
| --- | ---: | ---: | ---: | ---: | ---: |
| `localExposureLast/deep`, fit | 4.27 (4.23–5.00) | 2.59 (2.54–3.04) | **−1.73** (−2.41 … −1.20) | 2.19 → 0.69 | 12 |
| `localExposureLast/deep`, zoom100 | 4.39 (4.27–5.10) | 2.71 (2.68–3.22) | **−1.65** (−1.88 … −1.55) | 2.15 → 0.67 | 12 |
| `localExposureLast/lastLayerOnly`, fit (control) | 2.69 (2.54–2.81) | 2.58 (2.52–2.66) | −0.02 (−0.24 … +0.03) | 0.57 → 0.57 | 0 |
| `localTextureLast/deep`, fit | 4.63 (4.51–4.70) | 3.94 (3.92–4.17) | **−0.66** (−0.76 … −0.36) | 2.17 → 0.68 | 12 |
| `localTextureLast/deep`, zoom100 | 4.85 (4.72–5.01) | 4.78 (4.68–5.18) | −0.07 (−0.08 … +0.32) | 2.14 → 0.68 | 12 |
| `localExposure/deep` (first layer), fit | 5.36 (5.27–6.42) | 5.50 (5.43–6.24) | +0.22 (−0.99 … +0.90) | 2.15 → 2.33 | 1 |
| `localExposure/deep` (first layer), zoom100 | 5.91 (5.87–7.01) | 5.95 (5.91–5.97) | +0.04 (−1.06 … +0.08) | 2.16 → 2.32 | 1 |
| `hue/deep` (global), fit | 6.72 (6.61–6.78) | 7.02 (6.77–7.29) | +0.31 (−0.01 … +0.57) | 2.18 → 2.28 | 0 |
| `hue/deep` (global), zoom100 | 7.43 (7.27–7.64) | 7.83 (7.47–8.33) | +0.28 (−0.18 … +1.06) | 2.17 → 2.30 | 0 |
| `exposure/deep` (global), fit | 6.71 (6.27–7.42) | 6.79 (6.36–7.26) | +0.08 (−0.83 … +0.68) | 2.23 → 2.28 | 0 |
| `hue/none` (no mask), fit | 2.41 (2.19–3.25) | 2.27 (2.18–3.63) | −0.05 (−0.22 … +0.38) | 0.04 → 0.04 | 1 |

Cold passes show the same last-layer effect: `localExposureLast/deep` fit cold 4.56 → 2.70 ms
(Δ −1.87, range −2.56 … −1.63). A cold pass also pays one snapshot materialization, so submissions per value are
0.08 cold and 0.00 warm. Global drags add one submission on the first tick of a cold pass, where the snapshot key is first seen (1.08 against 1.00 per value). Warm passes are unchanged at 1.00. That is one materialization at the start of a drag on a deep stack, and it is not yet removed.

Per-tick GPU time in the replay's `gpu` column is about 0.1 ms on every row, base and candidate alike. Final
presentation p50 is 0.33–0.42 ms on every row in both arms. These masked edits are CPU-bound in graph and mask
construction, not in GPU work.

### Attribution

Earlier layers dominate a last-layer masked tick. Removing them with `lastLayerOnly` leaves 2.6–2.7 ms of CPU, against
4.3 ms with them present. Mask resolution accounts for most of that difference (2.2 → 0.7 ms p50). Per-layer mask composition is about 0.5 ms of CPU graph construction for a
gradient. Projection and combination are not timed separately, because the mask graph is lazy and a per-stage split
would need production seams. The `lastLayerOnly` differential isolates the prior-layer work as a whole.

### What changed

- `RenderEngine.buildImage` reuses the completed input to the last visible local layer. It applies only to interactive,
  non-full-scale requests with semantic resolution on, and only when at least one earlier visible layer exists and no
  earlier layer has a semantic component. Anything else keeps the lazy stack.
- The key is the global prefix identity plus the earlier layers' full identity: layers (adjustments, IDs, components,
  inversions), crop, rotation, mask transform, quality, and mask renderer version. It is stored in the existing bounded prefix cache as a new
  `localInput` stage. Its digest is memoized by value, so a tick that does not reuse the snapshot does not re-encode the layers.
- A snapshot is materialized only when its key held still since the photo's last interactive decision. A moved key,
  such as a global drag or an earlier-layer edit, returns the lazy path with no materialization. This keeps
  first-layer and global ticks free of extra submissions.
- Retained cost: one RGBA16F snapshot per photo and prefix state, 12.0 MB at fit (1,501,315 px × 8 B) and 15.4 MB at zoom100
  (1,920,000 px × 8 B). It counts against `processingPrefixMaxCostBytes`, which is shared with the grade and post-local prefixes.
  Memory pressure and invalidation drop it with the other prefixes.

### Correctness and tests

`LocalMaskRenderingTests` gains three tests. Each compares interactive output to a preview-quality render of the same
document, which never takes the snapshot path. The comparison covers the full frame at tolerance 2, so every pixel,
inside, outside, and at edges, is included.

- `testRepeatedLastLayerDragReusesEarlierLayersWithoutChangingPixels` asserts reuse on repeated ticks and pixel parity.
- `testEarlierLayerEditNeverServesTheSnapshotOfTheOldStack` asserts an earlier-layer edit misses, parity holds, and a
  rebuild after `evictForMemoryPressure` matches.
- `testReusedEarlierLayersMatchTheLazyStackAcrossRotationFlipAndZoom` covers a 90° rotation with a horizontal flip, and
  a ROI zoom. The earlier layers include subtract and intersect components, a radial mask, and an inverted layer.

The class passes in Release: 47 run, 0 failures, one opt-in skip.

### Missing or not captured

- **RAW.** `realworldtest/` holds only its README, so no RAW or DNG rows ran. The ticket's RAW and changing-mask verification
  is not covered. No camera fixture was available.
- **Changing masks.** The replay keeps mask geometry fixed during a ramp. Mask-moving drags are not measured.
- **HEIC and semantic masks.** Not replayed in this series. The semantic path keeps the full lazy stack
  (`localInputSplit` rejects semantic earlier layers), so it is unchanged by construction, not measured.
- **Retained footprint.** The byte figures above are computed from the snapshot size. The replay's footprint columns were not
  compared between arms.
- **Serial and fast lanes.** The affected suite passed. The full `ci-tests.sh serial` lane was not run in this session.
- **Display capture.** Not run. Per the repository policy, this is release-qualification evidence only.

### Reproducing

```
KROMORA_LIVE_EDIT_REPLAY=1 KROMORA_LIVE_EDIT_REPLAY_FIXTURES=jpeg-4032x3024 \
  KROMORA_LIVE_EDIT_REPLAY_VIEWS=zoom100 KROMORA_LIVE_EDIT_REPLAY_CASES='textureUp/none+look' \
  KROMORA_LIVE_EDIT_REPLAY_OUTPUT=<path outside the repo>.json \
  swift test -c release --filter LiveEditReleaseReplayTests
```

Compare arms by building one candidate binary with a temporary switch in `RenderEngine.processingPrefix`, and set the switch for the baseline arm only.

### Rework: expensive Look, negative-Texture blur, and RAW (2026-12-20)

The first run used the cheapest Look, so it could not test the premise. This rework tests an expensive Look, the negative-Texture blur on its own, retained bytes, and RAW rows.

#### Workload

- **Expensive Look: a 65³ identity cube** (`KROMORA_LIVE_EDIT_REPLAY_LOOK_SIZE=65`). It is the largest cube the app accepts (`CubeLUT.maximumSupportedSize`). The shipped starter Looks top out at 33³, and the document model applies one Look, not a chain, so no stacked Look exists to measure. The 65³ table has 8× the lookup entries of the 33³ identity used above, and its pixels are unchanged.
- **Isolated cost** (baseline arm, JPEG 4032, same process, cpu p50 medians of five processes, ms, Exposure control with and without the Look):

  | View, pass | no Look | 65³ Look | Look cost |
  | --- | ---: | ---: | ---: |
  | fit, cold | 2.57 | 3.51 | +0.94 |
  | fit, warm | 2.41 | 3.38 | +0.97 |
  | zoom100, cold | 2.64 | 3.71 | +1.07 |
  | zoom100, warm | 2.75 | 3.63 | +0.88 |

  The GPU interval (command buffer) of the final texture was 0.10–0.18 ms in every JPEG arm and row, so the Look's GPU cost is too small to see in that interval. The CPU cost is graph and filter construction.
- **Arms.** Arm 0 is the baseline. Arm 1 is a corrections+Look checkpoint: it keys on the document with Texture, Clarity, Dehaze, and Detail neutral, materializes once the key repeats across consecutive interactive decisions, and applies the finishing stages lazily. Arm 2 is arm 1 plus the negative-Texture fixed-radius blur, materialized once per stable checkpoint and blended with the Texture amount. Both candidates were temporary and are not in the tree. The diff was kept outside the repository, so re-creating arms 1 and 2 means following this description.
- **Rows.** Cases: `textureUp/none+look`, `textureDown/none+look`, `hue/none+look` (changing Hue), and `exposure/none+look` as the control. Views: fit and zoom100. Fixtures: generated JPEG 4032×3024 and committed portrait 1600×1066 (five counterbalanced pairs), and RAW from `KROMORA_RAW_FIXTURE_DIR` (ten pairs). RAW used read-only symlinks in a scratch directory to `DSC04513.ARW` (`raw-arw-7952x5304`) and `IMG_0206.DNG` (`raw-dng-4032x3024`) from the main checkout's `realworldtest/`, because three DNGs share a size and would merge rows under one name.
- **Conditions.** Release (`swift test -c release`), windowless, Apple Silicon. Arm order is counterbalanced across pairs, and each arm is a separate process. Machine load (1-minute average) stayed between 6 and 12 across every run, from concurrent sibling runners. Control rows, which take the same code path on arms 0 and 1, moved by about ±0.3 ms on JPEG and up to ±2.6 ms on RAW. Differences of 1 ms or less are treated as not credible.

#### Results: JPEG and portrait, 65³ Look, five pairs (cpu p50, ms)

Each cell is the median of five pairs. Parentheses give the change against arm 0 and the number of pairs (of five) where the arm was faster.

| Fixture, view, case | Pass | Arm 0 | Arm 1 checkpoint | Arm 2 checkpoint + blur |
| --- | --- | ---: | ---: | ---: |
| JPEG fit, Texture up | cold | 3.51 | 4.17 (+0.66, 0/5) | 4.67 (+0.97, 0/5) |
| JPEG zoom100, Texture up | cold | 4.05 | 5.14 (+1.55, 1/5) | 5.45 (+1.66, 1/5) |
| Portrait fit, Texture up | cold | 3.61 | 4.34 (+0.40, 1/5) | 5.04 (+1.33, 1/5) |
| Portrait zoom100, Texture up | cold | 3.25 | 4.54 (+1.24, 0/5) | 4.88 (+1.60, 0/5) |
| JPEG fit, Texture up | warm | 3.24 | 4.04 (+0.80, 0/5) | 4.55 (+1.26, 0/5) |
| JPEG zoom100, Texture up | warm | 3.49 | 5.15 (+1.81, 1/5) | 5.42 (+1.55, 0/5) |
| JPEG fit, Texture down | cold | 3.20 | 4.14 (+0.99, 2/5) | 2.94 (−0.41, 3/5) |
| JPEG zoom100, Texture down | cold | 3.54 | 4.27 (+0.74, 1/5) | 3.14 (−0.28, 5/5) |
| Portrait fit, Texture down | cold | 3.03 | 3.87 (+0.73, 0/5) | 2.87 (−0.17, 4/5) |
| JPEG fit, Exposure (control) | cold | 3.15 | 2.80 (−0.31, 3/5) | 3.06 (+0.07, 2/5) |
| JPEG zoom100, Exposure (control) | cold | 3.70 | 3.44 (−0.26, 3/5) | 3.65 (+0.33, 2/5) |

- Every Texture-up row regressed on the checkpoint arm (0–1 of five pairs faster), on both fixtures, views, and passes. The regression is +0.4 to +1.8 ms, above the control spread. The final texture GPU interval and final wall time did not change.
- Cold submissions per value were unchanged for the checkpoint (0.083, one materialization per 12-value ramp). The blur arm doubled them (0.167).
- Hue with a Look (a changing control whose grade key moves every tick) moved between −0.5 and +1.3 ms with no consistent direction.

#### Results: RAW, 65³ Look, ten pairs (cpu p50 median change against arm 0, ms, with pairs faster)

| Fixture, view, case | Cold: arm 1 | Cold: arm 2 | Warm: arm 1 | Warm: arm 2 |
| --- | ---: | ---: | ---: | ---: |
| ARW 7952×5304, fit, Texture up | −0.36 (7/10) | −0.27 (6/10) | −0.14 (6/10) | −0.74 (6/10) |
| ARW 7952×5304, zoom100, Texture up | +0.19 (4/10) | −0.68 (7/10) | +0.24 (5/10) | −0.16 (7/10) |
| DNG 4032×3024, fit, Texture up | −0.75 (6/10) | −0.66 (6/10) | −0.77 (7/10) | −0.50 (8/10) |
| DNG 4032×3024, zoom100, Texture up | +0.50 (4/10) | +0.13 (4/10) | +0.15 (4/10) | −0.10 (6/10) |
| ARW 7952×5304, fit, Texture down | −0.56 (6/10) | **−1.31 (9/10)** | −0.34 (6/10) | −0.53 (6/10) |
| ARW 7952×5304, zoom100, Texture down | +0.69 (4/10) | **−1.02 (8/10)** | +0.08 (5/10) | **−0.99 (8/10)** |
| DNG 4032×3024, fit, Texture down | −0.87 (7/10) | **−2.28 (10/10)** | −0.39 (9/10) | **−1.61 (10/10)** |
| DNG 4032×3024, zoom100, Texture down | −0.25 (6/10) | **−1.38 (9/10)** | −0.71 (6/10) | **−1.68 (10/10)** |
| ARW zoom100, Exposure (control, same path on arm 1) | −2.58 (6/10) | +0.06 (5/10) | −1.20 (7/10) | +0.46 (5/10) |

- The checkpoint arm on RAW Texture up has no repeating direction (4–7 of 10 pairs faster). The control rows, which take the same path on arm 1, move by up to 2.6 ms, so RAW deltas below about 2 ms do not separate from noise.
- The blur arm on RAW negative Texture is the one repeating gain in this rework: 8–10 of 10 pairs faster, about 1–2 ms at the median. The arm-2 control rows (Exposure, same path) range from −1.4 to +0.5 ms, so the textureDown gains lie outside most of that range but not all of it. The gain does not reproduce on JPEG, where it is 0.2–0.5 ms, below the credibility threshold.

#### Retained bytes and writes

- A materialized image retains effective pixels × 8 bytes (RGBA16F). That is 11.5 MB for JPEG fit (1.50 MP), 14.6 MB for JPEG zoom100 (1.92 MP), 5.7 MB for ARW fit and zoom (0.75 MP and 0.73 MP), 6.4 MB for DNG fit, and 8.2 MB for DNG zoom (1.08 MP).
- The checkpoint arm retains one materialization per stable grade. It issues the same writes as the baseline (0.083 per value on JPEG, 0.167 on RAW, cold; 0 warm).
- The blur arm retains one more image per negative-Texture gesture and issues one more write on the second tick of any gesture: 0.167 (JPEG) and 0.25 (RAW) per value, cold, against 0.083 and 0.167. A two-value gesture therefore pays two writes against the baseline's one.
- Cold peak `phys_footprint` delta, median (MB), baseline → arm 2: JPEG fit 58 → 72, JPEG zoom100 135 → 162, ARW fit 37 → 42, ARW zoom100 180 → 212, DNG fit 42 → 48, DNG zoom100 110 → 147. Warm peaks did not move. Arm 1 peaks were lower on JPEG and the RAW zoom rows. The DNG fit arm 1 peak reads 0 MB, which is below the start of the pass and is not interpretable.
- The `phys_footprint` end values vary by over 100 MB between arms in the same row, so they are not used as retained-byte evidence.

#### Decision

**Not kept. No production change lands from this ticket, and this documents a negative result for both branches.**

- **Checkpoint before Texture (arm 1): negative.** On the expensive 65³ Look, the checkpoint's hit path cost more CPU than the Look construction it skipped (about 0.9–1.1 ms isolated). Texture-up regressed by +0.4 to +1.8 ms on JPEG, with no GPU or final-texture gain. The RAW rows show no repeating direction. The likely cause is the candidate's per-tick identity computation for the checkpoint document, which encodes and hashes the whole document. This was not isolated; per-stage timing on the hit path would settle it.
- **Negative-Texture blur reuse (arm 2): not kept, with a lead.** RAW shows a gain of 1–2 ms that repeats in 8–10 of 10 pairs, though the same-path controls reach −1.4 ms, so it is a lead rather than a settled result. It does not meet the keep rule, for three reasons: it adds a write on the second tick of every negative-Texture gesture, which the ticket's short-gesture criterion forbids; it adds 5–37 MB of cold peak footprint; and it has no image-quality or settle measurement. The natural follow-up is to materialize the blur only from the third stable tick, or to fold it into the checkpoint. That follow-up needs equal-scale image-quality crops, settle timings, and the write count on a two-value gesture.

#### Per acceptance criterion

1. *Lazy against a bounded checkpoint on expensive Looks; negative-Texture blur reuse alone; positive sharpening preserved.* Tested on the 65³ Look, JPEG, portrait, and RAW, with fit and zoom100 and five or ten pairs. The checkpoint did not improve Texture on the expensive Look. The blur arm is the only repeating gain, on RAW. Positive sharpening was not changed on either arm, but its pixels were not compared at equal scale.
2. *Invalidation on upstream change; Texture, Clarity, and Dehaze order and ROI detail.* Not kept, so no candidate invalidation, order, or ROI behaviour ships. No regression coverage is added, since nothing is kept.
3. *Retained bytes; no extra writes on cheap or short gestures.* Retained bytes are computed from effective pixels (above). The checkpoint adds no writes over the baseline. The blur arm adds one write per negative-Texture gesture, so it fails this criterion.

#### Not run and limits

- Zero-crossing ramps (the ramps are monotonic, 0 → ±60).
- Semantic and mixed masks with a Look.
- Image-quality comparison at equal scale, and settle timing.
- Short gestures as a separate run. Write counts come from the 12-value ramp.
- Display capture, and the serial CI lane (no Sources change is kept).
- RAW rows were measured on one ARW and one DNG, read through symlinks in a scratch directory, not on the whole `realworldtest/` set.

#### Reproducing

Build once, then run one arm per process. Arm 1 and arm 2 need the candidate described above, which is not in the tree.

```
KROMORA_RAW_FIXTURE_DIR=<dir with the fixtures>   # only for RAW rows
KROMORA_LOOK_CHECKPOINT=0 KROMORA_LIVE_EDIT_REPLAY=1 KROMORA_LIVE_EDIT_REPLAY_LOOK_SIZE=65 \
  KROMORA_LIVE_EDIT_REPLAY_FIXTURES=jpeg-4032x3024,jpeg-portrait-1600x1066 \
  KROMORA_LIVE_EDIT_REPLAY_VIEWS=fit,zoom100 \
  KROMORA_LIVE_EDIT_REPLAY_CASES='textureUp/none+look,textureDown/none+look,hue/none+look,exposure/none+look' \
  KROMORA_LIVE_EDIT_REPLAY_OUTPUT=<path outside the repo>.json \
  swift test -c release --filter LiveEditReleaseReplayTests
```

  KROMORA_LIVE_EDIT_REPLAY_VIEWS=fit,zoom100 KROMORA_LIVE_EDIT_REPLAY_CASES=localExposureLast/deep,localExposureLast/lastLayerOnly \
  KROMORA_LIVE_EDIT_REPLAY_OUTPUT=<path outside the repo>.json \
  swift test -c release --skip-build --filter LiveEditReleaseReplayTests
```

The baseline arm needs a temporary build in which the earlier-layer eligibility check returns `nil`. That switch
is not committed, and the arms must come from one binary.

## Verification series: RAW, changing masks, and paired spread (KRMA-1266, 2026-12-20)

This series completes the verification the ticket asks for after the handoff above. It covers the RAW rows the handoff
could not run, changing-mask drags, and the first-versus-last-layer, global, and single-gradient controls, each as a paired
comparison. It supersedes the "Missing or not captured" list above for RAW and changing masks. Production code is unchanged
from `a2c539a7`. This commit adds three changing-mask cases to the replay harness.

### Conditions

- **Host and build:** macOS 27.2.1 (26B131), Xcode 27.2, Swift 6.4.2. Release test bundle built with
  `swift build -c release --build-tests -Xswiftc -enable-testing`, windowless, no display capture.
- **Arms:** one binary for both arms. Baseline (`base`) is the pre-change lazy path, selected by a temporary
  `KROMORA_LOCAL_INPUT_SNAPSHOT=0` read in `localInputSplit`. Candidate (`cand`) is the committed `a2c539a7` behaviour. The
  switch was removed before this commit, so the committed code is exactly the candidate. The baseline revision is
  `dd54215e`, the parent of `a2c539a7`. To reproduce the baseline arm, build `dd54215e`, or re-add the switch locally.
- **Series:** JPEG, eight pairs. RAW, six pairs. Each arm ran as a separate `swift test` process, and arm order alternated
  across pairs (base first on odd pairs). Each run took one pass per row: cold then warm, twelve monotonic values per pass,
  a fresh engine per case.
- **Fixtures:** `jpeg-4032x3024` (generated gradient). RAW: `raw-arw-7952x5304` (Sony ARW, 42 MP) and `raw-dng-4032x3024`
  (DNG, 12 MP), both from the local RAW folder through `KROMORA_RAW_FIXTURE_DIR`. The folder was read only.
- **Views:** `fit` and `zoom100`. The effective pixel counts are in the tables. The RAW `zoom100` counts (730,831 and
  1,080,000) do not match the 1600 × 1200 preview box, and I did not investigate why. That affects absolute milliseconds
  only; the paired deltas compare the same fixture and view.
- **Machine load:** 56 load snapshots taken before and after each run. The one-minute load average ranged from 5.3 to
  15.0 (mean 8.7). Sibling render-chain runners were active (`swift-frontend` and `xctest` at up to 100% CPU in the
  snapshots). Per the ticket's scheduling note, paired deltas of 1 ms or less are not credible under this load. Where a
  claim rests on a row whose paired range crosses zero, the text says so.
- **Changing-mask cases (new):** `maskMoveLast/gradient` is the single-gradient changing-mask control. In
  `maskMoveLast/deep` the centre of the last layer's gradient moves on every tick while its earlier layers stay unchanged.
  In `maskMoveFirst/deep` the first layer's gradient moves, so an earlier layer changes on every tick. The centre runs
  from y = 0.25 to 0.75 across the ramp.

### Reading the tables

- `CPU p50 base, med (range)` is the median across pairs of each run's warm-or-cold p50, with the range of those runs.
- `Paired Δ p50` is candidate minus baseline within each pair, then the median across pairs and the min–max range.
- `CPU p95` is the per-run p95. With twelve values per pass, p95 equals the slowest value, so it is a worst-tick figure.
- `Masks` is the mask-resolution stage (the projection of coverage). `Composition` is the composition stage. The
  `lastLayerOnly` row is the prior-layer differential: it is the deep stack with the earlier layers removed.
- `Prefix hits per pass` counts processing-prefix cache hits across every stage. The snapshot is the only source of hits
  in the candidate's last-layer rows, and the baseline records none there.
- `Submissions per value` counts prefix texture submissions. Cold passes show `0.08` where one snapshot materializes in a
  twelve-value pass, and `1.08` on global drags, where the first tick of a cold pass pays one extra materialization.

### Results: warm passes

Warm passes are the steady state of a drag. JPEG is eight pairs and RAW is six pairs.

#### JPEG 4032 × 3024, warm

| Fixture | View | Row | CPU p50 base, med (range) | CPU p50 cand, med | Paired Δ p50, med (min … max) | CPU p95 base → cand, med | Masks p50 base → cand | Composition p50 base → cand | Prefix hits per pass base → cand | Submissions per value base → cand | Effective px |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- | --- | --- | ---: |
| jpeg-4032x3024 | fit | exposure/deep | 7.97 (7.06–9.20) | 7.66 | -0.06 (-1.45 … +3.47) | 9.0 → 8.5 | 2.46 → 2.55 | 0.18 → 0.18 | 0 → 0 | 1.00 → 1.00 | 1501315 |
| jpeg-4032x3024 | fit | hue/deep | 9.21 (8.49–10.83) | 8.85 | -0.51 (-2.30 … +6.40) | 12.0 → 11.0 | 2.44 → 2.59 | 0.19 → 0.20 | 0 → 0 | 1.00 → 1.00 | 1501315 |
| jpeg-4032x3024 | fit | hue/none | 3.39 (2.77–3.46) | 3.29 | -0.05 (-0.24 … +1.15) | 4.0 → 4.2 | 0.00 → 0.00 | 0.11 → 0.12 | 1 → 1 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | fit | localExposure/deep | 6.38 (5.82–6.67) | 6.66 | +0.02 (-0.63 … +1.86) | 7.7 → 7.0 | 2.32 → 2.53 | 0.19 → 0.19 | 0 → 1 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | fit | localExposure/gradient | 3.07 (2.76–4.55) | 3.20 | +0.18 (-1.40 … +1.76) | 3.7 → 3.8 | 0.58 → 0.62 | 0.14 → 0.16 | 0 → 0 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | fit | localExposureLast/deep | 4.95 (4.36–6.54) | 3.17 | -1.80 (-3.40 … -1.16) | 5.9 → 3.5 | 2.30 → 0.73 | 0.18 → 0.15 | 0 → 12 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | fit | localExposureLast/lastLayerOnly | 3.28 (2.87–3.55) | 3.37 | +0.12 (-0.68 … +3.75) | 3.8 → 3.7 | 0.60 → 0.61 | 0.15 → 0.15 | 0 → 0 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | fit | localTexture/deep | 6.73 (6.17–7.93) | 6.74 | +0.13 (-1.51 … +5.24) | 8.6 → 7.8 | 2.30 → 2.52 | 0.25 → 0.26 | 0 → 1 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | fit | localTextureLast/deep | 5.38 (4.64–5.85) | 4.98 | -0.34 (-0.83 … +5.15) | 6.4 → 5.8 | 2.35 → 0.73 | 0.27 → 0.22 | 0 → 12 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | fit | maskMoveFirst/deep | 7.30 (6.54–8.12) | 7.47 | +0.50 (-0.66 … +6.63) | 10.0 → 8.4 | 2.28 → 2.56 | 0.19 → 0.19 | 0 → 1 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | fit | maskMoveLast/deep | 5.80 (5.25–6.41) | 4.07 | -1.56 (-2.16 … +2.66) | 6.9 → 4.6 | 2.28 → 0.73 | 0.17 → 0.15 | 0 → 12 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | fit | maskMoveLast/gradient | 3.96 (3.56–4.39) | 4.09 | +0.14 (-0.25 … +4.81) | 5.0 → 6.0 | 0.60 → 0.61 | 0.15 → 0.16 | 0 → 0 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | zoom100 | exposure/deep | 8.54 (8.26–9.51) | 9.16 | +0.57 (-0.86 … +8.93) | 9.4 → 13.2 | 2.43 → 2.62 | 0.19 → 0.19 | 0 → 0 | 1.00 → 1.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | hue/deep | 10.16 (7.91–13.00) | 10.39 | +0.76 (-2.64 … +5.35) | 13.1 → 14.6 | 2.49 → 2.70 | 0.19 → 0.20 | 0 → 0 | 1.00 → 1.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | hue/none | 3.87 (2.64–4.21) | 4.14 | +0.31 (-0.22 … +1.78) | 5.0 → 4.4 | 0.00 → 0.00 | 0.12 → 0.12 | 1 → 1 | 0.00 → 0.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | localExposure/deep | 6.88 (6.27–7.12) | 7.63 | +0.86 (+0.09 … +5.26) | 8.3 → 11.2 | 2.29 → 2.64 | 0.18 → 0.21 | 0 → 1 | 0.00 → 0.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | localExposure/gradient | 3.44 (3.03–3.68) | 3.72 | +0.38 (-0.08 … +2.33) | 4.3 → 5.4 | 0.60 → 0.62 | 0.16 → 0.17 | 0 → 0 | 0.00 → 0.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | localExposureLast/deep | 4.93 (4.52–5.27) | 3.45 | -1.23 (-1.90 … +0.36) | 5.8 → 4.9 | 2.30 → 0.72 | 0.19 → 0.16 | 0 → 12 | 0.00 → 0.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | localExposureLast/lastLayerOnly | 3.66 (3.25–5.46) | 3.76 | +0.39 (-0.28 … +1.53) | 4.5 → 4.1 | 0.60 → 0.61 | 0.16 → 0.17 | 0 → 0 | 0.00 → 0.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | localTexture/deep | 7.69 (6.97–7.99) | 8.01 | +0.18 (-0.83 … +5.37) | 9.0 → 9.4 | 2.26 → 2.53 | 0.27 → 0.28 | 0 → 1 | 0.00 → 0.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | localTextureLast/deep | 5.63 (5.06–7.92) | 5.88 | +0.42 (-2.21 … +5.22) | 8.5 → 7.1 | 2.32 → 0.73 | 0.27 → 0.24 | 0 → 12 | 0.00 → 0.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | maskMoveFirst/deep | 8.36 (7.25–10.41) | 8.69 | +0.47 (-0.78 … +3.08) | 12.4 → 10.2 | 2.33 → 2.58 | 0.19 → 0.21 | 0 → 1 | 0.00 → 0.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | maskMoveLast/deep | 6.39 (5.70–7.24) | 5.09 | -1.23 (-2.13 … +0.87) | 9.9 → 6.6 | 2.38 → 0.75 | 0.19 → 0.18 | 0 → 12 | 0.00 → 0.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | maskMoveLast/gradient | 4.99 (3.85–5.31) | 4.97 | +0.43 (-1.14 … +2.54) | 5.8 → 7.6 | 0.61 → 0.63 | 0.16 → 0.17 | 0 → 0 | 0.00 → 0.00 | 1920000 |

#### RAW (ARW 42 MP and DNG 12 MP), warm

| Fixture | View | Row | CPU p50 base, med (range) | CPU p50 cand, med | Paired Δ p50, med (min … max) | CPU p95 base → cand, med | Masks p50 base → cand | Composition p50 base → cand | Prefix hits per pass base → cand | Submissions per value base → cand | Effective px |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- | --- | --- | ---: |
| raw-arw-7952x5304 | fit | exposure/deep | 8.78 (7.22–9.14) | 9.51 | +0.81 (+0.16 … +1.78) | 10.4 → 11.6 | 2.50 → 2.61 | 0.20 → 0.19 | 0 → 1 | 1.00 → 1.00 | 751188 |
| raw-arw-7952x5304 | fit | hue/deep | 7.27 (6.65–7.73) | 8.27 | +1.20 (-0.30 … +2.28) | 8.3 → 11.5 | 2.38 → 2.68 | 0.19 → 0.21 | 0 → 0 | 1.00 → 1.00 | 751188 |
| raw-arw-7952x5304 | fit | hue/none | 2.64 (2.18–2.99) | 2.64 | +0.18 (-0.51 … +0.41) | 4.1 → 4.0 | 0.00 → 0.00 | 0.12 → 0.12 | 1 → 1 | 0.00 → 0.00 | 751188 |
| raw-arw-7952x5304 | fit | localExposure/deep | 5.60 (5.20–5.86) | 6.10 | +0.51 (-0.34 … +1.17) | 7.4 → 7.7 | 2.20 → 2.41 | 0.19 → 0.18 | 0 → 1 | 0.00 → 0.00 | 751188 |
| raw-arw-7952x5304 | fit | localExposure/gradient | 2.97 (2.73–3.17) | 2.92 | -0.08 (-0.24 … +0.26) | 4.1 → 4.0 | 0.58 → 0.58 | 0.15 → 0.16 | 0 → 0 | 0.00 → 0.00 | 751188 |
| raw-arw-7952x5304 | fit | localExposureLast/deep | 5.63 (5.41–5.83) | 3.42 | -2.30 (-2.75 … -1.50) | 6.7 → 4.9 | 2.25 → 0.74 | 0.19 → 0.17 | 0 → 12 | 0.00 → 0.00 | 751188 |
| raw-arw-7952x5304 | fit | localExposureLast/lastLayerOnly | 2.87 (2.68–3.10) | 3.07 | +0.17 (-0.24 … +0.87) | 3.6 → 4.3 | 0.58 → 0.58 | 0.15 → 0.16 | 0 → 0 | 0.00 → 0.00 | 751188 |
| raw-arw-7952x5304 | fit | localTexture/deep | 6.90 (6.60–7.22) | 8.11 | +1.21 (-0.37 … +3.73) | 8.3 → 10.3 | 2.26 → 2.67 | 0.27 → 0.27 | 0 → 1 | 0.00 → 0.00 | 751188 |
| raw-arw-7952x5304 | fit | localTextureLast/deep | 6.95 (6.66–7.37) | 4.83 | -2.31 (-2.97 … -1.22) | 8.1 → 5.7 | 2.21 → 0.71 | 0.25 → 0.23 | 0 → 12 | 0.00 → 0.00 | 751188 |
| raw-arw-7952x5304 | fit | maskMoveFirst/deep | 6.59 (5.94–7.21) | 6.85 | +0.51 (-0.10 … +1.05) | 7.9 → 9.5 | 2.20 → 2.56 | 0.17 → 0.20 | 0 → 1 | 0.00 → 0.00 | 751188 |
| raw-arw-7952x5304 | fit | maskMoveLast/deep | 6.27 (5.70–6.84) | 3.78 | -2.47 (-2.73 … +7.46) | 8.4 → 6.5 | 2.25 → 0.72 | 0.19 → 0.15 | 0 → 12 | 0.00 → 0.00 | 751188 |
| raw-arw-7952x5304 | fit | maskMoveLast/gradient | 3.38 (3.22–3.75) | 3.46 | +0.11 (-0.43 … +0.44) | 4.2 → 5.2 | 0.57 → 0.58 | 0.15 → 0.15 | 0 → 0 | 0.00 → 0.00 | 751188 |
| raw-arw-7952x5304 | zoom100 | exposure/deep | 21.23 (19.12–28.29) | 23.49 | +1.07 (-4.13 … +6.54) | 28.7 → 34.1 | 2.50 → 2.78 | 0.21 → 0.22 | 0 → 1 | 1.00 → 1.00 | 730831 |
| raw-arw-7952x5304 | zoom100 | hue/deep | 8.17 (7.13–11.36) | 8.12 | +0.28 (-4.43 … +6.83) | 11.2 → 10.9 | 2.52 → 2.66 | 0.20 → 0.20 | 0 → 0 | 1.00 → 1.00 | 730831 |
| raw-arw-7952x5304 | zoom100 | hue/none | 2.80 (2.47–3.66) | 3.11 | +0.31 (-0.70 … +0.80) | 3.9 → 4.7 | 0.00 → 0.00 | 0.12 → 0.13 | 1 → 1 | 0.00 → 0.00 | 730831 |
| raw-arw-7952x5304 | zoom100 | localExposure/deep | 5.94 (5.18–6.85) | 6.71 | +0.62 (-0.25 … +1.08) | 9.3 → 9.5 | 2.31 → 2.51 | 0.21 → 0.21 | 0 → 1 | 0.00 → 0.00 | 730831 |
| raw-arw-7952x5304 | zoom100 | localExposure/gradient | 3.10 (2.73–3.48) | 3.03 | +0.02 (-0.38 … +7.30) | 4.3 → 3.5 | 0.59 → 0.58 | 0.16 → 0.17 | 0 → 0 | 0.00 → 0.00 | 730831 |
| raw-arw-7952x5304 | zoom100 | localExposureLast/deep | 6.06 (5.52–9.69) | 3.72 | -2.37 (-6.32 … +0.34) | 10.6 → 6.6 | 2.37 → 0.78 | 0.21 → 0.19 | 0 → 12 | 0.00 → 0.00 | 730831 |
| raw-arw-7952x5304 | zoom100 | localExposureLast/lastLayerOnly | 3.80 (3.07–9.64) | 3.48 | -0.63 (-2.23 … +0.60) | 7.6 → 4.7 | 0.63 → 0.64 | 0.18 → 0.20 | 0 → 0 | 0.00 → 0.00 | 730831 |
| raw-arw-7952x5304 | zoom100 | localTexture/deep | 8.47 (7.03–12.97) | 8.07 | -0.34 (-6.31 … +5.61) | 12.9 → 12.1 | 2.63 → 2.60 | 0.32 → 0.30 | 0 → 1 | 0.00 → 0.00 | 730831 |
| raw-arw-7952x5304 | zoom100 | localTextureLast/deep | 8.98 (8.15–12.26) | 5.18 | -3.99 (-5.22 … -2.68) | 15.5 → 7.3 | 2.45 → 0.73 | 0.32 → 0.27 | 0 → 12 | 0.00 → 0.00 | 730831 |
| raw-arw-7952x5304 | zoom100 | maskMoveFirst/deep | 7.20 (6.10–9.87) | 7.20 | -0.05 (-2.69 … +4.18) | 10.1 → 12.0 | 2.59 → 2.75 | 0.22 → 0.22 | 0 → 1 | 0.00 → 0.00 | 730831 |
| raw-arw-7952x5304 | zoom100 | maskMoveLast/deep | 7.31 (6.42–13.52) | 4.03 | -3.34 (-10.00 … -1.78) | 13.7 → 5.9 | 2.81 → 0.71 | 0.23 → 0.16 | 0 → 12 | 0.00 → 0.00 | 730831 |
| raw-arw-7952x5304 | zoom100 | maskMoveLast/gradient | 4.09 (3.70–4.76) | 3.75 | -0.35 (-1.28 … +0.15) | 6.6 → 5.3 | 0.62 → 0.59 | 0.19 → 0.17 | 0 → 0 | 0.00 → 0.00 | 730831 |
| raw-dng-4032x3024 | fit | exposure/deep | 8.23 (7.91–15.52) | 8.90 | +0.53 (-6.20 … +1.04) | 11.8 → 13.0 | 2.53 → 2.64 | 0.20 → 0.21 | 0 → 1 | 1.00 → 1.00 | 844556 |
| raw-dng-4032x3024 | fit | hue/deep | 8.46 (7.21–8.91) | 8.47 | +0.02 (-0.77 … +3.82) | 10.7 → 17.7 | 2.58 → 2.67 | 0.20 → 0.21 | 0 → 0 | 1.00 → 1.00 | 844556 |
| raw-dng-4032x3024 | fit | hue/none | 2.93 (2.64–3.46) | 3.17 | +0.08 (-0.53 … +0.81) | 3.6 → 5.3 | 0.00 → 0.00 | 0.12 → 0.13 | 1 → 1 | 0.00 → 0.00 | 844556 |
| raw-dng-4032x3024 | fit | localExposure/deep | 6.10 (5.51–7.50) | 6.57 | -0.01 (-0.45 … +1.09) | 9.0 → 8.0 | 2.29 → 2.58 | 0.20 → 0.22 | 0 → 1 | 0.00 → 0.00 | 844556 |
| raw-dng-4032x3024 | fit | localExposure/gradient | 3.20 (2.96–4.43) | 3.32 | +0.02 (-1.09 … +0.65) | 4.2 → 5.2 | 0.59 → 0.60 | 0.15 → 0.17 | 0 → 0 | 0.00 → 0.00 | 844556 |
| raw-dng-4032x3024 | fit | localExposureLast/deep | 6.26 (5.13–7.86) | 3.60 | -2.24 (-4.78 … -1.59) | 10.5 → 5.4 | 2.35 → 0.74 | 0.20 → 0.17 | 0 → 12 | 0.00 → 0.00 | 844556 |
| raw-dng-4032x3024 | fit | localExposureLast/lastLayerOnly | 3.22 (2.85–3.70) | 3.38 | +0.33 (-0.33 … +3.84) | 4.2 → 5.1 | 0.60 → 0.63 | 0.17 → 0.17 | 0 → 0 | 0.00 → 0.00 | 844556 |
| raw-dng-4032x3024 | fit | localTexture/deep | 7.83 (6.83–8.95) | 8.09 | +0.78 (-0.78 … +2.79) | 10.9 → 12.4 | 2.29 → 2.54 | 0.26 → 0.31 | 0 → 1 | 0.00 → 0.00 | 844556 |
| raw-dng-4032x3024 | fit | localTextureLast/deep | 7.67 (6.94–11.01) | 5.29 | -2.66 (-5.86 … +6.36) | 11.2 → 9.1 | 2.30 → 0.76 | 0.28 → 0.25 | 0 → 12 | 0.00 → 0.00 | 844556 |
| raw-dng-4032x3024 | fit | maskMoveFirst/deep | 7.68 (6.26–9.69) | 7.18 | +0.09 (-1.61 … +10.13) | 17.9 → 11.3 | 2.63 → 2.55 | 0.22 → 0.21 | 0 → 1 | 0.00 → 0.00 | 844556 |
| raw-dng-4032x3024 | fit | maskMoveLast/deep | 8.03 (5.66–14.80) | 4.60 | -3.98 (-9.98 … -1.53) | 17.0 → 5.6 | 2.37 → 0.77 | 0.22 → 0.19 | 0 → 12 | 0.00 → 0.00 | 844556 |
| raw-dng-4032x3024 | fit | maskMoveLast/gradient | 3.99 (3.30–8.86) | 3.95 | +0.05 (-4.82 … +2.44) | 6.0 → 7.0 | 0.62 → 0.62 | 0.17 → 0.17 | 0 → 0 | 0.00 → 0.00 | 844556 |
| raw-dng-4032x3024 | zoom100 | exposure/deep | 13.44 (11.54–25.53) | 12.60 | +0.28 (-10.74 … +11.44) | 20.6 → 34.1 | 2.97 → 2.81 | 0.22 → 0.20 | 0 → 1 | 1.00 → 1.00 | 1080000 |
| raw-dng-4032x3024 | zoom100 | hue/deep | 9.80 (9.05–13.23) | 8.91 | -0.77 (-1.91 … -0.13) | 17.8 → 13.4 | 2.75 → 2.71 | 0.22 → 0.21 | 0 → 0 | 1.00 → 1.00 | 1080000 |
| raw-dng-4032x3024 | zoom100 | hue/none | 3.80 (2.98–7.64) | 3.02 | -0.73 (-3.28 … -0.05) | 7.6 → 6.4 | 0.00 → 0.00 | 0.13 → 0.13 | 1 → 1 | 0.00 → 0.00 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localExposure/deep | 8.11 (6.42–14.69) | 6.99 | -1.05 (-7.20 … +9.12) | 14.4 → 9.1 | 2.48 → 2.49 | 0.23 → 0.21 | 0 → 1 | 0.00 → 0.00 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localExposure/gradient | 3.51 (3.09–4.28) | 3.59 | -0.14 (-0.68 … +2.66) | 6.0 → 7.8 | 0.62 → 0.63 | 0.18 → 0.18 | 0 → 0 | 0.00 → 0.00 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localExposureLast/deep | 7.47 (6.39–20.47) | 3.87 | -3.50 (-15.74 … +1.35) | 16.0 → 7.5 | 2.53 → 0.79 | 0.24 → 0.19 | 0 → 12 | 0.00 → 0.00 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localExposureLast/lastLayerOnly | 4.15 (3.26–12.88) | 3.45 | -0.12 (-9.54 … +3.11) | 7.2 → 4.7 | 0.63 → 0.62 | 0.20 → 0.17 | 0 → 0 | 0.00 → 0.00 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localTexture/deep | 10.82 (8.07–12.76) | 8.36 | -1.51 (-4.92 … +0.89) | 18.5 → 16.6 | 2.74 → 2.57 | 0.33 → 0.30 | 0 → 1 | 0.00 → 0.00 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localTextureLast/deep | 10.93 (9.28–14.83) | 5.27 | -5.67 (-8.64 … -3.53) | 16.1 → 8.6 | 2.68 → 0.71 | 0.32 → 0.26 | 0 → 12 | 0.00 → 0.00 | 1080000 |
| raw-dng-4032x3024 | zoom100 | maskMoveFirst/deep | 8.44 (7.61–11.30) | 7.44 | -0.47 (-3.85 … +0.93) | 11.5 → 16.1 | 2.46 → 2.55 | 0.22 → 0.22 | 0 → 1 | 0.00 → 0.00 | 1080000 |
| raw-dng-4032x3024 | zoom100 | maskMoveLast/deep | 7.62 (6.99–10.18) | 4.58 | -3.06 (-5.35 … -2.02) | 9.1 → 9.0 | 2.37 → 0.72 | 0.23 → 0.18 | 0 → 12 | 0.00 → 0.00 | 1080000 |
| raw-dng-4032x3024 | zoom100 | maskMoveLast/gradient | 4.54 (4.22–5.47) | 4.17 | -0.54 (-1.30 … +0.17) | 7.9 → 6.1 | 0.63 → 0.61 | 0.19 → 0.18 | 0 → 0 | 0.00 → 0.00 | 1080000 |

### Results: cold passes

Cold passes include the first mask resolution and, for RAW, development. Cold `CPU` p50 for the last-layer rows drops by
the same amount as warm, and the snapshot materializes once per cold pass (`0.08` submissions per value).

#### JPEG 4032 × 3024, cold

| Fixture | View | Row | CPU p50 base, med (range) | CPU p50 cand, med | Paired Δ p50, med (min … max) | CPU p95 base → cand, med | Masks p50 base → cand | Composition p50 base → cand | Prefix hits per pass base → cand | Submissions per value base → cand | Effective px |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- | --- | --- | ---: |
| jpeg-4032x3024 | fit | exposure/deep | 7.85 (7.31–10.80) | 7.90 | +0.10 (-2.68 … +3.10) | 45.6 → 48.7 | 2.43 → 2.58 | 0.18 → 0.18 | 0 → 0 | 1.00 → 1.08 | 1501315 |
| jpeg-4032x3024 | fit | hue/deep | 9.18 (8.26–10.22) | 9.26 | -0.20 (-1.26 … +8.78) | 47.4 → 51.4 | 2.49 → 2.55 | 0.20 → 0.19 | 0 → 0 | 1.00 → 1.08 | 1501315 |
| jpeg-4032x3024 | fit | hue/none | 3.33 (2.89–3.80) | 3.62 | +0.23 (-0.37 … +1.91) | 42.3 → 43.9 | 0.00 → 0.00 | 0.12 → 0.12 | 0 → 0 | 0.08 → 0.08 | 1501315 |
| jpeg-4032x3024 | fit | localExposure/deep | 6.51 (5.95–6.78) | 6.82 | +0.34 (-0.18 … +2.90) | 44.7 → 46.8 | 2.28 → 2.60 | 0.18 → 0.19 | 0 → 0 | 0.00 → 0.08 | 1501315 |
| jpeg-4032x3024 | fit | localExposure/gradient | 3.24 (2.91–4.20) | 3.31 | +0.23 (-1.02 … +2.12) | 39.6 → 39.3 | 0.60 → 0.61 | 0.15 → 0.15 | 0 → 0 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | fit | localExposureLast/deep | 5.18 (4.62–5.53) | 3.28 | -2.01 (-2.14 … -1.35) | 43.6 → 46.4 | 2.35 → 0.72 | 0.19 → 0.15 | 0 → 11 | 0.00 → 0.08 | 1501315 |
| jpeg-4032x3024 | fit | localExposureLast/lastLayerOnly | 3.28 (2.78–3.67) | 3.58 | +0.33 (-0.38 … +5.08) | 38.6 → 40.4 | 0.59 → 0.63 | 0.15 → 0.16 | 0 → 0 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | fit | localTexture/deep | 7.16 (6.31–7.63) | 7.28 | +0.41 (-0.94 … +4.60) | 55.7 → 59.3 | 2.34 → 2.60 | 0.26 → 0.27 | 0 → 0 | 0.00 → 0.08 | 1501315 |
| jpeg-4032x3024 | fit | localTextureLast/deep | 5.74 (5.07–6.76) | 5.37 | -0.22 (-1.70 … +4.39) | 49.2 → 50.6 | 2.36 → 0.73 | 0.27 → 0.24 | 0 → 11 | 0.00 → 0.08 | 1501315 |
| jpeg-4032x3024 | fit | maskMoveFirst/deep | 7.66 (7.16–8.35) | 7.99 | +0.14 (-0.61 … +4.22) | 45.4 → 46.8 | 2.58 → 2.89 | 0.18 → 0.18 | 0 → 0 | 0.00 → 0.08 | 1501315 |
| jpeg-4032x3024 | fit | maskMoveLast/deep | 6.37 (5.77–6.78) | 4.66 | -1.87 (-2.12 … +1.12) | 47.6 → 50.5 | 2.55 → 1.03 | 0.18 → 0.16 | 0 → 11 | 0.00 → 0.08 | 1501315 |
| jpeg-4032x3024 | fit | maskMoveLast/gradient | 4.46 (4.03–6.44) | 4.59 | +0.12 (-1.34 … +4.99) | 38.9 → 40.2 | 0.86 → 0.93 | 0.15 → 0.16 | 0 → 0 | 0.00 → 0.00 | 1501315 |
| jpeg-4032x3024 | zoom100 | exposure/deep | 8.57 (8.09–9.15) | 9.17 | +0.87 (-0.48 … +7.70) | 24.0 → 32.3 | 2.41 → 2.64 | 0.18 → 0.20 | 0 → 0 | 1.00 → 1.08 | 1920000 |
| jpeg-4032x3024 | zoom100 | hue/deep | 10.52 (8.23–12.62) | 10.82 | +1.19 (-1.67 … +5.83) | 26.2 → 29.8 | 2.50 → 2.76 | 0.19 → 0.21 | 0 → 0 | 1.00 → 1.08 | 1920000 |
| jpeg-4032x3024 | zoom100 | hue/none | 4.05 (2.86–4.35) | 4.17 | +0.26 (-0.37 … +1.92) | 15.7 → 16.6 | 0.00 → 0.00 | 0.11 → 0.13 | 0 → 0 | 0.08 → 0.08 | 1920000 |
| jpeg-4032x3024 | zoom100 | localExposure/deep | 7.14 (6.86–10.09) | 8.09 | +1.01 (-2.61 … +6.99) | 21.7 → 26.7 | 2.30 → 2.62 | 0.19 → 0.21 | 0 → 0 | 0.00 → 0.08 | 1920000 |
| jpeg-4032x3024 | zoom100 | localExposure/gradient | 3.79 (3.11–4.56) | 4.09 | +0.48 (-0.52 … +2.27) | 16.5 → 18.6 | 0.61 → 0.63 | 0.16 → 0.17 | 0 → 0 | 0.00 → 0.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | localExposureLast/deep | 5.23 (4.82–5.50) | 3.83 | -1.33 (-1.90 … +1.98) | 22.0 → 28.9 | 2.30 → 0.76 | 0.19 → 0.17 | 0 → 11 | 0.00 → 0.08 | 1920000 |
| jpeg-4032x3024 | zoom100 | localExposureLast/lastLayerOnly | 3.85 (3.34–3.98) | 3.80 | +0.21 (-0.43 … +4.76) | 16.4 → 17.6 | 0.61 → 0.60 | 0.16 → 0.16 | 0 → 0 | 0.00 → 0.00 | 1920000 |
| jpeg-4032x3024 | zoom100 | localTexture/deep | 8.07 (7.40–8.78) | 8.53 | +0.40 (-1.16 … +5.01) | 31.3 → 62.9 | 2.30 → 2.61 | 0.28 → 0.30 | 0 → 0 | 0.00 → 0.08 | 1920000 |
| jpeg-4032x3024 | zoom100 | localTextureLast/deep | 6.03 (5.33–8.70) | 6.56 | +0.45 (-2.22 … +4.08) | 52.3 → 55.8 | 2.41 → 0.75 | 0.27 → 0.25 | 0 → 11 | 0.00 → 0.08 | 1920000 |
| jpeg-4032x3024 | zoom100 | maskMoveFirst/deep | 9.14 (7.75–11.09) | 9.72 | +0.86 (-0.82 … +3.58) | 26.2 → 29.6 | 2.75 → 3.11 | 0.20 → 0.20 | 0 → 0 | 0.00 → 0.08 | 1920000 |
| jpeg-4032x3024 | zoom100 | maskMoveLast/deep | 7.16 (6.25–8.51) | 5.35 | -1.74 (-3.08 … -0.63) | 26.7 → 29.1 | 2.79 → 1.11 | 0.19 → 0.17 | 0 → 11 | 0.00 → 0.08 | 1920000 |
| jpeg-4032x3024 | zoom100 | maskMoveLast/gradient | 5.10 (4.56–6.01) | 5.52 | +0.72 (-1.60 … +3.03) | 16.3 → 17.5 | 0.90 → 0.96 | 0.15 → 0.17 | 0 → 0 | 0.00 → 0.00 | 1920000 |

#### RAW, cold

| Fixture | View | Row | CPU p50 base, med (range) | CPU p50 cand, med | Paired Δ p50, med (min … max) | CPU p95 base → cand, med | Masks p50 base → cand | Composition p50 base → cand | Prefix hits per pass base → cand | Submissions per value base → cand | Effective px |
| --- | --- | --- | --- | ---: | --- | --- | --- | --- | --- | --- | ---: |
| raw-arw-7952x5304 | fit | exposure/deep | 8.78 (7.51–9.02) | 9.27 | +0.63 (-0.31 … +2.55) | 373.3 → 397.1 | 2.56 → 2.75 | 0.20 → 0.19 | 0 → 0 | 1.00 → 1.08 | 751188 |
| raw-arw-7952x5304 | fit | hue/deep | 6.91 (6.12–7.70) | 8.09 | +1.25 (-0.25 … +2.42) | 267.7 → 295.8 | 2.38 → 2.74 | 0.18 → 0.21 | 0 → 0 | 1.08 → 1.17 | 751188 |
| raw-arw-7952x5304 | fit | hue/none | 2.63 (2.43–3.75) | 2.68 | +0.02 (-0.25 … +1.90) | 380.7 → 390.2 | 0.00 → 0.00 | 0.12 → 0.12 | 0 → 0 | 0.17 → 0.17 | 751188 |
| raw-arw-7952x5304 | fit | localExposure/deep | 5.85 (5.28–6.28) | 6.28 | +0.57 (-0.43 … +0.77) | 280.7 → 281.9 | 2.26 → 2.48 | 0.20 → 0.18 | 0 → 0 | 0.08 → 0.17 | 751188 |
| raw-arw-7952x5304 | fit | localExposure/gradient | 3.17 (2.86–5.71) | 3.30 | -0.12 (-2.88 … +0.60) | 293.4 → 275.7 | 0.59 → 0.60 | 0.16 → 0.17 | 0 → 0 | 0.08 → 0.08 | 751188 |
| raw-arw-7952x5304 | fit | localExposureLast/deep | 5.81 (5.69–6.07) | 3.59 | -2.29 (-2.91 … -1.91) | 268.7 → 284.5 | 2.27 → 0.74 | 0.19 → 0.17 | 0 → 11 | 0.08 → 0.17 | 751188 |
| raw-arw-7952x5304 | fit | localExposureLast/lastLayerOnly | 3.06 (2.97–3.25) | 3.35 | +0.26 (-0.37 … +0.87) | 264.6 → 282.8 | 0.57 → 0.60 | 0.15 → 0.16 | 0 → 0 | 0.08 → 0.08 | 751188 |
| raw-arw-7952x5304 | fit | localTexture/deep | 6.99 (6.78–7.41) | 7.91 | +0.65 (-0.36 … +2.47) | 265.7 → 297.3 | 2.24 → 2.52 | 0.27 → 0.26 | 0 → 0 | 0.08 → 0.17 | 751188 |
| raw-arw-7952x5304 | fit | localTextureLast/deep | 7.09 (6.64–7.58) | 4.72 | -2.41 (-2.84 … -1.11) | 271.4 → 290.8 | 2.26 → 0.72 | 0.26 → 0.23 | 0 → 11 | 0.08 → 0.17 | 751188 |
| raw-arw-7952x5304 | fit | maskMoveFirst/deep | 6.91 (6.23–8.70) | 7.25 | +0.49 (+0.22 … +2.58) | 276.1 → 281.7 | 2.55 → 2.85 | 0.19 → 0.19 | 0 → 0 | 0.08 → 0.17 | 751188 |
| raw-arw-7952x5304 | fit | maskMoveLast/deep | 6.77 (6.16–7.33) | 4.07 | -2.60 (-3.00 … +6.04) | 274.8 → 285.9 | 2.60 → 0.98 | 0.18 → 0.15 | 0 → 11 | 0.08 → 0.17 | 751188 |
| raw-arw-7952x5304 | fit | maskMoveLast/gradient | 3.84 (3.77–4.19) | 4.00 | +0.12 (-0.34 … +0.48) | 267.7 → 280.6 | 0.84 → 0.93 | 0.14 → 0.16 | 0 → 0 | 0.08 → 0.08 | 751188 |
| raw-arw-7952x5304 | zoom100 | exposure/deep | 25.07 (18.43–44.48) | 22.24 | +1.74 (-22.99 … +8.50) | 452.1 → 460.1 | 2.67 → 2.87 | 0.21 → 0.21 | 0 → 0 | 1.00 → 1.08 | 730831 |
| raw-arw-7952x5304 | zoom100 | hue/deep | 7.49 (7.07–13.84) | 7.63 | +0.43 (-6.19 … +1.21) | 498.5 → 403.4 | 2.82 → 2.66 | 0.23 → 0.20 | 0 → 0 | 1.08 → 1.17 | 730831 |
| raw-arw-7952x5304 | zoom100 | hue/none | 2.56 (2.34–4.60) | 3.32 | +0.81 (-1.67 … +2.37) | 591.2 → 632.1 | 0.00 → 0.00 | 0.12 → 0.14 | 0 → 0 | 0.17 → 0.17 | 730831 |
| raw-arw-7952x5304 | zoom100 | localExposure/deep | 6.29 (5.41–7.20) | 6.83 | +0.71 (-0.31 … +1.37) | 383.2 → 403.3 | 2.33 → 2.66 | 0.21 → 0.22 | 0 → 0 | 0.08 → 0.17 | 730831 |
| raw-arw-7952x5304 | zoom100 | localExposure/gradient | 3.06 (2.94–3.61) | 3.31 | +0.22 (-0.28 … +4.13) | 351.0 → 373.1 | 0.59 → 0.61 | 0.16 → 0.18 | 0 → 0 | 0.08 → 0.08 | 730831 |
| raw-arw-7952x5304 | zoom100 | localExposureLast/deep | 6.09 (5.65–8.94) | 3.84 | -2.33 (-4.41 … -0.99) | 354.0 → 384.1 | 2.33 → 0.84 | 0.22 → 0.19 | 0 → 11 | 0.08 → 0.17 | 730831 |
| raw-arw-7952x5304 | zoom100 | localExposureLast/lastLayerOnly | 4.01 (3.38–7.31) | 3.94 | -0.15 (-3.23 … +0.13) | 367.1 → 386.7 | 0.65 → 0.69 | 0.18 → 0.19 | 0 → 0 | 0.08 → 0.08 | 730831 |
| raw-arw-7952x5304 | zoom100 | localTexture/deep | 8.64 (7.34–10.16) | 8.41 | -0.32 (-2.83 … +4.22) | 390.0 → 440.2 | 2.68 → 2.67 | 0.34 → 0.32 | 0 → 0 | 0.08 → 0.17 | 730831 |
| raw-arw-7952x5304 | zoom100 | localTextureLast/deep | 12.46 (8.56–20.25) | 5.94 | -6.23 (-13.67 … -3.19) | 418.6 → 434.1 | 2.91 → 0.76 | 0.32 → 0.28 | 0 → 11 | 0.08 → 0.17 | 730831 |
| raw-arw-7952x5304 | zoom100 | maskMoveFirst/deep | 7.63 (7.13–7.74) | 7.99 | +0.63 (-0.97 … +5.18) | 395.9 → 381.0 | 2.88 → 3.14 | 0.20 → 0.21 | 0 → 0 | 0.08 → 0.17 | 730831 |
| raw-arw-7952x5304 | zoom100 | maskMoveLast/deep | 8.71 (7.78–16.51) | 4.91 | -3.55 (-11.94 … -3.29) | 397.5 → 407.4 | 3.25 → 1.25 | 0.21 → 0.18 | 0 → 11 | 0.08 → 0.17 | 730831 |
| raw-arw-7952x5304 | zoom100 | maskMoveLast/gradient | 4.47 (4.22–5.12) | 4.21 | -0.19 (-1.21 … +1.68) | 412.7 → 405.4 | 1.06 → 1.04 | 0.17 → 0.17 | 0 → 0 | 0.08 → 0.08 | 730831 |
| raw-dng-4032x3024 | fit | exposure/deep | 8.61 (7.96–11.62) | 9.59 | +0.92 (-2.04 … +1.79) | 288.4 → 284.2 | 2.46 → 2.74 | 0.19 → 0.22 | 0 → 0 | 1.00 → 1.08 | 844556 |
| raw-dng-4032x3024 | fit | hue/deep | 8.43 (7.66–9.45) | 8.99 | +1.07 (-1.59 … +3.14) | 228.4 → 237.3 | 2.64 → 2.77 | 0.20 → 0.21 | 0 → 0 | 1.08 → 1.17 | 844556 |
| raw-dng-4032x3024 | fit | hue/none | 3.18 (2.74–3.55) | 3.17 | +0.07 (-0.37 … +0.32) | 245.2 → 241.1 | 0.00 → 0.00 | 0.12 → 0.13 | 0 → 0 | 0.17 → 0.17 | 844556 |
| raw-dng-4032x3024 | fit | localExposure/deep | 6.67 (5.70–7.47) | 7.16 | +0.59 (-0.18 … +3.08) | 236.8 → 228.5 | 2.32 → 2.68 | 0.20 → 0.21 | 0 → 0 | 0.08 → 0.17 | 844556 |
| raw-dng-4032x3024 | fit | localExposure/gradient | 3.43 (3.05–4.31) | 3.36 | -0.13 (-0.94 … +4.31) | 220.3 → 220.3 | 0.62 → 0.61 | 0.17 → 0.17 | 0 → 0 | 0.08 → 0.08 | 844556 |
| raw-dng-4032x3024 | fit | localExposureLast/deep | 6.58 (5.31–8.62) | 3.80 | -2.79 (-4.07 … -1.27) | 226.3 → 227.4 | 2.34 → 0.74 | 0.21 → 0.18 | 0 → 11 | 0.08 → 0.17 | 844556 |
| raw-dng-4032x3024 | fit | localExposureLast/lastLayerOnly | 3.50 (3.05–4.39) | 3.81 | +0.18 (-0.18 … +0.50) | 218.3 → 222.8 | 0.61 → 0.61 | 0.17 → 0.18 | 0 → 0 | 0.08 → 0.08 | 844556 |
| raw-dng-4032x3024 | fit | localTexture/deep | 9.66 (7.13–14.75) | 9.04 | -1.05 (-3.08 … +2.31) | 226.4 → 242.3 | 2.46 → 2.70 | 0.31 → 0.30 | 0 → 0 | 0.08 → 0.17 | 844556 |
| raw-dng-4032x3024 | fit | localTextureLast/deep | 8.44 (7.18–23.02) | 6.04 | -2.45 (-17.32 … +6.88) | 230.0 → 245.3 | 2.48 → 0.84 | 0.30 → 0.27 | 0 → 11 | 0.08 → 0.17 | 844556 |
| raw-dng-4032x3024 | fit | maskMoveFirst/deep | 9.06 (6.80–14.73) | 8.10 | -0.71 (-7.09 … +10.36) | 223.0 → 235.4 | 2.87 → 2.99 | 0.21 → 0.22 | 0 → 0 | 0.08 → 0.17 | 844556 |
| raw-dng-4032x3024 | fit | maskMoveLast/deep | 8.83 (6.35–15.41) | 5.05 | -3.22 (-10.10 … -1.39) | 233.2 → 244.2 | 3.10 → 1.21 | 0.21 → 0.17 | 0 → 11 | 0.08 → 0.17 | 844556 |
| raw-dng-4032x3024 | fit | maskMoveLast/gradient | 4.58 (3.71–7.27) | 5.21 | +0.19 (-2.68 … +2.36) | 221.3 → 228.3 | 1.02 → 1.03 | 0.17 → 0.17 | 0 → 0 | 0.08 → 0.08 | 844556 |
| raw-dng-4032x3024 | zoom100 | exposure/deep | 16.48 (11.77–39.27) | 12.98 | -2.48 (-21.82 … -0.09) | 319.8 → 313.2 | 3.43 → 2.82 | 0.23 → 0.21 | 0 → 0 | 1.00 → 1.08 | 1080000 |
| raw-dng-4032x3024 | zoom100 | hue/deep | 9.62 (8.15–10.91) | 8.96 | -0.96 (-2.08 … +2.64) | 271.6 → 260.6 | 2.65 → 2.70 | 0.22 → 0.21 | 0 → 0 | 1.08 → 1.17 | 1080000 |
| raw-dng-4032x3024 | zoom100 | hue/none | 3.61 (2.42–6.20) | 3.79 | -0.03 (-3.34 … +1.58) | 308.1 → 280.7 | 0.00 → 0.00 | 0.15 → 0.14 | 0 → 0 | 0.17 → 0.17 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localExposure/deep | 7.38 (6.38–17.17) | 7.37 | -0.07 (-10.00 … +10.19) | 267.8 → 264.0 | 2.68 → 2.85 | 0.23 → 0.22 | 0 → 0 | 0.08 → 0.17 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localExposure/gradient | 3.74 (3.31–5.16) | 3.63 | -0.20 (-1.60 … +1.07) | 250.7 → 248.7 | 0.62 → 0.61 | 0.19 → 0.19 | 0 → 0 | 0.08 → 0.08 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localExposureLast/deep | 8.13 (6.73–10.10) | 4.06 | -4.07 (-6.07 … -0.22) | 255.4 → 256.2 | 2.75 → 0.77 | 0.23 → 0.18 | 0 → 11 | 0.08 → 0.17 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localExposureLast/lastLayerOnly | 4.05 (3.85–5.03) | 3.65 | -0.40 (-1.65 … +1.45) | 241.7 → 238.3 | 0.65 → 0.64 | 0.19 → 0.18 | 0 → 0 | 0.08 → 0.08 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localTexture/deep | 9.68 (8.44–11.66) | 9.28 | -0.01 (-2.51 … +1.31) | 263.4 → 273.5 | 2.55 → 2.75 | 0.32 → 0.32 | 0 → 0 | 0.08 → 0.17 | 1080000 |
| raw-dng-4032x3024 | zoom100 | localTextureLast/deep | 12.65 (9.48–14.76) | 6.18 | -5.51 (-9.46 … -3.40) | 272.9 → 265.2 | 2.67 → 0.76 | 0.35 → 0.28 | 0 → 11 | 0.08 → 0.17 | 1080000 |
| raw-dng-4032x3024 | zoom100 | maskMoveFirst/deep | 8.37 (7.62–10.47) | 8.01 | -0.30 (-2.95 … +2.18) | 243.0 → 245.1 | 2.86 → 2.97 | 0.21 → 0.20 | 0 → 0 | 0.08 → 0.17 | 1080000 |
| raw-dng-4032x3024 | zoom100 | maskMoveLast/deep | 8.36 (7.64–8.81) | 4.92 | -2.99 (-3.81 … -2.19) | 240.6 → 253.0 | 2.83 → 1.14 | 0.21 → 0.17 | 0 → 11 | 0.08 → 0.17 | 1080000 |
| raw-dng-4032x3024 | zoom100 | maskMoveLast/gradient | 5.31 (4.33–5.69) | 4.71 | -0.18 (-1.41 … +1.23) | 245.9 → 235.7 | 1.05 → 1.02 | 0.18 → 0.17 | 0 → 0 | 0.08 → 0.08 | 1080000 |

### Findings

1. **The targeted effect repeats on every fixture in `fit`.** A last-layer masked drag falls by −1.8 ms (JPEG), −2.3 ms
   (ARW), and −2.2 ms (DNG) in warm medians, and the mask stage falls from about 2.3 ms to 0.7 ms in every such row. The
   snapshot serves twelve hits per warm pass.
2. **Changing last-layer masks keep the effect.** `maskMoveLast/deep` falls by −1.6 ms (JPEG), −2.5 ms (ARW), and −4.0 ms
   (DNG) in `fit`. The earlier layers are unchanged, so the snapshot still serves while the last layer's gradient moves.
3. **`zoom100` direction is consistent, but not resolved pair by pair.** The medians fall on all three fixtures. JPEG
   pairs cross zero (`−1.23 ms`, range up to `+0.36`). RAW spreads reach several milliseconds under this load, so no
   per-pair claim is made at `zoom100`.
4. **Controls show no effect.** The `lastLayerOnly` rows and the single-gradient rows (`localExposure/gradient`,
   `maskMoveLast/gradient`) move by 0.4 ms or less in median. That is within the ticket's 1 ms floor for this load.
5. **Global and first-layer drags on a multi-layer stack carry a small cost.** These ticks build the snapshot key on every
   tick, and the key moves, so no snapshot is served. The mask stage is higher by a median of +0.1 to +0.3 ms, and in
   JPEG `zoom100` the first-layer row is positive in all eight pairs (+0.23 to +0.66 ms). In `fit`, the CPU totals for these rows are
   not separable from noise: medians run from −0.5 to +1.2 ms, with ranges that cross zero. The exception is the JPEG
   `zoom100` first-layer row (median +0.86 ms, range +0.09 to +5.26). The tables are the record. Global ticks show zero
   hits in both arms (`hue/deep` 0 → 0), so no stale snapshot is served.
6. **The cold pass pays one materialization.** Cold passes show `0.08` submissions per value for the last-layer rows, and
   `1.08` on global drags (`1.00` in the baseline). Warm passes are unchanged.
7. **Projection, combination, and prior-layer work.** The mask stage is projection, and the composition stage is
   combination. Composition is 0.15 to 0.20 ms in both arms and does not move the result. Prior-layer work is the base
   `localExposureLast/deep` row minus its `lastLayerOnly` control, measured on the baseline: about 1.7 ms (JPEG), 2.8 ms
   (ARW), and 3.0 ms (DNG) in warm `fit`. The candidate removes most of that from the mask stage. The ticket's alpha-cache
   option is not built. A last-layer gradient costs 0.6 ms of mask stage on its own, which is below the bar for a cache.
8. **Retained bytes are computed, not measured.** The snapshot is effective pixels × 8 B (RGBA16F). That gives 12.0 MB
   (JPEG fit) and 15.4 MB (JPEG zoom100), 6.0 MB and 5.8 MB for ARW fit and zoom100, and 6.8 MB and 8.6 MB for DNG fit
   and zoom100. The harness footprint peaks were not used. Cold-pass peaks for the same arm varied by hundreds of
   megabytes between runs, so they do not support a memory claim.

### Attribution and decision

The change does what the ticket targets. It removes prior-layer work from last-layer and changing-last-layer masked drags,
and the saving shows in the projection stage. The costs are the moved-key ticks in finding 5, which are small and not
resolved, and the cold-pass materialization in finding 6. My reading is that they are not material, but they are not
shown to be zero. A follow-up would cut the moved-key cost by comparing the cheap identity before the key digest is built.
That follow-up was not made here, because the ticket's own rule keeps the optimization only without material regressions.
The decision whether to keep it on that reading is for the reviewer.

### Correctness

- `LocalMaskRenderingTests` (debug, affected set): 47 run, 1 skipped (the opt-in 1:1 preview benchmark), 0 failures.
- `scripts/ci-tests.sh serial` (windowed and Core Image render lanes, run once on this change set): 874 run, 7 skipped, 0 failures, exit 0.
- The replay harness compiles in Release (`swift build -c release --build-tests -Xswiftc -enable-testing`). Its opt-in test
  skips without the environment variables.

### Not run or not captured

- `scripts/ci-tests.sh fast`, `identity`, `optional`, and `warning-gate` were not run in this session. They are left to CI.
- Display capture was not run. Per the repository policy, it is release-qualification evidence only.
- HEIC and semantic masks were not replayed. Their path keeps the full lazy stack, so it is unchanged by construction.
- Projection and combination are timed only through the existing mask and composition stages. There is no separate
  alpha-projection timer.
- There is no dedicated test that a global-control change invalidates the snapshot. The global rows show zero hits in
  both arms, which is the evidence available here.
- Per-pair RAW `zoom100` spreads are too wide to resolve at this load. Rerun on a quiet machine before citing them.

### Reproducing

The committed code has no baseline switch. Build the Release test bundle once, then run the replay with the fixtures:

```
swift build -c release --build-tests -Xswiftc -enable-testing
KROMORA_LIVE_EDIT_REPLAY=1 KROMORA_RAW_FIXTURE_DIR=<folder with the RAW fixtures> \
  KROMORA_LIVE_EDIT_REPLAY_FIXTURES=raw-arw-7952x5304,raw-dng-4032x3024 \
  KROMORA_LIVE_EDIT_REPLAY_VIEWS=fit,zoom100 \
  KROMORA_LIVE_EDIT_REPLAY_CASES=localExposure/deep,localExposureLast/deep,localExposureLast/lastLayerOnly,localExposure/gradient,hue/deep,exposure/deep,localTexture/deep,localTextureLast/deep,maskMoveLast/gradient,maskMoveLast/deep,maskMoveFirst/deep,hue/none \
  KROMORA_LIVE_EDIT_REPLAY_OUTPUT=<path outside the repo>.json \
  swift test -c release --skip-build --filter LiveEditReleaseReplayTests
```

The baseline arm needs a build of `dd54215e`, or a local copy of the candidate with `localInputSplit` returning `nil` on
purpose. Both arms must come from one binary per pair. The paired summaries were computed from the JSON output with a
short script that is not committed.

## Interactive RAW developed-source completion (KRMA-1285, 2026-12-20)

The ticket asked whether the one-use completion of the interactive RAW decoder output (`developedSource` → `materializedPrefixImage`) can be removed on Exposure ticks. **It stays.** The completed texture is reused by RGB-only ticks, so it is not one-use, and the decoder output behind a lazy alternative is a mutable `CIRAWFilter`. No production code changed. The measured boundary cost is below, with the RGB reuse that the completion buys.

### Conditions

- **Host:** MacBook Pro (`MacBookPro18,3`), Apple M1 Pro, 16 GB, macOS 27.2.1 (26B131), Swift 6.4.2. The same host class as KRMA-1262.
- **Revision:** `agent/krma-1285` on `0ef3ac9c`. The change set is one regression test (`RAWExposureRoutingRenderTests.testRGBTicksReuseTheCompletedDecoderOutputOfTheLastExposureTick`) and this entry. No `Sources/` change.
- **Series:** `swift test -c release`, windowless, `LiveEditReleaseReplayTests`, three independent processes. Each process ran one full replay of the RAW rows: views `fit` and `zoom100`, cases `exposure/none`, `exposure/none+look`, `hue/none` and `textureUp/none`, 12 values per pass, cold and warm.
- **Fixtures:** three camera DNG files at 4032×3024 and one ARW at 6000×4000, from the gitignored local folder through `KROMORA_RAW_FIXTURE_DIR`. Paths are not recorded. The replay labels files by size, so the tables are medians over the three processes and the files of each kind.
- **Load:** the machine was not idle. The 1-, 5- and 15-minute load averages read 7.3, 14.4 and 20.7 after the series. Treat differences of about 1 ms as noise.

### Counting

- **Submissions per value** is the replay's `processingPrefixTextureSubmissions`. With a moved warm grade and no local layer, the grade stays lazy (`prefix hit/miss` 1/11 with a Look, 0/0 without). So the warm 1.00 is the developed-source completion, one `materializedPrefixImage` per value.
- **Bytes:** the completion writes RGBA16F (8 bytes per pixel), and the final render reads that texture back. For the fit rows the completed extent equals the effective extent, so the figures are exact: DNG 844,556 px → 6.8 MB, ARW 1,334,345 px → 10.7 MB. The zoom rows are an upper-bound estimate only, because the developed extent is larger than the crop and the harness does not sample it.
- **Not separated:** the harness does not split the completion from the decode, so the cost of the completion alone is not measured.

### Results

Medians over the three processes and the files of each kind. Times are in ms. `develop` covers the decoder output and, when it runs, its completion. `footprint Δ` is the peak `phys_footprint` above the pass start.

| Source | View | Case | Pass | Submissions/value | develop p50 / p95 | cpu p50 / p95 | final p50 / p95 | GPU p50 | footprint Δ peak MB |
|---|---|---|---|---:|---|---|---|---:|---:|
| DNG (844,556 px, 3 files) | fit | exposure/none | cold | 1.00 | 2.45 / 206.6 | 4.41 / 265.2 | 0.33 / 8.4 | 0.06 | 180.7 |
| DNG (844,556 px, 3 files) | fit | exposure/none | warm | 1.00 | 2.20 / 7.6 | 4.05 / 10.5 | 0.35 / 5.1 | 0.09 | 5.0 |
| DNG (844,556 px, 3 files) | fit | exposure/none+look | cold | 1.08 | 2.52 / 168.6 | 5.31 / 225.1 | 0.36 / 11.6 | 0.07 | 93.5 |
| DNG (844,556 px, 3 files) | fit | exposure/none+look | warm | 1.00 | 2.28 / 7.4 | 4.47 / 11.1 | 0.36 / 5.8 | 0.09 | 12.0 |
| DNG (1,080,000 px, 3 files) | zoom100 | exposure/none | cold | 1.00 | 4.75 / 216.1 | 7.46 / 270.9 | 0.35 / 13.4 | 0.05 | 480.5 |
| DNG (1,080,000 px, 3 files) | zoom100 | exposure/none | warm | 1.00 | 5.15 / 11.6 | 8.06 / 14.2 | 0.38 / 5.3 | 0.10 | 0.0 |
| DNG (1,080,000 px, 3 files) | zoom100 | exposure/none+look | cold | 1.08 | 5.03 / 185.5 | 7.94 / 245.9 | 0.34 / 11.6 | 0.05 | 160.9 |
| DNG (1,080,000 px, 3 files) | zoom100 | exposure/none+look | warm | 1.00 | 4.97 / 11.7 | 7.89 / 17.4 | 0.38 / 5.4 | 0.10 | 53.6 |
| ARW (1,334,345 px, 1 file) | fit | exposure/none | cold | 1.00 | 3.19 / 262.6 | 5.28 / 359.2 | 0.34 / 10.4 | 0.06 | 407.2 |
| ARW (1,334,345 px, 1 file) | fit | exposure/none | warm | 1.00 | 3.05 / 9.7 | 5.11 / 11.9 | 0.41 / 5.3 | 0.10 | 7.7 |
| ARW (1,334,345 px, 1 file) | fit | exposure/none+look | cold | 1.08 | 3.10 / 182.0 | 5.52 / 278.8 | 0.35 / 13.3 | 0.06 | 63.1 |
| ARW (1,334,345 px, 1 file) | fit | exposure/none+look | warm | 1.00 | 3.02 / 9.0 | 5.58 / 12.4 | 0.41 / 4.8 | 0.12 | 18.5 |
| ARW (1,920,000 px, 1 file) | zoom100 | exposure/none | cold | 0.00 | 1.08 / 88.4 | 5.33 / 226.4 | 0.45 / 11.4 | 0.12 | 263.5 |
| ARW (1,920,000 px, 1 file) | zoom100 | exposure/none | warm | 0.00 | 1.07 / 1.2 | 4.78 / 10.0 | 0.48 / 5.7 | 0.12 | 0.0 |
| ARW (1,920,000 px, 1 file) | zoom100 | exposure/none+look | cold | 0.08 | 1.13 / 89.1 | 6.07 / 222.8 | 0.47 / 17.4 | 0.12 | 22.5 |
| ARW (1,920,000 px, 1 file) | zoom100 | exposure/none+look | warm | 0.00 | 1.09 / 1.7 | 6.70 / 13.2 | 0.51 / 9.2 | 0.17 | 0.2 |

RGB-only ticks, which leave the develop state unchanged:

| Source | View | Case | Pass | Submissions/value | develop p50 / p95 | cpu p50 / p95 |
|---|---|---|---|---:|---|---|
| DNG (3 files) | fit | hue/none | cold | 0.17 | 0.25 / 162.1 | 2.60 / 166.6 |
| DNG (3 files) | fit | hue/none | warm | 0.00 | 0.25 / 0.3 | 2.65 / 8.2 |
| DNG (3 files) | fit | textureUp/none | cold | 0.17 | 0.26 / 161.9 | 3.70 / 174.0 |
| DNG (3 files) | fit | textureUp/none | warm | 0.00 | 0.25 / 0.3 | 3.33 / 9.2 |
| ARW (1 file) | fit | hue/none | cold | 0.17 | 0.26 / 215.2 | 2.61 / 223.1 |
| ARW (1 file) | fit | hue/none | warm | 0.00 | 0.25 / 0.3 | 2.67 / 7.9 |
| ARW (1 file) | fit | textureUp/none | cold | 0.17 | 0.27 / 191.3 | 4.21 / 202.3 |
| ARW (1 file) | fit | textureUp/none | warm | 0.00 | 0.26 / 0.3 | 4.19 / 10.4 |

### Observations

1. **Exposure ticks complete once per value.** On warm fit rows the develop p50 is 2.2–3.1 ms, and the completion sits inside that column with the decode. The cold p95 of 170–270 ms is the first decode of each file. It is the same with or without a completion.
2. **RGB-only ticks reuse the completed texture.** Warm Hue and Texture ticks issue no submissions, and their develop p50 is 0.25 ms against 2.2–3.1 ms on Exposure. Their CPU column is 2.6–2.7 ms on fit against 4.0–5.1 ms for Exposure. This reuse is what the completion buys.
3. **ARW zoom100 is already uncompleted.** All 12 values of each pass are budget-skipped (`materializationBudgetSkips` = 12), so the decoder output reaches the final render uncompleted and submissions are 0. The likely reason is a full-frame 1:1 developed output of about 24 MP. At 2 × 8 bytes per pixel it exceeds the 256 MB developed-source budget. That size is an inference, not a sampled value. Its warm RGB ticks cost more CPU than the completed fit rows (4.5–4.7 ms against 2.7 ms). The sizes differ, so this is indicative rather than a like-for-like comparison. It is the only lazy RAW path that ships today, and it caches nothing.
4. **Cold +Look rows show 1.08.** The 0.08 is a grade completion on the cold pass (`prefix miss` 12 per pass), not decoder output. Warm rows show 1.00 with a Look.
5. **Tail.** Warm fit Exposure develop p95 is 7–10 ms against a p50 of 2.2–3.1 ms. The completion does not explain it, and it was not isolated.
6. **Footprint.** Warm peak Δ is 0–54 MB, with 5–12 MB typical on fit rows. Cold peak Δ is 22–480 MB and dominated by decode. Neither is usable as retained-byte evidence.

### Decision

**Kept. The interactive RAW developed-source completion stays, and no production change lands.**

- **It is not one-use.** The completed texture serves every later request that leaves the develop state unchanged, and observation 2 shows the saving: an RGB tick costs a 0.25 ms cache hit instead of a decode. Without the completion each such tick would re-decode.
- **A lazy output is backed by mutable state.** The decoder output comes from a single `CIRAWFilter` that the next Exposure tick mutates. `buildImage` also suspends (`Task.yield()` before final composition, and the grade's completion task) between building the graph and encoding it. A lazy output held across those points depends on a filter state the engine could have moved on from. Making it safe would need a proof that nothing mutates the filter before the encode, and the current code has no such proof.
- **The saving is small.** It is one submission and one 6.8–10.7 MB write and read per Exposure tick. The harness cannot separate that from the decode, so it does not justify the invariants above.

The regression test `RAWExposureRoutingRenderTests.testRGBTicksReuseTheCompletedDecoderOutputOfTheLastExposureTick` pins the reuse. It fails if a Hue tick after an Exposure tick requests the decoder output again, or if one Exposure move requests other than one new output.

### Not run and limits

- No removal candidate was built, so no paired A/B exists for it. The saving is an estimate from the submission and byte counts, not a measured gain.
- Zoom developed extents were not sampled, so zoom bytes are an upper-bound estimate.
- The warm tail was not isolated.
- Semantic and masked RAW rows were not run. Display capture and the serial lane were not run, because no production render code changed.

### Reproducing

Aggregate the JSON rows by fixture, view, case and pass across processes. The aggregation script is local and not committed.

```
swift test -c release --filter NoSuchTestForCompileOnly
KROMORA_LIVE_EDIT_REPLAY=1 KROMORA_RAW_FIXTURE_DIR=<dir with the fixtures> \
  KROMORA_LIVE_EDIT_REPLAY_FIXTURES=raw-arw-6000x4000,raw-dng-4032x3024 \
  KROMORA_LIVE_EDIT_REPLAY_VIEWS=fit,zoom100 \
  KROMORA_LIVE_EDIT_REPLAY_CASES=exposure/none,exposure/none+look,hue/none,textureUp/none \
  KROMORA_LIVE_EDIT_REPLAY_OUTPUT=<path outside the repo>.json \
  swift test -c release --skip-build --filter LiveEditReleaseReplayTests
```
