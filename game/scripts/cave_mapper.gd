class_name CaveMapper
extends RefCounted
## Makes true-scale map lines from a tiled cave inside the app.
##
## Reads the cave's tiles from disk in small batches, so a cave of any length fits in memory,
## and lets the graphics card do the geometry (compute shaders on a device of its own):
##   plan     the cave's outline seen from above, optionally only between two heights
##   side     the same seen from the side, for a strip of the cave along a line
##   section  the cave cut by a vertical plane, cleaned up to closed passage outlines
##   pick     the first rock hit by a ray (where a pin lands)
## Jobs run one after another on one background thread; the game keeps drawing meanwhile.
## Caves that are one whole model (.glb) work too: model_index() finds the triangles inside the file.
## Same conventions as pipeline/make_map.py: north = game -Z, metres, true scale.
##
## Map lines are closed outlines (first point = last point) in metres, y pointing down the page:
##   plan: (x, z) in game coordinates   side, section: (metres from the line's start, -height)

signal finished(tag: String, result: Dictionary)   ## on the main thread; result has "error" if it failed

const BATCH_TILES := 64
const BATCH_CHUNKS := 8           ## the same for whole models, whose chunks are much bigger
const READERS := 6
const MAX_SEGS := 4_000_000
const MAX_TRIS := 30_000_000     ## plan and side view use the finest detail level below this
const MIN_AREA := 0.1            ## m2; smaller specks and pinholes are scan noise, not passage
const CLOSE := [0.08, 0.2, 0.45, 0.9, 1.6, 2.5]   ## half the widest scan gap to bridge in a section, metres
const CLOSE_LAST := 1.0          ## more than this only where nothing closes without it

const GRID := """
layout(local_size_x = 8, local_size_y = 8) in;
layout(push_constant, std430) uniform P { int nx; int ny; int mode; float f; } p;
layout(set = 0, binding = 0, std430) buffer A { uint a[]; };
layout(set = 0, binding = 1, std430) buffer B { uint b[]; };
"""

## Reads triangle corners out of the packed tile data. TILE goes first in the push constants.
const TILE := "vec3 lo; uint first; vec3 size; uint tris; uint wide; uint idx0; uint floats; uint pad1;"
const MESH := """
layout(set = 0, binding = 0, std430) readonly buffer Pos { uint pos[]; };
layout(set = 0, binding = 1, std430) readonly buffer Idx { uint idx[]; };
uint u16(uint j) { return (pos[j >> 1] >> ((j & 1u) * 16u)) & 0xffffu; }
uint ix(uint j) { j += p.idx0; return p.wide != 0u ? idx[j] : (idx[j >> 1] >> ((j & 1u) * 16u)) & 0xffffu; }
vec3 vert(uint i) {
	uint j = p.first + i * 3u;
	if (p.floats != 0u) return p.lo + vec3(uintBitsToFloat(pos[j]), uintBitsToFloat(pos[j + 1u]), uintBitsToFloat(pos[j + 2u]));
	return p.lo + p.size * vec3(u16(j), u16(j + 1u), u16(j + 2u)) / 65535.0;
}
"""

var _thread: Thread
var _lock := Mutex.new()
var _wake := Semaphore.new()
var _jobs: Array = []            ## [tag, Callable]
var _running := ""
var _quit := false

var _levels: Array = []          ## per detail level: the tiles' entries from tiles.json
var _path := ""
var _mem := PackedByteArray()
var lo := Vector3.ZERO           ## the cave's bounds
var hi := Vector3.ZERO

# only touched by the worker thread
var _rd: RenderingDevice
var _pipes := {}
var _seg_buf: RID
var _temp: Array[RID] = []


## index: the parsed tiles.json. bin_path: tiles.bin, or "" when the data is held in memory.
func setup(index: Dictionary, bin_path: String, mem: PackedByteArray) -> void:
	_path = bin_path
	_mem = mem
	lo = Vector3(INF, INF, INF)
	hi = -lo
	for level in index["levels"].size():
		_levels.append([])
	for t in index["tiles"]:
		for level in _levels.size():
			_levels[level].append(t["lods"][level].duplicate(true))     # own copy: used on another thread
		lo = lo.min(_v3(t["lo"]))
		hi = hi.max(_v3(t["hi"]))


## The same kind of index as tiles.json for a whole model (.glb, made by process_cave.py), pointing at
## the triangles inside the file. The model comes from the file at path, or from mem when that is not
## empty. Empty if the file is laid out in a way we do not know.
static func model_index(path: String, mem: PackedByteArray) -> Dictionary:
	var head: PackedByteArray
	var json: PackedByteArray
	if mem.is_empty():
		var f := FileAccess.open(path, FileAccess.READ)
		if f == null:
			return {}
		head = f.get_buffer(20)
		if head.size() == 20:
			json = f.get_buffer(head.decode_u32(12))
	elif mem.size() > 20:
		head = mem.slice(0, 20)
		json = mem.slice(20, 20 + head.decode_u32(12))
	if json.is_empty() or head.decode_u32(0) != 0x46546C67:       # "glTF"
		return {}
	var g = JSON.parse_string(json.get_string_from_utf8())
	if typeof(g) != TYPE_DICTIONARY or not g.get("extensionsRequired", []).is_empty():
		return {}
	var data := 20 + json.size() + 8
	var chunks := {}               # chunk name -> {level: entry}
	var levels := 1
	for n in g.get("nodes", []):
		if not n.has("mesh"):
			continue
		if n.has("matrix") or n.has("rotation") or n.has("scale"):
			return {}
		var move := _v3(n.get("translation", [0, 0, 0]))
		var prims: Array = g["meshes"][int(n["mesh"])]["primitives"]
		if prims.size() != 1 or not prims[0].has("indices"):
			return {}
		var pos := _span(g, int(prims[0]["attributes"]["POSITION"]), data)
		var idx := _span(g, int(prims[0]["indices"]), data)
		if pos.is_empty() or idx.is_empty() or pos[2] != 5126 or not idx[2] in [5123, 5125]:
			return {}
		var a: Dictionary = g["accessors"][int(prims[0]["attributes"]["POSITION"])]
		var low := _v3(a["min"]) + move
		var size := _v3(a["max"]) - _v3(a["min"])
		var parts := str(n.get("name", "")).rsplit("_l", true, 1)
		var level := int(parts[1]) if parts.size() == 2 and parts[1].is_valid_int() else 0
		var chunk := parts[0] if parts.size() == 2 else str(n.get("name", chunks.size()))
		levels = maxi(levels, level + 1)
		if not chunks.has(chunk):
			chunks[chunk] = {}
		chunks[chunk][level] = {"lo": [low.x, low.y, low.z], "size": [size.x, size.y, size.z], "tris": int(idx[3]) / 3,
				"move": move, "parts": {"pos": pos, "idx": idx}}
	if chunks.is_empty():
		return {}
	var tiles := []
	for c in chunks.values():
		var lods := []
		for level in levels:       # a chunk without this level: its next finer one, else any
			var k := level
			while k > 0 and not c.has(k):
				k -= 1
			lods.append(c[k] if c.has(k) else c.values()[0])
		var l0: Dictionary = lods[0]
		tiles.append({"lo": l0["lo"], "hi": [l0["lo"][0] + l0["size"][0], l0["lo"][1] + l0["size"][1], l0["lo"][2] + l0["size"][2]], "lods": lods})
	return {"levels": range(levels), "tiles": tiles}


## Where an accessor's numbers are in the file: [offset, bytes, component type, count]. Empty if not tightly packed.
static func _span(g: Dictionary, i: int, data: int) -> Array:
	var a: Dictionary = g["accessors"][i]
	if a.has("sparse") or not a.has("bufferView"):
		return []
	var v: Dictionary = g["bufferViews"][int(a["bufferView"])]
	var type := int(a["componentType"])
	var each: int = (2 if type == 5123 else 4) * (3 if a["type"] == "VEC3" else 1)
	if int(v.get("byteStride", each)) != each or int(v.get("buffer", 0)) != 0:
		return []
	return [data + int(v.get("byteOffset", 0)) + int(a.get("byteOffset", 0)), int(a["count"]) * each, type, int(a["count"])]


## Outline from above, only of rock between the heights band.x and band.y (game y).
func plan(tag: String, band: Vector2) -> void:
	_add(tag, _project.bind(Vector3.ZERO, Vector3.RIGHT, Vector3.BACK, band, INF, Vector2(lo.x, hi.x)))


## Outline from the side: a strip of the cave along the line a-b, half_width metres to each side.
func side(tag: String, a: Vector3, b: Vector3, half_width: float, band: Vector2) -> void:
	var u := _flat(b - a)
	_add(tag, _project.bind(a, u, Vector3.DOWN, band, half_width, Vector2(0, _flat_len(b - a))))


## Vertical cut along the line a-b. The result's a and b are moved out (or in) to the passage walls.
## inside: a point in the passage to draw, or null for every passage the line crosses within band.
func section(tag: String, a: Vector3, b: Vector3, inside: Variant, band: Vector2) -> void:
	_add(tag, _section.bind(a, b, inside, band))


## Where does a look from p along dir hit rock? The result has "point", or "error".
func pick(tag: String, p: Vector3, dir: Vector3) -> void:
	_add(tag, _pick.bind(p, dir.normalized()))


func busy() -> bool:
	_lock.lock()
	var b := _running != "" or not _jobs.is_empty()
	_lock.unlock()
	return b


## Drop a job that has not started yet.
func forget(tag: String) -> void:
	_lock.lock()
	_jobs = _jobs.filter(func(j): return j[0] != tag)
	_lock.unlock()


func close() -> void:
	if _thread:
		_quit = true
		_wake.post()
		_thread.wait_to_finish()
		_thread = null


## A newer job with the same tag replaces one still waiting.
func _add(tag: String, job: Callable) -> void:
	_lock.lock()
	_jobs = _jobs.filter(func(j): return j[0] != tag)
	_jobs.append([tag, job])
	_lock.unlock()
	if _thread == null:
		_thread = Thread.new()
		_thread.start(_work)
	_wake.post()


func _work() -> void:
	while true:
		_wake.wait()
		if _quit:
			break
		_lock.lock()
		var job: Array = [] if _jobs.is_empty() else _jobs.pop_front()
		_running = "" if job.is_empty() else job[0]
		_lock.unlock()
		if job.is_empty():
			continue
		var t0 := Time.get_ticks_msec()
		var r: Dictionary
		if _rd == null:
			_rd = RenderingServer.create_local_rendering_device()
		if _rd == null:
			r = {"error": "map making needs a Vulkan graphics card"}
		else:
			r = job[1].call()
			for b in _temp:
				_rd.free_rid(b)
			_temp.clear()
		r["seconds"] = (Time.get_ticks_msec() - t0) / 1000.0
		_lock.lock()
		_running = ""
		_lock.unlock()
		if not _quit:
			_tell.call_deferred(job[0], r)
	if _rd:
		for k in _pipes:
			_rd.free_rid(_pipes[k][0])
		if _seg_buf.is_valid():
			_rd.free_rid(_seg_buf)
		_rd.free()
		_rd = null


func _tell(tag: String, r: Dictionary) -> void:
	finished.emit(tag, r)


static func _v3(a: Array) -> Vector3:
	return Vector3(a[0], a[1], a[2])


static func _flat(v: Vector3) -> Vector3:
	var f := Vector3(v.x, 0, v.z)
	return f.normalized() if f.length() > 1e-6 else Vector3.RIGHT


static func _flat_len(v: Vector3) -> float:
	return Vector2(v.x, v.z).length()


# ---------------------------------------------------------------- reading tiles

## Reader thread: unpack every READERS-th tile of the batch.
func _read(lods: Array, first: int, count: int, k: int, out: Array) -> void:
	var f: FileAccess = FileAccess.open(_path, FileAccess.READ) if _path != "" else null
	for j in range(k, count, READERS):
		var l: Dictionary = lods[first + j]
		var got := []
		for part in ["pos", "idx"]:
			var off := int(l["parts"][part][0])
			var n := int(l["parts"][part][1])
			var buf: PackedByteArray
			if f:
				f.seek(off)
				buf = f.get_buffer(n)
			else:
				buf = _mem.slice(off, off + n)
			got.append(buf if l.has("move") else buf.decompress(int(l["raw"][part]), FileAccess.COMPRESSION_DEFLATE))
		out[j] = got


## Runs a shader over every triangle of the given tiles. The shader's push constants start with
## TILE; rest (a multiple of 16 bytes) follows. bufs are bound after the tile data.
func _each_tile(lods: Array, pipe: Array, bufs: Array, rest: PackedByteArray) -> void:
	var batch := BATCH_CHUNKS if not lods.is_empty() and lods[0].has("move") else BATCH_TILES
	for first in range(0, lods.size(), batch):
		if _quit:
			return
		var count := mini(batch, lods.size() - first)
		var out := []
		out.resize(count)
		var ths := []
		for k in mini(READERS, count):
			var th := Thread.new()
			th.start(_read.bind(lods, first, count, k, out))
			ths.append(th)
		for th in ths:
			th.wait_to_finish()
		var pos := PackedByteArray()
		var idx := PackedByteArray()
		var tiles := []
		for j in count:
			var l: Dictionary = lods[first + j]
			var wide: bool = out[j][1].size() > int(l["tris"]) * 6
			while wide and idx.size() % 4 != 0:
				idx.append(0)
			tiles.append([l, pos.size() / (4 if l.has("move") else 2), wide, idx.size() / (4 if wide else 2)])
			pos.append_array(out[j][0])
			idx.append_array(out[j][1])
		while pos.size() % 4 != 0:
			pos.append(0)
		idx.append(0)
		while idx.size() % 4 != 0:
			idx.append(0)
		var pb := _rd.storage_buffer_create(pos.size(), pos)
		var ib := _rd.storage_buffer_create(idx.size(), idx)
		var us := _bind(pipe, [pb, ib] + bufs)
		for t in tiles:
			var l: Dictionary = t[0]
			var push := PackedFloat32Array([l["lo"][0], l["lo"][1], l["lo"][2], 0,
					l["size"][0], l["size"][1], l["size"][2], 0, 0, 0, 0, 0]).to_byte_array()
			push.encode_u32(12, t[1])
			push.encode_u32(28, int(l["tris"]))
			push.encode_u32(32, 1 if t[2] else 0)
			push.encode_u32(36, t[3])
			if l.has("move"):         # corners as plain metres from here, not as shares of the box
				var m: Vector3 = l["move"]
				push.encode_float(0, m.x)
				push.encode_float(4, m.y)
				push.encode_float(8, m.z)
				push.encode_u32(40, 1)
			push.append_array(rest)
			_run(pipe, us, push, (int(l["tris"]) + 63) / 64, 1)
		_rd.submit()
		_rd.sync()
		_rd.free_rid(pb)
		_rd.free_rid(ib)


# ---------------------------------------------------------------- GPU helpers

func _pipe(name: String, code: String) -> Array:
	if not _pipes.has(name):
		var src := RDShaderSource.new()
		src.language = RenderingDevice.SHADER_LANGUAGE_GLSL
		src.source_compute = "#version 450\n" + code
		var spv := _rd.shader_compile_spirv_from_source(src)
		if spv.compile_error_compute != "":
			push_error(name + ": " + spv.compile_error_compute)
		var sh := _rd.shader_create_from_spirv(spv)
		_pipes[name] = [sh, _rd.compute_pipeline_create(sh)]   # freeing the shader frees both
	return _pipes[name]


func _bind(pipe: Array, bufs: Array) -> RID:
	var us: Array[RDUniform] = []
	for i in bufs.size():
		var u := RDUniform.new()
		u.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		u.binding = i
		u.add_id(bufs[i])
		us.append(u)
	return _rd.uniform_set_create(us, pipe[0], 0)


## A buffer for this job only; freed when the job ends.
func _buffer(bytes: int, data := PackedByteArray()) -> RID:
	var b := _rd.storage_buffer_create(bytes, data)
	if data.is_empty():
		_rd.buffer_clear(b, 0, bytes)
	_temp.append(b)
	return b


func _run(pipe: Array, set_rid: RID, push: PackedByteArray, gx: int, gy: int) -> void:
	var cl := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(cl, pipe[1])
	_rd.compute_list_bind_uniform_set(cl, set_rid, 0)
	_rd.compute_list_set_push_constant(cl, push, push.size())
	_rd.compute_list_dispatch(cl, gx, gy, 1)
	_rd.compute_list_end()


func _segments(count_buf: RID) -> PackedFloat32Array:
	var n := mini(_rd.buffer_get_data(count_buf, 0, 4).decode_u32(0), MAX_SEGS)
	if n == 0:
		return PackedFloat32Array()
	return _rd.buffer_get_data(_seg_buf, 0, n * 16).to_float32_array()


func _seg_buffer() -> RID:
	if not _seg_buf.is_valid():
		_seg_buf = _rd.storage_buffer_create(MAX_SEGS * 16)
	return _seg_buf


## One step over a grid, a -> b. Modes: 0 grow, 1 shrink, 2 a OR b -> b, 3 to float,
## 4 blur along x, 5 blur along y, 6 grow with corners, 7 to black or white pixels.
func _morph(a: RID, b: RID, nx: int, ny: int, mode: int, f := 0.0) -> void:
	var pipe := _pipe("morph", GRID + """
uint at(ivec2 c) { return (c.x < 0 || c.y < 0 || c.x >= p.nx || c.y >= p.ny) ? 0u : a[c.y * p.nx + c.x]; }
void main() {
	ivec2 c = ivec2(gl_GlobalInvocationID.xy);
	if (c.x >= p.nx || c.y >= p.ny) return;
	int o = c.y * p.nx + c.x;
	ivec2 X = ivec2(1, 0), Y = ivec2(0, 1);
	if (p.mode == 0) b[o] = at(c) | at(c + X) | at(c - X) | at(c + Y) | at(c - Y);
	else if (p.mode == 1) b[o] = at(c) & at(c + X) & at(c - X) & at(c + Y) & at(c - Y);
	else if (p.mode == 2) b[o] = a[o] | b[o];
	else if (p.mode == 3) b[o] = floatBitsToUint(float(a[o]));
	else if (p.mode == 6) b[o] = at(c) | at(c + X) | at(c - X) | at(c + Y) | at(c - Y) | at(c + X + Y) | at(c + X - Y) | at(c - X + Y) | at(c - X - Y);
	else if (p.mode == 7) b[o] = a[o] != 0u ? 0xffffffffu : 0u;
	else {
		ivec2 D = p.mode == 4 ? X : Y; float s = 0.0, w = 0.0;
		for (int k = -4; k <= 4; k++) { float g = exp(-float(k * k) / (2.0 * p.f * p.f)); w += g; s += g * uintBitsToFloat(at(c + k * D)); }
		b[o] = floatBitsToUint(s / w);
	}
}
""")
	var push := PackedInt32Array([nx, ny, mode, 0]).to_byte_array()
	push.encode_float(12, f)
	_run(pipe, _bind(pipe, [a, b]), push, (nx + 7) / 8, (ny + 7) / 8)


# ---------------------------------------------------------------- plan and side view

## Lay every triangle on a grid spanned by u (right) and v (down), close small gaps, trace the edge.
func _project(origin: Vector3, u: Vector3, v: Vector3, band: Vector2, half: float, range_u: Vector2) -> Dictionary:
	var w := u.cross(v)
	var corners := []
	for i in 8:
		corners.append(AABB(lo, hi - lo).get_endpoint(i) - origin)
	var v_lo := INF
	var v_hi := -INF
	for c in corners:
		v_lo = minf(v_lo, c.dot(v) if v.y == 0.0 else (c + origin).dot(v))
		v_hi = maxf(v_hi, c.dot(v) if v.y == 0.0 else (c + origin).dot(v))
	var cell := clampf(maxf(range_u.y - range_u.x, v_hi - v_lo) / 1600.0, 0.03, 0.25)
	var pad := 8 * cell
	var org := Vector2(range_u.x - pad, v_lo - pad)
	var nx := int(ceil((range_u.y - range_u.x + 2 * pad) / cell))
	var ny := int(ceil((v_hi - v_lo + 2 * pad) / cell))
	var bytes := nx * ny * 4
	# the finest detail level that is still quick
	var level := 0
	while level < _levels.size() - 1 and _levels[level].reduce(func(s, l): return s + int(l["tris"]), 0) > MAX_TRIS:
		level += 1
	var lods: Array = _levels[level].filter(func(l):
		var a := _v3(l["lo"])
		var s := _v3(l["size"])
		if a.y > band.y or a.y + s.y < band.x:
			return false
		var m := a + s / 2 - origin
		return absf(m.dot(w)) <= half + w.abs().dot(s) / 2 \
				and m.dot(u) + u.abs().dot(s) / 2 >= range_u.x and m.dot(u) - u.abs().dot(s) / 2 <= range_u.y)
	var pipe := _pipe("project", """
layout(local_size_x = 64) in;
layout(push_constant, std430) uniform P { """ + TILE + """ vec3 u; float u0; vec3 v; float half_w; vec3 w; float w0; vec2 org; vec2 band; float cell; int nx; int ny; int umax; } p;
""" + MESH + """
layout(set = 0, binding = 2, std430) buffer G { uint g[]; };
void main() {
	uint t = gl_GlobalInvocationID.x;
	if (t >= p.tris) return;
	vec3 a = vert(ix(t * 3u)), b = vert(ix(t * 3u + 1u)) - a, c = vert(ix(t * 3u + 2u)) - a;
	float e = max(max(length(b), length(c)), length(b - c));
	int n = clamp(int(ceil(e / (p.cell * 0.7))), 1, 64);
	for (int i = 0; i <= n; i++) for (int j = 0; i + j <= n; j++) {
		vec3 q = a + b * (float(i) / float(n)) + c * (float(j) / float(n));
		if (q.y < p.band.x || q.y > p.band.y || abs(dot(q, p.w) - p.w0) > p.half_w) continue;
		ivec2 k = ivec2(floor((vec2(dot(q, p.u) - p.u0, dot(q, p.v)) - p.org) / p.cell));
		if (k.x >= 0 && k.y >= 0 && k.x < p.nx && k.y < p.ny && k.x <= p.umax) g[k.y * p.nx + k.x] = 1u;
	}
}
""")
	var g0 := _buffer(bytes)
	var rest := PackedFloat32Array([u.x, u.y, u.z, origin.dot(u), v.x, v.y, v.z, minf(half, 1e9),
			w.x, w.y, w.z, origin.dot(w), org.x, org.y, maxf(band.x, -1e9), minf(band.y, 1e9), cell, 0, 0, 0]).to_byte_array()
	rest.encode_s32(68, nx)
	rest.encode_s32(72, ny)
	rest.encode_s32(76, int((range_u.y - org.x) / cell))
	_each_tile(lods, pipe, [g0], rest)
	if _quit:
		return {"error": "cancelled"}
	# close small gaps, then smooth the cell edges away and trace
	var x := _buffer(bytes)
	var y := _buffer(bytes)
	var r := maxi(1, roundi(0.12 / cell))
	_morph(g0, x, nx, ny, 0)
	for i in r * 2 - 1:
		_morph(x, y, nx, ny, 0 if i < r - 1 else 1)
		var s := x; x = y; y = s
	_morph(g0, x, nx, ny, 2)
	_morph(x, g0, nx, ny, 3)
	_morph(g0, y, nx, ny, 4, 1.2)
	_morph(y, g0, nx, ny, 5, 1.2)
	var trace := _pipe("trace", GRID.replace("float f;", "float f; vec2 org; vec2 pad;") + """
layout(set = 0, binding = 2, std430) writeonly buffer Seg { vec4 seg[]; };
float v(ivec2 c) { return uintBitsToFloat(a[c.y * p.nx + c.x]); }
void main() {
	ivec2 c = ivec2(gl_GlobalInvocationID.xy);
	if (c.x >= p.nx - 1 || c.y >= p.ny - 1) return;
	float s[4]; ivec2 k[4] = ivec2[4](ivec2(0, 0), ivec2(1, 0), ivec2(1, 1), ivec2(0, 1));
	bool in_[4]; int n = 0;
	for (int i = 0; i < 4; i++) { s[i] = v(c + k[i]) - 0.5; in_[i] = s[i] > 0.0; }
	vec2 e[4];
	for (int i = 0; i < 4; i++) { int j = (i + 1) % 4; if (in_[i] != in_[j])
		e[n++] = p.org + p.f * (vec2(c) + 0.5 + mix(vec2(k[i]), vec2(k[j]), s[i] / (s[i] - s[j]))); }
	for (int i = 0; i + 1 < n; i += 2) { uint w = atomicAdd(b[0], 1u); if (w < %du) seg[w] = vec4(e[i], e[i + 1]); }
}
""".replace("%d", str(MAX_SEGS)))
	var cnt := _buffer(4)
	var tp := PackedFloat32Array([0, 0, 0, cell, org.x, org.y, 0, 0]).to_byte_array()
	tp.encode_s32(0, nx)
	tp.encode_s32(4, ny)
	_run(trace, _bind(trace, [g0, cnt, _seg_buffer()]), tp, (nx + 7) / 8, (ny + 7) / 8)
	_rd.submit()
	_rd.sync()
	var lines: Array[PackedVector2Array] = []
	for l in chain(_segments(cnt)):
		if area(l) >= MIN_AREA:
			lines.append(simplify(l, cell * 0.35))
	return _done(lines)


# ---------------------------------------------------------------- vertical section

func _section(a: Vector3, b: Vector3, inside: Variant, band: Vector2) -> Dictionary:
	var u := _flat(b - a)
	var n := u.cross(Vector3.UP)
	var length := _flat_len(b - a)
	var d := n.dot(a)
	var ext := maxf(1.5, length * 0.25)       # look this far past the ends for the walls
	var u0 := a.dot(u)
	var pipe := _pipe("slice", """
layout(local_size_x = 64) in;
layout(push_constant, std430) uniform P { """ + TILE + """ vec4 plane; vec3 u; float u0; vec2 range; vec2 pad2; } p;
""" + MESH + """
layout(set = 0, binding = 2, std430) buffer Cnt { uint cnt; };
layout(set = 0, binding = 3, std430) writeonly buffer Seg { vec4 seg[]; };
void main() {
	uint t = gl_GlobalInvocationID.x;
	if (t >= p.tris) return;
	vec3 q[3]; float s[3];
	for (uint k = 0u; k < 3u; k++) { q[k] = vert(ix(t * 3u + k)); s[k] = dot(q[k], p.plane.xyz) - p.plane.w; }
	vec2 o[2]; int m = 0;
	for (int k = 0; k < 3 && m < 2; k++) {
		int l = (k + 1) % 3;
		if ((s[k] < 0.0) != (s[l] < 0.0)) {
			vec3 c = mix(q[k], q[l], s[k] / (s[k] - s[l]));
			o[m++] = vec2(dot(c, p.u) - p.u0, -c.y);
		}
	}
	if (m < 2 || max(o[0].x, o[1].x) < p.range.x || min(o[0].x, o[1].x) > p.range.y) return;
	uint w = atomicAdd(cnt, 1u);
	if (w < %du) seg[w] = vec4(o[0], o[1]);
}
""".replace("%d", str(MAX_SEGS)))
	var lods: Array = _levels[0].filter(func(l):      # only tiles the cut passes through
		var s := _v3(l["size"])
		var m := _v3(l["lo"]) + s / 2
		return absf(n.dot(m) - d) <= n.abs().dot(s) / 2 \
				and absf(m.dot(u) - u0 - length / 2) <= length / 2 + ext + u.abs().dot(s) / 2)
	var cnt := _buffer(4)
	_each_tile(lods, pipe, [cnt, _seg_buffer()],
			PackedFloat32Array([n.x, n.y, n.z, d, u.x, u.y, u.z, u0, -ext, length + ext, 0, 0]).to_byte_array())
	if _quit:
		return {"error": "cancelled"}
	var segs := _segments(cnt)
	if segs.is_empty():
		return {"error": "no cave walls here"}
	var want = null
	if inside is Vector3:
		want = Vector2((inside as Vector3).dot(u) - u0, -(inside as Vector3).y)
	var lines := _clean(segs, Vector2(-ext, length + ext), Vector2(0, length), want, band)
	if lines.is_empty():
		return {"error": "no closed passage here: the scan has gaps, or it is outside the levels shown"}
	var r := _done(lines)
	var left: float = r["box"].position.x
	for i in lines.size():
		lines[i] = Transform2D(0, Vector2(-left, 0)) * lines[i]
	r["box"].position.x = 0.0
	r["a"] = a + u * left
	r["b"] = r["a"] + u * r["box"].size.x
	return r


## Cut lines of a scan have small breaks and stray bits. Thicken them until the passage closes,
## take the outer edge of what is enclosed, and shrink that back by the same amount.
func _clean(segs: PackedFloat32Array, window: Vector2, want_x: Vector2, want, band: Vector2) -> Array[PackedVector2Array]:
	# where a passage runs on past the window, close it with a straight edge from floor to ceiling
	var ends := [PackedFloat32Array(), PackedFloat32Array()]
	var y_lo := INF
	var y_hi := -INF
	for i in range(0, segs.size(), 4):
		for e in 2:
			var ex: float = window[e]
			if (segs[i] < ex) != (segs[i + 2] < ex):
				ends[e].append(lerpf(segs[i + 1], segs[i + 3], (ex - segs[i]) / (segs[i + 2] - segs[i])))
		y_lo = minf(y_lo, minf(segs[i + 1], segs[i + 3]))
		y_hi = maxf(y_hi, maxf(segs[i + 1], segs[i + 3]))
	for e in 2:
		ends[e].sort()
		for i in range(0, ends[e].size() - 1, 2):
			segs.append_array([window[e], ends[e][i], window[e], ends[e][i + 1]])
	var cell := clampf(maxf(window.y - window.x, y_hi - y_lo) / 1500.0, 0.015, 0.1)
	var pad: float = CLOSE[-1] + 4 * cell
	var org := Vector2(window.x - pad, y_lo - pad)
	var nx := int(ceil((window.y - window.x + 2 * pad) / cell))
	var ny := int(ceil((y_hi - y_lo + 2 * pad) / cell))
	var grid := PackedInt32Array()
	grid.resize(nx * ny)
	for i in range(0, segs.size(), 4):
		var p := Vector2(segs[i], segs[i + 1])
		var q := Vector2(segs[i + 2], segs[i + 3])
		var steps := int(ceil(p.distance_to(q) / (cell * 0.5))) + 1
		for k in steps + 1:
			var c := (p.lerp(q, float(k) / steps) - org) / cell
			if c.x >= 0 and c.y >= 0 and c.x < nx and c.y < ny:
				grid[int(c.y) * nx + int(c.x)] = 1
	var x := _buffer(nx * ny * 4, grid.to_byte_array())
	var y := _buffer(nx * ny * 4)
	var grown := 0
	var found := []                  # [area, lines] per amount of thickening
	for close_m in CLOSE:
		if close_m > CLOSE_LAST and found.any(func(f): return f[0] > 0.0):
			break
		var steps := maxi(1, roundi(close_m / cell))
		while grown < steps:         # alternating steps grow nearly round
			_morph(x, y, nx, ny, 0 if grown % 2 == 0 else 6)
			var s := x; x = y; y = s
			grown += 1
		_morph(x, y, nx, ny, 7)
		_rd.submit()
		_rd.sync()
		var bits := BitMap.new()
		bits.create_from_image_alpha(Image.create_from_data(nx, ny, false, Image.FORMAT_RGBA8, _rd.buffer_get_data(y)), 0.5)
		var shapes: Array = []
		for poly in bits.opaque_to_polygons(Rect2i(0, 0, nx, ny), 0.7):
			if Geometry2D.is_polygon_clockwise(poly):
				poly.reverse()
			for part in Geometry2D.offset_polygon(poly, -(grown + 0.5), Geometry2D.JOIN_ROUND):
				if not Geometry2D.is_polygon_clockwise(part):
					part.append(part[0])
					shapes.append(Transform2D(0, Vector2(cell, cell), 0, org) * part)
		found.append(_choose(shapes, want_x, want, band))
	var most: float = found.map(func(f): return f[0]).max()
	for f in found:
		if f[0] > 0.0 and f[0] >= most * 0.85:
			var out: Array[PackedVector2Array] = []
			for l in f[1]:
				out.append(simplify(l, 0.01))
			return out
	return []


## Of all closed shapes: the passages asked for, with the rock pillars inside them.
func _choose(shapes: Array, want_x: Vector2, want, band: Vector2) -> Array:
	var all := shapes.map(func(s): return [area(s), s, bounds([s])])
	all.sort_custom(func(a, b): return a[0] > b[0])
	var outer := []
	var inner := []
	for s in all:
		if s[0] < 0.04:
			break
		var parent := -1
		for k in outer.size():
			if outer[k][2].encloses(s[2]) and is_inside(s[1], outer[k][1]):
				parent = k
				break
		if parent < 0:
			outer.append(s)
		else:
			inner.append([parent, s[1]])
	var total := 0.0
	var lines := []
	var keep := {}
	for k in outer.size():
		var box: Rect2 = outer[k][2]
		var ok: bool
		if want != null:
			ok = box.has_point(want) and Geometry2D.is_point_in_polygon(want, outer[k][1])
		else:
			ok = box.end.x > want_x.x and box.position.x < want_x.y and outer[k][0] >= MIN_AREA \
					and outer[k][0] >= outer[0][0] * 0.02 and -box.position.y > band.x and -box.end.y < band.y
		if ok:
			keep[k] = true
			total += outer[k][0]
			lines.append(outer[k][1])
	for i in inner:
		if keep.has(i[0]):
			lines.append(i[1])
	return [total, lines]


# ---------------------------------------------------------------- pick

func _pick(p: Vector3, dir: Vector3) -> Dictionary:
	var pipe := _pipe("pick", """
layout(local_size_x = 64) in;
layout(push_constant, std430) uniform P { """ + TILE + """ vec4 o; vec4 d; } p;
""" + MESH + """
layout(set = 0, binding = 2, std430) buffer Hit { uint hit; };
void main() {
	uint t = gl_GlobalInvocationID.x;
	if (t >= p.tris) return;
	vec3 a = vert(ix(t * 3u)), e1 = vert(ix(t * 3u + 1u)) - a, e2 = vert(ix(t * 3u + 2u)) - a;
	vec3 h = cross(p.d.xyz, e2); float det = dot(e1, h);
	if (abs(det) < 1e-12) return;
	vec3 s = p.o.xyz - a; float u = dot(s, h) / det;
	vec3 q = cross(s, e1); float v = dot(p.d.xyz, q) / det, k = dot(e2, q) / det;
	if (u >= 0.0 && v >= 0.0 && u + v <= 1.0 && k > 0.0 && k < 4000.0) atomicMin(hit, uint(k * 1000.0));
}
""")
	var lods: Array = _levels[mini(1, _levels.size() - 1)].filter(func(l):
		var box := AABB(_v3(l["lo"]), _v3(l["size"])).grow(0.01)
		return box.has_point(p) or box.intersects_ray(p, dir) != null)
	var hit := _buffer(4, PackedByteArray([255, 255, 255, 255]))
	_each_tile(lods, pipe, [hit], PackedFloat32Array([p.x, p.y, p.z, 0, dir.x, dir.y, dir.z, 0]).to_byte_array())
	var mm := _rd.buffer_get_data(hit).decode_u32(0)
	return {"error": "no rock there"} if mm == 0xffffffff else {"point": p + dir * (mm / 1000.0)}


# ---------------------------------------------------------------- lines

func _done(lines: Array[PackedVector2Array]) -> Dictionary:
	return {"lines": lines, "box": bounds(lines), "fill": fill_order(lines)}


static func bounds(lines: Array) -> Rect2:
	var a := Vector2(INF, INF)
	var b := -a
	for l in lines:
		for p in l:
			a = a.min(p)
			b = b.max(p)
	return Rect2(a, b - a) if a.x < INF else Rect2()


static func area(l: PackedVector2Array) -> float:
	var s := 0.0
	for i in l.size() - 1:
		s += (l[i].x - l[0].x) * (l[i + 1].y - l[0].y) - (l[i + 1].x - l[0].x) * (l[i].y - l[0].y)
	return absf(s) / 2.0


## Is closed line l inside closed line around? They do not cross, but may touch, so ask several points.
static func is_inside(l: PackedVector2Array, around: PackedVector2Array) -> bool:
	var votes := 0
	for k in 7:
		var i := k * (l.size() - 1) / 7
		votes += 1 if Geometry2D.is_point_in_polygon(l[i].lerp(l[i + 1], 0.37), around) else -1
	return votes > 0


## For drawing filled shapes on screen: [line index, is rock] from the biggest shape to the smallest.
## Empty if the map is too big to fill quickly.
static func fill_order(lines: Array[PackedVector2Array]) -> Array:
	if lines.size() > 1500:
		return []
	var info := []
	for i in lines.size():
		if lines[i].size() > 12000:
			return []
		info.append([area(lines[i]), i, bounds([lines[i]]), false])
	info.sort_custom(func(a, b): return a[0] > b[0])
	for i in info.size():
		for j in range(i - 1, -1, -1):      # the smallest shape around this one decides
			if info[j][2].encloses(info[i][2]) and is_inside(lines[info[i][1]], lines[info[j][1]]):
				info[i][3] = not info[j][3]
				break
	return info.map(func(s): return [s[1], s[3]])


## Fewer points, never further than tol from the line (Douglas-Peucker).
static func simplify(l: PackedVector2Array, tol: float) -> PackedVector2Array:
	if l.size() < 8:
		return l
	var keep := PackedByteArray()
	keep.resize(l.size())
	var mid := l.size() / 2
	var todo := [Vector2i(0, mid), Vector2i(mid, l.size() - 1)]
	keep[0] = 1
	keep[mid] = 1
	keep[l.size() - 1] = 1
	while not todo.is_empty():
		var s: Vector2i = todo.pop_back()
		var far := tol
		var at := -1
		for i in range(s.x + 1, s.y):
			var d := l[i].distance_to(Geometry2D.get_closest_point_to_segment(l[i], l[s.x], l[s.y]))
			if d > far:
				far = d
				at = i
		if at >= 0:
			keep[at] = 1
			todo.append(Vector2i(s.x, at))
			todo.append(Vector2i(at, s.y))
	var out := PackedVector2Array()
	for i in l.size():
		if keep[i]:
			out.append(l[i])
	return out


## Join loose segments (x1,y1,x2,y2,...) that share end points into long lines.
static func chain(s: PackedFloat32Array) -> Array[PackedVector2Array]:
	var n := s.size() / 4
	var ends := {}                # rounded end point -> segments touching it
	var key := func(x: float, y: float) -> Vector2i: return Vector2i(roundi(x * 2000.0), roundi(y * 2000.0))
	for i in n:
		for e in 2:
			var k: Vector2i = key.call(s[i * 4 + e * 2], s[i * 4 + e * 2 + 1])
			if ends.has(k):
				ends[k].append(i)
			else:
				ends[k] = PackedInt32Array([i])
	var used := PackedByteArray()
	used.resize(n)
	var out: Array[PackedVector2Array] = []
	for i in n:
		if used[i]:
			continue
		used[i] = 1
		var line := PackedVector2Array([Vector2(s[i * 4], s[i * 4 + 1]), Vector2(s[i * 4 + 2], s[i * 4 + 3])])
		for side in 2:            # grow from the end, then turn round and grow from the start
			while true:
				var tip := line[line.size() - 1]
				var next := -1
				# the same point can round to either of two keys, so look just beside it as well
				for off in [Vector2.ZERO, Vector2(1, 1), Vector2(1, -1), Vector2(-1, 1), Vector2(-1, -1)]:
					for j in ends.get(key.call(tip.x + off.x * 5e-5, tip.y + off.y * 5e-5), PackedInt32Array()):
						if not used[j]:
							next = j
							break
					if next >= 0:
						break
				if next < 0:
					break
				used[next] = 1
				var a := Vector2(s[next * 4], s[next * 4 + 1])
				var b := Vector2(s[next * 4 + 2], s[next * 4 + 3])
				line.append(b if a.distance_squared_to(tip) < b.distance_squared_to(tip) else a)
			line.reverse()
		out.append(line)
	return out
