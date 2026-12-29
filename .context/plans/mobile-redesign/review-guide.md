# Mobile redesign: owner review guide

For the one review of the redesign (KRMA-1472), on a real iPhone and iPad.

## Run it

1. `open Kromora.xcodeproj`, choose the `KromoraMobile` scheme and your device.
2. Signing for a device comes from the optional local xcconfig in `Config/`.
3. For a simulator, any iPhone or iPad on iOS 26 or later works.

To see the first-run welcome again: Settings, then Show welcome again.

## What to try

| Area | Try | Judge |
|---|---|---|
| Reach | One-handed on the iPhone: tool strip, item row, dial, Edit, Select | Anything you stretch for |
| Dial | Exposure, Temperature, Straighten, mask amounts, brush size. Drag, double-tap, tap the number and type | Speed, precision, the snap and haptic at neutral |
| Library | Tap quickly through a large RAW library, rate and pick under the preview and from the hold menu | Preview speed and sharpness |
| Histogram | Edit with Info open and closed | Lag or heat while dragging |
| Masks | Every kind; brush and gradients with Apple Pencil, with and without "Draw with Apple Pencil only" | Stroke feel, palm rejection, handles |
| Retouch | Heal, Clone and Red Eye; Nudge | Note the Red Eye bug below |
| Crop | Straighten, perspective, ratios; rotate the device mid-crop | Handles at the screen edge |
| Windows | iPad: rotate, Split View at each width, Stage Manager. Rotate during a dial drag and a mask stroke | Nothing lost, no stuck drag |
| Accessibility | VoiceOver through Library and editor; larger text; Reduce Motion | Order and names |
| First run | Delete the app, then each welcome choice; decline Photos access | A way forward each time |

## Screenshots

The KRMA-1472 issue carries four sheets: iPhone portrait (stacked) and iPad landscape (side by side), each at
the default and largest text size. To make them again:

```
TEST_RUNNER_KROMORA_ACCESSIBILITY_AUDIT=1 scripts/ci-mobile.sh affected --pad --ui KromoraMobileAccessibilityAuditTests
```

## Known problems

- **Red Eye darkens the whole photo** (KRMA-1493). It predates the redesign and affects the Mac too.
- The finding-a-mask screen and the denied-Photos sheet have not been looked at on a simulator.
- At the largest text sizes a long curve-region name is cut off in the iPad panel, and Look names are cut
  off under their tiles.
- Not exercised by anything automated: VoiceOver by hand, Apple Pencil, Stage Manager, rotation in the
  middle of a gesture, haptics, performance with large RAW files.

## Differences from the design images

- Editor controls sit at the bottom of a fixed-height area, leaving more space under the photo than drawn.
- Stacked Mixer, Grading and Masks take more height than other tools where the window is short, so the
  photo is smaller there.
- Crop corner handles are round (shared with the Mac), not copper brackets; Crop also has rotate and
  flip buttons under the perspective chips.
- The curve Regions button uses a different symbol.
- Search is Kromora's own row at the top. Wide windows have a Sort button and no "All Photos" heading.
- On tall iPad windows Info is the system form sheet, not a lower-half panel.
- Effects ends its item row with More; Looks opens today's browser from More.
- The three labels named in the design notes use the no-backup-claim wording.

## Choices the tickets made where the design was silent

**Editor**
- While a value is typed, the stacked controls rise over the lower photo so the readout clears the
  keyboard; the dial and item row may stay under it.
- Editor text stops growing at the `.xxxLarge` size; sheets, Info, Settings and the Library follow every
  size. Without the cap the editor grows wider than an iPhone at the accessibility sizes (KRMA-1472).
- The editor opens on Light. Develop is hidden.
- The More sheets have their own Undo and Redo.
- The histogram follows the settled preview. It has no channel mode selector on mobile.

**Looks, Crop, Masks, Retouch**
- Saved starter Looks reloaded from embedded bytes take their library name on the dial.
- A mask tool that does not fit the selected part is disarmed.
- The mask part row scrolls but does not follow the selection.
- Mac pointer hover preview is not carried over (KRMA-1359).
- Retouch More holds circle visibility, Add Eye at Center, Apple Pencil only and Reset All Retouch.
  With Pencil only on, fingers pan and do not select.

**Library**
- Choosing the current star count again clears the rating. The star palette closes after a choice.
- A virtual copy from Select mode needs exactly one photo.

**First run**
- Denied Photos access keeps the selection and offers Settings, Try Again, From Files and Cancel.
- Swiping the welcome away starts empty.
