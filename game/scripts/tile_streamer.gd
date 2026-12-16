extends Node3D
## Streams a tiled cave (format "tiles-v1", made by pipeline/tile_cave.py) while you fly.
##
## The cave is cut into tiles; each tile has 3 detail levels. For every tile we pick the
## coarsest level whose shape error would look smaller than about 1.5 pixels from where
## the camera is, load it on a worker thread (read from game/tiles.bin, inflate, decode the
## WebP textures, block-compress them for the GPU), and swap it in when ready. Tiles far
## away are dropped. A memory budget keeps the total in check: if the wanted set does not
## fit, the farthest tiles get coarser first. Only tiles near the camera are looked at
## (a coarse spatial grid finds them), so the length of the cave does not change memory
## use or frame rate.
##
## Meshes are handed to the renderer as raw bytes: positions are 16-bit numbers inside the
## tile's box, turned into floats by an Image conversion (fast, native code) and placed by
## the tile's transform (offset + scale). No per-vertex script loops.

signal base_ready      ## every tile that should show has something loaded
signal settled         ## nothing left to load for the current view

const TILE_SHADER := preload("res://shaders/cave_tile.gdshader")
const PIXEL_ERROR := 1.5         ## allowed shape error on screen, in pixels
const MAX_JOBS := 4              ## tiles loading at the same time
const APPLY_PER_FRAME := 3       ## finished tiles handed to the renderer per frame

var camera: Camera3D
var budget_bytes := 2500 * 1000 * 1000   ## GPU memory for tiles (textures + meshes)
var far_unload := 400.0          ## tiles further than this are dropped entirely
var base_radius := 40.0          ## "ready to fly" once every tile this close has something loaded
const CELL := 32.0               ## spatial grid for finding nearby tiles quickly
const UPDATE_EVERY := 4          ## frames between level updates (or sooner if the camera jumps)
const FREES_PER_FRAME := 24

var _dir: String
var _index: Dictionary
var _tiles: Array = []           ## per tile: Dictionary (see _make_tile)
var _file: FileAccess
var _mem := PackedByteArray()    ## tile data held in memory (password-protected caves)
var _file_lock := Mutex.new()
var _done_lock := Mutex.new()
var _done: Array = []
var _jobs := 0
var _task_ids: Array = []
var _format := 0
var _can_compress := true        ## exported games cannot block-compress at run time (editor-only encoder)
var _base_sent := false
var _settled_sent := false
var used_bytes := 0
var stats := {"loads": 0, "load_ms": 0.0, "hole_s": 0.0, "coarse_s": 0.0, "update_ms_max": 0.0}
var _grid := {}                  ## Vector3i cell -> Array of tile indices
var _active := {}                ## tile index -> true: tiles wanted, shown or loading
var _last_pos := Vector3(INF, INF, INF)
var _frame := 0
var _to_free: Array = []
var _vel := Vector3.ZERO          ## smoothed camera velocity, to load ahead of where you fly
var _prev_pos := Vector3(INF, INF, INF)
const LOOK_AHEAD := 1.5           ## seconds
const UPLOAD_MS := 3.0


func open(folder: String, index_file := "game/tiles.json") -> bool:
	var parsed = JSON.parse_string(FileAccess.get_file_as_string(folder.path_join(index_file)))
	_file = FileAccess.open(folder.path_join(index_file.get_basename() + ".bin"), FileAccess.READ)
	if _file == null:
		push_error("cannot open tile data next to " + index_file)
		return false
	_dir = folder
	return _setup(parsed)


## Password-protected caves: the tile data was decrypted into memory and never touches the disk.
func open_memory(index_text: String, data: PackedByteArray) -> bool:
	_mem = data
	return _setup(JSON.parse_string(index_text))


func _setup(parsed) -> bool:
	if not (parsed is Dictionary) or parsed.get("format", "") != "tiles-v1":
		push_error("not a tiles-v1 tile index")
		return false
	_index = parsed
	_format = _probe_format()
	# the block-texture encoder exists only in editor builds; exported games rely on packs
	# made with GPU-ready textures (tiles_to_gpu.gd), else keep textures uncompressed
	_can_compress = not OS.has_feature("template")
	if not _can_compress and not _index.get("textures", "").begins_with("bc"):
		print("tile streamer: this cave has WebP textures; kept uncompressed on the GPU")
	for t in _index["tiles"]:
		_tiles.append(_make_tile(t))
	# each tile goes into every grid cell its box touches
	for i in _tiles.size():
		var b: AABB = _tiles[i]["box"]
		var c0 := Vector3i((b.position / CELL).floor())
		var c1 := Vector3i((b.end / CELL).floor())
		for x in range(c0.x, c1.x + 1):
			for y in range(c0.y, c1.y + 1):
				for z in range(c0.z, c1.z + 1):
					var key := Vector3i(x, y, z)
					if not _grid.has(key):
						_grid[key] = []
					_grid[key].append(i)
	print("tile streamer: %d tiles, %d detail levels, %.0f MB of tile data" % [_tiles.size(), _index["levels"].size(), float(_index.get("bytes", 0)) / 1e6])
	return true


func _make_tile(t: Dictionary) -> Dictionary:
	var lo := Vector3(t["lo"][0], t["lo"][1], t["lo"][2])
	var hi := Vector3(t["hi"][0], t["hi"][1], t["hi"][2])
	return {"meta": t, "box": AABB(lo, hi - lo), "cur": -1, "loading": -1, "want": -1,
			"inst": RID(), "mesh": RID(), "mat": null, "bytes": 0}


## The renderer's surface "format" for a mesh with positions, texture coordinates and
## indices, taken from a tiny mesh built the normal way (so it always matches this Godot).
func _probe_format() -> int:
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = PackedVector3Array([Vector3.ZERO, Vector3.RIGHT, Vector3.UP])
	arr[Mesh.ARRAY_TEX_UV] = PackedVector2Array([Vector2.ZERO, Vector2.RIGHT, Vector2.DOWN])
	arr[Mesh.ARRAY_INDEX] = PackedInt32Array([0, 1, 2])
	var m := ArrayMesh.new()
	m.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
	return int(RenderingServer.mesh_get_surface(m.get_rid(), 0)["format"])


func _process(delta: float) -> void:
	if camera == null or _tiles.is_empty():
		return
	_frame += 1
	var pos := camera.global_position
	if _prev_pos.x != INF and delta > 0.0:
		var v := (pos - _prev_pos) / delta
		if v.length() < 200.0:        # ignore teleports
			_vel = _vel.lerp(v, clampf(delta * 4.0, 0.0, 1.0))
	_prev_pos = pos
	if _frame % UPDATE_EVERY == 0 or pos.distance_to(_last_pos) > 2.0:
		var t0 := Time.get_ticks_usec()
		_last_pos = pos
		_choose_levels()
		stats["update_ms_max"] = maxf(stats["update_ms_max"], (Time.get_ticks_usec() - t0) / 1000.0)
	var t1 := Time.get_ticks_usec()
	_apply_finished()
	var t2 := Time.get_ticks_usec()
	_start_jobs()
	var t3 := Time.get_ticks_usec()
	_free_some()
	var t4 := Time.get_ticks_usec()
	stats["apply_ms_max"] = maxf(stats.get("apply_ms_max", 0.0), (t2 - t1) / 1000.0)
	stats["start_ms_max"] = maxf(stats.get("start_ms_max", 0.0), (t3 - t2) / 1000.0)
	stats["free_ms_max"] = maxf(stats.get("free_ms_max", 0.0), (t4 - t3) / 1000.0)
	# pop-in bookkeeping: near tiles with nothing shown (a hole) or shown coarser than wanted
	for i in _active:
		var t: Dictionary = _tiles[i]
		if t["want"] >= 0 and t.get("dist", INF) < 30.0:
			if t["cur"] < 0:
				stats["hole_s"] += delta
			elif t["cur"] > t["want"]:
				stats["coarse_s"] += delta


## Tiles whose boxes are within the far distance, found through the grid.
func _nearby(p: Vector3, r: float) -> Dictionary:
	var found := {}
	var c0 := Vector3i(((p - Vector3.ONE * r) / CELL).floor())
	var c1 := Vector3i(((p + Vector3.ONE * r) / CELL).floor())
	for x in range(c0.x, c1.x + 1):
		for y in range(c0.y, c1.y + 1):
			for z in range(c0.z, c1.z + 1):
				var l = _grid.get(Vector3i(x, y, z))
				if l != null:
					for i in l:
						found[i] = true
	return found


## Pick the wanted level for every tile from its distance to the camera.
func _choose_levels() -> void:
	var cam_pos := camera.global_position
	var h := float(get_viewport().get_visible_rect().size.y)
	var proj := h / (2.0 * tan(deg_to_rad(camera.fov) / 2.0))
	var levels: Array = _index["levels"]
	var order := []
	var ahead := cam_pos + _vel * LOOK_AHEAD
	var near := _nearby(cam_pos, far_unload)
	for i in _active:
		if not near.has(i):
			_tiles[i]["want"] = -1
			_tiles[i]["dist"] = INF
	for i in near:
		_active[i] = true
	for i in near:
		var tile: Dictionary = _tiles[i]
		var box: AABB = tile["box"]
		var d := _distance_to_box(cam_pos, box)
		tile["dist"] = d
		# load for where the camera will be shortly, too
		d = minf(d, _distance_to_box(ahead, box))
		if d > far_unload:
			tile["want"] = -1
			continue
		# the coarsest level whose error stays under PIXEL_ERROR on screen; full detail if none does
		var want := 0
		for li in range(levels.size() - 1, -1, -1):
			var err := float(tile["meta"]["lods"][li]["error_mm"]) / 1000.0
			if err * proj / maxf(d, 0.05) <= PIXEL_ERROR:
				want = li
				break
		tile["want"] = want
		order.append(i)
	# memory budget: estimate the wanted set; if too big, make the farthest tiles coarser
	var total := 0
	for i in order:
		total += _estimate(_tiles[i], _tiles[i]["want"])
	if total > budget_bytes:
		order.sort_custom(func(a, b): return _tiles[a]["dist"] > _tiles[b]["dist"])
		for i in order:
			var tile: Dictionary = _tiles[i]
			while total > budget_bytes and tile["want"] < levels.size() - 1:
				total -= _estimate(tile, tile["want"]) - _estimate(tile, tile["want"] + 1)
				tile["want"] += 1
			if total <= budget_bytes:
				break


func _estimate(tile: Dictionary, li: int) -> int:
	if li < 0:
		return 0
	var l: Dictionary = tile["meta"]["lods"][li]
	var w := int(l["tex"])
	var hh := int(l.get("tex_h", w))
	# two textures (+1/3 for mipmaps): block-compressed half a byte per texel, else 3 bytes + mesh
	# (uncompressed: colour 3 bytes per texel, detail map at a quarter of the texels)
	var tex_bytes := w * hh * 3.0 * 1.25
	if l.has("gpu"):
		tex_bytes = w * hh * (1.0 if l["gpu"]["col"][2] == "bc7" else 0.5) * 2.0
	elif _can_compress:
		tex_bytes = w * hh * 0.5 * 2.0
	return int(tex_bytes * 1.34) + int(l["verts"]) * 20 + int(l["tris"]) * 6


func _distance_to_box(p: Vector3, b: AABB) -> float:
	var q := p.clamp(b.position, b.end)
	return p.distance_to(q)


func _start_jobs() -> void:
	if _jobs >= MAX_JOBS:
		return
	var cands := []
	var gone := []
	for i in _active:
		var t: Dictionary = _tiles[i]
		if t["loading"] >= 0:
			continue
		if t["want"] >= 0 and t["want"] != t["cur"]:
			# tiles with nothing shown first, then by distance
			cands.append([0 if t["cur"] < 0 else 1, t["dist"], i])
		elif t["want"] < 0:
			if t["cur"] >= 0:
				_to_free.append(i)
			gone.append(i)
	for i in gone:
		_active.erase(i)
	cands.sort()
	for c in cands:
		if _jobs >= MAX_JOBS:
			break
		var i: int = c[2]
		var t: Dictionary = _tiles[i]
		t["loading"] = t["want"]
		_jobs += 1
		# the job gets its own copy of the level's description: worker threads must not
		# read the shared tile dictionaries while the main thread updates them
		var meta: Dictionary = t["meta"]["lods"][t["want"]].duplicate(true)
		_task_ids.append(WorkerThreadPool.add_task(_load_job.bind(i, t["want"], meta), false, "tile"))
	if not _base_sent:
		var ready := true
		for i in _active:
			var t: Dictionary = _tiles[i]
			if t["want"] >= 0 and t["cur"] < 0 and t.get("dist", INF) < base_radius:
				ready = false
				break
		if ready and _frame > 1:
			_base_sent = true
			base_ready.emit()
	if cands.is_empty() and _jobs == 0:
		if not _settled_sent:
			_settled_sent = true
			settled.emit()
	elif not cands.is_empty():
		_settled_sent = false


## Worker thread: read, inflate and decode one tile level. No scene or renderer calls here.
func _load_job(ti: int, li: int, l: Dictionary) -> void:
	var t0 := Time.get_ticks_usec()
	var p: Dictionary = l["parts"]
	var raw: Dictionary = l["raw"]
	var bufs := {}
	_file_lock.lock()
	for k in ["pos", "uv", "idx", "col", "nrm"]:
		var off := int(p[k][0])
		if _file:
			_file.seek(off)
			bufs[k] = _file.get_buffer(int(p[k][1]))
		else:
			bufs[k] = _mem.slice(off, off + int(p[k][1]))
	_file_lock.unlock()
	var n := int(l["verts"])
	var pos: PackedByteArray = bufs["pos"].decompress(int(raw["pos"]), FileAccess.COMPRESSION_DEFLATE)
	var uv: PackedByteArray = bufs["uv"].decompress(int(raw["uv"]), FileAccess.COMPRESSION_DEFLATE)
	var idx: PackedByteArray = bufs["idx"].decompress(int(raw["idx"]), FileAccess.COMPRESSION_DEFLATE)
	var pimg := Image.create_from_data(n, 1, false, Image.FORMAT_RGB16, pos)
	pimg.convert(Image.FORMAT_RGBF)
	var uimg := Image.create_from_data(n, 1, false, Image.FORMAT_RG16, uv)
	uimg.convert(Image.FORMAT_RGF)
	var imgs := []
	var gpu: Dictionary = l.get("gpu", {})
	for k in ["col", "nrm"]:
		if gpu.has(k):
			# already block-compressed for the GPU (tiles_to_gpu.gd): unpack and use as is
			var g: Array = gpu[k]
			var data: PackedByteArray = bufs[k].decompress(int(g[3]), FileAccess.COMPRESSION_ZSTD)
			imgs.append(Image.create_from_data(int(g[0]), int(g[1]), true,
					Image.FORMAT_BPTC_RGBA if g[2] == "bc7" else Image.FORMAT_DXT1, data))
			continue
		var img := Image.new()
		img.load_webp_from_buffer(bufs[k])
		if img.get_format() != Image.FORMAT_RGB8:
			img.convert(Image.FORMAT_RGB8)
		if not _can_compress and k == "nrm":
			# uncompressed on the GPU: the detail map at half size keeps video memory near
			# the old models' (shape detail is mostly in the mesh up close anyway)
			img.resize(maxi(img.get_width() / 2, 1), maxi(img.get_height() / 2, 1), Image.INTERPOLATE_BILINEAR)
		img.generate_mipmaps()
		if _can_compress:
			img.compress(Image.COMPRESS_S3TC)
		imgs.append(img)
	var result := {"ti": ti, "li": li, "vdata": pimg.get_data(), "adata": uimg.get_data(), "idata": idx,
			"n": n, "icount": int(l["tris"]) * 3, "col": imgs[0], "nrm": imgs[1],
			"ms": (Time.get_ticks_usec() - t0) / 1000.0}
	_done_lock.lock()
	_done.append(result)
	_done_lock.unlock()


func _apply_finished() -> void:
	_done_lock.lock()
	# Upload in small steps, at most ~UPLOAD_MS of work per frame (always one step): a big
	# 4096 texture takes ~6 ms to hand to the GPU, so a level's colour map, detail map and
	# mesh go up in separate steps, and frames stay short while flying fast.
	var batch := []
	var t_start := Time.get_ticks_usec()
	var steps := 0
	while not _done.is_empty() and (steps == 0 or Time.get_ticks_usec() - t_start < UPLOAD_MS * 1000):
		var r: Dictionary = _done[0]
		var t0: Dictionary = _tiles[r["ti"]]
		if t0["want"] < 0:
			batch.append(_done.pop_front())     # no longer needed: drop without uploading
		elif not r.has("tex_col"):
			r["tex_col"] = ImageTexture.create_from_image(r["col"])
		elif not r.has("tex_nrm"):
			r["tex_nrm"] = ImageTexture.create_from_image(r["nrm"])
		else:
			batch.append(_done.pop_front())
		steps += 1
	_done_lock.unlock()
	if not batch.is_empty() and _task_ids.size() > 64:
		var still := []
		for id in _task_ids:
			if WorkerThreadPool.is_task_completed(id):
				WorkerThreadPool.wait_for_task_completion(id)
			else:
				still.append(id)
		_task_ids = still
	var scenario := get_world_3d().scenario
	for r in batch:
		_jobs -= 1
		var t: Dictionary = _tiles[r["ti"]]
		t["loading"] = -1
		if t["want"] < 0:
			continue           # no longer needed (flew away while it loaded)
		var l: Dictionary = t["meta"]["lods"][r["li"]]
		var mesh := RenderingServer.mesh_create()
		RenderingServer.mesh_add_surface(mesh, {
			"primitive": RenderingServer.PRIMITIVE_TRIANGLES,
			"format": _format,
			"vertex_data": r["vdata"],
			"attribute_data": r["adata"],
			"vertex_count": r["n"],
			"index_data": r["idata"],
			"index_count": r["icount"],
			"aabb": AABB(Vector3.ZERO, Vector3.ONE),
		})
		var mat := ShaderMaterial.new()
		mat.shader = TILE_SHADER
		mat.set_shader_parameter("albedo_tex", r["tex_col"])
		mat.set_shader_parameter("normal_tex", r["tex_nrm"])
		RenderingServer.mesh_surface_set_material(mesh, 0, mat.get_rid())
		var inst := RenderingServer.instance_create2(mesh, scenario)
		var lo := Vector3(l["lo"][0], l["lo"][1], l["lo"][2])
		var size := Vector3(l["size"][0], l["size"][1], l["size"][2])
		RenderingServer.instance_set_transform(inst, global_transform * Transform3D(Basis.from_scale(size), lo))
		_free_tile(t)
		t["inst"] = inst
		t["mesh"] = mesh
		t["mat"] = mat
		t["cur"] = r["li"]
		t["bytes"] = _estimate(t, r["li"])
		used_bytes += t["bytes"]
		stats["loads"] += 1
		stats["load_ms"] += r["ms"]


func _free_some() -> void:
	var n := 0
	while not _to_free.is_empty() and n < FREES_PER_FRAME:
		var i: int = _to_free.pop_back()
		var t: Dictionary = _tiles[i]
		if t["want"] < 0 and t["loading"] < 0:
			_free_tile(t)
		n += 1


func _free_tile(t: Dictionary) -> void:
	if t["inst"].is_valid():
		RenderingServer.free_rid(t["inst"])
	if t["mesh"].is_valid():
		RenderingServer.free_rid(t["mesh"])
	t["inst"] = RID()
	t["mesh"] = RID()
	t["mat"] = null
	used_bytes -= t["bytes"]
	t["bytes"] = 0
	t["cur"] = -1


func level_counts() -> Array:
	var c := [0, 0, 0, 0]
	for t in _tiles:
		c[t["cur"] + 1] += 1
	return c       # [none, L0, L1, L2]


func _exit_tree() -> void:
	# let running jobs finish before the data they write to goes away
	for id in _task_ids:
		WorkerThreadPool.wait_for_task_completion(id)
	_task_ids.clear()
	for t in _tiles:
		_free_tile(t)
