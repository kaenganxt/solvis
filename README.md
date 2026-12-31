# Solvis

Solar system visualization with **Godot 4.8** (GDScript frontend) and a **Rust**
backend (GDExtension), rendering real planetary/moon/spacecraft trajectories from
the NASA JPL Horizons API — any time between 1960–2035, real-time or sped up,
with the camera following any object or free-roaming.

**Status:** milestones M1–M11 complete — core ephemeris pipeline, GDExtension
adapter, rendering, time system + UI, camera rig, object management, robustness
(retry/backoff, progress UI), polish (Solar System Scope texture set CC BY 4.0,
`game/assets/textures/` + `CREDITS.md`; axial tilt + spin; Sun glow shader;
display-options HUD), and real-data-first: the Horizons backend is the default
source from startup, with automatic speed-tiered window fetching bounded by
the on-disk cache. Linux only for now; `solvis-core` is kept WASM-safe for a
future web path.

## Quick start

```sh
# Build the GDExtension library consumed by game/solvis.gdextension
cd backend && cargo build -p solvis-gdext

# Editor import pass (registers the extension — required before any headless
# run, see AGENTS.md §6), then launch the game:
godot --headless --editor --path game --quit
godot --path game
```

On launch the scene fetches the default 12-body set (planets + Moon +
Voyager 1) from the live Horizons API through the GDExtension backend,
automatically and lazily: playback speed picks the fetch tier, and every
request is served from the on-disk cache whenever an equivalent window was
already fetched (D93/D94 — the same (instant, speed) always yields identical
request bounds). Bodies whose data does not cover the current instant are
hidden with a ⚠ marker until their window lands (D95); the object panel
lists the scene's bodies with per-layer filters and removal (D96). Without
the compiled extension the scene falls back to a built-in mock ephemeris
(analytic Kepler orbits) and says so in the status line. Search & add still
works for any body (D84–D87; a query that misses the local catalog warms
the full ~825-body Horizons listing, disk-cached for offline reuse).

All verification gates (backend tests, headless checks, visual smoke test) run
with one command: `./scripts/check.sh` — see AGENTS.md §6–§7.

## Docs

- [`docs/architecture.md`](docs/architecture.md) — goal, repository layout,
  system architecture, GDExtension API, Godot-side design, verification, risks.
- [`docs/decisions.md`](docs/decisions.md) — the decision record (D1–D96,
  stable numbers cited across the repo).
- [`docs/horizons-api.md`](docs/horizons-api.md) — NASA JPL Horizons API
  reconnaissance: the load-bearing traps every backend workaround encapsulates.
- [`CHANGELOG.md`](CHANGELOG.md) — milestone history (M1–M11) + full change log.
- [`PLAN.md`](PLAN.md) — future improvements / open items (all milestones
  complete).
- [`AGENTS.md`](AGENTS.md) — working rules (W1–W3), Godot 4.8 engine quirks,
  hard constraints, build & verification commands. **Read this before changing
  code** — this build deviates from upstream Godot documentation in many ways.