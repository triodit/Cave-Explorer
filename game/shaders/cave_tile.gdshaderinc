// Streamed cave tiles (tiles-v1): colour and shape detail come from two baked textures.
//   albedo_tex: scan colour (stored as sRGB values; used as-is so tiles look the same
//               as the older vertex-coloured models, which were shown this way).
//   normal_tex: surface direction in world space (x, y, z mapped to 0..1). It carries the fine bumps that the lighter mesh no longer has.
render_mode cull_disabled, specular_disabled;

uniform sampler2D albedo_tex : filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D normal_tex : filter_linear_mipmap_anisotropic, repeat_disable;

// Small lights of the explorer mode (scripts/fun/glow_lights.gd); none in normal play.
// Row 0: position and range. Row 1: colour.
global uniform sampler2D cave_lights : filter_nearest, repeat_disable;
global uniform int cave_light_count;

#ifdef FADE
// Above 0: this level is appearing, shown on that share of the pixels. Below 0: it is being
// replaced, and shows on exactly the pixels the new level does not cover yet.
uniform float fade = 1.0;
#endif

void fragment() {
#ifdef FADE
	float spot = fract(52.9829189 * fract(dot(floor(FRAGCOORD.xy), vec2(0.06711056, 0.00583715))));
	if (fade >= 0.0 ? spot >= fade : spot < -fade) {
		discard;
	}
#endif
	ALBEDO = texture(albedo_tex, UV).rgb;
	vec3 n = texture(normal_tex, UV).rgb * 2.0 - 1.0;
	vec3 nv = normalize((VIEW_MATRIX * vec4(n, 0.0)).xyz);
	// Scans do not always agree which side of a wall is "inside"; light the side you see,
	// as the older vertex-coloured models do (Godot flips their normals the same way).
	NORMAL = dot(nv, VIEW) < 0.0 ? -nv : nv;
	ROUGHNESS = 1.0;
	METALLIC = 0.0;
	if (cave_light_count > 0) {
		highp vec3 at = (INV_VIEW_MATRIX * vec4(VERTEX, 1.0)).xyz;
		vec3 nw = (INV_VIEW_MATRIX * vec4(NORMAL, 0.0)).xyz;
		vec3 sum = vec3(0.0);
		for (int i = 0; i < cave_light_count; i++) {
			highp vec4 l = texelFetch(cave_lights, ivec2(i, 0), 0);
			highp vec3 d = l.xyz - at;
			float r2 = dot(d, d) / (l.w * l.w);
			if (r2 < 1.0) {
				float edge = (1.0 - r2) * (1.0 - r2);
				// a little wrap-around: a glowing stick is not a point
				float side = clamp(dot(nw, normalize(d)) * 0.85 + 0.15, 0.0, 1.0);
				sum += texelFetch(cave_lights, ivec2(i, 1), 0).rgb * edge * side / (1.0 + 10.0 * r2);
			}
		}
		EMISSION = ALBEDO * sum * 1.1;
	}
}
