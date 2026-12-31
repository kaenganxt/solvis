//! Data-model types shared by the ephemeris cache and the interpolator.
//!
//! - [`CacheKey`] identifies one exact Horizons VECTORS query (body, centre,
//!   window, step). Cache files and in-memory entries are keyed by it, so a
//!   hit is only possible for a *byte-identical* query — the safe default.
//! - [`EphemerisWindow`] owns a run of [`crate::ephemeris::EphemerisRecord`]
//!   samples plus the ability to evaluate the trajectory at any instant via
//!   [`crate::interp`].
//! - [`StepPolicy`] maps a body's [`crate::catalog::BodyKind`] to the
//!   Horizons `STEP_SIZE` we request for it (planets ~1 d, moons ~1 h,
//!   spacecraft ~5–10 min in mission windows).

use serde::{Deserialize, Serialize};

use crate::catalog::{BodyId, BodyKind};
use crate::ephemeris::{EphemerisError, EphemerisRecord, StateVector};
use crate::horizons::HorizonsRequest;
use crate::interp;

/// A fully-specified Horizons state-vector query, usable as a cache key.
///
/// Two keys are equal iff every field matches; [`CacheKey::file_name`] maps
/// a key to a filesystem-safe, human-readable name so cached windows can be
/// inspected with `cat`.
#[derive(Debug, Clone, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct CacheKey {
    /// Body being queried (Horizons catalog id; spacecraft keep negative ids).
    pub id: i64,
    /// Reference frame (`@10` = Sun barycentre, `399` = Earth geocenter, ...).
    pub center: String,
    /// Window start (`STOP_TIME`-style calendar date or JD string).
    pub start: String,
    /// Window stop (Horizons `STOP_TIME`; *not* `END_TIME` — see D10).
    pub stop: String,
    /// Sample interval (Horizons `STEP_SIZE`, e.g. `1d`, `1h`, `10m`).
    pub step: String,
}

impl CacheKey {
    /// Derive the key from a request built by [`HorizonsRequest`].
    ///
    /// The `command` field must already be the id string (the cache is keyed
    /// by numeric id, not free-form name); a non-numeric command is rejected.
    pub fn from_request(req: &HorizonsRequest) -> Result<Self, EphemerisError> {
        let id: i64 = req
            .command
            .trim()
            .parse::<i64>()
            .map_err(|_| EphemerisError::NotAnId(req.command.clone()))?;
        Ok(Self {
            id,
            center: req.center.clone(),
            start: req.start_time.clone(),
            stop: req.stop_time.clone(),
            step: req.step_size.clone(),
        })
    }

    /// A filesystem- and shell-safe file name for this key.
    ///
    /// Fields are joined with `_`; characters outside `[A-Za-z0-9._-]` become
    /// `_` (so `@10` reads `301__10__...`). Deterministic for a given key.
    pub fn file_name(&self) -> String {
        let mut raw = format!("{}_{}_{}_{}_{}", self.id, self.center, self.start, self.stop, self.step);
        raw.push_str(".json");
        raw.chars()
            .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') { c } else { '_' })
            .collect()
    }
}

/// A run of equally-spaced state-vector samples covering one time window.
///
/// Records are kept sorted by Julian Date and de-duplicated on construction;
/// [`Self::state_at`] evaluates the trajectory at an arbitrary instant using
/// cubic Lagrange interpolation ([`crate::interp`]).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EphemerisWindow {
    /// The query this window answers (echoed for cache bookkeeping).
    pub key: CacheKey,
    /// Samples, ascending in `jd`.
    pub records: Vec<EphemerisRecord>,
}

impl EphemerisWindow {
    /// Build a window from a key and (possibly unordered / duplicated)
    /// samples: sorts by `jd` and drops exact duplicates of adjacent samples.
    pub fn new(key: CacheKey, mut records: Vec<EphemerisRecord>) -> Self {
        records.sort_by(|a, b| a.jd.total_cmp(&b.jd));
        records.dedup_by(|a, b| (a.jd - b.jd).abs() < 1e-9);
        Self { key, records }
    }

    /// The Julian Date of the first sample (`None` if empty).
    pub fn start_jd(&self) -> Option<f64> {
        self.records.first().map(|r| r.jd)
    }

    /// The Julian Date of the last sample (`None` if empty).
    pub fn stop_jd(&self) -> Option<f64> {
        self.records.last().map(|r| r.jd)
    }

    /// Whether `jd` lies within the sampled range (inclusive).
    pub fn contains(&self, jd: f64) -> bool {
        match (self.start_jd(), self.stop_jd()) {
            (Some(lo), Some(hi)) => lo - 1e-9 <= jd && jd <= hi + 1e-9,
            _ => false,
        }
    }

    /// Evaluate the trajectory at `jd`.
    ///
    /// Uses cubic Lagrange interpolation between the four samples bracketing
    /// `jd` when the window has enough samples ([`crate::interp::cubic_lagrange`]);
    /// falls back to linear interpolation near the edges and single-sample
    /// windows. Returns `None` only for an empty window, and clamps to the
    /// window edges for out-of-range queries — the CLAMPING is for batch
    /// callers (the CLI): the adapter gates out-of-range queries instead via
    /// [`Self::state_at_within`] (M11 range honesty — the scene hides the
    /// body and refetches rather than rendering a clamped position).
    pub fn state_at(&self, jd: f64) -> Option<StateVector> {
        if self.records.is_empty() {
            return None;
        }
        interp::evaluate(&self.records, jd)
    }

    /// Range-honest evaluation (M11): `Some` ONLY when `jd` lies inside the
    /// sampled range ([`Self::contains`], 1e-9 inclusive) — `None` for every
    /// out-of-range query and for an empty window, never an edge-clamped
    /// answer. The adapter (SolvisBackend::state_at) turns this into
    /// `found:false`, so the scene hides the body and refetches instead of
    /// showing an interpolated position outside the data's validity period.
    /// The two evaluators differ exactly on out-of-range queries.
    pub fn state_at_within(&self, jd: f64) -> Option<StateVector> {
        if !self.contains(jd) {
            return None;
        }
        interp::evaluate(&self.records, jd)
    }
}

/// Default sample interval per body category (the adaptive step policy).
///
/// Horizons `STEP_SIZE` units: `d` (day), `h` (hour), `m` (minute), `s`
/// (second). The plan's policy (D-solar-precision): planets and the Sun change
/// slowly enough for ~1-day samples; moons need ~1-hour samples for their
/// ~1 km/s orbital motion to stay visually smooth; spacecraft (LEO especially)
/// need 5–10-minute samples inside their mission windows.
///
/// Small bodies default to the planet policy — fine samples only make sense
/// inside a narrow mission window the caller chooses.
pub fn step_for_kind(kind: BodyKind) -> &'static str {
    match kind {
        BodyKind::Star | BodyKind::Planet | BodyKind::DwarfPlanet | BodyKind::SmallBody => "1d",
        BodyKind::Moon => "1h",
        BodyKind::Spacecraft => "10m",
    }
}

/// The policy expressed as data (so the adapter can override individual
/// bodies — e.g. a moon of another planet — without touching this module).
#[derive(Debug, Clone)]
pub struct StepPolicy {
    /// Step for planets/stars/dwarf planets/small bodies.
    pub planet: &'static str,
    /// Step for moons.
    pub moon: &'static str,
    /// Step for spacecraft (mission windows).
    pub spacecraft: &'static str,
}

impl Default for StepPolicy {
    fn default() -> Self {
        Self { planet: "1d", moon: "1h", spacecraft: "10m" }
    }
}

impl StepPolicy {
    /// The step for a given body category under this policy.
    pub fn for_kind(&self, kind: BodyKind) -> &'static str {
        match kind {
            BodyKind::Star | BodyKind::Planet | BodyKind::DwarfPlanet | BodyKind::SmallBody => self.planet,
            BodyKind::Moon => self.moon,
            BodyKind::Spacecraft => self.spacecraft,
        }
    }
}

/// Convenience: build a window query for a catalog body under a policy.
///
/// The caller supplies the calendar window; the step comes from
/// [`StepPolicy::for_kind`] (or [`step_for_kind`] for the default policy).
pub fn default_request(id: BodyId, center: &str, start: &str, stop: &str, kind: BodyKind) -> HorizonsRequest {
    HorizonsRequest::new(id.0.to_string(), center)
        .window(start, stop)
        .step_size(step_for_kind(kind))
        .as_vectors()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(jd: f64) -> EphemerisRecord {
        EphemerisRecord {
            jd,
            state: StateVector {
                x_km: jd,
                y_km: jd * 2.0,
                z_km: 0.0,
                vx_km_s: 1.0,
                vy_km_s: 2.0,
                vz_km_s: 0.0,
            },
        }
    }

    #[test]
    fn cache_key_round_trips_through_file_name_safety() {
        let key = CacheKey {
            id: -31,
            center: "@10".into(),
            start: "2026-12-01".into(),
            stop: "2026-12-08".into(),
            step: "10m".into(),
        };
        let name = key.file_name();
        assert!(name.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_')));
        assert!(name.starts_with("-31_"));
        assert!(name.ends_with(".json"));
        assert_eq!(key.clone().file_name(), name, "file_name must be deterministic");
    }

    #[test]
    fn window_sorts_and_dedups() {
        let key = CacheKey { id: 301, center: "@10".into(), start: "1".into(), stop: "3".into(), step: "1d".into() };
        let recs = vec![sample(3.0), sample(1.0), sample(2.0), sample(2.0 + 1e-12)];
        let w = EphemerisWindow::new(key.clone(), recs);
        assert_eq!(w.records.len(), 3, "duplicate jd within 1e-9 must collapse");
        assert!(w.records.windows(2).all(|p| p[0].jd < p[1].jd));
        assert_eq!(w.start_jd(), Some(1.0));
        assert_eq!(w.stop_jd(), Some(3.0));
        assert!(w.contains(2.0));
        assert!(!w.contains(0.5));
        assert!(w.state_at(2.5).is_some());
        assert!(EphemerisWindow::new(key.clone(), vec![]).state_at(2.0).is_none());
    }

    /// M11 range honesty: state_at_within answers None OUTSIDE the sampled
    /// range (the adapter's found:false gate — the scene hides the body and
    /// refetches instead of rendering a clamped position), while state_at
    /// keeps its edge-clamping semantics for batch callers. The two differ
    /// exactly on out-of-range queries; inside the range (inclusive edges,
    /// 1e-9 epsilon) they agree.
    #[test]
    fn state_at_within_gates_the_range() {
        let key = CacheKey { id: 301, center: "@10".into(), start: "1".into(), stop: "3".into(), step: "1d".into() };
        let recs = vec![sample(1.0), sample(2.0), sample(3.0)];
        let w = EphemerisWindow::new(key.clone(), recs);
        // Inside the range: both evaluators answer.
        assert!(w.state_at_within(2.5).is_some());
        assert!(w.state_at_within(1.0).is_some(), "inclusive start");
        assert!(w.state_at_within(3.0).is_some(), "inclusive stop");
        // Outside: the gated evaluator refuses, the clamping one serves the
        // edge (they differ EXACTLY here).
        assert!(w.state_at_within(0.5).is_none(), "before the first sample");
        assert!(w.state_at_within(4.0).is_none(), "after the last sample");
        assert!(w.state_at(0.5).is_some(), "state_at keeps clamping (batch callers)");
        assert!(w.state_at(100.0).is_some(), "state_at clamps far queries too");
        // The epsilon band matches contains(): just outside it refuses.
        assert!(w.state_at_within(3.0 + 2e-9).is_none());
        // Empty window: no range, no answer.
        assert!(EphemerisWindow::new(key.clone(), vec![]).state_at_within(2.0).is_none());
    }

    #[test]
    fn step_policy_matches_plan() {
        let p = StepPolicy::default();
        assert_eq!(p.for_kind(BodyKind::Planet), "1d");
        assert_eq!(p.for_kind(BodyKind::Moon), "1h");
        assert_eq!(p.for_kind(BodyKind::Spacecraft), "10m");
        assert_eq!(step_for_kind(BodyKind::Moon), "1h");
    }

    #[test]
    fn default_request_builds_expected_query() {
        let req = default_request(BodyId::MOON, "@10", "2026-12-20", "2026-12-22", BodyKind::Moon);
        let q = req.query();
        assert!(q.contains("command=301"));
        assert!(q.contains("step_size=1h"));
        assert!(q.contains("ephem_type=VECTORS"));
        assert!(CacheKey::from_request(&req).is_ok());
    }

    #[test]
    fn cache_key_rejects_non_numeric_command() {
        let req = HorizonsRequest::new("Jupiter Barycenter", "@10");
        assert!(matches!(
            CacheKey::from_request(&req),
            Err(EphemerisError::NotAnId(c)) if c == "Jupiter Barycenter"
        ));
    }
}
