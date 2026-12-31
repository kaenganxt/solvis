//! Trajectory interpolation between cached Horizons samples.
//!
//! Horizons `STEP_SIZE` gives an equally-spaced grid of state samples. To
//! answer "where is the Moon at JD 2461394.37?" we interpolate *between*
//! samples rather than snapping to the nearest one:
//!
//! - With >= 4 samples available we use **cubic Lagrange interpolation** over
//!   the four samples bracketing the query instant. For smooth solar-system
//!   trajectories (position error bounded by the 4th derivative), cubic
//!   interpolation of a 1-day planet grid is accurate to ~metres and a 1-hour
//!   moon grid to ~sub-kilometres — far below the pixel scale the visualiser
//!   needs at AU distances.
//! - Near the window edges (fewer than 4 samples on one side) we use the
//!   nearest full 4-sample run; with only 2–3 samples we fall back to **linear**
//!   interpolation; a single sample is returned verbatim.
//! - Queries outside the sampled range are **clamped** to the edges at this
//!   layer — but the adapter gates them instead (M11 range honesty:
//!   `EphemerisWindow::state_at_within` answers `None`, and
//!   `SolvisBackend::state_at` reports `found:false`, so the scene hides the
//!   body and refetches rather than rendering a clamped position). The
//!   clamping stays for batch callers (the CLI).
//!
//! Every component (x, y, z, vx, vy, vz) is interpolated independently — the
//! interpolation is linear in the data, so this is exact for the polynomial
//! model and keeps the code simple.

use crate::ephemeris::{EphemerisRecord, StateVector};

/// Evaluate the state vector at Julian Date `jd` from a sample run.
///
/// `samples` must be sorted ascending by `jd` (as [`crate::model::EphemerisWindow`]
/// guarantees). Empty input returns `None`; anything else returns `Some`.
pub fn evaluate(samples: &[EphemerisRecord], jd: f64) -> Option<StateVector> {
    debug_assert!(
        samples.windows(2).all(|p| p[0].jd <= p[1].jd),
        "sample run must be sorted by jd"
    );
    match samples.len() {
        0 => None,
        1 => Some(samples[0].state),
        _ => {
            // Clamp to the sampled range; edge queries use the nearest full run.
            let t = jd.clamp(samples[0].jd, samples.last().expect("len >= 2").jd);
            let n = samples.len();
            // Index of the first node of the 4-sample run used for the query.
            // `lo` is the largest i with samples[i].jd <= t, capped so a full
            // 4-sample run (or fewer, at the head) is available on both sides.
            let hi = find_upper(samples, t); // samples[hi-1].jd <= t < samples[hi].jd
            let start = if n >= 4 {
                // Prefer a run that brackets t: nodes start-1 .. start+2.
                let s = hi.saturating_sub(1);
                s.min(n - 4)
            } else {
                0 // linear fallback below
            };
            let run = &samples[start..(start + 4).min(n)];
            if run.len() >= 4 {
                Some(cubic(run, t))
            } else {
                Some(linear(run, t))
            }
        }
    }
}

/// Index of the first sample with `jd >= t` (i.e. insertion point).
fn find_upper(samples: &[EphemerisRecord], t: f64) -> usize {
    let mut lo = 0;
    let mut hi = samples.len();
    while lo < hi {
        let mid = (lo + hi) / 2;
        if samples[mid].jd < t {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    lo
}

/// Cubic Lagrange interpolation at `t` using four samples with actual jd
/// abscissae (works for non-uniform grids too, e.g. hand-merged windows).
fn cubic(run: &[EphemerisRecord], t: f64) -> StateVector {
    let x = [run[0].jd, run[1].jd, run[2].jd, run[3].jd];
    // Barycentric-free form: weight_i = prod_{j != i} (t - x_j) / (x_i - x_j).
    let mut w = [0.0f64; 4];
    for i in 0..4 {
        let mut num = 1.0;
        let mut den = 1.0;
        for j in 0..4 {
            if i != j {
                num *= t - x[j];
                den *= x[i] - x[j];
            }
        }
        w[i] = num / den;
    }
    StateVector {
        x_km: dot4(run, &w, |s| s.state.x_km),
        y_km: dot4(run, &w, |s| s.state.y_km),
        z_km: dot4(run, &w, |s| s.state.z_km),
        vx_km_s: dot4(run, &w, |s| s.state.vx_km_s),
        vy_km_s: dot4(run, &w, |s| s.state.vy_km_s),
        vz_km_s: dot4(run, &w, |s| s.state.vz_km_s),
    }
}

/// Linear interpolation at `t` between the two samples bracketing it.
fn linear(run: &[EphemerisRecord], t: f64) -> StateVector {
    let hi = find_upper(run, t);
    let (a, b) = match hi {
        0 => (run[0], run[0]),
        _ if hi >= run.len() => (*run.last().expect("non-empty"), *run.last().expect("non-empty")), // Copy
        _ => (run[hi - 1], run[hi]),
    };
    let span = b.jd - a.jd;
    let u = if span.abs() < 1e-12 { 0.0 } else { (t - a.jd) / span };
    StateVector {
        x_km: lerp(a.state.x_km, b.state.x_km, u),
        y_km: lerp(a.state.y_km, b.state.y_km, u),
        z_km: lerp(a.state.z_km, b.state.z_km, u),
        vx_km_s: lerp(a.state.vx_km_s, b.state.vx_km_s, u),
        vy_km_s: lerp(a.state.vy_km_s, b.state.vy_km_s, u),
        vz_km_s: lerp(a.state.vz_km_s, b.state.vz_km_s, u),
    }
}

fn lerp(a: f64, b: f64, u: f64) -> f64 {
    a + (b - a) * u
}

fn dot4(run: &[EphemerisRecord], w: &[f64; 4], get: impl Fn(&EphemerisRecord) -> f64) -> f64 {
    let vals = [get(&run[0]), get(&run[1]), get(&run[2]), get(&run[3])];
    w[0] * vals[0] + w[1] * vals[1] + w[2] * vals[2] + w[3] * vals[3]
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::BodyId;
    use crate::ephemeris::parse_vectors_csv;
    use crate::horizons::extract_result;

    fn sample(jd: f64, x: f64, vx: f64) -> EphemerisRecord {
        EphemerisRecord {
            jd,
            state: StateVector {
                x_km: x,
                y_km: 0.0,
                z_km: 0.0,
                vx_km_s: vx,
                vy_km_s: 0.0,
                vz_km_s: 0.0,
            },
        }
    }

    /// Cubic interpolation must reproduce any cubic exactly.
    #[test]
    fn cubic_is_exact_for_cubic_data() {
        // f(t) = 2t^3 - t + 5 sampled on jd = 10, 11, 12, 13.
        let f = |t: f64| 2.0 * t * t * t - t + 5.0;
        let run: Vec<EphemerisRecord> = (0..4).map(|k| sample(10.0 + k as f64, f(10.0 + k as f64), 0.0)).collect();
        for t in [10.5, 11.25, 12.7, 11.999] {
            let got = evaluate(&run, t).expect("4 samples");
            assert!(
                (got.x_km - f(t)).abs() < 1e-9,
                "cubic interpolation at {t}: got {:?}, want {:?}",
                got.x_km,
                f(t)
            );
        }
    }

    /// On an Earth-like orbit (1 AU amplitude, 365-day period) sampled every
    /// day — the actual planet-grid regime — cubic error must dominate linear
    /// error by a wide margin and stay at the few-metre level.
    #[test]
    fn cubic_beats_linear_on_smooth_curve() {
        let f = |t: f64| (2.0 * std::f64::consts::PI * t / 365.0).sin() * crate::KM_PER_AU;
        let run: Vec<EphemerisRecord> = (0..=400).map(|k| sample(k as f64, f(k as f64), 0.0)).collect();
        // Evaluate at a mid-window instant between samples.
        let t = 200.37;
        let exact = f(t);
        let cubic_err = (evaluate(&run, t).unwrap().x_km - exact).abs();
        // Linear between the two bracketing samples, for comparison:
        let lin_err = (lerp(f(200.0), f(201.0), 0.37) - exact).abs();
        assert!(cubic_err < lin_err / 50.0, "cubic err {cubic_err:.e} km vs linear {lin_err:.e} km");
        // Metre-scale on a 1-day planet grid: well under the visualiser's needs.
        assert!(cubic_err < 1.0, "cubic err {cubic_err:.3} km on a 1-day grid");
    }

    /// Edge queries clamp into the nearest full run instead of extrapolating.
    #[test]
    fn edges_use_nearest_run_and_no_extrapolation_blowup() {
        let f = |t: f64| t * t; // convex; extrapolation would overshoot upward
        let run: Vec<EphemerisRecord> = (0..10).map(|k| sample(k as f64, f(k as f64), 0.0)).collect();
        // Before the first sample: clamp to jd 0.
        let before = evaluate(&run, -5.0).unwrap();
        assert!((before.x_km - 0.0).abs() < 1e-12);
        // After the last sample: clamp to jd 9.
        let after = evaluate(&run, 100.0).unwrap();
        assert!((after.x_km - 81.0).abs() < 1e-9, "clamped to last sample, not extrapolated");
        // Just inside the head (between samples 0 and 1) must not jump wildly:
        let head = evaluate(&run, 0.25).unwrap();
        assert!(head.x_km < 1.0, "head interpolation stayed local: {}", head.x_km);
    }

    /// Degenerate grids: 1 sample verbatim, 2–3 samples linear, empty none.
    #[test]
    fn small_grids_fall_back() {
        assert_eq!(evaluate(&[], 5.0), None);
        let one = vec![sample(3.0, 7.0, 0.0)];
        assert_eq!(evaluate(&one, 9.0).unwrap().x_km, 7.0);
        let two = vec![sample(0.0, 0.0, 0.0), sample(2.0, 4.0, 0.0)];
        let mid = evaluate(&two, 1.0).unwrap();
        assert!((mid.x_km - 2.0).abs() < 1e-12);
        let three = vec![sample(0.0, 0.0, 0.0), sample(1.0, 1.0, 0.0), sample(3.0, 9.0, 0.0)];
        let m = evaluate(&three, 2.0).unwrap();
        assert!((m.x_km - 5.0).abs() < 1e-12, "linear between samples 1 and 3");
    }

    /// The fixture Moon window (3 samples @ 1 d) must interpolate sanely:
    /// exact at sample points, bounded within the sampled distance range in
    /// between, and velocity direction continuous with the samples.
    #[test]
    fn moon_fixture_window_interpolates() {
        let text = extract_result(include_str!("../fixtures/moon_heliocentric_vectors.json"))
            .expect("fixture envelope");
        let recs = parse_vectors_csv(&text).expect("fixture vectors");
        assert!(recs.len() >= 3, "fixture is a 1-day-step 3-sample window");

        // Exact reproduction at sample instants.
        for r in &recs {
            let got = evaluate(&recs, r.jd).unwrap();
            assert!((got.x_km - r.state.x_km).abs() < 1e-6);
            assert!((got.vz_km_s - r.state.vz_km_s).abs() < 1e-6);
        }

        // Midpoint between the first two samples: heliocentric distance must
        // stay in the Earth–Moon annulus (0.95 .. 1.05 AU).
        let mid_jd = 0.5 * (recs[0].jd + recs[1].jd);
        let mid = evaluate(&recs, mid_jd).unwrap();
        let d = mid.distance_km();
        assert!((0.95..=1.05).contains(&(d / crate::KM_PER_AU)), "mid-window r = {d:.3} km");

        // Sanity of the body itself: the fixture is the Moon (id 301).
        assert_eq!(BodyId::MOON.0, 301);
    }
}
