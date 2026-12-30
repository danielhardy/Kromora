# iPhone and iPad redesign: implementation plan

Status: approved 2026-12-27, built in order through DispatchGraph. The owner reviews the finished result
once, at step 9; no earlier step waits for a person.

Design: [images and measurements](mobile-redesign/README.md). The owner's interactive canvas is private, so
nothing here depends on it. Roadmap this sits inside:
[v1.2 universal app plan](2026-12-17-ios-ipados-universal-app-plan.md). Where the two disagree about iPhone
or iPad layout, this plan wins.

## What changes

The app today is a grid that opens a separate Review screen, then an Edit screen with a seven-way tab
control over scrolling Mac-style panels. iPad adds a filmstrip and a docked inspector around the same
panels. The new flow is one design for both devices, with two places:

- **Library**: a large preview over the grid, with Edit one tap away. Review goes away.
- **Editor**: the photo, one value and one dial, with the tools along the bottom.

## Scope

In scope: iPhone and iPad, both orientations, resizable iPad windows, dark only. This is a layout
change. `EditDocument`, `RenderEngine`, the package format and the Mac app do not change.

Out of scope: the iPad keyboard, pointer and drag-and-drop work in KRMA-1359, and dust detection, which is
Mac only today and stays that way.

## Responsive up

Build one set of controls, sized for the phone, and rearrange them as the window grows. Decide from the
window's size, never from the device, so a narrow iPad window simply gets the phone layout.

| Window | Library | Editor |
|---|---|---|
| Stacked: taller than wide, under 600 pt | Preview over a 3-column grid | Photo, one dial, tools along the bottom |
| Stacked: taller than wide, 600 pt and up | Preview over a 5-column grid, stars and flags under the preview | Same stack; the dial and item row are wider |
| Side by side, short: wider than tall, under 600 pt high (iPhone on its side) | Preview beside the grid | Photo, one dial beside it, tools down the edge |
| Side by side: wider than tall, 600 pt high and up | Preview beside a 390 pt, 3-column grid; 7 columns when the grid is full | Photo with filmstrip, a 300 pt panel, tools down the edge |

What changes with room, and only this:

- The scrolling item row becomes a list showing every value. The selected row opens to show the dial.
- The curve moves off the photo into the panel, so its show / hide button is not needed.
- The histogram moves from the top bar to the top of the panel. Tapping it opens the same info.
- The panel is narrower than a phone, so mask buttons, mixer colors and the curve's In / Out wrap onto
  two rows, and the grading wheels shrink from 108 to 84 pt.
- The filmstrip appears under the photo. It replaces today's vertical one, which costs the photo 112 pt.
- Welcome, settings and other sheets keep their phone width and are centered.

The 600 pt numbers are starting points taken from `ReviewWorkspaceLayout`; tune them in step 2. Put the
choice in one small, testable layout value that replaces `ReviewWorkspaceLayout`. A 300 pt panel plus the
72 pt tool column needs about 900 pt of width to leave a good photo, so a side-by-side window narrower
than that uses the short form with a narrower panel.

The canvas view must keep its identity when a window rotates or resizes, and the selected tool, zoom and
any open mask must survive. The Library sidebar goes away: its collections move to the bottom filter and
its libraries to the title menu. That also removes the cause of KRMA-1451.

## Rules for every step

- Reuse the shared bindings (`lightBinding`, `colorBinding`, `mixerBinding`, `gradingWheelBinding`
  and so on). New code is layout and touch only, with no second edit model.
- Bracket every drag with `beginPreviewInteraction` / `endPreviewInteraction`, so one drag is one
  undo step. A drag the system cancels must restore the starting value.
- A control still held when the photo changes must not write to the next photo (KRMA-1418).
- `AppViewModel` is at 5,093 of its 5,120-line limit. New state goes in small `@MainActor @Observable` types.
- Build controls once, for the Mac too. They live in `Sources/KromoraKit/Views/Shared/`, compile for macOS
  and iOS, expose no UIKit or AppKit types, and take their size and density as values. Each ticket names
  what it shares.
- Only app shells, navigation, sheets, and touch and Pencil surfaces live in `Sources/KromoraKit/Platform/iOS/`.
- The Mac app does not adopt the shared views in these steps and must look the same throughout.
- One view serves every window size. Do not add an iPad copy of an iPhone view.
- Checks: `scripts/test-affected.sh --mobile` once per step, adding `--pad` for steps that change layout
  (2, 3, 5, 6 and 7), because rotation and resizing are now part of the feature. Add the UI smoke when a step changes
  navigation. No full lanes and no display-bound captures.

## Features the design has no place for yet

The app already does these things and the mockups do not show them. Without a decision they would
disappear. The middle column is what this plan assumes.

| Feature today | Proposed place | Step |
|---|---|---|
| Previous / Next photo | Swipe the photo at fit zoom, plus VoiceOver actions. When zoomed in, a drag still pans | 2 |
| Auto | First item in Light > Basic | 2 |
| Typing an exact value | Tap the number beside the control's name | 1 |
| White balance presets and eyedropper | First two items in Color > Basic. Keep the Cancel / Done bar | 2 |
| Develop (RAW) | Hidden for now on every device, RAW photos included, as the Mac already does. Saved Develop settings keep rendering, copying and resetting as before | 2 |
| Retouch | A tab holding today's panel until step 6d replaces it | 2 |
| Nudging a spot or its source, choosing a spot by name | A Nudge button in the selected spot's actions swaps the dial for arrows with a Spot / Source choice. Each pin is a VoiceOver element with move actions | 6d |
| Reset all Retouch, and when the circles show | A More menu at the end of the Heal / Clone / Red Eye row | 6d |
| Previous / next eye, eye center values | Tap an eye on the photo; drag to move it; VoiceOver move actions | 6d |
| Draw with Apple Pencil only | A switch in the brush part's options in 6c, moved to Settings in step 8. It covers masks and Retouch | 6c, 8 |
| Fit / Inspect buttons | Pinch, plus VoiceOver actions. Double-tap toggles full screen with the photo at fit (KRMA-1506); in Masks and Retouch it still fits or inspects | 2 |
| Sharpening, noise, vignette and grain details | Effects shows the main amounts; a More item opens today's rows | 2 |
| Curve region split values | Drag the split handles; tap a value to type it | 3 |
| Crop rotate, flip and perspective | Same dial, chosen from the item row | 6 |
| Look import, save and organize | A More button on the Looks strip opens today's browser | 6 |
| Star, camera, lens and date filters | A filter button inside search opens today's filters: a sheet on iPhone, a popover on iPad | 7 |
| Batch export, delete, copy and paste edits | Hold menu for one photo, bottom bar in Select mode for several | 7 |
| Side by side compare | iPad and wide windows only, from a menu on the compare button | 2 |
| Resizable iPad inspector | Dropped. The panel has one width | 2 |
| iPad filmstrip | Under the photo in the side-by-side layout | 2 |

## Build order

The editor comes first because the Library cannot drop the Review screen until compare and info have
somewhere else to live. Each step can land on its own and leaves the app usable. Sizes are relative.

### 0. Clear the ground (small)

- Move the export sheets out of `MobileReviewEditorView.swift` (1,458 lines) into their own file, with
  no behavior change.
- Give the UI tests shared helpers for "open this photo in the editor" and "choose this tool". Almost
  every test in `KromoraMobileLibraryWorkflowTests.swift` taps `Edit Photo` directly today, so steps 2
  and 7 would otherwise break them all one by one.

Done when: the UI smoke passes with no visible change.

### 1. The dial (medium)

- Build `AdjustmentDial`: a horizontal scale with a fixed value range, neutral mark, value-snapping at
  neutral with a haptic, double-tap to reset, and VoiceOver adjust actions.
- Build the readout row (name, value, reset) and the scrolling item row, where changed items are copper.
- Describe each control as a value (title, range, neutral, format, binding, reset), built from the
  existing `LightControl`, `ColorGlobalControl` and `EffectsControl` lists rather than a new list.
- Carry over the slider lessons: a tap writes nothing, and typed values are range-checked.

Done when: tests cover value mapping, neutral snap, reset, cancel, one undo step per drag, and a photo
switch during a drag.

### 2. Editor shell with Light, Color and Effects (large, two tickets)

**2a, stacked.** Used by every window size until 2b lands. Cut straight over: remove the old mobile
editor layout here, with no switch or setting to go back.

- Header: back, undo, redo, a space for the histogram, hold to compare, share.
- Bottom tabs: Light, Color, Effects, Looks, Masks, Crop, then Retouch.
  The row scrolls.
- Light, Color and Effects use the dial. The other tabs host today's panels unchanged for now.
- Photos in the Library open here through the existing Review screen until step 7.
- Move Auto, white balance sampling, previous / next and zoom to the places in the table above. Auto's
  progress, cancel and result messages must stay visible.

**2b, side by side.**

- Add the layout value and its size rules, with tests for iPhone, 11-inch and 13-inch iPad, both
  orientations, and narrow iPad windows.
- Add the side panel, the value list, the tool column and the filmstrip. Reuse `FilmstripView`.
- Replace the old iPad editor layout and remove `ReviewWorkspaceLayout`.

Done when: everything the current editor can do is still reachable, and undo, redo and photo switching
pass in UI tests.

### 3. Tone curve and regions (medium)

- Add the Basic / Curve row above the readout. The photo must not move when switching between them.
- Draw the curve full width over the lower part of the photo. Reuse the point add, move, delete and
  cancel rules from `ToneCurveEditor` by extracting them from the view, so the Mac and iPhone share them.
- Add the show / hide button and the single Regions button, with the dot when region edits are applied.
- In the side-by-side layout the same curve view sits in the panel instead.
- Curve touches must not pan or zoom the photo behind.

Done when: points, channels, region amounts, splits and resets each work with one undo step. This also
removes the scroll trap in KRMA-1445 on iPhone.

### 4. Color Mixer and Color Grading (medium)

- Add Mixer and Grading to the Color row.
- Mixer: eight color swatches, then Hue / Saturation / Luminance on the dial.
- Mixer: tap a color in the photo to select its swatch. This is new behavior, not just layout. It can
  reuse the white balance sampling path, and can ship separately if it proves awkward.
- Grading: three wheels, with Hue, Saturation, Blending and Balance on the dial. Reuse the wheel math
  and its cancel handling.

Done when: a wheel drag and a dial drag produce the same saved values as today's panel.

### 5. Histogram and info (medium)

- Put the small histogram in the header, or the larger one at the top of the panel. Tapping either opens
  the info: over the lower half when stacked, inside the panel when side by side.
- Reuse `ReviewInformationView` content: histogram, camera details, Edit History, Virtual Copies.
- **Main risk.** The histogram is only computed while `isInspectorPresented` is true, and that same flag
  also takes part in deciding whether masking is active. Add a separate "histogram is visible" signal;
  do not leave the inspector flag switched on.
- The histogram follows the settled preview, so it updates when a drag pauses or ends, not on every
  movement. Keep that behavior.
- Stop computing it in the Library, in crop, and in the background.

Done when: tests show it is computed only while visible, and that masking state does not change. Real
cost on a phone still needs checking in KRMA-1373.

### 6. Looks, Crop, Masks and Retouch (large, four tickets)

**6a, Looks and Crop.**

- Looks: a strip of previews and one intensity dial. The strip wraps into a grid in the panel.
- Crop: the straighten dial and ratio row, plus rotate, flip and perspective. Cancel and Done stay, and
  Done is still one undo step.

**6b, Masks: list, parts and settings.** Everything the Mac mask panel can do must be here; only the
layout is new. A photo can have several masks, and each mask is built from parts that add, subtract or
intersect.

- Stacked: a row of masks with a list button and Add Mask, then a row of the selected mask's parts with
  add and subtract buttons. The list button opens every mask and part in a sheet.
- Side by side: the full list sits at the top of the panel. Parts are indented under the selected mask;
  other masks say how many parts they have.
- Selecting a mask shows its adjustments under Light, Color, Effects and Amount: all 16 settings plus Amount,
  from the existing `LocalAdjustmentControl` list. Changed groups and values are copper.
- Selecting a part shows Add, Subtract or Intersect and that part's own controls. The first part has no
  such choice. The overlay keeps showing the whole mask; only "Show only this in the overlay" isolates.
- Masks and parts have the same options: name, on / off, invert, show only this in the overlay, move up,
  move down, reset, delete. Masks add duplicate. A brush part has no reset.

**6c, Masks: adding and part controls.**

- Add Mask, Add and Subtract open the same chooser with all eleven kinds, including Depth, which is dimmed
  with a reason when the photo has no depth data.
- Part controls: smart masks Soften Edges and Strength; brush Paint / Erase, Size, Feather, Flow, Density;
  linear and radial Angle, Feather, Strength and photo handles; luminance Shadows, Highlights and
  Smoothness over a histogram; color up to eight samples, Falloff and Refine; depth Near and Far.
- Color samples are picked by tapping the photo.
- Creating, cancel, not found, empty and failed-with-retry states all keep their messages.

**6d, Retouch.**

- Heal, Clone and Red Eye, then one dial: Size, Feather, Opacity, or Pupil Size, Darkening, Width, Height.
- Painting starts as soon as Retouch is open; the Brush / Done button goes away. Two fingers pan and zoom.
- A selected spot shows its source with a dashed ring, and Next Source, hide, Nudge and delete.

Done when: the existing mask, gradient, retouch, Look and crop UI tests pass in the new layout, and the
mask tickets account for every Mac mask function in their handoff.

### 7. Library (large, two tickets)

7a is the preview, grid and hold menu, and removes Review. 7b is the menus, filters, Select mode and empty
messages.

- Lay out the preview over the grid, or beside it in wide windows, with a button for the full grid.
- From 600 pt up, show stars, Pick and Reject under the preview, so culling needs no hold.
- `LibraryGridView` allows a 200 pt minimum cell, which gives one column on a phone, and reserves
  caption space under each photo. Make both settings of the grid; the Mac keeps its current values.
- Remove the `NavigationSplitView` sidebar and keep `LibraryShellState` as the source of the filter.
- Tap selects and updates the preview. Edit opens the editor. Today one tap opens Review.
- **Main risk.** Preview sharpness while tapping quickly. Show the thumbnail at once, then a bounded
  larger image that respects edits. Do not start a full editing session per tap. Try this first.
- Hold menu: it exists already, with rating and flag buried in submenus. Put stars, Pick, Reject, Info
  and Edit first and keep the other actions below. Check early whether a system menu can show a row of
  five stars; if not, use a Rating submenu rather than building a custom menu.
- Library title menu, import menu (Photos, Files, card or drive), Picks and Rejected with their own
  empty messages, and Select mode with a bottom action bar.
- Remove the Review screen on both devices. Previewing in the Library and comparing in the editor cover it.

Done when: import, rate, pick, filter, edit, return and relaunch pass in the UI smoke; scroll position
and selection survive returning from the editor; Mac grid tests pass unchanged.

### 8. First run and settings (medium)

- Welcome, empty library, first-photo tip, Settings, Libraries and storage, About.
- Use the existing `hasSeenWelcome` flag, `StarterSampleLibrary`, `KromoraSettings` and the logic in
  `LocalLibraryManagerView`. UI tests must start with the welcome already seen, except the one testing it.
- Move the Apple Pencil only switch into Settings, beside the mask overlay color and style.
- Covers the rest of KRMA-1365: denied Photos access, retry, space needed, and what deleting does.
- **Wording change from the mockup.** KRMA-1365 rules out backup claims, so "Export a backup copy"
  becomes "Export library", "Move or back up" becomes "Move this library", and the footnote says the
  library is stored only on this iPhone.

Done when: each start choice works from a fresh install, declining Photos access has a way forward, and
clearing the cache leaves photos and edits intact.

### 9. Finish (medium)

- VoiceOver order, larger text sizes, contrast and Reduce Motion across the new screens. Larger text was
  not designed; the item row and tabs scroll, and the dial keeps its size.
- Check iPad Split View and Stage Manager sizes, and rotation during a drag, a crop and a mask stroke.
- Remove the old mobile layout code, and update `docs/architecture/application.md`,
  `docs/product/onboarding.md` and the roadmap's Review row.
- Run the UI smoke once on iPhone and iPad.
- Hand to the owner for the one review of the whole redesign on a real iPhone and iPad: reach, dial feel,
  Pencil on masks, histogram cost, and preview speed with a large RAW library.

## The Mac, afterwards

The Mac app moves to the same design once iPad has proven it, in its own tickets:
see [the Mac plan](2026-12-27-mac-redesign-plan.md). It uses the shared views at compact density: 32 pt slider rows in place of the dial, inside the 300 pt panel.
Menus, keyboard shortcuts, hover, right-click, multiple selection, drag and drop, dust detection, Settings and
About stay Mac code.

## Working order

The steps run strictly in order: 0, 1, 2a, 2b, 3, 4, 5, 6a, 6b, 6c, 6d, 7a, 7b, 8, 9. Most of them change the same
editor files, so they do not run side by side. A step that meets a small design question picks the
closest match to the design images, notes the choice in its handoff, and carries on.

## Tickets

Parent: KRMA-1460. Each ticket waits for the one before it; the first waits for KRMA-1358.

| Step | Ticket | Also covers |
|---|---|---|
| 0 | KRMA-1461 |  |
| 1 | KRMA-1462 | KRMA-1418, 1420, 1429 |
| 2a | KRMA-1463 | KRMA-1428, 1430, 1433 |
| 2b | KRMA-1464 | KRMA-1419, 1451 |
| 3 | KRMA-1465 | KRMA-1445 |
| 4 | KRMA-1466 |  |
| 5 | KRMA-1467 | KRMA-1423 |
| 6a | KRMA-1468 | KRMA-1422, 1434 |
| 6b | KRMA-1469 |  |
| 6c | KRMA-1473 |  |
| 6d | KRMA-1474 |  |
| 7a | KRMA-1470 |  |
| 7b | KRMA-1471 | KRMA-1412 |
| 8 | KRMA-1365 | KRMA-1450 |
| 9 | KRMA-1472 | Owner review |

KRMA-1359 (iPad keyboard and pointer) waits for step 7b. KRMA-1367, 1369 and 1371 (regression, accessibility
and beta) wait for step 9. KRMA-1360 (batch export) waits for step 0, which moves the export sheets.

## Settled by the owner

- One universal app: iPhone, iPad and Mac share as much interface code as possible.
- The redesign starts now and replaces the old layout directly. The beta tickets come after it.
- The places in the features table stand unless the final review changes them.
- Develop is hidden on iPhone, iPad and Mac for now.
- iPad has no Library sidebar and no resizable inspector.
