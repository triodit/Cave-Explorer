// Cave surface: colour straight from the scan, rough non-shiny rock,
// visible from both sides.
shader_type spatial;
render_mode cull_disabled, specular_disabled;
#include "res://shaders/rock_texture.gdshaderinc"

// Godot hands us the glTF vertex colours one gamma step too dark,
// so brighten them back to the scan's real colours.
uniform float colour_gamma = 2.2;

varying vec3 wpos;
varying vec3 wnormal;

void vertex() {
	wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	wnormal = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}

void fragment() {
	ALBEDO = rock_surface(pow(max(COLOR.rgb, vec3(0.0)), vec3(1.0 / colour_gamma)), wpos, wnormal);
	ROUGHNESS = 1.0;
	METALLIC = 0.0;
	SPECULAR = 0.0;
}
