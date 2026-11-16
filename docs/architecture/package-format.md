# Portable library package format

> **Format reference, not an implementation-phase plan.** The phase wording below records the
> format's design origin. Current runtime ownership and data-safety behavior (backup/restore is
> unwired model code) are specified in
> [Storage](storage.md) and [Application](application.md).

The format began as a read/write contract; the transaction journal, import, edit sidecars, and
catalog canonicalisation have since shipped on top of it, and their runtime behavior is governed by
the storage and architecture guides.

```text
<library>.kromoralibrary/
  manifest.json
  Catalog/Membership/00.json … ff.json
  Assets/<first-two-uuid-hex>/<asset-uuid>/asset.json
  Assets/<first-two-uuid-hex>/<asset-uuid>/Original/source.<ext>
  Assets/<first-two-uuid-hex>/<asset-uuid>/Edits/<revision>.json
  Assets/<first-two-uuid-hex>/<asset-uuid>/Metadata/<revision>.xmp
  Looks/<sha256>.cube
  Recovery/Quarantine/<asset-uuid>/          # package-owned removed assets
  Recovery/Transactions/, Recovery/Staging/  # in-flight journals and same-volume staging
  Recovery/Backup/                           # verified-backup metadata
  Derived/Previews/, Derived/Thumbnails/     # optional, rebuildable caches (STORAGE_POLICY)
```

All JSON objects are UTF-8. Writers emit sorted known keys. Unknown top-level members are retained
as their original JSON member bytes when a record is read and rewritten; this permits additive
schema evolution without silently deleting fields from a newer producer.

`manifest.json` contains:

| Key | Type | Meaning |
| --- | --- | --- |
| `formatVersion` | integer | Package format version. |
| `libraryID` | UUID string | Opaque package identity. |
| `createdAt`, `createdBy` | ISO-8601 string | Creation information. |
| `writerVersion`, `minimumReaderVersion` | string | Compatibility markers. |
| `membershipShardCount`, `membershipShardPrefixLength` | integers | `256` shards selected by two lowercase hex UUID characters. |
| `featureFlags` | string → boolean | Additive capabilities. |
| `recoveryFormatVersion` | integer | Version of the `Recovery/` journal layout (currently 1). |

Each membership shard has `shard` and `entries`. An entry contains `assetID`, the package-relative
`recordPath`, `addedRevision`, optional `deletedRevision`, `isTombstone`, and a `summary`. The summary
contains capture date, rating, flag, label, camera make/model, lens, pixel dimensions, aspect ratio,
display name, and the current asset revision. It is sufficient for membership, rough-state, sort,
and filter work without opening `asset.json`.

The summary's optional `coarseLocation` powers the Library location facet. It is a one-degree grid
cell (about 110 km, for example `≈38° N, 122° W`) rounded on-device from the original's GPS tags
when the asset is imported; precise coordinates are never copied into the index. No reverse
geocoder or other network lookup is used. Absent means the original has not been read for GPS (every
package written before this field; the facet lists these as "Unknown"); the empty string means it was
read and has no GPS (the facet's "No location" value). Older packages decode unchanged.

The summary's optional `captureSettings` object (`focalLength` in millimetres, `iso`, and
`aperture` as an f-number, each optional) powers the Library focal length, ISO, and aperture range
filters. Absent means the original has not been read yet (every package written before this field);
a present object with missing members means the original was read and lacks those values, so such
photos never match an active range. Import fills it from the original's EXIF. For older packages the
session runs a resumable, background-priority repair after its other summary repairs: one membership
shard per job, read under the writer mutation lock and merged into a fresh shard read before commit.
The same pass fills a nil `coarseLocation`. Unreadable originals stay nil, still-nil summaries are
the durable resume marker, and an interrupted open continues at the remaining shards next time.

The summary's optional `captureDateISO` is a sortable `yyyy-MM-ddTHH:mm:ss` capture time in the
camera's local time (EXIF carries no zone) that powers the Library capture-date range filter, which
compares whole days inclusively. `captureDate` stays a locale-formatted display string and is never
compared. Absent means the original has not been read yet; the empty string means it was read and
has no valid capture date, so such photos never match an active date range. Import fills it, and the
same resumable repair pass above fills it for older packages.

An `asset.json` record contains `identity` (the KRMA-390 opaque UUID plus immutable source
fingerprint), `source` (embedded relative path or reserved referenced bookmark), `isRemoved`,
`currentRevision`, and `editHistory` pointers. A virtual copy also has an optional `copyOfAssetID`
link to its source asset; it owns a different UUID, original file, library metadata, and edit
history. Its membership summary uses a copy-marked display name, while ratings and flags remain
independent values on each member. `isRemoved` is false for active records and true for
records retained in package-native quarantine (older records without the field decode as false).
Each edit pointer has a revisioned Kromora JSON path and an optional XMP path. Paths are locators
only. They are resolved against the package root at the render boundary and never enter portable
identity or cache keys.

## Edit revisions and Looks

Every edit commit appends a new immutable `Edits/<revision>.json` document. The document contains
the complete `EditDocument` plus content-addressed Look references. The matching
`Metadata/<revision>.xmp` packet carries the asset UUID, revision, and the exact Kromora document in
the `kromora:` namespace, so an XMP-aware tool can identify the revision without understanding
Kromora's render graph; a reader validates that the two representations agree. Native revision
records may also carry an optional `snapshotName`; this names an intentional saved interpretation
without changing the XMP edit payload. Named snapshots are retained during ordinary revision
compaction. The editor's history browser reads the immutable revision list and restoring an older
state appends a new revision, preserving the branch and its earlier commits.

Malformed or truncated XMP is a critical edit-data error: it is reported as a typed read failure and
can be moved to `Recovery/Quarantine/` for support/rebuild workflows. It is never replaced with a
neutral document silently.

Look bytes are embedded in `Looks/<sha256>.cube`. Multiple assets and revisions can point to the
same content hash, so one byte-identical Look is stored once while each revision remains
self-contained from the user-facing Look browser.

The `source.storage = "referenced"` form and its optional security-scoped bookmark are reserved
schema fields. The format round-trips them but exposes no referenced-asset UI or resolver behavior;
copy-on-import remains the only product workflow.

The format creates all 256 shard files, including empty shards. Asset and shard writes validate UUID
shard placement and reject absolute paths, backslashes, empty path components, and `..` traversal.

## Package-native trash

Package-native trash is the production deletion boundary; KRMA-371's earlier folder-backed Library
deletion behavior is historical. This package lifecycle operates only inside a `.kromoralibrary`
package and does not call that workflow.

For a package-owned embedded asset, **Remove from library** atomically tombstones the membership
entry, marks the asset record removed, and moves the complete `Assets/<shard>/<assetID>/` directory
to `Recovery/Quarantine/<assetID>/`. The original and edit sidecars remain recoverable until the
user restores the asset or explicitly confirms **Reclaim space**. Restore reverses the move and
clears the tombstone. The tombstone remains in the membership shard after reclaim so an older backup
cannot resurrect the asset.

Referenced assets are never moved, opened, or deleted by these operations. Remove marks only the
package record and membership entry; reclaim reports the referenced asset as skipped. The external
file lifecycle remains with its owner.

Reclaim stages each quarantined directory into the transaction journal's same-volume staging area
and deletes it only when the explicitly confirmed reclaim transaction commits. No ordinary package
write, recovery rollback, edit operation, or automatic maintenance path may permanently delete an
original.

## Layout questions

These were left open by the completed package implementation plan.

- Previews are one file per asset under `Derived/Previews/`, not membership shards. [Storage](storage.md) is the runtime rule.
- Referenced originals remain a reserved `source.storage = referenced` field. The product copies on import and does not ship a referenced-asset browser.
- Same-volume import staging uses `clonefile`. A separate qualification against APFS snapshots was not recorded.

Membership tombstones are retained without a churn cap. Reclaim removes quarantined originals. It does not define a tombstone budget.
