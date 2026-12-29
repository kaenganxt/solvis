extends SceneTree
## Anchor-semantics probe (W3 / AGENTS.md §4): the HUD panels are VBoxContainers
## parented to a CanvasLayer (NOT to a Control). This probe answers, empirically,
## the questions the corner-anchoring fix depends on:
##
##   1. For a Control whose parent is a CanvasLayer, does anchor 1.0 resolve to
##      the viewport edge (get_parent_area_size == viewport)?  → yes/no.
##   2. Does a bottom-anchored VBoxContainer pin its BOTTOM edge to the viewport
##      bottom when content fits, and which edge does it grow from when the
##      content (e.g. a wrapped status label) is TALLER than the offset height?
##   3. Does an autowrapping Label (autowrap_mode + custom_maximum_size.x) wrap
##      inside a capped width instead of overflowing the screen edge?
##   4. When the viewport is resized, do anchored panels re-position to the new
##      corner (the behaviour the current absolute-position code lacks)?
##
## Run:  timeout 60 godot --headless --path game --script res://probes/anchor_probe.gd

func _initialize() -> void:
	var cl := CanvasLayer.new()
	root.add_child(cl)
	await process_frame
	# Establish a realistic viewport BEFORE building panels — the headless
	# default (64x64) is smaller than any panel and distorts layout. The Window
	# size setter only takes effect once the tree is up, hence the order.
	root.size = Vector2(1280, 720)
	await process_frame
	var vp: Viewport = cl.get_viewport()
	print("viewport size: ", vp.size)

	# (1) parent area for a bare Control under a CanvasLayer.
	var probe := Control.new()
	cl.add_child(probe)
	await process_frame
	print("[1] parent_control=", str(probe.get_parent_control()),
		"  parent_area_size=", probe.get_parent_area_size(),
		"  viewport=", vp.size)

	# (2a) top-left anchored VBox (anchors 0,0 + offsets) — sits at (16,16),
	#      auto-sizes to content.
	var tl := VBoxContainer.new()
	var tl_label := Label.new()
	tl_label.text = "row"
	tl.add_child(tl_label)
	cl.add_child(tl)
	tl.anchor_left = 0.0
	tl.anchor_top = 0.0
	tl.anchor_right = 0.0
	tl.anchor_bottom = 0.0
	tl.offset_left = 16.0
	tl.offset_top = 16.0
	await process_frame
	print("[2a] top-left VBox  pos=", tl.position, "  size=", tl.size)

	# (2b) bottom-anchored VBox, content FITS under the offset height (3 rows).
	var bl := VBoxContainer.new()
	var i := 0
	while i < 3:
		var l := Label.new()
		l.text = "row %d" % i
		bl.add_child(l)
		i += 1
	cl.add_child(bl)
	bl.anchor_left = 0.0
	bl.anchor_right = 0.0
	bl.anchor_top = 1.0
	bl.anchor_bottom = 1.0
	bl.offset_left = 16.0
	bl.offset_top = -150.0
	bl.offset_bottom = 0.0
	await process_frame
	print("[2b] bottom-left (content fits) pos=", bl.position, "  size=", bl.size,
		"  bottom=", bl.position.y + bl.size.y, "  (viewport h=", vp.size.y, ")")

	# (2b2) bottom panel with AUTO height: anchor_top=1 pins the TOP edge at
	#      H-150, anchor_bottom=0 leaves the height content-driven. Does Godot
	#      honour the inverted rect (top>bottom) by auto-sizing downward?
	var auto_h := VBoxContainer.new()
	var k := 0
	while k < 3:
		var l := Label.new()
		l.text = "row %d" % k
		auto_h.add_child(l)
		k += 1
	cl.add_child(auto_h)
	auto_h.anchor_left = 0.0
	auto_h.anchor_right = 0.0
	auto_h.anchor_top = 1.0
	auto_h.anchor_bottom = 0.0
	auto_h.offset_left = 16.0
	auto_h.offset_top = -150.0
	auto_h.offset_bottom = 0.0
	await process_frame
	print("[2b2] bottom-left AUTO-height pos=", auto_h.position, "  size=", auto_h.size,
		"  bottom=", auto_h.position.y + auto_h.size.y, "  (viewport h=", vp.size.y, ")")

	# (2c) bottom-anchored VBox, content OVERFLOWS the offset height (6 wrapped
	#      rows ≈ 138px vs offset 100px). Which edge is pinned, which grows?
	var grow := VBoxContainer.new()
	var j := 0
	while j < 6:
		var l := Label.new()
		l.text = "wrap line number %d with enough words to break onto a second row" % j
		l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		l.custom_maximum_size = Vector2(280.0, -1.0)
		grow.add_child(l)
		j += 1
	cl.add_child(grow)
	grow.anchor_left = 0.0
	grow.anchor_right = 0.0
	grow.anchor_top = 1.0
	grow.anchor_bottom = 1.0
	grow.offset_left = 16.0
	grow.offset_top = -100.0
	grow.offset_bottom = 0.0
	await process_frame
	print("[2c] bottom-left (content overflows) pos=", grow.position,
		"  size=", grow.size, "  bottom=", grow.position.y + grow.size.y,
		"  (viewport h=", vp.size.y, ")")

	# (3) bottom-RIGHT anchored VBox with an autowrapping status label capped at
	#     280px — does the text wrap inside instead of overflowing the edge?
	var br := VBoxContainer.new()
	var br_label := Label.new()
	br_label.text = "a longer status line that should wrap inside the panel instead of overflowing the screen edge"
	br_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	br_label.custom_maximum_size = Vector2(280.0, -1.0)
	br.add_child(br_label)
	cl.add_child(br)
	br.anchor_left = 1.0
	br.anchor_right = 1.0
	br.anchor_top = 1.0
	br.anchor_bottom = 1.0
	br.offset_left = -300.0
	br.offset_right = -16.0
	br.offset_top = -150.0
	br.offset_bottom = -16.0
	await process_frame
	print("[3] bottom-right VBox pos=", br.position, "  size=", br.size,
		"  label=", br_label.size,
		"  (viewport w=", vp.size.x, "; right edge x=", br.position.x + br.size.x, ")")

	# (4) resize the viewport and re-check that anchored panels track the corner.
	print("--- resizing viewport to 800x600 ---")
	root.size = Vector2(800, 600)
	await process_frame
	await process_frame
	print("[4] viewport now ", vp.size)
	print("    tl pos=", tl.position, "        (expect ~16,16)")
	print("    bl pos=", bl.position, "  bottom=", bl.position.y + bl.size.y,
		"  (expect bottom ~= 600)")
	print("    br pos=", br.position, "  right=", br.position.x + br.size.x,
		"  (expect right ~= 784)")

	quit(0)
