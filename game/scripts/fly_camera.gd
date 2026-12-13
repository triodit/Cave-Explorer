extends Camera3D
## Free-fly camera with two flight modes (F switches). No collision yet.
##
## UPRIGHT (default) - like walking with a jetpack, the view never tilts:
##   mouse: look (up/down stops just short of straight up/down)
##   W/S: forward/back where you look   A/D: step left/right
##   Space: straight up   C or Ctrl: straight down   (Q/E do nothing)
##
## STARFIGHTER - full freedom, everything is relative to your own view:
##   mouse: pitch/yaw (no limits)   Q/E: roll left/right
##   W/S: forward/back   A/D: strafe   Space: up   C or Ctrl: down
##
## Both: Shift = 4x faster, mouse wheel = change cruising speed.
## Switching STARFIGHTER -> UPRIGHT levels the roll smoothly over half a second.

signal mode_changed(mode: int)

enum Mode { UPRIGHT, STARFIGHTER }

const MAX_PITCH := deg_to_rad(89.0)
const LEVEL_TIME := 0.5

var mode: int = Mode.UPRIGHT
var speed := 2.0                 # cruising speed, metres per second
var mouse_sensitivity := 0.0022  # radians per pixel
var mouse_smoothing := 0.03      # seconds; small = snappy, 0 = raw
var acceleration := 10.0         # how fast you reach full speed / stop
var roll_speed := 1.8            # radians per second at full roll

var _yaw := 0.0                  # upright mode keeps its own angles,
var _pitch := 0.0                # so the view can never pick up a tilt
var _mouse_pending := Vector2.ZERO
var _velocity := Vector3.ZERO
var _roll_rate := 0.0
var _level_t := -1.0             # >= 0 while levelling out
var _level_from: Quaternion


## Read yaw/pitch from the camera's current orientation (call after moving it by hand).
func sync_angles() -> void:
	var a := _heading_and_pitch()
	_yaw = a.x
	_pitch = a.y


func set_mode(m: int) -> void:
	if m == mode:
		return
	mode = m
	if mode == Mode.UPRIGHT:
		# Keep the heading, drop the roll, glide into place.
		sync_angles()
		_level_from = global_transform.basis.get_rotation_quaternion()
		_level_t = 0.0
	else:
		_level_t = -1.0
	mode_changed.emit(mode)


func toggle_mode() -> void:
	set_mode(Mode.STARFIGHTER if mode == Mode.UPRIGHT else Mode.UPRIGHT)


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		_mouse_pending += event.relative
	elif event is InputEventMouseButton and event.pressed:
		if event.button_index == MOUSE_BUTTON_WHEEL_UP:
			speed = minf(speed * 1.2, 60.0)
		elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			speed = maxf(speed / 1.2, 0.1)
		elif Input.mouse_mode != Input.MOUSE_MODE_CAPTURED and not get_tree().paused:
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func _process(delta: float) -> void:
	delta = minf(delta, 0.1)   # avoid big jumps after a hitch

	# Mouse: gently smoothed so small hand jitters don't shake the view,
	# but nothing is lost - all movement is used, just spread over a few ms.
	var k := 1.0 if mouse_smoothing <= 0.0 else 1.0 - exp(-delta / mouse_smoothing)
	var m := _mouse_pending * k
	_mouse_pending -= m
	var look := m * mouse_sensitivity

	var key := func(k1: Key) -> bool: return Input.is_physical_key_pressed(k1)
	var fwd := float(key.call(KEY_W)) - float(key.call(KEY_S))
	var side := float(key.call(KEY_D)) - float(key.call(KEY_A))
	var vert := float(key.call(KEY_SPACE)) - float(key.call(KEY_C) or key.call(KEY_CTRL))
	var b := global_transform.basis

	if mode == Mode.UPRIGHT:
		_yaw -= look.x
		_pitch = clampf(_pitch - look.y, -MAX_PITCH, MAX_PITCH)
		var target := Basis.from_euler(Vector3(_pitch, _yaw, 0.0))
		if _level_t >= 0.0:
			_level_t += delta
			var t := clampf(_level_t / LEVEL_TIME, 0.0, 1.0)
			t = t * t * (3.0 - 2.0 * t)   # ease in/out
			target = Basis(_level_from.slerp(target.get_rotation_quaternion(), t))
			if _level_t >= LEVEL_TIME:
				_level_t = -1.0
		global_transform.basis = target
		b = target
		# Forward follows the look direction; up/down is always straight up/down.
		var forward := -b.z
		var right := Vector3(b.x.x, 0.0, b.x.z).normalized()
		var dir := forward * fwd + right * side
		if dir.length() > 1.0:
			dir = dir.normalized()
		dir += Vector3.UP * vert
		_move(dir, delta)
	else:
		# Rotations around the ship's own axes (no gimbal lock: we turn the basis directly).
		var roll_in := float(key.call(KEY_Q)) - float(key.call(KEY_E))
		_roll_rate = lerpf(_roll_rate, roll_in * roll_speed, 1.0 - exp(-8.0 * delta))
		var q := b.get_rotation_quaternion()
		q = q * Quaternion(Vector3.UP, -look.x)
		q = q * Quaternion(Vector3.RIGHT, -look.y)
		q = q * Quaternion(Vector3.BACK, _roll_rate * delta)
		b = Basis(q.normalized())
		global_transform.basis = b
		var dir := b * Vector3(side, vert, -fwd)
		if dir.length() > 1.0:
			dir = dir.normalized()
		_move(dir, delta)


func _move(dir: Vector3, delta: float) -> void:
	var s := speed * (4.0 if Input.is_physical_key_pressed(KEY_SHIFT) else 1.0)
	_velocity = _velocity.lerp(dir * s, 1.0 - exp(-acceleration * delta))
	global_position += _velocity * delta


# ---- numbers for the HUD --------------------------------------------------

## x = yaw (radians, Godot convention), y = pitch (radians)
func _heading_and_pitch() -> Vector2:
	var b := global_transform.basis
	var f := -b.z
	var h := Vector3(f.x, 0.0, f.z)
	if h.length() < 0.05:
		# Looking nearly straight up/down: the top of the screen shows the heading.
		h = b.y * (-signf(f.y))
		h.y = 0.0
	h = h.normalized()
	var yaw := atan2(-h.x, -h.z)
	var pitch := clampf(asin(clampf(f.y, -1.0, 1.0)), -MAX_PITCH, MAX_PITCH)
	return Vector2(yaw, pitch)


## Compass heading in degrees, 0 = north (game -Z), 90 = east (+X).
func heading_degrees() -> float:
	var f := -global_transform.basis.z
	var h := Vector2(f.x, -f.z)
	if h.length() < 0.05:
		var u := global_transform.basis.y * (-signf(f.y))
		h = Vector2(u.x, -u.z)
	return fposmod(rad_to_deg(atan2(h.x, h.y)), 360.0)


func pitch_degrees() -> float:
	return rad_to_deg(asin(clampf(-global_transform.basis.z.y, -1.0, 1.0)))


## Positive = rolled to the right (right side down).
func roll_degrees() -> float:
	var b := global_transform.basis
	return rad_to_deg(atan2(-b.x.y, b.y.y))
