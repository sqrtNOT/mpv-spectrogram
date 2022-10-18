function hello_world()
	ass_overlay = mp.create_osd_overlay('ass-events')
	ass_overlay.data = "Hello, World!"
	ass_overlay.hidden = false
	ass_overlay:update()
end

mp.add_key_binding("ctrl+p", "toggle_overlay", hello_world)
