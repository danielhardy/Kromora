# First-run onboarding

> Current contract. First-run welcome, samples, and the tour.

Kromora's first-run welcome offers three package-backed starting points: import files, import
from Photos, or copy the bundled sample photos into the open library. The sample photographs
and their source record live in `Sources/KromoraKit/KromoraResources/SamplePhotos`.

Settings → Welcome → Reset First-Run Experience clears the persisted `hasSeenWelcome` flag so the
welcome appears the next time the main app opens. The reset touches only that flag: the library,
edit revisions, other Settings, and sample photos are unchanged. Choosing the quick tour imports
the sample photos when the open library is empty; otherwise it uses the existing library.
Dismissing the welcome sets the flag again.

On iPhone and iPad the welcome offers import from Photos, import from Files, the sample photos,
or an empty library; there is no tour. Dismissing the welcome by swiping starts with the library as
it is. A library with no photos repeats those choices on screen and adds a card or drive. Once
it has photos, a one-time tip says that holding a photo rates, picks or rejects it. Settings holds
Libraries and storage, Export library, Show photo names, the mask overlay, Draw with Apple Pencil
only, Show welcome again, Diagnostic report, and About. Settings and the welcome are centered sheets on iPad. The
library is stored only on that device, and moving it is an explicit export. If Photos access is
off after choosing photos, the app says so and offers Settings, a retry, and Files.

Diagnostic report shows the exact plain text before anything leaves the device. It lists the app
and OS versions, the device class, capability flags, failure codes with counts, and schema and
render-policy versions. It is built from that allow-list, so it has no photos, metadata, names,
paths, account identifiers or log text. Kromora sends nothing itself: Share report opens the system
share sheet, and Cancel leaves without sharing.

The short Library/Edit/Export tour and searchable shortcut reference are available from the
main-window toolbar. Guided Edit cards appear over the preview until dismissed. Each card applies
one `EditDocument` adjustment with `AppViewModel.updateDocument`, so the regular history,
persistence, and preview pipeline own the change and Undo reverses one card at a time.

Empty library and preview surfaces expose import actions, filtered Library results can clear their
filters, an unselected populated Library can open its first photo, and a completed export offers
Export another or return to Library. Light sliders show contextual help in place; other controls
continue to use their local labels, accessibility hints, and help text.
