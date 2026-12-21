# Mobile original-fidelity Photos and Files import

**P0-07 / KRMA-1296 — 21 December 2026.** Feasibility research for Phase 1/2 and B5-04.
The product behavior remains governed by [storage](../architecture/storage.md) and
[package format](../architecture/package-format.md). See [P0-02](ios-api-build-audit.md),
[P0-03](shared-mobile-architecture.md), [P0-04](mobile-render-feasibility.md) and
[P0-05](mobile-package-durability.md) for SDK, service, decoder and local writer evidence.

## Recommendation

Use native Photos and Files selection, then a **file-backed, verified original** contract shared
by the managed import planner and writer. Every accepted original becomes an independent copy
in the currently selected app-local package. The picker and external locations supply input only.
Keep camera captures, Photos adjustments, and Kromora edit revisions distinct.

The Photos picker is the privacy-preserving selection UI. Request current encoding and a file
representation; this avoids unnecessary conversion where the provider permits it. The received
file is an *unverified candidate*, even if its UTI and filename agree. A JPEG from an adjusted
asset can be an entirely valid JPEG and still differ from the original. No filename heuristic,
advertised type, `itemIdentifier`, `ReceivedTransferredFile.isOriginalFile`, or successful
thumbnail decode establishes camera-original provenance by itself. For the initial beta, use
PhotoKit original-resource retrieval whenever original provenance cannot be established, including
ordinary picker-only JPEG/HEIF selections. An explicitly selected Files export is imported as the
actual bytes of that selected file. If Photos original access is declined or unavailable, provide
a Files alternative (user exports the actual original) or an explicit retry. Keep the selected
candidate diagnostic separate from original admission. A future rendered-copy import feature would
require explicit user choice and separate provenance.

## Original selection and validation policy

| Source | Required behavior |
| --- | --- |
| Standalone RAW (including ProRAW DNG) | Resolve PhotoKit original `.photo` or an explicit RAW original. Require decoder-supported RAW identity from actual file bytes and expected format. Preserve the container and metadata, including DNG linear/Bayer distinctions. |
| Photos RAW+JPEG | Use a named RAW `.alternatePhoto` before `.photo`, as existing Mac provider does. Also accept a RAW primary `.photo`. Enumerate resources and reject ambiguous/missing originals when pairing or resource types cannot establish identity. Once a RAW original is chosen, its transfer or decode failure is an item failure with retry. Never silently import its JPEG companion. |
| Edited Photos still or RAW | Resolve the original named resource above. Exclude `.fullSizePhoto`, adjustment data and adjustment-base/presentation resources as original candidates. The original remains byte-identical even when Photos displays a crop, filter or converted rendition. Kromora creates its own edit history. |
| Ordinary JPEG/HEIF/PNG/TIFF/BMP | Actual type and supported decoder must agree with the selected file and declared expected type. Preserve orientation, capture metadata, ICC profile and all original bytes. Reject mismatches, unsupported or damaged content. Preserve source sidecars only where the existing package import contract explicitly supports them. |
| Files/card directory containing RAW and JPEG | These are independent selected source files. Do not infer PhotoKit pairing from common basename. Show both in review with kind and duplicate status; apply any explicit user selection before committing. |
| Unknown and corrupt, or placeholder without readable contents | Failure by stage (access, download, type mismatch, unsupported decoder, damaged content, space, storage). No durable membership or apparent successful receipt until verified. |

Inspect a file URL using ImageIO and the same renderer-owned RAW decoder/capability policy as
P0-04. A recognized raw UTI still requires a supported decoder. TIFF magic alone is insufficient;
prove RAW using ImageIO RAW identity or DNG metadata and actual RAW decoding capability. Treat
ambiguous generic TIFF/RAW names as unresolved rather than routing a TIFF into the RAW pipeline.
Inspect byte signatures as a quick rejection path using the existing `OriginalFileTypeCheck`
policy, but extend it to URL-backed validation, supported type/dimensions and corruption checks.
Keep content identification, expected format, native geometry, DNG identity and rendering
capability distinct. Never use the preview's embedded raster dimensions as the RAW full extent.

Compute SHA-256 incrementally over the staged actual bytes and compare byte count/hash at the
managed-copy boundary. Source type, display name, original logical identity, metadata and duplicate
decisions are derived from verified input, with names sanitized and stable during review. Use
the canonical duplicate policy and catalog, including explicit import-anyway when offered.
Neither metadata equality nor basename equality is duplicate identity. Do not convert, rewrite
orientation, or strip metadata in an original. Export GPS exclusion and format policies are
separate. Decode or render only for validation/preview.

API basis: [Photos picker encoding and item identifiers](https://developer.apple.com/documentation/photosui/photospickeritem),
[FileRepresentation](https://developer.apple.com/documentation/coretransferable/filerepresentation),
[Photos resource manager](https://developer.apple.com/documentation/photos/phassetresourcemanager),
[limited library](https://developer.apple.com/documentation/photokit/delivering-an-enhanced-privacy-experience-in-your-photos-app).

## Permission, provider and transaction ownership

1. Present `PhotosPicker` with image filtering, ordered multi-selection, `.current` encoding
   and an explicit photo-library instance when identifier lookup matters. Keep picker items in the
   native adapter; return stable job/ordinal values to shared review. Request no Photos library
   access at launch or just to select. Check `authorizationStatus(for: .readWrite)` only for
   original-resource resolution. Explain the need for original bytes before a first request.
   Authorized permits lookup. Limited permits lookup only for accessible assets; distinguish a
   selected-but-inaccessible identifier from a missing resource. Offer the native limited-library
   selection manager or Settings, then retry only those items. Denied/restricted stays a visible
   per-item failure; Files remains available. Recheck at each resource lookup and on resume.
   A missing identifier requires reselection with a library-backed picker. Do not repeatedly
   request permission or infer authorization from picker success. Photos delivery uses independent
   `.addOnly` authorization at delivery time (P3-16), with Files/share alternatives.
2. For current-format transfer, request a `Transferable` with a `FileRepresentation` for the
   supported image type (RAW-specific requests may be tried before generic image). Copy the
   provided file within the importing closure into a unique app-owned staging directory;
   never retain a borrowed URL, request a native image for import, or aggregate original
   `Data` values. Record the provider's advertised UTIs and actual classification independently.
   PhotoKit `PHAssetResourceManager.writeData(for:toFile:options:)` gives the selected resource
   directly to disk. Allow network access after the user initiates transfer. Surface progress
   including waiting for iCloud. That API has no cancellable request ID. Initially cancellation
   means await its completion, suppress publication and remove the stage. For prompt cloud
   cancellation, use `requestData` with bounded sequential chunk writes, retaining the request
   ID and calling `cancelDataRequest`; ensure completion and outstanding writes drain before
   closing the file or releasing staging. Qualify cancellation and backpressure before enabling
   that implementation. Never append chunks into an ever-growing Data buffer.
3. For Files use `fileImporter` multi-select or `UIDocumentPickerViewController` opening in
   place. A separate folder picker requests `.folder`; recursively enumerate allowed descendants
   inside the parent scope, skip symlinks/packages/hidden or nonregular entries and bound the
   enumeration. A removable card or USB volume is a location in Files. No mount discovery or
   unconditional external URL traversal. Start scope for every picker grant (or owned directory
   grant), balance each successful start exactly once, and coordinate reads with
   `NSFileCoordinator`. Consume the accessor URL inside its callback, not the original URL
   afterward. File availability, re-download, rename and detach can fail independently.
   If a provider supplies an already-owned copy, model that ownership explicitly.
   Do not infer permission from path shape or blindly try opening after scope start fails.
   For retry after relaunch use a platform-specific stale-checked bookmark only if justified,
   otherwise require user reselection. Mac `.withSecurityScope` bookmark options are unavailable
   on iOS. Never use a stored external path to recover authority or make an active package live
   on a provider. See [directory grants](https://developer.apple.com/documentation/uikit/providing-access-to-directories)
   and [fileImporter](https://developer.apple.com/documentation/swiftui/view/fileimporter(ispresented:allowedcontenttypes:allowsmultipleselection:oncompletion:)).
4. Stage in a private app-owned directory with random job/item identifiers, safe filename,
   scoped cleanup ownership, available-space preflight and actual byte budget. Reserve peak
   stage + transaction + duplicate-policy cost; allow for delayed provider materialization and
   no clone benefit. Use one bounded transfer/write at a time initially; metadata-only review
   queues can be large without retaining all originals. Retain verified staged files for review
   within a byte/count budget, then reuse the same file for import. Apply backpressure when
   review cannot retain more bytes. Use the package writer's existing transaction and duplicate
   catalog. Managed copy occurs under the captured local instance ID, session token and job ID,
   verified again at commit and receipt. Revalidate hash/length of the embedded original and
   publish membership after successful commit. Do not use thumbnail success as a receipt.
5. Separate per-item outcomes (waiting, copying/download, validating, duplicate, committed,
   skipped, failed with reason, canceled) from overall batch progress. Retain successful
   commits if a later item fails. Retry only unsuccessful items under the same captured library
   identity or a new user-approved job for a different library. Refetch/reselect missing sources,
   and revalidate changed bytes. Distinguish access denial, scope revoked, provider unplugged,
   cloud offline and decoder/type failures. A retry checks canonical membership/hash again so
   repeated receipt after suspension cannot create an unintended duplicate.
6. Cancellation stops scheduling new items and fences off late completion. Drain active workers,
   abort unpublished transactions, and unlink only job-owned scratch when no reader/writer still
   holds it. Confirmed jobs remove staged files only after commit; rejected, canceled and failed
   items clean partial files unless a user-approved resumable job owns a verified stage. On
   startup reconcile known temporary-job manifests under the package/session recovery gate,
   discard unreferenced scratch and retain journal-referenced data until recovery resolves it.
   Do not remove original Photos assets or Files/card originals on import, cancellation,
   library deletion, trash or retry. No background transfer promise until B5-03/B5-04 qualify
   protection and lifecycle on hardware.

## Implementation prerequisites

| Owner | Required change |
| --- | --- |
| P1-04 KRMA-1306 | Extract the native-only access/dialog and media-discovery boundary. Reuse `SecurityScopedResourceAccess`, `SourceImportPlan`, `PackageSourceImportCoordinator`, `PackageSourceImportDestination` and import-open fences. Keep provider operations outside shared domain models. |
| P2-03 / P2-07 KRMA-1322 | Local package writer, fenced mutation scheduler, file-backed managed import, file/folder picker. Reuse `PortablePackageImportSource`, `PortablePackageImporter`, `PortablePackageImportCatalog` and the existing transaction copy+hash path. Add tests for scope balancing, coordinated accessor lifetime, symlink rejection, duplicates, storage and detach/cancel faults. |
| P2-08 KRMA-1326 | Replace `PhotosImportProviding.transferData` / `inspectionData` and mapped-Data cache consumption in `PhotosPickerImportProvider` and `PhotosReviewTransferCache` with an owned file-stage lease, source metadata, validated source descriptor and one-time consumption. Keep resource precedence and progress; test missing resource, RAW pair and adjusted asset, bounded staging and completion during cancellation. The current Mac implementation already streams to a file but returns mapped Data and can delete its backing pathname before downstream consumption. Preserve Mac naming/review/receipt behavior through the shared provider contract. |
| P2-18 KRMA-1331 / P2-09 KRMA-1332 | Bind native selection, explicit read-access management, batch progress/review/retry, and inaccessible originals to the shared import plan. Keep PhotoKit asset and picker item objects inside the adapter. Add injected limited/denied/revoked and cloud-only outcome tests and simulator native picker smoke tests. |
| P2-12 KRMA-1334 | Integrated package import/reopen with exact hashes, duplicates, sample variants, interrupted job recovery, wrong-instance fence and no leaked stages. |
| P3-16 KRMA-1342 | Optional Photos delivery using add-only access and a verified export receipt. |
| B5-04 KRMA-1375 | Hardware, real Photos libraries, cloud/File Providers and card qualification below. |

## Reproduction and test boundaries

Audited repository revision `309a37d033f00c058323bdbb1fa66017ef9fd907`. Host Apple
Silicon, macOS 27.2.1 (26B131), Xcode 27.2 (27B52), Swift 6.4.2, iOS device and simulator
SDK 27.2, deployment target 26.0; test runtime iPhone 17 Pro simulator iOS 26.0 (23A343).
The research-only app under [Prototypes/MobileImport](../../Prototypes/MobileImport) is isolated
from the product targets. No Apple account, signing credentials or physical hardware is used.

From the project root:

```sh
# Optional approved camera RAW and ProRAW from the opt-in P0-04 fixture set.
# If the fixture directory is outside this checkout, set KROMORA_RAW_FIXTURE_DIR accordingly.
rawdir=${KROMORA_RAW_FIXTURE_DIR:-realworldtest}
Prototypes/MobileImport/build.sh "$(mktemp -d)"
Prototypes/MobileImport/run.sh "$(mktemp -d)" \
  "$rawdir/DSC00324.ARW" "$rawdir/IMG_0695.DNG"
```

`build.sh` compiles standalone arm64 device and simulator executables in Swift 6 language
mode with warnings as errors. Optional RAW arguments are copied into a temporary build output
with anonymized names; the source files are read only. `run.sh` builds the UI test variant without
signing, creates a fresh disposable simulator, runs the self-test and native UI test, copies
text output and the XCTest result bundle to the requested output, then shuts down and deletes
its simulator even on failure. The user’s simulator devices and Photos library are outside
the experiment. The report contains hashes and classifications only. Remove the temporary
output (including optional RAW copies) after review. Keep RAW fixtures and result bundles out
of commits.

The probe uses one file at a time, explicit coordination for app-local fixture reads, unique
staging directories and an owning `StagedFile` that removes its directory when released.
It checks that stage directories are empty at the end. It also exposes the native Photos picker
with current encoding, an explicit button for inspection via `FileRepresentation`, an explicit
button to access and compare a PhotoKit original, and the native multi-file picker. The latter
requires security scope and coordinates the copy inside the accessor. The original lookup and
file staging logic are exercised independently of the application package writer. Hash receipts
here describe the source/staged file, not package membership.

Use only a disposable simulator when launching the app with `--self-test --prompt`. This
mode creates and edits synthetic Photos assets and inserts optional approved RAW copies to
exercise resource selection; it requests the test Photos permission. Ordinary interactive
launch has no auto-import or permission request. To inspect particular samples manually, install
the simulator app in a separately created disposable simulator, seed approved samples, select
Photos, use the inspection/comparison buttons, and choose input files through Files. Compare
recorded candidate and selected-resource hashes to the independent source file before drawing
any fidelity conclusion.

The prototype uses a bounded serial operation and offloads the native coordinated Files
copy/validation to an awaited worker. Its Photos validation and deterministic file fixture
checks run synchronously within the research harness. Production must offload classification,
hashing and decode to the shared bounded worker and implement cancellation, quotas, journal recovery,
folder enumeration and managed membership per the contracts above. A thumbnail decode and
an available lazy RAW graph are feasibility signals only; B5-04 requires full RAW development
and package integrity evidence. The initial simulator grant command (`simctl privacy ... grant photos`)
returned success but the app still reported read/write status `notDetermined` (0), even after
launch/terminate and adding the add-only grant. UI automation requests and handles the real
permission alert instead. This is why simulator permission commands alone are insufficient
evidence of actual authorization.

## Observed simulator results

The app-local coordinated copy, incremental SHA-256 and actual format validation passed for the
following inputs. Standard still fixtures were generated in the probe in Display P3 with EXIF
orientation 6 and capture timestamp. The two RAWs are the same opt-in local samples from P0-04.
The exact byte counts and complete hashes are in [the text evidence](evidence/mobile-original-import.txt).

Final reproduction exited 0. The standalone device and simulator builds succeeded with Swift 6
warnings as errors; XCTest recorded two tests with one pass (the self-test plus actual Photos
selection), one explicit skip (the native Files provider no-return observation below), zero
failures and zero runtime warnings. All started simulator runs shut down and deleted their
disposable devices. The final self-test and picker reports were byte-for-byte identical to
the preceding run.

| Fixture | ImageIO type and size | Orientation | Admission / original |
| --- | --- | --- | --- |
| Generated JPEG | `public.jpeg` 640 × 480 | 6 | Standard, hash unchanged. PhotoKit original hash equal. |
| Generated HEIC | `public.heic` 640 × 480 | 6 | Standard, hash unchanged. |
| Generated TIFF | `public.tiff` 640 × 480 | 6 | Standard, hash unchanged. |
| ARW (49,119,232 bytes) | `com.sony.arw-raw-image` 1616 × 1080 | 1 | RAW graph available, file and PhotoKit original preserved. ImageIO reports first-image/preview dimensions; P0-04 established RAW developer extent separately. |
| ProRAW DNG (6,314,074 bytes) | `com.adobe.raw-image` 4032 × 3024 | 6 | RAW graph available, file and PhotoKit original preserved. |
| Same generated JPEG twice | Same SHA-256 | 6 | Identified duplicate; independent file staging hash identical. |
| JPEG named `.dng`, ordinary TIFF named `.dng`, damaged JPEG, missing URL | Mismatch, invalid or unavailable | — | Rejected. Later restoring the missing file allowed its independent retry with the original JPEG hash. |

The real permission alert on the disposable simulator changed read/write status from
`notDetermined` (0) to `authorized` (3). The original-resource provider created actual
Photos fixtures, then streamed and verified the original files. The actual Photos RAW+JPEG
pair returned the same hash as the standalone ARW. The prototype changed the generated
JPEG through PhotoKit with a distinct upright rendering and adjustment data; it observed
a `.fullSizePhoto` resource after the edit, and the selected `.photo` original retained
the pre-edit SHA-256. The initial 64 × 48 oriented edited resource was rejected with
`PHPhotosErrorDomain` 3302; the 640 × 480 source and upright 480 × 640 JPEG adjustment
succeeded. This establishes the original-resource distinction for this fixture and runtime.

A `PhotosPickerItem(itemIdentifier:)` constructed programmatically returned no file
representation. Apple documents that this initializer creates an identifier-only item.
A real selection is necessary to test the provider transfer
([initializer](https://developer.apple.com/documentation/photosui/photospickeritem/init(itemidentifier:))).
The original provider nevertheless retrieved verified bytes from the identifier with PhotoKit
permission. A real two-item native Photos picker selection with `.current` then performed
the file-backed transfer and PhotoKit comparison:

| Selected asset | Native picker advertised / delivered | Resource transfer | Hash equality |
| --- | --- | --- | --- |
| RAW+JPEG pair | JPEG and private thumbnail representations only; JPEG 640 × 480, EXIF 6, 6,571 bytes | RAW ARW, 49,119,232 bytes, independently verified source hash | Different |
| Adjusted JPEG | JPEG and private thumbnail representations only; edited JPEG 480 × 640, EXIF 1, 6,671 bytes | Original JPEG 640 × 480, EXIF 6, 6,331 bytes, independently verified source hash | Different |

Both file transfers through the real picker were valid stills, and both were different from
their camera originals. Current-format selection by itself cannot establish original fidelity.
Actual UTI and decoder classification alone would have admitted both as standard stills.
PhotoKit resource lookup provided both correct originals. This is direct evidence for the
provisional original-access policy, even when RAW is absent from the picker's advertised UTIs.

All per-item staging directories were removed, including failed-copy paths; the native picker
comparison also reported zero remaining stage directories.

**Native Files provider limitation.** The multi-file document picker presented the local
On My iPhone provider, opened the probe's shared Documents folder, displayed the generated
JPEG and accepted its selection (checkmark and enabled Open). On this iOS 26.0 simulator the
picker stayed open after Open and never delivered an item URL, even with the copy/validation
worker off the main actor and a 45-second wait. Device logs listed
`DocumentManager` failed to open URL (2), `NSFileProviderErrorDomain` -1005 (nonexistent item)
and underlying `NSFileProviderResolverErrorDomain` -1012 when resolving the selected bookmark.
The known JPEG remained present in the disposable app container. This is a provider-resolution
observation before our coordinated-read adapter; neither a completed native Files import nor
external security-scope acquisition was established. The separate native Files test records
a skip for this specific no-return condition while keeping the successful Photos test and
deterministic coordinated-copy checks independently verifiable. A returned URL must pass
all hash and cleanup assertions. P2-07 must exercise native Files selection in simulator
integration with other available providers or test fixtures; B5-04 has real provider, folder
and removable-media requirements. No account or physical hardware is necessary to complete
the Phase 0 feasibility decision.
The earlier validation probe with a filter initializer alone misclassified plain TIFF;
the final validation requires actual RAW type or DNG metadata and an available RAW graph.

Initial UI automation exposed a Swift 6 executor check when a PhotoKit change block inherited
the main actor even though the framework called it on its changes queue. The fixture creation
now supplies an explicitly sendable closure. Editing uses a nonisolated input callback and
bounded synchronous PhotoKit change on that callback's operation lifetime, without concurrency
escape hatches. The production importer only reads resources and should continue using
the nonisolated progress callback contract recorded in the Mac implementation.

## B5-04 physical qualification protocol

Use actual supported iPhone and iPad models (lowest-memory phone, typical current phone, compact
iPad, entry iPad and M-series iPad Pro), minimum OS 26 and current shipping OS in the Phase 5A
matrix. Record device/OS/build, app revision, permission level, asset/resource UTIs and chosen
resource class, source size/hash from a known controlled original, actual package size/hash,
decoder capability and dimensions/orientation/profile, transfer and retry status, peak scratch
and available space. Use licensed/generated and locally approved fixtures; omit private
paths, image contents, GPS and asset/account identifiers from shared results. Retain device
logs and manifest receipts in the qualification evidence. Each core original-fidelity or
data-loss failure blocks that supported release scope.

| Scenario | Procedure and expected result |
| --- | --- |
| Local Photos originals | Seed independently hashed JPEG, oriented Display P3 HEIF/JPEG, camera RAW from representative decoder families, Apple ProRAW DNG, and a very large RAW. Select each through native Photos picker with current encoding. Record candidate hash/types and resource hash/types separately, compare embedded original to independently hashed source, verify native decoder and orientation/metadata, reopen and export without changing embedded hash. |
| RAW+JPEG and adjusted assets | Import a real camera RAW+JPEG pair via Photos, compare resource inventory and selected hash to the camera RAW, then crop/filter both a standard asset and paired RAW in Photos. Compare picker candidate to the untouched original; only the camera RAW/original still may commit. Test missing RAW with available JPEG and unsupported RAW model: report original or decoder failure, support retry, no fallback receipt. |
| Private, limited, denied and revoked access | From clean app install select via picker without PhotoKit read grant, then explicitly request read access. Test full access, limited with accessible and excluded assets, expand limited selection, deny/restrict, change in Settings then retry. Confirm no read request on launch, no mutation of Photos, no failure misreported as import, other batch items and Files remain usable. Add-only export may be granted independently; denial keeps Files/export/share available. |
| iCloud Photos | Use Optimize Storage with verified cloud-only JPEG, RAW and edited/pair originals. Exercise Wi-Fi download, loss of connectivity mid-transfer, retry, cancellation and permission revocation. Observe progress, compare original hash to controlled source, confirm late callbacks cannot publish or leak. Test detach/background/lock and subsequent foreground retry. |
| Files local and folders | Select multiple still/RAW files, nested folder containing valid/invalid/duplicate content, same-basename RAW+JPEG, large files, paths with Unicode. Use On My iPhone/iPad and AirDrop/open-in. Confirm actual coordinated read, original hash, no symlink/outside-scope access, metadata preserved, and per-item errors and reselection on revoked scope. |
| Real external providers | Test iCloud Drive plus at least one commonly used third-party File Provider (record actual name/version). Select provider item, folder and offline placeholder; allow materialization, suspend, remove/rename, revoke access, go offline during read, retry after restoration. Verify balanced scope/coordination and no raw placeholder or duplicate publication. Repeat provider delivery of verified library transfer transport per P0-06; validate package identity, copy checksums and restore compatibility. |
| USB/card storage | On actual USB-C iPhone/iPad and representative powered/unpowered card reader/external drive, use Files to pick camera RAW and JPEG files and directories. Test detaching before and during copy, reconnection/reselection, read-only card and large multi-item import. Verify source volume was untouched and only successful files published; retry only missing items. |
| Space, cancellation and recovery | Low remaining local storage before copy, provider materialization while near capacity, scratch or package transaction writes failing (including ENOSPC), cancel during download/copy/hash and during package commit, kill app then reopen. Compare package manifest and original hashes, check duplicate decisions, no orphan membership or leaked scopes/scratch, retain recovery material until journal resolution. Test destination library switch during queued job. |
| Cross-device library transfer | Export verified Mac library including these originals and an edited/trash/snapshot asset; transfer through chosen transport via Files/AirDrop Mac → iPad → iPhone → Mac. Compare original hashes, logical IDs, edit revisions, membership, trash and snapshots. Verify distinct local instance IDs, no transient staging/locks in transfer, identical checkpoint recognition and divergence after independent edits. Force interrupted/insufficient-space restore and confirm existing instances and recovery copy remain safe, then retry. Qualify actual directory package or archive transport for each provider following P0-06. |

B5-04 should use the DispatchGraph human-blocker workflow when necessary hardware, account or
provider access is unavailable, splitting the qualification by unavailable dependency when
possible. None of those resources is required for this Phase 0 spike.
