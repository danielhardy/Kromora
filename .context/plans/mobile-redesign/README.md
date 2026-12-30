# Mobile redesign: design reference

Images of the agreed iPhone and iPad design, one per screen. Build from these and from
[the plan](../2026-12-27-iphone-ipad-redesign-plan.md). Where they disagree, the plan wins.

Sizes are in points. `phone-*` images are 390 x 844, `tall-*` 834 x 1194, `wide-*` 1194 x 834 and
`phone-sideways-*` 844 x 390, all at 1x. The photos are the bundled samples and test fixtures.
Bracketed text such as `[CAMERA]` stands for real data.

## Look

| Use | Value |
|---|---|
| Background | `#141414`; behind the photo `#0C0C0C` to `#0E0E0E` |
| Panels, cards, chips | `#222222` to `#3A3A3A`; the selected chip or row is `#3A3A3A` or `#2A2A2A` |
| Accent fill, with `#141414` text on it | `#CE865C` |
| Accent text, changed values, selected tab | `#E0A27E` |
| Text | `#F2F2F2`; secondary `#B4B4B4` to `#C4C4C4` |
| Type | System font. Control name 17 semibold, value 22 semibold with tabular digits, chips 14, tab labels 12 |
| Touch targets | At least 44 x 44 |

Take existing equivalents from `KromoraTheme` first, and add a named theme value where none fits. Text needs
at least 4.5:1 contrast. Use system text styles so text can grow. Use SF Symbols for icons.

## The dial

A horizontal scale that turns like a wheel under a copper marker fixed at its midpoint. The ticks, the
neutral mark and any gradient strip move with the value, compressing and fading toward both edges. Ticks
fill the width at every value; those beyond the range are very faint, and a gradient strip ends where the
range ends. A drag may start anywhere and is relative: right raises the value, and travelling the scale's
width covers the full range. There is no momentum. A tap changes nothing. A dragging finger feels a light
click per tick (thinned when fast), a stronger one at neutral and the firmest at a range end; nothing else
clicks. It is 52 high; ticks are 1 wide, about 8 apart at the center. Above it, 44 high: name, value, and a reset button
at the right edge. Below it, 44 high: the scrolling item row. Changed items are copper, the selected one
sits in a pill. Color Mixer, Hue and similar controls draw a 5 pt gradient strip under the scale.

## Editor, stacked

`phone-light`, `phone-color`, `tall-light`

- Top bar: back, undo, redo, small histogram (128 x 34), hold to compare, share.
- Photo, fitted, 436 high on the phone. Its size must not change between tools that share a layout.
- Text tabs with a copper underline: Light has Basic and Curve; Color has Basic, Mixer and Grading.
- Readout, dial, item row, then the tools along the bottom: icon over label, scrolling if needed.
- On tall iPad windows the controls are centered, 700 wide.

## Editor, side by side

`wide-light`, `wide-color`, `phone-sideways-light`

- Photo area on the left with the top bar above it and a 96 high filmstrip below (64 pt thumbnails, the
  current one ringed in copper). The histogram is not in this top bar.
- Panel, 300 wide: histogram (268 x 84), text tabs, then the controls. The item row becomes a list of 48 pt
  rows showing name and value. The selected row opens into a card holding the dial and reset.
- Tools in a 72 wide column at the right edge.
- iPhone on its side: no filmstrip, small histogram in the top bar, the phone's single dial and item row, a
  68 wide tool column.

## Tools

| Tool | Images | Behavior |
|---|---|---|
| Curve | `phone-curve`, `wide-curve` | Stacked: full width over the lower 250 pt of the photo on a 58% dark scrim, with an eye button to hide it. Side by side: in the panel, no eye button. Point stepper, In, Out and delete above the dial; the dial edits In or Out. Channels: Master, Red, Green, Blue |
| Curve regions | `phone-curve-regions` | One icon button at the right of the tabs switches between points and regions. Filled copper means regions are showing; a dot means region edits are applied while points are showing. Regions: Shadows, Darks, Lights, Highlights, with draggable split handles |
| Mixer | `phone-mixer`, `wide-mixer` | Eight swatches with their values, then Hue, Saturation, Luminance. Two rows of four in the panel. Tapping a color in the photo selects its swatch |
| Grading | `phone-grading`, `wide-grading` | Three wheels, 108 wide stacked and 84 in the panel. Dial for Hue, Saturation, Blending, Balance |
| Looks | `phone-looks`, `wide-looks` | One intensity dial and 72 x 64 thumbnails: a strip stacked, a three-column grid in the panel. Original is first |
| Masks | `phone-masks`, `phone-masks-effects`, `phone-masks-list`, `wide-masks` | See Masks below |
| Mask parts | `phone-masks-brush`, `phone-masks-range`, `wide-masks-part` | See Masks below |
| Mask options | `phone-masks-options`, `wide-masks-options` | Name, On, Invert, Show only this in the overlay, Move Up, Move Down, Duplicate, Reset, Delete. Parts use the same screen with Add / Subtract / Intersect and no Duplicate |
| Add Mask | `phone-masks-add`, `phone-masks-finding`, `wide-masks-add` | Find in the photo, Draw, Select by. Titled Add to or Subtract from when making a part |
| Retouch | `phone-retouch`, `phone-retouch-spot`, `phone-retouch-eyes`, `wide-retouch` | See Retouch below |
| Crop | `phone-crop`, `wide-crop` | Cancel, Reset, Done; no tools or filmstrip while open. Straighten dial and ratio chips |
| Info | `phone-info` | Opened by tapping the histogram. Large histogram, camera details, Edit History, Virtual Copies. Slides over the lower half stacked, and inside the panel side by side |

## Masks

- Stacked, top to bottom: overlay button on the photo area, mask row (50 high), part row (50), groups or part
  tools (48), then the usual readout, dial and item row. The photo does not move between them.
- The selected mask is filled copper. When one of its parts is selected, the mask keeps a copper outline and
  the part is filled. Tapping the selected mask or part again opens its options.
- In lists, a mask row is 44 high: icon, name, on / off eye, More. Parts are indented 24 and lead with a
  plus, minus or intersect mark; the first part has none. Add and Subtract sit under the selected mask.
- Not drawn: Depth (use the range layout with Near and Far), part options, empty and retry states, renaming.

## Retouch

- Stacked: actions for the selected spot or eye float over the bottom of the photo. Side by side: they are a row
  of buttons under the values, below a "Spot 1 of 2" title with Done.
- With nothing selected, a one-line hint takes their place: "Paint over a spot to remove it" or "Tap an eye to fix it".
- White circles are fixes, copper is the selected one, the dashed circle is its source.
- Not drawn: Nudge arrows and the More menu.

## Library

`phone-library`, `phone-library-full-grid`, `tall-library`, `wide-library`

- Preview, name row (info, full grid, Edit), then an edge-to-edge grid with 2 pt gaps. Three columns on the
  phone, five in tall iPad windows. In wide windows the preview is beside a 390 wide, three-column grid.
- The full grid has seven columns in wide windows and five in tall ones.
- Cells show stars and a pick or reject mark on the photo. No caption under the photo by default.
- From 600 wide, the name row also has five stars, Pick and Reject.
- Floating bar: All, Picks, Rejected, and Select.
- Tap selects. Hold opens `phone-library-hold-menu`: stars, Pick, Reject, Info, Edit, then the other actions.
- The title opens `phone-library-menu`: libraries, Manage Libraries, Sort by, Settings. Plus offers
  From Photos, From Files or a Folder, From a Card or Drive.
- Picks empty: "No picks yet" / "Hold a photo and tap Pick to keep it here." Rejected empty: "Nothing
  rejected" / "Hold a photo and tap Reject to set it aside." Both offer Show All Photos.

## First run and settings

`phone-welcome`, `phone-empty`, `phone-first-photos`, `phone-settings`, `phone-libraries`. On iPad these are
centered sheets at phone width; the empty library fills the window.

Three labels in the images are out of date because the app makes no backup claims: "Export a backup copy"
is "Export library", "Move or back up" is "Move this library", and the footnote is "Your library is stored
only on this iPhone." (or iPad).
