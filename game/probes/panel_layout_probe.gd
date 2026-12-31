extends SceneTree
## Panel-layout measurement probe: instantiates the REAL SolarSystem3D scene and
## reports the three HUD panels' root rects + every child's min/actual size and
## position, so the corner-anchoring fix can be tuned against hard numbers
## instead of pixel guesses from a screenshot.
##
## Also answers two follow-up questions:
##   [A] Where does the extra space go in a bottom panel whose rect is TALLER
##       than its content (camera panel: rect 150, content ~82)? Top-aligned
##       children would leave a gap above the bottom edge; bottom-packed
##       children would sit flush.
##   [B] Does a LONG status message (3+ wrapped lines) push the object panel's
##       content past its 380px rect, overflowing BELOW the viewport bottom?
##
## Run headless (layout is computed even without a GPU):
##   timeout 60 godot --headless --path game --script res://probes/panel_layout_probe.gd

const Mock := preload("res://scripts/mock_ephemeris.gd")

func _initialize() -> void:
	var scene_res := load("res://scenes/SolarSystem3D.tscn")
	if scene_res == null:
		print("FAIL: scene did not load")
		quit(1)
		return
	var sys = scene_res.instantiate() # untyped: dynamic dispatch, as in m5/m8
	# M11: inject the mock provider through the harness seam — the app path
	# now auto-selects the backend at startup (spawning the worker + firing
	# the default-set batch); this layout probe stays offline + deterministic.
	sys.set_provider(load("res://scripts/mock_ephemeris_provider.gd").new())
	root.add_child(sys)
	await process_frame
	if sys.get_body_node(Mock.SUN) == null:
		sys.call("_ready")
	await process_frame
	# Realistic viewport BEFORE measuring — the headless default (64x64) is
	# smaller than any panel and distorts layout (the Window size setter only
	# takes effect once the tree is up; hence the order above).
	root.size = Vector2(1280, 720)
	await process_frame
	await process_frame

	var vp: Viewport = root.get_viewport()
	print("viewport: ", vp.size)

	for name in ["TimeUI", "CameraUI", "ObjectUI"]:
		var layer = sys.get_node_or_null(name)
		if layer == null:
			print(name, ": MISSING")
			continue
		var root_node = layer.get_node_or_null(_root_name(name))
		if root_node == null:
			print(name, ": root MISSING")
			continue
		print("--- ", name, " root=", root_node.name, " ---")
		print("    pos=", root_node.position, "  size=", root_node.size,
			"  min_size=", root_node.get_minimum_size())
		print("    anchors=(", root_node.anchor_left, ",", root_node.anchor_top,
			")-(", root_node.anchor_right, ",", root_node.anchor_bottom, ")")
		print("    bottom_edge=", root_node.position.y + root_node.size.y,
			"  right_edge=", root_node.position.x + root_node.size.x)
		for child in root_node.get_children():
			print("      child %-16s pos.y=%-7.1f size=%-18s min=%s" % [
				child.name, child.position.y, str(child.size), str(child.get_minimum_size())])

	# [B] worst-case status: the longest real message (ui_object_panel.gd
	# "Live update failed for ID %d (%s) — the body still uses its cached
	# window." plus a verbose backend error) — does the _process re-pin keep
	# the BOTTOM edge at the viewport bottom (grow-up), and does the panel
	# snap back to PANEL_MIN_HEIGHT when the text shrinks again?
	var obj_ui = sys.get("_object_ui")
	if obj_ui != null:
		var status: Label = obj_ui.get("_status_label")
		if status != null:
			var obj_root: Control = obj_ui.get("_root")
			status.text = "Live update failed for ID 20000001 (20000001) — the body still uses its cached window. Backend error: HTTP 503 Service Unavailable after 3 retry attempts with exponential backoff."
			for i in 3:
				await process_frame
			print("[B1] object panel with LONG status (expect bottom=720, grew UP):")
			print("    offset_top=", obj_root.offset_top,
				"  min_size=", obj_root.get_minimum_size(),
				"  size=", obj_root.size,
				"  bottom_edge=", obj_root.position.y + obj_root.size.y,
				"  (viewport h=", vp.size.y, ")")
			print("    status label size=", status.size, " (lines ≈ ",
				status.size.y / 24.5, ")")
			status.text = "Short status."
			for i in 3:
				await process_frame
			print("[B2] after SHORT status (expect back to offset_top=-380, bottom=720):")
			print("    offset_top=", obj_root.offset_top,
				"  size=", obj_root.size,
				"  bottom_edge=", obj_root.position.y + obj_root.size.y)
		else:
			print("[B] SKIP: _status_label not reachable")
	else:
		print("[B] SKIP: _object_ui not reachable")

	quit(0)

func _root_name(layer: String) -> String:
	match layer:
		"TimeUI":
			return "TimeControls"
		"CameraUI":
			return "CameraControls"
		_:
			return "ObjectControls"