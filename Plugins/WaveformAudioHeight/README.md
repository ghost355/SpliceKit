# WaveformAudioHeight — SpliceKit native plugin

Audio-only clips in the FCP timeline normally draw their waveform in roughly the
bottom half of the clip. This plugin lets them use most of the clip height and
adds a contrast boost for the *reference waveform* colours.

Menu: **Splices ▸ Audio Waveform**

| Item | Meaning |
|---|---|
| Full Height for Audio Clips | master on/off |
| 60 … 95 % | waveform height as a fraction of the clip height |
| Reference Waveform Contrast | `Off / 15 / 10 / 7 / 5 / 3 / 2 / 1 %` — how much white is mixed into the reference waveform colour (`_referenceWaveformColorForBaseColor:` on `FFRoleColorScheme`) |

Clips that contain video are never touched: the height override applies only
when `-[PETimelineItemLayer audioOnly]` is `YES`.

## Build

```bash
clang -dynamiclib -fno-objc-arc \
      -isysroot "$(xcrun --show-sdk-path)" \
      -framework Foundation -framework AppKit -framework QuartzCore \
      -undefined dynamic_lookup \
      -o WaveformAudioHeight.dylib WaveformAudioHeight.m
codesign -f -s - WaveformAudioHeight.dylib
```

## Install

SpliceKit scans `~/Library/Application Support/SpliceKit/plugins/` at launch.
Inside the FCP sandbox that directory resolves to

```
~/Library/Containers/com.apple.FinalCutApp/Data/Library/Application Support/SpliceKit/plugins/com.pavel.waveform-audio-height/
```

Copy `plugin.json`, `config.json` and the built dylib there and restart FCP.

`config.json` holds the persisted state:

```json
{ "enabled": true, "factor": 0.95, "referenceContrast": true, "contrastBoost": 0.10 }
```

## Implementation notes

- swizzles `-[PETimelineItemLayer waveformHeight]`; for `audioOnly` clips it
  returns `bounds.height * factor`, otherwise the original implementation;
- swizzles `-[FFRoleColorScheme _referenceWaveformColorForBaseColor:]` and
  `-referenceWaveformColor` to mix `contrastBoost` white into the colour;
- every entry point is wrapped in `@try/@catch` — an uncaught exception inside a
  menu action is fatal in FCP;
- config objects are retained explicitly (the plugin is built without ARC).

## Mirrored waveform (up/down)

Menu `Splices ▸ Audio Waveform ▸ Mirrored Waveform (up/down)` (default ON, config key `mirrored`). For audio-only timeline clips the waveform bitmap is drawn double-sided: the original amplitude is scaled into the upper half (baseline at the vertical centre) and its vertical mirror fills the lower half. Implemented by observing `CALayer setContents:` on the audio waveform layer and re-mirroring the CGImage/NSImage bitmap; clips with video are not touched. Turn the menu item off to restore one-sided waves.

Rollback point before this change: git tag `waveform-before-mirror`, plus `WaveformAudioHeight.dylib.bak` and `config.json.bak` in the installed plugin folder.
