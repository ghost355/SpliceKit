# Export AAF (SpliceKit plugin)

**Splices ▸ Export AAF…** exports the active Final Cut Pro timeline's audio for hand-off to any DAW (Pro Tools, Nuendo, DaVinci Resolve Fairlight, Logic Pro; REAPER needs an AAF import extension such as reAAF).

## What it does

- Renders **dry audio clips from the original media** (not FCP's processed output) as **WAV, 48 kHz / 24-bit**, with handles.
- **Audio embedded in the AAF by default** (`Embed audio in AAF (single file)` checkbox): one portable `.aaf` with PCM inside, no separate folder. Uncheck it to get the previous layout: a compact AAF linking WAVs from a sibling `<name> Audio/` folder.
- **Silent clips are skipped by default** (`Skip silent clips (below -80 dBFS)` checkbox): only the used region (handles excluded) is measured; a clip whose peak is below −80 dBFS is dropped, its WAV removed, and no track is created for it if nothing audible remains.
- **Use In-Out range** checkbox: when the active timeline has In-Out marks, exports only that range — AAF duration and clip positions are trimmed to the range (timeline starts at 0), and the raw source in-point is advanced accordingly. Checked by default when a range is marked; disabled when no range exists.
- **Render video alongside AAF** checkbox + **Video preset** popup (default **MP4 Mail**): renders a light reference video next to the `.aaf` with the same base name (e.g. `Shopping_Marketplace.aaf` + `Shopping_Marketplace.mp4`) using FCP's own Share preset pipeline (H.264/AAC for MP4 Mail, ~2.7 Mbps at 1080p). The selected preset list comes from FCP's user share destinations; `MP4 Mail`, `MP4 Digital`, `Preview Telegram`, `Export File`, `ProRes 422 HQ for CC`, `HEVC`, EFIR/MXF entries are offered. With **Use In-Out range** checked, the video is rendered for the same range (source in/out points set on the FCP share source); unchecked renders the full timeline.
- Handles are **15 frames by default** (editable in the dialog, 0–250); handles are cut from the source media and are automatically clamped at the file edges.
- **Channels follow the source**: mono source → mono WAV/track channel; stereo source → stereo WAV (in AAF a stereo clip is delivered as a linked L/R pair of mono tracks so every DAW can import it reliably).
- **Tracks by role**: `Dialogue`, `VO`, `Effects`, `MIX` (the main role of the clip's assigned role). Overlapping clips of the same role are spread onto extra tracks: `Dialogue`, `Dialogue 2`, …; empty tracks are not created.
- Multi-channel sources (e.g. MXF with 6/8 mono audio streams) are exported per channel stream: component `- aN` maps to audio stream N in the source file.
- Output: `<name>.aaf`. With **Embed audio** checked (default) each mono channel is embedded in the AAF (canonical 44-byte RIFF WAV in `EssenceData`, `WAVEDescriptor` with `SampleRate`/`Length`/`Summary`/`ContainerFormat=AAF`); temporary WAVs are removed and no Audio folder is created — send just the `.aaf`. With it unchecked: canonical mono 24-bit WAVs in `<name> Audio/` with absolute `file://` locators (`WAVEDescriptor`, 44-byte `Summary`, `ContainerFormat=RIFFWAVE`). Stereo clips are always split into separate L/R mono channels.
- AAF profile is built for strict importers (Cubase/Nuendo/Resolve): header **Version 1.1**, no `OperationalPattern`; one `CompositionMob`; 25 fps Timecode slot with correct length; sound slots at edit rate **48000** as plain `Sequence` (Filler/SourceClip) — **no `Audio Pan` OperationGroup**; each channel has its own `SourceMob` → `MasterMob` chain (no `TapeMob`/`ImportDescriptor`), `PhysicalTrackNumber` on sound slots, canonical 44-byte WAV summary; sample-accurate cuts with handles.
- The dialog shows the timeline name, output path, handles field, Skip silent clips / Embed audio / Use In-Out range / Render video alongside AAF checkboxes, Video preset popup, and an export summary (tracks, clips, size, video file, warnings).
- Clip changes / effects / fades / keyframes are **not** baked in (v1 = clean clips). Clips with retiming/speed changes are skipped with a warning. Transitions are skipped with a warning. Disabled/muted clips are skipped.

## Build / install

```bash
cd Plugins/ExportAAF
./install.sh          # build + install into FCP's SpliceKit plugins dir
./install.sh build    # build only -> build/release/ExportAAF.dylib
```

Restart Final Cut Pro after installing; the menu item appears under **Splices**.

Native plugin id `com.pavel.export-aaf`, built for Apple silicon (`arm64`, macOS 14+). FCP 13 runs its native plugins from `~/Library/Containers/com.apple.FinalCutApp/Data/Library/Application Support/SpliceKit/plugins/`.

## Dependencies

- `/opt/homebrew/bin/python3` (or `/usr/local/bin/python3` / `/usr/bin/python3`) — used by the native plugin to run `export_aaf.py`.
- `ffmpeg` / `ffprobe` (Homebrew `/opt/homebrew/bin` or PATH) — source probing and WAV rendering.
- **pyaaf2 1.7.1** (MIT, pure Python) is vendored in `vendor/aaf2` (installed with `python3 -m pip install --target vendor pyaaf2==1.7.1`). No network access is needed at runtime.

## Files

- `ExportAAF.m` — native plugin: menu item, dialogs, FCP model traversal → manifest JSON, runs the Python helper with `NSTask`.
- `export_aaf.py` — probes sources with ffprobe, renders WAVs with ffmpeg (handles clamped), assigns tracks by role, writes AAF with pyaaf2.
- `vendor/aaf2` — vendored pyaaf2 1.7.1.
- `plugin.json`, `install.sh`, `README.md`.

## Debugging

- Plugin log: `~/Library/Containers/com.apple.FinalCutApp/Data/Library/Logs/ExportAAF/exportaaf.log`.
- RPC methods registered while the plugin is loaded: `exportaaf.manifest` (params `handles_frames`, `skip_silent`, `embed_audio`, optional `use_inout`, `aaf_path`/`audio_dir`), `exportaaf.run` (params `aaf_path` or `output_dir`/`filename`, `handles_frames`, `skip_silent`, `embed_audio`, `use_inout`, `render_video`, `video_preset`), `exportaaf.video` (debug video-only render: `aaf_path` or `output_dir`/`filename`, `preset`, `use_inout`).

## Video + In-Out notes

- Video is rendered by FCP's native Share pipeline using the selected destination/preset; `MP4 Mail` is the bundled Compressor preset (`~/Library/Group Containers/PTN9T2S29T.com.apple.videoProApps/Library/Application Support/Compressor/Settings/MP4 Mail.compressorsetting`: MPEG-4, H.264 avc1, AAC 128 kbps, 48 kHz stereo). No separate Compressor app is launched; FCP writes the file directly.
- Video is async-rendered by FCP and the plugin waits for the final file (temp `.sb-*` gone, size stable); timeout is 30 min. Video failure does not discard a successfully built AAF — it is shown as `Video error`.
- Video/In-Out options apply to the **active timeline** (single export). If exactly one project is selected in the browser and it is the active timeline, the normal active-timeline dialog is used (with In-Out and video options), not the batch dialog. Browser-selected batch export of multiple/other projects keeps the previous audio-only behavior.
- In-Out is read from `FFProTimelineView.inOutTimeRange` (marked with I/O in FCP). Unchecked always exports the full timeline, even if marks exist.

## Known limitations (v1)

- No volume/fades/effects/keyframes/role-bus mixing; only clean source audio.
- Retimed clips and transitions are not exported (reported in the warning list).
- Compound clips are not flattened internally: their visible outer clip range is mapped into the wrapper's media; FCP timeline model wrappers are traversed as clip wrappers, and nested media components supply the audio channels.
- AAF stereo is represented as L/R mono tracks (universal import compatibility); linked mode WAV stays stereo.
- With embedded audio, a single AAF carries PCM inside; Cubase/Logic cannot show linked WAVs if the sibling Audio folder was not sent, so embedded is the safe single-file delivery. Disk check accounts for temp WAV + AAF (~2× rendered size).

## Batch export (browser-selected projects)

- Select one or more **projects** in the browser (list or filmstrip; Cmd/Shift multi-select) and choose `Splices ▸ Export AAF…`.
- When projects are selected, the plugin resolves each project to its loaded `FFSequenceRecord.sequence` (`FFLibrary.allSequenceRecords`, matched by name + library) — the browser selection itself (`FFOrganizerFilmstripModule.selectedItems`) holds lightweight `FFAnchoredSequence` proxies, not the timeline content. Non-project selection items are ignored.
- You choose an output folder once; each project produces `<project name>.aaf` there (invalid filename chars replaced with `_`; duplicate/existing names get ` 2`, ` 3`, …). Settings (handles, Skip silent, Embed audio) apply to the whole batch.
- Export runs project by project without switching the active timeline; a summary dialog lists files, clips/track counts, warnings and per-project errors.
- RPC debug: `exportaaf.selected` (selected project names + resolved flag), `exportaaf.batch` (`output_dir`, `handles_frames`, `skip_silent`, `embed_audio`).
