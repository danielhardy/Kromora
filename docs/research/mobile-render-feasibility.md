# Mobile RAW, Metal, Vision and codec feasibility (P0-04, KRMA-1294)

## Decision and scope

Proceed with one shared render engine and native mobile presentation. P0-02 established SDK
compatibility; this spike establishes runtime feasibility for selected RAW decoders, representative
custom kernels, completed GPU textures, a UIKit-hosted Metal drawable and tagged ImageIO delivery.
Semantic segmentation remains a physical-device gate. Keep unsupported source/adjustment/encoder
capabilities explicit, preserve the source bytes and stored recipe, and reject results for stale
source, document or mask identities. Do not substitute an embedded JPEG or silently omit a semantic
mask in export.

Tested source revision `a218c3e8ed8330da49828c69d5dcac242664553a` with the isolated
[`Prototypes/MobileRender`](../../Prototypes/MobileRender) harness in this change. Host Apple M1 Pro,
macOS 27.2.1 (26B131), Xcode 27.2 (27B52), Swift 6.4.2, iPhoneOS, iPhoneSimulator and macOS 27.2 SDKs;
arm64 iPhone 17 Pro simulator running iOS 26.5 (23F77). All builds use Swift 6, warnings as errors,
and deployment floor 26.0. The simulator uses the host GPU and decoder implementation. The Mac
comparison is a control on this same machine, and the device binary is an unsigned link check.

The prototype compiles these **unmodified** production Swift files directly:

- `Models/RAWDevelopSettings.swift`: configure per-decoder RAW properties before requesting output;
  stored settings round-trip without capability-dependent deletion.
- `Models/RenderScale.swift`, `Models/WorkingSpace.swift`: preview scale cap, extended-linear Display
  P3 working gamut and tagged Display P3 output.
- `Models/CompletedFrameTexture.swift`: associate and recover the same completed GPU texture.
- `Models/ExportRasterizer.swift`: render task completion, 8/16-bit raster, error propagation.
- `Models/RenderEngine+RevisionLedger.swift`: render and mask revision/recipe fences. The harness
  supplies only the enclosing `RenderEngine` namespace and the rasterizer's `ImageError.exportFailed`
  case to isolate those files from the current Mac composition target.

All three actual Metal source files (`Resources/KromoraCIKernels.ci.metal`,
`Resources/PreviewSurface.metal`, `Resources/MaskDiscovery.metal`, under `Sources/KromoraKit`) are
compiled for iPhoneOS, iPhoneSimulator and macOS. Each destination links the probe executable.
`file` identifies arm64 Mach-O executables and Core Image/presentation MetalLibs. No compiler
warnings or errors on the final builds. The CI library executes `localAnalyticMask`,
`localInvertMask`, `effectsMidtoneMask`; the presentation library executes `preview_quad_vertex`
and `preview_quad_fragment`. Mask discovery and remaining CI kernel functions have compile coverage
here. This prototype has its own small orchestration graph (RAW source development → local/effect
blend → proportional crop → completed half-float preview texture / full-size raster). It explicitly
samples the shared shader and rasterizer entry points; the full `RenderPipeline`, RAW routing,
`ImageDecoder` orientation fallback, retouch, Looks, scheduler and editor composition remain the P1/P3
implementation. It uses full-size standard decode followed by scaling and synchronous serial
submissions, with in-memory ImageIO finalization. Its resource consumption is deliberately outside
any shipping budget claim.

## Reproduce

From the project root with Xcode 27+ installed. Use an isolated temporary output directory and a
fresh simulator, or a designated test simulator with no existing harness data. No signing, developer
account, real device or product target change is needed. The bundled fixture defaults are generated
chart and the checked-in AI portrait from `Tests/KromoraKitTests/Resources/PhotoIntelligence`
(provenance in its manifest); optional RAWs are supplied as arguments. Use locally approved fixtures
only. The three named RAWs below already have project research provenance in
[RAW pipeline inspection](raw-pipeline.md) and are licensed for local project use as described in
`realworldtest/README.md` (Photo by Daniel Hardy, CC BY 4.0; derivatives used for testing only).
No local photos or rendered images are checked in.

```sh
# Override this variable if the approved fixture directory is outside the worktree.
rawdir=${KROMORA_RAW_FIXTURE_DIR:-realworldtest}
out=$(mktemp -d)
Prototypes/MobileRender/build.sh "$out/build" \
  "$rawdir/DSC00324.ARW" "$rawdir/IMG_0206.DNG" "$rawdir/IMG_0695.DNG"
# Omit the three optional args for a self-contained generated/AI-still run.
"$out/build/mac/MobileRender" "$out/build/mac" "$out/mac-results"
# Ensure both runs use byte-for-byte the same generated, EXIF-6 P3 JPEG.
cp "$out/mac-results/chart.jpg" "$out/build/simulator/MobileRender.app/Fixtures/chart.jpg"
# Choose an available arm64 iOS 26+ simulator runtime/device type (list with simctl).
xcrun simctl list runtimes
xcrun simctl list devicetypes
sim=$(xcrun simctl create KromoraRenderProbe \
  com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro com.apple.CoreSimulator.SimRuntime.iOS-26-5)
xcrun simctl boot "$sim"
xcrun simctl bootstatus "$sim" -b
xcrun simctl install "$sim" "$out/build/simulator/MobileRender.app"
xcrun simctl launch "$sim" com.kromora.research.mobilerender
container=$(xcrun simctl get_app_container "$sim" com.kromora.research.mobilerender data)
# Wait for COMPLETE in report.txt or FAILED in failure.txt (bounded to 180 s).
for attempt in $(seq 1 180); do
  if test -f "$container/Documents/MobileRender/failure.txt" || \
    grep -q '^COMPLETE$' "$container/Documents/MobileRender/report.txt" 2>/dev/null; then break; fi
  sleep 1
done
cp -R "$container/Documents/MobileRender" "$out/sim-results"
cat "$out/mac-results/report.txt" "$out/sim-results/report.txt"
test ! -f "$out/sim-results/failure.txt" && grep -q '^COMPLETE$' "$out/sim-results/report.txt"
xcrun simctl io "$sim" screenshot "$out/screen.png"
xcrun --sdk macosx swift -swift-version 6 Prototypes/MobileRender/compare.swift \
  "$out/mac-results" "$out/sim-results"
xcrun simctl terminate "$sim" com.kromora.research.mobilerender
xcrun simctl shutdown "$sim"
xcrun simctl delete "$sim"  # only the newly created disposable probe simulator
```

The harness prints and writes per-stage outcomes (including input SHA-256, RAW capability flags,
preview and full output dimensions, reopened profile and bit depth, Vision result or error). `COMPLETE`
means the contract/alpha probes and required generated chart path finished. Inspect every individual
`INPUT FAILED`, `METAL GAP`, `CODEC GAP`, and `VISION ... GAP` entry and expected fixture name; missing
stages are evidence gaps, not a passing result. A failed core/chart check produces a failure marker
on iOS or a nonzero Mac process. Keep outputs in temporary storage and use a fresh app data container
each run; the results can contain derived local photos.

## Observed runtime results

See the text-only [Mac log](evidence/mobile-render-mac.txt),
[simulator log](evidence/mobile-render-simulator.txt), and
[comparison](evidence/mobile-render-comparison.txt) for the per-input values and exact errors.

| Input | Native sensor / stored dimensions | Preview after crop | Full-size JPEG after crop | Mac and simulator |
| --- | --- | --- | --- | --- |
| Generated P3 JPEG, EXIF 6 | 320×192 | 154×256 | 154×256 | Decode, custom masks/effects, GPU texture, shared quad, raster, codec passed |
| `DSC00324.ARW` Sony camera RAW | 6000×4000 | 410×274 | 4800×3200 | Same stages passed |
| `IMG_0206.DNG` iPhone 14 Pro ProRAW, EXIF 6 | 4032×3024 | 308×410 | 2420×3226 | Same stages passed |
| `IMG_0695.DNG` iPhone 17 Pro ProRAW, EXIF 6 | 4032×3024 | 308×410 | 2420×3226 | Same stages passed |
| AI backlit portrait JPEG | 1600×1066 | 410×274 | 1280×854 | Same stages passed |

The input hashes matched for every row. The ProRAW files have actual LinearRaw (TIFF photometric
interpretation 34892) three-channel 10-bit image IFDs, DNG versions 1.6 and 1.7 respectively;
ImageIO identified the ARW as `com.sony.arw-raw-image` and the DNGs as `com.adobe.raw-image`.
No RAW fell back to a standard still. All returned real `CIRAWFilter.outputImage` and a finite
raster in both environments. Decoder versions and as-shot white balance/tint matched by fixture.
Highlight recovery, sharpness, detail and both noise reduction support flags were true for all
three. Lens correction was supported on the ARW only; local tone map support was true on the two
ProRAWs only. The actual shared settings application used exposure +0.25 EV, 5500 K, sharpness 0.4,
luminance NR 0.2 and highlight recovery enabled. This tests the setters and capability reads;
individual response sweeps (including camera-specific default, false highlight toggle and noise
amount behavior) remain physical qualification.

- **Metal:** rendering to `.rgba16Float`, waiting for the submission, attaching the completed texture,
  wrapping with P3 color space, and executing the actual quad into a `.bgra8Unorm` target all passed.
  Each simulator input additionally completed a presentation command targeting a `CAMetalLayer`
  drawable sized to the view's aspect ratio (402×874 pixels in this probe). The final simulator screenshot was inspected for
  upright, aspect-preserving image placement. The Mac run exercised offscreen presentation and a
  byte readback. No timing, device scanout acknowledgment, or display-gamut accuracy claim follows.
- **Export:** full post-crop JPEGs reopened at expected sizes and 8 bits/component with Display P3
  tag on both. Chart JPEG, PNG and HEIC at 8 bits, PNG and TIFF at 16 bits, all reopened with P3
  and expected dimensions/precision. A separate 64×48 half-alpha fixture survived 8-bit PNG and
  16-bit TIFF encoding with alpha 128/255 at the sampled pixel and correct tag. This confirms codec
  availability under this simulator; larger HEIF encodes, sRGB alternative, full metadata policy,
  alpha edges across all sizes and hardware HEVC encoder limits remain open. The probe finalizes
  each image before atomically writing its output and treats finalize/reopen errors as gaps.
- **Vision:** on Mac, `VNGenerateForegroundInstanceMaskRequest` produced nonempty instances and a
  scaled mask on the ARW and AI portrait, and an empty result on chart and both DNGs. Person
  segmentation `.balanced` produced one-component 8-bit masks of 512×384 or 384×512. Simulator
  foreground inference failed for all five inputs with Vision Code 9, "Could not create inference
  context". Person segmentation failed first with VisionCore Code 1, "E5RT is not supported", then
  `nilError` on the remaining requests. The API compiles on both iOS targets. Empty and unavailable
  remain distinct outcomes. Mac success alone does not qualify semantic quality. The analytic mask
  graph ran independently and successfully on both platforms.
- **Deterministic contracts:** actual `RevisionLedger` rejected superseded render and mask recipe
  revisions. A fake semantic provider delivered new/stale/error/wrong-source completions in sequence;
  only the current selected-source/current-recipe result published. Existing `RAWDevelopSettings`
  round-tripped via JSON, retaining gated values; injected export error propagation (actual
  `ExportRenderError` type) and a corrupt `.dng` rejection both passed. A corrupt `CIRAWFilter`
  initializer can return an object, so the admission check must inspect actual source type and the
  output image, not the initializer alone. This is functional scheduling/identity/error coverage,
  with real concurrent scheduler cancellation/admission reserved for P3-02.

## Pixel comparison and limitations

`compare.swift` checks corresponding filenames, reports exact dimensions before comparison, prints
both profile names and decoded component depths, converts each decoded `CGImage` to a common P3
8-bit RGBA sampling raster (long edge ≤256 px) and reports mean absolute RGB code-value error,
p95, p99, max, count above 32/255 and maximum alpha difference. It also compares the offscreen quad
readback against the same-run preview PNG at matching extents. This tests texture-axis mapping,
color encoding and quantization independently of cross-OS decoder differences. It reports missing
files and geometry mismatches explicitly. No fixed shipping acceptance tolerance is inferred.

| Matched outputs | Mean RGB error (0–255) | p95 / p99 / max | Observed interpretation |
| --- | ---: | --- | --- |
| Sony ARW JPEG, full | 0.012 | 0 / 1 / 2 | Very close on this host |
| iPhone 14 Pro ProRAW JPEG, full | 0.001 | 0 / 0 / 1 | Very close |
| iPhone 17 Pro ProRAW JPEG, full | 0.001 | 0 / 0 / 1 | Very close |
| AI portrait JPEG, full | 0.290 | 1 / 2 / 3 | Small JPEG/processing differences |
| AI portrait preview PNG | 0.522 | 2 / 5 / 41 | Local outliers (10 of 131,328 RGB samples >32) |
| Chart decoded PNG before adjustments | 0.445 | 1 / 9 / 61 | Differences already present before custom kernels |
| Chart edited PNG, full | 0.840 | 1 / 27 / 93 | 972 of 118,272 RGB samples >32; review needed |
| Chart JPEG, full | 0.459 | 2 / 6 / 27 | Codec alters local differences |
| Chart HEIC, full | 0.427 | 2 / 5 / 25 | Same profile/extent, different lossy result |
| Half-alpha PNG/TIFF | 0.000 | 0 / 0 / 0 | Sampled alpha max difference 0 |

All compared dimensions, tags, component depths matched, as did alpha (maximum absolute delta 0).
In each same-platform CI preview versus quad comparison max RGB delta was **1 code value**, mean
≤0.055, no above-32 samples. The cross-platform chart outliers appear before the custom kernels and
are amplified after the graph/crop; a decoder/resampling difference at saturated JPEG edges is a
hypothesis requiring an identical lossless chart and per-stage full-size diff. The high local error
precludes claiming pixel-identical results despite small mean/p95. iOS 26.5 and macOS 27.2.1 also have
unequal OS versions. Compare real-device output on OS 26 and current OS, retain lossless reference
images, inspect localized difference heatmaps at full resolution and agree exception thresholds
for decoder and codec variations. The 8-bit comparison cannot qualify 16-bit fidelity or HDR values.

For full pipeline parity, use identical original content hash, render-relevant document identity,
working space, LUT bytes/authoring space, decoder and kernel versions, orientation/crop and mask
recipe. Render a lossless tagged full-resolution reference and a native-pixel preview independently;
compare like resolutions first, then downsample the full reference to the preview geometry using a
fixed filter, with explicit crop rounding and ROI mapping. Compare alpha separately, inspect
full-resolution boundary residuals, and compute linear-light error and perceptual color difference
(e.g. ΔE00 after controlled profile conversion). For JPEG/HEIF, compare decoded results to each
platform's uncompressed reference and cross-platform same-codec output; qualify acceptable loss
per quality/format. Never accept a geometry mismatch on the basis of a favorable averaged score.

## Prerequisites and recommendation for implementation

| Owner | Required work informed by this spike |
| --- | --- |
| P3-01 KRMA-1315, shared render capability/output contracts | Compile the full shared decoder/engine graph. Carry file-backed source identity and per-file capability flags including decoder version/highlight recovery and ProRAW local tone. Preserve stored unsupported RAW fields and issue typed failures for unsupported RAW, kernels, semantic masks and encoders. Keep shared SDR color conversion, crop/rotation and alpha/bit-depth contracts. Use lossless and boundary-sensitive color tests. |
| P1-11 KRMA-1308 / P3-03 KRMA-1318, native canvas | Build Metal libraries per target SDK and package them with the native app. Load the same CI and presentation shader functions; annotate completed texture and host layer with the chosen output space. Port actual viewport/backing-size and drawable lifecycle, premultiplied blending, ROI orientation, present acknowledgment and safe stale/wrong-source filtering. |
| P0-09 KRMA-1299 / P3-02 KRMA-1321, admission and budgets | Bound decode/cache/GPU/full-size exports on real memory tiers. Reuse revision ledger and exercise real cancellation and latest-wins admission, one snapshot export at a time with independent foreground priority. This serial synchronous spike provides no latency or memory threshold. |
| Semantic masks KRMA-1362 | Keep Vision requests capability-driven and provider errors distinct from a valid empty matte. Use fake provider identities and cancellation on simulator, retain durable recipe and source fingerprint, qualify actual mattes and provider quality/device behavior at B5-02. |
| B5-02 KRMA-1373 | Execute the physical procedure below. Gate truthful capability claims and background GPU enablement on recorded results. |

## B5-02 physical procedure (KRMA-1373)

1. Use the integrated native build from P3 (or sign/package the isolated device app solely for
   diagnostics). Record commit, build configuration, SDK, OS/build, actual model/SoC, RAM tier, free
   disk, battery/thermal state and display refresh. Minimum OS 26 and current OS; choose oldest/lowest
   memory supported iPhone, typical A-series iPhone, Pro/high-refresh iPhone, compact/entry non-M
   iPad, and M-series iPad Pro, plus an Apple Silicon Mac control. Test with device-owner-approved
   fixtures and a consistent workflow. Simulator results do not replace any row.
2. Use matching hashes and versioned edit snapshots for Bayer RAW (Sony, additional camera families
   supported by actual ImageIO/CIRAWFilter), these ProRAWs, 48 MP ProRAW and 45–60+ MP camera RAW,
   wide-gamut sRGB/P3 JPEG/HEIF, 16-bit TIFF/PNG, EXIF 1–8 incl. mirrored, semi-transparent and corrupt
   or unsupported originals. Include high contrast, color patch chart (lossless and JPEG), skin,
   low light and high-frequency detail. Record raw metadata/decoder versions, reported property gates,
   default WB, and test neutral plus exposure, highlights on/off, WB/tint, noise, detail and lens
   correction extremes on supported sources. Verify stored recipes remain byte-equivalent for a
   capability-gated field and reopen with that field active on a capable device.
3. Exercise normal rendering, crop/rotation/straightening, alpha, thumbnail, full fit/zoom ROI,
   preview/refinement, local analytic and semantic/brush/range masks, retouch, Look and combined
   edits. Read back textures and compare using the method above; record foreground/person/face
   segmentation version, mask dimensions, coverage, alignment and per-fixture quality (including
   valid empty, unsupported, cancellation, and stale results). Compare one provider's same-recipe
   matte with known ground truth/hand matte where available. Reject missing or wrong identity results;
   test document change, cross-asset switch and undo/redo mid-request.
4. Export full size and long edge, all advertised codec/bit depth/working-space combinations, with
   alpha preserve/opaque as supported. Verify exact dimensions, orientation baked once, profile,
   precision, alpha and metadata policy by reopening; compare lossless and lossy error separately.
   Exercise failed encoder, GPU command failure, unavailable RAW, insufficient disk, cancellation,
   queued export plus edits, and retry; original hash and saved edit revision remain intact and no
   partial successful file appears. Record per-source supported combinations and isolate failures.
5. On fresh and warm caches repeat at least 30 samples per representative workload; record p50/p95
   input-to-present, frame cadence, first uncached RAW and refinement times, export stage wall time,
   peak process footprint (Instruments Allocations/VM Tracker and Metal System Trace), GPU allocation,
   cache hit/eviction, cancellation latency, thermal state and energy. Stress long sessions, 48/60 MP
   sources, many local masks/retouches, memory pressure, and batch exports during interaction. Compare
   with the plan's warm fit ≤250 ms p95, interaction target 16.7 ms, cached final fit ≤500 ms p95;
   document separate uncached RAW baseline and derive conservative per-device limits with P0-09/P3-02.
   Repeat under thermal/battery/memory stress; avoid using sim timing as hardware estimates.
6. Lock, background, interrupt and foreground while exporting and while interactive work is in
   flight. With the foreground/resume path verify persisted edit/export checkpoint, cancellation and
   clean caches. Qualify background GPU explicitly on actual devices with supported task APIs and
   expiration/termination; leave it disabled until tested without GPU faults, memory or continuity
   regressions. Record whether foreground retry/resume is safe.
7. Save a table keyed by model/OS/fixture hash/recipe/format/quality with raw logs, comparison images,
   metrics and deviations. Review exact dimension/tag/alpha/identity invariants and adjudicate
   localized perceptual/decoder exceptions before establishing thresholds. Split capability and
   workload-budget failures into linked work as necessary; unqualified codecs/masks/RAWs receive
   explicit unsupported results. The B5 gate requires evidence on A-series and M-series devices.

This spike removes the SDK/runtime uncertainty for the exercised core stages on the selected
simulator. It leaves physical GPU/decoder availability, semantic inference, full graph parity and
resource/thermal/background qualification to the named owners.
