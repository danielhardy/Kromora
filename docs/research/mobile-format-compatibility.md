# Format and release compatibility contract (P0-10)

Decision proposal for KRMA-1301, 21 December 2026. It defines the schema, feature and release
compatibility rules that staggered Mac and iOS/iPadOS releases must obey, builds on the transfer
and identity design in [P0-06](mobile-library-transfer.md) and the transaction and migration
prerequisites in [P0-05](mobile-package-durability.md), and ends with the gate every future Mac change
must pass. The shipped format is documented in [Package format](../architecture/package-format.md).

## Audit

Audited revision `399ad3af85cf34340621d6ae9829d77a4c185277` (macOS 27.2.1, Xcode 27.2, Swift 6.4.2,
macOS SDK 27.2). Read `PortablePackageManifest`, `PortableLibraryPackage.validateManifest`,
`PortablePackageJSON` unknown-member retention, `PortablePackageEditRevision`, `EditDocument`
decoding and `AdjustmentNode`. The characterization tests are in
`Tests/KromoraKitTests/FormatCompatibilityContractTests.swift`; results are in
[the evidence file](evidence/mobile-format-compatibility.txt).

### Observed versus hypothesized

| Hypothesis | Observed | Consequence |
| --- | --- | --- |
| Manifest version fields gate old readers | **False.** `open` accepts `formatVersion` 99, `minimumReaderVersion` `"99.0"`, `recoveryFormatVersion` 99 and a `true` unknown feature flag. It rejects only `formatVersion <= 0`, empty version strings and non-256-shard geometry. A missing manifest member fails closed. | Shipped Macs cannot be protected by bumping any manifest field. Packages written by a newer build are opened and mutated as if understood. |
| Unknown JSON survives rewrites | **Partly.** Unknown *top-level* members of the manifest, membership shard and `asset.json` round-trip byte-for-byte. Members nested in a shard entry, a summary, or an `editHistory`/pointer object are dropped when the typed value is rewritten. | Additive evolution is safe only at the three top levels. Any required nested field written by a newer build is destroyed by an older writer's next save. |
| Edit revisions are protected from loss | **Partly.** `EditDocument.version` newer than 7 fails decode (refuse, never narrow); older versions migrate and restamp. But unknown members in a revision JSON are not retained by a re-encode, and the envelope `schemaVersion` is written but never checked. | Safe today because revisions are immutable and nothing re-encodes them. A future copy, migration or repair that re-encodes would lose data silently. |
| New render stages fail loudly | **Only if versioned.** An unknown `AdjustmentNode` case fails decode. An unknown *key* in a current-version document is silently ignored and not re-emitted. | A new render-affecting stage MUST bump `EditDocument.currentVersion`, or an old reader renders without it and then writes a document missing it. |

## Version axes

| Axis | Today | Meaning |
| --- | --- | --- |
| Package `formatVersion` | 1 | Directory layout and the meaning of required records. Bumped only when an old reader cannot be correct. |
| `recoveryFormatVersion` | 1 | `Recovery/` journal layout. Independent: a reader that does not know it must not run recovery or write. |
| `minimumReaderVersion` / `writerVersion` | `"1.0"` strings | Today advisory. Redefine as dotted numeric, compared component-wise, never lexically. |
| `featureFlags` | `{}` | Additive capabilities. Redefine below. |
| `EditDocument.version` | 7 | Render-graph schema. Authority for "can this build render this edit". |
| `PortablePackageEditRevision.schemaVersion` | 1 | Revision envelope. Must become enforced. |
| Transfer archive version | proposed (P0-06) | Envelope; independent of package format. |
| Local registry and projection schemas | app-local | Rebuildable; never travel with a package. |

## Contract

1. **Admission before anything else.** Open, import, transfer-in and migration evaluate
   `formatVersion`, `recoveryFormatVersion`, `minimumReaderVersion` and feature flags before reading a
   shard, running recovery or taking a writer lease. A failure is a typed `incompatible` outcome
   carrying the required version and the app that provides it. No file is written.
2. **Rule.** Admit read/write only when `formatVersion <= supportedFormat`,
   `recoveryFormatVersion <= supportedRecovery`, numeric `minimumReaderVersion <= appReaderVersion`
   and every `featureFlags` key set `true` is in this build's *required-feature allowlist*.
   A `false` or absent flag means unused. Unknown flags set `false` are ignored.
3. **Feature classes.** Each flag is declared at introduction as one of: *optional-preserve* (an old
   writer may edit the library if it preserves the data byte-for-byte, so it is not listed as
   required), *required-write* (old reader may read but must not write), or *required-read* (old
   reader must refuse). Only the last two appear as `true` flags. The default for a new flag is
   required-read.
4. **Unknown-field preservation.** Every record an older build may rewrite retains unknown members
   at every nesting level, not only the top. Raw-member retention extends to membership entries,
   summaries, edit pointers/history, and edit revision envelopes. A record whose unknown members
   cannot be preserved is a required-read feature. XMP packets keep foreign namespaces verbatim.
5. **Never approximate.** An edit document, stage, Look reference or revision envelope this build
   does not understand is not rendered, exported, rewritten or defaulted. Open the library read-only
   when the problem is confined to specific assets, mark those assets "needs newer Kromora",
   and keep their bytes untouched. Export of an affected asset is refused, not exported without the stage.
   Library-wide features (membership/record schema) refuse the whole library.
6. **Schema bumps.** Any new render-affecting key bumps `EditDocument.currentVersion` and gains a
   fixture; unversioned additive keys are forbidden because old decoders ignore and then delete them.
   `PortablePackageEditRevision.schemaVersion` greater than supported is rejected on read.
7. **Migration.** A migration is an upward transaction under the P0-05 lease: preserve a verified
   pre-migration copy outside the package (relative recovery paths, journal identity validated), validate
   the new schema, publish by atomic rename, and only then raise `formatVersion`/`minimumReaderVersion`.
   Interruption leaves the pre-migration package selectable. Migrations are never silent on
   a library older Macs still read; the user is told the library will require the newer app.
8. **Rollback and downgrade.** Newer to older is supported only through a verified compatible *copy*
   (P0-06 transfer) when a faithful representation is proven; otherwise the user keeps the newer
   instance and the pre-migration copy. Never rewrite a package in place to an older format.
9. **Transfer gate.** The archive CT and import evaluate rule 1–2 against the archive manifest before
   staging. An incompatible archive is kept, not deleted, and not registered as an instance.
10. **Projections.** Indexes, previews, registry and caches are versioned independently and rebuilt
    on mismatch; they never block admission.

### Why a manifest bump alone is insufficient

The shipped admission accepts any value (see Audit). Old Macs that already exist cannot be taught. The
contract therefore has two parts: **new builds enforce rules 1–10**, and **until the minimum supported
Mac build enforcing rule 1 is the floor, nothing may ship that old builds would corrupt**. Concretely
the next Mac release (the *gate release*) adds admission and nested unknown-member retention while
changing nothing on disk. Mobile and any format-2/required-feature writer ship only after the gate
release is the supported minimum, or write only content old builds provably preserve.
Manual extraction or copying of a package directory bypasses the archive gate; this is why the gate
release is a prerequisite, not an optional hardening.

## Unsupported-stage rendering and export policy

| Situation | Library | Render | Export | Edits |
| --- | --- | --- | --- | --- |
| Asset revision has newer `EditDocument.version` or unknown node | Opens, asset flagged | Original shown with "needs newer Kromora"; no partial render | Refused with the reason | Read-only; history preserved |
| Required-read library feature | Refused before open | n/a | n/a | n/a |
| Required-write feature | Opens read-only | Normal | Normal | Refused |
| Mobile lacks a stage (for example a Mac-only effect) but schema is known | Opens | Render-engine capability check: if the stage cannot be reproduced to the P0-04 parity bar, treat as unsupported stage | Refused | Stage-preserving edits of other fields only if the stage round-trips untouched |
| Older version edit | Opens; migrates in memory | Normal | Normal | Next save restamps current version |

## Fixture and version matrix

Fixtures are generated, not committed, except where noted. "Cur" is the build under test, "N-1" the
oldest supported Mac, "Gate" the first build enforcing admission, "Mob" the first mobile release.

| # | Writer to reader | Fixture | Required result |
| --- | --- | --- | --- |
| 1 | N-1 to Gate/Cur/Mob | Format 1 package with every record type, nested unknown members | Open; all bytes of unknown members retained after a no-op edit commit; identical logical IDs |
| 2 | Cur/Mob to N-1 | Package using only optional-preserve features | Opens; N-1 edit leaves optional data intact (nested-retention test from rule 4) |
| 3 | Mob to N-1, required-write feature | `featureFlags` true, unknown | **Cannot be refused by N-1** (shipped gap). Must be unreachable: not produced until Gate is the floor |
| 4 | Future to Gate+, required-read | Format 2, flag true | Typed incompatible, zero bytes written, no recovery run, lease not taken |
| 5 | Future to Gate+, `minimumReaderVersion` `"1.10"` vs `"1.9"` | Numeric compare | `1.10` > `1.9`; lexical comparison is a failure |
| 6 | Future to Gate+, `recoveryFormatVersion` 2 | Journal of unknown layout | Refuse before recovery; journals untouched |
| 7 | Edit doc v8 to Cur | `EditDocument.version` 8 | Asset flagged, bytes retained, export refused, other assets fully usable |
| 8 | Edit doc v1..7 to Cur | Historical documents | Migrate in memory; restamp on next save; neutral for missing fields |
| 9 | Unknown `AdjustmentNode` | Unknown case | Decode failure to flagged asset (never skipped) |
| 10 | Unknown key without version bump | Current-version doc plus extra key | Test fails the release gate: producer violated rule 6 |
| 11 | Revision envelope `schemaVersion` 2 | Newer envelope | Rejected on read once rule 6 lands (today: accepted) |
| 12 | Interrupted migration | Fault at each durable boundary | Pre-migration copy selectable; retry converges; new schema never half-published |
| 13 | Archive in, incompatible | Transfer archive with future manifest | Kept, not staged, not registered, user shown required version |
| 14 | Downgrade | Newer instance and pre-migration copy | Newer instance untouched; compatible copy only when faithful |
| 15 | Mac and mobile both edit after common checkpoint | Two instances | Same-ID divergence per P0-06; no conflation; both open under the same admission |

Today's characterization tests cover only the observed halves of rows 7–9, 10 and 11 (current
behavior, including the GAP cases). Rows 1–6 and 12–15 need the admission and nested-retention
implementation or the P2 transfer work and are the acceptance tests of P2-03, P2-12 and P2-14.

## Compatibility gate for future Mac work

A change must pass this gate if it touches `Sources/KromoraKit/Models/PortableLibraryPackage.swift`,
`PortablePackageEditSidecar.swift`, `EditDocument.swift`, `AdjustmentNode.swift`, XMP encoding, `Recovery/`
layout, or adds any persisted member.

1. State the change class in the PR: *no-disk-change*, *additive-optional*, *additive-required*, or
   *breaking*. Only the first two ship before the gate release is the supported floor.
2. A new persisted member or stage: add it to the version matrix with a generated fixture; confirm the
   no-op rewrite round-trip retains it at every level; confirm an older build's behavior (rows 1–3).
3. A render-affecting key bumps `EditDocument.currentVersion`; update `EditDocument` migration tests.
4. A new feature flag declares its class and is added (or intentionally absent) in the allowlist.
5. `FormatCompatibilityContractTests` must pass. The tests labeled GAP are expected to flip as
   admission and nested retention land; flipping one is a deliberate edit in the same PR that explains it.
6. Never lower an enforced minimum, never remove an allowlist entry that shipped, never rewrite a
   package in place to an older format.
7. Any `breaking` change additionally requires a migration with pre-migration copy (rule 7), a
   downgrade story (rule 8) and a release plan naming the floor build.

## Release sequence

1. **Gate release (Mac).** Admission (rules 1–2, numeric compare), enforced revision envelope,
   nested unknown-member retention, tests for rows 1, 4–11. No on-disk change. Raises the supported
   floor.
2. **Mobile beta.** Reads and writes format 1 only, optional-preserve features only, until the gate
   release is the stated minimum.
3. **Later format or required features.** Allowed only after the gate release is the floor and the
   migration and downgrade tests (rows 12–14) pass.

Staggered releases: while any supported Mac predates the gate release, mobile writes must be provably
preserved by it (row 2). Packages carried between devices via the archive are gated at import; directory
copies are not and are therefore limited to row 1–2 content.

## Handoffs

| Issue | Outcome |
| --- | --- |
| KRMA-1319 P2-03 | Implement admission, numeric version compare, allowlist, enforced envelope version; flip GAP tests; migration with pre-migration copy. |
| Gate release owner | Nested unknown-member retention across entry, summary, pointer, revision envelope; XMP foreign-namespace retention test. |
| KRMA-1327 P2-14, KRMA-1334 P2-12 | Archive-time gate (row 13), both-direction matrix rows 14–15. |
| Mac release process | Add the gate checklist to PR review for the files named above. |

## Limits

Evidence is from local Mac unit tests only. No older shipped Mac binary was run, so the claim that
shipped builds lack admission rests on source reading at the audited revision plus the
`PortableLibraryPackage.open` behavior observed here. Nested retention and XMP foreign-namespace
retention were characterized only for the structures listed. No device, provider, or signed-app
behavior is covered. The proposal sets no marketing version numbers.
