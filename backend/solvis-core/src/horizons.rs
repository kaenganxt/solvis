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

use std::time::Duration;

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

/// Retry/backoff policy for transient Horizons API failures (M9 robustness).
///
/// Pure data + pure functions — no `net` feature, WASM-safe by construction
/// (D4). The retrying [`HorizonsClient::fetch`] loop (behind `net`) consults
/// it after every failed attempt; the sleeps themselves live in the client.
///
/// Etiquette: transport-level failures and HTTP 429/5xx are retried with
/// exponential backoff; every other non-success status (notably 4xx) is
/// permanent — retrying a malformed request only burns quota. When the
/// server sends `Retry-After` in **seconds**, it is honoured but clamped to
/// [`Self::max_delay`]: the worker is a single serial thread (D30), so a
/// long server-side cool-down must not wedge it — repeated 429s eventually
/// exhaust the attempts and surface as [`crate::ephemeris::EphemerisError::HttpStatus`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RetryPolicy {
    /// Total attempts per request, including the first one.
    pub max_attempts: u32,
    /// Wait before the retry following attempt 1 (doubles per attempt).
    pub base_delay: Duration,
    /// Upper bound for any single wait — both backoff growth and
    /// Retry-After values are clamped to this.
    pub max_delay: Duration,
}

impl Default for RetryPolicy {
    fn default() -> Self {
        Self {
            max_attempts: 4,
            base_delay: Duration::from_millis(500),
            max_delay: Duration::from_secs(8),
        }
    }
}

impl RetryPolicy {
    /// Exponential backoff after failed attempt `attempt` (1-based):
    /// `base_delay * 2^(attempt - 1)`, capped at `max_delay`.
    pub fn delay_for(&self, attempt: u32) -> Duration {
        let scale = 2u32.saturating_pow(attempt.saturating_sub(1));
        self.base_delay.saturating_mul(scale).min(self.max_delay)
    }

    /// How long to wait before retrying a failed attempt, or `None` when
    /// the failure is permanent (non-retryable status, or attempts
    /// exhausted). `retry_after_secs` is a parsed `Retry-After` header
    /// (seconds form only; HTTP-date forms fall back to the backoff).
    pub fn status_wait(&self, status: u16, attempt: u32, retry_after_secs: Option<u64>) -> Option<Duration> {
        if attempt >= self.max_attempts {
            return None;
        }
        let retryable = status == 429 || (500..=599).contains(&status);
        if !retryable {
            return None;
        }
        match retry_after_secs {
            Some(secs) => Some(Duration::from_secs(secs).min(self.max_delay)),
            None => Some(self.delay_for(attempt)),
        }
    }
}

/// Parse a `Retry-After` header value (integer seconds only). HTTP-date
/// forms are not parsed — the caller falls back to exponential backoff.
pub fn parse_retry_after(value: &str) -> Option<u64> {
    value.trim().parse::<u64>().ok()
}

/// A live Horizons HTTP client. Requires the `net` feature (reqwest + tokio).
#[cfg(feature = "net")]
pub struct HorizonsClient {
    http: reqwest::Client,
    base_url: String,
    /// Retry/backoff policy for transient failures (M9, D75).
    policy: RetryPolicy,
}

#[cfg(feature = "net")]
impl HorizonsClient {
    /// Per-request timeout budget (M9): a hung endpoint must fail into the
    /// retry ladder, not wedge the single worker thread (D30).
    pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
    /// Whole-request cap (send + body read), generous for large windows.
    pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(60);

    /// Create a client against the default endpoint.
    pub fn new() -> Result<Self, EphemerisError> {
        Self::with_base_url(DEFAULT_BASE_URL)
    }

    /// Create a client against a custom endpoint (useful for tests / mirrors).
    pub fn with_base_url(url: impl Into<String>) -> Result<Self, EphemerisError> {
        let http = reqwest::Client::builder()
            .connect_timeout(Self::CONNECT_TIMEOUT)
            .timeout(Self::REQUEST_TIMEOUT)
            .build()
            .map_err(EphemerisError::Request)?;
        Ok(Self {
            http,
            base_url: url.into(),
            policy: RetryPolicy::default(),
        })
    }

    /// Override the retry/backoff policy (tests, mirrors, tuning).
    pub fn with_retry_policy(mut self, policy: RetryPolicy) -> Self {
        self.policy = policy;
        self
    }

    /// The policy this client retries with.
    pub fn retry_policy(&self) -> RetryPolicy {
        self.policy
    }

    /// Run a request and return the raw response body as text, retrying
    /// transient failures per [`Self::retry_policy`] (D75):
    ///
    /// - transport errors (connect/timeout/reset) → exponential backoff;
    /// - HTTP 429/5xx → backoff, honouring `Retry-After` (seconds, clamped
    ///   to `max_delay`);
    /// - every other non-success status (4xx included) → permanent,
    ///   surfaced as [`crate::ephemeris::EphemerisError::HttpStatus`].
    pub async fn fetch(&self, req: &HorizonsRequest) -> Result<String, EphemerisError> {
        let url = format!("{}?{}", self.base_url, req.query());
        let mut attempt: u32 = 1;
        loop {
            // Transport level: connection failures/timeouts are transient.
            let resp = match self.http.get(&url).send().await {
                Ok(resp) => resp,
                Err(e) => {
                    if attempt >= self.policy.max_attempts {
                        return Err(EphemerisError::Request(e));
                    }
                    tokio::time::sleep(self.policy.delay_for(attempt)).await;
                    attempt += 1;
                    continue;
                }
            };
            // HTTP level: 429/5xx retry (Retry-After honoured, clamped);
            // anything else non-success is permanent.
            let status = resp.status();
            if status.is_success() {
                return resp.text().await.map_err(EphemerisError::Request);
            }
            let wait = self.policy.status_wait(
                status.as_u16(),
                attempt,
                resp.headers()
                    .get(reqwest::header::RETRY_AFTER)
                    .and_then(|v| v.to_str().ok())
                    .and_then(parse_retry_after),
            );
            match wait {
                Some(delay) => {
                    tokio::time::sleep(delay).await;
                    attempt += 1;
                }
                None => return Err(EphemerisError::HttpStatus(status.as_u16())),
            }
        }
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
        let text = self.fetch(req).await?;
        let result = extract_result(&text)?;
        match parse_vectors_csv(&result) {
            Ok(recs) => Ok(recs),
            // D100: the API PAIRS a block-less `result` with its `error`
            // field when it refuses the window (e.g. START_TIME before the
            // target's ephemeris availability — "No ephemeris for target
            // … prior to …"). Ride the envelope's reason into the error so
            // callers surface it in the failure message and the worker can
            // clamp-retry against the stated bound.
            Err(EphemerisError::NoDataBlock { .. }) => Err(EphemerisError::NoDataBlock { api_error: envelope_error(&text) }),
            Err(other) => Err(other),
        }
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
        .ok_or_else(|| EphemerisError::MissingResult { api_error: envelope_error(text) })
}

/// The `error` field of a Horizons JSON envelope, when present.
///
/// The API can PAIR an error with a `result` narrative: a VECTORS window
/// whose `START_TIME` precedes the target's ephemeris availability is
/// refused WHOLESALE (D100 — docs/horizons-api.md finding 13):
/// `error: "No ephemeris for target … prior to …"` + the body's narrative
/// in `result`, no `$$SOE` block. Callers surface the text in failure
/// messages ([`EphemerisError::NoDataBlock`] / [`EphemerisError::MissingResult`])
/// and the worker clamp-retries against the bound stated in it.
///
/// Pure function (serde_json only) — available in every build, including WASM.
pub fn envelope_error(text: &str) -> Option<String> {
    let value: serde_json::Value = serde_json::from_str(text).ok()?;
    value
        .get("error")
        .and_then(serde_json::Value::as_str)
        .map(str::to_string)
}

/// Safety margin (seconds) added to a parsed availability bound when the
/// worker clamps a refused window's start: the wire format is whole
/// seconds (`to_horizons_dt` rounds) while the bound itself carries
/// sub-second precision ("…19:42:09.1824 TDB"), so a clamped start must
/// never round back below the bound. 60 s keeps the retry comfortably
/// inside the API's own accepted window (a start one minute past the
/// bound was verified live against MMX −239 on 2026-12-31).
pub const AVAILABILITY_MARGIN_SECS: f64 = 60.0;

/// Which edge of the requested window an availability bound constrains —
/// the refusal states it, and the worker clamps that edge accordingly
/// (D100/D101).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum AvailabilitySide {
    /// "… prior to B …" — the window's `START_TIME` precedes availability;
    /// the worker lifts the start to B (+ margin).
    Before,
    /// "… after B …" — the window's `STOP_TIME` exceeds availability; the
    /// worker lowers the stop to B (− margin).
    After,
}

/// The availability bound stated in a Horizons "no ephemeris" refusal, as
/// a Julian Date (UT), plus the window edge it constrains.
///
/// The live phrasings (both verified against MMX −239):
/// `No ephemeris for target "MMX (spacecraft)" prior to A.D. 2026-OCT-19
/// 19:42:09.1824 TDB` (2026-12-31 — a cell window starting before the
/// 2026-10-19 launch) and `No ephemeris for target "MMX (spacecraft)"
/// after A.D. 2027-JAN-16 00:01:09.1843 TDB` (2027-01-01 — a December
/// cell window reaching past the 2027-01-16 end of ephemeris). Either
/// way the API refuses the WHOLE window (it does NOT serve the
/// in-availability part) and names the edge: `START` (Before) or `STOP`
/// (After).
///
/// Hand-rolled, no regex (D4): locate the marker ("prior to" / "after" —
/// the one that appears), skip the optional `A.D. `/`B.C. ` era tag, then
/// `YYYY-MON-DD` (three-letter month names, case-insensitive) plus an
/// optional `HH:MM:SS[.frac]` time-of-day (the sub-second fraction is
/// dropped — meaningless on a whole-second wire, and
/// [`AVAILABILITY_MARGIN_SECS`] covers the rounding). Anything else
/// — a different phrasing, a garbage month, trailing junk — answers
/// `None`: an unparseable refusal must surface the API's text, never
/// clamp against a guessed bound.
pub fn availability_bound(err: &str) -> Option<(f64, AvailabilitySide)> {
    // The marker states which edge falls outside availability; take the
    // one that appears (the live phrasing carries exactly one). A marker
    // inside a quoted target name only ever fails the date parse below —
    // never a clamp against a guessed bound.
    let (at, side) = match (err.find("prior to"), err.find("after")) {
        (Some(a), Some(b)) if a <= b => (a + "prior to".len(), AvailabilitySide::Before),
        (Some(_a), Some(b)) => (b + "after".len(), AvailabilitySide::After),
        (Some(a), None) => (a + "prior to".len(), AvailabilitySide::Before),
        (None, Some(b)) => (b + "after".len(), AvailabilitySide::After),
        (None, None) => return None,
    };
    let mut rest = err[at..].trim_start();
    let mut bc = false;
    if let Some(tag) = rest.strip_prefix("A.D.") {
        rest = tag.trim_start();
    } else if let Some(tag) = rest.strip_prefix("B.C.") {
        bc = true;
        rest = tag.trim_start();
    }
    let mut toks = rest.split_whitespace();
    let date = toks.next()?;
    let mut parts = date.split('-');
    let mut year: i64 = parts.next()?.parse().ok()?;
    let month = month_code(parts.next()?)?;
    let day: i64 = parts.next()?.parse().ok()?;
    if parts.next().is_some() {
        return None; // trailing junk inside the date token
    }
    // Optional " HH:MM:SS[.frac]" time-of-day; the fraction is dropped
    // (whole-second wire; the margin covers the rounding).
    let mut secs_of_day = 0.0;
    if let Some(t) = toks.next() {
        let head = t.split('.').next().unwrap_or(t);
        let mut tp = head.split(':');
        let h: f64 = tp.next()?.parse().ok()?;
        let mi: f64 = tp.next()?.parse().ok()?;
        let s: f64 = tp.next()?.parse().ok()?;
        if tp.next().is_some() || !(0.0..24.0).contains(&h) || !(0.0..60.0).contains(&mi) || !(0.0..60.0).contains(&s) {
            return None;
        }
        secs_of_day = h * 3600.0 + mi * 60.0 + s;
    }
    if bc {
        year = -year; // astronomical year numbering (unreachable in practice)
    }
    Some((
        crate::time::JD_UNIX_EPOCH
            + crate::time::days_from_civil(year, month, day) as f64
            + secs_of_day / crate::time::SECS_PER_DAY,
        side,
    ))
}

/// The API's three-letter month names (case-insensitive) -> month number.
fn month_code(s: &str) -> Option<i64> {
    match s.to_ascii_uppercase().as_str() {
        "JAN" => Some(1),
        "FEB" => Some(2),
        "MAR" => Some(3),
        "APR" => Some(4),
        "MAY" => Some(5),
        "JUN" => Some(6),
        "JUL" => Some(7),
        "AUG" => Some(8),
        "SEP" => Some(9),
        "OCT" => Some(10),
        "NOV" => Some(11),
        "DEC" => Some(12),
        _ => None,
    }
}

/// The availability bound of a REFUSED window fetch, as a JD plus the
/// window edge it constrains: the bound stated in a
/// [`EphemerisError::NoDataBlock`]'s API text ("… prior to A.D. 2026-OCT-19 …"
/// or "… after A.D. 2027-JAN-16 …"). `None` for every other failure — or a
/// phrasing [`availability_bound`] does not know — so callers just surface
/// the message and never clamp against a guessed bound (D100/D101).
pub fn availability_bound_of(err: &EphemerisError) -> Option<(f64, AvailabilitySide)> {
    match err {
        EphemerisError::NoDataBlock { api_error: Some(s) } => availability_bound(s),
        _ => None,
    }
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
    use crate::time::JulianDate;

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
        assert!(matches!(extract_result("{\"message\":\"bad id\"}"), Err(crate::ephemeris::EphemerisError::MissingResult { .. })));
        assert!(matches!(extract_result("not json"), Err(crate::ephemeris::EphemerisError::Json(_))));
    }

    // --- D100: the refusal envelope's reason + availability bound --------

    #[test]
    fn envelope_error_extracts_the_api_reason() {
        // The live MMX refusal shape (2026-12-31): error AND result paired.
        let e = envelope_error("{\"error\":\"No ephemeris for target \\\"MMX (spacecraft)\\\" prior to A.D. 2026-OCT-19 19:42:09.1824 TDB\",\"result\":\"narrative\"}").unwrap();
        assert!(e.contains("prior to A.D. 2026-OCT-19"));
        // A plain success envelope carries no error.
        assert_eq!(envelope_error("{\"signature\":\"x\",\"result\":\"y\"}"), None);
        // Not JSON -> None (the Json error path owns that case).
        assert_eq!(envelope_error("not json"), None);
    }

    #[test]
    fn missing_result_carries_the_envelope_reason() {
        // An error-only envelope (unknown id shape): the reason rides along.
        let Err(crate::ephemeris::EphemerisError::MissingResult { api_error }) =
            extract_result("{\"error\":\"No ephemeris for target \\\"FOO\\\"\",\"result\":null}")
        else { panic!("expected MissingResult") };
        assert!(api_error.unwrap().contains("No ephemeris for target"));
    }

    #[test]
    fn availability_bound_parses_the_live_mmx_refusal() {
        // The exact envelope error from the live API (2026-12-31, MMX -239,
        // window starting 2026-10-10 — before the 2026-10-19 19:42 launch).
        let err = "No ephemeris for target \"MMX (spacecraft)\" prior to A.D. 2026-OCT-19 19:42:09.1824 TDB";
        let (jd, side) = availability_bound(err).unwrap();
        assert_eq!(side, AvailabilitySide::Before); // the START edge is refused
        // 2026-10-19 19:42:09 UT = JD 2461333.3209375 (the .1824 fraction
        // is dropped — whole-second wire, margin covers the rounding).
        assert!((jd - 2461333.3209375).abs() < 1e-6);
        // The clamped start (bound + margin, JD days) lands after the
        // bound and on the whole-second wire: 19:43:09.
        let clamped = JulianDate(jd + AVAILABILITY_MARGIN_SECS / crate::time::SECS_PER_DAY);
        assert_eq!(clamped.to_horizons_dt().unwrap(), "2026-10-19T19:43:09");
    }

    #[test]
    fn availability_bound_parses_the_live_end_refusal() {
        // The mirror phrasing (verified 2027-01-01, MMX -239, window
        // ending 2027-02-15 — past the 2027-01-16 end of ephemeris;
        // user report: December-2026 cells failed with this).
        let err = "No ephemeris for target \"MMX (spacecraft)\" after A.D. 2027-JAN-16 00:01:09.1843 TDB";
        let (jd, side) = availability_bound(err).unwrap();
        assert_eq!(side, AvailabilitySide::After); // the STOP edge is refused
        // 2027-01-16 00:01:09 UT = JD 2461421.5 + 69/86400 (2461406.5 is
        // 2027-01-01 00:00 UT; +15 d; the .1843 fraction is dropped).
        assert!((jd - (2461421.5 + 69.0 / 86400.0)).abs() < 1e-6);
        // The clamped stop (bound − margin) stays strictly before the
        // bound on the whole-second wire: 2027-01-16T00:00:09.
        let clamped = JulianDate(jd - AVAILABILITY_MARGIN_SECS / crate::time::SECS_PER_DAY);
        assert_eq!(clamped.to_horizons_dt().unwrap(), "2027-01-16T00:00:09");
    }

    #[test]
    fn availability_bound_rejects_junk() {
        // Date-only (no time-of-day) -> UT midnight.
        assert!((availability_bound("no data prior to A.D. 2026-OCT-19").unwrap().0 - 2461332.5).abs() < 1e-9);
        // Lowercase month names are accepted; garbage months are not.
        assert!(availability_bound("prior to A.D. 2026-Oct-19 12:00:00 TDB").is_some());
        assert_eq!(availability_bound("prior to A.D. 2026-FOO-19 12:00:00"), None);
        // No marker / trailing junk in the date token -> None (never clamp
        // against a guessed bound).
        assert_eq!(availability_bound("No ephemeris for target MMX"), None);
        assert_eq!(availability_bound("prior to A.D. 2026-OCT-19x 12:00:00"), None);
        // Out-of-range time -> None.
        assert_eq!(availability_bound("prior to A.D. 2026-OCT-19 25:00:00"), None);
        // The "after" marker parses and rejects junk the same way.
        assert_eq!(
            availability_bound("No ephemeris for target FOO after A.D. 2027-JAN-16 00:01:09 TDB").unwrap().1,
            AvailabilitySide::After
        );
        assert_eq!(availability_bound("after A.D. 2027-FOO-16"), None);
        assert_eq!(availability_bound("after A.D. 2027-JAN-16 25:00:00"), None);
        // The error-level matcher: only NoDataBlock carries a bound.
        assert_eq!(availability_bound_of(&EphemerisError::NoDataBlock { api_error: None }), None);
        assert!(availability_bound_of(&EphemerisError::HttpStatus(400)).is_none());
        // A NoDataBlock with the API's end-refusal text carries the bound
        // AND the edge (the worker clamps the stop).
        let parsed = availability_bound_of(&EphemerisError::NoDataBlock {
            api_error: Some("No ephemeris for target \"MMX (spacecraft)\" after A.D. 2027-JAN-16 00:01:09.1843 TDB".to_string()),
        });
        assert!(parsed.is_some());
        assert_eq!(parsed.unwrap().1, AvailabilitySide::After);
    }

    // --- M9 retry policy (pure — no net feature, WASM-safe) ------------------

    #[test]
    fn retry_backoff_grows_and_caps() {
        let p = RetryPolicy::default();
        assert_eq!(p.delay_for(1), Duration::from_millis(500));
        assert_eq!(p.delay_for(2), Duration::from_secs(1));
        assert_eq!(p.delay_for(3), Duration::from_secs(2));
        assert_eq!(p.delay_for(4), Duration::from_secs(4));
        // Growth is capped (and saturating for absurd attempt counts).
        assert_eq!(p.delay_for(10), Duration::from_secs(8));
        assert_eq!(p.delay_for(u32::MAX), Duration::from_secs(8));
        // Attempt 0 saturates to the base delay (defensive; callers are 1-based).
        assert_eq!(p.delay_for(0), Duration::from_millis(500));
    }

    #[test]
    fn retry_policy_classifies_statuses() {
        let p = RetryPolicy::default();
        // 429 and 5xx are retryable while attempts remain.
        assert_eq!(p.status_wait(429, 1, None), Some(Duration::from_millis(500)));
        assert_eq!(p.status_wait(503, 2, None), Some(Duration::from_secs(1)));
        // Attempts exhausted (max_attempts = 4): no more waiting.
        assert_eq!(p.status_wait(500, 4, None), None);
        assert_eq!(p.status_wait(429, 4, None), None);
        // 4xx is permanent — a malformed request must not be retried.
        assert_eq!(p.status_wait(400, 1, None), None);
        assert_eq!(p.status_wait(404, 3, None), None);
        // Success never waits (the caller never asks, but the answer is sane).
        assert_eq!(p.status_wait(200, 1, None), None);
    }

    #[test]
    fn retry_after_honoured_and_clamped() {
        let p = RetryPolicy::default();
        // Seconds form: honoured when within the cap.
        assert_eq!(p.status_wait(429, 1, Some(2)), Some(Duration::from_secs(2)));
        // Overlong cool-down: clamped to max_delay so the serial worker
        // (D30) never wedges on a server-side sleep.
        assert_eq!(p.status_wait(429, 1, Some(300)), Some(Duration::from_secs(8)));
        // 5xx honours Retry-After too.
        assert_eq!(p.status_wait(503, 1, Some(1)), Some(Duration::from_secs(1)));
        // Parser: integer seconds only; HTTP-date forms fall back to backoff.
        assert_eq!(parse_retry_after(" 30 "), Some(30));
        assert_eq!(parse_retry_after("0"), Some(0));
        assert_eq!(parse_retry_after("Wed, 21 Oct 2026 07:28:00 GMT"), None);
        assert_eq!(parse_retry_after("-1"), None);
        assert_eq!(parse_retry_after("soon"), None);
    }
}
