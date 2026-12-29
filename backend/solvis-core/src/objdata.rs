//! Parser for the narrative "physical properties" block of Horizons
//! `OBJ_DATA=YES` responses.
//!
//! Unlike the `$$SOE` CSV block, this block has no machine-readable markers —
//! just free-form `label = value` pairs whose layout **varies by body type**.
//! The five live-verified formats (fixtures recorded 2026-12-28) are why the
//! parser is deliberately lenient:
//!
//! | Body    | Mass label             | Spin reporting                          |
//! |---------|------------------------|-----------------------------------------|
//! | Jupiter | `Mass x 10^26 (kg)`    | rate + period (`9h 55m 29.711 s`)       |
//! | Venus   | `Mass x10^23 (kg)`     | **negative** rate (retrograde) + `243.018484 d` |
//! | Earth   | `Mass x10^24 (kg)`     | rate only (`Rot. Rate (rad/s)`)         |
//! | Moon    | `Mass, x10^22 kg`      | rate only (`Sid. rot. rate, rad/s`)     |
//! | Sun     | `Mass, 10^24 kg` (`~`) | period only (`Adopted sid. rot. per.`)  |
//!
//! Other variations absorbed: `+-` uncertainty suffixes, `~` approximate-value
//! prefixes, obliquity labelled `Obliquity to orbit` (planets/moons) or
//! `Obliquity to ecliptic` (Sun), and short-form responses (the Sun) that
//! omit the `Target body name: X (id)` header entirely.
//!
//! Decoys that must **not** match (all present in the fixtures):
//! - `Mass-energy conv rate = 4.260 x 10^9 kg/s` — the `10^` sits *after*
//!   the first `=`, which the mass matcher rejects by design.
//! - `Mean motion, rad/s` — orbital mechanics, not spin (no `rot` token).
//! - `Rocky core mass (Mc/M)`, `Earth/Moon mass ratio`, `Mass ratio` — no
//!   `10^` exponent before the `=`.
//! - `Sidereal orb. per.`, `Orbit period`, `Apsidal period` — no `rot` token.
//! - `Volume, km^3` — no `mean`/`radius` after `vol` on the same line.
//! - Footer prose mentioning "rotation"/"obliquity" — the physical block is
//!   at the top of the response, so first-match-wins never reaches it.
//!
//! Pure std + no regex: WASM-safe by construction.

/// Physical metadata extracted from an `OBJ_DATA` response.
///
/// Every field is `Option`: short-form responses (the Sun) omit some, and
/// the visualiser only renders what Horizons actually reports.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct BodyMeta {
    /// Body name as reported by `Target body name: X (id)`. `None` for
    /// short-form responses (e.g. the Sun) that omit the header.
    pub name: Option<String>,
    /// Horizons catalog id parsed from the same header.
    pub id: Option<i64>,
    /// Mass in kg, normalised across the per-body `10^N (kg)` exponents.
    pub mass_kg: Option<f64>,
    /// Volume-mean radius in km — the preferred rendering radius.
    pub vol_mean_radius_km: Option<f64>,
    /// Equatorial radius in km — fallback when no volume-mean is reported.
    pub equatorial_radius_km: Option<f64>,
    /// Sidereal spin rate in rad/s. **Signed**: negative means retrograde
    /// (Venus reports `-0.00000029924`). `None` when only a period is given.
    pub spin_rate_rad_s: Option<f64>,
    /// Sidereal spin period in seconds, parsed from `9h 55m 29.711 s` /
    /// `243.018484 d` / `25.38 d` style durations.
    pub spin_period_s: Option<f64>,
    /// Axial tilt in degrees, as reported (Venus: 177.3 — already encodes
    /// retrograde via the >90° convention).
    pub obliquity_deg: Option<f64>,
}

impl BodyMeta {
    /// The rendering radius: prefer volume-mean, fall back to equatorial.
    pub fn radius_km(&self) -> Option<f64> {
        self.vol_mean_radius_km.or(self.equatorial_radius_km)
    }

    /// Spin period in hours for the visualiser, **signed** so that a negative
    /// period rotates the body retrograde. Prefers the explicit rad/s rate
    /// (D14/D15: Jupiter's displayed period disagrees with its reported rate
    /// by ~0.03%, and the rate is the authoritative value); falls back to the
    /// reported period (prograde by IAU convention, e.g. the Sun).
    pub fn spin_period_hr(&self) -> Option<f64> {
        if let Some(rate) = self.spin_rate_rad_s {
            Some((std::f64::consts::TAU / rate) / 3600.0)
        } else {
            self.spin_period_s.map(|s| s / 3600.0)
        }
    }
}

/// Parse the `result` text of an `OBJ_DATA=YES` Horizons response.
///
/// Scans line-by-line (fields never cross line boundaries, which is what
/// keeps same-line two-column layouts and footer prose decoys apart) and
/// fills each field at its **first** match — the physical block is always at
/// the top of the response, so later prose can never override it.
pub fn parse_obj_data(result: &str) -> BodyMeta {
    let mut meta = BodyMeta::default();
    for line in result.lines() {
        let lower = line.to_lowercase();
        if meta.name.is_none() && meta.id.is_none() {
            if let Some((name, id)) = parse_target_header(&lower, line) {
                meta.name = Some(name);
                meta.id = Some(id);
            }
        }
        if meta.mass_kg.is_none() {
            if let Some((value, exp)) = parse_mass(&lower) {
                meta.mass_kg = Some(value * 10f64.powi(exp));
            }
        }
        if meta.vol_mean_radius_km.is_none() {
            if let Some(v) = parse_vol_mean_radius(&lower) {
                meta.vol_mean_radius_km = Some(v);
            }
        }
        if meta.equatorial_radius_km.is_none() {
            if let Some(v) = parse_equatorial_radius(&lower) {
                meta.equatorial_radius_km = Some(v);
            }
        }
        if meta.spin_rate_rad_s.is_none() {
            if let Some(v) = parse_spin_rate(&lower) {
                meta.spin_rate_rad_s = Some(v);
            }
        }
        if meta.spin_period_s.is_none() {
            if let Some(v) = parse_spin_period(&lower) {
                meta.spin_period_s = Some(v);
            }
        }
        if meta.obliquity_deg.is_none() {
            if let Some(v) = parse_obliquity(&lower) {
                meta.obliquity_deg = Some(v);
            }
        }
    }
    meta
}

/// Check that a parsed `OBJ_DATA` response describes the body we asked for.
///
/// Short-form responses (the Sun) omit the `Target body name:` header
/// entirely — that is **tolerated** (`true`): there is nothing to contradict.
/// A header naming a *different* catalog id is a mismatch: Horizons silently
/// resolved some other body (alias or typo'd id), and callers should surface
/// it rather than paint the wrong object.
///
/// Name comparison is deliberately **not** part of this check — Horizons
/// resolves ids to canonical names that may differ from the catalog's
/// (e.g. id 399 is reported as `Earth`), so the catalog id, not the name,
/// is the authoritative identity.
pub fn target_matches(meta: &BodyMeta, expected: crate::catalog::BodyId) -> bool {
    match meta.id {
        None => true,
        Some(id) => id == expected.0,
    }
}

/// Find `needle` in `haystack` at or after byte index `from`.
fn find_from(haystack: &str, needle: &str, from: usize) -> Option<usize> {
    haystack.get(from..)?.find(needle).map(|p| from + p)
}

/// `Target body name: Jupiter (599)  {source: ...}` → `("Jupiter", 599)`.
///
/// Absent from short-form responses (the Sun) — the caller tolerates `None`.
/// The name preserves the original casing (the match is located on the
/// lowercased line, but the slice is taken from the original).
fn parse_target_header(lower: &str, original: &str) -> Option<(String, i64)> {
    const MARKER: &str = "target body name:";
    let p = lower.find(MARKER)?;
    let rest = original.get(p + MARKER.len()..)?;
    let open = rest.find('(')?;
    let name = rest.get(..open)?.trim().to_string();
    let after = rest.get(open + 1..)?;
    let close = after.find(')')?;
    let id = after.get(..close)?.trim().parse::<i64>().ok()?;
    if name.is_empty() {
        return None;
    }
    Some((name, id))
}

/// Parse the leading numeric value of a Horizons field, tolerating the
/// verified decorations: `~` approximate-value prefix, `+-` uncertainty
/// suffix (we stop at the `+`), leading `+`/`-` sign (Venus spin rate),
/// and arbitrary leading whitespace. An `e`/`E` exponent is also accepted
/// (`1.7966e-4`); all five verified fixtures report plain decimals, but
/// accepting the exponent removes a silent-truncation trap (stopping at
/// `e` would otherwise yield `1.7966` for `1.7966e-4`).
///
/// `6371.01+-0.02` → `6371.01`; `~1988410` → `1988410.0`;
/// `-0.00000029924` → `-2.9924e-7`; `2.2+-.5` → `2.2`;
/// `1.7966e-4` → `1.7966e-4`.
fn parse_leading_number(s: &str) -> Option<f64> {
    let mut chars = s.chars().peekable();
    loop {
        match chars.peek() {
            Some(c) if c.is_whitespace() => {
                chars.next();
            }
            Some('~') => {
                chars.next();
            }
            _ => break,
        }
    }
    let mut sign = 1.0f64;
    match chars.peek() {
        Some('+') => {
            chars.next();
        }
        Some('-') => {
            sign = -1.0;
            chars.next();
        }
        _ => {}
    }
    let mut num = String::new();
    let mut seen_dot = false;
    while let Some(c) = chars.peek() {
        if c.is_ascii_digit() {
            num.push(*c);
            chars.next();
        } else if *c == '.' && !seen_dot {
            num.push('.');
            seen_dot = true;
            chars.next();
        } else {
            break;
        }
    }
    if num.is_empty() || num == "." {
        return None;
    }
    let mut value = num.parse::<f64>().ok()?;
    // Optional `e`/`E` exponent. A malformed exponent (e.g. `e` followed by
    // prose) is *not* an error: we keep the mantissa and stop, mirroring how
    // the `+-` suffix is handled.
    if matches!(chars.peek(), Some('e') | Some('E')) {
        chars.next();
        let mut exp_sign = 1;
        if matches!(chars.peek(), Some('+') | Some('-')) {
            if chars.peek() == Some(&'-') {
                exp_sign = -1;
            }
            chars.next();
        }
        let mut exp = String::new();
        while matches!(chars.peek(), Some(c) if c.is_ascii_digit()) {
            exp.push(chars.next().unwrap());
        }
        if !exp.is_empty() {
            if let Ok(e) = exp.parse::<i32>() {
                value *= 10f64.powi(exp_sign * e);
            }
        }
    }
    Some(value * sign)
}

/// Parse a Horizons duration into seconds.
///
/// Verified forms: `9h 55m 29.711 s`, `243.018484 d`, `25.38 d`.
/// Each `<number> <unit>` pair contributes `number * factor`; parsing stops
/// at the first token that isn't a unit. At least one unit is required —
/// a bare number is not a duration.
fn parse_duration(s: &str) -> Option<f64> {
    let bytes = s.as_bytes();
    let mut pos = 0usize;
    let mut total = 0.0f64;
    let mut units_seen = 0;
    loop {
        while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
            pos += 1;
        }
        let (value, next) = match take_number_at(s, pos) {
            Some(v) => v,
            None => break,
        };
        pos = next;
        while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
            pos += 1;
        }
        let factor = match s[pos..].chars().next() {
            Some('d') => {
                pos += 1;
                86_400.0
            }
            Some('h') => {
                pos += 1;
                3_600.0
            }
            Some('m') => {
                pos += 1;
                60.0
            }
            Some('s') => {
                pos += 1;
                1.0
            }
            _ => break,
        };
        total += value * factor;
        units_seen += 1;
    }
    if units_seen == 0 {
        None
    } else {
        Some(total)
    }
}

/// Read a numeric literal (digits + at most one dot) at byte offset `pos`.
/// Returns `(value, end_offset)`; `None` if no digit starts at `pos`.
fn take_number_at(s: &str, pos: usize) -> Option<(f64, usize)> {
    let bytes = s.as_bytes();
    let mut end = pos;
    let mut seen_dot = false;
    let mut seen_digit = false;
    while end < bytes.len() {
        let b = bytes[end];
        if b.is_ascii_digit() {
            end += 1;
            seen_digit = true;
        } else if b == b'.' && !seen_dot {
            end += 1;
            seen_dot = true;
        } else {
            break;
        }
    }
    if !seen_digit {
        return None;
    }
    let num = s[pos..end].trim_end_matches('.');
    if num.is_empty() {
        return None;
    }
    num.parse::<f64>().ok().map(|v| (v, end))
}

/// `mass` token → `10^N` exponent → `=` → value. Returns `(value, exponent)`.
///
/// The exponent must sit **between** the `mass` token and the first `=`
/// after it — this is what rejects both verified decoy families:
/// - Sun: `Mass-energy conv rate = 4.260 x 10^9 kg/s` (exponent *after* `=`)
/// - Moon/Venus: `Earth/Moon mass ratio = …`, `Mass ratio (Sun/Venus)= …`
///   (no exponent at all)
///
/// All five real labels keep the exponent in the label itself —
/// `Mass x 10^26 (kg)`, `Mass x10^23 (kg)`, `Mass x10^24 (kg)`,
/// `Mass, x10^22 kg`, `Mass, 10^24 kg` — and the value tolerates `~`
/// prefixes and `+-` suffixes via [`parse_leading_number`].
fn parse_mass(lower: &str) -> Option<(f64, i32)> {
    const TOKEN: &str = "mass";
    let after_token = find_from(lower, TOKEN, 0)? + TOKEN.len();
    let eq = find_from(lower, "=", after_token)?;
    let label = lower.get(after_token..eq)?;
    let caret = label.find("10^")? + 3;
    let mut exp = String::new();
    if label[caret..].starts_with('-') {
        exp.push('-');
    }
    for b in label[caret..].bytes() {
        if b.is_ascii_digit() {
            exp.push(b as char);
        } else {
            break;
        }
    }
    let exponent: i32 = if exp.is_empty() || exp == "-" {
        return None;
    } else {
        exp.parse().ok()?
    };
    let value = parse_leading_number(lower.get(eq + 1..)?)?;
    Some((value, exponent))
}

/// `vol` → `mean` → `radius` → `=` → value (volume-mean radius, km).
///
/// The position-aware chain rejects `Volume, km^3` / `Volume (x10^10 km^3)`
/// lines (no `mean`/`radius` after `vol` on the same line) while matching
/// all five real spellings, including the Moon/Sun comma form
/// (`Vol. mean radius, km`).
fn parse_vol_mean_radius(lower: &str) -> Option<f64> {
    let vol = find_from(lower, "vol", 0)?;
    let mean = find_from(lower, "mean", vol + 3)?;
    let radius = find_from(lower, "radius", mean + 4)?;
    let eq = find_from(lower, "=", radius + 6)?;
    parse_leading_number(lower.get(eq + 1..)?)
}

/// `equ` → `radius` → `=` → value (equatorial radius, km).
///
/// The short `equ` token covers all three real spellings verified in the
/// fixtures: `Equat. radius (1 bar)` (Jupiter), `Equ. radius, km` (Earth)
/// and `Equatorial Radius, Re` (Venus) — note Earth *abbreviates*, so an
/// `equat` token would miss it. The position-aware chain rejects every
/// `equ` decoy present in the fixtures (Earth's `g_e … (equatorial)`
/// gravity line, Venus's `Equ. gravity` line, the ephemeris-header
/// `pole/equ` / `Equator_a` lines, and footer "true equator" prose):
/// none carries a `radius` token after `equ` on the same line, and each
/// real label precedes any decoy, so first-match-wins locks it in. Moon
/// and Sun report no equatorial radius — `None` is correct and
/// [`BodyMeta::radius_km`] falls back to volume-mean. `Polar radius`
/// lines never match (no `equ` token).
fn parse_equatorial_radius(lower: &str) -> Option<f64> {
    let equ = find_from(lower, "equ", 0)?;
    let radius = find_from(lower, "radius", equ + 3)?;
    let eq = find_from(lower, "=", radius + 6)?;
    parse_leading_number(lower.get(eq + 1..)?)
}

/// `rot` → `rate` → `=` → value (sidereal spin rate, rad/s, **signed**).
///
/// The `rot` token is what separates spin from orbital mechanics: every
/// verified decoy (`Mean motion, rad/s`, `Sidereal orb. per.`,
/// `Orbit period`, `Apsidal period`, `Mean solar day`) lacks it. Venus's
/// negative rate (retrograde, `-0.00000029924`) parses through
/// [`parse_leading_number`]'s sign handling. The Sun reports no rate —
/// `None` is correct.
fn parse_spin_rate(lower: &str) -> Option<f64> {
    let rot = find_from(lower, "rot", 0)?;
    let rate = find_from(lower, "rate", rot + 3)?;
    let eq = find_from(lower, "=", rate + 4)?;
    parse_leading_number(lower.get(eq + 1..)?)
}

/// `rot` → `per` → `=` → duration in seconds (sidereal spin period).
///
/// Matches `Sid. rot. period (III)= 9h 55m 29.711 s` (Jupiter),
/// `Sidereal rot. period = 243.018484 d` (Venus) and the Sun's
/// `Adopted sid. rot. per.= 25.38 d`. Orbital-period decoys never match
/// because they carry no `rot` token before `per`. Earth and Moon report
/// no period — `None` is correct (their rates are given instead).
fn parse_spin_period(lower: &str) -> Option<f64> {
    let rot = find_from(lower, "rot", 0)?;
    let per = find_from(lower, "per", rot + 3)?;
    let eq = find_from(lower, "=", per + 3)?;
    parse_duration(lower.get(eq + 1..)?)
}

/// `obliquity` → `=` → value (degrees, as reported).
///
/// Matches `Obliquity to orbit` (Jupiter 3.13°, Venus 177.3°, Earth
/// 23.4392911°, Moon 6.67°) and the Sun's `Obliquity to ecliptic = 7.25`.
/// No decoys exist in the verified fixtures; footer prose that mentions
/// obliquity is unreachable because the physical block is scanned first
/// and each field fills at its first match.
fn parse_obliquity(lower: &str) -> Option<f64> {
    let token = find_from(lower, "obliquity", 0)?;
    let eq = find_from(lower, "=", token + 9)?;
    parse_leading_number(lower.get(eq + 1..)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::BodyId;

    #[test]
    fn parse_leading_number_strips_tilde_and_uncertainty() {
        assert_eq!(parse_leading_number(" ~1988410"), Some(1988410.0));
        assert_eq!(parse_leading_number(" 5.97219+-0.0006"), Some(5.97219));
        assert_eq!(parse_leading_number("-0.00000029924"), Some(-0.00000029924));
        assert_eq!(parse_leading_number("no digits here"), None);
    }

    #[test]
    fn parse_duration_handles_mixed_units() {
        assert_eq!(parse_duration(" 9h 55m 29.711 s"), Some(9.0 * 3600.0 + 55.0 * 60.0 + 29.711));
        assert_eq!(parse_duration(" 243.018484 d"), Some(243.018484 * 86400.0));
        assert_eq!(parse_duration(" 25.38 d"), Some(25.38 * 86400.0));
        // A bare number with no unit is *not* a duration (guards against
        // matching a stray `per = 5` line).
        assert_eq!(parse_duration(" 5"), None);
    }

    #[test]
    fn target_matches_tolerates_missing_header_and_flags_id_conflicts() {
        // Short-form Sun response: no header ⇒ tolerated.
        let sun = parse_obj_data("Solar radius (IAU2015) = 695700.0 km\n");
        assert!(target_matches(&sun, BodyId::SUN));

        // Jupiter header with matching id.
        let jup = parse_obj_data("Target body name: Jupiter (599)  {source: jup365_merged}\n");
        assert!(target_matches(&jup, BodyId::JUPITER));
        assert!(!target_matches(&jup, BodyId::MOON), "wrong requested id must mismatch");

        // The Earth geocenter header (399) matches the EARTH id — and, with
        // the renumbered catalog (D20), no longer the EMB id (3).
        let earth = parse_obj_data("Target body name: Earth (399)   {source: DE441}\n");
        assert!(target_matches(&earth, BodyId::EARTH));
        assert!(!target_matches(&earth, BodyId::EMB), "EMB is id 3, not 399");
    }

    #[test]
    fn minimal_inline_response_parses() {
        let text = concat!(
            " Target body name: Mars (499)\n",
            " Mass x10^23 (kg) = 6.4171+-0.00004\n",
            " Vol. mean radius, km = 3389.92\n",
            " Sid. rot. rate, rad/s = 1.7966e-4\n",
            " Obliquity to orbit = 25.19\n",
        );
        let meta = parse_obj_data(text);
        assert_eq!(meta.name.as_deref(), Some("Mars"));
        assert_eq!(meta.id, Some(499));
        // `6.4171 * 1e23` rounds in f64 — compare with relative tolerance.
        let m = meta.mass_kg.expect("mass parsed");
        assert!((m - 6.4171e23).abs() / 6.4171e23 < 1e-12, "mass {m:e}");
        assert_eq!(meta.vol_mean_radius_km, Some(3389.92));
        // Scientific-notation rate: `1.7966e-4` must not silently truncate
        // to `1.7966` (the exponent support added above).
        let rate = meta.spin_rate_rad_s.expect("rate parsed");
        assert!((rate - 1.7966e-4).abs() / 1.7966e-4 < 1e-12, "rate {rate:e}");
        assert_eq!(meta.obliquity_deg, Some(25.19));
        assert!(meta.spin_period_s.is_none());
        // Rate-derived period ≈ 655.2 h ≈ 1.03 Mars days… (Mars day ≈ 24.6 h;
        // this inline figure is synthetic — only the plumbing is asserted).
        assert!(meta.spin_period_hr().unwrap() > 0.0);
    }
}
