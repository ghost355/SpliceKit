#!/usr/bin/env python3
"""Archive / consolidate an FCPXML timeline.

Reads an FCPXML exported from FCP, builds a portable copy:
  * every ordinary clip is transcoded (ProRes Proxy/422/422 HQ or H.264) from
    its original source, with handles (frames) on both sides;
  * alpha sources, stills, Titles/GFX and roles are copied whole;
  * clips adjacent to transitions get transition-duration/2 extra on that side
    plus the configured handles;
  * FCPXML is rewritten to point at the new Media/ files, with start/duration
    adjusted for the handles; transitions/effects/retimes are kept.
Usage: archive_consolidate.py --input in.fcpxml --outdir OUT --handles 25 \
         --video prores422proxy|prores422|prores422hq|h264 --audio aac|pcm \
         --result result.json
"""
import argparse, json, os, re, shutil, subprocess, sys, urllib.parse
import xml.etree.ElementTree as ET
from fractions import Fraction

FFMPEG = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
FFPROBE = shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"
IMAGE_CODECS = {"png", "mjpeg", "jpeg", "jpegls", "bmp", "tiff", "tif", "webp", "gif", "ppm", "pgm", "pbm", "pam", "dpx", "exr", "tga", "psd"}
COPY_ROLE_HINTS = ("title", "titles", "gfx", "graphic", "graphics")


def parse_time(s):
    if s is None:
        return Fraction(0)
    s = str(s).strip()
    if not s:
        return Fraction(0)
    if s.endswith("s"):
        s = s[:-1]
    try:
        return Fraction(s)
    except Exception:
        return Fraction(str(float(s))).limit_denominator(1000000)


def fmt_time(fr):
    fr = Fraction(fr).limit_denominator(1000000)
    if fr.denominator == 1:
        return f"{fr.numerator}s"
    return f"{fr.numerator}/{fr.denominator}s"


def url_to_path(url):
    if not url:
        return None
    if url.startswith("file://"):
        return urllib.parse.unquote(url[7:])
    return urllib.parse.unquote(url)


def sanitize(name, fallback="Media"):
    name = re.sub(r'[\\/:*?"<>|]+', "_", name or "")
    name = name.strip()
    return name or fallback


def unique_path(directory, filename):
    base, ext = os.path.splitext(filename)
    cand = os.path.join(directory, filename)
    n = 2
    while os.path.exists(cand):
        cand = os.path.join(directory, f"{base}_{n}{ext}")
        n += 1
    return cand


def probe(path):
    try:
        r = subprocess.run([FFPROBE, "-v", "error", "-show_format", "-show_streams", "-of", "json", path], capture_output=True, text=True, timeout=60)
        if r.returncode != 0:
            return None
        return json.loads(r.stdout or "{}")
    except Exception:
        return None


def has_alpha(info):
    for s in (info or {}).get("streams", []):
        if s.get("codec_type") != "video":
            continue
        pf = (s.get("pix_fmt") or "").lower()
        if any(x in pf for x in ("rgba", "bgra", "argb", "abgr", "yuva", "gbrap", "ya8", "ya16", "pal8")):
            return True
        if pf.startswith("ya") or pf.startswith("yuva"):
            return True
        if s.get("codec_name") in IMAGE_CODECS:
            return True
    return False


def is_still(info):
    for s in (info or {}).get("streams", []):
        if s.get("codec_type") == "video" and (s.get("codec_name") or "").lower() in IMAGE_CODECS:
            return True
    return False


def source_info(path):
    info = probe(path) or {}
    streams = info.get("streams", []) or []
    videos = [s for s in streams if s.get("codec_type") == "video"]
    audios = [s for s in streams if s.get("codec_type") == "audio"]
    dur = None
    try:
        dur = Fraction(str(info.get("format", {}).get("duration"))).limit_denominator(10000000)
    except Exception:
        dur = None
    return {"info": info, "videos": videos, "audios": audios, "duration": dur,
            "alpha": has_alpha(info), "still": is_still(info),
            "interlaced": any((s.get("field_order") or "").lower() not in ("", "progressive", "unknown") for s in videos)}


def run_ffmpeg(args, log):
    cmd = [FFMPEG, "-nostdin", "-y", "-hide_banner", "-loglevel", "error"] + args
    log.append("ffmpeg " + " ".join(cmd[5:]))
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout or "").strip()[-1200:] or f"ffmpeg exit {r.returncode}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--input", required=True)
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--handles", type=int, default=25)
    ap.add_argument("--video", default="prores422", choices=["prores422proxy", "prores422", "prores422hq", "h264"])
    ap.add_argument("--audio", default="aac", choices=["aac", "pcm"])
    ap.add_argument("--result", required=True)
    a = ap.parse_args()
    log = []
    warnings = []
    errors = []
    result = {"status": "error", "output_dir": a.outdir, "fcpxml": "", "copied": [], "transcoded": [], "warnings": warnings, "errors": errors}

    def write_result(status=None):
        if status:
            result["status"] = status
        try:
            with open(a.result, "w", encoding="utf-8") as f:
                json.dump(result, f, ensure_ascii=False)
        except Exception:
            pass

    try:
        os.makedirs(a.outdir, exist_ok=True)
        media_dir = os.path.join(a.outdir, "Media")
        os.makedirs(media_dir, exist_ok=True)
        tree = ET.parse(a.input)
        root = tree.getroot()
        resources = root.find("resources")
        if resources is None:
            raise RuntimeError("FCPXML has no <resources>")
        parent_map = {c: p for p in root.iter() for c in p}

        def ancestors(e):
            while e in parent_map:
                e = parent_map[e]
                yield e

        # timeline frame duration / handles
        formats = {}
        for f in resources.findall("format"):
            formats[f.get("id")] = f
        seq = root.find(".//sequence")
        fd = Fraction(1, 25)
        if seq is not None:
            fmt = formats.get(seq.get("format"))
            if fmt is not None and fmt.get("frameDuration"):
                try:
                    fd = parse_time(fmt.get("frameDuration"))
                except Exception:
                    fd = Fraction(1, 25)
        if fd <= 0:
            fd = Fraction(1, 25)
        handles_sec = fd * max(0, int(a.handles))

        # project/sequence name
        proj = root.find(".//project")
        base_name = sanitize((proj.get("name") if proj is not None else None) or (seq.get("name") if seq is not None else None) or "Timeline")
        fcpxml_path = os.path.join(a.outdir, base_name + ".fcpxml")

        assets = {e.get("id"): e for e in resources.findall("asset") if e.get("id")}
        asset_paths = {}
        asset_srcs = {}
        infos = {}
        copy_assets = {}
        roles_by_asset = {aid: set() for aid in assets}

        # collect roles referencing each asset
        for el in root.iter():
            ref = el.get("ref")
            if ref in roles_by_asset:
                for k, v in el.attrib.items():
                    if "role" in k.lower() and v:
                        roles_by_asset[ref].add(v.lower())
        # source paths / copy decisions
        for aid, asset in assets.items():
            mr = asset.find("media-rep")
            if mr is None:
                continue
            src = url_to_path(mr.get("src"))
            if not src or not os.path.exists(src):
                warnings.append(f"Asset {aid} ({asset.get('name')}) source not found: {src or '?'}")
                continue
            asset_srcs[aid] = src
            if src not in asset_paths:
                info = source_info(src)
                asset_paths[src] = info
                infos[src] = info
            info = asset_paths[src]
            roles = roles_by_asset.get(aid, set())
            role_copy = any(any(h in r for h in COPY_ROLE_HINTS) for r in roles)
            path_copy = any(x in src.lower() for x in ("/gfx/", "/graphics/", "/titles/"))
            copy_assets[aid] = bool(info["alpha"] or info["still"] or role_copy or path_copy or (not info["videos"] and not info["audios"]))

        def is_audio_asset(aid):
            info = asset_paths.get(asset_srcs.get(aid, ""), {})
            return len(info.get("videos", [])) == 0 and len(info.get("audios", [])) > 0

        def source_duration(aid):
            info = asset_paths.get(asset_srcs.get(aid, ""), {})
            return info.get("duration")

        # transitions: half transition duration extra on each adjacent side
        extras = {}
        for tr in root.iter("transition"):
            par = parent_map.get(tr)
            if par is None:
                continue
            try:
                children = list(par)
                idx = children.index(tr)
                half = parse_time(tr.get("duration")) / 2
                prev = next((c for c in reversed(children[:idx]) if c.tag in ("asset-clip", "clip", "ref-clip", "sync-clip", "video")), None)
                nxt = next((c for c in children[idx + 1:] if c.tag in ("asset-clip", "clip", "ref-clip", "sync-clip", "video")), None)
                if prev is not None:
                    extras.setdefault(prev, [Fraction(0), Fraction(0)])[1] += half
                if nxt is not None:
                    extras.setdefault(nxt, [Fraction(0), Fraction(0)])[0] += half
            except Exception as e:
                warnings.append(f"Transition parse warning: {e}")

        # copy assets whole
        copy_map = {}
        copied_srcs = {}
        for aid, src in asset_srcs.items():
            if not copy_assets.get(aid):
                continue
            if src in copied_srcs:
                copy_map[aid] = copied_srcs[src]
                continue
            base = sanitize(os.path.basename(src), "Copied")
            dst = unique_path(media_dir, base)
            try:
                shutil.copy2(src, dst)
                copied_srcs[src] = dst
                copy_map[aid] = dst
                result["copied"].append(os.path.basename(dst))
            except Exception as e:
                errors.append(f"Copy failed {src}: {e}")

        # update copied assets media-rep
        for aid, dst in copy_map.items():
            asset = assets.get(aid)
            if asset is None:
                continue
            mr = asset.find("media-rep")
            if mr is not None:
                mr.set("src", "file://" + urllib.parse.quote(dst))
                for bm in list(mr.findall("bookmark")):
                    mr.remove(bm)

        new_id_counter = [1000]

        def make_asset(old_asset, dst_path, dur_fr, new_uid=None):
            aid = f"r{new_id_counter[0]}"
            new_id_counter[0] += 1
            el = ET.Element("asset", dict(old_asset.attrib))
            el.set("id", aid)
            el.set("start", "0s")
            el.set("duration", fmt_time(dur_fr))
            if new_uid:
                el.set("uid", new_uid)
            # copy non-media children? only media-rep is needed
            mr = ET.SubElement(el, "media-rep")
            mr.set("kind", "original-media")
            if new_uid:
                mr.set("sig", new_uid)
            mr.set("src", "file://" + urllib.parse.quote(dst_path))
            resources.append(el)
            return aid

        import hashlib, time

        def transcode(aid, start_fr, end_fr, tag):
            """Transcode range [start,end] seconds from source asset aid. Returns new asset id or None."""
            src = asset_srcs.get(aid)
            if not src:
                return None
            info = asset_paths.get(src, {})
            vinfo = info.get("videos", [])
            ainfo = info.get("audios", [])
            audio_only = (len(vinfo) == 0)
            seg = end_fr - start_fr
            if seg <= 0:
                return None
            ext = "mov" if (venfo := len(vinfo)) else ("wav" if (a.audio == "pcm" and len(ainfo) <= 1) else ("m4a" if a.audio == "aac" and len(ainfo) <= 1 else "mov"))
            stem = sanitize(os.path.splitext(os.path.basename(src))[0], "clip")
            dst = unique_path(media_dir, f"{stem}_{tag}.{ext}")
            args = ["-ss", f"{float(start_fr):.6f}", "-i", src, "-t", f"{float(seg):.6f}"]
            if audio_only:
                args += ["-vn", "-map", "0:a?"]
                if a.audio == "pcm":
                    args += ["-c:a", "pcm_s24le"]
                else:
                    args += ["-c:a", "aac", "-b:a", "320k"]
            else:
                args += ["-map", "0:v:0", "-map", "0:a?"]
                if a.video == "h264":
                    args += ["-c:v", "libx264", "-preset", "medium", "-crf", "18", "-pix_fmt", "yuv420p",
                             "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2"]
                    if info.get("interlaced"):
                        args += ["-flags", "+ilme+ildct", "-x264opts", "tff=1"]
                else:
                    prof = {"prores422proxy": "0", "prores422": "2", "prores422hq": "3"}[a.video]
                    args += ["-c:v", "prores_ks", "-profile:v", prof, "-pix_fmt", "yuv422p10le", "-vendor", "apl0"]
                if a.audio == "pcm":
                    args += ["-c:a", "pcm_s24le"]
                else:
                    args += ["-c:a", "aac", "-b:a", "320k"]
            args += ["-movflags", "+faststart"] if ext == "mov" else []
            args += [dst]
            try:
                run_ffmpeg(args, log)
            except Exception as e:
                errors.append(f"Transcode failed {os.path.basename(src)} ({tag}): {e}")
                return None
            # replace old asset with a new one for this range
            old_asset = assets.get(aid)
            uid = hashlib.md5((dst + str(time.time())).encode()).hexdigest().upper()
            new_aid = make_asset(old_asset, dst, seg, uid)
            result["transcoded"].append({"source": os.path.basename(src), "file": os.path.basename(dst), "asset": new_aid, "in": float(start_fr), "duration": float(seg)})
            return new_aid

        def process_asset_clip(el, aid, tag):
            src = asset_srcs.get(aid)
            if not src or copy_assets.get(aid):
                return
            asset = assets.get(aid)
            if asset is None:
                return
            try:
                asset_start = parse_time(asset.get("start"))
                eff_start = parse_time(el.get("start")) if el.get("start") is not None else asset_start
                dur = parse_time(el.get("duration"))
                src_off = eff_start - asset_start
                sdur = source_duration(aid)
                ex = extras.get(el, [Fraction(0), Fraction(0)])
                left = handles_sec + ex[0]
                right = handles_sec + ex[1]
                start_seg = src_off - left
                if start_seg < 0:
                    start_seg = Fraction(0)
                end_seg = src_off + dur + right
                if sdur is not None and end_seg > sdur:
                    end_seg = sdur
                if end_seg <= start_seg:
                    errors.append(f"Empty source range for {el.get('name') or aid}")
                    return
                new_aid = transcode(aid, start_seg, end_seg, tag)
                if not new_aid:
                    return
                el.set("ref", new_aid)
                el.set("start", fmt_time(src_off - start_seg))
            except Exception as e:
                errors.append(f"Asset-clip rewrite failed ({el.get('name') or aid}): {e}")

        tag = 0
        for el in list(root.iter("asset-clip")):
            aid = el.get("ref")
            if aid not in assets:
                continue
            # retimed inner structures may contain asset-clip inside clip/timeMap; process normally only if direct
            tag += 1
            process_asset_clip(el, aid, tag)

        # retimed <clip> with timeMap: nested inner clip + <video ref=...>
        for video in list(root.iter("video")):
            aid = video.get("ref")
            if aid not in assets or aid not in asset_srcs or copy_assets.get(aid):
                continue
            # find nearest ancestor clip with start/duration
            par = parent_map.get(video)
            inner = par if par is not None and par.tag == "clip" else None
            outer = next((x for x in ancestors(video) if x.tag == "clip" and x.find("timeMap") is not None), None)
            if inner is None:
                continue
            asset = assets.get(aid)
            try:
                asset_start = parse_time(asset.get("start"))
                eff_start = parse_time(inner.get("start")) if inner.get("start") is not None else asset_start
                dur = parse_time(inner.get("duration"))
                src_off = eff_start - asset_start
                sdur = source_duration(aid)
                ex = extras.get(outer, [Fraction(0), Fraction(0)])
                start_seg = max(Fraction(0), src_off - handles_sec - ex[0])
                end_seg = src_off + dur + handles_sec + ex[1]
                if sdur is not None and end_seg > sdur:
                    end_seg = sdur
                if end_seg <= start_seg:
                    continue
                tag += 1
                new_aid = transcode(aid, start_seg, end_seg, tag)
                if not new_aid:
                    continue
                video.set("ref", new_aid)
                video.set("offset", "0s")
                video.set("duration", fmt_time(end_seg - start_seg))
                inner.set("start", fmt_time(src_off - start_seg))
            except Exception as e:
                errors.append(f"Retime rewrite failed ({aid}): {e}")

        # remove unreferenced original asset resources
        used = set()
        for el in root.iter():
            r = el.get("ref")
            if r:
                used.add(r)
        for aid, asset in list(assets.items()):
            if aid not in used:
                try:
                    resources.remove(asset)
                except Exception:
                    pass

        # write XML
        xml = ET.tostring(root, encoding="unicode")
        with open(fcpxml_path, "w", encoding="utf-8") as f:
            f.write('<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE fcpxml>\n\n')
            f.write(xml)
        result["fcpxml"] = fcpxml_path
        result["result"] = "ok" if not errors else "partial"
        result["log_tail"] = log[-20:]
        write_result("ok" if not errors else "partial")
    except Exception as e:
        errors.append(str(e))
        write_result("error")


if __name__ == "__main__":
    main()
