extends Node
class_name TimeController
## M6 simulation clock (docs/architecture.md §5 "Time"): a JD-based clock that owns the
## sim instant and pushes it into the scene via `time_changed(jd)`; the
## SolarSystem3D scene connects that signal to its `set_time_jd()` and never
## needs to know how time was produced (scrub, speed, or wall clock).
##
## Time source (D57 — Rust owns the time model): every calendar/unix
## conversion goes through an injectable *time provider*. Two ship:
##   - BackendTimeProvider: delegates to the STATIC SolvisBackend functions
##     (the Rust civil-date algorithm, solvis-core/src/time.rs). Chosen
##     automatically when the GDExtension is registered. The conversions are
##     static class methods, so using them spawns NO Horizons worker and
##     touches NO disk cache.
##   - MockTimeProvider: the backend-free fallback. It borrows a DIFFERENT
##     owner — the engine's own UTC `Time` datetime API (probe-verified, W3) —
##     rather than re-implementing the civil-date algorithm, so the mock-first
##     invariant (D49) holds for time just as it does for state.
## The controller never re-implements calendar arithmetic; it owns only the
## *policy* constants (opening epoch, window, speed ladder) plus the
## advance / clamp / emit logic.
##
## Model:
##   - `_jd` is a float64 Julian Date — the single source of truth for the
##     render instant. Advancing: `_jd += speed * delta / SECS_PER_DAY` (sim
##     days per real second), clamped to the default simulation window
##     [1960-01-01, 2035-01-01] (D2 — beyond-range lazy fetching is an M8/M9
##     concern; for now the clock stops at the edges).
##   - Paused (the default — deterministic J2000 opening view, and it keeps
##     the m5/m6 harnesses frame-stable): `_process` emits nothing.
##   - Speed presets 1× … 10⁷× (D55): 1× = real time, 10⁷× ≈ 115.7
##     sim days per real second.
##   - Real-time mode (D54): `_jd` tracks the system wall clock —
##     `Time.get_unix_time_from_system()` is UTC, and UTC ≈ TDB to within
##     ~70 s at this epoch, far below the 1-day planet / 1-hour moon sample
##     grids. A `VEC_DELTA_T` correction is deferred; recorded in PLAN.md
##     (Future improvements).
##
## Emission discipline (D55): `time_changed` fires ONLY when the instant
## actually changes (play/scrub/real-time), so a paused clock is silent and
## the scene stays byte-stable for the headless harnesses.

signal time_changed(jd: float)
## M11: fired whenever the playback speed multiplier changes (set_speed) —
## the scene re-evaluates its window policy tiers (span/step per body) right
## away instead of waiting for its revalidation tick. Emission discipline
## mirrors time_changed: only on an actual set (D55 — a harness that pins
## the speed never hears a spurious announcement).
signal speed_changed(mult: float)

const MockTimeProviderScript := preload("res://scripts/mock_time_provider.gd")
const BackendProviderPath := "res://scripts/backend_time_provider.gd"

## Opening instant: J2000 = 2000-01-01 12:00 UT (the deterministic default;
## matches mock_ephemeris.J2000 so the scene + harnesses agree to the second).
const J2000 := 2451545.0
## Seconds per day — the controller's advance arithmetic (sim days/real second).
const SECS_PER_DAY := 86400.0
## Default simulation window (D2), mirroring time.rs DEFAULT_START/END.
const WINDOW_START := "1960-01-01"
const WINDOW_END := "2035-01-01"

## Speed ladder 1× … 10⁷× (D55). Index 0 = real time.
const SPEED_PRESETS := [1.0, 10.0, 100.0, 1000.0, 10000.0, 100000.0, 1000000.0, 10000000.0]

var _provider # injected, or auto-selected in _init (see below)
var _jd := J2000 # opening instant
var _speed := 1.0
var _paused := true # deterministic opening state (harnesses + smoke test)
var _realtime := false
var _min_jd := 0.0 # provider.date_to_jd(WINDOW_START), computed in _init
var _max_jd := 0.0 # provider.date_to_jd(WINDOW_END), computed in _init

func _init(provider = null) -> void:
	if provider != null:
		_provider = provider
	else:
		# Auto-select: the Rust statics when the GDExtension is registered,
		# else the engine-Time mock. The backend provider is runtime-LOADED
		# (never preloaded) so a missing extension cannot break compilation —
		# and because its conversions are static methods (no `#[init]` worker),
		# the whole clock stays side-effect-free either way (D49).
		if ClassDB.class_exists("SolvisBackend"):
			_provider = load(BackendProviderPath).new()
		else:
			_provider = MockTimeProviderScript.new()
	_min_jd = _provider.date_to_jd(WINDOW_START)
	_max_jd = _provider.date_to_jd(WINDOW_END)

func _process(delta: float) -> void:
	if _realtime:
		# Wall clock -> JD, re-synced every frame (D54: UTC ≈ TDB here).
		var jd = _provider.unix_to_jd(Time.get_unix_time_from_system()) # untyped: _provider is a Variant, `:=` cannot infer
		if jd != _jd:
			_jd = clampf(jd, _min_jd, _max_jd)
			time_changed.emit(_jd)
	elif not _paused:
		_advance(delta)

## Advance by `delta` real seconds at the current speed (also callable
## directly with a synthetic delta — the m6 harness drives it that way for
## deterministic checks). Clamped to the window; emits once.
func _advance(delta: float) -> void:
	var next := _jd + _speed * delta / SECS_PER_DAY
	_jd = clampf(next, _min_jd, _max_jd)
	time_changed.emit(_jd)

func current_jd() -> float:
	return _jd

## Human-readable instant (`YYYY-MM-DD HH:MM:SS` UT) for the UI label.
func date_string() -> String:
	return _provider.format_datetime(_jd)

func window_bounds() -> Array:
	return [_min_jd, _max_jd]

func is_paused() -> bool:
	return _paused

func play() -> void:
	_paused = false

func pause() -> void:
	_paused = true

## Flip paused/playing; returns the new state ("now playing").
func toggle_paused() -> bool:
	_paused = not _paused
	return not _paused

func speed() -> float:
	return _speed

func set_speed(mult: float) -> void:
	if mult == _speed:
		return # no announcement for a no-op set (D55 discipline)
	_speed = mult
	speed_changed.emit(mult)

## User-facing set: clamp into the window and announce (the scrub paths).
func set_jd(jd: float) -> void:
	_jd = clampf(jd, _min_jd, _max_jd)
	time_changed.emit(_jd)

## Adopt an instant WITHOUT clamping or emitting — used by the scene's
## `set_time_jd()` so direct writes (harnesses, future camera-rig travel)
## keep the clock in step without a feedback loop.
func sync_jd(jd: float) -> void:
	_jd = jd

## Parse `YYYY-MM-DD` and scrub to it; false when the date does not parse
## (the UI layer adds month/day RANGE checks on top — time.rs parity here).
func set_date(date: String) -> bool:
	var jd = _provider.date_to_jd(date) # untyped: _provider is a Variant, `:=` cannot infer
	if jd < 0.0:
		return false
	set_jd(jd)
	return true

## Real-time mode: follow the system wall clock (D54). Speed/pause are
## meaningless while engaged — the UI disables them; the controller simply
## ignores them in `_process`.
func enter_realtime() -> void:
	_realtime = true
	var jd = _provider.unix_to_jd(Time.get_unix_time_from_system()) # untyped: _provider is a Variant
	_jd = clampf(jd, _min_jd, _max_jd)
	time_changed.emit(_jd)

func exit_realtime() -> void:
	_realtime = false

func is_realtime() -> bool:
	return _realtime

## One-shot jump to the wall clock (the "Now" button) — works in any mode.
func jump_to_now() -> void:
	set_jd(_provider.unix_to_jd(Time.get_unix_time_from_system()))

## --- conversion passthroughs -------------------------------------------------
## The UI panel (and any future consumer) drives these through `controller`,
## so it never needs its own time-model reference — the provider is the single
## owner of the conversions (D57).

## Calendar `YYYY-MM-DD` -> Julian Date; -1.0 on a parse failure.
func date_to_jd(date: String) -> float:
	return _provider.date_to_jd(date)

## Julian Date -> `YYYY-MM-DD HH:MM:SS` UT.
func format_datetime(jd: float) -> String:
	return _provider.format_datetime(jd)
