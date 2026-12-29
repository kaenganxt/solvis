//! Offline regression tests against **recorded live Horizons responses**.
//!
//! Each fixture in `../fixtures/` is a verbatim JSON envelope captured from
//! `https://ssd.jpl.nasa.gov/api/horizons.api` on 2026-12-28. These tests run
//! the *whole* parse pipeline — `extract_result` (unwrap the JSON envelope,
//! unescaping `\n` to real newlines) followed by `parse_vectors_csv` — without
//! touching the network, so a parser regression is caught instantly.
//!
//! Assertions check *physical sanity* (AU-scale heliocentric distance, the
//! ~380 000 km Earth–Moon separation) rather than exact digits, because the
//! ephemeris is only valid for the recorded instant.

use std::collections::HashSet;

use solvis_core::catalog::{BodyId, Catalog};
use solvis_core::ephemeris::{parse_vectors_csv, StateVector};
use solvis_core::horizons::extract_result;
use solvis_core::mbcatalog::parse_mb_catalog;
use solvis_core::objdata::parse_obj_data;

const MOON_HELIO: &str = include_str!("../fixtures/moon_heliocentric_vectors.json");
const MOON_EARTH_REL: &str = include_str!("../fixtures/moon_earth_relative_vectors.json");
const JUPITER_OBJ: &str = include_str!("../fixtures/jupiter_obj_data.json");
const VENUS_OBJ: &str = include_str!("../fixtures/venus.json");
const EARTH_OBJ: &str = include_str!("../fixtures/earth.json");
const MOON_OBJ: &str = include_str!("../fixtures/moon.json");
const SUN_OBJ: &str = include_str!("../fixtures/sun.json");
const MB_CATALOG: &str = include_str!("../fixtures/mb_catalog.json");

/// Mean Earth–Sun distance in km (1 AU).
const AU_KM: f64 = 1.495_978_707e8;

fn unwrap(path_body: &str) -> String {
    extract_result(path_body).expect("fixture must be a valid Horizons JSON envelope")
}

/// Full pipeline for OBJ_DATA fixtures: JSON envelope → `result` text →
/// `BodyMeta`.
fn parse_meta(body: &str) -> solvis_core::objdata::BodyMeta {
    parse_obj_data(&unwrap(body))
}

#[test]
fn moon_heliocentric_fixture_parses_and_is_au_scale() {
    let text = unwrap(MOON_HELIO);
    let recs = parse_vectors_csv(&text).expect("recorded VECTORS response must parse");

    // Window 2026-12-20 .. 2026-12-22 at 1d step => 3 samples.
    assert_eq!(recs.len(), 3, "expected one record per day in the window");
    assert!((recs[0].jd - 2_461_394.5).abs() < 1e-6, "first JD must be 2026-12-20 00:00 TDB");

    // The Moon orbits Earth at ~1 AU, so its heliocentric distance must be
    // within a few percent of 1 AU (Earth perihelion..aphelion ± lunar orbit).
    for r in &recs {
        let d = r.state.distance_km();
        assert!(
            (d - AU_KM).abs() < 0.05 * AU_KM,
            "Moon heliocentric distance {d:.3} km should be near 1 AU ({AU_KM:.3} km)"
        );
    }

    // Orbital speed near Earth's (~29.8 km/s) plus the Moon's relative motion.
    let v = recs[0].state.speed_km_s();
    assert!(v > 25.0 && v < 35.0, "heliocentric |v| {v:.3} km/s should be ~Earth orbital speed");
}

#[test]
fn moon_earth_relative_fixture_is_lunar_distance() {
    let text = unwrap(MOON_EARTH_REL);
    let recs = parse_vectors_csv(&text).expect("recorded VECTORS response must parse");

    assert_eq!(recs.len(), 3);

    // Earth–Moon distance ranges ~362 000 km (perigee) .. ~405 000 km (apogee).
    for r in &recs {
        let d = r.state.distance_km();
        assert!(
            (3.0e5..4.5e5).contains(&d),
            "Moon geocentric distance {d:.1} km should be within the lunar orbit range"
        );
    }

    // Relative orbital speed of the Moon is ~1 km/s.
    let v = recs[0].state.speed_km_s();
    assert!(v > 0.5 && v < 2.5, "geocentric |v| {v:.3} km/s should be lunar orbital speed");
}

#[test]
fn jupiter_obj_data_fixture_contains_physical_metadata() {
    // Format pin: the narrative carries the fields the renderer needs
    // (radii, spin, obliquity). The exact-value assertions live in the
    // per-body parser tests below.
    let text = unwrap(JUPITER_OBJ);

    assert!(text.contains("Jupiter"), "response should identify the target body");
    assert!(text.contains("Equat. radius"), "should report an equatorial radius");
    assert!(text.contains("Sid. rot. period"), "should report a spin period");
    assert!(text.contains("Obliquity"), "should report axial tilt / obliquity");
    assert!(text.contains("Vol. Mean Radius"), "should report a mean radius");
}

#[test]
fn jupiter_obj_data_parses_full_physical_block() {
    let meta = parse_meta(JUPITER_OBJ);

    assert_eq!(meta.name.as_deref(), Some("Jupiter"));
    assert_eq!(meta.id, Some(599));

    // `Mass x 10^26 (kg) = 18.9819` → 1.89819e27 kg. The `10^` exponent must
    // be read from the label, not from the `Mass-energy conv rate` decoy.
    let mass = meta.mass_kg.expect("Jupiter reports a mass");
    assert!(
        (mass - 1.89819e27).abs() < 0.005 * 1.89819e27,
        "mass {mass:e} kg should be ~1.89819e27"
    );

    // Volume-mean wins over equatorial for rendering (D14).
    assert_eq!(meta.vol_mean_radius_km, Some(69911.0));
    assert_eq!(meta.equatorial_radius_km, Some(71492.0));
    assert_eq!(meta.radius_km(), Some(69911.0));

    // Explicit rate is authoritative over the displayed period (D15).
    let rate = meta.spin_rate_rad_s.expect("Jupiter reports a spin rate");
    assert!((rate - 1.7585e-4).abs() < 1e-12, "rate {rate:e} rad/s");
    let period = meta.spin_period_s.expect("Jupiter reports a period too");
    assert!(
        (period - (9.0 * 3600.0 + 55.0 * 60.0 + 29.711)).abs() < 1e-3,
        "9h 55m 29.711 s should parse to {period} s"
    );
    // spin_period_hr prefers the rate: ~9.924 h (vs 9.925 h displayed).
    let hr = meta.spin_period_hr().expect("rate present ⇒ period derivable");
    assert!((9.90..9.95).contains(&hr), "spin period {hr:.4} h ≈ 9.92 h");

    assert_eq!(meta.obliquity_deg, Some(3.13));
}

#[test]
fn venus_obj_data_captures_retrograde_spin() {
    let meta = parse_meta(VENUS_OBJ);

    assert_eq!(meta.name.as_deref(), Some("Venus"));
    assert_eq!(meta.id, Some(299));

    // `Mass x10^23 (kg) = 48.685` → 4.8685e24 kg (not the `Mass ratio` decoy).
    let mass = meta.mass_kg.expect("Venus reports a mass");
    assert!(
        (mass - 4.8685e24).abs() < 0.005 * 4.8685e24,
        "mass {mass:e} kg should be ~4.8685e24"
    );

    assert_eq!(meta.vol_mean_radius_km, Some(6051.84));
    assert_eq!(meta.equatorial_radius_km, Some(6051.893));

    // Venus spins retrograde: the API reports a *negative* rad/s rate.
    let rate = meta.spin_rate_rad_s.expect("Venus reports a spin rate");
    assert!(rate < 0.0, "Venus spin rate {rate:e} must be negative (retrograde)");
    assert!(rate.abs() < 1e-6, "rate magnitude {rate:e} is ~3e-7 rad/s");
    // The signed period stays negative so the renderer rotates retrograde.
    let hr = meta.spin_period_hr().expect("rate present ⇒ period derivable");
    assert!(hr < 0.0, "signed spin period {hr:.2} h encodes retrograde");
    assert!((-5840.0..-5825.0).contains(&hr), "≈ -243 d in hours");
    let period = meta.spin_period_s.expect("Venus reports a period too");
    assert!((period - 243.018484 * 86400.0).abs() < 1.0, "{period} s ≈ 243.018 d");

    // >90° obliquity already encodes the retrograde convention.
    assert_eq!(meta.obliquity_deg, Some(177.3));
}

#[test]
fn earth_obj_data_parses_geophysical_block() {
    let meta = parse_meta(EARTH_OBJ);

    assert_eq!(meta.name.as_deref(), Some("Earth"));
    assert_eq!(meta.id, Some(399), "OBJ_DATA was fetched for the Earth-Moon barycenter");

    // `Mass x10^24 (kg) = 5.97219+-0.0006` → 5.97219e24 kg. The `+-`
    // uncertainty suffix and the `Mass layers` column (mantle 4.043e24 etc.)
    // must not leak in.
    let mass = meta.mass_kg.expect("Earth reports a mass");
    assert!(
        (mass - 5.97219e24).abs() < 0.001 * 5.97219e24,
        "mass {mass:e} kg should be ~5.97219e24"
    );

    assert_eq!(meta.vol_mean_radius_km, Some(6371.01));
    assert_eq!(meta.equatorial_radius_km, Some(6378.137));

    let rate = meta.spin_rate_rad_s.expect("Earth reports a spin rate");
    assert!((rate - 7.292115e-5).abs() < 1e-12, "rate {rate:e} rad/s");
    assert!(meta.spin_period_s.is_none(), "Earth's day labels carry no `rot` token");
    // Rate-derived period ≈ the 23.934 h sidereal day.
    let hr = meta.spin_period_hr().expect("rate present ⇒ period derivable");
    assert!((23.90..23.96).contains(&hr), "spin period {hr:.4} h ≈ 23.93 h");

    assert_eq!(meta.obliquity_deg, Some(23.4392911));
}

#[test]
fn moon_obj_data_is_small_body_scale() {
    let meta = parse_meta(MOON_OBJ);

    assert_eq!(meta.name.as_deref(), Some("Moon"));
    assert_eq!(meta.id, Some(301));

    // `Mass, x10^22 kg = 7.349` → 7.349e22 kg (not the `Earth/Moon mass
    // ratio = 81.3` decoy).
    let mass = meta.mass_kg.expect("Moon reports a mass");
    assert!(
        (mass - 7.349e22).abs() < 0.01 * 7.349e22,
        "mass {mass:e} kg should be ~7.349e22"
    );

    assert_eq!(meta.vol_mean_radius_km, Some(1737.53));
    assert_eq!(meta.equatorial_radius_km, None, "Moon reports no equatorial radius");
    assert_eq!(meta.radius_km(), Some(1737.53), "falls back to volume-mean");

    // Tidally locked: rate ≈ lunar orbital rate; `Mean motion, rad/s` decoy
    // (2.6616995e-6) must not be confused with it — they agree to 4 digits,
    // but the decoy has no `rot` token and is never consulted.
    let rate = meta.spin_rate_rad_s.expect("Moon reports a spin rate");
    assert!((rate - 2.6617e-6).abs() < 1e-12, "rate {rate:e} rad/s");
    assert!(meta.spin_period_s.is_none());
    let hr = meta.spin_period_hr().expect("rate present ⇒ period derivable");
    assert!((650.0..660.0).contains(&hr), "spin period {hr:.2} h ≈ 27.3 d");

    assert_eq!(meta.obliquity_deg, Some(6.67));
}

#[test]
fn sun_obj_data_tolerates_missing_header_and_rate() {
    let meta = parse_meta(SUN_OBJ);

    // Short-form response: no `Target body name:` header at all.
    assert!(meta.name.is_none(), "Sun OBJ_DATA omits the target header");
    assert!(meta.id.is_none());

    // `Mass, 10^24 kg = ~1988410` → 1.98841e30 kg (the real solar mass,
    // ~333 000 Earth masses — not Jupiter's 1.898e27 scale). The `~`
    // prefix is stripped; the `Mass-energy conv rate = 4.260 x 10^9 kg/s`
    // decoy (exponent *after* the `=`) is rejected.
    let mass = meta.mass_kg.expect("Sun reports a mass");
    assert!(
        (mass - 1.98841e30).abs() < 0.005 * 1.98841e30,
        "mass {mass:e} kg should be ~1.98841e30"
    );

    assert_eq!(meta.vol_mean_radius_km, Some(695700.0));
    assert!(meta.equatorial_radius_km.is_none(), "Sun reports solar radius, not equatorial");

    // Period-only reporting: no rad/s rate, just `Adopted sid. rot. per.`.
    assert!(meta.spin_rate_rad_s.is_none(), "Sun reports no spin rate");
    let period = meta.spin_period_s.expect("Sun reports an adopted period");
    assert!((period - 25.38 * 86400.0).abs() < 1.0, "{period} s = 25.38 d");
    let hr = meta.spin_period_hr().expect("period present ⇒ hours");
    assert!((608.0..610.0).contains(&hr), "spin period {hr:.2} h = 25.38 d");

    // `Obliquity to ecliptic` (not `to orbit`) still matches.
    assert_eq!(meta.obliquity_deg, Some(7.25));
}

#[test]
fn mb_catalog_fixture_parses_and_covers_every_curated_id() {
    let text = unwrap(MB_CATALOG);
    let entries = parse_mb_catalog(&text).expect("recorded MB listing must parse");

    // Cross-check against the listing's own footer count.
    let footer = text
        .lines()
        .find(|l| l.contains("Number of matches"))
        .expect("MB listings carry a match-count footer");
    let claimed: i64 = footer
        .split('=')
        .nth(1)
        .and_then(|s| s.split('.').next())
        .and_then(|s| s.trim().parse().ok())
        .expect("footer count must be a number");
    assert_eq!(entries.len() as i64, claimed, "parsed rows must match the footer count");

    // Ids must be unique — a phantom row would mean a misparse.
    let mut seen = HashSet::new();
    for e in &entries {
        assert!(seen.insert(e.id), "duplicate id {} in MB listing", e.id);
    }

    // The renumbering traps (D20/D21): EMB = 3, Earth geocenter = 399,
    // Moon = 301 (bare 400 is the asteroid Ducrosa), spacecraft negative.
    let moon = entries.iter().find(|e| e.id == 301).expect("Moon row");
    assert_eq!(moon.name, "Moon");
    assert_eq!(moon.aliases.as_deref(), Some("Luna"));

    let emb = entries.iter().find(|e| e.id == 3).expect("EMB row");
    assert_eq!(emb.name, "Earth-Moon Barycenter");

    let earth = entries.iter().find(|e| e.id == 399).expect("Earth row");
    assert_eq!(earth.name, "Earth");
    assert_eq!(earth.aliases.as_deref(), Some("Geocenter"));

    let v1 = entries.iter().find(|e| e.id == -31).expect("Voyager 1 row");
    assert_eq!(v1.name, "Voyager 1 (spacecraft)");
    assert_eq!(v1.designation.as_deref(), Some("1977-084A"));

    // The whole curated planetary set must exist in the authoritative listing.
    let cat = Catalog::default_planetary();
    for b in cat.iter() {
        assert!(
            entries.iter().any(|e| e.id == b.id.0),
            "curated id {} ({}) missing from the MB listing — catalog drift",
            b.id.0,
            b.name
        );
    }
    // And the constants that caused the drift (D20) must agree with the
    // listing's own labels.
    assert_eq!(entries.iter().find(|e| e.id == BodyId::EMB.0).map(|e| e.name.as_str()), Some("Earth-Moon Barycenter"));
    assert_eq!(entries.iter().find(|e| e.id == BodyId::EARTH.0).map(|e| e.name.as_str()), Some("Earth"));
}

#[test]
fn state_vector_helpers_agree_with_fixture_math() {
    // Sanity-check the StateVector helpers used above against a hand-computed
    // vector, so the fixture assertions above are trustworthy.
    let sv = StateVector {
        x_km: 3.0e5,
        y_km: 0.0,
        z_km: 0.0,
        vx_km_s: 1.0,
        vy_km_s: 0.0,
        vz_km_s: 0.0,
    };
    assert!((sv.distance_km() - 3.0e5).abs() < 1e-6);
    assert!((sv.speed_km_s() - 1.0).abs() < 1e-9);
}
