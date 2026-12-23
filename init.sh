#!/usr/bin/env bash
set -euo pipefail

# NOTE: This script requires bash. On Windows, run it inside WSL (Windows
# Subsystem for Linux) or Git Bash. Native PowerShell is not supported.

# Solo Orchestrator — Project Initialization Script
# https://github.com/kraulerson/solo-orchestrator
#
# Usage: ./init.sh [--dry-run] [--help]
# Creates a new Solo Orchestrator project with all framework documents,
# templates, and tooling configuration.
#
# Options:
#   --dry-run   Preview what will be installed and created without executing
#   --help, -h  Show usage information

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="1.0.0"
DRY_RUN=false
OS_TYPE="$(uname -s)"

# BL-016: non-interactive mode state
NON_INTERACTIVE=false
VALIDATE_ONLY=false
CONFIG_FILE=""
# Per-input flags (empty = not supplied; collect_inputs_non_interactive() applies defaults or errors)
ARG_PROJECT=""
ARG_DESCRIPTION=""
ARG_PLATFORM=""
ARG_TRACK=""
ARG_DEPLOYMENT=""
ARG_GOV_MODE=""
ARG_LANGUAGE=""
ARG_PROJECT_DIR=""
ARG_GIT_HOST=""
ARG_VISIBILITY=""
ARG_REMOTE_URL=""
ARG_BRANCH_PROTECTION_ATTESTED=false
# BL-032: proactive attestation for gitlab.com Free org-mode approvals
# API (Premium-only). When set, init.sh exports SOLO_APPROVALS_ATTESTED=1
# to host_configure_protection, which skips the approvals PUT and emits
# a WARN with the operator-actionable manual-setup hint. Post-success
# init.sh records the corresponding attestation in process-state.json
# with reason `gitlab_free_tier_approvals` (honored by check-gate.sh +
# check-phase-gate.sh, mirroring the `github_free_tier` reactive path).
ARG_APPROVALS_ATTESTED=false
ARG_ALLOW_EXISTING_DIR=false
ARG_NO_REMOTE_CREATION=false
# BL-084: tier-aware escape hatches for a FAILED initial push on the
# bring-your-own-host (--git-host other) path. These are honored ONLY for
# track=light (Personal / POC-Personal). For track=standard|full
# (POC-Sponsored / Production) a failed push is a NON-bypassable hard
# failure and these flags have no effect. Absent a flag, a light-tier push
# failure is still a real failure (default = no silent success).
#   --accept-local-only-risk : operator accepts keeping the project LOCAL
#                              (no remote) and the attendant data-loss risk.
#   --defer-remote-push      : operator will push manually later; the
#                              Phase 1→2 gate WILL block until the push is
#                              verified against the remote.
ARG_ACCEPT_LOCAL_ONLY_RISK=false
ARG_DEFER_REMOTE_PUSH=false
# BL-030: enforcement-level flags (non-interactive). Default empty so
# resolution defers to the choosability check after deployment+poc_mode.
ARG_ENFORCEMENT_LEVEL=""
ARG_CONFIRM_PITFALLS=false
# Resolved variables produced by either input path (consumed by downstream functions)
GOV_MODE=""
GIT_HOST=""
VISIBILITY=""
REMOTE_URL=""
BRANCH_PROTECTION_ATTESTED=false
APPROVALS_ATTESTED=false
ALLOW_EXISTING_DIR=false
NO_REMOTE_CREATION=false
# BL-084: resolved forms of the tier-aware push-failure escape hatches.
ACCEPT_LOCAL_ONLY_RISK=false
DEFER_REMOTE_PUSH=false
ENFORCEMENT_LEVEL=""
CONFIRM_PITFALLS=0
# `## BL-312:` TL;DR mode — OPT-IN. The interactive setup asks it ([y/N]); a
# non-interactive run reads `tldr_mode` from --config and is off without it.
# A non-interactive run with flags only (no --config) never reaches either, so
# this line alone is what keeps it off there.
# Always the JSON literal true or false: it is written with --argjson.
TLDR_MODE=false   # BL-312-INIT-DEFAULT

source "$SCRIPT_DIR/scripts/lib/helpers.sh"
# BL-099: shared git-hook body generators (fallback pre-commit + commit-msg TDD
# gate + language→test-pattern table). Sourced here so install_precommit_hook /
# install_tdd_commit_msg_hook and scripts/upgrade-project.sh --sync-framework
# emit byte-identical hooks from ONE source of truth.
source "$SCRIPT_DIR/scripts/lib/hook-templates.sh"
# BL-109-CURRENCY: currency-inventory (Layer 0) writer/reader helpers. Sourced
# here so the render sites (generate_claude_md / PROJECT_INTAKE / the A2 template
# copies) can stash render bases into $SOIF_CURRENCY_RENDERBASE_FILE, and
# prepare_initial_state_for_commit can stamp the whole `currency` block into
# .claude/manifest.json at birth. The lib transitively sources
# scaffold-shipped-set.sh (mechanical shipped-set parsers) if not already loaded.
source "$SCRIPT_DIR/scripts/lib/currency-manifest.sh"
# BL-109 S3 / BL-101: the parameterized A1 generator (CLAUDE.md + PROJECT_INTAKE
# renderers), factored out of init.sh's former inline renders so the Currency
# System's plan-time three-way merge re-renders the SAME way init.sh does at
# birth. init.sh calls it here for byte-identity; the sync/plan path sources it
# framework-side. (tests/test-currency-birth-stamp.sh + tests/test-plan-staging.sh
# pin the byte-identity.)
source "$SCRIPT_DIR/scripts/lib/render-project-docs.sh"
# `## BL-312:` TL;DR mode's shared pieces — the question, the [y/N] reader,
# the CLAUDE.md section and the Stop-hook registration the roster below uses.
source "$SCRIPT_DIR/scripts/lib/tldr-mode.sh"
# The session layer (permissions, hook roster, vendored skills) — shared with
# the adoption driver so both give a project the same one (§10-WP9c).
source "$SCRIPT_DIR/scripts/lib/claude-settings.sh"
# `## BL-320:` the Development Guardrails' minimum version, approval questions,
# hook registrations and the ask-first update of their shared clone.
source "$SCRIPT_DIR/scripts/lib/guardrails.sh"

# BL-199 (2026-07-29): the anchor a bare/relative --project-dir resolves
# against. It is the PARENT OF THE DIRECTORY CONTAINING init.sh — NOT the cwd.
#
#   /x/solo-orchestrator/init.sh --project-dir testproject   ->  /x/testproject/
#
# Karl's worked example invokes init.sh by full path, so the cwd is whatever
# the operator happened to be standing in; anchoring there would scatter
# projects unpredictably. Anchoring on SCRIPT_DIR/.. makes `--project-dir
# <name>` mean "beside the clone" no matter where it is invoked from, which is
# also what the interactive directory prompt has always defaulted to.
# Mutation-pinned by tests/test-bl199-quickstart-from-clone.sh::M1 — that test
# rewrites the _anchor_base line below and requires T2 to go red.
soif_sibling_anchor() {
  # BL-199-SIBLING-ANCHOR
  local _anchor_base="$SCRIPT_DIR/.."
  local _anchor
  _anchor="$(cd "$_anchor_base" 2>/dev/null && pwd -P)"
  [ -n "$_anchor" ] || _anchor="$SCRIPT_DIR"
  printf '%s' "$_anchor"
}

# ────────────────────────────────────────────────────────────────────
# BL-064: init-failure tracking (silent-success defect class)
# ────────────────────────────────────────────────────────────────────
# Adversarial certainty re-walk (re-walker-2, scenario
# `fresh-org-sponsored-poc-standard-web-ts`) surfaced that init.sh used
# to exit 0 with the "Setup Complete" banner even after emitting a
# [FAIL] line for branch protection (or push, or any other
# create_and_protect_remote step that returns non-zero). Operators who
# only check the exit code (or scan for the banner) miss the gap —
# same defect class as PR #105's intake-wizard.sh:2028 silent success.
#
# Contract (closes BL-064):
#   • create_and_protect_remote's failure paths (every print_fail
#     inside that function feeds `return 1`, which the outer caller
#     records via `record_init_failure`).
#   • `## BL-403:` (b): the Development Guardrails clone, their install
#     (non-zero exit, or no manifest), and the Solo hook roster's receipt,
#     each a record_init_failure call in create_project. NOT
#     verify-install.sh's exit: its manual issues include optional tools a
#     fresh machine lacks.
#   • print_init_failures_summary prints a "Setup INCOMPLETE" banner
#     with a re-listing of every tracked failure when INIT_FAILURES is
#     non-empty.
#   • main() ends with: if [ ${#INIT_FAILURES[@]} -gt 0 ]; then
#     print_init_failures_summary; return 2; fi.  The non-zero return
#     propagates as init.sh's exit status.
#
# Structural backstop: scripts/lint-fail-emit-exit-status.sh enforces
# that every print_fail in init.sh either terminates (exit/return 1
# inline or within 2 lines) or carries a `# lint-fail-emit-exit-status:
# allow <reason>` annotation justifying continuation. See its header
# for the regex + allowlist contract.
INIT_FAILURES=()
# `## BL-403:` set by the host-setup wrap only, so the summary prints the
# check-gate advice for that failure and not for a Guardrails or roster one.
INIT_HOST_FAILURE=false
record_init_failure() {
  INIT_FAILURES+=("$1")
}

# _bl403_guardrails_recipe CLONE PROFILE [clone] — `## BL-403:` (Karl, CH1):
# the remedy for a Guardrails clone or install failure, as lines to paste from
# the project folder. The Guardrails installer writes .claude/manifest.json
# with `>`, dropping every key Solo Orchestrator put there, so the first line
# saves the manifest as it stands (a copy an earlier attempt saved is kept, so a
# re-run cannot save an already-rewritten one) and the last merges it back
# underneath the installer's (its keys win where both have one). The saved copy
# is the working file, not the commit: a key written after the scaffold commit
# (`check-gate.sh --backfill-host`, say) survives. Drop the first and last lines
# when the installer merges instead (fix sent upstream). Paths are quoted. The
# installer line reads from /dev/null: given a terminal, the installer asks
# questions, and in a shell that feeds a pasted block to it line by line its
# `read` would swallow the merge line. A completed init commits the Guardrails
# files and removes .claude-backup/; the recipe cannot, so the remedy's closing
# sentence says so.
_bl403_guardrails_recipe() {
  local clone="$1" profile="$2" with_clone="${3:-}" nl='
'
  local r="Remedy, run these lines from the project folder:"
  r="$r$nl      [ -e \".claude/manifest.solo.json\" ] || cp \".claude/manifest.json\" \".claude/manifest.solo.json\""   # BL-403-RECIPE-SAVE
  if [ -n "$with_clone" ]; then
    r="$r$nl      git clone https://github.com/kraulerson/claude-dev-framework.git \"$clone\""
  fi
  r="$r$nl      bash \"$clone/scripts/init.sh\" --profile $profile </dev/null"   # BL-403-RECIPE-NO-TTY
  r="$r$nl      jq -s '.[0] + .[1]' \".claude/manifest.solo.json\" \".claude/manifest.json\" > \".claude/manifest.json.tmp\" && mv \".claude/manifest.json.tmp\" \".claude/manifest.json\" && rm \".claude/manifest.solo.json\""   # BL-403-RECIPE-MERGE
  r="$r$nl     The last line puts Solo Orchestrator's settings back, saved by the first: the Guardrails installer rewrites .claude/manifest.json and drops them (its own keys win where both have one)."
  r="$r$nl     Then commit the files those lines changed under .claude/ (git status lists them); .claude-backup/, which git ignores, can be deleted."   # BL-403-RECIPE-COMMIT
  printf '%s' "$r"
}

# BL-084: best-effort "who acknowledged this" identity for the recorded
# push-failure escape hatches. Prefers `git config user.name`/`user.email`,
# falls back to whoami@hostname. Mirrors check-phase-gate.sh::_cpg_gate_actor
# so the two audit surfaces read the same way.
_init_actor() {
  local name email host
  name=$(git config user.name 2>/dev/null || echo "")
  email=$(git config user.email 2>/dev/null || echo "")
  if [ -n "$name" ] && [ -n "$email" ]; then
    printf '%s <%s>' "$name" "$email"
  elif [ -n "$name" ]; then
    printf '%s' "$name"
  else
    host=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "localhost")
    printf '%s@%s' "$(whoami 2>/dev/null || echo unknown)" "$host"
  fi
}

# BL-084: record an EXPLICIT, operator-acknowledged escape from a FAILED
# initial push on the bring-your-own-host ('other') path. Only ever called
# for track=light (Personal / POC-Personal). Writes a structured record to
# .claude/process-state.json::phase2_init.remote.<key> so the choice is on
# the record — never a silent pass — and the Phase 1→2 gate can read it.
#   <key> ∈ { local_only_acknowledged, push_deferred_acknowledged }
# Atomic tmp-file + mv rename (same idiom as the branch-protection
# attestation write below; BL-071 atomic-finalize lineage). bash-3.2-safe.
_record_remote_ack() {
  local key="$1" reason="$2"
  local by today
  by="$(_init_actor)"
  today="$(date -u +%FT%TZ)"
  mkdir -p .claude
  if [ ! -f .claude/process-state.json ]; then
    echo '{"phase2_init":{"steps_completed":[],"attestations":{}}}' > .claude/process-state.json
  fi
  jq --arg k "$key" --arg reason "$reason" --arg date "$today" --arg by "$by" \
     '.phase2_init.remote = ((.phase2_init.remote // {}) + {($k): {risk_accepted: true, reason: $reason, date: $date, by: $by}})' \
     .claude/process-state.json > .claude/process-state.json.tmp \
     && mv .claude/process-state.json.tmp .claude/process-state.json
}

# BL-084 (verifier follow-up): custom-host push-failure escape-hatch
# eligibility keys on the ACTUAL project TIER — NOT on `track`. `track=light`
# can be set (non-interactively) on a POC-Sponsored or Production project
# (the interactive force-upgrade at init.sh:561-573 does NOT run in
# --non-interactive mode), so trusting `track` alone would let a
# sponsored/production project bypass a failed push with NO code uploaded —
# a silent-success hole exactly like the one BL-084 exists to prevent.
#
# Tier is derived from `deployment` + `poc_mode` as init.sh / intake-wizard
# write them. Valid combos: deployment=personal → poc_mode ∈ {"", private_poc};
# deployment=organizational → poc_mode ∈ {"", sponsored_poc} (sponsored_poc
# NEVER pairs with personal). So:
#   BYPASSABLE     (Personal / POC-Personal): deployment=personal
#                  AND poc_mode≠sponsored_poc.
#   NON-bypassable (POC-Sponsored / Production): deployment=organizational
#                  OR  poc_mode=sponsored_poc.
# scripts/check-phase-gate.sh's Phase 1→2 push gate computes the IDENTICAL
# predicate from phase-state.json::{deployment,poc_mode} so the two enforcement
# points cannot disagree (a gate can't be fooled by track=light either).
# Returns 0 (success) iff BYPASSABLE. Mutation-proof surface: `# BL-084-TIER-KEY`.
_bl084_tier_bypassable() {  # BL-084-TIER-KEY
  if [ "${DEPLOYMENT:-}" = "organizational" ] || [ "${POC_MODE:-}" = "sponsored_poc" ]; then
    return 1
  fi
  return 0
}

# Audit specs-plans-init-intake-noninteractive-2 (2026-06): the dynamic
# platform discovery used by the interactive flow at collect_inputs() and
# the case-statement used by the non-interactive validator had drifted
# apart. The interactive flow scanned docs/platform-modules + release
# pipelines and appended 'other'; the non-interactive flow hardcoded
# {desktop|mobile|web|mcp_server} and rejected 'other'. The helper below
# is the single source of truth — used by both flows and exported for
# any caller that wants to enumerate or validate platforms.
get_available_platforms() {
  # BL-051: process-local memoization. This helper globs
  # docs/platform-modules/*.md + templates/pipelines/release/github/*.yml
  # on every call; a single non-interactive validate invocation calls it
  # more than once (--platform validation at collect_inputs_non_interactive
  # + the required-arg error message). The platform set is fixed for the
  # lifetime of the process (on-disk layout doesn't change mid-run), so the
  # first call caches the result in a guard var + a plain string and later
  # calls return it verbatim — preserving exact output and ordering.
  # bash-3.2-safe: NO associative arrays (macOS ships bash 3.2 as /bin/bash),
  # mirroring the guard-var + delimited-string pattern in
  # scripts/lint-tests-registered.sh.
  if [ "${_GET_AVAILABLE_PLATFORMS_CACHED:-0}" = "1" ]; then
    echo "$_GET_AVAILABLE_PLATFORMS_CACHE"
    return 0
  fi
  local seen=""
  for f in "$SCRIPT_DIR/docs/platform-modules/"*.md; do
    [ -f "$f" ] || continue
    local pname
    pname=$(basename "$f" .md)
    if [[ ! " $seen " == *" $pname "* ]]; then
      seen="$seen $pname"
    fi
  done
  for f in "$SCRIPT_DIR/templates/pipelines/release/github/"*.yml; do
    [ -f "$f" ] || continue
    local pname
    pname=$(basename "$f" .yml)
    if [[ ! " $seen " == *" $pname "* ]]; then
      seen="$seen $pname"
    fi
  done
  # 'other' is always available as a fallback for platforms not in the
  # canonical set (matches the interactive flow).
  if [[ ! " $seen " == *" other "* ]]; then
    seen="$seen other"
  fi
  _GET_AVAILABLE_PLATFORMS_CACHE="$seen"
  _GET_AVAILABLE_PLATFORMS_CACHED=1
  echo "$seen"
}

# ================================================================
# PHASE 1: Prerequisites Check
# ================================================================
check_prerequisites() {
  print_step "Checking prerequisites..."
  local os_type="$OS_TYPE"
  local missing_required=()

  # In dry-run mode, skip all interactive install prompts — just report status
  local interactive=true
  [ "$DRY_RUN" = true ] && interactive=false

  # Minimum Node.js major version — keep in sync with templates/tool-matrix/common.json
  local NODE_MIN_MAJOR=18

  # --- Git (required) ---
  if command -v git &>/dev/null; then
    print_ok "Git $(git --version | awk '{print $3}')"
  else
    print_fail "Git not found"  # lint-fail-emit-exit-status: allow check_prerequisites accumulator pattern — missing tools are collected into missing_required[] and a single `exit 1` at the function tail (see line near print_fail "Missing required prerequisites" below) fires only when at least one required tool is absent; interactive install path may install the tool before that check, in which case the [FAIL] line is a status diagnostic only.
    local git_installed=false
    if [ "$interactive" = true ]; then
      if [ "$os_type" = "Darwin" ]; then
        if command -v brew &>/dev/null; then
          prompt_install "Git" "brew install git" && git_installed=true
        else
          echo "  Install with: xcode-select --install (includes Git)"
          echo "  Or install Homebrew first: https://brew.sh"
        fi
      elif [ "$os_type" = "Linux" ]; then
        if command -v apt &>/dev/null; then
          prompt_install "Git" "sudo apt install -y git" true && git_installed=true
        elif command -v dnf &>/dev/null; then
          prompt_install "Git" "sudo dnf install -y git" true && git_installed=true
        elif command -v pacman &>/dev/null; then
          prompt_install "Git" "sudo pacman -S --noconfirm git" true && git_installed=true
        else
          echo "  Install with your distribution's package manager (e.g., sudo apt install git)"
        fi
      fi
    fi
    if [ "$git_installed" = false ]; then
      missing_required+=("git")
    fi
  fi

  # --- Node.js (required for JS/TS, recommended for others) ---
  if command -v node &>/dev/null; then
    local node_version
    node_version=$(node --version | sed 's/v//')
    local node_major
    node_major=$(echo "$node_version" | cut -d. -f1)
    if [ "$node_major" -ge "$NODE_MIN_MAJOR" ]; then
      print_ok "Node.js $node_version"
    else
      print_warn "Node.js $node_version ($NODE_MIN_MAJOR+ recommended)"
    fi
  else
    print_warn "Node.js not found (used by Snyk, license-checker, and JS/TS projects)"
    if [ "$interactive" = true ]; then
      if [ "$os_type" = "Darwin" ] && command -v brew &>/dev/null; then
        prompt_install "Node.js LTS" "brew install node"
      elif [ "$os_type" = "Linux" ]; then
        if command -v apt &>/dev/null; then
          prompt_install "Node.js" "sudo apt install -y nodejs npm" true
        elif command -v dnf &>/dev/null; then
          prompt_install "Node.js" "sudo dnf install -y nodejs npm" true
        elif command -v pacman &>/dev/null; then
          prompt_install "Node.js" "sudo pacman -S --noconfirm nodejs npm" true
        else
          echo "  Install Node.js 18+: https://nodejs.org/"
        fi
      fi
    fi
  fi

  # --- jq (required by Development Guardrails) ---
  if command -v jq &>/dev/null; then
    print_ok "jq $(jq --version 2>/dev/null)"
  else
    # `## BL-403:` (Karl's ruling CJ1, 2026-12-22): jq is REQUIRED here as it is in the
    # non-interactive run, which refuses without it. Before this, a missing jq only warned,
    # and the hook roster (soif_register_hook_roster in create_project, behind `command -v jq`)
    # was then skipped in silence: a project with no Solo hooks that still said "Setup Complete".
    print_fail "jq not found (required by Solo Orchestrator's hook registration and by Development Guardrails for Claude Code)"  # lint-fail-emit-exit-status: allow check_prerequisites accumulator pattern — missing tools are collected into missing_required[] and a single `exit 1` at the function tail fires only when at least one required tool is absent; the interactive install path may install the tool before that check, in which case the [FAIL] line is a status diagnostic only.
    if [ "$interactive" = true ]; then
      if [ "$os_type" = "Darwin" ] && command -v brew &>/dev/null; then
        prompt_install "jq" "brew install jq"
      elif [ "$os_type" = "Linux" ]; then
        if command -v apt &>/dev/null; then
          prompt_install "jq" "sudo apt install -y jq" true
        elif command -v dnf &>/dev/null; then
          prompt_install "jq" "sudo dnf install -y jq" true
        elif command -v pacman &>/dev/null; then
          prompt_install "jq" "sudo pacman -S --noconfirm jq" true
        else
          echo "  Install manually: https://jqlang.github.io/jq/download/"
        fi
      fi
    fi
    command -v jq &>/dev/null || missing_required+=("jq")   # BL-403-JQ-REQUIRED
  fi

  # --- Docker (optional) ---
  if command -v docker &>/dev/null; then
    print_ok "Docker $(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',')"
    # Check if daemon is running; if Colima is installed, check that too
    if ! docker info &>/dev/null; then
      if command -v colima &>/dev/null; then
        print_info "Docker daemon not running. Starting Colima..."
        colima start 2>/dev/null && print_ok "Colima started" || print_warn "Failed to start Colima. Run: colima start"
      elif [ "$os_type" = "Darwin" ]; then
        print_info "Docker daemon not running. Starting Docker Desktop..."
        open -a Docker 2>/dev/null
        for _try in 1 2 3 4 5; do
          docker info &>/dev/null && break
          sleep 3
        done
        docker info &>/dev/null && print_ok "Docker daemon running" || print_warn "Docker Desktop is starting — it may take a moment"
      fi
    fi
  else
    print_warn "Docker not found (optional — needed for Qdrant semantic memory and OWASP ZAP DAST scanning)"
    if [ "$interactive" = true ]; then
      if [ "$os_type" = "Darwin" ] && command -v brew &>/dev/null; then
        echo ""
        echo -e "  ${BOLD}Docker options for macOS:${NC}"
        echo "    1. Colima — Lightweight, headless, runs as a background service. No license required."
        echo "    2. Docker Desktop — Full GUI app. Free for personal use and small businesses."
        echo ""
        local docker_choice
        docker_choice=$(prompt_choice "Install Docker via:" "Colima (recommended)" "Docker Desktop" "Skip")
        case "$docker_choice" in
          "Colima"*)
            if prompt_install "Colima + Docker CLI" "brew install colima docker docker-compose"; then
              print_info "Starting Colima..."
              colima start --cpu 2 --memory 4 2>&1 && print_ok "Colima running"
              # Enable auto-start on boot
              brew services start colima 2>/dev/null && print_ok "Colima set to auto-start on boot"
            fi
            ;;
          "Docker Desktop"*)
            if prompt_install "Docker Desktop" "brew install --cask docker"; then
              open -a Docker
              print_info "Waiting for Docker Desktop to start..."
              for _try in 1 2 3 4 5; do
                docker info &>/dev/null && break
                sleep 3
              done
            fi
            ;;
          "Skip"*)
            print_info "Skipping Docker installation"
            ;;
        esac
      elif [ "$os_type" = "Linux" ]; then
        if command -v apt &>/dev/null; then
          prompt_install "Docker" "sudo apt install -y docker.io && sudo systemctl enable docker && sudo systemctl start docker && sudo usermod -aG docker $USER" true
        elif command -v dnf &>/dev/null; then
          prompt_install "Docker" "sudo dnf install -y docker && sudo systemctl enable docker && sudo systemctl start docker && sudo usermod -aG docker $USER" true
        elif command -v pacman &>/dev/null; then
          prompt_install "Docker" "sudo pacman -S --noconfirm docker && sudo systemctl enable docker && sudo systemctl start docker && sudo usermod -aG docker $USER" true
        else
          echo "  Install manually: https://docs.docker.com/engine/install/"
        fi
        if command -v docker &>/dev/null; then
          print_info "You may need to log out and back in for the docker group to take effect."
        fi
      fi
    fi
  fi

  # --- GPG (optional) ---
  if command -v gpg &>/dev/null; then
    print_ok "GPG available (commit signing)"
  else
    print_warn "GPG not found (optional — used for commit signing)"
    if [ "$os_type" = "Darwin" ] && command -v brew &>/dev/null; then
      echo "  Install with: brew install gnupg"
    elif [ "$os_type" = "Linux" ]; then
      if command -v apt &>/dev/null; then
        echo "  Install with: sudo apt install -y gnupg"
      elif command -v dnf &>/dev/null; then
        echo "  Install with: sudo dnf install -y gnupg2"
      elif command -v pacman &>/dev/null; then
        echo "  Install with: sudo pacman -S --noconfirm gnupg"
      fi
    fi
  fi

  # --- Development Guardrails for Claude Code ---
  if [ -d "$HOME/.claude-dev-framework/.git" ] && [ -f "$HOME/.claude-dev-framework/scripts/init.sh" ]; then
    print_ok "Development Guardrails for Claude Code installed"
  else
    print_info "Development Guardrails for Claude Code will be installed during project creation"
  fi

  # --- Claude Code Superpowers plugin (required once the Guardrails are installed) ---
  # `## BL-318:` G4 review round 1 (R-5): the Development Guardrails' enforce-superpowers
  # hook (every profile) blocks every source-file edit until a Superpowers skill has run,
  # so "recommended" undersold it; the message says so and gives the one command.
  if [ -f "$HOME/.claude/settings.json" ] && command -v jq &>/dev/null; then
    local sp_installed
    sp_installed=$(jq -r '.enabledPlugins["superpowers@claude-plugins-official"] // false' "$HOME/.claude/settings.json" 2>/dev/null || echo "false")
    if [ "$sp_installed" = "true" ]; then
      print_ok "Superpowers plugin installed"
    else
      print_warn "Superpowers plugin not found — required: the Development Guardrails block every source-file edit until a Superpowers skill has run"
      echo "  Install: claude plugin install --scope user superpowers@claude-plugins-official"
      echo "  (If it says the marketplace is not found: claude plugin marketplace add anthropics/claude-plugins-official)"
    fi
  else
    print_info "Superpowers plugin: cannot check (no Claude settings or jq missing)"
  fi

  # --- Context7 MCP (recommended for up-to-date library docs) ---
  if is_context7_mcp_registered; then
    print_ok "Context7 MCP server configured"
  else
    print_warn "Context7 MCP not configured (recommended — up-to-date library documentation)"
    echo "  Register: claude mcp add context7 --scope user -- npx -y @upstash/context7-mcp@latest"
  fi

  # --- Qdrant MCP (recommended for persistent semantic memory) ---
  # BL-234, caller 1 of 4. Direction on "cannot tell": report it as UNDETERMINED,
  # never as [OK]. This surface only informs the operator, and the one thing it
  # must not do is claim a working memory it has not seen — that claim is what
  # sent four projects into a build with no prior context.
  if is_qdrant_mcp_registered; then
    print_ok "Qdrant MCP server configured and answering at $(qdrant_mcp_url)"
  elif [ "${QDRANT_MCP_STATE:-}" = "unreachable" ]; then
    print_warn "Qdrant MCP is registered but nothing answered at $(qdrant_mcp_url) — a stale registration, not a working memory. Setup will provision it."
  elif [ "${QDRANT_MCP_STATE:-}" = "unknown" ]; then
    print_warn "Qdrant MCP is registered but reachability could NOT be determined (no curl, no nc). Treating it as not-yet-provisioned rather than assuming it works."
  elif is_qdrant_container_running; then
    print_ok "Qdrant container already running"
    if ! command -v uvx &>/dev/null; then
      print_warn "uv/uvx not found — needed to run mcp-server-qdrant"
      echo "  Install uv: curl -LsSf https://astral.sh/uv/install.sh | sh"
    fi
  else
    print_info "Qdrant MCP not configured yet (will be set up during tool resolution)"
  fi

  if [ ${#missing_required[@]} -gt 0 ]; then
    echo ""
    print_fail "Missing required prerequisites: ${missing_required[*]}"
    echo "  Install them and re-run init.sh."
    exit 1
  fi

  echo ""
  print_ok "All required prerequisites met."
}

# ================================================================
# PHASE 2: Collect Project Information
# ================================================================
collect_project_info() {
  print_step "Project setup..."
  echo ""

  PROJECT_NAME=$(prompt_input "Project name (lowercase, no spaces)" "")
  PROJECT_NAME=$(echo "$PROJECT_NAME" | tr '[:upper:]' '[:lower:]' | tr ' ' '-')

  PROJECT_DESCRIPTION=$(prompt_input "One-sentence description" "")

  # Auto-discover available platforms from platform modules and release pipelines
  local available_platforms=()
  local seen_platforms=""
  # Scan platform modules
  for f in "$SCRIPT_DIR/docs/platform-modules/"*.md; do
    [ -f "$f" ] || continue
    local pname
    pname=$(basename "$f" .md)
    if [[ ! " $seen_platforms " == *" $pname "* ]]; then
      available_platforms+=("$pname")
      seen_platforms="$seen_platforms $pname"
    fi
  done
  # Scan release pipelines for platforms not already found (GitHub subfolder is
  # canonical — all hosts ship the same platform set per spec 2026-04-21).
  for f in "$SCRIPT_DIR/templates/pipelines/release/github/"*.yml; do
    [ -f "$f" ] || continue
    local pname
    pname=$(basename "$f" .yml)
    if [[ ! " $seen_platforms " == *" $pname "* ]]; then
      available_platforms+=("$pname")
      seen_platforms="$seen_platforms $pname"
    fi
  done
  # Always include "other" as a fallback
  available_platforms+=("other")

  PLATFORM=$(prompt_choice "Platform type:" "${available_platforms[@]}")
  PLATFORM="${PLATFORM#"${PLATFORM%%[![:space:]]*}"}"

  echo ""
  echo -e "  ${BOLD}Project Tracks:${NC}"
  echo "    Light    — Internal tools, prototypes, POCs. <10 users. Minimal governance."
  echo "    Standard — External users, moderate complexity. Market audit, user testing."
  echo "    Full     — Enterprise buyers, sensitive data. Pen testing, legal review mandatory."
  echo ""
  TRACK=$(prompt_choice "Project track:" "light" "standard" "full")
  TRACK="${TRACK#"${TRACK%%[![:space:]]*}"}"

  echo ""
  echo -e "  ${BOLD}Deployment Context:${NC}"
  echo "    Personal       — Your own projects. No organizational governance required."
  echo "    Organizational — Company/team projects. Governance pre-flight required."
  echo ""
  DEPLOYMENT=$(prompt_choice "Personal or organizational?" "personal" "organizational")

  # Warn on unusual combinations
  if [ "$TRACK" = "full" ] && [ "$DEPLOYMENT" = "personal" ]; then
    echo ""
    print_warn "Full track is designed for organizational projects with enterprise compliance."
    print_warn "For personal projects, Standard track provides external-user readiness without"
    print_warn "enterprise overhead (pen testing, legal review). You can upgrade later."
    local confirm_full
    read -rp "$(echo -e "  ${BOLD}Continue with Full track? [y/N]${NC}: ")" confirm_full # lint-raw-read-prompt: allow init.sh interactive-only wizard (NON_INTERACTIVE=true path bypasses collect_inputs_interactive entirely; see init.sh:3532)
    if [[ ! "$confirm_full" =~ ^[Yy] ]]; then
      TRACK=$(prompt_choice "Project track:" "light" "standard" "full")
      TRACK="${TRACK#"${TRACK%%[![:space:]]*}"}"
    fi
  fi

  # Audit code-init-sh-4 + tier-crosscheck-2 (2026-06): move the POC
  # prompt out from under the organizational guard. Per baseline §2.5,
  # Private POC is always personal and Sponsored POC is always
  # organizational, so each deployment offers a different two-option
  # dialog; both still produce a POC_MODE value (or "") for downstream
  # consumers.
  POC_MODE=""
  echo ""
  echo -e "  ${BOLD}Governance Mode:${NC}"
  echo "    Production Build — All governance approvals required before starting."
  if [ "$DEPLOYMENT" = "organizational" ]; then
    echo "    Sponsored POC    — Organization-approved pilot. Technical approvals now,"
    echo "                       non-technical (insurance, ITSM, etc.) deferred."
  else
    echo "    Private POC      — Personal exploration. All governance deferred."
  fi
  echo ""
  echo -e "  ${BOLD}POC constraints:${NC} No production deployment, no real user data, no external"
  echo "  users. All technical work is production-grade and carries forward unchanged."
  echo "  Phases 0-3 run identically. Phase 4 (production release) is blocked until upgrade."
  echo ""
  local gov_mode
  if [ "$DEPLOYMENT" = "organizational" ]; then
    gov_mode=$(prompt_choice "Governance mode:" \
      "Sponsored POC" \
      "Production Build")
    case "$gov_mode" in
      "Production"*) POC_MODE="" ;;
      "Sponsored"*)  POC_MODE="sponsored_poc" ;;
    esac
  else
    gov_mode=$(prompt_choice "Governance mode:" \
      "Private POC" \
      "Production Build")
    case "$gov_mode" in
      "Production"*) POC_MODE="" ;;
      "Private"*)    POC_MODE="private_poc" ;;
    esac
  fi

  # Validate track against governance mode
  # Private POC tolerates light track (it's exploratory by design).
  # Sponsored POC and Production Build require Standard or Full track.
  if [ "$TRACK" = "light" ] && [ "$POC_MODE" != "private_poc" ]; then
    echo ""
    if [ -z "$POC_MODE" ]; then
      print_warn "Production builds require Standard or Full track."
      print_warn "Light track skips market validation, user testing, and security hardening."
    else
      print_warn "Sponsored POC requires Standard or Full track."
      print_warn "A sponsor expects due diligence — Light track skips too many safeguards."
    fi
    echo ""
    TRACK=$(prompt_choice "Select a track:" "standard" "full")
    TRACK="${TRACK#"${TRACK%%[![:space:]]*}"}"
    print_ok "Track upgraded to $TRACK"
  fi

  if [ -n "$POC_MODE" ]; then
    echo ""
    print_warn "POC MODE: ${POC_MODE//_/ }"
    print_warn "Phase 4 (production release) is blocked until you upgrade."
    print_warn "Upgrade later: bash scripts/upgrade-project.sh --to-production"
  fi

  # Auto-discover available languages from CI pipeline templates.
  # Filter by platform: only show languages whose CI template lists the selected platform.
  # GitHub subfolder is canonical for discovery — all hosts ship the same language set
  # per spec 2026-04-21.
  local available_languages=()
  for f in "$SCRIPT_DIR/templates/pipelines/ci/github/"*.yml; do
    [ -f "$f" ] || continue
    local lname
    lname=$(basename "$f" .yml)
    [ "$lname" = "other" ] && continue  # add "other" last as fallback
    # Read platforms marker from first line (format: # solo-orchestrator: platforms=web,desktop,mobile)
    local marker
    marker=$(head -1 "$f")
    local platforms_csv=""
    case "$marker" in
      *"# solo-orchestrator: platforms="*)
        platforms_csv="${marker#*platforms=}"
        ;;
    esac
    # If no marker, include the language but warn (backwards compatibility)
    if [ -z "$platforms_csv" ]; then
      print_warn "$lname.yml has no platforms marker — it won't be filtered by platform."
      available_languages+=("$lname")
    else
      # Check if selected platform appears in the comma-separated list
      case ",$platforms_csv," in
        *",$PLATFORM,"*)
          available_languages+=("$lname")
          ;;
      esac
    fi
  done
  available_languages+=("other")

  LANGUAGE=$(prompt_choice "Primary language:" "${available_languages[@]}")
  LANGUAGE="${LANGUAGE#"${LANGUAGE%%[![:space:]]*}"}"

  # OS-language compatibility check — block impossible combinations
  while true; do
    local os_block_reason=""
    case "$OS_TYPE" in
      Linux)
        case "$LANGUAGE" in
          swift)
            os_block_reason="Swift/iOS development requires macOS — Xcode and Apple's build toolchain are not available on Linux."
            ;;
        esac
        ;;
    esac
    if [ -n "$os_block_reason" ]; then
      echo ""
      print_fail "Incompatible OS/language combination: $LANGUAGE on $OS_TYPE"  # lint-fail-emit-exit-status: allow interactive prompt_choice recovery — the while-true loop below re-prompts for a compatible language and re-validates; init proceeds normally once the operator picks a valid combination, so the [FAIL] line is a status diagnostic that does NOT survive past the recovery loop.
      print_warn "$os_block_reason"
      echo ""
      print_info "Valid languages for $PLATFORM on $OS_TYPE:"
      for lang in "${available_languages[@]}"; do
        case "$OS_TYPE" in
          Linux)
            [ "$lang" = "swift" ] && continue
            ;;
        esac
        echo "  - $lang"
      done
      echo ""
      LANGUAGE=$(prompt_choice "Select a different language:" "${available_languages[@]}")
      LANGUAGE="${LANGUAGE#"${LANGUAGE%%[![:space:]]*}"}"
    else
      break
    fi
  done

  if [ "$LANGUAGE" = "other" ]; then
    print_warn "The 'other' language template includes placeholder CI steps that intentionally"
    print_warn "fail the build. You will need to customize .github/workflows/ci.yml for your"
    print_warn "language's build, test, lint, and dependency audit tooling before your first push."
    echo ""
  fi

  # Note: For polyglot projects (e.g., TypeScript frontend + Python backend), select
  # the primary language here. You will need to add CI steps for secondary languages
  # manually in .github/workflows/ci.yml after project creation.

  # `## BL-312:` TL;DR mode — one plain question, and it defaults to NO: Enter,
  # anything but a yes, or end of input leaves it off. Switchable later with
  # scripts/reconfigure-project.sh --tldr-mode on|off.
  echo ""
  echo -e "  ${BOLD}How the agent replies to you:${NC}"
  echo "    TL;DR mode ends every reply with one plain-English summary: what happened, what it"
  echo "    means for you, next steps, what is waiting on you, your options with their pros and"
  echo "    cons, a recommendation with its reasoning, and what happens if you do nothing."
  # ONLY AT A TERMINAL, the guard prompt_input and prompt_yes_no use: piped
  # stdin is not a person, and reading it here would take the line meant for
  # the next prompt — measured: tests/test-bl180-interactive-enforcement.sh's
  # fed sequence lost its "Continue? Y" to this question, which read the Y as
  # yes and turned the mode on. Not a terminal → off, said on stderr.
  local tldr_answer=""
  if [ -t 0 ] && [ -z "${CI:-}" ] && [ -z "${SOIF_NONINTERACTIVE:-}" ]; then   # BL-312-INIT-TTY-ONLY
    read -rp "$(echo -e "  ${BOLD}${SOIF_TLDR_QUESTION} [y/N]${NC}: ")" tldr_answer || tldr_answer="" # lint-raw-read-prompt: allow init.sh interactive-only wizard, asked only at a terminal (NON_INTERACTIVE=true path bypasses collect_inputs_interactive entirely and reads tldr_mode from --config)
  else
    echo -e "${YELLOW}[WARN]${NC} Non-interactive context: the TL;DR mode question was not asked — TL;DR mode is off. Turn it on later: bash scripts/reconfigure-project.sh --tldr-mode on" >&2
  fi
  if soif_tldr_yes "$tldr_answer"; then TLDR_MODE=true; else TLDR_MODE=false; fi

  # Testing interval (default 2, configurable in Intake)
  TEST_INTERVAL=2

  # Determine project directory — default to parent of the solo-orchestrator repo
  local default_parent
  default_parent="$(cd "$SCRIPT_DIR/.." 2>/dev/null && pwd)"
  # Fall back to ~/projects if we can't resolve the parent
  [ -z "$default_parent" ] || [ "$default_parent" = "/" ] && default_parent="$HOME/projects"
  PROJECT_DIR=$(prompt_input "Project directory" "$default_parent/$PROJECT_NAME")
  # Strip surrounding quotes if user pasted a quoted path
  PROJECT_DIR="${PROJECT_DIR#\"}"
  PROJECT_DIR="${PROJECT_DIR%\"}"
  PROJECT_DIR="${PROJECT_DIR#\'}"
  PROJECT_DIR="${PROJECT_DIR%\'}"
  # BL-199: the DEFAULT above is already the sibling-of-the-clone path and is
  # absolute, so it passes through the resolver untouched. Running the TYPED
  # value through the same resolver is what makes a typed bare name ("my-app")
  # land beside the clone too, instead of wherever the operator's shell
  # happened to be. create_project() re-resolves and guards before mkdir.
  PROJECT_DIR="$(soif_resolve_target_dir "$PROJECT_DIR" "$(soif_sibling_anchor)")"

  echo ""
  print_info "Project: $PROJECT_NAME"
  print_info "Platform: $PLATFORM | Track: $TRACK | Language: $LANGUAGE"
  print_info "Directory: $PROJECT_DIR"
  print_info "TL;DR mode: $([ "$TLDR_MODE" = true ] && echo on || echo off)"
  echo ""

  read -rp "$(echo -e "${BOLD}Continue? [Y/n]${NC}: ")" confirm # lint-raw-read-prompt: allow init.sh interactive-only wizard (NON_INTERACTIVE=true path bypasses collect_inputs_interactive entirely; see init.sh:3532)
  if [[ "$confirm" =~ ^[Nn] ]]; then
    echo ""
    local choice
    choice=$(prompt_choice "What would you like to do?" \
      "Re-enter project info" \
      "Restart from beginning" \
      "Quit")
    case "$choice" in
      "Re-enter"*)
        collect_project_info
        return
        ;;
      "Restart"*)
        print_info "Restarting setup..."
        exec "$0"
        ;;
      "Quit")
        print_info "Setup cancelled."
        exit 0
        ;;
    esac
  fi
}

# ================================================================
# PHASE 3: Resolve and Install Tools (Matrix-Driven)
# ================================================================
resolve_and_install_tools() {
  print_step "Resolving tool installation plan..."
  # `## BL-316:` matrix install rows can name a framework script as
  # "${SOLO_SCRIPTS_DIR:-scripts}/…" (gitleaks on Linux). This runs before any
  # `cd`, so without it that path would resolve against the operator's shell.
  export SOLO_SCRIPTS_DIR="${SOLO_SCRIPTS_DIR:-$SCRIPT_DIR/scripts}"   # BL-316-SCRIPTS-DIR
  local os_type="$OS_TYPE"
  local dev_os
  case "$os_type" in
    Darwin) dev_os="darwin" ;;
    Linux)  dev_os="linux" ;;
    *)      dev_os="linux" ;;  # best-effort fallback
  esac

  # Run the resolver
  local resolver_output
  resolver_output=$("$SCRIPT_DIR/scripts/resolve-tools.sh" \
    --dev-os "$dev_os" \
    --platform "$PLATFORM" \
    --language "$LANGUAGE" \
    --track "$TRACK" \
    --phase 2 \
    --matrix-dir "$SCRIPT_DIR/templates/tool-matrix" 2>/dev/null) || {
    print_warn "Tool resolver failed. Falling back to basic tool checks."
    return 0
  }

  # Re-check items the resolver misclassifies. Build a separate
  # "configure_during_creation" list for things that exist but need per-project wiring.
  local configure_items="[]"

  if command -v jq &>/dev/null; then

    # Qdrant MCP: resolver always marks manual (auto_installable: false).
    # Reclassify based on actual state: registered → installed, container running → configure, docker available → auto.
    #
    # BL-234, caller 2 of 4 — THE DEFECT SITE. The chain below is unchanged and
    # was always right; its FIRST branch was reading a predicate that answered a
    # different question. `is_qdrant_mcp_registered` now means registered AND
    # reachable, so a stale global entry with no database falls through to the
    # docker arm and Qdrant is actually provisioned.
    #
    # Direction on "cannot tell": FALL THROOUGH, i.e. do NOT mark it installed.
    # "The probe could not run" must never read as "it is there" (`## BL-112:`),
    # and the fall-through is cheap: the docker arm starts an existing container
    # or creates one, both idempotent. The cost of the other direction is a
    # project that silently never gets a memory, which is what happened.
    #
    # The BEGIN/END fence is load-bearing: tests/test-bl234-currency-and-availability.sh
    # EXTRACTS this block and executes it, so the assertion lands on the shipped
    # chain rather than on a copy that can drift away from it.
    if echo "$resolver_output" | jq -e '.manual_install[] | select(.name == "Qdrant MCP")' >/dev/null 2>&1; then
      # BL-234-QDRANT-RECLASSIFY-BEGIN
      if is_qdrant_mcp_registered; then
        resolver_output=$(echo "$resolver_output" | jq '
          .already_installed += [{ name: "Qdrant MCP", version: "configured", category: "mcp_server" }] |
          .manual_install |= map(select(.name != "Qdrant MCP"))
        ')
      elif is_qdrant_container_running; then
        resolver_output=$(echo "$resolver_output" | jq '
          .already_installed += [{ name: "Qdrant", version: "container running", category: "mcp_server" }] |
          .manual_install |= map(select(.name != "Qdrant MCP"))
        ')
        configure_items=$(echo "$configure_items" | jq '. += ["Qdrant MCP registration + project collection"]')
      elif command -v docker &>/dev/null; then
        resolver_output=$(echo "$resolver_output" | jq '
          .auto_install += [{ name: "Qdrant MCP", category: "mcp_server", install_cmd: "echo auto" }] |
          .manual_install |= map(select(.name != "Qdrant MCP"))
        ')
      fi
      # BL-234-QDRANT-RECLASSIFY-END
    fi

    # Development Guardrails: resolver marks manual but init.sh handles it.
    if echo "$resolver_output" | jq -e '.manual_install[] | select(.name == "Development Guardrails for Claude Code")' >/dev/null 2>&1; then
      if [ -d "$HOME/.claude-dev-framework/.git" ] && [ -f "$HOME/.claude-dev-framework/scripts/init.sh" ]; then
        # Global clone exists — show as installed, hooks configured during creation
        resolver_output=$(echo "$resolver_output" | jq '
          .already_installed += [{ name: "Development Guardrails for Claude Code", version: "installed", category: "dev_framework" }] |
          .manual_install |= map(select(.name != "Development Guardrails for Claude Code"))
        ')
        configure_items=$(echo "$configure_items" | jq '. += ["Development Guardrails hooks + rules"]')
      else
        # Will be cloned — move to auto_install
        resolver_output=$(echo "$resolver_output" | jq '
          .auto_install += [{ name: "Development Guardrails for Claude Code", category: "dev_framework", install_cmd: "echo auto" }] |
          .manual_install |= map(select(.name != "Development Guardrails for Claude Code"))
        ')
        configure_items=$(echo "$configure_items" | jq '. += ["Development Guardrails hooks + rules"]')
      fi
    fi

  fi

  # Parse bucket counts
  local auto_count manual_count installed_count deferred_count configure_count
  auto_count=$(echo "$resolver_output" | jq '.auto_install | length')
  manual_count=$(echo "$resolver_output" | jq '.manual_install | length')
  installed_count=$(echo "$resolver_output" | jq '.already_installed | length')
  deferred_count=$(echo "$resolver_output" | jq '.deferred | length')
  configure_count=$(echo "$configure_items" | jq 'length')

  # Display the installation plan
  echo ""
  echo -e "${BOLD}┌──────────────────────────────────────────────────────────┐${NC}"
  echo -e "${BOLD}│  Tool Installation Plan ($os_type / $PLATFORM / $LANGUAGE)${NC}"
  echo -e "${BOLD}├──────────────────────────────────────────────────────────┤${NC}"

  # Already installed
  if [ "$installed_count" -gt 0 ]; then
    echo -e "${BOLD}│${NC}  ${GREEN}✓ Already installed${NC}"
    echo "$resolver_output" | jq -r '.already_installed[] | "    \(.name)\(if .version != "" then " " + .version else "" end)"' | while IFS= read -r line; do
      echo -e "${BOLD}│${NC}$line"
    done
    echo -e "${BOLD}│${NC}"
  fi

  # Will auto-install now
  if [ "$auto_count" -gt 0 ]; then
    echo -e "${BOLD}│${NC}  ${CYAN}⬇ Will install now${NC}"
    # `## BL-310:` row 2 — a row whose command runs sudo says so here, before the
    # question below; this plan prints no commands, and the Linux gitleaks
    # installer's sudo is not in its command anyway.
    echo "$resolver_output" | jq -r '.auto_install[] | "    \(.name) (\(.category))\t\(.install_cmd // "")"' | while IFS=$'\t' read -r line _cmd; do
      _note="$(soif_install_elevation_note "$_cmd")"
      echo -e "${BOLD}│${NC}$line${_note:+ — $_note}"   # BL-310-INIT-ELEVATION
    done
    echo -e "${BOLD}│${NC}"
  fi

  # Will configure during project creation
  if [ "$configure_count" -gt 0 ]; then
    echo -e "${BOLD}│${NC}  ${CYAN}🔧 Will configure during project creation${NC}"
    echo "$configure_items" | jq -r '.[] | "    \(.)"' | while IFS= read -r line; do
      echo -e "${BOLD}│${NC}$line"
    done
    echo -e "${BOLD}│${NC}"
  fi

  # Will auto-install at later phases
  if [ "$deferred_count" -gt 0 ]; then
    echo -e "${BOLD}│${NC}  ${BLUE}⏳ Will auto-install later (at phase transition)${NC}"
    echo "$resolver_output" | jq -r '.deferred[] | "    Phase \(.phase): \(.name)"' | while IFS= read -r line; do
      echo -e "${BOLD}│${NC}$line"
    done
    echo -e "${BOLD}│${NC}"
  fi

  # Requires manual setup (only truly manual items)
  if [ "$manual_count" -gt 0 ]; then
    echo -e "${BOLD}│${NC}  ${YELLOW}⚠ Requires manual setup${NC}"
    echo "$resolver_output" | jq -r '.manual_install[] | "    \(.name) — \(.instructions)"' | while IFS= read -r line; do
      echo -e "${BOLD}│${NC}$line"
    done
    echo -e "${BOLD}│${NC}"
  fi

  echo -e "${BOLD}└──────────────────────────────────────────────────────────┘${NC}"
  echo ""

  # Confirm — skip prompt when there is nothing to install.
  # BL-057: honor NON_INTERACTIVE + AUTO_INSTALL_TOOLS so the --non-interactive
  # contract is upheld (closed stdin + `set -euo pipefail` + bare `read -rp`
  # previously terminated the script silently with rc=1 the moment the resolved
  # plan included an auto_install or manual_install entry — surfaced as a
  # Step-5 dogfood DOGFOOD-001 on --platform mobile via Android Studio's
  # auto_install row).
  local response="Y"
  if [ "$auto_count" -gt 0 ] || [ "$manual_count" -gt 0 ]; then
    if [ "$NON_INTERACTIVE" = true ]; then
      response="${AUTO_INSTALL_TOOLS:-Y}"
    else
      read -rp "$(echo -e "${YELLOW}▶ ${BOLD}Proceed with this plan? [Y/n]${NC}: ")" response # lint-raw-read-prompt: allow init.sh interactive-only tool-install plan; NON_INTERACTIVE branch above honors AUTO_INSTALL_TOOLS env var
    fi
  fi
  if [[ "$response" =~ ^[Nn] ]]; then
    # BL-057: under NON_INTERACTIVE, the user has already expressed an
    # explicit decline via AUTO_INSTALL_TOOLS=N. Dropping into the
    # interactive prompt_choice sub-menu (which assumes a TTY) would hang
    # or surface a confusing EOF diagnostic. Skip the auto-install plan
    # and let init.sh proceed with whatever is already present — anything
    # truly required will be re-flagged at the phase-gate check.
    if [ "$NON_INTERACTIVE" = true ]; then
      print_info "AUTO_INSTALL_TOOLS=N — skipping tool auto-installation. Missing tools will be re-flagged at the next phase gate."
      auto_count=0
      return 0
    fi
    echo ""
    local config_choice
    config_choice=$(prompt_choice "What would you like to do?" \
      "Guided walkthrough (step through each category)" \
      "Edit .claude/tool-preferences.json manually" \
      "Re-enter project info" \
      "Restart from beginning" \
      "Quit")

    case "$config_choice" in
      "Re-enter"*)
        # Go back to project info, then re-run tool resolution
        collect_project_info
        resolve_and_install_tools
        return
        ;;
      "Restart"*)
        print_info "Restarting setup..."
        exec "$0"
        ;;
      "Quit")
        print_info "Setup cancelled."
        exit 0
        ;;
      "Guided walkthrough"*)
        run_tool_walkthrough "$resolver_output" "$dev_os"
        # Re-resolve after walkthrough
        resolver_output=$("$SCRIPT_DIR/scripts/resolve-tools.sh" \
          --dev-os "$dev_os" \
          --platform "$PLATFORM" \
          --language "$LANGUAGE" \
          --track "$TRACK" \
          --phase 2 \
          --matrix-dir "$SCRIPT_DIR/templates/tool-matrix" \
          --tool-prefs "$PROJECT_DIR/.claude/tool-preferences.json" 2>/dev/null) || true
        ;;
      "Edit"*)
        # Write defaults and let user edit
        write_tool_preferences "$resolver_output" "$dev_os" "$PROJECT_DIR"
        echo ""
        print_info "Default preferences written to: $PROJECT_DIR/.claude/tool-preferences.json"
        print_info "Edit the file, then press Enter to continue."
        read -rp "" # lint-raw-read-prompt: allow init.sh interactive-only "press Enter to continue" pause after manual tool-preferences edit; non-interactive path skips this whole branch (PROMPT_EDIT only used when -t 0 above)
        # Re-resolve after manual edit
        resolver_output=$("$SCRIPT_DIR/scripts/resolve-tools.sh" \
          --dev-os "$dev_os" \
          --platform "$PLATFORM" \
          --language "$LANGUAGE" \
          --track "$TRACK" \
          --phase 2 \
          --matrix-dir "$SCRIPT_DIR/templates/tool-matrix" \
          --tool-prefs "$PROJECT_DIR/.claude/tool-preferences.json" 2>/dev/null) || true
        ;;
      "Restart"*)
        echo ""
        print_info "Restarting setup..."
        exec "$0"
        ;;
      "Quit")
        echo ""
        print_info "Setup cancelled."
        exit 0
        ;;
    esac

    # Update counts after re-resolution
    auto_count=$(echo "$resolver_output" | jq '.auto_install | length')
    manual_count=$(echo "$resolver_output" | jq '.manual_install | length')
  fi

  # Execute auto-installs
  if [ "$auto_count" -gt 0 ]; then
    print_step "Installing tools..."
    for i in $(seq 0 $((auto_count - 1))); do
      local tool_name tool_cmd
      tool_name=$(echo "$resolver_output" | jq -r ".auto_install[$i].name")
      tool_cmd=$(echo "$resolver_output" | jq -r ".auto_install[$i].install_cmd")

      # Development Guardrails: skip — handled in create_project()
      if [[ "$tool_name" == Development\ Guardrails\ for\ Claude\ Code* ]]; then
        continue
      fi

      # Qdrant MCP: run the real Docker + MCP setup instead of the placeholder command
      if [[ "$tool_name" == Qdrant\ MCP* ]]; then
        print_info "Setting up Qdrant MCP..."
        local _qd_ok=false
        # Start container
        if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^qdrant$"; then
          print_ok "Qdrant container already running"
          _qd_ok=true
        elif docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q "^qdrant$"; then
          docker start qdrant >/dev/null 2>&1 && _qd_ok=true && print_ok "Existing Qdrant container started"
        else
          if docker run -d --name qdrant \
            -p 127.0.0.1:6333:6333 -p 127.0.0.1:6334:6334 \
            -v qdrant_storage:/qdrant/storage \
            --restart unless-stopped \
            qdrant/qdrant:latest >/dev/null 2>&1; then
            _qd_ok=true
            print_ok "Qdrant running at http://localhost:6333"
          else
            print_warn "Failed to start Qdrant container"
          fi
        fi
        # Register MCP
        if [ "$_qd_ok" = true ]; then
          if command -v uvx &>/dev/null; then
            if run_with_timeout 30 bash -c 'echo "y" | claude mcp add -s user qdrant -e QDRANT_URL=http://localhost:6333 -e COLLECTION_NAME=claude-memory -- uvx --python 3.13 mcp-server-qdrant >/dev/null 2>&1'; then
              print_ok "Qdrant MCP registered"
            else
              print_warn "Failed to register Qdrant MCP (timed out or errored). Register manually:"
              echo "    claude mcp add -s user qdrant -e QDRANT_URL=http://localhost:6333 -e COLLECTION_NAME=claude-memory -- uvx --python 3.13 mcp-server-qdrant"
            fi
          else
            print_warn "uv/uvx not found — needed for Qdrant MCP server"
            echo "  Install: curl -LsSf https://astral.sh/uv/install.sh | sh"
          fi
        fi
        continue
      fi

      print_info "Installing $tool_name..."
      # `## BL-316:` stderr is captured, not discarded: it is where an installer
      # says WHY it failed (install-gitleaks.sh's checksum refusal). stdout still
      # streams. The hint expands the one placeholder a matrix row may carry, so
      # it can be pasted from any directory.
      local _tool_err="" _tool_hint="$tool_cmd" _sd_tok='${SOLO_SCRIPTS_DIR:-scripts}'
      if { _tool_err="$(eval "$tool_cmd" 2>&1 1>&3 3>&-)"; } 3>&1; then   # BL-316-INSTALL-STDERR
        print_ok "$tool_name installed"
      else
        case "$_tool_hint" in
          *"$_sd_tok"*) _tool_hint="${_tool_hint%%"$_sd_tok"*}${SOLO_SCRIPTS_DIR:-scripts}${_tool_hint#*"$_sd_tok"}" ;;   # BL-316-INSTALL-HINT
        esac
        print_warn "Could not install $tool_name. Install manually: $_tool_hint"
        if [ -n "$_tool_err" ]; then printf '%s\n' "$_tool_err" | sed 's/^/    /'; fi
      fi
    done
  fi

  # Handle manual install items — offer to set up Qdrant if Docker is now available
  if [ "$manual_count" -gt 0 ]; then
    local qdrant_handled=false

    # If Qdrant is in the manual list and Docker is running, offer auto-setup
    if echo "$resolver_output" | jq -e '.manual_install[] | select(.name == "Qdrant MCP")' >/dev/null 2>&1; then
      if is_qdrant_container_running || (command -v docker &>/dev/null && run_with_timeout 5 docker info >/dev/null 2>&1); then
        echo ""
        print_info "Docker is available — setting up Qdrant MCP..."

        # Start Qdrant container if not already running
        local qdrant_running=false
        if is_qdrant_container_running; then
          qdrant_running=true
          print_ok "Qdrant container already running"
        elif docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q "^qdrant$"; then
          docker start qdrant 2>/dev/null && qdrant_running=true && print_ok "Existing Qdrant container started"
        else
          if docker run -d --name qdrant \
            -p 127.0.0.1:6333:6333 -p 127.0.0.1:6334:6334 \
            -v qdrant_storage:/qdrant/storage \
            --restart unless-stopped \
            qdrant/qdrant:latest >/dev/null 2>&1; then
            qdrant_running=true
            print_ok "Qdrant running at http://localhost:6333"
          else
            print_warn "Failed to start Qdrant container"
          fi
        fi

        # Register MCP server
        if [ "$qdrant_running" = true ]; then
          if command -v uvx &>/dev/null || command -v pipx &>/dev/null; then
            if register_qdrant_mcp; then
              print_ok "Qdrant MCP registered"
              qdrant_handled=true
              resolver_output=$(echo "$resolver_output" | jq '
                .already_installed += [{ name: "Qdrant MCP", version: "configured", category: "mcp_server" }] |
                .manual_install |= map(select(.name != "Qdrant MCP"))
              ')
              manual_count=$(echo "$resolver_output" | jq '.manual_install | length')
            else
              print_warn "Failed to register Qdrant MCP"
            fi
          else
            print_warn "uv/uvx not found — needed for Qdrant MCP server"
            echo "  Install: curl -LsSf https://astral.sh/uv/install.sh | sh"
          fi
        fi
      fi
    fi

    # Show remaining manual items (if any left after Qdrant auto-setup)
    if [ "$manual_count" -gt 0 ]; then
      echo ""
      print_info "Manual setup required for:"
      for i in $(seq 0 $((manual_count - 1))); do
        local tool_name instructions
        tool_name=$(echo "$resolver_output" | jq -r ".manual_install[$i].name")
        instructions=$(echo "$resolver_output" | jq -r ".manual_install[$i].instructions")
        echo "  • $tool_name — $instructions"
      done
    fi
  fi

  # Store resolver output for later use by create_project
  RESOLVER_OUTPUT="$resolver_output"
  RESOLVER_DEV_OS="$dev_os"

  echo ""
  print_ok "Tool resolution complete."
}

run_tool_walkthrough() {
  local resolver_output="$1"
  local dev_os="$2"

  # Get unique substitution categories from auto_install + manual_install
  local categories
  categories=$(echo "$resolver_output" | jq -r '[(.auto_install + .manual_install)[] | select(.category != null) | .category] | unique | .[]')

  local prefs_substitutions="{}"
  local prefs_skipped="[]"

  for category in $categories; do
    local tool_name
    tool_name=$(echo "$resolver_output" | jq -r "(.auto_install + .manual_install)[] | select(.category == \"$category\") | .name" | head -1)

    echo ""
    local choice
    choice=$(prompt_choice "$category:" \
      "$tool_name (recommended)" \
      "Other (enter name and check command)" \
      "Skip")

    case "$choice" in
      *recommended*)
        # Keep default — no action needed
        ;;
      *Other*)
        local custom_name custom_check
        custom_name=$(prompt_input "Tool name" "")
        custom_check=$(prompt_input "Check command (shell command that returns 0 if installed)" "command -v $custom_name")
        prefs_substitutions=$(echo "$prefs_substitutions" | jq \
          --arg cat "$category" \
          --arg default "$tool_name" \
          --arg selected "$custom_name" \
          --arg check "$custom_check" \
          '. + {($cat): {default: $default, selected: $selected, check_command: $check}}')
        ;;
      *Skip*)
        prefs_skipped=$(echo "$prefs_skipped" | jq \
          --arg name "$tool_name" \
          --arg cat "$category" \
          '. + [{name: $name, category: $cat, reason: "Skipped during walkthrough"}]')
        ;;
    esac
  done

  # Write preferences
  mkdir -p "$PROJECT_DIR/.claude"
  local today
  today=$(date +%Y-%m-%d)
  jq -n \
    --arg version "1.0" \
    --arg date "$today" \
    --arg dev_os "$dev_os" \
    --arg platform "$PLATFORM" \
    --arg language "$LANGUAGE" \
    --arg track "$TRACK" \
    --argjson substitutions "$prefs_substitutions" \
    --argjson skipped "$prefs_skipped" \
    '{
      schema_version: $version,
      resolved_at: $date,
      context: {dev_os: $dev_os, platform: $platform, language: $language, track: $track},
      substitutions: $substitutions,
      additions: [],
      skipped: $skipped,
      installed: {}
    }' > "$PROJECT_DIR/.claude/tool-preferences.json"
}

write_tool_preferences() {
  local resolver_output="$1"
  local dev_os="$2"
  local project_dir="$3"

  mkdir -p "$project_dir/.claude"
  local today
  today=$(date +%Y-%m-%d)

  # Build installed list from already_installed
  local installed_phase_0 installed_phase_1
  installed_phase_0=$(echo "$resolver_output" | jq '[.already_installed[] | select(.category == "version_control" or .category == "json_processor" or .category == "runtime" or .category == "containerization" or .category == "commit_signing") | .name]')
  installed_phase_1=$(echo "$resolver_output" | jq '[.already_installed[] | select(.category != "version_control" and .category != "json_processor" and .category != "containerization" and .category != "commit_signing") | .name]')

  jq -n \
    --arg version "1.0" \
    --arg date "$today" \
    --arg dev_os "$dev_os" \
    --arg platform "$PLATFORM" \
    --arg language "$LANGUAGE" \
    --arg track "$TRACK" \
    --argjson phase_0 "$installed_phase_0" \
    --argjson phase_1 "$installed_phase_1" \
    '{
      schema_version: $version,
      resolved_at: $date,
      context: {dev_os: $dev_os, platform: $platform, language: $language, track: $track},
      substitutions: {},
      additions: [],
      skipped: [],
      installed: {phase_0: $phase_0, phase_1: $phase_1}
    }' > "$project_dir/.claude/tool-preferences.json"
}

# BL-109 S3 / BL-101: append_intake_tooling_summary was factored into
# scripts/lib/render-project-docs.sh as soif_append_intake_tooling_summary
# (parameterized on the output file + the four resolved-for vars) and is now
# invoked by soif_render_project_intake. The former inline copy lived here.

# ================================================================
# PHASE 4: Create Project
# ================================================================
create_project() {
  # BL-199 — THE AUTHORITATIVE GATE. Every path into the scaffold funnels
  # through this single mkdir, so the resolve + guard pair belongs here:
  #   • non-interactive flag path  — already resolved upstream (idempotent)
  #   • config-file path           — resolved at the existence check
  #   • INTERACTIVE prompt path    — resolved here and only here for a typed
  #                                  bare name, and guarded here and only here
  # The copy in main()'s early block is fast-fail UX (it fires before the log
  # file and tool installation), not the enforcement point. If you delete one
  # of the two, delete THAT one — not this.
  PROJECT_DIR="$(soif_resolve_target_dir "$PROJECT_DIR" "$(soif_sibling_anchor)")"
  guard_target_not_in_framework "$PROJECT_DIR" "$SCRIPT_DIR" || exit 1

  print_step "Creating project at $PROJECT_DIR..."

  # BL-323-SCAFFOLD-FRESH: only a directory init creates, or finds empty, yields a
  # scaffold commit that is init's alone. --allow-existing-dir can point at files
  # or history the operator already had; those are never recorded as the scaffold.
  SCAFFOLD_DIR_FRESH=false
  if [ ! -e "$PROJECT_DIR" ] || [ -z "$(ls -A "$PROJECT_DIR" 2>/dev/null)" ]; then
    SCAFFOLD_DIR_FRESH=true
  fi

  mkdir -p "$PROJECT_DIR"
  cd "$PROJECT_DIR"

  # Copy framework documents
  print_info "Copying framework documents..."
  # BL-103: docs/eval-results/ is the manifest's REQUIRED home — the Phase 3→4
  # review gate reads docs/eval-results/review-manifest.json, and
  # evaluation-prompts/Projects/run-reviews.sh writes it there. The scaffold never
  # created the directory, so the gate's own remediation path pointed into a
  # folder that did not exist. Create it up front, like every other gate-checked
  # docs/ directory above.
  mkdir -p docs/reference docs/platform-modules docs/test-results "docs/ADR documentation" "docs/api and interfaces" docs/snapshots docs/phase-0 docs/security-audits docs/eval-results

  cp "$SCRIPT_DIR/docs/builders-guide.md" docs/reference/
  cp "$SCRIPT_DIR/docs/governance-framework.md" docs/reference/
  cp "$SCRIPT_DIR/docs/executive-review.md" docs/reference/
  cp "$SCRIPT_DIR/docs/cli-setup-addendum.md" docs/reference/
  cp "$SCRIPT_DIR/docs/user-guide.md" docs/reference/
  cp "$SCRIPT_DIR/docs/messaging-standard.md" docs/reference/
  cp "$SCRIPT_DIR/docs/security-scan-guide.md" docs/reference/
  # Audit uat-authoring-guide-2 (2026-06): the UAT authoring guide is
  # referenced by init.sh's UAT-references fallback print_* strings AND
  # by templates/uat/test-session-template.html line ~95. Without copying
  # it into the generated project, those references resolve to nothing
  # once the operator leaves the framework repo. Mirrors the pattern for
  # the six sibling docs above.
  cp "$SCRIPT_DIR/docs/uat-authoring-guide.md" docs/reference/

  # Copy evaluation prompts (project-level reviews for Phase 3 validation)
  print_info "Copying evaluation prompts..."
  if [ -d "$SCRIPT_DIR/evaluation-prompts/Projects" ]; then
    mkdir -p evaluation-prompts/Projects
    cp -r "$SCRIPT_DIR/evaluation-prompts/Projects/"* evaluation-prompts/Projects/ 2>/dev/null || true
  fi

  # Copy utility scripts into the project (self-contained after init)
  print_info "Copying utility scripts..."
  mkdir -p scripts/lib
  # BL-046: helpers.sh split into a backwards-compat shim + core + full.
  # All three files must be copied — the shim (helpers.sh) sources
  # helpers-full.sh, which sources helpers-core.sh. Short-lived
  # scripts (check-*, validate, test-gate, resume) source helpers-core.sh
  # directly; long-running callers (init.sh, upgrade-project.sh,
  # intake-wizard.sh, reconfigure-project.sh, verify-install.sh) source
  # helpers.sh (which transitively loads full + core).
  cp "$SCRIPT_DIR/scripts/lib/helpers.sh"       scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/helpers-core.sh"  scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/helpers-full.sh"  scripts/lib/
  # BL-099: shared libs sourced by scripts/upgrade-project.sh --sync-framework
  # (and, for hook-templates.sh, by this init.sh). Shipped so a project's own
  # upgrade-project.sh copy stays source-closed after a sync replaces it.
  cp "$SCRIPT_DIR/scripts/lib/hook-templates.sh"       scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/scaffold-shipped-set.sh" scripts/lib/
  # BL-109 Currency System: the manifest currency-block reader/writer (S1) and
  # the session-start freshness detector lib (S2). session-freshness-check.sh
  # sources freshness-detect.sh, which sources currency-manifest.sh (which in
  # turn sources scaffold-shipped-set.sh + hook-templates.sh, both above) — the
  # whole chain must ship or the SessionStart hook is not source-closed
  # downstream. (S1 carried obligation 5: currency-manifest.sh ships downstream.)
  cp "$SCRIPT_DIR/scripts/lib/currency-manifest.sh"    scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/freshness-detect.sh"     scripts/lib/
  # BL-109 S3 (Currency System staging): the A1 doc generator (sourced by init.sh
  # AND by upgrade-project.sh's --plan path) and the plan-staging engine (sourced
  # by --plan). Both are $SCRIPT_DIR siblings of the shipped upgrade-project.sh /
  # init.sh, so the source-closure invariant (BL-088) requires them shipped even
  # though --plan itself runs framework-side only.
  cp "$SCRIPT_DIR/scripts/lib/render-project-docs.sh"  scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/plan-staging.sh"         scripts/lib/
  # BL-233 WP-B: the accumulation predicates, sourced by BOTH shipped gates
  # (check-phase-gate.sh and pre-commit-gate.sh). Source-closure (BL-088) is not
  # optional here — without this line the commit gate dies at its `source` line
  # in every generated project, which either blocks every commit with a bash
  # error or, on the PreToolUse path, makes the whole gate exit non-zero before
  # any check runs. tests/test-scaffold-source-closure.sh enforces it.
  cp "$SCRIPT_DIR/scripts/lib/accumulation.sh"         scripts/lib/
  cp "$SCRIPT_DIR/scripts/validate.sh" scripts/
  # `## BL-254:` — the Tier-1.5 governance checks every generated CI pipeline
  # already invoked (14 templates call check-changelog.sh, 10 call
  # check-session-state.sh) and the user guide listed as "Automatic (CI)",
  # shipped by NOTHING: zero cp lines, so every one of those steps was a
  # silent no-op behind `2>/dev/null || true`. Both are warn-only by default
  # and block only under SOIF_STRICT_CHANGELOG / SOIF_STRICT_SESSION. These two
  # lines flow into the derived shipped set (scaffold-shipped-set.sh) and are
  # pinned by tests/test-bl254-ci-templates-call-shipped-scripts.sh.
  cp "$SCRIPT_DIR/scripts/check-changelog.sh" scripts/
  cp "$SCRIPT_DIR/scripts/check-session-state.sh" scripts/
  cp "$SCRIPT_DIR/scripts/check-phase-gate.sh" scripts/
  # BL-088: check-phase-gate.sh's Phase-3→4 gate auto-runs (and points the
  # operator at) scripts/run-phase3-validation.sh via P3_DRIVER="$SCRIPT_DIR/
  # run-phase3-validation.sh". Omitting it left the pass-path unreachable
  # downstream — the gate failed closed but told the operator to run a script
  # that did not exist in the scaffold. Ship the driver beside its caller.
  cp "$SCRIPT_DIR/scripts/run-phase3-validation.sh" scripts/
  cp "$SCRIPT_DIR/scripts/check-gate.sh" scripts/
  cp "$SCRIPT_DIR/scripts/check-updates.sh" scripts/
  cp "$SCRIPT_DIR/scripts/resume.sh" scripts/
  cp "$SCRIPT_DIR/scripts/intake-wizard.sh" scripts/
  cp "$SCRIPT_DIR/scripts/resolve-tools.sh" scripts/
  cp "$SCRIPT_DIR/scripts/upgrade-project.sh" scripts/
  cp "$SCRIPT_DIR/scripts/reconfigure-project.sh" scripts/
  cp "$SCRIPT_DIR/scripts/verify-install.sh" scripts/
  cp "$SCRIPT_DIR/scripts/check-pr-review.sh" scripts/
  cp "$SCRIPT_DIR/scripts/record-pr-review.sh" scripts/
  cp "$SCRIPT_DIR/scripts/test-gate.sh" scripts/
  cp "$SCRIPT_DIR/scripts/check-versions.sh" scripts/
  # BL-235-SHIP-PROBE: check-versions.sh above and resolve-tools.sh both run the
  # tool matrix's check_command / version_command, and three rows now call this
  # probe instead of grepping a config file. Without it those rows fail closed
  # in every generated project — correct, but useless — so it ships with them.
  cp "$SCRIPT_DIR/scripts/probe-tool.sh" scripts/
  chmod +x scripts/probe-tool.sh 2>/dev/null || true
  # `## BL-316:` the tool matrix's Linux gitleaks rows run this installer, and it
  # checks its download with the verifier beside it; both ship with the matrix.
  cp "$SCRIPT_DIR/scripts/install-gitleaks.sh" scripts/   # BL-316-SHIP-INSTALLER
  cp "$SCRIPT_DIR/scripts/ci-verify-sha256.sh" scripts/   # BL-316-SHIP-VERIFIER
  cp "$SCRIPT_DIR/scripts/session-version-check.sh" scripts/
  # `## BL-318:` G5: the command session-version-check.sh offers when this
  # project's Development Guardrails are older than the clone. The human runs it
  # after `!`, so it must already be in every project: generated, adopted and
  # synced all read this cp line through soif_parse_shipped_scripts.
  cp "$SCRIPT_DIR/scripts/refresh-guardrails.sh" scripts/   # BL-318-G5-SHIP
  cp "$SCRIPT_DIR/scripts/session-freshness-check.sh" scripts/   # BL-109 S2 (Currency System, Layer 1)
  cp "$SCRIPT_DIR/scripts/session-test-gate-check.sh" scripts/
  cp "$SCRIPT_DIR/scripts/session-intake-check.sh" scripts/   # BL-202 (intake/Phase-0 dead-air)
  # The SessionStart nag arm for the cadence checker (design v1 §8.3's second
  # enforcement point). check-maintenance.sh itself is already copied below —
  # §0.3-C1: the orphan was never the shipping, only the invocation.
  cp "$SCRIPT_DIR/scripts/session-cadence-check.sh" scripts/
  cp "$SCRIPT_DIR/scripts/session-end-qdrant-reminder.sh" scripts/
  cp "$SCRIPT_DIR/scripts/session-mcp-gate.sh" scripts/
  cp "$SCRIPT_DIR/scripts/process-checklist.sh" scripts/
  cp "$SCRIPT_DIR/scripts/pre-commit-gate.sh" scripts/
  cp "$SCRIPT_DIR/scripts/track-tool-usage.sh" scripts/
  # BL-314: the locked ledger writer both hooks above source.
  cp "$SCRIPT_DIR/scripts/lib/ledger-write.sh" scripts/lib/
  # `## BL-358:` the lock primitive under that writer, check-phase-gate.sh,
  # run-phase3-validation.sh, track-tool-usage.sh and lib/bypass-audit.sh. Each
  # refuses to write without it, so it ships wherever they do.
  cp "$SCRIPT_DIR/scripts/lib/lock.sh" scripts/lib/   # BL-358-SHIP-LOCK
  # BL-029: bypass-detector + escalate-to-user CLI + libs.
  mkdir -p scripts/hooks scripts/lib
  cp "$SCRIPT_DIR/scripts/hooks/bypass-detector.sh" scripts/hooks/
  cp "$SCRIPT_DIR/scripts/escalate-to-user.sh"       scripts/
  cp "$SCRIPT_DIR/scripts/lib/bypass-audit.sh"       scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/bypass-patterns.sh"    scripts/lib/
  chmod +x scripts/hooks/bypass-detector.sh scripts/escalate-to-user.sh
  # `## BL-312:` the TL;DR-mode Stop hook (registered unconditionally by the
  # roster; it reads tldr_mode) and the lib reconfigure-project.sh switches it with.
  cp "$SCRIPT_DIR/scripts/hooks/tldr-check.sh"      scripts/hooks/   # BL-312-SHIP-HOOK
  cp "$SCRIPT_DIR/scripts/lib/tldr-mode.sh"         scripts/lib/     # BL-312-SHIP-LIB
  chmod +x scripts/hooks/tldr-check.sh
  cp "$SCRIPT_DIR/scripts/pending-approval.sh" scripts/      # BL-015
  cp "$SCRIPT_DIR/scripts/lint-uat-scenarios.sh" scripts/    # BL-009
  cp "$SCRIPT_DIR/scripts/lint-fixture-envelopes.sh" scripts/  # BL-030
  # BL-117/BL-108: guide-named in-project tools that were never shipped.
  # check-maintenance.sh is Step 4.4's cadence checker (F20: "No such file"
  # for a guide-following operator). The three lints below are documented as
  # running project-side (pre-commit-gate.sh prefers $PROJECT_ROOT-local
  # copies; the guide describes exactly that) — shipping them activates the
  # documented path. tests/test-bl108-bl117-ship-closure.sh closes the class.
  cp "$SCRIPT_DIR/scripts/check-maintenance.sh" scripts/
  # Shipped lints MUST behave on a generated tree (no backlog, no tests.yml,
  # no tests/): see `## BUG-008:` in solo-orchestrator-bugs.md. In particular
  # lint-tests-registered.sh and lint-no-live-remote-in-tests.sh exit 2 on a
  # generated tree today — do NOT add them to this list without giving them
  # the same shipped-tree arm lint-backlog-references.sh carries.
  cp "$SCRIPT_DIR/scripts/lint-backlog-references.sh" scripts/
  cp "$SCRIPT_DIR/scripts/lint-counter-antipattern.sh" scripts/
  cp "$SCRIPT_DIR/scripts/lint-review-manifest.sh" scripts/
  cp "$SCRIPT_DIR/scripts/print-prepush-recipe.sh" scripts/
  # BL-030: enforcement-level lib, gate-principles lib, filesystem-gate
  # installer, PostToolUse Claude-commit recorder, SessionStart out-of-
  # band detector. Required by reconfigure --enforcement-level and by
  # the strict-mode framework-gate.sh.
  cp "$SCRIPT_DIR/scripts/lib/enforcement-level.sh" scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/gate-principles.sh"   scripts/lib/
  # BL-088: sourced gate dependencies that shipped gate scripts load via
  # "$SCRIPT_DIR/lib/<name>" but that this copy list never enumerated. Each
  # absence is a silent downstream failure of the sourcing gate:
  #   • tdd-classify.sh — pre-commit-gate.sh sources it for the tier-keyed TDD
  #     hard block (BL-072 C2). Its silent-skip loop meant a test-less feat:
  #     commit in a Sponsored-POC scaffold was ALLOWED (rc=0) — the flagship
  #     gate no-op'd. (Empirically proven, PR #173 adversarial review.)
  #   • phase2-state.sh — check-gate.sh sources it (no [-f] guard) for Phase-2
  #     step write-back; absent, that path dies "No such file or directory".
  #   • cdf-refresh.sh — upgrade-project.sh sources it to refresh CDF assets;
  #     absent, every scaffolded project silently skipped the CDF sync on
  #     upgrade. The source-closure check (tests/test-scaffold-source-closure.sh)
  #     is the class fix: it fails if any shipped script sources an unshipped
  #     sibling.
  #   • adoption-stamp.sh — BOTH check-phase-gate.sh and pre-commit-gate.sh
  #     source it (the brownfield adoption enabling arms: the `adopted` flag
  #     accessor, the pre-adoption TDD bound, the regenerate-path loss
  #     detector). It is a sourced lib like its neighbours above, so it gets NO
  #     chmod — the `chmod +x` list below is entry scripts only. Shipping it is
  #     NOT a behaviour change for a greenfield project: with no adoption block
  #     in the manifest the accessor reads NOT ADOPTED and every arm no-ops
  #     (pinned by A2/T5 in tests/test-brownfield-wp3-adoption-arms.sh). It
  #     closes a DANGLING SOURCE in two shipped gates — and the closure test is
  #     what caught it after two reviews had both graded the omission
  #     "harmless today". It was not: it is a hard gate.
  cp "$SCRIPT_DIR/scripts/lib/tdd-classify.sh"      scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/phase2-state.sh"      scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/cdf-refresh.sh"       scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/guardrails.sh"        scripts/lib/   # BL-320-SHIP
  cp "$SCRIPT_DIR/scripts/lib/adoption-stamp.sh"    scripts/lib/
  # ── DELTA-INSTALL-BEGIN ────────────────────────────────────────────────────
  # THE POST-1.0 DELTA MODULE (design 2026-08-02-delta-track-v1 §3.1, §11-WP8).
  # Karl's decision of 2026-08-09: until this block existed the scaffolder
  # carried the string zero times, so the entire post-release track reached no
  # generated project — every script, every gate and every refusal in it was
  # framework-only code that nothing downstream could run.
  #
  # THE SPLIT MATCHES THE NEIGHBOURS EXACTLY. The four libs are SOURCED, so
  # they get a plain cp and no chmod, like adoption-stamp.sh and every lib
  # above them. The two entry scripts are RUN by the operator, so they get the
  # +x — given locally rather than appended to the long chmod line below, which
  # is the same shape the BL-029 and host-drivers blocks use.
  #
  # scripts/lint-delta-boundary.sh is deliberately NOT here. It is a FRAMEWORK
  # lint: it scans init.sh and scripts/lib/*.sh for a module boundary that only
  # exists in the framework repo, so downstream it would either scan nothing or
  # scan the wrong thing. `## BUG-008:` records what a shipped lint that
  # misbehaves on a generated tree costs, and the other unshipped lint-*.sh are
  # treated the same way.
  #
  # These lines are INSTALLATION, not a dependency edge — init.sh copies bytes,
  # it never sources or calls the module. scripts/lint-delta-boundary.sh knows
  # that through its DELTA-BOUNDARY-INSTALLER fence, which exempts only lines
  # matching its installation GRAMMAR, only between these two markers, and only
  # in this one file — and which bounds the number of fences here at two. A
  # `source` smuggled in is still a violation whether it stands alone or rides
  # on a `cp` after a `;`. Cases SH7 (eleven smuggling attempts), SH8 and SH9 in
  # tests/test-delta-wp8-intake.sh are the fixtures that prove it; the
  # leading-token version of that check did NOT, and shipped a laundering hole.
  cp "$SCRIPT_DIR/scripts/lib/delta-state.sh"       scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/delta-policy.sh"      scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/delta-classify.sh"    scripts/lib/
  cp "$SCRIPT_DIR/scripts/lib/delta-cadence.sh"     scripts/lib/
  cp "$SCRIPT_DIR/scripts/delta.sh"                 scripts/
  cp "$SCRIPT_DIR/scripts/cut-release.sh"           scripts/
  chmod +x scripts/delta.sh scripts/cut-release.sh
  # ── DELTA-INSTALL-END ──────────────────────────────────────────────────────
  cp "$SCRIPT_DIR/scripts/install-filesystem-gates.sh" scripts/
  cp "$SCRIPT_DIR/scripts/detect-out-of-band-commits.sh" scripts/
  cp "$SCRIPT_DIR/scripts/hooks/record-claude-commit.sh" scripts/hooks/
  chmod +x scripts/install-filesystem-gates.sh \
           scripts/detect-out-of-band-commits.sh \
           scripts/hooks/record-claude-commit.sh
  # Host dispatcher + per-host drivers so check-gate.sh --backfill-host/
  # --repair/--preflight and init's own host-aware code paths resolve
  # inside the initialized project (audit: code-init-sh-2).
  mkdir -p scripts/host-drivers
  cp "$SCRIPT_DIR/scripts/lib/host.sh" scripts/lib/
  # BL-204-ERROR-TRANSLATE: the drivers source ../lib/host-errors.sh relative
  # to their own location, so it must land in the project alongside host.sh.
  cp "$SCRIPT_DIR/scripts/lib/host-errors.sh" scripts/lib/
  cp "$SCRIPT_DIR/scripts/host-drivers/"*.sh scripts/host-drivers/
  chmod +x scripts/host-drivers/*.sh
  chmod +x scripts/validate.sh scripts/check-phase-gate.sh scripts/run-phase3-validation.sh scripts/check-gate.sh scripts/check-updates.sh scripts/resume.sh scripts/intake-wizard.sh scripts/resolve-tools.sh scripts/upgrade-project.sh scripts/reconfigure-project.sh scripts/verify-install.sh scripts/test-gate.sh scripts/check-versions.sh scripts/session-version-check.sh scripts/refresh-guardrails.sh scripts/session-freshness-check.sh scripts/session-test-gate-check.sh scripts/session-intake-check.sh scripts/session-cadence-check.sh scripts/session-end-qdrant-reminder.sh scripts/session-mcp-gate.sh scripts/process-checklist.sh scripts/pre-commit-gate.sh scripts/track-tool-usage.sh scripts/pending-approval.sh scripts/lint-uat-scenarios.sh scripts/check-maintenance.sh scripts/lint-backlog-references.sh scripts/lint-counter-antipattern.sh scripts/lint-review-manifest.sh scripts/check-pr-review.sh scripts/record-pr-review.sh scripts/print-prepush-recipe.sh scripts/check-changelog.sh scripts/check-session-state.sh

  # Copy intake suggestion files
  mkdir -p templates/intake-suggestions
  cp "$SCRIPT_DIR/templates/intake-suggestions/"*.json templates/intake-suggestions/

  # Copy tool matrix files (for phase gate and track upgrade resolution). `## BL-333:`
  # --sync-framework derives its matrix set from THIS line
  # (soif_parse_shipped_tool_matrix); test-bl333-sync-tool-matrix.sh::P2 runs it.
  mkdir -p templates/tool-matrix
  cp "$SCRIPT_DIR/templates/tool-matrix/"*.json templates/tool-matrix/   # BL-333-MATRIX-SHIP

  # BL-131-DOM-SINKS: ship the project-owned DOM-XSS sink ruleset. The emitted
  # pre-commit hook (scripts/lib/hook-templates.sh) and the generated CI both
  # reference .semgrep/soif-dom-sinks.yml by repo-relative path as an extra
  # --config; it covers the sinks NO public registry rule catches
  # (insertAdjacentHTML, jQuery .html(), innerHTML/document.write in .vue/.html).
  # Laid down HERE — before the initial commit below — so it is committed and CI
  # (which checks out the committed tree) sees it. The hook passes it
  # unconditionally, so a missing file makes semgrep exit non-zero and the SAST
  # arm WARNs loudly (never a silent clean pass).
  mkdir -p .semgrep
  cp "$SCRIPT_DIR/templates/semgrep/soif-dom-sinks.yml" .semgrep/

  # Copy UAT template and create session directory structure
  mkdir -p tests/uat/templates tests/uat/sessions tests/uat/examples
  cp "$SCRIPT_DIR/templates/uat/test-session-template.md"   tests/uat/templates/test-session-template.md
  cp "$SCRIPT_DIR/templates/uat/test-session-template.html" tests/uat/templates/test-session-template.html

  # Per-platform reference copy (spec 2026-04-23-uat-template-quality-design.md § Flow A)
  if [ "$PLATFORM" != "other" ] && \
     [ -f "$SCRIPT_DIR/templates/uat/references/${PLATFORM}-pre-flight.html" ] && \
     [ -f "$SCRIPT_DIR/templates/uat/references/${PLATFORM}-scenario.json" ]; then
    cp "$SCRIPT_DIR/templates/uat/references/${PLATFORM}-pre-flight.html" \
       tests/uat/examples/pre-flight-reference.html
    cp "$SCRIPT_DIR/templates/uat/references/${PLATFORM}-scenario.json" \
       tests/uat/examples/scenario-reference.json
    print_ok "UAT platform reference copied for $PLATFORM"
  elif [ "$PLATFORM" = "other" ]; then
    print_info "Platform is 'other' — no UAT canned reference copied."
    print_info "When starting a UAT session, the agent will run the co-build Q&A"
    print_info "protocol with you per docs/reference/uat-authoring-guide.md § 5."
  else
    print_warn "UAT reference files not found for platform '$PLATFORM'. Falling back to 'other'-style co-build protocol; see docs/reference/uat-authoring-guide.md § 5."
  fi

  # Copy the correct platform module (auto-discovered)
  local platform_module="$SCRIPT_DIR/docs/platform-modules/${PLATFORM}.md"
  if [ -f "$platform_module" ]; then
    cp "$platform_module" docs/platform-modules/
    print_ok "Platform module: $PLATFORM"
    # BL-106-GOLIVE-TEMPLATE: render the module's MANDATORY Go-Live checklist
    # into the artifact the phase-4 gate verifies (Karl's 2026-07-18
    # machine-checkable decision). Single source: the module's H3 /Go-Live/
    # section's top-level `- [ ]` items — the same grammar the
    # # BL-106-GOLIVE-CHECKLIST arm in process-checklist.sh parses at
    # go_live_verified time. The operator ticks every box and dates the
    # header; the gate blocks on unticked/missing/undated.
    local golive_items
    golive_items=$(awk '/^###[^#].*[Gg]o-[Ll]ive/{f=1; next} f && /^#/{exit} f' "$platform_module" | grep -E '^- \[ \]' || true)
    if [ -n "$golive_items" ]; then
      {
        echo "# Go-Live Checklist — $PROJECT_NAME ($PLATFORM)"
        echo ""
        echo "Rendered at scaffold time from \`docs/platform-modules/${PLATFORM}.md\` (its Go-Live"
        echo "section is MANDATORY). Tick every box as you verify it in production; the"
        echo "\`phase4_release:go_live_verified\` gate blocks while any box is unticked,"
        echo "any module item is missing, or the Date below is a placeholder (BL-106)."
        echo ""
        echo "| Field | Value |"
        echo "|---|---|"
        echo "| **Date** | [YYYY-MM-DD] |"
        echo "| **Verified by** | [name] |"
        echo ""
        printf '%s\n' "$golive_items"
      } > docs/test-results/go-live-checklist.md
      print_ok "Go-live checklist rendered: docs/test-results/go-live-checklist.md ($(printf '%s\n' "$golive_items" | grep -c .) items)"
    fi
  else
    print_info "No platform module for '$PLATFORM'. The Builder's Guide works standalone."
  fi

  # Copy documentation artifact templates
  print_info "Copying documentation templates..."
  mkdir -p templates/generated
  cp "$SCRIPT_DIR/templates/generated/project-bible.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/product-manifesto.tmpl" templates/generated/
  # BL-109-CURRENCY: record the A2 (agent-authored) render bases by TEMPLATE sha
  # only — PROJECT_BIBLE.md / PRODUCT_MANIFESTO.md are created by no script and
  # do not exist at birth (review-r1 B3a), so there is no rendered-output sha and
  # no files{} entry. Captured here, at the copy site, from the template source.
  soif_currency_record_render_base A2 PROJECT_BIBLE.md \
    "$SCRIPT_DIR/templates/generated/project-bible.tmpl" ""
  soif_currency_record_render_base A2 PRODUCT_MANIFESTO.md \
    "$SCRIPT_DIR/templates/generated/product-manifesto.tmpl" ""
  cp "$SCRIPT_DIR/templates/generated/frd.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/user-journey.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/data-contract.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/adr.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/features.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/handoff.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/incident-response.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/changelog.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/bugs.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/release-notes.tmpl" templates/generated/
  # ── DELTA-INSTALL-BEGIN ────────────────────────────────────────────────────
  # The post-1.0 delta brief (§6.2). Class T — shipped VERBATIM, so the
  # currency inventory tracks its drift like every other template here. It has
  # to be in the PROJECT because §6.1's manual path is "copy this file to
  # docs/deltas/ yourself", and because scripts/delta.sh renders the project's
  # own copy first so an edited template is the one that gets used.
  cp "$SCRIPT_DIR/templates/generated/delta-brief.tmpl" templates/generated/
  # ── DELTA-INSTALL-END ──────────────────────────────────────────────────────
  # Verifier nit-2 follow-up (PR #92 review): copy the canonical
  # claude-md.tmpl into the project so verify-install.sh's self-
  # bootstrap fallback in fix_claude_md (scripts/verify-install.sh:645
  # — `elif [ -f "templates/generated/claude-md.tmpl" ]`) has something
  # to read when $SOURCE_DIR is no longer reachable (developer rotated
  # the orchestrator clone, CI restored only the project tree, etc.).
  # Without this copy that fallback was dead code in practice.
  cp "$SCRIPT_DIR/templates/generated/claude-md.tmpl" templates/generated/
  # BL-108: the five GATE-DEMANDED templates that were never shipped — the
  # gates' own error text and the builders-guide tell the operator to use
  # them (8 of 25 were unshipped; these five are demanded by a gate arm).
  # tests/test-bl108-bl117-ship-closure.sh closes the class mechanically.
  cp "$SCRIPT_DIR/templates/generated/security-audit-findings.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/security.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/threat-model-validation.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/rollback-test.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/handoff-test-results.tmpl" templates/generated/

  # BL-089-DOC-FOUNDATIONS-BEGIN
  # The three documentation foundations, instantiated at birth (Pantheon's
  # month without them: identifier-namespace collisions, a ghost ADR cited
  # for three weeks, unmarked superseded docs). IDENTIFIERS ships PRE-SEEDED
  # with the framework's own namespaces — an empty registry with a rule is a
  # documented-but-unenforced promise.
  cp "$SCRIPT_DIR/templates/generated/doc-index.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/identifiers.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/archive-readme.tmpl" templates/generated/
  cp "$SCRIPT_DIR/templates/generated/doc-index.tmpl" docs/INDEX.md
  cp "$SCRIPT_DIR/templates/generated/identifiers.tmpl" docs/IDENTIFIERS.md
  mkdir -p docs/archive
  cp "$SCRIPT_DIR/templates/generated/archive-readme.tmpl" docs/archive/README.md
  # BL-089-DOC-FOUNDATIONS-END

  # Install vendored skills (project-level, .claude/skills/<name>/).
  # Skills are markdown SKILL.md files with NOTICE-attribution preserved.
  # Adding a new skill: drop it under templates/generated/skills/<name>/
  # and add its name to soif_vendored_skills (scripts/lib/claude-settings.sh),
  # which the adoption driver reads too.
  mkdir -p .claude/skills
  for skill in $(soif_vendored_skills); do
    if [ -d "$SCRIPT_DIR/templates/generated/skills/$skill" ]; then
      mkdir -p ".claude/skills/$skill"
      cp "$SCRIPT_DIR/templates/generated/skills/$skill/SKILL.md" ".claude/skills/$skill/"
      [ -f "$SCRIPT_DIR/templates/generated/skills/$skill/NOTICE" ] \
        && cp "$SCRIPT_DIR/templates/generated/skills/$skill/NOTICE" ".claude/skills/$skill/"
    fi
  done

  # Copy starter files from templates (empty until agent populates)
  cp "$SCRIPT_DIR/templates/generated/features.tmpl" FEATURES.md
  cp "$SCRIPT_DIR/templates/generated/changelog.tmpl" CHANGELOG.md
  cp "$SCRIPT_DIR/templates/generated/bugs.tmpl" BUGS.md
  cp "$SCRIPT_DIR/templates/generated/release-notes.tmpl" RELEASE_NOTES.md

  # Initialize git early — Development Guardrails requires a git repo
  print_info "Initializing Git repository..."
  git init -q
  # Remove hook samples so framework doesn't misdetect as existing project
  rm -f .git/hooks/*.sample

  # Generate Claude Code permissions (auto-accept safe operations)
  # This must be created BEFORE the Development Guardrails install, which merges
  # its hooks into settings.json while preserving existing keys (like permissions).
  print_info "Generating Claude Code permissions..."
  mkdir -p .claude

  # Build language-specific allow rules
  # The permissions block and its language rules live in the shared session-
  # layer lib, so an adopted project gets the same ones (§10-WP9c).
  soif_claude_settings_json "$LANGUAGE" > .claude/settings.json
  print_ok "Claude Code permissions configured (auto-accept safe operations)"

  # Install Development Guardrails for Claude Code
  # The framework uses a global clone at ~/.claude-dev-framework shared across
  # all projects. Its own init.sh handles per-project installation (hooks,
  # rules, manifest, settings.json).
  # MIT-licensed: https://github.com/kraulerson/claude-dev-framework
  local FRAMEWORK_CLONE="$HOME/.claude-dev-framework"

  # Map Solo Orchestrator platform to framework profile name.
  # CDF ships four profiles: web-app, web-api, desktop-app, mobile-app.
  # MCP servers are JSON-RPC services over stdio/HTTP — the closest
  # CDF profile is web-api, so we map mcp_server -> web-api
  # explicitly (no silent wildcard fall-through). The wildcard arm
  # remains as a defensive default for any future PLATFORM token
  # that arrives without a matching CDF profile. See
  # docs/platform-modules/mcp_server.md §2.1 for the rationale.
  # Mapped before the clone (`## BL-403:`) so the remedy for a failed clone
  # or install can name the profile: without --profile, the Guardrails
  # installer exits 1 with no terminal on a project it cannot classify.
  local fw_profile
  case "$PLATFORM" in
    web)        fw_profile="web-app" ;;
    desktop)    fw_profile="desktop-app" ;;
    mobile)     fw_profile="mobile-app" ;;
    mcp_server) fw_profile="web-api" ;;
    *)
      fw_profile="web-api"
      print_warn "Unknown PLATFORM='$PLATFORM' — defaulting CDF profile to web-api. Add an explicit arm to init.sh to silence this warning."
      ;;
  esac

  print_info "Installing Development Guardrails for Claude Code..."
  if command -v git &>/dev/null; then
    # Step 1: Check if framework is already installed; if so, offer its update
    local framework_valid=false
    if [ -d "$FRAMEWORK_CLONE/.git" ] && [ -f "$FRAMEWORK_CLONE/scripts/init.sh" ]; then
      print_ok "Development Guardrails for Claude Code found at $FRAMEWORK_CLONE"
      # `## BL-320:` (Karl, 2026-10-06) ASK FIRST. This used to pull the
      # clone, unasked, on every init: the clone is shared by every project
      # on the computer, and it moved three times in one week without anyone
      # choosing to update it. At a terminal the question shows the installed
      # version (and the available one) and Enter means yes; with no one to ask
      # it never pulls, and prints the command. Either way a clone below the
      # minimum (SOIF_GUARDRAILS_MIN) is named.
      soif_guardrails_clone_update "$FRAMEWORK_CLONE" "$NON_INTERACTIVE"   # BL-320-INIT-PULL
      framework_valid=true
    fi

    # Step 2: If not installed, clone with retry
    if [ "$framework_valid" = false ]; then
      local clone_ok=false
      for _clone_try in 1 2; do
        print_info "Cloning Development Guardrails for Claude Code to $FRAMEWORK_CLONE (attempt $_clone_try/2)..."
        if git clone -q --depth 1 https://github.com/kraulerson/claude-dev-framework.git "$FRAMEWORK_CLONE" 2>/dev/null; then
          clone_ok=true
          break
        fi
        # Clean up partial clone before retry
        rm -rf "$FRAMEWORK_CLONE"
        if [ "$_clone_try" -lt 2 ]; then
          print_info "Clone failed, retrying..."
          sleep 2
        fi
      done

      # Verify clone produced expected files
      if [ "$clone_ok" = true ] && [ -d "$FRAMEWORK_CLONE/.git" ] && [ -f "$FRAMEWORK_CLONE/scripts/init.sh" ]; then
        framework_valid=true
        print_ok "Development Guardrails for Claude Code cloned successfully"
      else
        rm -rf "$FRAMEWORK_CLONE"
        # `## BL-403:` (b) — a scaffold without the Guardrails loses the layer
        # that refuses the commit-side bypasses (`## BL-399:`), so this is a
        # setup failure, not a warning: the run ends Setup INCOMPLETE, exit 2.
        print_fail "Could not clone Development Guardrails for Claude Code after 2 attempts (network issue?)."
        record_init_failure "Development Guardrails clone — not installed in this project. $(_bl403_guardrails_recipe "$FRAMEWORK_CLONE" "$fw_profile" clone)"   # BL-403-REC-CLONE
        print_warn "The fallback pre-commit hook will still be installed."
        print_warn "The lines that install them are listed in the summary at the end of this run."
      fi
    fi

    # Step 3: Run the framework's own init from the project directory
    if [ "$framework_valid" = true ]; then
      local branch
      branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "main")
      local dev_os="$OS_TYPE"

      # Map platform to framework's target platform format
      local target_platform="$PLATFORM"
      case "$PLATFORM" in
        web)        target_platform="web" ;;
        desktop)    target_platform="$dev_os desktop" ;;
        mobile)     target_platform="iOS/Android" ;;
        mcp_server) target_platform="MCP server (JSON-RPC)" ;;
        *)          target_platform="$PLATFORM" ;;
      esac

      # Write pre-populated discovery JSON to temp file (avoids creating
      # .claude/ before framework init, which would trigger migration mode)
      local discovery_tmp
      discovery_tmp=$(mktemp)
      if command -v jq &>/dev/null; then
        jq -n \
          --arg branch "$branch" \
          --arg os "$dev_os" \
          --arg target "$target_platform" \
          --arg lang "$LANGUAGE" \
          --arg today "$(date +%Y-%m-%d)" \
          '{
            ("branch:" + $branch): {
              purpose: "main development branch",
              devOS: $os,
              targetPlatform: $target,
              buildTools: $lang
            },
            futurePlatforms: null,
            discoveryDate: $today,
            lastReviewDate: $today
          }' > "$discovery_tmp"
      fi

      # Run the framework's init with:
      #   --profile: select profile non-interactively (v4.1.0+)
      #   --prepopulate: skip interactive discovery interview (v4.0.0+)
      #   --skip-plugin-check: Superpowers/Context7 already checked above
      print_info "Running Development Guardrails init..."
      local gr_rc=0
      (cd "$PROJECT_DIR" && bash "$FRAMEWORK_CLONE/scripts/init.sh" \
        --profile "$fw_profile" --prepopulate "$discovery_tmp" --skip-plugin-check 2>&1) || gr_rc=$?
      rm -f "$discovery_tmp"

      # Verify the framework init produced expected output. `## BL-403:` (b):
      # its exit code AND its manifest. The installer writes
      # .claude/manifest.json BEFORE it generates and merges its hooks, so a
      # manifest alone read as "installed and configured" after the hooks step
      # had failed.
      if [ "$gr_rc" -ne 0 ]; then
        print_fail "Development Guardrails init exited $gr_rc — the Guardrails are not fully installed (its output is above)."
        record_init_failure "Development Guardrails install — its init.sh exited $gr_rc, so its hooks may not be registered. $(_bl403_guardrails_recipe "$FRAMEWORK_CLONE" "$fw_profile")"   # BL-403-REC-INSTALL
      elif [ ! -f ".claude/manifest.json" ]; then
        print_fail "Development Guardrails init did not produce .claude/manifest.json"
        record_init_failure "Development Guardrails install — its init.sh exited 0 but wrote no .claude/manifest.json. $(_bl403_guardrails_recipe "$FRAMEWORK_CLONE" "$fw_profile")"   # BL-403-REC-MANIFEST
      else
        print_ok "Development Guardrails for Claude Code installed and configured"
      fi

      # Remove the CDF migration backup. CDF backs up .claude/ before merging its
      # hooks — but Solo Orchestrator seeded .claude/ moments earlier in this same
      # init, so the backup contains no user work, and CDF only merges the hooks
      # key (nothing is overwritten). Leaving .claude-backup/ around looks like
      # load-bearing residue to new users.
      if [ -f ".claude/manifest.json" ] && [ -d ".claude-backup" ]; then
        rm -rf .claude-backup
        print_info "Removed CDF migration backup (not needed in Solo Orchestrator flow)"
      fi

    fi
    # ^^ END of `if [ "$framework_valid" = true ]`.
    #
    # BL-296 / `## BL-147:` — THE ROSTER BELOW REGISTERS UNCONDITIONALLY, AND
    # THAT IS THE WHOLE POINT OF MOVING THIS `fi`. Every hook below is Solo
    # Orchestrator's OWN: the version check, the test gate, the freshness and
    # intake and cadence checks, the Qdrant reminder, the commit gate. None of
    # them belongs to the Development Guardrails, none needs the CDF clone, and
    # none can run from a repository that was never cloned.
    #
    # They used to sit INSIDE the `framework_valid` branch, so a failed network
    # clone — two attempts, then a warning and carry on — silently registered
    # NONE of them. A project born on a train got no session hooks at all and
    # said nothing about it. That is `## BL-147:`'s class exactly: a gate that a
    # transient failure switches off, quietly, leaving something that looks
    # installed.
    #
    # `.claude/settings.json` is written at PERMEOF above, unconditionally and
    # before any of this, so the guard below is satisfied whether or not the
    # clone worked.
    #
    # ONE HONEST QUALIFICATION ON THE WORD "UNCONDITIONALLY". This block is
    # still inside `if command -v git &>/dev/null`, and that is deliberate
    # rather than overlooked: `check_prerequisites` collects a missing git into
    # `missing_required[]` and exits 1 long before here, so the condition cannot
    # be false in a run that reaches this line. What the marker means, exactly,
    # is that the roster no longer depends on the CDF CLONE — the thing a
    # transient network failure switches off.

    # Add orchestrator hooks to SessionStart (after CDF hooks are in place,
    # when there are any)
    if [ -f ".claude/settings.json" ] && command -v jq &>/dev/null; then   # BL-296-ROSTER-UNCONDITIONAL
        # The roster itself lives in scripts/lib/claude-settings.sh, shared
        # with the adoption driver (§10-WP9c); this call is where it runs, and
        # it is outside `framework_valid` for the reason above.
        soif_register_hook_roster ".claude/settings.json"
        if [ "$SOIF_ROSTER_ADDED" = true ]; then
          print_ok "Session hooks installed (version check, test gate, MCP gate, Qdrant reminder, commit gate, tool tracking, bypass detector)"
        fi
        # `## BL-403:` (b) — THE RECEIPT, not the call. The roster's jq edits
        # fail quietly (`&& mv`) and the function returns 0 whatever happened,
        # so read the file back: every script the roster registers must be
        # named by a hook command (same idea as adoption's
        # `# BL-242-SESSION-ROSTER-RECEIPT`). A hook added to the roster and not
        # here is simply not checked; one removed from the roster and left here
        # turns every init INCOMPLETE, which tests/test-bl403-setup-incomplete.sh
        # G4 would show.
        local _roster_missing=""
        _roster_missing="$(jq -r '[.hooks[]?[]?.hooks[]?.command | strings] as $c
            | ("session-version-check.sh", "session-test-gate-check.sh", "session-freshness-check.sh",
               "session-intake-check.sh", "session-cadence-check.sh", "session-end-qdrant-reminder.sh",
               "pre-commit-gate.sh", "session-mcp-gate.sh", "track-tool-usage.sh", "bypass-detector.sh",
               "tldr-check.sh", "record-claude-commit.sh", "detect-out-of-band-commits.sh")
            | select(. as $w | $c | any(contains($w)) | not)' .claude/settings.json 2>/dev/null)" \
          || _roster_missing="(.claude/settings.json could not be read as JSON)"
        if [ -n "$_roster_missing" ]; then   # BL-403-ROSTER-RECEIPT
          print_fail "Solo Orchestrator's session hooks did not all register in .claude/settings.json — missing: $(printf '%s' "$_roster_missing" | tr '\n' ' ')"
          record_init_failure "Session hooks (soif_register_hook_roster) — not all registered in .claude/settings.json. Remedy: make .claude/settings.json one JSON object whose \"hooks\" is an object of lists, then from the project folder: bash -c '. \"$SCRIPT_DIR/scripts/lib/claude-settings.sh\" && soif_register_hook_roster .claude/settings.json'"   # BL-403-REC-ROSTER
        fi
    fi
  fi

  # BL-109 S3 / BL-101: render PROJECT_INTAKE.md via the shared parameterized
  # generator (the former inline cp + Section-1 pre-fill sed + tooling-summary
  # append now live in scripts/lib/render-project-docs.sh). Byte-identical on
  # identical inputs. The tooling summary is appended only when RESOLVER_OUTPUT is
  # present (a birth-only value the plan-time render cannot recover — the user's
  # tooling summary is instead preserved through the A1 three-way merge).
  soif_render_project_intake "$SCRIPT_DIR/templates/project-intake.md" PROJECT_INTAKE.md \
    "$PROJECT_NAME" "$PROJECT_DESCRIPTION" "$TRACK" "$PLATFORM" "$DEPLOYMENT" \
    "$(date +%Y-%m-%d)" "${RESOLVER_OUTPUT:-}" "$OS_TYPE" "$LANGUAGE"
  print_ok "Intake Section 1 pre-filled with project info"

  # BL-109-CURRENCY: capture the A1 render base for PROJECT_INTAKE.md HERE — at
  # the end of its render (cp template → sed pre-fill → tooling append) — so the
  # output sha is the render-time truth, never a post-hoc hash of a maybe-touched
  # file (a MAJOR per the verify focus). {template sha, rendered-output sha}.
  soif_currency_record_render_base A1 PROJECT_INTAKE.md \
    "$SCRIPT_DIR/templates/project-intake.md" PROJECT_INTAKE.md

  # Generate phase state tracking.
  # BL-073: `review_gate_enforced` is the grandfather cutover for the
  # track-aware Phase 3→4 review-manifest gate. init.sh stamps it `true`
  # at creation, so every project CREATED after BL-073 ships is subject to
  # the track-aware FAIL (see scripts/check-phase-gate.sh review-manifest
  # block). Projects created BEFORE BL-073 lack the field entirely — the
  # gate reads its absence as "grandfathered" and keeps the legacy
  # WARN-only behavior, so a pre-existing project is never retroactively
  # blocked. upgrade-project.sh re-stamps it on any tier advance.
  print_info "Generating phase state..."
  mkdir -p .claude
  local poc_json="null"
  [ -n "$POC_MODE" ] && poc_json="\"$POC_MODE\""
  cat > .claude/phase-state.json << PHEOF
{
  "project": "$PROJECT_NAME",
  "framework_version": "1.0",
  "current_phase": 0,
  "track": "$TRACK",
  "deployment": "$DEPLOYMENT",
  "poc_mode": $poc_json,
  "compliance_ready": false,
  "review_gate_enforced": true,
  "gates": {
    "phase_0_to_1": null,
    "phase_1_to_2": null,
    "phase_2_to_3": null,
    "phase_3_to_4": null
  }
}
PHEOF

  # Store orchestrator source path for verify-install.sh remediation
  if command -v jq &>/dev/null; then
    jq -n --arg s "$SCRIPT_DIR" '{source_dir: $s}' > .claude/orchestrator-source.json
    print_ok "Orchestrator source path stored"
  fi

  # Generate initial build progress tracking
  cat > .claude/build-progress.json << BPEOF
{
  "features_completed": [],
  "features_since_last_test": 0,
  "features_since_last_health_check": 0,
  "test_interval": $TEST_INTERVAL,
  "last_test_session": null,
  "testing_required": false,
  "tester_count": 1,
  "bug_tracker": "github_issues",
  "sessions_completed": 0
}
BPEOF
  print_ok "Build progress tracking initialized (test interval: every $TEST_INTERVAL features)"

  # Generate process state file for enforcement
  cat > .claude/process-state.json << 'PSEOF'
{
  "build_loop": {
    "feature": null,
    "step": 0,
    "steps_completed": [],
    "started_at": null
  },
  "uat_session": {
    "session_id": null,
    "step": 0,
    "steps_completed": [],
    "started_at": null
  },
  "phase3_validation": {
    "steps_completed": [],
    "started_at": null
  },
  "phase4_release": {
    "steps_completed": [],
    "started_at": null
  },
  "phase2_init": {
    "steps_completed": [],
    "verified": false
  }
}
PSEOF

  # Generate tool usage tracking file
  # BL-233: this seed used to carry NO `mcp_requirements` object at all, so
  # `.mcp_requirements.qdrant_required // false` resolved to FALSE in every
  # generated project and every MCP requirement defaulted to OFF — a missing
  # key defaulting to the permissive answer, which is `## BL-221:`'s shape one
  # subsystem over. The requirements are seeded fail-CLOSED (true); the
  # SessionStart hook (scripts/session-test-gate-check.sh) re-derives them from
  # the MCP servers actually configured on the very first session, before an
  # agent can write anything, so a project with no MCP servers is not blocked —
  # it is asked the question honestly instead of being silently exempted.
  #
  # The outcome fields are seeded too, so a generated ledger has the same schema
  # session-mcp-gate.sh derives from. `*_called` are observability only; the
  # gate reads `*_succeeded`.
  cat > .claude/tool-usage.json << 'TUEOF'
{
  "session_id": null,
  "calls": [],
  "commits_since_last_context7": 0,
  "qdrant_find_called": false,
  "qdrant_find_succeeded": false,
  "qdrant_find_failed": 0,
  "qdrant_find_empty": false,
  "qdrant_find_empty_count": 0,
  "qdrant_store_called": false,
  "qdrant_store_succeeded": false,
  "context7_called": false,
  "context7_query_docs_succeeded": false,
  "context7_resolve_only_count": 0,
  "mcp_gate_satisfied": false,
  "mcp_requirements": {
    "qdrant_required": true,
    "context7_required": true,
    "additional_required": []
  }
}
TUEOF

  # Write tool-preferences.json (from resolver output stored earlier)
  if [ -n "${RESOLVER_OUTPUT:-}" ]; then
    write_tool_preferences "$RESOLVER_OUTPUT" "$RESOLVER_DEV_OS" "$PROJECT_DIR"
    print_ok "Tool preferences written to .claude/tool-preferences.json"
  fi

  # Configure Qdrant MCP with per-project collection (isolates semantic memory)
  # If Qdrant container is running but MCP isn't registered yet, register it now.
  # Then write a project-local override using the project name as the collection.
  # BL-234, caller 3 of 4 — the one caller that genuinely wants the CONFIG READ,
  # so it calls `is_qdrant_mcp_entry_present` and says so. The question here is
  # "should this project get its own collection name written down?", and the
  # answer does not depend on whether the container happens to be up right now:
  # the override is harmless while the server is down and correct the moment it
  # starts. Gating it on reachability would leave a properly configured project
  # permanently pointed at the wrong collection because a container was stopped
  # during init — a real regression in exchange for no safety.
  # Direction on "cannot tell" is therefore PERMISSIVE, and it is the only
  # caller where that is the safe direction.
  if command -v jq &>/dev/null; then
    local _qd_global=false
    if is_qdrant_mcp_entry_present; then
      _qd_global=true
    elif is_qdrant_container_running && command -v uvx &>/dev/null; then
      print_info "Registering Qdrant MCP server..."
      if register_qdrant_mcp; then
        print_ok "Qdrant MCP registered"
        _qd_global=true
      fi
    fi

    if [ "$_qd_global" = true ]; then
      cat > .claude/settings.local.json << QDEOF
{
  "mcpServers": {
    "qdrant": {
      "command": "uvx",
      "args": [
        "mcp-server-qdrant",
        "--qdrant-url", "http://localhost:6333",
        "--collection-name", "$PROJECT_NAME"
      ]
    }
  }
}
QDEOF
      print_ok "Qdrant MCP configured with project-specific collection: $PROJECT_NAME"

      # BL-233-WPB-MANIFEST-DECL: record the requirement where a CLONE can see it.
      # settings.local.json above cannot carry this: Claude Code adds that file
      # to the user's global git excludes by design, so it never leaves this
      # machine. check-phase-gate.sh's accumulation gate asks git whether the
      # declaring file is tracked, and .claude/manifest.json is the one that is.
      # Without this line the gate is correct here and inert on CI.
      if [ -f .claude/manifest.json ]; then
        if jq '.mcp = ((.mcp // {}) | .qdrant_required = true)' .claude/manifest.json \
             > .claude/manifest.json.tmp 2>/dev/null; then
          mv .claude/manifest.json.tmp .claude/manifest.json
          print_ok "Qdrant accumulation requirement recorded in .claude/manifest.json (survives a clone)"
        else
          rm -f .claude/manifest.json.tmp
          print_warn "Could not record mcp.qdrant_required in .claude/manifest.json — the phase-gate accumulation check will not fire in a fresh clone until it is added."
        fi
      else
        print_warn "No .claude/manifest.json to record mcp.qdrant_required in — the phase-gate accumulation check will not fire in a fresh clone until it is added."
      fi
    fi
  fi

  # Generate CLAUDE.md
  print_info "Generating CLAUDE.md..."
  generate_claude_md

  # Generate Approval Log
  print_info "Generating APPROVAL_LOG.md..."
  generate_approval_log

  # Generate .gitignore
  print_info "Generating .gitignore..."
  generate_gitignore

  # Generate CI pipeline (language-specific)
  print_info "Generating CI pipeline..."
  generate_ci

  # Generate release pipeline (platform-specific)
  print_info "Generating release pipeline..."
  generate_release

  # Install fallback pre-commit hook
  # This provides a baseline enforcement floor (secret detection + test co-location)
  # independent of whether the Development Guardrails clone succeeded.
  # If the Development Guardrails are installed and activate their own hooks, those
  # will provide deeper coverage. This hook remains as the safety net.
  print_info "Installing pre-commit hook..."
  install_precommit_hook

  # --- Atomic initial-state preparation (code-init-sh-6) ---
  # Pre-fix, BL-030 state files (manifest enforcement_level/deployment/poc_mode,
  # bypass-audit.json init row, filesystem gate) and the host-manifest seed
  # (host/mode/remote_url) were written AFTER the initial git commit. The chore-
  # init commit captured none of them, leaving a half-initialized state on every
  # init (especially severe on create_and_protect_remote failure, since BL-030
  # writes happened unconditionally on top of the failed-remote state).
  #
  # Lay everything down BEFORE the initial commit so a single atomic commit
  # captures the entire framework-managed state. Post-remote writes (remote_url
  # update, attestation, phase2_init steps) are captured by finalize_init_commit
  # below as a second commit when present.
  prepare_initial_state_for_commit

  git add -A
  # Skip hooks for the initial commit — template files trigger false positives
  # in Semgrep/gitleaks. Hooks will enforce on all subsequent commits.
  git commit -q --no-verify -m "chore: initialize Solo Orchestrator project

Project: $PROJECT_NAME
Platform: $PLATFORM
Track: $TRACK
Framework: Solo Orchestrator v1.0"

  # Refresh the BL-030 detection baseline to the chore-init commit. The file
  # is gitignored (templates/generated/gitignore-base.tmpl), so updating it
  # post-commit does NOT dirty the working tree.
  ( git rev-parse HEAD 2>/dev/null > .claude/last-checked-commit.txt ) || true

  # BL-323-SCAFFOLD-RECORD: record the scaffold commit, so the scaffold push (here
  # or by check-gate.sh --repair) can take the review check's attested escape for
  # it and for nothing else (`# BL-323-SCAFFOLD-ONLY`, scripts/lib/phase2-state.sh).
  # shellcheck disable=SC1090
  source "$SCRIPT_DIR/scripts/lib/phase2-state.sh"
  if [ "$SCAFFOLD_DIR_FRESH" = true ]; then
    _phase2_record_scaffold \
      || print_warn "Could not record the scaffold commit — its push will need a review on record, like any other push."
  else
    print_info "The project directory already held files or history, so the first push is treated as ordinary work: the pre-push review check will want a review on record."
  fi

  # --- Host-aware repo creation (spec 2026-04-21 host-aware repo gate) ---
  # Reads git_host + repo_visibility from intake-progress.json (set by
  # intake-wizard.sh). If absent, prompts inline. Creates remote, registers
  # origin, pushes initial commit, configures branch protection, verifies.
  # Writes host/mode/remote_url to .claude/manifest.json.
  #
  # UAT 2026-04-25 fix (U-B): if remote creation fails (push to fake URL,
  # missing CLI, API 403, etc.) DO NOT abort init.sh via set -e. Continue
  # to verify-install + print_next_steps so the project is still usable
  # and the orchestrator gets clear remediation guidance via check-gate.sh.
  if ! create_and_protect_remote; then
    echo ""
    print_warn "Remote setup did not complete cleanly."
    print_info "Project files are in place; remote push/protection is the gap."
    print_info "Remediate when ready:"
    print_info "  scripts/check-gate.sh --backfill-host    # if .claude/manifest.json lacks 'host'"
    print_info "  scripts/check-gate.sh --repair           # to re-create remote and protection"
    print_info "  scripts/check-gate.sh --preflight        # to verify the remote is correctly set up"
    echo ""
    # BL-064: record the host-setup failure so main()'s exit-time check
    # prints "Setup INCOMPLETE" instead of "Setup Complete" and returns
    # non-zero. Without this, the print_fail lines emitted inside
    # create_and_protect_remote would be silently absorbed by `if !` and
    # the operator would see rc=0 + a success banner. The summary cites
    # the phase rather than each individual [FAIL] message — the lines
    # themselves are already on stdout above; the summary's job is to
    # surface that at least one phase failed so an operator scanning only
    # the tail of the log still sees the gap.
    INIT_HOST_FAILURE=true
    record_init_failure "Host repo setup (create_and_protect_remote) — see [FAIL] lines above; remediate with scripts/check-gate.sh --repair"
  fi

  # If create_and_protect_remote wrote new state (manifest.remote_url update,
  # attestation, phase2_init.steps_completed), commit it as a second "finalize"
  # commit so the working tree stays clean. No-op when nothing changed (e.g.
  # --no-remote-creation, which set remote_url during prepare_initial_state).
  finalize_init_commit

  echo ""
  print_ok "Project created at $PROJECT_DIR"
}

# ================================================================
# Host-Aware Repo Creation (spec 2026-04-21)
# ================================================================
create_and_protect_remote() {
  # Host/visibility/mode are pre-resolved by prepare_initial_state_for_commit
  # and exported as _RESOLVED_HOST / _RESOLVED_VISIBILITY / _RESOLVED_MODE so
  # the manifest can be written BEFORE the chore-init commit. We use those
  # values here (the manifest.host/manifest.mode are already in HEAD).
  local host="$_RESOLVED_HOST"
  local visibility="$_RESOLVED_VISIBILITY"
  local mode="$_RESOLVED_MODE"

  # Audit finding specs-plans-host-aware-2: write phase2_init.steps_completed
  # INCREMENTALLY after each successful host_ call so a mid-flight failure
  # leaves accurate partial state for scripts/check-gate.sh --repair to
  # consult (see check-gate.sh::cmd_repair). The four named steps in order:
  #   remote_repo_created          — after host_create_repo + register
  #   pushed_initial               — after host_push_initial
  #   branch_protection_configured — after host_configure_protection (or attestation)
  #   branch_protection_verified   — after host_verify_protection passes
  #
  # PR #97 verifier follow-up: _record_phase2_step lives in
  # scripts/lib/phase2-state.sh so check-gate.sh::cmd_repair writes through
  # the same helper after a successful resume step (the original inner-
  # function placement made it invisible to check-gate.sh).
  # shellcheck disable=SC1090
  source "$SCRIPT_DIR/scripts/lib/phase2-state.sh"

  # T2-B: --no-remote-creation skips the host API entirely so UAT/CI runs do
  # not contaminate the user's GitHub/GitLab/Bitbucket account. Manifest already
  # has host + mode from the T2-C block above; record empty remote_url and
  # tell the user how to attach a remote later.
  if [ "${NO_REMOTE_CREATION:-false}" = true ]; then
    print_step "Skipping remote creation (--no-remote-creation)"
    print_info "No remote will be created on $host."
    print_info "Project files are scaffolded; .claude/manifest.json records host='$host', mode='$mode'."
    print_info "When ready, attach a remote and apply protection with:"
    print_info "  scripts/check-gate.sh --repair"
    jq --arg u "" '.remote_url = $u' .claude/manifest.json > .claude/manifest.json.tmp \
       && mv .claude/manifest.json.tmp .claude/manifest.json
    return 0
  fi

  print_step "Creating git repository on $host"

  local remote_url=""
  if [ "$host" = "other" ]; then
    # URL-paste path — no CLI, no API verification.
    # BL-016: prefer the non-interactive top-level REMOTE_URL when set.
    if [ -n "${REMOTE_URL:-}" ]; then
      remote_url="$REMOTE_URL"
    else
      read -rp "Paste the HTTPS clone URL of the remote repo you've created: " remote_url # lint-raw-read-prompt: allow init.sh interactive-only "other host" URL paste; gated by REMOTE_URL env-var fast-path at line 1952 above for non-interactive callers (BL-016)
    fi
    [ -z "$remote_url" ] && { print_fail "Remote URL required for 'other' host"; return 1; }
    git remote add origin "$remote_url"
    _record_phase2_step "remote_repo_created"

    # BL-024: record attestation BEFORE the push attempt. Attestation is a
    # forward-looking commitment ("I will configure protection on this remote")
    # — it does not depend on push success. Pre-fix, push happened first and
    # any push failure (corporate firewall, fake URL for testing, connectivity
    # blip) returned 1 before attestation was written, silently dropping the
    # operator's commitment.
    echo ""
    echo "Since 'other' host is not API-verifiable, attest branch protection:"
    echo "  - Force-push disabled on main"
    echo "  - Admins not exempt from rules"
    [ "$mode" = "org" ] && echo "  - PR reviews required (at least 1 approver)"
    local attest
    # BL-016: prefer non-interactive BRANCH_PROTECTION_ATTESTED when set.
    if [ "${BRANCH_PROTECTION_ATTESTED:-false}" = true ]; then
      attest="yes"
      print_info "Branch protection attested via --branch-protection-attested flag."
    else
      read -rp "Has branch protection been configured per the above? [type 'yes' to attest]: " attest # lint-raw-read-prompt: allow init.sh interactive-only attestation; gated by BRANCH_PROTECTION_ATTESTED env-var fast-path at line 1973 above for non-interactive callers (BL-016)
    fi
    [ "$attest" != "yes" ] && { print_fail "Attestation required — cannot proceed to Phase 0"; return 1; }
    # Record attestation in process-state.json (BEFORE push — see BL-024 above).
    mkdir -p .claude
    if [ ! -f .claude/process-state.json ]; then
      echo '{"phase2_init":{"steps_completed":[],"attestations":{}}}' > .claude/process-state.json
    fi
    jq --arg at "$(date -u +%FT%TZ)" \
       '.phase2_init.attestations.branch_protection = {attested_by: "orchestrator", at: $at}' \
       .claude/process-state.json > .claude/process-state.json.tmp \
       && mv .claude/process-state.json.tmp .claude/process-state.json
    # Attestation IS the verification step for 'other' host (manual contract).
    _record_phase2_step "branch_protection_configured"
    _record_phase2_step "branch_protection_verified"

    # Push happens AFTER attestation so a push failure cannot drop the
    # attestation (BL-024). The attestation we just wrote persists for
    # check-gate.sh --repair / --preflight to honor regardless of the
    # outcome below.
    #
    # BL-084: TIER-AWARE handling of a FAILED initial push on the
    # bring-your-own-host path. A prior draft made EVERY 'other'-host push
    # failure a silent success (return 0) — that re-opened the project's #1
    # defect class (BL-064 silent-success: init says "Setup Complete" while
    # the code was never uploaded). Instead we thread the needle on the actual
    # project TIER (deployment + poc_mode, via _bl084_tier_bypassable — NOT
    # `track`, which a sponsored/production project can carry as light):
    #
    #   • NON-bypassable tier (POC-Sponsored / Production — deployment=
    #     organizational OR poc_mode=sponsored_poc): a working remote is
    #     MANDATORY. A failed push is a hard failure — no local-only, no
    #     deferral, no flag helps. return 1 → the outer caller records an init
    #     failure → init prints "Setup INCOMPLETE" + exits 2.
    #
    #   • BYPASSABLE tier (Personal / POC-Personal — deployment=personal AND
    #     poc_mode≠sponsored_poc): the operator MAY proceed, but ONLY with an
    #     EXPLICIT, on-the-record acknowledgment of the risk (never a silent
    #     pass). Two acknowledged outcomes both exit 0:
    #       - --accept-local-only-risk : keep the project LOCAL (no remote),
    #         accept the data-loss risk. Recorded as local_only_acknowledged.
    #       - --defer-remote-push      : push manually later. Recorded as
    #         push_deferred_acknowledged — and the Phase 1→2 gate WILL block
    #         until the remote actually has the branch (check-phase-gate.sh
    #         BL-084 push-verification backstop).
    #     Absent a flag (non-interactive) or a "yes" (interactive), a
    #     bypassable-tier push failure is STILL a real failure (default = no
    #     silent success): print_fail + return 1.
    #
    # Eligibility is decided by _bl084_tier_bypassable (keyed on deployment +
    # poc_mode, NOT `track` — a sponsored/production project can carry
    # track=light non-interactively). The `# BL-084-TIER-GATE` marker below is
    # a mutation-proof target: removing the non-bypassable hard-fail branch
    # flips the Sponsored/Production hard-fail tests RED; reverting
    # _bl084_tier_bypassable to trust `track` flips the sponsored/production
    # `--track light` bypass tests RED.
    #
    # BL-323: the push goes through _phase2_push_scaffold — the pre-push review
    # gate is already installed, so the scaffold takes its attested escape, and
    # neither attempt's error is discarded (`# BL-323-SCAFFOLD-ATTEST`).
    if ! _phase2_push_scaffold git push -u origin; then
      if ! _bl084_tier_bypassable; then  # BL-084-TIER-GATE
        # NON-bypassable tier (POC-Sponsored / Production).
        print_fail "Push failed — a working remote is MANDATORY for POC-Sponsored / Production (organizational or sponsored_poc) projects. Local-only and deferred-push are NOT permitted for this tier."  # lint-fail-emit-exit-status: allow BL-084 sponsored/production hard-fail — the `return 1` below (after 2 remediation-hint lines) propagates to record_init_failure + non-zero exit
        print_info "Create/repair the remote and re-run, or remediate with:"
        print_info "  scripts/check-gate.sh --repair     # re-attempt push + verify protection"
        return 1
      else
        # BYPASSABLE tier (Personal / POC-Personal).
        if [ "${ACCEPT_LOCAL_ONLY_RISK:-false}" = true ]; then
          print_warn "Push failed — proceeding LOCAL-ONLY at your explicit request (--accept-local-only-risk)."
          print_warn "DATA-LOSS RISK: this project has NO remote. A lost/failed disk loses ALL work. You accepted this."
          _record_remote_ack "local_only_acknowledged" "initial push to '$remote_url' failed; operator accepts local-only operation and the data-loss risk"
          # Legitimate operator choice, on the record — NOT a masked failure.
          # Deliberately do NOT record pushed_initial (no push happened).
        elif [ "${DEFER_REMOTE_PUSH:-false}" = true ]; then
          print_warn "Push failed — DEFERRING the push at your explicit request (--defer-remote-push)."
          print_warn "You MUST push before advancing Phase 1→2 — the gate WILL block you until the remote has the branch."
          # BL-323-REMEDY-DEFER: a plain `git push` meets the pre-push review check
          # with no review on record; --repair pushes the scaffold the way init does.
          print_info "  scripts/check-gate.sh --repair     # pushes the scaffold, then verify with:"
          print_info "  scripts/check-gate.sh --preflight"
          _record_remote_ack "push_deferred_acknowledged" "initial push to '$remote_url' failed; operator will push manually before Phase 1→2"
          # Deferral is on the record — init may exit 0, but the Phase 1→2
          # gate enforces the eventual push. Do NOT record pushed_initial.
        elif [ "$NON_INTERACTIVE" != true ]; then
          # Interactive bypassable-tier: prompt, default = do NOT proceed.
          echo ""
          print_warn "Push to the remote failed (URL may be wrong, repo not yet created, or a proxy blocked it)."
          echo "  This is a REAL failure. This is a Personal / POC-Personal project, so you MAY proceed anyway — at your own risk:"
          echo "    [l] local-only  — keep the project LOCAL forever, accept DATA-LOSS risk"
          echo "    [d] defer       — push manually later (the Phase 1→2 gate will block until you do)"
          echo "    [N] abort       — treat as a failure (default)"
          local _push_choice
          read -rp "Proceed anyway? [l/d/N]: " _push_choice # lint-raw-read-prompt: allow init.sh interactive-only bypassable-tier push-failure escape prompt; non-interactive callers use --accept-local-only-risk / --defer-remote-push (gated by NON_INTERACTIVE check above)
          case "$_push_choice" in
            l|L)
              print_warn "Proceeding LOCAL-ONLY — DATA-LOSS RISK accepted."
              _record_remote_ack "local_only_acknowledged" "initial push to '$remote_url' failed; operator accepts local-only operation and the data-loss risk (interactive)"
              ;;
            d|D)
              print_warn "DEFERRING the push — the Phase 1→2 gate will block until the remote has the branch."
              _record_remote_ack "push_deferred_acknowledged" "initial push to '$remote_url' failed; operator will push manually before Phase 1→2 (interactive)"
              ;;
            *)
              print_fail "Push failed — verify URL and credentials (no acknowledged escape chosen)."
              return 1
              ;;
          esac
        else
          # Non-interactive bypassable-tier with NO escape flag: real failure.
          print_fail "Push failed — verify URL and credentials."  # lint-fail-emit-exit-status: allow BL-084 bypassable-tier default failure — the `return 1` below (after 3 escape-flag-hint lines) propagates to record_init_failure + non-zero exit
          print_info "This is a real failure. To proceed anyway (Personal / POC-Personal only), re-run with ONE of:"
          print_info "  --accept-local-only-risk   # keep the project local, accept the data-loss risk"
          print_info "  --defer-remote-push        # push manually later (Phase 1→2 gate blocks until you do)"
          return 1
        fi
      fi
    else
      _record_phase2_step "pushed_initial"
    fi
  else
    # First-class host: dispatcher + driver
    # shellcheck disable=SC1090
    source "$SCRIPT_DIR/scripts/lib/host.sh"
    source "$SCRIPT_DIR/scripts/host-drivers/$host.sh"

    host_require_cli || { print_fail "Host CLI prerequisite failed — see messages above"; return 1; }

    print_info "Creating $visibility repo '$PROJECT_NAME' on $host..."
    remote_url=$(host_create_repo "$PROJECT_NAME" "$visibility") || { print_fail "Repo creation failed"; return 1; }
    print_ok "Remote created at $remote_url"

    host_register_remote "$remote_url"
    _record_phase2_step "remote_repo_created"

    print_info "Pushing initial commit..."
    # main, then master; through the review gate's attested escape, with neither
    # attempt silenced (`# BL-323-SCAFFOLD-ATTEST`, scripts/lib/phase2-state.sh).
    _phase2_push_scaffold host_push_initial || { print_fail "Push failed — $remote_url exists but empty"; return 1; }
    _record_phase2_step "pushed_initial"

    print_info "Configuring branch protection ($mode mode)..."
    # BL-002 / BL-031 / BL-032: exit codes 3 and 4 are both host-agnostic
    # "expected partial failure — attestation fallback is appropriate"
    # signals. The github driver returns 3 on free-tier 403; the gitlab
    # driver returns 3 on a generic approvals PUT failure and 4 on the
    # specific Premium-only failure (BL-032 / code-host-gitlab-8). Both
    # route to the same attestation flow — the driver itself emits host-
    # specific remediation on stderr BEFORE this block runs, so we echo a
    # host-agnostic summary and defer detail to the driver (BL-031).
    #
    # BL-032 proactive attestation: when --approvals-attested is set (or
    # the SOLO_APPROVALS_ATTESTED=1 env var is exported by an outer
    # harness), the gitlab driver skips the approvals PUT entirely and
    # emits a WARN pointing operators at Settings > Merge requests.
    # host_configure_protection returns 0, so we take the success branch
    # below and record the `gitlab_free_tier_approvals` reason separately.
    if [ "${APPROVALS_ATTESTED:-false}" = true ]; then
      export SOLO_APPROVALS_ATTESTED=1
    fi
    local _hcp_rc=0
    host_configure_protection main "$mode" || _hcp_rc=$?
    if [ "$_hcp_rc" -ne 0 ] && [ "$_hcp_rc" -ne 3 ] && [ "$_hcp_rc" -ne 4 ]; then
      _hcp_rc=0
      host_configure_protection master "$mode" || _hcp_rc=$?
    fi

    if [ "$_hcp_rc" -eq 3 ] || [ "$_hcp_rc" -eq 4 ]; then
      print_warn "Branch protection unavailable via standard API on this $host repo."
      print_info "Falling back to attestation flow — see $host driver remediation message above."
      local attest
      if [ "${BRANCH_PROTECTION_ATTESTED:-false}" = true ]; then
        attest="yes"
        print_info "Branch protection attested via --branch-protection-attested flag."
      else
        read -rp "Attest that protection will be enforced manually? [type 'yes' to attest]: " attest # lint-raw-read-prompt: allow init.sh interactive-only attestation (manual-enforcement branch); gated by BRANCH_PROTECTION_ATTESTED env-var fast-path at line 2038 above for non-interactive callers (BL-016)
      fi
      [ "$attest" != "yes" ] && { print_fail "Attestation required — cannot proceed (see $host driver remediation above)"; return 1; }
      # Record attestation with the github_free_tier reason so check-gate.sh
      # --preflight skips the API verify. The reason string is retained for
      # backward compat with check-gate.sh and tests/test-check-gate.sh::T5;
      # broadening the reason taxonomy is out of scope for BL-031 (UX-only
      # fix). Downstream code reads the reason as a "skip API verify" sentinel
      # regardless of host, so the wording is harmless for non-github paths.
      mkdir -p .claude
      if [ ! -f .claude/process-state.json ]; then
        echo '{"phase2_init":{"steps_completed":[],"attestations":{}}}' > .claude/process-state.json
      fi
      jq --arg at "$(date -u +%FT%TZ)" \
         '.phase2_init.attestations.branch_protection = {attested_by: "orchestrator", at: $at, reason: "github_free_tier"}' \
         .claude/process-state.json > .claude/process-state.json.tmp \
         && mv .claude/process-state.json.tmp .claude/process-state.json
      print_ok "Partial-protection attestation recorded — check-gate.sh --preflight will honor it."
      # Tier-limited attestation IS the configured + verified state for this host
      # (per spec category 6 / BL-002). Record both steps so --repair short-circuits.
      _record_phase2_step "branch_protection_configured"
      _record_phase2_step "branch_protection_verified"
    elif [ "$_hcp_rc" -ne 0 ]; then
      print_fail "Protection config failed — run 'scripts/check-gate.sh --repair' after troubleshooting"
      return 1
    else
      _record_phase2_step "branch_protection_configured"
      # BL-032 proactive path: when the operator pre-attested with
      # --approvals-attested AND we're on gitlab in org mode, the driver
      # took the SOLO_APPROVALS_ATTESTED shortcircuit (skipped the
      # approvals PUT + emitted a WARN). Record the
      # `gitlab_free_tier_approvals` attestation so check-gate.sh +
      # check-phase-gate.sh honor it as the gate-pass. The
      # host_verify_protection call below would still succeed on gitlab
      # for the protected_branches half of the config, but the
      # attestation IS the load-bearing gate on the approvals half —
      # match the reactive-path discipline.
      if [ "${APPROVALS_ATTESTED:-false}" = true ] && [ "$host" = "gitlab" ] && [ "$mode" = "org" ]; then
        mkdir -p .claude
        if [ ! -f .claude/process-state.json ]; then
          echo '{"phase2_init":{"steps_completed":[],"attestations":{}}}' > .claude/process-state.json
        fi
        jq --arg at "$(date -u +%FT%TZ)" \
           '.phase2_init.attestations.branch_protection = {attested_by: "orchestrator", at: $at, reason: "gitlab_free_tier_approvals"}' \
           .claude/process-state.json > .claude/process-state.json.tmp \
           && mv .claude/process-state.json.tmp .claude/process-state.json
        print_ok "GitLab Free tier approvals attestation recorded (reason: gitlab_free_tier_approvals) — check-gate.sh --preflight will honor it."
      fi
      print_info "Verifying protection..."
      if ! host_verify_protection main "$mode" 2>/dev/null && ! host_verify_protection master "$mode"; then
        # Retry once for API lag
        sleep 10
        if ! host_verify_protection main "$mode" 2>/dev/null && ! host_verify_protection master "$mode"; then
          print_fail "Verification failed — run 'scripts/check-gate.sh --repair'"
          return 1
        fi
      fi
      print_ok "Protection verified for $mode mode"
      _record_phase2_step "branch_protection_verified"
    fi
  fi

  # Write host + mode + remote_url to .claude/manifest.json (create if absent)
  mkdir -p .claude
  if [ -f .claude/manifest.json ]; then
    jq --arg h "$host" --arg m "$mode" --arg u "$remote_url" \
       '.host = $h | .mode = $m | .remote_url = $u' \
       .claude/manifest.json > .claude/manifest.json.tmp \
       && mv .claude/manifest.json.tmp .claude/manifest.json
  else
    cat > .claude/manifest.json <<MANIFESTEOF
{"host": "$host", "mode": "$mode", "remote_url": "$remote_url"}
MANIFESTEOF
  fi

  # BL-099 / BL-110: the soloFrameworkCommit birth-stamp used to live HERE
  # (remote path only) — which left every --no-remote-creation scaffold born
  # with NO pin (BL-110: the anchor of the Currency System absent on the
  # blessed hermetic flow). The stamp now lives at the UNIVERSAL manifest-seed
  # site in prepare_initial_state_for_commit (# BL-110-PIN-UNIVERSAL), which
  # runs on EVERY path before this function — by the time this branch
  # executes, the pin is already present. Nothing to do here.

  # Trailing dedup pass. The named steps (remote_repo_created, pushed_initial,
  # branch_protection_configured, branch_protection_verified) are now written
  # incrementally above via _record_phase2_step after each successful host_
  # call. The single batched write that used to live here was the spec drift
  # closed by audit finding specs-plans-host-aware-2 — it left no
  # intermediate state for scripts/check-gate.sh --repair to resume from.
  if [ ! -f .claude/process-state.json ]; then
    echo '{"phase2_init":{"steps_completed":[]}}' > .claude/process-state.json
  fi
  jq '.phase2_init.steps_completed = ((.phase2_init.steps_completed // []) | unique)' \
     .claude/process-state.json > .claude/process-state.json.tmp \
     && mv .claude/process-state.json.tmp .claude/process-state.json
}

# ================================================================
# Pre-Commit Hook (Fallback Enforcement)
# ================================================================
install_precommit_hook() {
  mkdir -p .git/hooks

  # BL-099: the fallback pre-commit hook body is generated by the shared
  # soif_write_precommit_hook (scripts/lib/hook-templates.sh) so init.sh and
  # scripts/upgrade-project.sh --sync-framework emit byte-identical hooks. The
  # language->test-pattern table also lives there (soif_lang_test_pattern).
  local test_pattern
  test_pattern="$(soif_lang_test_pattern "$LANGUAGE")"

  soif_write_precommit_hook ".git/hooks/pre-commit"
  print_ok "Pre-commit hook installed (gitleaks + Semgrep + schema migration checks)"

  # THE REVIEW GATE IS A PRE-PUSH HOOK, and the boundary is the decision.
  # Karl, 2026-08-23: the adversarial review is mandatory before code leaves the
  # machine. Not before each COMMIT — three reasons, and the first is decisive.
  # A git hook is a shell script and cannot invoke a model-driven reviewer (the
  # brownfield evaluators hit the same wall); measured reviews run 11-39 minutes
  # against commits that land every few minutes, which is `## BL-149:`'s
  # deleted-gate shape exactly; and the model this gate specifies is slow by
  # design. Push is where the cost is affordable and the check has teeth.
  #
  # The hook is a thin delegator on purpose: the logic lives in a shipped,
  # testable script rather than in a heredoc nobody can run in isolation.
  # `-f` is FALSE for a dangling symlink, so the never-clobber promise wrote
  # THROUGH the link and created a file at the far end — `# BL-145`'s class, in
  # the arm that advertises never clobbering. `-e` plus `-L` covers both.
  if [ ! -e ".git/hooks/pre-push" ] && [ ! -L ".git/hooks/pre-push" ]; then
    # BL-243-HOOK-TEMPLATE: emitted from the ONE owner of hook bodies, not a
    # second copy here. A heredoc-only body is how this repo's own hand-installed
    # hook became a silent stale version while the shipped one was loud.
    soif_write_prepush_hook ".git/hooks/pre-push"
    print_ok "Pre-push review gate installed (scripts/check-pr-review.sh)"
  else
    # BL-243-INSTALL-SKIP-LOUD: never clobber a hook the operator wrote —
    # but never skip in silence either. Before this arm, a project whose
    # pre-push hook predated the framework got NO review gate and NO sentence
    # saying so, which is the same silent-omission class the gate exists to end.
    print_warn "Existing .git/hooks/pre-push left untouched — the review gate was NOT installed."
    print_warn "  To enable it — # BL-243-APPEND-RECIPE, SYNC SIBLINGS (upgrade-project.sh,"
    print_warn "  verify-install.sh); one owner, do not retype the block here:"
    print_warn "    Run: bash scripts/print-prepush-recipe.sh — paste its output at the TOP of that hook. Your own hook body needs NO edits: the block captures git's ref list once, gives it to the gate, and re-feeds the original list to everything below it. Position is what makes it correct, so it is safe whatever your hook does with stdin."
    print_warn "    if [ -x scripts/check-pr-review.sh ]; then if ! bash scripts/check-pr-review.sh --from-hook; then exit 1; fi; else echo '[WARN] pre-push: review gate script missing or not executable — PUSHING UNGATED.' >&2; fi"
    print_warn "  If your hook reads ANY of the ref list from stdin — even a single \`read\` —"
    print_warn "  the line above checks the WRONG commit, and a partial read gets NO warning."
    print_warn "  git's own pre-push.sample reads the list, so it needs the capture-and-replay"
    print_warn "  recipe on \`## BL-243:\`, not just the append."
  fi

  # BL-072 Phase C2 + BL-107: install the tier-keyed TDD-ordering gate as a
  # COMMIT-MSG hook -- the only git-hook point where .git/COMMIT_EDITMSG holds
  # the CURRENT commit message (a pre-commit hook sees a stale message) and the
  # staged index is intact.
  #
  # BL-107-UNIVERSAL-INSTALL: installed for EVERY language. It used to be
  # skipped when soif_lang_test_pattern was empty (rust, `other`) — which
  # silently left two whole language axes with NO TDD gate and NO BL-006
  # message check, including on organizational/sponsored tiers where the docs
  # advertise the block as non-bypassable. The gate's classifier is
  # language-agnostic (tests/ trees + a cross-language filename table), and
  # inline Rust tests are seen by the # BL-107-RUST-INLINE-TESTS content probe
  # in pre-commit-gate.sh — so universal install is both safe and owed.
  install_tdd_commit_msg_hook
  case "$LANGUAGE" in
    rust)
      print_info "TDD gate note (rust): inline #[test]/#[cfg(test)] additions in staged .rs diffs count as tests (content probe); tests/-tree files and *_test.rs count by path." ;;
    *)
      if [ -z "$test_pattern" ]; then
        print_info "TDD gate note (${LANGUAGE:-unknown}): no language-specific test-file convention — the gate uses the generic conventions (tests/ trees + common test-file names). Name your tests accordingly or they will not be recognized."
      fi ;;
  esac
}

# install_tdd_commit_msg_hook — idempotently add a managed block to
# .git/hooks/commit-msg that delegates to the framework gate's two message-scoped
# commit-msg enforcers (`pre-commit-gate.sh --terminal-mode --tdd-only`): the
# tier-keyed TDD-ordering gate (BL-072 C2) AND the BL-006 Build-Loop
# commit-message check (BL-010) — the latter extends BL-006 to editor-opened /
# human-terminal commits, which the AI-only PreToolUse hook cannot reach. A
# non-zero exit aborts the commit. Composes with an existing commit-msg hook via
# a marked block; graceful no-op if the gate script is absent at commit time.
install_tdd_commit_msg_hook() {
  local hook=".git/hooks/commit-msg"
  # BL-099: markers + block body come from the shared hook-templates lib
  # (SOIF_TDD_OPEN / soif_emit_tdd_commitmsg_block) so init.sh and the sync
  # path stay byte-identical. Emission is unchanged from the pre-refactor
  # inline `{ echo ""; echo "$mark_open"; ... }` — proven byte-for-byte.
  mkdir -p .git/hooks
  if [ ! -f "$hook" ]; then
    printf '%s\n' '#!/usr/bin/env bash' > "$hook"
  fi
  if grep -qF "$SOIF_TDD_OPEN" "$hook" 2>/dev/null; then
    chmod +x "$hook"
    print_ok "TDD ordering gate already present in commit-msg hook (idempotent)"
    return 0
  fi
  soif_emit_tdd_commitmsg_block >> "$hook"
  chmod +x "$hook"
  print_ok "TDD ordering gate installed (commit-msg hook, tier-keyed hard block)"
}

# ================================================================
# Template Generators
# ================================================================
generate_claude_md() {
  # BL-109 S3 / BL-101: render via the shared parameterized generator (the exact
  # former inline sed + organizational-append body now lives in
  # scripts/lib/render-project-docs.sh). Byte-identical on identical inputs; the
  # Currency System's plan-time three-way merge re-renders through the SAME
  # function so template improvements land without placeholder injection.
  soif_render_claude_md "$SCRIPT_DIR/templates/generated/claude-md.tmpl" CLAUDE.md \
    "$PROJECT_NAME" "$PROJECT_DESCRIPTION" "$PLATFORM" "$TRACK" "$LANGUAGE" \
    "$TEST_INTERVAL" "$DEPLOYMENT"

  # BL-109-CURRENCY: capture the A1 render base for CLAUDE.md HERE — at the end of
  # its render (sed substitution + the conditional organizational append) — so the
  # output sha is the render-time truth, never a post-hoc hash (a MAJOR per the
  # verify focus). {template sha, rendered-output sha}.
  soif_currency_record_render_base A1 CLAUDE.md \
    "$SCRIPT_DIR/templates/generated/claude-md.tmpl" CLAUDE.md

  # `## BL-312:` the TL;DR Mode section, only when the mode is on — AFTER the
  # render base is captured, on purpose: the section is this project's choice,
  # not template content, so the Currency System's three-way merge carries it
  # as the project's own trailing text and reconfigure-project.sh can take it
  # out again byte for byte.
  if [ "$TLDR_MODE" = true ]; then
    soif_tldr_apply_claude_md CLAUDE.md on || print_warn "TL;DR mode is on, but its section could not be added to CLAUDE.md; to add it: bash scripts/reconfigure-project.sh --tldr-mode on"   # BL-312-INIT-CLAUDE-MD
  fi
}

generate_approval_log() {
  local today
  today=$(date +%Y-%m-%d)

  # `## BL-255:` — the project name is operator text (the interactive path is
  # tr-normalised only) and is escaped for the replacement position.
  if [ "$DEPLOYMENT" = "organizational" ]; then
    sed -e "s|__PROJECT_NAME__|$(soif_sed_repl_esc "$PROJECT_NAME" "|")|g" \
        -e "s|__TODAY__|$today|g" \
        "$SCRIPT_DIR/templates/generated/approval-log-org.tmpl" > APPROVAL_LOG.md
  else
    sed -e "s|__PROJECT_NAME__|$(soif_sed_repl_esc "$PROJECT_NAME" "|")|g" \
        -e "s|__TODAY__|$today|g" \
        "$SCRIPT_DIR/templates/generated/approval-log-personal.tmpl" > APPROVAL_LOG.md
  fi
}

generate_gitignore() {
  cp "$SCRIPT_DIR/templates/generated/gitignore-base.tmpl" .gitignore

  # BL-109 S2 (Currency System, Layer 1): the session-start freshness detector's
  # atomic cache (snooze store + warm-cache marker). Operational state, never
  # project content — invariant I7 confines detection's only project-tree write
  # to `.claude/cache/`, which must therefore be gitignored so it never dirties
  # the tree or shows up as a diff.
  cat >> .gitignore << 'CACHEEOF'

# BL-109 freshness detector cache (session-start Currency System state)
.claude/cache/
CACHEEOF

  # Add platform-specific ignores
  case "$PLATFORM" in
    desktop)
      cat >> .gitignore << 'DEOF'

# Desktop build artifacts
src-tauri/target/
release/
*.exe
*.dmg
*.AppImage
*.deb
*.msi
DEOF
      ;;
    mobile)
      cat >> .gitignore << 'MEOF'

# Mobile
ios/Pods/
*.ipa
*.apk
*.aab
android/.gradle/
android/app/build/
MEOF
      ;;
  esac

  # Add language-specific ignores
  case "$LANGUAGE" in
    python)
      cat >> .gitignore << 'PYEOF'

# Python
venv/
*.pyc
__pycache__/
.mypy_cache/
.pytest_cache/
*.egg-info/
dist/
build/
PYEOF
      ;;
    rust)
      cat >> .gitignore << 'RSEOF'

# Rust
target/
# Note: Keep Cargo.lock for binary applications. Remove from .gitignore
# if this is a library crate (libraries should not commit Cargo.lock).
RSEOF
      ;;
    csharp)
      cat >> .gitignore << 'CSEOF'

# C# / .NET
bin/
obj/
*.user
*.suo
*.userosscache
*.sln.docstates
packages/
*.nupkg
project.lock.json
TestResults/
CSEOF
      ;;
    kotlin|java)
      cat >> .gitignore << 'JVEOF'

# Kotlin / Java (Gradle)
.gradle/
build/
!gradle/wrapper/gradle-wrapper.jar
local.properties
*.class
*.jar
*.war
JVEOF
      ;;
    go)
      cat >> .gitignore << 'GOEOF'

# Go
vendor/
*.exe
*.test
*.out
GOEOF
      ;;
    dart)
      cat >> .gitignore << 'DTEOF'

# Dart / Flutter
.dart_tool/
.packages
.pub-cache/
.pub/
build/
*.dart.js
*.dart.js.map
# Note: Commit pubspec.lock for application projects (reproducible builds).
# Add pubspec.lock to .gitignore only for library/plugin packages.
DTEOF
      ;;
    swift)
      cat >> .gitignore << 'SWEOF'

# Swift
.build/
.swiftpm/
*.xcodeproj/xcuserdata/
*.xcworkspace/xcuserdata/
DerivedData/
*.ipa
*.dSYM.zip
*.dSYM
Pods/
# Note: Commit Package.resolved for application projects (reproducible builds).
# Add Package.resolved to .gitignore only for library/framework packages.
SWEOF
      ;;
  esac

  # Solo Orchestrator logs
  cat >> .gitignore << 'SOEOF'

# Solo Orchestrator logs
.solo-orchestrator/
SOEOF
}

# ================================================================
# Release Pipeline Variables (language → build commands)
# ================================================================
get_release_vars() {
  case "$LANGUAGE" in
    typescript|javascript)
      RELEASE_SETUP_ACTION="actions/setup-node@820762786026740c76f36085b0efc47a31fe5020 # v7 (v7.0.0)"
      RELEASE_SETUP_VERSION_KEY="node-version"
      RELEASE_SETUP_VERSION_VALUE="'lts/*'"
      RELEASE_INSTALL_COMMAND="npm ci"
      RELEASE_BUILD_COMMAND="npm run build"
      ;;
    python)
      RELEASE_SETUP_ACTION="actions/setup-python@5fda3b95a4ea91299a34e894583c3862153e4b97 # v7 (v7.0.0)"
      RELEASE_SETUP_VERSION_KEY="python-version"
      RELEASE_SETUP_VERSION_VALUE="'3.x'"
      RELEASE_INSTALL_COMMAND="pip install -r requirements.txt"
      RELEASE_BUILD_COMMAND="python -m build"
      ;;
    rust)
      RELEASE_SETUP_ACTION="dtolnay/rust-toolchain@4cda84d5c5c54efe2404f9d843567869ab1699d4 # stable branch head 2026-07-21"
      RELEASE_SETUP_VERSION_KEY="toolchain"
      RELEASE_SETUP_VERSION_VALUE="stable"
      RELEASE_INSTALL_COMMAND="echo 'No separate install step for Rust'"
      RELEASE_BUILD_COMMAND="cargo build --release"
      ;;
    csharp)
      RELEASE_SETUP_ACTION="actions/setup-dotnet@a98b56852c35b8e3190ac28c8c2271da59106c68 # v6 (v6.0.0)"
      RELEASE_SETUP_VERSION_KEY="dotnet-version"
      # Current LTS — update when next LTS releases
      RELEASE_SETUP_VERSION_VALUE="'8.0.x'"
      RELEASE_INSTALL_COMMAND="dotnet restore"
      RELEASE_BUILD_COMMAND="dotnet build --configuration Release"
      ;;
    kotlin|java)
      RELEASE_SETUP_ACTION="actions/setup-java@03ad4de0992f5dab5e18fcb136590ce7c4a0ac95 # v5 (v5.6.0)"
      RELEASE_SETUP_VERSION_KEY="java-version"
      # Current LTS — update when next LTS releases
      RELEASE_SETUP_VERSION_VALUE="'21'"
      RELEASE_INSTALL_COMMAND="echo 'Gradle handles dependencies automatically'"
      RELEASE_BUILD_COMMAND="./gradlew build"
      ;;
    go)
      RELEASE_SETUP_ACTION="actions/setup-go@b7ad1dad31e06c5925ef5d2fc7ad053ef454303e # v7 (v7.0.0)"
      RELEASE_SETUP_VERSION_KEY="go-version"
      RELEASE_SETUP_VERSION_VALUE="'stable'"
      RELEASE_INSTALL_COMMAND="echo 'Go modules download automatically'"
      RELEASE_BUILD_COMMAND="go build ./..."
      ;;
    dart)
      RELEASE_SETUP_ACTION="subosito/flutter-action@1a449444c387b1966244ae4d4f8c696479add0b2 # v2 (v2.23.0)"
      RELEASE_SETUP_VERSION_KEY="channel"
      RELEASE_SETUP_VERSION_VALUE="'stable'"
      RELEASE_INSTALL_COMMAND="flutter pub get"
      RELEASE_BUILD_COMMAND="flutter build"
      ;;
    swift)
      # Xcode (and swift) is pre-installed on macos-latest GitHub Actions runners.
      # No setup action needed — pin Xcode version in the workflow if required.
      RELEASE_SETUP_ACTION="# Pre-installed: Xcode on macos-latest (no setup action needed)"
      RELEASE_SETUP_VERSION_KEY="# N/A"
      RELEASE_SETUP_VERSION_VALUE="# N/A"
      RELEASE_INSTALL_COMMAND="swift package resolve"
      RELEASE_BUILD_COMMAND="swift build -c release"
      ;;
    *)
      RELEASE_SETUP_ACTION="# TODO: Add setup action for your language"
      RELEASE_SETUP_VERSION_KEY="version"
      RELEASE_SETUP_VERSION_VALUE="'latest'"
      RELEASE_INSTALL_COMMAND="# TODO: Add install command"
      RELEASE_BUILD_COMMAND="# TODO: Add build command"
      ;;
  esac
}

generate_ci() {
  mkdir -p .github/workflows

  # Map language to CI template filename
  local ci_template
  case "$LANGUAGE" in
    typescript|javascript) ci_template="typescript.yml" ;;
    python)                ci_template="python.yml" ;;
    rust)                  ci_template="rust.yml" ;;
    csharp)                ci_template="csharp.yml" ;;
    kotlin)                ci_template="kotlin.yml" ;;
    java)                  ci_template="java.yml" ;;
    go)                    ci_template="go.yml" ;;
    dart)                  ci_template="dart.yml" ;;
    swift)                 ci_template="swift.yml" ;;
    *)                     ci_template="other.yml" ;;
  esac

  # Host-aware template selection (spec 2026-04-21). Prefer the in-process
  # GIT_HOST var (set from --git-host in non-interactive mode), then fall
  # back to intake-progress.json (set by intake-wizard.sh in interactive
  # mode), then default to github.
  local host="github"
  if [ -n "${GIT_HOST:-}" ]; then
    host="$GIT_HOST"
  elif [ -f .claude/intake-progress.json ]; then
    host=$(jq -r '.answers.git_host // "github"' .claude/intake-progress.json 2>/dev/null || echo "github")
  fi

  local template_path="$SCRIPT_DIR/templates/pipelines/ci/$host/$ci_template"
  local target_path
  case "$host" in
    github)     target_path=".github/workflows/ci.yml"; mkdir -p .github/workflows ;;
    gitlab)     target_path=".gitlab-ci.yml" ;;
    bitbucket)  target_path="bitbucket-pipelines.yml" ;;
    other)
      print_info "Host 'other' — no CI template laid down. Supply your own CI config."
      return 0
      ;;
    *) print_warn "Unknown host '$host'; defaulting to GitHub"; target_path=".github/workflows/ci.yml"; mkdir -p .github/workflows; template_path="$SCRIPT_DIR/templates/pipelines/ci/github/$ci_template" ;;
  esac

  if [ -f "$template_path" ]; then
    cp "$template_path" "$target_path"
  else
    print_warn "CI template not found: $template_path"
    return 1
  fi

  print_info "CI pipeline created at $target_path (host: $host, language: $LANGUAGE)"
}

generate_release() {
  # Host-aware release template selection (spec 2026-04-21). Prefer the
  # in-process GIT_HOST var (set from --git-host) over intake-progress.json
  # so non-interactive mode honors the flag.
  local host="github"
  if [ -n "${GIT_HOST:-}" ]; then
    host="$GIT_HOST"
  elif [ -f .claude/intake-progress.json ]; then
    host=$(jq -r '.answers.git_host // "github"' .claude/intake-progress.json 2>/dev/null || echo "github")
  fi

  [ "$host" = "other" ] && { print_info "Host 'other' — no release template laid down. Supply your own."; return 0; }

  local release_template="$SCRIPT_DIR/templates/pipelines/release/$host/$PLATFORM.yml"
  if [ ! -f "$release_template" ]; then
    print_info "No release pipeline template for platform '$PLATFORM' on host '$host'. Skipping release pipeline."
    return 0
  fi

  # BL-229-INIT-RELEASE-PATH: ask the resolver. This `case` WAS the only copy of
  # the host->path mapping, and five readers had each grown their own hardcoded
  # GitHub spelling because of it. It is now a call, so writer and readers
  # cannot drift — the sync-sibling failure `# BL-084-TIER-KEY` exists for.
  #
  # The comment this replaced claimed the Bitbucket "deploy phase is appended to
  # bitbucket-pipelines.yml via include". No such include existed anywhere in
  # the repo, and Bitbucket has no mechanism to create one: its sharing is
  # CROSS-REPOSITORY (`definitions.imports.<name>: <repo-slug>:<ref>:<path>`,
  # needing `export: true` in the other repo). So the file this function used to
  # write at bitbucket-pipelines/release.yml could never execute. GitLab is the
  # opposite case — `include: local` genuinely supports a subdirectory file, so
  # its release file was legitimate and merely unwired.
  # host.sh's only other source site in this file is conditional and runs much
  # earlier, so do not assume the function exists here. Guarded, not repeated:
  # sourcing twice is harmless, calling an undefined function is not.
  if ! command -v host_pipeline_resolve >/dev/null 2>&1; then
    # shellcheck disable=SC1090
    source "$SCRIPT_DIR/scripts/lib/host.sh"
  fi
  if ! host_pipeline_resolve "$host" 2>/dev/null; then
    print_warn "Unknown host '$host' — no release pipeline laid down. Record a supported host and re-run."
    return 0
  fi
  local target_file="$HOST_RELEASE_PATH"

  # Get language-specific build variables
  get_release_vars

  # Substitute placeholders into the release template
  # BL-113: strip the template-only marker comment BEFORE substituting the
  # placeholder. That comment carries the scanner suppression which keeps the
  # TEMPLATE itself scan-clean, and it MUST NOT reach a generated project — a
  # shipped suppression would silence the mutable-action-tag rule on that line in
  # every downstream repo. Stripping is keyed on the marker token alone so no
  # suppression directive text exists in any shipped script either.
  local _rendered
  _rendered="$(mktemp)"
  sed -e 's|[[:space:]]*#.*__SOLO_TEMPLATE_ONLY__[[:space:]]*$||' \
      -e "s|__SETUP_ACTION__|$RELEASE_SETUP_ACTION|g" \
      -e "s|__SETUP_VERSION_KEY__|$RELEASE_SETUP_VERSION_KEY|g" \
      -e "s|__SETUP_VERSION_VALUE__|$RELEASE_SETUP_VERSION_VALUE|g" \
      -e "s|__INSTALL_COMMAND__|$RELEASE_INSTALL_COMMAND|g" \
      -e "s|__BUILD_COMMAND__|$RELEASE_BUILD_COMMAND|g" \
      -e "s|__PROJECT_NAME__|$(soif_sed_repl_esc "$PROJECT_NAME" "|")|g" \
      "$release_template" > "$_rendered"

  # How the rendered steps reach the runner differs per host, and getting this
  # wrong is what left two of three hosts with a release pipeline on disk that
  # nothing ever executed.
  # How the rendered steps reach the runner differs per host, and getting this
  # wrong is what left two of three hosts with a release pipeline on disk that
  # nothing ever executed. The WIRING itself lives in one place —
  # `host_wire_release` (# BL-229-WIRE-RELEASE) — because verify-install.sh
  # auto-fixes the same thing and a second copy is the drift this entry is about.
  mkdir -p "$(dirname "$target_file")"
  mv "$_rendered" "$target_file"
  if host_wire_release "$HOST_CI_PATH" "$target_file" "$HOST_RELEASE_EXECUTES"; then
    case "$HOST_RELEASE_EXECUTES" in
      file) : ;;   # GitHub needs no wiring; saying so would be noise
      *)    print_info "Wired $target_file into $HOST_CI_PATH ($HOST_RELEASE_EXECUTES)" ;;
    esac
  else
    # A WRITE THAT DID NOT HAPPEN MUST NOT REPORT SUCCESS. The previous attempt
    # at the Bitbucket arm printed "folded" over a splice that never ran.
    print_warn "Could NOT wire $target_file into $HOST_CI_PATH — the release pipeline will NOT run."
    case "$HOST_RELEASE_EXECUTES" in
      include) print_warn "  Add by hand: include: [{ local: /$target_file }]" ;;
      import)  print_warn "  Add by hand: 'definitions: imports: release: $target_file' and 'import: release-pipeline@release' under a pipelines start-condition." ;;
    esac
  fi

  print_info "Release pipeline created at $target_file (host: $host, platform: $PLATFORM)"
  case "$TRACK" in
    light)
      print_info "Release pipeline is optional for light-track projects. Configure TODOs only if distributing externally."
      ;;
    standard)
      print_info "Configure TODOs in the release pipeline (signing, deployment, secrets) before your first external release."
      ;;
    full)
      print_info "Configure TODOs in the release pipeline (signing, deployment, secrets) before production deployment."
      ;;
  esac
}

# ================================================================
# PHASE 5: Print Next Steps (health_check replaced by verify-install.sh)
# ================================================================
print_next_steps() {
  # Show full dependency status BEFORE the Setup Complete banner
  # Pull from RESOLVER_OUTPUT (same data the tool plan box uses) so the list
  # matches exactly what was resolved, not a hardcoded subset.
  echo ""

  if [ -n "${RESOLVER_OUTPUT:-}" ] && command -v jq &>/dev/null; then
    local _installed_count
    _installed_count=$(echo "$RESOLVER_OUTPUT" | jq '.already_installed | length')

    echo -e "${BOLD}── Installed Dependencies (${_installed_count} tools) ──${NC}"
    echo "$RESOLVER_OUTPUT" | jq -r '.already_installed[] | "\(.name)\(if .version != "" and .version != "installed" and .version != "configured" and .version != "container running" then " " + .version else "" end)"' | while IFS= read -r item; do
      echo -e "  ${GREEN}✓${NC} $item"
    done

    local _auto_count _manual_count _deferred_count
    _auto_count=$(echo "$RESOLVER_OUTPUT" | jq '.auto_install | length')
    _manual_count=$(echo "$RESOLVER_OUTPUT" | jq '.manual_install | length')
    _deferred_count=$(echo "$RESOLVER_OUTPUT" | jq '.deferred | length')

    if [ "$_manual_count" -gt 0 ]; then
      echo ""
      echo -e "${BOLD}── Needs Attention ──${NC}"
      echo "$RESOLVER_OUTPUT" | jq -r '.manual_install[] | "\(.name) — \(.instructions)"' | while IFS= read -r item; do
        echo -e "  ${RED}✗${NC} $item"
      done
    fi

    if [ "$_deferred_count" -gt 0 ]; then
      echo ""
      echo -e "${BOLD}── Will Be Installed Later ──${NC}"
      echo "$RESOLVER_OUTPUT" | jq -r '.deferred[] | "Phase \(.phase): \(.name)"' | while IFS= read -r item; do
        echo -e "  ${BLUE}○${NC} $item"
      done
    fi
  fi

  # Qdrant MCP status (not in resolver — checked separately)
  # BL-234, caller 4 of 4. Same direction as caller 1: the three states are
  # reported as three states. A closing summary that prints a green tick for a
  # database nothing answered is precisely the false comfort `## BL-231:` measured.
  if is_qdrant_mcp_registered; then
    echo -e "  ${GREEN}✓${NC} Qdrant MCP (persistent semantic memory — collection: $PROJECT_NAME)"
  elif [ "${QDRANT_MCP_STATE:-}" = "unreachable" ]; then
    echo -e "  ${YELLOW}!${NC} Qdrant MCP registered but UNREACHABLE at $(qdrant_mcp_url) — semantic memory will not work until the server is started (docker start qdrant)"
  elif [ "${QDRANT_MCP_STATE:-}" = "unknown" ]; then
    echo -e "  ${YELLOW}!${NC} Qdrant MCP registered; reachability UNDETERMINED (no curl, no nc) — verify with: curl -fsS $(qdrant_mcp_url)/readyz"
  elif is_qdrant_container_running; then
    echo ""
    echo -e "${BOLD}── Will Be Configured Later ──${NC}"
    echo -e "  ${BLUE}○${NC} Qdrant MCP — container running, MCP will be configured on first Claude Code session"
  fi

  echo ""
  echo -e "${BOLD}╔══════════════════════════════════════════════════════════╗${NC}"
  echo -e "${BOLD}║                    Setup Complete                       ║${NC}"
  echo -e "${BOLD}╚══════════════════════════════════════════════════════════╝${NC}"
  echo ""
  echo -e "${BOLD}Project:${NC} $PROJECT_NAME"
  echo -e "${BOLD}Location:${NC} $PROJECT_DIR"
  echo ""
  # BL-204-REMOTE-WHY (finding 8): state plainly what the remote is FOR, at
  # the one screen every successful run ends on. Pre-fix this framing appeared
  # ONLY inside the data-loss warning arm — i.e. only to users who had already
  # hit a failure — so the users whose remote worked never learned what it was
  # protecting them from, and the users whose remote did NOT work met the idea
  # for the first time in an error message.
  local _bl204_remote_url=""
  if command -v jq >/dev/null 2>&1 && [ -f "$PROJECT_DIR/.claude/manifest.json" ]; then
    _bl204_remote_url=$(jq -r '.remote_url // empty' "$PROJECT_DIR/.claude/manifest.json" 2>/dev/null || echo "")
  fi
  echo -e "${BOLD}Your backup:${NC}"
  if [ -n "$_bl204_remote_url" ]; then
    echo "  $_bl204_remote_url"
    echo "  That remote is your backup — the copy that lives somewhere other than this"
    echo "  machine. Keep pushing to it. If this disk dies and the work is only here,"
    echo "  all of it is gone."
  else
    echo "  NONE YET — this project exists only on this disk."
    echo "  A remote is your backup: the copy that lives somewhere other than this"
    echo "  machine. Until you have one, a lost or failed disk loses all of the work."
    echo "  Set one up with: cd $PROJECT_DIR && scripts/check-gate.sh --repair"
  fi
  echo ""
  echo -e "${BOLD}Next Steps:${NC}"
  echo ""
  echo "  1. AUTHENTICATE (manual — requires browser):"
  echo "     cd $PROJECT_DIR"
  echo "     claude        # Follow the OAuth prompt"
  echo "     snyk auth     # Authenticate Snyk CLI"
  echo ""
  echo "  2. FILL OUT THE INTAKE (this is your product definition):"
  echo "     cd $PROJECT_DIR"
  echo "     bash scripts/intake-wizard.sh          — guided wizard (interactive or AI-assisted)"
  echo "     Or edit directly: $PROJECT_DIR/PROJECT_INTAKE.md"
  echo "     When the intake is done, 'bash scripts/resume.sh' prints the exact"
  echo "     first message to paste into Claude Code."
  echo ""
  echo "     IMPORTANT: Run the wizard and edit the intake from your PROJECT directory,"
  echo "     not from the solo-orchestrator source directory."
  if [ "$DEPLOYMENT" = "personal" ] || [ "${POC_MODE:-}" = "private_poc" ]; then
    echo ""
    echo "     TIP: For personal/private POC projects, you can paste the intake form"
    echo "     into your AI and work with it to fill out the sections. Read through"
    echo "     the result yourself to verify accuracy before proceeding."
  fi
  echo ""

  if [ "$DEPLOYMENT" = "organizational" ]; then
    if [ -n "$POC_MODE" ]; then
      echo "  3. GOVERNANCE — ${POC_MODE//_/ } mode:"
      if [ "$POC_MODE" = "sponsored_poc" ]; then
        echo "     Required now: AI deployment path, project sponsor, time allocation."
        echo "     Deferred: insurance, liability entity, ITSM, exit criteria, backup maintainer."
      else
        echo "     All governance pre-conditions deferred (personal exploration)."
      fi
      echo "     Constraints: no production deployment, no real user data, no external users."
      echo "     Phases 0-3 run normally. Phase 4 is blocked until you upgrade."
      echo "     Upgrade: bash scripts/upgrade-project.sh --to-production"
      echo ""
      echo "  4. START BUILDING:"
    else
      echo "  3. GOVERNANCE PRE-FLIGHT (production build):"
      echo "     Complete Section 8 of the Intake before starting."
      echo "     Required: project sponsor, backup maintainer, insurance"
      echo "     confirmation, AI deployment path approval, ITSM registration."
      echo "     Record all pre-condition approvals in APPROVAL_LOG.md."
      echo "     See docs/reference/governance-framework.md for details."
      echo ""
      echo "     RECOMMENDED: Enable branch protection with required reviewers."
      echo "     This will be required when compliance modules are available."
      echo "     Configure via GitHub repo settings or:"
      echo "     gh api repos/OWNER/REPO/branches/main/protection -X PUT -f required_pull_request_reviews[required_approving_review_count]=1"
      echo ""
      echo "  4. START BUILDING:"
    fi
  else
    echo "  3. START BUILDING:"
  fi

  echo "     cd $PROJECT_DIR"
  echo "     claude"
  echo ""
  echo "     Then paste the first message printed by:  bash scripts/resume.sh"
  echo "     (state-aware: it prints the intake prompt, the Phase-0 initialization"
  echo "     prompt from PROJECT_INTAKE.md Section 13, or the resume prompt — and a"
  echo "     blank Claude Code screen means it is ready and waiting, not stuck)"
  echo ""

  if [ -f "$PROJECT_DIR/.github/workflows/release.yml" ]; then
    echo ""
    echo "  RELEASE PIPELINE:"
    echo "     .github/workflows/release.yml"
    case "$TRACK" in
      light)
        echo "     This pipeline is optional for light-track projects (POCs, prototypes, internal tools)."
        echo "     Configure the TODOs (code signing, secrets) only if you plan to distribute externally."
        ;;
      standard)
        echo "     Configure TODOs (code signing, deployment, secrets) before your first external release."
        echo "     The framework will remind you when you reach Phase 4 (Production Hardening)."
        ;;
      full)
        echo "     Configure TODOs (code signing, deployment, secrets) before production deployment."
        echo "     Phase 3→4 gate will verify release pipeline configuration."
        ;;
    esac
    echo "     Release is triggered by version tags: git tag v1.0.0 && git push --tags"
    echo ""
  fi
  echo "  VALIDATION (run periodically to check framework compliance):"
  echo "     cd $PROJECT_DIR"
  echo "     bash scripts/validate.sh              — check framework compliance"
  echo "     bash scripts/check-updates.sh         — check for upstream framework updates"
  echo "     bash scripts/resume.sh                — generate a session resume prompt"
  echo ""
  echo "  DOCUMENTATION:"
  echo "     docs/reference/user-guide.md          — Start here: step-by-step walkthrough"
  echo "     docs/reference/builders-guide.md      — The complete methodology"
  echo "     docs/reference/governance-framework.md — Enterprise governance"
  echo "     docs/reference/cli-setup-addendum.md   — Claude Code configuration"
  echo "     docs/platform-modules/                — Platform-specific guidance"
  echo ""
  if [ "$TRACK" = "light" ] || [ "$DEPLOYMENT" = "personal" ] || [ -n "$POC_MODE" ]; then
    echo "  UPGRADE (when ready to move beyond current scope):"
    echo "     bash scripts/upgrade-project.sh --help          — see all upgrade options"
    if [ -n "$POC_MODE" ]; then
      echo "     bash scripts/upgrade-project.sh --to-production — complete deferred governance and unlock Phase 4"
    elif [ "$TRACK" = "light" ]; then
      echo "     bash scripts/upgrade-project.sh --to-standard   — add external-user readiness"
      echo "     bash scripts/upgrade-project.sh --to-production — upgrade to production"
    else
      echo "     bash scripts/upgrade-project.sh --to-production — upgrade to production"
    fi
    echo ""
  fi
}

# ================================================================
# BL-064: Setup-INCOMPLETE summary (silent-success defect class)
# ================================================================
# Printed in place of "Setup Complete" when INIT_FAILURES is non-empty.
# Re-lists every tracked failure so an operator scanning only the tail of
# the log still sees the gap, regardless of whether they checked the exit
# code. main() calls this and returns 2 when failures occurred.
#
# Failure categorisation:
#   • Currently tracked: host repo setup (create_and_protect_remote
#     return-1 paths — push fail, attestation missing, host CLI missing,
#     protection config fail, verification fail); since `## BL-403:` (b),
#     the Development Guardrails clone and install, and the Solo hook roster.
#   • NOT tracked (terminal-exit paths): missing prerequisites (line
#     112-area + 322), incompatible OS/language (519, interactive
#     recovery), --enforcement-level validation (3693, 3698). All of
#     these already terminate via `exit 1` before reaching main()'s
#     completion path, so no Setup-Complete banner can appear.
#
# See scripts/lint-fail-emit-exit-status.sh for the structural backstop
# that prevents new print_fail sites from regressing this contract.
print_init_failures_summary() {
  local n="${#INIT_FAILURES[@]}"
  echo ""
  echo -e "${BOLD}${RED}╔══════════════════════════════════════════════════════════╗${NC}"
  echo -e "${BOLD}${RED}║                   Setup INCOMPLETE                       ║${NC}"
  echo -e "${BOLD}${RED}╚══════════════════════════════════════════════════════════╝${NC}"
  echo ""
  echo -e "${BOLD}${RED}${n} failure(s) occurred during init:${NC}"
  local i=1
  local msg
  for msg in "${INIT_FAILURES[@]}"; do
    echo -e "  ${RED}${i}.${NC} ${msg}"
    i=$((i + 1))
  done
  echo ""
  echo -e "${BOLD}Project files are in place; some setup steps did NOT complete.${NC}"
  echo ""
  if [ "$INIT_HOST_FAILURE" = true ]; then   # BL-403-SUMMARY-HOST-ONLY
    echo "Typical remediation (consult the [FAIL] lines above for specifics):"
    echo "  scripts/check-gate.sh --backfill-host    # if .claude/manifest.json lacks 'host'"
    echo "  scripts/check-gate.sh --repair           # re-create remote + branch protection"
    echo "  scripts/check-gate.sh --preflight        # verify the remote is set up correctly"
    echo ""
  else
    echo "Each failure above names its own remedy."
    echo ""
  fi
  echo "Exit status: 2 (init produced [FAIL] line(s) — wrapper scripts must observe)"
  echo ""
}

# ================================================================
dry_run_summary() {
  echo ""
  print_step "DRY RUN SUMMARY"
  echo ""

  echo -e "${BOLD}Project:${NC}"
  echo "  Name:      $PROJECT_NAME"
  # BL-040 (2026-06-30): echo the operator-supplied description so the
  # dry-run preview reflects every input that will be persisted to
  # PROJECT_INTAKE.md / manifest. Omit the line entirely when the value
  # is empty (keeps the summary clean for the "no description provided"
  # default). Newlines and tabs are collapsed to spaces so a multi-line
  # value reachable through --description $'foo\nbar' doesn't break the
  # one-line-per-field column layout below.
  if [ -n "${PROJECT_DESCRIPTION:-}" ]; then
    local _summary_desc
    _summary_desc=$(printf '%s' "$PROJECT_DESCRIPTION" | tr '\n\t' '  ')
    echo "  Description: $_summary_desc"
  fi
  echo "  Platform:  $PLATFORM"
  echo "  Track:     $TRACK"
  echo "  Language:  $LANGUAGE"
  echo "  Directory: $PROJECT_DIR"
  # BL-180-DRYRUN-ENFORCEMENT: surface the RESOLVED enforcement level on
  # STDOUT. The sibling log_line "…" calls in main() write to the log FILE
  # only, so a piped fixture cannot observe them — which is why BL-180 (the
  # interactive arm never resolving ENFORCEMENT_LEVEL at all) survived every
  # fed-sequence --dry-run test in the repo. Printing it here makes the
  # interactive resolution assertable without a pty; the value is echoed
  # verbatim (NOT defaulted) so an unresolved level shows up as an empty
  # field rather than being cosmetically repaired at the reporting layer.
  # Pinned by tests/test-bl180-interactive-enforcement.sh.
  echo "  Enforcement: $ENFORCEMENT_LEVEL"
  echo ""

  echo -e "${BOLD}Tool Resolution:${NC}"
  local dev_os
  case "$OS_TYPE" in Darwin) dev_os="darwin" ;; *) dev_os="linux" ;; esac
  local dry_output
  dry_output=$("$SCRIPT_DIR/scripts/resolve-tools.sh" \
    --dev-os "$dev_os" \
    --platform "$PLATFORM" \
    --language "$LANGUAGE" \
    --track "$TRACK" \
    --phase 2 \
    --matrix-dir "$SCRIPT_DIR/templates/tool-matrix" 2>/dev/null) || {
    echo "  (resolver unavailable — cannot preview tools)"
    dry_output=""
  }
  if [ -n "$dry_output" ]; then
    echo "$dry_output" | jq -r '.already_installed[] | "  [already installed] \(.name) \(.version)"'
    echo "$dry_output" | jq -r '.auto_install[] | "  [WILL INSTALL] \(.name) (\(.description))"'
    echo "$dry_output" | jq -r '.manual_install[] | "  [MANUAL] \(.name) — \(.instructions)"'
    echo "$dry_output" | jq -r '.deferred[] | "  [DEFERRED Phase \(.phase)] \(.name) (\(.description))"'
  fi
  echo ""

  echo -e "${BOLD}Files to create in $PROJECT_DIR/:${NC}"
  echo "  CLAUDE.md                             — Agent instructions"
  echo "  PROJECT_INTAKE.md                     — Product definition template"
  echo "  APPROVAL_LOG.md                       — Phase gate approval record"
  echo "  .github/workflows/ci.yml              — CI pipeline ($LANGUAGE)"
  echo "  .github/workflows/release.yml         — Release pipeline ($PLATFORM)"
  echo "  .gitignore                            — Language + platform ignores"
  echo "  .claude/framework/                    — Development Guardrails hooks and rules"
  echo "  .claude/manifest.json                 — Framework configuration and metadata"
  echo "  .claude/settings.json                 — Claude Code hook configuration"
  echo "  .claude/phase-state.json              — Phase tracking"
  echo "  docs/reference/builders-guide.md      — Builder's Guide"
  echo "  docs/reference/governance-framework.md"
  echo "  docs/reference/executive-review.md"
  echo "  docs/reference/cli-setup-addendum.md"
  echo "  docs/platform-modules/                — Platform-specific guidance"
  echo "  docs/test-results/                    — Empty (populated in Phase 3)"
  echo "  scripts/validate.sh                   — Validation script"
  echo "  scripts/check-phase-gate.sh           — Phase gate checker"
  echo "  scripts/resume.sh                     — Session resume prompt generator"
  echo "  scripts/intake-wizard.sh              — Guided intake wizard"
  echo "  templates/intake-suggestions/          — Context-aware suggestion data"
  echo "  evaluation-prompts/Projects/           — Adversarial review prompts for Phase 3"
  echo ""

  echo -e "${BOLD}Post-init steps (you do these manually):${NC}"
  echo "  1. cd $PROJECT_DIR"
  echo "  2. claude          # OAuth authentication"
  echo "  3. snyk auth       # Snyk authentication"
  echo "  4. Fill out PROJECT_INTAKE.md"
  echo ""
  echo -e "${GREEN}Re-run without --dry-run to execute.${NC}"
}

# ================================================================
# Non-Interactive Mode (BL-016)
# ================================================================

print_help_non_interactive() {
  cat <<'NIHELPEOF'
init.sh --non-interactive — full reference

Required flags (always):
  --project NAME           Project name. Lowercase letters, digits, hyphens; must start with letter.
  --platform PLATFORM      Any platform module under docs/platform-modules/,
                           any release pipeline under templates/pipelines/release/github/,
                           or 'other' as a fallback. Today: desktop, mobile, web, mcp_server, other.
                           (Dynamic; ship a new platform-modules/<name>.md to extend.)
  --deployment KIND        One of: personal, organizational
  --language NAME          Primary language. Must be valid for the chosen platform.

Required flags (conditional):
  --gov-mode MODE          One of: production, sponsored_poc, private_poc.
                           REQUIRED when --deployment=organizational
                           (valid there: production, sponsored_poc).
                           OPTIONAL when --deployment=personal
                           (valid there: production, private_poc).
                           private_poc is ALWAYS personal; sponsored_poc is
                           ALWAYS organizational (baseline §2.5). BL-129:
                           this text previously claimed the OPPOSITE mapping
                           and following it verbatim was rejected.
  --remote-url URL         HTTPS or SSH URL of an existing remote repo.
                           REQUIRED when --git-host=other.
  --branch-protection-attested
                           Boolean flag (presence = true). Confirms branch
                           protection is configured on the remote.
                           REQUIRED when --git-host=other.
  --approvals-attested     Boolean flag (presence = true). Skips the
                           gitlab.com Free-tier `projects/:id/approvals` PUT
                           (Premium-only) and records a
                           `gitlab_free_tier_approvals` attestation. Only
                           meaningful for --git-host=gitlab + --deployment
                           =organizational; ignored otherwise. Equivalent to
                           SOLO_APPROVALS_ATTESTED=1 in the environment.
                           See BL-032 in solo-orchestrator-backlog.md.

Optional flags (with defaults):
  --description TEXT       One-sentence project description. Default: "".
  --track TRACK            One of: light, standard, full. Default: standard.
  --project-dir PATH       Project directory. Default: $HOME/Code/$PROJECT.
                           A BARE NAME or any relative path is created BESIDE
                           the framework clone — one level up from the
                           directory holding init.sh, NOT relative to your
                           current directory. So from a fresh clone:
                             ./init.sh --project-dir my-project
                           puts the project next to solo-orchestrator/.
                           An absolute path is used exactly as given. Either
                           way the target may not be the framework repo, a
                           directory inside it, or another framework clone.
  --git-host HOST          One of: github, gitlab, bitbucket, other. Default: github.
  --visibility VIS         One of: private, public. Default: private.
                           NOTE: organizational deployments force private.
  --allow-existing-dir     Boolean flag. Allow init into an existing directory
                           (otherwise: exit 1 if --project-dir already exists).
  --no-remote-creation     Boolean flag. Skip the host_create_repo / push /
                           branch-protection API calls. Project files are
                           scaffolded and .claude/manifest.json is written
                           with the host field. The remote can be added
                           later with `scripts/check-gate.sh --repair`.
                           Useful for UAT/CI runs that must NOT contaminate
                           a real GitHub/GitLab/Bitbucket account.
  --accept-local-only-risk Boolean flag (BL-084). track=light ONLY. If the
                           initial push on --git-host other FAILS, keep the
                           project LOCAL (no remote) and accept the data-loss
                           risk; recorded in .claude/process-state.json. Has
                           NO effect on track=standard|full (a failed push is
                           a hard, non-bypassable failure there).
  --defer-remote-push      Boolean flag (BL-084). track=light ONLY. If the
                           initial push on --git-host other FAILS, defer it;
                           init exits 0 but the Phase 1→2 gate BLOCKS until
                           the remote actually has the branch. No effect on
                           track=standard|full.

Mode flags:
  --non-interactive        Required to enable this mode. Without it, all input
                           flags are silently ignored (interactive flow runs).
  --config FILE            Read JSON config from FILE. Schema below.
                           Only honored with --non-interactive (otherwise warn + ignore).
  --validate-only          Validate inputs + print resolved config to stdout; exit 0.
                           No file writes.

Precedence: command-line flag > --config FILE > default > error-if-required.

JSON config schema (snake_case keys; all fields optional, missing → use flag/default/error):

{
  "project": "my-app",
  "description": "A web app for tracking widgets",
  "platform": "web",
  "track": "standard",
  "deployment": "personal",
  "gov_mode": null,
  "language": "typescript",
  "project_dir": "/Users/karl/Code/my-app",
  "git_host": "github",
  "visibility": "private",
  "remote_url": null,
  "branch_protection_attested": false,
  "approvals_attested": false,
  "allow_existing_dir": false,
  "no_remote_creation": false,
  "tldr_mode": false
}

tldr_mode (config key only; BL-312): true ends every reply the agent gives with
one plain-English TL;DR — what happened, what it means for you, next steps, what
is waiting on you, the options with their pros and cons, a recommendation with
its reasoning, what happens if you do nothing, and every command to run in a
fenced block. Must be a JSON boolean. Absent → false (off). Switch it later with
scripts/reconfigure-project.sh --tldr-mode on|off.

Examples:
  ./init.sh --non-interactive \
      --project my-app --platform web --deployment personal --language typescript

  ./init.sh --non-interactive --config init.json --project my-app

  ./init.sh --non-interactive --config init.json --project my-app --track full

  ./init.sh --non-interactive --config init.json --validate-only | jq

Errors take the uniform shape:

  [FAIL] init.sh non-interactive: <one-line summary>
    Reason: <specific cause>
    Action: <how to fix>
    Context: <relevant flags + values>

See docs/builders-guide.md "Scripted / Non-Interactive Project Initialization"
for narrative + use cases.
NIHELPEOF
}

collect_inputs_non_interactive() {
  # ----- Helpers (local to this function) -----
  local fail
  fail() {
    local summary="$1" reason="$2" action="$3" context="${4:-}"
    echo "[FAIL] init.sh non-interactive: $summary" >&2
    echo "  Reason: $reason" >&2
    echo "  Action: $action" >&2
    if [ -n "$context" ]; then
      echo "  Context: $context" >&2
    fi
    return 1
  }

  # ----- Config file load (BEFORE Pass 1 so flags can override) -----
  if [ -n "$CONFIG_FILE" ]; then
    if [ ! -f "$CONFIG_FILE" ]; then
      fail "config file not found: $CONFIG_FILE" \
           "the path supplied to --config does not exist or is not readable." \
           "fix the path and re-run." \
           "--config='$CONFIG_FILE'"
      return 1
    fi
    if ! jq -e . "$CONFIG_FILE" >/dev/null 2>&1; then
      local jq_err
      jq_err=$(jq . "$CONFIG_FILE" 2>&1 >/dev/null || true)
      fail "config file is not valid JSON: $CONFIG_FILE" \
           "jq parse error: $jq_err" \
           "fix the JSON syntax and re-run. Use 'jq . FILE' to lint." \
           "--config='$CONFIG_FILE'"
      return 1
    fi
    if [ "$(jq -r 'type' "$CONFIG_FILE")" != "object" ]; then
      fail "config file must be a JSON object" \
           "found: $(jq -r 'type' "$CONFIG_FILE")" \
           "wrap the contents in {} and re-run." \
           "--config='$CONFIG_FILE'"
      return 1
    fi

    # Warn on unknown fields (forward-compat per spec § 5.4).
    local known_fields="project description platform track deployment gov_mode language project_dir git_host visibility remote_url branch_protection_attested approvals_attested allow_existing_dir no_remote_creation accept_local_only_risk defer_remote_push tldr_mode"
    local field
    for field in $(jq -r 'keys[]' "$CONFIG_FILE"); do
      if ! echo " $known_fields " | grep -q " $field "; then
        print_warn "unknown config field: $field (ignored)"
      fi
    done

    # Merge: each ARG_* defaults to the config value if not already set via flag.
    # Flag wins on conflict per spec § 5.5.
    local cfg_get
    cfg_get() {
      local key="$1"
      jq -r --arg k "$key" '.[$k] // empty' "$CONFIG_FILE" 2>/dev/null
    }
    [ -z "$ARG_PROJECT" ]                  && ARG_PROJECT=$(cfg_get project)
    [ -z "$ARG_DESCRIPTION" ]              && ARG_DESCRIPTION=$(cfg_get description)
    [ -z "$ARG_PLATFORM" ]                 && ARG_PLATFORM=$(cfg_get platform)
    [ -z "$ARG_TRACK" ]                    && ARG_TRACK=$(cfg_get track)
    [ -z "$ARG_DEPLOYMENT" ]               && ARG_DEPLOYMENT=$(cfg_get deployment)
    [ -z "$ARG_GOV_MODE" ]                 && ARG_GOV_MODE=$(cfg_get gov_mode)
    [ -z "$ARG_LANGUAGE" ]                 && ARG_LANGUAGE=$(cfg_get language)
    [ -z "$ARG_PROJECT_DIR" ]              && ARG_PROJECT_DIR=$(cfg_get project_dir)
    [ -z "$ARG_GIT_HOST" ]                 && ARG_GIT_HOST=$(cfg_get git_host)
    [ -z "$ARG_VISIBILITY" ]               && ARG_VISIBILITY=$(cfg_get visibility)
    [ -z "$ARG_REMOTE_URL" ]               && ARG_REMOTE_URL=$(cfg_get remote_url)
    if [ "$ARG_BRANCH_PROTECTION_ATTESTED" != true ]; then
      local cfg_attest
      cfg_attest=$(cfg_get branch_protection_attested)
      [ "$cfg_attest" = "true" ] && ARG_BRANCH_PROTECTION_ATTESTED=true
    fi
    # BL-032: honor approvals_attested from config file (parity with
    # branch_protection_attested above; flag wins on conflict).
    if [ "$ARG_APPROVALS_ATTESTED" != true ]; then
      local cfg_appr_attest
      cfg_appr_attest=$(cfg_get approvals_attested)
      [ "$cfg_appr_attest" = "true" ] && ARG_APPROVALS_ATTESTED=true
    fi
    if [ "$ARG_ALLOW_EXISTING_DIR" != true ]; then
      local cfg_allow
      cfg_allow=$(cfg_get allow_existing_dir)
      [ "$cfg_allow" = "true" ] && ARG_ALLOW_EXISTING_DIR=true
    fi
    if [ "$ARG_NO_REMOTE_CREATION" != true ]; then
      local cfg_no_remote
      cfg_no_remote=$(cfg_get no_remote_creation)
      [ "$cfg_no_remote" = "true" ] && ARG_NO_REMOTE_CREATION=true
    fi
    # BL-084: honor the light-tier push-failure escape hatches from config.
    if [ "$ARG_ACCEPT_LOCAL_ONLY_RISK" != true ]; then
      local cfg_local_only
      cfg_local_only=$(cfg_get accept_local_only_risk)
      [ "$cfg_local_only" = "true" ] && ARG_ACCEPT_LOCAL_ONLY_RISK=true
    fi
    if [ "$ARG_DEFER_REMOTE_PUSH" != true ]; then
      local cfg_defer_push
      cfg_defer_push=$(cfg_get defer_remote_push)
      [ "$cfg_defer_push" = "true" ] && ARG_DEFER_REMOTE_PUSH=true
    fi
    # `## BL-312:` TL;DR mode — a JSON boolean, OFF when the key is absent.
    # Read by TYPE, not through cfg_get: its `// empty` turns `false` into
    # nothing, and a string "true" is a typo to report, not a yes to guess.
    local cfg_tldr_type=""
    cfg_tldr_type=$(jq -r 'if has("tldr_mode") then (.tldr_mode | type) else "absent" end' "$CONFIG_FILE" 2>/dev/null)
    case "$cfg_tldr_type" in
      absent) TLDR_MODE=false ;;
      boolean) TLDR_MODE=$(jq -r '.tldr_mode' "$CONFIG_FILE") ;;   # BL-312-INIT-CONFIG
      *)
        fail "invalid config field tldr_mode" \
             "tldr_mode must be the JSON boolean true or false; found a ${cfg_tldr_type:-unreadable value}." \
             "write \"tldr_mode\": true (every reply ends with a plain-English TL;DR) or false, or leave it out (off)." \
             "--config='$CONFIG_FILE'"
        return 1
        ;;
    esac
  fi

  # ----- Pass 1: schema validation (per-input typing) -----

  # project
  if [ -n "$ARG_PROJECT" ] && ! [[ "$ARG_PROJECT" =~ ^[a-z][a-z0-9-]*$ ]]; then
    fail "invalid --project name '$ARG_PROJECT'" \
         "project name must start with a lowercase letter and contain only lowercase letters, digits, and hyphens." \
         "fix the name and re-run." \
         "--project='$ARG_PROJECT'"
    return 1
  fi

  # platform
  if [ -n "$ARG_PLATFORM" ]; then
    # Audit specs-plans-init-intake-noninteractive-2: validate against
    # the same dynamic set the interactive flow uses, rather than a
    # hardcoded list that drifts whenever a platform module ships.
    local available
    available=$(get_available_platforms)
    if [[ ! " $available " == *" $ARG_PLATFORM "* ]]; then
      fail "invalid --platform '$ARG_PLATFORM'" \
           "platform must be one of:$available." \
           "add a docs/platform-modules/<name>.md to extend, or pick a supported value." \
           "--platform='$ARG_PLATFORM'"
      return 1
    fi
  fi

  # track
  if [ -n "$ARG_TRACK" ]; then
    case "$ARG_TRACK" in
      light|standard|full) ;;
      *)
        fail "invalid --track '$ARG_TRACK'" \
             "track must be one of: light, standard, full." \
             "re-run with a supported --track value." \
             "--track='$ARG_TRACK'"
        return 1 ;;
    esac
  fi

  # deployment
  if [ -n "$ARG_DEPLOYMENT" ]; then
    case "$ARG_DEPLOYMENT" in
      personal|organizational) ;;
      *)
        fail "invalid --deployment '$ARG_DEPLOYMENT'" \
             "deployment must be one of: personal, organizational." \
             "re-run with a supported --deployment value." \
             "--deployment='$ARG_DEPLOYMENT'"
        return 1 ;;
    esac
  fi

  # gov_mode (presence-only check; required-or-not is Pass 2)
  if [ -n "$ARG_GOV_MODE" ]; then
    case "$ARG_GOV_MODE" in
      production|sponsored_poc|private_poc) ;;
      *)
        fail "invalid --gov-mode '$ARG_GOV_MODE'" \
             "gov-mode must be one of: production, sponsored_poc, private_poc." \
             "re-run with a supported --gov-mode value." \
             "--gov-mode='$ARG_GOV_MODE'"
        return 1 ;;
    esac
  fi

  # git_host (presence-only check)
  if [ -n "$ARG_GIT_HOST" ]; then
    case "$ARG_GIT_HOST" in
      github|gitlab|bitbucket|other) ;;
      *)
        fail "invalid --git-host '$ARG_GIT_HOST'" \
             "git-host must be one of: github, gitlab, bitbucket, other." \
             "re-run with a supported --git-host value." \
             "--git-host='$ARG_GIT_HOST'"
        return 1 ;;
    esac
  fi

  # visibility (presence-only check)
  if [ -n "$ARG_VISIBILITY" ]; then
    case "$ARG_VISIBILITY" in
      private|public) ;;
      *)
        fail "invalid --visibility '$ARG_VISIBILITY'" \
             "visibility must be one of: private, public." \
             "re-run with a supported --visibility value." \
             "--visibility='$ARG_VISIBILITY'"
        return 1 ;;
    esac
  fi

  # remote_url (presence-only check; required-or-not is Pass 2)
  if [ -n "$ARG_REMOTE_URL" ]; then
    if ! [[ "$ARG_REMOTE_URL" =~ ^(https://|git@) ]]; then
      fail "invalid --remote-url '$ARG_REMOTE_URL'" \
           "remote-url must start with 'https://' or 'git@'." \
           "re-run with a valid HTTPS or SSH URL." \
           "--remote-url='$ARG_REMOTE_URL'"
      return 1
    fi
  fi

  # ----- Pass 2: context-required validation -----

  # Always-required: project, platform, deployment, language
  if [ -z "$ARG_PROJECT" ]; then
    fail "--project is required" \
         "every non-interactive invocation must specify a project name." \
         "re-run with --project NAME." \
         "(--project unset)"
    return 1
  fi
  if [ -z "$ARG_PLATFORM" ]; then
    fail "--platform is required" \
         "every non-interactive invocation must specify a platform." \
         "re-run with --platform <one of:$(get_available_platforms)>." \
         "(--platform unset)"
    return 1
  fi
  if [ -z "$ARG_DEPLOYMENT" ]; then
    fail "--deployment is required" \
         "every non-interactive invocation must specify a deployment kind." \
         "re-run with --deployment {personal|organizational}." \
         "(--deployment unset)"
    return 1
  fi
  if [ -z "$ARG_LANGUAGE" ]; then
    fail "--language is required" \
         "every non-interactive invocation must specify a primary language." \
         "re-run with --language NAME (use --help-non-interactive to see supported languages per platform)." \
         "(--language unset)"
    return 1
  fi

  # gov-mode rules (baseline §2.5):
  #   - Private POC is always personal (organizational + private_poc rejected).
  #   - Sponsored POC is always organizational (personal + sponsored_poc rejected).
  #   - Production is valid for both deployments.
  # Audit code-init-sh-4 + tier-crosscheck-2: previously --gov-mode was
  # required for organizational and rejected for personal, making Private
  # POC unreachable for personal deployments.
  if [ "$ARG_DEPLOYMENT" = "organizational" ] && [ -z "$ARG_GOV_MODE" ]; then
    fail "--gov-mode is required when --deployment=organizational" \
         "organizational projects must specify a governance mode." \
         "re-run with --gov-mode production or --gov-mode sponsored_poc." \
         "--deployment=organizational, --gov-mode=(unset)"
    return 1
  fi
  if [ "$ARG_DEPLOYMENT" = "organizational" ] && [ "$ARG_GOV_MODE" = "private_poc" ]; then
    fail "--gov-mode=private_poc is not valid for --deployment=organizational" \
         "Private POC is always a personal deployment (baseline §2.5)." \
         "use --deployment=personal --gov-mode=private_poc, or --deployment=organizational --gov-mode=sponsored_poc." \
         "--deployment=organizational, --gov-mode=private_poc"
    return 1
  fi
  if [ "$ARG_DEPLOYMENT" = "personal" ] && [ "$ARG_GOV_MODE" = "sponsored_poc" ]; then
    fail "--gov-mode=sponsored_poc is not valid for --deployment=personal" \
         "Sponsored POC is always an organizational deployment (baseline §2.5)." \
         "use --deployment=organizational --gov-mode=sponsored_poc, or --deployment=personal --gov-mode=private_poc." \
         "--deployment=personal, --gov-mode=sponsored_poc"
    return 1
  fi

  # remote-url required when git-host=other
  if [ "$ARG_GIT_HOST" = "other" ] && [ -z "$ARG_REMOTE_URL" ]; then
    fail "--remote-url is required when --git-host=other" \
         "the 'other' host has no API to create a repo; you must paste the URL of an existing remote." \
         "re-run with --remote-url URL." \
         "--git-host=other, --remote-url=(unset)"
    return 1
  fi

  # branch-protection-attested required when git-host=other
  if [ "$ARG_GIT_HOST" = "other" ] && [ "$ARG_BRANCH_PROTECTION_ATTESTED" != true ]; then
    fail "--branch-protection-attested is required when --git-host=other" \
         "the 'other' host cannot be API-verified; you must attest branch protection is configured." \
         "verify branch protection on the remote, then re-run with --branch-protection-attested." \
         "--git-host=other, --branch-protection-attested=false"
    return 1
  fi

  # visibility=public not allowed for organizational
  if [ "$ARG_DEPLOYMENT" = "organizational" ] && [ "$ARG_VISIBILITY" = "public" ]; then
    fail "--visibility=public is not allowed for --deployment=organizational" \
         "organizational projects must be private (force-private rule from init.sh:1713)." \
         "remove --visibility=public (or change to --visibility=private) and re-run." \
         "--deployment=organizational, --visibility=public"
    return 1
  fi

  # track=full + deployment=personal: warn, continue (matches interactive confirm-then-proceed)
  if [ "$ARG_TRACK" = "full" ] && [ "$ARG_DEPLOYMENT" = "personal" ]; then
    print_warn "Full track on a personal project is unusual; the interactive flow normally asks to confirm."
    print_warn "Proceeding because non-interactive mode treats explicit flags as confirmation."
  fi

  # language validity for platform — walk CI pipeline templates and accept only
  # languages whose template marker lists the requested platform. This mirrors
  # the interactive flow's `# solo-orchestrator: platforms=` filter (init.sh
  # collect_inputs around line 468-499) so non-interactive and interactive
  # share the single source of truth.
  #
  # Audit code-init-sh-5 + specs-plans-init-intake-noninteractive-5: the
  # previous probe asked the intake-suggestions JSON for a top-level
  # `languages` array; none of the shipped files exposed one, so the check
  # was a silent no-op and any --language value passed through.
  local _supported_for_platform=""
  local _ci_dir="$SCRIPT_DIR/templates/pipelines/ci/github"
  if [ -d "$_ci_dir" ]; then
    local _ci_yml _lname _marker _platforms_csv
    for _ci_yml in "$_ci_dir"/*.yml; do
      [ -f "$_ci_yml" ] || continue
      _lname=$(basename "$_ci_yml" .yml)
      # `other` is the catch-all fallback (matches interactive flow): always
      # accept it regardless of platform marker.
      if [ "$_lname" = "other" ]; then
        _supported_for_platform="$_supported_for_platform $_lname"
        continue
      fi
      _marker=$(head -1 "$_ci_yml")
      _platforms_csv=""
      case "$_marker" in
        *"# solo-orchestrator: platforms="*)
          _platforms_csv="${_marker#*platforms=}"
          ;;
      esac
      if [ -z "$_platforms_csv" ]; then
        # No marker — be permissive (matches interactive backwards-compat).
        _supported_for_platform="$_supported_for_platform $_lname"
      else
        case ",$_platforms_csv," in
          *",$ARG_PLATFORM,"*)
            _supported_for_platform="$_supported_for_platform $_lname"
            ;;
        esac
      fi
    done
  fi
  if [ -n "$_supported_for_platform" ]; then
    case " $_supported_for_platform " in
      *" $ARG_LANGUAGE "*) : ;;
      *)
        local _supported_csv
        _supported_csv=$(echo "$_supported_for_platform" | tr ' ' '\n' \
                         | awk 'NF' | sort -u | paste -sd, - | sed 's/,/, /g')
        fail "language '$ARG_LANGUAGE' is not supported for platform '$ARG_PLATFORM'" \
             "no CI pipeline template (templates/pipelines/ci/github/<lang>.yml) lists $ARG_PLATFORM in its platforms marker for that language." \
             "re-run with one of: $_supported_csv (or pick a different --platform)." \
             "--platform='$ARG_PLATFORM', --language='$ARG_LANGUAGE'"
        return 1 ;;
    esac
  fi

  # OS-language compatibility (mirrors interactive Linux/Swift block at
  # init.sh:506-537). Swift requires macOS (Xcode + Apple build toolchain).
  case "$OS_TYPE" in
    Linux)
      case "$ARG_LANGUAGE" in
        swift)
          fail "language '$ARG_LANGUAGE' is not supported on $OS_TYPE for platform '$ARG_PLATFORM'" \
               "Swift/iOS development requires macOS — Xcode and Apple's build toolchain are not available on Linux." \
               "re-run on a macOS host, or pick a different --language." \
               "--language='$ARG_LANGUAGE' on $OS_TYPE"
          return 1 ;;
      esac
      ;;
  esac

  # ----- Pass 3: resource validation -----

  # Required tools
  for tool in git jq node python3; do
    if ! command -v "$tool" &>/dev/null; then
      local install_cmd=""
      case "$OS_TYPE" in
        Darwin) install_cmd="brew install $tool" ;;
        Linux)  install_cmd="apt install -y $tool   # or your distro's package manager" ;;
      esac
      fail "missing required tool: $tool" \
           "non-interactive mode does not auto-install dependencies." \
           "install: $install_cmd, then re-run." \
           "--non-interactive (tool=$tool)"
      return 1
    fi
  done

  # git host CLI presence (skipped for 'other', and skipped entirely when
  # --no-remote-creation: we will not call the host API in that mode, so
  # the CLI is not actually needed).
  if [ "$ARG_NO_REMOTE_CREATION" != true ]; then
    local effective_git_host="${ARG_GIT_HOST:-github}"
    case "$effective_git_host" in
      github)
        if ! command -v gh &>/dev/null; then
          fail "missing required tool for --git-host=github: gh" \
               "the GitHub CLI is needed to create + protect the remote repo." \
               "install: brew install gh (macOS) or apt install gh (Linux), then re-run." \
               "--git-host=github"
          return 1
        fi ;;
      gitlab)
        if ! command -v glab &>/dev/null; then
          fail "missing required tool for --git-host=gitlab: glab" \
               "the GitLab CLI is needed to create + protect the remote repo." \
               "install: brew install glab (macOS), then re-run." \
               "--git-host=gitlab"
          return 1
        fi ;;
      bitbucket)
        # bitbucket uses curl + tokens; no CLI requirement
        : ;;
      other)
        : ;;
    esac
  fi

  # BL-199: resolve a bare/relative project_dir BEFORE the existence check, so
  # "already exists" tests the REAL target rather than a cwd-relative accident.
  # The early block already resolved a --project-dir supplied as a flag; this
  # call also covers the config-file source (cfg_get project_dir above), which
  # is read after the early block. The resolver is idempotent — an absolute
  # value passes through unchanged — so applying it twice is harmless.
  if [ -n "${ARG_PROJECT_DIR:-}" ]; then
    ARG_PROJECT_DIR="$(soif_resolve_target_dir "$ARG_PROJECT_DIR" "$(soif_sibling_anchor)")"
  fi

  # project_dir existence check
  local effective_project_dir="${ARG_PROJECT_DIR:-$HOME/Code/$ARG_PROJECT}"
  if [ -e "$effective_project_dir" ] && [ "$ARG_ALLOW_EXISTING_DIR" != true ]; then
    fail "project directory already exists: $effective_project_dir" \
         "non-interactive mode refuses to write into an existing directory by default." \
         "pass --allow-existing-dir to use it anyway, or pick a different --project-dir." \
         "--project-dir='$effective_project_dir'"
    return 1
  fi

  # ----- Apply defaults for inputs not set by flag or config -----
  : "${ARG_TRACK:=standard}"
  : "${ARG_GIT_HOST:=github}"
  : "${ARG_VISIBILITY:=private}"
  : "${ARG_PROJECT_DIR:=$HOME/Code/$ARG_PROJECT}"
  # Force private for organizational deployments (matches existing init.sh:1713 logic).
  if [ "$ARG_DEPLOYMENT" = "organizational" ]; then
    ARG_VISIBILITY="private"
  fi

  # Assign resolved values to the variables the rest of init.sh consumes.
  PROJECT_NAME="$ARG_PROJECT"
  PROJECT_DESCRIPTION="$ARG_DESCRIPTION"
  PLATFORM="$ARG_PLATFORM"
  TRACK="$ARG_TRACK"
  DEPLOYMENT="$ARG_DEPLOYMENT"
  GOV_MODE="$ARG_GOV_MODE"
  LANGUAGE="$ARG_LANGUAGE"
  PROJECT_DIR="$ARG_PROJECT_DIR"
  GIT_HOST="$ARG_GIT_HOST"
  VISIBILITY="$ARG_VISIBILITY"
  REMOTE_URL="$ARG_REMOTE_URL"
  BRANCH_PROTECTION_ATTESTED="$ARG_BRANCH_PROTECTION_ATTESTED"
  APPROVALS_ATTESTED="$ARG_APPROVALS_ATTESTED"
  ALLOW_EXISTING_DIR="$ARG_ALLOW_EXISTING_DIR"
  NO_REMOTE_CREATION="$ARG_NO_REMOTE_CREATION"
  ACCEPT_LOCAL_ONLY_RISK="$ARG_ACCEPT_LOCAL_ONLY_RISK"
  DEFER_REMOTE_PUSH="$ARG_DEFER_REMOTE_PUSH"

  # The interactive language_prompt() sets TEST_INTERVAL=2 mid-flow; the
  # non-interactive driver bypasses that prompt, so set the same default
  # here. Consumed at line ~1582 (build-progress.json heredoc) and ~2012
  # (template substitution) under set -u.
  TEST_INTERVAL=2

  if [ "$VALIDATE_ONLY" = true ]; then
    # Build the resolved JSON via jq for proper escaping.
    jq -n \
      --arg ts "$(date -u +%FT%TZ)" \
      --arg project "$PROJECT_NAME" \
      --arg description "$PROJECT_DESCRIPTION" \
      --arg platform "$PLATFORM" \
      --arg track "$TRACK" \
      --arg deployment "$DEPLOYMENT" \
      --arg gov_mode "$GOV_MODE" \
      --arg language "$LANGUAGE" \
      --arg project_dir "$PROJECT_DIR" \
      --arg git_host "$GIT_HOST" \
      --arg visibility "$VISIBILITY" \
      --arg remote_url "$REMOTE_URL" \
      --argjson attested "$([ "$BRANCH_PROTECTION_ATTESTED" = true ] && echo true || echo false)" \
      --argjson approvals_attested "$([ "$APPROVALS_ATTESTED" = true ] && echo true || echo false)" \
      --argjson allow_dir "$([ "$ALLOW_EXISTING_DIR" = true ] && echo true || echo false)" \
      --argjson no_remote "$([ "$NO_REMOTE_CREATION" = true ] && echo true || echo false)" \
      --argjson accept_local_only "$([ "$ACCEPT_LOCAL_ONLY_RISK" = true ] && echo true || echo false)" \
      --argjson defer_push "$([ "$DEFER_REMOTE_PUSH" = true ] && echo true || echo false)" \
      --argjson tldr_mode "$([ "$TLDR_MODE" = true ] && echo true || echo false)" \
      '{
        _validated: true,
        _resolved_at: $ts,
        project: $project,
        description: $description,
        platform: $platform,
        track: $track,
        deployment: $deployment,
        gov_mode: (if $gov_mode == "" then null else $gov_mode end),
        language: $language,
        project_dir: $project_dir,
        git_host: $git_host,
        visibility: $visibility,
        remote_url: (if $remote_url == "" then null else $remote_url end),
        branch_protection_attested: $attested,
        approvals_attested: $approvals_attested,
        allow_existing_dir: $allow_dir,
        no_remote_creation: $no_remote,
        accept_local_only_risk: $accept_local_only,
        defer_remote_push: $defer_push,
        tldr_mode: $tldr_mode
      }'
  fi
  return 0
}

# ================================================================
# MAIN
# ================================================================
main() {
  # Parse flags. Accept both "--flag value" and "--flag=value" shapes for inputs.
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run)
        DRY_RUN=true; shift ;;
      --non-interactive)
        NON_INTERACTIVE=true; shift ;;
      --validate-only)
        VALIDATE_ONLY=true; shift ;;
      --config)
        CONFIG_FILE="$2"; shift 2 ;;
      --config=*)
        CONFIG_FILE="${1#*=}"; shift ;;
      --project)
        ARG_PROJECT="$2"; shift 2 ;;
      --project=*)
        ARG_PROJECT="${1#*=}"; shift ;;
      --description)
        ARG_DESCRIPTION="$2"; shift 2 ;;
      --description=*)
        ARG_DESCRIPTION="${1#*=}"; shift ;;
      --platform)
        ARG_PLATFORM="$2"; shift 2 ;;
      --platform=*)
        ARG_PLATFORM="${1#*=}"; shift ;;
      --track)
        ARG_TRACK="$2"; shift 2 ;;
      --track=*)
        ARG_TRACK="${1#*=}"; shift ;;
      --deployment)
        ARG_DEPLOYMENT="$2"; shift 2 ;;
      --deployment=*)
        ARG_DEPLOYMENT="${1#*=}"; shift ;;
      --gov-mode)
        ARG_GOV_MODE="$2"; shift 2 ;;
      --gov-mode=*)
        ARG_GOV_MODE="${1#*=}"; shift ;;
      --language)
        ARG_LANGUAGE="$2"; shift 2 ;;
      --language=*)
        ARG_LANGUAGE="${1#*=}"; shift ;;
      --project-dir)
        ARG_PROJECT_DIR="$2"; shift 2 ;;
      --project-dir=*)
        ARG_PROJECT_DIR="${1#*=}"; shift ;;
      --git-host)
        ARG_GIT_HOST="$2"; shift 2 ;;
      --git-host=*)
        ARG_GIT_HOST="${1#*=}"; shift ;;
      --visibility)
        ARG_VISIBILITY="$2"; shift 2 ;;
      --visibility=*)
        ARG_VISIBILITY="${1#*=}"; shift ;;
      --remote-url)
        ARG_REMOTE_URL="$2"; shift 2 ;;
      --remote-url=*)
        ARG_REMOTE_URL="${1#*=}"; shift ;;
      --branch-protection-attested)
        ARG_BRANCH_PROTECTION_ATTESTED=true; shift ;;
      --approvals-attested)
        # BL-032: proactive gitlab.com Free approvals attestation.
        ARG_APPROVALS_ATTESTED=true; shift ;;
      --allow-existing-dir)
        ARG_ALLOW_EXISTING_DIR=true; shift ;;
      --no-remote-creation)
        ARG_NO_REMOTE_CREATION=true; shift ;;
      --accept-local-only-risk)
        # BL-084: light-tier only — accept a local-only project (no remote)
        # + its data-loss risk when the initial push fails.
        ARG_ACCEPT_LOCAL_ONLY_RISK=true; shift ;;
      --defer-remote-push)
        # BL-084: light-tier only — defer the push; the Phase 1→2 gate
        # will block until the remote actually has the branch.
        ARG_DEFER_REMOTE_PUSH=true; shift ;;
      --enforcement-level)
        ARG_ENFORCEMENT_LEVEL="${2:-}"; shift 2 ;;
      --enforcement-level=*)
        ARG_ENFORCEMENT_LEVEL="${1#*=}"; shift ;;
      --confirm-pitfalls)
        ARG_CONFIRM_PITFALLS=true; shift ;;
      --help-non-interactive)
        print_help_non_interactive
        exit 0 ;;
      --help|-h)
        cat <<'HELPEOF'
Usage: ./init.sh [--dry-run] [--help]                                 (interactive)
       ./init.sh --non-interactive [--config FILE] [INPUT FLAGS...]   (scriptable)

Options:
  --dry-run                Preview what will be installed and created without executing
  --help, -h               Show this help message
  --non-interactive        Enable non-interactive mode (CI / UAT / AI agents)
  --config FILE            Read JSON config (only honored with --non-interactive)
  --validate-only          Validate inputs and print resolved config; no scaffolding
  --help-non-interactive   Show full schema + JSON example + per-flag descriptions

Non-interactive mode (for CI, UAT, AI agents):
  Required (always):       --project --platform --deployment --language
  Required (conditional):  --gov-mode (when --deployment=organizational);
                           --remote-url (when --git-host=other);
                           --branch-protection-attested (when --git-host=other)
  Defaults:                --track standard, --git-host github,
                           --visibility private, --description "",
                           --project-dir "$HOME/Code/$PROJECT"
  TL;DR mode:              off unless the --config file sets "tldr_mode": true
                           (see --help-non-interactive)

Init logs are saved to <project>/.solo-orchestrator/init-TIMESTAMP.log
HELPEOF
        exit 0 ;;
      *)
        echo "Unknown option: $1" >&2
        echo "Run --help for usage." >&2
        exit 1 ;;
    esac
  done

  print_header "$VERSION"

  # BL-041 (2026-06-30): the write-permission preflight and the
  # framework-repo guard share a target-dir resolution step. Compute
  # _early_target once and feed it to BOTH checks, in the order:
  #   1. preflight_target_writable        — operator-facing
  #   2. guard_target_not_in_framework    — developer-facing
  #
  # BL-199 (2026-07-29) changed WHICH guard runs here, not the ordering.
  # init.sh used to call guard_not_in_framework, whose first arm is an
  # unconditional cwd check — which made the README's own Quick Start
  # (clone → cd solo-orchestrator → ./init.sh) impossible: the script
  # refused from inside the clone even with --project-dir pointing at a
  # benign external path. Running from the clone is now the SUPPORTED
  # flow, so init.sh guards the TARGET only. The cwd-first
  # guard_not_in_framework is untouched and still used by the six other
  # scripts / eight call sites (measured 2026-07-29:
  # `grep -rn guard_not_in_framework --include='*.sh' scripts/`), which really
  # do operate ON the cwd project.
  #
  # Rationale: a real operator who points --project-dir at an unwritable
  # location should get the relevant permission error, not the framework-
  # repo refusal. The framework-repo refusal still fires (defense-in-
  # depth) when the preflight passes, and is the actual right answer for
  # the developer scenario it was designed for.
  #
  # The previous ordering also blocked tests/edge-cases-pre-init.sh E8b:
  # the harness runs init.sh from inside the framework checkout (cwd is
  # the framework repo), so the cwd check in guard_not_in_framework fired
  # before any write-permission probe had a chance. Reordering the two
  # closes that test gap without weakening either guard.
  #
  # --dry-run skips BOTH because it never actually writes anything (the
  # preview is allowed for inspection from any context, including from
  # inside the framework repo itself).
  if [ "$DRY_RUN" != true ]; then
    # Resolve the effective target dir: explicit --project-dir wins; non-interactive
    # default is $HOME/Code/$ARG_PROJECT; interactive flow resolves later via prompt.
    # BL-199: in the interactive path this block has NO target to check — the old
    # cwd arm used to fire there and no longer exists — so create_project()'s
    # resolve+guard pair is the only gate that path passes through. That is why
    # it, not this block, is the authoritative one.
    _early_target=""
    _early_from_flag=false
    if [ -n "${ARG_PROJECT_DIR:-}" ]; then
      _early_target="$ARG_PROJECT_DIR"
      _early_from_flag=true
    elif [ "$NON_INTERACTIVE" = true ] && [ -n "${ARG_PROJECT:-}" ]; then
      _early_target="$HOME/Code/$ARG_PROJECT"
    fi

    # BL-199: resolve a bare/relative --project-dir to its sibling-of-the-clone
    # absolute form BEFORE either check, so the preflight probes the real
    # parent and the guard compares the real target. Absolute values pass
    # through unchanged, so this is a no-op for every pre-BL-199 caller.
    # Written back to ARG_PROJECT_DIR when that was the source, so the
    # downstream existence check and PROJECT_DIR assignment see the same path.
    if [ -n "$_early_target" ]; then
      _early_target="$(soif_resolve_target_dir "$_early_target" "$(soif_sibling_anchor)")"
      if [ "$_early_from_flag" = true ]; then
        ARG_PROJECT_DIR="$_early_target"
      fi
    fi
    unset _early_from_flag

    # 1. Operator-facing: write-permission preflight (BL-041 / audit
    # recommendation C). Must run BEFORE the framework-repo guard so the
    # permission failure mode is reachable from any cwd. preflight_target_writable
    # is a no-op when _early_target is empty (interactive flow resolves
    # target later; the existing downstream existence check at
    # collect_inputs_non_interactive::project_dir + create_project's
    # mkdir surface the same failure mode in that path).
    if ! preflight_target_writable "$_early_target"; then
      exit 1
    fi

    # 2. Developer-facing: TARGET-only framework guard (BL-199). Refuses when
    # the target is the framework root, inside the framework tree, or another
    # framework clone (the security-audits-1 S3 vector, preserved). This is a
    # fast-fail UX check only — create_project() runs the same guard again
    # immediately before mkdir and is the authoritative gate, because the
    # interactive and config-file paths resolve their target after this point.
    if ! guard_target_not_in_framework "$_early_target" "$SCRIPT_DIR"; then
      exit 1
    fi
    unset _early_target
  fi

  if [ "$DRY_RUN" = true ]; then
    echo -e "${YELLOW}${BOLD}DRY RUN MODE — no changes will be made${NC}"
    echo ""
  fi

  # Initialize logging to temp location (moved to project dir after creation)
  INIT_LOG_DIR=$(mktemp -d)
  init_log "$INIT_LOG_DIR"
  log_section "Prerequisites"

  # BL-016: dispatch to non-interactive collection or fall through to interactive.
  if [ "$NON_INTERACTIVE" = true ]; then
    if ! collect_inputs_non_interactive; then
      exit 1
    fi
    if [ "$VALIDATE_ONLY" = true ]; then
      exit 0
    fi
    # Derive POC_MODE from GOV_MODE for downstream consumers (existing code uses POC_MODE).
    # The interactive flow at init.sh:381 maps "Production" -> POC_MODE="" because Production
    # is the absence of POC, not a POC mode itself. Mirror that here — process-checklist.sh
    # start_phase4 treats any non-null poc_mode as a POC and blocks Phase 4.
    case "$GOV_MODE" in
      production) POC_MODE="" ;;
      *)          POC_MODE="$GOV_MODE" ;;
    esac

    # BL-030: resolve enforcement_level. Choosable iff deployment=personal;
    # otherwise forced strict. BL-129: the `organizational + private_poc`
    # branch below is defensive dead code — the gov-mode rules above reject
    # that combo ("Private POC is always personal"), so this arm only fires
    # on a hand-edited manifest; do not describe it as a choosable tier.
    ENFORCEMENT_LEVEL="$ARG_ENFORCEMENT_LEVEL"
    [ "$ARG_CONFIRM_PITFALLS" = true ] && CONFIRM_PITFALLS=1
    _bl030_choosable=0
    if [ "$DEPLOYMENT" = "personal" ]; then _bl030_choosable=1; fi
    if [ "$DEPLOYMENT" = "organizational" ] && [ "$POC_MODE" = "private_poc" ]; then _bl030_choosable=1; fi
    if [ "$_bl030_choosable" = "0" ]; then
      if [ -n "$ENFORCEMENT_LEVEL" ] && [ "$ENFORCEMENT_LEVEL" != "strict" ]; then
        print_warn "BL-030: --enforcement-level '$ENFORCEMENT_LEVEL' ignored — deployment/poc_mode forces strict."
      fi
      ENFORCEMENT_LEVEL="strict"
    else
      [ -z "$ENFORCEMENT_LEVEL" ] && ENFORCEMENT_LEVEL="strict"
      case "$ENFORCEMENT_LEVEL" in
        strict) ;;
        light|no)
          if [ "$CONFIRM_PITFALLS" != "1" ]; then
            print_fail "BL-030: non-interactive downgrade to '$ENFORCEMENT_LEVEL' requires --confirm-pitfalls."
            exit 1
          fi
          ;;
        *)
          print_fail "BL-030: unknown --enforcement-level '$ENFORCEMENT_LEVEL' (expected: no | light | strict)."
          exit 1
          ;;
      esac
    fi
    # Pass 3 of collect_inputs_non_interactive already verified required tools.
  else
    if [ -n "$CONFIG_FILE" ]; then
      print_warn "--config requires --non-interactive; ignoring config file"
    fi
    if [ -n "$ARG_PROJECT$ARG_PLATFORM$ARG_DEPLOYMENT$ARG_LANGUAGE" ]; then
      print_warn "Input flags require --non-interactive; ignoring (interactive flow will prompt)"
    fi
    check_prerequisites
    collect_project_info
  fi

  # BL-180-ENFORCEMENT-DEFAULT: resolve ENFORCEMENT_LEVEL for EVERY path.
  # The `# BL-030: resolve enforcement_level` block above lives inside the
  # NON_INTERACTIVE arm, and the interactive arm (check_prerequisites +
  # collect_project_info) has no enforcement-level prompt anywhere — so a
  # hand-run `./init.sh` used to reach prepare_initial_state_for_commit with
  # ENFORCEMENT_LEVEL still at its top-of-file "". That empty value flowed
  # verbatim into the manifest, into the bypass-audit enforcement_level_set
  # row, and made the `[ "$ENFORCEMENT_LEVEL" = "strict" ]` guard around
  # install-filesystem-gates.sh --install a silent no-op: every interactively
  # scaffolded project was born with NO commit-time gate while every
  # lib-mediated diagnostic reported it as strict (read_enforcement_level maps
  # "" → strict). It was also self-concealing — upgrade-project.sh's BL-030
  # backfill could not repair it (see # BL-180-BACKFILL-EMPTY there).
  #
  # STRICT IS THE RIGHT DEFAULT, not merely a safe one: strict is what the
  # non-interactive arm already resolves to when no --enforcement-level is
  # supplied (both its forced arm and its choosable arm's own `-z` default),
  # so this makes the two entry points agree instead of inventing a tier.
  #
  # INERT FOR THE NON-INTERACTIVE ARM: that arm assigns ENFORCEMENT_LEVEL on
  # every one of its branches before falling through here, so the `-z` guard
  # never fires there and an explicit `--enforcement-level light` survives
  # untouched. Proven, not asserted — see T5/T6 of
  # tests/test-bl180-interactive-enforcement.sh.
  #
  # CONFIRM_PITFALLS is deliberately NOT given the same treatment: its
  # top-of-file default is already 0, it is only ever read as permission to
  # DOWNGRADE, and the interactive arm offers no downgrade to permit — so 0
  # is the correct interactive resolution and defaulting it to anything else
  # would widen the bypass surface rather than close it.
  [ -z "$ENFORCEMENT_LEVEL" ] && ENFORCEMENT_LEVEL="strict"

  log_section "Project Configuration"
  log_line "Project: $PROJECT_NAME"
  log_line "Platform: $PLATFORM"
  log_line "Language: $LANGUAGE"
  log_line "Track: $TRACK"
  log_line "Deployment: $DEPLOYMENT"
  log_line "POC Mode: ${POC_MODE:-none}"
  log_line "TL;DR mode: $TLDR_MODE"

  if [ "$DRY_RUN" = true ]; then
    dry_run_summary
  else
    log_section "Tool Resolution & Installation"
    resolve_and_install_tools

    log_section "Project Creation"
    # BL-109-CURRENCY: start a fresh render-base scratch file BEFORE create_project
    # so the render sites inside it (A2 template copies, PROJECT_INTAKE, CLAUDE.md)
    # can stash {template sha, output sha} for the birth stamp.
    soif_currency_renderbase_init
    create_project

    # BL-030: persist enforcement_level + deployment + poc_mode to manifest,
    # initialize detection baseline, audit-row the level set, and (if strict)
    # install the filesystem gate.
    bl030_finalize_init

    # Move log to project directory
    if [ -d "$PROJECT_DIR" ] && [ -n "$LOG_FILE" ]; then
      mkdir -p "$PROJECT_DIR/.solo-orchestrator"
      local final_log="$PROJECT_DIR/.solo-orchestrator/$(basename "$LOG_FILE")"
      mv "$LOG_FILE" "$final_log"
      LOG_FILE="$final_log"
      log_line "Log relocated to project directory"
      rmdir "$INIT_LOG_DIR" 2>/dev/null || true
    fi

    bash "$PROJECT_DIR/scripts/verify-install.sh" --auto-fix || true
    # BL-064: if any tracked failure occurred during the run, replace the
    # "Setup Complete" banner with "Setup INCOMPLETE" and surface a
    # non-zero exit so wrapper scripts that gate downstream actions on
    # init.sh succeeding observe the gap. record_init_failure callers
    # (the create_and_protect_remote outer wrap; the Guardrails clone and
    # install and the hook roster, `## BL-403:`) populate the
    # INIT_FAILURES array; see init.sh header block for the contract.
    if [ "${#INIT_FAILURES[@]}" -gt 0 ]; then
      print_init_failures_summary
      finalize_log
      return 2
    fi
    print_next_steps
  fi

  finalize_log
}

# Resolve host/visibility/mode from --git-host / --visibility flags, intake
# answers, or interactive prompts. Sets globals consumed by both
# prepare_initial_state_for_commit and create_and_protect_remote so the
# resolution happens exactly once per init.
_resolve_host_visibility_mode() {
  # BL-016: prefer non-interactive top-level variables when set.
  if [ -n "${GIT_HOST:-}" ]; then
    _RESOLVED_HOST="$GIT_HOST"
  elif [ -f .claude/intake-progress.json ]; then
    _RESOLVED_HOST=$(jq -r '.answers.git_host // empty' .claude/intake-progress.json 2>/dev/null || echo "")
  fi
  if [ -n "${VISIBILITY:-}" ]; then
    _RESOLVED_VISIBILITY="$VISIBILITY"
  elif [ -f .claude/intake-progress.json ]; then
    _RESOLVED_VISIBILITY=$(jq -r '.answers.repo_visibility // empty' .claude/intake-progress.json 2>/dev/null || echo "")
  fi

  # BL-204-REMOTE-WHY (finding 8): nothing upstream of the choice explained
  # what a remote is FOR. Say it before the prompt, not inside the failure arm.
  if [ -z "${_RESOLVED_HOST:-}" ]; then
    print_info "About this question: your remote is your backup — the copy that lives"
    print_info "somewhere other than this machine. If this disk dies and there is no"
    print_info "remote, every bit of the work is gone."
  fi
  # Fallback: prompt inline if neither source supplied a value (interactive mode only).
  [ -z "${_RESOLVED_HOST:-}" ]       && _RESOLVED_HOST=$(prompt_choice "Git host:" "github" "gitlab" "bitbucket" "other")

  # BL-204-VISIBILITY-EXPLAIN (finding 6): the bare `private|public` prompt
  # never said what either word means, and never said that private on a
  # free-tier personal GitHub account forfeits branch protection — a cost that
  # only reappears much later as an attestation prompt with no context.
  if [ -z "${_RESOLVED_VISIBILITY:-}" ]; then
    _bl204_explain_visibility
  fi
  [ -z "${_RESOLVED_VISIBILITY:-}" ] && _RESOLVED_VISIBILITY=$(prompt_choice "Repository visibility:" "private" "public")

  # Map DEPLOYMENT "organizational" → "org" for consistency with spec
  _RESOLVED_MODE="$DEPLOYMENT"
  [ "$_RESOLVED_MODE" = "organizational" ] && _RESOLVED_MODE="org"
  # Org forces private
  if [ "$_RESOLVED_MODE" = "org" ] && [ "$_RESOLVED_VISIBILITY" != "private" ]; then
    print_warn "Org mode forces private visibility (overriding '$_RESOLVED_VISIBILITY')"
    _RESOLVED_VISIBILITY="private"
  fi

  # BL-204-PROBE-AT-SELECT (finding 5): the host choice is SETTLED at this
  # point — probe the CLI/credentials NOW rather than leaving the discovery to
  # create_and_protect_remote, which runs after every remaining prompt has
  # been answered and after the whole project tree has been scaffolded.
  _bl204_probe_host_at_selection "$_RESOLVED_HOST"
}

# ================================================================
# BL-204-VISIBILITY-PERSIST — record the visibility answer for the wizard
# ================================================================
# R-BL204-2: `.claude/intake-progress.json::answers.repo_visibility` had
# exactly ONE writer in the whole repo — the intake wizard itself. init
# RESOLVED the visibility (from --visibility, from a config file, or from its
# own prompt) and then dropped it on the floor. So on every real first run the
# wizard's BL-204-PREFILL lookup found nothing and blind-asked, which is the
# precise thing finding 7 exists to stop: the user answers, then gets asked
# again as if the answer never saved.
#
# Writing it here also feeds scripts/check-gate.sh, which reads the same key
# with a silent `// "private"` default — a public repo was being described as
# private there for the same reason.
#
# NEVER CLOBBER OPERATOR STATE. If the file exists and parses, merge into
# .answers and keep every other key. If it exists and does NOT parse, do
# nothing at all: an unreadable progress file is the operator's to recover,
# and overwriting it with a one-key stub would destroy a part-finished intake.
_bl204_persist_visibility_answer() {
  local visibility="${1:-}"
  [ -n "$visibility" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local prog=".claude/intake-progress.json"
  mkdir -p .claude 2>/dev/null || return 0
  local tmp built
  tmp=$(mktemp) || return 0
  if [ -f "$prog" ]; then
    jq empty "$prog" >/dev/null 2>&1 || { rm -f "$tmp"; return 0; }
    built=$(jq --arg v "$visibility" '.answers = ((.answers // {}) + {repo_visibility: $v})' "$prog") \
      || { rm -f "$tmp"; return 0; }
  else
    built=$(jq -n --arg v "$visibility" '{answers: {repo_visibility: $v}}') \
      || { rm -f "$tmp"; return 0; }
  fi
  printf '%s\n' "$built" > "$tmp" && mv "$tmp" "$prog"   # BL-204-VISIBILITY-PERSIST-WRITE
  rm -f "$tmp" 2>/dev/null || true
  return 0
}

# ================================================================
# BL-204-VISIBILITY-EXPLAIN — plain-language private vs public
# ================================================================
# Kept verbatim in step with the wizard's copy of this text
# (scripts/intake-wizard.sh::_bl204_explain_visibility). Two prompts, one
# explanation — a user who meets the question in either place gets the same
# words, including the free-tier cost.
_bl204_explain_visibility() {
  print_info "Who can see this code?"
  print_info "  private — only you and the people you invite can see the code. Most projects."
  print_info "  public  — anyone on the internet can read the code. Only you can change it."
  print_info ""
  print_info "One trade-off worth knowing before you choose:"
  print_info "  On a free personal GitHub account, a PRIVATE repo cannot have branch protection"
  print_info "  (the safety rail that stops accidental force-pushes and deletions of main)."
  print_info "  If you pick private on a free account, the framework will later ask you to"
  print_info "  attest that you follow those rules by hand instead. A PUBLIC repo on the same"
  print_info "  free account gets the real thing, and so does a private repo on a paid plan."
}

# ================================================================
# BL-204-PROBE-AT-SELECT — probe the host at the moment of choice
# ================================================================
# BL-204 finding 5: `host_require_cli` ran ONLY immediately before
# `host_create_repo`, so choosing a host whose CLI is missing (or whose
# credentials are not exported — bitbucket without BITBUCKET_API_TOKEN is the
# audited case) was discovered many prompts later. This probe runs at the
# selection point and is ADVISORY: it always returns 0, because the
# pre-create probe in create_and_protect_remote is still the decisive gate and
# still records the failure via record_init_failure. Making this one fatal
# would move the gate and change the exit contract; making it loud is enough
# to fix the discovery problem the finding actually describes.
_bl204_probe_host_at_selection() {
  local host="${1:-}"
  # Nothing to probe when no remote will be created.
  [ "${NO_REMOTE_CREATION:-false}" = true ] && return 0
  case "$host" in
    github|gitlab|bitbucket) ;;
    *) return 0 ;;   # 'other' has no CLI to probe
  esac
  local dispatcher="$SCRIPT_DIR/scripts/lib/host.sh"
  local driver="$SCRIPT_DIR/scripts/host-drivers/$host.sh"
  if [ ! -f "$dispatcher" ] || [ ! -f "$driver" ]; then
    return 0
  fi
  # Subshell: the driver defines host_* functions, and create_and_protect_remote
  # sources them itself later. Keeping them out of this scope means the probe
  # cannot change which implementation the create path ends up running.
  local probe_out probe_rc
  probe_out=$(
    # shellcheck disable=SC1090
    source "$dispatcher"
    # shellcheck disable=SC1090
    source "$driver"
    host_require_cli 2>&1
  ) && probe_rc=0 || probe_rc=$?
  if [ "$probe_rc" -eq 0 ]; then
    # Deliberately not "CLI found": bitbucket has no CLI, it checks exported
    # credentials. One sentence that is true for all three drivers.
    print_ok "Your $host access is set up and working."
    return 0
  fi
  echo ""
  print_warn "The tools for '$host' are not ready yet — found this while checking your choice."
  print_info "Telling you now rather than after the rest of the questions: this is what"
  print_info "stops the backup copy of your project from being created."
  [ -n "$probe_out" ] && printf '%s\n' "$probe_out" >&2
  print_info "Setup will keep going and try again when it creates the repository."
  print_info "If it still is not ready then, the project stays on this machine and you can"
  print_info "finish the remote later with: scripts/check-gate.sh --repair"
  echo ""
  return 0
}

# Lay down ALL durable state BEFORE the chore-init commit so it is captured
# atomically. Combines what used to be (a) create_and_protect_remote's early
# manifest seed (host/mode), (b) bl030_finalize_init's manifest BL-030 fields
# + bypass-audit init row + filesystem gate install. The chore-init commit
# now includes manifest with all fields, bypass-audit.json with the init
# row, and the filesystem-gate hooks when strict.
prepare_initial_state_for_commit() {
  [ -d "$PROJECT_DIR" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0

  _resolve_host_visibility_mode

  mkdir -p .claude

  # R-BL204-2: persist the resolved visibility so the intake wizard can
  # CONFIRM it instead of blind-asking. The host needs no equivalent — it
  # lands in .claude/manifest.json a few lines below, which is where the
  # wizard's BL-204-PREFILL reads it from. Visibility has no manifest field,
  # so without this line the prefill has nothing to find.
  _bl204_persist_visibility_answer "$_RESOLVED_VISIBILITY"   # BL-204-VISIBILITY-PERSIST

  # Seed manifest with all framework-managed fields. remote_url stays "" until
  # create_and_protect_remote actually creates the repo; if it doesn't, the
  # empty value is the documented "no remote" sentinel. `tldr_mode` (`## BL-312:`)
  # is always written, true or false, so the choice is on record either way;
  # it is on the adoption driver's Solo key list (`# BL-311-SOLO-KEYS`).
  local poc_val
  if [ -n "$POC_MODE" ]; then
    poc_val="$POC_MODE"
  else
    poc_val=""
  fi
  local manifest=".claude/manifest.json"
  if [ -f "$manifest" ]; then
    local tmp
    tmp=$(mktemp)
    if [ -n "$poc_val" ]; then
      jq --arg h "$_RESOLVED_HOST" --arg m "$_RESOLVED_MODE" \
         --arg dep "$DEPLOYMENT" --arg pm "$poc_val" --arg lvl "$ENFORCEMENT_LEVEL" --argjson tl "$TLDR_MODE" \
         '. + {host:$h, mode:$m, remote_url:"", deployment:$dep, poc_mode:$pm, enforcement_level:$lvl, tldr_mode:$tl}' \
         "$manifest" > "$tmp" && mv "$tmp" "$manifest"
    else
      jq --arg h "$_RESOLVED_HOST" --arg m "$_RESOLVED_MODE" \
         --arg dep "$DEPLOYMENT" --arg lvl "$ENFORCEMENT_LEVEL" --argjson tl "$TLDR_MODE" \
         '. + {host:$h, mode:$m, remote_url:"", deployment:$dep, poc_mode:null, enforcement_level:$lvl, tldr_mode:$tl}' \
         "$manifest" > "$tmp" && mv "$tmp" "$manifest"
    fi
  else
    if [ -n "$poc_val" ]; then
      jq -n --arg h "$_RESOLVED_HOST" --arg m "$_RESOLVED_MODE" \
            --arg dep "$DEPLOYMENT" --arg pm "$poc_val" --arg lvl "$ENFORCEMENT_LEVEL" --argjson tl "$TLDR_MODE" \
            '{host:$h, mode:$m, remote_url:"", deployment:$dep, poc_mode:$pm, enforcement_level:$lvl, tldr_mode:$tl}' \
        > "$manifest"
    else
      jq -n --arg h "$_RESOLVED_HOST" --arg m "$_RESOLVED_MODE" \
            --arg dep "$DEPLOYMENT" --arg lvl "$ENFORCEMENT_LEVEL" --argjson tl "$TLDR_MODE" \
            '{host:$h, mode:$m, remote_url:"", deployment:$dep, poc_mode:null, enforcement_level:$lvl, tldr_mode:$tl}' \
        > "$manifest"
    fi
  fi

  # BL-109-CURRENCY: stamp the currency inventory block (design v1.1 §2-L0) into
  # .claude/manifest.json at birth, immediately AFTER the framework-managed
  # manifest seed above. Additive — every pre-existing field (soloFrameworkCommit
  # / frameworkCommit / host / mode / … pins included) is preserved. files{} is
  # derived MECHANICALLY from the shipped-set parsers and hashed from the
  # just-scaffolded project tree (all cp/render/hook steps precede this call);
  # render bases were captured AT the render sites into
  # $SOIF_CURRENCY_RENDERBASE_FILE. This is the UNIVERSAL birth site —
  # prepare_initial_state_for_commit runs on EVERY path (incl.
  # --no-remote-creation), unlike the soloFrameworkCommit stamp, which is
  # remote-path-only (see the S1 PR body's declared deviation). Skipped as a
  # no-op when jq is unavailable (same contract as the soloFrameworkCommit stamp).
  # Re-stamping on sync/apply (soloFrameworkPath refresh) is S3a — out of scope.
  # BL-110-PIN-UNIVERSAL — birth-stamp .claude/manifest.json.soloFrameworkCommit
  # at the UNIVERSAL seed site (this function runs on EVERY path, including
  # --no-remote-creation), fixing BL-110: the stamp's old home inside
  # create_and_protect_remote() sat AFTER that function's --no-remote-creation
  # early return, so every hermetic scaffold was born with NO pin — degrading
  # the entire Currency System (BL-109) and --sync-framework drift reporting.
  # Same contract as before: camelCase, sits BESIDE CDF's frameworkCommit;
  # skipped with a note when the framework dir isn't a git checkout (sync
  # treats absent as unpinned); idempotent (skip when already present).
  if [ "$(jq -r '.soloFrameworkCommit // ""' "$manifest" 2>/dev/null)" = "" ]; then
    if git -C "$SCRIPT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
      _solo_fw_commit="$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || echo "")"
      if [ -n "$_solo_fw_commit" ]; then
        jq --arg c "$_solo_fw_commit" '.soloFrameworkCommit = $c' "$manifest" > "$manifest.tmp" \
          && mv "$manifest.tmp" "$manifest"
      fi
      unset _solo_fw_commit
    else
      print_info "solo-orchestrator framework dir is not a git checkout — skipping soloFrameworkCommit birth-stamp"
    fi
  fi

  soif_currency_stamp "$manifest" "$SCRIPT_DIR/init.sh" "$SCRIPT_DIR" "." "$LANGUAGE" "$SCRIPT_DIR"   # BL-109-CURRENCY load-bearing stamping call

  # Seed bypass-audit.json with the init enforcement_level_set row.
  [ -f .claude/bypass-audit.json ] || echo "[]" > .claude/bypass-audit.json
  local _ts _row _tmp
  _ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  _row=$(jq -nc \
    --arg ts "$_ts" \
    --arg lvl "$ENFORCEMENT_LEVEL" \
    --arg confirmed "$CONFIRM_PITFALLS" \
    '{timestamp:$ts, session_id:null, type:"enforcement_level_set", actor:"framework",
      enforcement_level_at_event:$lvl,
      details:{level:$lvl, confirmed_pitfalls:($confirmed=="1"), source:"init"},
      user_response:"n/a", final_outcome:"recorded_only"}')
  _tmp=$(mktemp)
  jq --argjson r "$_row" '. + [$r]' .claude/bypass-audit.json > "$_tmp" \
    && mv "$_tmp" .claude/bypass-audit.json

  # Install filesystem gate when strict (puts the hook in .git/hooks/ before
  # the chore-init commit so the marker block is consistent with the rest of
  # the BL-030 surface).
  if [ "$ENFORCEMENT_LEVEL" = "strict" ]; then
    # BL-209-INSTALLER-STDERR — stdout suppressed, stderr NOT. The installer's
    # refusals name the cause and the repair (a configured core.hooksPath, an
    # uncreatable hooks dir, a non-repo); `2>&1` threw all of that away and left
    # the operator with "strict enforcement degraded" and nothing to act on,
    # which is the same opaque failure BL-209 exists to end.
    bash "$SCRIPT_DIR/scripts/install-filesystem-gates.sh" --install "$PROJECT_DIR" >/dev/null || \
      print_warn "BL-030: filesystem-gate install failed — strict enforcement degraded (the installer's reason is above)."
  fi
}

# Capture any post-remote state writes (manifest.remote_url update, branch-
# protection attestation, phase2_init.steps_completed) in a chore-finalize
# commit so the working tree stays clean after init.sh exits. No-op when
# nothing changed (e.g. --no-remote-creation, which sets remote_url to the
# same "" already in HEAD).
finalize_init_commit() {
  [ -d "$PROJECT_DIR/.git" ] || return 0
  if [ -z "$(git status --porcelain 2>/dev/null)" ]; then
    return 0
  fi
  git add -A
  git commit -q --no-verify -m "chore: record host setup outcome (init finalize)" 2>/dev/null || true
  # Refresh detection baseline to the finalize commit so subsequent commits
  # are correctly detected as new work, not as init-time activity.
  ( git rev-parse HEAD 2>/dev/null > .claude/last-checked-commit.txt ) || true
}

# Legacy entry point. Pre-fix this function did all the BL-030 state writes
# (manifest fields, bypass-audit init row, filesystem gate install) AFTER
# the chore-init commit, leaving them uncommitted. The writes have moved
# into prepare_initial_state_for_commit so they land in the initial commit.
# The function is retained as a no-op so any external caller continues to
# work; the baseline refresh now happens in create_project after each
# commit point (chore-init + chore-finalize) so this is correctly redundant.
bl030_finalize_init() {
  return 0
}

main "$@"
