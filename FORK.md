# This fork — what differs from upstream

This repository is a personal fork of [elliotttate/SpliceKit](https://github.com/elliotttate/SpliceKit).
It tracks upstream and adds the changes below. Everything here is verified on
**Final Cut Pro 13.0 (460023)** / **macOS 26** on Apple silicon.

Upstream base: `v3.3.9` plus upstream commits up to `4f67aeb`.

---

## 1. FCP 13 injection without breaking Apple's signature

`patcher/inject13.sh` — the recommended route on FCP 13.

Re-signing the whole app (the classic `patch_fcp.sh` flow) strips Apple's iCloud
entitlements, and FCP 13 then traps in CloudKit at launch
(`EXC_BREAKPOINT: you must have com.apple.developer.icloud-services`). The
injection route keeps the App Store signature intact:

1. `SpliceKit.framework` is copied into `Contents/Frameworks/`;
2. one `LC_LOAD_DYLIB`
   (`@executable_path/../Frameworks/SpliceKit.framework/Versions/A/SpliceKit`)
   is added to `Contents/Frameworks/Flexo.framework/Versions/A/Flexo`;
3. only the framework and Flexo are ad-hoc signed — the main binary and the app
   signature are untouched.

Requires SIP disabled, because nested code inside an Apple-signed app is then
not validated. `codesign --verify` will still report "nested code is modified" —
that is expected.

Re-run after every FCP update:

```bash
make all                # build build/SpliceKit
sudo ./patcher/inject13.sh "/Applications/Final Cut Pro.app"
```

The bridge then listens on `127.0.0.1:9876`:

```bash
printf '%s\n' '{"jsonrpc":"2.0","method":"system.version","id":1}' | nc -w 5 127.0.0.1 9876
# {"fcp_version":"13.0","splicekit_version":"3.3.9", ...}
```

## 2. Patcher fixes (`patcher/patch_fcp.sh`)

- **Exact install-name check.** The "already injected" test now matches the
  full `@rpath/SpliceKit.framework/Versions/A/SpliceKit` string instead of a
  bare `SpliceKit` grep, which could hit unrelated strings and silently skip
  injection.
- **Re-sign after `Info.plist` edits.** `PlistBuddy` edits to
  `Contents/Info.plist` (microphone / speech usage descriptions) invalidate the
  signature applied earlier; the script now re-signs the bundle after the plist
  is final, otherwise macOS refuses to launch the copy with
  *"invalid Info.plist (plist or signature have been modified)"*.

## 3. CloudKit interposition is opt-in

`+[SpliceKit_guardCloudKitContainers]` (Sentry/CloudKit crash scaffolding from
upstream) now only runs when

```bash
SPLICEKIT_FAKE_ENTITLEMENTS=1
```

is set in the environment. With the App Store signature intact (framework
injection) the interpose must stay dormant, or CloudKit sees fabricated
entitlements and misbehaves.

## 4. Sandbox-aware logging

FCP stays sandboxed, so `NSHomeDirectory()` is the app container and the old
`~/Library/Logs/SpliceKit` path stayed silently empty. The logger now prefers
the real container path

```
~/Library/Containers/com.apple.FinalCutApp/Data/Library/Logs/SpliceKit/splicekit.log
```

and falls back to the classic location when the container is absent or not
writable.

## 5. Concurrent-RPC logging crash (`9157e0a`)

`SpliceKit_log` read `sRuntimeLaunchPhase` / `sRuntimeLastRPCMethod` from several
threads without synchronization. Under a stream of RPC calls the string could be
released under the reader and the process died in
`SpliceKit_sentryBuildLogAttributes` (`SIGSEGV`, `KERN_INVALID_ADDRESS at
0x400000000000bad0`). Fixed with an `os_unfair_lock` plus copy getters/setters.
Verified with 1500 sequential RPC calls.

## 6. `media.importFile:` matches events by display name (`27c8dcb`)

Importing media into an event selected by name could pick the wrong event; the
handler now matches the event by its `displayName`.

## 7. `keywords.add` RPC

```json
{"method":"keywords.add","params":{"names":["intro","vo"],"start_seconds":0,"end_seconds":12.5}}
```

Adds keyword ranges to the active sequence through
`-actionAddKeywordsWithNames:forRange:animationHint:error:` (undo-aware). If
`end <= start` the range is one frame.

## 8. Build: `Carbon` is linked

`Makefile` adds `-framework Carbon`, required by the hot-key / event-tap code on
FCP 13.

## 9. Native SpliceKit plugins

Two self-contained native plugins built on the SpliceKit plugin API
(`SpliceKitPlugin_init`), living under `Plugins/`:

- **`Plugins/WaveformAudioHeight`** — audio-only timeline clips draw their
  waveform at a chosen fraction of the clip height (menu:
  `Splices ▸ Audio Waveform`, 60–95 %), plus a contrast boost for the
  *reference waveform* colour. Clips containing video are untouched.
- **`Plugins/SectionsSetDuration`** — adds **Set Duration…** to the Sections bar
  context menu, accepting a duration as timeline timecode (`HH:MM:SS:FF`, fps
  from the active sequence) instead of dragging the section edge. Following
  sections are shifted so the bar stays contiguous.

SpliceKit loads native plugins from
`~/Library/Application Support/SpliceKit/plugins/` (inside the FCP sandbox
that resolves to
`~/Library/Containers/com.apple.FinalCutApp/Data/Library/Application Support/SpliceKit/plugins/`).

## 10. Companion patchers outside FCP

- **Motion 7** — `patcher/motion/` (`MotionUnlock.m`, `patch_motion.sh`). Same
  idea as FCP 13: a dylib is injected into
  `Motion.app/Contents/Frameworks/Flexo.framework`, and subscription checks are
  swizzled `NO` / `YES`. The main binary and Apple's signature remain untouched
  because CloudContent / AppsGen depend on the original entitlements.
- **Pixelmator Pro (Creator Studio)** — `patcher/patch_pixelmator.sh`. Flips
  `AppSubscriptions.framework`'s `EntitlementStatus.isEntitled` getter
  (`mov w0,#1; ret`) on the framework binary, ad-hoc signs it, and leaves the
  main binary signed by Apple.

---

## Keeping in sync with upstream

```bash
git fetch upstream
git merge upstream/main      # or rebase the fork commits on top
```

The changes above are deliberately small and mostly additive; the only
functional interception into upstream code paths is the CloudKit gating (3) and
the logging changes (4, 5).

---

## 11. SpliceKit v4 MCP import (`v4-port` branch)

A separate branch `v4-port` (branched from `main`, not merged) imports useful
pieces from [LateNite SpliceKit v4.1.0-build-3](https://github.com/latenitefilms/SpliceKit):

- `mcp/` now contains the v4 native Swift MCP server (`mcp/Sources/SpliceKitMCP/`,
  `Catalog.json` — 189 tools, 10 resources, 7 prompts), the updated Python MCP
  server, OTIO adapter (`mcp/otio-adapter`, `mcp/otio_adapter.py`) and the
  `Compatibility/server.py` shim.
- `make mcp-native` builds `build/mcp/splicekit-mcp` (+ `Catalog.json`).
  `build/mcp/splicekit-mcp --check` prints 189 tools; MCP `bridge_status` works
  against the current 3.3.9 bridge.
- `make tools` now also builds `beat-detector` (used by the v4 MCP audio tools).
- The fork's Python `braw_probe` tool is kept alongside the v4 Python server.
- `Plugins/RolesBasedMixer/` (Role Bus 1.1, MIT) and `Plugins/EditorToolkit/`
  (14 native plugins) imported from v4, together with
  `Sources/SpliceKitMenuResolver.h` and `Scripts/developer-tools.sh`.
  `RoleBus.dylib` and all 14 EditorToolkit plugins compile from source here.
  Install them separately with their own `install.sh` scripts after quitting FCP.
- `Sources/SpliceKitPlugins.m` updated from v4: stable plugin API storage
  (heap-allocated IDs/paths instead of stack pointers), stricter manifest
  validation, deterministic discovery order, duplicate-ID skip and dependency
  load-failure tracking. Verified by loading all 15 imported plugins in FCP 13.0
  against an empty test library.

Not ported from v4: its patcher/framework rewrite and v4-only bridge methods.
MCP tools that require `timeline.captureBladeTarget` (`beat_sync_blade` live
edits), `fcpxml.captureImportDestination` (guarded XML import) or the newer
`visionpro.*` methods will report method-not-found against the 3.3.9 bridge.

Rollback: `git checkout main` (or `git switch main`); the installed FCP
framework is untouched until a new `make all` build is explicitly deployed.

