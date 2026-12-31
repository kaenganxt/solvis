extends SceneTree
## M9 headless verification harness (CHANGELOG.md, M9, "Robustness": rate-limit
## backoff, offline cache fallback, error surfacing, progress indicators).
## Two groups:
##
##   (a) progress indicator + error surfacing — a SCRIPTED fake backend
##       session injected into the scene (no extension, no network, fully
##       deterministic): the indeterminate progress bar follows
##       fetch_progress while jobs are in flight and hides on drain; a
##       successful settle reports an offline disk-cache serve; a failed
##       settle reports the cached-window fallback when a window exists and
##       a plain failure otherwise; the provider chain switches to the
##       session's own state on success.
##   (b) poll_ready `source` plumbing against the LIVE session (skipped
##       gracefully when the extension is not registered, offline-safe):
##       a fresh session serving the recorded Earth fixture window reports
##       source "disk"; the identical repeat request dedupes from the
##       shared map and reports "map". Wire shapes (snapshot/state_at)
##       pinned unchanged.
##
## The retry/backoff ladder itself (RetryPolicy, D75) is pure Rust inside
## solvis-core — covered by `cargo test` (horizons.rs), not here: GDScript
## must not mirror it (D57 discipline).
##
## Run:  timeout 120 godot --headless --path game --script res://tests/m9_check.gd
## Exit code 0 = every check passed.
##
## NOTE (same pattern as m5/m6/m7/m8): scene/panel internals are reached
## through plain (untyped) vars and .get()/.call() — static resolution on
## base types fails at parse time in this build, and the global-script-class
## cache is empty for headless runs.

const Mock := preload("res://scripts/mock_ephemeris.gd")
const MockProviderScript := preload("res://scripts/mock_ephemeris_provider.gd")
const BackendProviderPath := "res://scripts/backend_ephemeris_provider.gd"

var _pass := 0
var _fail := 0
var _skip := 0

func _initialize() -> void:
	print("=== M9 headless verification ===")

	# (a) progress + error surfacing with a scripted fake session.
	await _test_progress_and_errors()

	# (b) live source plumbing (skipped without the extension).
	await _test_source_plumbing()

	print("")
	print("M9 result: %d passed, %d failed, %d skipped" % [_pass, _fail, _skip])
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

# --- scripted fake backend session ---------------------------------------------

## Stands in for backend_ephemeris_provider.gd against the D30 poll contract:
## the scene only ever calls request_window/poll_ready/has/state_at/window on
## the session object, so the fake can settle jobs exactly when the test wants
## and record what was submitted. `known` ids answer state_at from a fixed
## heliocentric vector (1.496e8 km on +X — Earth-ish, deterministic).
class FakeBackend:
	var queue := [] # pending outcomes, drained by poll_ready() in order
	var seen_requests := [] # one [ids, t0, t1, step] entry per request_window
	var cached_windows := {} # id -> window dict (the panel's failure-path probe)
	var known := {} # ids whose state_at the fake answers

	func request_window(ids: Array, t0: float, t1: float, step: String) -> int:
		seen_requests.append([ids.duplicate(), t0, t1, step])
		return ids.size()

	func poll_ready() -> Array:
		var out := []
		while not queue.is_empty():
			out.append(queue.pop_front())
		return out

	func has(id: int) -> bool:
		return known.has(id)

	func state_found(id: int, _jd: float) -> bool:
		return known.has(id) # mirrors the state_at answer condition (D87 gate)

	func state_at(id: int, jd: float) -> PackedFloat64Array:
		var out := PackedFloat64Array()
		out.resize(6)
		if known.has(id):
			out[0] = 1.496e8 # deterministic stand-in position (km)
		return out

	func window(id: int) -> Dictionary:
		return cached_windows.get(id, {"found": false})

	func window_snapshot(id: int) -> Dictionary:
		return window(id)

	func meta(id: int) -> Dictionary:
		return {"id": id, "found": true}

	func backend() -> Variant:
		return null

# --- (a) progress indicator + error surfacing (fake session, no network) -------

func _test_progress_and_errors() -> void:
	print("--- (a) progress indicator + error surfacing (scripted fake session) ---")
	var scene_res = load("res://scenes/SolarSystem3D.tscn")
	if scene_res == null:
		_check(false, "SolarSystem3D.tscn loads")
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

	var ui = sys.get("_object_ui")
	var bar: Variant = ui.get("_progress_bar")
	var status: Variant = ui.get("_status_label")
	var rig = sys.get("_camera_rig")
	# M11: the panel's mission-window row (search field + Fetch button) is
	# gone — fetching is automatic — so this group submits through the M8
	# scene API (request_mission_window) instead. The panel's landing
	# status/focus path is gated on the USER-added set (decision 4); the
	# harness registers the three ids so the status lines stay observable
	# (the gate itself is pinned in m11_check).
	ui.set("_user_added", {Mock.EARTH: true, Mock.MOON: true, Mock.MARS: true})

	# Widget contract: the bar exists, is indeterminate (the worker has no
	# partial-progress channel, D30/D77) and starts hidden; the scene exposes
	# the count + change signal.
	_check(bar != null and bar is ProgressBar, "panel builds a ProgressBar (M9)")
	_check(bar != null and not bar.visible, "progress bar hidden while idle")
	_check(bar != null and bar.indeterminate, "progress bar is indeterminate (no partial-progress channel, D30)")
	_check(sys.pending_fetch_count() == 0, "pending_fetch_count() == 0 while idle")
	_check(sys.has_signal("fetch_progress"), "scene exposes the fetch_progress signal (D77)")

	# D64 guard: still no backend session before the fake is injected.
	_check(sys.backend_provider() == null, "no implicit backend session (D64 holds)")

	# Count fetch_progress emissions across the whole flow below.
	var emissions := [0]
	sys.fetch_progress.connect(func(_pending: int) -> void: emissions[0] += 1)

	var fake = FakeBackend.new()
	sys._backend_provider = fake # scripted session (harness-side injection)

	# --- success flow: Earth (399), default window (now + 7 d @ 1d) ---------
	var n: int = sys.request_mission_window(Mock.EARTH, sys.sim_jd(), sys.sim_jd() + 7.0, "1d")
	_check(n == 1, "request_mission_window enqueued one job")
	_check(sys.pending_fetch_count() == 1, "submit tracks one in-flight job")
	_check(bar.visible, "progress bar visible while the job is in flight")
	_check(status.text.find("in flight") >= 0, "panel reports the submission (fetch_progress -> status)")
	var req: Array = fake.seen_requests[0]
	_check(int(req[0][0]) == Mock.EARTH and req[3] == "1d",
		"request_window got [399] and step '1d' (StepPolicy ladder default)")
	# The scene opens at the wall clock (D90), so the default window bounds
	# track sim_jd() — compare against it, not against the old J2000 default.
	_check(abs(float(req[1]) - sys.sim_jd()) < 1e-6 and abs(float(req[2]) - (sys.sim_jd() + 7.0)) < 1e-6,
		"window bounds are sim_jd() .. +7 d (the old panel-default range)")

	# Settle as an offline disk-cache serve; mark Earth known so the scene's
	# provider chain switches to the fake's state.
	fake.queue.append({"id": Mock.EARTH, "ok": true, "message": "", "source": "disk"})
	fake.known[Mock.EARTH] = true
	var settled := false
	for i in range(0, 30):
		await process_frame
		if sys.pending_fetch_count() == 0:
			settled = true
			break
	_check(settled, "settled job leaves the queue (scene drains every frame, D30)")
	_check(not bar.visible, "progress bar hidden once the queue drains")
	_check(status.text.find("Window ready") >= 0 and status.text.find("camera following") >= 0,
		"success status reports the window + camera handoff")
	_check(status.text.find("offline disk cache") >= 0,
		"source 'disk' is surfaced as an offline-cache serve (D76)")
	_check(rig.follow_id == Mock.EARTH, "camera focused on Earth after the success")
	var v_units: Vector3 = sys.call("_state_units", Mock.EARTH)
	_check((v_units - Vector3(1496.0, 0.0, 0.0)).length() < 1e-6,
		"provider chain switched to the session's own state (fake Earth at 1496 u)")

	# --- failure WITH a cached window: the body keeps its window -----------
	sys.request_mission_window(Mock.MOON, sys.sim_jd(), sys.sim_jd() + 7.0, "1d")
	fake.cached_windows[Mock.MOON] = {"found": true}
	_check(bar.visible and sys.pending_fetch_count() == 1, "second job in flight (bar visible)")
	fake.queue.append({"id": Mock.MOON, "ok": false, "message": "Horizons endpoint returned HTTP 503", "source": ""})
	settled = false
	for i in range(0, 30):
		await process_frame
		if sys.pending_fetch_count() == 0:
			settled = true
			break
	_check(settled, "failed job settled")
	_check(status.text.find("Live update failed") >= 0 and status.text.find("503") >= 0
		and status.text.find("cached window") >= 0,
		"failure with a cached window reports the fallback, not a dead body (D76)")
	_check(not bar.visible, "bar hidden after the failed job drained")
	_check(rig.follow_id == Mock.EARTH, "a failed fetch does not steal the camera focus")

	# --- failure WITHOUT any cached window: plain failure report ------------
	sys.request_mission_window(Mock.MARS, sys.sim_jd(), sys.sim_jd() + 7.0, "1d")
	fake.queue.append({"id": Mock.MARS, "ok": false, "message": "no result block in response", "source": ""})
	settled = false
	for i in range(0, 30):
		await process_frame
		if sys.pending_fetch_count() == 0:
			settled = true
			break
	_check(settled, "third job settled")
	_check(status.text.find("Fetch failed") >= 0 and status.text.find("no result block") >= 0,
		"failure without a cached window reports the plain error")
	_check(not bar.visible, "bar hidden at the end of the flow")

	# Signal accounting: one fetch_progress per submit and per drain (3+3).
	_check(emissions[0] == 6, "fetch_progress fired exactly 6 times (3 submits + 3 drains)")
	_check(fake.seen_requests.size() == 3, "all three submissions reached the session")

# --- (b) poll_ready source plumbing (live session, offline-safe) --------------

## Poll until the session reports one finished job, or give up after 30 s.
## Wall-clock, not frame counts: headless frames are meaningless for timing
## (AGENTS.md §4) and the worker sleeps on its own thread while the main
## tree keeps ticking.
func _poll_one(bp) -> Variant:
	var limit := Time.get_ticks_msec() + 30000
	while true:
		var evs: Array = bp.poll_ready()
		if not evs.is_empty():
			return evs[0]
		if Time.get_ticks_msec() > limit:
			return null
		await process_frame
	return null

func _test_source_plumbing() -> void:
	print("--- (b) poll_ready source plumbing (live session, disk-cache window) ---")
	if not ClassDB.class_exists("SolvisBackend"):
		print("  SKIP  SolvisBackend not registered in this process (run the editor import pass, D9)")
		_skip += 1
		return
	# Runtime load behind the ClassDB guard (D57/D64).
	var script: Script = load(BackendProviderPath)
	if script == null:
		_check(false, "backend_ephemeris_provider.gd loads with the extension registered")
		return
	var bp = script.new()
	if bp == null:
		_check(false, "backend session constructs (SolvisBackend)")
		return

	# Earth 2000-01-01 12:00 .. 2000-01-07 12:00 @1d (JD J2000 .. +6) is the
	# recorded fixture window on disk; a FRESH session's shared map is empty,
	# so the worker must serve offline from the disk cache: source "disk".
	var n: int = bp.request_window([Mock.EARTH], Mock.J2000, Mock.J2000 + 6.0, "1d")
	_check(n == 1, "request_window enqueues one job")
	var ev = await _poll_one(bp)
	if ev == null:
		_check(false, "disk-cache window settled within the wall-clock deadline")
		return
	var d: Dictionary = ev
	_check(bool(d["ok"]), "job reports ok")
	_check(d.has("source"), "poll_ready dict carries the M9 'source' key (D76)")
	_check(String(d["source"]) == "disk", "fresh session serves the disk-cache window (source 'disk')")

	# The identical repeat request: the worker's covering-window dedupe (D33)
	# answers from the shared map — source "map", no I/O at all.
	n = bp.request_window([Mock.EARTH], Mock.J2000, Mock.J2000 + 6.0, "1d")
	_check(n == 1, "repeat request enqueues")
	var ev2 = await _poll_one(bp)
	if ev2 == null:
		_check(false, "dedupe job settled within the wall-clock deadline")
		return
	var d2: Dictionary = ev2
	_check(String(d2["source"]) == "map", "repeat request dedupes from the shared map (source 'map')")

	# Wire shapes untouched by M9 (regression pin): snapshot + state_at.
	var snap: Dictionary = bp.window_snapshot(Mock.EARTH)
	_check(bool(snap["found"]), "window_snapshot(Earth) still found")
	var count := int(snap["count"])
	var times: PackedFloat64Array = snap["times"]
	var states: PackedFloat64Array = snap["states"]
	_check(times.size() == count and states.size() == count * 6, "snapshot sizes still match count")
	var st = bp.state_at(Mock.EARTH, Mock.J2000)
	_check(st.size() == 6, "state_at still returns 6 floats")