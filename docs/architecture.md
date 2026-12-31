# Solvis — Architecture

Reference for the **current** system (milestones M1–M11 all complete,
2026-12-31). Design rationale and history: `docs/decisions.md` (D-numbers
cited below) and `CHANGELOG.md`; the Horizons API traps this design is built
on: `docs/horizons-api.md`; working rules and engine quirks: `AGENTS.md`.

(Reorganised out of PLAN.md §1/§4–§9 on 2026-12-30.)

## 1. Goal

A solar system visualization built with **Godot 4.8** (frontend) and a **Rust backend** (performance):

- Real trajectory data from the **NASA JPL Horizons API** (`https://ssd.jpl.nasa.gov/api/horizons.api`)
- Select any time point; run in real time or sped up
- Render planets by default; moons and spacecraft optionally
- Camera can follow any object's trajectory, or free-cam mode, at any point in time
- Option to enlarge stellar-object sizes for visibility
- Option to show labels for all objects
- Real data for trajectories **and object sizes** from Horizons

## 2. Repository layout

```
solvis/
├── backend/                        # Rust workspace
│   ├── .cargo/config.toml          # GDRUST_GODOT_API_JSON / INTERFACE_JSON env wiring
│   ├── rust-toolchain.toml         # pinned toolchain 1.98.1 (+ rustfmt/clippy + wasm target)
│   ├── godot-api/                  # vendored 4.8 extension_api.json + gdextension_interface.json
│   ├── solvis-core/                # no Godot deps, wasm-safe (fs/net feature-gated)
│   │   ├── horizons.rs             # URL builder (proper %2C/%40 encoding), retry/backoff,
│   │   │                           #   JSON envelope extraction (`extract_result`),
│   │   │                           #   MB listing request builder
│   │   ├── ephemeris.rs            # CSV state-vector parser ($$SOE/$$EOE), `StateVector`
│   │   ├── catalog.rs              # curated Sun/planets/Pluto + EMB(3)/Earth(399);
│   │   │                           #   `apply_obj_data` meta merge (never blanks)
│   │   ├── objdata.rs              # OBJ_DATA narrative parser → `BodyMeta`;
│   │   │                           #   `target_matches` id validation (no regex)
│   │   ├── mbcatalog.rs            # `COMMAND=MB` fixed-width table parser → `MbEntry`
│   │   │                           #   (header-derived column offsets; no regex)
│   │   ├── time.rs                 # JD↔calendar, TDB/UT handling, speed multipliers
│   │   ├── cache.rs                # MemoryCache (always) + DiskCache (`fs` feature);
│   │   │                           #   keyed by CacheKey, atomic JSON writes   [M3]
│   │   ├── interp.rs               # cubic-Lagrange interpolation of state samples,
│   │   │                           #   linear fallback + edge clamping   [M3]
│   │   └── model.rs                # CacheKey, EphemerisWindow, StepPolicy   [M3]
│   ├── solvis-gdext/               # thin adapter (#[derive(GodotClass)] SolvisBackend,
│   │                               #   background worker thread, PackedFloat64Array I/O)
│   └── solvis-cli/                 # `solvis-cli fetch/obj/catalog/window` — pipeline w/o Godot
├── game/                           # Godot 4.8 project (GDScript)
│   ├── project.godot
│   ├── solvis.gdextension          # entry gdext_rust_init; debug + release .so keys (D9)
│   ├── scenes/  SolarSystem3D.tscn, CameraRig.tscn   (UI panels are code-built CanvasLayer HUDs — M6/M7/M8/M10)
│   ├── scripts/  solar_system.gd, mock_ephemeris.gd, time_controller.gd,
│   │             mock_time_provider.gd, backend_time_provider.gd, ui_time_panel.gd,
│   │             camera_rig.gd, ui_camera_panel.gd, mock_ephemeris_provider.gd,
│   │             backend_ephemeris_provider.gd, ui_object_panel.gd, ui_display_panel.gd,
│   │             window_policy.gd   (M11: pure speed-tier/grid cell policy)
│   │                                                             (app code only — D59)
│   ├── tests/    m5_check.gd, m6_check.gd, m7_check.gd, m8_check.gd, m9_check.gd, m11_check.gd, render_smoke.gd
│   │                                          (headless + rendering gates)
│   ├── probes/   bg_probe.gd, light_probe.gd, anchor_probe.gd, panel_layout_probe.gd,
│   │             sphere_probe.gd                (kept one-off diagnostics)
│   ├── shaders/  sun_glow.gdshader (M10: Sun glow, unshaded spatial)
│   └── assets/   textures/  (Solar System Scope set, CC BY 4.0 + CREDITS.md)
├── docs/                           # architecture.md / decisions.md / horizons-api.md
├── CHANGELOG.md                    # milestone history + full change log
├── PLAN.md                         # future improvements (project status: complete)
├── AGENTS.md                       # working rules, engine quirks, build/verify commands
├── README.md                       # short intro + quickstart
├── LICENSE                         # MIT (matches backend/Cargo.toml license field)
├── .editorconfig                   # rs/toml/sh = 4 spaces (rustfmt), gd = tabs (Godot default)
├── .gitignore                      # backend/target, game/.godot, godot-docs untracked
├── godot-docs/                     # local Godot 4.8 docs reference (untracked; W1)
└── scripts/                        # check.sh — every verification gate in one command
```

## 3. System architecture

```
┌────────────────────────────┐  in-process calls   ┌─────────────────────────────┐
│ Godot 4.8 (GDScript)       │ ◄────────────────► │ GDExtension (libsolvis.so)    │
│ • rendering (camera-rel.)  │  gdext bindings     │  thin adapter: SolvisBackend  │
│ • time controller          │                     │  + worker thread              │
│ • camera rig, UI, labels   │                     ├─────────────────────────────┤
│ • injected ephemeris       │                     │ solvis-core (no Godot deps)  │
│   providers (mock/backend) │                     │ • Horizons client (reqwest,  │
└────────────────────────────┘                     │   retry + backoff, timeouts) │
                                                   │ • CSV / OBJ_DATA / MB parsers │
                                                   │ • catalog + radii/spin meta  │
                                                   │ • disk cache (map → disk)    │
                                                   │ • Lagrange interpolation     │
                                                   │ • JD ↔ calendar/unix time    │
                                                   └─────────────────────────────┘
```

**Division of labor** (per-frame data volume is tiny; keeps both sides simple):

- **Rust** — source of truth for data *and* math: fetches Horizons ephemeris
  (heliocentric `CENTER=@10`, `EPHEM_TYPE=VECTORS`, `CSV_FORMAT=YES`), parses
  to f64 state vectors, caches to disk (in-memory map → disk cache,
  `$HOME/.cache/solvis`), and serves **interpolated** states — cubic Lagrange
  lives in `solvis-core/src/interp.rs` and rides `state_at`/`window_snapshot`
  (D58: no GDScript interpolation). Adaptive step sizes: planets ~1 d, moons
  ~1 h, LEO spacecraft ~5–10 min **only within mission-lifetime windows**
  (ISS orbits Earth in 90 min — fetched lazily as you navigate, never decades
  coarsely). JD↔calendar↔unix conversions are static `SolvisBackend` methods
  (D57) — no worker, no cache.
- **Godot** — sim clock (Julian Date) with speed multiplier + real-time mode
  (D54/D55); requests windows and reads interpolated positions per frame
  through the injected ephemeris provider (D64/D66); renders with
  **camera-relative transforms** (body position − camera position, computed
  in f64 km, stored f32) because Godot's float32 transforms lose ~km
  precision at Pluto-range distances otherwise (D47). **1 Godot unit =
  100 000 km** (`KM_PER_UNIT`, D48 — the original sketch's 1 unit = 1 km was
  revised after the render smoke test showed sub-pixel planets).

## 4. GDExtension API (Rust → GDScript)

`SolvisBackend` (a `RefCounted`; exactly one exported symbol,
`gdext_rust_init` — D7). Two groups: synchronous catalog/time lookups (no
worker, no network, no cache) and the async ephemeris path (background
worker; completions are **polled**, never signalled — D30).

### Catalog & metadata (synchronous)

- `catalog_count() -> int` — number of bodies in the default planetary catalog
- `body_name(index) -> String` / `body_id(index) -> int` — name / Horizons id
  at `index` in id-sorted order
- `catalog() -> Array[Dictionary]` → id-sorted entries
  `{id, name, kind, parent_id, radius_km, axial_tilt_deg, spin_period_hr,
  texture_key, color}` — `color` is a nested `{r, g, b}` float dict (D37 —
  GDScript builds the `Color`), `kind` is snake_case (`star`/`planet`/`moon`/
  `dwarf_planet`/`spacecraft`/`small_body`), physical fields are `null` when
  unknown. Field names are the Rust `Body` struct names (D40). Radius/tilt/
  spin are baked from OBJ_DATA into the default catalog (D80);
  `apply_obj_data` merges without ever blanking.
- `meta(id) -> Dictionary` → one catalog entry plus `found: bool` (absent id
  → `{id, found: false}`). The scene's search & add path (D84) auto-fires
  `request_obj_data(id)` on `found: false` (D82).

### Time conversions (static — spawn no worker, touch no cache; D57)

- `SolvisBackend.date_to_jd(date) -> float` — calendar `YYYY-MM-DD` → Julian
  Date (−1.0 on parse failure)
- `SolvisBackend.jd_to_date(jd) -> String` → calendar `YYYY-MM-DD` ("" on
  failure)
- `SolvisBackend.unix_to_jd(secs) -> float` / `jd_to_unix(jd) -> float` /
  `jd_to_datetime(jd) -> String` — unix↔JD and → `YYYY-MM-DD HH:MM:SS` UT

Rust owns these (AGENTS.md §5, constraint 6) — no GDScript ports exist.

### Ephemeris (async worker — `request_*` enqueue, `poll_ready` drains)

- `request_window(ids, t0_jd, t1_jd, step) -> int` — enqueues one fetch per
  id (heliocentric, `CENTER=@10`) on the worker thread; returns the number
  enqueued. `start_time`/`stop_time` go out as calendar datetime strings —
  the live API rejects raw JD floats (D32).
- `request_obj_data(id) -> int` — M10 (D82): enqueue an OBJ_DATA
  physical-properties fetch (radius / axial tilt / spin period) for one id.
  Returns 1, or 0 when refused (the Earth–Moon barycenter id 3 — D70).
- `mb_catalog() -> Array` — D85: the full `COMMAND=MB` major-bodies listing
  from the **disk cache** (synchronous, network-free; empty when the listing
  was never cached) — `[{id, name, designation, aliases}, ...]`, the
  D70 reference points (SSB id 0, EMB id 3) filtered out. The object panel's
  search-as-you-type warms this listing on a miss query.
- `request_mb_catalog() -> int` — D85: enqueue one MB-listing job. The
  worker checks the disk cache first (a previous session's listing serves
  offline), else fetches `COMMAND=MB` once and persists it under the fixed
  cache file name (`$HOME/.cache/solvis/mb_catalog.json` — the listing is
  near-static, so no TTL).
- `poll_ready() -> Array[Dictionary]` — drains finished jobs into dicts,
  **main thread only, call every frame**. Each event carries a `kind`
  (D82):
  - `"window"` → `{id, kind, ok, message, source}` — `ok=false` carries a
    human-readable `message`; `source` (D76) says where a ready window came
    from: `"map"` (covering-window dedupe hit), `"disk"` (offline cache
    serve), `"fetch"` (live), `""` on failures.
  - `"objdata"` (success) → additionally carries `name` / `radius_km` /
    `axial_tilt_deg` / `spin_period_hr` (nil where Horizons reported
    nothing), `source` always `"fetch"` (OBJ_DATA answers are never cached).
    A **failed** OBJ_DATA arrives as `kind: "window"` — GDScript
    disambiguates by which pending list the id sits in.
  - `"mb"` (D85) → `{id: -1, kind, ok, message, source, entries}` — the
    listing outcome; `entries` is the D70-filtered array `mb_catalog()`
    returns (empty on failure). The `id` is a sentinel (the job has no body
    id) — GDScript routes these events by `kind`, never by the id.
- `window_snapshot(id) -> Dictionary` → `{id, found, count, times, states,
  start_jd, stop_jd}` — `times` = one JD per sample, `states` = 6 consecutive
  floats per sample `[x_km, y_km, z_km, vx_km_s, vy_km_s, vz_km_s]` (both
  `PackedFloat64Array`); falls back to the disk cache when the in-memory map
  has no window for `id`.
- `state_at(id, jd) -> Dictionary` → **singular, per-id** interpolated state
  `{id, jd, found, x, y, z, vx, vy, vz}` (km, km·s⁻¹) or
  `{id, jd, found: false, message}` — served from the shared window map
  (disk fallback) via cubic-Lagrange interpolation (D35/D58 — **not** a fresh
  `TLIST` spot-query). **Range-honest (D95)**: interpolation is gated on the
  window's *sampled* range (`state_at_within`) — outside it the answer is
  `found: false`, never an edge-clamped fabrication; the scene hides such
  bodies (no mock fallback in backend mode), so the two `found` verdicts can
  never disagree (the policy's `covers()` mirrors `contains` exactly).

### Failure handling

Transient failures (transport errors, 429/5xx) retry with exponential backoff
honouring `Retry-After`, clamped so the single serial worker can never wedge
(D75 — bare status codes arrive as `EphemerisError::HttpStatus`); a hung
endpoint times out (connect 15 s / whole request 60 s, D75). Offline mode
serves the disk cache, reported as `source: "disk"` (D76). The worker is one
`std::thread` with its own tokio current-thread runtime (D30) — no Godot API
touches it off the main thread.

## 5. Godot-side design

- **Ephemeris providers (D64/D93, rescoped D49)** — the scene talks **only**
  to an injected provider (`_init(provider = null)`): zero
  `Mock.*`/`SolvisBackend` references in scene code.
  `mock_ephemeris_provider.gd` (analytic Kepler orbits, J2000 elements —
  deterministic, offline) and `backend_ephemeris_provider.gd` (the session,
  implementing the full provider interface plus the session ops) share the
  interface: `catalog_ids`/`catalog_view`/`state_at(id,
  jd)`/`window(id)` snapshots, orbit geometry, layer + metadata. Backend
  wire dicts are normalised **by the provider**, so scene indexing is
  source-agnostic. **Real-data-first (D93)**: `_resolve_provider()` picks
  injected provider first (the harness seam — `set_provider`), else the
  backend when the extension is registered (runtime-`load()` behind the
  `ClassDB.class_exists` guard — D57's load discipline verbatim; D65's
  "never auto-selected" holds for the harness/offline path only), else mock
  plus the status note *"Backend unavailable — showing simulated data"*. In
  backend mode the session IS the scene provider, and the default body set
  is scene-owned: `DEFAULT_BODY_IDS` = 12 bodies (planetary + Moon +
  Voyager 1, the latter via `EXTERNAL_LAYERS` + the D85 MB-listing rename).
- **Window policy (D94)** — `window_policy.gd` (pure statics): playback
  speed picks a tier (14 d / 60 d / 365 d spans), a 2000-sample cap coarsens
  one step-ladder rung, and cell bounds snap to a fixed grid
  (`k = floor((jd + pad)/span)`, `PAD_FRACTION = 0.125`) — identical (jd,
  speed, class) always yields identical bounds, so the worker's dedupe (D33)
  and the disk cache bound Horizons requests. Triggers: startup batch
  (grouped per step class), scrub jump ≥ span/32, speed change
  (`time_controller.speed_changed`), a 250 ms revalidation tick, and
  storm-guarded failure retries.
- **Validity gating (D95)** — per-body `data_state` ∈ {pending, stale,
  failed, valid}: in backend mode a non-valid body is **hidden** (no
  position math, no fallback — a missing window shows a missing body) and
  carries ⚠ in the object panel's scene list. Rust mirrors the verdict:
  `state_at` answers `found: false` outside a cached window's sampled range
  (no edge-clamped fabrication), and `window_policy.covers()` matches
  `EphemerisWindow::contains` exactly.
- **Precision (D47/D48)** — world positions computed in f64 kilometres;
  rendering via a **camera-relative anchor**: `UniverseRoot` tracks the
  camera, body local position = P_body − P_cam (f64 → f32), so float32
  transforms stay accurate near the camera even at Pluto-range distances.
  **1 Godot unit = 100 000 km** (`KM_PER_UNIT`); body radii = real km ÷
  KM_PER_UNIT × the size factor — the display slider's value IS the total
  factor (`1×` = true real-world size, default `50×` = `SIZE_EXAGGERATION`,
  D90) — clamped between a factor-scaled visibility floor (`MIN_RADIUS_UNITS`
  at 50×, 0.01 u at 1×) and `MAX_RADIUS_UNITS` (100) so small bodies stay
  visible and the Sun never dwarfs the inner orbits (D48/D83/D90).
- **Time (D54/D55/D57, D90)** — JD-based sim clock (`time_controller.gd`);
  the controller itself opens **paused at J2000 (noon)** (the harnesses pin
  that), but the **scene adopts the wall clock at startup** — `jump_to_now()`
  after the `time_changed` wiring and before the HUD is built, so the date
  readout opens on *today* (still paused, window-clamped per D2) — and emits
  `time_changed(jd)` only when the instant actually changes; injectable time
  provider — the Rust static conversions when the extension is registered,
  else the engine-UTC `Time` API mock.
  Speed ladder 1× … 10⁷× (8 presets); real-time mode tracks the wall clock
  as UTC ≈ TDB (ΔT ≈ 70 s ≪ sample-grid resolution — D54; the `VEC_DELTA_T`
  correction is deferred — see PLAN.md). Window clamped to 1960–2035 (D2).
- **Cameras (D60–D63, D68–D72)** — `CameraRig.tscn` owns both cameras.
  Follow mode springs toward `body + view_dir·distance` (critically damped,
  ω = 8 rad/s, stepable for deterministic harnesses); animated focus
  transitions are smoothstep over 0.8 s, then the spring takes over. Both
  cameras work in the **ecliptic frame** (the scene X–Y plane is the
  "floor"; up = scene +Z, `ECLIPTIC_UP`) — follow views hold a constant
  **35° elevation** over the ecliptic; the free camera is a full-3D **flight
  camera** (WASD flies along the view direction, mouse look with ±89° pitch
  clamp, ESC releases mouse capture; both cameras' far plane is 300 000 u —
  D90 resized it from 200 000 because the wall-clock opening epoch puts the
  outermost mock body, Voyager's linear drift, at ~147k u heliocentric at
  the 1960 window edge). `focus_body(id)` lands the camera
  **outside** the body at `max(radius × 4, 20 u)` (D69). Orbit meshes are
  baked camera-relative once and **translated** (not re-sampled) on camera
  moves (D62).
- **Bodies (D46/D79/D80/D81)** — textured spheres: Solar System Scope maps
  (10 × 2048×1024, CC BY 4.0, `game/assets/textures/` + `CREDITS.md`) keyed
  by `texture_key`, palette-colour fallback for bodies without a map
  (Pluto, spacecraft — D79). Orientation = catalog-baked axial tilt + spin
  composed as `spin ∘ align` bases with an f32-safe `fposmod` fold (D80);
  negative spin = retrograde. The Sun renders an unshaded glow ShaderMaterial
  (emissive core + fresnel rim, `game/shaders/sun_glow.gdshader`, D81) —
  this build lights nothing under any `OmniLight3D` configuration (AGENTS.md
  §4, D52), so planets render their palette albedo UNSHADED and `SunLight`
  stays a semantic anchor. Orbit lines: `ImmediateMesh`
  `PRIMITIVE_LINE_STRIP`, 257 vertices, closed — planets heliocentric, the
  Moon **geocentric** (Earth-centred ellipse translated by Earth's current
  position — D46); re-baked at native cadence when a mission window settles
  (D82).
- **Labels (D71/D73/D80, D91)** — billboarded `Label3D`s that **scale with the
  body** (`pixel_size = max(0.02, r × 0.008)` at font size 32), placed along
  the **active camera's screen-up** at `r + max(standoff, text height)`,
  `no_depth_test` on; reparented to the universe root so a body's spin basis
  never rotates them. Re-placed on every camera move **and every mouse look**:
  the rig's `camera_rotated` signal covers pure rotations, which `camera_moved`
  (position-gated, D55) never fires for.
- **UI (D56/D67/D78/D83/D96)** — four code-built `CanvasLayer` HUDs, one per
  screen corner, **anchored** (not positioned) so they track window resizes,
  with autowrapped status text that re-pins its bottom edge: **time**
  top-left (date readout, play/pause, speed presets, realtime toggle, date
  picker + Now, timeline slider), **camera** bottom-left (free-camera toggle,
  log distance slider, target readout), **object** bottom-right (**scene
  object list** — layer checkboxes filter the roster, click focuses,
  Remove drops a body, ⚠ marks bodies whose data doesn't cover the current
  instant; search & add unchanged — live name/id filter + Horizons-lookup
  fallback for bare IDs, D84; a miss query opts in to the backend and warms
  the full Horizons MB listing — disk-cached, alias-widened matching,
  D85/D86; indeterminate progress bar — D77), **display** top-right
  (size factor 1×–200×, default 50× — D90; label/orbit toggles AND-composed
  with layer state — D83).
- **Catalog scope (D70)** — 12 mock bodies / 11 backend catalog bodies: the
  Earth–Moon barycenter (id 3) is a reference point, not a body, and is
  excluded from every selectable catalog and from search & add. The D85
  full MB listing carries both reference-point rows (SSB id 0, EMB id 3)
  but applies the same exclusion Rust-side — the surfaces never see them.

## 6. Verification

The full gate set and run commands live in **`AGENTS.md` §6** (build →
clippy → test → wasm → editor import → `m5`–`m11` headless harnesses → visual
gate; one command: `./scripts/check.sh`). What this section adds is *why*
the visual gate exists.

Headless runs (`--headless`, used by the `m*_check.gd` harnesses) select
Godot's **dummy** rendering driver: the scene graph and the math are
exercised, but **no pixels are ever rasterized**. That catches structural/
logic regressions but is blind to the visual ones — materials that wash out,
lighting that leaves planets black, orbit lines that never draw, `Label3D`
billboards that don't face the camera, camera framing that clips everything,
or a renderer that silently falls back to dummy.

**This machine can render for real with no GPU and no display server.**
`xorg-server-xvfb` provides a virtual X display, and Mesa's **llvmpipe**
software rasterizer (from `mesa`/`libgl`) drives Godot's `opengl3` backend
(OpenGL 4.6 core). `game/tests/render_smoke.gd` loads `SolarSystem3D.tscn`,
lets the renderer draw, and captures the viewport to PNGs in
`/tmp/opencode/solvis-render/`: a default inner-system view, an Earth
close-up (planets, billboarded labels and the Moon's geocentric orbit line
resolvable at readable size) and an Earth follow view (proves the rig glides
the camera in and parks it looking at the body). Exit 0 = all frames
rasterized.

"Looks right" is a human judgement, so automated pixel assertions are
deliberately light. The gate earned its keep on the first run: it surfaced
three visual defects the headless suite could not see — planets rendering
**black** (this build's shaded materials receive zero light contribution
under *every* `OmniLight3D` configuration — AGENTS.md §4, D52), the viewport
clearing to **grey** instead of black (this build's `background_mode` enum
ordering differs from upstream), and planets **sub-pixel** at the default
framing (`SIZE_EXAGGERATION` 20 → 50 + `MAX_RADIUS_UNITS` cap + camera
reframe — D48/D52). Full history: `CHANGELOG.md`.
## 7. Risks & mitigations

| Risk | Mitigation |
|------|-----------|
| API rate limits / outages | Aggressive caching, serialized requests + backoff, recorded fixtures, offline mode; grid-aligned fetch cells (D94) make revisits byte-identical requests, so the disk cache serves them with zero network |
| Horizons ID quirks (Moon=301 not 400; bare numbers ambiguous) | Catalog-driven IDs; always validate `Target body name` in responses |
| `CENTER` syntax traps (`10`=Caussols site, need `@10`) | Encapsulated in one query-builder; covered by tests |
| Time-window param drift (`END_TIME`→`STOP_TIME`) | Encapsulated in `horizons.rs`; documented (`docs/horizons-api.md` #6); covered by tests |
| CSV layout drift (expanded→compact 11-col) | Parser reads fixed cols 2..=7 with a lenient JD guard; fixture pinned to live format |
| gdext API churn | Pin crate versions (godot 0.5.6); follow official godot-rust template |
| `double-precision` Variant-layout panic | **Never enable** (D5); enforced by not listing the feature in any Cargo.toml |
| float32 precision at AU scale | Camera-relative rendering + f64 math |
| LEO spacecraft data volume | Mission-window lazy refinement |
| **Web export**: GDExtension native code can't run in a browser | Core crate is wasm-safe by design (feature-gated fs/net); future path = Godot's experimental WASM-GDExtension or a remote core; CORS policy of `ssd.jpl.nasa.gov` unverified — flagged, not blocking |
| Texture licensing | **Closed 2026-12-30** (D79): Solar System Scope set, CC BY 4.0, attributed in `game/assets/textures/CREDITS.md`; bodies without a map in the set fall back to procedural palette colours |

