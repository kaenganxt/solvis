extends SceneTree
## M6 headless verification harness (CHANGELOG.md, M6 "Time system + UI panels").
## Five groups:
##
##   (a) time provider (mock) — mirror of the backend/solvis-core/src/time.rs
##       unit tests (Unix epoch JD, J2000 + known dates, calendar round-trips,
##       to_calendar_dt midnight/time/pre-epoch cases, parse-failure handling).
##       The mock provider borrows the engine's UTC Time API instead of
##       re-implementing the civil-date algorithm (D57 — Rust owns it).
##   (b) backend cross-check — the mock provider vs the LIVE SolvisBackend
##       static conversions (date_to_jd/jd_to_date/jd_to_datetime), skipped
##       gracefully when the extension is not registered in this process.
##   (c) time_controller.gd — pause/play, speed ladder + advance math,
##       window clamping, set_date, jump_to_now, realtime mode, sync_jd
##       (no-emit) discipline.
##   (d) ui_time_panel.gd — controls built, play/speed/date/realtime/now/
##       timeline handlers drive the controller and the readout stays in sync.
##   (e) SolarSystem3D scene integration — TimeController + TimeUI children
##       exist, the clock is paused at J2000, and controller.set_date() flows
##       through the time_changed -> set_time_jd wiring into the scene.
##
## Run:  timeout 60 godot --headless --path game --script res://tests/m6_check.gd
## Exit code 0 = every check passed.
##
## NOTE (same pattern as m5_check.gd): scene/panel internals are reached
## through plain (untyped) vars and .call() — static resolution on base types
## fails at parse time in this build, and the global-script-class cache is
## empty for headless runs.

const MockTimeProviderScript := preload("res://scripts/mock_time_provider.gd")
const TimeControllerScript := preload("res://scripts/time_controller.gd")
const UiTimePanelScript := preload("res://scripts/ui_time_panel.gd")
const Mock := preload("res://scripts/mock_ephemeris.gd")
const MockProviderScript := preload("res://scripts/mock_ephemeris_provider.gd")

var _pass := 0
var _fail := 0
var _skip := 0
var _mock # reference time provider (engine-Time mock) for expected values

func _initialize() -> void:
	print("=== M6 headless verification ===")
	_mock = MockTimeProviderScript.new()

	# (a) time provider correctness (pure functions).
	_test_time_model()

	# (b) live-backend cross-check (skipped if the extension is not loaded).
	_test_backend_crosscheck()

	# (c) controller logic (pure — methods driven directly, no _process needed).
	_test_controller()

	# (d) UI panel (needs the tree; _ready fires on the first frame).
	await _test_panel()

	# (e) scene integration.
	await _test_scene_integration()

	print("")
	print("M6 result: %d passed, %d failed, %d skipped" % [_pass, _fail, _skip])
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

# --- (a) time provider (mock): mirror of backend/solvis-core/src/time.rs tests ---

## unix_epoch_is_jd_2440587_5 + j2000_and_known_dates.
func _test_time_model_known_values() -> void:
	_check(absf(_mock.unix_to_jd(0.0) - 2440587.5) < 1e-9,
		"unix epoch is JD 2440587.5 (got %.1f)" % _mock.unix_to_jd(0.0))
	# 2000-01-01 00:00 UT = JD 2451544.5.
	var jd = _mock.date_to_jd("2000-01-01") # _mock is untyped -> dynamic call; `:=` cannot infer through Variant
	_check(absf(jd - 2451544.5) < 1e-6, "2000-01-01 is JD 2451544.5 (got %.1f)" % jd)
	# Default-window bounds must parse (D2).
	_check(_mock.date_to_jd(TimeControllerScript.WINDOW_START) > 0.0
		and _mock.date_to_jd(TimeControllerScript.WINDOW_END) > 0.0,
		"window bounds %s / %s parse" % [TimeControllerScript.WINDOW_START, TimeControllerScript.WINDOW_END])
	# A leap day round-trips.
	_check(_mock.jd_to_date(_mock.date_to_jd("2024-02-29")) == "2024-02-29",
		"leap day 2024-02-29 round-trips")

## round_trip_calendar: the Rust test list plus a 37-day sweep of the whole
## default window (every JD in the sweep is a midnight boundary, so the
## floor() in jd_to_date cannot hide an off-by-one).
func _test_time_model_round_trip() -> void:
	var bad := []
	for date in ["1960-01-01", "1999-12-31", "2000-02-29", "2026-12-28", "2035-01-01"]:
		if _mock.jd_to_date(_mock.date_to_jd(date)) != date:
			bad.append(date)
	var jd = _mock.date_to_jd(TimeControllerScript.WINDOW_START) # untyped: dynamic call
	var stop = _mock.date_to_jd(TimeControllerScript.WINDOW_END)
	var n := 0
	while jd <= stop:
		var s = _mock.jd_to_date(jd)
		if absf(_mock.date_to_jd(s) - jd) > 1e-6:
			bad.append(s)
		jd += 37.0
		n += 1
	_check(bad.is_empty(),
		"calendar round-trips: 5 named dates + %d-step window sweep (bad: %s)"
		% [n, "none" if bad.is_empty() else ", ".join(bad)])

## to_calendar_dt_midnight_and_time + _round_trips + _before_unix_epoch.
func _test_time_model_datetime() -> void:
	_check(_mock.format_datetime(2451544.5) == "2000-01-01 00:00:00",
		"JD 2451544.5 formats as 2000-01-01 00:00:00 (got '%s')" % _mock.format_datetime(2451544.5))
	_check(_mock.format_datetime(2451544.75) == "2000-01-01 06:00:00",
		"+0.25 d is 06:00 UT (got '%s')" % _mock.format_datetime(2451544.75))
	_check(_mock.format_datetime(2451545.0) == "2000-01-01 12:00:00",
		"J2000 noon formats as 2000-01-01 12:00:00 (got '%s')" % _mock.format_datetime(2451545.0))
	var rt_bad := []
	for date in ["1960-01-01", "1999-12-31", "2026-12-28", "2035-01-01"]:
		var want := String(date) + " 00:00:00" # String(): loop var over an untyped Array is Variant — `:=` cannot infer through it
		if _mock.format_datetime(_mock.date_to_jd(date)) != want:
			rt_bad.append(date)
	_check(rt_bad.is_empty(), "to_calendar_dt round-trips named dates (bad: %s)"
		% ("none" if rt_bad.is_empty() else ", ".join(rt_bad)))
	# Pre-Unix-epoch: negative day offsets still format (Euclidean split).
	_check(_mock.format_datetime(_mock.unix_to_jd(-86400.0)) == "1969-12-31 00:00:00",
		"one day before the epoch -> 1969-12-31 00:00:00 (got '%s')"
		% _mock.format_datetime(_mock.unix_to_jd(-86400.0)))
	_check(_mock.format_datetime(_mock.unix_to_jd(-1.0)) == "1969-12-31 23:59:59",
		"one second before the epoch -> 1969-12-31 23:59:59 (got '%s')"
		% _mock.format_datetime(_mock.unix_to_jd(-1.0)))

## Parse failures and degenerate inputs.
func _test_time_model_invalid() -> void:
	_check(_mock.date_to_jd("2000-01") < 0.0, "two-part date rejected")
	_check(_mock.date_to_jd("junk") < 0.0, "non-numeric date rejected")
	_check(_mock.date_to_jd("") < 0.0, "empty date rejected")
	_check(_mock.date_to_jd("2000-01-01-01") < 0.0, "trailing junk rejected")
	_check(_mock.date_to_jd("2000-0a-01") < 0.0, "non-digit part rejected")
	_check(_mock.jd_to_date(INF) == "", "non-finite JD -> empty string")
	_check(_mock.format_datetime(NAN) == "", "non-finite JD datetime -> empty string")

func _test_time_model() -> void:
	print("--- (a) time provider (mock, mirror of time.rs tests) ---")
	_test_time_model_known_values()
	_test_time_model_round_trip()
	_test_time_model_datetime()
	_test_time_model_invalid()

# --- (b) cross-check against the live SolvisBackend ------------------------------

## The mock provider must agree with the Rust implementation that actually
## feeds the Horizons API. Skipped (not failed) when the extension is not
## registered in this process — run the editor import pass first (D9).
##
## The backend provider is RUNTIME-loaded (never preloaded: its `SolvisBackend`
## global only resolves once the extension is registered) and never
## instantiated — the conversions are STATIC methods, so no Horizons worker
## thread and no disk cache are touched (D57). This file keeps no bare
## `SolvisBackend` identifier, so it still parses when the extension is absent.
func _test_backend_crosscheck() -> void:
	print("--- (b) backend cross-check (mock provider vs SolvisBackend statics) ---")
	if not ClassDB.class_exists("SolvisBackend"):
		print("  SKIP  SolvisBackend not registered in this process (run the editor import pass, D9)")
		_skip += 1
		return
	var backend = load("res://scripts/backend_time_provider.gd").new()
	if backend == null:
		_check(false, "backend_time_provider.gd loads with the extension registered")
		return
	var bad := []

	# The seven named dates, both directions.
	var dates := ["1960-01-01", "1970-01-01", "2000-01-01", "2000-02-29",
		"2024-02-29", "2035-01-01", "1999-12-31"]
	for date in dates:
		var mine = _mock.date_to_jd(date) # untyped: dynamic call
		var rust = backend.date_to_jd(date)
		if absf(mine - float(rust)) > 1e-9:
			bad.append("%s: mock jd %.4f vs rust %.4f" % [date, mine, float(rust)])
		var back_rust = backend.jd_to_date(mine)
		if String(back_rust) != date:
			bad.append("%s: rust jd_to_date gave '%s'" % [date, String(back_rust)])

	# A ~quarter-year sweep of the whole default window: jd_to_date AND the
	# datetime formatting the UI shows must match at every step.
	var jd = _mock.date_to_jd(TimeControllerScript.WINDOW_START)
	var stop = _mock.date_to_jd(TimeControllerScript.WINDOW_END)
	while jd <= stop:
		var mine2 = _mock.jd_to_date(jd)
		var rust2 = backend.jd_to_date(jd)
		var fmt_mock = _mock.format_datetime(jd)
		var fmt_rust = backend.format_datetime(jd)
		if String(rust2) != mine2 or fmt_mock != fmt_rust:
			bad.append("jd %.1f: '%s'/'%s' vs '%s'/'%s'" % [jd, mine2, fmt_mock, String(rust2), fmt_rust])
			break
		jd += 91.0 # ~quarter-year steps

	# unix <-> JD (the realtime-mode path, D54).
	var secs := 1234567890.0 # 2009-09-14 01:46:30 UT
	if absf(_mock.unix_to_jd(secs) - backend.unix_to_jd(secs)) > 1e-9:
		bad.append("unix %s: mock %.4f vs rust %.4f" % [str(secs), _mock.unix_to_jd(secs), backend.unix_to_jd(secs)])
	var leap = _mock.date_to_jd("2024-02-29")
	if absf(_mock.jd_to_unix(leap) - backend.jd_to_unix(float(backend.date_to_jd("2024-02-29")))) > 1e-6:
		bad.append("leap-day unix round-trip diverges (mock %.3f vs rust %.3f)"
			% [_mock.jd_to_unix(leap), backend.jd_to_unix(float(backend.date_to_jd("2024-02-29")))])

	_check(bad.is_empty(),
		"mock time provider agrees with SolvisBackend statics on all probed values (bad: %s)"
		% ("none" if bad.is_empty() else "; ".join(bad)))

# --- (c) time controller ---------------------------------------------------------

func _test_controller() -> void:
	print("--- (c) time_controller.gd ---")
	var ctl = TimeControllerScript.new()

	# Opening state: paused at J2000 (deterministic for the harnesses).
	_check(ctl.is_paused(), "controller opens paused")
	_check(absf(ctl.current_jd() - Mock.J2000) < 1e-9,
		"controller opens at J2000 (%.1f)" % ctl.current_jd())
	_check(ctl.date_string() == "2000-01-01 12:00:00",
		"date_string() at J2000 is noon (got '%s')" % ctl.date_string())

	# Speed ladder: 1x .. 1e7 (D55), and the advance math.
	var presets: Array = TimeControllerScript.SPEED_PRESETS
	_check(presets.size() == 8 and absf(float(presets[0]) - 1.0) < 1e-9
		and absf(float(presets[7]) - 10000000.0) < 1e-9,
		"speed ladder spans 1x .. 1e7 (%d presets)" % presets.size())

	var emits := [] # reference-semantics counter the lambda can append to
	ctl.time_changed.connect(func(jd): emits.append(jd))

	# 1x for one day of real time -> exactly +1 sim day.
	ctl.play()
	_check(not ctl.is_paused(), "play() clears pause")
	ctl._advance(86400.0)
	_check(absf(ctl.current_jd() - (Mock.J2000 + 1.0)) < 1e-9
		and emits.size() == 1,
		"1x advance of 86400 s -> +1.0 day, one emission (jd %.4f)" % ctl.current_jd())

	# 1e6x for one second -> +1e6/86400 days (~11.57 d).
	ctl.set_speed(1000000.0)
	ctl._advance(1.0)
	var want := Mock.J2000 + 1.0 + 1000000.0 / 86400.0
	_check(absf(ctl.current_jd() - want) < 1e-9,
		"1e6x advance of 1 s -> +%.4f days (got %.4f)" % [1000000.0 / 86400.0, ctl.current_jd()])

	# Top of the ladder: 1e7x for 1 s -> ~115.74 sim days.
	ctl.set_speed(10000000.0)
	ctl._advance(1.0)
	_check(absf(ctl.current_jd() - (want + 10000000.0 / 86400.0)) < 1e-9,
		"1e7x advance of 1 s -> +%.2f days" % (10000000.0 / 86400.0))

	# Paused: _process must be silent (frame-stable scene).
	ctl.pause()
	var n_before := emits.size()
	ctl._process(0.5)
	_check(emits.size() == n_before and absf(ctl.current_jd() - (want + 10000000.0 / 86400.0)) < 1e-9,
		"paused clock emits nothing on _process")

	# toggle_paused reports the new state.
	_check(ctl.toggle_paused(), "toggle_paused() from paused -> playing")
	_check(not ctl.toggle_paused(), "toggle_paused() from playing -> paused")

	# Window clamping (D2): set_jd beyond either edge lands on the edge.
	var bounds: Array = ctl.window_bounds()
	_check(absf(float(bounds[0]) - _mock.date_to_jd(TimeControllerScript.WINDOW_START)) < 1e-9
		and absf(float(bounds[1]) - _mock.date_to_jd(TimeControllerScript.WINDOW_END)) < 1e-9,
		"window bounds are the D2 dates")
	ctl.set_jd(float(bounds[1]) + 100.0)
	_check(absf(ctl.current_jd() - float(bounds[1])) < 1e-9,
		"set_jd past the window end clamps to the end")
	ctl.set_jd(float(bounds[0]) - 100.0)
	_check(absf(ctl.current_jd() - float(bounds[0])) < 1e-9,
		"set_jd before the window start clamps to the start")

	# set_date: valid scrubs (and emits), invalid does not touch the clock.
	var n_before2 := emits.size()
	_check(ctl.set_date("2001-06-15"), "set_date('2001-06-15') accepted")
	_check(absf(ctl.current_jd() - _mock.date_to_jd("2001-06-15")) < 1e-9
		and emits.size() == n_before2 + 1,
		"set_date lands on the parsed JD and emits once")
	_check(not ctl.set_date("not-a-date"), "set_date('not-a-date') rejected")
	_check(absf(ctl.current_jd() - _mock.date_to_jd("2001-06-15")) < 1e-9,
		"rejected set_date leaves the clock untouched")

	# sync_jd adopts WITHOUT emitting (the no-feedback-loop path).
	var n_before3 := emits.size()
	ctl.sync_jd(2451600.0)
	_check(absf(ctl.current_jd() - 2451600.0) < 1e-9 and emits.size() == n_before3,
		"sync_jd adopts silently")

	# jump_to_now: one-shot wall-clock jump, valid in any mode.
	ctl.jump_to_now()
	var now_jd = _mock.unix_to_jd(Time.get_unix_time_from_system()) # untyped: dynamic call
	_check(absf(ctl.current_jd() - now_jd) < 5.0,
		"jump_to_now lands on the wall clock (gap %.3f s)"
		% absf(_mock.jd_to_unix(ctl.current_jd()) - Time.get_unix_time_from_system()))

	# Realtime mode (D54): tracks the wall clock; speed/pause are ignored.
	ctl.enter_realtime()
	_check(ctl.is_realtime(), "enter_realtime() engages wall-clock mode")
	_check(absf(ctl.current_jd() - now_jd) < 5.0,
		"realtime jd tracks the wall clock")
	ctl.exit_realtime()
	_check(not ctl.is_realtime(), "exit_realtime() disengages")

# --- (d) UI panel ------------------------------------------------------------------

func _test_panel() -> void:
	print("--- (d) ui_time_panel.gd ---")
	var ctl = TimeControllerScript.new()
	var panel = UiTimePanelScript.new()
	panel.controller = ctl
	root.add_child(panel)
	await process_frame
	if panel.get("_root") == null: # _ready may not have fired yet in --script mode
		panel.call("_ready")
	var panel_root = panel.get("_root")
	_check(panel_root != null and panel_root.is_inside_tree(),
		"panel built its TimeControls root")
	if panel_root == null:
		return

	# 1. All controls exist, named.
	var names := ["DateLabel", "ControlsRow", "PlayButton", "SpeedButton",
		"RealtimeButton", "DateRow", "DateEdit", "GoButton", "NowButton",
		"Timeline", "StatusLabel"]
	var missing := []
	for n in names:
		if panel_root.find_child(n, true, false) == null:
			missing.append(n)
	_check(missing.is_empty(), "all %d controls exist (missing: %s)"
		% [names.size(), "none" if missing.is_empty() else ", ".join(missing)])

	# 2. Opening readout: paused at J2000 -> "Play" button, noon label.
	var play_button = panel.get("_play_button")
	var date_label = panel.get("_date_label")
	_check(play_button.text == "Play", "play button reads 'Play' while paused")
	_check(date_label.text == "2000-01-01 12:00:00 UT",
		"date label shows J2000 noon (got '%s')" % date_label.text)

	# 3. Play toggle drives the controller and flips the button text.
	play_button.pressed.emit()
	_check(not ctl.is_paused() and play_button.text == "Pause",
		"press -> controller playing, button reads 'Pause'")
	play_button.pressed.emit()
	_check(ctl.is_paused() and play_button.text == "Play",
		"press again -> paused, button reads 'Play'")

	# 4. Speed preset wiring (item_selected carries the INDEX in 4.8).
	var speed_button = panel.get("_speed_button")
	speed_button.item_selected.emit(3)
	_check(absf(ctl.speed() - 1000.0) < 1e-9,
		"speed index 3 -> 1000x (got %s)" % str(ctl.speed()))
	speed_button.item_selected.emit(7)
	_check(absf(ctl.speed() - 10000000.0) < 1e-9, "speed index 7 -> 1e7x")
	# Out-of-range index is ignored (defensive).
	var s_before := ctl.speed()
	speed_button.item_selected.emit(99)
	_check(ctl.speed() == s_before, "out-of-range speed index ignored")

	# 5. Date picker: valid via the Go button path and via LineEdit submit.
	var date_edit = panel.get("_date_edit")
	var status_label = panel.get("_status_label")
	date_edit.text = "2001-06-15"
	date_edit.text_submitted.emit("2001-06-15")
	_check(absf(ctl.current_jd() - _mock.date_to_jd("2001-06-15")) < 1e-9
		and date_label.text == "2001-06-15 00:00:00 UT"
		and not status_label.visible,
		"submitted date scrubs the clock and refreshes the label")

	# 6. Invalid dates: parse failure AND calendar-impossible dates are shown,
	#    and the clock is untouched.
	var jd_before := ctl.current_jd()
	date_edit.text = "2000-13-40"
	date_edit.text_submitted.emit("2000-13-40")
	_check(status_label.visible and absf(ctl.current_jd() - jd_before) < 1e-9,
		"month 13 rejected with a status message, clock untouched")
	date_edit.text = "2001-02-30"
	date_edit.text_submitted.emit("2001-02-30")
	_check(status_label.visible and absf(ctl.current_jd() - jd_before) < 1e-9,
		"Feb 30 rejected (UI-layer range check), clock untouched")

	# 7. Realtime toggle: engages wall-clock mode and disables speed/pause.
	var rt_button = panel.get("_realtime_button")
	rt_button.button_pressed = true
	rt_button.toggled.emit(true)
	_check(ctl.is_realtime() and speed_button.disabled and play_button.disabled,
		"realtime on -> controller in wall-clock mode, speed/pause disabled")
	rt_button.button_pressed = false
	rt_button.toggled.emit(false)
	_check(not ctl.is_realtime() and not speed_button.disabled and not play_button.disabled,
		"realtime off -> mode released, controls re-enabled")

	# 8. Timeline slider: user drag scrubs; clock updates sync the slider
	#    (set_value_no_signal — a plain assignment would re-enter value_changed).
	var timeline = panel.get("_timeline")
	var bounds: Array = ctl.window_bounds()
	panel.call("_on_timeline_changed", 100.0)
	_check(absf(ctl.current_jd() - (float(bounds[0]) + 100.0)) < 1e-9,
		"slider value 100 -> clock at window start + 100 d")
	ctl.set_jd(float(bounds[0]) + 200.0)
	_check(absf(timeline.value - 200.0) < 1e-9,
		"clock update synced the slider to 200 (got %s)" % str(timeline.value))
	_check(absf(timeline.step - 1.0) < 1e-9 and absf(timeline.max_value - (float(bounds[1]) - float(bounds[0]))) < 1e-9,
		"slider spans the D2 window at day granularity")

	# 9. Now button: one-shot jump to the wall clock.
	var now_button = panel.get("_now_button")
	now_button.pressed.emit()
	var now_jd = _mock.unix_to_jd(Time.get_unix_time_from_system()) # untyped: dynamic call
	_check(absf(ctl.current_jd() - now_jd) < 5.0, "Now button jumps to the wall clock")

	root.remove_child(panel)
	panel.free()

# --- (e) scene integration ----------------------------------------------------------

func _test_scene_integration() -> void:
	print("--- (e) SolarSystem3D scene integration ---")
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
		return

	# 1. TimeController + TimeUI are scene children.
	var ctl = sys.get_node_or_null("TimeController")
	var ui = sys.get_node_or_null("TimeUI")
	_check(ctl != null and ui != null, "TimeController and TimeUI children exist")
	if ctl == null or ui == null:
		return

	# 2. Opening state: PAUSED at the wall clock — the scene adopts "now" at
	#    startup (D90; the sim opened at year 2000, user-reported). The
	#    controller's OWN default stays J2000 (group (c) pins that); the scene
	#    jumps before the HUD is built. Mock and backend unix_to_jd agree to
	#    1e-9 d (group (b)), so the tolerance only covers wall-clock drift
	#    between the scene's jump and this read.
	var now_jd = _mock.unix_to_jd(Time.get_unix_time_from_system()) # untyped: dynamic call
	_check(ctl.is_paused(), "scene clock opens paused")
	_check(absf(ctl.current_jd() - now_jd) < 10.0
		and absf(float(sys.get("_jd")) - now_jd) < 10.0,
		"scene clock and scene instant both at the wall clock (gap %.4f d)"
		% absf(ctl.current_jd() - now_jd))

	# 3. Wiring: controller.set_date() flows through time_changed -> the
	#    scene's set_time_jd() (positions recompute; _jd tracks).
	var want = _mock.date_to_jd("2001-06-15") # untyped: dynamic call
	ctl.set_date("2001-06-15")
	_check(absf(float(sys.get("_jd")) - want) < 1e-9,
		"controller scrub reached the scene (_jd %.4f vs want %.4f)"
		% [float(sys.get("_jd")), want])

	# 4. The panel readout follows the scene instant.
	var date_label = ui.get("_date_label")
	_check(date_label.text == _mock.format_datetime(want) + " UT",
		"panel label shows the scrubbed instant (got '%s')" % date_label.text)

	# 5. The scene still renders bodies after a time change (m5 invariant 7
	#    re-checked through the new wiring).
	sys.set_time_jd(Mock.J2000 + 30.0)
	var moved = sys.get_body_node(Mock.EARTH).position.length()
	_check(moved > 1.0, "set_time_jd still advances body positions (%s units)" % str(moved))
