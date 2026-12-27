#!/usr/bin/env bash
set -euo pipefail

# Solo Orchestrator — PreToolUse hook for commit gating
# Blocks git commit and gh pr create when process checklist is incomplete.
# Registered as a PreToolUse hook on Bash tool calls.
#
# Input: Claude Code passes tool input JSON on stdin
# Output:
#   - No output = allow
#   - JSON with permissionDecision: "deny" = block

# ── BL-370: early-exit fast path ─────────────────────────────────────
# BL-370-FASTPATH. This hook is registered on `"matcher": "Bash"` with no
# filter, so it runs on EVERY Bash tool call. Measured on the 72357274 tree, a
# call no arm can concern (`ls -la`) cost 33 ms: fifteen `echo | grep` spawns
# for classifiers that could not match (~22 ms), the SCRIPT_DIR resolution,
# four library sources and the parse of this file. Everything below that can
# deny, warn or write inspects nothing but the command text (and `.cwd`, only
# once a commit or PR was classified), so a command holding NONE of the
# substrings every arm's trigger needs cannot reach any arm, and is allowed
# here for the price of bash start + `cat` + `jq`. Everything else falls
# through UNCHANGED: same read, same body, same verdicts.
#
# THE PREDICATE IS SUBSTRING-ONLY AND DELIBERATELY OVER-INCLUSIVE. `git` as a
# bare substring, not a word: `_is_git_commit` matches `echo digit commit`
# (the `i` satisfies its `[^"']` anchor), so a word boundary here would be
# narrower than the gate and allow what the gate denies. The four tokens are
# what every arm's trigger text contains — `git` (commit, push --force, and
# every sub-filter that runs after them), `gh` (pr create, repo create
# --push), `process-checklist` (--reset), `SOIF_` (the four env-override
# assignments). A `case` glob and not `grep`: no fork, no locale, and `*`
# spans newlines so a heredoc commit is seen wherever the token sits.
#
# `## BL-399:` THE TOKENS MATCH IN ANY LETTER CASE (`# BL-399-FASTPATH-NOCASE`).
# On a case-insensitive disk — the macOS default — `GIT commit -n` and
# `GH pr new` run git and gh (measured: git 2.54.0 and gh 2.102.0 on APFS), and
# the classifier below reads the command word that way. A case-sensitive glob
# here allowed those before any arm ran. `shopt -s nocasematch` is a builtin, so
# no fork (measured: an invalid option name on bash 3.0.22; the same answers on
# 3.1.23, 3.2.57, 4.0.44, 5.2.37 and 5.3.20), and the caller's setting is put
# back AS FOUND before the body, whose own `case` statements are
# case-sensitive. The predicate line itself is unchanged. The cost: a command
# holding a token only in capitals (`echo HIGH`, `GH_TOKEN=…`) now reaches the
# body, which allows it as it allows `echo digit` (measured, one call: 8 ms on
# the fast path, 30 ms through the body).
# NOT CLOSED HERE: this predicate reads the raw text, while the classifier
# reads the words the shell makes of it. A command word split by quotes or a
# backslash (`g\it commit -n`) therefore holds no token and is allowed here,
# unless `git` stands somewhere else in the text. `## BL-399:` records it, with
# what stripping those characters first would cost.
#
# SYNC OBLIGATION — a new arm that inspects the command MUST add the token its
# trigger needs to `# BL-370-FASTPATH-PREDICATE`, or it never runs for a
# command without one. tests/test-bl370-gate-fast-path.sh derives every
# command-inspecting site from this file and goes red when one's trigger
# carries no token, and runs this gate against itself with the fence below
# stripped over a corpus of commands; the fence is what it strips, so keep the
# whole fast path — and nothing else — between the BEGIN and END markers.
#
# Only the argument-less PreToolUse invocation takes this path. `--help` and
# `--terminal-mode` read no stdin and must not start to; any other flag set
# reaches the body's own read, exactly as before. stdin can be read ONCE, so
# the body's read is skipped when this one ran (`# BL-370-FASTPATH-READ-ONCE`).
#
# Extract the bash command from the JSON input. Claude Code passes (verified
# against /anthropics/claude-code docs 2026-04-25):
#   {"session_id": "...", "tool_name": "Bash", "tool_input": {"command": "..."}, ...}
# Fall back to the legacy ".command" path so older test fixtures and any
# manual JSON invocations continue to work. One reader for both call sites.
_soif_read_tool_input() {   # BL-370-READ-INPUT
  INPUT=$(cat)
  COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // .command // empty' 2>/dev/null)
}
_bl370_read=0
# BL-370-FASTPATH-BEGIN
if [ $# -eq 0 ]; then
  _soif_read_tool_input
  _bl370_read=1
  _bl399_nocase=0
  shopt -q nocasematch && _bl399_nocase=1
  shopt -s nocasematch   # BL-399-FASTPATH-NOCASE — `GIT commit`, `Gh pr new`: a case-insensitive disk runs them
  case "$COMMAND" in
    *git*|*gh*|*process-checklist*|*SOIF_*) ;;   # BL-370-FASTPATH-PREDICATE — may concern an arm: fall through
    *) exit 0 ;;   # BL-370-FASTPATH-ALLOW — no arm's trigger TEXT is here: allow, silently. As the body would, with one exception: the body's classifiers also read the WORDS (`## BL-399:`), so with this line off the body denies `g\it commit -n`, which holds no token (residual 8 there)
  esac
  [ "$_bl399_nocase" -eq 1 ] || shopt -u nocasematch   # BL-399-FASTPATH-RESTORE-CASE — as found: the body's own `case` arms stay case-sensitive
fi
# BL-370-FASTPATH-END

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# BL-233 WP-B: the accumulation predicates, shared with check-phase-gate.sh so
# this warning cannot drift from the gate it is warning about.
#
# GUARDED, in this file's own idiom (see tdd-classify.sh above), and the
# degradation is DELIBERATE. A bare `source` here was measured taking the whole
# commit gate down in any project installed before this lib existed: on the
# PreToolUse path it exits non-zero before ANY check runs — remote, TDD,
# Build Loop, all of it — and on the commit-msg path it blocks every commit with
# a bash error whose rc is 1, so `soif_ledger_blocked` never records the block
# either. Silently disabling every gate in the file is the exact
# non-enforcement class `## BL-233:` exists to remove, so the accumulation
# WARNING no-ops when the lib is absent and every other gate keeps running.
# Safe because this arm is warn-only; the phase gate is where it blocks.
SOIF_ACCUM_LIB_LOADED=0
if [ -f "$SCRIPT_DIR/lib/accumulation.sh" ]; then
  # shellcheck source=scripts/lib/accumulation.sh
  . "$SCRIPT_DIR/lib/accumulation.sh"
  SOIF_ACCUM_LIB_LOADED=1
fi

# BL-072 Phase C1: shared TDD file-classification core. Sourced (not
# re-implemented) so the live gate below and the dogfood replay
# (tests/test-helpers/dogfood-bl072-replay.sh) classify changed paths
# identically. Absent (e.g. an older installed project) -> the detector
# no-ops, which is safe because C1 is WARN-only. Prefer the project-local
# copy, fall back to the framework copy.
for _tdd_lib in "$SCRIPT_DIR/lib/tdd-classify.sh"; do
  if [ -f "$_tdd_lib" ]; then
    # shellcheck source=scripts/lib/tdd-classify.sh
    . "$_tdd_lib"
    break
  fi
done
unset _tdd_lib

# Brownfield adoption WP3 — the in-core enabling arms. Sourced for the
# `adopted` flag accessor and the pre-adoption BOUND that the BL-072 arm below
# consults. Absent (an older installed project, or a checkout that predates
# adoption) -> the helper is simply undefined and the arm no-ops via its
# `command -v` guard, which is the safe direction: no exemption.
for _adopt_lib in "$SCRIPT_DIR/lib/adoption-stamp.sh"; do
  if [ -f "$_adopt_lib" ]; then
    # shellcheck source=scripts/lib/adoption-stamp.sh
    . "$_adopt_lib"
    break
  fi
done
unset _adopt_lib

# ── BL-176: git-dir-aware path resolution ────────────────────────────
# In a LINKED GIT WORKTREE `.git` is a FILE (a `gitdir:` pointer), not a
# directory, and the per-worktree state git writes around commit time —
# MERGE_HEAD / CHERRY_PICK_HEAD / REVERT_HEAD / COMMIT_EDITMSG — lives in
# `<main-checkout>/.git/worktrees/<name>/`. Every literal `.git/<NAME>` path in
# this file was therefore BLIND inside a worktree, with two OPPOSITE failure
# directions: the sentinel skips silently stopped firing (over-strict: a resumed
# merge/cherry-pick/revert was spuriously refused) while the COMMIT_EDITMSG read
# silently returned the EMPTY STRING, which made BOTH message-scoped commit-msg
# gates no-op entirely (a real gate loss). `git rev-parse --git-path <name>` is
# the correct resolution: it has existed since git 2.5 (2015) and returns
# `.git/<name>` VERBATIM in a normal checkout, so it is a drop-in there. The
# literal fallback keeps a git too old (or too broken) to answer behaving
# exactly as this script did before.
_soif_git_path() {   # BL-176-GITPATH
  local p=""
  p=$(git rev-parse --git-path "$1" 2>/dev/null) || p=""
  [ -n "$p" ] || p=".git/$1"
  printf '%s' "$p"
}

# _derivative_resume_in_progress — 0 iff git has a merge / cherry-pick / revert
# in flight for THIS working tree. A derivative commit REPLAYS an
# already-reviewed change rather than authoring one, so every commit gate passes
# it through. The sentinel FILE is the only signal available when such a resume
# is finished with a plain `git commit`: no merge/revert/cherry-pick keyword
# appears in the command string for the PreToolUse command-string filters to
# catch, and at commit-msg time there is no command string at all.
#
# ONE helper, FIVE call sites (BL-176 rider item 3). The previous five-way
# duplication is exactly what let the sentinel SETS drift apart: BL-172 extended
# two of the five to the full three-sentinel set and the other three stayed
# MERGE_HEAD-only. Adding a sentinel here now reaches every gate at once — and
# `bl006_check` / `lints_check` gained CHERRY_PICK_HEAD + REVERT_HEAD by this
# consolidation (BL-176 rider item 2), matching their commit-msg siblings.
_derivative_resume_in_progress() {
  [ -f "$(_soif_git_path MERGE_HEAD)" ] && return 0
  [ -f "$(_soif_git_path CHERRY_PICK_HEAD)" ] && return 0   # BL-172-RESUME-SENTINELS
  [ -f "$(_soif_git_path REVERT_HEAD)" ] && return 0        # BL-172-RESUME-SENTINELS
  return 1
}

# ── BL-072 Phase C2: tier-keyed TDD-ordering hard block ──────────────
# C1 (PR #163) shipped the detector in WARN-only measurement mode. C2 makes it
# a real gate whose severity is keyed on the project TIER:
#   • BYPASSABLE tier (Personal / Private-POC): WARN only; the bypass is LOGGED
#     to .claude/tdd-warn-ledger.jsonl (that log IS the audit trail).
#   • NON-bypassable tier (Sponsored-POC / Production): HARD BLOCK, unless the
#     operator attests the exception (SOLO_TDD_ATTESTED=1) — which is RECORDED
#     to .claude/process-state.json::tdd_attestations[] (attested, not silenced
#     — BL-032/071 lineage).
# The hard block is emitted on the git COMMIT-MSG hook surface, reached via
# `pre-commit-gate.sh --terminal-mode --tdd-only` (a non-zero exit aborts the
# commit). commit-msg is the only git-hook point where .git/COMMIT_EDITMSG holds
# the CURRENT commit message — a pre-commit hook sees a STALE message (git
# writes it after pre-commit), which is why the message-scoped gate cannot live
# there. The PreToolUse path keeps its C1 WARN detector as a pre-execution
# measurement heads-up (it reads the subject from the Bash command, not the
# hook file); the commit-msg hook is the enforcement point for both agent and
# human commits. These helpers are defined up here so the --terminal-mode block
# below (which runs and exits before the PreToolUse body) can call them.

# _bl072_tier_bypassable
# BL-084-TIER-KEY. SYNC SIBLINGS — keep these three semantically identical:
#   init.sh::_bl084_tier_bypassable  ·  scripts/check-phase-gate.sh Phase 1->2
#   push gate  ·  this predicate. Bypass-eligibility is the ACTUAL project tier
#   (deployment + poc_mode from .claude/phase-state.json), NEVER `track`:
#   BL-084 proved `track` is spoofable (--track light on a sponsored/production
#   project). This reads the file directly (the siblings read shell/local vars
#   they already hold); the SEMANTICS — not the read mechanism — must match.
#
# MOTHERSHIP SAFETY (hard requirement): a missing .claude/phase-state.json OR a
# missing/empty deployment key => BYPASSABLE (WARN-only). solo-orchestrator
# itself runs this hook on every commit and is NOT a framework-scaffolded
# project; C2 must NEVER hard-block a repo that has no scaffolded tier.
#
# Returns 0 (BYPASSABLE) iff deployment != organizational AND
# poc_mode != sponsored_poc. Returns 1 (NON-bypassable) otherwise.
_bl072_tier_bypassable() {
  local ps=".claude/phase-state.json"
  local deployment="" poc_mode=""
  if [ -f "$ps" ] && command -v jq >/dev/null 2>&1; then
    deployment=$(jq -r '.deployment // ""' "$ps" 2>/dev/null || echo "")
    poc_mode=$(jq -r '.poc_mode // ""' "$ps" 2>/dev/null || echo "")
    [ "$deployment" = "null" ] && deployment=""
    [ "$poc_mode" = "null" ] && poc_mode=""
  fi
  # Mothership safety: no scaffolded tier -> bypassable (never hard-block).
  [ -z "$deployment" ] && return 0
  if [ "$deployment" = "organizational" ] || [ "$poc_mode" = "sponsored_poc" ]; then  # BL-084-TIER-KEY
    return 1
  fi
  return 0
}

# _tdd_triggers <subject> <staged_name_status>
# Returns 0 iff the commit should TRIGGER the TDD gate:
#   • subject is a feat/fix/refactor Conventional-Commit,
#   • the staged set (git name-status) has >=1 implementation file and 0 test
#     files (deletions / *.md / lockfiles already excluded by the classifier),
#   • AND no test rode earlier on the branch (git diff <base>...HEAD).
# Pure detection, mode-independent: both the PreToolUse WARN path and the
# --terminal-mode enforcement call it (single source of truth). set -e safe.
# _tdd_note_key_exempt <base> <from_key> — one line on stderr when, and ONLY
# when, the branch-axis exemption was measured against an integration_branch
# read from .claude/manifest.json. A silent exemption sourced from a tracked
# file is the framework's own `# BL-147` shape; a keyless project is unchanged.
_tdd_note_key_exempt() {   # BL-286-EXEMPT-BY-KEY
  [ "${2:-0}" -eq 1 ] || return 0
  echo "[note] BL-072 TDD ordering: EXEMPT on the branch axis — a test rode earlier on this branch, measured against integration_branch '$1' from .claude/manifest.json. That key is a tracked file; if it does not name this project's real trunk, this exemption is wrong." >&2
}

_tdd_triggers() {
  local subject="$1" staged="$2"
  echo "$subject" | grep -qE '^(feat|fix|refactor)(\([^)]*\))?!?:' || return 1
  command -v _bl072_classify_status >/dev/null 2>&1 || return 1
  local counts n_impl n_test
  counts=$(printf '%s\n' "$staged" | _bl072_classify_status)
  n_impl=${counts#IMPL:}; n_impl=${n_impl%% *}
  n_test=${counts##*TEST:}
  [ "${n_impl:-0}" -gt 0 ] 2>/dev/null || return 1
  [ "${n_test:-0}" -eq 0 ] 2>/dev/null || return 1
  # BL-107-RUST-INLINE-TESTS — content probe for languages whose tests live
  # INSIDE implementation files. Idiomatic Rust unit tests are inline
  # (#[cfg(test)] mod / #[test] fn), invisible to the path-only classifier —
  # so once the commit-msg gate is installed for rust (BL-107 universal
  # install), a correctly-TDD'd inline-test commit would FALSE-BLOCK without
  # this. A staged .rs diff whose ADDED lines carry a test attribute counts
  # as test evidence. Lives HERE (the gate), not in tdd-classify.sh: the
  # classifier lib is contractually a pure function of the path set (C1
  # live/replay parity); the C2 gate may consult git content the replay never
  # sees. Cheap: runs only when the path classifier found zero tests AND .rs
  # files are staged.
  #
  # The attribute family (verifier-hardened): std #[test]/#[test_case]/
  # #[cfg(test)] plus #![cfg(test)], cfg(all(test,…))/cfg(any(test,…)), the
  # runtime family (#[tokio::test], #[async_std::test], #[actix_rt::test],
  # #[googletest::test] — anything ::test]), and the popular harness macros
  # (rstest, wasm_bindgen_test, quickcheck, proptest). --no-ext-diff is
  # LOAD-BEARING: a `git config diff.external` viewer (difftastic-style)
  # otherwise replaces the patch and blinds the probe, false-blocking EVERY
  # inline-test commit.
  local _bl107_attr_re='^\+.*#!?\[(test|cfg\((all\(|any\()?test|([A-Za-z_][A-Za-z0-9_]*::)+test\]|rstest|wasm_bindgen_test|quickcheck|proptest)'
  if printf '%s\n' "$staged" | grep -qE '\.rs([[:space:]]|$)'; then
    if git diff --no-ext-diff --cached -U0 -- '*.rs' 2>/dev/null | grep -qE "$_bl107_attr_re"; then
      return 1
    fi
  fi
  # BL-286-INTEGRATION-BRANCH — the branch axis asks "did a test ride EARLIER
  # on this branch", which needs the branch's OWN base. That base was the
  # literal `main`. On a project whose integration branch is not `main`, the
  # range stops being "this branch" and becomes the whole divergence between
  # `main` and the real trunk, so `b_test` is almost always > 0 and the
  # classifier returns 1 (EXEMPT) on every commit. The gate is installed,
  # reports healthy, and never fires.
  #
  # This FAILS OPEN, which is why it matters more than a wrong number: an
  # UNRESOLVABLE base already skips the axis and falls through to fire
  # (fail-closed, correct, unchanged below). A resolvable-but-WRONG base is
  # the dangerous case, and it is the common one, because `main` usually
  # exists even where it is not the trunk.
  #
  # Read an explicit key and nothing else. `origin/HEAD` was considered and
  # rejected: it is local config, so a governance gate keyed on it is
  # configurable by the thing it governs, and inferring a trunk is the class
  # of guess `adopt-intake.sh` refuses ("a fact nobody gave"). An ABSENT key
  # therefore resolves to today's behaviour EXACTLY, byte-identical for every
  # existing project, rather than to something cleverer that could be wrong.
  #
  # Stated precisely, because it is tempting to overclaim here: this does NOT
  # satisfy BL-221 in the direction that matters. On a wrong-trunk project with
  # no key — which is EVERY project today, since nothing writes it yet — the
  # absent key still resolves to `main` and the gate stays inert, which is the
  # permissive answer. Always-firing on an absent key is not available either:
  # it would false-block every keyless main-trunk project. What this guarantees
  # is byte-identity and no NEW permissive resolution; closing the keyless case
  # needs a writer, and this ships the reader without picking one.
  local _ib="" _ib_from_key=0
  if [ -f .claude/manifest.json ] && command -v jq >/dev/null 2>&1; then
    _ib=$(jq -r '.integration_branch // ""' .claude/manifest.json 2>/dev/null || echo "")
  fi
  if [ -n "$_ib" ]; then _ib_from_key=1; else _ib="main"; fi

  # BRANCH REFS ONLY, AND LOUD WHEN THE KEY DECIDES. Two things a review found
  # after the block above was written, both measured:
  #   * `rev-parse --verify` accepts ANY revision spec. A key naming a tag,
  #     `HEAD~50` or a sha resolved, widened `<base>...HEAD` until it held a
  #     test, and the non-bypassable block became rc 0 with zero bytes of
  #     output and no ledger row. `refs/heads/` and `refs/remotes/origin/`
  #     accept a branch and nothing else.
  #   * a REAL branch cut behind the tests does the same, and no read-side
  #     check can tell a wrong trunk from a right one. What it can do is stop
  #     being silent: when the key — a tracked file in the repo the gate
  #     governs — is what exempted the commit, say so and name the base.
  #     Keyless projects print nothing new, so the B-case byte-identity holds.
  local base=""
  if git rev-parse --verify --quiet "refs/heads/$_ib" >/dev/null 2>&1; then
    base="$_ib"
  elif git rev-parse --verify --quiet "refs/remotes/origin/$_ib" >/dev/null 2>&1; then
    base="origin/$_ib"
  fi
  if [ -n "$base" ]; then
    local branch_status bcounts b_test
    branch_status=$(git diff --name-status "$base"...HEAD 2>/dev/null || true)
    bcounts=$(printf '%s\n' "$branch_status" | _bl072_classify_status)
    b_test=${bcounts##*TEST:}
    if [ "${b_test:-0}" -gt 0 ] 2>/dev/null; then
      _tdd_note_key_exempt "$base" "$_ib_from_key"   # BL-286-EXEMPT-BY-KEY
      return 1
    fi
    # BL-107-RUST-INLINE-TESTS (branch axis): a test that rode EARLIER on the
    # branch may be an inline .rs test — same content probe over base...HEAD
    # (same attribute family + --no-ext-diff rationale as the staged probe).
    if printf '%s\n' "$branch_status" | grep -qE '\.rs([[:space:]]|$)'; then
      if git diff --no-ext-diff -U0 "$base"...HEAD -- '*.rs' 2>/dev/null | grep -qE "$_bl107_attr_re"; then
        _tdd_note_key_exempt "$base" "$_ib_from_key"   # BL-286-EXEMPT-BY-KEY
        return 1
      fi
    fi
  fi
  return 0
}

# tdd_ledger_row_ext <subject> <impl_files> <status>
# Append one tier-aware row to .claude/tdd-warn-ledger.jsonl. status ∈
# bypassed|attested|blocked. Keeps would_block:true for C1 continuity and adds
# deployment/poc_mode + the disposition flags. Never fails the caller.
tdd_ledger_row_ext() {
  local subject="$1" files="$2" status="$3"
  command -v jq >/dev/null 2>&1 || return 0
  local ledger=".claude/tdd-warn-ledger.jsonl"
  [ -d .claude ] || mkdir -p .claude 2>/dev/null || return 0
  local files_json
  files_json=$(printf '%s\n' "$files" | grep -v '^[[:space:]]*$' | jq -R . 2>/dev/null | jq -s . 2>/dev/null) || return 0
  [ -n "$files_json" ] || files_json='[]'
  local dep="" poc=""
  if [ -f .claude/phase-state.json ]; then
    dep=$(jq -r '.deployment // ""' .claude/phase-state.json 2>/dev/null || echo "")
    poc=$(jq -r '.poc_mode // ""' .claude/phase-state.json 2>/dev/null || echo "")
    [ "$dep" = "null" ] && dep=""
    [ "$poc" = "null" ] && poc=""
  fi
  local bypassed=false attested=false blocked=false
  case "$status" in
    bypassed) bypassed=true ;;
    attested) attested=true ;;
    blocked)  blocked=true ;;
  esac
  local row
  row=$(jq -cn \
    --arg date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg subject "$subject" \
    --arg deployment "$dep" \
    --arg poc_mode "$poc" \
    --argjson files "$files_json" \
    --argjson bypassed "$bypassed" \
    --argjson attested "$attested" \
    --argjson blocked "$blocked" \
    '{date:$date, subject:$subject, files:$files, would_block:true, deployment:$deployment, poc_mode:$poc_mode, bypassed:$bypassed, attested:$attested, blocked:$blocked}' 2>/dev/null) || return 0
  printf '%s\n' "$row" >> "$ledger" 2>/dev/null || return 0
  return 0
}

# tdd_record_attestation <subject> <impl_files> <reason>
# Atomically append {date,subject,reason,files} to
# .claude/process-state.json::tdd_attestations[] (tmp+mv, BL-071 lineage).
# Returns 0 on a durable write, 1 on ANY failure — the caller MUST be loud and
# REFUSE the commit on failure (attested, never silently passed).
tdd_record_attestation() {
  local subject="$1" files="$2" reason="$3"
  command -v jq >/dev/null 2>&1 || return 1
  [ -d .claude ] || mkdir -p .claude 2>/dev/null || return 1
  local ps=".claude/process-state.json"
  if [ ! -f "$ps" ]; then
    printf '%s\n' '{}' > "$ps" 2>/dev/null || return 1
  fi
  local files_json
  files_json=$(printf '%s\n' "$files" | grep -v '^[[:space:]]*$' | jq -R . 2>/dev/null | jq -s . 2>/dev/null) || return 1
  [ -n "$files_json" ] || files_json='[]'
  local tmp="$ps.tmp.$$"
  if jq \
      --arg date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg subject "$subject" \
      --arg reason "$reason" \
      --argjson files "$files_json" \
      '.tdd_attestations = ((.tdd_attestations // []) + [{date:$date, subject:$subject, reason:$reason, files:$files}])' \
      "$ps" > "$tmp" 2>/dev/null && mv "$tmp" "$ps" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

# tdd_emit_warn_term <subject> <impl_files>  — bypassable-tier WARN (stderr).
tdd_emit_warn_term() {
  local subject="$1" files="$2" type
  type=$(printf '%s' "$subject" | sed -nE 's/^(feat|fix|refactor).*/\1/p')
  {
    echo "[WARN] BL-072 TDD ordering: '$type:' commit ships implementation without a matching test."
    echo "[WARN]   Subject: $subject"
    echo "[WARN]   Tier is BYPASSABLE (personal / private POC) — allowing, but the bypass is LOGGED"
    echo "[WARN]   to .claude/tdd-warn-ledger.jsonl. On a sponsored-POC / production tier this commit"
    echo "[WARN]   WOULD BE BLOCKED. Impl files with no accompanying test (none earlier on the branch):"
    printf '%s\n' "$files" | grep -v '^[[:space:]]*$' | sed 's/^/[WARN]     - /' || true
  } >&2
}

# tdd_emit_fail_term <subject> <impl_files>  — non-bypassable-tier BLOCK (stderr).
tdd_emit_fail_term() {
  local subject="$1" files="$2" type
  type=$(printf '%s' "$subject" | sed -nE 's/^(feat|fix|refactor).*/\1/p')
  {
    echo "[FAIL] BL-072 TDD ordering: '$type:' commit ships implementation without a matching test."
    echo "[FAIL]   Subject: $subject"
    echo "[FAIL]   Tier is NON-bypassable (sponsored POC / production) — test-first ordering is ENFORCED."
    echo "[FAIL]   Impl files with no accompanying test (none earlier on the branch):"
    printf '%s\n' "$files" | grep -v '^[[:space:]]*$' | sed 's/^/[FAIL]     - /' || true
    echo "[FAIL]   Write the failing test first (test-driven), then re-commit."
    echo "[FAIL]   To attest a legitimate exception (RECORDED to tdd_attestations[], not silenced):"
    echo "[FAIL]     SOLO_TDD_ATTESTED=1 SOLO_TDD_REASON='<why a same-commit test is impractical>' git commit ..."
    echo "[FAIL]   The commit is BLOCKED."
  } >&2
}

# tdd_terminal_enforce  — the tier-keyed gate, invoked from the generated
# COMMIT-MSG hook via `--terminal-mode --tdd-only`. Reads the prospective
# subject from COMMIT_MSG (from .git/COMMIT_EDITMSG, which is CURRENT at
# commit-msg time) and the staged name-status from git. Returns 0 to ALLOW
# (silent / WARN / attested), 1 to BLOCK (caller exits 1 -> git aborts commit).
tdd_terminal_enforce() {
  # Derivative commit: a merge / cherry-pick / revert in progress REPLAYS an
  # already-reviewed change — not a TDD-authoring event. Mirror the sibling
  # bl006_terminal_enforce sentinel set (git writes these at commit-msg time; a
  # resumed cherry-pick/revert committed with a plain `git commit` presents no
  # command string, so the sentinel file is the only signal here). BL-172.
  # BL-176: resolved through `git rev-parse --git-path`, so the skip also fires
  # inside a linked worktree, where the literal `.git/<NAME>` test was blind.
  _derivative_resume_in_progress && return 0   # BL-176-RESUME-SKIP-TDDTERM
  command -v _tdd_triggers >/dev/null 2>&1 || return 0   # classifier absent -> no-op (safe)

  local subject staged_status
  subject=$(printf '%s\n' "${COMMIT_MSG:-}" | head -n 1)
  staged_status=$(git diff --cached --name-status 2>/dev/null || true)

  local _fire=0
  _tdd_triggers "$subject" "$staged_status" && _fire=1   # BL-072-TDD-DETECT
  [ "$_fire" = "1" ] || return 0

  local impl_files
  impl_files=$(printf '%s\n' "$staged_status" | _bl072_impl_files)

  # ── Brownfield adoption: the PRE-ADOPTION exemption ────────────────
  # BF-ADOPT-TDD-BEGIN
  # Design §5.3 classifies TDD ordering as kind (c) — INHERENTLY HISTORICAL.
  # The ordering of an adoptee's 2023 commits is not a re-runnable fact, so
  # nothing is measured for it; what is recorded instead is a dated exemption
  # SCOPED to commits at or before the adoption commit. That scope is the whole
  # design: soif_adoption_pre_adoption_commit owns the bound, and an unbounded
  # version of this arm would be a permanent TDD waiver wearing an adoption
  # badge (§4.5: no arm anywhere exempts a commit written after adoption day).
  #
  # THIS IS ONE ARM AND IT CHANGES NOTHING ELSE (§9). The trigger predicate
  # (_tdd_triggers), the tier behaviour (_bl072_tier_bypassable and both
  # emitters) and the ledger rows are untouched — this arm deliberately writes
  # NO ledger row, because the row vocabulary is part of what §9 keeps fixed.
  # It is placed AFTER the trigger so it only ever speaks when the gate would
  # otherwise fire, and BEFORE the tier split because the exemption is a fact
  # about history, not a severity.
  #
  # HONEST LIMIT, stated rather than implied: kind (c)'s forward equivalent is
  # the test-debt ledger and its ratchet (§5.4). WP5b SHIPPED it — the ledger is
  # written at adoption and both arms exist — but NOTHING CALLS IT FROM HERE and
  # nothing will: the ratchet is module code under scripts/lib/adopt/ and this
  # file is core, so a call from here is the `core -> module` edge M3 forbids
  # and scripts/lint-module-dependencies.sh reds on. The commit-time caller is
  # WP7's, in the ADOPTED project. Until it lands the arms are a command an
  # operator or a CI step runs, and this exemption's forward counterpart is
  # therefore real but not automatic. The arm here claims only what it does: it
  # exempts pre-adoption commits and nothing else.
  #
  # The decision is computed FIRST and the guard is a single line, so the
  # dual-direction mutation proof can neuter exactly one line without splicing
  # a multi-line `if` condition into nonsense — a "one-line" edit that lands
  # mid-continuation changes the parse, not the semantics, and a proof built on
  # it measures the wrong thing. `A && B && var=1` is set -e safe (the AND-OR
  # list exemption), and it is the shape the BL-072 `_fire=1` line above uses.
  local _bf_preadopt=0
  command -v soif_adoption_pre_adoption_commit >/dev/null 2>&1 \
    && soif_adoption_pre_adoption_commit && _bf_preadopt=1
  if [ "$_bf_preadopt" = "1" ]; then   # BF-ADOPT-TDD-GUARD
    {
      echo "[OK] BL-072 TDD ordering: PRE-ADOPTION commit — exempt (brownfield adoption, design §5.3 kind (c))."
      echo "[OK]   Subject: $subject"
      echo "[OK]   This commit sits at or before the adoption commit recorded in"
      echo "[OK]   .claude/manifest.json::adoption.adoptedAtCommit. Commits written after"
      echo "[OK]   adoption day are fully enforced — this exemption does not extend to them."
    } >&2
    return 0
  fi
  # BF-ADOPT-TDD-END

  if _bl072_tier_bypassable; then
    tdd_emit_warn_term "$subject" "$impl_files"
    tdd_ledger_row_ext "$subject" "$impl_files" bypassed
    return 0
  fi

  # NON-bypassable tier — attested escape or hard block.  # BL-072-TDD-ENFORCE
  if [ "${SOLO_TDD_ATTESTED:-0}" = "1" ]; then
    local reason="${SOLO_TDD_REASON:-unspecified - attested via SOLO_TDD_ATTESTED}"
    if tdd_record_attestation "$subject" "$impl_files" "$reason"; then
      tdd_ledger_row_ext "$subject" "$impl_files" attested
      echo "[OK] BL-072 TDD ordering: NON-bypassable tier, but the exception was ATTESTED and RECORDED to .claude/process-state.json::tdd_attestations[] (reason: $reason). Commit allowed (recorded, not silenced)." >&2
      return 0
    fi
    # LOUD failure — an attested escape MUST be on the record; never a silent pass.
    echo "[FAIL] BL-072 TDD ordering: SOLO_TDD_ATTESTED=1 but the attestation could NOT be recorded to .claude/process-state.json (jq/write failure). REFUSING the commit — an attested escape must be durably logged. Fix the write error (disk/permissions/jq) and retry, or add the missing test." >&2
    return 1
  fi

  tdd_emit_fail_term "$subject" "$impl_files"
  tdd_ledger_row_ext "$subject" "$impl_files" blocked
  return 1   # BL-072-TDD-ENFORCE (hard block)
}
# ── end BL-072 Phase C2 block ────────────────────────────────────────

# ── BL-010: BL-006 Build-Loop commit-message check at the commit-msg surface ──
# BL-006 (PR #15) enforces "a feat: commit requires an active, sufficiently
# complete Build Loop". Until now it ran ONLY on the AI-tooling PreToolUse
# surface (bl006_check, far below). Editor-opened commits (`git commit` with no
# -m) and human-terminal commits never faced it — the residual BL-010 closes.
# This function runs the SAME policy subcommand
# (process-checklist.sh --check-commit-message) at COMMIT-MSG time, where
# .git/COMMIT_EDITMSG holds the CURRENT message, so it reaches exactly those two
# populations. It is invoked from the --tdd-only commit-msg surface (the
# generated commit-msg hook) alongside the C2 TDD gate.
#
# SEMANTIC PARITY with the PreToolUse bl006_check: identical delegate, identical
# message (first line / subject), identical block conditions and remediation.
# Derivative commits that the PreToolUse path passes through via command-string
# filters are passed through here via their commit-msg-time git sentinels
# (MERGE_HEAD / CHERRY_PICK_HEAD / REVERT_HEAD). MOTHERSHIP SAFETY: two layers —
# (1) no-op when the project has no scripts/process-checklist.sh (a repo that
# predates BL-006, or the framework repo itself, which is NOT a scaffolded
# project); (2) check_commit_message phase-gates (current_phase < 2 -> exit 0).
# Returns 0 to ALLOW, non-zero to BLOCK (caller exits 1 -> git aborts commit).
bl006_terminal_enforce() {
  # Derivative commits: git writes these sentinels at commit-msg time. Mirrors
  # the PreToolUse bl006_check merge/revert/cherry-pick pass-throughs (the
  # PreToolUse path detects them from the command string; at commit-msg time the
  # sentinel files are the equivalent, current signal). BL-176: git-dir-aware,
  # so the skip fires inside a linked worktree too.
  _derivative_resume_in_progress && return 0   # BL-176-RESUME-SKIP-BL006TERM
  # BL-087-MOTHERSHIP-PASS — the framework repo is NOT a scaffolded project,
  # but it DOES contain scripts/process-checklist.sh, so the "no checklist ->
  # no-op" layer below cannot protect it: the delegate would hard-refuse via
  # guard_not_in_framework (rc=1) and, with a commit-msg hook installed in the
  # framework repo itself, every feat:/fix: commit would brick. Detect the
  # framework root with the guard's OWN signature (keep in sync with
  # helpers-core.sh::guard_not_in_framework::_gnif_dir_is_framework) and pass
  # GRACEFULLY — with a receipt, because a silent pass is indistinguishable
  # from a gate that never ran.
  if [ -f init.sh ] \
     && grep -q "Solo Orchestrator — Project Initialization Script" init.sh 2>/dev/null \
     && [ -d templates/generated ]; then
    echo "[note] BL-006 message gate: framework repo detected (not a scaffolded project) — Build-Loop message enforcement not applicable here. Commit allowed." >&2
    return 0
  fi
  # No project checklist -> nothing to enforce (safe no-op). CWD-relative on
  # purpose: the commit-msg hook runs from the project root, and this must NOT
  # resolve to the framework's own copy for a repo that has no scaffolded state.
  [ -x scripts/process-checklist.sh ] || return 0
  local subject rc=0
  subject=$(printf '%s\n' "${COMMIT_MSG:-}" | head -n 1)
  # Delegate the policy decision to the SAME subcommand the PreToolUse surface
  # uses (identical block conditions + Case A/B remediation). Fold the delegate's
  # stdout into stderr so its whole message reaches the terminal (git hooks
  # ignore stdout). A non-zero exit propagates -> the caller aborts the commit.
  bash scripts/process-checklist.sh --check-commit-message "$subject" >&2 || rc=$?   # BL-010-COMMITMSG-BL006
  return "$rc"
}
# ── end BL-010 block ─────────────────────────────────────────────────

# BL-030: --terminal-mode invocation from .git/hooks/framework-gate.sh.
# Reads commit message from .git/COMMIT_EDITMSG instead of stdin JSON;
# reads staged files from `git diff --cached` instead of tool-input;
# emits human-readable diagnostics to stderr instead of JSON to stdout.
TERMINAL_MODE=0
# --tdd-only (BL-072 C2 + BL-010): scope a --terminal-mode invocation to the
# two MESSAGE-SCOPED commit-msg gates — the tier-keyed TDD-ordering gate
# (BL-072) AND the BL-006 Build-Loop commit-message check (BL-010) — while
# skipping the full process-checklist + operator-side lints that plain
# --terminal-mode runs. The generated commit-msg hook uses
# `--terminal-mode --tdd-only`, so it runs both real gates WITHOUT newly pulling
# the full checklist/lint stack into a hook that never carried them. The flag
# name is retained (rather than renamed) for backward-compat with commit-msg
# hooks already installed by init.sh: those keep working and pick up the added
# BL-006 enforcement as soon as their scripts/pre-commit-gate.sh is refreshed.
TDD_ONLY=0
# BL-171-COMMITMSG-EMIT: opt-in. Under --tdd-only, a GENUINE refusal exits with a
# gate-specific code — 3 = BL-072 TDD-ordering block, 4 = BL-006 Build-Loop
# message block — so the emitted commit-msg hook can name the refused gate in the
# bypass-audit ledger (details.gate = commitmsg_tdd / commitmsg_buildloop).
# Default OFF preserves the historical "non-zero = block, value = 1" contract for
# every direct/other caller; only the generated commit-msg hook passes the flag.
EMIT_BLOCKED_GATE=0
# BL-096-GATE-HELP (F6): a real --help surface. Before this, `--help` fell
# through to the PreToolUse stdin-JSON path and exited 0 SILENTLY — the one
# script whose flag names are load-bearing had no way to explain them. Help
# must exit before any gate logic runs (hooks never pass --help).
for arg in "$@"; do
  if [ "$arg" = "--help" ] || [ "$arg" = "-h" ]; then
    cat <<'GATEHELP'
Usage: pre-commit-gate.sh [--terminal-mode] [--tdd-only | --commit-msg-gates]

Surfaces:
  (no flags)          PreToolUse hook mode: reads tool-input JSON on stdin,
                      emits JSON verdicts on stdout. Not for manual use.
  --terminal-mode     Git-hook/terminal mode: reads staged files from
                      `git diff --cached`, prints diagnostics to stderr.
                      Runs the message-INDEPENDENT pre-commit gates plus the
                      process checklist and operator-side lints. Runs NO
                      message-scoped gate (BL-119: a pre-commit hook sees a
                      STALE .git/COMMIT_EDITMSG).
  --tdd-only          With --terminal-mode: run ONLY the two MESSAGE-SCOPED
                      commit-msg gates — the BL-072 tier-keyed TDD-ordering
                      gate AND the BL-006 Build-Loop commit-message check
                      (BL-010). Despite the name it is NOT TDD-only; the name
                      is retained for back-compat with commit-msg hooks
                      already installed by init.sh (BL-096).
  --commit-msg-gates  Honest-name alias for --tdd-only (BL-096). Identical
                      behavior; new hooks and humans should prefer this name.
  --emit-blocked-gate With --tdd-only: on a block, exit with a gate-specific
                      code (3 = BL-072 TDD ordering, 4 = BL-006 Build Loop) so
                      the emitted commit-msg hook can record which gate refused
                      in the bypass-audit ledger (BL-171). Off by default; all
                      other callers see the plain "block == exit 1" contract.

Exit codes: 0 = allow the commit, non-zero = block (the diagnostic names the
gate that refused). With --emit-blocked-gate the block code is 3 (TDD) / 4
(Build Loop); without it, every block is exit 1.
GATEHELP
    exit 0
  fi
done
for arg in "$@"; do
  case "$arg" in
    --terminal-mode) TERMINAL_MODE=1 ;;
    # BL-096-COMMITMSG-ALIAS: --commit-msg-gates is the honest name for what
    # this mode runs (BL-072 TDD ordering + BL-006 Build-Loop message check);
    # --tdd-only is retained for hooks already installed by init.sh.
    --tdd-only|--commit-msg-gates) TDD_ONLY=1 ;;
    --emit-blocked-gate) EMIT_BLOCKED_GATE=1 ;;   # BL-171-COMMITMSG-EMIT
  esac
done

if [ "$TERMINAL_MODE" -eq 1 ]; then
  PROJECT_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "[FAIL] not a git repo" >&2; exit 1; }
  cd "$PROJECT_ROOT"
  # BL-176: resolve through the gitdir that actually serves THIS working tree.
  # The literal path read the empty string inside a linked worktree (`.git` is a
  # gitdir POINTER FILE there), which silently disabled BOTH message-scoped
  # gates below — an empty subject matches no conventional-commit prefix, so the
  # BL-072 TDD hard block and the BL-006 Build-Loop check both no-opped. That is
  # an OPEN-direction failure (a gate that does not run), unlike the sentinel
  # skips, and this repo's own `.claude/worktrees/agent-*` flow sat in it.
  COMMIT_MSG=$(cat "$(_soif_git_path COMMIT_EDITMSG)" 2>/dev/null || echo "")   # BL-176-GITPATH-EDITMSG

  # BL-072 Phase C2: tier-keyed TDD-ordering gate. Runs ONLY under --tdd-only,
  # which is how the generated COMMIT-MSG hook invokes the gate. commit-msg time
  # is the ONLY git-hook point where .git/COMMIT_EDITMSG holds the CURRENT commit
  # message (a pre-commit hook sees a STALE message — git writes it AFTER
  # pre-commit runs), and the staged index is still intact there. Plain
  # --terminal-mode (strict-mode framework-gate.sh, chained into .git/hooks/
  # pre-commit) is deliberately left untouched — running the message-scoped TDD
  # gate there would misread the subject. Called in an `if` condition so a
  # non-zero return means "hard block" without set -e aborting mid-function.
  if [ "$TDD_ONLY" -eq 1 ]; then
    if ! tdd_terminal_enforce; then
      # BL-171-COMMITMSG-EMIT: name the refused gate for the commit-msg hook's
      # ledger row without changing the flag-less "block == exit 1" contract.
      if [ "$EMIT_BLOCKED_GATE" -eq 1 ]; then exit 3; fi
      exit 1
    fi
    # BL-010: the commit-msg surface ALSO runs the BL-006 Build-Loop
    # commit-message check (bl006_terminal_enforce, defined above), extending
    # BL-006 enforcement to editor-opened and human-terminal commits. Same
    # policy as the PreToolUse surface; a non-zero return aborts the commit.
    if ! bl006_terminal_enforce; then
      if [ "$EMIT_BLOCKED_GATE" -eq 1 ]; then exit 4; fi   # BL-171-COMMITMSG-EMIT
      exit 1
    fi
    exit 0
  fi

  # BL-119-NO-MSG-AT-PRECOMMIT — plain --terminal-mode deliberately runs NO
  # commit-message check. Its only call site is framework-gate.sh at PRE-COMMIT
  # time, where .git/COMMIT_EDITMSG still holds a PREVIOUS commit's subject
  # (git writes the new message AFTER pre-commit runs). Classifying by that
  # stale subject bricked a strict repo (Dogfood-2 F-DF2-006): after any landed
  # feat: commit, EVERY subsequent commit — docs:, chore:, test:, pure
  # Markdown — was blocked as "'feat(...)' — no Build Loop active", and the
  # gate's own printed remedies are refused/forbidden on the strict tiers. The
  # message-scoped gates (BL-072 TDD ordering + BL-006 Build-Loop check) run
  # at the COMMIT-MSG surface (--tdd-only above), the only git-hook point where
  # the message is CURRENT. Message-independent gates still run at pre-commit:
  # process-checklist --check-commit-ready (framework-gate step 1) and the
  # operator-side lints below. Do not "restore" a message check here — any
  # message this path can read is the wrong one.

  # --- Cycle-8 slot-5: operator-side lint promotion (terminal-mode) ---
  # All four CI lints fire on user-terminal commits too:
  #   - counter-antipattern        (PR #72)
  #   - backlog-references         (PR #76)
  #   - fix-functions-stderr       (cycle-8 wave-3 slot-5, this PR)
  #   - raw-read-prompt            (cycle-8 wave-3 slot-5, this PR)
  # SKIP_LINT=1 escape mirrors the PreToolUse path.
  if [ "${SKIP_LINT:-0}" = "1" ]; then
    echo "[pre-commit-gate] SKIP_LINT=1 set — bypassing all pre-commit lints (counter-antipattern, backlog-references, fix-functions-stderr, raw-read-prompt, tests-registered, no-live-remote-in-tests)" >&2
  else
    # Counter-antipattern: prefer project-local copy (framework installs
    # the script alongside pre-commit-gate.sh in scripts/), fall back to
    # the framework's own copy when running from the framework repo.
    CA_LINT=""
    for cand in "$PROJECT_ROOT/scripts/lint-counter-antipattern.sh" \
                "$SCRIPT_DIR/lint-counter-antipattern.sh"; do
      [ -f "$cand" ] && { CA_LINT="$cand"; break; }
    done
    if [ -n "$CA_LINT" ]; then
      if ! ca_out=$(bash "$CA_LINT" 2>&1); then
        echo "[FRAMEWORK GATE — strict mode] counter-antipattern lint failed:" >&2
        echo "$ca_out" >&2
        echo "" >&2
        echo "To bypass anyway:  SKIP_LINT=1 git commit ..." >&2
        exit 1
      fi
    fi

    # BL-119-NO-MSG-AT-PRECOMMIT (part 2, BL-133): the backlog-references lint
    # used to run here in --pre-commit-mode, fed from $COMMIT_MSG — the SAME
    # stale previous-commit subject the removed classifier read. A previous
    # commit citing a since-renumbered/bogus BL id blocked the CURRENT innocent
    # commit (adversarial-verifier repro, 2026-07-17). Message-scoped BR
    # checking survives on the PreToolUse surface, which parses the CURRENT
    # message from the command. Do not re-add a message consumer to this path.

    # fix-functions-stderr: full-tree scan, no message dependency.
    FF_LINT=""
    for cand in "$PROJECT_ROOT/scripts/lint-fix-functions-stderr.sh" \
                "$SCRIPT_DIR/lint-fix-functions-stderr.sh"; do
      [ -f "$cand" ] && { FF_LINT="$cand"; break; }
    done
    if [ -n "$FF_LINT" ]; then
      if ! ff_out=$(bash "$FF_LINT" 2>&1); then
        echo "[FRAMEWORK GATE — strict mode] fix-functions-stderr lint failed:" >&2
        echo "$ff_out" >&2
        echo "" >&2
        echo "To bypass anyway:  SKIP_LINT=1 git commit ..." >&2
        exit 1
      fi
    fi

    # raw-read-prompt: full-tree scan, no message dependency.
    RR_LINT=""
    for cand in "$PROJECT_ROOT/scripts/lint-raw-read-prompt.sh" \
                "$SCRIPT_DIR/lint-raw-read-prompt.sh"; do
      [ -f "$cand" ] && { RR_LINT="$cand"; break; }
    done
    if [ -n "$RR_LINT" ]; then
      if ! rr_out=$(bash "$RR_LINT" 2>&1); then
        echo "[FRAMEWORK GATE — strict mode] raw-read-prompt lint failed:" >&2
        echo "$rr_out" >&2
        echo "" >&2
        echo "To bypass anyway:  SKIP_LINT=1 git commit ..." >&2
        exit 1
      fi
    fi

    # tests-registered (BL-038): every tests/test-*.sh must be invoked
    # by an aggregator (or carry an EXEMPT marker). Full-tree scan, no
    # message dependency. See scripts/lint-tests-registered.sh header.
    TR_LINT=""
    for cand in "$PROJECT_ROOT/scripts/lint-tests-registered.sh" \
                "$SCRIPT_DIR/lint-tests-registered.sh"; do
      [ -f "$cand" ] && { TR_LINT="$cand"; break; }
    done
    if [ -n "$TR_LINT" ]; then
      if ! tr_out=$(bash "$TR_LINT" 2>&1); then
        echo "[FRAMEWORK GATE — strict mode] tests-registered lint failed:" >&2
        echo "$tr_out" >&2
        echo "" >&2
        echo "To bypass anyway:  SKIP_LINT=1 git commit ..." >&2
        exit 1
      fi
    fi

    # no-live-remote-in-tests (BL-076): every init.sh run under tests/ must be
    # provably hermetic (--no-remote-creation / --dry-run / --validate-only /
    # --git-host other, or a mocked host CLI) so the suite can never create a
    # REAL repo on an authenticated host (the kraulerson/foo leak, 2026-07-06).
    # Full-tree scan, no message dependency. See
    # scripts/lint-no-live-remote-in-tests.sh header.
    NR_LINT=""
    for cand in "$PROJECT_ROOT/scripts/lint-no-live-remote-in-tests.sh" \
                "$SCRIPT_DIR/lint-no-live-remote-in-tests.sh"; do
      [ -f "$cand" ] && { NR_LINT="$cand"; break; }
    done
    if [ -n "$NR_LINT" ]; then
      if ! nr_out=$(bash "$NR_LINT" 2>&1); then
        echo "[FRAMEWORK GATE — strict mode] no-live-remote-in-tests lint failed:" >&2
        echo "$nr_out" >&2
        echo "" >&2
        echo "To bypass anyway:  SKIP_LINT=1 git commit ..." >&2
        exit 1
      fi
    fi
  fi
  # --- end cycle-8 slot-5 terminal-mode block ---

  exit 0
fi

# Read the tool input from stdin — unless `# BL-370-FASTPATH` already did (the
# argument-less hook call): stdin can be read once, and a second `cat` here
# would read nothing, classify every command as empty and allow it.
if [ "$_bl370_read" -eq 0 ]; then   # BL-370-FASTPATH-READ-ONCE
  _soif_read_tool_input
fi

if [ -z "$COMMAND" ]; then
  exit 0
fi

# ── BL-399: one git-command classifier ───────────────────────────────
# BL-399-CLASSIFY. Every arm below asks one of three questions of the command
# text — is this a `git commit`, a force `git push`, a `gh pr create` — and
# until `## BL-399:` each asked a regular expression that wanted the subcommand
# IMMEDIATELY after the command word. git takes options before its subcommand
# (`git -C . commit`, `git -c k=v commit`, `--git-dir=…`), so those spellings
# were no commit at all here: no --no-verify refusal, no pending-approval hold
# (`## BL-325:`), no Build Loop check. `gh pr new`, gh's own alias of
# `gh pr create`, was no pull request (`## BL-326:`).
#
# `_soif_gitcmd_scan` reads the command the way the shell will: it splits the
# text into simple commands and words — quotes and backslashes removed, `$'…'`
# escapes decoded, `$( )`, backticks and `<( )` entered (inside backticks, less
# the backslashes the shell takes off before it reads the command), a `<<`
# inside `(( ))` or `$(( ))` read as the shift it is, here-document bodies
# skipped, redirections and comments dropped — and for every word that names
# git or gh (any path, any position in its simple command, any letter case: a
# case-insensitive disk runs `GIT`) it steps over the options that come before
# the subcommand and reads the subcommand and its arguments. One awk process,
# once per hook run, however many arms ask. It reports:
#   C  a git commit                 N  ... with -n / --no-verify as an OPTION
#   F  a force git push             V  a git push with --no-verify
#   P  gh pr create / gh pr new     H  core.hooksPath set for a git command
#   D  the text `--no-veri` anywhere git does not read it as a value (below)
#   U  a construct the reader does not model (it then leaves nothing out of D)
#   X  a construct it cannot read FOR CERTAIN, where each of the two readings
#      would hide a command from the other; a git or gh command is then
#      refused, not guessed at (`# BL-399-UNREAD` lists the kinds)
#
# WHAT IT DOES NOT REPLACE. The three regular expressions stay, each as the
# FIRST step of its `_is_*` function, so whatever they matched is still matched
# — including a command inside a quoted string that follows other text
# (`bash -c "cd x && git commit …"`), which the word reader does not enter. The
# reader only ADDS matches, with the one exception `## BL-399:` asks for: the
# --no-verify refusal fired on the text `--no-verify` ANYWHERE in a commit
# command, so a commit whose MESSAGE named the flag was refused. D leaves out
# what git reads as a value — the word after -m, -F, -c, -C, -t and the long
# options that take one, and a here-document that is the message (`-F - <<EOF`,
# `-m "$(cat <<'EOF' … EOF)"`) — and only for a git that is the command of its
# simple command, never one that is an argument of another program
# (`# BL-399-TEXT-DATA-COMMAND-POS`). Everywhere else the text rule holds.
#
# NOT SEEN, by this or any reader of the command text (`## BL-399:` residuals):
# a script that runs git (`bash ./c.sh`); a word built at run time (`$FLAGS`,
# `$(…)`, brace or glob expansion); a command substitution inside an unquoted
# here-document body; an alias or shell function standing for git; and a quoted
# string another program runs, unless the text rules match it. And by THIS
# reader: what stands behind a `${ }` that holds a quote, a backquote or a
# `$(` — it reads the inside of those braces as shell text, which the shell
# does not, so a `#`, a `<<` or a `)` in there can hide what follows
# (`echo ${y:-"a" #} ; git commit -n`, measured) — and an assignment run
# through `eval`.
#
# The awk is POSIX — BWK awk, mawk, gawk and busybox awk give the same answers
# — and runs under LC_ALL=C, so a byte is a character whatever the locale. It
# must hold no apostrophe: it sits inside a single-quoted shell string.
_GCS_DONE=0; _GCS_FOR=""
_GCS_C=0; _GCS_N=0; _GCS_F=0; _GCS_V=0; _GCS_P=0; _GCS_H=0; _GCS_D=0; _GCS_X=0; _GCS_XWHY=""

# The reader did not run, so nothing reads the words (`# BL-399-READER-UNAVAILABLE`
# below). Does the TEXT hold what could be a hook-skipping option? With quotes
# and backslashes taken out, it names git and holds `--no-veri`, `hooksPath` in
# any letter case, or `commit` together with a short-option cluster that has an
# n in it. Over-wide on purpose — a message that says "use -n" matches too:
# this is asked only when awk is broken, and the refusal says so.
_soif_gitcmd_text_could_skip() {
  local bare=""
  bare=$(printf '%s' "$1" | tr -d "\"'\\\\")
  printf '%s' "$bare" | grep -ciE 'git' >/dev/null || return 1
  if printf '%s' "$bare" | grep -cE -e '--no-veri' >/dev/null; then return 0; fi
  if printf '%s' "$bare" | grep -ciE 'hookspath' >/dev/null; then return 0; fi
  if printf '%s' "$bare" | grep -cE 'commit' >/dev/null \
     && printf '%s' "$bare" | grep -cE -e '(^|[^A-Za-z0-9_-])-[A-Za-z]*n' >/dev/null; then return 0; fi
  return 1
}

_soif_gitcmd_scan() {   # BL-399-CLASSIFY
  if [ "$_GCS_DONE" = 1 ] && [ "$_GCS_FOR" = "$1" ]; then return 0; fi
  local out=""
  out=$(printf '%s' "$1" | LC_ALL=C awk '
    # ---- the reader: text, to simple commands, to words --------------------
    # d is the nesting depth: 0 the command line, +1 inside each $( ), backtick
    # pair or <( ). Per depth: the quote state q, the word being built (tok,
    # have, ws its first index, wxp 1 when it holds an expansion inside double
    # quotes and 2 outside them, wq when any of it was quoted), the simple
    # command it belongs to (cur), rd when the next word is a redirection
    # target, and the here-documents waiting for the end of the line (HN).
    function startword(dd) { if (!have[dd]) { have[dd] = 1; tok[dd] = ""; wxp[dd] = 0; wq[dd] = 0; ws[dd] = i } }
    function markexp(dd, lvl) { if (wxp[dd] < lvl) wxp[dd] = lvl }
    # What this reader cannot read for certain is not passed as read. X keeps
    # the kind of the first one met: 1 a << that may or may not open a
    # here-document, or whose end line it cannot find for certain, 2 a NUL
    # escape in a word git or gh reads, 3 a backquote inside backquotes.
    function unread(kind) { if (X == 0) X = kind; U = 1 }
    function newcmd(dd,   c) {
      c = cur[dd]
      if (c == 0) { c = ++NC; cur[dd] = c; CN[c] = 0; CFR[c] = fr[dd]; FCN[fr[dd]]++ }
      return c
    }
    function endword(dd, e,   k, c, p) {
      if (!have[dd]) return
      have[dd] = 0
      if (rd[dd]) {
        rd[dd] = 0
        for (p = 1; p <= npf[dd]; p++) FOW[pf[dd, p]] = 0
        npf[dd] = 0
        return
      }
      k = ++NW
      WT[k] = tok[dd]; WXP[k] = wxp[dd]; WS[k] = ws[dd]; WE[k] = e
      c = newcmd(dd)
      CW[c, ++CN[c]] = k
      for (p = 1; p <= npf[dd]; p++) FOW[pf[dd, p]] = k
      npf[dd] = 0
    }
    function endcmd(dd, e) { endword(dd, e); cur[dd] = 0; rd[dd] = 0 }
    function openframe(kind, lvl,   f) {
      f = ++NFR
      FKIND[f] = kind; FLV[f] = lvl; FCN[f] = 0; FOW[f] = 0
      pf[d, ++npf[d]] = f
      d++
      fr[d] = f; ftype[d] = (kind == "b" ? "b" : "p"); pd[d] = 0; q[d] = ""
      have[d] = 0; tok[d] = ""; wxp[d] = 0; wq[d] = 0; cur[d] = 0; rd[d] = 0; HN[d] = 0; npf[d] = 0
      # AE, ar: arithmetic (arith_open). br: square brackets open. bq: inside
      # backquotes at any depth above — 1 when the nearest pair stands in
      # double quotes, 2 when it does not.
      AE[d] = 0; ar[d] = 0; br[d] = 0; bq[d] = (kind == "b" ? lvl : bq[d - 1])
    }
    function closeframe() {
      endcmd(d, i - 1)
      if (HN[d] > 0) U = 1
      d--
      tok[d] = tok[d] PH
    }
    function lineof(p) { while (LS[lc + 1] <= p) lc++; return lc }
    # The ( at index i may be followed by another: a "((" command, or the "$(("
    # of an expansion (the frame it opened is current). bash and zsh read
    # arithmetic when the ) that pairs with the SECOND ( is followed by
    # another ), whatever stands in between — measured on bash 3.2.57, 5.2.37
    # and zsh 5.9: `((cat <<EOF))` is arithmetic in all three, and the lines
    # after it are commands. AE is the index of that last ) when this is
    # certain: up to there a << is a shift. It is not certain when a quote, a
    # backslash or a substitution comes first (it could hide a parenthesis
    # from the count), past 2048 characters, or after 200 of them: lv is then
    # the parenthesis depth inside which a << is unread.
    function arith_open(lv,   w, n, j, dep, ch, nx) {
      if (substr(src, i + 1, 1) != "(" || ar[d] > 0 || i < AE[d]) return
      ar[d] = lv
      if (++NAR > 200) return
      w = substr(src, i + 2, 2048); n = length(w); dep = 1
      for (j = 1; j <= n; j++) {
        ch = substr(w, j, 1)
        if (ch == "(") dep++
        else if (ch == ")") { if (--dep == 0) { if (substr(w, j + 1, 1) == ")") { AE[d] = i + j + 2; ar[d] = 0 }; return } }   # BL-399-LEX-ARITH
        else if (ch == "\047" || ch == "\"" || ch == "`" || ch == "\\") return
        else if (ch == "$") { nx = substr(w, j + 1, 1); if (nx == "" || index("({[\047\"", nx) > 0) return }
      }
    }
    # Square brackets outside quotes, counted per depth: while one is open a <<
    # may be a shift — `a[1<<EOF]=x`, `$[1<<EOF]` — or, in `echo a[1<<EOF]`, a
    # here-document after all.
    function brackets(t,   p, n, ch) {
      n = length(t)
      for (p = 1; p <= n; p++) {
        ch = substr(t, p, 1)
        if (ch == "[") br[d]++   # BL-399-LEX-BRACKET
        else if (ch == "]" && br[d] > 0) br[d]--
      }
    }
    # A backslash at index i inside dollar-single-quotes: returns the character
    # the escape stands for, and leaves i on the last character it read. The
    # letters bash and zsh both define are that control character (\a is 7
    # ... \r is 13, \e is 27); hexadecimal, octal and \u or \U below 128 are
    # decoded as both decode them (bash 3.2 keeps \u as text, and git rejects
    # that word). An octal escape is one byte, so both keep its value modulo
    # 256 (od on bash 3.2.57 and zsh 5.9: \556 is \156, the letter n, \455 is
    # the hyphen and \400 a NUL). A NUL is PA: bash drops the rest of the
    # quoted text there, zsh keeps it and the kernel cuts the argument, so no
    # one word is right (`# BL-399-LEX-NUL`). A code point past 127 is PH: no
    # option, subcommand or config key holds one. Every other character
    # stands for itself: an escaped backslash, quote or question mark in both
    # shells, and for the rest the two disagree — bash keeps the backslash,
    # zsh drops it (measured on zsh 5.9: \- is a plain -, \m a plain m and \c
    # a plain c) — and the character alone is the reading that can spell a
    # flag.
    function ansi(   c, v, k, n, nx, h) {
      c = substr(src, i + 1, 1); i++
      v = index("abtnvfr", c)
      if (v > 0) return sprintf("%c", v + 6)
      if (c == "e" || c == "E") return sprintf("%c", 27)
      if (c == "x" || c == "u" || c == "U") {
        n = (c == "x" ? 2 : (c == "u" ? 4 : 8)); v = 0
        for (k = 0; k < n; k++) {
          nx = substr(src, i + 1, 1)
          h = (nx == "" ? 0 : index("0123456789abcdef", tolower(nx)))
          if (h == 0) break
          v = v * 16 + h - 1; i++
        }
        if (k == 0) return c
      } else if (c ~ /^[0-7]$/) {
        v = c + 0
        for (k = 1; k < 3; k++) {
          nx = substr(src, i + 1, 1)
          if (nx !~ /^[0-7]$/) break
          v = v * 8 + nx; i++
        }
        v = v % 256   # BL-399-LEX-ANSI-OCTAL
      } else return c   # BL-399-LEX-ANSI-OTHER
      if (v == 0) return PA
      if (v < 128) return sprintf("%c", v + 0)
      markexp(d, 2)
      return PH
    }
    # A $ at index i; lvl is 1 inside double quotes, 2 outside. Returns 1 when
    # it read an expansion: the word then holds PH where its text will be.
    function dollar(lvl,   nx, j, dep, ch, ok, w, n) {
      nx = substr(src, i + 1, 1)
      if (nx == "(") { markexp(d, lvl); i++; openframe("s", lvl); arith_open(1); return 1 }   # BL-399-LEX-SUBST
      if (nx == "{") {
        # The closing brace is looked for in the next 4096 characters, and not
        # at all after 50 pairs that did not close in theirs: looked for to
        # the end of the text every time, 32 KB of unclosed ${ ran past 100 s
        # (measured). A pair that is not read to its end is read as text.
        w = (NBF < 50 ? substr(src, i + 2, 4096) : ""); n = length(w); dep = 1; ok = 0   # BL-399-LEX-BRACE
        for (j = 1; j <= n; j++) {
          ch = substr(w, j, 1)
          if (ch == "\\") { j++; continue }
          if (ch == "\047" || ch == "\"" || ch == "`" || (ch == "$" && substr(w, j + 1, 1) == "(")) break
          if (ch == "{") dep++
          else if (ch == "}") { dep--; if (dep == 0) { ok = 1; break } }
        }
        markexp(d, lvl)
        if (!ok) { if (j > n) NBF++; U = 1; return 0 }
        tok[d] = tok[d] PH; i = i + 1 + j
        return 1
      }
      if (nx ~ /^[A-Za-z_]$/) {
        markexp(d, lvl); tok[d] = tok[d] PH; i++
        while (substr(src, i + 1, 1) ~ /^[A-Za-z0-9_]$/) i++
        return 1
      }
      if (nx != "" && index("0123456789@*#?!$-", nx) > 0) { markexp(d, lvl); tok[d] = tok[d] PH; i++; return 1 }
      return 0
    }
    # The second < of a << is at index i: read the delimiter word and queue the
    # here-document for the command it belongs to. The delimiter is the word
    # with its quotes removed and nothing expanded: inside double quotes a
    # backslash quotes " \ $ and ` (`<<"\$EOF"` ends at the line `$EOF`). A $
    # outside quotes is where this reader stops: a dollar-single-quoted EOF
    # ends at the line EOF, `$(x)` substitutes nothing here, and it decodes
    # neither (the word is unread).
    function heredoc_open(   j, ch, k, delim, hq, strip, c, hn, dol) {
      strip = 0
      if (substr(src, i + 1, 1) == "-") { strip = 1; i++ }
      j = i + 1
      while (j <= L && (substr(src, j, 1) == " " || substr(src, j, 1) == "\t")) j++
      delim = ""; hq = 0; dol = 0
      while (j <= L) {
        ch = substr(src, j, 1)
        if (ch == "\047") {
          hq = 1; k = index(substr(src, j + 1), ch)
          if (k == 0) { U = 1; j = L + 1; break }
          delim = delim substr(src, j + 1, k - 1); j = j + k + 1
          continue
        }
        if (ch == "\"") {
          hq = 1
          for (j++; j <= L && (ch = substr(src, j, 1)) != "\""; j++) {
            if (ch == "\\" && j < L && index("\"\\$`", substr(src, j + 1, 1)) > 0) ch = substr(src, ++j, 1)   # BL-399-LEX-HEREDOC-DQ
            delim = delim ch
          }
          if (j > L) { U = 1; break }
          j++
          continue
        }
        if (ch == "\\") { hq = 1; delim = delim substr(src, j + 1, 1); j += 2; continue }
        if (index(" \t\n;&|()<>", ch) > 0) break
        if (ch == "$") dol = 1
        delim = delim ch; j++
      }
      i = j - 1
      if (dol) { unread(1); return }   # BL-399-LEX-HEREDOC-DOLLAR
      if (delim == "") { U = 1; return }
      c = newcmd(d)
      hn = ++HN[d]
      HD[d, hn] = delim; HSTRIP[d, hn] = strip; HQ[d, hn] = hq; HRC[d, hn] = c
    }
    # A newline at index i ended a command line at depth d: the bodies of the
    # here-documents queued on it are text, not commands. Step over them. For
    # an unquoted delimiter the shell joins a body line that ends in a
    # backslash to the next one BEFORE it compares (`EO\` then `F` is the end
    # line EOF), so k0..k is one line here too. A delimiter line that never
    # comes is not a here-document this reader can vouch for (bash takes
    # `EOF)` for one inside a substitution): nothing is stepped over, so what
    # follows is still read as commands. It is also the last one looked for:
    # each look reads to the end of the text (8,000 unclosed ones cost
    # 14.72 s, measured), so a here-document after it is unread. The joining
    # has a budget as well: each join reads the joined line again (one body of
    # 16,000 lines that each end in a backslash cost 5.80 s, measured). HJ is
    # the length read that way so far; past 8 MB of it no line is joined, and
    # the here-document is unread: the reader still looks for a line that
    # equals the delimiter as it stands, but which line ends the body it can
    # no longer tell — a line the shell joins may be the end line, or may
    # take a line that equals the delimiter into the body.
    function heredoc_bodies(   h, k, k0, t, found, sl) {
      if (HN[d] == 0) return   # BL-399-LEX-HEREDOC
      sl = lineof(i) + 1
      for (h = 1; h <= HN[d]; h++) {
        if (HNF > 0) { unread(1); continue }   # BL-399-LEX-HEREDOC-GIVEUP
        found = 0
        for (k = sl; k <= NL; k++) {
          t = LN[k]; k0 = k
          if (!HQ[d, h]) while (k < NL && match(t, /\\+$/) && RLENGTH % 2 == 1) { if ((HJ += length(t)) > 8388608) { unread(1); break }; t = substr(t, 1, length(t) - 1) LN[++k] }   # BL-399-LEX-HEREDOC-JOIN
          if (HSTRIP[d, h]) sub(/^\t+/, "", t)
          if (t == HD[d, h]) { found = 1; break }
        }
        if (!found) { U = 1; HNF = 1; continue }   # BL-399-LEX-UNCLOSED-HEREDOC
        NH++
        HCMD[NH] = HRC[d, h]; HQT[NH] = HQ[d, h]
        HBS[NH] = LS[sl]; HBE[NH] = LS[k0] - 1
        sl = k + 1
      }
      HN[d] = 0
      i = LS[sl] - 1
    }

    # ---- what git and gh do with the words ----------------------------------
    # The words before word j of command c are only assignments, options, the
    # shell words that open a compound command (this reader does not split on
    # them) and wrappers that hand their arguments on unread — not eval, xargs
    # or a shell, which read them again. So word j is the command itself, or an
    # assignment made for it. Also stepped over: the word a wrapper option
    # takes (`env -u NAME`, `nice -n 10`, `sudo -u USER`; OPA is the table, and
    # an option outside it takes none: in `time -p grep …` grep is the command)
    # and a bare name given to export and its kind (`export X KEY=value`).
    # first_other is the index of the first word that is none of these, found
    # once per command: walked again for each word it cost the square of the
    # words (14.62 s for 8,000 assignments, measured).
    function first_other(c,   a, n, w, wr, op) {
      n = CN[c]; wr = ""; op = ""
      for (a = 1; a <= n; a++) {
        w = WT[CW[c, a]]
        if (w ~ /^[A-Za-z_][A-Za-z0-9_]*\+?=/) { op = ""; continue }
        if (substr(w, 1, 1) == "-") { op = w; continue }
        if (w ~ /^(env|export|declare|typeset|readonly|local|command|exec|builtin|sudo|nohup|nice|time)$/) { wr = w; op = ""; continue }
        if (w ~ /^(if|then|else|elif|do|while|until)$/ || w == "!" || w == "{") { wr = ""; op = ""; continue }
        if (op != "" && index(OPA, " " wr ":" op " ") > 0) { op = ""; continue }   # BL-399-CFG-ASSIGN-OPTARG
        if (wr ~ /^(export|declare|typeset|readonly|local)$/ && w ~ /^[A-Za-z_][A-Za-z0-9_]*$/) { op = ""; continue }   # BL-399-CFG-ASSIGN-NAME
        return a   # BL-399-CFG-ASSIGN-POS
      }
      return n + 1
    }
    function assign_pos(c, j) {
      if (!(c in AFO)) AFO[c] = first_other(c)
      return (j <= AFO[c])
    }
    # name=value as git -c and --config-env take it. Config keys are
    # case-insensitive. A key the reader cannot show — part of it is in a
    # variable or a substitution (PH), or behind a NUL escape (PA) — cannot be
    # cleared. A key written with other dollar-single-quote escapes is decoded
    # (ansi), so it is shown.
    function checkkv(kv,   p, key) {
      p = index(kv, "=")
      key = (p > 0 ? substr(kv, 1, p - 1) : kv)
      if (tolower(key) == "core.hookspath") H = 1   # BL-399-CFG-KEY
      if (index(key, PH) > 0 || index(key, PA) > 0) H = 1   # BL-399-CFG-KEY-HIDDEN
    }
    # git commit, words m+1..n of command c. -n is --no-verify, alone or in a
    # cluster of short options; git also takes any unambiguous prefix of a long
    # option, and --no-ver could be --no-verbose, so --no-veri is the shortest.
    # An option that takes a value takes the next word (or the rest of its own),
    # so that word is never a flag: in -mn the n is the message. -S and -u take
    # an optional value, attached only. Not stopped at --: an option this table
    # does not know could have taken the -- as its value. dk: git is the
    # command of its simple command, so its values are text and nothing else.
    function commit_args(c, m, n, dk,   a, k, w, p, l, lw) {
      if (dk) ISC[c] = 1
      for (a = m + 1; a <= n; a++) {
        k = CW[c, a]; w = WT[k]
        if (substr(w, 1, 2) == "--") {
          if (w == "--no-verify" || w == "--no-verif" || w == "--no-veri") N = 1   # BL-399-COMMIT-OPT-LONG
          else if (w ~ (LV "$")) { if (a < n) { a++; if (dk) VAL[CW[c, a]] = 1 } }   # BL-399-COMMIT-OPT-LONGVALUE
          else if (dk && w ~ (LV "=")) VAL[k] = 1
          continue
        }
        if (substr(w, 1, 1) != "-") continue
        lw = length(w)
        for (p = 2; p <= lw; p++) {
          l = substr(w, p, 1)
          if (l == "n") { N = 1; break }   # BL-399-COMMIT-OPT-SHORT-N
          if (l == "m" || l == "F" || l == "c" || l == "C" || l == "t") { if (p < lw && dk) VAL[k] = 1; if (p == lw && a < n) { a++; if (dk) VAL[CW[c, a]] = 1 }; break }   # BL-399-COMMIT-OPT-VALUE
          if (l == "S" || l == "u") break   # BL-399-COMMIT-OPT-OPTVALUE
        }
      }
    }
    # git push. For push -n is --dry-run, not --no-verify. -f and --force* as
    # the text rule has them; no value table: a refspec or push option spelled
    # like the flag is refused too.
    function push_args(c, m, n,   a, w) {
      for (a = m + 1; a <= n; a++) {
        w = WT[CW[c, a]]
        if (w == "-f" || substr(w, 1, 7) == "--force") F = 1   # BL-399-PUSH-OPT-FORCE
        if (w == "--no-verify" || w == "--no-verif" || w == "--no-veri") V = 1   # BL-399-PUSH-OPT-NOVERIFY
      }
    }
    # Word j of command c names git. Step over the options git takes before
    # its subcommand, then read the subcommand. Measured on git 2.54.0 and
    # 2.25.1, with git(1): -C, -c, --git-dir, --work-tree, --namespace,
    # --attr-source, --config-env and the undocumented --shallow-file take the
    # NEXT word (2.25.1 knows neither --attr-source nor --config-env and stops
    # there), and so did --super-prefix on 2.25.1, which 2.54.0 rejects; the
    # =value forms and every other option are one word. --help, --version,
    # --exec-path alone and the other printing options run no subcommand.
    function gitword(c, j, n,   m, k, w, s) {
      m = j + 1
      while (m <= n) {
        k = CW[c, m]; w = WT[k]
        if (substr(w, 1, 1) != "-") break
        if (w == "-c" || w == "--config-env") { if (m < n) checkkv(WT[CW[c, m + 1]]); m += 2; continue }   # BL-399-CFG-DASH-C
        if (substr(w, 1, 13) == "--config-env=") { checkkv(substr(w, 14)); m++; continue }   # BL-399-CFG-CONFIG-ENV
        if (w == "-C" || w == "--git-dir" || w == "--work-tree" || w == "--namespace" || w == "--attr-source" || w == "--super-prefix" || w == "--shallow-file") { m += 2; continue }   # BL-399-GLOBAL-VALUE
        if (w == "-h" || w == "--help" || w == "-v" || w == "--version" || w == "--html-path" || w == "--man-path" || w == "--info-path" || w == "--exec-path" || substr(w, 1, 12) == "--list-cmds=") return   # BL-399-GLOBAL-TERMINAL
        m++
      }
      if (m > n) return
      k = CW[c, m]
      if (WXP[k] != 0) return
      s = WT[k]
      if (s ~ /^commit([^A-Za-z0-9_]|$)/) { C = 1; commit_args(c, m, n, assign_pos(c, j)) }   # BL-399-TEXT-DATA-COMMAND-POS
      else if (s ~ /^push/) push_args(c, m, n)
    }
    # gh [flag [value]]... pr [flag [value]]... (create | new). gh takes -R and
    # --repo before or after `pr`; a flag without = may take the next word.
    function gh_target(w, stage) {
      if (stage == 0) return (w == "pr")
      return (w ~ /^(create|new)([^A-Za-z0-9_]|$)/)   # BL-399-PR-SUBCOMMAND
    }
    function ghword(c, j, n,   m, w, nw, stage) {
      m = j + 1; stage = 0
      while (m <= n) {
        w = WT[CW[c, m]]
        if (substr(w, 1, 1) == "-") {
          if (index(w, "=") == 0 && m < n) {
            nw = WT[CW[c, m + 1]]
            if (substr(nw, 1, 1) != "-" && !gh_target(nw, stage)) m++
          }
          m++
          continue
        }
        if (!gh_target(w, stage)) return
        if (stage == 1) { P = 1; return }
        stage = 1; m++
      }
    }
    function indata(p,   r) {
      for (r = 1; r <= DN; r++) if (p >= DS[r] && p <= DE[r]) return 1
      return 0
    }
    function adddata(s, e) { if (e >= s) { DN++; DS[DN] = s; DE[DN] = e } }

    # The whole text is one record (RS is a byte a command does not hold; the
    # records are joined again if it does) and is split into lines once. A word
    # is built a run at a time, below: built a character at a time it cost the
    # square of its length (13 s for one 512 KB string, measured on BWK awk).
    BEGIN { RS = "\001" }
    { REC[NR] = $0 }
    END {
      src = (NR > 0 ? REC[1] : "")
      for (n = 2; n <= NR; n++) src = src "\001" REC[n]
      L = length(src)
      NL = split(src, LN, "\n")
      for (n = 1; n <= NL; n++) LS[n] = (n == 1 ? 1 : LS[n - 1] + length(LN[n - 1]) + 1)
      LS[NL + 1] = L + 2
      PH = "\001"; PA = "\002"
      LV = "^--(message|file|author|date|cleanup|trailer|reuse-message|reedit-message|fixup|squash|template|pathspec-from-file|unified|inter-hunk-context)"
      # wrapper:option pairs where the option takes the NEXT word (env(1), sudo(8), nice(1), the exec builtin)
      OPA = " env:-u env:-C env:-P env:-S env:-L env:-U env:-a sudo:-u sudo:-g sudo:-h sudo:-p sudo:-C sudo:-D sudo:-R sudo:-T sudo:-r sudo:-t sudo:-U nice:-n exec:-a "   # BL-399-CFG-ASSIGN-OPTARG-TABLE
      C = 0; N = 0; F = 0; V = 0; P = 0; H = 0; D = 0; U = 0; X = 0
      NW = 0; NC = 0; NFR = 0; NH = 0; DN = 0; lc = 1; HNF = 0; HJ = 0; NAR = 0; NBF = 0
      d = 0; fr[0] = 0; ftype[0] = ""; pd[0] = 0; q[0] = ""; have[0] = 0; tok[0] = ""; wxp[0] = 0; wq[0] = 0
      cur[0] = 0; rd[0] = 0; HN[0] = 0; npf[0] = 0; FCN[0] = 0; AE[0] = 0; ar[0] = 0; br[0] = 0; bq[0] = 0

      for (i = 1; i <= L; i++) {
        m0 = q[d]
        # A run of characters that mean nothing in this quote state is taken
        # whole, 255 at most at a time; what is left is one character that does.
        w0 = substr(src, i, 256)
        if (m0 == "") r0 = match(w0, /[ \t\n\\\047"`$#;|&()<>]/)
        else if (m0 == "\"") r0 = match(w0, /["\\`$]/)
        else if (m0 == "\047") r0 = index(w0, "\047")
        else r0 = match(w0, /[\\\047]/)
        if (r0 != 1) {
          if (r0 == 0) r0 = length(w0) + 1
          t0 = substr(w0, 1, r0 - 1)
          if (m0 == "") { startword(d); if (index(t0, "[") > 0 || index(t0, "]") > 0) brackets(t0) }
          else if (bq[d] > 0 && index(t0, "`") > 0) unread(3)   # BL-399-LEX-BACKQUOTE-QUOTED
          tok[d] = tok[d] t0
          i += r0 - 2   # BL-399-LEX-RUN
          continue
        }
        ch0 = substr(w0, 1, 1)
        if (m0 == "\047") {
          if (ch0 == "\047") q[d] = ""; else tok[d] = tok[d] ch0
          continue
        }
        if (m0 == "A") {
          if (ch0 == "\\" && i < L) { tok[d] = tok[d] ansi(); continue }   # BL-399-LEX-ANSI
          if (ch0 == "\047") q[d] = ""; else tok[d] = tok[d] ch0
          continue
        }
        # INSIDE BACKQUOTES (bq) THE SHELL READS THE TEXT TWICE. The first
        # reading finds the closing backquote — for bash the first one without
        # a backslash, whatever quotes it stands in (zsh rejects one inside
        # quotes) — and takes the backslash off \\ \$ and \` (and off \" when
        # the backquotes stand in double quotes); the command is what is left.
        # So here \$ and \" are live characters, \\ is one backslash that
        # quotes the unit after it, and a backquote where this reader would
        # not end the pair (\`, or one inside quotes or inside a $( ) of its
        # own) is unread.
        if (m0 == "\"") {
          if (ch0 == "\\" && i < L) {
            nx0 = substr(src, i + 1, 1)
            if (nx0 == "\n") { i++; continue }
            if (bq[d] > 0 && nx0 == "$") continue   # BL-399-LEX-BACKQUOTE-DQ
            if (bq[d] == 1 && nx0 == "\"") { q[d] = ""; i++; continue }
            if (bq[d] > 0 && nx0 == "`") unread(3)
            if (index("\"\\$`", nx0) > 0) { tok[d] = tok[d] nx0; i++; continue }
            tok[d] = tok[d] ch0
            continue
          }
          if (ch0 == "\"") { q[d] = ""; continue }
          if (ch0 == "`") {
            if (bq[d] > 0) unread(3)
            markexp(d, 1); openframe("b", 1)
            continue
          }
          if (ch0 == "$" && dollar(1)) continue
          tok[d] = tok[d] ch0
          continue
        }
        if (ch0 == "\\") {
          if (i < L) {
            nx0 = substr(src, i + 1, 1); i++
            if (nx0 == "\n") continue   # BL-399-LEX-CONTINUATION
            if (bq[d] > 0) {
              if (nx0 == "`") unread(3)   # BL-399-LEX-BACKQUOTE-NESTED
              else if (nx0 == "$" || (nx0 == "\"" && bq[d] == 1)) { i--; continue }   # BL-399-LEX-BACKQUOTE-LIVE
              else if (nx0 == "\\") {   # BL-399-LEX-BACKQUOTE-BACKSLASH
                nx0 = substr(src, i + 1, 1)
                if (nx0 == "" || nx0 == "`") { startword(d); tok[d] = tok[d] "\\"; continue }
                i++
                nx1 = substr(src, i + 1, 1)
                if (nx0 == "\\" && nx1 != "" && (index("\\$`", nx1) > 0 || (nx1 == "\"" && bq[d] == 1))) { nx0 = nx1; i++ }
                if (nx0 == "\n") continue
              }
            }
            startword(d); wq[d] = 1; tok[d] = tok[d] nx0
            continue
          }
          startword(d); tok[d] = tok[d] ch0
          continue
        }
        if (ch0 == "\047") { startword(d); wq[d] = 1; q[d] = "\047"; continue }
        if (ch0 == "\"") { startword(d); wq[d] = 1; q[d] = "\""; continue }
        if (ch0 == "`") {
          if (ftype[d] == "b") { closeframe(); continue }
          if (bq[d] > 0) unread(3)
          startword(d); markexp(d, 2); openframe("b", 2)
          continue
        }
        if (ch0 == "$") {
          nx0 = substr(src, i + 1, 1)
          if (nx0 == "\047") { startword(d); wq[d] = 1; q[d] = "A"; i++; continue }
          if (nx0 == "\"") { startword(d); wq[d] = 1; q[d] = "\""; i++; continue }
          startword(d)
          if (dollar(2)) continue
          tok[d] = tok[d] ch0
          continue
        }
        if (ch0 == " " || ch0 == "\t") { endword(d, i - 1); continue }
        if (ch0 == "\n") { endcmd(d, i - 1); heredoc_bodies(); continue }
        if (ch0 == "#" && !have[d]) {   # BL-399-LEX-COMMENT
          i = LS[lineof(i) + 1] - 2
          continue
        }
        if (ch0 == ";") { endcmd(d, i - 1); continue }
        if (ch0 == "|") { endcmd(d, i - 1); if (substr(src, i + 1, 1) == "&") i++; continue }
        if (ch0 == "&") {
          if (substr(src, i + 1, 1) == ">") {
            endword(d, i - 1); i++
            if (substr(src, i + 1, 1) == ">") i++
            rd[d] = 1
            continue
          }
          endcmd(d, i - 1)
          continue
        }
        if (ch0 == "(") { endcmd(d, i - 1); arith_open(pd[d] + 2); pd[d]++; continue }
        if (ch0 == ")") {
          if (d > 0 && ftype[d] == "p" && pd[d] == 0) { closeframe(); continue }
          endcmd(d, i - 1)
          if (pd[d] > 0) pd[d]--
          if (pd[d] < ar[d]) ar[d] = 0
          continue
        }
        if (ch0 == "<" || ch0 == ">") {   # BL-399-LEX-REDIRECT
          nx0 = substr(src, i + 1, 1)
          if (nx0 == "(") { startword(d); markexp(d, 2); i++; openframe("x", 2); continue }
          if (have[d] && !wq[d] && wxp[d] == 0 && tok[d] ~ /^[0-9]+$/) { have[d] = 0; tok[d] = "" }
          else endword(d, i - 1)
          if (ch0 == "<" && nx0 == "<") {
            if (substr(src, i + 2, 1) == "<") { i += 2; rd[d] = 1; continue }
            i++
            # A shift, for certain. Or a << that is a shift to one shell and a
            # here-document to another — inside a "((" pair that is not
            # certainly arithmetic, or while a [ is open: stepping over a body
            # would hide the commands of the one reading, reading it as
            # commands lets a quote in it swallow those of the other.
            if (i < AE[d]) continue   # BL-399-LEX-SHIFT
            if (ar[d] > 0 || br[d] > 0) { unread(1); continue }   # BL-399-LEX-HEREDOC-AMBIGUOUS
            heredoc_open()
            continue
          }
          if (ch0 == ">" && (nx0 == ">" || nx0 == "|" || nx0 == "&")) i++
          else if (ch0 == "<" && (nx0 == ">" || nx0 == "&")) i++
          rd[d] = 1
          continue
        }
        startword(d); tok[d] = tok[d] ch0
      }
      if (d > 0 || q[d] != "") U = 1
      for (; d >= 0; d--) { if (HN[d] > 0) U = 1; endcmd(d, L) }

      for (c = 1; c <= NC; c++) {
        n = CN[c]; g = 0
        for (j = 1; j <= n; j++) {
          k = CW[c, j]; w = WT[k]
          # a case pattern ends in an unpaired ")", which this reader would take
          # for the end of a $( ): with a `case` in the text nothing is left out
          if (w == "case" && WXP[k] == 0) U = 1   # BL-399-LEX-CASE
          if (w ~ /^GIT_CONFIG_KEY_[0-9]+=/ && assign_pos(c, j)) checkkv(substr(w, index(w, "=") + 1))   # BL-399-CFG-ENV-KEY
          if (w ~ /^GIT_CONFIG_PARAMETERS=/ && assign_pos(c, j) && (index(tolower(w), "core.hookspath") > 0 || index(w, PH) > 0 || index(w, PA) > 0)) H = 1   # BL-399-CFG-ENV-PARAMETERS
          # += adds to what the variable already holds, which the text may not
          # show (`KEY_0=core.hooks; KEY_0+=Path`): it cannot be cleared
          if (w ~ /^GIT_CONFIG_(KEY_[0-9]+|PARAMETERS)\+=/ && assign_pos(c, j)) H = 1   # BL-399-CFG-ENV-APPEND
          # a NUL escape in a word of a git or gh command, or in a word that is
          # the command itself: bash and zsh make different words of it. In
          # the word of another command (`read -d` and a lone NUL) it changes
          # nothing this reader answers for, and in an assignment the key rule
          # has it.
          if (index(w, PA) > 0 && (g || (w !~ /^[A-Za-z_][A-Za-z0-9_]*\+?=/ && assign_pos(c, j)))) unread(2)   # BL-399-LEX-NUL
          if (WXP[k] != 0) continue
          # anchored: unanchored, a 128 KB word with no slash cost 30 s (measured)
          b = w; sub(/^.*\//, "", b); b = tolower(b)   # BL-399-GITWORD-CASE
          # zsh puts the path of a command in place of =name: `=git commit -n` runs git there
          if (substr(b, 1, 1) == "=") b = substr(b, 2)   # BL-399-GITWORD-EQUALS
          if (b == "git") { g = 1; gitword(c, j, n) }
          else if (b == "gh") { g = 1; ghword(c, j, n) }
        }
      }

      # D: the text --no-veri outside what git reads as a value. A value word
      # with no expansion in it; a here-document read by a git commit; and the
      # body of the one substitution shape that is a message — a lone
      # `cat <<EOF`, inside double quotes, as a value — unless its delimiter is
      # unquoted and the body expands something.
      if (!U) {
        for (k = 1; k <= NW; k++) if ((k in VAL) && WXP[k] == 0) adddata(WS[k], WE[k])   # BL-399-TEXT-DATA-VALUES
        for (h = 1; h <= NH; h++) {
          c = HCMD[h]; ok = 0
          if (c in ISC) ok = 1
          else if (CN[c] == 1 && WXP[CW[c, 1]] == 0 && WT[CW[c, 1]] == "cat") {
            f = CFR[c]
            if (f > 0 && FCN[f] == 1 && FKIND[f] == "s" && FLV[f] == 1 && FOW[f] > 0 && (FOW[f] in VAL)) ok = 1
          }
          if (ok && !HQT[h]) { t = substr(src, HBS[h], HBE[h] - HBS[h] + 1); if (index(t, "$") > 0 || index(t, "`") > 0) ok = 0 }
          if (ok) adddata(HBS[h], HBE[h])   # BL-399-TEXT-DATA-HEREDOC
        }
      }
      # Each look costs a copy of the rest of the text, so after 200 of them
      # that were all inside a value the answer is the cautious one.
      off = 0; rest = src; looks = 0
      while ((p = index(rest, "--no-veri")) > 0) {
        if (!indata(off + p) || ++looks > 200) { D = 1; break }   # BL-399-TEXT-NOVERIFY
        off = off + p; rest = substr(rest, p + 1)
      }
      printf "gcs C%d N%d F%d V%d P%d H%d D%d X%d U%d\n", C, N, F, V, P, H, D, X, U
    }
  ') || out=""
  _GCS_C=0; _GCS_N=0; _GCS_F=0; _GCS_V=0; _GCS_P=0; _GCS_H=0; _GCS_D=0; _GCS_X=0; _GCS_XWHY=""
  case "$out" in
    "gcs "*)
      case "$out" in *" C1 "*) _GCS_C=1 ;; esac
      case "$out" in *" N1 "*) _GCS_N=1 ;; esac
      case "$out" in *" F1 "*) _GCS_F=1 ;; esac
      case "$out" in *" V1 "*) _GCS_V=1 ;; esac
      case "$out" in *" P1 "*) _GCS_P=1 ;; esac
      case "$out" in *" H1 "*) _GCS_H=1 ;; esac
      case "$out" in *" D1 "*) _GCS_D=1 ;; esac
      # the kinds of `unread`, in words for the refusal (JSON text: no quote, backslash, dollar or backquote)
      case "$out" in
        *" X1 "*) _GCS_X=1; _GCS_XWHY="it holds a here-document sign (two less-than signs) that the shell may read as something else, or whose text has no end this check can find: inside double parentheses or square brackets, with an end word written with a dollar sign, after a here-document whose end line is missing, or with more of its lines ending in a backslash than this check joins." ;;
        *" X2 "*) _GCS_X=1; _GCS_XWHY="a word of the git or gh command, or the command word itself, is written with a NUL escape inside dollar-single-quotes, and shells do not agree on what such a word is." ;;
        *" X3 "*) _GCS_X=1; _GCS_XWHY="it holds a backquote inside backquotes, which this check does not follow." ;;
      esac
      ;;
    *)
      # The reader did not run (awk failed, or there is none). Say so, and fall
      # back to what this gate did before it had one: the three text rules in
      # the `_is_*` functions, and --no-verify anywhere in a commit command.
      # No arm that needs the words can fire, so what the TEXT could hold is
      # refused instead of passed (`# BL-399-UNREAD`): a check that could not
      # run must not report a pass (`## BL-147:`).
      echo "[pre-commit-gate] the git-command reader did not run (awk failed or is missing); the text rules apply, and a command whose text could hold a hook-skipping option is refused" >&2
      case "$1" in *--no-veri*) _GCS_D=1 ;; esac   # BL-399-READER-UNAVAILABLE
      if _soif_gitcmd_text_could_skip "$1"; then _GCS_X=1; _GCS_XWHY="the git-command reader did not run (awk failed or is missing), and the text holds what could be an option that skips the hooks: --no-verify, core.hooksPath, or a commit with -n."; fi   # BL-399-READER-UNAVAILABLE-CLOSED
      ;;
  esac
  _GCS_FOR="$1"; _GCS_DONE=1
  return 0
}

# BL-020: classify a Bash command as an actual `git commit` invocation.
# The previous pattern `\bgit\b.*\bcommit\b` over-matched any command line
# containing both substrings as words — false-positives on read-only git
# operations against files whose paths include the word `commit`
# (e.g., `git diff scripts/pre-commit-gate.sh`, `git log -- scripts/check-commit-message.sh`).
# Tightened classifier:
#   - `commit` must come immediately after `git` (separated only by whitespace),
#     ruling out `git diff <commit-named-path>` etc.
#   - `git` must NOT be preceded by a quote, ruling out search strings like
#     `rg "git commit" docs/`. Start-of-line is allowed.
# `## BL-399:` that pattern is now the TEXT RULE, the first of two steps: it
# still decides for whatever it matched, and the word reader adds the spellings
# it cannot see (`git -C . commit`, `"git" commit`, `GIT commit`, a `git \`
# continued on the next line). One answer per command text, kept: eight arms ask.
_GCC_DONE=0; _GCC_FOR=""; _GCC=0
_is_git_commit() {
  if [ "$_GCC_DONE" != 1 ] || [ "$_GCC_FOR" != "$1" ]; then
    _GCC=0
    if echo "$1" | grep -qE '(^|[^"'\''])git[[:space:]]+commit\b'; then _GCC=1; fi   # BL-399-COMMIT-TEXT-RULE
    _soif_gitcmd_scan "$1"
    if [ "$_GCS_C" = 1 ]; then _GCC=1; fi   # BL-399-COMMIT-WORDS
    _GCC_FOR="$1"; _GCC_DONE=1
  fi
  [ "$_GCC" = 1 ]
}

# tests-precommit-process-2: classify a Bash command as an actual
# `git push --force` (or `-f`) invocation. The previous pattern
# `\bgit\b.*\bpush\b.*(-f|--force)` over-matched any command line
# containing all three substrings — false-positives on quoted search
# strings (`rg "git push --force" docs/`) and read-only git operations
# against files whose paths embed the phrase
# (`git diff docs/git-push-force-recovery.md`). Tightened classifier
# mirrors the BL-020 shape:
#   - `push` must come immediately after `git` (separated only by
#     whitespace), ruling out `git diff <push-named-path>`.
#   - `git` must NOT be preceded by a quote, ruling out search strings.
#     Start-of-line and shell separators (`;`/`&&`/`|`) are allowed.
#   - `-f` / `--force` must appear AFTER `git push` and must not itself
#     be inside a quoted string. We accept any token starting with `-f`
#     (catches `-f`, `--force`, `--force-with-lease`) provided it is
#     preceded by whitespace.
_is_git_push_force() {
  # Combined single-pattern classifier (cycle-9 follow-up to verifier
  # finding #2). The previous two-step split — anchor `git push` in
  # step 1, then independently scan the WHOLE command line for `-f` /
  # `--force` in step 2 — created a false-positive surface when a
  # non-force `git push` was chained with a downstream command whose
  # argument contained `--force`:
  #     git push origin main && echo "use --force carefully"
  # Step 2's whole-line scan picked up the quoted `--force` from the
  # downstream `echo`, denying the safe push. The combined pattern
  # below requires the `-f`/`--force` token to appear AFTER `git push`
  # and BEFORE any shell separator (`;`, `&&`, `||`, `|`) that ends the
  # push command, eliminating the cross-command bleed:
  #   (^|[^"']) git push [^;&|]* <whitespace> (-f<break> | --force...)
  # The leading anti-quote anchor still rules out the principal false-
  # positives (quoted `rg "git push --force" docs/` and `git diff` on
  # files whose paths embed the phrase — the latter starts with
  # `git diff`, not `git push`, so the anchor rejects it naturally).
  # We still accept `--force` as a prefix so `--force-with-lease[=...]`
  # is blocked, matching the original BL-020-predecessor behavior.
  # T11a/T11b pin the quoted-string + path-name surface; T9/T10 pin the
  # positive path including chained `cd ... && git push -f` invocations.
  # `## BL-399:` the text rule first, as it was; then the word reader, for
  # `git -C . push -f`, `GIT push --force` and the like. The reader ends a
  # push at the shell operator that ends it, so the echo above stays allowed.
  if echo "$1" | grep -qE '(^|[^"'\''])git[[:space:]]+push[^;&|]*[[:space:]](-f([[:space:]]|$)|--force)'; then return 0; fi   # BL-399-FORCE-TEXT-RULE
  _soif_gitcmd_scan "$1"
  [ "$_GCS_F" = 1 ]   # BL-399-FORCE-WORDS
}

# tests-precommit-process-3: classify a Bash command as an actual
# `gh pr create` invocation. The previous pattern
# `\bgh\b.*\bpr\b.*\bcreate\b` over-matched any command line containing
# all three substrings — same defect class as BL-020. Tightened to
# require `pr` immediately after `gh` and `create` immediately after
# `pr`, and to reject leading-quote contexts.
# `## BL-326:` `gh pr new` is gh's own alias of `gh pr create` (`gh pr create
# --help`, ALIASES), so both the text rule and the word reader take either. The
# reader also steps over the flags gh takes before and after `pr`
# (`gh pr -R o/r create`, `gh -R o/r pr new`). A pull request opened through
# `gh api …/pulls` is not matched: `## BL-326:` records it.
_GPC_DONE=0; _GPC_FOR=""; _GPC=0
_is_gh_pr_create() {
  if [ "$_GPC_DONE" != 1 ] || [ "$_GPC_FOR" != "$1" ]; then
    _GPC=0
    if echo "$1" | grep -qE '(^|[^"'\''])gh[[:space:]]+pr[[:space:]]+(create|new)\b'; then _GPC=1; fi   # BL-399-PR-TEXT-RULE
    _soif_gitcmd_scan "$1"
    if [ "$_GCS_P" = 1 ]; then _GPC=1; fi   # BL-399-PR-WORDS
    _GPC_FOR="$1"; _GPC_DONE=1
  fi
  [ "$_GPC" = 1 ]
}

# `## BL-399:` the two arms with no older classifier of their own — push
# --no-verify and core.hooksPath — ask this first: does the text name git at
# all, in any letter case (`GIT_CONFIG_KEY_0=…` counts)? It is the cheap half;
# the word reader decides. It is also what tests/test-bl370-gate-fast-path.sh
# reads as these arms' trigger, so they stay under its sync pin. `-c`, not
# `-q`: a grep that stops at its first match kills the writer of a command
# larger than a pipe, and `pipefail` then reads the match as a failure.
_GIT_DONE=0; _GIT_FOR=""; _GIT=0
_is_git_text() {
  if [ "$_GIT_DONE" != 1 ] || [ "$_GIT_FOR" != "$1" ]; then
    _GIT=0
    if echo "$1" | grep -ciE 'git' >/dev/null; then _GIT=1; _soif_gitcmd_scan "$1"; fi   # BL-399-GIT-TEXT
    _GIT_FOR="$1"; _GIT_DONE=1
  fi
  [ "$_GIT" = 1 ]
}

# `## BL-399:` the unread arm (`# BL-399-UNREAD`) asks this: did the reader
# meet something it could not read for certain, and does the text name git or
# gh at all, in any letter case? The flag first: it is the reader's answer,
# already made for this command and almost never set, so the text test — a
# fork on every `git status` otherwise, with the same `-c` as above for the
# same reason — runs only then.
_is_unread_git_or_gh() {
  _soif_gitcmd_scan "$1"
  [ "$_GCS_X" = 1 ] || return 1
  echo "$1" | grep -ciE 'git|gh' >/dev/null   # BL-399-GITGH-TEXT
}

# Block agent-initiated SOIF_FORCE_STEP bypass (match assignment, not diagnostic reads)
if echo "$COMMAND" | grep -qE 'SOIF_FORCE_STEP='; then
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "SOIF_FORCE_STEP bypasses artifact checks and requires Orchestrator authorization. The Orchestrator must run this command directly in their terminal."}}
HOOKEOF
  exit 0
fi

# Block agent-initiated enforcement override variables
if echo "$COMMAND" | grep -qE 'SOIF_PHASE_GATES=|SOIF_STRICT_CHANGELOG=|SOIF_STRICT_SESSION='; then
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "SOIF_PHASE_GATES modifies enforcement level and requires Orchestrator authorization. The Orchestrator must set this in their environment directly."}}
HOOKEOF
  exit 0
fi

# Block agent-initiated process resets
if echo "$COMMAND" | grep -qE 'process-checklist\.sh.*--reset'; then
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "Process reset requires Orchestrator authorization. Ask the Orchestrator to run this command directly in their terminal."}}
HOOKEOF
  exit 0
fi

# --- Early guard (spec 2026-04-21 host-aware repo gate) ---
# Block git commit if no remote is configured. Solo Orchestrator requires a
# created-and-protected remote from init onward; commits without a remote
# indicate either a pre-fix project or drift that needs remediation.
if _is_git_commit "$COMMAND" && ! echo "$COMMAND" | grep -qE 'git.*remote'; then
  # Only check if we're in a git repo with no remote
  if git rev-parse --git-dir >/dev/null 2>&1; then
    if ! git remote get-url origin >/dev/null 2>&1; then
      cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "pre-commit gate: no git remote configured. Solo Orchestrator requires a created-and-protected remote from project init onward. Run: scripts/check-gate.sh --backfill-host (if manifest missing host), then scripts/check-gate.sh --repair (to recreate remote and protection). See docs/builders-guide.md § Repository Setup."}}
HOOKEOF
      exit 0
    fi
  fi
fi

# Block --no-verify flag on git commit (bypasses security hooks).
# `## BL-399:` the flag as git reads it (N): --no-verify, its short form -n —
# alone or in a cluster, `-an`, `-nm "msg"` — and the shortened spellings git
# accepts, wherever the commit sits behind git's own options. And the text rule
# (D): `--no-veri` anywhere in the command that git does not read as a value,
# which is what this arm matched before, less a message that only names the
# flag. A later `--verify` would win in git; the flag is refused all the same.
if _is_git_commit "$COMMAND" && { [ "$_GCS_N" = 1 ] || [ "$_GCS_D" = 1 ]; }; then   # BL-399-COMMIT-NOVERIFY
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "The --no-verify flag bypasses security hooks (gitleaks, Semgrep). Remove --no-verify and commit normally. The same goes for its short form -n and for the shortened spellings git accepts (--no-verif, --no-veri)."}}
HOOKEOF
  exit 0
fi

# `## BL-399:` core.hooksPath set for ONE git command points git at another
# hooks folder, so none of the installed hooks run — for a commit, a push or
# anything else. On the command line that is `git -c core.hooksPath=…`,
# `--config-env[=]core.hooksPath=VAR`, or the environment forms
# GIT_CONFIG_KEY_<n>=core.hooksPath and GIT_CONFIG_PARAMETERS written in front
# of the command or exported for later ones — also behind a wrapper option
# that takes a word (`env -u NAME …`), beside a bare name (`export X KEY=…`)
# and appended with `+=`; NOT when the assignment is run through `eval`, or
# when the key is in a file that `include.path` or GIT_CONFIG_GLOBAL names
# (`## BL-399:` residuals 5, 9 and 12). Config keys are case-insensitive, and
# one written with `$'…'` escapes is decoded. A key the text does not show
# (`-c "$KV"`) is refused too: it cannot be cleared. Reading the key,
# searching for it or naming it in a message is not setting it.
# `git config core.hooksPath <dir>`, which sets it for good, is not this
# arm's: `## BL-399:` records it.
if _is_git_text "$COMMAND" && [ "$_GCS_H" = 1 ]; then   # BL-399-HOOKSPATH
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "This command sets core.hooksPath for git on the command line (git -c core.hooksPath=<dir>, --config-env, GIT_CONFIG_KEY_<n> or GIT_CONFIG_PARAMETERS), or gives the config key through a variable this check cannot read. That points git at another hooks folder, so the security and process hooks do not run. Run git without it. If the hooks folder has to change, ask the Orchestrator to do it in their own terminal."}}
HOOKEOF
  exit 0
fi

# `## BL-399:` git push --no-verify skips the pre-push hook, which is where the
# review-before-push check runs (`## BL-243:`). Any position after `push`, any
# of git's own options before it, and the shortened spellings git accepts. For
# push, -n is --dry-run and is NOT refused. Here, before the pending-approval
# hold and the --amend arm, because the --amend arm ends the hook with an
# allow: a push chained after an amended commit must not ride through on it.
if _is_git_text "$COMMAND" && [ "$_GCS_V" = 1 ]; then   # BL-399-PUSH-NOVERIFY
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "git push --no-verify skips the pre-push hook, which is where the review-before-push check runs. Remove --no-verify (git also accepts it shortened to --no-verif or --no-veri) and push normally. A dry run is git push -n, which is not refused."}}
HOOKEOF
  exit 0
fi

# `## BL-399:` WHAT THE READER COULD NOT READ IS NOT PASSED AS READ. Three
# kinds of text have two readings, and each reading hides a command from the
# other (X in `_soif_gitcmd_scan`; each shape quoted below ran git with the
# hook skipped in at least one of bash 3.2.57 and zsh 5.9, measured):
#   1  a `<<` that may or may not open a here-document — inside a `((` pair
#      that is not certainly arithmetic (`((cat <<EOF` … `) )` is a
#      here-document to zsh and none to bash 3.2), while a `[` is open
#      (`a[1<<EOF]=x` is a shift to bash, `echo a[1<<EOF]` a here-document),
#      or with a `$` in its end word (`<<$'E\047OF'`). Stepping over the body
#      hides the commands of the first reading; reading it as commands lets a
#      quote in it swallow those of the second. Also a `<<` after a
#      here-document whose end line never came: the reader has stopped
#      looking by then (`# BL-399-LEX-UNCLOSED-HEREDOC`). And a here-document
#      with more body lines ending in a backslash than the reader joins: the
#      shell joins such a line to the next before it looks for the end line,
#      the joining has a budget, and past it the reader does not know which
#      line ends the body (`# BL-399-LEX-HEREDOC-JOIN`).
#   2  a NUL escape in a word git or gh reads (`$'--no-\x76erify\0'`): bash
#      drops what follows it inside the quotes, zsh keeps it and the kernel
#      cuts the argument.
#   3  a backquote inside backquotes.
# None of them is how a commit is normally written, so a command that names
# git or gh and holds one is refused, with the kind in the reason. The fourth
# reason is the reader not running at all (`# BL-399-READER-UNAVAILABLE-CLOSED`).
# Here, after the three arms above: what the reader DID read keeps its own
# reason. NOT covered: the constructs the reader misreads without knowing it
# (`## BL-399:` residuals — a `${ }` it cannot read to its end is the main one).
if _is_unread_git_or_gh "$COMMAND"; then   # BL-399-UNREAD
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "pre-commit gate: this command names git or gh, and this check cannot read it for certain: ${_GCS_XWHY} So it cannot tell whether an option that skips the hooks is in the command. Run the git or gh command on its own, written plainly."}}
HOOKEOF
  exit 0
fi

# --- BL-015: pending-approval sentinel reader ---
# Blocks git commit and gh pr create when .claude/pending-approval.json exists.
# Runs after security gates (SOIF_*, no-remote, --no-verify, core.hooksPath,
# push --no-verify, the unread arm) but before
# workflow gates (--amend, bl006_check, --check-commit-ready) so pending
# approval preempts workflow concerns without hiding security violations.
# See docs/builders-guide.md "Structured Decision Points" for the contract.

# `## BL-320:` the question may be schema 2 (Development Guardrails 4.4.0's
# approval design B: options {id, text, approves}) or schema 1 ("A1: text"
# strings). Each option is shown with what picking it does, and the route the
# agent is given depends on the project's Guardrails version (_pa_route): with
# 4.4.0 and later the USER answers by replying with the option id, twice, and
# the Guardrails record the pick and remove the question — so the agent is NOT
# told to run --resolve (an early --resolve withdraws the user's question).
# Older versions keep the old route. The lib is loaded guardedly, in this
# file's idiom: without it the route is "unknown" and the old text is shown.
if [ -f "$SCRIPT_DIR/lib/guardrails.sh" ]; then
  # shellcheck source=scripts/lib/guardrails.sh
  . "$SCRIPT_DIR/lib/guardrails.sh"
fi
_pa_route() {   # SENTINEL — pick | legacy | unknown, from the sentinel's project
  local root
  root="$(dirname "$(dirname "$1")")"
  if command -v soif_gr_route >/dev/null 2>&1; then soif_gr_route "$root"; else echo unknown; fi
}

build_pa_rich_reason() {
  local sentinel="$1" action_label="$2"
  local question options recommendation offered_at route schema hint
  question=$(jq -er '.question' "$sentinel") || return 1
  options=$(jq -er 'if .schema == 2 then (.options | map("  \(.id) — \(.text) [\(if .approves == "commit" then "approves committing the staged change" else "approves nothing" end)]")) else (.options | map("  " + .)) end | join("\n")' "$sentinel") || return 1   # BL-320-GATE-RENDER
  recommendation=$(jq -er '.recommendation' "$sentinel") || return 1
  offered_at=$(jq -er '.offered_at' "$sentinel") || return 1
  schema=$(jq -r 'if .schema == 2 then 2 else 1 end' "$sentinel")
  route="$(_pa_route "$sentinel")"   # BL-320-GATE-ROUTE
  if [ "$route" = pick ] && [ "$schema" != 2 ]; then
    hint="This question is in the older format (schema 1), which the Development Guardrails 4.4.0 and later cannot take an answer to. Withdraw it (scripts/pending-approval.sh --clear), then ask again with scripts/pending-approval.sh --offer, after staging the change."
  elif [ "$route" = pick ]; then
    # `## BL-322:` S4: the commit's whole shape, and the -F route for a message
    # the Guardrails refuse (a protected path, or from 4.4.1 a hook script that
    # writes approvals, named in it).
    hint="Stop and wait. The user answers by replying with the option id (for example: $recommendation), then again once the Development Guardrails have shown them the question and the staged change; the Guardrails then record the pick and remove this question. Do not remove it yourself. After a pick that approves the commit, commit with a lone git commit -m \"subject\" -m \"body\" (nothing before it, not even cd <folder> &&; nothing after it; no -a, no paths). If the message names a Guardrails hook script such as mark-evaluated.sh or record-approval.sh, or a path they protect, such as .claude/settings.json, .claude/framework or .git/hooks, they refuse the command: write the message to a file outside the project with the Write tool and commit with git commit -F <that file>. To withdraw the question instead: scripts/pending-approval.sh --clear"   # BL-322-S4-GATE-HINT
  else
    hint="Wait for the user to pick one, then:
  scripts/pending-approval.sh --resolve"
  fi
  cat <<EOF
pre-commit gate: $action_label blocked — pending user decision.

Pending question: "$question"
Options:
$options
Recommendation: $recommendation
Offered at: $offered_at

$hint
EOF
}

build_pa_malformed_reason() {
  local sentinel="$1" action_label="$2"
  cat <<EOF
pre-commit gate: $action_label blocked — pending user decision.

The sentinel file $sentinel exists but is malformed.
Treated as "in flight" per the CDF 4.2.3 contract.

If this is a stale file from a crashed session, remove it manually:
  rm $sentinel
EOF
}

# BL-278-SENTINEL-ROOT — the sentinel belonging to the repository that contains
# the hook envelope's `.cwd`.
#
# WHAT `.cwd` IS, precisely: the directory Claude is in BEFORE the intercepted
# command runs. It is NOT the repository the command will run in. So this arm
# covers exactly one shape — a bare `git commit` issued while `.cwd` is inside
# the repository that owns the sentinel — and no other. `git -C <path> commit`
# and `cd <path> && git commit` carry their target only in the command text,
# and nothing here resolves a repository from it. (Since `## BL-399:`
# `_is_git_commit` does match the `-C` shape, so such a commit reaches this
# hold — judged on the session's sentinel and `.cwd`'s, still not on the `-C`
# target's.) `## BL-278:` records both as an open residual with the probes that
# showed it; resolving the target from the command text is a change to a
# security arm and is left to the maintainer.
#
# `$sentinel` below is a BARE RELATIVE LITERAL, and on the PreToolUse path this
# script never changes directory: its only `cd` is in the TERMINAL_MODE branch,
# which this path does not take, and CLAUDE_PROJECT_DIR appears nowhere in this
# file. So the literal resolves against whatever cwd Claude Code hands the hook
# — the SESSION's project directory — never against the commit's target. That is
# the ABSENCE of root resolution rather than a wrong one, and it cuts both ways.
# Measured 2026-09-13: a sentinel in the session's project blocked a commit in
# an unrelated clone with no .claude/ of its own, AND a repository carrying its
# OWN sentinel was NOT blocked when committed to from a session rooted
# elsewhere.
#
# The second case is what this arm closes, for the bare-`git commit` shape, and
# it is the one the design says must work: docs/builders-guide.md § "Structured
# Decision Points: The Pending-Approval Sentinel" ships this reader INTO each project (`upgrade-project.sh` "copies … the
# updated scripts/pre-commit-gate.sh into existing projects, so the enforcement
# … goes live immediately on upgrade") precisely so a project's own sentinel
# gates that project's own commits.
#
# ADDITIVE ON PURPOSE. The session-relative read above is untouched, so nothing
# that blocks today stops blocking; this only covers the case where NOTHING
# fired. Whether a session-scoped hold SHOULD reach other repositories is
# UNSTATED in the design and is deliberately left alone — `## BL-278:` records
# both readings and decides neither.
#
# FAILS CLOSED: every unreadable or unresolvable input returns 1, which degrades
# to exactly today's behaviour rather than to permissiveness.
_pa_target_sentinel() {
  local c root
  c=$(printf '%s' "${INPUT:-}" | jq -r '.cwd // empty' 2>/dev/null) || return 1
  [ -n "$c" ] || return 1
  [ -d "$c" ] || return 1
  root=$(git -C "$c" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$root" ] || return 1
  printf '%s/.claude/pending-approval.json\n' "$root"
}

pa_check() {
  # Only applies to git commit or gh pr create. Other commands fall through.
  local is_commit=false is_pr=false
  _is_git_commit "$COMMAND" && is_commit=true
  _is_gh_pr_create "$COMMAND" && is_pr=true
  [ "$is_commit" = false ] && [ "$is_pr" = false ] && return 0

  local sentinel=".claude/pending-approval.json"
  if [ ! -f "$sentinel" ]; then
    sentinel="$(_pa_target_sentinel)" || sentinel=""
    [ -n "$sentinel" ] && [ -f "$sentinel" ] || return 0
  fi

  local action_label="commit"
  [ "$is_pr" = true ] && action_label="PR creation"

  local reason
  if reason=$(build_pa_rich_reason "$sentinel" "$action_label" 2>/dev/null); then
    :
  else
    reason=$(build_pa_malformed_reason "$sentinel" "$action_label")
  fi

  local escaped
  escaped=$(echo "$reason" | tr '\n' ' ' | sed 's/"/\\"/g')
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "$escaped"}}
HOOKEOF
  exit 0
}

pa_check
# --- end BL-015 block ---

# Warn on git commit --amend (rewrites commit history, bypasses build loop for amended content)
if _is_git_commit "$COMMAND" && echo "$COMMAND" | grep -qE -- '--amend'; then
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow", "permissionDecisionReason": "WARNING: git commit --amend rewrites the previous commit. Ensure the amended content has been through the full Build Loop. If this amend adds new source code, consider a new commit instead."}}
HOOKEOF
  exit 0
fi

# --- BL-072 Phase C1: TDD-ordering detector (WARN mode, measurement) ---
# Fires on feat/fix/refactor commits that add/modify implementation files
# with NO test file in the same commit AND no test file earlier on the branch
# (git diff main...HEAD). On trigger it prints a [WARN] would-block
# explanation to stderr and appends a JSON row to
# .claude/tdd-warn-ledger.jsonl. It is measurement-only: it NEVER denies and
# NEVER changes the exit code (the hook still exits 0). Phase C2 (the hard
# block) is deliberately NOT implemented here — it ships only after Karl
# reviews the measured false-block rate from the dogfood replay.
#
# The file-classification core (_bl072_classify_paths) lives in
# scripts/lib/tdd-classify.sh and is shared verbatim with the replay tool.
# Known C1 limitation: classification is path-based only, so a feat/fix/
# refactor commit that changes ONLY comments in an implementation file still
# counts as implementation and will WARN. WARN-only makes that safe; the
# dogfood surfaces it as a false positive.

# _commit_msg_file — the file `git commit` reads its message from, as the shell
# would hand it over: `-F <f>`, `-F<f>`, a short-option cluster ending in F
# (`-sF <f>`), `--file <f>` or `--file=<f>`, with one layer of single or double
# quotes (and a backslash escape) removed and an unquoted leading `~/` expanded.
# Only words after the `commit` word count, up to a shell operator or `--`, and
# the value of an option that takes one (-m, -c, -C, --message, --author, …) is
# skipped, so a message that is the word "-F" is never read as the option.
# Prints nothing when there is no message file; `$VAR` is not expanded.
#
# In a short-option cluster, the first option that takes a value ends it: the
# rest of the word is that value (`## BL-322:` S5, review R2-1: in
# `-Sabc -F f` the `c` of the key id was read as -c, whose value would then be
# the -F). `git commit -h` (2.54) lists the short options with a value: -F, -m,
# -c, -C and -t take one, attached or as the next word; -S[<key-id>] and
# -u[<mode>] take an optional one, attached only, so they never take the next
# word. -U <n> is left out: its value is a number, which spells no option, and
# git refuses one that is not. A leading `:(optional)` (gitcli, "Magic filename
# options": a missing file means no -F at all) is not part of the path (R-S5-5).
#
# `## BL-322:` S4, review round 1 (R-S4-1). The four readers below matched
# "-F, whitespace, then non-spaces" with sed: a QUOTED path kept its quotes and
# was never read, and `--file` was not seen at all, so the message checks here
# saw no message — measured: a feat: commit with no Build Loop, refused with an
# unquoted path, was allowed with the same path in quotes (the commit-msg hook
# refused it later). S4 tells the agent to commit with `git commit -F <file>`.
_commit_msg_file() {   # BL-322-S4-MSGFILE
  printf '%s' "$COMMAND" | awk '
    function fp(p) { if (substr(p, 1, 11) == ":(optional)") p = substr(p, 12); return p }   # BL-322-S5-MSGFILE-OPTIONAL
    { src = src (NR > 1 ? "\n" : "") $0 }
    END {
      n = 0; tok = ""; have = 0; q = ""; L = length(src)
      for (i = 1; i <= L; i++) {
        c = substr(src, i, 1)
        if (q == "\047") { if (c == "\047") q = ""; else tok = tok c; continue }
        if (q == "\"") {
          if (c == "\\" && i < L && index("\"\\$`", substr(src, i + 1, 1)) > 0) { tok = tok substr(src, i + 1, 1); i++; continue }
          if (c == "\"") q = ""; else tok = tok c
          continue
        }
        if (c == "\047" || c == "\"") { q = c; have = 1; continue }   # BL-322-S4-MSGFILE-QUOTE
        if (c == "\\" && i < L) { tok = tok substr(src, i + 1, 1); have = 1; i++; continue }
        if (c == " " || c == "\t" || c == "\n") { if (have) { t[++n] = tok; tok = ""; have = 0 }; continue }
        if (!have && c == "~" && (i == L || substr(src, i + 1, 1) == "/")) { tok = ENVIRON["HOME"]; have = 1; continue }
        tok = tok c; have = 1
      }
      if (have) t[++n] = tok
      for (k = 1; k <= n; k++) if (t[k] == "commit") break   # BL-322-S4-MSGFILE-COMMIT
      for (k = k + 1; k <= n; k++) {
        w = t[k]
        if (w == "&&" || w == "||" || w == ";" || w == "|" || w == "&" || w == "--") exit
        if (w == "-F" || w == "--file") { if (k < n) print fp(t[k + 1]); exit }   # BL-322-S4-MSGFILE-LONG
        if (substr(w, 1, 7) == "--file=") { print fp(substr(w, 8)); exit }   # BL-322-S4-MSGFILE-LONGEQ
        if (w == "--message" || w == "--author" || w == "--date" || w == "--cleanup" || w == "--trailer" \
            || w == "--reuse-message" || w == "--reedit-message" || w == "--fixup" || w == "--squash") { k++; continue }
        if (substr(w, 1, 1) == "-" && substr(w, 2, 1) != "-") {
          for (j = 2; j <= length(w); j++) {
            l = substr(w, j, 1)
            if (l == "F") { r = substr(w, j + 1); if (r != "") print fp(r); else if (k < n) print fp(t[k + 1]); exit }   # BL-322-S4-MSGFILE-CLUSTER
            if (l == "m" || l == "c" || l == "C" || l == "t") {   # BL-322-S5-MSGFILE-REQVAL
              if (j == length(w)) k++   # BL-322-S4-MSGFILE-SKIPVAL
              break
            }
            if (l == "S" || l == "u") break   # BL-322-S5-MSGFILE-OPTVAL
          }
        }
      }
    }'
}

# Extract the first line (subject) of the prospective commit message from the
# Bash command. Self-contained so the detector can run early, before the
# BL-006 block, and fire even for commits a later gate would deny.
_tdd_extract_subject() {
  local s=""
  if echo "$COMMAND" | grep -qE "<<'?EOF'?"; then
    s=$(printf '%s\n' "$COMMAND" | awk '
      /<<'"'"'?EOF'"'"'?/ { flag=1; next }
      /^EOF$/ { flag=0 }
      flag && !printed && NF>0 { print; printed=1; exit }
    ')
  fi
  if [ -z "$s" ]; then
    s=$(printf '%s' "$COMMAND" | sed -nE 's/.*-m "([^"]*)".*/\1/p' | head -n 1)
    if [ -z "$s" ]; then
      s=$(printf '%s' "$COMMAND" | sed -nE "s/.*-m '([^']*)'.*/\\1/p" | head -n 1)
    fi
    s=$(printf '%s\n' "$s" | head -n 1)
  fi
  if [ -z "$s" ]; then
    local f=""
    f="$(_commit_msg_file)"   # BL-322-S4-MSGFILE-TDD
    if [ -n "$f" ] && [ -r "$f" ]; then
      s=$(head -n 1 "$f")
    fi
  fi
  printf '%s' "$s"
}

# Append one row to the WARN ledger. Must NEVER fail the commit under set -e,
# hence every step is guarded with `|| return 0`.
append_tdd_ledger() {
  local subject="$1" files="$2"
  command -v jq >/dev/null 2>&1 || return 0
  local ledger=".claude/tdd-warn-ledger.jsonl"
  [ -d .claude ] || mkdir -p .claude 2>/dev/null || return 0
  local files_json
  files_json=$(printf '%s\n' "$files" | grep -v '^[[:space:]]*$' | jq -R . 2>/dev/null | jq -s . 2>/dev/null) || return 0
  [ -n "$files_json" ] || files_json='[]'
  local row
  row=$(jq -cn \
    --arg date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg subject "$subject" \
    --argjson files "$files_json" \
    '{date:$date, subject:$subject, files:$files, would_block:true}' 2>/dev/null) || return 0
  printf '%s\n' "$row" >> "$ledger" 2>/dev/null || return 0
  return 0
}

# Emit the WARN diagnostic (stderr) + ledger row. rc is untouched.
emit_tdd_warn() {
  local subject="$1" files="$2" type
  type=$(printf '%s' "$subject" | sed -nE 's/^(feat|fix|refactor).*/\1/p')
  {
    echo "[WARN] BL-072 TDD ordering: '$type:' commit ships implementation without a matching test."
    echo "[WARN]   Subject: $subject"
    echo "[WARN]   Impl files (no test in this commit, none earlier on the branch):"
    printf '%s\n' "$files" | grep -v '^[[:space:]]*$' | sed 's/^/[WARN]     - /' || true
    echo "[WARN]   Under BL-072 Phase C2 (hard block) this commit WOULD BE BLOCKED."
    echo "[WARN]   Write the failing test first (test-driven), or — once C2 ships —"
    echo "[WARN]   attest the exception with SOLO_TDD_ATTESTED=1. This is a WARNING"
    echo "[WARN]   only: the commit is NOT blocked and is being recorded for measurement."
  } >&2
  # rc must stay 0 no matter what — this is measurement, never a block.
  append_tdd_ledger "$subject" "$files" || true
  return 0
}

tdd_warn_check() {
  _is_git_commit "$COMMAND" || return 0

  # Derivative-commit filters (same set as bl006_check): pass through. The two
  # sentinel lines mirror tdd_terminal_enforce (BL-172): a resumed cherry-pick/
  # revert committed with a plain `git commit` carries no cherry-pick/revert in
  # the command string, so the command-string filter below would miss it — the
  # sentinel file catches it, exactly as MERGE_HEAD already does for a merge.
  echo "$COMMAND" | grep -qE '\-\-amend\b' && return 0
  # BL-176: git-dir-aware, so the skip fires inside a linked worktree too.
  _derivative_resume_in_progress && return 0   # BL-176-RESUME-SKIP-TDDWARN
  echo "$COMMAND" | grep -qE '\bgit\b.*\b(merge|revert|cherry-pick)\b' && return 0
  echo "$COMMAND" | grep -qE '\bgh\b.*\bpr\b.*\bmerge\b.*\-\-squash' && return 0

  # Detection is shared with the --terminal-mode enforcement via _tdd_triggers
  # (single source of truth). The staged set is fed as git NAME-STATUS so the
  # C2 classifier can exclude pure deletions (the C1 path-only reader could
  # not). Without the classifier lib, no-op (safe — C1 was WARN-only anyway).
  local subject staged_status
  subject=$(_tdd_extract_subject)
  command -v _bl072_classify_status >/dev/null 2>&1 || return 0
  staged_status=$(git diff --cached --name-status 2>/dev/null || true)

  local _fire=0
  _tdd_triggers "$subject" "$staged_status" && _fire=1   # BL-072-TDD-DETECT
  [ "$_fire" = "1" ] || return 0

  # TRIGGER — implementation shipped without tests. This PreToolUse surface is
  # WARN-only measurement (rc unchanged); the tier-keyed hard block lives on the
  # --terminal-mode git-hook surface (tdd_terminal_enforce).
  local impl_files
  impl_files=$(printf '%s\n' "$staged_status" | _bl072_impl_files || true)
  emit_tdd_warn "$subject" "$impl_files"
  return 0
}

tdd_warn_check
# --- end BL-072 Phase C1 block ---

# --- BL-006: commit-message-triggered Build Loop enforcement ---
# Scope: only fires on `git commit` authoring events (not merges, reverts,
# cherry-picks, squash-merges, or editor-case commits). Extracts the message
# from -m "..." / heredoc / -F file and delegates the policy decision to
# process-checklist.sh --check-commit-message.

bl006_check() {
  # Only apply to `git commit` subcommands.
  _is_git_commit "$COMMAND" || return 0

  # Derivative-commit filters: pass through.
  # --amend is already handled above (warns, exits). Belt-and-braces.
  echo "$COMMAND" | grep -qE '\-\-amend\b' && return 0
  # Merge / cherry-pick / revert in progress. BL-176: this site was MERGE_HEAD-
  # ONLY until the shared helper landed — a cherry-pick or revert RESUMED with a
  # plain `git commit` (no keyword for the command-string filter below to catch)
  # was refused here even though its commit-msg sibling bl006_terminal_enforce
  # passed it. Now both honor the same three sentinels, git-dir-aware.
  _derivative_resume_in_progress && return 0   # BL-176-RESUME-SKIP-BL006CHECK
  # Other derivative commands that might embed feat: in their message.
  echo "$COMMAND" | grep -qE '\bgit\b.*\b(merge|revert|cherry-pick)\b' && return 0
  echo "$COMMAND" | grep -qE '\bgh\b.*\bpr\b.*\bmerge\b.*\-\-squash' && return 0

  # Extract the message subject.
  local msg=""

  # 1. Heredoc: look for -m "$(cat <<EOF or -m "$(cat <<'EOF'
  if echo "$COMMAND" | grep -qE "<<'?EOF'?"; then
    # awk: after the <<EOF or <<'EOF' marker, the first non-empty content line
    # before a standalone EOF is the subject.
    msg=$(printf '%s\n' "$COMMAND" | awk '
      /<<'"'"'?EOF'"'"'?/ { flag=1; next }
      /^EOF$/ { flag=0 }
      flag && !printed && NF>0 { print; printed=1; exit }
    ')
  fi

  # 2. Inline -m "..." (double or single quotes). Only if heredoc didn't match.
  if [ -z "$msg" ]; then
    # Try double-quoted first, then single-quoted. Capture up to the closing
    # quote. This is best-effort; exotic escaping falls through.
    msg=$(printf '%s' "$COMMAND" | sed -nE 's/.*-m "([^"]*)".*/\1/p' | head -n 1)
    if [ -z "$msg" ]; then
      msg=$(printf '%s' "$COMMAND" | sed -nE "s/.*-m '([^']*)'.*/\\1/p" | head -n 1)
    fi
    # Split on real newlines; take first line.
    msg=$(printf '%s\n' "$msg" | head -n 1)
  fi

  # 3. -F <file>. Only if no -m at all was seen.
  if [ -z "$msg" ]; then
    local f=""
    f="$(_commit_msg_file)"   # BL-322-S4-MSGFILE-BL006
    if [ -n "$f" ] && [ -r "$f" ]; then
      msg=$(head -n 1 "$f")
    fi
  fi

  # Empty: fall through (editor case or parse miss).
  [ -z "$msg" ] && return 0

  # Delegate to the subcommand. Capture both streams (print_fail uses stdout;
  # echo-to-stderr is used for remediation lines).
  local policy_err policy_exit=0
  policy_err=$("$SCRIPT_DIR/process-checklist.sh" --check-commit-message "$msg" 2>&1) || policy_exit=$?

  if [ "$policy_exit" -ne 0 ]; then
    local reason
    reason=$(echo "$policy_err" | tr '\n' ' ' | sed 's/"/\\"/g')
    cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "$reason"}}
HOOKEOF
    exit 0
  fi

  return 0
}

bl006_check
# --- end BL-006 block ---

# --- Cycle-8 slot-5: operator-side lint promotion ---
# Promotes the two CI lints (PR #72 counter-antipattern, PR #76
# backlog-references) from CI-only to ALSO running at commit time, so
# regressions are caught locally before reaching CI. Two integration
# points share the same enforcement:
#   • PreToolUse path (this function): re-extracts the prospective
#     commit message from the Bash command (same heuristics as
#     bl006_check) and pipes it to lint-backlog-references.sh
#     --pre-commit-mode. Counter-antipattern lint runs unconditionally
#     because it's a full-tree scan, not message-scoped.
#   • --terminal-mode branch (above): same two lints, reading the
#     message from .git/COMMIT_EDITMSG.
# SKIP_LINT=1 escape hatch: a misconfigured pre-commit-gate.sh or a
# transient lint regression must not strand the operator. The escape
# is logged via stderr so emergency use is visible. Pair with the
# bypass-audit ledger via the SessionStart detector — the bypass is
# still recorded as a recoverable signal.

# Extract a one-line subject from the prospective commit message (same
# heuristics as bl006_check). Returns the body too if heredoc was used.
extract_commit_message() {
  local msg=""
  # 1. Heredoc — return the full body between the EOF markers so the
  # backlog-references lint can scan tokens anywhere in the message.
  if echo "$COMMAND" | grep -qE "<<'?EOF'?"; then
    msg=$(printf '%s\n' "$COMMAND" | awk '
      /<<'"'"'?EOF'"'"'?/ { flag=1; next }
      /^EOF$/ { flag=0 }
      flag { print }
    ')
  fi
  # 2. Inline -m "..."
  if [ -z "$msg" ]; then
    msg=$(printf '%s' "$COMMAND" | sed -nE 's/.*-m "([^"]*)".*/\1/p' | head -n 1)
    if [ -z "$msg" ]; then
      msg=$(printf '%s' "$COMMAND" | sed -nE "s/.*-m '([^']*)'.*/\\1/p" | head -n 1)
    fi
  fi
  # 3. -F <file>
  if [ -z "$msg" ]; then
    local f=""
    f="$(_commit_msg_file)"   # BL-322-S4-MSGFILE-LINT
    if [ -n "$f" ] && [ -r "$f" ]; then
      msg=$(cat "$f")
    fi
  fi
  printf '%s' "$msg"
}

emit_lint_block() {
  local reason
  reason=$(echo "$1" | tr '\n' ' ' | sed 's/"/\\"/g')
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "$reason"}}
HOOKEOF
  exit 0
}

lints_check() {
  _is_git_commit "$COMMAND" || return 0

  # Derivative-commit filters: same as bl006_check. BL-176: this site was also
  # MERGE_HEAD-only and is now on the shared, git-dir-aware three-sentinel set.
  echo "$COMMAND" | grep -qE '\-\-amend\b' && return 0
  _derivative_resume_in_progress && return 0   # BL-176-RESUME-SKIP-LINTS
  echo "$COMMAND" | grep -qE '\bgit\b.*\b(merge|revert|cherry-pick)\b' && return 0
  echo "$COMMAND" | grep -qE '\bgh\b.*\bpr\b.*\bmerge\b.*\-\-squash' && return 0

  # Escape hatch.
  if [ "${SKIP_LINT:-0}" = "1" ]; then
    echo "[pre-commit-gate] SKIP_LINT=1 set — bypassing counter-antipattern + backlog-references + fix-functions-stderr + raw-read-prompt + tests-registered + no-live-remote-in-tests lints" >&2
    return 0
  fi

  # Prefer the project-local copy of each lint (upgrade-project.sh
  # installs the lints into the project's scripts/ dir alongside
  # pre-commit-gate.sh). Fall back to the framework copy so the gate
  # still self-checks when run from the framework repo's own working
  # tree. Project root = `git rev-parse --show-toplevel` from the
  # current cwd, since Claude Code invokes the hook from the project.
  local proj_root ca_lint="" br_lint="" ff_lint="" rr_lint="" tr_lint="" nr_lint=""
  proj_root=$(git rev-parse --show-toplevel 2>/dev/null || echo "")
  for cand in "$proj_root/scripts/lint-counter-antipattern.sh" \
              "$SCRIPT_DIR/lint-counter-antipattern.sh"; do
    [ -n "$cand" ] && [ -f "$cand" ] && { ca_lint="$cand"; break; }
  done
  for cand in "$proj_root/scripts/lint-backlog-references.sh" \
              "$SCRIPT_DIR/lint-backlog-references.sh"; do
    [ -n "$cand" ] && [ -f "$cand" ] && { br_lint="$cand"; break; }
  done
  for cand in "$proj_root/scripts/lint-fix-functions-stderr.sh" \
              "$SCRIPT_DIR/lint-fix-functions-stderr.sh"; do
    [ -n "$cand" ] && [ -f "$cand" ] && { ff_lint="$cand"; break; }
  done
  for cand in "$proj_root/scripts/lint-raw-read-prompt.sh" \
              "$SCRIPT_DIR/lint-raw-read-prompt.sh"; do
    [ -n "$cand" ] && [ -f "$cand" ] && { rr_lint="$cand"; break; }
  done
  for cand in "$proj_root/scripts/lint-tests-registered.sh" \
              "$SCRIPT_DIR/lint-tests-registered.sh"; do
    [ -n "$cand" ] && [ -f "$cand" ] && { tr_lint="$cand"; break; }
  done
  for cand in "$proj_root/scripts/lint-no-live-remote-in-tests.sh" \
              "$SCRIPT_DIR/lint-no-live-remote-in-tests.sh"; do
    [ -n "$cand" ] && [ -f "$cand" ] && { nr_lint="$cand"; break; }
  done

  # Counter-antipattern: full repo-relative scan, fast.
  if [ -n "$ca_lint" ]; then
    local ca_out ca_exit=0
    ca_out=$(bash "$ca_lint" 2>&1) || ca_exit=$?
    if [ "$ca_exit" -ne 0 ]; then
      emit_lint_block "pre-commit gate: scripts/lint-counter-antipattern.sh failed. ${ca_out} Fix the antipattern or append '# lint-counter-antipattern: allow <reason>' to the capture line. Run 'SKIP_LINT=1 git commit ...' to bypass in an emergency (logged to .claude/bypass-audit.json)."
    fi
  fi

  # Backlog-references: needs the prospective commit message.
  if [ -n "$br_lint" ]; then
    local msg
    msg=$(extract_commit_message)
    # Empty message → editor case; skip the lint (the editor will
    # produce a message that the post-commit history will catch).
    if [ -n "$msg" ]; then
      local br_out br_exit=0
      br_out=$(printf '%s' "$msg" | bash "$br_lint" --pre-commit-mode 2>&1) || br_exit=$?
      if [ "$br_exit" -ne 0 ]; then
        emit_lint_block "pre-commit gate: scripts/lint-backlog-references.sh failed. ${br_out} Add the missing BL entry, fix the typo, or add the citation/allowlist marker. Run 'SKIP_LINT=1 git commit ...' to bypass in an emergency (logged to .claude/bypass-audit.json)."
      fi
    fi
  fi

  # fix-functions-stderr: full repo-relative scan, fast.
  if [ -n "$ff_lint" ]; then
    local ff_out ff_exit=0
    ff_out=$(bash "$ff_lint" 2>&1) || ff_exit=$?
    if [ "$ff_exit" -ne 0 ]; then
      emit_lint_block "pre-commit gate: scripts/lint-fix-functions-stderr.sh failed. ${ff_out} Surface the diagnostic (drop the 2>/dev/null) or append '# lint-fix-functions-stderr: allow <reason>' to the offending line. Run 'SKIP_LINT=1 git commit ...' to bypass in an emergency (logged to .claude/bypass-audit.json)."
    fi
  fi

  # raw-read-prompt: full repo-relative scan, fast.
  if [ -n "$rr_lint" ]; then
    local rr_out rr_exit=0
    rr_out=$(bash "$rr_lint" 2>&1) || rr_exit=$?
    if [ "$rr_exit" -ne 0 ]; then
      emit_lint_block "pre-commit gate: scripts/lint-raw-read-prompt.sh failed. ${rr_out} Migrate to prompt_input / prompt_yes_no (scripts/lib/helpers.sh) or append '# lint-raw-read-prompt: allow <reason>'. Run 'SKIP_LINT=1 git commit ...' to bypass in an emergency (logged to .claude/bypass-audit.json)."
    fi
  fi

  # tests-registered (BL-038): structural backstop for orphan tests.
  # Full repo-relative scan, fast.
  if [ -n "$tr_lint" ]; then
    local tr_out tr_exit=0
    tr_out=$(bash "$tr_lint" 2>&1) || tr_exit=$?
    if [ "$tr_exit" -ne 0 ]; then
      emit_lint_block "pre-commit gate: scripts/lint-tests-registered.sh failed. ${tr_out} Register the test in tests/full-project-test-suite.sh (or another aggregator) following the BL-034 cohort pattern, or add '# LINT_TEST_REGISTRATION_EXEMPT: <reason>' to the file header. Run 'SKIP_LINT=1 git commit ...' to bypass in an emergency (logged to .claude/bypass-audit.json)."
    fi
  fi

  # no-live-remote-in-tests (BL-076): every init.sh run under tests/ must be
  # provably hermetic so the suite can never create a REAL repo on an
  # authenticated host. Full repo-relative scan.
  if [ -n "$nr_lint" ]; then
    local nr_out nr_exit=0
    nr_out=$(bash "$nr_lint" 2>&1) || nr_exit=$?
    if [ "$nr_exit" -ne 0 ]; then
      emit_lint_block "pre-commit gate: scripts/lint-no-live-remote-in-tests.sh failed. ${nr_out} Make the init.sh run hermetic — add --no-remote-creation (or --git-host other + a fake --remote-url, or route gh/glab/curl through a mocked CLI). Run 'SKIP_LINT=1 git commit ...' to bypass in an emergency (logged to .claude/bypass-audit.json)."
    fi
  fi

  return 0
}

lints_check
# --- end cycle-8 slot-5 block ---

# Block git push --force (overwrites branch history).
# Uses _is_git_push_force (defined above) — tightened classifier that
# ignores quoted search strings and read-only git operations against
# files whose paths embed the phrase. See tests-precommit-process-2.
if _is_git_push_force "$COMMAND"; then
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "Force push overwrites branch history and can destroy audit evidence. Use normal push. If you need to rewrite history, ask the Orchestrator."}}
HOOKEOF
  exit 0
fi

# Block gh repo create --push (bypasses branch-safety by pushing to a new remote without gate checks)
if echo "$COMMAND" | grep -qE '\bgh\b.*\brepo\b.*\bcreate\b.*--push'; then
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "gh repo create --push bypasses branch safety checks by pushing directly to a new remote. Create the repo without --push, then use git push after process checks pass."}}
HOOKEOF
  exit 0
fi

# Only gate git commit and gh pr create for process checklist enforcement
IS_COMMIT=false
IS_PR=false
if _is_git_commit "$COMMAND"; then
  IS_COMMIT=true
elif _is_gh_pr_create "$COMMAND"; then
  IS_PR=true
fi

if [ "$IS_COMMIT" = false ] && [ "$IS_PR" = false ]; then
  exit 0
fi

# code-process-checklist-5: extract the prospective commit subject (if
# this is a git commit) and pass it to --check-commit-ready. The
# subject lets the checklist short-circuit the Phase 2 source-commit
# Build Loop block for non-feat Conventional Commit subjects (chore,
# fix, refactor, docs, test, perf, style, build, ci, revert). Feat
# commits — with or without scope, with or without `!` — still trip
# the gate. PR-creation flow (IS_PR=true) has no commit subject; we
# pass an empty string, which preserves the pre-fix file-heuristic
# behaviour.
COMMIT_SUBJECT=""
if [ "$IS_COMMIT" = true ]; then
  # Reuse the same extraction helper used for the BL-006 commit-message
  # path (defined below). Inline a minimal subject-only extraction
  # rather than reordering the file: read first line only.
  RAW_MSG=""
  if echo "$COMMAND" | grep -qE "<<'?EOF'?"; then
    RAW_MSG=$(printf '%s\n' "$COMMAND" | awk '
      /<<'"'"'?EOF'"'"'?/ { flag=1; next }
      /^EOF$/ { flag=0 }
      flag && !printed && NF>0 { print; printed=1; exit }
    ')
  fi
  if [ -z "$RAW_MSG" ]; then
    RAW_MSG=$(printf '%s' "$COMMAND" | sed -nE 's/.*-m "([^"]*)".*/\1/p' | head -n 1)
    if [ -z "$RAW_MSG" ]; then
      RAW_MSG=$(printf '%s' "$COMMAND" | sed -nE "s/.*-m '([^']*)'.*/\\1/p" | head -n 1)
    fi
    RAW_MSG=$(printf '%s\n' "$RAW_MSG" | head -n 1)
  fi
  if [ -z "$RAW_MSG" ]; then
    F="$(_commit_msg_file)"   # BL-322-S4-MSGFILE-SUBJECT
    if [ -n "$F" ] && [ -r "$F" ]; then
      RAW_MSG=$(head -n 1 "$F")
    fi
  fi
  COMMIT_SUBJECT="$RAW_MSG"
fi

# Run process checklist check
CHECKLIST_OUTPUT=""
CHECKLIST_EXIT=0
if [ -n "$COMMIT_SUBJECT" ]; then
  CHECKLIST_OUTPUT=$("$SCRIPT_DIR/process-checklist.sh" --check-commit-ready --subject "$COMMIT_SUBJECT" 2>&1) || CHECKLIST_EXIT=$?
else
  CHECKLIST_OUTPUT=$("$SCRIPT_DIR/process-checklist.sh" --check-commit-ready 2>&1) || CHECKLIST_EXIT=$?
fi

if [ "$CHECKLIST_EXIT" -ne 0 ]; then
  # Block the commit
  REASON=$(echo "$CHECKLIST_OUTPUT" | tr '\n' ' ' | sed 's/"/\\"/g')
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "$REASON"}}
HOOKEOF
  exit 0
fi

# For PR creation: additional checks
if [ "$IS_PR" = true ]; then
  # Check no UAT session in progress
  PROCESS_STATE=".claude/process-state.json"
  if [ -f "$PROCESS_STATE" ] && command -v jq &>/dev/null; then
    UAT_STARTED=$(jq -r '.uat_session.started_at // empty' "$PROCESS_STATE" 2>/dev/null)
    if [ -n "$UAT_STARTED" ]; then
      UAT_STEPS_DONE=$(jq -r '.uat_session.steps_completed | length' "$PROCESS_STATE" 2>/dev/null)
      if [ "$UAT_STEPS_DONE" -lt 9 ]; then
        cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "UAT session in progress with incomplete steps ($UAT_STEPS_DONE/9). Complete all UAT steps before creating a PR."}}
HOOKEOF
        exit 0
      fi
    fi

    # Check build_loop is at step 0 or steps 1–5 complete. Per baseline
    # invariant #14, the build/test/commit cycle is steps 1–5
    # (tests_written, tests_verified_failing, implemented, security_audit,
    # documentation_updated). Step 6 (feature_recorded) is bookkeeping
    # that runs AFTER the PR/merge via `test-gate.sh --record-feature`;
    # requiring it pre-PR is a process inversion that contradicts
    # invariant #14. Match the commit-side rule in
    # scripts/process-checklist.sh:require_build_loop_state_for_commit
    # (which already requires only the first 5 steps).
    BUILD_FEATURE=$(jq -r '.build_loop.feature // empty' "$PROCESS_STATE" 2>/dev/null)
    if [ -n "$BUILD_FEATURE" ]; then
      BUILD_STEPS_DONE=$(jq -r '.build_loop.steps_completed | length' "$PROCESS_STATE" 2>/dev/null)
      if [ "$BUILD_STEPS_DONE" -gt 0 ] && [ "$BUILD_STEPS_DONE" -lt 5 ]; then
        cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "Feature '$BUILD_FEATURE' has incomplete Build Loop ($BUILD_STEPS_DONE/5 steps). Complete steps 1–5 (tests_written … documentation_updated) before creating a PR. Step 6 (feature_recorded) is post-PR bookkeeping — record it via scripts/test-gate.sh --record-feature after merge."}}
HOOKEOF
        exit 0
      fi
    fi
  fi
fi

# Process checklist passed. Now check tool usage (warnings only, not blocking).
# `## BL-356:` the session's ledger, named from the session's root — this hook
# runs in Claude's working directory, which may be a worktree or a subdirectory
# holding a different ledger or none. Unset, the path is the cwd-relative one it
# always was. Same spelling as its siblings (grep BL-356-LEDGER-ROOT).
# PHASE_STATE stays per-checkout: it is the checkout's own record.
TOOL_USAGE="${CLAUDE_PROJECT_DIR:+$CLAUDE_PROJECT_DIR/}.claude/tool-usage.json"   # BL-356-LEDGER-ROOT-COMMIT
PHASE_STATE=".claude/phase-state.json"
WARNINGS=""

if [ "$IS_COMMIT" = true ] && [ -f "$TOOL_USAGE" ] && [ -f "$PHASE_STATE" ] && command -v jq &>/dev/null; then
  # Same guard, same reason, and it is fixed HERE TOO because otherwise the one
  # below is inert: under `set -euo pipefail` this line aborts the hook FIRST, so
  # guarding only the accumulation block would have looked correct and changed
  # nothing observable — measured, rc=5 either way until both were guarded.
  # Pre-existing, predating `## BL-233:`; half a fix to a silent-non-enforcement
  # class is worse than none, and this entry is why anyone looked.
  CURRENT_PHASE=$(jq -r '.current_phase // 0' "$PHASE_STATE" 2>/dev/null || printf '0')   # BL-233-WPB-CURPHASE-GUARD

  if [ "$CURRENT_PHASE" = "2" ]; then
    # Check if this is a source commit (reuse staged file check)
    HAS_SOURCE=false
    STAGED=$(git diff --cached --name-only 2>/dev/null || true)
    if echo "$STAGED" | grep -qE '\.(py|ts|tsx|js|jsx|rs|go|cs|kt|java|dart|swift|c|cpp|h)$'; then
      HAS_SOURCE=true
    elif echo "$STAGED" | grep -qE '^(src|lib|app|pkg|internal|cmd)/'; then
      HAS_SOURCE=true
    fi

    if [ "$HAS_SOURCE" = true ]; then
      # Context7 check
      COMMITS_SINCE_CTX7=$(jq -r '.commits_since_last_context7 // 0' "$TOOL_USAGE" 2>/dev/null)
      if [ "$COMMITS_SINCE_CTX7" -ge 2 ] 2>/dev/null; then
        WARNINGS="${WARNINGS}Context7 has not been consulted for library documentation in the last $COMMITS_SINCE_CTX7 commits. Consider checking docs for libraries used in this change. "
      fi

      # Qdrant-find check (first commit of session only)
      QDRANT_FIND=$(jq -r '.qdrant_find_called // false' "$TOOL_USAGE" 2>/dev/null)
      if [ "$QDRANT_FIND" = "false" ]; then
        WARNINGS="${WARNINGS}No prior context retrieved from Qdrant this session. Consider checking for relevant architecture decisions and patterns. "
      fi
    fi
  fi
fi

# ── BL-233 WP-B: the COMMIT half of "warn at commit, block at the phase gate" ─
# Karl's decision (2026-08-17). Storing is NOT per-commit work: a commit that
# produced no insight has nothing to store, so a per-commit BLOCK would be a
# gate people cannot satisfy honestly — and `## BL-149:` is the standing rule
# that such a gate gets deleted. This arm therefore only ever WARNS, and it is
# emitted through the same `permissionDecision: allow` envelope below.
#
# The window here is FORWARD-looking and differs from check-phase-gate.sh's on
# purpose. The gate, run at current_phase N, verifies the crossing INTO N — so
# its window opens at gate (N-1). This warning is about the gate you have not
# hit yet: while working in phase N you are heading for the N→N+1 gate, whose
# window opens at the gate that put you IN phase N. Same rule, different tense.
if [ "$IS_COMMIT" = true ] && [ "$SOIF_ACCUM_LIB_LOADED" = "1" ] \
   && [ -f "$PHASE_STATE" ] && command -v jq &>/dev/null; then
  # `|| printf '0'` IS NOT DECORATION. This file is `set -euo pipefail`, so an
  # unguarded command substitution that fails takes the whole hook with it — and
  # on the PreToolUse path that discards the ENTIRE $WARNINGS accumulator
  # (Context7, qdrant-find, TDD), silently, for a reason unrelated to any of
  # them. Both siblings below already carry the guard; this one did not, and the
  # block it sits in has no `[ -f "$TOOL_USAGE" ]` precondition, so the abort
  # became reachable for any project with an unparseable phase-state.json.
  # That is this file's own header rule — "silently disabling every gate in the
  # file is the exact non-enforcement class `## BL-233:` exists to remove" —
  # applied at the source line and not 1,460 lines later.
  ACC_PHASE=$(jq -r '.current_phase // 0' "$PHASE_STATE" 2>/dev/null || printf '0')   # BL-233-WPB-ACCPHASE-GUARD
  ACC_PREV_KEY=""
  case "$ACC_PHASE" in
    1) ACC_PREV_KEY="phase_0_to_1" ;;
    2) ACC_PREV_KEY="phase_1_to_2" ;;
    3) ACC_PREV_KEY="phase_2_to_3" ;;
  esac

  if [ -n "$ACC_PREV_KEY" ]; then
    # THE SAME derivation the phase gate uses, from the SAME file
    # (scripts/lib/accumulation.sh). It used to be a hand-copied loop that read
    # settings*.json and the ledger but NOT .claude/manifest.json — so on a
    # clone of a project scaffolded by init.sh, where the manifest is the only
    # declaration, the gate blocked and this warning said nothing. The whole
    # posture is "warn at commit, block at the phase gate"; a warning that is
    # silent on the path the fix creates is worse than absent.
    ACC_REQUIRED=false
    if [ "$(accum_requirement_state)" != "none" ]; then
      ACC_REQUIRED=true
    fi

    if [ "$ACC_REQUIRED" = true ]; then
      ACC_STAGED=$(git diff --cached --name-only 2>/dev/null || true)
      ACC_HAS_SOURCE=false
      # Here-strings, not `echo | grep -q`: under `set -o pipefail` that
      # pipeline returns 141 on a MATCH once the payload is big enough
      # (`## BL-238:`), and here a spurious 141 would silently drop the warning.
      # THE SAME predicate the phase gate uses, from the same library — not a
      # copy. Two literals is what the earlier version had, and they had already
      # drifted from process-checklist.sh's dep-manifest list.
      if accum_paths_have_source "$ACC_STAGED"; then
        ACC_HAS_SOURCE=true
      fi

      if [ "$ACC_HAS_SOURCE" = true ]; then
        ACC_PREV=$(jq -r --arg k "$ACC_PREV_KEY" '.gates[$k] // ""' "$PHASE_STATE" 2>/dev/null || printf '')
        [ "$ACC_PREV" = "null" ] && ACC_PREV=""
        # Kept BEFORE validation blanks it, so this half can tell "no gate
        # recorded" from "a gate recorded as garbage" — the same distinction the
        # phase gate makes with `# BL-233-WPB-RAW-SNAPSHOT`.
        ACC_PREV_RAW=$(accum_oneline "$ACC_PREV")
        # VALIDATE before it reaches the warning text. This value is spliced into
        # WARNINGS, which is emitted through a hand-rolled `sed 's/"/\\"/g'` JSON
        # envelope — and a backslash or control character in it makes the whole
        # hook envelope unparseable, so the warning is silently discarded. The
        # phase gate validates the same field (get_gate_date's YYYY-MM-DD regex);
        # this surface did not. Same rule, same place, both sides.
        #
        # This repo's own tracker comment names the antipattern: hand-escaping
        # for a LIST of characters "is a list, not the control CLASS".
        # SANITISE FIRST, then validate. `grep` matches PER LINE, so a value whose
        # FIRST line is a valid date passed this check while still carrying a
        # newline — and jq emits a real newline for a JSON `\n` escape. The value
        # then reached `ESCAPED_WARNINGS=$(echo "$WARNINGS" | sed 's/"/\\"/g')`,
        # which escapes quotes only, making the whole hook envelope invalid JSON.
        # $WARNINGS is the SHARED accumulator, so that discarded every warning the
        # hook had collected — TDD, Context7, qdrant-find — with no error anywhere.
        # The guard's own comment said "a backslash or control character"; it
        # closed the backslash half and left the control-character half open.
        ACC_PREV=$(accum_oneline "$ACC_PREV")   # BL-233-WPB-ACCPREV-ONELINE
        if ! printf '%s' "$ACC_PREV" | grep -qE '^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$'; then
          ACC_PREV=""
        fi
        ACC_LAST=""
        # Guarded, same as the phase gate: an unparseable record must not read
        # as "nothing stored". Here it stays a WARNING either way, so the
        # consequence is only a misleading nudge — but the two surfaces must
        # answer the same question the same way.
        if [ -f ".claude/process-state.json" ] && accum_json_readable ".claude/process-state.json"; then
          ACC_LAST=$(jq -r '.mcp_accumulation.last_store_at // ""' ".claude/process-state.json" 2>/dev/null || printf '')
          [ "$ACC_LAST" = "null" ] && ACC_LAST=""
        fi

        # Integer date compare, same reasoning as the gate's _cpg_accum_after:
        # `[ a \> b ]` is locale-collated, and same-day counts because gates.*
        # carry a date with no time.
        ACC_SATISFIED=false
        if [ -n "$ACC_LAST" ]; then
          if [ -z "$ACC_PREV" ]; then
            # AN UNREADABLE WINDOW IS NOT AN ABSENT ONE, and this branch used to
            # answer as though it were — under a comment that said in as many
            # words "the gate treats any store as satisfying, so stay quiet".
            # The phase gate NO LONGER does: `# BL-233-WPB-AMBIGUOUS-WINDOW` and
            # `# BL-233-WPB-WINDOW-SHAPE` refuse a gate date that is recorded but
            # will not parse. Left alone, the half that WARNS went silent exactly
            # where the half that BLOCKS started refusing — the failure this
            # file's own comments call worse than no warning at all.
            if [ -n "$ACC_PREV_RAW" ]; then
              :   # BL-233-WPB-WARN-UNREADABLE-WINDOW
            else
              ACC_SATISFIED=true
            fi
          else
            _acc_a="${ACC_LAST:0:10}"; _acc_a="${_acc_a//-/}"
            _acc_b="${ACC_PREV:0:10}"; _acc_b="${_acc_b//-/}"
            # The two unparseable cases resolve in OPPOSITE directions, and each
            # matches the gate, so this warning predicts the gate it is warning
            # about. A corrupt last_store_at is NOT a store (the gate blocks, so
            # warn). A gate date that is ABSENT means the window is the whole
            # history and any store satisfies it (stay quiet); a gate date that
            # is RECORDED BUT UNPARSEABLE means the window cannot be measured,
            # and the gate now BLOCKS on it — so this warns.
            case "$_acc_a" in
              ''|*[!0-9]*) : ;;
              *) case "$_acc_b" in
                   # UNREACHABLE by construction and left as it was: $ACC_PREV
                   # empty is handled by the outer branch above, so $_acc_b can
                   # only be empty there. Making this arm "smart" would be an
                   # arm that cannot fire (`## BL-104:`).
                   ''|*[!0-9]*) ACC_SATISFIED=true ;;
                   *) [ "$_acc_a" -ge "$_acc_b" ] && ACC_SATISFIED=true ;;
                 esac ;;
            esac
          fi
        fi

        if [ "$ACC_SATISFIED" = false ]; then   # BL-233-WPB-COMMIT-WARN
          WARNINGS="${WARNINGS}Nothing has been stored to Qdrant since ${ACC_PREV:-project start}, and this is a source commit. The phase gate BLOCKS on this — a phase with source commits and no successful qdrant-store does not advance. Store what this phase decided before you reach it. "
        fi
      fi
    fi
  fi
fi

if [ -n "$WARNINGS" ]; then
  # Output warnings as additional context (not blocking)
  ESCAPED_WARNINGS=$(echo "$WARNINGS" | sed 's/"/\\"/g')
  cat << HOOKEOF
{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow", "permissionDecisionReason": "TOOL USAGE WARNINGS: $ESCAPED_WARNINGS"}}
HOOKEOF
fi

# If we reach here with no output, the commit is allowed silently
exit 0
