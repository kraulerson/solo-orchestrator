#!/usr/bin/env bash
# Solo Orchestrator — SessionStart hook for test gate enforcement and MCP requirements
# Checks Phase 2 test gate state, detects configured MCP servers, initializes
# session-start enforcement requirements.
# Only outputs when something needs attention.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Parse SessionStart envelope ──────────────────────────────────
# Claude Code passes a SessionStart envelope on stdin with a `source`
# field whose value is one of:
#   "startup" — first session of the project (or a new conversation)
#   "resume"  — `claude --resume`, picking up a prior session
#   "compact" — `/compact` invocation mid-session
#   "clear"   — `/clear` invocation mid-session
#
# Pre-fix, this hook destructively overwrote .claude/tool-usage.json on
# every invocation, zeroing the calls array and the
# commits_since_last_context7 counter — re-arming the MCP gate and
# erasing in-flight Context7 / Qdrant history mid-Build-Loop on every
# /compact. Now we only do the destructive init on startup (or when the
# envelope is missing — legacy compatibility for non-Claude-Code
# invocations); the other three sources merge into the existing file.
SESSION_SOURCE="startup"
if [ ! -t 0 ]; then
  ENVELOPE=$(cat 2>/dev/null || echo "")
  if [ -n "$ENVELOPE" ] && command -v jq >/dev/null 2>&1; then
    parsed=$(echo "$ENVELOPE" | jq -r '.source // ""' 2>/dev/null || echo "")
    case "$parsed" in
      startup|resume|compact|clear) SESSION_SOURCE="$parsed" ;;
    esac
  fi
fi

# ── MCP Server Discovery ─────────────────────────────────────────
# Detect which MCP servers are configured and set up enforcement requirements.
# Known servers (set up by init.sh): context7, qdrant
# Unknown servers: anything else the user configured — flag for awareness.

QDRANT_CONFIGURED=false
CONTEXT7_CONFIGURED=false
UNKNOWN_SERVERS=""

if command -v jq &>/dev/null; then
  # `## BL-311:` THE USER FILES ARE THE ONES THIS SESSION READS. With
  # CLAUDE_CONFIG_DIR set, Claude Code keeps `.claude.json` and `settings.json`
  # inside that directory and does NOT read `~/.claude.json` — so a server
  # registered only there is not in the session, and treating it as configured
  # made it REQUIRED: every Write/Edit blocked on a tool that could not be
  # called. This hook sources nothing by design, so the rule is inline; its one
  # owner is helpers-core.sh's soif_claude_config_dir / soif_claude_json_path,
  # and this line is their sync sibling.
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then _cc_set="$CLAUDE_CONFIG_DIR/settings.json"; _cc_json="$CLAUDE_CONFIG_DIR/.claude.json"; else _cc_set="$HOME/.claude/settings.json"; _cc_json="$HOME/.claude.json"; fi   # BL-311-GATE-CONFIG
  # `## BL-356:` THE PROJECT FILES ARE THE SESSION'S TOO, read from the same root
  # as the ledger. Claude Code reads the shared .claude/settings.json from the
  # session's primary working directory and settings.local.json from the
  # repository root — the root $CLAUDE_PROJECT_DIR names — while this hook's
  # working directory follows Claude into a worktree or a subdirectory. This
  # loop's product is the LEDGER's content (`# BL-335-MERGE`,
  # `# BL-314-SESSION-PUT`): read from the working directory, a compact inside a
  # worktree found no project settings there, derived qdrant_required:false and
  # wrote it into the session's ledger, and the MCP check at the root then
  # allowed a Write with no qdrant call. The user files above are unchanged.
  # Unset, the two paths are the cwd-relative ones they always were.
  # Collect all configured MCP server names from all settings scopes
  ALL_MCP_SERVERS=""
  for settings_file in "$_cc_set" "$_cc_json" "${CLAUDE_PROJECT_DIR:+$CLAUDE_PROJECT_DIR/}.claude/settings.json" "${CLAUDE_PROJECT_DIR:+$CLAUDE_PROJECT_DIR/}.claude/settings.local.json"; do   # BL-356-LEDGER-ROOT-DERIVE
    if [ -f "$settings_file" ]; then
      SERVERS=$(jq -r '.mcpServers // {} | keys[]' "$settings_file" 2>/dev/null || true)
      if [ -n "$SERVERS" ]; then
        ALL_MCP_SERVERS="${ALL_MCP_SERVERS}${SERVERS}"$'\n'
      fi
    fi
  done

  # Deduplicate
  ALL_MCP_SERVERS=$(echo "$ALL_MCP_SERVERS" | sort -u | grep -v '^$' || true)

  # Classify each server
  while IFS= read -r server; do
    [ -z "$server" ] && continue
    case "$server" in
      context7|context7-mcp)
        CONTEXT7_CONFIGURED=true
        ;;
      qdrant|mcp-server-qdrant)
        QDRANT_CONFIGURED=true
        ;;
      *)
        # Unknown MCP server — user-configured
        UNKNOWN_SERVERS="${UNKNOWN_SERVERS}${server}, "
        ;;
    esac
  done <<< "$ALL_MCP_SERVERS"
fi

# ── Initialize / merge Tool Usage Tracking ───────────────────────
# BL-314: every write of the ledger goes through the same locked, unique-temp
# writer as track-tool-usage.sh and session-mcp-gate.sh. A `cat >` truncates
# the ledger in place, so a concurrent reader saw it empty, and the unlocked
# merge could land over a tracker's row. Without the lib (or jq) no ledger can
# be written, so a startup removes the one that is there: an inherited ledger's
# `true` flags would otherwise let the first Write through (BL-236). The gate
# then reports the ledger absent and points at verify-install.
# `## BL-356:` the session's ledger, named from the session's root: a resume,
# compact or clear fires with the working directory wherever Claude is — a
# worktree, a subdirectory — and this hook reset or merged a ledger THERE while
# the session's own, at the root, kept the last session's flags. Unset, the path
# is the cwd-relative one it always was. Same spelling as its siblings (grep
# BL-356-LEDGER-ROOT).
TOOL_USAGE="${CLAUDE_PROJECT_DIR:+$CLAUDE_PROJECT_DIR/}.claude/tool-usage.json"   # BL-356-LEDGER-ROOT-SESSION
LW_READY=0
LW_MERGE_NOTE=""
# Loaded through a trial in a subshell, as track-tool-usage.sh does, keyed on
# the functions it defines. An old or mismatched lib that loads but lacks
# _lw_put would otherwise pass, and the startup write below would fail as if
# the disk were full. On bash 3.2, under this hook's `set -e`, a lib with a
# syntax error or no read permission also ends the shell at the `.` even
# inside an `if` (bash 4.0 and later carry on), before the reset and the note.
if ( . "$SCRIPT_DIR/lib/ledger-write.sh" && command -v _lw_update && command -v _lw_put && command -v _lw_traps ) >/dev/null 2>&1; then   # BL-314-SESSION-LIB-TRIAL
  # shellcheck source=scripts/lib/ledger-write.sh
  . "$SCRIPT_DIR/lib/ledger-write.sh" && _lw_traps && LW_READY=1
fi
# `## BL-335:` A LIST THIS START CANNOT CARRY IS NAMED, AFTER THE RESET.
# When the ledger is not valid JSON, or jq or the ledger writer is missing, the
# list cannot be read as JSON, so its text is printed for the operator to add
# again; text cut from a broken file is never written back as the list. The
# order is the point: _add_snap keeps 64 KB of the ledger, starting at the
# list's key, BEFORE the reset, and _add_scan reads it AFTER, so a session
# start cancelled mid-scan has already dropped the last session's outcome
# flags. The window starts at the KEY, not at the end of the file: the tracker
# writes `last_mcp_error` after mcp_requirements, at any length, and a
# hand-edited ledger can put the list anywhere. Finding the key reads at most
# the first 16 MB (one grep pass, about 0.1 s); a key past that is not found.
# It is matched AS A KEY, followed by `:`: a string value may END in the text
# `"additional_required` (an error message), and its closing quote then makes
# the bare text match ahead of the real key.
ADD_NOTE=""; ADD_SNAP=""; ADD_WHY=""
_add_snap() {   # FILE WHY
  local off=""
  ADD_SNAP=""; ADD_WHY="$2"
  # A FIFO, a device or a link to one is no ledger, and reading it can block.
  [ -f "$1" ] || return 0   # BL-335-SNAP-REGULAR
  # pipefail off inside: grep -m1 and head -c stop early by design, and the
  # writer they leave behind then dies of SIGPIPE.
  off=$(set +o pipefail; head -c 16777216 "$1" 2>/dev/null | LC_ALL=C grep -boE -m1 '"additional_required"[[:space:]]*:' 2>/dev/null) || off=""   # BL-335-SNAP-KEY
  off=${off%%:*}
  case "$off" in ''|*[!0-9]*) return 0 ;; esac
  ADD_SNAP=$(set +o pipefail; tail -c +"$((off + 1))" "$1" 2>/dev/null | head -c 65536) || ADD_SNAP=""   # BL-335-SNAP-BOUND
}
# _add_scan — one pass over ADD_SNAP (awk, byte locale): the text inside the
# first `"additional_required": [`, up to the `]` that closes it — a `]` inside
# a quoted entry does not — with whitespace collapsed outside strings and the
# output cut at 300 bytes. A value that is not a list was never enforced and
# is not named. A list with no closing `]` in the window is named as cut off,
# never dropped in silence. Sets ADD_NOTE.
_add_scan() {
  local raw=""
  [ -n "$ADD_SNAP" ] || return 0
  raw=$(printf '%s\n' "$ADD_SNAP" | LC_ALL=C awk '
    { buf = buf $0 "\n" }
    END {
      k = "\"additional_required\""; i = index(buf, k); if (!i) exit
      s = substr(buf, i + length(k)); n = length(s); p = 1
      while (p <= n && substr(s, p, 1) ~ /[ \t\r\n]/) p++
      if (substr(s, p, 1) != ":") exit
      p++
      while (p <= n && substr(s, p, 1) ~ /[ \t\r\n]/) p++
      if (substr(s, p, 1) != "[") exit
      p++
      out = ""; instr = 0; esc = 0; sp = 0; closed = 0
      for (; p <= n && length(out) < 300; p++) {
        c = substr(s, p, 1)
        if (c ~ /[\t\r\n]/) c = " "
        if (instr) { out = out c; if (esc) esc = 0; else if (c == "\\") esc = 1; else if (c == "\"") instr = 0; continue }
        if (c == "]") { closed = 1; break }
        if (c == " ") { if (out != "" && !sp) { out = out " "; sp = 1 }; continue }
        sp = 0
        if (c == "\"") instr = 1
        out = out c
      }
      sub(/ +$/, "", out)
      if (length(out) >= 300) { closed = 1; out = out " ..." }
      if (!closed) print "CUT " out
      else if (out != "") print "ALL " out
    }') || raw=""   # BL-335-SCAN-AWK
  case "$raw" in
    "CUT "*)
      ADD_NOTE="MCP REQUIREMENTS NOTE: $TOOL_USAGE has an mcp_requirements.additional_required list that this session start could not read to its closing ] (it begins: ${raw#CUT }), and it was not carried over because $ADD_WHY. Add the whole list again."   # BL-335-CUT-NOTE
      return 0 ;;
    "ALL "*) raw=${raw#ALL } ;;
    *) return 0 ;;
  esac
  ADD_NOTE="MCP REQUIREMENTS NOTE: $TOOL_USAGE listed extra required MCP tools under mcp_requirements.additional_required ($raw), and this session start could not carry them over because $ADD_WHY. Add them to that list again."
}

if [ "$LW_READY" = "1" ] && command -v jq &>/dev/null; then
  SESSION_ID=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  # The ledger's OWN directory (`## BL-356:`): `.claude` here made a stray
  # scripts/.claude/ whenever the working directory was a subdirectory.
  mkdir -p "${TOOL_USAGE%/*}"   # BL-356-LEDGER-DIR-SESSION

  # `## BL-335:` THE OPERATOR'S EXTRA MCP REQUIREMENTS SURVIVE EVERY REWRITE.
  # mcp_requirements.additional_required is the list the MCP SERVER NOTICE below
  # tells the Orchestrator to edit, and session-mcp-gate.sh enforces it
  # (`# BL-233-ADDITIONAL-OUTCOME`). The startup heredoc and the jq-failure
  # fallback used to write `[]`, so an entry lasted until the next fresh session.
  # It is a REQUIREMENT, not a satisfaction: the startup still empties calls[]
  # and leaves out the outcome flags (BL-236, below), so a carried entry blocks
  # until its tool returns successfully in this session. Read once, here, for
  # all three writes, by jq (linear: 26 MB in 0.2 s). Only non-empty strings
  # that compile as a regex (the gate matches them with test()) are kept: one
  # that does not would refuse every Write of every session. What is dropped,
  # or lost because the ledger is not valid JSON, is said in one line.
  ADD_REQ='[]'; ADD_DROPPED=0
  if [ -s "$TOOL_USAGE" ]; then
    if ADD_READ=$(jq -rs '(if length != 1 then error("not one JSON value") else (.[0] | try .mcp_requirements.additional_required catch null) end) as $a | if $a == null then [[], 0] elif ($a | type) == "array" then [$a[] | select(type == "string" and length > 0) | select(. as $p | (try ("" | test($p)) catch null) != null)] as $k | [$k, ($a | length) - ($k | length)] else [[], 1] end | "\(.[1]) \(.[0] | tojson)"' "$TOOL_USAGE" 2>/dev/null); then   # BL-335-READ
      ADD_DROPPED=${ADD_READ%% *}
      ADD_REQ=${ADD_READ#* }
      case "$ADD_DROPPED" in ''|*[!0-9]*) ADD_DROPPED=0 ;; esac
      if [ "$ADD_DROPPED" -gt 0 ]; then
        ADD_NOTE="MCP REQUIREMENTS NOTE: $ADD_DROPPED value(s) under mcp_requirements.additional_required in $TOOL_USAGE were not tool-name patterns and were dropped. It must be a list of non-empty strings, each a regular expression jq can compile, such as [\"mcp__sentry__\"]; the valid entries were kept."   # BL-335-DROP-NOTE
      fi
    else
      _add_snap "$TOOL_USAGE" "the file is not valid JSON, so it was rewritten"   # BL-335-UNREADABLE
    fi
  fi

  if [ "$SESSION_SOURCE" != "startup" ] && [ -f "$TOOL_USAGE" ]; then
    # Merge path: preserve in-flight ledger state (calls, counters,
    # flags), refresh session_id so the boundary is visible to a
    # successor, re-derive the MCP requirements in case the user added
    # or removed servers between sessions, and write back the
    # operator's additional_required as read and checked above.
    LW_MERGE_FAILED=0
    if ! _lw_update \
        --arg sid "$SESSION_ID" \
        --argjson qreq "$QDRANT_CONFIGURED" \
        --argjson creq "$CONTEXT7_CONFIGURED" \
        --argjson add "$ADD_REQ" \
        '. as $orig |
         $orig
         | .session_id = $sid
         | .mcp_requirements.qdrant_required = $qreq
         | .mcp_requirements.context7_required = $creq
         | .mcp_requirements.additional_required = $add'; then   # BL-335-MERGE
      # If jq fails (malformed prior file, etc.), fall through to a
      # fresh write so the gate is not left wedged.
      _lw_put << TUEOF || LW_MERGE_FAILED=1   # BL-358-MERGE-PUT
{
  "session_id": "$SESSION_ID",
  "calls": [],
  "commits_since_last_context7": 0,
  "qdrant_find_called": false,
  "qdrant_store_called": false,
  "context7_called": false,
  "mcp_gate_satisfied": false,
  "mcp_requirements": {
    "qdrant_required": $QDRANT_CONFIGURED,
    "context7_required": $CONTEXT7_CONFIGURED,
    "additional_required": $ADD_REQ
  }
}
TUEOF
    fi
    # `## BL-358:` neither the merge nor the fresh write landed: the ledger's
    # lock could not be taken (stuck, its time unreadable, .claude refusing it)
    # or the write failed. Under `set -e` that write used to end this hook
    # there, before the report below, and leave the ledger as the last session
    # left it, its outcome flags included (`## BL-236:`'s class). So it is
    # emptied in place, as a failed startup reset is, the operator's extra
    # requirements are kept to be named, and the hook goes on to its report.
    if [ "$LW_MERGE_FAILED" = "1" ]; then
      _add_snap "$TOOL_USAGE" "the ledger could not be written, so it was emptied"   # BL-358-MERGE-SNAP
      if { : > "$TOOL_USAGE"; } 2>/dev/null; then   # BL-358-MERGE-FAIL-CLOSED
        LW_MERGE_NOTE="this session start could not write $TOOL_USAGE (its lock $TOOL_USAGE.lock could not be taken, or .claude refuses writes, or the disk is full), so it was emptied: no MCP result carries over from the last session, and the MCP check refuses Write and Edit until the ledger can be written. A $TOOL_USAGE.lock that is a directory, or that cannot be removed, holds every write of the ledger until it is removed."
      else
        LW_MERGE_NOTE="this session start could not write $TOOL_USAGE, nor empty it, so it may still hold the last session's MCP results. Fix the permissions on .claude and start a new session."
      fi
      echo "session-test-gate-check.sh: $LW_MERGE_NOTE" >&2   # BL-358-MERGE-SAY
    fi
  else
    # startup (or missing envelope, or file absent) — fresh init.
    #
    # BL-236: THE OMISSION BELOW IS LOAD-BEARING, and it used to be an accident.
    # This heredoc does NOT list `qdrant_find_succeeded` or
    # `context7_query_docs_succeeded`, and session-mcp-gate.sh's `_flag` reads a
    # MISSING key as false (`# BL-233-OUTCOME-QDRANT` / `# BL-233-OUTCOME-C7`).
    # That is the only thing that stops a COMMITTED .claude/tool-usage.json from
    # carrying an inherited `true` into a clone's first session and pre-satisfying
    # the MCP gate before any Write. Add either key here — at any value that can
    # be true — and you have re-opened it. T5b pins the erasure AND the gate's
    # refusal; T5c is the mutant that puts the keys back and shows the gate flip
    # to allow. Do not "complete" this object.
    LW_RESET_FAILED=0
    _lw_put << TUEOF || LW_RESET_FAILED=1   # BL-314-SESSION-PUT
{
  "session_id": "$SESSION_ID",
  "calls": [],
  "commits_since_last_context7": 0,
  "qdrant_find_called": false,
  "qdrant_store_called": false,
  "context7_called": false,
  "mcp_gate_satisfied": false,
  "mcp_requirements": {
    "qdrant_required": $QDRANT_CONFIGURED,
    "context7_required": $CONTEXT7_CONFIGURED,
    "additional_required": $ADD_REQ
  }
}
TUEOF
    # A startup whose fresh ledger cannot land (.claude unwritable, the disk
    # full) must not leave the last session's outcome flags in place: they would
    # let the first Write through with no MCP call this session (BL-236). So the
    # ledger is emptied in place, which needs no write to the directory, and the
    # gate fails closed on it; the hook says so and ends non-zero.
    if [ "$LW_RESET_FAILED" = "1" ]; then
      if { : > "$TOOL_USAGE"; } 2>/dev/null; then   # BL-314-RESET-FAIL-CLOSED
        echo "session-test-gate-check.sh: could not write a fresh $TOOL_USAGE (is .claude writable? is the disk full?), so it was emptied: no MCP result carries over from the last session, and the MCP check refuses Write and Edit until the ledger can be written." >&2
      else
        echo "session-test-gate-check.sh: could not write a fresh $TOOL_USAGE, nor empty it, so it may still hold the last session's MCP results. Fix the permissions on .claude and start a new session." >&2
      fi
      exit 1
    fi
  fi
elif [ "$SESSION_SOURCE" = "startup" ]; then
  # `## BL-335:` the removal takes the operator's additional_required with it,
  # and nothing here can write it back, so its text is kept to be named after.
  if [ "$LW_READY" = "1" ]; then ADD_WHY="jq is not installed, so the file was removed"; else ADD_WHY="the ledger writer cannot be loaded, so the file was removed"; fi   # BL-335-WHY
  _add_snap "$TOOL_USAGE" "$ADD_WHY"   # BL-335-NOJQ
  rm -f "$TOOL_USAGE"   # BL-314-NOLIB-RESET
fi
# `## BL-335:` only now, with every reset above done, is the snapshot scanned.
_add_scan   # BL-335-SCAN
# `## BL-335:` one line, and only when something was dropped or lost — a later
# start finds the list clean (or gone) and says nothing.
if [ -n "$ADD_NOTE" ]; then
  echo ""
  echo "$ADD_NOTE"   # BL-335-NOTE
fi
# Without the lib, this session's MCP calls cannot be recorded either, and the
# write above was skipped: say so, on every source, rather than pass in silence.
if [ "$LW_READY" != "1" ]; then
  echo ""
  echo "MCP LEDGER WRITER MISSING: $SCRIPT_DIR/lib/ledger-write.sh is missing or cannot be loaded (it needs lib/lock.sh beside it), so no MCP call this session can be recorded in $TOOL_USAGE, and the MCP check will refuse every Write and Edit. Restore it: bash scripts/verify-install.sh --auto-fix"   # BL-314-NOLIB-NOTE
fi
# `## BL-358:` the failed merge, said to the session as well: a hook that exits
# 0 shows its stderr to no one, and this one exits 0 so its report is read.
if [ -n "$LW_MERGE_NOTE" ]; then
  echo ""
  echo "MCP LEDGER NOT WRITTEN: $LW_MERGE_NOTE"   # BL-358-MERGE-NOTE
fi

# ── Report Unknown MCP Servers ────────────────────────────────────
if [ -n "$UNKNOWN_SERVERS" ]; then
  # Strip trailing comma+space
  UNKNOWN_SERVERS="${UNKNOWN_SERVERS%, }"
  cat << EOF

MCP SERVER NOTICE: The following MCP server(s) are configured but not recognized by the Solo Orchestrator framework: $UNKNOWN_SERVERS

Ask the Orchestrator: "I see you have [$UNKNOWN_SERVERS] configured as MCP server(s). Would you like me to use them during this session? If so, what should I use them for?"

If the Orchestrator wants a server used at session start (like Qdrant), they can add it to .claude/tool-usage.json under mcp_requirements.additional_required: a list of strings, each a regular expression matched against tool names (for example "mcp__sentry__"). Write and Edit are then blocked until a matching tool returns successfully in each fresh session. The list carries over from one session to the next; the file is git-ignored, so it holds for this checkout only.
EOF
fi

# ── Report MCP Gate Requirements ──────────────────────────────────
# `## BL-322:` S4 (dogfood run 3, finding 11): say exactly what satisfies the
# MCP check. scripts/session-mcp-gate.sh counts OUTCOMES: a qdrant-find that
# returned (an empty result included) and a Context7 query-docs that returned.
# This line used to say "blocked until you call: qdrant-find, context7"; the
# technician called resolve-library-id, which reads no documentation, and the
# first edit was refused.
if [ "$QDRANT_CONFIGURED" = true ] || [ "$CONTEXT7_CONFIGURED" = true ]; then
  echo ""
  # "check", not "gate": the messaging standard keeps gate for the check
  # between one phase and the next (S4 review round 1).
  echo "MCP CHECK ACTIVE: Write/Edit operations are blocked until each call below has returned successfully in this session:"   # BL-322-S4-GATE-HEAD
  if [ "$QDRANT_CONFIGURED" = true ]; then   # BL-322-S4-GATE-QDRANT-IF
    echo "  - qdrant-find. An empty result counts; a call that errors does not."   # BL-322-S4-GATE-QDRANT
  fi
  if [ "$CONTEXT7_CONFIGURED" = true ]; then   # BL-322-S4-GATE-C7-IF
    echo "  - Context7's query-docs (mcp__context7__query-docs), which reads the documentation. resolve-library-id alone does not count: it only finds the library ID to pass to query-docs."   # BL-322-S4-GATE-C7
  fi
  echo "Call these tools now before beginning any file modifications."
fi

PHASE_STATE=".claude/phase-state.json"
BUILD_PROGRESS=".claude/build-progress.json"

# Only relevant in Phase 2 (Construction)
if [ ! -f "$PHASE_STATE" ]; then
  exit 0
fi

if ! command -v jq &>/dev/null; then
  exit 0
fi

CURRENT_PHASE=$(jq -r '.current_phase // 0' "$PHASE_STATE" 2>/dev/null)
if [ "$CURRENT_PHASE" != "2" ]; then
  exit 0
fi

# Check build-progress.json exists
if [ ! -f "$BUILD_PROGRESS" ]; then
  echo "TEST GATE WARNING: In Phase 2 but .claude/build-progress.json is missing. Run: scripts/test-gate.sh --check-batch"
  exit 0
fi

# Read state
FEATURES_COMPLETED=$(jq -r '.features_completed | length' "$BUILD_PROGRESS" 2>/dev/null || echo "0")
case "$FEATURES_COMPLETED" in ''|*[!0-9]*) FEATURES_COMPLETED=0 ;; esac
# BL-203: `jq -r` on a MISSING key prints the literal string `null` at rc 0,
# so the `|| echo` fallbacks never fired and the -ge comparison below errored
# with `integer expression expected` — taking the else branch, i.e. failing
# OPEN. The `// default` inside jq plus the sanitizer line is the repo's
# canonical shape (lint-counter-antipattern enforces the sanitizer).
SINCE_LAST=$(jq -r '.features_since_last_test // 0' "$BUILD_PROGRESS" 2>/dev/null || echo "0")
case "$SINCE_LAST" in ''|*[!0-9]*) SINCE_LAST=0 ;; esac
INTERVAL=$(jq -r '.test_interval // 2' "$BUILD_PROGRESS" 2>/dev/null || echo "2")
case "$INTERVAL" in ''|*[!0-9]*) INTERVAL=2 ;; esac
TESTING_REQUIRED=$(jq -r '.testing_required // false' "$BUILD_PROGRESS" 2>/dev/null || echo "false")

# Check 1: Testing session is overdue
if [ "$TESTING_REQUIRED" = "true" ] || [ "$SINCE_LAST" -ge "$INTERVAL" ]; then
  cat << EOF
URGENT — TEST GATE BLOCKED. Report this to the Orchestrator IMMEDIATELY as your FIRST response.

Testing session required: $SINCE_LAST features completed since last test (interval is every $INTERVAL).
Do NOT start the next feature. Run a UAT testing session first.
Steps: scripts/test-gate.sh --check-batch
EOF
  exit 0
fi

# Check 2: Phase 2 with no features recorded — likely missed --record-feature calls
# Look for evidence of work: merged PRs, source code commits, test files
if [ "$FEATURES_COMPLETED" -eq 0 ]; then
  # Count commits on main since Phase 1→2 gate date
  PHASE2_DATE=$(jq -r '.gates.phase_1_to_2 // empty' "$PHASE_STATE" 2>/dev/null)
  COMMIT_COUNT=0
  if [ -n "$PHASE2_DATE" ]; then
    COMMIT_COUNT=$(git log --oneline --since="$PHASE2_DATE" --no-merges 2>/dev/null | wc -l | tr -d ' ')
  fi

  if [ "$COMMIT_COUNT" -gt 5 ]; then
    cat << EOF
TEST GATE WARNING: Report this to the Orchestrator as your FIRST response.

Phase 2 has $COMMIT_COUNT commits since Phase 1→2 gate ($PHASE2_DATE) but build-progress.json shows 0 features recorded.
This likely means scripts/test-gate.sh --record-feature was not called after completing features.

After each feature completion, you MUST run:
  scripts/test-gate.sh --record-feature "feature-name"

Ask the Orchestrator how many features have been completed so you can record them now.
EOF
  fi
fi

# Context Health Check reminder
PROGRESS_FILE=".claude/build-progress.json"
if [ -f "$PROGRESS_FILE" ] && command -v jq &>/dev/null; then
  health_count=$(jq '.features_since_last_health_check // 0' "$PROGRESS_FILE" 2>/dev/null)
  if [ "$health_count" -ge 3 ] 2>/dev/null; then
    echo ""
    echo -e "\033[33m[REMINDER]\033[0m Context Health Check recommended — $health_count features since last check."
    echo "  Verify PROJECT_BIBLE.md still accurately reflects the codebase."
    echo "  After checking: scripts/test-gate.sh --reset-health-check"
  fi
fi
