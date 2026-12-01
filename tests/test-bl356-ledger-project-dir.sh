#!/usr/bin/env bash
# tests/test-bl356-ledger-project-dir.sh
#
# `## BL-356:` — the MCP session ledger (.claude/tool-usage.json) is named by the
# SESSION, so every reader and writer resolves it from $CLAUDE_PROJECT_DIR, the
# root the session started in, and not from the hook's working directory.
#
# Per code.claude.com/docs/en/hooks, hook handlers run in the current directory
# and "cwd follows Claude" — into a linked worktree after EnterWorktree, into a
# new directory after a Bash `cd` — while "${CLAUDE_PROJECT_DIR} stays put: it
# still points at the project root where the session started". Five hooks and
# one library reader named the ledger relative to the working directory, so a
# worktree or a subdirectory got a DIFFERENT ledger: none (a false block on
# every Write and Edit), or a stale one a session start elsewhere never reset (a
# pass with no MCP call — `## BL-236:`'s inherited-flag class through the
# working directory), the operator's additional_required dropped, and a stray
# scripts/.claude/tool-usage.json seeded from a subdirectory.
#
# One fixture shape throughout: a scratch git repo ROOT with a tracked .claude/
# and a tracked scripts/ subdirectory, a LINKED worktree at
# ROOT/.claude/worktrees/x (`git worktree add`, as EnterWorktree makes), and the
# ledger at ROOT/.claude/tool-usage.json. Every script is driven with hook-style
# JSON on stdin, HOME pinned to an empty fixture home, CLAUDE_PROJECT_DIR set to
# ROOT, and the working directory in (a) the root, (b) the worktree, (c) the
# subdirectory. Every case asserts the VERDICT or the resulting STATE, and that
# no ledger (or lock, or temp) appears outside ROOT/.claude/ — the worktree and
# the subdirectory are the two places the working directory goes, so those are
# searched. Where a stale worktree ledger is planted on purpose it must come
# back byte-identical: the fix reads around it, never through it.
#
# Fallback (`# BL-356-LEDGER-ROOT-*`): with CLAUDE_PROJECT_DIR unset or empty the
# path is the cwd-relative one it always was — check-phase-gate.sh runs outside a
# hook, and every other suite drives these scripts directly. The E-group pins
# that the unset behaviour is unchanged, for the hooks, for check-phase-gate.sh
# and for accumulation.sh.
#
# Mutation standard (as tests/test-bl233-mcp-outcome-enforcement.sh): every
# mutant is applied to a private copy of scripts/, by LITERAL replacement of the
# one line that carries the marker (perl \Q..\E; the replacement is a VALUE, so
# `&`, `$` and `\1` in it are inert — the escaping class that voided three WP-A
# proofs), with exactly-one-site, exactly-two-lines-changed and `bash -n`
# asserted, and a FRESH fixture per mutant. Each mutant restores the pre-fix
# literal and must flip its case.
#
# Hermetic: temp dirs only, no network, no remote creation, a local bare origin
# only, no `--no-verify`, no `timeout`/`gtimeout`. bash 3.2 compatible.
# Unit lane: this suite never invokes the scaffolder.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GATE="$REPO_ROOT/scripts/session-mcp-gate.sh"
TRACKER="$REPO_ROOT/scripts/track-tool-usage.sh"
SESSION="$REPO_ROOT/scripts/session-test-gate-check.sh"
COMMIT_GATE="$REPO_ROOT/scripts/pre-commit-gate.sh"
REMINDER="$REPO_ROOT/scripts/session-end-qdrant-reminder.sh"
CPG="$REPO_ROOT/scripts/check-phase-gate.sh"
ACCUM="$REPO_ROOT/scripts/lib/accumulation.sh"

PASSED=0
FAILED=0
pass()  { echo "  [PASS] $1"; PASSED=$((PASSED + 1)); }
fail_() { echo "  [FAIL] $1 — $2"; FAILED=$((FAILED + 1)); }

TOPTMP="$(mktemp -d)"
trap 'chmod -R u+rwX "$TOPTMP" 2>/dev/null; rm -rf "$TOPTMP"' EXIT INT TERM
newtmp() { mktemp -d "$TOPTMP/fixXXXXXX"; }

_num() { case "$1" in ''|null|*[!0-9]*) printf '0\n' ;; *) printf '%s\n' "$1" ;; esac }
_mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null || printf '?\n'; }
_strip_ansi() { sed 's/'$'\033''\[[0-9;]*m//g'; }

for _f in "$GATE" "$TRACKER" "$SESSION" "$COMMIT_GATE" "$REMINDER" "$CPG" "$ACCUM"; do
  if [ ! -f "$_f" ]; then
    echo "  [FAIL] setup — $_f not found"
    echo ""
    echo "Results: 0 passed, 1 failed"
    exit 1
  fi
done
if ! command -v jq >/dev/null 2>&1; then
  echo "  [SKIP] jq is not installed — this suite asserts on JSON ledger state."
  echo ""
  echo "Results: 0 passed, 0 failed"
  exit 0
fi
if ! command -v perl >/dev/null 2>&1; then
  echo "  [SKIP] perl is not installed — the mutation harness needs it."
  echo ""
  echo "Results: 0 passed, 0 failed"
  exit 0
fi

# ── Fixture builders ────────────────────────────────────────────────────────

# mk_root DIR — a project repo on `main` with an identity, the host's global
# excludes pinned out (## BL-234: class), the ledger and its lock/temp names
# gitignored, a TRACKED .claude/settings.json (so the worktree has a .claude/
# directory, as a real one does) and a TRACKED scripts/ subdirectory (the place
# a `cd` goes). DIR/home is the pinned HOME.
mk_root() {
  local d="$1"
  mkdir -p "$d/.claude" "$d/scripts" "$d/home" || return 1
  (
    cd "$d" || exit 1
    unset GITHUB_BASE_REF
    git init -q -b main . >/dev/null 2>&1 || { git init -q . >/dev/null 2>&1; git checkout -q -b main >/dev/null 2>&1; }
    git config user.email "t@e.x"
    git config user.name "Test Owner"
    : > "$d/.git/fixture-excludes"
    git config core.excludesFile "$d/.git/fixture-excludes"
    printf '%s\n' '.claude/tool-usage.json' '.claude/tool-usage.json.lw.*' \
      '.claude/tool-usage.json.lock' '.claude/tool-usage.json.lock.break' \
      '.claude/settings.local.json' '.claude/worktrees/' > .gitignore
    echo '{}' > .claude/settings.json
    echo 'echo placeholder' > scripts/placeholder.sh
    git add .gitignore .claude/settings.json scripts/placeholder.sh >/dev/null 2>&1
    git commit -qm "chore: fixture" >/dev/null 2>&1
  ) || return 1
  return 0
}

# add_wt DIR — a LINKED worktree at DIR/.claude/worktrees/x on a new branch, from
# HEAD, as EnterWorktree makes one. Receipt: the tracked .claude/ is checked out
# there (a clone's exit code is not proof it checked anything out, ## BL-234:).
add_wt() {
  ( cd "$1" && unset GITHUB_BASE_REF && git worktree add -b wt .claude/worktrees/x >/dev/null 2>&1 ) || return 1
  [ -f "$1/.claude/worktrees/x/.claude/settings.json" ] || return 1
  return 0
}

# gate_files DIR PHASE — phase-state with every prior gate recorded, a matching
# APPROVAL_LOG and a process-state with phase2_init verified, all COMMITTED so
# the worktree carries them (they are per-checkout files and both gates read
# them from the working directory; that is the entry's Open question and is not
# under test here).
gate_files() {
  local d="$1" phase="$2"
  cat > "$d/.claude/phase-state.json" <<J
{"project":"fix","framework_version":"1.0","current_phase":$phase,"track":"light",
 "deployment":"personal","poc_mode":null,"compliance_ready":false,
 "review_gate_enforced":false,
 "gates":{"phase_0_to_1":"2026-01-01","phase_1_to_2":"2026-02-01",
          "phase_2_to_3":"2026-03-01","phase_3_to_4":null}}
J
  cat > "$d/APPROVAL_LOG.md" <<'M'
# Approval Log

## Phase Gate: Phase 0 -> Phase 1
| Field | Value |
|---|---|
| Approver | Test Owner |
| Date | 2026-01-01 |

## Phase Gate: Phase 1 -> Phase 2
| Field | Value |
|---|---|
| Approver | Test Owner |
| Date | 2026-02-01 |

## Phase Gate: Phase 2 -> Phase 3
| Field | Value |
|---|---|
| Approver | Test Owner |
| Date | 2026-03-01 |
M
  cat > "$d/.claude/process-state.json" <<'J'
{"build_loop":{"feature":null,"step":0,"steps_completed":[],"started_at":null},
 "phase2_init":{"steps_completed":[],"verified":true}}
J
  ( cd "$d" && unset GITHUB_BASE_REF \
    && git add .claude/phase-state.json APPROVAL_LOG.md .claude/process-state.json >/dev/null 2>&1 \
    && git commit -qm "chore: gate files" >/dev/null 2>&1 ) || return 1
  return 0
}

# source_commit DIR — a commit touching a SOURCE path (the phase gate's window).
source_commit() {
  ( cd "$1" || exit 1
    unset GITHUB_BASE_REF
    mkdir -p src
    echo "print(1)" > src/main.py
    git add src/main.py >/dev/null 2>&1
    git commit -qm "feat: source" >/dev/null 2>&1 ) || return 1
  return 0
}

# add_origin DIR — a HERMETIC origin: a LOCAL bare repo with its branch NAMED
# (`# BL-234-FIXTURE-BARE-HEAD`), never a live remote. The bare sits beside its
# own fixture: every fixture here is `<tmp>/r`, so a bare named from the
# basename would be SHARED and the second fixture's push a non-fast-forward.
add_origin() {
  local d="$1"
  local bare="$d.origin.git"
  git init -q --bare -b main "$bare" >/dev/null 2>&1 || {
    git init -q --bare "$bare" >/dev/null 2>&1
    git --git-dir="$bare" symbolic-ref HEAD refs/heads/main >/dev/null 2>&1
  }
  ( cd "$d" || exit 1
    unset GITHUB_BASE_REF
    git remote add origin "$bare" >/dev/null 2>&1
    git push -q origin main >/dev/null 2>&1 ) || return 1
  return 0
}

# ── Ledgers ─────────────────────────────────────────────────────────────────
# Every ledger is checked as JSON on the way in; a breach is recorded to a file
# Z1 asserts is empty, because an invalid ledger makes the gate take its
# fail-closed arm for a reason that has nothing to do with the line under test.
BAD_JSON="$TOPTMP/bad-json"
: > "$BAD_JSON"
put_ledger() {   # DIR JSON — writes DIR/.claude/tool-usage.json
  mkdir -p "$1/.claude" || return 1
  printf '%s\n' "$2" | jq -e . >/dev/null 2>&1 || printf '%s\n' "$2" >> "$BAD_JSON"
  printf '%s\n' "$2" > "$1/.claude/tool-usage.json"
}
# Both servers required and both OUTCOMES recorded: the gate allows on this.
ledger_satisfied() {   # SESSION_ID
  printf '{"session_id":"%s","calls":[{"tool":"mcp__qdrant__qdrant-find","outcome":"success"},{"tool":"mcp__context7__query-docs","outcome":"success"}],"commits_since_last_context7":0,"qdrant_find_called":true,"qdrant_find_succeeded":true,"context7_called":true,"context7_query_docs_succeeded":true,"mcp_gate_satisfied":true,"mcp_requirements":{"qdrant_required":true,"context7_required":true,"additional_required":[]}}' "$1"
}
# The shape a SessionStart `startup` writes: requirements on, no outcome keys.
ledger_unsatisfied() {
  printf '{"session_id":"fresh","calls":[],"commits_since_last_context7":0,"qdrant_find_called":false,"qdrant_store_called":false,"context7_called":false,"mcp_gate_satisfied":false,"mcp_requirements":{"qdrant_required":true,"context7_required":true,"additional_required":[]}}'
}
# The live instance the entry removed (item 4): seeded by the tracker inside a
# worktree — session_id null, NO mcp_requirements (every requirement therefore
# defaults to required), both outcomes true. The gate allows on this, which is
# the fail-open.
ledger_stale_worktree() {
  printf '{"session_id":null,"calls":[{"tool":"mcp__qdrant__qdrant-find","outcome":"success"},{"tool":"mcp__context7__query-docs","outcome":"success"}],"commits_since_last_context7":0,"qdrant_find_called":true,"qdrant_find_succeeded":true,"context7_called":true,"context7_query_docs_succeeded":true,"mcp_gate_satisfied":true}'
}
# The operator's list (item 5): the two known servers OFF, one extra pattern,
# nothing matching called yet.
ledger_additional() {
  printf '{"session_id":"s","calls":[],"commits_since_last_context7":0,"mcp_gate_satisfied":false,"mcp_requirements":{"qdrant_required":false,"context7_required":false,"additional_required":["mcp__sentry__"]}}'
}

# ── Envelopes (real wire shapes; see test-bl233-mcp-outcome-enforcement.sh) ──
EV_WRITE='{"session_id":"s1","transcript_path":"/tmp/t.jsonl","cwd":"/tmp","permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Write","tool_input":{"file_path":"note.txt","content":"x"}}'
EV_STOP='{"session_id":"s1","transcript_path":"/tmp/t.jsonl","cwd":"/tmp","hook_event_name":"Stop","last_assistant_message":"done","stop_hook_active":false}'
ev_success() {   # TOOL — PostToolUse: tool_response present, no error key
  printf '{"session_id":"s1","transcript_path":"/tmp/t.jsonl","cwd":"/tmp","permission_mode":"default","hook_event_name":"PostToolUse","tool_name":"%s","tool_input":{"query":"q"},"tool_response":[{"type":"text","text":"ok"}]}' "$1"
}
ev_session() {   # SOURCE
  printf '{"session_id":"s1","transcript_path":"/tmp/t.jsonl","cwd":"/tmp","hook_event_name":"SessionStart","source":"%s"}' "$1"
}
EV_COMMIT='{"session_id":"s1","transcript_path":"/tmp/t.jsonl","cwd":"/tmp","permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git commit -m \"chore: x\""}}'

# ── Runner ──────────────────────────────────────────────────────────────────
# run_in DIR SCRIPT STDIN_JSON [ENV...] [-- ARGS...] — run SCRIPT with the
# working directory DIR, stdin from a file, the environment words passed to
# env(1) — `HOME=…`, `CLAUDE_PROJECT_DIR=…`, or `-u CLAUDE_PROJECT_DIR` to run
# with it UNSET whatever the caller's shell carries — and everything after `--`
# passed to the script. Sets RC and OUT (a file). Called directly, never inside
# $( … ): a subshell would lose the globals. `-u NAME` goes BEFORE any
# `NAME=VALUE`: env stops reading options at the first assignment and would run
# `-u` as the command (rc 127, no output — which this suite's tally reader
# would count as 0 issues, on both sides of a comparison).
RC=0; OUT=""
run_in() {
  local d="$1" script="$2" input="$3"; shift 3
  local infile envw
  envw=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envw[${#envw[@]}]="$1"; shift; done
  [ "${1:-}" = "--" ] && shift
  RC=0
  OUT="$TOPTMP/out-$$-$RANDOM"
  infile="$TOPTMP/in-$$-$RANDOM"
  printf '%s\n' "$input" > "$infile"
  ( cd "$d" && /usr/bin/env ${envw[@]+"${envw[@]}"} bash "$script" "$@" < "$infile" ) > "$OUT" 2>&1 || RC=$?
  rm -f "$infile"
  return 0
}
# decision_of FILE — "deny", "allow" (the ABSENCE of an envelope) or "malformed".
decision_of() {
  local f="$1" d
  if [ ! -s "$f" ]; then printf 'allow\n'; return 0; fi
  d=$(jq -r '.hookSpecificOutput.permissionDecision // "malformed"' "$f" 2>/dev/null)
  case "$d" in deny|allow) printf '%s\n' "$d" ;; *) printf 'malformed\n' ;; esac
}
reason_of() { jq -r '.hookSpecificOutput.permissionDecisionReason // ""' "$1" 2>/dev/null; }
# jqr DIR FILTER — read DIR's ledger.
jqr() { jq -r "$2" "$1/.claude/tool-usage.json" 2>/dev/null; }
# issues_of FILE — check-phase-gate.sh's tally line.
issues_of() { _num "$(_strip_ansi < "$1" | sed -n 's/^\([0-9][0-9]*\) inconsistency(ies) found.*/\1/p' | tail -1)"; }

# strays ROOT — every tool-usage.json* (ledger, lock, temp) under the worktree or
# the subdirectory: the two places the working directory goes. A planted stale
# ledger is excluded by its exact path where a case plants one.
strays() { find "$1/.claude/worktrees" "$1/scripts" -name 'tool-usage.json*' 2>/dev/null; }
n_strays() { _num "$(strays "$1" | wc -l | tr -d ' ')"; }
n_strays_except() {   # ROOT PLANTED_PATH
  _num "$(strays "$1" | grep -vxF -- "$2" | wc -l | tr -d ' ')"
}

echo "=== A — session-mcp-gate.sh reads the SESSION's ledger ==="

# A1 — item 1, the false block. The root ledger is satisfied; the worktree has
# none. The check run from the worktree used to deny with "ledger … ABSENT".
A1="$(newtmp)/r"
if ! mk_root "$A1" || ! add_wt "$A1"; then
  fail_ "A1" "fixture setup failed"
else
  put_ledger "$A1" "$(ledger_satisfied s-a1)"
  run_in "$A1/.claude/worktrees/x" "$GATE" "$EV_WRITE" HOME="$A1/home" CLAUDE_PROJECT_DIR="$A1"
  a1_dec=$(decision_of "$OUT"); a1_strays=$(n_strays "$A1"); a1_flag=$(jqr "$A1" '.mcp_gate_satisfied')
  if [ "$a1_dec" = "allow" ] && [ "$a1_strays" -eq 0 ] && [ "$a1_flag" = "true" ]; then
    pass "A1: from the worktree, a satisfied ROOT ledger ALLOWS — and the record (mcp_gate_satisfied) is written back to the root ledger, nothing to the worktree"
  else
    fail_ "A1" "decision=$a1_dec (want allow) strays=$a1_strays (want 0) root_flag=$a1_flag (want true) rc=$RC out=$(head -c 300 "$OUT")"
  fi
fi

# A2 — item 3, the fail-open. A new session started in the main checkout reset
# the root ledger; the worktree keeps a stale satisfied one. From the worktree
# the check must read the ROOT ledger and deny — and leave the stale file alone.
A2="$(newtmp)/r"
if ! mk_root "$A2" || ! add_wt "$A2"; then
  fail_ "A2" "fixture setup failed"
else
  A2WT="$A2/.claude/worktrees/x"
  put_ledger "$A2" "$(ledger_unsatisfied)"
  put_ledger "$A2WT" "$(ledger_stale_worktree)"
  cp "$A2WT/.claude/tool-usage.json" "$A2/stale.before"
  run_in "$A2WT" "$GATE" "$EV_WRITE" HOME="$A2/home" CLAUDE_PROJECT_DIR="$A2"
  a2_dec=$(decision_of "$OUT"); a2_reason=$(reason_of "$OUT")
  a2_same=0; cmp -s "$A2/stale.before" "$A2WT/.claude/tool-usage.json" && a2_same=1
  a2_strays=$(n_strays_except "$A2" "$A2WT/.claude/tool-usage.json")
  if [ "$a2_dec" = "deny" ] && printf '%s' "$a2_reason" | grep -q 'qdrant-find has not returned successfully' \
     && ! printf '%s' "$a2_reason" | grep -q 'ABSENT' && [ "$a2_same" -eq 1 ] && [ "$a2_strays" -eq 0 ]; then
    pass "A2: a stale SATISFIED worktree ledger no longer passes the check — from the worktree it reads the root ledger (unsatisfied) and DENIES on the requirement, the stale file untouched"
  else
    fail_ "A2" "decision=$a2_dec (want deny) stale_untouched=$a2_same (want 1) strays=$a2_strays (want 0) reason=$(printf '%s' "$a2_reason" | head -c 200)"
  fi
fi

# A3 — item 7, a subdirectory. From ROOT/scripts the check used to report the
# ledger ABSENT (there is no scripts/.claude/). It must read the root ledger and
# deny on the REQUIREMENT, and create nothing under scripts/.
A3="$(newtmp)/r"
if ! mk_root "$A3"; then
  fail_ "A3" "fixture setup failed"
else
  put_ledger "$A3" "$(ledger_unsatisfied)"
  run_in "$A3/scripts" "$GATE" "$EV_WRITE" HOME="$A3/home" CLAUDE_PROJECT_DIR="$A3"
  a3_dec=$(decision_of "$OUT"); a3_reason=$(reason_of "$OUT")
  if [ "$a3_dec" = "deny" ] && printf '%s' "$a3_reason" | grep -q 'has not returned successfully' \
     && ! printf '%s' "$a3_reason" | grep -q 'ABSENT' && [ ! -e "$A3/scripts/.claude" ]; then
    pass "A3: from a subdirectory the check denies on the requirement it read from the ROOT ledger, not on an absent scripts/.claude/tool-usage.json — and creates no scripts/.claude/"
  else
    fail_ "A3" "decision=$a3_dec (want deny) scripts/.claude exists=$([ -e "$A3/scripts/.claude" ] && echo yes || echo no) reason=$(printf '%s' "$a3_reason" | head -c 200)"
  fi
fi

# A4 — item 5, the operator's list. The root ledger requires mcp__sentry__; the
# worktree carries a stale ledger with no list. From the worktree the check must
# deny naming the pattern (A4a); a matching call recorded by the TRACKER from
# the worktree lands in the ROOT ledger and the check then allows (A4b).
A4="$(newtmp)/r"
if ! mk_root "$A4" || ! add_wt "$A4"; then
  fail_ "A4a" "fixture setup failed"; fail_ "A4b" "fixture setup failed"
else
  A4WT="$A4/.claude/worktrees/x"
  put_ledger "$A4" "$(ledger_additional)"
  put_ledger "$A4WT" "$(ledger_stale_worktree)"
  cp "$A4WT/.claude/tool-usage.json" "$A4/stale.before"
  run_in "$A4WT" "$GATE" "$EV_WRITE" HOME="$A4/home" CLAUDE_PROJECT_DIR="$A4"
  a4a_dec=$(decision_of "$OUT"); a4a_reason=$(reason_of "$OUT")
  if [ "$a4a_dec" = "deny" ] && printf '%s' "$a4a_reason" | grep -q 'mcp__sentry__'; then
    pass "A4a: the root ledger's additional_required is honoured from the worktree — the check denies naming mcp__sentry__ instead of allowing on the stale worktree ledger"
  else
    fail_ "A4a" "decision=$a4a_dec (want deny) reason=$(printf '%s' "$a4a_reason" | head -c 200)"
  fi
  run_in "$A4WT" "$TRACKER" "$(ev_success mcp__sentry__list_issues)" HOME="$A4/home" CLAUDE_PROJECT_DIR="$A4" -- --event PostToolUse
  a4_rows=$(_num "$(jqr "$A4" '[.calls[]? | select(.tool == "mcp__sentry__list_issues" and .outcome == "success")] | length')")
  run_in "$A4WT" "$GATE" "$EV_WRITE" HOME="$A4/home" CLAUDE_PROJECT_DIR="$A4"
  a4b_dec=$(decision_of "$OUT")
  a4_same=0; cmp -s "$A4/stale.before" "$A4WT/.claude/tool-usage.json" && a4_same=1
  a4_strays=$(n_strays_except "$A4" "$A4WT/.claude/tool-usage.json")
  if [ "$a4_rows" -eq 1 ] && [ "$a4b_dec" = "allow" ] && [ "$a4_same" -eq 1 ] && [ "$a4_strays" -eq 0 ]; then
    pass "A4b: the tracker run from the worktree records the matching call in the ROOT ledger (rows=$a4_rows), the check then allows, and the stale worktree ledger is untouched"
  else
    fail_ "A4b" "root_rows=$a4_rows (want 1) decision=$a4b_dec (want allow) stale_untouched=$a4_same (want 1) strays=$a4_strays (want 0)"
  fi
fi

echo ""
echo "=== B — track-tool-usage.sh writes the SESSION's ledger ==="

# B1 — from the worktree, a success lands in the ROOT ledger and no worktree
# ledger appears (the tracker used to SEED one there: item 2).
B1="$(newtmp)/r"
if ! mk_root "$B1" || ! add_wt "$B1"; then
  fail_ "B1" "fixture setup failed"
else
  put_ledger "$B1" "$(ledger_unsatisfied)"
  run_in "$B1/.claude/worktrees/x" "$TRACKER" "$(ev_success mcp__qdrant__qdrant-find)" HOME="$B1/home" CLAUDE_PROJECT_DIR="$B1" -- --event PostToolUse
  b1_ok=$(jqr "$B1" '.qdrant_find_succeeded'); b1_n=$(_num "$(jqr "$B1" '.calls | length')"); b1_strays=$(n_strays "$B1")
  if [ "$b1_ok" = "true" ] && [ "$b1_n" -eq 1 ] && [ "$b1_strays" -eq 0 ]; then
    pass "B1: a successful call fired from the worktree is recorded in the ROOT ledger (qdrant_find_succeeded=true, 1 row) and seeds nothing in the worktree"
  else
    fail_ "B1" "root qdrant_find_succeeded=$b1_ok (want true) rows=$b1_n (want 1) strays=$b1_strays (want 0) rc=$RC out=$(head -c 200 "$OUT")"
  fi
fi

# B2 — item 7: from ROOT/scripts with NO ledger anywhere, the recovery seed must
# land at ROOT/.claude/tool-usage.json and create no scripts/.claude/ at all —
# the `mkdir` beside the seed used to make the stray directory even before the
# seed was written (`# BL-356-LEDGER-DIR-TRACKER`).
B2="$(newtmp)/r"
if ! mk_root "$B2"; then
  fail_ "B2" "fixture setup failed"
else
  run_in "$B2/scripts" "$TRACKER" "$(ev_success mcp__context7__query-docs)" HOME="$B2/home" CLAUDE_PROJECT_DIR="$B2" -- --event PostToolUse
  b2_ok=$(jqr "$B2" '.context7_query_docs_succeeded')
  if [ -f "$B2/.claude/tool-usage.json" ] && [ "$b2_ok" = "true" ] && [ ! -e "$B2/scripts/.claude" ]; then
    pass "B2: from a subdirectory with no ledger, the tracker seeds the ROOT ledger (context7_query_docs_succeeded=true) and creates no scripts/.claude/"
  else
    fail_ "B2" "root ledger exists=$([ -f "$B2/.claude/tool-usage.json" ] && echo yes || echo no) flag=$b2_ok (want true) scripts/.claude exists=$([ -e "$B2/scripts/.claude" ] && echo yes || echo no) rc=$RC out=$(head -c 200 "$OUT")"
  fi
fi

echo ""
echo "=== C — session-test-gate-check.sh resets and merges the SESSION's ledger ==="

# C1 — a `startup` with the working directory in the worktree rewrites the ROOT
# ledger (new session_id, calls emptied, outcome keys gone) and writes nothing
# in the worktree.
C1="$(newtmp)/r"
if ! mk_root "$C1" || ! add_wt "$C1"; then
  fail_ "C1" "fixture setup failed"
else
  put_ledger "$C1" "$(ledger_satisfied old)"
  run_in "$C1/.claude/worktrees/x" "$SESSION" "$(ev_session startup)" HOME="$C1/home" CLAUDE_PROJECT_DIR="$C1"
  c1_sid=$(jqr "$C1" '.session_id'); c1_n=$(_num "$(jqr "$C1" '.calls | length')")
  c1_has=$(jqr "$C1" 'has("qdrant_find_succeeded")'); c1_strays=$(n_strays "$C1")
  if [ -n "$c1_sid" ] && [ "$c1_sid" != "old" ] && [ "$c1_sid" != "null" ] && [ "$c1_n" -eq 0 ] \
     && [ "$c1_has" = "false" ] && [ "$c1_strays" -eq 0 ]; then
    pass "C1: a startup from the worktree resets the ROOT ledger (session_id refreshed, calls emptied, outcome keys gone) and writes no worktree ledger"
  else
    fail_ "C1" "root session_id=$c1_sid (want new) rows=$c1_n (want 0) has_outcome_key=$c1_has (want false) strays=$c1_strays (want 0) rc=$RC out=$(head -c 300 "$OUT")"
  fi
fi

# C2 — a `resume` from ROOT/scripts merges the ROOT ledger (calls kept,
# session_id refreshed) and makes no scripts/.claude/ — the `mkdir -p .claude`
# before the write used to (`# BL-356-LEDGER-DIR-SESSION`).
C2="$(newtmp)/r"
if ! mk_root "$C2"; then
  fail_ "C2" "fixture setup failed"
else
  put_ledger "$C2" "$(ledger_satisfied old)"
  run_in "$C2/scripts" "$SESSION" "$(ev_session resume)" HOME="$C2/home" CLAUDE_PROJECT_DIR="$C2"
  c2_sid=$(jqr "$C2" '.session_id'); c2_n=$(_num "$(jqr "$C2" '.calls | length')")
  if [ -n "$c2_sid" ] && [ "$c2_sid" != "old" ] && [ "$c2_sid" != "null" ] && [ "$c2_n" -eq 2 ] && [ ! -e "$C2/scripts/.claude" ]; then
    pass "C2: a resume from a subdirectory merges the ROOT ledger (2 rows kept, session_id refreshed) and creates no scripts/.claude/"
  else
    fail_ "C2" "root session_id=$c2_sid (want new) rows=$c2_n (want 2) scripts/.claude exists=$([ -e "$C2/scripts/.claude" ] && echo yes || echo no) rc=$RC out=$(head -c 300 "$OUT")"
  fi
fi

# C3 — without the ledger writer a startup REMOVES the ledger (`# BL-314-NOLIB-RESET`,
# so inherited flags cannot pass the first Write). From the worktree that must
# be the ROOT ledger, not the worktree's: a copy of the hook with no lib/ beside
# it, run from a worktree that holds a stale ledger.
nolib_copy() {   # DEST_DIR — copies the SessionStart hook alone; echoes its path
  mkdir -p "$1" && cp -p "$SESSION" "$1/session-test-gate-check.sh" && printf '%s\n' "$1/session-test-gate-check.sh"
}
C3="$(newtmp)/r"
if ! mk_root "$C3" || ! add_wt "$C3"; then
  fail_ "C3" "fixture setup failed"
else
  C3WT="$C3/.claude/worktrees/x"
  C3HOOK=$(nolib_copy "$C3/nolib")
  put_ledger "$C3" "$(ledger_satisfied old)"
  put_ledger "$C3WT" "$(ledger_stale_worktree)"
  cp "$C3WT/.claude/tool-usage.json" "$C3/stale.before"
  run_in "$C3WT" "$C3HOOK" "$(ev_session startup)" HOME="$C3/home" CLAUDE_PROJECT_DIR="$C3"
  c3_same=0; cmp -s "$C3/stale.before" "$C3WT/.claude/tool-usage.json" && c3_same=1
  if [ ! -e "$C3/.claude/tool-usage.json" ] && [ "$c3_same" -eq 1 ]; then
    pass "C3: with no ledger writer, a startup from the worktree removes the ROOT ledger (the one the session reads) and leaves the worktree's stale file untouched"
  else
    fail_ "C3" "root ledger exists=$([ -e "$C3/.claude/tool-usage.json" ] && echo yes || echo no) (want no) worktree stale untouched=$c3_same (want 1) rc=$RC out=$(head -c 300 "$OUT")"
  fi
fi

echo ""
echo "=== D — pre-commit-gate.sh reads the SESSION's ledger at commit time ==="

# mk_commit_fixture DIR — a phase-2 project with a hermetic origin, a worktree
# whose index holds a source file and its test (the TDD arm fires first
# otherwise), a ROOT ledger that says Context7 has been skipped for 7 commits
# and declares Qdrant required, and a STALE worktree ledger that says neither.
# The two ledgers disagree on exactly what the two arms print.
mk_commit_fixture() {
  local d="$1"
  mk_root "$d" && gate_files "$d" 2 && add_origin "$d" && add_wt "$d" || return 1
  put_ledger "$d" '{"session_id":"s","calls":[],"commits_since_last_context7":7,"qdrant_find_called":true,"qdrant_find_succeeded":true,"context7_called":false,"mcp_gate_satisfied":false,"mcp_requirements":{"qdrant_required":true,"context7_required":false,"additional_required":[]}}'
  put_ledger "$d/.claude/worktrees/x" '{"session_id":"stale","calls":[],"commits_since_last_context7":0,"qdrant_find_called":true,"qdrant_find_succeeded":true,"mcp_gate_satisfied":true,"mcp_requirements":{"qdrant_required":false,"context7_required":false,"additional_required":[]}}'
  ( cd "$d/.claude/worktrees/x" || exit 1
    unset GITHUB_BASE_REF
    mkdir -p src tests
    echo "print(1)" > src/main.py
    echo "def test_main(): pass" > tests/test_main.py
    git add src/main.py tests/test_main.py >/dev/null 2>&1 ) || return 1
  return 0
}
D1="$(newtmp)/r"
if ! mk_commit_fixture "$D1"; then
  fail_ "D1" "fixture setup failed"; fail_ "D2" "fixture setup failed"
else
  run_in "$D1/.claude/worktrees/x" "$COMMIT_GATE" "$EV_COMMIT" HOME="$D1/home" SKIP_LINT=1 CLAUDE_PROJECT_DIR="$D1"
  d1_out=$(_strip_ansi < "$OUT")
  if printf '%s' "$d1_out" | grep -q '"permissionDecision": *"allow"' && printf '%s' "$d1_out" | grep -q 'in the last 7 commits'; then
    pass "D1: a commit from the worktree is ALLOWED with the Context7 warning counted from the ROOT ledger (7 commits) — the stale worktree ledger said 0"
  else
    fail_ "D1" "rc=$RC output: $(printf '%s' "$d1_out" | head -c 400)"
  fi
  # D2 — the SIXTH reader: accumulation.sh's accum_requirement_state, called by
  # this hook. Only the ROOT ledger declares Qdrant required, so the commit-time
  # accumulation warning fires only if the lib resolved the ledger from
  # CLAUDE_PROJECT_DIR.
  if printf '%s' "$d1_out" | grep -q 'Nothing has been stored to Qdrant'; then
    pass "D2: the commit-time accumulation warning fires on the Qdrant requirement declared ONLY in the ROOT ledger — accumulation.sh resolves the ledger from CLAUDE_PROJECT_DIR under the hook"
  else
    fail_ "D2" "no accumulation warning from the root ledger's declaration: $(printf '%s' "$d1_out" | head -c 400)"
  fi
fi

echo ""
echo "=== E — check-phase-gate.sh / accumulation.sh: the fallback is today's behaviour, the hook path is the root ==="

# mk_gate_fixture DIR — a phase-3 project with a source commit and a worktree.
mk_gate_fixture() { mk_root "$1" && gate_files "$1" 3 && source_commit "$1" && add_wt "$1"; }

# E0/E1 — CLAUDE_PROJECT_DIR UNSET (the phase gate's normal life, outside a
# hook): a ledger in the WORKING DIRECTORY declaring Qdrant required adds one
# issue, exactly as before (tests/test-bl233-wpb-accumulation.sh A3).
E0="$(newtmp)/r"; E1="$(newtmp)/r"
if ! mk_gate_fixture "$E0" || ! mk_gate_fixture "$E1"; then
  fail_ "E1" "fixture setup failed"
else
  run_in "$E0" "$CPG" "" -u CLAUDE_PROJECT_DIR HOME="$E0/home" -- --gate phase_2_to_3; e0_issues=$(issues_of "$OUT")
  put_ledger "$E1" '{"session_id":"s","calls":[],"mcp_requirements":{"qdrant_required":true,"context7_required":false,"additional_required":[]}}'
  run_in "$E1" "$CPG" "" -u CLAUDE_PROJECT_DIR HOME="$E1/home" -- --gate phase_2_to_3; e1_issues=$(issues_of "$OUT")
  if [ "$e1_issues" -eq $((e0_issues + 1)) ]; then
    pass "E1: fallback — with CLAUDE_PROJECT_DIR unset the phase gate reads the working directory's ledger, as it always did (issues $e0_issues -> $e1_issues)"
  else
    fail_ "E1" "control=$e0_issues with-ledger=$e1_issues (want control+1)"
  fi
fi

# E2 — from the WORKTREE. Unset, the worktree has no ledger and the requirement
# is not seen (E2c, the control). Set to ROOT, the root ledger's requirement IS
# seen and adds one issue (E2).
E2C="$(newtmp)/r"; E2="$(newtmp)/r"
if ! mk_gate_fixture "$E2C" || ! mk_gate_fixture "$E2"; then
  fail_ "E2" "fixture setup failed"
else
  put_ledger "$E2C" '{"session_id":"s","calls":[],"mcp_requirements":{"qdrant_required":true,"context7_required":false,"additional_required":[]}}'
  run_in "$E2C/.claude/worktrees/x" "$CPG" "" -u CLAUDE_PROJECT_DIR HOME="$E2C/home" -- --gate phase_2_to_3; e2c_issues=$(issues_of "$OUT")
  put_ledger "$E2" '{"session_id":"s","calls":[],"mcp_requirements":{"qdrant_required":true,"context7_required":false,"additional_required":[]}}'
  run_in "$E2/.claude/worktrees/x" "$CPG" "" HOME="$E2/home" CLAUDE_PROJECT_DIR="$E2" -- --gate phase_2_to_3; e2_issues=$(issues_of "$OUT")
  e2_strays=$(n_strays "$E2")
  if [ "$e2_issues" -eq $((e2c_issues + 1)) ] && [ "$e2_strays" -eq 0 ]; then
    pass "E2: from the worktree with CLAUDE_PROJECT_DIR=ROOT, accum_requirement_state sees the ROOT ledger's Qdrant requirement (issues $e2c_issues -> $e2_issues); unset, it does not"
  else
    fail_ "E2" "worktree-unset=$e2c_issues worktree-set=$e2_issues (want unset+1) strays=$e2_strays (want 0)"
  fi
fi

# E3 — _cpg_check_accumulation's OWN parse check of the ledger
# (`# BL-233-WPB-LEDGER-SKIPPED`): a corrupt ROOT ledger is named from the
# worktree when CLAUDE_PROJECT_DIR is set, and not when it is unset (there is
# no ledger in the worktree to name).
E3="$(newtmp)/r"; E3C="$(newtmp)/r"
if ! mk_gate_fixture "$E3" || ! mk_gate_fixture "$E3C"; then
  fail_ "E3" "fixture setup failed"
else
  printf '%s' '{' > "$E3/.claude/tool-usage.json"
  run_in "$E3/.claude/worktrees/x" "$CPG" "" HOME="$E3/home" CLAUDE_PROJECT_DIR="$E3" -- --gate phase_2_to_3
  e3_named=0; _strip_ansi < "$OUT" | grep -q 'tool-usage.json does not parse and was skipped' && e3_named=1
  printf '%s' '{' > "$E3C/.claude/tool-usage.json"
  run_in "$E3C/.claude/worktrees/x" "$CPG" "" -u CLAUDE_PROJECT_DIR HOME="$E3C/home" -- --gate phase_2_to_3
  e3c_named=0; _strip_ansi < "$OUT" | grep -q 'tool-usage.json does not parse and was skipped' && e3c_named=1
  if [ "$e3_named" -eq 1 ] && [ "$e3c_named" -eq 0 ]; then
    pass "E3: the phase gate's parse check names a corrupt ROOT ledger from the worktree when CLAUDE_PROJECT_DIR is set, and reads the working directory when it is unset"
  else
    fail_ "E3" "set:named=$e3_named (want 1) unset:named=$e3c_named (want 0)"
  fi
fi

echo ""
echo "=== F — session-end-qdrant-reminder.sh summarises the SESSION's ledger ==="

# The reminder exits before its summary unless the session's USER settings
# declare Qdrant (`# BL-311-REMINDER-CONFIG`), so the fixture's pinned HOME
# declares it — the same shape tests/test-bl233-wpb-accumulation.sh G1 uses.
qdrant_in_home() {   # ROOT
  mkdir -p "$1/home/.claude" && printf '%s\n' '{"mcpServers":{"qdrant":{"command":"uvx","args":["mcp-server-qdrant"]}}}' > "$1/home/.claude/settings.json"
}
LEDGER_F='{"session_id":"s","commits_since_last_context7":0,"calls":[{"tool":"mcp__context7__query-docs","event":"PostToolUse","outcome":"success"},{"tool":"mcp__context7__query-docs","event":"PostToolUse","outcome":"success"},{"tool":"mcp__qdrant__qdrant-find","event":"PostToolUse","outcome":"success"},{"tool":"mcp__qdrant__qdrant-store","event":"PostToolUseFailure","outcome":"failure"}],"qdrant_find_called":true,"qdrant_find_succeeded":true,"context7_called":true,"context7_query_docs_succeeded":true}'
LEDGER_F_STALE='{"session_id":"stale","commits_since_last_context7":0,"calls":[],"qdrant_find_called":false,"context7_called":false}'
F1="$(newtmp)/r"
if ! mk_root "$F1" || ! add_wt "$F1"; then
  fail_ "F1" "fixture setup failed"
else
  qdrant_in_home "$F1"
  put_ledger "$F1" "$LEDGER_F"
  put_ledger "$F1/.claude/worktrees/x" "$LEDGER_F_STALE"
  run_in "$F1/.claude/worktrees/x" "$REMINDER" "$EV_STOP" HOME="$F1/home" CLAUDE_PROJECT_DIR="$F1"
  if _strip_ansi < "$OUT" | grep -q 'Context7: 2 calls | Qdrant-find: 1 calls | Qdrant-store: 0 calls'; then
    pass "F1: the Stop-hook summary from the worktree counts the ROOT ledger's outcomes (2/1/0), not the stale worktree ledger's (0/0/0)"
  else
    fail_ "F1" "rc=$RC summary: $(_strip_ansi < "$OUT" | grep 'TOOL USAGE' || echo '<no summary line>')"
  fi
fi

echo ""
echo "=== G — session-test-gate-check.sh derives the requirements from the SESSION's project settings ==="

# The requirement flags this hook writes into the ledger (`# BL-335-MERGE` on a
# resume/compact/clear, `# BL-314-SESSION-PUT` on a startup) are derived from
# the user files AND the project's .claude/settings*.json. Claude Code reads the
# shared .claude/settings.json from the session's primary working directory and
# settings.local.json from the repository root — the root $CLAUDE_PROJECT_DIR
# names. Read from the hook's working directory instead, a compact fired inside
# a worktree found no project settings there, derived qdrant_required:false and
# — once the ledger itself was the root's — wrote that into the SESSION's
# ledger, so the MCP check at the root then allowed a Write with no qdrant call.
# Before the ledger moved, the same wrong derivation landed in the worktree's
# ledger only. This is the fail-open the adversarial review of the first BL-356
# commit found (`# BL-356-LEDGER-ROOT-DERIVE`).
QDRANT_ONLY='{"mcpServers":{"qdrant":{"command":"uvx","args":["mcp-server-qdrant"]}}}'
BOTH_SERVERS='{"mcpServers":{"qdrant":{"command":"uvx","args":["mcp-server-qdrant"]},"context7":{"command":"npx","args":["-y","@upstash/context7-mcp"]}}}'

# G1 — Qdrant declared ONLY in ROOT/.claude/settings.local.json (what init.sh
# writes; untracked, so the worktree has no copy), HOME empty. A compact from
# the worktree must leave the root ledger's qdrant_required true, and the check
# at the root with no qdrant call must still deny.
G1="$(newtmp)/r"
if ! mk_root "$G1" || ! add_wt "$G1"; then
  fail_ "G1" "fixture setup failed"
else
  printf '%s\n' "$QDRANT_ONLY" > "$G1/.claude/settings.local.json"
  put_ledger "$G1" "$(ledger_unsatisfied)"
  run_in "$G1/.claude/worktrees/x" "$SESSION" "$(ev_session compact)" HOME="$G1/home" CLAUDE_PROJECT_DIR="$G1"
  g1_req=$(jqr "$G1" '.mcp_requirements.qdrant_required')
  run_in "$G1" "$GATE" "$EV_WRITE" HOME="$G1/home" CLAUDE_PROJECT_DIR="$G1"
  g1_dec=$(decision_of "$OUT"); g1_strays=$(n_strays "$G1")
  if [ "$g1_req" = "true" ] && [ "$g1_dec" = "deny" ] && reason_of "$OUT" | grep -q 'qdrant-find has not returned successfully' && [ "$g1_strays" -eq 0 ]; then
    pass "G1: a compact from the worktree derives the requirements from ROOT/.claude/settings.local.json — the root ledger keeps qdrant_required=true and the check at the root still DENIES with no qdrant call"
  else
    fail_ "G1" "root qdrant_required=$g1_req (want true) decision=$g1_dec (want deny) strays=$g1_strays (want 0) rc=$RC"
  fi
fi

# G2 — the subdirectory: both servers declared in a TRACKED
# ROOT/.claude/settings.json; a compact from ROOT/scripts must keep both
# requirements true and create no scripts/.claude/.
G2="$(newtmp)/r"
if ! mk_root "$G2"; then
  fail_ "G2" "fixture setup failed"
else
  printf '%s\n' "$BOTH_SERVERS" > "$G2/.claude/settings.json"
  ( cd "$G2" && unset GITHUB_BASE_REF && git add .claude/settings.json >/dev/null 2>&1 && git commit -qm "chore: servers" >/dev/null 2>&1 )
  put_ledger "$G2" "$(ledger_unsatisfied)"
  run_in "$G2/scripts" "$SESSION" "$(ev_session compact)" HOME="$G2/home" CLAUDE_PROJECT_DIR="$G2"
  g2_q=$(jqr "$G2" '.mcp_requirements.qdrant_required'); g2_c=$(jqr "$G2" '.mcp_requirements.context7_required')
  run_in "$G2" "$GATE" "$EV_WRITE" HOME="$G2/home" CLAUDE_PROJECT_DIR="$G2"
  g2_dec=$(decision_of "$OUT")
  if [ "$g2_q" = "true" ] && [ "$g2_c" = "true" ] && [ "$g2_dec" = "deny" ] && [ ! -e "$G2/scripts/.claude" ]; then
    pass "G2: a compact from a subdirectory derives both requirements from the tracked ROOT/.claude/settings.json (qdrant_required=true, context7_required=true) and the check at the root still denies; no scripts/.claude/"
  else
    fail_ "G2" "root qdrant_required=$g2_q context7_required=$g2_c (want true/true) decision=$g2_dec (want deny) scripts/.claude exists=$([ -e "$G2/scripts/.claude" ] && echo yes || echo no) rc=$RC"
  fi
fi

echo ""
echo "=== M — mutation proofs (each: one site, two lines changed, bash -n, fresh fixture) ==="

# mk_tree — a private copy of scripts/ (tests/ and .github/ linked beside it,
# because pre-commit-gate.sh resolves its lints relative to its own directory);
# echoes the tree root.
mk_tree() {
  local root
  root="$(newtmp)/repo"
  mkdir -p "$root" && cp -R "$REPO_ROOT/scripts" "$root/scripts" || return 1
  ln -s "$REPO_ROOT/tests" "$root/tests" 2>/dev/null
  ln -s "$REPO_ROOT/.github" "$root/.github" 2>/dev/null
  printf '%s\n' "$root"
}
# mutate FILE FIND REPL — LITERAL replacement (perl \Q..\E; the replacement is a
# value, so `$`, `&` and `\1` in it are inert), mode-preserving. Echoes
# "sites changed parses": FIND's fixed-string occurrences before, lines changed
# (want 2: one out, one in), and whether the mutant still parses. A mutation
# that did not land must not pass as a killed mutant.
mutate() {
  local f="$1" find="$2" repl="$3" before sites changed parses mode
  sites=$(_num "$(grep -cF -- "$find" "$f" 2>/dev/null)")
  before="$(mktemp)"; cp -p "$f" "$before"
  mode="$(_mode_of "$f")"
  MUT_FIND="$find" MUT_REPL="$repl" perl -pi -e 'BEGIN{$f=$ENV{MUT_FIND};$r=$ENV{MUT_REPL}} s/\Q$f\E/$r/g' "$f"
  [ "$mode" != "?" ] && chmod "$mode" "$f" 2>/dev/null
  changed=$(_num "$(diff "$before" "$f" 2>/dev/null | grep -c '^[<>]')")
  parses=$(bash -n "$f" >/dev/null 2>&1 && printf '1\n' || printf '0\n')
  rm -f "$before"
  printf '%s %s %s\n' "$sites" "$changed" "$parses"
}
meta_ok() { [ "$1" -eq 1 ] && [ "$2" -eq 2 ] && [ "$3" -eq 1 ]; }   # sites changed parses

# The one shared spelling, and the literal it replaced.
IDIOM='TOOL_USAGE="${CLAUDE_PROJECT_DIR:+$CLAUDE_PROJECT_DIR/}.claude/tool-usage.json"'
OLD_LITERAL='TOOL_USAGE=".claude/tool-usage.json"'

# M1 — session-mcp-gate.sh back to the cwd ledger: A1's worktree run denies again.
M1="$(newtmp)/r"; M1T=$(mk_tree)
if ! mk_root "$M1" || ! add_wt "$M1" || [ -z "$M1T" ]; then
  fail_ "M1" "fixture setup failed"
else
  m1_meta=$(mutate "$M1T/scripts/session-mcp-gate.sh" "$IDIOM   # BL-356-LEDGER-ROOT-MCP" "$OLD_LITERAL   # BL-356-LEDGER-ROOT-MCP")
  set -- $m1_meta
  put_ledger "$M1" "$(ledger_satisfied s-m1)"
  run_in "$M1/.claude/worktrees/x" "$M1T/scripts/session-mcp-gate.sh" "$EV_WRITE" HOME="$M1/home" CLAUDE_PROJECT_DIR="$M1"
  m1_dec=$(decision_of "$OUT")
  if meta_ok "$1" "$2" "$3" && [ "$m1_dec" = "deny" ] && reason_of "$OUT" | grep -q 'ABSENT'; then
    pass "M1: restoring the cwd-relative ledger in session-mcp-gate.sh brings back the false block (A1's worktree run DENIES with 'ABSENT') — sites=$1 changed=$2 parses=$3"
  else
    fail_ "M1" "sites=$1 (want 1) changed=$2 (want 2) parses=$3 (want 1) decision=$m1_dec (want deny/ABSENT)"
  fi
fi

# M2 — track-tool-usage.sh back to the cwd ledger: B1's worktree call seeds a
# worktree ledger and leaves the root one untouched.
M2="$(newtmp)/r"; M2T=$(mk_tree)
if ! mk_root "$M2" || ! add_wt "$M2" || [ -z "$M2T" ]; then
  fail_ "M2" "fixture setup failed"
else
  m2_meta=$(mutate "$M2T/scripts/track-tool-usage.sh" "$IDIOM   # BL-356-LEDGER-ROOT-TRACKER" "$OLD_LITERAL   # BL-356-LEDGER-ROOT-TRACKER")
  set -- $m2_meta
  put_ledger "$M2" "$(ledger_unsatisfied)"
  run_in "$M2/.claude/worktrees/x" "$M2T/scripts/track-tool-usage.sh" "$(ev_success mcp__qdrant__qdrant-find)" HOME="$M2/home" CLAUDE_PROJECT_DIR="$M2" -- --event PostToolUse
  m2_root=$(jqr "$M2" '.qdrant_find_succeeded // false'); m2_strays=$(n_strays "$M2")
  if meta_ok "$1" "$2" "$3" && [ "$m2_root" = "false" ] && [ "$m2_strays" -ge 1 ]; then
    pass "M2: restoring the cwd-relative ledger in track-tool-usage.sh seeds a WORKTREE ledger again (strays=$m2_strays) and records nothing in the root — sites=$1 changed=$2 parses=$3"
  else
    fail_ "M2" "sites=$1 (want 1) changed=$2 (want 2) parses=$3 (want 1) root_flag=$m2_root (want false) strays=$m2_strays (want >=1)"
  fi
fi

# M3 — session-test-gate-check.sh back to the cwd ledger: C1's startup from the
# worktree leaves the root ledger as it was and writes a worktree ledger.
M3="$(newtmp)/r"; M3T=$(mk_tree)
if ! mk_root "$M3" || ! add_wt "$M3" || [ -z "$M3T" ]; then
  fail_ "M3" "fixture setup failed"
else
  m3_meta=$(mutate "$M3T/scripts/session-test-gate-check.sh" "$IDIOM   # BL-356-LEDGER-ROOT-SESSION" "$OLD_LITERAL   # BL-356-LEDGER-ROOT-SESSION")
  set -- $m3_meta
  put_ledger "$M3" "$(ledger_satisfied old)"
  run_in "$M3/.claude/worktrees/x" "$M3T/scripts/session-test-gate-check.sh" "$(ev_session startup)" HOME="$M3/home" CLAUDE_PROJECT_DIR="$M3"
  m3_sid=$(jqr "$M3" '.session_id'); m3_strays=$(n_strays "$M3")
  if meta_ok "$1" "$2" "$3" && [ "$m3_sid" = "old" ] && [ "$m3_strays" -ge 1 ]; then
    pass "M3: restoring the cwd-relative ledger in session-test-gate-check.sh leaves the ROOT ledger unreset (session_id still 'old') and writes a worktree ledger (strays=$m3_strays) — sites=$1 changed=$2 parses=$3"
  else
    fail_ "M3" "sites=$1 (want 1) changed=$2 (want 2) parses=$3 (want 1) root_session_id=$m3_sid (want old) strays=$m3_strays (want >=1)"
  fi
fi

# M4 — pre-commit-gate.sh back to the cwd ledger: D1's commit is still allowed
# but the Context7 count comes from the stale worktree ledger (0), so the
# 7-commit warning is gone. An ABSENT warning must not be satisfied by an
# unrelated deny or a crash, so rc 0 and no deny are asserted too — and the
# accumulation warning must STILL be there: only this hook's own resolution was
# mutated, the library's (D2) was not, which pins that the two are separate
# lines rather than one re-inlined path.
M4="$(newtmp)/r"; M4T=$(mk_tree)
if ! mk_commit_fixture "$M4" || [ -z "$M4T" ]; then
  fail_ "M4" "fixture setup failed"
else
  m4_meta=$(mutate "$M4T/scripts/pre-commit-gate.sh" "$IDIOM   # BL-356-LEDGER-ROOT-COMMIT" "$OLD_LITERAL   # BL-356-LEDGER-ROOT-COMMIT")
  set -- $m4_meta
  run_in "$M4/.claude/worktrees/x" "$M4T/scripts/pre-commit-gate.sh" "$EV_COMMIT" HOME="$M4/home" SKIP_LINT=1 CLAUDE_PROJECT_DIR="$M4"
  m4_rc=$RC; m4_out=$(_strip_ansi < "$OUT")
  if meta_ok "$1" "$2" "$3" && [ "$m4_rc" -eq 0 ] && ! printf '%s' "$m4_out" | grep -q '"permissionDecision": *"deny"' \
     && printf '%s' "$m4_out" | grep -q 'Nothing has been stored to Qdrant' \
     && ! printf '%s' "$m4_out" | grep -q 'in the last 7 commits'; then
    pass "M4: restoring the cwd-relative ledger in pre-commit-gate.sh silences the root ledger's 7-commit Context7 warning (the stale worktree ledger says 0) while the library's accumulation warning still fires and the commit is still not denied — sites=$1 changed=$2 parses=$3"
  else
    fail_ "M4" "sites=$1 (want 1) changed=$2 (want 2) parses=$3 (want 1) rc=$m4_rc output: $(printf '%s' "$m4_out" | head -c 300)"
  fi
fi

# M5 — session-end-qdrant-reminder.sh back to the cwd ledger: F1's summary
# counts the stale worktree ledger (0/0/0).
M5="$(newtmp)/r"; M5T=$(mk_tree)
if ! mk_root "$M5" || ! add_wt "$M5" || [ -z "$M5T" ]; then
  fail_ "M5" "fixture setup failed"
else
  m5_meta=$(mutate "$M5T/scripts/session-end-qdrant-reminder.sh" "$IDIOM   # BL-356-LEDGER-ROOT-STOP" "$OLD_LITERAL   # BL-356-LEDGER-ROOT-STOP")
  set -- $m5_meta
  qdrant_in_home "$M5"
  put_ledger "$M5" "$LEDGER_F"
  put_ledger "$M5/.claude/worktrees/x" "$LEDGER_F_STALE"
  run_in "$M5/.claude/worktrees/x" "$M5T/scripts/session-end-qdrant-reminder.sh" "$EV_STOP" HOME="$M5/home" CLAUDE_PROJECT_DIR="$M5"
  if meta_ok "$1" "$2" "$3" && _strip_ansi < "$OUT" | grep -q 'Context7: 0 calls | Qdrant-find: 0 calls | Qdrant-store: 0 calls'; then
    pass "M5: restoring the cwd-relative ledger in session-end-qdrant-reminder.sh summarises the stale worktree ledger (0/0/0) instead of the session's (2/1/0) — sites=$1 changed=$2 parses=$3"
  else
    fail_ "M5" "sites=$1 (want 1) changed=$2 (want 2) parses=$3 (want 1) summary: $(_strip_ansi < "$OUT" | grep 'TOOL USAGE' || echo '<none>')"
  fi
fi

# M6 — accumulation.sh back to the cwd ledger: E2's worktree run with
# CLAUDE_PROJECT_DIR=ROOT no longer sees the root ledger's requirement.
M6="$(newtmp)/r"; M6T=$(mk_tree)
if ! mk_gate_fixture "$M6" || [ -z "$M6T" ]; then
  fail_ "M6" "fixture setup failed"
else
  m6_meta=$(mutate "$M6T/scripts/lib/accumulation.sh" \
    'local _ledger="${CLAUDE_PROJECT_DIR:+$CLAUDE_PROJECT_DIR/}.claude/tool-usage.json"   # BL-356-LEDGER-ROOT-ACCUM' \
    'local _ledger=".claude/tool-usage.json"   # BL-356-LEDGER-ROOT-ACCUM')
  set -- $m6_meta
  put_ledger "$M6" '{"session_id":"s","calls":[],"mcp_requirements":{"qdrant_required":true,"context7_required":false,"additional_required":[]}}'
  run_in "$M6/.claude/worktrees/x" "$CPG" "" HOME="$M6/home" CLAUDE_PROJECT_DIR="$M6" -- --gate phase_2_to_3; m6_ctl=$(issues_of "$OUT")
  run_in "$M6/.claude/worktrees/x" "$M6T/scripts/check-phase-gate.sh" "" HOME="$M6/home" CLAUDE_PROJECT_DIR="$M6" -- --gate phase_2_to_3; m6_mut=$(issues_of "$OUT")
  if meta_ok "$1" "$2" "$3" && [ "$m6_mut" -eq $((m6_ctl - 1)) ]; then
    pass "M6: restoring the cwd-relative ledger in accumulation.sh drops the root ledger's requirement from the worktree run (issues $m6_ctl -> $m6_mut) — the library, not a re-inlined copy, is what the gate consumes; sites=$1 changed=$2 parses=$3"
  else
    fail_ "M6" "sites=$1 (want 1) changed=$2 (want 2) parses=$3 (want 1) control=$m6_ctl mutant=$m6_mut (want control-1)"
  fi
fi

# M7 — check-phase-gate.sh's own parse check back to the cwd ledger: E3's
# corrupt root ledger is no longer named from the worktree.
M7="$(newtmp)/r"; M7T=$(mk_tree)
if ! mk_gate_fixture "$M7" || [ -z "$M7T" ]; then
  fail_ "M7" "fixture setup failed"
else
  m7_meta=$(mutate "$M7T/scripts/check-phase-gate.sh" \
    'local ledger="${CLAUDE_PROJECT_DIR:+$CLAUDE_PROJECT_DIR/}.claude/tool-usage.json"   # BL-356-LEDGER-ROOT-PHASE' \
    'local ledger=".claude/tool-usage.json"   # BL-356-LEDGER-ROOT-PHASE')
  set -- $m7_meta
  printf '%s' '{' > "$M7/.claude/tool-usage.json"
  run_in "$M7/.claude/worktrees/x" "$M7T/scripts/check-phase-gate.sh" "" HOME="$M7/home" CLAUDE_PROJECT_DIR="$M7" -- --gate phase_2_to_3
  m7_named=0; _strip_ansi < "$OUT" | grep -q 'tool-usage.json does not parse and was skipped' && m7_named=1
  if meta_ok "$1" "$2" "$3" && [ "$m7_named" -eq 0 ]; then
    pass "M7: restoring the cwd-relative parse check in check-phase-gate.sh stops it naming the corrupt ROOT ledger from the worktree — sites=$1 changed=$2 parses=$3"
  else
    fail_ "M7" "sites=$1 (want 1) changed=$2 (want 2) parses=$3 (want 1) named=$m7_named (want 0)"
  fi
fi

# M8 — the no-lib reset (`# BL-314-NOLIB-RESET`) back to the literal: C3's
# startup removes the WORKTREE's stale ledger and leaves the root one.
M8="$(newtmp)/r"
if ! mk_root "$M8" || ! add_wt "$M8"; then
  fail_ "M8" "fixture setup failed"
else
  M8WT="$M8/.claude/worktrees/x"
  M8HOOK=$(nolib_copy "$M8/nolib")
  m8_meta=$(mutate "$M8HOOK" 'rm -f "$TOOL_USAGE"   # BL-314-NOLIB-RESET' 'rm -f .claude/tool-usage.json   # BL-314-NOLIB-RESET')
  set -- $m8_meta
  put_ledger "$M8" "$(ledger_satisfied old)"
  put_ledger "$M8WT" "$(ledger_stale_worktree)"
  run_in "$M8WT" "$M8HOOK" "$(ev_session startup)" HOME="$M8/home" CLAUDE_PROJECT_DIR="$M8"
  if meta_ok "$1" "$2" "$3" && [ -e "$M8/.claude/tool-usage.json" ] && [ ! -e "$M8WT/.claude/tool-usage.json" ]; then
    pass "M8: restoring the literal in the no-lib reset removes the WORKTREE ledger and keeps the root one — the inherited-flag reset would miss the ledger the session reads; sites=$1 changed=$2 parses=$3"
  else
    fail_ "M8" "sites=$1 (want 1) changed=$2 (want 2) parses=$3 (want 1) root exists=$([ -e "$M8/.claude/tool-usage.json" ] && echo yes || echo no) (want yes) worktree exists=$([ -e "$M8WT/.claude/tool-usage.json" ] && echo yes || echo no) (want no)"
  fi
fi

# M9 — the tracker's `mkdir` beside the seed back to `.claude`: B2's run from
# ROOT/scripts makes the stray scripts/.claude/ again.
M9="$(newtmp)/r"; M9T=$(mk_tree)
if ! mk_root "$M9" || [ -z "$M9T" ]; then
  fail_ "M9" "fixture setup failed"
else
  m9_meta=$(mutate "$M9T/scripts/track-tool-usage.sh" 'mkdir -p "${TOOL_USAGE%/*}"   # BL-356-LEDGER-DIR-TRACKER' 'mkdir -p .claude   # BL-356-LEDGER-DIR-TRACKER')
  set -- $m9_meta
  run_in "$M9/scripts" "$M9T/scripts/track-tool-usage.sh" "$(ev_success mcp__context7__query-docs)" HOME="$M9/home" CLAUDE_PROJECT_DIR="$M9" -- --event PostToolUse
  if meta_ok "$1" "$2" "$3" && [ -d "$M9/scripts/.claude" ]; then
    pass "M9: restoring 'mkdir -p .claude' in the tracker creates the stray scripts/.claude/ from a subdirectory again — sites=$1 changed=$2 parses=$3"
  else
    fail_ "M9" "sites=$1 (want 1) changed=$2 (want 2) parses=$3 (want 1) scripts/.claude exists=$([ -d "$M9/scripts/.claude" ] && echo yes || echo no) (want yes)"
  fi
fi

# M10 — the SessionStart hook's `mkdir` back to `.claude`: C2's resume from
# ROOT/scripts makes the stray scripts/.claude/ again.
M10="$(newtmp)/r"; M10T=$(mk_tree)
if ! mk_root "$M10" || [ -z "$M10T" ]; then
  fail_ "M10" "fixture setup failed"
else
  m10_meta=$(mutate "$M10T/scripts/session-test-gate-check.sh" 'mkdir -p "${TOOL_USAGE%/*}"   # BL-356-LEDGER-DIR-SESSION' 'mkdir -p .claude   # BL-356-LEDGER-DIR-SESSION')
  set -- $m10_meta
  put_ledger "$M10" "$(ledger_satisfied old)"
  run_in "$M10/scripts" "$M10T/scripts/session-test-gate-check.sh" "$(ev_session resume)" HOME="$M10/home" CLAUDE_PROJECT_DIR="$M10"
  if meta_ok "$1" "$2" "$3" && [ -d "$M10/scripts/.claude" ]; then
    pass "M10: restoring 'mkdir -p .claude' in the SessionStart hook creates the stray scripts/.claude/ from a subdirectory again — sites=$1 changed=$2 parses=$3"
  else
    fail_ "M10" "sites=$1 (want 1) changed=$2 (want 2) parses=$3 (want 1) scripts/.claude exists=$([ -d "$M10/scripts/.claude" ] && echo yes || echo no) (want yes)"
  fi
fi

# M11 — the derivation loop back to the cwd literals: G1's compact from the
# worktree writes qdrant_required:false into the ROOT ledger and the check at
# the root allows with no qdrant call — the fail-open the review found,
# restored on demand.
M11="$(newtmp)/r"; M11T=$(mk_tree)
if ! mk_root "$M11" || ! add_wt "$M11" || [ -z "$M11T" ]; then
  fail_ "M11" "fixture setup failed"
else
  m11_meta=$(mutate "$M11T/scripts/session-test-gate-check.sh" \
    'for settings_file in "$_cc_set" "$_cc_json" "${CLAUDE_PROJECT_DIR:+$CLAUDE_PROJECT_DIR/}.claude/settings.json" "${CLAUDE_PROJECT_DIR:+$CLAUDE_PROJECT_DIR/}.claude/settings.local.json"; do   # BL-356-LEDGER-ROOT-DERIVE' \
    'for settings_file in "$_cc_set" "$_cc_json" ".claude/settings.json" ".claude/settings.local.json"; do   # BL-356-LEDGER-ROOT-DERIVE')
  set -- $m11_meta
  printf '%s\n' "$QDRANT_ONLY" > "$M11/.claude/settings.local.json"
  put_ledger "$M11" "$(ledger_unsatisfied)"
  run_in "$M11/.claude/worktrees/x" "$M11T/scripts/session-test-gate-check.sh" "$(ev_session compact)" HOME="$M11/home" CLAUDE_PROJECT_DIR="$M11"
  m11_req=$(jqr "$M11" '.mcp_requirements.qdrant_required')
  run_in "$M11" "$GATE" "$EV_WRITE" HOME="$M11/home" CLAUDE_PROJECT_DIR="$M11"
  m11_dec=$(decision_of "$OUT")
  if meta_ok "$1" "$2" "$3" && [ "$m11_req" = "false" ] && [ "$m11_dec" = "allow" ]; then
    pass "M11: restoring the cwd literals in the derivation loop writes qdrant_required=false into the ROOT ledger from a worktree compact and the check at the root ALLOWS with no qdrant call — sites=$1 changed=$2 parses=$3"
  else
    fail_ "M11" "sites=$1 (want 1) changed=$2 (want 2) parses=$3 (want 1) root qdrant_required=$m11_req (want false) decision=$m11_dec (want allow)"
  fi
fi

echo ""
echo "=== Z — harness integrity ==="
if [ ! -s "$BAD_JSON" ]; then
  pass "Z1: every ledger this suite wrote was valid JSON — no case passed or failed because a fixture fell through a fail-closed arm"
else
  fail_ "Z1" "invalid ledger fixture(s): $(head -c 300 "$BAD_JSON")"
fi

echo ""
echo "Results: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
