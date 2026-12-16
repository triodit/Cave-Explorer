extends SceneTree
## Turn a cave's tiles (tiles.json + tiles.bin, WebP textures) into the GPU-ready variant
## tiles.gpu.json + tiles.gpu.bin: every texture is stored block-compressed for the graphics
## card (BC1 / DXT1, with mipmaps, zstd-packed), so the game only unpacks it and uploads it.
## Exported games cannot block-compress textures themselves (the encoder is editor-only), and
## uncompressed textures take about 6 times the video memory.
##
##     Godot_v4.8-stable_win64_console.exe --headless --script tiles_to_gpu.gd -- <cave folder> [--bc7]
##
## <cave folder> holds game/tiles.json. --bc7 uses BC7 (sharper, about 2.5x bigger, slow).
## Mesh parts are copied unchanged. Run with the editor build (it has the encoder).

const BATCH := 48

var _src: PackedByteArray
var _fmt := Image.COMPRESS_S3TC


func _init() -> void:
	var args := OS.get_cmdline_user_args()
	if args.is_empty():
		printerr("usage: -- <cave folder> [--bc7]")
		quit(2)
		return
	if "--bc7" in args:
		_fmt = Image.COMPRESS_BPTC
	var game := args[0].path_join("game")
	var index: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(game.path_join("tiles.json")))
	_src = FileAccess.get_file_as_bytes(game.path_join("tiles.bin"))
	var probe := Image.create_empty(8, 8, false, Image.FORMAT_RGB8)
	if probe.compress(_fmt) != OK:
		printerr("this Godot build has no block compressor: use the editor build")
		quit(1)
		return
	var levels := []
	for t in index["tiles"]:
		for l in t["lods"]:
			levels.append(l)
	var t0 := Time.get_ticks_msec()
	var out := FileAccess.open(game.path_join("tiles.gpu.bin.part"), FileAccess.WRITE)
	var done := 0
	for b in range(0, levels.size(), BATCH):
		var batch := levels.slice(b, b + BATCH)
		var results := []
		results.resize(batch.size())
		var task := WorkerThreadPool.add_group_task(func(i): results[i] = _convert(batch[i]), batch.size())
		WorkerThreadPool.wait_for_group_task_completion(task)
		for i in batch.size():
			var l: Dictionary = batch[i]
			var r: Dictionary = results[i]
			var parts := {}
			for k in ["pos", "uv", "idx", "col", "nrm"]:
				var data: PackedByteArray = r[k]
				parts[k] = [out.get_position(), data.size()]
				out.store_buffer(data)
			l["parts"] = parts
			l["gpu"] = r["gpu"]
		done += batch.size()
		print("  %d / %d levels  (%.0f s)" % [done, levels.size(), (Time.get_ticks_msec() - t0) / 1000.0])
	index["bytes"] = out.get_position()
	index["textures"] = "bc7" if _fmt == Image.COMPRESS_BPTC else "bc1"
	out.close()
	DirAccess.rename_absolute(game.path_join("tiles.gpu.bin.part"), game.path_join("tiles.gpu.bin"))
	var f := FileAccess.open(game.path_join("tiles.gpu.json"), FileAccess.WRITE)
	f.store_string(JSON.stringify(index, "", false))
	f.close()
	print("%s: %.1f MB -> %.1f MB in %.0f s" % [args[0], _src.size() / 1e6, index["bytes"] / 1e6,
			(Time.get_ticks_msec() - t0) / 1000.0])
	quit(0)


func _convert(l: Dictionary) -> Dictionary:
	var p: Dictionary = l["parts"]
	var r := {"gpu": {}}
	for k in ["pos", "uv", "idx"]:
		r[k] = _src.slice(int(p[k][0]), int(p[k][0]) + int(p[k][1]))
	for k in ["col", "nrm"]:
		var img := Image.new()
		img.load_webp_from_buffer(_src.slice(int(p[k][0]), int(p[k][0]) + int(p[k][1])))
		if img.get_format() != Image.FORMAT_RGB8:
			img.convert(Image.FORMAT_RGB8)
		img.generate_mipmaps()
		img.compress(_fmt)
		var data := img.get_data()
		r[k] = data.compress(FileAccess.COMPRESSION_ZSTD)
		r["gpu"][k] = [img.get_width(), img.get_height(), "bc7" if _fmt == Image.COMPRESS_BPTC else "bc1", data.size()]
	return r
