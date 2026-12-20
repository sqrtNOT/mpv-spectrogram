-- Helper for timing_test.py's ground truth: mpv starts paused after seeking;
-- once it knows where the audio about to be played sits on its timeline
-- (audio-pts), print that and play. The first sample ao=pcm writes is at that
-- time, even if the seek landed somewhere other than --start.
-- audio-pts can still be unset when playback-restart fires, so poll for it
-- (still paused, so nothing has been written yet). It stays unset if the seek
-- landed exactly on a keyframe, so timing_test.py seeks to between keyframes.
local started = false
mp.register_event("playback-restart", function()
    if started then return end
    started = true
    local tries = 0
    local timer
    timer = mp.add_periodic_timer(0.02, function()
        tries = tries + 1
        local pts = mp.get_property("audio-pts")
        if pts or tries > 150 then
            timer:kill()
            print("AUDIO_PTS " .. (pts or "nil"))
            mp.set_property("pause", "no")
        end
    end)
end)
