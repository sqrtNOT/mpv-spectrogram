-- spectrogram.lua — a scrolling audio spectrogram strip for mpv, for timing
-- subtitles and picking clip points by eye (like the audio view in Aegisub).
--
-- How it works: ffmpeg's showspectrumpic renders a few screens' worth of the
-- current audio track around the playhead into a raw BGRA file, and mpv's
-- overlay-add shows the visible slice of it. Scrolling only moves which slice
-- is shown; ffmpeg runs again only when the playhead nears the edge of what
-- has been rendered, or when the zoom, window size or audio track changes.
--
-- Default keys (rebind in input.conf with `script-binding spectrogram/<name>`):
--   a        toggle            show / hide the strip
--   Ctrl+1   clip-start        set the clip start (webm.lua) to the playhead
--   Ctrl+2   clip-end          set the clip end (webm.lua) to the playhead
--   Ctrl+3   clip-sub          set the clip to the subtitle line on screen
--   Ctrl+4   clip-loop         loop the clip range (mpv's A-B loop); again to stop
--            zoom-in/zoom-out  (no default key)
-- With the mouse over the strip: click to seek there, drag to scrub,
-- wheel to zoom.
--
-- Options go in script-opts/spectrogram.conf; see the table below.

local mp = require "mp"
local msg = require "mp.msg"
local utils = require "mp.utils"

local o = {
    position = "top",       -- top or bottom of the window
    height = 200,           -- strip height in screen pixels
    margin = 0,             -- gap between the strip and the window edge
    span = 10,              -- seconds visible across the window
    min_span = 1,
    max_span = 300,
    zoom_step = 1.25,       -- span factor per wheel notch / zoom key
    prefetch = 4,           -- render this many screens' worth per ffmpeg run
    max_freq = 8000,        -- top of the frequency axis in Hz
    color = "intensity",    -- showspectrumpic color: intensity, magma, viridis, fire, ...
    scale = "log",          -- amplitude scale: lin, sqrt, cbrt, log, 4thrt, 5thrt
    fscale = "lin",         -- frequency scale: lin or log
    gain = 1,
    opacity = 0.85,         -- strip opacity, 0..1
    ffmpeg = "ffmpeg",
    overlay_id = 47,        -- first of 6 overlay-add ids used (0..63); change if another script uses them
}

local RULER = 20            -- height of the time ruler beside the strip

local tile = nil            -- last finished render, see start_render
local render_error = nil    -- {key, text}: don't retry a failing source until it changes
local refresh               -- defined below
local apply_loop            -- defined below

require("mp.options").read_options(o, "spectrogram", function()
    tile = nil
    render_error = nil
    refresh()
end)

local visible = false
local osd_w, osd_h = 0, 0
local job = nil             -- render in flight
local next_file = 1
local clip = { s = nil, e = nil }   -- clip range as webm.lua last reported it
local webm_seen = false
local looping = false       -- Ctrl+4: mpv's A-B loop follows the clip range
local subs = { key = nil, lines = {}, lanes = 1, loading = false, note = nil }
local drag = nil
local mouse_bound = false

local ass = mp.create_osd_overlay("ass-events")

local function tmpdir()
    local shm = utils.file_info("/dev/shm")
    if shm and shm.is_dir then return "/dev/shm" end
    return os.getenv("TMPDIR") or "/tmp"
end
local base = utils.join_path(tmpdir(), "mpv-spectrogram-" .. utils.getpid())
local files = { base .. "-0.bgra", base .. "-1.bgra" }

local function num(x) return string.format("%.6f", x) end

local function fmt_time(t, step)
    if not t then return "--" end
    local sign = t < 0 and "-" or ""
    t = math.abs(t)
    local m = math.floor(t / 60)
    local s = t - m * 60
    if step and step >= 1 then return string.format("%s%d:%02d", sign, m, math.floor(s + 0.5)) end
    return string.format("%s%d:%06.3f", sign, m, s)
end

-- Geometry ---------------------------------------------------------------

local function strip_y()
    if o.position == "bottom" then return osd_h - o.height - o.margin end
    return o.margin
end

local function ruler_y()
    if o.position == "bottom" then return strip_y() - RULER end
    return strip_y() + o.height
end

local function pps() return osd_w / o.span end   -- screen pixels per second

local function view(t)
    return t - o.span / 2, t + o.span / 2
end

local function in_strip(x, y)
    local y0 = math.min(strip_y(), ruler_y())
    return visible and x >= 0 and x < osd_w and y >= y0 and y < y0 + o.height + RULER
end

-- Source -------------------------------------------------------------------

local function is_network(path)
    return path:find("^%a[%w+.-]*://") ~= nil and not path:find("^file://")
end

-- Parse an edl:// URL into streams: { {headers = {name = params}, segments =
-- {{file = ..., params = {...}}}} }. Fields are comma-separated, entries end
-- at ';' or newline, and any value can be length-prefixed as %len%text
-- (which is how URLs are embedded). See mpv's DOCS/edl-mpv.rst.
local function parse_edl(s)
    local pos, n = 1, #s
    local streams = { { headers = {}, segments = {} } }
    local function value(stop)
        local len = s:match("^%%(%d+)%%", pos)
        if len then
            local start = pos + #len + 2
            pos = start + tonumber(len)
            return s:sub(start, pos - 1)
        end
        local e = s:find(stop, pos) or (n + 1)
        local v = s:sub(pos, e - 1)
        pos = e
        return v
    end
    while pos <= n do
        local fields, params = {}, {}
        while true do
            local v = value("[,;\n=]")
            local c = s:sub(pos, pos)
            if c == "=" then
                pos = pos + 1
                params[v] = value("[,;\n]")
                c = s:sub(pos, pos)
            else
                fields[#fields + 1] = v
            end
            pos = pos + 1
            if c ~= "," then break end
        end
        local first = fields[1] or ""
        local cur = streams[#streams]
        if first == "!new_stream" then
            if #cur.segments > 0 or next(cur.headers) then
                streams[#streams + 1] = { headers = {}, segments = {} }
            end
        elseif first:sub(1, 1) == "!" then
            cur.headers[first:sub(2)] = params
        elseif first ~= "" then
            cur.segments[#cur.segments + 1] = { file = first, params = params }
        end
    end
    return streams
end

-- For an EDL (how mpv plays most yt-dlp sources: separate video and audio
-- URLs), the streams that could hold the audio, most likely first. mpv
-- doesn't say which stream its audio track came from, so if ffmpeg finds no
-- audio in one, the next is tried (see edl_pick).
local function edl_audio_candidates(url)
    local cands, unknown = {}, {}
    for _, st in ipairs(parse_edl(url:sub(7))) do
        local mt = st.headers.delay_open and st.headers.delay_open.media_type
        local seg = st.segments[1]
        local usable = #st.segments == 1 and not st.headers.mp4_dash
            and not seg.file:find("^edl://")
            and (st.headers.no_clip or not (seg.params.start or seg.params.length))
        if usable and mt == "audio" then
            cands[#cands + 1] = seg.file
        elseif usable and not mt then
            unknown[#unknown + 1] = seg.file
        end
    end
    for _, f in ipairs(unknown) do cands[#cands + 1] = f end
    return cands
end
local edl_pick = {}   -- edl url -> index of the candidate that has audio

local function audio_source()
    local tr = mp.get_property_native("current-tracks/audio")
    if not tr then return nil, "no audio track" end
    local input
    if tr.external then
        input = tr["external-filename"]
    else
        input = mp.get_property("stream-open-filename") or mp.get_property("path")
    end
    if not input then return nil, "no input" end
    if input:find("^ytdl://") then return nil, "waiting for yt-dlp" end
    if input:find("^edl://") then
        local cands = edl_audio_candidates(input)
        local pick = edl_pick[input] or 1
        if not cands[pick] then
            return nil, "segmented (DASH/HLS) streams aren't supported"
        end
        return { input = cands[pick], map = "0:a:0", key = input .. "|" .. pick,
                 edl = input, pick = pick, more = cands[pick + 1] ~= nil }
    end
    local idx = tr["ff-index"]
    if not idx then return nil, "audio track has no ffmpeg index" end
    return { input = input, map = "0:" .. idx, key = input .. "|" .. idx }
end

-- ffmpeg input options so network sources are fetched the way mpv fetches
-- them (yt-dlp sets user agent, cookies and other headers on mpv)
local function http_args(input)
    if not input:find("^https?://") then return {} end
    local a = {}
    local ua = mp.get_property("user-agent")
    if ua and ua ~= "" then a[#a + 1] = "-user_agent"; a[#a + 1] = ua end
    local hdrs = mp.get_property_native("http-header-fields") or {}
    if #hdrs > 0 then a[#a + 1] = "-headers"; a[#a + 1] = table.concat(hdrs, "\r\n") .. "\r\n" end
    return a
end

-- Subtitle lines -----------------------------------------------------------
--
-- Subtitle times (sub-start/sub-end, and the times in the subtitle track) are
-- in the subtitle's own time; mpv shows a line at time * sub-speed + sub-delay.
-- Measured: with sub-delay 0.5 a line at 1.0 shows at 1.5, with sub-speed 2 at
-- 2.0. Embedded tracks are on mpv's timeline (raw timestamp minus
-- demuxer-start-time, like audio); external files are used as they are.

local function sub_to_play(t)
    if not t then return nil end
    return t * mp.get_property_number("sub-speed", 1) + mp.get_property_number("sub-delay", 0)
end

-- the line on screen, in playback time
local function current_sub()
    return sub_to_play(mp.get_property_number("sub-start")), sub_to_play(mp.get_property_number("sub-end"))
end

local IMAGE_SUBS = {
    hdmv_pgs_subtitle = true, dvd_subtitle = true, dvb_subtitle = true,
    dvb_teletext = true, xsub = true,
}

-- where to read every line of the selected subtitle track from
local function sub_source()
    local tr = mp.get_property_native("current-tracks/sub")
    if not tr then return nil end
    if IMAGE_SUBS[tr.codec] then return nil, "image subtitles: only the line on screen is shown" end
    if tr.external then
        local f = tr["external-filename"]
        if not f then return nil end
        if f:find("^memory://") then
            return { key = f, memory = f:sub(10), base = 0 }
        end
        return { key = f .. "|" .. (tr["ff-index"] or 0), input = f, map = "0:" .. (tr["ff-index"] or "s:0"), base = 0 }
    end
    local input = mp.get_property("stream-open-filename") or mp.get_property("path")
    if not input or input:find("^edl://") or is_network(input) then
        -- would mean reading (downloading) the whole file
        return nil, "embedded subtitles of a stream: only the line on screen is shown"
    end
    local base = 0
    if mp.get_property_bool("rebase-start-time", true) then
        base = mp.get_property_number("demuxer-start-time", 0)
    end
    return { key = input .. "|" .. tr["ff-index"], input = input, map = "0:" .. tr["ff-index"], base = base }
end

local function parse_time(str)
    -- [hh:]mm:ss[.,]fff
    local h, m, sec, frac = str:match("^(%d+):(%d+):(%d+)[,.](%d+)$")
    if not h then
        m, sec, frac = str:match("^(%d+):(%d+)[,.](%d+)$")
        h = 0
    end
    if not m then return nil end
    return tonumber(h) * 3600 + tonumber(m) * 60 + tonumber(sec) + tonumber(frac) / 10 ^ #frac
end

-- SRT or WebVTT text -> sorted {s, e, lane} in subtitle time
local function parse_cues(text, base)
    local lines = {}
    for a, b in text:gmatch("([%d:.,]+)%s+%-%->%s+([%d:.,]+)") do
        local s, e = parse_time(a), parse_time(b)
        if s and e and e > s then lines[#lines + 1] = { s = s - base, e = e - base } end
    end
    table.sort(lines, function(x, y) return x.s < y.s end)
    -- overlapping lines (signs, two speakers) go in separate lanes, up to 3
    local lane_end, lanes = {}, 1
    for _, l in ipairs(lines) do
        local lane = 1
        while lane_end[lane] and lane_end[lane] > l.s + 0.001 and lane < 3 do lane = lane + 1 end
        lane_end[lane] = l.e
        l.lane = lane
        lanes = math.max(lanes, lane)
    end
    return lines, lanes
end

local function load_subs(src, on_done)
    subs.key, subs.lines, subs.lanes, subs.note = src.key, {}, 1, nil
    if src.memory then
        subs.lines, subs.lanes = parse_cues(src.memory, src.base)
        if on_done then on_done() end
        return
    end
    subs.loading = true
    mp.command_native_async({
        name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = true,
        args = { o.ffmpeg, "-nostdin", "-hide_banner", "-v", "error", "-copyts",
                 "-i", src.input, "-map", src.map, "-c:s", "srt", "-f", "srt", "-" },
    }, function(ok, res, err)
        subs.loading = false
        if subs.key ~= src.key then return end   -- track changed meanwhile
        if ok and res and res.status == 0 then
            subs.lines, subs.lanes = parse_cues(res.stdout or "", src.base)
            msg.verbose(string.format("loaded %d subtitle lines", #subs.lines))
        else
            subs.note = "couldn't read the subtitle track"
            msg.warn("subtitle lines: " .. ((res and res.stderr) or err or "ffmpeg failed"))
        end
        if on_done then on_done() end
        refresh()
    end)
end

local function update_subs()
    local src, note = sub_source()
    if not src then
        if subs.key ~= nil or subs.note ~= note then
            subs.key, subs.lines, subs.note = nil, {}, note
        end
        return
    end
    if src.key ~= subs.key and not subs.loading then load_subs(src) end
end

-- Rendering ------------------------------------------------------------------
--
-- Timing: showspectrumpic gives each column a whole number of samples (spb),
-- so we pick the sample count as exactly width*spb (otherwise the image
-- drifts against the clock, ~4 ms per second at the defaults). Each column is
-- an FFT window of 2*height samples that ends at x*spb, so its centre - where
-- the column belongs on the timeline - is a0 + (x*spb - height)/rate.
-- Measured against tone bursts at known times in mpv: within ~2 ms.

-- playback time of the tile's left edge
local function tile_t0(tl)
    return tl.a0 + tl.offset + mp.get_property_number("audio-delay", 0)
end

local function needs_render(t, src)
    if render_error and render_error.key == src.key then return false end
    if not tile or tile.key ~= src.key or tile.h ~= o.height then return true end
    -- zoom or window size changed: the old tile still shows (scaled) meanwhile
    local want_spb = math.max(1, math.floor(tile.rate / pps() + 0.5))
    if want_spb ~= tile.spb then return true end
    local dur = mp.get_property_number("duration")
    local t0 = tile_t0(tile)
    local t1 = t0 + tile.dur
    local vs, ve = view(t)
    local margin = o.span * 0.5
    local at_start = tile.a0 <= 0.001
    local at_end = dur and tile.a0 + tile.dur >= dur - 0.05
    if vs - margin < t0 and not at_start then return true end
    if ve + margin > t1 and not at_end then return true end
    return false
end

local function start_render(t, src, on_done)
    local delay = mp.get_property_number("audio-delay", 0)
    local dur = mp.get_property_number("duration")
    local rate = math.max(2000, math.floor(o.max_freq * 2))
    local spb = math.max(1, math.floor(rate / pps() + 0.5))
    local h = o.height
    local len = o.span * math.max(o.prefetch, 1.5)
    local a0 = math.max(0, t - delay - len / 2)
    if dur then
        if a0 + len > dur then a0 = math.max(0, dur - len) end
        len = math.min(len, dur - a0)
    end
    if len <= 0.01 then return end
    local w = math.max(1, math.ceil(len * rate / spb))
    local n = w * spb
    local op = math.max(0, math.min(1, o.opacity))
    -- Place samples by timestamp, not by count. mpv's timeline is the file's
    -- raw timestamps minus demuxer-start-time; ffmpeg's -ss counts from its
    -- own idea of the start (which can differ, e.g. Opus pre-skip), and
    -- showspectrumpic ignores timestamps altogether (so a stream that starts
    -- late, or has gaps, would slide). So: keep raw timestamps (-copyts),
    -- seek a little early, and let aresample pad/trim so that sample 0 is
    -- exactly at a0 on mpv's timeline. (first_pts counts in the *input*
    -- rate of that aresample, hence resampling in a separate step first.)
    local base_ts = 0
    if mp.get_property_bool("rebase-start-time", true) then
        base_ts = mp.get_property_number("demuxer-start-time", 0)
    end
    local abs0 = a0 + base_ts
    local first_pts = math.floor(abs0 * rate + 0.5)
    local graph = string.format(
        "[%s]aformat=channel_layouts=mono,aresample=%d,aresample=async=1:first_pts=%d,apad=whole_len=%d,atrim=end_sample=%d," ..
        "showspectrumpic=s=%dx%d:legend=0:color=%s:scale=%s:fscale=%s:gain=%s," ..
        -- overlay-add wants premultiplied alpha; the extra row keeps
        -- offset + stride*h inside the file when showing a slice
        "format=bgra,colorchannelmixer=rr=%s:gg=%s:bb=%s:aa=%s,pad=iw:ih+1[v]",
        src.map, rate, first_pts, n, n, w, h, o.color, o.scale, o.fscale, o.gain, op, op, op, op)
    local file = files[next_file]
    next_file = 3 - next_file
    local args = { o.ffmpeg, "-nostdin", "-hide_banner", "-v", "error", "-copyts" }
    if abs0 > 1 then
        -- seek 1 s early (aresample trims the rest); -seek_timestamp makes -ss
        -- a raw timestamp; -noaccurate_seek leaves the trimming to aresample
        for _, a in ipairs({ "-seek_timestamp", "1", "-noaccurate_seek", "-ss", num(abs0 - 1) }) do
            args[#args + 1] = a
        end
    end
    for _, a in ipairs(http_args(src.input)) do args[#args + 1] = a end
    -- no -t: atrim ends the graph, and ffmpeg stops reading when it does
    for _, a in ipairs({ "-i", src.input, "-filter_complex", graph, "-map", "[v]",
                         "-c:v", "rawvideo", "-f", "rawvideo", "-y", file }) do
        args[#args + 1] = a
    end
    job = {
        a0 = a0, dur = n / rate, offset = -h / rate, rate = rate, spb = spb,
        w = w, h = h, file = file, key = src.key, started = mp.get_time(),
    }
    msg.verbose(string.format("rendering %.2fs from %.2fs (%dx%d, %d samples/column)", n / rate, a0, w, h, spb))
    local this = job
    mp.command_native_async({
        name = "subprocess", args = args, playback_only = false,
        capture_stdout = true, capture_stderr = true,
    }, function(ok, res, err)
        if job == this then job = nil end
        local want = this.w * 4 * (this.h + 1)
        local fi = utils.file_info(this.file)
        if ok and res and res.status == 0 and fi and fi.size >= want then
            tile = this
            msg.verbose(string.format("render took %.0f ms", (mp.get_time() - this.started) * 1000))
        else
            local text = (res and res.stderr ~= "" and res.stderr) or err or "ffmpeg failed"
            text = text:gsub("%s+$", "")
            if src.edl and src.more and text:find("matches no streams") then
                -- this EDL stream has no audio; try the next one
                msg.verbose("EDL stream " .. src.pick .. " has no audio, trying the next")
                edl_pick[src.edl] = src.pick + 1
            else
                msg.error("render failed: " .. text)
                render_error = { key = this.key, text = text:match("[^\n]*$") }
            end
        end
        if on_done then on_done(tile == this and this or nil) end
        refresh()
    end)
end

-- Bitmap layers ----------------------------------------------------------------
--
-- mpv draws overlay-add bitmaps above script ASS overlays, so anything that
-- has to be visible on top of the spectrogram (playhead, sub and clip edges)
-- is also an overlay-add bitmap: a 1x1 colour pixel stretched with dw/dh.
-- ASS is used for the backdrop under the strip and the ruler beside it.

local layers = {   -- id offsets from o.overlay_id; higher ids draw on top
    spectrum = 0, sub_s = 1, sub_e = 2, clip_s = 3, clip_e = 4, playhead = 5,
}
local layer_sig = {}

local function color_file(name, rgb, alpha)
    local f = base .. "-" .. name .. ".bgra"
    local a = alpha / 255
    local r, g, b = tonumber(rgb:sub(1, 2), 16), tonumber(rgb:sub(3, 4), 16), tonumber(rgb:sub(5, 6), 16)
    local fh = io.open(f, "wb")
    fh:write(string.char(math.floor(b * a), math.floor(g * a), math.floor(r * a), alpha))
    fh:close()
    return f
end

local colors = {
    playhead = color_file("playhead", "FFFFFF", 255),
    sub_s = color_file("sub", "FFD000", 200),
    clip_s = color_file("clip-s", "40FF60", 230),
    clip_e = color_file("clip-e", "FF4040", 230),
}
colors.sub_e = colors.sub_s

local function set_layer(name, cmd)
    local id = o.overlay_id + layers[name]
    if not cmd then
        if layer_sig[name] then
            mp.command_native({ name = "overlay-remove", id = id })
            layer_sig[name] = nil
        end
        return
    end
    cmd.name, cmd.id, cmd.fmt = "overlay-add", id, "bgra"
    local sig = table.concat({ cmd.x, cmd.y, cmd.file, cmd.offset, cmd.w, cmd.h, cmd.stride, cmd.dw, cmd.dh }, " ")
    if sig ~= layer_sig[name] then
        mp.command_native(cmd)
        layer_sig[name] = sig
    end
end

local function remove_layers()
    for name in pairs(layers) do set_layer(name, nil) end
end

-- a vertical line of width w at screen x (nil hides it)
local function set_line(name, x, w)
    if not x or x + w < 0 or x >= osd_w then return set_layer(name, nil) end
    x = math.max(0, x)
    set_layer(name, {
        x = x, y = strip_y(), file = colors[name], offset = 0,
        w = 1, h = 1, stride = 4, dw = math.max(1, math.min(w, osd_w - x)), dh = o.height,
    })
end

local function draw_spectrum(t)
    if not tile then return set_layer("spectrum", nil) end
    local t0 = tile_t0(tile)
    local vs, ve = view(t)
    local is, ie = math.max(vs, t0), math.min(ve, t0 + tile.dur)
    local tpps = tile.rate / tile.spb
    local sx = math.floor((is - t0) * tpps + 0.5)
    local sw = math.min(tile.w - sx, math.floor((ie - is) * tpps + 0.5))
    local dx = math.floor((is - vs) * pps() + 0.5)
    local dw = math.min(osd_w - dx, math.floor((ie - is) * pps() + 0.5))
    if sw < 1 or dw < 1 or sx < 0 then return set_layer("spectrum", nil) end
    set_layer("spectrum", {
        x = dx, y = strip_y(), file = tile.file, offset = sx * 4,
        w = sw, h = tile.h, stride = tile.w * 4, dw = dw, dh = tile.h,
    })
end

-- ASS: backdrop and ruler ----------------------------------------------------------

local function bgr(rgb) return rgb:sub(5, 6) .. rgb:sub(3, 4) .. rgb:sub(1, 2) end

local function rect(x0, y0, x1, y1, rgb, alpha)
    return string.format("{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H%s&\\1a&H%02X&\\p1}m %d %d l %d %d l %d %d l %d %d{\\p0}",
        bgr(rgb), alpha, x0, y0, x1, y0, x1, y1, x0, y1)
end

local function text(x, y, an, size, rgb, s)
    return string.format("{\\an%d\\pos(%d,%d)\\fs%d\\bord1.5\\shad0\\1c&H%s&\\3c&H000000&\\fnmonospace}%s",
        an, x, y, size, bgr(rgb), s)
end

local tick_steps = { 0.05, 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600 }

local function draw_ass(t, src_err)
    local out = {}
    local sy, ry = strip_y(), ruler_y()
    local p = pps()
    local vs, ve = view(t)
    local function xof(time) return math.floor((time - vs) * p + 0.5) end
    local function band(a, b, y0, y1, rgb, alpha)
        a, b = math.max(0, xof(a)), math.min(osd_w, xof(b))
        if b > a then out[#out + 1] = rect(a, y0, b, y1, rgb, alpha) end
    end

    -- backdrop under the strip (shows where there's no audio or while loading)
    out[#out + 1] = rect(0, sy, osd_w, sy + o.height, "000000", 0x20)
    out[#out + 1] = rect(0, ry, osd_w, ry + RULER, "101010", 0x30)

    -- subtitle lines as bands in the ruler, in lanes where they overlap:
    -- lines on screen now bright, the others darker, each with a dark notch
    -- at its start so back-to-back lines stay distinct. Without the full list
    -- (image subs, embedded subs of a stream), just the line on screen.
    if #subs.lines > 0 then
        local speed = mp.get_property_number("sub-speed", 1)
        local delay = mp.get_property_number("sub-delay", 0)
        local lane_h = math.floor(RULER / subs.lanes)
        for _, l in ipairs(subs.lines) do
            local a, b = l.s * speed + delay, l.e * speed + delay
            if b > vs and a < ve then
                local y0 = ry + (l.lane - 1) * lane_h
                local y1 = y0 + lane_h - 1
                local now = a <= t and t < b
                band(a, b, y0, y1, now and "FFD000" or "A07800", now and 0x40 or 0x60)
                band(a, a + 2 / p, y0, y1, "000000", 0x20)
            end
        end
    else
        local ss, se = current_sub()
        if ss and se then band(ss, se, ry, ry + RULER, "FFD000", 0xA0) end
    end
    if clip.s and clip.e and clip.e > clip.s then
        local edge = o.position == "bottom" and ry or ry + RULER - 5
        band(clip.s, clip.e, edge, edge + 5, "40FF60", 0x30)
    end

    -- ticks
    local step = tick_steps[#tick_steps]
    for _, s in ipairs(tick_steps) do
        if s * p >= 90 then step = s; break end
    end
    local first = math.ceil(math.max(vs, 0) / step) * step
    local tick_y = o.position == "bottom" and ry + RULER - 6 or ry
    for tt = first, ve, step do
        local x = xof(tt)
        out[#out + 1] = rect(x, tick_y, x + 1, tick_y + 6, "FFFFFF", 0x40)
        out[#out + 1] = text(x + 3, ry + RULER / 2, 4, 14, "DDDDDD", fmt_time(tt, step))
    end

    -- status at the right end of the ruler
    local status = string.format("%gs", math.floor(o.span * 100 + 0.5) / 100)
    if src_err then
        status = src_err .. "   " .. status
    elseif render_error then
        status = "ffmpeg: " .. render_error.text .. "   " .. status
    elseif job and not tile then
        status = "rendering…   " .. status
    elseif subs.loading then
        status = "reading subtitles…   " .. status
    end
    out[#out + 1] = rect(osd_w - 12 - 8 * #status, ry, osd_w, ry + RULER, "101010", 0x30)
    out[#out + 1] = text(osd_w - 6, ry + RULER / 2, 6, 14, "FFFFFF", status)

    ass.res_x, ass.res_y = osd_w, osd_h
    ass.data = table.concat(out, "\n")
    ass.hidden = false
    ass:update()
end

-- Refresh --------------------------------------------------------------------------

refresh = function()
    if not visible then return end
    local dims = mp.get_property_native("osd-dimensions")
    if not dims or dims.w <= 0 then return end
    osd_w, osd_h = dims.w, dims.h
    local t = mp.get_property_number("time-pos")
    if not t then
        remove_layers()
        ass.hidden = true
        ass:update()
        return
    end
    local src, src_err = audio_source()
    if src and tile and tile.key ~= src.key then tile = nil end
    if src and not job and needs_render(t, src) then start_render(t, src) end
    update_subs()

    local p = pps()
    local vs = t - o.span / 2
    local function xof(time) return time and math.floor((time - vs) * p + 0.5) end
    local dur = mp.get_property_number("duration")
    draw_spectrum(t)
    set_line("playhead", math.floor(osd_w / 2) - 1, 2)
    local ss, se = current_sub()
    set_line("sub_s", xof(ss), 1)
    set_line("sub_e", xof(se), 1)
    -- webm.lua's default range is the whole file; only show edges you've set
    set_line("clip_s", clip.s and clip.s > 0.001 and xof(clip.s) or nil, 2)
    set_line("clip_e", clip.e and not (dur and clip.e >= dur - 0.001) and xof(clip.e) - 1 or nil, 2)
    draw_ass(t, src_err)
end

-- webm.lua clip range ----------------------------------------------------------

-- point mpv's A-B loop at the clip range (while Ctrl+4 looping is on)
apply_loop = function()
    local s = clip.s or 0
    local e = clip.e or mp.get_property_number("duration")
    if e and e > s then
        mp.set_property_number("ab-loop-a", s)
        mp.set_property_number("ab-loop-b", e)
    end
end
-- Uses webm.lua's mpv-webm-set-range / mpv-webm-get-state messages (upstream
-- registers them for its tests; they aren't documented API yet).

mp.register_script_message("webm-state", function(json)
    local st = utils.parse_json(json or "")
    if not st then return end
    webm_seen = true
    local s, e = st.startTime, st.endTime
    if s and s < 0 then s = nil end
    if e and e < 0 then e = nil end
    if s ~= clip.s or e ~= clip.e then
        clip.s, clip.e = s, e
        if looping then apply_loop() end
        refresh()
    end
end)

local function poll_webm() mp.commandv("script-message", "mpv-webm-get-state") end
mp.register_script_message("webm-range-set", poll_webm)
local poll_timer = mp.add_periodic_timer(0.5, poll_webm)
poll_timer:kill()

local function set_clip(s, e)
    s = s or clip.s or 0
    e = e or clip.e or mp.get_property_number("duration")
    if not e then
        mp.osd_message("Spectrogram: set the clip end first")
        return
    end
    clip.s, clip.e = s, e
    if looping then apply_loop() end
    mp.commandv("script-message", "mpv-webm-set-range",
        utils.format_json({ startTime = s, endTime = e }))
    local note = ""
    if not webm_seen then note = "\n(webm.lua hasn't answered; is it loaded?)" end
    if e < s then note = note .. "\n(end is before start)" end
    mp.osd_message(string.format("Clip %s → %s%s", fmt_time(s), fmt_time(e), note), 2)
    poll_webm()
    refresh()
end

mp.add_key_binding("ctrl+1", "clip-start", function()
    local t = mp.get_property_number("time-pos")
    if t then set_clip(t, nil) end
end)
mp.add_key_binding("ctrl+2", "clip-end", function()
    local t = mp.get_property_number("time-pos")
    if t then set_clip(nil, t) end
end)
mp.add_key_binding("ctrl+3", "clip-sub", function()
    local ss, se = current_sub()
    if not (ss and se) then
        mp.osd_message("Spectrogram: no subtitle line on screen")
        return
    end
    set_clip(ss, se)
end)

-- Ctrl+4: hear exactly what would be encoded, on repeat
mp.add_key_binding("ctrl+4", "clip-loop", function()
    if looping then
        looping = false
        mp.set_property("ab-loop-a", "no")
        mp.set_property("ab-loop-b", "no")
        mp.osd_message("Clip loop off")
        return
    end
    local s = clip.s or 0
    local e = clip.e or mp.get_property_number("duration")
    if not e or e <= s then
        mp.osd_message("Spectrogram: set a clip range first")
        return
    end
    looping = true
    apply_loop()
    mp.commandv("seek", num(s), "absolute+exact")
    mp.set_property_bool("pause", false)
    mp.osd_message(string.format("Looping clip %s → %s (Ctrl+4 to stop)", fmt_time(s), fmt_time(e)), 2)
end)

-- if the loop is cleared some other way (mpv's `l` key), stop following
mp.observe_property("ab-loop-a", "native", function(_, v)
    if looping and (v == nil or v == "no") then looping = false end
end)

-- Zoom -------------------------------------------------------------------------

local function zoom(factor)
    o.span = math.max(o.min_span, math.min(o.max_span, o.span * factor))
    refresh()
end
mp.add_key_binding(nil, "zoom-in", function() zoom(1 / o.zoom_step) end, { repeatable = true })
mp.add_key_binding(nil, "zoom-out", function() zoom(o.zoom_step) end, { repeatable = true })

-- Mouse over the strip -----------------------------------------------------------

local function seek_to(t)
    mp.commandv("seek", num(math.max(0, t)), "absolute+exact")
end

local function on_button(ev)
    local m = mp.get_property_native("mouse-pos")
    if not m then return end
    if ev.event == "press" then   -- click delivered as one event (no down/up)
        local t = mp.get_property_number("time-pos")
        if t then seek_to(t - o.span / 2 + m.x / pps()) end
    elseif ev.event == "down" then
        local t = mp.get_property_number("time-pos")
        if not t then return end
        drag = { x0 = m.x, t0 = t, moved = false }
    elseif ev.event == "up" and drag then
        -- read the final position here: mouse-pos notifications can arrive
        -- after the button-up event
        local dx = m.x - drag.x0
        if drag.moved or math.abs(dx) > 3 then
            seek_to(drag.t0 - dx / pps())
        else
            seek_to(drag.t0 - o.span / 2 + drag.x0 / pps())
        end
        drag = nil
    end
end

-- Script key sections allow mpv's built-in window dragging, which takes over a
-- held left button once the pointer moves (and sends an early button-up). So
-- while the pointer is over the strip, window dragging is turned off, and the
-- user's setting is put back when it leaves.
local saved_window_dragging = nil

local function bind_mouse(on)
    if on == mouse_bound then return end
    mouse_bound = on
    if on then
        mp.add_forced_key_binding("MBTN_LEFT", "spectrogram-click", on_button, { complex = true })
        mp.add_forced_key_binding("MBTN_LEFT_DBL", "spectrogram-dbl", function() end)
        mp.add_forced_key_binding("WHEEL_UP", "spectrogram-wheel-up", function() zoom(1 / o.zoom_step) end)
        mp.add_forced_key_binding("WHEEL_DOWN", "spectrogram-wheel-down", function() zoom(o.zoom_step) end)
        saved_window_dragging = mp.get_property("window-dragging")
        mp.set_property("window-dragging", "no")
    else
        for _, n in ipairs({ "spectrogram-click", "spectrogram-dbl", "spectrogram-wheel-up", "spectrogram-wheel-down" }) do
            mp.remove_key_binding(n)
        end
        if saved_window_dragging then
            mp.set_property("window-dragging", saved_window_dragging)
            saved_window_dragging = nil
        end
    end
end

mp.observe_property("mouse-pos", "native", function(_, m)
    if not m then return end
    if drag then
        local dx = m.x - drag.x0
        if math.abs(dx) > 3 then drag.moved = true end
        -- grab-and-pan: dragging right moves back in time, like pulling paper
        if drag.moved then seek_to(drag.t0 - dx / pps()) end
        return
    end
    -- no hover check: mouse events only arrive while the pointer is in the
    -- window anyway, and synthetic `mouse` commands report hover=false
    bind_mouse(in_strip(m.x, m.y))
end)

-- Toggle and lifecycle ---------------------------------------------------------------

local function hide()
    visible = false
    remove_layers()
    ass.hidden = true
    ass:update()
    bind_mouse(false)
    poll_timer:kill()
end

mp.add_key_binding("a", "toggle", function()
    if visible then
        hide()
    else
        visible = true
        render_error = nil
        poll_webm()
        poll_timer:resume()
        refresh()
    end
end)

for _, p in ipairs({ "time-pos", "osd-dimensions", "audio-delay", "current-tracks/audio",
                     "sub-start", "sub-end", "sub-delay", "sub-speed", "current-tracks/sub",
                     "duration" }) do
    mp.observe_property(p, "native", function() refresh() end)
end

mp.register_event("file-loaded", function()
    tile = nil
    render_error = nil
    clip.s, clip.e = nil, nil
    looping = false
    set_layer("spectrum", nil)
    if visible then poll_webm() end
    refresh()
end)

-- Test hook for tests/timing_test.py: render around playback time t as if the
-- window were `width` pixels wide (headless mpv has no OSD size), copy the
-- image to `copy_to`, and reply with where the tile sits on the timeline.
mp.register_script_message("spectrogram-test-render", function(t, width, copy_to)
    local src, err = audio_source()
    if not src then
        mp.commandv("script-message", "spectrogram-test-result", utils.format_json({ error = err }))
        return
    end
    osd_w = tonumber(width)
    tile, render_error = nil, nil
    local function done(tl)
        if not tl and not render_error then
            -- EDL stream without audio: audio_source() now picks the next one
            local nsrc = audio_source()
            if nsrc then return start_render(tonumber(t), nsrc, done) end
        end
        local reply = { error = render_error and render_error.text }
        if tl then
            local fin = io.open(tl.file, "rb")
            local fout = io.open(copy_to, "wb")
            fout:write(fin:read("*a"))
            fin:close()
            fout:close()
            reply = { t0 = tile_t0(tl), rate = tl.rate, spb = tl.spb, w = tl.w, h = tl.h, file = copy_to }
        end
        mp.commandv("script-message", "spectrogram-test-result", utils.format_json(reply))
    end
    start_render(tonumber(t), src, done)
end)

-- Test hook for tests/subs_test.py: read the selected subtitle track's lines
-- and reply with them in playback time.
mp.register_script_message("spectrogram-test-subs", function()
    local function reply(extra)
        local speed = mp.get_property_number("sub-speed", 1)
        local delay = mp.get_property_number("sub-delay", 0)
        local out = {}
        for _, l in ipairs(subs.lines) do out[#out + 1] = { l.s * speed + delay, l.e * speed + delay } end
        mp.commandv("script-message", "spectrogram-test-result",
            utils.format_json({ lines = out, note = subs.note, error = extra }))
    end
    local src, note = sub_source()
    if not src then return reply(note or "no subtitle track") end
    load_subs(src, function() reply(subs.note) end)
end)

mp.register_event("shutdown", function()
    for _, f in ipairs(files) do os.remove(f) end
    for _, f in pairs(colors) do os.remove(f) end
end)
