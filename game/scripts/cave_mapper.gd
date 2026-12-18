class_name CaveMapper
extends RefCounted
## Makes true-scale maps from a tiled cave inside the app (prototype).
##
## Reads the cave's tiles from disk in small batches, so a cave of any length fits in memory,
## and lets the graphics card do the geometry (compute shaders on a device of its own):
##   plan   every scan-mesh point is dropped onto a grid seen from above (optionally only between
##          two heights), small gaps are closed, and the edge is traced as vector walls
##   slice  every triangle is cut with a plane: horizontal at a height, or a vertical section
## Everything runs on background threads; the game keeps drawing while a map is made.
## Same conventions as pipeline/make_map.py: north = game -Z, metres, true scale.

signal finished(result: Dictionary)     ## on the main thread; result has "error" if it failed

const BATCH_TILES := 64
const READERS := 6
const MAX_SEGS := 4_000_000
const GRID := """
layout(local_size_x = 8, local_size_y = 8) in;
layout(push_constant, std430) uniform P { int nx; int ny; int mode; float f; } p;
layout(set = 0, binding = 0, std430) buffer A { uint a[]; };
layout(set = 0, binding = 1, std430) buffer B { uint b[]; };
"""

var progress := 0.0              ## 0..1 while working
var timings := {}
var _thread: Thread
var _lods: Array = []            ## per tile: the detail level used
var _path := ""
var _mem := PackedByteArray()
var _lo := Vector3.ZERO
var _hi := Vector3.ZERO
var _cancel := false
var _rids: Array[RID] = []        ## made on the map's own graphics device, freed with it


## index: the parsed tiles.json. bin_path: tiles.bin, or "" when the data is held in memory.
func setup(index: Dictionary, bin_path: String, mem: PackedByteArray, level := 2) -> void:
	_path = bin_path
	_mem = mem
	level = mini(level, index["levels"].size() - 1)
	_lo = Vector3(INF, INF, INF)
	_hi = -_lo
	for t in index["tiles"]:
		_lods.append(t["lods"][level].duplicate(true))     # own copy: used on other threads
		_lo = _lo.min(Vector3(t["lo"][0], t["lo"][1], t["lo"][2]))
		_hi = _hi.max(Vector3(t["hi"][0], t["hi"][1], t["hi"][2]))


func size_m() -> Vector3:
	return _hi - _lo


## band: only points between these heights (game y). cell 0 = automatic.
func make_plan(band := Vector2(-INF, INF), cell := 0.0) -> void:
	if cell <= 0.0:
		cell = clampf(maxf(_hi.x - _lo.x, _hi.z - _lo.z) / 900.0, 0.05, 0.25)
	_start(_plan.bind(band, cell))


## Horizontal slice at height y (game metres).
func make_slice(y: float) -> void:
	_start(_slice.bind(Vector3.UP, y, Vector3.RIGHT, Vector3.BACK))


## Vertical section through point p along direction dir (horizontal).
func make_section(p: Vector3, dir: Vector3) -> void:
	dir = Vector3(dir.x, 0, dir.z).normalized()
	var n := dir.cross(Vector3.UP)
	_start(_slice.bind(n, n.dot(p), dir, Vector3.DOWN))


func busy() -> bool:
	return _thread != null


func cancel() -> void:
	_cancel = true
	if _thread:
		_thread.wait_to_finish()
		_thread = null


func _start(job: Callable) -> void:
	if _thread:
		return
	_cancel = false
	progress = 0.0
	timings = {}
	_thread = Thread.new()
	_thread.start(func():
		var t0 := Time.get_ticks_msec()
		var r: Dictionary = job.call()
		r["seconds"] = (Time.get_ticks_msec() - t0) / 1000.0
		r["timings"] = timings
		_end.call_deferred(r))


func _end(r: Dictionary) -> void:
	if _thread:
		_thread.wait_to_finish()
		_thread = null
	if not _cancel:
		finished.emit(r)


# ---------------------------------------------------------------- reading tiles

## Reader thread: unpack every READERS-th tile of the batch.
func _read(first: int, count: int, k: int, want_idx: bool, out: Array) -> void:
	var f: FileAccess = FileAccess.open(_path, FileAccess.READ) if _path != "" else null
	for j in range(k, count, READERS):
		var l: Dictionary = _lods[first + j]
		var got := []
		for part in (["pos", "idx"] if want_idx else ["pos"]):
			var off := int(l["parts"][part][0])
			var n := int(l["parts"][part][1])
			var buf: PackedByteArray
			if f:
				f.seek(off)
				buf = f.get_buffer(n)
			else:
				buf = _mem.slice(off, off + n)
			got.append(buf.decompress(int(l["raw"][part]), FileAccess.COMPRESSION_DEFLATE))
		out[j] = got


## Calls use(rd list, pos buffer, idx buffer, tiles) for every batch of tiles that keep(lod) accepts.
func _each_batch(rd: RenderingDevice, want_idx: bool, use: Callable) -> void:
	var io := 0
	var gpu := 0
	for first in range(0, _lods.size(), BATCH_TILES):
		if _cancel:
			return
		var q0 := Time.get_ticks_usec()
		var count := mini(BATCH_TILES, _lods.size() - first)
		var out := []
		out.resize(count)
		var ths := []
		for k in mini(READERS, count):
			var th := Thread.new()
			th.start(_read.bind(first, count, k, want_idx, out))
			ths.append(th)
		for th in ths:
			th.wait_to_finish()
		var pos := PackedByteArray()
		var idx := PackedByteArray()
		var tiles := []
		for j in count:
			var l: Dictionary = _lods[first + j]
			var wide: bool = want_idx and out[j][1].size() > int(l["tris"]) * 6
			while wide and idx.size() % 4 != 0:
				idx.append(0)
			tiles.append({"lod": l, "pos": pos.size() / 2, "wide": wide,
					"idx": idx.size() / (4 if wide else 2)})
			pos.append_array(out[j][0])
			if want_idx:
				idx.append_array(out[j][1])
		while pos.size() % 4 != 0:
			pos.append(0)
		idx.append(0)
		while idx.size() % 4 != 0:
			idx.append(0)
		var q1 := Time.get_ticks_usec()
		var pb := rd.storage_buffer_create(pos.size(), pos)
		var ib := rd.storage_buffer_create(idx.size(), idx)
		use.call(pb, ib, tiles)
		rd.submit()
		rd.sync()
		rd.free_rid(pb)
		rd.free_rid(ib)
		io += q1 - q0
		gpu += Time.get_ticks_usec() - q1
		progress = 0.95 * (first + count) / _lods.size()
	timings["read_s"] = io / 1e6
	timings["gpu_s"] = gpu / 1e6


# ---------------------------------------------------------------- GPU helpers

func _pipe(rd: RenderingDevice, code: String) -> Array:
	var src := RDShaderSource.new()
	src.language = RenderingDevice.SHADER_LANGUAGE_GLSL
	src.source_compute = "#version 450\n" + code
	var spv := rd.shader_compile_spirv_from_source(src)
	if spv.compile_error_compute != "":
		push_error(spv.compile_error_compute)
		return []
	var sh := rd.shader_create_from_spirv(spv)
	_rids.append(sh)            # its pipeline and uniform sets go with it
	return [sh, rd.compute_pipeline_create(sh)]


func _close(rd: RenderingDevice) -> void:
	for r in _rids:
		rd.free_rid(r)
	_rids.clear()
	rd.free()


func _bind(rd: RenderingDevice, pipe: Array, bufs: Array) -> RID:
	var us: Array[RDUniform] = []
	for i in bufs.size():
		var u := RDUniform.new()
		u.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		u.binding = i
		u.add_id(bufs[i])
		us.append(u)
	return rd.uniform_set_create(us, pipe[0], 0)


func _zeros(rd: RenderingDevice, bytes: int) -> RID:
	var b := rd.storage_buffer_create(bytes)
	rd.buffer_clear(b, 0, bytes)
	_rids.append(b)
	return b


func _run(rd: RenderingDevice, pipe: Array, set_rid: RID, push: PackedByteArray, gx: int, gy: int) -> void:
	var cl := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(cl, pipe[1])
	rd.compute_list_bind_uniform_set(cl, set_rid, 0)
	rd.compute_list_set_push_constant(cl, push, push.size())
	rd.compute_list_dispatch(cl, gx, gy, 1)
	rd.compute_list_end()


func _segments(rd: RenderingDevice, count_buf: RID, seg_buf: RID) -> PackedFloat32Array:
	var n := mini(rd.buffer_get_data(count_buf, 0, 4).decode_u32(0), MAX_SEGS)
	if n == 0:
		return PackedFloat32Array()
	return rd.buffer_get_data(seg_buf, 0, n * 16).to_float32_array()


# ---------------------------------------------------------------- slice

func _slice(n: Vector3, d: float, u: Vector3, v: Vector3) -> Dictionary:
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		return {"error": "map making needs a Vulkan graphics card"}
	var pipe := _pipe(rd, """
layout(local_size_x = 64) in;
layout(push_constant, std430) uniform P { vec3 lo; uint first; vec3 size; uint tris; vec4 plane; vec3 u; uint wide; vec3 v; uint idx0; } p;
layout(set = 0, binding = 0, std430) readonly buffer Pos { uint pos[]; };
layout(set = 0, binding = 1, std430) readonly buffer Idx { uint idx[]; };
layout(set = 0, binding = 2, std430) buffer Cnt { uint cnt; };
layout(set = 0, binding = 3, std430) writeonly buffer Seg { vec4 seg[]; };
uint u16(uint j) { return (pos[j >> 1] >> ((j & 1u) * 16u)) & 0xffffu; }
uint ix(uint j) { j += p.idx0; return p.wide != 0u ? idx[j] : (idx[j >> 1] >> ((j & 1u) * 16u)) & 0xffffu; }
vec3 vert(uint i) { uint j = p.first + i * 3u; return p.lo + p.size * vec3(u16(j), u16(j + 1u), u16(j + 2u)) / 65535.0; }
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
			o[m++] = vec2(dot(c, p.u), dot(c, p.v));
		}
	}
	if (m == 2) { uint w = atomicAdd(cnt, 1u); if (w < %du) seg[w] = vec4(o[0], o[1]); }
}
""".replace("%d", str(MAX_SEGS)))
	if pipe.is_empty():
		return {"error": "shader"}
	var cnt := _zeros(rd, 4)
	var seg := rd.storage_buffer_create(MAX_SEGS * 16)
	_rids.append(seg)
	# only tiles the plane passes through need reading
	var all := _lods
	_lods = all.filter(func(l):
		var lo := Vector3(l["lo"][0], l["lo"][1], l["lo"][2])
		var sz := Vector3(l["size"][0], l["size"][1], l["size"][2])
		var mid := n.dot(lo + sz / 2) - d
		return absf(mid) <= n.abs().dot(sz) / 2)
	timings["tiles"] = _lods.size()
	_each_batch(rd, true, func(pb: RID, ib: RID, tiles: Array):
		var us := _bind(rd, pipe, [pb, ib, cnt, seg])
		for t in tiles:
			var l: Dictionary = t["lod"]
			var push := PackedFloat32Array([l["lo"][0], l["lo"][1], l["lo"][2], 0, l["size"][0], l["size"][1], l["size"][2], 0,
					n.x, n.y, n.z, d, u.x, u.y, u.z, 0, v.x, v.y, v.z, 0]).to_byte_array()
			push.encode_u32(12, t["pos"])
			push.encode_u32(28, int(l["tris"]))
			push.encode_u32(60, 1 if t["wide"] else 0)
			push.encode_u32(76, t["idx"])
			_run(rd, pipe, us, push, (int(l["tris"]) + 63) / 64, 1))
	_lods = all
	var s := _segments(rd, cnt, seg)
	_close(rd)
	var res := {"kind": "slice" if n.y > 0.9 else "section", "segments": s}
	res["lines"] = chain(s)
	progress = 1.0
	return res


# ---------------------------------------------------------------- plan

func _plan(band: Vector2, cell: float) -> Dictionary:
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		return {"error": "map making needs a Vulkan graphics card"}
	var pad := 2.0
	var org := Vector2(_lo.x - pad, _lo.z - pad)
	var nx := int(ceil((_hi.x - _lo.x + 2 * pad) / cell))
	var ny := int(ceil((_hi.z - _lo.z + 2 * pad) / cell))
	var bytes := nx * ny * 4
	var splat := _pipe(rd, """
layout(local_size_x = 64) in;
layout(push_constant, std430) uniform P { vec3 lo; uint first; vec3 size; uint n; vec2 org; float cell; int nx; vec2 band; int ny; int pad; } p;
layout(set = 0, binding = 0, std430) readonly buffer Pos { uint pos[]; };
layout(set = 0, binding = 1, std430) buffer G { uint g[]; };
uint u16(uint j) { return (pos[j >> 1] >> ((j & 1u) * 16u)) & 0xffffu; }
void main() {
	uint i = gl_GlobalInvocationID.x;
	if (i >= p.n) return;
	uint j = p.first + i * 3u;
	vec3 q = p.lo + p.size * vec3(u16(j), u16(j + 1u), u16(j + 2u)) / 65535.0;
	if (q.y < p.band.x || q.y > p.band.y) return;
	ivec2 c = ivec2(floor((q.xz - p.org) / p.cell));
	if (c.x >= 0 && c.y >= 0 && c.x < p.nx && c.y < p.ny) g[c.y * p.nx + c.x] = 1u;
}
""")
	# modes: 0 grow, 1 shrink, 2 a OR b -> b, 3 to float, 4 blur along x, 5 blur along y
	var morph := _pipe(rd, GRID + """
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
	else {
		ivec2 D = p.mode == 4 ? X : Y; float s = 0.0, w = 0.0;
		for (int k = -4; k <= 4; k++) { float g = exp(-float(k * k) / (2.0 * p.f * p.f)); w += g; s += g * uintBitsToFloat(at(c + k * D)); }
		b[o] = floatBitsToUint(s / w);
	}
}
""")
	var trace := _pipe(rd, GRID.replace("float f;", "float f; vec2 org; vec2 pad;") + """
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
	if splat.is_empty() or morph.is_empty() or trace.is_empty():
		return {"error": "shader"}
	var g0 := _zeros(rd, bytes)
	_each_batch(rd, false, func(pb: RID, _ib: RID, tiles: Array):
		var us := _bind(rd, splat, [pb, g0])
		for t in tiles:
			var l: Dictionary = t["lod"]
			var push := PackedFloat32Array([l["lo"][0], l["lo"][1], l["lo"][2], 0, l["size"][0], l["size"][1], l["size"][2], 0,
					org.x, org.y, cell, 0, maxf(band.x, -1e9), minf(band.y, 1e9), 0, 0]).to_byte_array()
			push.encode_u32(12, t["pos"])
			push.encode_u32(28, int(l["verts"]))
			push.encode_s32(44, nx)
			push.encode_s32(56, ny)
			_run(rd, splat, us, push, (int(l["verts"]) + 63) / 64, 1))
	if _cancel:
		_close(rd)
		return {"error": "cancelled"}
	# close gaps up to about 0.5 m between scan points, keep every cell that had points
	var q0 := Time.get_ticks_usec()
	var x := _zeros(rd, bytes)
	var y := _zeros(rd, bytes)
	var gx := (nx + 7) / 8
	var gy := (ny + 7) / 8
	var pass_ := func(a: RID, b: RID, mode: int, f := 0.0):
		var push := PackedInt32Array([nx, ny, mode, 0]).to_byte_array()
		push.encode_float(12, f)
		_run(rd, morph, _bind(rd, morph, [a, b]), push, gx, gy)
	var r := maxi(1, roundi(0.25 / cell))
	pass_.call(g0, x, 0)
	for i in r - 1:
		pass_.call(x, y, 0)
		var s := x; x = y; y = s
	for i in r:
		pass_.call(x, y, 1)
		var s := x; x = y; y = s
	pass_.call(g0, x, 2)
	pass_.call(x, g0, 3)          # g0 is reused from here on
	pass_.call(g0, y, 4, 1.5)
	pass_.call(y, g0, 5, 1.5)
	var cnt := _zeros(rd, 4)
	var seg := rd.storage_buffer_create(MAX_SEGS * 16)
	_rids.append(seg)
	var tp := PackedFloat32Array([0, 0, 0, cell, org.x, org.y, 0, 0]).to_byte_array()
	tp.encode_s32(0, nx)
	tp.encode_s32(4, ny)
	_run(rd, trace, _bind(rd, trace, [g0, cnt, seg]), tp, gx, gy)
	rd.submit()
	rd.sync()
	var segs := _segments(rd, cnt, seg)
	timings["outline_s"] = (Time.get_ticks_usec() - q0) / 1e6
	_close(rd)
	q0 = Time.get_ticks_usec()
	var lines := chain(segs)
	timings["join_s"] = (Time.get_ticks_usec() - q0) / 1e6
	progress = 1.0
	return {"kind": "plan", "segments": segs, "lines": lines, "cell": cell, "band": band}


# ---------------------------------------------------------------- lines and files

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
				var k: Vector2i = key.call(tip.x, tip.y)
				var next := -1
				for j in ends.get(k, PackedInt32Array()):
					if not used[j]:
						next = j
						break
				if next < 0:
					break
				used[next] = 1
				var a := Vector2(s[next * 4], s[next * 4 + 1])
				var b := Vector2(s[next * 4 + 2], s[next * 4 + 3])
				line.append(b if key.call(a.x, a.y) == k else a)
			line.reverse()
		out.append(line)
	return out


## Layered SVG at true scale (1 m = 1000 / scale mm) for Inkscape or Illustrator.
static func save_svg(path: String, r: Dictionary, scale: int, title: String) -> Error:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	var lo := Vector2(INF, INF)
	var hi := -lo
	for line in r["lines"]:
		for p in line:
			lo = lo.min(p)
			hi = hi.max(p)
	if r["lines"].is_empty():
		return ERR_INVALID_DATA
	var mm := 1000.0 / scale
	var w := (hi.x - lo.x) * mm + 20
	var h := (hi.y - lo.y) * mm + 35
	f.store_string('<svg xmlns="http://www.w3.org/2000/svg" xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape" width="%.2fmm" height="%.2fmm" viewBox="0 0 %.2f %.2f">\n' % [w, h, w, h])
	var layer := '<g id="%s" inkscape:groupmode="layer" inkscape:label="%s" %s>\n'
	var d := PackedStringArray()
	for line in r["lines"]:
		var pts := PackedStringArray()
		for p in line:
			pts.append("%.2f %.2f" % [(p.x - lo.x) * mm + 10, (p.y - lo.y) * mm + 10])
		var closed: bool = line[0].distance_to(line[line.size() - 1]) < 0.002
		d.append("M" + "L".join(pts) + ("Z" if closed else ""))
	if r["kind"] == "plan":
		f.store_string(layer % ["fill", "fill", 'fill="#d6d6d6" fill-rule="evenodd" stroke="none"'])
		f.store_string('<path d="%s"/>\n</g>\n' % "".join(d))
	f.store_string(layer % ["walls", "walls", 'fill="none" stroke="#111" stroke-width="0.2" stroke-linejoin="round"'])
	for p in d:
		f.store_string('<path d="%s"/>\n' % p)
	f.store_string('</g>\n')
	var bar := 10.0
	for b in [10, 20, 50, 100, 200, 500, 1000, 2000]:
		if b * mm < 70.0:
			bar = b
	var by := h - 12
	f.store_string(layer % ["scalebar", "scalebar", 'stroke="#111" stroke-width="0.4"'])
	f.store_string('<path d="M10 %.2fH%.2f"/><text x="10" y="%.2f" font-size="3.5" stroke="none" font-family="sans-serif">%d m, 1:%d. %s</text>\n</g>\n' % [
			by, 10 + bar * mm, by + 5, int(bar), scale, title.xml_escape()])
	f.store_string("</svg>\n")
	return OK


## DXF (R12) line work in metres for CAD or Therion.
static func save_dxf(path: String, r: Dictionary) -> Error:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	f.store_string("0\nSECTION\n2\nHEADER\n9\n$INSUNITS\n70\n6\n0\nENDSEC\n0\nSECTION\n2\nENTITIES\n")
	var s: PackedFloat32Array = r["segments"]
	var chunk := PackedStringArray()
	for i in range(0, s.size(), 4):
		chunk.append("0\nLINE\n8\nWALLS\n10\n%.3f\n20\n%.3f\n30\n0\n11\n%.3f\n21\n%.3f\n31\n0\n" % [s[i], -s[i + 1], s[i + 2], -s[i + 3]])
		if chunk.size() >= 5000:
			f.store_string("".join(chunk))
			chunk.clear()
	f.store_string("".join(chunk) + "0\nENDSEC\n0\nEOF\n")
	return OK
