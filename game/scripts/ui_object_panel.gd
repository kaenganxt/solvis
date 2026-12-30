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
##                      The backend session is created LAZILY on SELECTION
##                      (D49/D64: SolvisBackend.new() spawns the Horizons
##                      worker, so the scene never constructs it implicitly —
##                      typing never does). With the extension absent the
##                      panel reports "backend unavailable" instead of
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
##                      OBJ_DATA. The mission-window row resolves THIS
##                      field's text (bare integer = id — negatives
##                      included, every spacecraft id is one; else a unique
##                      name/id match), so Fetch keeps working off the same
##                      input.
##                      D85/D86: a query that misses the local catalog and is
##                      not a bare ID opts in to the backend right here —
##                      ensure_backend_provider() (idempotent, user-action
##                      only, never at startup; D65 holds) — and warms the
##                      full Horizons MB listing (the authoritative id↔name
##                      table, ~827 bodies): a synchronous disk-cache read
##                      first (offline, instant — the listing is near-static),
##                      else an async worker job whose settle arrives as
##                      horizons_catalog_settled. The loaded listing
##                      supersedes the local catalog as the search source
##                      (and feeds _resolve_target). Local hits and bare IDs
##                      stay mock-first — no session, no request.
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
## set_pressed_no_signal() needed here. The catalog list AND the add-results
## list are rebuilt on search changes (clear + re-add) — no feedback loops.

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
var _add_search: LineEdit # D84: live search replaces the by-id LineEdit
var _add_results: ItemList # matches while typing; hidden while idle (no min-size cost)
var _start_edit: LineEdit
var _days_edit: LineEdit
var _step_button: OptionButton
var _fetch_button: Button
var _status_label: Label
var _progress_bar: ProgressBar # M9 (D77): indeterminate while jobs are in flight
var _mb_entries: Array = [] # D85: the loaded full Horizons listing — empty until the warm-up lands it (sync disk read or async settle); once set it SUPERSEDES the local catalog as the search & add source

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
	_status_label.text = "Pick layers, browse the catalog, or search for a body to add."
	# Fetch outcomes arrive as scene signals (poll-driven, D30 — no worker
	# signals exist: the backend's Gd<T> is !Send). M9: fetch_progress drives
	# the indeterminate progress bar; mission_finished carries the window's
	# `source` so a disk-cache serve is distinguishable from a live fetch.
	# M10: physical_data_settled carries OBJ_DATA outcomes (the search & add
	# path for catalog-external ids). D85: horizons_catalog_settled carries
	# the full-MB-listing outcome (the search-as-you-type warm-up).
	scene.mission_finished.connect(_on_mission_finished)
	scene.fetch_progress.connect(_on_fetch_progress)
	scene.physical_data_settled.connect(_on_physical_data_settled)
	scene.horizons_catalog_settled.connect(_on_horizons_catalog_settled)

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

	# --- search & add ---------------------------------------------------------
	# D84: the old "add by ID" row (Horizons-ID LineEdit + Add button, lookup
	# on press) is a live search now — results appear while typing (the
	# catalog browser's filter pattern, D67) and selecting a result runs the
	# add flow. The mission-window Fetch resolves this same field (bare
	# integer = id; else a unique name/id match), so one input feeds both
	# rows and no separate ID widget is needed.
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
## opts in to the backend right here (ensure_backend_provider — idempotent,
## this user action only, never at startup; D65 holds). First a synchronous
## disk-cache read: the listing is near-static, so a previous session's
## cache serves instantly and offline — the CURRENT query is then re-scored
## against it. A cold cache submits the async worker job (the scene tracks +
## polls it, D30); the settle handler re-populates when the listing lands.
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
		# D86: a query the local catalog cannot answer opts in to the
		# backend right here — ensure() is idempotent and guarded (D57/D65:
		# it only ever runs on this user action, never at startup), and
		# answers null without the extension (the search then stays local,
		# silently).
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
		if _add_search != null:
			_populate_add_results(_add_search.text.strip_edges())
	else:
		_status_label.text = "Full-catalog search unavailable: %s — search stays on the local catalog." % message

func _on_add_result_selected(index: int) -> void:
	var id: int = int(_add_results.get_item_metadata(index))
	_add_body(id)

## The add flow, carried over from the old by-id handler (D84): identical
## semantics — lazy backend session, meta() validation, and the OBJ_DATA
## fallback for catalog-EXTERNAL ids (only the status wording changed).
func _add_body(id: int) -> void:
	# Lazy backend session (D49/D64): null when the extension is not
	# registered — report, never crash.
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

# --- mission window ----------------------------------------------------------------

func _on_fetch_pressed() -> void:
	# D84: the mission-window row resolves the SEARCH field (the by-id
	# LineEdit is gone): bare integer = the Horizons id itself; otherwise a
	# unique catalog name/id match. D87: the resolve result carries a `found`
	# flag — the old -1-sentinel `id < 0` check conflated "unresolved" with
	# every negative spacecraft id, so Fetch refused MMX (-239) and Voyager
	# (-31) as "invalid". Unresolved text is reported by WHY now (empty /
	# no-match vs. ambiguous).
	var text := _add_search.text.strip_edges()
	var r: Dictionary = _resolve_target(text)
	var id: int = int(r["id"])
	if not bool(r["found"]):
		if int(r["hits"]) == 0:
			_status_label.text = "Enter a valid Horizons ID or body name first."
		else:
			_status_label.text = "Body name '%s' matches %d entries — use the Horizons ID instead." % [text, int(r["hits"])]
		return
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
func _on_physical_data_settled(id: int, ok: bool, message: String, meta: Dictionary) -> void:
	if not ok:
		var listing_name := _listing_name(id)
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
				_status_label.text = "Added %s (id %d) from the Horizons listing — OBJ_DATA reported no physical data (mission-narrative envelope); request a mission window to animate it." % [listing_name, id]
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
		_status_label.text = "Physical data updated for ID %d (%s)." % [id, name]
	elif scene.add_body_from_meta(id, add_meta):
		var radius_km: Variant = meta.get("radius_km")
		if radius_km != null:
			_status_label.text = "Added %s (id %d) — radius %.0f km from OBJ_DATA; request a mission window to animate it." % [name, id, float(radius_km)]
		else:
			_status_label.text = "Added %s (id %d) from OBJ_DATA (no radius reported); request a mission window to animate it." % [name, id]