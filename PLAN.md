# Solvis — Solar System Visualization Plan

> **Status file** — tracks decisions, changes, and milestone completion for the Solvis project.
> Working directory: `/data/code/Games/solvis`.
>
> **Provenance**: copied from `~/.opencode/plan/solvis-plan.md` (the Plan-mode source, kept
> read-only). All status/changelog updates are maintained **here**, never in the original.
>
> **Working rules (W1–W3) & engine quirks**: maintained in **`AGENTS.md`** (moved out of
> this file on 2026-12-29, repo-hygiene pass) — Godot API questions are answered from the
> local `godot-docs/` clone (branch **4.8**) + the vendored `backend/godot-api/` dumps,
> never from memory of upstream/older versions. Runtime behaviour outranks both when
> they disagree (probe it, record it).

---

## 1. Goal

A solar system visualization built with **Godot 4.8** (frontend) and a **Rust backend** (performance):

- Real trajectory data from the **NASA JPL Horizons API** (`https://ssd.jpl.nasa.gov/api/horizons.api`)
- Select any time point; run in real time or sped up
- Render planets by default; moons and spacecraft optionally
- Camera can follow any object's trajectory, or free-cam mode, at any point in time
- Option to enlarge stellar-object sizes for visibility
- Option to show labels for all objects
- Real data for trajectories **and object sizes** from Horizons

## 2. Locked-in decisions (2026-12-28)

> **Repo-hygiene note (2026-12-29):** the five "Godot 4.8 script quirks" rows and the
> W1–W3 working instructions formerly in §2 are now maintained in **`AGENTS.md`**
> (§3 rules, §4 quirk catalogue). Decision rows below may reference quirks by context;
> the catalogue itself is not duplicated here.

| # | Decision | Choice |
|---|----------|--------|
| D1 | Backend integration | **GDExtension** (`godot-rust`) as primary; `solvis-core` logic crate + thin adapter; CLI harness reusing core for debugging |
| D2 | Time range | **1960–2035** default; lazy-fetch beyond with "predicted data" warnings |
| D3 | Appearance | **NASA/SVS-style textures** + real axial tilts/rotation periods (from `OBJ_DATA`); sun glow shader |
| D4 | Platforms | **Linux only** for now; core crate kept WASM-safe for future porting (incl. Web — see Risks) |

### Implementation decisions (added during M1)

| # | Decision | Choice |
|---|----------|--------|
| D5 | godot-rust pin | Crate `godot` **0.5.6**, edition 2024, rust ≥1.94 (have 1.98.1). **NEVER enable `double-precision`** — the Godot 4.8 Arch binary is single-precision; enabling it causes a fatal Variant-layout self-check panic. |
| D6 | GDExtension API targeting | `api-custom-json` feature + `GDRUST_GODOT_API_JSON` → 4.8 `extension_api.json`, `GDRUST_GODOT_INTERFACE_JSON` → 4.8 `gdextension_interface.json`. Wired via `backend/.cargo/config.toml` `[env]` (`relative = true`). Vendored dumps in `backend/godot-api/`. |
| D7 | Class registration | Exactly ONE exported symbol (`gdext_rust_init`); classes register via `classdb_register_extension_class2` inside init (godot-rust default). |
| D8 | Constructor strategy | `#[class(init)]` builds fields via `Default::default()`, which would yield an empty catalog. `SolvisBackend` instead uses `#[init(val = Catalog::default_planetary())]` on the `catalog` field; the id-sorted view is computed on demand in `body_name`/`body_id`. |
| D9 | `.gdextension` load recipe | `res://`-relative library paths + both `linux.debug.x86_64` and `linux.release.x86_64` keys. Projects need a headless editor import pass (`godot --headless --editor --path … --quit`) before a headless run registers the extension. |

### Implementation decisions (added during M4)

| # | Decision | Choice |
|---|----------|--------|
| D30 | Worker threading model | One `std::thread` with its own tokio **current-thread** runtime + a single `HorizonsClient` + `Arc<DiskCache>`; results handed back through `Arc<Mutex<VecDeque<JobEvent>>>` drained by the main thread (`poll_ready()`). **No cross-thread signal emission** (`Gd<T>` is `!Send`; `task::spawn`/`spawn_local` panic off the main thread) — completion is polled, not signalled. Worker threads touch no Godot API. |
| D32 | Time params on the wire | Live Horizons silently rejects raw JD floats in `start_time`/`stop_time`; convert to calendar `YYYY-MM-DD HH:MM:SS` via `JulianDate::to_calendar_dt()` (round-to-nearest-second). |
| D33/D38 | Window store | Shared in-memory `Arc<Mutex<HashMap<i64, EphemerisWindow>>>` (id → latest window) + `Arc<DiskCache>` (not `Clone`). Worker checks the map at job start (covering-window dedupe); in-flight dupes fall out of single-threaded processing. `state_at`/`window_snapshot` fall back to `DiskCache::load_latest_for_id`. |
| D34 | `meta(id)` semantics | **Synchronous catalog-field lookup** (default catalog already carries OBJ_DATA-derived fields); async OBJ_DATA re-fetch deferred — *re-scoped M9 → M10 on 2026-12-29* (M9 shipped robustness instead; `BodyMeta` lacks kind/color, so a re-fetch into add-by-ID would need invented defaults — M10's texture pass is the natural consumer). **Resolved in M10 (D82)**: `Job::ObjData` + `poll_ready` `kind` discriminator; kind/colour use the agreed defaults (provider-decided layer, palette colour, "ID %d" name fallback). |
| D35 | `state_at` shape | **Singular, per-id** sync lookup interpolated from cached windows (`EphemerisWindow::state_at`, cubic Lagrange) — supersedes the §6 sketch's plural `state_at(ids, jd)` TLIST spot-query. |
| D36 | Cache dir | `$HOME/.cache/solvis` via `std::env::var_os("HOME")` (no new deps; cwd-relative fallback if HOME unset). |
| D37 | `color` representation | Nested `{r,g,b}` float dict (not a Godot `Color`) — avoids container-conversion pitfalls; GDScript builds `Color` from it. |
| D40 | Catalog field names | Use **Rust `Body` struct field names** (`axial_tilt_deg`, `spin_period_hr`, …), not the earlier sketch's `axis_tilt`/`spin_period_h`. |
| D45 | `#[func]` param conversion | Uses `EngineFromGodot` (blanket over `FromGodot`), **not** `AsArg`. `AsArg` is only for *consuming* values into Godot containers at the call site (`dict.set`/`array.push` — containers by reference, scalars by value). |

### Implementation decisions (added during M5)

| # | Decision | Choice |
|---|----------|--------|
| D46 | Orbit-line geometry | **`ImmediateMesh` `PRIMITIVE_LINE_STRIP`**, 257 vertices, closed (first == last). **Planets**: heliocentric ellipse. **Moon**: the *geocentric* ellipse translated by Earth's **current** position — a heliocentric lunar path over one lunar month is an open ~700-unit epicycle (Earth advances 27.3/365 of its own orbit), so it neither closes nor reads as an orbit. Rebuilt **in place** via `clear_surfaces()` on camera moves (re-adding surfaces would append a second one); geocentric lines also rebuild on `set_time_jd` (the parent moves), heliocentric ones do not (same ellipse at every instant). |
| D47 | Camera-relative rendering | `UniverseRoot` (Node3D) tracks the camera position; body-node local position = (P_body − P_cam) computed in **f64 km** then stored **f32** — magnitudes stay small so float32 keeps full precision where it matters (the §9 float32-at-AU-scale mitigation). Orbit vertices are camera-relative too. `focus_body(id)` collapses the followed body's local position to ~0. |
| D48 | Scale & exaggeration | `KM_PER_UNIT = 1e5` (1 unit = 100 000 km), `SIZE_EXAGGERATION = 20`, `MIN_RADIUS_UNITS = 0.5` (keeps spacecraft/tiny moons visible), `ORBIT_SAMPLES = 256`. *(Revised 2026-12-29 after the render smoke test showed sub-pixel planets — see D52/§8: `SIZE_EXAGGERATION` 20 → **50**, plus new **`MAX_RADIUS_UNITS = 100`** cap so the Sun (348 units unclamped at EXAG 50) doesn't dwarf Mercury's orbit. The ceiling on raising EXAG further is the Earth–Moon visual: Earth's rendered radius (3.19 u at EXAG 50) must stay inside the Moon's geocentric orbit-line ring (~3.63 u) — `m5_check.gd` now pins this with a dedicated check.)* |
| D49 | Mock-first verification | M5 renders from `mock_ephemeris.gd` (analytic Kepler orbits, J2000 elements) whose public shapes **mirror the Rust backend** — `state_at`/`window`/orbit samplers use the same `window_snapshot` layout (`times` + flat 6-float-per-sample `states`, `PackedFloat64Array`) and colours mirror `color_for()` (D3) — so a later milestone swaps in live `SolvisBackend` windows without touching the scene. |
| D50 | Body/label/light primitives | Bodies: `SphereMesh` + `StandardMaterial3D` (Sun UNSHADED + emissive). Labels: `Label3D` billboarded (`billboard = 1`). Sun light: `OmniLight3D` with `light_energy` (NOT `energy`), `omni_range = 0.0` (unbounded), `omni_attenuation = 0.0`. *(The render smoke test showed this light contributes **nothing** to shaded materials in this build — probe-verified, see D52 — so planets render their palette albedo **UNSHADED** instead; `SunLight` is kept as the semantic "the Sun emits light" anchor and stays asserted by `m5_check.gd`.)* |
| D51 | Visual verification harness | Headless runs (`m5_check.gd`) use Godot's **dummy** rendering driver — they exercise structure/math but **never rasterize a pixel**, so they are blind to visual bugs. `game/tests/render_smoke.gd` closes that gap: under `xorg-server-xvfb` + Mesa **llvmpipe** (software GL — no GPU and no display server required) it drives Godot's real `opengl3` backend to render `SolarSystem3D.tscn`, then captures the viewport to PNGs (a default inner-system view **and** an Earth close-up where planets/labels/the Moon's geocentric orbit are resolvable). Full write-up + run command in §8 "Rendering smoke test". |
| D52 | M5 visual-defect fixes (2026-12-29) | The smoke test's three defects were diagnosed with two one-off probes kept in `game/scripts/` for re-verification on a real GPU (`light_probe.gd`, `bg_probe.gd`), then fixed in `solar_system.gd`: **(1) black planets** — shaded materials receive **zero light contribution** under *every* `OmniLight3D` configuration in this build (energy 2–50, range 0/100/5000, attenuation 0/1, sphere distance 50–1000 units — all render identically black), while UNSHADED and emission render fine; planets therefore set `shading_mode = UNSHADED` and show their palette albedo directly (if a future build lights shaded materials, dropping that line restores per-pixel shading). **(2) grey background** — the default viewport clear is grey (rgb 0.302) and this build's `Environment.background_mode` enum is ordered **differently from upstream**: `BG_COLOR` is **1** here and `BG_CLEAR_COLOR(0)` ignores `background_color`; a `WorldEnvironment` with mode 1 + black color gives true space black. **(3) sub-pixel planets** — `SIZE_EXAGGERATION` 20 → 50 + new `MAX_RADIUS_UNITS = 100` cap (D48 revision), and the default camera reframed `(0, 900, 1600)` → `(0, 600, 1290)` so the Sun's 100-unit disc sits fully inside the 60° FOV (previously clipped at the bottom edge). `m5_check.gd` now **46/46** (radius checks follow the constants + new Earth-inside-Moon-ring guard); both smoke frames verified by eye. |

### Implementation decisions (added during M6)

| # | Decision | Choice |
|---|----------|--------|
| D53 | Time model in GDScript | `game/scripts/time_model.gd` is a 1:1 port of `backend/solvis-core/src/time.rs` (Hinnant civil-date algorithms, `JD_UNIX_EPOCH`/`SECS_PER_DAY`/`J2000`, `to_calendar_dt` nearest-second rounding with an Euclidean day/time split) so the time system runs **backend-free** — extending D49's mock-first stance (no worker thread or disk-cache side effects just to convert dates). Rust stays the source of truth: `m6_check.gd` cross-checks the port against the live `SolvisBackend.jd_from_date`/`jd_to_date` over named dates plus a window sweep (skipped gracefully when the extension is not registered in the process). *(Superseded 2026-12-29 by D57 — the GDScript port was deleted; Rust owns the conversions via static methods, and the mock provider borrows the engine's UTC `Time` API (a different owner, not an algorithm copy).)* |
| D54 | ΔT in real-time mode | Real-time mode tracks the system wall clock via `Time.get_unix_time_from_system()` (always UTC) and treats **UTC ≈ TDB**: ΔT ≈ 70 s at the current epoch → ~0.008° of Earth's orbital position error, orders of magnitude below the 1-day planet / 1-hour Moon sample-grid resolution (positional error « rendering precision). A `VEC_DELTA_T` correction is deferred until a use case demands sub-minute precision. Closes the §11 open item. |
| D55 | Clock/scene wiring | `game/scripts/time_controller.gd` (Node) owns the sim instant `_jd` (f64 JD, single source of truth) and emits `time_changed(jd)`; `SolarSystem3D._ready()` wires that signal straight into `set_time_jd()`, so the scene never learns how the instant was produced (scrub / speed / wall clock). Opens **paused at J2000** (deterministic for the harnesses + smoke test); emits **only when the instant actually changes** (a paused clock is silent → frame-stable scenes); advances `_jd += speed·delta/86400`; clamps to the D2 window [1960-01-01, 2035-01-01]; speed ladder 1×…10⁷× (8 presets, §7); `sync_jd()` adopts silently (no feedback loop) for direct writes. |
| D56 | Time UI panel | `game/scripts/ui_time_panel.gd` — a `CanvasLayer` HUD (layer 1, drawn above the 3D scene): date readout (`YYYY-MM-DD HH:MM:SS UT`), Play/Pause toggle, speed `OptionButton` (1×…10⁷×; `item_selected` carries the **index** in 4.8), Realtime toggle (disables speed/pause while engaged), date picker (`LineEdit` + Go + Enter-submit; **Now** one-shot wall-clock jump), and a day-granular `HSlider` timeline across the D2 window. The UI adds Gregorian month/day **range validation** on top of the backend-parity parse (time.rs itself does not validate ranges). Slider↔clock sync uses `set_value_no_signal()`: `Range.value_changed` **also fires on programmatic sets** in this build (4.8-docs-verified), so a plain `value =` would re-enter the drag handler and fight the clock. |

### Implementation decisions (added during the post-M6 restructure, 2026-12-29)

| # | Decision | Choice |
|---|----------|--------|
| D57 | Rust owns the time model | Every calendar/unix conversion lives in `solvis-core/src/time.rs` and is exposed as **static** `#[func]`s on `SolvisBackend` — `date_to_jd`, `jd_to_date`, `unix_to_jd`, `jd_to_unix`, `jd_to_datetime` (replacing the M1 instance `jd_from_date`/`jd_to_date`; static methods spawn **no Horizons worker and touch no disk cache**). `time_model.gd` (the GDScript port) is **deleted**; `time_controller.gd` takes an **injectable time provider** (`_init(provider = null)`): `backend_time_provider.gd` when `ClassDB.class_exists("SolvisBackend")` — **runtime-`load()`ed only when the class is registered** (its bare `SolvisBackend` global does not resolve otherwise) and **never instantiated** — else `mock_time_provider.gd`, which borrows the engine's UTC `Time` API (W3-probe-verified UTC semantics) — a **different owner**, not an algorithm copy, so D49's mock-first stance holds without duplicating the Rust civil-date code. Neither provider has a `class_name` (internal, reached via preload/load; the headless global-class cache is empty anyway). The controller keeps only **policy** constants (`J2000 = 2451545.0` — **noon**, matching `mock_ephemeris.J2000`; midnight would break the M6 harness), `SECS_PER_DAY`, `WINDOW_START`/`WINDOW_END`, `SPEED_PRESETS`, and exposes `date_to_jd`/`format_datetime` passthroughs that `ui_time_panel.gd` drives through its `controller` ref. |
| D58 | Rust owns interpolation | `interp.gd` (cubic-Lagrange GDScript port) had **zero runtime consumers** — the scene receives interpolated states from `state_at`/`window_snapshot` (Rust). Deleted; `solvis-core/src/interp.rs` + `cargo test` own the algorithm (its four tests — cubic exactness, ≪linear, edge clamping, small grids — are the same ones m5 group (a) mirrored). `m5_check.gd` drops that coverage: **46 → 32**. |
| D59 | Directory split | `game/scripts/` = **app code only** (`solar_system.gd`, `mock_ephemeris.gd`, `time_controller.gd`, `mock_time_provider.gd`, `backend_time_provider.gd`, `ui_time_panel.gd`); `game/tests/` = the gates (`m5_check.gd`, `m6_check.gd`, `render_smoke.gd`); `game/probes/` = kept diagnostics (`bg_probe.gd`, `light_probe.gd`). `main.gd` + `Main.tscn` **deleted** (user decision): their backend-load/worker-fetch coverage is subsumed by m6 group (b) + the CLI. All `preload`/`load` refs use absolute `res://scripts/…` paths into the app code, so the moves needed only docstring updates + an editor import pass (D9). |

### Implementation decisions (added during M7, 2026-12-29)

| # | Decision | Choice |
|---|----------|--------|
| D60 | CameraRig topology & scene coupling | Both cameras live under `game/scenes/CameraRig.tscn` (Node3D `CameraRig` + follow `Camera` + `FreeCamera`; both `Camera3D`, fov 60 / near 0.05 / far 200 000 — §5's CameraRig.tscn honored). Coupling is one-way in each direction: **rig → scene** is the `camera_moved(pos)` signal, fired only when the active camera's position *actually* changed (≥ 1e-6 — a parked camera stays silent, D55 frame-stability discipline); **scene → rig** is `bind_body_provider(Callable)` injecting an `(id) -> Vector3` render-units lookup (`SolarSystem3D` passes `Callable(self, "_state_units")`; `m7_check.gd` binds a fake). The rig pulls fresh positions every frame, so it never learns about ephemeris/time. The scene exposes `active_camera()` — harnesses and the scene itself go through it instead of `get_node("Camera")`. |
| D61 | Follow spring & focus transitions | Follow mode springs the camera toward `body + view_dir·distance` — **critically damped, ω = 8 rad/s**, semi-implicit Euler (stable for dt ≤ 2/ω; `_process` clamps dt to 1/30 s so frame hitches cannot destabilise it). The spring and the transition are **stepable** (`step_follow(dt)` / `step_transition(dt)`), keeping the harness deterministic (explicit ticks, no wall-clock dependence). Animated focus transitions: **smoothstep over 0.8 s** from the launch viewpoint toward the (moving) target, then the spring takes over on landing. Gate-compat: `focus_body(id)` stays **instant snap** with the camera exactly on the body (m5 invariants #5/#7: distance 0, gap < 1e-3) *(superseded by D69 — focus now lands at a size-appropriate standoff outside the body)* — animated transitions are a separate rig-level API `follow_body(id, distance, animated)`, not `focus_body` itself. `set_mode` / `follow_body` / `snap_camera_to` all force follow mode first (the viewport renders the follow camera). Distance slider: log10 0→4 maps to 1→10 000 u; the rig clamps to `[0, MAX_FOLLOW_DISTANCE]` as defence in depth; distance 0 = the "riding body" state. `DEFAULT_VIEW_DIR` (the body→camera direction at distance 0) is a **pre-normalized literal** — `.normalized()` is not a constant expression in this build (parse error, probe-verified). |
| D62 | Orbit lines translate, not re-sample | Camera-relative orbit meshes (D47) are baked **once** relative to the camera and then **translated by −Δ** on camera moves — not re-sampled, because the spring moves the camera *every frame* and a per-move re-bake would be O(samples) per frame. Geocentric lines still re-bake only on `set_time_jd` (the parent moves; the node offset resets). Residual error is the same f32-truncation class D47 already bounds (decorative, acceptable). m5 check #6 (orbit mesh 1 surface / 257 verts after a camera move) still holds under the translate path. |
| D63 | Free-camera controls | The FreeCamera **inherits the previous camera's position and orientation** on switch (yaw/pitch from `basis.get_euler()` YXZ decomposition — no view jump when modes flip; *(extraction mechanics superseded by D68 — ecliptic-frame `fwd`/`yaw`/`pitch` decomposition)*); ESC hands control back to follow mode (the release hatch for mouse capture; the follow camera resumes from wherever free-roam left it and re-derives its view direction). Movement: WASD polled in `_process` at 60 u/s (Shift ×10 → 600 u/s crosses an AU in ~10 s), local-space input rotated by the camera basis. Mouse look: 0.0025 rad/px yaw/pitch, **pitch clamped to ±89°** (a look_at-style gimbal guard mirroring `look_at`'s parallel-to-up failure). Mouse-look events are gated on `Input.mouse_mode == MOUSE_MODE_CAPTURED` — the headless mouse_mode setter is a **no-op** (probe-verified), so the harness asserts only that un-captured motion does not rotate, never the capture state itself. |

### Implementation decisions (added during M8, 2026-12-29)

| # | Decision | Choice |
|---|----------|--------|
| D64 | Ephemeris provider interface (§11 open item, formalised) | `SolarSystem3D` now talks **only** to an injected provider (`_init(provider = null)`, mock default per D49) — zero `Mock.*`/`SolvisBackend` references remain in scene code. Interface: `catalog_ids()`/`catalog_view()`/`state_at(id, jd) -> PackedFloat64Array[6]`/`window(id)` → snapshot dict `{found, count, times, states, start_jd, stop_jd}` / orbit geometry (`has_orbit_line`, `is_geocentric`, `orbit_parent`, `orbit_line_points(id, n)`) / layer + metadata (`layer_of`, `body_name`, `color`, `is_star`, `radius_km`, `has`). Two same-shape implementations: `mock_ephemeris_provider.gd` (wraps the Mock statics + holds ONE Mock instance for the lazy instance-method `window(id)` cache; unknown ids → zeros/empty, never crash) and `backend_ephemeris_provider.gd` (opt-in). Backend wire dicts are normalised **by the provider** — `state_at` dict → `PackedFloat64Array[6]`, `Option<f64>` nil via a `float_or_zero` static helper (D39) — so scene `st[0..5]` indexing is source-agnostic. The `_static_states` idea was dropped as dead weight: the position chain is backend provider (if a session exists and `has(id)`) → scene provider. |
| D65 | Backend provider is NEVER auto-selected, never preloaded (**deliberate deviation from the post-M6 restructure's auto-select stance**) | `SolvisBackend.new()` spawns the Horizons worker eagerly (`#[init]`), so the backend path can never be a default; the scene builds synchronously on mock and D49's mock-first stance holds **even when the extension is registered**. The backend session is materialised **only** on user opt-in — the panel's add-by-ID path calls `scene.ensure_backend_provider()` — under D57's load discipline: runtime `load()` behind a `ClassDB.class_exists("SolvisBackend")` guard, and no bare `SolvisBackend` identifier in any script that must parse without the extension (the m6/m8 harness pattern). |
| D66 | Mission-window lazy fetching, poll-to-settle | `request_mission_window(id, t0, t1, step)` enqueues on the backend worker and tracks `_pending_fetches`; `_process()` drains `poll_ready()` **every frame, main-thread only** (D30 — the worker `Gd<T>` is `!Send`, cross-thread signals are banned), emitting the fetch-only `mission_finished(id, ok, message)` on settle. Panel status is set synchronously from `add_body_from_meta()`'s bool (not from the signal); the signal path focuses the camera on success. Step granularity follows M3's `StepPolicy` via an OptionButton "1d"/"1h"/"10m" (planets/moons/spacecraft); blank StartEdit JD = now, blank Days = 7. |
| D67 | Object panel HUD follows the M6/M7 precedent | `game/scripts/ui_object_panel.gd` (`class_name UiObjectPanel`) — code-built `CanvasLayer` HUD anchored bottom-right (`viewport.size - (300, 380)`): three layer checkboxes (all default ON — pinned `button_pressed = true` **before** connecting `toggled`, since this build fires toggled on programmatic sets per D56) → `scene.set_layer_visible` hides/shows bodies + labels + orbit nodes together; search LineEdit + ItemList catalog browser (metadata = id; click → `scene.focus_body` + info line; case-insensitive name/id substring filter — the handler consumes the **signal argument**, not the widget text, because `text_changed` does not fire on programmatic sets in this build (probe 2026-12-29), so harnesses drive it via `ui.call()`); add-by-ID row (empty/non-integer gates run **before** any backend opt-in; then `ensure_backend_provider()` → `meta(id)` found-check — catches the 400-is-an-asteroid trap — → `add_body_from_meta({name, kind, radius_km, color})`; re-adds refused; nil radius clamps to `MIN_RADIUS_UNITS`); mission-window row (StartEdit/DaysEdit/StepButton/Fetch). The untyped `scene` ref is injected **before** `add_child` (the panel's `_ready` queries it); `_`-prefixed widget members for harness access. |

### User-reported polish pass (post-M8, 2026-12-29)

Four user-reported issues: tilted follow/free cameras, focus landing **inside** the Sun, EMB
(Earth–Moon barycenter) selectable as a planet, planet labels clipped/hidden inside their
spheres. Fixes D68–D71:

| # | Decision | Choice |
|---|----------|--------|
| D68 | Cameras work in the **ecliptic frame** — the scene X–Y plane is the "floor" | Root cause of the tilt: the scene's ecliptic **is** the scene X–Y plane (mock orbits live in it; z = out-of-plane), while Godot's up convention is +Y — a direction **in** that plane. The rig aimed with `Vector3.UP` and decomposed orientations with the +Y-based YXZ `from_euler`, so every view tilted against the orbital plane. Fix (`camera_rig.gd`): `ECLIPTIC_UP := (0,0,1)` is the up reference for every camera orientation — `_aim_at_body` does `look_at(body, ECLIPTIC_UP)` (parallel-guard against the ecliptic normal). Follow sessions snap their view direction to a constant **`FOLLOW_ELEVATION_DEG := 20°`** above the ecliptic, azimuth preserved (`_snap_to_follow_elevation`; `DEFAULT_VIEW_DIR` becomes the flat-azimuth literal `(0.7656, 0.5463, 0.3420)` = azimuth (0.35, 0.25) raised to 20°, still pre-normalized per D61's const rule; *(elevation raised to 35° and the literal re-baked by D72)*). The free camera is rebuilt in the ecliptic frame: yaw spins about scene +Z, pitch tilts toward +Z, hand-derived orthonormal basis `Basis(right, up, −fwd)` with `fwd = (cos p·cos y, cos p·sin y, sin p)`, `up = (−sin p·cos y, −sin p·sin y, cos p)`, `right = (sin y, −cos y, 0)` (det +1; replaces the YXZ decomposition — **supersedes D63's inheritance mechanics**: mode switches extract `fwd = basis·(0,0,−1)`, `yaw = atan2(fwd.y, fwd.x)`, `pitch = asin(fwd.z)` clamped ±89°); WASD movement is **floor-projected** (only the ecliptic X–Y component — standard first-person ground-walk; a straight-down view walks nowhere, by design; *(superseded by D72 — full-3D flight camera)*). `atan2`/`asin` verified present in the vendored 4.8 dump (W2). |
| D69 | `focus_body` lands at a **size-appropriate standoff** (supersedes D61's distance-0 focus contract) | The old focus snapped the camera exactly onto the body — inside the Sun's 100-unit sphere (and the m5/m7 gates encoded that as "local ~0"). `solar_system.gd::focus_body(id)` now computes `distance = max(radius_units × FOCUS_RADIUS_FACTOR(4.0), FOCUS_MIN_DISTANCE(20.0))` from the body's rendered radius — Sun → 400 u, Jupiter → ~140 u, Earth (3.19 u) / Moon (0.87 u) → the 20 u floor — so the camera always lands **outside** the sphere and the spring tracks at that standoff. Rig API unchanged (`follow_body(id, distance, animated)`; rig-level distance 0 still rides, kept for the slider's lower edge and m7 (b)). Camera-panel readout follows: "Following Earth — at 20.0 u" (the "riding body" state now needs an explicit distance < 1). Harness invariants rewritten (m5 §5, m7 (e)#2/#5): body local = the standoff, camera-to-body gap **> radius**, elevation = 20°. |
| D70 | **EMB (id 3) is not a body** — excluded from every selectable catalog | The Earth–Moon barycenter is a reference point, not a planet: dropped from `Mock.ORDER` (13 → 12 rendered/listed; `catalog_ids()`/`catalog_view()` are ORDER-driven) and from `Catalog::default_planetary()` in `catalog.rs` (12 → 11). The `BodyId::EMB` constant **stays** (objdata tests + the MB catalog use it), so `meta(3)` now answers `found:false` — the add-by-ID path closes too. The mock `BODIES[EMB]` entry stays as harmless data (the Kepler machinery still supports it if ever re-enabled). Counts updated everywhere: m5 (12 bodies / 10 orbit lines), m8 (mock 12 + backend 11, plus explicit "EMB not selectable / meta(3) not found" assertions in both). |
| D71 | Body labels: offset along the **ecliptic normal** + `no_depth_test` | The old `+Y` offset (`r + 0.5`) put the label sideways in screen space, where sphere depth-occlusion clipped/hidden it (the Moon case). Labels now sit at `(0, 0, r + LABEL_STANDOFF(2.0))` — above the body along scene +Z, the ecliptic normal (body nodes carry identity bases, so local +Z = world out-of-plane) — 2.0 u ≥ text height (font_size 32 × pixel_size 0.02 = 0.64 u) + gap, plus `no_depth_test = true` (present in this build's `Label3D`, dump-verified per W2) so the billboarded name never clips into its sphere from any angle. Verified by eye in the render smoke: `earth_follow.png` / `earth_closeup.png` show Earth + Moon labels clear of the spheres. |
| D72 | Follow elevation **35°**; free cam is a full-3D **flight camera** (revises D68) | User follow-up on the tilt fix: the 20° follow view still felt shallow, and the floor-projected WASD prevented any height movement. `FOLLOW_ELEVATION_DEG := 35.0`; `DEFAULT_VIEW_DIR` re-baked at 35° (flat azimuth (0.35, 0.25) normalized = (0.8137, 0.5813, 0) raised: `(0.6666, 0.4762, 0.5736)`, pre-normalized literal per the const rule). `move_free` drops the floor projection: `delta = basis·input` — the camera flies along the view direction in all three axes, so a pitched-up W climbs out of the ecliptic (flight camera, not ground-walk). m7 (d) retargeted: level yaw/pitch continuity + mouse-look checks unchanged; the floor-walk asserts are replaced by a flight-climb check (pitch +0.25 rad → W gains z ≈ +14.8 u at base speed 60 u); pitch clamp / fwd→ecliptic-normal checks unchanged. m5's elevation assert is const-driven (`rig.FOLLOW_ELEVATION_DEG`), so it adapts for free. |
| D73 | Body labels **scale with the body** and float along **screen-up** | User-reported: the names of the big planets were barely visible — every label was a fixed 0.64-u-tall text (font_size 32 × pixel_size 0.02), tiny next to the Sun's 100-u sphere. `solar_system.gd`: `pixel_size = max(LABEL_MIN_PIXEL_SIZE(0.02), r × LABEL_SIZE_PER_RADIUS(0.008))` with `LABEL_FONT_SIZE := 32` — text height = 32 × pixel_size = max(0.64, 0.256 × r), so Sun ≈ 25.6 u, Jupiter ≈ 9 u, Earth ≈ 0.8 u, tiny bodies keep the 0.64-u floor. Placement also fixed: D71's fixed ecliptic-normal (+Z) offset reads "up" only in views aimed with ECLIPTIC_UP — in the steep opening framing (screen-up ≈ +Y, in the ecliptic) +Z projects screen-**DOWN** and the labels sank into the sphere's bottom edge. New `_place_labels()`: each label sits at `camera.global_basis·(0,1,0) × (r + max(LABEL_STANDOFF, text_h))` — screen-up in every view (follow views aim with ECLIPTIC_UP ⇒ screen-up ≈ +Z; park views get a true screen-up offset). Fired once at the end of `_build()` and from `_on_camera_moved` (every camera move; 12 node updates, negligible). Standoff stored per body as `label_off`. m5 asserts Sun text > 10 u and Moon text == 0.64 u floor. |
| D74 | Follow-target sentinel is an **equality check**, never `< 0` | User-reported: selecting Voyager 1 jumped the camera but "doesn't follow and shows no target". Root cause: mock `VOYAGER1 := -31` — a **negative** id — while the rig and the camera HUD used `follow_id < 0` / `>= 0` as the parked-vs-target test, so -31 read as "parked": `step_follow` returned early (jump-only, no spring tracking) and `_sync_target_label` printed "parked (no target)". Fix: `const NO_FOLLOW_TARGET := -1` on the rig; every test is `==`/`!=` (declaration, `set_mode` re-derivation, `snap_camera_to`, `step_follow`, `_process`); `ui_camera_panel.gd` compares against `CameraRigScript.NO_FOLLOW_TARGET`. Negative ids are legal targets (mock Voyager 1; add-by-ID accepts any integer). m7 coverage: (b) spring tracks a drifted -31 body within 1 u, (e) panel names "Voyager 1", never "parked". |

### Implementation decisions (added during M9, 2026-12-29)

| # | Decision | Choice |
|---|----------|--------|
| D75 | Retry/backoff: pure policy in core, sleeps in the client | `RetryPolicy` in `horizons.rs` — pure data + pure fns, **no `net` gate, WASM-safe by construction** (D4): 4 attempts, 500 ms base delay doubling up to an 8 s cap (`delay_for`); `status_wait` classifies — 429/5xx retryable, every other non-success (4xx included) permanent, `Retry-After` (seconds form) honoured but **clamped to `max_delay`** so a long server cool-down can never wedge the single serial worker (D30); attempts exhausted → the new pure `EphemerisError::HttpStatus(u16)` variant. The `net`-gated `HorizonsClient::fetch` loops over it: transport errors (connect/timeout/reset) → exponential backoff; 429/5xx → backoff honouring `Retry-After`; anything else fails immediately (a malformed request must not burn quota). Timeouts added — **connect 15 s / whole request 60 s** — the pre-M9 client had none, so a hung endpoint could wedge the worker thread forever. Policy is unit-tested ungated (runs under every feature config, `cargo test`); GDScript never mirrors it (D57 discipline). |
| D76 | Window **source** rides on the settle event | The worker already knows which leg of the map → disk → fetch chain served a window; `JobEvent::Ready` now carries `WindowSource {Map, Disk, Fetch}` and `poll_ready()` dicts gain a `source` key (`"map"` dedupe hit / `"disk"` offline cache serve / `"fetch"` live; `""` on failures). The scene passes it through `mission_finished(id, ok, message, source)` (harness fakes may omit it — `r.get("source", "")`). The panel surfaces the distinction: a `disk`-source success reads "served from the offline disk cache" (not implying a live fetch), and a **failed** refresh whose body still has a cached window (`window(id)["found"]`) reports "live update failed — the body still uses its cached window" instead of implying the body is dead. |
| D77 | Progress indicator is **indeterminate** | The worker reports settle/fail only — no partial-progress channel exists across the thread boundary (D30) — so the object panel's `ProgressBar` is `indeterminate` (animated sweep; a determinate fill would be a lie). Driven by the new scene `fetch_progress(pending)` signal, emitted on **every** in-flight-count change (each submit + each non-empty drain), plus a `pending_fetch_count()` accessor; the bar is hidden while idle and the status line names the count while jobs fly. |

*Note (M9 scope):* D34's deferred async OBJ_DATA re-fetch is **re-scoped M9 → M10**:
`BodyMeta` carries name/id/mass/radius/spin/obliquity but no kind/color, so wiring a
re-fetch into the add-by-ID path would need invented defaults; M10's texture-asset pass
(is the natural consumer of kind/colour metadata) picks it up. M9 shipped the four
robustness items above.

### User-reported polish pass (post-M9, 2026-12-29)

Two user-reported HUD issues: panels drifted from the screen corners when the window was
resized, and the object panel's bottom-right status/warning text extended past the screen
edge and was cut off. Fix D78:

| # | Decision | Choice |
|---|----------|--------|
| D78 | HUD panels are **anchored to viewport corners**; the object panel's status text wraps inside a fixed column and re-pins its bottom | The three HUD panels were placed by one-shot `position` assignments computed from the startup viewport size (`ui_time_panel.gd` `(16,16)`; `ui_camera_panel.gd` bottom-left; `ui_object_panel.gd` `viewport.size − (300,380)`) — frozen at startup coordinates, drifting on resize. All three now use **anchor+offset**: time panel top-left (anchors (0,0) + 16px offsets), camera panel bottom-left (anchors (0,1)–(0,1), `offset_top −150`), object panel bottom-right (anchors (1,1)–(1,1), `offset_left −300` / `offset_right −16` → a fixed ~285px column, `offset_top −380`). A `Control` under a `CanvasLayer` resolves anchors **against the viewport** (`get_parent_control()` is null, `get_parent_area_size()` == viewport — probe-verified, `probes/anchor_probe.gd`), so anchored rects re-resolve on every resize with no resize handlers; the existing margins/offsets are preserved, so visual placement is unchanged. The cut-off text: the status/catalog labels had no width bound, so long warnings stretched the column past the viewport right edge. Both are now `autowrap_mode = AUTOWRAP_WORD_SMART` + `custom_maximum_size = (280, −1)` (−1 = unbounded height; 0 would clamp it to zero — probed), wrapping inside the column. A bottom-anchored container grows **downward** from its pinned top when content exceeds the rect (probe `anchor_probe.gd` [2c]), so a 6-line status (480px) overflowed the 380px rect by 100px below the screen — `ui_object_panel.gd::_process` lifts `offset_top` to −content_height whenever content exceeds the rect (bottom edge stays pinned at viewport height) and snaps back to `PANEL_MIN_HEIGHT` (380) when content fits again; comparing against the rect (not the size) keeps the settled state stable (hysteresis, no per-frame oscillation). Kept probes: `probes/anchor_probe.gd` (anchor semantics + resize tracking) and `probes/panel_layout_probe.gd` (real-scene layout measurement + the worst-case-status re-pin, [B1]/[B2]). |
| D79 | Texture asset pass: Solar System Scope set, CC BY 4.0, `texture_key`-keyed, palette fallback | D3's "NASA/SVS-style textures" realised: 10 maps at 2048×1024 (sun/mercury/venus/earth/moon/mars/jupiter/saturn/uranus/neptune) in `game/assets/textures/`, downloaded 2026-12-29 from <https://www.solarsystemscope.com/textures/>; attribution ships in `game/assets/textures/CREDITS.md` (CC BY 4.0 requires source + license + link alongside any redistribution). Lookup: `texture_key` = body name lowercased (the backend catalog's own key), scene loads `res://assets/textures/<key>.jpg` — no texture → `null` → the body keeps its procedural palette colour (D3 fallback), never an invented map: the SSS set has **no Pluto map** (its dwarf-planet maps are "fictional" variants only) and none for spacecraft. SphereMesh UV facts probe-verified first (W3, `probes/sphere_probe.gd`): UVs are generated, u runs 0..1 around the pole axis, and the pole axis is identified — the inputs the tilt×spin composition (D80) is built on. |
| D80 | Radius/tilt/spin **baked into the catalog**; tilt+spin composed as `spin ∘ align` bases in GDScript | `Catalog::default_planetary()` now bakes OBJ_DATA-derived `radius_km`/`axial_tilt_deg`/`spin_period_hr` per body via `baked_body(...)` — the curated values are pinned at plan time, and `apply_obj_data` keeps its M2 discipline (fills/refreshes, **never blanks**). GDScript composition (`solar_system.gd`): `align_basis = Basis(Vector3(1,0,0), deg_to_rad(90.0 + tilt))` maps the mesh's local pole onto the tilted spin axis `(0, −sin t, cos t)` (Rx(90°+t)·(0,1,0) = Rx(t)·(0,0,1) — the same vector, two derivations); the spin rides on top as `Basis(spin_axis, TAU·dir·fposmod(|turns|, 1.0))` with `turns = (_jd − J2000)·24/spin_hr` — the fposmod fold keeps the f32 basis argument in [0, 2π) regardless of how far the sim clock has travelled (no f32 blowup at 2035); `spin_hr == 0` → no spin basis. Sign convention: negative `spin_hr` = retrograde (`dir = −1`), so Venus/Uranus (tilt > 90° **and** negative spin) self-cancel under this composition — documented, no special-casing (the retrograde sign is already baked). **Consequence**: body nodes now carry non-identity bases, so labels are reparented from body nodes to `_universe_root` (a child's local position would be rotated by the parent's spin basis — labels would orbit with the spin); `_place_labels()` positions them in root space at the end of every `_refresh_positions()`. |
| D81 | Sun glow: unshaded spatial ShaderMaterial, **ALBEDO** output, opaque by design | `game/shaders/sun_glow.gdshader` — `render_mode unshaded` (this build lights nothing under any OmniLight3D config — D52 — so the shader takes the same UNSHADED route the palette albedo uses), emissive core (`body_color × texture × (1 + glow_strength)`) + fresnel rim (`sqrt(1 − dot(NORMAL, VIEW))`: 0 at disc centre, 1 at silhouette — the documented approximation, both built-ins view-space). Opaque on purpose: no ALPHA writes / no blend mode — a transparent Sun would fall into the transparent pass and sort against the planets (halo artifacts). The texture sampler carries `hint_default_white`, so an untextured Sun degenerates to `body_color` alone with **zero GDScript branching**; when a texture is present the scene sets `body_color` white (the map carries its own colour — multiplying by the palette tint would distort it). The `SunLight` OmniLight3D stays as the semantic "the Sun emits light" anchor (m5 asserts it; it lights nothing — D52). Build quirk found here: in a **spatial** shader `COLOR` is a fragment *input* (`in vec4`, passed through from `vertex()`); assigning it fails with the misleading "Constants cannot be modified" — the writable color output is `ALBEDO` (`out vec3`), which under `unshaded` *is* the final colour (godot-docs `spatial_shader.rst` fragment() table; first render-smoke run after wiring failed to compile — AGENTS.md §4). |
| D82 | Async OBJ_DATA re-fetch for catalog-external ids (closes D34's M9→M10 re-scope) | New `Job::ObjData`/`JobEvent::ObjData` in the worker: `request_obj_data(id)` enqueues an OBJ_DATA fetch; the worker validates with `target_matches` and **rejects empty metadata** (the asteroid-400 shape; Voyager −31 has none); **EMB id 3 is refused at submit** (returns 0 — a barycentre is a reference point, not a body, consistent with D71's de-selection). `poll_ready()` dicts gain a `kind` discriminator: `"window"` on Ready/Failed, `"objdata"` on success carrying `name`/`radius_km`/`axial_tilt_deg`/`spin_period_hr`/`source:"fetch"` — a **failed** OBJ_DATA arrives as `kind:"window"` (the wire key is `axial_tilt_deg`, *not* the internal `obliquity_deg` field name); GDScript disambiguates by `_pending_objdata` membership. Scene side: `request_physical_data(id)` (guards `_backend_provider == null` **and** `has_method("request_obj_data")` — the m9 FakeBackend predates the API) + `physical_data_settled(id, ok, message, meta)` signal + `pending_objdata_count()`. `ui_object_panel.gd`: add-by-ID `found:false` auto-fires the fetch (both branches keep the "not found" phrase — m8's existing checks hold); the settle handler **add-or-updates** the body (`update_body_from_meta`/`add_body_from_meta`; the meta omits `kind` — the provider decides the layer via `layer_of` fallback — colour from `bp.color(id)`, name falls back to "ID %d"). Orbit re-bake: on `mission_finished` ok for ids with orbit nodes, `_rebuild_orbit_line` samples via `_orbit_points(id, n)` — backend provider first when it has a cached window (**native cadence**, planets 1d / moons 1h per M3's `StepPolicy`; the backend ignores `n` — closes §11's "backend orbit lines" item), else the scene provider; `has_method` guard because harness fakes predate the M10 session API (a missing-method dynamic call aborts the rebuild mid-mesh — blanked line + `surface_end` error). The `_process` drain's `fetch_progress` fires only when a **window** job settles in the batch (`saw_window` flag) so m9's exactly-6 count holds. |
| D83 | Display-options HUD: `ui_display_panel.gd`, top-right anchor, linear size multiplier | §7's sketch item landed: code-built `CanvasLayer` HUD (M6/M7/M8/D67 precedent) anchored **top-right** — the only free corner under D78's corner discipline (time top-left, camera bottom-left, object bottom-right). Controls: size `HSlider` = **linear multiplier** on the exaggerated radius with the MIN/MAX clamps in force (`set_size_multiplier`, floor 0.01) — not the sketch's log slider; "Labels"/"Orbits" checkboxes composed **AND-style** with the per-layer visibility state (`set_labels_visible`/`set_orbits_visible`: `on and layer_visible`), so a global toggle never resurrects a layer the user hid. Widget defaults pinned before wiring (`toggled` fires on programmatic sets — D56; `CheckBox.button_pressed` starts FALSE — D67). |

## 3. API reconnaissance findings (verified live, 2026-12-28)

Tested against the real API; these are load-bearing for the design:

1. **Endpoint/format**: `EPHEM_TYPE=VECTORS` + `CSV_FORMAT=YES` returns comma-separated state vectors
   in km/s. `format=json` still wraps the ephemeris as a formatted text string in `result`;
   `EPHEM_TYPE=SPK` can return a base64 SPK kernel (future option).
2. **⚠️ Body IDs differ from classic NAIF IDs** (Horizons v4.98e): `COMMAND=400` resolves to
   *asteroid 400 (Ducrosa)*, NOT the Moon. Authoritative catalog via `COMMAND=MB`:
   `0`=SSB, `1–9`=planet barycenters, `10`=Sun, `199/299/399/499…`=planets,
   **Moon=301**, Phobos=401, Deimos=402, Io=501…, spacecraft keep negative IDs (`-31`=Voyager 1 ✓).
   → Backend must fetch/validate the catalog from the API; never trust hardcoded IDs.
   *(2026-12-28 M2: the classic Earth–Moon id `3134619` is rejected live —
   `DXREAD: requested IOBJ= 3134619 is out of bounds`. The authoritative
   curated ids are **EMB=3** and **Earth geocenter=399**; both verified by
   `solvis-cli catalog --live` against the 827-entry listing. See §10.)*
3. **⚠️ CENTER syntax traps**: `CENTER=10` silently selects the *Caussols observatory site* (Earth),
   not the Sun. Body centers need the `@` prefix: `CENTER=@10` (verified heliocentric: Earth at
   1.471e8 km in Jan 2000 ✓). General form `site@body`; station `500` = body center.
4. **Sizes ARE available from Horizons**: `OBJ_DATA=YES` returns mean/equatorial/polar radii and mass
   (Earth: 6371.01 ± 0.02 km ✓), plus spin period/axis → real axial tilts and rotation rendering.
5. **No multi-target queries**: one request per body → caching + rate-limit etiquette is essential.
   `TLIST` supports up to 10,000 discrete times per request (useful for "jump to any time" spot queries).
6. **⚠️ Time-window param is `STOP_TIME`, not `END_TIME`** (verified live 2026-12-28): the current
   `api/horizons.api` (revised June 2025) rejects `END_TIME` with HTTP 400 "one or more query
   parameter was not recognized". The working window is `START_TIME` / `STOP_TIME` / `STEP_SIZE`
   (calendar `YYYY-MM-DD` or JD strings). `solvis-core::horizons` emits `stop_time`.
7. **⚠️ Compact CSV layout** (current API, verified 2026-12-28): the VECTORS block is an 11-column
   row, NOT the old expanded layout:
   `JDTDB(0), Calendar Date(1), X(2), Y(3), Z(4), VX(5), VY(6), VZ(7), LT(8), RG(9), RR(10)` +
   trailing blank cell (row ends with a comma). Block markers are `$$SOE` (start) / `$$EOE` (end);
   reference frame "Ecliptic of J2000.0" (DE441); X/Y/Z in km, VX/VY/VZ in km/s. The parser reads
   JD from col 0 and state from cols 2..=7.
8. **Environment**: Godot **4.8** (`/usr/bin/godot`, `4.8.stable.arch_linux.6b1d9928d`) and Rust
   **1.98.1** installed; network access to NASA works; crates.io reachable.
9. **⚠️ JSON envelope escapes newlines** (verified live 2026-12-28): with `FORMAT=JSON` the whole
   ephemeris narrative lives inside `{"signature":…, "result":"…"}` as a *single* JSON string whose
   newlines are escaped `\n` — so the raw response body contains **no real newlines**. A line-oriented
   `$$SOE`/`$$EOE` CSV parser fed the raw body splits into one bogus row (col 0 = `\n2461394.5…`,
   which fails `f64` parse) and returns `NoDataBlock`. Fix: deserialize the envelope and extract
   `result` (serde_json converts `\n` escapes to real newlines) *before* CSV parsing. Encapsulated in
   `horizons::extract_result` (pub, serde_json-only so it is WASM-safe); `fetch_result`/`fetch_vectors`
   use it; pinned by `tests/fixtures.rs` against recorded live responses.
10. **⚠️ `OBJ_DATA` physical data lives in the narrative text, not the `$$SOE` block**
    (verified live 2026-12-28, pinned by 4 OBJ_DATA fixtures): radii, mass, spin rate/period and
    obliquity appear as prose `label = value unit` lines mixed into the response narrative.
    Parser is **hand-rolled string matching, no regex** (keeps core WASM-safe): find label token →
    require unit/exponent marker → require `=` → parse leading number (strips `~` prefixes and
    `+-` uncertainty suffixes, accepts `e`/`E` exponents). Field policy: prefer `Vol. mean radius`
    for viz radius; prefer explicit signed `rad/s` spin rate over period-derived (Venus negative =
    retrograde); store obliquity as reported. Quirks: Earth abbreviates to `Equ. radius, km`
    (token is `equ`, not `equat`); Moon has no equatorial-radius label; Sun reports
    `Mass, 10^24 kg = ~1988410` (→ 1.98841e30 kg) and **omits the `Target body name` header**
    (tolerated by `target_matches` — nothing to contradict); Jupiter's displayed period
    `9h 55m 29.711 s` implies 1.7784e-4 but the API reports 0.00017585 (prefer explicit rate).
    Encapsulated in `objdata.rs` (`parse_obj_data` → `BodyMeta`, `target_matches` id validation,
    ungated/WASM-safe).
11. **⚠️ `COMMAND=MB` returns one flat fixed-width table, 827 entries** (fixture
    `mb_catalog.json`, byte-exact): columns are **id [0,11), name [11,46), designation [46,59),
    aliases [59,EOL)** — offsets derived from the header row itself (self-describing, so a layout
    change surfaces as an error, not silent misparse). Naive whitespace-split breaks on 23
    spacecraft rows whose names overflow into Designation; column slicing keeps the id exact and
    truncates only the overflowing name. **Common names (`Luna`, `Geocenter`, `EMB`, `SSB`,
    `Lagrange`) live in aliases, not designation**; spacecraft mission tags
    (`1977-084A`, `2009-031B`) live in designation. 298 rows have empty Name (mostly moons/
    asteroids); row rule = "leading optional-`-` integer entirely within the id column"
    (skips banners/trailers, and never misreads `2001 QW322` as a phantom id). Parser:
    `mbcatalog.rs::parse_mb_catalog` (ungated, no regex).
12. **MB listing fetch path verified** (2026-12-28): `COMMAND=MB` + `center=@10` + default
    `step_size=1d` returns the full listing live (67 421 chars) —
    `HorizonsRequest::catalog_listing()` + `HorizonsClient::fetch_mb_catalog` (net-gated thin
    wrapper over `fetch_result`; parsing stays a separate ungated step).

## 4. Architecture

```
┌────────────────────────────┐  in-process calls   ┌─────────────────────────────┐
│ Godot 4.8 (GDScript)       │ ◄────────────────► │ GDExtension (libsolvis.so)    │
│ • rendering (camera-rel.)  │  gdext bindings     │  thin adapter: SolvisBackend  │
│ • time controller          │                     │  + worker thread              │
│ • camera rig, UI, labels   │                     ├─────────────────────────────┤
│ • cubic-Lagrange interp    │                     │ solvis-core (no Godot deps)  │
│   of sampled state vectors │                     │ • Horizons client (reqwest,  │
└────────────────────────────┘                     │   retry + backoff)           │
                                                   │ • CSV ephemeris parser       │
                                                   │ • catalog + radii/spin meta  │
                                                   │ • disk cache (adaptive)      │
                                                   │ • Lagrange interpolation     │
                                                   └─────────────────────────────┘
```

**Division of labor** (per-frame data volume is tiny; keeps both sides simple):

- **Rust**: fetches Horizons ephemeris (heliocentric `CENTER=@10`, `EPHEM_TYPE=VECTORS`,
  `CSV_FORMAT=YES`), parses to f64 state vectors, caches to disk, serves sampled slices for a
  time window. Adaptive step sizes: planets ~1 d, moons ~1 h, LEO spacecraft ~5–10 min **only
  within mission-lifetime windows** (ISS orbits Earth in 90 min — fetched lazily as you navigate,
  never decades coarsely).
- **Godot**: sim clock (Julian Date) with speed multiplier + real-time mode; requests the slice
  covering the current window (prefetches ahead as time advances); interpolates positions per
  frame with cubic Lagrange in f64; renders with **camera-relative transforms** (body position −
  camera position, computed in f64) because Godot's float32 transforms lose ~km precision at
  Pluto-range distances otherwise. 1 Godot unit = 1 km.

## 5. Repository layout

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
│   ├── solvis.gdextension          # entry gdext_rust_init; res://../backend/target/debug/libsolvis.so
│   ├── scenes/  SolarSystem3D.tscn, CameraRig.tscn   (UI panels are code-built CanvasLayer HUDs — M6/M7/M8/M10)
│   ├── scripts/  solar_system.gd, mock_ephemeris.gd, time_controller.gd,
│   │             mock_time_provider.gd, backend_time_provider.gd, ui_time_panel.gd,
│   │             camera_rig.gd, ui_camera_panel.gd, mock_ephemeris_provider.gd,
│   │             backend_ephemeris_provider.gd, ui_object_panel.gd, ui_display_panel.gd
│   │                                                             (app code only — D59)
│   ├── tests/    m5_check.gd, m6_check.gd, m7_check.gd, m8_check.gd, m9_check.gd, render_smoke.gd
│   │                                          (headless + rendering gates)
│   ├── probes/   bg_probe.gd, light_probe.gd, anchor_probe.gd, panel_layout_probe.gd,
│   │             sphere_probe.gd                (kept one-off diagnostics)
│   ├── shaders/  sun_glow.gdshader (M10: Sun glow, unshaded spatial)
│   └── assets/   textures/  (Solar System Scope set, CC BY 4.0 + CREDITS.md)
├── PLAN.md                         # ← this file (status: decisions, milestones, changelog, open items)
├── AGENTS.md                       # working rules, engine quirks, build/verify commands
├── README.md                       # short intro + quickstart
├── LICENSE                         # MIT (matches backend/Cargo.toml license field)
├── .editorconfig                   # rs/toml/sh = 4 spaces (rustfmt), gd = tabs (Godot default)
├── .gitignore                      # backend/target, game/.godot, godot-docs untracked
├── godot-docs/                     # local Godot 4.8 docs reference (untracked; W1)
└── scripts/                        # check.sh — every verification gate in one command
```

## 6. GDExtension API sketch (Rust → GDScript)

Implemented so far (M1) on `SolvisBackend` (a `RefCounted`):

- `catalog_count() -> int` — number of bodies in the default planetary catalog
- `body_name(index) -> String` — name at `index` in id-sorted order
- `body_id(index) -> int` — Horizons catalog id at `index` (id-sorted order)
- `SolvisBackend.date_to_jd(date) -> float` — calendar `YYYY-MM-DD` → Julian Date (−1.0 on parse failure)
- `SolvisBackend.jd_to_date(jd) -> String` — Julian Date → calendar `YYYY-MM-DD` ("" on failure)

  *(Both **static** since the 2026-12-29 restructure — D57; originally M1 instance methods
  `jd_from_date`/`jd_to_date`. Static methods spawn no Horizons worker and touch no disk cache.)*
- `SolvisBackend.unix_to_jd(secs) -> float` / `jd_to_unix(jd) -> float` / `jd_to_datetime(jd) -> String`
  — unix↔JD and JD → `YYYY-MM-DD HH:MM:SS` UT (static; added in the restructure, D57)

Additions shipped in M4 on `SolvisBackend` (dict/array field names use the Rust `Body` struct
field names per D40 — e.g. `axial_tilt_deg`, `spin_period_hr`, not the earlier sketch's
`axis_tilt`/`spin_period_h`):

- `backend.catalog() -> Array[Dictionary]` → id-sorted array of
  `{id, name, kind, parent_id, radius_km, axial_tilt_deg, spin_period_hr, texture_key, color}`;
  `color` is a nested `{r, g, b}` float dict (D37), `kind` is a snake_case string (`star`/
  `planet`/`moon`/`dwarf_planet`/`spacecraft`/`small_body`), `radius_km`/`axial_tilt_deg`/
  `spin_period_hr` are `null` when unknown. Synchronous catalog-field lookup; OBJ_DATA
  re-fetch deferred to M10 (D34, re-scoped from M9).
- `backend.meta(id) -> Dictionary` → same shape as one `catalog()` entry plus `found: bool`
  (synchronous catalog lookup; absent id → `{id, found: false}`).
- `backend.request_window(ids, t0_jd, t1_jd, step) -> int` → non-blocking; enqueues one fetch
  job per id (heliocentric, `center=@10`) on the worker thread and returns the number enqueued.
  Completion is **not** a signal (D30: worker threads are `!Send` for Godot objects and cannot
  emit signals cross-thread) — poll `poll_ready()` instead.
- `backend.poll_ready() -> Array[Dictionary]` → drains finished jobs into
  `{id, ok, message, source}` dicts (`ok=false` carries a human-readable `message`). Call every
  frame. `source` (added in M9, D76) says where a ready window came from — `"map"` (covering-window
  dedupe hit), `"disk"` (offline cache serve), `"fetch"` (live) — and is `""` on failures.
- `backend.window_snapshot(id) -> Dictionary` → `{id, found, count, times, states, start_jd, stop_jd}`
  where `times` is one JD per sample and `states` is 6 consecutive floats per sample
  `[x_km, y_km, z_km, vx_km_s, vy_km_s, vz_km_s]` (both `PackedFloat64Array`); falls back to the
  disk cache when the in-memory map has no window for `id`. **Rust** interpolates per frame from
  the cached windows (zero per-frame IPC; D58 — the GDScript `interp.gd` port was deleted in the
  2026-12-29 restructure).
- `backend.state_at(id, jd) -> Dictionary` → **singular, per-id** interpolated state
  `{id, jd, found, x, y, z, vx, vy, vz}` (km, km·s⁻¹) or `{id, jd, found: false, message}`.
  Served from the shared window map (disk fallback) via cubic-Lagrange interpolation — **not** a
  fresh `TLIST` spot-query (D35 deviation: the original sketch's plural `state_at(ids, jd)` via
  `TLIST` is superseded; per-id sync lookup keeps the call trivial and reuses cached windows).
- Errors/timeouts surface as `poll_ready()` messages; transient failures (transport errors,
  429/5xx) are retried with exponential backoff honouring `Retry-After`, clamped so the serial
  worker never wedges (D75 — bare status codes arrive as `EphemerisError::HttpStatus`); a hung
  endpoint times out (connect 15 s / request 60 s). Offline mode serves the disk cache, reported
  as `source: "disk"` (D76).

## 7. Godot-side design

- **Precision**: world positions computed/stored in f64; rendering via a **camera-relative anchor**
  (body local pos = P_body − P_cam, updated each frame) so float32 transforms stay accurate near
  the camera even at Pluto-range distances.
- **Time**: JD-based sim clock — pause / scrub (date picker + timeline) / speed presets
  1×…10⁷× / real-time mode (wall clock → TDB; ΔT available via `VEC_DELTA_T` if precision matters).
  *(Implemented in M6 — D53–D56; restructured 2026-12-29 — D57: the conversions are Rust-owned
  static methods behind an injectable provider in `time_controller.gd` (backend when the extension
  is registered, else the engine-`Time` mock); `time_model.gd` deleted. Real-time mode uses the
  UTC ≈ TDB approximation, `VEC_DELTA_T` deferred — D54.)*
- **Cameras**: `FollowCamera` (any catalog body, distance slider, smooth spring, animated focus
  transitions) + `FreeCamera` (WASD/mouse, first-person controls).
  *(Implemented in M7 — D60–D63: `CameraRig.tscn` owns both cameras; follow springs toward
  `body + view_dir·distance` (critically damped ω 8, stepable for deterministic harnesses),
  animated focus transitions are smoothstep 0.8 s then spring handoff; free camera inherits
  spot/orientation on switch, ESC releases mouse capture, pitch clamped ±89°. Scene coupling:
  `camera_moved(pos)` signal + an injected body-position Callable.)*
  *(Revised post-M8 — D68–D69, D72: both cameras work in the **ecliptic frame** (the scene X–Y plane
  is the "floor"; up = scene +Z, never Godot's +Y which lies IN the plane) — follow views hold a
  constant 35° elevation over the ecliptic, free-cam WASD **flies** in full 3D along the view
  direction (flight camera, pitched up = climbs out of the plane; yaw spins about the
  ecliptic normal); `focus_body` lands the camera OUTSIDE the body at a size-appropriate standoff
  (radius × 4, floor 20 u) instead of the old distance-0 snap onto the body.)*
- **Bodies**: textured spheres, real radii × exaggeration slider (1×→10⁴×, log scale), real spin
  axes/periods, Sun with glow shader + point light for day/night terminators; optional orbit
  polylines built from the same sample windows.
  *(M10 realised the texture/spin/glow sketch — D79–D83: Solar System Scope maps keyed by
  `texture_key` with a palette-colour fallback; tilt+spin bases baked from the catalog; the Sun
  renders an unshaded glow ShaderMaterial — this build lights nothing (D52), so `SunLight`
  stays a semantic anchor. The size control is a linear multiplier on the exaggerated radius
  with the MIN/MAX clamps in force, not the sketch's log slider.)*
- **Labels**: toggleable projected-2D overlay, distance-culled, clamped screen size.
- **UI panels**: time controls; layer toggles (planets default-on; moons; spacecraft); searchable
  catalog browser; "add object by Horizons ID" (backend-validated — catches the `400`-is-an-
  asteroid trap); size/label/orbit options.
  *(Layer toggles / catalog browser / add-by-ID / mission-window lazy fetching implemented in
  M8 — D64–D67: `ui_object_panel.gd`, a code-built CanvasLayer HUD anchored bottom-right; all
  data access flows through the injected ephemeris provider (D64), never `Mock`/`SolvisBackend`
  directly; the backend session is user opt-in only (D65). The size/label/orbit options landed
  in M10 (D83): `ui_display_panel.gd`, anchored top-right — the only free corner — composed
  with the per-layer visibility.)*

## 8. Milestones & completion state

- [x] **M1 — Scaffold**: Rust workspace (core/gdext/cli) + Godot project + `solvis.gdextension`;
      `cargo build` passes; Godot loads a hello-world GDExtension class.
      *(Done 2026-12-28: workspace builds clean; `solvis-core` 9/9 tests green; headless Godot
      confirms `SolvisBackend` registration + catalog (12 bodies, real IDs) + J2000 date round-trip.)*
- [x] **M2 — Core: Horizons client + parser + catalog + CLI**: URL builder with proper encoding,
      CSV ephemeris parser, MB catalog + curated lists, radii from `OBJ_DATA`, ID validation
      (assert `Target body name` matches expectation); CLI tested against live API; fixtures
      recorded for offline tests.
      *(Done 2026-12-28: `extract_result`/`fetch_result` envelope handling live-verified; compact
      CSV parser + `STOP_TIME` window fixed in M1. `objdata.rs` parses radii/mass/spin/obliquity
      from the OBJ_DATA narrative (hand-rolled, no regex — WASM-safe) with `target_matches` id
      validation; `mbcatalog.rs` parses the 827-entry fixed-width MB table (header-derived
      column offsets). Curated ids corrected: EMB=3, Earth=399 (the classic `3134619` is
      out-of-bounds on the live API). `Body::apply_obj_data` merges metadata without blanking.
      CLI `fetch`/`obj`/`catalog --live`/`catalog --mb` all run against the live API — all 12
      curated ids verified against the MB listing. **10 fixture tests** (9 recorded live
      envelopes + MB catalog) + 21 unit tests green in default and `net,clock` configs;
      zero build/clippy warnings.)*
- [x] **M3 — Core: cache + interpolation**: disk cache keyed (id, center, range, step);
      cubic-Lagrange; adaptive step policy; unit tests on fixtures.
      *(Done 2026-12-28: `model.rs` (`CacheKey`, `EphemerisWindow`, `StepPolicy`),
      `interp.rs` (cubic Lagrange, linear fallback, edge clamping), `cache.rs`
      (`MemoryCache` always + `DiskCache` behind new `fs` feature, atomic writes);
      CLI `window` subcommand exercises miss→fetch→store→hit→interp against live
      Horizons (Moon 1h + Earth 1d windows verified). 33 default + 3 fs-gated unit
      tests + 10 fixture tests green; wasm32-unknown-unknown check clean.)*
- [x] **M4 — GDExtension adapter**: worker thread, window requests, snapshots, signals;
      `catalog()`/`meta()`/`state_at()`.
      *(Done 2026-12-28: `SolvisBackend` extended with `catalog()`/`meta(id)` (sync catalog-field
      lookup, D34) and the async worker path `request_window`/`poll_ready`/`window_snapshot`/
      `state_at`. Worker is a `std::thread` + own tokio current-thread runtime + `Arc<DiskCache>`
      + `Arc<Mutex<HashMap<i64,EphemerisWindow>>>` (D30/D33/D38); main-thread `poll_ready()`
      drains a shared `VecDeque<JobEvent>` — **no cross-thread signal emission** (deviation from
      the original "signals" wording: `Gd<T>` is `!Send` and `task::spawn` panics off the main
      thread, so completion is polled, not signalled). Horizons `start_time`/`stop_time` get
      calendar-datetime strings via `JulianDate::to_calendar_dt()` (D32 — live API rejects raw JD
      floats). `state_at` is singular per-id, served from cached windows with a disk fallback —
      **not** a fresh `TLIST` spot-query (D35 deviation; see §6). `cargo build -p solvis-gdext`
      zero warnings; `solvis-core` 40 unit + 10 fixture tests green (incl. new
      `load_latest_for_id_picks_widest_window`); headless Godot 4.8 loads the `.so` and the
      `game/scripts/main.gd` round-trip succeeds against **live Horizons** — Earth 399 J2000+1w
      @1d: 8-sample window, `state_at` mid-window gives |r|≈1.47 AU, |v|≈30 km/s.)*
- [x] **M5 — Rendering pipeline**: camera-relative bodies, sun/lighting, size exaggeration,
      orbit lines, labels (verified with mock/static data first).
      *(Done 2026-12-28: `scenes/SolarSystem3D.tscn` + `scripts/solar_system.gd` render 13 bodies
      (SphereMesh + billboarded Label3D) from `scripts/mock_ephemeris.gd` (analytic Kepler orbits,
      J2000 elements; shapes mirror the backend `window_snapshot` layout and `color_for()` palette —
      D49). Camera-relative: `UniverseRoot` tracks the camera, body local pos = P_body − P_cam in
      f64 km → f32 (D47); `focus_body` collapses the followed body to ~0. Sun = `OmniLight3D`
      (`light_energy`, unbounded range) + emissive UNSHADED sphere (D50; planets render UNSHADED
      palette albedo — this build's shaded path receives no light, D52). Sizes: km→units (1 unit =
      1e5 km) × exaggeration 20 → **50** (D48 revision), clamped to 0.5–100 units
      (`MIN`/`MAX_RADIUS_UNITS`). Orbit lines = `ImmediateMesh`
      LINE_STRIP, 257 verts, closed seam: planets heliocentric; **Moon geocentric** (Earth-centred
      ellipse translated by Earth's current position — the heliocentric lunar path is an open
      ~700-unit epicycle and cannot close), rebuilt in place via `clear_surfaces()` on camera moves
      and on time changes for geocentric lines (D46). `run/main_scene` → SolarSystem3D.tscn.
      Verified headlessly: `scripts/m5_check.gd` **46/46 checks pass** — cubic-Lagrange exactness /
      ≪linear / edge-clamp / small-grid fallback (mirroring `interp.rs`), mock window shape +
      monotonic times + 6-float states, Earth 0.98–1.02 AU + Moon Earth-bound, and scene structure
      (13 bodies + labels + light, orbit meshes 1 surface / 257 verts / closed seams, radius
      exaggeration/clamps + Earth-inside-Moon-ring guard, focus_body camera-relative invariant, set_time_jd travel). Complemented by a **real-rendering**
       smoke test — see §8 "Rendering smoke test" (Xvfb + llvmpipe software GL, `render_smoke.gd`) —
       which rasterizes actual pixels headlessly and caught three visual defects the dummy-driver
       suite is blind to; all three diagnosed and fixed 2026-12-29 (D52).)*
      *(Post-M6 restructure 2026-12-29 — D57–D59: harness moved to `game/tests/m5_check.gd`;
      interp group removed (Rust owns interpolation, D58); current count **32/32**.)*
- [x] **M6 — Time system + UI panels**: scrub, speed presets, real-time mode, date picker.
      *(Done 2026-12-29: `time_model.gd` — GDScript port of `time.rs` civil-date math,
      cross-checked against the live `SolvisBackend` (D53); `time_controller.gd` — JD sim clock
      with pause/play, 1×…10⁷× speed ladder, wall-clock realtime mode (D54), D2-window clamping
      and emit-only-on-change discipline (D55); `ui_time_panel.gd` — CanvasLayer HUD with date
      readout, Play/Pause, speed presets, Realtime toggle, date picker + Now, and a
      day-granular timeline slider synced via `set_value_no_signal` (D56); wired into
      `SolarSystem3D` via `time_changed → set_time_jd`. Verified: `scripts/m6_check.gd`
      **72/72** (time.rs test mirror + backend cross-check + controller/panel/scene-integration
      groups); `m5_check.gd` unchanged **46/46**; `render_smoke.gd` re-run — time panel visible
      in both frames (readout/controls/slider), 3D render unchanged.)*
      *(Superseded 2026-12-29 by the post-M6 restructure below — D57–D59: `time_model.gd` deleted
      (Rust owns the conversions), harness moved to `game/tests/m6_check.gd`; current count
      **67/67, 0 skipped**.)*
- [x] **Post-M6 restructure** (2026-12-29): Rust owns time + interpolation; `game/scripts/`
      split into app code / `game/tests/` / `game/probes/` (D57–D59).
      *(Done 2026-12-29 — details in the subsection below. Gates at write time: editor import
      0 errors; `game/tests/m5_check.gd` **32/32**; `game/tests/m6_check.gd` **67/67, 0 failed,
      0 skipped**; `render_smoke.gd` **RENDER OK** (both frames); `cargo build -p solvis-gdext`
      clean; `solvis-core` **36 unit + 10 fixture** tests green.)*
- [x] **M7 — Camera rig**: follow/free modes + focus transitions; scale handling at extremes.
      *(Done 2026-12-29 — D60–D63 + §10 changelog. Gates at write time: editor import
      0 errors; `game/tests/m7_check.gd` **47/47**; `m5_check.gd` **33/33**;
      `m6_check.gd` **67/67**; `render_smoke.gd` **RENDER OK** (3 views incl. the new
      earth-follow capture); `cargo build -p solvis-gdext` clean; `solvis-core` **36 unit
      + 10 fixture** tests green.)*
- [x] **M8 — Object management UI + spacecraft**: layer toggles, catalog browser, add-by-ID,
      mission-window lazy fetching.
      *(Done 2026-12-29 — D64–D67 + §10 changelog. §11's ephemeris provider interface
      formalised and resolved: `SolarSystem3D` talks only to an injected provider (mock
      default; backend opt-in only — never auto-selected, D65). New `game/tests/m8_check.gd`
      **113/113, 0 skipped**; gates at write time: editor import 0 errors; `m5_check.gd`
      **33/33**; `m6_check.gd` **67/67**; `m7_check.gd` **47/47**; `render_smoke.gd`
      **RENDER OK** (3 views); `cargo build -p solvis-gdext` clean; `solvis-core` **36 unit
      + 10 fixture** tests green.)*
- [x] **M9 — Robustness**: rate-limit backoff, offline cache fallback, error surfacing,
      progress indicators.
      *(Done 2026-12-29 — D75–D77 + §10 changelog. Retry/backoff + timeouts on the HTTP path
      (pure `RetryPolicy` in solvis-core — WASM-safe, unit-tested ungated; new pure
      `EphemerisError::HttpStatus`); window source (`map`/`disk`/`fetch`) rides `poll_ready()`
      → `mission_finished`, the panel distinguishing offline-cache serves and reporting
      cached-window fallback on failure; indeterminate `ProgressBar` driven by the new
      `fetch_progress` signal. D34's async OBJ_DATA re-fetch re-scoped M9 → M10 (see §2 note).
      New `game/tests/m9_check.gd` **36/36, 0 skipped** — (a) scripted fake session: progress-bar
      lifecycle, disk-source reporting, cached-window fallback, provider-chain switch, signal
      accounting; (b) live session: fresh-session disk-cache serve reports `source: "disk"`,
      repeat request dedupes to `"map"`, snapshot/`state_at` wire shapes pinned. Gates at write
      time: editor import 0 errors; m5 **36/36**; m6 **67/67**; m7 **58/58**; m8 **115/115**;
      m9 **36/36**; render_smoke **RENDER OK**; full `scripts/check.sh` **11/11 green**.)*
- [x] **M10 — Polish**: texture asset pass (verify SVS/NASA licensing & attribution), axial
      tilt/rotation, packaging notes, README.
      *(Done 2026-12-30: D79–D83. Solar System Scope texture set — 10 CC BY 4.0 maps +
      `CREDITS.md`, `texture_key` lookup, palette fallback for Pluto/spacecraft; radius/tilt/spin
      baked into `Catalog::default_planetary()` (`baked_body`), tilt+spin composed as `spin ∘ align`
      bases with f32-safe `fposmod` folding, labels reparented to the universe root; unshaded Sun
      glow ShaderMaterial (ALBEDO output, opaque, `hint_default_white` sampler); async OBJ_DATA
      re-fetch (`Job::ObjData`, `poll_ready` `kind` discriminator, EMB-3 refused at submit,
      add-by-ID `found:false` → auto-fetch, orbit lines re-baked at native cadence); display HUD
      `ui_display_panel.gd` (top-right, size multiplier + label/orbit toggles). **Gates**: editor
      import 0 errors; m5 **36/36**; m6 **67/67**; m7 **58/58**; m8 **139/139** (24 new M10 checks:
      EMB-3 submit refusal, OBJ_DATA-announced add, not-found→fetch flow, scripted
      `ObjDataFake` end-to-end); m9 **36/36** unchanged; render_smoke **RENDER OK** (3 views —
      textures + Sun glow verified by eye); `cargo build`/`test`/clippy/wasm clean; full
      `scripts/check.sh` **11/11**.)*

### Post-M6 restructure (2026-12-29) — D57–D59

**(1) Rust owns the time model (D57).** `SolvisBackend` now exposes five **static** `#[func]`
time conversions — `date_to_jd`, `jd_to_date`, `unix_to_jd`, `jd_to_unix`, `jd_to_datetime`
(the M1 instance `jd_from_date`/`jd_to_date` are replaced; static methods spawn no Horizons
worker and touch no disk cache). `time_model.gd` (the GDScript port) is **deleted**.
`time_controller.gd` takes an **injectable time provider** (`_init(provider = null)`):
`backend_time_provider.gd` — **runtime-`load()`ed only when `ClassDB.class_exists
("SolvisBackend")`** (its bare `SolvisBackend` global does not resolve otherwise) and never
instantiated — or `mock_time_provider.gd`, which borrows the engine's UTC `Time` API
(W3-probe-verified) as a **different owner**, not an algorithm copy, keeping D49's mock-first
stance without duplicating the Rust civil-date code. Neither provider has a `class_name`.
The controller keeps only policy constants (`J2000 = 2451545.0` — **noon**, matching
`mock_ephemeris.J2000`), `SECS_PER_DAY`, the D2 window bounds and the speed ladder, plus
`date_to_jd`/`format_datetime` passthroughs that `ui_time_panel.gd` drives through its
`controller` ref.

**(2) Rust owns interpolation (D58).** `interp.gd` had zero runtime consumers — the scene
receives interpolated states from `state_at`/`window_snapshot` (Rust). Deleted;
`solvis-core/src/interp.rs` + `cargo test` own the algorithm.

**(3) Directory split (D59).** `game/scripts/` = app code only; `game/tests/` = the gates
(`m5_check.gd`, `m6_check.gd`, `render_smoke.gd`); `game/probes/` = the kept diagnostics
(`bg_probe.gd`, `light_probe.gd`). `main.gd` + `Main.tscn` **deleted** (user decision):
their backend-load/worker-fetch coverage is subsumed by m6 group (b) + the CLI. All
`preload`/`load` refs use absolute `res://scripts/…` paths, so the moves needed only
docstring updates + an editor import pass (D9).

**Harness retargets.** m6 group (a) now tests the **mock provider** and drops five
GDScript-internal-helper checks (`days_from_civil`/`civil_from_days` ×2, `ediv`/`emod` ×3 —
no backend equivalent): **72 → 67**. Group (b) compares mock vs the backend provider
(**no instantiation**): 7 named dates both directions + a 91-day window sweep (`jd_to_date`
+ datetime format) + unix↔JD — still one check, skipping gracefully when the extension is
absent. Groups (c)/(d)/(e) retarget from `TimeModel` to the mock provider instance (the
window constants now live on the controller). m5 loses the interp group (13 checks) + the
interp-in-mock check (1): **46 → 32**.

**Quirk re-confirmed:** `:=` cannot infer through untyped members — `_provider.date_to_jd(…)`
returns Variant, so the controller's three call sites use untyped `var x =` (the harnesses
already follow this pattern everywhere).

### Rendering smoke test — visual verification (Xvfb + software GL)

Headless runs (`--headless`, used by `m5_check.gd`) select Godot's **dummy**
rendering driver: the scene graph and the math are exercised, but **no pixels
are ever rasterized**. That catches structural/logic regressions but is blind
to the visual ones — materials that wash out, lighting that leaves planets
black, `ImmediateMesh` orbit lines that never draw, `Label3D` billboards that
don't face the camera, camera framing that clips everything, or a renderer that
silently falls back to dummy.

**This machine can render for real with no GPU and no display server.**
`xorg-server-xvfb` provides a virtual X display, and Mesa's **llvmpipe**
software rasterizer (already present via `mesa`/`libgl`) drives Godot's
`opengl3` backend (OpenGL 4.6 core). `game/tests/render_smoke.gd` loads
`SolarSystem3D.tscn`, lets the renderer draw, and captures the viewport to PNGs
in `/tmp/opencode/solvis-render/`: a default inner-system view (`solar_system.png`)
plus an Earth close-up (`earth_closeup.png`, camera parked ~50 units off Earth
so planets, billboarded labels and the Moon's geocentric orbit line are
resolvable at readable size — Earth reads ~78 px across there; at the default
framing planets are a few pixels' coloured dots, which is physically honest at
solar-system scale and the labels carry identification).

**Run:** the canonical command lives in **`AGENTS.md` §6** ("Visual gate") —
the harness docstring repeats it.

Requires only `xorg-server-xvfb` (the sole package this adds); `mesa`/`libgl`
supply llvmpipe. Exit 0 = both frames rasterized and saved. Inspect the PNGs by
eye (or with any image viewer) — automated pixel assertions are deliberately
kept light, since "looks right" is a human judgement.

**Why it earns its keep:** on its first run it surfaced visual defects the
45/45 headless suite could not see — planets rendering **black**, viewport
clearing to **grey** instead of black, and planets **sub-pixel** at the default
framing. All three were diagnosed 2026-12-29 with two one-off probes
(`game/probes/light_probe.gd`, `game/probes/bg_probe.gd` — kept, and re-runnable
on a real GPU to re-check the build quirks) and fixed in `solar_system.gd`
(D52): this build's shaded materials receive **no light at all** under any
`OmniLight3D` configuration, so planets render their palette albedo UNSHADED;
the grey clear is replaced by a `WorldEnvironment` black background (note: this
build's `background_mode` enum differs from upstream — `BG_COLOR` is 1 here, and
`BG_CLEAR_COLOR(0)` ignores `background_color`); and `SIZE_EXAGGERATION` went
20 → 50 with a new `MAX_RADIUS_UNITS = 100` cap plus a camera reframe that keeps
the Sun's disc fully in frame. Post-fix: `m5_check.gd` 46/46, both frames
verified by eye (black space, coloured planets, Sun complete, Moon orbiting
Earth on its geocentric line, labels readable in close-up). Orbit lines,
billboards and the geocentric Moon orbit rendered correctly from the start.
The harness is kept as a reusable visual gate for every rendering milestone.

## 9. Risks & mitigations

| Risk | Mitigation |
|------|-----------|
| API rate limits / outages | Aggressive caching, serialized requests + backoff, recorded fixtures, offline mode |
| Horizons ID quirks (Moon=301 not 400; bare numbers ambiguous) | Catalog-driven IDs; always validate `Target body name` in responses |
| `CENTER` syntax traps (`10`=Caussols site, need `@10`) | Encapsulated in one query-builder; covered by tests |
| Time-window param drift (`END_TIME`→`STOP_TIME`) | Encapsulated in `horizons.rs`; documented (D6/§3.6); covered by tests |
| CSV layout drift (expanded→compact 11-col) | Parser reads fixed cols 2..=7 with a lenient JD guard; fixture pinned to live format |
| gdext API churn | Pin crate versions (godot 0.5.6); follow official godot-rust template |
| `double-precision` Variant-layout panic | **Never enable** (D5); enforced by not listing the feature in any Cargo.toml |
| float32 precision at AU scale | Camera-relative rendering + f64 math |
| LEO spacecraft data volume | Mission-window lazy refinement |
| **Web export**: GDExtension native code can't run in a browser | Core crate is wasm-safe by design (feature-gated fs/net); future path = Godot's experimental WASM-GDExtension or a remote core; CORS policy of `ssd.jpl.nasa.gov` unverified — flagged, not blocking |
| Texture licensing | **Closed 2026-12-30** (D79): Solar System Scope set, CC BY 4.0, attributed in `game/assets/textures/CREDITS.md`; bodies without a map in the set fall back to procedural palette colours |

## 10. Changelog

| Date | Change |
|------|--------|
| 2026-12-28 | Initial plan. Live API reconnaissance (ID scheme, CENTER syntax, OBJ_DATA radii, CSV format, spacecraft IDs). User decisions D1–D4 recorded. Milestones M1–M10 defined; none started. |
| 2026-12-28 | **M1 complete.** godot-rust toolchain validated against Godot 4.8 (`api-custom-json`; `double-precision` removed after Variant-layout panic). Workspace scaffolded (core/gdext/cli) with `.cargo/config.toml` env wiring + vendored 4.8 API JSONs. `solvis-core` modules written (catalog, ephemeris, horizons, time, lib) — 9/9 tests green. Corrected CSV parser to the live compact 11-column layout (`$$SOE`/`$$EOE`, state in cols 2..=7). Fixed `END_TIME`→`STOP_TIME` (live-verified HTTP 400 on `END_TIME`). `solvis-cli` (Catalog/Obj/Fetch) + `solvis-gdext` (`SolvisBackend` via `#[init(val = Catalog::default_planetary())]`) build clean; `gdext_rust_init` exported. Godot `game/` project created; headless editor import registers the extension; headless run confirms `SolvisBackend` (catalog_count=12, real IDs incl. Moon=301/Earth=3134619) + J2000 round-trip. Decisions D5–D9 recorded. |
| 2026-12-28 | **M2 complete.** Live-API validation of client/parser/catalog. (1) JSON envelope: `extract_result` unwraps `{"signature":…,"result":"…"}` before CSV parsing (newlines unescaped); pinned by recorded fixtures. (2) `objdata.rs`: OBJ_DATA narrative parser (`parse_obj_data`→`BodyMeta`) — hand-rolled, no regex (WASM-safe); position-aware field matching; `~`/`+-` stripping; `e`/`E` exponents; signed spin rates (Venus retrograde); `target_matches` id validation tolerating the Sun's missing header; `Body::apply_obj_data`/`Catalog::apply_obj_data` merge without blanking. CLI `obj` subcommand (`--raw`). (3) `mbcatalog.rs`: `COMMAND=MB` fixed-width parser (827 entries) — header-derived column offsets (id/name/designation/aliases), spacecraft-name overflow handled, banner/trailer rows skipped, empty-name rows tolerated; `MbCatalogError::MissingHeader`. (4) `catalog.rs` id correction: EMB=**3**, Earth=**399** — classic `3134619` rejected live (out-of-bounds); Moon=301 (bare 400 = asteroid Ducrosa); heliocentric needs `CENTER=@10`. (5) `horizons.rs`: `catalog_listing()` builder + net-gated `fetch_mb_catalog`. (6) CLI `catalog --live` verifies all 12 curated ids against the live MB listing (all ok); `--mb` dumps rows for id discovery. (7) Fixtures: 10 offline tests (9 envelopes + MB catalog, byte-exact layout assertions). **21 unit + 10 fixture tests green** in default and `net,clock` configs; zero warnings (build+clippy). Findings §3.10–3.12 recorded. |
| 2026-12-28 | **M3 complete.** Core cache + interpolation. New modules: `model.rs` (`CacheKey` — id/center/start/stop/step, filesystem-safe `file_name()`, `from_request` rejects non-numeric commands via new `EphemerisError::NotAnId`; `EphemerisWindow` — sort/dedup samples, `state_at` via `interp::evaluate`; `StepPolicy`/`step_for_kind` — planets 1d, moons 1h, spacecraft 10m; `default_request` helper); `interp.rs` (`evaluate`: cubic Lagrange over the 4 bracketing samples with actual jd abscissae, binary-search placement, linear fallback for 2–3-sample grids, single sample verbatim, out-of-range clamped to edges — no extrapolation blowup); `cache.rs` (`MemoryCache` always/WASM-safe, `DiskCache` behind new **`fs`** feature — one pretty-JSON file per key, atomic temp+rename writes, corrupt files treated as misses; `encode_json`/`decode_json` free helpers for a future OPFS tier). `EphemerisRecord`/`StateVector` now `Copy + Serialize/Deserialize` for persistence. CLI `window` subcommand: miss→fetch→store, hit→reuse, prints midpoint interpolation sanity + `--at JD` state. Live verification: Moon 301 @1h (49 samples, JD 2461394.37 → \|r\|=1.474e8 km, \|v\|=30.92 km/s) and Earth 399 @1d (6 samples) — second run hits cache with identical output (JSON round-trip exact). Tests: 33 default + 3 fs-gated unit tests (cubic exactness on cubic data, cubic ≪ linear on Earth-like 1-day grid, edge clamping, small-grid fallback, Moon-fixture interpolation, cache round-trip/corruption/no-tmp-leftovers) + 10 fixture tests, all green in default and `net,clock,fs` configs; `cargo clippy --workspace --all-targets -D warnings` clean; `cargo check --target wasm32-unknown-unknown` clean (target installed). |
| 2026-12-28 | **M4 complete.** GDExtension adapter: async Horizons fetch worker + window/snapshot/state APIs on `SolvisBackend`. **(1) `worker.rs`** (new): one `std::thread` owning a tokio current-thread runtime + a single `HorizonsClient` + `Arc<DiskCache>`, plus `Arc<Mutex<VecDeque<JobEvent>>>` and `Arc<Mutex<HashMap<i64,EphemerisWindow>>>` (latest-window-per-id, D38). Main thread enqueues `Job{id,center,start_jd,stop_jd,step}` over an `mpsc` channel; the worker checks the shared map first (covering-window dedupe, D33), else disk-cache hit (refresh map), else fresh fetch (store + map-insert), then pushes `JobEvent::Ready{id}`/`Failed{id,message}`. **No cross-thread signal emission** — `Gd<T>` is `!Send` and `task::spawn`/`spawn_local` panic off the main thread (D30), so completion is *polled* via `WorkerHandle::drain_events` (surfaced as `poll_ready()`), not signalled (deviation from the §6 "signals" sketch). Horizons `start_time`/`stop_time` are calendar-datetime strings via new `JulianDate::to_calendar_dt()` (D32 — the live API silently rejects raw JD floats); mutex locks use poison-recovery. **(2) `lib.rs`**: helpers `default_cache_dir` (`$HOME/.cache/solvis`, D36), `kind_str` (snake_case), `opt_f64`/`color_for`/`rgb_dict`/`body_to_dict` (catalog dict uses **Body struct field names** `axial_tilt_deg`/`spin_period_hr`, not the old sketch's `axis_tilt`/`spin_period_h` — D40; `color` = nested `{r,g,b}` float dict, D37). `SolvisBackend` gains `worker` field (`#[init(val=worker::spawn(...))]`). Methods: `catalog()` (id-sorted `Array[Dictionary]`), `meta(id)` (sync catalog-field lookup + `found`, D34 — OBJ_DATA re-fetch deferred to M9), `request_window(ids,t0,t1,step)` (non-blocking enqueue, heliocentric `@10`, returns count), `poll_ready()` (`{id,ok,message}`), `window_snapshot(id)` (`{found,count,times,states,start_jd,stop_jd}`; `times`/`states` = `PackedFloat64Array`, 6 floats/sample), `state_at(id,jd)` (**singular** per-id cubic-Lagrange lookup from cached windows w/ disk fallback — **not** a fresh `TLIST` spot-query, D35 deviation). Param conversion uses `EngineFromGodot` (blanket over `FromGodot`); ids extracted via `Variant::try_to::<i64>`; containers pushed/inserted **by reference**, scalars by value. **(3) core**: `time.rs` `JulianDate::to_calendar_dt()` (+3 unit tests); `cache.rs` `DiskCache::load_latest_for_id` (+1 test, widest-window tie-break). **Verification**: `cargo build -p solvis-gdext` zero warnings; `solvis-core` **40 unit + 10 fixture** tests green (`net,clock,fs`); headless Godot 4.8 loads the `.so` and `game/scripts/main.gd` round-trips against **live Horizons** — Earth 399, J2000+1w @1d: 8-sample window (`states.len=48`), mid-window `state_at` → \|r\|≈1.47 AU, \|v\|≈30 km/s (real trajectory). GDScript notes: this build lacks `OS.get_ticks_msec()` (use `Time.get_ticks_msec()`); `Engine.get_frames_drawn()` stays 0 headless (no rendering) so wall-clock timeouts are required. |
| 2026-12-28 | **M5 complete.** Rendering pipeline, mock-first. New GDScript: `game/scripts/mock_ephemeris.gd` (analytic Kepler orbits at J2000 elements; `state_at`/`window`/orbit samplers mirror the backend `window_snapshot` layout — `times` + flat 6-float/sample `states` as `PackedFloat64Array` — colours mirror `color_for()`, D49), `game/scripts/interp.gd` (cubic-Lagrange port of `interp.rs`: exact on cubic data, ≪ linear on an Earth-like 1-day grid, edge clamping, small-grid fallback), and `game/scripts/solar_system.gd` + `game/scenes/SolarSystem3D.tscn`: 13 bodies as `SphereMesh` + billboarded `Label3D`; camera-relative `UniverseRoot` anchor (local pos = P_body − P_cam, f64 km → f32, D47); Sun `OmniLight3D` (`light_energy`, unbounded) + emissive UNSHADED sphere (D50); km→units (1e5) × exaggeration 20 clamped to ≥ 0.5 units (D48); `ImmediateMesh` LINE_STRIP orbit lines, 257 verts, closed — planets heliocentric, **Moon geocentric** (Earth-centred ellipse translated by Earth's current position; the heliocentric lunar path is an open ~700-unit epicycle), rebuilt in place via `clear_surfaces()` on camera moves (+ on time change for geocentric lines, D46). `run/main_scene` → SolarSystem3D.tscn (Main.tscn smoke test remains `--script`-runnable). **Verification**: `game/scripts/m5_check.gd` headless **45/45 pass** — interp exactness/≪linear/edge/small-grid (mirrors `interp.rs`), mock window shape + Earth 0.98–1.02 AU + Moon Earth-bound + geocentric orbit-line closure/scale, scene structure (13 bodies/labels/light, orbit meshes 1 surface/257 verts/closed seams, radius clamps, `focus_body` camera-relative invariant, `set_time_jd` travel). Decisions D46–D50 + a Godot 4.8 script-quirks row recorded in §2 (`for _ in` rejected, `deg_to_rad`, `%e` parse error, abstract `BaseMaterial3D`, int billboard enums w/o named constants, `clear_surfaces()`, no `MeshLine3D`, `light_energy`, `:=` can't infer through Variant, value types have no `.new()`). |
| 2026-12-28 | **M5 visual-verification harness** (D51): added `game/scripts/render_smoke.gd`, which renders `SolarSystem3D.tscn` through Godot's real `opengl3` backend under `xorg-server-xvfb` + Mesa **llvmpipe** software GL (no GPU/display server needed; `xorg-server-xvfb` was the only added package — `mesa`/`libgl` already supplied llvmpipe; GL 4.6 core engaged) and captures the viewport to `/tmp/opencode/solvis-render/{solar_system,earth_closeup}.png` — a default inner-system view plus an Earth close-up where planets/labels/the Moon geocentric orbit are resolvable. Run command, purpose and findings documented in §8 "Rendering smoke test". Exit 0 = both frames rasterized. First run surfaced three visual defects the 45/45 headless (dummy-driver) suite cannot see — planets render **black** (Sun light of D50 not visibly illuminating them despite correct palette colours), viewport clears to **grey** not black, and planets are **sub-pixel** at the default ~1800-unit camera framing; orbit lines, billboarded labels and the geocentric Moon orbit render correctly. Logged as §11 follow-ups. `m5_check.gd` remains the permanent headless gate; the smoke test is a complementary visual check. |
| 2026-12-29 | **Working instructions W1–W3 added** (§2): the Godot documentation has been cloned to `godot-docs/` (branch **4.8**, class refs in `classes/class_*.rst`, filenames lower-cased w/o underscores) — standing rule: look up any uncertain Godot class/method/property there (names/signatures/semantics/defaults), cross-check property/enum existence against the vendored `backend/godot-api/extension_api.json`, and let **runtime behaviour outrank the docs** (verify with a probe script, record the quirk — precedents `light_probe.gd`/`bg_probe.gd`, D52). Motivated by M5 having to guess API structures from memory, which cost several probe cycles in this divergent build. Pointer also added to the file header. |
| 2026-12-29 | **M6 complete.** Time system + UI panels. New GDScript: `game/scripts/time_model.gd` (1:1 port of `time.rs` civil-date conversions — Hinnant algorithms, JD constants, `to_calendar_dt` nearest-second rounding with an Euclidean day/time split; backend-free per D49's mock-first stance), `game/scripts/time_controller.gd` (JD sim clock: opens **paused at J2000**, `time_changed(jd)` → `SolarSystem3D.set_time_jd()`, speed ladder 1×…10⁷×, wall-clock realtime mode treating **UTC ≈ TDB** — ΔT ≈ 70 s ≈ 0.008° of Earth's orbit, below the sample-grid resolution, `VEC_DELTA_T` deferred, D54 closes the §11 item — D2-window clamping, emit-only-on-change discipline, silent `sync_jd()`), and `game/scripts/ui_time_panel.gd` (CanvasLayer HUD: date readout, Play/Pause, speed `OptionButton` — `item_selected` is index-based in 4.8, Realtime toggle disabling speed/pause, date picker + Enter-submit + Now, day-granular timeline `HSlider` over the 1960–2035 window; slider sync via `set_value_no_signal` because `Range.value_changed` fires on programmatic sets; UI-layer Gregorian range validation on top of the backend-parity parse). Decisions D53–D56 + a new script-quirks row recorded in §2 (`String.strip()` gone in 4.8 → `strip_edges()`; `@div`/`@mod` parse errors → hand-rolled `ediv`/`emod`; int `/`/`%` are C-style like Rust's i64). **Verification**: `game/scripts/m6_check.gd` headless **72/72** — time.rs unit-test mirror (Unix epoch, J2000 + known dates, 10 957-day offset, leap day, datetime midnight/time/pre-epoch cases, Euclid, parse failures), live-`SolvisBackend` cross-check (skips gracefully if the extension is not loaded), controller logic (pause/play, speed math, clamps, set_date, jump_to_now, realtime, sync_jd), panel handler wiring (play/speed/date/realtime/now/timeline + invalid-date status), and scene integration (clock paused at J2000, scrub flows into `_jd`, panel label follows); `m5_check.gd` unchanged **46/46**; `render_smoke.gd` re-run — both frames rasterize with the panel visible top-left (placeholder width fixed after the first capture showed it truncated). |
| 2026-12-29 | **M5 visual defects fixed** (D52). Diagnosed via two kept one-off probes (`game/scripts/light_probe.gd` sweeps light energy/range/attenuation/position; `game/scripts/bg_probe.gd` checks `Environment` background modes) and fixed in `game/scripts/solar_system.gd`: **(1)** black planets — this build's shaded-material path receives **zero light contribution** under every `OmniLight3D` config tested (energy 2–50, range 0/100/5000, attenuation 0/1, sphere distance 50–1000 u) while UNSHADED + emission render fine, so all bodies now render palette albedo **UNSHADED** (SunLight kept as semantic anchor + harness assertion); **(2)** grey background (default clear rgb 0.302) — added `WorldEnvironment` + `Environment` with black background; this build's `background_mode` enum is ordered differently from upstream (`BG_COLOR` = **1**, `BG_CLEAR_COLOR(0)` ignores `background_color` — probe-verified); **(3)** sub-pixel planets — `SIZE_EXAGGERATION` 20 → **50** (D48 revision) + new `MAX_RADIUS_UNITS = 100` cap (Sun unclamped would be 348 u, dwarfing Mercury's orbit; Moon renders 0.87 u, inside its 3.63 u geocentric ring) + default camera reframed `(0, 900, 1600)` → `(0, 600, 1290)` so the Sun disc sits fully inside the 60° FOV. `m5_check.gd` updated for the constants and grew an **Earth-inside-Moon-ring guard** (the ceiling on raising EXAG; fails past ~51): **46/46 pass**. `render_smoke.gd` re-run: both frames captured, verified by eye — black space, lit coloured planets, complete Sun, Moon orbiting Earth, readable labels in close-up; §11 follow-up closed. |
| 2026-12-29 | **Post-M6 restructure (D57–D59): Rust owns time + interpolation; `game/` split into app / tests / probes.** **(1)** `SolvisBackend` gains five **static** `#[func]` time conversions — `date_to_jd`/`jd_to_date`/`unix_to_jd`/`jd_to_unix`/`jd_to_datetime` (the M1 instance `jd_from_date`/`jd_to_date` replaced; statics spawn no worker and touch no cache); `time_model.gd` **deleted**. `time_controller.gd` rewritten around an **injectable time provider**: `backend_time_provider.gd` (runtime-`load()`ed only behind `ClassDB.class_exists("SolvisBackend")` — its bare global does not resolve otherwise — and never instantiated) vs `mock_time_provider.gd` (engine UTC `Time` API, W3-probe-verified — a different owner, not an algorithm copy, so D49 holds without duplicating the Rust civil-date code). Providers carry no `class_name`; the controller keeps the policy constants (`J2000 = 2451545.0` **noon** — midnight would break the M6 harness) + `date_to_jd`/`format_datetime` passthroughs that `ui_time_panel.gd` now uses via its `controller` ref. **(2)** `interp.gd` **deleted** (zero runtime consumers; `interp.rs` + `cargo test` own the algorithm, D58). **(3)** Split: `game/tests/` (m5_check, m6_check, render_smoke), `game/probes/` (bg_probe, light_probe); `main.gd` + `Main.tscn` **deleted** (coverage subsumed by m6 group (b) + the CLI — user decision). Harness retargets: m6 (a) tests the mock provider (−5 internal-helper checks: `days_from_civil`/`civil_from_days` ×2, `ediv`/`emod` ×3) → **67/67, 0 failed, 0 skipped**; (b) mock-vs-backend-provider agreement **without instantiation** (7 dates both directions + 91-day window sweep + datetime format + unix↔JD, one check, graceful skip); m5 drops the interp group + interp-in-mock check → **32/32**. Quirk re-confirmed: `:=` cannot infer through untyped members (`_provider.date_to_jd(…)` → Variant; three controller sites use untyped `var x =`). **Gates**: editor import 0 errors (class cache purged of `TimeModel`; providers anonymous); m5 **32/32**; m6 **67/67**; render_smoke **RENDER OK** (both frames); `cargo build -p solvis-gdext` clean; `solvis-core` **36 unit + 10 fixture** green. Bookkeeping note: §8/§10 above record m6 at 72/72 — the structural recount confirms 72 pre-restructure (the interim session log's "71" was a miscount). |
| 2026-12-29 | **M7 complete — camera rig** (D60–D63). New GDScript: `game/scripts/camera_rig.gd` (`class_name CameraRig`, Node3D) + `game/scenes/CameraRig.tscn` (rig + follow `Camera` + `FreeCamera`; fov 60 / near 0.05 / far 200 000) + `game/scripts/ui_camera_panel.gd` (CanvasLayer HUD mirroring the `ui_time_panel.gd` pattern: "Free camera" toggle, log10 distance slider 1→10 000 u, target readout; rig-driven widget sync via `set_value_no_signal()`/`set_pressed_no_signal()` per D56; distance slider locked in free mode through `Slider.editable` — `HSlider.disabled` does not exist in this build, probe-verified) and `game/tests/m7_check.gd` (**47 checks**, groups (a) rig structure/scene provider binding, (b) follow-snap + spring convergence onto a clock-drifted body, (c) smoothstep transitions landing then handing to the spring, (d) free-camera modes/movement/look-clamp/ESC, (e) scene integration incl. the m5 focus invariant through the rig + panel wiring, (f) scale at extremes — clamps, all-13-bodies snap exactness, far-plane coverage, Pluto+10 000 u local-position sanity). Rig: follow springs toward `body + view_dir·distance` (critically damped ω 8, semi-implicit Euler, dt clamped 1/30; **stepable** `step_follow`/`step_transition` for harness determinism); animated focus transitions = smoothstep 0.8 s then spring handoff — `focus_body` stays **instant snap** (m5 invariants), animation is the rig-level `follow_body(id, distance, animated)`; free camera = WASD (60 u/s, Shift ×10) / mouse look (±89° pitch clamp), spot/orientation inheritance on switch, ESC release hatch. Coupling: `camera_moved(pos)` (fires only on actual movement, ≥ 1e-6) → scene re-anchor; injected `Callable(scene, "_state_units")` body provider — the rig never learns about ephemeris/time. `solar_system.gd` integration: rig built in `_build()`, `active_camera()` accessor replaces `get_node("Camera")`, `_orbit_nodes` **translate by −Δ** on camera moves (not re-sample; geocentric lines re-bake on `set_time_jd` only, D62). `m5_check.gd` retargeted to the rig (`active_camera()`, new "CameraRig child present" check) → **33/33**; `render_smoke.gd` now captures **3 views** including a new `earth_follow.png` (rig-driven follow view through the real GL backend, 1.96% lit). **Gates**: editor import 0 errors; m7 **47/47, 0 failed**; m5 **33/33**; m6 **67/67** (exit 0 — the pre-existing ObjectDB leak warning traces to m6's own never-treed unit-test nodes, unrelated to M7); render_smoke **RENDER OK** (3 frames); `cargo build -p solvis-gdext` clean; `solvis-core` **36 unit + 10 fixture** green. New quirks row in §2: `.normalized()` not a const expression; `Range`/`HSlider` has no `disabled` (`Slider.editable` is the user-lock); `Input.mouse_mode` setter no-op headless; `InputEventMouseMotion.relative` is Vector2; `Basis.from_euler` default order 2 = intrinsic YXZ; `look_at` fails on position == target or ∥ up. |
| 2026-12-29 | **M8 complete — object management UI + spacecraft** (D64–D67). **(1)** **Ephemeris provider interface** formalised (§11 open item closed): `SolarSystem3D` talks only to an injected provider (`_init(provider = null)`; zero `Mock.*`/`SolvisBackend` references left in scene code) — `catalog_ids`/`catalog_view`/`state_at`/`window` (`{found, count, times, states, start_jd, stop_jd}` snapshot layout)/orbit geometry (`has_orbit_line`/`is_geocentric`/`orbit_parent`/`orbit_line_points`)/layer+metadata (`layer_of`/`body_name`/`color`/`is_star`/`radius_km`/`has`) — implemented identically by `mock_ephemeris_provider.gd` (default; wraps the Mock statics + holds ONE Mock instance for the lazy `window(id)` cache; unknown ids → zeros/empty, never crash) and `backend_ephemeris_provider.gd` (opt-in; M8 mission ops `meta`/`request_window`/`poll_ready`/`window_snapshot`/`backend()`; catalog cached at `_init` — synchronous, no network, D34; `EXTERNAL_COLOR` palette for catalog-external ids; `float_or_zero` static helper for `Option<f64>` nil per D39). Backend wire dicts are normalised **by the provider** (`state_at` dict → `PackedFloat64Array[6]`) so scene indexing is source-agnostic; position chain = backend provider (if a session exists and `has(id)`) → scene provider (the `_static_states` idea dropped as dead weight). **(2)** **Backend session never auto-selected** (D65 — deliberate deviation from the post-M6 restructure's auto-select stance): `SolvisBackend.new()` spawns the Horizons worker eagerly (`#[init]`), so the scene builds synchronously on mock (D49 holds **even with the extension registered**); the session is materialised only on user add-by-ID opt-in via `scene.ensure_backend_provider()`, under D57 load discipline (runtime `load()` behind a `ClassDB.class_exists("SolvisBackend")` guard; no bare `SolvisBackend` identifier in any script that must parse without the extension). **(3)** **Mission-window lazy fetching** (D66): `request_mission_window(id, t0, t1, step)` enqueues + tracks `_pending_fetches`; `_process()` drains `poll_ready()` every frame **main-thread only** (D30 — worker `Gd<T>` is `!Send`, no cross-thread signals) → fetch-only `mission_finished(id, ok, message)`; panel status set synchronously from `add_body_from_meta()`'s bool; camera focuses on ok; step OptionButton "1d"/"1h"/"10m" follows M3 `StepPolicy`; blank StartEdit JD = now, blank Days = 7. **(4)** `ui_object_panel.gd` (D67): code-built `CanvasLayer` HUD anchored bottom-right (M6/M7 precedent — untyped `scene` injected before `add_child`, `_`-prefixed widget members for harness access): three layer checkboxes (all default ON — pinned `button_pressed = true` **before** wiring `toggled`, D56) → `set_layer_visible(layer, on)` hides bodies+labels+orbit nodes together; search LineEdit + ItemList catalog browser (metadata = id; click → `focus_body` + info line; case-insensitive name/id substring filter — handler consumes the **signal argument** since `text_changed` does not fire on programmatic sets in this build, probed 2026-12-29); add-by-ID row (empty/non-integer gates run **before** any backend opt-in; `meta(id)` found-check catches the 400-is-asteroid trap; nil radius clamps to `MIN_RADIUS_UNITS`; re-adds refused); mission-window row (StartEdit/DaysEdit/StepButton/Fetch). Public M8 scene API: `sim_jd()`/`body_ids()` (sorted)/`has_body()`/`layer_of_body()`/`catalog_entries()`/`set_layer_visible()`/`add_body_from_meta()`/`ensure_backend_provider()`/`backend_provider()`/`request_mission_window()`. Orbit lines stay mock-provider-rendered by default; backend `orbit_line_points` is a provisional nearest-sample resample of the cached window — real backend orbit lines deferred to M9/M10 (§11). **Verification**: `game/tests/m8_check.gd` **113/113, 0 failed, 0 skipped** — (a) mock provider interface conformance, (b) live backend provider (meta found-traps incl. Moon=301 vs the 400-asteroid, catalog shape, disk-cache Earth window `state_at`/`window_snapshot` — offline-safe, layer mapping), (c) scene+panel integration (no implicit backend session, layer toggles via API **and** checkbox wiring, search filter + selection focus, add-by-ID validation, meta pipeline incl. the nil-radius clamp, public API surface), (d) mission-window flow (lazy idempotent `ensure`, panel add 400→not-found / 301→already-rendered, disk-cache-covered J2000+6d@1d fetch settles within the frame budget, camera handoff on success, backend-served Earth state differs from mock Kepler at ~1500 units heliocentric). **Gates**: editor import 0 errors; m5 **33/33**; m6 **67/67**; m7 **47/47**; render_smoke **RENDER OK** (3 views); `cargo build -p solvis-gdext` clean; `solvis-core` **36 unit + 10 fixture** green. New quirks in §2: `OptionButton` has no `get_selected_index()`/`item_text()` — the `selected` property + `get_item_text()` (docs-verified); `LineEdit.text_changed` silent on programmatic sets (probe; unlike the D56-class `value_changed`/`toggled` which fire); `CheckBox.button_pressed` starts FALSE despite `toggle_mode` defaulting true; `:=` inference through provider calls failed again (third time across M8). |
| 2026-12-29 | **Repo hygiene pass 2: `LICENSE`, pinned toolchain, gate script, gdextension release key, `.editorconfig`.** **(1)** `LICENSE` added — MIT, matching `backend/Cargo.toml`'s `license` field, copyright Nico Borgsmüller 2026. **(2)** `backend/rust-toolchain.toml` pins `channel = "1.98.1"` + components `rustfmt`/`clippy` + target `wasm32-unknown-unknown` (the toolchain the D5/D6-validated build was developed on; fresh machines auto-install on first cargo run). **(3)** `scripts/check.sh` — executable mirror of AGENTS.md §6: runs every gate in order (build → clippy → test → wasm → editor import → m5–m8 → render smoke), collects per-step pass/fail, exits non-zero on any failure; `--skip-render` for the slow visual step. First full run exposed a cargo-clippy quirk: the `-D warnings` flag **must** follow a `--` separator — cargo-clippy 0.1.98 forwards a bare `-D` to its internal `cargo check`, which rejects it (AGENTS.md §6 now carries the `--` form + note; historical changelog lines cite the bare form). Suite then fully green: 10/10 gates. **(4)** `game/solvis.gdextension`: `linux.release.x86_64` now points at `target/release/libsolvis.so` instead of the debug build (feature-tag key semantics per `gdextension_file.rst` — the stock release engine binary was silently loading the debug `.so`); release build produced and verified (6.3 MB). AGENTS.md §6 wording updated. **(5)** `.editorconfig` codifies existing conventions: Rust/TOML/shell = 4 spaces (rustfmt's hard rule), GDScript/GDShader = tabs (Godot default); Godot-managed files and the byte-exact fixtures are deliberately exempt. Repo maps in AGENTS.md §2 + PLAN.md §5 updated; README mentions the one-command suite. **(6)** **godot-docs restore command documented as shallow** (AGENTS.md §3 note + `.gitignore` comment): `git clone --depth 1 -b 4.8 …`. Verified empirically — the command clones cleanly (branch 4.8, tip `d9f779c`, 1113 class refs, 458 MB, `--is-shallow-repository` = true) and the local copy is in fact already a depth-1 shallow clone (~209 MB pack + ~249 MB worktree ≈ 459 MB); the previously documented plain clone would pull the repository's full history (years of docs) for a snapshot. `git fetch --unshallow` noted for the rare case history is needed. |
| 2026-12-29 | **User-reported polish pass: ecliptic-frame cameras, size-aware focus, EMB de-selectable, unclipped labels** (D68–D71). Four user-reported issues fixed. **(1) Tilted cameras** — root cause: the scene's ecliptic **is** the scene X–Y plane (mock orbits live in it; z = out-of-plane) while Godot's up convention is +Y, a direction *in* that plane; the rig aimed with `Vector3.UP` and used the +Y-based YXZ `from_euler` for free-cam orientation, tilting every view against the orbital plane. `camera_rig.gd` now works in the **ecliptic frame**: `ECLIPTIC_UP := (0,0,1)` is the up reference for all aiming (`look_at(body, ECLIPTIC_UP)`); every follow session snaps its view direction to a constant **20° elevation** over the ecliptic, azimuth preserved (`_snap_to_follow_elevation`; `DEFAULT_VIEW_DIR` re-baked as the flat-azimuth literal `(0.7656, 0.5463, 0.3420)`); the free camera's basis is hand-derived (`fwd`/`up`/`right` from ecliptic yaw/pitch, `Basis(right, up, −fwd)`, det +1) with mode-switch continuity re-expressed as `yaw = atan2(fwd.y, fwd.x)` / `pitch = asin(fwd.z)` (±89° clamp), and WASD movement is **floor-projected** to the ecliptic plane (first-person ground-walk; `atan2`/`asin` dump-verified, W2). **(2) Focus inside the Sun** — `focus_body(id)` landed the camera at distance 0 (on/inside the body, m5/m7 encoded "local ~0"); it now lands at `max(radius × 4, 20 u)` from the body's rendered radius (Sun → 400 u, Jupiter → ~140 u, Earth/Moon → 20 u floor) — always **outside** the sphere; rig API unchanged (rig-level distance 0 still rides). Camera-panel readout: "Following Earth — at 20.0 u". **(3) EMB selectable** — the Earth–Moon barycenter (id 3) is a reference point, not a body: dropped from `Mock.ORDER` (13 → 12 rendered/listed) and `Catalog::default_planetary()` (12 → 11); `BodyId::EMB` stays (objdata tests / MB catalog), so `meta(3)` → `found:false` closes add-by-ID too; mock `BODIES[EMB]` kept as harmless data. **(4) Labels clipped inside spheres** — the `+Y` offset (r + 0.5) put labels sideways in screen space under depth occlusion (the Moon case); labels now sit at `(0, 0, r + 2.0)` along the **ecliptic normal** (body bases are identity) with `no_depth_test = true` (dump-verified present in this build's `Label3D`, W2). **Harnesses retargeted**: m5 §5 focus invariant → standoff + outside-sphere + 20° elevation (34/34); m7 (b) snap asserts the elevation/azimuth snap, (d) free-cam group rewritten for the ecliptic frame (floor-walk z ≡ 0, yaw/pitch extraction, ±89° → ecliptic-normal pitch), (e)#2/#5 focus-at-20-u + slider/label sync (55/55 — plus a **latent harness bug fixed**: `_test_extremes()` was called *without* `await` although it awaits `process_frame` internally, silently abandoning its last two checks — unawaited async calls in `--script` SceneTree runs drop the coroutine tail); m8 counts 13→12 (mock) / 12→11 (backend) + explicit "EMB not selectable / meta(3) not found" assertions (115/115). **Gates**: editor import 0 errors; m5 **34/34**; m6 **67/67**; m7 **55/55**; m8 **115/115**; render smoke **RENDER OK** (3 frames, labels verified clear of spheres by eye); `cargo build -p solvis-gdext` + `cargo test --workspace` green; clippy clean; wasm check clean. |
| 2026-12-29 | **Camera-feel follow-up: 35° follow elevation + full-3D flight camera** (D72, revises D68). User follow-up to the tilt fix: steeper follow tilt, and WASD that moves in height like a flight camera. `camera_rig.gd`: `FOLLOW_ELEVATION_DEG` 20° → **35°**; `DEFAULT_VIEW_DIR` re-baked at 35° elevation (`(0.6666, 0.4762, 0.5736)` = flat azimuth (0.35, 0.25) raised, pre-normalized literal per the const rule); `move_free` **drops the floor projection** — `delta = basis·input`, full 3D flight along the view direction, so a pitched-up W climbs out of the ecliptic plane (the old ground-walk zeroed the z component and made straight-up/down look walk nowhere). m7 (d) retargeted: continuity + mouse-look + clamp checks unchanged, floor-walk asserts replaced by a flight-climb check (pitch +0.25 rad → W gains z ≈ +14.8 u at 60 u/s); m5's elevation assert is const-driven and adapts. Backend untouched. **Gates**: editor import 0 errors; m5 **34/34**; m7 **55/55**; render smoke **RENDER OK**; full `scripts/check.sh` green. |
| 2026-12-29 | **Label legibility + Voyager-1 follow fix** (D73–D74). Two user findings. **(1) Big-planet labels barely visible** — every label was a fixed 0.64-u-tall text next to spheres up to 100 u. Label text now **scales with the body**: `pixel_size = max(0.02, r × 0.008)` at font_size 32 → height max(0.64, 0.256 × r) (Sun ≈ 25.6 u, Jupiter ≈ 9 u, floor for tiny bodies). Placement also fixed: D71's fixed ecliptic-normal offset reads "up" only in ECLIPTIC_UP-aimed views; in the steep opening framing (screen-up ≈ +Y, in-plane) +Z projects screen-**DOWN** and labels sank into the sphere's bottom edge — new `_place_labels()` offsets each label along the **active camera's screen-up** (`global_basis·(0,1,0)`) by `r + max(LABEL_STANDOFF, text_h)`, fired at the end of `_build()` and from `_on_camera_moved`. Verified by eye: Sun name clears the sphere in the wide view, Earth/Moon names clear in the follow view. **(2) Voyager 1 "jumps but doesn't follow, shows no target"** — mock `VOYAGER1 := -31`, a **negative** id, while rig + HUD tested parked-vs-target with `follow_id < 0` / `>= 0`: -31 read as parked → `step_follow` early-returned (jump-only, no spring) and the HUD printed "parked (no target)". Fix: `NO_FOLLOW_TARGET := -1` sentinel compared with `==`/`!=` everywhere (rig: declaration, `set_mode`, `snap_camera_to`, `step_follow`, `_process`; `ui_camera_panel.gd` via `CameraRigScript.NO_FOLLOW_TARGET`). Harnesses: m5 label-scale asserts (Sun > 10 u, Moon == 0.64 u floor) → **36/36**; m7 (b) spring tracks a drifted -31 body + (e) panel names "Voyager 1", never "parked" → **58/58**; m8 **115/115**; render smoke **RENDER OK**; full `scripts/check.sh` green. Backend untouched. |
| 2026-12-29 | **M9 complete — robustness** (D75–D77). **(1) Rate-limit backoff + timeouts (D75)**: new pure `RetryPolicy` in `solvis-core/src/horizons.rs` — data + fns only, **no `net` gate, WASM-safe by construction** (D4): 4 attempts, 500 ms base doubling to an 8 s cap; `status_wait` retries 429/5xx (honouring `Retry-After` seconds, **clamped to the cap** so a long server cool-down can never wedge the single serial worker, D30) and treats every other non-success as permanent; exhausted attempts surface as the new pure `EphemerisError::HttpStatus(u16)` (exists in every build — bare `u16`, no reqwest dependency). The `net`-gated `HorizonsClient::fetch` became a retry loop over the policy — transport errors (connect/timeout/reset) back off exponentially — and gained the timeouts the pre-M9 client lacked entirely (**connect 15 s / whole-request 60 s**; a hung endpoint used to be able to wedge the worker thread forever). `with_retry_policy()` for tuning/tests. Policy unit-tested **ungated** (3 new tests: backoff growth+caps, status classification, Retry-After honour+clamp — they run under every feature config). **(2) Source surfacing (D76)**: `JobEvent::Ready` carries `WindowSource {Map, Disk, Fetch}` — the worker already knew which leg of map → disk → fetch served the window; `poll_ready()` dicts gain the `source` key (`"map"`/`"disk"`/`"fetch"`, `""` on failure). `solar_system.gd` passes it through `mission_finished(id, ok, message, source)` (`r.get("source", "")` — harness fakes may omit it). `ui_object_panel.gd`: a `disk`-source success reads "served from the offline disk cache" instead of implying a live fetch; a **failed** refresh whose body still has a cached window (`window(id)["found"]`) reports "live update failed — the body still uses its cached window" rather than implying the body is dead. **(3) Progress indicator (D77)**: the worker has no partial-progress channel across the thread boundary (D30), so the panel's `ProgressBar` is **indeterminate** (a determinate fill would be a lie) — hidden while idle, shown while jobs fly, driven by the new scene `fetch_progress(pending)` signal (emitted on every in-flight-count change: each submit + each non-empty drain) + `pending_fetch_count()` accessor. **(4) D34 re-scoped M9 → M10**: the deferred async OBJ_DATA re-fetch needs kind/color defaults `BodyMeta` lacks; M10's texture pass is the natural consumer (§2 note + §11). **New gate** `game/tests/m9_check.gd` **36/36, 0 skipped** — (a) a scripted `FakeBackend` injected into the scene (no extension, no network, fully deterministic): bar lifecycle across three jobs (submit → drain), disk-source reporting, cached-window fallback vs plain failure, provider-chain switch (fake Earth at 1496 u), failed fetch doesn't steal camera focus, exact signal accounting (6 emissions = 3 submits + 3 drains); (b) live session (graceful skip without the extension): a fresh session serving the recorded Earth fixture reports `source: "disk"`, the identical repeat request dedupes from the shared map and reports `"map"`, snapshot/`state_at` wire shapes pinned as a regression. `scripts/check.sh` + AGENTS.md §6 gate lists extended (m5–m9; 11 steps). **Gates**: editor import 0 errors; m5 **36/36**; m6 **67/67**; m7 **58/58**; m8 **115/115**; m9 **36/36**; render_smoke **RENDER OK** (3 views); `cargo build -p solvis-gdext` + clippy + wasm clean; `solvis-core` **43 unit** (40 prior + 3 new retry-policy) + 10 fixture green; full `scripts/check.sh` **11/11**. New build quirk recorded: `String(int)` is not a constructor in this build — use `str()` (m9 harness, first parse error). |
| 2026-12-29 | **User-reported HUD polish: anchored panels + un-clipped status text** (D78). Two user-reported UI issues fixed. **(1) Panels didn't track the window on resize** — all three HUD panels were placed by one-shot `position` assignments computed from the startup viewport size, so they drifted from their corners whenever the window was resized. They are now **anchored**: time panel top-left (anchors (0,0) + 16px offsets), camera panel bottom-left (anchors (0,1)–(0,1), `offset_top −150`), object panel bottom-right (anchors (1,1)–(1,1), `offset_left −300` / `offset_right −16` → fixed ~285px column, `offset_top −380`). A `Control` under a `CanvasLayer` resolves anchors against the viewport (probe-verified: `probes/anchor_probe.gd` — parent area == viewport; anchored rects re-resolve on resize), so the panels hug the corners with no resize handlers; the original margins/offsets are kept, so visual placement is unchanged (render-smoke frames verified by eye — panels in corners, camera/time panels pixel-identical to before). **(2) Bottom-right status text cut off past the screen edge** — the object panel's status/catalog labels had no width bound, so long warnings (e.g. "Live update failed for ID … — the body still uses its cached window") stretched the column past the viewport right edge. Both labels are now `AUTOWRAP_WORD_SMART` + `custom_maximum_size = (280, −1)` (−1 = unbounded height; 0 clamps to zero height — probed), wrapping inside the fixed column. A follow-up measurement probe (`probes/panel_layout_probe.gd`, real `SolarSystem3D` layout) then showed the bottom-anchored container grows **downward** from its pinned top — a 6-line status (480px of content) overflowed the 380px rect by 100px below the screen — so `ui_object_panel.gd::_process` lifts `offset_top` to −content_height while content exceeds the rect (bottom edge stays pinned at viewport height) and snaps back to `PANEL_MIN_HEIGHT` once content fits again (rect-based hysteresis keeps the settled state stable). **Gates**: editor import 0 errors; m5 **36/36**; m6 **67/67**; m7 **58/58**; m8 **115/115**; m9 **36/36**; render smoke **RENDER OK** (3 frames; HUD verified by eye — wrapped status fully on-screen); full `scripts/check.sh` **11/11** green. Two kept probes added to `game/probes/`: `anchor_probe.gd` (anchor semantics, bottom-panel growth direction, resize tracking) + `panel_layout_probe.gd` (real-scene panel layout, worst-case status re-pin). New quirks recorded in AGENTS.md §4 (bottom-anchor growth direction + re-pin pattern; `custom_maximum_size` y=0 semantics; viewport-size setter timing in `--script` harnesses). |
| 2026-12-30 | **M10 complete — polish** (D79–D83). **(1) Texture asset pass (D79)**: Solar System Scope texture set sourced + licence-verified — 10 CC BY 4.0 maps (2048×1024: sun/mercury/venus/earth/moon/mars/jupiter/saturn/uranus/neptune) in `game/assets/textures/` with attribution in `game/assets/textures/CREDITS.md` (source + license + link, as CC BY 4.0 requires); lookup via `texture_key` (body name lowercased = the backend catalog's key) → `res://assets/textures/<key>.jpg`; bodies without a map in the set (Pluto — the SSS dwarf-planet maps are "fictional" variants only — and spacecraft) keep the procedural palette colour (D3 fallback), never an invented map. SphereMesh UV/pole facts probe-verified first (`probes/sphere_probe.gd`, W3): UVs generated, u runs 0..1 around the pole axis. **(2) Catalog bake + tilt/spin (D80)**: `Catalog::default_planetary()` bakes OBJ_DATA-derived radius/axial-tilt/spin per body via `baked_body(...)`; `apply_obj_data` keeps its never-blanks discipline. GDScript composes per-body orientation — `align_basis = Rx(90°+tilt)` maps the mesh pole onto the tilted spin axis `(0, −sin t, cos t)`; spin rides on top as `Basis(spin_axis, TAU·dir·fposmod(|turns|, 1.0))` (f32-safe fold, no blowup at 2035; `spin_hr == 0` → no spin; negative spin = retrograde, so Venus/Uranus tilt>90°+negative spin self-cancel — documented, no special-casing). Body nodes now carry non-identity bases → **labels reparented** from body nodes to `_universe_root` (a child's local position would rotate with the parent's spin basis), positioned by `_place_labels()` in root space at the end of every refresh. **(3) Sun glow (D81)**: `game/shaders/sun_glow.gdshader` — unshaded spatial ShaderMaterial (this build lights nothing — D52), emissive core + fresnel rim, opaque by design (no transparent-pass sorting artifacts), `hint_default_white` sampler so an untextured Sun degenerates to palette colour with zero branching; `SunLight` OmniLight3D kept as the semantic anchor (m5 asserts it). Build quirk: in a spatial shader `COLOR` is a fragment *input* — assigning it fails with the misleading "Constants cannot be modified"; the writable output is `ALBEDO` (AGENTS.md §4). **(4) Async OBJ_DATA re-fetch (D82, closes D34's M9→M10 re-scope)**: worker `Job::ObjData`/`JobEvent::ObjData` — `request_obj_data(id)` enqueues, worker validates `target_matches` + rejects empty metadata (asteroid-400 shape; Voyager −31), **EMB id 3 refused at submit** (barycentre ≠ body, D71-consistent); `poll_ready()` dicts gain a `kind` discriminator (`"window"`/`"objdata"`; objdata success carries name/radius_km/axial_tilt_deg/spin_period_hr/`source:"fetch"`, failures arrive as `"window"` — GDScript disambiguates by `_pending_objdata` membership). Scene: `request_physical_data(id)` (null + `has_method` guards — m9's FakeBackend predates the API), `physical_data_settled` signal, `pending_objdata_count()`; panel add-by-ID `found:false` auto-fires the fetch (status keeps the "not found" phrase — m8 holds), settle handler add-or-updates the body (meta omits `kind` — provider decides layer via `layer_of` fallback; colour from `bp.color(id)`; name "ID %d" fallback). Orbit lines re-baked on `mission_finished` ok via `_orbit_points` — backend provider first when it has a cached window (**native cadence**, planets 1d/moons 1h, closes §11's "backend orbit lines" item), else scene provider; `saw_window`-gated `fetch_progress` keeps m9's exactly-6 count. **(5) Display HUD (D83)**: `ui_display_panel.gd` anchored top-right (only free corner, D78) — linear size multiplier on the exaggerated radius with MIN/MAX clamps (not the sketch's log slider), label/orbit checkboxes AND-composed with per-layer visibility; defaults pinned before wiring (D56/D67). **Verification**: m8 grew 115 → **139/139** (24 M10 checks: EMB-3 submit refusal, OBJ_DATA-announced add, not-found→fetch flow + `pending_objdata_count()==1`, scripted `ObjDataFake` end-to-end with radius math pinned — 1200 km → 0.6 u, 2000 km → 1.0 u); m5 **36/36**, m6 **67/67**, m7 **58/58**, m9 **36/36** unchanged; render_smoke **RENDER OK** — 3 views verified by eye (textured Earth/Moon/Sun, glow rim, top-right HUD); editor import 0 errors (10 textures imported); `cargo build`/`test`/clippy/wasm clean; full `scripts/check.sh` **11/11**. README status rewritten (M1–M10 complete); §5 tree + §9 risk row + §11 open items closed. New AGENTS.md §4 entry: spatial-shader `COLOR`-is-input / `ALBEDO`-is-output gotcha. |

## 11. Open items / future work

- [x] Copy this file to `/data/code/Games/solvis/PLAN.md` when implementation begins. *(Done.)*
- [x] **M5 visual follow-ups** — **resolved 2026-12-29** (D52 + §10 changelog + §8 "Rendering
      smoke test"): (a) black planets — diagnosed as this build's shaded materials receiving no
      light at all (probe-verified); planets now render UNSHADED palette albedo; (b) grey
      background — fixed with a `WorldEnvironment` black `BG_COLOR` (this build's enum puts
      `BG_COLOR` at 1); (c) sub-pixel planets — `SIZE_EXAGGERATION` 20 → 50 + `MAX_RADIUS_UNITS`
      cap + camera reframe, with a new `m5_check.gd` guard pinning the Earth-inside-Moon-ring
      ceiling. Both smoke-test frames verified by eye; harness kept as the standing visual gate.
- [ ] Verify `ssd.jpl.nasa.gov` CORS headers (needed for any future Web/WASM path).
- [x] **ΔT handling for real-time mode** — **resolved 2026-12-29** (D54): real-time mode tracks
      the system wall clock as UTC and treats **UTC ≈ TDB** (ΔT ≈ 70 s at this epoch → ~0.008° of
      Earth's orbital position error, far below the 1-day planet / 1-hour Moon sample-grid
      resolution); the `VEC_DELTA_T` correction is deferred until a use case demands sub-minute
      precision.
- [x] **Source & license-check SVS texture set during M10** — **resolved 2026-12-30** (D79):
      Solar System Scope set, **CC BY 4.0**, sourced 2048×1024; attribution ships in
      `game/assets/textures/CREDITS.md` (source + license + link, per the licence's terms).
      No Pluto/spacecraft maps exist in the set → those bodies keep the procedural palette
      colour (D3 fallback) rather than shipping an invented map.
- [x] **Backend orbit lines (M10 — re-scoped from "M9/M10"; M9 shipped robustness instead)** —
      **resolved 2026-12-30** (D82): `backend_ephemeris_provider.orbit_line_points` now returns
      the cached window's samples at **native cadence** (planets 1d / moons 1h per M3's
      `StepPolicy`; the `n` argument is ignored — the window's own spacing is authoritative);
      the scene re-bakes orbit lines on `mission_finished` ok via `_orbit_points` (backend
      provider first when a window is cached, else the scene provider).
- [x] **Async OBJ_DATA re-fetch (M10 — re-scoped from M9, D34)** — **resolved 2026-12-30**
      (D82): worker `Job::ObjData` + `poll_ready` `kind` discriminator; add-by-ID `found:false`
      auto-fires `request_physical_data(id)`, and the settle handler add-or-updates the body
      with the fetched radius/tilt/spin (kind/colour use the agreed defaults: provider-decided
      layer via `layer_of` fallback, palette colour, "ID %d" name fallback). EMB id 3 refused
      at submit (barycentre ≠ body).
- [ ] Optional future: `EPHEM_TYPE=SPK` kernel mode for arbitrary user ranges; light-time
      ("seen position") rendering; dwarf planets beyond Pluto.
- [x] Formalise the **ephemeris provider interface** (`state_at(id, jd)` + `window(id)`,
      `window_snapshot` layout): a thin backend adapter so `SolarSystem3D` can swap
      `mock_ephemeris.gd` → live `SolvisBackend` data without touching scene code (extends
      D49 to the backend path; natural fit for M8's mission-window lazy fetching).
      — **Resolved 2026-12-29** (D64 + §10 changelog): `SolarSystem3D` talks **only** to an
      injected provider — `mock_ephemeris_provider.gd` (default, wraps the Mock statics) and
      `backend_ephemeris_provider.gd` (opt-in) implement `state_at(id, jd)` + `window(id)`
      (snapshot layout) + catalog/geometry/layer methods with identical shape; scene code
      holds no `Mock.*`/`SolvisBackend` references and the swap is pure provider injection.
      The backend session is **never auto-selected** (D65 — `SolvisBackend.new()` spawns the
      worker eagerly) and is materialised only on user add-by-ID opt-in; M8's mission-window
      lazy fetching (D66) rides on top of it.