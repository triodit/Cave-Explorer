extends Node
## --test-fun=ID:FOLDER: plays each fun mode by itself and checks that it works.
## [--walk=SECONDS] how long to wander about (default 30)

var main
var fails := 0


func check(what: String, ok: bool) -> void:
	print("%s  %s" % ["ok  " if ok else "FAIL", what])
	fails += 0 if ok else 1


func run(cave: Dictionary, folder: String) -> void:
	var id: String = cave["id"]
	cave = cave.duplicate()
	cave["id"] = id + "-funtest"
	var notes := MapNotes.path_for(cave)
	DirAccess.remove_absolute(notes)
	var secs := 30.0
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--walk="):
			secs = float(arg.trim_prefix("--walk="))
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)

	# ---- walk
	var v = await _open(cave, "walk")
	check("walk: standing on the floor", v.walker.is_on_floor() or v.walker.standing)
	await main._wait(1.0)
	check("walk: still on the floor a second later", v.walker.is_on_floor())
	await main._save(folder.path_join(id + "_walk.png"))
	await _wander(v, secs)
	print("  collision: ", v.rock.stats)
	var at: Vector3 = v.camera.global_position
	v.set_fun_start()
	v.fly_from_here()
	await main._wait(0.3)
	check("walk: back to flying", v.walker == null and v.camera.is_processing())
	v.walk_from_here()
	await v.walker.ready_to_walk
	check("walk: on foot again near the same place", v.walker.global_position.distance_to(at) < 3.0)
	var n := MapNotes.new()
	n.open(cave)
	check("start point is kept", n.start != null and n.start["pos"].distance_to(at) < 0.01)

	# ---- scanner
	v = await _open(cave, "scanner")
	var feet: Vector3 = v.walker.global_position
	check("scanner: starts at the spot set", Vector2(feet.x - at.x, feet.z - at.z).length() < 4.5)
	check("scanner: the cave itself is not drawn", v.streamer.used_bytes == 0)
	while not v.rock.is_ready(10.0):
		await get_tree().process_frame
	await main._save(folder.path_join(id + "_scan_before.png"))
	v.scanner.full_colour = true
	v.scanner.painting = true
	await _frames("scanner: painting", 3.0)
	v.scanner.painting = false
	print("  rays: %d, %.2f us each, worst step %.1f ms, new block %.1f ms" % [v.scanner.stats["rays"], 1000.0 * v.scanner.stats["ms"] / v.scanner.stats["rays"], v.scanner.stats["ms_max"], v.scanner.stats.get("block_ms", 0.0)])
	check("scanner: painting makes dots", v.scanner.dots > 5000)
	await main._save(folder.path_join(id + "_scan_paint.png"))
	var t0 := Time.get_ticks_msec()
	v.scanner.sweep()
	while v.scanner.sweep_at >= 0.0:
		await get_tree().process_frame
	print("  sweep: %.1f s, %d dots now" % [(Time.get_ticks_msec() - t0) / 1000.0, v.scanner.dots])
	await main._wait(2.5)
	await main._save(folder.path_join(id + "_scan_sweep.png"))
	v.scanner.set_full_colour(false)
	await main._wait(1.2)
	await main._save(folder.path_join(id + "_scan_rainbow.png"))
	v.scanner.set_full_colour(true)
	for i in 10:
		v.walker._yaw += TAU / 10.0
		v.walker._pitch = 0.0
		await main._wait(0.1)
		v.scanner.sweep()
		while v.scanner.sweep_at >= 0.0:
			await get_tree().process_frame
	await _frames("scanner: %d dots" % v.scanner.dots, 2.0)
	await main._wait(2.5)
	await main._save(folder.path_join(id + "_scan_full.png"))
	print("  collision: ", v.rock.stats)

	# ---- real keys and mouse
	var w: CaveWalker = v.walker
	var was := w.global_position
	_key(KEY_W, true)
	await main._wait(1.2)
	var moved := w.global_position.distance_to(was)
	_key(KEY_W, false)
	_key(KEY_S, true)
	await main._wait(1.5)
	_key(KEY_S, false)
	check("keys: W and S walk", moved > 0.1)
	_key(KEY_C, true)
	await main._wait(0.8)
	check("keys: C crouches", w._height <= CaveWalker.CROUCH + 0.01)
	_key(KEY_C, false)
	var full: bool = v.scanner.full_colour
	_key(KEY_T, true)
	_key(KEY_T, false)
	await main._wait(0.2)
	var kept := MapNotes.new()
	kept.open(cave)
	check("keys: T changes the colours, and it is remembered", v.scanner.full_colour != full and kept.scan_colour == v.scanner.full_colour and kept.start != null)
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	var dots: int = v.scanner.dots
	_click(MOUSE_BUTTON_LEFT, true)
	await main._wait(0.5)
	_click(MOUSE_BUTTON_LEFT, false)
	await main._wait(0.1)
	check("mouse: holding the button scans", v.scanner.dots > dots)
	_click(MOUSE_BUTTON_RIGHT, true)
	_click(MOUSE_BUTTON_RIGHT, false)
	await main._wait(0.1)
	check("mouse: right button sweeps", v.scanner.sweep_at >= 0.0)
	_key(KEY_M, true)
	_key(KEY_M, false)
	await main._wait(0.2)
	check("keys: no map in the dark", v.map == null)
	_key(KEY_ESCAPE, true)
	_key(KEY_ESCAPE, false)
	await main._wait(0.2)
	check("keys: Esc pauses", get_tree().paused and v._pause.visible)
	_key(KEY_ESCAPE, true)
	_key(KEY_ESCAPE, false)
	await main._wait(0.2)

	# ---- explorer
	v = await _open(cave, "explorer")
	var e: CaveExplorer = v.explorer
	await main._wait(1.5)
	await main._save(folder.path_join(id + "_explorer.png"))
	e.lamp_on = false
	await main._wait(0.3)
	await main._save(folder.path_join(id + "_explorer_red.png"))
	for i in 3:
		v.walker._yaw += 0.5 * (i - 1)
		await main._wait(0.1)
		e.throw_stick()
	v.walker._pitch = -0.6
	await main._wait(0.1)
	e.put_candle()
	await main._wait(3.0)
	v.walker._pitch = -0.25
	await main._wait(0.3)
	await main._save(folder.path_join(id + "_explorer_glow.png"))
	await main._wait(3.0)
	var lying: int = e.glows.filter(func(g): return g["kind"] == "stick" and g["node"].global_position.distance_to(v.walker.global_position) < 15.0).size()
	check("explorer: sticks lie nearby, and any that fell out came back (%d lie, %d left)" % [lying, e.sticks], lying > 0 and e.sticks + lying == 10)
	for g in e.glows:
		print("    %s lies %.1f m away, %.1f m up" % [g["kind"], g["node"].global_position.distance_to(v.walker.global_position), g["node"].global_position.y - v.walker.global_position.y])
	check("explorer: candle placed", e.candles == 4)
	e.lamp_on = true
	e.charge = 0.0
	await main._wait(0.2)
	check("explorer: a dead battery puts the lamp out", not v._lamp.visible)
	e.swap_battery()
	await main._wait(0.2)
	check("explorer: a fresh battery brings it back", v._lamp.visible and e.batteries == 0)
	await _wander(v, secs)
	print("  floor cells reached %d of %d, supplies lying about %d, picked up %d" % [e._reached.size(), e._floor.size(), e.supplies.size(), e.found])
	for s in e.supplies:
		print("    %s %.1f m away" % [s["kind"], s["pos"].distance_to(v.walker.global_position)])
	if not e.supplies.is_empty():
		var s: Dictionary = e.supplies[0]
		v.walker.set_physics_process(false)
		v.walker.global_position = s["pos"]
		await main._wait(0.2)
		check("explorer: walking over a supply takes it", not e.supplies.has(s))
	DirAccess.remove_absolute(notes)
	print("failed checks: %d" % fails)
	main._clear()
	await main._wait(0.5)
	get_tree().quit(1 if fails else 0)


func _key(code: Key, down: bool) -> void:
	var e := InputEventKey.new()
	e.keycode = code
	e.physical_keycode = code
	e.pressed = down
	Input.parse_input_event(e)


func _click(button: MouseButton, down: bool) -> void:
	var e := InputEventMouseButton.new()
	e.button_index = button
	e.pressed = down
	e.position = Vector2(800, 450)
	e.global_position = e.position
	Input.parse_input_event(e)


func _open(cave: Dictionary, mode: String) -> Node:
	cave = cave.duplicate()
	cave["_fun"] = mode
	var t0 := Time.get_ticks_msec()
	var v = main._open_cave(cave)
	await v.loaded
	v._hud._flash.visible = false       # no help text over the pictures
	if not v.walker.standing:
		print("no floor to stand on in this cave; message shown: ", v._status.visible)
		get_tree().quit(0)
		await get_tree().create_timer(60.0).timeout
	if mode != "walk":                   # face into the cave, not out of an open end
		var lo: Array = cave["bounds_min"]
		var hi: Array = cave["bounds_max"]
		var to: Vector3 = (MapNotes._v(lo) + MapNotes._v(hi)) / 2.0 - v.walker.global_position
		v.walker.turn_to(Vector3(to.x, 0, to.z).normalized())
	print("%s: ready in %.1f s at %s" % [mode, (Time.get_ticks_msec() - t0) / 1000.0, v.walker.global_position])
	return v


## Walk ahead, turn when stuck, climb now and then: like a player who does not look at the map.
func _wander(v, secs: float) -> void:
	var w: CaveWalker = v.walker
	var rng := RandomNumberGenerator.new()
	rng.seed = 5
	var yaw: float = w._yaw
	var from: Vector3 = w.global_position
	var far := 0.0
	var walked := 0.0
	var falls: int = -w.rescues
	var seen: int = w.rescues
	var trail := []
	var low := CaveWalker.STAND
	var mark := from
	var last := from
	var since := 0.0
	var stuck := 0
	var ms := PackedFloat32Array()
	var t0 := Time.get_ticks_usec()
	var tick := t0
	while Time.get_ticks_usec() - t0 < secs * 1e6:
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		var dt := (now - tick) / 1e6
		ms.append(dt * 1000.0)
		tick = now
		since += dt
		w.drive = Vector3(-sin(yaw), 0, -cos(yaw))
		w._yaw = lerp_angle(w._yaw, yaw, 1.0 - exp(-4.0 * dt))
		var d := w.global_position.distance_to(last)
		walked += d if d < 1.0 else 0.0
		last = w.global_position
		if w.rescues > seen:
			seen = w.rescues
			print("  fell out near ", trail.filter(func(x): return x[3]).map(func(x): return x[1]).slice(-1))
		if trail.is_empty() or Engine.get_physics_frames() - trail[-1][0] >= 9:
			trail.append([Engine.get_physics_frames(), last.snappedf(0.01), w._height, w.is_on_floor(), w.drive_climb])
			if trail.size() > 24:
				trail.pop_front()
		far = maxf(far, from.distance_to(last))
		low = minf(low, w._height)
		if since > 0.8:
			if mark.distance_to(last) < 0.35:
				stuck += 1
				w.drive_climb = stuck % 3 == 2
				if not w.drive_climb:
					yaw += rng.randf_range(0.6, 2.4) * (1 if rng.randf() < 0.5 else -1)
			else:
				stuck = 0
				w.drive_climb = false
			mark = last
			since = 0.0
	w.drive = Vector3.ZERO
	w.drive_climb = false
	falls += w.rescues
	ms.sort()
	print("  wandered %.0f m in %.0f s, up to %.0f m from the start, put back %d times, lowest %.2f m" % [walked, secs, far, falls, low])
	print("  frames: median %.1f ms, 99%% %.1f ms, worst %.1f ms" % [ms[ms.size() / 2], ms[int(ms.size() * 0.99)], ms[-1]])
	check("wandering gets somewhere", walked > secs * 0.3)
	var back := true
	if falls > 0:
		back = w.global_position.y > w.streamer_floor() - 4.0
	check("whoever falls out through a gap is put back", back and far < 500.0)


func _frames(what: String, secs: float) -> void:
	var ms := PackedFloat32Array()
	var t0 := Time.get_ticks_usec()
	var tick := t0
	while tick - t0 < secs * 1e6:
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		ms.append((now - tick) / 1000.0)
		tick = now
	ms.sort()
	print("  %s: median %.1f ms, 99%% %.1f ms, worst %.1f ms" % [what, ms[ms.size() / 2], ms[int(ms.size() * 0.99)], ms[-1]])
