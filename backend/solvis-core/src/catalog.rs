//! Body catalog: typed identifiers and metadata for solar-system objects.
//!
//! Horizons identifies each body by an integer **catalog ID** (see the JPL
//! "Horizons ID" table). The IDs below were cross-checked against a live
//! Horizons query on 2026-12-28. Notably:
//! - The Moon is **301** (a bare `400` request is *not* the Moon — it is the
//!   asteroid Ducrosa).
//! - Heliocentric requests need `CENTER=@10` (a bare `10` is the Earth-site
//!   "Caussols" observatory, not the Sun's barycentric frame).
//! - Spacecraft keep negative IDs (e.g. `-31` = Voyager 1).
//! - The Earth–Moon barycenter is **3** and the Earth geocenter is **399**
//!   (Horizons v4.98e renumbering; the classic "3134619" earth-moon id is
//!   *not* in the catalog — a live request for it returns
//!   `DXREAD: requested IOBJ= 3134619 is out of bounds`). The authoritative
//!   id↔name table is the `COMMAND=MB` listing, parsed by
//!   [`crate::mbcatalog`]; `solvis-cli catalog --live` validates every id
//!   here against it.

use std::collections::HashMap;

use crate::objdata::BodyMeta;

/// A stable numeric identifier for a solar-system body in the Horizons catalog.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct BodyId(pub i64);

impl BodyId {
    /// The Sun (barycentric reference for heliocentric orbits).
    pub const SUN: BodyId = BodyId(10);
    /// Mercury (barycenter).
    pub const MERCURY: BodyId = BodyId(199);
    /// Venus (barycenter).
    pub const VENUS: BodyId = BodyId(299);
    /// Earth-Moon barycenter (Horizons id **3**; *not* 399 — see module docs).
    pub const EMB: BodyId = BodyId(3);
    /// The Earth (geocenter, Horizons id **399**).
    pub const EARTH: BodyId = BodyId(399);
    /// The Moon.
    pub const MOON: BodyId = BodyId(301);
    /// Mars (barycenter).
    pub const MARS: BodyId = BodyId(499);
    /// Jupiter (barycenter).
    pub const JUPITER: BodyId = BodyId(599);
    /// Saturn (barycenter).
    pub const SATURN: BodyId = BodyId(699);
    /// Uranus (barycenter).
    pub const URANUS: BodyId = BodyId(799);
    /// Neptune (barycenter).
    pub const NEPTUNE: BodyId = BodyId(899);
    /// Pluto (barycenter).
    pub const PLUTO: BodyId = BodyId(999);
    /// Voyager 1.
    pub const VOYAGER_1: BodyId = BodyId(-31);
}

/// The broad category a body belongs to. Drives the default visibility rules
/// (planets on by default; moons and spacecraft toggleable).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum BodyKind {
    /// The Sun.
    Star,
    /// A planet or planetary-mass barycenter.
    Planet,
    /// A natural satellite (moon).
    Moon,
    /// A dwarf planet (e.g. Pluto, Ceres, Eris).
    DwarfPlanet,
    /// A spacecraft / probe.
    Spacecraft,
    /// A small body (asteroid / comet) — rarely shown by default.
    SmallBody,
}

/// Metadata for a single body, as understood by the visualiser.
///
/// The physical radius is the mean radius reported by Horizons `OBJ_DATA`
/// (in km). The visualiser multiplies it by a user-controlled "size
/// exaggeration" factor so small bodies remain visible at solar-system scale.
#[derive(Debug, Clone)]
pub struct Body {
    /// Stable Horizons catalog identifier.
    pub id: BodyId,
    /// Human-readable name (used for labels).
    pub name: String,
    /// Category (drives default visibility).
    pub kind: BodyKind,
    /// Parent body for satellites / orbiters (heliocentric bodies use `None`).
    pub parent: Option<BodyId>,
    /// Mean radius in km, if known from `OBJ_DATA`. `None` until fetched.
    pub radius_km: Option<f64>,
    /// Axial tilt in degrees (from `OBJ_DATA`), if known. `None` until fetched.
    pub axial_tilt_deg: Option<f64>,
    /// Spin period in hours (from `OBJ_DATA`), if known. `None` until fetched.
    pub spin_period_hr: Option<f64>,
}

impl Body {
    /// Construct a minimal catalog entry from an id + name + kind.
    pub fn new(id: BodyId, name: impl Into<String>, kind: BodyKind) -> Self {
        Self {
            id,
            name: name.into(),
            kind,
            parent: None,
            radius_km: None,
            axial_tilt_deg: None,
            spin_period_hr: None,
        }
    }

    /// Merge physical properties from a parsed Horizons `OBJ_DATA` response.
    ///
    /// Fields the API does not report (short-form responses omit some) leave
    /// their current value untouched — repeated fetches can only fill or
    /// refresh, never blank. The mapping follows D14/D15: rendering radius
    /// prefers volume-mean over equatorial, and the spin period prefers the
    /// explicit rad/s rate over a displayed duration.
    pub fn apply_obj_data(&mut self, meta: &BodyMeta) {
        if let Some(r) = meta.radius_km() {
            self.radius_km = Some(r);
        }
        if let Some(t) = meta.obliquity_deg {
            self.axial_tilt_deg = Some(t);
        }
        if let Some(hr) = meta.spin_period_hr() {
            self.spin_period_hr = Some(hr);
        }
    }
}

/// A catalog entry with its physical fields pre-baked from `OBJ_DATA` (M10).
///
/// Same shape as [`Body::new`], but radius / axial tilt / spin period are
/// filled from the recorded Horizons fixtures instead of staying `None`
/// until a fetch — the catalog is usable offline, and the visualiser gets
/// real radii / tilts / spins with no network round-trip. The values are
/// mirrored from the fixtures at ±0.01 h spin precision, so a live
/// [`Body::apply_obj_data`] refresh (which only fills or refreshes, never
/// blanks — see its docs) overwrites them with effectively the same numbers
/// and the rendered spin phase never jumps. Pluto reports no obliquity, so
/// its tilt stays `None`; Venus and Uranus report retrograde (negative)
/// spin periods, preserved with their sign.
fn baked_body(
    id: BodyId,
    name: impl Into<String>,
    kind: BodyKind,
    radius_km: f64,
    axial_tilt_deg: Option<f64>,
    spin_period_hr: Option<f64>,
) -> Body {
    let mut body = Body::new(id, name, kind);
    body.radius_km = Some(radius_km);
    body.axial_tilt_deg = axial_tilt_deg;
    body.spin_period_hr = spin_period_hr;
    body
}

/// A collection of bodies keyed by their Horizons id, plus a name lookup.
#[derive(Debug, Clone, Default)]
pub struct Catalog {
    by_id: HashMap<i64, Body>,
    by_name: HashMap<String, i64>,
}

impl Catalog {
    /// Create an empty catalog.
    pub fn new() -> Self {
        Self::default()
    }

    /// Insert a body (replacing any existing body with the same id).
    pub fn insert(&mut self, body: Body) {
        let id = body.id.0;
        self.by_name.insert(body.name.clone(), id);
        self.by_id.insert(id, body);
    }

    /// Look up a body by its Horizons id.
    pub fn get(&self, id: BodyId) -> Option<&Body> {
        self.by_id.get(&id.0)
    }

    /// Look up a body by name (case-insensitive).
    pub fn get_by_name(&self, name: &str) -> Option<&Body> {
        self.by_name.get(&name.to_lowercase())
            .and_then(|id| self.by_id.get(id))
    }

    /// Iterate all bodies (unordered).
    pub fn iter(&self) -> impl Iterator<Item = &Body> {
        self.by_id.values()
    }

    /// Number of bodies in the catalog.
    pub fn len(&self) -> usize {
        self.by_id.len()
    }

    /// Whether the catalog is empty.
    pub fn is_empty(&self) -> bool {
        self.by_id.is_empty()
    }

    /// The default planetary set for the visualiser (Sun + 8 planets + Moon +
    /// Pluto). EMB (id 3, Earth–Moon barycenter) is deliberately absent: it is
    /// a reference point, not a body, so it is never selectable/renderable —
    /// `meta(3)` reports `found:false` and the add-by-ID path refuses it too.
    /// The [`BodyId::EMB`] constant stays (objdata tests / MB catalog use it).
    ///
    /// Physical fields (radius / axial tilt / spin period) are baked from the
    /// recorded `OBJ_DATA` fixtures via [`baked_body`] — see its docs for the
    /// refresh-safety argument. The values below were cross-checked against
    /// the fixtures in `solvis-core/fixtures/` and a live `solvis-cli obj`
    /// run on 2026-12-29.
    pub fn default_planetary() -> Self {
        let mut c = Catalog::new();
        c.insert(baked_body(BodyId::SUN, "Sun", BodyKind::Star, 695700.0, Some(7.25), Some(609.12)));
        c.insert(baked_body(BodyId::MERCURY, "Mercury", BodyKind::Planet, 2439.4, Some(2.11), Some(1407.5122)));
        c.insert(baked_body(BodyId::VENUS, "Venus", BodyKind::Planet, 6051.84, Some(177.3), Some(-5832.54)));
        c.insert(baked_body(BodyId::EARTH, "Earth", BodyKind::Planet, 6371.01, Some(23.4392911), Some(23.93447)));
        c.insert(baked_body(BodyId::MOON, "Moon", BodyKind::Moon, 1737.53, Some(6.67), Some(655.72)));
        c.insert(baked_body(BodyId::MARS, "Mars", BodyKind::Planet, 3389.92, Some(25.19), Some(24.623)));
        c.insert(baked_body(BodyId::JUPITER, "Jupiter", BodyKind::Planet, 69911.0, Some(3.13), Some(9.9251)));
        c.insert(baked_body(BodyId::SATURN, "Saturn", BodyKind::Planet, 58232.0, Some(26.73), Some(10.6562)));
        c.insert(baked_body(BodyId::URANUS, "Uranus", BodyKind::Planet, 25362.0, Some(97.77), Some(-17.24)));
        c.insert(baked_body(BodyId::NEPTUNE, "Neptune", BodyKind::Planet, 24624.0, Some(28.32), Some(16.11)));
        c.insert(baked_body(BodyId::PLUTO, "Pluto", BodyKind::DwarfPlanet, 1188.3, None, Some(153.2934)));
        c
    }

    /// Merge `OBJ_DATA` metadata into the body with catalog id `id`.
    ///
    /// Returns `false` when the catalog does not contain that body (nothing
    /// to enrich); `true` when the metadata was applied. Callers that fetched
    /// by id should have run [`crate::objdata::target_matches`] first.
    pub fn apply_obj_data(&mut self, id: BodyId, meta: &BodyMeta) -> bool {
        match self.by_id.get_mut(&id.0) {
            Some(body) => {
                body.apply_obj_data(meta);
                true
            }
            None => false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn apply_obj_data_fills_physical_fields() {
        let mut cat = Catalog::default_planetary();
        let meta = BodyMeta {
            name: Some("Jupiter".into()),
            id: Some(599),
            mass_kg: Some(1.89819e27),
            vol_mean_radius_km: Some(69_911.0),
            equatorial_radius_km: Some(71_492.0),
            spin_rate_rad_s: Some(1.7585e-4),
            spin_period_s: Some(35_729.711),
            obliquity_deg: Some(3.13),
        };
        assert!(cat.apply_obj_data(BodyId::JUPITER, &meta));

        let jup = cat.get(BodyId::JUPITER).expect("just inserted");
        // Volume-mean wins over equatorial for the rendering radius (D14).
        assert_eq!(jup.radius_km, Some(69_911.0));
        assert_eq!(jup.axial_tilt_deg, Some(3.13));
        // Rate-derived, signed period — not the displayed 35 729.711 s.
        let hr = jup.spin_period_hr.expect("rate present");
        assert!((9.90..9.95).contains(&hr), "spin period {hr:.4} h");
        // Name stays catalogue-canonical; OBJ_DATA never renames bodies.
        assert_eq!(jup.name, "Jupiter");
    }

    #[test]
    fn apply_obj_data_unknown_id_is_false_and_no_panic() {
        let mut cat = Catalog::default_planetary();
        let meta = BodyMeta {
            name: Some("Voyager 1".into()),
            id: Some(-31),
            mass_kg: None,
            vol_mean_radius_km: None,
            equatorial_radius_km: None,
            spin_rate_rad_s: None,
            spin_period_s: None,
            obliquity_deg: None,
        };
        assert!(!cat.apply_obj_data(BodyId::VOYAGER_1, &meta), "spacecraft not in planetary set");
    }

    #[test]
    fn default_planetary_bakes_physical_fields() {
        // M10: the catalog ships with OBJ_DATA-derived radii / tilts / spins
        // baked in (mirrored from the fixtures at ±0.01 h spin precision), so
        // the visualiser renders real sizes offline and a live refresh never
        // jumps the spin phase.
        let cat = Catalog::default_planetary();
        let jup = cat.get(BodyId::JUPITER).expect("baked");
        assert_eq!(jup.radius_km, Some(69_911.0));
        assert_eq!(jup.axial_tilt_deg, Some(3.13));
        assert!((9.90..9.95).contains(&jup.spin_period_hr.expect("baked spin")));
        let earth = cat.get(BodyId::EARTH).expect("baked");
        assert_eq!(earth.radius_km, Some(6_371.01));
        assert_eq!(earth.axial_tilt_deg, Some(23.4392911));
        assert!(earth.spin_period_hr.expect("baked spin") > 23.9);
        // Venus and Uranus report retrograde spin periods — sign preserved.
        assert!(cat.get(BodyId::VENUS).expect("baked").spin_period_hr.expect("baked") < 0.0);
        assert!(cat.get(BodyId::URANUS).expect("baked").spin_period_hr.expect("baked") < 0.0);
        // Pluto reports no obliquity in its OBJ_DATA block.
        assert!(cat.get(BodyId::PLUTO).expect("baked").axial_tilt_deg.is_none());
        // Every planetary body carries a radius — the visualiser's nil-radius
        // clamp only ever kicks in for catalog-external ids.
        assert!(cat.iter().all(|b| b.radius_km.is_some()));
    }

    #[test]
    fn apply_obj_data_never_blanks_existing_values() {
        let mut cat = Catalog::default_planetary();
        let full = BodyMeta {
            name: None,
            id: None,
            mass_kg: None,
            vol_mean_radius_km: Some(6_371.01),
            equatorial_radius_km: None,
            spin_rate_rad_s: Some(7.292115e-5),
            spin_period_s: None,
            obliquity_deg: Some(23.4392911),
        };
        cat.apply_obj_data(BodyId::EARTH, &full);
        // A follow-up response that reports nothing must not erase what we have.
        let empty = BodyMeta::default();
        cat.apply_obj_data(BodyId::EARTH, &empty);
        let earth = cat.get(BodyId::EARTH).expect("just inserted");
        assert_eq!(earth.radius_km, Some(6_371.01));
        assert!(earth.spin_period_hr.is_some());
        assert_eq!(earth.axial_tilt_deg, Some(23.4392911));
    }
}
