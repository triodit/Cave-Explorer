extends "res://scripts/cave_view.gd"
## The editor: the player's own cave view (so it looks and flies the same), with a panel for the start,
## the tags, the details and the export. Two states: flying (the mouse looks around) and at the panel
## (the mouse is free and the camera stands still). Esc or a click in the cave changes between them.
##
##   T: tag what you look at   Y: players start here   U: go to the start   Ctrl+Z: undo
## Every change is saved to the project at once. The player's own pins, marks and cuts keys do nothing here.

const PANEL := 392.0
const EDIT_CONTROLS := [
	["Mouse", "Look around"], ["W A S D", "Fly"], ["Space", "Up"], ["C or Ctrl", "Down"], ["Shift", "Faster"], ["Mouse wheel", "Flying speed"],
	["T", "Tag what you look at"], ["Y", "Players start here"], ["U", "Go to the start"], ["Ctrl + Z", "Undo"], ["Esc", "Mouse for the panel / fly"],
	["F", "Flashlight / whole cave lit"], ["M", "Map"], ["N", "Minimap: size, off"], ["G", "Upright / Starfighter flying"], ["K", "Compass on / off"], ["L", "Level gauge on / off"],
	["H", "Hide panel and display"], ["F3", "Frame rate and memory"], ["F1", "This list"],
]
const STEEPEST := 75.0           ## the game cannot start looking (almost) straight up or down

var app                          ## creator.gd
var project: CaveProject
var flying := false

var _ui: CanvasLayer
var _panel: PanelContainer
var _hint: Label
var _tag_title: Label
var _tag_list: VBoxContainer
var _saved: Label
var _undo_button: Button
var _title: Label
var _cross: Control
var _start_mark: Node3D
var _undo: Array = []            ## earlier states: {"start_position", "start_look", "tags"}
var _moving = null               ## the tag being moved, while aiming
var _was_flying := false
var _dialog: Control = null
var _export: Thread = null
var _export_progress := {}
var _go_tries: Array = []        ## places to look at a tag from, being tried


func _ready() -> void:
	super()
	_ui = _hud.get_parent()
	# the middle of the view stays the middle of the window, so compass and cross belong together
	_hud._tip.offset_left = PANEL + 16
	_hud._mode_label.position.x = PANEL + 20
	_hud._flash.offset_top = 90                  # below the cross, not on it
	_hud._flash.offset_bottom = 90
	_hud._tip.text = "F: light   M: map   F1: all controls"
	_credit.visible = false
	_cross = Control.new()
	_cross.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_cross.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_cross.draw.connect(_draw_cross)
	_cross.visible = false
	_ui.add_child(_cross)
	_make_panel()
	_ui.move_child(_help, -1)
	_help.offset_left = PANEL


func _controls() -> Array:
	return EDIT_CONTROLS


func _start() -> void:
	lit = true                                   # easier to work in; F shows it the way players start
	super()
	_cross.visible = true
	if map != null:
		map._pin_list.visible = false          # the player's pins; tags are made here
	_show_start()
	set_flying(false)
	_hud.flash("Click here to fly", 5.0)


func _exit_tree() -> void:
	super()
	_export_progress["cancel"] = true
	if _export:
		_export.wait_to_finish()


# ---------------------------------------------------------------- flying or at the panel

func set_flying(on: bool) -> void:
	flying = on
	camera.set_process(on)
	camera.set_process_unhandled_input(on)
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED if on else Input.MOUSE_MODE_VISIBLE
	if on:
		get_viewport().gui_release_focus()
	_panel.modulate.a = 0.75 if on else 1.0
	_hint.text = "Flying. Press Esc to use this panel." if on else "Click in the cave to fly."
	_hint.add_theme_color_override("font_color", CreatorUI.DIM if on else CreatorUI.ACCENT)
	_cross.queue_redraw()


func _unhandled_input(event: InputEvent) -> void:
	if not _loaded or _pin_box != null or _dialog != null:
		return
	if _help.visible or map != null and map.visible:
		super(event)
		return
	if event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
		if _moving != null:
			map.mapper.pick("move", camera.global_position, -camera.global_transform.basis.z)
		elif not flying:
			set_flying(true)
		get_viewport().set_input_as_handled()
		return
	if not (event is InputEventKey) or not event.pressed or event.echo:
		return
	if event.is_action_pressed("ui_cancel"):
		if _moving != null:
			_moving = null
			_hud.flash("The tag stays where it was", 1.5)
			set_flying(false)
		else:
			set_flying(not flying)
		get_viewport().set_input_as_handled()
		return
	if event.ctrl_pressed and event.keycode == KEY_Z:
		undo()
		return
	match event.physical_keycode:
		KEY_T:
			add_tag()
		KEY_Y:
			set_start()
		KEY_U:
			go_to_start()
		KEY_P, KEY_B, KEY_X:
			pass                               # the player's pins, marks and cuts
		KEY_H:
			_panel.visible = not _panel.visible
			_hud.visible = _panel.visible
			_cross.visible = _panel.visible
		_:
			super(event)


func toggle_map() -> void:
	super()
	if map != null and not map.visible:
		set_flying(_was_flying)
	else:
		_was_flying = flying
		flying = false


# ---------------------------------------------------------------- start

## Y: players start where you are, looking where you look.
func set_start() -> void:
	_remember()
	var p := camera.global_position
	var look := -camera.global_transform.basis.z
	var steep: bool = absf(rad_to_deg(asin(clampf(look.y, -1.0, 1.0)))) > STEEPEST
	if steep:
		var yaw: float = camera._heading_and_pitch().x
		var pitch := deg_to_rad(STEEPEST) * signf(look.y)
		look = Vector3(-sin(yaw) * cos(pitch), sin(pitch), -cos(yaw) * cos(pitch))
	cave["start_position"] = [snappedf(p.x, 0.001), snappedf(p.y, 0.001), snappedf(p.z, 0.001)]
	cave["start_look"] = [snappedf(look.x, 0.0001), snappedf(look.y, 0.0001), snappedf(look.z, 0.0001)]
	_show_start()
	_save()
	_hud.flash("Players start here" + (", looking a little less steeply" if steep else "") + ".  U brings you back to check.", 3.0)


## U: exactly what a player sees first; the game's own code puts the camera there.
func go_to_start() -> void:
	if camera.mode != FlyCamera.Mode.UPRIGHT:
		camera.set_mode(FlyCamera.Mode.UPRIGHT)
		camera._level_t = -1.0
	camera._velocity = Vector3.ZERO
	_place_camera()
	_hud.flash("This is where players start", 1.5)


## An arrow where players start, pointing where they look. Hidden while you are in it.
func _show_start() -> void:
	if _start_mark:
		_start_mark.queue_free()
	_start_mark = Node3D.new()
	add_child(_start_mark)
	var p = cave.get("start_position")
	var l = cave.get("start_look", [1, 0, 0])
	if not (p is Array and p.size() == 3 and l is Array and l.size() == 3):
		return
	var at := Vector3(p[0], p[1], p[2])
	var dir := Vector3(l[0], l[1], l[2]).normalized()
	var glow := StandardMaterial3D.new()
	glow.albedo_color = CreatorUI.GOOD
	glow.emission_enabled = true                 # seen in the dark, but still shaded, so it reads as an arrow
	glow.emission = CreatorUI.GOOD.darkened(0.65)
	var size := clampf(_bounds_size().length() / 300.0, 0.03, 0.1)
	for part in [[0.0, size, size * 2.6, size * 3.3], [size * 0.32, size * 0.32, size * 4.0, 0.0]]:     # head, shaft
		var c := CylinderMesh.new()
		c.top_radius = part[0]
		c.bottom_radius = part[1]
		c.height = part[2]
		c.radial_segments = 12
		c.material = glow
		var m := MeshInstance3D.new()
		m.mesh = c
		m.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		m.position.y = part[3]
		_start_mark.add_child(m)
	var side := dir.cross(Vector3.UP) if absf(dir.y) < 0.98 else Vector3.RIGHT
	_start_mark.global_transform = Transform3D(Basis(side.normalized(), dir, side.normalized().cross(dir)).orthonormalized(), at)
	var text := CaveTags.label({"text": "START", "pos": Vector3.ZERO})
	text.modulate = CreatorUI.GOOD
	text.visibility_range_end = 0.0
	add_child(text)
	text.global_position = at + Vector3(0, size * 1.6, 0)
	text.reparent(_start_mark)


func _process(delta: float) -> void:
	super(delta)
	if _start_mark and camera:
		var p = cave.get("start_position", [0, 0, 0])
		_start_mark.visible = camera.global_position.distance_to(Vector3(p[0], p[1], p[2])) > clampf(_bounds_size().length() / 20.0, 0.3, 1.2)
	if _export != null and not _export.is_alive():
		_export_done()


# ---------------------------------------------------------------- tags

## T: name what you look at. The question box and finding the rock are the game's own (its P key).
func add_tag() -> void:
	if tags.size() >= CaveTags.MAX_TAGS:
		_hud.flash("%d tags is the most a cave can have" % CaveTags.MAX_TAGS, 2.0)
		return
	_was_flying = flying
	_ask_pin()


func _add_pin() -> void:
	_remember()
	tags.append({"text": _pin_text, "pos": _pin_at, "from": camera.global_position})
	_hud.flash("Tagged: " + _pin_text, 2.0)
	_pin_text = ""
	_tags_changed()


func _close_pin_box() -> void:
	super()
	set_flying(_was_flying)


func _on_picked(tag: String, r: Dictionary) -> void:
	match tag:
		"move":
			if _moving != null:
				if not r.has("point"):
					_hud.flash("Aim at rock, then click", 2.0)
					return
				_remember()
				var t: Dictionary = tags[_moving]
				t["pos"] = r["point"]
				t["from"] = camera.global_position
				_moving = null
				_hud.flash("Moved: " + t["text"], 2.0)
				_tags_changed()
				set_flying(false)
		"look":
			_tried_place(r)
		_:
			super(tag, r)


func _move_tag(i: int) -> void:
	if not _need_map():
		return
	_moving = i
	set_flying(true)
	_hud.flash("Aim at the new place for \"%s\" and click.  Esc: cancel" % tags[i]["text"], 5.0)


func _delete_tag(i: int) -> void:
	_remember()
	_hud.flash("Deleted: %s (Ctrl+Z brings it back)" % tags[i]["text"], 2.5)
	tags.remove_at(i)
	_tags_changed()


func _rename_tag(i: int, text: String) -> void:
	text = text.strip_edges()
	if text == "" or text == tags[i]["text"]:
		_fill_tags.call_deferred()              # an empty name goes back to what it was
		return
	_remember()
	tags[i]["text"] = text
	_tags_changed()


## Stand where a tag can be seen: where it was made from, or else on its most open side.
func _go_to_tag(i: int) -> void:
	var t: Dictionary = tags[i]
	if t.has("from") and t["from"].distance_to(t["pos"]) > 0.2:
		_look_from(t["from"], t["pos"])
		return
	_go_tries = [t["pos"], []]
	for d in [Vector3.LEFT, Vector3.RIGHT, Vector3.FORWARD, Vector3.BACK, Vector3.UP, Vector3.DOWN]:
		_go_tries[1].append([d, -1.0])
	map.mapper.pick("look", t["pos"] + _go_tries[1][0][0] * 0.08, _go_tries[1][0][0])


func _tried_place(r: Dictionary) -> void:
	if _go_tries.is_empty():
		return
	var at: Vector3 = _go_tries[0]
	for d in _go_tries[1]:
		if d[1] < 0.0:
			d[1] = at.distance_to(r["point"]) if r.has("point") else 0.0     # nothing there: that way is out of the cave
			break
	for d in _go_tries[1]:
		if d[1] < 0.0:
			map.mapper.pick("look", at + d[0] * 0.08, d[0])
			return
	var best: Array = _go_tries[1][0]
	for d in _go_tries[1]:
		if minf(d[1], 5.0) > minf(best[1], 5.0):
			best = d
	_go_tries = []
	_look_from(at + best[0] * clampf(best[1] * 0.6, 0.3, 2.5), at)


func _look_from(from: Vector3, at: Vector3) -> void:
	if camera.mode != FlyCamera.Mode.UPRIGHT:
		camera.set_mode(FlyCamera.Mode.UPRIGHT)
		camera._level_t = -1.0
	camera._velocity = Vector3.ZERO
	camera.global_position = from
	var d := (at - from).normalized()
	camera.look_at(at, Vector3.UP if absf(d.y) < 0.99 else Vector3.FORWARD)
	camera.sync_angles()


func _tags_changed() -> void:
	_show_tags()
	_fill_tags()
	if map != null:
		map._changed()
	_save()


# ---------------------------------------------------------------- saving and undo

func _state() -> Dictionary:
	return {"start_position": cave.get("start_position"), "start_look": cave.get("start_look"), "tags": tags.duplicate(true)}


func _remember() -> void:
	_undo.append(_state())
	if _undo.size() > 100:
		_undo.pop_front()
	_undo_button.disabled = false


func undo() -> void:
	if _undo.is_empty():
		_hud.flash("Nothing to undo", 1.0)
		return
	var s: Dictionary = _undo.pop_back()
	for k in ["start_position", "start_look"]:
		if s[k] == null:
			cave.erase(k)
		else:
			cave[k] = s[k]
	tags.assign(s["tags"])                      # the same Array: the map shows it too
	_undo_button.disabled = _undo.is_empty()
	_show_start()
	_tags_changed()
	_hud.flash("Undone", 1.0)


func _save() -> void:
	for k in ["start_position", "start_look"]:
		if cave.has(k):
			project.meta[k] = cave[k]
	if tags.is_empty():
		project.meta.erase("tags")
	else:
		project.meta["tags"] = tags.map(func(t): return {"text": t["text"], "pos": MapNotes._l(t["pos"])})
	var ok := project.save()
	_saved.text = "All changes are saved." if ok else "Could not save! Is the disk full?"
	_saved.add_theme_color_override("font_color", CreatorUI.DIM if ok else CreatorUI.BAD)


# ---------------------------------------------------------------- the panel

func _make_panel() -> void:
	_panel = PanelContainer.new()
	_panel.theme = CreatorUI.theme()
	_panel.add_theme_stylebox_override("panel", CreatorUI.box(Color(CreatorUI.CARD, 0.96), 0, 18, 16))
	_ui.add_child(_panel)
	_panel.set_anchors_and_offsets_preset(Control.PRESET_LEFT_WIDE)
	_panel.offset_right = PANEL
	var col := CreatorUI.column(_panel, 10)
	var top := CreatorUI.row(col)
	CreatorUI.button(top, "‹  All caves", func(): app.show_home())
	CreatorUI.spacer(top)
	_undo_button = CreatorUI.button(top, "Undo", undo)
	_undo_button.disabled = true
	_undo_button.tooltip_text = "Ctrl+Z"
	_title = CreatorUI.label(col, str(cave.get("name", "")), 26, Color.WHITE, true)
	_hint = CreatorUI.label(col, "", 17, CreatorUI.ACCENT)
	col.add_child(HSeparator.new())

	CreatorUI.label(col, "Where players start", 20, CreatorUI.GOOD)
	CreatorUI.label(col, "Fly there and look the way they should look first.", 15, CreatorUI.DIM, true)
	var r := CreatorUI.row(col)
	for b in [CreatorUI.button(r, "Start here (Y)", set_start), CreatorUI.button(r, "Go to start (U)", go_to_start)]:
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	col.add_child(HSeparator.new())

	var head := CreatorUI.row(col)
	_tag_title = CreatorUI.label(head, "Tags", 20, CaveTags.COLOUR)
	_tag_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	CreatorUI.button(head, "Add tag (T)", add_tag)
	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	col.add_child(scroll)
	_tag_list = CreatorUI.column(scroll, 10)
	_tag_list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_fill_tags()
	col.add_child(HSeparator.new())

	CreatorUI.button(col, "Name, credit and licence...", _edit_details)
	CreatorUI.button(col, "Export .cave file...", _ask_export, true).add_theme_font_size_override("font_size", 22)
	_saved = CreatorUI.label(col, "All changes are saved.", 15, CreatorUI.DIM)
	_saved.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER


func _fill_tags() -> void:
	for c in _tag_list.get_children():
		c.queue_free()
	_tag_title.text = "Tags" if tags.is_empty() else "Tags (%d)" % tags.size()
	if tags.is_empty():
		CreatorUI.label(_tag_list, "None yet. Put the cross in the middle of the view on something worth seeing and press T.", 15, CreatorUI.DIM, true)
	for i in tags.size():
		var box := CreatorUI.column(_tag_list, 4)
		var e := CreatorUI.field(box, tags[i]["text"], "", CaveTags.MAX_TEXT)
		e.text_submitted.connect(func(_t): e.release_focus())
		e.focus_exited.connect(func():
			if i < tags.size() and is_inside_tree():
				_rename_tag(i, e.text))
		var r := CreatorUI.row(box, 6)
		for b in [CreatorUI.button(r, "Go to", _go_to_tag.bind(i)), CreatorUI.button(r, "Move", _move_tag.bind(i)), CreatorUI.button(r, "Delete", _delete_tag.bind(i))]:
			b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			b.add_theme_font_size_override("font_size", 15)


func _draw_cross() -> void:
	var c := _cross.size / 2
	var color := CaveTags.COLOUR if _moving != null else Color.WHITE
	for d in [Vector2.LEFT, Vector2.RIGHT, Vector2.UP, Vector2.DOWN]:
		_cross.draw_line(c + d * 5, c + d * 13, Color(0, 0, 0, 0.6), 4.0)
		_cross.draw_line(c + d * 5, c + d * 13, Color(color, 0.85), 2.0)


# ---------------------------------------------------------------- details

func _open_dialog(title: String, width := 640.0) -> VBoxContainer:
	_was_flying = false
	set_flying(false)
	var d := CreatorUI.dialog(_ui, title, width)
	_dialog = d[0]
	return d[1]


func _close_dialog() -> void:
	if _dialog:
		_dialog.queue_free()
	_dialog = null


func _edit_details() -> void:
	var col := _open_dialog("Name, credit and licence", 700)
	var fields := {}
	for f in [["name", "Name of the cave", 80], ["credit", "Who made the scan", 200], ["license", "Licence", 200], ["source_url", "Link to the scan (optional)", 300]]:
		CreatorUI.label(col, f[1], 16, CreatorUI.DIM)
		fields[f[0]] = CreatorUI.field(col, str(project.meta.get(f[0], "")), "", f[2])
	var v := CreatorUI.row(col)
	CreatorUI.label(v, "Version", 16, CreatorUI.DIM)
	var spin := SpinBox.new()
	spin.min_value = 1
	spin.max_value = 9999
	spin.value = int(project.meta.get("version", 1))
	v.add_child(spin)
	CreatorUI.label(v, "Raise it when you share a changed cave.", 15, CreatorUI.DIM)
	var problem := CreatorUI.label(col, "", 17, CreatorUI.BAD, true)
	var r := CreatorUI.row(col)
	r.alignment = BoxContainer.ALIGNMENT_END
	CreatorUI.button(r, "Cancel", _close_dialog)
	CreatorUI.button(r, "Save", func():
		for k in ["name", "credit", "license"]:
			if fields[k].text.strip_edges() == "":
				problem.text = "Name, who made the scan and licence cannot be empty."
				return
		for k in fields:
			project.meta[k] = fields[k].text.strip_edges()
			cave[k] = project.meta[k]
		project.meta["version"] = int(spin.value)
		_title.text = project.meta["name"]
		_save()
		_close_dialog(), true)


# ---------------------------------------------------------------- export

func _ask_export() -> void:
	var col := _open_dialog("Export a .cave file", 700)
	var m := project.meta
	CreatorUI.label(col, "%s, version %d\nScan: %s\nLicence: %s\n%s" % [m.get("name", ""), int(m.get("version", 1)), m.get("credit", ""), m.get("license", ""),
			"No tags" if tags.is_empty() else "%d tag%s" % [tags.size(), "" if tags.size() == 1 else "s"]], 18, Color(0.86, 0.9, 0.92), true)
	CreatorUI.label(col, "The file holds the 3D cave, the start, the tags and these details. The scan itself, its real-world coordinates and folder names on this PC are not in it.", 16, CreatorUI.DIM, true)
	var lock := CheckBox.new()
	lock.text = "Protect it with a password"
	lock.focus_mode = Control.FOCUS_NONE
	lock.button_pressed = bool(project.side.get("was_locked", false))
	col.add_child(lock)
	var pw_box := CreatorUI.column(col, 8)
	pw_box.visible = lock.button_pressed
	lock.toggled.connect(func(on): pw_box.visible = on)
	var pw := [CreatorUI.field(pw_box, "", "Password, at least 6 characters"), CreatorUI.field(pw_box, "", "The same password again")]
	for e in pw:
		e.secret = true
	CreatorUI.label(pw_box, "Players need it to open the cave. Nobody can recover it, so keep it somewhere safe.", 15, CreatorUI.DIM, true)
	var problem := CreatorUI.label(col, "", 17, CreatorUI.BAD, true)
	var r := CreatorUI.row(col)
	r.alignment = BoxContainer.ALIGNMENT_END
	CreatorUI.button(r, "Cancel", _close_dialog)
	CreatorUI.button(r, "Choose where to save it...", func():
		var password: String = pw[0].text if lock.button_pressed else ""
		if lock.button_pressed and password.length() < 6:
			problem.text = "Use a password of at least 6 characters."
		elif lock.button_pressed and password != pw[1].text:
			problem.text = "The two passwords are not the same."
		elif str(m.get("credit", "")) == "" or str(m.get("license", "")) == "" or str(m.get("name", "")) == "":
			problem.text = "First fill in the name, who made the scan and the licence."
		else:
			CreatorUI.pick_file(self, "Save the .cave file", PackedStringArray(["*.cave ; Cave files"]), func(path): export_to(path, password), _suggested_file()), true)


func _suggested_file() -> String:
	var folder := str(project.side.get("export_folder", ""))
	if folder == "" or not DirAccess.dir_exists_absolute(folder):
		folder = OS.get_system_dir(OS.SYSTEM_DIR_DOCUMENTS)
	return folder.path_join(str(project.meta.get("name", "cave")).validate_filename() + ".cave")


func export_to(path: String, password: String) -> void:
	if path.get_extension().to_lower() != "cave":
		path += ".cave"
	_close_dialog()
	var col := _open_dialog("Exporting %s" % path.get_file(), 560)
	var bar := ProgressBar.new()
	bar.custom_minimum_size.y = 18
	bar.show_percentage = false
	bar.max_value = 1.0
	col.add_child(bar)
	_export_progress = {"done": 0, "total": 1, "cancel": false, "bar": bar, "path": path, "column": col, "error": ""}
	var r := CreatorUI.row(col)
	r.alignment = BoxContainer.ALIGNMENT_END
	_export_progress["buttons"] = r
	CreatorUI.button(r, "Cancel", func(): _export_progress["cancel"] = true)
	var timer := Timer.new()
	timer.timeout.connect(func(): bar.value = float(_export_progress["done"]) / maxf(_export_progress["total"], 1.0))
	bar.add_child(timer)
	timer.start(0.1)
	_export = Thread.new()
	var progress := _export_progress
	_export.start(func(): progress["error"] = CavePacker.pack(project, path, password, progress))


signal exported(path: String, error: String)


func _export_done() -> void:
	_export.wait_to_finish()
	_export = null
	var path: String = _export_progress["path"]
	var error: String = _export_progress["error"]
	_close_dialog()
	if error == "Cancelled.":
		_hud.flash("Export cancelled", 2.0)
	else:
		if error == "":
			project.side["export_folder"] = path.get_base_dir()
			project.save()
		var col := _open_dialog("Exported" if error == "" else "Could not export", 620)
		CreatorUI.label(col, "%s\n%s" % [path, CaveLibrary.human_size(FileAccess.get_size(path))] if error == "" else error, 18, Color(0.86, 0.9, 0.92), true)
		if error == "":
			CreatorUI.label(col, "Send this file to players. They open it in Cave Explorer with \"Open cave file...\".", 16, CreatorUI.DIM, true)
		var r := CreatorUI.row(col)
		r.alignment = BoxContainer.ALIGNMENT_END
		if error == "":
			CreatorUI.button(r, "Show the file", func(): OS.shell_show_in_file_manager(path))
		CreatorUI.button(r, "Done", _close_dialog, true)
	exported.emit(path, error)


## Dropping a file on the editor does nothing but say so.
func take_file(_path: String) -> void:
	_hud.flash("Go to All caves first to open another file", 2.5)


## The window's close button: everything is saved already.
func may_close() -> bool:
	return _export == null
