# Browser Icon Color (SpliceKit plugin)

Right-click a clip in the Final Cut Pro Browser **list view** → **Icon Color** → pick a color, or **Default** to clear.

- Only the clip-type icon (`cell.imageView` in the `displayName` column) is tinted. The clip name text and the row background are untouched.
- The fixed palette is the plugin's swatch list: Red, Orange, Yellow, Green, Teal, Blue, Purple, Pink, Gray (plus Default).
- The color is stored **per clip** by a stable id derived from the underlying model object's UUID (`identifier`, plus the node's range suffix when present) in `colors.json` inside this plugin folder. It survives FCP restarts and browser reloads. (`dataIdentifier` is not used: its middle UUID is ephemeral and changes on every launch.)
- Multi-selection: select several rows (Cmd/Shift-click), right-click one of the selected rows and pick a color — it applies to all selected rows; the checkmark shows the common color (or Default if they differ).
- Template icons use native `contentTintColor`; raster icons get a tinted copy while keeping the original for reset/reuse.
- Hook points (all guarded, `@try/@catch`, checked by class name):
  - post-swizzle `-[FFOrganizerFilmListViewController outlineView:viewForTableColumn:item:]` (only `displayName` column, after the original returns the cell);
  - `menuForEvent:` on `FFOrganizerFilmListOutlineView`, its cell/text-field classes, `NSTableRowView` and `NSImageView`, adding a submenu only when the view is inside the browser list outline; the clicked row is resolved via `rowForView:`/`clickedRow` (not raw event coordinates).
  - a 1 s main-thread refresh timer applies stored colors to visible rows restored before the hook (launch/restore, browser reload).
- Debug RPC (registered while the plugin is loaded):
  - `browsericon.dump` — outlines, rows, `dataIdentifier`/identity, icon state and applied colors;
  - `browsericon.refresh` — re-apply colors to visible rows;
  - `browsericon.setColor` — `{identity, color}` (0 = default).
- Log: `browsericoncolor.log` next to the plugin.

Build/install: `./install.sh` (installs to `~/Library/Containers/com.apple.FinalCutApp/Data/Library/Application Support/SpliceKit/plugins/com.pavel.browser-icon-color`). Restart FCP to load the plugin.
