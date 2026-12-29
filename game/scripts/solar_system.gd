extends Node3D
class_name SolarSystem3D
## M5 rendering pipeline: camera-relative bodies, sun/lighting, size
## exaggeration, orbit lines and labels — driven by mock/static ephemeris data
## (PLAN.md §8, "verified with mock/static data first"). M7 adds the camera
## rig (CameraRig.tscn): follow/free modes, spring smoothing, animated focus
## transitions — the rig drives camera motion and this scene re-anchors
## geometry on every `camera_moved` announcement.
##
## Coordinate scheme (PLAN.md §4 + camera-relative anchor decision):
##   - All physics (Julian Date, state vectors, orbit shapes) is computed in
##     f64 in kilometres. Nothing large is ever stored in a float32 transform.
##   - `UniverseRoot` is a Node3D whose `global_position` tracks the camera
##     position (f64 km → f32 units). Body nodes are its children with local
##     position = (P_body − P_cam) computed in f64, then stored f32 — the
##     magnitude stays small, so float32 keeps full precision where it matters.
##   - Orbit lines are baked camera-relatively once (orbit_point − P_cam at
##     bake time) and TRANSLATED by −Δ on camera moves (M7: the spring moves
##     the camera every frame; re-sampling 257 Kepler points per line per
##     frame is wasted work). The residual error is bounded by the f32
##     truncation of the camera position (~|C|·1.2e-7 units) — documented,
##     decorative, acceptable (same bound D47 already assigns this geometry).
##
## Distances use KM_PER_UNIT (1 unit = 100 000 km) to keep solar-system ranges
## in a float32-friendly few-hundred-to-tens-of-thousands of units; body radii
## are multiplied by SIZE_EXAGGERATION and clamped between MIN_RADIUS_UNITS
## and MAX_RADIUS_UNITS so small bodies stay visible and the Sun stays sane.
##
## M8 (object management): ALL ephemeris/catalog data access goes through the
## injectable *ephemeris provider* (PLAN.md §11 interface, formalised here):
## mock_ephemeris_provider.gd by default (D49 — deterministic, offline, no
## worker), backend_ephemeris_provider.gd when the panel's add-by-ID flow
## opts in (runtime-loaded, never auto-selected: SolvisBackend.new() spawns
## the Horizons worker — see D64). The scene adds the M8 HUD (layer toggles,
## catalog browser, add-by-ID + mission-window lazy fetch) as a third
## CanvasLayer panel, and exposes set_layer_visible()/add_body()/sim_jd()
## for it.

## Mock ephemeris is reached via preload (not a `class_name` reference) so this
## script — and the scene that hosts it — resolves headlessly without depending
## on the editor's global-script-class cache (which is empty until an import
## pass runs). Static constants/functions on the preloaded script work the same.
## M8: the scene no longer calls Mock for DATA — the provider owns that; the
## preload survives for the J2000 epoch constant alone.
const Mock := preload("res://scripts/mock_ephemeris.gd")
const MockEphemerisProviderScript := preload("res://scripts/mock_ephemeris_provider.gd")
## Backend provider: NEVER preloaded (its bare `SolvisBackend` global does not
## resolve without the extension — D57/D64). Path only; runtime `load()` behind
## a ClassDB.class_exists guard, on first user opt-in.
const BackendProviderPath := "res://scripts/backend_ephemeris_provider.gd"
const UiObjectPanelScript := preload("res://scripts/ui_object_panel.gd")

## M8: emitted when a mission-window fetch job settles (panel updates its
## status readout and focuses the camera on the body when ok). M9: `source`
## carries where a ready window came from ("map" dedupe / "disk" offline
## cache serve / "fetch" live; "" on failure — D76) so the panel can tell a
## cache serve from a live one.
signal mission_finished(id: int, ok: bool, message: String, source: String)

## M9 (D77): emitted whenever the in-flight mission-window job count changes
## (submit + every drain). The object panel's progress indicator follows it.
signal fetch_progress(pending: int)

## M6 time system: the sim clock + its HUD panel are preloaded the same way —
## the global-script-class cache is empty until an editor import pass runs, so
## cross-script references must resolve through preloads (see Mock above).
const TimeControllerScript := preload("res://scripts/time_controller.gd")
const UiTimePanelScript := preload("res://scripts/ui_time_panel.gd")

## M7 camera rig: the rig scene (CameraRig.tscn: rig script + follow/free
## cameras) and the camera HUD panel. The rig is the single driver of camera
## motion now — this scene only re-anchors geometry when the rig announces a
## move via `camera_moved` (see _on_camera_moved).
const CameraRigScene := preload("res://scenes/CameraRig.tscn")
const UiCameraPanelScript := preload("res://scripts/ui_camera_panel.gd")

const KM_PER_UNIT := 100000.0
## Size exaggeration — revised 20 -> 50 after the rendering smoke test showed
## planets sub-pixel at system-view distances (PLAN.md §8 "Rendering smoke
## test", §11 follow-ups; D48 revision). 50 puts Earth ~2-3 px in the default
## framing and ~78 px in an Earth close-up. The ceiling is the Moon: its
## geocentric orbit LINE has radius ~3.84 units, so Earth's rendered radius
## (3.19 at EXAG 50) must stay comfortably inside it or the Moon's orbit stops
## reading as an orbit around Earth.
const SIZE_EXAGGERATION := 50.0
const MIN_RADIUS_UNITS := 0.5
## Upper clamp — without it the Sun (6.96 units real) renders 348 units at
## EXAG 50, dwarfing Mercury's orbit. 100 units keeps the Sun a dominant but
## sane glowing disc (~118 px tall in the default framing).
const MAX_RADIUS_UNITS := 100.0

## Focus landing distance: focusing a body lands the camera at
## radius × FOCUS_RADIUS_FACTOR, floored at FOCUS_MIN_DISTANCE — big bodies
## (the Sun: 100 u → 400 u) get room, tiny ones (Moon: 0.87 u) still get a
## sane standoff instead of the camera landing INSIDE the sphere (the old
## distance-0 focus). 1 u = 100 000 km.
const FOCUS_RADIUS_FACTOR := 4.0
const FOCUS_MIN_DISTANCE := 20.0

## Label text: font_size × pixel_size = text height in world units. The
## pixel size SCALES with the body radius (LABEL_SIZE_PER_RADIUS) with a
## floor (LABEL_MIN_PIXEL_SIZE → 0.64 u): a fixed 0.64 u made the names of
## the big planets (Sun 100 u, Jupiter ~35 u) barely readable. Standoff
## above the sphere = max(LABEL_STANDOFF, text height), so the billboarded
## name never overlaps the sphere it labels.
const LABEL_FONT_SIZE := 32
const LABEL_MIN_PIXEL_SIZE := 0.02
const LABEL_SIZE_PER_RADIUS := 0.008
const LABEL_STANDOFF := 2.0

## Orbit line sampling: one full revolution of each body's (mock) orbit, closed
## so the last vertex equals the first (LINE_STRIP seam).
const ORBIT_SAMPLES := 256

## Rendered body record: id → { node, label, orbit, radius_units, layer }.
var _bodies := {}
var _universe_root: Node3D
var _orbit_meshes := {} # id -> ImmediateMesh (baked camera-relative; see below)
var _orbit_nodes := {} # id -> MeshInstance3D (translated, not rebuilt, on camera moves)
var _camera_units := Vector3.ZERO # last camera position we rendered against
var _jd := Mock.J2000
var _built := false # _ready() guard: building must be idempotent
## M6 time system: JD sim clock (paused at J2000 by default) + HUD panel.
## Untyped — the harnesses reach them dynamically, same as everything else here.
var _time_controller # TimeController instance
var _time_ui # UiTimePanel instance
## M7 camera rig + HUD panel (same untyped convention as the M6 pair).
var _camera_rig # CameraRig instance (owns the Camera + FreeCamera nodes)
var _camera_ui # UiCameraPanel instance
## M8 object management: ephemeris provider (injected or mock by default —
## D64: the backend provider is never auto-selected, it spawns the worker),
## per-layer visibility, static states for catalog-external bodies, the
## lazily-created backend session, and the object HUD panel.
var _provider # ephemeris provider (mock_ephemeris_provider.gd by default)
var _layer_visible := {"planets": true, "moons": true, "spacecraft": true}
var _backend_provider # backend_ephemeris_provider.gd session — null until first opt-in (D49/D64)
var _pending_fetches := [] # ids with an in-flight mission-window job (M8 lazy fetch; polled in _process)
var _object_ui # UiObjectPanel instance

func _init(provider = null) -> void:
	if provider != null:
		_provider = provider
	else:
		# Default: the mock provider — deterministic and offline (D49). The
		# backend provider is opt-in via the panel's add-by-ID flow (D64):
		# constructing SolvisBackend spawns the Horizons worker, so a scene
		# built in a harness must never trigger it implicitly.
		_provider = MockEphemerisProviderScript.new()

func _ready() -> void:
	if _built:
		return
	_built = true
	_build()
	# Default view: J2000, camera pulled back to frame the inner system.
	# Framing tuned so the Sun's 100-unit disc sits fully inside the 60 deg
	# vertical FOV (centre ~25 deg off-axis) while Earth/Venus/inner orbits
	# stay in frame too (Earth ~27 deg off-axis); planets read as a few pixels'
	# coloured dots here — labels become readable in close-up/focus mode (M7).
	set_time_jd(Mock.J2000)
	_set_camera_position_units(Vector3(0.0, 600.0, 1290.0))
	_refresh_positions()
	## M6: time system. The controller is constructed PAUSED at J2000 and its
	## `time_changed` signal is wired straight into `set_time_jd()` — the scene
	## never learns how the instant was produced (scrub / speed / wall clock).
	## Paused-by-default keeps the opening view (and the harnesses) frame-stable.
	_time_controller = TimeControllerScript.new()
	_time_controller.name = "TimeController"
	add_child(_time_controller)
	_time_controller.time_changed.connect(set_time_jd)
	_time_ui = UiTimePanelScript.new()
	_time_ui.name = "TimeUI"
	_time_ui.controller = _time_controller
	add_child(_time_ui) # CanvasLayer: draws above the 3D scene regardless of order
	## M7: camera HUD (mode toggle + follow-distance slider + target readout),
	## driven by the rig through mode_changed/follow_changed signals.
	_camera_ui = UiCameraPanelScript.new()
	_camera_ui.name = "CameraUI"
	_camera_ui.rig = _camera_rig
	add_child(_camera_ui)
	## M8: object-management HUD (layer toggles, catalog browser, add-by-ID +
	## mission-window lazy fetch), driven against this scene (injected untyped
	## before add_child — the M6/M7 panel pattern).
	_object_ui = UiObjectPanelScript.new()
	_object_ui.name = "ObjectUI"
	_object_ui.scene = self
	add_child(_object_ui)

func _build() -> void:
	# Root anchor that will track the camera.
	_universe_root = Node3D.new()
	_universe_root.name = "UniverseRoot"
	add_child(_universe_root)

	# Camera rig (M7): CameraRig.tscn brings the rig script + both cameras
	# (follow "Camera", current; "FreeCamera"). The rig drives camera motion
	# and announces moves via `camera_moved`; this scene re-anchors the
	# camera-relative scheme in response. The rig pulls body positions through
	# an injected provider (this scene's _state_units), so it never learns
	# about ephemeris or the sim clock.
	var rig = CameraRigScene.instantiate() # untyped: dynamic, like the M6 nodes
	rig.name = "CameraRig"
	add_child(rig)
	_camera_rig = rig
	_camera_rig.bind_body_provider(Callable(self, "_state_units"))
	_camera_rig.camera_moved.connect(_on_camera_moved)

	# Sun light: an omni light at the origin, kept as the semantic anchor for
	# "the Sun emits light" (and asserted by the m5 harness). NOTE: in this
	# build it does not actually illuminate shaded materials — probe-verified
	# (see light_probe.gd findings, recorded in _add_body) — which is why the
	# planets render UNSHADED albedo colours rather than being lit.
	var sun_light := OmniLight3D.new()
	sun_light.name = "SunLight"
	sun_light.light_energy = 2.0
	sun_light.omni_range = 0.0 # 0 => unbounded (this build keeps the value)
	sun_light.omni_attenuation = 0.0
	add_child(sun_light) # world-space at the origin (the Sun)

	# Background: this build's default viewport clear is grey (rgb 0.302,
	# probe-verified), which reads wrong for space. A WorldEnvironment whose
	# Environment uses background_mode BG_COLOR (enum value 1 in THIS build's
	# Environment enum — upstream Godot orders the modes differently, and
	# BG_CLEAR_COLOR(0) ignores background_color here; probe-verified) with a
	# black background_color clears the viewport to black.
	var env := Environment.new()
	env.background_mode = 1 # BG_COLOR in this build's enum (probe-verified)
	env.background_color = Color(0.0, 0.0, 0.0, 1.0)
	var world_env := WorldEnvironment.new()
	world_env.name = "WorldEnvironment"
	world_env.environment = env
	add_child(world_env)

	# Bodies in deterministic catalog order (M8: the order comes from the
	# provider, not from a hardcoded catalog — mock and backend both sort).
	for id in _provider.catalog_ids():
		_add_body(id)

	# Orbit lines for every body that has a closed orbit.
	for id in _provider.catalog_ids():
		if _provider.has_orbit_line(id):
			_add_orbit_line(id)

	# Labels aim along screen-up for the opening camera framing (D73).
	_place_labels()

## Build one body: sphere mesh + material + a billboarded label, parented under
## the universe root. Position is filled in by _refresh_positions().
##
## `meta` (M8, default empty): catalog-external bodies (add-by-ID) arrive with
## their metadata from the backend session — {name, kind, radius_km, color:
## {r,g,b}} — instead of the scene provider's catalog. With a meta supplied,
## every visual field comes from it; otherwise from the provider. The body's
## layer is recorded in _bodies (kind-mapped from meta, else provider.layer_of)
## so the layer toggles apply to it too, and the CURRENT layer visibility is
## applied at build time (adding to a hidden layer keeps it hidden).
func _add_body(id: int, meta: Dictionary = {}) -> void:
	var mesh := SphereMesh.new()
	var r := _radius_units(id, meta)
	mesh.radius = r
	mesh.height = r * 2.0
	mesh.radial_segments = 32
	mesh.rings = 16

	var mat := StandardMaterial3D.new()
	mat.albedo_color = _body_color(id, meta)
	# Shading: in THIS Godot build the shaded-material path receives no light
	# contribution at all — probe-verified (game/scripts/light_probe.gd, one-off):
	# a white per-pixel sphere stays black under every OmniLight3D energy /
	# omni_range / omni_attenuation / position combination, while UNSHADED and
	# emission render fine. Planets therefore show their palette colour as
	# UNSHADED albedo (same trick the orbit lines use) instead of relying on
	# SunLight. If a future build lights shaded materials properly, dropping
	# this line restores per-pixel shading.
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	# The Sun additionally emits, for its bright glowing disc.
	if _is_star(id, meta):
		mat.emission_enabled = true
		mat.emission = _body_color(id, meta)
		mat.emission_energy_multiplier = 1.0

	var node := MeshInstance3D.new()
	node.name = _body_name(id, meta)
	node.mesh = mesh
	node.material_override = mat
	_universe_root.add_child(node)

	# Label: billboarded text floating above the body ALONG SCREEN UP of the
	# active camera (see _place_labels), sized with the body (D73): a fixed
	# 0.64-u text was barely readable on the big planets (Sun 100 u, Jupiter
	# ~35 u). no_depth_test keeps it visible from every angle (billboard +
	# depth test used to clip labels inside their own sphere).
	var label := Label3D.new()
	label.name = "Label"
	label.text = _body_name(id, meta)
	# Text height = font_size × pixel_size, scaled with the body radius
	# (floor 0.64 u): height = 32 × max(0.02, 0.008 × r) = max(0.64, 0.256 × r).
	var label_px := maxf(LABEL_MIN_PIXEL_SIZE, float(r) * LABEL_SIZE_PER_RADIUS)
	label.font_size = LABEL_FONT_SIZE
	label.pixel_size = label_px
	var text_h := float(label.font_size) * label_px
	# Billboard on. This build's Label3D billboard enum is
	# 0=Disabled, 1=Enabled, 2=Y-Billboard (probe-verified; no named
	# constants exist for it, so use the literal).
	label.billboard = 1
	label.outline_size = 8
	label.no_depth_test = true
	# Standoff above the body: radius + max(gap, text height). The DIRECTION
	# of the offset is screen-up, not a fixed axis (see _place_labels): the
	# ecliptic normal (+Z) reads "up" only in views aimed with ECLIPTIC_UP
	# (follow views), while the steep opening framing projects it screen-
	# DOWN — labels used to sink into the sphere's bottom edge there.
	var off := r + maxf(LABEL_STANDOFF, text_h)
	label.position = Vector3(0.0, 0.0, off) # provisional; _place_labels re-aims
	node.add_child(label)

	var layer := _layer_for(id, meta)
	_bodies[id] = {
		"node": node,
		"label": label,
		"radius_units": r,
		"label_off": off,
		"layer": layer,
	}
	# Layer toggles apply to bodies added at runtime too: honour the current
	# visibility state right away (all layers default ON — the M5/M7 visual
	# baseline is untouched unless the user toggles).
	if not bool(_layer_visible.get(layer, true)):
		node.visible = false
		label.visible = false

## Rendered radius in units: real km → units, × exaggeration, clamped between
## MIN_RADIUS_UNITS (spacecraft/tiny moons stay visible) and MAX_RADIUS_UNITS
## (the Sun must not dwarf the inner orbits). `meta` radius_km may be nil
## (Option<f64>, D39) — nil/absent reads as 0.0 and clamps to the minimum.
func _radius_units(id: int, meta: Dictionary = {}) -> float:
	var real := _meta_radius(id, meta) / KM_PER_UNIT
	return minf(maxf(real * SIZE_EXAGGERATION, MIN_RADIUS_UNITS), MAX_RADIUS_UNITS)

# --- M8 metadata accessors (meta dict first, provider second) ----------------

func _body_name(id: int, meta: Dictionary) -> String:
	if meta.has("name"):
		return String(meta["name"])
	return _provider.body_name(id)

func _body_color(id: int, meta: Dictionary) -> Color:
	if meta.has("color"):
		var c: Dictionary = meta["color"] # {r,g,b} dict (D37 wire shape)
		return Color(float(c["r"]), float(c["g"]), float(c["b"]), 1.0)
	return _provider.color(id)

func _meta_radius(id: int, meta: Dictionary) -> float:
	if meta.has("radius_km"):
		var v: Variant = meta["radius_km"]
		if v == null:
			return 0.0
		return float(v)
	return _provider.radius_km(id)

func _is_star(id: int, meta: Dictionary) -> bool:
	if meta.has("kind"):
		return String(meta["kind"]) == "star"
	return _provider.is_star(id)

## Layer of a body: mapped from a meta `kind` (the backend's snake_case kinds)
## when one is supplied; else the provider's own layer_of().
func _layer_for(id: int, meta: Dictionary) -> String:
	if meta.has("kind"):
		var kind := String(meta["kind"])
		if kind == "moon":
			return "moons"
		if kind == "spacecraft":
			return "spacecraft"
		return "planets" # star / planet / dwarf_planet / small_body
	return _provider.layer_of(id)

## Build a camera-relative orbit line for `id` as a closed LINE_STRIP.
func _add_orbit_line(id: int) -> void:
	var mesh := ImmediateMesh.new()
	_orbit_meshes[id] = mesh
	var node := MeshInstance3D.new()
	node.name = _provider.body_name(id) + "Orbit"
	node.mesh = mesh
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.albedo_color = Color(0.4, 0.4, 0.45, 0.6)
	node.material_override = mat
	_universe_root.add_child(node)
	_orbit_nodes[id] = node
	# Bake once against the current camera anchor. Camera MOVES translate the
	# node (see _shift_orbit_lines) instead of re-sampling; only geocentric
	# lines re-bake, and only when their parent moves (set_time_jd).
	_rebuild_orbit_line(id)

## (Re)build the orbit line mesh for `id` camera-relatively, in place, and
## reset the node's offset (the bake is always against the CURRENT camera).
##
## Frame choice (why the Moon's line is NOT a heliocentric epicycle): planets
## orbit the Sun, so their line is a heliocentric ellipse; the Moon orbits
## Earth, so its line is the geocentric ellipse translated by Earth's CURRENT
## position. Sampling the heliocentric Moon path over one lunar month would
## leave an open ~700-unit epicycle (Earth moves 27.3/365 of its orbit) — both
## visually wrong and impossible to close.
##
## Camera moves do NOT re-bake: _shift_orbit_lines translates the node by
## -delta instead (one vector op per line vs. 257 Kepler solves — the spring
## moves the camera every frame while following). The residual is the same
## f32-truncation class D47 already bounds for camera-relative geometry
## (decorative, acceptable); the node offset accumulates while the camera
## roams and is reset by the next geocentric re-bake.
##
## NOTE: this build's ImmediateMesh exposes `clear_surfaces()` (NOT `clear()`,
## probe-verified) — and re-running surface_begin/add_vertex/surface_end
## without it appends a second surface instead of replacing the first.
func _rebuild_orbit_line(id: int) -> void:
	var mesh: ImmediateMesh = _orbit_meshes[id]
	var node: MeshInstance3D = _orbit_nodes[id]
	mesh.clear_surfaces()
	node.position = Vector3.ZERO
	# One full orbital period of samples, closed (first == last).
	# Explicit annotations: _provider is untyped, so `:=` cannot infer through
	# its Variant returns in this build (recorded quirk).
	var pts: PackedVector3Array = _provider.orbit_line_points(id, ORBIT_SAMPLES + 1)
	# Geocentric orbits are centred on their parent, whose position depends on
	# the current instant — shift the closed ellipse by the parent's state.
	var anchor := Vector3.ZERO
	if _provider.is_geocentric(id):
		var parent_st: PackedFloat64Array = _provider.state_at(_provider.orbit_parent(id), _jd)
		anchor = Vector3(parent_st[0], parent_st[1], parent_st[2])
	mesh.surface_begin(Mesh.PRIMITIVE_LINE_STRIP)
	for p in pts:
		# Camera-relative: subtract the anchor so the curve sits near the camera.
		var rel := _to_units_vector(anchor + p) - _camera_units
		mesh.surface_add_vertex(rel)
	mesh.surface_end()

## f64 km Vector3 → f32 units Vector3.
func _to_units_vector(km: Vector3) -> Vector3:
	return Vector3(km.x / KM_PER_UNIT, km.y / KM_PER_UNIT, km.z / KM_PER_UNIT)

## Set the simulation instant (Julian Date). Recomputes every body position and
## refreshes the camera-relative transforms. Geocentric orbit lines (the Moon)
## are centred on their parent, so they must follow the parent to its new
## position; heliocentric orbits are the same ellipse at every instant and are
## NOT rebuilt here (only on camera moves).
func set_time_jd(jd: float) -> void:
	_jd = jd
	_refresh_positions()
	for id in _orbit_meshes:
		if _provider.is_geocentric(id):
			_rebuild_orbit_line(id)

## Place the camera at `pos_units` (universe-relative units). M7: camera motion
## belongs to the rig — this external-placement hook (opening framing, smoke
## test) parks the camera through it; the rig announces the move back via
## `camera_moved`, which re-anchors everything here (_on_camera_moved).
func _set_camera_position_units(pos_units: Vector3) -> void:
	_camera_rig.snap_camera_to(pos_units)

## The camera rig's re-anchor handler: fires on every camera move the rig
## announces. Orbit lines translate by -delta (baked once, D47 residual class);
## body locals are recomputed f64-relative; the universe root tracks the camera.
func _on_camera_moved(pos: Vector3) -> void:
	var delta := pos - _camera_units
	_camera_units = pos
	_universe_root.global_position = pos
	if delta != Vector3.ZERO:
		_shift_orbit_lines(delta)
	# Body local positions are camera-relative, so they must be recomputed
	# against the new anchor. A focused body sits at its focus standoff from
	# the camera (local = -view_dir * distance), not collapsed to ~0.
	_refresh_positions()
	_place_labels() # labels ride screen-up of the new camera pose (D73)

## Translate every orbit-line node by -delta (the bake is camera-relative:
## world pos = camera + node_offset + vertex must stay the true orbit point).
func _shift_orbit_lines(delta: Vector3) -> void:
	for id in _orbit_nodes:
		var node: MeshInstance3D = _orbit_nodes[id]
		node.position -= delta

## Place every label at its standoff ALONG SCREEN UP of the active camera
## (the camera basis's Y column, in world space — body nodes carry identity
## bases, so local == world direction). Screen-up is right in every view:
## follow views aim with ECLIPTIC_UP (screen-up ≈ the ecliptic normal), the
## steep opening framing does not (there +Z projects screen-DOWN, which is
## why fixed-axis offsets used to sink into the spheres). Fired on every
## camera move from _on_camera_moved, and once at the end of _build().
func _place_labels() -> void:
	var cam := active_camera()
	if cam == null:
		return
	var up: Vector3 = cam.global_basis * Vector3(0.0, 1.0, 0.0)
	for id in _bodies:
		var rec = _bodies[id] # untyped dict: dynamic access, := cannot infer
		var label: Label3D = rec["label"]
		label.position = up * float(rec["label_off"])

## Move the camera to a size-appropriate distance from body `id` (follow
## mode): distance = rendered radius × FOCUS_RADIUS_FACTOR, floored at
## FOCUS_MIN_DISTANCE — the camera lands OUTSIDE the sphere (never inside the
## Sun, as the old distance-0 focus did) at a constant elevation over the
## ecliptic, and follow tracking starts: the spring keeps the camera at that
## standoff as the sim clock moves the body. The distance slider (or
## follow_body with an explicit distance) adjusts it from there.
func focus_body(id: int) -> void:
	var rec = _bodies.get(id) # untyped: unknown ids are legal here
	var distance: float = _camera_rig.DEFAULT_FOLLOW_DISTANCE
	if rec != null:
		var r: float = rec["radius_units"]
		distance = maxf(float(r) * FOCUS_RADIUS_FACTOR, FOCUS_MIN_DISTANCE)
	_camera_rig.follow_body(id, distance, false)

## The rig's active camera (follow camera in follow mode, free camera in
## free mode). Harnesses and later milestones render/report through this.
func active_camera() -> Camera3D:
	return _camera_rig.active_camera() # untyped -> dynamic dispatch

## Heliocentric state of `id` at the current _jd, in units (f64 math).
## M8 provider chain: a live backend session (when one exists — the add-by-ID
## opt-in, D64) answers from its cached windows with Rust-side interpolation
## (D58); everything else goes to the scene provider (mock by default).
func _state_units(id: int) -> Vector3:
	var st: PackedFloat64Array
	if _backend_provider != null and _backend_provider.has(id):
		st = _backend_provider.state_at(id, _jd)
	else:
		st = _provider.state_at(id, _jd)
	return Vector3(st[0] / KM_PER_UNIT, st[1] / KM_PER_UNIT, st[2] / KM_PER_UNIT)

## Recompute every body's camera-relative local position at the current _jd.
func _refresh_positions() -> void:
	for id in _bodies:
		var rec: Dictionary = _bodies[id]
		var node: MeshInstance3D = rec["node"]
		node.position = _state_units(id) - _camera_units

## Public accessor used by the harness / later milestones.
func get_body_node(id: int) -> MeshInstance3D:
	var rec = _bodies.get(id) # untyped: null for unknown ids is legal here
	if rec == null:
		return null
	return rec["node"]

func get_body_label(id: int) -> Label3D:
	var rec = _bodies.get(id)
	if rec == null:
		return null
	return rec["label"]

func camera_position_units() -> Vector3:
	return _camera_units

## Orbit line mesh for `id` (null when the body has no closed orbit). Used by
## the M5 harness and later the M7 camera rig.
func get_orbit_mesh(id: int) -> ImmediateMesh:
	return _orbit_meshes.get(id)

func universe_root() -> Node3D:
	return _universe_root

# --- M8 public API (object management; driven by ui_object_panel.gd) ---------

## Current sim instant (Julian Date) — the panel's mission-window default.
func sim_jd() -> float:
	return _jd

## Every rendered body id, sorted (deterministic for the harness/browser).
func body_ids() -> Array:
	var out := []
	for id in _bodies:
		out.append(int(id))
	out.sort()
	return out

func has_body(id: int) -> bool:
	return _bodies.has(id)

## Layer of a rendered body ("planets" | "moons" | "spacecraft"), or "" when
## the id is not rendered.
func layer_of_body(id: int) -> String:
	var rec = _bodies.get(id)
	if rec == null:
		return ""
	return String(rec["layer"])

## Catalog entries for the browser (provider-shaped: {id, name, kind,
## radius_km}) — what the current provider can render, not the raw backend
## catalog.
func catalog_entries() -> Array:
	return _provider.catalog_view()

## Layer visibility toggle (PLAN.md §7: planets default-on; moons; spacecraft).
## Hides/shows the bodies of that layer AND their orbit lines; bodies added
## later honour the state at build time (see _add_body).
func set_layer_visible(layer: String, on: bool) -> void:
	_layer_visible[layer] = on
	for id in _bodies:
		var rec: Dictionary = _bodies[id]
		if String(rec["layer"]) != layer:
			continue
		var node: MeshInstance3D = rec["node"]
		var label: Label3D = rec["label"]
		node.visible = on
		label.visible = on
		if _orbit_nodes.has(id):
			var orbit: MeshInstance3D = _orbit_nodes[id]
			orbit.visible = on

## Add a catalog-external body (add-by-ID flow): `meta` carries {name, kind,
## radius_km, color: {r,g,b}} from the backend session; visuals come from the
## meta, position from the provider chain (_state_units). False when the id
## is already rendered (the panel reports "already added").
func add_body_from_meta(id: int, meta: Dictionary) -> bool:
	if _bodies.has(id):
		return false
	_add_body(id, meta)
	return true

## Lazily create the backend ephemeris session (M8 opt-in, D49/D64: the scene
## defaults to the mock provider; constructing SolvisBackend spawns the Horizons
## worker, so this ONLY runs when the user adds an object by ID). Returns the
## session, or null when the GDExtension is not registered — the panel then
## reports "backend unavailable" instead of crashing (D57 load discipline:
## runtime load() behind the ClassDB guard, never a preload).
func ensure_backend_provider():
	if _backend_provider != null:
		return _backend_provider
	if not ClassDB.class_exists("SolvisBackend"):
		return null
	var script: Script = load(BackendProviderPath)
	_backend_provider = script.new()
	return _backend_provider

func backend_provider():
	return _backend_provider

## Submit a mission-window fetch for `id` (non-blocking, D30): heliocentric
## @10 over [t0, t1] JD with STEP_SIZE `step` ("1d"/"1h"/"10m"). The job is
## tracked in _pending_fetches and drained in _process(); when it settles,
## `mission_finished(id, ok, message, source)` fires and the backend provider's
## cached window serves state_at() from then on (Rust-side interpolation, D58).
## Every in-flight-count change emits `fetch_progress` (M9 progress UI, D77).
func request_mission_window(id: int, t0: float, t1: float, step: String) -> int:
	if _backend_provider == null:
		return 0
	var n: int = _backend_provider.request_window([id], t0, t1, step)
	if n > 0:
		_pending_fetches.append(id)
		fetch_progress.emit(_pending_fetches.size())
	return n

## Number of mission-window jobs in flight (M9: the panel's progress
## indicator reads this; the fetch_progress signal is the change notification).
func pending_fetch_count() -> int:
	return _pending_fetches.size()

## Drain finished fetch jobs every frame (main thread only, D30 — the worker's
## Gd<T> is !Send, results cross threads through the shared window map; there
## are no signals). Idle cost is one null/empty check per frame. M9: the
## settled-job dict's `source` key rides along into mission_finished, and the
## in-flight count re-emits fetch_progress after every non-empty drain.
func _process(_delta: float) -> void:
	if _backend_provider == null or _pending_fetches.is_empty():
		return
	var results: Array = _backend_provider.poll_ready()
	if results.is_empty():
		return
	for r in results:
		var id: int = int(r["id"])
		var ok: bool = bool(r["ok"])
		var msg: String = String(r["message"])
		# `source` may be absent (faked sessions in harnesses) — "".
		var src: String = String(r.get("source", ""))
		_pending_fetches.erase(id) # no-op when the id is not tracked
		mission_finished.emit(id, ok, msg, src)
	fetch_progress.emit(_pending_fetches.size())
