-- Helper for subs_test.py: asks spectrogram.lua for every subtitle line (in
-- playback time), then steps through the file (paused, exact seeks) and
-- records which line mpv shows at each point. Prints both and quits.
local o = { step = 0.1, until_t = 12 }
require("mp.options").read_options(o, "subs_probe")
local utils = require "mp.utils"

local script_reply
local samples = {}
local times, i = {}, 0

local function finish()
    print("RESULT " .. utils.format_json({ script = script_reply, samples = samples }))
    mp.commandv("quit")
end

local function next_sample()
    i = i + 1
    if i > #times then return finish() end
    mp.commandv("seek", string.format("%.3f", times[i]), "absolute+exact")
end

mp.register_event("playback-restart", function()
    if not script_reply or i == 0 then return end
    -- give the subtitle decoder a moment to catch up with the seek
    mp.add_timeout(0.05, function()
        samples[#samples + 1] = {
            t = mp.get_property_number("time-pos"),
            s = mp.get_property_number("sub-start"),
            e = mp.get_property_number("sub-end"),
        }
        next_sample()
    end)
end)

mp.register_script_message("spectrogram-test-result", function(json)
    script_reply = utils.parse_json(json)
    for t = o.step / 2, o.until_t, o.step do times[#times + 1] = t end
    next_sample()
end)

mp.register_event("file-loaded", function()
    mp.set_property("pause", "yes")
    mp.commandv("script-message", "spectrogram-test-subs")
end)
