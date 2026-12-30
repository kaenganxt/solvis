extends SceneTree
## MMX end-to-end probe (user report, 2026-12-30): the object panel's
## search & add + mission-window Fetch against a REAL spacecraft — MMX,
## Horizons id -239 (JAXA Martian Moons eXploration, launched
## 2026-10-19, cruise phase as of this writing). The reported failures:
##
##   1. selecting the MMX search result -> "Physical data fetch failed
##      for ID -239: Horizons reported no physical data for this id"
##      (the OBJ_DATA envelope is a mission narrative: no `Target body
##      name:` header, no radius lines -> the worker's empty-meta refusal,
##      worker.rs process_obj_data).
##   2. Fetch afterwards -> "Enter a valid Horizons ID or body name first."
##
## Both are fixed (D87): the OBJ_DATA narrative envelope is accepted via the
## MB listing-name fallback, and _resolve_target now reports {id, found,
## hits} (the old -1 sentinel collided with negative spacecraft ids), so
## MMX searches, adds, and fetches end to end. This probe is the kept
## end-to-end check for that flow.
##
## The probe drives the real flow (signal-argument discipline: handlers via
## call(), D56 quirk class) and prints every status transition + settle
## payload, so both paths are observable end to end. Network is REAL (the
## extension is present): OBJ_DATA + VECTORS hit ssd.jpl.nasa.gov. Waits
## are wall-clock bounded — headless frames run unthrottled, so frame
## counts alone cannot bound a network round trip (Time.get_ticks_msec;
## OS.get_ticks_msec does not exist in this build, §4).
##
## Run: godot --headless --path game --script res://probes/mmx_probe.gd

const Mock := preload("res://scripts/mock_ephemeris.gd")

func _init() -> void:
	var scene_res: Variant = load("res://scenes/SolarSystem3D.tscn")
	if scene_res == null:
		print("MMX PROBE FAIL: SolarSystem3D.tscn missing")
		quit(1)
	var sys = scene_res.instantiate() # default mock provider (D49)
	root.add_child(sys)
	await process_frame
	if sys.get_body_node(Mock.SUN) == null:
		sys.call("_ready") # fallback: build manually if _ready() didn't fire
	await process_frame
	var ui: Variant = sys.get("_object_ui")
	var add_search: Variant = ui.get("_add_search")
	var add_results: Variant = ui.get("_add_results")
	var status: Variant = ui.get("_status_label")

	# Watch both settle families (the drain emits these; D30 poll contract).
	sys.physical_data_settled.connect(func(id: int, ok: bool, message: String, meta: Dictionary) -> void:
		print("  [settle] physical_data id=%d ok=%s msg=%s meta=%s" % [id, ok, message, meta]))
	sys.mission_finished.connect(func(id: int, ok: bool, message: String, source: String) -> void:
		print("  [settle] mission id=%d ok=%s msg=%s source=%s" % [id, ok, message, source]))

	# --- 1) type "mmx" (the user's query) ------------------------------------
	# text_changed does NOT fire on programmatic sets (D56 quirk class) —
	# drive the handler with the signal argument, like the gates do.
	add_search.text = "mmx"
	ui.call("_on_add_search_changed", "mmx")
	await process_frame
	var mb: Array = ui.get("_mb_entries")
	var listing_name := ""
	for e in mb:
		var d: Dictionary = e
		if int(d["id"]) == -239:
			listing_name = String(d.get("name", ""))
	print("[1] search 'mmx': results=%d visible=%s listing=%d bodies" % [add_results.item_count, add_results.visible, mb.size()])
	for i in add_results.item_count:
		print("    [%d] %s  (id %d)" % [i, add_results.get_item_text(i), int(add_results.get_item_metadata(i))])
	print("    listing name for -239: '%s'" % listing_name)
	print("    status: %s" % status.text)

	# --- 2) select the MMX result (the user's click) --------------------------
	var sel := -1
	for i in add_results.item_count:
		if int(add_results.get_item_metadata(i)) == -239:
			sel = i
	if sel < 0:
		print("MMX PROBE FAIL: -239 not among the search results")
		quit(1)
	ui.call("_on_add_result_selected", sel)
	print("[2] after selecting MMX: pending_objdata=%d" % sys.pending_objdata_count())
	print("    status: %s" % status.text)

	# --- 3) the OBJ_DATA settle (REAL network; wall-clock bound) --------------
	var deadline := Time.get_ticks_msec() + 60000
	while sys.pending_objdata_count() > 0 and Time.get_ticks_msec() < deadline:
		await process_frame
	print("[3] OBJ_DATA settled: has_body(-239)=%s layer=%s" % [sys.has_body(-239), sys.layer_of_body(-239)])
	print("    status: %s" % status.text)

	# --- 4) Fetch (the user's next click; the field still holds "mmx") --------
	# The panel's default start is sim_jd() = J2000 — a date BEFORE MMX
	# existed (launched 2026-10-19), so a default-date Fetch legitimately
	# settles as "no ephemeris block found in response". Point the start
	# field inside the mission window (2026-12-30 12:00 UT = JD 2461405.5)
	# to exercise the full success path.
	var start_edit: Variant = ui.get("_start_edit")
	start_edit.text = "2461405.0"
	var r: Dictionary = ui.call("_resolve_target", add_search.text.strip_edges())
	var rid: int = int(r["id"])
	print("[4] resolve '%s' -> %d (found=%s) ; has_body(-239)=%s" % [add_search.text, rid, bool(r["found"]), sys.has_body(-239)])
	ui.call("_on_fetch_pressed")
	print("    after Fetch: pending=%d" % sys.pending_fetch_count())
	print("    status: %s" % status.text)

	# --- 5) the window settle (REAL network; wall-clock bound) ----------------
	deadline = Time.get_ticks_msec() + 60000
	while sys.pending_fetch_count() > 0 and Time.get_ticks_msec() < deadline:
		await process_frame
	print("[5] window settled: status = %s" % status.text)
	if sys.has_body(-239):
		var p: Vector3 = sys.call("_state_units", -239) # backend-served once the window lands (D58)
		print("    MMX heliocentric position: %s (units)" % p)
	print("MMX PROBE DONE")
	quit(0)
