class_name Converter
extends RefCounted
## Runs pipeline/convert_cave.py in the background: the bundled copy in the "converter" folder next to
## the program, or the developer's Python when run from the Godot editor.

signal changed(status: Dictionary)
signal ended(status: Dictionary)        ## "state" is done, failed or cancelled

const MISSING := "The converter is missing. It is the folder called \"converter\" that comes with Cave Level Creator, and it must stay next to the program.\n\nUnpack the whole download again and start the program from there. Without it you can still open and change caves that are already built."

var pid := -1
var _project: CaveProject
var _wait := 0.0


## {"python", "script", "godot"}, or {} when it is not there.
static func find() -> Dictionary:
	var folder := OS.get_executable_path().get_base_dir().path_join("converter")
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--converter="):
			folder = arg.trim_prefix("--converter=")
	var tries := [{"python": folder.path_join("python.exe"), "script": folder.path_join("app/convert_cave.py"),
			"godot": folder.path_join("godot/godot.exe")}]
	if OS.has_feature("editor"):
		var repo := ProjectSettings.globalize_path("res://").trim_suffix("/").get_base_dir()
		tries.append({"python": repo.get_base_dir().path_join("tools/envs/cave/python.exe"),
				"script": repo.path_join("pipeline/convert_cave.py"), "godot": OS.get_executable_path()})
	for c in tries:
		if c.values().all(func(p): return FileAccess.file_exists(p)):
			return c
	return {}


## Returns "" or why it could not start.
func start(project: CaveProject) -> String:
	var c := find()
	if c.is_empty():
		return MISSING
	_project = project
	var m := project.meta
	var args := ["-X", "utf8", "-s", c["script"], project.side["scan"], "--project", project.folder, "--id", m["id"],
			"--name=" + str(m["name"]), "--credit=" + str(m.get("credit", "")), "--license=" + str(m.get("license", "")),
			"--source-url=" + str(m.get("source_url", "")), "--up", project.side.get("up", "z"),
			"--godot", c["godot"], "--parent", str(OS.get_process_id())]
	if int(project.side.get("budget", 0)) > 0:
		args.append_array(["--point-budget", str(int(project.side["budget"]))])
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--low-memory="):          # testing
			args.append(arg)
	DirAccess.make_dir_recursive_absolute(project.folder.path_join("build"))
	DirAccess.remove_absolute(_status_path())
	for v in ["PYTHONHOME", "PYTHONPATH"]:           # set by another Python on this PC, they would stop ours from starting
		OS.unset_environment(v)
	pid = OS.create_process(c["python"], PackedStringArray(args))
	if pid <= 0:
		pid = -1
		return "The converter could not be started. Your virus scanner may be blocking it."
	return ""


func running() -> bool:
	return pid > 0


## Call every frame.
func poll(delta: float) -> void:
	if pid <= 0:
		return
	_wait -= delta
	if _wait > 0.0:
		return
	_wait = 0.25
	var alive := OS.is_process_running(pid)     # asked before reading, so the last status is never missed
	var s := _read()
	if alive:
		if s.get("state", "") == "working":
			changed.emit(s)
		return
	pid = -1
	if s.get("state", "working") == "working":  # it died without a word
		s = {"state": "failed", "error": "The converter stopped unexpectedly.",
				"hint": "The scan may be damaged, or the PC ran out of memory. The details may say more."}
	ended.emit(s)


## Stop it and everything it started. What is finished stays, to carry on from later.
func cancel() -> void:
	if pid <= 0:
		return
	OS.execute("taskkill", ["/PID", str(pid), "/T", "/F"])
	pid = -1
	ended.emit({"state": "cancelled"})


func _status_path() -> String:
	return _project.folder.path_join("build/status.json")


func _read() -> Dictionary:
	if not FileAccess.file_exists(_status_path()):
		return {}
	var j = JSON.parse_string(FileAccess.get_file_as_string(_status_path()))
	return j if j is Dictionary else {}
