extends RefCounted
## Mock time provider — the backend-free fallback for the M6 simulation clock.
## No class_name on purpose: this is an internal implementation detail reached
## via preload/load (the global-script-class cache is empty for headless runs
## anyway), and keeping it anonymous means a project scan never has to compile
## it against anything optional.
##
## Rust owns the civil-date ALGORITHM (solvis-core/src/time.rs, exposed as the
## static SolvisBackend conversions, D57); this provider deliberately does NOT
## re-implement it. Instead it borrows a DIFFERENT owner — the engine's own
## `Time` datetime API — which Godot 4.8 resolves in UTC (probe-verified, W3:
## `get_datetime_dict_from_unix_time` / `get_unix_time_from_datetime_dict` do
## no timezone conversion, and the system here is CET = UTC+1, so the results
## were discriminating). That keeps the mock-first invariant (D49): the scene
## and harnesses run with no SolvisBackend, no worker thread, no disk cache.
##
## The two unix<->JD helpers are one-line arithmetic (not an algorithm), so
## they live here directly. Every method matches the Rust anchors the m6
## harness cross-checks against (J2000, the leap day, the 10 957-day offset,
## and the pre-epoch rounding cases).

const JD_UNIX_EPOCH := 2440587.5 # 1970-01-01 00:00 UT
const SECS_PER_DAY := 86400.0

## Calendar `YYYY-MM-DD` (UT midnight) -> Julian Date; -1.0 on a parse failure.
## Format strictness mirrors the Rust side (trim, exactly three dash-separated
## all-digit parts); like Rust, month/day RANGES are not validated here — the
## UI layer adds those range checks for UX (see ui_time_panel.gd).
func date_to_jd(date: String) -> float:
	var s := date.strip_edges() # 4.8 String has strip_edges(), not strip()
	var parts := s.split("-")
	if parts.size() != 3:
		return -1.0
	if not _is_uint(parts[0]) or not _is_uint(parts[1]) or not _is_uint(parts[2]):
		return -1.0
	var dt := {
		"year": int(parts[0]), "month": int(parts[1]), "day": int(parts[2]),
		"hour": 0, "minute": 0, "second": 0,
	}
	# Engine datetime->unix is UTC-based (probe-verified), so midnight UT maps
	# to the exact unix stamp Rust's from_calendar produces.
	var unix := Time.get_unix_time_from_datetime_dict(dt)
	return JD_UNIX_EPOCH + unix / SECS_PER_DAY

## Julian Date -> calendar `YYYY-MM-DD` (UT midnight); "" when not finite.
func jd_to_date(jd: float) -> String:
	if !is_finite(jd):
		return ""
	var unix := (jd - JD_UNIX_EPOCH) * SECS_PER_DAY
	var dt: Dictionary = Time.get_datetime_dict_from_unix_time(int(round(unix)))
	return "%04d-%02d-%02d" % [dt["year"], dt["month"], dt["day"]]

## Julian Date -> `YYYY-MM-DD HH:MM:SS` UT (seconds rounded to nearest), the
## same wire format Rust's to_calendar_dt emits (D32); "" when not finite.
func format_datetime(jd: float) -> String:
	if !is_finite(jd):
		return ""
	var unix := (jd - JD_UNIX_EPOCH) * SECS_PER_DAY
	var secs := int(round(unix)) # Godot round() is half-away-from-zero == Rust f64::round
	var dt: Dictionary = Time.get_datetime_dict_from_unix_time(secs)
	return "%04d-%02d-%02d %02d:%02d:%02d" % [dt["year"], dt["month"], dt["day"],
		dt["hour"], dt["minute"], dt["second"]]

## Unix seconds <-> Julian Date (one-line arithmetic, mirrors the Rust pair).
func unix_to_jd(secs: float) -> float:
	return JD_UNIX_EPOCH + secs / SECS_PER_DAY

func jd_to_unix(jd: float) -> float:
	return (jd - JD_UNIX_EPOCH) * SECS_PER_DAY

## All-digit non-negative integer check (stricter than Rust's parse::<i64>,
## which would accept a sign — the UI never feeds one, and the harness only
## uses valid dates).
static func _is_uint(part: String) -> bool:
	if part.is_empty():
		return false
	for i in part.length():
		var c := part[i]
		if c < "0" or c > "9":
			return false
	return true
