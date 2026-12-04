#!/usr/bin/env bash
# Solo Orchestrator — post-tool hook for MCP tool usage tracking
# Logs Context7, Qdrant, and any configured MCP tool calls to .claude/tool-usage.json.
# Updates compliance state for the session-mcp-gate.sh PreToolUse enforcement hook.
# Fires after every tool call — must be fast for non-MCP tools.
#
# ── BL-233: this hook records OUTCOMES, not DECLARATIONS ────────────────────
# It used to set `qdrant_find_called = true` / `context7_called = true` from the
# TOOL NAME alone. A qdrant-find that connected to nothing and returned
# "All connection attempts failed" therefore satisfied the session gate exactly
# as a working one did (BL-231), and a Context7 ID lookup that fetches no
# documentation satisfied a gate whose stated purpose is that documentation was
# read (BL-232). Both are the same substitution: was a matching tool CALLED,
# rather than did the call WORK.
#
# ── GROUND TRUTH, measured 2026-08-13 (the docs carry no worked MCP example) ─
# Captured by registering a probe on both events and firing one failing and one
# succeeding MCP call:
#
#   A FAILED MCP CALL FIRES `PostToolUseFailure`. IT DOES NOT FIRE `PostToolUse`.
#
#   | field         | success (PostToolUse)                 | failure (PostToolUseFailure) |
#   |---------------|---------------------------------------|------------------------------|
#   | tool_response | PRESENT — array of MCP content blocks | ABSENT                       |
#   | error         | absent                                | "Error calling tool '…': …"  |
#   | is_interrupt  | —                                     | false                        |
#   | isError       | NONE ANYWHERE — MCP's own isError is not preserved by either event     |
#
# So THE EVENT IS THE SIGNAL: there is no field to test for success, and this
# hook must be registered on BOTH events or failures are not miscounted — they
# are INVISIBLE. (BL-233's own text says "read .tool_response". That is wrong:
# tool_response tells you what came BACK, not that the call worked. What it is
# genuinely good for is the separate question of whether the result was EMPTY,
# which is why the empty-retrieval arm below reads it and the outcome arm does
# not. The entry is corrected as part of WP-A.)
#
# A THIRD STATE exists: a call rejected before execution (unknown tool, schema
# validation) fires NEITHER event. It is scored `unknown` and satisfies nothing,
# which under fail-closed is correct — but it must never look like success.
#
# Registration (init.sh, and this repo's .claude/settings.json):
#   PostToolUse:        bash …/track-tool-usage.sh --event PostToolUse
#   PostToolUseFailure: bash …/track-tool-usage.sh --event PostToolUseFailure
# The --event argument is belt-and-braces: the payload's own hook_event_name is
# used when the argument is absent, and a DISAGREEMENT between the two — the
# shape a mis-registration pointing both events at PostToolUse produces — is
# scored `unknown` rather than trusted.
#
# Don't use set -e — this is an advisory post-tool hook that must NEVER block
# the agent's work. If tool-usage.json is corrupted or jq fails, the agent
# continues working and tool tracking silently degrades. This is intentional:
# a tracking failure should not interrupt a build loop or any other operation.
# The enforcement half of the split lives in session-mcp-gate.sh, which fails
# CLOSED for exactly the states this hook shrugs off. Tracker never blocks;
# gate always fails closed.
set +e

# `## BL-356:` the session's ledger, named from the session's root: the working
# directory follows Claude into a worktree or a subdirectory, where this hook
# seeded a SECOND ledger that the MCP check then read instead of the session's.
# Unset, the path is the cwd-relative one it always was. Same spelling as its
# siblings (grep BL-356-LEDGER-ROOT).
TOOL_USAGE="${CLAUDE_PROJECT_DIR:+$CLAUDE_PROJECT_DIR/}.claude/tool-usage.json"   # BL-356-LEDGER-ROOT-TRACKER

# BL-314: every ledger write goes through the locked, unique-temp writer that
# session-mcp-gate.sh shares. Without it (hooks newer than the lib, the lib
# deleted, or a lib that cannot be loaded) this hook cannot write the ledger at
# all, and that must not pass in silence: the call goes unrecorded and the MCP
# check then refuses every Write and Edit with no hint why. So each write entry
# point stands in as one loud failure: a stderr line and exit 1, a non-blocking
# hook error Claude Code shows the user (the tool call has already run). A call
# that writes nothing (not MCP, not a commit) still exits 0 in silence, since
# this fires after every tool call. verify-install reports the lib missing.
#
# The lib is loaded through a trial in a subshell, keyed on what it defines,
# not on `[ -f ]`: a 0-byte lib defines nothing, an old or mismatched one may
# lack a function, and on bash 3.2 one with a syntax error or no read
# permission ends a `set -e` shell at the `.` even inside an `if` (rc 2 and
# rc 1; bash 4.0 and later carry on). A subshell's exit cannot end this one.
SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
if ( . "$SCRIPT_DIR/lib/ledger-write.sh" && command -v _lw_update && command -v _lw_put && command -v _lw_traps ) >/dev/null 2>&1; then   # BL-314-LIB-TRIAL
  # shellcheck source=scripts/lib/ledger-write.sh
  . "$SCRIPT_DIR/lib/ledger-write.sh"
  _lw_traps
else
  _lw_absent() {
    echo "track-tool-usage.sh: $SCRIPT_DIR/lib/ledger-write.sh is missing or cannot be loaded (it needs lib/lock.sh beside it), so this call was NOT recorded in $TOOL_USAGE, and the MCP check will keep refusing Write and Edit. Restore it: bash scripts/verify-install.sh --auto-fix" >&2
    exit 1   # BL-314-NOLIB-LOUD
  }
  _lw_lock() { _lw_absent; }
  _lw_land() { _lw_absent; }
  _lw_write() { _lw_absent; }
  _lw_update() { _lw_absent; }
  _lw_unlock() { :; }
fi

# `## BL-358:` a ledger write whose lock cannot be taken is skipped, never made
# without the lock, and the lib says so on stderr. This hook still never blocks:
# it finishes its work and ends with exit 1, a non-blocking hook error Claude
# Code shows the user, because the call it fired for is missing from the ledger
# and the MCP check will refuse Write and Edit on that.
_tt_exit() {
  [ "${LW_SKIPPED:-0}" = "1" ] && exit 1   # BL-358-TRACKER-LOUD
  exit 0
}

# ── argv: --event <name> ────────────────────────────────────────────────────
# Unknown arguments are ignored rather than fatal — an argv this hook does not
# understand must not turn every tool call into a hook error.
EVENT_ARG=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --event)
      if [ "$#" -ge 2 ]; then EVENT_ARG="$2"; shift 2; else shift; fi
      ;;
    --event=*)
      EVENT_ARG="${1#--event=}"; shift
      ;;
    *) shift ;;
  esac
done

# Read tool info from stdin (Claude Code passes the post-tool JSON)
INPUT=$(cat)

# Extract tool name
TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)

if [ -z "$TOOL_NAME" ]; then
  exit 0
fi

# ── Outcome, derived from the EVENT ─────────────────────────────────────────
EVENT_PAYLOAD=$(echo "$INPUT" | jq -r '.hook_event_name // empty' 2>/dev/null)
EVENT="$EVENT_ARG"
[ -z "$EVENT" ] && EVENT="$EVENT_PAYLOAD"
if [ -n "$EVENT_ARG" ] && [ -n "$EVENT_PAYLOAD" ] && [ "$EVENT_ARG" != "$EVENT_PAYLOAD" ]; then
  # The registration and the payload disagree about which event this is. That
  # is a mis-registration, and guessing in the permissive direction is how a
  # failure gets scored as a success. Refuse to guess.
  EVENT="disagreement:${EVENT_ARG}!=${EVENT_PAYLOAD}"
fi
case "$EVENT" in
  PostToolUse)        OUTCOME=success ;;
  PostToolUseFailure) OUTCOME=failure ;;
  *)                  OUTCOME=unknown ;;
esac  # BL-233-EVENT-OUTCOME

# A call the OPERATOR cancelled also arrives on PostToolUseFailure, carrying
# is_interrupt=true. It did not succeed, so it must not satisfy anything — that
# does not soften. But "you pressed Esc" is not evidence that the server is
# down, and the gate's unreachable arm makes a CLAIM ABOUT THE WORLD from the
# failure count. Scoring an interrupt as a failure would have the gate announce
# CONFIGURED BUT UNREACHABLE because someone cancelled a query, which is
# `## BL-104:`'s lesson restated: the label is never the behaviour. Recorded
# separately, counted separately, still unsatisfied.
if [ "$OUTCOME" = "failure" ] && [ "$(echo "$INPUT" | jq -r '.is_interrupt // false' 2>/dev/null)" = "true" ]; then
  OUTCOME=interrupted  # BL-233-INTERRUPT
fi

# The error text is present only on the failure event.
TOOL_ERROR=$(echo "$INPUT" | jq -r '.error // ""' 2>/dev/null)

# Fast exit for non-MCP, non-commit tools (vast majority of calls)
case "$TOOL_NAME" in
  *context7*|*qdrant*|mcp__*) ;; # Continue to tracking logic for any MCP tool
  Bash)
    # Check if this is a git commit (to increment counter)
    BASH_CMD=$(echo "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null)
    if echo "$BASH_CMD" | grep -qE '^\s*git\s+commit' 2>/dev/null; then
      if [ -f "$TOOL_USAGE" ] && command -v jq &>/dev/null; then
        # The read and the write under one hold; the EXIT trap releases it.
        if _lw_lock; then   # BL-358-COMMIT-LOCK
          CURRENT=$(jq -r '.commits_since_last_context7 // 0' "$TOOL_USAGE" 2>/dev/null)
          case "$CURRENT" in ''|*[!0-9]*) CURRENT=0 ;; esac
          _lw_write ".commits_since_last_context7 = $((CURRENT + 1))"
        fi
      fi
    fi
    _tt_exit
    ;;
  *) exit 0 ;; # Not an MCP tool, not a commit — exit fast
esac

# Ensure tool-usage.json exists.
#
# BL-233: this recovery seed deliberately carries NO `mcp_requirements` object.
# It used to write `"qdrant_required": false, "context7_required": false`, so a
# ledger this hook re-created turned every requirement OFF — a hook whose own
# recovery path disarmed the gate it feeds. Requirements are SessionStart's to
# derive from the configured MCP servers; an ABSENT object makes
# session-mcp-gate.sh fail CLOSED (its default is `true`, not `false`), which is
# the correct reading of "this file cannot tell me".
#
# BL-314: seeded under the lock, re-checked inside it, and landed by mv, so two
# first writers cannot both seed and a reader never sees a half-written seed.
# A ledger that exists but is EMPTY or UNPARSEABLE is reseeded the same way:
# every write on it would otherwise fail, and the gate would refuse every
# Write and Edit for the rest of the session. The seed carries no requirements,
# so the gate stays closed until the outcomes are recorded again.
_ledger_unusable() {
  [ ! -f "$TOOL_USAGE" ] && return 0
  command -v jq &>/dev/null || return 1
  jq -e 'type == "object"' "$TOOL_USAGE" >/dev/null 2>&1 && return 1
  return 0
}
CREATED_LEDGER=0
if _ledger_unusable; then
  # The ledger's OWN directory (`## BL-356:`): `.claude` here made a stray
  # scripts/.claude/ whenever the working directory was a subdirectory.
  mkdir -p "${TOOL_USAGE%/*}"   # BL-356-LEDGER-DIR-TRACKER
  if _lw_lock && _ledger_unusable; then   # BL-314-SEED-LOCK
    _lw_land cat << 'EOF' && CREATED_LEDGER=1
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
  "mcp_gate_satisfied": false
}
EOF
  fi
  _lw_unlock
fi

command -v jq &>/dev/null || _tt_exit

# Belt-and-braces on the absence above, scoped to a ledger THIS invocation just
# created (never to one SessionStart or the scaffolder wrote — those carry
# derived requirements this hook has no business deleting). If the heredoc ever
# drifts back to shipping a permissive object, this strips it. Mutating this
# line into a re-seed is BL-231's "tracker re-seed" row, verbatim.
[ "$CREATED_LEDGER" = "1" ] && _lw_update 'del(.mcp_requirements)'  # BL-233-NO-REQ-RESEED

TIMESTAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# ── Was the returned payload EMPTY? ─────────────────────────────────────────
# Only meaningful on the success event. `tool_response` is an ARRAY of MCP
# content blocks on a real MCP call, a plain string for some built-in tools,
# and ABSENT entirely on the failure event — all three are handled, because a
# jq filter that assumes the array shape returns null on the others and null
# would read as "empty" for a call that returned plenty.
#
# Karl's decision 1: an empty result does NOT block — it satisfies the
# retrieval requirement — but it is recorded and reported prominently. Empty is
# information on a new project and a symptom on an old one, and the two are
# indistinguishable if nobody is told.
RESPONSE_TEXT=$(echo "$INPUT" | jq -r '
  (.tool_response // null) as $r
  | if   ($r | type) == "array"  then ([$r[]? | if (type == "object") then (.text? // "") else (. | tostring) end] | join(" "))
    elif ($r | type) == "string" then $r
    elif ($r | type) == "object" then ($r | tostring)
    else "" end' 2>/dev/null)

# ── BL-234: emptiness is decided by SHAPE ONLY. The phrase half is GONE ─────
# This block used to fall back to a list of "nothing here" phrasings when the
# shape checks did not fire. It was wrong on its FIRST LIVE FIRING, an hour
# after it shipped: a qdrant-find returning TEN substantial memories was
# recorded qdrant_find_empty=true, because one of the STORED MEMORIES contained
# the sentence
#
#     D8 empty result returns 200 with {games: [], meta.total: 0}
#
# — a design decision from an unrelated project — and the fallback matched
# `empty (result|collection)`. IT MATCHED A MEMORY ABOUT EMPTINESS AND CONCLUDED
# THE RETRIEVAL WAS EMPTY, then told the agent its semantic memory was empty
# while handing it a full one.
#
# A zero-length content array, an absent tool_response, and all-whitespace text
# are FACTS ABOUT THE RESPONSE. A phrase list is a GUESS ABOUT ANOTHER SERVER'S
# PROSE, and it guesses in both directions — the old comment conceded the
# missed-phrase direction (a true empty read as healthy) and treated it as the
# residual. The inverse is the one that actually happened and it is worse: it
# manufactures a false alarm about the exact thing the operator was told to
# trust, and it does so on a payload that contains real retrieved context.
#
# The accepted loss is real and is pinned by a test (C5): a server that words a
# true zero result in prose inside a content block now records false and says
# nothing. That is the lesser error. SHAPE IS DECIDABLE; PROSE IS NOT.
IS_EMPTY=0
if [ "$OUTCOME" = "success" ]; then
  # Shape: no content blocks at all (`[]`), or tool_response absent entirely.
  RESPONSE_BLOCKS=$(echo "$INPUT" | jq -r 'if (.tool_response // null | type) == "array" then (.tool_response | length) else -1 end' 2>/dev/null)
  case "$RESPONSE_BLOCKS" in ''|*[!0-9-]*) RESPONSE_BLOCKS=-1 ;; esac
  _stripped=$(printf '%s' "$RESPONSE_TEXT" | tr -d '[:space:]')
  if [ "$RESPONSE_BLOCKS" = "0" ]; then
    IS_EMPTY=1
  elif [ -z "$_stripped" ]; then IS_EMPTY=1   # BL-234-EMPTY-SHAPE-ONLY
  fi
fi

# ── Which Context7 tool is this? ────────────────────────────────────────────
# `resolve-library-id` returns a LIST OF LIBRARY IDS and fetches no
# documentation — it is the argument step, whose entire purpose is to produce
# an argument for the call that does the work. It is ALLOWED and LOGGED, and it
# is NOT COUNTED. Both the shipped server (mcp__context7__*) and the plugin
# spelling (mcp__plugin_context7_context7__*) are matched by tool SUFFIX.
C7KIND=other
case "$TOOL_NAME" in
  *query-docs*)         C7KIND=query ;;
  *resolve-library-id*) C7KIND=resolve ;;
esac  # BL-233-C7-QUERYDOCS

# ── Append the call row (every MCP call, every outcome) ─────────────────────
# The row carries the event and the outcome so a failure is VISIBLE rather than
# absent — before BL-233 this hook was registered on PostToolUse only, so a
# failed call produced no row at all and the framework could not tell a broken
# server from an idle one.
_lw_update --arg tool "$TOOL_NAME" --arg ts "$TIMESTAMP" --arg ev "$EVENT" --arg oc "$OUTCOME" --argjson empty "$IS_EMPTY" \
  '.calls += [{"tool": $tool, "timestamp": $ts, "event": $ev, "outcome": $oc, "empty_result": ($empty == 1)}]'

if [ "$OUTCOME" = "failure" ] && [ -n "$TOOL_ERROR" ]; then
  _lw_update --arg err "$TOOL_ERROR" --arg tool "$TOOL_NAME" \
    '.last_mcp_error = $err | .last_mcp_error_tool = $tool'
fi

# ── BL-233 WP-B: the DURABLE accumulation record ────────────────────────────
# The per-session ledger cannot answer "did this PHASE accumulate anything".
# `session-test-gate-check.sh` WIPES .claude/tool-usage.json on every `startup`
# (it merges only on resume/compact/clear), and a phase spans many sessions —
# so a phase gate reading the ledger would be asking "did THIS SESSION store",
# which one junk store ten seconds before the gate satisfies. The gate therefore
# reads .claude/process-state.json::mcp_accumulation, which survives session
# boundaries, and this function is its ONLY writer.
#
# It takes the same lock as check-phase-gate.sh's writers of that same file
# (_cpg_record_reviewer_attestation and its siblings), through scripts/lib/lock.sh
# (`## BL-358:`; it was a mkdir lock). An unlocked writer would not merely race
# itself — it would break THEIR mutual exclusion. The budget is deliberately
# short (3s, vs the gate's 10s): this runs on a PostToolUse hook, and a tool
# call must not stall behind a lock.
#
# A failed write is RECORDED in the ledger, never swallowed. A store that never
# reached the durable record would otherwise leave the operator in front of a
# phase gate that blocks for no visible reason.
_tt_record_accumulation() {
  local ts="$1"
  local file=".claude/process-state.json"
  local lock_file="$file.lock"
  local attempts=0 rc=0

  if ! command -v soif_lock_try >/dev/null 2>&1; then
    echo "track-tool-usage.sh: $SCRIPT_DIR/lib/lock.sh is missing or cannot be loaded, so this store was NOT added to $file: a write without its lock can lose a concurrent update. Restore it: bash scripts/verify-install.sh --auto-fix" >&2
    return 1   # BL-358-TT-NEEDS-LOCK
  fi
  mkdir -p .claude 2>/dev/null || return 1
  while ! soif_lock_try "$lock_file"; do   # BL-358-TT-LOCK
    attempts=$((attempts + 1))
    [ "$attempts" -ge 30 ] && return 1
    sleep 0.1
  done

  if [ ! -f "$file" ]; then
    echo '{}' > "$file" 2>/dev/null || { soif_lock_release "$lock_file"; return 1; }
  fi

  (
    tmp=$(mktemp "${file}.XXXXXX") || exit 1
    trap 'rm -f "$tmp"; soif_lock_release "$lock_file"' EXIT INT TERM
    if jq --arg ts "$ts" \
        '.mcp_accumulation = ((.mcp_accumulation // {})
           | .store_success_count = ((.store_success_count // 0) + 1)
           | .last_store_at = $ts
           | .attestations = (.attestations // {}))' \
        "$file" > "$tmp" 2>/dev/null; then
      mv "$tmp" "$file" || exit 1
      trap - EXIT INT TERM
      exit 0
    else
      rm -f "$tmp"
      trap - EXIT INT TERM
      exit 1
    fi
  ) || rc=1
  soif_lock_release "$lock_file" || true   # BL-358-TT-RELEASE
  return "$rc"
}

# ── Context7 ────────────────────────────────────────────────────────────────
if echo "$TOOL_NAME" | grep -q "context7" 2>/dev/null; then
  # context7_called stays name-derived on purpose: it is the OBSERVABILITY
  # field ("a Context7 tool was invoked"), kept for the reminder/validate
  # surfaces. It is no longer what the gate reads.
  _lw_update '.context7_called = true'

  if [ "$C7KIND" = "query" ] && [ "$OUTCOME" = "success" ]; then
    # A real documentation read. This is the only thing that satisfies the
    # Context7 requirement, and the only thing that may reset the commit-time
    # staleness counter — an ID lookup used to silence that nudge too.
    _lw_update '.context7_query_docs_succeeded = true | .commits_since_last_context7 = 0'
  elif [ "$C7KIND" = "resolve" ]; then
    _lw_update '.context7_resolve_only_count = ((.context7_resolve_only_count // 0) + 1)'
  fi
fi

# ── Qdrant ──────────────────────────────────────────────────────────────────
if echo "$TOOL_NAME" | grep -q "qdrant" 2>/dev/null; then
  if echo "$TOOL_NAME" | grep -q "find" 2>/dev/null; then
    _lw_update '.qdrant_find_called = true'
    if [ "$OUTCOME" = "success" ]; then  # BL-233-QDRANT-SUCCESS
      _lw_update --argjson empty "$IS_EMPTY" \
        '.qdrant_find_succeeded = true
         | .qdrant_find_empty = ($empty == 1)
         | .qdrant_find_empty_count = ((.qdrant_find_empty_count // 0) + $empty)'
    elif [ "$OUTCOME" = "interrupted" ]; then
      _lw_update '.qdrant_find_interrupted = ((.qdrant_find_interrupted // 0) + 1)'
    else
      # Only a real failed round trip counts toward the evidence the gate uses
      # to call the server unreachable.
      _lw_update '.qdrant_find_failed = ((.qdrant_find_failed // 0) + 1)'
    fi
  elif echo "$TOOL_NAME" | grep -q "store" 2>/dev/null; then
    _lw_update '.qdrant_store_called = true'
    if [ "$OUTCOME" = "success" ]; then   # BL-233-WPB-ACCUM-WRITE
      _lw_update '.qdrant_store_succeeded = true'
      # The session-scoped flag above and the durable record below answer two
      # different questions. Only the durable one crosses a phase boundary.
      if ! _tt_record_accumulation "$TIMESTAMP"; then
        _lw_update '.qdrant_store_record_failed = ((.qdrant_store_record_failed // 0) + 1)'
      fi
    fi
  fi
fi

# ── Report, prominently ─────────────────────────────────────────────────────
# additionalContext is the documented channel for a post-tool hook to tell the
# AGENT something, which is who needs to know; the durable half is the ledger
# field written above, and it is written whether or not this line is reached.
# Only the two states worth interrupting for are reported: a retrieval that
# returned nothing, and a call that failed.
#
# BUILT BY jq, NOT BY printf. The failure report splices $TOOL_ERROR — the
# remote server's own message, which is not ours and can carry any byte. It
# used to be hand-escaped for `\`, `"`, `\n`, `\r` and `\t`; that is a list, not
# the control CLASS, and an unparseable hook envelope is worse than no envelope.
# jq is guaranteed present here (the script exits above without it), so there is
# no reason to hand-build JSON on this path — unlike session-mcp-gate.sh's
# deny(), which must be able to report a MISSING jq and therefore scrubs the
# class with builtins instead.
#
# `## BL-358:` both reports say the call is recorded. When a ledger write was
# skipped because its lock could not be taken, it is not, and the report says
# that too: on this path the JSON decides and the exit code is not shown.
TT_NOTE=""
[ "${LW_SKIPPED:-0}" = "1" ] && TT_NOTE=" BUT THIS CALL WAS NOT RECORDED in $TOOL_USAGE: its lock could not be taken and the write was skipped (this hook's stderr says why), so the MCP check counts it as never made."   # BL-358-REPORT-NOTE
if [ "$IS_EMPTY" = "1" ] && echo "$TOOL_NAME" | grep -q "qdrant" 2>/dev/null; then
  jq -nc --arg ev "$EVENT" --arg tool "$TOOL_NAME" --arg note "$TT_NOTE" '{hookSpecificOutput: {hookEventName: $ev, additionalContext: ("QDRANT EMPTY RESULT: " + $tool + " returned no stored context. This does NOT block you — an empty semantic memory is expected on a new project. On an established one it means nothing was ever stored, so the retrieval half has nothing behind it. Report it to the Orchestrator and store what this session learns." + $note)}}'  # BL-233-EMPTY-REPORT
elif [ "$OUTCOME" = "failure" ]; then
  jq -nc --arg ev "$EVENT" --arg tool "$TOOL_NAME" --arg err "$TOOL_ERROR" --arg note "$TT_NOTE" '{hookSpecificOutput: {hookEventName: $ev, additionalContext: ("MCP CALL FAILED: " + $tool + " did not execute (" + $err + "). This is RECORDED and it does NOT satisfy any session requirement — the framework now distinguishes configured-but-unreachable from not-configured. Fix the server or attest the exception; do not retry silently and proceed." + $note)}}'
fi

_tt_exit
