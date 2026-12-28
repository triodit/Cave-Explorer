extends SceneTree
## Checks how CaveStore unpacks .cave files (cave_zip.gd): good ones, damaged ones, big ones.
##
##   python tools/caveledger-mock/make_zip_tests.py FOLDER        makes the files, up to 5 GB each
##   Godot --headless --path game --script res://tests/zip_test.gd -- FOLDER [more .cave files]
## Use an empty user folder (set APPDATA): it writes caves there and removes them again.

var failed := 0


func check(what: String, ok: bool, detail: Variant = "") -> void:
	failed += int(not ok)
	print("%s  %s   %s" % ["PASS" if ok else "FAIL", what, detail])


func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	var want: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[0].path_join("expected.json")))
	DirAccess.make_dir_recursive_absolute(CaveStore.USER_CAVES)
	var store := CaveStore.new()
	for name in want:
		var r := unpack(store, args[0].path_join(name))
		if want[name] is Dictionary:
			var same := ""
			if r[0] == "":
				for f in want[name]:
					if FileAccess.get_sha256(CaveStore.USER_CAVES.path_join(r[1]).path_join(f)) != want[name][f]:
						same = f + " differs"
			check(name, r[0] == "" and same == "", "%s%s %d ms" % [r[0], same, r[2]])
		else:
			check(name, r[0].contains(want[name]), r[0])
		CaveStore._remove_tree(CaveStore.USER_CAVES.path_join(r[1] if r[1] != "" else "none"))
	for path in args.slice(1):
		var r := unpack(store, path)
		check(path.get_file(), r[0] == "", "%s %d ms" % [r[0], r[2]])
		if r[0] == "":
			CaveStore._remove_tree(CaveStore.USER_CAVES.path_join(r[1]))
	check("nothing half-unpacked is left", DirAccess.get_directories_at(CaveStore.USER_CAVES).is_empty())
	store.free()
	print("%d failed" % failed)
	quit(mini(failed, 1))


func unpack(store: CaveStore, path: String) -> Array:
	var t := Time.get_ticks_msec()
	var r: Array = store._unpack(path, {"done": 0, "total": 1, "cancel": false})
	return [r[0], r[1], Time.get_ticks_msec() - t]
