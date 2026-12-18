class_name CaveLibrary
extends RefCounted
## Finds processed caves on disk. A cave is any folder that has a cave.json
## file in it (made by pipeline/process_cave.py).


## Folders we search, in order. Exported game: "caves" next to the .exe first.
static func search_folders() -> PackedStringArray:
	var folders := PackedStringArray()
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--caves="):
			folders.append(arg.trim_prefix("--caves="))
	var next_to_exe := OS.get_executable_path().get_base_dir().path_join("caves")
	if not OS.has_feature("editor") and DirAccess.dir_exists_absolute(next_to_exe):
		folders.append(next_to_exe)
	var configured: String = ProjectSettings.get_setting("cave_explorer/caves_folder", "")
	if configured != "" and CaveStore.use_dev_caves():
		if configured.is_relative_path():   # relative to the project folder
			configured = ProjectSettings.globalize_path("res://").path_join(configured).simplify_path()
		folders.append(configured)
	return folders


## Returns a list of dictionaries, one per cave, read from cave.json,
## plus "folder" (absolute path of the cave's folder).
static func find_caves() -> Array[Dictionary]:
	var caves: Array[Dictionary] = []
	var seen := {}
	for root in search_folders():
		var dir := DirAccess.open(root)
		if dir == null:
			continue
		for sub in dir.get_directories():
			if sub.begins_with("_"):   # skip _incoming and other work folders
				continue
			var folder := root.path_join(sub)
			var json_path := folder.path_join("cave.json")
			if not FileAccess.file_exists(json_path):
				continue
			var data = JSON.parse_string(FileAccess.get_file_as_string(json_path))
			if typeof(data) != TYPE_DICTIONARY:
				push_warning("Could not read %s" % json_path)
				continue
			var id: String = data.get("id", sub)
			if seen.has(id):
				continue
			seen[id] = true
			data["folder"] = folder
			caves.append(data)
	caves.sort_custom(func(a, b): return str(a.get("name", "")).naturalnocasecmp_to(str(b.get("name", ""))) < 0)
	return caves


static func human_size(bytes: int) -> String:
	if bytes >= 1_000_000_000:
		return "%.1f GB" % (bytes / 1e9)
	if bytes >= 1_000_000:
		return "%.1f MB" % (bytes / 1e6)
	return "%d KB" % int(bytes / 1000)
