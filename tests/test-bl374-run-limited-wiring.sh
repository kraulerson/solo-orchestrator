#!/usr/bin/env bash
# tests/test-bl374-run-limited-wiring.sh — `## BL-374:` Solo's own long runs
# under the Development Guardrails' runaway safeguard.
#
# WHY. On 2026-11-11 an unattended review's harness left a single-threaded `sh`
# spinning for 13 h 20 m until this host kernel-panicked; nothing in this
# repository watched, limited or killed it. Guardrails 4.6.0 ships
# scripts/run-limited.sh — sourced, `cdf_run_limited LIMIT -- CMD…` runs CMD in
# its own process group and kills the whole tree at LIMIT (exit 124) or when the
# launcher is gone (exit 125). Solo consumes it through ONE wrapper,
# scripts/lib/run-limited-wrap.sh, sourced by tests/full-project-test-suite.sh
# (run_child_suite) and scripts/run-lints.sh.
#
# WHAT THIS PROVES — two kinds of case:
#   stand-in  a scratch "clone" whose scripts/run-limited.sh defines a
#             cdf_run_limited that RECORDS the limit it was handed and returns
#             124 for a command naming $STANDIN_KILL_TOKEN. These pin Solo's
#             wiring — which path the wrapper takes and why, what limit it
#             passes, how 124/125 are named and counted — and run on every host.
#   live      a scratch COPY of the real scripts/run-limited.sh + FRAMEWORK_VERSION
#             from the pinned CI fixture (SOIF_TEST_CDF_FIXTURE) or, with none,
#             the clone in HOME — read, never written. These prove the chain end
#             to end: a child that outlives a 2 s limit is killed WITH its
#             grandchild, rc 124 reaches the tally by name, stdin passes through.
#             Below 4.6.0 (the CI pin is CDF 4.4.1 today) they SKIP BY NAME and
#             are counted; a skip is not a pass and the tally says so.
#
#   W1  present (4.6.0 + file): notice names the version; mode present; the
#       limit given reaches cdf_run_limited; a child's rc is propagated
#   W2  outcome names: 124 → KILLED (limit Ns), 125 → LAUNCHER GONE, other →
#       none; in absent mode 124 is NOT named (a child's own 124 is a failure)
#   W3  clone missing → ONE absence line per process naming the path; the child
#       runs; its rc is kept
#   W4  clone at 4.5.0 → the absence line names 4.5.0 and 4.6.0; stand-in unused
#   W5  4.6.0 without scripts/run-limited.sh → the absence line names the file
#   W6  a directory with no FRAMEWORK_VERSION (CI's BL-344 stand-in) → named
#   W7  SOIF_RUN_LIMIT: default 3600; honoured; a non-number refuses (rc 2)
#   L1  run-lints: a killed lint is printed by name as KILLED (limit Ns), the
#       sweep continues, the summary counts it separately, rc 1
#   L2  run-lints: SOIF_RUN_LIMIT reaches every lint's cdf_run_limited call
#   L3  run-lints: killed alone (nothing failed) is still rc 1
#   L4  run-lints with no clone: one absence line, lints run plainly
#   A1  aggregator slice: a killed child → [KILLED] <label> — KILLED (limit Ns);
#       PASS/FAIL siblings unchanged; KILLED counted apart from FAIL; exit
#       FAIL+KILLED; the replay header names exit 124
#   A2  the real aggregator's summary and exit carry the KILLED count (static)
#   V1  live: a child + grandchild outliving a 2 s limit is killed as a tree;
#       rc 124; the [WATCHDOG] KILLED line and a ledger row say reason=limit
#   V2  live: stdin passes through and a normal rc (7) is propagated unchanged
#   V3  live: run-lints kills a hanging lint (grandchild too) and names it
#   V4  live: the aggregator slice kills a hanging child, replays the
#       [WATCHDOG] line, and the sibling after it still runs
#   M1-M10 mutation proofs: each `# BL-374-*` decision line neutered on a COPY
#       turns its case red; every mutation is asserted to have landed
#
# Hermetic: no init.sh, no network, nothing under HOME is written; the ledger
# goes to scratch (CDF_WATCHDOG_LEDGER). REGISTRATION: BOTH lists. bash-3.2 safe.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WRAP="$REPO_ROOT/scripts/lib/run-limited-wrap.sh"
GR="$REPO_ROOT/scripts/lib/guardrails.sh"
AGG="$REPO_ROOT/tests/full-project-test-suite.sh"
LINTS="$REPO_ROOT/scripts/run-lints.sh"

unset GITHUB_BASE_REF CDF_HOME SOIF_RUN_LIMIT STANDIN_KILL_TOKEN STANDIN_LOG STANDIN_KILL_RC HANG_DIR 2>/dev/null || true

PASSED=0
FAILED=0
SKIPPED=0
pass()  { echo "  [PASS] $1"; PASSED=$((PASSED + 1)); }
fail_() { echo "  [FAIL] $1 — $2"; FAILED=$((FAILED + 1)); }
skip_() { echo "  [SKIP] $1 — $2"; SKIPPED=$((SKIPPED + 1)); }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# Every kill in this suite records to scratch, never to the repository's .claude/.
export CDF_WATCHDOG_LEDGER="$T/ledger.jsonl"

# shellcheck source=/dev/null
. "$GR" || { echo "  [FAIL] setup — cannot source scripts/lib/guardrails.sh"; echo ""; echo "Results: 0 passed, 1 failed"; exit 1; }

# ---------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------

# mk_standin DIR VERSION [nofile] — a stand-in Guardrails clone: FRAMEWORK_VERSION
# and (unless nofile) a scripts/run-limited.sh whose cdf_run_limited appends the
# LIMIT it was given to $STANDIN_LOG, returns $STANDIN_KILL_RC (124) for a
# command naming $STANDIN_KILL_TOKEN, and otherwise runs the command. It tests
# Solo's wiring, not the Guardrails' kill — the live cases do that.
mk_standin() {
  mkdir -p "$1/scripts" || return 1
  printf '%s\n' "$2" > "$1/FRAMEWORK_VERSION" || return 1
  [ "${3:-}" = nofile ] && return 0
  cat > "$1/scripts/run-limited.sh" <<'SH'
# stand-in for the Guardrails' scripts/run-limited.sh (tests/test-bl374-run-limited-wiring.sh)
cdf_run_limited() {
  local limit="${1:-}"
  shift
  [ "${1:-}" = "--" ] || shift
  [ "${1:-}" = "--" ] && shift
  printf '%s\n' "$limit" >> "${STANDIN_LOG:?STANDIN_LOG unset}"
  case "$*" in
    *"${STANDIN_KILL_TOKEN:-/no-such-token/}"*) echo "[WATCHDOG] KILLED reason=limit (stand-in) limit=$limit cmd=$*" >&2; return "${STANDIN_KILL_RC:-124}" ;;
  esac
  "$@"
}
SH
}

# mk_hang FILE — a child that starts a grandchild (its pid goes to
# $HANG_DIR/gc.pid), then sleeps far past any limit the cases use.
mk_hang() {
  cat > "$1" <<'SH'
#!/usr/bin/env bash
sleep 300 &
echo $! > "${HANG_DIR:?HANG_DIR unset}/gc.pid"
echo "hang child started"
sleep 300
SH
}

# gc_state DIR — dead | alive | unrecorded for the grandchild mk_hang recorded
# in DIR; a survivor is ended so nothing outlives the suite.
gc_state() {
  local p=""
  p="$(cat "$1/gc.pid" 2>/dev/null || :)"
  [ -n "$p" ] || { echo unrecorded; return 0; }
  sleep 1
  if kill -0 "$p" 2>/dev/null; then kill -9 "$p" 2>/dev/null; echo alive; else echo dead; fi
}

# with_wrap CLONE SNIPPET — a fresh bash with CDF_HOME=CLONE that sources the
# wrapper ($WRAP, or $WRAP_FILE for a mutant) and then runs SNIPPET. stdout and
# stderr together; the snippet's rc.
WRAP_FILE=""
with_wrap() {
  CDF_HOME="$1" bash -c '. "$1" || exit $?; eval "$2"' _ "${WRAP_FILE:-$WRAP}" "$2" 2>&1
}

# mk_lint_dir DIR — three stub lints: one the stand-in kills by name (it would
# pass if run plainly), one that passes, one that fails. Their names sort the
# killed one FIRST, so "the sweep continued" is observable.
mk_lint_dir() {
  mkdir -p "$1" || return 1
  printf '#!/usr/bin/env bash\necho "kill lint ran plainly"\nexit 0\n' > "$1/lint-aaa-kill.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$1/lint-mmm-ok.sh"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$1/lint-zzz-fail.sh"
  chmod +x "$1"/lint-*.sh
}

# mk_lints_copy DIR RUNNER_FILE WRAP_FILE — DIR/scripts/run-lints.sh is
# RUNNER_FILE, with the wrapper and guardrails.sh beside it under lib/, the way
# the real runner finds them ($SCRIPT_DIR/lib).
mk_lints_copy() {
  mkdir -p "$1/scripts/lib" || return 1
  cp "$2" "$1/scripts/run-lints.sh" && cp "$3" "$1/scripts/lib/run-limited-wrap.sh" && cp "$GR" "$1/scripts/lib/guardrails.sh"
}

# build_slice ROOT AGG_FILE WRAP_FILE — ROOT/tests/driver.sh is AGG_FILE from
# line 1 through # BL-184-CHILD-EVIDENCE-END (the shipped run_child_suite, as
# tests/test-bl184-child-suite-evidence.sh slices it) plus a driver body; the
# wrapper and guardrails.sh are planted under ROOT/scripts/lib and the CDF
# preflight is stubbed. Children: one the stand-in kills by name (passes when
# run plainly), one green, one red.
build_slice() {
  local root="$1" agg="$2" wrap="$3"
  mkdir -p "$root/tests" "$root/scripts/lib" || return 1
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$root/scripts/check-cdf-preflight.sh"
  cp "$wrap" "$root/scripts/lib/run-limited-wrap.sh" && cp "$GR" "$root/scripts/lib/guardrails.sh" || return 1
  sed -n '1,/^# BL-184-CHILD-EVIDENCE-END/p' "$agg" > "$root/tests/driver.sh"
  grep -q '^run_child_suite() {' "$root/tests/driver.sh" || return 1
  {
    echo ''
    echo 'section "BL-374 driver"'
    echo 'run_child_suite "tests/child-kill.sh" "KILL-PASSLABEL"'
    echo 'run_child_suite "tests/child-ok.sh" "OK-PASSLABEL"'
    echo 'run_child_suite "tests/child-red.sh" "RED-PASSLABEL"'
    echo 'echo "DRIVER-END PASS=$PASS FAIL=$FAIL KILLED=$KILLED"'
    echo 'rm -rf "$TEST_DIR"'
    echo 'rm -f "$SUITE_CHILD_LOG"'
    echo 'exit $((FAIL + KILLED))'
  } >> "$root/tests/driver.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'echo "kill child ran plainly"' 'exit 0' > "$root/tests/child-kill.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'echo ok' 'exit 0' > "$root/tests/child-ok.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'echo "  [FAIL] R1: RED-CASE"' 'exit 1' > "$root/tests/child-red.sh"
}

# mutate SRC DEST MARKER REPLACEMENT — DEST is SRC with the ONE line carrying
# MARKER replaced by REPLACEMENT. Refuses (1) when MARKER is not on exactly one
# line, when nothing changed, or when REPLACEMENT is not in DEST — a drifted
# marker cannot pass as a mutation. `~` delimits because replacements carry
# `|`; `&`, `\` and `~` in REPLACEMENT are escaped for sed (via sed itself, so
# the escape is the same on every bash — CLAUDE.md's `${var/…/&}` trap).
mutate() {
  local src="$1" dest="$2" marker="$3" repl="$4" sedrepl=""
  [ "$(grep -c -- "$marker" "$src")" = 1 ] || return 1
  sedrepl="$(printf '%s' "$repl" | sed 's/[\\&~]/\\&/g')"
  sed "s~^.*${marker}.*\$~${sedrepl}~" "$src" > "$dest" || return 1
  ! cmp -s "$src" "$dest" || return 1
  grep -qF -- "$repl" "$dest"
}

# The live source: the pinned CI fixture, else the clone in HOME. Read only.
LIVE=""
LIVE_WHY=""
live_src="${SOIF_TEST_CDF_FIXTURE:-$HOME/.claude-dev-framework}"
live_ver="$(tr -d '[:space:]' < "$live_src/FRAMEWORK_VERSION" 2>/dev/null || :)"
if [ ! -d "$live_src" ]; then
  LIVE_WHY="no Guardrails clone at $live_src"
elif ! soif_gr_xyz_valid "$live_ver"; then
  LIVE_WHY="$live_src has no readable FRAMEWORK_VERSION"
elif [ "$(soif_gr_xyz_cmp "$live_ver" 4.6.0)" = lt ]; then
  LIVE_WHY="$live_src is Guardrails $live_ver and scripts/run-limited.sh arrived in 4.6.0 (on CI: move CDF_FIXTURE_PIN in tests/test-helpers/cdf-fixture.sh to a 4.6.0 commit)"
elif [ ! -f "$live_src/scripts/run-limited.sh" ]; then
  LIVE_WHY="$live_src ($live_ver) has no scripts/run-limited.sh"
else
  mkdir -p "$T/live/scripts" && cp "$live_src/scripts/run-limited.sh" "$T/live/scripts/" \
    && cp "$live_src/FRAMEWORK_VERSION" "$T/live/" && LIVE="$T/live" || LIVE_WHY="could not copy $live_src's run-limited.sh to scratch"
fi

mk_standin "$T/c460" 4.6.0 || { echo "  [FAIL] setup — cannot build the stand-in clone"; echo ""; echo "Results: 0 passed, 1 failed"; exit 1; }
mk_standin "$T/c450" 4.5.0
mk_standin "$T/c460nf" 4.6.0 nofile
mkdir -p "$T/planted" && printf 'Not the Guardrails.\n' > "$T/planted/BL344-PLANTED"

# ---------------------------------------------------------------
# W — the wrapper, through stand-ins
# ---------------------------------------------------------------
echo "=== W1: present at 4.6.0 — notice, mode, limit plumbed, rc propagated ==="
export STANDIN_LOG="$T/w1.log"
out="$(with_wrap "$T/c460" 'echo "mode=$SOIF_RUN_LIMITED_MODE"; soif_run_limited 7 -- sh -c "exit 3"; echo "rc=$?"')"
if printf '%s\n' "$out" | grep -q '^\[WATCHDOG\] present: .*4\.6\.0' \
   && printf '%s\n' "$out" | grep -q '^mode=present$' \
   && printf '%s\n' "$out" | grep -q '^rc=3$' \
   && [ "$(cat "$STANDIN_LOG" 2>/dev/null)" = "7" ]; then
  pass "W1: present — notice names 4.6.0, mode present, limit 7 reached cdf_run_limited, rc 3 kept"
else
  fail_ "W1" "out=$(printf '%s' "$out" | tr '\n' '|') log=$(cat "$STANDIN_LOG" 2>/dev/null | tr '\n' ',')"
fi

echo "=== W2: outcome names ==="
export STANDIN_LOG="$T/w2.log"
out="$(with_wrap "$T/c460" 'echo "a=$(soif_run_limited_outcome 124 7)"; echo "b=$(soif_run_limited_outcome 125 7)"; echo "c=$(soif_run_limited_outcome 1 7)"; echo "d=$(soif_run_limited_outcome 0 7)"')"
if printf '%s\n' "$out" | grep -q '^a=KILLED (limit 7s)$' \
   && printf '%s\n' "$out" | grep -q '^b=LAUNCHER GONE$' \
   && printf '%s\n' "$out" | grep -q '^c=$' \
   && printf '%s\n' "$out" | grep -q '^d=$'; then
  pass "W2: 124 → KILLED (limit 7s), 125 → LAUNCHER GONE, 1 and 0 → unnamed"
else
  fail_ "W2" "out=$(printf '%s' "$out" | tr '\n' '|')"
fi
out="$(with_wrap "$T/nope" 'echo "x=$(soif_run_limited_outcome 124 7)"')"
if printf '%s\n' "$out" | grep -q '^x=$'; then
  pass "W2: in absent mode 124 is not called a kill"
else
  fail_ "W2 absent-mode naming" "out=$(printf '%s' "$out" | tr '\n' '|')"
fi

echo "=== W3: clone missing — one absence line per process, child runs, rc kept ==="
export STANDIN_LOG="$T/w3.log"
out="$(with_wrap "$T/nope" 'echo "mode=$SOIF_RUN_LIMITED_MODE"; soif_run_limited 5 -- sh -c "exit 4"; echo "rc=$?"; soif_run_limited 5 -- true; echo "rc2=$?"')"
n="$(printf '%s\n' "$out" | grep -c '^\[WATCHDOG\]')"
if [ "$n" = 1 ] \
   && printf '%s\n' "$out" | grep -q "^\[WATCHDOG\] absent: no Development Guardrails clone at $T/nope" \
   && printf '%s\n' "$out" | grep -q '^mode=absent$' \
   && printf '%s\n' "$out" | grep -q '^rc=4$' \
   && printf '%s\n' "$out" | grep -q '^rc2=0$' \
   && [ ! -f "$STANDIN_LOG" ]; then
  pass "W3: exactly one absence line naming the path; two children ran plainly with rc 4 and 0"
else
  fail_ "W3" "watchdog-lines=$n out=$(printf '%s' "$out" | tr '\n' '|')"
fi

echo "=== W4: clone below 4.6.0 ==="
export STANDIN_LOG="$T/w4.log"
out="$(with_wrap "$T/c450" 'soif_run_limited 5 -- sh -c "exit 6"; echo "rc=$?"')"
if printf '%s\n' "$out" | grep -q '^\[WATCHDOG\] absent: .*is 4\.5\.0, and scripts/run-limited\.sh arrived in 4\.6\.0' \
   && printf '%s\n' "$out" | grep -q '^rc=6$' \
   && [ ! -f "$STANDIN_LOG" ]; then
  pass "W4: absence line names 4.5.0 and 4.6.0; the stand-in's cdf_run_limited was not used; rc 6 kept"
else
  fail_ "W4" "out=$(printf '%s' "$out" | tr '\n' '|') log-exists=$([ -f "$STANDIN_LOG" ] && echo yes || echo no)"
fi

echo "=== W5: 4.6.0 without scripts/run-limited.sh ==="
out="$(with_wrap "$T/c460nf" 'soif_run_limited 5 -- true; echo "rc=$?"')"
if printf '%s\n' "$out" | grep -q '^\[WATCHDOG\] absent: .*is 4\.6\.0 but has no scripts/run-limited\.sh' \
   && printf '%s\n' "$out" | grep -q '^rc=0$'; then
  pass "W5: absence line names the missing file; child ran"
else
  fail_ "W5" "out=$(printf '%s' "$out" | tr '\n' '|')"
fi

echo "=== W6: a directory with no FRAMEWORK_VERSION (CI's stand-in clone) ==="
out="$(with_wrap "$T/planted" 'soif_run_limited 5 -- true; echo "rc=$?"')"
if printf '%s\n' "$out" | grep -q '^\[WATCHDOG\] absent: .*has no readable FRAMEWORK_VERSION' \
   && printf '%s\n' "$out" | grep -q '^rc=0$'; then
  pass "W6: absence line names the unreadable version; child ran"
else
  fail_ "W6" "out=$(printf '%s' "$out" | tr '\n' '|')"
fi

echo "=== W7: SOIF_RUN_LIMIT default, honoured, validated ==="
out="$(with_wrap "$T/c460" 'echo "limit=$SOIF_RUN_LIMIT"')"
if printf '%s\n' "$out" | grep -q '^limit=3600$'; then
  pass "W7: default limit is 3600 s"
else
  fail_ "W7 default" "out=$(printf '%s' "$out" | tr '\n' '|')"
fi
out="$(SOIF_RUN_LIMIT=42 with_wrap "$T/c460" 'echo "limit=$SOIF_RUN_LIMIT"')"
if printf '%s\n' "$out" | grep -q '^limit=42$' && printf '%s\n' "$out" | grep -q '^\[WATCHDOG\] present: .*42s'; then
  pass "W7: SOIF_RUN_LIMIT=42 honoured and shown in the notice"
else
  fail_ "W7 honoured" "out=$(printf '%s' "$out" | tr '\n' '|')"
fi
rc=0; out="$(SOIF_RUN_LIMIT=abc with_wrap "$T/c460" 'echo "reached"')" || rc=$?
rc0=0; out0="$(SOIF_RUN_LIMIT=0 with_wrap "$T/c460" 'echo "reached"')" || rc0=$?
if [ "$rc" = 2 ] && printf '%s\n' "$out" | grep -q 'SOIF_RUN_LIMIT' && ! printf '%s\n' "$out" | grep -q '^reached$' \
   && [ "$rc0" = 2 ] && ! printf '%s\n' "$out0" | grep -q '^reached$'; then
  pass "W7: SOIF_RUN_LIMIT=abc and =0 refuse with rc 2, naming the variable, before anything runs"
else
  fail_ "W7 validated" "rc=$rc rc0=$rc0 out=$(printf '%s' "$out" | tr '\n' '|')"
fi

# ---------------------------------------------------------------
# L — scripts/run-lints.sh over a scratch lint dir, stand-in clone
# ---------------------------------------------------------------
mk_lint_dir "$T/lints"

echo "=== L1: a killed lint is named, the sweep continues, the summary counts it apart ==="
export STANDIN_LOG="$T/l1.log"
rc=0; out="$(STANDIN_KILL_TOKEN=lint-aaa-kill CDF_HOME="$T/c460" bash "$LINTS" "$T/lints" 2>&1)" || rc=$?
if [ "$rc" = 1 ] \
   && printf '%s\n' "$out" | grep -q '^KILLED (limit 3600s)  lint-aaa-kill\.sh$' \
   && printf '%s\n' "$out" | grep -q '^PASS  lint-mmm-ok\.sh$' \
   && printf '%s\n' "$out" | grep -q '^FAIL  lint-zzz-fail\.sh$' \
   && printf '%s\n' "$out" | grep -q '^run-lints: 3 lints — 1 passed, 1 failed, 1 killed (watchdog, limit 3600s) — .*lint-zzz-fail\.sh.*lint-aaa-kill\.sh' \
   && ! printf '%s\n' "$out" | grep -q 'kill lint ran plainly'; then
  pass "L1: KILLED (limit 3600s) line by name; PASS/FAIL siblings ran after it; summary 1/1/1 names both; rc 1"
else
  fail_ "L1" "rc=$rc out=$(printf '%s' "$out" | tr '\n' '|')"
fi
if [ "$(sort -u "$STANDIN_LOG" 2>/dev/null | tr '\n' ',')" = "3600," ] && [ "$(wc -l < "$STANDIN_LOG" | tr -d ' ')" = 3 ]; then
  pass "L1: all three lints went through cdf_run_limited with the default limit"
else
  fail_ "L1 plumbing" "log=$(cat "$STANDIN_LOG" 2>/dev/null | tr '\n' ',')"
fi

echo "=== L2: SOIF_RUN_LIMIT reaches every lint ==="
export STANDIN_LOG="$T/l2.log"
rc=0; out="$(SOIF_RUN_LIMIT=42 STANDIN_KILL_TOKEN=lint-aaa-kill CDF_HOME="$T/c460" bash "$LINTS" "$T/lints" 2>&1)" || rc=$?
if [ "$(sort -u "$STANDIN_LOG" 2>/dev/null | tr '\n' ',')" = "42," ] && [ "$(wc -l < "$STANDIN_LOG" | tr -d ' ')" = 3 ] \
   && printf '%s\n' "$out" | grep -q '^KILLED (limit 42s)  lint-aaa-kill\.sh$'; then
  pass "L2: limit 42 reached all three calls and is named in the KILLED line"
else
  fail_ "L2" "rc=$rc log=$(cat "$STANDIN_LOG" 2>/dev/null | tr '\n' ',') out=$(printf '%s' "$out" | tr '\n' '|')"
fi

echo "=== L3: killed alone is not green ==="
mkdir -p "$T/lints-k" && printf '#!/usr/bin/env bash\nexit 0\n' > "$T/lints-k/lint-aaa-kill.sh" && printf '#!/usr/bin/env bash\nexit 0\n' > "$T/lints-k/lint-ok.sh"
export STANDIN_LOG="$T/l3.log"
rc=0; out="$(STANDIN_KILL_TOKEN=lint-aaa-kill CDF_HOME="$T/c460" bash "$LINTS" "$T/lints-k" 2>&1)" || rc=$?
if [ "$rc" = 1 ] && printf '%s\n' "$out" | grep -q '^run-lints: 2 lints — 1 passed, 0 failed, 1 killed (watchdog, limit 3600s) — .*lint-aaa-kill\.sh'; then
  pass "L3: 0 failed + 1 killed → rc 1 and the summary names the killed lint"
else
  fail_ "L3" "rc=$rc out=$(printf '%s' "$out" | tr '\n' '|')"
fi

echo "=== L4: no clone — one absence line, lints run plainly ==="
export STANDIN_LOG="$T/l4.log"
rc=0; out="$(STANDIN_KILL_TOKEN=lint-aaa-kill CDF_HOME="$T/nope" bash "$LINTS" "$T/lints" 2>&1)" || rc=$?
if [ "$rc" = 1 ] && [ "$(printf '%s\n' "$out" | grep -c '^\[WATCHDOG\]')" = 1 ] \
   && printf '%s\n' "$out" | grep -q '^\[WATCHDOG\] absent: no Development Guardrails clone at' \
   && printf '%s\n' "$out" | grep -q '^PASS  lint-aaa-kill\.sh$' \
   && printf '%s\n' "$out" | grep -q '^run-lints: 3 lints — 2 passed, 1 failed — .*lint-zzz-fail\.sh' \
   && [ ! -f "$STANDIN_LOG" ]; then
  pass "L4: one absence line; the kill-token lint ran plainly and passed; the usual summary shape; rc 1 for the real failure"
else
  fail_ "L4" "rc=$rc out=$(printf '%s' "$out" | tr '\n' '|')"
fi

# ---------------------------------------------------------------
# A — the aggregator's run_child_suite, sliced like BL-184 does
# ---------------------------------------------------------------
echo "=== A1: a killed child is [KILLED] by name, counted apart, exit FAIL+KILLED ==="
if build_slice "$T/a1" "$AGG" "$WRAP"; then
  export STANDIN_LOG="$T/a1.log"
  rc=0; STANDIN_KILL_TOKEN=child-kill CDF_HOME="$T/c460" HANG_DIR="$T/a1" bash "$T/a1/tests/driver.sh" > "$T/a1/out" 2>&1 || rc=$?
  if grep -q '^  \[KILLED\] tests/child-kill\.sh FAILED (run for details) — KILLED (limit 3600s)$' "$T/a1/out" \
     && grep -q '^  \[PASS\] OK-PASSLABEL$' "$T/a1/out" \
     && grep -q '^  \[FAIL\] tests/child-red\.sh FAILED (run for details)$' "$T/a1/out" \
     && grep -q 'captured output BEGIN: tests/child-kill\.sh (exit 124)' "$T/a1/out" \
     && grep -q '^DRIVER-END PASS=1 FAIL=1 KILLED=1$' "$T/a1/out" \
     && [ "$rc" = 2 ] \
     && ! grep -q 'kill child ran plainly' "$T/a1/out"; then
    pass "A1: [KILLED] … — KILLED (limit 3600s); PASS and FAIL siblings unchanged; PASS=1 FAIL=1 KILLED=1; exit 2"
  else
    fail_ "A1" "rc=$rc out=$(tr '\n' '|' < "$T/a1/out")"
  fi
  if [ "$(wc -l < "$STANDIN_LOG" 2>/dev/null | tr -d ' ')" = 3 ] && [ "$(sort -u "$STANDIN_LOG" | tr '\n' ',')" = "3600," ]; then
    pass "A1: all three children went through cdf_run_limited with the default limit"
  else
    fail_ "A1 plumbing" "log=$(cat "$STANDIN_LOG" 2>/dev/null | tr '\n' ',')"
  fi
else
  fail_ "A1" "could not build the aggregator slice (run_child_suite or the # BL-184-CHILD-EVIDENCE-END marker moved)"
fi

echo "=== A2: the real aggregator's summary and exit carry KILLED (static pins) ==="
if grep -q 'BL-374-AGG-TALLY' "$AGG" && grep -qE '^exit \$\(\(FAIL \+ KILLED\)\)[[:space:]]+# BL-374-AGG-EXIT' "$AGG" \
   && grep -q '^KILLED=0$' "$AGG" && grep -q '^\. "\$SCRIPT_DIR/scripts/lib/run-limited-wrap\.sh" || exit 2' "$AGG"; then
  pass "A2: KILLED=0, the wrapper sourced, the KILLED tally line and exit \$((FAIL + KILLED)) are in the real aggregator"
else
  fail_ "A2" "one of: KILLED=0 init, the wrapper's source line, # BL-374-AGG-TALLY, 'exit \$((FAIL + KILLED))   # BL-374-AGG-EXIT' is missing from tests/full-project-test-suite.sh"
fi

# ---------------------------------------------------------------
# V — live: the real run-limited.sh, a scratch copy
# ---------------------------------------------------------------
if [ -n "$LIVE" ]; then
  echo "=== V1: live tree kill at 2 s — rc 124, grandchild gone, [WATCHDOG] line, ledger row ==="
  mkdir -p "$T/v1" && mk_hang "$T/v1/hang.sh"
  start=$SECONDS
  out="$(HANG_DIR="$T/v1" with_wrap "$LIVE" 'soif_run_limited 2 -- bash "$HANG_DIR/hang.sh"; echo "rc=$?"')"
  elapsed=$((SECONDS - start))
  gc="$(gc_state "$T/v1")"
  if printf '%s\n' "$out" | grep -q '^rc=124$' && [ "$gc" = dead ] && [ "$elapsed" -le 20 ] \
     && printf '%s\n' "$out" | grep -q '^\[WATCHDOG\] KILLED reason=limit .*limit=2' \
     && grep -q '"reason":"limit"' "$CDF_WATCHDOG_LEDGER" 2>/dev/null; then
    pass "V1: rc 124 after ${elapsed}s; grandchild dead; [WATCHDOG] KILLED reason=limit printed; ledger row written"
  else
    fail_ "V1" "elapsed=${elapsed}s grandchild=$gc ledger=$(cat "$CDF_WATCHDOG_LEDGER" 2>/dev/null | tr '\n' '|') out=$(printf '%s' "$out" | tr '\n' '|')"
  fi

  echo "=== V2: live stdin pass-through and a normal rc ==="
  rc=0; printf 'hello\n' | CDF_HOME="$LIVE" bash -c '. "$1" 2>/dev/null; soif_run_limited 5 -- sh -c "read x; [ \"\$x\" = hello ] && exit 7; exit 9"' _ "$WRAP" || rc=$?
  if [ "$rc" = 7 ]; then
    pass "V2: the child read 'hello' from the caller's stdin and its rc 7 came back unchanged"
  else
    fail_ "V2" "rc=$rc (7 = stdin reached the child; 9 = it did not; anything else = rc not propagated)"
  fi

  echo "=== V3: live run-lints kills a hanging lint and names it ==="
  mkdir -p "$T/v3/lints" && mk_hang "$T/v3/lints/lint-aaa-hang.sh" && printf '#!/usr/bin/env bash\nexit 0\n' > "$T/v3/lints/lint-zzz-ok.sh"
  start=$SECONDS
  rc=0; out="$(SOIF_RUN_LIMIT=2 CDF_HOME="$LIVE" HANG_DIR="$T/v3" bash "$LINTS" "$T/v3/lints" 2>&1)" || rc=$?
  elapsed=$((SECONDS - start))
  gc="$(gc_state "$T/v3")"
  if [ "$rc" = 1 ] && [ "$gc" = dead ] && [ "$elapsed" -le 25 ] \
     && printf '%s\n' "$out" | grep -q '^KILLED (limit 2s)  lint-aaa-hang\.sh$' \
     && printf '%s\n' "$out" | grep -q '^PASS  lint-zzz-ok\.sh$' \
     && printf '%s\n' "$out" | grep -q '^run-lints: 2 lints — 1 passed, 0 failed, 1 killed (watchdog, limit 2s)'; then
    pass "V3: the hanging lint was killed after ${elapsed}s with its grandchild, named KILLED (limit 2s); the next lint ran; rc 1"
  else
    fail_ "V3" "rc=$rc elapsed=${elapsed}s grandchild=$gc out=$(printf '%s' "$out" | tr '\n' '|')"
  fi

  echo "=== V4: live aggregator slice kills a hanging child, replays the [WATCHDOG] line ==="
  if build_slice "$T/v4" "$AGG" "$WRAP" && mk_hang "$T/v4/tests/child-kill.sh"; then
    start=$SECONDS
    rc=0; SOIF_RUN_LIMIT=2 CDF_HOME="$LIVE" HANG_DIR="$T/v4" bash "$T/v4/tests/driver.sh" > "$T/v4/out" 2>&1 || rc=$?
    elapsed=$((SECONDS - start))
    gc="$(gc_state "$T/v4")"
    if [ "$rc" = 2 ] && [ "$gc" = dead ] && [ "$elapsed" -le 25 ] \
       && grep -q '^  \[KILLED\] tests/child-kill\.sh FAILED (run for details) — KILLED (limit 2s)$' "$T/v4/out" \
       && grep -q '\[WATCHDOG\] KILLED reason=limit' "$T/v4/out" \
       && grep -q '^  \[PASS\] OK-PASSLABEL$' "$T/v4/out" \
       && grep -q '^DRIVER-END PASS=1 FAIL=1 KILLED=1$' "$T/v4/out"; then
      pass "V4: hanging child killed after ${elapsed}s (grandchild dead), [KILLED] by name, [WATCHDOG] line replayed, sibling ran; exit 2"
    else
      fail_ "V4" "rc=$rc elapsed=${elapsed}s grandchild=$gc out=$(tr '\n' '|' < "$T/v4/out")"
    fi
  else
    fail_ "V4" "could not build the aggregator slice"
  fi
else
  echo "=== V1-V4: LIVE cases SKIPPED, NOT PASSED ==="
  skip_ "V1 live tree kill" "$LIVE_WHY"
  skip_ "V2 live stdin pass-through" "$LIVE_WHY"
  skip_ "V3 live run-lints kill" "$LIVE_WHY"
  skip_ "V4 live aggregator kill" "$LIVE_WHY"
fi

# ---------------------------------------------------------------
# M — mutation proofs on COPIES
# ---------------------------------------------------------------
mkdir -p "$T/mut" && cp "$GR" "$T/mut/guardrails.sh"

echo "=== M1: neuter BL-374-WRAP-PRESENT → 4.6.0 clone no longer used ==="
export STANDIN_LOG="$T/m1.log"
if mutate "$WRAP" "$T/mut/m1.sh" 'BL-374-WRAP-PRESENT' '    :'; then
  out="$(WRAP_FILE="$T/mut/m1.sh" with_wrap "$T/c460" 'soif_run_limited 7 -- true; echo "mode=$SOIF_RUN_LIMITED_MODE"')"
  if [ ! -f "$STANDIN_LOG" ] && printf '%s\n' "$out" | grep -q '^mode=absent$'; then
    pass "M1: mutant never reaches cdf_run_limited (RED as expected)"
  else
    fail_ "M1" "mutation ineffective: log=$(cat "$STANDIN_LOG" 2>/dev/null | tr '\n' ',') out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M1" "mutation did not land (marker BL-374-WRAP-PRESENT missing, duplicated or unchanged)"
fi

echo "=== M2: neuter BL-374-WRAP-VERSION-BELOW → 4.5.0 wrongly treated as present ==="
export STANDIN_LOG="$T/m2.log"
if mutate "$WRAP" "$T/mut/m2.sh" 'BL-374-WRAP-VERSION-BELOW' '    :'; then
  out="$(WRAP_FILE="$T/mut/m2.sh" with_wrap "$T/c450" 'soif_run_limited 7 -- true; echo "mode=$SOIF_RUN_LIMITED_MODE"')"
  if [ -f "$STANDIN_LOG" ] && printf '%s\n' "$out" | grep -q '^mode=present$'; then
    pass "M2: mutant sources a 4.5.0 clone's file (RED as expected)"
  else
    fail_ "M2" "mutation ineffective: out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M2" "mutation did not land"
fi

echo "=== M3: neuter BL-374-WRAP-FILE → the missing file is no longer the named reason ==="
if mutate "$WRAP" "$T/mut/m3.sh" 'BL-374-WRAP-FILE' '    :'; then
  out="$(WRAP_FILE="$T/mut/m3.sh" with_wrap "$T/c460nf" 'echo "mode=$SOIF_RUN_LIMITED_MODE"')"
  if ! printf '%s\n' "$out" | grep -q 'but has no scripts/run-limited\.sh'; then
    pass "M3: mutant loses the file-missing reason (RED as expected)"
  else
    fail_ "M3" "mutation ineffective: out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M3" "mutation did not land"
fi

echo "=== M4: neuter BL-374-WRAP-CLONE → a missing clone is no longer the named reason ==="
if mutate "$WRAP" "$T/mut/m4.sh" 'BL-374-WRAP-CLONE' '    :'; then
  out="$(WRAP_FILE="$T/mut/m4.sh" with_wrap "$T/nope" 'echo "mode=$SOIF_RUN_LIMITED_MODE"')"
  if ! printf '%s\n' "$out" | grep -q 'no Development Guardrails clone at'; then
    pass "M4: mutant loses the clone-missing reason (RED as expected)"
  else
    fail_ "M4" "mutation ineffective: out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M4" "mutation did not land"
fi

echo "=== M5: BL-374-WRAP-RUN-LIMITED → plain run; the limit never reaches cdf_run_limited ==="
export STANDIN_LOG="$T/m5.log"
if mutate "$WRAP" "$T/mut/m5.sh" 'BL-374-WRAP-RUN-LIMITED' '    "$@"'; then
  out="$(WRAP_FILE="$T/mut/m5.sh" with_wrap "$T/c460" 'soif_run_limited 7 -- true; echo "rc=$?"')"
  if [ ! -f "$STANDIN_LOG" ] && printf '%s\n' "$out" | grep -q '^rc=0$'; then
    pass "M5: mutant runs the child outside the watchdog (RED as expected)"
  else
    fail_ "M5" "mutation ineffective: log=$(cat "$STANDIN_LOG" 2>/dev/null | tr '\n' ',') out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M5" "mutation did not land"
fi

echo "=== M6: BL-374-WRAP-NAME-124 → 124 unnamed ==="
if mutate "$WRAP" "$T/mut/m6.sh" 'BL-374-WRAP-NAME-124' '    124) echo "" ;;'; then
  out="$(WRAP_FILE="$T/mut/m6.sh" with_wrap "$T/c460" 'echo "a=$(soif_run_limited_outcome 124 7)"')"
  if printf '%s\n' "$out" | grep -q '^a=$'; then
    pass "M6: mutant folds 124 into an unnamed failure (RED as expected)"
  else
    fail_ "M6" "mutation ineffective: out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M6" "mutation did not land"
fi

echo "=== M7: BL-374-AGG-CHILD → the child runs plainly; the kill-token child PASSES ==="
export STANDIN_LOG="$T/m7.log"
if mutate "$AGG" "$T/mut/agg7.sh" 'BL-374-AGG-CHILD' '  bash "$SCRIPT_DIR/$rel" "$@" > "$SUITE_CHILD_LOG" 2>&1 || rc=$?' && build_slice "$T/m7" "$T/mut/agg7.sh" "$WRAP"; then
  rc=0; STANDIN_KILL_TOKEN=child-kill CDF_HOME="$T/c460" HANG_DIR="$T/m7" bash "$T/m7/tests/driver.sh" > "$T/m7/out" 2>&1 || rc=$?
  if grep -q '^  \[PASS\] KILL-PASSLABEL$' "$T/m7/out" && ! grep -q '\[KILLED\]' "$T/m7/out" && [ ! -f "$STANDIN_LOG" ]; then
    pass "M7: mutant's children bypass the watchdog (RED as expected)"
  else
    fail_ "M7" "mutation ineffective: rc=$rc out=$(tr '\n' '|' < "$T/m7/out")"
  fi
else
  fail_ "M7" "mutation did not land or the slice could not be built"
fi

echo "=== M8: neuter BL-374-AGG-NAMED → no [KILLED] line, kill uncounted ==="
export STANDIN_LOG="$T/m8.log"
if mutate "$AGG" "$T/mut/agg8.sh" 'BL-374-AGG-NAMED' '    :' && build_slice "$T/m8" "$T/mut/agg8.sh" "$WRAP"; then
  rc=0; STANDIN_KILL_TOKEN=child-kill CDF_HOME="$T/c460" HANG_DIR="$T/m8" bash "$T/m8/tests/driver.sh" > "$T/m8/out" 2>&1 || rc=$?
  if ! grep -q '\[KILLED\]' "$T/m8/out" && grep -q '^DRIVER-END PASS=1 FAIL=1 KILLED=0$' "$T/m8/out"; then
    pass "M8: mutant drops the kill from the tally (RED as expected)"
  else
    fail_ "M8" "mutation ineffective: rc=$rc out=$(tr '\n' '|' < "$T/m8/out")"
  fi
else
  fail_ "M8" "mutation did not land or the slice could not be built"
fi

echo "=== M9: BL-374-LINTS-CHILD → lints run plainly; the kill-token lint PASSES ==="
export STANDIN_LOG="$T/m9.log"
if mutate "$LINTS" "$T/mut/lints9.sh" 'BL-374-LINTS-CHILD' '  bash "$lint" >/dev/null 2>&1 || rc=$?' && mk_lints_copy "$T/m9" "$T/mut/lints9.sh" "$WRAP"; then
  rc=0; out="$(STANDIN_KILL_TOKEN=lint-aaa-kill CDF_HOME="$T/c460" bash "$T/m9/scripts/run-lints.sh" "$T/lints" 2>&1)" || rc=$?
  if printf '%s\n' "$out" | grep -q '^PASS  lint-aaa-kill\.sh$' && ! printf '%s\n' "$out" | grep -q 'KILLED (limit' && [ ! -f "$STANDIN_LOG" ]; then
    pass "M9: mutant's lints bypass the watchdog (RED as expected)"
  else
    fail_ "M9" "mutation ineffective: rc=$rc out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M9" "mutation did not land or the copy could not be built"
fi

echo "=== M10: neuter BL-374-LINTS-NAMED → the killed lint is not named ==="
export STANDIN_LOG="$T/m10.log"
if mutate "$LINTS" "$T/mut/lints10.sh" 'BL-374-LINTS-NAMED' '    :' && mk_lints_copy "$T/m10" "$T/mut/lints10.sh" "$WRAP"; then
  rc=0; out="$(STANDIN_KILL_TOKEN=lint-aaa-kill CDF_HOME="$T/c460" bash "$T/m10/scripts/run-lints.sh" "$T/lints" 2>&1)" || rc=$?
  if ! printf '%s\n' "$out" | grep -q '^KILLED (limit 3600s)  lint-aaa-kill\.sh$'; then
    pass "M10: mutant loses the KILLED line (RED as expected)"
  else
    fail_ "M10" "mutation ineffective: rc=$rc out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M10" "mutation did not land or the copy could not be built"
fi

echo ""
if [ "$SKIPPED" -gt 0 ]; then
  echo "## V1-V4 are SKIPPED, NOT PASSED: $LIVE_WHY"
fi
echo "Results: $PASSED passed, $FAILED failed, $SKIPPED skipped"
[ "$FAILED" -eq 0 ]
