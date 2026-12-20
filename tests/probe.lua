-- Helper for timing_test.py: once the file is loaded, asks spectrogram.lua to
-- render around probe-t as if the window were probe-width pixels wide, prints
-- the reply, and quits.
local o = { t = 8, width = 1920, out = "" }
require("mp.options").read_options(o, "probe")

mp.register_script_message("spectrogram-test-result", function(json)
    print("RESULT " .. json)
    mp.commandv("quit")
end)

mp.register_event("file-loaded", function()
    mp.set_property("pause", "yes")
    mp.commandv("script-message", "spectrogram-test-render", tostring(o.t), tostring(o.width), o.out)
end)
