extends SceneTree
## Checks that Godot can load .glb files at runtime (the way the game does).
## Usage: Godot --headless --script res://tests/load_gltf_test.gd -- FILE.glb [FILE2.glb ...]

func _init() -> void:
	var failed := 0
	for path in OS.get_cmdline_user_args():
		var doc := GLTFDocument.new()
		var state := GLTFState.new()
		var err := doc.append_from_file(path, state)
		var verts := 0
		var tris := 0
		var has_color := false
		if err == OK:
			var root := doc.generate_scene(state)
			for mi in root.find_children("*", "MeshInstance3D", true, false):
				var mesh: Mesh = mi.mesh
				for s in mesh.get_surface_count():
					var arr := mesh.surface_get_arrays(s)
					verts += arr[Mesh.ARRAY_VERTEX].size()
					tris += (arr[Mesh.ARRAY_INDEX].size() if arr[Mesh.ARRAY_INDEX] else arr[Mesh.ARRAY_VERTEX].size()) / 3
					has_color = has_color or arr[Mesh.ARRAY_COLOR] != null
			root.free()
		var ok := err == OK and tris > 0 and has_color
		if not ok:
			failed += 1
		print("%s  %s  err=%s verts=%d tris=%d colours=%s" % ["PASS" if ok else "FAIL", path, error_string(err), verts, tris, has_color])
	quit(failed)
