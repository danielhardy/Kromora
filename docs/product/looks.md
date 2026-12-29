# Looks and LUTs

> Current contract. Look format, render order, import, and derive.

This guide describes the current Look workflow and asset policy.

Kromora's Look workflow supports text-based 3D LUTs, derives Looks from a RAW/JPG pair, and ships
27 read-only starter Looks. The parser and renderer are implemented in `CubeLUT`, `LUTLibrary`,
and `RenderPipeline`; this document records the supported interchange contract.

## Render order

A Look is a distinct creative grade over the **corrected** photo (KRMA-1178). The order is the same
for RAW and standard images and for preview, comparison, histogram, Look-browser candidates,
thumbnails, Save as Look and export:

1. **Develop.** The source is developed and oriented. On a RAW, global white balance and Exposure are
   applied by the decoder here (see [Engineering guide](../architecture/engineering.md#raw-exposure-routing)),
   and are never applied a second time below. Retouch and geometry stay at their source stages.
2. **Core corrections.** Light (Exposure for a standard image, tone curve, curves, Whites, Blacks),
   then Color (vibrance, saturation, mixer, grading), then the ordered adjustment nodes (the
   standard-image white balance and any persisted exposure, highlight/shadow, colour-controls or
   vibrance nodes) in array order. RAW rendering excludes the post-render temperature/tint node
   because its white balance is handled in the decoder. The remaining nodes precede the Look, so
   Auto's standard-image white-balance node keeps its relative order.
3. **The Look**, in its declared authoring space. Intensity is the same crossfade as before, now
   between the corrected image and its graded result. An unresolved Look renders as no Look.
4. **Finishing.** Global Texture/Clarity/Dehaze, then remaining RGB Detail (supported global RAW
   Luminance NR was applied during develop), then ordered local mask layers. Local exposure and white
   balance are RGB operations on the Look's output. Crop, post-crop vignette and grain follow. For
   export, optional resizing and output sharpening precede output color conversion and encoding.

The order replaces KRMA-1032's Look-first order (which let sliders adjust the Look's output). Saved
documents still decode and nothing is discarded, but a document that combines a Look with non-neutral
sliders renders different pixels from earlier builds (`RenderPipeline.pixelEpoch` 41); there is no
legacy rendering path. A Look-only or slider-only document is unchanged. A LUT is never converted to
slider values.

This aligns where the Look sits across formats; it does not promise identical RAW and JPEG pixels or
identical numeric exposure response, since the decoder applies its own tone curve and highlight
shoulder to a RAW and a JPEG arrives already tone-mapped.

### Measured: LUT-domain clipping and slider response

A Look is a bounded `[0, 1]` table. Corrections now feed that table, so a strong push on a bright or
saturated scene can leave the domain before the Look sees it, and the table clamps. Measured by
`LookOrderMeasurementBenchmark` (optional lane; 2026-11-04, macOS 27.2, Apple Silicon, 1024 px
preview, a strongly non-linear 17³ S-curve/saturation-boost cube, Display P3). "Clipped" is the share
of pixels with any corrected channel above 1 or below 0 in P3 *before* the Look; "order Δ" is the
mean absolute 8-bit difference between the new `Look(corrections)` and the old `corrections(Look)`.

| Source | Corrections | Clipped >1 | Clipped <0 | Order Δ |
| --- | --- | ---: | ---: | ---: |
| RAW DSC00324 | +1 EV (decoder) | 0.00% | 0.00% | 0.00 |
| RAW DSC00324 | +60 saturation | 0.00% | 0.02% | 3.27 |
| RAW DSC00324 | +1 EV, +60 sat, +30 contrast | 0.03% | 0.05% | 4.47 |
| JPEG DSC00366 | +1 EV (RGB) | 0.03% | 0.00% | 12.33 |
| JPEG DSC00366 | +60 saturation | 0.00% | 3.78% | 2.72 |
| JPEG DSC00366 | +1 EV, +60 sat, +30 contrast | 0.01% | 10.57% | 7.42 |

Reading it: RAW exposure is unaffected by the move (it was already ahead of the Look), so only the
RGB controls change. On the saturated JPEG a strong saturation push leaves 4–11% of pixels out of
gamut before the Look; the cube clamps them, which is expected behaviour of a bounded table and not an
ordering defect. The extended values are not preserved through the LUT, and neither order is
universally better: the new order trades "sliders can retouch the Look's output" for "sliders stay
predictable regardless of the Look". The numbers are different scenes (the RAW is a bright scene, the
JPEG a darker one), so compare each source's order Δ against its own rows, not against each other.

## File support

`.cube` files and plain-text `.look` files use the same 3D cube grammar. Proprietary binary or XML
Adobe `.look` packages are rejected rather than guessed at. Kromora accepts 3D tables declared by
`LUT_3D_SIZE` with 2–65 samples per axis, common `TITLE`, `DOMAIN_MIN`, and `DOMAIN_MAX` metadata,
comments, UTF-8 BOMs, CRLF endings, trailing comments, and the common
`LUT_3D_INPUT_RANGE min max` spelling.

The parser rejects 1D or mixed tables, reversed domains, non-finite values, malformed or missing
rows, truncated files, and dimensions outside 2–65. LUT application uses Core Image's
GPU-backed `CIColorCubeWithColorSpace`.

## P3 authoring policy

[ADR-KRMA-1115](../../.dg/decisions/ADR-KRMA-1115-display-p3-export-look-and-saved-edit-policy.md)
was accepted on 2026-10-25 and activated by KRMA-1121: the canvas and every rendered delivery are
Display P3 (`WorkingSpace.current`), the bundled Looks are P3-authored, and new saved and derived
Looks are sampled and stamped P3.

Every parsed Look has an authoring space. Its table is interpolated in that space
(`CIColorCubeWithColorSpace.inputColorSpace`), independently of the canvas/export target, and the
space is part of the Look's content hash and of `LUTFilterCache` keys.

### Authoring-space header

A `.cube` file declares its authoring space with one comment line before the table:

```
# KROMORA_AUTHORING_SPACE: displayP3
```

- The key is exactly `KROMORA_AUTHORING_SPACE` (case-sensitive), followed by `:` and a value of
  `sRGB` or `displayP3` (case-sensitive). Surrounding whitespace is ignored.
- It is an ordinary `#` comment, so other tools ignore it. A comment that merely resembles it
  (different case or key) is just a comment.
- A file with no header is interpreted as **sRGB**. That is a documented import assumption, not
  knowledge of the author's intent.
- An unknown value, a missing value or colon, a key with a suffix (`KROMORA_AUTHORING_SPACE_X`), a
  duplicate declaration, or a declaration after table data fails parsing with an error.
- Kromora writes the header on every cube it saves (Save as Look/LUT and derived scratch/saved files).

Imported Looks are never rewritten or re-fit; embedded package copies keep their exact bytes and
header.

### Bounded gamut of sRGB Looks

An sRGB-authored cube has a bounded `[0, 1]` sRGB domain. Applied in a Display P3 editor it keeps
its sRGB meaning, but colors outside the sRGB gamut are clamped into that domain by the table, so an
sRGB Look is not a gamut-preserving P3 Look. Correct interpretation preserves the Look's intended
effect, not every wide-gamut input color.

### P3 starter assets

`Sources/KromoraKit/KromoraResources/StarterLooks` holds the active Display P3 set of the 10 resampled starter Looks plus the directly authored slide family
(stable ids, names and categories, all stamped `displayP3`). The sRGB originals, the defined source
parameters, are kept outside the bundle in `scripts/starter-looks-srgb`.

They are regenerated, not retagged, by `swift scripts/generate-p3-starter-looks.swift generate`
(run from the repository root; the output is deterministic): each Look's sRGB control lattice is
resampled onto a 17³ Display P3 lattice through an explicit sRGB↔P3 conversion (with bounded linear
extrapolation outside the sRGB domain) and stamped `displayP3`.
`swift scripts/generate-p3-starter-looks.swift review <out.png>` renders an A/B contact sheet
(neutral ramp, primaries/secondaries, skin, sky, foliage) of each sRGB source versus its P3
counterpart and prints the maximum 8-bit difference.

Visual review (2026-10-25, recorded in each manifest entry's `approval`, record
`KRMA-1121-P3-STARTER-2026-10-25`): neutrals agree within 4/255 for every Look (asserted by
`BundledP3LookTests` against the sRGB sources); in-gamut colors match closely, while fully
saturated primaries differ most (up to about 18/255, in Warm Slide, Evening Cinema and
Honey Negative; Muted Film was among them before it was retired) because the P3 lattice samples a nonlinear conversion. The slide-family generator below
emits and stamps the same authoring space.

### Slide family generator (KRMA-1103)

`Tests/KromoraKitTests/SlideLookGenerator.swift` is a test-target tool that turns a
`SlideLookParameters` value into a 33³ `.cube`, byte-for-byte reproducible (fixed `%.6f` formatting, no
timestamps). Parameters: `toneCurve` (toe, slope, shoulder; strictly monotonic and per channel, so
the neutral axis stays neutral and mid gray is unchanged), `globalSaturation`, 12 `hueSectors`
(saturation multiplier and hue shift in degrees, smoothly and periodically interpolated),
`chromeDepth` (luminance reduction proportional to saturation, warm and blue strengths),
`shadowTint` / `highlightTint` (luma-held split tone) and `skinGuard` (removes that fraction of the
hue, saturation and chrome change in the skin-hue range).

The generator takes the authoring space (`WorkingSpace`, Display P3 by default) and an encoding
(`sRGBTransfer`, the default, or `hlg` as the extended-range HDR option). It stamps
`KROMORA_AUTHORING_SPACE` and `KROMORA_ENCODING` into the cube header, so the family can be
regenerated for another space instead of redesigned. Cube inputs stay in 0...1; colors outside the
authoring gamut are not represented. Parameters are expressed directly in P3, not converted from
sRGB tables. Cube interpolation uses the stamped authoring space (checked against `CubeLUT` and
`RenderPipeline`: `WorkingSpace.current` is Display P3, and a cube is applied in its own stamp),
independent of the canvas/export target.

### Supported encodings

`KROMORA_ENCODING` declares the transfer function of the table. The renderer interprets every table
through the sRGB/Display P3 piecewise transfer function, so `sRGBTransfer` (or no header) is the only
supported encoding for authoring and rendering. The generator can still emit `hlg` cubes, but
`CubeLUT` rejects them with an "unsupported" error at parse time instead of rendering them with the
wrong transfer. Rendering HLG Looks needs the app-wide HDR/EDR decision in KRMA-1128.

Regenerate the bundled cube with
`KROMORA_WRITE_SLIDE_LOOKS=1 swift test --filter SlideLookGeneratorTests/testBundledCleanSlideMatchesTheGenerator`;
without the variable that test fails if the file is stale. The manifest entry is maintained by hand and
`scripts/generate-p3-starter-looks.swift generate` carries it forward. Parameter values are best-guess
approximations of public qualitative descriptions (`../research/film-simulation-looks.md`); there is no
reference to verify against, and tests check structure only (monotonic tone, neutrals, no clipping,
ordering), never a camera or tolerance.

Looks (category "Slide"): **Clean Slide** (gentle S-curve, slightly lifted reds, light chrome depth),
**Vivid Slide** (strong S-curve, saturation about 1.35 with extra in reds, greens and blues, blues toward
magenta, yellow toward orange, heavier chrome depth) and **Soft Slide** (softer S-curve, flattened
shoulder, firm shadows, saturation about 1.10 with extra in greens, skin slightly less saturated).
The generator soft-limits saturation boosts so the brightest channel of a saturated color never clips onto
a plateau. Regenerate each with `KROMORA_WRITE_SLIDE_LOOKS=1` and its `testBundled…MatchesTheGenerator` test.
Further best-guess Looks from the same generator: **Field Report** (category "Negative": firm shadows,
soft highlights, saturation about 0.78 with yellows and yellow-greens lowest, blues toward cyan, slight cool
shadow tint) and, also in "Negative", **Portrait Soft** (very low slope, saturation about 0.85, no hue shift,
skin protected) and **Portrait Crisp** (same hues, steeper slope, slightly richer darks).
More "Negative" Looks: **Street Negative** (very high contrast, uneven per-hue response with reds up and
yellows, greens, blues and purples suppressed, slight red lean, cool shadows and warm highlights),
**Amber Print** (soft slope, lifted toe, greens toward yellow, amber highlights over cool shadows) and
**True Color** (near-neutral; depth only from luminance shifts). Amber Print and True Color rest on the
thinnest public evidence and are especially rough guesses.
Cine Looks (category "Cine", KRMA-1107): **Cine Flat** (very low slope, lifted toe, soft shoulder, saturation about
0.65 with greens, purples and magentas lowest; a grading base that leaves middle gray untouched) and **Silver
Bypass** (steepest curve, crushed shadows, bright highlights, uniform saturation about 0.35, no hue shift).
Monochrome Looks (category "Monochrome", KRMA-1108) use a channel-mix luma (`SlideLookParameters.monochrome`,
weights sum to one) through a tone curve instead of the hue/saturation stage, so output is neutral R=G=B:
**Fine Mono** (Display P3 luma weights, hard from the lower mid-tones into the highlights, lifted toe) with
**Fine Mono Yellow** (blue sky darkens), **Fine Mono Red** (sky darkens more, red-bearing colors and sunlit
foliage lighten) and **Fine Mono Green** (green dominates, foliage tones compress together); **Plain Mono**
(same weights, flatter curve, rolled-off highlights); and **Warm Tone** (Plain Mono's curve with luma-held amber
shadows and cream highlights, the only non-neutral one). They differ from the older Monochrome starters:
Soft Mono is a flat, low-contrast conversion, and Blueprint Mono and Infrared Mono are stylized
treatments; none are channel-mix filter variants. No grain is baked in.
Bundle size impact: one 33³ text cube is about 970 KB (the 600 KB estimate was low), taking the starter
folder from about 1.7 MB to about 2.7 MB. Each further Look in the family adds roughly the same.

### Family structural tests (KRMA-1109)

`FilmLookStructureTests` (serial lane) covers every manifest entry whose source is `SlideLookGenerator`;
a new family Look must be added to its declarations table or the suite fails. It builds a synthetic
Display P3 chart in the test target (33-step gray ramp, a 12-hue sweep at three luminances, four
skin-hue patches, and saturated P3 primaries and secondaries beyond sRGB), renders it through each cube
in a P3 context to float output, and asserts structure only; no golden images, camera, or tolerance
against the research table. Asserted per Look:

- parses at 33³, is stamped `KROMORA_AUTHORING_SPACE: displayP3` exactly once, reports a `displayP3`
  authoring space, and records P3 authoring in its manifest notes (an unstamped or sRGB cube does not);
- the gray ramp is strictly monotonic;
- the neutral axis behaves as declared (`neutral`: R = G = B; `monochrome`: zero chroma on every patch;
  `toned`: ordered, tint allowed);
- no clipping: interior channels are not pinned to 0 or 1 (monochrome Looks are checked by luminance),
  and the gamut-edge patches stay distinct unless a monochrome Look intentionally maps them to gray;
- skin-hue patches stay within the declared chroma and hue-shift limit (the skinGuard limit);
- relative ordering between Looks (saturation and contrast) comes from one table in the test; rows
  are skipped until both Looks ship;
- no Fujifilm or film-stock trademark (word-boundary match) in any bundled Look name, manifest entry,
  bundled cube text, or the Look inspector and save-sheet source strings.

The suite shares one Display P3 `CIContext` across chart renders within each test, since context setup
is comparatively expensive and these structural checks run in the serial Core Image lane.

### Save as Look and Derive

Save as Look and Derive sample or fit in one explicit authoring space and stamp it:
`LookLUTConverter.convert(space:)`, `LookSaveCoordinator(authoringSpace:)`, and
`RecipeExtractor.Options.authoringSpace` / `DeriveCoordinator(authoringSpace:)`. The default is
`WorkingSpace.current`, which is Display P3; the neutral RAW baseline, JPG, edge mask and
measurement buffers of Derive are all color-matched into the chosen space, and the result is stamped
with it. Looks saved by a prerelease sRGB build keep their `sRGB` stamp (or none, which means sRGB)
and are still interpreted as sRGB Looks; they are not rewritten. Prerelease libraries and edits may
be reset instead of migrated (see the engineering guide); source originals and imported files are
not deleted by this policy.

**Order.** Save as Look evaluates the same graph the canvas renders, so the saved cube is
`Look(corrections(x))`: the support matrix lists Light, Color, ordered nodes and then the existing Look
as included stages, and the spatial finishing stages (Texture/Clarity/Dehaze, Detail, vignette, grain,
crop) and RAW develop as omitted. The cube is sampled on the [0, 1] lattice, so corrected values beyond
that domain clamp as they do on the canvas; very strong pushes therefore reproduce with the same
clipping shown above and can fail the verifier at 33³ (it retries at 65³, then reports an approximate
result for confirmation). `LookAfterCorrectionsEngineTests` pins that a saved cube applied alone
matches the canvas within 6/255 for moderate corrections and is not the old Look-first order.

**Derive baseline.** Derive fits a cube from a *neutral* RAW render to the camera JPG, so its baseline
is the Look's input when no corrections are applied. Under the corrected-input order that assumption
holds exactly when the document's core corrections are neutral; with corrections, the derived Look
grades the corrected photo like any other Look (which is the intended creative role). Derive itself
is unchanged: it never renders through the editor's Look/correction stages.

## Save and derive

Save as Look/LUT exports the supported global portion of the current value document as a 33³ cube
in the chosen authoring space (Display P3 by default). The confirmation sheet names omitted source-dependent or
spatial stages, including RAW develop, crop/rotation, masking, Texture, Clarity, Dehaze, vignette,
and grain; the output does not claim pixel-identical reproduction of those stages.

Derive Look from JPG renders the RAW through the editor's neutral RAW baseline, validates the pair,
aligns the images, removes edge samples, and writes a smoothed 33³ cube. The derived result is a
scratch Look until the user saves it.

### The JPG must be the same uncropped frame

Derive registers the JPG onto the RAW with an integer-pixel search of ±4 px over the center patch of
luma, scored by normalized cross-correlation (1.00 is identical). It refuses the pair when the best
shift scores below 0.60 (`RecipeExtractor.Options.minimumAlignmentCorrelation`), and the error names a
likely crop, scale, rotation or different frame. A JPG exported with a crop or straighten from the
editor therefore fails the gate instead of producing a plausible but wrong Look. The Derive report
shows the score as **Alignment**, and flags scores under 0.80.

Registering a cropped JPG by also searching scale and offset was considered and rejected. A crop usually
comes with a straighten, which an integer shift cannot undo. Even a correct registration would leave the
spatial stages of the edit (vignette, Clarity, Dehaze, Texture) outside a global cube, as the Save as
Look sheet already says.

The gate measures only the center patch, so a matched pair whose center is nearly flat (sky, wall) can
score low and be refused too. Measured on the sample pairs: the same-frame street pair (`DSC03293`)
scores 0.89, and the cropped pair (`DSC03161`, a 1.3× crop with a −0.63° straighten) scores 0.38.

### Behavior outside the sampled colors

A pair only measures the colors it contains, and a single scene usually covers 3–10% of the cube's
cells. `RecipeExtractor.buildCube` therefore fits the cube as a regularized offset from identity
rather than trusting each sampled cell. Each sampled cell contributes its offset weighted by its
sample count (capped at 128), the weighted offsets and weights are blurred with a 3D Gaussian
(σ = 1.5 cells), and the cube offset is their ratio with a small identity prior (0.4 samples) added
to the denominator. Where sampled colors are nearby the cube follows the measured grade; away from
them the offset fades continuously to zero, so unseen colors pass through unchanged instead of being
reinterpreted. A lone sample keeps under 5% of its offset, and isolated outlier cells are
suppressed. The cube stays continuous, so a smooth gradient stays smooth.

The prior is in units of blurred sample count because that is the scale evidence actually has: a
photograph populates a thin surface of the color cube, so a well-sampled color reads far below a
"fully trusted" 1. A prior scaled to 1 (0.1) shrank real offsets and doubled the round-trip error on
the street pair (6.6 → 13.4/255). The fade through a Gaussian tail is also as gentle as this kernel
allows: widening σ to 2 softens it further but raised that error to 9.8.

On the street pair (`DSC03293`) the derived cube measured p99 neighbor step 0.10 and maximum 0.19
(Euclidean, 0…1; 46 neighbor pairs above 0.15), against about 0.55, 0.77 and 8,900 before. Applied
to its own camera JPG's RAW the Look leaves 19% of the no-cube error (41.2 → 7.96 mean absolute
error in 0…255). The best any per-color cube can do on that pair is an unsmoothed per-cell mean, 7.33,
and the fit before this change read 6.64, so the remaining distance is sharpening and local tone
that a cube cannot express, not fit quality. A green foliage photo rendered through the Look stays
smooth, with no banding or hue flip.

The Derive sheet shows a note under 10% coverage saying the Look reflects only the colors in the
photo. A Look built from a varied scene (foliage, sky, skin, shadows) covers more and carries the
grade to more colors. On the street pair (200k samples, 2.9% coverage) the edge mask rejected 38% of draws, not
most of them, and 16 cells held half the accepted samples, so coverage tracks the photo's narrow color
range rather than a sampling fault. Sampling was left unchanged; a run with the mask disabled or with
more samples was attempted but did not complete, so it is unmeasured. Saved and imported Looks are
not rewritten.

## Starter library and storage

The bundled library contains 27 original procedural cubes in four categories, shown in this fixed
order: Slide, Negative, Cine, Monochrome (last). `LUTLibrary.starterCategoryOrder` defines it; a bundled
category outside the list sorts alphabetically between Cine and Monochrome. Imported and saved Looks
stay in the user-owned collection after the bundled ones.

The original 13 Looks (10 remain; see Retired Looks below) were moved by changing only their manifest `category`; ids, names and cube
bytes are unchanged. The 2026-10-26 decision was to rename, not keep the old categories: Warm
slide-inspired and High-contrast map to Slide, Film-inspired maps to Negative, Cinematic, Pastel,
and Faded map to Cine, and Monochrome remains Monochrome. The table below records each Look's new
category.

| Category | Look |
| --- | --- |
| Slide | Warm Slide, Hard Light, Clean Slide, Vivid Slide, Soft Slide |
| Negative | Honey Negative, Field Report, Portrait Soft, Portrait Crisp, Street Negative, Amber Print, True Color |
| Cine | Evening Cinema, Ember & Cyan, Pastel Wash, Bleached Daylight, Cine Flat, Silver Bypass |
| Monochrome | Soft Mono, Blueprint Mono, Infrared Mono, Fine Mono, Fine Mono Yellow, Fine Mono Red, Fine Mono Green, Plain Mono, Warm Tone |

Slide groups the original Warm Slide and Hard Light entries with the generated slide family;
Negative groups Honey Negative with the documentary, portrait, and other negative
Looks; Cine contains the original cinematic pair, Pastel Wash, Bleached Daylight, and the two new
Cine Looks; Monochrome retains its three remaining original entries and adds the filter and toned variants.
Pastel Wash and Bleached Daylight sit in Cine because they share Cine Flat's low-contrast,
low-saturation territory. The monochrome entries span neutral and toned conversions with different
luminance behavior.

Their machine-readable provenance, licensing, redistribution terms, and approval metadata live
beside the assets in the bundled manifest; the package and tests fail closed for missing or
malformed approved entries. Film and manufacturer references are descriptive inspiration only:
Kromora does not bundle official camera profiles or copied commercial emulation data. The
acknowledgement shown in the Look inspector is sourced from that manifest.

Bundled Looks are read-only and visually marked as Starter Looks. Imported and saved Looks remain
user-owned and use the visible default folder `~/Pictures/Kromora Looks` unless the user chooses
another destination. Embedded Look bytes in a package edit revision remain the durable render
dependency; the browser file is only a reusable user-facing copy.

The selected Look is persisted by stable `LUTID`. A missing file leaves the edit reference intact
and renders without the unresolved LUT until it can be resolved again.

### Reproducing a saved revision (KRMA-1156)

A `LUTID` names a file or starter Look, not its bytes, so a revision's `LUTID` alone cannot
reproduce its pixels after the file moves, is deleted, or is replaced in place. The revision's
content-addressed `PortablePackageLookReference` (`Looks/<sha256>.cube`) does. The rules:

- **Load.** `EditDocumentStore` reads the blob, parses it under the document's own `LUTID`, checks
  the parsed content hash against the stored hash, and publishes the result in `StoredLookRegistry`
  on every load, save, and revision selection (history restore included). The editor, thumbnails,
  preview admission, the idle warmer, and export resolve a photo's Look through
  `LookSelectionCoordinator.resolve(_:for:)`, which prefers that verified embedded Look over the
  browser. A package opened in a profile without the external Look folder therefore renders and
  exports the same pixels as the original session, for the current revision and restored snapshots.
- **Memory.** The editor, thumbnail, and export lookups keep at most 32 parsed embedded Looks
  resident. A photo whose Look was released reads it back from its verified package blob the next
  time it is shown, exported, or prefetched, so a large batch with many distinct Looks does not grow
  memory with the library. A reload is checked against the same stored hash, so it reproduces the
  saved Look exactly.
- **Save.** An ordinary save, snapshot, or edit of an unchanged Look carries the current revision's
  verified embedded reference forward, even when the external file is gone. Choosing a different
  Look embeds that Look's browser bytes.
- **Returning to an earlier Look.** Undo, redo, or anything else that puts a photo back on a Look it
  used before shows and saves the reference that photo last had for it, read from memory or from the
  edit history.
- **Paste.** A pasted Look is the source's exact bytes, even when the destination already names the
  same `LUTID` with different ones. If the source's blob cannot be loaded, the destination keeps the
  source's reference and renders without the Look; no other file under that ID stands in (KRMA-1476).
- **Same-path replacement and retired IDs.** A rescan that finds different bytes at the same path,
  or a starter ID later retired in favour of a successor, does not change a saved revision. Choosing
  the same Look again in the Look browser while its bytes differ from the revision's is the
  deliberate act that adopts them: it queues a new edit that embeds the new bytes. Retired-ID
  aliasing (above) applies only to revisions with no embedded reference, such as ones written before
  Looks were embedded.
- **Unresolvable Looks.** If the embedded blob is missing, corrupt, or unparsable, only a browser
  Look with exactly the stored content hash may stand in. No nearest or successor Look is
  substituted. The revision keeps its `LUTID` and reference, the inspector reports the Look as
  unavailable, the preview is ungraded, and a per-asset export of that photo fails visibly.
- **Virtual copies.** A copy has no revision of its own, so its first save pins the same embedded
  reference as the source's current revision. The copy reproduces that Look without the browser's
  file. An unavailable source Look stays unavailable in the copy; no other file stands in for it.
- **Not covered.** A session-only derived Look (`derived://`) has no bytes to embed until it is
  saved as a file.

### Retired Looks (KRMA-1131)

The film-look family made three starter Looks redundant. The decision (2026-10-26) followed an A/B
contact sheet (`FilmLookContactSheetTests`) of neutral RAW develops, viewed by a person:

| Retired | Replaced by | Why |
| --- | --- | --- |
| Muted Film (`kromora.starter.muted-film`) | Field Report (`kromora.starter.field-report`) | Nearly identical soft, slightly cool, muted look. |
| Paper Grain (`kromora.starter.paper-grain`) | Soft Mono (`kromora.starter.soft-mono`) | Near-identical to Soft Mono and flatter than Plain Mono. |
| Silver Noir (`kromora.starter.silver-noir`) | Fine Mono (`kromora.starter.fine-mono`) | Very close high-contrast mono; Fine Mono is marginally deeper. |

Kept despite the draft proposal: **Honey Negative** (strong yellow-green cast; Amber Print is subtle) and
**Soft Mono** (flatter than Plain Mono, a role Plain Mono does not cover). Pastel Wash, Bleached Daylight,
Warm Slide, Blueprint Mono, Infrared Mono, Hard Light, Evening Cinema and Ember & Cyan are unchanged.

Retired ids are aliased, not dropped. `BundledLookLibrary.retiredLookReplacements` maps each to its
replacement, and `first(matching:)` falls back to it when no Look has the exact id, so a current edit or
an undo-history revision that names a retired Look renders the replacement. The alias covers the
`kromora.starter.*` id and the older path form whose last two components are `StarterLooks/<stem>.cube`
(any bundle location); a similarly named file under another directory, such as a user's `Looks` folder,
is not aliased.
`BundledLookTests.testRetiredStarterLooksResolveToTheirReplacements` covers both forms.

Bundle size: the three 17³ cubes were about 133 KB each, so the bundle shrinks by about 400 KB.
