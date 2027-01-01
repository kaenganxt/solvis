//! Background fetch worker for the GDExtension adapter.
//!
//! Design (D30/D33):
//! - One `std::thread` owns a tokio current-thread runtime, a single
//!   `HorizonsClient`, and a shared `Arc<DiskCache>`. It never touches any
//!   Godot API (`Gd<T>` is `!Send`; engine calls must happen on the main
//!   thread, and `task::spawn` panics off the main thread).
//! - The main thread enqueues [`Job`]s over a `std::sync::mpsc` channel; the
//!   worker pushes [`JobEvent`]s into a shared `Arc<Mutex<VecDeque<JobEvent>>>`.
//!   Two job kinds share the one thread (M10): [`Job::Window`] ephemeris
//!   fetches (the M5–M9 workhorse, map/disk-cached) and [`Job::ObjData`]
//!   physical-properties fetches (uncached — small narrative responses
//!   re-fetched on demand by the add-by-ID path). A third kind rides the
//!   same thread (D85): [`Job::MbCatalog`] fetches the full `COMMAND=MB`
//!   major-bodies listing once per session and persists it to the disk
//!   cache, so the object panel's search-as-you-type can cover every
//!   Horizons body — a later request serves straight from disk, offline.
//! - The main thread drains events via `WorkerHandle::drain_events` (surfaced
//!   to GDScript as `poll_ready()`). No cross-thread signal emission.
//! - A shared in-memory window map (`HashMap<i64, EphemerisWindow>`, latest
//!   window per body id, D38) dedupes repeated requests: the worker checks it
//!   at job start and serves a *covering* window without refetching. In-flight
//!   duplicates fall out of single-threaded processing — the second job sees
//!   the first job's window already in the map.

use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::mpsc;
use std::sync::{Arc, Mutex, MutexGuard};

use solvis_core::catalog::BodyId;
use solvis_core::cache::DiskCache;
use solvis_core::horizons::{HorizonsClient, HorizonsRequest, availability_bound_of, AvailabilitySide, AVAILABILITY_MARGIN_SECS};
use solvis_core::mbcatalog::{load_mb_catalog, parse_mb_catalog, store_mb_catalog, MbEntry};
use solvis_core::model::{CacheKey, EphemerisWindow};
use solvis_core::objdata::{target_matches, BodyMeta};
use solvis_core::time::{JulianDate, SECS_PER_DAY};

/// One job enqueued from the main thread.
pub enum Job {
    /// An ephemeris-window request: sample a body's trajectory over a JD
    /// range in a reference frame, with a given `STEP_SIZE`.
    Window {
        /// Horizons catalog id (spacecraft keep negative ids).
        id: i64,
        /// Reference frame for the query (`"@10"` = Sun barycentre).
        center: String,
        /// Requested window start, as a Julian Date.
        start_jd: f64,
        /// Requested window stop, as a Julian Date.
        stop_jd: f64,
        /// Horizons `STEP_SIZE` (e.g. `"1d"`, `"1h"`, `"10m"`).
        step: String,
    },
    /// An `OBJ_DATA` physical-properties request (M10): radius / axial tilt /
    /// spin period for one id. Bypasses the window map and the disk cache
    /// entirely — these answers are small, narrative, and re-fetched on
    /// demand (the add-by-ID path), so caching them would add a second cache
    /// format for no real benefit.
    ObjData {
        /// Horizons catalog id.
        id: i64,
    },
    /// A full `COMMAND=MB` major-bodies listing request (D85): the
    /// authoritative id↔name table behind the object panel's
    /// search-as-you-type. Disk-cached under a FIXED file name (the listing
    /// is near-static — no TTL, no per-query key): the first request fetches
    /// and persists, every later one (this session or a restart) serves
    /// from disk without network.
    MbCatalog,
}

/// Outcome of one job, delivered back to the main thread.
pub enum JobEvent {
    /// The window is available — from the shared map, the disk cache, or a
    /// fresh fetch. The worker inserts it into the shared map *before*
    /// emitting this event, so a subsequent `window_snapshot(id)` /
    /// `state_at(id, jd)` is guaranteed to find it (no window is carried
    /// here). `source` records where the window came from (M9, D76): the
    /// UI surfaces it as `poll_ready()`'s `source` key so a live fetch can
    /// be told apart from an offline cache serve.
    Ready { id: i64, source: WindowSource },
    /// The job could not be completed (invalid dates, unknown id, network
    /// error, backend unavailable). `message` is human-readable for GDScript.
    /// Covers *both* job kinds (M10): a refused [`Job::ObjData`] fetch —
    /// wrong-body resolution or an empty physical block — arrives here too,
    /// tagged `kind: "window"` on the wire; the GDScript side tells the two
    /// apart by which pending list the `id` sits in.
    Failed { id: i64, message: String },
    /// An `OBJ_DATA` fetch completed (M10): the parsed physical metadata for
    /// `id`. Carries the whole [`BodyMeta`] so the main thread can surface
    /// name / radius / tilt / spin individually. Validation (target match +
    /// non-empty response) already happened on the worker thread — see
    /// `process_obj_data`; refusals arrive as [`JobEvent::Failed`] instead.
    ObjData { id: i64, meta: BodyMeta },
    /// The MB listing is available (D85) — from the disk cache or a fresh
    /// fetch, either way the whole listing rides along (827 rows as of
    /// 2026-12; the wire builder in `lib.rs` drops the D70 reference
    /// points). Carries no body id: on the wire these events are tagged
    /// `kind: "mb"` and GDScript routes them by kind, never by id.
    MbCatalog { entries: Vec<MbEntry> },
    /// The MB listing job failed (D85): network error or a response that
    /// is not an MB listing. `message` is human-readable for GDScript; the
    /// search stays on the local catalog.
    MbFailed { message: String },
}

/// Where a served ephemeris window came from (M9, D76).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowSource {
    /// Already in the shared in-memory map (dedupe hit — no I/O at all).
    Map,
    /// Read from the disk cache — persisted by a previous session, so the
    /// serve works offline.
    Disk,
    /// Freshly fetched from the Horizons API.
    Fetch,
}

impl WindowSource {
    /// The wire form used in `poll_ready()`'s `source` key.
    pub fn as_str(&self) -> &'static str {
        match self {
            WindowSource::Map => "map",
            WindowSource::Disk => "disk",
            WindowSource::Fetch => "fetch",
        }
    }
}

/// Everything the worker thread needs; built inside the thread so none of it
/// crosses a `Send` boundary by value.
struct WorkerCtx {
    /// Current-thread tokio runtime for `block_on` fetches (`None` if the
    /// runtime failed to build — jobs then fail fast instead of hanging).
    rt: Option<tokio::runtime::Runtime>,
    /// The single HTTP client, reused for every fetch.
    client: Option<HorizonsClient>,
    /// Shared disk cache (D33: `DiskCache` is not `Clone`, so it is shared by
    /// `Arc`). `None` when the cache directory could not be opened: fetching
    /// still works, persistence does not.
    cache: Option<Arc<DiskCache>>,
}

/// Main-thread handle to the worker: enqueue jobs, drain events, read windows.
pub struct WorkerHandle {
    tx: mpsc::Sender<Job>,
    events: Arc<Mutex<VecDeque<JobEvent>>>,
    /// Shared in-memory window map (D38): id → latest window.
    windows: Arc<Mutex<HashMap<i64, EphemerisWindow>>>,
    /// Shared disk cache, for the main thread's `state_at` fallback (D35).
    disk: Option<Arc<DiskCache>>,
}

impl WorkerHandle {
    /// Enqueue one fetch job. Returns `false` only if the worker thread has
    /// exited (the main thread dropped its sender) — in practice the handle
    /// and the thread share the same lifetime, so this should never happen.
    pub fn submit(&self, job: Job) -> bool {
        self.tx.send(job).is_ok()
    }

    /// Take all pending events (call from the main thread only; the caller
    /// converts them into GDScript-visible dictionaries).
    pub fn drain_events(&self) -> Vec<JobEvent> {
        lock(&self.events).drain(..).collect()
    }

    /// The cached window for `id` from the shared in-memory map, if any.
    pub fn cached_window(&self, id: i64) -> Option<EphemerisWindow> {
        lock(&self.windows).get(&id).cloned()
    }

    /// Disk fallback for `state_at` (D35): the widest persisted window for
    /// `id` from a previous session, if the cache is available.
    pub fn disk_window(&self, id: i64) -> Option<EphemerisWindow> {
        self.disk.as_ref().and_then(|c| c.load_latest_for_id(id))
    }

    /// Disk fallback for `state_at` keyed on the query (D103): the persisted
    /// window for `id` whose sampled range CONTAINS `jd`, if any. A window
    /// that misses the query must not shadow one that covers it — the
    /// range-honest `state_at_within` gate (M11) would otherwise answer
    /// `found:false` from the miss while another window on disk serves the
    /// instant (the scene would hide a body the cache can actually place).
    pub fn disk_covering_window(&self, id: i64, jd: f64) -> Option<EphemerisWindow> {
        self.disk.as_ref().and_then(|c| c.load_covering_for_id(id, jd))
    }

    /// Promote a window into the shared per-id map — the same promotion the
    /// worker's window pipeline does after a disk hit (step 3 of
    /// `process_window`, D33), so the next lookup is a map hit instead of a
    /// disk read. `state_at` is on the per-frame position hot path; without
    /// this, a disk-served window re-reads and re-parses its JSON on every
    /// call.
    pub fn cache_window(&self, id: i64, w: &EphemerisWindow) {
        lock(&self.windows).insert(id, w.clone());
    }

    /// Synchronous read of the persisted MB listing (D85): the full
    /// `COMMAND=MB` table from a previous session's disk cache, or `None`
    /// when it was never cached / the cache is unavailable. Main-thread
    /// safe — the same pattern as [`Self::disk_covering_window`] (the
    /// state_at disk fallback); the file is small and the read is one-shot,
    /// not per-frame.
    pub fn disk_mb_entries(&self) -> Option<Vec<MbEntry>> {
        self.disk.as_ref().and_then(|c| load_mb_catalog(c))
    }
}

/// Spawn the worker thread and return its handle.
///
/// `cache_dir` is created if needed (D36: usually `$HOME/.cache/solvis`).
/// A failure to open the cache is non-fatal — fetching works, persistence
/// does not — mirroring the CLI's "warning: could not persist" behaviour.
pub fn spawn(cache_dir: PathBuf) -> WorkerHandle {
    let disk = DiskCache::open(&cache_dir).ok().map(Arc::new);

    let (tx, rx) = mpsc::channel::<Job>();
    let events = Arc::new(Mutex::new(VecDeque::new()));
    let windows = Arc::new(Mutex::new(HashMap::new()));

    let ev = events.clone();
    let wmap = windows.clone();
    let disk_worker = disk.clone();

    std::thread::spawn(move || {
        let ctx = WorkerCtx {
            rt: tokio::runtime::Builder::new_current_thread().enable_all().build().ok(),
            client: HorizonsClient::new().ok(),
            cache: disk_worker,
        };
        // `rx.iter()` blocks; it ends when the main thread drops its sender
        // (i.e. when the last `SolvisBackend` is freed), exiting the thread.
        for job in rx.iter() {
            let event = process_job(&job, &ctx, &wmap);
            lock(&ev).push_back(event);
        }
    });

    WorkerHandle { tx, events, windows, disk }
}

/// Process one job: dispatch on the [`Job`] kind (M10, D85). Never panics;
/// every failure path becomes a [`JobEvent::Failed`] or [`JobEvent::MbFailed`].
fn process_job(
    job: &Job,
    ctx: &WorkerCtx,
    windows: &Mutex<HashMap<i64, EphemerisWindow>>,
) -> JobEvent {
    match job {
        Job::Window { id, center, start_jd, stop_jd, step } => process_window(
            *id, center, *start_jd, *stop_jd, step, ctx, windows,
        ),
        Job::ObjData { id } => process_obj_data(*id, ctx),
        Job::MbCatalog => process_mb_catalog(ctx),
    }
}

/// Process one window job: shared-map hit → disk hit → fresh fetch. Never
/// panics; every failure path becomes a [`JobEvent::Failed`]. (The former
/// `process_job` body, unchanged — M10 moved it behind the [`Job`] enum so
/// [`Job::ObjData`] requests can share the worker thread.)
fn process_window(
    id: i64,
    center: &str,
    start_jd: f64,
    stop_jd: f64,
    step: &str,
    ctx: &WorkerCtx,
    windows: &Mutex<HashMap<i64, EphemerisWindow>>,
) -> JobEvent {
    // 1) Shared-map hit: a window for this body that already covers the
    //    requested range (D33 dedupe — no refetch).
    {
        let map = lock(windows);
        if let Some(w) = map.get(&id) {
            if w.contains(start_jd) && w.contains(stop_jd) {
                return JobEvent::Ready { id, source: WindowSource::Map };
            }
        }
    }

    // 2) JD → calendar datetime (D32: the live API silently rejects raw JD
    //    strings in START_TIME/STOP_TIME). The ISO 8601 `T` form, not the
    //    space-separated one D32-era code emitted: the live API now rejects
    //    spaces in the datetime (`INPUT ERROR in VLADD … Too many constants`,
    //    live probe 2026-12-30) while the `T` form serves real vectors.
    let start = JulianDate(start_jd).to_horizons_dt();
    let stop = JulianDate(stop_jd).to_horizons_dt();
    let (Some(start), Some(stop)) = (start, stop) else {
        return JobEvent::Failed {
            id,
            message: "window bounds are not valid Julian Dates".into(),
        };
    };

    let req = HorizonsRequest::new(id.to_string(), center)
        .window(start, stop)
        .step_size(step)
        .as_vectors();

    let key = match CacheKey::from_request(&req) {
        Ok(k) => k,
        Err(e) => {
            return JobEvent::Failed { id, message: format!("invalid query: {e}") };
        }
    };

    // 3) Disk-cache hit: reuse a persisted window, refresh the shared map.
    if let Some(cache) = &ctx.cache {
        if let Some(w) = cache.load(&key) {
            lock(windows).insert(id, w.clone());
            return JobEvent::Ready { id, source: WindowSource::Disk };
        }
    }

    // 4) Fresh fetch. Needs the runtime + client; if either failed to start,
    //    report it rather than hanging the job.
    let (Some(rt), Some(client)) = (ctx.rt.as_ref(), ctx.client.as_ref()) else {
        return JobEvent::Failed {
            id,
            message: "worker backend unavailable (runtime or HTTP client failed to start)".into(),
        };
    };
    match rt.block_on(client.fetch_vectors(&req)) {
        Ok(recs) => {
            let w = EphemerisWindow::new(key, recs);
            // Best-effort persist; a failed write does not fail the job
            // (same policy as the CLI `window` subcommand).
            if let Some(cache) = &ctx.cache {
                let _ = cache.store(&w.key, &w);
            }
            lock(windows).insert(id, w.clone());
            JobEvent::Ready { id, source: WindowSource::Fetch }
        }
        Err(e) => {
            // D100/D101: the API refuses the WHOLE window when either
            // edge falls outside the target's ephemeris availability, and
            // the refusal names the edge and the bound:
            //   "No ephemeris for target … prior to A.D. <B> TDB" — the
            //     START precedes availability (a cell reaching back past
            //     a just-launched spacecraft: user report 2026-12-31,
            //     MMX −239 at 2026-10-20, the 14-day cell starting Oct 10);
            //   "No ephemeris for target … after A.D. <B> TDB" — the STOP
            //     exceeds availability (user report 2027-01-01: December
            //     cells reaching past MMX's 2027-01-16 end of ephemeris).
            // A cell can straddle BOTH edges (a 365 d tier-2 cell around
            // MMX's Oct 19 – Jan 16 window), so the clamp is a bounded
            // loop: each refusal clamps exactly ONE edge — the start up
            // to B + margin, the stop down to B − margin (the margin
            // keeps the clamp safely inside the bound on the whole-second
            // wire, symmetric for both directions) — and every candidate
            // is disk-checked before fetching, so a revisit of the same
            // cell stays network-free after the first pass (D36/D94). At
            // most two clamps (one per edge); a clamp that cannot help —
            // the clamped edge would cross the other one, i.e. the whole
            // window lies outside availability (a scrub before launch or
            // past the end of ephemeris) — or an unparseable refusal
            // falls through to the failure report, whose message carries
            // the API's own reason.
            let mut s_jd = start_jd;
            let mut t_jd = stop_jd;
            let mut err = e;
            let mut used_before = false;
            let mut used_after = false;
            loop {
                // The clamp decision off the latest refusal: which edge
                // moves and to where — `None` when no clamp can help (no
                // bound stated, this edge already clamped, or the clamped
                // edge would cross the other one). The `used_*` flags
                // bound the loop: at most one clamp per edge.
                let next = match availability_bound_of(&err) {
                    Some((bound, AvailabilitySide::Before)) if !used_before => {
                        used_before = true;
                        let c = bound + AVAILABILITY_MARGIN_SECS / SECS_PER_DAY;
                        if c < t_jd { Some((c, t_jd)) } else { None }
                    }
                    Some((bound, AvailabilitySide::After)) if !used_after => {
                        used_after = true;
                        let c = bound - AVAILABILITY_MARGIN_SECS / SECS_PER_DAY;
                        if c > s_jd { Some((s_jd, c)) } else { None }
                    }
                    _ => None,
                };
                let Some((ns, nt)) = next else {
                    return JobEvent::Failed { id, message: format!("Horizons fetch failed: {err}") };
                };
                s_jd = ns;
                t_jd = nt;
                // Rebuild the request for the clamped edges (a finite JD
                // always formats — to_horizons_dt only rejects NaN/inf,
                // unreachable from a parsed date; kept honest anyway).
                let (Some(start2), Some(stop2)) =
                    (JulianDate(s_jd).to_horizons_dt(), JulianDate(t_jd).to_horizons_dt())
                else {
                    return JobEvent::Failed { id, message: "window bounds are not valid Julian Dates".into() };
                };
                let req2 = HorizonsRequest::new(id.to_string(), center)
                    .window(start2, stop2)
                    .step_size(step)
                    .as_vectors();
                let key2 = match CacheKey::from_request(&req2) {
                    Ok(k) => k,
                    Err(e) => return JobEvent::Failed { id, message: format!("invalid query: {e}") },
                };
                // Disk first: a previous session may already have cached
                // this exact clamped window — serve it offline (bounded
                // revisits, D36).
                if let Some(cache) = &ctx.cache {
                    if let Some(w) = cache.load(&key2) {
                        lock(windows).insert(id, w.clone());
                        return JobEvent::Ready { id, source: WindowSource::Disk };
                    }
                }
                // Fresh fetch of the clamped window (rt/client are in
                // scope — the availability check above passed).
                match rt.block_on(client.fetch_vectors(&req2)) {
                    Ok(recs) => {
                        let w = EphemerisWindow::new(key2, recs);
                        // Best-effort persist (same policy as the plain
                        // fetch path).
                        if let Some(cache) = &ctx.cache {
                            let _ = cache.store(&w.key, &w);
                        }
                        lock(windows).insert(id, w.clone());
                        return JobEvent::Ready { id, source: WindowSource::Fetch };
                    }
                    Err(e2) => {
                        // The clamped window was refused too — its
                        // refusal may name the OTHER edge (a cell
                        // straddling both availability bounds): loop
                        // around and clamp that one.
                        err = e2;
                    }
                }
            }
        }
    }
}

/// Process one `OBJ_DATA` job (M10): fetch the physical-properties block for
/// `id` and validate it. No window map / disk cache involvement (see
/// [`Job::ObjData`]'s docs). Never panics; every failure path becomes a
/// [`JobEvent::Failed`].
///
/// Two validation traps, both found by live probing on 2026-12-29:
/// - [`target_matches`]: a response header naming a *different* catalog id
///   means Horizons silently resolved another body — refuse rather than paint
///   the wrong object. A header-less short form (the Sun) is tolerated:
///   there is nothing to contradict.
/// - empty metadata: asteroid 400 (Ducrosa) and Voyager 1 (−31) return a
///   parseable envelope with no physical block at all — `name` AND
///   `radius_km()` both absent. Refuse those; a Sun-style short form carries
///   radius / tilt / spin, so it survives this check. (The Earth–Moon
///   barycenter, id 3, *does* parse a name — but it is refused upstream at
///   submit time in `SolvisBackend::request_obj_data`, D70.)
fn process_obj_data(id: i64, ctx: &WorkerCtx) -> JobEvent {
    let (Some(rt), Some(client)) = (ctx.rt.as_ref(), ctx.client.as_ref()) else {
        return JobEvent::Failed {
            id,
            message: "worker backend unavailable (runtime or HTTP client failed to start)".into(),
        };
    };
    let req = HorizonsRequest::new(id.to_string(), "@10").with_obj_data();
    match rt.block_on(client.fetch_obj_meta(&req)) {
        Ok(meta) => {
            if !target_matches(&meta, BodyId(id)) {
                return JobEvent::Failed {
                    id,
                    message: "Horizons resolved this id to a different body".into(),
                };
            }
            if meta.name.is_none() && meta.radius_km().is_none() {
                return JobEvent::Failed {
                    id,
                    message: "Horizons reported no physical data for this id".into(),
                };
            }
            JobEvent::ObjData { id, meta }
        }
        Err(e) => JobEvent::Failed { id, message: format!("Horizons OBJ_DATA fetch failed: {e}") },
    }
}

/// Process one MB-listing job (D85): disk hit → fresh fetch → parse →
/// persist. Never panics; every failure path becomes a [`JobEvent::MbFailed`].
///
/// Disk-first, by design: the listing is near-static ("does not change
/// often"), so the common case is a deserialization of the persisted file —
/// no network at all, works offline. Only a cold cache reaches Horizons
/// (`COMMAND=MB`, the same request the CLI's `catalog --mb` subcommand
/// runs); the parsed entries are then stored under the fixed cache file
/// name so every later session serves offline.
fn process_mb_catalog(ctx: &WorkerCtx) -> JobEvent {
    // 1) Disk hit: a previous session cached the listing — serve it.
    if let Some(cache) = &ctx.cache {
        if let Some(entries) = load_mb_catalog(cache) {
            return JobEvent::MbCatalog { entries };
        }
    }

    // 2) Fresh fetch. Needs the runtime + client; if either failed to start,
    //    report it rather than hanging the job.
    let (Some(rt), Some(client)) = (ctx.rt.as_ref(), ctx.client.as_ref()) else {
        return JobEvent::MbFailed {
            message: "worker backend unavailable (runtime or HTTP client failed to start)".into(),
        };
    };
    let req = HorizonsRequest::catalog_listing();
    match rt.block_on(client.fetch_mb_catalog(&req)) {
        Ok(text) => match parse_mb_catalog(&text) {
            Ok(entries) => {
                // Best-effort persist; a failed write does not fail the job
                // (same policy as the window cache, D36).
                if let Some(cache) = &ctx.cache {
                    let _ = store_mb_catalog(cache, &entries);
                }
                JobEvent::MbCatalog { entries }
            }
            Err(e) => JobEvent::MbFailed { message: format!("MB listing parse failed: {e}") },
        },
        Err(e) => JobEvent::MbFailed { message: format!("Horizons MB listing fetch failed: {e}") },
    }
}

/// Lock a mutex, recovering from poisoning instead of propagating a panic:
/// a worker that panicked mid-lock must not take the whole backend down.
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}