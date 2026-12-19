class_name CaveWalker
extends CharacterBody3D
## Walk through the cave on foot. The origin is at the feet; the camera follows at eye height.
##
##   mouse: look   W A S D: walk   Shift: hurry   Space: jump, or hold it at a wall to climb
##   C: crouch     Ctrl: crawl     U: unstuck (back to the last good spot; twice: to the start)
##
## You duck by yourself under low ceilings, and step up onto ledges up to knee height.

signal ready_to_walk             ## standing on the floor, the rock around is solid
signal no_floor                  ## there is nothing to stand on anywhere near the start

const STAND := 1.75
const CROUCH := 1.0
const CRAWL := 0.5
const BODY := 0.2                ## radius of the body
const STEP := 0.45               ## ledges up to this high are just walked onto
const WALK_SPEED := 1.7
const HURRY := 2.1
const CLIMB_SPEED := 1.1
const JUMP := 3.3
const GRAVITY := 9.8
const MAX_PITCH := deg_to_rad(89.0)

var camera: Camera3D
var rock: CaveCollision
var start := Vector3.ZERO
var look := Vector3.FORWARD
var active := true               ## false while a map or a text box has the keyboard
var standing := false            ## true once the player has been put on the floor
var drive := Vector3.ZERO        ## set by tests: walk this way instead of reading the keys
var drive_climb := false
var mouse_sensitivity := 0.0022

var _yaw := 0.0
var _pitch := 0.0
var _height := STAND
var _shape := CapsuleShape3D.new()
var _col := CollisionShape3D.new()
var _eye := 0.0                  ## smoothed eye height above the origin
var _lift := 0.0                 ## what is left of a step, so the view glides up instead of jumping
var _prev := Vector3.ZERO        ## where the feet were one physics step ago
var _safe: Array = []            ## good places walked over, newest last
var _last_unstuck := -10.0
var _gave_up := false
var _usual_radius := 0.0         ## of the solid rock, while looking further for a floor
var rescues := 0                 ## times the player fell out of the scan and was put back


func _ready() -> void:
	_shape.radius = BODY
	_col.shape = _shape
	add_child(_col)
	_set_height(STAND)
	_eye = STAND - 0.12
	collision_layer = 2
	collision_mask = 1
	floor_max_angle = deg_to_rad(52)
	floor_snap_length = 0.3
	safe_margin = 0.01
	global_position = start
	_prev = start
	rock.centre = start
	_yaw = atan2(-look.x, -look.z)
	_pitch = asin(clampf(look.y, -1.0, 1.0))


func _set_height(h: float) -> void:
	_height = h
	_shape.height = maxf(h, BODY * 2.0)
	_col.position.y = _shape.height / 2.0


func _unhandled_input(event: InputEvent) -> void:
	if not active:
		return
	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		_yaw -= event.relative.x * mouse_sensitivity
		_pitch = clampf(_pitch - event.relative.y * mouse_sensitivity, -MAX_PITCH, MAX_PITCH)
	elif event is InputEventMouseButton and event.pressed and Input.mouse_mode != Input.MOUSE_MODE_CAPTURED and not get_tree().paused:
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
		get_viewport().set_input_as_handled()
	elif event is InputEventKey and event.pressed and not event.echo and event.physical_keycode == KEY_U:
		unstuck()


func turn_to(dir: Vector3) -> void:
	_yaw = atan2(-dir.x, -dir.z)
	_pitch = asin(clampf(dir.normalized().y, -1.0, 1.0))


func _process(delta: float) -> void:
	var f := clampf(Engine.get_physics_interpolation_fraction(), 0.0, 1.0)
	_eye = lerpf(_eye, maxf(_height - 0.12, 0.25), 1.0 - exp(-10.0 * delta))
	_lift *= exp(-12.0 * delta)
	camera.global_position = _prev.lerp(global_position, f) + Vector3.UP * (_eye - _lift)
	camera.global_transform.basis = Basis.from_euler(Vector3(_pitch, _yaw, 0.0))


func _physics_process(delta: float) -> void:
	_prev = global_position
	rock.centre = global_position + Vector3.UP * 0.8
	if not standing:
		if not _gave_up and rock.is_ready(6.0 if _usual_radius == 0.0 else rock.radius - 1.0):
			_land()
		return
	if not rock.is_ready(2.0):
		return                       # never walk into rock that is not solid yet
	var key := func(k: Key) -> bool: return active and Input.is_physical_key_pressed(k)
	var in_dir := Vector3(float(key.call(KEY_D)) - float(key.call(KEY_A)), 0, float(key.call(KEY_S)) - float(key.call(KEY_W)))
	var dir := Basis(Vector3.UP, _yaw) * in_dir
	if drive != Vector3.ZERO:
		dir = Vector3(drive.x, 0, drive.z)
	if dir.length() > 1.0:
		dir = dir.normalized()

	# how tall can we be here and one step ahead?
	var want := STAND
	if key.call(KEY_CTRL):
		want = CRAWL
	elif key.call(KEY_C):
		want = CROUCH
	want = clampf(minf(want, _headroom(dir)), CRAWL, STAND)
	if want < _height:
		_set_height(maxf(want, _height - 5.0 * delta))
	elif want > _height + 0.02:
		var up := minf(want - _height, 3.0 * delta)
		if not test_move(global_transform, Vector3.UP * (up + 0.03)):
			_set_height(_height + up)

	# scans have gaps and open ends: do not step out where there is nothing at all below
	if dir != Vector3.ZERO and _void_at(global_position + dir * 0.45):
		var along := Vector3.ZERO
		for a in [0.6, -0.6, 1.2, -1.2]:     # try to walk along the edge instead
			var d := dir.rotated(Vector3.UP, a)
			if not _void_at(global_position + d * 0.45):
				along = d * 0.6
				break
		dir = along

	var speed := WALK_SPEED * lerpf(0.4, 1.0, inverse_lerp(CRAWL, STAND, _height))
	if key.call(KEY_SHIFT):
		speed *= HURRY
	var on_floor := is_on_floor()
	var climb: bool = key.call(KEY_SPACE) or drive_climb
	var flat := Vector3(velocity.x, 0, velocity.z)
	flat = flat.lerp(dir * speed, 1.0 - exp(-(12.0 if on_floor else 4.0) * delta))
	var vy := velocity.y
	if on_floor:
		vy = JUMP if climb and not is_on_wall() else 0.0
	else:
		vy -= GRAVITY * delta
	if climb and is_on_wall():
		vy = CLIMB_SPEED
		if dir == Vector3.ZERO:          # hold on to the wall
			flat = -get_wall_normal() * Vector3(1, 0, 1) * 0.5
	elif is_on_wall_only() and dir != Vector3.ZERO and vy < -1.5 and dir.dot(get_wall_normal()) < -0.3:
		vy = -1.5                        # pushing against the wall: slide down it slowly
	velocity = Vector3(flat.x, vy, flat.z)
	var wish := flat * delta
	move_and_slide()
	if on_floor and not climb and is_on_wall() and wish.length() > 0.004:
		_step_up(wish)
	if is_on_floor():
		if _safe.is_empty() or _safe[-1].distance_to(global_position) > 1.0:
			_safe.append(global_position)
			if _safe.size() > 200:
				_safe.pop_front()
	elif not _safe.is_empty() and global_position.y < streamer_floor() - 3.0:
		rescues += 1
		unstuck()                        # fell out through a gap in the scan


func _void_at(p: Vector3) -> bool:
	var from := p + Vector3.UP * 0.3     # low enough to be under any rock we are crawling under
	var space := get_world_3d().direct_space_state
	if not space.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + Vector3.DOWN * 30.0, 1)).is_empty():
		return false
	return not rock.maybe_below(p)


func streamer_floor() -> float:
	if not has_meta("floor"):
		var y := INF
		for t in rock.streamer._tiles:
			y = minf(y, t["box"].position.y)
		set_meta("floor", y)
	return get_meta("floor")


## Free height above the feet, here and just ahead (rays, so a rough floor does not matter).
func _headroom(dir: Vector3) -> float:
	var space := get_world_3d().direct_space_state
	var best := STAND + 0.1
	var ahead := dir * 0.35
	var side := Vector3(-dir.z, 0, dir.x) * 0.15
	for o in [Vector3.ZERO, ahead, ahead + side, ahead - side]:
		var from: Vector3 = global_position + o + Vector3.UP * 0.3
		var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + Vector3.UP * (STAND - 0.2), 1))
		if not hit.is_empty():
			# under 0.45 m it is a step or a wall, not a low ceiling
			var h: float = hit["position"].y - global_position.y - 0.04
			if h > CRAWL - 0.05:
				best = minf(best, h)
	return best


## Walking against a ledge: up, forward, and down onto it, if there is room and a floor.
func _step_up(wish: Vector3) -> void:
	var t := global_transform
	var up := Vector3.UP * STEP
	var hit := KinematicCollision3D.new()
	if test_move(t, up, hit):
		up = hit.get_travel()
	t.origin += up
	var fwd := wish.normalized() * maxf(wish.length(), 0.12)
	if test_move(t, fwd):
		return
	t.origin += fwd
	if not test_move(t, -up - Vector3.UP * 0.05, hit):
		return
	if hit.get_normal().angle_to(Vector3.UP) > floor_max_angle:
		return
	var to := t.origin + hit.get_travel()
	var gain := to.y - global_position.y
	if gain < 0.02:
		return
	_lift += gain
	global_position = to
	_prev += Vector3.UP * gain


## First placement: straight down from the start point to the floor, or the nearest spot that fits.
func _land() -> void:
	for ring in 9:
		for k in (1 if ring == 0 else 10):
			var o := Vector3.ZERO if ring == 0 else Vector3.FORWARD.rotated(Vector3.UP, TAU * k / 10.0) * ring * 0.4
			for h in [STAND, CROUCH, CRAWL]:
				var p = _floor_under(start + o, h)
				if p != null:
					_set_height(h)
					global_position = p
					_prev = p
					velocity = Vector3.ZERO
					_eye = h - 0.12
					_safe = [p]
					start = p + Vector3.UP * 0.3
					_landed()
					return
	if rock.radius < 35.0:               # high up in a big room: the floor is not solid yet
		if _usual_radius == 0.0:
			_usual_radius = rock.radius
		rock.radius = minf(maxf(rock.radius * 1.6, 16.0), 35.0)
		return
	var near = _nearest_floor()
	if near == null:
		_gave_up = true
		no_floor.emit()
		return
	_set_height(near[1])
	global_position = near[0]
	_prev = near[0]
	velocity = Vector3.ZERO
	_safe = [near[0]]
	start = near[0] + Vector3.UP * 0.3
	_landed()


## No floor straight below the start: the nearest one anywhere around, under any roof.
func _nearest_floor() -> Variant:
	var space := get_world_3d().direct_space_state
	var best = null
	for x in range(-24, 25):
		for z in range(-24, 25):
			var top := start + Vector3(x * 0.5, 25.0, z * 0.5)
			for layer in 12:
				var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(top, top + Vector3.DOWN * 60.0, 1))
				if hit.is_empty():
					break
				var p: Vector3 = hit["position"]
				top = p + Vector3.DOWN * 0.02
				if absf(hit["normal"].y) < 0.7 or best != null and p.distance_to(start) >= best[0].distance_to(start):
					continue
				if space.intersect_ray(PhysicsRayQueryParameters3D.create(p + Vector3.UP * 0.05, p + Vector3.UP * 40.0, 1)).is_empty():
					continue             # on top of the cave, not in it
				for h in [STAND, CROUCH, CRAWL]:
					var q = _fits(p, h)
					if q != null:
						best = [q, h]
						break
	return best


func _landed() -> void:
	if _usual_radius > 0.0:
		rock.radius = _usual_radius
		_usual_radius = 0.0
	rock.build_ms = 2.5
	standing = true
	ready_to_walk.emit()


func _floor_under(from: Vector3, h: float) -> Variant:
	var space := get_world_3d().direct_space_state
	if from != start:                    # not through a wall
		if not space.intersect_ray(PhysicsRayQueryParameters3D.create(start, from, 1)).is_empty():
			return null
	var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + Vector3.DOWN * 40.0, 1))
	if hit.is_empty() or absf(hit["normal"].y) < 0.7:
		return null
	return _fits(hit["position"], h)


## Feet position for a body of height h on the floor at p, or null if it does not fit.
func _fits(p: Vector3, h: float) -> Variant:
	var space := get_world_3d().direct_space_state
	var q := PhysicsShapeQueryParameters3D.new()
	var s := CapsuleShape3D.new()
	s.radius = BODY
	s.height = h
	q.shape = s
	q.collision_mask = 1
	for lift in [0.04, 0.12, 0.25]:
		q.transform = Transform3D(Basis(), p + Vector3.UP * (h / 2.0 + lift))
		if space.intersect_shape(q, 1).is_empty():
			return p + Vector3.UP * lift
	return null


## U: back to the last good spot a few metres ago; again within 3 seconds: back to the start.
func unstuck() -> void:
	var now := Time.get_ticks_msec() / 1000.0
	if now - _last_unstuck < 3.0 or _safe.is_empty():
		_safe.clear()
		standing = false
		rock.build_ms = 12.0
		global_position = start
	else:
		var here := global_position
		var to: Vector3 = _safe.pop_back()
		while not _safe.is_empty() and to.distance_to(here) < 1.5:
			to = _safe.pop_back()
		global_position = to + Vector3.UP * 0.05
	_prev = global_position
	velocity = Vector3.ZERO
	_lift = 0.0
	_last_unstuck = now
