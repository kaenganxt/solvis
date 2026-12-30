# Solvis — Project Plan

> **Status: all milestones (M1–M10) complete** — 2026-12-28 → 2026-12-30.
> Working directory: `/data/code/Games/solvis`.
>
> This file now holds **future improvements only**. Everything else was
> relocated on 2026-12-30 (docs reorganisation after the milestones closed):
>
> | Content | Lives in |
> |---|---|
> | Goal, repository layout, system architecture, GDExtension API, Godot-side design, verification, risks | `docs/architecture.md` |
> | Decision record (D1–D83, stable numbers cited across the repo) | `docs/decisions.md` |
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
