// Dots painted on the rock by the scanner mode (scripts/fun/scanner.gd).
//   COLOR: the scan's colour where the dot landed   UV: (time it landed, distance from the scanner)
shader_type spatial;
render_mode unshaded, cull_disabled, shadows_disabled, fog_disabled;

uniform float now = 0.0;
uniform float full_colour = 1.0;     // 1 = the cave's own colours, 0 = rainbow by distance
uniform float dot_size = 0.022;      // metres
uniform float far_colour = 18.0;     // distance at which the rainbow ends

varying flat vec3 tint;

vec3 rainbow(float t) {
	return clamp(abs(mod(t * 4.2 + vec3(0.0, 4.0, 2.0), 6.0) - 3.0) - 1.0, 0.0, 1.0);
}

void vertex() {
	float age = now - UV.x;
	vec4 v = MODELVIEW_MATRIX * vec4(VERTEX, 1.0);
	POSITION = PROJECTION_MATRIX * v;
	float px = dot_size * PROJECTION_MATRIX[1][1] * VIEWPORT_SIZE.y * 0.5 / max(-v.z, 0.05);
	POINT_SIZE = clamp(px, 2.2, 16.0);
	if (UV.x < 0.0) {
		POSITION = vec4(2.0, 2.0, 2.0, 1.0);      // not used yet
	}
	vec3 far_look = rainbow(pow(clamp(UV.y / far_colour, 0.0, 1.0), 0.7));
	vec3 own = min(pow(COLOR.rgb, vec3(0.8)) * 1.15, vec3(1.0));
	// lands as a bright blue-white spark, then settles into its colour
	float spark = exp(-max(age, 0.0) * 2.2);
	tint = mix(mix(far_look, own, full_colour), vec3(0.75, 0.95, 1.0), spark * 0.85);
}

void fragment() {
	if (length(POINT_COORD - vec2(0.5)) > 0.5) {
		discard;
	}
	ALBEDO = pow(tint, vec3(2.2));
}
