class_name CaveProject
extends RefCounted
## A cave being made: a folder of its own under root(), laid out like the inside of a .cave file
## (cave.json, game/, thumb.png), plus creator.json with things only the author needs (which scan it
## came from, how far the build is) and master/ and build/ from the converter. Only what CavePacker
## names goes into the exported file.

const SIDE := "creator.json"

var folder := ""
var meta := {}           ## cave.json
var side := {}           ## creator.json


## In the user's own folder, not in Documents: that is often synced to OneDrive, and builds are big.
static func root() -> String:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--projects="):
			return arg.trim_prefix("--projects=")
	return OS.get_environment("USERPROFILE").replace("\\", "/").path_join("Cave Level Creator")


## All projects, the ones changed last first.
static func all() -> Array:
	var out := []
	var d := DirAccess.open(root())
	if d == null:
		return out
	for sub in d.get_directories():
		var p := CaveProject.open(root().path_join(sub))
		if p != null:
			out.append(p)
	out.sort_custom(func(a, b): return a.changed() > b.changed())
	return out


static func open(path: String) -> CaveProject:
	var p := CaveProject.new()
	p.folder = path
	p.side = read_json(path.path_join(SIDE))
	p.meta = p.side.get("meta", {}) if not p.built() else read_json(path.path_join("cave.json"))
	return null if p.meta.is_empty() else p


## A new cave from a scan, ready to build.
static func create(scan: String, details: Dictionary, up: String, budget: int) -> CaveProject:
	var p := CaveProject.new()
	p.meta = details.duplicate()
	p.meta["id"] = make_id(details["name"])
	p.folder = free_folder(p.meta["id"])
	p.side = {"scan": scan, "up": up, "budget": budget, "built": false}
	DirAccess.make_dir_recursive_absolute(p.folder)
	return p if p.save() else null


## A finished cave whose files were just put in a folder.
static func adopt(path: String, from: String, locked: bool) -> CaveProject:
	var p := CaveProject.new()
	p.folder = path
	p.meta = read_json(path.path_join("cave.json"))
	if p.meta.is_empty():
		return null
	p.meta["version"] = int(p.meta.get("version", 1)) + 1      # it will be a changed version of that cave
	p.side = {"built": true, "opened_from": from, "was_locked": locked}
	return p if p.save() else null


func built() -> bool:
	return bool(side.get("built", false))


func changed() -> int:
	return FileAccess.get_modified_time(folder.path_join(SIDE))


## Written to a new file first, so a crash or a full disk never leaves half a file.
func save() -> bool:
	if not built():
		side["meta"] = meta
		return write_json(folder.path_join(SIDE), side)
	side.erase("meta")
	return write_json(folder.path_join("cave.json"), clean(meta)) and write_json(folder.path_join(SIDE), side)


## After the converter: take over what it wrote.
func finish_build() -> bool:
	var m := read_json(folder.path_join("cave.json"))
	if m.is_empty() or not FileAccess.file_exists(folder.path_join("game/tiles.bin")):
		return false
	meta = m
	side["built"] = true
	return save()


## What the cave view needs to show this cave.
func playable() -> Dictionary:
	var c := meta.duplicate(true)
	c["folder"] = folder
	return c


## cave.json without what the program added while running.
static func clean(m: Dictionary) -> Dictionary:
	var out := {}
	for k in m:
		if not str(k).begins_with("_") and k != "folder":
			out[k] = m[k]
	return out


const PLAIN := {"àáâãäåāăą": "a", "çćč": "c", "ďđ": "d", "èéêëēęě": "e", "ìíîïī": "i", "ł": "l", "ñńň": "n", "òóôõöøō": "o",
		"řŕ": "r", "śšş": "s", "ťţ": "t", "ùúûüūů": "u", "ýÿ": "y", "źžż": "z", "ß": "ss", "æ": "ae", "œ": "oe"}


## The short name the game keeps the cave under: small letters, digits and dashes.
static func make_id(name: String) -> String:
	var out := ""
	for ch in name.to_lower():
		var plain := ch if ch in "abcdefghijklmnopqrstuvwxyz0123456789" else "-"
		for k in PLAIN:
			if ch in k:
				plain = PLAIN[k]
		out += plain
	while out.contains("--"):
		out = out.replace("--", "-")
	out = out.left(48).trim_prefix("-").trim_suffix("-")
	return out if out.length() >= 2 else "cave-%06x" % (randi() & 0xffffff)


## A folder that does not exist yet.
static func free_folder(id: String) -> String:
	var f := root().path_join(id)
	var n := 2
	while DirAccess.dir_exists_absolute(f):
		f = root().path_join("%s-%d" % [id, n])
		n += 1
	return f


static func read_json(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var j = JSON.parse_string(FileAccess.get_file_as_string(path))
	return whole(j) if j is Dictionary else {}


## JSON has only one kind of number; keep whole ones whole (version 2, not 2.0).
static func whole(v: Variant) -> Variant:
	if v is float and v == floorf(v) and absf(v) < 1e15:
		return int(v)
	if v is Dictionary:
		for k in v:
			v[k] = whole(v[k])
	elif v is Array:
		for i in v.size():
			v[i] = whole(v[i])
	return v


static func write_json(path: String, d: Dictionary) -> bool:
	var f := FileAccess.open(path + ".tmp", FileAccess.WRITE)
	if f == null:
		return false
	var ok := f.store_string(JSON.stringify(d, "  ", false, true))
	f.close()
	return ok and DirAccess.rename_absolute(path + ".tmp", path) == OK
