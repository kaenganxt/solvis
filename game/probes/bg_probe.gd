extends SceneTree
## One-off background probe: does WorldEnvironment + Environment clear the
## viewport to black in this Godot build? (Default clear is grey ~0.906
## summed rgb, per the lighting probe.)
##
## Run:
##   LIBGL_ALWAYS_SOFTWARE=1 xvfb-run -a -s "-screen 0 1600x900x24" \
##     godot --path game --display-driver x11 --rendering-driver opengl3 \
##     --script res://probes/bg_probe.gd

const OUT_DIR := "/tmp/opencode/solvis-render"

func _initialize() -> void:
	print("=== background probe (real GL backend) ===")
	await _measure("no environment (current default)", -1, Color(0, 0, 0))
	await _measure("BG_CLEAR_COLOR(0) black", 0, Color(0, 0, 0))
	await _measure("BG_COLOR(1) black", 1, Color(0, 0, 0))
	await _measure("BG_CLEAR_COLOR(0) grey ref", 0, Color(0.5, 0.5, 0.5))
	print("probe done")
	quit(0)

func _measure(label: String, mode: int, color: Color) -> void:
	for child in root.get_children():
		root.remove_child(child)
		child.queue_free()
	for _i in 2:
		await process_frame

	var cam := Camera3D.new()
	cam.projection = Camera3D.PROJECTION_PERSPECTIVE
	cam.fov = 60.0
	root.add_child(cam)
	cam.current = true

	if mode >= 0:
		var env := Environment.new()
		env.background_mode = mode
		env.background_color = color
		var we := WorldEnvironment.new()
		we.environment = env
		root.add_child(we)

	for _i in 6:
		await process_frame

	var img: Image = root.get_texture().get_image()
	if img == null:
		print("  %-34s  FAIL (no image)" % label)
		return
	# Corner pixel = pure background.
	var c: Color = img.get_pixel(5, 5)
	print("  %-34s  bg rgb (%.3f, %.3f, %.3f)" % [label, c.r, c.g, c.b])
	if label.begins_with("BG_CLEAR_COLOR(0) black"):
		img.save_png(OUT_DIR + "/bg_black.png")