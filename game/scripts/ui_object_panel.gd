extends CanvasLayer
class_name UiObjectPanel
## M8/M11 object-management HUD (docs/architecture.md §5 "UI"): a
## CanvasLayer companion to ui_time_panel.gd / ui_camera_panel.gd (same
## pattern — the scene is injected as an untyped var BEFORE add_child; the
## harness reaches the widgets through the `_`-prefixed members). Sections:
##
##   - layer toggles    planets / moons / spacecraft CheckBoxes (all default
##                      ON — the M5/M7 visual baseline; §7 "planets
##                      default-on; moons; spacecraft"). Hiding a layer hides
##                      its bodies, labels AND orbit lines (scene
##                      set_layer_visible) AND filters the scene object list
##                      (M11: the checkboxes filter the roster view too).
##   - scene list       the scene's OWN roster as ROWS (one HBoxContainer
##                      per body, rebuilt from scene.body_ids + body_info):
##                      a flat name Button — click = camera focus, GATED on
##                      the data state (a pending/stale/failed body never
##                      focuses; its row carries a ⏳ loading or ⚠ warning
##                      prefix instead) — plus a small 🗑 Button on the right
##                      that removes THAT body (scene.remove_body; the per-
##                      row button carries the id, so no selection step and
##                      no index-vs-id mixup). Hovering a non-valid row shows
##                      a tooltip with the reason + the data interval. The
##                      rows rebuild on body_added/body_removed and the layer
##                      checkboxes, and update in place on
##                      body_data_state_changed. Bodies not in the scene are
##                      reachable again via search & add.
##   - search & add     search LineEdit + results ItemList (D84 — replaces
##                      the old add-by-ID row's by-id lookup): while typing,
##                      the scene provider's catalog is filtered live (name/id
##                      substring, case-insensitive — the browser's semantics)
##                      and selecting a result runs the add flow; a bare
##                      Horizons ID that matches no catalog entry gets an
##                      explicit "look it up on Horizons" result, so
##                      catalog-EXTERNAL bodies (comets, asteroids,
##                      spacecraft) stay addable. Validation still goes
##                      through the backend session's meta(id) `found` flag —
##                      the §7 "backend-validated" check that catches the
##                      400-is-an-asteroid trap (and Moon-is-301, not 400).
##                      The backend session is created LAZILY on SELECTION in
##                      mock mode (D49/D64: SolvisBackend.new() spawns the
##                      Horizons worker); in M11 backend mode the session
##                      already exists from startup. With the extension absent
##                      the panel reports "backend unavailable" instead of
##                      crashing. M10: a catalog-EXTERNAL id (found:false)
##                      still kicks off an async OBJ_DATA physical-data fetch
##                      (scene tracks + polls, D30) and the body is
##                      added/updated from the fetched metadata via
##                      physical_data_settled. D87: when OBJ_DATA reports
##                      nothing physical (a spacecraft's mission-narrative
##                      envelope has no `Target body name:` header and no
##                      radius lines) but the loaded listing knows the id,
##                      the body is added from the listing's name anyway —
##                      the mission window (VECTORS) is unaffected by
##                      OBJ_DATA. Added bodies are REMOVABLE like the rest
##                      of the roster (M11).
##   - (removed)        M11 drops the mission-window row (start-JD + days +
##                      step + Fetch): fetching is fully AUTOMATIC now —
##                      the scene submits the default set's windows at
##                      startup and refetches per speed tier / scrub, on
##                      grid-aligned cache cells (window_policy.gd). The
##                      indeterminate ProgressBar (D77) stays: it follows
##                      fetch_progress through the whole automatic flow.
##                      User-added bodies focus the camera when their window
##                      lands (decision 4); background landings stay quiet
##                      (the list's ⚠ clearing IS the feedback).
##
## Sync discipline (D56): the checkboxes are the source of truth (user click
## -> handler -> scene); nothing writes back into them, so no
## set_pressed_no_signal() needed here. The scene list AND the add-results
## list are rebuilt on their triggers (clear + re-add) — no feedback loops.

## Set by the owner (SolarSystem3D) BEFORE add_child — _ready() builds against it.
var scene # untyped: dynamic dispatch (SolarSystem3D instance)

## Default anchored-rect height of the panel (the original layout's 380px).
## Long wrapped status content lifts the top edge past this — see _process().
const PANEL_MIN_HEIGHT := 380.0

var _root: VBoxContainer
var _planets_check: CheckBox
var _moons_check: CheckBox
var _spacecraft_check: CheckBox
## The scene's own roster as ROWS: one HBoxContainer per body — a flat name
## Button (click = camera focus, gated on the data state) + a small 🗑 Button
## on the right (removes THAT body). Replaces the old ItemList + the single
## "Remove from scene" button: the per-row button carries the body's real id,
## which also fixes the old remove bug (it read the ItemList selection INDEX
## as an id and reported "ID 0 / ID 1 is not in the scene"). `_rows` maps
## id -> {"name": Button, "remove": Button} for the in-place data-state
## updates. Non-valid rows carry a ⏳ (loading) or ⚠ (out-of-range/failed)
## prefix plus a hover tooltip naming the reason and the data interval.
var _scene_rows_scroll: ScrollContainer # fixed-height scroll window (the old ItemList's 150px role)
var _scene_rows: VBoxContainer
var _rows := {}
var _scene_info: Label
var _add_search: LineEdit # D84: live search replaces the by-id LineEdit
var _add_results: ItemList # matches while typing; hidden while idle (no min-size cost)
var _status_label: Label
var _progress_bar: ProgressBar # M9 (D77): indeterminate while jobs are in flight
var _mb_entries: Array = [] # D85: the loaded full Horizons listing — empty until the warm-up lands it (sync disk read or async settle); once set it SUPERSEDES the local catalog as the search & add source
## M11: ids the USER added through the search & add flow this session — the
## ONLY bodies whose window landings get camera focus + status churn
## (decision 4: background refetches of the startup set stay quiet; the
## list's ⚠ clearing is their feedback). External ids are recorded at
## SUBMIT time (they materialise on the OBJ_DATA settle, not at select).
var _user_added := {}

func _ready() -> void:
	if scene == null:
		print("UiObjectPanel: no scene attached — panel not built")
		return
	_build()
	# Pin to the viewport's BOTTOM-RIGHT corner (the time panel owns top-left,
	# the camera panel bottom-left). anchor_left/right = 1 + offset_left -300 put
	# the left edge at viewport_width - 300; offset_right -16 pins the right edge
	# 16px in, giving a FIXED ~284px column. anchor_top/bottom = 1 + offset_top
	# -PANEL_MIN_HEIGHT lift the top edge to viewport_height - 380. Two wins
	# over the old one-shot `position`: (a) the panel re-resolves to the corner
	# on resize (probe-verified: probes/anchor_probe.gd), and (b) the fixed
	# width keeps the status readout from growing past the screen edge — long
	# warnings autowrap inside the column instead (see StatusLabel below).
	_root.anchor_left = 1.0
	_root.anchor_right = 1.0
	_root.anchor_top = 1.0
	_root.anchor_bottom = 1.0
	_root.offset_left = -300.0
	_root.offset_right = -16.0
	_root.offset_top = -PANEL_MIN_HEIGHT
	_root.offset_bottom = 0.0
	_refresh_scene_list()
	# M11: the opening status leads with the scene's data note — the mock
	# fallback ("backend unavailable — showing simulated data") or nothing.
	var note: String = scene.data_note()
	_status_label.text = note if note != "" else "Pick layers, click a body to focus it, or search for one to add."
	# Fetch outcomes arrive as scene signals (poll-driven, D30 — no worker
	# signals exist: the backend's Gd<T> is !Send). M9: fetch_progress drives
	# the indeterminate progress bar; mission_finished carries the window's
	# `source` so a disk-cache serve is distinguishable from a live fetch.
	# M10: physical_data_settled carries OBJ_DATA outcomes (the search & add
	# path for catalog-external ids). D85: horizons_catalog_settled carries
	# the full-MB-listing outcome (the search-as-you-type warm-up).
	# M11: the roster signals drive the scene list; data_status is the
	# aggregate voice (background settles stay quiet otherwise).
	scene.mission_finished.connect(_on_mission_finished)
	scene.fetch_progress.connect(_on_fetch_progress)
	scene.physical_data_settled.connect(_on_physical_data_settled)
	scene.horizons_catalog_settled.connect(_on_horizons_catalog_settled)
	scene.body_added.connect(_on_body_added)
	scene.body_removed.connect(_on_body_removed)
	scene.body_data_state_changed.connect(_on_body_data_state_changed)
	scene.data_status.connect(_on_data_status)

## Keep the panel's BOTTOM edge pinned to the viewport bottom even when a long
## status message wraps to many lines. A bottom-anchored container grows
## DOWNWARD from its pinned top (probe-verified: probes/anchor_probe.gd [2c]
## and probes/panel_layout_probe.gd [B] — a 6-line status needs 480px inside a
## 380px rect, leaving 100px hanging off the screen bottom), so lift the TOP
## edge instead: offset_top = -content_height re-pins the bottom exactly at
## viewport_height. Hysteresis both ways: grow only while content exceeds the
## current rect, snap back to PANEL_MIN_HEIGHT once content fits the default
## rect again — comparing against the rect (not the size) keeps the settled
## state stable across frames.
func _process(_delta: float) -> void:
	if _root == null:
		return # _ready() bailed out (no scene attached) — nothing to re-pin.
	var content_h := _root.get_minimum_size().y
	var rect_h := _root.offset_bottom - _root.offset_top
	if content_h > rect_h:
		_root.offset_top = -content_h
	elif rect_h > PANEL_MIN_HEIGHT and content_h <= PANEL_MIN_HEIGHT:
		_root.offset_top = -PANEL_MIN_HEIGHT

func _build() -> void:
	_root = VBoxContainer.new()
	_root.name = "ObjectControls"
	add_child(_root)

	# --- layer toggles -------------------------------------------------------
	var toggles := HBoxContainer.new()
	toggles.name = "LayerToggles"
	_root.add_child(toggles)

	# CheckBox is a Button subclass with toggle_mode DEFAULTING TO TRUE (4.8
	# docs, class_checkbox.rst property table) — but button_pressed starts
	# FALSE, and §7 wants every layer ON by default: pin the state BEFORE
	# connecting (a set after connect would fire toggled — D56).
	_planets_check = CheckBox.new()
	_planets_check.name = "PlanetsCheck"
	_planets_check.text = "Planets"
	_planets_check.button_pressed = true
	_planets_check.toggled.connect(_on_planets_toggled)
	toggles.add_child(_planets_check)

	_moons_check = CheckBox.new()
	_moons_check.name = "MoonsCheck"
	_moons_check.text = "Moons"
	_moons_check.button_pressed = true
	_moons_check.toggled.connect(_on_moons_toggled)
	toggles.add_child(_moons_check)

	_spacecraft_check = CheckBox.new()
	_spacecraft_check.name = "SpacecraftCheck"
	_spacecraft_check.text = "Spacecraft"
	_spacecraft_check.button_pressed = true
	_spacecraft_check.toggled.connect(_on_spacecraft_toggled)
	toggles.add_child(_spacecraft_check)

	# --- scene object list (rows) ---------------------------------------------
	# The scene's OWN roster (every added or default-set body), not the
	# provider's catalog: one ROW per body — a flat name Button (click = camera
	# focus, gated on the data state) + a small 🗑 Button on the right (removes
	# THAT body). The old ItemList + single "Remove from scene" button is gone:
	# the per-row button carries the body's id, so removal needs no selection
	# and the old index-as-id bug ("ID 0 / ID 1 is not in the scene") cannot
	# recur. The layer checkboxes filter the rows too (they hid 3D bodies only
	# before). Non-valid rows carry a ⏳/⚠ prefix + a hover tooltip.
	# The rows live inside a ScrollContainer with a FIXED minimum height — the
	# old ItemList's 150px role. A bare VBoxContainer's minimum size GROWS with
	# its content, and 12 rows (~490px) lift the bottom-anchored panel's top
	# edge into the top-right display panel (probe-measured: ObjectUI top at
	# y=50 vs the display band y=16..166 — panel_layout_probe.gd). The scroll
	# window keeps the panel inside PANEL_MIN_HEIGHT and scrolls the roster
	# instead — the same UX the ItemList gave, and the D78 re-pin's snap-back
	# branch keeps firing (content fits PANEL_MIN_HEIGHT again).
	_scene_rows_scroll = ScrollContainer.new()
	_scene_rows_scroll.name = "SceneRowsScroll"
	_scene_rows_scroll.custom_minimum_size = Vector2(240.0, 180.0)
	_scene_rows_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_root.add_child(_scene_rows_scroll)
	_scene_rows = VBoxContainer.new()
	_scene_rows.name = "SceneRows"
	_scene_rows_scroll.add_child(_scene_rows)

	_scene_info = Label.new()
	_scene_info.name = "SceneInfo"
	_scene_info.text = "Click a row to focus the camera on it; 🗑 removes it."
	# Same overflow guard as StatusLabel: this label's text is ~300px wide,
	# which (as a bare Label with no width bound) stretched the whole
	# bottom-right column past the viewport edge. Autowrap + a 280px maximum
	# width keep it inside the ~285px panel (probe-verified: probes/
	# panel_layout_probe.gd).
	_scene_info.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_scene_info.custom_maximum_size = Vector2(280.0, -1.0)
	_root.add_child(_scene_info)

	# --- search & add ---------------------------------------------------------
	# D84: the old "add by ID" row (Horizons-ID LineEdit + Add button, lookup
	# on press) is a live search now — results appear while typing (the
	# catalog browser's filter pattern, D67) and selecting a result runs the
	# add flow. M11: the mission-window Fetch that shared this field is gone
	# (fetching is automatic), but the field's resolution semantics are
	# unchanged — bare integer = id, else a unique name/id match.
	_add_search = LineEdit.new()
	_add_search.name = "AddSearch"
	# Short enough to fit the ~284px column un-clipped (the longer
	# "Search name or Horizons ID (e.g. Moon, 301)…" was cut at the edge —
	# verified by eye in the render-smoke frame).
	_add_search.placeholder_text = "Name or Horizons ID (e.g. Moon)…"
	_add_search.text_changed.connect(_on_add_search_changed)
	_root.add_child(_add_search)

	_add_results = ItemList.new()
	_add_results.name = "AddResults"
	# An ItemList has no minimum size of its own (probe-verified: it collapses
	# to (0,0) in a container) — the custom minimum is what makes it occupy
	# space. Visibility alone keeps the idle panel compact: a hidden child
	# contributes to NEITHER the container's minimum size NOR its layout
	# (tree probe), so an empty search leaves the 380px baseline alone; when
	# results appear the +90px rides D78's re-pin (the panel grows up, the
	# bottom edge stays pinned). 90px ≈ 3-4 rows; more matches scroll.
	_add_results.custom_minimum_size = Vector2(240.0, 90.0)
	_add_results.visible = false
	_add_results.item_selected.connect(_on_add_result_selected)
	_root.add_child(_add_results)

	# M11: the mission-window row (start-JD + days + step + Fetch) is REMOVED
	# — fetching is fully automatic (the scene submits the startup batch and
	# refetches per speed tier / scrub; window_policy.gd). The progress bar
	# stays: fetch_progress drives it through the whole automatic flow.
	# M9 progress indicator (D77): the worker reports settle/fail only — no
	# partial progress crosses the thread boundary (D30) — so the bar is
	# INDETERMINATE (an animated sweep; a determinate fill would be a lie).
	# Hidden unless mission-window jobs are in flight; the scene's
	# fetch_progress signal drives visibility. Sits above the status readout.
	_progress_bar = ProgressBar.new()
	_progress_bar.name = "FetchProgress"
	_progress_bar.indeterminate = true
	_progress_bar.visible = false
	_root.add_child(_progress_bar)

	_status_label = Label.new()
	_status_label.name = "StatusLabel"
	# Long warnings/errors (e.g. "Live update failed for ID … — the body still
	# uses its cached window.") used to run past the RIGHT screen edge: a bare
	# Label has no width bound, so its text stretched the bottom-right column
	# beyond the viewport and got clipped. Autowrap + a custom maximum width keep
	# the message inside the panel (probe-verified: probes/anchor_probe.gd) — it
	# wraps to as many lines as it needs within ~280px (the column is ~284px)
	# instead of overflowing. The -1 height means "unbounded": the label grows
	# downward to fit the wrapped lines.
	_status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_status_label.custom_maximum_size = Vector2(280.0, -1.0)
	_root.add_child(_status_label)

# --- layer toggles -------------------------------------------------------------

func _on_planets_toggled(on: bool) -> void:
	scene.set_layer_visible("planets", on) # untyped -> dynamic dispatch
	_refresh_scene_list() # M11: the checkboxes filter the roster view too

func _on_moons_toggled(on: bool) -> void:
	scene.set_layer_visible("moons", on)
	_refresh_scene_list()

func _on_spacecraft_toggled(on: bool) -> void:
	scene.set_layer_visible("spacecraft", on)
	_refresh_scene_list()

# --- scene object list (rows) ------------------------------------------------------

## Rebuild the roster view from the scene's OWN list (body_ids + body_info),
## filtered by the layer checkboxes (the toggles filter the rows too, not just
## the 3D bodies). Each row: a flat name Button (⏳ prefix while the window is
## still loading, ⚠ when the data does not cover the current instant — backend
## mode only; mock mode answers everything, so every row is plain) + a 🗑
## remove Button carrying the body's id. Rows rebuild from scratch — there is
## no selection to preserve (each Button knows its id).
func _refresh_scene_list() -> void:
	for child in _scene_rows.get_children():
		_scene_rows.remove_child(child)
		child.queue_free()
	_rows.clear()
	for id in scene.body_ids():
		var info: Dictionary = scene.body_info(id)
		if not _layer_checked(String(info["layer"])):
			continue
		_add_scene_row(id, info)

## Build one roster row: the name Button (click = focus, gated on the data
## state) + the 🗑 Button (removes THIS body). `flat` keeps the name Button
## reading like a list entry; the name expands to fill the row so the 🗑 sits
## at the right edge. Both Buttons carry the body's id via bound handlers.
func _add_scene_row(id: int, info: Dictionary) -> void:
	var row := HBoxContainer.new()
	row.name = "Row_%d" % id
	var name_btn := Button.new()
	name_btn.name = "Name"
	name_btn.text = _state_prefix(String(info["data_state"])) + String(info["name"])
	name_btn.flat = true
	name_btn.alignment = HORIZONTAL_ALIGNMENT_LEFT
	name_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	name_btn.tooltip_text = _row_tooltip(info)
	name_btn.pressed.connect(_on_row_focus.bind(id))
	var remove_btn := Button.new()
	remove_btn.name = "Remove"
	remove_btn.text = "🗑"
	remove_btn.tooltip_text = "Remove %s from the scene" % String(info["name"])
	remove_btn.pressed.connect(_on_row_remove.bind(id))
	row.add_child(name_btn)
	row.add_child(remove_btn)
	_scene_rows.add_child(row)
	_rows[id] = {"name": name_btn, "remove": remove_btn}

## The row's name prefix: ⏳ while the body is still LOADING (its window job
## is in flight — a loading indicator, not a warning), ⚠ when the data does
## not cover the current instant (stale/failed), "" when valid. Both glyphs
## render in this build's font fallback chain (probe-verified; AGENTS.md §4 —
## Font.has_char() under-reports coverage, the rasterized frame is truth).
func _state_prefix(state: String) -> String:
	if state == "pending":
		return "⏳ "
	if state == "stale" or state == "failed":
		return "⚠ "
	return ""

## The hover tooltip for a row: the REASON the body is hidden + the interval
## its data covers (user report: hovering an out-of-validity body should say
## why and when data is available). "" for valid bodies (nothing to say).
## Two intervals ride in body_info: fetch_lo/fetch_hi — the IN-FLIGHT request
## (named by the pending tooltip) — and data_lo/data_hi — the LANDED coverage
## (named by the stale/failed tooltips). -1 = none yet.
func _row_tooltip(info: Dictionary) -> String:
	var state: String = String(info["data_state"])
	if state == "valid":
		return ""
	var lo: float
	var hi: float
	if state == "pending":
		lo = float(info.get("fetch_lo", -1.0))
		hi = float(info.get("fetch_hi", -1.0))
	else:
		lo = float(info.get("data_lo", -1.0))
		hi = float(info.get("data_hi", -1.0))
	var span: String = ""
	if lo >= 0.0 and hi >= lo:
		span = "%s – %s" % [scene.format_jd(lo), scene.format_jd(hi)]
	match state:
		"pending":
			if span == "":
				return "Still loading — no trajectory data yet; the body appears when the window lands."
			return "Still loading — the window being fetched covers %s; the body appears when it lands." % span
		"stale":
			if span == "":
				return "Outside the data's validity period — no cached window; a refetch is in flight."
			return "Outside the data's validity period — available data covers %s, but the current time is past it; a refetch is in flight." % span
		"failed":
			if span == "":
				return "Last fetch failed — no usable data yet; a retry follows when time or speed changes."
			return "Last fetch failed — the last window covered %s; a retry follows when time or speed changes." % span
	return ""

## Whether a layer's checkbox is ON (the row filter + the 3D visibility
## verdict share this read; unknown layers stay visible — defensive).
func _layer_checked(layer: String) -> bool:
	match layer:
		"planets":
			return _planets_check.button_pressed
		"moons":
			return _moons_check.button_pressed
		"spacecraft":
			return _spacecraft_check.button_pressed
	return true

## Name Button press: the M11/D95 focus gate — a hidden body has no
## interpolated position, so focusing it would park the camera on zeros;
## report instead (the row's prefix clears when the window lands).
func _on_row_focus(id: int) -> void:
	_focus_body(id)

## The shared focus logic (name Button press; harnesses drive it directly
## through call()).
func _focus_body(id: int) -> void:
	var info: Dictionary = scene.body_info(id)
	var name: String = String(info.get("name", ""))
	var state: String = String(info.get("data_state", ""))
	if state != "valid":
		_scene_info.text = "%s (id %d) has no usable trajectory data yet — it stays hidden until the window lands." % [name, id]
		return
	scene.focus_body(id)
	_scene_info.text = "Focused %s (id %d)." % [name, id]

## 🗑 Button press: remove THAT body — the row carries the id, so there is
## no selection step and no index-as-id mixup (the old single-button bug).
func _on_row_remove(id: int) -> void:
	var info: Dictionary = scene.body_info(id)
	if scene.remove_body(id):
		_scene_info.text = "Removed %s (id %d) from the scene — search for it to add it back." % [String(info.get("name", "")), id]
	else:
		_scene_info.text = "ID %d is not in the scene." % id

# --- M11 roster signals -------------------------------------------------------------

## The scene's roster changed: rebuild the list (the new/removed body
## appears/disappears; ⚠ state comes from body_info). body_removed ALSO
## drops the id from the user-added set — a re-added body starts quiet
## again until the user interacts with it.
func _on_body_added(_id: int) -> void:
	_refresh_scene_list()

func _on_body_removed(id: int) -> void:
	_user_added.erase(id)
	_refresh_scene_list()

## The scene announces a body's data-state move (pending -> valid / stale /
## failed). Update the row IN PLACE — ⏳/⚠ prefix on, off, or still on with
## a fresh name (the MB-listing rename can land between rebuilds) and a
## fresh hover tooltip (the interval widens as windows land) — so the
## startup batch's settle storm never churns the widget tree.
func _on_body_data_state_changed(id: int, _state: String) -> void:
	var row: Dictionary = _rows.get(id, {})
	var name_btn: Button = row.get("name", null)
	if name_btn == null:
		return # filtered out by a layer toggle — the rebuild will show it
	var info: Dictionary = scene.body_info(id)
	name_btn.text = _state_prefix(String(info["data_state"])) + String(info["name"])
	name_btn.tooltip_text = _row_tooltip(info)

## The aggregated data-source voice (M11): the mock-fallback note or the
## startup batch's failure report. Per-body failures stay quiet — the ⚠
## IS their indicator (decision 4).
func _on_data_status(message: String) -> void:
	_status_label.text = message

# --- search & add (D84) ----------------------------------------------------------

func _on_add_search_changed(text: String) -> void:
	# Signal-argument discipline (D56 quirk class): text_changed does NOT
	# fire on programmatic text sets in this build — on user input the
	# argument IS the widget text, so behaviour is identical to reading the
	# field; taking it as a parameter also lets harnesses drive this path
	# directly via call().
	_populate_add_results(text.strip_edges())

func _populate_add_results(query: String) -> void:
	_add_results.clear()
	if query == "":
		_add_results.visible = false
		return
	var needle := query.to_lower()
	var hits := 0
	# D85: once the full listing is loaded it SUPERSEDES the local catalog
	# as the source (the 827-body MB table contains every catalog body and
	# much more); until it arrives the search stays on the local catalog
	# (D84 semantics, verbatim). The wire shapes differ — catalog rows carry
	# `kind`, MB rows carry `designation`/`aliases` — so the match and the
	# label are field-driven (.get with "" defaults covers both).
	var source: Array = _mb_entries if not _mb_entries.is_empty() else scene.catalog_entries()
	for e in source:
		var d: Dictionary = e
		var name := String(d.get("name", ""))
		var id := int(d["id"])
		var kind := String(d.get("kind", "")) # catalog rows only
		var aliases := String(d.get("aliases", "")) # MB rows only
		var designation := String(d.get("designation", "")) # MB rows only
		if name.to_lower().contains(needle) or str(id).contains(needle) \
				or aliases.to_lower().contains(needle) or designation.to_lower().contains(needle):
			var label := name
			var tail := kind if kind != "" else (aliases if aliases != "" else designation)
			if tail != "":
				label += " — " + tail
			_add_results.add_item(label)
			# Metadata rides along: the selection handler needs the id.
			_add_results.set_item_metadata(_add_results.item_count - 1, id)
			hits += 1
	if hits == 0 and query.is_valid_int():
		# No match, but the query is a bare Horizons ID: offer an explicit
		# lookup so catalog-EXTERNAL bodies (comets, asteroids, spacecraft —
		# e.g. 400 = asteroid Ducrosa, absent from the MB listing) stay
		# addable. Selection runs the SAME add flow; meta()'s found flag
		# decides add vs. the async OBJ_DATA fetch.
		_add_results.add_item("Look up ID %s on Horizons" % query)
		_add_results.set_item_metadata(_add_results.item_count - 1, int(query))
		hits += 1
	elif hits == 0:
		# D86 warm-up trigger: a miss in the local catalog that is NOT a
		# bare ID — the query opts in to the backend (ensure runs inside
		# _warm_full_catalog) and warms the full listing. D87: when the
		# warm-up itself RE-SCORES the query (the synchronous disk-cache
		# serve), that re-score owns the list's content and visibility —
		# RETURN here so this call's hits==0 does not stomp it (the bug:
		# the outer hits==0 hid the freshly re-scored results of the first
		# miss query after a cold _mb_entries). Every other warm-up outcome
		# (skipped, in flight, async submitted) leaves the list empty for
		# now: fall through and hide it; the async settle re-scores when
		# the listing lands.
		if _warm_full_catalog(query):
			return
	# Hidden while idle (no query / no matches): a hidden child contributes
	# to NEITHER the container's minimum size NOR its layout (tree probe),
	# so the panel keeps its 380px baseline until results actually appear;
	# the +90px rides D78's re-pin when they do.
	_add_results.visible = hits > 0

## D85/D86: warm the full Horizons MB listing — the authoritative id↔name
## table behind this search. D86: a query the local catalog cannot answer
## opts in to the backend right here (ensure_backend_provider — idempotent;
## in M11 backend mode the session already exists from startup, so this is
## a no-op passthrough; in mock mode it stays the user-action-only opt-in).
## First a synchronous disk-cache read: the listing is near-static, so a
## previous session's cache serves instantly and offline — the CURRENT query
## is then re-scored against it. A cold cache submits the async worker job
## (the scene tracks + polls it, D30); the settle handler re-populates when
## the listing lands.
## Guards, in order: the listing is ALREADY loaded (a miss against it is
## final — this also bounds the re-score: a query nothing matches re-enters
## the warm-up once, finds the listing set, and stops); no session
## constructable (extension missing) or one without the listing methods
## (harness fakes) leaves the search on the local catalog; a fetch already
## in flight waits for its settle instead of re-submitting.
## Returns true ONLY when this call re-scored `query` against a just-loaded
## listing (the synchronous disk-cache serve) — then the re-score owns
## _add_results and the caller must not stomp it. Every other outcome
## (listing already loaded, no session, in flight, async submitted) returns
## false and leaves the list empty/hidden for now; the async settle
## re-scores when the listing lands.
func _warm_full_catalog(query: String) -> bool:
	if not _mb_entries.is_empty():
		return false # listing already loaded — a miss is final; also stops the
		# warm-cache re-score cycle for a query nothing matches (recursion)
	var bp = scene.backend_provider()
	if bp == null:
		# D86 (mock mode): a query the local catalog cannot answer opts in to
		# the backend right here — ensure() is idempotent and guarded (D57:
		# runtime load behind the ClassDB guard; it only ever runs on this
		# user action), and answers null without the extension (the search
		# then stays local, silently). M11 backend mode: bp is the startup
		# session — this branch never fires there.
		bp = scene.ensure_backend_provider()
	if bp == null or not bp.has_method("mb_catalog"):
		return false # no session constructable, or one without the listing methods
	if scene.pending_horizons_catalog() > 0:
		return false # a listing job is already in flight — its settle re-populates
	var cached: Array = bp.mb_catalog()
	if not cached.is_empty():
		_mb_entries = cached
		_status_label.text = "Full Horizons catalog loaded from the offline disk cache (%d bodies) — searching it." % cached.size()
		# Re-score THIS query against the loaded listing. Bounded by the
		# guard above: a query nothing matches re-enters the warm-up once,
		# finds _mb_entries set, and stops there.
		_populate_add_results(query)
		return true # the re-score above owns the list now
	if scene.request_horizons_catalog() > 0:
		_status_label.text = "Searching the full Horizons catalog — results widen when the listing lands…"
	return false # async job submitted; its settle re-scores

## The scene's poll drain announces MB-listing outcomes (D30 — poll, never
## signal). On success the listing supersedes the local catalog as the
## search source (and feeds _resolve_target): the CURRENT query is
## re-scored against it immediately. On failure: report — the search stays
## on the local catalog (D84 semantics); the next miss-query re-submits.
func _on_horizons_catalog_settled(ok: bool, message: String, entries: Array) -> void:
	if ok and not entries.is_empty():
		_mb_entries = entries
		_status_label.text = "Full Horizons catalog loaded (%d bodies) — search now covers all of it." % entries.size()
		# M11/D87: the settle's _apply_listing_names pass may have renamed
		# catalog-external roster bodies ("ID -31" -> Voyager 1) just before
		# this signal — rebuild the scene list so the items carry the fresh
		# names (the ⚠ prefixes come along from body_info).
		_refresh_scene_list()
		if _add_search != null:
			_populate_add_results(_add_search.text.strip_edges())
	else:
		_status_label.text = "Full-catalog search unavailable: %s — search stays on the local catalog." % message

func _on_add_result_selected(index: int) -> void:
	var id: int = int(_add_results.get_item_metadata(index))
	_add_body(id)

## The add flow, carried over from the old by-id handler (D84): identical
## semantics — lazy backend session, meta() validation, and the OBJ_DATA
## fallback for catalog-EXTERNAL ids. M11: the "request a mission window"
## step is gone from the wording — in backend mode the scene submits the
## body's trajectory window AUTOMATICALLY (add_body_from_meta), and the id
## joins _user_added here: the ONLY ids whose window landing gets camera
## focus + status churn (decision 4).
func _add_body(id: int) -> void:
	# Lazy backend session (D49/D64 — mock mode): null when the extension is
	# not registered — report, never crash. M11 backend mode: the session
	# already exists from startup (ensure() is idempotent and returns it).
	var bp = scene.ensure_backend_provider()
	if bp == null:
		_status_label.text = "Backend unavailable — adding a body needs the SolvisBackend extension (mock-first, D49)."
		return
	# meta() is a synchronous catalog lookup (D34): the `found` flag is the
	# §7 validation that catches e.g. 400 = asteroid Ducrosa (not Earth) and
	# reminds that the Moon is 301.
	var m: Dictionary = bp.meta(id)
	if not bool(m["found"]):
		# M10: a catalog-EXTERNAL id — the catalog knows nothing about it, but
		# Horizons' OBJ_DATA may still report physical data (small bodies,
		# comets, spacecraft). Request it asynchronously (D30: the scene tracks
		# + polls; the outcome arrives as physical_data_settled and the body
		# is then added from the fetched metadata). A refusal (0 — e.g. the
		# EMB, D70) or a session without the method keeps the plain message.
		var n: int = scene.request_physical_data(id)
		if n > 0:
			# M11: recorded at SUBMIT time — the body materialises on the
			# OBJ_DATA settle, and its window lands after (add path).
			_user_added[id] = true
			_status_label.text = "ID %d not found in the backend catalog — fetching its physical data (OBJ_DATA)…" % id
		else:
			_status_label.text = "ID %d not found in the backend catalog." % id
		return
	# Wire shape into the scene: {name, kind, radius_km, color: {r,g,b}}.
	# radius_km may be nil (Option<f64>, D39) — the scene clamps nil to 0.
	var meta: Dictionary = {
		"name": String(m["name"]),
		"kind": String(m["kind"]),
		"radius_km": m["radius_km"],
		"color": m["color"],
	}
	if not scene.add_body_from_meta(id, meta):
		_status_label.text = "ID %d (%s) is already rendered." % [id, String(m["name"])]
		return
	_user_added[id] = true
	if scene.is_backend_mode():
		_status_label.text = "Added %s (id %d, %s) — trajectory window fetching in the background (it focuses the camera when it lands)." % [String(m["name"]), id, String(m["kind"])]
	else:
		_status_label.text = "Added %s (id %d, %s)." % [String(m["name"]), id, String(m["kind"])]

## Resolve free text to a body id (D84, D87): a bare integer is the Horizons
## id itself — NEGATIVES INCLUDED (every spacecraft id is negative, so the
## old -1-sentinel-vs-`id < 0` check rejected them as "unresolved");
## otherwise a case-insensitive name/id match in the source — UNIQUE only
## (ambiguous or empty text is reported, never silently resolved to the
## first hit). D85: once the full listing is loaded it supersedes the local
## catalog here too, and the match widens to the MB rows' designation/
## aliases ("Luna" finds the Moon, "Geocenter" finds Earth). D87: the
## result is {id, found, hits} — `found` separates "unresolved" from a
## legitimate negative id; `hits` lets the caller word the failure (empty
## / no-match vs. ambiguous).
func _resolve_target(text: String) -> Dictionary:
	if text == "":
		return {"id": -1, "found": false, "hits": 0}
	if text.is_valid_int(): # String.is_valid_int (4.8 docs; accepts "-31")
		return {"id": int(text), "found": true, "hits": 1}
	var needle := text.to_lower()
	var source: Array = _mb_entries if not _mb_entries.is_empty() else scene.catalog_entries()
	var found := -1
	var hits := 0
	for e in source:
		var d: Dictionary = e
		var id := int(d["id"])
		var name := String(d.get("name", ""))
		var aliases := String(d.get("aliases", ""))
		var designation := String(d.get("designation", ""))
		if name.to_lower().contains(needle) or str(id).contains(needle) \
				or aliases.to_lower().contains(needle) or designation.to_lower().contains(needle):
			found = id
			hits += 1
	if hits == 1:
		return {"id": found, "found": true, "hits": 1}
	return {"id": -1, "found": false, "hits": hits}

# --- fetch outcomes -------------------------------------------------------------------

## M9 (D77): the scene announces every change to the in-flight job count;
## the indeterminate bar shows while jobs are pending and hides when the
## queue drains. The status line names the count while anything is flying
## (M11: the jobs are the AUTOMATIC startup batch / refetches now — the
## count wording covers both).
func _on_fetch_progress(pending: int) -> void:
	_progress_bar.visible = pending > 0
	if pending > 0:
		_status_label.text = "%d mission-window fetch(es) in flight — waiting for the worker…" % pending

## M11 (decision 4): only USER-added bodies churn the camera + the status
## line on a window landing — the startup set's background refetches stay
## QUIET (the scene list's ⚠ clearing IS their feedback; auto-focusing a
## planet mid-playback would yank the camera). The scene dropped settles
## for removed bodies before this signal, so an id here is always rendered.
func _on_mission_finished(id: int, ok: bool, message: String, source: String) -> void:
	if not _user_added.has(id):
		return # background landing — no camera focus, no status churn
	if ok:
		# The window is cached in the backend session — state_at() now serves
		# interpolated states (D58); land the camera on the new body. BUT
		# only when the camera is not ALREADY following it: a refetch landing
		# (e.g. the speed-change window refetch) must keep the user's zoom —
		# the spring tracks the body continuously, so a re-focus would reset
		# the distance to radius×focus-factor and throw the zoom away (user
		# report). M9 (D76): a "disk" source means the serve came from a
		# previous session's cache (offline-safe) — say so instead of
		# implying a live fetch.
		var following: bool = scene.is_following(id) # explicit type: scene is untyped (§4)
		if not following:
			scene.focus_body(id)
		if source == "disk":
			_status_label.text = "Window ready for ID %d — %s (served from the offline disk cache)." % [id, "camera still following at your current zoom" if following else "camera following"]
		elif message != "":
			_status_label.text = "Window ready for ID %d — %s (%s)." % [id, "camera still following at your current zoom" if following else "camera following", message]
		else:
			_status_label.text = "Window ready for ID %d — %s." % [id, "camera still following at your current zoom" if following else "camera following"]
	else:
		# M9 error surfacing: a failed refresh still leaves the body on screen
		# when an earlier window is cached (map or disk) — report that instead
		# of implying the body is dead.
		var bp = scene.backend_provider()
		var cached := false
		if bp != null:
			var w: Dictionary = bp.window(id)
			cached = bool(w["found"])
		if cached:
			_status_label.text = "Live update failed for ID %d (%s) — the body still uses its cached window." % [id, message]
		else:
			_status_label.text = "Fetch failed for ID %d: %s" % [id, message]

# --- M10: OBJ_DATA physical-data settle -----------------------------------------

## D87: the loaded listing's name for `id` — "" when the listing does not
## know the id. The OBJ_DATA-failure fallback's name source: a spacecraft's
## envelope is a mission narrative (no `Target body name:` header, no radius
## lines), but the MB listing row is authoritative for id↔name.
func _listing_name(id: int) -> String:
	for e in _mb_entries:
		var d: Dictionary = e
		if int(d["id"]) == id:
			return String(d.get("name", ""))
	return ""

## The scene's poll drain announces OBJ_DATA outcomes (D30 — poll, never
## signal). On success: add the body — or UPDATE it when the id is already
## rendered (fresh radius / tilt / spin). The meta carries no `kind` (the
## provider decides the layer) and no color: the name falls back to "ID %d"
## when Horizons reported none (short-form responses), and the color is the
## backend palette's external-body green. On failure: report — the id stays
## unrendered (or keeps its previous visuals). D87 exception: when OBJ_DATA
## reports nothing physical but the loaded listing knows the id, the body is
## ADDED from the listing's name anyway (radius nil -> the scene clamps to
## the minimum dot) — its mission window (VECTORS) is independent of
## OBJ_DATA, which is the whole point of adding a spacecraft.
## M11: every settle here is user-flow (the scene submits NO objdata at
## startup), so each ADD path records the id in _user_added — its window
## landing then focuses the camera (decision 4). The wording drops the old
## "request a mission window" step: in backend mode the window fetches
## automatically.
func _on_physical_data_settled(id: int, ok: bool, message: String, meta: Dictionary) -> void:
	if not ok:
		var listing_name: String = _listing_name(id)
		if listing_name != "" and not scene.has_body(id):
			var color: Color = Color(0.5, 0.9, 0.5, 1.0) # external-body palette (D3)
			var bp = scene.backend_provider()
			if bp != null:
				color = bp.color(id)
			var add_meta: Dictionary = {
				"name": listing_name,
				"radius_km": null, # nil-safe (D39): clamps to the minimum dot
				"color": {"r": color.r, "g": color.g, "b": color.b}, # D37 wire shape
			}
			if scene.add_body_from_meta(id, add_meta):
				_user_added[id] = true
				_status_label.text = "Added %s (id %d) from the Horizons listing — OBJ_DATA reported no physical data (mission-narrative envelope); its trajectory window fetches automatically." % [listing_name, id]
				return
		_status_label.text = "Physical data fetch failed for ID %d: %s" % [id, message]
		return
	var bp = scene.backend_provider()
	var name: String = String(meta.get("name", ""))
	if name == "":
		name = "ID %d" % id
	var color: Color = Color(0.5, 0.9, 0.5, 1.0) # external-body palette (D3)
	if bp != null:
		color = bp.color(id)
	var add_meta: Dictionary = {
		"name": name,
		"radius_km": meta.get("radius_km"), # nil-safe (D39): the scene clamps
		"color": {"r": color.r, "g": color.g, "b": color.b}, # D37 wire shape
		"axial_tilt_deg": meta.get("axial_tilt_deg"),
		"spin_period_hr": meta.get("spin_period_hr"),
	}
	if scene.update_body_from_meta(id, add_meta):
		_user_added[id] = true # already rendered: the settle confirms the user flow
		_status_label.text = "Physical data updated for ID %d (%s)." % [id, name]
		# M11: the drain's rename pass (_set_body_name) may have changed the
		# display name just before this signal — rebuild so the scene list's
		# item carries it.
		_refresh_scene_list()
	elif scene.add_body_from_meta(id, add_meta):
		_user_added[id] = true
		var radius_km: Variant = meta.get("radius_km")
		if radius_km != null:
			_status_label.text = "Added %s (id %d) — radius %.0f km from OBJ_DATA; trajectory window fetching in the background." % [name, id, float(radius_km)]
		else:
			_status_label.text = "Added %s (id %d) from OBJ_DATA (no radius reported); trajectory window fetching in the background." % [name, id]