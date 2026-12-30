extends Node3D
class_name SolarSystem3D
## M5 rendering pipeline: camera-relative bodies, sun/lighting, size
## exaggeration, orbit lines and labels — driven by mock/static ephemeris data
## (CHANGELOG.md, M5 — "verified with mock/static data first"). M7 adds the camera
## rig (CameraRig.tscn): follow/free modes, spring smoothing, animated focus
## transitions — the rig drives camera motion and this scene re-anchors
## geometry on every `camera_moved` announcement.
##
## Coordinate scheme (docs/architecture.md §3 + camera-relative anchor D47):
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
## are scaled by the size factor — the display panel's slider value IS the
## total factor (1x = true real-world size, 50 = the default exaggeration,
## D90) — and clamped between a factor-scaled visibility floor and
## MAX_RADIUS_UNITS, so small bodies stay visible and the Sun stays sane.
##
## M8 (object management): ALL ephemeris/catalog data access goes through the
## injectable *ephemeris provider* (D64 interface, formalised here):
## mock_ephemeris_provider.gd by default (D49 — deterministic, offline, no
## worker), backend_ephemeris_provider.gd when the panel's search & add flow
## opts in (runtime-loaded, never auto-selected: SolvisBackend.new() spawns
## the Horizons worker — see D64). The scene adds the M8 HUD (layer toggles,
## catalog browser, search & add + mission-window lazy fetch) as a third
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
## M10: the display-options HUD (size factor + label/orbit toggles) and
## the Sun glow shader. Shaders are plain resources (not global script
## classes), so a preload is safe here — the editor-cache concern that
## governs the SCRIPT preloads above does not apply.
const UiDisplayPanelScript := preload("res://scripts/ui_display_panel.gd")
const SunGlowShader := preload("res://shaders/sun_glow.gdshader")

## M8: emitted when a mission-window fetch job settles (panel updates its
## status readout and focuses the camera on the body when ok). M9: `source`
## carries where a ready window came from ("map" dedupe / "disk" offline
## cache serve / "fetch" live; "" on failure — D76) so the panel can tell a
## cache serve from a live one.
signal mission_finished(id: int, ok: bool, message: String, source: String)

## M9 (D77): emitted whenever the in-flight mission-window job count changes
## (submit + every drain). The object panel's progress indicator follows it.
signal fetch_progress(pending: int)

## M10: emitted when an OBJ_DATA physical-properties fetch settles (the
## search & add path for catalog-external ids — M10, D82). `meta` carries
## {name, radius_km, axial_tilt_deg, spin_period_hr} on success (nil where
## Horizons reported nothing) and {} on failure; the panel turns it into an
## add/update or a status message. Like mission_finished this is poll-driven
## (D30 — the drain in _process emits it; the worker never signals).
signal physical_data_settled(id: int, ok: bool, message: String, meta: Dictionary)

## D85: emitted when the full Horizons MB listing job settles (the object
## panel's search-as-you-type warms it). On success `entries` carries the
## D70-filtered [{id, name, designation, aliases}, ...] array; on failure it
## is empty and `message` explains. Like the other settles this is
## poll-driven (D30 — the drain in _process emits it; the worker never
## signals).
signal horizons_catalog_settled(ok: bool, message: String, entries: Array)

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
## Default size factor — the display slider's value IS the total factor now
## (D90: 1x = true real-world size), and 50x is the opening default: revised
## 20 -> 50 after the rendering smoke test showed planets sub-pixel at
## system-view distances (render-smoke write-up: docs/architecture.md §6;
## D48 revision). 50 puts Earth ~2-3 px in the default framing and ~78 px in
## an Earth close-up. The visual ceiling is the Moon: its geocentric orbit
## LINE has radius ~3.84 units, so Earth's rendered radius (3.19 at the
## default 50x) must stay comfortably inside it or the Moon's orbit stops
## reading as an orbit around Earth — the slider may push past that by user
## choice (200x max); the default stays inside.
const SIZE_EXAGGERATION := 50.0
const MIN_RADIUS_UNITS := 0.5
## Upper clamp — without it the Sun (6.96 units real) renders 348 units at
## the default factor, dwarfing Mercury's orbit. 100 units keeps the Sun a
## dominant but sane glowing disc (~118 px tall in the default framing).
## The factor stays exact for every body except the two the cap saturates:
## the Sun from ~14.4x and Jupiter from ~143x (6.96 / 0.699 units real).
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

## Rendered body record: id → { node, label, radius_units, label_off, layer,
## radius_km, tilt_deg, spin_hr, spin_axis, align_basis }. The M10 physical
## fields (radius_km/tilt/spin) are the RESOLVED inputs (meta dict first,
## provider second — see the _meta_* accessors), so set_size_multiplier and
## the spin basis never need the original meta again.
var _bodies := {}
var _universe_root: Node3D
var _orbit_meshes := {} # id -> ImmediateMesh (baked camera-relative; see below)
var _orbit_nodes := {} # id -> MeshInstance3D (translated, not rebuilt, on camera moves)
var _camera_units := Vector3.ZERO # last camera position we rendered against
var _jd := Mock.J2000
var _built := false # _ready() guard: building must be idempotent
## M6 time system: JD sim clock (paused; the SCENE adopts the wall clock at
## startup — see _ready, D90) + HUD panel. Untyped — the harnesses reach them
## dynamically, same as everything else here.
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
var _pending_objdata := [] # ids with an in-flight OBJ_DATA physical-data job (M10; same drain)
var _pending_mb := false # D85: an in-flight full-MB-listing job (singleton — a flag, not an id list; same drain)
var _object_ui # UiObjectPanel instance
## M10 display options (ui_display_panel.gd drives these): the size factor
## on the rendered body radii (D90: the slider value IS the total factor —
## 1x = true size, 50 = the default exaggeration; the visibility floor and
## the MAX clamp stay in force), plus the global label / orbit-line
## visibility switches — both composed with the per-layer state in
## set_layer_visible.
var _display_ui # UiDisplayPanel instance
## Baked default (50 = the panel's pinned SIZE_DEFAULT): the opening frame
## matches the panel's push even before _sync_widgets() runs, and a scene
## built without the panel still renders the familiar exaggerated sizes.
var _size_multiplier := 50.0
var _labels_visible := true
var _orbits_visible := true

func _init(provider = null) -> void:
	if provider != null:
		_provider = provider
	else:
		# Default: the mock provider — deterministic and offline (D49). The
		# backend provider is opt-in via the panel's search & add flow (D64):
		# constructing SolvisBackend spawns the Horizons worker, so a scene
		# built in a harness must never trigger it implicitly.
		_provider = MockEphemerisProviderScript.new()

func _ready() -> void:
	if _built:
		return
	_built = true
	_build()
	# Default view: camera pulled back to frame the inner system.
	# Framing tuned so the Sun's 100-unit disc sits fully inside the 60 deg
	# vertical FOV (centre ~25 deg off-axis) while Earth/Venus/inner orbits
	# stay in frame too (Earth ~27 deg off-axis); planets read as a few pixels'
	# coloured dots here — labels become readable in close-up/focus mode (M7).
	_set_camera_position_units(Vector3(0.0, 600.0, 1290.0))
	_refresh_positions()
	## M6: time system. The controller is constructed PAUSED — its own opening
	## instant stays J2000 (the harnesses construct it directly and pin that;
	## D90) — and its `time_changed` signal is wired straight into
	## `set_time_jd()`; the scene never learns how the instant was produced
	## (scrub / speed / wall clock). The SCENE then adopts the wall clock via
	## `jump_to_now()` BEFORE the time HUD is built — the panel's _ready reads
	## the controller's instant for the date label, so the HUD opens showing
	## TODAY (user report 2026-12-30: the sim opened at year 2000). The jump
	## stays paused (frame-stable opening view) and window-clamped (D2).
	_time_controller = TimeControllerScript.new()
	_time_controller.name = "TimeController"
	add_child(_time_controller)
	_time_controller.time_changed.connect(set_time_jd)
	_time_controller.jump_to_now() # emits time_changed -> set_time_jd(now)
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
	## M8: object-management HUD (layer toggles, catalog browser, search & add +
	## mission-window lazy fetch), driven against this scene (injected untyped
	## before add_child — the M6/M7 panel pattern).
	_object_ui = UiObjectPanelScript.new()
	_object_ui.name = "ObjectUI"
	_object_ui.scene = self
	add_child(_object_ui)
	## M10: display-options HUD (size factor + label/orbit toggles),
	## top-right corner — the object panel owns bottom-right (same injection
	## pattern). Its _sync_widgets() pushes the pinned defaults into this
	## scene, so the opening frame is identical to the pre-M10 baseline.
	_display_ui = UiDisplayPanelScript.new()
	_display_ui.name = "DisplayUI"
	_display_ui.scene = self
	add_child(_display_ui)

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
	_camera_rig.camera_rotated.connect(_on_camera_rotated)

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
## `meta` (M8, default empty): catalog-external bodies (search & add) arrive with
## their metadata from the backend session — {name, kind, radius_km, color:
## {r,g,b}} — instead of the scene provider's catalog. With a meta supplied,
## every visual field comes from it; otherwise from the provider. M10 extends
## the meta-first pattern to the physical fields: texture_key / axial_tilt_deg
## / spin_period_hr (the OBJ_DATA wire shape; nil-safe like radius_km). The
## body's layer is recorded in _bodies (kind-mapped from meta, else
## provider.layer_of) so the layer toggles apply to it too, and the CURRENT
## layer visibility is applied at build time (adding to a hidden layer keeps
## it hidden).
func _add_body(id: int, meta: Dictionary = {}) -> void:
	var mesh := SphereMesh.new()
	var r := _radius_units(id, meta)
	mesh.radius = r
	mesh.height = r * 2.0
	mesh.radial_segments = 32
	mesh.rings = 16

	# Material (M10): textures first — the Solar System Scope set (CC BY 4.0,
	# game/assets/textures/, keys == texture_key) when the provider/meta names
	# one that exists on disk; the palette colour (D3) otherwise (Pluto,
	# Voyager, every catalog-external id). When a texture IS present it
	# carries the colour, so albedo/body_color go white — the palette tint
	# multiplied over the map would distort it.
	#
	# Shading: in THIS Godot build the shaded-material path receives no light
	# contribution at all — probe-verified (game/scripts/light_probe.gd, one-off):
	# a white per-pixel sphere stays black under every OmniLight3D energy /
	# omni_range / omni_attenuation / position combination, while UNSHADED and
	# emission render fine. Planets therefore show their albedo UNSHADED (same
	# trick the orbit lines use) instead of relying on SunLight. The Sun gets
	# the glow shader instead (emissive core + fresnel rim, unshaded — the
	# broken-light-path workaround D52). If a future build lights shaded
	# materials properly, dropping the shading lines restores per-pixel shading.
	var mat: Material
	var tex: Texture2D = _body_texture(id, meta)
	if _is_star(id, meta):
		var shader_mat := ShaderMaterial.new()
		shader_mat.shader = SunGlowShader
		if tex != null:
			shader_mat.set_shader_parameter("albedo_texture", tex)
			shader_mat.set_shader_parameter("body_color", Color(1.0, 1.0, 1.0))
		else:
			shader_mat.set_shader_parameter("body_color", _body_color(id, meta))
		mat = shader_mat
	else:
		var std := StandardMaterial3D.new()
		std.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		if tex != null:
			std.albedo_texture = tex
			std.albedo_color = Color(1.0, 1.0, 1.0)
		else:
			std.albedo_color = _body_color(id, meta)
		mat = std

	# M10 axial tilt + spin. SphereMesh poles are local +Y (equirectangular
	# UVs, probe-verified), so the mesh needs a basis mapping local +Y onto
	# the world spin axis. Convention (documented): the axis is the ecliptic
	# normal (0,0,1) rotated about +X by the catalog tilt (right-handed); the
	# sign of the resulting pole direction is a scene convention — a static
	# scene carries no absolute "toward the Sun" reference — while the SIGN
	# of spin_period_hr is physical (negative = retrograde: Venus, Uranus;
	# their tilt>90° + negative spin double-flip self-cancels, no special
	# case). align_basis = Rx(90° + tilt) does exactly that mapping:
	# Rx(90°+t)·(0,1,0) = (0, −sin t, cos t) = the spin axis.
	var tilt_deg: float = _meta_tilt(id, meta)
	var spin_hr: float = _meta_spin_hr(id, meta)
	var spin_axis: Vector3 = Basis(Vector3(1.0, 0.0, 0.0), deg_to_rad(tilt_deg)) * Vector3(0.0, 0.0, 1.0)
	var align_basis: Basis = Basis(Vector3(1.0, 0.0, 0.0), deg_to_rad(90.0 + tilt_deg))

	var node := MeshInstance3D.new()
	node.name = _body_name(id, meta)
	node.mesh = mesh
	node.material_override = mat
	node.basis = align_basis # _refresh_positions adds the spin rotation on top
	_universe_root.add_child(node)

	# Label: billboarded text floating above the body ALONG SCREEN UP of the
	# active camera (see _place_labels), sized with the body (D73): a fixed
	# 0.64-u text was barely readable on the big planets (Sun 100 u, Jupiter
	# ~35 u). no_depth_test keeps it visible from every angle (billboard +
	# depth test used to clip labels inside their own sphere).
	#
	# M10: the label is a child of the UNIVERSE ROOT, not of the body node —
	# body nodes now carry non-identity spin bases, and a child's local
	# position would be rotated by the parent's basis (the label would orbit
	# with the spin). _place_labels positions it in root space: body local
	# position + screen-up × standoff.
	var label := Label3D.new()
	label.name = "Label"
	label.text = _body_name(id, meta)
	label.font_size = LABEL_FONT_SIZE
	# Billboard on. This build's Label3D billboard enum is
	# 0=Disabled, 1=Enabled, 2=Y-Billboard (probe-verified; no named
	# constants exist for it, so use the literal).
	label.billboard = 1
	label.outline_size = 8
	label.no_depth_test = true
	_universe_root.add_child(label)

	var layer := _layer_for(id, meta)
	var rec: Dictionary = {
		"node": node,
		"label": label,
		"radius_units": r,
		"label_off": 0.0, # _apply_radius() below fills it
		"layer": layer,
		"radius_km": _meta_radius(id, meta),
		"tilt_deg": tilt_deg,
		"spin_hr": spin_hr,
		"spin_axis": spin_axis,
		"align_basis": align_basis,
	}
	_bodies[id] = rec
	# Mesh radii + label pixel size + standoff from the rendered radius
	# (shared with set_size_multiplier / update_body_from_meta).
	_apply_radius(rec, r)
	# Layer toggles apply to bodies added at runtime too: honour the current
	# visibility state right away (all layers default ON — the M5/M7 visual
	# baseline is untouched unless the user toggles).
	if not bool(_layer_visible.get(layer, true)):
		node.visible = false
		label.visible = false

## Rendered radius in units: real km → units, × the size factor — the display
## slider's value IS the total factor (D90: 1x = true real-world size, 50 =
## the default exaggeration) — clamped between a factor-scaled visibility
## floor and MAX_RADIUS_UNITS (the Sun must not dwarf the inner orbits).
## The floor scales WITH the factor (MIN_RADIUS_UNITS at the default 50x,
## 0.01 u at 1x): the opening frame stays byte-identical to the pre-D90
## baseline, and 1x keeps every planet at its true rendered size (Earth
## 0.064 u, Moon 0.017 u, Jupiter 0.70 u, Sun 6.96 u — all unclamped) while
## tiny bodies (Voyager 1e-6 u) keep a visible floor instead of vanishing.
## `meta` radius_km may be nil (Option<f64>, D39) — nil/absent reads as 0.0
## and clamps to the floor.
func _radius_units(id: int, meta: Dictionary = {}) -> float:
	return _radius_units_km(_meta_radius(id, meta))

func _radius_units_km(km: float) -> float:
	var real := km / KM_PER_UNIT
	return clampf(_size_multiplier * real,
		MIN_RADIUS_UNITS * _size_multiplier / SIZE_EXAGGERATION, MAX_RADIUS_UNITS)

## Apply a rendered radius (units) to a body record: mesh radii + label pixel
## size + standoff. Shared by the build path, the M10 size factor and the
## OBJ_DATA update path — one formula, three callers. Text height = font_size
## × pixel_size, scaled with the body radius (floor 0.64 u): height = 32 ×
## max(0.02, 0.008 × r) = max(0.64, 0.256 × r) (D73). Standoff above the
## sphere = radius + max(gap, text height).
func _apply_radius(rec: Dictionary, r: float) -> void:
	var mesh: SphereMesh = rec["node"].mesh
	mesh.radius = r
	mesh.height = r * 2.0
	rec["radius_units"] = r
	var label: Label3D = rec["label"]
	var label_px := maxf(LABEL_MIN_PIXEL_SIZE, r * LABEL_SIZE_PER_RADIUS)
	label.pixel_size = label_px
	var text_h := float(label.font_size) * label_px
	rec["label_off"] = r + maxf(LABEL_STANDOFF, text_h)

## Texture for the body (M10): the Solar System Scope map keyed by
## texture_key — game/assets/textures/<key>.jpg (CC BY 4.0, CREDITS.md).
## "" or a missing file → null: the palette colour is the fallback (D3;
## Pluto/Voyager have no map in the set, and every catalog-external id
## answers "" from both providers). load() is cached by ResourceLoader, so
## rebuilds share one Texture2D per body.
func _body_texture(id: int, meta: Dictionary) -> Texture2D:
	var key: String = _texture_key(id, meta)
	if key == "":
		return null
	var path := "res://assets/textures/%s.jpg" % key
	if not ResourceLoader.exists(path):
		return null
	return load(path)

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

# --- M10 physical-field accessors (same meta-first, provider-second pattern) --

func _texture_key(id: int, meta: Dictionary) -> String:
	if meta.has("texture_key"):
		return String(meta["texture_key"])
	return _provider.texture_key(id)

## Axial tilt in degrees. The OBJ_DATA wire field is Option<f64> (D39) —
## nil reads as 0 (no reported tilt: renders untilted).
func _meta_tilt(id: int, meta: Dictionary) -> float:
	if meta.has("axial_tilt_deg"):
		var v: Variant = meta["axial_tilt_deg"]
		if v == null:
			return 0.0
		return float(v)
	return _provider.axial_tilt_deg(id)

## Sidereal spin period in hours, signed (negative = retrograde). Same
## nil-safe wire handling as _meta_tilt; 0 = no spin applied.
func _meta_spin_hr(id: int, meta: Dictionary) -> float:
	if meta.has("spin_period_hr"):
		var v: Variant = meta["spin_period_hr"]
		if v == null:
			return 0.0
		return float(v)
	return _provider.spin_period_hr(id)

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
## M10 re-bake hook: a settled mission window carries its OWN samples at
## native cadence (D58 — the worker sampled it, GDScript never interpolates),
## so _process re-bakes the line of every body whose window just landed
## (_orbit_points below prefers those over the scene provider's closed loops;
## the backend answers empty without a cached window, so everything else
## keeps its Kepler ellipse). The builder iterates ANY point count — a
## mission window is a short open polyline, not a closed revolution.
##
## NOTE: this build's ImmediateMesh exposes `clear_surfaces()` (NOT `clear()`,
## probe-verified) — and re-running surface_begin/add_vertex/surface_end
## without it appends a second surface instead of replacing the first.
func _rebuild_orbit_line(id: int) -> void:
	var mesh: ImmediateMesh = _orbit_meshes[id]
	var node: MeshInstance3D = _orbit_nodes[id]
	mesh.clear_surfaces()
	node.position = Vector3.ZERO
	# Orbit samples for this body (M10 provider chain — see below).
	# Explicit annotations: _provider is untyped, so `:=` cannot infer through
	# its Variant returns in this build (recorded quirk).
	var pts: PackedVector3Array = _orbit_points(id, ORBIT_SAMPLES + 1)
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

## Orbit samples for `id` (M10 provider chain): when a backend session exists
## AND has a cached window for the id, the window's OWN samples at native
## cadence — the trajectory exactly as the worker sampled it at the fetch's
## STEP_SIZE (D58: Rust samples and interpolates; GDScript never re-samples;
## an open polyline over the fetched span, not a closed revolution).
## Otherwise the scene provider's closed Kepler loop. The backend provider
## answers an EMPTY array without a cached window, so the empty-check below
## also covers "session exists, this id has no window yet" — the mock loop
## stays for those (the geocentric Moon-line rebuild must never blank it).
func _orbit_points(id: int, n: int) -> PackedVector3Array:
	var pts: PackedVector3Array = _provider.orbit_line_points(id, n)
	# has_method guard (same discipline as request_physical_data's
	# request_obj_data guard): harness fakes predate the M10 session API,
	# and a dynamic call into a missing method aborts the whole rebuild
	# mid-mesh (a blanked orbit line + a surface_end error from the
	# half-built surface). The real provider always has it.
	if _backend_provider != null and _backend_provider.has_method("orbit_line_points"):
		var live: PackedVector3Array = _backend_provider.orbit_line_points(id, n)
		if not live.is_empty():
			pts = live
	return pts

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

## The rig's mouse-look handler (D90): a rotation changes the camera BASIS
## without moving it, so `camera_moved` — position-gated by the D55
## frame-stability discipline — never fires for a pure look. But the labels
## ride screen-up of the camera basis and must be re-placed (user report
## 2026-12-30: mouse look left the planet labels stuck while WASD, which
## moves, re-placed them).
func _on_camera_rotated() -> void:
	_place_labels()

## Translate every orbit-line node by -delta (the bake is camera-relative:
## world pos = camera + node_offset + vertex must stay the true orbit point).
func _shift_orbit_lines(delta: Vector3) -> void:
	for id in _orbit_nodes:
		var node: MeshInstance3D = _orbit_nodes[id]
		node.position -= delta

## Place every label at its standoff ALONG SCREEN UP of the active camera
## (the camera basis's Y column, in world space). Screen-up is right in
## every view: follow views aim with ECLIPTIC_UP (screen-up ≈ the ecliptic
## normal), the steep opening framing does not (there +Z projects screen-
## DOWN, which is why fixed-axis offsets used to sink into the spheres).
##
## M10: labels are children of the UNIVERSE ROOT, not of the body nodes
## (body nodes carry spin bases now — a child's local position would be
## rotated by the parent's basis). The position is therefore composed in
## root space: the body's local position + screen-up × standoff. Fired on
## every camera move from _on_camera_moved, at the end of every
## _refresh_positions (the bodies move), and once at the end of _build().
func _place_labels() -> void:
	var cam := active_camera()
	if cam == null:
		return
	var up: Vector3 = cam.global_basis * Vector3(0.0, 1.0, 0.0)
	for id in _bodies:
		var rec = _bodies[id] # untyped dict: dynamic access, := cannot infer
		var label: Label3D = rec["label"]
		var node: MeshInstance3D = rec["node"]
		label.position = node.position + up * float(rec["label_off"])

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
## Position chain (D87): a live backend session (when one exists — the search &
## add opt-in, D64) answers ONLY where it actually has data — `state_found`
## (a cached window, map or disk), not mere catalog membership. Catalog bodies
## with no window anywhere fall through to the scene provider (mock Kepler);
## catalog-EXTERNAL bodies whose mission window was fetched (spacecraft like
## MMX, comets) are served by the backend — the whole point of the window row.
## The old `has(id)` gate conflated the two: it passed for uncached catalog
## bodies (backend found:false -> zeros, every planet collapsing to the origin
## once a session existed) and blocked fetched external bodies (their windows
## cached, yet the mock answered zeros).
func _state_units(id: int) -> Vector3:
	var st: PackedFloat64Array
	if _backend_provider != null and _backend_provider.state_found(id, _jd):
		st = _backend_provider.state_at(id, _jd)
	else:
		st = _provider.state_at(id, _jd)
	return Vector3(st[0] / KM_PER_UNIT, st[1] / KM_PER_UNIT, st[2] / KM_PER_UNIT)

## Recompute every body's camera-relative local position at the current _jd,
## apply its axial spin, and re-place the labels (they ride the bodies —
## M10: they are children of the universe root, positioned in root space).
func _refresh_positions() -> void:
	for id in _bodies:
		var rec: Dictionary = _bodies[id]
		var node: MeshInstance3D = rec["node"]
		node.position = _state_units(id) - _camera_units
		# M10 axial spin: one full turn per spin period, around the body's
		# tilted axis. turns = days elapsed since J2000 / (spin_hr/24) — the
		# SIGN of spin_period_hr is the spin direction (negative = retrograde:
		# Venus, Uranus). The f64 turn count folds into [0,1) BEFORE the f32
		# basis is built, so scrubbing the clock far from J2000 cannot lose
		# spin precision — a whole turn is the same orientation, so the wrap
		# is invisible. spin_hr == 0 (no data): the build-time align basis
		# stays (texture poles on the tilted axis, no rotation).
		var spin_hr: float = rec["spin_hr"]
		if spin_hr != 0.0:
			var turns: float = (_jd - Mock.J2000) * 24.0 / spin_hr
			var dir: float = 1.0 if spin_hr > 0.0 else -1.0
			var angle: float = TAU * dir * fposmod(absf(turns), 1.0)
			node.basis = Basis(rec["spin_axis"], angle) * rec["align_basis"]
	_place_labels()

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

## Layer visibility toggle (D67: planets default-on; moons; spacecraft).
## Hides/shows the bodies of that layer AND their orbit lines; bodies added
## later honour the state at build time (see _add_body). M10: labels and
## orbit lines compose the layer state with the GLOBAL display switches
## (ui_display_panel.gd) — a hidden layer hides them regardless, and a
## globally-hidden label/orbit stays hidden when its layer is toggled back.
func set_layer_visible(layer: String, on: bool) -> void:
	_layer_visible[layer] = on
	for id in _bodies:
		var rec: Dictionary = _bodies[id]
		if String(rec["layer"]) != layer:
			continue
		var node: MeshInstance3D = rec["node"]
		var label: Label3D = rec["label"]
		node.visible = on
		label.visible = on and _labels_visible
		if _orbit_nodes.has(id):
			var orbit: MeshInstance3D = _orbit_nodes[id]
			orbit.visible = on and _orbits_visible

# --- M10 display options (driven by ui_display_panel.gd) -----------------------

## Total size factor on every rendered body radius (the display panel's
## slider — D90: 1x = true real-world size, 50 = the default exaggeration,
## 200 = the ceiling): recomputes each mesh's radii and the label sizes/
## standoffs (the factor-scaled visibility floor and the MAX radius clamp
## stay in force — tiny bodies never vanish, the Sun never dwarfs the inner
## orbits) and re-places the labels.
func set_size_multiplier(m: float) -> void:
	_size_multiplier = maxf(m, 0.01)
	for id in _bodies:
		var rec: Dictionary = _bodies[id]
		_apply_radius(rec, _radius_units_km(float(rec["radius_km"])))
	_place_labels()

## Global label visibility (composed with the per-layer state above).
func set_labels_visible(on: bool) -> void:
	_labels_visible = on
	for id in _bodies:
		var rec: Dictionary = _bodies[id]
		var label: Label3D = rec["label"]
		label.visible = on and bool(_layer_visible.get(String(rec["layer"]), true))

## Global orbit-line visibility (composed with the per-layer state above).
func set_orbits_visible(on: bool) -> void:
	_orbits_visible = on
	for id in _orbit_nodes:
		var orbit: MeshInstance3D = _orbit_nodes[id]
		var rec = _bodies.get(id) # every orbit id is a rendered body
		var layer: String = ""
		if rec != null:
			layer = String(rec["layer"])
		orbit.visible = on and bool(_layer_visible.get(layer, true))

## Refresh an already-rendered body from an OBJ_DATA settle (M10 — the
## add/update split the object panel drives): mesh radius from the fresh
## radius_km (nil -> MIN clamp, D39), spin fields from the fresh tilt/period,
## label size/standoff recomputed. False when the id is not rendered (the
## panel adds the body instead).
func update_body_from_meta(id: int, meta: Dictionary) -> bool:
	var rec = _bodies.get(id) # untyped: null for unknown ids is legal here
	if rec == null:
		return false
	_apply_radius(rec, _radius_units(id, meta))
	var tilt: float = _meta_tilt(id, meta)
	var spin: float = _meta_spin_hr(id, meta)
	rec["tilt_deg"] = tilt
	rec["spin_hr"] = spin
	rec["spin_axis"] = Basis(Vector3(1.0, 0.0, 0.0), deg_to_rad(tilt)) * Vector3(0.0, 0.0, 1.0)
	rec["align_basis"] = Basis(Vector3(1.0, 0.0, 0.0), deg_to_rad(90.0 + tilt))
	_place_labels()
	return true

## Add a catalog-external body (search & add flow): `meta` carries {name, kind,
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
## worker, so this ONLY runs when the user adds an object via search & add).
## Returns the session, or null when the GDExtension is not registered — the
## panel then reports "backend unavailable" instead of crashing (D57 load
## discipline: runtime load() behind the ClassDB guard, never a preload).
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

## Submit a non-blocking OBJ_DATA physical-properties fetch (radius / axial
## tilt / spin period) for `id` — M10's search & add path for catalog-external
## bodies (M10, D82). Returns the number of jobs enqueued (1) or 0 when
## nothing could be submitted: no backend session, a session without the
## method (harness fakes — m9's FakeBackend predates M10), or the extension
## refusing the id (the Earth–Moon barycentre, id 3 — D70: a reference point,
## not a body; its OBJ_DATA *does* parse a name, so the guard is explicit at
## submit, not a worker-side rejection). The job is tracked in
## _pending_objdata and drained in _process() alongside the mission-window
## jobs (D30 — poll, never signal); the settle arrives as
## physical_data_settled(id, ok, message, meta).
func request_physical_data(id: int) -> int:
	if _backend_provider == null:
		return 0
	if not _backend_provider.has_method("request_obj_data"):
		return 0
	var n: int = int(_backend_provider.request_obj_data(id))
	if n > 0:
		_pending_objdata.append(id)
	return n

## Number of OBJ_DATA physical-data jobs in flight (M10; harnesses read this
## to watch the drain).
func pending_objdata_count() -> int:
	return _pending_objdata.size()

## Submit a non-blocking fetch of the full Horizons MB listing (D85): the
## authoritative id↔name table (827 rows) behind the object panel's
## search-as-you-type. The worker serves from the disk cache when a previous
## session persisted the listing (offline), else fetches `COMMAND=MB` once
## and stores it. Returns 1 when enqueued, 0 when nothing could be
## submitted: no backend session, or a session without the method (harness
## fakes). The job is tracked in _pending_mb and drained in _process()
## (D30 — poll, never signal); the settle arrives as
## horizons_catalog_settled(ok, message, entries).
func request_horizons_catalog() -> int:
	if _backend_provider == null:
		return 0
	if not _backend_provider.has_method("request_mb_catalog"):
		return 0
	var n: int = int(_backend_provider.request_mb_catalog())
	if n > 0:
		_pending_mb = true
	return n

## Whether a full-MB-listing job is in flight (D85; harnesses read this to
## watch the drain — a flag, not a count: the listing is a singleton).
func pending_horizons_catalog() -> int:
	return 1 if _pending_mb else 0

## Drain finished fetch jobs every frame (main thread only, D30 — the worker's
## Gd<T> is !Send, results cross threads through the shared window map; there
## are no signals). Idle cost is one null/empty check per frame. M9: the
## settled-job dict's `source` key rides along into mission_finished, and the
## mission-window in-flight count re-emits fetch_progress after every drain
## that saw a window job.
##
## M10: the settled-job dict carries `kind` — "window" (the default for
## harness fakes that omit it) vs "objdata" (a SUCCESSFUL OBJ_DATA settle,
## carrying name/radius_km/axial_tilt_deg/spin_period_hr) vs "mb" (D85: a
## full-MB-listing settle, carrying `entries` — empty on failure). A FAILED
## OBJ_DATA job arrives as kind "window" (D30 wire shape) — the pending lists
## tell the two families apart; "mb" events route by kind alone (their `id`
## is the -1 sentinel: the listing job has no body id). OBJ_DATA and MB
## settles emit their own signals and NEVER fetch_progress (the M9 progress
## bar tracks mission windows only); a landed window re-bakes the body's
## orbit line from the window's native-cadence samples when it has one (see
## _orbit_points).
func _process(_delta: float) -> void:
	if _backend_provider == null or (_pending_fetches.is_empty() and _pending_objdata.is_empty() and not _pending_mb):
		return
	var results: Array = _backend_provider.poll_ready()
	if results.is_empty():
		return
	var saw_window := false
	for r in results:
		var id: int = int(r["id"])
		var ok: bool = bool(r["ok"])
		var msg: String = String(r["message"])
		# `source` may be absent (faked sessions in harnesses) — "".
		var src: String = String(r.get("source", ""))
		var kind: String = String(r.get("kind", "window"))
		if kind == "mb":
			# D85: the full-listing job settled — the pending flag clears
			# either way and the panel decides what to do with the outcome
			# (entries ride along on success, empty on failure).
			_pending_mb = false
			var entries: Array = []
			if ok:
				entries = r["entries"]
			horizons_catalog_settled.emit(ok, msg, entries)
			continue
		if kind == "objdata":
			_pending_objdata.erase(id) # no-op when the id is not tracked
			# The physical metadata rides along (nil where Horizons reported
			# nothing — Option<f64>, D39; the scene clamps nil radius).
			var meta: Dictionary = {
				"name": String(r.get("name", "")),
				"radius_km": r.get("radius_km"),
				"axial_tilt_deg": r.get("axial_tilt_deg"),
				"spin_period_hr": r.get("spin_period_hr"),
			}
			physical_data_settled.emit(id, ok, msg, meta)
			continue
		if _pending_objdata.has(id):
			# A FAILED OBJ_DATA job (kind "window", id sits in the objdata
			# pending list — the wire shape carries no failure kind).
			_pending_objdata.erase(id)
			physical_data_settled.emit(id, false, msg, {})
			continue
		_pending_fetches.erase(id) # no-op when the id is not tracked
		mission_finished.emit(id, ok, msg, src)
		# M10: a landed window re-bakes the orbit line from the window's OWN
		# native-cadence samples (open polyline over the fetched span) when
		# this body has one.
		if ok and _orbit_nodes.has(id):
			_rebuild_orbit_line(id)
		saw_window = true
	# fetch_progress tracks the mission-window count ONLY (M9/D77): OBJ_DATA
	# settles never emit it — the m9 gate pins exactly 3 submits + 3 drains.
	if saw_window:
		fetch_progress.emit(_pending_fetches.size())
