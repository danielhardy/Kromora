# Mobile library transfer, instance identity and storage (P0-06)

Decision proposal for KRMA-1298, 21 December 2026. This is the Phase 0 design for v1.2.
The current [storage contract](../architecture/storage.md) governs shipped Mac builds. The product
roadmap requires explicit, verified whole-library transfer between Mac, iPad and iPhone, including
independent offline edits. Transfer is a point-in-time copy. CloudKit semantic reconciliation is a
separate milestone. See [P0-05](mobile-package-durability.md) for the local ownership and durability
prerequisites and the B5-03 procedure.

## Audit and decision

Audited revision `e29a83df616edfe5b8c7d71f2e722905851b620d`. Reviewed the approved universal-app
plan (sections 1–11, P0-06, P2-01/03/10/12/14–16 and B5-04), `PortableLibraryPackage`,
`PortableLibrarySession`, `PortablePackageTransaction`, `PackageOpening`, `PackagePath`,
`KromoraStorage`, `LibraryIndexProjection`, package-native trash, edit sidecars, tests and ADR-936.
The plan was available in the primary checkout at `.context/plans/2026-12-17-ios-ipados-universal-app-plan.md`.

`PortableLibraryBackup` and `PortableLibraryRestore` mentioned in the plan are historical models.
KRMA-1228 (`37cd0a5e`) removed them and their tests from the product; the full implementation and
associated tests remain available at `3b0bfbd3`. The validation oracle survives under
`Tests/KromoraKitTests/Support/PortableLibraryValidation.swift`. Reviewed the historical backup and
restore sources rather than reverting that removal.

| Historical behavior | v1.2 decision |
| --- | --- |
| Flush pending edits, acquire lease, recover, validate, inventory files, bounded copy/checksum, validate staged result, rename publication | Reuse this sequence with the session-owned mutation barrier and P0-05 fencing. |
| Excludes all `Recovery/` from inventory | Correct to include `Recovery/Quarantine/`, including recoverable originals, edits and foreign/support packets. Exclude only classified transient recovery state after recovery. |
| `validateCanonicalReferences` uses a scrub that skips tombstoned entries | Expand read-only validation to retained trash, full pointer graph and reclaimed tombstones. Checksums verify transport, semantic validation verifies the package itself. |
| Incremental previous-copy/staging reuse, including hard-link fallback | Initial release uses private independent staging and streamed copy, optionally a qualified local APFS clone. No hard links or path-based reuse. Reuse only a verified byte-identical checkpoint with explicit job ownership. |
| `restore` renames active package aside, candidate into its place | Default restore/import creates a distinct registered instance. Selection is separate from copy publication. Retain existing instance through explicit recovery or replacement. |
| Manifest compatibility fields exist but current `validateManifest` only checks positive version, shard geometry and nonempty version strings | Add actual supported-format, recovery-version, minimum-reader/writer and required-feature admission. Current old readers cannot enforce this policy. |

Choose **a single-file, verified, store-only archive for beta transfer**. Directory package behavior
across providers could not be established with unattended local filesystem tests. Use the existing
`.kromoralibrary` directory and `com.kromora.kromoralibrary` UTType for the normal package, including
Mac's existing quit-and-copy route. Add a distinct exported archive type, provisionally
`com.kromora.kromoratransfer` / `.kromoratransfer`, for the explicit Files/export/share flow. An
imported archive always becomes a normal package in owned local storage. Keep unqualified direct
provider-directory import disabled in beta; a closed legacy directory copy can be accepted via
an explicitly tested local Mac path with the same staging/verification gates. B5-04 qualifies
providers for the archive and, separately, directory transport if offered. A single file avoids
provider-dependent directory enumeration/merge semantics and external writable locking. It does
not establish that any particular provider delivers the bytes reliably.

## Snapshot contract (P2-10)

1. Close admission of package mutations, including repair, import, history/culling, trash/reclaim and
   background maintenance. Drain or checkpoint every accepted mutation. A failure to persist
   pending edits aborts export with the existing pending/failure state visible. Resolve journals
   under the current writer's lifetime ownership; validate registered identity and session token.
   Require a clean transaction/staging area and no unapplied intent. An active writer cannot be
   bypassed by a second nominal backup lease, stale heartbeat or asynchronous callback.
2. Hold that session's exclusive mutation barrier across canonical enumeration and capture of the
   immutable local snapshot. For a closed Mac package acquire the exclusive lease before recovery
   and retain it for the entire capture. Verify original source fingerprints, membership, and all
   revision/Look references. If a source read, permission, protected-data check or sync fails,
   abort. No snapshot from a dirty root or a mix of different acknowledged checkpoints.
3. Copy canonical regular files and required directory structure to an owned private local
   candidate (same-volume staging). Check counts, SHA-256 per file, and semantic references.
   APFS copy-on-write is an optimization, not a capacity promise. With streaming, hold the barrier
   until all bytes are captured and independently verified. Chunk boundaries honor cancellation
   and token validity. If capture is slow, show the temporary write pause and progress. Reads of
   the prior committed state may continue under session policy. Release the mutation barrier only
   after the snapshot is immutable and registered as a job-owned checkpoint. Packaging/delivery
   from that snapshot can continue while the active source changes. Foreground is the initial
   mobile job policy. No lock, journal or unresolved intent travels to the recipient.
4. Encode the canonical inventory in a versioned archive. Before any success receipt, reopen the
   local completed archive, verify its entire inventory, exact bytes and package semantics. Sync
   the file and its parent, publish atomically to an unused local destination, then deliver using
   the platform adapter. If the provider permits reading the delivered object, hash the full
   provider copy and compare. Otherwise record local verification and provider delivery separately
   and explicitly require import verification at destination. A picker dismissal is insufficient
   proof of durable delivery. Keep the verified local archive until successful delivery or an
   explicit user discard. Retry delivery from the same verified snapshot.

| Component | Snapshot rule |
| --- | --- |
| `manifest.json`, all 256 membership shards, all active `Assets/` records and embedded originals | Exact canonical bytes, including unknown JSON members, tombstones, ratings, flags, labels, virtual-copy links and original source fingerprints. Empty `Assets/` is recreated for an empty/all-trashed package. |
| All durable native JSON edit revisions, XMP/foreign metadata, named snapshots, current/history pointers, all `Looks/` blobs | Exact bytes and paths, including intentionally retained unreferenced Look blobs and older retained revisions. No re-render or semantic reserialization during transfer. |
| `Recovery/Quarantine/` | Retained trash original/record/history and diagnostic packets are durable. Preserve exact bytes. Reclaimed originals are already absent; retain their membership tombstones. |
| `Derived/`, local indexes, launch hints, previews/thumbnails, analysis/mask caches | Rebuildable. Exclude from portable inventory (mask recipes remain in edit documents). |
| `manifest.lock` and stale lock markers, `Recovery/Transactions/`, `Recovery/Staging/`, local pending-intent/replay and job ledger, previous transfer metadata | Device-local/transient. Recover cleanly before capture; never redistribute. Local replay/transaction data is retained on source until durably resolved. |
| Unknown location or referenced/bookmarked original | Fail closed with repair/compatibility guidance if canonical status is uncertain. Do not silently drop unknown content or create a dependency on a host bookmark. Explicitly materialize/verify supported embedded originals before snapshot; an unresolved referenced source is unsupported. |

The old oracle visits live records only. A strengthened scrub must verify each active and retained
trash record's asset UUID/shard, embedded source path in its own asset directory, actual source hash,
metadata and history pointers, revision uniqueness/current pointer, schema, native/XMP agreement,
Look hashes, membership/tombstone consistency, orphaned entries and exact inventory. Quarantine
records currently retain original `Assets/...` locators. Resolve only the validated prefix into the
matching quarantine UUID directory and keep the stored bytes unchanged. Preserve loose diagnostic
packets in quarantine even when damaged bytes require a support path. The old package has no
explicit retained-versus-reclaimed tombstone disposition. If the entire quarantined directory was
lost, the historical schema cannot prove it was legitimately reclaimed. P2-03 must add explicit
transactional reclaim disposition or durable equivalent. Legacy ambiguous tombstones are reported
as such; preserve all present bytes, distinguish a legacy uncertain source from an intact verified
backup, never claim the absence was approved reclaim or perform automatic cleanup. Compare with
previous checkpoint when available. Missing/truncated content from an inventory is always fatal.

## Logical identity, local instance and provenance (P2-01/P0-10)

`manifest.libraryID` remains the logical UUID. Existing asset UUIDs, source revision/fingerprint,
edit revision identity, membership revisions, tombstones, content-addressed Look hashes and virtual
copy links are retained exactly. Numeric revision counters alone have no cross-copy ancestry meaning.
A new instance receives a fresh local UUID generated by the receiver. Local instance UUIDs survive
relaunch, move/rename within the supported local registry and backup/restoration of that device's
registry. A deliberate import/restore into another registry entry allocates a distinct instance ID,
even for a same-logical-ID snapshot. A transfer never adopts its sender's instance UUID as local
identity. New logical library creation allocates both IDs. Two devices restoring the same OS backup
may have the same historical registry UUIDs; identify a source by (installation ID, instance UUID),
with a newly provisioned installation identity on a different/restored device when detectable.
Checkpoint equality always relies on content even if provenance duplicates.

Keep instance identity outside `manifest.json` and the portable canonical digest. A versioned local
registry keyed by instance UUID holds logical ID, validated local root locator/resolved bookmark on
Mac, display label, committed registration state, and provenance. The registry, not the path or
name, establishes identity. Mobile root `Application Support/Kromora/Libraries/<instance>.kromoralibrary`
is relative to the current container. Existing Mac selected locations continue to open under the
legacy chooser with one registry entry for each real root identity; check volume/file identifier and
resolve renamed roots, refuse ambiguous duplicates or missing roots. Never auto-create an empty
replacement library because a registered root failed to open. Preserve manual Mac quit/copy, assign
a distinct local registry entry when a second physical copy is opened. Use local root identity,
not a sender's registry or security-scoped bookmark, to authorize writing. Move registry mapping and
selection atomically after safe session close. A root replacement requires explicit recovery.

Current `KromoraStorage.indexURL(for:in:)` and `PortableLibrarySession` key projection paths by
logical UUID and therefore collide on same-ID instances. Route index, lease ownership, active package,
launch/navigation hints, transfer/intent/job ledgers and projection repair by local instance UUID.
Validate index header against instance + logical ID + checkpoint/epoch and rebuild a legacy index
under the new instance path, without deleting it until the migration succeeds. Package-contained
optional frame caches already follow the root. Cross-instance shared content caches may only reuse
verified identical full content/render inputs (including history/document signature) and must never
use logical ID + revision number alone. Use same-instance job tokens to prevent stale render or
mutation publication across switch. Migration of local state is idempotent and journaled, retains
old selection for rollback, and does not modify canonical bytes just to assign identity.

Proposed provenance envelope (transfer-container schema independent of package schema):

| Field | Meaning |
| --- | --- |
| `transportVersion`, `inventoryEncodingVersion` | Strictly versioned interpretation and hash framing. |
| `libraryID`, `sourceInstanceID`, optional pseudonymous `sourceInstallationID`, source display label | Logical library and sender provenance. Names/dates are for display; do not include path, account, bookmark or host hardware serial. Legacy directory copy can have unknown source instance. |
| `snapshotID`, `capturedAtUTC`, `sourceCheckpoint` | Unique immutable snapshot, committed checkpoint time for display, exact canonical digest. Retrying same job keeps the ID; changed content creates a new snapshot. |
| `baseCheckpoint` or verified known ancestor checkpoints, `packageFormatVersion`, required reader/features | Optional lineage evidence, schema compatibility and readable import explanation. Unknown/missing lineage remains uncertain. |
| `entries` | Sort by UTF-8 path bytes; each entry is one canonical regular file with relative path, exact byte count (unsigned 64-bit), SHA-256 lowercase hex. Record necessary empty structures according to schema. |

Version 1 checkpoint is SHA-256 of a deterministic length-framed serialization of logical ID plus
ordered canonical `(path, byteCount, SHA256)` tuples. Transport metadata, sender identity, dates,
cache data and transfer completion records are outside this digest. Include manifest bytes and all
membership, metadata, original, revision, Look and quarantine bytes. The probe uses sorted-key JSON
inventory as an experimental deterministic encoding; formalize golden encoding fixtures before ship.
A difference in canonical bytes (including a maintenance/backfill or changed unknown field) is
conservatively a change. This is a byte checkpoint, not a semantic merge or a claim about who edited
what. Store last common verified checkpoint in the local registry receipt. Compare fresh digest of a
clean existing checkpoint under the mutation barrier, never a stale cached value. Unverified
provider metadata, timestamp, counter or claimed lineage is not sufficient ancestry evidence.

| Comparison against local instances | Workflow |
| --- | --- |
| No matching logical UUID | Stage, validate, register new instance, offer Open. |
| Same logical UUID and identical verified checkpoint, including trash and metadata | Show matching instance(s), open existing on choice, avoid another copy by default. If user explicitly wants independent duplicate, allocate new ID using same verified checkpoint. |
| Same logical UUID, one equals a recorded common verified base and the other's digest differs | Show which unchanged instance equals known base, source/capture and changed side. Register incoming as separate instance. Offer explicit selection. Neither side's history is overwritten. |
| Both differ from trusted common base, no common base or unverifiable ancestry | Label potentially divergent; keep both, no automatic merge, replacement or deletion. Offer Open and Export for either. Display differing counts/metadata where safely calculated, avoid claiming chronological ancestry. |
| Incoming digest matches one local instance but other divergent instances exist | Report exact matching instance and retain all alternatives in manager. |
| Invalid, unsupported, dirty, cancellation, duplicate local root or space failure | No new usable registration or active selection change. Existing instances and verified sources remain available. Explain concrete failure and retry/repair options. |

CloudKit later uses logical UUID, stable asset identity, immutable revisions and content hashes with
semantic causal relationships. Instance/provenance are local/source ownership facts; never use
instance UUID as a cross-device logical record key or consider byte checkpoint ancestry equivalent
to causal edit history. No synchronization of writable package directories through iCloud Drive.

## Archive and defensive staging (P2-14)

Use a small documented store-only container with magic/version, bounded inventory/header length,
header digest, canonical inventory and ordered raw file payloads. No path-bearing tar/ZIP extraction,
link entry types, permissions, directory renames or decompressor. Original RAW/JPEG data is often
already compressed, and predictable size and security are worth the overhead for beta. The probe
uses `KRMA-X01`, eight hex digits for inventory length, a 64-hex SHA-256 header digest followed by
JSON and raw bytes. The header in production also contains provenance and feature/version metadata
as above. Verify exact length, magic, schema, inventory hash, each file's size/hash and end-of-file
(no extra payload). An attacker can recompute SHA-256, so integrity proves an exact byte copy and
supports damage detection, not cryptographic sender authentication. Validate package records even
when all archive hashes agree. The archive is plaintext portable user content; use the OS/provider
security policy for delivery, and disclose that it contains originals including EXIF/GPS and edits.

Provisional v1 bound (probe): header ≤ 16 MiB, ≤ 100,000 files, ≤ 1 TiB aggregate payload, path ≤
1,024 UTF-8 bytes and each component ≤ 255 bytes. A file is bounded by payload and available volume
space. Payload expansion ratio is 1:1 by construction, cumulative size exact, checked integer
arithmetic for totals, offsets/alignment and multiplication. Explicit caps on directory depth,
component count (e.g. 32), manifest/sidecar record sizes, JSON nesting and field counts are required
in production. No decompressor in v1. Reject unsupported archive versions/encodings/links and
malformed or oversize headers before allocating payload storage. P2-14 must validate chosen limits
on the generated large-library fixture; if needed increase limits with streamed/paged inventory and
bounded collision indexes before beta, never unbounded JSON allocation. Report limit before starting
export and use the same admission limits on both platforms. No partial import of a giant archive.

- Stage external data into private, unique, same-volume local staging with coordinated limited
  security-scoped access. Treat provider URL as untrusted and possibly disappearing while read.
  Copy file-backed in bounded chunks (prototype 64 KiB, production tune with measured mobile
  budgets), check exact size/hash after copy, close access even on interruption. Never unpack from
  a directory controlled by another process or directly into an active package. Do not follow links
  or trust filesystem type/resource values alone while racing an external source.
- Preflight every path including original/metadata/history references. Reuse `PackagePath` lexical
  checks and package layout/identity rules. Reject absolute, backslash, NUL, empty, `.` or `..`
  component, invalid Unicode, duplicate paths, file/directory prefix conflicts, case and Unicode
  normalization aliases including ancestor directories, unknown roots, links, hard links,
  special/device files. Require regular-file payloads; never import xattrs, ACLs, executable bits
  or symlink targets. Canonical layout is allowlisted by format, including permitted future
  features only if understood. Directory input also rejects symlink and hardlink ancestors and
  entries even if they resolve within the package. `PackagePath` alone permits in-root symlinks
  and is not race-free. For production create private directories/file descriptors with exclusive
  creation, no-follow and descriptor-relative traversal, assert no alias/collision on target volume.
- Preflight aggregate lengths and volume budget, write each file via checked loop, synchronize it,
  validate hashes while streaming and verify read-back of the candidate. Perform full canonical
  schema/reference validation and index rebuild using newly allocated instance projection. Do not
  treat an empty/missing folder or package `open` alone as integrity evidence. No original transcode,
  no edit defaults on parse failure. Source may disappear during staging; fail with actionable
  permission/provider/download or cancellation diagnostic, retain old local packages.

## Restore, rollback and storage (P2-10/11/15/16)

State sequence `receiving → receivedVerified → extracting → candidateVerified → registered → selected`
with a versioned local job descriptor and unique intended instance ID. The first two states own
an independently verifiable local archive. Stage new package under a unique local scratch root on
the target volume, verify before acquiring the new instance's trusted lease. Sync all candidate
files/directories (P0-05 strict sync policy), then publish by same-volume exclusive rename into the
new instance path. Persist a write-ahead registry registration intent (instance, job, expected
logical ID/checkpoint and relative candidate/destination roots) before rename. Reopen and verify the
published root, rebuild isolated index and persist an atomic committed registry receipt before it
can be selected. Make registry update crash-recoverable across rename and receipt (no multi-file
atomicity assumption). Recovery examines owned descriptor and validated relative roots/digest. If
exactly one complete verified candidate/new root exists, resume registration idempotently. If both,
neither, wrong identity or validation failure, preserve user/recovery bytes, stop and diagnose.
Never reuse an old instance path. Arbitrary directories outside owned staging are never cleaned.

Do not switch the active selection until old session drains/checkpoints and new instance is
validated, registered and ready for ownership acquisition. Persist the new choice atomically with
session handoff, retaining the old choice as recovery intent; if new session cannot open, restore
old selection and old ownership under a fresh token. A crash after registration but before
selection leaves an available new instance and the old active instance. Cancel before publication
removes only unneeded job-owned scratch; after publication retain registered instance and report
selection state. Cancellation during registration reconciles the job before cleanup. Repeated
retry must be idempotent by job/instance ID. Hold verified input for retry if requested or if it is
the sole accessible copy. No automatic replacement. A separate user-confirmed **recover/replace**
may switch the active selection to a verified restored instance while retaining the old instance as
an accessible recovery copy. Only an independent explicit deletion flow may remove it after the
new copy is opened/verified and the user has understood local-only changes and backup state. No
exchange of live root directories or cleanup of a previous directory based solely on its name.

### Space accounting and backup policy

Show per-instance original bytes (including retained trash and virtual-copy independent originals),
metadata/revisions/Look and other durable recovery bytes, disposable cache/index bytes, and shared
scratch/jobs separately. Report available capacity by filesystem; distinguish logical bytes from
allocated bytes (APFS clones and sparse files can make these differ). Estimate upper bound with
no compression/clone savings. Let `C` = total canonical bytes, `N` = file/directory overhead and
filesystem block rounding (estimate from entry sizes and counts), `H` = header/framing, `A=C+H`,
`I` = estimated index, `R` = reserve for concurrent bounded jobs, metadata, journal/registry and
user/app safety cushion. Estimate additional peak free space on each involved volume:

| Job | Additional peak above existing content |
| --- | --- |
| Export capture plus encode | `C + N + A + R`; include another `A` if provider local staging duplicates the archive on same volume. Destination/provider needs at least `A` plus own overhead/quota. |
| Receive/extract/register | `A + C + N + I + R` if local archive needs download. If already in job-owned local storage, remaining requirement is `C + N + I + R`. Provider may retain another local cached `A`, budget if applicable. |
| Explicit replacement/recovery or migration | Same new-instance import budget plus any migration temp/backup copies and index rebuild. Old instance remains counted in existing usage until explicit deletion, so its size is never credited as newly free. |
| Mac directory copy import | Local snapshot/candidate `C + N + I + R` plus any needed staging duplication; require both source and destination capacity for intermediate operations where they share volume. |

Check available important-usage/free capacity and destination quota where exposed. Use checked
unsigned arithmetic, per-volume reservation in the job scheduler to prevent two admitted jobs
spending the same free space, recheck before each major phase and during chunks. Treat the estimate
as advisory; actual allocation/sync can fail (ENOSPC, quota, disconnection, write failure). Hard
fail before publication and retain valid source/old instance; retry only after capacity/access is
restored. No automatic deletion of originals, named snapshots, trash, old instances, unresolved
intents/journals or verified sole-copy archive to make room. Can reclaim bounded disposable caches
and known-abandoned scratch after owner/recovery checks. Large-library throughput, fragmentation,
clone benefit, overhead and memory cap require measurement in P2-12 and B5-04. No claim of instant
copy or guaranteed capacity based on clone success.

Mobile canonical package and local recovery/registry under backed-up Application Support, with P0-05
protection class on newly created and replaced files. Mark rebuildable `Derived/`, indexes, caches
and reclaimable transfer scratch excluded from backups; a received archive that is the only
accessible copy must be retained in protected durable job storage until imported or explicitly
discarded. Keep in-flight journal, backups and pending intent together for local crash recovery;
never split them via backup exclusions. Exported archives in Files are user-owned. Mac manual
quit/Finder copy and Time Machine remain supported under the current contract, but OS-managed backup
of an actively mutating package has no verified snapshot guarantee. Mobile OS backup/encrypted
restore and container relocation require B5-03/device qualification; registry and package may be
restored together, validate before opening and rebuild projections. App deletion removes app-owned
local instances. Reinstall/device loss recovery is from independently kept verified export or a
qualified device backup. Explain point-in-time and external retention in storage management,
transfer receipt and onboarding. Export alone does not protect edits made afterward.

## Format evolution and no-loss gates (P0-10/P2-03)

Keep format 1 canonical package for initial Mac/mobile transfer where all features are supported.
Registry migration and transport envelope are additive local/external schemas; instance IDs need no
manifest mutation. Current manifest minimum reader fields are not enforced by old builds, so
changing flags alone cannot protect an old Mac writer. Before enabling new required stages or records,
P0-10 must define format and recovery-version, supported minimum reader/writer numeric comparison,
required-feature allowlist and unknown optional JSON/XMP preservation across all writable coders.
Qualify unknown nested fields as well as top-level fields. A newer required feature stops open/edit/
render/export as applicable with version/update message. Never approximate unsupported rendering or
rewrite unknown records using default values. For older Mac clients provide only a separately verified
compatible copy if faithful representation is proven; otherwise require upgrade. The new archive CT
and explicit import version gate prevent accidental direct presentation of an incompatible package
as an old Mac library. An old app selecting arbitrary manually extracted or newer directory packages
can bypass that gate; do not ship incompatible format writes until the supported downgrade/reader
policy and safeguard are demonstrated. A schema bump without effective reader gating is insufficient.

| Fixture/version direction | Required acceptance |
| --- | --- |
| Current/older supported Mac format 1 → current mobile | Raw bytes and unknown members preserved, distinct instance ID, compatibility gate before write, rebuild index from 256 shards. Same logical/asset IDs and revisions. |
| Current mobile → same supported Mac | Same inventory checkpoint, named snapshots/current edit/XMP/Look/ratings/restorable trash survive, including independent edits and provenance. |
| Newer mobile/Mac → older supported reader | Known additive safe fields round-trip; required feature, recovery schema or minimum reader/writer beyond support rejects before mutation. Keep incoming archive and existing instances; show upgrade. Older release lacking admission must receive only compatible content. |
| Interrupted migration or newer app rollback | P0-05/P2-03 transaction migration with relative recovery paths and missing-manifest-gap recovery. Preserve pre-migration verified copy; publish new schema only after validation and durable commit. If downgrade incompatible, select prior verified copy explicitly and preserve newer instance. Test recovery retry and old/new samples. |
| Legacy reclaimed vs lost quarantine; incomplete history, unsupported reference or external original | Preserve available data, report uncertainty/critical defect, never invent a tombstone disposition, neutral document or assumed original. A transfer cannot repair a damaged package by dropping bytes. |

Automated no-loss matrix for P2-12/P2-14, plus device qualification below:

- Fixture includes empty library, many assets/large RAW, duplicate bytes/virtual copies, culling
  metadata, history/current pointer, multiple snapshots, embedded Looks, unknown JSON/XMP, retained
  trash and explicitly reclaimed tombstone. Compare inventoried byte digests and logical IDs before
  and after both directions, restore retained trash and selected snapshots and compare rendered
  pixels using compatibility gate. Rebuild independent indexes and verify selection.
- Two same-ID instances with identical content, one-sided change including metadata-only/trash,
  then independent edits to same asset/revision counters on both; confirm labels/equality choices,
  separate indexes/ownership and no conflation or overwrite. Repeat with missing/untrusted ancestry.
- Cancel/fail before and during source capture, delivery, extraction, verification, index rebuild,
  file/directory sync, exclusive directory publication, registry receipt and selection handoff.
  Inject disk-full, short read/write, permission/protection revocation, stale session, source change,
  process termination at each durable boundary and repeated recovery. After each compare all
  pre-existing checkpoints, verify no usable partial instance and no ambiguous receipt. Retry valid
  input once; stage cleanup touches only owned scratch. After publication selecting old or new remains
  possible and existing acknowledged bytes survive. Verify source stays available.
- Malformed magic/header/hash, unknown schema/required feature, duplicate/traversal/alias paths,
  symlink/hardlink/special entries, type confusion, missing originals/shards/XMP/LUT, corrupted data,
  mismatching identity, count/size integer overflow, excessive inventory, truncated/extra payload;
  all rejected even when malicious sender recomputes hashes. Prove no writes outside staging.

## B5-04 provider and physical qualification (KRMA-1375)

Run integrated beta on supported iPhone/iPad including deployment-floor hardware and Mac; use
approved real RAW and synthetic fixtures with the durable state above. Record OS/build, device,
provider/app/version, available volume space/quota, connection, selected type, action/cancellation,
bytes transferred, peak local scratch, verification receipt and before/after inventories. Preserve
actual original content/type and every acknowledged revision, metadata state, snapshot and trash
byte across Mac → iPad → iPhone → Mac, and reverse or partial legs; restore each trash/snapshot and
independently check export fidelity per P0-10. Make independent edits after a common checkpoint,
including same revision counters and different trash/culling, reimport into same logical library,
match one identical checkpoint, then test divergent copies. Verify the user can choose either
without overwrite and export both. Reboot/relaunch, verify registry selection and independent index.

| Provider/surface | Required steps and expected result |
| --- | --- |
| On My iPhone/iPad and Mac filesystem | Export/import single file through native Files/document picker and Mac open/save UI. Select local and external folders, change display names/locations, import archived copy into new profile. Close/reselect picker access; never write provider package in place. Compare complete bytes and checkpoint. |
| iCloud Drive | Test uploaded, evicted/cloud-only, partially downloaded and offline copies. Download then verify; interrupt network/suspend/lock, revoke access, reconnect/retry; stale/partial copy never registered. Check provider delivery receipts and destination independent verify. No reliance on live-directory sync. |
| Each supported third-party File Provider (name/version recorded) | Export then reselect/read same archive, upload/download and rename, repeat with provider eviction, cancellation, denied/revoked scope, quota or provider process death. If provider can't deliver/read correctly, surface actionable failure and tested local Files/AirDrop alternate path. Qualify directory package separately if offered (tree intact, stable atomic snapshot, no link/placeholder hazards). Unsupported provider workflows remain explicitly unavailable. |
| AirDrop between actual devices/Mac | Share verified archive via native share sheet, accept and route through same import gate. Cancel sender/receiver, storage full, receiver wrong type/version, interruption/retry and two simultaneous deliveries. Verify source retained and only one received instance for a job. |
| Removable/external storage | External card/USB volume via Files and Mac; read-only, eject/disconnect partway, insufficient destination capacity and path naming/case behavior. Copy into local root; detach after success and prove offline edits/relaunch of local instance work. |
| Disk pressure and interruption | Use bounded test filler and monitor actual available capacity on each volume during capture/encode/receive/extract/register. Test under-estimate/ENOSPC, provider quota, app termination and protected-data loss at phase gates, recovery and retry. Keep old instance, source archive, acknowledged edits and explicit receipt state. |
| Device-local lifecycle/backup | Test app-container restore/update, deletion/reinstall on disposable devices with externally saved archive and clean restore. Inspect backup eligibility/protection of canonical data, job recovery vs caches. Avoid promising iCloud/device backup correctness until consistency measured. |

B5-04 also uses [P0-07](mobile-original-import.md) for Photos original/RAW selection and permission
procedures, including adjusted/cloud-only Photos assets. A provider pass is per surface/provider/
OS, including real interruption cases and exact round-trip digests. Document unavailable providers
as distinct qualification follow-ups; core verified bidirectional transfer, divergence, and no-loss
cases are mandatory for public release. No physical hardware, account or signing is required for
this Phase 0 design and deterministic tests.

## Reproducible local experiments

Test-only [MobileLibraryTransferPrototypeTests](../../Tests/KromoraKitTests/MobileLibraryTransferPrototypeTests.swift)
uses the current package creation/import, lease, edit commit, quarantine/restore, path check, read-only
scrub and projection builder. The prototype uses the historical checksum inventory, bounded copying,
staging and validation model with a simple store-only archive. It generates tiny byte fixtures,
uses temporary private directories, and checks every canonical byte on extraction. It exercises Mac
storage only; archive logic uses Foundation/CryptoKit and the production package APIs. It has no
native picker, device signing, job registry, physical sync guarantees, mobile sandbox, provider or
UI. The prototype is research code in the XCTest target and is not a shipping backup/restore module.

| Environment | Value |
| --- | --- |
| Host | Apple Silicon arm64, macOS 27.2.1 (26B131) |
| Xcode / Swift | Xcode 27.2 (27B52), Apple Swift 6.4.2, Swift 6 language mode |
| SDK/target | macOS SDK 27.2, arm64 macOS 26.0 deployment |

Commands from `<root>`:

```sh
swift test --filter PortableLibraryValidationTests
scripts/test-affected.sh MobileLibraryTransferPrototypeTests
```

See [evidence](evidence/mobile-library-transfer.txt) for tests and results. Assertions establish
behavior on local Mac storage, in a cooperative single-process test environment. The injected
space quota and copy interruption exercise policy and cleanup, not actual disk exhaustion or kill
at an fsync/rename boundary. Lease test exercises production Mac acquisition; lifetime mobile
fencing is covered separately by P0-05. Fixture photos/Look payloads are synthetic bytes, so this is
storage evidence, not RAW decoding or pixel parity. Unknown optional/required features, deeper
layout/provenance validation, tombstone integrity, full registry job recovery, fsync and atomic
exclusive publication, hostile concurrent filesystem changes, large archive limits, native
picker APIs, simulator cross-platform transfer and actual File Provider round trips remain
implementation/qualification prerequisites.

## Handoffs

| Issue | Required outcome |
| --- | --- |
| KRMA-1314 P2-01 | Local instance registry and paths, projection isolation, recovery-safe selection/instance migration. |
| KRMA-1316/P2-02, KRMA-1320/P2-04 | P0-05 session barrier and clean acknowledged checkpoint, relative journals and lifetime writer fencing. |
| KRMA-1301 P0-10, KRMA-1319 P2-03 | Enforced compatibility gate, nested unknown-field/version matrix, quarantine reclaim disposition, preserve migration/recovery copy and safe downgrade. |
| KRMA-1323 P2-10 | Shared `PortableLibraryBackup`/`PortableLibraryRestore` replacement built on existing lease/validation/copy infrastructure and historical model with corrected quarantine, immutable checkpoint and new-instance registration. |
| KRMA-1327 P2-14 | Strict versioned store-only archive (or measured alternative meeting the same bounds), complete inventory and provenance, bounded defensive staging, sync/read-back/atomic publication, cancellation and failure injection. |
| KRMA-1328 P2-11, KRMA-1333 P2-15, KRMA-1329 P2-16 | Managed create/rename/switch/transfer/recover/delete, storage budget and provenance identity UX, import/export through native adapters with explicit status and no silent replacement. |
| KRMA-1334 P2-12 | Actual Mac ↔ simulator both directions, representative large-library, compatibility, divergent instances and crash matrix. |
| KRMA-1375 B5-04, KRMA-1374 B5-03 | Physical provider/round-trip/storage and durability qualification as specified above and in P0-05. |
