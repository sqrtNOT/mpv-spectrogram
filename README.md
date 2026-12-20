# mpv_spectrogram

A scrolling spectrogram of the current audio track, drawn as a strip across the
mpv window, for timing subtitles and picking clip points by eye: the audio view
from a subtitle editor like Aegisub, inside mpv.

The playhead sits in the middle of the strip, with the time ruler beside it. On
the strip you'll see:

- the current subtitle line's start and end (yellow)
- the clip range from [mpv-webm](https://github.com/ekisu/mpv-webm) (green start, red end)

## Install

Needs mpv 0.37+ and `ffmpeg` on your `PATH`. Put (or symlink) `spectrogram.lua`
into `~/.config/mpv/scripts/`.

## Use

| Key / mouse | Action |
|---|---|
| `a` | show / hide the strip |
| `Ctrl+1` | set the clip start to the playhead |
| `Ctrl+2` | set the clip end to the playhead |
| `Ctrl+3` | set the clip to the subtitle line on screen |
| click on the strip | seek there |
| drag on the strip | scrub (grab-and-pan) |
| mouse wheel on the strip | zoom in / out |

Rebind in `input.conf` with `script-binding spectrogram/<name>`, where `<name>`
is one of `toggle`, `clip-start`, `clip-end`, `clip-sub`, `zoom-in` or
`zoom-out`. The zoom keys have no default key.

The clip keys set the start and end in webm.lua (`W`), so the encode picks them
up directly. They rely on webm.lua's `mpv-webm-set-range` and
`mpv-webm-get-state` script messages. Those exist in current upstream builds
but aren't documented API yet.

## Options

Put any of these in `~/.config/mpv/script-opts/spectrogram.conf`:

```
position=top        # top or bottom
height=200          # strip height in pixels
span=10             # seconds visible across the window
max_freq=8000       # top of the frequency axis (Hz)
color=intensity     # ffmpeg showspectrumpic palette: intensity, magma, viridis, fire, ...
scale=log           # amplitude scale: lin, sqrt, cbrt, log, 4thrt, 5thrt
fscale=lin          # frequency scale: lin or log
gain=1
opacity=0.85
prefetch=4          # screens of audio rendered per ffmpeg run
overlay_id=47       # first of 6 overlay-add ids used
```

## How it works

ffmpeg's `showspectrumpic` renders a few screens' worth of audio around the
playhead into a raw image in `/dev/shm`, and mpv's `overlay-add` shows the
visible slice of it. Scrolling just changes which slice is shown. ffmpeg runs
again, in the background, only when the playhead nears the edge of what's been
rendered, or when the zoom, window size or audio track changes. Each render
takes about 0.2–0.4 s.

Timing accuracy matters for this, so three details are handled:

- **Placement by timestamp.** Audio is lined up on mpv's own timeline: the
  file's timestamps minus mpv's `demuxer-start-time`. This holds for files that
  don't start at 0, audio that starts before or after the video, gaps, and
  codec start-up delay (Opus, AAC).
- **Exact column width.** `showspectrumpic` gives each column a whole number of
  samples. The render length is chosen to be an exact multiple of that, so the
  image doesn't drift against the clock.
- **Window centring.** Each column is placed at the centre of its FFT window.

## Tests

`tests/timing_test.py` checks that the strip shows audio where mpv actually
plays it. It builds files with 1 kHz bursts in several layouts:

- MKV, MP4/AAC and Opus
- MPEG-TS with a +10 s start offset
- audio starting 0.5 s before or after the video
- audio-only FLAC

For each file it takes mpv's own playback as the ground truth (mpv writes the
audio it plays to a WAV, anchored by `audio-pts`). It then renders the
spectrogram headless, zoomed out and zoomed in deep into the file, and compares
where the bursts land. Every case is currently within 3.4 ms at the default
zoom (under one pixel) and within 0.6 ms zoomed in.

```
tests/timing_test.py           # needs mpv and ffmpeg; takes about a minute
tests/timing_test.py --only offset10.ts --keep
```

## Not supported yet

- ytdl/EDL sources: streams that mpv assembles itself
- network streams: these work, but each render re-fetches the audio
