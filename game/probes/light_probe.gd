extends SceneTree
## One-off material/light probe: why does a white StandardMaterial3D sphere
## render BLACK under every light configuration?
##
## Phase 1 reads back this build's StandardMaterial3D defaults (metallic,
## roughness, shading_mode, albedo) — the extension_api.json carries no
## defaults, and a metallic-by-default material renders black with no
## environment to reflect, which would explain black planets + working
## emissive Sun + working unshaded orbit lines.
##
## Phase 2 renders the same white sphere under explicit overrides
## (metallic 0, roughness 1, shading modes) with and without light, and
## measures the sphere's own pixels (centre disc, luminance > background).
##
## Run:
##   LIBGL_ALWAYS_SOFTWARE=1 xvfb-run -a -s "-screen 0 1600x900x24" \
##     godot --path game --display-driver x11 --rendering-driver opengl3 \
##     --script res://probes/light_probe.gd

const OUT_DIR := "/tmp/opencode/solvis-render"

func _initialize() -> void:
	print("=== material/light probe (real GL backend) ===")

	# Phase 1: read back defaults of a fresh StandardMaterial3D.
	var mat := StandardMaterial3D.new()
	print("  defaults: metallic %.3f  roughness %.3f  shading_mode %d  albedo %s"
		% [mat.metallic, mat.roughness, mat.shading_mode, str(mat.albedo_color)])
	print("  emission_enabled %s  emission %s  emission_energy_multiplier %.3f"
		% [str(mat.emission_enabled), str(mat.emission), mat.emission_energy_multiplier])

	# Phase 2: render cases. Each: (label, albedo, metallic, roughness, shading,
	# light config, sphere z). Light config: -1 = no light; otherwise
	# [energy, range, attenuation, lx, ly, lz].
	var cases := [
		["E=2 R=0 A=0 light@origin",     1.0,  0.0,  1.0,   1.0,  [2.0, 0.0, 0.0, 0.0, 0.0, 0.0],   -1000.0],
		["E=50 R=0 A=0 light@origin",    1.0,  0.0,  1.0,   1.0,  [50.0, 0.0, 0.0, 0.0, 0.0, 0.0],  -1000.0],
		["E=2 R=100 A=0 light@origin",   1.0,  0.0,  1.0,   1.0,  [2.0, 100.0, 0.0, 0.0, 0.0, 0.0], -1000.0],
		["E=2 R=5000 A=1 light@origin",  1.0,  0.0,  1.0,   1.0,  [2.0, 5000.0, 1.0, 0.0, 0.0, 0.0], -1000.0],
		["sphere@-50  E=2 R=0 A=0",      1.0,  0.0,  1.0,   1.0,  [2.0, 0.0, 0.0, 0.0, 0.0, 0.0],    -50.0],
		["sphere@-500 E=2 R=0 A=0",      1.0,  0.0,  1.0,   1.0,  [2.0, 0.0, 0.0, 0.0, 0.0, 0.0],   -500.0],
		["emission-only (no light)",     1.0,  0.0,  1.0,   1.0,  -1.0, -1000.0],
		["UNSHADED (no light)",          1.0,  0.0,  1.0,   0.0, -1.0, -1000.0],
	]

	for c in cases:
		await _measure(c)

	print("probe done")
	quit(0)

## c = [label, albedo(-1 keep), metallic(-1 keep), roughness(-1 keep), shading(-1 keep),
##      light cfg (-1 = none | [energy, range, attenuation, lx, ly, lz]), sphere_z]
func _measure(c: Array) -> void:
	var label: String = c[0]
	var albedo: float = c[1]
	var metallic: float = c[2]
	var roughness: float = c[3]
	var shading: int = c[4]
	var light_cfg = c[5]
	var sphere_z: float = c[6]

	# Tear down any previous instance.
	for child in root.get_children():
		root.remove_child(child)
		child.queue_free()
	for _i in 2:
		await process_frame

	var sphere := MeshInstance3D.new()
	var mesh := SphereMesh.new()
	mesh.radius = 20.0
	mesh.height = 40.0
	mesh.radial_segments = 32
	mesh.rings = 16
	sphere.mesh = mesh
	var mat := StandardMaterial3D.new()
	if albedo >= 0.0:
		mat.albedo_color = Color(albedo, albedo, albedo, 1.0)
	if metallic >= 0.0:
		mat.metallic = metallic
	if roughness >= 0.0:
		mat.roughness = roughness
	if shading >= 0:
		mat.shading_mode = shading
	if label.begins_with("emission"):
		# Does a shaded material show emission at all in this build?
		mat.emission_enabled = true
		mat.emission = Color(1.0, 1.0, 1.0, 1.0)
		mat.emission_energy_multiplier = 1.0
	sphere.material_override = mat
	sphere.position = Vector3(0.0, 0.0, sphere_z) # camera looks down -Z
	root.add_child(sphere)

	var cam := Camera3D.new()
	cam.projection = Camera3D.PROJECTION_PERSPECTIVE
	cam.fov = 60.0
	cam.near = 0.05
	cam.far = 5000.0
	root.add_child(cam)
	cam.current = true

	if light_cfg is Array:
		var light := OmniLight3D.new()
		light.light_energy = float(light_cfg[0])
		light.omni_range = float(light_cfg[1])
		light.omni_attenuation = float(light_cfg[2])
		light.position = Vector3(float(light_cfg[3]), float(light_cfg[4]), float(light_cfg[5]))
		root.add_child(light)

	for _i in 6:
		await process_frame

	var img: Image = root.get_texture().get_image()
	if img == null:
		print("  %-34s  FAIL (no image)" % label)
		return

	# The sphere is a disc at viewport centre. Measure ITS pixels only:
	# sample the centre region and report peak luminance + how many sampled
	# pixels are bright (> 1.5). Background here is this build's grey (~0.9
	# summed rgb), so bright = sphere actually lit white.
	var w := img.get_width()
	var h := img.get_height()
	var cx := w / 2
	var cy := h / 2
	var peak := 0.0
	var bright := 0
	var n := 0
	for dy in range(-30, 31, 3):
		for dx in range(-30, 31, 3):
			var col: Color = img.get_pixel(cx + dx, cy + dy)
			var lum := col.r + col.g + col.b
			n += 1
			peak = maxf(peak, lum)
			if lum > 1.5: # white sphere reads ~3.0; grey bg reads ~0.9
				bright += 1
	print("  %-34s  peak %.3f  bright %d/%d" % [label, peak, bright, n])

	if label.begins_with("emission"):
		img.save_png(OUT_DIR + "/probe_emission.png")