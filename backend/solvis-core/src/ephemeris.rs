//! Ephemeris data types and the Horizons CSV response parser.
//!
//! Horizons `EPHEM_TYPE=VECTORS` + `CSV_FORMAT=YES` returns a `$$SOE` ...
//! `$$EOE` data block. Each row (one per requested time) uses the current
//! API's fixed 11-column layout (verified live 2026-12-28 against the header
//! line `JDTDB, Calendar Date (TDB), X, Y, Z, VX, VY, VZ, LT, RG, RR`):
//!
//! ```text
//! col 0: JDTDB          Julian Date (TDB)
//! col 1: Calendar Date  human-readable (e.g. "A.D. 2000-Jan-01 00:00:00.0000")
//! col 2: X   (km)       position, heliocentric / centre-relative
//! col 3: Y   (km)
//! col 4: Z   (km)
//! col 5: VX  (km/s)     velocity
//! col 6: VY  (km/s)
//! col 7: VZ  (km/s)
//! col 8: LT             one-way light time (days)
//! col 9: RG             range from centre (km)
//! col 10: RR            range-rate (km/s)
//! ```
//!
//! A trailing comma leaves a blank final cell, which the parser tolerates.
//! Reference frame is the Ecliptic of J2000.0 (DE441) by default.

use serde::{Deserialize, Serialize};
use thiserror::Error;

/// A 3D position + velocity pair at a single instant.
///
/// Positions are kilometres from the observer/centre; velocities are km/s.
/// Serializable so parsed windows can be persisted to the disk cache.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct StateVector {
    /// Position X (km).
    pub x_km: f64,
    /// Position Y (km).
    pub y_km: f64,
    /// Position Z (km).
    pub z_km: f64,
    /// Velocity X (km/s).
    pub vx_km_s: f64,
    /// Velocity Y (km/s).
    pub vy_km_s: f64,
    /// Velocity Z (km/s).
    pub vz_km_s: f64,
}

impl StateVector {
    /// Position magnitude (distance from centre) in km.
    pub fn distance_km(&self) -> f64 {
        (self.x_km * self.x_km + self.y_km * self.y_km + self.z_km * self.z_km).sqrt()
    }

    /// Velocity magnitude (speed) in km/s.
    pub fn speed_km_s(&self) -> f64 {
        (self.vx_km_s * self.vx_km_s + self.vy_km_s * self.vy_km_s + self.vz_km_s * self.vz_km_s).sqrt()
    }
}

/// Errors that can occur while parsing / fetching ephemeris data.
#[derive(Debug, Error)]
pub enum EphemerisError {
    /// The HTTP request itself failed.
    #[cfg(feature = "net")]
    #[error("horizons request failed: {0}")]
    Request(#[source] reqwest::Error),

    /// The endpoint answered with a non-success HTTP status (M9): either a
    /// status that must never be retried (4xx — a malformed request), or a
    /// retryable one (429/5xx) after the retry ladder gave up. Carries the
    /// bare status code; pure `u16`, so the variant exists in every build.
    #[error("Horizons endpoint returned HTTP {0}")]
    HttpStatus(u16),

    /// The response could not be interpreted as text.
    #[error("response was not valid UTF-8")]
    NonUtf8(#[source] std::string::FromUtf8Error),

    /// The response body was not valid JSON (the API always returns a JSON
    /// envelope with a `result` field when `FORMAT=JSON`).
    #[error("Horizons response was not valid JSON: {0}")]
    Json(#[source] serde_json::Error),

    /// The JSON envelope had no `result` string — typically an API error
    /// object (e.g. an unknown body id) rather than an ephemeris.
    /// `api_error` carries the envelope's `error` field when present
    /// (D100), so the failure message can state the API's own reason.
    #[error("Horizons response had no `result` field{}", api_note(api_error))]
    MissingResult {
        /// The envelope's `error` field when present — the API's own
        /// reason for the refusal (D100).
        api_error: Option<String>,
    },

    /// A string that should have been a Horizons catalog id was not
    /// (e.g. building a [`crate::model::CacheKey`] from a named request).
    #[error("not a Horizons catalog id: {0:?}")]
    NotAnId(String),

    /// The response did not contain a `$$SOE ... $$EOE` data block.
    ///
    /// `api_error` carries the JSON envelope's `error` field when the API
    /// paired the block-less `result` with one (D100 — docs/horizons-api.md
    /// finding 13): a VECTORS window whose `START_TIME` precedes the
    /// target's ephemeris availability is refused WHOLESALE —
    /// `error: "No ephemeris for target … prior to …"` with the body's
    /// narrative in `result` and no CSV block. Callers surface the text in
    /// the failure message, and the worker clamp-retries against the
    /// bound stated in it.
    #[error("no ephemeris block found in response{}", api_note(api_error))]
    NoDataBlock {
        /// The envelope's `error` field when present — the API's own
        /// reason for the refusal, including the availability bound
        /// ("… prior to …") the worker clamp-retries against (D100).
        api_error: Option<String>,
    },

    /// A data row had a different column count than expected.
    #[error("malformed ephemeris row (expected at least {expected} columns, got {found})")]
    BadRow {
        /// Minimum number of columns the parser requires.
        expected: usize,
        /// Number of columns actually found in the row.
        found: usize,
    },

    /// A numeric field could not be parsed.
    #[error("could not parse numeric field {field:?}: {raw:?}")]
    BadNumber {
        /// Name of the field that failed to parse (e.g. `"jd"`, `"x"`).
        field: &'static str,
        /// The raw, unparseable text.
        raw: String,
    },
}

/// The Display suffix the envelope-carrying variants append when the API's
/// own `error` field rides along: `" (API: <text>)"`. Empty when there is
/// nothing to add (D100 — the reason must never be swallowed).
fn api_note(api_error: &Option<String>) -> String {
    match api_error {
        Some(s) => format!(" (API: {s})"),
        None => String::new(),
    }
}

/// One parsed ephemeris record: a time (as Julian Date and as a calendar
/// timestamp) plus the body's state vector at that time.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct EphemerisRecord {
    /// Julian Date of the sample.
    pub jd: f64,
    /// Position + velocity at that instant.
    pub state: StateVector,
}

/// Parse a Horizons `CSV_FORMAT` + `VECTORS` response into records.
///
/// Only the `$$SOE ... $$EOE` block is parsed; the surrounding header and
/// command narrative are skipped. Blank padding cells are tolerated.
pub fn parse_vectors_csv(text: &str) -> Result<Vec<EphemerisRecord>, EphemerisError> {
    // Locate the data block. Horizons wraps it between $$SOE (Start Of
    // Ephemeris) and $$EOE (End Of Ephemeris).
    let start = text
        .find("$$SOE")
        .ok_or(EphemerisError::NoDataBlock { api_error: None })?;
    let body = &text[start + "$$SOE".len()..];
    let end = body.find("$$EOE").unwrap_or(body.len());
    let block = &body[..end];

    let mut out = Vec::new();
    for line in block.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('$') {
            continue;
        }
        let cols: Vec<&str> = line.split(',').map(str::trim).collect();
        // Column 0 holds the Julian Date. If it is missing or does not parse as
        // a number the line is not a data row (e.g. a stray header / separator),
        // so skip it rather than failing the whole parse.
        let Some(jd_cell) = cols.first() else {
            continue;
        };
        let Ok(jd) = jd_cell.parse::<f64>() else {
            continue;
        };

        // A valid data row needs at least the 8 columns JD..VZ (indices 0..=7).
        if cols.len() < 8 {
            return Err(EphemerisError::BadRow {
                expected: 8,
                found: cols.len(),
            });
        }

        // Position + velocity live in columns 2..=7 (see the layout doc above).
        let x: f64 = parse_col(&cols, 2, "x")?;
        let y: f64 = parse_col(&cols, 3, "y")?;
        let z: f64 = parse_col(&cols, 4, "z")?;
        let vx: f64 = parse_col(&cols, 5, "vx")?;
        let vy: f64 = parse_col(&cols, 6, "vy")?;
        let vz: f64 = parse_col(&cols, 7, "vz")?;

        out.push(EphemerisRecord {
            jd,
            state: StateVector {
                x_km: x,
                y_km: y,
                z_km: z,
                vx_km_s: vx,
                vy_km_s: vy,
                vz_km_s: vz,
            },
        });
    }

    if out.is_empty() {
        return Err(EphemerisError::NoDataBlock { api_error: None });
    }
    Ok(out)
}

/// Parse a single column, treating blank / whitespace as zero (Horizons pads
/// unused trailing cells).
fn parse_col(cols: &[&str], idx: usize, field: &'static str) -> Result<f64, EphemerisError> {
    let raw = cols.get(idx).copied().unwrap_or("");
    if raw.is_empty() || raw == "*" {
        return Ok(0.0);
    }
    raw.parse::<f64>().map_err(|_| EphemerisError::BadNumber {
        field,
        raw: raw.to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_standard_vectors_block() {
        // A representative Horizons CSV row (current API's 11-column layout).
        let sample = "\
$$SOE
2451345.500000000, A.D. 1999-Jun-14 00:00:00.0000, -1.5e8, 2.3e8, -1.1e7, -3.4, 22.1, 0.01, 500.0, 2.8e8, 0.01,
$$EOE
";
        let recs = parse_vectors_csv(sample).unwrap();
        assert_eq!(recs.len(), 1);
        assert!((recs[0].jd - 2451345.5).abs() < 1e-6);
        assert!(recs[0].state.x_km < 0.0);
        assert!(recs[0].state.vy_km_s > 0.0);
    }

    #[test]
    fn missing_block_errors() {
        assert!(matches!(parse_vectors_csv("no data here"), Err(EphemerisError::NoDataBlock { .. })));
    }

    #[test]
    fn api_error_rides_into_the_display() {
        // D100: the envelope's reason must not be swallowed — a refusal
        // message carries the API's own text (the live MMX phrasing).
        let e = EphemerisError::NoDataBlock {
            api_error: Some("No ephemeris for target \"MMX (spacecraft)\" prior to A.D. 2026-OCT-19 19:42:09.1824 TDB".to_string()),
        };
        let msg = e.to_string();
        assert!(msg.contains("no ephemeris block found in response"));
        assert!(msg.contains("No ephemeris for target"));
        assert!(msg.contains("2026-OCT-19 19:42:09.1824"));
        // No API text -> no suffix (the bare form stays for parser-only
        // failures, e.g. a truncated CSV block).
        let bare = EphemerisError::NoDataBlock { api_error: None };
        assert_eq!(bare.to_string(), "no ephemeris block found in response");
        let missing = EphemerisError::MissingResult { api_error: None };
        assert_eq!(missing.to_string(), "Horizons response had no `result` field");
    }

    #[test]
    fn distance_magnitude() {
        let sv = StateVector {
            x_km: 3.0, y_km: 4.0, z_km: 0.0,
            vx_km_s: 0.0, vy_km_s: 0.0, vz_km_s: 0.0,
        };
        assert!((sv.distance_km() - 5.0).abs() < 1e-9);
    }
}
