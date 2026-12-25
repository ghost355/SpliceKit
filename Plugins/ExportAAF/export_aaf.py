#!/usr/bin/env python3
"""
ExportAAF helper: render dry audio clips from original media with handles and
package them as an AAF (48 kHz / 24-bit WAV, linked media).

Called by the ExportAAF.m SpliceKit plugin:
    python3 export_aaf.py <manifest.json> <result.json>

Manifest (written by the plugin from the live FCP timeline):
{
  "sequence": "Shopping_Marketplace",
  "fps": 25.0,
  "duration": 56.48,
  "sample_rate": 48000,
  "bit_depth": 24,
  "handles_frames": 15,
  "aaf_path": "/path/Name.aaf",
  "audio_dir": "/path/Name Audio",
  "clips": [
    {"name": "...", "leaf_name": "... - a1", "role": "Dialogue",
     "channel_index": 1, "leaf_count": 1,
     "start": 5.24, "duration": 2.16, "source_in": 2112.04,
     "source": "/Volumes/.../PR922089-C.mxf"}
  ],
  "warnings": [...]
}

Result (JSON written to <result.json>):
{"status":"ok","aaf_path":...,"audio_dir":...,"tracks":[{"name":...,
 "channels":1,"clip_count":3,"slots":["Dialogue"]}],"clip_count":N,
 "handles_frames":15,"handles_seconds":0.6,"warnings":[...]}
"""

import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import wave
from concurrent.futures import ThreadPoolExecutor, as_completed

HERE = os.path.dirname(os.path.abspath(__file__))
VENDOR = os.path.join(HERE, "vendor")
if os.path.isdir(VENDOR) and VENDOR not in sys.path:
    sys.path.insert(0, VENDOR)

SAMPLE_RATE = 48000
BIT_DEPTH = 24
MAX_WORKERS = 4
ROLE_ORDER = ["Dialogue", "VO", "Effects"]
SILENCE_THRESHOLD_DB = -80.0

_TRANSLIT = {
    "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e",
    "ж": "zh", "з": "z", "и": "i", "й": "y", "к": "k", "л": "l", "м": "m",
    "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u",
    "ф": "f", "х": "h", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "sch",
    "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
}


def sanitize(name, max_len=40):
    s = (name or "").strip()
    out = []
    for ch in s:
        low = ch.lower()
        if low in _TRANSLIT:
            out.append(_TRANSLIT[low])
        elif ch.isalnum() or ch in "-_.":
            out.append(ch)
        elif ch in " /\\":
            out.append("_")
        else:
            out.append("_")
    res = "".join(out)
    res = re.sub(r"_+", "_", res).strip("_.")
    if not res:
        res = "clip"
    return res[:max_len]


def tool_path(name):
    for p in (shutil.which(name), "/opt/homebrew/bin/" + name, "/usr/local/bin/" + name, "/usr/bin/" + name):
        if p and os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    raise RuntimeError(f"{name} not found")


def finite(v, default=0.0):
    try:
        f = float(v)
        return f if f == f and f not in (float("inf"), float("-inf")) else default
    except Exception:
        return default


_probe_cache = {}


def probe_source(path):
    """Return {'duration': float, 'streams': [{'ordinal', 'channels', 'sample_rate', 'codec'}]}."""
    if path in _probe_cache:
        return _probe_cache[path]
    ffprobe = tool_path("ffprobe")
    info = {"duration": None, "streams": [], "error": None}
    if not os.path.isfile(path):
        info["error"] = f"source not found: {path}"
        _probe_cache[path] = info
        return info
    try:
        out = subprocess.check_output(
            [ffprobe, "-v", "error", "-show_entries",
             "format=duration:stream=index,codec_type,codec_name,channels,channel_layout,sample_rate,duration",
             "-of", "json", path],
            stderr=subprocess.STDOUT, timeout=120)
        data = json.loads(out.decode("utf-8", "replace"))
    except Exception as e:
        info["error"] = f"ffprobe failed: {e}"
        _probe_cache[path] = info
        return info
    dur = data.get("format", {}).get("duration")
    if dur is not None:
        info["duration"] = finite(dur)
    ordn = 0
    for st in data.get("streams", []):
        if st.get("codec_type") != "audio":
            continue
        ch = int(st.get("channels") or 1)
        sdur = st.get("duration")
        info["streams"].append({
            "ordinal": ordn,
            "channels": max(1, ch),
            "sample_rate": int(st.get("sample_rate") or 0),
            "codec": st.get("codec_name") or "",
            "duration": finite(sdur) if sdur is not None else None,
        })
        ordn += 1
    if info["duration"] is None and info["streams"]:
        d = info["streams"][0].get("duration")
        if d:
            info["duration"] = finite(d)
    if info["duration"] is None or info["duration"] <= 0:
        info["error"] = "source duration unavailable"
    _probe_cache[path] = info
    return info


def choose_stream(probe, channel_index, leaf_count, warnings, clip_name):
    streams = probe["streams"]
    if not streams:
        return None, "no audio streams in source"
    if len(streams) == 1:
        return streams[0], None
    k = channel_index if channel_index and channel_index > 0 else 1
    if k > len(streams):
        warnings.append(f"{clip_name}: channel index a{k} out of range ({len(streams)} audio streams), using stream 1")
        k = 1
    return streams[k - 1], None


class RenderJob:
    def __init__(self, clip, wav_path):
        self.clip = clip
        self.wav_path = wav_path
        self.probe = None
        self.stream = None
        self.channels = 1
        self.used_samples = 0
        self.handle_before_samples = 0
        self.source_start_samples = 0
        self.wav_frames = 0
        self.warn = []
        self.error = None
        self.silent = False
        self.peak_db = None


def measure_peak_db(wav_path, start_sample, count_samples):
    """Peak level (dBFS) of the used region of a rendered WAV, via ffmpeg volumedetect.
    Returns None when it cannot be measured (caller keeps the clip)."""
    try:
        if count_samples <= 0:
            return None
        ffmpeg = tool_path("ffmpeg")
        t0 = start_sample / float(SAMPLE_RATE)
        dur = count_samples / float(SAMPLE_RATE)
        cmd = [
            ffmpeg, "-nostdin", "-hide_banner", "-nostats", "-v", "info",
            "-ss", f"{t0:.9f}", "-t", f"{dur:.9f}", "-i", wav_path,
            "-af", "volumedetect", "-f", "null", "-",
        ]
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        m = re.search(r"max_volume:\s*(-?[0-9.]+|-inf)\s*dB", p.stderr or "")
        if not m:
            return None
        v = m.group(1)
        if v == "-inf":
            return float("-inf")
        return float(v)
    except Exception:
        return None


def canonicalize_wav(path):
    """Rewrite a WAV to the canonical 44-byte RIFF/PCM header (streaming, temp file + replace).
    ffmpeg writes WAVE_FORMAT_EXTENSIBLE (40-byte fmt) for 24-bit audio, which some DAWs'
    AAF importers dislike; Cubase expects the plain 16-byte PCM fmt header."""
    tmp = path + ".canon.wav"
    try:
        with wave.open(path, "rb") as r:
            ch = r.getnchannels(); sw = r.getsampwidth(); sr = r.getframerate()
            with wave.open(tmp, "wb") as w:
                w.setnchannels(ch); w.setsampwidth(sw); w.setframerate(sr)
                while True:
                    data = r.readframes(1 << 20)
                    if not data:
                        break
                    w.writeframes(data)
        os.replace(tmp, path)
    finally:
        try:
            if os.path.exists(tmp):
                os.remove(tmp)
        except OSError:
            pass


def render_clip(job, handles_seconds, skip_silent=True):
    c = job.clip
    try:
        probe = probe_source(c["source"])
        job.probe = probe
        if probe["error"]:
            job.error = probe["error"]
            return job
        st, err = choose_stream(probe, int(c.get("channel_index") or 0), int(c.get("leaf_count") or 1),
                                job.warn, c.get("name") or "clip")
        if st is None:
            job.error = err or "no audio stream"
            return job
        job.stream = st
        job.channels = st["channels"]
        src_dur = probe["duration"]
        start = finite(c.get("start"))
        dur = finite(c.get("duration"))
        src_in = finite(c.get("source_in"))
        if dur <= 0:
            job.error = "zero clip duration"
            return job
        if src_in < 0:
            job.warn.append(f"{c.get('name')}: negative source in-point clamped to 0")
            src_in = 0.0
        if src_in + dur > src_dur + 0.01:
            allowed = max(0.0, src_dur - src_in)
            job.warn.append(f"{c.get('name')}: clip exceeds source end; duration clamped {dur:.3f} -> {allowed:.3f}")
            dur = allowed
        if dur <= 0:
            job.error = "clip outside source range"
            return job

        used_samples = int(round(dur * SAMPLE_RATE))
        if used_samples <= 0:
            job.error = "zero samples"
            return job

        h_before_sec = min(handles_seconds, src_in)
        if h_before_sec < 0:
            h_before_sec = 0.0
        avail_after = max(0.0, src_dur - (src_in + dur))
        h_after_sec = min(handles_seconds, avail_after)

        render_start = max(0.0, src_in - h_before_sec)
        render_dur = dur + h_before_sec + h_after_sec
        start_sample = int(round(src_in * SAMPLE_RATE))
        handle_before_samples = int(round(h_before_sec * SAMPLE_RATE))
        # Keep exact alignment: render_start should equal start_sample - handle_before_samples
        render_start = max(0.0, (start_sample - handle_before_samples) / SAMPLE_RATE)
        render_dur_samples = (handle_before_samples + used_samples +
                              int(round(h_after_sec * SAMPLE_RATE)))
        render_dur = render_dur_samples / SAMPLE_RATE

        ffmpeg = tool_path("ffmpeg")
        os.makedirs(os.path.dirname(job.wav_path), exist_ok=True)
        cmd = [
            ffmpeg, "-nostdin", "-y", "-hide_banner", "-loglevel", "error",
            "-ss", f"{render_start:.9f}",
            "-i", c["source"],
            "-t", f"{render_dur:.9f}",
            "-map", f"0:a:{st['ordinal']}",
            "-vn", "-sn", "-dn",
            "-c:a", "pcm_s24le", "-ar", str(SAMPLE_RATE),
            "-f", "wav", job.wav_path,
        ]
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if p.returncode != 0:
            err_lines = [ln for ln in (p.stderr or "").strip().splitlines() if ln]
            job.error = "ffmpeg failed: " + (err_lines[-1] if err_lines else "unknown error")
            return job
        try:
            with wave.open(job.wav_path, "rb") as w:
                frames = w.getnframes()
                job.channels = w.getnchannels()
                sr = w.getframerate()
                sw = w.getsampwidth()
            if sr != SAMPLE_RATE or sw != 3:
                job.error = f"unexpected WAV format sr={sr} width={sw}"
                return job
            canonicalize_wav(job.wav_path)
        except Exception as e:
            job.error = f"cannot normalize rendered WAV: {e}"
            return job
        job.wav_frames = frames
        need = handle_before_samples + used_samples
        if frames < need:
            deficit = need - frames
            if deficit > max(64, int(0.005 * SAMPLE_RATE)):
                job.warn.append(f"{c.get('name')}: rendered WAV short by {deficit} samples; used duration reduced")
            used_samples = max(0, frames - handle_before_samples)
            if used_samples <= 0:
                job.error = "rendered WAV has no usable samples"
                return job
        job.used_samples = used_samples
        job.handle_before_samples = handle_before_samples
        job.source_start_samples = handle_before_samples
        job.wav_frames = frames
        job.render_start = render_start
        job.render_dur = render_dur
        job.handle_after_samples = frames - handle_before_samples - used_samples
        if skip_silent:
            peak = measure_peak_db(job.wav_path, handle_before_samples, used_samples)
            job.peak_db = peak
            if peak is not None and peak < SILENCE_THRESHOLD_DB:
                job.silent = True
        return job
    except Exception as e:
        job.error = f"render exception: {e}"
        return job


def role_sort_key(role):
    low = (role or "").lower()
    for i, r in enumerate(ROLE_ORDER):
        if low == r.lower():
            return (i, low)
    return (len(ROLE_ORDER), low)


def assign_logical_tracks(jobs):
    """Group by role; within a role assign overlapping clips to extra tracks.
    A logical track keeps one channel count (mono or stereo)."""
    by_role = {}
    for j in jobs:
        role = (j.clip.get("role") or "Other").strip() or "Other"
        by_role.setdefault(role, []).append(j)

    logical_tracks = []
    for role in sorted(by_role.keys(), key=role_sort_key):
        role_jobs = sorted(by_role[role], key=lambda j: (finite(j.clip.get("start")), finite(j.clip.get("duration")),
                                                         j.clip.get("name") or "", j.clip.get("leaf_name") or ""))
        # Determine whether this role mixes channel counts
        counts = sorted(set(j.channels for j in role_jobs))
        role_tracks = []  # list of dicts {name, channels, end_samples, jobs}
        for j in role_jobs:
            start_s = int(round(finite(j.clip.get("start")) * SAMPLE_RATE))
            end_s = start_s + j.used_samples
            placed = None
            for t in role_tracks:
                if t["channels"] == j.channels and start_s >= t["end_samples"] - 0:
                    placed = t
                    break
            if placed is None:
                n = 1
                base = role
                if len(counts) > 1:
                    base = f"{role}{' ST' if j.channels > 1 else ' MO'}"
                existing_names = {t["name"] for t in logical_tracks} | {t["name"] for t in role_tracks}
                name = base
                idx = 1
                while name in existing_names:
                    idx += 1
                    name = f"{base} {idx}"
                placed = {"name": name, "role": role, "channels": j.channels,
                          "end_samples": end_s, "jobs": []}
                role_tracks.append(placed)
            j.track = placed
            placed["jobs"].append(j)
            placed["end_samples"] = max(placed["end_samples"], end_s)
        logical_tracks.extend(role_tracks)
    return logical_tracks


def release_jobs(jobs, audio_dir, warnings, skip_silent, handles_seconds):
    """Render all jobs concurrently to temporary names. Silent clips (peak of the
    used region below SILENCE_THRESHOLD_DB, handles excluded) are discarded when
    skip_silent is enabled. Final track names/paths are assigned afterwards."""
    os.makedirs(audio_dir, exist_ok=True)
    for i, j in enumerate(jobs, 1):
        j.wav_path = os.path.join(audio_dir, f".render_{i:04d}.wav")

    ok_jobs = []
    silent_count = 0
    with ThreadPoolExecutor(max_workers=MAX_WORKERS) as ex:
        futs = {ex.submit(render_clip, j, handles_seconds, skip_silent): j for j in jobs}
        done = 0
        for fut in as_completed(futs):
            j = fut.result()
            done += 1
            label = f"{j.clip.get('name')} ({j.clip.get('leaf_name')})"
            if j.error:
                msg = f"{label}: {j.error}"
                warnings.append(msg)
                print(f"[{done}/{len(jobs)}] SKIP {msg}", flush=True)
                try: os.remove(j.wav_path)
                except OSError: pass
            elif skip_silent and j.silent:
                silent_count += 1
                try: os.remove(j.wav_path)
                except OSError: pass
                print(f"[{done}/{len(jobs)}] SILENT skip {label} peak={j.peak_db:.1f} dBFS", flush=True)
            else:
                warnings.extend(j.warn)
                ok_jobs.append(j)
                peak_s = f" peak={j.peak_db:.1f}dB" if j.peak_db is not None else ""
                print(f"[{done}/{len(jobs)}] ok {os.path.basename(j.wav_path)} "
                      f"ch={j.channels} frames={j.wav_frames}{peak_s}", flush=True)
    return ok_jobs, silent_count


def finalize_job_paths(tracks, audio_dir):
    """Give rendered WAVs their final track-based names after silence filtering."""
    for t in tracks:
        track_san = sanitize(t["name"], 30)
        for idx, j in enumerate(t["jobs"], 1):
            c = j.clip
            leaf_suffix = ""
            if int(c.get("leaf_count") or 1) > 1 and int(c.get("channel_index") or 0) > 0:
                leaf_suffix = f"_a{c['channel_index']}"
            fname = f"{track_san}_{idx:03d}_{sanitize(c.get('name') or 'clip')}{leaf_suffix}.wav"
            dst = os.path.join(audio_dir, fname)
            if j.wav_path != dst:
                try:
                    os.replace(j.wav_path, dst)
                except OSError as e:
                    j.warn.append(f"{c.get('name')}: could not rename rendered WAV: {e}")
                    continue
                j.wav_path = dst


# ---------------------------------------------------------------- AAF writer

def build_aaf(manifest, tracks, ok_jobs, aaf_path, embed_audio=False, work_dir=None):
    import aaf2
    from aaf2.rational import AAFRational

    sr = SAMPLE_RATE
    fps = finite(manifest.get("fps"), 25.0)
    if fps <= 1 or fps > 240:
        fps = 25.0
    duration_sec = finite(manifest.get("duration"), 0.0)
    max_end = 0
    for t in tracks:
        for j in t["jobs"]:
            max_end = max(max_end, int(round(finite(j.clip.get("start")) * sr)) + j.used_samples)
    total_samples = int(round(duration_sec * sr)) if duration_sec > 0 else 0
    total_samples = max(total_samples, max_end, 4800)

    comp_name = manifest.get("sequence") or "Timeline"
    os.makedirs(os.path.dirname(os.path.abspath(aaf_path)), exist_ok=True)
    stale_files = []

    def wav_info(path):
        """Canonical 44-byte WAV summary, frames, channels, sample rate (file must be canonical)."""
        with wave.open(path, "rb") as w:
            frames = w.getnframes()
            ch = w.getnchannels()
            rate = w.getframerate()
            bits = w.getsampwidth() * 8
        with open(path, "rb") as fh:
            summary = fh.read(44)
        if len(summary) != 44 or summary[:4] != b"RIFF" or summary[8:12] != b"WAVE":
            raise RuntimeError("not a canonical 44-byte WAV: " + os.path.basename(path))
        return {"frames": frames, "channels": ch, "rate": rate, "bits": bits, "summary": summary, "path": path}

    def split_stereo_wav(path, base_tmp):
        """Split a stereo WAV into two canonical mono 24-bit WAVs; returns [L, R] paths."""
        left = base_tmp + "_L.wav"
        right = base_tmp + "_R.wav"
        ffmpeg = tool_path("ffmpeg")
        cmd = [
            ffmpeg, "-nostdin", "-y", "-hide_banner", "-loglevel", "error",
            "-i", path, "-filter_complex", "[0:a]channelsplit=channel_layout=stereo[L][R]",
            "-map", "[L]", "-c:a", "pcm_s24le", "-ar", str(sr), left,
            "-map", "[R]", "-c:a", "pcm_s24le", "-ar", str(sr), right,
        ]
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if p.returncode != 0 or not os.path.isfile(left) or not os.path.isfile(right):
            raise RuntimeError("channel split failed for " + os.path.basename(path) + ": " + (p.stderr or "").strip()[-200:])
        canonicalize_wav(left)
        canonicalize_wav(right)
        return [left, right]

    with aaf2.open(aaf_path, "w") as f:
        # Cubase/Nuendo choke on pyaaf2's default AAF header (Version 1.2 + OperationalPattern):
        # AAFRESULT_PROP_NOT_PRESENT / AAFfilter crash. Write Edit Protocol 1.1 without OP.
        try:
            if "OperationalPattern" in f.header:
                del f.header["OperationalPattern"]
        except Exception:
            pass
        f.header["Version"].value = {"major": 1, "minor": 1}

        comp = f.create.CompositionMob()
        comp.name = comp_name
        comp.usage = "Usage_TopLevel"
        f.content.mobs.append(comp)

        # Timecode track: edit rate fps, length = timeline duration in frames, starts at 00:00:00:00.
        tc_rate = int(round(fps)) if abs(fps - round(fps)) < 0.001 else fps
        tc_frames = max(1, int(round(total_samples * fps / sr)))
        if isinstance(tc_rate, float):
            tc_rate = AAFRational(f"{tc_rate:.3f}")
            tc = f.create.Timecode(tc_rate, drop=False, length=tc_frames)
        else:
            tc = f.create.Timecode(tc_rate, drop=False, length=tc_frames)
        tc["Start"].value = 0
        tc_slot = comp.create_empty_sequence_slot(edit_rate=tc_rate, media_kind="Timecode")
        tc_slot.name = "TC"
        tc_slot.segment = tc

        def make_master(wav_path, name, embedded):
            """Build the clean Cubase/Resolve chain: SourceMob(WAVEDescriptor) -> MasterMob -> slot.
            linked: WAVEDescriptor has canonical 44B Summary + NetworkLocator + ContainerFormat RIFFWAVE.
            embedded: full RIFF WAV bytes are stored in EssenceData; WAVEDescriptor + ContainerFormat AAF."""
            info = wav_info(wav_path)
            frames = info["frames"]
            src = f.create.SourceMob()
            src.name = name
            f.content.mobs.append(src)

            d = f.create.WAVEDescriptor()
            d["SampleRate"].value = info["rate"]
            d["Length"].value = frames
            d["Summary"].value = info["summary"]
            if embedded:
                d["ContainerFormat"].value = f.dictionary.lookup_containerdef("AAF")
            else:
                d["ContainerFormat"].value = f.dictionary.lookup_containerdef("RIFFWAVE")
                loc = f.create.NetworkLocator()
                loc["URLString"].value = pathlib.Path(wav_path).absolute().as_uri()
                d["Locator"].append(loc)
            src.descriptor = d

            sslot = src.create_sound_slot(edit_rate=sr)
            sslot["PhysicalTrackNumber"].value = 1
            sseq = sslot.segment
            sseq.length = frames
            sclip = f.create.SourceClip(media_kind="sound")
            sclip.length = frames
            sseq.components.append(sclip)

            if embedded:
                ed = f.create.EssenceData()
                ed.mob_id = src.mob_id
                f.content.essencedata.append(ed)
                st = ed.open("w")
                try:
                    with open(wav_path, "rb") as fh:
                        while True:
                            chunk = fh.read(1 << 20)
                            if not chunk:
                                break
                            st.write(chunk)
                finally:
                    try:
                        st.close()
                    except Exception:
                        pass

            master = f.create.MasterMob()
            master.name = name
            try:
                master.usage = "Usage_LowerLevel"
            except Exception:
                pass
            f.content.mobs.append(master)

            mslot = master.create_sound_slot(edit_rate=sr)
            mslot["PhysicalTrackNumber"].value = 1
            mclip = src.create_source_clip(sslot.slot_id, length=frames, media_kind="sound")
            mclip.length = frames
            mslot.segment = mclip
            return master, mslot.slot_id

        # Build media masters per rendered clip; stereo clips become two separate mono chains.
        for j in ok_jobs:
            j.channel_refs = []
        for ji, j in enumerate(ok_jobs):
            cname = j.clip.get("name") or os.path.splitext(os.path.basename(j.wav_path))[0]
            try:
                if int(j.clip.get("leaf_count") or 1) > 1 and int(j.clip.get("channel_index") or 0) > 0:
                    cname = f"{cname} a{j.clip['channel_index']}"
            except Exception:
                pass
            if j.channels <= 1:
                master, sid = make_master(j.wav_path, cname, embed_audio)
                j.channel_refs.append((master, sid))
            else:
                if embed_audio:
                    ch_dir = os.path.join(work_dir, ".channels")
                    os.makedirs(ch_dir, exist_ok=True)
                    mono_paths = split_stereo_wav(j.wav_path, os.path.join(ch_dir, f"c{ji:04d}"))
                else:
                    base = os.path.join(os.path.dirname(j.wav_path), os.path.splitext(os.path.basename(j.wav_path))[0])
                    mono_paths = split_stereo_wav(j.wav_path, base)
                    stale_files.append(j.wav_path)
                labels = [" L", " R"] if len(mono_paths) == 2 else [f" {k+1}" for k in range(len(mono_paths))]
                for ch, mp in enumerate(mono_paths):
                    master, sid = make_master(mp, cname + labels[ch], embed_audio)
                    j.channel_refs.append((master, sid))

        def add_physical_track(name, ptn, items):
            """Plain sound Sequence (no OperationGroup/Audio Pan): Filler + SourceClip, all at 48 kHz samples."""
            slot = comp.create_sound_slot(sr)
            slot.name = name
            slot["PhysicalTrackNumber"].value = ptn
            seq = slot.segment
            seq.length = total_samples
            cur = 0
            for master, slot_id, ts, ss, length in sorted(items, key=lambda x: x[2]):
                if ts > cur:
                    seq.components.append(f.create.Filler("sound", ts - cur))
                    cur = ts
                if ts < cur:
                    raise RuntimeError(f"overlap on physical track {name}: {ts} < {cur}")
                sc = master.create_source_clip(slot_id=slot_id, start=ss, length=length, media_kind="sound")
                seq.components.append(sc)
                cur = ts + length
            if cur < total_samples:
                seq.components.append(f.create.Filler("sound", total_samples - cur))
            return slot

        ptn = 1
        slots_report = []
        for t in tracks:
            jobs = [j for j in t["jobs"] if getattr(j, "channel_refs", None)]
            if not jobs:
                continue
            max_ch = min(len(j.channel_refs) for j in jobs)
            if max_ch <= 1:
                items = []
                for j in jobs:
                    master, sid = j.channel_refs[0]
                    ts = int(round(finite(j.clip.get("start")) * sr))
                    items.append((master, sid, ts, j.source_start_samples, j.used_samples))
                add_physical_track(t["name"], ptn, items)
                slots_report.append({"name": t["name"], "channels": 1, "clip_count": len(items), "slots": [t["name"]]})
                ptn += 1
            else:
                ch_names = [" L", " R"] if max_ch == 2 else [f" {i+1}" for i in range(max_ch)]
                phys_names = []
                for ch in range(max_ch):
                    items = []
                    for j in jobs:
                        if ch >= len(j.channel_refs):
                            continue
                        master, sid = j.channel_refs[ch]
                        ts = int(round(finite(j.clip.get("start")) * sr))
                        items.append((master, sid, ts, j.source_start_samples, j.used_samples))
                    pname = t["name"] + ch_names[ch]
                    add_physical_track(pname, ptn, items)
                    phys_names.append(pname)
                    ptn += 1
                slots_report.append({"name": t["name"], "channels": max_ch, "clip_count": len(jobs), "slots": phys_names})

    # Linked mode: drop the temporary stereo WAV after the two mono channel WAVs are referenced.
    for p in stale_files:
        try:
            os.remove(p)
        except OSError:
            pass
    return slots_report


# ---------------------------------------------------------------- main

def main():
    if len(sys.argv) < 3:
        print("usage: export_aaf.py <manifest.json> <result.json>", file=sys.stderr)
        return 2
    manifest_path, result_path = sys.argv[1], sys.argv[2]
    warnings = []
    result = {"status": "error"}
    tmp_work_dir = None
    try:
        with open(manifest_path, "r", encoding="utf-8") as fh:
            manifest = json.load(fh)
        # Manifest warnings are merged by the plugin; keep only helper warnings here.

        if manifest.get("error"):
            raise RuntimeError(manifest["error"])
        clips = manifest.get("clips") or []
        if not clips:
            raise RuntimeError("no audio clips in manifest")

        fps = finite(manifest.get("fps"), 25.0)
        if fps <= 1 or fps > 240:
            fps = 25.0
        handles_frames = int(manifest.get("handles_frames") or 0)
        if handles_frames < 0:
            handles_frames = 0
        handles_seconds = handles_frames / fps
        skip_silent = bool(manifest.get("skip_silent", True))
        embed_audio = bool(manifest.get("embed_audio", True))

        aaf_path = manifest.get("aaf_path") or ""
        audio_dir = manifest.get("audio_dir") or ""
        if not aaf_path or (not embed_audio and not audio_dir):
            raise RuntimeError("aaf_path (and audio_dir for non-embedded export) are not set")
        aaf_path = os.path.abspath(aaf_path)
        os.makedirs(os.path.dirname(aaf_path), exist_ok=True)
        if embed_audio:
            # Temp WAVs live next to the destination AAF (same volume) and are removed afterwards.
            tmp_work_dir = tempfile.mkdtemp(prefix=".exportaaf_", dir=os.path.dirname(aaf_path) or None)
            audio_dir = tmp_work_dir
        else:
            audio_dir = os.path.abspath(audio_dir)
            os.makedirs(audio_dir, exist_ok=True)

        print(f"Export AAF: {len(clips)} audio clips, handles={handles_frames} fr ({handles_seconds:.3f}s), "
              f"fps={fps}", flush=True)

        jobs = [RenderJob(c, "") for c in clips]

        # Probe all sources first (also gives channel count for track grouping),
        # then pre-assign logical tracks provisionally using stream channel count.
        probe_errors = []
        for j in jobs:
            c = j.clip
            probe = probe_source(c["source"])
            if probe["error"]:
                j.error = probe["error"]
                probe_errors.append((j, probe["error"]))
                continue
            st, err = choose_stream(probe, int(c.get("channel_index") or 0), int(c.get("leaf_count") or 1),
                                    warnings, c.get("name") or "clip")
            if st is None:
                j.error = err or "no audio stream"
                probe_errors.append((j, j.error))
                continue
            j.channels = st["channels"]
            j.stream = st
            # estimate used samples for track assignment
            dur = finite(c.get("duration"))
            j.used_samples = max(1, int(round(dur * SAMPLE_RATE)))

        valid_jobs = [j for j in jobs if not j.error]
        if not valid_jobs:
            raise RuntimeError("could not read any audio clip: " +
                               "; ".join(sorted({e for _, e in probe_errors})[:3]))

        # Estimate output size BEFORE rendering and refuse to fill the disk.
        est_bytes = 0
        for j in valid_jobs:
            c = j.clip
            pdur = probe_source(c["source"]).get("duration") or 0.0
            d = finite(c.get("duration"))
            src_in = finite(c.get("source_in"))
            hb = min(handles_seconds, max(0.0, src_in))
            ha = min(handles_seconds, max(0.0, pdur - (src_in + d)))
            rd = max(0.0, d + hb + ha)
            frames = int(rd * SAMPLE_RATE) + 16
            est_bytes += frames * max(1, j.channels) * (BIT_DEPTH // 8) + 1024
        try:
            free_bytes = shutil.disk_usage(os.path.dirname(aaf_path) or audio_dir).free
        except Exception:
            free_bytes = None
        need_bytes = est_bytes * (2 if embed_audio else 1)
        if free_bytes is not None and free_bytes < need_bytes * 1.05 + 100 * 1024 * 1024:
            raise RuntimeError(
                f"Not enough free disk space for export: need ~{need_bytes / 1e9:.1f} GB, "
                f"{free_bytes / 1e9:.1f} GB free. Choose another disk or shorten the timeline.")
        print(f"Estimated WAV output: {est_bytes / 1e9:.2f} GB"
              f"{' (embedded: temp WAV + AAF)' if embed_audio else ''}; free: "
              f"{(free_bytes / 1e9) if free_bytes is not None else -1:.1f} GB", flush=True)

        # Render to temporary names, skip silent clips (if enabled), then assign final tracks.
        ok_jobs, silent_count = release_jobs(valid_jobs, audio_dir, warnings, skip_silent, handles_seconds)
        for _, e in probe_errors:
            warnings.append(e)
        if not ok_jobs:
            if skip_silent and silent_count:
                raise RuntimeError(f"all {silent_count} clip(s) are silent (below {SILENCE_THRESHOLD_DB:.0f} dBFS) - nothing to export")
            raise RuntimeError("could not render any clip")
        if silent_count:
            warnings.append(f"Skipped {silent_count} silent clip(s) below {SILENCE_THRESHOLD_DB:.0f} dBFS.")

        tracks = assign_logical_tracks(ok_jobs)
        finalize_job_paths(tracks, audio_dir)
        if not tracks:
            raise RuntimeError("no tracks after render")

        slots_report = build_aaf(manifest, tracks, ok_jobs, aaf_path,
                                 embed_audio=embed_audio, work_dir=tmp_work_dir)

        # Safety: verify AAF readable
        try:
            import aaf2
            with aaf2.open(aaf_path, "r") as rf:
                mobs = [m for m in rf.content.mobs]
                if not mobs:
                    raise RuntimeError("AAF read-back has no mobs")
        except Exception as e:
            warnings.append(f"AAF read-back check failed: {e}")

        result = {
            "status": "ok",
            "aaf_path": aaf_path,
            "embedded": embed_audio,
            "tracks": slots_report,
            "clip_count": len(ok_jobs),
            "skipped_silent": silent_count,
            "skip_silent": skip_silent,
            "handles_frames": handles_frames,
            "handles_seconds": round(handles_seconds, 6),
            "estimated_bytes": int(est_bytes),
            "aaf_size_bytes": int(os.path.getsize(aaf_path)),
            "warnings": warnings,
        }
        if embed_audio:
            result["audio_dir"] = ""
        else:
            result["audio_dir"] = audio_dir
        print(f"done: {len(slots_report)} logical tracks, {len(ok_jobs)} clips -> {aaf_path}"
              f"{' (audio embedded)' if embed_audio else ''}", flush=True)
    except Exception as e:
        result = {"status": "error", "error": str(e), "warnings": warnings}
        print(f"ERROR: {e}", file=sys.stderr, flush=True)
    finally:
        if tmp_work_dir and os.path.isdir(tmp_work_dir):
            try:
                shutil.rmtree(tmp_work_dir)
                print(f"removed temp render dir {tmp_work_dir}", flush=True)
            except Exception as ce:
                print(f"WARN could not remove temp dir {tmp_work_dir}: {ce}", file=sys.stderr, flush=True)
    try:
        with open(result_path, "w", encoding="utf-8") as fh:
            json.dump(result, fh, ensure_ascii=False, indent=1)
    except Exception as e:
        print(f"cannot write result: {e}", file=sys.stderr, flush=True)
        return 1
    return 0 if result.get("status") == "ok" else 1


if __name__ == "__main__":
    sys.exit(main())
