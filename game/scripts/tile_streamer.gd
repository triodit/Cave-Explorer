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
const TILE_FADE_SHADER := preload("res://shaders/cave_tile_fade.gdshader")
const PIXEL_ERROR := 1.5         ## allowed shape error on screen, in pixels
const MAX_LINES := 1440.0        ## detail is chosen for at most this picture height (keeps memory in check on 4K)
const MAX_JOBS := 10             ## tiles loading at the same time
const APPLY_PER_FRAME := 3       ## finished tiles handed to the renderer per frame

var camera: Camera3D
var budget_bytes := 2500 * 1000 * 1000   ## GPU memory for tiles (textures + meshes)
var far_unload := 400.0          ## tiles further than this are dropped entirely
var base_radius := 40.0          ## "ready to fly" once every tile this close has something loaded
const CELL := 32.0               ## spatial grid for finding nearby tiles quickly
const FREES_PER_FRAME := 24
var fade_time := 0.4             ## seconds to blend from one detail level to the next (0 = swap at once)
var _fades: Array = []           ## blends under way: {tile, in: new material, out: what it replaces, t}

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
const CHROMA_SAMPLES := 8
var chroma_samples := PackedFloat32Array()   ## how colourful the first tiles' colour maps are (0 = grey)
var stats := {"loads": 0, "load_ms": 0.0, "hole_s": 0.0, "coarse_s": 0.0, "update_ms_max": 0.0}
var last_steps := [0.0, 0.0, 0.0, 0.0]   ## ms this frame: choose levels, hand over tiles, start jobs, free (for --test-fly)
var _grid := {}                  ## Vector3i cell -> Array of tile indices
var _frame := 0
var _to_free: Array = []
# Choosing levels ("a plan") runs on a worker thread, so its cost never lands in a frame.
# The worker only reads the flat lists below (never changed after _setup) and its own
# copies of the camera position and tile states; the main thread takes over the result.
var _lo := PackedVector3Array()          ## per tile: box corners
var _hi := PackedVector3Array()
var _err := PackedFloat32Array()         ## per tile and level: shape error, metres
var _est := PackedInt32Array()           ## per tile and level: GPU memory, bytes
var _cur := PackedInt32Array()           ## per tile: level shown now (-1 none)
var _want := PackedInt32Array()          ## per tile: level wanted (-1 none)
var _levels := 0
var _plan_task := -1
var _plan := {}                          ## filled by the worker
var _plan_pos := Vector3(INF, INF, INF)  ## camera position the last plan was made for
var _plan_age := 0.0
var _plan_stale := true                  ## something finished loading since the last plan began
var _cands := PackedInt32Array()         ## tiles to load, most urgent first
var _cand_i := 0
var _near := PackedInt32Array()          ## wanted tiles close by (pop-in bookkeeping, "ready to fly")
var _near_d := PackedFloat32Array()
var _counts := [0, 0, 0]                 ## tiles shown per level
const PLAN_MOVE := 0.25          ## metres flown before a new plan is made
const PLAN_REST := 0.5           ## seconds between plans when nothing moves
const NEAR_EVERY := 48.0         ## tiles this close always get the detail they want
const COARSE_FROM := 0.75        ## share of the budget filled at full wanted detail, nearest first
const NEW_SHARE := 0.92          ## tiles not yet shown may only be loaded within this share of it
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
	_levels = _index["levels"].size()
	for t in _tiles:
		_lo.append(t["box"].position)
		_hi.append(t["box"].end)
		for li in _levels:
			_err.append(float(t["meta"]["lods"][li]["error_mm"]) / 1000.0)
			_est.append(_estimate(t, li))
	_cur.resize(_tiles.size())
	_cur.fill(-1)
	_want = _cur.duplicate()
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
	var choose_ms := 0.0
	var pos := camera.global_position
	if _prev_pos.x != INF and delta > 0.0:
		var v := (pos - _prev_pos) / delta
		if v.length() < 200.0:        # ignore teleports
			_vel = _vel.lerp(v, clampf(delta * 4.0, 0.0, 1.0))
	_prev_pos = pos
	_plan_age += delta
	var t0 := Time.get_ticks_usec()
	if _plan_task >= 0 and WorkerThreadPool.is_task_completed(_plan_task):
		WorkerThreadPool.wait_for_task_completion(_plan_task)
		_plan_task = -1
		_take_plan()
	if _plan_task < 0 and (_plan_stale or _plan_age > PLAN_REST or pos.distance_to(_plan_pos) > PLAN_MOVE):
		_begin_plan(pos)
	choose_ms = (Time.get_ticks_usec() - t0) / 1000.0
	stats["update_ms_max"] = maxf(stats["update_ms_max"], choose_ms)
	var t1 := Time.get_ticks_usec()
	_apply_finished()
	var t2 := Time.get_ticks_usec()
	_start_jobs()
	var t3 := Time.get_ticks_usec()
	_free_some()
	_step_fades(delta)
	var t4 := Time.get_ticks_usec()
	last_steps = [choose_ms, (t2 - t1) / 1000.0, (t3 - t2) / 1000.0, (t4 - t3) / 1000.0]
	stats["apply_ms_max"] = maxf(stats.get("apply_ms_max", 0.0), (t2 - t1) / 1000.0)
	stats["start_ms_max"] = maxf(stats.get("start_ms_max", 0.0), (t3 - t2) / 1000.0)
	stats["free_ms_max"] = maxf(stats.get("free_ms_max", 0.0), (t4 - t3) / 1000.0)
	# pop-in bookkeeping: near tiles with nothing shown (a hole) or shown coarser than wanted
	for k in _near.size():
		if _near_d[k] < 30.0:
			var i := _near[k]
			if _cur[i] < 0:
				stats["hole_s"] += delta
			elif _cur[i] > _want[i]:
				stats["coarse_s"] += delta


func _begin_plan(pos: Vector3) -> void:
	_plan_pos = pos
	_plan_age = 0.0
	_plan_stale = false
	# real pixels: the visible rect is in stretched UI units (always about 900 high)
	var h := minf(float(get_window().size.y), MAX_LINES)
	var proj := h / (2.0 * tan(deg_to_rad(camera.fov) / 2.0))
	_plan = {}
	_plan_task = WorkerThreadPool.add_task(_make_plan.bind(_plan, pos, pos + _vel * LOOK_AHEAD, proj,
			_cur.duplicate(), _want.duplicate(), budget_bytes, far_unload), true, "tile plan")


## Main thread: put a finished plan to use.
func _take_plan() -> void:
	var ch: PackedInt32Array = _plan["changed"]
	for k in range(0, ch.size(), 2):
		_want[ch[k]] = ch[k + 1]
		_tiles[ch[k]]["want"] = ch[k + 1]
	_cands = _plan["cands"]
	_cand_i = 0
	_near = _plan["near"]
	_near_d = _plan["near_d"]
	_to_free = _plan["free"]
	if not _base_sent:
		var ready := true
		for k in _near.size():
			if _near_d[k] < base_radius and _cur[_near[k]] < 0:
				ready = false
				break
		if ready:
			_base_sent = true
			base_ready.emit()
	if not _cands.is_empty():
		_settled_sent = false
	elif _jobs == 0 and not _plan_stale and not _settled_sent:
		_settled_sent = true
		settled.emit()


## Worker thread: pick the wanted level for every tile within reach, then fit the memory budget.
## cur and want are this job's own copies; everything else it reads never changes.
func _make_plan(out: Dictionary, cam_pos: Vector3, ahead: Vector3, proj: float,
		cur: PackedInt32Array, want: PackedInt32Array, budget: int, reach: float) -> void:
	var last := _levels - 1
	var seen := PackedByteArray()
	seen.resize(cur.size())
	var order := PackedVector2Array()        # (distance, tile) of the tiles wanted
	var next := PackedInt32Array()           # per tile: wanted level before the budget
	next.resize(cur.size())
	next.fill(-1)
	var c0 := Vector3i(((cam_pos - Vector3.ONE * reach) / CELL).floor())
	var c1 := Vector3i(((cam_pos + Vector3.ONE * reach) / CELL).floor())
	for x in range(c0.x, c1.x + 1):
		for y in range(c0.y, c1.y + 1):
			for z in range(c0.z, c1.z + 1):
				var cell = _grid.get(Vector3i(x, y, z))
				if cell == null:
					continue
				for i: int in cell:
					if seen[i]:
						continue
					seen[i] = 1
					var lo := _lo[i]
					var hi := _hi[i]
					var dist := cam_pos.distance_to(cam_pos.clamp(lo, hi))
					var d := minf(dist, ahead.distance_to(ahead.clamp(lo, hi)))
					if d > reach:
						continue
					# the coarsest level whose error stays under PIXEL_ERROR on screen;
					# full detail if none does
					var allowed := PIXEL_ERROR * maxf(d, 0.05) / proj
					var w := last
					while w > 0 and _err[i * _levels + w] > allowed:
						w -= 1
					next[i] = w
					order.append(Vector2(dist, i))
	# Memory budget, nearest tiles first. Tiles keep the detail they want while they fit in
	# COARSE_FROM of the budget; beyond that they get coarser one level at a time, and once even
	# the coarsest level does not fit they are dropped (far passages are behind rock anyway when
	# you are inside a cave). Tiles within NEAR_EVERY always get what they want.
	order.sort()
	var acc := 0
	var soft := int(budget * COARSE_FROM)
	var missing := PackedInt32Array()
	var upgrades := PackedInt32Array()
	var changed := PackedInt32Array()
	var near := PackedInt32Array()
	var near_d := PackedFloat32Array()
	for v in order:
		var i := int(v.y)
		var w := next[i]
		var c := cur[i]
		var e := _est[i * _levels + w]
		if v.x >= NEAR_EVERY:
			while acc + e > soft and w < last:
				w += 1
				e = _est[i * _levels + w]
			# hysteresis, so tiles at the edge of the budget do not load and drop on every pass:
			# near the soft limit a tile already shown keeps its level, and new tiles may only use
			# NEW_SHARE of the budget while shown ones may use all of it
			if c >= 0 and c > next[i] and acc + e > soft * 0.9:
				w = c
				e = _est[i * _levels + w]
			if acc + e > (budget if c >= 0 else int(budget * NEW_SHARE)):
				w = -1
				e = 0
		else:
			near.append(i)
			near_d.append(v.x)
		acc += e
		next[i] = w
		if w >= 0 and w != c:
			if c < 0:
				missing.append(i)      # nothing shown there yet: these go first
			else:
				upgrades.append(i)
	var free := []
	for i in cur.size():
		var w := next[i]
		if w != want[i]:
			changed.append(i)
			changed.append(w)
		if w < 0 and cur[i] >= 0:
			free.append(i)
	missing.append_array(upgrades)
	out["changed"] = changed
	out["cands"] = missing
	out["near"] = near
	out["near_d"] = near_d
	out["free"] = free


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


func _start_jobs() -> void:
	while _jobs < MAX_JOBS and _cand_i < _cands.size():
		var i := _cands[_cand_i]
		_cand_i += 1
		var t: Dictionary = _tiles[i]
		if t["loading"] >= 0 or t["want"] < 0 or t["want"] == t["cur"]:
			continue           # already under way or done since the plan was made
		t["loading"] = t["want"]
		_jobs += 1
		# the job gets its own copy of the level's description: worker threads must not
		# read the shared tile dictionaries while the main thread updates them
		var meta: Dictionary = t["meta"]["lods"][t["want"]].duplicate(true)
		_task_ids.append(WorkerThreadPool.add_task(_load_job.bind(i, t["want"], meta), false, "tile"))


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
	if chroma_samples.size() < CHROMA_SAMPLES:      # does this scan have colour? (rock_texture.gd)
		var c := RockTexture.chroma(imgs[0])
		_done_lock.lock()
		chroma_samples.append(c)
		_done_lock.unlock()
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
	if not batch.is_empty():
		_plan_stale = true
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
		var fade := fade_time > 0.0      # also while loading, so the blend shader is ready before you fly
		mat.shader = TILE_FADE_SHADER if fade else TILE_SHADER
		if fade:
			mat.set_shader_parameter("fade", 0.0001)
		mat.set_shader_parameter("albedo_tex", r["tex_col"])
		mat.set_shader_parameter("normal_tex", r["tex_nrm"])
		RenderingServer.mesh_surface_set_material(mesh, 0, mat.get_rid())
		var inst := RenderingServer.instance_create2(mesh, scenario)
		var lo := Vector3(l["lo"][0], l["lo"][1], l["lo"][2])
		var size := Vector3(l["size"][0], l["size"][1], l["size"][2])
		RenderingServer.instance_set_transform(inst, global_transform * Transform3D(Basis.from_scale(size), lo))
		_free_tile(r["ti"], fade)
		if fade:
			_fade_in(r["ti"], mat)
		t["inst"] = inst
		t["mesh"] = mesh
		t["mat"] = mat
		t["cur"] = r["li"]
		_cur[r["ti"]] = r["li"]
		_counts[r["li"]] += 1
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
			_free_tile(i, fade_time > 0.0)
			_plan_stale = true
		n += 1


## Take a tile's current level away: at once, or (blend) by fading it out.
func _free_tile(i: int, blend := false) -> void:
	_end_fades(i)
	var t: Dictionary = _tiles[i]
	if t["cur"] >= 0:
		_counts[t["cur"]] -= 1
	_cur[i] = -1
	if blend and t["inst"].is_valid():
		var m: ShaderMaterial = t["mat"]
		m.shader = TILE_FADE_SHADER
		m.set_shader_parameter("fade", -0.0001)
		_fades.append({"tile": i, "in": null, "out": m, "inst": t["inst"], "mesh": t["mesh"], "t": 0.0})
	else:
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


## The new level of a tile appears while the old one (if any) fades: each pixel shows one of
## the two, in a fine pattern that shifts from old to new, so there is never a gap.
func _fade_in(i: int, mat: ShaderMaterial) -> void:
	for f in _fades:
		if f["tile"] == i:
			f["in"] = mat
			return
	_fades.append({"tile": i, "in": mat, "out": null, "inst": RID(), "mesh": RID(), "t": 0.0})


func _step_fades(delta: float) -> void:
	var k := 0
	while k < _fades.size():
		var f: Dictionary = _fades[k]
		f["t"] += minf(delta, 0.05) / maxf(fade_time, 0.001)
		if f["t"] >= 1.0:
			_finish_fade(f)
			_fades[k] = _fades[-1]
			_fades.pop_back()
			continue
		if f["in"] != null:
			f["in"].set_shader_parameter("fade", f["t"])
		if f["out"] != null:
			f["out"].set_shader_parameter("fade", -f["t"])
		k += 1


func _finish_fade(f: Dictionary) -> void:
	if f["in"] != null:
		f["in"].shader = TILE_SHADER
	if f["inst"].is_valid():
		RenderingServer.free_rid(f["inst"])
	if f["mesh"].is_valid():
		RenderingServer.free_rid(f["mesh"])


func _end_fades(i: int) -> void:
	for k in range(_fades.size() - 1, -1, -1):
		if _fades[k]["tile"] == i:
			_finish_fade(_fades[k])
			_fades.remove_at(k)


func level_counts() -> Array:
	var shown: int = _counts[0] + _counts[1] + _counts[2]
	return [_tiles.size() - shown, _counts[0], _counts[1], _counts[2]]       # [none, L0, L1, L2]


func _exit_tree() -> void:
	# let running jobs finish before the data they write to goes away
	for id in _task_ids:
		WorkerThreadPool.wait_for_task_completion(id)
	_task_ids.clear()
	if _plan_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_plan_task)
		_plan_task = -1
	for i in _tiles.size():
		_free_tile(i)
