extends Node
## Automatic tests that work the real screens with real key presses and take pictures.
##   --test=all --scan=FILE --out=FOLDER          scan to .cave: import, build, edit, export
##   --test=open --cave=FILE --out=FOLDER [--password=]   change a finished cave
##   --test=cancel --scan=FILE --out=FOLDER       stop a build half way, then go on with it
##   --test=bad --scan=FILE --out=FOLDER          what the import screen says about a file, and the build if it can start
##   --test=home --out=FOLDER                     a picture of the first screen
##   --test=mark --project=FOLDER --out=FOLDER    the start arrow of a built project, from a little way off
## Prints PASS or FAIL lines and ends with exit code 0 or 1. Use --projects= so your own are left alone.

var app
var out := ""
var failed := 0


func run(which: String) -> void:
	out = _arg("out")
	DirAccess.make_dir_recursive_absolute(out)
	await get_tree().process_frame
	await call("_test_" + which)
	print("RESULT: %s" % ("all passed" if failed == 0 else "%d failed" % failed))
	get_tree().quit(1 if failed else 0)


func _arg(name: String, other := "") -> String:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--%s=" % name):
			return a.trim_prefix("--%s=" % name)
	return other


func check(ok: bool, what: String) -> void:
	print("%s  %s" % ["PASS" if ok else "FAIL", what])
	if not ok:
		failed += 1


func shot(name: String, wait := 0.4) -> void:
	await get_tree().create_timer(wait).timeout
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(out.path_join(name + ".png"))


func key(code: Key, ctrl := false) -> void:
	for down in [true, false]:
		var e := InputEventKey.new()
		e.keycode = code
		e.physical_keycode = code
		e.pressed = down
		e.ctrl_pressed = ctrl
		Input.parse_input_event(e)
		await get_tree().process_frame
		await get_tree().process_frame


func type(text: String) -> void:
	for ch in text:
		var e := InputEventKey.new()
		e.unicode = ch.unicode_at(0)
		e.pressed = true
		Input.parse_input_event(e)
		await get_tree().process_frame


func click(at: Vector2) -> void:
	for down in [true, false]:
		var e := InputEventMouseButton.new()
		e.button_index = MOUSE_BUTTON_LEFT
		e.position = get_viewport().get_screen_transform() * at
		e.global_position = e.position
		e.pressed = down
		Input.parse_input_event(e)
		await get_tree().process_frame
		await get_tree().process_frame


func press(text: String, under: Node = null) -> bool:
	for b in (under if under else app).find_children("*", "Button", true, false):
		if b.text.begins_with(text) and b.is_visible_in_tree() and not b.disabled and not b.is_queued_for_deletion():
			await click(b.get_global_rect().get_center())
			return true
	check(false, "there is a button \"%s\"" % text)
	return false


func until(test: Callable, seconds: float) -> bool:
	var end := Time.get_ticks_msec() + seconds * 1000.0
	while Time.get_ticks_msec() < end:
		if test.call():
			return true
		await get_tree().process_frame
	return false


func _is(script: String) -> bool:
	return app.current != null and app.current.get_script() != null and app.current.get_script().resource_path.get_file() == script


# ---------------------------------------------------------------- the tests

func _test_home() -> void:
	app.show_home()
	await shot("home")


func _test_mark() -> void:
	app.show_editor(CaveProject.open(_arg("project")))
	var e = app.current
	await until(func(): return e._loaded, 60)
	var at := _v(e.cave["start_position"])
	var look := _v(e.cave["start_look"])
	e.camera.global_position = at - look * 1.2 + look.cross(Vector3.UP) * 1.0 + Vector3(0, 0.5, 0)
	e.camera.look_at(at + look * 0.3)
	e.camera.sync_angles()
	await shot("start-arrow", 2.0)
	check(e._start_mark.visible, "the start arrow shows from a little way off")
	e.go_to_start()
	await shot("start-arrow-hidden", 1.0)
	check(not e._start_mark.visible, "and not when you are in it")

func _fill_import() -> void:
	app.show_new()
	await shot("1a-import-empty")
	app.current.take_file(_arg("scan"))
	var n = app.current
	check(n._build.disabled, "cannot build before the details are filled in")
	n._name.grab_focus()
	await type(_arg("name", "Test cave"))
	n._credit.grab_focus()
	await type(_arg("credit", "Test credit"))
	n._licence.select(0)
	n._licence.item_selected.emit(0)
	n._source.text = _arg("source")
	await shot("1-import")


func _test_all() -> void:
	app.show_home()
	await shot("0-home")
	await _fill_import()
	check(not app.current._build.disabled, "can build once everything is filled in")
	await press("Build the cave")
	check(_is("build_view.gd"), "the build screen opens")
	var t := Time.get_ticks_msec()
	var b = app.current
	var at := float(_arg("shot-at", "0.3"))
	var see: WeakRef = weakref(b)                       # the screen goes away when the build is done
	await until(func(): return _is("editor.gd") or see.get_ref() == null or see.get_ref()._bar.value > at, 3600)
	if _is("build_view.gd"):
		await shot("2-build", 0.0)
	await until(func(): return _is("editor.gd") or see.get_ref() != null and see.get_ref()._result.get_child_count() > 0, 7200)
	check(_is("editor.gd"), "the build ends in the editor (%.0f s)" % ((Time.get_ticks_msec() - t) / 1000.0))
	if not _is("editor.gd"):
		await shot("2-build-failed")
		return
	await _edit()
	await _export_both()


func _edit() -> void:
	var e = app.current
	check(await until(func(): return e._loaded, 60), "the cave opens in the editor")
	await shot("3-editor-first", 2.0)
	var before: int = e.tags.size()

	# fly with the real keys
	await click(Vector2(1000, 300))
	check(e.flying, "a click in the cave starts flying")
	var p: Vector3 = e.camera.global_position
	var w := InputEventKey.new()
	w.keycode = KEY_W
	w.physical_keycode = KEY_W
	w.pressed = true
	Input.parse_input_event(w)
	await get_tree().create_timer(0.6).timeout
	w = w.duplicate()
	w.pressed = false
	Input.parse_input_event(w)
	await get_tree().create_timer(0.5).timeout
	check(e.camera.global_position.distance_to(p) > 0.05, "W flies (%.2f m)" % e.camera.global_position.distance_to(p))

	# the start: a place and direction of our own
	e.camera.rotation = Vector3(deg_to_rad(-12), e.camera.rotation.y + deg_to_rad(50), 0)
	e.camera.sync_angles()
	var at: Vector3 = e.camera.global_position
	var look: Vector3 = -e.camera.global_transform.basis.z
	await key(KEY_Y)
	var m: Dictionary = CaveProject.read_json(e.project.folder.path_join("cave.json"))
	check(_v(m["start_position"]).distance_to(at) < 0.01 and _v(m["start_look"]).angle_to(look) < 0.01, "Y saves the start and the view direction")
	await shot("4-start-set", 0.3)

	# tags
	for d in [["Big formation", 0.0], ["Low crawl: helmet on!", 110.0], ["Wrong one", 200.0]]:
		e.camera.rotation = Vector3(deg_to_rad(-15), e.camera.rotation.y + deg_to_rad(d[1]), 0)
		e.camera.sync_angles()
		await get_tree().create_timer(0.2).timeout
		await key(KEY_T)
		check(e._pin_box != null, "T asks for the name")
		if d[1] == 0.0:
			await shot("5-tag-question", 0.3)
		await get_tree().create_timer(0.3).timeout
		await type(d[0])
		await key(KEY_ENTER)
		await until(func(): return e._pin_text == "", 10)
	check(e.tags.size() == before + 3, "three tags made (%d)" % e.tags.size())
	check(e.flying, "flying goes on after naming a tag")

	# typing T in a name makes no tag; rename; delete; undo
	await key(KEY_ESCAPE)
	check(not e.flying, "Esc frees the mouse")
	e._rename_tag(before + 1, "Low crawl")
	check(e.tags[before + 1]["text"] == "Low crawl", "a tag can be renamed")
	e._delete_tag(before + 2)
	check(e.tags.size() == before + 2, "a tag can be deleted")
	await key(KEY_Z, true)
	check(e.tags.size() == before + 3, "Ctrl+Z brings it back")
	e._delete_tag(before + 2)
	var old: Vector3 = e.tags[before]["pos"]
	e._go_to_tag(before)
	await get_tree().create_timer(0.5).timeout
	e._move_tag(before)
	e.camera.rotation.y += deg_to_rad(12)
	e.camera.sync_angles()
	await get_tree().create_timer(0.2).timeout
	await click(Vector2(1000, 300))
	await until(func(): return e._moving == null, 10)
	check(e.tags[before]["pos"].distance_to(old) > 0.02, "a tag can be moved (%.2f m)" % e.tags[before]["pos"].distance_to(old))

	# a tag without a remembered viewpoint
	var from = e.tags[before].get("from")
	e.tags[before].erase("from")
	e._go_to_tag(before)
	await until(func(): return e._go_tries.is_empty(), 15)
	var to: Vector3 = e.tags[before]["pos"] - e.camera.global_position
	check(to.length() < 3.0 and to.angle_to(-e.camera.global_transform.basis.z) < 0.05, "Go to finds a view of a tag (%.1f m away)" % to.length())
	if from != null:
		e._look_from(at, e.tags[before]["pos"])
	await shot("6-editor-tags", 1.5)

	# too steep a start is made a little less steep
	var keep := [e.cave["start_position"], e.cave["start_look"]]
	e.camera.rotation = Vector3(deg_to_rad(-88), e.camera.rotation.y, 0)
	e.camera.sync_angles()
	e.set_start()
	check(absf(_v(e.cave["start_look"]).y) < 0.98, "a start looking straight down is made less steep")
	e.undo()
	check(e.cave["start_position"] == keep[0] and e.cave["start_look"] == keep[1], "undo brings the start back")

	await key(KEY_F)
	check(not e.lit, "F shows the flashlight players start with")
	await key(KEY_U)
	await get_tree().create_timer(0.3).timeout
	check(e.camera.global_position.distance_to(at) < 0.01 and (-e.camera.global_transform.basis.z).angle_to(look) < 0.01, "U goes to the start and looks the same way")
	await shot("7-at-start", 1.5)
	await key(KEY_M)
	await shot("8-map", 3.0)
	await key(KEY_M)
	await key(KEY_F1)
	await shot("9-controls", 0.3)
	await key(KEY_F1)
	m = CaveProject.read_json(e.project.folder.path_join("cave.json"))
	check(m["tags"].size() == before + 2 and not str(m["tags"]).contains("from"), "the tags are saved, without extras")
	print("START %s %s" % [m["start_position"], m["start_look"]])
	print("TAGS %s" % JSON.stringify(m["tags"]))


func _v(a: Array) -> Vector3:
	return Vector3(a[0], a[1], a[2])


func _export_both() -> void:
	var e = app.current
	if e.flying:
		await key(KEY_ESCAPE)
	await press("Name, credit and licence")
	await shot("10-details", 0.3)
	await press("Cancel", e._dialog)
	await press("Export .cave file")
	await shot("11-export", 0.3)
	await press("Cancel", e._dialog)
	for job in [["plain.cave", ""], ["locked.cave", "lantern-42"]]:
		var path := out.path_join(job[0])
		DirAccess.remove_absolute(path)
		e.export_to(path, job[1])
		var r: Array = await e.exported
		check(r[1] == "" and FileAccess.file_exists(path), "exported %s (%s) %s" % [job[0], CaveLibrary.human_size(FileAccess.get_size(path)), r[1]])
		await shot("12-exported", 0.3)
		await press("Done", e._dialog)


func _test_open() -> void:
	app.show_home()
	await get_tree().process_frame
	var h = app.current
	var file := _arg("cave")
	var sum := FileAccess.get_md5(file)
	h.take_file(file)
	var pw := _arg("password")
	if pw != "":
		await until(func(): return h.find_children("*", "LineEdit", true, false).size() > 0, 60)
		h.find_children("*", "LineEdit", true, false)[0].grab_focus()
		await type("not this one")
		await key(KEY_ENTER)
		await until(func(): return h._opening == "", 60)
		await shot("open-password", 0.3)
		var boxes: Array = h.find_children("*", "LineEdit", true, false).filter(func(x): return not x.is_queued_for_deletion())
		check(boxes.size() == 1 and _is("home.gd"), "a wrong password is asked again")
		boxes[0].grab_focus()
		await type(pw)
		await key(KEY_ENTER)
	var home: WeakRef = weakref(h)
	await until(func(): return _is("editor.gd") or home.get_ref() != null and home.get_ref()._opening == "" and pw == "", 120)
	check(_is("editor.gd"), "%s opens in the editor" % file.get_file())
	if not _is("editor.gd"):
		await shot("open-failed")
		return
	print("OPENED version %d, %d tags" % [app.current.project.meta["version"], app.current.tags.size()])
	await _edit()
	await _export_both()
	check(FileAccess.get_md5(file) == sum, "the opened file itself is unchanged")


func _test_cancel() -> void:
	await _fill_import()
	await press("Build the cave")
	var b = app.current
	await until(func(): return b._bar.value > float(_arg("stop-at", "0.3")), 3600)
	var pid: int = b.converter.pid
	await press("Stop")
	await shot("stop-question", 0.3)
	await press("Stop", b._asked)
	await until(func(): return _is("home.gd"), 20)
	check(_is("home.gd") and not OS.is_process_running(pid), "stopping ends the converter and goes back to the list")
	await shot("stopped", 0.5)
	var p: CaveProject = CaveProject.all()[0]
	check(not p.built(), "the stopped cave is in the list as not finished")
	await press("Continue building")
	var t := Time.get_ticks_msec()
	await until(func(): return _is("editor.gd"), 7200)
	check(_is("editor.gd"), "building goes on later and finishes (%.0f s)" % ((Time.get_ticks_msec() - t) / 1000.0))


func _test_bad() -> void:
	await _fill_import()
	var n = app.current
	print("SAYS %s" % n._warning.text)
	if n._build.disabled:
		check(n._warning.text != "", "the import screen refuses the file and says why")
		return
	n._go()
	await get_tree().process_frame
	var b = app.current
	if not _is("build_view.gd"):
		await shot("bad-no-build", 0.3)
		check(true, "no build started")
		return
	await until(func(): return _is("editor.gd") or b._result.get_child_count() > 0, 600)
	check(_is("build_view.gd"), "the build ends with a message")
	if _is("build_view.gd"):
		print("SAYS %s" % " / ".join(b._result.get_children().map(func(l): return l.text)))
	await shot("bad-build", 0.5)
