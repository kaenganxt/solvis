//! Horizons API request construction and (feature-gated) HTTP client.
//!
//! Endpoint: `https://ssd.jpl.nasa.gov/api/horizons.api`
//!
//! The query language is a flat list of `param=value` pairs. The most common
//! parameters for Solvis:
//! - `FORMAT` — `json` or `text` (we use `json` for robustness, `text`+CSV for
//!   ephemeris).
//! - `COMMAND` — the body id / name (e.g. `301` for the Moon, `Jupiter Barycenter`).
//! - `MAKE_VECTORS=NO|YES` — whether to compute state vectors.
//! - `EPHEM_TYPE=VECTORS` — request Cartesian position + velocity.
//! - `CENTER` — reference body (`@10` = Sun barycentre, `399` = Earth-Moon bary).
//! - `START_TIME` / `STOP_TIME` / `STEP_SIZE` — the time window (calendar or
//!   JD). NOTE: the current API rejects `END_TIME`; the end of the window is
//!   `STOP_TIME` (verified live 2026-12-28 — `END_TIME` returns HTTP 400).
//! - `OBJ_DATA=YES` — include physical-object metadata (radii, mass, spin).
//! - `CSV_FORMAT=YES` — emit the `$$SSS` CSV block.
//! - `TLIST` — comma-separated list of Julian Dates (up to 10,000).
//! - `QUANTITIES` — additional quantities to include.
//!
//! Quirks verified against a live query (2026-12-28):
//! - Moon = `301`; a bare `400` is the asteroid *Ducrosa*, not the Moon.
//! - Heliocentric orbits need `CENTER=@10`; a bare `10` is the Earth site Caussols.
//! - `OBJ_DATA` supplies radii / mass / spin for size + tilt rendering.
//! - Spacecraft keep negative ids (`-31` = Voyager 1).

use serde::{Deserialize, Serialize};

use crate::catalog::BodyId;
// `EphemerisError` is needed by the (ungated) JSON-envelope helper below;
// the record type and CSV parser are only used by the net-gated client.
use crate::ephemeris::EphemerisError;
#[cfg(feature = "net")]
use crate::ephemeris::{EphemerisRecord, parse_vectors_csv};

/// Default Horizons API base URL.
pub const DEFAULT_BASE_URL: &str = "https://ssd.jpl.nasa.gov/api/horizons.api";

/// A fully-described Horizons request. Build with [`HorizonsRequest::new`],
/// then run it with [`HorizonsClient`] (requires the `net` feature).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HorizonsRequest {
    /// The body to query (id or name).
    pub command: String,
    /// Reference body (`CENTER`). `@10` = Sun, `399` = Earth-Moon barycentre.
    pub center: String,
    /// Start time (calendar `YYYY-MM-DD` or a Julian Date string).
    pub start_time: String,
    /// End time (Horizons `STOP_TIME`; calendar `YYYY-MM-DD` or a JD string).
    /// The current API names this `STOP_TIME`, not `END_TIME`.
    pub stop_time: String,
    /// Step size in sample intervals (Horizons "STEP_SIZE", e.g. `1d`, `1h`).
    pub step_size: String,
    /// Whether to emit the CSV `$$SSS` block.
    pub csv_format: bool,
    /// Whether to include physical-object metadata (`OBJ_DATA`).
    pub obj_data: bool,
    /// Optional explicit list of Julian Dates (`TLIST`).
    pub tlist: Option<String>,
}

impl HorizonsRequest {
    /// Create a request for a single body over a calendar window.
    pub fn new(command: impl Into<String>, center: impl Into<String>) -> Self {
        Self {
            command: command.into(),
            center: center.into(),
            start_time: String::new(),
            stop_time: String::new(),
            step_size: "1d".to_string(),
            csv_format: false,
            obj_data: false,
            tlist: None,
        }
    }

    /// Query a body by its Horizons catalog id.
    pub fn for_id(id: BodyId) -> Self {
        Self::new(id.0.to_string(), "@10")
    }

    /// The full major-bodies listing (`COMMAND=MB`) — the authoritative
    /// id↔name table for the solar system (827 entries as of 2026-12).
    ///
    /// `center=@10` is emitted by [`Self::query`] even though MB ignores it
    /// for frame selection; the exact URL this builds was verified live
    /// 2026-12-28. Parse the `result` text with
    /// [`crate::mbcatalog::parse_mb_catalog`].
    pub fn catalog_listing() -> Self {
        Self::new("MB", "@10")
    }

    /// Mark this request as returning ephemeris vectors.
    pub fn as_vectors(mut self) -> Self {
        self.csv_format = true;
        self
    }

    /// Request physical-object metadata (radii, mass, spin, tilt).
    pub fn with_obj_data(mut self) -> Self {
        self.obj_data = true;
        self
    }

    /// Set the calendar time window (e.g. `1960-01-01` .. `2035-01-01`).
    pub fn window(mut self, start: impl Into<String>, stop: impl Into<String>) -> Self {
        self.start_time = start.into();
        self.stop_time = stop.into();
        self
    }

    /// Set an explicit TLIST of Julian Dates.
    pub fn tlist(mut self, tlist: impl Into<String>) -> Self {
        self.tlist = Some(tlist.into());
        self
    }

    /// Set the sample interval (`STEP_SIZE`, e.g. `1d`, `6h`, `1h`).
    pub fn step_size(mut self, s: impl Into<String>) -> Self {
        self.step_size = s.into();
        self
    }

    /// Render the query string (without the leading `?`).
    pub fn query(&self) -> String {
        let mut parts: Vec<String> = Vec::new();
        parts.push("format=json".to_string());
        parts.push(format!("command={}", url_encode(&self.command)));
        parts.push(format!("center={}", url_encode(&self.center)));
        if !self.start_time.is_empty() {
            parts.push(format!("start_time={}", url_encode(&self.start_time)));
        }
        if !self.stop_time.is_empty() {
            parts.push(format!("stop_time={}", url_encode(&self.stop_time)));
        }
        if !self.step_size.is_empty() {
            parts.push(format!("step_size={}", url_encode(&self.step_size)));
        }
        if let Some(t) = &self.tlist {
            parts.push(format!("tlist={}", url_encode(t)));
        }
        // EPHEM_TYPE=VECTORS is implied by wanting vectors; Horizons also
        // accepts MAKE_VECTORS. We request vectors explicitly when csv_format.
        if self.csv_format {
            parts.push("ephem_type=VECTORS".to_string());
            parts.push("csv_format=YES".to_string());
        }
        if self.obj_data {
            parts.push("obj_data=YES".to_string());
        }
        parts.join("&")
    }
}

/// Minimal percent-encoder for query values (safe subset: alphanumerics,
/// `-`, `_`, `.`, `~`, `@`; everything else is percent-encoded).
fn url_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'@' => {
                out.push(b as char);
            }
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    out
}

/// A live Horizons HTTP client. Requires the `net` feature (reqwest + tokio).
#[cfg(feature = "net")]
pub struct HorizonsClient {
    http: reqwest::Client,
    base_url: String,
}

#[cfg(feature = "net")]
impl HorizonsClient {
    /// Create a client against the default endpoint.
    pub fn new() -> Result<Self, EphemerisError> {
        Self::with_base_url(DEFAULT_BASE_URL)
    }

    /// Create a client against a custom endpoint (useful for tests / mirrors).
    pub fn with_base_url(url: impl Into<String>) -> Result<Self, EphemerisError> {
        Ok(Self {
            http: reqwest::Client::builder().build().map_err(EphemerisError::Request)?,
            base_url: url.into(),
        })
    }

    /// Run a request and return the raw response body as text.
    pub async fn fetch(&self, req: &HorizonsRequest) -> Result<String, EphemerisError> {
        let url = format!("{}?{}", self.base_url, req.query());
        let text = self
            .http
            .get(&url)
            .send()
            .await
            .map_err(EphemerisError::Request)?
            .text()
            .await
            .map_err(EphemerisError::Request)?;
        Ok(text)
    }

    /// Run a request and return the `result` field of the JSON envelope.
    ///
    /// The Horizons API (with `FORMAT=JSON`) wraps the ephemeris narrative in
    /// `{"signature": ..., "result": "..."}`. The `result` string contains the
    /// `$$SOE ... $$EOE` CSV block with its newlines **escaped** as `\n`; this
    /// method deserialises the envelope so those escapes become real newlines,
    /// which the line-oriented CSV parser requires.
    pub async fn fetch_result(&self, req: &HorizonsRequest) -> Result<String, EphemerisError> {
        let text = self.fetch(req).await?;
        extract_result(&text)
    }

    /// Run a vectors request and parse the `$$SSS` block into records.
    pub async fn fetch_vectors(&self, req: &HorizonsRequest) -> Result<Vec<EphemerisRecord>, EphemerisError> {
        let text = self.fetch_result(req).await?;
        parse_vectors_csv(&text)
    }

    /// Run an `OBJ_DATA` request and parse the narrative into [`BodyMeta`].
    ///
    /// The physical-properties block is prose (no `$$SOE` markers), so this
    /// composes [`crate::objdata::parse_obj_data`] directly. Callers that
    /// queried by id should follow up with
    /// [`crate::objdata::target_matches`] to confirm the response describes
    /// the intended body.
    pub async fn fetch_obj_meta(&self, req: &HorizonsRequest) -> Result<crate::objdata::BodyMeta, EphemerisError> {
        let text = self.fetch_result(req).await?;
        Ok(crate::objdata::parse_obj_data(&text))
    }

    /// Run an [`HorizonsRequest::catalog_listing`] (`COMMAND=MB`) request and
    /// return the raw listing text.
    ///
    /// Parsing is a separate, ungated step
    /// ([`crate::mbcatalog::parse_mb_catalog`]) so this stays a thin wrapper
    /// over [`Self::fetch_result`] with the same error surface.
    pub async fn fetch_mb_catalog(&self, req: &HorizonsRequest) -> Result<String, EphemerisError> {
        self.fetch_result(req).await
    }
}

/// Deserialise the Horizons JSON envelope and return its `result` string.
///
/// The API (with `FORMAT=JSON`) wraps the ephemeris narrative in
/// `{"signature": ..., "result": "..."}` with newlines escaped as `\n`. This
/// helper unwraps the envelope (serde_json turns the escapes into real
/// newlines) so the text can be fed directly to [`parse_vectors_csv`].
///
/// Pure function (serde_json only) — available in every build, including WASM.
pub fn extract_result(text: &str) -> Result<String, EphemerisError> {
    let value: serde_json::Value = serde_json::from_str(text).map_err(EphemerisError::Json)?;
    value
        .get("result")
        .and_then(serde_json::Value::as_str)
        .map(str::to_string)
        .ok_or(EphemerisError::MissingResult)
}

#[cfg(feature = "net")]
impl Default for HorizonsClient {
    fn default() -> Self {
        Self::new().expect("build a reqwest client")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn query_contains_core_params() {
        let req = HorizonsRequest::for_id(BodyId::MOON).window("1960-01-01", "2035-01-01").as_vectors();
        let q = req.query();
        assert!(q.contains("command=301"));
        assert!(q.contains("center=%4010") || q.contains("center=@10"));
        assert!(q.contains("csv_format=YES"));
        assert!(q.contains("ephem_type=VECTORS"));
    }

    #[test]
    fn url_encode_escapes_space() {
        assert_eq!(url_encode("Earth Barycenter"), "Earth%20Barycenter");
    }

    /// The JSON envelope's `result` field must be unescaped so the CSV parser
    /// sees real newlines (regression: raw JSON is a single line, so a naive
    /// `lines()` split yields one bogus row and no records).
    #[test]
    fn extract_result_unescapes_newlines_and_parses() {
        let envelope = concat!(
            "{\"signature\":\"abc\",\"result\":\"head\\n$$SOE\\n",
            "2451544.500000000, A.D. 2000-Jan-01 00:00:00.0000,  1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0,\\n",
            "$$EOE\\n\"}",
        );
        let text = extract_result(envelope).unwrap();
        // The embedded \n escapes must now be real newlines.
        assert!(text.contains('\n'));
        let recs = crate::ephemeris::parse_vectors_csv(&text).unwrap();
        assert_eq!(recs.len(), 1);
        assert!((recs[0].jd - 2451544.5).abs() < 1e-9);
        assert!((recs[0].state.x_km - 1.0).abs() < 1e-9);
        assert!((recs[0].state.vz_km_s - 6.0).abs() < 1e-9);
    }

    #[test]
    fn extract_result_reports_missing_result() {
        assert!(matches!(extract_result("{\"message\":\"bad id\"}"), Err(crate::ephemeris::EphemerisError::MissingResult)));
        assert!(matches!(extract_result("not json"), Err(crate::ephemeris::EphemerisError::Json(_))));
    }
}
