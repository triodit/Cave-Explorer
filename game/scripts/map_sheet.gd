class_name MapSheet
extends RefCounted
## Lays a plan, its cross-sections and side views out on one page at true scale, and writes the
## page as SVG (one layer per kind of thing, for Inkscape), PDF (printing) and DXF (CAD, metres).
##
## A page is {"w", "h", "scale", "layers": [[name, items], ...]} in millimetres. Items:
##   {"paths": [points...], "fill", "stroke", "width", "dash", "order"}   order: see CaveMapper.fill_order
##   {"text", "at", "size", "anchor" (0 left, 0.5 middle, 1 right)}

const SCALES := [20, 25, 50, 75, 100, 150, 200, 250, 300, 400, 500, 750, 1000, 1500, 2000, 2500, 5000, 10000, 25000, 50000]
const PAPERS := {"Letter": Vector2(279.4, 215.9), "Tabloid": Vector2(431.8, 279.4), "Arch D": Vector2(914.4, 609.6),
		"A4": Vector2(297, 210), "A3": Vector2(420, 297), "A2": Vector2(594, 420), "A1": Vector2(841, 594)}
const FOOT := 0.3048
const MARGIN := 10.0
const FOOTER := 30.0
const GAP := 8.0
const LABEL := 11.0              ## room for the text under a cross-section
const INK := "#111111"
const ROCK := "#ffffff"
const FILL := "#d6d6d6"
const CUT := "#c2410c"
const PIN := "#1d4ed8"


static func length_text(m: float, feet: bool) -> String:
	return "%.0f ft" % (m / FOOT) if feet else "%.1f m" % m


## views: [{"name", "kind" ("section" or "side"), "a", "b", "lines", "box", "fill"}]
## pins: [{"text", "pos"}]   opts: {"paper", "scale" (0 = largest that fits), "feet", "levels" (text)}
static func build(cave: Dictionary, plan: Dictionary, views: Array, pins: Array, opts: Dictionary) -> Dictionary:
	var paper: Vector2 = PAPERS[opts["paper"]]
	# the plan needs room for the cut lines' letters and the pins too
	var box: Rect2 = plan["box"]
	for v in views:
		box = box.expand(Vector2(v["a"].x, v["a"].z)).expand(Vector2(v["b"].x, v["b"].z))
	for p in pins:
		box = box.expand(Vector2(p["pos"].x, p["pos"].z))
	var tries: Array = SCALES if int(opts["scale"]) == 0 else [int(opts["scale"])]
	var page := Vector2.ZERO
	var spots := {}
	var scale: int = tries[-1]
	for s in tries:
		for size in [paper, Vector2(paper.y, paper.x)]:
			spots = _arrange(box, views, 1000.0 / s, size - Vector2(2 * MARGIN, 2 * MARGIN + FOOTER))
			if not spots.is_empty():
				page = size
				break
		if not spots.is_empty():
			scale = s
			break
	var grown := spots.is_empty()
	if grown:                    # too big for the paper at this scale: make the page as big as it needs
		var k := 1000.0 / scale
		var wide := maxf(paper.x - 2 * MARGIN, box.size.x * k + 12)
		for v in views:
			wide = maxf(wide, _cell_size(v, k).x)
		spots = _arrange(box, views, k, Vector2(wide, INF))
		page = Vector2(wide, spots["size"].y) + Vector2(2 * MARGIN, 2 * MARGIN + FOOTER)
	var layers := _draw(cave, plan, box, views, pins, opts, 1000.0 / scale, scale, page, spots)
	return {"w": page.x, "h": page.y, "scale": scale, "grown": grown, "layers": layers}


static func _cell_size(v: Dictionary, k: float) -> Vector2:
	return Vector2(maxf(v["box"].size.x * k, 38.0), v["box"].size.y * k + LABEL)


## Where everything goes inside an area of this size: views under the plan, or beside it.
## Returns {} if it does not fit, else {"plan", "views": [positions], "size"}.
static func _arrange(box: Rect2, views: Array, k: float, room: Vector2) -> Dictionary:
	var p := box.size * k + Vector2(12, 12)
	if p.x > room.x or p.y > room.y:
		return {}
	for beside in [false, true]:
		var left: float = p.x + GAP if beside else 0.0
		var at := Vector2(left, 0.0 if beside else p.y + GAP)
		var row := 0.0
		var used := p
		var out := []
		var ok := true
		for v in views:
			var c := _cell_size(v, k)
			if at.x + c.x > room.x and at.x > left:
				at = Vector2(left, at.y + row + GAP)
				row = 0.0
			if at.x + c.x > room.x + 0.01 or at.y + c.y > room.y:
				ok = false
				break
			out.append(at)
			used = used.max(at + c)
			row = maxf(row, c.y)
			at.x += c.x + GAP
		if ok:
			return {"plan": Vector2(6, 6), "views": out, "size": used}
	return {}


static func _draw(cave: Dictionary, plan: Dictionary, box: Rect2, views: Array, pins: Array, opts: Dictionary,
		k: float, scale: int, page: Vector2, spots: Dictionary) -> Array:
	var feet: bool = opts["feet"]
	# centre the drawing in the space above the footer
	var room := page - Vector2(2 * MARGIN, 2 * MARGIN + FOOTER)
	var start: Vector2 = Vector2(MARGIN, MARGIN) + ((room - spots["size"]) / 2).max(Vector2.ZERO)
	var to_page := Transform2D(0, Vector2(k, k), 0, start + spots["plan"] - box.position * k)
	var fill := []
	var walls := []
	_shape(plan, to_page, fill, walls)
	var cuts := []
	for v in views:
		var a := to_page * Vector2(v["a"].x, v["a"].z)
		var b := to_page * Vector2(v["b"].x, v["b"].z)
		cuts.append({"paths": [PackedVector2Array([a, b])], "stroke": CUT, "width": 0.3, "dash": 1.5})
		var d := (b - a).normalized() * 3.0
		cuts.append(_text(v["name"], a - d + Vector2(0, 1.2), 3.5, 0.5, CUT))
		cuts.append(_text(v["name"] + "'", b + d + Vector2(0, 1.2), 3.5, 0.5, CUT))
	var marks := []
	for p in pins:
		var at := to_page * Vector2(p["pos"].x, p["pos"].z)
		var ring := PackedVector2Array()
		for i in 13:
			ring.append(at + Vector2.from_angle(TAU * i / 12.0) * 0.7)
		marks.append({"paths": [ring], "fill": PIN, "order": [[0, false]]})
		marks.append(_text(p["text"], at + Vector2(1.6, 1.0), 2.8, 0.0, PIN))
	var groups := {"section": [[], [], []], "side": [[], [], []]}
	for i in views.size():
		var v: Dictionary = views[i]
		var g: Array = groups[v["kind"]]
		var w: float = _cell_size(v, k).x
		var off: Vector2 = start + spots["views"][i] + Vector2((w - v["box"].size.x * k) / 2, 0)
		_shape(v, Transform2D(0, Vector2(k, k), 0, off - v["box"].position * k), g[0], g[1])
		var mid: Vector2 = start + spots["views"][i] + Vector2(w / 2, v["box"].size.y * k)
		g[2].append(_text("%s%s - %s'" % ["Side view " if v["kind"] == "side" else "", v["name"], v["name"]], mid + Vector2(0, 5), 3.5, 0.5, INK))
		g[2].append(_text("%s wide, %s high" % [length_text(v["box"].size.x, feet), length_text(v["box"].size.y, feet)],
				mid + Vector2(0, 9), 2.5, 0.5, INK))
	var y := page.y - MARGIN
	var caption := [_text(cave.get("name", "Cave"), Vector2(page.x - MARGIN, y - 14), 5.5, 1.0, INK),
		_text("Plan, %s.  Scale 1:%d.  %s" % [opts["levels"], scale, Time.get_date_string_from_system()], Vector2(page.x - MARGIN, y - 8.5), 2.8, 1.0, INK),
		_text("Scan: %s" % cave.get("credit", "?"), Vector2(page.x - MARGIN, y - 4.5), 2.5, 1.0, INK),
		_text("Licence: %s" % cave.get("license", "?"), Vector2(page.x - MARGIN, y - 0.5), 2.5, 1.0, INK)]
	var layers := [["fill", fill], ["walls", walls]]
	for kind in groups:
		if not groups[kind][1].is_empty():
			var title: String = "cross-section" if kind == "section" else "side-view"
			layers.append([title + "-fill", groups[kind][0]])
			layers.append([title + "-walls", groups[kind][1]])
			layers.append([title + "-labels", groups[kind][2]])
	if not cuts.is_empty():
		layers.append(["cut-lines", cuts])
	if not marks.is_empty():
		layers.append(["pins", marks])
	layers.append(["scale-bar", _bars(k, y, feet, page.x)])
	layers.append(["north", _north(Vector2(MARGIN + 80, y))])
	layers.append(["caption", caption])
	return layers


static func _shape(v: Dictionary, t: Transform2D, fill: Array, walls: Array) -> void:
	var paths := []
	for l in v["lines"]:
		paths.append(t * (l as PackedVector2Array))
		walls.append({"paths": [paths[-1]], "stroke": INK, "width": 0.25})
	if not paths.is_empty():
		fill.append({"paths": paths, "fill": FILL, "order": v["fill"]})


static func _text(text: String, at: Vector2, size: float, anchor: float, color: String) -> Dictionary:
	return {"text": text, "at": at, "size": size, "anchor": anchor, "color": color}


static func _bars(k: float, bottom: float, feet: bool, _w: float) -> Array:
	var out := []
	var y := bottom - 13.0
	for unit in (["feet", "metres"] if feet else ["metres", "feet"]):
		var m := FOOT if unit == "feet" else 1.0
		var n := 0.5
		for c in [1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000]:
			if c * m * k <= 55.0:
				n = c
		var w := n * m * k
		out.append({"paths": [PackedVector2Array([Vector2(MARGIN, y - 1.5), Vector2(MARGIN, y), Vector2(MARGIN + w, y), Vector2(MARGIN + w, y - 1.5)]),
				PackedVector2Array([Vector2(MARGIN + w / 2, y), Vector2(MARGIN + w / 2, y - 1.0)])], "stroke": INK, "width": 0.3})
		out.append(_text("0", Vector2(MARGIN, y - 2.3), 2.5, 0.5, INK))
		out.append(_text(String.num(n), Vector2(MARGIN + w, y - 2.3), 2.5, 0.5, INK))
		out.append(_text(unit, Vector2(MARGIN + w + 3.5, y), 2.8, 0.0, INK))
		y += 11.0
	return out


static func _north(at: Vector2) -> Array:
	return [{"paths": [PackedVector2Array([at + Vector2(0, -17), at + Vector2(2.5, -7), at + Vector2(0, -9), at + Vector2(-2.5, -7), at + Vector2(0, -17)])],
			"fill": INK, "order": [[0, false]]},
		_text("N", at + Vector2(0, -18.5), 4.0, 0.5, INK),
		_text("scan north", at + Vector2(0, -3.5), 2.3, 0.5, INK),
		_text("(not verified)", at + Vector2(0, -0.5), 2.3, 0.5, INK)]


# ---------------------------------------------------------------- SVG

static func save_svg(path: String, page: Dictionary) -> Error:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	f.store_string('<?xml version="1.0" encoding="UTF-8"?>\n<svg xmlns="http://www.w3.org/2000/svg" xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape" width="%.2fmm" height="%.2fmm" viewBox="0 0 %.2f %.2f">\n' % [page["w"], page["h"], page["w"], page["h"]])
	for layer in page["layers"]:
		f.store_string('<g id="%s" inkscape:groupmode="layer" inkscape:label="%s">\n' % [layer[0], layer[0]])
		for it in layer[1]:
			if it.has("text"):
				f.store_string('<text x="%.2f" y="%.2f" font-size="%.2f" font-family="Arial, Helvetica, sans-serif" text-anchor="%s" fill="%s">%s</text>\n' % [
						it["at"].x, it["at"].y, it["size"], {0.0: "start", 0.5: "middle", 1.0: "end"}[it["anchor"]], it["color"], it["text"].xml_escape()])
				continue
			var d := PackedStringArray()
			for l in it["paths"]:
				var closed: bool = l.size() > 3 and l[0].distance_to(l[-1]) < 0.001
				var pts := PackedStringArray()
				for i in (l.size() - 1 if closed else l.size()):
					pts.append("%.3f %.3f" % [l[i].x, l[i].y])
				d.append("M" + "L".join(pts) + ("Z" if closed else ""))
			var style := 'fill="%s"' % it.get("fill", "none")
			if it.has("fill"):
				style += ' fill-rule="evenodd"'
			if it.has("stroke"):
				style += ' stroke="%s" stroke-width="%.2f" stroke-linejoin="round"' % [it["stroke"], it["width"]]
			if it.has("dash"):
				style += ' stroke-dasharray="%.1f %.1f"' % [it["dash"], it["dash"] * 0.7]
			f.store_string('<path %s d="%s"/>\n' % [style, "".join(d)])
		f.store_string("</g>\n")
	f.store_string("</svg>\n")
	return f.get_error()


# ---------------------------------------------------------------- PDF

static func save_pdf(path: String, page: Dictionary) -> Error:
	var c := PackedStringArray()
	var mm := 72.0 / 25.4
	c.append("%.5f 0 0 %.5f 0 %.3f cm 1 j\n" % [mm, -mm, page["h"] * mm])     # millimetres, y down
	var font := ThemeDB.fallback_font
	for layer in page["layers"]:
		for it in layer[1]:
			if it.has("text"):
				var w: float = font.get_string_size(it["text"], HORIZONTAL_ALIGNMENT_LEFT, -1, 100).x / 100.0 * it["size"] * 0.95
				c.append("BT /F1 %.2f Tf %s rg 1 0 0 -1 %.3f %.3f Tm (%s) Tj ET\n" % [it["size"], _rgb(it["color"]),
						it["at"].x - w * it["anchor"], it["at"].y, _pdf_text(it["text"])])
				continue
			if it.has("stroke"):
				c.append("%s RG %.2f w %s d\n" % [_rgb(it["stroke"]), it["width"],
						"[%.1f %.1f] 0" % [it["dash"], it["dash"] * 0.7] if it.has("dash") else "[] 0"])
			if it.has("fill"):
				c.append(_rgb(it["fill"]) + " rg\n")
			for l in it["paths"]:
				c.append("%.3f %.3f m\n" % [l[0].x, l[0].y])
				for i in range(1, l.size()):
					c.append("%.3f %.3f l\n" % [l[i].x, l[i].y])
				if l.size() > 3 and l[0].distance_to(l[-1]) < 0.001:
					c.append("h\n")
			c.append("f*\n" if not it.has("stroke") else ("B*\n" if it.has("fill") else "S\n"))
	var body := "".join(c).to_ascii_buffer().compress(FileAccess.COMPRESSION_DEFLATE)
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	var at := []
	f.store_string("%PDF-1.4\n")
	for o in ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
			"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %.3f %.3f] /Contents 5 0 R /Resources << /Font << /F1 4 0 R >> >> >>" % [page["w"] * mm, page["h"] * mm],
			"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>", ""]:
		at.append(f.get_position())
		f.store_string("%d 0 obj\n" % at.size())
		if o != "":
			f.store_string(o)
		else:
			f.store_string("<< /Length %d /Filter /FlateDecode >>\nstream\n" % body.size())
			f.store_buffer(body)
			f.store_string("\nendstream")
		f.store_string("\nendobj\n")
	var xref := f.get_position()
	f.store_string("xref\n0 6\n0000000000 65535 f \n")
	for p in at:
		f.store_string("%010d 00000 n \n" % p)
	f.store_string("trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % xref)
	return f.get_error()


static func _rgb(hex: String) -> String:
	var c := Color(hex)
	return "%.3f %.3f %.3f" % [c.r, c.g, c.b]


## PDF's built-in font only knows Western European letters; others become "?".
static func _pdf_text(s: String) -> String:
	var out := ""
	for i in s.length():
		var u := s.unicode_at(i)
		if u > 255 or u < 32:
			out += "?"
		elif u > 126:
			out += "\\%o%o%o" % [u >> 6, (u >> 3) & 7, u & 7]
		elif s[i] in ["(", ")", "\\"]:
			out += "\\" + s[i]
		else:
			out += s[i]
	return out


# ---------------------------------------------------------------- DXF

## DXF (R12) in metres at true size, one layer per kind of thing, laid out like the page.
static func save_dxf(path: String, page: Dictionary) -> Error:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	var m: float = page["scale"] / 1000.0
	f.store_string("0\nSECTION\n2\nHEADER\n9\n$ACADVER\n1\nAC1009\n0\nENDSEC\n0\nSECTION\n2\nTABLES\n0\nTABLE\n2\nLAYER\n70\n%d\n" % page["layers"].size())
	for layer in page["layers"]:
		f.store_string("0\nLAYER\n2\n%s\n70\n0\n62\n7\n6\nCONTINUOUS\n" % _dxf_layer(layer[0]))
	f.store_string("0\nENDTAB\n0\nENDSEC\n0\nSECTION\n2\nENTITIES\n")
	for layer in page["layers"]:
		if String(layer[0]).ends_with("fill"):       # the same outlines as the walls
			continue
		var name := _dxf_layer(layer[0])
		for it in layer[1]:
			if it.has("text"):
				var at: Vector2 = it["at"] * Vector2(m, -m)
				f.store_string("0\nTEXT\n8\n%s\n10\n%.3f\n20\n%.3f\n30\n0.0\n40\n%.3f\n1\n%s\n72\n%d\n11\n%.3f\n21\n%.3f\n31\n0.0\n" % [
						name, at.x, at.y, it["size"] * m * 0.75, _dxf_text(it["text"]), int(it["anchor"] * 2), at.x, at.y])
				continue
			for l in it["paths"]:
				var closed: bool = l.size() > 3 and l[0].distance_to(l[-1]) < 0.001
				var s := PackedStringArray(["0\nPOLYLINE\n8\n%s\n66\n1\n10\n0.0\n20\n0.0\n30\n0.0\n70\n%d\n" % [name, int(closed)]])
				for i in (l.size() - 1 if closed else l.size()):
					s.append("0\nVERTEX\n8\n%s\n10\n%.3f\n20\n%.3f\n30\n0.0\n" % [name, l[i].x * m, -l[i].y * m])
				s.append("0\nSEQEND\n8\n%s\n" % name)
				f.store_string("".join(s))
	f.store_string("0\nENDSEC\n0\nEOF\n")
	return f.get_error()


static func _dxf_layer(name: String) -> String:
	return name.to_upper().replace("-", "_")


static func _dxf_text(s: String) -> String:
	var out := ""
	for i in s.length():
		var u := s.unicode_at(i)
		out += s[i] if u < 127 and u >= 32 else "\\U+%04X" % u
	return out
