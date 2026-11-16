# Retouch camera-scale evidence

> Dated evidence. The recipe and the synthetic shipping floors are in [Retouch](../product/retouch.md).

## Camera-scale diagnostics (KRMA-1061)

Measured 2026-10-19 with `swift test --no-parallel --filter RetouchCameraScaleDiagnosticsTests`
(serial lane; real Core Image and the production `RetouchRenderer`/`RetouchSourcePicker`). The suite
generates sixteen 1800 × 1200 crops (native pixel pitch, the size of a 1:1 region of a 24 MP frame):
sky, foliage, skin, and a soft-edged ridge, each with a 3 px hair, a long hair crossing about 73% of
the crop width, a 7 px soft dust disc, and a 5 px hard speck. Fixtures are generated from fixed
coordinates and seed 658, with a known clean reference, and graded with the same per-background limits
as the 96 × 72 corpus (`RetouchQualityMetrics`). The brush covers each defect with a 1.5 px margin.
Automatic sources are picked at declared proxy scales: 1.0 (native), 0.57 (the production 1024 px
proxy of this crop used as a whole frame), and 0.17 (this crop as a 1:1 region of a 6000 px frame).
Generated-fixture results only; camera-image acceptance is KRMA-1063.

### Reproduced counts (unchanged limits, seeds, classes)

Shipping gate on the 96 × 72 corpus, as before: dust/speck Heal 10/12, automatic Heal 11/12, Clone
10/12; hair/fibre Heal 2/6, automatic Heal 0/6, Clone 2/6. Stress report: Heal 22/36, automatic Heal
11/36, Clone 21/36.

Camera-scale crops (16 cases per row):

| Mode | Pass |
|---|---:|
| Manual Heal / Manual Clone (known clean source) | 13 / 14 |
| Auto, native proxy (1.0), coarse pick | 11 |
| Auto, proxy 0.57, shipped path (coarse + refine) | 10 |
| Auto, proxy 0.17, shipped path | 9 |
| Auto, proxy 0.57 / 0.17, coarse pick rounded to whole source pixels | 12 / 11 |

Per class, shipped path at 0.57 / 0.17: hair 2/4 and 3/4, soft dust 4/4 and 4/4, hard speck 4/4 and 2/4,
long hair 0/4 and 0/4. Manual Heal passes hair 4/4, long hair 4/4, soft dust 2/4, hard speck 3/4.

### First failed boundary

1. **Candidate generation: contamination avoidance (the 96 × 72 hair failure, and long hairs at camera
   scale).** `RetouchSourcePicker.valid` rejects any placement whose translated bounds overlap the
   *bounding box* of the whole stroke (`Shape.bounds`), so a hair that spans a large part of the frame
   leaves no placement. On every 96 × 72 hair row the picker returns **zero** candidates, the spot keeps no
   source, and the render is unchanged (luma shift −0.09 to −0.22 is the untouched hair). The same
   happens for the camera-scale long hair on all four backgrounds at every proxy scale. The sources exist:
   on the 96 × 72 rows the 6 px-grid oracle finds 44 defect-free, in-frame whole-pixel placements per
   background. On foliage and water (where manual Heal already passes), all 44 pass every limit. On
   the other four backgrounds not even a defect-free source passes, because the fixture brush has no
   margin over the hair; that is a fixture limit, not a picker one. Manual Heal and automatic Heal
   with a defect-free source repair the camera-scale long hair on all four backgrounds.
2. **Source ranking is not the limiting factor.** At camera scale the ranked list holds 24 defect-free
   sources for every case and the first passing rank is 0 on 10 of 12 cases (rank 1 on edge hair, rank 3 on
   skin hair); no case contaminates its own source.
3. **Offset quantization (variance failures).** The coarse pick is normalized by the *proxy* size, so at
   0.57 or 0.17 it is a fractional source-pixel offset (e.g. −45.6, 140.4). Core Image resamples the fill,
   which smooths the grain: skin and edge hair and sky speck fail the variance limit at 0.46–0.52. Rounding
   the same offset to whole source pixels passes them (hair 2/4 → 4/4 at 0.57, 3/4 → 4/4 at 0.17;
   hard speck 2/4 → 4/4 at 0.17). A residual failure remains for sky soft dust at 0.17 (variance 1.71).
4. **Refinement crop origin (`RenderEngine.pickRetouchSource` / `retouchAnalysisCrop`).** The crop is chosen
   in Core Image y-up coordinates and its `originY` is `crop.minY`, but `RetouchAnalysisRegion.lab`
   and `RetouchSourcePicker.Shape` use top-down rows (the bitmap's first row is the crop's *top*). With
   the top-down origin (`sourceHeight - crop.maxY`) the refined winner differs on 11 of the 24 non-long-hair
   rows (12 cases at scales 0.57 and 0.17), and on foliage dust/speck the shipped path returns the vertical mirror
   (e.g. (−10.5, 42.1) against (10.0, −43.0)). Both choices pass here, so this is an evidence-backed
   correctness defect rather than a measured quality failure.
5. **Blend, secondary.** Manual Heal on sky soft dust fails variance (1.83 against a 1.65 limit) and on
   foliage dust/speck fails luminance (+0.036/+0.038): a halo from the dust tail past the brush and a
   fixed-offset source on textured ground. Auto sources pass those rows, so this is not on the
   hair-repair path.

### Declared acceptance for KRMA-1062

For every one of the sixteen cases, automatic Heal with the corrected picker must pass all four limits at
both proxy scales (0.57 and 0.17) with a whole-pixel offset; the suite prints a `TARGET ... met/NOT met`
line per case and currently reports 23 of 32 met (all long-hair cases and sky soft dust at 0.17 are not).
The 96 × 72 automatic-Heal hair row must pass wherever manual Heal does (foliage and water). Do not lower
limits or drop rows. The suite asserts only no-regression floors (Manual Heal 13, Manual Clone 14, shipped
path 10 at 0.57 and 9 at 0.17); KRMA-1062 turns the targets into assertions.

### Bounded corrective approach (KRMA-1062 entry points)

- `RetouchSourcePicker.valid` (and `Shape.bounds`): test overlap against the stroke geometry (sample
  segments inflated by `radius + margin`) rather than one bounding box, for the destination and for other
  spots; score against a ring around the stroke instead of only the bounding-box centre in `score`.
- `RetouchSourcePicker.candidates` / `RenderEngine.pickRetouchSource`: return offsets rounded to whole
  full-resolution pixels (`round(dx × nativeWidth) / nativeWidth`).
- `RenderEngine.retouchAnalysisCrop`: pass the top-down origin (`sourceHeight - crop.maxY`) to
  `RetouchAnalysisRegion`.
- Keep the stress-only wires and 60 px removal out of scope.

## Automatic Heal hair repair correction (KRMA-1062)

Measured 2026-10-19 on the same generated fixtures, seeds, and unchanged limits as KRMA-1061
(`RetouchQualityEvaluationTests`, `RetouchCameraScaleDiagnosticsTests`; serial lane, real Core Image).
Generated-fixture results only; camera-image acceptance is KRMA-1063.

Changes, at the boundaries KRMA-1061 identified:

- `RetouchSourcePicker.valid` now tests the translated stroke *path* (resampled at half the brush radius,
  spatially hashed) against the destination stroke and every other visible spot, instead of the whole
  stroke bounding box. A single dab reproduces the previous box test; a long hair now keeps clean
  sources. `score` judges the match around anchors spread along a long stroke and ignores ring samples
  that lie on the stroke's own path. Selection stays deterministic for a persisted recipe.
- `RetouchSourcePicker.snapped` rounds the proxy pick to whole source pixels in
  `RenderEngine.pickRetouchSource`, so Core Image copies the fill without resampling grain.
- `RenderEngine.retouchAnalysisCrop` passes the top-down origin (`extent.maxY - crop.maxY`).

| Measure | Before | After |
|---|---:|---:|
| Shipping hair/fibre automatic Heal (96 × 72, 6 rows) | 0/6 | 3/6 (foliage, water, brick) |
| Shipping dust/speck Heal / auto Heal / Clone (of 12) | 10 / 11 / 10 | 10 / 11 / 10 |
| Shipping hair/fibre Heal / Clone (of 6) | 2 / 2 | 2 / 2 |
| Stress report Heal / auto Heal / Clone (of 36) | 22 / 11 / 21 | 22 / 14 / 21 |
| Camera-scale shipped auto path, proxy 0.57 (of 16) | 10 | 16 |
| Camera-scale shipped auto path, proxy 0.17 (of 16) | 9 | 16 |

The shipping automatic hair floor is now 3/6, and both camera-scale shipped-path rows are asserted at
16/16 with no source touching the defect.

Remaining limitations: sky, cloud, and skin 96 × 72 hair rows still fail for every source (the fixture
brush has no margin over the hair, a fixture limit, not a picker one). Manual Heal on sky soft dust and
on some foliage dust/speck still fails (blend, not on the automatic hair path). The coarse, unrefined
proxy pick at 0.17 still misses sky soft dust; the shipped path refines it. Real-camera sign-off is not
claimed until KRMA-1063 is recorded.

## Camera-scale acceptance run sheet (KRMA-1063)

Status: **Human review recorded: 23 Pass, 4 Fail; skin detail Not run.** The
[2026-10-20 execution record](../../.context/audits/2026-10-20-KRMA-1063-retouch-qualification.md) records the
supplied verdicts and notes, mechanical export/persistence checks, controlled-fixture limitations,
and the durable local archive at `artifacts/retouch-review-2026-10-20/Kromora Retouch Review.html`.
All nine auto-source Heal cases passed. KRMA-1077 tracks the failed foliage Manual Heal case;
the three Clone failures retain the reviewer's minor/close assessments. This is not blanket release
approval, and the missing skin row remains explicit. Private photographs stay out of Git and uploads.

Run header (fill at run time): candidate commit; signing type (ad hoc / Apple-signed); macOS version;
machine; reviewer; date; fixture identifiers with source pixel dimensions (resolve from `realworldtest/`
filenames, for example the two ARW files for 24 MP+ coverage and the DNG files for smaller sources).

| # | Background / defect | Heal (manual) | Heal (auto source) | Clone | Notes |
|---|---|---|---|---|---|
| 1 | Sky or cloud: soft dust | Pass | Pass | Pass | 01-sky-dust |
| 2 | Sky or cloud edge: hard speck | Pass 2/2 | Pass 2/2 | Pass 2/2 | 02-cloud-speck, 08-cloud-edge-speck |
| 3 | Sky or cloud edge: hair/fibre | Pass 2/2 | Pass 2/2 | 1 Pass, 1 Fail | 10 Clone Fail is minor per reviewer; 13 Clone Pass |
| 4 | Textured foliage: dust/speck and hair | 1 Pass, 1 Fail | Pass 2/2 | Pass 2/2 | 04 manual Heal: dark branch, KRMA-1077; 11 Pass |
| 5 | Water or brick: dust/speck and hair | Pass 2/2 | Pass 2/2 | Fail 2/2 | 06 and 12 Clone: minor/close per reviewer; water tested |
| 6 | Skin-like detail: dust/speck | Not run | Not run | Not run | No representative crop available |

Per cell, inspect at 100% and record: remaining defect, halo or seam, blur or texture loss, duplicated
structure, and source-patch contamination. Omit a row only with an explicit "no representative crop
available" note.

Persistence check (representative cases): export at full resolution and reopen the file; confirm repairs,
masks, and source offsets agree with the settled preview; quit and relaunch, then confirm the repairs
persist in the package. Record Pass/Fail/Not run each.

File a focused defect for each reproducible failure. Link the completed sheet from KRMA-1016.

### Export versus harness pixel comparison (KRMA-1076)

The archived signed app's full-size PNG export differs from the Debug qualification harness in 2,023
of 48,771,072 pixels, all inside the repair bounds, at most 2/255 per channel. `RetouchExportBoundaryTests`
compares streamed and in-memory paths within each build using a generated 1200 × 900 image and a newly
constructed document. It does not replay the persisted package or compare Debug pixels directly with
Release pixels. KRMA-1085 replayed the saved package asset (8064 × 6048, Heal document revision 1,
automatic source, PNG full size) in SwiftPM Debug and Release runs. The six replay variants per build
changed one variable at a time: cold versus warm renderer, source with and without portable identity,
in-memory `render` versus streamed `encode`, and with and without `assetID`. All twelve outputs decoded
to identical pixels in a common sRGB context (0 differing pixels), matching the archived harness export.
The SwiftPM Debug and Release builds and the tested cache, identity, and encoding variations did not
change the in-process KromoraKit outputs. This does not isolate or exclude effects specific to the
signed Xcode app target: the archived signed-app export was not rerun with those variations.

Comparing that archived signed-app PNG with each replay output still gives 2,023 differing pixels,
inclusive bounds x=4646–4707, y=756–815, maximum RGB channel delta 2/255. KRMA-1086 reproduced it
with a current signed Release app and an unsandboxed SwiftPM launcher on a disposable package: both
exports were identical to each other and to the archived signed-app PNG, so sandboxing, signing, the
Xcode build and run-to-run variation were ruled out. A temporary capture at the app's export call
showed the in-session document identical to the persisted revision 1. The remaining difference was the
source: the app's export builds its `ImageSource` with a zero `nativeExtent`, while the harness declared
8064 × 6048. With a zero extent the automatic Heal source analysis proxy was not downscaled and
offset snapping and refinement were skipped, so the picked source offset differed. Replaying with a zero
extent reproduced the app export exactly and with the declared extent reproduced the harness exactly.
The fix resolves the decoder's extent before that analysis, and `RetouchExportBoundaryTests` now pins
that export pixels and the automatic source do not depend on the declared extent. After the fix a
replay of the saved asset with and without the declared extent matches the archived harness export
(0 differing pixels); the signed app itself was not re-exported after the fix, and the archived
signed-app PNG predates it. Human visual approval is recorded separately and is not implied by this
comparison.

## Automatic Heal source cache (KRMA-1094)

`RenderEngine.resolvingAutomaticRetouchSources` caches the resolved set of automatic picks as one
unit (picks depend on the other spots), single-entry, in memory only. Key (`RetouchPickKey`): source
fingerprint, resolved native extent, picker algorithm version (`RetouchPickKey.algorithmVersion`;
bump it when `RetouchSourcePicker` scoring changes), and per spot id, mode, region, feather,
blocker participation (`!RetouchSpot.isIdentity`), and stored source. Nonzero opacity and seed do not
otherwise reach the picker. A zero-opacity spot is an identity and no longer blocks candidate
sources, so that state is part of the key. Any change to the set re-resolves the whole set; a
different source replaces the entry. Picks are not persisted into the edit revision.
