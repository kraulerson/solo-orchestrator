#!/usr/bin/env bash
set -euo pipefail

# Solo Orchestrator — Project Upgrade Script
# https://github.com/kraulerson/solo-orchestrator
#
# Upgrades a project's track, deployment type, or both.
# Handles all upgrade paths: track upgrades, deployment upgrades,
# POC-to-production, and personal-to-sponsored-POC transitions.
#
# Changelog:
# - BL-006 (2026-04-24): pre-commit gate now blocks feat: commits without
#   an active Build Loop. No migration code needed — the updated
#   scripts/process-checklist.sh and scripts/pre-commit-gate.sh are copied
#   by this script's existing behavior, so running an upgrade picks it up.
# - BL-015 (2026-04-25): pre-commit gate now blocks commits and PR creation
#   when .claude/pending-approval.json exists. New helper script
#   scripts/pending-approval.sh. CLAUDE.md template gets new bullet under
#   Construction Rules. Upgrade picks up the new scripts and template.
# - BL-016 (2026-04-25): init.sh now supports --non-interactive mode for
#   scriptable project setup (CI, UAT, AI agents). No upgrade-project.sh
#   change needed — scripts/init.sh is copied into projects but agents
#   typically invoke the framework's init.sh directly.
#
# Usage:
#   scripts/upgrade-project.sh --track standard          # Track upgrade only
#   scripts/upgrade-project.sh --deployment organizational  # Deployment upgrade only
#   scripts/upgrade-project.sh --to-production            # Full upgrade to production
#                                                          # (organizational POCs must have
#                                                          #  APPROVAL_LOG.md Pre-Phase-0 dates
#                                                          #  filled, or pass
#                                                          #  --ack-preconditions=<N1,N2,...>
#                                                          #  with --non-interactive)
#   scripts/upgrade-project.sh --to-sponsored-poc         # Personal → Sponsored POC
#   scripts/upgrade-project.sh --to-private-poc           # Personal → Private POC
#   scripts/upgrade-project.sh --help

# --- Locate orchestrator and project ---
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/helpers.sh"

ORCHESTRATOR_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# This script runs from the PROJECT directory, not the orchestrator directory.
# Detect project root by looking for .claude/phase-state.json in cwd or parents.
find_project_root() {
  local dir="$PWD"
  while [ "$dir" != "/" ]; do
    if [ -f "$dir/.claude/phase-state.json" ]; then
      echo "$dir"
      return
    fi
    dir="$(dirname "$dir")"
  done
  echo ""
}

PROJECT_ROOT="$(find_project_root)"

# --- Constants ---
TRACK_ORDER=("light" "standard" "full")
VALID_TRACKS="light standard full"
VALID_DEPLOYMENTS="personal organizational"

# --- Argument parsing ---
TARGET_TRACK=""
TO_PRIVATE_POC=false
TARGET_DEPLOYMENT=""
TO_PRODUCTION=false
TO_SPONSORED_POC=false
SHOW_HELP=false
# BL-018: explicit non-interactive marker (overrides [-t 0] auto-detection) + validate-only.
NON_INTERACTIVE=false
VALIDATE_ONLY=false
# code-upgrade-project-8: comma-separated row numbers (1-6) acknowledging
# deferred Pre-Phase-0 pre-conditions when APPROVAL_LOG.md dates are
# absent. Honored only with --to-production --non-interactive. Empty
# string means "no rows acked."
ACK_PRECONDITIONS=""
# Post-PR #48: --backfill-only runs only the host backfill + BL-030
# manifest backfill (deployment, poc_mode, enforcement_level) and
# exits. Lets operators of pre-BL-030 projects upgrade their manifest
# without choosing a track / deployment / POC transition.
BACKFILL_ONLY=false
# BL-099 SLICE-A: --sync-framework runs a DEDICATED same-tier refresh of the
# vendored gate scripts / helper set / templates from the FRAMEWORK copy being
# run (never a track/deployment/POC transition). --dry-run (valid only with
# --sync-framework) computes + prints every action and writes NOTHING.
# --install-hooks permits hook install/refresh in non-interactive contexts
# (interactive runs always prompt; non-interactive otherwise only notices).
#
# Doc drift is DECLARED, never implicit (BL-099 SLICE-A review round 1). There is
# NO environment-variable escape hatch: the ONLY way to apply a framework
# reference doc in a non-interactive run is the explicit CLI pair
#   --apply-doc-updates <skip|sidecar|overwrite>   what to do with a drifted doc
#   --confirm-doc-overwrite                        the second, destructive-step
#                                                  consent that `overwrite` needs
# A bare non-interactive --sync-framework applies NO doc drift (notice only). Both
# flags are valid ONLY with --sync-framework, apply ONLY to the verbatim
# docs/reference/*.md set and (`## BL-333:`) a templates/tool-matrix/*.json file
# whose bytes match no shipped version, and NEVER to the sed-rendered CLAUDE.md /
# PROJECT_INTAKE.md (see # BL-099-DOC-GUARD). Interactive runs always prompt. A
# matrix file whose bytes equal ANY version in the framework's git history is not
# drift the project owns: every run replaces it, keeping a dated .bak — even one
# the project restored on purpose, such as its own .bak — and the way to keep an
# older floor is to change the file so its bytes match no shipped version
# (_bl333_matrix_update).
#
# Review round 2:
#   • Every mutating doc write is status-checked (# BL-099-APPLY-STATUS). A write
#     that does not land is LOUD ([FAIL]), leaves the original's bytes intact, and
#     makes the whole run exit non-zero — never [OK] + exit 0.
#   • The rendered docs are notice-only under EVERY flag/env combination: no
#     .new, no .bak, no template copy, no `CLAUDE.md*` / `PROJECT_INTAKE.md*`
#     artifact of any kind (# BL-099-DOC-GUARD is the single enforcement point).
#   • --non-interactive forces the non-interactive channel for the sync's consent
#     paths too (same semantics as CI / SOIF_NONINTERACTIVE): with it, hooks need
#     --install-hooks and doc applies need --apply-doc-updates, tty or no tty.
SYNC_FRAMEWORK=false
# BL-109 S3: --plan stages a read-only framework UPDATE PLAN into a dated run
# folder under docs/updates/ (design v1.1 §2-L2). It shares --sync-framework's
# guard preconditions (guard_not_in_framework + source-check + jq) but writes
# ONLY inside the run folder (invariant I1); it applies NOTHING and prompts for
# NOTHING (consent + apply are S4). Marker # BL-109-PLAN on the dispatch.
PLAN=false
DRY_RUN=false
INSTALL_HOOKS=false
APPLY_DOC_UPDATES=""
CONFIRM_DOC_OVERWRITE=false
# Set when a reference doc or a tool-matrix file could NOT be written (its
# backup or the write itself failed) — the sync exits non-zero so the refusal
# is never silent.
DOC_APPLY_FAILED=false
# `## BL-393:` the project-relative paths this sync wrote, one per line, and
# whether recording them in currency.files{} failed (also a non-zero exit).
SYNC_WRITTEN=""
CURRENCY_RECORD_FAILED=false
# `## BL-395:` whether repairing stale currency.files{} rows failed — its own flag,
# so the closing line names the repair and not "the files it wrote".
CURRENCY_REPAIR_FAILED=false

# BL-018: BL-016-style structured error helper (summary + reason + action + context).
_upgrade_fail() {
  local summary="$1" reason="$2" action="$3" context="${4:-}"
  echo "[FAIL] upgrade-project.sh: $summary" >&2
  echo "  Reason: $reason" >&2
  echo "  Action: $action" >&2
  if [ -n "$context" ]; then
    echo "  Context: $context" >&2
  fi
}

# BL-001: refresh CDF (Development Guardrails) framework assets. Sources the
# thin Solo-side wrapper (scripts/lib/cdf-refresh.sh), which delegates to the
# CDF clone's canonical refresh_cdf_assets — it re-copies hooks/rules/gates
# into .claude/framework/, marks hook/gate scripts +x, and bumps the manifest
# frameworkVersion/frameworkCommit. Without this, a project that runs the
# documented upgrade stays frozen at its install-time CDF version and silently
# misses upstream fixes.
#
# Called from TWO sites so exactly one runs per path (see each call site):
#   • the --backfill-only path, before its short-circuit; and
#   • the full-upgrade asset-refresh block near the end — deliberately AFTER
#     the BL-015 pending-approval sentinel guard and the atomic section-2b
#     mutation, so a sentinel-blocked or rolled-back upgrade never touches
#     .claude/framework/ or the manifest pin.
#
# Graceful: the wrapper warns + returns 0 when the CDF clone is absent; the
# `|| print_warn` is belt-and-suspenders so a refresh hiccup can NEVER abort
# the upgrade — the CDF sync is an ADDITION, not a gate.
# `## BL-320:` (review round 1, R-4) NOT A MIXED INSTALL. Guardrails 4.4.0 and
# later take an approval only as the user's answer to a schema-2 question; a
# project whose own scripts/pending-approval.sh or bypass detector predates that
# (soif_gr_writer_schema reads their SOIF_APPROVAL_SCHEMA line) would be left
# with no way to approve a commit by reply. So the refresh is skipped there,
# loudly, and the framework sync — which moves both halves — is named. The clone
# is pulled first (as refresh_cdf_assets would), so the version checked is the
# version that would be installed. On a tier change the writer was refreshed
# above, and on --sync-framework the scripts are synced before this runs, so
# only --backfill-only (or an incomplete sync) meets the refusal.
_up_mixed_skip() {
  print_warn "Development Guardrails NOT refreshed: this project's Solo scripts still write the older approval question, which Guardrails $1 cannot take an answer to, so installing them alone would leave no way to approve a commit by reply (BL-320)."
  print_info "Update both together with the framework sync, from this project's folder (the path to your own clone of the framework, if it is elsewhere):"
  print_info "  bash ~/solo-orchestrator/scripts/upgrade-project.sh --sync-framework"
}
# The clone cannot be updated without a prompt (offline, or an ssh remote that
# needs a passphrase — final check, N-2): the version CDF's own pull would then
# install is unknown, so a project whose writer is old is not refreshed either.
_up_unreachable_skip() {
  print_warn "Development Guardrails NOT refreshed: the Guardrails clone could not be updated without a prompt (offline, or its remote needs a passphrase), so the version this refresh would install is unknown — and this project's Solo scripts still write the older approval question, which Guardrails 4.4.0 and later cannot take an answer to (BL-320)."
  print_info "Update both together with the framework sync, from this project's folder (the path to your own clone of the framework, if it is elsewhere):"
  print_info "  bash ~/solo-orchestrator/scripts/upgrade-project.sh --sync-framework"
}
_refresh_cdf_assets_solo() {
  local _up_cdf="" _up_want="" _up_pulled=1 _up_w=""
  if [ -f "$SCRIPT_DIR/lib/cdf-refresh.sh" ]; then
    print_step "Refreshing CDF framework assets (BL-001)"
    _up_cdf="${CDF_HOME:-$HOME/.claude-dev-framework}"   # BL-320-UP-CLONE
    if [ -f "$SCRIPT_DIR/lib/guardrails.sh" ]; then
      # shellcheck source=scripts/lib/guardrails.sh
      . "$SCRIPT_DIR/lib/guardrails.sh"
      [ ! -d "$_up_cdf/.git" ] || soif_gr_git_noprompt -C "$_up_cdf" pull --ff-only --quiet >/dev/null 2>&1 || _up_pulled=0   # BL-320-UP-PULL
      _up_want="$(tr -d '[:space:]' < "$_up_cdf/FRAMEWORK_VERSION" 2>/dev/null || :)"
      soif_gr_mixed "$PROJECT_ROOT" "$_up_want" && { _up_mixed_skip "$_up_want"; return 0; }   # BL-320-UP-MIXED
      _up_w="$(soif_gr_writer_schema "$PROJECT_ROOT")"
      [ "$_up_pulled" = 1 ] || [ "$_up_w" = none ] || [ "$_up_w" -ge 2 ] || { _up_unreachable_skip; return 0; }   # BL-320-UP-UNREACHABLE
    fi
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/lib/cdf-refresh.sh"
    solo_refresh_cdf "$PROJECT_ROOT" "$NON_INTERACTIVE" \
      || print_warn "CDF asset refresh skipped (non-fatal — upgrade continues)"
    # `## BL-320:` (c2) a release that adds a Guardrails hook (4.4.0's
    # record-approval.sh) runs only once .claude/settings.json registers it;
    # the refresh above copies files only. Add the entries the manifest's
    # activeHooks call for and the file lacks, and (`## BL-375:`) refresh the
    # failure policy of the Guardrails entries already there — never removing
    # or reordering one — and name each. Non-fatal here, like the refresh.
    if [ -f "$SCRIPT_DIR/lib/guardrails.sh" ] && [ -d "$_up_cdf" ]; then
      soif_cdf_register_hooks "$PROJECT_ROOT" "$_up_cdf" || print_warn "Guardrails hook registrations not checked (non-fatal — upgrade continues); the reason is above"   # BL-320-UP-REGISTER
    fi
  fi
}

# --- BL-015 pending-approval sentinel respect (UAT 2026-04-25 fix C5) ---
# If the agent has offered structured options to the user via
# scripts/pending-approval.sh, refuse to advance an irreversible mutation.
# Surfaced by 5/5 upgrade UAT agents (49, 62, 79, 82, 84): upgrade-project.sh
# was happily writing files and committing while a sentinel existed. Detection
# matches CDF 4.2.3's "existence alone suffices" semantics: a well-formed
# sentinel reflects its question/options back; a malformed one is treated as
# in-flight.
#
# Called from TWO sites — one per path — so the two paths stay in sync (single
# source of truth for detection; the two must NEVER drift). Both sites sit
# BEFORE the shared idempotent backfill block, so on EITHER path a
# sentinel-blocked run mutates nothing (BL-081 moved the full-path call ahead
# of that block; before BL-081 it ran after it and the full path mutated
# .claude/skills/ + the manifest before blocking):
#   • the --backfill-only path (BL-080), gated on `BACKFILL_ONLY = true`,
#     BEFORE its idempotent manifest/host/skills backfills and CDF asset
#     refresh; and
#   • the full-upgrade path (BL-081), gated on `BACKFILL_ONLY != true`,
#     the one-liner immediately after — BEFORE the same idempotent backfill
#     block and everything downstream (guard_not_in_framework, the atomic
#     section-2b mutation, and the full-upgrade CDF refresh).
# Both call sites are at top level (not inside a subshell), so the `exit 1`
# below aborts the whole script — a sentinel-blocked run mutates nothing.
_bl015_sentinel_guard() {
  local PENDING_APPROVAL_FILE="$PROJECT_ROOT/.claude/pending-approval.json"
  [ -f "$PENDING_APPROVAL_FILE" ] || return 0
  print_fail "upgrade blocked — pending user decision."
  if jq -e . "$PENDING_APPROVAL_FILE" >/dev/null 2>&1; then
    local pa_question pa_offered
    pa_question=$(jq -r '.question // "(missing)"' "$PENDING_APPROVAL_FILE")
    pa_offered=$(jq -r '.offered_at // "(unknown)"' "$PENDING_APPROVAL_FILE")
    echo "" >&2
    echo "  Pending question: \"$pa_question\" (offered $pa_offered)" >&2
    echo "  Options:" >&2
    # `## BL-320:` a schema-2 question's options are objects; each is shown with
    # what picking it does. A schema-1 option is shown as written.
    jq -r 'if .schema == 2 then (.options // [])[]? | "    \(.id // "?") — \(.text // "") [\(if .approves == "commit" then "approves committing the staged change" else "approves nothing" end)]" else (.options // [])[]? | "    " + tostring end' "$PENDING_APPROVAL_FILE" >&2   # BL-320-UP-SENTINEL-RENDER
  else
    echo "" >&2
    echo "  Sentinel file $PENDING_APPROVAL_FILE exists but is malformed." >&2
    echo "  Treated as in-flight per CDF 4.2.3 contract." >&2
  fi
  echo "" >&2
  echo "  Wait for the user to pick, then:" >&2
  echo "    scripts/pending-approval.sh --resolve" >&2
  echo "  Or, if the question is being aborted:" >&2
  echo "    scripts/pending-approval.sh --clear" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --track)
      if [ $# -lt 2 ]; then
        _upgrade_fail "--track requires a value" \
                      "the --track flag was passed without a value." \
                      "re-run with --track <light|standard|full>." \
                      "--track=(unset)"
        exit 1
      fi
      TARGET_TRACK="$2"
      case "$TARGET_TRACK" in
        light|standard|full) ;;
        *)
          _upgrade_fail "invalid --track '$TARGET_TRACK'" \
                        "track must be one of: light, standard, full." \
                        "re-run with a supported --track value." \
                        "--track='$TARGET_TRACK'"
          exit 1 ;;
      esac
      shift 2
      ;;
    --deployment)
      if [ $# -lt 2 ]; then
        _upgrade_fail "--deployment requires a value" \
                      "the --deployment flag was passed without a value." \
                      "re-run with --deployment <personal|organizational>." \
                      "--deployment=(unset)"
        exit 1
      fi
      TARGET_DEPLOYMENT="$2"
      case "$TARGET_DEPLOYMENT" in
        personal|organizational) ;;
        *)
          _upgrade_fail "invalid --deployment '$TARGET_DEPLOYMENT'" \
                        "deployment must be one of: personal, organizational." \
                        "re-run with a supported --deployment value." \
                        "--deployment='$TARGET_DEPLOYMENT'"
          exit 1 ;;
      esac
      shift 2
      ;;
    --backfill-only)
      BACKFILL_ONLY=true; shift; continue ;;
    --sync-framework)
      SYNC_FRAMEWORK=true; shift; continue ;;
    --plan)
      PLAN=true; shift; continue ;;
    --dry-run)
      DRY_RUN=true; shift; continue ;;
    --install-hooks)
      INSTALL_HOOKS=true; shift; continue ;;
    --apply-doc-updates)
      # BL-099 review round 1: the DECLARED apply channel for drifted framework
      # reference docs (replaces the undeclared SOLO_SYNC_DOC_APPLY env var).
      # Unknown / missing value is a HARD usage error — never a silent default.
      case "${2:-}" in
        skip|sidecar|overwrite)
          APPLY_DOC_UPDATES="$2"; shift 2; continue ;;
        *)
          _upgrade_fail "invalid --apply-doc-updates value '${2:-(missing)}'" \
                        "--apply-doc-updates takes exactly one of: skip, sidecar, overwrite." \
                        "re-run with --apply-doc-updates skip|sidecar|overwrite (add --confirm-doc-overwrite for overwrite)." \
                        "--apply-doc-updates='${2:-}'"
          exit 1 ;;
      esac ;;
    --confirm-doc-overwrite)
      CONFIRM_DOC_OVERWRITE=true; shift; continue ;;
    --to-production)
      TO_PRODUCTION=true
      shift
      ;;
    --to-private-poc)
      TO_PRIVATE_POC=true
      shift
      ;;
    --to-sponsored-poc)
      TO_SPONSORED_POC=true
      shift
      ;;
    --non-interactive)
      NON_INTERACTIVE=true
      shift
      ;;
    --validate-only)
      VALIDATE_ONLY=true
      shift
      ;;
    --ack-preconditions=*)
      # code-upgrade-project-8: CI escape hatch parallel to
      # --confirm-pitfalls. Comma-separated row numbers 1-6 (e.g.
      # --ack-preconditions=2,3,5,6). Each acknowledged row counts as a
      # satisfied Pre-Phase-0 pre-condition during the --to-production
      # gate. Honored only when --non-interactive is also passed.
      ACK_PRECONDITIONS="${1#--ack-preconditions=}"
      # Validate: only digits and commas; each token must be 1-6.
      _ack_clean="$(echo "$ACK_PRECONDITIONS" | tr -d ' ')"
      if [ -z "$_ack_clean" ] || ! echo "$_ack_clean" | grep -qE '^[1-6](,[1-6])*$'; then
        _upgrade_fail "invalid --ack-preconditions value '$ACK_PRECONDITIONS'" \
                      "value must be a comma-separated list of row numbers 1-6 (e.g. 2,3,5,6)." \
                      "re-run with --ack-preconditions=<N1,N2,...> using row numbers from APPROVAL_LOG.md Pre-Phase 0." \
                      "--ack-preconditions='$ACK_PRECONDITIONS'"
        exit 1
      fi
      ACK_PRECONDITIONS="$_ack_clean"
      shift
      ;;
    --ack-preconditions)
      _upgrade_fail "--ack-preconditions requires a value via =LIST" \
                    "the --ack-preconditions flag requires --ack-preconditions=<N1,N2,...> form." \
                    "re-run with --ack-preconditions=1,2,3,4,5,6 (or your subset)." \
                    "--ack-preconditions=(unset)"
      exit 1
      ;;
    --help|-h)
      SHOW_HELP=true
      shift
      ;;
    *)
      _upgrade_fail "unknown argument '$1'" \
                    "the argument was not recognized." \
                    "see --help for the full flag list." \
                    "$1"
      exit 1
      ;;
  esac
done

# BL-177-HELP-FIRST — help, then the project check, BEFORE anything else runs.
# Help used to sit ~1,400 lines down, after the idempotent backfill and after
# the --sync-framework / --plan / --validate-only dispatches, each of which
# exits inside itself: `--help` wrote .claude/skills/ into whatever directory
# it ran in, and `--sync-framework --help` did the whole sync (#419, #426).
# The project check moved up with it for the same reason — every mode below
# needs a project, and the backfill used to reach `cd ""` first (a silent
# no-op in bash 3.2, "null directory" and rc 1 in bash 5).
# --- Help ---
if [ "$SHOW_HELP" = true ]; then
  echo ""
  echo -e "${BOLD}Solo Orchestrator — Project Upgrade${NC}"
  echo ""
  echo "Upgrades a project's track, deployment type, or both."
  echo "Run this from your project directory (where .claude/phase-state.json lives)."
  echo ""
  echo -e "${BOLD}Usage:${NC}"
  echo "  scripts/upgrade-project.sh --track standard           # Track upgrade (light->standard, etc.)"
  echo "  scripts/upgrade-project.sh --track full               # Track upgrade to full"
  echo "  scripts/upgrade-project.sh --deployment organizational # Add governance framework"
  echo "  scripts/upgrade-project.sh --to-production            # POC -> Production (auto-bumps track to standard if light; remove POC)"
  echo "  scripts/upgrade-project.sh --to-sponsored-poc         # Private POC -> Sponsored POC"
  echo "  scripts/upgrade-project.sh --to-private-poc           # Personal -> Private POC"
  echo "  scripts/upgrade-project.sh --help                     # This help message"
  echo ""
  echo -e "${BOLD}Mode flags (BL-018):${NC}"
  echo "  --non-interactive       Force non-interactive mode (skips Y/N confirmations even on a tty)."
  echo "                          Auto-detected when stdin is not a tty; this flag overrides for clarity."
  echo "                          It also forces --sync-framework's consent paths to the declared-flag"
  echo "                          channel (hooks need --install-hooks; docs need --apply-doc-updates)."
  echo "  --validate-only         Parse + validate flags, print resolved JSON to stdout, exit 0."
  echo "                          No filesystem reads of project state; no mutation."
  echo ""
  echo -e "${BOLD}Read-only staging (BL-109 Currency System):${NC}"
  echo "  --plan                  Stage a framework UPDATE PLAN into a dated run folder under"
  echo "                          docs/updates/<YYYY-MM-DD>_<fwsha>_<hhmmss>-<pid>/ for review."
  echo "                          Read-only: writes ONLY inside the run folder, applies nothing,"
  echo "                          prompts for nothing. Derives per-item verbs (add/update/retire/"
  echo "                          rename), diffs, mechanical changelog roll-ups, A1 three-way"
  echo "                          candidates (CLAUDE.md/PROJECT_INTAKE.md) and A2 structural diffs"
  echo "                          (PRODUCT_MANIFESTO.md/PROJECT_BIBLE.md). Run it from inside your"
  echo "                          project via the framework clone's copy, exactly like --sync-framework."
  echo "                          Review UPDATE-PLAN.md, tick items, then apply (a later slice)."
  echo ""
  echo -e "${BOLD}Same-tier framework sync (BL-099):${NC}"
  echo "  --sync-framework        Refresh vendored gate scripts, helper libs, hooks, framework docs"
  echo "                          and the tool matrix from the FRAMEWORK checkout being run — NO"
  echo "                          track/deployment change. Tool matrix (templates/tool-matrix/):"
  echo "                          a missing file is copied; a file whose bytes equal ANY version"
  echo "                          the framework shipped (its git history) is replaced on every"
  echo "                          sync, keeping a dated .bak — even one you restored on purpose,"
  echo "                          such as your own .bak. To keep an older floor, change the file"
  echo "                          so its bytes match no shipped version: it is then treated like"
  echo "                          a reference doc. The copy and the replacement refuse a file that"
  echo "                          is a symbolic link, rather than write through it."
  echo "                          Run it from inside your project via the framework clone's"
  echo "                          copy: cd <project> && bash <framework>/scripts/upgrade-project.sh --sync-framework"
  echo "  --dry-run               (with --sync-framework) Preview every action and write NOTHING."
  echo "  --install-hooks         (with --sync-framework) Authorize hook install/refresh in"
  echo "                          non-interactive contexts (interactive runs always prompt)."
  echo "  --apply-doc-updates <skip|sidecar|overwrite>"
  echo "                          (with --sync-framework) DECLARE what a non-interactive run does"
  echo "                          with a drifted framework reference doc (docs/reference/*.md) or"
  echo "                          a tool-matrix file whose bytes match no shipped version."
  echo "                          Omit it and a non-interactive sync applies none of those — it"
  echo "                          only prints the drift notice. Interactive runs always ask instead."
  echo "                            skip      — notice only (explicit form of the default)"
  echo "                            sidecar   — write <doc>.new beside it; your file untouched"
  echo "                            overwrite — replace in place; REQUIRES --confirm-doc-overwrite,"
  echo "                                        and always keeps a dated <doc>.bak.<YYYY-MM-DD>"
  echo "                                        (it refuses to overwrite if that backup can't be"
  echo "                                        written, leaving your file untouched, exit != 0)."
  echo "                          Any apply whose write does NOT land (unwritable file/dir, no space)"
  echo "                          is reported as a [FAIL] naming the doc, leaves your original bytes"
  echo "                          intact, and makes the whole sync exit non-zero — never a silent [OK]."
  echo "  --confirm-doc-overwrite (with --sync-framework --apply-doc-updates overwrite) The second,"
  echo "                          destructive-step consent. Without it a non-interactive overwrite"
  echo "                          is refused. Interactive runs prompt regardless (default: No)."
  echo "                          Rendered docs (CLAUDE.md/PROJECT_INTAKE.md) are notice-only under"
  echo "                          EVERY flag combination — this mode never rewrites them, and never"
  echo "                          writes anything beside them (no .new, no .bak, no template copy)."
  echo ""
  echo -e "${BOLD}--to-production pre-condition gate (code-upgrade-project-8):${NC}"
  echo "  --to-production refuses to clear poc_mode for organizational projects"
  echo "  unless APPROVAL_LOG.md Pre-Phase 0 rows 1-6 are all dated. Operators can"
  echo "  acknowledge missing rows out-of-band via:"
  echo "  --ack-preconditions=<N1,N2,...>"
  echo "                          Comma-separated row numbers (1-6) to mark as"
  echo "                          satisfied. Honored only with --non-interactive."
  echo "                          Writes a user_terminal row to .claude/bypass-audit.json."
  echo "                          Example: --non-interactive --ack-preconditions=2,3,5,6"
  echo ""
  echo -e "${BOLD}Flags can be combined:${NC}"
  echo "  scripts/upgrade-project.sh --track standard --deployment organizational"
  echo "  scripts/upgrade-project.sh --validate-only --to-production"
  echo "  scripts/upgrade-project.sh --to-production --non-interactive --ack-preconditions=2,3,5,6"
  echo ""
  echo -e "${BOLD}Upgrade paths:${NC}"
  echo "  Track:       light -> standard, light -> full, standard -> full"
  echo "  Deployment:  personal -> organizational (adds governance framework)"
  echo "  POC modes:   private_poc -> sponsored_poc, private_poc -> production,"
  echo "               sponsored_poc -> production"
  echo ""
  echo -e "${BOLD}What gets updated:${NC}"
  echo "  - .claude/phase-state.json (track)"
  echo "  - .claude/tool-preferences.json (track in context)"
  echo "  - CLAUDE.md (POC watermarks removed, governance section added)"
  echo "  - PROJECT_INTAKE.md (track/deployment fields, governance section)"
  echo "  - APPROVAL_LOG.md (restructured for organizational if deployment changes)"
  echo "  - Tool resolution (new tools surfaced for the upgraded track)"
  echo ""
  exit 0
fi

# --- Validate project root ---
if [ -z "$PROJECT_ROOT" ]; then
  print_fail "No Solo Orchestrator project found."
  print_info "Run this script from your project directory (where .claude/phase-state.json lives)."
  exit 1
fi

# BL-018: --to-* flags are mutually exclusive (combining them produces undefined upgrade paths).
_to_count=0
[ "$TO_PRODUCTION" = true ]    && _to_count=$((_to_count + 1))
[ "$TO_SPONSORED_POC" = true ] && _to_count=$((_to_count + 1))
[ "$TO_PRIVATE_POC" = true ]   && _to_count=$((_to_count + 1))
if [ "$_to_count" -gt 1 ]; then
  _upgrade_fail "--to-production / --to-sponsored-poc / --to-private-poc are mutually exclusive" \
                "only one upgrade-target shortcut may be specified per invocation." \
                "pick one --to-* flag, or use --track/--deployment for granular upgrades." \
                "to_production=$TO_PRODUCTION, to_sponsored_poc=$TO_SPONSORED_POC, to_private_poc=$TO_PRIVATE_POC"
  exit 1
fi

# BL-099: --sync-framework is a same-tier refresh; it is mutually exclusive with
# every tier-change flag and with --backfill-only (which owns the manifest/CDF
# backfill short-circuit). --dry-run / --install-hooks are sync-only modifiers.
if [ "$SYNC_FRAMEWORK" = true ]; then
  if [ -n "$TARGET_TRACK" ] || [ -n "$TARGET_DEPLOYMENT" ] || [ "$_to_count" -gt 0 ] || [ "$BACKFILL_ONLY" = true ]; then
    _upgrade_fail "--sync-framework cannot be combined with a tier change or --backfill-only" \
                  "--sync-framework performs a SAME-TIER refresh of vendored scripts/hooks/docs; it must not run alongside --track/--deployment/--to-*/--backfill-only." \
                  "run the tier change on its own, then run --sync-framework separately (or vice-versa)." \
                  "track='$TARGET_TRACK' deployment='$TARGET_DEPLOYMENT' to_count=$_to_count backfill_only=$BACKFILL_ONLY"
    exit 1
  fi
else
  if [ "$DRY_RUN" = true ]; then
    _upgrade_fail "--dry-run is only valid with --sync-framework" \
                  "--dry-run is a preview mode for the same-tier framework sync; the tier-change path has no dry-run." \
                  "add --sync-framework, or drop --dry-run." \
                  "sync_framework=$SYNC_FRAMEWORK dry_run=$DRY_RUN"
    exit 1
  fi
  if [ "$INSTALL_HOOKS" = true ]; then
    _upgrade_fail "--install-hooks is only valid with --sync-framework" \
                  "--install-hooks authorizes non-interactive hook install/refresh during a framework sync; it has no meaning on the tier-change path." \
                  "add --sync-framework, or drop --install-hooks." \
                  "sync_framework=$SYNC_FRAMEWORK install_hooks=$INSTALL_HOOKS"
    exit 1
  fi
  # BL-099 review round 1: the doc-apply flags are sync-only, exactly like
  # --dry-run / --install-hooks. The tier-change path has no doc-drift step.
  if [ -n "$APPLY_DOC_UPDATES" ]; then
    _upgrade_fail "--apply-doc-updates is only valid with --sync-framework" \
                  "--apply-doc-updates declares what to do with drifted framework reference docs during a framework sync; it has no meaning on the tier-change path." \
                  "add --sync-framework, or drop --apply-doc-updates." \
                  "sync_framework=$SYNC_FRAMEWORK apply_doc_updates='$APPLY_DOC_UPDATES'"
    exit 1
  fi
  if [ "$CONFIRM_DOC_OVERWRITE" = true ]; then
    _upgrade_fail "--confirm-doc-overwrite is only valid with --sync-framework" \
                  "--confirm-doc-overwrite is the destructive-step consent for '--apply-doc-updates overwrite' during a framework sync; it has no meaning on the tier-change path." \
                  "add --sync-framework --apply-doc-updates overwrite, or drop --confirm-doc-overwrite." \
                  "sync_framework=$SYNC_FRAMEWORK confirm_doc_overwrite=$CONFIRM_DOC_OVERWRITE"
    exit 1
  fi
fi

# BL-109 S3: --plan is a same-tier, READ-ONLY staging mode. It is mutually
# exclusive with tier changes, --backfill-only, and --sync-framework (which is the
# apply-side fast path). The sync-only modifiers (--dry-run/--install-hooks/doc
# flags) have no meaning for --plan — it is inherently a preview and writes only
# its run folder.
if [ "$PLAN" = true ]; then
  if [ -n "$TARGET_TRACK" ] || [ -n "$TARGET_DEPLOYMENT" ] || [ "$_to_count" -gt 0 ] \
     || [ "$BACKFILL_ONLY" = true ] || [ "$SYNC_FRAMEWORK" = true ]; then
    _upgrade_fail "--plan cannot be combined with a tier change, --backfill-only, or --sync-framework" \
                  "--plan stages a read-only framework update plan (docs/updates/<run>/); it must run on its own." \
                  "run --plan alone, review the plan, then apply separately." \
                  "track='$TARGET_TRACK' deployment='$TARGET_DEPLOYMENT' to_count=$_to_count backfill_only=$BACKFILL_ONLY sync_framework=$SYNC_FRAMEWORK"
    exit 1
  fi
fi

# BL-018: --validate-only — emit resolved arg JSON and exit before any project read or mutation.
# Requires at least one upgrade target so the resolved JSON has actionable content.
if [ "$VALIDATE_ONLY" = true ]; then
  if [ -z "$TARGET_TRACK" ] && [ -z "$TARGET_DEPLOYMENT" ] && [ "$_to_count" -eq 0 ]; then
    _upgrade_fail "--validate-only requires at least one upgrade target" \
                  "no --track, --deployment, or --to-* flag was specified." \
                  "re-run with one of: --track <T>, --deployment <D>, --to-production, --to-sponsored-poc, --to-private-poc." \
                  "no_target_flag=true"
    exit 1
  fi
  jq -n \
    --arg ts "$(date -u +%FT%TZ)" \
    --arg track "$TARGET_TRACK" \
    --arg deployment "$TARGET_DEPLOYMENT" \
    --argjson to_production    "$([ "$TO_PRODUCTION" = true ]    && echo true || echo false)" \
    --argjson to_sponsored_poc "$([ "$TO_SPONSORED_POC" = true ] && echo true || echo false)" \
    --argjson to_private_poc   "$([ "$TO_PRIVATE_POC" = true ]   && echo true || echo false)" \
    --argjson non_interactive  "$([ "$NON_INTERACTIVE" = true ]  && echo true || echo false)" \
    '{
      _validated: true,
      _resolved_at: $ts,
      target_track:      (if $track == ""      then null else $track      end),
      target_deployment: (if $deployment == "" then null else $deployment end),
      to_production:    $to_production,
      to_sponsored_poc: $to_sponsored_poc,
      to_private_poc:   $to_private_poc,
      non_interactive:  $non_interactive,
      validate_only:    true
    }'
  exit 0
fi

# --- BL-015 / BL-080 / BL-081: honor the pending-approval sentinel BEFORE the
# shared idempotent backfill block ---
# The idempotent backfill block below — and the --backfill-only CDF asset
# refresh that follows its short-circuit — mutate .claude/framework/, the
# manifest, host config, and .claude/skills/ on BOTH paths (the block runs
# before the --backfill-only short-circuit, so the full-upgrade path executes
# it too). Both paths must therefore block on the sentinel HERE, before the
# block runs, so a sentinel-blocked run of either path mutates nothing.
#
# Two call sites so each path fires the guard exactly once — the SAME
# _bl015_sentinel_guard so detection can never drift:
#   • --backfill-only path (BL-080, PR #144): the gated call just below.
#   • full-upgrade path (BL-081): the gated one-liner below it. Before BL-081
#     the full path guarded only further down (after guard_not_in_framework),
#     AFTER this block — so a sentinel-blocked full upgrade printed
#     "[OK] Vendored skills synced…" and wrote .claude/skills/ + manifest
#     fields before it blocked. The guard now precedes the block on both paths.
if [ "$BACKFILL_ONLY" = true ]; then
  _bl015_sentinel_guard
fi
# BL-081: the full-upgrade path (everything except --backfill-only) blocks on
# the sentinel here too, before the block below mutates .claude/skills/ or the
# manifest. Gated to the full path so the --backfill-only guard above stays the
# sole guard for its path — keeping the two mutation proofs independent (see
# tests/test-upgrade-sentinel-block.sh T6 for backfill-only, T7 for the full
# path). Kept as a one-liner so the two guard calls stay textually distinct.
if [ "$BACKFILL_ONLY" != true ]; then _bl015_sentinel_guard; fi

# --- Idempotent manifest backfills (run before target-flag check) ---
# These migrate pre-existing projects to the current schema without
# requiring the operator to also pick a track / deployment / POC
# transition. Idempotent — both block on `! jq -e '.<field>'` so a
# second run is a no-op.
#
# BL-099: factored into a function (behavior + ordering UNCHANGED for the
# --backfill-only and full-upgrade paths — those still call it inline at this
# exact point; the sentinel-block suite proves byte-compat) so the
# --sync-framework path can invoke it AFTER its guards + source-check instead of
# before them.
#
# _bl377_rebaseline_note — `## BL-377:`'s note, printed by whichever step
# replaced scripts/lib/tdd-classify.sh while a .claude/test-debt.json exists:
# the BL-088 loop below, or (`## BL-394:`) the script sync when the loop left
# an edited classifier to it (# BL-394-REBASELINE-SYNC). Defined here, before
# the backfill's first call.
_bl377_rebaseline_note() {
  print_warn "scripts/lib/tdd-classify.sh changed with this upgrade: the test-file classifier is no longer the one .claude/test-debt.json was written with (BL-377)."
  print_warn "  That baseline may list test files as untested implementation, and \"a file in it that you change has to leave it\" then applies to test files."
  print_warn "  This upgrade never re-baselines. To re-census through the classifier it just installed (the rewrite keeps the ledger's audit row), run from this project's folder:"
  print_warn "    bash \"$SCRIPT_DIR/lib/adopt/adopt-test-debt.sh\" --write --root ."   # lint-module-dependencies: allow operator-facing prose, the re-baseline command the BL-377 note prints; core sources and runs nothing from the adoption module here
}

# ── Backups before a replace (`## BL-394:`, `## BL-398:`) ────────────────────
# Defined here, before the backfill's first call: --backfill-only and a tier
# change run _run_idempotent_backfill inline below, and its BL-088 loop keeps an
# edited copy through these on every path (`## BL-398:`, Karl's ruling U1).

# _bl099_write_ok <rc> <src> <dst> — the write-status check (# BL-099-APPLY-STATUS):
# the write's exit status AND a byte re-read. Why both halves are load-bearing is
# under "WRITE-STATUS CHECK", above _bl099_doc_apply.
_bl099_write_ok() {
  [ "$1" -eq 0 ] && cmp -s "$2" "$3"
}

# _bl333_matrix_in_history <rel> <dst> — are <dst>'s bytes a version of <rel> the
# framework itself shipped? 0, printing the OLDEST commit `git log --find-object`
# lists — the one that committed those bytes, not the one that later replaced
# them: yes. 1: the framework's history of <rel> holds no such blob (the pathspec
# matters: the same bytes shipped as another file are no match). 2: there is no
# history to read — the framework is not a git checkout of its own (an unpacked
# archive, or a directory inside some other repository) or git cannot read its log
# (no commits). 3: no such blob, but the clone is shallow, so its history may stop
# before that version. The blob is hashed with --no-filters: the project's raw bytes.
_bl333_matrix_in_history() {
  local rel="$1" dst="$2" top="" blob="" hit=""
  top="$(git -C "$ORCHESTRATOR_ROOT" rev-parse --show-toplevel 2>/dev/null)" && [ "$top" -ef "$ORCHESTRATOR_ROOT" ] || return 2   # BL-333-MATRIX-HISTORY-ROOT
  blob="$(git -C "$ORCHESTRATOR_ROOT" hash-object --no-filters -- "$dst" 2>/dev/null)" && hit="$(git -C "$ORCHESTRATOR_ROOT" log --reverse --format=%h --find-object="$blob" -- "$rel" 2>/dev/null)" || return 2   # BL-333-MATRIX-HISTORY-READ
  [ -n "$hit" ] || { [ "$(git -C "$ORCHESTRATOR_ROOT" rev-parse --is-shallow-repository 2>/dev/null)" = true ] && return 3; return 1; }   # BL-333-MATRIX-HISTORY-MISS
  printf '%s\n' "$hit" | sed -n 1p   # BL-333-MATRIX-HISTORY-SAY
}

# _bl394_needs_archive <rel> <dst> — `## BL-394:` rc 0 iff the project's copy
# <dst> (an ABSOLUTE path) of the shipped script <rel> must be kept before a sync
# replaces it with the framework's (callers have already found the two differ).
# Karl's ruling O1 (2026-12-10): keep an edited copy. With a currency.files{}
# row, the row decides: a copy whose sha equals it (what the project last
# received) is replaced with no backup, and any other copy — an older shipped
# version restored on purpose included — is kept, because the freshness check
# names it a local edit that "a sync would archive-and-replace" (Karl's ruling
# Q1, 2026-12-14). With NO row (no currency block, an untracked file) the
# framework's history decides: bytes that are a version of <rel> it shipped
# (_bl333_matrix_in_history rc 0) are replaced with no backup, so a project with
# no block, whose scripts never get rows, is not backed up on every sync; bytes
# it never shipped, or no history this sync can read (rc 1, 2 or 3), are kept.
# The history lookup runs git -C in the framework, where a relative <dst> would
# name the framework's own file.
# Needs lib/currency-manifest.sh: --sync-framework sources it up front; the
# other callers of the BL-088 loop (`## BL-398:`) load it here, on first use.
_bl394_needs_archive() {
  local rel="$1" dst="$2" row="" disk=""
  [ -f "$dst" ] || return 1   # BL-394-NOTHING-TO-KEEP
  # shellcheck source=/dev/null
  command -v soif_currency_file_field >/dev/null 2>&1 || . "$SCRIPT_DIR/lib/currency-manifest.sh"   # BL-398-NEEDS-LIB
  row="$(soif_currency_file_field "$PROJECT_ROOT/.claude/manifest.json" "$rel" sha256)" || row=""
  row="${row#\\}"   # a row stamped before `## BL-363:` can carry shasum's `\` prefix
  disk="$(soif_currency_sha256 "$dst")" || disk=""
  if [ -n "$row" ] && [ "$row" = "$disk" ]; then return 1; fi   # BL-394-UNEDITED
  if [ -z "$row" ] && _bl333_matrix_in_history "$rel" "$dst" >/dev/null; then return 1; fi   # BL-394-SHIPPED-BYTES
  return 0
}

# _bl398_bak_name <file> — `## BL-398:` the name a dated backup of <file> takes:
# <file>.bak.<YYYY-MM-DD>, or .bak.<YYYY-MM-DD>.2, .3, … when that name is taken
# (a file, a directory, or a link, live or dangling), so an earlier backup is
# never overwritten. The one naming rule for every upgrade backup: the script
# sync and the BL-088 loop (through _bl398_keep_bak), the reference-doc
# overwrite and the tool-matrix update (Karl's ruling V1).
_bl398_bak_name() {
  local f="$1" day="" bak="" n=1
  day="$(date -u +%Y-%m-%d)"
  bak="$f.bak.$day"
  while [ -e "$bak" ] || [ -L "$bak" ]; do n=$((n + 1)); bak="$f.bak.$day.$n"; done   # BL-394-BAK-NO-CLOBBER
  printf '%s\n' "$bak"
}

# _bl398_keep_bak <file> — keep a verified, no-clobber, dated backup of <file>
# beside it. Prints the backup's path either way; rc 0 when the copy landed and
# re-reads byte-identical (_bl099_write_ok), rc 1 when it did not, after removing
# whatever fragment the failed copy left. The caller refuses the replace on rc 1.
_bl398_keep_bak() {
  local f="$1" bak="" rc=0
  bak="$(_bl398_bak_name "$f")"
  printf '%s\n' "$bak"
  cp "$f" "$bak" 2>/dev/null || rc=$?
  if _bl099_write_ok "$rc" "$f" "$bak"; then return 0; fi   # BL-398-BAK-KEEP
  rm -f "$bak" 2>/dev/null || true
  return 1
}

_run_idempotent_backfill() {
# BL-177-BACKFILL-GUARD — structural, whatever the caller: no project root, or
# a root with neither project marker, and the backfill writes nothing. Before
# this, blocks 5 and 6 below (skills sync, BL-088 copies) wrote into the
# invocation directory.
[ -n "${PROJECT_ROOT:-}" ] || return 0
( cd "$PROJECT_ROOT" || exit 0
  [ -f .claude/phase-state.json ] || [ -f .claude/manifest.json ] || exit 0
  # --- Host-aware migration (spec 2026-04-21) ---
  # Projects created before the host-aware gate need the flat CI template
  # layout migrated into per-host subfolders and the manifest backfilled
  # with a host field. Idempotent on already-migrated projects.
  if [ -d templates/pipelines/ci ] && [ ! -d templates/pipelines/ci/github ] && ls templates/pipelines/ci/*.yml >/dev/null 2>&1; then
    print_step "Migrating flat CI template layout → per-host subfolders"
    mkdir -p templates/pipelines/ci/github templates/pipelines/release/github
    for f in templates/pipelines/ci/*.yml; do
      [ -f "$f" ] && (git mv "$f" "templates/pipelines/ci/github/$(basename "$f")" 2>/dev/null || mv "$f" "templates/pipelines/ci/github/$(basename "$f")")
    done
    for f in templates/pipelines/release/*.yml; do
      [ -f "$f" ] && (git mv "$f" "templates/pipelines/release/github/$(basename "$f")" 2>/dev/null || mv "$f" "templates/pipelines/release/github/$(basename "$f")")
    done
    print_ok "CI/release templates moved to github/ subfolders"
  fi

  if [ -f .claude/manifest.json ] && ! jq -e '.host' .claude/manifest.json >/dev/null 2>&1; then
    print_step "Backfilling manifest.json 'host' field"
    print_info "Manifest predates the host-aware gate — inferring host from git remote"
    host_url=$(git remote get-url origin 2>/dev/null || echo "")
    case "$host_url" in
      *github.com*)    inferred_host="github" ;;
      *gitlab*)        inferred_host="gitlab" ;;
      *bitbucket.org*) inferred_host="bitbucket" ;;
      *)               inferred_host="other" ;;
    esac
    jq --arg h "$inferred_host" '.host = $h' .claude/manifest.json > .claude/manifest.json.tmp \
      && mv .claude/manifest.json.tmp .claude/manifest.json
    print_ok "host set to '$inferred_host' (verify via scripts/check-gate.sh --backfill-host if wrong)"
  fi

  # --- BL-030 manifest backfill (post-PR #48 safety contract) ---
  # Pre-BL-030 projects have no .enforcement_level / .deployment /
  # .poc_mode in manifest.json. After PR #48, assert_choosable's jq
  # default (.deployment // "personal") silently treated those projects
  # as choosable, letting reconfigure-project.sh --enforcement-level no
  # bypass baseline §2.5 tier-forcing for organizational/sponsored_poc /
  # organizational/production projects. This block backfills the three
  # fields from phase-state.json (canonical post-S2-cluster-4 source),
  # forces enforcement_level=strict (no auto-relaxation on the upgrade
  # path), installs the filesystem gate, initializes the detection
  # baseline, and writes an enforcement_level_set audit row sourced
  # 'upgrade-backfill' so the lifecycle is traceable.
  # BL-180-BACKFILL-EMPTY: an EMPTY enforcement_level counts as ABSENT.
  # The old gate was `! jq -e '.enforcement_level' …`, and `jq -e` on the empty
  # string prints "" and EXITS 0 — so a manifest carrying `enforcement_level: ""`
  # looked already-migrated and this block was skipped. That made an empty value
  # strictly WORSE than a missing one: it defeated the migration written for
  # exactly this, and every project born on init.sh's pre-BL-180 INTERACTIVE
  # path carried it (see # BL-180-ENFORCEMENT-DEFAULT in init.sh). Nothing else
  # repaired those projects either — read_enforcement_level maps "" → strict, so
  # every lib-mediated diagnostic reported them as strict while the commit-time
  # gate was absent, and no operator had a reason to run reconfigure.
  #
  # `jq -r '.enforcement_level // ""'` collapses BOTH shapes to the empty string
  # (`null // ""` → "", `"" // ""` → ""), while a real level passes through
  # verbatim, so `-z` fires on absent-or-empty and NEVER on a legitimately
  # chosen tier — an explicit `light` still survives untouched (pinned by T10 of
  # tests/test-upgrade-bl030-backfill.sh, alongside T8/T9 for the repair itself).
  # A malformed manifest makes jq fail with empty stdout, which triggers the
  # backfill exactly as the old `! jq -e` did — the behaviour there is unchanged.
  if [ -f .claude/manifest.json ] \
     && [ -z "$(jq -r '.enforcement_level // ""' .claude/manifest.json 2>/dev/null)" ]; then
    print_step "Backfilling manifest.json BL-030 fields (deployment, poc_mode, enforcement_level)"
    mig_deployment=""
    mig_poc=""
    if [ -f .claude/phase-state.json ]; then
      # BL-095: parse via the # BL-095-STATE-READERS fence (lib/helpers-core.sh).
      mig_deployment=$(soif_read_deployment .claude/phase-state.json)
      mig_poc=$(soif_read_poc_mode .claude/phase-state.json)
      [ "$mig_deployment" = "null" ] && mig_deployment=""
      [ "$mig_poc" = "null" ] && mig_poc=""
    fi
    if [ -z "$mig_deployment" ]; then
      print_warn "phase-state.json lacks .deployment — assuming 'personal' for backfill."
      print_warn "If this project is organizational, re-run upgrade-project.sh after the backfill:"
      print_warn "  scripts/upgrade-project.sh --deployment organizational"
      mig_deployment="personal"
    fi
    if [ -n "$mig_poc" ]; then
      jq --arg dep "$mig_deployment" --arg pm "$mig_poc" \
        '. + {deployment: $dep, poc_mode: $pm, enforcement_level: "strict"}' \
        .claude/manifest.json > .claude/manifest.json.tmp \
        && mv .claude/manifest.json.tmp .claude/manifest.json
    else
      jq --arg dep "$mig_deployment" \
        '. + {deployment: $dep, poc_mode: null, enforcement_level: "strict"}' \
        .claude/manifest.json > .claude/manifest.json.tmp \
        && mv .claude/manifest.json.tmp .claude/manifest.json
    fi
    if [ ! -f .claude/last-checked-commit.txt ]; then
      git rev-parse HEAD 2>/dev/null > .claude/last-checked-commit.txt || true
    fi
    if [ -x "scripts/install-filesystem-gates.sh" ]; then
      # BL-209-INSTALLER-STDERR — stdout suppressed, stderr NOT. Best-effort
      # (|| true), but the installer's reason for refusing must still reach the
      # operator; `2>&1` sent it to /dev/null with the rest.
      bash scripts/install-filesystem-gates.sh --install "$(pwd)" >/dev/null || true
    fi
    [ -f .claude/bypass-audit.json ] || echo "[]" > .claude/bypass-audit.json
    bf_ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    bf_row=$(jq -nc \
      --arg ts "$bf_ts" \
      --arg dep "$mig_deployment" \
      --arg pm "$mig_poc" \
      '{timestamp:$ts, session_id:null, type:"enforcement_level_set", actor:"framework",
        enforcement_level_at_event:"strict",
        details:{level:"strict", deployment:$dep, poc_mode:$pm, source:"upgrade-backfill"},
        user_response:"n/a", final_outcome:"recorded_only"}')
    bf_tmp=$(mktemp)
    jq --argjson r "$bf_row" '. + [$r]' .claude/bypass-audit.json > "$bf_tmp" \
      && mv "$bf_tmp" .claude/bypass-audit.json
    print_ok "BL-030 fields backfilled: deployment=$mig_deployment poc_mode=${mig_poc:-null} enforcement_level=strict"
    print_info "To choose a less strict level (personal/choosable projects only):"
    print_info "  scripts/reconfigure-project.sh --enforcement-level <light|no> --confirm-pitfalls"
  fi

  # --- BL-270: mode vocabulary repair -------------------------------------
  # BL-270-MODE-VOCABULARY-BACKFILL. `mode` and `deployment` are separate
  # manifest fields with separate vocabularies — mode is personal|org,
  # deployment is personal|organizational. Adoption's manifest writer fed ONE
  # value to both, so every project adopted before that fix carries
  # `mode: "organizational"`, a word no reader of `mode` knows.
  # `host_verify_protection` gates its org-only branch-protection rules on the
  # literal "org", so those projects had the required-approving-review and
  # required-status-check assertions skipped and were told they passed.
  #
  # THE PREDICATE DIFFERS FROM THE TWO MANIFEST-FIELD BLOCKS ABOVE, AND IT IS
  # SAID OUT LOUD RATHER THAN LEFT TO BE DISCOVERED. The host block and the
  # BL-030 block both guard on the field being ABSENT; this one guards on it
  # being PRESENT AND INVALID — a value outside the mode vocabulary — because
  # the defect WROTE a value rather than omitting one. That is not a departure
  # from this function's contract: of its five blocks only those two key on
  # absence, while the BL-174 gitignore, vendored-skills and BL-088 blocks all
  # rewrite content that already exists. The shared contract is "migrate a
  # pre-existing project to the current schema without making the operator pick
  # a tier transition", which is this block's job exactly.
  #
  # Idempotent by the same standard as its neighbours: an absent or
  # already-valid `mode` is left untouched, so a second run is a no-op.
  #
  # ORDERING. It sits after the BL-030 block, but NOT because of a dependency —
  # an earlier cut of this comment claimed BL-030 "guarantees `deployment` is
  # present" and that was wrong twice over. This block reads `phase-state.json`
  # itself and falls back to it, so moving it above BL-030 produces identical
  # results; and BL-030 only runs when `enforcement_level` is absent-or-empty,
  # so it guarantees nothing in the general case. The order is conventional,
  # matching the manifest-field blocks above, and nothing here depends on it.
  #
  # What the order DOES create is the hazard the guard below closes: when
  # `phase-state.json` carries no `.deployment`, BL-030 prints "assuming
  # 'personal' for backfill" and WRITES that guess into the manifest. Reading it
  # back as fact would let this block print `[OK] mode repaired: organizational
  # -> personal` and silently demote an organizational project — the same class
  # of outcome this block exists to prevent. It refuses to derive from a
  # DISAGREEMENT, so it must not derive from an INVENTION either.
  #
  # Dependencies: `jq` only, as its neighbours. python3 is already a hard
  # dependency of this script and is recorded as followup F-012; this block
  # adds nothing to that.
  if [ -f .claude/manifest.json ]; then
    bl270_mode="$(jq -r '.mode // ""' .claude/manifest.json 2>/dev/null)"
    case "$bl270_mode" in
      ''|personal|org) ;;   # absent, or already the mode vocabulary
      *)
        # Through the shared reader, not an inline jq — `## BL-095:` retired every
        # inline `.deployment` parse behind `soif_read_deployment`, and its suite
        # (T-no-inline-parse-left) refuses a new one. Same normalisation as the
        # phase-state read below: the helper answers "null" for an absent key.
        bl270_dep="$(soif_read_deployment .claude/manifest.json)"
        [ "$bl270_dep" = "null" ] && bl270_dep=""
        bl270_ps=""
        if [ -f .claude/phase-state.json ]; then
          # BL-095: through the # BL-095-STATE-READERS fence, as the BL-030
          # sibling does — not a second raw parse of the same key.
          bl270_ps="$(soif_read_deployment .claude/phase-state.json)"
          [ "$bl270_ps" = "null" ] && bl270_ps=""
        fi
        [ -z "$bl270_dep" ] && bl270_dep="$bl270_ps"
        if [ -z "$bl270_ps" ]; then
          # PHASE-STATE IS THE AUTHORITY, and without it the manifest's
          # `deployment` cannot be trusted: on exactly this input the BL-030
          # block above writes a WARNED GUESS of "personal". Deriving `mode`
          # from a guess and announcing it as a repair is the failure this
          # block exists to prevent, so refuse and carry BL-030's own remedy.
          print_warn "phase-state.json records no 'deployment' — mode left as '$bl270_mode'."
          print_warn "  The manifest's deployment may be the BL-030 backfill's assumed default."
          print_warn "  Set it for real, then re-run:  scripts/upgrade-project.sh --deployment organizational"
        elif [ -n "$bl270_ps" ] && [ -n "$bl270_dep" ] && [ "$bl270_ps" != "$bl270_dep" ]; then
          # REFUSE on a disagreement. With the two records in conflict there is
          # no correct mode to derive, and guessing writes a value that matches
          # one record while contradicting the other — which is the shape of the
          # defect being repaired. Warn and leave it: a backfill never aborts the
          # upgrade, which is the posture of every block in this function.
          print_warn "manifest.json and phase-state.json disagree about deployment — mode left as '$bl270_mode'."
          print_warn "  manifest.json:    deployment = $bl270_dep"
          print_warn "  phase-state.json: deployment = $bl270_ps"
        else
          # The SAME derivation adoption now uses, not a second one.
          bl270_want="$bl270_dep"
          [ "$bl270_want" = "organizational" ] && bl270_want="org"
          case "$bl270_want" in
            personal|org)
              print_step "Repairing manifest.json 'mode' (BL-270 vocabulary)"
              jq --arg m "$bl270_want" '.mode = $m' .claude/manifest.json > .claude/manifest.json.tmp \
                && mv .claude/manifest.json.tmp .claude/manifest.json
              print_ok "mode repaired: $bl270_mode -> $bl270_want (derived from deployment=$bl270_dep)"
              ;;
            *)
              print_warn "cannot derive 'mode': deployment is '${bl270_dep:-<absent>}' (expected personal|organizational) — mode left as '$bl270_mode'."
              ;;
          esac
        fi
        ;;
    esac
  fi

  # --- BL-174: gitignore sidecar ignore-line backfill ---------------------
  # init.sh's generate_gitignore() is the ONLY writer of the operational-state
  # ignore lines, so an UPGRADED project picks up the receipt-WRITING gate
  # behavior (the install-filesystem-gates.sh re-run above) but never the
  # matching .gitignore lines. Net: .claude/last-gate-pass.txt (BL-161) and its
  # sibling .claude/last-checked-commit.txt (BL-030) sit UNTRACKED, and a
  # downstream `git add -A` would TRACK them — resurrecting the dirty-chase
  # BL-161 / BL-030 removed. Idempotent append-if-missing: `grep -qxF` guards
  # each EXACT line so a re-run is a byte-no-op. Best-effort (|| true) — a
  # gitignore hiccup must never fail the upgrade. Creates .gitignore if wholly
  # absent, mirroring the create-if-missing posture of the last-checked-commit.txt
  # / bypass-audit.json siblings above.
  #
  # GATED on the generated-project marker (.claude/manifest.json), matching the
  # host-field and BL-030 sibling backfills above: the enclosing subshell does
  # `cd "$PROJECT_ROOT"`, and on a projectless / in-framework invocation
  # PROJECT_ROOT is empty so that `cd` no-ops and cwd stays the invocation dir
  # (e.g. the framework repo). Without this gate the block would append its two
  # lines to the framework's OWN .gitignore. NOTE: not every sibling block in
  # this function carries such a gate — the vendored-skills sync and the BL-088
  # source-closure copy have NO project gate and do write outside generated
  # projects today; that structural gap is tracked as BL-177.
  # BL-174-GITIGNORE-BACKFILL START
  if [ -f .claude/manifest.json ]; then
    if [ ! -f .gitignore ]; then
      : > .gitignore || true
    fi
    _bl174_added=0
    if ! grep -qxF '.claude/last-checked-commit.txt' .gitignore 2>/dev/null; then
      {
        printf '\n# BL-030 operational state — the detection baseline file. Not project\n'
        printf '# content; ignored so the SessionStart detector and init.sh finish clean.\n'
        printf '.claude/last-checked-commit.txt\n'
      } >> .gitignore && _bl174_added=1 || true
    fi
    if ! grep -qxF '.claude/last-gate-pass.txt' .gitignore 2>/dev/null; then
      {
        printf '\n# BL-161 operational state — the terminal-commit gate-ran receipt written by\n'
        printf '# .git/hooks/framework-gate.sh on every CLEAN strict-mode commit. Not project\n'
        printf '# content; ignored (like its sibling above) so it never dirties the tree.\n'
        printf '.claude/last-gate-pass.txt\n'
      } >> .gitignore && _bl174_added=1 || true
    fi
    if ! grep -qxF '.claude/tool-usage.json' .gitignore 2>/dev/null; then
      {
        printf '\n# BL-236-LEDGER-IGNORE — the MCP tool-usage ledger. Per-session mutable\n'
        printf '# runtime state, mutated after EVERY MCP tool call, and (since BL-233) the\n'
        printf '# MCP gate ledger — so a COMMITTED copy is shared state a clone inherits.\n'
        printf '# Ignoring it stops new commits; an ALREADY-tracked copy needs one manual\n'
        printf '# step the framework will not take for you:\n'
        printf '#     git rm --cached .claude/tool-usage.json\n'
        printf '.claude/tool-usage.json\n'
      } >> .gitignore && _bl174_added=1 || true
    fi
    if ! grep -qxF '.claude/claude-commits.jsonl' .gitignore 2>/dev/null; then
      {
        printf '\n# BL-324 operational state — the Claude-commit ledger. Written after each\n'
        printf '# agent commit, so a tracked copy would be modified after every one of them.\n'
        printf '.claude/claude-commits.jsonl\n'
      } >> .gitignore && _bl174_added=1 || true
    fi
    # `## BL-358:` the lock files of scripts/lib/lock.sh, which this sync
    # brings. A SIGKILL can leave one, and a committed one holds every clone's
    # writers: the phase-gate and audit writers never break a stale lock.
    if ! grep -qxF '.claude/*.json.lock' .gitignore 2>/dev/null; then
      {
        printf '\n# BL-358: the lock files of scripts/lib/lock.sh. A SIGKILL can leave one;\n'
        printf '# committed, it would hold every clone'"'"'s writers.\n'
        printf '.claude/*.json.lock\n'
      } >> .gitignore && _bl174_added=1 || true   # BL-358-GITIGNORE-BACKFILL
    fi
    if ! grep -qxF '.claude/tool-usage.json.lock.break' .gitignore 2>/dev/null; then
      printf '.claude/tool-usage.json.lock.break\n' >> .gitignore && _bl174_added=1 || true
    fi
    # `## BL-374:` the Guardrails watchdog's ledger: `cdf_run_limited` appends a row
    # per kill and writes no .gitignore (the runaway-scan hook only reports).
    if ! grep -qxF '.claude/watchdog.jsonl' .gitignore 2>/dev/null; then
      {
        printf '\n# BL-374 operational state — the Development Guardrails watchdog ledger: one row\n'
        printf '# per process tree killed by cdf_run_limited. Per-clone runtime state, not\n'
        printf '# project content. A copy committed before this line needs, once:\n'
        printf '#     git rm --cached .claude/watchdog.jsonl\n'
        printf '.claude/watchdog.jsonl\n'
      } >> .gitignore && _bl174_added=1 || true   # BL-374-GITIGNORE-BACKFILL
    fi
    if [ "$_bl174_added" -eq 1 ]; then
      print_ok "gitignore sidecar ignore-lines backfilled (BL-174)"
    fi
    unset _bl174_added
  fi
  # BL-174-GITIGNORE-BACKFILL END

  # --- Vendored-skills sync (audit code-upgrade-project-3, S3 sweep) ---
  # init.sh's skill-install block (init.sh ~line 1239) enumerates each
  # vendored skill explicitly. Skills shipped after a project was created
  # (grill-with-docs, session-handoff, sweep-triage, zoom-out) never reach
  # those projects on re-init. Iterating templates/generated/skills/*/ keeps
  # the upgrade automatically in sync as new skills are added — no edits
  # to upgrade-project.sh needed when a new skill lands. Lives inside the
  # backfill block so --backfill-only picks it up (parallel to BL-030 and
  # host-aware backfills). Idempotent: cp overwrites identically; the -ef
  # self-copy guard handles the in-framework-repo invocation.
  SKILLS_SRC_DIR="$ORCHESTRATOR_ROOT/templates/generated/skills"
  if [ -d "$SKILLS_SRC_DIR" ]; then
    mkdir -p .claude/skills
    for skill_src in "$SKILLS_SRC_DIR"/*/; do
      [ -d "$skill_src" ] || continue
      skill_name=$(basename "$skill_src")
      skill_dest=".claude/skills/$skill_name"
      # Self-copy guard mirroring the helper-script block at the end of
      # this script: when invoked from inside the framework repo, source
      # and destination resolve to the same path and cp would error
      # under set -euo pipefail.
      if [ -d "$skill_dest" ] && [ "$skill_src" -ef "$skill_dest/" ]; then
        continue
      fi
      mkdir -p "$skill_dest"
      [ -f "$skill_src/SKILL.md" ] && cp "$skill_src/SKILL.md" "$skill_dest/"
      [ -f "$skill_src/NOTICE" ]   && cp "$skill_src/NOTICE"   "$skill_dest/"
    done
    print_ok "Vendored skills synced into .claude/skills/ (code-upgrade-project-3)"
  fi

  # --- BL-088: scaffold source-closure backfill ---------------------------
  # init.sh's copy list omitted several sourced gate dependencies, so projects
  # scaffolded before the fix lack them and the sourcing gate breaks silently:
  #   • scripts/lib/tdd-classify.sh — pre-commit-gate.sh's silent-skip source
  #     loop no-op'd the tier-keyed TDD hard block (a test-less feat: commit in
  #     a Sponsored-POC project was ALLOWED). This block restores enforcement.
  #   • scripts/lib/phase2-state.sh — check-gate.sh sources it unguarded.
  #   • scripts/lib/cdf-refresh.sh  — upgrade sources it to sync CDF assets.
  #   • scripts/run-phase3-validation.sh — check-phase-gate.sh's Phase-3→4 gate
  #     auto-runs / points the operator at it.
  # Lives inside the backfill subshell (after the BL-015 sentinel guard, per
  # BL-081 ordering) so BOTH --backfill-only and the full upgrade heal it.
  # Idempotent: cp overwrites identically; the -ef self-copy guard skips the
  # in-framework-repo invocation (source and dest resolve to the same file).
  #   • scripts/lib/guardrails.sh, lib/bypass-audit.sh, lib/bypass-patterns.sh
  #     — `## BL-320:` (review round 1, R-3). The refreshed pending-approval.sh
  #     and bypass detector source them: without guardrails.sh `--offer`
  #     refuses every question, and a bypass-audit.sh from before BL-320 has no
  #     reader for the user's picks. A tier change refreshes the writer below,
  #     so the libs it needs ship here, for every path.
  #   • scripts/lib/lock.sh — `## BL-358:` bypass-audit.sh and
  #     run-phase3-validation.sh, both refreshed here, refuse every write
  #     without the lock it defines.
  if [ -d scripts ]; then
    mkdir -p scripts/lib
    _bl088_list="lib/tdd-classify.sh lib/phase2-state.sh lib/cdf-refresh.sh run-phase3-validation.sh"
    _bl088_list="$_bl088_list lib/guardrails.sh"   # BL-320-UP-CLOSURE-GR
    _bl088_list="$_bl088_list lib/bypass-audit.sh lib/bypass-patterns.sh"   # BL-320-UP-CLOSURE-BA
    _bl088_list="$_bl088_list lib/lock.sh"   # BL-358-UP-CLOSURE-LOCK
    for _bl088_rel in $_bl088_list; do
      _bl088_src="$SCRIPT_DIR/$_bl088_rel"
      _bl088_dst="scripts/$_bl088_rel"
      [ -f "$_bl088_src" ] || continue
      if [ -e "$_bl088_dst" ] && [ "$_bl088_src" -ef "$_bl088_dst" ]; then
        continue
      fi
      # `## BL-394:` a copy that must be kept before it is replaced
      # (_bl394_needs_archive). On --sync-framework it is left to the script sync,
      # which runs next, keeps it as a verified dated .bak, and refuses the
      # replacement when it cannot; every script in this list is in the set the
      # script sync copies. `## BL-398:` (Karl's ruling U1) every other caller —
      # --backfill-only, a tier change — keeps it here, through the same
      # _bl398_keep_bak. A backup that does not land STOPS the upgrade: this
      # subshell exits 1, and the caller's errexit ends the run with it. On a tier
      # change that is before any change of track, deployment or mode (this
      # backfill runs ahead of all of it), so the same command re-run after the
      # fix finishes the job.
      _bl088_bak=""
      if ! cmp -s "$_bl088_src" "$_bl088_dst" 2>/dev/null \
         && _bl394_needs_archive "scripts/$_bl088_rel" "$PROJECT_ROOT/$_bl088_dst"; then
        [ "$SYNC_FRAMEWORK" != true ] || continue   # BL-394-BACKFILL-DEFER
        if ! _bl088_bak="$(_bl398_keep_bak "$PROJECT_ROOT/$_bl088_dst")"; then   # BL-398-BACKFILL-KEEP
          print_fail "REFUSING to replace scripts/$_bl088_rel — could not write a verified backup of the copy it would replace at ${_bl088_bak#"$PROJECT_ROOT"/}. Your copy is untouched, and the upgrade stops here; fix the destination (permissions / disk space) and re-run the same command."
          exit 1   # BL-398-BACKFILL-REFUSE
        fi
      fi
      # `## BL-377:` fix bullet 4, option A (Karl, 2026-12-01). This copy can
      # bring a test-file classifier the project's test-debt baseline was not
      # censused with (PR #542 taught it the Swift and Kotlin Multiplatform
      # layouts), and such a baseline lists test files as untested — "a file
      # in it that you change has to leave it" then applies to test files.
      # The upgrade never re-baselines unasked; it says so, once, with the
      # command, when BOTH hold: this copy CHANGES scripts/lib/tdd-classify.sh
      # (compared BEFORE the cp — an absent destination fails cmp, so a
      # first-time copy counts) AND a .claude/test-debt.json exists to be
      # stale. What is copied, and when, is unchanged.
      _bl088_classifier_changed=0
      if [ "$_bl088_rel" = "lib/tdd-classify.sh" ] && ! cmp -s "$_bl088_src" "$_bl088_dst" 2>/dev/null; then _bl088_classifier_changed=1; fi   # BL-377-REBASELINE-NOTE
      cp "$_bl088_src" "$_bl088_dst"
      case "$_bl088_rel" in
        run-phase3-validation.sh) chmod +x "$_bl088_dst" ;;  # exec'd by the gate
      esac
      if [ -n "$_bl088_bak" ]; then print_ok "scripts/$_bl088_rel backfilled (BL-088 source-closure) — the copy it replaced is kept as ${_bl088_bak#"$PROJECT_ROOT"/}"   # BL-398-BACKFILL-SAY
      else print_ok "scripts/$_bl088_rel backfilled (BL-088 source-closure)"; fi
      if [ "$_bl088_classifier_changed" -eq 1 ] && [ -f .claude/test-debt.json ]; then   # BL-377-REBASELINE-TESTDEBT
        _bl377_rebaseline_note
      fi
    done
    unset _bl088_rel _bl088_src _bl088_dst _bl088_list _bl088_classifier_changed _bl088_bak
  fi
)
}

# BL-099: run the shared backfill inline for the EXISTING paths — byte-compatible
# ordering, exactly where the subshell used to execute. The --sync-framework path
# SKIPS it here and calls it later (after its guards + source-check) so a refused
# self-copy sync mutates nothing.
#
# BL-109 S3: --plan ALSO skips it (and never calls it) — --plan is read-only and
# must write nothing outside its run folder (invariant I1). The backfill mutates
# the manifest / host config / .claude/skills/, so it cannot run on the plan path.
if [ "$SYNC_FRAMEWORK" != true ] && [ "$PLAN" != true ]; then
  _run_idempotent_backfill
fi

# ================================================================
# BL-099 SLICE-A — same-tier framework sync (--sync-framework)
# ================================================================
# A DEDICATED flow (does NOT piggyback the pre-guard backfill above). Order:
#   (a) sentinel guard  — already fired above (the non-backfill one-liner)
#   (b) guard_not_in_framework (cwd = project root)
#   (c) SOURCE-CHECK — refuse running the project's OWN scripts/ copy (self-copy)
#   (d) shared idempotent backfill (post-guard; dry-run suppresses all writes)
#   (e) script sync (mechanical shipped-set from init.sh)   # BL-099-SYNC
#   (f) hooks (ask-first): commit-msg TDD gate + pre-commit fallback
#   + doc drift (7 verbatim reference docs; CLAUDE.md/PROJECT_INTAKE notice-only)
#   + tool matrix (templates/tool-matrix/*.json; BL-333): missing → copied; bytes equal
#     to any shipped version → replaced with a dated .bak, on every sync; bytes that
#     match none → the doc treatment; the copy and the replacement refuse a symbolic link
#   + pin manifest.soloFrameworkCommit (non-dry only)
# DRY_RUN is threaded through EVERYTHING: every step prints what it WOULD do and
# writes nothing (no tmp files, no CDF side effects, no manifest writes).

# Mirror a source file's mode onto its destination (GNU-first stat, BSD fallback)
# so a newly-shipped executable lands +x and a sourced lib stays 644.
#
# Review round 2 (MAJOR-A): this RETURNS the chmod's status instead of swallowing
# it — every mutating command in this slice is status-checked. A mode-mirror
# failure is not content corruption (the bytes landed), so callers WARN rather
# than fail the doc; but they must do that EXPLICITLY, never by ignoring the exit
# code. A source file with no readable mode is a no-op success (nothing to mirror).
_bl099_mirror_mode() {
  local mode
  mode="$(stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null || echo '')"
  [ -n "$mode" ] || return 0
  chmod "$mode" "$2" 2>/dev/null
}

# Resolve the project's primary language (tool-preferences → intake-progress →
# CLAUDE.md), for the commit-msg TDD-hook language gate.
_bl099_resolve_language() {
  local lang=""
  if [ -f "$PROJECT_ROOT/.claude/tool-preferences.json" ]; then
    lang="$(jq -r '.context.language // ""' "$PROJECT_ROOT/.claude/tool-preferences.json" 2>/dev/null || echo "")"
  fi
  if [ -z "$lang" ] && [ -f "$PROJECT_ROOT/.claude/intake-progress.json" ]; then
    lang="$(jq -r '.language // ""' "$PROJECT_ROOT/.claude/intake-progress.json" 2>/dev/null || echo "")"
  fi
  if [ -z "$lang" ] && [ -f "$PROJECT_ROOT/CLAUDE.md" ]; then
    lang="$(grep -m1 -i 'Primary Language' "$PROJECT_ROOT/CLAUDE.md" 2>/dev/null | sed 's/.*\*\* *//' | tr -d ' ' || true)"
  fi
  [ "$lang" = "null" ] && lang=""
  printf '%s' "$lang"
}

# ── INTERACTIVE-CONTEXT PREDICATE (review round 2, MINOR-C) ──────────────────
# Every BL-099 consent path used to inline `[ -t 0 ] && [ -z "$CI" ] && [ -z
# "$SOIF_NONINTERACTIVE" ]` and IGNORE this script's own NON_INTERACTIVE variable
# — even though --help advertises --non-interactive as "force non-interactive mode
# (skips Y/N confirmations even on a tty)". There is now ONE predicate, and
# NON_INTERACTIVE is a first-class member of it (identical semantics to
# SOIF_NONINTERACTIVE). All three consent paths (_bl099_hook_consent,
# _bl099_overwrite_consent, _bl099_doc_apply) go through it.
#
# Deliberately split in two: _bl099_stdin_is_tty isolates the ONE thing a test
# cannot fake without a pty. That lets T-non-interactive-flag-honored and
# T-doc-overwrite-default-is-N probe the REAL production functions (stubbing only
# the tty question) without weakening the shipped guard — production still calls
# the real `[ -t 0 ]`.
_bl099_stdin_is_tty() { [ -t 0 ]; }

_bl099_forced_noninteractive() {
  [ -n "${CI:-}" ] || [ -n "${SOIF_NONINTERACTIVE:-}" ] || [ "${NON_INTERACTIVE:-false}" = true ]
}

_bl099_interactive() {
  _bl099_stdin_is_tty && ! _bl099_forced_noninteractive
}

# Consent gate for a hook install/refresh: interactive → prompt (default Y);
# non-interactive → yes ONLY with the explicit --install-hooks authorization.
_bl099_hook_consent() {
  if _bl099_interactive; then
    prompt_yes_no "$1" "Y"
    return $?
  fi
  [ "$INSTALL_HOOKS" = true ]
}

# Extract the [open..close] marked region (inclusive) from a file.
_bl099_extract_region() {
  awk -v o="$2" -v c="$3" '$0==o{inr=1} inr{print} $0==c{inr=0}' "$1"
}

# Replace the [open..close] region of <file> in place with <genfn>'s output,
# preserving everything before the open marker and after the close marker
# byte-exact (bash-3.2 / BSD-awk safe — no multiline awk -v).
#
# BL-099 review round 1 (MINOR-3): the rewrite goes through `mktemp` (mode 600)
# and `mv`, so WITHOUT this the temp file's mode lands on the destination and a
# hook init.sh shipped 755 silently narrows (observed: 755 → 711 after the
# caller's `chmod +x`). Capture the destination's mode BEFORE the mv and restore
# it after; a file that somehow has no readable mode falls back to 755, the mode
# init.sh writes its hooks with.
_bl099_replace_region() {
  local file="$1" open="$2" close="$3" genfn="$4" tmp mode
  mode="$(stat -c '%a' "$file" 2>/dev/null || stat -f '%Lp' "$file" 2>/dev/null || echo '')"
  tmp="$(mktemp)"
  awk -v o="$open" '$0==o{exit} {print}' "$file" > "$tmp"
  "$genfn" >> "$tmp"
  awk -v c="$close" 'p{print} $0==c{p=1}' "$file" >> "$tmp"
  mv "$tmp" "$file"
  if [ -n "$mode" ]; then
    chmod "$mode" "$file" 2>/dev/null || true
  else
    chmod 755 "$file" 2>/dev/null || true
  fi
}

# _bl394_needs_archive is defined above _run_idempotent_backfill (`## BL-398:`).

# (e) SCRIPT SYNC — copy the mechanically-derived init.sh shipped set
# framework→project; one line per CHANGED file only; source-mode mirrored.
#
# Review round 4 (MINOR-5): the `cp "$src" "$dst"` below used to be UNCHECKED and
# followed by an UNCONDITIONAL `print_ok "  synced $rel"` — the exact silent-success
# shape (# BL-099-APPLY-STATUS) the doc-apply path was hardened against. A `cp` that
# reported success without landing the bytes (short write, ENOSPC, a shadowed cp on
# PATH) printed [OK] for a file that was never synced. The write is now status-checked
# through the SAME _bl099_write_ok (exit status AND a byte re-read); a failure is loud
# ([FAIL] naming the file), sets DOC_APPLY_FAILED so the run's SUMMARY + EXIT CODE both
# say so, and never prints [OK]. T-scriptsync-cp-failure-is-loud pins it.
#
# `## BL-394:` a copy that differs from the framework's is kept before it is
# replaced, as the freshness check's local-edit notice promises ("a sync would
# archive-and-replace it"), when _bl394_needs_archive says so: as a dated
# <file>.bak.<YYYY-MM-DD> (.bak.<YYYY-MM-DD>.2, .3, … when that name is taken,
# never overwritten), written and verified through _bl099_write_ok before the
# copy (_bl398_keep_bak, the one implementation it shares with the BL-088 loop). A
# backup that does not land refuses the replacement: [FAIL], the copy untouched,
# DOC_APPLY_FAILED → non-zero exit. On --sync-framework the BL-088 backfill
# leaves such a copy to this step (# BL-394-BACKFILL-DEFER).
_bl099_sync_scripts() {
  local shipped rel src dst changed=0 total=0 synced=0 rc bak=""
  print_step "Vendored script set — sync from framework"
  shipped="$(soif_parse_shipped_scripts "$ORCHESTRATOR_ROOT/init.sh" "$ORCHESTRATOR_ROOT/scripts")"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    total=$((total + 1))
    src="$ORCHESTRATOR_ROOT/$rel"
    dst="$PROJECT_ROOT/$rel"
    [ -f "$src" ] || continue
    if [ -e "$dst" ] && [ "$src" -ef "$dst" ]; then continue; fi
    if [ -f "$dst" ] && cmp -s "$src" "$dst"; then continue; fi
    changed=$((changed + 1))
    if [ "$DRY_RUN" = true ]; then
      if _bl394_needs_archive "$rel" "$dst"; then print_info "  [would sync] $rel (drift; the copy it replaces would be kept as a dated $rel.bak.<YYYY-MM-DD>)"   # BL-394-DRYRUN
      elif [ -f "$dst" ]; then print_info "  [would sync] $rel (drift)"; else print_info "  [would sync] $rel (missing)"; fi
      continue
    fi
    mkdir -p "$(dirname "$dst")"
    bak=""
    if _bl394_needs_archive "$rel" "$dst"; then   # BL-394-ARCHIVE-WHEN
      if ! bak="$(_bl398_keep_bak "$dst")"; then   # BL-394-BAK-VERIFY
        print_fail "  REFUSING to replace $rel — could not write a verified backup of the copy it would replace at ${bak#"$PROJECT_ROOT"/}. Your copy is untouched; fix the destination (permissions / disk space) and re-run."
        DOC_APPLY_FAILED=true   # BL-394-REFUSE-EXIT
        continue                # BL-394-REFUSE-UNTOUCHED
      fi
    fi
    rc=0; cp "$src" "$dst" 2>/dev/null || rc=$?
    if ! _bl099_write_ok "$rc" "$src" "$dst"; then    # BL-099-APPLY-STATUS
      print_fail "  FAILED to sync $rel (cp exit $rc) — the vendored copy was NOT updated; it still holds its previous bytes."
      DOC_APPLY_FAILED=true
      continue
    fi
    synced=$((synced + 1))
    _bl099_mirror_mode "$src" "$dst" || print_warn "  (could not mirror the file mode onto $rel — contents are correct)"
    if [ -n "$bak" ]; then print_ok "  synced $rel (the copy it replaced is kept as ${bak#"$PROJECT_ROOT"/})"   # BL-394-SAY-BAK
    else print_ok "  synced $rel"; fi
    if [ "$rel" = "scripts/lib/tdd-classify.sh" ] && [ -f "$PROJECT_ROOT/.claude/test-debt.json" ]; then _bl377_rebaseline_note; fi   # BL-394-REBASELINE-SYNC
  done <<EOF
$shipped
EOF
  if [ "$changed" -eq 0 ]; then
    print_ok "  all $total vendored scripts already current."
  elif [ "$DRY_RUN" = true ]; then
    print_info "  $changed of $total vendored scripts would be synced."
  elif [ "$synced" -lt "$changed" ]; then
    print_warn "  $synced of $total vendored scripts synced ($((changed - synced)) not applied — see the REFUSING / FAILED lines above)."   # BL-394-SUMMARY-WARN
  else
    print_ok "  $synced of $total vendored scripts synced."
  fi
}

# (f) commit-msg TDD gate hook — refresh the marked block or install it, ask-first.
_bl099_sync_commitmsg_hook() {
  local hook="$PROJECT_ROOT/.git/hooks/commit-msg" lang test_pattern want current
  print_step "commit-msg TDD gate hook"
  lang="$(_bl099_resolve_language)"
  test_pattern="$(soif_lang_test_pattern "$lang")"
  # BL-107-UNIVERSAL-INSTALL (sync axis): the hook is installed/refreshed for
  # EVERY language — the old empty-pattern early-return replicated init.sh's
  # BL-107 skip and left rust/`other` projects without the TDD + BL-006
  # commit-msg gates on every tier. Inline Rust tests are recognized by the
  # # BL-107-RUST-INLINE-TESTS content probe; `other` languages use the
  # classifier's generic conventions.
  if [ -z "$test_pattern" ]; then
    print_info "  language '${lang:-unknown}' has no distinct test-file convention — installing the gate anyway (BL-107): generic conventions apply$([ "$lang" = "rust" ] && printf '%s' ", plus the inline #[test] content probe")."
  fi
  want="$(soif_tdd_region_body)"
  if [ -f "$hook" ] && grep -qF "$SOIF_TDD_OPEN" "$hook"; then
    current="$(_bl099_extract_region "$hook" "$SOIF_TDD_OPEN" "$SOIF_TDD_CLOSE")"
    if [ "$current" = "$want" ]; then
      print_ok "  commit-msg TDD gate already current."
      return 0
    fi
    if [ "$DRY_RUN" = true ]; then
      print_info "  [would refresh] commit-msg TDD gate managed block is stale."
      return 0
    fi
    if _bl099_hook_consent "  Refresh the stale commit-msg TDD gate block? [Y/n]"; then
      _bl099_replace_region "$hook" "$SOIF_TDD_OPEN" "$SOIF_TDD_CLOSE" soif_tdd_region_body
      chmod +x "$hook"
      print_ok "  commit-msg TDD gate refreshed (managed block only; rest byte-preserved)."
    else
      print_info "  commit-msg TDD gate left unchanged (declined)."
    fi
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    print_info "  [would install] commit-msg TDD gate (hook absent or unmarked)."
    return 0
  fi
  if _bl099_hook_consent "  Install the commit-msg TDD gate hook? [Y/n]"; then
    mkdir -p "$PROJECT_ROOT/.git/hooks"
    [ -f "$hook" ] || printf '%s\n' '#!/usr/bin/env bash' > "$hook"
    soif_emit_tdd_commitmsg_block >> "$hook"
    chmod +x "$hook"
    print_ok "  commit-msg TDD gate installed."
  else
    print_info "  commit-msg TDD gate not installed (declined)."
    # BL-141-SYNC-WARN-BEGIN
    # A quiet decline here is how a strict-tier project silently loses its
    # ONLY terminal-path feat/Build-Loop gate: BL-139 moved that rule to the
    # commit-msg surface, so pre-commit-present + commit-msg-absent is a
    # project whose docs promise a non-bypassable block that does not exist.
    # Non-blocking (a sync is not a gate), but never silent.
    if [ -f "$PROJECT_ROOT/.git/hooks/pre-commit" ]; then
      print_warn "  BL-141: pre-commit hook present but the commit-msg gate is ABSENT — post-BL-139 this project has NO terminal-path feat/Build-Loop gate. Repair: scripts/verify-install.sh --auto-fix, or re-run --sync-framework with --install-hooks."
    fi
    # BL-141-SYNC-WARN-END
  fi
}

# (f) pre-commit fallback hook — refresh only the marked managed region; a legacy
# UNMARKED hook is treated as fully user-owned (sidecar .new, never overwritten).
# BL-131-DOM-SINKS: the emitted pre-commit hook --config's .semgrep/soif-dom-sinks.yml
# (init.sh ships it at scaffold time). A sync that re-emits the hook must ALSO deliver
# that ruleset, or the refreshed hook references a file the project never received and
# the SAST arm NOTRUN-warns on every commit — the incomplete-contract class. Idempotent
# byte-compare (mirrors the hook's own already-current check); under --dry-run it prints
# the planned action and writes nothing. Called only from the hook install/refresh
# branches, so it rides the SAME consent the operator gave for the hook.
_bl131_ensure_domsinks_ruleset() {
  local src="$ORCHESTRATOR_ROOT/templates/semgrep/soif-dom-sinks.yml"
  local dst="$PROJECT_ROOT/.semgrep/soif-dom-sinks.yml"
  [ -f "$src" ] || return 0                      # framework checkout predates the ruleset
  if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
    return 0                                      # already current — no-op, never duplicate
  fi
  if [ "$DRY_RUN" = true ]; then
    if [ -f "$dst" ]; then
      print_info "  [would refresh] .semgrep/soif-dom-sinks.yml (SAST DOM-sink ruleset drifted from the framework)."
    else
      print_info "  [would install] .semgrep/soif-dom-sinks.yml (absent — the refreshed pre-commit hook --config's it)."
    fi
    return 0
  fi
  mkdir -p "$PROJECT_ROOT/.semgrep"
  if cp "$src" "$dst"; then
    print_ok "  .semgrep/soif-dom-sinks.yml delivered (the pre-commit hook --config's it)."
  else
    print_warn "  could not deliver .semgrep/soif-dom-sinks.yml — the refreshed hook will WARN 'SAST NOT ENFORCED' until it is present."
  fi
}

# BL-243-SYNC-SKIP-LOUD: report, never install. The sync delivers
# check-pr-review.sh and record-pr-review.sh automatically, so an upgraded
# project holds the gate's logic while nothing invokes it — and before this arm
# the run said nothing at all. Deliberately a notice rather than an install arm:
# writing a push-blocking hook into a project mid-upgrade is the direction
# `## BL-149:` warns about, and verify-install carries the detectable row.
_bl099_sync_prepush_notice() {
  print_step "pre-push review gate hook"
  # A commented-out delegation is not a delegation — same blind spot the
  # verify-install row had (`# BL-243-VERIFY-HOOK-STDIN`).
  if [ -x "$PROJECT_ROOT/.git/hooks/pre-push" ] \
     && grep -v '^[[:space:]]*#' "$PROJECT_ROOT/.git/hooks/pre-push" 2>/dev/null \
        | sed 's/[[:space:]][[:space:]]*#.*$//' | grep -qF 'check-pr-review.sh'; then
    print_ok "  pre-push review gate hook present."
    return 0
  fi
  if [ -e "$PROJECT_ROOT/.git/hooks/pre-push" ] \
     && grep -v '^[[:space:]]*#' "$PROJECT_ROOT/.git/hooks/pre-push" 2>/dev/null \
        | sed 's/[[:space:]][[:space:]]*#.*$//' | grep -qF 'check-pr-review.sh'; then
    print_warn "  present but NOT executable — git ignores it silently, so pushes are NOT gated."
    print_warn "  Remedy: chmod +x .git/hooks/pre-push (verify-install reports this row too)."
    return 0
  fi
  print_warn "  NOT installed — pushes from this project are not gated by adversarial review."
  print_warn "  The scripts ship with this sync; the hook does not, because installing a"
  print_warn "  push-blocking hook during an upgrade is not this tool's call."
  print_warn "  To enable — # BL-243-APPEND-RECIPE, SYNC SIBLINGS (init.sh, verify-install.sh):"
  print_warn "    Run: bash scripts/print-prepush-recipe.sh — paste its output at the TOP of that hook. Your own hook body needs NO edits: the block captures git's ref list once, gives it to the gate, and re-feeds the original list to everything below it. Position is what makes it correct, so it is safe whatever your hook does with stdin."
  print_warn "    if [ -x scripts/check-pr-review.sh ]; then if ! bash scripts/check-pr-review.sh --from-hook; then exit 1; fi; else echo '[WARN] pre-push: review gate script missing or not executable — PUSHING UNGATED.' >&2; fi"
  print_warn "  If that hook reads ANY of the ref list — even a single \`read\` — this checks"
  print_warn "  the WRONG commit, and a PARTIAL read gets no warning at all. git's own"
  print_warn "  pre-push.sample reads the list, so it needs the capture-and-replay recipe on"
  print_warn "  \`## BL-243:\`, not just the append."
  print_warn "  (scripts/verify-install.sh reports this row and names the same remedy.)"
}

_bl099_sync_precommit_hook() {
  local hook="$PROJECT_ROOT/.git/hooks/pre-commit" want current
  print_step "pre-commit fallback hook"
  want="$(soif_precommit_region_body)"
  if [ ! -f "$hook" ]; then
    if [ "$DRY_RUN" = true ]; then
      print_info "  [would install] pre-commit fallback hook (absent)."
      _bl131_ensure_domsinks_ruleset   # BL-131-DOM-SINKS: announce the ruleset delivery too
      return 0
    fi
    if _bl099_hook_consent "  Install the pre-commit fallback hook? [Y/n]"; then
      mkdir -p "$PROJECT_ROOT/.git/hooks"
      soif_write_precommit_hook "$hook"
      print_ok "  pre-commit fallback hook installed."
      _bl131_ensure_domsinks_ruleset   # BL-131-DOM-SINKS: deliver the referenced ruleset under the same consent
    else
      print_info "  pre-commit fallback hook not installed (declined)."
    fi
    return 0
  fi
  if grep -qF "$SOIF_PRECOMMIT_OPEN" "$hook"; then
    current="$(_bl099_extract_region "$hook" "$SOIF_PRECOMMIT_OPEN" "$SOIF_PRECOMMIT_CLOSE")"
    if [ "$current" = "$want" ]; then
      print_ok "  pre-commit fallback hook already current."
      _bl131_ensure_domsinks_ruleset   # BL-131-DOM-SINKS: self-heal the referenced ruleset even when the hook region is current (R-270-1)
      return 0
    fi
    if [ "$DRY_RUN" = true ]; then
      print_info "  [would refresh] pre-commit fallback managed region is stale."
      _bl131_ensure_domsinks_ruleset   # BL-131-DOM-SINKS: announce the ruleset delivery too
      return 0
    fi
    if _bl099_hook_consent "  Refresh the stale pre-commit fallback managed region? [Y/n]"; then
      _bl099_replace_region "$hook" "$SOIF_PRECOMMIT_OPEN" "$SOIF_PRECOMMIT_CLOSE" soif_precommit_region_body
      chmod +x "$hook"
      print_ok "  pre-commit fallback managed region refreshed (user additions outside it preserved)."
      _bl131_ensure_domsinks_ruleset   # BL-131-DOM-SINKS: deliver the referenced ruleset under the same consent
    else
      print_info "  pre-commit fallback hook left unchanged (declined)."
    fi
    return 0
  fi
  # Legacy UNMARKED pre-commit hook — treat the whole file as user-owned. NEVER
  # overwrite in place; offer a sidecar so the operator can diff + adopt.
  if [ "$DRY_RUN" = true ]; then print_info "  [would write sidecar] legacy unmarked pre-commit hook — .new sidecar, never overwritten."; return 0; fi
  soif_write_precommit_hook "$hook.new"
  print_warn "  pre-commit hook is a legacy UNMARKED hook — left untouched. Wrote $hook.new for review (diff, then adopt manually)."
}

# ── THE RENDERED-DOC FENCE (# BL-099-DOC-GUARD) ──────────────────────────────
# CLAUDE.md / PROJECT_INTAKE.md are sed-RENDERED from templates at scaffold time
# (__PLACEHOLDERS__ filled in from the intake), so file-copying the TEMPLATE — or
# anything derived from it — hands the operator a broken doc. They are therefore
# NOTICE-ONLY under EVERY flag and env combination: no `.new`, no `.bak`, no
# template copy, no file whose name begins with `CLAUDE.md` or `PROJECT_INTAKE.md`
# is created by ANY BL-099 path. That is exactly what --help and the user guide
# promise, and (review round 2, MAJOR-B) it is now what the code does: round 1
# let `--apply-doc-updates sidecar` write a <doc>.upstream-template.new BESIDE a
# rendered doc from inside the notice, contradicting both. The docs were right;
# the fence moved to match them. Assisted apply — properly re-rendered — is BL-101.
#
# THIS PREDICATE IS THE SINGLE ENFORCEMENT POINT. It short-circuits a rendered doc
# into the write-free notice BEFORE any apply mechanism (flags, prompts, consent)
# can see it. Neuter its body (`return 1`) and the template is copied straight over
# CLAUDE.md — T-rendered-doc-never-applied + T-mutation-doc-guard-body prove it.
_bl099_doc_is_rendered() {
  [ "$1" = true ]
}

# DOC DRIFT — one processor for the 7 verbatim reference docs AND the 2 rendered
# docs; the rendered branch is guarded by # BL-099-DOC-GUARD.
# Returns non-zero iff a declared apply FAILED (see _bl099_doc_apply); the driver
# accumulates that into DOC_APPLY_FAILED.
# _bl099_process_doc <label> <project_relpath> <framework_src_ABS_path> <rendered:true|false>
_bl099_process_doc() {
  local label="$1" prel="$2" src="$3" rendered="$4"
  local pfile="$PROJECT_ROOT/$prel" added removed
  if _bl099_doc_is_rendered "$rendered"; then _bl099_rendered_doc_notice "$label" "$prel" "$src"; return 0; fi  # BL-099-DOC-GUARD: a RENDERED doc short-circuits into the WRITE-FREE template notice here and can never reach _bl099_doc_apply under any flag — see _bl099_doc_is_rendered above.
  [ -f "$pfile" ] || { print_info "  $label: not present in project — skipping"; return 0; }
  [ -f "$src" ]   || { print_info "  $label: not in framework — skipping"; return 0; }
  if cmp -s "$pfile" "$src"; then print_ok "  $label: up to date"; return 0; fi
  print_warn "  $label: differs from framework"
  added=$(diff "$pfile" "$src" | grep -c '^>' || true)     # lint-counter-antipattern: allow string-interpolated into a human-readable notice line only, never used in arithmetic or a test comparison (mirrors scripts/check-updates.sh)
  removed=$(diff "$pfile" "$src" | grep -c '^<' || true)   # lint-counter-antipattern: allow string-interpolated into a human-readable notice line only, never used in arithmetic or a test comparison (mirrors scripts/check-updates.sh)
  print_info "    (+$added upstream / -$removed removed vs your copy)"
  diff "$pfile" "$src" 2>/dev/null | head -40 | sed 's/^/    | /' || true
  print_info "    full: diff \"$pfile\" \"$src\""
  if [ "$DRY_RUN" = true ]; then print_info "    [dry-run] notice only — no apply."; return 0; fi
  _bl099_doc_apply "$label" "$pfile" "$src"
}

# CONSENT gate for the ONE destructive doc action — an in-place overwrite of a
# reference doc the operator may have customised. Deliberately shaped exactly
# like _bl099_hook_consent (same file, same idiom):
#   • interactive (real tty, no CI, no SOIF_NONINTERACTIVE) → ALWAYS prompt, via
#     the shared prompt_yes_no helper, defaulting to N. A flag never pre-answers
#     a prompt the operator can see (mirrors --install-hooks: "interactive runs
#     always prompt").
#   • non-interactive → yes ONLY with the explicit, declared --confirm-doc-overwrite.
# There is no third channel: an unattended run can never auto-yes a destructive
# overwrite. This is the gate the review round-1 finding (MAJOR-1) required be
# pinned — see the # BL-099-CONFIRM call site and T-mutation-confirm.
#
# The interactive default is "N" and that default is LOAD-BEARING (the user guide
# promises "a [y/N] prompt that defaults to no"). The tty branch is unreachable in
# a pty-less test, so review round 2 (MINOR-D) pins it behaviourally:
# T-doc-overwrite-default-is-N extracts THIS function, forces the interactive
# branch by stubbing _bl099_stdin_is_tty (never by relaxing the production guard),
# and asserts the default handed to prompt_yes_no is exactly "N". Flip the "N"
# below to "Y" and that test goes RED.
_bl099_overwrite_consent() {
  if _bl099_interactive; then
    prompt_yes_no "$1" "N"    # destructive action → the default answer is NO.
    return $?
  fi
  [ "$CONFIRM_DOC_OVERWRITE" = true ]
}

# ── WRITE-STATUS CHECK (# BL-099-APPLY-STATUS) ───────────────────────────────
# The ONE status check every mutating write in _bl099_doc_apply goes through.
# Review round 2 (MAJOR-A): before this, the `cp` in BOTH the sidecar and the
# overwrite branch was UNCHECKED, and the driver invoked each doc as
# `_bl099_process_doc … || true` — which disables errexit for the whole call chain
# (bash exempts every command in an AND-OR list but the last, and that propagates
# into the function body). Net: a failed write printed [OK] and the run exited 0.
# That is this repo's canonical silent-success defect class.
#
# It takes the write's exit status AND re-reads the bytes, because neither alone
# is proof: `cp` can report success after a short write, and a `cp` that failed on
# open leaves a destination that merely LOOKS untouched.
#   $1 = exit status of the mutating command   $2 = source   $3 = destination
#
# BOTH HALVES ARE LOAD-BEARING, AND BOTH ARE NOW PINNED. Review round 3 caught the
# round-2 tests half-covering this: the two round-2 write-failure fixtures make the
# destination unwritable via `chmod`, so `cp` EXITS NON-ZERO and the `[ "$1" -eq 0 ]`
# half alone already catches them. Delete the `cmp -s` half and all 28 tests stayed
# green — the belt-and-braces byte re-read, the entire point of this function, was
# unpinned. The reachable hole it leaves is a `cp` that RETURNS 0 WITHOUT LANDING
# THE BYTES (short write, ENOSPC, a shadowed/stubbed cp on PATH, a destination that
# swallows writes): status-only would report [OK] and exit 0 for a doc that was
# never written — this repo's canonical silent-success defect class, and exactly
# what round 2 was meant to kill.
#
# The two mutation proofs are therefore complementary, and BOTH must stay:
#   • neuter the whole body (→ `return 0`)   → T-mutation-apply-status (round 2)
#   • drop ONLY the `cmp -s` half            → T-mutation-write-ok-byteread (round 3)
# The round-3 mutant is the one the round-2 suite could not see. It is killed by
# T-doc-overwrite-write-silently-fails-is-caught, which drives a stub `cp` that
# exits 0 and copies nothing — the only fixture where the byte re-read is the sole
# thing standing between the operator and a false [OK].
#
# The function itself is defined above _run_idempotent_backfill (`## BL-398:`: the
# BL-088 loop verifies its backups through it on --backfill-only and a tier change,
# which run the backfill long before this point of the file).

# Reference-doc apply (the 7 VERBATIM docs/reference/*.md only — rendered docs
# never reach here, see # BL-099-DOC-GUARD).
#   • interactive → a numbered prompt_choice of skip / sidecar / overwrite (the
#     shared helper, NOT a raw read — see the call site), and `overwrite` still
#     has to clear the # BL-099-CONFIRM consent gate.
#   • non-interactive → the action comes ONLY from the declared CLI flag
#     --apply-doc-updates <skip|sidecar|overwrite>. With no flag: notice only,
#     nothing is applied (the approved spec's rule). There is NO env-var escape
#     hatch (the undeclared SOLO_SYNC_DOC_APPLY was removed in review round 1).
# `overwrite` NEVER touches the original until a dated .bak of it exists on disk
# and verifies byte-identical; if the backup cannot be written the doc is left
# untouched, the refusal is printed loudly, and the sync exits non-zero.
#
# EVERY mutating command below is status-checked through # BL-099-APPLY-STATUS
# (_bl099_write_ok) and a failure is LOUD: it prints a [FAIL] line naming the doc
# and the operation, leaves the original's bytes intact (the dated backup is kept
# and, if the file on disk drifted, restored from), records DOC_APPLY_FAILED, and
# returns non-zero so the run's SUMMARY and EXIT CODE both say so. No apply of any
# kind may print [OK] unless the bytes are verifiably on disk.
_bl099_doc_apply() {
  local label="$1" pfile="$2" src="$3" action="" bak rc=0
  if _bl099_interactive; then
    # Review round 3 (MINOR): this used to be a raw `printf` + `read -r action`,
    # which sidestepped the repo's prompt discipline. scripts/lint-raw-read-prompt.sh
    # did not catch it — that lint keys on `read -p` / `read -rp` (the `-p` flag is
    # what makes `read` block on a prompt), and a `printf`-then-bare-`read -r` is
    # exactly the same defect wearing a different hat. The lint's SCOPE GAP is real
    # and is filed as such in PR #185; this call site is now simply correct.
    #
    # The centralized helper (scripts/lib/helpers-core.sh::prompt_choice, in scope
    # via `source lib/helpers.sh` at the top of this file) supplies what the raw
    # read never did: an EOF guard (a scripted/heredoc caller that under-feeds the
    # prompt gets a clean refusal instead of an infinite "Invalid choice" spin — the
    # 2026-04-25 UAT bug), re-prompting on invalid input instead of silently
    # coercing garbage, and a retry cap.
    #
    # SEMANTICS PRESERVED EXACTLY. The option strings are chosen so the `case` below
    # is unchanged: "sidecar" hits `n|new|sidecar`, "overwrite" hits `o|overwrite`,
    # and "skip" falls to `*)`. prompt_choice returns non-zero on EOF/abort with
    # nothing on stdout, so the `|| action="skip"` fallback also lands on `*)` — i.e.
    # THE DEFAULT IS SKIP, the safe no-write action. And this branch is still
    # reachable only when _bl099_interactive says so, so a non-interactive run never
    # prompts.
    #
    # `action` is pre-declared `local` above and assigned separately on purpose:
    # `local action="$(cmd)"` would mask the command substitution's exit status
    # behind `local`'s, so the `|| action="skip"` fallback would never fire.
    #
    # BL-099-PROMPT-FALLBACK: a prompt that yields no valid answer (EOF, abort, or
    # the retry cap) MUST fall back to SKIP — never a sidecar and above all never an
    # in-place overwrite. Change this fallback to any write action and an operator
    # who hits Ctrl-D at the apply prompt gets an unrequested write; T-doc-prompt-
    # default-is-skip pins it against the real function (round 4: the round-3 test
    # was vacuous — the `overwrite` fallback was masked by the # BL-099-CONFIRM
    # second gate, so the test now asserts the EXACT `*)` skip line, not just that
    # no write landed).
    action="$(prompt_choice "    Apply upstream ${label}?" skip sidecar overwrite)" || action="skip"  # BL-099-PROMPT-FALLBACK
  else
    action="$APPLY_DOC_UPDATES"
    if [ -z "$action" ]; then
      print_info "    non-interactive: notice only — not applied (declare an apply mode with --apply-doc-updates skip|sidecar|overwrite)."
      return 0
    fi
  fi
  case "$action" in
    n|new|sidecar)
      rc=0; cp "$src" "$pfile.new" 2>/dev/null || rc=$?
      if ! _bl099_write_ok "$rc" "$src" "$pfile.new"; then    # BL-099-APPLY-STATUS
        rm -f "$pfile.new" 2>/dev/null || true
        print_fail "    FAILED to write the sidecar $pfile.new for $label (cp exit $rc) — NOTHING was applied. Your file is untouched."
        print_info  "    fix the destination (permissions / disk space) and re-run."
        DOC_APPLY_FAILED=true
        return 1
      fi
      _bl099_mirror_mode "$src" "$pfile.new" || print_warn "    (could not mirror the file mode onto $pfile.new — contents are correct)"
      print_ok "    wrote sidecar $pfile.new (your file untouched — review + rename to apply)." ;;
    o|overwrite)
      _bl099_overwrite_consent "    Overwrite $label in place (a dated .bak backup is kept)? [y/N]" || { print_info "    skipped $label — in-place overwrite NOT confirmed (interactive: answer y; non-interactive: pass --confirm-doc-overwrite). Your file is untouched."; return 0; }  # BL-099-CONFIRM: the destructive in-place overwrite is gated on an explicit second consent — interactive prompt (default N) or the declared --confirm-doc-overwrite. Deleting this line lets an UNCONFIRMED overwrite through; T-mutation-confirm proves it.
      bak="$(_bl398_bak_name "$pfile")"   # BL-398-DOC-BAK-NAME
      # NEVER overwrite unbacked: write + verify the backup BEFORE touching the
      # original. A read-only docs/ dir still permits truncating an existing
      # file, so a failed `cp` here is exactly the case that must refuse.
      rc=0; cp "$pfile" "$bak" 2>/dev/null || rc=$?
      if ! _bl099_write_ok "$rc" "$pfile" "$bak"; then        # BL-099-APPLY-STATUS
        rm -f "$bak" 2>/dev/null || true
        print_fail "    REFUSING to overwrite $label — could not write a verified backup at $bak. Your file is untouched."
        print_info  "    fix the destination (permissions / disk space) and re-run, or use --apply-doc-updates sidecar."
        DOC_APPLY_FAILED=true
        return 1
      fi
      # The overwrite itself is status-checked exactly the same way. On ANY failure
      # (unwritable file, ENOSPC short write) the original is restored from the
      # backup we just verified, the dated backup is KEPT, and we return non-zero.
      rc=0; cp "$src" "$pfile" 2>/dev/null || rc=$?
      if ! _bl099_write_ok "$rc" "$src" "$pfile"; then        # BL-099-APPLY-STATUS
        cp "$bak" "$pfile" 2>/dev/null || true
        if cmp -s "$bak" "$pfile"; then
          print_fail "    FAILED to overwrite $label (cp exit $rc) — your original bytes are intact (verified against the backup $bak, which is kept). NOTHING upstream was applied."
        else
          print_fail "    FAILED to overwrite $label (cp exit $rc) and the file on disk no longer matches your original — your original bytes are SAFE in $bak. Restore it by hand: cp \"$bak\" \"$pfile\""
        fi
        print_info  "    fix the destination (permissions / disk space) and re-run, or use --apply-doc-updates sidecar."
        DOC_APPLY_FAILED=true
        return 1
      fi
      SYNC_WRITTEN="$SYNC_WRITTEN${pfile#"$PROJECT_ROOT"/}
"   # BL-393-SYNC-LEDGER-DOC
      _bl099_mirror_mode "$src" "$pfile" || print_warn "    (could not mirror the file mode onto $label — contents are correct)"
      print_ok "    overwrote $label (backup: $bak)." ;;
    *)
      print_info "    skipped $label." ;;
  esac
}

# Rendered-doc notice — the WRITE-FREE side of # BL-099-DOC-GUARD. CLAUDE.md /
# PROJECT_INTAKE.md are template-rendered, so this slice writes NEITHER them NOR
# anything beside them (no .new, no .bak, no .upstream-template.new) under ANY
# flag, prompt or env var. It only INFORMS: a template-level diff since the
# project's pin, or an upstream-revision count when there is no pin — plus the
# exact command to read the upstream template yourself. Assisted apply (properly
# re-rendered from your intake) is BL-101.
#
# Round 1 shipped an `--apply-doc-updates sidecar` / prompt path here that wrote
# <doc>.upstream-template.new BESIDE a rendered doc, which contradicted --help and
# the user guide ("notice-only under EVERY flag combination"). Review round 2
# (MAJOR-B) deleted the write, not the promise: a documented fence the code does
# not enforce is the one defect this framework cannot ship.
_bl099_rendered_doc_notice() {
  local label="$1" prel="$2" src="$3" pfile="$PROJECT_ROOT/$prel" tmpl_rel pin nrev
  tmpl_rel="${src#"$ORCHESTRATOR_ROOT"/}"
  [ -f "$pfile" ] || { print_info "  $label: not present in project — skipping"; return 0; }
  pin="$(jq -r '.soloFrameworkCommit // ""' "$PROJECT_ROOT/.claude/manifest.json" 2>/dev/null || echo "")"
  [ "$pin" = "null" ] && pin=""
  print_warn "  $label: RENDERED from a template ($tmpl_rel) — this sync NEVER writes it, and never writes anything beside it, under any flag (assisted apply is BL-101)."
  if git -C "$ORCHESTRATOR_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    if [ -n "$pin" ]; then
      print_info "    template changes since your pin ($pin → HEAD):"
      git -C "$ORCHESTRATOR_ROOT" --no-pager diff "$pin" HEAD -- "$tmpl_rel" 2>/dev/null | head -40 | sed 's/^/    | /' || true
      print_info "    full: git -C \"$ORCHESTRATOR_ROOT\" diff $pin HEAD -- $tmpl_rel"
    else
      nrev="$(git -C "$ORCHESTRATOR_ROOT" rev-list --count HEAD -- "$tmpl_rel" 2>/dev/null || echo "?")"
      print_info "    no soloFrameworkCommit pin recorded — $tmpl_rel has $nrev upstream revision(s) in framework history."
      print_info "    read the upstream template yourself (UNRENDERED — placeholders are not filled in): git -C \"$ORCHESTRATOR_ROOT\" show HEAD:$tmpl_rel"
    fi
  else
    print_info "    framework dir is not a git checkout — cannot compute template drift."
  fi
}

# DOC DRIFT driver — the 7 verbatim reference docs + the 2 rendered docs.
#
# A doc whose apply FAILED (unwritable backup, or a write that did not land —
# see _bl099_doc_apply / # BL-099-APPLY-STATUS) returns non-zero. Under `set -e`
# that would abort the whole sync mid-flight, so each doc is run in an AND-OR
# list — but the tail of that list is the ACCUMULATOR, never `|| true`: round 1's
# `|| true` both suppressed errexit AND discarded the failure, which is precisely
# how a failed write could exit 0. DOC_APPLY_FAILED is what _run_sync_framework
# turns into a loud non-zero exit at the end. Every OTHER doc still gets processed
# — one bad destination must not silently skip the rest.
_bl099_doc_drift() {
  print_step "Framework document drift"
  local d
  for d in builders-guide governance-framework executive-review cli-setup-addendum user-guide security-scan-guide uat-authoring-guide; do
    _bl099_process_doc "$d.md" "docs/reference/$d.md" "$ORCHESTRATOR_ROOT/docs/$d.md" false || DOC_APPLY_FAILED=true
  done
  # ABSOLUTE template paths on purpose: the # BL-099-DOC-GUARD predicate is the
  # ONLY thing keeping these two out of the apply machinery, so the fall-through
  # must be genuinely dangerous — otherwise the guard's mutation test would be
  # tautological (a relative src would simply "not be found in the framework").
  _bl099_process_doc "CLAUDE.md" "CLAUDE.md" "$ORCHESTRATOR_ROOT/templates/generated/claude-md.tmpl" true || DOC_APPLY_FAILED=true
  _bl099_process_doc "PROJECT_INTAKE.md" "PROJECT_INTAKE.md" "$ORCHESTRATOR_ROOT/templates/project-intake.md" true || DOC_APPLY_FAILED=true
}

# TOOL MATRIX — `## BL-333:`. init.sh copies templates/tool-matrix/*.json into the
# project, and check-versions.sh, the phase gate's tool block and verify-install
# all read that copy. Nothing refreshed it, so a floor raised upstream never
# reached an existing project.
#
# Per file, as Karl ruled it (2026-10-25, option A; and 2026-10-26 on R-BL333-10:
# the BYTES decide, not how the copy came to hold them):
#   • MISSING from a vendored matrix → copied: there is nothing of the project's to
#     lose, and an absent file is an absent floor.
#   • differs, and its bytes equal ANY version of that file in the framework's own
#     git history (_bl333_matrix_in_history) → replaced on every sync, after a
#     verified dated .bak, and the sync says so (_bl333_matrix_update). That is
#     what a vendored script gets. It holds for a copy the project restored or
#     reverted to an older shipped version on purpose too — its own .bak included:
#     the only way to keep an older floor is to change the file so its bytes match
#     no shipped version.
#   • differs, and the history holds no such version → the project's own (it may
#     have added a tool or changed a floor): the reference documents' treatment,
#     through their own processor — a diff, then nothing unless the run declares
#     --apply-doc-updates (overwrite also needs --confirm-doc-overwrite and keeps a
#     dated .bak).
#   • differs, and the framework has no history this sync can read (not a git
#     checkout of its own, or one git cannot read), or the copy is not in a SHALLOW
#     clone's history (which may stop before that version) → it cannot decide, so
#     the copy is treated as the project's own, and the sync says that is why.
# Neither the missing-file copy nor the update ever writes through a symbolic link
# (_bl333_matrix_refuse_link); a declared doc overwrite of a linked file still does,
# as it does for a reference doc (a `## BL-333:` residual). A project with NO
# templates/tool-matrix/ (an adopted one) is left without one — a copy made here
# would freeze — and is told which copy check-versions.sh reads instead
# (_bl333_matrix_none_notice).
#
# _bl333_matrix_in_history is defined above _run_idempotent_backfill (`## BL-398:`:
# the BL-088 loop's _bl394_needs_archive needs it on --backfill-only and a tier change).

# _bl333_matrix_refuse_link <rel> <dst> — the sync never writes a matrix file
# through a symbolic link, live or dangling: the target can be outside the
# project (`## BL-351:` is this class for adoption, and guards only adoption).
# The caller records DOC_APPLY_FAILED, so the run exits non-zero.
_bl333_matrix_refuse_link() {
  print_fail "  REFUSING to write $1 — it is a symbolic link (to $(readlink "$2" 2>/dev/null || echo '?')), and the sync never writes through one: it could land outside the project. Make it a regular file, then sync again."   # BL-333-MATRIX-LINK-SAY
}

# _bl333_matrix_update <rel> <src> <dst> <commit> — replace a copy whose bytes are
# a version the framework shipped. No consent is asked: those bytes are the
# framework's, as a vendored script's are, and the line says how to keep an older
# floor. The write discipline is the doc overwrite's (# BL-099-APPLY-STATUS):
# a backup re-read and verified BEFORE the original is touched, the write re-read
# after it, and a failed write put back from the backup — each failure a [FAIL]
# and a non-zero return the driver turns into DOC_APPLY_FAILED. A backup that did
# not verify is left where it is, never deleted; its line says it is not one.
_bl333_matrix_update() {
  local rel="$1" src="$2" dst="$3" at="$4" bak="" rc=0 rrc=0
  if [ -L "$dst" ]; then _bl333_matrix_refuse_link "$rel" "$dst"; return 1; fi   # BL-333-UPDATE-NO-LINK
  bak="$(_bl398_bak_name "$dst")"   # BL-333-UPDATE-BAK
  if [ "$DRY_RUN" = true ]; then print_info "  [would update] $rel — its bytes match a version the framework shipped (committed in $at), so the current one would replace it, keeping a dated .bak. Every sync replaces such a copy, even one restored on purpose; to keep an older floor, change the file so its bytes match no shipped version."; return 0; fi   # BL-333-UPDATE-DRYRUN
  cp "$dst" "$bak" 2>/dev/null || rc=$?   # BL-333-UPDATE-COPY-OLD
  if ! _bl099_write_ok "$rc" "$dst" "$bak"; then print_fail "  REFUSING to update $rel — could not write a verified backup at $bak. Your copy is untouched."; return 1; fi   # BL-333-UPDATE-VERIFY-BAK
  cp "$src" "$dst" 2>/dev/null || rc=$?   # BL-333-UPDATE-COPY-NEW
  if _bl099_write_ok "$rc" "$src" "$dst"; then print_ok "  $rel: updated (backup: $bak) — its bytes matched a version the framework shipped (committed in $at), and every sync replaces such a copy, even one restored on purpose. To keep an older floor, change the file so its bytes match no shipped version."; return 0; fi   # BL-333-UPDATE-VERIFY-NEW
  cp "$bak" "$dst" 2>/dev/null || rrc=$?   # BL-333-UPDATE-PUT-BACK
  if _bl099_write_ok "$rrc" "$bak" "$dst"; then print_fail "  FAILED to update $rel (cp exit $rc) — nothing upstream was applied; your copy is back as it was, and its backup $bak is kept."; else print_fail "  FAILED to update $rel (cp exit $rc), and putting your copy back failed too — its bytes are SAFE in $bak. Restore it by hand: cp \"$bak\" \"$dst\""; fi   # BL-333-UPDATE-SAY-FAIL
  return 1
}

# _bl333_matrix_none_notice — for a project with no templates/tool-matrix/: the
# copy check-versions.sh reads instead, found by check-versions' own test
# (.claude/orchestrator-source.json's source_dir holding a templates/tool-matrix/),
# run from the project root as check-versions is. Said as found, never assumed.
_bl333_matrix_none_notice() {
  local where=""
  where="$(cd "$PROJECT_ROOT" && s="$(jq -r '.source_dir // empty' .claude/orchestrator-source.json 2>/dev/null)" && [ -d "$s/templates/tool-matrix" ] && cd "$s" && pwd)" || where=""   # BL-333-MATRIX-NONE-READ
  if [ -z "$where" ]; then print_warn "  no templates/tool-matrix/ in this project, and none is created: .claude/orchestrator-source.json names no framework copy check-versions.sh can read, so check-versions.sh stops with \"Tool matrix not found\"."; return 0; fi   # BL-333-MATRIX-NONE-UNREAD
  if [ "$where" -ef "$ORCHESTRATOR_ROOT" ]; then print_info "  no templates/tool-matrix/ in this project, and none is created: check-versions.sh reads this framework's own copy ($where/templates/tool-matrix/, named by .claude/orchestrator-source.json), the one this sync runs from."; return 0; fi   # BL-333-MATRIX-NONE-OWN
  print_warn "  no templates/tool-matrix/ in this project, and none is created: check-versions.sh reads $where/templates/tool-matrix/ (.claude/orchestrator-source.json's source_dir), which is NOT the framework this sync runs from ($ORCHESTRATOR_ROOT), so the floors it enforces are that checkout's."   # BL-333-MATRIX-NONE-OTHER
}

_bl333_sync_tool_matrix() {
  local shipped="" rel="" src="" dst="" rc=0 at="" hrc=0
  print_step "Tool matrix (templates/tool-matrix/) — drift from framework"
  shipped="$(soif_parse_shipped_tool_matrix "$ORCHESTRATOR_ROOT/init.sh" "$ORCHESTRATOR_ROOT")" || shipped=""   # BL-333-MATRIX-EMPTY-SET
  if [ -z "$shipped" ]; then print_warn "  the framework's init.sh ships no tool matrix that this sync can read — nothing compared."; return 0; fi
  if [ ! -d "$PROJECT_ROOT/templates/tool-matrix" ]; then _bl333_matrix_none_notice; return 0; fi   # BL-333-MATRIX-VENDORED
  # The list is read on fd 3, never stdin: an interactive apply prompts inside
  # this loop, and on stdin it would read the next file NAME as the answer.
  while IFS= read -r rel <&3; do   # BL-333-MATRIX-OWN-FD
    [ -n "$rel" ] || continue
    src="$ORCHESTRATOR_ROOT/$rel"
    dst="$PROJECT_ROOT/$rel"
    if [ ! -e "$dst" ]; then
      if [ -L "$dst" ]; then _bl333_matrix_refuse_link "$rel" "$dst"; DOC_APPLY_FAILED=true; continue; fi   # BL-333-MATRIX-NO-LINK-NEW
      if [ "$DRY_RUN" = true ]; then print_info "  [would copy] $rel (missing)"; continue; fi   # BL-333-MATRIX-DRYRUN
      rc=0; cp "$src" "$dst" 2>/dev/null || rc=$?
      if ! _bl099_write_ok "$rc" "$src" "$dst"; then [ -L "$dst" ] || rm -f "$dst" 2>/dev/null || true; print_fail "  FAILED to copy $rel (cp exit $rc) — the project has no copy of it."; DOC_APPLY_FAILED=true; continue; fi   # BL-333-MATRIX-WRITE-STATUS
      print_ok "  $rel: copied (missing in project)"
      continue
    fi
    if ! cmp -s "$src" "$dst"; then   # BL-333-MATRIX-DIFFERS
      hrc=0; at="$(_bl333_matrix_in_history "$rel" "$dst")" || hrc=$?   # BL-333-MATRIX-LOOKUP
      if [ "$hrc" -eq 0 ]; then _bl333_matrix_update "$rel" "$src" "$dst" "$at" || DOC_APPLY_FAILED=true; continue; fi   # BL-333-MATRIX-SHIPPED
      if [ "$hrc" -eq 1 ]; then print_info "  $rel: its bytes match no version the framework shipped (none in its git history of this file), so it is the project's own and is kept unless you declare otherwise."; elif [ "$hrc" -eq 3 ]; then print_warn "  $rel: not in the framework clone's history, but that clone is shallow and its history may stop before your copy's version, so the sync cannot tell whether those bytes are a version it shipped — the copy is treated as the project's own (git -C \"$ORCHESTRATOR_ROOT\" fetch --unshallow lets the sync check)."; else print_warn "  $rel: the framework at $ORCHESTRATOR_ROOT has no git history this sync can read (it is not a git checkout of its own, or git cannot read its log), so the sync cannot tell whether your copy's bytes are a version it shipped — the copy is treated as the project's own."; fi   # BL-333-MATRIX-WHY
    fi
    _bl099_process_doc "$rel" "$rel" "$src" false || DOC_APPLY_FAILED=true   # BL-333-MATRIX-DRIFT
    if ! cmp -s "$src" "$dst"; then print_info "    until it is applied, check-versions.sh and the phase gate keep reading your copy's floors and install commands."; fi   # BL-333-MATRIX-KEPT-NOTE
  done 3<<EOF
$shipped
EOF
}

# ── THE POST-MVP POLICY NOTICE — NOTICE-ONLY, the # BL-099-DOC-GUARD form ────
# SPEC: docs/designs/2026-08-02-delta-track-v1.md §3.2 (the DECIDED sync
# semantics for the post-MVP track's project-owned policy file) and §3.1.
#
# WHAT IT DOES: prints one line naming policy keys the framework has learned
# that the project's file lacks. WHAT IT NEVER DOES: write. Not under any flag,
# not under any env, not as a sidecar, not as a backup, not as a template copy.
# §3.2 weighed managed-region refresh and a `.new` sidecar and rejected both —
# the file is the PROJECT's, and a silently reverted policy floor is the exact
# failure the mechanism/policy split exists to prevent. This is the strong
# precedent already in this file (# BL-099-DOC-GUARD's rendered-doc fence for
# CLAUDE.md / PROJECT_INTAKE.md), not the weaker sidecar one.
#
# It runs under --dry-run too, because a function that writes nothing has
# nothing to suppress — and running it there is a standing proof of that.
#
# ── WHY IT IS A DELEGATION AND NOT AN IMPLEMENTATION ─────────────────────────
# This script is CORE. The post-MVP track is a SEVERABLE MODULE (D1), and
# scripts/lint-delta-boundary.sh forbids every core file from naming a module
# path on an executed line (§3.3 clause 2, tier T1 — NOT inline-waivable), with
# a file-level seam allowlist of cardinality EXACTLY ONE
# (scripts/process-checklist.sh; §3.3 clause 3 asserts the length and reds if it
# grows). So this arm may not source the module's policy lib, may not name its
# JSON file, and may not add itself to the allowlist. It delegates core -> core:
# it invokes the ONE seam, and the seam does the key-diff and prints the line.
#
# The residue that routing leaves is the waived line below, and it is worth
# being precise about it. Reaching the seam means naming the seam's ACTION FLAG,
# and every seam action carries the `delta-` prefix by design (§3.1: "a small,
# declared set of `--delta-*` actions"). That prefix is exactly what tier T2
# scans for. So the invocation is a genuine T2 hit — no delta-module path is
# named (T1 is clean) and the seam allowlist does not grow, but the token is
# there and the lint sees it. T2 exists WITH an inline, reason-required waiver
# for precisely this case, so the line carries one. Do not "fix" the lint by
# renaming the action to hide the prefix: that would evade the scan below the
# prefix boundary (§13-R15) and buy nothing.
# tests/test-delta-wp2-state-policy.sh::M5 strips the waiver marker and asserts
# the lint goes rc=1 — the waiver is pinned as load-bearing, not decorative.
#
# FAIL-SOFT, deliberately: an upgrade must never fail because an advisory notice
# could not be produced. A framework without the module installed, an older
# vendored seam that does not know the action — both are a silent no-op here.
_postmvp_policy_notice() {
  local seam="$SCRIPT_DIR/process-checklist.sh"
  [ -f "$seam" ] || return 0
  [ -n "$PROJECT_ROOT" ] || return 0
  ( cd "$PROJECT_ROOT" && bash "$seam" --delta-policy-notice </dev/null ) || true   # lint-delta-boundary: allow core->core delegation to the ONE declared seam — this names the seam's action FLAG, never a delta-module path (T1 is clean) and the seam allowlist stays at cardinality 1 (§3.1/§3.3)
  return 0
}

# (4) PIN — stamp manifest.soloFrameworkCommit to the framework HEAD (with a loud
# -dirty warn when the framework clone has uncommitted changes). camelCase, sits
# BESIDE CDF's frameworkCommit (a SEPARATE clone) — never conflate the two.
_bl099_stamp_pin() {
  local mf="$PROJECT_ROOT/.claude/manifest.json" commit dirty="" tmp
  [ -f "$mf" ] || { print_warn "  no .claude/manifest.json — cannot stamp soloFrameworkCommit"; return 0; }
  if ! git -C "$ORCHESTRATOR_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    print_info "  framework dir is not a git checkout — skipping soloFrameworkCommit pin"; return 0
  fi
  commit="$(git -C "$ORCHESTRATOR_ROOT" rev-parse HEAD 2>/dev/null || echo "")"
  [ -n "$commit" ] || { print_warn "  could not resolve framework HEAD — skipping pin"; return 0; }
  if ! git -C "$ORCHESTRATOR_ROOT" diff --quiet 2>/dev/null || ! git -C "$ORCHESTRATOR_ROOT" diff --cached --quiet 2>/dev/null; then
    dirty="-dirty"
    print_warn "  ⚠ framework clone has uncommitted changes — pinning ${commit}${dirty} (NOT a clean upstream commit; re-sync from a clean clone to pin an exact commit)."
  fi
  tmp="$(mktemp)"
  jq --arg c "${commit}${dirty}" '.soloFrameworkCommit = $c' "$mf" > "$tmp" && mv "$tmp" "$mf"
  rm -f "$tmp" 2>/dev/null || true
  print_ok "  pinned .claude/manifest.json.soloFrameworkCommit = ${commit}${dirty}"
}

# (4a) CURRENCY RECORD — `## BL-393:` each Currency System file this run wrote
# (a vendored script the source-closure backfill or the script sync brought
# current, a reference doc it overwrote) gets its files{} row, built by the birth
# writer, so the freshness check watches it with the right sha and --plan stops
# naming it as an untracked copy. Nothing it left alone is recorded
# (`# BL-337-WRITTEN-ONLY`), and a project with no currency block gains none.
# One deliberate exception, earlier in the run: `## BL-395:`'s repair of a
# stale row whose file already holds the framework's copy
# (`# BL-395-ROW-REPAIR`, _bl395_repair_stale_rows).
# The rows hash the bytes on disk, which equal the framework's working tree when
# written. The pin names that tree's HEAD, marked -dirty only for changes to
# TRACKED files: a file untracked in the framework clone is copied and recorded
# under a pin that reads clean.
#
# Called right after the script sync, before any step that can prompt, and again
# at the pin step for the doc writes; each call records the ledger and empties it.
# A failed record is a [FAIL] and a non-zero exit.
_bl393_record_currency() {
  local mf="$PROJECT_ROOT/.claude/manifest.json" n="" rc=0
  n="$(soif_currency_record_written "$mf" "$ORCHESTRATOR_ROOT/init.sh" "$ORCHESTRATOR_ROOT" "$PROJECT_ROOT" "$SYNC_WRITTEN")" || rc=$?
  SYNC_WRITTEN=""
  if [ "$rc" -ne 0 ]; then
    print_fail "  FAILED to record the files this sync wrote in .claude/manifest.json's currency.files{} (see the message above). They are synced, but the record does not describe them: a newly shipped file is untracked, so the freshness check does not watch it and --plan lists it as an untracked copy; a refreshed file keeps its old sha, so the freshness check reports a local edit and framework drift for it, and --plan refuses to stage when that file is an enforcement script or hook. Re-running the sync repairs the refreshed files' rows (BL-395: a row whose file already holds the framework's copy is rewritten), but not the newly shipped files: the sync rewrites only files that differ from the framework, and these now match, so no command records them today."
    CURRENCY_RECORD_FAILED=true   # BL-393-SYNC-RECORD-FAIL
    return 0
  fi
  if [ "$n" -gt 0 ]; then print_ok "  recorded $n file(s) this sync wrote in .claude/manifest.json's currency.files{}"; fi
}

# _bl393_scripts_not_current — the shipped scripts whose project copy is absent
# or differs from the framework's, one per line. Taken before the backfill: its
# source-closure loop copies eight of them, so the script sync then finds those
# current and copies nothing.
_bl393_scripts_not_current() {
  local rel=""
  soif_parse_shipped_scripts "$ORCHESTRATOR_ROOT/init.sh" "$ORCHESTRATOR_ROOT/scripts" | while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    cmp -s "$ORCHESTRATOR_ROOT/$rel" "$PROJECT_ROOT/$rel" 2>/dev/null || printf '%s\n' "$rel"
  done
}

# _bl393_ledger_now_current <list> — add to the ledger each listed script that
# now matches the framework: this run changed it, whichever step copied it.
_bl393_ledger_now_current() {
  local rel=""
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    if cmp -s "$ORCHESTRATOR_ROOT/$rel" "$PROJECT_ROOT/$rel" 2>/dev/null; then   # BL-393-SYNC-LEDGER-CHANGED
      SYNC_WRITTEN="$SYNC_WRITTEN$rel
"   # BL-393-SYNC-LEDGER-SCRIPT
    fi
  done <<EOF
$1
EOF
}

# (3a) STALE-ROW REPAIR — `## BL-395:`, Karl's ruling R1 (2026-12-10). Before
# `## BL-393:` a sync refreshed scripts without moving their rows, so a project
# can hold a row naming older bytes while the disk holds the framework's current
# copy. No sync writes that file again until upstream changes it, so BL-393's
# record never reaches it; meanwhile the freshness check reports a false local
# edit and drift, and --plan aborts on an enforcement script (an I11 item with
# an empty diff). A row is rewritten to the disk's sha when all three hold: the
# file has a row, the row's sha is not the disk's (soif_currency_stale_rows),
# and the disk's bytes are the framework's copy this sync installs, the tree the
# new pin names. It is the one exception to `# BL-337-WRITTEN-ONLY`: this run
# did not write the file, but the row it records is what a write would record,
# through the same writer. A real local edit (the disk is not the framework's
# copy) is left to `## BL-394:`'s backup-and-replace; a file with no row gets
# none; a project with no currency block gets nothing. The scope is the shipped
# scripts, the set _bl099_sync_scripts installs.
#
# Runs before anything writes, so the predicate reads the bytes the project held
# when the sync started: a file this run copies is never counted as a repair (it
# was not the framework's copy), and BL-393 records it instead.
_bl395_repair_stale_rows() {
  local mf="$PROJECT_ROOT/.claude/manifest.json" rel="" same="" stale="" n="" want=0 rc=0
  same="$(soif_parse_shipped_scripts "$ORCHESTRATOR_ROOT/init.sh" "$ORCHESTRATOR_ROOT/scripts" | while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    if cmp -s "$ORCHESTRATOR_ROOT/$rel" "$PROJECT_ROOT/$rel" 2>/dev/null; then printf '%s\n' "$rel"; fi   # BL-395-DISK-IS-FRAMEWORK
  done)" || { rc=$?; printf 'upgrade-project: could not list the shipped scripts (rc %s)\n' "$rc" >&2; }
  [ "$rc" -ne 0 ] || stale="$(soif_currency_stale_rows "$mf" "$ORCHESTRATOR_ROOT/init.sh" "$ORCHESTRATOR_ROOT" "$PROJECT_ROOT" "$same")" || rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$stale" ]; then
    want="$(printf '%s\n' "$stale" | awk 'NF { k++ } END { print k + 0 }')"
    if [ "$DRY_RUN" = true ]; then   # BL-395-DRYRUN
      while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        print_info "  [would repair] stale currency.files{} row: $rel — the row names other bytes; the disk already holds the framework's copy, so the row would be set to match it."
      done <<EOF
$stale
EOF
      print_info "[dry-run] would repair $want stale currency.files{} row(s)."
      return 0
    fi
    n="$(soif_currency_record_written "$mf" "$ORCHESTRATOR_ROOT/init.sh" "$ORCHESTRATOR_ROOT" "$PROJECT_ROOT" "$stale")" || rc=$?   # BL-395-ROW-REPAIR
    if [ "$rc" -eq 0 ] && [ "$n" != "$want" ]; then
      printf 'upgrade-project: %s stale row(s) found, but the record writer wrote %s\n' "$want" "$n" >&2; rc=1
    fi
  fi
  if [ "$rc" -ne 0 ]; then
    print_fail "  FAILED to repair the stale currency.files{} rows in .claude/manifest.json (see the message above). Each such row still names bytes other than its file's, so the freshness check reports a local edit and framework drift for it, and --plan refuses to stage when that file is an enforcement script."
    CURRENCY_REPAIR_FAILED=true   # BL-395-REPAIR-FAIL
    return 0
  fi
  [ -n "$stale" ] || return 0
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    print_ok "  repaired stale currency.files{} row: $rel — the row named other bytes; it now matches the disk, which already holds the framework's copy."
  done <<EOF
$stale
EOF
  print_ok "  repaired $n stale currency.files{} row(s) whose file already matched the framework."
}

# Orchestrator for the whole sync flow (steps b–f + docs + pin).
_run_sync_framework() {
  # `## BL-333:` (R-BL333-12) the matrix's history lookup and the pin name the
  # framework's repository with `git -C`, and an exported GIT_DIR and its siblings
  # override that: a git hook exports GIT_DIR, and in a linked worktree it names
  # the PROJECT's git directory, so the lookup read the project's own history (and
  # replaced a copy the project had edited) and the pin recorded the project's HEAD.
  unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES   # BL-333-SYNC-GIT-ENV
  # (b) refuse to operate inside the framework repo (cwd = project root).
  guard_not_in_framework || exit 1

  if [ -z "$PROJECT_ROOT" ]; then
    print_fail "No Solo Orchestrator project found."
    print_info "cd into your project (where .claude/phase-state.json lives), then run the FRAMEWORK clone's copy of this script with --sync-framework."
    exit 1
  fi
  if ! command -v jq &>/dev/null; then
    print_fail "jq is required but not installed."; exit 1
  fi

  # (c) SOURCE-CHECK — the running script MUST be the framework copy, not the
  # project's own vendored scripts/ (else the sync would cp files onto
  # themselves). Refuse before ANY mutation.
  if [ "$SCRIPT_DIR" -ef "$PROJECT_ROOT/scripts" ]; then
    print_fail "--sync-framework must run from the FRAMEWORK checkout, not the project's own scripts/ copy."
    print_info "You ran the project's vendored copy ($PROJECT_ROOT/scripts/upgrade-project.sh) — syncing it onto itself is a no-op/error."
    print_info "From inside your project, run the framework clone's copy instead:"
    print_info "  cd \"$PROJECT_ROOT\" && bash /path/to/solo-orchestrator/scripts/upgrade-project.sh --sync-framework"
    exit 1
  fi
  if [ "$PROJECT_ROOT" -ef "$ORCHESTRATOR_ROOT" ]; then
    print_fail "--sync-framework target resolves to the framework repo itself — nothing to sync."
    exit 1
  fi

  # Shared libs are safe to source now (framework side, source-check passed).
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/lib/scaffold-shipped-set.sh"
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/lib/hook-templates.sh"
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/lib/currency-manifest.sh"

  local mode_label="apply"
  [ "$DRY_RUN" = true ] && mode_label="dry-run — nothing will be written"
  echo ""
  print_step "Framework sync ($mode_label) — same-tier refresh from $ORCHESTRATOR_ROOT"
  echo ""

  # `## BL-393:` which shipped scripts are not current BEFORE anything writes.
  local bl393_before=""
  [ "$DRY_RUN" = true ] || bl393_before="$(_bl393_scripts_not_current)"   # BL-393-SYNC-LEDGER-BEFORE
  _bl395_repair_stale_rows   # BL-395-REPAIR-BEFORE-WRITES

  # (d) shared idempotent backfill (post-guard). Dry-run suppresses all writes.
  if [ "$DRY_RUN" = true ]; then
    print_info "[dry-run] would run idempotent manifest/host backfills + install filesystem gates (no writes)."
    print_info "[dry-run] would refresh CDF framework assets (BL-001)."
  else
    _run_idempotent_backfill
  fi

  # (e) script sync + (f) hooks + doc drift + pin.
  _bl099_sync_scripts        # BL-099-SYNC
  if [ "$DRY_RUN" != true ]; then
    _bl393_ledger_now_current "$bl393_before"
    _bl393_record_currency   # BL-393-SYNC-RECORD-SCRIPTS
  fi
  # `## BL-320:` (review round 1, R-4) the Guardrails AFTER the scripts: the
  # refresh refuses a mixed install, judged from the project's own question
  # writer, so the writer must already be the synced one when it looks.
  [ "$DRY_RUN" = true ] || _refresh_cdf_assets_solo   # BL-320-SYNC-ORDER
  _bl099_sync_commitmsg_hook
  _bl099_sync_precommit_hook
  _bl099_sync_prepush_notice   # BL-243-SYNC-SKIP-LOUD
  _bl099_doc_drift
  _bl333_sync_tool_matrix   # BL-333-MATRIX-SYNC
  _postmvp_policy_notice
  if [ "$DRY_RUN" = true ]; then
    print_info "[dry-run] would record each Currency System file it writes in .claude/manifest.json's currency.files{} (only when the project has a currency block)."
    print_info "[dry-run] would stamp .claude/manifest.json.soloFrameworkCommit to the framework HEAD."
  else
    print_step "Framework pin"
    _bl393_record_currency   # BL-393-SYNC-RECORD
    _bl099_stamp_pin
  fi

  echo ""
  # BL-099 review round 1 + round 2 (MAJOR-A): a doc whose apply did not land —
  # because it could not be backed up, or because the write itself failed — is
  # NEVER silenced. The run ends non-zero even though everything else succeeded,
  # and the summary says which way it failed. An operator must never be told a doc
  # was updated when it was not.
  if [ "$DOC_APPLY_FAILED" = true ]; then
    print_fail "Framework sync finished, but one or more vendored scripts, reference docs or tool-matrix files could NOT be applied — the backup or the write itself failed (see the REFUSING / FAILED lines above). Nothing upstream was applied to them, and each still holds its original bytes unless its line above says to restore it from its backup."
  fi
  if [ "$CURRENCY_RECORD_FAILED" = true ]; then
    print_fail "Framework sync finished, but the files it wrote are NOT recorded in .claude/manifest.json's currency.files{} (see the FAILED line above)."
  fi
  if [ "$CURRENCY_REPAIR_FAILED" = true ]; then
    print_fail "Framework sync finished, but the stale currency.files{} rows it found could NOT be repaired in .claude/manifest.json (see the FAILED line above); re-run --sync-framework once the cause it names is fixed."
  fi
  if [ "$DOC_APPLY_FAILED" = true ] || [ "$CURRENCY_RECORD_FAILED" = true ] || [ "$CURRENCY_REPAIR_FAILED" = true ]; then   # BL-393-SYNC-RECORD-EXIT
    exit 1
  fi
  if [ "$DRY_RUN" = true ]; then
    print_ok "Framework sync dry-run complete — nothing was written. Re-run without --dry-run to apply."
  else
    print_ok "Framework sync complete. Review with 'git status' / 'git diff', then commit the refreshed files yourself."
  fi
  exit 0
}

# BL-099: dedicated same-tier sync dispatch — after the sentinel guard (fired
# above for the non-backfill path), before the --backfill-only short-circuit and
# all tier-change logic.
if [ "$SYNC_FRAMEWORK" = true ]; then
  _run_sync_framework
fi

# ================================================================
# BL-109 SLICE-S3 — read-only staging (--plan)
# ================================================================
# Shares --sync-framework's guard preconditions (guard_not_in_framework +
# source-check + jq run FIRST), then hands off to the plan-staging engine, which
# writes ONLY inside docs/updates/<run>/ (invariant I1). It applies nothing and
# prompts for nothing.
#
# SENTINEL-UNDER-PLAN (declared decision — the CONSERVATIVE reading). Invariant I8
# freezes all APPLY under a pending-approval sentinel; the design is silent on
# --plan. The conservative reading of an ambiguous safety rule is to EXTEND it: a
# pending user decision freezes framework operations, --plan included. So --plan
# inherits the SAME block as sync/apply via the shared `_bl015_sentinel_guard`
# fired on the non-backfill path ABOVE (before any mutation, before this dispatch).
# We do NOT weaken that guard for --plan. A sentinel-blocked --plan exits non-zero
# and creates NO run folder (tests/test-plan-staging.sh::t_plan_blocked_under_sentinel).
_run_plan() {
  guard_not_in_framework || exit 1

  if [ -z "$PROJECT_ROOT" ]; then
    print_fail "No Solo Orchestrator project found."
    print_info "cd into your project (where .claude/phase-state.json lives), then run the FRAMEWORK clone's copy of this script with --plan."
    exit 1
  fi
  if ! command -v jq &>/dev/null; then
    print_fail "jq is required but not installed."; exit 1
  fi

  # SOURCE-CHECK — the running script MUST be the framework copy, not the project's
  # own vendored scripts/ (staging reads templates + git history from the framework
  # clone). Refuse before creating any run folder.
  #
  # NB: the `-ef` operand order below is DELIBERATELY the reverse of
  # _run_sync_framework's identical self-copy check. `-ef` is symmetric, so this is
  # the SAME test — but the guard-coverage registry (source-check/self-copy) pins the
  # sync line by EXACT string, and a byte-identical duplicate here would make its
  # neuter mis-target. Keep these two lines textually distinct.
  if [ "$PROJECT_ROOT/scripts" -ef "$SCRIPT_DIR" ]; then
    print_fail "--plan must run from the FRAMEWORK checkout, not the project's own scripts/ copy."
    print_info "From inside your project, run the framework clone's copy instead:"
    print_info "  cd \"$PROJECT_ROOT\" && bash /path/to/solo-orchestrator/scripts/upgrade-project.sh --plan"
    exit 1
  fi
  if [ "$ORCHESTRATOR_ROOT" -ef "$PROJECT_ROOT" ]; then
    print_fail "--plan target resolves to the framework repo itself — nothing to plan."
    exit 1
  fi

  # NB: the pending-approval sentinel is enforced EARLIER (the shared
  # _bl015_sentinel_guard on the non-backfill path, before any mutation). By the
  # time control reaches here, no sentinel is pending — the conservative I8 reading.

  # Shared libs, sourced framework-side (source-check passed).
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/lib/scaffold-shipped-set.sh"
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/lib/hook-templates.sh"
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/lib/currency-manifest.sh"
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/lib/freshness-detect.sh"
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/lib/render-project-docs.sh"
  # shellcheck source=/dev/null
  . "$SCRIPT_DIR/lib/plan-staging.sh"

  local cdf_home="${CDF_HOME:-$HOME/.claude-dev-framework}"
  echo ""
  print_step "Staging a framework update plan (read-only — writes only under docs/updates/)"
  local rundir=""
  # soif_plan_run is written fail-TOLERANT (like the S2 detector) and its header
  # states it assumes the caller does NOT run under errexit: many of its steps exit
  # non-zero BY DESIGN (`diff` returns 1 whenever files differ — the normal case;
  # `git merge-file` returns the conflict count). This script runs `set -euo
  # pipefail`, so run the plan with errexit OFF inside the substitution subshell —
  # the trailing `|| { … }` still catches a genuine precondition failure (exit 1).
  rundir="$(set +e; soif_plan_run "$PROJECT_ROOT" "$ORCHESTRATOR_ROOT" "$ORCHESTRATOR_ROOT/init.sh" "$cdf_home")" \
    || { print_fail "--plan failed to stage a run folder (see the message above)."; exit 1; }
  echo ""
  print_ok "Plan staged: $rundir"
  print_info "Review $(basename "$rundir")/UPDATE-PLAN.md, tick the items you want, then apply (S4)."
  exit 0
}

if [ "$PLAN" = true ]; then
  _run_plan     # BL-109-PLAN
fi

# --backfill-only short-circuits here — no track / deployment / POC
# transition follows.
if [ "$BACKFILL_ONLY" = true ]; then
  # BL-001: --backfill-only refreshes CDF assets too, parallel to the manifest
  # backfills above. Consistent with --backfill-only's existing semantics (a
  # deliberate operator-invoked migration that does not consult the BL-015
  # sentinel guard, which gates the track/deployment/POC transition path).
  _refresh_cdf_assets_solo
  exit 0
fi

# BL-018: outside --validate-only, still require at least one upgrade target so the script
# doesn't run a no-op end-to-end (was previously inferred late in the flow with confusing
# error messages if no flag was passed).
if [ "$SHOW_HELP" != true ] \
   && [ -z "$TARGET_TRACK" ] && [ -z "$TARGET_DEPLOYMENT" ] && [ "$_to_count" -eq 0 ]; then
  _upgrade_fail "no upgrade target specified" \
                "upgrade-project.sh needs at least one of --track, --deployment, --to-production, --to-sponsored-poc, or --to-private-poc." \
                "see --help for the full flag list." \
                "no_target_flag=true"
  exit 1
fi

# --- Help --- and --- Validate project root --- now sit directly after
# argument parsing (# BL-177-HELP-FIRST). See there.


# --- Prerequisites ---
if ! command -v jq &>/dev/null; then
  print_fail "jq is required but not installed."
  print_info "Install with: brew install jq (macOS) or apt install jq (Linux)"
  exit 1
fi

if ! command -v python3 &>/dev/null; then
  print_fail "python3 is required but not installed."
  exit 1
fi

# UAT 2026-04-25 fix (U-N): refuse to operate inside the framework repo.
guard_not_in_framework || exit 1

# --- BL-015 pending-approval sentinel respect (UAT 2026-04-25 fix C5) ---
# The full-upgrade sentinel guard was MOVED earlier (BL-081): it now runs
# before the shared idempotent backfill block (see the gated one-liner just
# above that block), so a sentinel-blocked full upgrade never touches
# .claude/skills/, the manifest, or any later project state. It intentionally
# runs before guard_not_in_framework/prereqs — the same position the
# --backfill-only guard already occupies — because that is the only point
# ahead of the backfill mutation. No guard call belongs here anymore.

# --- File paths ---
PHASE_STATE="$PROJECT_ROOT/.claude/phase-state.json"
TOOL_PREFS="$PROJECT_ROOT/.claude/tool-preferences.json"
CLAUDE_MD="$PROJECT_ROOT/CLAUDE.md"
INTAKE_MD="$PROJECT_ROOT/PROJECT_INTAKE.md"
APPROVAL_LOG="$PROJECT_ROOT/APPROVAL_LOG.md"
INTAKE_PROGRESS="$PROJECT_ROOT/.claude/intake-progress.json"
# BL-061: manifest.json carries a stale snapshot of deployment/poc_mode/track
# after upgrade-project.sh runs. Refresh it in the atomic mutation block so
# every reader of manifest.json sees the same tier as phase-state.json.
MANIFEST_JSON="$PROJECT_ROOT/.claude/manifest.json"

# --- Read current state ---
print_step "Reading current project state"

if [ ! -f "$PHASE_STATE" ]; then
  print_fail "Phase state file not found: $PHASE_STATE"
  exit 1
fi

CURRENT_PHASE=$(jq -r '.current_phase // 0' "$PHASE_STATE")
PROJECT_NAME=$(jq -r '.project // "Unknown"' "$PHASE_STATE")

# Read track from tool-preferences.json context, falling back to phase-state or intake-progress
CURRENT_TRACK=""
CURRENT_DEPLOYMENT=""
CURRENT_POC_MODE=""
CURRENT_PLATFORM=""
CURRENT_LANGUAGE=""
CURRENT_DEV_OS=""

if [ -f "$TOOL_PREFS" ]; then
  CURRENT_TRACK=$(jq -r '.context.track // ""' "$TOOL_PREFS")
  CURRENT_PLATFORM=$(jq -r '.context.platform // ""' "$TOOL_PREFS")
  CURRENT_LANGUAGE=$(jq -r '.context.language // ""' "$TOOL_PREFS")
  CURRENT_DEV_OS=$(jq -r '.context.dev_os // ""' "$TOOL_PREFS")
fi

# Fall back to intake-progress.json for deployment and POC mode
if [ -f "$INTAKE_PROGRESS" ]; then
  if [ -z "$CURRENT_TRACK" ]; then
    CURRENT_TRACK=$(jq -r '.track // ""' "$INTAKE_PROGRESS")
  fi
  # BL-095: same top-level key shape as phase-state — the shared reader
  # takes the file as an argument, so intake-progress reads route through
  # the fence too.
  CURRENT_DEPLOYMENT=$(soif_read_deployment "$INTAKE_PROGRESS")
  CURRENT_POC_MODE=$(soif_read_poc_mode "$INTAKE_PROGRESS")
  if [ "$CURRENT_POC_MODE" = "null" ]; then
    CURRENT_POC_MODE=""
  fi
  if [ -z "$CURRENT_PLATFORM" ]; then
    CURRENT_PLATFORM=$(jq -r '.platform // ""' "$INTAKE_PROGRESS")
  fi
  if [ -z "$CURRENT_LANGUAGE" ]; then
    CURRENT_LANGUAGE=$(jq -r '.language // ""' "$INTAKE_PROGRESS")
  fi
fi

# Final fallback: read from phase-state.json — the canonical source init.sh writes.
# UAT 2026-04-25 fix C4: agents 49,77,78,80,81,82 all hit "Project is not in
# POC mode" when intake-progress.json was missing because init.sh never creates
# it. phase-state.json carries .track/.deployment/.poc_mode from init.sh:1527.
if [ -f "$PHASE_STATE" ]; then
  if [ -z "$CURRENT_TRACK" ]; then
    CURRENT_TRACK=$(jq -r '.track // ""' "$PHASE_STATE")
  fi
  if [ -z "$CURRENT_DEPLOYMENT" ]; then
    CURRENT_DEPLOYMENT=$(soif_read_deployment "$PHASE_STATE")
  fi
  if [ -z "$CURRENT_POC_MODE" ]; then
    CURRENT_POC_MODE=$(soif_read_poc_mode "$PHASE_STATE")
    if [ "$CURRENT_POC_MODE" = "null" ]; then
      CURRENT_POC_MODE=""
    fi
  fi
fi

# Detect deployment from APPROVAL_LOG.md frontmatter if not in progress file
if [ -z "$CURRENT_DEPLOYMENT" ] && [ -f "$APPROVAL_LOG" ]; then
  CURRENT_DEPLOYMENT=$(grep -m1 '^deployment:' "$APPROVAL_LOG" 2>/dev/null | sed 's/deployment: *//' || echo "")
fi

# Detect deployment from CLAUDE.md or PROJECT_INTAKE.md if still empty
if [ -z "$CURRENT_DEPLOYMENT" ]; then
  if [ -f "$INTAKE_MD" ]; then
    if grep -q "Organizational" "$INTAKE_MD" 2>/dev/null; then
      CURRENT_DEPLOYMENT="organizational"
    elif grep -q "Personal" "$INTAKE_MD" 2>/dev/null; then
      CURRENT_DEPLOYMENT="personal"
    fi
  fi
fi

# Default dev_os
if [ -z "$CURRENT_DEV_OS" ]; then
  case "$(uname -s)" in
    Darwin*) CURRENT_DEV_OS="darwin" ;;
    Linux*)  CURRENT_DEV_OS="linux" ;;
    *)       CURRENT_DEV_OS="darwin" ;;
  esac
fi

# Validate we have enough state to proceed
if [ -z "$CURRENT_TRACK" ]; then
  print_fail "Cannot determine current track."
  print_info "Ensure .claude/tool-preferences.json or .claude/intake-progress.json exists with track info."
  exit 1
fi

if [ -z "$CURRENT_DEPLOYMENT" ]; then
  print_warn "Cannot determine current deployment type. Assuming personal."
  CURRENT_DEPLOYMENT="personal"
fi

print_ok "Project: $PROJECT_NAME"
print_ok "Current track: $CURRENT_TRACK"
print_ok "Current deployment: $CURRENT_DEPLOYMENT"
if [ -n "$CURRENT_POC_MODE" ]; then
  print_ok "Current POC mode: ${CURRENT_POC_MODE//_/ }"
fi
print_ok "Current phase: $CURRENT_PHASE"
echo ""

# ================================================================
# Resolve target state based on flags
# ================================================================

# Helper: get track rank (light=0, standard=1, full=2)
track_rank() {
  case "$1" in
    light)    echo 0 ;;
    standard) echo 1 ;;
    full)     echo 2 ;;
    *)        echo -1 ;;
  esac
}

# --to-production: infer target track and deployment
if [ "$TO_PRODUCTION" = true ]; then
  # Must currently be in POC mode
  if [ -z "$CURRENT_POC_MODE" ]; then
    print_fail "Project is not in POC mode. Use --track and/or --deployment for non-POC upgrades."
    exit 1
  fi

  # Default target track: standard (or keep current if already higher)
  if [ -z "$TARGET_TRACK" ]; then
    if [ "$(track_rank "$CURRENT_TRACK")" -lt "$(track_rank "standard")" ]; then
      TARGET_TRACK="standard"
      print_warn "Track will auto-bump from $CURRENT_TRACK -> standard."
      print_warn "  --to-production requires standard or higher (release-pipeline policy)."
      print_warn "  Pass --track light to keep current track, or --track full to upgrade further."
    else
      TARGET_TRACK="$CURRENT_TRACK"
    fi
  fi

  # Audit cluster 2 follow-up (2026-06): Production is a tier-neutral
  # mode per baseline §2.5 — valid for either deployment. Pre-fix this
  # forced personal/Private POC + --to-production into organizational,
  # silently converting the tier. Now Production preserves whatever
  # deployment the project already has; the operator can pass
  # --deployment organizational explicitly if they want to upgrade
  # deployment AND POC mode in one shot.
  if [ -z "$TARGET_DEPLOYMENT" ]; then
    TARGET_DEPLOYMENT="$CURRENT_DEPLOYMENT"
  fi
fi

# --to-sponsored-poc: personal/light -> organizational/light
if [ "$TO_SPONSORED_POC" = true ]; then
  if [ "$CURRENT_DEPLOYMENT" = "organizational" ] && [ "$CURRENT_POC_MODE" = "sponsored_poc" ]; then
    print_warn "Project is already a Sponsored POC. Nothing to do."
    exit 0
  fi
  if [ "$CURRENT_DEPLOYMENT" = "organizational" ] && [ -z "$CURRENT_POC_MODE" ]; then
    print_fail "Project is already organizational/production. Cannot downgrade to Sponsored POC."
    exit 1
  fi
  TARGET_DEPLOYMENT="organizational"
  # Track stays the same for POC transition
  if [ -z "$TARGET_TRACK" ]; then
    TARGET_TRACK="$CURRENT_TRACK"
  fi
fi

# --to-private-poc: -> personal/private_poc
# Audit code-upgrade-project-1 + tier-crosscheck-3 (2026-06): Private POC
# is always a personal deployment per baseline §2.5. Prior behavior set
# TARGET_DEPLOYMENT=organizational, producing the impossible
# organizational/private_poc shape. The three existing guards already
# block any path where CURRENT_DEPLOYMENT=organizational, so by the time
# we reach the assignment we know the project is personal.
if [ "$TO_PRIVATE_POC" = true ]; then
  if [ "$CURRENT_DEPLOYMENT" = "personal" ] && [ "$CURRENT_POC_MODE" = "private_poc" ]; then
    print_warn "Project is already a Private POC. Nothing to do."
    exit 0
  fi
  if [ "$CURRENT_DEPLOYMENT" = "organizational" ] && [ "$CURRENT_POC_MODE" = "private_poc" ]; then
    # Legacy projects produced by the pre-fix --to-private-poc may exist
    # in this impossible shape; treat as already-POC and warn.
    print_warn "Project records an organizational/private_poc shape (pre-fix legacy). Treating as already a Private POC. Nothing to do."
    exit 0
  fi
  if [ "$CURRENT_DEPLOYMENT" = "organizational" ] && [ "$CURRENT_POC_MODE" = "sponsored_poc" ]; then
    print_fail "Cannot downgrade Sponsored POC to Private POC. POC modes only progress upward."
    exit 1
  fi
  if [ "$CURRENT_DEPLOYMENT" = "organizational" ] && [ -z "$CURRENT_POC_MODE" ]; then
    print_fail "Project is already organizational/production. Cannot downgrade to Private POC."
    exit 1
  fi
  TARGET_DEPLOYMENT="personal"
  # Track stays the same for POC transition
  if [ -z "$TARGET_TRACK" ]; then
    TARGET_TRACK="$CURRENT_TRACK"
  fi
fi

# Use current values if not specified
if [ -z "$TARGET_TRACK" ]; then
  TARGET_TRACK="$CURRENT_TRACK"
fi
if [ -z "$TARGET_DEPLOYMENT" ]; then
  TARGET_DEPLOYMENT="$CURRENT_DEPLOYMENT"
fi

# ================================================================
# Validate the upgrade
# ================================================================
print_step "Validating upgrade"

# Validate target track
if ! echo "$VALID_TRACKS" | grep -qw "$TARGET_TRACK"; then
  print_fail "Invalid target track: $TARGET_TRACK (must be: light, standard, full)"
  exit 1
fi

# Validate target deployment
if ! echo "$VALID_DEPLOYMENTS" | grep -qw "$TARGET_DEPLOYMENT"; then
  print_fail "Invalid target deployment: $TARGET_DEPLOYMENT (must be: personal, organizational)"
  exit 1
fi

# Cannot downgrade track
CURRENT_RANK=$(track_rank "$CURRENT_TRACK")
TARGET_RANK=$(track_rank "$TARGET_TRACK")
if [ "$TARGET_RANK" -lt "$CURRENT_RANK" ]; then
  print_fail "Cannot downgrade track from $CURRENT_TRACK to $TARGET_TRACK."
  exit 1
fi

# Cannot downgrade deployment
if [ "$CURRENT_DEPLOYMENT" = "organizational" ] && [ "$TARGET_DEPLOYMENT" = "personal" ]; then
  print_fail "Cannot downgrade deployment from organizational to personal."
  exit 1
fi

# Cannot go from production to POC. Both branches must include the
# deployment guard — without it, personal projects (poc_mode is always null
# when deployment=personal) are wrongly classified as production. The
# --to-private-poc branch was fixed in PR #24 (T1-D); R3-A applies the same
# deployment check to --to-sponsored-poc.
if [ -z "$CURRENT_POC_MODE" ] && [ "$TO_SPONSORED_POC" = true ] && [ "$CURRENT_DEPLOYMENT" = "organizational" ]; then
  print_fail "Cannot downgrade a production project to POC mode."
  exit 1
fi
if [ -z "$CURRENT_POC_MODE" ] && [ "$TO_PRIVATE_POC" = true ] && [ "$CURRENT_DEPLOYMENT" = "organizational" ]; then
  print_fail "Cannot downgrade a production project to POC mode."
  exit 1
fi

# Determine what changes
TRACK_CHANGES=false
DEPLOYMENT_CHANGES=false
POC_REMOVED=false
POC_TO_SPONSORED=false
POC_TO_PRIVATE=false

if [ "$TARGET_TRACK" != "$CURRENT_TRACK" ]; then
  TRACK_CHANGES=true
fi

if [ "$TARGET_DEPLOYMENT" != "$CURRENT_DEPLOYMENT" ]; then
  DEPLOYMENT_CHANGES=true
fi

# tier-crosscheck-6 (final S3 audit finding): personal→organizational
# deployment changes Phase 1→2 from a self-attested invariant into one
# under STA governance, including the Mandatory ZDR gate
# (docs/governance-framework.md § VII line 299). If the project's
# .claude/process-state.json::phase1_artifacts has no data_classification,
# this upgrade leaves an unenforceable promise behind: check-phase-gate.sh
# will FAIL Phase 1→2 backstop until the operator runs reconfigure-
# project.sh. Refuse the upgrade upfront with a clear pointer.
#
# Behavior contract:
#   * Non-interactive (CI=true / SOIF_NONINTERACTIVE=1 / no TTY) →
#     hard refuse with the remediation command.
#   * Interactive → also refuse for now; the wizard-driven prompt path
#     lives in scripts/intake-wizard.sh. Interactive operators are
#     redirected there. (A later release may add an in-place prompt
#     here once the lib/helpers.sh prompt_choice helper is wired
#     through this script's flag-parsing layer — out of scope for the
#     hard-block PR.)
if [ "$DEPLOYMENT_CHANGES" = true ] && \
   [ "$CURRENT_DEPLOYMENT" = "personal" ] && \
   [ "$TARGET_DEPLOYMENT" = "organizational" ]; then
  _zdr_pstate="$PROJECT_ROOT/.claude/process-state.json"
  _zdr_classification=""
  if [ -f "$_zdr_pstate" ] && command -v jq >/dev/null 2>&1; then
    _zdr_classification=$(jq -r '.phase1_artifacts.data_classification // ""' "$_zdr_pstate" 2>/dev/null || echo "")
    [ "$_zdr_classification" = "null" ] && _zdr_classification=""
  fi
  if [ -z "$_zdr_classification" ]; then
    _upgrade_fail "--deployment organizational blocked — data_classification not set (tier-crosscheck-6)" \
                  "Personal→Organizational upgrade activates the Phase 1→2 ZDR gate (docs/governance-framework.md § VII line 299). The project's $_zdr_pstate has no phase1_artifacts.data_classification, so check-phase-gate.sh would FAIL Phase 1→2 backstop immediately after this upgrade." \
                  "set data_classification BEFORE upgrading, e.g.: bash scripts/reconfigure-project.sh --field data_classification --new <public|internal|confidential|pii|financial|health|regulated>. Then set the ZDR attestation: bash scripts/reconfigure-project.sh --field zdr_attested --new true. Then re-run this upgrade." \
                  "deployment_change=personal->organizational; classification=(unset); pstate=$_zdr_pstate"
    exit 1
  fi
fi

# code-upgrade-project-8: Pre-Phase-0 pre-condition gate for --to-production.
# Per docs/governance-framework.md:230, Sponsored POC defers 3 of the 6
# governance pre-conditions (insurance, liability, ITSM, backup
# maintainer), Private POC defers all 6, and Production requires every
# row cleared. Before this gate the script silently flipped POC_REMOVED
# regardless of whether APPROVAL_LOG.md reflected the deferred work
# being closed out — a fictional governance check the doc promised but
# the code never enforced. Skipped for personal deployments because
# templates/generated/approval-log-personal.tmpl pre-fills all 6 rows
# with __TODAY__ at init time (auto-satisfied).
if [ "$TO_PRODUCTION" = true ] && [ -n "$CURRENT_POC_MODE" ]; then
  if [ "$CURRENT_DEPLOYMENT" = "organizational" ]; then
    # Canonical Pre-Phase-0 row labels — matches
    # the BL-170 append-design shape in templates/generated/approval-log-org.tmpl (rows are operator-appended, numbered per its Pre-Phase-0 instruction).
    _gov_labels=(
      "AI deployment path approved"
      "Insurance coverage confirmed"
      "Liability entity designated"
      "Project sponsor assigned"
      "Backup maintainer designated"
      "ITSM project registered"
    )
    # Parse acked-rows into a lookup string ",1,2,3,".
    _ack_lookup=""
    if [ -n "$ACK_PRECONDITIONS" ]; then
      _ack_lookup=",$ACK_PRECONDITIONS,"
    fi
    # Walk rows 1-6, mark each as dated / acked / missing.
    _missing_rows=""
    _missing_labels=""
    for _n in 1 2 3 4 5 6; do
      _dated=false
      if [ -f "$APPROVAL_LOG" ]; then
        # Extract the row matching `| N |` from the Pre-Phase 0 section
        # and check the Date column (5th pipe-separated field for org
        # template: # | Pre-Condition | Approver | Role | Date | ...).
        # Sanitized per PR #53 (code-check-gates-4) — a missing match
        # was previously yielding "0\n0" through `|| echo 0`.
        _date_field=$(awk -v rownum="$_n" '
          /^## Pre-Phase 0/ { in_section = 1; next }
          in_section && /^## / { in_section = 0 }
          in_section && $0 ~ "^\\| *" rownum " *\\|" {
            # Split on |, trim, return the Date column (field 6 of awk
            # split because leading empty field before first |).
            n = split($0, parts, "|")
            if (n >= 6) {
              gsub(/^[ \t]+|[ \t]+$/, "", parts[6])
              print parts[6]
              exit
            }
          }
        ' "$APPROVAL_LOG" 2>/dev/null || true)
        if echo "$_date_field" | grep -qE '^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$'; then
          _dated=true
        fi
      fi
      # Ack overrides only if not already dated.
      _acked=false
      if [ "$_dated" = false ] && [ -n "$_ack_lookup" ] && echo "$_ack_lookup" | grep -q ",$_n,"; then
        _acked=true
      fi
      if [ "$_dated" = false ] && [ "$_acked" = false ]; then
        _missing_rows="${_missing_rows}${_missing_rows:+,}$_n"
        _idx=$((_n - 1))
        _missing_labels="${_missing_labels}${_missing_labels:+; }$_n=${_gov_labels[$_idx]}"
      fi
    done

    if [ -n "$_missing_rows" ]; then
      _upgrade_fail "--to-production blocked — Pre-Phase-0 pre-conditions not cleared" \
                    "APPROVAL_LOG.md rows [$_missing_rows] lack a dated approval (and were not acknowledged via --ack-preconditions). Per docs/governance-framework.md §V Production requires all 6 pre-conditions cleared; Sponsored POC requires rows 1,4 (AI deployment path, sponsor) upfront and defers rows 2,3,5,6 (insurance, liability, backup, ITSM); Private POC defers all 6. Deferred rows must be cleared before --to-production." \
                    "fill in the Date column for the missing rows in APPROVAL_LOG.md (see Pre-Phase 0 section), OR re-run with --non-interactive --ack-preconditions=<N1,N2,...> after recording the equivalent approvals out-of-band." \
                    "missing_rows=[$_missing_rows]; missing_labels=[$_missing_labels]; approval_log=$APPROVAL_LOG"
      exit 1
    fi

    # Audit the ack-bypass when it was actually used.
    if [ -n "$ACK_PRECONDITIONS" ]; then
      mkdir -p "$PROJECT_ROOT/.claude"
      [ -f "$PROJECT_ROOT/.claude/bypass-audit.json" ] || echo "[]" > "$PROJECT_ROOT/.claude/bypass-audit.json"
      _ack_ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
      _ack_rows_json=$(echo "$ACK_PRECONDITIONS" | jq -Rc 'split(",") | map(tonumber)')
      _ack_row=$(jq -nc \
        --arg ts "$_ack_ts" \
        --argjson rows "$_ack_rows_json" \
        --arg poc "$CURRENT_POC_MODE" \
        '{timestamp:$ts, session_id:null, type:"enforcement_level_set", actor:"user_terminal",
          enforcement_level_at_event:"strict",
          details:{action:"to_production_preconditions_acked", rows:$rows, from_poc_mode:$poc, source:"upgrade-project.sh"},
          user_response:"accepted", final_outcome:"bypassed"}')
      _ack_tmp=$(mktemp)
      jq --argjson r "$_ack_row" '. + [$r]' "$PROJECT_ROOT/.claude/bypass-audit.json" > "$_ack_tmp" \
        && mv "$_ack_tmp" "$PROJECT_ROOT/.claude/bypass-audit.json"
    fi
  fi
  POC_REMOVED=true
fi

if [ "$TO_SPONSORED_POC" = true ] && [ "$CURRENT_POC_MODE" != "sponsored_poc" ]; then
  POC_TO_SPONSORED=true
fi

if [ "$TO_PRIVATE_POC" = true ] && [ "$CURRENT_POC_MODE" != "private_poc" ]; then
  POC_TO_PRIVATE=true
fi

# Check if anything actually changes
if [ "$TRACK_CHANGES" = false ] && [ "$DEPLOYMENT_CHANGES" = false ] && \
   [ "$POC_REMOVED" = false ] && [ "$POC_TO_SPONSORED" = false ] && \
   [ "$POC_TO_PRIVATE" = false ]; then
  print_warn "No changes needed — project is already at $CURRENT_TRACK/$CURRENT_DEPLOYMENT."
  exit 0
fi

print_ok "Upgrade is valid"
echo ""

# ================================================================
# Show what will change
# ================================================================
print_step "Upgrade plan"
echo ""
echo -e "  ${BOLD}Project:${NC}    $PROJECT_NAME"
echo ""

if [ "$TRACK_CHANGES" = true ]; then
  echo -e "  ${BOLD}Track:${NC}      $CURRENT_TRACK -> ${GREEN}$TARGET_TRACK${NC}"
fi
if [ "$DEPLOYMENT_CHANGES" = true ]; then
  echo -e "  ${BOLD}Deployment:${NC} $CURRENT_DEPLOYMENT -> ${GREEN}$TARGET_DEPLOYMENT${NC}"
fi
if [ "$POC_REMOVED" = true ]; then
  echo -e "  ${BOLD}POC Mode:${NC}   ${CURRENT_POC_MODE//_/ } -> ${GREEN}Production${NC}"
fi
if [ "$POC_TO_SPONSORED" = true ]; then
  echo -e "  ${BOLD}POC Mode:${NC}   ${CURRENT_POC_MODE:-private poc} -> ${GREEN}Sponsored POC${NC}"
fi
if [ "$POC_TO_PRIVATE" = true ]; then
  echo -e "  ${BOLD}POC Mode:${NC}   ${CURRENT_POC_MODE:-none} -> ${GREEN}Private POC${NC}"
fi

echo ""
echo -e "  ${BOLD}Files that will be updated:${NC}"
echo "    - .claude/phase-state.json"
if [ -f "$TOOL_PREFS" ]; then
  echo "    - .claude/tool-preferences.json"
fi
if [ -f "$CLAUDE_MD" ]; then
  echo "    - CLAUDE.md"
fi
if [ -f "$INTAKE_MD" ]; then
  echo "    - PROJECT_INTAKE.md"
fi
if [ "$DEPLOYMENT_CHANGES" = true ] && [ -f "$APPROVAL_LOG" ]; then
  echo "    - APPROVAL_LOG.md (restructured for organizational governance)"
fi
if [ -f "$INTAKE_PROGRESS" ]; then
  echo "    - .claude/intake-progress.json"
fi
echo ""

# --- Interactive confirmation ---
# Wave-3 raw-read sweep: prompt_yes_no honors !-t 0 / CI /
# SOIF_NONINTERACTIVE. The interactive default here is Y (the upgrade
# wizard pre-printed the change plan and the operator typing Enter
# means "yes proceed"), but in non-interactive contexts prompt_yes_no
# hard-returns N — so the else-branch's "Non-interactive mode —
# proceeding with upgrade." auto-Y is preserved explicitly here for
# CI/scripted callers who already accepted the change plan upstream
# (e.g. spec-driven upgrades, replay UAT).
if [ -t 0 ]; then
  if ! prompt_yes_no "$(echo -e "  ${BOLD}Proceed with this upgrade? [Y/n]${NC}")" "Y"; then
    print_info "Upgrade cancelled."
    exit 0
  fi
  echo ""
else
  print_info "Non-interactive mode — proceeding with upgrade."
  echo ""
fi

# ================================================================
# Pre-backup of the helpers replaced after the commit (`## BL-398:`)
# ================================================================
# The BL-046 helper libs and the BL-320 helper refresh (pending-approval.sh,
# lint-uat-scenarios.sh, hooks/bypass-detector.sh) are copied at
# the END of this path, after the tier change is committed — where a refused
# backup could not be re-run: the same command then stops at "No changes
# needed". Karl's ruling S1: each copy there that _bl394_needs_archive says must
# be kept is backed up HERE instead, through _bl398_keep_bak, before the first
# tier mutation (the snapshot below) and after every exit that never reaches
# those copies (--sync-framework, --plan, --backfill-only, a refused
# validation, "No changes needed", a declined confirmation). A backup that does
# not land refuses and exits 1 with nothing about the tier changed, so the same
# command re-run after the fix does the whole upgrade. The copies stay where
# they are, and the copy steps below only copy: every path that reaches them
# has passed through this one, so they never archive a second time
# (`# BL-398-COPY-NO-REARCHIVE`). If the tier change rolls back after this,
# the backup stays (ruled acceptable). Run in a subshell: _bl394_needs_archive
# may source lib/currency-manifest.sh, which this path otherwise never loads.
_BL398_HELPER_LIBS="helpers-core.sh helpers-full.sh"
_BL398_HELPERS="pending-approval.sh lint-uat-scenarios.sh hooks/bypass-detector.sh"
_bl398_pre_backup() {
  local rel="" src="" dst="" bak="" lib=""
  for rel in $_BL398_HELPERS $(for lib in $_BL398_HELPER_LIBS; do printf 'lib/%s ' "$lib"; done); do
    src="$SCRIPT_DIR/$rel"; dst="$PROJECT_ROOT/scripts/$rel"
    [ -f "$src" ] && [ -f "$dst" ] || continue
    if [ "$src" -ef "$dst" ] || cmp -s "$src" "$dst"; then continue; fi
    _bl394_needs_archive "scripts/$rel" "$dst" || continue   # BL-398-PRE-WHEN
    if ! bak="$(_bl398_keep_bak "$dst")"; then   # BL-398-PRE-BAK
      print_fail "REFUSING to upgrade — could not write a verified backup of scripts/$rel at ${bak#"$PROJECT_ROOT"/}; this upgrade replaces that file after its commit. Your copy is untouched and nothing about the tier has changed; fix the destination (permissions / disk space) and re-run the same command."
      return 1   # BL-398-PRE-REFUSE
    fi
    print_ok "scripts/$rel is kept as ${bak#"$PROJECT_ROOT"/} — this upgrade replaces it with the framework's copy after its commit"
  done
  return 0
}
( _bl398_pre_backup ) || exit 1   # BL-398-PRE-EXIT

# ================================================================
# Atomic mutation block: snapshot → mutate → commit OR rollback
# ================================================================
# Audit code-upgrade-project-5: the 6 python3 heredocs below and the
# final `git commit` form a non-atomic mutation that touches 7 files.
# Pre-fix, ANY mid-run interruption (SIGINT, python3 KeyError, git
# commit failure) could leave the project half-mutated. The next run
# would re-read the partially-written phase-state.json and compute
# DEPLOYMENT_CHANGES=false, silently skipping the CLAUDE.md governance
# section and APPROVAL_LOG.md restructure — operator stuck with stale
# CLAUDE.md and forced to hand-edit phase-state.json to recover.
#
# Audit baseline §5.22 mandates "non-destructive of technical work."
#
# Fix mirrors the proven sibling pattern in scripts/reconfigure-
# project.sh:82-183 (PR #57, 8 weeks in production, no regressions):
#   1. Snapshot every potentially-mutated file into
#      .claude/upgrade-snapshots/<UTC-timestamp>/ before any write.
#   2. Install `trap _upgrade_rollback INT TERM ERR` so SIGINT, kill,
#      `set -e` ERR, or an explicit rollback call all restore state.
#   3. Clear the trap only after `git commit` succeeds.
#   4. Keep-3 retention on snapshot dirs — preserves forensic history
#      without unbounded growth.
SNAPSHOT_ROOT="$PROJECT_ROOT/.claude/upgrade-snapshots"
_upgrade_snapshot_dir=""
# Files this script may mutate. Order matches the heredoc sequence
# below; only files present at snapshot time are saved (and only those
# are restored on rollback — no spurious empty files).
_UPGRADE_MUTATED_FILES=(
  "$TOOL_PREFS"
  "$PHASE_STATE"
  "$INTAKE_PROGRESS"
  "$CLAUDE_MD"
  "$INTAKE_MD"
  "$APPROVAL_LOG"
  "$PROJECT_ROOT/PRODUCT_MANIFESTO.md"
  "$MANIFEST_JSON"
)

_upgrade_snapshot_pre_mutation() {
  mkdir -p "$SNAPSHOT_ROOT"
  local ts
  ts=$(date -u +"%Y-%m-%dT%H-%M-%SZ")
  # Append a millisecond / pid suffix so two upgrades inside the same
  # wall-clock second still get distinct dirs (race-safe under test
  # harness churn and Karl's keep-3 retention assertion).
  _upgrade_snapshot_dir="$SNAPSHOT_ROOT/$ts-$$"
  local n=0
  while [ -e "$_upgrade_snapshot_dir" ]; do
    n=$((n + 1))
    _upgrade_snapshot_dir="$SNAPSHOT_ROOT/$ts-$$-$n"
  done
  mkdir -p "$_upgrade_snapshot_dir"
  local f
  for f in "${_UPGRADE_MUTATED_FILES[@]}"; do
    if [ -f "$f" ]; then
      # Preserve path under PROJECT_ROOT so restore is unambiguous.
      local rel="${f#$PROJECT_ROOT/}"
      mkdir -p "$_upgrade_snapshot_dir/$(dirname "$rel")"
      cp "$f" "$_upgrade_snapshot_dir/$rel"
    fi
  done
  print_info "Pre-mutation snapshot: $_upgrade_snapshot_dir"
}

_upgrade_rollback() {
  # Sourced from the trap (INT/TERM/ERR) and from explicit commit-fail
  # paths. Safe to call multiple times — second call is a no-op if the
  # snapshot dir has been cleaned up.
  trap - INT TERM ERR
  if [ -z "$_upgrade_snapshot_dir" ] || [ ! -d "$_upgrade_snapshot_dir" ]; then
    return 0
  fi
  echo "" >&2
  print_warn "Upgrade interrupted — rolling back to pre-mutation snapshot."
  local f rel
  for f in "${_UPGRADE_MUTATED_FILES[@]}"; do
    rel="${f#$PROJECT_ROOT/}"
    if [ -f "$_upgrade_snapshot_dir/$rel" ]; then
      cp "$_upgrade_snapshot_dir/$rel" "$f"
    fi
  done
  print_info "Snapshot retained for forensics: $_upgrade_snapshot_dir"
  print_info "Inspect with: ls -la $_upgrade_snapshot_dir"
  exit 1
}

_upgrade_prune_snapshots() {
  # Keep-3 retention. Run after successful commit so forensic history
  # of recent failures isn't accidentally pruned mid-failure path.
  [ -d "$SNAPSHOT_ROOT" ] || return 0
  # macOS find doesn't ship `-printf`; use stat for mtime sort. Bash 3.2
  # compatible — no associative arrays.
  local dirs
  dirs=$(find "$SNAPSHOT_ROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null \
    | while IFS= read -r d; do
        # POSIX-portable stat: try GNU form, fall back to BSD.
        m=$(stat -c '%Y' "$d" 2>/dev/null || stat -f '%m' "$d" 2>/dev/null || echo 0)
        printf '%s\t%s\n' "$m" "$d"
      done \
    | sort -n)
  local count
  count=$(printf '%s\n' "$dirs" | grep -c .)
  if [ "$count" -le 3 ]; then
    return 0
  fi
  local to_drop=$((count - 3))
  printf '%s\n' "$dirs" | head -n "$to_drop" | cut -f2- | while IFS= read -r d; do
    [ -n "$d" ] && rm -rf "$d"
  done
}

_upgrade_snapshot_pre_mutation
trap _upgrade_rollback INT TERM ERR

# ================================================================
# 1. Update .claude/tool-preferences.json
# ================================================================
if [ -f "$TOOL_PREFS" ]; then
  print_step "Updating .claude/tool-preferences.json"

  python3 << 'PYEOF' - "$TOOL_PREFS" "$TARGET_TRACK" "$TARGET_DEPLOYMENT"
import json, sys
from datetime import date

tool_prefs_path = sys.argv[1]
new_track = sys.argv[2]
new_deployment = sys.argv[3]

with open(tool_prefs_path) as f:
    data = json.load(f)

if "context" not in data:
    data["context"] = {}

data["context"]["track"] = new_track
data["resolved_at"] = str(date.today())

with open(tool_prefs_path, 'w') as f:
    json.dump(data, f, indent=2)
    f.write('\n')
PYEOF

  print_ok "Updated track to $TARGET_TRACK in tool-preferences.json"
fi

# ================================================================
# 2. Update .claude/phase-state.json
# ================================================================
print_step "Updating .claude/phase-state.json"

# phase-state.json doesn't have a track field by default, but we add one
# for upgrade tracking. We also preserve existing gates.
python3 << 'PYEOF' - "$PHASE_STATE" "$TARGET_TRACK" "$POC_REMOVED" "$POC_TO_SPONSORED" "$POC_TO_PRIVATE" "$TARGET_DEPLOYMENT"
import json, sys
from datetime import date

phase_state_path = sys.argv[1]
new_track = sys.argv[2]
poc_removed = sys.argv[3] == "true"
poc_to_sponsored = sys.argv[4] == "true"
poc_to_private = sys.argv[5] == "true"
new_deployment = sys.argv[6]

with open(phase_state_path) as f:
    data = json.load(f)

data["track"] = new_track
# UAT 2026-04-26 fix (U-J / T2-G): write the resolved deployment field on
# every upgrade. Previously this heredoc only wrote .track, leaving
# .deployment in phase-state.json out of sync with the upgrade banner and
# with PROJECT_INTAKE.md / CLAUDE.md (which the later heredocs do update).
data["deployment"] = new_deployment
data["last_upgrade"] = str(date.today())
# BL-073: stamp the review-manifest gate enforcement flag on any tier
# advance so a pre-existing (grandfathered) project ADVANCED after BL-073
# ships opts into the track-aware Phase 3→4 review gate. Idempotent —
# a project created post-BL-073 already carries the flag as true.
data["review_gate_enforced"] = True

if poc_removed:
    if "poc_mode" in data:
        del data["poc_mode"]
elif poc_to_sponsored:
    data["poc_mode"] = "sponsored_poc"
elif poc_to_private:
    data["poc_mode"] = "private_poc"

with open(phase_state_path, 'w') as f:
    json.dump(data, f, indent=2)
    f.write('\n')
PYEOF

print_ok "Updated phase-state.json"

# ================================================================
# 2b. Update .claude/manifest.json (BL-061)
# ================================================================
# BL-061 (adversarial cert pass S-4, 2026-06-29): pre-fix upgrade-project.sh
# refreshed phase-state.json but left manifest.json's snapshot of
# deployment / poc_mode pointing at the pre-upgrade tier. That two-source
# split encouraged bugs where a downstream reader consulted manifest.json
# and gated the wrong tier (e.g., check-phase-gate.sh's Phase 1→2 backstop
# reads manifest.json::mode; scripts/escalate-to-user.sh reads
# manifest.json::enforcement_level whose meaning depends on deployment).
# Refresh manifest.json inside the same atomic block so both files always
# tell the same story after a commit.
#
# Scope: deployment + poc_mode. These are the two tier-tracked fields the
# BL-030 backfill wrote (see upgrade-project.sh:310-320). Track, host, mode,
# remote_url, enforcement_level, frameworkCommit, and frameworkVersion are
# NOT touched here — their owners are init.sh, reconfigure-project.sh, and
# the CDF installer, and refreshing them from upgrade-project.sh would
# either be a no-op (host/remote_url) or wrong (enforcement_level, which
# reconfigure-project.sh owns).
#
# Atomicity: MANIFEST_JSON was added to _UPGRADE_MUTATED_FILES so the
# pre-mutation snapshot captures it and the ERR/INT/TERM trap rolls it
# back alongside phase-state.json on any interruption.
if [ -f "$MANIFEST_JSON" ]; then
  print_step "Refreshing .claude/manifest.json (deployment, poc_mode) — BL-061"

  # Encode the resolved POC mode as JSON: `null` when we're removing it,
  # otherwise the string literal ("private_poc" / "sponsored_poc"). This
  # mirrors the phase-state.json write above and matches init.sh:1780-1794.
  if [ "$POC_REMOVED" = true ]; then
    _mf_poc_arg="null"
  elif [ "$POC_TO_SPONSORED" = true ]; then
    _mf_poc_arg='"sponsored_poc"'
  elif [ "$POC_TO_PRIVATE" = true ]; then
    _mf_poc_arg='"private_poc"'
  elif [ -n "$CURRENT_POC_MODE" ]; then
    _mf_poc_arg="\"$CURRENT_POC_MODE\""
  else
    _mf_poc_arg="null"
  fi

  _mf_tmp="$(mktemp)"
  # jq --argjson keeps the null-vs-string distinction; --arg would stringify
  # null to "null" which would poison downstream readers.
  jq --arg dep "$TARGET_DEPLOYMENT" \
     --argjson pm "$_mf_poc_arg" \
     '. + {deployment: $dep, poc_mode: $pm}' \
     "$MANIFEST_JSON" > "$_mf_tmp" \
    && mv "$_mf_tmp" "$MANIFEST_JSON"
  rm -f "$_mf_tmp"

  print_ok "Updated manifest.json (deployment=$TARGET_DEPLOYMENT poc_mode=$_mf_poc_arg)"
fi

# ================================================================
# 3. Update .claude/intake-progress.json (if exists)
# ================================================================
if [ -f "$INTAKE_PROGRESS" ]; then
  print_step "Updating .claude/intake-progress.json"

  python3 << 'PYEOF' - "$INTAKE_PROGRESS" "$TARGET_TRACK" "$TARGET_DEPLOYMENT" "$POC_REMOVED" "$POC_TO_SPONSORED" "$POC_TO_PRIVATE"
import json, sys

progress_path = sys.argv[1]
new_track = sys.argv[2]
new_deployment = sys.argv[3]
poc_removed = sys.argv[4] == "true"
poc_to_sponsored = sys.argv[5] == "true"
poc_to_private = sys.argv[6] == "true"

with open(progress_path) as f:
    data = json.load(f)

data["track"] = new_track
data["deployment"] = new_deployment

if poc_removed:
    data["poc_mode"] = None
elif poc_to_sponsored:
    data["poc_mode"] = "sponsored_poc"
elif poc_to_private:
    data["poc_mode"] = "private_poc"

with open(progress_path, 'w') as f:
    json.dump(data, f, indent=2)
    f.write('\n')
PYEOF

  print_ok "Updated intake-progress.json"
fi

# ================================================================
# 4. Update CLAUDE.md
# ================================================================
if [ -f "$CLAUDE_MD" ]; then
  print_step "Updating CLAUDE.md"

  python3 << 'PYEOF' - "$CLAUDE_MD" "$TARGET_TRACK" "$TARGET_DEPLOYMENT" "$CURRENT_TRACK" "$CURRENT_DEPLOYMENT" "$POC_REMOVED" "$DEPLOYMENT_CHANGES" "$POC_TO_SPONSORED" "$POC_TO_PRIVATE"
import re, sys

claude_md_path = sys.argv[1]
new_track = sys.argv[2]
new_deployment = sys.argv[3]
old_track = sys.argv[4]
old_deployment = sys.argv[5]
poc_removed = sys.argv[6] == "true"
deployment_changes = sys.argv[7] == "true"
poc_to_sponsored = sys.argv[8] == "true"
poc_to_private = sys.argv[9] == "true"

with open(claude_md_path) as f:
    content = f.read()

# Update track in Project Identity section
content = re.sub(
    r'(\*\*Track:\*\*\s*).*',
    r'\g<1>' + new_track.capitalize(),
    content
)

# Remove POC watermarks if upgrading to production
if poc_removed:
    # Remove lines containing POC constraint warnings
    lines = content.split('\n')
    filtered = []
    skip_block = False
    for line in lines:
        # Skip POC-specific warning blocks. Audit code-upgrade-project-4
        # (2026-06): the regex must NOT match identifiers like
        # POC_MODE_FOO (word boundary required), AND skip_block must
        # terminate not only on blank lines but also on a markdown
        # heading or list-item line — otherwise a mid-paragraph "POC
        # mode" / "POC constraints" mention inside a numbered list or
        # right before a heading silently swallows the trailing items /
        # the heading + body. Operator-customized CLAUDE.md only;
        # default templates have no POC prose, so this is a real bug
        # with a narrow but data-loss blast radius.
        if re.search(r'POC (mode|constraints)\b', line, re.IGNORECASE):
            skip_block = True
            continue
        if skip_block and (
            line.strip() == ''
            or line.lstrip().startswith('#')
            or re.match(r'^\s*[-*+]\s|^\s*\d+\.\s', line)
        ):
            skip_block = False
            # fall through — preserve the terminator line (heading or
            # list item); only blank lines are dropped (continue below).
            if line.strip() == '':
                continue
        elif skip_block:
            continue
        # Remove individual POC watermark lines
        if re.search(r'no production deployment.*no real user data.*no external users', line, re.IGNORECASE):
            continue
        if re.search(r'upgrade.*--upgrade-to-production', line, re.IGNORECASE):
            continue
        if re.search(r'upgrade.*--to-production', line, re.IGNORECASE):
            continue
        filtered.append(line)
    content = '\n'.join(filtered)

# Update POC watermarks for sponsored POC upgrade
if poc_to_sponsored:
    content = re.sub(r'Private POC', 'Sponsored POC', content)
    content = re.sub(r'private_poc', 'sponsored_poc', content)
    content = re.sub(r'private poc', 'Sponsored POC', content, flags=re.IGNORECASE)

# (POC watermarks for private POC upgrade are added by the governance section
#  block below when deployment_changes is true; no template-text rewrite is
#  needed for personal -> private_poc since the source had no POC mention.)

# Update Deployment field if deployment changed
if deployment_changes:
    content = re.sub(
        r'(\*\*Deployment:\*\*\s*).*',
        r'\g<1>' + new_deployment.capitalize(),
        content
    )

# Add governance instructions if moving to organizational
if deployment_changes and new_deployment == "organizational":
    governance_section = """
### Organizational Governance
- This is an organizational deployment. All phase gates require formal approval from designated authorities.
- Pre-Phase 0 organizational pre-conditions must be tracked in APPROVAL_LOG.md.
- For organizational deployments, verify pre-Phase 0 pre-conditions are recorded before starting Phase 0.
- Phase gate approvals require: approver name, role, date, method, and evidence reference.
- The Approval Log is append-only — do not modify previous entries.
"""
    # Insert before "### When to Ask" if it exists, otherwise append
    if '### When to Ask' in content:
        content = content.replace('### When to Ask', governance_section + '\n### When to Ask')
    else:
        content += '\n' + governance_section

with open(claude_md_path, 'w') as f:
    f.write(content)
PYEOF

  print_ok "Updated CLAUDE.md"
fi

# ================================================================
# 5. Update PROJECT_INTAKE.md
# ================================================================
if [ -f "$INTAKE_MD" ]; then
  print_step "Updating PROJECT_INTAKE.md"

  python3 << 'PYEOF' - "$INTAKE_MD" "$TARGET_TRACK" "$TARGET_DEPLOYMENT" "$CURRENT_TRACK" "$CURRENT_DEPLOYMENT" "$POC_REMOVED" "$POC_TO_SPONSORED" "$DEPLOYMENT_CHANGES" "$POC_TO_PRIVATE"
import re, sys
from datetime import date

intake_path = sys.argv[1]
new_track = sys.argv[2]
new_deployment = sys.argv[3]
old_track = sys.argv[4]
old_deployment = sys.argv[5]
poc_removed = sys.argv[6] == "true"
poc_to_sponsored = sys.argv[7] == "true"
deployment_changes = sys.argv[8] == "true"
poc_to_private = sys.argv[9] == "true"

with open(intake_path) as f:
    content = f.read()

# Update project track field
# Match patterns like "| **Project track** | Light |" or "| **Project track** | light |"
content = re.sub(
    r'(\|\s*\*\*Project track\*\*\s*\|)\s*[^|]+\|',
    r'\1 ' + new_track.capitalize() + ' |',
    content
)

# Update deployment field
# Match "| **Is this a personal project or organizational deployment?** | Personal |"
if deployment_changes:
    content = re.sub(
        r'(\|\s*\*\*Is this a personal project or organizational deployment\?\*\*\s*\|)\s*[^|]+\|',
        r'\1 ' + new_deployment.capitalize() + ' |',
        content
    )

# Update governance mode if POC is removed
if poc_removed:
    content = re.sub(
        r'(\*\*Governance Mode:\*\*)\s*.*',
        r'\1 Production',
        content
    )
    # Remove POC constraint callout
    content = re.sub(
        r'>\s*\*\*If POC mode:\*\*.*\n',
        '',
        content
    )
elif poc_to_sponsored:
    content = re.sub(
        r'(\*\*Governance Mode:\*\*)\s*.*',
        r'\1 Sponsored POC',
        content
    )
elif poc_to_private:
    content = re.sub(
        r'(\*\*Governance Mode:\*\*)\s*.*',
        r'\1 Private POC',
        content
    )

# Add governance section placeholder if moving to organizational and section 8 doesn't exist
if deployment_changes and new_deployment == "organizational":
    if '## 8. Governance Pre-Flight' not in content:
        governance_placeholder = """
---

## 8. Governance Pre-Flight (Organizational Deployments Only)

_Added during upgrade from personal to organizational deployment on """ + str(date.today()) + """._

**Governance Mode:** """ + ("Production" if poc_removed else ("Sponsored POC" if poc_to_sponsored else ("Private POC" if poc_to_private else "Production"))) + """

### 8.1 Pre-Conditions

| Pre-Condition | Status | Details | Blocking? |
|---|---|---|---|
| **AI deployment path approved by IT Security** | Not Started | | Yes |
| **Insurance confirmation obtained** | Not Started | | Yes |
| **Liability entity designated** | Not Started | | Yes |
| **Project sponsor assigned** | Not Started | | Yes |
| **Backup maintainer designated** | Not Started | | Yes |
| **ITSM ticket filed / portfolio registered** | Not Started | | Yes |
| **Exit criteria defined** | Not Started | | Yes |
| **Orchestrator time allocation approved** | Not Started | | Yes |

### 8.2 Approval Authorities

| Gate | Approver Name | Approver Role |
|---|---|---|
| **Phase 0 -> Phase 1** (business justification) | | |
| **Phase 1 -> Phase 2** (architecture approval) | | |
| **Phase 3 -> Phase 4** (go-live approval) | | |

### 8.3 Escalation Chain

| Level | Contact |
|---|---|
| **Level 1** | |
| **Level 2** | |
| **Level 3 (final authority)** | |

### 8.4 Compliance Screening

| Question | Answer |
|---|---|
| SOX-regulated financial data? | No |
| Payment card data (PCI)? | No |
| Personal data across multiple states/countries? | No |
| EU users or EU subsidiaries? | No |
| OFAC-sanctioned jurisdictions? | No |
| Records retention requirements? | No |
| AI for end-user-facing features? | No |
| Penetration testing required? | No |

### 8.5 Exit Criteria

| Field | Value |
|---|---|
| **Success definition** | |
| **Conditional success** | |
| **Failure definition** | |
"""
        # Try to insert before section 9 or at the end
        if '## 9.' in content:
            content = content.replace('## 9.', governance_placeholder + '\n## 9.')
        elif '## 10.' in content:
            content = content.replace('## 10.', governance_placeholder + '\n## 10.')
        else:
            content += governance_placeholder

# Add upgrade audit trail at the bottom
today = str(date.today())
changes = []
if old_track != new_track:
    changes.append(f"track {old_track} -> {new_track}")
if old_deployment != new_deployment:
    changes.append(f"deployment {old_deployment} -> {new_deployment}")
if poc_removed:
    changes.append("POC mode removed (production)")
if poc_to_sponsored:
    changes.append("upgraded to sponsored POC")

if changes:
    audit_line = f"\n> **Upgrade ({today}):** {', '.join(changes)}. Applied by `scripts/upgrade-project.sh`.\n"
    # Insert after the Document Control section or at the top
    if '## Purpose' in content:
        content = content.replace('## Purpose', audit_line + '\n## Purpose')
    else:
        content = audit_line + content

with open(intake_path, 'w') as f:
    f.write(content)
PYEOF

  print_ok "Updated PROJECT_INTAKE.md"
fi

# ================================================================
# 6. Update APPROVAL_LOG.md
# ================================================================
if [ "$DEPLOYMENT_CHANGES" = true ] && [ "$TARGET_DEPLOYMENT" = "organizational" ]; then
  print_step "Updating APPROVAL_LOG.md for organizational governance"

  if [ -f "$APPROVAL_LOG" ]; then
    # Check if it's currently a personal-format log
    if grep -q 'deployment: personal' "$APPROVAL_LOG" 2>/dev/null; then
      # Back up the personal log
      cp "$APPROVAL_LOG" "${APPROVAL_LOG}.personal-backup"
      print_info "Personal approval log backed up to APPROVAL_LOG.md.personal-backup"

      python3 << 'PYEOF' - "$APPROVAL_LOG" "$PROJECT_NAME"
import re, sys
from datetime import date

log_path = sys.argv[1]
project_name = sys.argv[2]
today = str(date.today())

with open(log_path) as f:
    old_content = f.read()

# Extract any existing gate entries with dates from the personal log
existing_gates = {}
# Look for Phase X -> Phase Y sections with filled-in dates
for match in re.finditer(r'Phase (\d).*Phase (\d).*?\n.*?\*\*(?:Reviewer|Date)\*\*\s*\|\s*(.+?)(?:\s*\||\s*$)', old_content, re.MULTILINE):
    gate_key = f"phase_{match.group(1)}_to_{match.group(2)}"
    value = match.group(3).strip()
    if value and value != '|':
        existing_gates[gate_key] = value

new_content = f"""---
project: {project_name}
deployment: organizational
created: {today}
upgraded_from: personal
framework: Solo Orchestrator v1.0
---

# Approval Log — {project_name}

This document records all governance approvals for this project. Each entry captures who approved what, when, and what evidence supports the approval. This is the auditable governance trail required by the Solo Orchestrator Enterprise Governance Framework (SOI-003-GOV, Section V).

**Instructions:** Update this log at each phase gate transition. Every approval entry must include the approver's name, role, date, method of approval, and a reference to the evidence. Do not delete or modify previous entries — append only. Git history provides tamper evidence.

> **Note:** This project was upgraded from personal to organizational deployment on {today}. Previous personal approval history is preserved in APPROVAL_LOG.md.personal-backup and in git history.

---

## Pre-Phase 0: Organizational Pre-Conditions

These pre-conditions must be completed before Phase 0 begins. See Governance Framework Section V and Project Intake Section 8.

| # | Pre-Condition | Approver | Role | Date | Method | Reference | Notes |
|---|---|---|---|---|---|---|---|
| 1 | AI deployment path approved | | IT Security | | Email / Ticket / Document | | |
| 2 | Insurance coverage confirmed | | Insurance Broker | | Email / Ticket / Document | | |
| 3 | Liability entity designated | | Legal / CIO | | Email / Ticket / Document | | |
| 4 | Project sponsor assigned | | Executive Sponsor | | Email / Ticket / Document | | |
| 5 | Backup maintainer designated | | Technical Lead | | Email / Ticket / Document | | |
| 6 | ITSM project registered | | ITSM / PMO | | Email / Ticket / Document | | |

---

## Phase Gate: Phase 0 → Phase 1

**Gate requirement:** Project Sponsor approves business justification and compliance screening.
**Evidence required:** Signed-off Phase 0 artifacts + compliance screening matrix.
**Reference:** Governance Framework Section V; Builder's Guide Phase 0.

| Field | Value |
|---|---|
| **Gate** | Phase 0 → Phase 1 |
| **Approver** | |
| **Role** | Project Sponsor |
| **Date** | |
| **Method** | Email / Ticket / Document |
| **Reference** | |
| **Artifacts reviewed** | PRODUCT_MANIFESTO.md, Compliance Screening Matrix (Intake Section 8.4) |
| **Decision** | Approved / Approved with conditions / Rejected |
| **Conditions (if any)** | |
| **Notes** | |

---

## Phase Gate: Phase 1 → Phase 2

**Gate requirement:** Senior Technical Authority approves architecture selection and security posture.
**Evidence required:** Written approval of Project Bible.
**Reference:** Governance Framework Section V; Builder's Guide Phase 1.

| Field | Value |
|---|---|
| **Gate** | Phase 1 → Phase 2 |
| **Approver** | |
| **Role** | Senior Technical Authority |
| **Date** | |
| **Method** | Email / Ticket / Document |
| **Reference** | |
| **Artifacts reviewed** | PROJECT_BIBLE.md, Architecture Decision Records, Threat Model |
| **Decision** | Approved / Approved with conditions / Rejected |
| **Conditions (if any)** | |
| **Notes** | |

---

## Phase Gate: Phase 3 → Phase 4

**Gate requirement:** Application Owner and IT Security approve go-live readiness.
**Evidence required:** Security scan results, penetration test report (if required), go-live checklist.
**Reference:** Governance Framework Section V; Builder's Guide Phase 3 and Phase 4.

### Application Owner Approval

| Field | Value |
|---|---|
| **Gate** | Phase 3 → Phase 4 (Application Owner) |
| **Approver** | |
| **Role** | Application Owner |
| **Date** | |
| **Method** | Email / Ticket / Document |
| **Reference** | |
| **Artifacts reviewed** | Phase 3 test results (docs/test-results/), go-live checklist |
| **Decision** | Approved / Approved with conditions / Rejected |
| **Conditions (if any)** | |
| **Notes** | |

### IT Security Approval

| Field | Value |
|---|---|
| **Gate** | Phase 3 → Phase 4 (IT Security) |
| **Approver** | |
| **Role** | IT Security |
| **Date** | |
| **Method** | Email / Ticket / Document |
| **Reference** | |
| **Artifacts reviewed** | SAST/DAST results, dependency scan, SBOM, penetration test (if applicable) |
| **Decision** | Approved / Approved with conditions / Rejected |
| **Conditions (if any)** | |
| **Notes** | |

---

## Retroactive Phase 1 → Phase 2 STA Approval

**Required because:** This project was upgraded from personal to organizational on {today}. Per docs/builders-guide.md § Phase 1 (line 807) and Governance Framework Section V, the Senior Technical Authority must retroactively review and approve the existing Project Bible before further phase gate work proceeds. scripts/check-phase-gate.sh emits a non-blocking WARN until the Approver + Date below are filled in.

| Field | Value |
|---|---|
| **Gate** | Retroactive Phase 1 → Phase 2 (STA) |
| **Approver** | |
| **Role** | Senior Technical Authority |
| **Date** | |
| **Method** | Email / Ticket / Document |
| **Reference** | docs/builders-guide.md § Phase 1 (line 807) |
| **Artifacts reviewed** | PROJECT_BIBLE.md (as-of upgrade), Architecture Decision Records, Threat Model |
| **Decision** | Approved / Approved with conditions / Rejected |
| **Conditions (if any)** | |
| **Notes** | |

---

## Approval History

_Append additional approvals here for post-launch changes, maintenance reviews, or re-approvals._

| Date | Gate / Event | Approver | Role | Decision | Reference |
|---|---|---|---|---|---|
| {today} | Deployment upgrade (personal → organizational) | Orchestrator | — | Applied | scripts/upgrade-project.sh |
"""

with open(log_path, 'w') as f:
    f.write(new_content)
PYEOF

      print_ok "Restructured APPROVAL_LOG.md for organizational governance"
    else
      print_info "APPROVAL_LOG.md already has organizational format — no restructure needed"
    fi
  else
    # No existing APPROVAL_LOG.md — generate one
    print_info "No APPROVAL_LOG.md found — generating organizational format"

    python3 << 'PYEOF' - "$APPROVAL_LOG" "$PROJECT_NAME"
import sys
from datetime import date

log_path = sys.argv[1]
project_name = sys.argv[2]
today = str(date.today())

content = f"""---
project: {project_name}
deployment: organizational
created: {today}
framework: Solo Orchestrator v1.0
---

# Approval Log — {project_name}

This document records all governance approvals for this project. Each entry captures who approved what, when, and what evidence supports the approval. This is the auditable governance trail required by the Solo Orchestrator Enterprise Governance Framework (SOI-003-GOV, Section V).

**Instructions:** Update this log at each phase gate transition. Every approval entry must include the approver's name, role, date, method of approval, and a reference to the evidence. Do not delete or modify previous entries — append only. Git history provides tamper evidence.

---

## Pre-Phase 0: Organizational Pre-Conditions

These pre-conditions must be completed before Phase 0 begins. See Governance Framework Section V and Project Intake Section 8.

| # | Pre-Condition | Approver | Role | Date | Method | Reference | Notes |
|---|---|---|---|---|---|---|---|
| 1 | AI deployment path approved | | IT Security | | Email / Ticket / Document | | |
| 2 | Insurance coverage confirmed | | Insurance Broker | | Email / Ticket / Document | | |
| 3 | Liability entity designated | | Legal / CIO | | Email / Ticket / Document | | |
| 4 | Project sponsor assigned | | Executive Sponsor | | Email / Ticket / Document | | |
| 5 | Backup maintainer designated | | Technical Lead | | Email / Ticket / Document | | |
| 6 | ITSM project registered | | ITSM / PMO | | Email / Ticket / Document | | |

---

## Phase Gate: Phase 0 → Phase 1

**Gate requirement:** Project Sponsor approves business justification and compliance screening.
**Evidence required:** Signed-off Phase 0 artifacts + compliance screening matrix.
**Reference:** Governance Framework Section V; Builder's Guide Phase 0.

| Field | Value |
|---|---|
| **Gate** | Phase 0 → Phase 1 |
| **Approver** | |
| **Role** | Project Sponsor |
| **Date** | |
| **Method** | Email / Ticket / Document |
| **Reference** | |
| **Artifacts reviewed** | PRODUCT_MANIFESTO.md, Compliance Screening Matrix (Intake Section 8.4) |
| **Decision** | Approved / Approved with conditions / Rejected |
| **Conditions (if any)** | |
| **Notes** | |

---

## Phase Gate: Phase 1 → Phase 2

**Gate requirement:** Senior Technical Authority approves architecture selection and security posture.
**Evidence required:** Written approval of Project Bible.
**Reference:** Governance Framework Section V; Builder's Guide Phase 1.

| Field | Value |
|---|---|
| **Gate** | Phase 1 → Phase 2 |
| **Approver** | |
| **Role** | Senior Technical Authority |
| **Date** | |
| **Method** | Email / Ticket / Document |
| **Reference** | |
| **Artifacts reviewed** | PROJECT_BIBLE.md, Architecture Decision Records, Threat Model |
| **Decision** | Approved / Approved with conditions / Rejected |
| **Conditions (if any)** | |
| **Notes** | |

---

## Phase Gate: Phase 3 → Phase 4

**Gate requirement:** Application Owner and IT Security approve go-live readiness.
**Evidence required:** Security scan results, penetration test report (if required), go-live checklist.
**Reference:** Governance Framework Section V; Builder's Guide Phase 3 and Phase 4.

### Application Owner Approval

| Field | Value |
|---|---|
| **Gate** | Phase 3 → Phase 4 (Application Owner) |
| **Approver** | |
| **Role** | Application Owner |
| **Date** | |
| **Method** | Email / Ticket / Document |
| **Reference** | |
| **Artifacts reviewed** | Phase 3 test results (docs/test-results/), go-live checklist |
| **Decision** | Approved / Approved with conditions / Rejected |
| **Conditions (if any)** | |
| **Notes** | |

### IT Security Approval

| Field | Value |
|---|---|
| **Gate** | Phase 3 → Phase 4 (IT Security) |
| **Approver** | |
| **Role** | IT Security |
| **Date** | |
| **Method** | Email / Ticket / Document |
| **Reference** | |
| **Artifacts reviewed** | SAST/DAST results, dependency scan, SBOM, penetration test (if applicable) |
| **Decision** | Approved / Approved with conditions / Rejected |
| **Conditions (if any)** | |
| **Notes** | |

---

## Approval History

_Append additional approvals here for post-launch changes, maintenance reviews, or re-approvals._

| Date | Gate / Event | Approver | Role | Decision | Reference |
|---|---|---|---|---|---|
| | | | | | |
"""

with open(log_path, 'w') as f:
    f.write(content)
PYEOF

    print_ok "Generated organizational APPROVAL_LOG.md"
  fi
fi

# ================================================================
# 6b. Append upgrade audit entry when no deployment change but POC/track changed
# ================================================================
if [ "$DEPLOYMENT_CHANGES" = false ] && { [ "$POC_REMOVED" = true ] || [ "$POC_TO_SPONSORED" = true ] || [ "$POC_TO_PRIVATE" = true ] || [ "$TRACK_CHANGES" = true ]; }; then
  if [ -f "$APPROVAL_LOG" ]; then
    print_step "Appending upgrade audit entry to APPROVAL_LOG.md"

    python3 << 'PYEOF' - "$APPROVAL_LOG" "$POC_REMOVED" "$POC_TO_SPONSORED" "$POC_TO_PRIVATE" "$TRACK_CHANGES" "$CURRENT_TRACK" "$TARGET_TRACK"
import sys
from datetime import date

log_path = sys.argv[1]
poc_removed = sys.argv[2] == "true"
poc_to_sponsored = sys.argv[3] == "true"
poc_to_private = sys.argv[4] == "true"
track_changes = sys.argv[5] == "true"
old_track = sys.argv[6]
new_track = sys.argv[7]
today = str(date.today())

with open(log_path) as f:
    content = f.read()

changes = []
if poc_removed:
    changes.append("POC mode removed (production-ready)")
if poc_to_sponsored:
    changes.append("upgraded from Private POC to Sponsored POC")
if poc_to_private:
    # Audit code-upgrade-project-7 (S3 sweep): the --to-private-poc path
    # was silently dropped from the audit-entry block, so the markdown
    # audit trail lost coverage of that transition.
    changes.append("transitioned to Private POC")
if track_changes:
    changes.append(f"track upgraded from {old_track} to {new_track}")

audit_entry = f"\n| {today} | Upgrade | scripts/upgrade-project.sh | System | Applied | {', '.join(changes)} |\n"

# Append to Approval History table if it exists
if "## Approval History" in content:
    # Insert before the last empty row in the table
    content = content.rstrip()
    content += audit_entry
else:
    content += f"\n---\n\n## Upgrade Log\n\n| Date | Event | Tool | Actor | Status | Details |\n|---|---|---|---|---|---|\n{audit_entry}"

with open(log_path, 'w') as f:
    f.write(content)
PYEOF

    print_ok "Appended upgrade audit entry to APPROVAL_LOG.md"
  fi
fi

# ================================================================
# 6c. Refresh PRODUCT_MANIFESTO.md appendices on track upgrade
# ================================================================
# Audit code-upgrade-project-6 (S3 sweep): when a project upgrades from
# light track to standard/full, Appendix A (Revenue Model & Unit
# Economics) and Appendix C (Trademark & Legal Pre-Check) may carry
# "SKIPPED — internal tool, …" markers populated during Phase 0 under
# the light-track exemption (see docs/builders-guide.md §0.5 / §0.7).
# Those appendices are required for Standard+, so the upgrade must
# flag them as PENDING rather than leave the misleading SKIPPED text
# in place. Rewrite is idempotent: matches the literal "SKIPPED —"
# Phase-0 marker only, leaves anything else alone, and the second run
# finds nothing to rewrite.
PRODUCT_MANIFESTO="$PROJECT_ROOT/PRODUCT_MANIFESTO.md"
if [ "$TRACK_CHANGES" = true ] && [ "$TARGET_RANK" -gt "$CURRENT_RANK" ] && [ -f "$PRODUCT_MANIFESTO" ]; then
  print_step "Refreshing PRODUCT_MANIFESTO.md Appendix A/C markers for track upgrade"

  python3 << 'PYEOF' - "$PRODUCT_MANIFESTO" "$CURRENT_TRACK" "$TARGET_TRACK"
import re, sys
from datetime import date

manifesto_path = sys.argv[1]
old_track = sys.argv[2]
new_track = sys.argv[3]
today = str(date.today())

with open(manifesto_path) as f:
    content = f.read()

# Match the Phase-0 light-track SKIPPED marker exactly. The Builder's
# Guide documents two canonical forms ("SKIPPED — internal tool, no
# revenue model required" / "SKIPPED — internal tool, no trademark
# check required"), but operators sometimes append free-form rationale.
# Anchor on "SKIPPED —" (em dash, U+2014) plus optional ASCII "--"
# fallback so we catch both typographic conventions.
pattern = re.compile(r'SKIPPED\s*(?:—|--)\s*[^\n]*')
replacement = f"PENDING — required by track upgrade {old_track} → {new_track} on {today}"

new_content, n = pattern.subn(replacement, content)
if n > 0:
    with open(manifesto_path, 'w') as f:
        f.write(new_content)
    print(f"  Rewrote {n} SKIPPED marker(s) → PENDING (track upgrade)")
else:
    print("  No SKIPPED markers found — nothing to rewrite.")
PYEOF

  print_ok "PRODUCT_MANIFESTO.md appendix markers refreshed (if any)"
fi

# ================================================================
# 7. Call resolve-tools.sh (if available and state is sufficient)
# ================================================================
RESOLVER="$ORCHESTRATOR_ROOT/scripts/resolve-tools.sh"
MATRIX_DIR="$ORCHESTRATOR_ROOT/templates/tool-matrix"

# BL-069: install every auto_install tool from the resolver output,
# iterating each tool's structured install_cmds stages (fail-fast per
# stage) via run_install_stages. Falls back to the legacy singular
# install_cmd only when the array is absent (legacy-string matrix
# entries behave unchanged). No 2>/dev/null: per-stage install failures
# must surface so the operator can act on the exact failing stage.
#
# Factored out of the interactive track-upgrade path (verifier
# follow-up) so the stage iteration is directly unit-testable — the
# `[ -t 0 ]` + prompt_yes_no gates around the call site made this loop
# unreachable from the non-interactive test suite.
#   $1 = resolver JSON output   $2 = count of .auto_install entries
upgrade_auto_install_from_resolver() {
  local resolver_output="$1"
  local auto_count="$2"
  # `## BL-316:` a matrix row may name "${SOLO_SCRIPTS_DIR:-scripts}/install-gitleaks.sh";
  # resolve it beside the resolver this run used, not against the caller's cwd.
  export SOLO_SCRIPTS_DIR="${SOLO_SCRIPTS_DIR:-$ORCHESTRATOR_ROOT/scripts}"   # BL-316-SCRIPTS-DIR
  local _ui=0
  while [ "$_ui" -lt "$auto_count" ]; do
    local _tool_name _stages_json _st
    _tool_name=$(echo "$resolver_output" | jq -r --argjson i "$_ui" '.auto_install[$i].name // "tool"')
    _stages_json=$(echo "$resolver_output" | jq -c --argjson i "$_ui" '
      .auto_install[$i] as $t
      | (if ($t.install_cmds | type) == "array" and ($t.install_cmds | length) > 0
         then $t.install_cmds else [$t.install_cmd] end)
      | map(select(. != null and . != ""))
    ')
    local _stages=()
    while IFS= read -r _st; do
      [ -n "$_st" ] && _stages+=("$_st")
    done < <(echo "$_stages_json" | jq -r '.[]')
    if [ "${#_stages[@]}" -gt 0 ]; then
      print_info "Installing: $_tool_name"
      if run_install_stages "$_tool_name" "${_stages[@]}"; then
        print_ok "Installed successfully"
      else
        print_warn "Install failed — you may need to install manually"
      fi
    fi
    _ui=$((_ui + 1))
  done
}

if [ "$TRACK_CHANGES" = true ] && [ -f "$RESOLVER" ] && [ -d "$MATRIX_DIR" ] && \
   [ -n "$CURRENT_PLATFORM" ] && [ -n "$CURRENT_LANGUAGE" ]; then
  print_step "Resolving tools for upgraded track"

  RESOLVER_OUTPUT=""
  if RESOLVER_OUTPUT=$(bash "$RESOLVER" \
      --dev-os "$CURRENT_DEV_OS" \
      --platform "$CURRENT_PLATFORM" \
      --language "$CURRENT_LANGUAGE" \
      --track "$TARGET_TRACK" \
      --phase "$CURRENT_PHASE" \
      --matrix-dir "$MATRIX_DIR" \
      ${TOOL_PREFS:+--tool-prefs "$TOOL_PREFS"} 2>/dev/null); then

    # Show newly required tools
    AUTO_COUNT=$(echo "$RESOLVER_OUTPUT" | jq '.auto_install | length')
    MANUAL_COUNT=$(echo "$RESOLVER_OUTPUT" | jq '.manual_install | length')
    TOTAL_NEW=$((AUTO_COUNT + MANUAL_COUNT))

    if [ "$TOTAL_NEW" -gt 0 ]; then
      echo ""
      print_info "The $TARGET_TRACK track requires $TOTAL_NEW additional tool(s):"
      echo ""

      if [ "$AUTO_COUNT" -gt 0 ]; then
        echo -e "  ${BOLD}Auto-installable:${NC}"
        echo "$RESOLVER_OUTPUT" | jq -r '.auto_install[] | "    - \(.name) (\(.category // "general"))"'
      fi

      if [ "$MANUAL_COUNT" -gt 0 ]; then
        echo -e "  ${BOLD}Requires manual setup:${NC}"
        echo "$RESOLVER_OUTPUT" | jq -r '.manual_install[] | "    - \(.name): \(.instructions // "see documentation")"'
      fi

      echo ""

      if [ "$AUTO_COUNT" -gt 0 ] && [ -t 0 ]; then
        # Wave-3 raw-read sweep: prompt_yes_no centralizes the
        # !-t 0 / CI default-N policy. The outer `-t 0` guard
        # already gates this branch — prompt_yes_no's defense-in-
        # depth N return here is harmless (we don't enter the block).
        if prompt_yes_no "$(echo -e "  ${BOLD}Auto-install $AUTO_COUNT tool(s) now? [Y/n]${NC}")" "Y"; then
          # BL-069: delegate to the factored stage-iterating installer.
          # Factored out (verifier follow-up) so the per-stage iteration
          # is DIRECTLY testable — the interactive prompt_yes_no + `-t 0`
          # gates above made this loop unreachable from the test suite,
          # which hid a stage-drop regression.
          upgrade_auto_install_from_resolver "$RESOLVER_OUTPUT" "$AUTO_COUNT"
        else
          print_info "Skipped auto-install. You can install tools later."
        fi
      fi

      if [ "$MANUAL_COUNT" -gt 0 ]; then
        print_info "Remember to complete manual tool setup listed above."
      fi
    else
      print_ok "No additional tools required for the $TARGET_TRACK track"
    fi
  else
    print_warn "Tool resolver returned an error — skipping tool resolution."
    print_info "You can run tool resolution manually later."
  fi
else
  if [ "$TRACK_CHANGES" = true ]; then
    print_info "Tool resolver not available — skipping tool resolution."
    print_info "Run resolve-tools.sh manually to check for new track requirements."
  fi
fi

# ================================================================
# 8. Commit all changes
# ================================================================
echo ""
print_step "Committing changes"

# Build commit message
COMMIT_PARTS=()
if [ "$TRACK_CHANGES" = true ]; then
  COMMIT_PARTS+=("track $CURRENT_TRACK -> $TARGET_TRACK")
fi
if [ "$DEPLOYMENT_CHANGES" = true ]; then
  COMMIT_PARTS+=("deployment $CURRENT_DEPLOYMENT -> $TARGET_DEPLOYMENT")
fi
if [ "$POC_REMOVED" = true ]; then
  COMMIT_PARTS+=("POC -> production")
fi
if [ "$POC_TO_SPONSORED" = true ]; then
  COMMIT_PARTS+=("-> sponsored POC")
fi
# Audit code-upgrade-project-7 (S3 sweep): missing POC_TO_PRIVATE branch
# produced a misleading generic "chore(upgrade):" commit subject when
# --to-private-poc was the only change.
if [ "$POC_TO_PRIVATE" = true ]; then
  COMMIT_PARTS+=("-> private POC")
fi

COMMIT_SUMMARY=$(IFS=', '; echo "${COMMIT_PARTS[*]}")
COMMIT_MSG="chore(upgrade): ${COMMIT_SUMMARY}

Upgraded project configuration via scripts/upgrade-project.sh.
Changes: ${COMMIT_SUMMARY}."

# Stage all modified project files
cd "$PROJECT_ROOT"

FILES_TO_STAGE=()
[ -f ".claude/phase-state.json" ] && FILES_TO_STAGE+=(".claude/phase-state.json")
[ -f ".claude/tool-preferences.json" ] && FILES_TO_STAGE+=(".claude/tool-preferences.json")
[ -f ".claude/intake-progress.json" ] && FILES_TO_STAGE+=(".claude/intake-progress.json")
# BL-061: manifest.json is refreshed in section 2b alongside phase-state.json,
# so stage it here so the upgrade commit captures the refreshed tier snapshot.
[ -f ".claude/manifest.json" ] && FILES_TO_STAGE+=(".claude/manifest.json")
[ -f "CLAUDE.md" ] && FILES_TO_STAGE+=("CLAUDE.md")
[ -f "PROJECT_INTAKE.md" ] && FILES_TO_STAGE+=("PROJECT_INTAKE.md")
[ -f "APPROVAL_LOG.md" ] && FILES_TO_STAGE+=("APPROVAL_LOG.md")
# Audit code-upgrade-project-6 (S3 sweep): PRODUCT_MANIFESTO.md is
# rewritten by the Appendix A/C refresh block above when a track
# upgrade lifts a light-track project to standard/full. Stage it so
# the rewrite is committed alongside the other upgrade artifacts.
[ -f "PRODUCT_MANIFESTO.md" ] && FILES_TO_STAGE+=("PRODUCT_MANIFESTO.md")

if [ ${#FILES_TO_STAGE[@]} -gt 0 ]; then
  # Check if there are actual changes to commit
  if git diff --quiet "${FILES_TO_STAGE[@]}" 2>/dev/null && \
     git diff --cached --quiet "${FILES_TO_STAGE[@]}" 2>/dev/null; then
    print_info "No file changes detected — skipping commit."
    # Nothing to commit means the mutation block was a true no-op: clear
    # the trap so the post-commit steps below don't trip the rollback.
    trap - INT TERM ERR
    _upgrade_prune_snapshots
  else
    git add "${FILES_TO_STAGE[@]}" 2>/dev/null || true
    if git diff --cached --quiet 2>/dev/null; then
      print_info "No staged changes — skipping commit."
      trap - INT TERM ERR
      _upgrade_prune_snapshots
    else
      # Audit code-upgrade-project-5: pre-fix, a failing `git commit`
      # was demoted to a [WARN] and the script exited 0 with 6 mutated
      # files staged in the working tree and no audit trail. Rollback
      # makes the failure first-class: working tree is restored and
      # snapshot retained for forensics.
      if git commit -m "$COMMIT_MSG" 2>/dev/null; then
        print_ok "Changes committed"
        # Commit succeeded — disarm the trap before the post-commit
        # blocks (UAT template migration, helper refresh, validate.sh)
        # so their non-zero exit codes don't trip an unwanted rollback
        # of the freshly-committed work.
        trap - INT TERM ERR
        _upgrade_prune_snapshots
      else
        print_fail "Git commit failed — rolling back mutation block."
        print_info "Manual recovery: git commit -m 'chore(upgrade): ${COMMIT_SUMMARY}'"
        _upgrade_rollback
      fi
    fi
  fi
else
  print_info "No files to stage."
  trap - INT TERM ERR
  _upgrade_prune_snapshots
fi

# ================================================================
# Summary
# ================================================================
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║               Upgrade Complete                          ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${BOLD}Project:${NC}    $PROJECT_NAME"
echo -e "  ${BOLD}Track:${NC}      $TARGET_TRACK"
echo -e "  ${BOLD}Deployment:${NC} $TARGET_DEPLOYMENT"
if [ "$POC_REMOVED" = true ]; then
  echo -e "  ${BOLD}Mode:${NC}       Production"
elif [ "$POC_TO_SPONSORED" = true ]; then
  echo -e "  ${BOLD}Mode:${NC}       Sponsored POC"
fi
echo ""

if [ "$DEPLOYMENT_CHANGES" = true ] && [ "$TARGET_DEPLOYMENT" = "organizational" ]; then
  print_info "Next steps for organizational deployment:"
  echo "  1. Fill in the Pre-Phase 0 organizational pre-conditions in APPROVAL_LOG.md"
  echo "  2. Complete Section 8 of PROJECT_INTAKE.md (governance pre-flight)"
  echo "  3. Assign approval authorities for each phase gate"
  echo ""
fi

if [ "$TRACK_CHANGES" = true ]; then
  print_info "Track upgraded to $TARGET_TRACK. Review new requirements:"
  echo "  - Check docs/reference/builders-guide.md for $TARGET_TRACK track requirements"
  echo "  - Run scripts/resolve-tools.sh to verify all tools are installed"
  echo ""
fi

if [ "$POC_REMOVED" = true ]; then
  print_info "POC constraints removed. This project is now production-ready."
  echo "  - Review CLAUDE.md for any remaining POC references"
  echo "  - Review PROJECT_INTAKE.md Section 8 governance fields"
  echo ""
fi

# Run installation verification after upgrade
if [ -x "scripts/verify-install.sh" ]; then
  echo ""
  print_step "Running post-upgrade verification..."
  bash scripts/verify-install.sh || true
fi

# --- Host-aware migration (spec 2026-04-21) ---
# Projects created before the host-aware gate need the flat CI template layout
# migrated into per-host subfolders and the manifest backfilled with a host field.
# This runs idempotently — safe on already-migrated projects.

# --- UAT template migration (spec 2026-04-23-uat-template-quality-design.md) ---
# Re-copy updated UAT source templates and per-platform reference pair.
# Idempotent — safe to re-run.
if [ -d tests/uat/templates ] || [ -d tests/uat ]; then
  print_step "Migrating UAT templates and references"
  mkdir -p tests/uat/templates tests/uat/examples

  # Source templates
  if [ -f "$SCRIPT_DIR/../templates/uat/test-session-template.html" ]; then
    cp "$SCRIPT_DIR/../templates/uat/test-session-template.html" \
       tests/uat/templates/test-session-template.html
    cp "$SCRIPT_DIR/../templates/uat/test-session-template.md" \
       tests/uat/templates/test-session-template.md
    print_ok "UAT source templates refreshed"
  fi

  # Per-platform reference pair (read PLATFORM from intake-progress.json)
  uat_platform=""
  if [ -f .claude/intake-progress.json ]; then
    uat_platform=$(jq -r '.answers.platform // empty' .claude/intake-progress.json 2>/dev/null || true)
  fi

  if [ -n "$uat_platform" ] && [ "$uat_platform" != "other" ] && \
     [ -f "$SCRIPT_DIR/../templates/uat/references/${uat_platform}-pre-flight.html" ]; then
    cp "$SCRIPT_DIR/../templates/uat/references/${uat_platform}-pre-flight.html" \
       tests/uat/examples/pre-flight-reference.html
    cp "$SCRIPT_DIR/../templates/uat/references/${uat_platform}-scenario.json" \
       tests/uat/examples/scenario-reference.json
    print_ok "UAT reference pair copied for platform '$uat_platform'"
  elif [ "$uat_platform" = "other" ]; then
    print_info "Platform is 'other' — UAT reference is co-build protocol."
    print_info "See docs/reference/uat-authoring-guide.md § 5 next time you start a UAT session."
  else
    print_warn "UAT platform unknown (intake-progress.json missing or lacks 'platform' field). Skipping reference copy; see docs/reference/uat-authoring-guide.md."
  fi

  echo ""
  print_info "UAT quality guardrails now active. Next UAT session should:"
  print_info "  1. Read tests/uat/templates/test-session-template.html's embedded checklist"
  print_info "  2. Use tests/uat/examples/ as shape references (first-class platforms)"
  print_info "  3. Run scripts/lint-uat-scenarios.sh <populated-file> before saving"
  print_info "See docs/reference/uat-authoring-guide.md for details."
  echo ""
fi

# --- Framework-helper script refresh (UAT 2026-04-25 fix C1) ---
# init.sh's file-copy block enumerates each helper script explicitly. When new
# helpers ship in the framework (BL-009: lint-uat-scenarios.sh; BL-015:
# pending-approval.sh), existing projects can't pick them up by re-running
# init. This block syncs the post-BL-009/BL-015 helper set into the project's
# scripts/ directory. Idempotent: cp overwrites existing files identically.
#
# BL-046 (helpers.sh core/full split, 2026-06-30): existing projects have
# only scripts/lib/helpers.sh (the pre-split monolith). The refreshed
# short-lived scripts (check-versions.sh, check-updates.sh, etc.) source
# scripts/lib/helpers-core.sh directly. Without the two new sibling files
# they'd fall through to the inline fallback (which is functional but
# suboptimal) or, in a couple of scripts that hard-source without a
# fallback (check-maintenance.sh, check-phase-gate.sh, check-updates.sh,
# validate.sh, test-gate.sh, resume.sh, process-checklist.sh), they'd
# error out with "file not found." Ship the two new files before the
# script refresh below, so the refreshed callers find them on next run.
if [ -d scripts/lib ]; then
  # `## BL-398:` the list _bl398_pre_backup backed up before the commit; this
  # step only copies (it never archives a second time).
  for lib_file in $_BL398_HELPER_LIBS; do
    src="$SCRIPT_DIR/lib/$lib_file"
    dst="scripts/lib/$lib_file"
    if [ -f "$src" ]; then
      if [ "$src" -ef "$dst" ]; then
        : # no-op (same file)
      else
        cp "$src" "$dst"   # BL-398-COPY-NO-REARCHIVE
        print_ok "scripts/lib/$lib_file installed (BL-046 helpers.sh split)"
      fi
    fi
  done
fi

print_step "Refreshing framework helper scripts (BL-009, BL-015)"
# `## BL-320:` (review round 1, R-3) the bypass detector writes the other
# approval question; it moves with pending-approval.sh, or the project keeps
# raising a bypass question the Development Guardrails 4.4.0 cannot answer.
if [ -d scripts ]; then
  for helper in $_BL398_HELPERS; do   # BL-320-UP-DETECTOR
    if [ -f "$SCRIPT_DIR/$helper" ]; then
      mkdir -p "scripts/$(dirname "$helper")"
      # When invoked as `bash scripts/upgrade-project.sh` from the project root,
      # $SCRIPT_DIR resolves to scripts/ — the source and destination are the
      # same file. BSD cp returns non-zero on identical source/dest, which under
      # `set -euo pipefail` would abort the upgrade. Skip the no-op.
      if [ "$SCRIPT_DIR/$helper" -ef "scripts/$helper" ]; then
        print_info "scripts/$helper already at framework version (no-op)"
      else
        cp "$SCRIPT_DIR/$helper" "scripts/$helper"
        chmod +x "scripts/$helper"
        print_ok "scripts/$helper refreshed from framework"
      fi
    fi
  done
else
  print_warn "scripts/ directory not found in project root — skipping helper refresh"
fi

# BL-001: refresh CDF framework assets on the full-upgrade path. Placed here —
# after the BL-015 pending-approval sentinel guard and the atomic section-2b
# mutation — so a blocked or rolled-back upgrade never touches
# .claude/framework/ or the manifest frameworkVersion pin. (The --backfill-only
# path refreshes earlier, before its short-circuit.)
_refresh_cdf_assets_solo


# Run full project validation to surface new track requirements
if [ -x "scripts/validate.sh" ]; then
  echo ""
  print_step "Running post-upgrade validation..."
  if ! bash scripts/validate.sh; then
    echo ""
    print_warn "Post-upgrade validation found issues."
    print_info "Review the output above and address any errors before continuing."
    print_info "The upgrade itself completed successfully — validation checks new track requirements."
  fi
fi

print_ok "Upgrade complete."
