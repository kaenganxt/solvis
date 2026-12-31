extends RefCounted
class_name MockEphemeris
## Synthetic ephemeris data for the M5 rendering pipeline ("verified with
## mock/static data first", CHANGELOG.md M5).
##
## No network, no Rust: analytic Keplerian orbits with real-ish semimajor
## axes, periods, phases and inclinations (J2000 epoch). The public shapes
## deliberately mirror the Rust backend so a later milestone can swap this
## for `SolvisBackend` windows without touching the scene:
##
##   state_at(id, jd)  -> PackedFloat64Array [x, y, z, vx, vy, vz]  (km, km/s)
##   window(id)        -> {found, count, times, states, start_jd, stop_jd}
##                        (same layout as `window_snapshot`, D37/D40)
##   orbit_points(id, jd0, jd1, n) -> PackedVector3Array (km, heliocentric)
##
## Mock simplifications (documented, to be replaced by real data):
##   - orbits are Kepler ellipses in the ecliptic plane frame, each rotated
##     about the X node line by its inclination;
##   - the Moon is Earth + a geocentric Kepler orbit (no full 3-body);
##   - EMB is its own near-Earth ellipse (barycentre subtleties ignored);
##   - Voyager 1 is a straight-line heliocentric drift (not hyperbolic);
##   - the Sun is fixed at the origin.

const J2000 := 2451545.0
const KM_PER_AU := 149597870.7

## Mirror of solvis-core `BodyId` constants (catalog.rs).
const SUN := 10
const MERCURY := 199
const VENUS := 299
const EMB := 3
const EARTH := 399
const MOON := 301
const MARS := 499
const JUPITER := 599
const SATURN := 699
const URANUS := 799
const NEPTUNE := 899
const PLUTO := 999
const VOYAGER1 := -31

## Deterministic render order (Dictionary iteration order is not guaranteed).
## EMB (id 3, Earth–Moon barycenter) is deliberately NOT listed: it is a
## reference point, not a body — the selectable catalog excludes it (its
## BODIES entry stays as harmless data).
const ORDER := [SUN, MERCURY, VENUS, EARTH, MOON, MARS, JUPITER, SATURN, URANUS, NEPTUNE, PLUTO, VOYAGER1]

## id -> catalogue entry. a_km/e/period_days/phase0/incl_deg are approximate
## J2000 values; phase0 is the mean anomaly at J2000 (radians). The colour
## triplets mirror solvis-gdext `color_for()` (D3 procedural palette) so the
## mock render is identical to what real data will produce.
##
## M10 physical fields (mirrored from the recorded Horizons OBJ_DATA fixtures,
## ±0.01 h spin precision — the same values `catalog.rs` bakes, so a live
## refresh never jumps the rendered spin): tilt_deg = axial tilt in degrees
## (Pluto's fixture reports no obliquity -> 0), spin_hr = sidereal spin period
## in HOURS, signed (negative = retrograde: Venus and Uranus), texture_key =
## stem of the Solar System Scope texture in `game/assets/textures/` (CC BY
## 4.0 — see CREDITS.md; "" where the set has no texture: Pluto, Voyager 1 —
## those render the palette colour, D3).
const BODIES := {
	SUN: {
		"name": "Sun", "radius_km": 696000.0,
		"color_r": 1.0, "color_g": 0.85, "color_b": 0.3,
		"tilt_deg": 7.25, "spin_hr": 609.12, "texture_key": "sun",
	},
	MERCURY: {
		"name": "Mercury", "radius_km": 2439.7,
		"color_r": 0.7, "color_g": 0.7, "color_b": 0.65,
		"a_km": 5.79e7, "e": 0.206, "period_days": 87.97, "phase0": 0.5, "incl_deg": 7.0,
		"tilt_deg": 2.11, "spin_hr": 1407.5122, "texture_key": "mercury",
	},
	VENUS: {
		"name": "Venus", "radius_km": 6051.8,
		"color_r": 0.9, "color_g": 0.75, "color_b": 0.45,
		"a_km": 1.082e8, "e": 0.0068, "period_days": 224.7, "phase0": 2.2, "incl_deg": 3.4,
		"tilt_deg": 177.3, "spin_hr": -5832.54, "texture_key": "venus",
	},
	EMB: {
		"name": "EMB", "radius_km": 6371.0,
		"color_r": 0.55, "color_g": 0.55, "color_b": 0.65,
		"a_km": 1.4945e8, "e": 0.0167, "period_days": 365.26, "phase0": 1.02, "incl_deg": 0.0,
	},
	EARTH: {
		"name": "Earth", "radius_km": 6371.0,
		"color_r": 0.3, "color_g": 0.55, "color_b": 1.0,
		"a_km": 1.496e8, "e": 0.0167, "period_days": 365.256, "phase0": 1.0, "incl_deg": 0.0,
		"tilt_deg": 23.4392911, "spin_hr": 23.93447, "texture_key": "earth",
	},
	MOON: {
		"name": "Moon", "radius_km": 1737.4,
		"color_r": 0.8, "color_g": 0.8, "color_b": 0.75,
		# Geocentric elements (relative to Earth, not heliocentric).
		"a_km": 384400.0, "e": 0.055, "period_days": 27.32, "phase0": 0.0, "incl_deg": 5.1,
		"tilt_deg": 6.67, "spin_hr": 655.72, "texture_key": "moon",
	},
	MARS: {
		"name": "Mars", "radius_km": 3389.6,
		"color_r": 0.9, "color_g": 0.45, "color_b": 0.25,
		"a_km": 2.28e8, "e": 0.0934, "period_days": 687.0, "phase0": 3.7, "incl_deg": 1.85,
		"tilt_deg": 25.19, "spin_hr": 24.623, "texture_key": "mars",
	},
	JUPITER: {
		"name": "Jupiter", "radius_km": 69911.0,
		"color_r": 0.85, "color_g": 0.7, "color_b": 0.5,
		"a_km": 7.785e8, "e": 0.048, "period_days": 4333.0, "phase0": 5.1, "incl_deg": 1.3,
		"tilt_deg": 3.13, "spin_hr": 9.9251, "texture_key": "jupiter",
	},
	SATURN: {
		"name": "Saturn", "radius_km": 58232.0,
		"color_r": 0.95, "color_g": 0.85, "color_b": 0.5,
		"a_km": 1.4335e9, "e": 0.054, "period_days": 10755.0, "phase0": 0.3, "incl_deg": 2.5,
		"tilt_deg": 26.73, "spin_hr": 10.6562, "texture_key": "saturn",
	},
	URANUS: {
		"name": "Uranus", "radius_km": 55513.0,
		"color_r": 0.6, "color_g": 0.85, "color_b": 0.9,
		"a_km": 2.867e9, "e": 0.047, "period_days": 30680.0, "phase0": 4.4, "incl_deg": 0.77,
		"tilt_deg": 97.77, "spin_hr": -17.24, "texture_key": "uranus",
	},
	NEPTUNE: {
		"name": "Neptune", "radius_km": 60624.0,
		"color_r": 0.3, "color_g": 0.4, "color_b": 0.95,
		"a_km": 4.495e9, "e": 0.011, "period_days": 60190.0, "phase0": 2.9, "incl_deg": 1.77,
		"tilt_deg": 28.32, "spin_hr": 16.11, "texture_key": "neptune",
	},
	PLUTO: {
		"name": "Pluto", "radius_km": 1188.5,
		"color_r": 0.75, "color_g": 0.6, "color_b": 0.5,
		"a_km": 5.906e9, "e": 0.249, "period_days": 90560.0, "phase0": 6.0, "incl_deg": 17.8,
		# The fixture reports no obliquity for Pluto -> tilt 0 (renders untilted);
		# the texture set has no Pluto map -> palette colour (D3).
		"tilt_deg": 0.0, "spin_hr": 153.2934, "texture_key": "",
	},
	VOYAGER1: {
		"name": "Voyager 1", "radius_km": 0.1,
		"color_r": 0.5, "color_g": 0.9, "color_b": 0.5, # spacecraft palette colour
		# Straight-line drift: p0 (km) + v (km/s) * (jd - J2000) * 86400 s.
		"p0": [1.2e8, 4.0e7, 0.0], "v_kms": [11.7, 2.0, 0.5],
	},
}

## Sample window length for `window()` (days) and per-kind step (days),
## mirroring the backend StepPolicy (planets 1 d, moons 1 h, spacecraft 10 m).
const WINDOW_DAYS := 400.0
const STEP_PLANET_DAYS := 1.0
const STEP_MOON_DAYS := 1.0 / 24.0
const STEP_SPACECRAFT_DAYS := 1.0 / 144.0

var _windows := {} # id -> snapshot dict (built lazily)

## Heliocentric state vector [x, y, z, vx, vy, vz] (km, km/s) at Julian date
## `jd`. Pure function of the mock elements.
static func state_at(id: int, jd: float) -> PackedFloat64Array:
	if id == SUN:
		var out := PackedFloat64Array()
		out.resize(6) # all zeros: the Sun sits at the origin
		return out
	if id == MOON:
		return _moon_state(jd)
	if id == VOYAGER1:
		return _voyager_state(jd)
	var info: Dictionary = BODIES[id]
	return kepler_state(
		info["a_km"], info["e"], info["period_days"], info["phase0"],
		deg_to_rad(info["incl_deg"]), jd)

## Earth + geocentric lunar orbit (mock 3-body).
static func _moon_state(jd: float) -> PackedFloat64Array:
	var earth := kepler_state(
		BODIES[EARTH]["a_km"], BODIES[EARTH]["e"], BODIES[EARTH]["period_days"],
		BODIES[EARTH]["phase0"], deg_to_rad(BODIES[EARTH]["incl_deg"]), jd)
	var geo := kepler_state(
		BODIES[MOON]["a_km"], BODIES[MOON]["e"], BODIES[MOON]["period_days"],
		BODIES[MOON]["phase0"], deg_to_rad(BODIES[MOON]["incl_deg"]), jd)
	var out := PackedFloat64Array()
	out.resize(6)
	for i in 6:
		out[i] = earth[i] + geo[i]
	return out

## Straight-line heliocentric drift (mock spacecraft trajectory).
static func _voyager_state(jd: float) -> PackedFloat64Array:
	var info: Dictionary = BODIES[VOYAGER1]
	var dt_s := (jd - J2000) * 86400.0
	var p0: Array = info["p0"]
	var v: Array = info["v_kms"]
	var out := PackedFloat64Array()
	out.resize(6)
	for i in 3:
		out[i] = p0[i] + v[i] * dt_s
		out[i + 3] = v[i]
	return out

## Analytic Kepler state: solves E - e sin E = M (Newton, f64) and returns
## position + velocity in the ecliptic frame (orbit rotated about the X node
## line by `incl_rad`). `phase0` is the mean anomaly at J2000.
static func kepler_state(a_km: float, e: float, period_days: float, phase0: float, incl_rad: float, jd: float) -> PackedFloat64Array:
	var n := TAU / (period_days * 86400.0) # mean motion (rad/s)
	# `jd - J2000` is in DAYS but `n` is rad/s — convert (this was the M5
	# harness's 10 977 km seam bug: orbits ran 86 400x too slow).
	var M := fposmod(n * (jd - J2000) * 86400.0 + phase0, TAU)
	var E := M # seed; e <= 0.25 here, Newton converges in a few iterations
	# NOTE: this build's parser rejects `_` as a loop variable name, hence `i`.
	for i in 64:
		var f := E - e * sin(E) - M
		var fp := 1.0 - e * cos(E)
		var dE := f / fp
		E -= dE
		if absf(dE) < 1e-10:
			break
	var cE := cos(E)
	var sE := sin(E)
	var sq := sqrt(1.0 - e * e)
	# Perifocal position/velocity (focus at origin).
	var xp := a_km * (cE - e)
	var yp := a_km * sq * sE
	var Edot := n / (1.0 - e * cE)
	var vxp := -a_km * sE * Edot
	var vyp := a_km * sq * cE * Edot
	# Inclination: rotate (y, z) components about the X axis.
	var ci := cos(incl_rad)
	var si := sin(incl_rad)
	var out := PackedFloat64Array()
	out.resize(6)
	out[0] = xp
	out[1] = yp * ci
	out[2] = yp * si
	out[3] = vxp
	out[4] = vyp * ci
	out[5] = vyp * si
	return out

## `n` sample positions (km, heliocentric) over [jd0, jd1] inclusive. A general
## state sampler (the Moon here is Earth + lunar orbit, so its heliocentric path
## is an open epicycle). Orbit *lines* use `orbit_line_points` below instead.
static func orbit_points(id: int, jd0: float, jd1: float, n: int) -> PackedVector3Array:
	var out := PackedVector3Array()
	out.resize(n)
	for i in n:
		var t := jd0 + (jd1 - jd0) * float(i) / float(n - 1)
		var st := state_at(id, t)
		out[i] = Vector3(st[0], st[1], st[2])
	return out

## Orbit-line shape for `id`: one CLOSED loop (first vertex == last) over a full
## orbital period, sampled in the frame that orbit belongs to (km):
##   - planets: heliocentric (Sun-centred) ellipse;
##   - the Moon: geocentric (Earth-centred) ellipse — the caller translates it
##     by the parent's current position via `orbit_parent`.
## Sampling the body's OWN Kepler elements (not `state_at`) is what makes the
## Moon's line close: `state_at(MOON)` includes Earth's motion, whose heliocentric
## path over one lunar month is an open ~700-unit epicycle.
static func orbit_line_points(id: int, n: int) -> PackedVector3Array:
	var info: Dictionary = BODIES.get(id, {})
	if info.is_empty():
		return PackedVector3Array() # unknown id: no elements, no orbit shape
	# Dictionary access yields a Variant; `:=` cannot infer through it, so the
	# type is spelled out (this build's parser rejects the inference otherwise).
	var period: float = info["period_days"]
	var out := PackedVector3Array()
	out.resize(n)
	for i in n:
		var t := J2000 + period * float(i) / float(n - 1)
		var st := kepler_state(info["a_km"], info["e"], period, info["phase0"],
			deg_to_rad(info["incl_deg"]), t)
		out[i] = Vector3(st[0], st[1], st[2])
	return out

## The Moon is the only body whose orbit is geocentric (Earth-centred); every
## other orbiting body is heliocentric. (Derive from the catalog `kind` field
## when swapping in real ephemeris data.)
static func is_geocentric(id: int) -> bool:
	return id == MOON

## Parent body a geocentric orbit is centred on (Earth for the Moon).
static func orbit_parent(id: int) -> int:
	return EARTH

## Snapshot in `window_snapshot` layout (D37/D40), built lazily and cached.
## Step follows the backend StepPolicy: planets 1 d, moons 1 h, spacecraft 10 m.
func window(id: int) -> Dictionary:
	if _windows.has(id):
		return _windows[id]
	var step := STEP_PLANET_DAYS
	if id == MOON:
		step = STEP_MOON_DAYS
	elif id == VOYAGER1:
		step = STEP_SPACECRAFT_DAYS
	var count := int(WINDOW_DAYS / step) + 1
	var times := PackedFloat64Array()
	var states := PackedFloat64Array()
	times.resize(count)
	states.resize(count * 6)
	for i in count:
		var jd := J2000 + float(i) * step
		var st := state_at(id, jd)
		times[i] = jd
		for c in 6:
			states[i * 6 + c] = st[c]
	var d := {
		"found": true,
		"count": count,
		"times": times,
		"states": states,
		"start_jd": J2000,
		"stop_jd": J2000 + WINDOW_DAYS * 86400.0 / 86400.0, # J2000 + WINDOW_DAYS (days)
	}
	_windows[id] = d
	return d

static func radius_km(id: int) -> float:
	# M10: guarded for unknown ids — the scene's provider fallbacks reach here
	# for catalog-external bodies (the OBJ_DATA add-by-ID path); an unguarded
	# BODIES index would crash the frame instead.
	var info: Dictionary = BODIES.get(id, {})
	return float(info.get("radius_km", 0.0))

static func body_name(id: int) -> String:
	var info: Dictionary = BODIES.get(id, {})
	return String(info.get("name", "ID %d" % id))

static func color(id: int) -> Color:
	var info: Dictionary = BODIES.get(id, {})
	if info.is_empty():
		# Unknown id: the external-body palette (mirrors the backend provider's
		# EXTERNAL_COLOR — the D3 spacecraft green).
		return Color(0.5, 0.9, 0.5, 1.0)
	return Color(info["color_r"], info["color_g"], info["color_b"], 1.0)

## M10 physical-field accessors (see the BODIES doc above). All guarded:
## missing fields read as 0 / "" so every caller stays nil-safe.
static func texture_key(id: int) -> String:
	var info: Dictionary = BODIES.get(id, {})
	return String(info.get("texture_key", ""))

static func axial_tilt_deg(id: int) -> float:
	var info: Dictionary = BODIES.get(id, {})
	return float(info.get("tilt_deg", 0.0))

static func spin_period_hr(id: int) -> float:
	var info: Dictionary = BODIES.get(id, {})
	return float(info.get("spin_hr", 0.0))

static func has_orbit_line(id: int) -> bool:
	# The Sun is fixed at the origin; Voyager 1's mock path is an open drift,
	# not a closed orbit — neither gets an orbit line.
	return id != SUN and id != VOYAGER1

static func orbital_period_days(id: int) -> float:
	var info: Dictionary = BODIES.get(id, {})
	return float(info.get("period_days", 0.0))
