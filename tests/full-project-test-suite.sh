#!/usr/bin/env bash
set -euo pipefail

# `## BL-374:` Ctrl-C. cdf_run_limited runs each child in its own process
# group, so a terminal SIGINT reaches this runner and the child's wrapper
# subshell — which exits 130 by its own trap — but not the child. Bash reads a
# foreground command that exited normally with 130 as "it handled the signal"
# and runs on; without this trap an interrupted child was counted as a plain
# FAIL, left running (its sidecar watches this runner, still alive) and the
# next child started. The trap ends the run; the orphan's sidecar then sees
# its launcher gone and ends it within a few seconds. Its one line goes to fd
# 9, a copy of this runner's stderr: bash runs the pending trap at the next
# command boundary INSIDE the wrapper call, whose `> "$SUITE_CHILD_LOG" 2>&1`
# is still in force there, so `>&2` would land the line in the child's log
# (measured). `|| :` keeps a runner whose stderr is closed from dying here.
exec 9>&2 || :
trap 'echo "[INTERRUPTED] SIGINT reached the runner — stopping; the watchdog ends the running child as launcher-gone" >&9; exit 130' INT   # BL-374-AGG-SIGINT-TRAP

# Solo Orchestrator — Full New-Project Test Suite
# Tests the complete init flow across all platform/language/track combinations
# from a normal technical user's standpoint.
#
# Test categories:
#   1. Resolver matrix coverage (all combos)
#   2. Full project creation (piped input to init.sh)
#   3. Generated file verification
#   4. Plugin/MCP/Superpowers detection
#   5. Phase gate tool checks
#   6. Intake tooling section
#
# Usage: bash tests/full-project-test-suite.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR=$(mktemp -d)

# `## BL-374:` the watchdog's ledger row (one per kill) lands in THIS repo's
# .claude/, which is gitignored, whatever the cwd — cwd-relative it is dropped
# where no .claude/ exists and lands in ~/.claude/ from $HOME. A preset wins.
export CDF_WATCHDOG_LEDGER="${CDF_WATCHDOG_LEDGER:-$SCRIPT_DIR/.claude/watchdog.jsonl}"   # BL-374-AGG-LEDGER

# BL-096-CDF-PREFLIGHT (F9): report an absent ~/.claude-dev-framework AT
# ENTRY with the exact clone line — previously a fresh host failed DEEP in
# the scaffold tests with no hint. Warn-and-continue (`|| true`) is load-
# bearing: the CI core shard runs CDF-less by design (init.sh auto-clones
# over the network there), so absence must inform, never abort.
bash "$SCRIPT_DIR/scripts/check-cdf-preflight.sh" || true
PASS=0
FAIL=0
WARN=0
# `## BL-374:` children the watchdog ended (exit 124 at the limit, 125 launcher
# gone), counted apart from FAIL; the exit code carries both.
KILLED=0
RESULTS=""

# Colors
if [ -t 1 ]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; NC=''
fi

pass() {
  PASS=$((PASS + 1))
  echo -e "${GREEN}  [PASS]${NC} $1"
  RESULTS+="PASS|$1\n"
}

fail() {
  FAIL=$((FAIL + 1))
  echo -e "${RED}  [FAIL]${NC} $1"
  RESULTS+="FAIL|$1\n"
}

warn() {
  WARN=$((WARN + 1))
  echo -e "${YELLOW}  [WARN]${NC} $1"
  RESULTS+="WARN|$1\n"
}

# `## BL-374:` a child the watchdog ended — exit 124 at the limit, 125 when this
# runner was gone — is KILLED, never folded into FAIL: its own count, its own
# [KILLED] line, its own block in the summary. The exit code still carries it.
killed() {
  KILLED=$((KILLED + 1))
  echo -e "${RED}  [KILLED]${NC} $1"
  RESULTS+="KILLED|$1\n"
}

section() {
  echo ""
  echo -e "${BOLD}${CYAN}═══════════════════════════════════════════════════════════${NC}"
  echo -e "${BOLD}${CYAN}  $1${NC}"
  echo -e "${BOLD}${CYAN}═══════════════════════════════════════════════════════════${NC}"
}

# ================================================================
# BL-184-CHILD-EVIDENCE — the child-suite delegate runner
# ================================================================
# Every delegate in this file used to be invoked as
#     if bash "$SCRIPT_DIR/<child>" >/dev/null 2>&1; then pass ...; else fail ...
# which destroyed the diagnostic at the moment of capture. A child that fails
# ONLY in CI produced exactly one line — "<child> FAILED (run for details)" —
# and "run for details" was unactionable precisely BECAUSE the failure did not
# reproduce locally. That catch-22 is why BL-135 sat open from 2026-07-18 to
# 2026-07-26 across two ~3h full-lane runs with zero root-cause progress.
#
# run_child_suite captures combined stdout+stderr and, ON FAILURE ONLY, replays
# a bounded excerpt inline so the failing case NAME reaches the CI log.
#
#   run_child_suite <path-relative-to-repo-root> <pass-label> [fail-label] [-- <child-arg>...]
#
# CONTRACT — read this before editing:
#   * ALWAYS returns 0. The suite runs under `set -euo pipefail` and calls this
#     as a bare statement, so any non-zero return would abort the entire run at
#     the first red child. Failure accounting stays with fail(); the suite still
#     ends `exit $FAIL`. This preserves the exit-code semantics of the if/else
#     blocks it replaces exactly.
#   * NOTHING is printed on success — pass() emits byte-identical text to the
#     pre-BL-184 shape, so anything grepping those labels is unaffected, and a
#     chatty-but-green child adds zero bytes to the log (its output goes to the
#     scratch file, never to stdout).
#   * fail-label defaults to "<path> FAILED (run for details)" — the exact
#     string 149 of the 177 converted call sites already used verbatim.
#   * Replay goes through awk/printf, never `echo -e`: child output is
#     arbitrary text and `echo -e` would eat backslash escapes inside it.
#   * Every replayed line carries the "    | " prefix so a child's own [FAIL]
#     lines can never be misread as one of THIS suite's [FAIL] lines.
#
# BOUNDS — both overridable per-run for local debugging:
#   SUITE_CHILD_TAIL_LINES=40 — sampled on this repo 2026-07-26: unit-style
#     children emit 8/10/18/18/30/53 lines total (test-check-gate,
#     -bl169-gitignore-anchor, -bl033-install-cmds-shape, -bl184-child-suite-
#     evidence, -lint-tests-registered), so 40 replays the median child WHOLE
#     and covers the closing cases plus the "Results: N passed, M failed" tally
#     of the larger ones. The heavy aggregator children (edge-cases-*,
#     host-drivers/run-all.sh, the BL-052 trio) run well past it — that is what
#     SUITE_CHILD_MARKER_LINES is for.
#     Log-volume ceiling is ~70 lines per RED child; a realistic bad run (<10
#     red children) adds under 700 lines to a full-lane log already running to
#     tens of thousands, and the pathological all-177-red run is a total loss
#     whose log size is not the operative problem.
#   SUITE_CHILD_MARKER_LINES=25 — a pure tail MISSES the failing case whenever a
#     child fails EARLY and passes late, which is the common shape for the
#     over-bound children. So for over-bound output the child's own
#     failure-marker lines are digested FIRST, then the tail. Pinned by
#     tests/test-bl184-child-suite-evidence.sh T2/T3.
SUITE_CHILD_TAIL_LINES="${SUITE_CHILD_TAIL_LINES:-40}"
SUITE_CHILD_MARKER_LINES="${SUITE_CHILD_MARKER_LINES:-25}"
# Deliberately NOT inside $TEST_DIR: the TEST 4 fixture block documents an
# invariant that $TEST_DIR holds only the simulated project dirs by the time
# TEST 5+ reach into it.
SUITE_CHILD_LOG="$(mktemp)"

# `## BL-374:` every child runs under the Development Guardrails' watchdog when
# the clone at ${CDF_HOME:-~/.claude-dev-framework} is 4.6.0 or later: killed
# as a whole process tree after SOIF_RUN_LIMIT seconds (default 3600 — the
# wrapper's header says why) and reported as KILLED by name, apart from FAIL.
# Below 4.6.0 the wrapper prints one absence line and the children run as
# before. The source line sits inside the BL-184 slice on purpose:
# run_child_suite calls the wrapper, so tests/test-bl184-child-suite-evidence.sh
# plants it (and guardrails.sh, which it sources) in its fixture root too.
. "$SCRIPT_DIR/scripts/lib/run-limited-wrap.sh" || exit 2   # BL-374-AGG-SOURCE

run_child_suite() {
  local rel="$1"; shift
  local pass_label="$1"; shift
  local fail_label=""
  if [ $# -gt 0 ] && [ "$1" != "--" ]; then
    fail_label="$1"; shift
  fi
  if [ "${1:-}" = "--" ]; then shift; fi
  [ -n "$fail_label" ] || fail_label="$rel FAILED (run for details)"

  local rc=0 outcome=""
  soif_run_limited "$SOIF_RUN_LIMIT" -- bash "$SCRIPT_DIR/$rel" "$@" > "$SUITE_CHILD_LOG" 2>&1 || rc=$?   # BL-374-AGG-CHILD

  if [ "$rc" -eq 0 ]; then
    pass "$pass_label"
    return 0
  fi

  # `## BL-374:` a signal to the child's wrapper alone (its INT/TERM traps exit
  # 130/143) is not a child failure: say so, stop, let the sidecar end the child.
  if [ "$SOIF_RUN_LIMITED_MODE" = present ]; then
    case "$rc" in 130|143) echo "  [INTERRUPTED] $rel — the child's watchdog wrapper was signalled (exit $rc); it ends the child as launcher-gone. Stopping." >&2; exit 130 ;; esac   # BL-374-AGG-INTERRUPTED
  fi

  # `## BL-374:` 124 and 125 are the watchdog's only when its sidecar said so in
  # the child's captured stderr (it followed the redirect above) — a child can
  # exit 124 on its own, and twelve suites exit with a failure COUNT. The replay
  # below then ends with that `[WATCHDOG] KILLED reason=…` line.
  outcome="$(soif_run_limited_outcome "$rc" "$SOIF_RUN_LIMIT")"   # BL-374-AGG-OUTCOME
  [ -z "$outcome" ] || grep -q '\[WATCHDOG\] KILLED reason=' "$SUITE_CHILD_LOG" || { outcome=""; fail_label="$fail_label (exit $rc, not the watchdog's)"; }   # BL-374-AGG-KILL-EVIDENCE
  if [ -n "$outcome" ]; then
    killed "$fail_label — $outcome"   # BL-374-AGG-NAMED
  else
    fail "$fail_label"
  fi
  printf '%s\n' "    +-- captured output BEGIN: $rel (exit $rc) --"
  awk -v maxt="$SUITE_CHILD_TAIL_LINES" -v maxm="$SUITE_CHILD_MARKER_LINES" '
    BEGIN {
      pfx = "    | "; shown = 0; extra = 0
      if (maxt < 1) maxt = 40
      if (maxm < 1) maxm = 25
    }
    {
      buf[NR % maxt] = $0
      if ($0 ~ /\[FAIL\]|\[ERROR\]|FAILED|FAIL:|ERROR:|not ok/) {
        if (shown < maxm) { shown++; mk[shown] = $0 } else { extra++ }
      }
    }
    END {
      if (NR == 0) { print pfx "(child produced no output)"; exit }
      if (NR > maxt && shown > 0) {
        print pfx "-- failure markers (" shown " of " (shown + extra) ") --"
        for (i = 1; i <= shown; i++) print pfx mk[i]
      }
      start = (NR > maxt) ? NR - maxt + 1 : 1
      print pfx "-- lines " start "-" NR " of " NR " --"
      for (i = start; i <= NR; i++) print pfx buf[i % maxt]
    }
  ' "$SUITE_CHILD_LOG"
  printf '%s\n' "    +-- captured output END: $rel --"
  return 0
}
# BL-184-CHILD-EVIDENCE-END — tests/test-bl184-child-suite-evidence.sh slices
# this file from line 1 to this marker so it exercises the REAL helper text,
# not a copy. Keep the marker on its own line.

# ================================================================
# TEST 0: FIXTURE ENVELOPE LINT — fail fast on legacy schema in tests/
# ================================================================
section "Fixture envelope lint"
run_child_suite "scripts/lint-fixture-envelopes.sh" \
  "All fixture envelopes use canonical Claude Code schema" \
  "Legacy hook envelope schema found in tests/ (see scripts/lint-fixture-envelopes.sh)" \
  -- "$SCRIPT_DIR/tests"

# ================================================================
# TEST 0b: COUNTER-ANTIPATTERN LINT — wave-2 backstop after PRs #67-#71
# ================================================================
section "Counter-capture antipattern lint"
run_child_suite "scripts/lint-counter-antipattern.sh" \
  "No unsanitized 'cmd | grep -c X || echo \"0\"' captures in tracked scripts" \
  "Counter-capture antipattern found (see scripts/lint-counter-antipattern.sh --list)"

# Run the linter's own behavior-test suite so a regression in the lint
# itself (false negative on the antipattern, false positive on the
# sanitizer match, broken allowlist) is caught here too.
section "Counter-antipattern lint — behavior test suite"
run_child_suite "tests/test-lint-counter-antipattern.sh" \
  "scripts/lint-counter-antipattern.sh behavior tests (10/10)" \
  "scripts/lint-counter-antipattern.sh behavior tests FAILED (run tests/test-lint-counter-antipattern.sh for details)"

# ================================================================
# TEST 0c: PHASE 1→2 BACKSTOP ATTESTATION (code-check-gates-1)
# ================================================================
# Regression suite for the BL-002 follow-up fix: scripts/check-phase-gate.sh's
# Phase 1→2 backstop must honor a recorded `github_free_tier`
# branch-protection attestation (mirroring scripts/check-gate.sh::cmd_preflight).
section "Phase 1→2 backstop honors github_free_tier attestation"
run_child_suite "tests/test-check-phase-gate-backstop-attestation.sh" \
  "scripts/check-phase-gate.sh backstop attestation tests (3/3)" \
  "scripts/check-phase-gate.sh backstop attestation tests FAILED (run tests/test-check-phase-gate-backstop-attestation.sh for details)"

# ================================================================
# TEST 0c2: PHASE 1→2 RETROACTIVE STA APPROVAL (tier-crosscheck-5)
# ================================================================
# Regression suite for the audit tier-crosscheck-5 closure:
# scripts/check-phase-gate.sh must emit a non-blocking WARN when
# APPROVAL_LOG.md has `upgraded_from: personal` AND current_phase >= 2
# AND the Retroactive Phase 1 → Phase 2 STA Approval row is incomplete.
section "Phase 1→2 retroactive STA approval surfaces WARN on personal→org upgrades"
run_child_suite "tests/test-check-phase-gate-retroactive-approval.sh" \
  "scripts/check-phase-gate.sh retroactive STA approval tests (3/3)" \
  "scripts/check-phase-gate.sh retroactive STA approval tests FAILED (run tests/test-check-phase-gate-retroactive-approval.sh for details)"

# ================================================================
# TEST 0c2b: PHASE 1→2 RETROACTIVE STA — UPGRADE-PROJECT STAMPING HALF
# ================================================================
# PR #104 verifier follow-up (Wave 4): the check-phase-gate.sh half of
# tier-crosscheck-5 was already exercised above (test 0c2). The other
# half — scripts/upgrade-project.sh:1610-1626, which actually stamps the
# Retroactive Phase 1 → Phase 2 STA Approval section into the
# regenerated APPROVAL_LOG.md during personal→organizational upgrade —
# had no automated coverage. This sibling suite runs the real upgrade
# end-to-end and inspects the resulting log for the section header +
# field rows that check-phase-gate.sh depends on.
section "upgrade-project.sh stamps retroactive STA section on personal→org upgrade"
run_child_suite "tests/test-upgrade-project-retroactive-section.sh" \
  "scripts/upgrade-project.sh retroactive section stamping tests (2/2)" \
  "scripts/upgrade-project.sh retroactive section stamping tests FAILED (run tests/test-upgrade-project-retroactive-section.sh for details)"

# ================================================================
# TEST 0c2c: PHASE 1→2 ZDR / DATA_CLASSIFICATION HARD GATE (tier-crosscheck-6)
# ================================================================
# Regression suite for the FINAL S3 audit finding (tier-crosscheck-6):
# docs/governance-framework.md § VII line 299 declared a Mandatory ZDR
# gate ("Internal or higher must use ZDR or self-hosted"). Pre-fix the
# gate was documented but never enforced — no field captured the
# classification, no field recorded the ZDR attestation, and
# scripts/check-phase-gate.sh had no Phase 1→2 backstop reading any
# such field. This PR closes the loop end-to-end:
#   * intake-wizard.sh prompts for + persists the two fields.
#   * scripts/check-phase-gate.sh adds a Phase 1→2 ZDR backstop that
#     FAILs when the data is missing or invalid.
#   * scripts/reconfigure-project.sh --field data_classification /
#     --field zdr_attested / --field zdr_attestation_reason let
#     operators correct post-intake (atomic snapshot + APPROVAL_LOG audit row).
#   * scripts/upgrade-project.sh personal→organizational refuses up-
#     front when the classification is missing, redirecting to reconfigure.
section "Phase 1→2 ZDR / data_classification hard gate (tier-crosscheck-6)"
run_child_suite "tests/test-tier-crosscheck-6-zdr-gate.sh" \
  "tier-crosscheck-6 ZDR/data_classification hard gate tests (8/8)" \
  "tier-crosscheck-6 ZDR/data_classification hard gate tests FAILED (run tests/test-tier-crosscheck-6-zdr-gate.sh for details)"

# tier-crosscheck-6 follow-up: atomicity + jq-failure regression suite
# (adversarial verifier follow-up on PR #105). Three tests covering the
# defects the original suite did not catch: SIGTERM mid-mutation in
# reconfigure-project.sh, silent-success on jq failure in
# intake-wizard.sh's --data-classification path and persist_phase1_artifacts().
run_child_suite "tests/test-tier-crosscheck-6-followup-atomicity-and-jq.sh" \
  "tier-crosscheck-6 follow-up (atomicity + jq surfacing) tests (3/3)" \
  "tier-crosscheck-6 follow-up tests FAILED (run tests/test-tier-crosscheck-6-followup-atomicity-and-jq.sh for details)"

# ================================================================
# TEST 0c3: ORGANIZATIONAL END-TO-END INIT (tests-init-host-attestation-4)
# ================================================================
# Regression suite for the audit tests-init-host-attestation-4 closure:
# init.sh --non-interactive --deployment organizational must produce the
# organizational APPROVAL_LOG.md template + record deployment in
# manifest/phase-state + honor --no-remote-creation.
section "init.sh organizational end-to-end coverage"
run_child_suite "tests/test-init-organizational.sh" \
  "init.sh organizational end-to-end tests (2/2)" \
  "init.sh organizational end-to-end tests FAILED (run tests/test-init-organizational.sh for details)"

# ================================================================
# TEST 0c3b: BL-064 — init.sh non-zero exit + Setup INCOMPLETE banner after [FAIL]
# ================================================================
# Regression suite for BL-064: init.sh used to exit 0 with the
# "Setup Complete" banner even after emitting a [FAIL] line for
# create_and_protect_remote (push, branch protection, host CLI). The
# silent-success defect bypassed any wrapper script that gated on the
# init exit code. Fix: INIT_FAILURES array + record_init_failure helper
# + print_init_failures_summary in init.sh; non-zero exit propagates.
# See solo-orchestrator-backlog.md BL-064 + adversarial-certainty-pass
# report § S-7 for full context.
section "init.sh non-zero exit + Setup INCOMPLETE after [FAIL] (BL-064)"
run_child_suite "tests/test-init-fail-status-propagation.sh" \
  "init.sh BL-064 silent-success-after-FAIL tests (5/5)" \
  "init.sh BL-064 silent-success-after-FAIL tests FAILED (run tests/test-init-fail-status-propagation.sh for details)"

# ================================================================
# TEST 0c3c: BL-064 — structural backstop lint for new print_fail sites
# ================================================================
# Sibling of lint-counter-antipattern.sh: enforces that every print_fail
# invocation in init.sh either terminates (exit/return inline or within
# 2 lines), routes through record_init_failure, or carries an explicit
# `# lint-fail-emit-exit-status: allow <reason>` annotation. Prevents
# regression of the BL-064 silent-success-after-FAIL defect class.
section "Fail-emit exit-status propagation lint (BL-064 structural backstop)"
run_child_suite "scripts/lint-fail-emit-exit-status.sh" \
  "Every print_fail in init.sh propagates to exit status (or is annotated)" \
  "Fail-emit lint found a print_fail without exit-status propagation (see scripts/lint-fail-emit-exit-status.sh --list)"

# ================================================================
# TEST 0c4: BL-057 — --non-interactive must honor AUTO_INSTALL_TOOLS env
# ================================================================
# Regression suite for BL-057: scripts/init.sh's resolve_and_install_tools
# called `read -rp` unconditionally when the resolved plan had
# auto_install/manual_install entries, terminating silently with rc=1
# under --non-interactive (closed stdin + set -euo pipefail). Surfaced as
# Step-5 dogfood DOGFOOD-001 on --platform mobile (Android Studio
# auto_install). Test asserts the post-fix contract:
#   • default AUTO_INSTALL_TOOLS → Y  → init succeeds (rc=0)
#   • AUTO_INSTALL_TOOLS=N            → init succeeds (rc=0), no install loop
#   • AUTO_INSTALL_TOOLS=Y (explicit) → round-trips to default
section "init.sh --non-interactive honors AUTO_INSTALL_TOOLS (BL-057)"
run_child_suite "tests/test-init-non-interactive-mobile-auto-install.sh" \
  "init.sh --non-interactive AUTO_INSTALL_TOOLS tests (3/3)" \
  "init.sh --non-interactive AUTO_INSTALL_TOOLS tests FAILED (run tests/test-init-non-interactive-mobile-auto-install.sh for details)"

# ================================================================
# TEST 0c5: BL-041 — write-permission preflight runs BEFORE framework-repo guard
# ================================================================
# Regression suite for BL-041 (LB-3): the framework-repo guard
# (guard_not_in_framework) historically ran BEFORE any write-permission
# probe, so a real operator who pointed --project-dir at an unwritable
# location saw the irrelevant developer-facing framework-repo refusal
# instead of a permission error, and tests/edge-cases-pre-init.sh E8b
# could not be exercised at all from inside the framework checkout.
# Fix: preflight_target_writable in scripts/lib/helpers.sh, wired into
# init.sh BEFORE guard_not_in_framework. Tests pin the layering both
# ways (preflight wins when target is unwritable; guard wins when
# preflight passes; neither false-positives outside the framework).
section "init.sh write-perm preflight before framework-repo guard (BL-041)"
run_child_suite "tests/test-init-write-perm-preflight.sh" \
  "init.sh BL-041 layering tests (3/3)" \
  "init.sh BL-041 layering tests FAILED (run tests/test-init-write-perm-preflight.sh for details)"

# ================================================================
# TEST 0c6: BL-199 — the README Quick Start actually works from the clone
# ================================================================
# README § Quick Start has always said clone → cd solo-orchestrator →
# ./init.sh, but init.sh called guard_not_in_framework, whose first arm is an
# UNCONDITIONAL cwd check — so from inside the clone init.sh refused before any
# prompt, even with --project-dir pointing at a benign external path. Only
# --dry-run worked, and no test ever ran the README's literal sequence (E8b
# above hit the same wall; BL-041 reordered preflight-before-guard to get the
# TEST past it). Karl's 2026-07-29 contract: running from the clone is the
# SUPPORTED flow; a bare --project-dir creates the project BESIDE the clone
# (anchor = SCRIPT_DIR/.., not the cwd); writing onto the framework — its root,
# anything inside it, or another clone — is still refused.
# Builds its own framework clone in a tempdir (init.sh needs its whole
# templates/scripts/docs tree beside it) and carries all seven mutation proofs
# in-suite. Invokes init.sh → aggregator lane only, not the tests.yml unit list.
# Deliberately NOT a fixed N/N label: T9 and M4 SKIP on case-sensitive
# filesystems (they exercise a case-variant path that is a genuinely different
# directory there), so the pass count differs by platform. A hardcoded count
# would read as a failure on one of the two. The child's own tally line reports
# `Skipped` explicitly, which is what makes those skips visible here — this
# helper prints the child's output only when the child FAILS.
section "init.sh runs from inside the clone, scaffolds beside it (BL-199)"
run_child_suite "tests/test-bl199-quickstart-from-clone.sh" \
  "init.sh BL-199 quick-start-from-clone tests (all cases + 7 mutation proofs)" \
  "init.sh BL-199 quick-start-from-clone tests FAILED (run tests/test-bl199-quickstart-from-clone.sh for details)"

# ================================================================
# TEST 0d: BACKLOG-REFERENCES LINT — cycle-7 Slot-5 process backstop
# ================================================================
# Sibling of the counter-antipattern lint above; catches drift between
# BL-NNN backlog entries and the PRs that close them. See
# scripts/lint-backlog-references.sh header for the defect classes
# and allowlist mechanism.
section "Backlog-references lint"
run_child_suite "scripts/lint-backlog-references.sh" \
  "Backlog references and Closed-status citations are consistent" \
  "Backlog-references lint found drift (see scripts/lint-backlog-references.sh --base origin/main --list)" \
  -- --base origin/main

section "Backlog-references lint — behavior test suite"
run_child_suite "tests/test-lint-backlog-references.sh" \
  "scripts/lint-backlog-references.sh behavior tests (10/10)" \
  "scripts/lint-backlog-references.sh behavior tests FAILED (run tests/test-lint-backlog-references.sh for details)"

# ================================================================
# TEST 0e: PLATFORM-MOBILE-MCP DOCS LINT
# ================================================================
# Asserts: init.sh has explicit mcp_server arms (no silent wildcard
# fall-through to web-api); docs/platform-modules/mobile.md §5.4
# does not recommend the deprecated expo-in-app-purchases package;
# docs/platform-modules/mobile.md §2.1 Option B is demoted with the
# 'advanced/not supported by Solo gates' warning and phase-state.json
# reconciliation guidance. Closes S3 platform-modules-mobile-mcp-2,
# -4, and -7.
section "Platform mobile/MCP docs-drift tests"
run_child_suite "tests/test-platform-mobile-mcp-docs.sh" \
  "tests/test-platform-mobile-mcp-docs.sh (8/8)" \
  "tests/test-platform-mobile-mcp-docs.sh FAILED — re-run for details"

# ================================================================
# TEST 0f-0s: BL-034 WAVE 1-4 ORPHAN-TEST REGISTRATION
# ================================================================
# Wires every Wave-1-4 cohort test file (and recent post-audit
# additions through PR #107) into this aggregator. Before this PR,
# 73 tests/test-*.sh files plus the edge-cases-*.sh aggregators
# executed only when a human manually invoked them — silent
# regressions across intake-wizard, reconfigure, bypass-audit,
# check-phase-gate, host drivers, pending-approval,
# verify-install, upgrade-project, lint scripts, and the
# host-aware quartet plan were unsignaled. See BL-034.
#
# Discipline (per BL-034 brief):
#   • No `|| true` wraps. Known-RED tests are gated on the
#     SKIP_KNOWN_FAILING env var, not silenced.
#   • Each registered test invoked exactly once, captures rc,
#     and contributes to PASS/FAIL counts via pass()/fail().
#   • Fast tests (lints, unit-style) run first; slow tests
#     (init.sh e2e, upgrade walks, edge-cases aggregators)
#     run later in this block.
#
# Operator escape (local iteration only):
#   SKIP_KNOWN_FAILING=1 bash tests/full-project-test-suite.sh
# Skips the known-RED tests cited inline below. Default = run all.
SKIP_KNOWN_FAILING="${SKIP_KNOWN_FAILING:-0}"

# ----------------------------------------------------------------
# TEST 0f: LINT BEHAVIOR SUITES — fix-functions-stderr + raw-read-prompt
# ----------------------------------------------------------------
# Sibling behavior suites for the wave-3 anti-pattern lints (PR #96).
# scripts/lint-fix-functions-stderr.sh and scripts/lint-raw-read-prompt.sh
# both have repo-wide invocations in CI; this block validates the
# linters' OWN regression coverage (false-negative / false-positive /
# allowlist / heredoc / comment handling) so a broken lint script
# can't silently start passing bad code.
section "Lint behavior suites (fix-functions-stderr, raw-read-prompt)"
run_child_suite "tests/test-lint-fix-functions-stderr.sh" \
  "scripts/lint-fix-functions-stderr.sh behavior tests (10/10)" \
  "scripts/lint-fix-functions-stderr.sh behavior tests FAILED (run tests/test-lint-fix-functions-stderr.sh for details)"
run_child_suite "tests/test-lint-raw-read-prompt.sh" \
  "scripts/lint-raw-read-prompt.sh behavior tests" \
  "scripts/lint-raw-read-prompt.sh behavior tests FAILED (run tests/test-lint-raw-read-prompt.sh for details)"

# BL-197: the diagnostic-destruction backstop — a failure report that
# discards the evidence the reader needs to act on it. Same shape as the
# block above: run the linter's OWN behavior suite so a narrowing of its
# predicate (or of a carve-out) can't quietly start blessing the class.
run_child_suite "tests/test-lint-diagnostic-destruction.sh" \
  "scripts/lint-diagnostic-destruction.sh behavior tests" \
  "scripts/lint-diagnostic-destruction.sh behavior tests FAILED (run tests/test-lint-diagnostic-destruction.sh for details)"

# BL-076: no test may execute init.sh in a shape that can create a REAL
# remote repo against an authenticated host (the kraulerson/foo leak).
# Run the lint against the live tree AND its own behavior suite so a
# regression in the guard (false negative letting a live run through, or
# false positive on a reporter string / mocked run) is caught here.
section "No-live-remote-in-tests lint (BL-076)"
run_child_suite "scripts/lint-no-live-remote-in-tests.sh" \
  "No test executes init.sh in a live-remote-reachable shape" \
  "Non-hermetic init run found (see scripts/lint-no-live-remote-in-tests.sh --list)"
run_child_suite "tests/test-lint-no-live-remote.sh" \
  "scripts/lint-no-live-remote-in-tests.sh behavior tests (80/80)" \
  "scripts/lint-no-live-remote-in-tests.sh behavior tests FAILED (run tests/test-lint-no-live-remote.sh for details)"

# BL-051: tests/test-resolve-tools-memoization.sh — proves init.sh's
# get_available_platforms() memoizes its filesystem scan (guard-var +
# cached string, bash-3.2-safe) so 10 invocations trigger exactly one
# scan, not ten. The counter-spy assertion is mutation-provable: revert
# the memoization and the scan fires 10× → T2 goes red. (Function is in
# init.sh, not resolve-tools.sh — the BL-051/Step-4 filename is a known
# misattribution; the test filename honors the backlog naming.)
run_child_suite "tests/test-resolve-tools-memoization.sh" \
  "init.sh get_available_platforms() memoization (BL-051, 2/2)" \
  "init.sh get_available_platforms() memoization tests FAILED (run tests/test-resolve-tools-memoization.sh for details)"

# BL-038: tests/test-lint-tests-registered.sh — behavior suite for the
# runner-registration backstop. Validates the lint's positive,
# negative, EXEMPT-marker, mutation, and reverse-mutation paths so a
# regression in the lint itself (false negative on a new orphan,
# false positive on a comment-mention) is surfaced at the aggregator.
run_child_suite "tests/test-lint-tests-registered.sh" \
  "scripts/lint-tests-registered.sh behavior tests" \
  "scripts/lint-tests-registered.sh behavior tests FAILED (run tests/test-lint-tests-registered.sh for details)"

# BL-038: repo-wide lint invocation. Refuses to merge a new
# tests/test-*.sh file unless an aggregator invokes it or the file
# carries an EXEMPT marker. See scripts/lint-tests-registered.sh
# header for the registration contract + KNOWN_ORPHANS_PENDING_BL035
# bridge.
section "Tests-registered lint (BL-038 structural backstop)"
run_child_suite "scripts/lint-tests-registered.sh" \
  "Every tests/test-*.sh is invoked by an aggregator (or EXEMPT)" \
  "Tests-registered lint found unregistered test file(s) (see scripts/lint-tests-registered.sh --list)"

# BL-184: this suite's OWN evidence contract. Slices the header of this file
# through its `# BL-184-CHILD-EVIDENCE-END` marker and drives the real
# run_child_suite against fixture children, pinning that a RED child's failing
# case NAME reaches the log (including when the child is chattier than the tail
# bound and fails early), that a GREEN child still contributes zero bytes, that
# a RED child does not abort the run under `set -e`, and that no delegate here
# has regressed to the evidence-destroying discard shape. Hermetic, no
# scaffolding -> both lanes.
section "BL-184: child-suite evidence contract"
run_child_suite "tests/test-bl184-child-suite-evidence.sh" \
  "tests/test-bl184-child-suite-evidence.sh (T0-T13 evidence contract)"

# BL-048: tests/test-lint-doc-anchors.sh — behavior suite for the
# dead-in-document-anchor backstop. Validates the lint's positive,
# negative, fence-aware, dedup-suffix, and cross-file-out-of-scope
# paths so a regression in the lint itself (false negative on a
# broken anchor, false positive on fenced example content) is
# surfaced at the aggregator.
run_child_suite "tests/test-lint-doc-anchors.sh" \
  "scripts/lint-doc-anchors.sh behavior tests" \
  "scripts/lint-doc-anchors.sh behavior tests FAILED (run tests/test-lint-doc-anchors.sh for details)"

# BL-048: repo-wide lint invocation. Fails when a markdown file under
# docs/ contains a `[text](#anchor)` reference whose target heading
# doesn't exist in the same file (GitHub-derived slug, fence-aware).
# See scripts/lint-doc-anchors.sh header for the derivation contract.
section "Doc-anchors lint (BL-048 structural backstop)"
run_child_suite "scripts/lint-doc-anchors.sh" \
  "Every in-document anchor reference under docs/ resolves" \
  "Doc-anchors lint found broken anchor reference(s) (see scripts/lint-doc-anchors.sh --list)"

# BL-196: tests/test-lint-bl-markers.sh — behavior suite for the
# marker-citation backstop. Validates both directions (marker -> backlog
# entry, prose citation -> live marker), the family/glob resolution rules,
# the false-positive guards that keep bare prose hyphenation out of scope,
# the frozen-surface exclusions, the allowlist semantics, and the vacuity
# floor — plus the fence-excision mutation that proves the cite -> marker
# check is where the comment says it is.
section "Marker-citation lint (BL-196 structural backstop)"
run_child_suite "tests/test-lint-bl-markers.sh" \
  "scripts/lint-bl-markers.sh behavior tests" \
  "scripts/lint-bl-markers.sh behavior tests FAILED (run tests/test-lint-bl-markers.sh for details)"

# BL-196: repo-wide lint invocation. Fails when prose in the live surface
# cites a `# BL-NNN-…` marker that no longer exists in the code surface,
# or when a marker in code names a backlog entry that was never filed.
# See scripts/lint-bl-markers.sh header for the surface definitions.
run_child_suite "scripts/lint-bl-markers.sh" \
  "Every live marker citation resolves to a marker in code" \
  "Marker-citation lint found broken citation(s) (see scripts/lint-bl-markers.sh --list)"

# Delta track D1: tests/test-lint-delta-boundary.sh — behavior suite for the
# dependency-direction boundary lint. Pins both match tiers (literal module
# path, then the bare `delta-` prefix that catches variable composition), the
# CORE surface, the seam allowlist's cardinality-of-one, the reason-bearing
# inline allowlist, the vacuity floor, and — case by case, atom by atom — the
# executed-lines stripper whose sibling predicate re-opened the same hole three
# times (CLAUDE.md, `# BL-181-UNIT-LANE-PREDICATE`). See
# docs/designs/2026-08-02-delta-track-v1.md §3.3.
section "Delta boundary lint (D1 severability backstop)"
run_child_suite "tests/test-lint-delta-boundary.sh" \
  "scripts/lint-delta-boundary.sh behavior tests" \
  "scripts/lint-delta-boundary.sh behavior tests FAILED (run tests/test-lint-delta-boundary.sh for details)"

# Delta track D1: repo-wide lint invocation. Fails when a core file names a
# delta-module path (or carries a bare `delta-` token) on an executed line —
# the fusion that would silently end the module's severability.
run_child_suite "scripts/lint-delta-boundary.sh" \
  "No core -> delta dependency edge outside the one declared seam" \
  "Delta boundary lint found a core -> delta edge (see scripts/lint-delta-boundary.sh --list)"

# Brownfield adoption WP0: tests/test-lint-module-dependencies.sh — behavior
# suite for the module-dependency lint covering Scout and the adoption driver.
# Pins both match tiers (literal manifest paths, then the path-shaped segment
# tokens that catch variable composition), M5's scout-only zero-dependency arm
# IN BOTH DIRECTIONS, the CORE surface, the core allowlist's cardinality-of-
# ZERO, the reason-bearing inline allowlist, two vacuity floors, and — case by
# case, atom by atom, in both the narrowing and the widening direction — the
# executed-lines stripper whose sibling predicate re-opened the same hole three
# times (CLAUDE.md, `# BL-181-UNIT-LANE-PREDICATE`). See
# docs/module-contract.md and
# docs/designs/2026-08-02-brownfield-adoption-v1.md §3.3.
section "Module-dependency lint (brownfield severability backstop)"
run_child_suite "tests/test-lint-module-dependencies.sh" \
  "scripts/lint-module-dependencies.sh behavior tests" \
  "scripts/lint-module-dependencies.sh behavior tests FAILED (run tests/test-lint-module-dependencies.sh for details)"

# Brownfield adoption WP0: repo-wide lint invocation. Fails when a core file
# names a brownfield-module path on an executed line (M3), or when a Scout file
# names a core lib (M5) — the two fusions that would silently end the module's
# severability and Scout's run-anywhere property.
run_child_suite "scripts/lint-module-dependencies.sh" \
  "No core -> module dependency edge, and the scanner depends on nothing" \
  "Module-dependency lint found a violation (see scripts/lint-module-dependencies.sh --list)"

# Brownfield adoption WP1: tests/test-brownfield-wp1-scout.sh — behaviour suite
# for Scout, the read-only scanner (scripts/scout.sh + scripts/lib/scout/), and
# its first three report sections (§8.2 stack / phaseMap / reality).
# Read-only is proven by TREE HASH before/after over the whole fixture —
# path + type + mode + content, `.git/` included — on a bare tree and a git
# tree, with a live-instrument control (R3) so the proof cannot be vacuous.
# M5 is proven twice: Scout alone in an EMPTY tree (H1), and the WP0
# carry-forward R-WP0-3 with every core lib AND every core entry script moved
# aside (H2), because the lint's M5 arm forbids core LIB basenames only.
# The extracted ladder takes the MAXIMUM REACHED rung, not validate.sh's
# last-wins (§4.4 correction 2), and the five reality probes are read-only
# copies of verify_init with branch_protection pinned to `unknown`.
# Mutation-proved IN THE SUITE (X1-X4, each mutant built, line-counted and
# run against an unmutated control): restore last-wins -> the HANDOFF fixture
# reports 4 not 2; a probe that writes state -> the tree-hash proof reds; a
# branch_protection probe that consults the filesystem -> its `unknown` pin
# reds; one source line into a Scout lib -> lint-module-dependencies rc=1 on
# M5. Never touches the scaffolder -> both lanes.
run_child_suite "tests/test-brownfield-wp1-scout.sh" \
  "Scout read-only scanner (stack, phaseMap, reality)" \
  "Scout scanner tests FAILED (run tests/test-brownfield-wp1-scout.sh for details)"

# Brownfield adoption WP2: tests/test-brownfield-wp2-scout-sections.sh — the
# remaining four report sections (§8.2 secrets / collisions / testsBaseline /
# intakePrefill), and the package where a defect is worst: its failure mode is
# a leaked credential in a committed file.
# THE PLANTED-SECRET PROOF (§6.5) is the reason this suite exists. Four
# BASE32-valid synthetic AWS keys are planted — one in a DIFF, one in a COMMIT
# MESSAGE, one carrying that message's commit so the message reaches the report
# at all, and one inside a git hook — and NONE of them may occur in any byte of
# any artifact Scout writes, temp residue included. The non-zero finding count
# on the diff plant is asserted FIRST, because a dud plant (a non-BASE32
# character, or the allowlisted AKIAIOSFODNN7EXAMPLE) yields zero findings and
# makes every later assertion pass for the wrong reason.
# Mutation-proved IN THE SUITE: dropping --redact alone leaves the artifacts
# clean (the allowlist holds); adding Secret/Match to the allowlist alone
# leaves them clean (--redact holds); doing BOTH leaks the diff plant; and
# replacing the allowlist with the tool's full 18-field report — ONE line, with
# --redact still on — leaks the COMMIT MESSAGE plant, which is C7 and the
# mutation that matters. gitleaks is detected, and a skip is LOUD: the tally
# line reports it and the suite prints a banner, because a silently-skipped
# planted-secret proof is the defect class this package is written against.
# Never touches the scaffolder -> both lanes.
run_child_suite "tests/test-brownfield-wp2-scout-sections.sh" \
  "Scout secrets/collisions/tests/prefill (planted-secret allowlist proof)" \
  "Scout WP2 section tests FAILED (run tests/test-brownfield-wp2-scout-sections.sh for details)"

# Brownfield adoption WP3: tests/test-brownfield-wp3-adoption-arms.sh — the
# IN-CORE ENABLING ARMS, and the design's own named LINCHPIN: the only
# brownfield package that touches a gate. The `adopted` flag accessor,
# soif_adoption_stamp, the TDD pre-adoption exemption, and stamp acceptance in
# check-phase-gate.sh.
# EVERY VERDICT IS AN EXIT CODE. In check-phase-gate.sh the [WARN]/[FAIL] label
# is cosmetic and an exemption is the ABSENCE of an `issues` increment, so a
# test that greps a label proves nothing.
# The TDD arm is proved in BOTH DIRECTIONS and direction (ii) is the one that
# matters: neuter the exemption and a pre-adoption commit blocks; neuter the
# BOUND and a POST-adoption commit with no test passes — an unbounded exemption
# is a permanent TDD waiver wearing an adoption badge.
# T7 IS THE ATTACK BATTERY AND IT IS NOT OPTIONAL. The first cut of this WP
# shipped 19/19 green with a bound that everyday git defeated: the T-series
# never constructed a divergent history, and six of ten histories exempted a
# POST-adoption commit — a local rebase, a SQUASH MERGE (a GitHub default, and
# the worst: it exempts every subsequent mainline commit forever), an orphan
# branch, a cherry-pick, a second stamp, and a working-copy anchor tamper. All
# ten are pinned here, T1 stays as the control that a predicate which merely
# blocked everything would fail, and T8 proves EACH of the corrected bound's two
# conjuncts load-bearing separately — one conjunct proven only jointly can be
# dead code, and dead code here is a reopened hole. The stamp is proved
# additive against a foreign top-level key AND against all five §8.5
# existing-file writers run in sequence, each writer's jq filter pinned at
# sites==1 in its own shipped source so a changed writer fails loudly instead
# of leaving a stale copy under test. Every mutant is anchored at sites==1,
# line-counted at exactly one changed line, mode-preserving, run in a FRESH
# fixture, and asserted TO STILL PARSE — the first cut of one mutation landed
# mid-continuation of a two-line `if`, counted 2 changed lines, and proved a
# syntax error. Never touches the scaffolder -> both lanes.
run_child_suite "tests/test-brownfield-wp3-adoption-arms.sh" \
  "Adoption enabling arms (flag, stamp, bounded TDD exemption, gate acceptance)" \
  "Adoption WP3 arm tests FAILED (run tests/test-brownfield-wp3-adoption-arms.sh for details)"

# Brownfield adoption WP3: tests/test-brownfield-wp3-regenerate-path.sh — the
# regenerate-path proof, RE-AIMED at v1.1 (design §0.2 R-BF-1) because v1.0's
# version was refuted as trivially green: it ran fix_phase_state(), which never
# touches manifest.json and so could not have failed.
# The real path is exercised for real: a committed adoption stamp, the manifest
# deleted, and the SHIPPED fix_framework_manifest executed, which delegates to
# the UPSTREAM framework installer and rewrites the manifest wholesale from a
# key set carrying none of this framework's keys. The loss CANNOT be prevented
# — the writer is in a different repository — so what is proved is that it is
# DETECTED AND REPORTED LOUDLY, and that removing the detection makes the
# project SILENTLY un-adopt. R2 is a non-vacuity gate for R3/R4: a manifest that
# never regenerated would make the detector fire for the wrong reason.
# EXECUTES the upstream installer, so it is legitimately unit-lane exempt and
# lives here only; it SKIPS cleanly when the upstream clone is absent.
run_child_suite "tests/test-brownfield-wp3-regenerate-path.sh" \
  "Adoption stamp regenerate path (loud detection of an unpreventable loss)" \
  "Adoption WP3 regenerate-path tests FAILED (run tests/test-brownfield-wp3-regenerate-path.sh for details)"

# Brownfield adoption WP4: tests/test-brownfield-wp4-driver.sh — the DRIVER
# (scripts/adopt-project.sh), the scenario chooser, scenario placement and
# reverse intake.
# THREE PROPERTIES CARRY THE WEIGHT AND EACH IS PINNED TWICE.
# (1) The chooser is Karl's sentence VERBATIM and is a DECISION, not a
#     phrasing: pinned by STRING EQUALITY against a literal spelled
#     independently in the suite, again as a whole line of the real
#     transcript, and — because §4.2 explicitly rejects presenting a guess as
#     a default for the most consequential answer in the flow — by withholding
#     the answer and requiring the run to STOP rather than choose.
# (2) The floor rule is ONE-DIRECTIONAL: both directions are asserted (an
#     interview that lowers the placement does, one that raises it does not)
#     and the mutation neuters the floor so the SAME interview raises S2 from
#     2 to 4.
# (3) The state-creation order is phase-state -> intake -> manifest because
#     the failure directions are ASYMMETRIC. Every interruption point is
#     executed, and the safe row is asserted through BOTH of §8.4's surfaces —
#     the gate's exit code AND read_enforcement_level — never a label.
#     Reversing the order makes the unsafe row reachable: a manifest, no
#     phase-state, and a gate that skips entirely at rc 0.
# Data classification's non-skippability is asserted THROUGH THE GATE that
# makes it mechanical: the mutant completes a run without it and the resulting
# project then FAILS its own Phase 1->2 ZDR backstop, with a positive control
# so that failure cannot be vacuous. The TDD bound WP3 shipped is proved END TO
# END on the adopted project, running the project's OWN installed gate, and the
# blocked direction asserts exit 3 — the BL-072 TDD arm specifically — rather
# than merely non-zero. Mutants run against a scratch framework MIRROR, so a
# failure here can never leave this repository mutated. Never invokes the
# scaffolder (it copies init.sh into the mirror; it does not run it) -> both lanes.
run_child_suite "tests/test-brownfield-wp4-driver.sh" \
  "Adoption driver (chooser verbatim, floor rule, reverse intake, fail-safe write order)" \
  "Adoption WP4 driver tests FAILED (run tests/test-brownfield-wp4-driver.sh for details)"

# Brownfield adoption WP5b: tests/test-brownfield-wp5b-test-debt.sh — the
# TEST-DEBT LEDGER (.claude/test-debt.json) and its tier ratchet, which is
# kind (c)'s forward equivalent: the ordering of pre-adoption commits is not a
# re-runnable fact, so what is enforced instead is that the untested set may
# not GROW and that a ledgered file which is TOUCHED must leave the set.
# THE SECOND MUTATION DIRECTION IS THE POINT. Neutering an arm and watching
# the untested set grow silently is the obvious half. The other half — neuter
# the TIER FLOOR and watch the arm refuse a `no`-tier project — is the one
# that usually gets skipped, and a ratchet that blocks a poc_mode project is
# not a stricter ratchet, it is the shape that makes an operator disable the
# framework (the false-FAIL doctrine of BL-122/BL-149). Both directions are
# proved for BOTH arms: M1/M2 neuter the arms, M3/M4 neuter the floor and
# observe it through each arm's own fixture, M5 promotes the `light` row so
# the identical WARN becomes a block (the `[WARN]` trap, asserted as an exit
# code and never as a label).
# The tier read consumes read_enforcement_level and assert_choosable and
# RAISES ONLY, so `## BL-221:`'s live fail-open — `.deployment // "personal"`
# resolving an ABSENT key to the choosable tier — cannot lower anything; M6
# deletes the key-presence guard and the same manifest buys silence.
# Never invokes the scaffolder -> both lanes.
run_child_suite "tests/test-brownfield-wp5b-test-debt.sh" \
  "Adoption test-debt ledger + tier ratchet (non-growth, touch-repays, both mutation directions)" \
  "Adoption WP5b test-debt tests FAILED (run tests/test-brownfield-wp5b-test-debt.sh for details)"
# Brownfield adoption WP6: tests/test-brownfield-wp6-collision-archive.sh — the
# COLLISION ARCHIVE (§7.2's layout and MANIFEST), the disclosure, the re-add
# warning and its audit row, and §7.3's archive-secrets refusal.
# THE SECURITY HALF IS THE POINT. Archiving a `.git/hooks/` file promotes an
# UNTRACKED file into version control, so adoption can commit a credential that
# was never committed before. The suite plants a BASE32-valid AWS key in the
# fixture's pre-commit hook and asserts, IN THIS ORDER: that the plant is live
# and the scan found it (a dud plant makes every later assertion vacuous — the
# §6.5 lesson applied to a different surface); that the matching entry refuses
# to stage while its CLEAN SIBLING in the same archive still commits; and that
# the plant reaches zero bytes of the committed tree, the MANIFEST, the
# transcript and the ledger. Every absence has a positive control, including
# the `git grep HEAD` probe, which must find a token that IS committed.
# Three mutations: neuter the pre-staging scan (the secret is committed);
# suppress the re-add audit row (the file is still restored and nothing is
# recorded — a SILENT re-add); and drift the emitter's type literal by one
# character, which the REAL T6 predicate — extracted from
# tests/test-bl029-integration.sh rather than re-typed — must reject.
# Never invokes the scaffolder (it copies init.sh into a mutation mirror; it
# does not run it) -> both lanes.
run_child_suite "tests/test-brownfield-wp6-collision-archive.sh" \
  "Collision archive (layout, MANIFEST, disclosure, re-add audit, archive-secrets refusal)" \
  "Adoption WP6 collision-archive tests FAILED (run tests/test-brownfield-wp6-collision-archive.sh for details)"

# BL-225: the staging preflight. T1 REPRODUCES the defect (a mixed `git add`
# pathspec stages the clean paths and exits 1) rather than describing it, so a
# git that ever changed that behaviour would be caught here rather than in a
# half-staged adoptee. Sources the adopt libs directly; never invokes the
# scaffolder -> both lanes.
run_child_suite "tests/test-bl225-staging-preflight.sh" \
  "Adoption staging preflight (refuse whole, never half-stage; fail-closed check-ignore)" \
  "BL-225 staging-preflight tests FAILED (run tests/test-bl225-staging-preflight.sh for details)"

run_child_suite "tests/test-bl225-prewrite-preflight.sh" \
  "BL-225: the refusal must arrive before the FIRST write, not just before staging" \
  "BL-225 pre-write preflight tests FAILED (run tests/test-bl225-prewrite-preflight.sh for details)"

# BL-242 WP9a: the chooser deletion and the act boundaries. Almost every
# assertion in it is an ABSENCE (a question no longer asked, a field no longer
# recorded, a stub no longer printed), so every one of them is paired with a
# positive control in the same fixture — the run completed, the state exists,
# the surviving half of the surface is present. Eight mutants, and DERIVE that
# rather than trusting this sentence — it said six for two rounds after R4 and
# R5 landed:
#   grep -c 'pass "[A-Z0-9]* (MUTATION)' tests/test-brownfield-wp9-act-boundaries.sh
# A bare `grep -c '(MUTATION)'` returns 31; the string appears in prose too. Runs the driver
# against fixtures and a scratch framework MIRROR; never invokes the
# scaffolder -> both lanes.
run_child_suite "tests/test-brownfield-wp9-act-boundaries.sh" \
  "Adoption WP9a act boundaries (chooser deleted, tier question kept, phase-0 landing, stamp v2)" \
  "Adoption WP9a act-boundary tests FAILED (run tests/test-brownfield-wp9-act-boundaries.sh for details)"

# WP9b — A1's three-arm re-adoption preflight and A4's APPROVAL_LOG.md. Its
# two arms that matter most are the ones whose MUTANTS EXIT ZERO: dropping
# preflight arm 2 or arm 3 completes an adoption over a tree that must be
# refused, so neither of those assertions may key on an exit code — they read
# the tree hash and the state. DERIVE the mutant count, never quote it:
#   grep -c '_mutate_state "\|_mutate_lib "' tests/test-brownfield-wp9b-preflight-approval.sh
# NOT `grep -c 'pass "[A-Z0-9]* (MUTATION)'` — that class cannot match the
# lowercase `d` in `PM1d`, so it under-counted by exactly the mutant review
# forced this suite to add. A recipe that silently drops the newest member is
# worse than no recipe — AND THIS ONE DID IT AGAIN one round later, when the
# suite grew a second mutation helper (`_mutate_lib`, for adopt-archive.sh) and
# the recipe still named only the first. Both are matched now; add the next one
# HERE when you add it.
# Runs the driver against fixtures and a scratch framework MIRROR; reads
# init.sh but never invokes it -> both lanes.
run_child_suite "tests/test-brownfield-wp9b-preflight-approval.sh" \
  "Adoption WP9b preflight + approval log (A1's three arms, A4's tier-matched log written first)" \
  "Adoption WP9b preflight/approval-log tests FAILED (run tests/test-brownfield-wp9b-preflight-approval.sh for details)"

# WP10a — tool resolution at §8.2 step 2, and §6.2's re-scan-after-install.
# Its sharpest assertion is a CANARY, not a string: `install_cmd` is not always
# a command (the tool matrix ships a `manual` URL fallback), and X2 proves the
# driver never pipes it to a shell. DERIVE the mutant count, never quote it:
#   grep -c '_mutate "' tests/test-brownfield-wp10a-tool-resolution.sh
# Drives the driver against fixtures and a scratch mirror, with the resolver
# itself stubbed through SOIF_ADOPT_RESOLVER so no test installs anything on
# the host -> both lanes.
run_child_suite "tests/test-brownfield-wp10a-tool-resolution.sh" \
  "Adoption WP10a tool resolution (resolver at step 2, no non-command ever executed, §6.2 re-scan)" \
  "Adoption WP10a tool-resolution tests FAILED (run tests/test-brownfield-wp10a-tool-resolution.sh for details)"

# BL-253: an adopted project is born with a scaffolded project's state — the
# tier key's second half is null for production, as init.sh writes it, so
# --start-phase4 does not refuse every adoptee and the organizational
# Pre-Phase-0 guard fires. Oracle is init.sh's emitter read as source.
run_child_suite "tests/test-bl253-adoption-state-parity.sh" \
  "BL-253 adoption state parity (poc_mode null like init.sh; --start-phase4 and the org Pre-Phase-0 guard)" \
  "BL-253 adoption state-parity tests FAILED (run tests/test-bl253-adoption-state-parity.sh for details)"
# BL-311 rows 2 and 8: a Guardrails-only .claude/ adopts and keeps every
# setting (a manifest with any Solo key still refuses); the track is asked,
# with init.sh's descriptions and rules, and never defaulted.
run_child_suite "tests/test-bl311-b-adopt-guardrails-track.sh" \
  "BL-311 rows 2 and 8: a Guardrails-only .claude/ adopts; the track is asked" \
  "BL-311 Guardrails-only/track tests FAILED (run tests/test-bl311-b-adopt-guardrails-track.sh for details)"
# BL-311 rows 4 and 5: Scout runs the test command through the detected
# package manager (uv run --frozen pytest, npm test, ...), and the ignore-rule block
# names the rule, its file and line, grouped by rule, with the one-line fix.
run_child_suite "tests/test-bl311-c-scout-runner-ignore-rule.sh" \
  "BL-311 rows 4 and 5: the test runner is prefixed; the ignoring rule is named" \
  "BL-311 runner/ignore-rule tests FAILED (run tests/test-bl311-c-scout-runner-ignore-rule.sh for details)"
# BL-311 rows 6 and 7: README, adoption.md and user-guide.md clone the framework
# to one place and run its scripts from there; adoption.md step 2's settings
# snippet is exactly one user-settings autoMode.environment line, scoped to code
# to run and never a destination for data, with no allow list beside it, plus
# the fallback for when Claude is still refused; and the assessment prompt sends
# an auto-mode refusal of the finisher to the human in words the bypass
# detector does not flag.
run_child_suite "tests/test-bl311-e-clone-path.sh" \
  "BL-311 rows 6 and 7: one clone path; one scoped autoMode.environment line; the fallback" \
  "BL-311 clone-path/auto-mode settings tests FAILED (run tests/test-bl311-e-clone-path.sh for details)"
# BL-311 row 3: the bypass detector's Stop arm records an agent relaying a
# check's own documented escape (an attested variable with its reason, or the
# `!` hand-to-human step) as relayed_framework_escape and raises no sentinel
# for it; a real proposal beside it still raises.
run_child_suite "tests/test-bl311-d-relayed-escape.sh" \
  "BL-311 row 3: a relayed framework escape is recorded, not raised as a bypass proposal" \
  "BL-311 relayed-escape tests FAILED (run tests/test-bl311-d-relayed-escape.sh for details)"

# BL-254: a generated CI pipeline may only call scripts the scaffold ships,
# and a governance check may not swallow its own failure; plus the lint that
# keeps the user guide's script table equal to the derived shipped set.
run_child_suite "tests/test-bl254-ci-templates-call-shipped-scripts.sh" \
  "BL-254 CI templates call only shipped scripts; governance steps not swallowed" \
  "BL-254 CI-template/shipped-set tests FAILED (run tests/test-bl254-ci-templates-call-shipped-scripts.sh for details)"
run_child_suite "tests/test-lint-user-guide-scripts.sh" \
  "BL-254 lint-user-guide-scripts (table rows == shipped top-level set, both directions)" \
  "BL-254 lint-user-guide-scripts tests FAILED (run tests/test-lint-user-guide-scripts.sh for details)"

# BL-255: operator text (project name, description) is escaped before it is
# used as a sed replacement — `&`, `\`, the delimiter, newlines.
run_child_suite "tests/test-bl255-sed-replacement-escape.sh" \
  "BL-255 sed replacement escape (soif_sed_repl_esc; both renderers end to end; name sites pinned)" \
  "BL-255 sed-replacement-escape tests FAILED (run tests/test-bl255-sed-replacement-escape.sh for details)"

# BL-256: two "no unearned receipt" breaks — a semgrep archive that cannot be
# counted is not "0 findings", and a UAT solo attestation that cannot be
# recorded is refused, not announced as recorded.
run_child_suite "tests/test-bl256-unearned-receipts.sh" \
  "BL-256 unearned receipts (P3 semgrep count needs a .results array; UAT attestation refused when unrecordable)" \
  "BL-256 unearned-receipt tests FAILED (run tests/test-bl256-unearned-receipts.sh for details)"

run_child_suite "tests/test-bl259-tsv-empty-field-shift.sh" \
  "BL-259: an empty @tsv field must not collapse and shift the resolver row" \
  "BL-259 tsv-field-shift tests FAILED (run tests/test-bl259-tsv-empty-field-shift.sh for details)"

run_child_suite "tests/test-bl263-bl264-uat-template-dom.sh" \
  "BL-263/BL-264: UAT scenario text is escaped, and addBug appends without erasing" \
  "BL-263 scenario-escaping tests FAILED (run tests/test-bl263-bl264-uat-template-dom.sh for details)"
run_child_suite "tests/test-bl261-contributor-sast-live.sh" \
  "BL-261: the contributor hook's SAST arm resolves its config and RUNS in the framework checkout" \
  "BL-261 contributor SAST tests FAILED (run tests/test-bl261-contributor-sast-live.sh for details)"
run_child_suite "tests/test-brownfield-wp9d-driver-edges.sh" \
  "WP9d: the driver's edges — R1's step-0 placement refusals, the hooks path's shape, the write test, the identity precheck, the derived live sentence" \
  "WP9d driver-edge tests FAILED (run tests/test-brownfield-wp9d-driver-edges.sh for details)"
run_child_suite "tests/test-brownfield-wp9d-window-rehearsal.sh" \
  "WP9d: the adoption window and its --finish route, and the rehearsal's bound" \
  "WP9d window/rehearsal tests FAILED (run tests/test-brownfield-wp9d-window-rehearsal.sh for details)"
run_child_suite "tests/test-brownfield-wp10b-own-scan.sh" \
  "WP10b/1: the secrets stop scans a no-checkout clone under the framework's own rules" \
  "WP10b own-scan tests FAILED (run tests/test-brownfield-wp10b-own-scan.sh for details)"
run_child_suite "tests/test-brownfield-wp11-archive-classes.sh" \
  "WP11: the document and state archive classes, framework-wins, and I20" \
  "WP11 archive-class tests FAILED (run tests/test-brownfield-wp11-archive-classes.sh for details)"
run_child_suite "tests/test-bl289-gitleaks-version-floor.sh" \
  "BL-289: the gitleaks version floor is raised to 8.19.0 and enforced" \
  "BL-289 version-floor tests FAILED (run tests/test-bl289-gitleaks-version-floor.sh for details)"
run_child_suite "tests/test-brownfield-wp10b-decision-table.sh" \
  "WP10b/2: §6.1's ten-cell tier table and the dispositions that lift a stop" \
  "WP10b decision-table tests FAILED (run tests/test-brownfield-wp10b-decision-table.sh for details)"
run_child_suite "tests/test-bl296-hook-roster-unconditional.sh" \
  "BL-296: Solo's own session-hook roster registers without the CDF clone" \
  "BL-296 roster tests FAILED (run tests/test-bl296-hook-roster-unconditional.sh for details)"
# BL-403 (b): a failed Guardrails clone or install, or a roster that did not
# register, ended "Setup Complete" with exit 0. Runs init.sh: full lane only.
run_child_suite "tests/test-bl403-setup-incomplete.sh" \
  "BL-403: the Guardrails clone, install and the hook roster end Setup INCOMPLETE; verify-install's manual issues do not" \
  "BL-403 setup-incomplete tests FAILED (run tests/test-bl403-setup-incomplete.sh for details)"
run_child_suite "tests/test-brownfield-wp7-adoption-record.sh" \
  "WP7/1: the Adoption Record and its eight-clause structural contract" \
  "WP7 Adoption Record tests FAILED (run tests/test-brownfield-wp7-adoption-record.sh for details)"
run_child_suite "tests/test-brownfield-wp7b-commit-hook.sh" \
  "WP7/3: the commit-time scanners on the adoption path" \
  "WP7/3 commit-hook tests FAILED (run tests/test-brownfield-wp7b-commit-hook.sh for details)"
run_child_suite "tests/test-brownfield-dispositions-template.sh" \
  "BL-242: the secrets stop prints a dispositions template an operator can fill" \
  "dispositions-template tests FAILED (run tests/test-brownfield-dispositions-template.sh for details)"
run_child_suite "tests/test-brownfield-wp12b-framework-docs.sh" \
  "WP12b: the framework documents an adopted project receives" \
  "WP12b framework-docs tests FAILED (run tests/test-brownfield-wp12b-framework-docs.sh for details)"
run_child_suite "tests/test-brownfield-wp7d-audit-rows.sh" \
  "WP7: the audit rows and the secrets-dispositions join table" \
  "WP7 audit-row tests FAILED (run tests/test-brownfield-wp7d-audit-rows.sh for details)"
run_child_suite "tests/test-brownfield-wp7e-ci-carveout.sh" \
  "WP7: the CI carve-out — their pipelines read, never changed; the framework's CI at its own name" \
  "WP7 CI carve-out tests FAILED (run tests/test-brownfield-wp7e-ci-carveout.sh for details)"
run_child_suite "tests/test-brownfield-wp12a-assessment.sh" \
  "WP12a: the assessment prompt and the Act 4 finisher" \
  "WP12a assessment tests FAILED (run tests/test-brownfield-wp12a-assessment.sh for details)"
run_child_suite "tests/test-brownfield-wp7f-provenance.sh" \
  "WP7: the provenance header on the reconstructed intake, and its exact check" \
  "WP7 provenance tests FAILED (run tests/test-brownfield-wp7f-provenance.sh for details)"
run_child_suite "tests/test-brownfield-wp12c-production-exemption.sh" \
  "WP12c: the adopted-in-production exemption for hotfix work below phase 4" \
  "WP12c exemption tests FAILED (run tests/test-brownfield-wp12c-production-exemption.sh for details)"
run_child_suite "tests/test-brownfield-wp9c-session-layer.sh" \
  "WP9c: the Claude Code session layer an adopted project receives" \
  "WP9c session-layer tests FAILED (run tests/test-brownfield-wp9c-session-layer.sh for details)"
run_child_suite "tests/test-bl296-adopt-guardrails.sh" \
  "BL-296 row 33: the Development Guardrails on the adoption path" \
  "BL-296 adoption-Guardrails tests FAILED (run tests/test-bl296-adopt-guardrails.sh for details)"
# BL-311 fixes 1 and 9: adoption offers the Qdrant and Context7 MCP servers the
# session is checked for; every MCP reader honours CLAUDE_CONFIG_DIR. The cases
# and their mutation proofs are two files, one CI leg each (`# BL-311-MCP-SPLIT`).
run_child_suite "tests/test-bl311-adopt-mcp.sh" \
  "BL-311: the MCP servers on the adoption path, and CLAUDE_CONFIG_DIR" \
  "BL-311 adoption-MCP tests FAILED (run tests/test-bl311-adopt-mcp.sh for details)"
run_child_suite "tests/test-bl311-adopt-mcp-mutants.sh" \
  "BL-311: the mutation proofs over the adoption MCP step, killed by those cases" \
  "BL-311 adoption-MCP mutation proofs FAILED (run tests/test-bl311-adopt-mcp-mutants.sh for details)"
run_child_suite "tests/test-bl311-mcp-add-order.sh" \
  "BL-311: every tracked claude mcp add puts the server name before -e" \
  "BL-311 mcp-add order tests FAILED (run tests/test-bl311-mcp-add-order.sh for details)"
# BL-314: concurrent tracker invocations shared one temp name and landed a
# 0-byte ledger, which the MCP session gate then refused on every Write.
run_child_suite "tests/test-bl314-tool-usage-concurrent.sh" \
  "BL-314: concurrent writers never truncate the tool-usage ledger or lose a call row" \
  "BL-314 concurrent ledger tests FAILED (run tests/test-bl314-tool-usage-concurrent.sh for details)"
# BL-358: twelve writers trusted `mkdir`'s exit status as their mutex, and the
# Rust coreutils (uutils 0.10.0) on ubuntu-26.04 reports a lost race as a win.
run_child_suite "tests/test-bl358-lock-primitive.sh" \
  "BL-358: the lock file primitive and the eleven state writers on it lose no update under a uutils-like mkdir" \
  "BL-358 lock primitive tests FAILED (run tests/test-bl358-lock-primitive.sh for details)"
# BL-358: every job names its runner image, ubuntu-26.04, never ubuntu-latest;
# scripts/lint-runner-label.sh holds that, and fails a line that does not by name.
run_child_suite "tests/test-lint-runner-label.sh" \
  "BL-358: every runs-on line in tests.yml and lint.yml names ubuntu-26.04 with its marker; a line that does not fails by file, line and job" \
  "BL-358 lint-runner-label tests FAILED (run tests/test-lint-runner-label.sh for details)"
# BL-337: adoption never stamped the Currency System's `currency` block, so an
# adopted project's session-start freshness check had nothing to check.
run_child_suite "tests/test-bl337-adopt-currency-stamp.sh" \
  "BL-337: adoption stamps the currency block with the A1/A2 render bases recorded as unknown; the freshness check and --plan say so; init.sh's stamp is unchanged" \
  "BL-337 adopt currency stamp tests FAILED (run tests/test-bl337-adopt-currency-stamp.sh for details)"
run_child_suite "tests/test-bl361-adopt-framework-pin.sh" \
  "BL-361/BL-363: adoption pins soloFrameworkCommit as init.sh does, never re-pins; a files{} sha is the same whatever path hashed it, and rows stamped with the escape still read as current" \
  "BL-361 adopt framework pin tests FAILED (run tests/test-bl361-adopt-framework-pin.sh for details)"
run_child_suite "tests/test-bl370-gate-fast-path.sh" \
  "BL-370: the commit gate's fast path allows a token-less Bash call before any classifier, behaves identically to the gate without it over the corpus, and every command-inspecting site carries a predicate token" \
  "BL-370 gate fast path tests FAILED (run tests/test-bl370-gate-fast-path.sh for details)"
# BL-399 (with the -C/-c half of BL-325 and the gh pr new half of BL-326): the
# commit check reads a git command as the shell and git do. Real git, in a
# scratch repository with a local bare origin, is the oracle for each shape.
run_child_suite "tests/test-bl399-git-command-classifier.sh" \
  "BL-399: the commit check finds git's subcommand behind its options and in any letter case, refuses commit -n, push --no-verify and core.hooksPath set for one command, holds gh pr new as it holds gh pr create, and no longer refuses a message that only names the flag" \
  "BL-399 git-command classifier tests FAILED (run tests/test-bl399-git-command-classifier.sh for details)"
# BL-377 (fix bullet 4, option A): a test-debt baseline censused with an older
# test-file classifier keeps test files as untested; the upgrade says so, with
# the re-baseline command, when the classifier it installs differs — never runs it.
run_child_suite "tests/test-bl377-rebaseline-note.sh" \
  "BL-377: upgrade-project.sh prints the re-baseline note with the real framework path when the BL-088 backfill changes tdd-classify.sh and .claude/test-debt.json exists, on --backfill-only and the full path; no note when identical or without a ledger; the ledger is never rewritten" \
  "BL-377 re-baseline note tests FAILED (run tests/test-bl377-rebaseline-note.sh for details)"
# BL-398 (Karl's rulings U1, V1, S1): the BL-088 source-closure loop keeps an
# edited copy as a verified no-clobber dated .bak on --backfill-only and a tier
# change, and stops the upgrade when it cannot; a tier change backs up the BL-046
# helper libs and the BL-320 helpers it replaces before any tier mutation; the doc
# overwrite and the tool-matrix update number a second same-day backup instead of
# replacing the first.
run_child_suite "tests/test-bl398-backup-other-writers.sh" \
  "BL-398: --backfill-only and a tier change back up an edited source-closure script or helper before replacing it, refuse loudly and re-runnably when the backup cannot be written, and the doc overwrite and tool-matrix update keep an earlier same-day backup" \
  "BL-398 backup-other-writers tests FAILED (run tests/test-bl398-backup-other-writers.sh for details)"
# BL-395: --sync-framework repairs a currency.files{} row an earlier sync left
# stale when the disk already holds the framework's copy, so --plan stops
# aborting on it; a real local edit, a file with no row and a dry run are left alone.
run_child_suite "tests/test-bl395-stale-row-repair.sh" \
  "BL-395: --sync-framework rewrites a stale currency.files{} row whose file already holds the framework's copy, through the record writer, and leaves real local edits, unrecorded files, dry runs and block-less projects alone" \
  "BL-395 stale-row-repair tests FAILED (run tests/test-bl395-stale-row-repair.sh for details)"
# BL-284: two verify-install.sh auto-fixers that could never run — has_context()
# was unsatisfiable on an adopted project, and fix_superpowers ran a CLI verb
# that does not exist.
run_child_suite "tests/test-bl284-verify-install-context.sh" \
  "BL-284: an adopted project's recorded context reaches has_context(); fix_superpowers uses a real CLI verb" \
  "BL-284 verify-install context/plugin-verb tests FAILED (run tests/test-bl284-verify-install-context.sh for details)"
# BL-316: the tool matrix's Superpowers command used a CLI verb that does not
# exist, and its Linux gitleaks install was a pipeline verify-install.sh refuses;
# now one BL-284 command, and a pinned, checksum-verified installer.
run_child_suite "tests/test-bl316-installers.sh" \
  "BL-316: Superpowers installs with the BL-284 command everywhere; gitleaks on Linux is pinned and checksum-verified" \
  "BL-316 installer tests FAILED (run tests/test-bl316-installers.sh for details)"
# BL-310 rows 1 and 2: the resolver filed a matrix `manual` value (gitleaks'
# releases URL) in the bucket every reader executes, and the Linux gitleaks
# recipe's consent never said it runs sudo.
run_child_suite "tests/test-bl310-install-buckets-and-consent.sh" \
  "BL-310: a manual value is an instruction, never a command; init and adoption name the sudo before asking" \
  "BL-310 install bucket / consent tests FAILED (run tests/test-bl310-install-buckets-and-consent.sh for details)"
# BL-312: opt-in TL;DR mode — the Stop hook, its wiring beside the bypass
# detector, the CLAUDE.md section, adoption's last question, reconfigure's
# --tldr-mode, an upgrade keeping the key. The -init file runs init.sh itself.
run_child_suite "tests/test-bl312-tldr-mode.sh" \
  "BL-312: TL;DR mode — hook, wiring, CLAUDE.md section, adoption question, reconfigure, upgrade" \
  "BL-312 TL;DR mode tests FAILED (run tests/test-bl312-tldr-mode.sh for details)"
run_child_suite "tests/test-bl312-tldr-mode-init.sh" \
  "BL-312: TL;DR mode through init.sh — --config key, real scaffolds on and off" \
  "BL-312 TL;DR mode init tests FAILED (run tests/test-bl312-tldr-mode-init.sh for details)"
# BL-318 G1: adoption never wrote .claude/test-command, so the commit-time
# project-test check ran a bare pytest in a uv project and let the commit
# through; adoption now writes the scan's command when the operator kept it,
# and the hook's fallback runs pytest through uv/poetry/pdm/pipenv after an
# import probe.
run_child_suite "tests/test-bl318-g1-test-command.sh" \
  "BL-318 G1: adoption writes .claude/test-command; the hook's pytest fallback goes through the project's manager" \
  "BL-318 G1 test-command tests FAILED (run tests/test-bl318-g1-test-command.sh for details)"
# BL-318 G5: nothing compared a project's Development Guardrails with the clone,
# so an adoptee kept 4.3.0 beside a newer clone in silence; check-versions.sh
# now reports it, the session start offers scripts/refresh-guardrails.sh, and
# the human runs it after `!`.
run_child_suite "tests/test-bl318-g5-guardrails-refresh.sh" \
  "BL-318 G5: the session start offers an older project's Guardrails update; scripts/refresh-guardrails.sh applies only that" \
  "BL-318 G5 Guardrails-refresh tests FAILED (run tests/test-bl318-g5-guardrails-refresh.sh for details)"
# BL-320: Development Guardrails 4.4.0 approve a commit only on the user's
# option-id answer to a schema-2 question; Solo wrote schema 1, never registered
# record-approval.sh on a refreshed project, and pulled the shared clone unasked.
run_child_suite "tests/test-bl320-approval-schema2.sh" \
  "BL-320: schema-2 approval questions, the answer by option id, missing Guardrails hooks registered, init asks before it pulls" \
  "BL-320 approval-schema2 tests FAILED (run tests/test-bl320-approval-schema2.sh for details)"
# BL-375 (issue #535): the registration rebuilt each Guardrails entry as
# {type, command}, dropping 4.5.0's fail-closed policy (timeout, onFailure),
# never refreshed an entry already registered, and discarded the generator's
# WARNING and ERROR.
run_child_suite "tests/test-bl375-cdf-hook-policy.sh" \
  "BL-375: Guardrails entries registered whole with their failure policy, registered entries refreshed in place, the generator's stderr kept" \
  "BL-375 cdf-hook-policy tests FAILED (run tests/test-bl375-cdf-hook-policy.sh for details)"
# BL-374: after the 2026-11-11 kernel panic — an unattended harness's `sh` spun
# for 13 h with nothing in this repository watching — this aggregator's children
# and the lint sweep run under the Guardrails' cdf_run_limited (4.6.0) through
# scripts/lib/run-limited-wrap.sh; a kill is KILLED by name, never a plain FAIL.
run_child_suite "tests/test-bl374-run-limited-wiring.sh" \
  "BL-374: children and lints run under the Guardrails' watchdog when the clone is 4.6.0+, an absent clone is said once, a kill is KILLED (limit) by name" \
  "BL-374 run-limited-wiring tests FAILED (run tests/test-bl374-run-limited-wiring.sh for details)"
# BL-318 G2: after an adoptee's assessment resume.sh printed the classic prompt,
# not Phase 0's, because branch 2 required no PRODUCT_MANIFESTO.md; and that
# prompt filled three fields with CLAUDE.md's Context Health Check paragraph.
run_child_suite "tests/test-bl318-g2-resume-adoptee.sh" \
  "BL-318 G2: an adoptee gets its Phase 0 prompt until Phase 0 writes its manifesto; the session-start hook agrees; the classic prompt prints no filler" \
  "BL-318 G2 resume-adoptee tests FAILED (run tests/test-bl318-g2-resume-adoptee.sh for details)"
# BL-318 G3: the framework's CI was said to run "from your next push" (it runs on
# a push to main and on pull requests to main), was named CI beside the
# adoptee's own CI, and installed from requirements.txt in a uv project.
run_child_suite "tests/test-bl318-g3-ci-template.sh" \
  "BL-318 G3: the framework's CI says when it runs, is named Solo Orchestrator checks, and installs a uv project with uv sync --frozen" \
  "BL-318 G3 CI-template tests FAILED (run tests/test-bl318-g3-ci-template.sh for details)"
# BL-318 G6 (and G4's checkable doc claims): the deploy detectors counted the
# word inside Nuitka's --no-deployment-flag; a refusal said "nothing was
# written" after the run had registered MCP servers in the user's Claude Code
# configuration; the finisher called adoptedAtCommit "the commit this project
# was adopted at" when it is the commit adoption started from.
run_child_suite "tests/test-bl318-g4g6.sh" \
  "BL-318 G4/G6: a flag is not a deploy; a refusal names what the run registered outside the project; adoptedAtCommit's words; the doc claims hold" \
  "BL-318 G4/G6 tests FAILED (run tests/test-bl318-g4g6.sh for details)"
# BL-322 S1: the out-of-band detector recorded every commit the user approved
# through the Guardrails as a user-terminal commit, in the tracked audit log,
# which kept the stop hook asking for a commit; adoption wrote no ignore rule
# for Solo's runtime files.
run_child_suite "tests/test-bl322-s1-audit-loop.sh" \
  "BL-322 S1: an approved, matched commit is not out of band (forgeries still are); adoption and init ignore Solo's runtime files" \
  "BL-322 S1 audit-loop tests FAILED (run tests/test-bl322-s1-audit-loop.sh for details)"
# BL-322 S2: adoption replaced the project's CLAUDE.md and its @ imports of
# files still in the tree stopped loading, with no warning; Scout said "yours
# stays"; the archive said "moved" for files it only copied.
run_child_suite "tests/test-bl322-s2-project-rules.sh" \
  "BL-322 S2: a replaced CLAUDE.md's imports keep loading, the rest is named and warned about; the archive and Scout say what adoption does" \
  "BL-322 S2 project-rules tests FAILED (run tests/test-bl322-s2-project-rules.sh for details)"
# BL-322 S3: adoption stopped on the project's own `lib/` ignore rule after
# every question had been answered, and Scout had not predicted it; the stopped
# run had already registered two MCP servers in the operator's user config.
run_child_suite "tests/test-bl322-s3-ignore-preflight.sh" \
  "BL-322 S3: Scout reports the ignore-rule block adoption would meet, from adoption's own check; a stopped adoption runs no claude mcp add and writes nothing outside the project" \
  "BL-322 S3 ignore-preflight tests FAILED (run tests/test-bl322-s3-ignore-preflight.sh for details)"
# BL-322 S4: dogfood run 3's wording — the MCP check's real requirement, the
# lone-commit rule and its -F route, the assessment record's anchor and missing
# keys, the release history — the Guardrails 4.4.1 override, a stale "left
# alone" notice for replaced scripts, and Scout's rows for files adoption only
# copies or composes.
run_child_suite "tests/test-bl322-s4-wording.sh" \
  "BL-322 S4: the session start, the approval guidance, the assessment prompt and the docs say what the checks need; Scout's rows match what adoption does" \
  "BL-322 S4 wording tests FAILED (run tests/test-bl322-s4-wording.sh for details)"
# BL-322 S2 (Karl, 2026-10-07): zsh is installed only on the unit-shard legs
# that run a suite marked NEEDS-ZSH, and the shard script refuses one elsewhere.
run_child_suite "tests/test-bl322-zsh-legs.sh" \
  "BL-322 S2: zsh only on the legs that need it; a NEEDS-ZSH suite cannot land on a leg without it" \
  "BL-322 zsh-legs tests FAILED (run tests/test-bl322-zsh-legs.sh for details)"
# BL-322 S5: the suites that ran verify-install --auto-fix with the runner's
# HOME fetch nothing, and the real-Guardrails cases read one pinned fixture.
run_child_suite "tests/test-bl322-s5-hardening.sh" \
  "BL-322 S5: no network or HOME writes from the verify-install suites; one pinned Guardrails fixture, failing under CI when absent" \
  "BL-322 S5 hardening tests FAILED (run tests/test-bl322-s5-hardening.sh for details)"
# BL-348: --verify-init's project_scaffolded looked for a lockfile at the root
# only and did not know uv.lock; a service directory's lockfile now counts.
run_child_suite "tests/test-bl348-lockfile-depth.sh" \
  "BL-348: project_scaffolded counts a lockfile at the root or two levels below, uv.lock included, never one in a pruned or outside tree" \
  "BL-348 lockfile-depth tests FAILED (run tests/test-bl348-lockfile-depth.sh for details)"
# BL-310 row 4 / BL-351: adoption followed a symlink out of the project and
# overwrote its target, the pre-write rehearsal included; every writer now
# refuses a path that leads outside the project through a symlink.
run_child_suite "tests/test-bl310-adopt-symlink-write.sh" \
  "BL-310 row 4: adoption writes nothing outside the project through a symlink, rehearsal included; links that resolve inside behave as before" \
  "BL-310 adopt-symlink-write tests FAILED (run tests/test-bl310-adopt-symlink-write.sh for details)"
# BL-354: a commit of framework state files only (.claude/*.json plus
# .claude/approvals.jsonl) was classified as source by two checks.
run_child_suite "tests/test-bl354-state-jsonl-exempt.sh" \
  "BL-354: .jsonl state files are exempt like .json in check_commit_ready, and .claude/*.jsonl in accumulation" \
  "BL-354 state-jsonl tests FAILED (run tests/test-bl354-state-jsonl-exempt.sh for details)"
# BL-344: a unit suite that ran upgrade-project.sh with the contributor's HOME
# pulled the contributor's own Guardrails clone; the unit-shard step now plants
# one in the runner's HOME and fails any suite that writes under it.
run_child_suite "tests/test-bl344-home-clone-guard.sh" \
  "BL-344: the unit lane fails a suite that touches the Guardrails clone in HOME; the check plants, checks and replants" \
  "BL-344 home-clone-guard tests FAILED (run tests/test-bl344-home-clone-guard.sh for details)"
# BL-333: --sync-framework never refreshed templates/tool-matrix/, so a floor
# raised upstream never reached an existing project. The cases and their mutation
# proofs are two files, one CI leg each (`# BL-333-MUTANTS-SPLIT`).
run_child_suite "tests/test-bl333-sync-tool-matrix.sh" \
  "BL-333: the sync copies a missing matrix file, replaces one whose bytes equal any version the framework shipped (dated .bak), reports one whose bytes match none and applies it only when declared, and never writes through a link; dry-run writes nothing" \
  "BL-333 sync-tool-matrix tests FAILED (run tests/test-bl333-sync-tool-matrix.sh for details)"
run_child_suite "tests/test-bl333-sync-tool-matrix-mutants.sh" \
  "BL-333: every marked line of the matrix sync is mutation-proven against a framework mirror" \
  "BL-333 sync-tool-matrix mutation proofs FAILED (run tests/test-bl333-sync-tool-matrix-mutants.sh for details)"
# BL-323: init.sh installed the pre-push review gate and then pushed the scaffold
# into it; with no review on record the gate refused, the remote stayed empty,
# and the first attempt's error was discarded. --repair failed the same way.
run_child_suite "tests/test-bl323-scaffold-push.sh" \
  "BL-323: the scaffold push goes through the review gate's attested escape, is recorded, and a later unreviewed push is still refused" \
  "BL-323 scaffold-push tests FAILED (run tests/test-bl323-scaffold-push.sh for details)"
run_child_suite "tests/test-bl323-scaffold-push-init.sh" \
  "BL-323: a real init.sh lands the scaffold on the remote (both host branches) and check-gate.sh --repair pushes" \
  "BL-323 scaffold-push init tests FAILED (run tests/test-bl323-scaffold-push-init.sh for details)"
# BL-265: `label` is a jq keyword, so `def row(label; val)` refused to compile
# and render_intake_file() wrote a Project Context table with no rows.
run_child_suite "tests/test-bl265-jq-reserved-label.sh" \
  "BL-265: the intake appendix's Project Context table renders (no jq reserved word)" \
  "BL-265 jq-reserved-label tests FAILED (run tests/test-bl265-jq-reserved-label.sh for details)"
# BL-266: typing `pause` filed the unfinished section under
# completed_sections, so --resume skipped it permanently.
run_child_suite "tests/test-bl266-paused-section-marked-complete.sh" \
  "BL-266: a paused intake section is not recorded as complete, and the resume point survives section 115" \
  "BL-266 paused-section tests FAILED (run tests/test-bl266-paused-section-marked-complete.sh for details)"
# BL-267: prompt_input had no handling for the wizard's own `?` help key, so
# a bare question mark was returned and saved as the answer.
run_child_suite "tests/test-bl267-bare-question-mark.sh" \
  "BL-267: a bare \`?\` re-asks instead of being saved as the answer, and the notice stays off stdout" \
  "BL-267 bare-question-mark tests FAILED (run tests/test-bl267-bare-question-mark.sh for details)"
# BL-270: a project adopted before BL-268 carries a `mode` outside the mode
# vocabulary, and nothing repaired it. The migration entry lives in
# _run_idempotent_backfill, reached by upgrade-project.sh --backfill-only.
run_child_suite "tests/test-bl270-mode-vocabulary-backfill.sh" \
  "BL-270: the backfill repairs a present-and-invalid manifest mode, and the org rules then run" \
  "BL-270 mode-vocabulary-backfill tests FAILED (run tests/test-bl270-mode-vocabulary-backfill.sh for details)"
# BL-268: adoption wrote the `deployment` vocabulary into the `mode` field, and
# host_verify_protection — which validated nothing — then skipped its org-tier
# rules on an adopted organizational project. Covers both manifest write
# branches and all three host drivers.
run_child_suite "tests/test-bl268-mode-vocabulary.sh" \
  "BL-268: adoption writes mode=org and every host driver refuses the deployment vocabulary" \
  "BL-268 mode-vocabulary tests FAILED (run tests/test-bl268-mode-vocabulary.sh for details)"
run_child_suite "tests/test-bl281-resume-after-115.sh" \
  "BL-281: --resume after a clean Section 11.5 must run Sections 12 and 13" \
  "BL-281 resume-after-115 tests FAILED (run tests/test-bl281-resume-after-115.sh for details)"
run_child_suite "tests/test-upgrade-help-and-projectless.sh" \
  "#419/#426/BL-177: upgrade-project.sh --help wins over every mode and a projectless run writes nothing" \
  "upgrade help/projectless tests FAILED (run tests/test-upgrade-help-and-projectless.sh for details)"
run_child_suite "tests/test-bug010-intake-silent-paths.sh" \
  "BUG-010: the intake wizard refuses an unreadable progress file, stops at end of input, and never completes over a failed render" \
  "BUG-010 intake silent-path tests FAILED (run tests/test-bug010-intake-silent-paths.sh for details)"
# BL-282: once a section was complete no flag could correct a recorded
# answer; --set-answer writes through save_answer, records the amendment,
# refuses unknown keys, and re-renders PROJECT_INTAKE.md.
run_child_suite "tests/test-bl282-set-answer.sh" \
  "BL-282: --set-answer corrects a recorded answer, records the amendment, refuses unknown keys" \
  "BL-282 set-answer tests FAILED (run tests/test-bl282-set-answer.sh for details)"
# BL-301 (#418): adoption records intake rows under keys the wizard never
# asks; --set-answer accepts a key already in answers/, notes it as
# adoption-recorded, and still refuses a key that exists nowhere.
run_child_suite "tests/test-bl301-adoption-recorded-keys.sh" \
  "BL-301: --set-answer accepts adoption-recorded keys, notes them, still refuses unknown keys" \
  "BL-301 adoption-recorded-keys tests FAILED (run tests/test-bl301-adoption-recorded-keys.sh for details)"
# BL-286: the TDD gate's branch axis resolves its base from the project's
# recorded integration branch, so it stops exempting every commit on a
# non-`main` trunk — and an absent key still behaves byte-identically.
run_child_suite "tests/test-bl286-integration-branch.sh" \
  "BL-286: the TDD branch axis must resolve the project's own integration branch" \
  "BL-286 integration-branch tests FAILED (run tests/test-bl286-integration-branch.sh for details)"
# BL-209: install-filesystem-gates.sh wrote and probed a `.git/hooks` literal.
# That is false in a linked worktree (`.git` is a FILE), dies when the hooks
# directory is absent, and is the wrong place entirely when core.hooksPath is
# configured — in every case leaving the BL-030 gate absent or unreachable while
# the install reported success.
run_child_suite "tests/test-bl209-hooksdir-resolution.sh" \
  "BL-209: the hooks directory is resolved through git, not a .git/hooks literal" \
  "BL-209 hooksdir-resolution tests FAILED (run tests/test-bl209-hooksdir-resolution.sh for details)"
run_child_suite "tests/test-bl275-selfapproval-remedy.sh" \
  "BL-275: the self-approval remedy names no non-existent flag and does not advise the failing action" \
  "BL-275 self-approval remedy tests FAILED (run tests/test-bl275-selfapproval-remedy.sh for details)"
run_child_suite "tests/test-bl274-single-authority-attestation.sh" \
  "BL-274: the single-authority attestation is recorded per gate, blocks when refused, and says every time that §XIV item 5 REMAINS UNMET" \
  "BL-274 single-authority attestation tests FAILED (run tests/test-bl274-single-authority-attestation.sh for details)"
run_child_suite "tests/test-bl339-bl334-protection.sh" \
  "BL-339/BL-334: the protection backstop and --verify-init check the integration branch, and accept a review count of 0 only under the single-authority attestation" \
  "BL-339/BL-334 protection tests FAILED (run tests/test-bl339-bl334-protection.sh for details)"
# BL-287: reconfigure-project.sh's CI regeneration had no host awareness — a
# template path missing the per-host directory (so it never resolved, and the
# warn arm ran under an [OK] banner at rc 0) and a hardcoded GitHub
# destination. Cases pin template CONTENT per host, not existence.
run_child_suite "tests/test-bl287-reconfigure-ci-host.sh" \
  "BL-287: reconfigure regenerates CI from the per-host template to the per-host destination" \
  "BL-287 reconfigure-ci-host tests FAILED (run tests/test-bl287-reconfigure-ci-host.sh for details)"
run_child_suite "tests/test-bl288-scout-shallow-history-claim.sh" \
  "BL-288: a shallow clone must not be reported as a full-history secrets scan" \
  "BL-288 shallow-history-claim tests FAILED (run tests/test-bl288-scout-shallow-history-claim.sh for details)"
# BL-313: every GitHub CI template guards its toolchain on the language
# manifest, so a Phase 0/1 project's first pull request is green; the secret
# scan and governance steps stay unconditional.
run_child_suite "tests/test-bl313-ci-before-manifest.sh" \
  "BL-313: generated GitHub CI is green before the manifest exists and unweakened after" \
  "BL-313 ci-before-manifest tests FAILED (run tests/test-bl313-ci-before-manifest.sh for details)"
run_child_suite "tests/test-bl308-gitleaks-vendored-clean.sh" \
  "BL-308: the shipped surface scans clean under the rules a generated project's CI runs, and the scanner is live over it" \
  "BL-308 vendored-clean tests FAILED (run tests/test-bl308-gitleaks-vendored-clean.sh for details)"
run_child_suite "tests/test-bl308-gitleaks-generated-project.sh" \
  "BL-308: a project born from init.sh passes the gitleaks git scan its own ci.yml runs" \
  "BL-308 generated-project tests FAILED (run tests/test-bl308-gitleaks-generated-project.sh for details)"
# BL-278: the pending-approval sentinel is read from the repo the commit
# targets, not only from the session's project directory.
run_child_suite "tests/test-bl278-sentinel-root.sh" \
  "BL-278: a repo's own pending-approval sentinel gates its own commits" \
  "BL-278 sentinel-root tests FAILED (run tests/test-bl278-sentinel-root.sh for details)"
run_child_suite "tests/test-bl280-bug-gate-unmeasured-source.sh" \
  "BL-280: the Phase 2→3 bug gate must not read an unmeasured source as zero bugs" \
  "BL-280 bug-gate tests FAILED (run tests/test-bl280-bug-gate-unmeasured-source.sh for details)"
# BL-277: the bypass detector attributes only authored text (a Stop-event match
# or a Write result) to claude and raises the sentinel for that alone; other
# tool output is recorded under its own actor and blocks nothing, and the
# operator can close a false positive as one.
run_child_suite "tests/test-bl277-detector-authorship.sh" \
  "BL-277: the bypass detector raises the sentinel on authored text only" \
  "BL-277 detector-authorship tests FAILED (run tests/test-bl277-detector-authorship.sh for details)"
# BL-277 residual 5: adoption registers the bypass detector exactly as a new
# project gets it — both arms, composed into the project's own settings.json.
run_child_suite "tests/test-bl277-adopted-detector-on.sh" \
  "BL-277 residual 5: the bypass detector is on in adopted projects" \
  "BL-277 adopted-detector tests FAILED (run tests/test-bl277-adopted-detector-on.sh for details)"

# ----------------------------------------------------------------
# TEST 0g: INTAKE WIZARD + RECONFIGURE FIELD HANDLERS
# ----------------------------------------------------------------
# PR #83: tests/test-intake-wizard-fixes.sh — sweep of wizard-row
# rendering, title round-trip, and resolver-prefill correctness.
# PR #84: tests/test-reconfigure-field-handlers.sh — atomic
# snapshot pattern for reconfigure-project.sh --field handlers.
section "Intake wizard + reconfigure field handlers (PRs #83, #84)"
run_child_suite "tests/test-intake-wizard-fixes.sh" "tests/test-intake-wizard-fixes.sh"
run_child_suite "tests/test-bl202-session-intake-check.sh" "tests/test-bl202-session-intake-check.sh"
# BL-276: four child suites of THIS aggregator ran in ~1s against /dev/null and
# blocked forever when the caller left stdin open — they invoked a stdin-reading
# hook, stub or script inside $( ) with no redirect. CONTRIBUTING.md names this
# aggregator as the way to validate a checkout, so the hang landed on exactly
# the audience it addresses. This suite holds the redirects in place.
run_child_suite "tests/test-bl276-stdin-hang.sh" "tests/test-bl276-stdin-hang.sh"
# BL-202 residual 2: README § Quick Start carried the last hand-maintained
# verbatim copy of the kickoff paste block. It now points at the one generator;
# this suite pins that it stays pointed there, stays honest that resume.sh is
# downstream-only, and keeps documenting the BL-199 bare-name activation that
# tests/test-bl199-quickstart-from-clone.sh executes but never reads.
run_child_suite "tests/test-bl202-readme-kickoff-consolidation.sh" "tests/test-bl202-readme-kickoff-consolidation.sh"
run_child_suite "tests/test-reconfigure-field-handlers.sh" \
  "tests/test-reconfigure-field-handlers.sh"

# ----------------------------------------------------------------
# TEST 0h: CHECK-PHASE-GATE VARIANTS (noninteractive, self-approval)
# ----------------------------------------------------------------
# PR #87: scripts/check-phase-gate.sh must operate in --non-interactive
# mode and must surface a WARN when an STA self-approves their own
# Phase 1→2 gate. Both tests exercise gate-policy enforcement
# orthogonal to the backstop/retroactive paths covered in 0c/0c2.
section "Check-phase-gate noninteractive + self-approval (PR #87)"
run_child_suite "tests/test-check-phase-gate-noninteractive.sh" \
  "tests/test-check-phase-gate-noninteractive.sh"
run_child_suite "tests/test-check-phase-gate-self-approval.sh" \
  "tests/test-check-phase-gate-self-approval.sh"
# code-check-gates-7-followup (cycle-7 PR-#87 verifier major #4):
# scripts/check-phase-gate.sh now uses per-line `git blame` (not
# file-level `git log -1`) to resolve the commit author of the active
# gate's Approver row. Closes the false-negative attack where Alice
# self-approves gate A in C1 and Bob later commits a typo fix to gate
# B in C2 → file-level lookup returned Bob → Alice's self-approval
# silently passed. The blame-walker tests pin the fix.
run_child_suite "tests/test-check-phase-gate-blame-walker.sh" \
  "tests/test-check-phase-gate-blame-walker.sh"

# BL-060 (adversarial cert re-walker-4): scripts/check-phase-gate.sh
# must parse `--gate <name>` and scope the check to the named gate.
# Pre-fix the script had NO argv parsing — scenarios invoking
# `--gate phase_1_to_2` succeeded coincidentally via `current_phase=2`
# in phase-state.json triggering the backstop, not because the flag
# was honored. This suite pins the argv contract:
#   - --gate <name> forces the gate's checks to fire regardless of
#     current_phase, and caps at that gate (higher gates skip).
#   - Unknown gate / unknown flag / --gate given twice → exit 2 with
#     a clear stderr diagnostic.
#   - --gate with no phase-state.json fixture → exit 1 + error (never
#     silently exits 0 the way the pre-fix no-argv path did).
#   - --help / -h → exit 0 + usage text mentioning `--gate`.
run_child_suite "tests/test-check-phase-gate-argv-parser.sh" \
  "tests/test-check-phase-gate-argv-parser.sh"

# BL-071: scripts/check-phase-gate.sh must WRITE today's date into
# phase-state.json::gates.<gate> (plus a sibling gates.<gate>_by actor)
# when a gate passes on real APPROVAL_LOG.md evidence — atomically
# (mkdir-lock + tmp + rename, PR #97 lineage), idempotently (a valid
# first-pass date is preserved, never overwritten), and never clearing a
# populated date on a subsequent FAIL. The write is mutation-proof: the
# suite strips the marked `# BL-071-WRITE` finalize line from a copy and
# asserts the date is no longer recorded (proving the line is
# load-bearing). Sibling init.sh seed fix (all 4 gate keys) is pinned by
# test-init-seeds-four-gate-keys.sh below.
run_child_suite "tests/test-check-phase-gate-date-writeback.sh" \
  "tests/test-check-phase-gate-date-writeback.sh"
# BL-071 (rolled-in minor): init.sh's phase-state.json seed must emit all
# four gate keys — pre-fix it missed phase_2_to_3. Bootstraps a real
# init.sh project and asserts gates.{phase_0_to_1,phase_1_to_2,
# phase_2_to_3,phase_3_to_4} are all present as null.
run_child_suite "tests/test-init-seeds-four-gate-keys.sh" "tests/test-init-seeds-four-gate-keys.sh"
# BL-070: scripts/run-phase3-validation.sh (Phase 3 validation-scan driver) +
# the attest-on-skip Phase 3→4 gate in scripts/check-phase-gate.sh. The docs
# imply Phase 3 auto-runs Snyk/license/full-tree-Semgrep/ZAP/threat-model; a
# grep of scripts/ found ZERO invocations. This SKELETON builds the driver +
# gate first (Karl-approved Option C): every scanner SKIP-able, any SKIP needs
# an attestation (reason + sign-off) in phase-state.json::phase3.attestations,
# and the gate refuses Phase 3→4 on any un-attested SKIP or FAIL. The
# enforcement is mutation-proof: the suite strips the marked
# `# BL-070-GATE-CHECK` lines from a copy of the gate and asserts the phase-3
# FAIL disappears (proving the lines are load-bearing).
run_child_suite "tests/test-phase3-validation-gate.sh" "tests/test-phase3-validation-gate.sh"

# BL-088: scaffold source-closure. init.sh must ship every sibling script that a
# shipped gate sources/execs via "$SCRIPT_DIR/..." (tdd-classify.sh silently
# no-op'd the TDD hard block; run-phase3-validation.sh's pass-path was
# unreachable). test-scaffold-source-closure.sh is the static class killer (RED
# if any shipped script sources an unshipped sibling); test-scaffold-tdd-block-
# real.sh is the init.sh-driven fidelity proof (a real Sponsored-POC scaffold
# blocks a test-less feat: commit) + the upgrade/verify backfill for existing
# projects.
run_child_suite "tests/test-scaffold-source-closure.sh" "tests/test-scaffold-source-closure.sh"
run_child_suite "tests/test-scaffold-tdd-block-real.sh" "tests/test-scaffold-tdd-block-real.sh"

# BL-109 S1 (Currency System, Layer 0 — Inventory). test-currency-manifest.sh is
# the lib-level unit test (schema, class assignment, hook enum, sha/mode capture,
# render-base capture, reader/writer round-trip, dual-source ban) — it never runs
# init.sh, so it is ALSO in the tests.yml unit fast lane. test-currency-birth-
# stamp.sh is the BL-088-precedent aggregator: it runs the REAL init.sh three
# times (typescript/rust/other) to prove the currency block stamps at birth with
# shas that recompute end-to-end and the three-state hook enum. That aggregator
# is SUITE_SKIP_AGGREGATORS-gated (three scaffolds is heavy) and is NEVER in the
# unit list (it executes init.sh).
run_child_suite "tests/test-currency-manifest.sh" "tests/test-currency-manifest.sh"
if [ "${SUITE_SKIP_AGGREGATORS:-0}" = "1" ]; then
  section "BL-109 currency birth-stamp fidelity — SKIPPED (SUITE_SKIP_AGGREGATORS=1; three real init.sh scaffolds, runs standalone / full-suite)"
else
run_child_suite "tests/test-currency-birth-stamp.sh" "tests/test-currency-birth-stamp.sh"
fi

# BL-109 S2 (Currency System, Layer 1 — Detection). test-freshness-check.sh is
# the lib-level unit test (every drift class → tier, pin/path skip contracts,
# torn cache, snooze hold/expiry + future clamp, machine-block JSON, fail-open
# exit-0) — it never runs init.sh, so it is ALSO in the tests.yml unit fast lane.
# test-freshness-birth.sh is the BL-088-precedent aggregator: it runs the REAL
# init.sh to prove day-zero silence, hook injection, downstream ship-set, seeded
# drift in the right tier, and the whole-tree I7 fingerprint. That aggregator is
# SUITE_SKIP_AGGREGATORS-gated (a real init.sh scaffold is heavy) and is NEVER in
# the unit list (it executes init.sh).
run_child_suite "tests/test-freshness-check.sh" "tests/test-freshness-check.sh"
if [ "${SUITE_SKIP_AGGREGATORS:-0}" = "1" ]; then
  section "BL-109 freshness birth fidelity — SKIPPED (SUITE_SKIP_AGGREGATORS=1; a real init.sh scaffold, runs standalone / full-suite)"
else
run_child_suite "tests/test-freshness-birth.sh" "tests/test-freshness-birth.sh"
fi

# BL-112 commit-time enforcement fidelity — the same BL-088 precedent, applied to
# the two commit gates that shipped HOLLOW into every generated project: the
# pre-commit SAST arm (semgrep with no --error => detected, printed, committed) and
# the BL-030 strict framework gate (unreachable below an unconditional `exit
# $FAILED`, and its verdict discarded by an `if ! cmd; then EXIT=$?` capture). It
# runs the REAL init.sh and REAL `git commit`s — the class of test that would have
# caught all three. AGGREGATOR-ONLY: SUITE_SKIP_AGGREGATORS-gated here and NEVER in
# the tests.yml unit list; lint-tests-registered.sh counts this reference.
if [ "${SUITE_SKIP_AGGREGATORS:-0}" = "1" ]; then
  section "BL-112 commit-enforcement fidelity — SKIPPED (SUITE_SKIP_AGGREGATORS=1; a real init.sh scaffold + real commits, runs standalone / full-suite)"
else
run_child_suite "tests/test-bl112-commit-enforcement.sh" "tests/test-bl112-commit-enforcement.sh"
fi

# BL-118 (Dogfood-2 F-DF2-007, Critical): the SAST gate must SEE browser DOM XSS.
# Pins the DOM-sink ruleset (r/javascript.browser.security.insecure-document-method)
# into every emitter of the semgrep invocation — the hook-templates lib (the hook's
# single source of truth), all 20 generated CI pipelines, and verify-install.sh's
# fix_precommit_hook (which used to re-inline a pre-BL-112 blind hook on repair).
# Live cases drive a REAL `git commit` of `pane.innerHTML = userText` through the
# lib-emitted hook (LOUD SKIP without semgrep). Emits the hook via the lib directly
# — no scaffold run — so it is ALSO in the tests.yml unit fast lane.
run_child_suite "tests/test-bl118-sast-dom-xss.sh" "tests/test-bl118-sast-dom-xss.sh"

# BL-131 + BL-132 (BL-118 adversarial verification residue): the emitted SAST arm
# must scan STAGED index content (not worktree bytes) and the shipped custom ruleset
# must catch the four DOM sinks no public registry rule covers. Both emit the hook
# via the lib directly (no scaffold run) — ALSO in the tests.yml unit fast lane.
run_child_suite "tests/test-bl132-sast-index-scan.sh" "tests/test-bl132-sast-index-scan.sh"
run_child_suite "tests/test-bl131-domsink-rules.sh" "tests/test-bl131-domsink-rules.sh"
run_child_suite "tests/test-bl200-syntax-detector.sh" "tests/test-bl200-syntax-detector.sh"
run_child_suite "tests/test-bl200-syntax-canary.sh" "tests/test-bl200-syntax-canary.sh"

# BL-119 (Dogfood-2 F-DF2-006, High) + BL-087 fold-in: the strict terminal gate
# must not classify a commit by the PREVIOUS commit's message (stale
# .git/COMMIT_EDITMSG at pre-commit bricked the repo after any landed feat:
# commit), and the commit-msg surface must pass GRACEFULLY inside the framework
# repo itself instead of hard-refusing via guard_not_in_framework. Drives a REAL
# `git commit` through the REAL framework-gate chain installed by
# install-filesystem-gates.sh — no scaffold run, so ALSO in the unit fast lane.
run_child_suite "tests/test-bl119-stale-editmsg.sh" "tests/test-bl119-stale-editmsg.sh"

# BL-105 (Med, walk-confirmed worse than filed): Phase 4 gets a real gate —
# --start-phase4 consults the 3→4 gate; a never-started Phase-4 checklist
# blocks at phase>=4; the rollback/monitoring/go-live artifact arms demand
# substantive evidence (an empty file, the word 'monitoring', and bare
# RELEASE_NOTES existence all used to pass); approval-log templates gain the
# UAT sign-off + personal attorney/pen-test sections; the guide's artifact
# map and the undocumented handoff_tested step are fixed; the Competency
# Matrix is WARN-first visible. Double-fence mutation in-suite. Both lanes.
run_child_suite "tests/test-bl105-phase4-wave.sh" "tests/test-bl105-phase4-wave.sh"

# WALK 2026-08-02 phase-lifecycle findings (ISSUE-004/005/007/012/013/015).
# THE DEADLOCK (ISSUE-015): the generated CLAUDE.md told the operator to set
# current_phase by hand at every gate; at 4 the BL-105 arm FAILs because the
# Phase-4 checklist was never started, and --start-phase4 consults that gate
# before running — the only command that clears BL-105 refuses while BL-105
# fails. start_phase4 now SATISFIES the arm (initializes the checklist before
# the consult) and rolls back if the gate fails for any real reason. Also:
# build-loop steps refuse a null feature; phase2_init --status counts only
# template steps (the 9/7 numerator also hid the Remaining: list); reconfigure
# audit rows route into ## Approval History at the section's own column count;
# the legal_review refusal and the guide name the zero-collection privacy
# policy. No scaffolder invocation -> ALSO in the unit lane.
run_child_suite "tests/test-walk-phase-lifecycle.sh" "tests/test-walk-phase-lifecycle.sh"

# BL-107 (High): every language gets the TDD/BL-006 commit-msg gate. Hermetic
# half: the # BL-107-RUST-INLINE-TESTS content probe (inline #[cfg(test)]
# additions count as tests — without it universal install would false-block
# idiomatic Rust TDD), the `other`-language generic-convention heuristic, and
# the Currency hook-state predicate (present for every language). The INSTALL
# half is proven by test-scaffold-tdd-block-real.sh's rust/other scaffold
# cases (aggregator lane). No init.sh here -> ALSO in the unit lane.
run_child_suite "tests/test-bl107-tdd-all-languages.sh" "tests/test-bl107-tdd-all-languages.sh"

# BL-121 (Dogfood-2 F-DF2-011, High): the MVP-Cutline counter must count the
# same 3 items on BSD and GNU text tools. The old GNU-only sed alternation made
# the range run to EOF on macOS (68 vs 3) and hard-blocked the production 3→4
# gate via the exit-2 WARN arm. Extracts and evaluates the LIVE assignment from
# test-gate.sh against a trap-structured fixture manifesto. The cross-platform
# tripwire for the class is lint-counter-antipattern's sed-alternation rule.
run_child_suite "tests/test-bl121-cutline-bsd-sed.sh" "tests/test-bl121-cutline-bsd-sed.sh"

# BL-108/BL-117 (the BL-088 class, artifact form): a shipped instruction must
# never point at an unshipped dependency. Mechanical closures: every template
# a shipped script's non-comment text or the guide names must be in init.sh's
# cp set (5 gate-demanded templates were unshipped, incl. one named by a
# gate's own error message); every scripts/*.sh the guide names must ship
# (check-maintenance + 3 lints). Plus the production_build smoke-evidence arm
# (F19: a "built" release that did not boot). Fence mutation in-suite.
run_child_suite "tests/test-bl108-bl117-ship-closure.sh" "tests/test-bl108-bl117-ship-closure.sh"

# BL-114/BL-115/BL-127 (the E1a gate-integrity trio): the 0→1 gate's WARN
# survives errexit and the intermediates check truly blocks; --start-phase1
# consults the gate and is documented; approval evidence requires the Date
# CELL (not any date in a proximity window); the attorney gate needs a dated
# row (not the template's own header) and legal review is required-when-PII;
# UAT results_received demands submissions or an explicit RECORDED solo-mode
# attestation. No init.sh -> both lanes.
run_child_suite "tests/test-bl114-bl115-bl127-gate-integrity.sh" \
  "tests/test-bl114-bl115-bl127-gate-integrity.sh"

# BL-116 (Med): the MANDATORY push gate keys on recorded facts, not host brand
# — first-class hosts are exempt only when remote_repo_created+pushed_initial
# are on record ("provably pushed at init", on disk); --no-remote-creation
# scaffolds now gate. Fence-excision mutant proves the scope change
# load-bearing. No init.sh -> both lanes.
run_child_suite "tests/test-bl116-push-gate-scope.sh" "tests/test-bl116-push-gate-scope.sh"

# BL-123/BL-111/BL-126 (High/High/Med): the branch-protection attestation is
# recordable post-hoc (check-gate.sh --repair --branch-protection-attested /
# SOLO_BP_ATTESTED=1, host-keyed reason, explicit-only) and honored by ALL
# THREE consumers — verify_init consults it before any host API probe. In-test
# fence-excision mutants prove both arms load-bearing. No init.sh -> both lanes.
run_child_suite "tests/test-bl123-bp-attestation-recovery.sh" \
  "tests/test-bl123-bp-attestation-recovery.sh"

# BL-157 (Dogfood-4 F-DF4-003, Low): check-gate.sh --repair must RECONCILE the
# remote-setup markers (remote_repo_created/pushed_initial) from a GENUINELY
# present remote in its preflight, so a single --repair --branch-protection-
# attested recovers a --no-remote-creation + hand-wired-origin project WITHOUT
# weakening the BL-123 refusal for truly remote-less ones. Hermetic local-bare
# remote; two mutation cases (fence-excision + unconditional-detection). No
# init.sh -> ALSO in the tests.yml unit lane.
run_child_suite "tests/test-bl157-remote-marker-record.sh" \
  "tests/test-bl157-remote-marker-record.sh"

# BL-124 (Dogfood-2 F-DF2-014, High — the central-question hole): the Phase 3→4
# gate must FAIL while PRODUCT_MANIFESTO.md carries the PENDING promotion
# marker upgrade-project.sh writes on track upgrade. Wire-pins the writer's and
# the reader's literals to one constant; bl104-style copy-mutant proves the arm
# load-bearing. No init.sh -> ALSO in the tests.yml unit lane.
run_child_suite "tests/test-bl124-pending-ratchet.sh" "tests/test-bl124-pending-ratchet.sh"

# BL-130 (Dogfood-2 F-DF2-013, Low): --attest must REFUSE a scanner whose last
# REAL verdict is FAIL — attestations cover scans that could not run, never
# scans that ran and failed ([OK]-recorded a FAIL-masking row the driver would
# then refuse to honor). In-suite fence-excision mutant. No init.sh -> both
# lanes.
run_child_suite "tests/test-bl130-attest-fail-guard.sh" "tests/test-bl130-attest-fail-guard.sh"

# BL-096 (ergonomics F6/F9/F10): cold-start hardening — the CDF preflight
# names the exact clone line at suite ENTRY (warn-and-continue; CI runs
# CDF-less), pre-commit-gate.sh --help tells the truth about --tdd-only
# running BOTH message gates (+ the --commit-msg-gates honest-name alias,
# behavior-pinned), and install-contributor-hooks.sh is CONTRIBUTING's
# manual cp as one idempotent command. No init.sh -> both lanes.
run_child_suite "tests/test-bl096-cold-start.sh" "tests/test-bl096-cold-start.sh"

# BL-095 (ergonomics F4): ONE parsing surface for deployment/poc_mode
# (# BL-095-STATE-READERS in lib/helpers-core.sh) — unit contract (null/
# absent/missing-file/default/no-jq fallback), source-closure over the four
# migrated files, and a fence-excision mutant that must CRASH check-phase-
# gate (routing proof). Conforming-inline siblings (pre-commit-gate,
# run-phase3-validation) documented at the fence. No init.sh -> both lanes.
run_child_suite "tests/test-bl095-state-readers.sh" "tests/test-bl095-state-readers.sh"

# BL-106 (Karl's 2026-07-18 machine-checkable decision): the platform
# go-live checklist is PARSED — the shipped module's H3 /Go-Live/ `- [ ]`
# items must be ticked in a dated docs/test-results/*go-live-checklist*
# artifact at go_live_verified; standalone platforms exempt with a note.
# In-suite fence-excision mutant. No init.sh -> both lanes (the init-side
# generator has its real-init case in test-scaffold-tdd-block-real.sh).
run_child_suite "tests/test-bl106-golive-checklist.sh" "tests/test-bl106-golive-checklist.sh"

# BL-137 (Dogfood-3 F-DF3-002, High): the phase-gate "Tools needed" arm is
# CI-scoped — on a runner ($CI set) the missing-tools list prints with a
# note and does NOT block (the generated CI governance job was structurally
# unpassable); locally the block is unchanged, keyed strictly on $CI. Mini
# tool-matrix fixture; in-suite fence-excision mutant. No init.sh -> both
# lanes.
run_child_suite "tests/test-bl137-ci-tools-scope.sh" "tests/test-bl137-ci-tools-scope.sh"

# Walk 2026-08-02 ISSUE-006 (Major): BL-137's twin one arm down — the Phase
# 1→2 PROTECTION backstop. Branch protection is an authenticated API read; a
# runner holds no credential for it (Actions exports no token, and the
# built-in GITHUB_TOKEN cannot read protection at all), so the generated
# governance job could never pass on the framework's own default happy path.
# Credential-less CI now WARNs ("could NOT run", never "verified") without
# incrementing issues; local, token-bearing CI, and host=other all still
# BLOCK. Real github driver + `gh` stub; three in-suite mutants (drop the $CI
# key / blind the token probe / pre-fix repro). No init.sh -> both lanes.
run_child_suite "tests/test-walk006-ci-protection-scope.sh" "tests/test-walk006-ci-protection-scope.sh"

# BL-125 (Dogfood-2 F-DF2-009): the emitted pre-commit hook RUNS the
# project's test command — RED tests block the commit ([BLOCKED]), green
# tests land with a receipt, not-runnable (unconfigured / exit 127) is a
# LOUD never-silent skip, docs-only commits take the fast lane, and the
# npm scaffold placeholder is not detected as a suite. Hook emitted
# straight from hook-templates.sh + real git commits; in-suite emitter
# fence-excision mutant. No init.sh -> both lanes.
run_child_suite "tests/test-bl125-commit-test-exec.sh" "tests/test-bl125-commit-test-exec.sh"

# BL-163 (Dogfood-4 F-DF4-009): a commit REFUSED by any blocking arm of the
# emitted pre-commit hook (gitleaks / semgrep / bl125_tests) appends a
# terminal_commit_blocked row to .claude/bypass-audit.json — best-effort, never
# weakening the block. Hook emitted straight from hook-templates.sh + real git
# commits, fake scanners, in-suite fence-excision mutant. No init.sh -> both lanes.
run_child_suite "tests/test-bl163-blocked-ledger.sh" "tests/test-bl163-blocked-ledger.sh"

# BL-171 (BL-163 verifier residual): a commit REFUSED by a MESSAGE-scoped
# commit-msg gate (BL-072 TDD-ordering block -> commitmsg_tdd; BL-006 Build-Loop
# block -> commitmsg_buildloop) appends a terminal_commit_blocked row via the
# SHARED soif_ledger_blocked helper — best-effort, subshell-confined, never
# weakening the refusal. --emit-blocked-gate carries the gate identity; the
# refusal lives OUTSIDE the excisable # BL-171-COMMITMSG-LEDGER fence. Real git
# commits through the emitted commit-msg hook. No init.sh -> both lanes.
run_child_suite "tests/test-bl171-commitmsg-ledger.sh" "tests/test-bl171-commitmsg-ledger.sh"

# BL-172: resume-sentinel parity — the BL-072 TDD-ordering commit-msg HARD BLOCK
# (tdd_terminal_enforce) and its PreToolUse WARN sibling (tdd_warn_check) skip on
# all three derivative sentinels (MERGE_HEAD / CHERRY_PICK_HEAD / REVERT_HEAD),
# so a resumed cherry-pick/revert of impl-only content is no longer refused/
# warned; a NORMAL impl-only commit still refuses/warns (anti-blunting), pinned
# by a marker-excision mutation. Direct hermetic fixtures, no init.sh -> both lanes.
run_child_suite "tests/test-bl172-resume-sentinels.sh" "tests/test-bl172-resume-sentinels.sh"

# BL-176: the same gates inside a LINKED GIT WORKTREE, where `.git` is a gitdir
# POINTER FILE. Every literal `.git/<NAME>` path was blind there — the three
# sentinel skips silently stopped firing (over-strict) AND the COMMIT_EDITMSG
# read returned "", which silently disabled BOTH message-scoped commit-msg gates
# (a real gate loss, the OPEN direction BL-176's own text does not name). All
# five skip sites now route through one `_derivative_resume_in_progress` helper
# over `git rev-parse --git-path`; bl006_check + lints_check gained
# CHERRY_PICK_HEAD/REVERT_HEAD by that consolidation. Real `git worktree add`
# fixtures, per-site mutation proofs. No init.sh -> both lanes.
run_child_suite "tests/test-bl176-worktree-sentinels.sh" "tests/test-bl176-worktree-sentinels.sh"

# BL-161 (Dogfood-4 F-DF4-007): the tracked bypass-audit ledger records ONLY
# real events — a CLEAN terminal commit writes NO routine terminal_commit_passed
# row (the tracked ledger is byte-identical; a non-tracked .claude/last-gate-pass.txt
# receipt proves the gate reached its PASS terminal), while BLOCKED rows (framework-gate
# BL-030 + emitted BL-163/BL-171 paths) and genuine bypass / enforcement-level /
# out-of-band events STILL record. Gates installed directly via
# install-filesystem-gates.sh + real git commits. No init.sh -> both lanes.
run_child_suite "tests/test-bl161-ledger-real-events-only.sh" \
  "tests/test-bl161-ledger-real-events-only.sh"

# BL-141 (Dogfood-3 wave verifier B1/B2): verify-install detects + repairs
# the commit-msg TDD gate hook (the BL-139 backstop — post-flip it is the
# ONLY terminal-path feat gate), composing with user hooks and idempotent;
# a non-interactive sync that declines the install WARNs instead of leaving
# the strict-tier backstop silently absent. Dual fence-excision mutants.
# No init.sh -> both lanes.
run_child_suite "tests/test-bl141-commitmsg-repair.sh" "tests/test-bl141-commitmsg-repair.sh"

# BL-145 (Dogfood-3 SHOULD-fix wave, consolidated verifier S3): verify-install's
# hook repairs must not write THROUGH a symlinked hook on the no-consent
# --auto-fix surface (the verifier's repro mutated a dotfiles-managed target),
# and its hook checks must not be blind to core.hooksPath (a green PASS for a
# hook git never runs, plus an inert "repair"). Symlink -> refuse loudly naming
# the target; core.hooksPath -> checks HONOR it, repairs refuse. Dual
# fence-excision mutants. No init.sh -> both lanes.
run_child_suite "tests/test-bl145-hook-symlink-hookspath.sh" \
  "tests/test-bl145-hook-symlink-hookspath.sh"

# BL-143 (Dogfood-3 wave verifier C3): the anti-self-approval control no
# longer silently skips when the Approver row lies past the -A 20 capped
# pre-extraction — the name is recovered from the blame walker's own
# UNCAPPED section scan, so the control RUNS (blame and all). The truly-
# absent-row boundary is pinned unchanged. In-suite fence-excision mutant
# restores the silent skip exactly. No init.sh -> both lanes.
run_child_suite "tests/test-bl143-pastcap-selfapproval.sh" \
  "tests/test-bl143-pastcap-selfapproval.sh"

# BL-144 (Dogfood-3 SHOULD-fix wave verifier S1+S2): the two shapes the
# self-approval scan stayed FULLY SILENT for after BL-143 — a malformed
# `### ` header COMBINED with a past-cap Approver row (the recovery computed
# NO_SECTION and discarded it, while the walker's loud refusal was
# unreachable), and a recovered `[Name]`/blank Approver cell (recognized,
# then dropped). Both now WARN-and-BLOCK. Fixtures are the SHIPPED org
# approval-log template filled per its own append-design instructions, built
# so the defect is the project's ONLY inconsistency — the oracle is rc 0→1
# plus the rendered `issues` count, never the label. BL-143's no-Approver-row
# boundary pinned. Per-arm fence-excision mutants. No init.sh -> both lanes.
run_child_suite "tests/test-bl144-selfapproval-silent-arms.sh" \
  "tests/test-bl144-selfapproval-silent-arms.sh"

# BL-147 + BL-151 (PR-sweep WP-1): the ONE shared content-pin suite over
# templates/pipelines/**. The emitted CI approval-log integrity steps are now
# real — fetch-depth 0 + explicit base (github.base_ref) + loud-fail, no
# 2>/dev/null silencer, stamped byte-identical into all 10 github langs (7 had
# no steps at all) + the gitlab twins — and gitleaks runs via the license-free
# CLI, not the org-license-trapped action. Template lists derived mechanically
# with a count floor. Content-pin, hermetic. No init.sh -> both lanes.
run_child_suite "tests/test-bl147-ci-template-integrity.sh" \
  "tests/test-bl147-ci-template-integrity.sh"

# F-015 (Karl, 2026-08-09 — "Harden it"): the detector-of-the-detector for the
# bl147 Cw6-strict tamper-pin, which BUG-009's confirm review (R-C1) proved was
# a blacklist that `|| exit 0` walked straight through. The pin is now an
# ALLOWLIST at three levels — the phase-gate step (body, keys, if:), the JOB
# that holds it, and the workflow's on: trigger. This suite drives the REAL
# bl147 suite against tampered mirrors of the REAL templates and proves SEVEN
# unenumerated step-level swallow shapes go red, plus review R-F015-1's three
# level-up cases (job `if: false`, job `if: ${{ …always-false }}`, `on:` gutted
# to workflow_dispatch — each of which passed all 82 checks at rc=0 before the
# pins existed); that the ten shipped templates stay green; that an inert
# comment is still tolerated; and — dual direction, four times — that a neutered
# verdict lets the tamper through. No init.sh -> both lanes.
run_child_suite "tests/test-f015-tamper-pin-allowlist.sh" \
  "tests/test-f015-tamper-pin-allowlist.sh"

# BL-139 (Dogfood-3 F-DF3-004): a subject-less --check-commit-ready no
# longer presumes feat — framework-gate's pre-commit call cannot know the
# subject (BL-119 doctrine), and the commit-msg surface owns the feat rule
# with the CURRENT subject (backstop proven end-to-end in-suite with the
# real hook chain). In-suite fence-excision mutant restores the presumed-
# feat default exactly. No init.sh -> both lanes.
run_child_suite "tests/test-bl139-subjectless-default.sh" "tests/test-bl139-subjectless-default.sh"

# BL-155 (Dogfood-4 S0 F1): the phase2-init-verified block fires AFTER the
# docs/dep-manifest exemption — the docs/state-only Phase 1→2 transition
# commit ("Commit both files together") lands with init unverified, while
# any non-exempt commit still requires phase2_init.verified=true. Fence-
# excision mutant proven RED on the enforcement pins. No init.sh -> both
# lanes.
run_child_suite "tests/test-bl155-phase2-init-transition-commit.sh" \
  "tests/test-bl155-phase2-init-transition-commit.sh"

# BL-168 (Dogfood-4 S4 → WP-2 investigation): _p3_tm_has_table's two-stage
# grep pipeline raced SIGPIPE-under-pipefail — a present §4 table read as
# absent on tables larger than one grep stdout buffer (~11% of live CI
# attempts). Single-grep fix pinned on the shipped bytes; revert-mutation
# reproduces rc=141 deterministically. No init.sh -> both lanes.
run_child_suite "tests/test-bl168-tm-table-sigpipe.sh" "tests/test-bl168-tm-table-sigpipe.sh"

# BL-165 (Dogfood-4 S3 F-DF4-011/012): the zap-dast arm's hardened-serve
# harness. When a project declares its production header set in
# .claude/dast-headers.json, the arm applies those headers to the responses ZAP
# judges (Replacer --hook in the /zap/wrk bind), records the config as evidence,
# and judges THAT with the unchanged BL-122 riskcode>=2 filter; no declaration
# keeps the raw-preview FAIL semantics byte-for-byte. No init.sh -> both lanes.
run_child_suite "tests/test-bl165-dast-hardened-serve.sh" "tests/test-bl165-dast-hardened-serve.sh"

# BL-169 (Dogfood-4 S4): the scaffold gitignore's unanchored `test-results/`
# hid docs/test-results/ (the Phase-3 evidence the 3→4 gate requires) from
# every fresh CI checkout. Root-anchored + transient phase3/ workdir ignored;
# behavioral check-ignore pin. No init.sh -> both lanes.
run_child_suite "tests/test-bl169-gitignore-anchor.sh" "tests/test-bl169-gitignore-anchor.sh"

# BL-089+BL-091 (Pantheon feedback, Karl-approved 2026-07-20): the doc
# foundations ship at birth — doc map (authority order + conventions),
# PRE-SEEDED identifier registry, archive-with-stubs README — and the
# builders-guide carries the seven documentation rules incl. the REAL
# standing TM-001 threat row in the Bible template (scanner-neutral by
# id-set count). Text-derived (no init.sh) -> both lanes; the real-init
# companion case lives in test-scaffold-tdd-block-real.sh.
run_child_suite "tests/test-bl089-doc-foundations.sh" "tests/test-bl089-doc-foundations.sh"

# BL-120 (Dogfood-2 F-DF2-008): the security_audit step READS the audit's
# verdict — the shipped template's own Summary grammar, fail-closed (a
# DO-NOT-SHIP audit, an explicit No, the unfilled Yes / No placeholder,
# recorded Open findings, or NO parseable verdict all block; the newest
# matching file governs). In-suite fence-excision mutant restores
# existence-only exactly. No init.sh -> both lanes.
run_child_suite "tests/test-bl120-audit-verdict.sh" "tests/test-bl120-audit-verdict.sh"

# BL-162 (Dogfood-4 S2 F-DF4-008): the BL-120 verdict arm globbed audit files
# by both *slug* and *name*; when slug==name (an already-slug-shaped feature)
# the same artifact matched twice and its OPEN-finding warning printed twice.
# Dedupe by path (# BL-162-AUDIT-DEDUP) — print-count only, the BLOCK is
# unchanged. In-suite mutation reverts the dedup → double-print returns.
# No init.sh -> both lanes.
run_child_suite "tests/test-bl162-audit-dedup.sh" "tests/test-bl162-audit-dedup.sh"

# BL-167 (Dogfood-4 S3 F-DF4-014): the BL-072 TDD-ordering classifier counted
# .claude/* framework state files (phase-state.json, …) as impl files lacking
# a test. _bl072_is_impl_file now excludes .claude/ (# BL-167-CLAUDE-EXCLUDE),
# scoped to .claude/ only (real src/lib/app stays impl). In-suite mutation
# excises the arm → .claude state relists as impl. No init.sh -> both lanes.
run_child_suite "tests/test-bl167-claude-classifier.sh" "tests/test-bl167-claude-classifier.sh"

# BL-138 (Dogfood-3 F-DF3-001): validate_approval_fields no longer
# self-collides with the template — H2-anchored section-bounded window
# (table rows can neither anchor nor extend the scan) + template-literal
# placeholder predicate ([SIMULATED] and date-format prose are not
# placeholders). Twin-fixture rc-parity isolation; in-suite fence-excision
# mutant on a shape only the detector rejects. No init.sh -> both lanes.
run_child_suite "tests/test-bl138-approval-window.sh" "tests/test-bl138-approval-window.sh"

# BL-170 (Dogfood-4 F-DF4-017): the APPROVAL_LOG templates must not ship empty
# fill-in-place gate tables (filling them modifies committed lines, which the
# emitted append-only CI guard rejects). Pins: zero empty-value rows + append
# marker per gate section; behavioural consumer cases drive check-phase-gate.sh
# (auto-record / BL-138 / BL-143 / Phase 3->4 dual-approval) against APPENDED
# tables; mutation proofs make the pins load-bearing. No init.sh -> both lanes.
run_child_suite "tests/test-bl170-approval-append-design.sh" \
  "tests/test-bl170-approval-append-design.sh"

# BL-166 + BL-158 (Dogfood-4 S3, residuals wave): check-phase-gate.sh --gate
# <name> must scope its exit/count to the NAMED gate (Phase 3->4 readiness must
# not dominate --gate phase_2_to_3) and must label the FORCED phase distinctly
# ("as-if phase N; recorded current_phase: M"), not as "Current phase". Cases:
# (a) clean-2->3/no-3->4 -> exit 0, (b) real 2->3 failure -> still exit 1,
# (c) header label under --gate phase_0_to_1, (d) bare run byte-unchanged,
# (e) in-suite fence-excision mutant. No init.sh -> both lanes.
run_child_suite "tests/test-bl166-gate-scope.sh" "tests/test-bl166-gate-scope.sh"

# BL-128 (Dogfood-2 F-DF2-015): the review generator is headless-viable —
# --compose-only / --assemble-manifest need no claude at all; live runs get a
# per-review process-GROUP watchdog (REVIEW_TIMEOUT_SECS), actionable
# trust/spend triage, continue-on-failure, and an incrementally-written
# manifest. claude is a PATH stub throughout (plan-file driven). No init.sh
# -> both lanes.
run_child_suite "tests/test-bl128-review-generator-headless.sh" \
  "tests/test-bl128-review-generator-headless.sh"

# BL-102 (Market Signal Step 1.1.5): Appendix D ships in the manifesto
# template, and check-phase-gate WARNs (WARN-FIRST — deliberately NO issues
# increment, pinned by exit-code parity on an issues=0 fixture) when a
# Standard+ project lacks or placeholder-fills it. The mutation case proves
# both directions: excised arm -> warn gone; injected increment -> parity
# breaks (the BL-104 [WARN]-trap inverse). No init.sh -> ALSO in the unit lane.
run_child_suite "tests/test-bl102-market-signal-warn.sh" "tests/test-bl102-market-signal-warn.sh"

# BL-109 S3 (Currency System, Layer 2 — Staging / --plan). test-plan-staging.sh is
# the lib-level unit test (run-folder shape, exclusive mkdir, verbs incl.
# retire/rename linkage, checkbox grammar pin, base-sha, shallow-clone roll-up
# fallback, pin-absent degradation, A2 structural-only, A1 candidate placeholder
# scans, the I1 write fence, the # BL-109-PLAN dispatch) — it never runs init.sh, so
# it is ALSO in the tests.yml unit fast lane. test-plan-birth.sh is the
# BL-088-precedent aggregator: it scaffolds a REAL project and runs the REAL --plan
# against a scratch framework clone (I1 whole-tree fingerprint, real A1 candidate
# from a genuinely-drifted template, live-tree scan, day-after freshness coherence).
# That aggregator is SUITE_SKIP_AGGREGATORS-gated and is NEVER in the unit list.
run_child_suite "tests/test-plan-staging.sh" "tests/test-plan-staging.sh"
if [ "${SUITE_SKIP_AGGREGATORS:-0}" = "1" ]; then
  section "BL-109 plan-staging birth fidelity — SKIPPED (SUITE_SKIP_AGGREGATORS=1; a real init.sh scaffold + real --plan, runs standalone / full-suite)"
else
run_child_suite "tests/test-plan-birth.sh" "tests/test-plan-birth.sh"
fi

# BL-113 (SAST honesty — walk findings F14 + F15). test-bl113-sast-honesty.sh is a
# BL-088-precedent AGGREGATOR: it runs the REAL init.sh and proves (F14) a fresh
# scaffold scans CLEAN under the framework's own `semgrep --config auto`, and (F15)
# the 3→4 gate's dirty-tree offline autorun no longer launders a REAL scanner FAIL
# into an attestable SKIP — while a genuinely-offline project stays passable. It is
# SUITE_SKIP_AGGREGATORS-gated (a real scaffold + a real semgrep run is heavy) and is
# NEVER in the tests.yml unit list (it executes init.sh).
if [ "${SUITE_SKIP_AGGREGATORS:-0}" = "1" ]; then
  section "BL-113 SAST honesty — SKIPPED (SUITE_SKIP_AGGREGATORS=1; a real init.sh scaffold + semgrep, runs standalone / full-suite)"
else
run_child_suite "tests/test-bl113-sast-honesty.sh" "tests/test-bl113-sast-honesty.sh"
fi

# Agent-ergonomics onboarding: tests/test-run-lints.sh — behavior suite for
# scripts/run-lints.sh, the canonical local lint runner (runs every
# scripts/lint-*.sh EXCEPT the parametrized lint-uat-scenarios.sh). Its
# T-all-pass case executes the real lints end-to-end, so this block takes a
# couple of minutes (the two slow full-tree scans dominate).
run_child_suite "tests/test-run-lints.sh" "tests/test-run-lints.sh"

# BL-070 increment (WP-B1): scripts/run-phase3-validation.sh's `license` scanner
# promoted from stub to REAL. Reads the project language from
# .claude/tool-preferences.json (.context.language — the canonical source, NOT
# manifest.json), dispatches the per-language license tool
# (typescript→license-checker / python→pip-licenses / rust→cargo license /
# go→go-licenses / csharp→dotnet-project-licenses), archives its JSON report,
# and reports PASS (non-empty report produced — rc-independent) / FAIL (crash,
# no output) / attestable SKIP (--offline, tool missing, or unsupported
# language). Hermetic: the driver runs with a curated clean bin so no host
# license tool / semgrep leaks in. Mutation-proof: excising the marked
# `# BL-070-LICENSE-DISPATCH` line flips T-license-real-pass RED.
run_child_suite "tests/test-bl070-license-scanner.sh" "tests/test-bl070-license-scanner.sh"

# BL-070 (WP-B2): scripts/run-phase3-validation.sh's `threat-model` scanner
# promoted from stub to REAL. Validates every PROJECT_BIBLE.md §4 `TM-NNN`
# threat row against the newest Phase-3 threat-model VALIDATION REPORT in
# docs/test-results/ (glob accepts BOTH *_threat-model-validation.md and the
# legacy *_threat-validation.md name), and requires a non-empty Approved By on
# every Unmitigated-table row. PASS = full coverage + empty-or-approved; FAIL
# names the unaccounted IDs. Pure-local parsing → deliberately RUNS under
# --offline. Mutation-proof: excising the marked `# BL-070-TM-COMPARE`
# coverage-diff line flips T-tm-missing-id-fail RED.
run_child_suite "tests/test-bl070-threat-model-scanner.sh" \
  "tests/test-bl070-threat-model-scanner.sh"

# BL-070 COMPLETION (WP-B3/B4): scripts/run-phase3-validation.sh's `snyk` and
# `zap-dast` scanners promoted from stubs to REAL — after this arm ALL FIVE
# Phase-3 scanners are real. Both are detect-and-run-if-available: snyk SKIPs
# under --offline / not-on-PATH / unauthenticated (SNYK_TOKEN or `snyk config
# get api`), else runs `snyk test --json`; zap-dast SKIPs under --offline /
# platform∉{web,api} (gate FIRST) / no docker / no SOLO_ZAP_TARGET_URL, else
# runs zap-baseline.py via the pinned ZAP image. Both mirror the semgrep
# findings policy (findings block → FAIL). Hermetic: mock snyk + a bespoke mock
# docker, curated clean bin (no host snyk/docker/semgrep leaks in). Mutation-
# proof: excising `# BL-070-SNYK-DISPATCH` / `# BL-070-ZAP-DISPATCH` flips the
# PASS cases RED.
run_child_suite "tests/test-bl070-snyk-zap-scanners.sh" "tests/test-bl070-snyk-zap-scanners.sh"

# BL-073: scripts/check-phase-gate.sh's Phase 3→4 review-manifest check must
# be a REAL, track-aware gate — FAIL (block) when the Security or Red Team
# review is missing for track=standard/full, WARN-only for light/personal
# and for grandfathered projects (no review_gate_enforced flag), and an
# attested OK when SOLO_REVIEWERS_ATTESTED=1 + reason is set (recorded to
# process-state.json). Mutation-proof: excising the marked `# BL-073-ESCALATE`
# escalation reverts the gate to WARN-only, flipping the *-fails cases RED.
# Also pins scripts/lint-review-manifest.sh's schema validation.
run_child_suite "tests/test-bl073-review-manifest-gate.sh" \
  "tests/test-bl073-review-manifest-gate.sh"

# BL-103: the six-eval generator the Phase 3→4 gate hands operators as its
# remediation (evaluation-prompts/Projects/run-reviews.sh) must actually RUN on
# the reference platform (bash 3.2 — it used declare -A / [[ -v ]] and was a
# syntax error), and must RECORD every review it finds — including Red Team, a
# mandatory blocking reviewer whose file the runner probed under the wrong name.
# Runs the real generator against a hermetic fixture with a mock `claude`; pins
# scripts/lint-evalprompts-portability.sh with a behavioural mutation proof.
run_child_suite "tests/test-bl103-eval-generator.sh" "tests/test-bl103-eval-generator.sh"

# BL-104: two scoring inversions in check-phase-gate.sh's Phase 3→4 block, where
# doing LESS work scored BETTER — 0/9 process-checklist steps passed while 8/9
# blocked (an if/elif with no else), and an empty `{"reviews":[]}` manifest
# passed while NO manifest blocked. Mutation-proof on both markers.
run_child_suite "tests/test-bl104-gate-scoring.sh" "tests/test-bl104-gate-scoring.sh"

# BL-072 Phase C1: scripts/pre-commit-gate.sh must WARN (never block) when a
# feat/fix/refactor commit ships implementation with no test in the same
# commit and none earlier on the branch — appending a row to
# .claude/tdd-warn-ledger.jsonl and always leaving rc=0. Shares its
# file-classification core (scripts/lib/tdd-classify.sh) with the dogfood
# replay. Mutation-proof: excising the marked `# BL-072-TDD-DETECT` trigger
# line removes the WARN, flipping T-feat-no-tests-warns RED.
run_child_suite "tests/test-bl072-tdd-warn-detector.sh" "tests/test-bl072-tdd-warn-detector.sh"

# ----------------------------------------------------------------
# TEST 0h2: BL-084 TIER-AWARE CUSTOM-HOST REMOTE POLICY
# ----------------------------------------------------------------
# init.sh --git-host other: a failed initial push is tier-aware — a
# NON-bypassable hard failure for track=standard|full (POC-Sponsored /
# Production), an EXPLICITLY-acknowledged local-only / deferred escape for
# track=light (Personal / POC-Personal), never a silent success (BL-064
# preserved). check-phase-gate.sh adds a hermetic Phase 1→2 remote push-
# verification (host=other, `git ls-remote` against a local bare repo, no
# gh). verify-install.sh routes the other-host CI/release absence to a
# non-blocking warning. Two mutation proofs pin the load-bearing guarantees
# (`# BL-084-TIER-GATE`, `# BL-084-PUSH-VERIFY`).
run_child_suite "tests/test-bl084-tier-aware-remote-policy.sh" \
  "tests/test-bl084-tier-aware-remote-policy.sh"

# ----------------------------------------------------------------
# TEST 0i: PENDING-APPROVAL RESOLVE-DECISION
# ----------------------------------------------------------------
# PR #87 sibling: scripts/pending-approval.sh --resolve-decision flow.
# Exercises the question/options/recommendation round-trip the
# pre-commit-gate's pa_check() depends on.
section "Pending-approval resolve-decision (PR #87)"
run_child_suite "tests/test-pending-approval-resolve-decision.sh" \
  "tests/test-pending-approval-resolve-decision.sh"

# ----------------------------------------------------------------
# TEST 0j: BYPASS-AUDIT FAMILY
# ----------------------------------------------------------------
# PR #93 + verifier-fix 2d5f917: the bypass-audit subsystem's
# hardening tests — tmp-directory permission hardening, trap-isolation
# (verifier-fix cohort), and session-id derivation for the bypass
# detector. Pre-fix, hijacking $TMPDIR or trap-leaking from a
# concurrent bypass-audit run was undetected.
section "Bypass-audit hardening cohort (PR #93 + 2d5f917)"
run_child_suite "tests/test-bypass-audit-tmp-hardening.sh" \
  "tests/test-bypass-audit-tmp-hardening.sh"
run_child_suite "tests/test-bypass-audit-trap-isolation.sh" \
  "tests/test-bypass-audit-trap-isolation.sh"
run_child_suite "tests/test-bypass-detector-session-id.sh" \
  "tests/test-bypass-detector-session-id.sh"

# ----------------------------------------------------------------
# TEST 0k: HOST-DRIVER REGRESSIONS (date-parse + gitlab approvals)
# ----------------------------------------------------------------
# PR #93: scripts/lib/hosts/host_verify_protection date-parse bug
# (date offset mis-coercion silently letting drift through).
# PR #91: gitlab-ci-status stderr surfacing for approval/protection
# rule mismatches.
section "Host-driver regressions (PRs #91, #93)"
run_child_suite "tests/test-host-verify-protection-date-parse.sh" \
  "tests/test-host-verify-protection-date-parse.sh"
run_child_suite "tests/test-gitlab-ci-status-stderr-approvals.sh" \
  "tests/test-gitlab-ci-status-stderr-approvals.sh"
# BL-032 close: proactive gitlab.com Free approvals attestation
# (--approvals-attested / SOLO_APPROVALS_ATTESTED=1) — mirrors BL-002's
# github_free_tier attestation for the GitLab analog.
run_child_suite "tests/test-bl032-gitlab-free-approvals-attestation.sh" \
  "tests/test-bl032-gitlab-free-approvals-attestation.sh"

# ----------------------------------------------------------------
# TEST 0l: VERIFY-INSTALL + PROMPT-INSTALL FIX-FUNCTIONS
# ----------------------------------------------------------------
# PR #92: scripts/verify-install.sh fix_tool_install command-injection
# refusal + audit-trail echo. tests/test-verify-install-fix-functions.sh
# T11b/T12/T13/T14 are known-RED on main pending BL-037
# tightening + the underlying fix_tool_install missing-function bug.
# tests/test-prompt-install-noninteractive.sh (verifier-fix 33e351e)
# is GREEN.
section "Verify-install + prompt-install fix-functions (PRs #92, 33e351e)"
run_child_suite "tests/test-verify-install-fix-functions.sh" \
  "tests/test-verify-install-fix-functions.sh"
run_child_suite "tests/test-prompt-install-noninteractive.sh" \
  "tests/test-prompt-install-noninteractive.sh"
# BL-050 (Step 4 ROI #6): the fix_tool_install_N eval-factory in
# scripts/verify-install.sh:~1401 was previously synthesized on every
# invocation including --check-only, wasting ~1.5-10 ms per call.
# Gate check tests both success (skipped on check-only, run on
# auto-fix) and failure (mutation revert restores overhead) paths.
run_child_suite "tests/test-verify-install-eval-factory-gate.sh" \
  "tests/test-verify-install-eval-factory-gate.sh"

# ----------------------------------------------------------------
# TEST 0m: UPGRADE-PROJECT (interruption, sentinel-block, atomic)
# ----------------------------------------------------------------
# PR #80: scripts/upgrade-project.sh snapshot+atomic-finalize.
# PR #95: upgrade interruption-recovery + bypass-sentinel-during-upgrade
# blocking. The atomic suite mirrors the PR #54/#57 snapshot precedent.
section "Upgrade-project atomicity, interruption, sentinel-block (PRs #80, #95)"
run_child_suite "tests/test-upgrade-project-atomic.sh" "tests/test-upgrade-project-atomic.sh"
run_child_suite "tests/test-upgrade-interruption.sh" "tests/test-upgrade-interruption.sh"
run_child_suite "tests/test-upgrade-sentinel-block.sh" "tests/test-upgrade-sentinel-block.sh"
# BL-099 SLICE-A: --sync-framework same-tier refresh (script sync, ask-first
# hooks, doc drift, soloFrameworkCommit pin, dry-run purity) + both mutation
# proofs (# BL-099-SYNC dispatch, # BL-099-DOC-GUARD rendered-doc exclusion).
run_child_suite "tests/test-upgrade-sync-framework.sh" "tests/test-upgrade-sync-framework.sh"
# BL-099 review round 4: SYSTEMATIC guard-coverage harness. Neuters every
# load-bearing --sync-framework guard on a throwaway copy and proves the BL-099
# suite goes RED (then GREEN restored) for each — the self-enforcing registry that
# stops the four-round whack-a-mole. HEAVY (neuter + re-run the suite per registry
# row → ~1 min, not seconds), so it is gated exactly like the other heavy
# aggregators: SKIPPED in the SUITE_SKIP_AGGREGATORS="core" CI shard to keep the
# unit fast lane fast, and NOT added to the tests.yml unit list. It still runs in a
# standalone `bash tests/full-project-test-suite.sh` and in the full-suite lane, and
# lint-tests-registered.sh counts this reference as its aggregator registration.
if [ "${SUITE_SKIP_AGGREGATORS:-0}" = "1" ]; then
  section "BL-099 guard-coverage harness — SKIPPED (SUITE_SKIP_AGGREGATORS=1; heavy, runs standalone / full-suite)"
else
run_child_suite "tests/test-bl099-guard-coverage.sh" "tests/test-bl099-guard-coverage.sh"
fi
# BL-061: manifest.json::deployment stayed stale after upgrade-project.sh
# runs, encouraging two-source drift where a downstream reader could gate
# the wrong tier. Regression suite covers happy-path parity, atomic
# rollback, idempotence, and a mutation-proof that neutralizing the
# section 2b jq write reproduces the original bug shape.
run_child_suite "tests/test-upgrade-manifest-refresh.sh" "tests/test-upgrade-manifest-refresh.sh"
# BL-001: upgrade-project.sh performed no CDF sync, so downstream projects
# stayed frozen at their install-time .claude/framework/ assets. Regression
# suite covers the happy-path refresh (--backfill-only), graceful skip on a
# missing clone (upgrade must still exit 0), pull-failure resilience, and a
# mutation-proof that neutralizing solo_refresh_cdf's delegating call turns
# the sync into a no-op. Integration scenarios skip cleanly when the CDF
# clone is absent (CI without ~/.claude-dev-framework).
run_child_suite "tests/test-upgrade-cdf-refresh.sh" "tests/test-upgrade-cdf-refresh.sh"

# ----------------------------------------------------------------
# TEST 0n: PROCESS-CHECKLIST (commit-ready-subject + reset-phase1)
# ----------------------------------------------------------------
# PR #101: scripts/process-checklist.sh --check-commit-ready-subject
# (commit-message subject-line gate) and the --invariant-check for
# the phase1_architecture reset arm. The reset-phase1 test currently
# fails inside the framework-repo guard (LB-3 / BL-041) — it does
# not cd outside the framework checkout before invoking
# process-checklist.sh, so the script refuses with rc=1 even on
# the healthy fixture.
section "Process-checklist commit-ready-subject + reset-phase1 (PR #101)"
run_child_suite "tests/test-process-checklist-check-commit-ready-subject.sh" \
  "tests/test-process-checklist-check-commit-ready-subject.sh"
run_child_suite "tests/test-process-checklist-reset-phase1.sh" \
  "tests/test-process-checklist-reset-phase1.sh"

# ----------------------------------------------------------------
# TEST 0o: PRE-COMMIT-GATE LINTS + CLASSIFIER
# ----------------------------------------------------------------
# Wave 3: scripts/pre-commit-gate.sh's lint-runner + commit-classifier
# behavior tests. Both are unit-style and fast.
section "Pre-commit-gate lints + classifier (Wave 3)"
run_child_suite "tests/test-pre-commit-gate-lints.sh" "tests/test-pre-commit-gate-lints.sh"
run_child_suite "tests/test-pre-commit-gate-classifier.sh" \
  "tests/test-pre-commit-gate-classifier.sh"

# ----------------------------------------------------------------
# TEST 0p: VALIDATE PHASE 2→3 GATE
# ----------------------------------------------------------------
# PR #101: scripts/validate.sh's Phase 2→3 gate path — assert the
# gate refuses to advance when the required artifacts are missing.
section "validate.sh Phase 2→3 gate (PR #101)"
run_child_suite "tests/test-validate-phase-2-3-gate.sh" "tests/test-validate-phase-2-3-gate.sh"

# ----------------------------------------------------------------
# TEST 0p2: VALIDATE READS PHASE-STATE.JSON::GATES (BL-059)
# ----------------------------------------------------------------
# BL-059: scripts/validate.sh's Approval Log section previously
# greped APPROVAL_LOG.md only, emitting a false-negative "no date
# recorded" WARN when phase-state.json::gates.<gate> was populated
# but the log had not been mirrored. Fix reads JSON first, falls
# back to APPROVAL_LOG.md for back-compat.
section "validate.sh reads phase-state.json::gates (BL-059)"
run_child_suite "tests/test-validate-phase-state-gates.sh" \
  "tests/test-validate-phase-state-gates.sh"

# ----------------------------------------------------------------
# TEST 0q: SPECS+PLANS HOST-AWARE QUARTET
# ----------------------------------------------------------------
# PR #97: docs/superpowers/specs+plans host-aware quartet rendering
# (the spec/plan/test/code-review quartet must reflect the current
# host_name without hard-coding github/gitlab/bitbucket).
section "Specs+plans host-aware quartet (PR #97)"
run_child_suite "tests/test-specs-plans-host-aware-quartet.sh" \
  "tests/test-specs-plans-host-aware-quartet.sh"

# ----------------------------------------------------------------
# TEST 0r: EDGE-CASES AGGREGATORS (pre-init, scripts, upgrade-input)
# ----------------------------------------------------------------
# PR #85/#88/#89: the three edge-cases aggregator files that house
# E1-E62 integration coverage.
#
# Status snapshot on main (2026-06-29):
#   • edge-cases-pre-init.sh    — RED (E1×2, E4: apostrophe handling
#     in init.sh name sanitization + dry-run name preservation;
#     tracked by BL-040 / LB-2 init.sh:2781 dry_run_summary).
#   • edge-cases-scripts.sh     — RED (E30: --platform other refs/
#     template handling; tracked by BL-065 / BL-009 follow-up).
#     (E50 / BL-039 was repaired in the PR that closed BL-039: the
#     test was reconciled to the actual baseline §2.5 tier contract
#     — organizational+private_poc is rejected, not accepted — and
#     E50 + new E50b now pass on main.)
#   • edge-cases-upgrade-input.sh — GREEN.
#
# All three are gated together because they share BL-034 status.
# Known-RED siblings are gated on SKIP_KNOWN_FAILING so a local
# iteration loop can mask them; default = surface the failure.
# SUITE_SKIP_AGGREGATORS: CI shards these heavy aggregators into separate
# parallel jobs (BL-077 full-lane sharding). When set, skip them here so the
# "core" shard doesn't re-run them; a standalone run (env unset) runs everything.
if [ "${SUITE_SKIP_AGGREGATORS:-0}" = "1" ]; then
  section "Edge-cases aggregators — SKIPPED (SUITE_SKIP_AGGREGATORS=1; run as separate CI shards)"
else
section "Edge-cases aggregators (pre-init, scripts, upgrade-input)"
run_child_suite "tests/edge-cases-pre-init.sh" "tests/edge-cases-pre-init.sh"
run_child_suite "tests/edge-cases-scripts.sh" "tests/edge-cases-scripts.sh"
run_child_suite "tests/edge-cases-upgrade-input.sh" "tests/edge-cases-upgrade-input.sh"
fi

# ----------------------------------------------------------------
# TEST 0r-bl046: HELPERS.SH CORE/FULL SPLIT CONTRACT (BL-046)
# ----------------------------------------------------------------
# tests/test-bl046-helpers-split.sh proves the five contracts of the
# BL-046 split: core-only callers get the minimum surface, full
# callers get both surfaces via delegation, the boundary is enforced
# (T3: init_log absent from core), the shim retains full backwards
# compatibility, and each file is idempotent-source-guarded.
# Registered here per BL-038 discipline: every test-*.sh needs an
# aggregator wire so a silent regression can't slip past
# `full-project-test-suite.sh`.
section "BL-046 helpers.sh core/full split contract"
run_child_suite "tests/test-bl046-helpers-split.sh" "tests/test-bl046-helpers-split.sh (T1..T5b)"

# ----------------------------------------------------------------
# TEST 0r-bl033: TOOL-MATRIX install_cmds STRUCTURED SHAPE (BL-033)
# ----------------------------------------------------------------
# tests/test-bl033-install-cmds-shape.sh proves the resolver reader
# accepts both the legacy `install.<key>: "single cmd"` string shape
# AND the new `install.<key>: ["cmd1", "cmd2"]` structured array
# shape, emits both `install_cmd` (joined for legacy consumers) and
# `install_cmds` (array for new consumers), refuses malformed shapes
# (empty arrays, non-string elements, object-with-both-keys) with a
# clear diagnostic, and iterating stages fails-fast on stage-1
# non-zero exit. Also asserts the shipped docker + colima entries
# actually use the array shape post-migration.
# Registered here per BL-038 discipline.
section "BL-033 tool-matrix install_cmds structured shape"
run_child_suite "tests/test-bl033-install-cmds-shape.sh" \
  "tests/test-bl033-install-cmds-shape.sh (T-back-compat, T-array-happy, T-array-fail-fast, T-mixed-invalid, T-empty-array, T-non-string-elements, T-migrated-entries, T-migrated-semantics)"

# ----------------------------------------------------------------
# TEST 0r-bl069: install_cmds ARRAY CONSUMERS (BL-069)
# ----------------------------------------------------------------
# BL-033 (above) shipped the resolver SCHEMA — install_cmd (legacy
# joined) + install_cmds (structured array) — but no consumer READ the
# array. tests/test-bl069-install-cmds-consumers.sh proves the three
# migrated readers (helpers-core.sh run_install_stages/prompt_install,
# verify-install.sh fix_tool_install, upgrade-project.sh install loop)
# iterate install_cmds with per-stage fail-fast + resumability, fall
# back to the legacy singular install_cmd when the array is absent, and
# that gitleaks/rust/k6 are migrated to the array shape (join-preserving).
# Mutation-proven: a reader that used only install_cmds[0] flips
# T-runner-happy-multi / T-extract-prefers-array / T-vi-multi-both RED.
# Registered here per BL-038 discipline.
section "BL-069 install_cmds array consumers"
run_child_suite "tests/test-bl069-install-cmds-consumers.sh" \
  "tests/test-bl069-install-cmds-consumers.sh (Groups A-E: split, run_install_stages, extraction, fix_tool_install dispatch, wrapper JSON regression)"

# ----------------------------------------------------------------
# TEST 0s: HOST-DRIVER AGGREGATOR
# ----------------------------------------------------------------
# tests/host-drivers/run-all.sh wraps the per-host unit tests
# (github/gitlab/bitbucket) + the e2e-init.*.test.sh trio.
# The e2e-init.*.test.sh trio is currently RED on main (3 of 9
# children fail: e2e-init-bitbucket, e2e-init-gitlab, e2e-init).
# Gated on SKIP_KNOWN_FAILING for local iteration; default = run
# and surface the failure so the e2e-init regressions can't ship
# silent.
section "Host-driver aggregator (tests/host-drivers/run-all.sh)"
run_child_suite "tests/host-drivers/run-all.sh" "tests/host-drivers/run-all.sh (all children)"

# --- BL-035 wiring C: test-gate/process/poc/docs ---
# Registers the pre-Wave-1-4 orphan suites in the test-gate/session,
# process-checklist/pending/poc, and docs/specs/lint product areas that
# were parked on scripts/lint-tests-registered.sh::KNOWN_ORPHANS_PENDING_BL035
# (running ZERO times). Same delegate discipline as the BL-034 block above:
# no `|| true` wraps, each test invoked exactly once, rc feeds pass()/fail().
# See Reports/2026-07-06-bl035-orphan-triage.md (chunk C).

# ----------------------------------------------------------------
# Test-gate / counter-sanitizer / session (BL-035 C)
# ----------------------------------------------------------------
# test-gate.sh + validate.sh counter-sanitizer coverage (the counter-
# antipattern defect class), test-gate null-handling, record/unrecord
# governance-ledger helpers, and the session-driver test-gate/merge check.
section "BL-035 C: test-gate / counter-sanitizer / session"
run_child_suite "tests/test-test-gate-counter-sanitizer.sh" \
  "tests/test-test-gate-counter-sanitizer.sh (5/5)"
run_child_suite "tests/test-test-gate-null-handling.sh" \
  "tests/test-test-gate-null-handling.sh (5/5)"
run_child_suite "tests/test-validate-counter-sanitizer.sh" \
  "tests/test-validate-counter-sanitizer.sh (5/5)"
run_child_suite "tests/test-record-claude-commit.sh" "tests/test-record-claude-commit.sh (53/53)"
run_child_suite "tests/test-unrecord-feature.sh" "tests/test-unrecord-feature.sh (7/7)"
run_child_suite "tests/test-session-test-gate-check-merge.sh" \
  "tests/test-session-test-gate-check-merge.sh (20/20)"
# BL-335: the operator's mcp_requirements.additional_required survives the
# SessionStart rewrite; outcome flags are still reset, so it cannot pre-satisfy.
run_child_suite "tests/test-bl335-additional-required-carry.sh" \
  "tests/test-bl335-additional-required-carry.sh: additional_required carried across SessionStart, never pre-satisfied" \
  "BL-335 additional_required carry tests FAILED (run tests/test-bl335-additional-required-carry.sh for details)"
# BL-356: the MCP session ledger is resolved from $CLAUDE_PROJECT_DIR in every
# reader and writer, so a linked worktree or a subdirectory reads the session's
# ledger, not its own; unset, the working directory as before.
run_child_suite "tests/test-bl356-ledger-project-dir.sh" \
  "tests/test-bl356-ledger-project-dir.sh: the session ledger is the root's from a worktree and a subdirectory; cwd fallback unchanged" \
  "BL-356 ledger-root tests FAILED (run tests/test-bl356-ledger-project-dir.sh for details)"

# ----------------------------------------------------------------
# Process-checklist / pending-approval / poc-modes (BL-035 C)
# ----------------------------------------------------------------
# pending-approval resolve/escalate flow, process-checklist auto-advance +
# commit classifier, phase-finalize, the platform-security-bugs-closer
# docstring probe (T4b path fixed in Chunk-0), and poc-modes tier semantics
# (T5: --to-private-poc from personal stays personal — aligned with E60,
# see BL-079).
section "BL-035 C: process-checklist / pending / poc-modes"
run_child_suite "tests/test-pending-approval.sh" "tests/test-pending-approval.sh (21/21)"
run_child_suite "tests/test-process-checklist-auto-advance.sh" \
  "tests/test-process-checklist-auto-advance.sh (7/7)"
run_child_suite "tests/test-process-checklist-classifier.sh" \
  "tests/test-process-checklist-classifier.sh (12/12)"
run_child_suite "tests/test-phase-finalize.sh" "tests/test-phase-finalize.sh (6/6)"
run_child_suite "tests/test-platform-security-bugs-closer.sh" \
  "tests/test-platform-security-bugs-closer.sh (7/7)"
run_child_suite "tests/test-poc-modes.sh" "tests/test-poc-modes.sh (5/5)"

# ----------------------------------------------------------------
# Pre-commit-gate --terminal-mode (BL-035 C / BL-075)
# ----------------------------------------------------------------
# BL-075 caution resolved: the pre-existing T2 / T6a-b / T11a-b reds were NOT
# a --terminal-mode/classifier product bug but the BL-074 helpers-scaffold gap
# (setup copied only helpers.sh; process-checklist.sh sources helpers-core.sh
# directly, so --check-commit-message died and short-circuited the whole
# terminal-mode flow at the classifier step). Both scaffolds now copy the full
# helpers-core/helpers-full sibling chain the product ships; both suites GREEN
# and mutation-provably exercise the real terminal-mode lint path.
#
# Only test-pre-commit-gate-terminal-mode.sh is registered here (it was on the
# KNOWN_ORPHANS_PENDING_BL035 bridge). Its sibling test-pre-commit-gate-lints.sh
# was already registered at TEST 0o (Wave-3) — the same BL-074 scaffold fix
# turns it from RED (T6a/b/T11a/b) to GREEN there.
section "BL-035 C: pre-commit-gate terminal-mode (BL-075)"
run_child_suite "tests/test-pre-commit-gate-terminal-mode.sh" \
  "tests/test-pre-commit-gate-terminal-mode.sh (3/3)"

# ----------------------------------------------------------------
# Docs / specs / lint suites (BL-035 C)
# ----------------------------------------------------------------
# Docs-cluster six-pack (doc-consistency guards), specs+plans remaining
# quartet, and the UAT-scenarios lint behavior suite.
section "BL-035 C: docs / specs / lint suites"
run_child_suite "tests/test-docs-cluster-six-pack.sh" "tests/test-docs-cluster-six-pack.sh (28/28)"
run_child_suite "tests/test-specs-plans-remaining-quartet.sh" \
  "tests/test-specs-plans-remaining-quartet.sh (10/10)"

# Walk 2026-08-02 ISSUE-003 (Minor): check-versions.sh printed the RAW jq
# output of `install.<key>`, and BL-033 allows that value to be an ARRAY — so
# five shipped tools surfaced as JSON literals under "Update commands (run
# manually)". Array now joins with " && " (resolve-tools parity); URLs and
# missing entries are labelled instead of masquerading as commands. In-suite
# mutant drops the normalizer and the raw JSON returns. No init.sh -> both lanes.
run_child_suite "tests/test-walk003-update-command-render.sh" \
  "tests/test-walk003-update-command-render.sh"
run_child_suite "tests/test-lint-uat-scenarios.sh" "tests/test-lint-uat-scenarios.sh (12/12)"
# --- end BL-035 wiring C ---

# ================================================================
# --- BL-035 wiring A: governance/gate/enforcement ---
# ================================================================
# BL-035 chunk A (triage: Reports/2026-07-06-bl035-orphan-triage.md).
# Registers the governance/bypass, gate/check, and enforcement-level
# orphan tests that were parked on
# scripts/lint-tests-registered.sh::KNOWN_ORPHANS_PENDING_BL035 (running
# zero times) into this aggregator, mirroring the BL-034 cohort pattern.
# Chunk-0 (already merged) fixed the stale `--language` fixture drift for
# the init-e2e members. Each test invoked exactly once, rc captured,
# contributing to PASS/FAIL — no `|| true` wraps.
# MERGE note: test-bypass-audit-schema.sh was retired; its unique T1
# (init ledger .[0] schema) is folded into test-bl029-integration.sh (T1b).
section "BL-035 wiring A: governance/bypass, gate/check, enforcement-level"

# Governance / bypass family.
run_child_suite "tests/test-bl029-integration.sh" \
  "tests/test-bl029-integration.sh (incl. folded bypass-audit-schema T1b)"
run_child_suite "tests/test-bl030-calibration-replay.sh" "tests/test-bl030-calibration-replay.sh"
run_child_suite "tests/test-bypass-audit-integrity.sh" "tests/test-bypass-audit-integrity.sh"
run_child_suite "tests/test-bypass-audit-lib.sh" "tests/test-bypass-audit-lib.sh"
run_child_suite "tests/test-bypass-detector.sh" "tests/test-bypass-detector.sh"
run_child_suite "tests/test-bypass-patterns.sh" "tests/test-bypass-patterns.sh"
run_child_suite "tests/test-bypass-sentinel.sh" "tests/test-bypass-sentinel.sh"
run_child_suite "tests/test-out-of-band-detector.sh" "tests/test-out-of-band-detector.sh"
run_child_suite "tests/test-escalate-to-user.sh" "tests/test-escalate-to-user.sh"

# Gate / check family.
run_child_suite "tests/test-check-gate.sh" "tests/test-check-gate.sh"
# Walk 2026-08-02 ISSUE-016 (Major): `--release-env-policy` — the GitHub Pages
# environment's default branch policy rejects TAG deploys before any job
# starts (empty step list, no readable error), which hard-fails the
# framework's own "git tag v1.0.0 && git push --tags" happy path. Dry-run
# reports + exits 1; --fix applies. `gh` stub + call log; in-suite mutant
# blinds the tag-policy detection. No init.sh -> both lanes.
run_child_suite "tests/test-walk016-release-env-policy.sh" "tests/test-walk016-release-env-policy.sh"
run_child_suite "tests/test-check-changelog-filter.sh" "tests/test-check-changelog-filter.sh"
run_child_suite "tests/test-check-commit-message.sh" "tests/test-check-commit-message.sh"
# BL-010: the BL-006 Build-Loop commit-message check now runs at the git
# commit-msg hook surface (pre-commit-gate.sh --terminal-mode --tdd-only ->
# bl006_terminal_enforce), reaching editor-opened and human-terminal commits.
# Mutation-proof: excising the marked `# BL-010-COMMITMSG-BL006` delegation line
# removes the refusal, flipping T-bl010-commitmsg-bl006-blocks RED.
run_child_suite "tests/test-bl010-commitmsg-bl006.sh" "tests/test-bl010-commitmsg-bl006.sh"
# Delta Track WP0: pins the three predicates the post-1.0 delta track inherits
# from core, BEFORE any delta code lands — check_commit_message live at phase 4
# (the feature class's Build Loop inheritance), check_phase_gate's SEV-1/SEV-2
# block, and _set_current_phase_min's no-downgrade rule. Phase-4 hermetic
# fixtures, exit-code assertions only, `gh` PATH-shadowed. Mutation-proved:
# widen the phase guard to `-lt 5` -> W1/W2 RED; neuter the sev2_deferred arm
# -> W7 RED; invert the setter's `-lt` to `-gt` -> W11/W12 RED; widen BOTH
# check_commit_ready phase arms `-eq 2` -> `-ge 2` -> W4 RED (W4b stays green
# — the boundary is measured from both sides). W4 needs a git-backed fixture
# with a STAGED SOURCE FILE: check_commit_ready exits 0 silently on an empty
# staged set, and the first cut of W4 asserted that short-circuit instead of
# the phase fall-through it claimed to pin. No init.sh -> both lanes.
run_child_suite "tests/test-delta-wp0-inherited-predicates.sh" \
  "tests/test-delta-wp0-inherited-predicates.sh"
# Delta Track WP2: the module's state file (§7.1), its project-owned policy file
# (§7.2), the ONE seam's first `--delta-*` actions in process-checklist.sh, and
# the NOTICE-ONLY treatment in upgrade-project.sh (§3.2, the # BL-099-DOC-GUARD
# form). Atomic tmp+mv writes; per-key fallback to the framework defaults at
# read time; the seed writer is birth-once. Exit-code and byte assertions only.
# Mutation-proved IN THE SUITE (M1/M1b/M2/M3/M4/M5, each mutant built and run):
# an upgrade arm that writes the policy file -> N1 RED on bytes; one that writes
# a .new sidecar -> N1 RED on the NAMESPACE; write-direct instead of tmp+mv ->
# S3a/S3b RED; drop the per-key default lookup -> P3 RED; drop the birth-once
# guard -> P2 RED; strip the inline T2 waiver on the seam invocation ->
# lint-delta-boundary rc=1. Copies init.sh (never executes it) -> both lanes.
run_child_suite "tests/test-delta-wp2-state-policy.sh" \
  "tests/test-delta-wp2-state-policy.sh"
# Delta Track WP3: the ERA INVARIANT (§10.1) — `active_delta != null =>
# current_phase == 4` — at both of its enforcement points, plus the
# second-activation refusal WP2 explicitly deferred here (§7.1), the §4.2
# derivations in scripts/lib/delta-classify.sh, §5.2's gates_required
# materialisation, and §4.3's confirm-not-quiz transcript. Exit codes only,
# never labels: §10.1 repeats CLAUDE.md's [WARN] trap specifically for the
# scripts/validate.sh arm, which is REPORT-ONLY and is pinned in BOTH
# directions (the report fires; the exit code does not move). Mutation-proved
# IN THE SUITE (m1-m6, each mutant built and run): neuter the phase refusal ->
# an open at phase 2 succeeds -> E1 RED on the exit code; neuter the
# second-activation refusal -> a double-open overwrites -> A1 RED; hardcode a
# size threshold -> the policy-retune case D3 RED; drop an attribute_toggle
# read -> risk:core stops adding brief_review -> G2 RED; swap the validate.sh
# arm's warn for fail -> the exit code moves while the arm's message body does
# not, so V1's exit-code-unchanged pin goes RED; replace the waived seam
# invocation -> the lint un-reds AND the arm falls silent, so V3's rc 0->1 is
# the waiver's absence and nothing else. Never executes init.sh -> both lanes.
run_child_suite "tests/test-delta-wp3-era-classify.sh" \
  "tests/test-delta-wp3-era-classify.sh"
# Delta Track WP4: the CLOSE flow — the per-class gate refusal (§5.2), the
# gate-token vocabulary (policy-derived, so a project's retuned token is KNOWN
# and only a typo fails closed), the close-time re-derivation and its RATCHET
# (§4.2: raises and appends, never lowers), the RUBRIC BIND (§5.3 — the brief's
# Done-observable checkboxes are the close review, and an unchecked box refuses
# the close), and the ONE atomic seam write that appends to `closed` as the slot
# nulls. Five refusal codes, told apart by CODE and never by label: 6 nothing
# open, 7 gates outstanding, 8 rubric, 9 unknown token, 10 the ratchet added
# obligations. Every PURE refusal leaves the whole tree byte-identical
# (find-based manifest); the ratchet is the one refusal that records, and its
# residue is bounded and asserted. Also carries R-WP3-3: the seam now refuses a
# crafted active_delta REPLACEMENT (id swap) while still allowing every in-place
# mutation. Mutation-proved IN THE SUITE (m1-m6, each mutant built and run):
# drop the close-time re-derivation -> a delta grown to evolution closes on the
# small checklist -> X1 RED; neuter the unchecked-box refusal -> B1 RED; null
# the slot without appending -> the audit tail stays empty and the next open
# REUSES the id -> W1/W2 RED; neuter the vocabulary check -> U1 RED; neuter the
# outstanding-gates refusal -> C1 RED; neuter the seam's replacement atom -> R1
# RED. Never executes init.sh -> both lanes.
run_child_suite "tests/test-delta-wp4-close-rubric.sh" \
  "tests/test-delta-wp4-close-rubric.sh"
# Delta Track WP5: the HOTFIX FAST LANE and the RETRO LEDGER that collateralises
# it (§5.2). A hotfix materialises exactly the §5.2 row and nothing heavier; the
# audit row is written AT OPEN (a hotfix that never closes still left its
# trace); `hotfix_retros[]` is appended AT OPEN with due_by = shipped_at +
# `classes.hotfix.retro_due_days` read from policy; and — the property the whole
# suite exists for — THE RETRO OUTLIVES THE DELTA'S CLOSE, because a hotfix
# ships fast by borrowing rigor and the retro is the repayment. `--retro` files
# the write-up, write-once. scripts/lib/delta-cadence.sh ships the overdue
# predicates §9.2's release refusal will call (WP7), and an UNREADABLE due_by is
# OVERDUE, never silently current — BL-213's fail-open class, refused, asserted
# on the exit code. Mutation-proved IN THE SUITE (m1-m6, each mutant built and
# run): suppress the retro-row append -> a hotfix ships owing nothing -> L1 RED;
# make the close ALSO close the retro -> the loan is forgiven the instant it is
# taken out -> S1 RED; neuter the fail-closed date arm -> O2 RED on the exit
# code; neuter the write-once guard -> a second write-up reports success and is
# discarded -> T2 RED; hardcode the retro window -> L2 RED; waive retro_review
# unconditionally -> a hotfix closes with no collateral -> S2 RED. Never
# executes init.sh -> both lanes.
run_child_suite "tests/test-delta-wp5-hotfix-retro.sh" \
  "tests/test-delta-wp5-hotfix-retro.sh"
# Delta Track WP6 (§8.3) — the calendar trigger, and BL-213's fail-open repair.
# The thresholds move to `.claude/delta-policy.json::cadence` and are read
# through the ONE seam (the checker is CORE, so it may not name the module);
# absent policy or an absent module still measures on the framework defaults.
# The exit contract WP7's release cut consumes is pinned on the EXIT CODE, never
# on the printed sentence: 0 measured-and-current, 1 overdue, 2 UNMEASURABLE —
# the code §14-V13 proved did not exist, where a date neither parser accepted
# was skipped in silence and reported as "All maintenance cadences current" at
# rc 0. Mutation-proved IN THE SUITE (m1-m4, each mutant built and run): revert
# the routine default 14 -> 35 -> the 15-day fixture passes -> P1 RED; REMOVE
# THE UNDETERMINED COUNTER -> the unparseable fixture reports all-current at
# rc 0 -> E3 RED (the pin that matters most); neuter the seam read -> the
# retune stops moving the boundary -> P2 RED; neuter the nag's fail-open arm ->
# a crashing checker takes SessionStart with it -> H4 RED. Never executes the
# init script -> both lanes.
run_child_suite "tests/test-delta-wp6-cadence.sh" \
  "tests/test-delta-wp6-cadence.sh"

# Delta Track WP7 — scripts/cut-release.sh (§9). The three refusals in §9.2's
# order, each fired alone AND in combination, every one asserted with a
# whole-tree find + per-file md5 manifest PLUS a separate tag-set count (a
# `git tag` writes into .git/, which a working-tree manifest cannot see); the
# semver arithmetic, where the class->bump MAP is project policy and the
# PRECEDENCE is machinery with no configuration surface at all; the §9.3
# promotion, whose eight categories are compared against the template's own
# bytes rather than a list retyped in the test; and the C7 tag constraint —
# exactly vMAJOR.MINOR.PATCH, because GitLab's release lanes are version-strict
# while GitHub's and Bitbucket's are not, so a pre-release suffix builds on two
# hosts and silently does nothing on the third. Mutation-proved IN THE SUITE
# (m1-m5, m7, each mutant built and run): suppress the open-retro refusal -> a
# release cuts over an unfiled retro -> R2 RED; emit `v1.2.0-rc1` -> T1 RED (the
# C7 defence); collapse the cadence checker's rc 2 into a pass -> R4 RED
# (BL-213's fail-open, one level up); reorder the semver precedence -> a feature
# ships as a patch -> S1/S6 RED; suppress the open-delta refusal -> R1/R5 RED;
# neuter the §8.2 major revalidation -> S3 RED. Never executes the init script
# -> both lanes.
run_child_suite "tests/test-delta-wp7-cut-release.sh" \
  "tests/test-delta-wp7-cut-release.sh"

# Delta Track §3.1's SEVERABILITY test (WP7). Builds a real severed tree —
# every §3.1 module file deleted and every core consumer of the module reverted
# — and proves the framework still parses, still behaves, and carries not one
# dangling reference. The module inventory is READ OUT OF
# scripts/lint-delta-boundary.sh's own manifest rather than retyped, so the two
# can never disagree about what "the module" is. §3.1 SAID the revert was "the
# seam block in process-checklist.sh", singular, and by WP7 the real set was
# four core files (process-checklist.sh, upgrade-project.sh, validate.sh,
# check-maintenance.sh) — that quote is kept in the past tense because it is
# WHY this suite delegates the enumeration instead of restating it. Running the
# test is what produced the real set, and consumers beyond those four were
# found by V1's completeness sweep rather than by anyone remembering, so the
# live list is the banner in tests/test-delta-severability.sh and no count is
# repeated here to go stale. The §11-WP7 mutation — delete a module
# file but NOT the seam revert — is killed by V1 and ONLY by V1, and m1
# measures why: every consumer fails soft by design, so the probes stay
# identical to the intact tree and no functional arm could ever see it.
# Never executes the init script -> both lanes.
run_child_suite "tests/test-delta-severability.sh" \
  "tests/test-delta-severability.sh"

# Delta Track WP8 — the three intake paths (§6.1), the brief template (§6.2),
# identity and the SLUG REFUSAL (§6.3), the manifesto bridge as a read (§10.4),
# resume.sh's fourth branch (§10.5) — plus Karl's two decisions of 2026-08-09:
# SHIPPING the module to generated projects (the scaffolder carried the string
# zero times, so the whole track reached nobody) and writing the hotfix audit
# trace as a REAL BUGS.md row rather than only a state-document stamp. Because
# the copy list moves the derived shipped set, this suite also re-runs the
# source-closure gate and the boundary lint and builds a mutant that drops a cp
# line to prove that gate is load-bearing. Reads the init script STATICALLY and
# never executes it (its basename is spelled split for the unit-lane predicate,
# as tests/test-delta-severability.sh does) -> both lanes.
run_child_suite "tests/test-delta-wp8-intake.sh" \
  "tests/test-delta-wp8-intake.sh"

# Delta Track D-B (Karl, 2026-08-09) — THE RELEASE CUT CLOSES THE LEDGER ROWS IT
# SHIPPED. `delta.sh --open` writes a real row for every class and NOTHING ever
# flipped one, so every post-1.0 fix left a permanent apparently-open SEV-N row
# in BUGS.md. Marking it at `--close` was rejected on the merits — close is not
# ship, and a closed delta has reached nobody — so the flip lives in
# cut-release.sh's PHASE B, after `shipped_in` and before the tag. Both classes
# WP8 writes are handled (BUGS.md and FEATURES.md) and the rows under test are
# written by the PRODUCT, not retyped, so the writer's shape cannot drift away
# from the closer's matcher with this suite still green. §6.3's hard constraint
# is asserted structurally: the version rides the EXISTING Fix Reference column,
# every table row still splits into nine, and the gate's own four `SEV-N.*`
# greps still read the file. The honesty half is WP8's `_ledger_write` lesson
# one layer up — the ONLY thing that promotes a row to "closed" is a RE-READ of
# the file, never the writer's exit code — and the forced-failure arm proves an
# unwritable ledger is named specifically, claims nothing, and still lets the
# release complete at rc 12 rather than a clean 0. Mutation-proved (m1-m5, each
# mutant built, `bash -n`-checked and run): suppress the flip -> the row stays
# Open -> L1 RED; suppress the honesty arm -> a failed flip reports a clean cut
# -> F1 RED; promote without re-reading -> a failed flip is CLAIMED -> F1 RED;
# drop the version append -> the row names no release -> L1 RED; route feature
# to the wrong ledger -> the block never closes, silently -> L2 RED.
# Never executes the scaffolder -> both lanes.
run_child_suite "tests/test-delta-db-ledger-close.sh" \
  "tests/test-delta-db-ledger-close.sh"

# BL-233 WP-A — the first tests for the MCP enforcement mechanism.
# scripts/session-mcp-gate.sh, the PreToolUse hook that blocks Write/Edit, was
# executed by NO test before this suite; the one suite that touched the surface
# asserted only that SessionStart WROTE the fields, never that the gate acted on
# them. Watched RED against the shipped code at 5 passed / 37 failed, including
# the headline: a qdrant-find that returned "All connection attempts failed"
# satisfied the gate. 42/0 after. Eleven mutants, each sites==1, exactly-2-lines
# changed, `bash -n`-checked, mode-preserving, fresh fixture PER DIRECTION (the
# gate rewrites mcp_gate_satisfied on every call, so a shared fixture let the
# latch mutant survive with every meta-assertion green). Two absences carry
# structural discriminators: the gate takes no latch fast path, and the
# tracker's recovery seed writes no mcp_requirements. Reads init.sh statically
# for the seed and the PostToolUseFailure registration; never executes it, so it
# runs in the unit lane too.
run_child_suite "tests/test-bl233-mcp-outcome-enforcement.sh" \
  "tests/test-bl233-mcp-outcome-enforcement.sh"

# BL-233 WP-B — the ACCUMULATION half: warn at commit, BLOCK at the phase gate.
# Pins the durable record (process-state.json::mcp_accumulation, written only on
# a SUCCEEDING qdrant-store), the phase-scoped window, the source-work honest
# path, the attested escape that is refused when it cannot be recorded, and the
# project-scope-only requirement derivation that keeps the verdict independent
# of the machine running it. Never touches init.sh, so it runs in the unit lane.
run_child_suite "tests/test-bl233-wpb-accumulation.sh" \
  "tests/test-bl233-wpb-accumulation.sh"

run_child_suite "tests/test-pr-review-gate.sh" \
  "tests/test-pr-review-gate.sh"

# BL-234 — currency and availability MEASURED, not declared. Four checks read a
# declaration as a capability: freshness never fetched (so `pin-behind` compared
# the pin against the clone it was cut from), `is_qdrant_mcp_registered` tested
# for a config KEY, the empty detector matched a memory ABOUT emptiness, and the
# tool matrix (filed as BL-235, not fixed). Local BARE repos as origins — never
# the network. Three arms that could silently never fire each have a test whose
# job is to make them fire: the reference-age fallback, the two bounds (proved
# with stubs that sleep and a wall clock), and the cannot-tell probe state.
# Extracts init.sh's Qdrant chain and the BL-174 gitignore backfill from between
# their fence markers and EXECUTES them, so the assertions land on shipped code.
run_child_suite "tests/test-bl234-currency-and-availability.sh" \
  "tests/test-bl234-currency-and-availability.sh"

run_child_suite "tests/test-bl222-security-clock-evidence.sh" \
  "tests/test-bl222-security-clock-evidence.sh"

run_child_suite "tests/test-bl229-host-pipeline-paths.sh" \
  "tests/test-bl229-host-pipeline-paths.sh"

run_child_suite "tests/test-bl221-tier-fail-closed.sh" \
  "tests/test-bl221-tier-fail-closed.sh"

run_child_suite "tests/test-bl235-tool-matrix-probes.sh" \
  "tests/test-bl235-tool-matrix-probes.sh"
run_child_suite "tests/test-bl239-contributor-hooks.sh" \
  "tests/test-bl239-contributor-hooks.sh"
run_child_suite "tests/test-bl230-workflow-html-lint-surface.sh" \
  "tests/test-bl230-workflow-html-lint-surface.sh"
run_child_suite "tests/test-check-phase-gate.sh" "tests/test-check-phase-gate.sh"

# BL-214 — the gate stalled its own next run. create_gate_snapshot writes into
# docs/snapshots/ at PASS time and BL-082's scoped porcelain did not exclude it,
# so a fully PASSING gate run left `?? docs/snapshots/` behind and the next run
# reported the Phase 3 summary STALE. The fix is one pathspec in TWO sync
# siblings (`# BL-214-SNAPSHOT-EXCLUDE` in _cpg_scoped_dirty and
# _p3_scoped_dirty), and B1 makes "kept textually identical" a checked property
# by comparing the two bodies byte-for-byte. Dual-direction, both files, four
# mutants built and run: remove the pathspec from any ONE of the four call sites
# -> snapshot-only dirt stales again -> B2 RED while B3 (real dirt) stays green,
# which is what shows the mutant broke the fix and not the predicate. Never
# executes the init script -> both lanes.
run_child_suite "tests/test-bl214-gate-snapshot-staleness.sh" \
  "tests/test-bl214-gate-snapshot-staleness.sh"
run_child_suite "tests/test-check-phase-gate-poc-block-contract.sh" \
  "tests/test-check-phase-gate-poc-block-contract.sh"
run_child_suite "tests/test-check-phase-gate-counter-sanitizer.sh" \
  "tests/test-check-phase-gate-counter-sanitizer.sh"
run_child_suite "tests/test-gate-principles.sh" "tests/test-gate-principles.sh"
run_child_suite "tests/test-filesystem-gate-install.sh" "tests/test-filesystem-gate-install.sh"
run_child_suite "tests/test-bl174-gitignore-backfill.sh" "tests/test-bl174-gitignore-backfill.sh"

# Enforcement-level family.
run_child_suite "tests/test-enforcement-level-lib.sh" "tests/test-enforcement-level-lib.sh"
run_child_suite "tests/test-enforcement-level-init.sh" "tests/test-enforcement-level-init.sh"
run_child_suite "tests/test-enforcement-level-reconfigure.sh" \
  "tests/test-enforcement-level-reconfigure.sh"
# BL-180: the INTERACTIVE birth site. Everything above this pair covers the
# --non-interactive arm only, which is why an interactively scaffolded project
# shipped with enforcement_level="" and no filesystem gate.
#   * -interactive-enforcement.sh — fast, pty-free pin of the RESOLVED level,
#     read off dry_run_summary's `# BL-180-DRYRUN-ENFORCEMENT` stdout line.
#   * -interactive-scaffold-pty.sh — the real end-to-end scaffold over a pty
#     (manifest + .git/hooks/framework-gate.sh on disk). Aggregator-ONLY: it
#     invokes init.sh for a full create_project, so it must NOT be added to
#     the .github/workflows/tests.yml unit lane. LOUD-SKIPS (rc=0, printed
#     reason) when neither expect nor script is installed.
run_child_suite "tests/test-bl180-interactive-enforcement.sh" \
  "tests/test-bl180-interactive-enforcement.sh"
# Output is INSPECTED, not just captured, for this one — so it is deliberately
# NOT routed through run_child_suite. Its LOUD SKIP (no expect and no script on
# PATH) is an rc=0 outcome, and run_child_suite prints nothing at all on rc=0,
# which would render the skip indistinguishable from a genuine 10/10 pass —
# turning a documented skip back into the silent-success class this test exists
# to close. BL-184 fixed the FAILURE side of the delegate contract; this site
# needs the SUCCESS side branched on, so it keeps its own capture and surfaces
# the skip in the suite line.
#
# NOT SUITE_SKIP_AGGREGATORS-gated, unlike the five real-scaffold siblings above
# — a deliberate exception (verifier finding R-WPA-1, 2026-07-26). The `core`
# shard is the ONLY CI shard that reaches this delegate (`aggregators` runs four
# explicitly named files), so gating it here would leave the sole check that
# catches a HOLLOW strict gate executing in zero CI lanes. The .github/workflows
# `full` job installs `expect` so the supported driver is present rather than
# the best-effort script(1) fallback. The fixture's own
# # BL-180-PTY-INTERACTIVE-ENV unsets CI/SOIF_NONINTERACTIVE (a pty does NOT
# defeat those two guards in helpers-core.sh::prompt_input) and its T0a refuses
# to spawn init.sh at all if that ever stops taking.
bl180_pty_out=""
bl180_pty_rc=0
bl180_pty_out="$(bash "$SCRIPT_DIR/tests/test-bl180-interactive-scaffold-pty.sh" 2>&1)" || bl180_pty_rc=$?
if [ "$bl180_pty_rc" -eq 0 ]; then
  case "$bl180_pty_out" in
    *"SKIPPED: no pty driver"*)
      pass "tests/test-bl180-interactive-scaffold-pty.sh — SKIPPED (no expect/script on PATH; install expect to exercise the real interactive scaffold)" ;;
    *)
      pass "tests/test-bl180-interactive-scaffold-pty.sh" ;;
  esac
else
  fail "tests/test-bl180-interactive-scaffold-pty.sh FAILED (run for details)"
fi
# --- BL-035 wiring B: init/upgrade ---
# ================================================================
# Registers the init-family and upgrade-family orphan tests that were
# parked on scripts/lint-tests-registered.sh::KNOWN_ORPHANS_PENDING_BL035
# (running ZERO times). Same BL-034 delegate discipline: each test invoked
# once, rc captured, contributes to pass()/fail(); no `|| true` wraps.
#
# Dispositions applied in this wiring pass (see the BL-035 orphan-triage
# report, 2026-07-06):
#   • DELETE   test-init-other-host-attestation.sh — fully superseded by the
#              already-registered test-init-fail-status-propagation.sh (same
#              --git-host other push-fail fixture + BL-064/BL-024 invariants);
#              its T2 dup'd init-non-interactive N9. File + bridge entry removed.
#   • RELOCATE test-github-free-tier-403.sh → tests/host-drivers/
#              github-free-tier-403.test.sh so tests/host-drivers/run-all.sh's
#              *.test.sh glob registers it (NOT this aggregator).
#   • MERGE    test-upgrade-personal-to-sponsored-poc.sh — unique T1
#              (personal→sponsored_poc R3-A guard + phase-state transition)
#              folded into tests/edge-cases-scripts.sh as E58b; T2/T3 dropped as
#              dups of E27/E60. File + bridge entry removed.
#   • DECOMPOSE test-upgrade-paths.sh — trimmed to its unique T4 (BL-004 flat→
#              per-host CI migration) / T5 (vendored-skills + private-poc +
#              manifesto) / T6 (POC-strip); the T1/T2/T3 tier-transition cases
#              were dropped as dups of tests/upgrade-path-tests.sh.
#   • N7 fix   test-init-non-interactive.sh N7 asserted personal+production →
#              exit 1, but the current product correctly ACCEPTS that combo
#              (production is valid for personal, baseline §2.5). N7 now pins
#              the actually-rejected personal+sponsored_poc combo → exit 1.
section "BL-035 wiring B: init family"
run_child_suite "tests/test-init-atomic-finalize.sh" \
  "tests/test-init-atomic-finalize.sh (code-init-sh-6 atomic-finalize, 8/8)"
run_child_suite "tests/test-init-no-remote-creation.sh" "tests/test-init-no-remote-creation.sh"
run_child_suite "tests/test-init-schema-phase-gate.sh" "tests/test-init-schema-phase-gate.sh"
run_child_suite "tests/test-vendored-skills-install.sh" "tests/test-vendored-skills-install.sh"
# N7 fix landed in this test (personal+sponsored_poc, not personal+production).
run_child_suite "tests/test-init-non-interactive.sh" \
  "tests/test-init-non-interactive.sh (BL-016 --non-interactive validation, 29/29)"

section "BL-035 wiring B: upgrade family"
run_child_suite "tests/test-upgrade-non-interactive.sh" "tests/test-upgrade-non-interactive.sh"
run_child_suite "tests/test-upgrade-bl030-backfill.sh" "tests/test-upgrade-bl030-backfill.sh"
run_child_suite "tests/test-upgrade-to-production-preconditions.sh" \
  "tests/test-upgrade-to-production-preconditions.sh"
run_child_suite "tests/test-upgrade-to-production-warn.sh" \
  "tests/test-upgrade-to-production-warn.sh"
run_child_suite "tests/test-verify-install-bl030-coverage.sh" \
  "tests/test-verify-install-bl030-coverage.sh"
# DECOMPOSED: only the unique T4 (BL-004 CI migration) / T5 (vendored-skills,
# private-poc, manifesto) / T6 (POC-strip) cases remain; T1/T2/T3 tier-transition
# cases were dropped as dups of tests/upgrade-path-tests.sh.
run_child_suite "tests/test-upgrade-paths.sh" \
  "tests/test-upgrade-paths.sh (unique T4/T5/T6 after BL-035 decompose, 16/16)"

# ================================================================
# TEST 1: RESOLVER MATRIX — ALL COMBINATIONS
# ================================================================
section "TEST 1: Resolver Matrix — All Platform × Language × Track Combinations"

PLATFORMS=(web mobile desktop)
LANGUAGES=(typescript python rust go csharp dart kotlin java swift)
TRACKS=(light standard full)
DEV_OS="darwin"  # Current machine
RESOLVER="$SCRIPT_DIR/scripts/resolve-tools.sh"
MATRIX_DIR="$SCRIPT_DIR/templates/tool-matrix"

# BL-045 (2026-06-29): parallelize the 81-cell matrix walk via xargs -P.
# Each cell forks `bash scripts/resolve-tools.sh` (cold-start + matrix
# re-read); serial walk previously took ~240 s on a warm Mac. With N=8
# workers, wall-clock drops to ~30-60 s while preserving per-cell pass/fail
# semantics. Race-free aggregation: each cell writes "STATUS<TAB>MESSAGE"
# to a per-cell file; the main shell replays them in deterministic order
# via pass()/fail() so PASS/FAIL counters and RESULTS string mutations
# remain single-writer. Set TEST_1_PARALLEL=0 to force the original
# serial code path (kept for correctness diff during the BL-045 ship).
TEST_1_PARALLEL="${TEST_1_PARALLEL:-8}"

# Per-cell worker. Writes "STATUS\tMESSAGE\n" to $1/<platform>__<language>__<track>.status.
# Always exits 0 so xargs does not abort the batch on resolver failures (those
# are recorded as FAIL via the status file and replayed by the main shell).
_test1_run_cell() {
  local tmpdir="$1" resolver="$2" matrix_dir="$3" dev_os="$4"
  local platform="$5" language="$6" track="$7"
  local outfile="$tmpdir/${platform}__${language}__${track}.status"
  local output null_count auto manual installed deferred

  if ! output=$(bash "$resolver" \
      --dev-os "$dev_os" \
      --platform "$platform" \
      --language "$language" \
      --track "$track" \
      --phase 2 \
      --matrix-dir "$matrix_dir" 2>/dev/null); then
    printf 'FAIL\tResolver failed: %s/%s/%s\n' "$platform" "$language" "$track" > "$outfile"
    return 0
  fi

  if printf '%s' "$output" | jq -e '.auto_install and .manual_install and .already_installed and .deferred' >/dev/null 2>&1; then
    null_count=$(printf '%s' "$output" | jq '[(.auto_install + .manual_install + .already_installed + .deferred)[] | select(.name == "null" or .name == null)] | length')
    if [ "${null_count:-0}" -gt 0 ]; then
      printf 'FAIL\tResolver has %s null-named entries: %s/%s/%s\n' "$null_count" "$platform" "$language" "$track" > "$outfile"
    else
      auto=$(printf '%s' "$output" | jq '.auto_install | length')
      manual=$(printf '%s' "$output" | jq '.manual_install | length')
      installed=$(printf '%s' "$output" | jq '.already_installed | length')
      deferred=$(printf '%s' "$output" | jq '.deferred | length')
      printf 'PASS\tResolver OK: %s/%s/%s (auto:%s manual:%s installed:%s deferred:%s)\n' \
        "$platform" "$language" "$track" "$auto" "$manual" "$installed" "$deferred" > "$outfile"
    fi
  else
    printf 'FAIL\tResolver output missing buckets: %s/%s/%s\n' "$platform" "$language" "$track" > "$outfile"
  fi
  return 0
}
export -f _test1_run_cell

_test1_tmpdir=$(mktemp -d)
_test1_total=$(( ${#PLATFORMS[@]} * ${#LANGUAGES[@]} * ${#TRACKS[@]} ))

echo ""
if [ "$TEST_1_PARALLEL" = "0" ]; then
  echo "Testing $_test1_total combinations (serial: TEST_1_PARALLEL=0)..."
else
  echo "Testing $_test1_total combinations (parallel: TEST_1_PARALLEL=$TEST_1_PARALLEL)..."
fi
echo ""

_test1_start=$(date +%s)

# Build the cell list (one "platform language track" per line for xargs -L 1).
_test1_cells=""
for platform in "${PLATFORMS[@]}"; do
  for language in "${LANGUAGES[@]}"; do
    for track in "${TRACKS[@]}"; do
      _test1_cells+="$platform $language $track"$'\n'
    done
  done
done

if [ "$TEST_1_PARALLEL" = "0" ]; then
  # Original serial code path (kept for correctness diff against the parallel walk).
  while IFS=' ' read -r _p _l _t; do
    [ -z "$_p" ] && continue
    _test1_run_cell "$_test1_tmpdir" "$RESOLVER" "$MATRIX_DIR" "$DEV_OS" "$_p" "$_l" "$_t"
  done <<< "$_test1_cells"
else
  # Parallel walk. xargs -L 1 reads one "platform language track" line per
  # invocation, splits on whitespace, and appends those 3 fields after the
  # 4 trailing args, so the child bash sees:
  #   $0=_  $1=tmpdir  $2=resolver  $3=matrix_dir  $4=dev_os  $5=platform  $6=language  $7=track
  # which matches _test1_run_cell's positional signature.
  #
  # We tolerate xargs exit 123 (any sub-bash returned 1-125) so a flaky cell
  # cannot abort the batch under `set -e` — per-cell failures are already
  # recorded in the .status files and replayed below.
  printf '%s' "$_test1_cells" | xargs -P "$TEST_1_PARALLEL" -L 1 bash -c \
    '_test1_run_cell "$@"' _ "$_test1_tmpdir" "$RESOLVER" "$MATRIX_DIR" "$DEV_OS" \
    || _test1_xargs_rc=$?
  if [ "${_test1_xargs_rc:-0}" -ne 0 ] && [ "${_test1_xargs_rc:-0}" -ne 123 ]; then
    fail "TEST 1: xargs aborted with rc=$_test1_xargs_rc (workers may have been killed)"
  fi
fi

# Replay results in deterministic order so log diff stays stable between
# serial and parallel runs.
_test1_seen=0
for platform in "${PLATFORMS[@]}"; do
  for language in "${LANGUAGES[@]}"; do
    for track in "${TRACKS[@]}"; do
      _test1_outfile="$_test1_tmpdir/${platform}__${language}__${track}.status"
      if [ ! -s "$_test1_outfile" ]; then
        fail "Resolver cell produced no output: $platform/$language/$track"
        continue
      fi
      _test1_status=$(cut -f1 < "$_test1_outfile")
      _test1_message=$(cut -f2- < "$_test1_outfile")
      case "$_test1_status" in
        PASS) pass "$_test1_message" ;;
        FAIL) fail "$_test1_message" ;;
        *)    fail "Resolver cell unknown status ($_test1_status): $platform/$language/$track" ;;
      esac
      _test1_seen=$(( _test1_seen + 1 ))
    done
  done
done

_test1_end=$(date +%s)
echo ""
echo "  TEST 1 wall-clock: $(( _test1_end - _test1_start ))s ($_test1_seen/$_test1_total cells)"

rm -rf "$_test1_tmpdir"
unset _test1_tmpdir _test1_cells _test1_start _test1_end _test1_seen _test1_total _test1_outfile _test1_status _test1_message _test1_xargs_rc
unset -f _test1_run_cell

# ================================================================
# TEST 2: RESOLVER FILTERING CORRECTNESS
# ================================================================
section "TEST 2: Resolver Filtering Logic"

echo ""

# 2a: Phase filtering — Phase 2 should defer Phase 3+ tools
output_p2=$(bash "$RESOLVER" --dev-os darwin --platform web --language typescript --track standard --phase 2 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
deferred_p2=$(echo "$output_p2" | jq '.deferred | length')
if [ "$deferred_p2" -gt 0 ]; then
  pass "Phase filtering: Phase 2 defers $deferred_p2 tools"
else
  fail "Phase filtering: Phase 2 should defer tools but got 0"
fi

# 2b: Phase 4 should defer nothing
output_p4=$(bash "$RESOLVER" --dev-os darwin --platform web --language typescript --track standard --phase 4 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
deferred_p4=$(echo "$output_p4" | jq '.deferred | length')
if [ "$deferred_p4" -eq 0 ]; then
  pass "Phase filtering: Phase 4 defers 0 tools"
else
  fail "Phase filtering: Phase 4 should defer 0 but got $deferred_p4"
fi

# 2c: Track filtering — Light track should NOT have k6
output_light=$(bash "$RESOLVER" --dev-os darwin --platform web --language typescript --track light --phase 4 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
has_k6_light=$(echo "$output_light" | jq '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | index("k6")')
if [ "$has_k6_light" = "null" ]; then
  pass "Track filtering: Light track excludes k6"
else
  fail "Track filtering: Light track should exclude k6 but found it"
fi

# 2d: Full track SHOULD have k6
output_full=$(bash "$RESOLVER" --dev-os darwin --platform web --language typescript --track full --phase 4 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
has_k6_full=$(echo "$output_full" | jq '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | index("k6")')
if [ "$has_k6_full" != "null" ]; then
  pass "Track filtering: Full track includes k6"
else
  fail "Track filtering: Full track should include k6 but didn't find it"
fi

# 2e: Language filtering — TypeScript gets license-checker, NOT pip-licenses
output_ts=$(bash "$RESOLVER" --dev-os darwin --platform web --language typescript --track standard --phase 4 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
all_ts=$(echo "$output_ts" | jq -r '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | join(",")')
if echo "$all_ts" | grep -q "license-checker"; then
  pass "Language filtering: TypeScript gets license-checker"
else
  fail "Language filtering: TypeScript should get license-checker"
fi
if echo "$all_ts" | grep -q "pip-licenses"; then
  fail "Language filtering: TypeScript should NOT get pip-licenses"
else
  pass "Language filtering: TypeScript excludes pip-licenses"
fi

# 2f: Python gets pip-licenses, NOT license-checker (on web)
output_py=$(bash "$RESOLVER" --dev-os darwin --platform web --language python --track standard --phase 4 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
all_py=$(echo "$output_py" | jq -r '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | join(",")')
if echo "$all_py" | grep -q "pip-licenses"; then
  pass "Language filtering: Python gets pip-licenses"
else
  fail "Language filtering: Python should get pip-licenses"
fi
if echo "$all_py" | grep -q "license-checker"; then
  fail "Language filtering: Python should NOT get license-checker on web"
else
  pass "Language filtering: Python excludes license-checker on web"
fi

# 2g: Mobile platform includes EAS CLI for TypeScript
output_mob_ts=$(bash "$RESOLVER" --dev-os darwin --platform mobile --language typescript --track standard --phase 2 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
all_mob_ts=$(echo "$output_mob_ts" | jq -r '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | join(",")')
if echo "$all_mob_ts" | grep -q "EAS CLI"; then
  pass "Platform filtering: Mobile/TypeScript includes EAS CLI"
else
  fail "Platform filtering: Mobile/TypeScript should include EAS CLI"
fi

# 2h: Desktop platform includes Xcode Command Line Tools on darwin
output_desk=$(bash "$RESOLVER" --dev-os darwin --platform desktop --language typescript --track standard --phase 2 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
all_desk=$(echo "$output_desk" | jq -r '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | join(",")')
if echo "$all_desk" | grep -q "Xcode"; then
  pass "Platform filtering: Desktop/darwin includes Xcode tools"
else
  fail "Platform filtering: Desktop/darwin should include Xcode tools"
fi

# 2i: Desktop/Rust includes Tauri CLI
output_desk_rs=$(bash "$RESOLVER" --dev-os darwin --platform desktop --language rust --track standard --phase 2 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
all_desk_rs=$(echo "$output_desk_rs" | jq -r '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | join(",")')
if echo "$all_desk_rs" | grep -q "Tauri CLI"; then
  pass "Platform filtering: Desktop/Rust includes Tauri CLI"
else
  fail "Platform filtering: Desktop/Rust should include Tauri CLI"
fi

# 2j: Superpowers is always offered
for p in web mobile desktop; do
  sp_output=$(bash "$RESOLVER" --dev-os darwin --platform "$p" --language typescript --track standard --phase 2 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
  sp_names=$(echo "$sp_output" | jq -r '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | join(",")')
  if echo "$sp_names" | grep -q "Superpowers"; then
    pass "Superpowers offered: $p platform"
  else
    fail "Superpowers NOT offered: $p platform"
  fi
done

# 2k: Context7 MCP is always offered
for p in web mobile desktop; do
  c7_output=$(bash "$RESOLVER" --dev-os darwin --platform "$p" --language typescript --track standard --phase 2 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
  c7_names=$(echo "$c7_output" | jq -r '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | join(",")')
  if echo "$c7_names" | grep -q "Context7"; then
    pass "Context7 MCP offered: $p platform"
  else
    fail "Context7 MCP NOT offered: $p platform"
  fi
done

# 2l: Qdrant MCP is always offered
for p in web mobile desktop; do
  qd_output=$(bash "$RESOLVER" --dev-os darwin --platform "$p" --language typescript --track standard --phase 2 --matrix-dir "$MATRIX_DIR" 2>/dev/null)
  qd_names=$(echo "$qd_output" | jq -r '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | join(",")')
  if echo "$qd_names" | grep -q "Qdrant"; then
    pass "Qdrant MCP offered: $p platform"
  else
    fail "Qdrant MCP NOT offered: $p platform"
  fi
done

# ================================================================
# TEST 3: RESOLVER WITH USER PREFERENCES (substitutions, skips, additions)
# ================================================================
section "TEST 3: User Preferences — Substitutions, Skips, Additions"

echo ""

PREFS_DIR=$(mktemp -d)

# 3a: Substitution — replace Semgrep with SonarQube
cat > "$PREFS_DIR/sub-prefs.json" << 'EOF'
{
  "schema_version": "1.0",
  "resolved_at": "2026-04-03",
  "context": {"dev_os": "darwin", "platform": "web", "language": "typescript", "track": "standard"},
  "substitutions": {
    "SAST Scanner": {
      "default": "Semgrep",
      "selected": "SonarQube",
      "check_command": "command -v sonar-scanner"
    }
  },
  "additions": [],
  "skipped": [],
  "installed": {}
}
EOF

sub_output=$(bash "$RESOLVER" --dev-os darwin --platform web --language typescript --track standard --phase 2 --matrix-dir "$MATRIX_DIR" --tool-prefs "$PREFS_DIR/sub-prefs.json" 2>/dev/null)
sub_names=$(echo "$sub_output" | jq -r '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | join(",")')
if echo "$sub_names" | grep -q "SonarQube"; then
  pass "Substitution: Semgrep replaced by SonarQube in output"
else
  fail "Substitution: SonarQube not found after substituting Semgrep"
fi
if echo "$sub_names" | grep -q "Semgrep"; then
  fail "Substitution: Semgrep should be gone after substitution"
else
  pass "Substitution: Semgrep correctly removed"
fi

# 3b: Skip — skip Qdrant MCP
cat > "$PREFS_DIR/skip-prefs.json" << 'EOF'
{
  "schema_version": "1.0",
  "resolved_at": "2026-04-03",
  "context": {"dev_os": "darwin", "platform": "web", "language": "typescript", "track": "standard"},
  "substitutions": {},
  "additions": [],
  "skipped": [{"name": "Qdrant MCP", "category": "mcp_server", "reason": "Not needed"}],
  "installed": {}
}
EOF

skip_output=$(bash "$RESOLVER" --dev-os darwin --platform web --language typescript --track standard --phase 2 --matrix-dir "$MATRIX_DIR" --tool-prefs "$PREFS_DIR/skip-prefs.json" 2>/dev/null)
skip_names=$(echo "$skip_output" | jq -r '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | join(",")')
if echo "$skip_names" | grep -q "Qdrant"; then
  fail "Skip: Qdrant MCP should be removed when skipped"
else
  pass "Skip: Qdrant MCP correctly excluded"
fi

# 3c: Additions — add custom tool (Biome)
cat > "$PREFS_DIR/add-prefs.json" << 'EOF'
{
  "schema_version": "1.0",
  "resolved_at": "2026-04-03",
  "context": {"dev_os": "darwin", "platform": "web", "language": "typescript", "track": "standard"},
  "substitutions": {},
  "additions": [
    {"name": "Biome", "category": "Linter", "check_command": "command -v biome", "description": "All-in-one linter"}
  ],
  "skipped": [],
  "installed": {}
}
EOF

add_output=$(bash "$RESOLVER" --dev-os darwin --platform web --language typescript --track standard --phase 2 --matrix-dir "$MATRIX_DIR" --tool-prefs "$PREFS_DIR/add-prefs.json" 2>/dev/null)
add_names=$(echo "$add_output" | jq -r '[(.auto_install + .manual_install + .already_installed + .deferred)[] | .name] | join(",")')
if echo "$add_names" | grep -q "Biome"; then
  pass "Addition: Custom tool Biome appears in output"
else
  fail "Addition: Custom tool Biome not found in output"
fi

rm -rf "$PREFS_DIR"

# ================================================================
# TEST 4: SIMULATED PROJECT CREATION
# ================================================================
section "TEST 4: Simulated Project Structure Verification"

echo ""
echo "Note: Full interactive init.sh requires terminal input. Testing"
echo "project structure by simulating what init.sh creates for each combo."
echo ""

# Test matrix: representative combinations
declare -a TEST_RUNS=(
  "web:typescript:standard:personal"
  "mobile:dart:light:personal"
  "desktop:rust:full:organizational"
  "web:python:light:personal"
  "mobile:typescript:standard:personal"
  "desktop:csharp:standard:organizational"
  "mobile:swift:standard:personal"
)

# === FIXTURE SANITY CHECK (BL-044) ===
# Per-host template layout (`templates/pipelines/{ci,release}/<host>/...`)
# was introduced by the host-subdir migration. TEST 4 simulates a GitHub
# host (writes to `.github/workflows/`), so it must source from
# `templates/pipelines/{ci,release}/github/`. If a future move relocates
# those templates again, the silent `[ -f ... ]` cp guards downstream
# would no-op without surfacing the breakage (the original BL-044 bug) —
# fail fast here so a future regression does not silently re-break TEST 4.
#
# Scope: GitHub-only — TEST_RUNS does not parameterize host. Adding
# gitlab/bitbucket coverage is BL-053 follow-up.
test4_missing_fixtures=""
for run in "${TEST_RUNS[@]}"; do
  IFS=':' read -r t_platform_pf t_language_pf _t_track _t_deployment <<< "$run"
  case "$t_language_pf" in
    typescript|javascript) ci_tpl_pf="typescript.yml" ;;
    kotlin) ci_tpl_pf="kotlin.yml" ;;
    java) ci_tpl_pf="java.yml" ;;
    *) ci_tpl_pf="${t_language_pf}.yml" ;;
  esac
  [ -f "$SCRIPT_DIR/templates/pipelines/ci/github/$ci_tpl_pf" ] || \
    test4_missing_fixtures+="    - templates/pipelines/ci/github/$ci_tpl_pf"$'\n'
  [ -f "$SCRIPT_DIR/templates/pipelines/release/github/${t_platform_pf}.yml" ] || \
    test4_missing_fixtures+="    - templates/pipelines/release/github/${t_platform_pf}.yml"$'\n'
done
if [ -n "$test4_missing_fixtures" ]; then
  fail "TEST 4 fixture missing — required GitHub-host templates not found (cannot exercise the templating contract):"
  printf '%s' "$test4_missing_fixtures"
else
  pass "TEST 4 fixture sanity check (GitHub-host CI + release templates present for all 7 combos)"
fi

# === BUILD SHARED FIXTURE SCAFFOLD ONCE (BL-053) ===
# Pre-refactor, each of the 7 combos independently paid the full
# mkdir + cp*13 + chmod + git init cost — ~90% identical across combos.
# Only these files actually diverge per combo:
#   - .claude/phase-state.json      (project name, track, deployment, poc_mode)
#   - .claude/tool-preferences.json (resolver output for that combo)
#   - .github/workflows/ci.yml      (language-specific)
#   - .github/workflows/release.yml (platform-specific)
#   - docs/platform-modules/<t_platform>.md (platform-specific)
#   - PROJECT_INTAKE.md             (appends per-combo tooling section)
# Build the identical scaffold once, then `cp -R fixture/. project/` per
# combo and mutate only the divergent files. Source: BL-053 in
# Reports/2026-06-28-step4-dead-code-perf-eval.md §7 ROI #9 — fixture
# reuse targets the 30-40s waste from N repeated setup cycles.
#
# Cleanup: fixture template lives inside $TEST_DIR (already rm -rf'd
# at end of suite), and is also removed at the end of the TEST 4 loop
# so $TEST_DIR only contains the 7 simulated project dirs when TEST 5+
# reach into it.
TEST4_FIXTURE="$TEST_DIR/_test4_fixture_template"
mkdir -p "$TEST4_FIXTURE"/{docs/reference,docs/platform-modules,docs/test-results,.claude,.github/workflows,scripts/lib,templates/intake-suggestions,templates/tool-matrix,evaluation-prompts/Projects}

cp "$SCRIPT_DIR/docs/builders-guide.md" "$TEST4_FIXTURE/docs/reference/" 2>/dev/null || true
cp "$SCRIPT_DIR/docs/governance-framework.md" "$TEST4_FIXTURE/docs/reference/" 2>/dev/null || true
cp "$SCRIPT_DIR/templates/project-intake.md" "$TEST4_FIXTURE/PROJECT_INTAKE.md"
# BL-136: ship the full BL-046 helpers trio, mirroring init.sh's scaffold
# (the `# BL-046: helpers.sh split` copy block in init.sh). check-phase-gate.sh
# (run bare by TEST 5) sources
# lib/helpers-core.sh directly; under its `set -euo pipefail` a missing
# helpers-core.sh aborts the script BEFORE the "Phase Gate Consistency
# Check" header, tripping TEST 5's "Phase gate script failed to run". The
# pre-BL-136 fixture copied only helpers.sh (the pre-split, self-contained
# world). helpers-full.sh is included too so the helpers.sh shim's own
# `source helpers-full.sh` resolves for any script that loads the shim.
cp "$SCRIPT_DIR/scripts/lib/helpers.sh"      "$TEST4_FIXTURE/scripts/lib/"
cp "$SCRIPT_DIR/scripts/lib/helpers-core.sh" "$TEST4_FIXTURE/scripts/lib/"
cp "$SCRIPT_DIR/scripts/lib/helpers-full.sh" "$TEST4_FIXTURE/scripts/lib/"
cp "$SCRIPT_DIR/scripts/resolve-tools.sh" "$TEST4_FIXTURE/scripts/"
cp "$SCRIPT_DIR/scripts/check-phase-gate.sh" "$TEST4_FIXTURE/scripts/"
cp "$SCRIPT_DIR/scripts/validate.sh" "$TEST4_FIXTURE/scripts/"
cp "$SCRIPT_DIR/scripts/resume.sh" "$TEST4_FIXTURE/scripts/"
cp "$SCRIPT_DIR/scripts/intake-wizard.sh" "$TEST4_FIXTURE/scripts/"
chmod +x "$TEST4_FIXTURE/scripts/"*.sh
cp "$SCRIPT_DIR/templates/tool-matrix/"*.json "$TEST4_FIXTURE/templates/tool-matrix/"
cp "$SCRIPT_DIR/templates/intake-suggestions/"*.json "$TEST4_FIXTURE/templates/intake-suggestions/" 2>/dev/null || true

# APPROVAL_LOG.md is byte-identical across combos (no interpolation),
# so it lives in the fixture template.
cat > "$TEST4_FIXTURE/APPROVAL_LOG.md" << 'LOGEOF'
# Approval Log

## Phase 0 → Phase 1
**Date:**
**Reviewer:**
LOGEOF

# Git init once — nothing under TEST 4 asserts git state directly, but
# we retain the invariant that each simulated project appears
# git-initialized (as init.sh would leave it) so downstream tests (e.g.
# TEST 5's check-phase-gate) see a repo, not a bare cwd.
(cd "$TEST4_FIXTURE" && git init -q)

for run in "${TEST_RUNS[@]}"; do
  IFS=':' read -r t_platform t_language t_track t_deployment <<< "$run"
  label="$t_platform/$t_language/$t_track/$t_deployment"
  project_name="test-${t_platform}-${t_language}"
  project_dir="$TEST_DIR/$project_name"

  echo -e "\n${CYAN}--- Simulating: $label ---${NC}"

  # Copy the shared scaffold (docs, scripts, tool-matrix, intake
  # suggestions, APPROVAL_LOG.md, .git), then mutate the per-combo
  # diff below. `cp -R fixture/. project/` copies contents (including
  # hidden entries like .git and .claude) into project_dir; on macOS
  # (BSD cp) and GNU cp this preserves mode bits, so the +x we set on
  # the fixture's scripts propagates without a per-combo chmod.
  mkdir -p "$project_dir"
  cp -R "$TEST4_FIXTURE"/. "$project_dir"/

  # === PER-COMBO DIFF STARTS HERE ===
  # Platform module (only the combo's platform is asserted; the
  # fixture is intentionally left empty so a skipped copy trips the
  # downstream `Platform module missing` fail).
  [ -f "$SCRIPT_DIR/docs/platform-modules/${t_platform}.md" ] && cp "$SCRIPT_DIR/docs/platform-modules/${t_platform}.md" "$project_dir/docs/platform-modules/"

  # Determine CI template
  case "$t_language" in
    typescript|javascript) ci_tpl="typescript.yml" ;;
    kotlin) ci_tpl="kotlin.yml" ;;
    java) ci_tpl="java.yml" ;;
    *) ci_tpl="${t_language}.yml" ;;
  esac
  # BL-044: Host-aware template layout. TEST 4 simulates a GitHub host
  # (writes to `.github/workflows/`), so source from the `github/` subdir.
  # The flat `templates/pipelines/ci/*.yml` paths predate the host-subdir
  # migration and now never exist — these guards silently no-op'd, which
  # let the downstream `File missing (...): .github/workflows/ci.yml`
  # assertion fail on every combo. Fixture sanity check above guards
  # against the next migration breaking these silently.
  [ -f "$SCRIPT_DIR/templates/pipelines/ci/github/$ci_tpl" ] && cp "$SCRIPT_DIR/templates/pipelines/ci/github/$ci_tpl" "$project_dir/.github/workflows/ci.yml"
  [ -f "$SCRIPT_DIR/templates/pipelines/release/github/${t_platform}.yml" ] && cp "$SCRIPT_DIR/templates/pipelines/release/github/${t_platform}.yml" "$project_dir/.github/workflows/release.yml"

  # NOTE: `git init` and `APPROVAL_LOG.md` were per-combo before the
  # BL-053 fixture-sharing refactor. Both now live in $TEST4_FIXTURE
  # and arrive via the `cp -R` above — do not re-add them here.

  # Create phase-state.json mirroring init.sh's actual schema
  # (init.sh:1601-1616). Audit tests-full-known-bugs-1: the prior
  # heredoc was schema-drifted (missing framework_version, track,
  # deployment, poc_mode, compliance_ready; gates fields flat instead
  # of nested) — letting schema regressions in init.sh ship undetected.
  case "$t_deployment" in
    organizational) poc_json='"sponsored_poc"' ;;
    *)              poc_json='null' ;;
  esac
  cat > "$project_dir/.claude/phase-state.json" << PHASEOF
{
  "project": "$project_name",
  "framework_version": "1.0",
  "current_phase": 0,
  "track": "$t_track",
  "deployment": "$t_deployment",
  "poc_mode": $poc_json,
  "compliance_ready": false,
  "gates": {
    "phase_0_to_1": null,
    "phase_1_to_2": null,
    "phase_3_to_4": null
  }
}
PHASEOF

  # Assert the schema matches init.sh's canonical shape so a regression
  # in either side is caught.
  for key in project framework_version current_phase track deployment poc_mode compliance_ready gates; do
    if jq -e "has(\"$key\")" "$project_dir/.claude/phase-state.json" >/dev/null 2>&1; then
      pass "phase-state.json has '$key' ($label)"
    else
      fail "phase-state.json missing '$key' ($label)"
    fi
  done
  for gate in phase_0_to_1 phase_1_to_2 phase_3_to_4; do
    if jq -e ".gates | has(\"$gate\")" "$project_dir/.claude/phase-state.json" >/dev/null 2>&1; then
      pass "phase-state.json gates.$gate present ($label)"
    else
      fail "phase-state.json gates.$gate missing ($label)"
    fi
  done

  # APPROVAL_LOG.md now lives in $TEST4_FIXTURE (BL-053) and arrives
  # via `cp -R`. Do not re-write it here — a per-combo re-emit would
  # mask fixture-sharing regressions and negate the reuse win.

  # Run resolver and write tool-preferences.json
  dev_os="darwin"
  resolver_output=$(bash "$SCRIPT_DIR/scripts/resolve-tools.sh" \
    --dev-os "$dev_os" --platform "$t_platform" --language "$t_language" \
    --track "$t_track" --phase 2 --matrix-dir "$SCRIPT_DIR/templates/tool-matrix" 2>/dev/null) || resolver_output=""

  if [ -n "$resolver_output" ]; then
    # Write tool-preferences.json
    today=$(date +%Y-%m-%d)
    installed_phase_0=$(echo "$resolver_output" | jq '[.already_installed[] | select(.category == "version_control" or .category == "json_processor" or .category == "runtime" or .category == "containerization" or .category == "commit_signing") | .name]')
    installed_phase_1=$(echo "$resolver_output" | jq '[.already_installed[] | select(.category != "version_control" and .category != "json_processor" and .category != "containerization" and .category != "commit_signing") | .name]')

    jq -n \
      --arg version "1.0" --arg date "$today" --arg dev_os "$dev_os" \
      --arg platform "$t_platform" --arg language "$t_language" --arg track "$t_track" \
      --argjson phase_0 "$installed_phase_0" --argjson phase_1 "$installed_phase_1" \
      '{schema_version: $version, resolved_at: $date, context: {dev_os: $dev_os, platform: $platform, language: $language, track: $track}, substitutions: {}, additions: [], skipped: [], installed: {phase_0: $phase_0, phase_1: $phase_1}}' \
      > "$project_dir/.claude/tool-preferences.json"

    # Append tooling summary to intake
    echo "" >> "$project_dir/PROJECT_INTAKE.md"
    echo "## Tooling Configuration" >> "$project_dir/PROJECT_INTAKE.md"
    echo "**Resolved for:** Darwin / $t_platform / $t_language / $t_track track" >> "$project_dir/PROJECT_INTAKE.md"
    echo "" >> "$project_dir/PROJECT_INTAKE.md"
    echo "### Installed" >> "$project_dir/PROJECT_INTAKE.md"
    echo "| Tool | Category | Version |" >> "$project_dir/PROJECT_INTAKE.md"
    echo "|---|---|---|" >> "$project_dir/PROJECT_INTAKE.md"
    echo "$resolver_output" | jq -r '.already_installed[] | "| \(.name) | \(.category) | \(.version) |"' >> "$project_dir/PROJECT_INTAKE.md"
  fi

  # === VERIFICATION ===

  # Check critical files
  for f in PROJECT_INTAKE.md .claude/tool-preferences.json .github/workflows/ci.yml; do
    [ -f "$project_dir/$f" ] && pass "File exists ($label): $f" || fail "File missing ($label): $f"
  done

  # Release pipeline (BL-044: per-host github/ subdir, matching the cp source above)
  if [ -f "$SCRIPT_DIR/templates/pipelines/release/github/${t_platform}.yml" ]; then
    [ -f "$project_dir/.github/workflows/release.yml" ] && pass "Release pipeline: $label" || fail "Release pipeline missing: $label"
  fi

  # Platform module
  if [ -f "$SCRIPT_DIR/docs/platform-modules/${t_platform}.md" ]; then
    [ -f "$project_dir/docs/platform-modules/${t_platform}.md" ] && pass "Platform module: $label" || fail "Platform module missing: $label"
  fi

  # tool-preferences.json correct context
  if [ -f "$project_dir/.claude/tool-preferences.json" ]; then
    tp_platform=$(jq -r '.context.platform' "$project_dir/.claude/tool-preferences.json" 2>/dev/null)
    tp_language=$(jq -r '.context.language' "$project_dir/.claude/tool-preferences.json" 2>/dev/null)
    tp_track=$(jq -r '.context.track' "$project_dir/.claude/tool-preferences.json" 2>/dev/null)
    if [ "$tp_platform" = "$t_platform" ] && [ "$tp_language" = "$t_language" ] && [ "$tp_track" = "$t_track" ]; then
      pass "tool-preferences.json context correct: $label"
    else
      fail "tool-preferences.json context wrong ($tp_platform/$tp_language/$tp_track): $label"
    fi
  fi

  # Tool matrix copied
  local_matrix_count=$(ls "$project_dir/templates/tool-matrix/"*.json 2>/dev/null | wc -l | tr -d ' ')
  [ "$local_matrix_count" -ge 2 ] && pass "Tool matrix ($local_matrix_count files): $label" || fail "Tool matrix incomplete: $label"

  # Resolve-tools.sh executable
  [ -x "$project_dir/scripts/resolve-tools.sh" ] && pass "resolve-tools.sh executable: $label" || fail "resolve-tools.sh not executable: $label"

  # All scripts executable
  for s in validate.sh check-phase-gate.sh resume.sh intake-wizard.sh resolve-tools.sh; do
    [ -x "$project_dir/scripts/$s" ] && pass "Script executable ($label): $s" || fail "Script not executable ($label): $s"
  done

  # Intake has Tooling Configuration
  grep -q "Tooling Configuration" "$project_dir/PROJECT_INTAKE.md" && pass "Intake tooling section: $label" || fail "Intake tooling section missing: $label"
  grep -q "$t_platform" "$project_dir/PROJECT_INTAKE.md" && pass "Intake references platform: $label" || warn "Intake may not reference platform: $label"

  # Intake suggestions copied
  [ -f "$project_dir/templates/intake-suggestions/${t_platform}.json" ] && pass "Intake suggestions: $label" || warn "Intake suggestions missing: $label"

  # Project-local resolver works
  proj_resolve=$(cd "$project_dir" && bash scripts/resolve-tools.sh \
    --dev-os darwin --platform "$t_platform" --language "$t_language" \
    --track "$t_track" --phase 2 --matrix-dir templates/tool-matrix 2>/dev/null) || proj_resolve=""
  if [ -n "$proj_resolve" ] && echo "$proj_resolve" | jq -e '.auto_install' >/dev/null 2>&1; then
    pass "Project-local resolver works: $label"
  else
    fail "Project-local resolver failed: $label"
  fi
done

# BL-053: fixture template served all 7 combos; retire it before TEST 5
# reaches into $TEST_DIR so the scaffold artifact doesn't masquerade as
# a simulated project.
rm -rf "$TEST4_FIXTURE"

# ================================================================
# TEST 5: PHASE GATE TOOL CHECKS
# ================================================================
section "TEST 5: Phase Gate Integration"

echo ""

# Use the first test project
gate_project="$TEST_DIR/test-web-typescript"
if [ -d "$gate_project" ]; then
  # Run check-phase-gate.sh — it should complete (phase 0, no gates to check)
  gate_output=$(cd "$gate_project" && bash scripts/check-phase-gate.sh 2>&1) || true
  if echo "$gate_output" | grep -q "Phase Gate Consistency Check"; then
    pass "Phase gate script runs in created project"
  else
    fail "Phase gate script failed to run"
  fi

  # Verify it mentions tool resolution if tool-preferences.json exists
  if [ -f "$gate_project/.claude/tool-preferences.json" ]; then
    pass "Phase gate can access tool-preferences.json"
  else
    fail "Phase gate: tool-preferences.json missing"
  fi
else
  warn "Skipping phase gate tests — test project not found"
fi

# ================================================================
# TEST 6: PLUGIN, MCP SERVER, AND SKILL DETECTION
# ================================================================
section "TEST 6: Plugin/MCP/Skill Detection on Current Machine"

echo ""

# Check what the resolver detects as installed on this machine
detect_output=$(bash "$RESOLVER" --dev-os darwin --platform web --language typescript --track standard --phase 2 --matrix-dir "$MATRIX_DIR" 2>/dev/null)

# Superpowers
sp_status=$(echo "$detect_output" | jq -r '[(.already_installed)[] | select(.name == "Superpowers")] | length')
if [ "$sp_status" -gt 0 ]; then
  pass "Superpowers plugin: DETECTED as installed"
else
  sp_auto=$(echo "$detect_output" | jq -r '[(.auto_install)[] | select(.name == "Superpowers")] | length')
  if [ "$sp_auto" -gt 0 ]; then
    pass "Superpowers plugin: offered for auto-install"
  else
    fail "Superpowers plugin: not detected and not offered"
  fi
fi

# Context7 MCP
c7_status=$(echo "$detect_output" | jq -r '[(.already_installed)[] | select(.name == "Context7 MCP")] | length')
if [ "$c7_status" -gt 0 ]; then
  pass "Context7 MCP: DETECTED as configured"
else
  c7_auto=$(echo "$detect_output" | jq -r '[(.auto_install)[] | select(.name == "Context7 MCP")] | length')
  if [ "$c7_auto" -gt 0 ]; then
    pass "Context7 MCP: offered for auto-install"
  else
    warn "Context7 MCP: not detected and not offered (may need Node.js)"
  fi
fi

# Qdrant MCP
qd_status=$(echo "$detect_output" | jq -r '[(.already_installed)[] | select(.name == "Qdrant MCP")] | length')
if [ "$qd_status" -gt 0 ]; then
  pass "Qdrant MCP: DETECTED as configured"
else
  qd_manual=$(echo "$detect_output" | jq -r '[(.manual_install)[] | select(.name == "Qdrant MCP")] | length')
  if [ "$qd_manual" -gt 0 ]; then
    pass "Qdrant MCP: listed as manual install (requires Docker + uv)"
  else
    fail "Qdrant MCP: not detected and not listed"
  fi
fi

# Core security tools
for tool in "Git" "jq" "Node.js" "Semgrep" "gitleaks" "Snyk CLI" "Claude Code"; do
  t_status=$(echo "$detect_output" | jq -r --arg n "$tool" '[(.already_installed)[] | select(.name == $n)] | length')
  if [ "$t_status" -gt 0 ]; then
    t_version=$(echo "$detect_output" | jq -r --arg n "$tool" '[(.already_installed)[] | select(.name == $n)] | .[0].version')
    pass "Core tool detected: $tool ($t_version)"
  else
    t_auto=$(echo "$detect_output" | jq -r --arg n "$tool" '[(.auto_install)[] | select(.name == $n)] | length')
    if [ "$t_auto" -gt 0 ]; then
      warn "Core tool NOT installed but offered: $tool"
    else
      fail "Core tool NOT detected and NOT offered: $tool"
    fi
  fi
done

# ================================================================
# TEST 7: DRY-RUN MODE
# ================================================================
section "TEST 7: Dry-Run Mode"

echo ""

# Test dry-run with piped input.
# BL-136: init.sh's intake consumes stdin ONLY at prompt_choice calls.
# prompt_input (project name / description / directory) auto-returns its
# default in a non-interactive/piped context WITHOUT reading a line (the
# `[ ! -t 0 ]` guard in helpers-core.sh::prompt_input), so the piped
# answers must be EXACTLY the ordered prompt_choice selections — no
# name/description/dir lines. The pre-BL-136 fixture fed a name + a
# description + a stale choice count; those two leading lines were
# mis-consumed as invalid Platform-type entries and stdin then hit EOF at
# the (since-added) Governance-mode prompt, so init.sh aborted before ever
# printing "Tool Resolution" (the "Dry-run missing resolver tool output"
# FAIL). prompt_choice has NO non-interactive default by design (a required
# selection has no safe default), so SOIF_NONINTERACTIVE/</dev/null cannot
# substitute for real answers here — the sequence must be fed.
# Sequence: Platform=web(4) · Track=standard(2) · Deployment=personal(1) ·
# Governance=Production Build(2) · Language=typescript(7) · Continue?=Y
# (the raw `read` at init.sh's "Continue?" runs under `set -e`, so it needs
# a value rather than EOF). Menu positions are alphabetical-plus-"other".
dry_input="4
2
1
2
7
Y"

dry_output=$(echo "$dry_input" | bash "$SCRIPT_DIR/init.sh" --dry-run 2>&1) || true

if echo "$dry_output" | grep -q "DRY RUN"; then
  pass "Dry-run mode activates"
else
  fail "Dry-run mode did not activate"
fi

if echo "$dry_output" | grep -q "Tool Resolution"; then
  pass "Dry-run shows resolver-based tool output"
else
  fail "Dry-run missing resolver tool output"
fi

# BL-136 F1: PIN the resolved combo. Menu positions are glob-derived, so a
# deleted/added template silently shifts a fed answer (e.g. dropping the
# csharp CI template slides "7" off typescript) and every OTHER assertion
# still passes on the WRONG combo. Bind the fed sequence to the
# collect_project_info summary line.
if echo "$dry_output" | grep -q "Platform: web | Track: standard | Language: typescript"; then
  pass "Dry-run resolved the fed combo (web / standard / typescript)"
else
  fail "Dry-run combo drifted — menu no longer maps to web/standard/typescript"
fi

# BL-136 F2: assert the BRACKETED per-tool statuses emitted by dry_run_summary,
# NOT bare words. The pre-fix `grep -qi "…DEFERRED"` also matched the intake
# prose "All governance deferred." printed BEFORE tool resolution, so it passed
# even on runs that aborted before the resolver ran (CI-observed on the original
# failing run). The bracketed forms ([already installed] / [WILL INSTALL] /
# [MANUAL] / [DEFERRED Phase N]) appear ONLY once dry_run_summary rendered.
if echo "$dry_output" | grep -q "\[already installed\]\|\[WILL INSTALL\]\|\[MANUAL\]\|\[DEFERRED"; then
  pass "Dry-run shows tool status categories"
else
  fail "Dry-run missing tool status categories"
fi

# BL-136 F3: no-creation check, re-aimed. The old `[ ! -d /tmp/test-dryrun ]`
# was vacuous — the current input never references that path (project name is a
# prompt_input default of "", so the resolved dir is the repo's own parent, an
# EXISTING directory that cannot support a `! -d` check). Assert instead the
# dry_run_summary terminal no-op marker, emitted ONLY when init.sh completes the
# dry-run WITHOUT proceeding to real project creation.
if echo "$dry_output" | grep -q "Re-run without --dry-run to execute"; then
  pass "Dry-run completed in no-op mode (no project created)"
else
  fail "Dry-run did not reach its no-op completion marker (may have created a project)"
fi

# ================================================================
# TEST 8: INIT.SH SYNTAX AND STRUCTURE
# ================================================================
section "TEST 8: Script Syntax Validation"

echo ""

# BL-197: `bash -n f 2>/dev/null || fail "... syntax ERROR"` discarded the
# file:line:message that IS the whole actionable payload — the reader was
# told a file was broken and nothing about where. Capture and quote it.
for syn_target in \
  "$SCRIPT_DIR/init.sh" \
  "$SCRIPT_DIR/scripts/resolve-tools.sh" \
  "$SCRIPT_DIR/scripts/check-phase-gate.sh" \
  "$SCRIPT_DIR/scripts/validate.sh" \
  "$SCRIPT_DIR/scripts/intake-wizard.sh" ; do
  syn_name=$(basename "$syn_target")
  syn_err=$(bash -n "$syn_target" 2>&1) \
    && pass "$syn_name syntax OK" \
    || fail "$syn_name syntax ERROR: $syn_err"
done

# Verify all JSON matrix files are valid
for f in "$MATRIX_DIR"/*.json; do
  fname=$(basename "$f")
  # BL-197: jq's parse error names the offending line/column; the old
  # `> /dev/null 2>&1` threw it away and reported only "JSON invalid".
  # `2>&1 >/dev/null` keeps stderr (into the capture) and drops stdout.
  jq_err=$(jq '.' "$f" 2>&1 >/dev/null) && pass "JSON valid: $fname" || fail "JSON invalid: $fname — $jq_err"
done

# ================================================================
# --- BL-052: wire previously-un-invoked aggregators ---
# ================================================================
# Three test AGGREGATORS shipped with substantial, largely-unique real
# tests but were never invoked by the master run or any CI gate, so
# every assertion inside them ran ZERO times (BL-052 / Step 4 ROI #8).
# Karl-approved Policy A: WIRE them into the master run, delete none.
# Each is a self-contained script that returns rc=0 iff all its own
# tests pass (edge-case-test-suite.sh ends `[ "$FAILED" -eq 0 ]`;
# known-bugs-test-suite.sh and upgrade-path-tests.sh end `exit $FAIL`),
# so the BL-034 delegate pattern applies verbatim: run once, capture rc,
# contribute to PASS/FAIL — no `|| true` wraps, nothing silenced.
#
# HERMETIC: all three are hermetic by construction — edge-case's init
# wrapper bakes in --no-remote-creation (BL-076), and upgrade-path's only
# git usage is a fake `https://example.com/fake.git` remote with no push.
#
# Runtime note: upgrade-path-tests.sh drives resolve-tools.sh across many
# track/phase combos and is slow (~18 min). That is orthogonal to
# correctness and tracked with the master suite's own runtime under
# BL-045 (TEST 1 matrix parallelization) / BL-077 (CI-runnability). It
# stays wired here regardless.
if [ "${SUITE_SKIP_AGGREGATORS:-0}" = "1" ]; then
  section "BL-052 aggregators — SKIPPED (SUITE_SKIP_AGGREGATORS=1; run as separate CI shards)"
else
section "BL-052: previously-un-invoked aggregators (edge-case / known-bugs / upgrade-path)"

run_child_suite "tests/edge-case-test-suite.sh" \
  "tests/edge-case-test-suite.sh (edge-case sweep — platform/tool-prefs/git-host/re-init/bypass-detector/intake/resolver-timeout)" \
  "tests/edge-case-test-suite.sh FAILED (run tests/edge-case-test-suite.sh for the per-section [FAIL] lines)"

run_child_suite "tests/known-bugs-test-suite.sh" \
  "tests/known-bugs-test-suite.sh (BUG-1..BUG-8 + E1-E40 regression sweep)" \
  "tests/known-bugs-test-suite.sh FAILED (run tests/known-bugs-test-suite.sh for details)"

run_child_suite "tests/upgrade-path-tests.sh" \
  "tests/upgrade-path-tests.sh (track/deployment/POC upgrade + strict-superset no-regression)" \
  "tests/upgrade-path-tests.sh FAILED (run tests/upgrade-path-tests.sh for details)"
fi
# --- end BL-052 aggregator wiring ---

# ================================================================
# SUMMARY
# ================================================================
section "TEST SUMMARY"

echo ""
echo -e "${BOLD}Results:${NC}"
echo -e "  ${GREEN}PASS: $PASS${NC}"
echo -e "  ${RED}FAIL: $FAIL${NC}"
# `## BL-374:` the watchdog's count is shown only where a watchdog ran; in
# absent mode the summary reads exactly as before.
if [ "$SOIF_RUN_LIMITED_MODE" = present ]; then
  echo -e "  ${RED}KILLED: $KILLED${NC} (children the watchdog ended: exit 124 at the ${SOIF_RUN_LIMIT}s limit, 125 launcher gone)"   # BL-374-AGG-TALLY
fi
echo -e "  ${YELLOW}WARN: $WARN${NC}"
echo -e "  Total: $((PASS + FAIL + WARN + KILLED))"
echo ""

if [ $((FAIL + KILLED)) -eq 0 ]; then
  echo -e "${GREEN}${BOLD}ALL TESTS PASSED${NC}"
else
  if [ "$SOIF_RUN_LIMITED_MODE" = present ]; then
    echo -e "${RED}${BOLD}$FAIL FAILURE(S) DETECTED, $KILLED KILLED BY THE WATCHDOG${NC}"
  else
    echo -e "${RED}${BOLD}$FAIL FAILURE(S) DETECTED${NC}"
  fi
  if [ $FAIL -gt 0 ]; then
    echo ""
    echo "Failures:"
    echo -e "$RESULTS" | grep "^FAIL" | sed 's/FAIL|/  • /'
  fi
  if [ $KILLED -gt 0 ]; then
    echo ""
    echo "Killed by the watchdog (exit 124 at the limit, 125 launcher gone; raise SOIF_RUN_LIMIT only for a child that legitimately runs longer):"
    echo -e "$RESULTS" | grep "^KILLED" | sed 's/KILLED|/  • /'
  fi
fi

if [ $WARN -gt 0 ]; then
  echo ""
  echo "Warnings:"
  echo -e "$RESULTS" | grep "^WARN" | sed 's/WARN|/  • /'
fi

# Cleanup
rm -rf "$TEST_DIR"
rm -f "$SUITE_CHILD_LOG"   # BL-184-CHILD-EVIDENCE scratch capture

echo ""
echo "Test directory cleaned up: $TEST_DIR"
echo ""

exit $((FAIL + KILLED))   # BL-374-AGG-EXIT
