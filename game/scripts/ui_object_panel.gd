extends CanvasLayer
class_name UiObjectPanel
## M8 object-management HUD (docs/architecture.md §5 "UI"; milestone M8): a
## CanvasLayer companion to ui_time_panel.gd / ui_camera_panel.gd (same
## pattern — the scene is injected as an untyped var BEFORE add_child; the
## harness reaches the widgets through the `_`-prefixed members). Sections:
##
##   - layer toggles    planets / moons / spacecraft CheckBoxes (all default
##                      ON — the M5/M7 visual baseline; §7 "planets
##                      default-on; moons; spacecraft"). Hiding a layer hides
##                      its bodies, labels AND orbit lines (scene
##                      set_layer_visible).
##   - catalog browser  search LineEdit + ItemList built from the scene
##                      provider's catalog_view(); clicking an item focuses
##                      the camera on that body (scene.focus_body).
##   - add by ID        LineEdit + Add button. Validation goes through the
##                      backend session's meta(id) `found` flag — this is the
##                      §7 "backend-validated" check that catches the 400-is-
##                      an-asteroid trap (and Moon-is-301, not 400). The
##                      backend session is created LAZILY here (D49/D64:
##                      SolvisBackend.new() spawns the Horizons worker, so
##                      the scene never constructs it implicitly). With the
##                      extension absent the panel reports "backend
##                      unavailable" instead of crashing. M10: a
##                      catalog-EXTERNAL id (found:false) now kicks off an
##                      async OBJ_DATA physical-data fetch (scene tracks +
##                      polls, D30) and the body is added/updated from the
##                      fetched metadata via physical_data_settled.
##   - mission window   start-JD + days LineEdits + step OptionButton
##                      ("1d"/"1h"/"10m" — the backend StepPolicy ladder) +
##                      Fetch button. Submits a non-blocking request_window
##                      through the scene (which tracks + polls it every
##                      frame, D30) and listens for `mission_finished`: on
##                      success the camera focuses the new body, whose state
##                      then interpolates from the cached window (Rust-side,
##                      D58 — GDScript never interpolates). M9 (D76/D77):
##                      an indeterminate ProgressBar follows `fetch_progress`
##                      while jobs are in flight; the settle handler marks
##                      offline disk-cache serves (`source == "disk"`) and
##                      reports cached-window fallback when a fetch fails.
##
## Sync discipline (D56): the checkboxes are the source of truth (user click
## -> handler -> scene); nothing writes back into them, so no
## set_pressed_no_signal() needed here. The catalog list is rebuilt on search
## changes (clear + re-add) — no feedback loop either.

## Set by the owner (SolarSystem3D) BEFORE add_child — _ready() builds against it.
var scene # untyped: dynamic dispatch (SolarSystem3D instance)

## Default anchored-rect height of the panel (the original layout's 380px).
## Long wrapped status content lifts the top edge past this — see _process().
const PANEL_MIN_HEIGHT := 380.0

var _root: VBoxContainer
var _planets_check: CheckBox
var _moons_check: CheckBox
var _spacecraft_check: CheckBox
var _search_edit: LineEdit
var _catalog_list: ItemList
var _catalog_info: Label
var _id_edit: LineEdit
var _add_button: Button
var _start_edit: LineEdit
var _days_edit: LineEdit
var _step_button: OptionButton
var _fetch_button: Button
var _status_label: Label
var _progress_bar: ProgressBar # M9 (D77): indeterminate while jobs are in flight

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
	_populate_catalog("")
	_status_label.text = "Pick layers, browse the catalog, or add a body by Horizons ID."
	# Fetch outcomes arrive as scene signals (poll-driven, D30 — no worker
	# signals exist: the backend's Gd<T> is !Send). M9: fetch_progress drives
	# the indeterminate progress bar; mission_finished carries the window's
	# `source` so a disk-cache serve is distinguishable from a live fetch.
	# M10: physical_data_settled carries OBJ_DATA outcomes (the add-by-ID
	# path for catalog-external ids).
	scene.mission_finished.connect(_on_mission_finished)
	scene.fetch_progress.connect(_on_fetch_progress)
	scene.physical_data_settled.connect(_on_physical_data_settled)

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

	# --- catalog browser -----------------------------------------------------
	_search_edit = LineEdit.new()
	_search_edit.name = "SearchEdit"
	_search_edit.placeholder_text = "Filter catalog (name or id)…"
	_search_edit.text_changed.connect(_on_search_changed)
	_root.add_child(_search_edit)

	_catalog_list = ItemList.new()
	_catalog_list.name = "CatalogList"
	_catalog_list.custom_minimum_size = Vector2(240.0, 130.0)
	_catalog_list.item_selected.connect(_on_catalog_selected)
	_root.add_child(_catalog_list)

	_catalog_info = Label.new()
	_catalog_info.name = "CatalogInfo"
	_catalog_info.text = "Click an entry to focus the camera on it."
	# Same overflow guard as StatusLabel: this label's text is ~307px wide, which
	# (as a bare Label with no width bound) stretched the whole bottom-right
	# column past the viewport edge. Autowrap + a 280px maximum width keep it
	# inside the ~285px panel (probe-verified: probes/panel_layout_probe.gd).
	_catalog_info.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_catalog_info.custom_maximum_size = Vector2(280.0, -1.0)
	_root.add_child(_catalog_info)

	# --- add by ID -----------------------------------------------------------
	var add_row := HBoxContainer.new()
	add_row.name = "AddRow"
	_root.add_child(add_row)

	_id_edit = LineEdit.new()
	_id_edit.name = "IdEdit"
	_id_edit.placeholder_text = "Horizons ID (e.g. 301 = Moon)"
	add_row.add_child(_id_edit)

	_add_button = Button.new()
	_add_button.name = "AddButton"
	_add_button.text = "Add"
	_add_button.pressed.connect(_on_add_pressed)
	add_row.add_child(_add_button)

	# --- mission window ------------------------------------------------------
	var window_row := HBoxContainer.new()
	window_row.name = "WindowRow"
	_root.add_child(window_row)

	_start_edit = LineEdit.new()
	_start_edit.name = "StartEdit"
	_start_edit.placeholder_text = "Start JD (blank = now)"
	window_row.add_child(_start_edit)

	_days_edit = LineEdit.new()
	_days_edit.name = "DaysEdit"
	_days_edit.placeholder_text = "Days (blank = 7)"
	window_row.add_child(_days_edit)

	# Step presets: the backend StepPolicy ladder strings (D30). OptionButton
	# `selected` starts at -1 — pin item 0 ("1d") so item_text() is always safe.
	# (4.8 docs: the accessor is the `selected` PROPERTY — there is no
	# get_selected_index() method; probe-recorded.)
	_step_button = OptionButton.new()
	_step_button.name = "StepButton"
	_step_button.add_item("1d")
	_step_button.add_item("1h")
	_step_button.add_item("10m")
	_step_button.selected = 0
	window_row.add_child(_step_button)

	_fetch_button = Button.new()
	_fetch_button.name = "FetchButton"
	_fetch_button.text = "Fetch"
	_fetch_button.pressed.connect(_on_fetch_pressed)
	window_row.add_child(_fetch_button)

	# M9 progress indicator (D77): the worker reports settle/fail only — no
	# partial progress crosses the thread boundary (D30) — so the bar is
	# INDETERMINATE (an animated sweep; a determinate fill would be a lie).
	# Hidden unless mission-window jobs are in flight; the scene's
	# fetch_progress signal drives visibility. Sits directly under the
	# mission-window row, above the status readout.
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

func _on_moons_toggled(on: bool) -> void:
	scene.set_layer_visible("moons", on)

func _on_spacecraft_toggled(on: bool) -> void:
	scene.set_layer_visible("spacecraft", on)

# --- catalog browser -------------------------------------------------------------

func _on_search_changed(text: String) -> void:
	# Uses the SIGNAL ARGUMENT, not _search_edit.text: in this build
	# text_changed does NOT fire on programmatic text sets (probe,
	# 2026-12-29 — unlike Range.value_changed/Button.toggled, which DO
	# fire; D56 quirk class). On user input the argument IS the widget
	# text, so behaviour is identical; taking it as a parameter also lets
	# harnesses drive this path directly via call().
	_populate_catalog(text.strip_edges())

func _populate_catalog(filter: String) -> void:
	_catalog_list.clear()
	var entries: Array = scene.catalog_entries()
	var needle := filter.to_lower()
	for e in entries:
		var d: Dictionary = e
		var name := String(d["name"])
		var id := int(d["id"])
		if needle != "" and not name.to_lower().contains(needle) and not str(id).contains(needle):
			continue
		_catalog_list.add_item("%s — %s" % [name, String(d["kind"])])
		# Metadata rides along: the selection handler needs the id.
		_catalog_list.set_item_metadata(_catalog_list.item_count - 1, id)

func _on_catalog_selected(index: int) -> void:
	var id: int = int(_catalog_list.get_item_metadata(index))
	scene.focus_body(id)
	_catalog_info.text = "Focused %s (id %d)." % [_display_name(id), id]

func _display_name(id: int) -> String:
	for e in scene.catalog_entries():
		var d: Dictionary = e
		if int(d["id"]) == id:
			return String(d["name"])
	return "ID %d" % id

# --- add by ID -------------------------------------------------------------------

func _on_add_pressed() -> void:
	var text := _id_edit.text.strip_edges()
	if text == "":
		_status_label.text = "Enter a Horizons ID first."
		return
	if not text.is_valid_int(): # String.is_valid_int (4.8 docs)
		_status_label.text = "ID must be an integer (got '%s')." % text
		return
	var id := int(text)
	# Lazy backend session (D49/D64): null when the extension is not
	# registered — report, never crash.
	var bp = scene.ensure_backend_provider()
	if bp == null:
		_status_label.text = "Backend unavailable — add-by-ID needs the SolvisBackend extension (mock-first, D49)."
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
	_status_label.text = "Added %s (id %d, %s) — request a mission window to animate it." % [String(m["name"]), id, String(m["kind"])]

# --- mission window ----------------------------------------------------------------

func _on_fetch_pressed() -> void:
	var text := _id_edit.text.strip_edges()
	if text == "" or not text.is_valid_int():
		_status_label.text = "Enter a valid Horizons ID first."
		return
	var id := int(text)
	if not scene.has_body(id):
		_status_label.text = "Add ID %d before fetching its mission window." % id
		return
	# Explicit annotations: `:=` cannot infer through the untyped scene's
	# Variant returns in this build (recorded quirk).
	var t0: float = scene.sim_jd()
	var start_text := _start_edit.text.strip_edges()
	if start_text != "":
		if not start_text.is_valid_float():
			_status_label.text = "Start must be a Julian Date (number)."
			return
		t0 = float(start_text)
	var days := 7.0
	var days_text := _days_edit.text.strip_edges()
	if days_text != "":
		if not days_text.is_valid_float() or float(days_text) <= 0.0:
			_status_label.text = "Days must be a positive number."
			return
		days = float(days_text)
	var step: String = _step_button.get_item_text(_step_button.selected)
	var n: int = scene.request_mission_window(id, t0, t0 + days, step)
	if n == 0:
		_status_label.text = "Fetch not submitted — the backend worker is not running."
		return
	_status_label.text = "Window requested for ID %d: JD %.1f + %.1f d @ %s — waiting for the worker…" % [id, t0, days, step]

## M9 (D77): the scene announces every change to the in-flight job count;
## the indeterminate bar shows while jobs are pending and hides when the
## queue drains. The status line names the count while anything is flying.
func _on_fetch_progress(pending: int) -> void:
	_progress_bar.visible = pending > 0
	if pending > 0:
		_status_label.text = "%d mission-window fetch(es) in flight — waiting for the worker…" % pending

func _on_mission_finished(id: int, ok: bool, message: String, source: String) -> void:
	if ok:
		# The window is cached in the backend session — state_at() now serves
		# interpolated states (D58); land the camera on the new body. M9 (D76):
		# a "disk" source means the serve came from a previous session's cache
		# (offline-safe) — say so instead of implying a live fetch.
		scene.focus_body(id)
		if source == "disk":
			_status_label.text = "Window ready for ID %d — camera following (served from the offline disk cache)." % id
		elif message != "":
			_status_label.text = "Window ready for ID %d — camera following (%s)." % [id, message]
		else:
			_status_label.text = "Window ready for ID %d — camera following." % id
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

## The scene's poll drain announces OBJ_DATA outcomes (D30 — poll, never
## signal). On success: add the body — or UPDATE it when the id is already
## rendered (fresh radius / tilt / spin). The meta carries no `kind` (the
## provider decides the layer) and no color: the name falls back to "ID %d"
## when Horizons reported none (short-form responses), and the color is the
## backend palette's external-body green. On failure: report — the id stays
## unrendered (or keeps its previous visuals).
func _on_physical_data_settled(id: int, ok: bool, message: String, meta: Dictionary) -> void:
	if not ok:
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
		_status_label.text = "Physical data updated for ID %d (%s)." % [id, name]
	elif scene.add_body_from_meta(id, add_meta):
		var radius_km: Variant = meta.get("radius_km")
		if radius_km != null:
			_status_label.text = "Added %s (id %d) — radius %.0f km from OBJ_DATA; request a mission window to animate it." % [name, id, float(radius_km)]
		else:
			_status_label.text = "Added %s (id %d) from OBJ_DATA (no radius reported); request a mission window to animate it." % [name, id]