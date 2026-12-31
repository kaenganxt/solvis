extends RefCounted
## M11 window policy — the pure-function brain behind automatic trajectory
## fetching (M11 plan, Phase 2). No Godot deps beyond the language basics:
## every function here is `static` and side-effect free, so the m11 harness
## tests the tier maths without a scene, a clock or a session.
##
## The policy maps (playback speed, current instant, body step class) to a
## GRID-ALIGNED window cell `(t0, t1, step)`:
##
##   - Playback speed picks a TIER (coarser windows at higher speeds — the
##     change request's "higher playback speeds can work with higher
##     trajectory time intervals"):
##         speed <= 1e3   ->  14 d span   planets 1d   moons 1h   spacecraft 10m
##         1e3 < speed <= 1e5 -> 60 d span   planets 1d   moons 1h   spacecraft 1h
##         speed > 1e5    ->  365 d span  planets 1d   moons 1d   spacecraft 1d
##   - A SAMPLE CAP (2000) coarsens the step one ladder rung at a time while
##     the sample count would exceed it — a safety valve against absurd
##     payloads (14 d @ 10m = 2016 samples -> 1h).
##   - The cell bounds snap to a FIXED GRID per tier: k = floor((jd + pad) /
##     span), t0 = k·span − pad, t1 = t0 + span, pad = span/8. Every request
##     inside one cell carries byte-identical bounds, so the worker's
##     map-dedupe (`contains(start) && contains(stop)`) and the exact-key
##     DiskCache hit serve repeats with ZERO network — this is the mechanism
##     that bounds Horizons API requests (M11 goal: "the on-disk cache must
##     visibly limit API requests"). Span is always a whole multiple of the
##     step, so a fetched window's samples land exactly on both bounds and
##     the dedupe check passes on revisits.
##
## Grid note (deviation from the plan's literal formula, recorded here): the
## plan snapped `t0 = floor(jd/span)·span − pad`, which leaves a pad-wide
## strip at each cell's tail where `jd` falls OUTSIDE the cell's own bounds.
## Shifting the INDEX by pad — `k = floor((jd + pad)/span)` — closes that
## strip: `jd` now always lies in `[t0, t1)`, and the pad still offsets the
## grid (the back-look the plan wanted). Same determinism, no uncovered strip.
##
## `covers()` mirrors the Rust-side validity epsilon (EphemerisWindow::
## contains, 1e-9 d) exactly, so the scene's visibility verdict and the
## backend's `state_at` found flag agree to the bit — a body is never
## visible while the backend would answer found:false (and vice versa).
##
## Style note: every local carries an EXPLICIT type — this build's `:=`
## cannot infer through the Variant returns this module's dictionary-heavy
## static calls produce (AGENTS.md §4 quirk), and the editor treats the
## inference warning as an error.

const STEP_LADDER := ["10m", "1h", "1d"] # fine -> coarse (the STEP_SIZE ladder)
const SAMPLE_CAP := 2000.0 # coarsen one rung above this many samples
const PAD_FRACTION := 0.125 # cell pad = span / 8 (grid offset + back-look)
const COVER_EPS := 1e-9 # days (~0.086 ms) — mirrors Rust's contains() epsilon

## Tier bounds: speed <= 1e3 -> tier 0, <= 1e5 -> tier 1, else tier 2.
const TIER_SPEEDS := [1000.0, 100000.0]

## Per-tier window policy (span in days + the STEP_SIZE per step class).
## The step strings are the backend StepPolicy ladder (D30/D58); the sample
## cap in step_for() may coarsen them at request time.
const TIERS := [
	{"span": 14.0, "planet": "1d", "moon": "1h", "spacecraft": "10m"},
	{"span": 60.0, "planet": "1d", "moon": "1h", "spacecraft": "1h"},
	{"span": 365.0, "planet": "1d", "moon": "1d", "spacecraft": "1d"},
]

## Tier index for a playback-speed multiplier (0/1/2 — see TIER_SPEEDS).
static func tier_for(speed: float) -> int:
	if speed <= float(TIER_SPEEDS[0]):
		return 0
	if speed <= float(TIER_SPEEDS[1]):
		return 1
	return 2

## The tier's window span in days.
static func span_days(tier: int) -> float:
	var t: Dictionary = TIERS[tier]
	return float(t["span"])

## A STEP_SIZE string -> days ("10m" -> 10/1440, "1h" -> 1/24, "1d" -> 1).
## Unknown units read as days — the ladder never emits them; this keeps a
## typo a graceful wrong answer instead of a crash.
static func step_days(step: String) -> float:
	var amount: float = float(step.substr(0, step.length() - 1))
	var unit: String = step.substr(step.length() - 1, 1)
	match unit:
		"d":
			return amount
		"h":
			return amount / 24.0
		"m":
			return amount / 1440.0
		"s":
			return amount / 86400.0
	return amount

## The STEP_SIZE for a tier + step class, after the sample cap: coarsen one
## ladder rung at a time while span/step would exceed SAMPLE_CAP (e.g. the
## 14 d tier's spacecraft 10m -> 1h at 2016 samples). Already-coarsest steps
## stay put — the cap never invents a finer rung.
static func step_for(tier: int, step_class: String) -> String:
	var t: Dictionary = TIERS[tier]
	var span: float = float(t["span"])
	var step: String = String(t[step_class])
	var guard: int = 0
	while span / step_days(step) > SAMPLE_CAP and guard < STEP_LADDER.size():
		var idx: int = STEP_LADDER.find(step)
		if idx < 0 or idx >= STEP_LADDER.size() - 1:
			break # off-ladder or already coarsest
		step = String(STEP_LADDER[idx + 1])
		guard += 1
	return step

## The grid-aligned cell for `jd` at playback `speed`, for step class
## "planet" | "moon" | "spacecraft". Returns {t0, t1, step, tier, span}
## (all floats except step/tier). Deterministic: the same (jd, speed, class)
## always yields byte-identical bounds — the cache-key contract.
static func window_for(jd: float, speed: float, step_class: String) -> Dictionary:
	var tier: int = tier_for(speed)
	var span: float = span_days(tier)
	var pad: float = span * PAD_FRACTION
	var k: float = floor((jd + pad) / span)
	var t0: float = k * span - pad
	var t1: float = t0 + span
	var step: String = step_for(tier, step_class)
	return {"t0": t0, "t1": t1, "step": step, "tier": tier, "span": span}

## Whether `jd` lies inside a window's sampled range — the EXACT mirror of
## the Rust-side EphemerisWindow::contains (same 1e-9 epsilon, same
## inclusive edges), so the scene's hide/show verdict and the backend's
## state_at found flag can never disagree. start/stop are the snapshot's
## first/last sample JDs.
static func covers(start_jd: float, stop_jd: float, jd: float) -> bool:
	return start_jd - COVER_EPS <= jd and jd <= stop_jd + COVER_EPS

## Whether a cached window (window_snapshot layout: {found, count,
## start_jd, stop_jd, ...}) is FINE ENOUGH for the current tier + step
## class: its cadence (span / (count − 1) days) must be finer than or equal
## to the tier's step (a 1.01 slack absorbs sample-grid rounding and the
## odd clipped sample). A coarser cached window (e.g. a 1 d moon window
## left over from a 10^7x session while playback dropped to 1x) fails this
## and the scene refetches at the finer cadence. Fewer than 2 samples: not
## good enough by definition.
static func step_ok(snapshot: Dictionary, tier: int, step_class: String) -> bool:
	var count: int = int(snapshot["count"])
	if count < 2:
		return false
	var lo: float = float(snapshot["start_jd"])
	var hi: float = float(snapshot["stop_jd"])
	var cached: float = (hi - lo) / float(count - 1)
	var want: float = step_days(step_for(tier, step_class))
	return cached <= want * 1.01 + 1e-9
