# Apple Photos libraries: proposal and implementation plan

**Date:** 2026-12-29

**Status:** Idea. No DispatchGraph tickets and not a release commitment; it moves to `../plans/` once it is approved and ticketed. It changes
[ADR-001](../../.dg/decisions/ADR-001-portable-library-package-sequencing-and-safety-b.md) (no referenced-asset
UI in v1) and the "Library product boundary" in [Application architecture](../../docs/architecture/application.md),
so the owner decisions in section 11 come before any ticket. Current contracts stay authoritative until a phase
ships and updates them.

## 1. Goal

A photographer who keeps everything in Apple Photos can point Kromora at it and edit, without importing and
without a second copy of the originals.

- Apple Photos stays the only home for the pictures.
- Kromora can show a filtered view: RAW only, one album, Favorites, or everything.
- Edits are non-destructive and keep Kromora's history, Looks, masks and retouch.
- The user can write a finished edit back to the same photo in Photos, and revert it.
- Today's Kromora libraries behave exactly as before.

### Not in this plan

- Two-way sync between a Kromora library and a Photos library, or merging them.
- Converting one kind of library into the other (export and import already cover moving photos).
- Deleting photos from Apple Photos.
- Video. Live Photos are treated as stills; their motion is left alone.
- Kromora's own cloud sync ([idea](2026-10-03-icloud-sync-plan.md)).
- A fallback for macOS releases earlier than 26.

## 2. Product behavior

A **library kind** is chosen when a library is created, and does not change afterwards. It is not a toggle on an
existing library: a toggle has no good answer for what happens to edits and imported originals when it flips.

| Kind | Originals | Kromora stores |
| --- | --- | --- |
| Kromora library (today) | Copied into the package | Originals, metadata, edits, caches |
| Apple Photos library (new) | Stay in Photos | Membership, metadata, edits, caches |

- **Create:** choose "Apple Photos library", grant access, choose a scope. Opening it uses the same library
  switching as today (on the Mac, this applies at the next launch).
- **Scope:** a setting that can be changed at any time: All photos, RAW only, Favorites, or an album. Changing it
  never changes anything in Photos. A photo that leaves the scope is hidden, and its Kromora edits are kept.
- **Browse and edit:** the same Library and Edit screens. Import is absent; photos appear when Photos gets them.
- **Save to Photos:** an explicit action. Editing alone never changes the Photos library.
- **Unavailable photos:** iCloud-only originals show the thumbnail and download when opened, with progress and
  Cancel. Photos deleted in Photos are shown as missing until the user clears them.
- **Which Photos library:** PhotoKit reaches the System Photo Library only. Kromora says so in the picker copy.

## 3. What PhotoKit gives us

Checked against the SDK headers on 2026-12-29:

| Capability | API | Note |
| --- | --- | --- |
| RAW filter | `PHAssetCollectionSubtype.smartAlbumRAW` | Membership of RAW+JPEG pairs is **unverified** |
| Cross-device identity | `PHCloudIdentifier` | Content-match fallback can return several matches |
| Incremental changes | `fetchPersistentChangesSinceToken`, change observer | Inserted, updated, deleted local identifiers |
| Non-destructive save | `PHContentEditingOutput` + `PHAdjustmentData` | Rendered file plus our own recipe data |
| Re-open our own edit | `canHandleAdjustmentData` | Gives us the base image instead of our render |
| Revert | `revertAssetContentToOriginal` | |
| Favorite | `PHAssetChangeRequest.favorite` | |
| Ratings, keywords | `rating`, `addKeyword` | **macOS 27 only**, so unusable at a 26 floor without `#available`, which the project does not allow |

To verify on a disposable library in Phase 0, because headers do not answer them:

1. Which assets the RAW smart album contains: RAW only, RAW+JPEG pairs, ProRAW, third-party RAW formats.
2. What a content-editing input hands us for a RAW or RAW+JPEG asset, and which output types are accepted.
3. The practical size limit of adjustment data.
4. When the system asks the user to confirm a change, and whether one prompt covers a batch.
5. What persistent change history returns after it expires, and after the System Photo Library is switched.
6. Time to enumerate and catalog 10,000 and 100,000 assets.
7. Whether `PHCloudIdentifier` values are stable for assets that are still uploading.

## 4. Design

### 4.1 A package that references Photos

The new kind is an ordinary `.kromoralibrary` whose asset sources point at Photos instead of holding an
`Original/` file.

| Option | Assessment |
| --- | --- |
| **A. Package with Photos references (recommended)** | Reuses membership shards, the index, queries and facets, edit revisions, virtual copies, ratings and flags, history, the lease and transactions. New work is at the edges: cataloging, resolving originals, writing back. |
| B. Read PhotoKit live behind a new library protocol | 34 files in `KromoraKit` use the package or session directly. It needs a second query, rating, persistence and history implementation, and PhotoKit cannot query camera, lens or ISO. |
| C. A toggle that imports from Photos automatically | Duplicates originals, which is what the user wants to avoid. |

"No syncing" in option A means no pictures and no user data are copied between two libraries. Kromora still keeps
a catalog of what is in Photos, which it must refresh. That catalog is rebuildable; edits, ratings and flags are not.

### 4.2 Format and identity

- Add `source.storage = "photos"` with the local identifier, the cloud identifier when known, and the original
  filename. `referenced` stays reserved for files and is not reused.
- Declare a required feature flag in the manifest (for example `photosReferences`) so that an older build refuses
  the package instead of misreading it. The admission rule already exists in `PortablePackageManifest`.
- Keep the opaque asset UUID as Kromora's identity. PhotoKit identifiers are locators, never cache keys.
- Library scope and the change token live in the package. The token is device-specific, so it is stored with
  the instance that wrote it and ignored elsewhere.

**Content hash.** `PortablePhotoSourceFingerprint.contentHash` is computed from the original bytes. We cannot
download every original to catalog a library. Recommended: a catalog entry has no fingerprint until its original
is first fetched, and the fingerprint is recorded then. The membership summary already allows a missing
fingerprint for older packages, but the asset record does not. Phase 0 chooses between:

- creating the asset record at first use, so that untouched photos have only a membership entry (preferred: it
  also keeps a large library small), or
- a record with an explicit "not yet fetched" identity.

### 4.3 Catalog and reconciliation

A new actor owns the PhotoKit side behind a protocol, so tests use a fake.

- First open enumerates the scope and writes membership in batches, one shard at a time, off the main actor. The
  Library is usable while it runs.
- Later opens apply persistent changes since the stored token. A change observer applies them while open.
- An expired or unknown token triggers a full comparison, not a rebuild that discards anything.
- From PhotoKit: date, dimensions, favorite, location (stored only as the existing coarse cell). Camera, lens,
  ISO, aperture and focal length are filled from the original once it has been fetched, so those filters are
  partial. The sidebar says how many photos are not yet read.
- **A photo that cannot be found is never removed automatically.** Revoked or reduced access, a switched System
  Photo Library and iCloud still loading all look like deletion. If a large share goes missing at once, show one
  explanation and change nothing.

### 4.4 Originals and previews

- A resolver turns an asset ID into a file URL. The package kind decides whether it comes from `Original/` or
  from PhotoKit. Today `resolveEmbeddedSourceURL` and the `storage == .embedded` guards are the seam to widen.
- Downloaded originals go to a size-capped LRU cache outside the package. The photo being edited or exported is
  pinned. The existing URL-backed `ImageSource` then works unchanged.
- Pick the original with the rule import already uses: the RAW alternate if present, else the original photo,
  never the edited full-size rendition (KRMA-1031). Extract it from `PhotosImportCoordinator` and share it.
- Unedited thumbnails come from `PHCachingImageManager` with the unadjusted version. Edited thumbnails and
  preview frames are Kromora's, as today.
- Background work (idle warmer, analysis, metadata repair) never starts an iCloud download.

### 4.5 Edits and saving to Photos

Kromora edits save to the package exactly as today. "Save to Photos" is a second, explicit step:

1. Render full size with the existing export path.
2. Request a content-editing input and check that the asset has not changed since we read it.
3. Attach adjustment data: format identifier, format version, the `EditDocument`, the revision ID and the hashes of
   any Looks used.
4. Perform the change. Record the saved revision only after PhotoKit reports success, using the same
   write-the-intent-first pattern that `addingToPhotos` uses for export.

- The cell shows whether the photo has unsaved edits, saved edits, or was changed elsewhere since.
- If another app's edit is present, say that saving replaces it in Photos, and ask.
- Adjustment data cannot carry LUT files. Another device without the same Look still shows the rendered photo,
  but cannot re-edit it faithfully. It must say so, and must not silently drop the Look.
- **What travels between devices with iCloud Photos:** the rendered result and the recipe of *saved* edits.
  Ratings, flags, unsaved edits, history and virtual copies stay in this device's package.

### 4.6 Backup, transfer and removal

- `PortableLibraryBackup` refuses referenced sources today. For this kind, it captures edits and metadata and
  states plainly that photos are backed up by Photos.
- Restoring or transferring to another device resolves photos by cloud identifier. Ambiguous matches are left
  unresolved for the user. They are never guessed.
- "Remove from library" hides the photo from this Kromora library and keeps its edits. It never touches Photos.

## 5. Safety rules

These are acceptance criteria for every workstream.

1. Nothing changes in Photos except through an explicit Save or Revert action.
2. Kromora never deletes a photo from Photos.
3. Edits, ratings and flags are never discarded by reconciliation.
4. Missing access or a missing photo fails closed, with a message.
5. An edit is never applied to a different photo than the one it was made on: verify the content hash on
   fetch, and hold the edit for review if the original changed.
6. Behavior of copy-based libraries is unchanged.
7. Swift 6 with no concurrency opt-outs; PhotoKit callbacks cross actors as values.

## 6. Features in an Apple Photos library

| Feature | Behavior |
| --- | --- |
| Light, Color, Effects, crop, masks, retouch, Looks, Auto | Unchanged |
| Undo, history, snapshots, copy and paste of edits | Unchanged |
| Virtual copies | Kept in Kromora only, sharing one Photos original. Saving a copy replaces the photo's single Photos edit |
| Stars, Pick and Reject | Kromora only |
| Favorite | Maps to Photos favorite (new control, owner decision 4) |
| Camera, lens and exposure filters | Partial until originals have been read |
| Import, removable media, card review | Hidden |
| Export, batch export, share, drag out | Unchanged, downloading as needed |
| Original + settings bundle | Unchanged, downloading as needed |
| Library transfer and verified backup | Edits and metadata only |
| Trash and Reclaim space | Hide and unhide only |

## 7. Platforms

Build Mac first, in shared `KromoraKit` code with the PhotoKit types kept behind adapters. iPhone and iPad follow
after the v1.2 release and redesign, and add limited-access selection, background suspension of downloads and
storage pressure. The package format is the same, and required from the start, so no migration is needed then.

## 8. Workstreams

Each row is intended to become about one ticket. Sizes are relative: S, M, L.

### Phase 0: decide and probe (no product changes)

| ID | Work | Size | Done when |
| --- | --- | --- | --- |
| P0-1 | Owner decisions in section 11; new ADR superseding the ADR-001 limit | S | ADR approved |
| P0-2 | Probe on a disposable library: section 3 questions 1–5 and 7, in the signed sandboxed app | M | Findings in `docs/research/`, with commands to reproduce |
| P0-3 | Scale spike: enumerate and catalog 10k and 100k fake and real assets | M | Numbers recorded; catalog strategy chosen |
| P0-4 | Identity design: record at first use, or unfetched identity | M | Format change written and reviewed |

**Gate:** stop or re-plan if RAW originals cannot be read reliably, or if saving back cannot be done without
losing the original.

### Phase 1: read-only Photos library (browse)

| ID | Work | Size | Depends on |
| --- | --- | --- | --- |
| A1 | Format: `photos` storage, required feature flag, older-build refusal test | M | P0-4 |
| A2 | PhotoKit adapter protocol, live implementation and fake | M | P0-2 |
| A3 | Catalog and incremental reconciliation, with missing-asset rules | L | A1, A2 |
| A4 | Create and open flow, permission states, scope picker (All, RAW, Favorites, album) | M | A1, A2 |
| A5 | Thumbnails from PhotoKit; grid, filters and hidden import entry points | M | A3 |

**Exit:** a RAW-scoped library browses, filters, rates and flags; changes made in Photos appear; revoking access
loses nothing.

### Phase 2: edit and export

| ID | Work | Size | Depends on |
| --- | --- | --- | --- |
| B1 | Original resolver seam; share the RAW-selection rule with import | M | A1 |
| B2 | Originals cache with cap, pinning, progress, Cancel and offline messages | M | B1 |
| B3 | Editor open, fingerprint at first fetch, changed-original handling | L | B1, B2 |
| B4 | Export, share, drag out, bundle and virtual copies against referenced originals | M | B3 |
| B5 | Fill capture metadata after fetch; partial-filter messaging | S | B3 |
| B6 | Audit background jobs so none downloads from iCloud | S | B2 |

**Exit:** a usable editor that never writes to Photos. This is a shippable release on its own.

### Phase 3: save back to Photos

| ID | Work | Size | Depends on |
| --- | --- | --- | --- |
| C1 | Adjustment-data format, versioned, with round-trip tests | M | P0-2 |
| C2 | Save to Photos with intent record, conflict check and interrupted-write recovery | L | B3, C1 |
| C3 | Recognize and re-open our own saved edits; unavailable-Look handling | M | C2 |
| C4 | Saved, unsaved and changed-elsewhere states; Revert; external-edit warning | M | C2 |
| C5 | Batch save | M | C2, P0-2 question 4 |

**Exit:** save, reopen, re-edit and revert are correct for JPEG, HEIC, RAW, RAW+JPEG and ProRAW.

### Phase 4: finish

| ID | Work | Size | Depends on |
| --- | --- | --- | --- |
| D1 | Backup, restore and transfer for edits only, resolving by cloud identifier | L | B3 |
| D2 | Usage strings (today they describe import and export only), privacy copy, help, onboarding | S | Phase 3 scope |
| D3 | Contracts: storage, package format, application, README limits, App Store acceptance | S | All |
| D4 | Acceptance pass on a disposable Photos library | M | All |

Phase 5, later and separately planned: iPhone and iPad.

**Parallel work:** A1 and A2 can run together. C1 can start during Phase 2. Most other items share
`PortableLibrarySession` and `AppViewModel`, so land them in order. New state goes in small coordinators;
`AppViewModel.swift` has a line ceiling.

## 9. Testing

- Everything automated runs against the fake PhotoKit adapter with generated fixtures. No automated test or agent
  touches a real Photos library.
- Cover reconciliation (insert, update, delete, expired token, switched library, revoked access), older-build
  refusal, interrupted save, cache eviction, and copy-library regressions.
- Probes and acceptance use a disposable library in the signed app, run under supervision.

## 10. Risks

| Risk | Effect | Response |
| --- | --- | --- |
| RAW adjustment input or output behaves differently than assumed | Phase 3 shrinks or changes | P0-2 first; Phase 2 ships without it |
| Confirmation prompts make batch save unpleasant | C5 weak or dropped | Measure in P0-2 |
| 100k-asset catalog is slow | Poor first open | P0-3; record-at-first-use; background batches |
| Downloads make "Optimize Storage" users wait | Editor feels slow | Progress, Cancel, prefetch only the next selected photo |
| Users expect ratings to appear in Photos | Surprise | Say so where the library is created |
| Two library kinds double the test surface | Regressions | One package model; branch only at source resolution and save |
| App Review on photo access | Delay | Clear usage strings; full access is the core function |

## 11. Decisions for the owner

| # | Question | Recommendation |
| --- | --- | --- |
| 1 | Is this worth reversing the "package owns originals" boundary for a second library kind? | Yes, if Photos users are a target audience. Otherwise better Photos import is far cheaper. |
| 2 | Release after browse and edit, or wait for save back? | Release after Phase 2; it cannot damage anything. |
| 3 | When a photo already has another app's edit, start from the original or from that edit? | The original, with a visible notice. |
| 4 | Offer a Favorite control, or map Pick to Favorite? | Separate Favorite control. Pick means something else. |
| 5 | Which scopes first? | All, RAW, Favorites, one album. No combined rules yet. |
| 6 | Mac only at first? | Yes, after v1.2 ships. |
