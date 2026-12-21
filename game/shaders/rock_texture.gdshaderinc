// Generic rock surface for scans with no colour (see rock_texture.gd). Off while rock_mix is 0.
// The rock is laid on from three sides (no texture coordinates needed) at two sizes, so it does
// not visibly repeat, and the scan's own light and dark stays on top of it.
// Colours are used as they are, like the scan's (no sRGB conversion), so the two match.

global uniform float rock_mix;
global uniform sampler2D rock_tex : filter_linear_mipmap_anisotropic, repeat_enable;
global uniform sampler2D rock_cracks : filter_linear_mipmap_anisotropic, repeat_enable;

vec3 rock_triplanar(sampler2D t, vec3 p, vec3 w) {
	return texture(t, p.zy).rgb * w.x + texture(t, p.xz).rgb * w.y + texture(t, p.xy).rgb * w.z;
}

// scan: the scan's colour. wpos: world position. wnormal: world-space normal.
vec3 rock_surface(vec3 scan, vec3 wpos, vec3 wnormal) {
	if (rock_mix <= 0.0) {
		return scan;
	}
	vec3 w = pow(abs(wnormal), vec3(4.0));
	w /= max(w.x + w.y + w.z, 1e-4);
	vec3 rock = rock_triplanar(rock_tex, wpos * 0.21, w) * 0.6 + rock_triplanar(rock_tex, wpos * 0.043 + 0.37, w) * 0.4;
	float crack = rock_triplanar(rock_cracks, wpos * 0.3, w).r;
	rock *= mix(0.8, 1.0, smoothstep(0.0, 0.07, crack));
	// The rock averages middle grey (0.5), so this keeps the scan's own light and dark as it is
	// and adds colour and grain on top.
	float l = dot(scan, vec3(0.299, 0.587, 0.114));
	return mix(scan, clamp(rock * l * 2.0, 0.0, 1.0), rock_mix);
}
