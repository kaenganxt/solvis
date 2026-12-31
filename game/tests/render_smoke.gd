extends SceneTree
## M5 rendering smoke test — the visual counterpart to m5_check.gd.
##
## m5_check.gd verifies structure/math with the DUMMY rendering driver (no
## pixels are ever rasterized). This script instead runs a REAL rendering
## backend — OpenGL3 over Xvfb + Mesa's llvmpipe software rasterizer — so the
## solar system is actually drawn, then captures the viewport to PNGs.
##
## It exists to catch the bug class headless verification cannot: materials or
## lighting that wash out / go black, ImmediateMesh orbit lines that don't draw,
## Label3D billboards that don't face the camera, camera framing that clips
## everything, or a renderer that silently falls back to the dummy driver.
##
## Three views are captured:
##   solar_system.png  — the scene's default framing (inner orbits + Sun);
##                       planets read as a few pixels' coloured dots here —
##                       at solar-system scale that is physically honest, and
##                       the labels carry identification.
##   earth_closeup.png — camera parked ~50 units off Earth, so planets, labels
##                       and the Moon's geocentric orbit line are resolvable
##                       at readable size (Earth ~78 px across here).
##   earth_follow.png  — M7 follow mode: an animated focus transition onto
##                       Earth at 80 u, then the spring settle — proves the
##                       rig glides the camera in and parks it looking at the
##                       body (transition + spring + look_at, real frames).
##
## Run (Xvfb + software GL; see docs/architecture.md §6):
##   LIBGL_ALWAYS_SOFTWARE=1 xvfb-run -a -s "-screen 0 1600x900x24" \
##     godot --path game --display-driver x11 --rendering-driver opengl3 \
##     --script res://tests/render_smoke.gd
##
## Exit 0 = both frames rasterized and saved. Exit 1 = a frame was empty or the
## renderer did not engage.

const Mock := preload("res://scripts/mock_ephemeris.gd")
const MockProviderScript := preload("res://scripts/mock_ephemeris_provider.gd")

const OUT_DIR := "/tmp/opencode/solvis-render"

var _sys = null # SolarSystem3D instance (untyped: dynamic dispatch, as in m5_check)

func _initialize() -> void:
	print("=== M5 rendering smoke test (real GL backend) ===")

	var scene := load("res://scenes/SolarSystem3D.tscn")
	if scene == null:
		print("  FAIL  scene did not load")
		quit(1)
		return

	_sys = scene.instantiate()
	# M11: inject the mock provider through the harness seam BEFORE the tree —
	# the app path now auto-selects the backend when the GDExtension is
	# registered, and the smoke frame must stay deterministic/offline.
	_sys.set_provider(MockProviderScript.new())
	root.add_child(_sys)

	# Let the tree wire up (_ready fires on the first frame) and the renderer
	# draw several frames so the camera/matrices settle.
	for _i in 10:
		await process_frame
	if _sys.get_body_node(Mock.SUN) == null:
		_sys.call("_ready") # fallback: build manually if _ready() didn't fire
		for _j in 4:
			await process_frame

	# The rig's active camera must be the viewport's current camera so the
	# frame is rendered through it (report if it was not already current).
	var cam = _sys.active_camera() # M7: untyped dynamic call on the scene
	if cam != null:
		if not cam.current:
			print("  NOTE  camera.current was false; enabling it so the frame renders through it")
			cam.current = true
			for _k in 4:
				await process_frame
		print("  camera  %s  fov %.1f  current=%s" % [str(cam.position), cam.fov, str(cam.current)])

	# View 1 — the scene's default framing.
	var ok_default := await _capture("solar_system")

	# View 2 — Earth close-up. Park the camera a short distance off Earth along
	# +Z; the camera looks down -Z, so Earth (and the Moon's geocentric orbit)
	# sit directly in the view frustum and are resolvable on screen.
	var earth: Vector3 = _sys._state_units(Mock.EARTH) # explicit type: := cannot infer through the untyped _sys
	_sys._set_camera_position_units(earth + Vector3(0.0, 0.0, 50.0))
	for _m in 6:
		await process_frame
	var ok_closeup := await _capture("earth_closeup")

	# View 3 — M7 follow mode: animated focus onto Earth at 80 u. The rig
	# glides the camera from the parked close-up spot (the transition + spring
	# run on real frames), then parks it looking at Earth; the Moon's geocentric
	# orbit ring must stay resolvable at the new distance.
	var ok_follow := false
	var rig = _sys.get_node_or_null("CameraRig")
	if rig != null:
		rig.follow_body(Mock.EARTH, 80.0, true)
		for _n in 90: # transition is 0.8 s wall-clock; 90 frames cover 1.5 s+ at 60 fps
			await process_frame
		ok_follow = await _capture("earth_follow")
	else:
		print("  FAIL  no CameraRig child — follow view not captured")

	print("")
	if ok_default and ok_closeup and ok_follow:
		print("RENDER OK: all views rasterized real pixels via the GL backend")
		quit(0)
	else:
		print("RENDER ISSUE: a view was empty/black or failed to save")
		quit(1)

## Grab the rendered viewport, report simple stats, and save it as <name>.png.
## Returns true if a non-trivial frame was captured and written.
func _capture(name: String) -> bool:
	var img: Image = root.get_texture().get_image()
	if img == null:
		print("  FAIL  %s: viewport texture returned no image" % name)
		return false

	var w := img.get_width()
	var h := img.get_height()
	var sampled := 0
	var lit := 0 # pixels clearly brighter than the background floor
	var maxlum := 0.0
	var step := 8
	for y in range(0, h, step):
		for x in range(0, w, step):
			var c: Color = img.get_pixel(x, y)
			var lum := c.r + c.g + c.b
			sampled += 1
			if lum > 1.0: # bodies / orbit lines read brighter than the black floor
				lit += 1
			maxlum = maxf(maxlum, lum)
	var lit_pct := 0.0
	if sampled > 0:
		lit_pct = 100.0 * float(lit) / float(sampled)

	DirAccess.make_dir_recursive_absolute(OUT_DIR)
	var path := OUT_DIR + "/" + name + ".png"
	var save_err := img.save_png(path)
	if save_err != OK:
		print("  FAIL  %s: could not save screenshot (code %d)" % [name, save_err])
		return false

	print("  saved %-18s %dx%d  lit %.2f%%  peak lum %.3f" % [name + ".png", w, h, lit_pct, maxlum])
	# A real frame has at least some clearly-lit pixels (a body or orbit line);
	# an all-background frame would have ~0.
	return lit > 0
