extends SceneTree
## Writes the licences of Godot and of everything inside it to a file, for the downloads:
##   Godot --headless --path creator --script godot_licences.gd -- FILE.txt


func _init() -> void:
	var t := "This program was made with Godot Engine %s (godotengine.org).\n\n" % Engine.get_version_info()["string"]
	t += Engine.get_license_text() + "\n\nPARTS OF GODOT MADE BY OTHERS\n"
	for c in Engine.get_copyright_info():
		t += "\n%s\n" % c["name"]
		for p in c["parts"]:
			for who in p["copyright"]:
				t += "    (c) %s\n" % who
			t += "    Licence: %s\n" % p["license"]
	var texts := Engine.get_license_info()
	for n in texts:
		t += "\n\n==== %s ====\n\n%s\n" % [n, texts[n]]
	FileAccess.open(OS.get_cmdline_user_args()[0], FileAccess.WRITE).store_string(t)
	quit()
