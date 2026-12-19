# Retouch recipes

> Current contract. Recipe, render order, and synthetic shipping floors.

Retouch is a current capability with a small-defect target, not a promise of generative
large-object removal. The measured limitations below are specific to their generated fixtures and methods.

Retouch values are part of `EditDocument` and are persisted with each photo. A spot stores its
Heal or Clone mode, one `RetouchRegion` of oriented-source normalized brush samples and pressure,
a normalized short-side radius, optional `RetouchSource` (manual or auto), feather, opacity,
visibility, and deterministic seed. These values participate in rendering hashes, undo, and
selective copy/paste under the Retouch category. V1 `shape`, spot `radius`, and `sourceOffset`
fields are not decoded or migrated.

The Retouch inspector offers Heal and Clone, selects Heal by default, and new spots also default to
Heal. Saved recipes that contain the retired `mode: "remove"` value decode as Heal and are encoded
as `mode: "heal"` on their next save. This is the compatibility migration for existing packages;
spot geometry, source offsets, visibility, opacity, and other recipe values are preserved.

Spots render against the developed, EXIF-oriented source before user rotation, straighten, flips,
perspective, crop, Light/Color, or local adjustments. This keeps a spot and its source relation
attached to the same source content as geometry changes. Preview and export share this stage.

Each spot's samples are rasterized as one feathered brush mask through `LocalMaskRenderer`; an
entire stroke produces one fill and one blend. The renderer crops the fill, mask, membrane, and
blend to the region bounds plus ring padding. Clone uses a direct translated source patch. Heal
builds a normalized-convolution pull/push field from destination-minus-fill values weighted only
outside the hole, then adds that field to the translated fill and composites with the feathered,
opacity-scaled mask. Pixels under the hole do not contribute to the replacement tone.

Heal and Clone spots without a source are resolved during rendering by `RetouchSourcePicker` over a
cached neutral-decode Lab proxy with a 1024 px maximum long edge. The picker searches deterministic
nearby spiral and coarse-frame positions, excludes the destination and other visible holes, ranks
ring colour/gradient and texture similarity with a distance cost, then requests a bounded neutral
full-resolution Lab crop and refines leading choices within ±2 pixels. Automatic rank is carried by
`RetouchSource.auto`; manually selected offsets remain authoritative. Analysis pixels and Core Image
values stay inside `RenderEngine`; only Lab value buffers enter the Sendable analysis code.

The Retouch inspector edits mode, size, feather, opacity, and visibility. Canvas strokes and pins
are available; source handles apply to Heal and Clone. Selecting, moving, choosing a source for, and
deleting a spot also work without the pointer, from the inspector: the Spot menu selects any spot by
name (a canvas click selects it too), the Move spot and Move source arrows nudge the destination or
its source by one step of 0.5% of the shorter side, Next Source cycles the automatic source
candidates, and Delete Spot removes the selected spot. A nudged manual source stays put while the
destination moves, as a drag does, and an automatic source is searched again. The canvas and the
inspector share one selection. Painting a new brush spot still requires the pointer; Detect Dust
suggestions can be accepted or dismissed from the inspector. `A` toggles the in-canvas Visualize Spots
mode; its threshold only changes the orange analysis overlay and is not saved to the edit recipe or
render. Detect Dust creates dashed, draggable suggestions. Clicking a pin accepts it; Accept All
creates ordinary Heal spots with stable IDs and deterministic seeds. Dismissal only removes
transient suggestions. Accepted spots use the normal source-space recipe, undo/history, and
renderer. The manual brush remains available for candidates the detector misses. Eye centers remain
recipe values; automatic face/pupil detection is not part of retouch.

Dust suggestions use a CPU difference-of-Gaussians response over the neutral, downsampled Lab
analysis proxy. A gradient/variance gate rejects many textured regions and strong edges. The initial
threshold is `0.025` on normalized Lab L response (adjustable from `0.005` to `0.12`). The focused
measurement is `swift test --filter RetouchDustDetectorTests`: at threshold `0.025`, the current
KRMA-658 subset (six backgrounds × 5 px soft dust and hard speck) reports candidate pixel precision
1.00 and fixture recall 0.083 (1 of 12 fixture cases contained a candidate inside the defect mask).
This is a conservative suggestion pass, not a dust guarantee: it produced no counted false-positive
pixels in this small subset, while missing most defects, especially in textured or edge-heavy scenes.
Candidates outside the measured mask are false positives by the pixel metric; fixture recall counts
a case as detected only when at least one candidate lands inside its defect mask. These numbers
describe generated fixtures at 96 × 72 px, not camera performance; inspect suggestions and use the
brush for missed or rejected spots.

Selective Retouch copy/paste preserves source-normalized region samples, spot size, visibility, mode,
and deterministic seed. It clears sampled source offsets so each destination resolves its own
Heal/Clone source against that frame's fingerprint. Batch paste reports how many photos received the
recipe; a target with no viable source remains unchanged under the existing render behavior.

## Retouch quality evaluation

Run `swift test --filter RetouchQualityEvaluationTests` for the deterministic ground-truth stress
report and supported-class shipping gate. It generates clean and damaged 96 × 72 pixel pairs
(192 × 144 for the 60 px dust case) in
`Tests/KromoraKitTests/Fixtures.swift` and prints rows for Heal, automatic Heal, Clone, and the
current Heal behavior. The corpus covers a smooth noisy sky, cloud boundary, foliage, water, brick
crossed by a wire, and skin-like texture; defects include soft dust with 5 px and 60 px diameters, a
hard speck, straight and sagging edge-crossing wires, and hair/fibre. Fixed seed 658 controls
synthetic grain and fixture coordinates. No photo assets are required.

The table reports error in the defect mask plus its 4 px boundary band:

- **ΔE2000** is mean CIEDE2000 colour difference from clean pixels.
- **Gradient** is mean absolute RGB-gradient mismatch in 8-bit channel levels across neighboring
  pixels in the measurement region.
- **Variance ratio** is output-to-clean 3 × 3 local luminance variance, averaged over the same
  region. Values near 1 retain local texture; values below the lower limit indicate smoothing.
- **Luma shift** is signed mean linearized luminance difference; the limit is absolute.

Initial limits are per background and intentionally conservative. A row passes only when it is
inside every listed limit.

| Background | ΔE2000 max | Gradient max | Variance ratio | Absolute luma shift max |
|---|---:|---:|---:|---:|
| Smooth sky | 3.0 | 28 | 0.55–1.65 | 0.025 |
| Cloud boundary | 3.5 | 32 | 0.50–1.75 | 0.030 |
| Foliage | 4.5 | 38 | 0.48–1.80 | 0.035 |
| Water | 3.5 | 30 | 0.50–1.70 | 0.030 |
| Brick/roof | 4.0 | 34 | 0.48–1.80 | 0.030 |
| Skin-like | 3.0 | 28 | 0.55–1.65 | 0.025 |

### Threshold achievability for wires, hair, dust, and speck

The focused `swift test --filter RetouchQualityEvaluationTests` run passes its three test methods.
The current renderer measures 4 passing wire/hair rows out of 72 mode/background/defect rows:
Heal, Clone, and the duplicate `Current` Heal row on foliage hair, plus Clone on brick straight
wire. The other 68 rows fail at least one limit. Those results describe current renderer behavior,
not the achievable quality ceiling.

A separate deterministic experiment now checks that ceiling with a hand-built repair for straight
wire on every background. For masked pixels, it takes an inverse-square weighted color estimate
from undamaged pixels 2–5 px away, then adds independent deterministic high-frequency grain with
the fixture's 0.055 amplitude and seed 9191. It reads no clean-reference pixels; the only known
inputs are the defect mask and the synthetic grain scale. This is a controlled interpolation and
texture-synthesis example, not evidence that the production renderer or a real photograph will
always admit this repair. It passes all four limits on all six backgrounds:

| Background | ΔE2000 | Gradient | Variance ratio | Luma shift |
|---|---:|---:|---:|---:|
| Smooth sky | 0.35 | 1.89 | 1.01 | -0.0006 |
| Cloud boundary | 0.75 | 3.06 | 0.85 | -0.0012 |
| Foliage | 1.42 | 4.29 | 0.73 | -0.0005 |
| Water | 0.71 | 2.66 | 0.77 | -0.0007 |
| Brick/roof | 2.39 | 5.26 | 0.91 | +0.0100 |
| Skin-like | 0.65 | 2.07 | 0.93 | +0.0034 |

The exact per-pixel grain realization is hidden inside the defect, but these limits tolerate a
statistically recreated texture when the surrounding color can be interpolated. No threshold or
fixture adjustment is indicated by this experiment; retain the fixed-seed stress corpus and its
no-photo-assets property. This experiment covers straight wire only. It does not establish
repairability for sagging wire, hair/fibre, or dust, and passing a synthetic case is not a claim
about camera-image performance.

The gap remains wider for dust and speck on three backgrounds. Sky, cloud, and skin currently pass
zero of their 24 rows each across every defect family, including soft dust and hard speck; foliage,
water, and brick each pass at least one dust or speck row. These current-renderer failures do not
show that a capable dust or speck repair cannot meet the limits. If a concrete repair later reveals
that high-frequency grain reconstruction dominates those cases, the separate profile described
below is a targeted way to isolate that effect.

The corpus still serves as a deterministic stress lane: its independent per-pixel hash grain
(amplitude 0.055) hides the exact high-frequency samples under a defect. The repairability
experiment shows that an independently synthesized texture can satisfy the existing limits for
straight wire without recovering those samples. The current renderer still passes zero of 24 rows
on sky, cloud, and skin across all defect families, including dust and hard speck, so those baseline
failures remain useful gap reports rather than proof that the limits are impossible. Keep the
current limits unless a concrete repair with visibly acceptable output fails them; if a future dust
or speck repair cannot separate texture-reconstruction error from a defect remnant, evaluate a
separate deterministic low-frequency-grain profile (for example, smooth noise sampled on an 8 px
lattice and interpolated between points) before changing thresholds.

### Stress report versus shipping gate

Two different numbers come from this suite; do not conflate them.

- **Stress report** (`testStressCorpusReportsCurrentHealAndCloneResults`): all 36 background/defect
  rows per mode, including wires and the 60 px broad-removal case that v1 does not support. It prints
  pass counts (currently Heal 22/36, automatic Heal 14/36, Clone 21/36) and asserts only that the corpus
  ran. It does not require any family to fail, so an improvement never breaks it.
- **Shipping gate** (`testShippingGateHoldsSupportedClassFloors`): only the supported small-defect
  classes. `dust/speck` is 5 px soft dust plus hard speck (12 rows per mode); `hair/fibre` is 6 rows
  per mode. Wires and 60 px dust are excluded. Each class and mode has a floor. KRMA-1003 initialised
  them at dust/speck Heal 5, automatic Heal 5, Clone 5 and hair/fibre Heal 1, automatic Heal 0,
  Clone 1; KRMA-1004 raised them to dust/speck Heal 10, automatic Heal 11, Clone 10 and hair/fibre
  Heal 2, automatic Heal 0, Clone 2. The test fails when a count drops below its floor. Raise a floor
  when a repair improves it; never lower one to turn the run green.

KRMA-1004 changed boundary handling, not thresholds. The blend mask used to feather inward from the
brush radius, so the rim of a defect the brush just covered was only partly replaced. The mask is now
opaque across the brush radius and feathers outward. The Heal pull/push correction now takes its
exterior weights from that same mask rather than a hard-edged hole, so a defect pixel at the brush
edge (a half-pixel placement error in the fixtures) can no longer be sampled as trusted ring and
drag the correction toward the dust. Still failing: cloud-boundary dust/speck for manual Heal and
Clone (the fixed manual offset lands on a cloud edge), and every automatic-Heal hair/fibre row.

KRMA-1077 fixed a dark blob in the camera-scale foliage dust Manual Heal case. The tone correction is
additive, so a manual source much brighter than the destination ring drove the source's own shadow
structure below black. The final correction step (`retouchApplyCorrection`) now lets a pixel lose at
most 65% of its value; ordinary corrections are unchanged (every existing floor holds). The cause was
the renderer's tone matching, not the source picker. `testHealFromBrighterSourceDoesNotClipShadowStructureToBlack`
covers it, and the historical human Fail for that case stands until a new visual verdict is recorded.

Both run on 96 × 72 px synthetic fixtures. Neither is a camera-scale sign-off; camera-scale
inspection is tracked in KRMA-1016.

The stress report measures Heal and Clone quality against the unchanged KRMA-658 limits. Before KRMA-1004, manual
fixture offsets passed 8/36 Heal rows and 7/36 Clone rows and the automatic picker 5/36 Heal rows
(2026-10-12); the current counts are in the stress-report bullet above. The shipping gate applies those limits only to the supported
classes and enforces the per-class floors above. These are generated-fixture results, not claims
about camera-image performance. The evaluation limits are a quality gate, not a timing benchmark. For
real-camera coverage, use local RAW fixtures in `realworldtest/` or another fixture directory with
`KROMORA_RAW_FIXTURE_DIR`; the normal quality suite does not use those images.

Camera-scale diagnostics and the KRMA-1063 acceptance run sheet are in
[Retouch camera-scale evidence](../research/retouch-camera-scale.md).
