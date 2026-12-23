class_name CaveOpener
extends RefCounted
## Makes a project out of a finished cave: a .cave file (also with a password) or a cave folder.
## The original is only read. Works on a thread of its own; "done" comes on the main thread.

signal done(project: CaveProject, error: String)     ## error "password" = a (different) password is needed

const DISK := "The cave could not be written to %s. Is the disk full?"

var progress := {"done": 0, "total": 1, "cancel": false}
var _thread: Thread


func open(path: String, password := "") -> void:
	close()
	progress["cancel"] = false
	_thread = Thread.new()
	_thread.start(_work.bind(path, password))


func close() -> void:
	if _thread:
		progress["cancel"] = true
		_thread.wait_to_finish()
		_thread = null


func _work(path: String, password: String) -> void:
	var r: Array                                       # [error] or ["", project]
	if DirAccess.dir_exists_absolute(path):
		r = _folder(path)
	elif not FileAccess.file_exists(path):
		r = ["The file is not there."]
	elif path.get_file().to_lower() == "cave.json":
		r = _folder(path.get_base_dir())
	elif CaveCrypto.is_locked_file(path):
		r = _locked(path, password)
	else:
		r = _plain(path)
	_finish.call_deferred(r[1] if r[0] == "" else null, r[0])


func _finish(p: CaveProject, error: String) -> void:
	done.emit(p, error)


## The game's own unpacking, with all its checks, then moved to a project folder.
func _plain(path: String) -> Array:
	var store := CaveStore.new()
	DirAccess.make_dir_recursive_absolute(CaveStore.USER_CAVES)
	var r: Array = store._unpack(path, progress)
	store.free()
	if r[0] != "":
		return ["This file could not be opened: %s." % r[0]]
	var to := CaveProject.free_folder(r[1])
	DirAccess.make_dir_recursive_absolute(CaveProject.root())
	var from := ProjectSettings.globalize_path(CaveStore.USER_CAVES.path_join(r[1]))
	if DirAccess.rename_absolute(from, to) != OK:       # another drive
		var ok := _copy_all(from, to)
		CaveStore._remove_tree(CaveStore.USER_CAVES.path_join(r[1]))
		if not ok:
			return [DISK % to]
	return _adopt(to, path, false)


func _locked(path: String, password: String) -> Array:
	if password == "":
		return ["password"]
	var pub := CaveCrypto.read_public(path)
	if pub.is_empty():
		return ["This password-protected cave file is damaged."]
	var r := CaveCrypto.unlock(path, pub, CaveCrypto.master_key(pub, password), progress)
	if r["error"] != "":
		return ["password" if r["error"].begins_with("wrong password") else "This file could not be opened: %s." % r["error"]]
	var id := str(pub.get("id", ""))
	if not CaveStore._safe_id(id) or not r["files"].has("cave.json"):
		return ["This cave file is incomplete."]
	for name in r["files"]:
		if not CaveStore._safe_zip_path(name) or not name.get_extension().to_lower() in CaveStore.ALLOWED_EXT:
			return ["This cave file contains an unexpected file (%s)." % name.left(60)]
	var to := CaveProject.free_folder(id)
	for name in r["files"]:
		DirAccess.make_dir_recursive_absolute(to.path_join(name).get_base_dir())
		var f := FileAccess.open(to.path_join(name), FileAccess.WRITE)
		if f == null or not f.store_buffer(r["files"][name]):
			return [DISK % to]
	return _adopt(to, path, true)


## A cave folder made by the pipeline or unpacked by the game. Scan data in it stays where it is.
func _folder(from: String) -> Array:
	var m := CaveProject.read_json(from.path_join("cave.json"))
	if m.is_empty():
		return ["There is no readable cave.json in this folder, so it is not a built cave."]
	var id := str(m.get("id", ""))
	if not CaveStore._safe_id(id):
		return ["The cave.json in this folder has no valid id."]
	var has := func(f: String) -> bool: return FileAccess.file_exists(from.path_join(f))
	var files := {}                                    # from -> to
	var stem := "game/tiles.gpu" if has.call("game/tiles.gpu.json") and has.call("game/tiles.gpu.bin") else "game/tiles"
	var model := str(m.get("model", "game/cave.glb"))
	if has.call(stem + ".json") and has.call(stem + ".bin"):
		files[stem + ".json"] = "game/tiles.json"
		files[stem + ".bin"] = "game/tiles.bin"
		m["format"] = "tiles-v1"
		m.erase("model")
		m.erase("lod_ranges")
	elif has.call(model) and CaveStore._safe_zip_path(model):
		files[model] = model
	else:
		return ["This folder has no finished 3D model in it."]
	for f in [str(m.get("thumbnail", "thumb.png")), "CREDITS.txt"]:
		if has.call(f) and CaveStore._safe_zip_path(f):
			files[f] = f
	for sub in ["licence", "raw"]:                      # licence texts only, never scan data
		var d := DirAccess.open(from.path_join(sub))
		for f in d.get_files() if d else PackedStringArray():
			var name := f.to_lower()
			if name.get_extension() in ["pdf", "txt", "md", "html"] and FileAccess.get_size(from.path_join(sub).path_join(f)) < 5_000_000 \
					and (sub == "licence" or name.contains("licen") or name.contains("copying")):
				files[sub.path_join(f)] = "licence/" + f
	var to := CaveProject.free_folder(id)
	progress["total"] = files.size()
	progress["done"] = 0
	for f in files:
		if progress["cancel"]:
			return ["Cancelled."]
		DirAccess.make_dir_recursive_absolute(to.path_join(files[f]).get_base_dir())
		if DirAccess.copy_absolute(from.path_join(f), to.path_join(files[f])) != OK:
			return [DISK % to]
		progress["done"] += 1
	if not CaveProject.write_json(to.path_join("cave.json"), m):
		return [DISK % to]
	return _adopt(to, from, false)


func _adopt(to: String, from: String, locked: bool) -> Array:
	var p := CaveProject.adopt(to, from.get_file(), locked)
	return ["", p] if p != null else ["The cave.json inside is broken."]


func _copy_all(from: String, to: String) -> bool:
	DirAccess.make_dir_recursive_absolute(to)
	var d := DirAccess.open(from)
	for f in d.get_files():
		if DirAccess.copy_absolute(from.path_join(f), to.path_join(f)) != OK:
			return false
	for sub in d.get_directories():
		if not _copy_all(from.path_join(sub), to.path_join(sub)):
			return false
	return true
