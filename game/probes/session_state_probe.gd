extends SceneTree
## Diagnostic for the session-zero bug (fixed by D88): does an existing
## backend session zero-out catalog bodies whose windows are NOT cached?
##
## The bug: the scene's position chain used to gate the backend on has(id)
## (catalog membership), but the backend state_at() only answers from cached
## windows (map/disk) and reports found:false otherwise. A planet with no
## cached window passed the gate, got six zeros back, and rendered at
## (0,0,0) — so merely opening a session collapsed every uncached planet.
##
## The fix (D88): the gate is now state_found(id, jd) — true only when the
## provider can actually answer state_at (cached window in map or on disk).
## Uncached catalog bodies fall back to the mock ephemeris instead of zeros.
##
## This probe prints every body's position with no session, then with a
## session: the cached body (Earth) switches to the backend-served position,
## the rest keep their mock positions, and nothing collapses to (0,0,0).
##
## Run: godot --headless --path game --script res://probes/session_state_probe.gd

func _init() -> void:
	var sys = load("res://scenes/SolarSystem3D.tscn").instantiate()
	# M11: inject the mock provider through the harness seam — the app path
	# now auto-selects the backend at startup, which would destroy this
	# probe's premise (a NO-session baseline). ensure_backend_provider()
	# below stays the opt-in point, exactly as the D88 diagnosis drove it.
	sys.set_provider(load("res://scripts/mock_ephemeris_provider.gd").new())
	root.add_child(sys)
	await process_frame
	var ids: Array = sys.call("body_ids")
	print("bodies (no session): ", ids)
	for id in ids:
		var p: Vector3 = sys.call("_state_units", int(id))
		print("  id %d: %s" % [id, p])
	var bp = sys.call("ensure_backend_provider")
	print("backend provider: %s" % bp)
	await process_frame
	for id in ids:
		var p: Vector3 = sys.call("_state_units", int(id))
		print("  id %d (session): %s" % [id, p])
	quit(0)