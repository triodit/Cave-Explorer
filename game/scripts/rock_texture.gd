class_name RockTexture
extends RefCounted
## A made-up rock surface for scans that have no colour (intensity-only scans look plain grey).
## Both textures are drawn by Godot's own noise generator when the game starts, so there are no
## image files and nothing to license. The cave shaders lay them on the walls from three sides
## (rock_texture.gdshaderinc) and keep the scan's own light and dark on top.
##
## Setting (pause menu): auto = only on caves whose scan has no colour, on = always, off = never.

const SETTINGS := "user://settings.cfg"
const MODES := ["auto", "on", "off"]
const GREY_CHROMA := 0.02        ## a scan with fewer clearly coloured pixels than this is grey (tested caves: grey 0.000-0.001, colour 0.07+)

static var _made := false


## The setting, as saved.
static func mode() -> String:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--rock=") and arg.trim_prefix("--rock=") in MODES:     # testing; not saved
			return arg.trim_prefix("--rock=")
	var cfg := ConfigFile.new()
	cfg.load(SETTINGS)
	var m := str(cfg.get_value("view", "rock_texture", "auto"))
	return m if m in MODES else "auto"


static func set_mode(m: String) -> void:
	var cfg := ConfigFile.new()
	cfg.load(SETTINGS)
	cfg.set_value("view", "rock_texture", m)
	cfg.save(SETTINGS)


## Turn the texture on or off for every cave surface. Makes the textures the first time.
static func show(on: bool) -> void:
	if on and not _made:
		_made = true
		RenderingServer.global_shader_parameter_set("rock_tex", _colour())
		RenderingServer.global_shader_parameter_set("rock_cracks", _cracks())
	RenderingServer.global_shader_parameter_set("rock_mix", 1.0 if on else 0.0)


## Limestone-like browns and buffs, blotchy at several sizes.
static func _colour() -> NoiseTexture2D:
	var n := FastNoiseLite.new()
	n.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	n.seed = 7
	n.frequency = 0.008
	n.fractal_type = FastNoiseLite.FRACTAL_FBM
	n.fractal_octaves = 7
	n.fractal_gain = 0.55
	n.domain_warp_enabled = true
	n.domain_warp_amplitude = 40.0
	n.domain_warp_frequency = 0.006
	var g := Gradient.new()
	# around middle grey on average (the shader multiplies by the scan's own brightness)
	g.offsets = PackedFloat32Array([0.0, 0.25, 0.45, 0.6, 0.75, 1.0])
	g.colors = PackedColorArray([Color(0.40, 0.36, 0.32), Color(0.47, 0.43, 0.38), Color(0.53, 0.50, 0.45),
		Color(0.56, 0.51, 0.44), Color(0.50, 0.47, 0.43), Color(0.60, 0.57, 0.52)])
	var t := NoiseTexture2D.new()
	t.width = 1024
	t.height = 1024
	t.seamless = true
	t.generate_mipmaps = true
	t.noise = n
	t.color_ramp = g
	return t


## Fine cracks: near 0 only on thin lines where cells meet.
static func _cracks() -> NoiseTexture2D:
	var n := FastNoiseLite.new()
	n.noise_type = FastNoiseLite.TYPE_CELLULAR
	n.seed = 3
	n.frequency = 0.012
	n.cellular_distance_function = FastNoiseLite.DISTANCE_EUCLIDEAN
	n.cellular_return_type = FastNoiseLite.RETURN_DISTANCE2_SUB
	n.fractal_type = FastNoiseLite.FRACTAL_NONE
	n.domain_warp_enabled = true
	n.domain_warp_amplitude = 25.0
	n.domain_warp_fractal_octaves = 3
	var t := NoiseTexture2D.new()
	t.width = 1024
	t.height = 1024
	t.seamless = true
	t.generate_mipmaps = true
	t.normalize = true
	t.noise = n
	return t


## How colourful an image is: the share of its lit pixels with clear colour (0 = grey).
## Intensity scans come out with a slight even tint and compression noise, but never with
## pixels this colourful. Looks at a small mipmap only, so it is quick even for big textures.
static func chroma(img: Image) -> float:
	var small := img
	if img.has_mipmaps():
		var k := 0
		while k + 1 <= img.get_mipmap_count() and (img.get_width() >> (k + 1)) >= 32 and (img.get_height() >> (k + 1)) >= 32:
			k += 1
		if k > 0:
			var data := img.get_data()
			var start := img.get_mipmap_offset(k)
			var end := img.get_mipmap_offset(k + 1) if k + 1 <= img.get_mipmap_count() else data.size()
			small = Image.create_from_data(img.get_width() >> k, img.get_height() >> k, false, img.get_format(), data.slice(start, end))
	if small == img:
		small = img.duplicate()
	if small.is_compressed():
		small.decompress()
	if small.get_width() > 64:
		small.resize(64, 64 * small.get_height() / small.get_width(), Image.INTERPOLATE_BILINEAR)
	var colourful := 0
	var count := 0
	for y in small.get_height():
		for x in small.get_width():
			var c := small.get_pixel(x, y)
			if maxf(c.r, maxf(c.g, c.b)) < 0.06:
				continue         # unused, black parts of the texture
			colourful += 1 if _colourful(c) else 0
			count += 1
	return float(colourful) / count if count > 0 else 0.0


## Vertex colours of a model (older single-file caves): the same measure, on about 4000 vertices.
static func chroma_of_model(root: Node) -> float:
	var colourful := 0
	var count := 0
	for mi in root.find_children("*", "MeshInstance3D", true, false):
		var mesh: Mesh = (mi as MeshInstance3D).mesh
		if mesh == null or mesh.get_surface_count() == 0:
			continue
		var cols = mesh.surface_get_arrays(0)[Mesh.ARRAY_COLOR]
		if cols == null or cols.is_empty():
			continue
		var step := maxi(1, cols.size() / 500)
		for i in range(0, cols.size(), step):
			var c: Color = cols[i]
			if maxf(c.r, maxf(c.g, c.b)) >= 0.03:
				colourful += 1 if _colourful(c) else 0
				count += 1
		if count > 4000:
			break
	return float(colourful) / count if count > 0 else 0.0


static func _colourful(c: Color) -> bool:
	return maxf(c.r, maxf(c.g, c.b)) - minf(c.r, minf(c.g, c.b)) > 0.08
