# Live slider feedback — 18 December 2026

Reviewed at `c68c3a07` on macOS 26+ / Apple Silicon. This is a source review with historical measurements. No new timing run or product change. Paths below are relative to [KromoraKit](../../Sources/KromoraKit/).

**Fix cold semantic masks first. Then test skipping intermediate GPU writes for slider values that change every frame.** The first issue can make a local edit invisible throughout a drag. The second experiment applies to JPEG and RAW, including photos with masks. Zoomed RAW Exposure deserves a separate experiment because changing exposure can force development of many more pixels than are on screen.

## What the user should see

The first changed value should appear promptly, motion should continue while input outruns rendering, and the last value should settle accurately. For a masked control, count only frames showing the intended masked effect. A fast unmasked base can hide a stalled edit in the numbers.

Proposed warm targets for sustained input at or above display cadence, to validate on hardware:

| Metric | 60 Hz | 120 Hz |
| --- | ---: | ---: |
| One refresh interval, the ideal update cadence | 16.7 ms | 8.3 ms |
| p95 interval between distinct, correctly adjusted frames | ≤ 16.7 ms | ≤ 8.3 ms |
| p95 age of the displayed value from its input event | ≤ 33.3 ms | ≤ 16.7 ms |

Report first changed frame, first correct masked frame and release-to-final separately. Also report longest gap and gestures with zero useful frames. These are proposed goals, not measured capabilities. A missed refresh can dominate a millisecond saved in an individual filter.

## 1. A cold semantic mask can lose every interactive refinement

[PreviewCoordinator.swift](../../Sources/KromoraKit/ViewModels/PreviewCoordinator.swift#L407), lines 407–525. Trace a tracked drag with a new semantic recipe, for example a newly selected subject, before any resolved publication has warmed it.

1. `render` requests a base with `.deferSemantic`. A successful interactive `renderSingle` sets `lastPresentedInteractiveRevision` to revision R before calling the publication closure.
2. Back in `render`, the guard calls `canPublish` for R. The interactive test is strictly greater than R. It fails **before the resolved render starts**.
3. The recipe never becomes warm through this path. The next value repeats the base. A local Exposure change may appear to do nothing until release. A global edit may show a photo missing the existing local effect. Settled work uses a different guard. Already warm recipes skip the base. Ordinary gradients alone do not enter this branch.

This follows from control flow and needs a regression test in the running pipeline. Existing settled two-phase tests alone cannot catch it.

**Change to try.** Separate eligibility to continue work from ordering of publications. Order interactive results by (revision, base then resolved) within the same burst and generations. Permit exactly one same-revision upgrade. Never let an older refinement replace a newer visible value. Carry the phase through surface confirmation so a late base callback cannot confirm the resolved image. Keep first-visible and first-resolved timestamps distinct. Avoid a blanket change from `>` to `>=`.

**Keep input moving.** Simply restoring the await could hold the one interactive job through cold Vision work. If the trace shows that stall, share a bounded resolution task by compatible source, recipe, geometry and resolution. Keep global frames moving, apply the ready mask to the latest document, and fence completion on navigation, changed recipes and settle. For a local-only edit with no usable mask, retain the last correct frame and indicate pending resolution. Never apply the edit globally.

**Prove it.** Extend `PreviewCoordinatorTests` with `beginInteraction()`, a cold semantic layer with a visible adjustment and a gated resolver. With the pointer held still after one value, expect base then resolved before mouse-up, followed by resolved-only on the next value. Repeat with faster input, cancellation, navigation and release while gated. Assert no regression of visible revision, duplicate confirmation or stale warmth. Check inside/outside-mask pixels through the surface as well as request counts.

## 2. Spend GPU time on the changing part of the edit

[RenderEngine.swift](../../Sources/KromoraKit/Models/RenderEngine.swift#L1637) builds developed source → geometry/ROI → global corrections → Look → spatial effects and detail → ordered local layers → final composition. See [RenderPipeline.swift](../../Sources/KromoraKit/Models/RenderPipeline.swift#L269) for the order. A **prefix** is the result up to a particular stage, rendered into a reusable texture.

On a non-full request with global work, a new graded key normally causes a half-float texture write and an awaited GPU completion. A resolved semantic mask can add another after local adjustments. The final preview texture has its own completion. Each changed global key can therefore cause **three sequential completions** before presentation, excluding development. These are application boundaries, not a count of GPU kernels. A 1.5 MP RGBA16Float intermediate alone represents about 12 MB of pixels, 32 MB at 4 MP, before rereads or temporary storage.

| Drag | What is stable | First experiment |
| --- | --- | --- |
| JPEG/HEIC Exposure, or Color Mixer Hue on any source | Developed source at fixed scale. The global grade changes | On a changing global miss, pass the lazy graph to final rendering. Skip writing a one-use grade and, where present, one-use post-local result |
| Global Texture | Corrections and Look precede Texture | Compare the lazy path with one reusable checkpoint immediately before Texture for expensive Looks. Negative Texture uses a fixed-radius blur at fixed extent, so test reusing that blur. Positive sharpening strength varies and cannot use the same shortcut |
| Local Exposure or Texture on RAW or JPEG | Global grade, mask shape and layers before the edited layer | Keep global reuse. Skip changing post-local writes. For costly stacks, cache only the input to the active layer and recompute it and all later layers in order |
| Global RAW Exposure | Decoder session, geometry and compatible mask coverage. Developed pixels change | Measure decoder output and completed development separately, particularly at zoom. A plain exposure-only RAW may have no global prefix to skip |
| Grain or vignette alone | Grade and local work | Preserve existing reuse as a negative control |

**Start with the smallest A/B.** In `processingPrefix` and `postLocalProcessingPrefix` (RenderEngine lines 2450–2588), retain hits and shared flights. On interactive misses only, bypass materialization when the active control changes that key. Identify the changing stage from the gesture or consecutive routed identities. Keep stable intermediates available for local edits. Leave settled, canonical, thumbnail and export policies intact. Count submissions, completion waits, peak texture bytes and useful frames. Compare against the same requests with existing caching.

A lazy graph can repeat expensive upstream work where a layer branches into adjusted and original inputs. Removing half-float boundaries can also alter rounding. Reject regressions on deep stacks, compare interactive pixels at equal scale and precision, and require unchanged settled/export pixels. Add coverage beside the processing-prefix acceptance tests. Keep all new textures within existing budgets and invalidation rules.

### Masks beyond the cold case

`resolvedLocalMasks` (RenderEngine lines 2035–2167) reuses component payloads but still projects, crops, inverts and combines their images. The post-local cache includes both global and local adjustment hashes. Changing the amount invalidates the finished pixels even when coverage is identical. A payload hit alone says little about GPU mask cost.

If profiling shows repeat composition, cache a completed **single-channel layer alpha** for complex, stable masks. Start with one active layer. Key it by source and payload versions, ordered component operations and inversions, layer inversion, geometry, transform, extent/ROI, scale, quality and resolution state. Include any inputs used to derive coverage. Exclude independent adjustment strength. Never reuse deferred coverage as resolved. Skip this for cheap gradients unless measurements justify it. Test subtract/intersect, feathered edges, rotated crops and zoom seams. Only consider bounds-based processing later, with full spatial support and correct handling of inverted masks.

### Why zoomed RAW Exposure is different

[RAWExposureRouting.swift](../../Sources/KromoraKit/Models/RAWExposureRouting.swift#L82) folds global Exposure into decoder settings and clears RGB exposure. Local Exposure stays in RGB. The interactive RAW session reuses the filter, but its output key includes development and scale. Hue and Texture can reuse the developed image. A new global EV normally cannot.

[RenderScale.swift](../../Sources/KromoraKit/Models/RenderScale.swift#L49) budgets 1.5 MP at fit, 4 MP visible at zoom and up to 36 MP source-wide at 16.7 ms. A 10% ROI can request min(4 MP / 0.1, 36 MP) = 36 MP before native and target limits. Development is completed before the later viewport crop. Check actual dimensions. A single 36 MP half-float image holds roughly 288 MB of pixels.

First test a lower source-wide ceiling for decoder-changing gestures only, held stable through the drag. Compare fine detail and release jumps. If insufficient, prototype completing only the expanded ROI from decoder output and measure actual decoder work. Cropping the graph does not guarantee regional RAW decoding. Preserve orientation, geometry, spatial margins and mask alignment. Keep calibrated decoder Exposure throughout. An RGB proxy can change highlight recovery and Look response exactly where the photographer is judging exposure.

## 3. Measure both ends of the pipeline

- **Before admission.** The event called `pointerInput` starts at [PreviewCoordinator.admit](../../Sources/KromoraKit/ViewModels/PreviewCoordinator.swift#L213). It misses binding and main-actor work in `AppViewModel.swift:3510–3577`, including document comparison, undo, crop projection, Look status, persistence enqueue and thumbnail invalidation, plus viewport planning in `PreviewAdmissionCoordinator.swift:968–999`. Timestamp the original slider action and propagate a value ID. Trace first click-and-hold separately because the first value can precede tracking and its debounce is cancelled at interaction start. Test a single change followed by a stationary hold. If missed, submit that changed value once on tracking start. If pre-admission time is material, skip unchanged projection/status work and coalesce planning for pending values. Preserve undo, dirty state, flush and revision fences. Enqueueing a save is not evidence of synchronous disk I/O.
- **During rendering.** Keep zero initial delay, one interactive render in flight and one newest pending value. The November starvation finding is already addressed for ordinary tracked drags. Preserve the monotonic publication rule. Trace queue wait, development, grade, mask resolution/composition, final texture and publication individually. Check contention from histogram, overlays and Look candidates before moving more work between engines.
- **Before display.** [PreviewSurface.adoptCompletedFrameTexture](../../Sources/KromoraKit/Views/PreviewSurface.swift#L675) already adopts the engine texture. It queues mip generation and a histogram sample ahead of drawing. Test drawing first and sampling only the newest eligible frame at a bounded cadence, with immediate final refresh. Decouple successful adoption from sample allocation. Keep the live chart responsive and check other sample consumers. Skip mip generation only when sampling is demonstrably 1:1 or magnified, with a way to generate levels before later minification. Check zoom transitions for aliasing. Measure drawable presentation, not just command completion.
- **Adapt only with evidence.** The admission path uses the 16.7 ms default. `InteractiveBudgetAdapter` in `PresentationFrame.swift` is unwired and bottoms out at 1×, so wiring it in unchanged cannot lower today's base cost. If pixel work dominates, select a few stable tiers using prior warm timings by control, mask complexity, zoom and observed refresh interval. Allow below 1×, use hysteresis, and avoid changing scale every tick. A scale change invalidates useful caches. Protect Texture and sharpness fidelity at inspection zoom. Never reduce settled quality.

## Evidence and verification order

[November 5 measurements](../../docs/research/measurements.md#raw-highlight-control-interaction-latency-krma-1182) recorded warm RGB highlight-control p95 of 3.0–4.8 ms, decoder Exposure p95 of 4.6–6.9 ms and RGB first frames of 87–338 ms. These were debug, 1024 px box, eight RAW files, windowless `makeCGImage` calls. They do not establish current slider-to-screen latency, Hue or Texture cost, or masked performance. [Engine isolation notes](../../docs/research/measurements.md#engine-actor-contention-krma-1198) document work already moved off the visible actor. The [November audit](2026-11-12-rendering-audit.md) predates several fixes, including completed-texture adoption and GPU-backed RAW development.

1. **Deterministic first.** Add the cold-mask and single-action tests. Extend `LiveEditTelemetry` to connect action, admission, revision, phase, presentation and displayed value. Count coalesced inputs separately from stale results and frames never presented. Track value lag during a monotonic ramp and after a direction reversal.
2. **Windowless Release A/B.** Use the shipping `makeCIImage` path, warm-up then identical distinct value sequences, with cold and warm runs separate. Use generated JPEG, HEIC, high-resolution camera RAW and linear DNG. Cross fit and 100% zoom with Exposure, Mixer Hue and both signs of Texture. Compare no mask, gradient, warm/cold semantic and multi-layer mixed masks. Exercise both global changes over masks and local controls where supported. Include a costly Look and detail stack. Record effective pixels, cache hits, decoder outputs, prefix submissions, GPU time and peak memory. Change one variable at a time.
3. **Supervised release qualification.** Extend the real-window gesture path to start at the control. The direct Metal benchmark lacks a pointer stream and the concurrent-export benchmark submits requests downstream of the slider. Compare idle and concurrent export on baseline and faster Apple Silicon at 60/120 Hz where supported. Report p50/p95/p99 and worst gaps per case, including failed or empty gestures. Follow the repository's display-capture limits. Keep an optimization only if it improves visible cadence or latency without masking a quality, memory or settle regression.

**First implementation slice:** cold semantic regression test and phase ordering, action-to-drawable timing, then the changing-prefix A/B. Use those results to choose between mask reuse, RAW pixel budgeting and presentation work. No renderer rewrite is justified by the evidence today.
