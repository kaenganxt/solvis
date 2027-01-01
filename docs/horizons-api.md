# NASA JPL Horizons API — reconnaissance findings

Verified live against `https://ssd.jpl.nasa.gov/api/horizons.api` on
2026-12-28 (recorded in `CHANGELOG.md`, M1–M2). These findings are
**load-bearing for the backend design** (AGENTS.md §5, constraint 7): every
trap below is encapsulated in `solvis-core` and pinned by recorded fixtures
(`backend/solvis-core/fixtures/`, byte-exact live responses). Do not "simplify"
a workaround without re-verifying against the live API.

(Reorganised out of PLAN.md §3 on 2026-12-30; content unchanged.)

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
   `solvis-cli catalog --live` against the 827-entry listing. See `CHANGELOG.md`, M2 line.)*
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
   (calendar `YYYY-MM-DD` or JD strings). **⚠️ Datetime format (verified live 2026-12-30)**: the
   space-separated form `YYYY-MM-DD HH:MM:SS` is now **rejected** (*"INPUT ERROR in VLADD … Too
   many constants"*); the wire accepts **ISO-T** `YYYY-MM-DDTHH:MM:SS` or **date-only**
   `YYYY-MM-DD`. `solvis-core::horizons` emits `stop_time` via `JulianDate::to_horizons_dt()`
   (ISO-T, D89); `to_calendar_dt()` (space-separated) is the HUD display form only and never goes
   on the wire.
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
13. **⚠️ Window refusals are ALL-OR-NOTHING, and the envelope pairs `error` with `result`**
    (verified live 2026-12-31 against MMX −239): a VECTORS window whose `START_TIME` precedes
    the target's ephemeris availability is refused **WHOLESALE** — the post-bound part is NOT
    served. MMX launched 2026-10-19 19:41:03 UTC; its ephemeris availability starts
    **2026-OCT-19 19:42:09.1824 TDB** (mission narrative: tracking data through Dec 6, 2026,
    prediction thereafter — December windows serve fine). A window of Oct 10 → Oct 24 (the
    14-day grid cell the app requests for a sim date of Oct 20) returned BOTH fields:
    `{"error":"No ephemeris for target \"MMX (spacecraft)\" prior to A.D. 2026-OCT-19 19:42:09.1824 TDB",
    "result":"<mission narrative — no $$SOE block>"}` — a `result`-only read reports `NoDataBlock`
    and swallows the reason; the `error` field IS the reason AND the availability bound. Handling
    (D100): `horizons::envelope_error` extracts it into the `NoDataBlock`/`MissingResult` Display
    (surfaced in panel/CLI messages); `horizons::availability_bound` parses the bound (hand-rolled,
    no regex — D4) and the worker clamps the window start to bound + 60 s and retries once
    (disk-checked first — zero-network revisits). Date-only windows inherit the trap: a `START_TIME`
    at 00:00 of the launch DAY is still refused (the bound is 19:42). A window entirely before
    availability cannot clamp (start would sit past stop) and fails with the API's text.
    **The refusal has a MIRROR image at the END of availability** (verified live 2027-01-01,
    same target): a window whose `STOP_TIME` exceeds availability ends is refused with
    `{"error":"No ephemeris for target \"MMX (spacecraft)\" after A.D. 2027-JAN-16 00:01:09.1843 TDB",
    "result":"<narrative — no $$SOE block>"}` — MMX's trajectory files end 2027-Jan-16
    (`OEM_P_s261019_e261221_n00000-n0013`), so December-2026 grid cells reaching into
    January fail (user report 2027-01-01). Handling (D101): `availability_bound` parses BOTH
    markers ("prior to" → the START edge, "after" → the STOP edge — `AvailabilitySide`), and
    the worker's clamp-retry is a bounded loop: each refusal clamps ONE edge (start + 60 s,
    stop − 60 s — the margin keeps the clamp inside the bound on the whole-second wire,
    symmetric), every candidate disk-checked first. A cell can STRADDLE both bounds (a 365 d
    tier-2 cell around MMX's window: starts months before launch, ends months past the
    files) — two refusals, two clamps, one landing (probe-verified live: [Oct 19 19:43,
    Jan 15 19:43] at 1 d cadence). A window entirely outside availability cannot clamp
    (the clamped edge crosses the other one) and fails with the API's text — before launch
    OR after the files end. The API clips samples to its own grid: a clamped stop of
    `2027-01-16T00:00:09` at 1 h cadence lands its last sample at Jan 16 00:00 — still
    inside the bound.

