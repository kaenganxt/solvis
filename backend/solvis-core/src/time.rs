//! Time model: Julian Dates and the default simulation window.
//!
//! Horizons expresses time internally as **Julian Date** (JD) values. The
//! core maps between the calendar dates a user selects and the JD stamps the
//! ephemeris returns. The civil-date conversions use Howard Hinnant's
//! well-tested proleptic-Gregorian algorithm (the same one used in C++
//! `chrono`), so they are exact for the full 1960–2035 window and beyond.

/// Start of the default simulation window (calendar date, per decision D2).
pub const DEFAULT_START: &str = "1960-01-01";

/// End of the default simulation window (calendar date, per decision D2).
pub const DEFAULT_END: &str = "2035-01-01";

/// Unix epoch as a Julian Date: 1970-01-01 00:00 UT = JD 2440587.5.
pub const JD_UNIX_EPOCH: f64 = 2_440_587.5;

/// Seconds per day.
pub const SECS_PER_DAY: f64 = 86_400.0;

/// A Julian Date (days since the JD epoch, fractional).
#[derive(Debug, Clone, Copy, PartialEq, PartialOrd)]
pub struct JulianDate(pub f64);

impl JulianDate {
    /// Convert a Julian Date to Unix time (seconds since 1970-01-01 UT).
    pub fn to_unix_secs(&self) -> f64 {
        (self.0 - JD_UNIX_EPOCH) * SECS_PER_DAY
    }

    /// Convert Unix time (seconds) to a Julian Date.
    pub fn from_unix_secs(secs: f64) -> Self {
        JulianDate(JD_UNIX_EPOCH + secs / SECS_PER_DAY)
    }

    /// Convert a calendar date `YYYY-MM-DD` (UT midnight) to a Julian Date.
    pub fn from_calendar(date: &str) -> Option<Self> {
        let (y, m, d) = parse_ymd(date)?;
        Some(JulianDate(JD_UNIX_EPOCH + days_from_civil(y, m, d) as f64))
    }

    /// Convert a Julian Date to a calendar date `YYYY-MM-DD`.
    pub fn to_calendar(&self) -> Option<String> {
        let days = (self.0 - JD_UNIX_EPOCH).floor() as i64;
        let (y, m, d) = civil_from_days(days);
        Some(format!("{y:04}-{m:02}-{d:02}"))
    }

    /// Convert a Julian Date to a calendar datetime string
    /// `YYYY-MM-DD HH:MM:SS` (UT) — the HUD DISPLAY format.
    ///
    /// The live Horizons API silently rejects raw Julian Date strings in
    /// `START_TIME`/`STOP_TIME` (D32: it returns a short properties-only
    /// response with no `$$SOE` block and no error), so the adapter converts
    /// JD floats to calendar strings before querying. The space-separated
    /// form emitted here worked when D32 was recorded (2026-12-28), but the
    /// live API now REJECTS it (`INPUT ERROR in VLADD … Too many constants`
    /// — the space parses as a token separator); the API wire format is
    /// [`Self::to_horizons_dt`]'s ISO 8601 `T` form (verified live
    /// 2026-12-30). Seconds are rounded to the nearest whole second;
    /// sub-second precision is not meaningful for ephemeris window bounds.
    /// Uses integer `div_euclid`/`rem_euclid` on the rounded second count
    /// so the day and time-of-day split is exact (no floating-point
    /// off-by-one at midnight).
    pub fn to_calendar_dt(&self) -> Option<String> {
        let secs = self.to_unix_secs().round();
        if !secs.is_finite() {
            return None;
        }
        let secs_i = secs as i64;
        let days = secs_i.div_euclid(86_400);
        let secs_of_day = secs_i.rem_euclid(86_400);
        let (y, m, d) = civil_from_days(days);
        let h = secs_of_day / 3_600;
        let mi = (secs_of_day % 3_600) / 60;
        let s = secs_of_day % 60;
        Some(format!("{y:04}-{m:02}-{d:02} {h:02}:{mi:02}:{s:02}"))
    }

    /// Convert a Julian Date to the Horizons API wire datetime
    /// `YYYY-MM-DDTHH:MM:SS` (UT) — ISO 8601 with the `T` separator.
    ///
    /// Same second-rounding and Euclidean day/time split as
    /// [`Self::to_calendar_dt`]; only the separator differs, and that is
    /// exactly what the live API cares about: the space-separated form the
    /// API accepted when D32 was recorded (2026-12-28) is rejected as of
    /// 2026-12-30 (`INPUT ERROR in VLADD … Too many constants` — no ephemeris
    /// returned), while the `T` form parses and serves real vectors (verified
    /// live 2026-12-30 against MMX -239 and Earth 399). Date-only
    /// `YYYY-MM-DD` also works, but loses the sub-day window bound the
    /// mission-window row can express.
    pub fn to_horizons_dt(&self) -> Option<String> {
        let secs = self.to_unix_secs().round();
        if !secs.is_finite() {
            return None;
        }
        let secs_i = secs as i64;
        let days = secs_i.div_euclid(86_400);
        let secs_of_day = secs_i.rem_euclid(86_400);
        let (y, m, d) = civil_from_days(days);
        let h = secs_of_day / 3_600;
        let mi = (secs_of_day % 3_600) / 60;
        let s = secs_of_day % 60;
        Some(format!("{y:04}-{m:02}-{d:02}T{h:02}:{mi:02}:{s:02}"))
    }
}

/// Parse `YYYY-MM-DD` into `(year, month, day)`.
fn parse_ymd(s: &str) -> Option<(i64, i64, i64)> {
    let s = s.trim();
    let mut it = s.split('-');
    let y: i64 = it.next()?.parse().ok()?;
    let m: i64 = it.next()?.parse().ok()?;
    let d: i64 = it.next()?.parse().ok()?;
    if it.next().is_some() {
        return None; // trailing junk
    }
    Some((y, m, d))
}

/// Days since 1970-01-01 for a civil date (Hinnant, inverse of
/// [`civil_from_days`]). Exact for the proleptic Gregorian calendar.
/// Crate-internal: `horizons::availability_bound` converts the API's
/// stated availability bounds ("… prior to A.D. 2026-OCT-19 …") through
/// it (D100).
pub(crate) fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    // Shift March-based: Jan/Feb belong to the previous year.
    let y = if m <= 2 { y - 1 } else { y };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400; // [0, 399]
    // Day-of-year with March as month 0: Mar->0 ... Feb->11.
    let mp = if m > 2 { m - 3 } else { m + 9 };
    let doy = (153 * mp + 2) / 5 + d - 1; // [0, 365]
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy; // [0, 146096]
    era * 146_097 + doe - 719_468
}

/// Civil date for a day offset since 1970-01-01 (Hinnant). Exact.
fn civil_from_days(z: i64) -> (i64, i64, i64) {
    // Shift the epoch so the 400-year cycle starts at a March boundary.
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097; // [0, 146096]
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365; // [0, 399]
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    let mp = (5 * doy + 2) / 153; // [0, 11]
    let d = doy - (153 * mp + 2) / 5 + 1; // [1, 31]
    let m = if mp < 10 { mp + 3 } else { mp - 9 }; // [1, 12]
    (y + if m <= 2 { 1 } else { 0 }, m, d)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unix_epoch_is_jd_2440587_5() {
        assert!((JulianDate::from_unix_secs(0.0).0 - 2_440_587.5).abs() < 1e-9);
    }

    #[test]
    fn j2000_and_known_dates() {
        // 2000-01-01 00:00 UT = JD 2451544.5
        let jd = JulianDate::from_calendar("2000-01-01").unwrap();
        assert!((jd.0 - 2451544.5).abs() < 1e-6);
        // 1960-01-01 and 2035-01-01 must parse (default window bounds).
        assert!(JulianDate::from_calendar(DEFAULT_START).is_some());
        assert!(JulianDate::from_calendar(DEFAULT_END).is_some());
        // A leap day.
        let leap = JulianDate::from_calendar("2024-02-29").unwrap();
        assert_eq!(leap.to_calendar().unwrap(), "2024-02-29");
    }

    #[test]
    fn round_trip_calendar() {
        for date in ["1960-01-01", "1999-12-31", "2000-02-29", "2026-12-28", "2035-01-01"] {
            let jd = JulianDate::from_calendar(date).unwrap();
            assert_eq!(jd.to_calendar().unwrap(), date);
        }
    }

    #[test]
    fn days_from_civil_matches_known_offset() {
        // 2000-01-01 is 10957 days after 1970-01-01.
        assert_eq!(days_from_civil(2000, 1, 1), 10_957);
        assert_eq!(civil_from_days(10_957), (2000, 1, 1));
    }

    #[test]
    fn to_calendar_dt_midnight_and_time() {
        // 2000-01-01 00:00 UT = JD 2451544.5
        let jd = JulianDate(2_451_544.5);
        assert_eq!(jd.to_calendar_dt().unwrap(), "2000-01-01 00:00:00");
        // +0.25 d = 06:00 UT.
        let jd6 = JulianDate(2_451_544.75);
        assert_eq!(jd6.to_calendar_dt().unwrap(), "2000-01-01 06:00:00");
        // +0.5 d = noon on the same day (JD 2451545.0 = 2000-01-01 12:00 UT).
        let noon = JulianDate(2_451_545.0);
        assert_eq!(noon.to_calendar_dt().unwrap(), "2000-01-01 12:00:00");
    }

    #[test]
    fn to_calendar_dt_round_trips_from_calendar() {
        for date in ["1960-01-01", "1999-12-31", "2026-12-28", "2035-01-01"] {
            let jd = JulianDate::from_calendar(date).unwrap();
            assert_eq!(jd.to_calendar_dt().unwrap(), format!("{date} 00:00:00"));
        }
    }

    #[test]
    fn to_calendar_dt_before_unix_epoch() {
        // 1969-12-31 00:00 UT is exactly one day before the Unix epoch.
        let jd = JulianDate::from_unix_secs(-86_400.0);
        assert_eq!(jd.to_calendar_dt().unwrap(), "1969-12-31 00:00:00");
        // 23:59:59 on that day.
        let jd2 = JulianDate::from_unix_secs(-1.0);
        assert_eq!(jd2.to_calendar_dt().unwrap(), "1969-12-31 23:59:59");
    }

    #[test]
    fn to_horizons_dt_iso_separator() {
        // Same instants as to_calendar_dt_midnight_and_time, ISO 8601 `T`
        // separator — the form the live API accepts (2026-12-30).
        let jd = JulianDate(2_451_544.5);
        assert_eq!(jd.to_horizons_dt().unwrap(), "2000-01-01T00:00:00");
        let jd6 = JulianDate(2_451_544.75);
        assert_eq!(jd6.to_horizons_dt().unwrap(), "2000-01-01T06:00:00");
        let noon = JulianDate(2_451_545.0);
        assert_eq!(noon.to_horizons_dt().unwrap(), "2000-01-01T12:00:00");
    }

    #[test]
    fn to_horizons_dt_before_unix_epoch_and_nonfinite() {
        // The Euclidean day/time split carries over: pre-epoch days exact.
        let jd = JulianDate::from_unix_secs(-86_400.0);
        assert_eq!(jd.to_horizons_dt().unwrap(), "1969-12-31T00:00:00");
        let jd2 = JulianDate::from_unix_secs(-1.0);
        assert_eq!(jd2.to_horizons_dt().unwrap(), "1969-12-31T23:59:59");
        assert!(JulianDate(f64::NAN).to_horizons_dt().is_none());
        assert!(JulianDate(f64::INFINITY).to_horizons_dt().is_none());
    }
}
