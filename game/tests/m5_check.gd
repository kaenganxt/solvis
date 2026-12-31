extends SceneTree
## M5 headless verification harness ("verified with mock/static data first",
## CHANGELOG.md M5). Two groups — all pure logic / structure, no pixels:
##
##   (a) mock_ephemeris.gd — window shape (monotonic times, 6-float states),
##       Sun at origin, Earth ~1 AU, Moon bound to Earth. Interpolation is
##       NOT tested here: Rust owns it (solvis-core/src/interp.rs, covered by
##       `cargo test`), so the GDScript interp.gd port was removed (D58).
##   (b) SolarSystem3D.tscn — 12 bodies with node+label (EMB excluded: a
##       barycenter, not a body), SunLight + camera rig (M7: CameraRig.tscn
##       owns the follow/free cameras; this gate checks the rig's active
##       camera), orbit meshes (1 LINE_STRIP surface, 257 vertices, closed),
##       radius clamps, and the focus invariant (focus -> camera lands
##       OUTSIDE the body at its focus standoff).
##
## Run:  timeout 60 godot --headless --path game --script res://tests/m5_check.gd
## Exit code 0 = every check passed.
##
## NOTE: scene internals are reached through plain (untyped) vars — because
## static method resolution on the Node/Object base would fail at parse time,
## and `class_name SolarSystem3D` is not in the global-script-class cache for
## headless runs.

const Mock := preload("res://scripts/mock_ephemeris.gd")
const Sys := preload("res://scripts/solar_system.gd") # for KM_PER_UNIT / ORBIT_SAMPLES / MIN_RADIUS_UNITS
const MockProviderScript := preload("res://scripts/mock_ephemeris_provider.gd")

var _pass := 0
var _fail := 0

func _initialize() -> void:
	print("=== M5 headless verification ===")

	# (a) mock ephemeris shape (pure functions).
	_test_mock()

	# (b) scene structure (needs the tree; _ready fires on the first frame).
	await _test_scene()

	print("")
	print("M5 result: %d passed, %d failed" % [_pass, _fail])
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

# --- (a) mock ephemeris: window shape + physics sanity -------------------------------

func _test_mock() -> void:
	var mock := Mock.new()

	# Window layout mirrors the backend `window_snapshot` shape (D37/D40).
	var win: Dictionary = mock.window(Mock.EARTH)
	var times = win["times"]
	var states = win["states"]
	var n: int = int(win["count"])
	_check(bool(win["found"]) and n > 0, "Earth window found with samples")
	_check(int(times.size()) == n and int(states.size()) == n * 6,
		"window arrays sized consistently (times %d, states %d, count %d)"
		% [times.size(), states.size(), n])

	# Times strictly ascending, starting at J2000 with a 1-day planet step.
	var mono := true
	var step_ok := true
	for i in range(1, n):
		if float(times[i]) <= float(times[i - 1]):
			mono = false
		if i == 1 and absf(float(times[1]) - float(times[0]) - Mock.STEP_PLANET_DAYS) > 1e-9:
			step_ok = false
	_check(mono, "window times strictly ascending")
	_check(step_ok and absf(float(times[0]) - Mock.J2000) < 1e-9,
		"window starts at J2000 with a 1-day planet step")

	# States at sample stamps equal state_at exactly (window == generator).
	var st: PackedFloat64Array = Mock.state_at(Mock.EARTH, float(times[200]))
	var states_exact := true
	for c in 6:
		if absf(float(states[200 * 6 + c]) - float(st[c])) > 1e-9:
			states_exact = false
	_check(states_exact, "window states match state_at at sample stamps")

	# The Sun is fixed at the origin.
	var sun: PackedFloat64Array = Mock.state_at(Mock.SUN, Mock.J2000 + 123.0)
	var at_origin := true
	for c in 6:
		if float(sun[c]) != 0.0:
			at_origin = false
	_check(at_origin, "Sun stays at the origin")

	# Earth orbits within 0.9..1.1 AU across the window.
	var earth_ok := true
	var r_min := 1e18
	var r_max := 0.0
	for k in 21:
		var st2: PackedFloat64Array = Mock.state_at(Mock.EARTH, Mock.J2000 + float(k) * 19.0)
		var r := sqrt(float(st2[0]) * float(st2[0]) + float(st2[1]) * float(st2[1])
			+ float(st2[2]) * float(st2[2]))
		r_min = minf(r_min, r)
		r_max = maxf(r_max, r)
		if r / Mock.KM_PER_AU < 0.9 or r / Mock.KM_PER_AU > 1.1:
			earth_ok = false
	_check(earth_ok, "Earth stays 0.9..1.1 AU from the Sun (%.3f..%.3f AU)"
		% [r_min / Mock.KM_PER_AU, r_max / Mock.KM_PER_AU])

	# The Moon stays bound to Earth (geocentric band 300k..450k km).
	var moon_ok := true
	for k in 11:
		var e: PackedFloat64Array = Mock.state_at(Mock.EARTH, Mock.J2000 + float(k) * 7.0)
		var m: PackedFloat64Array = Mock.state_at(Mock.MOON, Mock.J2000 + float(k) * 7.0)
		var dx := float(e[0]) - float(m[0])
		var dy := float(e[1]) - float(m[1])
		var dz := float(e[2]) - float(m[2])
		var d := sqrt(dx * dx + dy * dy + dz * dz)
		if d < 300000.0 or d > 450000.0:
			moon_ok = false
	_check(moon_ok, "Moon stays bound to Earth (300k..450k km)")

	# Orbit-line flags: planets yes; Sun and Voyager 1 no.
	_check(Mock.has_orbit_line(Mock.EARTH) and not Mock.has_orbit_line(Mock.SUN)
		and not Mock.has_orbit_line(Mock.VOYAGER1),
		"orbit-line flags: planets yes, Sun/Voyager 1 no")

	# Orbit points close over one full period (seam vertex == first vertex).
	var period := Mock.orbital_period_days(Mock.EARTH)
	var pts: PackedVector3Array = Mock.orbit_points(Mock.EARTH, Mock.J2000,
		Mock.J2000 + period, 65)
	var seam := (pts[0] - pts[64]).length()
	_check(seam < 1.0, "orbit points close over one period (seam %.6f km)" % seam)

	# The Moon's orbit LINE is geocentric, not a heliocentric epicycle: sampling
	# its own Kepler ellipse (orbit_line_points) both closes AND stays at lunar
	# scale (~384 400 km). A heliocentric Moon path would sit ~1 AU out and leave
	# an open ~700-unit seam over one lunar month — the exact bug this guards.
	var moon_line: PackedVector3Array = Mock.orbit_line_points(Mock.MOON, 65)
	var moon_seam := (moon_line[0] - moon_line[64]).length()
	var moon_scale := 0.0
	for p in moon_line:
		moon_scale = maxf(moon_scale, p.length())
	_check(moon_seam < 1.0, "Moon orbit line closes over one lunar month (seam %.6f km)" % moon_seam)
	_check(moon_scale < Mock.KM_PER_AU / 10.0,
		"Moon orbit line is geocentric, not heliocentric (max %.0f km < 0.1 AU)" % moon_scale)
	_check(Mock.is_geocentric(Mock.MOON) and not Mock.is_geocentric(Mock.EARTH),
		"only the Moon is flagged geocentric")

# --- (b) scene structure: SolarSystem3D.tscn driven in the tree -----------------------

## In --script mode the scene tree wires up on the first frame; _ready() fires
## then. We add the scene, await a frame, and (idempotently) build manually if
## _ready() hasn't run yet. Scene internals are reached through untyped vars so
## script-defined methods resolve dynamically at runtime.
func _test_scene() -> void:
	var scene = load("res://scenes/SolarSystem3D.tscn")
	_check(scene != null, "SolarSystem3D.tscn loads as a PackedScene")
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
	_check(sys.get_body_node(Mock.SUN) != null, "scene built: body nodes exist")
	if sys.get_body_node(Mock.SUN) == null:
		return

	# 1. All 12 bodies (EMB excluded — barycenter, not selectable): mesh node +
	#    correctly-named label, under UniverseRoot.
	var uni = sys.universe_root()
	_check(uni != null and uni.is_inside_tree(), "UniverseRoot exists and is in the tree")
	var body_count := 0
	var label_count := 0
	var orbit_count := 0
	for id in Mock.ORDER:
		var node = sys.get_body_node(id)
		var label = sys.get_body_label(id)
		if node != null and node.mesh != null:
			body_count += 1
		if label != null and label.text == Mock.body_name(id):
			label_count += 1
		var mesh = sys.get_orbit_mesh(id)
		if Mock.has_orbit_line(id):
			if mesh != null:
				orbit_count += 1
		elif mesh != null:
			_check(false, "unexpected orbit mesh for id %d" % id)
	_check(body_count == Mock.ORDER.size(),
		"all %d bodies have mesh nodes" % Mock.ORDER.size())
	_check(label_count == Mock.ORDER.size(),
		"all bodies carry a correctly-named label")
	# Label text scales with the body (D73): the Sun's 100-u sphere gets a
	# ~25.6-u-tall name (not the old fixed 0.64-u floor text); tiny bodies
	# keep the 0.64-u floor.
	var sun_label = sys.get_body_label(Mock.SUN)
	var sun_h: float = float(sun_label.font_size) * float(sun_label.pixel_size)
	_check(sun_h > 10.0,
		"big-planet label text scales with the body (Sun text %.1f u tall)" % sun_h)
	var moon_label = sys.get_body_label(Mock.MOON)
	var moon_h: float = float(moon_label.font_size) * float(moon_label.pixel_size)
	_check(absf(moon_h - 0.64) < 1e-6,
		"tiny-body labels keep the 0.64-u floor text (Moon %.2f u)" % moon_h)
	_check(orbit_count == Mock.ORDER.size() - 2,
		"orbit meshes for the %d orbiting bodies (none for Sun/Voyager)" % (Mock.ORDER.size() - 2))

	# 2. Camera rig + Sun light (M7: the cameras live under CameraRig.tscn;
	#    active_camera() reports whichever one the viewport renders).
	var rig = sys.get_node_or_null("CameraRig")
	_check(rig != null, "CameraRig child present")
	var cam = sys.active_camera()
	_check(cam is Camera3D, "active camera is a Camera3D")
	if cam != null:
		_check(absf(cam.fov - 60.0) < 1e-6 and cam.far >= 150000.0,
			"camera perspective (fov %s, far %s)" % [str(cam.fov), str(cam.far)])
	var light = sys.get_node_or_null("SunLight")
	_check(light is OmniLight3D and light.light_energy > 0.0,
		"SunLight omni light present with energy")

	# 3. Orbit meshes: exactly one LINE_STRIP surface, 257 vertices, closed seam.
	var orbit_bad := []
	var seam_max := 0.0
	for id in Mock.ORDER:
		if not Mock.has_orbit_line(id):
			continue
		var mesh = sys.get_orbit_mesh(id)
		if mesh == null:
			orbit_bad.append("id %d: no mesh" % id)
			continue
		if mesh.get_surface_count() != 1:
			orbit_bad.append("id %d: %d surfaces" % [id, mesh.get_surface_count()])
			continue
		var verts: PackedVector3Array = mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
		if verts.size() != Sys.ORBIT_SAMPLES + 1:
			orbit_bad.append("id %d: %d verts" % [id, verts.size()])
			continue
		var seam := (verts[0] - verts[verts.size() - 1]).length()
		seam_max = maxf(seam_max, seam)
		if seam > 1e-3:
			orbit_bad.append("id %d: seam %s units" % [id, str(seam)])
	_check(orbit_bad.is_empty(),
		"every orbit mesh: 1 surface, %d vertices, closed (%s)"
		% [Sys.ORBIT_SAMPLES + 1, "ok" if orbit_bad.is_empty() else ", ".join(orbit_bad)])
	_check(seam_max <= 1e-3, "orbit seams close (max gap %.6f units)" % seam_max)

	# 4. Radius exaggeration + min/max clamps.
	var sun_r: float = sys.get_body_node(Mock.SUN).mesh.radius
	var want_sun := minf(maxf(Mock.radius_km(Mock.SUN) / Sys.KM_PER_UNIT * Sys.SIZE_EXAGGERATION,
		Sys.MIN_RADIUS_UNITS), Sys.MAX_RADIUS_UNITS)
	_check(absf(sun_r - want_sun) < 1e-4,
		"Sun radius exaggerated then clamped to MAX (%s units, want %s)" % [str(sun_r), str(want_sun)])
	var min_ok := true
	for id in Mock.ORDER:
		var r: float = sys.get_body_node(id).mesh.radius
		if r < Sys.MIN_RADIUS_UNITS - 1e-6:
			min_ok = false
	_check(min_ok, "every body radius >= MIN_RADIUS_UNITS (%s)" % str(Sys.MIN_RADIUS_UNITS))
	var moon_r: float = sys.get_body_node(Mock.MOON).mesh.radius
	var voy_r: float = sys.get_body_node(Mock.VOYAGER1).mesh.radius
	var want_moon := Mock.radius_km(Mock.MOON) / Sys.KM_PER_UNIT * Sys.SIZE_EXAGGERATION
	_check(absf(moon_r - want_moon) < 1e-4 and absf(voy_r - Sys.MIN_RADIUS_UNITS) < 1e-6,
		"Moon at exaggerated size (%s units), Voyager clamps to the minimum (%s)"
		% [str(moon_r), str(voy_r)])
	# The visual ceiling on SIZE_EXAGGERATION: Earth's rendered radius must sit
	# comfortably inside the Moon's geocentric orbit LINE radius (~3.84 units),
	# or the Moon's orbit stops reading as an orbit around Earth.
	var moon_line: PackedVector3Array = Mock.orbit_line_points(Mock.MOON, 65)
	var ring_units := 0.0
	for p in moon_line:
		ring_units = maxf(ring_units, p.length()) / Sys.KM_PER_UNIT
	var earth_r: float = sys.get_body_node(Mock.EARTH).mesh.radius
	_check(earth_r < ring_units * 0.9,
		"Earth radius (%s u) stays inside the Moon orbit line (%s u) — the EXAG ceiling"
		% [str(earth_r), str(ring_units)])

	# 5. Focus invariant: focusing a body lands the camera OUTSIDE the sphere
	#    at a size-appropriate standoff (radius × FOCUS_RADIUS_FACTOR, floored
	#    at FOCUS_MIN_DISTANCE) — the old distance-0 focus parked the camera
	#    INSIDE the body (the reported bug).
	sys.focus_body(Mock.EARTH)
	var earth_local = sys.get_body_node(Mock.EARTH).position
	var expect_d: float = maxf(
		float(sys.get_body_node(Mock.EARTH).mesh.radius) * Sys.FOCUS_RADIUS_FACTOR,
		Sys.FOCUS_MIN_DISTANCE)
	_check(absf(earth_local.length() - expect_d) < 1e-2,
		"focus_body(Earth): Earth local sits at the focus standoff %s u (got %s)"
		% [str(expect_d), str(earth_local.length())])
	var earth_global = sys.get_body_node(Mock.EARTH).global_position
	var cam_global = cam.global_position
	_check(earth_global.distance_to(cam_global) > earth_r,
		"focused camera sits OUTSIDE Earth (gap %s u > radius %s u)"
		% [str(earth_global.distance_to(cam_global)), str(earth_r)])
	# The standoff direction holds a constant elevation over the ecliptic floor
	# (scene X–Y plane): the body→camera view direction's z component is
	# sin(FOLLOW_ELEVATION_DEG) regardless of where the camera started from.
	var dir = (cam_global - earth_global).normalized()
	var el: float = asin(clampf(dir.z, -1.0, 1.0))
	_check(absf(rad_to_deg(el) - float(rig.FOLLOW_ELEVATION_DEG)) < 0.5,
		"follow view holds the constant ecliptic elevation (%.1f deg)" % rad_to_deg(el))

	# 6. Orbit meshes survive camera moves (rebuilt in place, not duplicated).
	var earth_orbit = sys.get_orbit_mesh(Mock.EARTH)
	_check(earth_orbit != null and earth_orbit.get_surface_count() == 1
		and earth_orbit.surface_get_arrays(0)[Mesh.ARRAY_VERTEX].size() == Sys.ORBIT_SAMPLES + 1,
		"orbit mesh rebuilt cleanly after a camera move")

	# 7. Time travel: set_time_jd advances body positions (camera stays put).
	sys.set_time_jd(Mock.J2000 + 30.0)
	var moved = sys.get_body_node(Mock.EARTH).position.length()
	_check(moved > 1.0,
		"set_time_jd advances body positions (%s units from camera)" % str(moved))