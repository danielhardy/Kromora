# Mac redesign: design reference

Images of the agreed Mac design, one per screen, all 1440 x 900 points at 1x. Build from these and from
[the plan](../2026-12-27-mac-redesign-plan.md). Where they disagree, the plan wins. Colors and accents are the
same as [the iPhone and iPad design](../mobile-redesign/README.md#look). The photos are the bundled samples and
test fixtures. Bracketed text such as `[CAMERA]` stands for real data.

| Image | Shows |
|---|---|
| `library` | Large preview beside a 5-column grid; stars, Pick, Reject, Info and Edit under the preview |
| `library-select` | Full grid, filter sidebar, several photos selected, the selection bar and the right-click menu |
| `import` | One import window for cards and drives, Photos, and files or folders |
| `empty` | Empty library with three ways to add photos, a drop area and the sample photos |
| `light` | Edit: Light sliders with the tone curve below |
| `color` | Edit: Color sliders, Color Mixer and Color Grading in one scrolling panel |
| `looks`, `looks-save` | Looks browser with intensity and search; the save sheet |
| `masks`, `masks-part`, `masks-options` | Mask list with settings; a brush part's controls; the options popover |
| `retouch` | Heal with a selected spot, nudge arrows and dust suggestions |
| `crop` | Crop panel with Reset, Cancel and Done |
| `info` | Info tool: photo details, edit history, virtual copies, color gamut |
| `histogram-modes` | The eight histogram modes: RGB, L, R, G, B, Waveform, Parade, Vector (300 x 162 each) |

## Sizes

- Panel 300 wide; tool column 56 wide at the right edge, a 16 icon over a 10 label, Info at the bottom.
- Panel type follows `InspectorStyle` in today's Mac app, and goes no larger: tool title 13 semibold; section
  titles, list rows and buttons 11; slider names 10; numbers 10 monospaced. Use text styles, not fixed sizes.
- Adjustment rows are 32 high: name and value on one line, a 2 pt track and a 10 pt handle below. Handles are
  light gray. Copper marks the changed part of a track, the current tool or item, and the main button only.
  Other selected choices are gray. A changed number is white; an unchanged one is gray.
- List rows and buttons are 24 to 26 high with 4 pt corners. No pill shapes inside the panel. Curve points 12,
  color swatches 16. Clickable areas stay at least 22 high even where the drawing is smaller.
- The histogram sits at the top of the panel, edge to edge, except in Crop, where it is hidden: a 26 title row
  with crushed-shadow and clipped-highlight percentages and the Edited / Original badge, a 110 plot with
  quarter lines, and a 22 row of eight modes. Curves are a thin line over a see-through fill. The vectorscope
  has a circle, a cross and hue letters.
- There is no dial on the Mac.
- Filter sidebar 232 wide. Import window 1040 x 680 with a 200 wide source list and six columns.
- Use the real window toolbar, menus, popovers, sheets and focus rings. The images only suggest them.
