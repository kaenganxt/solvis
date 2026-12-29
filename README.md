# Solvis

Solar system visualization with **Godot 4.8** (GDScript frontend) and a **Rust**
backend (GDExtension), rendering real planetary/moon/spacecraft trajectories from
the NASA JPL Horizons API — any time between 1960–2035, real-time or sped up,
with the camera following any object or free-roaming.

**Status:** milestones M1–M8 complete (core ephemeris pipeline, GDExtension
adapter, rendering, time system + UI, camera rig, object management). M9
(robustness) and M10 (polish, texture pass) outstanding. Linux only for now;
`solvis-core` is kept WASM-safe for a future web path.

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
live Horizons data is opt-in per object via the in-game "add by ID" panel — the
backend session never auto-starts (PLAN.md D65).

All verification gates (backend tests, headless checks, visual smoke test) run
with one command: `./scripts/check.sh` — see AGENTS.md §6–§7.

## Docs

- [`PLAN.md`](PLAN.md) — canonical status file: decisions (D1–D67), Horizons API
  reconnaissance, architecture, milestones, changelog, open items.
- [`AGENTS.md`](AGENTS.md) — working rules (W1–W3), Godot 4.8 engine quirks,
  hard constraints, build & verification commands. **Read this before changing
  code** — this build deviates from upstream Godot documentation in many ways.