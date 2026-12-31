extends SceneTree
## MMX availability-window probe (user report, 2026-12-31): the sim clock
## sits on 2026-10-20 — one day AFTER MMX (id -239) launched (2026-10-19
## 19:41:03 UTC; its ephemeris availability starts 19:42:09.1824 TDB) —
## but the automatic fetch asked for the 14-day grid cell 2026-10-10
## 18:00 .. 2026-10-24 18:00 UT, and Horizons refuses the WHOLE window
## when START_TIME precedes the target's ephemeris availability: the
## envelope PAIRS `error: "No ephemeris for target … prior to …"` with
## the mission narrative in `result` and NO $$SOE block (verified live;
## docs/horizons-api.md finding 13) — so the worker used to report the
## generic "no ephemeris block found in response" and the body stayed
## hidden, even though the user's instant IS inside the valid interval.
##
## D100 fixes both halves: the API's reason now rides into the failure
## message, and the worker clamps the start to the stated bound (+60 s)
## and retries once. This probe pins both against the REAL API:
##
##   [1] a window ENTIRELY before availability (Oct 01 .. Oct 08 UT)
##       fails with the API's bound in the message — the clamp cannot
##       help there (the clamped start would sit past the window's stop);
##   [2] the policy cell for 2026-10-20 (window_policy.gd, speed 1x,
##       spacecraft class — the exact cell the automatic fetch requests)
##       lands ok via the clamp-retry, the landed window covers the sim
##       instant, and state_at serves a real heliocentric position.
##
## Network is REAL (the extension is present). Waits are wall-clock
## bounded — headless frames run unthrottled, so frame counts alone
## cannot bound a network round trip (Time.get_ticks_msec;
## OS.get_ticks_msec does not exist in this build, §4). Re-runs are
## bounded too: the clamped window persists under its own cache key, so
## a second run serves [2] from disk (source "disk") — both sources
## settle ok.
##
## Run: godot --headless --path game --script res://probes/mmx_validity_probe.gd

const Mock := preload("res://scripts/mock_ephemeris.gd")
const WindowPolicyScript := preload("res://scripts/window_policy.gd")

## The user's reported instant: 2026-10-20 00:00 UT (the cell's anchor)
## and the read-back instant, 2026-10-20 12:00 UT (inside the clamped
## window either way).
const SIM_JD := 2461333.5
const READ_JD := 2461334.0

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
	var deadline := Time.get_ticks_msec() + 60000
	while sys.pending_fetch_count() > 0 and Time.get_ticks_msec() < deadline:
		await process_frame
	if settles.is_empty():
		print("MMX VALIDITY PROBE FAIL: no settle within the wall-clock bound")
		quit(1)
	var first: Dictionary = settles.back()
	if bool(first["ok"]) or not String(first["msg"]).contains("prior to"):
		print("MMX VALIDITY PROBE FAIL: pre-availability window settle wrong: %s" % [first])
		quit(1)
	print("[1] pre-availability window: refused WITH the API's bound — OK")

	# --- 2) the policy cell for 2026-10-20 ----------------------------------
	# The exact cell the automatic fetch requests (tier 0 at speed 1x:
	# 14 d span; the spacecraft step 10m coarsens to 1h under the 2000-sample
	# cap): JD 2461324.25 .. 2461338.25 = 2026-10-10 18:00 .. 2026-10-24
	# 18:00 UT — starting BEFORE the 2026-10-19 19:42 availability bound.
	# The worker clamps the start to bound + 60 s and retries once: the
	# settle must be ok, the landed window must cover the sim instant, and
	# state_at must serve a real position (the user's case, fixed).
	var cell: Dictionary = WindowPolicyScript.window_for(SIM_JD, 1.0, "spacecraft")
	var t0: float = float(cell["t0"])
	var t1: float = float(cell["t1"])
	var step: String = String(cell["step"])
	print("[2] policy cell for JD %.4f: t0=%.4f t1=%.4f step=%s" % [SIM_JD, t0, t1, step])
	var n2: int = sys.request_mission_window(-239, t0, t1, step)
	if n2 == 0:
		print("MMX VALIDITY PROBE FAIL: cell window not enqueued")
		quit(1)
	deadline = Time.get_ticks_msec() + 60000
	while sys.pending_fetch_count() > 0 and Time.get_ticks_msec() < deadline:
		await process_frame
	if settles.size() < 2 or not bool(settles.back()["ok"]):
		print("MMX VALIDITY PROBE FAIL: cell window did not land ok: %s" % [settles])
		quit(1)
	var landed: Dictionary = settles.back()
	var w: Dictionary = bp.window(-239)
	if not bool(w["found"]):
		print("MMX VALIDITY PROBE FAIL: no window snapshot after the landing")
		quit(1)
	var lo: float = float(w["start_jd"])
	var hi: float = float(w["stop_jd"])
	if not WindowPolicyScript.covers(lo, hi, READ_JD):
		print("MMX VALIDITY PROBE FAIL: landed window does not cover the sim instant")
		quit(1)
	var st_found: bool = bool(bp.state_found(-239, READ_JD))
	if not st_found:
		print("MMX VALIDITY PROBE FAIL: state_at not found at the sim instant")
		quit(1)
	# The PROVIDER's state_at is the packed [x,y,z,vx,vy,vz] array (km, km/s;
	# D64 interface) — the {found, x, …} dict shape is the raw session's.
	var states: PackedFloat64Array = bp.state_at(-239, READ_JD)
	print("    landed window: JD %.4f .. %.4f (%d samples, source=%s)" % [lo, hi, int(w["count"]), String(landed["source"])])
	var pos := Vector3(float(states[0]), float(states[1]), float(states[2]))
	# §4 quirk: %e is a format error in this build — |r| prints in millions
	# of km with the safe %.1f family.
	print("    MMX heliocentric position @ JD %.1f: %s km (|r| = %.1f million km)" % [READ_JD, pos, pos.length() / 1.0e6])
	print("MMX VALIDITY PROBE DONE")
	quit(0)
