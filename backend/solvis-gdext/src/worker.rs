//! Background fetch worker for the GDExtension adapter.
//!
//! Design (D30/D33):
//! - One `std::thread` owns a tokio current-thread runtime, a single
//!   `HorizonsClient`, and a shared `Arc<DiskCache>`. It never touches any
//!   Godot API (`Gd<T>` is `!Send`; engine calls must happen on the main
//!   thread, and `task::spawn` panics off the main thread).
//! - The main thread enqueues [`Job`]s over a `std::sync::mpsc` channel; the
//!   worker pushes [`JobEvent`]s into a shared `Arc<Mutex<VecDeque<JobEvent>>>`.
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

use solvis_core::cache::DiskCache;
use solvis_core::horizons::{HorizonsClient, HorizonsRequest};
use solvis_core::model::{CacheKey, EphemerisWindow};
use solvis_core::time::JulianDate;

/// One window request enqueued from the main thread.
pub struct Job {
    /// Horizons catalog id (spacecraft keep negative ids).
    pub id: i64,
    /// Reference frame for the query (`"@10"` = Sun barycentre).
    pub center: String,
    /// Requested window start, as a Julian Date.
    pub start_jd: f64,
    /// Requested window stop, as a Julian Date.
    pub stop_jd: f64,
    /// Horizons `STEP_SIZE` (e.g. `"1d"`, `"1h"`, `"10m"`).
    pub step: String,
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
    Failed { id: i64, message: String },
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

/// Process one job: shared-map hit → disk hit → fresh fetch. Never panics;
/// every failure path becomes a `JobEvent::Failed`.
fn process_job(
    job: &Job,
    ctx: &WorkerCtx,
    windows: &Mutex<HashMap<i64, EphemerisWindow>>,
) -> JobEvent {
    // 1) Shared-map hit: a window for this body that already covers the
    //    requested range (D33 dedupe — no refetch).
    {
        let map = lock(windows);
        if let Some(w) = map.get(&job.id) {
            if w.contains(job.start_jd) && w.contains(job.stop_jd) {
                return JobEvent::Ready { id: job.id, source: WindowSource::Map };
            }
        }
    }

    // 2) JD → calendar datetime (D32: the live API silently rejects raw JD
    //    strings in START_TIME/STOP_TIME).
    let start = JulianDate(job.start_jd).to_calendar_dt();
    let stop = JulianDate(job.stop_jd).to_calendar_dt();
    let (Some(start), Some(stop)) = (start, stop) else {
        return JobEvent::Failed {
            id: job.id,
            message: "window bounds are not valid Julian Dates".into(),
        };
    };

    let req = HorizonsRequest::new(job.id.to_string(), job.center.clone())
        .window(start, stop)
        .step_size(job.step.clone())
        .as_vectors();

    let key = match CacheKey::from_request(&req) {
        Ok(k) => k,
        Err(e) => {
            return JobEvent::Failed { id: job.id, message: format!("invalid query: {e}") };
        }
    };

    // 3) Disk-cache hit: reuse a persisted window, refresh the shared map.
    if let Some(cache) = &ctx.cache {
        if let Some(w) = cache.load(&key) {
            lock(windows).insert(job.id, w.clone());
            return JobEvent::Ready { id: job.id, source: WindowSource::Disk };
        }
    }

    // 4) Fresh fetch. Needs the runtime + client; if either failed to start,
    //    report it rather than hanging the job.
    let (Some(rt), Some(client)) = (ctx.rt.as_ref(), ctx.client.as_ref()) else {
        return JobEvent::Failed {
            id: job.id,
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
            lock(windows).insert(job.id, w.clone());
            JobEvent::Ready { id: job.id, source: WindowSource::Fetch }
        }
        Err(e) => JobEvent::Failed { id: job.id, message: format!("Horizons fetch failed: {e}") },
    }
}

/// Lock a mutex, recovering from poisoning instead of propagating a panic:
/// a worker that panicked mid-lock must not take the whole backend down.
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}