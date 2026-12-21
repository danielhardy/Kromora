# Mobile package ownership and durability

**P0-05 / KRMA-1295 — 21 December 2026.** Recommendation for P1/P2 and B5-03.
For current Mac package behavior, see [Package format](../architecture/package-format.md)
and [Storage](../architecture/storage.md).

## Decision

Use a single writer per registered, app-local library instance. On iOS/iPadOS, hold a nonblocking
exclusive `flock` on the open package directory for the entire writable session, paired with a
process-local registry and a fresh session token. The directory must stay at the same inode and
location for the session. Reuse the existing package transaction journal and publication fences,
with the changes below. A heartbeat may describe activity. Elapsed time has no authority to revoke
mobile ownership. If either lock acquisition, identity validation or journal recovery is
inconclusive, pause mutation and retain the recovery material.

This is feasible on the simulator at the deployment floor. Physical suspension, encrypted-file
behavior, app-update relocation and sudden power loss are still qualification work. Until B5-03
qualifies background writes, use foreground job execution and bounded checkpointing on exit from
the foreground.

## Current implementation and gaps

Audited revision `d5d25b66053c89028687ce40b07b6319af5e4754`. See also
[P0-02](ios-api-build-audit.md) for the iOS compiler audit and
[P0-03](shared-mobile-architecture.md) for the composition and service seams.

| Existing source in `Sources/KromoraKit` | Reusable behavior and required change |
| --- | --- |
| `Models/PortablePackageTransaction.swift`, `PortablePackageLease`, `PortablePackageLeaseInfo` | Mac uses `manifest.lock`, a 180-second duration, a directory flock around acquisition/renewal/recovery/publication, Mac host/PID/start time, and a per-lease mutation queue. Extract the policy. Mobile retains the kernel directory fence for the session and serializes fenced steps locally using local instance and session IDs. |
| Same file, `PortablePackageTransaction` | Same-volume staging and durable prepared journal, chunked hashing, data and directory sync, backups, publication markers, manifest last, committed journal, idempotent rollback. Keep these semantics and fix the missing-manifest and absolute-backup-path recovery boundaries below. |
| `Models/PortableLibrarySession.swift`, `PackageOpening.swift` | Session owns lease, query/index and scheduled jobs. Existing open loads package data before lease/recovery; mobile must obtain identity and ownership using the registry first, recover under ownership, then load authoritative manifest/index. Shutdown flushes culling changes and cancels/awaits many jobs before release. Make the drain barrier cover every accepted write, including detached work and stale completions. |
| `ViewModels/EditPersistenceCoordinator.swift`, `Models/EditDocumentStore.swift` | Coordinator coalesces edits at 250 ms, retains failed snapshots in memory and serializes forced flushes behind in-flight saves. The store publishes durable revisions. Extend the coordinator with a file-backed pending-intent boundary and expected base revision. Resident pending snapshots alone cannot survive process termination. |
| `Models/PortableLibraryPackage.swift`, `PackageJSONCoder.swift` | Package identity, record encoding and unknown top-level fields already have shared representations. Current manifest validation checks positive format version, shard geometry and nonempty versions. Add supported-version and required-feature read/write admission before enabling migrations. |

The Darwin `flock(2)` manual specifies advisory exclusive locks and nonblocking contention
(`EWOULDBLOCK`). Separate opens contend, while duplicated descriptors refer to the same lock.
The current iOS 27.2 SDK compiles the same primitives for iOS 26.0. In the spike the OS lock was
released when the simulator process terminated. Advisory locks require every mutation path to
cooperate. App-local storage and one writable workspace per process are prerequisites.

## Ownership invariants and acquisition

1. A local instance registry outside the canonical package records the root, logical library ID
   and local instance ID. The root is a private, verified, real directory in Application Support.
   A validated restore allocates a distinct instance ID even if its logical ID matches another
   package. Never grant a writer on a provider URL, shared imported package, symlinked root or
   unregistered directory. Resolve a file access capability once and forbid root replacement,
   rename, deletion and transfer of a live root.
2. Reserve the instance in the process-local registry (canonical directory identity, e.g.
   device/inode, as well as instance ID). Open the directory with
   `O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW`, verify `fstat` against the registry/root and
   try `LOCK_EX | LOCK_NB`. Retry `EINTR`; busy, I/O and permission failures are explicit blocked
   states. Release the descriptor and registry reservation on acquisition failure. Keep the
   descriptor private and open across the entire session. Avoid blocking the main actor.
3. Record a versioned local writer witness under the lease, with instance and fresh random owner
   ID. The spike uses `manifest.lock` for the witness; write it durably. A previous witness
   matching the registered instance and supported mobile policy is reclaimable only after the
   exclusive OS lock is obtained. An absent witness is valid for a proven local instance.
   A malformed/unreadable witness, different instance, or legacy Mac witness is a recovery stop.
   A copied marker never proves local provenance. Do not interpret a PID or expiry date as
   authority on mobile. If the platform cannot establish a reliable OS lock, leave the package
   unavailable for writes.
4. Under the OS lock, recover all validated journals, check identity and compatibility, then
   load canonical state and projections, publish the new owner token and bind one session.
   Recovery failure keeps the journal/staging/witness for retry. Recovery cannot proceed on
   unknown required recovery formats. A fresh token distinguishes reacquisition from resumption.
   If the root changed or marker differs, the session becomes invalid and mutation stops.
5. One package-I/O mutation scheduler serializes read-modify-write operations and prevents readers
   from interpreting partially published state. Retain per-step ownership fences, but on mobile
   they are local serialization and token/root checks under the already-held OS lock.
   Reopening/flocking the directory for every operation would contend against the session's own
   descriptor. Carry instance ID, session token, expected revision and job ID through queued
   work, callbacks, projection publication and acknowledgements. Validate under the gate before
   begin/stage/commit/abort/cleanup, and at each mutation boundary after any suspension point.
   The existing `begin` checks before creating staging, and `stage` relies on the surrounding session ownership;
   therefore the production drain barrier must cover stage/stream workers as well as commit.
   Revalidate the current base inside the same serialized read-modify-write operation.
6. The writable session owns the lock until accepted work commits or is durably checkpointed,
   all mutating workers have stopped and stale completions are fenced. Clean release invalidates
   the old token first, closes the descriptor, then releases the local registry entry. Leaving a
   matching witness for next-open recovery is safe under this policy. Clean witness removal, if
   implemented, must occur durably under ownership. Use explicit lifecycle drain before session deinitialization. If work cannot stop within background time, retain
   ownership until it completes or the OS terminates the process. Never release around an active
   write. A suspended process holding the lock prevents another cooperating writer from entering.
7. Mobile release/reclaim and recovery must use the local policy. Existing Mac expiry and dead-PID
   takeover remain confined to the Mac policy. Even on Mac, a snapshot uses the existing
   ownership and mutation gate. A mobile witness is transient and must never appear in an exported
   portable copy. Older Mac readers should see only a clean verified snapshot. Dirty Mac copies
   with writer/journal state require recovery on the source under its native lease followed by a
   new verified export. Distinct transferred instances may diverge; preserve both and surface
   their provenance without merging.

The prototype is synchronous, uses a local recursive gate and an inode registry, and runs only
one mutator per root. Two separate instance roots can acquire independent locks; the production
composition still admits only one writable workspace at a time. Production must express the session handle as safely Sendable under Swift 6 and
integrate the real package-I/O scheduling and application ownership. The prototype has no
authority over provider, Mac or arbitrary user-owned directories.

## Durable checkpoints and lifecycle

Use three visible mutation states. **Editing** covers live gestures and volatile state.
**Pending** covers accepted final operations with a stable target, awaiting durable completion.
**Saved** requires the canonical commit marker and corresponding data/metadata sync to succeed.
A pending operation can itself be recoverable if a durable intent was written. A UI save acknowledgement
requires a canonical commit, never queue insertion, a successfully written temporary file or a
background assertion. Keep previous acknowledged revision visible on recovery.

| Event | Admission and checkpoint behavior |
| --- | --- |
| Gesture ends, history/snapshot action accepted, culling changes | Final accepted value enters coordinator with stable asset and session IDs. Coalesce intermediate values; force checkpoint accepted final ones. Persist a recoverable intent if canonical save cannot finish immediately. Jobs with many items commit per recoverable unit and retain item-level progress. |
| Inactive scene | End or cancel ongoing gesture using established undo semantics. Pause presentation and speculative work. Keep ownership during transient inactivity. |
| Aggregate app background | Close new foreground mutation admission. Cancel speculative analysis/prefetch; request flush and quiesce import/export/transfer at item/transaction boundaries. For a critical already accepted write, request a UIKit background assertion before beginning the operation. Use expiration callback to close admission and signal cancellation/checkpoint; end assertion exactly once when complete or expired. Expiration only signals cancellation/checkpoint of already admitted work. |
| All jobs drained or durably checkpointed | Fence callbacks and release lock, or retain it if a specifically authorized active job still requires ownership. Record selection and current instance as navigation hints separately from durable data. |
| Background time expires with active I/O or protection unavailable | Keep lock until worker actually stops or process terminates. Preserve journal/intent and report pending/failed save on return. If disk or protection prevents persisting the pending intent, keep resident state if possible and show failure. Physical termination can lose that unacknowledged value; never promise recovery without durable evidence. |
| Active foreground/relaunch | Re-evaluate protection and registry identity. If the session still holds the descriptor and token, revalidate and checkpoint before reopening admission. If released or process died, reacquire with fresh token, recover journals, validate compatibility, rebuild stale projections, replay eligible intents, then restore navigation. A concurrent owner, missing root or uncertain marker pauses edit UI. |

Intent records live in a protected, backed-up local recovery area keyed by local instance, with
logical library ID, asset ID, operation UUID, expected base revision and immutable proposed edit
or metadata operation. Write using same-volume temporary publication and checked sync, with a
schema/version and checksum. The token of the creating session is useful provenance; replay is
authorized only by the new owner. Serialize intent creation with accepted mutations, retain the
latest snapshot per asset only when it supersedes the same base safely, and do not silently
discard independent accepted history/snapshot or culling operations. Use a durable applied
operation ID committed in the same canonical transaction to distinguish the crash window after
commit but before intent deletion.

Replay after transaction recovery under the new writer. If operation ID is already recorded,
acknowledge and remove the obsolete intent durably. If current revision is the expected base and
identity/schema checks pass, apply exactly once and acknowledge after commit. A different base,
missing target, incompatible schema or insufficient ancestry evidence retains the intent and
presents a conflict. Never overwrite a newer revision with a previously pending snapshot.
An intent is local recovery state, excluded from portable transfers; require checkpoint flush
before taking a transferable snapshot.

UIKit's [background execution guidance](https://developer.apple.com/documentation/uikit/extending-your-app-s-background-execution-time)
describes finite assertions and the expiration handler. The OS can terminate the process even
when work is pending. Use scene-level activity for presentation and aggregate activity for the
single writer. A scheduler capability/eligibility and job budget is P0-09; foreground execution
remains the default for unqualified long-running jobs.

## Data protection, backup and storage pressure

Provisional beta policy is `FileProtectionType.completeUntilFirstUserAuthentication` throughout
the app-local canonical library and recovery area, including marker, staging, journal, backup,
pending intents and all temporary replacement files. This permits access after the first unlock,
including ordinary background checkpointing. Explicitly apply/inherit and audit the protection
class for newly written, cloned, renamed or replaced items; never downgrade encryption to finish
a write. Apple describes the class in
[FileProtectionType](https://developer.apple.com/documentation/foundation/fileprotectiontype/completeuntilfirstuserauthentication)
and [Encrypting Your App's Files](https://developer.apple.com/documentation/uikit/encrypting-your-app-s-files).

Observe `UIApplication.isProtectedDataAvailable` and protected-data availability notifications
as lifecycle inputs. Close new foreground mutation admission when protected data is becoming
unavailable; pause optional/background writes at the same boundary until qualified. Treat
(EACCES/EPERM, Cocoa permissions, inaccessible/failed sync) as failures requiring revalidation,
even when availability notifications indicate success. Probe operations under the existing lock;
retain marker and journal if errors prevent recovery. A missing file must be distinguished from
a protected/unreadable file (avoid `fileExists` as authority for recovery). After unlock, inspect
the same instance and recover before restoring editing. A denied read must not create a blank
package, discard backups or be interpreted as a dead writer.

Store canonical packages, quarantine/trash with user data and intent records under Application
Support with user-backup eligibility. Exclude rebuildable projections, thumbnails/previews and
unreferenced scratch from backup; keep in-flight journal/staging/backups together for any
consistent local recovery snapshot. Explicit verified library transfer is the supported
point-in-time backup/restore route. A live device backup's consistency and retention require
qualification; do not assume backup can replace verified transfer. App deletion removes the
local library, so expose the transfer action and explain its scope.

Reserve bounded working space for staging, existing-file backups, journals and migration space.
ENOSPC at staging, journal publication, directory sync or intent checkpoint leaves acknowledged
data recoverable and any pending unsaved state visible. Reclaim only known disposable cache or
abandoned scratch under exclusive ownership. A journal's backups are recovery data. A user
operation to reclaim quarantined originals must remain explicit and transactionally recoverable.

## Migration and recovery prerequisites

- Follow the existing format version and required-feature contract, including a minimum supported
  reader and writer policy. Before opening for mutation, validate recovery version, required
  features, unknown values that affect render/export, path containment, version compatibility,
  original hashes and identity. Preserve raw unknown optional fields on rewrite. Unknown
  required features and newer unsupported schemas stop mutation and affected rendering.
- Migrate only under exclusive ownership, with enough free space for both states. Preserve the
  logical library and stable asset/revision IDs; associate the local instance through registry
  and versioned migration state. Use same-volume staged writes, checksum validation and a journal
  that publishes the new manifest last. Make the recovery format readable by the migrator even
  when old and new canonical schemas differ. Keep the pre-migration checkpoint/verified recovery
  copy until migration commits, is reopened and validated; downgrade requires compatible transfer
  or the preserved old copy with explicit user selection.
- **Observed blocker to seamless relocation recovery.** Current commit writes absolute backup
  paths in journal files and removals. Recovery's path validator rejects a backup outside the
  current root. A dirty package relocated as a unit failed closed in the spike and recovered only
  after moving it back. Write all new backup paths relative to the transaction directory and
  resolve them with validated relative paths. Preserve read compatibility for old in-root
  absolute backup paths, and do not blindly rebase arbitrary absolute paths. If an old dirty
  root cannot be recovered at its original location, retain it for a validated repair path.
  Qualify app-container relocation across update and restore. Move only closed, clean packages
  in normal transfer.
- **Missing manifest gap.** A file replacement is two renames. After backing up `manifest.json`
  but before publishing the replacement, journal validation currently attempts to decode
  canonical `manifest.json` to verify `packageID`. It may be missing. The synthetic crash fixture
  exercises this exact state and finds that recovery stops while retaining the old manifest
  backup. Fix both pre-recovery opening and identity validation in P2-02/P2-03. Validate the
  journal against trusted registered identity, transaction ID, declared relative paths and
  old/new manifest candidates inside validated recovery storage. Recover a valid, unambiguous
  old manifest before interpreting the rest of the package; if identity is ambiguous stop.
- Before the commit marker, roll back to the last acknowledged state, including moves/removals
  and replacement backups. After durable marker, retain the published revision and finish
  cleanup only. Re-run a failed rollback from persisted progress markers. Audit every rename
  pair including dynamic backup creation, directory creation/sync, journal marker updates and
  cleanup failures. Recovery must not discard a journal while required backup or restore work
  remains unverified. The fault hooks cover stages and rollback progress, but additional
  intra-step kill points need explicit tests. Never infer committed data solely from a
  destination file's presence or the absence of a staging file.

## Reproducible evidence

The isolated [MobileDurability prototype](../../Prototypes/MobileDurability) builds an unsigned
standalone iOS app. Its build script slices the platform-dependent lease types out of the exact
audited `PortablePackageTransaction.swift` and substitutes the experimental mobile adapter.
It retains the original fault injector, transaction, journal, rollback, sync/hash code,
`PackagePath`, `PackageJSONCoder`, `HexEncoding`, `PortablePackageImportPhase` and actual manifest
value type. A minimal package wrapper supplies the unused convenience-entry signature. A host
Mac executable compiles the exact manifest and Mac lease-info types with the shared coder, and
generates clean manifest and expired Mac lock fixtures for the simulator. The prototype lives
outside the production build targets.

Environment recorded during the run:

| Item | Value |
| --- | --- |
| Host | Apple Silicon arm64, macOS 27.2.1 (26B131) |
| Xcode / Swift | Xcode 27.2 (27B52), Apple Swift 6.4.2 |
| SDKs | iPhoneOS 27.2, iPhoneSimulator 27.2 |
| Build | `arm64-apple-ios26.0` and `arm64-apple-ios26.0-simulator`, Swift 6, warnings as errors |
| Execution | Disposable iPhone 17 Pro simulator, iOS 26.0 runtime (23A343) |

From the repository root:

```sh
out=$(mktemp -d)
Prototypes/MobileDurability/run.sh "$out"
cat "$out/results.txt"
```

The runner builds the Mac fixture generator and both iOS destinations, creates/boots a fresh simulator, installs and launches the
app, inspects deterministic results, checks the same directory inode from an independent host
process, temporarily stops the app with SIGSTOP and repeats that check, resumes and terminates the
app, then relaunches it for recovery. It shuts down and deletes only its own disposable simulator.
The app uses generated tiny byte fixtures inside its sandbox Documents directory. The host test runs unattended on a local simulator. The raw result lines are in
[evidence/mobile-package-durability.txt](evidence/mobile-package-durability.txt).

| Check | Evidence and interpretation |
| --- | --- |
| Both SDK builds | Mac fixture generator, device and simulator builds passed with zero warnings. Physical device execution remains B5-03 qualification. |
| Transaction fault injection | `.diskFull`, `.stage`, `.flush`, `.checksum`, `.publish`, `.leaseLoss` throw at production hooks; close/reopen performs real journal rollback and checks acknowledged bytes and empty transaction and staging directories. Disk-full and lease-loss are modeled faults. Mobile has no heartbeat-renewal boundary. |
| Writer fencing | A second lease via registry and an independent open descriptor fail while owner holds lock. Artificial one-hour clock advance still permits original owner. On release/reacquire the token changes and old cached transaction commit/abort are denied before touching canonical bytes. Commit survives reopen. |
| OS process state | Host process contention while app is alive and SIGSTOP-ed; after `simctl terminate`, host gets the lock and releases it. Actual app-process relaunch recovers an interrupted publication of B and verifies bytes of previously committed A. SIGSTOP models process stoppage. UIKit suspension and mobile kernel behavior require physical qualification. |
| Protected-data admission | Fake availability changes deny writes and recovery without touching interrupted data; after availability returns, recovery restores old data. This exercises policy, no physical encryption or lock screen. |
| Ownership uncertainty | Mac-encoded expired legacy marker, malformed marker and different local instance are rejected. Two clean copies of a Mac-encoded manifest preserve identical logical identity bytes and obtain distinct local instance tokens. Dirty root relocation rejects old absolute backup and preserves interrupted state. Renaming back permits rollback. |
| Journal retries and migration | Existing rollback hook interrupted after restore rename, reopen retries and preserves prior bytes. A two-file manifest migration rolls back after first publication and after manifest publication, then commits and reopens successfully. A synthesized internal rename-gap journal demonstrates the missing-manifest recovery stop with backup retained. A synthesized committed journal is cleaned without undoing the publication. |
| Pending checkpoint | Durable standalone intent written with production sync primitive, resumed after modeled background release; single-asset byte model commits on matching base, identifies a replay of already applied bytes, rejects a different current base and retains intent. Production must use stable operation/revision IDs and actual lifecycle callbacks. |

All successful transaction checkpoints used the existing strict `F_FULLFSYNC` file and directory
sync primitives on the simulator. Success there establishes API/runtime feasibility on simulator
storage. Device storage durability under power interruption, real disk exhaustion, protection
classes, lock persistence under actual iOS suspension, app-update paths and the consistency of
backup copying remain hypotheses to qualify. Real RAW imports, large concurrent batches, native
pickers, full package schema upgrades, real edit documents, cross-version transfer and Mac
regression tests belong to their implementation/integration tickets. The isolated research harness exercises the relevant transaction path directly.

## Implementation handoffs

| Issue | Required result |
| --- | --- |
| KRMA-1314 (P2-01) | Trusted local registry, stable instance identity/root, app-local protection/backup storage policy. No provider-backed writable roots. |
| KRMA-1316 (P2-02) | Production OS lock policy and sendable lifetime handle, local registry, ownership validation/recovery before open, legacy Mac isolation, stale callback/staging fences, strict sync and relative recovery paths. Add targeted Mac and iOS tests including contending acquisition, malformed/denied lock, root replacement and fault-boundary recovery. |
| KRMA-1319 (P2-03) | Version/feature admission, unknown record preservation, migration identity evidence in missing-manifest gap, rollback and downgrade fixtures. |
| KRMA-1320 (P2-04) | Persistent mutation intent and idempotent applied-operation ledger, base/ancestry validation, truthful saved/pending/failure state and conflicting replay. Cover accepted culling/history as well as edit gestures and disk pressure. |
| KRMA-1324 (P2-13), KRMA-1299 (P0-09) | Aggregate lifecycle, protection inputs, bounded background assertion/cancellation, drain barrier, job checkpoints and session revalidation. |
| KRMA-1323 (P2-10), KRMA-1329 (P2-16), KRMA-1334 (P2-12) | Clean verified snapshots, local instance allocation, exclude transient writer/journal/cache state, preserve canonical trash, compatibility and divergence; integrated tests and later physical checklist. |

## B5-03 physical qualification procedure (KRMA-1374)

Use the integrated beta on representative supported iPhone and iPad hardware, including an
iOS/iPadOS 26 device. Use disposable generated libraries and a test build that exposes deterministic
park/fail hooks and durable event logs (operation ID, instance, session, revision, journal phase,
lock outcome and protection/scene events). Export a verified pre-test snapshot and hash
canonical originals, metadata, membership, trash, edit histories and active revision pointers.
Log device model, OS/app/build, filesystem free space, protection policy, action, timing, expected
and actual state. Use native interactions, with a debugger only to park/inject named test hooks.

| Procedure | Required evidence |
| --- | --- |
| Background and resume | Commit A, accept B, move to Home/App Switcher before B flushes; repeat with active import/export. Remain backgrounded longer than 180 seconds and return; also test repeated rapid inactive/active transitions. Test a competing lease attempt through a debug test entry point. While the old holder is alive no second writer enters. If drained/released, new session token is distinct and old work cannot publish. Verify every saved revision and any recoverable pending intent; log whether OS suspended or terminated the process. |
| Termination boundary matrix | Park at begin/stage, file sync, checksum, pre/post backup rename, pre/post publish rename, manifest absent gap, publication marker, commit marker before cleanup and rollback restore/dir-sync. Force-quit through app switcher or terminate the test process, relaunch, verify exact old or new canonical state according to commit marker; repeat termination during recovery. Confirm loss of OS ownership and reacquisition only under fresh token. Compare hashes and history with baseline, check remaining journals and cleanup. |
| Screen lock and protection | Enable passcode, reboot and exercise first unlock, lock screen while writes/transfer are parked, background and unlock. Inspect actual protection class of package, journal, pending intent, temporary and replacement files. Inject permission failures even in an unlocked session. No mutation when policy denies, no empty-library recreation, no backup loss; recover on unlock. |
| Background expiration and memory pressure | Start accepted edits, batch import and export, background, induce expiration via test hook and actual OS budget, apply memory pressure and relaunch after jetsam/forced termination. Verify assertion is balanced, admission closed, workers drained before lock release or recovered after death, item-level progress and original bytes durable. Foreground-only fallback for any job that cannot meet this gate. |
| Disk pressure | Fill disposable app storage to near exhaustion with a bounded generated filler; exercise stage, flush, rollback and intent-write ENOSPC, then remove filler and retry. Acknowledged state survives, pending failure is visible, journal/backup remain if recovery cannot finish, no automatic reclaim of user data. |
| App update and migration | Install beta over previous supported build with a clean and a parked dirty library, preserving app data. Exercise actual container path change if observed, migration kill points, unsupported newer format and recovery from a verified older copy. Validate identity, path containment, old/new revisions, unknown fields and downgrade behavior. |
| Transfer/export interruption | Begin verified snapshot or restore, background/force-quit and resume; cancel at item boundaries. Existing local instance intact, no live lease or transient recovery state transferred, clean snapshots pass hash/version validation. Repeat with independent divergent instance. Provider/transport details qualify under B5-04. |

Gate public release on no loss of acknowledged data, no concurrent canonical writer, preserved
originals/history/trash, truthful pending/save state, and safe recovery of every tested
interruption and repeated recovery. Preserve logs and before/after hashes with the B5-03 ticket.
Any failed hardware assumption keeps the conservative foreground policy or blocks the affected
supported workflow until corrected and requalified.
