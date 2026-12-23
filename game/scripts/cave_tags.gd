class_name CaveTags
extends RefCounted
## Location tags the maker of a cave put in it with Cave Level Creator: "tags" in cave.json, a list of
## {"text", "pos": [x, y, z]} in game coordinates. They come with the cave, so a player sees them but
## cannot change them; the player's own pins and marks are kept apart (map_notes.gd).

const MAX_TAGS := 1000
const MAX_TEXT := 60
const COLOUR := Color(0.55, 0.9, 1.0)          ## in the cave and on the minimap (the player's pins are yellow)
const MAP_COLOUR := Color(0.45, 0.15, 0.6)     ## on the map's light paper


## The tags of a cave as [{"text", "pos" (Vector3)}]. Anything malformed is left out.
static func of(cave: Dictionary) -> Array:
	var out := []
	var list = cave.get("tags")
	if not list is Array:
		return out
	for t in list:
		if not t is Dictionary or not t.get("pos") is Array or t["pos"].size() != 3 or out.size() >= MAX_TAGS:
			continue
		if not t["pos"].all(func(v): return v is float or v is int):
			continue
		var pos := Vector3(t["pos"][0], t["pos"][1], t["pos"][2])
		var text := str(t.get("text", "")).replace("\n", " ").strip_edges().left(MAX_TEXT)
		if text != "" and pos.is_finite():
			out.append({"text": text, "pos": pos})
	return out


## The label that floats at a tag in the cave.
static func label(t: Dictionary) -> Label3D:
	var l := Label3D.new()
	l.text = t["text"] + "\n\u25bc"
	l.position = t["pos"]
	l.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
	l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	l.fixed_size = true
	l.no_depth_test = true
	l.pixel_size = 0.0009
	l.font_size = 40
	l.outline_size = 12
	l.modulate = COLOUR
	l.visibility_range_end = 40.0
	return l
