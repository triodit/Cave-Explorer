shader_type spatial;
// Streamed cave tiles (tiles-v1): colour and shape detail come from two baked textures.
//   albedo_tex: scan colour (stored as sRGB values; used as-is so tiles look the same
//               as the older vertex-coloured models, which were shown this way).
//   normal_tex: surface direction in world space (x, y, z mapped to 0..1). It carries the fine bumps that the lighter mesh no longer has.
render_mode cull_disabled, specular_disabled;

uniform sampler2D albedo_tex : filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D normal_tex : filter_linear_mipmap_anisotropic, repeat_disable;

void fragment() {
	ALBEDO = texture(albedo_tex, UV).rgb;
	vec3 n = texture(normal_tex, UV).rgb * 2.0 - 1.0;
	vec3 nv = normalize((VIEW_MATRIX * vec4(n, 0.0)).xyz);
	// Scans do not always agree which side of a wall is "inside"; light the side you see,
	// as the older vertex-coloured models do (Godot flips their normals the same way).
	NORMAL = dot(nv, VIEW) < 0.0 ? -nv : nv;
	ROUGHNESS = 1.0;
	METALLIC = 0.0;
}
