class_name CaveExplorer
extends Node3D
## Explorer mode: a dark cave and a headlamp whose battery runs down.
##   F: headlamp on/off   R: put in a fresh battery   left mouse or 1: throw a glowstick
##   right mouse or 2: set down a lit candle   E: light or put out a candle, take back a glowstick
##
## Supplies lie on the cave floor. They are placed as you go, only where the floor can be
## followed step by step from where you stand, so none end up in places you cannot reach.

signal changed
signal say(text: String)

const BATTERY_LIFE := 240.0      ## seconds of light per battery
const LOW := 0.2
const STICK_LIFE := 900.0
const CANDLE_LIFE := 600.0
const SPACING := 11.0            ## metres between supplies
const FIRST := 5.0               ## nothing closer to the start than this
const STICK_COLOURS := [Color(0.25, 1.0, 0.3), Color(0.25, 0.65, 1.0), Color(1.0, 0.6, 0.15), Color(0.9, 0.3, 1.0)]
const BODY_GLOW := Color(1.0, 0.06, 0.03)
const BODY_RANGE := 2.6

var camera: Camera3D
var walker: CaveWalker
var rock: CaveCollision
var lamp: SpotLight3D
var active := true

var charge := 1.0
var lamp_on := true
var batteries := 1
var sticks := 10
var candles := 5
var found := 0

var glows: Array = []            ## placed lights: {"kind", "node", "born", "colour", "lit", "left"}
var supplies: Array = []         ## on the floor: {"kind", "node", "pos"}

var _lights := GlowLights.new()
var _t := 0.0
var _base_energy := 3.0
var _warned := false
var _body: MeshInstance3D
var _noise := FastNoiseLite.new()

# where can be walked: floor cells reached from the start, found bit by bit as rock loads
var _floor := {}                 ## cell -> height
var _reached := {}               ## cell -> true
var _edge: Array = []            ## reached cells whose neighbours are still to be looked at
var _spots: Array = []           ## cells that may get a supply once the rock there is solid
var _seeded := false
var _salt := randi()
var _spot_i := 0


func _ready() -> void:
	_noise.frequency = 1.0
	_base_energy = lamp.light_energy
	_body = _make_stick(BODY_GLOW)
	add_child(_body)
	rock.with_floors = true


func _unhandled_input(event: InputEvent) -> void:
	if not active or not walker.standing:
		return
	if event is InputEventMouseButton and event.pressed and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		if event.button_index == MOUSE_BUTTON_LEFT:
			throw_stick()
		elif event.button_index == MOUSE_BUTTON_RIGHT:
			put_candle()
	elif event is InputEventKey and event.pressed and not event.echo:
		match event.physical_keycode:
			KEY_F:
				lamp_on = not lamp_on
				changed.emit()
			KEY_R:
				swap_battery()
			KEY_1:
				throw_stick()
			KEY_2:
				put_candle()
			KEY_E:
				use()


func swap_battery() -> void:
	if batteries <= 0:
		say.emit("No spare batteries. Look for a blinking green light.")
		return
	batteries -= 1
	charge = 1.0
	lamp_on = true
	_warned = false
	changed.emit()


func throw_stick() -> void:
	if sticks <= 0:
		say.emit("No glowsticks left")
		return
	sticks -= 1
	var colour: Color = STICK_COLOURS[glows.size() % STICK_COLOURS.size()]
	var body := _make_stick(colour)
	add_child(body)
	var b := camera.global_transform.basis
	# start inside the player's own body, so it can never begin behind a wall
	body.global_position = camera.global_position - Vector3.UP * 0.1
	body.global_transform.basis = Basis.from_euler(Vector3(randf() * TAU, randf() * TAU, 0))
	glows.append({"kind": "stick", "node": body, "born": _t, "colour": colour, "lit": true, "left": STICK_LIFE,
			"v": -b.z * 5.0 + Vector3.UP * 1.2 + walker.velocity * 0.5,
			"spin": Vector3(randf_range(-9, 9), randf_range(-9, 9), randf_range(-9, 9))})
	changed.emit()


## Thrown sticks follow a ray from one step to the next and bounce where it hits. (As physics
## bodies, such thin things slipped through the paper-thin rock.)
func _fly_sticks(delta: float) -> void:
	var space := get_world_3d().direct_space_state
	for g in glows.duplicate():
		if not g.has("v"):
			continue
		var node: Node3D = g["node"]
		var p := node.global_position
		g["v"] += Vector3.DOWN * CaveWalker.GRAVITY * delta
		var to: Vector3 = p + g["v"] * delta
		var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(p, to, 1))
		if hit.is_empty():
			node.global_position = to
			node.rotation += g["spin"] * delta
			if to.y < walker.streamer_floor() - 3.0:
				node.queue_free()        # fell out through a gap in the scan: have it back
				glows.erase(g)
				sticks += 1
				changed.emit()
			continue
		var n: Vector3 = hit["normal"]
		if n.dot(g["v"]) > 0.0:
			n = -n
		node.global_position = hit["position"] + n * 0.02
		g["v"] = g["v"].bounce(n) * 0.4
		g["spin"] *= 0.5
		if g["v"].length() < 0.6 and n.y > 0.3 or _t - g["born"] > 8.0:
			g.erase("v")                 # lies still, flat on the rock
			node.global_transform.basis = Basis(Quaternion(Vector3.UP, n.cross(Vector3(0.3, 0.2, 0.9)).normalized()))


## A candle stands on the floor where you look, at most an arm's length or so away.
func put_candle() -> void:
	if candles <= 0:
		say.emit("No candles left")
		return
	var space := get_world_3d().direct_space_state
	var from := camera.global_position
	var dir := -camera.global_transform.basis.z
	var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + dir * 2.2, 1))
	var above: Vector3 = hit["position"] - dir * 0.1 if not hit.is_empty() else from + dir * 1.0
	if hit.is_empty() or absf(hit["normal"].y) < 0.6 or dir.y > 0.0:
		hit = space.intersect_ray(PhysicsRayQueryParameters3D.create(above, above + Vector3.DOWN * 2.5, 1))
	if hit.is_empty() or absf(hit["normal"].y) < 0.5:      # then at your feet
		var feet := walker.global_position + Vector3.UP * 0.3
		hit = space.intersect_ray(PhysicsRayQueryParameters3D.create(feet, feet + Vector3.DOWN * 0.8, 1))
	if hit.is_empty() or absf(hit["normal"].y) < 0.4:
		say.emit("No level spot for a candle there")
		return
	candles -= 1
	var node := Node3D.new()
	var wax := MeshInstance3D.new()
	var cyl := CylinderMesh.new()
	cyl.top_radius = 0.022
	cyl.bottom_radius = 0.026
	cyl.height = 0.12
	wax.mesh = cyl
	wax.position.y = 0.05
	wax.material_override = _glow_material(Color(0.75, 0.55, 0.35), 1.0)
	node.add_child(wax)
	var flame := MeshInstance3D.new()
	var drop := SphereMesh.new()
	drop.radius = 0.016
	drop.height = 0.07
	flame.mesh = drop
	flame.position.y = 0.14
	flame.material_override = _glow_material(Color(1.0, 0.85, 0.5), 4.0)
	flame.name = "Flame"
	node.add_child(flame)
	add_child(node)
	node.global_position = hit["position"]
	glows.append({"kind": "candle", "node": node, "born": _t, "colour": Color(1.0, 0.55, 0.2), "lit": true, "left": CANDLE_LIFE})
	changed.emit()


## E: the nearest candle or glowstick within reach.
func use() -> void:
	var best = null
	var best_d := 2.0
	for g in glows:
		var d: float = g["node"].global_position.distance_to(walker.global_position + Vector3.UP * 0.4)
		if d < best_d:
			best = g
			best_d = d
	if best == null:
		return
	if best["kind"] == "stick":
		best["node"].queue_free()
		glows.erase(best)
		if best["left"] > STICK_LIFE * 0.1:
			sticks += 1
		else:
			say.emit("This one is burnt out")
	elif best["left"] <= 0.0:
		say.emit("This candle has burnt down")
	else:
		best["lit"] = not best["lit"]
	changed.emit()


func _process(delta: float) -> void:
	_t += delta
	if not walker.standing:
		return
	# the headlamp
	if lamp_on and charge > 0.0:
		var before := charge
		charge = maxf(charge - delta / BATTERY_LIFE, 0.0)
		if charge < LOW and not _warned:
			_warned = true
			say.emit("Battery low" + (": press R for a fresh one" if batteries > 0 else ""))
		if charge == 0.0:
			say.emit("The headlamp is dead" + (": press R" if batteries > 0 else ". Follow your glowsticks, or feel your way."))
		if int(before * 100.0) != int(charge * 100.0):
			changed.emit()
	lamp.visible = lamp_on and charge > 0.0
	var power := clampf(charge / LOW, 0.25, 1.0)
	if charge < 0.1 and _noise.get_noise_1d(_t * 9.0) > 0.25:
		power *= 0.3                 # flickers near the end
	lamp.light_energy = _base_energy * power

	# the red glowstick on your chest
	var b := camera.global_transform.basis
	var flat := Vector3(-b.z.x, 0, -b.z.z).normalized()
	var right := Vector3(-flat.z, 0, flat.x)
	var chest := camera.global_position - Vector3.UP * 0.34 + flat * 0.2 + right * 0.1
	_body.global_transform = Transform3D(Basis(Vector3.BACK, 0.35), chest)
	var lights := [[chest, BODY_RANGE, BODY_GLOW * 0.9]]
	for g in glows:
		if not g["lit"]:
			if g["kind"] == "candle":
				g["node"].get_node("Flame").visible = false
			continue
		g["left"] -= delta
		if g["left"] <= 0.0:
			g["lit"] = false
			continue
		var p: Vector3 = g["node"].global_position
		if g["kind"] == "stick":
			var k := clampf(g["left"] / (STICK_LIFE * 0.4), 0.0, 1.0)
			lights.append([p + Vector3.UP * 0.1, 4.0, g["colour"] * 1.1 * k])
		else:
			var flame: Node3D = g["node"].get_node("Flame")
			flame.visible = true
			var flick := 1.0 + 0.16 * _noise.get_noise_2d(_t * 6.0, g["born"] * 50.0)
			flame.scale = Vector3(1, flick, 1)
			lights.append([p + Vector3.UP * 0.2, 6.0 * flick, g["colour"] * 1.9 * flick])
	for s in supplies:
		var blink := 1.0 if fmod(_t + s["pos"].x, 1.6) < 0.25 else 0.12
		s["led"].scale = Vector3.ONE * (0.6 + blink * 0.6)
		if s["pos"].distance_to(camera.global_position) < 30.0:
			lights.append([s["pos"] + Vector3.UP * 0.22, 0.9, s["colour"] * 0.7 * blink])
	_lights.show(lights, camera.global_position)


func _physics_process(delta: float) -> void:
	if not walker.standing:
		return
	_fly_sticks(delta)
	_find_floor()
	for s in supplies.duplicate():
		var d: Vector3 = s["pos"] - walker.global_position
		if Vector2(d.x, d.z).length() < 0.75 and absf(d.y) < 1.3:
			_take(s)


func _take(s: Dictionary) -> void:
	supplies.erase(s)
	s["node"].queue_free()
	found += 1
	match s["kind"]:
		"battery":
			batteries += 1
			say.emit("Found a battery")
		"candle":
			candles += 2
			say.emit("Found two candles")
		"stick":
			sticks += 3
			say.emit("Found three glowsticks")
	changed.emit()


# ---------------------------------------------------------------- supplies on the floor

func _find_floor() -> void:
	var t0 := Time.get_ticks_usec()
	if not rock.new_floors.is_empty():
		var cells: Dictionary = rock.new_floors.pop_front()
		_floor.merge(cells)
		# go on from the edge of what was reached before
		for c in cells:
			if not _reached.has(c):
				for n in [c + Vector3i.LEFT, c + Vector3i.RIGHT, c + Vector3i.FORWARD, c + Vector3i.BACK]:
					if _reached.has(n):
						_edge.append(n)
	if not _seeded:
		var c := Vector3i((walker.global_position / CaveCollision.FLOOR_CELL).floor())
		for y in range(-2, 3):
			for x in range(-1, 2):
				for z in range(-1, 2):
					var k := c + Vector3i(x, y, z)
					if _floor.has(k) and not _reached.has(k):
						_reached[k] = true
						_edge.append(k)
						_seeded = true
	while not _edge.is_empty() and Time.get_ticks_usec() - t0 < 1000:
		var c: Vector3i = _edge.pop_back()
		var h: float = _floor[c]
		for x in range(-1, 2):
			for z in range(-1, 2):
				for y in range(-3, 3):
					var k := c + Vector3i(x, y, z)
					if _reached.has(k) or not _floor.has(k):
						continue
					var dh: float = _floor[k] - h
					if dh > 0.7 or dh < -1.2:
						continue
					_reached[k] = true
					_edge.append(k)
					if hash([k, _salt]) % 6 == 0:
						_spots.append(k)
	# a few spots per step: is there solid rock below, room above, and no supply close by?
	for n in mini(6, _spots.size()):
		_spot_i = (_spot_i + 1) % _spots.size()
		var k: Vector3i = _spots[_spot_i]
		var p := Vector3((k.x + 0.5) * CaveCollision.FLOOR_CELL, _floor[k], (k.z + 0.5) * CaveCollision.FLOOR_CELL)
		if p.distance_to(rock.centre) > rock.radius - 1.0:
			continue                 # not solid yet: ask again later
		_spots.remove_at(_spot_i)
		_try_supply(p)
		if _spots.is_empty():
			break


func _try_supply(p: Vector3) -> void:
	if p.distance_to(walker.global_position) < FIRST:
		return
	for s in supplies:
		if s["pos"].distance_to(p) < SPACING:
			return
	for q in _taken:
		if q.distance_to(p) < SPACING:
			return
	var space := get_world_3d().direct_space_state
	var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(p + Vector3.UP * 0.5, p + Vector3.DOWN * 0.5, 1))
	if hit.is_empty() or absf(hit["normal"].y) < 0.7:
		return
	var at: Vector3 = hit["position"]
	var roof := space.intersect_ray(PhysicsRayQueryParameters3D.create(at + Vector3.UP * 0.05, at + Vector3.UP * 40.0, 1))
	if roof.is_empty() or roof["position"].y - at.y < 0.7:
		return                       # no room, or on top of the cave's roof
	_taken.append(at)
	var roll := hash([_taken.size(), _salt]) % 10
	_add_supply("battery" if roll < 7 else ("candle" if roll < 8 else "stick"), at)


var _taken: Array = []           ## every place that ever had a supply, so nothing comes back


func _add_supply(kind: String, at: Vector3) -> void:
	var colour: Color = {"battery": Color(0.3, 1.0, 0.4), "candle": Color(1.0, 0.7, 0.3), "stick": Color(0.4, 0.7, 1.0)}[kind]
	var node := Node3D.new()
	var can := MeshInstance3D.new()
	var cyl := CylinderMesh.new()
	cyl.top_radius = 0.045
	cyl.bottom_radius = 0.045
	cyl.height = 0.17
	can.mesh = cyl
	can.position.y = 0.085
	var m := StandardMaterial3D.new()
	m.albedo_color = Color(0.85, 0.65, 0.15) if kind == "battery" else Color(0.7, 0.7, 0.72)
	m.emission_enabled = true
	m.emission = m.albedo_color
	m.emission_energy_multiplier = 0.06
	can.material_override = m
	node.add_child(can)
	var led := MeshInstance3D.new()
	var ball := SphereMesh.new()
	ball.radius = 0.02
	ball.height = 0.04
	led.mesh = ball
	led.position.y = 0.19
	led.material_override = _glow_material(colour, 2.0)
	node.add_child(led)
	add_child(node)
	node.global_position = at
	supplies.append({"kind": kind, "node": node, "led": led, "pos": at, "colour": colour})


func _make_stick(colour: Color) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var c := CapsuleMesh.new()
	c.radius = 0.012
	c.height = 0.15
	mi.mesh = c
	mi.material_override = _glow_material(colour, 1.6)
	return mi


func _glow_material(colour: Color, power: float) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.albedo_color = Color(colour.r * power, colour.g * power, colour.b * power)
	return m


func _exit_tree() -> void:
	GlowLights.off()
