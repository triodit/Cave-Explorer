class_name MapNotes
extends RefCounted
## What the user added to a cave's map: cut lines, pins and page settings. Saved per cave in
## user://maps/<id>.json. For a password-protected cave the file is encrypted with the cave's key,
## because pins and cut positions describe the cave.

const FOLDER := "user://maps"

var cuts: Array = []     ## {"name", "kind" ("section"/"side"), "a", "b", "inside" (Vector3 or null), "half",
                         ##  "auto": placed by the game and not changed since}
var pins: Array = []     ## {"text", "pos"}
var opts := {"feet": true, "paper": "Tabloid", "scale": 0, "made": false, "count": 0}     ## made: the automatic map was drawn once

var start = null         ## where the fun modes start: {"pos", "look"}, or null
var scan_colour = null   ## scanner mode: true colour (true), rainbow (false), or null: not chosen

var _path := ""
var _key := PackedByteArray()


static func path_for(cave: Dictionary) -> String:
	return FOLDER.path_join(str(cave.get("id", "cave")).validate_filename() + (".locked" if cave.has("_notes_key") else ".json"))


func open(cave: Dictionary) -> void:
	_key = cave.get("_notes_key", PackedByteArray())
	_path = path_for(cave)
	if not FileAccess.file_exists(_path):
		return
	var f := _file(FileAccess.READ)
	var j = JSON.parse_string(f.get_as_text()) if f else null
	if typeof(j) != TYPE_DICTIONARY:
		DirAccess.rename_absolute(_path, _path + ".unreadable")     # never overwrite what we cannot read
		push_warning("could not read map notes " + _path)
		return
	for c in j.get("cuts", []):
		cuts.append({"name": str(c["name"]), "kind": "side" if c["kind"] == "side" else "section", "a": _v(c["a"]), "b": _v(c["b"]),
				"inside": _v(c["inside"]) if c.get("inside") != null else null, "half": float(c.get("half", 5.0)), "auto": bool(c.get("auto", false))})
	for p in j.get("pins", []):
		pins.append({"text": str(p["text"]), "pos": _v(p["pos"])})
	var o: Dictionary = j.get("opts", {})
	opts["feet"] = bool(o.get("feet", true))
	opts["paper"] = o["paper"] if MapSheet.PAPERS.has(o.get("paper", "")) else "Tabloid"
	opts["scale"] = int(o.get("scale", 0))
	opts["made"] = bool(o.get("made", false))
	opts["count"] = int(o.get("count", 0))
	if j.get("start") is Dictionary:
		start = {"pos": _v(j["start"]["pos"]), "look": _v(j["start"]["look"])}
	if j.get("scan_colour") is bool:
		scan_colour = j["scan_colour"]


func save() -> void:
	DirAccess.make_dir_recursive_absolute(FOLDER)
	var f := _file(FileAccess.WRITE)
	if f == null:
		push_error("could not save map notes: " + error_string(FileAccess.get_open_error()))
		return
	f.store_string(JSON.stringify({"version": 1, "opts": opts, "scan_colour": scan_colour,
		"start": {"pos": _l(start["pos"]), "look": _l(start["look"])} if start != null else null,
		"cuts": cuts.map(func(c): return {"name": c["name"], "kind": c["kind"], "a": _l(c["a"]), "b": _l(c["b"]),
				"inside": _l(c["inside"]) if c["inside"] != null else null, "half": c["half"], "auto": c["auto"]}),
		"pins": pins.map(func(p): return {"text": p["text"], "pos": _l(p["pos"])})}, "  "))


## The first letter not in use: A to Z, then A2, B2 ...
func next_name() -> String:
	var used := cuts.map(func(c): return c["name"])
	var i := 0
	while true:
		var n := char(65 + i % 26) + (str(i / 26 + 1) if i >= 26 else "")
		if not n in used:
			return n
		i += 1
	return ""


func _file(mode: int) -> FileAccess:
	return FileAccess.open(_path, mode) if _key.is_empty() else FileAccess.open_encrypted(_path, mode, _key)


static func _v(a: Array) -> Vector3:
	return Vector3(a[0], a[1], a[2])


static func _l(v: Vector3) -> Array:
	return [snappedf(v.x, 0.001), snappedf(v.y, 0.001), snappedf(v.z, 0.001)]
