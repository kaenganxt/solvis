extends SceneTree
## MMX availability-window probe (user reports 2026-12-31 + 2027-01-01):
## MMX (id -239) launched 2026-10-19 19:41:03 UTC; its ephemeris
## availability runs 2026-OCT-19 19:42:09.1824 TDB -> 2027-JAN-16
## 00:01:09.1843 TDB. Horizons refuses the WHOLE window when ANY edge
## falls outside that interval (all-or-nothing — no partial serving), and
## the refusal envelope PAIRS `error: "No ephemeris for target … prior to
## …"` / `… after …"` with the mission narrative in `result` and NO $$SOE
## block (both wordings verified live; docs/horizons-api.md finding 13).
##
## D100 fixed the START edge: the API's reason rides into the failure
## message, and the worker clamps the start to the bound (+60 s) and
## retries. D101 mirrors it to the END edge: the stop clamps to the bound
## (− margin), and a cell straddling BOTH bounds clamps twice (a bounded
## loop, one clamp per edge). This probe pins every shape against the
## REAL API:
##
##   [1] a window ENTIRELY before availability (Oct 01 .. Oct 08 UT)
##       fails with the API's bound in the message — the clamp cannot
##       help there (the clamped start would sit past the window's stop);
##   [2] the policy cell for 2026-10-20 (window_policy.gd, speed 1x,
##       spacecraft class — the exact cell the automatic fetch requests):
##       the START-edge clamp-retry lands ok, covers the sim instant, and
##       state_at serves a real heliocentric position (the user's first
##       case);
##   [3] the tier-1 (60 d) cell for 2026-12-25 — reaches past the END
##       bound: the STOP-edge clamp lands it, covering the instant (the
##       user's December case, "no data after jan-16 2027");
##   [4] the tier-2 (365 d) cell for 2026-12-25 — straddles BOTH
##       bounds: two clamps, one landing;
##   [5] a window ENTIRELY after availability (Feb 2027) — the clamp
##       cannot help; the failure carries the API's "after" text.
##
## Network is REAL (the extension is present). Waits are wall-clock
## bounded — headless frames run unthrottled, so frame counts alone
## cannot bound a network round trip (Time.get_ticks_msec;
## OS.get_ticks_msec does not exist in this build, §4). Re-runs are
## bounded too: every clamped window persists under its own cache key,
## so a second run serves the landings from disk (source "disk") — both
## sources settle ok.
##
## Run: godot --headless --path game --script res://probes/mmx_validity_probe.gd

const Mock := preload("res://scripts/mock_ephemeris.gd")
const WindowPolicyScript := preload("res://scripts/window_policy.gd")

## The user's reported instants: 2026-10-20 00:00 UT (the cell's anchor)
## with the read-back instant 2026-10-20 12:00 UT, and 2026-12-25
## 00:00 UT (the December case).
const SIM_JD := 2461333.5
const READ_JD := 2461334.0
const DEC_JD := 2461399.5

func _init() -> void:
	var scene_res: Variant = load("res://scenes/SolarSystem3D.tscn")
	if scene_res == null:
		print("MMX VALIDITY PROBE FAIL: SolarSystem3D.tscn missing")
		quit(1)
	var sys = scene_res.instantiate()
	# Harness seam (D93): the injected mock keeps the scene OUT of backend
	# mode at startup (no auto batch); the probe opens one controlled
	# session via ensure_backend_provider() — the D65 opt-in path — and
	# drives the scene's window API against it.
	sys.set_provider(load("res://scripts/mock_ephemeris_provider.gd").new())
	root.add_child(sys)
	await process_frame
	if sys.get_body_node(Mock.SUN) == null:
		sys.call("_ready") # fallback: build manually if _ready() didn't fire
	await process_frame
	var bp = sys.ensure_backend_provider()
	if bp == null:
		print("MMX VALIDITY PROBE FAIL: backend session unavailable (extension missing?)")
		quit(1)
	# MMX must EXIST in the scene for the drain to announce its settles —
	# a settle for an absent id is dropped (solar_system.gd's drain). The
	# meta shape matches the panel's add paths (D87): listing name, nil
	# radius (the scene clamps to the minimum dot), external palette colour.
	if not sys.add_body_from_meta(-239, {"name": "MMX", "radius_km": null, "color": {"r": 0.5, "g": 0.9, "b": 0.5}}):
		print("MMX VALIDITY PROBE FAIL: add_body_from_meta(-239) refused")
		quit(1)
	# Settle log: a lambda captures the Array BY REFERENCE (assignment to
	# a captured local would not propagate — §4 value-capture discipline).
	var settles: Array = []
	sys.mission_finished.connect(func(id: int, ok: bool, message: String, source: String) -> void:
		print("  [settle] mission id=%d ok=%s source=%s msg=%s" % [id, ok, source, message])
		settles.append({"id": id, "ok": ok, "source": source, "msg": message}))

	# --- 1) a window entirely BEFORE MMX's availability ---------------------
	# Oct 01 .. Oct 08 UT (JD 2461314.5 .. 2461321.5): the API refuses the
	# whole window and the clamp cannot help — the failure must carry the
	# API's own bound text (D100's message half).
	var n1: int = sys.request_mission_window(-239, 2461314.5, 2461321.5, "1d")
	if n1 == 0:
		print("MMX VALIDITY PROBE FAIL: pre-availability window not enqueued")
		quit(1)
	var first: Dictionary = await _drain(sys, settles)
	if bool(first["ok"]) or not String(first["msg"]).contains("prior to"):
		print("MMX VALIDITY PROBE FAIL: pre-availability window settle wrong: %s" % [first])
		quit(1)
	print("[1] pre-availability window: refused WITH the API's bound — OK")

	# --- 2) the policy cell for 2026-10-20 (START-edge clamp) ---------------
	# The exact cell the automatic fetch requests (tier 0 at speed 1x:
	# 14 d span; the spacecraft step 10m coarsens to 1h under the 2000-sample
	# cap): JD 2461324.25 .. 2461338.25 = 2026-10-10 18:00 .. 2026-10-24
	# 18:00 UT — starting BEFORE the 2026-10-19 19:42 availability bound.
	# The worker clamps the start to bound + 60 s and retries: the settle
	# must be ok, the landed window must cover the sim instant, and
	# state_at must serve a real position (the user's first case, fixed).
	var cell: Dictionary = WindowPolicyScript.window_for(SIM_JD, 1.0, "spacecraft")
	var t0: float = float(cell["t0"])
	var t1: float = float(cell["t1"])
	var step: String = String(cell["step"])
	print("[2] policy cell for JD %.4f: t0=%.4f t1=%.4f step=%s" % [SIM_JD, t0, t1, step])
	var n2: int = sys.request_mission_window(-239, t0, t1, step)
	if n2 == 0:
		print("MMX VALIDITY PROBE FAIL: cell window not enqueued")
		quit(1)
	var landed: Dictionary = await _drain(sys, settles)
	if not bool(landed["ok"]):
		print("MMX VALIDITY PROBE FAIL: cell window did not land ok: %s" % [settles])
		quit(1)
	await _assert_lands_covers(bp, READ_JD, "cell window", landed)

	# --- 3) the tier-1 cell for 2026-12-25 (END-edge clamp) -----------------
	# Speed 5000x -> tier 1: the 60 d cell for 2026-12-25 00:00 UT runs
	# ~Nov 28 .. ~Jan 27 2027 — its STOP reaches past the 2027-01-16 end
	# of availability. The API refuses the whole window ("No ephemeris …
	# after A.D. 2027-JAN-16 …"); the worker clamps the stop to bound −
	# 60 s and retries: the landing must cover the December instant (the
	# user's second report, fixed).
	var dec_cell: Dictionary = WindowPolicyScript.window_for(DEC_JD, 5000.0, "spacecraft")
	print("[3] tier-1 cell for JD %.4f (speed 5000x): t0=%.4f t1=%.4f step=%s" % [DEC_JD, float(dec_cell["t0"]), float(dec_cell["t1"]), String(dec_cell["step"])])
	var n3: int = sys.request_mission_window(-239, float(dec_cell["t0"]), float(dec_cell["t1"]), String(dec_cell["step"]))
	if n3 == 0:
		print("MMX VALIDITY PROBE FAIL: December cell not enqueued")
		quit(1)
	var dec_landed: Dictionary = await _drain(sys, settles)
	if not bool(dec_landed["ok"]):
		print("MMX VALIDITY PROBE FAIL: December cell did not land ok: %s" % [settles])
		quit(1)
	await _assert_lands_covers(bp, DEC_JD, "December cell", dec_landed)

	# --- 4) the tier-2 cell for 2026-12-25 (BOTH-edge clamps) ---------------
	# Speed 1e6 -> tier 2: the 365 d cell for the same instant straddles
	# BOTH availability bounds (it starts months before launch and ends
	# months past the trajectory files). Two refusals, two clamps, one
	# landing — the bounded clamp loop's straddle path.
	var straddle_cell: Dictionary = WindowPolicyScript.window_for(DEC_JD, 1000000.0, "spacecraft")
	print("[4] tier-2 cell for JD %.4f (speed 1e6): t0=%.4f t1=%.4f step=%s" % [DEC_JD, float(straddle_cell["t0"]), float(straddle_cell["t1"]), String(straddle_cell["step"])])
	var n4: int = sys.request_mission_window(-239, float(straddle_cell["t0"]), float(straddle_cell["t1"]), String(straddle_cell["step"]))
	if n4 == 0:
		print("MMX VALIDITY PROBE FAIL: straddle cell not enqueued")
		quit(1)
	var straddle_landed: Dictionary = await _drain(sys, settles)
	if not bool(straddle_landed["ok"]):
		print("MMX VALIDITY PROBE FAIL: straddle cell did not land ok: %s" % [settles])
		quit(1)
	await _assert_lands_covers(bp, DEC_JD, "straddle cell", straddle_landed)

	# --- 5) a window ENTIRELY after availability -----------------------------
	# Feb 15 .. Feb 22 2027 (JD 2461451.5 .. 2461458.5): both edges sit
	# past the 2027-01-16 end. The refusal names the STOP bound; the
	# clamp cannot help (the clamped stop would sit before the window's
	# start) — the failure must carry the API's "after" text.
	var n5: int = sys.request_mission_window(-239, 2461451.5, 2461458.5, "1d")
	if n5 == 0:
		print("MMX VALIDITY PROBE FAIL: post-availability window not enqueued")
		quit(1)
	var post: Dictionary = await _drain(sys, settles)
	if bool(post["ok"]) or not String(post["msg"]).contains("after"):
		print("MMX VALIDITY PROBE FAIL: post-availability window settle wrong: %s" % [post])
		quit(1)
	print("[5] post-availability window: refused WITH the API's end bound — OK")
	print("MMX VALIDITY PROBE DONE")
	quit(0)

## Drain every in-flight job (wall-clock bounded — §4: headless frames run
## unthrottled, so a frame count cannot bound a network round trip) and
## hand back the LAST settle the drain announced.
func _drain(sys, settles: Array) -> Dictionary:
	var deadline: int = Time.get_ticks_msec() + 60000
	while sys.pending_fetch_count() > 0 and Time.get_ticks_msec() < deadline:
		await process_frame
	if settles.is_empty():
		print("MMX VALIDITY PROBE FAIL: no settle within the wall-clock bound")
		quit(1)
	return settles.back()

## The landing assertions every ok section shares: the session's window
## snapshot covers `jd` and state_at serves a position at it.
func _assert_lands_covers(bp, jd: float, label: String, landed: Dictionary) -> void:
	var w: Dictionary = bp.window(-239)
	if not bool(w["found"]):
		print("MMX VALIDITY PROBE FAIL: no window snapshot after the %s landing" % label)
		quit(1)
	var lo: float = float(w["start_jd"])
	var hi: float = float(w["stop_jd"])
	if not WindowPolicyScript.covers(lo, hi, jd):
		print("MMX VALIDITY PROBE FAIL: landed window does not cover JD %.4f" % jd)
		quit(1)
	var st_found: bool = bool(bp.state_found(-239, jd))
	if not st_found:
		print("MMX VALIDITY PROBE FAIL: state_at not found at JD %.4f" % jd)
		quit(1)
	# The PROVIDER's state_at is the packed [x,y,z,vx,vy,vz] array (km, km/s;
	# D64 interface) — the {found, x, …} dict shape is the raw session's.
	var states: PackedFloat64Array = bp.state_at(-239, jd)
	print("    landed window: JD %.4f .. %.4f (%d samples, source=%s)" % [lo, hi, int(w["count"]), String(landed["source"])])
	var pos := Vector3(float(states[0]), float(states[1]), float(states[2]))
	# §4 quirk: %e is a format error in this build — |r| prints in millions
	# of km with the safe %.1f family.
	print("    MMX heliocentric position @ JD %.1f: %s km (|r| = %.1f million km)" % [jd, pos, pos.length() / 1.0e6])
