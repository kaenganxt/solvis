extends SceneTree
## M11 headless verification harness (CHANGELOG.md, M11, "Real-data-first"):
## the backend as the default ephemeris source, automatic speed-tiered
## window fetching on grid-aligned cache cells, the scene object roster
## (rows: per-body focus + 🗑 remove) and validity gating (hidden + ⏳
## loading / ⚠ out-of-range).
##
## Three groups:
##
##   (a) window_policy.gd — the PURE tier/cell maths, no scene, no session:
##       speed -> tier boundaries, span/step days, the SAMPLE_CAP coarsening
##       (14 d @ 10m -> 1h), grid-aligned cells (jd always inside its own
##       cell — the no-uncovered-strip property), the covers() epsilon mirror
##       of the Rust contains(), and step_ok()'s cached-cadence verdict.
##   (b) SolarSystem3D in BACKEND MODE against a scripted fake hybrid
##       provider (mock metadata/geometry + a scripted window session,
##       injected through the set_provider seam — has_method("request_window")
##       is the mode flag; the extension IS registered in the gates, so the
##       auto-selection path would spawn the real worker: no gate may, and
##       this one pins the fake-driven contract instead):
##       - the startup batch: window jobs grouped per STEP_SIZE class with
##         byte-identical grid-cell bounds (the cache-key determinism), the
##         MB-listing warm-up, all 12 default bodies pending -> hidden + ⏳;
##       - a landed window makes the body valid + visible, QUIETLY (no camera
##         focus, no status churn — decision 4); the MB settle renames the
##         catalog-external placeholder ("ID -31" -> Voyager 1);
##       - a user-added body (panel search & add) auto-submits its window and
##         its landing DOES focus the camera (the _user_added gate);
##       - a FAILED settle marks the body failed (hidden, ⚠) and the retry
##         gating holds: same cell+tier never resubmits, a moved cell waits
##         out the 1000 ms storm guard (tick-driven), a moved tier retries;
##       - a scrub past the coverage hides the body (stale) and refetches the
##         new cell; a speed change refines every valid body to the new tier;
##       - a TRUNCATED landing (a window the API clamped to its availability
##         bound — D100/D101) records trunc_cell/trunc_tier at the settle and
##         the refine gate skips the same cell+tier: no resubmit storm, no
##         progress-bar flicker (user report 2027-01-01);
##       - remove_body drops the body (list rebuild, follow released) and the
##         drain DROPS settles for removed ids (no mission_finished).
##   (c) SolarSystem3D in MOCK MODE (mock provider injected): the mode flag
##       off, no startup fetch, every body valid + visible, no data note, no
##       backend session — the harness/offline fallback contract.
##
## Run:  timeout 180 godot --headless --path game --script res://tests/m11_check.gd
## Exit code 0 = every check passed (the marker line is the verdict — the
## teardown SIGSEGV flake, §4).
##
## NOTE (same pattern as m5-m9): scene/panel internals are reached through
## plain (untyped) vars and .get()/.call() — static resolution on base types
## fails at parse time in this build, and the global-script-class cache is
## empty for headless runs.

const Mock := preload("res://scripts/mock_ephemeris.gd")
const MockProviderScript := preload("res://scripts/mock_ephemeris_provider.gd")
const WindowPolicyScript := preload("res://scripts/window_policy.gd")

var _pass := 0
var _fail := 0

func _initialize() -> void:
	print("=== M11 headless verification ===")

	# (a) the pure window-policy maths.
	_test_window_policy()

	# (b) backend mode against the scripted fake hybrid.
	await _test_backend_mode()

	# (c) mock mode: the fallback contract.
	await _test_mock_mode()

	print("")
	print("M11 result: %d passed, %d failed" % [_pass, _fail])
	if _fail == 0:
		print("ALL CHECKS PASSED")
		quit(0)
	else:
		print("FAILURES PRESENT")
		quit(1)

# --- assertion helpers -----------------------------------------------------------

func _check(cond: bool, msg: String) -> void:
	if cond:
		_pass += 1
		print("  PASS  ", msg)
	else:
		_fail += 1
		print("  FAIL  ", msg)

## Id-array comparison (element-wise ints — Array == is not a reliable
## value-equality pin across element types in this build).
func _ids_match(arr: Array, expected: Array) -> bool:
	if arr.size() != expected.size():
		return false
	for i in arr.size():
		if int(arr[i]) != int(expected[i]):
			return false
	return true

## The LAST recorded single-id request for `id` ([] when none) — the
## resubmit/refinement pin.
func _last_single(fake, id: int) -> Array:
	var out: Array = []
	for r in fake.seen_requests:
		var ids: Array = r[0]
		if ids.size() == 1 and int(ids[0]) == id:
			out = r
	return out

## The panel's roster row carrying `id` ({} when absent or filtered out by a
## layer toggle). D97: the scene list is ROWS, not an ItemList — each row is
## {"name": Button, "remove": Button}; the name Button's text carries the
## ⏳/⚠ prefix and the hover tooltip.
func _scene_row(ui, id: int) -> Dictionary:
	var rows: Dictionary = ui.get("_rows")
	if rows == null:
		return {}
	return rows.get(id, {})

## Wait (bounded) until the scene's in-flight window count hits `target`.
func _wait_pending(sys, target: int) -> bool:
	for i in range(0, 40):
		await process_frame
		if int(sys.pending_fetch_count()) == target:
			return true
	return false

## Wall-clock wait — the retry storm guard (1000 ms) and the 250 ms
## revalidation tick are wall-clock gated, so the harness waits on
## Time.get_ticks_msec, not on frame counts (§4).
func _wait_ms(sys, ms: int) -> void:
	var deadline: int = Time.get_ticks_msec() + ms
	while Time.get_ticks_msec() < deadline:
		await process_frame

## Seed the fake's window store with a landed window covering [t0, t1] at
## `count` samples (the snapshot layout: found/count/start_jd/stop_jd — the
## scene's covers()/step_ok() reads; times/states stay empty because the
## fake's orbit points delegate to the mock provider).
func _seed_window(fake, id: int, t0: float, t1: float, count: int) -> void:
	fake.windows[id] = {
		"found": true,
		"count": count,
		"start_jd": t0,
		"stop_jd": t1,
		"times": PackedFloat64Array(),
		"states": PackedFloat64Array(),
	}

# --- scripted fake hybrid provider (backend mode stand-in) ----------------------

## The m11 mode stand-in: a FULL provider interface (the scene resolves it
## as _provider AND _backend_provider in backend mode) with mock metadata /
## geometry / orbit lines, plus a scripted window session. The one deliberate
## catalog deviation: Voyager 1 is ABSENT (has() false, body_name() the
## "ID -31" placeholder) — the backend catalog's real gap — so the startup
## batch exercises EXTERNAL_LAYERS and the MB-listing rename. request_window
## is the has_method() mode flag; settles are pushed onto `queue` and drain
## through poll_ready() exactly when the test wants (the D30 contract).
class FakeBackendProvider:
	var _mock = MockProviderScript.new()
	var seen_requests := [] # one [ids, t0, t1, step] entry per request_window
	var seen_mb := 0 # request_mb_catalog() submissions
	var queue := [] # settle events, drained by poll_ready() in order
	var windows := {} # id -> landed-window snapshot (scripted)

	func request_window(ids: Array, t0: float, t1: float, step: String) -> int:
		seen_requests.append([ids.duplicate(), t0, t1, step])
		return ids.size()

	func poll_ready() -> Array:
		var out := []
		while not queue.is_empty():
			out.append(queue.pop_front())
		return out

	func window(id: int) -> Dictionary:
		return windows.get(id, {"found": false})

	func window_snapshot(id: int) -> Dictionary:
		return window(id)

	func state_found(id: int, jd: float) -> bool:
		var w: Dictionary = windows.get(id, {"found": false})
		if not bool(w["found"]):
			return false
		return WindowPolicyScript.covers(float(w["start_jd"]), float(w["stop_jd"]), jd)

	func state_at(id: int, jd: float) -> PackedFloat64Array:
		var out := PackedFloat64Array()
		out.resize(6)
		if state_found(id, jd):
			# Deterministic heliocentric stand-in (km): a per-id distance
			# along +X, zero velocity — structure tests, not physics.
			out[0] = 5.0e7 + float(abs(id)) * 2.0e6
		return out

	func meta(id: int) -> Dictionary:
		return {
			"id": id, "found": true,
			"name": "Test Body %d" % id, "kind": "planet",
			"radius_km": 1200.0, "color": {"r": 0.4, "g": 0.5, "b": 0.9},
		}

	func mb_catalog() -> Array:
		return [] # cold cache: the warm-up submits the async job

	func request_mb_catalog() -> int:
		seen_mb += 1
		return 1

	func backend() -> Variant:
		return null

	# --- mock delegation (catalog / geometry / layers) -------------------------
	func catalog_ids() -> Array:
		return _mock.catalog_ids()

	func catalog_view() -> Array:
		return _mock.catalog_view()

	func has(id: int) -> bool:
		return false if id == Mock.VOYAGER1 else _mock.has(id) # the backend catalog gap

	func body_name(id: int) -> String:
		return "ID %d" % id if id == Mock.VOYAGER1 else _mock.body_name(id)

	func color(id: int) -> Color:
		return _mock.color(id)

	func radius_km(id: int) -> float:
		return _mock.radius_km(id)

	func is_star(id: int) -> bool:
		return _mock.is_star(id)

	func texture_key(id: int) -> String:
		return _mock.texture_key(id)

	func axial_tilt_deg(id: int) -> float:
		return _mock.axial_tilt_deg(id)

	func spin_period_hr(id: int) -> float:
		return _mock.spin_period_hr(id)

	func has_orbit_line(id: int) -> bool:
		return _mock.has_orbit_line(id)

	func is_geocentric(id: int) -> bool:
		return _mock.is_geocentric(id)

	func orbit_parent(id: int) -> int:
		return _mock.orbit_parent(id)

	func orbit_line_points(id: int, n: int) -> PackedVector3Array:
		return _mock.orbit_line_points(id, n)

	func layer_of(id: int) -> String:
		return _mock.layer_of(id)

# --- (a) window policy (pure functions) -----------------------------------------

func _test_window_policy() -> void:
	print("--- (a) window_policy.gd (pure tier/cell maths) ---")
	# Tier boundaries (TIER_SPEEDS = [1e3, 1e5], inclusive upper edges).
	_check(WindowPolicyScript.tier_for(1.0) == 0, "speed 1x -> tier 0")
	_check(WindowPolicyScript.tier_for(1000.0) == 0, "speed 1e3 (boundary) -> tier 0")
	_check(WindowPolicyScript.tier_for(1001.0) == 1, "speed 1001 -> tier 1")
	_check(WindowPolicyScript.tier_for(100000.0) == 1, "speed 1e5 (boundary) -> tier 1")
	_check(WindowPolicyScript.tier_for(100001.0) == 2, "speed 100001 -> tier 2")
	# Spans.
	_check(WindowPolicyScript.span_days(0) == 14.0, "tier 0 span 14 d")
	_check(WindowPolicyScript.span_days(1) == 60.0, "tier 1 span 60 d")
	_check(WindowPolicyScript.span_days(2) == 365.0, "tier 2 span 365 d")
	# Step strings -> days.
	_check(absf(WindowPolicyScript.step_days("10m") - 10.0 / 1440.0) < 1e-12, "'10m' -> 10/1440 d")
	_check(absf(WindowPolicyScript.step_days("1h") - 1.0 / 24.0) < 1e-12, "'1h' -> 1/24 d")
	_check(WindowPolicyScript.step_days("1d") == 1.0, "'1d' -> 1 d")
	# The ladder steps per class, WITH the sample cap: 14 d @ 10m = 2016
	# samples > 2000 -> coarsens one rung to 1h; moons stay 1h; planets 1d.
	_check(WindowPolicyScript.step_for(0, "planet") == "1d", "tier 0 planets: 1d (15 samples)")
	_check(WindowPolicyScript.step_for(0, "moon") == "1h", "tier 0 moons: 1h (336 samples < cap)")
	_check(WindowPolicyScript.step_for(0, "spacecraft") == "1h", "tier 0 spacecraft: 10m coarsens to 1h (2016 > 2000 cap)")
	_check(WindowPolicyScript.step_for(1, "spacecraft") == "1h", "tier 1 spacecraft: 1h (native)")
	_check(WindowPolicyScript.step_for(2, "moon") == "1d", "tier 2 moons: 1d (native)")
	# Grid alignment + determinism: the same (jd, speed, class) yields
	# BYTE-IDENTICAL bounds (the cache-key contract), and jd always lies
	# inside its own cell — the pad-shifted index closes the plan's
	# uncovered-strip hole.
	var jd0 := Mock.J2000 + 400.0
	var cell_a: Dictionary = WindowPolicyScript.window_for(jd0, 1.0, "planet")
	var cell_b: Dictionary = WindowPolicyScript.window_for(jd0, 1.0, "planet")
	_check(float(cell_a["t0"]) == float(cell_b["t0"]) and float(cell_a["t1"]) == float(cell_b["t1"]),
		"window_for is deterministic (byte-identical bounds — the cache-key contract)")
	_check(float(cell_a["t1"]) - float(cell_a["t0"]) == 14.0, "tier 0 cell span exactly 14 d")
	var covered := true
	var probe_jd := jd0 - 40.0
	while probe_jd < jd0 + 60.0:
		var cell: Dictionary = WindowPolicyScript.window_for(probe_jd, 1.0, "planet")
		if not WindowPolicyScript.covers(float(cell["t0"]), float(cell["t1"]), probe_jd):
			covered = false
		probe_jd += 2.3 # irrational-ish step: walks every cell boundary
	_check(covered, "every probed instant lies inside its own grid cell (no uncovered strip)")
	# covers(): the Rust contains() mirror — inclusive edges, 1e-9 epsilon.
	var t0 := float(cell_a["t0"])
	var t1 := float(cell_a["t1"])
	_check(WindowPolicyScript.covers(t0, t1, t0), "covers: start edge inclusive")
	_check(WindowPolicyScript.covers(t0, t1, t1), "covers: stop edge inclusive")
	_check(not WindowPolicyScript.covers(t0, t1, t0 - 1e-8), "covers: 1e-8 before the start is out")
	_check(WindowPolicyScript.covers(t0, t1, t0 - 5e-10), "covers: inside the 1e-9 epsilon band")
	_check(not WindowPolicyScript.covers(t0, t1, t1 + 1e-8), "covers: 1e-8 after the stop is out")
	# step_ok(): the cached-cadence verdict — span/(count-1) must be <= the
	# tier's step (1.01 slack absorbs grid rounding). The COARSE pin is the
	# speed-DROP refinement trigger: a 2 d-cadence window left over from a
	# fast tier cannot serve a slower one's finer demand.
	var fine: Dictionary = {"count": 15, "start_jd": t0, "stop_jd": t1} # 14 d @ 1 d cadence
	_check(WindowPolicyScript.step_ok(fine, 0, "planet"), "a 1 d-cadence window serves tier 0 planets")
	var moon_fine: Dictionary = {"count": 337, "start_jd": t0, "stop_jd": t1} # 14 d @ 1 h cadence
	_check(WindowPolicyScript.step_ok(moon_fine, 0, "moon"), "a 1 h-cadence window serves tier 0 moons")
	var coarse: Dictionary = {"count": 8, "start_jd": t0, "stop_jd": t0 + 14.0} # 2 d cadence
	_check(not WindowPolicyScript.step_ok(coarse, 2, "planet"),
		"a 2 d-cadence window does NOT serve tier 2's 1 d demand (the speed-drop refinement trigger)")
	var tiny: Dictionary = {"count": 1, "start_jd": t0, "stop_jd": t0}
	_check(not WindowPolicyScript.step_ok(tiny, 0, "planet"), "a 1-sample window never serves any tier")
	var finer: Dictionary = {"count": 29, "start_jd": t0, "stop_jd": t0 + 14.0} # 0.5 d cadence
	_check(WindowPolicyScript.step_ok(finer, 0, "planet"), "a finer-than-needed window still serves (cadence <= want)")

# --- (b) backend mode (scripted fake hybrid) ------------------------------------

func _test_backend_mode() -> void:
	print("--- (b) SolarSystem3D backend mode (scripted fake hybrid provider) ---")
	var scene_res: Variant = load("res://scenes/SolarSystem3D.tscn")
	if scene_res == null:
		_check(false, "SolarSystem3D.tscn loads")
		return
	var sys = scene_res.instantiate()
	var fake := FakeBackendProvider.new()
	sys.set_provider(fake) # the seam: injected BEFORE the tree — no worker, no network
	root.add_child(sys)
	await process_frame
	if sys.get_body_node(Mock.SUN) == null:
		sys.call("_ready") # fallback: build manually if _ready() didn't fire
	await process_frame
	if sys.get_body_node(Mock.SUN) == null:
		_check(false, "scene builds (Sun node exists)")
		return

	var ui: Variant = sys.get("_object_ui")
	var rig = sys.get("_camera_rig")
	var ctl = sys.get("_time_controller")
	var speed: float = float(ctl.speed())

	# --- the mode flag + the startup batch ------------------------------------
	_check(sys.is_backend_mode(), "the hybrid provider puts the scene in backend mode (has_method request_window)")
	_check(fake.seen_requests.size() == 3, "startup batch: exactly 3 grouped window requests (moon/planets/spacecraft)")
	var moon_req: Array = []
	var planet_req: Array = []
	var craft_req: Array = []
	for r in fake.seen_requests:
		var ids: Array = r[0]
		if _ids_match(ids, [Mock.MOON]):
			moon_req = r
		elif _ids_match(ids, [Mock.VOYAGER1]):
			craft_req = r
		elif ids.size() == 10:
			planet_req = r
	_check(not moon_req.is_empty() and not planet_req.is_empty() and not craft_req.is_empty(),
		"the three step-class groups are all present")
	# The cells: tier 0 at speed 1x — span 14 d, pad 1.75; steps planet 1d,
	# moon 1h, spacecraft 10m -> 1h (the SAMPLE_CAP coarsening). Bounds are
	# BYTE-IDENTICAL to the policy's cell at the opening instant (the
	# cache-key determinism the disk cache relies on).
	var cell_planet: Dictionary = WindowPolicyScript.window_for(float(sys.sim_jd()), speed, "planet")
	var cell_moon: Dictionary = WindowPolicyScript.window_for(float(sys.sim_jd()), speed, "moon")
	var cell_craft: Dictionary = WindowPolicyScript.window_for(float(sys.sim_jd()), speed, "spacecraft")
	_check(String(planet_req[3]) == "1d" and String(moon_req[3]) == "1h" and String(craft_req[3]) == "1h",
		"startup steps: planets 1d, moons 1h, spacecraft 1h (10m coarsened by the sample cap)")
	_check(float(planet_req[1]) == float(cell_planet["t0"]) and float(planet_req[2]) == float(cell_planet["t1"]),
		"planet group bounds == the grid cell (byte-identical — cache-key contract)")
	_check(float(moon_req[1]) == float(cell_moon["t0"]), "moon group bounds == its grid cell")
	_check(float(craft_req[1]) == float(cell_craft["t0"]), "spacecraft group bounds == its grid cell")
	_check(fake.seen_mb == 1 and int(sys.pending_horizons_catalog()) == 1,
		"startup warms the MB listing (the Voyager-name source, D85/D87)")
	_check(int(sys.pending_fetch_count()) == 12, "all 12 default bodies have an in-flight window job")

	# --- validity gating: pending -> hidden + ⏳ (loading) ---------------------
	var all_pending := true
	var all_hidden := true
	for id in Mock.ORDER:
		var info: Dictionary = sys.body_info(id)
		if String(info["data_state"]) != "pending":
			all_pending = false
		var node = sys.get_body_node(id)
		if node != null and node.visible:
			all_hidden = false
	_check(all_pending, "every default body starts pending (no window yet)")
	_check(all_hidden, "pending bodies are HIDDEN (backend mode: no position without data)")
	var scene_rows: Variant = ui.get("_scene_rows")
	var all_loading := true
	for row in scene_rows.get_children():
		var name_btn: Button = row.get_child(0) # D97: Name Button first, 🗑 second
		if not String(name_btn.text).begins_with("⏳ "):
			all_loading = false
	_check(scene_rows.get_child_count() == 12 and all_loading,
		"scene rows: 12 roster rows, every one ⏳-prefixed (LOADING, not ⚠) while pending")
	var earth_row0: Dictionary = _scene_row(ui, Mock.EARTH)
	var earth_name0: Button = earth_row0.get("name", null)
	_check(earth_name0 != null and String(earth_name0.tooltip_text).find("Still loading") >= 0,
		"pending row's hover tooltip names the loading reason (D97)")
	var bar: Variant = ui.get("_progress_bar")
	_check(bar != null and bar.visible, "progress bar visible while the startup batch flies")

	# --- Voyager's layer: the backend catalog gap -> EXTERNAL_LAYERS ------------
	_check(sys.layer_of_body(Mock.VOYAGER1) == "spacecraft",
		"catalog-external Voyager 1 lands in the spacecraft layer (EXTERNAL_LAYERS side table)")
	_check(sys.body_info(Mock.VOYAGER1)["name"] == "ID -31",
		"Voyager 1 carries the provider's placeholder until the MB listing lands")

	# --- ISS: the user's example — a catalog-EXTERNAL NEGATIVE id is a
	# spacecraft via the Horizons ID convention (docs/horizons-api.md finding
	# 2; D98), not the planets default — otherwise the Spacecraft layer toggle
	# never filters it. The scene's _layer_for short-circuits negative ids
	# BEFORE any provider answer (provider-independent), and the mock provider
	# carries the same rule for its own layer_of(). -------------------------
	_check(sys.call("_layer_for", -125544, {}) == "spacecraft",
		"catalog-EXTERNAL ISS (-125544) lands in the spacecraft layer (negative-id convention)")
	var mock_prov = MockProviderScript.new()
	_check(mock_prov.layer_of(-125544) == "spacecraft",
		"the mock provider agrees: a negative unknown id is spacecraft")

	# --- a landed window: valid + visible, QUIETLY (decision 4) -----------------
	_seed_window(fake, Mock.EARTH, float(cell_planet["t0"]), float(cell_planet["t1"]), 15)
	var status: Variant = ui.get("_status_label")
	fake.queue.append({"id": Mock.EARTH, "ok": true, "message": "", "source": "disk"})
	var landed := await _wait_pending(sys, 11)
	_check(landed, "Earth's window settle drains the job")
	_check(String(sys.body_info(Mock.EARTH)["data_state"]) == "valid", "landed window: Earth is valid")
	var earth_node = sys.get_body_node(Mock.EARTH)
	_check(earth_node != null and earth_node.visible, "valid body renders")
	var earth_row := _scene_row(ui, Mock.EARTH)
	var earth_name_btn: Button = earth_row.get("name", null)
	_check(earth_name_btn != null
		and not String(earth_name_btn.text).begins_with("⏳ ")
		and not String(earth_name_btn.text).begins_with("⚠ ")
		and String(earth_name_btn.tooltip_text) == "",
		"Earth's row clears its ⏳ prefix and tooltip on landing (in-place update)")
	_check(rig.follow_id == -1, "a BACKGROUND landing does NOT move the camera (decision 4)")
	var status_after := String(status.text)
	_check(status_after.find("Window ready") < 0, "a background landing writes no landing status")
	_check(sys.get_body_node(Mock.MARS).visible == false, "other bodies stay hidden until their windows land")

	# --- the MB settle: the placeholder renames to the listing name -------------
	fake.queue.append({
		"id": -1, "ok": true, "message": "", "source": "", "kind": "mb",
		"entries": [{"id": Mock.VOYAGER1, "name": "Voyager 1", "designation": "", "aliases": "Voyager"}],
	})
	var mb_done := false
	for i in range(0, 30):
		await process_frame
		if int(sys.pending_horizons_catalog()) == 0:
			mb_done = true
			break
	_check(mb_done, "the MB listing settle drains")
	var voy_label = sys.get_body_label(Mock.VOYAGER1)
	_check(voy_label != null and String(voy_label.text) == "Voyager 1",
		"MB settle renames the placeholder: the label reads 'Voyager 1'")
	var voy_node = sys.get_body_node(Mock.VOYAGER1)
	_check(voy_node != null and String(voy_node.name) == "Voyager 1", "the node name follows the listing name")
	_check(String(sys.body_info(Mock.VOYAGER1)["name"]) == "Voyager 1", "body_info carries the resolved name")

	# --- user-added body: auto window fetch + focus on landing (the gate) -------
	var add_search: Variant = ui.get("_add_search")
	var add_results: Variant = ui.get("_add_results")
	var probe_id := 9000001
	add_search.text = str(probe_id) # bare id: no catalog match -> Horizons-lookup result
	ui.call("_on_add_search_changed", str(probe_id))
	var sel := -1
	for i in add_results.item_count:
		if int(add_results.get_item_metadata(i)) == probe_id:
			sel = i
	_check(sel >= 0, "the bare-id search result carries the queried id")
	add_results.item_selected.emit(sel)
	_check(String(status.text).find("trajectory window fetching") >= 0,
		"panel add: the window fetch is announced as AUTOMATIC (the Fetch row is gone)")
	var probe_cell: Dictionary = WindowPolicyScript.window_for(float(sys.sim_jd()), speed, "planet")
	var probe_req: Array = _last_single(fake, probe_id)
	_check(not probe_req.is_empty() and String(probe_req[3]) == "1d"
		and float(probe_req[1]) == float(probe_cell["t0"]),
		"add_body_from_meta auto-submitted the body's policy cell (backend mode)")
	_check(int(ui.get("_user_added").has(probe_id)) != 0,
		"the id joins the USER-added set (the focus gate)")
	_seed_window(fake, probe_id, float(probe_cell["t0"]), float(probe_cell["t1"]), 15)
	fake.queue.append({"id": probe_id, "ok": true, "message": "", "source": "disk"})
	# Counts: 11 (startup 12 - Earth) + 1 probe = 12 in flight; the probe's
	# settle brings it back to 11.
	var probe_landed := await _wait_pending(sys, 11)
	_check(probe_landed, "the user-added body's window settles")
	_check(rig.follow_id == probe_id, "a USER-added landing DOES focus the camera (decision 4's gate)")
	_check(String(status.text).find("camera following") >= 0, "the landing reports the camera handoff")
	# Zoom preservation (D99): the user then adjusts the follow distance — a
	# LATER refetch landing for the SAME followed body must keep it (the
	# speed-change refetch used to reset it to radius×focus-factor).
	rig.set_follow_distance(500.0)
	var probe_node = sys.get_body_node(probe_id)
	_check(probe_node != null and probe_node.visible, "the user-added body renders once valid")

	# --- a FAILED settle: failed state + the retry gating -----------------------
	fake.queue.append({"id": Mock.MARS, "ok": false, "message": "HTTP 503 from Horizons", "source": ""})
	var mars_drained := await _wait_pending(sys, 10) # 12 - Earth - Mars(fail) - probe... = 10
	_check(mars_drained, "the failed settle drains")
	_check(String(sys.body_info(Mock.MARS)["data_state"]) == "failed", "failed fetch: the body is marked failed")
	_check(sys.get_body_node(Mock.MARS).visible == false, "a failed body stays hidden")
	var mars_row := _scene_row(ui, Mock.MARS)
	var mars_name_btn: Button = mars_row.get("name", null)
	_check(mars_name_btn != null and String(mars_name_btn.text).begins_with("⚠ ")
		and String(mars_name_btn.tooltip_text).find("failed") >= 0,
		"the failed body's row carries the ⚠ and a failure-reason tooltip (D97)")
	# Retry gate 1: the SAME cell + tier never resubmits (no loop) — a direct
	# sweep right now must add nothing.
	var before_sweep: int = fake.seen_requests.size()
	sys.call("_revalidate_all")
	_check(fake.seen_requests.size() == before_sweep,
		"failed body: a same-cell/same-tier sweep does NOT resubmit (no retry loop)")

	# --- the scrub: coverage lost -> stale + refetch; storm guard holds ---------
	var jd_before := float(sys.sim_jd())
	sys.set_time_jd(jd_before + 30.0) # a 30 d jump — far past the 14 d cell
	var earth_req2: Array = _last_single(fake, Mock.EARTH)
	_check(not earth_req2.is_empty(), "scrub past the coverage: Earth's refetch was submitted")
	var earth_cell2: Dictionary = WindowPolicyScript.window_for(jd_before + 30.0, speed, "planet")
	_check(float(earth_req2[1]) == float(earth_cell2["t0"]) and float(earth_req2[2]) == float(earth_cell2["t1"]),
		"the refetch carries the NEW grid cell's bounds (deterministic cache key)")
	_check(String(sys.body_info(Mock.EARTH)["data_state"]) == "stale", "Earth went stale (hidden) on the scrub")
	_check(sys.get_body_node(Mock.EARTH).visible == false, "a stale body is hidden (no interpolated position)")
	var probe_req2: Array = _last_single(fake, probe_id)
	_check(not probe_req2.is_empty(), "the user-added body refetches too (same policy)")
	# Storm guard: Mars's cell moved, but the failure is <1000 ms old — the
	# retry waits (no resubmit storm on an offline host). (Mars's startup
	# request carried 10 ids — only single-id [499] resubmits are counted.)
	var mars_single := _count_single(fake, Mock.MARS)
	_check(mars_single == 0,
		"failed body: a moved cell inside the 1000 ms storm guard does NOT resubmit")

	# --- the storm guard expires: the 250 ms tick retries at the new cell -------
	# AWAIT is load-bearing: _wait_ms is async (§4) — an unawaited call runs
	# to its first await and is abandoned forever (the m7 _test_extremes
	# precedent), so the wall clock would never advance and the tick would
	# never sweep.
	await _wait_ms(sys, 1200) # wall-clock: the tick sweeps every 250 ms, the guard lapses at 1000 ms
	var mars_req3: Array = _last_single(fake, Mock.MARS)
	_check(not mars_req3.is_empty() and float(mars_req3[1]) == float(earth_cell2["t0"]),
		"storm guard lapsed: the tick retried Mars at the new cell")
	_check(_count_single(fake, Mock.MARS) == 1, "exactly one retry — no storm")
	# Land all three refetches: Earth, probe, Mars valid again.
	var cell2 := earth_cell2
	_seed_window(fake, Mock.EARTH, float(cell2["t0"]), float(cell2["t1"]), 15)
	_seed_window(fake, probe_id, float(cell2["t0"]), float(cell2["t1"]), 15)
	_seed_window(fake, Mock.MARS, float(cell2["t0"]), float(cell2["t1"]), 15)
	fake.queue.append({"id": Mock.EARTH, "ok": true, "message": "", "source": "fetch"})
	fake.queue.append({"id": probe_id, "ok": true, "message": "", "source": "fetch"})
	fake.queue.append({"id": Mock.MARS, "ok": true, "message": "", "source": "fetch"})
	# Counts: 10 (12 startup - Earth - Mars-fail) + Earth + probe refetches +
	# Mars retry = 13 in flight; the three landings bring it back to 10 — the
	# 10 untouched startup jobs (Sun, Mercury, Venus, Jupiter, Saturn, Uranus,
	# Neptune, Pluto, Moon, Voyager 1).
	var refetched := await _wait_pending(sys, 10)
	_check(refetched, "all three refetches settle")
	_check(String(sys.body_info(Mock.EARTH)["data_state"]) == "valid"
		and String(sys.body_info(Mock.MARS)["data_state"]) == "valid",
		"landed refetches: Earth and Mars valid again (row prefix cleared)")
	_check(sys.get_body_node(Mock.MARS).visible, "the retried body renders after landing")
	# The probe's refetch landed ABOVE while the camera FOLLOWED it: the
	# landing gate (D99) must NOT re-focus — the user's zoom survives. (The
	# status line is NOT pinned here: a trailing background settle's "N in
	# flight" progress line legitimately has the last word in a multi-settle
	# drain round — M9's emission contract.)
	_check(rig.follow_id == probe_id and float(rig.follow_distance) == 500.0,
		"refetch landing for the FOLLOWED body keeps the user's zoom distance (D99)")

	# --- availability truncation: a SHORTER-than-cell window does NOT
	# resubmit (D100/D101): the API refuses windows wider than its
	# availability bound, so a truncated landing (the worker clamps to the
	# bound and retries) must not re-enter the refine loop every tick —
	# that storm costs a network round trip per sweep and flickers the
	# progress bar (user report 2027-01-01: MMX's loading bar reappearing
	# during playback). The settle records trunc_cell/trunc_tier (the
	# failed_cell pattern) and the refine gate skips the same cell+tier;
	# a tier move still refines (the pin below holds) ----------------------
	var jd_trunc: float = jd_before + 33.0
	var cell_trunc: Dictionary = WindowPolicyScript.window_for(jd_trunc, speed, "planet")
	# _jd strictly inside the cell's first day — deterministic: the grid
	# index survives a +1 d nudge from the cell's own t0 (pad 1.75 < 14).
	sys.set_time_jd(float(cell_trunc["t0"]) + 1.0)
	# A truncated landing: the window spans 5.5 d of the 14 d cell, INSIDE
	# it and covering the new _jd (t0+1) — the settle records the
	# truncation against the body's last recorded request (fetch_lo/hi).
	_seed_window(fake, Mock.EARTH, float(cell_trunc["t0"]) + 0.5, float(cell_trunc["t0"]) + 6.0, 13)
	fake.queue.append({"id": Mock.EARTH, "ok": true, "message": "", "source": "fetch"})
	var bodies: Dictionary = sys.get("_bodies")
	var earth_rec: Dictionary = bodies[Mock.EARTH]
	var trunc_done := false
	for i in range(0, 40):
		await process_frame
		if float(earth_rec["trunc_cell"]) > 0.0:
			trunc_done = true
			break
	_check(trunc_done, "a shorter-than-cell landing records the truncation (settle bookkeeping)")
	_check(float(earth_rec["trunc_cell"]) == float(cell_trunc["t0"])
		and int(earth_rec["trunc_tier"]) == 0
		and sys.get_body_node(Mock.EARTH).visible,
		"truncation recorded against the requested cell at tier 0; the body stays visible")
	# The gate: a sweep at the SAME cell+tier adds NO Earth request (no
	# resubmit storm). Mars/the probe may legitimately resubmit (their
	# windows moved out of coverage on the scrub) — the pin counts
	# EARTH's single-id requests only.
	var earth_before: int = _count_single(fake, Mock.EARTH)
	sys.call("_revalidate_all")
	_check(_count_single(fake, Mock.EARTH) == earth_before,
		"truncated window: a same-cell sweep does NOT resubmit (no progress-bar loop)")

	# --- the speed change: every valid body refines to the new tier -------------
	# A 14 d-span window cannot serve tier 1 (60 d): the refinement submits
	# the new span. (The 10 untouched startup bodies are in flight — skipped.)
	ctl.set_speed(100000.0) # speed_changed -> immediate revalidation
	var earth_refine: Array = _last_single(fake, Mock.EARTH)
	var mars_refine: Array = _last_single(fake, Mock.MARS)
	_check(not earth_refine.is_empty() and float(earth_refine[2]) - float(earth_refine[1]) == 60.0,
		"speed 1e5: Earth's window refines to the 60 d tier-1 span")
	_check(not mars_refine.is_empty() and float(mars_refine[2]) - float(mars_refine[1]) == 60.0,
		"speed 1e5: the retried body refines too (60 d span)")
	_check(String(sys.body_info(Mock.EARTH)["data_state"]) == "valid",
		"a refinement does NOT hide the body (the cached window still covers)")

	# --- remove_body: the roster drops, the follow releases, settles drop -------
	var probe_hits := [0]
	sys.mission_finished.connect(func(id: int, _ok: bool, _msg: String, _src: String) -> void: probe_hits[0] += int(id == probe_id))
	_check(sys.remove_body(probe_id), "remove_body drops the user-added body")
	_check(not sys.has_body(probe_id) and sys.body_info(probe_id).is_empty(), "the body is gone from the roster")
	_check(rig.follow_id == -1, "removing the FOLLOWED body releases the camera follow")
	_check(scene_rows.get_child_count() == 12, "the scene rows rebuilt: 12 bodies left")
	_check(not ui.get("_user_added").has(probe_id), "the user-added bookkeeping forgot the removed id")
	# A late settle for the removed id is DROPPED by the drain (its tier-1
	# refinement job was in flight when the body went away).
	fake.queue.append({"id": probe_id, "ok": true, "message": "", "source": "map"})
	await process_frame
	await process_frame
	_check(probe_hits[0] == 0, "a settle for a removed body is dropped (no mission_finished, no status churn)")

# --- (c) mock mode (the offline/harness fallback contract) ----------------------

func _test_mock_mode() -> void:
	print("--- (c) SolarSystem3D mock mode (injected mock provider) ---")
	var scene_res: Variant = load("res://scenes/SolarSystem3D.tscn")
	if scene_res == null:
		_check(false, "SolarSystem3D.tscn loads (mock group)")
		return
	var sys = scene_res.instantiate()
	sys.set_provider(MockProviderScript.new()) # the seam: no worker, no network
	root.add_child(sys)
	await process_frame
	if sys.get_body_node(Mock.SUN) == null:
		sys.call("_ready")
	await process_frame
	if sys.get_body_node(Mock.SUN) == null:
		_check(false, "scene builds (Sun node exists)")
		return

	_check(not sys.is_backend_mode(), "a plain mock provider keeps the scene OUT of backend mode")
	_check(int(sys.pending_fetch_count()) == 0, "no startup fetch in mock mode (the provider answers analytically)")
	_check(sys.backend_provider() == null, "no backend session (D64: mock-first until an opt-in)")
	_check(String(sys.data_note()) == "", "no data-source note in mock mode")
	var all_valid := true
	var all_visible := true
	for id in Mock.ORDER:
		var info: Dictionary = sys.body_info(id)
		if String(info["data_state"]) != "valid":
			all_valid = false
		var node = sys.get_body_node(id)
		if node != null and not node.visible:
			all_visible = false
	_check(all_valid, "every mock body is valid (the mock answers every instant)")
	_check(all_visible, "every mock body renders (the M5 visual baseline)")
	var ui: Variant = sys.get("_object_ui")
	var scene_rows: Variant = ui.get("_scene_rows")
	_check(scene_rows.get_child_count() == 12, "the scene rows show the full roster")
	var no_mark := true
	for row in scene_rows.get_children():
		var name_btn: Button = row.get_child(0)
		if String(name_btn.text).begins_with("⚠ ") or String(name_btn.text).begins_with("⏳ "):
			no_mark = false
	_check(no_mark, "no ⚠/⏳ anywhere in mock mode (every row plain)")

# Count the recorded single-id requests for `id` (the storm-guard pin).
func _count_single(fake, id: int) -> int:
	var n := 0
	for r in fake.seen_requests:
		var ids: Array = r[0]
		if ids.size() == 1 and int(ids[0]) == id:
			n += 1
	return n