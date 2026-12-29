# Kromora storage policy

> Current contract. What is canonical, what is a cache, and what a backup must keep.

This document is the current runtime authority for package ownership and data safety; historical format proposals do not override
the behavior described here or in the shipped code.

This is the runtime storage contract for the portable library cutover. A path is not authoritative
because it happens to be under a familiar directory: the owner and lifecycle below determine what a
backup must preserve.

The portable package is the only production library source of truth. Folder selection, Photos, and
removable-volume selection are import sources. The local index and device caches are projections.
Existing standalone `EditStore*.store` files and legacy standalone locations are left untouched and
are not opened as a fallback or alternate authority.

| Artifact | Canonical owner | Location | Lifecycle | Backup / restore |
| --- | --- | --- | --- | --- |
| Package manifest, membership/catalog summaries, asset records | `PortableLibraryPackage` | `~/Pictures/Kromora Library.kromoralibrary/manifest.json`, `Catalog/`, `Assets/` | Durable; transactionally committed | Required; a copy must include it, and the local index is rebuilt from it |
| Managed originals | `PortableLibraryPackage` | Package `Assets/<shard>/<asset>/Original/` | Durable; copied on import | Required; a copy must include it |
| Supported metadata and XMP foreign packets | `PortableLibraryPackage` | Package `Assets/<shard>/<asset>/Metadata/` | Durable, revisioned when interoperable metadata changes | Required; a copy must include it |
| Edit revisions and embedded Look bytes | `PortableLibraryPackage` | Package `Assets/<shard>/<asset>/Edits/` and content-addressed `Looks/` blobs | Durable and immutable by revision | Required; a copy must include it. An edit never depends on the external Look browser |
| Latest presentation frame (one 2048 px preview per asset) | `LatestPreviewFrameStore` | Package `Derived/Previews/<asset-hash>.kframe` | Optional package-derived cache; one atomically replaced envelope per asset, 1 GB LRU cap, safe to delete and regenerate | Optional; a copy may omit it and it regenerates |
| Packed thumbnails | `ThumbnailFrameStore` (actor facade over `PortablePackagePackedThumbnailStore`) | Package `Derived/Thumbnails/` | Optional package-derived cache; at most two live records per asset (`original` and latest `edited`) under stable asset-UUID keys; a replacement appends bytes and moves the index pointer; compacted during maintenance | Optional; missing, stale, or corrupt records regenerate from originals and never block open |
| Recovery journals, transaction staging, quarantine and audit | `PortableLibraryPackage` | Package `Recovery/` | Package-local recovery boundary; journals/staging are removed after commit, while quarantine remains until reclaim/restore | Recovery is resolved before open; transient `Recovery/` journals and staging are not required in a copy |
| Persisted edit intents (accepted but unacknowledged edits) | `EditDocumentStore` + `EditPersistenceCoordinator` | Package `Recovery/EditIntents/<asset-hash>.json` | One checksummed record per asset; written durably before the canonical edit save is attempted, removed on acknowledgement, replay, or explicit discard | Local recovery state only; never required in a copy and excluded from verified transfers like other transient `Recovery/` state |
| Library query/index projection | `LibraryIndexProjection` | `~/Library/Application Support/Kromora/Indexes/<library-id>/LibraryIndex.store` (legacy Mac path route) or `Indexes/<instance-id>/LibraryIndex.store` (instance route) | Rebuildable projection; never package truth | Optional; rebuilt from membership shards when missing or stale |
| Local instance registry | `LocalLibraryRegistry` | `~/Library/Application Support/Kromora/LibraryRegistry.json` (the container equivalent on iOS) | Device-local operational record; instance identity, roots, and active selection | Not package data and never transferred inside a package; a restored device registry is validated against each package's logical ID before opening |
| App-local instance packages | `LocalLibraryRegistry` + `PortableLibraryPackage` | `~/Library/Application Support/Kromora/Libraries/<instance-id>.kromoralibrary` (the container equivalent on iOS) | The writable local copy of a logical library on this device | The package directory itself remains the portable, transferable artifact |
| External (Mac-chosen) instance roots | `LocalLibraryRegistry` | The registered package path plus its volume/file identifiers | The existing Mac library choice, recorded as one registry entry per real root | Resolved by bookmark/path identity; a renamed root in the same folder is re-adopted, a replacement at the same path is refused |
| Launch hints | `LaunchHintsStore` | `~/Library/Application Support/Kromora/LaunchHints.json` | Device-local, bounded, atomically replaced operational hint; safe to delete and regenerate | Excluded from backup; never required to open or navigate the package |
| Export and transfer job ledger (iOS only) | `ExportJobLedger` | `Application Support/Kromora/Jobs/` in the app container: `ExportJobLedger.json` and `Staging/` | Device-local record of unfinished jobs and their staged files; safe to delete, which only loses the ability to resume | Excluded from backup; never part of a package |
| Edit revision reads | `EditDocumentStore` (no retained edit values) | In memory only for the duration of a load or save; no production standalone edit database is authoritative | Nothing to rebuild: each load validates and decodes the package's native/XMP revision pair | Not required; edits are restored from package sidecars |
| GPU/Core Image/Metal render caches and transient render intermediates | `RenderEngine` | Process memory and system cache boundary as applicable | Device-specific and disposable | Never required; recreated on demand |
| Mask rasters | `MaskStore` | `~/Library/Caches/Kromora/Masks/<asset-hash>/` | Rebuildable device cache; mask recipes remain in edit revisions. One directory per asset (deleting an asset or a batch is one directory delete each, no scan); 2 GiB / 30-day cap with LRU eviction, superseded provider/source variants dropped after 24 h unused, interrupted two-file writes reclaimed after 1 h; trimmed in the background at low priority | Optional; missing or stale rasters are cache misses |
| Photo analysis and incomplete analysis | `PhotoAnalysisCache` | `~/Library/Caches/Kromora/PhotoAnalysis/<asset-hash>/` | Rebuildable and source-keyed; same per-asset layout and background trim as masks, 128 MiB / 90-day cap, entries from any other `AnalysisVersion` dropped | Optional; stale analysis is discarded/recomputed |
| Current-edit measurements | `CurrentEditMeasurementCache` | `~/Library/Caches/Kromora/CurrentEditMeasurement/` | Rebuildable, edit-specific device cache | Optional; recomputed from the current edit |
| User-visible exported images | `ExportCoordinator` | Configured folder, otherwise `~/Pictures/Kromora Exports/` (created when the export panel opens) | User-owned output; never hidden Application Support | Finder/Time Machine/iCloud behavior follows the chosen folder; Kromora does not claim it as package data |
| User-created/imported reusable Looks | `LUTLibrary` | Configured folder, otherwise `~/Pictures/Kromora Looks/` | User-owned output; visible and independently reusable | Finder/Time Machine/iCloud behavior follows the chosen folder; edits remain safe through embedded Look bytes |
| Active library choice | `ActiveLibrarySelection` (`KromoraSettings`) | `UserDefaults` security-scoped bookmark (`Kromora.settings.activeLibraryBookmark`) | Selects which package the next launch opens; absent means `~/Pictures/Kromora Library.kromoralibrary`. Never moves, copies or deletes a package | Not required; reselect the package on another Mac |
| Preferences and security-scoped bookmarks | `KromoraSettings` / workflow owners | `UserDefaults` | Operational configuration, not library content | Not required for package portability; users may need to reselect external folders on another Mac |
| Import/save scratch files and partial export files | Coordinating workflow | System temporary directory or destination-adjacent `.partial` file | Transient; removed on completion/failure | Never required; cancellation cleanup is best-effort |

The `~/Pictures/` paths above are the Mac defaults. On iOS the default library package, exports and Looks live in the app container's `Documents/`, because a device does not allow creating a `Pictures` folder there.

Both frame stores accept and retain frames only when the frame identity and its signature refer to
resolved source identities. A browsing placeholder contains no source-byte fingerprint, so writes
with one are skipped; legacy placeholder records become misses and are removed when read or during
bounded, background-priority idle sweeps. Sweeps inspect at most eight records per tick and yield
to visible frame work. These records are optional presentation caches and are never package truth.

## Latest presentation frame

`Derived/Previews/` holds at most one `<asset-hash>.kframe` per asset, named from the portable asset
UUID only (never a path, URL, or source fingerprint), so a replaced source overwrites its
predecessor. Each file is one envelope — magic, `storageFormatVersion`, bounded header length, JSON
metadata, JPEG — written atomically, so a crash can never pair new metadata with an old raster.
Every length is validated against the file size before any buffer is allocated.

- **Two independent versions.** `RenderPipeline.pixelEpoch` changes when identical inputs would
  render different pixels; it is stored in each frame's `FrameSignature`, and a mismatch makes the
  frame *stale-compatible* (shown, then refined once). `PresentationFrameEnvelope.storageFormatVersion`
  changes only when the container cannot be decoded; a mismatch is a per-entry miss. Neither value
  ever wipes the directory.
- **Working space.** `FrameSignature.workingSpace` is part of the frame's identity, and the Display
  P3 release (KRMA-1121) raised `pixelEpoch` to 37. A frame or packed thumbnail written by an
  sRGB-era build therefore classifies as stale rather than exact: an sRGB raster is still
  presentable inside P3 and is shown once while the P3 frame is rendered, and a P3 raster is never
  shown under an sRGB working space. No file is rewritten or wiped by the flip. KRMA-1174 raised the
  epoch to 40 the same way, because global Exposure on a RAW now renders through the decoder. KRMA-1175 raised it to 41 for the
  same reason: global Luminance noise reduction on a RAW now renders through the decoder. KRMA-1180 raised
  it to 42 because Apple ProRAW Exposure now maps one slider stop to one decoder stop.
- **Prerelease reset procedure.** Saved edit revisions are value documents and are not re-rendered or
  converted; prerelease libraries are not guaranteed to look the same under Display P3 (slider math
  now runs in extended linear P3, and every raster is P3). When that matters, quit Kromora and
  create a new library package, or delete just the package's `Derived/` caches (previews and
  thumbnails rebuild from originals). Kromora never deletes a library or originals automatically.
- **Damage is per entry.** A corrupt or truncated file is removed and reported as a miss; an
  unsupported container version is ignored until the next write replaces it. No error reaches
  presentation.
- **Budget.** The 1 GB cap is enforced incrementally from an in-memory index loaded off the main
  actor on first use (construction performs no I/O). Eviction is strict LRU within a session except
  for pinned assets (the active photo). A hit refreshes recency in memory; the file's modification
  date, which the next launch reads back as recency, is rewritten at most once per
  `LatestPreviewFrameStore.recencyPersistInterval` (five minutes) per asset, so order across launches
  is accurate to that interval. Writes coalesce per asset and run at user-initiated task priority. The named
  `LatestPreviewFrameStore.maxSettleToDiskDelay` is two seconds from the first queued frame; a newer
  settle replaces the queued frame without moving that deadline. With successful local storage, the
  newest canonical frame therefore reaches disk within two seconds of entering the store's queue.
- **Replacement.** The complete envelope is staged beside its destination and published with an
  atomic rename. Interruption during staging leaves the previous file intact; interruption during
  rename leaves either the previous complete frame or the new complete frame readable.
- **Write failures.** A failed publish is retried once. A write that still fails is dropped without
  reaching the caller, and the next render produces the frame again. Each failure is counted in
  `LatestPreviewFrameStore.writeDiagnostics` with a fixed reason (for example `noSpace` or
  `readOnly`) and the retry outcome. The `frame-cache` log reports at most one line per
  `LatestPreviewFrameStore.writeFailureReportInterval` (60 seconds). It carries counts and reason
  labels only, never a path.
- **Legacy files.** `preview-*.jpg` and the old `version` file are never read. They are deleted a few
  at a time after the index loads, off the main actor.
- **Truth.** A frame is a hint for presentation only. It is never used for export, masks, analysis,
  or full-resolution work, and deleting all of `Derived/Previews/` costs render time, never
  correctness.

## Packed thumbnail frames

`Derived/Thumbnails/` stores at most the live original and latest edited frame per asset. Writes
coalesce by stable asset key and rewrite the packed index once per batch: after 250 ms with no new
write, at 32 pending records, on an explicit flush, or at the two-second maximum pending age
measured from the first write in the batch. The age deadline is fixed while the batch receives more
writes, so continuous activity cannot keep settled frames in memory indefinitely. Under a successful
cache write, the newest batch has a two-second maximum in-memory loss window; count-triggered writes
may publish it earlier. A failed append keeps the batch pending and leaves the last published index
as the readable state. Retries back off from two seconds, doubling per consecutive failure, to a
60-second cap; writes that arrive during a backoff neither attempt a write nor restart a timer. While
writes keep failing, the queue holds at most 128 records and 8 MiB of encoded raster bytes. The
oldest records are discarded first and regenerate from package originals when next requested. These
limits apply through shutdown, which makes one explicit attempt. These frames remain disposable cache
data and can always be regenerated from package originals.

Retention on disk is bounded by `ThumbnailStorageBudget` (KRMA-1317). macOS keeps the pre-existing
behavior — the in-memory thumbnail cache holds 256 entries / 32 MiB and the packed store is
unbounded. On iOS the budget is selected from the P0-09 device RAM tiers and caps both the
in-memory cache and the live packed index (entries and addressed bytes); after each successful
append, and whenever `trimCleanCache()` is called, least-recently-used live records (by session
write/read order) are evicted until the caps hold. Evicted frames are clean cache misses that
regenerate from package originals; their pack bytes become reclaimable space for the maintenance
compaction above. Records still pending a write are never trimmed — they are bounded by the
128-record / 8 MiB pending limits instead. The iOS numbers are provisional P0-09 hypotheses inside
the per-tier total cache ceilings and are revised only with B5-02 device evidence.

Packed thumbnail keys embed the raster long edge (`<asset hash>-o1200` / `-e1200`). The Library
grid's square `.fill` cells of up to 300 pt need 600 px on the short side at 2×; supporting a 2:1
frame therefore requires a 1200 px long edge. This retains the whole frame for fitted/editor first
frames while providing enough pixels across the square crop for wide and tall source ratios. Small
sources and crops remain at their available dimensions and are never enlarged by thumbnail decode or
rendering. Records under older `-o900` / `-e900` keys are never read under the new keys: they behave
as cache misses and regenerate from package originals. Their bytes may linger until the pack is
rebuilt. The `originalThumbnail480` / `editedThumbnail480` kind names remain persisted identifiers;
no package format version changes.

## Local library instances

A logical library (`manifest.libraryID`) and a local instance are different identities. Verified
copies of one logical library keep the same logical ID on every device, and each device copy gets
a fresh instance ID recorded only in the device-local registry above — never in the package
manifest or the canonical checkpoint. Two instances of one logical library therefore have
distinct roots and distinct instance-keyed indexes, and opening or editing one never reads or
writes the other's projection.

Registration happens only after the package has been validated (manifest plus every membership
shard, and the expected logical ID when the caller supplies one); a failed validation registers
nothing and leaves the active selection untouched. Opening by instance ID resolves through the
registry first: a missing root fails closed and is never recreated as an empty library, and a
different logical library found at a registered root is refused as displaced. Writable app-local
instances must live under the app-owned `Libraries/` root, so a provider-backed location is
always an import/export source, never a writable instance root. External entries exist only for
the established Mac library choice and are matched by volume/file identity. The first instance
open seeds its index from the legacy logical-ID index without deleting it; membership
reconciliation still decides every entry, and a missing, foreign, or corrupt instance index is
rebuilt from the membership shards.

Writer ownership has two policies, selected by opening route. The established Mac lease keeps
its `manifest.lock` heartbeat info file (180-second expiry; a conclusively dead same-host
writer is recoverable early, an expired lease under a live or unverifiable writer only after
explicit confirmation). App-local instances and the mobile default (the iOS starter package at
`Documents/Kromora Library.kromoralibrary` in its container, KRMA-1411) opened on iOS instead take the session-lifetime
OS lock (KRMA-1316): an exclusive non-blocking `flock` on the open package directory held for
the whole writable session, a process-local registry keyed by the directory inode, and a fresh
owner token in the `manifest.lock` witness. Elapsed time never revokes that ownership — a
suspended holder is still the owner — journals recover under the lock before the session loads
canonical state, and every transaction step (including staging) revalidates the token, instance,
root inode, and witness before touching package bytes. If ownership cannot be established
conclusively — a busy lock, a malformed or foreign witness, a legacy Mac lock, a replaced or
symlinked root, unavailable storage — opening or writing stops instead of guessing. The two
policies are fail-closed toward each other: a Mac heartbeat lock is a recovery stop for the
session policy at any age, and a session witness (left only by a crash, since clean release
removes it under ownership) denies the Mac lease rather than being broken or expired away.
A Mac acquisition also never waits indefinitely on the directory lock: a session holds it before
publishing its witness, so with no lock file the Mac route retries briefly and then reports the
session lock as held (KRMA-1383).
The one exception is the upgrade of the mobile default: under its lock, a heartbeat file with
no host identity or process start time (what earlier iOS builds wrote) is replaced by the
session witness. The registry records no absolute path for that entry, because iOS can move the
app's data container across updates and restores; it is identified by its logical library ID.
Journal backup paths are recorded relative to the package root, so a dirty package relocated
as a unit still recovers at its new location; older journals with absolute in-root backup paths
remain readable while the package stays at its recorded root.

### Background suspension and foreground revalidation (KRMA-1324)

Suspension is not death, and elapsed time alone never transfers ownership. On backgrounding,
foreground admission closes first; accepted edits and culling state then drain (the checkpoint
below), and only a drained checkpoint suspends the lease: a heartbeat lease is released after
renewal stops, while a session-lifetime lock stays held for the whole session — its kernel lock
is precisely how a suspended holder differs from a dead one. Writes attempted while suspended
fail with `suspendedForBackground`, a distinct error that latches nothing: queued culling
changes stay dirty and retry after revalidation.

On foregrounding, ownership is verified before admission reopens. A held lease renews; a
suspended session-lifetime lease revalidates identity, inode, witness and storage availability
(unavailable storage — the protected-data analogue — pauses writes without latching loss); a
released heartbeat lease reacquires, recovering our own expired lock (same owner token, same
process) when a long suspension outlived it. A conflicting writer's lease is never taken back:
admission stays paused with acknowledged data untouched until a later foreground return
reacquires successfully. Edit snapshots accepted while admission is suspended are retained
pending without persisting intents or attempting saves, and drain on reopening. Actual
suspension, termination and lock-screen behaviour on hardware remains the B5-03 qualification.

## Durable edit checkpoints and recovery intents

An accepted edit is in exactly one of three states (KRMA-1320). **Pending** covers a snapshot the
coordinator has accepted — queued, in flight, retained after a failed save, or persisted as an
intent — but not yet committed. **Acknowledged** requires the canonical package transaction to
commit; only then is the intent file removed and the edit reported saved. Queueing an edit, writing
a staging file, or persisting its intent never acknowledges it.

Before the coordinator attempts the canonical save it durably persists an intent under
`Recovery/EditIntents/`: the portable asset ID, a stable operation UUID, the expected base revision
(the asset's current edit revision the proposed document was derived from), the proposed document,
and a checksum over all of it, published with the same checked-sync primitive as the transaction
journal. The commit re-validates the expected base inside the package writer lock and stamps the
operation ID into both the new revision envelope and its history pointer, in the same transaction.
Coalescing supersedes keep the operation and base but re-persist the newest document before saving,
so a crash can never replay a superseded value.

Replay runs under the writer lease after journal recovery, before the new session's first save
(immediately at library bind, and again as a precondition of the first drain). For each intent:
if its operation ID is already recorded in the asset's history, it was applied before the crash —
the intent is removed and no second revision is written. If the asset is still at the expected
base, the intent is applied exactly once through the normal acknowledged-save path (including Look
pinning) and removed only after that commit. If the base has moved, the asset is missing, the
schema is unsupported, or the checksum fails, the intent is retained on disk and reported as a
conflict; the newer acknowledged revision is never overwritten by stale replay. A failed intent
write (disk full, protection denied) acknowledges nothing and leaves the snapshot pending in
memory, reported as a failure. Explicitly discarding unsaved edits (Quit Without Saving) removes
their intent files with them, so a discarded edit cannot resurrect on relaunch. Intents are local
recovery state inside `Recovery/`; a verified portable copy is taken only from acknowledged package
state and never carries them.

When a later live edit is accepted on an asset whose retained intent has a moved base, the
conflicted record is moved to `Recovery/EditIntents/Conflicts/<operation-uuid>.json` before the
per-asset intent slot is reused. Conflict records remain available for inspection and are included
in replay conflict reporting; acknowledging the newer edit does not remove them. A user or future
recovery flow must explicitly resolve or discard a quarantined conflict.

## Resumable export and transfer jobs

On iOS, staged exports and verified transfers are recorded in a versioned ledger beside, not inside,
the library packages. The Mac writes exports straight to the chosen folder and keeps no ledger.

- A batch records its admitted edit documents (which name the Looks) before the first render, then one
  receipt per item. A relaunch renders only `pending` items and removes any staged file without a
  receipt. A job is offered only while its own library is open.
- An `addingToPhotos` intent is written before PhotoKit is called; without it nothing is sent. An
  intent that survives a relaunch becomes `needsConfirmation`, and only the user can add it again or
  skip it. Nothing is delivered automatically, and add-only access is all that is used.
- An interrupted export transfer removes its own partial files (named from the job ID) and is
  retryable after the folder bookmark is revalidated; a published archive counts as complete. A
  restore fixes its instance ID before it starts, so a retry cannot create a second copy.
- A corrupt ledger is treated as empty and unowned staging is removed. A ledger written by a newer
  version is left untouched.

Running these jobs in the background is not part of this contract.

## Moving or backing up a library

Verified snapshots and restore are implemented in the package layer (`PortableLibraryBackup`,
`PortableLibraryRestore`); the manual Finder copy below remains supported for a quit, unwritten
package:

1. Quit Kromora so no writer holds the package.
2. Copy the `.kromoralibrary` package in Finder. Time Machine already covers `~/Pictures`.
3. To use a copy, place it at the default path (`~/Pictures/Kromora Library.kromoralibrary`) or
   choose it in Settings > Choose Library…; the choice applies on the next launch. Kromora does not
   register as a Finder opener for the package, so double-clicking it does not open it.

Restoring a manually copied package is the same copy in reverse. The local index and caches
rebuild from the package.

### Verified snapshots (`PortableLibraryBackup`)

A snapshot is a point-in-time copy of the canonical bytes only — manifest, membership shards,
asset records and embedded originals, edit revisions and XMP sidecars, Look blobs, and
`Recovery/Quarantine/` retained trash — captured under the package writer lease after pending
edits are flushed and transaction recovery has run. A live writer (session or lease holder) is
refused rather than bypassed; dirty transaction/staging state after recovery refuses the
capture. Files are hash-verified as they copy into private sibling staging, the staged package
must pass the same semantic validation as the source (embedded-original fingerprints,
revision/XMP agreement, Look hashes, retained-trash graph), and the source is re-inventoried to
prove it did not move mid-capture. Only then is staging renamed to a destination that did not
already exist; destinations are never overwritten, and interrupted staging is recognized by
marker and replaced — never published — by the next capture. `Derived/` and other projections
never travel. The result carries the version-1 canonical checkpoint digest (SHA-256 over the
length-framed logical ID and each file's path, size and digest), which two copies of the same
bytes reproduce on any device.

### Verified restore (`PortableLibraryRestore`)

Restore validates the snapshot, copies it with the same hash and semantic gates into owned
staging on the registry volume, rebuilds the index for the new instance, publishes by exclusive
rename to the new instance's canonical root, and only then registers it. The logical library ID
and every asset/revision ID are preserved; the instance ID is freshly allocated, so restoring
the same snapshot twice yields two distinct instances. Restore never replaces or deletes an
existing instance — same-logical-ID or otherwise — and never changes the active selection;
selection stays an explicit act. A write-ahead intent in `RestoreIntents/` makes a crash around
publication or registration recoverable: `recoverPendingRestores` registers a candidate that
still verifies to its intent checkpoint, rolls back an unpublished one, and preserves anything
mismatched untouched. `PortableLibraryBackup.comparisons(for:in:)` reports each same-logical-ID
registry instance as `identical`, one-side-changed or both-changed against the last common
verified checkpoint recorded in provenance, or `noCommonBaseline` when none is known — the
divergence evidence transfer UI presents without ever merging or overwriting.

## What a copy must keep

> The verified snapshot/restore path above enforces this contract in code; the manual copy is
> held to the same must-keep set by the "Backup / restore" column of the matrix.

Canonical components are the manifest, catalog, originals, metadata, edit revisions, and Look blobs.
Previews and thumbnails under `Derived/` are optional, and transient `Recovery/` journals and staging
are not required in a copy. A missing cache, stale index, or incomplete analysis must never make a
package fail to open.

Finder and Time Machine see the package as an ordinary Pictures package and therefore copy whatever
package-derived files happen to be present. iCloud Documents sync is out of scope; if a user puts a
package or an export/Look folder in an iCloud-managed directory, macOS/iCloud owns that behavior and
Kromora still treats only the package's canonical components as required. On restore to a clean
profile, the package is validated and the local index is rebuilt from membership shards; GPU,
preview, thumbnail, mask, analysis, and current-edit caches are regenerated as needed.

No production package operation reads or writes the legacy Application Support library folder,
standalone edit store, or hidden standalone Look folder as an authoritative copy. Those paths remain
untouched for support/disposition purposes.

## Membership summary source identity

Each live membership summary stores the complete `PortablePhotoSourceFingerprint` from its asset
record: content hash, source revision, decoder version, and optional decoded geometry. This field is
denormalized package truth for browsing, not a second authority. It lets the launch index and grid
construct the exact same `PortablePhotoIdentity` as Edit without opening every asset record. The
membership shard and asset record are updated in one package transaction when import or source
replacement changes identity.

Older packages decode a missing fingerprint as `nil`; the package format version does not change.
After the library index is published, a background, resumable repair reads missing records with at
most two concurrent reads and commits fingerprints in small transactions. Each committed batch is
valid on its own, and a later launch resumes the remaining summaries. Within one package session,
three consecutive failed attempts stop the repair from retrying the same unreadable record; a
committed batch resets that failure count. The disposable local index round-trips this optional
field and can always be rebuilt from the membership shards. The summary field is rebuildable from
`asset.json`, so a missing or stale summary remains safe and is repaired without making the package
unavailable.

## Warm index reconciliation

Every open that finds a disposable index reconciles it against the membership shards, and the result
equals a rebuild from membership. A live entry takes its whole membership summary (rating, flag,
label, presented geometry, source identity, and capture metadata), so a lost index write cannot leave
any of them stale. The pass reads shards only and never opens an asset record. Presented ratios that
were resolved from originals for the first page are projection-only until the repair pass commits
them, so they are removed before the index is written.

## Membership summary presented geometry

Older packages also decode a missing `presentedAspectRatio` as `nil`. Once the package index is
published, Kromora checks that already-loaded projection and schedules a lowest-priority,
background repair only for shards with live summaries missing this field. The repair reads each
current edit sidecar, merges only the ratio into a fresh membership shard, and commits one shard per
transaction. Each committed shard is valid on its own; cancellation or interruption leaves the
remaining summaries for the next package open. Successful batches update the disposable index and
current grid cells through ratio-only deltas, without reopening asset records or requesting new
thumbnails. The repair is automatic and idempotent: once all live summaries have the field, later
opens skip the work.

## Membership summary capture metadata

Older packages also lack the optional `captureSettings` (focal length, ISO, aperture),
`coarseLocation`, and `captureDateISO` summary fields that back the Library facet sidebar. Import
fills them for new photos; for existing packages a resumable, background-priority pass runs after
the other summary repairs, one membership shard per job, merging into a freshly read shard under the
writer lock. A still-missing field is the durable resume marker, unreadable originals stay missing,
and an interrupted open continues at the remaining shards. Coarse location is a one-degree grid cell
rounded on-device; precise GPS is never copied into the index. The field definitions are in
[Package format](package-format.md). The package format version does not change.

## Virtual copy originals

A virtual copy stores its own full copy of the original under its own `Assets/<shard>/<asset>/Original/`,
so each copy adds the original's size to the package. Shared originals between a source and its
virtual copies are not planned for the MVP.

## Photos originals

Photos import reads the original `PHAssetResource` (`.alternatePhoto` RAW for RAW+JPEG pairs, else
`.photo`) through `PHAssetResourceManager` with network access allowed; it never uses the edited
`.fullSizePhoto` rendition. `OriginalFileTypeCheck` compares the filename extension with the bytes'
magic number: a mismatch (for example JPEG bytes named `.ARW`) is flagged in the review sheet and
skipped at import with a per-item message, never stored as an original. Files imported before this
check can be re-imported from Photos; originals are not rewritten automatically.
`PortableLibraryPackage.scanOriginalFileTypes()` is the read-only diagnostic for them: it reads each
embedded original's leading bytes (the whole file only for a RAW-named TIFF header), and lists the
affected asset, the detected format, and re-import guidance. It never hashes, rewrites, or deletes.

## Managed file imports (Files, folders, cards)

File-backed imports — the native picker, folder import, removable-media selection, and redeemed
drops — validate each source before any package copy (`ManagedFileAdmission`, run by
`PortablePackageImporter` when the entry point sets `validateFileSources`): the file must be a
readable, non-empty regular file (symbolic links are refused), its extension must agree with its
magic bytes (`OriginalFileTypeCheck`), ImageIO must report a supported type with valid geometry,
standard stills must pass a bounded thumbnail decode probe, and a RAW name must carry RAW identity
(a RAW UTI or DNG metadata) with a decoder graph. A refused file is a per-item failure that stages
nothing; the staged copy's SHA-256 remains the published identity. Folder enumeration likewise
skips symbolic links and file packages (including other libraries), never descends through them,
and is bounded (`PackageSourceImportCoordinator.maximumFolderImportFiles`).

Before a batch starts, the importer preflights free space on the package volume against the
batch's total source bytes (assuming no clonefile benefit); an insufficient batch is refused whole
with `PortablePackageImportError.insufficientSpace` before any transaction begins. A disk-full
failure during staging instead fails only that item. Security-scoped access is owned by the import
operation until its terminal outcome and released exactly once on every path; the iOS Files picker
(`UIKitFileDialog`) starts each picked URL's scope, retains readable in-container URLs that need
no scope, and drops URLs that are no longer readable.
Actual File Provider, cloud-placeholder, and card behavior on hardware remains B5-04 qualification.
