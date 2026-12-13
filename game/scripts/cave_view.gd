extends Node3D
## One cave: loads its .glb at runtime, adds lights, the fly camera and the pause menu.

signal loaded
signal back_to_menu

var cave: Dictionary

var _camera: Camera3D
var _status: Label
var _hint: Label
var _pause: Control
var _thread: Thread


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS   # so Esc works while paused

	# Very dark, slightly blue cave air, with a little ambient light so
	# nothing is ever pure black.
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.01, 0.012, 0.015)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.55, 0.6, 0.7)
	env.ambient_light_energy = 0.12
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	var world_env := WorldEnvironment.new()
	world_env.environment = env
	add_child(world_env)

	_camera = Camera3D.new()
	_camera.set_script(preload("res://scripts/fly_camera.gd"))
	_camera.near = 0.03
	_camera.far = 2000.0
	_camera.fov = 75
	_camera.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(_camera)

	# Headlamp: a spotlight fixed to the camera.
	var lamp := SpotLight3D.new()
	lamp.spot_range = 40.0
	lamp.spot_angle = 38.0
	lamp.spot_angle_attenuation = 0.8
	lamp.spot_attenuation = 1.2
	lamp.light_energy = 3.0
	lamp.light_color = Color(1.0, 0.96, 0.88)
	lamp.position = Vector3(0.12, -0.08, 0)   # a little to the side, like a real lamp
	_camera.add_child(lamp)

	var ui := CanvasLayer.new()
	add_child(ui)
	_status = _make_label("Loading %s ..." % cave.get("name", "cave"), 40)
	_status.set_anchors_preset(Control.PRESET_CENTER)
	_status.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_status.grow_vertical = Control.GROW_DIRECTION_BOTH
	ui.add_child(_status)

	_hint = _make_label("Mouse: look    W A S D: move    Space / E: up    Ctrl / Q: down\n"
		+ "Shift: faster    Mouse wheel: change speed    Esc: menu", 24)
	_hint.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	_hint.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_hint.grow_vertical = Control.GROW_DIRECTION_BEGIN
	_hint.offset_bottom = -40
	_hint.visible = false
	ui.add_child(_hint)

	var credit := _make_label("%s  ·  scan: %s  ·  %s" % [cave.get("name", ""), cave.get("credit", ""), cave.get("license", "")], 18)
	credit.set_anchors_preset(Control.PRESET_TOP_LEFT)
	credit.position = Vector2(16, 12)
	credit.modulate.a = 0.7
	ui.add_child(credit)

	_pause = _make_pause_menu()
	_pause.visible = false
	ui.add_child(_pause)

	# Read the file on a background thread so the "Loading" text stays responsive.
	var path: String = cave["folder"].path_join(cave.get("model", "game/cave.glb"))
	_thread = Thread.new()
	_thread.start(_read_gltf.bind(path))


func _read_gltf(path: String) -> Array:
	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	var err := doc.append_from_file(path, state)
	call_deferred("_on_gltf_read")
	return [err, doc, state, path]


func _on_gltf_read() -> void:
	var result: Array = _thread.wait_to_finish()
	var err: int = result[0]
	if err != OK:
		_status.text = "Could not load %s\n(%s)" % [result[3], error_string(err)]
		push_error(_status.text)
		return
	var model: Node = result[1].generate_scene(result[2])
	if model == null:
		_status.text = "Could not build the cave model."
		return
	add_child(model)
	_apply_cave_material(model)
	_place_camera()
	_status.visible = false
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	_show_hint()
	loaded.emit()


## Use one simple material everywhere: colour from the scan, rough rock,
## visible from both sides (in case a patch of wall faces the wrong way).
func _apply_cave_material(root: Node) -> void:
	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	mat.roughness = 1.0
	mat.metallic = 0.0
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	for mi in root.find_children("*", "MeshInstance3D", true, false):
		(mi as MeshInstance3D).material_override = mat


func _place_camera() -> void:
	var p = cave.get("start_position", null)
	var look = cave.get("start_look", [1, 0, 0])
	var pos := Vector3.ZERO
	if p is Array and p.size() == 3:
		pos = Vector3(p[0], p[1], p[2])
	else:
		var a: Array = cave.get("bounds_min", [0, 0, 0])
		var b: Array = cave.get("bounds_max", [0, 0, 0])
		pos = (Vector3(a[0], a[1], a[2]) + Vector3(b[0], b[1], b[2])) / 2.0
	var dir := Vector3(look[0], look[1], look[2]).normalized()
	_camera.position = pos
	if absf(dir.dot(Vector3.UP)) > 0.98:
		dir = Vector3.FORWARD
	_camera.look_at(pos + dir, Vector3.UP)
	_camera.sync_angles()
	# Pick a comfortable starting speed for the size of the cave.
	var a2: Array = cave.get("bounds_min", [0, 0, 0])
	var b2: Array = cave.get("bounds_max", [10, 10, 10])
	var size := (Vector3(b2[0], b2[1], b2[2]) - Vector3(a2[0], a2[1], a2[2])).length()
	_camera.speed = clampf(size / 25.0, 0.4, 6.0)


func _show_hint() -> void:
	_hint.visible = true
	_hint.modulate.a = 1.0
	var tw := create_tween()
	tw.tween_interval(6.0)
	tw.tween_property(_hint, "modulate:a", 0.0, 1.5)


func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed("ui_cancel") and not _status.visible:
		_set_paused(not get_tree().paused)
		get_viewport().set_input_as_handled()


func _set_paused(p: bool) -> void:
	get_tree().paused = p
	_pause.visible = p
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if p else Input.MOUSE_MODE_CAPTURED


func _make_pause_menu() -> Control:
	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.6)
	shade.set_anchors_preset(Control.PRESET_FULL_RECT)
	var box := VBoxContainer.new()
	box.set_anchors_preset(Control.PRESET_CENTER)
	box.grow_horizontal = Control.GROW_DIRECTION_BOTH
	box.grow_vertical = Control.GROW_DIRECTION_BOTH
	box.add_theme_constant_override("separation", 18)
	shade.add_child(box)
	box.add_child(_make_label("Paused", 48))
	for item in [["Resume", func(): _set_paused(false)],
			["Back to cave list", func(): back_to_menu.emit()],
			["Quit", func(): get_tree().quit()]]:
		var b := Button.new()
		b.text = item[0]
		b.custom_minimum_size = Vector2(380, 70)
		b.add_theme_font_size_override("font_size", 30)
		b.pressed.connect(item[1])
		box.add_child(b)
	return shade


func _make_label(text: String, size: int) -> Label:
	var l := Label.new()
	l.text = text
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_outline_color", Color.BLACK)
	l.add_theme_constant_override("outline_size", 6)
	return l


func _exit_tree() -> void:
	if _thread and _thread.is_started():
		_thread.wait_to_finish()
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
