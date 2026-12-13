# SectionsSetDuration — SpliceKit native plugin

Adds **Set Duration…** to the context menu of SpliceKit's *Sections* bar, so a
section length can be typed instead of dragging its edge.

- right-click a section ▸ **Set Duration…**
- the field accepts timeline timecode `HH:MM:SS:FF` (fps taken from the active
  sequence's `frameDuration`); plain seconds also work (`30`, `30.5`)
- the section's end becomes `start + duration`; the following sections are
  shifted so the bar stays contiguous
- the result is written to the sections file immediately
  (`<library>.fcpbundle/SpliceKit/<sequence-uid>.sections.json`)

## Build

```bash
clang -dynamiclib -fno-objc-arc \
      -isysroot "$(xcrun --show-sdk-path)" \
      -framework Foundation -framework AppKit -framework CoreMedia \
      -undefined dynamic_lookup \
      -o SectionsSetDuration.dylib SectionsSetDuration.m
codesign -f -s - SectionsSetDuration.dylib
```

## Install

Copy `plugin.json` and the built dylib into

```
~/Library/Containers/com.apple.FinalCutApp/Data/Library/Application Support/SpliceKit/plugins/com.pavel.sections-set-duration/
```

(`~/Library/Application Support/SpliceKit/plugins/` as seen from inside the FCP
sandbox) and restart FCP.

## Implementation notes

- swizzles `-[SpliceKitSectionsBarView menuForEvent:]`, inserting the item after
  *Rename Section…* whenever a section is under the cursor;
- adds `-sk_setDuration:` to `SpliceKitSectionsBarView` with `class_addMethod`;
- reads `clickedSection` / `sections` via KVC and calls the bar's own
  `rebuildLayers` / `saveSections` so behaviour matches a manual resize;
- all entry points are wrapped in `@try/@catch`.
