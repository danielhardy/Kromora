# Kromora code quality, performance, and stability audit

Reviewed November 28, 2026 at `314896a5d0ce05792856b866a935016fcac541e3`. The working tree was clean at the start. This review follows the production paths for package open and recovery, import and culling, library browsing and deletion, cache maintenance, editing and rendering, export and Share, and build verification. It uses the macOS 26+ Apple Silicon, Swift 6, and Apple-framework-only constraints. The November 3, 12, and 16 audits provide historical context and ticket ownership. [Code quality](2026-11-03-code-quality-audit.md) · [Rendering](2026-11-12-rendering-audit.md) · [Source layout](2026-11-16-source-layout-audit.md)

## Priorities

Fix **live transaction recovery** first. A background maintenance pass can remove staging for an edit transaction that still owns the writer lease. Also prioritize **warm index reconciliation**. After an interrupted projection write, the Library can keep showing outdated ratings and crop geometry even though the package has the latest values. Both behaviors were reproduced with the production package code.

Then bound the thumbnail cache under write failure and compaction, and close export admission during shutdown. The largest unmeasured interactive costs are repeated projection rebuilds during deletion and redundant query work while paging. Measure those with generated large libraries and report tail latency and peak memory before setting release targets.

**P1** is a durability or saved-state correctness risk. **P2** is a material workflow, lifecycle, or scaling issue. **P3** is a smaller performance or maintainability improvement. “Reproduced” means a standalone headless probe exercised the named mechanism in production code. “Source-confirmed” means the implementation and caller establish the behavior, while runtime frequency or cost remains unmeasured.

| Priority | Finding | Evidence | DispatchGraph |
| --- | --- | --- | --- |
| P1 | [01. Live maintenance can recover an active edit transaction](#01-live-maintenance-can-recover-an-active-edit-transaction) | Reproduced; revision publication risk traced in source | [KRMA-1244](../../.dg/issues/KRMA-1244.md) |
| P1 | [02. A warm library keeps stale durable summary fields](#02-a-warm-library-keeps-stale-durable-summary-fields) | Reproduced | [KRMA-1245](../../.dg/issues/KRMA-1245.md) |
| P2 | [03. An active filter blocks opening a successfully imported photo](#03-an-active-filter-blocks-opening-a-successfully-imported-photo) | Reproduced | [KRMA-1246](../../.dg/issues/KRMA-1246.md) |
| P2 | [04. Thumbnail compaction can lose a completed cache write](#04-thumbnail-compaction-can-lose-a-completed-cache-write) | Reproduced | [KRMA-1247](../../.dg/issues/KRMA-1247.md) |
| P2 | [05. Failed thumbnail writes defeat the pending limit](#05-failed-thumbnail-writes-defeat-the-pending-limit) | Reproduced | [KRMA-1248](../../.dg/issues/KRMA-1248.md) |
| P2 | [06. Whole-cache compaction can dominate memory and package I/O](#06-whole-cache-compaction-can-dominate-memory-and-package-io) | Source-confirmed, cost unmeasured | [KRMA-1249](../../.dg/issues/KRMA-1249.md) |
| P2 | [07. Analysis cache cleanup can stop a photo from being removed](#07-analysis-cache-cleanup-can-stop-a-photo-from-being-removed) | Source-confirmed | [KRMA-1250](../../.dg/issues/KRMA-1250.md) |
| P2 | [08. Bulk removal rebuilds the library projection for every photo](#08-bulk-removal-rebuilds-the-library-projection-for-every-photo) | Source-confirmed, cost unmeasured | [KRMA-1251](../../.dg/issues/KRMA-1251.md) |
| P2 | [09. Paging misses can start duplicate preparation and lose keyboard intent](#09-paging-misses-can-start-duplicate-preparation-and-lose-keyboard-intent) | Source-confirmed | [KRMA-1252](../../.dg/issues/KRMA-1252.md) |
| P2 | [10. External-editor export can attach the wrong asset identity](#10-external-editor-export-can-attach-the-wrong-asset-identity) | Source-confirmed | [KRMA-1253](../../.dg/issues/KRMA-1253.md) |
| P2 | [11. Export still accepts work after shutdown](#11-export-still-accepts-work-after-shutdown) | Reproduced | [KRMA-1254](../../.dg/issues/KRMA-1254.md) |
| P3 | [12. Select All repeats filter work on the main actor](#12-select-all-repeats-filter-work-on-the-main-actor) | Source-confirmed, cost unmeasured | [KRMA-1255](../../.dg/issues/KRMA-1255.md) |
| P3 | [13. Xcode 27.2 emits Swift diagnostics from a benchmark helper](#13-xcode-272-emits-swift-diagnostics-from-a-benchmark-helper) | Observed in the focused test build | [KRMA-1256](../../.dg/issues/KRMA-1256.md) |
| P3 | [14. App-model tests depend on the user Application Support directory](#14-app-model-tests-depend-on-the-user-application-support-directory) | Three failing tests passed with an isolated profile | [KRMA-1257](../../.dg/issues/KRMA-1257.md) |

## Findings

### 01. Live maintenance can recover an active edit transaction

On app activation, the shell schedules maintenance using the session’s existing writer lease. The job takes the package-I/O scheduler lane, but `EditDocumentStore` commits from its own actor. Maintenance calls the package-wide recovery entry point without coordinating with the edit transaction’s mutation lock. Recovery rolls back every uncommitted journal it sees and removes staging. The probe kept a transaction open under the same live lease, staged bytes, and ran maintenance. Staging disappeared and the original commit failed. In the revision-compaction path, the reread of `asset.json` and the eventual replacement also sit outside the writer mutation lock. An edit can land between those steps. That second interleaving was traced in source. [Maintenance scheduling](../../Sources/KromoraKit/ViewModels/ApplicationShellCoordinator.swift#L91) · [Maintenance recovery](../../Sources/KromoraKit/Models/PortablePackageMaintenance.swift#L533) · [Journal replay](../../Sources/KromoraKit/Models/PortablePackageTransaction.swift#L1239) · [Edit writer](../../Sources/KromoraKit/Models/EditDocumentStore.swift#L472) · [Edit lock](../../Sources/KromoraKit/Models/PortablePackageEditSidecar.swift#L411) · [Compaction reread and commit](../../Sources/KromoraKit/Models/PortablePackageMaintenance.swift#L671)

**Improve.** Restrict package-wide recovery to an exclusive open or explicit recovery phase. Put revision-compaction revalidation and publication under the same mutation boundary as edit commits. Keep read-only planning outside that boundary and keep each mutation small enough for foreground saves to progress.

**Verify.** Park a real edit at staging and during publication while the application maintenance job runs. The edit must settle with the intended current revision and its sidecar. Gate a new edit between the compaction scan and publication, then verify the new head and protected revisions remain readable. Recheck interrupted maintenance and restart recovery.

### 02. A warm library keeps stale durable summary fields

Warm reconciliation updates live membership and the source fingerprint. It copies a subset of capture fields when backfill completes, then reuses the old entry for other fields. Ratings, flags, and presented geometry can stay stale after the canonical package write succeeds and the disposable index write is interrupted. The probe updated a real membership shard to five stars and a 0.5 presented ratio. Reconciliation kept the old unrated value and missing ratio. A subsequent one-field culling command can compound the discrepancy because it fills the other field from the projected asset when no pending intent exists. [Warm index load](../../Sources/KromoraKit/Models/PortableLibrarySession.swift#L357) · [Reconciliation](../../Sources/KromoraKit/Models/LibraryQueryController.swift#L288) · [Geometry commit](../../Sources/KromoraKit/Models/PortablePackageEditSidecar.swift#L598) · [Culling fallback](../../Sources/KromoraKit/ViewModels/LibraryBrowsingCoordinator.swift#L909)

**Improve.** Reconcile canonical fields from membership for each live entry. Explicitly identify any values computed only for the local projection and preserve them independently. Treat a warm projection as an optimization that must produce the same package-derived facts as rebuilding it.

**Verify.** Retain a warm index across package-side culling and crop/rotation changes, then reopen and compare against a cold rebuild. Exercise non-nil-to-non-nil changes, resets, filters, facet counts, and a subsequent one-field culling action. Keep the shard-only guarantee with an asset-record read counter.

### 03. An active filter blocks opening a successfully imported photo

The open-by-ID workflow looks in the loaded collection and then in the current query order. A filtered-out ID has no page by design. The fallback treats that condition as a stale index and synchronously rebuilds from package membership on the main actor before trying the same filter again. With the Picks filter active, an unpicked package member resolved to an existing original but the coordinator issued zero open calls and reported that the photo was unavailable in the index. The same route is used after a single-file import and for other package opens. [Post-import route](../../Sources/KromoraKit/ViewModels/AppViewModel.swift#L1964) · [Open-by-ID workflow](../../Sources/KromoraKit/ViewModels/LibraryBrowsingCoordinator.swift#L677) · [Synchronous rebuild](../../Sources/KromoraKit/Models/PortableLibrarySession.swift#L954)

**Improve.** Look up membership and resolve the explicit photo by durable ID independently of the browsing query. Define how selection and the library filter behave when opening an excluded photo. If membership is genuinely stale, perform the fallback rebuild off the main actor and fence the result to the current open request.

**Verify.** Open a new and duplicate photo with search, rating, and flag filters that exclude it. Keep the off-window match path and assert zero full rebuilds for query exclusions. Exercise a genuine index miss and a newer user selection while repair is suspended.

### 04. Thumbnail compaction can lose a completed cache write

Maintenance opens its own packed-store instance. The runtime store appends frames and publishes its index from another actor. Its file-stamp check before access is a refresh mechanism and supplies no exclusion during compaction. With two instances on the same real package, the probe opened the compactor, appended a second record on the writer, then compacted from the older index. The second record was absent on reopen. Overlap during pack replacement also exposes reads to mismatched packs and offsets. The affected frames are rebuildable, so the direct impact is cache churn and missed thumbnails. [Runtime append](../../Sources/KromoraKit/Models/ThumbnailFrameStore.swift#L466) · [External-replacement check](../../Sources/KromoraKit/Models/ThumbnailFrameStore.swift#L608) · [Pack and index publication](../../Sources/KromoraKit/Models/PortablePackageMaintenance.swift#L259) · [Separate maintenance store](../../Sources/KromoraKit/Models/PortablePackageMaintenance.swift#L558)

**Improve.** Give live reads, appends, removals, and pack-generation publication a common owner. A compaction snapshot can be prepared in the background if publication checks it against the live generation and retries or incorporates newer writes. Keep a readable pack/index pair throughout publication.

**Verify.** Gate append, removal, and read between compaction snapshot, staging, and publication. Assert the newest retained records remain decodable, removed keys stay removed, and failure leaves a usable prior generation.

### 05. Failed thumbnail writes defeat the pending limit

The store flushes when it reaches 32 pending writes. When both attempts fail, it restores the whole batch and the next distinct frame immediately triggers another flush. In an unusable cache directory, 48 synthetic frames left 48 pending and triggered 17 count-based flushes. Retained bytes and retry work can grow with the browsing session. The cache is disposable, so keeping every frame provides little benefit while the volume stays unavailable. [Write admission](../../Sources/KromoraKit/Models/ThumbnailFrameStore.swift#L299) · [Failure and requeue](../../Sources/KromoraKit/Models/ThumbnailFrameStore.swift#L478)

**Improve.** Enforce limits on both encoded bytes and pending keys through failure, retry, and shutdown. Prefer frames still relevant to the visible working set. Back off during repeated failure and record a bounded diagnostic.

**Verify.** Admit thousands of distinct records against a cache that consistently rejects writes. Assert count, byte, and retry bounds, then restore the directory and verify retained recent frames can flush and discarded frames regenerate on demand.

### 06. Whole-cache compaction can dominate memory and package I/O

The compaction plan accumulates the entire live encoded thumbnail payload in per-shard `Data` values before staging any shard. The writer then hashes, synchronizes, and reads back staged data. The same maintenance job first scans every live asset record for revision compaction and has no reclaimable-byte threshold for rewriting the packs. The production job does not pass a task-cancellation closure to the maintenance routine, whose default always returns false. A large healthy cache can therefore consume memory and I/O proportional to its live bytes even when there is little space to reclaim. Running on a background lane does not bound peak memory or the delay for another job on that lane. [Scheduled invocation](../../Sources/KromoraKit/Models/PortablePackageMaintenance.swift#L482) · [Whole-library maintenance](../../Sources/KromoraKit/Models/PortablePackageMaintenance.swift#L533) · [Full in-memory plan](../../Sources/KromoraKit/Models/PortablePackageMaintenance.swift#L305) · [Transaction verification](../../Sources/KromoraKit/Models/PortablePackageTransaction.swift#L1067) · [Revision scan](../../Sources/KromoraKit/Models/PortablePackageMaintenance.swift#L629)

**Improve.** Gate maintenance on useful reclaimable work and stream bounded chunks into staging. Measure the cost of tracking an incremental revision-maintenance cursor or dirty shard set. Pass cancellation through the production job and yield the lane between bounded units. Set a disk budget for rebuildable thumbnail data with evidence from navigation and regeneration.

**Verify.** Compare clean and high-churn stores at multiple sizes. Record peak transient RSS, bytes read and written, writer-lane stall, and time to cancel. Assert no rewrite below the reclaim threshold and preserve live record lookups across interruption.

### 07. Analysis cache cleanup can stop a photo from being removed

Removal first tries to delete analysis and mask cache artifacts. A thrown cache error adds a failure and skips the package removal. The cache therefore has authority over whether Library membership can change. Cache cleanup may also succeed while the following package operation fails, forcing needless regeneration for a retained photo. [Removal ordering](../../Sources/KromoraKit/ViewModels/LibraryDeletionCoordinator.swift#L153) · [Cache cleanup](../../Sources/KromoraKit/Models/PhotoAnalysis/PhotoAnalysisCoordinator.swift#L292) · [Analysis cache removal](../../Sources/KromoraKit/Models/PhotoAnalysis/PhotoAnalysisCache.swift#L194) · [Mask cache removal](../../Sources/KromoraKit/Models/PhotoAnalysis/MaskStore.swift#L109)

**Improve.** Keep the unsaved-edit flush as a requirement, use the package tombstone as removal truth, and make cleanup of rebuildable data best effort after removal. Give pending analysis for a removed ID a fence so it cannot immediately recreate the cache.

**Verify.** Inject failures into each cache store and into the package transaction. Assert a cache failure still permits a durable removal with consistent visible selection, and a package transaction failure preserves membership and does not evict its dependent state.

### 08. Bulk removal rebuilds the library projection for every photo

Each selected photo awaits its own removal and applies a one-item delta on the main actor. Each delta reconstructs the full index dictionary and validates and sorts all remaining entries. The collection also scans and compacts its loaded rows per item before the final cleanup. For N library entries and K removals, the projection alone can sort nearly N entries K times for small K relative to N. Coalescing writes to the index file does not coalesce these main-actor rebuilds. [Per-photo removal loop](../../Sources/KromoraKit/ViewModels/LibraryDeletionCoordinator.swift#L175) · [Result publication](../../Sources/KromoraKit/Models/PortableLibrarySession.swift#L1899) · [Projection replacement](../../Sources/KromoraKit/Models/PortableLibrarySession.swift#L976) · [Delta reconstruction](../../Sources/KromoraKit/Models/LibraryQueryController.swift#L172) · [Index validation and sort](../../Sources/KromoraKit/Models/LibraryQueryController.swift#L353) · [Loaded-row cleanup](../../Sources/KromoraKit/Models/ImageCollection.swift#L836)

**Improve.** Accumulate successful tombstones and publish bounded batches of deltas and row changes. Build costly projection updates away from the main actor against a versioned snapshot. Preserve per-photo outcomes, partial commits, and incremental progress.

**Verify.** Measure projection replacements and main-actor time with large packages and multi-page selections. Inject failure and cancellation within a batch and compare committed tombstones, selection, and the reopened library.

### 09. Paging misses can start duplicate preparation and lose keyboard intent

Both row-appearance callbacks and keyboard navigation request the next page. A miss in the prepared order starts an untracked task every time. Concurrent preparations can redundantly filter and sort because a cache miss builds outside the lock with no in-flight coalescing. The eventual append checks query and page, but the keyboard command computes its target and returns before the page arrives. A key press at the tail can therefore load rows without taking the requested step. The untracked task also has no shutdown cancellation owner. [Grid demand](../../Sources/KromoraKit/Views/LibraryGridView.swift#L100) · [Paging miss](../../Sources/KromoraKit/ViewModels/LibraryBrowsingCoordinator.swift#L487) · [Keyboard step](../../Sources/KromoraKit/ViewModels/LibraryBrowsingCoordinator.swift#L655) · [Ordering cache miss](../../Sources/KromoraKit/Models/LibraryQueryController.swift#L682) · [Browsing shutdown](../../Sources/KromoraKit/ViewModels/LibraryBrowsingCoordinator.swift#L470)

**Improve.** Coalesce next-page demand by library, query, index generation, and page in a task owned by the browsing coordinator. Apply a pending keyboard step after the page arrives only if its source selection and query still match.

**Verify.** Use a gated ordering miss above the inline threshold. Trigger repeated appearance callbacks and a keyboard edge step. Assert one preparation, one append, and one valid selection move. Change the query or selection and shut down with demand pending.

### 10. External-editor export can attach the wrong asset identity

The command captures the source, document, and Look before showing the save sheet, then reads the active asset ID after the sheet returns. If selection changes during that suspension, the TIFF request can carry photo A’s pixels and edits under photo B’s asset ID. The renderer passes the identity into mask resolution, where it participates in the cached-reference check and regeneration. A mismatched request can miss the right artifact or fail mask resolution. The original-plus-settings path already snapshots the asset ID before presenting its sheets. [External-editor request](../../Sources/KromoraKit/ViewModels/ExportWorkflowCoordinator.swift#L138) · [Bundle snapshot](../../Sources/KromoraKit/ViewModels/ExportWorkflowCoordinator.swift#L177) · [Export render request](../../Sources/KromoraKit/ViewModels/ExportCoordinator.swift#L365) · [Semantic-mask identity](../../Sources/KromoraKit/Models/LocalMaskRendering.swift#L516)

**Improve.** Include asset identity with the source, edit, and filename in the single-photo request value. Consume the complete captured request after the panel.

**Verify.** Change the active photo while a fake sheet is suspended. Assert the renderer receives the original asset ID, source, document, and Look. Cover a masked document and a return after shutdown.

### 11. Export still accepts work after shutdown

Export shutdown cancels and awaits a snapshot of IDs. It leaves admission open during the awaits and after return. A late lazy Share representation can still call `runJob(.share)` while the root proceeds toward package release. The headless probe invoked the Share job entry point after shutdown completed and its operation ran. The package-release impact depends on when the service invokes its provider. [Job admission](../../Sources/KromoraKit/ViewModels/ExportCoordinator.swift#L129) · [Export shutdown](../../Sources/KromoraKit/ViewModels/ExportCoordinator.swift#L593) · [Lazy Share provider](../../Sources/KromoraKit/ViewModels/ExportWorkflowCoordinator.swift#L353) · [Package release order](../../Sources/KromoraKit/ViewModels/AppViewModel.swift#L4460)

**Improve.** Close export admission synchronously before the first shutdown suspension, then drain registered jobs. Give pending sheets and lazy providers a defined terminal response and release their temporary resources in the owning workflow.

**Verify.** Park an accepted job, start concurrent shutdown, and request a second representation while the first drains and after shutdown returns. Assert no new render or file write starts and the requester receives one terminal result.

### 12. Select All repeats filter work on the main actor

The command prepares the current order off-main when needed, then `selectAll` ignores the prepared match set and rescans every entry. For a text search, each candidate can rebuild and fold its searchable fields again. The scan and two intermediate collections run on the main actor. The command still needs to build an ID set, but it can reuse the prepared matches. [Command route](../../Sources/KromoraKit/ViewModels/LibraryBrowsingCoordinator.swift#L578) · [Selection scan](../../Sources/KromoraKit/Models/LibraryQueryController.swift#L864) · [Per-entry search folding](../../Sources/KromoraKit/Models/LibraryQueryController.swift#L939)

**Improve.** Derive the selection from the prepared query result and preserve the intended active-photo rule explicitly. If constructing the ID set at scale remains expensive, prepare it off-main and fence its publication to the query and index generation.

**Verify.** Instrument match evaluation during Select All on a prepared 100k-entry search. Assert that every matching asset, including off-page assets, is selected and that no matching pass repeats on the main actor.

### 13. Xcode 27.2 emits Swift diagnostics from a benchmark helper

Apple Swift 6.4.2 emitted six source diagnostics on one `SIMD3<Float>` extension line. The unqualified `min` and `max` references can change meaning as the type’s conditional conformances evolve. The CI gate rejects source-location Swift warnings, including warnings from benchmark code compiled into the test target. The focused build emitted these diagnostics. The hosted CI image and full warning gate were outside this run. [Benchmark helper](../../Tests/KromoraKitTests/LookOrderMeasurementBenchmark.swift#L173) · [Warning check](../../scripts/ci-tests.sh#L88) · [CI gate](../../.github/workflows/ci.yml#L40)

**Improve.** Qualify the global calls with `Swift.` or reuse a clamp with identical semantics. Verify on the supported Xcode toolchain with the existing zero-warning gate.

### 14. App-model tests depend on the user Application Support directory

The shared app-model fixture places the package in a temporary directory, but its default initialization leaves the query index at the product’s Application Support path. In the workspace sandbox, three deletion methods failed with an unavailable session or with no deletions. The same test binary and methods passed when the process resolved Application Support under a writable temporary profile. That environmental dependency produces misleading failures and lets a normal test run write disposable projections outside its fixture root. [App-model fixture](../../Tests/KromoraKitTests/Fixtures.swift#L774) · [Default session construction](../../Sources/KromoraKit/ViewModels/AppViewModel.swift#L1093) · [Index path selection](../../Sources/KromoraKit/Models/PortableLibrarySession.swift#L197) · [Application Support path](../../Sources/KromoraKit/Models/KromoraStorage.swift#L36) · [Affected deletion coverage](../../Tests/KromoraKitTests/LibraryDeletionTests.swift#L30)

**Improve.** Give the shared test fixture an isolated projection root through the session/open seam. Keep production path selection centralized and preserve explicit tests of that path.

**Verify.** Run the focused deletion and app-model tests with user Application Support unavailable. Assert package and index artifacts stay under the fixture root and are removed with it.

## Existing work to carry forward

| Area | Existing ownership and next evidence |
| --- | --- |
| Render latency and presentation | Track superseded preview latency, drawable resize, allocation churn, ROI overscan and geometry padding, transition pacing, and thumbnail fringe repair through [KRMA-1172](../../.dg/issues/KRMA-1172.md), [KRMA-1208](../../.dg/issues/KRMA-1208.md), [KRMA-1210](../../.dg/issues/KRMA-1210.md), [KRMA-1211](../../.dg/issues/KRMA-1211.md), [KRMA-1221](../../.dg/issues/KRMA-1221.md), [KRMA-1212](../../.dg/issues/KRMA-1212.md), and [KRMA-1215](../../.dg/issues/KRMA-1215.md). Use the current separated render ownership and pixel tests as the baseline. |
| Saved Looks and original bundles | Verify embedded Look parity through virtual copies and bound retained Look bytes. Stream the full-resolution bundle companion when implementing [KRMA-1170](../../.dg/issues/KRMA-1170.md), [KRMA-1171](../../.dg/issues/KRMA-1171.md), and [KRMA-1126](../../.dg/issues/KRMA-1126.md). |
| Library and editor working sets | Keep the decoded-document cache, grid row rebuilds, demand coalescing, preview-cache recency writes, and reload diagnostics with [KRMA-1225](../../.dg/issues/KRMA-1225.md) and its child tickets. The [source layout audit](2026-11-16-source-layout-audit.md) covers file placement and dependency direction. Its layout changes can be evaluated independently of the functional fixes here. |
| Release evidence | Use [KRMA-1016](../../.dg/issues/KRMA-1016.md) and [KRMA-1216](../../.dg/issues/KRMA-1216.md) for signed-candidate and rendering qualification. Repeat large-library browse/import and edit-during-export on the macOS 26 floor, and record CPU/GPU traces and high-water memory on 16 GB Apple Silicon. The dated baselines establish the existing measurement methods. [Library scale](../../docs/research/library-scale.md) · [Rendering measurements](../../docs/research/measurements.md) |

## Verification performed

- The Debug application build passed on arm64 macOS 27.2.1 with Xcode 27.2 (27B52) and Apple Swift 6.4.2. Build and probe compiler caches were redirected to temporary directories for the workspace sandbox.
- Existing tests passed across `LibraryBrowsingCoordinatorTests` (31), `LibraryQueryControllerTests` (18), `PortablePackageMaintenanceTests` (7), `LibraryDeletionTests` (5), and four selected methods in `ExportJobOwnershipTests`. Three deletion methods required a rerun with a writable temporary profile, as described in finding 14.
- The broader `ExportWorkflowCoordinatorTests` run and the focused retry both stopped in `testAcceptedExternalEditorSheetRecordsTheHandoff` after macOS reported invalid connections to auxiliary AppKit services. The external-editor identity finding is based on source inspection. The separate job ownership checks completed.
- The focused test build emitted the six Swift source warnings described in finding 13.

The standalone probes linked against the fresh Debug `KromoraKit` object through `@testable import`. These were the observed results.

| Finding | Probe result |
| --- | --- |
| 01 | A staged file existed before live maintenance, was absent afterward, and its transaction could no longer commit. |
| 02 | Canonical rating 5 and presented ratio 0.5 reconciled to rating 0 and a missing ratio in the warm projection. |
| 03 | The embedded source resolved on disk. With Picks active, the browsing destination recorded zero open calls and received “The imported photo is not available in the package index.” |
| 04 | An appended key was readable before compaction from an older index snapshot. A fresh store reported it missing after compaction. |
| 05 | With the store path blocked by a regular file, 48 distinct synthetic records left 48 pending, beyond the 32-record flush threshold. They triggered 17 count-based flushes. |
| 11 | A Share operation admitted after `shutdown()` ran and returned successfully. |

No production source, packaging settings, or permanent test suite changes were made. The audit does not establish runtime frequency, absolute latency, peak RSS, or release-candidate behavior. It used generated inputs and temporary packages, with no real-window capture, full test lane, signed-app verification, or camera-quality measurements.
