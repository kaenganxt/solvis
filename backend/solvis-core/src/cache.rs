//! Ephemeris window cache.
//!
//! Two tiers, both keyed by [`crate::model::CacheKey`] (body id, centre,
//! window, step — a hit only for a byte-identical query):
//!
//! - [`MemoryCache`] — always available, WASM-safe. The adapter keeps the
//!   current view's windows here.
//! - [`DiskCache`] — behind the **`fs`** feature (`std::fs`), persists
//!   windows as JSON files named by [`CacheKey::file_name`] so a restart
//!   (or a future OPFS-backed build) reuses prior fetches. Writes are
//!   atomic (temp file + rename); corrupt files are reported as misses and
//!   never crash the caller.
//!
//! On `wasm32-unknown-unknown` the `fs` feature stays off and only
//! [`MemoryCache`] compiles; the plan's follow-up is an OPFS-backed tier
//! with the same interface (future work — see CHANGELOG.md, M3 line).
//!
//! Neither cache evicts on its own: the window set is bounded by the default
//! 1960–2035 view and the adaptive step policy, which is deliberately small.
//! A future tier may add LRU eviction without changing these APIs.

use std::collections::HashMap;
#[cfg(feature = "fs")]
use std::path::{Path, PathBuf};

use serde::{de::DeserializeOwned, Serialize};

use crate::ephemeris::EphemerisError;
use crate::model::{CacheKey, EphemerisWindow};

/// Errors surfaced by cache persistence.
#[derive(Debug, thiserror::Error)]
pub enum CacheError {
    /// The cache directory could not be created / enumerated.
    #[error("cache IO failed: {0}")]
    Io(#[from] std::io::Error),
    /// A cached file existed but could not be parsed (treat as a miss).
    #[error("cached window was corrupt: {0}")]
    Corrupt(String),
    /// An ephemeris parse error bubbled up from a fetch-then-store path.
    #[error(transparent)]
    Ephemeris(#[from] EphemerisError),
}

/// In-memory window cache. Cheap to clone per-thread if the adapter needs
/// isolation; lookups are O(1).
#[derive(Debug, Default)]
pub struct MemoryCache {
    map: HashMap<CacheKey, EphemerisWindow>,
}

impl MemoryCache {
    /// Create an empty cache.
    pub fn new() -> Self {
        Self::default()
    }

    /// Insert (or replace) a window.
    pub fn insert(&mut self, key: CacheKey, window: EphemerisWindow) {
        self.map.insert(key, window);
    }

    /// Look up an exact key.
    pub fn get(&self, key: &CacheKey) -> Option<&EphemerisWindow> {
        self.map.get(key)
    }

    /// Number of cached windows.
    pub fn len(&self) -> usize {
        self.map.len()
    }

    /// Whether nothing is cached.
    pub fn is_empty(&self) -> bool {
        self.map.is_empty()
    }

    /// Cached windows, in insertion order (unordered map iteration).
    pub fn windows(&self) -> impl Iterator<Item = (&CacheKey, &EphemerisWindow)> {
        self.map.iter()
    }
}

/// File-backed window cache (requires the `fs` feature).
///
/// One JSON file per [`CacheKey`] under `dir`; the file name comes from
/// [`CacheKey::file_name`]. Atomic writes mean a crash mid-save never leaves
/// a half-written window to be mistaken for a hit.
#[cfg(feature = "fs")]
#[derive(Debug)]
pub struct DiskCache {
    dir: PathBuf,
}

#[cfg(feature = "fs")]
impl DiskCache {
    /// Open (creating if needed) a cache directory.
    pub fn open(dir: impl Into<PathBuf>) -> Result<Self, CacheError> {
        let dir = dir.into();
        std::fs::create_dir_all(&dir)?;
        Ok(Self { dir })
    }

    /// The directory this cache writes to.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// Load the window for `key`, or `None` on miss / unreadable / corrupt.
    ///
    /// Corruption is *not* an error here: a damaged file is a miss (the file
    /// stays in place; the next store overwrites it atomically).
    pub fn load(&self, key: &CacheKey) -> Option<EphemerisWindow> {
        let path = self.dir.join(key.file_name());
        let text = std::fs::read_to_string(&path).ok()?;
        serde_json::from_str(&text).ok()
    }

    /// Store a window for `key` atomically (write `*.tmp`, then rename).
    pub fn store(&self, key: &CacheKey, window: &EphemerisWindow) -> Result<(), CacheError> {
        let path = self.dir.join(key.file_name());
        let tmp = self.dir.join(format!("{}.tmp", key.file_name()));
        let text = serde_json::to_string_pretty(window).map_err(|e| CacheError::Corrupt(e.to_string()))?;
        std::fs::write(&tmp, text)?;
        std::fs::rename(&tmp, &path)?;
        Ok(())
    }

    /// Store-then-load round trip helper used by tests and the adapter's
    /// "fetch, persist, serve" path: stores `window` and returns what a
    /// later `load` will yield.
    pub fn store_and_verify(&self, key: &CacheKey, window: &EphemerisWindow) -> Result<(), CacheError> {
        self.store(key, window)?;
        let back = self
            .load(key)
            .ok_or_else(|| CacheError::Corrupt("round trip failed".into()))?;
        if back.records.len() != window.records.len() {
            return Err(CacheError::Corrupt("record count mismatch".into()));
        }
        Ok(())
    }

    /// Find a cached window for `id` **without** knowing the exact query key.
    ///
    /// Used by the adapter's `state_at(id, jd)` disk fallback (D35): after a
    /// restart the in-memory window map is empty, but a previous session may
    /// have persisted windows for this body. Enumerates `{id}_*.json` files,
    /// parses each, verifies `window.key.id == id`, and returns the window
    /// with the most samples (widest coverage); ties break on file name so
    /// the choice is deterministic. Corrupt or unreadable files are skipped,
    /// never an error. Returns `None` when nothing usable is cached.
    pub fn load_latest_for_id(&self, id: i64) -> Option<EphemerisWindow> {
        let candidates = self.valid_windows_for_id(id);
        Self::pick_widest(candidates.iter())
    }

    /// Find a cached window for `id` whose sampled range CONTAINS `jd` (D103).
    ///
    /// The widest-window rule above can land on a window that MISSES the
    /// query while another persisted window covers it — and `state_at` gates
    /// on range (M11), so a covering window must not be shadowed. Same
    /// enumeration + widest-first/ties-by-name choice, filtered to
    /// `window.contains(jd)` (the 1e-9-inclusive check `state_at_within`
    /// uses). Corrupt or unreadable files are skipped, never an error.
    pub fn load_covering_for_id(&self, id: i64, jd: f64) -> Option<EphemerisWindow> {
        let candidates = self.valid_windows_for_id(id);
        Self::pick_widest(candidates.iter().filter(|(_, w)| w.contains(jd)))
    }

    /// Enumerate `{id}_*.json` under the cache dir, parse each, and keep the
    /// windows whose `key.id` matches `id` — as (file name, window) pairs.
    /// Corrupt or unreadable files are skipped, never an error; a missing or
    /// unreadable directory yields no candidates.
    fn valid_windows_for_id(&self, id: i64) -> Vec<(String, EphemerisWindow)> {
        let prefix = format!("{id}_");
        let mut out = Vec::new();
        let entries = match std::fs::read_dir(&self.dir) {
            Ok(e) => e,
            Err(_) => return out,
        };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if !name.starts_with(&prefix) || !name.ends_with(".json") {
                continue;
            }
            let text = match std::fs::read_to_string(entry.path()) {
                Ok(t) => t,
                Err(_) => continue,
            };
            let window: EphemerisWindow = match serde_json::from_str(&text) {
                Ok(w) => w,
                Err(_) => continue,
            };
            if window.key.id == id {
                out.push((name, window));
            }
        }
        out
    }

    /// The widest candidate (most samples); ties break on file name so the
    /// choice is deterministic regardless of directory enumeration order.
    fn pick_widest<'a>(
        cands: impl Iterator<Item = &'a (String, EphemerisWindow)>,
    ) -> Option<EphemerisWindow> {
        let mut best: Option<&(String, EphemerisWindow)> = None;
        for c in cands {
            let better = match best {
                None => true,
                Some((bn, bw)) => {
                    // (file name, window) pairs: more samples wins; ties
                    // break on the file name.
                    c.1.records.len() > bw.records.len()
                        || (c.1.records.len() == bw.records.len() && c.0 < *bn)
                }
            };
            if better {
                best = Some(c);
            }
        }
        best.map(|(_, w)| w.clone())
    }
}

/// Generic JSON-cache helpers, shared by the tiers above and future OPFS tier.
/// (Free functions so a wasm target can reuse them with its own storage.)
pub fn encode_json<T: Serialize>(value: &T) -> Result<String, CacheError> {
    serde_json::to_string_pretty(value).map_err(|e| CacheError::Corrupt(e.to_string()))
}

/// Parse cached JSON text back into `T`; parse failures are [`CacheError::Corrupt`]
/// (treated as a miss by the tiers above).
pub fn decode_json<T: DeserializeOwned>(text: &str) -> Result<T, CacheError> {
    serde_json::from_str(text).map_err(|e| CacheError::Corrupt(e.to_string()))
}

#[cfg(all(test, feature = "fs"))]
mod tests {
    use super::*;
    use crate::catalog::BodyId;
    use crate::ephemeris::{EphemerisRecord, StateVector};
    use crate::model::StepPolicy;

    fn rec(jd: f64) -> EphemerisRecord {
        EphemerisRecord {
            jd,
            state: StateVector {
                x_km: 1.496e8 + jd,
                y_km: -3.0e5,
                z_km: 1.0e4,
                vx_km_s: 29.0,
                vy_km_s: 1.0,
                vz_km_s: -0.5,
            },
        }
    }

    fn key() -> CacheKey {
        CacheKey {
            id: BodyId::MOON.0,
            center: "@10".into(),
            start: "2026-12-20".into(),
            stop: "2026-12-22".into(),
            step: StepPolicy::default().for_kind(crate::catalog::BodyKind::Moon).into(),
        }
    }

    fn window() -> EphemerisWindow {
        EphemerisWindow::new(key(), vec![rec(2_461_394.5), rec(2_461_395.5), rec(2_461_396.5)])
    }

    #[test]
    fn disk_cache_round_trip() {
        let dir = std::env::temp_dir().join(format!("solvis-cache-test-{}", std::process::id()));
        let cache = DiskCache::open(&dir).expect("open temp cache dir");
        let w = window();
        cache.store(&key(), &w).expect("store");
        let back = cache.load(&key()).expect("load");
        assert_eq!(back.records.len(), w.records.len());
        assert!((back.records[1].state.x_km - w.records[1].state.x_km).abs() < 1e-9);
        // The file name is human-readable and derived from the key.
        assert!(dir.join(key().file_name()).exists());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn disk_cache_miss_and_corruption_are_silent() {
        let dir = std::env::temp_dir().join(format!("solvis-cache-test2-{}", std::process::id()));
        let cache = DiskCache::open(&dir).expect("open");
        assert!(cache.load(&key()).is_none(), "miss on empty cache");
        cache.store(&key(), &window()).expect("store");
        // Corrupt the file: must be a miss, never a panic or error.
        std::fs::write(dir.join(key().file_name()), b"{ not json").unwrap();
        assert!(cache.load(&key()).is_none());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn store_leaves_no_tmp_files() {
        let dir = std::env::temp_dir().join(format!("solvis-cache-test3-{}", std::process::id()));
        let cache = DiskCache::open(&dir).expect("open");
        cache.store(&key(), &window()).expect("store");
        let leftovers: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .filter(|n| n.ends_with(".tmp"))
            .collect();
        assert!(leftovers.is_empty(), "atomic write must rename away the temp file: {leftovers:?}");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn load_latest_for_id_picks_widest_window() {
        let dir = std::env::temp_dir().join(format!("solvis-cache-test4-{}", std::process::id()));
        let cache = DiskCache::open(&dir).expect("open");

        // A narrow window (2 samples) and a wide one (3 samples) for the same body.
        let narrow_key = CacheKey {
            id: BodyId::MOON.0,
            center: "@10".into(),
            start: "2026-12-20".into(),
            stop: "2026-12-21".into(),
            step: "1h".into(),
        };
        let narrow = EphemerisWindow::new(narrow_key.clone(), vec![rec(2_461_394.5), rec(2_461_395.5)]);
        cache.store(&narrow_key, &narrow).expect("store narrow");
        // The full `window()` fixture has 3 samples for the same id.
        cache.store(&key(), &window()).expect("store wide");
        // An unrelated body must be ignored.
        let other_key = CacheKey {
            id: BodyId::EARTH.0,
            center: "@10".into(),
            start: "2026-12-20".into(),
            stop: "2026-12-22".into(),
            step: "1d".into(),
        };
        cache.store(&other_key, &window()).expect("store other");

        let found = cache.load_latest_for_id(BodyId::MOON.0).expect("fallback window");
        assert_eq!(found.records.len(), 3, "widest window for id must win");
        // Unknown id => None.
        assert!(cache.load_latest_for_id(999_999).is_none());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn load_covering_for_id_beats_a_wider_non_covering_window() {
        let dir = std::env::temp_dir().join(format!("solvis-cache-test5-{}", std::process::id()));
        let cache = DiskCache::open(&dir).expect("open");

        // The m8 regression shape (D103): a wide recent window and a narrow
        // J2000 window for the same body. The recent one has MORE samples,
        // so the widest-window rule lands on it — but it misses the J2000
        // query the covering lookup has to answer.
        let recent_key = CacheKey {
            id: BodyId::MOON.0,
            center: "@10".into(),
            start: "2026-12-19".into(),
            stop: "2026-12-30".into(),
            step: "1d".into(),
        };
        let recent = EphemerisWindow::new(
            recent_key.clone(),
            vec![rec(2_461_394.5), rec(2_461_395.5), rec(2_461_396.5), rec(2_461_397.5)],
        );
        cache.store(&recent_key, &recent).expect("store recent");
        let j2000_key = CacheKey {
            id: BodyId::MOON.0,
            center: "@10".into(),
            start: "2000-01-01".into(),
            stop: "2000-01-03".into(),
            step: "1d".into(),
        };
        let j2000 = EphemerisWindow::new(j2000_key.clone(), vec![rec(2_451_545.0), rec(2_451_546.0)]);
        cache.store(&j2000_key, &j2000).expect("store j2000");

        // The widest-window scan still lands on the 4-sample December window...
        assert_eq!(
            cache.load_latest_for_id(BodyId::MOON.0).expect("widest").records.len(),
            4,
            "the widest rule is unchanged"
        );
        // ...but the covering lookup must return the J2000 window for J2000.
        let covering = cache.load_covering_for_id(BodyId::MOON.0, 2_451_545.0).expect("covering window");
        assert_eq!(covering.records.len(), 2, "a covering window must not be shadowed by a wider miss");
        assert!(covering.contains(2_451_545.0));
        // A query inside the December window still answers from there.
        let dec = cache.load_covering_for_id(BodyId::MOON.0, 2_461_395.5).expect("december window");
        assert_eq!(dec.records.len(), 4);
        // A query outside both windows: None even though windows exist.
        assert!(cache.load_covering_for_id(BodyId::MOON.0, 2_470_000.0).is_none());
        std::fs::remove_dir_all(&dir).ok();

        // Empty cache: None, never a panic.
        let dir2 = std::env::temp_dir().join(format!("solvis-cache-test6-{}", std::process::id()));
        let cache2 = DiskCache::open(&dir2).expect("open");
        assert!(cache2.load_covering_for_id(BodyId::MOON.0, 2_451_545.0).is_none());
        std::fs::remove_dir_all(&dir2).ok();
    }
}

#[cfg(test)]
mod tests_no_fs {
    use super::*;

    fn key() -> CacheKey {
        CacheKey { id: 301, center: "@10".into(), start: "a".into(), stop: "b".into(), step: "1h".into() }
    }

    #[test]
    fn memory_cache_round_trip() {
        let mut m = MemoryCache::new();
        assert!(m.is_empty());
        let w = EphemerisWindow::new(key(), vec![]);
        m.insert(key(), w);
        assert_eq!(m.len(), 1);
        assert!(m.get(&key()).is_some());
        assert!(m.get(&key().clone()).is_some(), "keys match by value");
    }

    #[test]
    fn json_helpers_round_trip() {
        let w = EphemerisWindow::new(key(), vec![]);
        let s = encode_json(&w).expect("encode");
        let back: EphemerisWindow = decode_json(&s).expect("decode");
        assert_eq!(back.records.len(), 0);
        assert!(decode_json::<EphemerisWindow>("nope").is_err());
    }
}
