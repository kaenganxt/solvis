extends SceneTree
## M7 headless verification harness (CHANGELOG.md, M7 "Camera rig"): structure,
## follow/free modes, spring smoothing, animated focus transitions, the camera
## HUD panel, and scale handling at the extremes — all pure logic/structure,
## no pixels (render_smoke.gd covers the visual side of the rig).
##
##   (a) CameraRig.tscn structure: rig + follow "Camera" + "FreeCamera"
##       (Camera3D, fov 60 / near 0.05 / far 300 000 — D90 resized it from
##       200 000 for the wall-clock opening epoch), follow camera current
##       at startup; the scene binds its `_state_units` as the rig's body
##       provider (rig.body_position == scene._state_units).
##   (b) Standalone rig (fake provider): follow-snap lands the camera exactly
##       on body + view_dir*distance, with view_dir snapped to the constant
##       ecliptic elevation (FOLLOW_ELEVATION_DEG over the scene X–Y plane);
##       the critically damped spring converges onto a target that MOVES
##       (body drift with the sim clock); negative ids (Voyager 1 = -31)
##       track as real targets (parked sentinel compared with ==, not < 0).
##   (c) Animated focus transitions: smoothstep approach is monotonic, lands
##       on the target, then hands the camera to the spring.
##   (d) Free camera (ecliptic frame): mode switch flips `current` with
##       position/orientation continuity (forward axis re-expressed as ecliptic
##       yaw about +Z + pitch toward +Z — Godot's +Y up lies IN the plane);
##       move_free is full 3D FLIGHT movement (pitched up, W climbs out of
##       the ecliptic — D72 superseded D68's floor projection);
##       apply_look rotates yaw/pitch (pitch clamped at ±89°); ESC hands
##       control back. (Mouse-look gating is capture-only; headless mouse_mode
##       is a no-op — probe-verified — so capture state is printed, not asserted.)
##   (e) SolarSystem3D integration: rig + CameraUI children; opening framing
##       (0, 600, 1290) parked and FRAME-STABLE; focus_body(Earth) lands the
##       camera OUTSIDE Earth at its focus standoff (the m5 invariant, now
##       through the rig); orbit meshes survive camera moves (translate, not
##       rebuild); camera_moved re-anchors bodies + orbit-line offsets; panel
##       wiring (mode toggle, distance slider, target readout, no-signal sync).
##   (f) Scale at extremes: distance clamps [0, 10 000 u]; focus/zoom snap on
##       ALL 12 catalog bodies; far plane covers 2× the Pluto-range geometry;
##       camera parked at Pluto at max zoom keeps every body local position
##       finite and float32-sane (< 1e6 units).
##
## Run:  timeout 60 godot --headless --path game --script res://tests/m7_check.gd
## Exit code 0 = every check passed.
##
## Scene/rig internals are reached through plain (untyped) vars — same
## convention as m5_check/m6_check (the global-script-class cache is empty
## for headless runs).

const Mock := preload("res://scripts/mock_ephemeris.gd")
const MockProviderScript := preload("res://scripts/mock_ephemeris_provider.gd")

var _pass := 0
var _fail := 0
var _skip := 0

func _initialize() -> void:
	print("=== M7 headless verification ===")

	# (a) rig structure + scene provider binding.
	await _test_rig_structure()

	# (b)-(d) standalone rig: spring / transitions / free camera.
	var rig_scene = load("res://scenes/CameraRig.tscn")
	if rig_scene == null:
		_check(false, "CameraRig.tscn loads")
		_finish()
		return
	var fake := _FakeBodies.new()
	var rig = rig_scene.instantiate() # untyped: dynamic calls below (rig methods)
	root.add_child(rig)
	await process_frame
	if rig.get("_camera") == null:
		rig.call("_ready") # fallback: build manually if _ready() didn't fire
	rig.bind_body_provider(Callable(fake, "pos"))
	_test_spring(rig, fake)
	_test_transition(rig, fake)
	_test_free_camera(rig)

	# (e) scene integration.
	await _test_scene_integration()

	# (f) scale at extremes (reuses the scene instance from (e), last).
	# NB: _test_extremes awaits process_frame internally — it MUST be awaited
	# here (an unawaited async call abandons its tail: the final two checks
	# would silently never run).
	await _test_extremes()

	_finish()

func _finish() -> void:
	print("")
	print("M7 result: %d passed, %d failed, %d skipped" % [_pass, _fail, _skip])
	if _fail == 0:
		print("ALL CHECKS PASSED")
		quit(0)
	else:
		print("FAILURES PRESENT")
		quit(1)

# --- assertion helper ---------------------------------------------------------

func _check(cond: bool, msg: String) -> void:
	if cond:
		_pass += 1
		print("  PASS  ", msg)
	else:
		_fail += 1
		print("  FAIL  ", msg)

# --- fake body provider for the standalone rig -----------------------------------

class _FakeBodies:
	var _pos := {}
	func set_pos(id: int, p: Vector3) -> void:
		_pos[id] = p
	func pos(id: int) -> Vector3:
		return _pos.get(id, Vector3.ZERO)

# --- (a) rig structure ------------------------------------------------------------

func _test_rig_structure() -> void:
	print("--- (a) CameraRig.tscn structure + scene provider ---")
	var scene = load("res://scenes/SolarSystem3D.tscn")
	_check(scene != null, "SolarSystem3D.tscn loads")
	if scene == null:
		return
	var sys = scene.instantiate()
	# M11: inject the mock provider through the harness seam BEFORE the tree —
	# the app path now auto-selects the backend when the GDExtension is
	# registered, and no gate may spawn the Horizons worker or touch the network.
	sys.set_provider(MockProviderScript.new())
	root.add_child(sys)
	await process_frame
	if sys.get_body_node(Mock.SUN) == null:
		sys.call("_ready") # fallback: build manually if _ready() didn't fire
	if sys.get_body_node(Mock.SUN) == null:
		_check(false, "scene built (body nodes present)")
		return
	_check(true, "scene built (body nodes present)")

	var rig = sys.get_node_or_null("CameraRig")
	_check(rig != null, "CameraRig child present")
	if rig == null:
		return
	var cam = rig.get_node_or_null("Camera")
	var free_cam = rig.get_node_or_null("FreeCamera")
	_check(cam is Camera3D and free_cam is Camera3D, "rig owns Camera + FreeCamera (Camera3D)")
	if cam is Camera3D:
		_check(absf(cam.fov - 60.0) < 1e-6 and absf(cam.near - 0.05) < 1e-9
			and cam.far >= 150000.0,
			"follow camera perspective fov 60 / near 0.05 / far %s" % str(cam.far))
	if free_cam is Camera3D:
		_check(absf(free_cam.fov - 60.0) < 1e-6 and absf(free_cam.near - 0.05) < 1e-9
			and free_cam.far >= 150000.0,
			"free camera matches the follow camera's projection")
	_check(cam.current == true and free_cam.current == false,
		"follow camera is the viewport's current camera at startup")

	# Provider binding: the rig pulls body positions from the scene.
	var from_rig: Vector3 = rig.body_position(Mock.EARTH) # untyped rig -> dynamic
	var from_scene: Vector3 = sys._state_units(Mock.EARTH) # explicit type: := cannot infer
	_check(from_rig.distance_to(from_scene) < 1e-6,
		"rig body provider mirrors the scene (_state_units): gap %s" % str(from_rig.distance_to(from_scene)))

# --- (b) follow snap + spring ------------------------------------------------------

func _test_spring(rig, fake) -> void:
	print("--- (b) follow snap + critically damped spring ---")
	fake.set_pos(Mock.EARTH, Vector3(100.0, 0.0, 0.0))
	rig.snap_camera_to(Vector3(500.0, 300.0, 400.0))
	_check(rig.get("follow_id") == -1, "snap_camera_to parks with no follow target")

	# Snap: camera lands exactly on body + view_dir * distance. view_dir is
	# NOT simply normalize(camera - body): every follow session snaps its
	# elevation to FOLLOW_ELEVATION_DEG over the ecliptic (scene X–Y) plane,
	# keeping the azimuth of the approach — the constant viewing angle the
	# users asked for. Parked at (500, 300, 400), Earth at (100, 0, 0):
	# azimuth atan2(300, 400), elevation FOLLOW_ELEVATION_DEG (35°).
	rig.follow_body(Mock.EARTH, 100.0, false)
	var body: Vector3 = fake.pos(Mock.EARTH)
	var cam: Vector3 = rig.get("_camera").position
	var view: Vector3 = (cam - body).normalized()
	var el: float = rad_to_deg(asin(clampf(view.z, -1.0, 1.0)))
	_check(absf(el - float(rig.FOLLOW_ELEVATION_DEG)) < 1e-3,
		"follow view snaps to the constant ecliptic elevation (%.2f deg)" % el)
	var az: float = atan2(view.y, view.x)
	_check(absf(az - atan2(300.0, 400.0)) < 1e-3,
		"elevation snap preserves the approach azimuth (%.2f rad)" % az)
	var target: Vector3 = body + view * 100.0
	_check(cam.distance_to(target) < 1e-4,
		"follow snap lands on body + dir*distance (gap %s)" % str(cam.distance_to(target)))

	# Distance 0 = ride the body (rig-level contract, kept for the slider's
	# lower edge): camera exactly on the body, orientation untouched.
	rig.follow_body(Mock.EARTH, 0.0, false)
	cam = rig.get("_camera").position
	_check(cam.distance_to(body) < 1e-4,
		"distance-0 follow rides the body exactly (gap %s)" % str(cam.distance_to(body)))

	# Spring convergence onto a target the SIM CLOCK MOVES: snap, tick, drift
	# the body, tick again — a critical damper (omega 8) settles in ~0.5 s, so
	# 150 explicit 1/60 s ticks (2.5 s) leave it sub-metre from the target.
	fake.set_pos(Mock.EARTH, Vector3(200.0, 50.0, 0.0))
	rig.follow_body(Mock.EARTH, 100.0, false) # snap against the new spot
	var dir2: Vector3 = (rig.get("_camera").position - fake.pos(Mock.EARTH)).normalized()
	for i in 75:
		rig.step_follow(1.0 / 60.0)
	fake.set_pos(Mock.EARTH, Vector3(150.0, 20.0, 30.0)) # the clock drifts it
	var drift_target: Vector3 = fake.pos(Mock.EARTH) + dir2 * 100.0
	for i in 150:
		rig.step_follow(1.0 / 60.0)
	cam = rig.get("_camera").position
	_check(cam.distance_to(drift_target) < 1.0,
		"spring chases a clock-drifted body (gap %s u after 2.5 s)" % str(cam.distance_to(drift_target)))

	# Clamping: the slider-facing setter is defence in depth.
	rig.set_follow_distance(1e9)
	_check(float(rig.get("follow_distance")) <= 10000.0 + 1e-6,
		"set_follow_distance clamps to MAX (10000 u)")
	rig.set_follow_distance(-5.0)
	_check(float(rig.get("follow_distance")) >= 0.0,
		"set_follow_distance clamps to MIN (0 u)")

	# Negative ids are REAL targets (mock Voyager 1 = -31): the parked
	# sentinel is compared with ==, never < 0 — the spring must track the
	# body (the old `< 0` check treated -31 as parked: jump-only, no
	# follow, HUD "no target"; user-reported).
	fake.set_pos(Mock.VOYAGER1, Vector3(50.0, 25.0, 10.0))
	rig.follow_body(Mock.VOYAGER1, 50.0, false)
	_check(int(rig.get("follow_id")) == Mock.VOYAGER1,
		"negative id (-31) is a real follow target, not 'parked'")
	var vdir: Vector3 = (rig.get("_camera").position - fake.pos(Mock.VOYAGER1)).normalized()
	fake.set_pos(Mock.VOYAGER1, Vector3(200.0, 100.0, 0.0)) # the clock drifts it
	for i in 60:
		rig.step_follow(1.0 / 60.0)
	var vcam: Vector3 = rig.get("_camera").position
	var vtarget: Vector3 = fake.pos(Mock.VOYAGER1) + vdir * 50.0
	_check(vcam.distance_to(vtarget) < 1.0,
		"spring tracks a negative-id body (Voyager 1 = -31, gap %s u)" % str(vcam.distance_to(vtarget)))

# --- (c) animated focus transitions -------------------------------------------------

func _test_transition(rig, fake) -> void:
	print("--- (c) animated focus transitions ---")
	fake.set_pos(Mock.EARTH, Vector3(100.0, 0.0, 0.0))
	rig.snap_camera_to(Vector3(0.0, 0.0, 800.0))
	rig.follow_body(Mock.EARTH, 120.0, true)
	_check(bool(rig.get("_transition_active")), "animated follow starts a transition")

	# The transition target uses the rig's elevation-snapped view direction
	# (read from the rig — the snap itself is asserted in (b)).
	var body: Vector3 = fake.pos(Mock.EARTH)
	var dir: Vector3 = rig.get("_offset_dir") # untyped: the snapped view dir
	var target: Vector3 = body + dir * 120.0
	var cam: Vector3 = rig.get("_camera").position
	var d_start: float = cam.distance_to(target)
	rig.step_transition(0.2) # u = 0.25, smoothstep ease = 0.15625
	cam = rig.get("_camera").position
	var d_mid: float = cam.distance_to(target)
	_check(d_mid < d_start and d_mid > 0.0,
		"transition moves toward the target (%.1f -> %.1f u)" % [d_start, d_mid])
	rig.step_transition(0.2) # u = 0.5, ease = 0.5 — monotonic half-way
	cam = rig.get("_camera").position
	var d_half: float = cam.distance_to(target)
	_check(d_half < d_mid,
		"smoothstep approach is monotonic (%.1f -> %.1f u)" % [d_mid, d_half])
	rig.step_transition(0.4) # u = 1.0 — lands, hands over to the spring
	cam = rig.get("_camera").position
	_check(cam.distance_to(target) < 1e-3 and not bool(rig.get("_transition_active")),
		"transition lands on the target and ends (gap %s)" % str(cam.distance_to(target)))

	# The spring takes over from the landing spot: nudge the fake body and
	# converge again.
	fake.set_pos(Mock.EARTH, Vector3(100.0, 60.0, 0.0))
	for i in 150:
		rig.step_follow(1.0 / 60.0)
	cam = rig.get("_camera").position
	var new_target: Vector3 = fake.pos(Mock.EARTH) + dir * 120.0
	_check(cam.distance_to(new_target) < 1.0,
		"spring continues after the transition (gap %s u)" % str(cam.distance_to(new_target)))

# --- (d) free camera -----------------------------------------------------------------

func _test_free_camera(rig) -> void:
	print("--- (d) free camera (ecliptic frame: modes, flight movement, mouse look, ESC) ---")
	rig.snap_camera_to(Vector3(0.0, 0.0, 800.0))
	var follow_cam = rig.get("_camera")
	# Deterministic start: park the follow camera LEVEL over the ecliptic
	# (looking along scene +X, up = the ecliptic normal +Z), so the
	# continuity extraction into ecliptic yaw/pitch is exactly assertable.
	follow_cam.look_at(Vector3(1.0, 0.0, 800.0), Vector3(0.0, 0.0, 1.0))
	rig.set_mode("free")
	_check(rig.get("mode") == "free", "set_mode(free) flips the mode")
	var free_cam = rig.get("_free_camera")
	_check(free_cam.current == true and follow_cam.current == false,
		"free camera is current, follow camera is not")
	var pos: Vector3 = free_cam.position
	_check(pos.distance_to(Vector3(0.0, 0.0, 800.0)) < 1e-6,
		"free camera inherits the parked spot (continuity, no view jump)")

	# Orientation continuity: the old basis's forward axis (scene +X here)
	# re-expresses as ecliptic yaw 0 / pitch 0 — yaw about the +Z normal,
	# pitch toward +Z (NOT Godot's +Y, which lies IN the ecliptic).
	_check(absf(float(rig.get("_yaw"))) < 1e-5 and absf(float(rig.get("_pitch"))) < 1e-5,
		"level ecliptic view extracts to yaw 0 / pitch 0")
	var fwd0: Vector3 = free_cam.basis * Vector3(0.0, 0.0, -1.0)
	_check(fwd0.distance_to(Vector3(1.0, 0.0, 0.0)) < 1e-5,
		"free camera keeps the inherited forward axis (%s)" % str(fwd0))

	# Mouse look: dragging right (screen +x) DEcreases yaw, swinging the
	# forward axis toward -Y — the ecliptic "right" of a +X view.
	# D90: a pure rotation must also announce itself via `camera_rotated` —
	# `camera_moved`'s position guard stays silent for a look, so the scene's
	# label re-placement rides this signal.
	var rotations := [0]
	rig.camera_rotated.connect(func(): rotations[0] += 1)
	var yaw0: float = float(rig.get("_yaw"))
	rig.apply_look(100.0, 0.0)
	var fwd: Vector3 = free_cam.basis * Vector3(0.0, 0.0, -1.0)
	_check(absf(float(rig.get("_yaw")) - (yaw0 - 100.0 * float(rig.MOUSE_LOOK_SENSITIVITY))) < 1e-9,
		"apply_look right-turns the ecliptic yaw (%.4f rad)" % float(rig.get("_yaw")))
	_check(fwd.y < -0.2 and absf(fwd.z) < 1e-5,
		"right-turn swings the forward axis toward -Y, level (y %.3f z %.3f)" % [fwd.y, fwd.z])
	_check(rotations[0] == 1, "apply_look emits camera_rotated for a real rotation")

	# FLIGHT movement: pitch up 0.25 rad, then one second of W (local -Z)
	# flies along the view direction in FULL 3D — the camera CLIMBS out of
	# the ecliptic plane (z delta > 0) at the base speed (headless Shift is
	# not pressed, so the speed is the deterministic base).
	rig.apply_look(0.0, -100.0) # pitch += 0.25 rad toward the ecliptic normal
	var before: Vector3 = free_cam.position
	rig.move_free(Vector3(0.0, 0.0, -1.0), 1.0)
	var moved: Vector3 = free_cam.position - before
	_check(moved.z > 0.1,
		"pitched-up W climbs out of the ecliptic (z delta %s)" % str(moved.z))
	_check(absf(moved.length() - float(rig.FREE_MOVE_SPEED)) < 1e-3,
		"move_free(W, 1 s) flies the base speed along the view (%s u)" % str(moved.length()))

	# Pitch clamp at +89°: the forward axis tilts toward the ecliptic normal
	# (scene +Z), never past vertical (look_at-style gimbal guard).
	rig.apply_look(0.0, -1e6)
	_check(absf(float(rig.get("_pitch")) - float(rig.MAX_PITCH)) < 1e-3,
		"pitch clamps at +89 deg (look_at-style gimbal guard)")
	fwd = free_cam.basis * Vector3(0.0, 0.0, -1.0)
	_check(fwd.z > 0.9,
		"clamped pitch points the forward axis at the ecliptic normal (z %.3f)" % fwd.z)
	# Zero delta (yaw unchanged, pitch already at the clamp): no announcement —
	# the scene's label re-placement stays frame-stable (D55 discipline).
	rig.apply_look(0.0, 0.0)
	_check(rotations[0] == 3,
		"two real looks emitted twice; apply_look(0, 0) emits nothing (%d)" % rotations[0])

	# ESC hands control back to follow mode (capture release hatch).
	var esc := InputEventKey.new()
	esc.keycode = KEY_ESCAPE
	esc.pressed = true
	rig._unhandled_input(esc)
	_check(rig.get("mode") == "follow", "ESC in free mode returns to follow")
	_check(rig.get("_camera").current == true, "follow camera is current again")

	# Mouse-look gating: headless mouse_mode is VISIBLE and the setter is a
	# no-op here (probe-verified), so a raw motion event is correctly ignored.
	var mm := InputEventMouseMotion.new()
	mm.relative = Vector2(10.0, 5.0)
	var basis_before: Basis = free_cam.basis
	rig._unhandled_input(mm)
	print("  NOTE  mouse-look events are capture-gated; headless mouse_mode stays %s (no-op setter)" % str(Input.mouse_mode))
	_check(free_cam.basis == basis_before or Input.mouse_mode == Input.MOUSE_MODE_CAPTURED,
		"un-captured mouse motion does not rotate the free camera")

# --- (e) scene integration -------------------------------------------------------------

var _sys # reused by (f): the SolarSystem3D instance from (e)

func _test_scene_integration() -> void:
	print("--- (e) SolarSystem3D scene integration ---")
	var scene = load("res://scenes/SolarSystem3D.tscn")
	if scene == null:
		_check(false, "SolarSystem3D.tscn loads (again)")
		return
	_sys = scene.instantiate()
	# M11: inject the mock provider through the harness seam BEFORE the tree —
	# the app path now auto-selects the backend when the GDExtension is
	# registered, and no gate may spawn the Horizons worker or touch the network.
	_sys.set_provider(MockProviderScript.new())
	root.add_child(_sys)
	await process_frame
	if _sys.get_body_node(Mock.SUN) == null:
		_sys.call("_ready")
	if _sys.get_body_node(Mock.SUN) == null:
		return

	var rig = _sys.get_node_or_null("CameraRig")
	var ui = _sys.get_node_or_null("CameraUI")
	_check(rig != null and ui != null, "CameraRig and CameraUI children exist")
	if rig == null or ui == null:
		return

	# 1. Opening state: parked on the default framing, nothing tracked, and
	#    FRAME-STABLE across frames (spring idle, clock paused — D55 discipline).
	var cam: Vector3 = _sys.active_camera().position
	_check(cam.distance_to(Vector3(0.0, 600.0, 1290.0)) < 1e-6,
		"opening framing parked at (0, 600, 1290) (got %s)" % str(cam))
	_check(int(rig.get("follow_id")) == -1, "opening state tracks no body")
	for i in 5:
		await process_frame
	_check(_sys.active_camera().position.distance_to(cam) < 1e-6,
		"parked camera is frame-stable (no spring drift while untracked)")

	# 2. focus_body(Earth): the camera lands OUTSIDE Earth at its focus
	#    standoff (radius × FOCUS_RADIUS_FACTOR, floored at FOCUS_MIN_DISTANCE)
	#    — never inside the sphere (the old distance-0 focus did). Earth
	#    renders at 3.19 u, so the 20 u floor is what lands it.
	_sys.focus_body(Mock.EARTH)
	var earth_local: Vector3 = _sys.get_body_node(Mock.EARTH).position
	var earth_r: float = _sys.get_body_node(Mock.EARTH).mesh.radius
	var focus_d: float = float(rig.get("follow_distance"))
	_check(absf(earth_local.length() - focus_d) < 1e-2,
		"focus_body(Earth): Earth local sits at the focus standoff (%s u)" % str(earth_local.length()))
	var earth_global: Vector3 = _sys.get_body_node(Mock.EARTH).global_position
	var cam_global: Vector3 = _sys.active_camera().global_position
	_check(earth_global.distance_to(cam_global) > earth_r,
		"focused camera sits OUTSIDE Earth (gap %s u > radius %s u)"
		% [str(earth_global.distance_to(cam_global)), str(earth_r)])
	_check(int(rig.get("follow_id")) == Mock.EARTH and absf(focus_d - 20.0) < 1e-6,
		"focus_body(Earth) lands at the 20 u floor: follow_id=Earth, distance 20")

	# 3. Orbit meshes survive camera moves (M7 translates them instead of
	#    re-sampling — still exactly one surface, 257 verts, no duplicates).
	var mesh = _sys.get_orbit_mesh(Mock.EARTH)
	_check(mesh != null and mesh.get_surface_count() == 1
		and mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX].size() == 257,
		"orbit mesh intact after focus moves (1 surface, 257 verts)")

	# 4. camera_moved re-anchors: parking the camera elsewhere shifts body
	#    locals AND the orbit-line node offsets by the same delta.
	var nodes = _sys.get("_orbit_nodes") # untyped private dict
	var earth_node = nodes.get(Mock.EARTH)
	var offset_before: Vector3 = earth_node.position
	var prev_units: Vector3 = _sys.camera_position_units()
	rig.snap_camera_to(Vector3(0.0, 600.0, 1290.0))
	var delta: Vector3 = _sys.camera_position_units() - prev_units
	_check(_sys.camera_position_units().distance_to(Vector3(0.0, 600.0, 1290.0)) < 1e-6,
		"snap_camera_to parks the rig camera (re-anchor fired)")
	_check(earth_node.position.distance_to(offset_before - delta) < 1e-4,
		"orbit line translated by -delta (no re-sample needed)")
	var earth_state: Vector3 = _sys._state_units(Mock.EARTH)
	var earth_pos: Vector3 = _sys.get_body_node(Mock.EARTH).position
	_check(earth_pos.distance_to(earth_state - _sys.camera_position_units()) < 1e-3,
		"body locals recomputed against the new anchor")

	# 4b. Mouse look re-places the labels (D90): a pure rotation never fires
	#     camera_moved (position-gated), but camera_rotated does — the labels
	#     ride screen-up of the FREE camera's basis while free mode is active.
	rig.set_mode("free")
	var sun_label: Label3D = _sys.get_body_label(Mock.SUN)
	var label_before: Vector3 = sun_label.position
	rig.apply_look(200.0, -100.0) # yaw -0.5 rad + pitch +0.25 rad
	_check(sun_label.position.distance_to(label_before) > 1e-3,
		"mouse look re-places the labels (camera_rotated wiring, D90)")
	rig.set_mode("follow")
	_sys._refresh_positions() # labels re-place against the follow camera again

	# 5. Panel wiring — button -> rig, rig -> widgets (no-signal sync, D56).
	var btn = ui.get("_mode_button")
	var slider = ui.get("_distance_slider")
	var label = ui.get("_target_label")
	ui.call("_on_mode_toggled", true) # user clicks "Free camera"
	_check(rig.get("mode") == "free" and slider.editable == false and btn.is_pressed(),
		"mode button drives the rig and locks the distance slider (editable=false)")
	rig.set_mode("follow") # rig-driven switch back (harness path)
	_check(btn.is_pressed() == false,
		"rig-driven mode change syncs the button (no signal re-entry)")

	ui.call("_on_distance_changed", 2.0) # log10 slider: 2.0 -> 100 u
	_check(absf(float(rig.get("follow_distance")) - 100.0) < 1e-6,
		"distance slider maps log10 value -> units (2.0 -> 100 u)")

	_sys.focus_body(Mock.EARTH) # follow_changed: focus standoff, NOT riding
	_check(absf(float(slider.value) - log(20.0) / 2.3025850929933682) < 0.01
		and String(label.text).contains("Earth") and not String(label.text).contains("riding"),
		"focus at 20 u syncs slider to log10(20)~1.30 and names Earth (got '%s')" % label.text)
	rig.follow_body(Mock.EARTH, 100.0, false)
	_check(absf(float(slider.value) - 2.0) < 1e-6 and String(label.text).contains("Earth"),
		"follow at 100 u syncs slider (2.0) and names the target (got '%s')" % label.text)
	rig.follow_body(Mock.VOYAGER1, 50.0, false) # negative id: real target, not "parked"
	_check(String(label.text).contains("Voyager 1") and not String(label.text).contains("parked"),
		"negative-id target (Voyager 1 = -31) is named, never 'parked' (got '%s')" % label.text)

# --- (f) scale at extremes --------------------------------------------------------------

func _test_extremes() -> void:
	print("--- (f) scale handling at the extremes ---")
	if _sys == null or _sys.get_body_node(Mock.SUN) == null:
		_check(false, "scene available for the extremes group")
		return
	var rig = _sys.get_node_or_null("CameraRig")
	if rig == null:
		return
	var cam = _sys.active_camera()

	# 1. Far plane covers 2x the outermost-body range at the CURRENT epoch
	#    (camera-relative: the worst |body - camera| is bounded by ~2x the
	#    farthest body's heliocentric distance). D90: the scene opens at the
	#    wall clock, so the outermost mock body is Voyager's linear drift
	#    (~102k u in 2026, ~147k u at the 1960 window edge — far 300 000
	#    covers 2x of the window worst case, not just the opening instant).
	var max_dist := 0.0
	for id in Mock.ORDER:
		var p: Vector3 = _sys._state_units(id) # explicit type: := cannot infer
		max_dist = maxf(max_dist, p.length())
	_check(cam.far > 2.0 * max_dist,
		"far plane %s covers 2x the outermost-body range (%s u)" % [str(cam.far), str(max_dist)])

	# 2. Focus-snap + zoom on EVERY catalog body: snap lands exactly on the
	#    body; zoom lands exactly at body + dir*10 000 u; no look_at crashes
	#    (the degenerate guards cover distance 0 and vertical directions).
	var snap_bad := []
	for id in Mock.ORDER:
		rig.follow_body(id, 0.0, false)
		var body: Vector3 = _sys._state_units(id)
		if _sys.active_camera().position.distance_to(body) > 1e-3:
			snap_bad.append(Mock.body_name(id))
		rig.follow_body(id, 10000.0, false)
		if _sys.active_camera().position.distance_to(body) < 9999.0:
			snap_bad.append("zoom " + Mock.body_name(id))
	_check(snap_bad.is_empty(),
		"focus-snap + max zoom exact on all %d bodies (bad: %s)"
		% [Mock.ORDER.size(), "none" if snap_bad.is_empty() else ", ".join(snap_bad)])

	# 3. Park at Pluto at max zoom: every body local stays finite and
	#    float32-sane — the camera-relative scheme's whole point at extremes.
	rig.follow_body(Mock.PLUTO, 10000.0, false)
	for i in 30:
		await process_frame # let any spring residue settle (target is static)
	var local_bad := []
	for id in Mock.ORDER:
		var p: Vector3 = _sys.get_body_node(id).position
		if not is_finite(p.x) or not is_finite(p.y) or not is_finite(p.z) or p.length() > 1e6:
			local_bad.append("%s %s" % [Mock.body_name(id), str(p.length())])
	_check(local_bad.is_empty(),
		"all body locals finite and < 1e6 u with the camera at Pluto+10k u (bad: %s)"
		% ("none" if local_bad.is_empty() else ", ".join(local_bad)))
	_check(_sys.camera_position_units().length() < 1e6,
		"camera anchor itself stays float32-sane (%s u)" % str(_sys.camera_position_units().length()))
