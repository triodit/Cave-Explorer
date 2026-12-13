extends Node
## Top of the game: shows the cave list, and swaps to a cave when one is picked.
##
## Test helpers (after "--" on the command line):
##   --caves=PATH                 look for caves here too
##   --screenshot-menu=FILE.png   save a picture of the menu, then quit
##   --screenshot-cave=ID:FILE.png  open cave ID, save a picture, then quit

const MenuScript := preload("res://scripts/menu.gd")
const CaveViewScript := preload("res://scripts/cave_view.gd")

var current: Node


func _ready() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--screenshot-menu="):
			_show_menu()
			_screenshot_then_quit(arg.trim_prefix("--screenshot-menu="), 1.0)
			return
		if arg.begins_with("--screenshot-cave="):
			var spec := arg.trim_prefix("--screenshot-cave=")
			var id := spec.get_slice(":", 0)
			var file := spec.substr(id.length() + 1)
			for cave in CaveLibrary.find_caves():
				if cave.get("id", "") == id:
					var view := _open_cave(cave)
					await view.loaded
					_screenshot_then_quit(file, 1.5)
					return
			push_error("No cave with id %s" % id)
			get_tree().quit(1)
			return
	_show_menu()


func _show_menu() -> void:
	_clear()
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	var menu := Control.new()
	menu.set_script(MenuScript)
	menu.cave_chosen.connect(_open_cave)
	current = menu
	add_child(menu)


func _open_cave(cave: Dictionary) -> Node:
	_clear()
	var view := Node3D.new()
	view.set_script(CaveViewScript)
	view.cave = cave
	view.back_to_menu.connect(_show_menu)
	current = view
	add_child(view)
	return view


func _clear() -> void:
	get_tree().paused = false
	if current:
		current.queue_free()
		current = null


func _screenshot_then_quit(file: String, delay: float) -> void:
	await get_tree().create_timer(delay).timeout
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	DirAccess.make_dir_recursive_absolute(file.get_base_dir())
	var err := img.save_png(file)
	print("screenshot saved: ", file, " (", error_string(err), ")")
	get_tree().quit(0 if err == OK else 1)
