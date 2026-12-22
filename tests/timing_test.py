#!/usr/bin/env python3
"""Check that spectrogram.lua puts audio where mpv actually plays it.

For each test file (same audio, different container layouts and start
offsets), this:

Sources include yt-dlp-style edl:// URLs and files over HTTP (served from
localhost; nothing touches the real network).

1. gets the ground truth from mpv itself: it plays from 2.3 s, writes
   the audio mpv plays to a WAV (ao=pcm), and finds where the 1 kHz bursts
   start and end on mpv's timeline (anchored by audio-pts, so it doesn't
   matter exactly where the seek lands);
2. has spectrogram.lua render around the bursts (via its test hook, headless)
   twice: zoomed out from the start of the file, and zoomed in deep into it,
   which exercises the seek path; then finds the bursts in each image, placed
   on the timeline the way the script places them on screen;
3. compares the burst centres.

Needs mpv and ffmpeg on PATH. Usage: tests/timing_test.py [--keep] [--only NAME]
"""
import argparse
import functools
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import wave

HERE = os.path.dirname(os.path.abspath(__file__))
# SPECTROGRAM_SCRIPT=... tests another copy (e.g. to check the test can fail)
SCRIPT = os.environ.get("SPECTROGRAM_SCRIPT") or os.path.join(os.path.dirname(HERE), "spectrogram.lua")
PROBE = os.path.join(HERE, "probe.lua")
GT_PROBE = os.path.join(HERE, "gt_probe.lua")

DURATION = 20
BURSTS = [(5.0, 5.5), (12.0, 12.2)]   # 1 kHz tone, in audio-stream seconds
TOLERANCE_MS = 6.0                    # about one column at the default zoom
# ground-truth playback starts about here. Not on a keyframe (one every 1 s):
# when the seek lands exactly on one, mpv hasn't decoded any audio while
# paused, and audio-pts stays unset
GT_START = 2.3

AUDIO = ("aevalsrc=exprs='0.004*(random(0)-0.5)+0.5*sin(2*PI*1000*t)*("
         + "+".join(f"between(t,{a},{b})" for a, b in BURSTS)
         + f")':s=48000:d={DURATION}")
VIDEO = f"testsrc2=s=320x240:r=24:d={DURATION}"
# keyframe every second: with x264's default ~10 s interval, mpv's seek in
# MPEG-TS lands on the next keyframe, far past the first burst
X264 = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "24"]

# name -> extra ffmpeg args placed around the inputs/outputs
VARIANTS = {
    "plain.mkv":       dict(v_in=[], a_in=[], out=[*X264, "-c:a", "flac"]),
    "aac.mp4":         dict(v_in=[], a_in=[], out=[*X264, "-c:a", "aac"]),
    "opus.mkv":        dict(v_in=[], a_in=[], out=[*X264, "-c:a", "libopus"]),
    "offset10.ts":     dict(v_in=[], a_in=[], out=[*X264, "-c:a", "aac",
                                                   "-output_ts_offset", "10"]),
    "audio-late.mkv":  dict(v_in=[], a_in=["-itsoffset", "0.5"], out=[*X264, "-c:a", "flac"]),
    "audio-early.mkv": dict(v_in=["-itsoffset", "0.5"], a_in=[], out=[*X264, "-c:a", "flac"]),
    "audio-only.flac": dict(v_in=None, a_in=[], out=["-c:a", "flac"]),
    # how mpv plays yt-dlp sources: an edl:// URL joining separate video and
    # audio streams (see make_edl). The video stream comes first, so the
    # script's "no audio here, try the next stream" fallback is exercised.
    "ytdl.edl":        dict(edl="plain"),
    "ytdl-tagged.edl": dict(edl="tagged"),
    "http.mkv":        dict(http="plain.mkv"),
    "ytdl-http.edl":   dict(edl="plain", http=True),
}

_server = None


class RangeHandler(http.server.SimpleHTTPRequestHandler):
    """Static files with HTTP Range support (real media servers have it, and
    mpv needs it to seek), and no request logging."""

    def log_message(self, *args):
        pass

    def send_head(self):
        rng = self.headers.get("Range")
        path = self.translate_path(self.path)
        if not rng or not os.path.isfile(path):
            return super().send_head()
        size = os.path.getsize(path)
        start, _, end = rng.replace("bytes=", "").partition("-")
        start = int(start or 0)
        end = min(int(end) if end else size - 1, size - 1)
        if start >= size:
            self.send_error(416)
            return None
        f = open(path, "rb")
        f.seek(start)
        self.send_response(206)
        self.send_header("Content-Type", self.guess_type(path))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.send_header("Content-Length", str(end - start + 1))
        self.end_headers()
        self._remaining = end - start + 1
        return f

    def copyfile(self, source, outputfile):
        remaining = getattr(self, "_remaining", None)
        if remaining is None:
            return super().copyfile(source, outputfile)
        try:
            while remaining > 0:
                chunk = source.read(min(65536, remaining))
                if not chunk:
                    break
                outputfile.write(chunk)
                remaining -= len(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass


def serve(tmp):
    """Serve tmp over HTTP on localhost (once); returns the base URL."""
    global _server
    if not _server:
        handler = functools.partial(RangeHandler, directory=tmp)
        _server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=_server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{_server.server_address[1]}"


def edl_escape(s):
    return f"%{len(s.encode())}%{s}"


def make_edl(tmp, style, over_http):
    """An edl:// URL shaped like mpv's ytdl hook builds them."""
    v = os.path.join(tmp, "edl-video.mkv")
    a = os.path.join(tmp, "edl-audio.webm")
    if not os.path.exists(v):
        r1 = run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", VIDEO, *X264, v])
        r2 = run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", AUDIO, "-c:a", "libopus", a])
        if r1.returncode or r2.returncode:
            raise RuntimeError(f"ffmpeg failed: {r1.stderr} {r2.stderr}")
    if over_http:
        base = serve(tmp)
        v, a = f"{base}/{os.path.basename(v)}", f"{base}/{os.path.basename(a)}"
    if style == "tagged":   # ytdl_hook with all_formats (adds length= to delay-loaded streams)
        streams = [f"!new_stream;!no_clip;!no_chapters;!delay_open,media_type=video,codec=h264;"
                   f"{edl_escape(v)},length={DURATION}",
                   f"!new_stream;!no_clip;!no_chapters;!delay_open,media_type=audio,codec=opus;"
                   f"{edl_escape(a)},length={DURATION}"]
    else:                   # default: one stream per requested format
        streams = [f"!new_stream;!no_clip;!no_chapters;{edl_escape(v)}",
                   f"!new_stream;!no_clip;!no_chapters;{edl_escape(a)}"]
    return "edl://" + ";".join(streams)


def run(args, **kw):
    return subprocess.run(args, capture_output=True, text=True, timeout=120, **kw)


def make_media(tmp, name, spec):
    if "edl" in spec:
        return make_edl(tmp, spec["edl"], spec.get("http", False))
    if "http" in spec:
        make_media(tmp, spec["http"], VARIANTS[spec["http"]])
        return f"{serve(tmp)}/{spec['http']}"
    path = os.path.join(tmp, name)
    args = ["ffmpeg", "-nostdin", "-v", "error", "-y"]
    if spec["v_in"] is not None:
        args += spec["v_in"] + ["-f", "lavfi", "-i", VIDEO]
    args += spec["a_in"] + ["-f", "lavfi", "-i", AUDIO]
    if spec["v_in"] is not None:
        args += ["-map", "0:v", "-map", "1:a"]
    args += spec["out"] + [path]
    r = run(args)
    if r.returncode != 0:
        raise RuntimeError(f"ffmpeg failed for {name}: {r.stderr.strip()}")
    return path


def runs_over(values, threshold, min_len):
    out, on = [], None
    for i, v in enumerate(list(values) + [float("-inf")]):
        if v > threshold and on is None:
            on = i
        elif v <= threshold and on is not None:
            if i - on >= min_len:
                out.append((on, i))
            on = None
    return out


def ground_truth(tmp, media):
    """Burst (start, end) times on mpv's timeline, from the audio mpv plays."""
    wav = os.path.join(tmp, f"gt-{abs(hash(media))}.wav")
    r = run(["mpv", "--no-config", "--quiet", "--msg-level=all=error,gt_probe=info",
             "--vo=null", "--ao=pcm", f"--ao-pcm-file={wav}",
             "--audio-format=s16", "--audio-channels=mono", "--audio-samplerate=48000",
             f"--script={GT_PROBE}", "--pause", f"--start={GT_START}", "--hr-seek=yes",
             f"--end={BURSTS[-1][1] + 2}", media])
    line = next((l for l in r.stdout.splitlines() if "AUDIO_PTS " in l), None)
    if r.returncode != 0 or not os.path.exists(wav) or not line or line.endswith("nil"):
        raise RuntimeError(f"mpv ground-truth run failed: {r.stdout.strip()} {r.stderr.strip()}")
    start = float(line.split("AUDIO_PTS ", 1)[1])
    with wave.open(wav) as w:
        rate = w.getframerate()
        raw = w.readframes(w.getnframes())
    samples = memoryview(raw).cast("h")
    block = rate // 1000                       # 1 ms blocks
    rms = []
    for i in range(0, len(samples) - block, block):
        chunk = samples[i:i + block]
        rms.append((sum(s * s for s in chunk) / block) ** 0.5)
    found = runs_over(rms, 0.1 * 32767 / 2 ** 0.5, 20)
    return [(start + a / 1000, start + b / 1000) for a, b in found]


def spectrogram_bursts(tmp, media, t, span, width=1920):
    """Burst (start, end) times as the strip would show them, and the time
    range the render covers."""
    out = os.path.join(tmp, f"tile-{abs(hash(media))}-{t}.bgra")
    r = run(["mpv", "--no-config", "--quiet", "--vo=null", "--ao=null", "--msg-level=all=error,probe=info",
             f"--script={SCRIPT}", f"--script={PROBE}",
             f"--script-opts=probe-t={t},probe-width={width},probe-out={out},spectrogram-span={span}",
             media])
    line = next((l for l in r.stdout.splitlines() + r.stderr.splitlines() if "RESULT " in l), None)
    if not line:
        raise RuntimeError(f"no result from spectrogram.lua: {r.stdout.strip()} {r.stderr.strip()}")
    tile = json.loads(line.split("RESULT ", 1)[1])
    if tile.get("error"):
        raise RuntimeError(f"spectrogram.lua: {tile['error']}")
    w, h = tile["w"], tile["h"]
    data = open(tile["file"], "rb").read()
    nyquist = tile["rate"] / 2
    row = round(h - 1000 / nyquist * h)
    # per column: brightest pixel within a few rows of 1 kHz
    col = []
    for x in range(w):
        best = 0
        for y in range(max(0, row - 3), min(h, row + 4)):
            p = (y * w + x) * 4
            best = max(best, data[p] + data[p + 1] + data[p + 2])
        col.append(best)
    s = sorted(col)
    threshold = (s[-1] + s[len(s) // 2]) / 2
    per_col = tile["spb"] / tile["rate"]       # seconds per column
    covered = (tile["t0"], tile["t0"] + w * per_col)
    return [(tile["t0"] + a * per_col, tile["t0"] + b * per_col)
            for a, b in runs_over(col, threshold, 3)], covered


# (playback time to render around, seconds visible): zoomed out from the start
# of the file, and zoomed in deep into it (so ffmpeg has to seek)
RENDERS = [(8.0, 10), (12.1, 2)]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--keep", action="store_true", help="keep the temp directory")
    ap.add_argument("--only", help="run only this variant")
    args = ap.parse_args()
    for tool in ("mpv", "ffmpeg"):
        if not shutil.which(tool):
            sys.exit(f"{tool} not found on PATH")

    tmp = tempfile.mkdtemp(prefix="spectrogram-test-")
    failures = 0
    try:
        for name, spec in VARIANTS.items():
            if args.only and name != args.only:
                continue
            try:
                media = make_media(tmp, name, spec)
                truth = ground_truth(tmp, media)
                if len(truth) != len(BURSTS):
                    raise RuntimeError(f"expected {len(BURSTS)} bursts in mpv's playback, got {truth}")
                for t, span in RENDERS:
                    seen, (c0, c1) = spectrogram_bursts(tmp, media, t, span)
                    expect = [b for b in truth if b[0] >= c0 and b[1] <= c1]
                    label = f"{name} @{t:g}s/{span:g}s"
                    if len(seen) != len(expect) or not expect:
                        failures += 1
                        print(f"FAIL {label:28} render covers {c0:.2f}-{c1:.2f}s; mpv played {expect}, "
                              f"spectrogram shows {seen}")
                        continue
                    errs = [((sa + sb) / 2 - (ta + tb) / 2) * 1000 for (ta, tb), (sa, sb) in zip(expect, seen)]
                    ok = all(abs(e) <= TOLERANCE_MS for e in errs)
                    failures += not ok
                    where = ", ".join(f"{(ta + tb) / 2:.3f}s" for ta, tb in expect)
                    print(f"{'ok  ' if ok else 'FAIL'} {label:28} bursts at {where} (mpv); spectrogram off by "
                          + ", ".join(f"{e:+.1f} ms" for e in errs))
            except RuntimeError as e:
                failures += 1
                print(f"FAIL {name:28} {e}")
    finally:
        if args.keep:
            print("kept", tmp)
        else:
            shutil.rmtree(tmp, ignore_errors=True)
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
