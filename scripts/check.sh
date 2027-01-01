#!/usr/bin/env bash
#
# Solvis verification gates — AGENTS.md §7 "definition of done" in one command.
# Every gate runs; results are collected and summarized; exit 0 only if all
# passed. The commands below mirror AGENTS.md §6 — keep both in sync.
#
# Usage: ./scripts/check.sh [--skip-render | --help]

set -u

usage() {
  cat <<'EOF'
Usage: ./scripts/check.sh [options]

Runs the full Solvis verification suite (AGENTS.md §6–§7):
  1. backend:  build the GDExtension, clippy (-D warnings), workspace tests,
               wasm32 check of solvis-core
  2. frontend: Godot editor import pass, headless gates m5–m11
  3. visual:   render_smoke.gd under Xvfb + Mesa llvmpipe (real rasterization)

Options:
  --skip-render   skip the visual gate (the slowest step; needs xvfb-run)
  --help          show this help
EOF
}

SKIP_RENDER=0
case "${1:-}" in
  "")            ;;
  --skip-render) SKIP_RENDER=1 ;;
  --help)        usage; exit 0 ;;
  *)             echo "check.sh: unknown option '$1'" >&2; usage >&2; exit 2 ;;
esac

# Run from the repo root no matter where the script is invoked.
cd "$(dirname "${BASH_SOURCE[0]}")/.." || { echo "check.sh: cannot cd to repo root" >&2; exit 1; }

# --- prerequisite tools ------------------------------------------------------
for tool in godot cargo; do
  command -v "$tool" >/dev/null 2>&1 || { echo "check.sh: '$tool' not in PATH" >&2; exit 1; }
done
if [ "$SKIP_RENDER" -eq 0 ] && ! command -v xvfb-run >/dev/null 2>&1; then
  echo "check.sh: xvfb-run missing — install xorg-server-xvfb or use --skip-render" >&2
  exit 1
fi

# --- gate fixture cache -------------------------------------------------------
# m8/m9's backend groups request Earth's J2000 window by exact key and expect
# an OFFLINE disk hit (D35/D76) — on a fresh checkout the cache is empty and
# those checks fail (measured 2027-01-02: m8 5 failures, m9 passing only via
# m8's live-fetch warm-up). The window ships as a recorded fixture (D104)
# under game/tests/fixtures/cache/; seed it into the backend's cache dir (D36:
# $HOME/.cache/solvis; the HOME-unset fallback mirrors default_cache_dir())
# ONLY when it is not already there — warm machines keep their own recordings,
# and D103's covering-window selection makes state_at cache-content-tolerant
# either way.
seed_file="399__10_2000-01-01T12_00_00_2000-01-07T12_00_00_1d.json"
if [ -n "${HOME:-}" ]; then
  seed_dir="$HOME/.cache/solvis"
else
  seed_dir=".cache/solvis"
fi
if [ ! -e "$seed_dir/$seed_file" ]; then
  mkdir -p "$seed_dir" || { echo "check.sh: cannot create $seed_dir" >&2; exit 1; }
  cp "game/tests/fixtures/cache/$seed_file" "$seed_dir/" || { echo "check.sh: cannot seed $seed_file" >&2; exit 1; }
  echo "check.sh: seeded the gate fixture cache ($seed_dir/$seed_file)"
fi

# --- step harness ------------------------------------------------------------
results=(); n_pass=0; n_fail=0; n_skip=0
total_start=$SECONDS

run_step() { # run_step <name> <function> — failure is recorded; the suite continues
  local name="$1" fn="$2" t0=$SECONDS
  printf '\n>>> %s\n' "$name"
  if "$fn"; then
    results+=("PASS  $name  ($((SECONDS - t0))s)"); n_pass=$((n_pass + 1))
  else
    results+=("FAIL  $name  ($((SECONDS - t0))s)"); n_fail=$((n_fail + 1))
  fi
}

skip_step() { # skip_step <name> <reason>
  results+=("SKIP  $1  ($2)"); n_skip=$((n_skip + 1))
}

# --- backend -----------------------------------------------------------------
step_build()  { (cd backend && cargo build -p solvis-gdext); }       # debug .so the game loads (D9)
# NOTE: the `--` separator is load-bearing — cargo-clippy 0.1.98 forwards a
# bare `-D warnings` to its internal `cargo check` invocation, which rejects
# it ("unexpected argument '-D'"). Lint flags must go after `--` (verified
# 2026-12-29; AGENTS.md §6 carries the same note).
step_clippy() { (cd backend && cargo clippy --workspace --all-targets -- -D warnings); }
step_test()   { (cd backend && cargo test --workspace); }
step_wasm()   { (cd backend && cargo check -p solvis-core --target wasm32-unknown-unknown); }

# --- frontend ----------------------------------------------------------------
# Editor import pass (D9). Verdict = the completion marker, not the raw exit
# code — same headless-teardown race family as the m* harnesses below (§4):
# after the import finishes, the shutdown can SIGABRT (exit 134,
# ERROR: Parameter "singleton" is null at editor_node.cpp is_cmdline_mode) —
# measured 2027-01-02 on BOTH the Arch and the official 4.8-stable binaries,
# load-dependent (1-in-3 official runs locally). Non-zero exit after the final
# phase prints [ DONE ] is a pass (noted); an abort without the marker
# (mid-scan) fails.
step_import() {
  local out code
  out=$(godot --headless --editor --path game --quit 2>&1)
  code=$?
  printf '%s\n' "$out"
  if [ "$code" -ne 0 ] && printf '%s' "$out" | grep -qE 'DONE.*loading_editor_layout'; then
    printf '  (note: exit %d after the import completed — known headless-teardown\n' "$code"
    printf '   race under load, AGENTS.md §4; the import verdict is the marker)\n'
    return 0
  fi
  return "$code"
}
# The m*_check harnesses print "ALL CHECKS PASSED" only when every check passed,
# then quit(0); any failure prints "FAILURES PRESENT" and quits 1. Under high
# machine load the engine's headless *teardown* can SIGSEGV after that verdict
# (exit 139 despite a fully-passing run) — a pre-existing race, measured and
# catalogued in AGENTS.md §4. The gate verdict is therefore the harness's own
# marker line, not the raw exit code: nonzero exit + "ALL CHECKS PASSED" is a
# pass (noted in the log); "FAILURES PRESENT", a timeout, or no marker fails.
run_godot_gate() { # run_godot_gate <timeout-seconds> <res:// script>
  local t="$1" script="$2" out code
  out=$(timeout "$t" godot --headless --path game --script "$script" 2>&1)
  code=$?
  printf '%s\n' "$out"
  if [ "$code" -ne 0 ] && printf '%s' "$out" | grep -q "ALL CHECKS PASSED"; then
    printf '  (note: exit %d after "ALL CHECKS PASSED" — known headless-teardown\n' "$code"
    printf '   race under load, AGENTS.md §4; the harness verdict is the gate)\n'
    return 0
  fi
  return "$code"
}
step_m5()     { run_godot_gate 60  res://tests/m5_check.gd; }
step_m6()     { run_godot_gate 60  res://tests/m6_check.gd; }
step_m7()     { run_godot_gate 60  res://tests/m7_check.gd; }
step_m8()     { run_godot_gate 180 res://tests/m8_check.gd; }
step_m9()     { run_godot_gate 180 res://tests/m9_check.gd; }
step_m11()    { run_godot_gate 180 res://tests/m11_check.gd; }

# --- visual ------------------------------------------------------------------
step_render() {
  # Generous cap; the documented command (AGENTS.md §6) has none — an Xvfb
  # hang must not block the suite forever.
  timeout 300 env LIBGL_ALWAYS_SOFTWARE=1 xvfb-run -a -s "-screen 0 1600x900x24" \
    godot --path game --display-driver x11 --rendering-driver opengl3 \
    --script res://tests/render_smoke.gd
}

run_step "backend: build GDExtension"        step_build
run_step "backend: clippy (-D warnings)"     step_clippy
run_step "backend: workspace tests"          step_test
run_step "backend: solvis-core wasm check"   step_wasm
run_step "frontend: editor import pass"      step_import
run_step "frontend: m5 render/math gates"    step_m5
run_step "frontend: m6 time-system gates"    step_m6
run_step "frontend: m7 camera-rig gates"     step_m7
run_step "frontend: m8 object-panel gates"   step_m8
run_step "frontend: m9 robustness gates"     step_m9
run_step "frontend: m11 real-data gates"     step_m11
if [ "$SKIP_RENDER" -eq 1 ]; then
  skip_step "visual: render smoke" "--skip-render"
else
  run_step "visual: render smoke (Xvfb + llvmpipe)" step_render
fi

# --- summary -----------------------------------------------------------------
printf '\n============================================================\n'
printf 'Solvis check: %d passed, %d failed, %d skipped  (%ds)\n' \
  "$n_pass" "$n_fail" "$n_skip" "$((SECONDS - total_start))"
for r in "${results[@]}"; do printf '  %s\n' "$r"; done
if [ "$n_fail" -gt 0 ]; then
  printf '\nAt least one gate failed — see its output above and AGENTS.md §6.\n' >&2
  exit 1
fi
printf 'All gates green.\n'