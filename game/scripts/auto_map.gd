class_name AutoMap
extends RefCounted
## Chooses where a map's cross-sections and side view go, from the plan's outlines alone.
## Lays the cave floor on a grid, finds the main passage (the longest way through) and its
## branches, and spreads cuts along them, square to the passage. Takes a while: run on a thread.

const CELLS := 15000.0           ## about how many grid cells the cave fills
const MAX_BRANCHES := 6

var _cell := 1.0
var _org := Vector2.ZERO
var _nx := 0
var _ny := 0
var _in := PackedByteArray()     ## 1 = cave
var _wall := PackedInt32Array()  ## steps to the nearest wall
var _cells := PackedInt32Array() ## all cave cells


## count: how many cross-sections (0 = decide from the cave's size). taken: middles of cuts already
## there (plan metres); no new cut goes close to one.
## Result: "count", "cuts": for each cut a list of [a, b] lines to try, best first, "side": [a, b, half].
func place(plan: Dictionary, count: int, taken: Array) -> Dictionary:
	_fill(plan)
	if _cells.size() < 10:
		return {"count": 0, "cuts": [], "side": _side(plan["box"])}
	_wall = _spread(_rim())
	var routes := _routes()
	var total := 0.0
	var widths := []
	for r in routes:
		total += _length(r)
		for i in range(0, r.size(), 5):
			widths.append(_wall[r[i]] * 2.0 * _cell)
	var wide: float = widths.reduce(func(s, w): return s + w, 0.0) / widths.size()
	if count <= 0:
		count = clampi(roundi(total / maxf(wide * 2.2, _cell)), 3, 8)
	var apart := total / count
	var cuts := []
	# each passage gets its share; the main one at least one
	var left := count
	for k in routes.size():
		if left <= 0:
			break
		var n := clampi(roundi(_length(routes[k]) / apart), 1, left)
		if k == routes.size() - 1 and k == 0:
			n = left
		left -= n
		_along(routes[k], n, taken, apart, cuts)
	# a cut far smaller than the rest says little
	var sizes := cuts.map(func(c): return c[0][0].distance_to(c[0][1]))
	sizes.sort()
	cuts = cuts.filter(func(c): return c[0][0].distance_to(c[0][1]) >= sizes[sizes.size() / 2] * 0.2)
	return {"count": count, "cuts": cuts, "side": _side(plan["box"])}


# ---------------------------------------------------------------- grid

func _fill(plan: Dictionary) -> void:
	var box: Rect2 = plan["box"]
	var full := 0.0
	var order: Array = plan["fill"]
	if order.is_empty():
		order = range(plan["lines"].size()).map(func(i): return [i, false])
	for o in order:
		full += CaveMapper.area(plan["lines"][o[0]]) * (-1.0 if o[1] else 1.0)
	_cell = maxf(sqrt(maxf(full, 0.01) / CELLS), maxf(box.size.x, box.size.y) / 4000.0)
	_org = box.position - Vector2(_cell, _cell) * 2
	_nx = int(box.size.x / _cell) + 5
	_ny = int(box.size.y / _cell) + 5
	_in.resize(_nx * _ny)
	# where each grid row crosses an outline the inside begins or ends
	var cross := []
	for y in _ny:
		cross.append(PackedFloat32Array())
	for l in plan["lines"]:
		for i in l.size() - 1:
			var p: Vector2 = (l[i] - _org) / _cell
			var q: Vector2 = (l[i + 1] - _org) / _cell
			if p.y > q.y:
				var s := p; p = q; q = s
			for y in range(int(ceil(p.y - 0.5)), int(ceil(q.y - 0.5))):
				cross[y].append(p.x + (q.x - p.x) * (y + 0.5 - p.y) / (q.y - p.y))
	for y in _ny:
		cross[y].sort()
		for i in range(0, cross[y].size() - 1, 2):
			for x in range(int(ceil(cross[y][i] - 0.5)), int(ceil(cross[y][i + 1] - 0.5))):
				_in[y * _nx + x] = 1
				_cells.append(y * _nx + x)


func _rim() -> PackedInt32Array:
	var out := PackedInt32Array()
	for c in _cells:
		if not (_in[c - 1] and _in[c + 1] and _in[c - _nx] and _in[c + _nx]):
			out.append(c)
	return out


## Steps from the nearest start cell, walking only inside the cave. -1 = cannot get there.
func _spread(starts: PackedInt32Array) -> PackedInt32Array:
	var dist := PackedInt32Array()
	dist.resize(_in.size())
	dist.fill(-1)
	var todo := starts.duplicate()
	for c in starts:
		dist[c] = 0
	var steps := [1, -1, _nx, -_nx]
	var at := 0
	while at < todo.size():
		var c := todo[at]
		at += 1
		for s in steps:
			var d: int = c + s
			if _in[d] and dist[d] < 0:
				dist[d] = dist[c] + 1
				todo.append(d)
	return dist


func _farthest(dist: PackedInt32Array) -> int:
	var best := -1
	for c in _cells:
		if dist[c] >= 0 and (best < 0 or dist[c] > dist[best]):
			best = c
	return best


# ---------------------------------------------------------------- passages

## The longest way through every sizeable part of the cave, then the longest side passages.
func _routes() -> Array:
	var star := AStar2D.new()
	star.reserve_space(_cells.size())
	for c in _cells:
		# staying away from the walls is cheaper, so routes run down the middle
		star.add_point(c, Vector2(c % _nx, c / _nx), 1.0 + 12.0 / (1.0 + _wall[c] * _wall[c]))
	for c in _cells:
		for s in [1, _nx, _nx + 1, _nx - 1]:
			if _in[c + s]:
				star.connect_points(c, c + s)
	var out := []
	var seen := PackedByteArray()
	seen.resize(_in.size())
	for c in _cells:
		if seen[c]:
			continue
		var d := _spread(PackedInt32Array([c]))
		var n := 0
		for k in _cells:
			if d[k] >= 0:
				seen[k] = 1
				n += 1
		if n < _cells.size() * 0.08:
			continue
		var a := _farthest(d)
		var b := _farthest(_spread(PackedInt32Array([a])))
		# read the map from left to right, or from the top down
		var v := Vector2(b % _nx - a % _nx, b / _nx - a / _nx)
		if (v.x if absf(v.x) > absf(v.y) else v.y) < 0:
			var s := a; a = b; b = s
		out.append(_ints(star.get_id_path(a, b)))
	out.sort_custom(func(p, q): return p.size() > q.size())
	if out.is_empty():
		return [PackedInt32Array([_cells[_cells.size() / 2]])]
	var walked := PackedInt32Array()
	for r in out:
		walked.append_array(r)
	for i in MAX_BRANCHES:
		var d := _spread(walked)
		var tip := _farthest(d)
		# a bulge in the wall is not a passage: it must be long for its width and for the cave
		if d[tip] < maxf(out[0].size() * 0.15, 8.0):
			break
		var root := tip
		while d[root] > 0:
			for s in [1, -1, _nx, -_nx]:
				if _in[root + s] and d[root + s] == d[root] - 1:
					root += s
					break
		var r := _ints(star.get_id_path(root, tip))
		walked.append_array(r)
		# the first stretch is still inside the passage it leaves
		var skip := mini(_wall[root], r.size() / 2)
		var own := r.slice(skip)
		var w := 0.0
		for c in own:
			w += _wall[c] * 2.0 / own.size()
		if own.size() >= maxf(out[0].size() * 0.15, w * 1.5):
			out.append(own)
	return out


static func _ints(path: PackedInt64Array) -> PackedInt32Array:
	var out := PackedInt32Array()
	for c in path:
		out.append(c)
	return out


func _length(r: PackedInt32Array) -> float:
	var s := 0.0
	for i in r.size() - 1:
		s += _at(r[i]).distance_to(_at(r[i + 1]))
	return s


func _at(c: int) -> Vector2:
	return _org + Vector2(c % _nx + 0.5, c / _nx + 0.5) * _cell


# ---------------------------------------------------------------- cuts

## n cuts spread along a passage. Around each even spot, the cleanest places are tried first:
## where the line across is short for the width of the passage, so not down a side passage.
## Cuts never cross each other. Adds to out.
func _along(r: PackedInt32Array, n: int, taken: Array, apart: float, out: Array) -> void:
	var step := float(r.size()) / n
	var rim := r.size() / 8            # the very ends of a route bend into a corner
	for i in n:
		var want := (i + 0.5) * step
		var tries := []
		for k in range(-4, 5):
			var at := clampi(int(want + k * step * 0.09), rim, r.size() - 1 - rim)
			var reach := maxi(4, _wall[r[at]])
			var u := _at(r[mini(at + reach, r.size() - 1)]) - _at(r[maxi(at - reach, 0)])
			if u.length() < 1e-6:
				u = Vector2.RIGHT
			var across := u.normalized().orthogonal()
			var mid := _at(r[at])
			var a := _edge(mid, -across)
			var b := _edge(mid, across)
			var wide := maxf((_wall[r[at]] * 2 + 1) * _cell, _cell)
			if out.any(func(o): return Geometry2D.segment_intersects_segment(a, b, o[0][0], o[0][1]) != null):
				continue
			tries.append([a.distance_to(b) / wide + absf(k) * 0.12, a, b])
		if tries.is_empty():
			continue
		tries.sort_custom(func(p, q): return p[0] < q[0])
		var mid: Vector2 = (tries[0][1] + tries[0][2]) / 2
		if taken.any(func(t): return mid.distance_to(t) < apart * 0.4):
			continue
		out.append(tries.slice(0, 5).map(func(t): return [t[1], t[2]]))


## Walk from p along dir to just past the wall.
func _edge(p: Vector2, dir: Vector2) -> Vector2:
	while true:
		var c := Vector2i(((p - _org) / _cell).floor())
		if c.x < 0 or c.y < 0 or c.x >= _nx or c.y >= _ny or not _in[c.y * _nx + c.x]:
			return p
		p += dir * _cell * 0.5
	return p


## The side view shows the whole cave, seen square to its long direction.
func _side(box: Rect2) -> Array:
	var mid := Vector2.ZERO
	for c in _cells:
		mid += _at(c)
	mid = mid / _cells.size() if not _cells.is_empty() else box.get_center()
	var xx := 0.0
	var yy := 0.0
	var xy := 0.0
	for c in _cells:
		var d := _at(c) - mid
		xx += d.x * d.x
		yy += d.y * d.y
		xy += d.x * d.y
	var u := Vector2.from_angle(0.5 * atan2(2 * xy, xx - yy))
	if u.x < -0.01 or (absf(u.x) <= 0.01 and u.y < 0):
		u = -u
	var lo := Vector2(INF, INF)
	var hi := -lo
	for c in _cells:
		var d := _at(c) - mid
		var q := Vector2(d.dot(u), d.dot(u.orthogonal()))
		lo = lo.min(q)
		hi = hi.max(q)
	if _cells.is_empty():
		return [Vector2(box.position.x, mid.y), Vector2(box.end.x, mid.y), box.size.y]
	var v := u.orthogonal() * (lo.y + hi.y) / 2
	return [mid + v + u * (lo.x - _cell), mid + v + u * (hi.x + _cell), (hi.y - lo.y) / 2 + _cell * 2]
