# AGENTS.md — Solvis

Operational guide for anyone (agent or human) working in this repository.

**Document ownership** — the documents divide the knowledge base; none
duplicates another:

| Content | Lives in |
|---|---|
| Goal, repository layout, architecture, GDExtension API, Godot-side design, verification write-up, risks | `docs/architecture.md` |
| Decision record (D1–D96, stable numbers cited across the repo) | `docs/decisions.md` |
| NASA JPL Horizons API reconnaissance (load-bearing traps + fixtures) | `docs/horizons-api.md` |
| Milestone history + change log | `CHANGELOG.md` |
| Future improvements / open items | `PLAN.md` |
| Working rules (W1–W3), Godot 4.8 engine quirks, hard constraints, build & verification commands | **this file** |

When you discover a new engine quirk → record it in §4 below (add a CHANGELOG.md
line only if it changed milestone behaviour). When you make a new design
decision → add a row to the `docs/decisions.md` table (next free `D` number).

## 1. Project in one paragraph

Solar system visualization: **Godot 4.8** (GDScript — rendering, time, camera, UI)
+ a **Rust backend** compiled as a GDExtension (`libsolvis.so`), streaming real
trajectory data from the NASA JPL Horizons API. The scene runs by default on a
mock ephemeris (analytic Kepler orbits, J2000 elements); live data is opt-in per
object. Details: `docs/architecture.md` (goal §1, architecture §3, GDExtension
API §4, Godot-side design §5); decisions: `docs/decisions.md`; API traps:
`docs/horizons-api.md`.

## 2. Repository map

```
solvis/
├── backend/           Rust workspace (solvis-core / solvis-gdext / solvis-cli)
│   ├── .cargo/config.toml   godot-rust env wiring → vendored 4.8 API dumps
│   ├── rust-toolchain.toml  pinned toolchain (1.98.1 + rustfmt/clippy + wasm)
│   ├── godot-api/           extension_api.json + gdextension_interface.json
│   └── target/              build artifacts (untracked)
├── game/              Godot 4.8 project
│   ├── scenes/        SolarSystem3D.tscn, CameraRig.tscn
│   ├── scripts/       app code only (D59)
│   ├── tests/         m5/m6/m7/m8/m9/m11_check.gd + render_smoke.gd (the gates)
│   ├── probes/        bg_probe.gd, light_probe.gd, anchor_probe.gd,
│   │                  panel_layout_probe.gd, sphere_probe.gd (kept diagnostics)
│   ├── assets/        textures/ (Solar System Scope set, CC BY 4.0 + CREDITS.md)
│   └── shaders/       sun_glow.gdshader (Sun glow, unshaded spatial)
├── docs/              architecture.md / decisions.md / horizons-api.md
├── scripts/           check.sh — all verification gates in one command (§6)
├── .github/workflows/ build.yml — CI: full gate suite + Linux x86_64 export (D102)
├── godot-docs/        local Godot 4.8 docs reference (untracked, 459 MB)
├── CHANGELOG.md       milestone history + change log
└── PLAN.md / AGENTS.md / README.md / LICENSE / .editorconfig / .gitignore
```

Annotated file-level tree: `docs/architecture.md` §2.

## 3. Working rules (W1–W3)

| # | Rule | Details |
|---|------|---------|
| W1 | **Look up the Godot API — don't guess** | The Godot documentation is cloned at **`godot-docs/`** (git branch **4.8** — an exact match for this engine). Before using any Godot class, method or property you are not certain about, read the local class reference: `godot-docs/classes/class_<name>.rst` — 1113 files auto-generated from the 4.8 engine sources, filenames lower-cased with underscores stripped (`OmniLight3D` → `class_omnilight3d.rst`, `StandardMaterial3D` → `class_standardmaterial3d.rst`). Workflow guides live under `godot-docs/tutorials/`. This rule exists because M5 had to guess API structures from memory/older versions, and guessing is expensive in this build (see §4 + D52). |
| W2 | Cross-check exact names against the build dump | `backend/godot-api/extension_api.json` (vendored 4.8 dump) is authoritative for which properties/enums **exist** in this build — but it carries names/types only, no defaults or semantics; use `godot-docs` for those. |
| W3 | Runtime beats docs when they disagree | This build deviates from documented 4.8 behaviour in ways the docs cannot show (§4 catalogue; D52). When docs and observed behaviour conflict, the runtime is right: verify empirically with a small probe script (precedents: `game/probes/light_probe.gd`, `game/probes/bg_probe.gd`; run pattern in §6) and record the quirk here in §4. |

`godot-docs/` is **untracked** (~459 MB restored: ~209 MB pack + ~249 MB
worktree). If it is missing on a fresh checkout, restore it with a **shallow**
clone — `--depth 1` fetches only the 4.8 branch tip (the docs are a snapshot;
a plain clone would pull the repository's full history — years of docs — for
nothing):

`git clone --depth 1 -b 4.8 https://github.com/godotengine/godot-docs godot-docs`

(If history is ever needed inside `godot-docs/`: `git fetch --unshallow`.)

## 4. Godot 4.8 quirks (this build — probe-verified)

Consolidated catalogue of every known deviation between this Godot 4.8 Arch build
(`4.8.stable.arch_linux.6b1d9928d`) and upstream documentation/older versions.
Every entry was found by probing (W3) and cost real debugging cycles — check
here before writing GDScript against "what the docs say".

### GDScript parser & language

- `for _ in N` is **rejected** — `_` is not a loop-variable name; use a real
  name. Same class: **`pass` is a reserved keyword** (4.8 docs keyword table:
  keywords cannot be identifiers) — `var pass := …` is a parse error
  ("Expected variable name after \"var\""); found in the D85 live probe,
  2026-12-30.
- `deg2rad()` does not exist → **`deg_to_rad()`**.
- `%e` / `%.3e` are **parse errors** — only `%f` / `%.3f` / `%d` / `%s`.
- `String.strip()` **does not exist** (removed after deprecation) → `strip_edges()`.
- `@div` / `@mod` Euclidean operators are **parse errors**; int `/` truncates toward
  zero and `%` takes the dividend's sign (C-style, same as Rust's `i64`) — hand-roll
  `ediv`/`emod` when Euclidean semantics are needed.
- **Any method call** (`.normalized()` etc.) is not a constant expression in a
  `const` initializer — bake pre-computed literals.
- **`String(int)` is not a constructor** — parse error ("No constructor of
  "String" matches the signature "String(int)""). Use `str(42)` (found in
  m9_check.gd, 2026-12-29).
- **Calling an `async` function without `await` silently abandons its tail** —
  it runs to the first `await` and suspends forever (empirically verified:
  `m7_check.gd` called `_test_extremes()` — which awaits `process_frame`
  internally — unawaited, so its last two checks never ran and the harness
  still reported success). In `--script` SceneTree harnesses, every async test
  function must be `await`ed at the call site.
- `:=` **cannot infer** through Variant/Dictionary access or untyped members
  (`_provider.date_to_jd(…)` → Variant). Spell the type
  (`var x: PackedFloat64Array = …`) or use untyped `var x =`.
- Value types (`Vector3` etc.) have **no `.new()`** — bare constructor syntax.
- `BaseMaterial3D` is **abstract** — instantiate `StandardMaterial3D`.
- `Basis.from_euler(Vector3(pitch, yaw, 0))` default order 2 = intrinsic **YXZ**
  (yaw +90° → forward `(-1,0,0)`; FPS convention — mouse look subtracts both deltas).

### Control & signal behaviour

- `Range.value_changed` and `Button.toggled` **do** fire on programmatic sets —
  sync widgets with `set_value_no_signal()` / `set_pressed_no_signal()` (D56).
- `LineEdit.text_changed` does **not** fire on programmatic `text` assignment —
  handlers must consume the **signal argument**; harnesses drive it via `ui.call()` (D67).
- `CheckBox.toggle_mode` defaults to `true` but `button_pressed` starts **FALSE** —
  a default-on widget must be pinned before wiring its signal (D67).
- `OptionButton` has **no `get_selected_index()`** and no `item_text()` — the
  accessor is the **`selected` property**; the text getter is `get_item_text()`.
  `item_selected` carries the **index** (D56).
- `HSlider` / `Range` has **no `disabled`** property (only `BaseButton` does) —
  `Slider.editable` (`false` = value changeable only via code) is the Range-family
  user-lock switch.
- `Label3D.billboard` / `BaseMaterial3D.billboard_mode` are **int enums**
  (0=Disabled, 1=Enabled, 2=Y-Billboard) with **no named constants**.
- **Anchors under a `CanvasLayer` resolve against the viewport** — a `Control`
  whose parent is a `CanvasLayer` has `get_parent_control()` == null and
  `get_parent_area_size()` == viewport size, so anchor 1.0 = the viewport edge
  and anchored rects **re-resolve on every resize** (probe-verified:
  `probes/anchor_probe.gd`). Anchor the HUD panels to corners instead of
  one-shot `position` assignments, which freeze at startup coordinates and
  drift when the window is resized (D78). `_process` **does** fire on
  `CanvasLayer` nodes (probe-verified).
- **Bottom-anchored containers grow DOWNWARD** — a `Container` with
  `anchor_top = anchor_bottom = 1.0` pins its **top** edge at
  `viewport_height + offset_top`; when the content exceeds
  `offset_bottom − offset_top` the control's height becomes the content height
  and the overflow falls off the **bottom** of the screen (probe `anchor_probe.gd`
  [2c]). To keep the bottom edge pinned while content grows (e.g. an autowrapping
  status label), lift the top edge in code: `offset_top = -get_minimum_size().y`
  — the re-pin pattern in `ui_object_panel.gd::_process` (D78), with rect-based
  hysteresis so the settled state doesn't oscillate.
- **`Label.custom_maximum_size` y = 0 clamps the height to ZERO** — 0 is a real
  limit, not "unbounded"; use `-1` for unbounded (`Vector2(280.0, -1.0)` +
  `autowrap_mode = TextServer.AUTOWRAP_WORD_SMART` wraps a label inside a capped
  width and grows it to fit — the HUD overflow guard, probe-verified, D78).
- **Hidden children contribute to NEITHER a container's minimum size NOR its
  layout** (tree-probe-verified: a `visible = false` child with
  `custom_minimum_size` leaves `VBoxContainer.get_minimum_size()` untouched;
  OUTSIDE the tree every reading is (0,0) — the probe must attach to the root
  and let layout settle). The D84 add-results `ItemList` hides while idle, so
  the object panel keeps its 380px baseline (D78's re-pin keys off
  `get_minimum_size()`) until results appear. Related probe fact:
  `String.is_valid_int()` accepts negatives (`"-31"` → true) and a leading
  `+` (`"+31"` → true) — the D84 bare-id resolution leans on it.

- **`Label.font_size` is THEME-only in this build** — direct assignment is
  rejected for BOTH int and float ("Invalid assignment of property or key
  'font_size'"), and `set_theme_font_size` does not exist on Label either;
  `font_size` appears in `extension_api.json` only as a theme font size
  (`class_Label_theme_font_size_font_size`). Use
  `add_theme_font_size_override("font_size", n)` (found in the 2026-12-31
  glyph probe, D97).
- **`Font.has_char()` UNDER-reports glyph coverage** — the theme font reports
  the in-use ⚠ (U+26A0) as "missing" while a rasterized frame draws it fine
  (font fallback chain); ⏳ (U+23F3) and 🗑 (U+1F5D1) render the same way.
  W3 applies: when picking UI glyphs, verify against an ACTUAL rendered frame
  (xvfb + llvmpipe, `root.get_texture().get_image()`), not `has_char`.
- **ScrollContainer's scroll modes are int enums** — `horizontal_scroll_mode` /
  `vertical_scroll_mode` (`ScrollContainer.SCROLL_MODE_DISABLED` = 0); there
  is no boolean `horizontal_scroll_enabled`. A ScrollContainer with a fixed
  `custom_minimum_size` is also how a content-GROWING VBoxContainer gets a
  fixed footprint (D97's roster rows window — a bare VBoxContainer's
  `get_minimum_size()` grows with its children and lifts the panel).

### 3D & rendering deviations

- Shaded materials receive **zero light contribution** under *every* `OmniLight3D`
  configuration tested (energy 2–50, range 0/100/5000, attenuation 0/1, sphere
  distance 50–1000 units), while UNSHADED and emission render fine — planets
  therefore render their palette albedo **UNSHADED**; `SunLight` is kept as the
  semantic "the Sun emits light" anchor (D52).
- The default viewport clear is **grey** (rgb 0.302), not black.
- `Environment.background_mode` enum order differs from upstream: **`BG_COLOR` = 1**
  here, and `BG_CLEAR_COLOR(0)` ignores `background_color` — a `WorldEnvironment`
  with mode 1 + black color gives true space black (D52).
- `OmniLight3D` uses **`light_energy`** (not `energy`).
- **`MeshLine3D` does not exist** — orbit lines are `ImmediateMesh`
  `PRIMITIVE_LINE_STRIP` (D46).
- `ImmediateMesh` has **`clear_surfaces()`** (not `clear()`); re-adding surfaces
  appends a second one — rebuild in place.
- `Node3D.look_at` **fails** when position == target or the direction is parallel
  to up — guard both (`camera_rig.gd::_aim_at_body` is the precedent).
- **Spatial shaders: `COLOR` is a fragment INPUT, not an output** — writing
  `COLOR` in `fragment()` fails with the misleading *"Constants cannot be
  modified"* (the canvas_item intuition "COLOR is the colour output" does not
  hold for `shader_type spatial`; there `COLOR` is `in vec4`, passed through
  from `vertex()`). The writable colour output is **`ALBEDO`** (`out vec3`);
  with `render_mode unshaded` the albedo *is* the final colour
  (`sun_glow.gdshader` is the precedent; docs agree — the error message
  misleads, so this lands here as a look-up-first trap).
- Headless runs use Godot's **dummy** rendering driver — they never rasterize a
  pixel and are blind to visual bugs; use the render-smoke harness (§6) for those.

### Input & headless runtime

- `Input.mouse_mode` **setter is a no-op headless** (reads back VISIBLE/0) —
  never gate on it in harnesses.
- `InputEventMouseMotion.relative` is a **Vector2**.
- This build has **no `OS.get_ticks_msec()`** — use `Time.get_ticks_msec()`.
- `Engine.get_frames_drawn()` stays **0** headless (no rendering) — wall-clock
  timeouts are required, not frame counts.
- **Viewport-size setter is inert until the tree is up** — in `--script`
  SceneTree probes/harnesses, `root.size = Vector2(...)` only takes effect
  after `add_child` + `await process_frame`; setting it before leaves layout
  measured against the 64×64 headless default (probe `anchor_probe.gd` /
  `panel_layout_probe.gd` order around this).
- **Headless teardown can SIGSEGV *after* the harness verdict** — m8_check.gd
  (the heaviest harness: ~5 full scenes + HUDs, all freed on exit) exits 139
  on ~40–80% of runs under high machine load even though every check passed
  and `ALL CHECKS PASSED` was printed (measured 2026-12-30: **6/10 segfaults
  on a clean checkout** vs 8/10 with local changes under the same load — same
  order of magnitude, so pre-existing and load-dependent, not a regression;
  the crash vanishes under gdb — a timing race in engine cleanup; the
  backtrace is symbol-less because Arch's godot binary is stripped).
  Consequence: for the m*_check harnesses **the verdict is the marker line,
  not the exit code** — `scripts/check.sh` treats "nonzero exit +
  `ALL CHECKS PASSED`" as a pass (noted in the log); `FAILURES PRESENT` /
  timeout / no marker still fails the gate. Don't chase teardown crashes as
  regressions in harness edits — re-run on an idle machine to confirm.
- **The headless *editor* teardown races the same way — SIGABRT after a
  completed import** — `godot --headless --editor --path game --quit`
  finishes the scan (both `[ DONE ]` phases print) and can then die with
  exit **134** + `ERROR: Parameter "singleton" is null. at: is_cmdline_mode
  (editor/editor_node.cpp:6811)` — a shutdown-time query of the torn-down
  EditorNode singleton. Same family as the m8 race above; load-dependent;
  measured 2027-01-02 on **both** the Arch and the official 4.8-stable
  binaries (1-in-3 official runs; found by simulating the CI runner — the
  first CI run died earlier, on Godot staging, and never reached it).
  Consequence: `step_import` in check.sh uses the same marker verdict as
  `run_godot_gate` — nonzero exit after the `loading_editor_layout` `[ DONE ]`
  is a pass (noted in the log); no marker = a real mid-scan failure.

## 5. Hard constraints (never violate)

Short form with references; the full rationale lives in `docs/decisions.md`
(D-numbers) and `docs/horizons-api.md`.

1. **Never enable the `double-precision` godot-rust feature** (D5) — the 4.8 Arch
   runtime is single-precision; enabling it triggers a fatal Variant-layout
   self-check panic at load time.
2. **Exactly one exported symbol** — `gdext_rust_init` (D7); classes register
   inside init via `classdb_register_extension_class2`.
3. **No Godot API off the main thread; no cross-thread signal emission** (D30) —
   the Horizons worker is a plain `std::thread` with its own tokio
   current-thread runtime (`Gd<T>` is `!Send`; `task::spawn`/`spawn_local` panic
   off the main thread). Completions are *polled* via `poll_ready()`, drained
   main-thread only, every frame.
4. **The backend session is never auto-selected, never preloaded** (D65) —
   `SolvisBackend.new()` spawns the Horizons worker eagerly. Materialise it only
   on user opt-in (`scene.ensure_backend_provider()`), via runtime `load()` behind
   a `ClassDB.class_exists("SolvisBackend")` guard (D57). No bare `SolvisBackend`
   identifier in any script that must parse without the extension registered.
5. **Scene code talks only to the injected ephemeris provider** (D64) —
   `solar_system.gd` holds zero `Mock.*`/`SolvisBackend` references; the mock
   provider is the default (D49 mock-first).
6. **Rust owns time conversions and interpolation** (D57/D58) — calendar/unix/JD
   conversions exist only as static `#[func]`s on `SolvisBackend` (`date_to_jd`,
   `jd_to_date`, `unix_to_jd`, `jd_to_unix`, `jd_to_datetime`), and Lagrange
   interpolation only in `solvis-core/src/interp.rs` + `cargo test`. No GDScript
   ports of either.
7. **Horizons API traps are load-bearing** (`docs/horizons-api.md`) — Moon=**301** (bare
   `400` is asteroid *Ducrosa*), heliocentric needs `CENTER=@10` (bare `10` is the
   Caussols observatory site), the window param is `STOP_TIME` (not `END_TIME`),
   the VECTORS CSV is a compact 11-column layout, and `OBJ_DATA` physical data
   lives in the narrative text. Never trust hardcoded IDs: catalog-driven +
   `Target body name` validation.
8. **`solvis-core` stays WASM-safe** (D4) — `net`/`clock`/`fs` behind features,
   no regex in core parsers; verify with the wasm check in §6.
9. **Directory discipline** (D59) — `game/scripts/` = app code only;
   `game/tests/` = the verification gates; `game/probes/` = kept diagnostics.
   UI panels are code-built `CanvasLayer` HUDs (no scene files for them).

## 6. Build & verification

### Build the backend

```sh
cd backend
cargo build -p solvis-gdext     # debug .so → backend/target/debug/libsolvis.so
```

The `.cargo/config.toml` env wiring points godot-rust at the vendored 4.8 API
dumps automatically (D6). `game/solvis.gdextension` loads the library via
`res://`-relative paths with both `linux.debug.x86_64` (→ `target/debug`, used by a
debug editor build) and `linux.release.x86_64` (→ `target/release`, used by the
stock release engine binary — feature-tag semantics per
`gdextension_file.rst`; D9 recipe).

### Frontend gates (run after any change under `game/` or `backend/`)

```sh
# 0. Editor import pass — REQUIRED before headless runs after adding/removing
#    files under game/ (registers the extension; D9):
godot --headless --editor --path game --quit

# 1. Headless structural gates (exit 0 = every check passed)
timeout 60  godot --headless --path game --script res://tests/m5_check.gd  # rendering/math structure
timeout 60  godot --headless --path game --script res://tests/m6_check.gd  # time system + UI
timeout 60  godot --headless --path game --script res://tests/m7_check.gd  # camera rig
timeout 180 godot --headless --path game --script res://tests/m8_check.gd  # object panel + providers
timeout 180 godot --headless --path game --script res://tests/m9_check.gd  # robustness: progress UI + source plumbing
timeout 180 godot --headless --path game --script res://tests/m11_check.gd # real-data-first: window policy + backend-mode gating
```

Under high machine load the engine's headless *teardown* can SIGSEGV after the
verdict is printed (exit 139 despite `ALL CHECKS PASSED` — pre-existing race,
§4). Run by hand, the marker line is the verdict; `scripts/check.sh` carries
the same rule for its m5–m11 steps (nonzero exit + marker = pass, noted) and
for the editor-import step, whose teardown race aborts with exit 134
(`Parameter "singleton" is null`) after the import completes (§4).

### Visual gate (real rasterization — Xvfb + Mesa llvmpipe, no GPU needed)

```sh
LIBGL_ALWAYS_SOFTWARE=1 xvfb-run -a -s "-screen 0 1600x900x24" \
  godot --path game --display-driver x11 --rendering-driver opengl3 \
  --script res://tests/render_smoke.gd
```

Captures three viewports to `/tmp/opencode/solvis-render/*.png`; exit 0 = all
frames rasterized. Inspect by eye — automated pixel assertions are deliberately
light ("looks right" is a human judgement). Requires `xorg-server-xvfb` (llvmpipe
comes from `mesa`/`libgl`). The same invocation pattern runs the kept probes:
`--script res://probes/light_probe.gd` / `--script res://probes/bg_probe.gd`.

### Rust gates

```sh
cd backend
cargo test --workspace                                       # unit + fixture tests
cargo clippy --workspace --all-targets -- -D warnings        # zero warnings is the standing bar
cargo check -p solvis-core --target wasm32-unknown-unknown   # WASM-safety (D4; default features)
cargo run -p solvis-cli -- --help                            # backend pipeline w/o Godot
                                                             # (fetch / obj / catalog / window)
```

**Clippy quirk (verified 2026-12-29):** the `--` separator before `-D warnings`
is load-bearing — cargo-clippy 0.1.98 forwards a bare `-D` to its internal
`cargo check` invocation, which rejects it (`unexpected argument '-D'`).
Lint flags must go after `--`. (Older CHANGELOG.md lines cite the bare
form; the `--` form is the one that actually runs.)

Offline tests use the recorded fixtures in `backend/solvis-core/fixtures/`
(byte-exact live responses); the `net`/`clock`/`fs` features gate the live paths.

### One command

`./scripts/check.sh` runs every gate above in order (build → clippy → test →
wasm → editor import → m5–m11 → render smoke), collects pass/fail per step, and
exits non-zero if anything failed. `--skip-render` omits the visual gate. Before
the frontend gates it also seeds the m8/m9 disk-cache gate fixture — the recorded
Earth J2000 window (`game/tests/fixtures/cache/`, under the exact
`CacheKey::file_name()` m9's exact-key disk hit needs) — into
`$HOME/.cache/solvis` **copy-if-missing** (D104), so the offline disk-cache
gates are reproducible on a fresh checkout. CI (`.github/workflows/build.yml`,
D102) runs this same suite on push/PR and, gated on it, exports the Linux
x86_64 executable (release GDExtension staged at `game/libsolvis.so` → the
exporter packages it next to the game). The script is the executable mirror of
this section — when a command changes here, change it there too.

## 7. Definition of done (per change / milestone)

The standing gate set every milestone (M1–M11, `CHANGELOG.md`) was closed with:

1. Editor import pass: **0 errors**.
2. All `m*_check.gd` gates: **exit 0**.
3. `render_smoke.gd`: **RENDER OK** (all frames, verified by eye).
4. `cargo build -p solvis-gdext`: **zero warnings**; `solvis-core` tests green;
   clippy clean; wasm check clean when core changed.
5. Record the outcome: a `CHANGELOG.md` line; new decisions → `docs/decisions.md`
   table; new engine quirks → §4 here.
6. **Commit** the finished change — house-style message (imperative subject,
   `D`-number reference, paragraphed body); don't push unless explicitly asked.
