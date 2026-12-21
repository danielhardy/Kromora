# Launch scope, capability matrix and CloudKit handoff (P0-12)

Decision and handoff for KRMA-1305, 21 December 2026. This is the final Phase 0 design issue (P0-12)
for v1.2. It records the agreed public 1.0 capability matrix, checks whether the library identity and
revision model still fit the CloudKit proposal, and separates the gaps that block sync from the gaps
that block additional windows. It does not change the shipped Mac contracts in
[storage](../architecture/storage.md) or [package format](../architecture/package-format.md), and it
does not edit the sync proposal, which remains an idea for the Phase 6A milestone.

## Decision

1. **Public 1.0 is a transfer-only continuity release.** Universal purchase, a complete offline local
   workflow, and explicit verified library transfer between Mac, iPad and iPhone. Automatic CloudKit
   sync and additional editable windows are follow-on milestones and are not part of 1.0.
2. **The library and revision model is compatible with CloudKit at the logical layer.** Library IDs,
   asset UUIDs, content hashes, immutable edit revisions and content-addressed Looks carry over
   unchanged. Four elements of the proposal conflict with the transfer design or with the shipped
   format, so the proposal needs amendments before Phase 6A. The amendments are listed below. None of
   them changes 1.0 data.
3. **Do not add sync fields to the 1.0 format.** Transfer does not need them. Any sync field waits
   for the P0-10 compatibility gate to ship in a Mac release first.
4. **Sync and additional windows are independent tracks.** Each has its own gaps, below. Neither
   depends on the other.
5. **Statuses are provisional where B5 evidence is pending.** Nothing here is a device measurement.

## Audit and environment

- Audited revision `84ebe185` (`development`, which carries the dependency deliverables). The local
  branch `agent/krma-1305` was created at this revision. `v1.2` does not contain KRMA-1298, 1299 or
  1301, so it is not a valid base for this issue.
- Host and toolchain: macOS 27.2.1 (Darwin 27.2.0), Xcode 27.2 (27B52), Swift 6.4.2, macOS SDK 27.2,
  iPhoneOS SDK 27.2. The approved plan is at
  `.context/plans/2026-12-17-ios-ipados-universal-app-plan.md` in this checkout.
- Inputs reviewed: plan sections 1–11 (P0-12, Phase 5A/5B/6A/6B rows and the editing-scope decision),
  the [CloudKit proposal](../../.context/ideas/2026-10-03-icloud-sync-plan.md) (sections 3–7, 10–13),
  the P0-05, P0-06, P0-08, P0-09 and P0-10 research documents, and the shipped Mac sources cited below.
- Method: read-only source audit, reproduction of the dependency test suites on this revision, and a
  compile-only probe of the CloudKit API surface. No container, entitlement, account, signing,
  physical device or display capture was used.

## Baseline expectations for 1.0

These are the commitments the matrix below is built on. Numbers are provisional targets from plan
section 7 and need B5-02 measurements before a public claim.

- Universal purchase on the existing Mac record, subject to the release-owner action.
- Every edit, rating, snapshot, virtual copy, trash state and original is durable on the device before
  it is acknowledged. Zero acknowledged-edit loss in qualified sessions.
- One writable library workspace per process. Explicit, verified, bidirectional transfer with divergent
  copies kept as separate instances, labelled, and never merged or overwritten automatically.
- Editing and export baseline is SDR. Only formats validated on the device matrix are offered.
- Targets (provisional): warm library launch to a usable shell within 1 s; cached photo selection within
  250 ms p95; full-quality refinement within 500 ms p95 of gesture end where the developed source is
  cached; zero memory-pressure terminations in qualified foreground sessions.

## Capability matrix (public 1.0)

Status vocabulary:

- **Baseline:** in 1.0. Design and deterministic or simulator evidence exist or are assigned to a named ticket.
- **Provisional (B5-0x):** in 1.0. Device, provider or numeric behavior is unproven. It ships only after the named qualification passes.
- **Deferred:** not in 1.0. Named follow-on.
- **Out of scope:** not planned.

The last column records what a failed qualification means. **Core** rows block the affected release
scope. **Convenience** rows may be deferred under the agreed editing-scope decision. A row marked
**Scope decision** must not be removed silently; removing it changes the agreed scope and needs the
release owner.

### Platform, distribution and interface

| Capability | Mac today | Mobile 1.0 (iPhone and iPad) | Status | Evidence or ticket | If it fails |
| --- | --- | --- | --- | --- | --- |
| Universal iOS app, device families 1 and 2, iOS and iPadOS 26 floor | macOS 26 arm64 app | One iOS target on the existing bundle ID. `Package.swift` declares iOS 26 (P1-01); no `KromoraMobile` target yet | Provisional (B5-01 record and signing) | P0-01, P0-02, P1-06, P4-15 | Release blocked. The floor is not lowered |
| Universal purchase | Mac record | One purchase covers Mac, iPhone and iPad. No in-app entitlement gate | Provisional (release-owner action, B5-01) | [release preparation](mobile-release-preparation.md) | Release decision |
| One shared implementation | `KromoraKit` | Shared `KromoraKit` with platform adapters and thin launchers | Baseline | P0-02, P0-03, P1-08 | Core |
| One writable workspace per process | All windows bind to one `AppViewModel` (see the windows section) | Exactly one writable workspace | Baseline | P1-06, P3-04 | Core |
| Adaptive interface | Mac menus, AppKit | iPhone: bottom tool selector and full-screen review. iPad: sidebar, canvas, trailing inspector, filmstrip, resizable windows and system multitasking in both orientations | Baseline (simulator-verified) | [editor design](mobile-editor-design.md), P3-05, P4-09 | Simulator-only evidence until B5-05 |

### Library, import and transfer

| Capability | Mac today | Mobile 1.0 | Status | Evidence or ticket | If it fails |
| --- | --- | --- | --- | --- | --- |
| Device-local authoritative package in the app container | User-chosen package through Settings > Choose Library | App-owned package per registered instance | Baseline design; suspension and termination Provisional (B5-03) | P0-05, P2-01, P2-02, P2-13 | Core. Pause writes and recover |
| Culling and browsing: ratings, picks and rejects, filters and facets, Info, duplicate handling, multiple selection | Shipped (ratings, picks, rejects, facets, sidebar) | Same semantics in the adaptive grid, with accessible labels for each cell's state | Baseline | P2-06, P2-17, P2-09 | Core for culling data. Layout is a convenience |
| Sample library for evaluation | Onboarding samples shipped | Included on both devices | Baseline | Plan section 6 | Convenience |
| Library management: create, rename, switch, delete one local instance, storage breakdown | No in-app manager | Native manager, deletion confirmation, space estimate | Baseline | P2-11 | Core for deletion safety |
| Photos import with original retrieval (RAW+JPEG, adjusted and cloud-only assets) | Photos source shipped | Native picker. Original fetched as a file. Picker-only JPEG or HEIF is not treated as an original | Provisional (B5-04) | [original import](mobile-original-import.md), P2-08, P2-18 | Core. Never substitute an approximate original. Report per item |
| Files import: files, folders, cards and USB exposed through Files | Folder and mounted removable media shipped | Files picker and open-in routing | Provisional (B5-04 providers) | P2-07 | Core for copies. Provider availability is a convenience gap |
| Trash and restore | Shipped | Same semantics | Baseline | Existing package trash | Core |
| Verified whole-library transfer as a store-only archive, through Files, AirDrop or share | Quit and copy only. No in-app verified transfer | Mandatory 1.0 path, Mac, iPad and iPhone in every direction | Baseline design; provider behavior Provisional (B5-04) | P0-06, P2-10, P2-14, P2-15, P2-16 | Core. Blocks the agreed 1.0 scope |
| Divergent copies: identify, keep both, the user chooses, no merge | Not present | Mandatory. Labelled with source and checkpoint | Baseline | P0-06 comparison table | Core |
| Original plus settings bundle | Not present | Intentional smaller handoff, after qualification | Provisional (B5-04, P4-22) | P4-22 | Convenience. May be deferred |
| Directory-package transfer through providers | Folder copy by hand | Not offered in beta. The archive is the baseline | Deferred pending B5-04 evidence | P0-06 | Not a 1.0 dependency |
| Selected-asset transfer that includes full history | Not present | Deferred unless it reuses the verified copy contract with no merge semantics | Deferred | Plan section 4 | Not a 1.0 dependency |

### Editing

| Capability | Mac today | Mobile 1.0 | Status | Evidence or ticket | If it fails |
| --- | --- | --- | --- | --- | --- |
| Global develop: white balance, exposure, tone, colour, curves, HSL, grading, effects, crop and rotate | Shipped | Same values and ranges through native controls, with numeric entry | Baseline for shared render. Device fidelity Provisional (B5-02) | P3-01, P3-06, P3-07, P3-12, P4-01 to P4-03 | Core. Stored values are kept, unsupported stages shown |
| RAW decoder controls: highlight recovery, lens correction, local tone, noise reduction | Shipped where the decoder supports them | Per-device capability shown. Unsupported values stay in the document | Provisional (B5-02) | [render feasibility](mobile-render-feasibility.md) | Core for preserved values. Control hidden only with a stated reason |
| Content-aware Auto | Shipped | Shared Auto workflow with cancellation | Provisional (B5-02 timing; semantic dependency) | P3-08 | Core |
| Brush and erase, linear and radial masks | Shipped | Shared recipe. Touch and Pencil routing | Baseline for routing. Pencil Provisional (B5-05) | P4-05, P4-06, P4-20 | Core |
| Semantic and range masks | Shipped | Only when qualified. Never silently approximated | Provisional (B5-02). Simulator Vision was unavailable | [render feasibility](mobile-render-feasibility.md), P4-21 | **Scope decision.** The agreed scope names qualified semantic and range masks |
| Heal and Clone retouch | Shipped | Shared retouch recipe, numeric entry, precise zoom | Baseline. Device Provisional (B5-02, B5-05) | P4-07 | Core |
| Automatic dust suggestions | Shipped, conservative | Deferred unless qualified within the device budget | Deferred unless qualified | Plan section 1 | Convenience. May be deferred |
| Looks: bundled, `.cube` import, intensity, save and organize | Shipped | Shipped. Previews bounded and cancellable | Provisional (B5-02 budgets) | P3-14, P4-08 | Core for apply and render. Preview fidelity drops before a Look is removed |
| Derive a Look from a RAW and JPG pair | Shipped | Deferred | Deferred | Plan section 6 | Convenience |
| Undo and redo, durable history, named snapshots, virtual copies, copy and paste edits | Shipped | Shipped on the shared mutation path | Baseline | P4-04, P4-18, P4-19 | Core for data |
| Before and after, adaptive side-by-side, histogram, metadata | Shipped | Shipped. iPad synchronized zoom | Baseline. Histogram cost Provisional (B5-02) | P3-09, P4-09 | Convenience for histogram cost |
| Pencil input for masks and retouch | Not present | Finger and Pencil routing, with Pencil-only as an option on iPad | Baseline routing. Hardware Provisional (B5-05) | P4-05 | Core for finger routing. Pencil-specific behaviour is a convenience |
| Pencil pressure, hover, squeeze and double-tap | Not present | Deferred enhancements | Deferred | Plan section 6 | Convenience |
| Keyboard, pointer, trackpad, shortcuts, drag and drop on iPad | Shipped on Mac | Shared command catalogue and focused actions | Baseline. Accessories Provisional (B5-05) | P4-10 | Keyboard path is core. Pointer polish is a convenience |

### Export and delivery

| Capability | Mac today | Mobile 1.0 | Status | Evidence or ticket | If it fails |
| --- | --- | --- | --- | --- | --- |
| JPEG, HEIF, TIFF and PNG | Shipped | Only formats validated on the device matrix | Provisional (B5-02) | [render feasibility](mobile-render-feasibility.md), P3-10, P4-22 | Remove the unvalidated format from the release list. Record it as a scope change |
| Single and batch export with naming, sharpening, metadata, GPS excluded by default | Shipped | Shipped with a bounded queue. Full-resolution output is never downscaled | Baseline. Throughput Provisional (B5-02) | P3-10, P4-11, P0-09 | Core |
| Files and share sheet | Save panel | Shipped | Baseline | P3-15 | Core |
| Photos add-only delivery | Shipped | Optional, asked for at the point of action. Files and share remain as alternatives | Provisional (B5-04) | P3-16 | Convenience |
| Background continuation of batch export | Not applicable | Foreground and resume only. Background continuation stays disabled until qualified | Deferred pending B5-02 and B5-03 | P0-09, P4-23 | Convenience |
| External editor round trip | Rendered TIFF handoff shipped | Not in 1.0 | Mac only | [README](../../README.md) | Not a 1.0 dependency |

### Lifecycle, resources, privacy and colour

| Capability | Mac today | Mobile 1.0 | Status | Evidence or ticket | If it fails |
| --- | --- | --- | --- | --- | --- |
| Checkpoint on gesture end, culling, snapshot and source switch. Flush before background | Flush on source switch and quit | Acknowledged edits survive suspension and termination | Baseline design. Physical behaviour Provisional (B5-03) | P0-05, P2-04, P2-13 | Core |
| RAM-tier budgets, admission, thermal and Low Power response | Not applicable | Provisional tiers (ram6, ram8, ram12plus) | Provisional (B5-02) | [resource budgets](mobile-resource-budgets.md), P3-02 | Core for no-loss. Budget values change only with measurements |
| Data protection and backup statements | Mac sandbox | Canonical data eligible for user backup. Portable export offered explicitly | Provisional (B5-03, B5-04) | P0-05, P0-06 | Do not make a backup claim until measured |
| Privacy and permissions: Photos read and add strings, required-reason APIs, no network, iCloud or extension entitlement | Shipped for Mac | Accurate manifest and usage strings. No iCloud or push entitlement in 1.0 | Baseline | P0-01, P4-15 | Core. Release blocker |
| Diagnostic report, user-reviewed and redacted | Not present | Shown before sharing. Never sent automatically | Baseline | P4-24 | Convenience |
| Colour: SDR editing and export, tagged output | SDR | SDR baseline. Claims about calibrated displays limited | Baseline. Display claims Provisional (B5-05) | Plan section 5 | Core for tags. Display claims are convenience |
| HDR and EDR editing or export | Not present | Not in 1.0 | Deferred (separate decision) | Plan section 5 | Not a 1.0 dependency |

### After 1.0

| Capability | Status | Ticket or source |
| --- | --- | --- |
| Automatic CloudKit sync | Deferred (Phase 6A) | KRMA-1378 and the [sync proposal](../../.context/ideas/2026-10-03-icloud-sync-plan.md) |
| Handoff and Spotlight | Deferred until assets resolve on both devices | Plan section 6 |
| Additional editable iPad windows | Deferred (Phase 6B) | KRMA-1379 |
| Shared libraries through CKShare, smart-preview editing, referenced originals in sync | Out of scope | Sync proposal sections 4 and 12 |
| Library package placed in iCloud Drive | Rejected | Sync proposal section 4 |

## Explicitly deferred from 1.0

- Automatic CloudKit synchronization, Handoff and Spotlight (Phase 6A, KRMA-1378).
- Additional editable iPad windows and scenes (Phase 6B, KRMA-1379).
- Background continuation of exports and transfers, until B5-02 and B5-03 qualify it.
- Derive-Look from a RAW and JPG pair. Automatic dust suggestions unless qualified. Pencil pressure,
  hover, squeeze and double-tap.
- Directory-package transfer through providers. Selected-asset transfer with full history. Referenced
  (non-embedded) originals.
- HDR and EDR. External editor round trip on iOS.

## Identity and revision compatibility with the CloudKit proposal

The proposal's record model needs stable library identity, stable asset identity, immutable revisions
and content-addressed Looks. The transfer design supplies all of these. The table records where the
proposal's wording conflicts with that design or with the shipped format.

| Proposal element | Result | Basis | Required resolution |
| --- | --- | --- | --- |
| Logical `libraryID`, asset UUIDs as record names, content hash for verification (sections 3.1, 5.3, 6.6) | **Compatible** | `PortableLibraryPackage.swift:14` holds `libraryID`. P0-06 preserves IDs and hashes exactly across transfer | None |
| Immutable revisions, content-addressed Looks, `headDocument` as canonical `EditDocument` JSON (sections 3.1, 5.3) | **Compatible** | Revisions are immutable files. Looks are hash-addressed. P0-10 gates `EditDocument` version 7 | Reuse the canonical JSON and version gate for `headDocument` |
| Local index, caches, previews, masks as projections (sections 3.1, 5.3) | **Compatible** | Excluded from transfer. Rebuildable | None |
| `packageInstanceID` in `manifest.json`, regenerated by create, restore and join (sections 6.8, 7.1) | **Conflict** | P0-06 keeps instance identity outside the manifest and the canonical digest and forbids adopting the sender's instance. A manifest field either clones the sender's ID or forces a rewrite that breaks byte-checkpoint equality | Store the instance UUID in the device registry (KRMA-1314). Bind sync state to `(libraryID, registry instance)`. Drop the manifest field from section 7.1 |
| Finder copy and restore detection through root file identity plus instance ID (section 6.8) | **Compatible in outcome, durability gap** | An unregistered root is a new instance. Binding lost with the app container triggers a rebinding prompt | Keep the binding in the registry. Test container restore in 6A |
| `revisionID` and `parentRevisionID`, allocated and recorded at commit (sections 6.1, 7.1) | **Compatible in direction** | Today a revision carries only `revision: UInt64` (`PortablePackageEditSidecar.swift:15-20`). Numbers are assigned as `max + 1` per asset (`:438-464`). P0-06 notes numbers have no cross-copy meaning | Allocate random revision IDs at commit. Record the parent at commit |
| Schema-1 `revisionID = UUIDv5(assetID, localRevision)` (section 7.1) | **Conflict** | A function of `(assetID, n)` cannot distinguish two different revision-`n` bodies made on copies that diverged before sync. Ancestry and equality become wrong | Derive from the canonical revision bytes: `UUIDv5(assetID, SHA-256(canonical bytes))`. Identical bytes keep one ID across transferred copies. Different bytes get different IDs |
| Ordinal file layout `Edits/<n>.json`, `Metadata/<n>.xmp`, current pointer (section 7.2) | **Gap** | A remote revision needs a local ordinal. Renumbering changes paths and XMP names. Keeping ordinals as the canonical key makes merges depend on local counters | Decide in 6A whether ordinals become a projection with a canonical `revisionID` map in the pointer. The choice becomes canonical bytes |
| "Additive changes. Keep `minimumReaderVersion` unchanged so older builds open the package" (section 7) | **Gap** | P0-10 observed that shipped `open()` ignores `minimumReaderVersion` and feature flags. It does not check the revision envelope `schemaVersion`. Typed rewrites drop nested unknown members. Additive fields are unsafe until the gate ships | The enforced gate ships in a Mac release before any sync writer (P2-03 and the P0-10 release sequence) |
| `deviceID` never stored in the package (section 5.4) versus `deviceID` and `deviceName` in revision schema 2 (section 7.1) | **Conflict** | The proposal contradicts itself. A device display name in canonical bytes would travel in every transfer archive and into divergent copies, which leave the device | Store no device name in the package. If authorship needs an identifier, use a per-installation pseudonym distinct from the sync device ID. Record the decision in the 6A ADR |
| HLC fields and `syncStamp` in membership summaries (sections 6.1, 6.3, 7.1) | **Decision needed** | These are canonical bytes. A sync-only stamp change makes a copy differ from its checkpoint, and P0-06 treats any byte difference as a change | Choose in the 6A ADR. Either keep stamps in the device ledger and rebuild the reconcile pass from revision state, or accept that sync-only changes count in checkpoints. Either is consistent with transfer |
| Removal and reclaim: `removedHLC`, `reclaimedAt`, `reclaimedBy`, quarantine (sections 6.7, 7.1) | **Compatible need, shared gap** | Membership has only `isTombstone` and `deletedRevision` (`PortableLibraryPackage.swift:199-220`). Reclaim deletes quarantine directories (`PortablePackageTrash.swift:188-230`) with no recorded disposition. P0-06 needs the same disposition for transfer | Add an explicit transactional disposition in P2-03, shared by transfer and sync |
| Originals embedded only, `storage: "cloud"` as a later source state (sections 6.6, 7.1) | **Compatible for 1.0** | Transfer carries embedded originals only. Referenced sources are unsupported (P0-06) | The cloud state is a new source state. It goes through the P0-10 gate in 6A |
| Deterministic import IDs `UUIDv5(libraryID, contentHash)` (section 6.5) | **Conflict with a current constraint** | Contradicts the KRMA-390 rule that identity is not derived from bytes | Not needed for 1.0. Copies keep IDs, and independent imports get distinct random IDs (duplicates, not collisions). Needs an ADR before 6A |
| Lease and `manifest.lock` with device name, host ID and PID (sections 3.1, 5.4) | **Compatible with a P0-05 gap** | The Mac lock stores `deviceName`, `hostID` and `processID` (`PortablePackageTransaction.swift:101-125`). iOS uses the P0-05 session lock. Background sync needs a writer while suspended, which is unqualified until B5-03 | Sync on iOS is foreground-only until B5-03 qualifies background writes |

## Observed versus hypothesized

| Hypothesis | Observed | Consequence |
| --- | --- | --- |
| Logical identity and immutable revisions carry over to CloudKit unchanged | Confirmed by source and plan: `libraryID`, asset UUIDs, content hashes, immutable revision files, hash-addressed Looks | Transfer and sync share logical identity |
| The manifest-level instance ID in the proposal is compatible with transfer | Contradicted by the P0-06 design, which keeps instance identity outside the manifest and the digest | Amend sections 6.8 and 7.1 before 6A |
| Schema-2 revision fields are additive and safe with `minimumReaderVersion` unchanged | Contradicted. `FormatCompatibilityContractTests` passes 11/11 on this revision and shows no enforcement, an unchecked revision `schemaVersion`, and nested unknown-member loss on typed rewrite | The gate must ship first |
| CloudKit can exclude the Media zone from automatic fetch (gate G1) | The iPhoneOS 27.2 SDK declares `CKSyncEngine.FetchChangesOptions.Scope.allExcluding(_:)` (iOS 17 and later). The probe type-checks. Runtime behaviour is unverified | G1 stays open until a signed container run in 6A |
| `CKSyncEngine`, `CKRecord` and `CKAsset` usage compiles in Swift 6 mode without opt-outs (gate G2, API shape only) | The probe compiles for iPhoneOS and macOS 26 with Swift 6 and warnings as errors. A negative control is rejected | Compile-level evidence only. G2 stays open for the full engine |
| A second writer for the same package in one process is refused on Mac | Existing test `PortablePackageTransactionTests.testLeaseContentionRenewalExpiryAndExplicitBreaking` passes on this revision | The lease supports one writer. iOS suspension behaviour remains B5-03 |
| A second Mac window would be an independent session | Contradicted. One `AppViewModel` is shared by all windows (`AppLaunch.swift:13`, `KromoraScene.swift:13-14` and `:44-45`) | Additional windows need real per-scene state, not a second view |
| A revision number alone can identify a revision across copies (proposal's schema-1 derivation) | Contradicted by construction. Two different bodies can share `n` | Content-derived legacy IDs |
| Reclaimed and retained-trash assets can be told apart in membership | Contradicted. Only `isTombstone` and `deletedRevision` exist. Quarantine presence is the only signal | Add a disposition field in P2-03 |

## Feasibility gaps and follow-on dependencies

### Sync track (KRMA-1378, Phase 6A)

Start only after 1.0 transfer is qualified. The gaps are independent of windows.

| Gap | Why it matters | Prerequisite or owner | Gate |
| --- | --- | --- | --- |
| Instance identity in the device registry, not the manifest | Identity and digest stay stable across copies | P2-01 (KRMA-1314) and an ADR | 6A ADR |
| Enforced compatibility gate, nested unknown-member retention, revision envelope enforcement | Sync fields are unsafe without it | P2-03 (KRMA-1319) and the P0-10 release sequence | A Mac gate release ships before any sync writer |
| Explicit reclaim disposition (retained versus reclaimed) | Remote reclaim needs a defined meaning | P2-03 | 6A |
| Revision identity: content-derived legacy IDs, random commit IDs, ordinal mapping | Divergent edits must merge or stay separate without loss | 6A ADR and P2-03 | 6A |
| Device identity and privacy: no device name in canonical bytes | Archives leave the device | 6A ADR and privacy review | 6A |
| Sync stamps: package or device ledger, and checkpoint semantics | Divergence detection must not flag sync-only changes by accident | 6A ADR | 6A |
| Deterministic import IDs | Changes the KRMA-390 rule | ADR | Before 6A import work |
| Entitlements: iCloud container, CloudKit service, push | Not present in the 1.0 target. Requires a signed build | B5-01 and the sync milestone | Signed build only |
| Spike gates G1 (zone exclusion), G2 (real engine in Swift 6), G3 (`CKAsset` limits for 25–150 MB RAW), G4 (bootstrap rate), G5 (push latency), G6 (sandbox, CloudKit and push end to end) | Sizing and go or no-go | 6A Phase 0 spike on a signed build | 6A go or no-go |
| iOS background writes for sync | Sync while suspended needs a writer | B5-03 | Foreground-only sync until then |
| Joining a transferred copy to sync requires an explicit choice | Prevents an accidental merge of a separate instance | 6A UX decision | 6A |

### Additional windows track (KRMA-1379, Phase 6B)

Independent of sync. Requires the single shared session owner to exist first.

| Gap | Evidence | Prerequisite or owner | Gate |
| --- | --- | --- | --- |
| Per-scene navigation, selection and transient tool state over one session owner | One `AppViewModel` is shared by all windows (`AppLaunch.swift:13`, `KromoraScene.swift:13-14` and `:44-45`) | P1-06 scene policy, P3-04 session owner, 6B design | 6B |
| One active document and one mutation scheduler per session. Per-asset arbitration between scenes | Plan sections 2 and 3. The editor holds one active document | P3-04 (KRMA-1335) and 6B | 6B |
| Preview and frame identity per scene | `PreviewCoordinator` keeps one revision counter (`PreviewCoordinator.swift:92`). The render ledger is keyed by asset, so two scenes can race on one asset | P3-02 and P3-03 extension | 6B |
| Scene lifecycle and restoration per scene. Checkpoint aggregated across scenes | Lifecycle is per scene in SwiftUI. Checkpoints must be aggregate | P2-13 (KRMA-1324) | 6B |
| Writer ownership: a second scene reuses the session and never opens a second writer | Lease contention is refused in-process on Mac (`PortablePackageTransactionTests.swift:86-96`) | P2-02 (KRMA-1316) | 6B |
| 1.0 iPad scene policy: exactly one writable scene | Plan sections 2 and 10. Scene manifests from the P0-08 prototype allow mock scenes | P1-06 (KRMA-1310). Verify against the iOS 26 SDK which scene declaration keeps a second writable scene from appearing | 1.0 |
| Keyboard, focus and commands per scene | Command routing is shared today | P4-10 (KRMA-1359) | 6B |
| Multi-window qualification on iPad: Stage Manager, resize, external display | Simulator resizing is an in-app width constraint only (P0-08) | B5-05 (KRMA-1376) | 6B exit |
| Mac multi-window stays shared or becomes independent | Today's Mac windows share state | Product decision | Not in 1.0 |

### 1.0 gaps owned by existing tickets

These are not new. They are listed so the matrix's Provisional and Core rows have owners.

- Enforced compatibility gate and nested unknown-member retention: P2-03 (KRMA-1319).
- Instance registry and index keyed by instance rather than logical ID. `KromoraStorage.indexURL(for:in:)` keys by `libraryID` (`KromoraStorage.swift:58-62`): P2-01 (KRMA-1314).
- Lease and suspension semantics, including iOS locks: P2-02 (KRMA-1316) and B5-03 (KRMA-1374).
- Verified archive container: P2-14 (KRMA-1327).
- Photos original and provider qualification: P2-08, P2-18 and B5-04 (KRMA-1375).
- Semantic and range masks: P4-21 (KRMA-1362) and B5-02 (KRMA-1373).
- Render budgets and admission on device: P3-02 (KRMA-1321) and B5-02.

## Provisional capabilities awaiting B5 evidence

| Capability | Current evidence | B5 ticket | What it needs | If unqualified |
| --- | --- | --- | --- | --- |
| RAW decode and controls per camera and OS | Simulator and Mac on one Sony ARW and two ProRAW DNG ([render feasibility](mobile-render-feasibility.md)) | B5-02 (KRMA-1373) | Real devices and a camera matrix | Core. Keep stored values, withhold the claim |
| Semantic and range masks | Mac Vision success. Simulator Vision failed (`E5RT`, inference context) | B5-02 | Device mattes and quality | **Scope decision** |
| Large HEIF encodes and hardware HEVC | Small HEIC encodes on simulator | B5-02 | Device encodes at full size | Remove unvalidated format |
| RAM-tier budgets | Model only ([resource budgets](mobile-resource-budgets.md)) | B5-02 | Measured footprint, `os_proc_available_memory`, thermal | Core for no-loss. Adjust values |
| Background GPU continuation | SDK audit only | B5-02 | Entitlement and device run | Stays disabled. Foreground path remains |
| Suspension, termination, lease, protection, low disk | Deterministic and simulator tests ([package durability](mobile-package-durability.md)) | B5-03 (KRMA-1374) | Real suspend, kill, relaunch | Core. Pause writes on uncertainty |
| Photos originals, cloud-only assets, permissions | Fakes and simulator ([original import](mobile-original-import.md)) | B5-04 (KRMA-1375) | Real library and access states | Core. No substitution |
| Archive round trips through providers, AirDrop, removable media | Mac prototype ([library transfer](mobile-library-transfer.md)) | B5-04 | Real providers and devices | Core for the archive path. Directory transport stays off |
| Touch, Pencil, pointer, accessibility, colour viewing | Simulator and state tests ([editor design](mobile-editor-design.md)) | B5-05 (KRMA-1376) | Hardware and assistive services | Convenience or Core by row, per the matrix |
| CloudKit gates G1 to G6 | Compile probe only | 6A spike (KRMA-1378) | Signed build and container | Sync milestone stays closed |

## Recommendation and implementation prerequisites

1. **Freeze the 1.0 format as format 1 with no new durable sync fields.** Ship the enforced admission
   gate (P2-03) in the first mobile build that writes packages, so that build and later Mac builds
   refuse packages they cannot read before any write. Shipped Mac builds cannot be protected
   retroactively (P0-10).
2. **Keep the local instance UUID in the device registry.** Amend the proposal to remove
   `packageInstanceID` from `manifest.json` and to bind `Binding.json` to the registry instance.
3. **Add an explicit reclaim disposition in P2-03.** Transfer and sync both need it.
4. **Keep canonical bytes free of device names.** Record authorship in the 6A ADR.
5. **Open the 6A ADR before any sync code.** It covers revision identity (content-derived legacy IDs,
   random commit IDs and the ordinal mapping), where sync stamps live, deterministic import IDs,
   device identity and foreground-only iOS sync until B5-03.
6. **Keep windows independent.** P1-06 enforces one writable scene on iPad. 6B starts only after P3-04
   and P2-13 land and B5-05 provides iPad multi-window evidence.
7. **Keep the matrix living.** This document is the 1.0 snapshot. P4-16 promotes it to a maintained
   matrix under `docs/product/` once capabilities ship, with per-row evidence.

## Open limitations

- No CloudKit container, entitlement, account or network call was made. G1, G3, G4, G5 and G6 are
  unexecuted.
- The compile probe proves API shapes only. It does not prove the engine's behaviour, its concurrency
  at runtime, or any sync semantics.
- No physical device, display capture or Photos library was used. Every device-dependent status is
  provisional.
- The matrix records intent and dependencies. It is not a claim of shipped behaviour, and it changes
  no product contract.
- The sync proposal is not edited here. The amendments above are handoffs for the 6A milestone.

## Reproduction

From the project root on the audited revision:

```sh
scripts/test-affected.sh FormatCompatibilityContractTests MobileLibraryTransferPrototypeTests PortableLibraryValidationTests
scripts/test-affected.sh PortablePackageTransactionTests/testLeaseContentionRenewalExpiryAndExplicitBreaking
Prototypes/MobileCloudKitProbe/build.sh <output-directory>
xcrun --sdk iphoneos --show-sdk-version
```

The results are in the [evidence file](evidence/mobile-launch-scope.txt).

## Handoffs

| Ticket | Outcome from this document |
| --- | --- |
| KRMA-1319 (P2-03) | Enforced gate. Nested unknown-member retention. Reclaim disposition. Revision envelope schema enforcement. Shared by transfer and sync |
| KRMA-1314 (P2-01) | Instance identity in the registry, not the manifest. Index and projection keyed by instance |
| KRMA-1316 (P2-02) and KRMA-1324 (P2-13) | One writer per package per process. Foreground-only iOS sync gate until B5-03 |
| KRMA-1310 (P1-06) | One writable scene on iPad. Verify the scene declaration against the iOS 26 SDK |
| KRMA-1335 (P3-04), KRMA-1321 (P3-02) | Per-scene frame identity and session ownership, recorded for 6B |
| KRMA-1372 to KRMA-1376 (B5-01 to B5-05) | Provisional rows and procedures in the table above |
| KRMA-1378 (sync, Phase 6A) | Amendments, ADR items and spike gates in the sync track |
| KRMA-1379 (windows, Phase 6B) | Per-scene prerequisites in the windows track |
