#!/usr/bin/env bash
# scripts/run-lints.sh — canonical LOCAL lint runner for solo-orchestrator.
#
# Runs every scripts/lint-*.sh over the repo, one status line each, and exits
# non-zero iff any lint failed. This is the single command a contributor (or an
# agent) runs to reproduce the repo's CI lint gate locally without having to
# remember the individual lint names or their CI job wiring.
#
# WHAT IT RUNS
#   Every scripts/lint-*.sh EXCEPT scripts/lint-uat-scenarios.sh. That one is a
#   PARAMETRIZED authoring tool, not a repo lint: bare-invoked it exits 2 with a
#   usage message because it requires a <populated-html-file> argument (it
#   validates a single rendered UAT scenario file on demand). It is also not one
#   of the 8 CI-required lint jobs in .github/workflows/lint.yml, so running it
#   here would spuriously fail the sweep.
#
#   NOTE: lint-raw-read-prompt.sh (~40s) is a slow full-tree scan — it still
#   forks `echo "$line" | grep -Eq` PER LINE of every file it walks.
#   lint-counter-antipattern.sh USED to be the worse of the two (~90s when this
#   note was written; 407-469s on the tree as of 2026-07-31, 3 runs), but BL-191
#   made its scan single-pass and it now runs in ~4s. A full run is still a
#   couple of minutes — measured 1m58s on the macOS host. That is expected.
#
# NOT A SHIPPED SCRIPT
#   This is a DEV tool. It is deliberately NOT in any init.sh copy list and is
#   not sourced by any scaffold-shipped script, so it has no effect on the
#   scaffold source-closure check (tests/test-scaffold-source-closure.sh).
#
# THE WATCHDOG (`## BL-374:`)
#   Each lint runs through scripts/lib/run-limited-wrap.sh: under the Development
#   Guardrails' cdf_run_limited — its whole process tree killed after
#   SOIF_RUN_LIMIT seconds (default 3600; the wrapper's header says why) — when
#   the clone at ${CDF_HOME:-~/.claude-dev-framework} is 4.6.0 or later, and
#   plainly, after one absence line on stderr, below that. A killed lint prints
#   `KILLED (limit Ns)  <name>` where PASS/FAIL would be, the summary counts it
#   apart from "failed", and the sweep still exits 1. 2026-11-11 is why: an
#   unattended harness's `sh` spun for 13 h with nothing watching. Ctrl-C stops
#   the sweep (exit 130) and the running lint's sidecar ends it as
#   launcher-gone; the kill ledger is pinned to <repo>/.claude/watchdog.jsonl
#   (gitignored) unless CDF_WATCHDOG_LEDGER is set. Lint stderr is discarded,
#   so a lint's own exit 124 cannot be told from a kill here; lints exit 0, 1
#   or 2.
#
# EXIT STATUS
#   0    every scanned lint passed
#   1    at least one lint failed or was killed (each is named in the summary;
#        the operator re-runs `bash scripts/<name>` to see the detail)
#   2    SOIF_RUN_LIMIT is not a whole number of seconds above 0, or has more
#        than nine digits (nothing ran)
#   130  interrupted: SIGINT reached the sweep, or the running lint's wrapper
#        was signalled (the lint is ended by its sidecar)
#
# TESTABILITY
#   An optional first argument overrides the lint directory (default: this
#   script's own directory). tests/test-run-lints.sh points it at a temp dir of
#   stub lints to prove failure propagation without touching the real lints.
#
# PORTABILITY
#   bash-3.2 safe (no associative arrays, no ${var,,}). Runs under
#   `set -uo pipefail` — deliberately NOT `-e`: a single failing lint must never
#   abort the loop before the summary prints, so failures are COLLECTED and
#   reported at the end.

set -uo pipefail

# `## BL-374:` Ctrl-C. cdf_run_limited runs each lint in its own process group,
# so a terminal SIGINT reaches this sweep and the lint's wrapper subshell
# (which exits 130 by its own trap) but not the lint; bash reads that normal
# exit 130 as "handled" and would sweep on, counting the lint FAIL and leaving
# it running. The trap ends the sweep; the lint's sidecar then ends it as
# launcher-gone within a few seconds. Its one line goes to fd 9, a copy of this
# sweep's stderr: bash runs the pending trap at the next command boundary INSIDE
# the wrapper call, whose `>/dev/null 2>&1` is still in force there, so `>&2`
# would discard the line (measured on the aggregator's twin of this trap).
exec 9>&2 || :
trap 'echo "[INTERRUPTED] SIGINT reached run-lints — stopping; the watchdog ends the running lint as launcher-gone" >&9; exit 130' INT   # BL-374-LINTS-SIGINT-TRAP

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LINT_DIR="${1:-$SCRIPT_DIR}"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# `## BL-374:` the watchdog's ledger row (one per kill) lands in the repo's
# .claude/, which is gitignored, whatever the cwd — cwd-relative it is dropped
# where no .claude/ exists and lands in ~/.claude/ from $HOME. A preset wins.
export CDF_WATCHDOG_LEDGER="${CDF_WATCHDOG_LEDGER:-$REPO_ROOT/.claude/watchdog.jsonl}"   # BL-374-LINTS-LEDGER

# The lints come from LINT_DIR; the wrapper always from this script's own lib/,
# so a stub lint dir (tests) still runs under the real watchdog wiring.
# shellcheck source=lib/run-limited-wrap.sh
. "$SCRIPT_DIR/lib/run-limited-wrap.sh" || exit 2   # BL-374-LINTS-SOURCE

# Parametrized tool, not a repo lint (bare exit 2 on missing HTML arg); skip it.
EXCLUDE="lint-uat-scenarios.sh"

total=0
passed=0
failed=0
killed=0
failed_names=""
killed_names=""

for lint in "$LINT_DIR"/lint-*.sh; do
  # bash 3.2 has no nullglob: if nothing matched, the literal pattern survives
  # and is not a real file — skip it.
  [ -f "$lint" ] || continue
  name="$(basename "$lint")"
  [ "$name" = "$EXCLUDE" ] && continue

  total=$((total + 1))
  rc=0
  soif_run_limited "$SOIF_RUN_LIMIT" -- bash "$lint" >/dev/null 2>&1 || rc=$?   # BL-374-LINTS-CHILD
  # `## BL-374:` a signal to the lint's wrapper alone (exit 130/143) is not a
  # lint failure: name it, stop, let the sidecar end the lint.
  if [ "$SOIF_RUN_LIMITED_MODE" = present ]; then
    case "$rc" in 130|143) printf 'INTERRUPTED (exit %s)  %s\n' "$rc" "$name"; echo "run-lints: the lint's watchdog wrapper was signalled; it ends the lint as launcher-gone. Stopping." >&2; exit 130 ;; esac   # BL-374-LINTS-INTERRUPTED
  fi
  # A kill, by name. Lint stderr is discarded above, so unlike the aggregator
  # this sweep cannot tell a lint's own exit 124 from the watchdog's; lints
  # exit 0, 1 or 2, never 124 or 125.
  outcome="$(soif_run_limited_outcome "$rc" "$SOIF_RUN_LIMIT")"   # BL-374-LINTS-OUTCOME
  if [ "$rc" -eq 0 ]; then
    printf 'PASS  %s\n' "$name"
    passed=$((passed + 1))
  elif [ -n "$outcome" ]; then
    printf '%s  %s\n' "$outcome" "$name"   # BL-374-LINTS-NAMED
    killed=$((killed + 1)); killed_names="$killed_names $name"   # BL-374-LINTS-KILLED-COLLECT
  else
    printf 'FAIL  %s\n' "$name"
    failed=$((failed + 1)); failed_names="$failed_names $name"  # RUN-LINTS-FAIL-COLLECT
  fi
done

echo "----"
if [ "$failed" -eq 0 ] && [ "$killed" -eq 0 ]; then
  echo "run-lints: $total lints — $passed passed, 0 failed"
  exit 0
fi

if [ "$killed" -eq 0 ]; then
  echo "run-lints: $total lints — $passed passed, $failed failed —$failed_names"
else
  echo "run-lints: $total lints — $passed passed, $failed failed, $killed killed (watchdog, limit ${SOIF_RUN_LIMIT}s) —$failed_names$killed_names"   # BL-374-LINTS-SUMMARY
  echo "a killed lint ran past SOIF_RUN_LIMIT=${SOIF_RUN_LIMIT}s and its whole process tree was ended: a hang, or a limit too low for it"
fi
echo "re-run a failing lint directly to see detail: bash scripts/<name>"
exit 1
