extends Node
## Top of the game: shows the cave list, and swaps to a cave when one is picked.
##
## Test helpers (after "--" on the command line):
##   --caves=PATH                 look for caves here too
##   --screenshot-menu=FILE.png   save a picture of the menu, then quit
##   --screenshot-cave=ID:FILE.png  open cave ID, save a picture, then quit
##   --test-run=ID:FOLDER         open cave ID, try both flight modes and GI on/off,
##                                save screenshots and print frame rates, then quit

const MenuScript := preload("res://scripts/menu.gd")
const CaveViewScript := preload("res://scripts/cave_view.gd")

var current: Node


func _ready() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--screenshot-menu="):
			_show_menu()
			_screenshot_then_quit(arg.trim_prefix("--screenshot-menu="), 1.0)
			return
		if arg.begins_with("--test-run="):
			var spec2 := arg.trim_prefix("--test-run=")
			var id2 := spec2.get_slice(":", 0)
			for cave in CaveLibrary.find_caves():
				if cave.get("id", "") == id2:
					_test_run(_open_cave(cave), spec2.substr(id2.length() + 1), id2)
					return
			push_error("No cave with id %s" % id2)
			get_tree().quit(1)
			return
		if arg.begins_with("--screenshot-cave="):
			var spec := arg.trim_prefix("--screenshot-cave=")
			var id := spec.get_slice(":", 0)
			var file := spec.substr(id.length() + 1)
			for cave in CaveLibrary.find_caves():
				if cave.get("id", "") == id:
					var view := _open_cave(cave)
					await view.loaded
					_screenshot_then_quit(file, 1.5)
					return
			push_error("No cave with id %s" % id)
			get_tree().quit(1)
			return
	_show_menu()


func _show_menu() -> void:
	_clear()
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	var menu := Control.new()
	menu.set_script(MenuScript)
	menu.cave_chosen.connect(_open_cave)
	current = menu
	add_child(menu)


func _open_cave(cave: Dictionary) -> Node:
	_clear()
	var view := Node3D.new()
	view.set_script(CaveViewScript)
	view.cave = cave
	view.back_to_menu.connect(_show_menu)
	current = view
	add_child(view)
	return view


func _clear() -> void:
	get_tree().paused = false
	if current:
		current.queue_free()
		current = null


func _screenshot_then_quit(file: String, delay: float) -> void:
	await get_tree().create_timer(delay).timeout
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	DirAccess.make_dir_recursive_absolute(file.get_base_dir())
	var err := img.save_png(file)
	print("screenshot saved: ", file, " (", error_string(err), ")")
	get_tree().quit(0 if err == OK else 1)


# ---- automated test run ---------------------------------------------------

func _test_run(view: Node, folder: String, id: String) -> void:
	await view.loaded
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)   # honest frame rates
	print("renderer: ", RenderingServer.get_current_rendering_method(),
		"  GPU: ", RenderingServer.get_video_adapter_name())
	var cam: Camera3D = view.camera
	var start := cam.global_transform

	await _wait(1.5)
	print("upright GI off: %.0f fps" % await _measure_fps(3.0))
	await _save(folder.path_join("%s_upright_gi_off.png" % id))

	view.set_gi(true)
	await _wait(4.0)   # let GI settle
	print("upright GI on: %.0f fps" % await _measure_fps(3.0))
	await _save(folder.path_join("%s_upright_gi_on.png" % id))
	view.set_gi(false)

	# Starfighter: roll 35 deg right and pitch up 15 deg, as if mid-manoeuvre.
	cam.set_mode(cam.Mode.STARFIGHTER)
	var q := start.basis.get_rotation_quaternion()
	q = q * Quaternion(Vector3.RIGHT, deg_to_rad(15)) * Quaternion(Vector3.BACK, deg_to_rad(-35))
	cam.global_transform.basis = Basis(q)
	await _wait(0.6)
	print("starfighter: pitch %.0f roll %.0f heading %.0f" % [cam.pitch_degrees(), cam.roll_degrees(), cam.heading_degrees()])
	await _save(folder.path_join("%s_starfighter.png" % id))

	# Back to upright: roll should level out within half a second, heading kept.
	var h_before: float = cam.heading_degrees()
	cam.set_mode(cam.Mode.UPRIGHT)
	await _wait(0.8)
	print("levelled: roll %.1f (heading %.0f -> %.0f)" % [cam.roll_degrees(), h_before, cam.heading_degrees()])
	await _save(folder.path_join("%s_upright_levelled.png" % id))
	get_tree().quit(0)


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _measure_fps(seconds: float) -> float:
	var frames := 0
	var t0 := Time.get_ticks_usec()
	while Time.get_ticks_usec() - t0 < seconds * 1e6:
		await get_tree().process_frame
		frames += 1
	return frames / ((Time.get_ticks_usec() - t0) / 1e6)


func _save(file: String) -> void:
	await RenderingServer.frame_post_draw
	DirAccess.make_dir_recursive_absolute(file.get_base_dir())
	get_viewport().get_texture().get_image().save_png(file)
	print("screenshot saved: ", file)
