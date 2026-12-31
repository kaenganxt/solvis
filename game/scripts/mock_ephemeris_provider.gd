extends RefCounted
## Mock ephemeris provider — the mock-first (D49) implementation of the
## formalised ephemeris provider interface (D64, closed by M8).
##
## The interface (implemented identically by backend_ephemeris_provider.gd):
##
##   ephemeris   state_at(id, jd)            -> PackedFloat64Array [x,y,z,vx,vy,vz] (km, km/s)
##               window(id)                  -> {found, count, times, states, start_jd, stop_jd}
##                                                     (the `window_snapshot` layout, D37/D40)
##   catalog     catalog_ids()               -> Array[int] (deterministic build order)
##               catalog_view()              -> Array[Dictionary] {id, name, kind, radius_km}
##               has(id)                     -> bool
##               body_name(id)               -> String
##               color(id)                   -> Color
##               radius_km(id)               -> float
##               is_star(id)                 -> bool
##               texture_key(id)             -> String  (M10; "" = no texture)
##               axial_tilt_deg(id)          -> float   (M10; 0 = none reported)
##               spin_period_hr(id)          -> float   (M10; signed, 0 = no spin)
##   geometry    has_orbit_line(id)          -> bool
##               is_geocentric(id)           -> bool
##               orbit_parent(id)            -> int (-1 when the body has none)
##               orbit_line_points(id, n)    -> PackedVector3Array (closed loop, km, orbit frame)
##   layers      layer_of(id)                -> "planets" | "moons" | "spacecraft"
##
## `SolarSystem3D` talks ONLY to this interface — the scene never calls
## `mock_ephemeris.gd` for data any more (the preload survives for the J2000
## constant alone). Swapping in the backend provider is a constructor argument
## away; no scene code changes (the §11 goal).
##
## No `class_name` on purpose (internal, reached via preload/load — the
## headless global-script-class cache is empty anyway; same convention as the
## M6 time providers).
##
## Quirk note: every Mock data accessor is static EXCEPT `window(id)`, which is
## an INSTANCE method with a lazy `_windows` cache. This provider therefore
## keeps exactly one Mock instance, so windows are built once and shared —
## the cache semantics the interface promises.

const MockScript := preload("res://scripts/mock_ephemeris.gd")

const LAYER_PLANETS := "planets"
const LAYER_MOONS := "moons"
const LAYER_SPACECRAFT := "spacecraft"

var _mock # the single Mock instance owning the lazy window cache

func _init() -> void:
	_mock = MockScript.new()

# --- ephemeris ---------------------------------------------------------------

## Heliocentric state [x, y, z, vx, vy, vz] (km, km/s). Unknown ids get zeros
## instead of a crash: Mock's dictionaries are indexed without bounds checks,
## and the M8 mission flow renders catalog-external bodies from static states
## it fetched itself — the provider must never be the failure point.
func state_at(id: int, jd: float) -> PackedFloat64Array:
	if not has(id):
		var out := PackedFloat64Array()
		out.resize(6)
		return out
	return MockScript.state_at(id, jd)

## True when this provider can answer `state_at` for the id — the mock answers
## every catalog body (analytic Kepler), unknown ids answer six zeros, which
## the scene's position chain treats as "not found" and serves from the scene
## provider (the same contract the backend provider's window-backed version
## fulfils, D87). The `jd` parameter is unused: the mock's answer never
## depends on whether a window exists.
func state_found(id: int, _jd: float) -> bool:
	return has(id)

## `window_snapshot`-layout snapshot (D37/D40), cached by the inner Mock
## instance (see the quirk note above).
func window(id: int) -> Dictionary:
	if not has(id):
		return {"found": false, "count": 0, "times": PackedFloat64Array(),
			"states": PackedFloat64Array(), "start_jd": null, "stop_jd": null}
	return _mock.window(id)

# --- catalog -----------------------------------------------------------------

func catalog_ids() -> Array:
	return MockScript.ORDER.duplicate()

func catalog_view() -> Array:
	var out := []
	for id in MockScript.ORDER:
		out.append({
			"id": id,
			"name": MockScript.body_name(id),
			"kind": _mock_kind(id),
			"radius_km": MockScript.radius_km(id),
		})
	return out

func has(id: int) -> bool:
	return MockScript.BODIES.has(id)

func body_name(id: int) -> String:
	return MockScript.body_name(id)

func color(id: int) -> Color:
	return MockScript.color(id)

func radius_km(id: int) -> float:
	return MockScript.radius_km(id)

func is_star(id: int) -> bool:
	return id == MockScript.SUN

# --- M10 physical fields (texture / tilt / spin) -------------------------------

## Texture stem for the body ("" = the set has no map for it — the scene falls
## back to the palette colour, D3). Unknown ids answer "" (never crash).
func texture_key(id: int) -> String:
	return MockScript.texture_key(id)

## Axial tilt in degrees (0 = none reported — renders untilted). Signed spin
## period in hours (negative = retrograde; Venus and Uranus).
func axial_tilt_deg(id: int) -> float:
	return MockScript.axial_tilt_deg(id)

func spin_period_hr(id: int) -> float:
	return MockScript.spin_period_hr(id)

# --- geometry ----------------------------------------------------------------

func has_orbit_line(id: int) -> bool:
	return MockScript.has_orbit_line(id)

func is_geocentric(id: int) -> bool:
	return MockScript.is_geocentric(id)

func orbit_parent(id: int) -> int:
	if not is_geocentric(id):
		return -1
	return MockScript.orbit_parent(id)

func orbit_line_points(id: int, n: int) -> PackedVector3Array:
	if not has_orbit_line(id):
		return PackedVector3Array()
	return MockScript.orbit_line_points(id, n)

# --- layers ------------------------------------------------------------------

## Mock has no `kind` field; the layer is derived the same way the backend
## derives it from catalog kinds: the Moon is the only moon, the Sun and the
## orbiting planets/barycentre are the planets layer, everything else without
## a closed orbit (Voyager 1's open drift) is spacecraft.
func layer_of(id: int) -> String:
	if id == MockScript.MOON:
		return LAYER_MOONS
	if is_star(id):
		return LAYER_PLANETS
	if not has(id) and id < 0:
		# Horizons convention: negative ids are spacecraft (the mock catalog
		# has no other negative bodies) — keeps the layer verdict consistent
		# with the backend provider's for catalog-EXTERNAL ids.
		return LAYER_SPACECRAFT
	if not has_orbit_line(id):
		return LAYER_SPACECRAFT
	return LAYER_PLANETS

## Catalog-kind string for the browser listing (mirrors the backend's
## snake_case kinds as closely as the mock data allows).
func _mock_kind(id: int) -> String:
	if is_star(id):
		return "star"
	if id == MockScript.MOON:
		return "moon"
	if not has_orbit_line(id):
		return "spacecraft"
	return "planet"