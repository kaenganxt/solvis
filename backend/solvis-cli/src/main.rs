//! Solvis CLI harness.
//!
//! Exercises `solvis-core` without launching Godot — useful for validating the
//! Horizons client, CSV parser, and time model against the live API.
//!
//! Examples:
//! ```sh
//! # Fetch the Moon's heliocentric-anchored ephemeris over the default window
//! solvis-cli fetch 301 --center 301 --start 2026-12-20 --end 2026-12-27 --step 1d
//! # Fetch physical-object metadata for Jupiter
//! solvis-cli obj 599
//! # Validate curated ids against the live MB listing; dump it for id discovery
//! solvis-cli catalog --live
//! solvis-cli catalog --mb --limit 20
//! # Fetch a window through the disk cache and evaluate it at an arbitrary instant
//! solvis-cli window 301 --center @10 --start 2026-12-20 --stop 2026-12-22 --step 1h \
//!     --cache-dir ./target/solvis-cache --at 2461394.37
//! ```

use std::process::ExitCode;

use clap::{Parser, Subcommand};
use solvis_core::catalog::{BodyId, Catalog};
use solvis_core::horizons::{HorizonsClient, HorizonsRequest};

#[derive(Parser)]
#[command(name = "solvis-cli", about = "Solvis solar-system data harness")]
struct Cli {
    #[command(subcommand)]
    cmd: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Fetch a body's ephemeris state vectors from Horizons.
    Fetch {
        /// Body id or name to query.
        command: String,
        /// Reference body for CENTER (default: Sun barycentre `@10`).
        #[arg(long, default_value = "@10")]
        center: String,
        /// Start time (calendar YYYY-MM-DD).
        #[arg(long, default_value = "2026-12-20")]
        start: String,
        /// End time.
        #[arg(long, default_value = "2026-12-27")]
        end: String,
        /// Step size (Horizons STEP_SIZE, e.g. `1d`).
        #[arg(long, default_value = "1d")]
        step: String,
        /// Limit printed records.
        #[arg(long, default_value_t = 10)]
        limit: usize,
    },
    /// Fetch physical-object metadata (OBJ_DATA) for a body.
    Obj {
        /// Body id or name.
        command: String,
        /// Print the full narrative response instead of the parsed summary.
        #[arg(long)]
        raw: bool,
    },
    /// Fetch a state-vector window through the disk cache (miss => fetch +
    /// store, hit => reuse) and evaluate it at an arbitrary instant via
    /// cubic-Lagrange interpolation. Exercises the M3 cache+interp pipeline.
    Window {
        /// Body id (numeric — cache keys are keyed by id).
        id: i64,
        /// Reference body for CENTER (default: Sun barycentre `@10`).
        #[arg(long, default_value = "@10")]
        center: String,
        /// Start time (calendar YYYY-MM-DD).
        #[arg(long, default_value = "2026-12-20")]
        start: String,
        /// Stop time (Horizons STOP_TIME).
        #[arg(long, default_value = "2026-12-22")]
        stop: String,
        /// Step size (Horizons STEP_SIZE, e.g. `1h`).
        #[arg(long, default_value = "1h")]
        step: String,
        /// Cache directory (created if missing).
        #[arg(long, default_value = "./target/solvis-cache")]
        cache_dir: String,
        /// Julian Date to evaluate after the window is loaded; prints the
        /// interpolated state vector (cubic Lagrange between samples).
        #[arg(long)]
        at: Option<f64>,
    },
    /// Print the default planetary catalog; `--live` validates every curated
    /// Horizons id against the authoritative `COMMAND=MB` listing, `--mb`
    /// dumps that listing (for discovering moon/spacecraft ids).
    Catalog {
        /// Fetch the MB listing and verify every curated id exists in it.
        #[arg(long)]
        live: bool,
        /// Dump the MB listing rows (id, name, designation, aliases).
        #[arg(long)]
        mb: bool,
        /// Limit printed MB rows (0 = all).
        #[arg(long, default_value_t = 0)]
        limit: usize,
    },
}

fn main() -> ExitCode {
    let cli = Cli::parse();
    match cli.cmd {
        Command::Window { id, center, start, stop, step, cache_dir, at } => {
            let req = HorizonsRequest::new(id.to_string(), center)
                .window(start, stop)
                .step_size(step)
                .as_vectors();
            let key = match solvis_core::model::CacheKey::from_request(&req) {
                Ok(k) => k,
                Err(e) => { eprintln!("cache key error: {e}"); return ExitCode::FAILURE; }
            };
            let cache = match solvis_core::cache::DiskCache::open(&cache_dir) {
                Ok(c) => c,
                Err(e) => { eprintln!("cache dir error: {e}"); return ExitCode::FAILURE; }
            };
            println!("cache file: {}", cache.dir().join(key.file_name()).display());

            let cached = cache.load(&key);
            let window = match cached {
                Some(w) => { println!("cache HIT ({} samples)", w.records.len()); w }
                None => {
                    println!("cache MISS — fetching from Horizons");
                    let rt = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
                        Ok(rt) => rt,
                        Err(e) => { eprintln!("runtime error: {e}"); return ExitCode::FAILURE; }
                    };
                    let client = match HorizonsClient::new() {
                        Ok(c) => c,
                        Err(e) => { eprintln!("client error: {e}"); return ExitCode::FAILURE; }
                    };
                    let recs = match rt.block_on(client.fetch_vectors(&req)) {
                        Ok(r) => r,
                        Err(e) => { eprintln!("ephemeris fetch failed: {e}"); return ExitCode::FAILURE; }
                    };
                    let w = solvis_core::model::EphemerisWindow::new(key.clone(), recs);
                    if let Err(e) = cache.store(&key, &w) {
                        eprintln!("warning: could not persist window: {e}");
                    }
                    println!("stored {} samples", w.records.len());
                    w
                }
            };

            match (window.start_jd(), window.stop_jd(), window.records.len()) {
                (Some(lo), Some(hi), n) => println!(
                    "window: JD {lo:.4} .. {hi:.4} ({} samples)", n
                ),
                _ => { println!("window: empty"); return ExitCode::SUCCESS; }
            }

            // Always show the interpolation sanity check at a sample midpoint.
            if window.records.len() >= 2 {
                let mid = 0.5 * (window.records[0].jd + window.records[1].jd);
                match window.state_at(mid) {
                    Some(s) => println!(
                        "interp @ JD {mid:.4} (midpoint of first pair): |r|={:.3e} km  |v|={:.3} km/s",
                        s.distance_km(), s.speed_km_s()
                    ),
                    None => { println!("interp: unavailable"); }
                }
            }

            if let Some(jd) = at {
                match window.state_at(jd) {
                    Some(s) => println!(
                        "state @ JD {jd:.4}: X={:.1} km  Y={:.1} km  Z={:.1} km  \
                         VX={:.4} km/s  VY={:.4} km/s  VZ={:.4} km/s",
                        s.x_km, s.y_km, s.z_km, s.vx_km_s, s.vy_km_s, s.vz_km_s
                    ),
                    None => { println!("state @ JD {jd:.4}: empty window"); return ExitCode::FAILURE; }
                }
            }
            ExitCode::SUCCESS
        }
        Command::Catalog { live, mb, limit } => {
            let cat = Catalog::default_planetary();
            let mut bodies: Vec<_> = cat.iter().cloned().collect();
            bodies.sort_by_key(|b| b.id.0);

            if !live && !mb {
                println!("default planetary catalog ({} bodies):", cat.len());
                for b in &bodies {
                    println!("  {:>10}  {:<24} {:?}", b.id.0, b.name, b.kind);
                }
                return ExitCode::SUCCESS;
            }

            let rt = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
                Ok(rt) => rt,
                Err(e) => { eprintln!("runtime error: {e}"); return ExitCode::FAILURE; }
            };
            let client = match HorizonsClient::new() {
                Ok(c) => c,
                Err(e) => { eprintln!("client error: {e}"); return ExitCode::FAILURE; }
            };
            let req = HorizonsRequest::catalog_listing();
            let text = match rt.block_on(client.fetch_mb_catalog(&req)) {
                Ok(t) => t,
                Err(e) => { eprintln!("MB listing fetch failed: {e}"); return ExitCode::FAILURE; }
            };
            let entries = match solvis_core::mbcatalog::parse_mb_catalog(&text) {
                Ok(e) => e,
                Err(e) => { eprintln!("MB listing parse failed: {e}"); return ExitCode::FAILURE; }
            };

            if mb {
                println!("MB listing ({} entries):", entries.len());
                for e in entries.iter().take(if limit == 0 { usize::MAX } else { limit }) {
                    println!(
                        "  {:>11}  {:<35} {:<13} {}",
                        e.id,
                        e.name,
                        e.designation.as_deref().unwrap_or(""),
                        e.aliases.as_deref().unwrap_or("")
                    );
                }
            }

            if live {
                println!();
                println!("curated id validation against {} MB entries:", entries.len());
                let mut missing = 0;
                for b in &bodies {
                    match entries.iter().find(|e| e.id == b.id.0) {
                        Some(e) => {
                            println!("  ok    {:>10}  {:<24} -> MB: {}", b.id.0, b.name, e.name);
                        }
                        None => {
                            println!("  MISS  {:>10}  {:<24} -> not in MB listing", b.id.0, b.name);
                            missing += 1;
                        }
                    }
                }
                if missing > 0 {
                    eprintln!("{missing} curated id(s) missing from the MB listing — catalog drift!");
                    return ExitCode::FAILURE;
                }
                println!("all {} curated ids verified", bodies.len());
            }
            ExitCode::SUCCESS
        }
        Command::Obj { command, raw } => {
            let req = HorizonsRequest::new(command.clone(), "@10").with_obj_data();
            let rt = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
                Ok(rt) => rt,
                Err(e) => { eprintln!("runtime error: {e}"); return ExitCode::FAILURE; }
            };
            let client = match HorizonsClient::new() {
                Ok(c) => c,
                Err(e) => { eprintln!("client error: {e}"); return ExitCode::FAILURE; }
            };
            if raw {
                match rt.block_on(client.fetch_result(&req)) {
                    Ok(text) => { println!("{text}"); ExitCode::SUCCESS }
                    Err(e) => { eprintln!("OBJ_DATA fetch failed: {e}"); ExitCode::FAILURE }
                }
            } else {
                match rt.block_on(client.fetch_obj_meta(&req)) {
                    Ok(meta) => {
                        // ID validation: when the user passed a numeric id, the
                        // `Target body name` header must name the same body.
                        // Short-form responses (the Sun) omit the header and
                        // are tolerated by `target_matches`.
                        if let Ok(requested) = command.parse::<i64>() {
                            if !solvis_core::objdata::target_matches(&meta, BodyId(requested)) {
                                eprintln!(
                                    "warning: requested id {requested}, but the response \
                                     describes {} ({})",
                                    meta.name.as_deref().unwrap_or("<unnamed>"),
                                    meta.id.map(|i| i.to_string()).unwrap_or_else(|| "no header".into()),
                                );
                            }
                        }
                        print_meta_summary(&meta);
                        ExitCode::SUCCESS
                    }
                    Err(e) => { eprintln!("OBJ_DATA fetch failed: {e}"); ExitCode::FAILURE }
                }
            }
        }
        Command::Fetch { command, center, start, end, step, limit } => {
            let req = HorizonsRequest::new(command, center)
                .window(start, end)
                .step_size(step)
                .as_vectors();
            let rt = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
                Ok(rt) => rt,
                Err(e) => { eprintln!("runtime error: {e}"); return ExitCode::FAILURE; }
            };
            match rt.block_on(fetch_vectors(&req)) {
                Ok(recs) => {
                    println!("fetched {} records", recs.len());
                    for r in recs.iter().take(limit) {
                        println!(
                            "  JD {:.3}  X={:.1} km  Y={:.1} km  Z={:.1} km  |r|={:.3e} km  |v|={:.3} km/s",
                            r.jd,
                            r.state.x_km, r.state.y_km, r.state.z_km,
                            r.state.distance_km(),
                            r.state.speed_km_s()
                        );
                    }
                    ExitCode::SUCCESS
                }
                Err(e) => { eprintln!("ephemeris fetch failed: {e}"); ExitCode::FAILURE }
            }
        }
    }
}

/// One-line-per-field rendering of parsed `OBJ_DATA` metadata.
fn print_meta_summary(meta: &solvis_core::objdata::BodyMeta) {
    let header = match (&meta.name, meta.id) {
        (Some(n), Some(id)) => format!("{n} ({id})"),
        _ => "<unnamed body>".to_string(),
    };
    println!("{header}");
    if let Some(m) = meta.mass_kg {
        println!("  mass       : {m:.4e} kg");
    }
    if let Some(r) = meta.vol_mean_radius_km {
        println!("  radius     : {r} km (volume-mean — rendering radius)");
    }
    if let Some(e) = meta.equatorial_radius_km {
        println!("  equatorial : {e} km");
    }
    if let Some(t) = meta.obliquity_deg {
        println!("  tilt       : {t} deg");
    }
    match meta.spin_period_hr() {
        Some(hr) if hr < 0.0 => println!("  spin       : {hr:.4} h (retrograde)"),
        Some(hr) => println!("  spin       : {hr:.4} h"),
        None => println!("  spin       : not reported"),
    }
}

async fn fetch_vectors(req: &HorizonsRequest) -> Result<Vec<solvis_core::ephemeris::EphemerisRecord>, solvis_core::ephemeris::EphemerisError> {
    let client = HorizonsClient::new()?;
    client.fetch_vectors(req).await
}
