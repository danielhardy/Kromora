# Mac redesign: implementation plan

Status: designed 2026-12-27. Work starts after the owner has reviewed the iPhone and iPad redesign
(KRMA-1472). The owner then reviews the finished Mac app once, at the last step.

Design: [images and sizes](mac-redesign/README.md). It follows the
[iPhone and iPad redesign](2026-12-27-iphone-ipad-redesign-plan.md), which builds the shared views first.

## What changes

The Mac app adopts the same design as iPad, at Mac density, using the same views. This is a layout change:
`EditDocument`, `RenderEngine` and the package format do not change.

- **Library**: a large preview beside the grid, or the full grid with filters.
- **Edit**: the photo, a 300 pt panel, and a labeled tool column in place of the icon tabs.
- **Import**: one window in place of separate card, folder and Photos reviews.

## Rules for every step

- Use the views in `Sources/KromoraKit/Views/Shared/`. Extend one with a value or a small option when the Mac
  needs more; do not copy it. A Mac-only version needs a reason in the handoff.
- Mac code owns the window, toolbar, menus, keyboard, hover, right-click, drag and drop, multiple selection and
  dust detection.
- Replace the old Mac view as each step lands. Add no switch, setting or fallback to the old one. Every step
  leaves the app usable, and everything reachable before it stays reachable.
- iPhone and iPad must look and behave the same after every step.
- Every shortcut in `docs/product/keyboard.md` keeps working, in the focus states listed there.
- Every action stays in the menu bar. Tooltips and VoiceOver labels move with their controls.
- One drag is one undo step. A control still held when the photo changes must not write to the next photo.
- `AppViewModel` is close to its line limit. New state goes in small `@MainActor @Observable` types.
- Dark, as today; Settings, About and the shortcuts window keep their standard Mac style.

## Features the images do not show

| Feature today | Place in the new design | Step |
|---|---|---|
| Develop (RAW) | Hidden, as it is today. Saved Develop settings keep rendering, copying and resetting as before | all |
| Side-by-side compare | The toolbar button and its layout stay as they are | 2 |
| Exact values | Click the number to type; double-click the name or slider to reset | 1 |
| White balance presets and eyedropper | First rows of Color, with the loupe on the photo | 1 |
| Sharpening, noise, vignette and grain details | Same disclosure rows inside Effects | 1 |
| Resizable inspector | Dropped. The panel is 300 pt; the sidebar button still hides it | 2 |
| Status bar: messages, progress, Cancel | Stays along the bottom of the window | 2 |
| Clipping alerts, Rejected badge, export complete, mask progress | Stay over the photo | 2 |
| Histogram modes, clipping percentages, Edited badge | All kept, restyled, at the top of the panel for every tool except Crop | 4 |
| Curve regions | The same Points / Regions button as iPad | 3 |
| Add Mask chooser | A popover from the + button, with all eleven kinds | 6 |
| Red eye | Third choice beside Heal and Clone, as on iPad | 7 |
| Focal length, aperture and capture date filters | In the filter sidebar below ISO, all as ranges with two handles | 8 |
| Exact star filter, sorting, show photo names | In the rating menu and the sort menu | 8 |
| Export and batch export | Today's sheets, unchanged | none |
| Quick tour and first-run welcome | Kept, restyled with the empty library | 10 |

## Build order

Strictly in order. Most steps change the same window and inspector files.

| Step | Ticket | What lands |
|---|---|---|
| 1 | KRMA-1478 | Compact Light, Color and Effects panels |
| 2 | KRMA-1479 | Edit window: toolbar, tool column and filmstrip |
| 3 | KRMA-1480 | Curve, Color Mixer and Color Grading |
| 4 | KRMA-1481 | Histogram and Info |
| 5 | KRMA-1482 | Looks and Crop |
| 6 | KRMA-1483 | Masks |
| 7 | KRMA-1484 | Retouch with dust detection |
| 8 | KRMA-1485 | Library: preview, grid, filters and selection |
| 9 | KRMA-1486 | One import window |
| 10 | KRMA-1487 | Empty library and first run |
| 11 | KRMA-1488 | Finish, clean up and owner review |

Parent: KRMA-1477. Step 1 waits for KRMA-1472. The tickets sit in the backlog until then.

## Settled by the owner

- One universal app: iPhone, iPad and Mac share as much interface code as possible.
- Mac panels are dense and quiet: today's small type, gray controls, copper only for changes and the main action.
- The Mac starts after iPad has proven the design.
- Develop is hidden on iPhone, iPad and Mac for now. Its code, saved settings and rendering stay.
