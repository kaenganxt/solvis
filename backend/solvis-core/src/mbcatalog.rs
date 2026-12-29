//! Parser for the fixed-column major-bodies listing returned by Horizons
//! `COMMAND=MB` — the **authoritative** id↔name table for the solar system.
//!
//! Why this exists: Horizons v4.98e renumbered several classic NAIF ids
//! (the Moon is 301, not 400; `400` is the asteroid Ducrosa), and hardcoded
//! ids drift silently. The plan therefore requires validating every curated
//! id against this listing rather than trusting constants (see D20).
//!
//! ## Response format (verified live 2026-12-28, fixture `mb_catalog.json`)
//!
//! The `result` text is a banner, a column header, a dashed separator, then
//! one fixed-width row per body (827 in the recorded fixture), then a
//! match-count trailer:
//!
//! ```text
//! *******************************************************************************
//!  Multiple major-bodies match string "*"
//!
//!   ID#      Name                               Designation  IAU/aliases/other
//!   -------  ---------------------------------- -----------  -------------------
//!         0  Solar System Barycenter                         SSB
//!         3  Earth-Moon Barycenter                           EMB
//!       301  Moon                                            Luna
//!       399  Earth                                           Geocenter
//!      -31  Voyager 1 (spacecraft)             1977-084A
//! 953092511  2001 QW322 (primary body)
//!   ...
//!    Number of matches =         827 . Use ID# to make unique selection.
//! *******************************************************************************
//! ```
//!
//! Column offsets are taken from the header row itself (self-describing, so
//! a layout change surfaces as [`MbCatalogError::MissingHeader`] instead of
//! silently misparsed data). Two verified quirks the parser absorbs:
//!
//! - **Overflowing names**: ~23 spacecraft rows have names longer than the
//!   35-char Name column; the overflow fuses with the Designation column
//!   (`LCROSS Centaur Impactor (spacecraft2009-031B`). Column slicing keeps
//!   the id exact and truncates the name at the column edge — the only
//!   lossy case, and harmless for id validation / prefix name search.
//! - **Unnamed bodies**: 298 rows (mostly moons/asteroids) have an empty
//!   Name column, sometimes with a Designation (`S2010_J1`) or fully empty
//!   (13 id-only rows). `name` is the empty string for those.
//!
//! No regex, no allocation-heavy scanning: hand-rolled like [`crate::objdata`]
//! so the crate stays WASM-safe.

use thiserror::Error;

/// One row of the Horizons `COMMAND=MB` major-bodies listing.
#[derive(Debug, Clone, PartialEq)]
pub struct MbEntry {
    /// Horizons catalog id (the authoritative one — never a hardcoded guess).
    pub id: i64,
    /// Display name. Empty for unnamed bodies (provisionally-designated
    /// moons/asteroids); overflowed spacecraft names truncate at the column.
    pub name: String,
    /// Designation column: IAU minor-planet number, mission tag, or a common
    /// name (`Sol`, `Luna`, `EMB`, `134340`, `1977-084A`). `None` when blank.
    pub designation: Option<String>,
    /// IAU/aliases/other column (e.g. `2020 SO`, `HST`). `None` when blank.
    pub aliases: Option<String>,
}

/// Errors parsing an `MB` listing.
#[derive(Debug, Error)]
pub enum MbCatalogError {
    /// The response carried no `ID#`/`Name` header row — not an MB listing
    /// (wrong command, API error text, or a layout change).
    #[error("response is not an MB listing: no column header row found")]
    MissingHeader,
}

/// Parse the full text of an `MB` listing into catalog entries.
///
/// Non-data lines (banner, header, separator, match-count trailer, prose)
/// are skipped by the "row must start with an id" rule. The id column is
/// validated against the header-declared Name offset, so a hypothetical row
/// whose *name* begins with digits can never be mistaken for an id.
pub fn parse_mb_catalog(text: &str) -> Result<Vec<MbEntry>, MbCatalogError> {
    // Locate the header row and derive column offsets from it.
    let header = text
        .lines()
        .find(|l| l.contains("ID#") && l.contains("Name"))
        .ok_or(MbCatalogError::MissingHeader)?;
    let name_at = header.find("Name").expect("checked above");
    // Designation / IAU columns are optional in principle: when the header
    // does not name them, the columns simply extend to end-of-line (and
    // parse as empty → `None`).
    let desig_at = header.find("Designation").unwrap_or(header.len());
    let iau_at = header.find("IAU").unwrap_or(header.len());

    let mut entries = Vec::new();
    for line in text.lines() {
        let Some(id) = parse_id_column(line, name_at) else {
            continue; // banner / header / separator / trailer / blank
        };
        let entry = MbEntry {
            id,
            name: field(line, name_at, desig_at).unwrap_or_default(),
            designation: field(line, desig_at, iau_at),
            aliases: field(line, iau_at, line.len()),
        };
        entries.push(entry);
    }
    Ok(entries)
}

/// Parse a leading (optionally negative) integer that lies entirely within
/// the id column.
///
/// Rejects rows whose digit run reaches into the Name column — those have no
/// id (a name like `2001 QW322` must not become a phantom id).
fn parse_id_column(line: &str, id_col_end: usize) -> Option<i64> {
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len() && bytes[i] == b' ' {
        i += 1;
    }
    let mut negative = false;
    if i < bytes.len() && bytes[i] == b'-' {
        negative = true;
        i += 1;
    }
    let start = i;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
    }
    if i == start || i > id_col_end {
        return None;
    }
    let mut buf = String::with_capacity(1 + i - start);
    if negative {
        buf.push('-');
    }
    // Safe: the scanned range is pure ASCII digits and at most one '-'.
    buf.push_str(&line[start..i]);
    buf.parse::<i64>().ok()
}

/// Extract `line[start..end]`, clamped to the line length and to character
/// boundaries, trimmed; `None` when the result is empty.
fn field(line: &str, start: usize, end: usize) -> Option<String> {
    let end = end.min(line.len());
    let start = start.min(end);
    // Align to char boundaries (data is ASCII today; this keeps the slice
    // sound if a future listing ever carries non-ASCII names).
    let mut s = start;
    while !line.is_char_boundary(s) {
        s += 1;
    }
    let mut e = end;
    while !line.is_char_boundary(e) && e > s {
        e -= 1;
    }
    if s >= e {
        return None;
    }
    let trimmed = line[s..e].trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A miniature but structurally faithful MB listing (same column layout
    /// as the live response: id right-aligned in 11 chars, 35-char name,
    /// 13-char designation, aliases to end-of-line).
    const MINI: &str = "\
*******************************************************************************
 Multiple major-bodies match string \"*\"

  ID#      Name                               Designation  IAU/aliases/other   
  -------  ---------------------------------- -----------  ------------------- 
        0  Solar System Barycenter                         SSB                  
        3  Earth-Moon Barycenter                           EMB                  
      301  Moon                                            Luna                 
      399  Earth                                           Geocenter            
      -31  Voyager 1 (spacecraft)             1977-084A                         
      551                                     S2010_J1     JLI 2010J1          
 953092511  2001 QW322 (primary body)                                           
   -18900  LCROSS Centaur Impactor (spacecraft2009-031B                         

    Number of matches =           8 . Use ID# to make unique selection.
*******************************************************************************
";

    #[test]
    fn parses_planets_moon_spacecraft_and_trailer() {
        let entries = parse_mb_catalog(MINI).expect("valid listing");
        assert_eq!(entries.len(), 8, "trailer/blank/banner rows must be skipped");

        // Planet/moon "common names" live in the IAU/aliases column, not
        // designation (verified against the live fixture: `Luna` starts at
        // col 59, the spacecraft mission tag `1977-084A` at col 46).
        let moon = entries.iter().find(|e| e.id == 301).expect("moon row");
        assert_eq!(moon.name, "Moon");
        assert_eq!(moon.designation, None);
        assert_eq!(moon.aliases.as_deref(), Some("Luna"));

        let emb = entries.iter().find(|e| e.id == 3).expect("EMB row");
        assert_eq!(emb.name, "Earth-Moon Barycenter");
        assert_eq!(emb.aliases.as_deref(), Some("EMB"));

        let earth = entries.iter().find(|e| e.id == 399).expect("Earth row");
        assert_eq!(earth.name, "Earth");
        assert_eq!(earth.aliases.as_deref(), Some("Geocenter"));

        // Negative spacecraft id + mission-tag designation.
        let v1 = entries.iter().find(|e| e.id == -31).expect("Voyager row");
        assert_eq!(v1.name, "Voyager 1 (spacecraft)");
        assert_eq!(v1.designation.as_deref(), Some("1977-084A"));
    }

    #[test]
    fn unnamed_and_overflow_rows_parse_without_losing_the_id() {
        let entries = parse_mb_catalog(MINI).expect("valid listing");

        // Empty name column, designation present (provisionally-designated moon).
        let s551 = entries.iter().find(|e| e.id == 551).expect("551 row");
        assert_eq!(s551.name, "");
        assert_eq!(s551.designation.as_deref(), Some("S2010_J1"));
        assert_eq!(s551.aliases.as_deref(), Some("JLI 2010J1"));

        // Name that *starts with digits* must not become a phantom id — the
        // id is the 9-digit column value, the name keeps the rest.
        let qfw = entries.iter().find(|e| e.id == 953_092_511).expect("2001 QW322 row");
        assert_eq!(qfw.name, "2001 QW322 (primary body)");

        // Overflowing spacecraft name: id exact, name truncated at the
        // 35-char column edge (documented lossy case).
        let lcross = entries.iter().find(|e| e.id == -18_900).expect("LCROSS row");
        assert_eq!(lcross.name, "LCROSS Centaur Impactor (spacecraft");
        assert!(lcross.name.len() <= 35);
        assert_eq!(lcross.designation.as_deref(), Some("2009-031B"));
    }

    #[test]
    fn non_listing_text_is_an_error_not_an_empty_catalog() {
        // An API error envelope (e.g. out-of-bounds id) has no header row.
        let err = parse_mb_catalog("DXREAD: requested IOBJ= 3134619 is out of bounds").unwrap_err();
        assert!(matches!(err, MbCatalogError::MissingHeader));
    }
}