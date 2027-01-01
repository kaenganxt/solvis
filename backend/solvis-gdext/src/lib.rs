//! Solvis GDExtension adapter.
//!
//! Thin bridge exposing [`solvis_core`] to Godot 4.8. Built as a `cdylib`
//! named `solvis`; the Godot side loads it via `game/solvis.gdextension`
//! (entry symbol `gdext_rust_init`, the godot-rust default).
//!
//! Build (from `backend/`):
//! ```sh
//! cargo build -p solvis-gdext
//! ```
//! The API JSON paths are provided by `backend/.cargo/config.toml`.

mod worker;

use godot::prelude::*;
use solvis_core::catalog::{Body, BodyId, BodyKind, Catalog};
use solvis_core::mbcatalog::MbEntry;
use solvis_core::time::JulianDate;
use worker::{Job, JobEvent, WorkerHandle};

/// The GDExtension entry point. Godot calls `gdext_rust_init` (the default
/// entry symbol) to load this library and register the classes below.
struct SolvisExtension;

#[gdextension]
unsafe impl ExtensionLibrary for SolvisExtension {}

/// Default on-disk cache directory for ephemeris windows (D36):
/// `$HOME/.cache/solvis`. Falls back to a cwd-relative path when `HOME` is
/// unset so headless / test runs never fail to locate it.
fn default_cache_dir() -> std::path::PathBuf {
    std::env::var_os("HOME")
        .map(std::path::PathBuf::from)
        .map(|h| h.join(".cache").join("solvis"))
        .unwrap_or_else(|| std::path::PathBuf::from(".cache").join("solvis"))
}

/// Stable string form of a `BodyKind` for GDScript.
fn kind_str(kind: BodyKind) -> &'static str {
    match kind {
        BodyKind::Star => "star",
        BodyKind::Planet => "planet",
        BodyKind::Moon => "moon",
        BodyKind::DwarfPlanet => "dwarf_planet",
        BodyKind::Spacecraft => "spacecraft",
        BodyKind::SmallBody => "small_body",
    }
}

/// Box an `Option<f64>` as a `Variant` (value or nil). `Option<T>` has no
/// `ToGodot` impl for scalar `T` (D39), so map it manually.
fn opt_f64(v: Option<f64>) -> Variant {
    match v {
        Some(x) => Variant::from(x),
        None => Variant::nil(),
    }
}

/// Representative RGB for a body, for the visualiser's procedural-colour
/// fallback (D3). Keyed by name when known, else by kind.
fn color_for(body: &Body) -> (f64, f64, f64) {
    match body.name.to_lowercase().as_str() {
        "sun" => (1.0, 0.85, 0.3),
        "mercury" => (0.7, 0.7, 0.65),
        "venus" => (0.9, 0.75, 0.45),
        "earth-moon barycenter" => (0.55, 0.55, 0.65),
        "earth" => (0.3, 0.55, 1.0),
        "moon" => (0.8, 0.8, 0.75),
        "mars" => (0.9, 0.45, 0.25),
        "jupiter" => (0.85, 0.7, 0.5),
        "saturn" => (0.95, 0.85, 0.5),
        "uranus" => (0.6, 0.85, 0.9),
        "neptune" => (0.3, 0.4, 0.95),
        "pluto" => (0.75, 0.6, 0.5),
        _ => match body.kind {
            BodyKind::Star => (1.0, 0.85, 0.3),
            BodyKind::Planet => (0.6, 0.6, 0.7),
            BodyKind::Moon => (0.8, 0.8, 0.75),
            BodyKind::DwarfPlanet => (0.7, 0.6, 0.5),
            BodyKind::Spacecraft => (0.5, 0.9, 0.5),
            BodyKind::SmallBody => (0.6, 0.5, 0.4),
        },
    }
}

/// A `{r,g,b}` colour dict of floats (D37: a nested dict rather than a Godot
/// `Color`, to avoid container-conversion pitfalls; GDScript builds the
/// `Color` from it).
fn rgb_dict(r: f64, g: f64, b: f64) -> VarDictionary {
    let mut d = VarDictionary::new();
    d.set("r", r);
    d.set("g", g);
    d.set("b", b);
    d
}

/// Render a catalog `Body` as a GDScript dictionary. Field names follow the
/// core `Body` struct fields (D40). Shared by `catalog()` and `meta()`.
fn body_to_dict(body: &Body) -> VarDictionary {
    let mut d = VarDictionary::new();
    d.set("id", body.id.0);
    d.set("name", body.name.as_str());
    d.set("kind", kind_str(body.kind));

    let parent = match body.parent {
        Some(p) => Variant::from(p.0),
        None => Variant::nil(),
    };
    d.set("parent_id", &parent);

    d.set("radius_km", &opt_f64(body.radius_km));
    d.set("axial_tilt_deg", &opt_f64(body.axial_tilt_deg));
    d.set("spin_period_hr", &opt_f64(body.spin_period_hr));

    d.set("texture_key", body.name.to_lowercase());

    let (r, g, b) = color_for(body);
    d.set("color", &rgb_dict(r, g, b));

    d
}

/// IDs that must never reach the UI as selectable bodies (D70): the
/// Earth–Moon barycenter (3) and the Solar System Barycenter (0) are
/// reference points, not bodies. The MB listing carries both rows, so the
/// presentation layer drops them here — single source of truth: the
/// synchronous `mb_catalog()` and the async `poll_ready()` MB event both
/// ride [`mb_entries_to_array`], and GDScript can never offer either id.
const REFERENCE_POINT_IDS: [i64; 2] = [BodyId::EMB.0, 0];

/// One MB listing row as a GDScript dict: `{id, name, designation,
/// aliases}` — empty strings where the listing column was blank (the
/// `Option<String>` wire form would force nil-handling in every consumer;
/// the empty string IS the "blank column" answer).
fn mb_entry_to_dict(e: &MbEntry) -> VarDictionary {
    let mut d = VarDictionary::new();
    d.set("id", e.id);
    d.set("name", e.name.as_str());
    d.set("designation", e.designation.as_deref().unwrap_or(""));
    d.set("aliases", e.aliases.as_deref().unwrap_or(""));
    d
}

/// The MB listing as a GDScript array, D70-reference-points filtered
/// (see [`REFERENCE_POINT_IDS`]).
fn mb_entries_to_array(entries: &[MbEntry]) -> VarArray {
    let mut out = VarArray::new();
    for e in entries {
        if REFERENCE_POINT_IDS.contains(&e.id) {
            continue;
        }
        let d = mb_entry_to_dict(e);
        out.push(&d);
    }
    out
}

/// A Godot-facing facade over `solvis-core`.
///
/// Exposed as a `RefCounted` script class named `SolvisBackend`. Instantiate
/// from GDScript (`var backend := SolvisBackend.new()`) to query the catalog,
/// request ephemeris windows, and read interpolated states.
#[derive(GodotClass)]
#[class(init, base=RefCounted)]
pub struct SolvisBackend {
    base: Base<RefCounted>,
    /// The default planetary catalog, populated at construction.
    #[init(val = Catalog::default_planetary())]
    catalog: Catalog,
    /// Background Horizons fetch worker (D30/D33). Spawned eagerly; the worker
    /// thread exits when this handle is dropped (last reference freed).
    #[init(val = worker::spawn(default_cache_dir()))]
    worker: WorkerHandle,
}

#[godot_api]
impl SolvisBackend {
    /// Number of bodies in the default catalog.
    #[func]
    pub fn catalog_count(&self) -> i32 {
        self.catalog.len() as i32
    }

    /// Name of the body at `index` in a deterministic (id-sorted) order.
    #[func]
    pub fn body_name(&self, index: i32) -> GString {
        let mut bodies: Vec<&Body> = self.catalog.iter().collect();
        bodies.sort_by_key(|b| b.id.0);
        match bodies.get(index as usize) {
            Some(b) => GString::from(b.name.as_str()),
            None => GString::default(),
        }
    }

    /// Horizons catalog id of the body at `index` (id-sorted order).
    #[func]
    pub fn body_id(&self, index: i32) -> i64 {
        let mut bodies: Vec<&Body> = self.catalog.iter().collect();
        bodies.sort_by_key(|b| b.id.0);
        match bodies.get(index as usize) {
            Some(b) => b.id.0,
            None => 0,
        }
    }

    // --- Time conversions (STATIC — D57: Rust owns the time model) ----------
    //
    // These are pure functions with no `self`: they are registered as STATIC
    // class methods so GDScript can call them (`SolvisBackend.date_to_jd(...)`)
    // WITHOUT instantiating `SolvisBackend`, whose `#[init]` eagerly spawns the
    // Horizons worker thread + touches the disk cache. The GDScript time
    // providers (mock / backend) reach these directly, so the whole simulation
    // clock stays backend-free unless real ephemeris is actually requested —
    // the mock-first invariant (D49) holds for time as it does for state.
    // The civil-date algorithm lives ONLY here (solvis-core/src/time.rs); the
    // GDScript side never re-implements it.

    /// Convert a calendar date (`YYYY-MM-DD`, UT midnight) to a Julian Date.
    /// Returns `-1.0` if the date cannot be parsed.
    #[func]
    pub fn date_to_jd(date: GString) -> f64 {
        let s = date.to_string();
        match JulianDate::from_calendar(&s) {
            Some(jd) => jd.0,
            None => -1.0,
        }
    }

    /// Convert a Julian Date to a calendar date (`YYYY-MM-DD`).
    /// Returns an empty string if it cannot be converted.
    #[func]
    pub fn jd_to_date(jd: f64) -> GString {
        let j = JulianDate(jd);
        match j.to_calendar() {
            Some(s) => GString::from(s.as_str()),
            None => GString::default(),
        }
    }

    /// Unix seconds (since 1970-01-01 00:00 UT) -> Julian Date.
    /// Mirrors `JulianDate::from_unix_secs`.
    #[func]
    pub fn unix_to_jd(secs: f64) -> f64 {
        JulianDate::from_unix_secs(secs).0
    }

    /// Julian Date -> Unix seconds (since 1970-01-01 00:00 UT).
    /// Mirrors `JulianDate::to_unix_secs`.
    #[func]
    pub fn jd_to_unix(jd: f64) -> f64 {
        JulianDate(jd).to_unix_secs()
    }

    /// Julian Date -> `YYYY-MM-DD HH:MM:SS` UT — the calendar-datetime wire
    /// format the live Horizons API accepts for START_TIME/STOP_TIME (D32),
    /// seconds rounded to nearest. Empty string when the JD is not finite.
    /// Mirrors `JulianDate::to_calendar_dt`.
    #[func]
    pub fn jd_to_datetime(jd: f64) -> GString {
        let j = JulianDate(jd);
        match j.to_calendar_dt() {
            Some(s) => GString::from(s.as_str()),
            None => GString::default(),
        }
    }

    /// The full catalog as an array of dictionaries (id-sorted). Each entry:
    /// `{id, name, kind, parent_id, radius_km, axial_tilt_deg, spin_period_hr,
    /// texture_key, color:{r,g,b}}`.
    #[func]
    pub fn catalog(&self) -> VarArray {
        let mut bodies: Vec<&Body> = self.catalog.iter().collect();
        bodies.sort_by_key(|b| b.id.0);
        let mut out = VarArray::new();
        for b in bodies {
            let d = body_to_dict(b);
            out.push(&d);
        }
        out
    }

    /// Metadata for one body by Horizons id (synchronous catalog lookup, D34).
    /// Returns the same dict shape as `catalog()` plus a `found` flag; an id
    /// absent from the catalog yields `{id, found:false}`.
    #[func]
    pub fn meta(&self, id: i64) -> VarDictionary {
        match self.catalog.get(BodyId(id)) {
            Some(b) => {
                let mut d = body_to_dict(b);
                d.set("found", true);
                d
            }
            None => {
                let mut d = VarDictionary::new();
                d.set("id", id);
                d.set("found", false);
                d
            }
        }
    }

    /// Enqueue a non-blocking ephemeris-window fetch for every id in `ids`
    /// (D30: the worker thread does the I/O; this call never blocks). Each id
    /// is queried heliocentrically (`center = "@10"`) over `[t0, t1]` (Julian
    /// Dates) with `STEP_SIZE = step` (e.g. `"1d"`, `"1h"`, `"10m"`). Returns
    /// the number of jobs successfully enqueued. Poll [`Self::poll_ready`] for
    /// outcomes; the resulting windows land in the shared map for
    /// [`Self::window_snapshot`] / [`Self::state_at`].
    #[func]
    pub fn request_window(&self, ids: VarArray, t0: f64, t1: f64, step: GString) -> i32 {
        let center = "@10".to_string();
        let step_str = step.to_string();
        let mut submitted = 0;
        for v in ids.iter_shared() {
            // GDScript passes plain ints; a strict i64 extraction skips
            // anything that is not an integer (logged as a skipped id).
            if let Ok(id) = v.try_to::<i64>() {
                let job = Job::Window {
                    id,
                    center: center.clone(),
                    start_jd: t0,
                    stop_jd: t1,
                    step: step_str.clone(),
                };
                if self.worker.submit(job) {
                    submitted += 1;
                }
            }
        }
        submitted
    }

    /// Enqueue a non-blocking `OBJ_DATA` physical-properties fetch for one id
    /// (M10): radius / axial tilt / spin period, outside any window or cache
    /// path. The outcome arrives through [`Self::poll_ready`] as a `kind:
    /// "objdata"` event carrying `name` / `radius_km` / `axial_tilt_deg` /
    /// `spin_period_hr` (nil where Horizons reported nothing). Returns 1 when
    /// the job was enqueued, 0 when refused: the Earth–Moon barycenter (id 3)
    /// is a reference point, not a body — D70 keeps it out of every
    /// selectable path, and a live probe showed its OBJ_DATA response *does*
    /// parse a name ("Earth-Moon Barycenter (3)"), so the guard must be
    /// explicit rather than relying on the worker's empty-metadata rejection.
    /// Other refusals (wrong-body resolution, no physical data — e.g.
    /// asteroid 400) arrive later as a `poll_ready()` failure for this id.
    #[func]
    pub fn request_obj_data(&self, id: i64) -> i32 {
        if id == BodyId::EMB.0 {
            return 0;
        }
        let job = Job::ObjData { id };
        i32::from(self.worker.submit(job))
    }

    /// The full Horizons major-bodies listing (`COMMAND=MB`) from the DISK
    /// CACHE (D85) — the authoritative id↔name table (827 rows as of
    /// 2026-12) behind the object panel's search-as-you-type. Synchronous
    /// and network-free: `None`/empty when the listing was never cached
    /// (a cold cache answers an empty array; the caller then submits
    /// [`Self::request_mb_catalog`] for the async fetch). D70 reference
    /// points (SSB id 0, EMB id 3) are filtered out here and in the async
    /// event alike.
    #[func]
    pub fn mb_catalog(&self) -> VarArray {
        match self.worker.disk_mb_entries() {
            Some(entries) => mb_entries_to_array(&entries),
            None => VarArray::new(),
        }
    }

    /// Enqueue a non-blocking fetch of the full `COMMAND=MB` major-bodies
    /// listing (D85): disk-cached under a fixed file name (the listing is
    /// near-static — no TTL), so a second submission in any session serves
    /// offline. The outcome arrives through [`Self::poll_ready`] as a
    /// `kind: "mb"` event — `{id: -1, kind, ok, message, source, entries}`
    /// — `entries` being the same filtered array [`Self::mb_catalog`]
    /// returns (empty on failure). Returns 1 when enqueued, 0 when the
    /// worker is gone.
    #[func]
    pub fn request_mb_catalog(&self) -> i32 {
        i32::from(self.worker.submit(Job::MbCatalog))
    }

    /// Drain the worker's finished-job queue (main thread only, D30). Each
    /// event becomes a dict tagged with `kind` (M10): `"window"` for
    /// ephemeris outcomes — `{id, kind, ok, message, source}`, where `ok=true`
    /// means the window is now in the shared map (served from the map, the
    /// disk cache, or a fresh fetch) and `ok=false` carries a human-readable
    /// `message`; `source` (M9, D76) says where a ready window came from —
    /// `"map"` (dedupe hit), `"disk"` (offline cache serve), `"fetch"` (live)
    /// — and is `""` on failures. `"objdata"` events carry the parsed
    /// physical metadata instead: `{id, kind, ok, message, source, name,
    /// radius_km, axial_tilt_deg, spin_period_hr}` — `name` is `""` when
    /// Horizons reported none (short-form responses), the three floats are
    /// nil where the response omitted them, and `source` is always `"fetch"`
    /// (OBJ_DATA answers are never cached). *Failed* OBJ_DATA jobs arrive
    /// as `kind: "window"` with `ok=false` + `message` — the GDScript side
    /// tells it apart by which pending list the `id` sits in. `"mb"` events
    /// (D85) carry the full-listing outcome: `{id: -1, kind, ok, message,
    /// source, entries}` — `entries` is the D70-filtered array [`Self::
    /// mb_catalog`] returns (empty when `ok=false`); GDScript routes these
    /// by `kind`, never by the sentinel `id`. Call this every
    /// frame (or on a timer) to learn when requested jobs are ready.
    #[func]
    pub fn poll_ready(&self) -> VarArray {
        let mut out = VarArray::new();
        for event in self.worker.drain_events() {
            let mut d = VarDictionary::new();
            match event {
                // The worker already inserted the window into the shared map,
                // so the cloned `window` here is redundant — report status only.
                JobEvent::Ready { id, source } => {
                    d.set("id", id);
                    d.set("kind", "window");
                    d.set("ok", true);
                    d.set("message", "");
                    d.set("source", source.as_str());
                }
                JobEvent::Failed { id, message } => {
                    d.set("id", id);
                    d.set("kind", "window");
                    d.set("ok", false);
                    d.set("message", message.as_str());
                    d.set("source", "");
                }
                JobEvent::ObjData { id, meta } => {
                    // Copy the scalars out first, then move the name last —
                    // nothing may borrow `meta` after its field is moved.
                    let radius = meta.radius_km();
                    let tilt = meta.obliquity_deg;
                    let spin = meta.spin_period_hr();
                    let name = meta.name.unwrap_or_default();
                    d.set("id", id);
                    d.set("kind", "objdata");
                    d.set("ok", true);
                    d.set("message", "");
                    d.set("source", "fetch");
                    d.set("name", name.as_str());
                    d.set("radius_km", &opt_f64(radius));
                    d.set("axial_tilt_deg", &opt_f64(tilt));
                    d.set("spin_period_hr", &opt_f64(spin));
                }
                // MB-listing outcomes (D85): `id` is the -1 sentinel (the
                // job has no body id — GDScript routes by `kind`), `source`
                // stays "" (map/disk/fetch is a window concept; the disk
                // serve happens synchronously in `mb_catalog()` instead).
                JobEvent::MbCatalog { entries } => {
                    d.set("id", -1);
                    d.set("kind", "mb");
                    d.set("ok", true);
                    d.set("message", "");
                    d.set("source", "");
                    let arr = mb_entries_to_array(&entries);
                    d.set("entries", &arr);
                }
                JobEvent::MbFailed { message } => {
                    d.set("id", -1);
                    d.set("kind", "mb");
                    d.set("ok", false);
                    d.set("message", message.as_str());
                    d.set("source", "");
                }
            }
            out.push(&d);
        }
        out
    }

    /// The full sampled trajectory for `id` as parallel packed arrays (D35):
    /// `{found, count, times, states, start_jd, stop_jd}`. `times` is one JD
    /// per sample; `states` is 6 consecutive floats per sample
    /// `[x_km, y_km, z_km, vx_km_s, vy_km_s, vz_km_s]`. Rust owns the
    /// interpolation between these samples — [`Self::state_at`] answers any
    /// instant from the cached window, so GDScript never interpolates and no
    /// per-frame IPC is needed. Falls back to the disk cache when the
    /// in-memory map has no window for `id`.
    #[func]
    pub fn window_snapshot(&self, id: i64) -> VarDictionary {
        let mut d = VarDictionary::new();
        d.set("id", id);
        let window = self.worker.cached_window(id).or_else(|| self.worker.disk_window(id));
        match window {
            Some(w) => {
                let n = w.records.len();
                let mut times = Vec::with_capacity(n);
                let mut states = Vec::with_capacity(n * 6);
                for r in &w.records {
                    times.push(r.jd);
                    states.extend_from_slice(&[
                        r.state.x_km,
                        r.state.y_km,
                        r.state.z_km,
                        r.state.vx_km_s,
                        r.state.vy_km_s,
                        r.state.vz_km_s,
                    ]);
                }
                let times_arr = PackedFloat64Array::from(times);
                let states_arr = PackedFloat64Array::from(states);
                d.set("found", true);
                d.set("count", n as i32);
                d.set("times", &times_arr);
                d.set("states", &states_arr);
                d.set("start_jd", &opt_f64(w.start_jd()));
                d.set("stop_jd", &opt_f64(w.stop_jd()));
            }
            None => {
                d.set("found", false);
                d.set("count", 0);
                d.set("times", &PackedFloat64Array::new());
                d.set("states", &PackedFloat64Array::new());
                d.set("start_jd", &Variant::nil());
                d.set("stop_jd", &Variant::nil());
            }
        }
        d
    }

    /// Interpolated state vector for `id` at Julian Date `jd` (D35: singular,
    /// per-id lookup served from the shared window map with a disk-cache
    /// fallback — not a fresh TLIST spot-query). Returns `{found, jd, id, x, y,
    /// z, vx, vy, vz}` in km / km·s⁻¹, or `{found:false, message}` when no
    /// window covers `id`.
    ///
    /// M11 range honesty: the lookup gates on [`EphemerisWindow::
    /// state_at_within`] — a window answers ONLY inside its sampled range
    /// (the same 1e-9-inclusive `contains` check the scene mirrors), never
    /// with the edge-clamped interpolation [`EphemerisWindow::state_at`]
    /// would hand back. An out-of-range query therefore answers
    /// `found:false` (+ a distinct message): the scene hides the body and
    /// refetches the current policy cell instead of rendering a position
    /// outside the data's validity period. The GDScript side
    /// (window_policy.gd `covers`) uses the identical epsilon, so the
    /// scene's visibility verdict and this flag can never disagree.
    ///
    /// The disk fallback is query-keyed (D103): when several windows for
    /// `id` are persisted, the covering one wins over the widest — a miss
    /// must not shadow a window that serves the instant. The in-memory map
    /// keeps its first-landed window: M11's hide-and-refetch verdict for a
    /// scrub past coverage is a scene-policy decision, not a cache-
    /// selection one.
    #[func]
    pub fn state_at(&self, id: i64, jd: f64) -> VarDictionary {
        let mut d = VarDictionary::new();
        d.set("id", id);
        d.set("jd", jd);
        // Map first, disk second (D35) — and promote a disk hit into the
        // shared map: state_at is on the per-frame position hot path, and
        // re-reading + re-parsing the window JSON every frame is what the
        // promotion (cache_window) exists to prevent. The disk lookup is
        // query-keyed (D103): a persisted window that misses `jd` must not
        // shadow one that covers it.
        let window = self.worker.cached_window(id).or_else(|| {
            let w = self.worker.disk_covering_window(id, jd)?;
            self.worker.cache_window(id, &w);
            Some(w)
        });
        match window {
            None => {
                d.set("found", false);
                d.set("message", "no cached window covers this instant for this id");
            }
            Some(w) => match w.state_at_within(jd) {
                Some(sv) => {
                    d.set("found", true);
                    d.set("x", sv.x_km);
                    d.set("y", sv.y_km);
                    d.set("z", sv.z_km);
                    d.set("vx", sv.vx_km_s);
                    d.set("vy", sv.vy_km_s);
                    d.set("vz", sv.vz_km_s);
                }
                None => {
                    d.set("found", false);
                    if w.records.is_empty() {
                        d.set("message", "empty window cached for this id");
                    } else {
                        d.set(
                            "message",
                            "jd outside the cached window's sampled range — the data does not cover this instant",
                        );
                    }
                }
            },
        }
        d
    }
}
