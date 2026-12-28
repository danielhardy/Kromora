# Mobile resource budgets and job execution

**P0-09 / KRMA-1299 — 21 December 2026.** Design, provisional budgets and a runnable model for
iPhone/iPad scheduling. Builds on [P0-04 render](mobile-render-feasibility.md),
[P0-05 durability](mobile-package-durability.md) and [P0-07 import](mobile-original-import.md).
**No device measurement was made.** Every number below is a hypothesis for B5-02/B5-03.

Tested revision `e29a83df` (plus this change), macOS 27.2.1, Xcode 27.2 / Swift 6.4.2,
iPhoneOS 27.2 SDK, deployment floor 26.0. Prototype: `Prototypes/MobileJobs`.

```
Prototypes/MobileJobs/build.sh <out>   # compiles for macosx, iphoneos, iphonesimulator (Swift 6,
                                       # warnings as errors), then runs the Mac binary
```
Result: all three builds linked; 45 PASS, `RESULT PASS`
([evidence](evidence/mobile-jobs.txt)). The model is pure Foundation and deterministic (no clock,
no threads), so the simulator and device binaries add compile evidence only.

## Decision

1. **Foreground is the qualified default.** Long jobs run while the scene is active. When the scene
   backgrounds without a granted background task, running jobs stop at the next item boundary,
   the session is checkpointed, and the job is `suspended(needsForeground)`.
2. **Background continuation is opt-in and per user-started job** through
   `BGContinuedProcessingTask` (iOS 26), only after B5-02/B5-03 qualify it. Never for speculative
   work. GPU work (export, derive) additionally needs the GPU resource and entitlement and a
   qualified device; otherwise it falls back to foreground.
3. **Admission is a pure function** of job, tier budget, live conditions and current reservations.
   It can admit, defer (with a reason) or reject. It **never lowers output resolution**: an item
   that cannot fit is rejected as unsupported on the tier, or must use the tiled pipeline.
4. **All durable job state is a file-backed journal** with per-item completion; the process may be
   killed at any instant.

## Scheduler and admission

Job kinds, in priority order: `interactive` (editor frame), `export`, `importOriginals`,
`derive`, `analysis`, `prefetch`. `analysis` and `prefetch` are speculative; `export`, `derive`
and `importOriginals` are heavy.

| Condition | Effect (implemented in `AdmissionPolicy`) |
| --- | --- |
| Item peak > ceiling − interactive reserve | Reject (`itemExceedsTierBudget`); never downscale |
| Speculative and (Low Power, thermal ≥ fair, or background) | Defer |
| Thermal critical | Defer/suspend everything except `interactive` |
| Background, no grant | Defer/suspend (`needsForeground`) |
| Background, CPU-only grant, GPU job | Defer/suspend |
| Heavy jobs running ≥ cap (tier cap; 1 when thermal ≥ serious or Low Power) | Defer (`concurrency`) |
| Reserved + peak > ceiling − reserve, or peak > 75 % of `os_proc_available_memory()` | Defer (`memory`) |

`interactive` is always admitted: the editor owns a protected reserve so no job can starve it.
Running jobs are re-evaluated only at **item boundaries**, so a suspension never abandons a
half-written item; the in-flight item completes (or is discarded on hard expiration).

Production status (P4-23 / KRMA-1366): `BackgroundJobCoordinator` gives each accepted single,
batch and bundle export its lifecycle ownership. Continued processing is off
(`BackgroundContinuationPolicy.isEnabledByDefault`), so a backgrounded job holds before its next
item, redoes an item the suspension broke, and continues on the foreground return; the export
ledger covers process death (a single export is recorded only once its file is committed).
Expiration abandons the item in flight. `UIKitContinuedProcessing` compiles but is never asked;
enabling it also needs `<bundle id>.export.*` in `BGTaskSchedulerPermittedIdentifiers` and the GPU
entitlement (B5-02/B5-03). Library transfers request no grant: they report no progress, so they
rely on process suspension and their own ledger records.

## Per-process resource accounting

- **Reservations:** each running job holds its item peak (`JobSpec.peakBytes`) until it leaves
  `running`. Items within a job are sequential, so the job's reservation is its maximum item peak.
- **Cost model (hypothesis):** untiled full-resolution half-float RGBA ×3 (source, intermediate,
  output) = 24 B/px. 48 MP ≈ 1,098 MiB; 100 MP ≈ 2,288 MiB. Tiled: 16-bit decoded source + 8-bit
  RGBA output + 256 MiB tile working set = 6 B/px + 256 MiB: 48 MP ≈ 530 MiB, 100 MP ≈ 828 MiB.
- **Live ground truth:** `os_proc_available_memory()` (iOS only; bytes before the dirty-memory
  limit; do not cache) bounds admission at 75 %. The static ceiling is a floor of safety, not the
  limit. `physical_footprint` via `task_info` is the cross-check for B5-02.
- **Finding:** an untiled 48 MP export is **rejected on the 6 GB tier** (1,098 MiB > 900 MiB
  available). Full-resolution export on 6 GB devices therefore requires the strip/tile render
  path; this is a P1/P3 prerequisite, not a degradation option.

## Cache and session eviction

`CacheLedger` evicts in class order **prefetch → analysis → derived thumbnails → render
intermediates**; the active frame is never evicted. Triggers: admission shortfall (evict then
re-decide), memory warning (evict everything reclaimable), and thermal ≥ serious (drop
speculative classes). Eviction is clean: caches are projections that can always be rebuilt from
the package, so eviction never needs a checkpoint.

Production status (P2-05 / KRMA-1317): the thumbnail class of this policy is implemented in
`ThumbnailStorageBudget`. On iOS it selects the tier below by physical RAM and caps the
in-memory thumbnail cache plus the live packed-frame index (entries and addressed bytes);
`ThumbnailFrameStore` evicts least-recently-used live records after each append and on
`trimCleanCache()`. macOS keeps its pre-existing 256-entry / 32 MiB memory cache and unbounded
packed store. The remaining classes (analysis, render intermediates) and the memory-warning /
thermal triggers stay with their owning tickets (P3-02 owns process-wide admission).

Production status (P3-02 / KRMA-1321), iOS only: the shared `ImageWorkScheduler` lowers thumbnail
and frame-read limits under memory warning, serious thermal state or Low Power Mode, and cancels
and refuses work its caller marked `speculative` (preview prefetch, off-screen and launch-hint
frame reads, idle warming). Priority does not mark speculation: visible cells far from the
selection run at `.background`. Clean editor sessions are retained under a tighter budget. A
memory warning has no matching recovery signal, so it holds for a provisional 60 seconds. Trimming
thumbnail, preview and render caches on a warning is not wired yet.

## Dirty-session checkpoints

Reuses the P0-05 policy. The runner calls `SessionCheckpointing.checkpoint` **before** a job is
suspended for lifecycle reasons and on grant expiration, so a suspended job never leaves the
session dirty. Volatile gesture state is not a job concern; accepted edits flow through the P0-05
intent/commit path. A job only acknowledges an item after the output is atomically renamed into
place and the journal records it.

## File-backed batches and restartable state

```
JobState: queued → running → completed | failed(reason) | cancelled
          running → suspended(needsForeground | thermal | backgroundExpired | interrupted) → queued
ItemState: pending → done(width,height) | failed(reason)
```

- Journal `jobs.json` is replaced atomically after every state or item change.
- An item is written as `<job>-<item>.partial` then renamed; `.partial` files are never promoted
  and are removed on expiration and on relaunch.
- On relaunch any `running` record becomes `suspended(interrupted)`; finished items are kept and
  the job requeues, redoing at most the one in-flight item.
- Terminal states are final; illegal moves throw (`StateError`).
- Production must bind the journal to the P0-05 local instance ID and write it in the protected
  recovery area. This prototype uses a temp directory.

## Background capability audit (iPhoneOS 27.2 SDK headers, deployment floor 26.0)

| API | Finding | Use |
| --- | --- | --- |
| `BGContinuedProcessingTask` / `BGContinuedProcessingTaskRequest` (iOS 26; unavailable on macOS, tvOS, visionOS, Catalyst) | User-initiated; presents system UI; **must report progress** via `NSProgressReporting`; "tasks that appear stalled may be forcibly expired"; `earliestBeginDate` ignored; `strategy` `.fail` or `.queue` (queued requests cancelled if the user removes the app); `requiredResources` `.gpu` needs entitlement `com.apple.developer.background-tasks.continued-processing.gpu`, is not supported on all devices and is not guaranteed under GPU contention; `BGTaskScheduler.supportedResources` reports capability | The only candidate for background export/import. Use `.fail` for export so the UI can fall back to foreground immediately. Qualify in B5-02/03. |
| `BGTask.expirationHandler` | Fires when the system revokes time | Maps to `expireBackgroundGrant()`; must stop, discard partial, checkpoint, never assume success |
| `BGProcessingTaskRequest`, `BGAppRefreshTaskRequest` | Opportunistic, not user-initiated, time chosen by the system | Not for user-started export/import. Possible later for cache maintenance only. |
| `BGTaskScheduler.submit(_:completionHandler:)` | `API_AVAILABLE(ios(27.0))` — above the 26 floor | **Do not use.** |
| UIKit `beginBackgroundTask` (see P0-05) | Finite assertion, ends with expiration | Only to finish an already admitted atomic write. |
| `os_proc_available_memory()` | iOS 13+; dirty-memory headroom | Live admission input. |
| `ProcessInfo.thermalState`, `isLowPowerModeEnabled` | Notifications available | Live admission inputs. |

Not verified from headers (must be confirmed at B5 before relying on it): required
`Info.plist` identifier declarations and entitlement for continued processing, an
increased-memory-limit entitlement and its effect on `os_proc_available_memory()`, and actual GPU
availability in the background.

## Provisional device-tier budgets

Keyed by RAM class, not model. Values in `TierBudget.tiers`; "sources" are the derivations, not
measurements.

| Tier | Physical RAM | Footprint ceiling | Interactive reserve | Cache ceiling | Heavy jobs |
| --- | --- | --- | --- | --- | --- |
| `ram6` | ≥ 6 GB | 1,400 MiB | 500 MiB | 300 MiB | 1 |
| `ram8` | ≥ 8 GB | 2,200 MiB | 700 MiB | 500 MiB | 1 |
| `ram12plus` | ≥ 12 GB | 3,500 MiB | 1,000 MiB | 900 MiB | 2 |

Sources: ceilings are ≈ 23 %, 27 % and 29 % of physical RAM, deliberately below the commonly
observed foreground jetsam limits (roughly half of RAM, device-dependent and not documented);
cost model from the P0-04 pipeline buffers (half-float Core Image working format, 8/16-bit
outputs); the 75 % `os_proc_available_memory()` rule is a safety margin chosen here. Hardware
models below 6 GB RAM, if supported at all, use `ram6` and rely on tiling. The numbers are
conservative on purpose: raise them only with B5 data.

## Later validation (not done here)

- **B5-02 (KRMA-1373):** measure peak `phys_footprint` and `os_proc_available_memory()` per tier
  during full-resolution untiled and tiled export (48/100 MP RAW, ProRAW), concurrent interactive
  editing, import, analysis; sample count ≥ 5 cold and warm per tier; thermal ramps and Low
  Power; memory-warning eviction latency; confirm or revise every budget above; qualify
  `.gpu` background resource per device (iPhone and iPad) and the entitlement.
- **B5-03 (KRMA-1374):** physical background grant: start export, background, lock, force
  expire (low battery, thermal, user dismiss of the system UI), force quit; verify one writer,
  all acknowledged items retained, no promoted partial, foreground resumes exactly the missing
  items, progress/stall expiration behavior, queued-request cancellation on app removal.
- Run the model's test matrix against the production scheduler once extracted (P1), keeping fake
  conditions and a fake grant as the deterministic seam.

## Limitations

The model is single-stepped: no real concurrency, no Core Image, no real I/O failure injection
beyond partial files, and no real system conditions. Item cost is a tick count. It proves the
policy and state machine, not performance or the real OS's background behavior.
