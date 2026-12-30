# Solvis

Solar system visualization with **Godot 4.8** (GDScript frontend) and a **Rust**
backend (GDExtension), rendering real planetary/moon/spacecraft trajectories from
the NASA JPL Horizons API — any time between 1960–2035, real-time or sped up,
with the camera following any object or free-roaming.

**Status:** milestones M1–M10 complete — core ephemeris pipeline, GDExtension
adapter, rendering, time system + UI, camera rig, object management, robustness
(retry/backoff, progress UI), and polish: Solar System Scope texture set
(CC BY 4.0, `game/assets/textures/` + `CREDITS.md`), axial tilt + spin, Sun
glow shader, and the display-options HUD (size multiplier, label/orbit
toggles). Linux only for now; `solvis-core` is kept WASM-safe for a future
web path.

## Quick start

```sh
# Build the GDExtension library consumed by game/solvis.gdextension
cd backend && cargo build -p solvis-gdext

# Editor import pass (registers the extension — required before any headless
# run, see AGENTS.md §6), then launch the game:
godot --headless --editor --path game --quit
godot --path game
```

The scene runs on a built-in mock ephemeris (analytic Kepler orbits) by default;
live Horizons data is opt-in per object via the in-game search & add panel
(D84 — results appear while typing; D85/D86 — a query that misses the
local catalog opts in to the backend and warms the full ~825-body
Horizons listing, disk-cached so later queries serve it offline) — the
backend never auto-starts at launch (decision D65, `docs/decisions.md`).

All verification gates (backend tests, headless checks, visual smoke test) run
with one command: `./scripts/check.sh` — see AGENTS.md §6–§7.

## Docs

- [`docs/architecture.md`](docs/architecture.md) — goal, repository layout,
  system architecture, GDExtension API, Godot-side design, verification, risks.
- [`docs/decisions.md`](docs/decisions.md) — the decision record (D1–D83,
  stable numbers cited across the repo).
- [`docs/horizons-api.md`](docs/horizons-api.md) — NASA JPL Horizons API
  reconnaissance: the load-bearing traps every backend workaround encapsulates.
- [`CHANGELOG.md`](CHANGELOG.md) — milestone history (M1–M10) + full change log.
- [`PLAN.md`](PLAN.md) — future improvements / open items (all milestones
  complete).
- [`AGENTS.md`](AGENTS.md) — working rules (W1–W3), Godot 4.8 engine quirks,
  hard constraints, build & verification commands. **Read this before changing
  code** — this build deviates from upstream Godot documentation in many ways.