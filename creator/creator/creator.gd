extends Node
## Top of Cave Level Creator: shows one screen at a time.
##   home.gd        the list of caves being made; start a new one or open a finished one
##   new_cave.gd    which scan, and what the cave is called
##   build_view.gd  the converter at work
##   editor.gd      fly through the cave, set the start and tags, export
##
## Command line (after "--"): --projects=FOLDER   where projects are kept
##                            --converter=FOLDER  another converter
##                            --edit=PROJECT_FOLDER   go straight to the editor
##                            --test=NAME ...     automatic tests, see creator_tests.gd

const HomeScreen := preload("res://creator/home.gd")
const NewCaveScreen := preload("res://creator/new_cave.gd")
const BuildScreen := preload("res://creator/build_view.gd")
const CaveEditorScript := preload("res://creator/editor.gd")
const TestsScript := preload("res://creator/creator_tests.gd")

var current: Node


func _ready() -> void:
	randomize()
	get_tree().auto_accept_quit = false          # ask first while a cave is being built
	get_window().title = "Cave Level Creator"
	get_window().min_size = Vector2i(1000, 640)
	get_window().files_dropped.connect(_on_files_dropped)
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--test="):
			var tests := TestsScript.new()
			tests.app = self
			add_child(tests)
			tests.run(arg.trim_prefix("--test="))
			return
		if arg.begins_with("--edit="):
			var p := CaveProject.open(arg.trim_prefix("--edit="))
			if p != null and p.built():
				show_editor(p)
				return
	show_home()


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		if current != null and current.has_method("may_close") and not current.may_close():
			return
		get_tree().quit()


func show_home(notice := "", bad := false) -> void:
	var h := _show(Control.new(), HomeScreen)
	h.app = self
	add_child(h)
	if notice != "":
		h.say(notice, bad)


func show_new(scan := "") -> void:
	var n := _show(Control.new(), NewCaveScreen)
	n.app = self
	add_child(n)
	if scan != "":
		n.use_scan(scan)


func show_build(p: CaveProject) -> void:
	var b := _show(Control.new(), BuildScreen)
	b.app = self
	b.project = p
	add_child(b)


func show_editor(p: CaveProject) -> void:
	var e := _show(Node3D.new(), CaveEditorScript)
	e.app = self
	e.project = p
	e.cave = p.playable()
	add_child(e)


func _show(screen: Node, script: Script) -> Node:
	if current:
		current.queue_free()
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	screen.set_script(script)
	current = screen
	return screen


func _on_files_dropped(paths: PackedStringArray) -> void:
	if current != null and current.has_method("take_file"):
		current.take_file(paths[0])
