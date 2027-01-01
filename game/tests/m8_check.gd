extends SceneTree
## M8 headless verification harness (CHANGELOG.md, M8, "Object management UI +
## spacecraft"). Five groups:
##
##   (a) mock ephemeris provider — the formalised provider interface
##       (D64) against mock_ephemeris.gd: catalog order/view,
##       state delegation, unknown-id guards, window_snapshot layout
##       (D37/D40), orbit geometry, layer mapping.
##   (b) backend ephemeris provider — same interface against the LIVE
##       session (skipped gracefully when the extension is not registered):
##       meta() `found` validation incl. the 400-is-an-asteroid trap (the
##       Moon is 301), catalog shape, cached-window state_at/snapshot
##       (disk cache, D35 — offline-safe), layer mapping. No bare
##       `SolvisBackend` identifier anywhere: the file parses without the
##       extension (same pattern as m6 group (b)).
##   (c) SolarSystem3D scene + UiObjectPanel integration (mock provider
##       injected through the M11 set_provider seam — the app path now
##       auto-selects the backend, and no gate may spawn the worker):
##       panel built with all layers on, NO implicit backend session at
##       startup, layer toggles via scene API AND checkbox wiring, the D97
##       scene object ROWS (roster contents, layer-filtered, per-row focus
##       + 🗑 remove), search & add result population (D84/D86 — a miss query
##       opts in to the backend; local hits and bare IDs stay mock-first),
##       add_body_from_meta meta pipeline (nil radius -> clamp), the public
##       M8 API surface.
##   (d) backend mission-window flow (skipped without the extension):
##       lazy session opt-in, search & add through the panel (already-rendered
##       status; the 400-trap select moved to the END of the group — M10
##       turns catalog-external adds into an async OBJ_DATA fetch
##       whose settle could land after the Earth window's and overwrite
##       the status), scene-level request_mission_window (M11 removed the
##       panel's Fetch row — fetching is automatic — the M8 API stays) with
##       a disk-cache-covered JD range (offline-safe), poll-to-settle, and
##       backend-served state after the window lands (a default-set body's
##       landing is quiet by design — M11 decision 4; the panel's focus
##       gate is pinned in m11_check).
##   (e) M10 OBJ_DATA physical-data flow (scripted fake, NO network):
##       search & add on a catalog-external id -> request_obj_data -> poll
##       drain -> physical_data_settled -> the panel adds (or updates) the
##       body from the fetched metadata; a failed OBJ_DATA (no physical
##       data — asteroid 400's real-world outcome) is reported and leaves
##       no body; fetch_progress stays silent for the OBJ_DATA family.
##   (f) D85/D86 full-catalog warm-up (scripted fake, NO network): a miss
##       query with NO session opts in and constructs one (D86 — typing is
##       the opt-in; D65 holds: never at startup); a session without the
##       listing methods keeps the search local; a cold-cache miss submits
##       the async MB-listing job once (a second miss while in flight does
##       not re-submit); a FAILED settle reports and leaves the search
##       local; the next miss re-submits and a SUCCESS settle lands the
##       listing — the current query re-scores against it (alias widening:
##       "luna" finds the Moon), _resolve_target widens too, and
##       fetch_progress stays silent. A WARM disk cache serves the listing
##       synchronously with no submission at all.
##
## Run:  timeout 180 godot --headless --path game --script res://tests/m8_check.gd
## Exit code 0 = every check passed.
##
## NOTE (same pattern as m5/m6/m7): scene/panel internals are reached through
## plain (untyped) vars and .get()/.call() — static resolution on base types
## fails at parse time in this build, and the global-script-class cache is
## empty for headless runs.

const Mock := preload("res://scripts/mock_ephemeris.gd")
const MockProviderScript := preload("res://scripts/mock_ephemeris_provider.gd")
const BackendProviderPath := "res://scripts/backend_ephemeris_provider.gd"

var _pass := 0
var _fail := 0
var _skip := 0

func _initialize() -> void:
	print("=== M8 headless verification ===")

	# (a) mock provider interface conformance (pure — no tree, no extension).
	_test_mock_provider()

	# (b) backend provider (skipped if the extension is not registered).
	_test_backend_provider()

	# (c) scene + object panel (needs the tree; _ready fires on the first frame).
	await _test_scene_panel()

	# (d) backend mission-window flow (skipped without the extension).
	await _test_backend_flow()

	# (e) M10 OBJ_DATA physical-data flow (scripted fake — no network, no
	# extension needed; the fake stands in for the backend session).
	await _test_objdata_flow()

	# (f) D85 full-catalog warm-up (scripted fake — no network, no extension
	# needed; the fake stands in for the backend session + its disk cache).
	await _test_mb_catalog_flow()

	print("")
	print("M8 result: %d passed, %d failed, %d skipped" % [_pass, _fail, _skip])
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

# --- (a) mock ephemeris provider: interface conformance ------------------------

func _test_mock_provider() -> void:
	print("--- (a) mock ephemeris provider (provider interface, mock source) ---")
	var mp = MockProviderScript.new()
	if mp == null:
		_check(false, "mock_ephemeris_provider.gd instantiates")
		return

	# Catalog: ids == Mock.ORDER (deterministic build order), view entries well-formed.
	# EMB (id 3, Earth–Moon barycenter) is deliberately NOT selectable — a
	# reference point, not a body.
	var ids = mp.catalog_ids()
	_check(ids == Mock.ORDER, "catalog_ids() == Mock.ORDER (12 bodies, deterministic)")
	_check(ids.size() == 12, "catalog has 12 ids (11 planetary + Voyager 1)")
	_check(not ids.has(Mock.EMB), "EMB (id 3) is NOT a selectable catalog body")
	var entries = mp.catalog_view()
	_check(entries.size() == 12, "catalog_view() has one entry per id")
	var e0: Dictionary = entries[0]
	_check(int(e0["id"]) == Mock.SUN and String(e0["name"]) == "Sun" and String(e0["kind"]) == "star",
		"first entry is the Sun (star)")
	var moon_kind := ""
	var voy_kind := ""
	for e in entries:
		var d: Dictionary = e
		if int(d["id"]) == Mock.MOON:
			moon_kind = String(d["kind"])
		if int(d["id"]) == Mock.VOYAGER1:
			voy_kind = String(d["kind"])
	_check(moon_kind == "moon", "Moon entry kind == 'moon'")
	_check(voy_kind == "spacecraft", "Voyager 1 entry kind == 'spacecraft'")

	# Ephemeris: delegation + guards.
	var st = mp.state_at(Mock.EARTH, Mock.J2000)
	var ref = Mock.state_at(Mock.EARTH, Mock.J2000)
	_check(st.size() == 6 and ref.size() == 6, "state_at returns 6-float states")
	var same := true
	for i in 6:
		if float(st[i]) != float(ref[i]):
			same = false
	_check(same, "state_at(Earth, J2000) delegates to Mock.state_at verbatim")
	var unknown = mp.state_at(999999, Mock.J2000)
	var zeros := true
	for i in 6:
		if float(unknown[i]) != 0.0:
			zeros = false
	_check(unknown.size() == 6 and zeros, "state_at(unknown id) -> six zeros (never crashes)")
	# D87 gate contract: state_found tells the scene whether this provider
	# can answer state_at — the mock answers every catalog body, and the
	# six-zeros answer for unknown ids counts as "not found".
	_check(mp.state_found(Mock.EARTH, Mock.J2000), "state_found(Earth): mock answers catalog bodies")
	_check(not mp.state_found(999999, Mock.J2000), "state_found(unknown): zeros are 'not found'")

	# Window snapshot layout (D37/D40): found/count/times/states/start/stop.
	var w = mp.window(Mock.EARTH)
	_check(bool(w["found"]), "window(Earth) found")
	var count := int(w["count"])
	_check(count > 0, "window(Earth) has samples (count %d)" % count)
	var times: PackedFloat64Array = w["times"]
	var states: PackedFloat64Array = w["states"]
	_check(times.size() == count and states.size() == count * 6, "times/states sizes match count")
	_check(w["start_jd"] != null and w["stop_jd"] != null, "window carries start/stop JD")
	var w2 = mp.window(999999)
	_check(not bool(w2["found"]) and int(w2["count"]) == 0, "window(unknown id) -> found:false, count 0")

	# Geometry: orbit lines / geocentric wiring.
	_check(not mp.has_orbit_line(Mock.SUN), "Sun has no orbit line")
	_check(mp.has_orbit_line(Mock.MOON), "Moon has an orbit line")
	_check(not mp.has_orbit_line(Mock.VOYAGER1), "Voyager 1 has no closed orbit line")
	_check(mp.is_geocentric(Mock.MOON) and not mp.is_geocentric(Mock.EARTH), "only the Moon is geocentric")
	_check(mp.orbit_parent(Mock.MOON) == Mock.EARTH, "Moon's orbit parent is Earth")
	_check(mp.orbit_parent(Mock.EARTH) == -1, "orbit_parent(Earth) == -1 (no parent)")
	var pts = mp.orbit_line_points(Mock.MOON, 5)
	_check(pts.size() == 5, "orbit_line_points honors n")
	_check(mp.orbit_line_points(999999, 5).size() == 0, "orbit_line_points(unknown) -> empty (guard)")

	# Layers + metadata.
	_check(mp.layer_of(Mock.MOON) == "moons", "layer_of(Moon) == moons")
	_check(mp.layer_of(Mock.SUN) == "planets", "layer_of(Sun) == planets")
	_check(mp.layer_of(Mock.VOYAGER1) == "spacecraft", "layer_of(Voyager 1) == spacecraft")
	_check(mp.layer_of(Mock.EARTH) == "planets", "layer_of(Earth) == planets")
	_check(mp.body_name(Mock.MOON) == "Moon", "body_name(Moon)")
	_check(mp.is_star(Mock.SUN) and not mp.is_star(Mock.EARTH), "is_star(Sun) only")
	_check(mp.radius_km(Mock.EARTH) > 0.0, "radius_km(Earth) > 0")
	_check(mp.color(Mock.SUN) is Color, "color(Sun) is a Color")
	_check(mp.has(Mock.MOON) and not mp.has(400), "has(): Moon yes, 400 (asteroid) no")

# --- (b) backend ephemeris provider (skipped without the extension) -----------

func _test_backend_provider() -> void:
	print("--- (b) backend ephemeris provider (live session, catalog + cached windows) ---")
	if not ClassDB.class_exists("SolvisBackend"):
		print("  SKIP  SolvisBackend not registered in this process (run the editor import pass, D9)")
		_skip += 1
		return
	# Runtime load behind the ClassDB guard (D57/D64): the script's bare
	# SolvisBackend global only resolves with the extension registered.
	var script: Script = load(BackendProviderPath)
	if script == null:
		_check(false, "backend_ephemeris_provider.gd loads with the extension registered")
		return
	var bp = script.new()
	if bp == null:
		_check(false, "backend provider constructs (SolvisBackend session)")
		return

	# meta(): the §7 search & add validation — `found` flags, incl. the traps.
	var m301: Dictionary = bp.meta(Mock.MOON)
	_check(bool(m301["found"]) and String(m301["name"]) == "Moon" and String(m301["kind"]) == "moon",
		"meta(301) found: Moon (kind 'moon')")
	var m400: Dictionary = bp.meta(400)
	_check(not bool(m400["found"]), "meta(400) NOT found — the 400-is-an-asteroid trap is caught")
	var m3: Dictionary = bp.meta(Mock.EMB)
	_check(not bool(m3["found"]), "meta(3) NOT found — EMB is not a selectable body")
	# M10/D70: the EMB is a reference point, not a body — the extension
	# refuses its OBJ_DATA fetch AT SUBMIT (0 enqueued; a live probe showed
	# its OBJ_DATA would parse a name, so the guard is explicit rather than
	# relying on the worker's empty-metadata rejection).
	_check(int(bp.request_obj_data(Mock.EMB)) == 0, "request_obj_data(EMB) refused at submit (D70)")
	var mnone: Dictionary = bp.meta(999999)
	_check(not bool(mnone["found"]), "meta(999999) not found")

	# Catalog: 11 planetary bodies (no spacecraft, no asteroids, no EMB —
	# the Earth–Moon barycenter is a reference point, not a body), id-sorted.
	var bids = bp.catalog_ids()
	_check(bids.size() == 11, "backend catalog has 11 bodies (default_planetary)")
	var sorted := true
	var prev := -999999999
	for id in bids:
		var v := int(id)
		if v < prev:
			sorted = false
		prev = v
	_check(sorted, "catalog_ids() is id-sorted")
	_check(bids.has(Mock.MOON) and not bids.has(Mock.VOYAGER1) and not bids.has(400)
		and not bids.has(Mock.EMB),
		"catalog: Moon in, Voyager 1, 400 and EMB out")
	var bview = bp.catalog_view()
	_check(bview.size() == 11, "catalog_view() has one entry per catalog body")

	# Cached window (disk cache, D35): an Earth J2000 window is on disk —
	# state_at/snapshot serve offline from it. The disk fallback picks a
	# window that COVERS the query (D103): a wider non-covering window
	# (a later live fetch) must not shadow it.
	var st = bp.state_at(Mock.EARTH, Mock.J2000)
	_check(st.size() == 6, "state_at returns 6 floats")
	var dist := sqrt(float(st[0]) * float(st[0]) + float(st[1]) * float(st[1]) + float(st[2]) * float(st[2]))
	_check(dist > 1.0e8 and dist < 2.0e8,
		"state_at(Earth, J2000) lands Earth at ~1.5e8 km (heliocentric cache, got %d km)" % int(dist))
	var unknown = bp.state_at(999999, Mock.J2000)
	var zeros := true
	for i in 6:
		if float(unknown[i]) != 0.0:
			zeros = false
	_check(zeros, "state_at(uncached id) -> six zeros (never crashes)")

	var snap = bp.window_snapshot(Mock.EARTH)
	_check(bool(snap["found"]), "window_snapshot(Earth) found (disk-cache fallback)")
	var count := int(snap["count"])
	_check(count >= 2, "Earth window has >= 2 samples (count %d)" % count)
	var times: PackedFloat64Array = snap["times"]
	var states: PackedFloat64Array = snap["states"]
	_check(times.size() == count and states.size() == count * 6, "snapshot sizes match count")
	_check(snap["start_jd"] != null and snap["stop_jd"] != null, "snapshot carries start/stop JD")
	var mono := true
	for i in range(1, count):
		if float(times[i]) <= float(times[i - 1]):
			mono = false
	_check(mono, "snapshot times are strictly increasing")
	var snap2 = bp.window_snapshot(999999)
	_check(not bool(snap2["found"]) and int(snap2["count"]) == 0, "window_snapshot(unknown) -> found:false")
	var wpass = bp.window(Mock.EARTH) # window() is the snapshot passthrough
	_check(bool(wpass["found"]), "window(Earth) passthrough == window_snapshot")

	# Layers/geometry from catalog kinds (provisional orbit lines, D-note).
	_check(bp.layer_of(Mock.MOON) == "moons", "layer_of(Moon) == moons (backend kind)")
	_check(bp.layer_of(Mock.SUN) == "planets", "layer_of(Sun) == planets")
	_check(bp.layer_of(Mock.PLUTO) == "planets", "layer_of(Pluto, dwarf planet) == planets")
	_check(bp.has_orbit_line(Mock.EARTH), "planets claim an orbit line")
	_check(not bp.has_orbit_line(Mock.SUN), "stars get no orbit line")
	_check(not bp.has_orbit_line(Mock.VOYAGER1), "catalog-external ids get no orbit line")
	_check(not bp.is_geocentric(Mock.MOON), "default catalog wires no geocentric parents yet (documented)")
	_check(bp.orbit_parent(Mock.MOON) == -1, "orbit_parent(no wired parent) == -1")
	_check(bp.body_name(Mock.MOON) == "Moon", "body_name(Moon)")
	_check(bp.body_name(999999) == "ID 999999", "body_name(unknown) falls back to 'ID n'")
	_check(bp.color(Mock.MOON) is Color, "color(Moon) is a Color")
	_check(bp.color(999999) is Color, "color(unknown) falls back to the external palette")
	_check(bp.has(Mock.EARTH) and not bp.has(400), "has(): Earth yes, 400 no")

# --- (c) SolarSystem3D scene + UiObjectPanel (mock-first, no extension needed) -

func _test_scene_panel() -> void:
	print("--- (c) SolarSystem3D + UiObjectPanel integration (mock-first) ---")
	var scene_res = load("res://scenes/SolarSystem3D.tscn")
	_check(scene_res != null, "SolarSystem3D.tscn loads")
	if scene_res == null:
		return
	var sys = scene_res.instantiate()
	# M11: inject the mock provider through the harness seam BEFORE the tree —
	# the app path now auto-selects the backend when the GDExtension is
	# registered, and no gate may spawn the Horizons worker or touch the network.
	sys.set_provider(MockProviderScript.new())
	root.add_child(sys)
	await process_frame
	if sys.get_body_node(Mock.SUN) == null:
		sys.call("_ready") # fallback: build manually if _ready() didn't fire
	await process_frame
	if sys.get_body_node(Mock.SUN) == null:
		_check(false, "scene builds (Sun node exists)")
		return

	# Panel exists with its widget set, all three layers ON by default.
	var ui = sys.get("_object_ui")
	_check(ui != null and ui is CanvasLayer, "ObjectUI child exists (CanvasLayer)")
	_check(ui != null and ui.get_node_or_null("ObjectControls") != null, "panel root 'ObjectControls' built")
	var planets: Variant = ui.get("_planets_check")
	var moons: Variant = ui.get("_moons_check")
	var craft: Variant = ui.get("_spacecraft_check")
	_check(planets != null and moons != null and craft != null, "three layer checkboxes exist")
	_check(planets.button_pressed and moons.button_pressed and craft.button_pressed,
		"all layers default ON (M5/M7 visual baseline untouched)")

	# D64: the scene NEVER constructs the backend session implicitly.
	_check(sys.backend_provider() == null, "no implicit backend session (D64: mock-first)")
	_check(sys.get("_provider") != null, "scene provider injected (mock by default)")

	# Catalog browser source: the scene's provider view (12 mock bodies,
	# EMB excluded).
	var entries = sys.catalog_entries()
	_check(entries.size() == 12, "catalog_entries() == provider catalog (12)")
	var e0: Dictionary = entries[0]
	_check(int(e0["id"]) == Mock.SUN, "browser starts at the Sun")

	# Layer toggles via the scene API: bodies + labels + orbit lines hide together.
	sys.set_layer_visible("moons", false)
	var moon_node = sys.get_body_node(Mock.MOON)
	var moon_label = sys.get_body_label(Mock.MOON)
	var nodes = sys.get("_orbit_nodes")
	var moon_orbit = nodes.get(Mock.MOON)
	_check(moon_node != null and not moon_node.visible, "hidden layer: Moon node invisible")
	_check(moon_label != null and not moon_label.visible, "hidden layer: Moon label invisible")
	_check(moon_orbit != null and not moon_orbit.visible, "hidden layer: Moon orbit line invisible")
	var earth_orbit = nodes.get(Mock.EARTH)
	_check(earth_orbit != null and earth_orbit.visible, "other layers untouched (Earth orbit visible)")
	sys.set_layer_visible("moons", true)
	_check(moon_node.visible and moon_label.visible and moon_orbit.visible, "layer restored")

	# Checkbox wiring (D56: Button.toggled fires on programmatic sets in this
	# build — m6 relies on the same behaviour).
	moons.button_pressed = false
	_check(not sys.get_body_node(Mock.MOON).visible, "Moons checkbox OFF hides the Moon layer")
	moons.button_pressed = true
	_check(sys.get_body_node(Mock.MOON).visible, "Moons checkbox ON restores the Moon layer")

	# Scene object rows (D97): the scene's OWN roster as ROWS — 12 default-set
	# bodies, one HBoxContainer per body (name Button + 🗑 Button carrying the
	# body's id), and the layer checkboxes filter the rows too (they hid 3D
	# bodies only before). Mock mode: every body's data state is "valid" (the
	# provider answers analytically) — no ⏳/⚠ prefixes (the gating is pinned
	# in m11_check against a scripted backend-mode session).
	var scene_rows: Variant = ui.get("_scene_rows")
	var scene_row_map: Dictionary = ui.get("_rows")
	var scene_info: Variant = ui.get("_scene_info")
	_check(scene_rows != null, "scene object rows exist (replace the old ItemList)")
	_check(scene_rows.get_child_count() == 12, "scene rows show the full 12-body roster")
	_check(scene_row_map.has(Mock.EARTH), "Earth present in the scene rows")
	var earth_row: Dictionary = scene_row_map.get(Mock.EARTH, {})
	var earth_remove_btn: Button = earth_row.get("remove", null)
	_check(earth_remove_btn != null and String(earth_remove_btn.text) == "🗑"
		and String(earth_remove_btn.tooltip_text).find("Earth") >= 0,
		"every row carries a 🗑 remove button naming its body")
	moons.button_pressed = false
	_check(scene_rows.get_child_count() == 11, "moons OFF filters the Moon out of the roster rows")
	moons.button_pressed = true
	_check(scene_rows.get_child_count() == 12, "moons ON restores the full roster rows")

	# The row's name Button focuses the camera on that body (gated on the
	# data state in backend mode). NOTE: in this build LineEdit.text_changed
	# does NOT fire on programmatic text sets — the harness drives panel
	# handlers directly through call(), the same idiom m7 uses for button
	# handlers.
	ui.call("_on_row_focus", Mock.EARTH)
	var rig = sys.get("_camera_rig")
	_check(rig.follow_id == Mock.EARTH, "scene row focus focuses the camera on Earth")
	_check(scene_info != null and scene_info.text.find("Earth") >= 0,
		"scene info line names the focused body")

	# Search & add (D84/D86): live results while typing. D86: a query the
	# local catalog cannot answer opts in to the backend right here —
	# ensure_backend_provider() is idempotent and only ever runs on this
	# user action, never at startup (D65 holds; typing IS the opt-in).
	# A cold host cache submits one real listing fetch here, a warm one
	# serves from disk — either way the reset below keeps the D84-semantics
	# assertions that follow cache-independent.
	var add_search: Variant = ui.get("_add_search")
	var add_results: Variant = ui.get("_add_results")
	var status: Variant = ui.get("_status_label")
	add_search.text = "zzz"
	ui.call("_on_add_search_changed", "zzz")
	_check(add_results.item_count == 0 and not add_results.visible,
		"non-matching query -> no results, list stays hidden")
	if ClassDB.class_exists("SolvisBackend"):
		_check(sys.backend_provider() != null,
			"a miss query opts in to the backend (D86 — typing is the opt-in)")
		ui.set("_mb_entries", []) # a warm-cache serve must not leak into the assertions below
	else:
		_check(sys.backend_provider() == null,
			"no extension -> a miss query cannot opt in; search stays local")
	add_search.text = "moon"
	ui.call("_on_add_search_changed", "moon")
	_check(add_results.item_count == 1 and int(add_results.get_item_metadata(0)) == Mock.MOON,
		"search 'moon' -> the Moon, metadata carries the id")
	_check(add_results.visible, "results list visible while matches exist")
	add_search.text = "399"
	ui.call("_on_add_search_changed", "399")
	_check(add_results.item_count == 1 and int(add_results.get_item_metadata(0)) == Mock.EARTH,
		"search '399' matches Earth by id")
	# Bare Horizons ID with no catalog match: an explicit Horizons-lookup
	# result keeps catalog-EXTERNAL bodies (asteroids, comets, spacecraft)
	# addable — the 400 trap stays reachable through the panel.
	add_search.text = "400"
	ui.call("_on_add_search_changed", "400")
	_check(add_results.item_count == 1 and add_results.get_item_text(0).find("Horizons") >= 0,
		"unmatched bare id -> one 'look it up on Horizons' result")
	_check(int(add_results.get_item_metadata(0)) == 400, "the lookup result carries the queried id")
	# The bare-ID path NEVER warms the listing (D84's bar, kept under D86):
	# the panel's listing must still be empty after this query.
	var mb_after_bare: Array = ui.get("_mb_entries")
	_check(mb_after_bare.is_empty(), "a bare-ID query never warms the listing")
	# Empty query hides the list again — the idle panel keeps its baseline rect.
	add_search.text = ""
	ui.call("_on_add_search_changed", "")
	_check(not add_results.visible, "empty query hides the results list")

	# add_body_from_meta: the meta pipeline (name/kind/radius/color from the
	# wire dict; nil radius clamps to MIN_RADIUS_UNITS).
	var meta: Dictionary = {
		"name": "Probe",
		"kind": "spacecraft",
		"radius_km": null, # Option<f64> nil (D39)
		"color": {"r": 0.5, "g": 0.9, "b": 0.5},
	}
	_check(sys.add_body_from_meta(1234567, meta), "add_body_from_meta accepts a fresh external id")
	var probe = sys.get_body_node(1234567)
	_check(probe != null and probe.name == "Probe", "external body node named from meta")
	var probe_label = sys.get_body_label(1234567)
	_check(probe_label != null and probe_label.text == "Probe", "external label from meta")
	_check(sys.layer_of_body(1234567) == "spacecraft", "meta kind 'spacecraft' -> spacecraft layer")
	var pmesh: SphereMesh = probe.mesh
	_check(pmesh.radius == 0.5, "nil radius_km -> clamped to MIN_RADIUS_UNITS (0.5)")
	_check(not sys.add_body_from_meta(1234567, meta), "re-adding the same id is refused")
	sys.set_layer_visible("spacecraft", false)
	_check(not probe.visible, "runtime-added body honours its layer toggle")
	sys.set_layer_visible("spacecraft", true)
	_check(probe.visible, "layer restored for the runtime-added body")

	# Public M8 API surface. Opening epoch (D90): the scene adopts the wall
	# clock at startup (paused), in step with its controller — well past the
	# J2000 epoch the pre-fix default sat on.
	var ctl = sys.get("_time_controller")
	_check(ctl != null and absf(sys.sim_jd() - float(ctl.current_jd())) < 1e-9
		and sys.sim_jd() > Mock.J2000 + 3650.0,
		"sim_jd() opens at the wall clock (paused; in step with the controller)")
	var body_ids = sys.body_ids()
	_check(body_ids.size() == 13 and body_ids[body_ids.size() - 1] == 1234567,
		"body_ids(): 12 catalog + 1 external, sorted")
	_check(sys.has_body(Mock.MOON) and not sys.has_body(400), "has_body() tracks rendered ids")
	_check(sys.layer_of_body(400) == "", "layer_of_body(unknown) == ''")

	# Selecting the lookup result runs the add flow with a REAL backend
	# session when the extension is registered: the 400-trap must surface as
	# 'not found' through the panel.
	if ClassDB.class_exists("SolvisBackend"):
		add_search.text = "400"
		ui.call("_on_add_search_changed", "400")
		add_results.item_selected.emit(0)
		_check(status.text.find("not found") >= 0, "panel add(400): meta() rejects the asteroid id")
		# M10: a catalog-external id now kicks off an async OBJ_DATA fetch
		# instead of dead-ending — the announcement is same-frame deterministic.
		_check(status.text.find("OBJ_DATA") >= 0, "panel add(400): physical-data fetch announced (M10)")
	else:
		add_search.text = "400"
		ui.call("_on_add_search_changed", "400")
		add_results.item_selected.emit(0)
		_check(status.text.find("Backend unavailable") >= 0,
			"panel add(400) without the extension: graceful 'backend unavailable'")

# --- (d) backend mission-window flow (skipped without the extension) ----------

func _test_backend_flow() -> void:
	print("--- (d) backend mission-window flow (lazy opt-in, panel-driven fetch) ---")
	if not ClassDB.class_exists("SolvisBackend"):
		print("  SKIP  SolvisBackend not registered in this process (run the editor import pass, D9)")
		_skip += 1
		return
	var scene_res = load("res://scenes/SolarSystem3D.tscn")
	if scene_res == null:
		_check(false, "SolarSystem3D.tscn loads")
		return
	var sys2 = scene_res.instantiate()
	sys2.set_provider(MockProviderScript.new()) # M11: mock injected (no auto-backend in gates)
	root.add_child(sys2)
	await process_frame
	if sys2.get_body_node(Mock.SUN) == null:
		sys2.call("_ready")
	await process_frame
	if sys2.get_body_node(Mock.SUN) == null:
		_check(false, "second scene instance builds")
		return
	var ui2 = sys2.get("_object_ui")

	# Lazy session opt-in: created on first search & add use, idempotent after.
	var bp1 = sys2.ensure_backend_provider()
	_check(bp1 != null, "ensure_backend_provider() constructs the session with the extension present")
	var bp2 = sys2.ensure_backend_provider()
	_check(bp1 == bp2 and sys2.backend_provider() == bp1, "ensure is idempotent; backend_provider() exposes the same session")

	# Search & add through the panel: meta() validation end to end.
	var add_search: Variant = ui2.get("_add_search")
	var add_results: Variant = ui2.get("_add_results")
	var status: Variant = ui2.get("_status_label")
	# The 400 asteroid-trap select moved to the END of this group — M10 turns
	# catalog-external adds into an async OBJ_DATA fetch whose settle
	# could land after the Earth window's and overwrite the status (see the
	# M10 block below).
	add_search.text = "moon"
	ui2.call("_on_add_search_changed", "moon")
	add_results.item_selected.emit(0)
	_check(status.text.find("already rendered") >= 0,
		"panel add(301): Moon is in the mock catalog -> 'already rendered'")
	_check(sys2.has_body(Mock.MOON), "Moon stays rendered exactly once")

	# Scene-level mission-window fetch with a DISK-CACHE-COVERED range
	# (the recorded Earth fixture: 2000-01-01 12:00 .. 2000-01-07 12:00 @1d,
	# JD J2000 .. +6 — the same window m9 group (b) pins on disk). M11 removed
	# the panel's Fetch row — fetching is fully automatic now — but the M8
	# scene API (request_mission_window) stays, and this group pins the wire
	# end to end: non-blocking submit, poll-to-settle, backend-served state.
	var n2: int = sys2.request_mission_window(Mock.EARTH, Mock.J2000, Mock.J2000 + 6.0, "1d")
	_check(n2 >= 1, "request_mission_window submitted (non-blocking, D30)")
	var pending = sys2.get("_pending_fetches")
	_check(pending.size() >= 1, "scene tracks the in-flight job")

	# Poll-to-settle: the scene drains poll_ready() every frame (_process).
	var settled := false
	for i in range(0, 240):
		await process_frame
		if sys2.get("_pending_fetches").is_empty():
			settled = true
			break
	_check(settled, "mission-window job settled within the frame budget (disk-cache serve)")
	# M11 (decision 4): a DEFAULT-set body's landing is quiet — no camera
	# focus, no status churn (the panel focuses only user-added ids; the
	# gate itself is pinned in m11_check). The state-source switch below is
	# the landing's real observable.

	# The state source switched: Earth now interpolates from the backend's
	# cached window (Rust-side, D58) — measurably different from the mock
	# Kepler approximation, and at a sane heliocentric distance. Pin the sim
	# instant INSIDE the fetched window first: M11 range honesty means the
	# backend answers found:false outside the sampled range, so an unpinned
	# wall-clock instant would fall back to the mock instead of switching.
	sys2.set_time_jd(Mock.J2000 + 1.0)
	var v_units: Vector3 = sys2.call("_state_units", 399)
	var mst = Mock.state_at(399, Mock.J2000)
	var mock_units := Vector3(float(mst[0]) / 100000.0, float(mst[1]) / 100000.0, float(mst[2]) / 100000.0)
	_check((v_units - mock_units).length() > 10.0,
		"scene state for Earth comes from the backend session (differs from mock Kepler)")
	_check(v_units.length() > 1000.0 and v_units.length() < 2000.0,
		"backend-served Earth sits at ~1500 units (~1.5e8 km, heliocentric)")

	# M10: searching a CATALOG-EXTERNAL id (400 — the asteroid trap) and
	# selecting the Horizons-lookup result kicks off an async OBJ_DATA
	# physical-data fetch: meta() says not found, the panel submits
	# request_obj_data (D30 — the session enqueues, the scene tracks it,
	# _process drains it), and the settle arrives later as
	# physical_data_settled. The select runs LAST in this group because the
	# settle could land at any point (offline: network error; online:
	# Horizons answers an empty OBJ_DATA for asteroids, which the worker
	# rejects) and would overwrite the status label the checks above pin.
	add_search.text = "400"
	ui2.call("_on_add_search_changed", "400")
	add_results.item_selected.emit(0)
	_check(status.text.find("not found") >= 0, "panel add(400): the asteroid id is rejected by meta()")
	_check(status.text.find("OBJ_DATA") >= 0, "add(400): physical-data fetch announced (M10)")
	_check(sys2.pending_objdata_count() == 1, "scene tracks the in-flight OBJ_DATA job")

# --- scripted fake backend session (M10 OBJ_DATA flow) -------------------------

## Stands in for backend_ephemeris_provider.gd against the D30 poll contract
## (m9's FakeBackend pattern): the panel's search & add runs ensure_backend_provider
## -> meta / request_obj_data, and the scene's _process drain calls poll_ready /
## color on the session — the fake settles OBJ_DATA jobs exactly when the test
## wants. meta() answers found:false for every id (the catalog-external
## stand-in the search & add path needs); request_obj_data() records the
## submission and enqueues 1 (the extension's real guard only refuses id 3).
class ObjDataFake:
	var queue := [] # pending outcomes, drained by poll_ready() in order
	var seen_requests := [] # ids passed to request_obj_data()

	func request_obj_data(id: int) -> int:
		seen_requests.append(id)
		return 1

	func poll_ready() -> Array:
		var out := []
		while not queue.is_empty():
			out.append(queue.pop_front())
		return out

	func meta(id: int) -> Dictionary:
		return {"id": id, "found": false}

	func state_found(_id: int, _jd: float) -> bool:
		return false # no state_at on this fake — the scene falls back to mock

	func color(id: int) -> Color:
		return Color(0.5, 0.9, 0.5, 1.0) # external-body palette (D3)


## Counts fetch_progress emissions (M9/D77): the M10 contract is that OBJ_DATA
## settles NEVER move the progress bar — the counter must stay 0 throughout
## group (e).
class ProgressCounter:
	var n := 0

	func bump(_pending: int) -> void:
		n += 1


# --- (e) M10 OBJ_DATA physical-data flow (scripted fake, no network) -----------

func _test_objdata_flow() -> void:
	print("--- (e) M10 OBJ_DATA physical-data flow (scripted fake session) ---")
	var scene_res = load("res://scenes/SolarSystem3D.tscn")
	if scene_res == null:
		_check(false, "SolarSystem3D.tscn loads")
		return
	var sys3 = scene_res.instantiate()
	sys3.set_provider(MockProviderScript.new()) # M11: mock injected (no auto-backend in gates)
	root.add_child(sys3)
	await process_frame
	if sys3.get_body_node(Mock.SUN) == null:
		sys3.call("_ready") # fallback: build manually if _ready() didn't fire
	await process_frame
	if sys3.get_body_node(Mock.SUN) == null:
		_check(false, "scene builds (Sun node exists)")
		return
	var ui3 = sys3.get("_object_ui")
	var add_search: Variant = ui3.get("_add_search")
	var add_results: Variant = ui3.get("_add_results")
	var status: Variant = ui3.get("_status_label")

	# Scripted session injected harness-side (m9's pattern — direct member
	# assignment on the untyped scene var): ensure_backend_provider() returns
	# it verbatim (idempotent short-circuit), so the panel's search & add runs
	# against the fake — no network, no extension needed.
	var fake := ObjDataFake.new()
	sys3._backend_provider = fake
	var counter := ProgressCounter.new()
	sys3.fetch_progress.connect(counter.bump)

	# --- success: add the body from the fetched metadata -----------------------
	var probe := 9000001 # fictional catalog-external id
	add_search.text = str(probe) # no catalog match -> Horizons-lookup result
	ui3.call("_on_add_search_changed", str(probe))
	add_results.item_selected.emit(0)
	_check(status.text.find("not found") >= 0, "add(%d): catalog-external id -> not-found status" % probe)
	_check(status.text.find("OBJ_DATA") >= 0, "add(%d): physical-data fetch announced (M10)" % probe)
	_check(fake.seen_requests == [probe], "scene submitted request_obj_data(%d)" % probe)
	_check(sys3.pending_objdata_count() == 1, "scene tracks the in-flight OBJ_DATA job")
	_check(sys3.pending_fetch_count() == 0, "OBJ_DATA submissions do NOT touch the window counter")

	# The worker's success wire shape (D30 — lib.rs poll_ready): kind
	# "objdata" + the parsed physical metadata (nil-safe Option fields).
	fake.queue.append({
		"id": probe, "ok": true, "message": "", "kind": "objdata",
		"source": "fetch",
		"name": "Test Probe A",
		"radius_km": 1200.0,
		"axial_tilt_deg": 12.3,
		"spin_period_hr": 9.9,
	})
	var added := false
	for i in range(0, 30):
		await process_frame
		if sys3.has_body(probe):
			added = true
			break
	_check(added, "OBJ_DATA success settle adds the body (physical_data_settled -> panel)")
	_check(sys3.get_body_label(probe).text == "Test Probe A", "added body carries the fetched name")
	_check(status.text.find("Added") >= 0, "status reports the added body")
	# 1200 km -> 1200/100000 * 50 = 0.6 units (total factor 50, inside the
	# floor..100 clamp — D90's formula leaves this pin byte-identical).
	var rec = sys3.get("_bodies").get(probe)
	_check(rec != null and absf(float(rec["radius_units"]) - 0.6) < 0.001,
		"mesh radius from the fetched radius_km (0.6 units, unclamped)")
	_check(rec != null and float(rec["spin_hr"]) == 9.9 and float(rec["tilt_deg"]) == 12.3,
		"body record carries the fetched tilt + spin period")
	_check(counter.n == 0, "OBJ_DATA settles never emit fetch_progress (M9 bar = windows only)")

	# --- update: a second settle for a rendered id refreshes, not duplicates ----
	add_search.text = str(probe)
	ui3.call("_on_add_search_changed", str(probe))
	add_results.item_selected.emit(0)
	_check(fake.seen_requests == [probe, probe], "add(%d) again: a second OBJ_DATA job is submitted" % probe)
	fake.queue.append({
		"id": probe, "ok": true, "message": "", "kind": "objdata",
		"source": "fetch",
		"name": "Test Probe A",
		"radius_km": 2000.0,
		"axial_tilt_deg": null, # Horizons omitted the fields: nil -> 0.0 (D39)
		"spin_period_hr": null,
	})
	var updated := false
	for i in range(0, 30):
		await process_frame
		if status.text.find("updated") >= 0:
			updated = true
			break
	_check(updated, "second settle updates the rendered body (update_body_from_meta)")
	rec = sys3.get("_bodies").get(probe)
	_check(rec != null and absf(float(rec["radius_units"]) - 1.0) < 0.001,
		"update refreshed the mesh radius (2000 km -> 1.0 units)")
	_check(rec != null and float(rec["spin_hr"]) == 0.0 and float(rec["tilt_deg"]) == 0.0,
		"nil tilt/spin in the update clear the body's spin state")

	# --- failure: reported, no body, trackers drained ---------------------------
	var miss := 9000002 # fictional id whose OBJ_DATA answers nothing
	add_search.text = str(miss)
	ui3.call("_on_add_search_changed", str(miss))
	add_results.item_selected.emit(0)
	_check(status.text.find("not found") >= 0 and status.text.find("OBJ_DATA") >= 0,
		"add(%d): fetch announced before the failure" % miss)
	# A FAILED OBJ_DATA arrives as kind "window" (D30 wire shape) — the drain
	# routes it by pending-list membership (asteroid 400's real-world outcome:
	# Horizons answers no physical data, the worker rejects the empty metadata).
	fake.queue.append({"id": miss, "ok": false, "message": "no physical data reported", "kind": "window"})
	var reported := false
	for i in range(0, 30):
		await process_frame
		if status.text.find("failed") >= 0:
			reported = true
			break
	_check(reported, "failed OBJ_DATA settle is reported (Physical data fetch failed)")
	_check(not sys3.has_body(miss), "failed OBJ_DATA leaves no body")
	_check(sys3.pending_objdata_count() == 0, "both settles drained the OBJ_DATA tracker")
	_check(counter.n == 0, "fetch_progress stayed silent through the whole OBJ_DATA flow")

# --- scripted fake backend session (D85/D86 full-catalog warm-up) --------------

## Stands in for backend_ephemeris_provider.gd for the MB-listing flow
## (ObjDataFake's pattern): mb_catalog() is the synchronous disk-cache read
## (test-controlled — `disk`), request_mb_catalog() records submissions, and
## the queue drains `kind: "mb"` settles through the scene's poll contract
## (D30). meta() answers found:false for every id (the catalog-external
## stand-in the add flow needs if a result is ever selected).
class MbFake:
	var disk := [] # what the synchronous mb_catalog() read returns
	var queue := [] # pending settles, drained by poll_ready() in order
	var seen_requests := 0 # submissions recorded by request_mb_catalog()

	func mb_catalog() -> Array:
		return disk

	func request_mb_catalog() -> int:
		seen_requests += 1
		return 1

	func poll_ready() -> Array:
		var out := []
		while not queue.is_empty():
			out.append(queue.pop_front())
		return out

	func meta(id: int) -> Dictionary:
		return {"id": id, "found": false}

	func color(_id: int) -> Color:
		return Color(0.5, 0.9, 0.5, 1.0) # external-body palette (D3), mirrors ObjDataFake

	func state_found(_id: int, _jd: float) -> bool:
		return false # no state_at on this fake — the scene falls back to mock

# --- (f) D85/D86 full-catalog warm-up (scripted fake, no network) --------------

func _test_mb_catalog_flow() -> void:
	print("--- (f) D85/D86 full-catalog warm-up (scripted fake session) ---")
	var scene_res = load("res://scenes/SolarSystem3D.tscn")
	if scene_res == null:
		_check(false, "SolarSystem3D.tscn loads")
		return
	var sys4 = scene_res.instantiate()
	sys4.set_provider(MockProviderScript.new()) # M11: mock injected (no auto-backend in gates)
	root.add_child(sys4)
	await process_frame
	if sys4.get_body_node(Mock.SUN) == null:
		sys4.call("_ready") # fallback: build manually if _ready() didn't fire
	await process_frame
	if sys4.get_body_node(Mock.SUN) == null:
		_check(false, "scene builds (Sun node exists)")
		return
	var ui4 = sys4.get("_object_ui")
	var add_search: Variant = ui4.get("_add_search")
	var add_results: Variant = ui4.get("_add_results")
	var status: Variant = ui4.get("_status_label")

	# (1) D86 opt-in: a miss query with NO session constructs one right here
	# — ensure_backend_provider() (idempotent, user-action only, never at
	# startup; D65 holds — typing IS the opt-in). The query still yields no
	# local results. On a cold host cache this submits one real listing
	# fetch; its settle is NEVER drained (scenario (3) swaps the provider
	# synchronously, before any frame can poll it — and dropping a provider
	# mid-job is safe: the Rust worker's JoinHandle is discarded and the
	# thread exits when the sender drops, so nothing blocks). The panel's
	# listing + the scene's pending flag are reset so the scripted scenarios
	# below stay deterministic regardless of the host's cache state.
	add_search.text = "luna"
	ui4.call("_on_add_search_changed", "luna")
	if ClassDB.class_exists("SolvisBackend"):
		_check(sys4.backend_provider() != null,
			"a miss query with no session opts in to the backend (D86)")
	else:
		_check(sys4.backend_provider() == null,
			"no extension -> the opt-in cannot construct a session; search stays local")
	ui4.set("_mb_entries", []) # a warm-cache serve must not leak into the fake-driven scenarios
	sys4._pending_mb = false # a cold-cache real submission must not trip the in-flight guard

	# (2) A session WITHOUT the listing methods (the plain harness fake)
	# keeps the search local — no crash, no submission.
	var plain := ObjDataFake.new()
	sys4._backend_provider = plain
	add_search.text = "luna"
	ui4.call("_on_add_search_changed", "luna")
	_check(add_results.item_count == 0 and not add_results.visible,
		"session without mb_catalog() -> warm-up skips, search stays local")

	# (3) Cold cache: the miss query submits the async listing job exactly
	# once and announces it. A bare-ID query (even one that misses locally)
	# takes the synthetic-lookup path instead — it never warms (D84).
	var fake := MbFake.new()
	sys4._backend_provider = fake
	var counter := ProgressCounter.new()
	sys4.fetch_progress.connect(counter.bump)
	add_search.text = "9000001"
	ui4.call("_on_add_search_changed", "9000001")
	_check(add_results.item_count == 1 and add_results.get_item_text(0).find("Horizons") >= 0,
		"unmatched bare id -> the 'look it up on Horizons' result, no warm-up")
	_check(fake.seen_requests == 0, "a bare-ID query never warms the listing (D84)")
	add_search.text = "luna"
	ui4.call("_on_add_search_changed", "luna")
	_check(fake.seen_requests == 1, "cold-cache miss -> the listing fetch is submitted once")
	_check(sys4.pending_horizons_catalog() == 1, "scene tracks the in-flight listing job")
	_check(status.text.find("full Horizons catalog") >= 0,
		"warm-up announces the pending listing fetch")
	add_search.text = "vesta"
	ui4.call("_on_add_search_changed", "vesta")
	_check(fake.seen_requests == 1, "a second miss while in flight does not re-submit")

	# (4) A FAILED settle clears the pending flag, reports, and leaves the
	# search on the local catalog (no listing to load).
	fake.queue.append({"id": -1, "ok": false, "message": "network unreachable", "kind": "mb", "source": ""})
	var failed := false
	for i in range(0, 30):
		await process_frame
		if status.text.find("unavailable") >= 0:
			failed = true
			break
	_check(failed, "failed mb settle is reported (search stays on the local catalog)")
	_check(sys4.pending_horizons_catalog() == 0, "the failed listing job drained the pending flag")
	_check(not add_results.visible, "no results while the listing never loaded")

	# (5) The next miss re-submits (the failure did not wedge the warm-up),
	# and a SUCCESS settle lands the listing: the CURRENT query re-scores
	# against it — alias widening, "luna" finds the Moon.
	add_search.text = "luna"
	ui4.call("_on_add_search_changed", "luna")
	_check(fake.seen_requests == 2, "a miss after the failure re-submits the listing fetch")
	fake.queue.append({
		"id": -1, "ok": true, "message": "", "kind": "mb", "source": "",
		"entries": [
			{"id": Mock.MOON, "name": "Moon", "designation": "", "aliases": "Luna"},
			{"id": 9000001, "name": "Test Comet", "designation": "", "aliases": ""},
			{"id": 9000003, "name": "Test Asteroid", "designation": "", "aliases": ""},
		],
	})
	var landed := false
	for i in range(0, 30):
		await process_frame
		if status.text.find("Full Horizons catalog loaded") >= 0:
			landed = true
			break
	_check(landed, "successful mb settle lands the listing and reports it")
	_check(add_results.item_count == 1 and int(add_results.get_item_metadata(0)) == Mock.MOON,
		"the current query re-scores against the listing: 'luna' -> the Moon via its alias")
	_check(add_results.visible, "widened results are visible")
	var r_luna: Dictionary = ui4.call("_resolve_target", "luna")
	_check(bool(r_luna["found"]) and int(r_luna["id"]) == Mock.MOON,
		"_resolve_target widens to the listing too ('luna' -> the Moon id)")
	# D87 protocol: `found` separates "unresolved" from a legitimate NEGATIVE
	# id (the old -1 sentinel collided with every spacecraft id).
	var r_neg: Dictionary = ui4.call("_resolve_target", "-239")
	_check(bool(r_neg["found"]) and int(r_neg["id"]) == -239,
		"bare negative id resolves ('-239' -> -239, the MMX regression)")
	var r_empty: Dictionary = ui4.call("_resolve_target", "")
	_check(not bool(r_empty["found"]) and int(r_empty["hits"]) == 0,
		"empty text -> found:false, hits:0 (not a sentinel id)")
	var r_amb: Dictionary = ui4.call("_resolve_target", "test")
	_check(not bool(r_amb["found"]) and int(r_amb["hits"]) >= 2,
		"ambiguous text -> found:false with hits>1 ('test' matches the listing rows)")
	_check(counter.n == 0, "mb settles never emit fetch_progress (M9 bar = windows only)")

	# D87: OBJ_DATA failure where the listing knows the id — a spacecraft's
	# envelope is a mission narrative (no target header, no radius lines), so
	# the worker refuses, but the body is still addable from the listing's
	# name and its mission window (VECTORS) is independent of OBJ_DATA. The
	# settles are simulated directly (the drain's wire shape); the request
	# path stays fake-free.
	ui4.call("_on_physical_data_settled", 9000003, false,
		"Horizons reported no physical data for this id", {})
	_check(sys4.has_body(9000003),
		"OBJ_DATA failure + listing knows the id -> body added from the listing")
	_check(status.text.find("Horizons listing") >= 0,
		"fallback status names the listing source, not the bare failure")
	# An id the listing does NOT know keeps the plain failure report.
	ui4.call("_on_physical_data_settled", 9000099, false,
		"Horizons reported no physical data for this id", {})
	_check(not sys4.has_body(9000099), "listing-unknown id: no body added")
	_check(status.text.find("Physical data fetch failed") >= 0,
		"listing-unknown id keeps the plain failure report")
	# An already-rendered body is not re-added (and not re-coloured) by the
	# fallback — it keeps its previous visuals.
	ui4.call("_on_physical_data_settled", Mock.MOON, false, "network unreachable", {})
	_check(status.text.find("Physical data fetch failed") >= 0,
		"already-rendered id: fallback skips the add, failure is reported")

	# (6) Warm disk cache (second scene): the synchronous read serves the
	# listing with NO submission and NO pending job — the query re-scores
	# immediately. This is the offline steady state: the listing is
	# near-static, so later sessions never touch the network for it.
	var sys5 = scene_res.instantiate()
	sys5.set_provider(MockProviderScript.new()) # M11: mock injected (no auto-backend in gates)
	root.add_child(sys5)
	await process_frame
	if sys5.get_body_node(Mock.SUN) == null:
		sys5.call("_ready") # fallback: build manually if _ready() didn't fire
	await process_frame
	if sys5.get_body_node(Mock.SUN) == null:
		_check(false, "second scene builds (sync-disk group)")
		return
	var ui5 = sys5.get("_object_ui")
	var add_search5: Variant = ui5.get("_add_search")
	var add_results5: Variant = ui5.get("_add_results")
	var status5: Variant = ui5.get("_status_label")
	var warm_fake := MbFake.new()
	warm_fake.disk = [
		{"id": Mock.MOON, "name": "Moon", "designation": "", "aliases": "Luna"},
		{"id": 9000001, "name": "Test Comet", "designation": "", "aliases": ""},
	]
	sys5._backend_provider = warm_fake
	add_search5.text = "luna"
	ui5.call("_on_add_search_changed", "luna")
	_check(warm_fake.seen_requests == 0, "warm disk cache -> no submission at all")
	_check(sys5.pending_horizons_catalog() == 0, "sync disk serve leaves no pending job")
	_check(add_results5.item_count == 1 and int(add_results5.get_item_metadata(0)) == Mock.MOON,
		"warm disk cache serves synchronously: 'luna' -> the Moon via its alias")
	_check(status5.text.find("offline disk cache") >= 0, "status names the offline disk-cache serve")