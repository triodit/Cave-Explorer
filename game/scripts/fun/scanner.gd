class_name CaveScanner
extends Node3D
## Scanner mode: the cave is pitch black, and only shows where your pretend lidar has been.
##   left mouse (hold): paint with dots   wheel: wide or narrow beam
##   right mouse: one big sweep of everything in front of you
##   T: the cave's own colours / rainbow by distance
##
## Rays are shot at the solid rock (cave_collision.gd). Dots are GPU points in fixed blocks:
## only the new ones are sent each frame, and when all blocks are full the oldest go.

const BLOCK := 65536             ## dots per block
const MAX_BLOCKS := 40           ## about 2.6 million dots
const RANGE := 25.0              ## metres
const RAYS_PER_S := 24000.0      ## while painting
const SWEEP := Vector2i(380, 220)
const SWEEP_ANGLE := Vector2(100, 70)     ## degrees
const SWEEP_TIME := 3.0
const RAY_MS := 5.0              ## most time spent on rays per frame
const BEAMS := 28

signal changed                   ## numbers for the HUD
signal colour_changed(full: bool)

var camera: Camera3D
var rock: CaveCollision
var active := true
var full_colour := true
var cone := 14.0                 ## half angle, degrees
var painting := false            ## set by tests; players hold the mouse button
var dots := 0
var sweep_at := -1.0             ## 0..1 while a sweep is running
var stats := {"ms_max": 0.0, "rays": 0, "ms": 0.0}

var _blocks: Array[ArrayMesh] = []
var _mat := ShaderMaterial.new()
var _next := 0                   ## where the next dot goes, counted over all blocks
var _now := 0.0
var _rng := RandomNumberGenerator.new()
var _owed := 0.0                 ## rays still to shoot
var _row := 0                    ## next ray of the sweep
var _sweep_basis := Basis()
var _beams := ImmediateMesh.new()
var _pos := PackedVector3Array()
var _att := PackedByteArray()
var _vstride := 12
var _astride := 12


func _ready() -> void:
	_mat.shader = preload("res://shaders/scan_dots.gdshader")
	_mat.set_shader_parameter("full_colour", 1.0 if full_colour else 0.0)
	var line := StandardMaterial3D.new()
	line.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	line.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	line.blend_mode = BaseMaterial3D.BLEND_MODE_ADD
	line.vertex_color_use_as_albedo = true
	var mi := MeshInstance3D.new()
	mi.mesh = _beams
	mi.material_override = line
	mi.custom_aabb = AABB(Vector3.ONE * -1e4, Vector3.ONE * 2e4)
	add_child(mi)
	_draw_beams(camera.global_position, PackedVector3Array([camera.global_position]))    # so its shader is ready before the first scan
	_add_block()


func _add_block() -> void:
	var t0 := Time.get_ticks_usec()
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	var p := PackedVector3Array()
	p.resize(BLOCK)
	var c := PackedColorArray()
	c.resize(BLOCK)
	var u := PackedVector2Array()
	u.resize(BLOCK)
	u.fill(Vector2(-1, 0))
	arr[Mesh.ARRAY_VERTEX] = p
	arr[Mesh.ARRAY_COLOR] = c
	arr[Mesh.ARRAY_TEX_UV] = u
	var m := ArrayMesh.new()
	m.add_surface_from_arrays(Mesh.PRIMITIVE_POINTS, arr, [], {}, Mesh.ARRAY_FLAG_USE_DYNAMIC_UPDATE)
	m.surface_set_material(0, _mat)
	_blocks.append(m)
	var mi := MeshInstance3D.new()
	mi.mesh = m
	mi.custom_aabb = AABB(Vector3.ONE * -1e4, Vector3.ONE * 2e4)
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(mi)
	stats["block_ms"] = maxf(stats.get("block_ms", 0.0), (Time.get_ticks_usec() - t0) / 1000.0)


func _unhandled_input(event: InputEvent) -> void:
	if not active:
		return
	if event is InputEventMouseButton and event.pressed and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		match event.button_index:
			MOUSE_BUTTON_WHEEL_UP:
				cone = maxf(cone / 1.25, 2.0)
				changed.emit()
			MOUSE_BUTTON_WHEEL_DOWN:
				cone = minf(cone * 1.25, 45.0)
				changed.emit()
			MOUSE_BUTTON_RIGHT:
				sweep()
	elif event is InputEventKey and event.pressed and not event.echo and event.physical_keycode == KEY_T:
		set_full_colour(not full_colour)
		colour_changed.emit(full_colour)
		changed.emit()


func set_full_colour(on: bool) -> void:
	full_colour = on
	var tw := create_tween()
	tw.tween_method(func(v): _mat.set_shader_parameter("full_colour", v), 0.0 if on else 1.0, 1.0 if on else 0.0, 0.8)


func sweep() -> void:
	if sweep_at < 0.0:
		sweep_at = 0.0
		_row = 0
		_sweep_basis = camera.global_transform.basis


func _process(delta: float) -> void:
	_now += delta
	_mat.set_shader_parameter("now", _now)


## Rays go out in the physics step, where the physics world may be asked.
func _physics_process(delta: float) -> void:
	_beams.clear_surfaces()
	var from := camera.global_position
	var hold := painting or (active and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED and Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT))
	var dirs := PackedVector3Array()
	if sweep_at >= 0.0:
		var total := SWEEP.x * SWEEP.y
		sweep_at = minf(sweep_at + delta / SWEEP_TIME, 1.0)
		var upto := mini(int(sweep_at * total), _row + 1600)
		while _row < upto:
			var ax := deg_to_rad(SWEEP_ANGLE.x) * ((_row % SWEEP.x + _rng.randf()) / SWEEP.x - 0.5)
			var ay := deg_to_rad(SWEEP_ANGLE.y) * (0.5 - (_row / SWEEP.x + _rng.randf()) / SWEEP.y)
			dirs.append(_sweep_basis * Vector3(sin(ax) * cos(ay), sin(ay), -cos(ax) * cos(ay)))
			_row += 1
		if _row >= total:
			sweep_at = -1.0
		changed.emit()
	elif hold:
		_owed = minf(_owed + RAYS_PER_S * delta, 1200.0)
		var b := camera.global_transform.basis
		var t := tan(deg_to_rad(cone))
		while _owed >= 1.0:
			_owed -= 1.0
			var r := sqrt(_rng.randf()) * t
			var a := _rng.randf() * TAU
			dirs.append((b * Vector3(cos(a) * r, sin(a) * r, -1.0)).normalized())
	if not dirs.is_empty():
		_shoot(from, dirs)


func _shoot(from: Vector3, dirs: PackedVector3Array) -> void:
	var t0 := Time.get_ticks_usec()
	var space := get_world_3d().direct_space_state
	var q := PhysicsRayQueryParameters3D.new()
	q.collision_mask = 1
	q.from = from
	_pos.clear()
	_att.resize(dirs.size() * _astride)
	var n := 0
	var shown := PackedVector3Array()
	var every := maxi(dirs.size() / BEAMS, 1)
	for i in dirs.size():
		q.to = from + dirs[i] * RANGE
		var hit := space.intersect_ray(q)
		if not hit.is_empty():
			var p: Vector3 = hit["position"]
			var c = rock.colour_at(hit)
			_pos.append(p)
			_att.encode_u32(n * _astride, (c if c != null else Color(0.6, 0.6, 0.6)).to_abgr32())
			_att.encode_float(n * _astride + 4, _now)
			_att.encode_float(n * _astride + 8, from.distance_to(p))
			n += 1
			if i % every == 0:
				shown.append(p)
		if i % 64 == 63 and Time.get_ticks_usec() - t0 > RAY_MS * 1000.0:
			if sweep_at >= 0.0:
				_row -= dirs.size() - 1 - i      # a slow computer sweeps slower, without gaps
				sweep_at = float(_row) / (SWEEP.x * SWEEP.y)
			break
	_store(n)
	if not shown.is_empty():
		_draw_beams(camera.global_transform * Vector3(0.16, -0.16, -0.35), shown)
	var ms := (Time.get_ticks_usec() - t0) / 1000.0
	stats["ms_max"] = maxf(stats["ms_max"], ms)
	stats["ms"] += ms
	stats["rays"] += dirs.size()


func _draw_beams(tip: Vector3, ends: PackedVector3Array) -> void:
	_beams.surface_begin(Mesh.PRIMITIVE_LINES)
	for p in ends:
		_beams.surface_set_color(Color(0.5, 0.9, 1.0, 0.30))
		_beams.surface_add_vertex(tip)
		_beams.surface_set_color(Color(0.3, 0.7, 1.0, 0.04))
		_beams.surface_add_vertex(p)
	_beams.surface_end()


func _store(n: int) -> void:
	var done := 0
	while done < n:
		var block := _next / BLOCK
		var at := _next % BLOCK
		var m := mini(n - done, BLOCK - at)
		if block >= _blocks.size():
			_add_block()
		_blocks[block].surface_update_vertex_region(0, at * _vstride, _pos.slice(done, done + m).to_byte_array())
		_blocks[block].surface_update_attribute_region(0, at * _astride, _att.slice(done * _astride, (done + m) * _astride))
		done += m
		_next = (_next + m) % (BLOCK * MAX_BLOCKS)
	dots = mini(dots + n, BLOCK * MAX_BLOCKS)
	if n > 0:
		changed.emit()
