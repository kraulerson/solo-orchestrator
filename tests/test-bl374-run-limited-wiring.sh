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
#             grandchild, rc 124 reaches the tally by name, stdin passes through,
#             and a SIGINT to the runner stops the run and ends the running
#             child. Below 4.6.0 (the CI pin was CDF 4.4.1 until `## BL-374:`'s
#             follow-up moved it to 4.6.0) they SKIP BY
#             NAME and are counted; a skip is not a pass and the tally says so.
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
#   W7  SOIF_RUN_LIMIT: default 3600; honoured; a non-number, 0 and a value of
#       more than nine digits (the Guardrails' own bound) refuse (rc 2)
#   W8  4.6.0 whose scripts/run-limited.sh does not parse, or exits when
#       sourced → the "could not be sourced" absence line; the runner survives
#   L1  run-lints: a killed lint is printed by name as KILLED (limit Ns), the
#       sweep continues, the summary counts it separately, rc 1
#   L2  run-lints: SOIF_RUN_LIMIT reaches every lint's cdf_run_limited call
#   L3  run-lints: killed alone (nothing failed) is still rc 1
#   L4  run-lints with no clone: one absence line, lints run plainly
#   L5  run-lints with SOIF_RUN_LIMIT=abc: rc 2, no lint ran
#   L6  run-lints pins the ledger to <repo>/.claude/watchdog.jsonl unless set
#   A1  aggregator slice: a killed child → [KILLED] <label> — KILLED (limit Ns);
#       PASS/FAIL siblings unchanged; KILLED counted apart from FAIL; exit
#       FAIL+KILLED; the replay header names exit 124; with SOIF_RUN_LIMIT=42
#       the name says 42s
#   A2  the real aggregator's summary and exit carry the KILLED count (static)
#   A3  the slice pins the ledger to <root>/.claude/watchdog.jsonl unless set
#   A4  the slice with SOIF_RUN_LIMIT=abc: rc 2, no child ran
#   A5  a child's OWN exit 124 is a FAIL "(exit 124, not the watchdog's)", not
#       a kill: the kill needs the `[WATCHDOG] KILLED reason=` line in its log
#   A6  the real SUMMARY section: no KILLED text in absent mode; KILLED: N and
#       the "Killed by the watchdog" block in present mode; exit FAIL+KILLED
#   V1  live: a child + grandchild outliving a 2 s limit is killed as a tree;
#       rc 124; the [WATCHDOG] KILLED line and a ledger row say reason=limit
#   V2  live: stdin passes through and a normal rc (7) is propagated unchanged
#   V3  live: run-lints kills a hanging lint (grandchild too) and names it
#   V4  live: the aggregator slice kills a hanging child, replays the
#       [WATCHDOG] line, and the sibling after it still runs
#   I1  live: SIGINT to the aggregator's process group (Ctrl-C's shape) → the
#       run stops with rc 130 within seconds, the running child is ended as
#       launcher-gone, no FAIL line for it, the next child never starts
#   I2  live: SIGINT to the child's wrapper subshell alone → same stop, named
#   I3  live: I1 for scripts/run-lints.sh
#   I4  live: I2 for scripts/run-lints.sh
#   M1-M20, MI1-MI5 mutation proofs: each `# BL-374-*` decision line neutered
#       or weakened on a COPY turns its case red; every mutation is asserted
#       to have landed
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
# `## BL-374:` a live case with no 4.6.0 source SKIPS locally but FAILS under CI,
# where the pinned fixture is a hard dependency (`## BL-322:` S5, the helper's X7):
# a CI leg must not go green with the watchdog untested.
live_gap_() { if [ -n "${CI:-}" ]; then fail_ "$1" "CI is set and the live cases cannot run: $2"; else skip_ "$1" "$2"; fi; }   # BL-374-LIVE-CI-FAIL

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# Every kill in this suite records to scratch, never to the repository's .claude/.
export CDF_WATCHDOG_LEDGER="$T/ledger.jsonl"

# shellcheck source=/dev/null
. "$GR" || { echo "  [FAIL] setup — cannot source scripts/lib/guardrails.sh"; echo ""; echo "Results: 0 passed, 1 failed"; exit 1; }

# ---------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------

# mk_standin DIR VERSION [nofile|syntax|exits] — a stand-in Guardrails clone:
# FRAMEWORK_VERSION and a scripts/run-limited.sh whose cdf_run_limited appends
# the LIMIT it was given to $STANDIN_LOG, prints the watchdog's own KILLED line
# to stderr and returns $STANDIN_KILL_RC (124) for a command naming
# $STANDIN_KILL_TOKEN, and otherwise runs the command. It tests Solo's wiring,
# not the Guardrails' kill — the live cases do that. `nofile` omits the script;
# `syntax` makes it unparseable; `exits` makes it exit when sourced.
mk_standin() {
  mkdir -p "$1/scripts" || return 1
  printf '%s\n' "$2" > "$1/FRAMEWORK_VERSION" || return 1
  case "${3:-}" in
    nofile) return 0 ;;
    syntax) printf 'if then fi\n' > "$1/scripts/run-limited.sh"; return 0 ;;
    exits)  printf 'exit 0\n' > "$1/scripts/run-limited.sh"; return 0 ;;
  esac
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

# mk_sleeper FILE TAG — records its own pid as $HANG_DIR/TAG.pid, then becomes
# `sleep 20` (exec: one process, so the recorded pid IS the sleeper).
mk_sleeper() {
  printf '%s\n' '#!/usr/bin/env bash' "echo \$\$ > \"\${HANG_DIR:?HANG_DIR unset}/$2.pid\"" 'exec sleep 20' > "$1"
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

# pids_state DIR TAG... — dead when every TAG.pid in DIR names a dead process (a
# missing file counts as dead: that sleeper never started); else alive:<pids>,
# and the survivors are ended so nothing outlives the suite.
pids_state() {
  local d="$1" t="" p="" alive=""
  shift
  for t in "$@"; do
    p="$(cat "$d/$t.pid" 2>/dev/null || :)"
    [ -n "$p" ] || continue
    if kill -0 "$p" 2>/dev/null; then alive="$alive $p"; kill -9 "$p" 2>/dev/null; fi
  done
  if [ -z "$alive" ]; then echo dead; else echo "alive:$alive"; fi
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

# build_slice ROOT AGG_FILE WRAP_FILE CHILD... — ROOT/tests/driver.sh is AGG_FILE
# from line 1 through # BL-184-CHILD-EVIDENCE-END (the shipped run_child_suite,
# as tests/test-bl184-child-suite-evidence.sh slices it) plus a driver body that
# runs each CHILD (a script name under ROOT/tests the caller writes) with the
# pass-label CHILD-PASSLABEL, prints DRIVER-END with the three counts and exits
# FAIL+KILLED. The wrapper and guardrails.sh are planted under ROOT/scripts/lib
# and the CDF preflight is stubbed.
build_slice() {
  local root="$1" agg="$2" wrap="$3" c=""
  shift 3
  mkdir -p "$root/tests" "$root/scripts/lib" || return 1
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$root/scripts/check-cdf-preflight.sh"
  cp "$wrap" "$root/scripts/lib/run-limited-wrap.sh" && cp "$GR" "$root/scripts/lib/guardrails.sh" || return 1
  sed -n '1,/^# BL-184-CHILD-EVIDENCE-END/p' "$agg" > "$root/tests/driver.sh"
  grep -q '^run_child_suite() {' "$root/tests/driver.sh" || return 1
  {
    echo ''
    echo 'section "BL-374 driver"'
    for c in "$@"; do echo "run_child_suite \"tests/$c.sh\" \"$c-PASSLABEL\""; done
    echo 'echo "DRIVER-END PASS=$PASS FAIL=$FAIL KILLED=$KILLED"'
    echo 'rm -rf "$TEST_DIR"'
    echo 'rm -f "$SUITE_CHILD_LOG"'
    echo 'exit $((FAIL + KILLED))'
  } >> "$root/tests/driver.sh"
}

# std_children ROOT — child-kill (passes when run plainly; the stand-in returns
# 124 for it by name), child-ok, child-red.
std_children() {
  printf '%s\n' '#!/usr/bin/env bash' 'echo "kill child ran plainly"' 'exit 0' > "$1/tests/child-kill.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'echo ok' 'exit 0' > "$1/tests/child-ok.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'echo "  [FAIL] R1: RED-CASE"' 'exit 1' > "$1/tests/child-red.sh"
}

# summary_run AGG_FILE MODE KILLED FAIL ROWS — runs AGG_FILE's real SUMMARY
# section (from `section "TEST SUMMARY"` to the end) with those counts and
# RESULTS rows; prints its output and a final RC=<rc> line.
summary_run() {
  local agg="$1" mode="$2" k="$3" f="$4" rows="$5" s=""
  s="$T/summary-$mode-$k-$f.sh"
  {
    echo 'set -uo pipefail'
    echo "PASS=2; FAIL=$f; KILLED=$k; WARN=0; RESULTS=\"$rows\""
    echo "SOIF_RUN_LIMITED_MODE=$mode; SOIF_RUN_LIMIT=3600"
    echo "RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; NC=''"
    echo 'section() { :; }'
    echo 'TEST_DIR="$(mktemp -d)"; SUITE_CHILD_LOG="$(mktemp)"'
    sed -n '/^section "TEST SUMMARY"/,$p' "$agg"
  } > "$s"
  bash "$s" 2>&1; echo "RC=$?"
}

# sig_scenario KIND RUNNER_CMD... — KIND `group`: SIGINT to the runner's whole
# process group, Ctrl-C's shape (the runner and the wrapper subshell get it; the
# child and its sidecar, in groups of their own, do not). KIND `subshell`:
# SIGINT to the wrapper subshell alone. Starts RUNNER_CMD in its own process
# group with stdout+stderr in $SIG_OUT, gives the first child 2 s to be running,
# signals, then waits up to 8 s for the runner to exit. Sets SIG_PID, SIG_RC
# (the runner's rc, `running` when it did not exit in time) and SIG_ELAPSED.
sig_scenario() {
  local kind="$1" sub="" i=0
  shift
  set -m
  "$@" > "$SIG_OUT" 2>&1 < /dev/null &
  SIG_PID=$!
  set +m
  sleep 2
  if [ "$kind" = subshell ]; then
    sub="$(ps -Ao pid=,ppid= | awk -v p="$SIG_PID" '$2==p{print $1}')"
    if [ "$(printf '%s\n' "$sub" | grep -c .)" != 1 ]; then
      SIG_RC="no-single-subshell:$(printf '%s' "$sub" | tr '\n' ',')"; SIG_ELAPSED=0
      sig_cleanup; return 0
    fi
    kill -INT "$sub" 2>/dev/null
  else
    kill -INT -- "-$SIG_PID" 2>/dev/null
  fi
  SIG_RC=running
  i=0
  while [ "$i" -lt 8 ]; do
    if ! kill -0 "$SIG_PID" 2>/dev/null; then wait "$SIG_PID" 2>/dev/null; SIG_RC=$?; break; fi
    sleep 1; i=$((i + 1))
  done
  SIG_ELAPSED=$i
}
# sig_cleanup — ends a runner a mutant left running (TERM to its group; its
# sidecars then end the children as launcher-gone) and waits for it.
sig_cleanup() {
  kill -TERM -- "-$SIG_PID" 2>/dev/null
  wait "$SIG_PID" 2>/dev/null || :
  sleep 4
}
SIG_OUT=""; SIG_PID=""; SIG_RC=""; SIG_ELAPSED=0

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
mk_standin "$T/c460syn" 4.6.0 syntax
mk_standin "$T/c460exit" 4.6.0 exits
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
rc=0; out="$(SOIF_RUN_LIMIT=1234567890 with_wrap "$T/c460" 'echo "reached"')" || rc=$?
if [ "$rc" = 2 ] && printf '%s\n' "$out" | grep -q 'SOIF_RUN_LIMIT.*too large' && ! printf '%s\n' "$out" | grep -q '^reached$'; then
  pass "W7: SOIF_RUN_LIMIT=1234567890 (ten digits, which the Guardrails reject) refuses with rc 2 before anything runs"
else
  fail_ "W7 digits" "rc=$rc out=$(printf '%s' "$out" | tr '\n' '|')"
fi

echo "=== W8: 4.6.0 whose run-limited.sh does not parse, or exits when sourced ==="
out="$(with_wrap "$T/c460syn" 'soif_run_limited 5 -- sh -c "exit 4"; echo "rc=$?"')"
if printf '%s\n' "$out" | grep -q '^\[WATCHDOG\] absent: .*could not be sourced, or defines no cdf_run_limited' \
   && printf '%s\n' "$out" | grep -q '^rc=4$'; then
  pass "W8: an unparseable run-limited.sh → the unsourceable absence line; child ran, rc 4 kept"
else
  fail_ "W8 syntax" "out=$(printf '%s' "$out" | tr '\n' '|')"
fi
out="$(with_wrap "$T/c460exit" 'soif_run_limited 5 -- sh -c "exit 4"; echo "rc=$?"')"
if printf '%s\n' "$out" | grep -q '^\[WATCHDOG\] absent: .*could not be sourced, or defines no cdf_run_limited' \
   && printf '%s\n' "$out" | grep -q '^rc=4$'; then
  pass "W8: a run-limited.sh that exits when sourced → the same absence line; the runner survived"
else
  fail_ "W8 exits" "out=$(printf '%s' "$out" | tr '\n' '|')"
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

echo "=== L5: SOIF_RUN_LIMIT=abc — rc 2, no lint ran ==="
export STANDIN_LOG="$T/l5.log"
rc=0; out="$(SOIF_RUN_LIMIT=abc CDF_HOME="$T/c460" bash "$LINTS" "$T/lints" 2>&1)" || rc=$?
if [ "$rc" = 2 ] && printf '%s\n' "$out" | grep -q 'SOIF_RUN_LIMIT' \
   && ! printf '%s\n' "$out" | grep -qE '^(PASS|FAIL|KILLED)' && [ ! -f "$STANDIN_LOG" ]; then
  pass "L5: a bad limit refuses the whole sweep with rc 2 — no PASS/FAIL/KILLED line, nothing ran"
else
  fail_ "L5" "rc=$rc out=$(printf '%s' "$out" | tr '\n' '|')"
fi

echo "=== L6: the ledger is pinned to <repo>/.claude/watchdog.jsonl unless set ==="
mkdir -p "$T/lints-env" "$T/l6" && printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${CDF_WATCHDOG_LEDGER:-UNSET}" > "${HANG_DIR:?}/ledger-seen"\nexit 0\n' > "$T/lints-env/lint-aaa-env.sh"
export STANDIN_LOG="$T/l6.log"
rc=0; CDF_WATCHDOG_LEDGER= CDF_HOME="$T/c460" HANG_DIR="$T/l6" bash "$LINTS" "$T/lints-env" >/dev/null 2>&1 || rc=$?
seen="$(cat "$T/l6/ledger-seen" 2>/dev/null || echo MISSING)"
rc2=0; CDF_WATCHDOG_LEDGER="$T/own.jsonl" CDF_HOME="$T/c460" HANG_DIR="$T/l6" bash "$LINTS" "$T/lints-env" >/dev/null 2>&1 || rc2=$?
seen2="$(cat "$T/l6/ledger-seen" 2>/dev/null || echo MISSING)"
if [ "$rc" = 0 ] && [ "$seen" = "$REPO_ROOT/.claude/watchdog.jsonl" ] && [ "$rc2" = 0 ] && [ "$seen2" = "$T/own.jsonl" ]; then
  pass "L6: unset → $REPO_ROOT/.claude/watchdog.jsonl; a preset CDF_WATCHDOG_LEDGER is kept"
else
  fail_ "L6" "rc=$rc seen=$seen rc2=$rc2 seen2=$seen2"
fi

# ---------------------------------------------------------------
# A — the aggregator's run_child_suite, sliced like BL-184 does
# ---------------------------------------------------------------
echo "=== A1: a killed child is [KILLED] by name, counted apart, exit FAIL+KILLED ==="
if build_slice "$T/a1" "$AGG" "$WRAP" child-kill child-ok child-red && std_children "$T/a1"; then
  export STANDIN_LOG="$T/a1.log"
  rc=0; STANDIN_KILL_TOKEN=child-kill CDF_HOME="$T/c460" HANG_DIR="$T/a1" bash "$T/a1/tests/driver.sh" > "$T/a1/out" 2>&1 || rc=$?
  if grep -q '^  \[KILLED\] tests/child-kill\.sh FAILED (run for details) — KILLED (limit 3600s)$' "$T/a1/out" \
     && grep -q '^  \[PASS\] child-ok-PASSLABEL$' "$T/a1/out" \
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
  export STANDIN_LOG="$T/a1b.log"
  rc=0; SOIF_RUN_LIMIT=42 STANDIN_KILL_TOKEN=child-kill CDF_HOME="$T/c460" HANG_DIR="$T/a1" bash "$T/a1/tests/driver.sh" > "$T/a1/out42" 2>&1 || rc=$?
  if grep -q '^  \[KILLED\] tests/child-kill\.sh FAILED (run for details) — KILLED (limit 42s)$' "$T/a1/out42" && [ "$(sort -u "$STANDIN_LOG" 2>/dev/null | tr '\n' ',')" = "42," ]; then
    pass "A1: with SOIF_RUN_LIMIT=42 the KILLED line says 42s and 42 reached every call"
  else
    fail_ "A1 limit 42" "rc=$rc log=$(cat "$STANDIN_LOG" 2>/dev/null | tr '\n' ',') out=$(tr '\n' '|' < "$T/a1/out42")"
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

echo "=== A3: the slice pins the ledger to <root>/.claude/watchdog.jsonl unless set ==="
if build_slice "$T/a3" "$AGG" "$WRAP" child-env; then
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${CDF_WATCHDOG_LEDGER:-UNSET}" > "${HANG_DIR:?}/ledger-seen"\nexit 0\n' > "$T/a3/tests/child-env.sh"
  export STANDIN_LOG="$T/a3.log"
  rc=0; CDF_WATCHDOG_LEDGER= CDF_HOME="$T/c460" HANG_DIR="$T/a3" bash "$T/a3/tests/driver.sh" > "$T/a3/out" 2>&1 || rc=$?
  seen="$(cat "$T/a3/ledger-seen" 2>/dev/null || echo MISSING)"
  rc2=0; CDF_WATCHDOG_LEDGER="$T/own.jsonl" CDF_HOME="$T/c460" HANG_DIR="$T/a3" bash "$T/a3/tests/driver.sh" > "$T/a3/out2" 2>&1 || rc2=$?
  seen2="$(cat "$T/a3/ledger-seen" 2>/dev/null || echo MISSING)"
  if [ "$rc" = 0 ] && [ "$seen" = "$T/a3/.claude/watchdog.jsonl" ] && [ "$rc2" = 0 ] && [ "$seen2" = "$T/own.jsonl" ]; then
    pass "A3: unset → <root>/.claude/watchdog.jsonl; a preset CDF_WATCHDOG_LEDGER is kept"
  else
    fail_ "A3" "rc=$rc seen=$seen rc2=$rc2 seen2=$seen2 out=$(tr '\n' '|' < "$T/a3/out")"
  fi
else
  fail_ "A3" "could not build the aggregator slice"
fi

echo "=== A4: the slice with SOIF_RUN_LIMIT=abc — rc 2, no child ran ==="
if build_slice "$T/a4" "$AGG" "$WRAP" child-ok child-red && std_children "$T/a4"; then
  export STANDIN_LOG="$T/a4.log"
  rc=0; SOIF_RUN_LIMIT=abc CDF_HOME="$T/c460" HANG_DIR="$T/a4" bash "$T/a4/tests/driver.sh" > "$T/a4/out" 2>&1 || rc=$?
  if [ "$rc" = 2 ] && grep -q 'SOIF_RUN_LIMIT' "$T/a4/out" && ! grep -qE '\[(PASS|FAIL|KILLED)\]|DRIVER-END' "$T/a4/out" && [ ! -f "$STANDIN_LOG" ]; then
    pass "A4: a bad limit refuses the whole run with rc 2 — no child ran, no tally line"
  else
    fail_ "A4" "rc=$rc out=$(tr '\n' '|' < "$T/a4/out")"
  fi
else
  fail_ "A4" "could not build the aggregator slice"
fi

echo "=== A5: a child's OWN exit 124 is a FAIL, not a kill ==="
if build_slice "$T/a5" "$AGG" "$WRAP" child-own124 child-ok && std_children "$T/a5"; then
  printf '%s\n' '#!/usr/bin/env bash' 'echo "I exit 124 on my own"' 'exit 124' > "$T/a5/tests/child-own124.sh"
  export STANDIN_LOG="$T/a5.log"
  rc=0; CDF_HOME="$T/c460" HANG_DIR="$T/a5" bash "$T/a5/tests/driver.sh" > "$T/a5/out" 2>&1 || rc=$?
  if grep -q '^  \[FAIL\] tests/child-own124\.sh FAILED (run for details) (exit 124, not the watchdog'"'"'s)$' "$T/a5/out" \
     && ! grep -q '\[KILLED\]' "$T/a5/out" \
     && grep -q '^DRIVER-END PASS=1 FAIL=1 KILLED=0$' "$T/a5/out" && [ "$rc" = 1 ]; then
    pass "A5: exit 124 without the [WATCHDOG] KILLED line is a FAIL named '(exit 124, not the watchdog's)'; KILLED=0; exit 1"
  else
    fail_ "A5" "rc=$rc out=$(tr '\n' '|' < "$T/a5/out")"
  fi
else
  fail_ "A5" "could not build the aggregator slice"
fi

echo "=== A6: the real SUMMARY section — KILLED shown only in present mode; exit FAIL+KILLED ==="
out="$(summary_run "$AGG" absent 0 0 '')"
if ! printf '%s\n' "$out" | grep -qi 'killed' && printf '%s\n' "$out" | grep -q 'ALL TESTS PASSED' && printf '%s\n' "$out" | grep -q '^RC=0$'; then
  pass "A6: absent mode, nothing killed → no KILLED text at all; ALL TESTS PASSED; rc 0"
else
  fail_ "A6 absent" "out=$(printf '%s' "$out" | tr '\n' '|')"
fi
out="$(summary_run "$AGG" absent 0 1 'FAIL|tests/y.sh FAILED (run for details)\n')"
if printf '%s\n' "$out" | grep -q '^1 FAILURE(S) DETECTED$' && ! printf '%s\n' "$out" | grep -qi 'killed' && printf '%s\n' "$out" | grep -q '^RC=1$'; then
  pass "A6: absent mode, one failure → the pre-BL-374 line, no KILLED text; rc 1"
else
  fail_ "A6 absent-fail" "out=$(printf '%s' "$out" | tr '\n' '|')"
fi
out="$(summary_run "$AGG" present 0 0 '')"
if printf '%s\n' "$out" | grep -q '^  KILLED: 0 ' && printf '%s\n' "$out" | grep -q 'ALL TESTS PASSED' && printf '%s\n' "$out" | grep -q '^RC=0$'; then
  pass "A6: present mode, nothing killed → 'KILLED: 0' in the tally; ALL TESTS PASSED; rc 0"
else
  fail_ "A6 present-clean" "out=$(printf '%s' "$out" | tr '\n' '|')"
fi
out="$(summary_run "$AGG" present 1 0 'KILLED|tests/x.sh FAILED (run for details) — KILLED (limit 3600s)\n')"
if printf '%s\n' "$out" | grep -q '^0 FAILURE(S) DETECTED, 1 KILLED BY THE WATCHDOG$' \
   && printf '%s\n' "$out" | grep -q '^Killed by the watchdog' \
   && printf '%s\n' "$out" | grep -q '^  • tests/x\.sh FAILED (run for details) — KILLED (limit 3600s)$' \
   && ! printf '%s\n' "$out" | grep -q '^Failures:$' \
   && printf '%s\n' "$out" | grep -q '^RC=1$'; then
  pass "A6: present mode, one kill, no failure → its own block and line; no Failures: block; rc 1"
else
  fail_ "A6 present-killed" "out=$(printf '%s' "$out" | tr '\n' '|')"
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
  if build_slice "$T/v4" "$AGG" "$WRAP" child-kill child-ok child-red && std_children "$T/v4" && mk_hang "$T/v4/tests/child-kill.sh"; then
    start=$SECONDS
    rc=0; SOIF_RUN_LIMIT=2 CDF_HOME="$LIVE" HANG_DIR="$T/v4" bash "$T/v4/tests/driver.sh" > "$T/v4/out" 2>&1 || rc=$?
    elapsed=$((SECONDS - start))
    gc="$(gc_state "$T/v4")"
    if [ "$rc" = 2 ] && [ "$gc" = dead ] && [ "$elapsed" -le 25 ] \
       && grep -q '^  \[KILLED\] tests/child-kill\.sh FAILED (run for details) — KILLED (limit 2s)$' "$T/v4/out" \
       && grep -q '\[WATCHDOG\] KILLED reason=limit' "$T/v4/out" \
       && grep -q '^  \[PASS\] child-ok-PASSLABEL$' "$T/v4/out" \
       && grep -q '^DRIVER-END PASS=1 FAIL=1 KILLED=1$' "$T/v4/out"; then
      pass "V4: hanging child killed after ${elapsed}s (grandchild dead), [KILLED] by name, [WATCHDOG] line replayed, sibling ran; exit 2"
    else
      fail_ "V4" "rc=$rc elapsed=${elapsed}s grandchild=$gc out=$(tr '\n' '|' < "$T/v4/out")"
    fi
  else
    fail_ "V4" "could not build the aggregator slice"
  fi

  # ── I — SIGINT: the runner must stop and the running child must not outlive it ──
  echo "=== I1: live — SIGINT to the aggregator's process group (Ctrl-C) ==="
  if build_slice "$T/i1" "$AGG" "$WRAP" c1 c2 c3 && mk_sleeper "$T/i1/tests/c1.sh" c1 && mk_sleeper "$T/i1/tests/c2.sh" c2 && mk_sleeper "$T/i1/tests/c3.sh" c3; then
    SIG_OUT="$T/i1/out"
    CDF_HOME="$LIVE" HANG_DIR="$T/i1" sig_scenario group bash "$T/i1/tests/driver.sh"
    sleep 4
    st="$(pids_state "$T/i1" c1 c2 c3)"
    if [ "$SIG_RC" = 130 ] && [ "$SIG_ELAPSED" -le 5 ] && [ "$st" = dead ] && [ ! -f "$T/i1/c2.pid" ] \
       && grep -q '\[INTERRUPTED\] SIGINT reached the runner' "$SIG_OUT" \
       && ! grep -q '\[FAIL\] tests/c1\.sh' "$SIG_OUT" && ! grep -q 'DRIVER-END' "$SIG_OUT"; then
      pass "I1: runner exited 130 within ${SIG_ELAPSED}s of the SIGINT, said so, c1 ended by its sidecar, c2 never started, no FAIL line for c1"
    else
      fail_ "I1" "rc=$SIG_RC elapsed=${SIG_ELAPSED}s sleepers=$st c2-started=$([ -f "$T/i1/c2.pid" ] && echo yes || echo no) out=$(tr '\n' '|' < "$SIG_OUT")"
      [ "$SIG_RC" = running ] && sig_cleanup
    fi
  else
    fail_ "I1" "could not build the slice"
  fi

  echo "=== I2: live — SIGINT to the child's wrapper subshell alone ==="
  if build_slice "$T/i2" "$AGG" "$WRAP" c1 c2 && mk_sleeper "$T/i2/tests/c1.sh" c1 && mk_sleeper "$T/i2/tests/c2.sh" c2; then
    SIG_OUT="$T/i2/out"
    CDF_HOME="$LIVE" HANG_DIR="$T/i2" sig_scenario subshell bash "$T/i2/tests/driver.sh"
    sleep 4
    st="$(pids_state "$T/i2" c1 c2)"
    if [ "$SIG_RC" = 130 ] && [ "$SIG_ELAPSED" -le 5 ] && [ "$st" = dead ] && [ ! -f "$T/i2/c2.pid" ] \
       && grep -q '\[INTERRUPTED\] tests/c1\.sh' "$SIG_OUT" && ! grep -q '\[FAIL\] tests/c1\.sh' "$SIG_OUT"; then
      pass "I2: a signalled wrapper (exit 130) is INTERRUPTED by name, the run stops with 130, c1 ended, c2 never started"
    else
      fail_ "I2" "rc=$SIG_RC elapsed=${SIG_ELAPSED}s sleepers=$st out=$(tr '\n' '|' < "$SIG_OUT")"
      [ "$SIG_RC" = running ] && sig_cleanup
    fi
  else
    fail_ "I2" "could not build the slice"
  fi

  echo "=== I3: live — SIGINT to run-lints' process group (Ctrl-C) ==="
  mkdir -p "$T/i3/lints" && mk_sleeper "$T/i3/lints/lint-aaa-s1.sh" l1 && mk_sleeper "$T/i3/lints/lint-bbb-s2.sh" l2 && mk_sleeper "$T/i3/lints/lint-ccc-s3.sh" l3
  SIG_OUT="$T/i3/out"
  CDF_HOME="$LIVE" HANG_DIR="$T/i3" sig_scenario group bash "$LINTS" "$T/i3/lints"
  sleep 4
  st="$(pids_state "$T/i3" l1 l2 l3)"
  if [ "$SIG_RC" = 130 ] && [ "$SIG_ELAPSED" -le 5 ] && [ "$st" = dead ] && [ ! -f "$T/i3/l2.pid" ] \
     && grep -q '\[INTERRUPTED\] SIGINT reached run-lints' "$SIG_OUT" && ! grep -q '^FAIL  lint-aaa-s1' "$SIG_OUT" && ! grep -q '^run-lints: ' "$SIG_OUT"; then
    pass "I3: run-lints exited 130 within ${SIG_ELAPSED}s, said so, the running lint ended, the next never started, no FAIL line"
  else
    fail_ "I3" "rc=$SIG_RC elapsed=${SIG_ELAPSED}s sleepers=$st out=$(tr '\n' '|' < "$SIG_OUT")"
    [ "$SIG_RC" = running ] && sig_cleanup
  fi

  echo "=== I4: live — SIGINT to the lint's wrapper subshell alone ==="
  mkdir -p "$T/i4/lints" && mk_sleeper "$T/i4/lints/lint-aaa-s1.sh" l1 && mk_sleeper "$T/i4/lints/lint-bbb-s2.sh" l2
  SIG_OUT="$T/i4/out"
  CDF_HOME="$LIVE" HANG_DIR="$T/i4" sig_scenario subshell bash "$LINTS" "$T/i4/lints"
  sleep 4
  st="$(pids_state "$T/i4" l1 l2)"
  if [ "$SIG_RC" = 130 ] && [ "$SIG_ELAPSED" -le 5 ] && [ "$st" = dead ] && [ ! -f "$T/i4/l2.pid" ] \
     && grep -q '^INTERRUPTED (exit 130)  lint-aaa-s1\.sh$' "$SIG_OUT" && ! grep -q '^FAIL  lint-aaa-s1' "$SIG_OUT"; then
    pass "I4: a signalled wrapper is 'INTERRUPTED (exit 130)  <lint>', run-lints stops with 130, the lint ended, the next never started"
  else
    fail_ "I4" "rc=$SIG_RC elapsed=${SIG_ELAPSED}s sleepers=$st out=$(tr '\n' '|' < "$SIG_OUT")"
    [ "$SIG_RC" = running ] && sig_cleanup
  fi
else
  echo "=== V1-V4, I1-I4: LIVE cases NOT RUN (SKIPPED locally, FAILED under CI) ==="
  live_gap_ "V1 live tree kill" "$LIVE_WHY"
  live_gap_ "V2 live stdin pass-through" "$LIVE_WHY"
  live_gap_ "V3 live run-lints kill" "$LIVE_WHY"
  live_gap_ "V4 live aggregator kill" "$LIVE_WHY"
  live_gap_ "I1 live aggregator Ctrl-C" "$LIVE_WHY"
  live_gap_ "I2 live aggregator wrapper signalled" "$LIVE_WHY"
  live_gap_ "I3 live run-lints Ctrl-C" "$LIVE_WHY"
  live_gap_ "I4 live run-lints wrapper signalled" "$LIVE_WHY"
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
if mutate "$AGG" "$T/mut/agg7.sh" 'BL-374-AGG-CHILD' '  bash "$SCRIPT_DIR/$rel" "$@" > "$SUITE_CHILD_LOG" 2>&1 || rc=$?' && build_slice "$T/m7" "$T/mut/agg7.sh" "$WRAP" child-kill child-ok child-red && std_children "$T/m7"; then
  rc=0; STANDIN_KILL_TOKEN=child-kill CDF_HOME="$T/c460" HANG_DIR="$T/m7" bash "$T/m7/tests/driver.sh" > "$T/m7/out" 2>&1 || rc=$?
  if grep -q '^  \[PASS\] child-kill-PASSLABEL$' "$T/m7/out" && ! grep -q '\[KILLED\]' "$T/m7/out" && [ ! -f "$STANDIN_LOG" ]; then
    pass "M7: mutant's children bypass the watchdog (RED as expected)"
  else
    fail_ "M7" "mutation ineffective: rc=$rc out=$(tr '\n' '|' < "$T/m7/out")"
  fi
else
  fail_ "M7" "mutation did not land or the slice could not be built"
fi

echo "=== M8: neuter BL-374-AGG-NAMED → no [KILLED] line, kill uncounted ==="
export STANDIN_LOG="$T/m8.log"
if mutate "$AGG" "$T/mut/agg8.sh" 'BL-374-AGG-NAMED' '    :' && build_slice "$T/m8" "$T/mut/agg8.sh" "$WRAP" child-kill child-ok child-red && std_children "$T/m8"; then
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

echo "=== M11: neuter BL-374-WRAP-SOURCE → an unparseable run-limited.sh is no longer refused ==="
export STANDIN_LOG="$T/m11.log"
if mutate "$WRAP" "$T/mut/m11.sh" 'BL-374-WRAP-SOURCE' '    :'; then
  out="$(WRAP_FILE="$T/mut/m11.sh" with_wrap "$T/c460syn" 'soif_run_limited 5 -- sh -c "exit 4"; echo "rc=$?"')"
  if ! printf '%s\n' "$out" | grep -q 'could not be sourced, or defines no cdf_run_limited' || ! printf '%s\n' "$out" | grep -q '^rc=4$'; then
    pass "M11: mutant loses the unsourceable refusal — the child no longer runs plainly with its rc (RED as expected)"
  else
    fail_ "M11" "mutation ineffective: out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M11" "mutation did not land"
fi

echo "=== M12: BL-374-LINTS-SOURCE '|| exit 2' → '|| true': a bad limit no longer stops the sweep ==="
export STANDIN_LOG="$T/m12.log"
if mutate "$LINTS" "$T/mut/lints12.sh" 'BL-374-LINTS-SOURCE' '. "$SCRIPT_DIR/lib/run-limited-wrap.sh" || true' && mk_lints_copy "$T/m12" "$T/mut/lints12.sh" "$WRAP"; then
  rc=0; out="$(SOIF_RUN_LIMIT=abc CDF_HOME="$T/c460" bash "$T/m12/scripts/run-lints.sh" "$T/lints" 2>&1)" || rc=$?
  if [ "$rc" != 2 ] || printf '%s\n' "$out" | grep -qE '^(PASS|FAIL|KILLED)'; then
    pass "M12: mutant runs the sweep past a refused limit (rc=$rc) (RED as expected)"
  else
    fail_ "M12" "mutation ineffective: rc=$rc out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M12" "mutation did not land or the copy could not be built"
fi

echo "=== M13: BL-374-AGG-SOURCE '|| exit 2' → '|| true': a bad limit no longer stops the run ==="
export STANDIN_LOG="$T/m13.log"
if mutate "$AGG" "$T/mut/agg13.sh" 'BL-374-AGG-SOURCE' '. "$SCRIPT_DIR/scripts/lib/run-limited-wrap.sh" || true' && build_slice "$T/m13" "$T/mut/agg13.sh" "$WRAP" child-ok child-red && std_children "$T/m13"; then
  rc=0; SOIF_RUN_LIMIT=abc CDF_HOME="$T/c460" HANG_DIR="$T/m13" bash "$T/m13/tests/driver.sh" > "$T/m13/out" 2>&1 || rc=$?
  if [ "$rc" != 2 ] || grep -qE '\[(PASS|FAIL|KILLED)\]|DRIVER-END' "$T/m13/out"; then
    pass "M13: mutant runs children past a refused limit (rc=$rc) (RED as expected)"
  else
    fail_ "M13" "mutation ineffective: rc=$rc out=$(tr '\n' '|' < "$T/m13/out")"
  fi
else
  fail_ "M13" "mutation did not land or the slice could not be built"
fi

echo "=== M14: BL-374-AGG-OUTCOME names 3600 instead of the limit in force ==="
export STANDIN_LOG="$T/m14.log"
if mutate "$AGG" "$T/mut/agg14.sh" 'BL-374-AGG-OUTCOME' '  outcome="$(soif_run_limited_outcome "$rc" 3600)"' && build_slice "$T/m14" "$T/mut/agg14.sh" "$WRAP" child-kill child-ok && std_children "$T/m14"; then
  rc=0; SOIF_RUN_LIMIT=42 STANDIN_KILL_TOKEN=child-kill CDF_HOME="$T/c460" HANG_DIR="$T/m14" bash "$T/m14/tests/driver.sh" > "$T/m14/out" 2>&1 || rc=$?
  if ! grep -q 'KILLED (limit 42s)' "$T/m14/out" && grep -q 'KILLED (limit 3600s)' "$T/m14/out"; then
    pass "M14: mutant names the wrong limit (RED as expected)"
  else
    fail_ "M14" "mutation ineffective: rc=$rc out=$(tr '\n' '|' < "$T/m14/out")"
  fi
else
  fail_ "M14" "mutation did not land or the slice could not be built"
fi

echo "=== M15: BL-374-LINTS-OUTCOME names 3600 instead of the limit in force ==="
export STANDIN_LOG="$T/m15.log"
if mutate "$LINTS" "$T/mut/lints15.sh" 'BL-374-LINTS-OUTCOME' '  outcome="$(soif_run_limited_outcome "$rc" 3600)"' && mk_lints_copy "$T/m15" "$T/mut/lints15.sh" "$WRAP"; then
  rc=0; out="$(SOIF_RUN_LIMIT=42 STANDIN_KILL_TOKEN=lint-aaa-kill CDF_HOME="$T/c460" bash "$T/m15/scripts/run-lints.sh" "$T/lints" 2>&1)" || rc=$?
  if ! printf '%s\n' "$out" | grep -q 'KILLED (limit 42s)' && printf '%s\n' "$out" | grep -q 'KILLED (limit 3600s)  lint-aaa-kill\.sh'; then
    pass "M15: mutant names the wrong limit (RED as expected)"
  else
    fail_ "M15" "mutation ineffective: rc=$rc out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M15" "mutation did not land or the copy could not be built"
fi

echo "=== M16: neuter BL-374-AGG-KILL-EVIDENCE → a child's own 124 is called a kill ==="
export STANDIN_LOG="$T/m16.log"
if mutate "$AGG" "$T/mut/agg16.sh" 'BL-374-AGG-KILL-EVIDENCE' '  :' && build_slice "$T/m16" "$T/mut/agg16.sh" "$WRAP" child-own124 child-ok && std_children "$T/m16"; then
  printf '%s\n' '#!/usr/bin/env bash' 'exit 124' > "$T/m16/tests/child-own124.sh"
  rc=0; CDF_HOME="$T/c460" HANG_DIR="$T/m16" bash "$T/m16/tests/driver.sh" > "$T/m16/out" 2>&1 || rc=$?
  if grep -q '\[KILLED\] tests/child-own124\.sh' "$T/m16/out"; then
    pass "M16: mutant calls a child's own exit 124 a watchdog kill (RED as expected)"
  else
    fail_ "M16" "mutation ineffective: rc=$rc out=$(tr '\n' '|' < "$T/m16/out")"
  fi
else
  fail_ "M16" "mutation did not land or the slice could not be built"
fi

echo "=== M17: neuter BL-374-LIMIT-DIGITS → a ten-digit limit is accepted ==="
if mutate "$WRAP" "$T/mut/m17.sh" 'BL-374-LIMIT-DIGITS' ':'; then
  rc=0; out="$(SOIF_RUN_LIMIT=1234567890 WRAP_FILE="$T/mut/m17.sh" with_wrap "$T/c460" 'echo "reached"')" || rc=$?
  if [ "$rc" != 2 ] && printf '%s\n' "$out" | grep -q '^reached$'; then
    pass "M17: mutant accepts a limit the Guardrails would reject (RED as expected)"
  else
    fail_ "M17" "mutation ineffective: rc=$rc out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M17" "mutation did not land"
fi

echo "=== M18: neuter BL-374-AGG-LEDGER → the ledger is no longer pinned ==="
if mutate "$AGG" "$T/mut/agg18.sh" 'BL-374-AGG-LEDGER' ':' && build_slice "$T/m18" "$T/mut/agg18.sh" "$WRAP" child-env; then
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${CDF_WATCHDOG_LEDGER:-UNSET}" > "${HANG_DIR:?}/ledger-seen"\nexit 0\n' > "$T/m18/tests/child-env.sh"
  export STANDIN_LOG="$T/m18.log"
  rc=0; CDF_WATCHDOG_LEDGER= CDF_HOME="$T/c460" HANG_DIR="$T/m18" bash "$T/m18/tests/driver.sh" > "$T/m18/out" 2>&1 || rc=$?
  seen="$(cat "$T/m18/ledger-seen" 2>/dev/null || echo MISSING)"
  if [ "$seen" = UNSET ]; then
    pass "M18: mutant leaves the ledger unset (RED as expected)"
  else
    fail_ "M18" "mutation ineffective: seen=$seen rc=$rc"
  fi
else
  fail_ "M18" "mutation did not land or the slice could not be built"
fi

echo "=== M19: neuter BL-374-LINTS-LEDGER → the ledger is no longer pinned ==="
export STANDIN_LOG="$T/m19.log"
if mutate "$LINTS" "$T/mut/lints19.sh" 'BL-374-LINTS-LEDGER' ':' && mk_lints_copy "$T/m19" "$T/mut/lints19.sh" "$WRAP"; then
  mkdir -p "$T/m19/seen"
  rc=0; CDF_WATCHDOG_LEDGER= CDF_HOME="$T/c460" HANG_DIR="$T/m19/seen" bash "$T/m19/scripts/run-lints.sh" "$T/lints-env" >/dev/null 2>&1 || rc=$?
  seen="$(cat "$T/m19/seen/ledger-seen" 2>/dev/null || echo MISSING)"
  if [ "$seen" = UNSET ]; then
    pass "M19: mutant leaves the ledger unset (RED as expected)"
  else
    fail_ "M19" "mutation ineffective: seen=$seen rc=$rc"
  fi
else
  fail_ "M19" "mutation did not land or the copy could not be built"
fi

echo "=== M20: BL-374-AGG-EXIT → exit \$FAIL: a killed-only run exits 0 ==="
if mutate "$AGG" "$T/mut/agg20.sh" 'BL-374-AGG-EXIT' 'exit $FAIL'; then
  out="$(summary_run "$T/mut/agg20.sh" present 1 0 'KILLED|tests/x.sh FAILED (run for details) — KILLED (limit 3600s)\n')"
  if printf '%s\n' "$out" | grep -q '^RC=0$'; then
    pass "M20: mutant lets a run with a killed child exit 0 (RED as expected)"
  else
    fail_ "M20" "mutation ineffective: out=$(printf '%s' "$out" | tr '\n' '|')"
  fi
else
  fail_ "M20" "mutation did not land"
fi

if [ -n "$LIVE" ]; then
  echo "=== MI1: neuter BL-374-AGG-SIGINT-TRAP → Ctrl-C: the trap's line is gone; the rc arm alone stops the run ==="
  if mutate "$AGG" "$T/mut/aggi1.sh" 'BL-374-AGG-SIGINT-TRAP' ':' && build_slice "$T/mi1" "$T/mut/aggi1.sh" "$WRAP" c1 c2 && mk_sleeper "$T/mi1/tests/c1.sh" c1 && mk_sleeper "$T/mi1/tests/c2.sh" c2; then
    SIG_OUT="$T/mi1/out"
    CDF_HOME="$LIVE" HANG_DIR="$T/mi1" sig_scenario group bash "$T/mi1/tests/driver.sh"
    [ "$SIG_RC" = running ] && sig_cleanup
    sleep 2
    st="$(pids_state "$T/mi1" c1 c2)"
    if ! grep -q '\[INTERRUPTED\] SIGINT reached the runner' "$SIG_OUT" && [ "$SIG_RC" = 130 ] && grep -q '\[INTERRUPTED\] tests/c1\.sh' "$SIG_OUT"; then
      pass "MI1: without the trap the runner's own SIGINT line is gone (the INTERRUPTED arm still stopped it, rc 130) (RED as expected); sleepers=$st"
    else
      fail_ "MI1" "mutation ineffective: rc=$SIG_RC sleepers=$st out=$(tr '\n' '|' < "$SIG_OUT")"
    fi
  else
    fail_ "MI1" "mutation did not land or the slice could not be built"
  fi

  echo "=== MI2: neuter BL-374-AGG-INTERRUPTED → a signalled wrapper is a FAIL and the run goes on ==="
  if mutate "$AGG" "$T/mut/aggi2.sh" 'BL-374-AGG-INTERRUPTED' '    :' && build_slice "$T/mi2" "$T/mut/aggi2.sh" "$WRAP" c1 c2 c3 && mk_sleeper "$T/mi2/tests/c1.sh" c1 && mk_sleeper "$T/mi2/tests/c2.sh" c2 && mk_sleeper "$T/mi2/tests/c3.sh" c3; then
    SIG_OUT="$T/mi2/out"
    CDF_HOME="$LIVE" HANG_DIR="$T/mi2" sig_scenario subshell bash "$T/mi2/tests/driver.sh"
    st="$(pids_state "$T/mi2" c1)"
    went_on=no; grep -q '\[FAIL\] tests/c1\.sh' "$SIG_OUT" && [ -f "$T/mi2/c2.pid" ] && went_on=yes
    [ "$SIG_RC" = running ] && sig_cleanup
    pids_state "$T/mi2" c1 c2 c3 >/dev/null
    if [ "$SIG_RC" = running ] && [ "$went_on" = yes ] && [ "$st" != dead ]; then
      pass "MI2: mutant calls the signalled child a FAIL, starts the next child and leaves the first running (RED as expected)"
    else
      fail_ "MI2" "mutation ineffective: rc=$SIG_RC went-on=$went_on c1=$st out=$(tr '\n' '|' < "$SIG_OUT")"
    fi
  else
    fail_ "MI2" "mutation did not land or the slice could not be built"
  fi

  echo "=== MI3: neuter both aggregator lines → Ctrl-C leaves survivors and the run goes on ==="
  if mutate "$AGG" "$T/mut/aggi3a.sh" 'BL-374-AGG-SIGINT-TRAP' ':' && mutate "$T/mut/aggi3a.sh" "$T/mut/aggi3.sh" 'BL-374-AGG-INTERRUPTED' '    :' \
     && build_slice "$T/mi3" "$T/mut/aggi3.sh" "$WRAP" c1 c2 c3 && mk_sleeper "$T/mi3/tests/c1.sh" c1 && mk_sleeper "$T/mi3/tests/c2.sh" c2 && mk_sleeper "$T/mi3/tests/c3.sh" c3; then
    SIG_OUT="$T/mi3/out"
    CDF_HOME="$LIVE" HANG_DIR="$T/mi3" sig_scenario group bash "$T/mi3/tests/driver.sh"
    st="$(pids_state "$T/mi3" c1)"
    went_on=no; grep -q '\[FAIL\] tests/c1\.sh' "$SIG_OUT" && [ -f "$T/mi3/c2.pid" ] && went_on=yes
    [ "$SIG_RC" = running ] && sig_cleanup
    pids_state "$T/mi3" c1 c2 c3 >/dev/null
    if [ "$SIG_RC" = running ] && [ "$went_on" = yes ] && [ "$st" != dead ]; then
      pass "MI3: with neither line, Ctrl-C leaves the child running, calls it a FAIL and runs on (RED as expected — the reviewer's reproduction)"
    else
      fail_ "MI3" "mutation ineffective: rc=$SIG_RC went-on=$went_on c1=$st out=$(tr '\n' '|' < "$SIG_OUT")"
    fi
  else
    fail_ "MI3" "mutation did not land or the slice could not be built"
  fi

  echo "=== MI4: neuter both run-lints lines → Ctrl-C leaves survivors and the sweep goes on ==="
  if mutate "$LINTS" "$T/mut/lintsi4a.sh" 'BL-374-LINTS-SIGINT-TRAP' ':' && mutate "$T/mut/lintsi4a.sh" "$T/mut/lintsi4.sh" 'BL-374-LINTS-INTERRUPTED' '    :' && mk_lints_copy "$T/mi4" "$T/mut/lintsi4.sh" "$WRAP"; then
    mkdir -p "$T/mi4/lints" && mk_sleeper "$T/mi4/lints/lint-aaa-s1.sh" l1 && mk_sleeper "$T/mi4/lints/lint-bbb-s2.sh" l2 && mk_sleeper "$T/mi4/lints/lint-ccc-s3.sh" l3
    SIG_OUT="$T/mi4/out"
    CDF_HOME="$LIVE" HANG_DIR="$T/mi4" sig_scenario group bash "$T/mi4/scripts/run-lints.sh" "$T/mi4/lints"
    st="$(pids_state "$T/mi4" l1)"
    went_on=no; grep -q '^FAIL  lint-aaa-s1' "$SIG_OUT" && [ -f "$T/mi4/l2.pid" ] && went_on=yes
    [ "$SIG_RC" = running ] && sig_cleanup
    pids_state "$T/mi4" l1 l2 l3 >/dev/null
    if [ "$SIG_RC" = running ] && [ "$went_on" = yes ] && [ "$st" != dead ]; then
      pass "MI4: with neither line, Ctrl-C leaves the lint running, calls it FAIL and sweeps on (RED as expected)"
    else
      fail_ "MI4" "mutation ineffective: rc=$SIG_RC went-on=$went_on l1=$st out=$(tr '\n' '|' < "$SIG_OUT")"
    fi
  else
    fail_ "MI4" "mutation did not land or the copy could not be built"
  fi

  echo "=== MI5: neuter BL-374-LINTS-INTERRUPTED → a signalled wrapper is a FAIL and the sweep goes on ==="
  if mutate "$LINTS" "$T/mut/lintsi5.sh" 'BL-374-LINTS-INTERRUPTED' '    :' && mk_lints_copy "$T/mi5" "$T/mut/lintsi5.sh" "$WRAP"; then
    mkdir -p "$T/mi5/lints" && mk_sleeper "$T/mi5/lints/lint-aaa-s1.sh" l1 && mk_sleeper "$T/mi5/lints/lint-bbb-s2.sh" l2 && mk_sleeper "$T/mi5/lints/lint-ccc-s3.sh" l3
    SIG_OUT="$T/mi5/out"
    CDF_HOME="$LIVE" HANG_DIR="$T/mi5" sig_scenario subshell bash "$T/mi5/scripts/run-lints.sh" "$T/mi5/lints"
    st="$(pids_state "$T/mi5" l1)"
    went_on=no; grep -q '^FAIL  lint-aaa-s1' "$SIG_OUT" && [ -f "$T/mi5/l2.pid" ] && went_on=yes
    [ "$SIG_RC" = running ] && sig_cleanup
    pids_state "$T/mi5" l1 l2 l3 >/dev/null
    if [ "$SIG_RC" = running ] && [ "$went_on" = yes ] && [ "$st" != dead ]; then
      pass "MI5: mutant calls the signalled lint FAIL, starts the next and leaves the first running (RED as expected)"
    else
      fail_ "MI5" "mutation ineffective: rc=$SIG_RC went-on=$went_on l1=$st out=$(tr '\n' '|' < "$SIG_OUT")"
    fi
  else
    fail_ "MI5" "mutation did not land or the copy could not be built"
  fi
else
  live_gap_ "MI1-MI5 live SIGINT mutants" "$LIVE_WHY"
fi

echo ""
if [ -z "$LIVE" ]; then
  echo "## V1-V4, I1-I4 and MI1-MI5 did NOT RUN (skipped locally, failed under CI): $LIVE_WHY"
fi
echo "Results: $PASSED passed, $FAILED failed, $SKIPPED skipped"
[ "$FAILED" -eq 0 ]
