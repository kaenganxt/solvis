// Sun glow shader (M10, PLAN.md §8). Spatial, UNSHADED: in this Godot 4.8
// build shaded materials receive zero light contribution under every
// OmniLight3D configuration (probe-verified, D52/AGENTS.md §4) — the same
// trick the planets' palette albedo uses. `render_mode unshaded` keeps the
// Sun's disc a pure albedo result: no lighting pass, no dependence on the
// broken light path, and it compiles + rasterizes under llvmpipe (the render
// smoke's software renderer).
//
// Look: emissive core + fresnel rim.
//   - core: body_color × texture × (1 + glow_strength) — brighter than any
//     albedo, so the Sun reads as a light source rather than a rock.
//   - rim: the documented fresnel approximation sqrt(1 − dot(NORMAL, VIEW))
//     (godot-docs tutorials/shaders/your_first_shader/your_second_3d_shader.rst;
//     both built-ins are view-space and provided in every render mode).
//     0 at the disc centre (NORMAL ∥ VIEW), 1 at the silhouette (NORMAL ⊥
//     VIEW) — the edge glows, the core stays steady.
//
// OPAQUE on purpose: no ALPHA writes and no blend render mode. A transparent
// Sun would fall into the transparent pass and sort against the planets
// (wrong draw order, halo artifacts around the disc).
//
// The sampler carries the Solar System Scope sun map when one is assigned
// (CC BY 4.0 — game/assets/textures/CREDITS.md). `hint_default_white`
// (godot-docs shader_reference/shading_language.rst texture-hint table):
// when no texture is set the sampler answers opaque white, so the shader
// degenerates to body_color alone — the palette fallback (D3) without any
// GDScript branching. The scene sets body_color to white whenever a texture
// is present (the map carries its own colour; multiplying by the palette
// tint would distort it).

shader_type spatial;
render_mode unshaded;

uniform vec3 body_color : source_color;
uniform float glow_strength : hint_range(0.0, 4.0) = 1.0;
uniform sampler2D albedo_texture : hint_default_white;

void fragment() {
	vec3 tex = texture(albedo_texture, UV).rgb; // white when no texture is set
	float fresnel = sqrt(1.0 - dot(NORMAL, VIEW)); // 0 centre -> 1 silhouette
	vec3 core = body_color * tex * (1.0 + glow_strength); // emissive core
	vec3 col = core * (1.0 + 0.75 * fresnel); // rim glow at grazing angles
	// ALBEDO — NOT COLOR: in a SPATIAL shader, COLOR is a fragment INPUT
	// (the vertex color passed through from vertex(), godot-docs
	// spatial_shader.rst fragment() table); assigning it is a compile
	// error ("Constants cannot be modified", build-verified). The
	// writable color output is ALBEDO (out vec3), and with render_mode
	// unshaded the result IS the albedo — opaque by construction (no
	// alpha channel, matching the no-blend design above).
	ALBEDO = col;
}