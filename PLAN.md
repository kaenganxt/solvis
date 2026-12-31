# Solvis — Project Plan

> **Status: all milestones (M1–M11) complete** — 2026-12-28 → 2026-12-31.
> Working directory: `/data/code/Games/solvis`.
>
> This file now holds **future improvements only**. Everything else was
> relocated on 2026-12-30 (docs reorganisation after the milestones closed):
>
> | Content | Lives in |
> |---|---|
> | Goal, repository layout, system architecture, GDExtension API, Godot-side design, verification, risks | `docs/architecture.md` |
> | Decision record (D1–D96, stable numbers cited across the repo) | `docs/decisions.md` |
> | NASA JPL Horizons API reconnaissance findings (load-bearing traps + fixtures) | `docs/horizons-api.md` |
> | Milestone history + full change log | `CHANGELOG.md` |
> | Working rules (W1–W3), Godot 4.8 engine quirks, build & verification commands | `AGENTS.md` |
>
> When a new design decision is made, append a row to `docs/decisions.md`
> with the next free `D` number (AGENTS.md §7); when the change log grows,
> add a line to `CHANGELOG.md`.

---

## Future improvements

Open points carried over from the old §11 "Open items / future work"
(everything else there is resolved — see `CHANGELOG.md`):

- [ ] Verify `ssd.jpl.nasa.gov` **CORS headers** — the gating question for any
      future Web/WASM path (Godot's experimental WASM-GDExtension or a remote
      core; see the Web-export risk row in `docs/architecture.md` §7). Not
      blocking: the native GDExtension path works today.
- [ ] Optional future features:
      - `EPHEM_TYPE=SPK` kernel mode for arbitrary user-selected time ranges
        (the VECTORS window mode is capped at the 1960–2035 default window, D2);
      - light-time / **"seen position"** rendering (show bodies where they
        *appeared* at the observation instant, not their instantaneous state);
      - **dwarf planets beyond Pluto** (the catalog stops at Pluto + the
        SSS texture set has no dwarf-planet maps — D79).
- [ ] **ΔT correction** (`VEC_DELTA_T`) for real-time mode — *explicitly
      deferred per D54*: real-time mode tracks the wall clock as UTC ≈ TDB
      (ΔT ≈ 70 s at this epoch ≈ 0.008° of Earth's orbit, far below the
      1-day planet / 1-hour Moon sample-grid resolution). Revisit only when a
      use case demands sub-minute precision.
- [ ] **m8 gate: flaky exit-time SIGSEGV (pre-existing, ~1-in-3 runs)** —
      `m8_check.gd` prints "ALL CHECKS PASSED" and *then* segfaults (exit 139) at
      process exit, intermittently. It reproduces on `main` at the same rate, so it
      is **not a regression** from any recent change. Diagnosis so far: the fault is
      a jump into **unmapped memory** on a thread with a live `tokio-rt-worker`
      sibling — the Horizons worker's threads outlive the GDExtension's unload at
      shutdown (`worker.rs::spawn` discards the `JoinHandle`; nothing ever joins).
      A minimal probe does *not* reproduce it (bare session / scene modes are both
      clean) — it needs m8's full object churn + timing. Candidate fix: hold and
      join the worker thread on drop, or keep the extension mapped until the worker
      exits — **but verify godot-rust `Drop`-at-exit semantics first** (m6 already
      leaks ObjectDB instances at exit, so the destructor may never fire). Until
      this is fixed, a red `m8` step in `scripts/check.sh` may be this flake rather
      than a real failure — re-run the gate before trusting a red.
- [ ] **`state_at` disk fallback re-scans the cache dir per call for window-less
      bodies** — the backend's `state_at` (which the per-frame `state_found` gate
      calls, D88) falls back to `DiskCache::load_latest_for_id` on a map miss, which
      lists the cache directory. D88's `cache_window` promotion turns a disk *hit*
      into a map hit (one scan), but a catalog body with **no window at all** (never
      fetched) re-scans on *every frame* for as long as a session is active. Minor
      today (small dir, fast readdir) but it is on the per-frame hot path. Candidate
      fixes: a negative "no window for id" cache invalidated when a window lands, or
      a map-only `state_found` gate with the disk check confined to the value path.
      **Partly mitigated by M11 (D95)**: backend mode skips position math for
      non-valid bodies entirely, so the scan only rides the per-frame path for
      bodies that already have coverage (served from the map) — the remaining
      exposure is a *valid* body whose map entry was evicted.
- [ ] **Moon orbit line is not geocentric in backend mode** — the scene's orbit
      bake asks the provider for `is_geocentric`/`orbit_parent`, and the mock
      reports the Moon as Earth-centred (D46), but the backend fetches every
      window **heliocentric** (`request_window` hardcodes `CENTER=@10` — D32) and
      `orbit_line_points` for a backend body samples heliocentric states: the
      Moon's real-data orbit line is an open ~700k-unit epicycle, not the closed
      geocentric ellipse the mock shows. Fix shape: translate the Moon's line by
      Earth's position the same way the mock path does (`orbit_parent` + caller
      translation), or fetch the Moon's window geocentrically (`CENTER=399`) —
      the latter needs a `center` parameter on `request_window` (wire-shape
      change, D30-adjacent). Not blocking: the Moon's *position* is correct
      heliocentric; only the drawn orbit shape is wrong.
- [ ] **Cold-cache startup costs ~13 Horizons requests** — M11's backend-first
      startup (D93/D94) fires the startup batch (3 grouped window requests, one
      per step class) + the MB-listing warm-up (D85) + (on search) OBJ_DATA
      settles; on a warm disk cache everything is served offline (the grid-aligned
      cells, D94, are the whole point), but the *first* run on a machine pays the
      full cost (~13 requests, seconds of indeterminate progress bar). Options if
      it ever feels heavy: a "prefetch tier 0 only" startup mode, or shipping the
      current-epoch windows as a recorded fixture like `solvis-core/fixtures/`.
