// Cave surface: colour straight from the scan, rough non-shiny rock,
// visible from both sides.
shader_type spatial;
render_mode cull_disabled, specular_disabled;

// Godot hands us the glTF vertex colours one gamma step too dark,
// so brighten them back to the scan's real colours.
uniform float colour_gamma = 2.2;

void fragment() {
	ALBEDO = pow(max(COLOR.rgb, vec3(0.0)), vec3(1.0 / colour_gamma));
	ROUGHNESS = 1.0;
	METALLIC = 0.0;
	SPECULAR = 0.0;
}
