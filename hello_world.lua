ass_overlay = mp.create_osd_overlay('ass-events')
ass_overlay.data = "Hello, World!"
ass_overlay.hidden = false
ass_overlay:update()

function toggle_overlay()
	if ass_overlay.hidden == true then ass_overlay.hidden = false
	else ass_overlay.hidden = true end
	ass_overlay:update()
end

function change_text()
	ass_overlay.data = ass_overlay.data .. '!'
	ass_overlay:update()
end

mp.add_key_binding("ctrl+p", "toggle_overlay", toggle_overlay)
mp.add_key_binding("alt+p", "change_text", change_text)
