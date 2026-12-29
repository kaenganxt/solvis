extends RefCounted
## Backend ephemeris provider — the live-data implementation of the
## formalised ephemeris provider interface (PLAN.md §11, closed by M8).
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
## Side-effect policy (the one deliberate deviation from D57's auto-select):
## unlike the STATIC time conversions, `SolvisBackend.new()` spawns the
## Horizons worker and touches the disk cache — so this provider is NEVER
## auto-selected. `SolarSystem3D` defaults to the mock provider; the backend
## provider is created lazily on first user opt-in (the M8 add-by-ID /
## mission-window flow), which is the D49-compatible point of no return.
##
## Data notes:
##   - `meta()` / `catalog()` are synchronous catalog lookups (no network,
##     D34) — safe to cache at construction.
##   - `state_at()` / `window_snapshot()` read the shared window map with a
##     disk-cache fallback; a missing window answers `found:false` (Rust
##     owns the interpolation between samples — D58, GDScript never
##     interpolates).
##   - Orbit lines are PROVISIONAL here: derived from whatever window is
##     cached (open polyline, nearest-sample resample). The geocentric
##     parent wiring the scene's Moon-line logic wants is not in the default
##     catalog yet — real orbit lines for the backend path are an M9/M10
##     follow-up. The mock provider stays the default renderer for that.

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
## window covers the id (the scene's static-state path handles external
## bodies; the provider must never fail a frame).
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

## Open polyline through the cached window's positions, resampled to `n`
## nearest samples (km). Empty when no window is cached — the scene skips
## drawing in that case. Provisional until the orbit-line follow-up (M9/M10).
func orbit_line_points(id: int, n: int) -> PackedVector3Array:
	var w = window(id)
	if not bool(w["found"]) or int(w["count"]) < 2:
		return PackedVector3Array()
	var times: PackedFloat64Array = w["times"]
	var states: PackedFloat64Array = w["states"]
	var count := int(w["count"])
	var out := PackedVector3Array()
	out.resize(n)
	# start_jd/stop_jd arrive nil when unset (D39) — fall back to the sample
	# range. Explicit annotations: `:=` cannot infer through Variant in this
	# build (recorded quirk, same class as the M6 controller sites).
	var t0: float = float(w["start_jd"]) if w["start_jd"] != null else float(times[0])
	var t1: float = float(w["stop_jd"]) if w["stop_jd"] != null else float(times[count - 1])
	for i in n:
		var t := t0 + (t1 - t0) * float(i) / float(n - 1)
		var k := int(round((t - t0) / maxf(t1 - t0, 1e-9) * float(count - 1)))
		k = clampi(k, 0, count - 1)
		out[i] = Vector3(float(states[k * 6]), float(states[k * 6 + 1]), float(states[k * 6 + 2]))
	return out

# --- layers ------------------------------------------------------------------

func layer_of(id: int) -> String:
	if not has(id):
		return LAYER_PLANETS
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