//! # solvis-core
//!
//! Godot-free simulation logic for the Solvis solar-system visualisation.
//!
//! This crate deliberately has **no Godot dependency**. It is designed to be:
//! - usable from the `solvis-gdext` adapter (Godot GDExtension), and
//! - compiled to **WASM** in the future (networking is feature-gated off by
//!   default so the crate builds for `wasm32` without a JS runtime).
//!
//! Responsibilities (Milestone 2+):
//! - A typed **body catalog** (planets, moons, spacecraft) with real Horizons IDs.
//! - A **Horizons API** client that builds requests and parses the CSV/JSON
//!   ephemeris + `OBJ_DATA` responses.
//! - A **time model** converting between Unix time, calendar dates, and the
//!   Julian Day Numbers Horizons uses internally.
//!
//! Nothing here touches Godot types; the adapter layer converts to `GdVec3`
//! and friends at the boundary.

#![deny(unsafe_op_in_unsafe_fn)]
#![warn(missing_docs)]

pub mod cache;
pub mod catalog;
pub mod ephemeris;
pub mod horizons;
pub mod interp;
pub mod mbcatalog;
pub mod model;
pub mod objdata;
pub mod time;

// Re-exports for convenience.
pub use catalog::{Body, BodyId, BodyKind, Catalog};
pub use ephemeris::{StateVector, EphemerisError, EphemerisRecord};
pub use horizons::{HorizonsRequest, DEFAULT_BASE_URL};
#[cfg(feature = "net")]
pub use horizons::HorizonsClient;
pub use mbcatalog::{MbCatalogError, MbEntry, parse_mb_catalog};
pub use model::{CacheKey, EphemerisWindow, StepPolicy, default_request, step_for_kind};
pub use objdata::{BodyMeta, parse_obj_data};
pub use time::{JulianDate, DEFAULT_START, DEFAULT_END};
#[cfg(feature = "fs")]
pub use cache::{CacheError, DiskCache};
pub use cache::{MemoryCache, decode_json, encode_json};

/// Units used throughout the core.
///
/// Horizons returns heliocentric Cartesian state vectors in **kilometres** and
/// **kilometres per second** (with the DE441 ephemeris in the ICRS / J2000
/// ecliptic frame). The Godot side maps 1 Godot unit = 1 km and performs
/// camera-relative placement in f64 before converting to the f32 positions
/// Godot consumes (see the plan's precision note).
pub const KM_PER_AU: f64 = 149_597_870.7;
