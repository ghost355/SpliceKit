# Archive / Consolidate (`com.pavel.archive-consolidate`)

Splices ▸ **Archive / Consolidate…** — builds an archive copy of the active timeline:

- output: `<chosen parent>/<project name>/<project name>.fcpxml` + `Media/`;
- **handles**: default 25 frames (configurable 0–500), in timeline frames; clamped to source edges;
- **transitions**: each transition contributes `transition duration / 2` extra on the adjacent clip side, plus the configured handles;
- normal clips are transcoded with `ffmpeg` from the original source:
  - video codec: ProRes 422 Proxy (`prores_ks -profile:v 0`), ProRes 422 (`2`), ProRes 422 HQ (`3`), or H.264 CRF 18 (`libx264`);
  - audio codec: AAC 320 kbps or PCM 24-bit (audio-only clips become WAV for single-stream PCM, M4A for single-stream AAC; multi-stream audio stays in MOV);
  - all audio streams/channels from the source are kept;
- **copied whole** (not transcoded): sources with alpha (ProRes 4444/ARGB/QTRLE/PNG etc.), still images, clips with role titles/gfx/graphics, and files under `/GFX/`, `/Graphics/`, `/Titles/`;
- FCPXML is rewritten to reference `Media/` files, with clip `start`/asset `duration` adjusted for handles; effects, adjustments, roles, transitions, nested spines and retimed `<clip>/<timeMap>` ranges are preserved (retime source range is taken from the nested clip and re-based into the new file);
- helper `archive_consolidate.py` does the XML rewrite and ffmpeg work; native plugin does FCPXML export, UI, and RPC;
- RPC debug:
  - `archive.activeInfo` — active sequence name;
  - `archive.run` — `{output_dir, handles_frames=25, video_codec=prores422, audio_codec=aac}`;
- log: `~/Library/Logs/ArchiveConsolidate/archive.log`.

Install: `./install.sh` → restart FCP.
