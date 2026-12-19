class_name GlowLights
extends RefCounted
## Many small lights without shadows (glowsticks, candles, the glow on your body). The renderer
## allows only 8 per object, and a cave tile is one big object, so the cave shader adds these
## itself (cave_tile.gdshaderinc) from a small texture: row 0 = position and range, row 1 = colour.

const MAX := 48

var _img := Image.create(MAX, 2, false, Image.FORMAT_RGBAF)
var _tex := ImageTexture.create_from_image(_img)


func _init() -> void:
	RenderingServer.global_shader_parameter_set("cave_lights", _tex)


## lights: [position, range, colour (energy included)]; the nearest MAX to eye are used.
func show(lights: Array, eye: Vector3) -> void:
	if lights.size() > MAX:
		lights.sort_custom(func(a, b): return a[0].distance_squared_to(eye) < b[0].distance_squared_to(eye))
	var n := mini(lights.size(), MAX)
	for i in n:
		var l: Array = lights[i]
		_img.set_pixel(i, 0, Color(l[0].x, l[0].y, l[0].z, l[1]))
		_img.set_pixel(i, 1, l[2])
	_tex.update(_img)
	RenderingServer.global_shader_parameter_set("cave_light_count", n)


static func off() -> void:
	RenderingServer.global_shader_parameter_set("cave_light_count", 0)
