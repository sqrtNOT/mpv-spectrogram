#!/usr/bin/env python3
"""Check that spectrogram.lua draws subtitle lines where mpv shows them.

For each case (external SRT/ASS/WebVTT, embedded SRT/ASS/mov_text, a file
that doesn't start at 0, sub-delay and sub-speed), this asks spectrogram.lua
for every line of the selected subtitle track in playback time, then steps
through the file in mpv and records which line mpv actually shows at each
point. It checks that:

1. every line mpv shows is in the script's list, and
2. at every sampled point, the script's lines agree with mpv about whether a
   line is on screen (so the displayed times are right, delay and speed
   included, without assuming how mpv applies them).

Needs mpv and ffmpeg on PATH. Usage: tests/subs_test.py [--keep] [--only NAME]
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
# SPECTROGRAM_SCRIPT=... tests another copy (e.g. to check the test can fail)
SCRIPT = os.environ.get("SPECTROGRAM_SCRIPT") or os.path.join(os.path.dirname(HERE), "spectrogram.lua")
PROBE = os.path.join(HERE, "subs_probe.lua")

DURATION = 12
FRAME = 1 / 24
EPS = 0.002

# includes two overlapping lines (3 and 4), like a sign over dialogue
SRT = """1
00:00:01,000 --> 00:00:02,500
One

2
00:00:03,250 --> 00:00:04,000
Two

3
00:00:06,125 --> 00:00:08,875
Three

4
00:00:06,500 --> 00:00:07,500
Sign
"""
VTT = "WEBVTT\n\n" + "\n".join(
    l.replace(",", ".") for l in SRT.splitlines() if not l.isdigit())

X264 = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "24"]
AV = ["-f", "lavfi", "-i", f"testsrc2=s=320x240:r=24:d={DURATION}",
      "-f", "lavfi", "-i", f"sine=d={DURATION}"]


def ffmpeg(*args):
    r = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip())


def build(tmp):
    j = lambda n: os.path.join(tmp, n)
    with open(j("s.srt"), "w") as f:
        f.write(SRT)
    ffmpeg("-i", j("s.srt"), j("s.ass"))
    ffmpeg(*AV, *X264, "-c:a", "flac", j("plain.mkv"))
    ffmpeg(*AV, "-i", j("s.srt"), "-map", "0", "-map", "1", "-map", "2", *X264, "-c:a", "flac",
           "-c:s", "srt", j("emb.mkv"))
    ffmpeg(*AV, "-i", j("s.srt"), "-map", "0", "-map", "1", "-map", "2", *X264, "-c:a", "flac",
           "-c:s", "ass", "-output_ts_offset", "10", j("emb-ass-off10.mkv"))
    ffmpeg(*AV, "-i", j("s.srt"), "-map", "0", "-map", "1", "-map", "2", *X264, "-c:a", "aac",
           "-c:s", "mov_text", j("emb.mp4"))
    ffmpeg(*AV, *X264, "-c:a", "aac", "-output_ts_offset", "10", j("off10.ts"))
    return {
        "external srt":               [j("plain.mkv"), f"--sub-file={j('s.srt')}"],
        "external srt, delay+speed":  [j("plain.mkv"), f"--sub-file={j('s.srt')}",
                                       "--sub-delay=0.5", "--sub-speed=1.25"],
        "embedded srt":               [j("emb.mkv"), "--sid=1"],
        "embedded ass, start +10s":   [j("emb-ass-off10.mkv"), "--sid=1", "--sub-delay=-0.3"],
        "embedded mov_text (mp4)":    [j("emb.mp4"), "--sid=1"],
        "external ass on MPEG-TS":    [j("off10.ts"), f"--sub-file={j('s.ass')}"],
        "external vtt in memory://":  [j("plain.mkv"), f"--sub-file=memory://{VTT}"],
    }


def check(args):
    r = subprocess.run(["mpv", "--no-config", "--quiet", "--vo=null", "--ao=null", "--hr-seek=yes",
                        "--msg-level=all=error,subs_probe=info",
                        f"--script={SCRIPT}", f"--script={PROBE}",
                        f"--script-opts=subs_probe-until_t={DURATION - 0.2}", *args],
                       capture_output=True, text=True, timeout=300)
    line = next((l for l in r.stdout.splitlines() if "RESULT " in l), None)
    if not line:
        return False, f"no result: {r.stdout.strip()} {r.stderr.strip()}"
    res = json.loads(line.split("RESULT ", 1)[1])
    script = res["script"] or {}
    if script.get("error"):
        return False, f"spectrogram.lua: {script['error']}"
    lines = [tuple(l) for l in script.get("lines") or []]
    samples = [s for s in res["samples"] if s.get("t") is not None]
    if not lines:
        return False, "script found no subtitle lines"

    problems = []
    shown = [s for s in samples if s.get("s") is not None]
    # 2a. wherever mpv shows a line, one of the script's lines covers that time
    for s in shown:
        if not any(a - EPS <= s["t"] < b + EPS for a, b in lines):
            problems.append(f"mpv shows a line at {s['t']:.3f}s; script has none there")
    # 2b. wherever mpv shows nothing, no script line covers that time
    for s in samples:
        if s.get("s") is None and any(a + EPS < s["t"] < b - EPS for a, b in lines):
            problems.append(f"script has a line at {s['t']:.3f}s; mpv shows none")
    # 1. every distinct line mpv showed is in the script's list (matched by
    #    which script lines cover the times mpv showed it at)
    distinct = {(s["s"], s["e"]) for s in shown}
    covered = set()
    for s in shown:
        for a, b in lines:
            if a - EPS <= s["t"] < b + EPS:
                covered.add((a, b))
    in_file = [l for l in lines if l[0] < DURATION - 0.2]
    if len(covered) < len(distinct) or len(in_file) < len(distinct):
        problems.append(f"mpv showed {len(distinct)} distinct lines; script lines matched: {len(covered)}")
    if problems:
        return False, "; ".join(problems[:4]) + (f" (+{len(problems) - 4} more)" if len(problems) > 4 else "")
    return True, f"{len(in_file)} lines, {len(samples)} points checked"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--only")
    a = ap.parse_args()
    tmp = tempfile.mkdtemp(prefix="spectrogram-subs-")
    failures = 0
    try:
        for name, args in build(tmp).items():
            if a.only and a.only != name:
                continue
            ok, detail = check(args)
            failures += not ok
            print(f"{'ok  ' if ok else 'FAIL'} {name:28} {detail}")
    finally:
        if a.keep:
            print("kept", tmp)
        else:
            shutil.rmtree(tmp, ignore_errors=True)
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
