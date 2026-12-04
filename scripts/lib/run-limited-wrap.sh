#!/usr/bin/env bash
# scripts/lib/run-limited-wrap.sh — `## BL-374:` Solo's side of the Development
# Guardrails' runaway safeguard. ONE wrapper for the two long runners in this
# repository — tests/full-project-test-suite.sh (run_child_suite) and
# scripts/run-lints.sh — so each child they start runs under the Guardrails'
# cdf_run_limited when the clone carries it, and plainly, with one notice, when
# it does not. Sourced, never run.
#
# WHY. On 2026-11-11 an unattended review's harness left a single-threaded `sh`
# spinning for 13 h 20 m (39,285 s CPU) until this host kernel-panicked with
# its data.kalloc.1024 zone exhausted. Nothing in this repository watched,
# limited or killed it: the Bash tool's 600 s timeout ends only the direct
# child, run_child_suite ran every child unbounded and run-lints.sh had nothing.
# Karl's ruling of 2026-11-12: the mechanism lives in the Guardrails (CDF 4.6.0:
# scripts/run-limited.sh, hooks/runaway-scan.sh) and Solo consumes it.
#
# THE GUARDRAILS' CONTRACT (scripts/run-limited.sh, sourced):
#   cdf_run_limited LIMIT [LAUNCHER] -- CMD [ARGS...]
#     CMD leads its own process group, with the caller's stdin. A sidecar kills
#     the group — then the descendants that had left it — when LIMIT seconds
#     pass (exit 124) or the launcher, $$ of the caller, is gone (exit 125);
#     otherwise CMD's own rc, also when stragglers were killed after a normal
#     finish. Each kill: one `[WATCHDOG] KILLED reason=…` line on stderr and one
#     JSON row in ${CDF_WATCHDOG_LEDGER:-.claude/watchdog.jsonl}, cwd-relative.
#     Under a redirect of the caller's stderr the line lands there — the
#     aggregator's child log carries it. At an interactive terminal CMD cannot
#     read the tty (it stops until the limit); the runners' children never read
#     it (`## BL-276:`), and CLAUDE.md's recipe gives them </dev/null.
#
# WHAT THIS FILE GIVES (it probes and prints its notice when sourced):
#   SOIF_RUN_LIMIT             per-child limit in seconds, default 3600 (below);
#                              a value that is not a whole number above 0, or
#                              has more than nine digits (the Guardrails' own
#                              bound), refuses the source (rc 2) before
#                              anything runs
#   SOIF_RUN_LIMITED_MODE      present | absent
#   SOIF_RUN_LIMITED_WHY       the absence reason, else empty
#   soif_run_limited LIMIT -- CMD [ARGS...]
#                              present: cdf_run_limited LIMIT -- CMD…; absent: CMD…
#   soif_run_limited_outcome RC [LIMIT]
#                              the watchdog's exit codes by name — "KILLED
#                              (limit Ns)" for 124, "LAUNCHER GONE" for 125 —
#                              in present mode only, else empty: a runner never
#                              folds a kill into "failed", and never calls a
#                              child's own 124 a kill when nothing could kill it
#
# CTRL-C IS THE CALLER'S. cdf_run_limited runs each child in its own process
# group, so a terminal SIGINT reaches the runner and the wrapper subshell
# (which exits 130 by its own trap) but not the child; bash treats a foreground
# command that exited normally with 130 as "it handled the signal" and runs
# on. A runner that loops over soif_run_limited must therefore `trap 'exit 130'
# INT` itself (the orphan's sidecar then ends it as launcher-gone within a few
# seconds) and must treat rc 130/143 in present mode as INTERRUPTED, never as
# a child failure. Both runners here do (their SIGINT-TRAP and INTERRUPTED
# lines); tests/test-bl374-run-limited-wiring.sh I1-I4 pin it.
#
# THE DEFAULT, 3600 s. `## BL-350:` measured the unit lane: its longest single
# suite is tests/test-bl132-sast-index-scan.sh at 375 s and a leg of about
# twenty suites is capped at 720 s. The aggregator's children are not only
# those — a local full run also starts tests/edge-cases-pre-init.sh (68
# scaffolds, the ~20 min shard of the full lane) and tests/upgrade-path-tests.sh
# ("slow (~18 min)" in the aggregator's own note) — so a 720 s default would
# kill legitimate children. 3600 s is about three times the longest known
# child and still ends a runaway in its first hour; the one of 2026-11-11 ran
# for thirteen. The lints are all under two minutes; the same knob covers them.
#
# ABSENT IS LOUD, NEVER FAIL-CLOSED. The CI unit lane runs suites directly, its
# runner's HOME holds the `## BL-344:` stand-in (a git repository with one file
# and no FRAMEWORK_VERSION) and the full lane's HOME holds nothing; both keep
# working. Every absence prints ONE line per process naming the reason and the
# children run as before. The reasons, one decision line each below: no clone;
# no readable FRAMEWORK_VERSION; a version below 4.6.0; 4.6.0 or later without
# the file; a file that cannot be sourced.
#
# DEV TOOL, NOT SHIPPED. Not in any init.sh copy list and sourced by no shipped
# script, so the scaffold source-closure check (tests/test-scaffold-source-
# closure.sh) is unaffected; generated projects get the runaway-scan hook
# through their Guardrails registration (`## BL-375:`), not through this file.
# Pinned by tests/test-bl374-run-limited-wiring.sh. bash 3.2 safe: every local
# is assigned where it is declared, and no `${var/pat/rep}` (CLAUDE.md).
# shellcheck shell=bash

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "run-limited-wrap.sh is sourced, never run: . scripts/lib/run-limited-wrap.sh" >&2
  exit 2
fi

# The version where scripts/run-limited.sh arrived. Deliberately NOT
# SOIF_GUARDRAILS_MIN (guardrails.sh), which moves with what the framework
# requires: a later floor there would make this wrapper call a clone that still
# carries the file "absent".
SOIF_RUN_LIMITED_MIN="4.6.0"   # BL-374-WRAP-MIN

# soif_gr_xyz_valid and soif_gr_xyz_cmp — the version grammar every Solo script
# that reads a Guardrails version already uses.
# shellcheck source=scripts/lib/guardrails.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/guardrails.sh" || return 2

SOIF_RUN_LIMIT="${SOIF_RUN_LIMIT:-3600}"   # BL-374-LIMIT-DEFAULT
case "$SOIF_RUN_LIMIT" in
  ''|*[!0-9]*|0) echo "run-limited-wrap: SOIF_RUN_LIMIT must be a whole number of seconds above 0, got '$SOIF_RUN_LIMIT'; nothing was run" >&2; return 2 ;;   # BL-374-LIMIT-VALID
esac
# cdf_run_limited refuses a LIMIT of more than nine digits (rc 2, nothing runs)
# — refused here instead, where the message is not discarded with a lint's
# stderr and every child would otherwise read as FAIL.
[ "${#SOIF_RUN_LIMIT}" -le 9 ] || { echo "run-limited-wrap: SOIF_RUN_LIMIT is too large: '$SOIF_RUN_LIMIT' (at most nine digits, the Guardrails' own bound); nothing was run" >&2; return 2; }   # BL-374-LIMIT-DIGITS

SOIF_RUN_LIMITED_MODE="absent"
SOIF_RUN_LIMITED_WHY=""
SOIF_RUN_LIMITED_VERSION=""
SOIF_RUN_LIMITED_CLONE="${CDF_HOME:-${HOME:-}/.claude-dev-framework}"

# _soif_rlw_probe — MODE, WHY and VERSION from the clone; sources the
# Guardrails' file when it is usable. One line, one reason, per refusal.
_soif_rlw_probe() {
  local clone="$SOIF_RUN_LIMITED_CLONE" ver="" f=""
  f="$clone/scripts/run-limited.sh"
  [ -d "$clone" ] || { SOIF_RUN_LIMITED_WHY="no Development Guardrails clone at $clone"; return 0; }   # BL-374-WRAP-CLONE
  ver="$(tr -d '[:space:]' < "$clone/FRAMEWORK_VERSION" 2>/dev/null || :)"
  soif_gr_xyz_valid "$ver" || { SOIF_RUN_LIMITED_WHY="$clone has no readable FRAMEWORK_VERSION (not the Guardrails, or a stand-in for them)"; return 0; }   # BL-374-WRAP-VERSION-READ
  SOIF_RUN_LIMITED_VERSION="$ver"
  [ "$(soif_gr_xyz_cmp "$ver" "$SOIF_RUN_LIMITED_MIN")" != lt ] || { SOIF_RUN_LIMITED_WHY="the Development Guardrails clone at $clone is $ver, and scripts/run-limited.sh arrived in $SOIF_RUN_LIMITED_MIN"; return 0; }   # BL-374-WRAP-VERSION-BELOW
  [ -f "$f" ] || { SOIF_RUN_LIMITED_WHY="the Development Guardrails clone at $clone is $ver but has no scripts/run-limited.sh"; return 0; }   # BL-374-WRAP-FILE
  # Probed in a subshell first: a file that does not parse, or that exits when
  # sourced, is refused here instead of ending the runner mid-source; the real
  # source follows only when the probe came back with cdf_run_limited defined.
  # shellcheck source=/dev/null
  [ "$( ( . "$f" >/dev/null 2>&1 && command -v cdf_run_limited >/dev/null 2>&1 && echo ok ) 2>/dev/null )" = ok ] || { SOIF_RUN_LIMITED_WHY="$f could not be sourced, or defines no cdf_run_limited"; return 0; }   # BL-374-WRAP-SOURCE
  # shellcheck source=/dev/null
  . "$f"
  SOIF_RUN_LIMITED_MODE="present"   # BL-374-WRAP-PRESENT
}

# _soif_rlw_notice — the one line this process prints, on stderr.
_soif_rlw_notice() {
  local remedy=""
  if [ "$SOIF_RUN_LIMITED_MODE" = present ]; then
    echo "[WATCHDOG] present: Development Guardrails $SOIF_RUN_LIMITED_VERSION at $SOIF_RUN_LIMITED_CLONE; each child runs under cdf_run_limited with a ${SOIF_RUN_LIMIT}s limit (SOIF_RUN_LIMIT) — exit 124 when the limit ends its process tree, 125 when this runner is gone" >&2
    return 0
  fi
  if [ -d "$SOIF_RUN_LIMITED_CLONE" ] && [ -n "$SOIF_RUN_LIMITED_VERSION" ]; then
    remedy="git -C \"$SOIF_RUN_LIMITED_CLONE\" pull --ff-only"
  else
    remedy="git clone https://github.com/kraulerson/claude-dev-framework.git \"$SOIF_RUN_LIMITED_CLONE\" (after moving aside whatever is there)"
  fi
  echo "[WATCHDOG] absent: $SOIF_RUN_LIMITED_WHY — children run with NO limit (SOIF_RUN_LIMIT=$SOIF_RUN_LIMIT is not applied); for Guardrails $SOIF_RUN_LIMITED_MIN: $remedy" >&2
}

# soif_run_limited LIMIT -- CMD [ARGS...] — see the header.
soif_run_limited() {
  local limit="${1:-}"
  if [ "${2:-}" != "--" ] || [ $# -lt 3 ]; then
    echo "usage: soif_run_limited LIMIT -- CMD [ARGS...]" >&2
    return 2
  fi
  shift 2
  if [ "$SOIF_RUN_LIMITED_MODE" = present ]; then
    cdf_run_limited "$limit" -- "$@"   # BL-374-WRAP-RUN-LIMITED
  else
    "$@"   # BL-374-WRAP-RUN-PLAIN
  fi
}

# soif_run_limited_outcome RC [LIMIT] — the watchdog's exit codes by name, in
# present mode only; empty for everything else (a child's own rc). The name is
# a CLAIM the runner confirms before it calls a kill a kill: a child can exit
# 124 or 125 on its own (twelve Solo suites exit with a failure COUNT), and
# cdf_run_limited passes that rc through unchanged. The proof is the sidecar's
# `[WATCHDOG] KILLED reason=` line in the child's captured stderr —
# run_child_suite requires it (its KILL-EVIDENCE line); run-lints cannot, since
# it discards lint stderr, and lints exit 0, 1 or 2, never 124 or 125.
soif_run_limited_outcome() {
  local rc="${1:-}" limit="${2:-$SOIF_RUN_LIMIT}"
  [ "$SOIF_RUN_LIMITED_MODE" = present ] || { echo ""; return 0; }   # BL-374-WRAP-NAME-MODE
  case "$rc" in
    124) echo "KILLED (limit ${limit}s)" ;;   # BL-374-WRAP-NAME-124
    125) echo "LAUNCHER GONE" ;;   # BL-374-WRAP-NAME-125
    *) echo "" ;;
  esac
}

_soif_rlw_probe
_soif_rlw_notice   # BL-374-WRAP-NOTICE
