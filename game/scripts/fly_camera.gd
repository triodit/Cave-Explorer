extends Camera3D
## Free-fly camera. No collision yet: you can fly through walls.
##   mouse: look      W A S D: move      Space / E: up      Ctrl / Q: down
##   Shift: 4x faster      mouse wheel: change speed

var speed := 2.0              # metres per second
var mouse_sensitivity := 0.0025
var _yaw := 0.0
var _pitch := 0.0


func sync_angles() -> void:
	_yaw = rotation.y
	_pitch = rotation.x


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		_yaw -= event.relative.x * mouse_sensitivity
		_pitch = clampf(_pitch - event.relative.y * mouse_sensitivity, -1.55, 1.55)
		rotation = Vector3(_pitch, _yaw, 0)
	elif event is InputEventMouseButton and event.pressed:
		if event.button_index == MOUSE_BUTTON_WHEEL_UP:
			speed = minf(speed * 1.25, 60.0)
		elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			speed = maxf(speed / 1.25, 0.1)
		elif Input.mouse_mode != Input.MOUSE_MODE_CAPTURED:
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func _process(delta: float) -> void:
	var move := Vector3.ZERO
	if Input.is_physical_key_pressed(KEY_W): move.z -= 1
	if Input.is_physical_key_pressed(KEY_S): move.z += 1
	if Input.is_physical_key_pressed(KEY_A): move.x -= 1
	if Input.is_physical_key_pressed(KEY_D): move.x += 1
	var vertical := 0.0
	if Input.is_physical_key_pressed(KEY_SPACE) or Input.is_physical_key_pressed(KEY_E): vertical += 1
	if Input.is_physical_key_pressed(KEY_CTRL) or Input.is_physical_key_pressed(KEY_Q): vertical -= 1
	if move == Vector3.ZERO and vertical == 0.0:
		return
	var s := speed * (4.0 if Input.is_physical_key_pressed(KEY_SHIFT) else 1.0)
	var world := global_transform.basis * move.normalized()
	world.y += vertical
	global_position += world * s * delta
