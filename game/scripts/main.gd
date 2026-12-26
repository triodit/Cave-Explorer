extends Node
## Top of the game: shows the cave list, and swaps to a cave when one is picked.
##
## Test helpers (after "--" on the command line):
##   --caves=PATH                 look for caves here too
##   --screenshot-menu=FILE.png   save a picture of the menu, then quit
##   --screenshot-cave=ID:FILE.png  open cave ID, save a picture, then quit
##   --shot=ID:FILE.png [--pose=x,y,z,lx,ly,lz] [--flashlight]   one clean picture (no HUD) from a fixed camera
##   --test-download=ID,ID    with --catalog=URL: download each cave through the menu's
##                                download system, check it, open it, print timings, then quit
##   --test-unlock=FILE.cave:PASSWORD [--map-to=FOLDER]   open a password-protected .cave and unlock it
##                                (and run the map test on it)
##   --test-open=FILE.cave       open a .cave file the way a player would, load it, then quit
##   (A .cave path given as a normal argument, e.g. "Open with" or a file association,
##    is opened and played straight away.)
##   --test-fly=ID [--path=FILE] [--speed=M_PER_S]   fly the camera along a path (x,y,z per line)
##                                and print frame times, memory and tile loads, then quit
##   --test-map=ID:FOLDER [--rounds=N]   make an in-app map (plan, 3 x N cuts, pin, side view), save it
##                                and pictures, print times and how smooth the game stayed, then quit
##   --test-minimap=ID:FOLDER     minimap and marks (B, Shift+B, N, M) with real key presses; saves pictures
##   --rock=auto|on|off           rock texture for this run only (the pause menu setting is not changed)
##   --play=ID                    open cave ID straight away and play it (no menu)
##   --ledger-session             guided test of a CaveLedger test site (tests/ledger_session.gd; not in releases)
##   --ledger-live                the short check of the live CaveLedger site (same file; not in releases)
##   --ledger-delete              only its last step, sign out and delete (same file; not in releases)
##   --test-run=ID:FOLDER         open cave ID, try both flight modes and both lighting modes,
##                                save screenshots and print frame rates, then quit

const MenuScript := preload("res://scripts/menu.gd")
const CaveViewScript := preload("res://scripts/cave_view.gd")

var current: Node
var store: CaveStore
var ledger: CaveLedger


func _ready() -> void:
	store = CaveStore.new()
	store.name = "CaveStore"
	add_child(store)
	ledger = CaveLedger.new()
	ledger.name = "CaveLedger"
	add_child(ledger)
	store.ledger = ledger
	for arg in OS.get_cmdline_args():
		if arg.get_extension().to_lower() == "cave" and not arg.begins_with("--"):
			_show_menu()
			_open_and_play(arg)
			return
	for arg in OS.get_cmdline_user_args():
		if arg in ["--ledger-session", "--ledger-live", "--ledger-delete"] and ResourceLoader.exists("res://tests/ledger_session.gd"):     # test builds only
			var guide: Node = load("res://tests/ledger_session.gd").new()
			guide.main = self
			add_child(guide)
			return
		if arg.begins_with("--test-unlock="):
			_test_unlock(arg.trim_prefix("--test-unlock="))
			return
		if arg.begins_with("--test-open="):
			_test_open(arg.trim_prefix("--test-open="))
			return
		if arg.begins_with("--test-download="):
			_test_download(arg.trim_prefix("--test-download=").split(","))
			return
		if arg.begins_with("--screenshot-menu="):
			_show_menu()
			_screenshot_then_quit(arg.trim_prefix("--screenshot-menu="), 3.0)
			return
		if arg.begins_with("--shot="):
			var spec3 := arg.trim_prefix("--shot=")
			var id3 := spec3.get_slice(":", 0)
			for cave in CaveLibrary.find_caves():
				if cave.get("id", "") == id3:
					_single_shot(cave, spec3.substr(id3.length() + 1))
					return
			push_error("No cave with id %s" % id3)
			get_tree().quit(1)
			return
		if arg.begins_with("--probe-textures="):
			_probe_textures(arg.trim_prefix("--probe-textures="))
			return
		if arg.begins_with("--test-map="):
			var spec6 := arg.trim_prefix("--test-map=")
			var id6 := spec6.get_slice(":", 0)
			for cave in CaveLibrary.find_caves():
				if cave.get("id", "") == id6:
					_test_map(cave, spec6.substr(id6.length() + 1))
					return
			push_error("No cave with id %s" % id6)
			get_tree().quit(1)
			return
		if arg.begins_with("--test-minimap="):
			var spec7 := arg.trim_prefix("--test-minimap=")
			var id7 := spec7.get_slice(":", 0)
			for cave in CaveLibrary.find_caves():
				if cave.get("id", "") == id7:
					_test_minimap(cave, spec7.substr(id7.length() + 1))
					return
			push_error("No cave with id %s" % id7)
			get_tree().quit(1)
			return
		if arg.begins_with("--play="):
			var id5 := arg.trim_prefix("--play=")
			for cave in CaveLibrary.find_caves():
				if cave.get("id", "") == id5:
					_show_menu()
					_open_cave(cave)
					return
			push_error("No cave with id %s" % id5)
			_show_menu()
			return
		if arg.begins_with("--test-fly="):
			var id4 := arg.trim_prefix("--test-fly=")
			for cave in CaveLibrary.find_caves():
				if cave.get("id", "") == id4:
					_test_fly(cave)
					return
			push_error("No cave with id %s" % id4)
			get_tree().quit(1)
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
	menu.store = store
	menu.ledger = ledger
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

	view.set_lit(true)
	await _wait(1.5)
	print("upright, lit: %.0f fps" % await _measure_fps(3.0))
	await _save(folder.path_join("%s_upright_lit.png" % id))

	view.set_lit(false)
	await _wait(0.5)
	print("upright, flashlight: %.0f fps" % await _measure_fps(3.0))
	await _save(folder.path_join("%s_upright_flashlight.png" % id))
	view.set_lit(true)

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


func _single_shot(cave: Dictionary, file: String) -> void:
	var pose := PackedFloat64Array()
	var flashlight := false
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--pose="):
			for v in arg.trim_prefix("--pose=").split(","):
				pose.append(float(v))
		elif arg == "--flashlight":
			flashlight = true
	if pose.size() == 6:
		cave = cave.duplicate()
		cave["start_position"] = [pose[0], pose[1], pose[2]]
		cave["start_look"] = [pose[3], pose[4], pose[5]]
	var t0 := Time.get_ticks_msec()
	var view := _open_cave(cave)
	await view.loaded
	print("load time: %.1f s" % ((Time.get_ticks_msec() - t0) / 1000.0))
	view.hide_overlay()
	view.camera.set_process(false)     # mouse movements must not turn the picture
	view.set_lit(not flashlight)
	if view.streamer:
		var ts := Time.get_ticks_msec()
		await _wait(0.2)
		while not view.streamer._settled_sent:
			await get_tree().process_frame
		print("tiles settled after %.1f s more: levels [none, L0, L1, L2] = %s, %d loads, avg %.0f ms per load (worker)" % [
			(Time.get_ticks_msec() - ts) / 1000.0, str(view.streamer.level_counts()), view.streamer.stats["loads"],
			view.streamer.stats["load_ms"] / maxf(view.streamer.stats["loads"], 1)])
	await _wait(1.5)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	print("fps: %.0f" % await _measure_fps(3.0))
	var info := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
	var vram := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED)
	print("triangles drawn: %d   video memory: %.0f MB" % [info, vram / 1e6])
	await _save(file)
	get_tree().quit(0)


# ---- download test ---------------------------------------------------------

func _test_download(ids: PackedStringArray) -> void:
	store.refresh_catalog()
	await store.catalog_changed
	print("catalog: %s, %d caves %s" % [store.catalog_status, store.catalog.size(), store.catalog_error])
	for e in store.caves():
		print("  %-16s %s" % [e["id"], e["state"]])
	for id in ids:
		store.delete_download(id)
		var t0 := Time.get_ticks_msec()
		store.download(id)
		var last := ""
		while store.job(id).size() > 0 and store.job(id).get("state") != "failed":
			var j := store.job(id)
			var line := "%s %s %d/%d" % [id, j["state"], int(j["done"]) >> 20, int(j["total"]) >> 20]
			if j["state"] != last:
				print("  ", line, " MB" if j["state"] == "downloading" else "")
				last = j["state"]
			await _wait(0.25)
		if store.job(id).get("state") == "failed":
			print("FAILED %s: %s" % [id, store.job(id)["error"]])
			get_tree().quit(1)
			return
		var info := store.installed_info(id)
		print("%s installed v%s in %.1f s -> %s" % [id, info.get("version", "?"), (Time.get_ticks_msec() - t0) / 1000.0, info.get("folder", "")])
		var t1 := Time.get_ticks_msec()
		var view := _open_cave(info)
		await view.loaded
		print("%s loaded in %.1f s" % [id, (Time.get_ticks_msec() - t1) / 1000.0])
		await _wait(1.0)
		_show_menu()
		await _wait(0.5)
	for e in store.caves():
		print("  %-16s %s" % [e["id"], e["state"]])
	get_tree().quit(0)


# ---- .cave files -------------------------------------------------------------

func _open_and_play(path: String) -> void:
	store.import_file(path)
	var r: Array = await store.import_finished
	if r[1] == "" and current and current.get_script() == MenuScript:
		_open_cave(store.installed_info(r[0]))


func _test_open(path: String) -> void:
	var t0 := Time.get_ticks_msec()
	store.import_file(path)
	var r: Array = await store.import_finished
	print("open %s -> id '%s' error '%s' in %.1f s" % [path.get_file(), r[0], r[1], (Time.get_ticks_msec() - t0) / 1000.0])
	if r[1] != "":
		get_tree().quit(2)
		return
	var view := _open_cave(store.installed_info(r[0]))
	await view.loaded
	print("%s loaded, state in menu: %s" % [r[0], store.caves().filter(func(e): return e["id"] == r[0])[0]["state"]])
	get_tree().quit(0)


func _test_unlock(spec: String) -> void:
	var file := spec.left(spec.rfind(":"))
	var pw := spec.substr(spec.rfind(":") + 1)
	store.import_file(file)
	var r: Array = await store.import_finished
	print("open %s -> id '%s' error '%s'" % [file.get_file(), r[0], r[1]])
	if r[1] != "":
		get_tree().quit(2)
		return
	print("locked: %s  stored files: %s" % [store.is_locked(r[0]), DirAccess.get_files_at(CaveStore.USER_CAVES.path_join(r[0]))])
	var t0 := Time.get_ticks_msec()
	store.unlock(r[0], pw, false)
	var u: Array = await store.unlocked
	print("unlock with '%s': error '%s' in %.1f s" % [pw, u[2], (Time.get_ticks_msec() - t0) / 1000.0])
	if u[2] != "":
		get_tree().quit(3)
		return
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--map-to="):
			_test_map(u[1], arg.trim_prefix("--map-to="))
			return
	var view := _open_cave(u[1])
	await view.loaded
	print("%s loaded from memory; files on disk: %s" % [r[0], DirAccess.get_files_at(CaveStore.USER_CAVES.path_join(r[0]))])
	get_tree().quit(0)


# ---- fly-through test (streaming) -------------------------------------------

## The in-app map maker: plan, level slider, cuts, pin and page, as a user would make them.
## Prints times and how smooth the game stayed, and saves pictures and the map files to folder.
## Leaves no cuts or pins behind.
func _test_map(cave: Dictionary, folder: String) -> void:
	var rounds := 1
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--rounds="):
			rounds = int(arg.trim_prefix("--rounds="))
	cave = cave.duplicate()
	cave["id"] = cave["id"] + "-maptest"
	DirAccess.remove_absolute(MapNotes.path_for(cave))
	DirAccess.make_dir_recursive_absolute(folder)
	var view := _open_cave(cave)
	await view.loaded
	await _wait(3.0)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	view._need_map()
	var m = view.map
	m.mapper.finished.connect(func(tag, r): print("  %s: %.2f s, %d outlines, box %s %s" % [
			tag, r["seconds"], r.get("lines", []).size(), r.get("box", ""), r.get("error", r.get("point", ""))]))
	await _map_wait(m, "plan")
	await _test_auto_map(view, m, folder)
	view.cut_here()
	await _map_wait(m, "cut where you are")
	view.map.mapper.pick("pick", view.camera.global_position, -view.camera.global_transform.basis.z)
	view._pin_text = "Test pin"
	await _map_wait(m, "pin")
	await _save(folder.path_join(cave["id"] + "_flying.png"))
	view.toggle_map()
	await _wait(0.3)
	var box: Rect2 = m.plan["box"]
	for i in 3 * rounds:             # across the cave's short side at several places
		var f := (i % 3 + 1) / 4.0
		var long_x := box.size.x > box.size.y
		var c := box.position + box.size * (Vector2(f, 0.5) if long_x else Vector2(0.5, f))
		var h := (Vector2(0, box.size.y) if long_x else Vector2(box.size.x, 0)) * 0.55
		m.add_cut("section", Vector3(c.x - h.x, 0, c.y - h.y), Vector3(c.x + h.x, 0, c.y + h.y))
	await _map_wait(m, "%d cuts" % (3 * rounds))
	var p := box.position
	m.add_cut("side", Vector3(p.x, 0, box.get_center().y) if box.size.x > box.size.y else Vector3(box.get_center().x, 0, p.y),
			Vector3(box.end.x, 0, box.get_center().y) if box.size.x > box.size.y else Vector3(box.get_center().x, 0, box.end.y))
	await _map_wait(m, "side view")
	await _save(folder.path_join(cave["id"] + "_map.png"))
	m.save(folder)
	var r: Array = await m.saved
	print(r)
	m._show_page.button_pressed = true
	m._toggle_page()
	await _wait(0.2)
	await _save(folder.path_join(cave["id"] + "_page.png"))
	m._show_page.button_pressed = false
	m._toggle_page()
	m.set_band(Vector2(m.mapper.lo.y, lerpf(m.mapper.lo.y, m.mapper.hi.y, 0.4)))
	await _wait(0.2)
	await _map_wait(m, "lower levels")
	await _save(folder.path_join(cave["id"] + "_lower.png"))
	await _test_map_input(view, m, folder)
	# what was saved comes back the same
	var again := MapNotes.new()
	again.open(cave)
	print("notes kept: %s" % (again.cuts.size() == m.notes.cuts.size() and again.pins.size() == m.notes.pins.size() and again.pins.size() == 3))
	var raw := FileAccess.get_file_as_bytes(MapNotes.path_for(cave)).get_string_from_ascii()
	print("notes file %s, readable as text: %s" % [MapNotes.path_for(cave), raw.contains("pins")])
	DirAccess.remove_absolute(MapNotes.path_for(cave))
	get_tree().quit(0)


## Opening the map the first time makes all of it. Leaves no cuts.
func _test_auto_map(view, m, folder: String) -> void:
	var id: String = view.cave["id"]
	var t0 := Time.get_ticks_msec()
	view.toggle_map()
	await m.auto_done
	var n: int = m.notes.cuts.size()
	print("automatic map: %d cuts in %.2f s, asked for %d cross-sections" % [n, (Time.get_ticks_msec() - t0) / 1000.0, m.notes.opts["count"]])
	_check("the first look makes a map with a side view", n > 1 and m.notes.cuts[-1]["kind"] == "side" and m.views.size() == n)
	await _wait(0.2)
	await _save(folder.path_join(id + "_auto.png"))
	m._show_page.button_pressed = true
	m._toggle_page()
	await _wait(0.2)
	await _save(folder.path_join(id + "_auto_page.png"))
	m._show_page.button_pressed = false
	m._toggle_page()
	var mine: Dictionary = m.notes.cuts[0]
	m._flip(mine)
	await _map_wait(m, "flip")
	var at: Vector3 = mine["a"]
	m.auto_map(2)
	await m.auto_done
	_check("more cuts gives more, and keeps the one you changed",
			m.notes.cuts.size() > n and m.notes.cuts.has(mine) and mine["a"] == at)
	var names: Array = m.notes.cuts.map(func(c): return c["name"])
	_check("every cut has its own letter", names.all(func(x): return names.count(x) == 1))
	for c in m.notes.cuts.duplicate():
		m._delete_cut(c)
	view.toggle_map()
	view.toggle_map()
	await _wait(0.2)
	_check("cuts you deleted stay deleted", m.notes.cuts.is_empty() and m._placer == null)
	view.toggle_map()


## Minimap and marks, with real key presses: fly a little, leave marks, take one away, change size.
## Saves pictures to folder. Leaves no marks behind.
func _test_minimap(cave: Dictionary, folder: String) -> void:
	cave = cave.duplicate()
	cave["id"] = cave["id"] + "-minitest"
	DirAccess.remove_absolute(MapNotes.path_for(cave))
	DirAccess.make_dir_recursive_absolute(folder)
	var view := _open_cave(cave)
	await view.loaded
	var t0 := Time.get_ticks_msec()
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	var mm = view.minimap
	_check("the cave opens in flashlight mode", not view.lit and view._lamp.visible and not view._sun.visible)
	await _key(KEY_F)
	_check("F lights the whole cave", view.lit and not view._lamp.visible)
	await _key(KEY_F)
	var was: int = view.camera.mode
	await _key(KEY_G)
	_check("G switches flight mode, not the light", view.camera.mode != was and not view.lit)
	var cfg := ConfigFile.new()
	cfg.load("user://settings.cfg")
	var fresh := not cfg.has_section_key("view", "level_gauge_upright") and not cfg.has_section_key("view", "level_gauge_starfighter")
	var sf: bool = view._hud.shows_horizon()
	if fresh:
		_check("with nothing saved, Starfighter shows the level gauge", sf)
	await _key(KEY_G)
	if fresh:
		_check("and Upright does not", not view._hud.shows_horizon())
	var lv: bool = view._hud.level
	await _key(KEY_L)
	cfg = ConfigFile.new()
	cfg.load("user://settings.cfg")
	_check("L switches the level gauge for this flight mode and remembers it", view._hud.shows_horizon() != lv and cfg.get_value("view", "level_gauge_upright") == not lv)
	await _key(KEY_G)
	_check("Starfighter keeps its own setting", view._hud.shows_horizon() == sf)
	await _key(KEY_G)
	await _wait(0.1)
	await _save(folder.path_join(cave["id"] + "_level.png"))
	await _key(KEY_ESCAPE)
	var lb: Vector2 = view._level_button.global_position + view._level_button.size / 2
	await _drag_mouse(lb, lb)
	await _wait(0.1)
	_check("the pause menu button switches it back", view._hud.level == lv and view._level_button.text == "Level gauge (Upright): %s" % ("on" if lv else "off"))
	await _save(folder.path_join(cave["id"] + "_pause_level.png"))
	await _key(KEY_ESCAPE)
	var had: bool = view._hud.compass
	await _key(KEY_K)
	cfg = ConfigFile.new()
	cfg.load("user://settings.cfg")
	_check("K switches the compass and remembers it", view._hud.compass != had and cfg.get_value("view", "compass") == not had)
	await _wait(0.1)
	await _save(folder.path_join(cave["id"] + "_compass.png"))
	await _key(KEY_ESCAPE)
	var cb: Vector2 = view._compass_button.global_position + view._compass_button.size / 2
	await _drag_mouse(cb, cb)
	await _wait(0.1)
	_check("the pause menu button switches it back", view._hud.compass == had and view._compass_button.text == ("Compass: on" if had else "Compass: off"))
	await _key(KEY_ESCAPE)
	_check("the minimap is there when the cave opens", mm != null and mm.visible)
	if mm == null:
		get_tree().quit(1)
		return
	await _key(KEY_F1)
	_check("F1 shows the list of keys", view._help.visible)
	await _wait(0.1)
	await _save(folder.path_join(cave["id"] + "_help.png"))
	await _key(KEY_ESCAPE)
	_check("Esc closes the list, not the game", not view._help.visible and not get_tree().paused)
	await _key(KEY_F1)
	await _key(KEY_F1)
	_check("F1 closes it too", not view._help.visible)
	while mm._all.is_empty() or mm._level.is_empty():
		await get_tree().process_frame
	print("minimap drawn within %.1f s of the start (whole cave %d outlines, your level %d), map box %s" % [
		(Time.get_ticks_msec() - t0) / 1000.0, mm._all["lines"].size(), mm._level["lines"].size(), mm._all["box"]])
	await _wait(0.5)
	print("flying with the minimap: %.0f fps" % await _measure_fps(2.0))
	await _save(folder.path_join(cave["id"] + "_minimap.png"))
	var cam: Camera3D = view.camera
	await _key(KEY_B)
	var start := cam.global_position
	cam.global_position += -cam.global_transform.basis.z * 6.0
	await _wait(0.2)
	await _key(KEY_B)
	cam.rotation.y += deg_to_rad(70)
	cam.global_position += -cam.global_transform.basis.z * 5.0
	await _wait(0.3)
	await _key(KEY_B)
	_check("B leaves marks 1, 2, 3", view.map.notes.marks.map(func(m): return m["n"]) == [1, 2, 3])
	await _wait(0.5)
	await _save(folder.path_join(cave["id"] + "_marks.png"))
	cam.global_position = start + Vector3(0.5, 0, 0)
	await _wait(0.1)
	await _key_shift(KEY_B)
	_check("Shift+B takes away the nearest mark (1)", view.map.notes.marks.map(func(m): return m["n"]) == [2, 3])
	await _key(KEY_B)
	_check("the next mark gets a new number (4)", view.map.notes.marks[-1]["n"] == 4)
	_check("the trail shows where you flew", mm.trail.size() > 2)
	await _key_shift(KEY_N)
	await _wait(0.1)
	_check("Shift+N clears the trail, not the marks or the size", mm.trail.size() == 1 and view.map.notes.marks.size() == 3 and mm.size_index == 0)
	cam.global_position += Vector3(3, 0, 0)
	await _wait(0.1)
	_check("the trail starts again", mm.trail.size() == 2)
	await _key(KEY_ESCAPE)
	await _wait(0.3)
	await _save(folder.path_join(cave["id"] + "_pause.png"))
	var clear: Button = view._pause.find_children("*", "Button", true, false).filter(func(b): return b.text == "Clear trail")[0]
	var at: Vector2 = clear.global_position + clear.size / 2
	await _drag_mouse(at, at)
	await _wait(0.1)
	_check("the pause menu button clears it and goes back to the cave", mm.trail.size() == 1 and not get_tree().paused)
	await _key(KEY_N)
	_check("N makes it bigger", mm.visible and mm.size_index == 1)
	await _wait(0.3)
	await _save(folder.path_join(cave["id"] + "_minimap_big.png"))
	await _key(KEY_N)
	_check("N again hides it", not mm.visible)
	await _key(KEY_N)
	_check("and N shows it again", mm.visible and mm.size_index == 0)
	await _key(KEY_M)
	_check("the big map hides the minimap", not mm.visible and view.map.visible)
	if not view.map.notes.opts["made"] or view.map.mapper.busy():
		await view.map.auto_done
	_check("the big map draws itself, with cross-sections", view.map.plan["lines"].size() > 0 and view.map.views.size() > 1)
	await _wait(0.5)
	await _save(folder.path_join(cave["id"] + "_map_marks.png"))
	await _key(KEY_M)
	_check("closing the map shows it again", mm.visible)
	var again := MapNotes.new()
	again.open(cave)
	_check("marks are saved with the map notes", again.marks.size() == 3)
	DirAccess.remove_absolute(MapNotes.path_for(cave))
	get_tree().quit(0)


func _key_shift(code: Key) -> void:
	for down in [true, false]:
		var e := InputEventKey.new()
		e.keycode = code
		e.physical_keycode = code
		e.shift_pressed = true
		e.pressed = down
		Input.parse_input_event(e)
		await get_tree().process_frame
	await get_tree().process_frame


## The same things again with real key presses and mouse drags.
func _test_map_input(view, m, folder: String) -> void:
	m.set_band(Vector2(m.mapper.lo.y, m.mapper.hi.y))
	await _wait(0.3)
	await _map_wait(m, "all levels")
	m.fit()
	var n: int = m.notes.cuts.size()
	m._set_tool(m.Tool.SECTION)
	var mid: Vector2 = m._xf * m.plan["box"].get_center()
	await _drag_mouse(mid + Vector2(0, -320), mid + Vector2(0, 320))
	await _map_wait(m, "dragged cut")
	_check("dragging a line makes a cut", m.notes.cuts.size() == n + 1)
	_check("and goes back to Move", m._tool == m.Tool.MOVE)
	var c: Dictionary = m._cut(m.selected)
	var before: Vector3 = c["b"]
	await _drag_mouse(m._screen(c["b"]), m._screen(c["b"]) + Vector2(60, 0))
	await _map_wait(m, "dragged end")
	_check("dragging an end moves it", c["b"].distance_to(before) > 0.01)
	var at: Vector2 = m._xf.origin
	await _drag_mouse(Vector2(60, 860), Vector2(160, 800))
	_check("dragging the paper moves it", (m._xf.origin - at).distance_to(Vector2(100, -60)) < 1.0)
	var bar: Control = m._levels
	var g: Vector2 = bar.global_position + bar.size / 2
	await _drag_mouse(Vector2(bar.global_position.x + bar.size.x - 12, g.y), g)
	_check("the slider lowers the top level", absf(m.band.y - (m.mapper.lo.y + m.mapper.hi.y) / 2) < 0.05 * (m.mapper.hi.y - m.mapper.lo.y))
	m.set_band(Vector2(m.mapper.lo.y, m.mapper.hi.y))
	await _wait(0.3)
	await _map_wait(m, "all levels")
	await _key(KEY_M)
	_check("M closes the map", not m.visible and view.camera.is_processing())
	n = m.notes.cuts.size()
	await _key(KEY_X)
	await _map_wait(m, "X")
	_check("X cuts where you are", m.notes.cuts.size() == n + 1)
	n = m.notes.pins.size()
	await _key(KEY_P)
	await _wait(0.2)
	for k in "max":                   # letters that are also keys of the game
		await _key(OS.find_keycode_from_string(k.to_upper()), k)
	_check("typing a note does not press game keys", not m.visible and view._pin_box != null)
	await _save(folder.path_join(view.cave["id"] + "_pin.png"))
	await _key(KEY_ENTER)
	await _map_wait(m, "P")
	_check("P and Enter add the note", m.notes.pins.size() == n + 1 and m.notes.pins[-1]["text"] == "max")
	await _key(KEY_P)
	await _wait(0.2)
	await _key(KEY_ESCAPE)
	_check("Esc cancels the pin, not the game", view._pin_box == null and not get_tree().paused and m.notes.pins.size() == n + 1)
	await _key(KEY_P)
	await _wait(0.2)
	var word: Control = view._pin_box.find_children("*", "Button", true, false)[0]
	await _drag_mouse(word.global_position + word.size / 2, word.global_position + word.size / 2)
	await _map_wait(m, "P")
	_check("clicking a word adds it", m.notes.pins[-1]["text"] == "Pit" and view._pin_box == null)
	await _key(KEY_M)
	var edit: LineEdit = m._pin_list.find_children("*", "LineEdit", true, false)[0]
	edit.grab_focus()
	edit.caret_column = 99
	await _key(KEY_M, "m")
	_check("typing m in a pin name stays in the map", m.visible and m.notes.pins[0]["text"].ends_with("m"))
	await _key(KEY_ESCAPE)
	if m.visible:
		await _key(KEY_ESCAPE)
	_check("Esc closes the map, not the game", not m.visible and not get_tree().paused)


func _check(what: String, ok: bool) -> void:
	print("%s  %s" % ["ok  " if ok else "FAIL", what])


func _key(code: Key, letter := "") -> void:
	for down in [true, false]:
		var e := InputEventKey.new()
		e.keycode = code
		e.physical_keycode = code
		e.unicode = letter.unicode_at(0) if letter != "" and down else 0
		e.pressed = down
		Input.parse_input_event(e)
		await get_tree().process_frame
	await get_tree().process_frame


## Press, move in steps, let go. Positions are in UI units.
func _drag_mouse(a: Vector2, b: Vector2) -> void:
	var t := get_viewport().get_screen_transform()
	var last := a
	for i in 8:
		var e: InputEvent
		var p := b if i > 5 else a.lerp(b, maxf(i - 1, 0) / 4.0)
		if i in [1, 7]:
			e = InputEventMouseButton.new()
			e.button_index = MOUSE_BUTTON_LEFT
			e.pressed = i == 1
			p = a if i == 1 else b
		else:
			e = InputEventMouseMotion.new()
			e.relative = t.basis_xform(p - last)
			e.button_mask = MOUSE_BUTTON_MASK_LEFT if i > 1 else 0
		e.position = t * p
		e.global_position = e.position
		last = p
		Input.parse_input_event(e)
		await get_tree().process_frame


func _map_wait(m, what: String) -> void:
	var worst := 0.0
	var t0 := Time.get_ticks_usec()
	var last := t0
	while m.mapper.busy():
		await get_tree().process_frame
		worst = maxf(worst, (Time.get_ticks_usec() - last) / 1000.0)
		last = Time.get_ticks_usec()
	print("%s: %.2f s, longest frame meanwhile %.1f ms" % [what, (last - t0) / 1e6, worst])
	await get_tree().process_frame
	await get_tree().process_frame


const SLOW_MS := 11.1


## Pitch and yaw at a path point, looking towards the point after next.
func _heading(pts: PackedVector3Array, i: int) -> Vector2:
	var d := pts[mini(i + 2, pts.size() - 1)] - pts[i]
	if i == pts.size() - 1:
		d = pts[i] - pts[i - 1]
	d = d.normalized()
	return Vector2(asin(clampf(d.y, -1.0, 1.0)), atan2(-d.x, -d.z))


func _test_fly(cave: Dictionary) -> void:
	var path_file := ""
	var speed := 4.0
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--path="):
			path_file = arg.trim_prefix("--path=")
		elif arg.begins_with("--speed="):
			speed = float(arg.trim_prefix("--speed="))
	var pts := PackedVector3Array()
	for line in FileAccess.get_file_as_string(path_file).split("\n", false):
		var v := line.split_floats(",")
		if v.size() == 3:
			pts.append(Vector3(v[0], v[1], v[2]))
	cave = cave.duplicate()
	cave["start_position"] = [pts[0].x, pts[0].y, pts[0].z]
	var d0 := (pts[1] - pts[0]).normalized()
	cave["start_look"] = [d0.x, d0.y, d0.z]
	var t0 := Time.get_ticks_msec()
	var view := _open_cave(cave)
	await view.loaded
	print("load time: %.1f s" % ((Time.get_ticks_msec() - t0) / 1000.0))
	view.hide_overlay()
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	var cam: Camera3D = view.camera
	cam.set_process(false)       # we steer it
	cam.set_process_input(false)
	var total := 0.0
	for i in range(1, pts.size()):
		total += pts[i].distance_to(pts[i - 1])
	var frames := PackedFloat32Array()
	var vram_peak := 0
	var slow := []               # frames over SLOW_MS: what each part of the frame took
	var blame := {}
	var vp := get_viewport().get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(vp, true)
	var seg := 0
	var along := 0.0
	var last := Time.get_ticks_usec()
	var start := last
	while seg < pts.size() - 1:
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		var dt := (now - last) / 1e6
		last = now
		frames.append(dt * 1000.0)
		if view.streamer:
			# this frame's time covers the streamer work and drawing done since the last process_frame
			var row := [frames.size(), dt * 1000.0]
			row.append_array(view.streamer.last_steps)
			row.append(RenderingServer.viewport_get_measured_render_time_cpu(vp))
			row.append(RenderingServer.viewport_get_measured_render_time_gpu(vp))
			if dt * 1000.0 > SLOW_MS:
				slow.append(row)
		if dt * 1000.0 > 100.0:
			print("long frame %.0f ms at %.0f s, segment %d" % [dt * 1000.0, (now - start) / 1e6, seg])
		along += speed * dt
		while seg < pts.size() - 1 and along > pts[seg].distance_to(pts[seg + 1]):
			along -= pts[seg].distance_to(pts[seg + 1])
			seg += 1
		if seg >= pts.size() - 1:
			break
		var dir := (pts[seg + 1] - pts[seg]).normalized()
		var p := pts[seg] + dir * along
		cam.global_position = p
		# turn steadily from one path point's heading to the next (as the Unreal test flight does);
		# pointing along each stretch made the view jump at every point
		var h0 := _heading(pts, seg)
		var h1 := _heading(pts, seg + 1)
		var f := along / maxf(pts[seg].distance_to(pts[seg + 1]), 1e-6)
		cam.rotation = Vector3(lerpf(h0.x, h1.x, f), lerp_angle(h0.y, h1.y, f), 0.0)
		vram_peak = maxi(vram_peak, RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED))
	var secs := (Time.get_ticks_usec() - start) / 1e6
	var sorted := frames.duplicate()
	sorted.sort()
	var n := sorted.size()
	print("flew %.0f m in %.1f s: %d frames, avg %.0f fps, median %.2f ms, 99%% %.2f ms, worst %.1f ms, frames over 16.7 ms: %d, peak video memory %.0f MB" % [
		total, secs, n, n / secs, sorted[n / 2], sorted[int(n * 0.99)], sorted[n - 1],
		sorted.size() - sorted.bsearch(16.7), vram_peak / 1e6])
	var over := [0, 0, 0, 0]
	for f in frames:
		for k in 4:
			if f > [8.33, 11.1, 16.7, 33.3][k]:
				over[k] += 1
	print("frames over 8.3 / 11.1 / 16.7 / 33.3 ms: %s" % str(over))
	if not slow.is_empty():
		var names := ["choose", "hand over", "start", "free", "draw cpu", "draw gpu"]
		for row in slow:
			var top := 2
			for k in range(2, 8):
				if row[k] > row[top]:
					top = k
			blame[names[top - 2]] = blame.get(names[top - 2], 0) + 1
		print("frames over %.1f ms, by their slowest part: %s" % [SLOW_MS, str(blame)])
		slow.sort_custom(func(a, b): return a[1] > b[1])
		print("worst frames (frame, ms, choose, hand over, start, free, draw cpu, draw gpu):")
		for row in slow.slice(0, 25):
			print("  %d  %.1f  %.1f  %.1f  %.1f  %.1f  %.1f  %.1f" % row)
	if view.streamer:
		for arg in OS.get_cmdline_user_args():
			if arg == "--pop-check":
				await _pop_check(view, cam, pts)
		var st: Dictionary = view.streamer.stats
		print("tiles: %d loads, avg %.0f ms per load (worker), now [none, L0, L1, L2] = %s, budget use %.0f MB" % [
			st["loads"], st["load_ms"] / maxf(st["loads"], 1),
			str(view.streamer.level_counts()), view.streamer.used_bytes / 1e6])
		print("pop-in: near tiles (< 30 m) missing for %.2f tile-seconds, coarser than wanted for %.1f tile-seconds; slowest level update %.2f ms" % [
			st["hole_s"], st["coarse_s"], st["update_ms_max"]])
		print("slowest per-frame steps: apply %.2f ms, start %.2f ms, free %.2f ms" % [st.get("apply_ms_max", 0), st.get("start_ms_max", 0), st.get("free_ms_max", 0)])
	get_tree().quit(0)


## How visible are detail changes? Go back along the path, stop every few metres and stand
## still: whatever changes in the picture from one frame to the next is detail popping in.
func _pop_check(view, cam: Camera3D, pts: PackedVector3Array) -> void:
	var jumps := PackedFloat32Array()
	var biggest := PackedFloat32Array()
	for i in range(0, mini(pts.size() - 1, 240), 2):
		var h := _heading(pts, i)
		cam.global_position = pts[i]
		cam.rotation = Vector3(h.x, h.y, 0.0)
		await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var prev: Image = null
		var top := 0.0
		var t0 := Time.get_ticks_msec()
		while Time.get_ticks_msec() - t0 < 1500:
			await RenderingServer.frame_post_draw
			var img := get_viewport().get_texture().get_image()
			img.convert(Image.FORMAT_RGB8)
			img.resize(480, 270, Image.INTERPOLATE_BILINEAR)
			if prev:
				var d: float = img.compute_image_metrics(prev, true)["root_mean_squared"]
				jumps.append(d)
				top = maxf(top, d)
			prev = img
		biggest.append(top)
	jumps.sort()
	biggest.sort()
	print("pop check: %d stops, %d frames; biggest one-frame picture change per stop (0-255, RMS): median %.2f, 90%% %.2f, worst %.2f; frames changing more than 1.0: %d" % [
		biggest.size(), jumps.size(), biggest[biggest.size() / 2], biggest[int(biggest.size() * 0.9)], biggest[-1],
		jumps.size() - jumps.bsearch(1.0)])


## Diagnostic: can this build block-compress textures for the GPU? (prints and quits)
func _probe_textures(file: String) -> void:
	print("renderer: ", RenderingServer.get_current_rendering_method(), "  exported: ", OS.has_feature("template"))
	var img := Image.load_from_file(file)
	img.generate_mipmaps()
	var t0 := Time.get_ticks_msec()
	var err := img.compress(Image.COMPRESS_S3TC)
	print("compress: %s, compressed %s, %d ms" % [error_string(err), img.is_compressed(), Time.get_ticks_msec() - t0])
	get_tree().quit(0)
