class_name CaveCollision
extends Node3D
## Makes the rock near the player solid (Jolt physics).
##
## Uses the middle detail level of the cave's tiles (shape error about 4 to 6 cm). Worker
## threads unpack a tile and cut it into pieces a few metres across; the main thread turns
## the nearest pieces into physics bodies, a little per frame, and drops them again when
## the player has moved on. So a cave of any length works, and nothing has to be prepared
## in the pipeline.
##
## It can also keep the tile's colours at hand (the scanner asks for the colour at a hit)
## and list where the floors are (the explorer mode hides batteries there).

const LEVEL := 1
const PIECE := 3.0               ## metres
const PIECE_TRIS := 2500         ## bigger pieces are cut up, so making one solid never takes long
const KEEP := 5.0                ## pieces go away this far beyond the radius
const MAX_JOBS := 4
const FLOOR_CELL := 0.5          ## metres

var streamer                     ## tile_streamer.gd; only its tile list and data are used
var centre := Vector3.ZERO
var radius := 12.0
var build_ms := 12.0             ## main-thread time for new pieces per step; less once the player walks
var with_colour := false
var with_floors := false
var new_floors: Array = []       ## Dictionaries Vector3i cell -> floor height, for whoever wants them

var stats := {"pieces": 0, "build_ms_max": 0.0, "tiles": 0, "job_ms": 0.0}

var _tiles := {}                 ## tile index -> {"pieces": Array, "tile": Dictionary}, or null while loading
var _by_body := {}               ## body RID -> piece
var _wanted: Array = []          ## pieces to build, furthest first
var _done: Array = []
var _lock := Mutex.new()
var _tasks: Array = []
var _planned_at := Vector3(INF, INF, INF)
var _planned_r := 0.0
var _dirty := true
var _wait := 0.0


func _physics_process(_delta: float) -> void:
	_take_finished()
	_wait -= _delta
	if (_dirty and (_wait <= 0.0 or _wanted.is_empty())) or centre.distance_to(_planned_at) > 0.5 or radius != _planned_r:
		_plan()
	var t0 := Time.get_ticks_usec()
	while not _wanted.is_empty() and Time.get_ticks_usec() - t0 < build_ms * 1000.0:
		_build(_wanted.pop_back())
	stats["build_ms_max"] = maxf(stats["build_ms_max"], (Time.get_ticks_usec() - t0) / 1000.0)


## Is all rock within r metres of the player solid?
func is_ready(r: float) -> bool:
	if _dirty or centre.distance_to(_planned_at) > 1.0:
		return false
	for i in _near_tiles(r):
		if _tiles.get(i) == null:
			return false
	return _wanted.is_empty() or _dist(_wanted[-1]["box"]) > r


## Could there be rock below p that is not solid yet (the bottom of a deep pit)?
func maybe_below(p: Vector3) -> bool:
	for i in _near_tiles(radius + 30.0):
		var t = _tiles.get(i)
		if t == null:
			if _is_below(streamer._tiles[i]["box"], p):
				return true
			continue
		for piece in t["pieces"]:
			if not piece.has("body") and _is_below(piece["box"], p):
				return true
	return false


func _is_below(b: AABB, p: Vector3) -> bool:
	return b.position.y < p.y and p.x >= b.position.x and p.x <= b.end.x and p.z >= b.position.z and p.z <= b.end.z


func _dist(b: AABB) -> float:
	return centre.distance_to(centre.clamp(b.position, b.end))


func _near_tiles(r: float) -> Array:
	var out := []
	var cell: float = streamer.CELL
	var c0 := Vector3i(((centre - Vector3.ONE * r) / cell).floor())
	var c1 := Vector3i(((centre + Vector3.ONE * r) / cell).floor())
	for x in range(c0.x, c1.x + 1):
		for y in range(c0.y, c1.y + 1):
			for z in range(c0.z, c1.z + 1):
				for i in streamer._grid.get(Vector3i(x, y, z), []):
					if not i in out and _dist(streamer._tiles[i]["box"]) <= r:
						out.append(i)
	return out


func _plan() -> void:
	var t0 := Time.get_ticks_usec()
	_dirty = false
	_wait = 0.3                      # while tiles keep coming in, do not sort everything for each one
	_planned_at = centre
	_planned_r = radius
	var near := _near_tiles(radius + 3.0)
	near.sort_custom(func(a, b): return _dist(streamer._tiles[a]["box"]) < _dist(streamer._tiles[b]["box"]))
	for i in near:
		if not _tiles.has(i):
			if _tasks.size() >= MAX_JOBS:
				break
			_tiles[i] = null
			var lods: Array = streamer._tiles[i]["meta"]["lods"]
			var l: Dictionary = lods[mini(LEVEL, lods.size() - 1)].duplicate(true)
			_tasks.append(WorkerThreadPool.add_task(_load.bind(i, l, with_colour, with_floors), false, "cave collision"))
	_wanted.clear()
	for i in _tiles.keys():
		var t = _tiles[i]
		if t == null:
			continue
		var any := false
		for p in t["pieces"]:
			var d := _dist(p["box"])
			if d > radius + KEEP:
				_drop(p)
			else:
				any = true
				if d <= radius and not p.has("body"):
					p["d"] = d
					_wanted.append(p)
		if not any and _dist(streamer._tiles[i]["box"]) > radius + KEEP + 3.0:
			t["pieces"].clear()      # pieces point back at their tile: break the circle
			_tiles.erase(i)
	_wanted.sort_custom(func(a, b): return a["d"] > b["d"])
	stats["plan_ms_max"] = maxf(stats.get("plan_ms_max", 0.0), (Time.get_ticks_usec() - t0) / 1000.0)


func _build(p: Dictionary) -> void:
	if p.has("body"):
		return
	var s := PhysicsServer3D.concave_polygon_shape_create()
	PhysicsServer3D.shape_set_data(s, {"faces": p["faces"], "backface_collision": true})
	var b := PhysicsServer3D.body_create()
	PhysicsServer3D.body_set_mode(b, PhysicsServer3D.BODY_MODE_STATIC)
	PhysicsServer3D.body_add_shape(b, s)
	PhysicsServer3D.body_set_collision_layer(b, 1)
	PhysicsServer3D.body_set_collision_mask(b, 0)
	PhysicsServer3D.body_set_param(b, PhysicsServer3D.BODY_PARAM_FRICTION, 0.9)
	PhysicsServer3D.body_set_space(b, get_world_3d().space)
	p["body"] = b
	p["shape"] = s
	_by_body[b] = p
	stats["pieces"] += 1


func _drop(p: Dictionary) -> void:
	if p.has("body"):
		_by_body.erase(p["body"])
		PhysicsServer3D.free_rid(p["body"])
		PhysicsServer3D.free_rid(p["shape"])
		p.erase("body")
		p.erase("shape")


func _take_finished() -> void:
	_lock.lock()
	var got := _done
	_done = []
	_lock.unlock()
	for r in got:
		_tiles[r["i"]] = r
		stats["tiles"] += 1
		stats["job_ms"] += r["ms"]
		if with_floors:
			new_floors.append(r["floors"])
	var before := _tasks.size()
	_tasks = _tasks.filter(func(id):
		if WorkerThreadPool.is_task_completed(id):
			WorkerThreadPool.wait_for_task_completion(id)
			return false
		return true)
	if not got.is_empty() or _tasks.size() < before:
		_dirty = true


## The scan colour where a ray hit (result of intersect_ray), or null if there is none.
func colour_at(hit: Dictionary) -> Variant:
	var p = _by_body.get(hit["rid"])
	var f: int = hit.get("face_index", -1)
	if p == null or f < 0:
		return null
	var t: Dictionary = p["tile"]
	var img: Image = t.get("img")
	if img == null:
		return null
	var faces: PackedVector3Array = p["faces"]
	var a := faces[f * 3]
	var e1 := faces[f * 3 + 1] - a
	var e2 := faces[f * 3 + 2] - a
	var q: Vector3 = hit["position"] - a
	var d11 := e1.dot(e1)
	var d12 := e1.dot(e2)
	var d22 := e2.dot(e2)
	var k := d11 * d22 - d12 * d12
	if k < 1e-14:
		return null
	var q1 := q.dot(e1)
	var q2 := q.dot(e2)
	var v := clampf((d22 * q1 - d12 * q2) / k, 0.0, 1.0)
	var w := clampf((d11 * q2 - d12 * q1) / k, 0.0, 1.0 - v)
	var tri: int = p["tris"][f] * 3
	var idx: PackedInt32Array = t["idx"]
	var uv: PackedVector2Array = t["uv"]
	var at := uv[idx[tri]] * (1.0 - v - w) + uv[idx[tri + 1]] * v + uv[idx[tri + 2]] * w
	var sz := img.get_size()
	return img.get_pixel(clampi(int(at.x * sz.x), 0, sz.x - 1), clampi(int(at.y * sz.y), 0, sz.y - 1))


# ---------------------------------------------------------------- worker thread

func _load(i: int, l: Dictionary, colour: bool, floors: bool) -> void:
	var t0 := Time.get_ticks_usec()
	var bufs := {}
	var parts := ["pos", "idx", "uv", "col"] if colour else ["pos", "idx"]
	streamer._file_lock.lock()
	for k in parts:
		var off := int(l["parts"][k][0])
		var n := int(l["parts"][k][1])
		if streamer._file:
			streamer._file.seek(off)
			bufs[k] = streamer._file.get_buffer(n)
		else:
			bufs[k] = streamer._mem.slice(off, off + n)
	streamer._file_lock.unlock()
	var nv := int(l["verts"])
	var nt := int(l["tris"])
	var pimg := Image.create_from_data(nv, 1, false, Image.FORMAT_RGB16,
			bufs["pos"].decompress(int(l["raw"]["pos"]), FileAccess.COMPRESSION_DEFLATE))
	pimg.convert(Image.FORMAT_RGBF)
	var size := Vector3(l["size"][0], l["size"][1], l["size"][2])
	var lo := Vector3(l["lo"][0], l["lo"][1], l["lo"][2])
	var verts := Transform3D(Basis.from_scale(size), lo) * pimg.get_data().to_vector3_array()
	var raw: PackedByteArray = bufs["idx"].decompress(int(l["raw"]["idx"]), FileAccess.COMPRESSION_DEFLATE)
	var idx := PackedInt32Array()
	if raw.size() > nt * 6:
		idx = raw.to_int32_array()
	else:
		idx.resize(nt * 3)
		for k in nt * 3:
			idx[k] = raw.decode_u16(k * 2)
	var out := {"i": i, "idx": idx if colour else PackedInt32Array(), "pieces": [], "floors": {}}
	if colour:
		var uimg := Image.create_from_data(nv, 1, false, Image.FORMAT_RG16,
				bufs["uv"].decompress(int(l["raw"]["uv"]), FileAccess.COMPRESSION_DEFLATE))
		uimg.convert(Image.FORMAT_RGF)
		out["uv"] = uimg.get_data().to_vector2_array()
		out["img"] = _colours(bufs["col"], l.get("gpu", {}).get("col"))
	var cells := {}
	for t in nt:
		var a := verts[idx[t * 3]]
		var b := verts[idx[t * 3 + 1]]
		var c := verts[idx[t * 3 + 2]]
		var key := Vector3i(((a + b + c) / (3.0 * PIECE)).floor())
		var cell = cells.get(key)
		if cell == null:
			cell = [PackedVector3Array(), PackedInt32Array()]
			cells[key] = cell
		cell[0].append(a)
		cell[0].append(b)
		cell[0].append(c)
		cell[1].append(t)
		if floors:
			_add_floor(out["floors"], a, b - a, c - a)
	for key in cells:
		_add_piece(out, cells[key][0], cells[key][1])
	out["ms"] = (Time.get_ticks_usec() - t0) / 1000.0
	_lock.lock()
	_done.append(out)
	_lock.unlock()


## Note a piece, or two halves of it (across its longest side) if it has too many triangles.
func _add_piece(out: Dictionary, faces: PackedVector3Array, tris: PackedInt32Array) -> void:
	var box := AABB(faces[0], Vector3.ZERO)
	for v in faces:
		box = box.expand(v)
	if tris.size() <= PIECE_TRIS or box.size.length() < 0.2:
		out["pieces"].append({"box": box, "faces": faces, "tris": tris, "tile": out})
		return
	var axis := box.get_longest_axis_index()
	var at := PackedFloat32Array()
	at.resize(tris.size())
	for i in tris.size():
		at[i] = faces[i * 3][axis] + faces[i * 3 + 1][axis] + faces[i * 3 + 2][axis]
	var sorted := at.duplicate()
	sorted.sort()
	var mid := sorted[sorted.size() / 2]
	var f := [PackedVector3Array(), PackedVector3Array()]
	var t := [PackedInt32Array(), PackedInt32Array()]
	for i in tris.size():
		var k := 0 if at[i] < mid else 1
		f[k].append(faces[i * 3])
		f[k].append(faces[i * 3 + 1])
		f[k].append(faces[i * 3 + 2])
		t[k].append(tris[i])
	if t[0].is_empty():              # all in the same place: leave it
		out["pieces"].append({"box": box, "faces": faces, "tris": tris, "tile": out})
		return
	for k in 2:
		_add_piece(out, f[k], t[k])


func _colours(data: PackedByteArray, gpu) -> Image:
	var img: Image
	if gpu != null:
		img = Image.create_from_data(int(gpu[0]), int(gpu[1]), true,
				Image.FORMAT_BPTC_RGBA if gpu[2] == "bc7" else Image.FORMAT_DXT1,
				data.decompress(int(gpu[3]), FileAccess.COMPRESSION_ZSTD))
		if img.decompress() != OK:
			return null
	else:
		img = Image.new()
		if img.load_webp_from_buffer(data) != OK:
			return null
	img.clear_mipmaps()
	if img.get_format() != Image.FORMAT_RGB8:
		img.convert(Image.FORMAT_RGB8)
	return img


## Note the height of near-level rock, cell by cell. (Ceilings get in too; the explorer mode
## only uses cells it can reach step by step from the player's own floor.)
func _add_floor(floors: Dictionary, a: Vector3, e1: Vector3, e2: Vector3) -> void:
	var n := e1.cross(e2)
	if absf(n.y) < 0.75 * n.length() or n.length() < 1e-8:
		return
	var steps := clampi(int(ceil(maxf(e1.length(), e2.length()) / (FLOOR_CELL * 0.8))), 1, 12)
	for i in steps:
		for j in steps - i:
			var p := a + e1 * ((i + 0.33) / steps) + e2 * ((j + 0.33) / steps)
			floors[Vector3i((p / FLOOR_CELL).floor())] = p.y


func _exit_tree() -> void:
	for id in _tasks:
		WorkerThreadPool.wait_for_task_completion(id)
	_tasks.clear()
	for p in _by_body.values():
		_drop(p)
	for t in _tiles.values():          # pieces point back at their tile: break the circle
		if t != null:
			t["pieces"].clear()
	for t in _done:
		t["pieces"].clear()
