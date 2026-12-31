extends RefCounted
## Backend ephemeris provider — the live-data implementation of the
## formalised ephemeris provider interface (D64, closed by M8).
## Implements exactly the same methods as mock_ephemeris_provider.gd, plus
## the M8 mission-window session operations (`meta`, `request_window`,
## `poll_ready`, `window_snapshot` passthroughs) that the object panel drives.
##
## D57 load discipline, verbatim: this script references `SolvisBackend` as a
## bare global, which only resolves once the GDExtension is registered — so
## the scene/harness RUNTIME-load it (`load(...)`, never `preload`) exactly
## when `ClassDB.class_exists("SolvisBackend")` is true. With the extension
## absent this script is never compiled (mock-first, D49). No `class_name`
## either (internal, reached via load; same convention as the M6 providers).
##
## Side-effect policy (M11 override of D65's "never auto-selected"):
## `SolvisBackend.new()` spawns the Horizons worker and touches the disk
## cache, so the provider is NEVER preloaded and NEVER constructed from a
## bare identifier. SolarSystem3D resolves the provider in _ready(): with
## the GDExtension registered the backend session IS the scene provider
## (real-data-first, M11 — this script, runtime-loaded behind the
## ClassDB.class_exists guard per D57); without it the scene falls back to
## the mock provider and reports the fallback in its status line. An
## INJECTED provider (harness seam set_provider()) is never replaced — no
## gate spawns the worker or touches the network.
##
## Data notes:
##   - `meta()` / `catalog()` are synchronous catalog lookups (no network,
##     D34) — safe to cache at construction.
##   - `state_at()` / `window_snapshot()` read the shared window map with a
##     disk-cache fallback; a missing window answers `found:false` (Rust
##     owns the interpolation between samples — D58, GDScript never
##     interpolates).
##   - Orbit lines (M10): the cached window's OWN samples at native cadence —
##     whatever STEP_SIZE the fetch used (planets 1 d, moons 1 h, spacecraft
##     10 m; D58: Rust sampled it, GDScript never interpolates). An open
##     polyline over the fetched span, not a closed revolution: a mission
##     window covers the days the user asked for. The scene's provider chain
##     (_orbit_points) prefers this when a window is cached and falls back to
##     the mock provider's closed Kepler loops otherwise; the geocentric
##     parent wiring is still absent from the default catalog.

const LAYER_PLANETS := "planets"
const LAYER_MOONS := "moons"
const LAYER_SPACECRAFT := "spacecraft"

## Palette for catalog-external ids (mirrors gdext `color_for()`'s
## BodyKind::Spacecraft arm — the mission flow's default body colour).
const EXTERNAL_COLOR := Color(0.5, 0.9, 0.5, 1.0)

var _backend # SolvisBackend instance (injected, or constructed by _init)
var _by_id := {} # id -> catalog dict, cached at construction (synchronous, D34)

func _init(backend = null) -> void:
	if backend != null:
		_backend = backend
	else:
		_backend = SolvisBackend.new() # spawns the worker — opt-in only (see above)
	for d in _backend.catalog():
		_by_id[int(d["id"])] = d

# --- ephemeris ---------------------------------------------------------------

## Interpolated state [x, y, z, vx, vy, vz] (km, km/s) at `jd`; zeros when no
## window covers the id (the backend serves ONLY cached windows — map or disk
## — D35/D58; the scene's position chain falls back to the scene provider on
## `state_found`, D87).
func state_at(id: int, jd: float) -> PackedFloat64Array:
	var d = _backend.state_at(id, jd) # untyped dict -> dynamic access
	var out := PackedFloat64Array()
	out.resize(6)
	if bool(d["found"]):
		out[0] = float(d["x"])
		out[1] = float(d["y"])
		out[2] = float(d["z"])
		out[3] = float(d["vx"])
		out[4] = float(d["vy"])
		out[5] = float(d["vz"])
	return out

## True when the backend session CAN answer `state_at` for this id — a cached
## window exists (shared map or disk), catalog membership or not. The scene's
## position chain gates on this instead of `has()` (D87): mission-window
## bodies are often catalog-EXTERNAL (spacecraft like MMX -239, comets added
## via OBJ_DATA), and their windows are exactly what the backend serves;
## conversely a catalog body with no window anywhere must fall through to the
## scene provider — gating on `has()` alone passed while the backend answered
## found:false, collapsing every uncached planet to the origin once a session
## existed.
func state_found(id: int, jd: float) -> bool:
	var d = _backend.state_at(id, jd) # untyped dict -> dynamic access
	return bool(d["found"])

## `window_snapshot` passthrough — the same layout the mock provider returns
## (D37/D40), so callers are source-agnostic.
func window(id: int) -> Dictionary:
	return _backend.window_snapshot(id)

# --- catalog -----------------------------------------------------------------

func catalog_ids() -> Array:
	var out := []
	for id in _by_id: # Dictionary iteration order is not guaranteed; sort below
		out.append(int(id))
	out.sort() # id-sorted, matching the backend's own deterministic order
	return out

func catalog_view() -> Array:
	var out := []
	for id in catalog_ids():
		var d: Dictionary = _by_id[id]
		out.append({
			"id": int(d["id"]),
			"name": String(d["name"]),
			"kind": String(d["kind"]),
			"radius_km": float_or_zero(d["radius_km"]),
		})
	return out

func has(id: int) -> bool:
	return _by_id.has(id)

func body_name(id: int) -> String:
	if has(id):
		return String(_by_id[id]["name"])
	return "ID %d" % id

func color(id: int) -> Color:
	if not has(id):
		return EXTERNAL_COLOR
	var d: Dictionary = _by_id[id]
	var c: Dictionary = d["color"] # nested {r,g,b} dict (D37: no Color conversion)
	return Color(float(c["r"]), float(c["g"]), float(c["b"]), 1.0)

func radius_km(id: int) -> float:
	if not has(id):
		return 0.0
	return float_or_zero(_by_id[id]["radius_km"]) # Option<f64> -> nil-safe (D39)

func is_star(id: int) -> bool:
	return has(id) and String(_by_id[id]["kind"]) == "star"

# --- M10 physical fields (texture / tilt / spin) -------------------------------

## Texture stem ("sun", "earth", ... — the Solar System Scope set, CC BY 4.0;
## see game/assets/textures/CREDITS.md). Catalog-external ids answer "" — the
## scene falls back to the palette colour (D3).
func texture_key(id: int) -> String:
	if not has(id):
		return ""
	return String(_by_id[id]["texture_key"])

## Axial tilt in degrees from the baked catalog data (Option<f64> -> nil-safe;
## 0 = none reported, e.g. Pluto). Unknown ids answer 0.
func axial_tilt_deg(id: int) -> float:
	if not has(id):
		return 0.0
	return float_or_zero(_by_id[id]["axial_tilt_deg"])

## Sidereal spin period in hours, signed (negative = retrograde). Unknown ids
## answer 0 (no spin applied).
func spin_period_hr(id: int) -> float:
	if not has(id):
		return 0.0
	return float_or_zero(_by_id[id]["spin_period_hr"])

# --- geometry ----------------------------------------------------------------

## Kind-based, provisional (see the header note): planets/moons/dwarf planets
## claim an orbit line; stars, spacecraft and small bodies do not.
func has_orbit_line(id: int) -> bool:
	if not has(id):
		return false
	var kind := String(_by_id[id]["kind"])
	return kind == "planet" or kind == "moon" or kind == "dwarf_planet"

func is_geocentric(id: int) -> bool:
	if not has(id):
		return false
	return _by_id[id]["parent_id"] != null # the default catalog wires no parents yet

func orbit_parent(id: int) -> int:
	if not has(id) or _by_id[id]["parent_id"] == null:
		return -1
	return int(_by_id[id]["parent_id"])

## The cached window's OWN samples (M10 — native cadence, replacing the
## provisional nearest-sample resample): the trajectory exactly as the worker
## sampled it at the fetch's STEP_SIZE. The `n` resample hint is part of the
## provider interface and is ignored here — the window's cadence IS the data
## (D58: Rust samples and interpolates; GDScript never re-samples). Open
## polyline over the fetched span, not a closed revolution. Empty when no
## window is cached — the scene's chain falls back to the mock provider's
## closed loops in that case.
func orbit_line_points(id: int, n: int) -> PackedVector3Array:
	var w = window(id)
	if not bool(w["found"]) or int(w["count"]) < 2:
		return PackedVector3Array()
	var states: PackedFloat64Array = w["states"]
	var count := int(w["count"])
	var out := PackedVector3Array()
	out.resize(count)
	for i in count:
		out[i] = Vector3(float(states[i * 6]), float(states[i * 6 + 1]), float(states[i * 6 + 2]))
	return out

# --- layers ------------------------------------------------------------------

func layer_of(id: int) -> String:
	if not has(id):
		# Horizons ID convention (docs/horizons-api.md finding 2): negative
		# ids are spacecraft / probes / stations. A catalog-EXTERNAL negative
		# id (ISS = -125544, MMX = -239, ...) classifies as spacecraft, not the
		# planets default — otherwise the "Spacecraft" layer toggle never
		# filters it (user report).
		return LAYER_SPACECRAFT if id < 0 else LAYER_PLANETS
	var kind := String(_by_id[id]["kind"])
	if kind == "moon":
		return LAYER_MOONS
	if kind == "spacecraft":
		return LAYER_SPACECRAFT
	return LAYER_PLANETS # star / planet / dwarf_planet / small_body

# --- M8 mission-session operations (panel-facing, beyond the scene interface)

## Synchronous catalog metadata + `found` flag (D34). The add-by-ID validator:
## catches the 400-is-Ducrosa trap (absent id -> found:false; the Moon is 301).
func meta(id: int) -> Dictionary:
	return _backend.meta(id)

## Non-blocking mission-window fetch (D30): heliocentric @10 over [t0, t1]
## with STEP_SIZE `step` ("1d"/"1h"/"10m" — the backend StepPolicy ladder).
## Returns the number of jobs enqueued; `poll_ready()` reports outcomes.
func request_window(ids: Array, t0: float, t1: float, step: String) -> int:
	return _backend.request_window(ids, t0, t1, step)

## --- M10: physical-data fetch -------------------------------------------------

## OBJ_DATA fetch passthrough (M10, D82). Returns the job id (> 0) or
## 0 when the extension refuses the id — EMB-3 (the Earth–Moon barycentre)
## is refused at submit (D70: it is a reference point, not a body, and a
## live probe showed its OBJ_DATA would parse a name, so the guard is
## explicit rather than relying on the worker's empty-metadata rejection).
## The completion arrives through the scene's
## provider-session poll drain (D30 — never a signal): the event's `kind` is
## "objdata" on success, "window" on failure (GDScript disambiguates by
## tracking submitted ids).
func request_obj_data(id: int) -> int:
	if not _backend.has_method("request_obj_data"):
		return 0
	return int(_backend.call("request_obj_data", id))

## True when this provider can drive an OBJ_DATA fetch (callers gate on this
## instead of a bare identifier check).
func supports_obj_data() -> bool:
	return _backend.has_method("request_obj_data")

## --- D85: full Horizons listing (search-as-you-type) ---------------------------

## Synchronous read of the disk-cached `COMMAND=MB` listing (no network):
## [{id, name, designation, aliases}, ...] — empty when the listing was
## never cached (the caller then submits `request_mb_catalog()` for the
## async fetch). D70 reference points (SSB id 0, EMB id 3) are filtered
## Rust-side; this array is safe to offer in search results as-is.
func mb_catalog() -> Array:
	if not _backend.has_method("mb_catalog"):
		return []
	return _backend.mb_catalog()

## Non-blocking fetch of the full MB listing (D85): the worker checks the
## disk cache first (offline serve), else fetches `COMMAND=MB` once and
## persists it. Returns 1 when enqueued, 0 when the session has no such
## method (harness fakes). The outcome arrives through the scene's
## poll drain as a `kind: "mb"` event (D30 — never a signal).
func request_mb_catalog() -> int:
	if not _backend.has_method("request_mb_catalog"):
		return 0
	return int(_backend.call("request_mb_catalog"))

## Drain finished jobs (main thread only, D30): [{id, ok, message, source}] —
## call every frame while a fetch is pending (no signals: the worker's Gd<T>
## is !Send, so results cross threads only through the shared map). M9 (D76):
## `source` is "map" (dedupe hit) / "disk" (offline cache serve) / "fetch"
## (live) on success, "" on failure.
func poll_ready() -> Array:
	return _backend.poll_ready()

## Full sampled trajectory for `id` (window_snapshot layout, D35).
func window_snapshot(id: int) -> Dictionary:
	return _backend.window_snapshot(id)

## The underlying backend session (harnesses/tests may need the raw object).
func backend() -> Variant:
	return _backend

# --- helpers -----------------------------------------------------------------

## Option<f64> arrives as nil when unset (D39) — dictionaries in GDScript
## cannot hold a typed nil, so every optional field goes through here.
static func float_or_zero(v: Variant) -> float:
	if v == null:
		return 0.0
	return float(v)