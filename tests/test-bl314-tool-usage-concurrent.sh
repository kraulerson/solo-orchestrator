#!/usr/bin/env bash
# tests/test-bl314-tool-usage-concurrent.sh
#
# BL-314 — concurrent writers of .claude/tool-usage.json. Every write in
# scripts/track-tool-usage.sh went `jq … > "$TOOL_USAGE.tmp" && mv`, one temp
# NAME shared by every hook invocation. Two invocations at once (two sessions,
# or subagents, on one project) truncate each other's half-written temp and the
# mv lands it: the ledger ends at 0 bytes, jq on an empty input exits 0 with no
# output, so every later write re-lands it empty, and session-mcp-gate.sh fails
# CLOSED ("requirements not met") on every Write and Edit. Found in practice on
# 22 Sep 2026.
#
# Cases:
#   C0  control: sequential invocations on a seeded ledger record every call.
#       Passes at base; it proves the fixture and the counting, not the fix.
#   C1  a concurrent burst leaves the ledger non-empty, parseable, with every
#       call row, the seeded mcp_requirements kept and the find flags set.
#   C2  a reader polling DURING the burst never sees an empty or unparseable
#       ledger.
#   C3  a concurrent burst of `git commit` events counts every commit.
#   C4  no temp or lock debris is left beside the ledger.
#   C5  a burst with NO ledger seeds it once: every call recorded, and no
#       mcp_requirements object (BL-233's recovery-seed rule still holds).
#   C6  a lock left behind by a killed writer (SIGKILL skips every trap) does
#       not stop tracking, and the concurrent writes that follow it keep the
#       ledger whole. It is run twice: a lock the one break removes, where
#       every call row lands, and a stuck one it cannot (a directory at the
#       lock's name), where every write is SKIPPED and the ledger is left
#       byte for byte — `## BL-358:`, no write goes ahead without the lock.
#   C7  a single write past a stale lock records its call and clears the lock.
#   C8  session-mcp-gate.sh writes the same ledger on every Write and Edit. A
#       concurrent burst of gate checks, alone and mixed with tracker events,
#       leaves a parseable ledger a reader never sees empty, and the next
#       Write is allowed.
#   C9  40 and 80 concurrent events lose no call row: a busy lock is waited
#       for, never broken, because staleness is the lock's AGE, not a count
#       of attempts.
#   C10 SIGTERM mid-write: the tracker (C10) and the gate (C10c) exit 143,
#       release the lock, land nothing and leave no temp. C10b pins INT as
#       measured: sent to the hook alone it is waited out, and the write
#       lands under the lock.
#   C11 SIGKILL mid-write leaves a lock and a temp. Once both are older than
#       the budget, the next event records its call and sweeps both. A fresh
#       temp, which may belong to a live writer, is not swept.
#   C12 a jq filter that prints nothing never lands an empty ledger.
#   C13 an existing 0-byte or unparseable ledger is reseeded by the next MCP
#       event, which records its call.
#   C14 a failed write (the gate on an unparseable ledger) leaves no temp.
#   C15 the sweep takes only its own `.lw.` temps: an aged .backup survives,
#       and a write never touches a neighbour named tool-usage.json.tmp.
#   C16 a lock that cannot be created (EACCES or ENOTDIR) is not contention:
#       the gate answers and the tracker finishes within 3s.
#   C17 SessionStart writes the same ledger: concurrent resumes keep every
#       tracker row, and concurrent startups are never seen half-written.
#       C17c: a startup behind a tracker holding the lock lands last, so
#       inherited successes stay erased (BL-236).
#   C5b a tracker arriving while another lands the seed waits, and appends.
#   C7a/f/u the lock wait is bounded: a lock aged past the 3 s budget, one
#       dated an hour ahead, and one whose time cannot be read (its writes are
#       then skipped, not made without the lock).
#   C18 each of the fifteen locked write sites holds the lock mid-write.
#   C19 return codes: an unlandable SessionStart ends non-zero, a failed mv
#       returns 1, and the lib-less tracker fails loud on every write (stderr
#       naming the lib and verify-install.sh --auto-fix, exit 1, nothing
#       written) while a call that writes nothing still exits 0 in silence.
#   C20 the BSD `stat -f %m` branch, under a stat that refuses `-c`.
#   C21 verify-install's row and fixer for the lib.
#   C22 .gitignore and the project template ignore the lib's temps.
#   C23 the lib-less gate's deny names the missing lib and the fix; its
#       decision is unchanged (a satisfied ledger is still allowed).
#   C24 a directory, or a symlink to one, at the ledger path is never written
#       into: _lw_put refuses it (rc 1) and a tracker event leaves it empty.
#   C25 a lib that is present but cannot be loaded (0 bytes, a syntax error,
#       one that loads but lacks _lw_put, or one whose lib/lock.sh is missing)
#       is as loud as a missing one, in the tracker, SessionStart and the gate.
#   C26 `## BL-358:` a lock that cannot be taken: every write is skipped and
#       said so on stderr, the tracker exits 1 and its agent report says the
#       call was not recorded, _lw_put lands nothing, and the MCP check denies
#       the next Write (fail closed) after a find and a query-docs that worked.
#       A resume behind it prints its report (rc 0), empties the last
#       session's ledger and says so on stderr and stdout, names its extra
#       requirement for adding again, and the next Write is denied.
#   C27 a stale lock replaced while a waiter read it is not broken: under the
#       break guard a lock is removed only if it is still the one read stale.
#       C27b: a waiter held on its re-read under the guard keeps a second one
#       out, so the stale lock stands until it goes on, and both rows land.
#   C28 a break guard held by another waiter is waited for; one held past a
#       budget is cleared once, and the stale lock is then broken. C28b: a
#       guard that cannot be cleared gives the lock up; the write is skipped.
#       C28c: the guard's clock belongs to one stale lock: a waiter that met a
#       guard on an earlier one leaves alone the guard another waiter holds on
#       the next, between its re-read and its remove, and both rows land.
#   C29 C1's, C3's and C9's bursts under a mkdir that, like uutils coreutils
#       0.10.0, reports success when its mkdir(2) fails on a directory: the
#       lock no longer asks mkdir, so every row and every commit still lands.
#
# Mutants, run against a mirror of the three hooks and their lib. Each proves
# its location: one marker site, and a diff of exactly that line.
#   M1  unique temp -> shared "$TOOL_USAGE.tmp" name; killed by C15's .tmp
#       neighbour (every write is locked now, so no burst can collide on it).
#   M2  lock never taken; killed by C1's call count and C3's commit count.
#   M4  stale lock never broken; killed by C7 (lock left, the write skipped).
#   MR  a held lock is broken whatever its age; killed by C9.
#   ME  the EXIT trap removed; killed by C10. TERM is left at its default,
#       which ends the hook with 143 and still runs the EXIT trap.
#   MF  the failure path's temp cleanup removed; killed by C14.
#   MG  the non-empty check removed; killed by C12.
#   MN  a lock that cannot be created read as contention; killed by C16.
#   MUL _lw_update back to `_lw_lock || :`, a write made without the lock;
#       killed by C26 (the stuck lock's ledger changes and the gate allows).
#   MUP _lw_put back to `_lw_lock || :`; killed by C26's put arm.
#   MSK the skip message silenced; MTX the tracker's exit 1 dropped; MRN the
#       report's not-recorded note dropped; MCL the commit write without the
#       lock: each killed by C26.
#   MBS the break without its same-lock check; killed by C27.
#   MBG the break without its guard; MGS a stale guard never cleared; MGW the
#   guard's wait restarted on every look; MGA any held guard cleared at once:
#   C28. MGC no give-up after the one clear, MGO the clear never counted: C28b.
#   MGE the guard's clock carried over to the next stale lock: C28c. MGX the
#   guard released before the re-read and the remove (the two lines
#   exchanged): C27b. MMP, MMF, MMS, MMY, MMN SessionStart's failed merge
#   ending the hook again, the ledger not emptied, the extra requirements not
#   named, the stderr and the stdout line silenced: C26's resume arm.
#   MSF the skip not flagged (C26); MV03, MV04 verify-install's lock row and
#   fixer (C21); MLL the lib loading without lib/lock.sh (C25's nolock shape);
#   MGR the guard never released after a break (C11's shape).
#   MX1 the gate's _lw_traps call removed; killed by C10c.
#   MS  the sweep glob widened back to any six characters; killed by C15.
#   MX2 the sweep's age check removed; killed as C11 would be.
#   MT  SessionStart's startup write back to `cat >`; killed by C17.
#   MX5 SessionStart's whole-ledger write takes no lock; killed by C17c.
#   MSL the seed without the lock (C5b); MBUD a 60 s budget (C7a); MFUT and
#   MUNR the future and unreadable give-ups removed (C7f, C7u); MBSD the BSD
#   stat branch dropped (C20); MW-* each of the fifteen write sites without
#   the lock (C18, its own arm); ML38, ML25, ML28 the return codes (C19);
#   MT02, MT03 the lib-less tracker exiting 0, and silent (C19); MV01, MV02
#   verify-install's row and fixer (C21); MGI each ignore file without its
#   temp line (C22); MGN the gate's missing-lib note dropped (C23); MRF a
#   failed startup reset that does not empty the ledger (C19); MD the
#   directory check dropped (C24); MLT, MLS the tracker's and SessionStart's
#   load trial back to a bare `[ -f ]` (C25). A mutant with no marker is
#   anchored on its own find text, which must occur on exactly one line.
# Not a mutant here: skipping the seed lock (# BL-314-SEED-LOCK) survived six
# C5 rounds. Every process in a burst passes the seed check before any of them
# appends, so a second seed cannot land over a first writer's row without
# pausing one process mid-seed. The lock stays because it closes that window
# by construction; the survivor is recorded on `## BL-314:`.
#
# The script under test runs as "$BASH" (the runner's interpreter), never by
# its shebang, so a 3.2 run is a 3.2 run.
# Hermetic: temp dirs only, no git, no network, no `timeout`.
# bash 3.2 compatible: no ${var,,}, no declare -A, no mapfile.

set -o pipefail
# `## BL-356:` the hooks resolve the ledger from CLAUDE_PROJECT_DIR; this suite
# drives them directly against fixture-local ledgers, so it must not inherit the
# variable from the Claude Code shell that runs it.
unset CLAUDE_PROJECT_DIR

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TRACKER="$REPO_ROOT/scripts/track-tool-usage.sh"
GATE="$REPO_ROOT/scripts/session-mcp-gate.sh"
LIB="$REPO_ROOT/scripts/lib/ledger-write.sh"
LOCKLIB="$REPO_ROOT/scripts/lib/lock.sh"
SESSION="$REPO_ROOT/scripts/session-test-gate-check.sh"
REAL_JQ="$(command -v jq)"
REAL_MKDIR="$(command -v mkdir)"
REAL_STAT="$(command -v stat)"

PASSED=0
FAILED=0
SKIPPED=0
pass()  { echo "  [PASS] $1"; PASSED=$((PASSED + 1)); }
fail_() { echo "  [FAIL] $1 — $2"; FAILED=$((FAILED + 1)); }
skip_() { echo "  [SKIP] $1 — $2"; SKIPPED=$((SKIPPED + 1)); }

TOPTMP="$(mktemp -d)"
trap 'chmod -R u+w "$TOPTMP" 2>/dev/null; rm -rf "$TOPTMP"' EXIT INT TERM
newtmp() { mktemp -d "$TOPTMP/fixXXXXXX"; }

_num() { case "$1" in ''|null|*[!0-9]*) printf '0\n' ;; *) printf '%s\n' "$1" ;; esac }
_sites() { local n; n=$(grep -c "$2\$" "$1" 2>/dev/null); _num "$n"; }
_changed_lines() { local n; n=$(diff "$1" "$2" 2>/dev/null | grep -c '^[<>]'); _num "$n"; }
_mutate() {
  MUT_FIND="$2" MUT_REPL="$3" perl -pi -e 'BEGIN{$f=$ENV{MUT_FIND};$r=$ENV{MUT_REPL}} s/\Q$f\E/$r/g' "$1"
}

if [ ! -f "$TRACKER" ] || ! command -v jq >/dev/null 2>&1; then
  echo "  [FAIL] setup — tracker or jq missing"
  echo ""
  echo "Results: 0 passed, 1 failed"
  exit 1
fi

echo "BL-314: concurrent writers of the tool-usage ledger (interpreter: $BASH, $BASH_VERSION)"

N=12
ROUNDS=3

FIND_PAYLOAD='{"tool_name":"mcp__qdrant__qdrant-find","hook_event_name":"PostToolUse","tool_response":[{"type":"text","text":"a stored memory"}]}'
COMMIT_PAYLOAD='{"tool_name":"Bash","hook_event_name":"PostToolUse","tool_input":{"command":"git commit -m x"}}'
C7Q_PAYLOAD='{"tool_name":"mcp__context7__query-docs","hook_event_name":"PostToolUse","tool_response":[{"type":"text","text":"docs"}]}'
C7R_PAYLOAD='{"tool_name":"mcp__context7__resolve-library-id","hook_event_name":"PostToolUse","tool_response":[{"type":"text","text":"/org/lib"}]}'
FAIL_PAYLOAD='{"tool_name":"mcp__qdrant__qdrant-find","hook_event_name":"PostToolUseFailure","error":"Error calling tool: connection refused"}'
INT_PAYLOAD='{"tool_name":"mcp__qdrant__qdrant-find","hook_event_name":"PostToolUseFailure","is_interrupt":true,"error":"interrupted"}'
STORE_PAYLOAD='{"tool_name":"mcp__qdrant__qdrant-store","hook_event_name":"PostToolUse","tool_response":[{"type":"text","text":"stored"}]}'
REAL_CAT="$(command -v cat)"

_seed() {
  mkdir -p "$1/.claude"
  cat > "$1/.claude/tool-usage.json" << 'EOF'
{
  "session_id": "bl314",
  "calls": [],
  "commits_since_last_context7": 0,
  "qdrant_find_called": false,
  "qdrant_find_succeeded": false,
  "mcp_requirements": {"qdrant_required": true, "context7_required": true}
}
EOF
}

_run_one() {  # DIR TRACKER PAYLOAD
  ( cd "$1" && printf '%s' "$3" | "$BASH" "$2" --event PostToolUse >/dev/null 2>&1 )
}

# _burst DIR TRACKER PAYLOAD COUNT — COUNT invocations at once, then wait.
_burst() {
  local i=0 pids=""
  while [ "$i" -lt "$4" ]; do
    _run_one "$1" "$2" "$3" &
    pids="$pids $!"
    i=$((i + 1))
  done
  # shellcheck disable=SC2086
  wait $pids
}

# _reader_start DIR — polls the ledger until DIR/.stop exists; one line in
# DIR/.bad per sighting of an empty or unparseable ledger.
_reader_start() {
  (
    L="$1/.claude/tool-usage.json"
    while [ ! -f "$1/.stop" ]; do
      if [ -f "$L" ]; then
        if [ ! -s "$L" ] || ! jq -e 'type == "object"' "$L" >/dev/null 2>&1; then
          echo bad >> "$1/.bad"
        fi
      fi
    done
  ) &
  READER_PID=$!
}
_reader_stop() { touch "$1/.stop"; wait "$READER_PID" 2>/dev/null; }

_calls()   { _num "$(jq -r '.calls | length' "$1/.claude/tool-usage.json" 2>/dev/null)"; }
_parses()  { [ -s "$1/.claude/tool-usage.json" ] && jq -e 'type == "object"' "$1/.claude/tool-usage.json" >/dev/null 2>&1; }
_bad()     { if [ -f "$1/.bad" ]; then _num "$(wc -l < "$1/.bad" | tr -d ' ')"; else printf '0\n'; fi; }
_debris()  { ls -a "$1/.claude" | grep -v -x -e '.' -e '..' -e 'tool-usage.json' | tr '\n' ' '; }

# _gate_one DIR GATE — one Write check; prints the gate's stdout (empty = allow).
_gate_one() { ( cd "$1" && "$BASH" "$2" < /dev/null 2>/dev/null ); }

# _seed_satisfied DIR — a ledger on which the gate allows.
_seed_satisfied() {
  mkdir -p "$1/.claude"
  cat > "$1/.claude/tool-usage.json" << 'EOF'
{
  "session_id": "bl314",
  "calls": [],
  "commits_since_last_context7": 0,
  "qdrant_find_succeeded": true,
  "context7_query_docs_succeeded": true,
  "mcp_gate_satisfied": false,
  "mcp_requirements": {"qdrant_required": true, "context7_required": true}
}
EOF
}

# _backdate PATH… — make each path older than any lock budget.
_backdate() { touch -t 202001010000 "$@" 2>/dev/null; }

# _await FILE — wait up to 10s for FILE to exist.
_await() {
  local i=0
  while [ ! -e "$1" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ -e "$1" ]
}

# _mk_jq_shim DIR — a jq that, on a filter containing $SHIM_ON only, reads the
# ledger at once, then stalls 2s before emitting, marking DIR/started before
# the stall and DIR/done after the output is written. Reading first is what a
# slow writer looks like: it has already taken the ledger it will replace.
_mk_jq_shim() {
  cat > "$1/jq" << 'EOF'
#!/bin/sh
case "$*" in
  *"$SHIM_ON"*)
    "$REAL_JQ" "$@" > "$SHIM_DIR/out.$$"; rc=$?
    : > "$SHIM_DIR/started"; sleep 2
    cat "$SHIM_DIR/out.$$"; : > "$SHIM_DIR/done"; exit "$rc" ;;
esac
exec "$REAL_JQ" "$@"
EOF
  chmod +x "$1/jq"
}

# _signal_round SCRIPT SIGNAL STALL_ON [satisfied] — one hook run stalled
# inside the write whose filter contains STALL_ON, then SIGNAL to that hook's
# pid alone. A background job of a non-interactive shell starts with INT
# ignored, so perl restores INT's default before exec; the pid is unchanged.
# Sets R_RC R_LOCK R_DEBRIS R_CALLS R_SAT R_DIR.
_signal_round() {
  local d sh pid
  d=$(newtmp)
  if [ "${4:-}" = "satisfied" ]; then _seed_satisfied "$d"; else _seed "$d"; fi
  sh="$d/.shim"; mkdir -p "$sh"; _mk_jq_shim "$sh"
  printf '%s' "$FIND_PAYLOAD" > "$d/.payload"
  ( cd "$d" && PATH="$sh:$PATH" SHIM_DIR="$sh" SHIM_ON="$3" REAL_JQ="$REAL_JQ" \
      exec perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$BASH" "$1" --event PostToolUse < "$d/.payload" > /dev/null 2>&1 ) &
  pid=$!
  _await "$sh/started"
  kill "-$2" "$pid" 2>/dev/null
  { wait "$pid"; R_RC=$?; } 2>/dev/null
  _await "$sh/done"
  if [ -e "$d/.claude/tool-usage.json.lock" ]; then R_LOCK=held; else R_LOCK=cleared; fi
  R_DEBRIS=$(_debris "$d")
  R_CALLS=$(_calls "$d")
  R_SAT=$(jq -r '.mcp_gate_satisfied' "$d/.claude/tool-usage.json" 2>/dev/null)
  R_DIR="$d"
}

# _timed SECS DIR STDIN CMD… — run CMD in DIR. R_HUNG=1 if it is still running
# after SECS, and it is then killed, so a hang fails the case instead of the
# suite. R_OUT is its stdout.
# R_SECS is the command's own wall-clock time, read from perl's clock when it
# exits, so it does not stretch with the polling loop under load.
_timed() {
  local lim=$(( $1 * 10 )) dir="$2" in="$3" i=0 base sub t0
  base="$TOPTMP/timed-$RANDOM$RANDOM"
  shift 3
  t0=$(perl -MTime::HiRes=time -e 'printf "%.2f", time')
  ( cd "$dir" && { "$@" < "$in" > "$base.out" 2>/dev/null & echo "$!" > "$base.pid"; wait "$!"; }
    perl -MTime::HiRes=time -e 'printf "%.2f\n", time' > "$base.end"; : > "$base.done" ) 2>/dev/null &
  sub=$!
  while [ ! -e "$base.done" ] && [ "$i" -lt "$lim" ]; do sleep 0.1; i=$((i + 1)); done
  if [ -e "$base.done" ]; then
    R_HUNG=0
    R_SECS=$(perl -e 'printf "%.2f", $ARGV[1] - $ARGV[0]' "$t0" "$(cat "$base.end")")
  else
    R_HUNG=1
    R_SECS=""
    kill -KILL "$(cat "$base.pid" 2>/dev/null)" 2>/dev/null
  fi
  { wait "$sub"; } 2>/dev/null
  R_OUT=$(cat "$base.out" 2>/dev/null)
}

# _session_hook DIR SOURCE HOOK — one SessionStart run with a private HOME and
# no MCP servers configured.
_session_hook() {
  mkdir -p "$1/home"
  ( cd "$1" && printf '{"hook_event_name":"SessionStart","source":"%s"}' "$2" \
      | env HOME="$1/home" "$BASH" "$3" > /dev/null 2>&1 )
}

# _age PATH SECONDS — set PATH's mtime to now minus SECONDS (negative: ahead).
_age() { perl -e 'my $t = time - $ARGV[1]; utime($t, $t, $ARGV[0]) or exit 1' "$1" "$2"; }

# _mk_cat_shim DIR — a cat that stalls 2s when its stdin is the tracker's seed
# (it carries "session_id": null), marking DIR/started first. Any other use of
# cat passes straight through.
_mk_cat_shim() {
  cat > "$1/cat" << 'EOF'
#!/bin/sh
[ "$#" -gt 0 ] && exec "$REAL_CAT" "$@"
data=$("$REAL_CAT")
case "$data" in *'"session_id": null'*) : > "$SHIM_DIR/started"; sleep 2 ;; esac
printf '%s\n' "$data"
EOF
  chmod +x "$1/cat"
}

# _mk_stat_shim DIR MODE — a stat for DIR. MODE=bsd refuses GNU's `-c` and
# answers BSD's `-f %m` (through /usr/bin/stat where it is BSD's, through perl
# elsewhere), so the lib's fallback branch runs on every host. MODE=broken
# fails every call, so no lock's time can be read.
_mk_stat_shim() {
  if [ "$2" = "broken" ]; then
    printf '#!/bin/sh\nexit 1\n' > "$1/stat"
  else
    cat > "$1/stat" << 'EOF'
#!/bin/sh
[ "$1" = "-c" ] && exit 1
if [ "$1" = "-f" ] && [ "$2" = "%m" ] && [ "$#" -eq 3 ]; then
  if [ "$(uname)" = "Darwin" ] && [ -x /usr/bin/stat ]; then exec /usr/bin/stat -f %m "$3"; fi
  exec perl -e 'my @s = stat($ARGV[0]) or exit 1; print $s[9], "\n"' "$3"
fi
exit 1
EOF
  fi
  chmod +x "$1/stat"
}

# _run_ev DIR SCRIPT PAYLOAD EVENT [PATH_PREFIX] — one hook run with the event
# argument its payload names. Sets R_RC.
_run_ev() {
  ( cd "$1" && printf '%s' "$3" | PATH="${5:+$5:}$PATH" "$BASH" "$2" --event "$4" > /dev/null 2>&1 )
  R_RC=$?
}

# _site_race A_SCRIPT B_TRACKER PAYLOAD EVENT STALL_ON SEED [state-dir] — hook
# A reads the ledger and stalls inside the one write whose filter contains
# STALL_ON; meanwhile B, a plain find event, runs to completion. If A holds the
# lock for that write, B waits and both land. If A does not, A's write lands
# the ledger it read before B's row, and B's row is lost. SEED is none,
# satisfied or plain; state-dir makes process-state.json a directory, so the
# durable record fails. Sets R_SEEN (A reached that write) and R_CALLS.
_site_race() {
  local d sh apid
  d=$(newtmp)
  case "$6" in
    none) mkdir -p "$d/.claude" ;;
    satisfied) _seed_satisfied "$d" ;;
    *) _seed "$d" ;;
  esac
  [ "${7:-}" = "state-dir" ] && mkdir -p "$d/.claude/process-state.json"
  sh="$d/.shim"; mkdir -p "$sh"; _mk_jq_shim "$sh"
  printf '%s' "$3" > "$d/.payload"
  ( cd "$d" && PATH="$sh:$PATH" SHIM_DIR="$sh" SHIM_ON="$5" REAL_JQ="$REAL_JQ" \
      "$BASH" "$1" --event "$4" < "$d/.payload" > /dev/null 2>&1 ) &
  apid=$!
  if _await "$sh/started"; then R_SEEN=1; else R_SEEN=0; fi
  _run_one "$d" "$2" "$FIND_PAYLOAD"
  { wait "$apid"; } 2>/dev/null
  R_CALLS=$(_calls "$d")
}

# ── C0: control ─────────────────────────────────────────────────────────────
D=$(newtmp); _seed "$D"
i=0; while [ "$i" -lt "$N" ]; do _run_one "$D" "$TRACKER" "$FIND_PAYLOAD"; i=$((i + 1)); done
c0=$(_calls "$D")
if _parses "$D" && [ "$c0" = "$N" ]; then
  pass "C0: control, $N sequential invocations record $c0 call rows on a parseable ledger"
else
  fail_ "C0" "sequential run recorded $c0 of $N; the fixture is broken, so no other case means anything"
fi

# ── C1, C2, C4: the concurrent burst ────────────────────────────────────────
# _concurrent_round TRACKER — sets R_CALLS R_PARSES R_REQ R_FLAG R_BAD R_DEBRIS.
_concurrent_round() {
  local d; d=$(newtmp); _seed "$d"
  _reader_start "$d"
  _burst "$d" "$1" "$FIND_PAYLOAD" "$N"
  _reader_stop "$d"
  R_CALLS=$(_calls "$d")
  if _parses "$d"; then R_PARSES=1; else R_PARSES=0; fi
  R_REQ=$(jq -r '.mcp_requirements.qdrant_required // "absent"' "$d/.claude/tool-usage.json" 2>/dev/null)
  R_FLAG=$(jq -r '.qdrant_find_succeeded' "$d/.claude/tool-usage.json" 2>/dev/null)
  R_BAD=$(_bad "$d")
  R_DEBRIS=$(_debris "$d")
}

c1_fail=""; c2_fail=""; c4_fail=""
r=1
while [ "$r" -le "$ROUNDS" ]; do
  _concurrent_round "$TRACKER"
  if [ "$R_PARSES" != "1" ] || [ "$R_CALLS" != "$N" ] || [ "$R_REQ" != "true" ] || [ "$R_FLAG" != "true" ]; then
    c1_fail="$c1_fail round $r: parses=$R_PARSES calls=$R_CALLS/$N qdrant_required=$R_REQ find_succeeded=$R_FLAG;"
  fi
  [ "$R_BAD" != "0" ] && c2_fail="$c2_fail round $r: $R_BAD bad sightings;"
  [ -n "$R_DEBRIS" ] && c4_fail="$c4_fail round $r: $R_DEBRIS;"
  r=$((r + 1))
done
if [ -z "$c1_fail" ]; then
  pass "C1: $ROUNDS rounds of $N concurrent qdrant-find events each leave a parseable ledger with all $N call rows, mcp_requirements kept, find flags set"
else
  fail_ "C1" "$c1_fail"
fi
if [ -z "$c2_fail" ]; then
  pass "C2: a reader polling through every burst never saw an empty or unparseable ledger"
else
  fail_ "C2" "$c2_fail"
fi
if [ -z "$c4_fail" ]; then
  pass "C4: no temp or lock debris beside the ledger after any burst"
else
  fail_ "C4" "$c4_fail"
fi

# ── C3: concurrent commit counter ───────────────────────────────────────────
_commit_round() {  # TRACKER — sets R_COMMITS R_PARSES
  local d; d=$(newtmp); _seed "$d"
  _burst "$d" "$1" "$COMMIT_PAYLOAD" "$N"
  R_COMMITS=$(_num "$(jq -r '.commits_since_last_context7' "$d/.claude/tool-usage.json" 2>/dev/null)")
  if _parses "$d"; then R_PARSES=1; else R_PARSES=0; fi
}
c3_fail=""
r=1
while [ "$r" -le "$ROUNDS" ]; do
  _commit_round "$TRACKER"
  if [ "$R_PARSES" != "1" ] || [ "$R_COMMITS" != "$N" ]; then
    c3_fail="$c3_fail round $r: parses=$R_PARSES commits=$R_COMMITS/$N;"
  fi
  r=$((r + 1))
done
if [ -z "$c3_fail" ]; then
  pass "C3: $ROUNDS rounds of $N concurrent git-commit events each count exactly $N"
else
  fail_ "C3" "$c3_fail"
fi

# ── C5: concurrent seeding from no ledger ───────────────────────────────────
_seed_round() {  # TRACKER — sets R_CALLS R_PARSES R_REQ
  local d; d=$(newtmp)
  _burst "$d" "$1" "$FIND_PAYLOAD" "$N"
  R_CALLS=$(_calls "$d")
  if _parses "$d"; then R_PARSES=1; else R_PARSES=0; fi
  R_REQ=$(jq -r 'has("mcp_requirements")' "$d/.claude/tool-usage.json" 2>/dev/null)
}
c5_fail=""
r=1
while [ "$r" -le "$ROUNDS" ]; do
  _seed_round "$TRACKER"
  if [ "$R_PARSES" != "1" ] || [ "$R_CALLS" != "$N" ] || [ "$R_REQ" != "false" ]; then
    c5_fail="$c5_fail round $r: parses=$R_PARSES calls=$R_CALLS/$N has_requirements=$R_REQ;"
  fi
  r=$((r + 1))
done
if [ -z "$c5_fail" ]; then
  pass "C5: $ROUNDS rounds of $N concurrent events with no ledger each seed it once, record all $N calls, and seed no mcp_requirements"
else
  fail_ "C5" "$c5_fail"
fi

# ── C6: a burst behind a stale lock ─────────────────────────────────────────
# With STUCK=stuck a DIRECTORY holds the lock's name, so `rm -f` cannot remove
# it: the one break fails, and every write is then skipped (`## BL-358:`), so
# the ledger stays byte for byte what it was. It used to go ahead unlocked.
_stale_round() {  # TRACKER [STUCK] — sets R_PARSES R_BAD R_CALLS R_SAME
  local d before; d=$(newtmp); _seed "$d"
  if [ "${2:-}" = "stuck" ]; then mkdir "$d/.claude/tool-usage.json.lock"; else : > "$d/.claude/tool-usage.json.lock"; fi
  _backdate "$d/.claude/tool-usage.json.lock"
  before=$(cat "$d/.claude/tool-usage.json")
  _reader_start "$d"
  _burst "$d" "$1" "$FIND_PAYLOAD" "$N"
  _reader_stop "$d"
  if _parses "$d"; then R_PARSES=1; else R_PARSES=0; fi
  R_BAD=$(_bad "$d")
  R_CALLS=$(_calls "$d")
  if [ "$(cat "$d/.claude/tool-usage.json")" = "$before" ]; then R_SAME=1; else R_SAME=0; fi
}
c6_fail=""
for c6_mode in breakable stuck; do
  r=1
  while [ "$r" -le "$ROUNDS" ]; do
    _stale_round "$TRACKER" "$c6_mode"
    if [ "$c6_mode" = "breakable" ]; then
      if [ "$R_PARSES" != "1" ] || [ "$R_BAD" != "0" ] || [ "$R_CALLS" != "$N" ]; then
        c6_fail="$c6_fail breakable round $r: parses=$R_PARSES bad=$R_BAD calls=$R_CALLS/$N;"
      fi
    elif [ "$R_PARSES" != "1" ] || [ "$R_BAD" != "0" ] || [ "$R_SAME" != "1" ]; then
      c6_fail="$c6_fail stuck round $r: parses=$R_PARSES bad=$R_BAD unchanged=$R_SAME calls=$R_CALLS (want 0: nothing written without the lock);"
    fi
    r=$((r + 1))
  done
done
if [ -z "$c6_fail" ]; then
  pass "C6: behind a stale lock the one break removes, $ROUNDS rounds of $N concurrent events each record all $N rows; behind one it cannot remove, every write is skipped and the ledger is left byte for byte, parseable throughout"
else
  fail_ "C6" "$c6_fail"
fi

# ── C7: one write past a stale lock ─────────────────────────────────────────
_single_stale() {  # TRACKER — sets R_CALLS R_LOCK
  local d; d=$(newtmp); _seed "$d"
  : > "$d/.claude/tool-usage.json.lock"
  _run_one "$d" "$1" "$FIND_PAYLOAD"
  R_CALLS=$(_calls "$d")
  if [ -e "$d/.claude/tool-usage.json.lock" ]; then R_LOCK=held; else R_LOCK=cleared; fi
}
_single_stale "$TRACKER"
if [ "$R_CALLS" = "1" ] && [ "$R_LOCK" = "cleared" ]; then
  pass "C7: one event past a stale lock records its call and clears the lock"
else
  fail_ "C7" "calls=$R_CALLS (want 1), lock=$R_LOCK (want cleared)"
fi

# ── C8: the gate's own writes ───────────────────────────────────────────────
# _gate_round GATE TRACKER MIXED — 12 concurrent gate checks (plus 12 find
# events when MIXED=1) on a satisfied ledger, then one more check. Sets
# R_PARSES R_BAD R_NEXT R_CALLS.
_gate_round() {
  local d i=0 pids=""
  d=$(newtmp); _seed_satisfied "$d"
  _reader_start "$d"
  while [ "$i" -lt "$N" ]; do
    _gate_one "$d" "$1" > /dev/null &
    pids="$pids $!"
    if [ "$3" = "1" ]; then _run_one "$d" "$2" "$FIND_PAYLOAD" & pids="$pids $!"; fi
    i=$((i + 1))
  done
  # shellcheck disable=SC2086
  wait $pids
  _reader_stop "$d"
  if _parses "$d"; then R_PARSES=1; else R_PARSES=0; fi
  R_BAD=$(_bad "$d")
  R_CALLS=$(_calls "$d")
  if [ -z "$(_gate_one "$d" "$1")" ]; then R_NEXT=allow; else R_NEXT=deny; fi
}
c8_fail=""
for mixed in 0 1; do
  r=1
  while [ "$r" -le "$ROUNDS" ]; do
    _gate_round "$GATE" "$TRACKER" "$mixed"
    want_calls=0; [ "$mixed" = "1" ] && want_calls=$N
    if [ "$R_PARSES" != "1" ] || [ "$R_BAD" != "0" ] || [ "$R_NEXT" != "allow" ] || [ "$R_CALLS" != "$want_calls" ]; then
      c8_fail="$c8_fail mixed=$mixed round $r: parses=$R_PARSES bad=$R_BAD next_write=$R_NEXT calls=$R_CALLS/$want_calls;"
    fi
    r=$((r + 1))
  done
done
if [ -z "$c8_fail" ]; then
  pass "C8: $N concurrent gate checks, alone and mixed with $N find events, keep the ledger whole and the next Write allowed ($ROUNDS rounds each)"
else
  fail_ "C8" "$c8_fail"
fi

# ── C9: a busy lock is waited for, not stolen ───────────────────────────────
# _wide_round TRACKER COUNT — sets R_CALLS R_PARSES.
_wide_round() {
  local d; d=$(newtmp); _seed "$d"
  _burst "$d" "$1" "$FIND_PAYLOAD" "$2"
  R_CALLS=$(_calls "$d")
  if _parses "$d"; then R_PARSES=1; else R_PARSES=0; fi
}
c9_fail=""
for wide in 40 80; do
  _wide_round "$TRACKER" "$wide"
  if [ "$R_PARSES" != "1" ] || [ "$R_CALLS" != "$wide" ]; then
    c9_fail="$c9_fail N=$wide: parses=$R_PARSES calls=$R_CALLS/$wide;"
  fi
done
if [ -z "$c9_fail" ]; then
  pass "C9: 40 and 80 concurrent find events record every call row"
else
  fail_ "C9" "$c9_fail"
fi

# ── C10: signals mid-write ──────────────────────────────────────────────────
_signal_round "$TRACKER" TERM '.calls +='
if [ "$R_RC" = "143" ] && [ "$R_LOCK" = "cleared" ] && [ -z "$R_DEBRIS" ] && [ "$R_CALLS" = "0" ]; then
  pass "C10: SIGTERM inside the tracker's write exits 143, releases the lock, lands nothing, leaves no temp"
else
  fail_ "C10" "rc=$R_RC (want 143) lock=$R_LOCK debris=[$R_DEBRIS] calls=$R_CALLS (want 0)"
fi

# C10b pins what INT actually does: bash defers it until the foreground jq
# exits, jq never received it, so the hook carries on and the write lands
# whole under the lock. Measured, not designed; it passes at round two's head.
_signal_round "$TRACKER" INT '.calls +='
if [ "$R_RC" = "0" ] && [ "$R_LOCK" = "cleared" ] && [ -z "$R_DEBRIS" ] && [ "$R_CALLS" = "1" ]; then
  pass "C10b: SIGINT to the tracker alone is waited out: rc=0, the write lands, the lock is released, no temp"
else
  fail_ "C10b" "rc=$R_RC (want 0) lock=$R_LOCK debris=[$R_DEBRIS] calls=$R_CALLS (want 1)"
fi

# The stall is on the WRITE's filter; `.mcp_gate_satisfied` alone also
# matches the gate's earlier read, which holds no lock.
_signal_round "$GATE" TERM '.mcp_gate_satisfied = true' satisfied
if [ "$R_RC" = "143" ] && [ "$R_LOCK" = "cleared" ] && [ -z "$R_DEBRIS" ] && [ "$R_SAT" = "false" ]; then
  pass "C10c: SIGTERM inside the gate's write exits 143, releases the lock, lands nothing, leaves no temp"
else
  fail_ "C10c" "rc=$R_RC (want 143) lock=$R_LOCK debris=[$R_DEBRIS] mcp_gate_satisfied=$R_SAT (want false)"
fi

# ── C11: SIGKILL mid-write, then recovery ───────────────────────────────────
_signal_round "$TRACKER" KILL '.calls +='
c11_left="lock=$R_LOCK debris=[$R_DEBRIS]"
# shellcheck disable=SC2046
_backdate "$R_DIR/.claude/tool-usage.json.lock" $(ls -d "$R_DIR"/.claude/tool-usage.json.* 2>/dev/null)
: > "$R_DIR/.claude/tool-usage.json.lw.LIVE01"
_run_one "$R_DIR" "$TRACKER" "$FIND_PAYLOAD"
c11_calls=$(_calls "$R_DIR"); c11_debris=$(_debris "$R_DIR")
if [ "$c11_calls" = "1" ] && [ "$c11_debris" = "tool-usage.json.lw.LIVE01 " ]; then
  pass "C11: after SIGKILL ($c11_left) the next event records its call and sweeps the aged lock and temp, and keeps a fresh one"
else
  fail_ "C11" "after SIGKILL ($c11_left): calls=$c11_calls (want 1) debris=[$c11_debris] (want only the fresh tool-usage.json.lw.LIVE01)"
fi

# ── C12: a filter that prints nothing lands nothing ─────────────────────────
# The probe write after it is the control: it proves the lib loaded and writes,
# so "unchanged" cannot pass because nothing ran at all.
_empty_filter() {  # LIB — sets R_SAME R_PROBE R_DEBRIS
  local d before
  d=$(newtmp); _seed "$d"
  before=$(cat "$d/.claude/tool-usage.json")
  ( cd "$d" && LW_LIB="$1" "$BASH" -c 'TOOL_USAGE=.claude/tool-usage.json; . "$LW_LIB"; _lw_update empty' ) > /dev/null 2>&1
  if [ "$(cat "$d/.claude/tool-usage.json")" = "$before" ]; then R_SAME=1; else R_SAME=0; fi
  R_DEBRIS=$(_debris "$d")
  ( cd "$d" && LW_LIB="$1" "$BASH" -c 'TOOL_USAGE=.claude/tool-usage.json; . "$LW_LIB"; _lw_update ".probe = 1"' ) > /dev/null 2>&1
  R_PROBE=$(jq -r '.probe' "$d/.claude/tool-usage.json" 2>/dev/null)
}
_empty_filter "$LIB"
if [ "$R_SAME" = "1" ] && [ -z "$R_DEBRIS" ] && [ "$R_PROBE" = "1" ]; then
  pass "C12: a jq filter with no output leaves the ledger as it was, and no temp; a real filter then lands"
else
  fail_ "C12" "ledger unchanged=$R_SAME (want 1) debris=[$R_DEBRIS] probe=$R_PROBE (want 1, proves the lib wrote)"
fi

# ── C13: an empty or unparseable ledger is reseeded ─────────────────────────
c13_fail=""
for bad_ledger in empty garbage; do
  d=$(newtmp); mkdir -p "$d/.claude"
  if [ "$bad_ledger" = "empty" ]; then : > "$d/.claude/tool-usage.json"; else printf '{"calls": [' > "$d/.claude/tool-usage.json"; fi
  _run_one "$d" "$TRACKER" "$FIND_PAYLOAD"
  c13_calls=$(_calls "$d")
  c13_req=$(jq -r 'has("mcp_requirements")' "$d/.claude/tool-usage.json" 2>/dev/null)
  c13_ok=$(jq -r '.qdrant_find_succeeded' "$d/.claude/tool-usage.json" 2>/dev/null)
  if ! _parses "$d" || [ "$c13_calls" != "1" ] || [ "$c13_req" != "false" ] || [ "$c13_ok" != "true" ]; then
    c13_fail="$c13_fail $bad_ledger: calls=$c13_calls has_requirements=$c13_req find_succeeded=$c13_ok;"
  fi
done
if [ -z "$c13_fail" ]; then
  pass "C13: a 0-byte and an unparseable ledger are each reseeded by the next event, which records its call and seeds no mcp_requirements"
else
  fail_ "C13" "$c13_fail"
fi

# ── C14: a failed write leaves no temp ──────────────────────────────────────
_failed_write() {  # GATE — sets R_DEBRIS R_OUT
  local d; d=$(newtmp); mkdir -p "$d/.claude"
  printf '{"calls": [' > "$d/.claude/tool-usage.json"
  R_OUT=$(_gate_one "$d" "$1")
  R_DEBRIS=$(_debris "$d")
}
_failed_write "$GATE"
if [ -n "$R_OUT" ] && [ -z "$R_DEBRIS" ]; then
  pass "C14: the gate on an unparseable ledger denies, and its failed write leaves no temp"
else
  fail_ "C14" "gate output bytes=${#R_OUT} (want a deny) debris=[$R_DEBRIS] (want none)"
fi

# ── C15: the sweep takes only its own temps ─────────────────────────────────
# A neighbour named tool-usage.json.tmp is the old shared temp name: a writer
# that wrote through that name would land it as the ledger, or mv it away.
_sweep_neighbours() {  # TRACKER — sets R_LEFT
  local d; d=$(newtmp); _seed "$d"
  : > "$d/.claude/tool-usage.json.backup"
  : > "$d/.claude/tool-usage.json.bak"
  printf 'a user file\n' > "$d/.claude/tool-usage.json.tmp"
  : > "$d/.claude/tool-usage.json.lw.AGED01"
  _backdate "$d/.claude/tool-usage.json.backup" "$d/.claude/tool-usage.json.bak" "$d/.claude/tool-usage.json.tmp" "$d/.claude/tool-usage.json.lw.AGED01"
  _run_one "$d" "$1" "$FIND_PAYLOAD"
  R_LEFT=$(_debris "$d")
  [ "$(cat "$d/.claude/tool-usage.json.tmp" 2>/dev/null)" = "a user file" ] || R_LEFT="$R_LEFT(the .tmp neighbour was written)"
}
C15_LEFT="tool-usage.json.backup tool-usage.json.bak tool-usage.json.tmp "
_sweep_neighbours "$TRACKER"
if [ "$R_LEFT" = "$C15_LEFT" ]; then
  pass "C15: an aged tool-usage.json.backup, .bak and .tmp survive the sweep untouched, and an aged .lw. temp does not"
else
  fail_ "C15" "left=[$R_LEFT] (want [$C15_LEFT])"
fi

# ── C16: the lock cannot be created at all ──────────────────────────────────
# A failed take with nothing at the lock's name is not contention. EACCES (a
# 0555 .claude) and ENOTDIR (.claude is a file): the hook must give up the lock
# at once and finish, the gate with its deny text. A read-only mount (EROFS)
# and a full disk (ENOSPC) cannot be made in a test; they take the same path as
# EACCES, since the lock file never appears.
c16_fail=""; c16_skip=""
c16_shape() {  # LABEL WANT(deny|allow|exit) SCRIPT SEED(unsatisfied|satisfied|file) — adds to c16_fail
  local d; d=$(newtmp)
  case "$4" in
    unsatisfied) _seed "$d" ;;
    satisfied) _seed_satisfied "$d" ;;
    file) : > "$d/.claude" ;;
  esac
  if [ "$4" != "file" ]; then
    chmod 555 "$d/.claude"
    if ( : > "$d/.claude/.probe" ) 2>/dev/null; then
      rm -f "$d/.claude/.probe"; chmod 755 "$d/.claude"
      c16_skip="$c16_skip $1"
      return
    fi
  fi
  printf '%s' "$FIND_PAYLOAD" > "$d/.payload"
  _timed 10 "$d" "$d/.payload" "$BASH" "$3" --event PostToolUse
  [ -d "$d/.claude" ] && chmod 755 "$d/.claude"
  # "At once" means inside one lock budget: without this arm the lock loop
  # would still give up, but only after the budget, on every write.
  if [ "$R_HUNG" = "1" ]; then
    c16_fail="$c16_fail $1: still running after 10s;"
  elif ! perl -e 'exit($ARGV[0] < 3 ? 0 : 1)' "$R_SECS"; then
    c16_fail="$c16_fail $1: took ${R_SECS}s (want under the 3 s budget);"
  elif [ "$2" = "deny" ] && ! printf '%s' "$R_OUT" | grep '"permissionDecision": "deny"' >/dev/null; then
    c16_fail="$c16_fail $1: no deny (stdout bytes=${#R_OUT});"
  elif [ "$2" = "allow" ] && [ -n "$R_OUT" ]; then
    c16_fail="$c16_fail $1: stdout bytes=${#R_OUT} (want none, an allow);"
  fi
}
c16_shape "gate/EACCES/unsatisfied" deny  "$GATE"    unsatisfied
c16_shape "gate/EACCES/satisfied"   allow "$GATE"    satisfied
c16_shape "tracker/EACCES"          exit  "$TRACKER" unsatisfied
c16_shape "tracker/ENOTDIR"         exit  "$TRACKER" file
if [ -n "$c16_skip" ]; then
  skip_ "C16" "a 0555 directory is still writable here (running as root?), so EACCES cannot be made:$c16_skip"
fi
if [ -n "$c16_fail" ]; then
  fail_ "C16" "$c16_fail"
elif [ -z "$c16_skip" ]; then
  pass "C16: with .claude unwritable (EACCES) or not a directory (ENOTDIR), the gate denies or allows and the tracker finishes, each in under the 3 s budget"
fi

# ── C17: SessionStart writes the same ledger ────────────────────────────────
# _session_round HOOK TRACKER SOURCE COUNT — COUNT SessionStart runs at once,
# plus COUNT find events when SOURCE is resume. Sets R_PARSES R_BAD R_CALLS.
_session_round() {
  local d i=0 pids=""
  d=$(newtmp); _seed "$d"
  _reader_start "$d"
  while [ "$i" -lt "$4" ]; do
    _session_hook "$d" "$3" "$1" &
    pids="$pids $!"
    if [ "$3" = "resume" ]; then _run_one "$d" "$2" "$FIND_PAYLOAD" & pids="$pids $!"; fi
    i=$((i + 1))
  done
  # shellcheck disable=SC2086
  wait $pids
  _reader_stop "$d"
  if _parses "$d"; then R_PARSES=1; else R_PARSES=0; fi
  R_BAD=$(_bad "$d")
  R_CALLS=$(_calls "$d")
}
c17_fail=""
r=1
while [ "$r" -le "$ROUNDS" ]; do
  _session_round "$SESSION" "$TRACKER" resume "$N"
  if [ "$R_PARSES" != "1" ] || [ "$R_BAD" != "0" ] || [ "$R_CALLS" != "$N" ]; then
    c17_fail="$c17_fail resume round $r: parses=$R_PARSES bad=$R_BAD calls=$R_CALLS/$N;"
  fi
  _session_round "$SESSION" "$TRACKER" startup "$N"
  if [ "$R_PARSES" != "1" ] || [ "$R_BAD" != "0" ]; then
    c17_fail="$c17_fail startup round $r: parses=$R_PARSES bad=$R_BAD;"
  fi
  r=$((r + 1))
done
if [ -z "$c17_fail" ]; then
  pass "C17: $N concurrent SessionStart resumes mixed with $N find events keep every call row, and $N concurrent startups are never seen half-written ($ROUNDS rounds each)"
else
  fail_ "C17" "$c17_fail"
fi

# C17c: a startup must win over a tracker already part-way through a write.
# The ledger carries inherited successes (BL-236's clone case). A tracker
# reads it and stalls holding the lock; a startup then runs. Locked, the
# startup waits and lands last, so the inheritance is erased. If the startup
# write took no lock, the tracker's mv would land last and bring it back.
# The tracker's event is a `git commit`: its one write carries the whole
# ledger forward and earns no MCP success of its own.
_startup_race() {  # HOOK TRACKER — sets R_Q R_C R_COMMITS
  local d sh tpid
  d=$(newtmp); _seed_satisfied "$d"
  sh="$d/.shim"; mkdir -p "$sh"; _mk_jq_shim "$sh"
  printf '%s' "$COMMIT_PAYLOAD" > "$d/.payload"
  ( cd "$d" && PATH="$sh:$PATH" SHIM_DIR="$sh" SHIM_ON='.commits_since_last_context7 = ' REAL_JQ="$REAL_JQ" \
      "$BASH" "$2" --event PostToolUse < "$d/.payload" > /dev/null 2>&1 ) &
  tpid=$!
  _await "$sh/started"
  _session_hook "$d" startup "$1"
  { wait "$tpid"; } 2>/dev/null
  R_Q=$(jq -r '.qdrant_find_succeeded // false' "$d/.claude/tool-usage.json" 2>/dev/null)
  R_C=$(jq -r '.context7_query_docs_succeeded // false' "$d/.claude/tool-usage.json" 2>/dev/null)
  R_COMMITS=$(jq -r '.commits_since_last_context7' "$d/.claude/tool-usage.json" 2>/dev/null)
}
_startup_race "$SESSION" "$TRACKER"
if [ "$R_Q" = "false" ] && [ "$R_C" = "false" ]; then
  pass "C17c: a startup behind a tracker holding the lock lands last, so inherited successes stay erased (commits=$R_COMMITS)"
else
  fail_ "C17c" "qdrant_find_succeeded=$R_Q context7_query_docs_succeeded=$R_C (both want false): the tracker's write landed over the startup reset"
fi

# ── C5b: the seed is written under the lock ─────────────────────────────────
# Tracker A stalls while landing the seed, holding the seed lock. Tracker B
# then runs. Locked, B waits, finds A's seed and appends to it: two rows. If
# A's seed took no lock, B would seed and append first, and A's seed would
# then land over B's row: one row.
_seed_race() {  # TRACKER — sets R_SEEN R_CALLS
  local d sh apid
  d=$(newtmp); mkdir -p "$d/.claude"
  sh="$d/.shim"; mkdir -p "$sh"; _mk_cat_shim "$sh"
  printf '%s' "$FIND_PAYLOAD" > "$d/.payload"
  ( cd "$d" && PATH="$sh:$PATH" SHIM_DIR="$sh" REAL_CAT="$REAL_CAT" \
      "$BASH" "$1" --event PostToolUse < "$d/.payload" > /dev/null 2>&1 ) &
  apid=$!
  if _await "$sh/started"; then R_SEEN=1; else R_SEEN=0; fi
  _run_one "$d" "$1" "$FIND_PAYLOAD"
  { wait "$apid"; } 2>/dev/null
  R_CALLS=$(_calls "$d")
}
_seed_race "$TRACKER"
if [ "$R_SEEN" = "1" ] && [ "$R_CALLS" = "2" ]; then
  pass "C5b: a tracker that arrives while another is landing the seed waits for it and appends: 2 rows"
else
  fail_ "C5b" "stalled_in_seed=$R_SEEN (want 1) calls=$R_CALLS (want 2)"
fi

# ── C7a, C7f, C7u: the lock wait is bounded ────────────────────────────────
# _one_bounded DIR SCRIPT SECS [PATH_PREFIX] — one find event, killed if it runs
# past SECS. Sets R_HUNG R_CALLS R_LOCK.
_one_bounded() {
  printf '%s' "$FIND_PAYLOAD" > "$1/.payload"
  _timed "$3" "$1" "$1/.payload" env PATH="${4:+$4:}$PATH" "$BASH" "$2" --event PostToolUse
  R_CALLS=$(_calls "$1")
  if [ -e "$1/.claude/tool-usage.json.lock" ]; then R_LOCK=held; else R_LOCK=cleared; fi
}

# C7a: a lock 2 s past the 3 s budget is stale now, not in a minute.
_budget_round() {  # TRACKER
  local d; d=$(newtmp); _seed "$d"
  : > "$d/.claude/tool-usage.json.lock"; _age "$d/.claude/tool-usage.json.lock" 5
  _one_bounded "$d" "$1" 3
}
_budget_round "$TRACKER"
if [ "$R_HUNG" = "0" ] && [ "$R_CALLS" = "1" ] && [ "$R_LOCK" = "cleared" ]; then
  pass "C7a: a lock aged 5 s is broken at once: the call lands and the lock is cleared within 3 s"
else
  fail_ "C7a" "hung=$R_HUNG calls=$R_CALLS (want 1) lock=$R_LOCK (want cleared): the 3 s budget is not what breaks it"
fi

# C7f: a lock dated an hour ahead (a clock stepped back after a SIGKILL-left
# lock) is stale too; the tracker and the gate each finish.
_future_round() {  # TRACKER GATE
  local d; d=$(newtmp); _seed "$d"
  : > "$d/.claude/tool-usage.json.lock"; _age "$d/.claude/tool-usage.json.lock" -3600
  _one_bounded "$d" "$1" 10
  R_T_HUNG=$R_HUNG; R_T_CALLS=$R_CALLS
  d=$(newtmp); _seed "$d"
  : > "$d/.claude/tool-usage.json.lock"; _age "$d/.claude/tool-usage.json.lock" -3600
  _timed 10 "$d" /dev/null "$BASH" "$2"
  R_G_HUNG=$R_HUNG; R_G_OUT=$R_OUT
}
_future_round "$TRACKER" "$GATE"
if [ "$R_T_HUNG" = "0" ] && [ "$R_T_CALLS" = "1" ] && [ "$R_G_HUNG" = "0" ] \
   && printf '%s' "$R_G_OUT" | grep '"permissionDecision": "deny"' > /dev/null; then
  pass "C7f: behind a lock dated an hour ahead, the tracker records its call and the gate denies, each within 10 s"
else
  fail_ "C7f" "tracker hung=$R_T_HUNG calls=$R_T_CALLS (want 0, 1); gate hung=$R_G_HUNG stdout bytes=${#R_G_OUT} (want 0 and a deny)"
fi

# C7u: a lock whose time cannot be read is waited on for one budget per write,
# not for ever. A find event makes three locked writes, so 20 s bounds it. Each
# write is then skipped (`## BL-358:`), so no call lands; it used to go ahead
# without the lock.
_unreadable_round() {  # TRACKER
  local d sh; d=$(newtmp); _seed "$d"
  : > "$d/.claude/tool-usage.json.lock"
  sh="$d/.shim"; mkdir -p "$sh"; _mk_stat_shim "$sh" broken
  _one_bounded "$d" "$1" 20 "$sh"
}
_unreadable_round "$TRACKER"
if [ "$R_HUNG" = "0" ] && [ "$R_CALLS" = "0" ] && [ "$R_LOCK" = "held" ]; then
  pass "C7u: behind a lock whose time cannot be read, the tracker finishes within 20 s and writes nothing without the lock (calls=0, the lock untouched)"
else
  fail_ "C7u" "hung=$R_HUNG (want 0) calls=$R_CALLS (want 0) lock=$R_LOCK (want held)"
fi

# ── C18: every locked write site takes the lock ─────────────────────────────
# One arm per site: the tracker's thirteen and the gate's two. Each arm stalls
# hook A inside that one write and races a find event against it (see
# _site_race). An arm is vacuous unless A reached the write, so seen=1 is part
# of the pass.
C18_ARMS="
del|none||$FIND_PAYLOAD|PostToolUse|del(.mcp_requirements)|2|tracker
row|plain||$FIND_PAYLOAD|PostToolUse|.calls +=|2|tracker
error|plain||$FAIL_PAYLOAD|PostToolUseFailure|.last_mcp_error = \$err|2|tracker
c7-called|plain||$C7Q_PAYLOAD|PostToolUse|.context7_called = true|2|tracker
c7-query|plain||$C7Q_PAYLOAD|PostToolUse|.context7_query_docs_succeeded = true|2|tracker
c7-resolve|plain||$C7R_PAYLOAD|PostToolUse|.context7_resolve_only_count = |2|tracker
find-called|plain||$FIND_PAYLOAD|PostToolUse|.qdrant_find_called = true|2|tracker
find-ok|plain||$FIND_PAYLOAD|PostToolUse|.qdrant_find_succeeded = true|2|tracker
find-interrupted|plain||$INT_PAYLOAD|PostToolUseFailure|.qdrant_find_interrupted = |2|tracker
find-failed|plain||$FAIL_PAYLOAD|PostToolUseFailure|.qdrant_find_failed = |2|tracker
store-called|plain||$STORE_PAYLOAD|PostToolUse|.qdrant_store_called = true|2|tracker
store-ok|plain||$STORE_PAYLOAD|PostToolUse|.qdrant_store_succeeded = true|2|tracker
store-record-failed|plain|state-dir|$STORE_PAYLOAD|PostToolUse|.qdrant_store_record_failed = |2|tracker
gate-allow|satisfied||-|-|.mcp_gate_satisfied = true|1|gate
gate-deny|plain||-|-|.mcp_gate_satisfied = false|1|gate
"
# _c18_arm SCRIPTS_DIR LABEL — run one arm against SCRIPTS_DIR's hooks. Sets
# R_ARM_OK and R_ARM_MSG.
_c18_arm() {
  local line seed extra payload event stall want who a
  line=$(printf '%s\n' "$C18_ARMS" | grep "^$2|")
  IFS='|' read -r _ seed extra payload event stall want who << EOF
$line
EOF
  if [ "$who" = "gate" ]; then a="$1/session-mcp-gate.sh"; else a="$1/track-tool-usage.sh"; fi
  _site_race "$a" "$1/track-tool-usage.sh" "$payload" "$event" "$stall" "$seed" "$extra"
  if [ "$R_SEEN" = "1" ] && [ "$R_CALLS" = "$want" ]; then R_ARM_OK=1; else R_ARM_OK=0; fi
  R_ARM_MSG="$2: seen=$R_SEEN calls=$R_CALLS/$want"
}
c18_fail=""; c18_n=0
for arm in $(printf '%s\n' "$C18_ARMS" | cut -d'|' -f1); do
  _c18_arm "$REPO_ROOT/scripts" "$arm"
  c18_n=$((c18_n + 1))
  [ "$R_ARM_OK" = "1" ] || c18_fail="$c18_fail $R_ARM_MSG;"
done
if [ -z "$c18_fail" ]; then
  pass "C18: each of $c18_n locked write sites, stalled mid-write, holds the lock: a racing find event waits and its row survives"
else
  fail_ "C18" "$c18_fail"
fi

# ── C19: the return codes the entry states ──────────────────────────────────
# C19a/b: a SessionStart whose ledger write cannot land (.claude at 0555). The
# startup ends non-zero, and carries last session's successes and configured
# servers: the failed reset must empty the ledger, say so on stderr, and leave
# the next Write DENIED. The resume (`## BL-358:`) finishes with rc 0 so its
# report is read, and says on stderr that the ledger was emptied; C26's resume
# arm pins its flags and the deny. C19c: the tracker without the lib fails
# loud on every write: an MCP call with no ledger, an MCP call on a ledger,
# and a commit on a ledger each exit 1 with a stderr line naming the lib and
# `verify-install.sh --auto-fix`, and write nothing. A call that writes nothing
# (Read) still exits 0 with no output: the hook fires after every tool call.
# C19d: a failed mv is a failed write: rc 1, the ledger unchanged, no temp.
# C19e: so is a failed mktemp under a lock that was taken: _lw_put returns 1.
# _unlandable_round SESSION_HOOK — sets R_UNL_FAIL and R_UNL_SKIP.
_unlandable_round() {
  local src d rc gate_out err
  R_UNL_FAIL=""; R_UNL_SKIP=""
  for src in startup resume; do
    d=$(newtmp); mkdir -p "$d/home"
    if [ "$src" = "startup" ]; then _seed_satisfied "$d"; else _seed "$d"; fi
    # Servers configured project-locally, so a fresh ledger that DID land would
    # require both outcomes and deny: an allow can only come from old flags.
    printf '%s\n' '{"mcpServers": {"qdrant": {"command": "uvx"}, "context7": {"command": "npx"}}}' > "$d/.claude/settings.local.json"
    chmod 555 "$d/.claude"
    if ( : > "$d/.claude/.probe" ) 2>/dev/null; then
      rm -f "$d/.claude/.probe"; chmod 755 "$d/.claude"; R_UNL_SKIP="$R_UNL_SKIP $src"; continue
    fi
    printf '{"hook_event_name":"SessionStart","source":"%s"}' "$src" > "$d/.envelope"
    _timed 10 "$d" "$d/.envelope" env HOME="$d/home" "$BASH" "$1"
    rc=hung; err=""; gate_out=""
    if [ "$R_HUNG" = "0" ]; then
      ( cd "$d" && env HOME="$d/home" "$BASH" "$1" < "$d/.envelope" > /dev/null 2> "$d/.err" ); rc=$?
      err=$(cat "$d/.err" 2>/dev/null)
    fi
    [ "$src" = "startup" ] && gate_out=$(_gate_one "$d" "$GATE")
    chmod 755 "$d/.claude"
    if [ "$src" = "startup" ]; then
      if [ "$R_HUNG" = "1" ] || [ "$rc" = "0" ]; then R_UNL_FAIL="$R_UNL_FAIL $src: hung=$R_HUNG rc=$rc (want non-zero);"; fi
    else
      # `## BL-358:` a resume whose merge cannot land empties the ledger, says
      # so, and finishes with rc 0, so the session still reads its report
      # (C26's resume arm pins the rest).
      if [ "$R_HUNG" = "1" ] || [ "$rc" != "0" ]; then R_UNL_FAIL="$R_UNL_FAIL $src: hung=$R_HUNG rc=$rc (want 0);"; fi
      case "$err" in
        *"so it was emptied"*) ;;
        *) R_UNL_FAIL="$R_UNL_FAIL resume: stderr does not say the ledger was emptied [$err];" ;;
      esac
    fi
    if [ "$src" = "startup" ]; then
      case "$gate_out" in
        *'"permissionDecision": "deny"'*) ;;
        *) R_UNL_FAIL="$R_UNL_FAIL startup: next Write ALLOWED (gate stdout bytes=${#gate_out}) after a failed reset;" ;;
      esac
      case "$err" in
        *"could not write a fresh"*) ;;
        *) R_UNL_FAIL="$R_UNL_FAIL startup: stderr does not say the reset failed [$err];" ;;
      esac
    fi
  done
}
_unlandable_round "$SESSION"
c19_fail="$R_UNL_FAIL"; c19_skip="$R_UNL_SKIP"
READ_PAYLOAD='{"tool_name":"Read","hook_event_name":"PostToolUse","tool_input":{"file_path":"x"}}'
# _nolib_ev DIR TRACKER PAYLOAD — one event; sets R_RC and R_ERR (its stderr).
_nolib_ev() {
  ( cd "$1" && printf '%s' "$3" | "$BASH" "$2" --event PostToolUse > /dev/null 2> "$1/.err" )
  R_RC=$?
  R_ERR=$(cat "$1/.err" 2>/dev/null); rm -f "$1/.err"
}
_says_nolib() {  # TEXT
  case "$1" in *"lib/ledger-write.sh is missing"*) ;; *) return 1 ;; esac
  case "$1" in *"verify-install.sh --auto-fix"*) return 0 ;; esac
  return 1
}
_nolib_round() {  # TRACKER — sets R_NOLIB to every arm that did not hold
  local d m before
  R_NOLIB=""
  m="$(newtmp)/scripts"; mkdir -p "$m"; cp "$1" "$m/track-tool-usage.sh"
  d=$(newtmp)
  _nolib_ev "$d" "$m/track-tool-usage.sh" "$FIND_PAYLOAD"
  if [ "$R_RC" = "0" ] || [ -e "$d/.claude/tool-usage.json" ] || ! _says_nolib "$R_ERR"; then
    R_NOLIB="$R_NOLIB find/no-ledger: rc=$R_RC ledger=$([ -e "$d/.claude/tool-usage.json" ] && echo written || echo none) stderr=[$R_ERR];"
  fi
  for arm in find commit; do
    d=$(newtmp); _seed "$d"; before=$(cat "$d/.claude/tool-usage.json")
    if [ "$arm" = "find" ]; then _nolib_ev "$d" "$m/track-tool-usage.sh" "$FIND_PAYLOAD"
    else _nolib_ev "$d" "$m/track-tool-usage.sh" "$COMMIT_PAYLOAD"; fi
    if [ "$R_RC" = "0" ] || [ "$(cat "$d/.claude/tool-usage.json")" != "$before" ] || ! _says_nolib "$R_ERR"; then
      R_NOLIB="$R_NOLIB $arm/ledger: rc=$R_RC stderr=[$R_ERR];"
    fi
  done
  d=$(newtmp); _seed "$d"; before=$(cat "$d/.claude/tool-usage.json")
  _nolib_ev "$d" "$m/track-tool-usage.sh" "$READ_PAYLOAD"
  if [ "$R_RC" != "0" ] || [ -n "$R_ERR" ] || [ "$(cat "$d/.claude/tool-usage.json")" != "$before" ]; then
    R_NOLIB="$R_NOLIB read/ledger: rc=$R_RC stderr=[$R_ERR] (want 0, none);"
  fi
}
_nolib_round "$TRACKER"
[ -z "$R_NOLIB" ] || c19_fail="$c19_fail no-lib tracker:$R_NOLIB"
_mv_fail_round() {  # LIB — sets R_RC R_SAME R_DEBRIS
  local d sh before; d=$(newtmp); _seed "$d"
  sh="$d/.shim"; mkdir -p "$sh"; printf '#!/bin/sh\nexit 1\n' > "$sh/mv"; chmod +x "$sh/mv"
  before=$(cat "$d/.claude/tool-usage.json")
  ( cd "$d" && PATH="$sh:$PATH" LW_LIB="$1" "$BASH" -c 'TOOL_USAGE=.claude/tool-usage.json; . "$LW_LIB"; _lw_update ".probe = 1"' ) > /dev/null 2>&1
  R_RC=$?
  if [ "$(cat "$d/.claude/tool-usage.json")" = "$before" ]; then R_SAME=1; else R_SAME=0; fi
  R_DEBRIS=$(ls -A "$d/.claude" | grep -v -x -e 'tool-usage.json' | tr '\n' ' ')
}
_mv_fail_round "$LIB"
[ "$R_RC" = "1" ] && [ "$R_SAME" = "1" ] && [ -z "$R_DEBRIS" ] || c19_fail="$c19_fail mv fails: rc=$R_RC unchanged=$R_SAME debris=[$R_DEBRIS] (want 1, 1, none);"
# C19e: a mktemp that fails, under a lock that was taken, is a failed write.
# `## BL-358:` an unwritable .claude now stops the write at the lock, before
# mktemp, so C19a/b no longer reach this return code; a mktemp that fails does.
_mktemp_fail_round() {  # LIB — _lw_put with a mktemp that fails; sets R_RC R_SAME
  local d sh before; d=$(newtmp); _seed "$d"
  sh="$d/.shim"; mkdir -p "$sh"; printf '#!/bin/sh\nexit 1\n' > "$sh/mktemp"; chmod +x "$sh/mktemp"
  before=$(cat "$d/.claude/tool-usage.json")
  ( cd "$d" && printf '{"a": 1}\n' | PATH="$sh:$PATH" LW_LIB="$1" "$BASH" -c 'TOOL_USAGE=.claude/tool-usage.json; . "$LW_LIB"; _lw_put' ) > /dev/null 2>&1
  R_RC=$?
  if [ "$(cat "$d/.claude/tool-usage.json")" = "$before" ]; then R_SAME=1; else R_SAME=0; fi
}
_mktemp_fail_round "$LIB"
[ "$R_RC" = "1" ] && [ "$R_SAME" = "1" ] || c19_fail="$c19_fail mktemp fails: rc=$R_RC unchanged=$R_SAME (want 1, 1);"
[ -n "$c19_skip" ] && skip_ "C19a/b" "a 0555 directory stays writable here (root?):$c19_skip"
if [ -z "$c19_fail" ]; then
  pass "C19: an unlandable startup write ends non-zero, and the failed reset empties the ledger, says so, and leaves the next Write denied; an unlandable resume says it emptied the ledger and finishes rc 0; the lib-less tracker exits 1 naming the lib and verify-install.sh --auto-fix on every write and writes nothing, and exits 0 in silence on a call that writes nothing; a failed mv returns 1 and leaves no temp; a failed mktemp makes _lw_put return 1"
else
  fail_ "C19" "$c19_fail"
fi

# ── C20: the BSD stat branch ────────────────────────────────────────────────
# GNU coreutils' stat is first on many macOS PATHs and is the only stat on
# Linux, so `stat -f %m` never ran. Under a shim that refuses `-c`, a stale lock
# is still read, broken and cleared, and an aged temp is still swept.
_bsd_round() {  # TRACKER — sets R_OK R_MSG
  local d sh; d=$(newtmp); _seed "$d"
  sh="$d/.shim"; mkdir -p "$sh"; _mk_stat_shim "$sh" bsd
  : > "$d/.claude/tool-usage.json.lock"; _age "$d/.claude/tool-usage.json.lock" 5
  : > "$d/.claude/tool-usage.json.lw.AGED01"; _age "$d/.claude/tool-usage.json.lw.AGED01" 60
  _one_bounded "$d" "$1" 3 "$sh"
  R_MSG="hung=$R_HUNG calls=$R_CALLS lock=$R_LOCK left=[$(_debris "$d")]"
  if [ "$R_HUNG" = "0" ] && [ "$R_CALLS" = "1" ] && [ "$R_LOCK" = "cleared" ] && [ -z "$(_debris "$d")" ]; then R_OK=1; else R_OK=0; fi
}
_bsd_round "$TRACKER"
if [ "$(uname)" = "Darwin" ]; then c20_via="/usr/bin/stat -f %m"; else c20_via="perl, BSD semantics"; fi
if [ "$R_OK" = "1" ]; then
  pass "C20: with only BSD's stat (via $c20_via), a lock aged 5 s is broken and cleared and an aged temp is swept, within 3 s"
else
  fail_ "C20" "via $c20_via: $R_MSG (want 0, 1, cleared, none left)"
fi

# ── C21: verify-install's row and fixer for the lib ─────────────────────────
_vi_round() {  # VERIFY_INSTALL LIBSRC_ROOT — sets R_ROW R_FIXED R_LROW R_LFIXED
  local d p h b fixer
  d=$(newtmp); p="$d/proj"; h="$d/home"; b="$d/bin"
  mkdir -p "$p/.claude" "$p/scripts/lib" "$h/.claude" "$h/.claude-dev-framework/.git" "$b"
  printf '#!/bin/sh\nexit 0\n' > "$b/claude"; chmod +x "$b/claude"
  printf '{"source_dir":"%s"}\n' "$2" > "$p/.claude/orchestrator-source.json"
  # To a file, not a pipe: verify-install exits 1 when it finds issues, and
  # under pipefail that would read a printed row as absent.
  ( cd "$p" && HOME="$h" PATH="$b:$PATH" "$BASH" "$1" --check-only > "$d/vi.txt" 2>&1 )
  if grep -F 'ledger-write lib missing (auto-fixable)' "$d/vi.txt" > /dev/null; then R_ROW=1; else R_ROW=0; fi
  fixer=$(grep '^fix_lib_copy_ledger-write()' "$1")
  ( cd "$p" && FIXER="$fixer" SOURCE_DIR="$2" "$BASH" -c 'has_source() { return 0; }; eval "$FIXER"; fix_lib_copy_ledger-write' ) > /dev/null 2>&1
  if cmp -s "$p/scripts/lib/ledger-write.sh" "$2/scripts/lib/ledger-write.sh"; then R_FIXED=1; else R_FIXED=0; fi
  # `## BL-358:` the lock the lib refuses to load without.
  if grep -F 'lock lib missing (auto-fixable)' "$d/vi.txt" > /dev/null; then R_LROW=1; else R_LROW=0; fi
  fixer=$(grep '^fix_lib_copy_lock()' "$1")
  ( cd "$p" && FIXER="$fixer" SOURCE_DIR="$2" "$BASH" -c 'has_source() { return 0; }; eval "$FIXER"; fix_lib_copy_lock' ) > /dev/null 2>&1
  if cmp -s "$p/scripts/lib/lock.sh" "$2/scripts/lib/lock.sh"; then R_LFIXED=1; else R_LFIXED=0; fi
}
_vi_round "$REPO_ROOT/scripts/verify-install.sh" "$REPO_ROOT"
if [ "$R_ROW" = "1" ] && [ "$R_FIXED" = "1" ] && [ "$R_LROW" = "1" ] && [ "$R_LFIXED" = "1" ]; then
  pass "C21: verify-install --check-only reports 'ledger-write lib missing (auto-fixable)' and 'lock lib missing (auto-fixable)', and fix_lib_copy_ledger-write and fix_lib_copy_lock restore each byte for byte"
else
  fail_ "C21" "ledger-write row=$R_ROW fixed=$R_FIXED, lock row=$R_LROW fixed=$R_LFIXED (want 1 each)"
fi

# ── C22: a temp a SIGKILL leaves is ignored ─────────────────────────────────
# It holds a full copy of the ledger until the next sweep, so `git add -A` must
# not take it. Asserted with git check-ignore, against this repo's .gitignore and
# the template a generated project gets.
c22_fail=""
for gi in "$REPO_ROOT/.gitignore" "$REPO_ROOT/templates/generated/gitignore-base.tmpl"; do
  d=$(newtmp)
  ( cd "$d" && git init -q ) > /dev/null 2>&1
  cp "$gi" "$d/.gitignore"
  ( cd "$d" && git check-ignore -q .claude/tool-usage.json.lw.AbC123 ) || c22_fail="$c22_fail ${gi#"$REPO_ROOT"/}: temp not ignored;"
  ( cd "$d" && git check-ignore -q .claude/tool-usage.json ) || c22_fail="$c22_fail ${gi#"$REPO_ROOT"/}: ledger not ignored;"
  ( cd "$d" && git check-ignore -q .claude/tool-usage.json.backup ) && c22_fail="$c22_fail ${gi#"$REPO_ROOT"/}: a .backup is ignored too;"
  # `## BL-358:` the lock files; the phase-gate and audit writers never break a
  # stale one, so a committed lock would hold every clone's writers.
  for lk in tool-usage.json.lock tool-usage.json.lock.break process-state.json.lock phase-state.json.lock bypass-audit.json.lock; do
    ( cd "$d" && git check-ignore -q ".claude/$lk" ) || c22_fail="$c22_fail ${gi#"$REPO_ROOT"/}: $lk not ignored;"
  done
done
if [ -z "$c22_fail" ]; then
  pass "C22: .gitignore and the generated-project template ignore the lib's .lw. temps, the ledger and lib/lock.sh's five lock files, and not a user's .backup"
else
  fail_ "C22" "$c22_fail"
fi

# ── C23: the gate without the lib says so ───────────────────────────────────
# Without the lib the tracker records no call, so no call can satisfy the
# check. The deny must name the lib and the command that restores it, or the
# operator sees "requirements not met" after every successful call. The lib's
# absence must not change a decision: a satisfied ledger is still allowed.
_gate_nolib() {  # GATE — sets R_NOTE R_CTL R_SAT_OUT
  local d m; m="$(newtmp)/scripts"; mkdir -p "$m"; cp "$1" "$m/session-mcp-gate.sh"
  d=$(newtmp); _seed "$d"
  if _says_nolib "$(_gate_one "$d" "$m/session-mcp-gate.sh")"; then R_NOTE=1; else R_NOTE=0; fi
  if _says_nolib "$(_gate_one "$d" "$GATE")"; then R_CTL=1; else R_CTL=0; fi
  d=$(newtmp); _seed_satisfied "$d"
  R_SAT_OUT=$(_gate_one "$d" "$m/session-mcp-gate.sh")
}
_gate_nolib "$GATE"
if [ "$R_NOTE" = "1" ] && [ "$R_CTL" = "0" ] && [ -z "$R_SAT_OUT" ]; then
  pass "C23: the lib-less gate's deny names lib/ledger-write.sh and verify-install.sh --auto-fix (the gate with its lib does not), and a satisfied ledger is still allowed"
else
  fail_ "C23" "lib-less deny names it=$R_NOTE (want 1) with-lib deny names it=$R_CTL (want 0) lib-less satisfied stdout bytes=${#R_SAT_OUT} (want 0, an allow)"
fi

# ── C24: a directory at the ledger path is never written into ───────────────
# mv onto a directory drops the temp INSIDE it, and through a symlink that is
# outside .claude. _lw_land refuses a directory, so nothing lands anywhere.
_files_in() { _num "$(ls -A "$1" 2>/dev/null | wc -l | tr -d ' ')"; }
_put_at() {  # DIR LIB — _lw_put of a small object; sets R_RC
  ( cd "$1" && printf '{"a": 1}\n' | LW_LIB="$2" "$BASH" -c 'TOOL_USAGE=.claude/tool-usage.json; . "$LW_LIB"; _lw_put' ) > /dev/null 2>&1
  R_RC=$?
}
_ledger_dir_round() {  # LIB TRACKER — sets R_DIR to every arm that did not hold
  local d o n
  R_DIR=""
  d=$(newtmp); mkdir -p "$d/.claude/tool-usage.json"
  _put_at "$d" "$1"; n=$(_files_in "$d/.claude/tool-usage.json")
  { [ "$R_RC" = "1" ] && [ "$n" = "0" ]; } || R_DIR="$R_DIR put/dir: rc=$R_RC files=$n;"
  d=$(newtmp); mkdir -p "$d/.claude/tool-usage.json"
  _run_one "$d" "$2" "$FIND_PAYLOAD"; n=$(_files_in "$d/.claude/tool-usage.json")
  [ "$n" = "0" ] || R_DIR="$R_DIR tracker/dir: files=$n;"
  d=$(newtmp); o=$(newtmp); mkdir -p "$d/.claude"; ln -s "$o" "$d/.claude/tool-usage.json"
  _put_at "$d" "$1"
  _run_one "$d" "$2" "$FIND_PAYLOAD"; n=$(_files_in "$o")
  { [ "$R_RC" = "1" ] && [ "$n" = "0" ]; } || R_DIR="$R_DIR symlink-to-dir: put rc=$R_RC, files outside .claude=$n;"
}
_ledger_dir_round "$LIB" "$TRACKER"
if [ -z "$R_DIR" ]; then
  pass "C24: a directory, or a symlink to one, at the ledger path: _lw_put returns 1 and a find event leaves it empty (0 files, none outside .claude)"
else
  fail_ "C24" "$R_DIR"
fi

# ── C25: a lib that is present but cannot be loaded ─────────────────────────
# A 0-byte lib defines nothing. One with a syntax error ends a `set -e` shell
# at the `.` on bash 3.2 (rc 2, even inside an `if`); bash 4.0 and later carry
# on with the `.` failed (measured, bash:3.2 through bash:5.2 images). One that
# loads but lacks _lw_put (an old or mismatched lib) passes a bare `[ -f ]` and
# the `.` on every version, and SessionStart's startup write then fails. Each
# must be as loud as a missing lib: the tracker exits 1 naming it, SessionStart
# says so and still erases inherited successes, the gate's deny names it. The
# third shape is what makes MLS discriminate on bash 4.0 and later. The fourth,
# `## BL-358:`, is a whole lib with no lib/lock.sh beside it: it defines
# nothing rather than write without the lock.
_badlib_round() {  # SCRIPTS_DIR [LIBFILE] — sets R_BAD25 to every arm that did not hold
  local shape m d before out rc
  R_BAD25=""
  for shape in empty syntax incomplete nolock; do
    m="$(newtmp)/scripts"; mkdir -p "$m/lib"
    cp "$1/track-tool-usage.sh" "$1/session-mcp-gate.sh" "$1/session-test-gate-check.sh" "$m/"
    [ "$shape" = "nolock" ] || cp "$LOCKLIB" "$m/lib/"
    case "$shape" in
      empty)  : > "$m/lib/ledger-write.sh" ;;
      syntax) { printf 'if then\n'; cat "$LIB"; } > "$m/lib/ledger-write.sh" ;;
      nolock) cp "${2:-$LIB}" "$m/lib/ledger-write.sh" ;;
      incomplete)
        awk '/^_lw_put\(\) \{$/ { print "_lw_put_gone() {"; next } { print }' "$LIB" > "$m/lib/ledger-write.sh"
        if [ "$(_changed_lines "$LIB" "$m/lib/ledger-write.sh")" != "2" ] || ! "$BASH" -n "$m/lib/ledger-write.sh" 2>/dev/null; then
          R_BAD25="$R_BAD25 incomplete: the lib without _lw_put was not built;"; continue
        fi ;;
    esac
    d=$(newtmp); _seed "$d"; before=$(cat "$d/.claude/tool-usage.json")
    _nolib_ev "$d" "$m/track-tool-usage.sh" "$FIND_PAYLOAD"
    if [ "$R_RC" = "0" ] || [ "$(cat "$d/.claude/tool-usage.json")" != "$before" ] || ! _says_nolib "$R_ERR"; then
      R_BAD25="$R_BAD25 $shape/tracker: rc=$R_RC stderr=[$R_ERR];"
    fi
    d=$(newtmp); _seed_satisfied "$d"; mkdir -p "$d/home"
    out=$( cd "$d" && printf '{"hook_event_name":"SessionStart","source":"startup"}' \
             | env HOME="$d/home" "$BASH" "$m/session-test-gate-check.sh" 2>/dev/null ); rc=$?
    if [ "$rc" != "0" ] || ! _says_nolib "$out" \
       || [ "$(jq -r '.qdrant_find_succeeded // false' "$d/.claude/tool-usage.json" 2>/dev/null)" = "true" ]; then
      R_BAD25="$R_BAD25 $shape/session: rc=$rc says_it=$(_says_nolib "$out" && echo yes || echo no);"
    fi
    d=$(newtmp); _seed "$d"
    _says_nolib "$(_gate_one "$d" "$m/session-mcp-gate.sh")" || R_BAD25="$R_BAD25 $shape/gate: deny does not name the lib;"
  done
}
_badlib_round "$REPO_ROOT/scripts"
if [ -z "$R_BAD25" ]; then
  pass "C25: a 0-byte lib, one with a syntax error, one without _lw_put and a whole one with no lib/lock.sh beside it are each as loud as a missing one: the tracker exits 1 naming it, SessionStart says so (rc 0) and erases inherited successes, the gate's deny names it"
else
  fail_ "C25" "$R_BAD25"
fi

# ── C26: a lock that cannot be taken is never written past ─────────────────
# `## BL-358:` a DIRECTORY at the lock's name, aged past the budget: the one
# break cannot remove it, so the lock is given up and every write is SKIPPED,
# never made without the lock (`_lw_lock || :` used to make it). The tracker
# still finishes — it never blocks the agent — and ends with exit 1, a hook
# error Claude Code shows the user; its agent report says the call was not
# recorded; _lw_put lands nothing; and the MCP check, which reads only what
# landed, denies the next Write after a find and a query-docs that both
# worked. It fails CLOSED. The control is the same sequence behind a stale
# lock the break CAN remove: there the next Write is allowed.
_stuck_lock() { mkdir "$1/.claude/tool-usage.json.lock" && _backdate "$1/.claude/tool-usage.json.lock"; }
_hook_io() {  # DIR SCRIPT PAYLOAD EVENT — one hook run; sets R_RC R_OUT R_ERR
  ( cd "$1" && printf '%s' "$3" | "$BASH" "$2" --event "$4" > "$1/.out" 2> "$1/.err" )
  R_RC=$?
  R_OUT=$(cat "$1/.out" 2>/dev/null); R_ERR=$(cat "$1/.err" 2>/dev/null)
}
_c26_round() {  # SCRIPTS_DIR — sets R_C26 to every arm that did not hold
  local d before out lk
  R_C26=""
  d=$(newtmp); _seed "$d"; _stuck_lock "$d"; before=$(cat "$d/.claude/tool-usage.json")
  _hook_io "$d" "$1/track-tool-usage.sh" "$FIND_PAYLOAD" PostToolUse
  [ "$R_RC" = "1" ] || R_C26="$R_C26 find: rc=$R_RC (want 1);"
  case "$R_ERR" in *"was SKIPPED rather than made without the lock"*) ;; *) R_C26="$R_C26 find: stderr does not say the write was skipped [$R_ERR];" ;; esac
  [ "$(cat "$d/.claude/tool-usage.json")" = "$before" ] || R_C26="$R_C26 find: the ledger changed without the lock;"
  d=$(newtmp); _seed "$d"; _stuck_lock "$d"; before=$(cat "$d/.claude/tool-usage.json")
  _hook_io "$d" "$1/track-tool-usage.sh" "$COMMIT_PAYLOAD" PostToolUse
  [ "$R_RC" = "1" ] || R_C26="$R_C26 commit: rc=$R_RC (want 1);"
  [ "$(cat "$d/.claude/tool-usage.json")" = "$before" ] || R_C26="$R_C26 commit: the ledger changed without the lock;"
  d=$(newtmp); _seed "$d"; _stuck_lock "$d"
  _hook_io "$d" "$1/track-tool-usage.sh" "$FAIL_PAYLOAD" PostToolUseFailure
  case "$R_OUT" in *"NOT RECORDED"*) ;; *) R_C26="$R_C26 report: the agent is not told the call was not recorded [$R_OUT];" ;; esac
  d=$(newtmp); _seed "$d"; _stuck_lock "$d"; before=$(cat "$d/.claude/tool-usage.json")
  _put_at "$d" "$1/lib/ledger-write.sh"
  [ "$R_RC" = "1" ] || R_C26="$R_C26 put: rc=$R_RC (want 1);"
  [ "$(cat "$d/.claude/tool-usage.json")" = "$before" ] || R_C26="$R_C26 put: landed without the lock;"
  for lk in stuck breakable; do
    d=$(newtmp); _seed "$d"
    if [ "$lk" = "stuck" ]; then _stuck_lock "$d"; else : > "$d/.claude/tool-usage.json.lock"; _backdate "$d/.claude/tool-usage.json.lock"; fi
    _run_one "$d" "$1/track-tool-usage.sh" "$FIND_PAYLOAD"
    _run_one "$d" "$1/track-tool-usage.sh" "$C7Q_PAYLOAD"
    out=$(_gate_one "$d" "$1/session-mcp-gate.sh")
    case "$lk:$out" in
      'stuck:'*'"permissionDecision": "deny"'*) ;;
      'breakable:') ;;
      stuck:*) R_C26="$R_C26 MCP check behind the stuck lock: no deny (stdout bytes=${#out}), it did not fail closed;" ;;
      *) R_C26="$R_C26 control (breakable lock): the next Write was not allowed (stdout bytes=${#out});" ;;
    esac
  done
  # SessionStart's merge (resume) behind the stuck lock: the merge and its
  # fallback write both fail. The ledger is the last session's, every
  # requirement met (an extra one included), so the next Write would be allowed
  # if it stayed. The hook goes on to its report (rc 0, the MCP check's lines
  # printed), says on stderr and stdout that the ledger was emptied, names the
  # extra requirement for adding again, and the next Write is denied.
  d=$(newtmp); mkdir -p "$d/.claude" "$d/home"
  printf '%s\n' '{"session_id":"last","calls":[{"tool":"mcp__sentry__search","outcome":"success"}],"qdrant_find_succeeded":true,"context7_query_docs_succeeded":true,"mcp_gate_satisfied":true,"mcp_requirements":{"qdrant_required":true,"context7_required":true,"additional_required":["mcp__sentry__"]}}' > "$d/.claude/tool-usage.json"
  printf '%s\n' '{"mcpServers": {"qdrant": {"command": "uvx"}, "context7": {"command": "npx"}}}' > "$d/.claude/settings.local.json"
  _stuck_lock "$d"
  ( cd "$d" && printf '{"hook_event_name":"SessionStart","source":"resume"}' | env HOME="$d/home" "$BASH" "$1/session-test-gate-check.sh" > "$d/.out" 2> "$d/.err" )
  R_RC=$?
  R_OUT=$(cat "$d/.out" 2>/dev/null); R_ERR=$(cat "$d/.err" 2>/dev/null)
  [ "$R_RC" = "0" ] || R_C26="$R_C26 resume: rc=$R_RC (want 0, the hook goes on to its report);"
  case "$R_OUT" in *"MCP CHECK ACTIVE"*) ;; *) R_C26="$R_C26 resume: the report did not print (stdout bytes=${#R_OUT});" ;; esac
  case "$R_OUT" in *"MCP LEDGER NOT WRITTEN"*"so it was emptied"*) ;; *) R_C26="$R_C26 resume: stdout does not say the ledger was emptied;" ;; esac
  case "$R_ERR" in *"session-test-gate-check.sh: this session start could not write"*"so it was emptied"*) ;; *) R_C26="$R_C26 resume: stderr does not say the ledger was emptied;" ;; esac
  case "$R_OUT" in *'additional_required ("mcp__sentry__")'*) ;; *) R_C26="$R_C26 resume: the extra requirement is not named for adding again;" ;; esac
  [ -s "$d/.claude/tool-usage.json" ] && R_C26="$R_C26 resume: the ledger still holds the last session's outcome flags;"
  out=$(_gate_one "$d" "$1/session-mcp-gate.sh")
  case "$out" in *'"permissionDecision": "deny"'*) ;; *) R_C26="$R_C26 resume: the next Write was allowed (stdout bytes=${#out}) on the last session's flags;" ;; esac
}
_c26_round "$REPO_ROOT/scripts"
if [ -z "$R_C26" ]; then
  pass "C26: behind a lock that cannot be taken, a find and a commit each skip their writes (stderr says so, rc 1, the ledger byte for byte), a failed call's report says it was not recorded, _lw_put returns 1 and lands nothing, and the MCP check denies the next Write after a find and a query-docs that worked (the same calls behind a breakable lock are allowed); a resume behind it prints its report (rc 0), empties the last session's ledger and says so, names its extra requirement, and the next Write is denied"
else
  fail_ "C26" "$R_C26"
fi

# ── C27: a stale lock replaced while a waiter read it is not broken ────────
# Waiter A reads a stale lock's time and is held right there, by a stat that
# stalls on its first successful read of the lock. The test then replaces the
# lock with a fresh one it holds, carrying a token. A takes the break guard and
# re-reads: another time, so another lock, and A must wait for it, not remove
# it. Without that same-lock check, A removes the lock the test holds: two
# holders. The test releases its lock afterwards and A's call then lands.
_mk_stall_stat() {  # DIR
  cat > "$1/stat" << 'EOF'
#!/bin/sh
for a in "$@"; do last="$a"; done
out=$("$REAL_STAT" "$@" 2>/dev/null); rc=$?
case "$last" in
  *tool-usage.json.lock)
    if [ "$rc" = "0" ] && [ ! -e "$SHIM_DIR/started" ]; then
      printf '%s\n' "$out"; : > "$SHIM_DIR/started"
      i=0; while [ ! -e "$SHIM_DIR/go" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
      exit 0
    fi
    [ "$rc" = "0" ] && : > "$SHIM_DIR/rechecked" ;;
esac
[ "$rc" = "0" ] && printf '%s\n' "$out"
exit "$rc"
EOF
  chmod +x "$1/stat"
}
_c27_round() {  # SCRIPTS_DIR — sets R_C27 to what did not hold
  local d sh apid tok mid
  R_C27=""
  d=$(newtmp); _seed "$d"
  : > "$d/.claude/tool-usage.json.lock"; _backdate "$d/.claude/tool-usage.json.lock"
  sh="$d/.shim"; mkdir -p "$sh"; _mk_stall_stat "$sh"
  printf '%s' "$FIND_PAYLOAD" > "$d/.payload"
  ( cd "$d" && PATH="$sh:$PATH" SHIM_DIR="$sh" REAL_STAT="$REAL_STAT" "$BASH" "$1/track-tool-usage.sh" --event PostToolUse < "$d/.payload" > /dev/null 2>&1 ) &
  apid=$!
  if ! _await "$sh/started"; then
    R_C27="A never read the stale lock (the case proves nothing);"
    : > "$sh/go"; { wait "$apid"; } 2>/dev/null; return
  fi
  rm -f "$d/.claude/tool-usage.json.lock"; printf 'held by the test\n' > "$d/.claude/tool-usage.json.lock"
  : > "$sh/go"
  if ! _await "$sh/rechecked"; then R_C27="A never re-read the lock under the guard;"; fi
  sleep 1
  tok=$(cat "$d/.claude/tool-usage.json.lock" 2>/dev/null); mid=$(_calls "$d")
  rm -f "$d/.claude/tool-usage.json.lock"
  { wait "$apid"; } 2>/dev/null
  [ "$tok" = "held by the test" ] || R_C27="$R_C27 the lock the test held was removed (it now holds [$tok]);"
  [ "$mid" = "0" ] || R_C27="$R_C27 A wrote while the test held the lock (calls=$mid);"
  [ "$(_calls "$d")" = "1" ] || R_C27="$R_C27 A's call did not land once the lock was released (calls=$(_calls "$d"));"
}
_c27_round "$REPO_ROOT/scripts"
if [ -z "$R_C27" ]; then
  pass "C27: a waiter that read a stale lock, which was then replaced by a held one, re-reads it under the break guard, leaves the held lock alone, waits, and lands its call once it is released"
else
  fail_ "C27" "$R_C27"
fi

# C27b: the guard is held through the re-read AND the remove (`## BL-358:`
# R-358-2). Waiter A takes the break guard over a stale lock and is held on its
# re-read, the answer taken first, as a process preempted there would be.
# Waiter B arrives meanwhile and must wait on A's guard: the name still holds
# the stale lock while A is held, and both rows land once A goes on. A guard
# released before the re-read lets B break the lock and take it; A, resuming
# with the time it read, then removes B's lock and writes beside it.
_mk_reread_stat() {  # DIR — its second read of the lock that succeeds parks until DIR/go
  cat > "$1/stat" << 'EOF'
#!/bin/sh
for a in "$@"; do last="$a"; done
out=$("$REAL_STAT" "$@" 2>/dev/null); rc=$?
case "$last" in
  *tool-usage.json.lock)
    if [ "$rc" = "0" ] && [ ! -e "$SHIM_DIR/parked" ]; then
      n=$(cat "$SHIM_DIR/reads" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$SHIM_DIR/reads"
      if [ "$n" -ge 2 ]; then
        : > "$SHIM_DIR/parked"
        i=0; while [ ! -e "$SHIM_DIR/go" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
      fi
    fi ;;
esac
[ "$rc" = "0" ] && printf '%s\n' "$out"
exit "$rc"
EOF
  chmod +x "$1/stat"
}
_mk_slow_jq() {  # DIR — a jq that reads its input at once and answers 2 s later
  cat > "$1/jq" << 'EOF'
#!/bin/sh
out=$("$REAL_JQ" "$@"); rc=$?
sleep 2
[ -n "$out" ] && printf '%s\n' "$out"
exit "$rc"
EOF
  chmod +x "$1/jq"
}
# _lw_add DIR LIB SHIM_DIR NAME — one _lw_update that appends NAME to calls[],
# with SHIM_DIR first on PATH; prints rc=N.
_lw_add() {
  ( cd "$1" && PATH="$3:$PATH" SHIM_DIR="$3" REAL_STAT="$REAL_STAT" REAL_JQ="$REAL_JQ" LW_LIB="$2" \
      "$BASH" -c 'TOOL_USAGE=.claude/tool-usage.json; . "$LW_LIB"; _lw_update --arg w "$1" ".calls += [\$w]"; echo "rc=$?"' _ "$4" )
}
_stale_at() {  # PATH — 0 when PATH is there and older than the 3 s budget
  local m=""
  [ -e "$1" ] || return 1
  m=$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null) || return 1
  [ $(( $(date +%s) - m )) -gt 3 ]
}
_rows() { jq -r '.calls | sort | join(",")' "$1/.claude/tool-usage.json" 2>/dev/null; }
_c27b_round() {  # LIB — sets R_C27B to what did not hold
  local d="" sa="" sb="" pa="" pb="" held=0
  R_C27B=""
  d=$(newtmp); _seed "$d"
  : > "$d/.claude/tool-usage.json.lock"; _backdate "$d/.claude/tool-usage.json.lock"
  sa="$d/.sa"; sb="$d/.sb"; mkdir -p "$sa" "$sb"
  _mk_reread_stat "$sa"; _mk_slow_jq "$sb"
  _lw_add "$d" "$1" "$sa" A > "$d/.a" 2>&1 &
  pa=$!
  if ! _await "$sa/parked"; then
    R_C27B="A never re-read the lock under the guard (the case proves nothing);"
    : > "$sa/go"; { wait "$pa"; } 2>/dev/null; return
  fi
  _lw_add "$d" "$1" "$sb" B > "$d/.b" 2>&1 &
  pb=$!
  sleep 1
  if _stale_at "$d/.claude/tool-usage.json.lock"; then held=1; else held=0; fi
  : > "$sa/go"
  { wait "$pa" "$pb"; } 2>/dev/null
  [ "$held" = "1" ] || R_C27B="$R_C27B while A held the guard on its re-read, B broke the stale lock;"
  [ "$(_rows "$d")" = "A,B" ] || R_C27B="$R_C27B rows kept [$(_rows "$d")] (want A,B);"
  [ "$(cat "$d/.a" "$d/.b" 2>/dev/null | tr '\n' ' ')" = "rc=0 rc=0 " ] || R_C27B="$R_C27B $(cat "$d/.a" "$d/.b" 2>/dev/null | tr '\n' ' ')(want rc=0 rc=0);"
}
_c27b_round "$LIB"
if [ -z "$R_C27B" ]; then
  pass "C27b: a waiter held on its re-read under the break guard keeps a second waiter out: the stale lock stands until it goes on, and both rows land"
else
  fail_ "C27b" "$R_C27B"
fi

# ── C28: the break guard is honoured, and a stale one is cleared ───────────
# A guard is planted beside a stale lock, as if another waiter were breaking
# it. The event waits for that breaker instead of breaking the lock itself;
# once the guard has been held for more than a budget it is taken for one a
# killed breaker left, cleared, the lock broken, and the call lands — more
# than one budget in, and well inside two.
_c28_round() {  # SCRIPTS_DIR — sets R_HUNG R_SECS R_CALLS R_LOCK R_GUARD
  local d; d=$(newtmp); _seed "$d"
  : > "$d/.claude/tool-usage.json.lock"; _backdate "$d/.claude/tool-usage.json.lock"
  : > "$d/.claude/tool-usage.json.lock.break"
  _one_bounded "$d" "$1/track-tool-usage.sh" 12
  if [ -e "$d/.claude/tool-usage.json.lock.break" ]; then R_GUARD=held; else R_GUARD=cleared; fi
}
_c28_round "$REPO_ROOT/scripts"
if [ "$R_HUNG" = "0" ] && [ "$R_CALLS" = "1" ] && [ "$R_LOCK" = "cleared" ] && [ "$R_GUARD" = "cleared" ] \
   && perl -e 'exit($ARGV[0] >= 3 ? 0 : 1)' "${R_SECS:-0}"; then
  pass "C28: behind a stale lock whose break guard is held, the event waits ${R_SECS}s (not under the 3 s budget) for the guard, clears it, breaks the lock and lands its call"
else
  fail_ "C28" "hung=$R_HUNG secs=$R_SECS (want >= 3) calls=$R_CALLS (want 1) lock=$R_LOCK guard=$R_GUARD (want both cleared)"
fi

# C28b: a guard that cannot be cleared (a directory at its name) gives the lock
# up after the one clear: the write is skipped and said so, in about a budget,
# never waited on for ever. One _lw_put, so one wait.
_stuck_guard_round() {  # LIB — sets R_HUNG R_SECS R_OUT R_SAME
  local d before; d=$(newtmp); _seed "$d"
  : > "$d/.claude/tool-usage.json.lock"; _backdate "$d/.claude/tool-usage.json.lock"
  mkdir "$d/.claude/tool-usage.json.lock.break"
  before=$(cat "$d/.claude/tool-usage.json")
  printf '{"a": 1}\n' > "$d/.put"
  _timed 8 "$d" "$d/.put" env LW_LIB="$1" "$BASH" -c 'TOOL_USAGE=.claude/tool-usage.json; . "$LW_LIB"; _lw_put; echo "rc=$?"'
  if [ "$(cat "$d/.claude/tool-usage.json")" = "$before" ]; then R_SAME=1; else R_SAME=0; fi
}
_stuck_guard_round "$LIB"
if [ "$R_HUNG" = "0" ] && [ "$R_OUT" = "rc=1" ] && [ "$R_SAME" = "1" ] \
   && perl -e 'exit($ARGV[0] < 8 ? 0 : 1)' "${R_SECS:-99}"; then
  pass "C28b: behind a stale lock whose break guard cannot be cleared, _lw_put gives the lock up after ${R_SECS}s and lands nothing (rc 1)"
else
  fail_ "C28b" "hung=$R_HUNG secs=$R_SECS out=[$R_OUT] (want rc=1 within 8 s) unchanged=$R_SAME"
fi

# C28c: the guard's clock belongs to one stale lock (`## BL-358:` R-358-1).
# Waiter W meets a stale lock whose guard another waiter holds, so its guard
# clock starts. That guard goes, and the lock is held fresh, re-taken every
# half second for 4 s. W is held inside one read of the lock (its answer, a
# fresh time, taken first); the lock is then left stale, as a killed holder
# leaves it, and waiter Z takes the guard and is held on its re-read, between
# that read and its remove. W goes on and meets the stale lock with Z's guard
# held. Z's guard must survive it, Z breaks the lock alone, and both rows land.
# A clock carried over from the first guard cleared Z's at once: W broke the
# lock and took it, and Z, resuming, removed W's lock and wrote beside it.
_mk_hold_stat() {  # DIR — notes DIR/seen on each read of the lock that succeeds; while DIR/hold exists, that read parks (its answer taken first)
  cat > "$1/stat" << 'EOF'
#!/bin/sh
for a in "$@"; do last="$a"; done
out=$("$REAL_STAT" "$@" 2>/dev/null); rc=$?
case "$last" in
  *tool-usage.json.lock)
    if [ "$rc" = "0" ]; then
      : > "$SHIM_DIR/seen"
      if [ -e "$SHIM_DIR/hold" ]; then
        : > "$SHIM_DIR/parked"
        i=0; while [ -e "$SHIM_DIR/hold" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
      fi
    fi ;;
esac
[ "$rc" = "0" ] && printf '%s\n' "$out"
exit "$rc"
EOF
  chmod +x "$1/stat"
}
_c28c_round() {  # LIB — sets R_C28C to what did not hold
  local d="" lk="" gd="" sw="" sz="" pw="" pz="" k=0 gz="" gw=""
  R_C28C=""
  d=$(newtmp); _seed "$d"
  lk="$d/.claude/tool-usage.json.lock"; gd="$lk.break"
  : > "$lk"; _backdate "$lk"; : > "$gd"
  sw="$d/.sw"; sz="$d/.sz"; mkdir -p "$sw" "$sz"
  _mk_hold_stat "$sw"; _mk_slow_jq "$sw"; _mk_reread_stat "$sz"; _mk_slow_jq "$sz"
  _lw_add "$d" "$1" "$sw" W > "$d/.w" 2>&1 &
  pw=$!
  # W has read the stale lock; its look at the held guard follows at once.
  if ! _await "$sw/seen"; then
    R_C28C="W never read the lock (the case proves nothing);"
    : > "$sz/go"; { wait "$pw"; } 2>/dev/null; return
  fi
  sleep 0.5
  # That guard's breaker is done, and the lock is held fresh by short holders.
  printf 'h\n' > "$d/.claude/nl"; mv -f "$d/.claude/nl" "$lk"; rm -f "$gd"
  while [ "$k" -lt 8 ]; do sleep 0.5; printf 'h\n' > "$d/.claude/nl"; mv -f "$d/.claude/nl" "$lk"; k=$((k + 1)); done
  : > "$sw/hold"
  if ! _await "$sw/parked"; then
    R_C28C="W was never held on a read of the fresh lock (the case proves nothing);"
    rm -f "$sw/hold"; : > "$sz/go"; { wait "$pw"; } 2>/dev/null; return
  fi
  _backdate "$lk"
  _lw_add "$d" "$1" "$sz" Z > "$d/.z" 2>&1 &
  pz=$!
  if ! _await "$sz/parked"; then
    R_C28C="Z never re-read the lock under the guard (the case proves nothing);"
    rm -f "$sw/hold"; : > "$sz/go"; { wait "$pw" "$pz"; } 2>/dev/null; return
  fi
  if [ -e "$gd" ]; then gz=held; else gz=absent; fi
  rm -f "$sw/hold"
  sleep 1
  if [ -e "$gd" ]; then gw=held; else gw=cleared; fi
  : > "$sz/go"
  { wait "$pw" "$pz"; } 2>/dev/null
  [ "$gz" = "held" ] || R_C28C="$R_C28C Z held no guard on its re-read (the case proves nothing);"
  [ "$gw" = "held" ] || R_C28C="$R_C28C W cleared the guard Z held on its re-read;"
  [ "$(_rows "$d")" = "W,Z" ] || R_C28C="$R_C28C rows kept [$(_rows "$d")] (want W,Z);"
  [ "$(cat "$d/.w" "$d/.z" 2>/dev/null | tr '\n' ' ')" = "rc=0 rc=0 " ] || R_C28C="$R_C28C $(cat "$d/.w" "$d/.z" 2>/dev/null | tr '\n' ' ')(want rc=0 rc=0);"
}
_c28c_round "$LIB"
if [ -z "$R_C28C" ]; then
  pass "C28c: a waiter that met a guard on an earlier stale lock leaves alone the guard another waiter holds on the next one, between its re-read and its remove; both rows land"
else
  fail_ "C28c" "$R_C28C"
fi

# ── C29: the bursts under a mkdir like uutils coreutils 0.10.0 ─────────────
# The defect `## BL-358:` records: uutils coreutils 0.10.0 (Ubuntu 26.04's
# default) exits 0 when its mkdir(2) fails on a name that is a directory, so the
# old `mkdir` lock let every waiter in. This mkdir does that on every call,
# not only inside uutils' race window, so it shows on any host. The lock no
# longer asks mkdir anything: C1's, C3's and C9's bursts lose nothing under it.
_mk_uu_mkdir() {  # DIR
  cat > "$1/mkdir" << EOF
#!/bin/sh
"$REAL_MKDIR" "\$@" 2>/dev/null && exit 0
rc=\$?
for t in "\$@"; do :; done
[ -d "\$t" ] && exit 0
exit "\$rc"
EOF
  chmod +x "$1/mkdir"
}
UU=$(newtmp); _mk_uu_mkdir "$UU"
c29_probe=$(newtmp)
( PATH="$UU:$PATH"; mkdir "$c29_probe/x" && mkdir "$c29_probe/x" ) 2>/dev/null; c29_shim_rc=$?
if [ "$c29_shim_rc" != "0" ]; then
  fail_ "C29 (meta)" "the uutils-0.10.0 mkdir does not report a second mkdir of one name as a success (rc=$c29_shim_rc); the case would prove nothing"
else
  C29_SAVED_PATH=$PATH
  PATH="$UU:$PATH"
  c29_fail=""
  _concurrent_round "$TRACKER"
  [ "$R_PARSES" = "1" ] && [ "$R_CALLS" = "$N" ] || c29_fail="$c29_fail C1: parses=$R_PARSES calls=$R_CALLS/$N;"
  _commit_round "$TRACKER"
  [ "$R_PARSES" = "1" ] && [ "$R_COMMITS" = "$N" ] || c29_fail="$c29_fail C3: parses=$R_PARSES commits=$R_COMMITS/$N;"
  _wide_round "$TRACKER" 40
  [ "$R_PARSES" = "1" ] && [ "$R_CALLS" = "40" ] || c29_fail="$c29_fail C9: parses=$R_PARSES calls=$R_CALLS/40;"
  PATH=$C29_SAVED_PATH
  if [ -z "$c29_fail" ]; then
    pass "C29: under a mkdir that, like uutils coreutils 0.10.0, calls a lost race a win, $N concurrent finds keep $N rows, $N commits count $N, and 40 finds keep 40 rows"
  else
    fail_ "C29" "$c29_fail"
  fi
fi

# ── Mutants ─────────────────────────────────────────────────────────────────
# _mk_mutant NAME RELFILE MARKER FIND REPL — sets MUT_DIR to a mirror of the
# three hooks and their lib with RELFILE (under scripts/) mutated, or fails
# NAME. Location is proved, not assumed: the marker has one end-of-line site,
# and the diff is exactly one line replaced, at that marker's line number.
_mk_mutant() {
  local src="$REPO_ROOT/scripts/$2" f sites ln hunk changed
  MUT_DIR="$TOPTMP/mut-$1/scripts"
  mkdir -p "$MUT_DIR/lib"
  cp "$TRACKER" "$GATE" "$SESSION" "$MUT_DIR/"
  cp "$LIB" "$LOCKLIB" "$MUT_DIR/lib/"
  f="$MUT_DIR/$2"
  sites=$(_sites "$src" "$3")
  if [ "$sites" != "1" ]; then
    fail_ "$1" "marker '$3' has $sites end-of-line sites in $2 (want 1); the mutant cannot be placed"
    return 1
  fi
  ln=$(grep -n -- "$3\$" "$src" | cut -d: -f1)
  _mutate "$f" "$4" "$5"
  hunk=$(diff "$src" "$f" 2>/dev/null | head -1)
  changed=$(_changed_lines "$src" "$f")
  if [ "$changed" != "2" ] || [ "$hunk" != "${ln}c${ln}" ]; then
    fail_ "$1" "mutation changed $changed lines at hunk '$hunk' (want 2 lines at ${ln}c${ln}, the marker's line); it did not land where claimed"
    return 1
  fi
  if ! "$BASH" -n "$f" 2>/dev/null; then
    fail_ "$1" "mutant does not parse"
    return 1
  fi
  return 0
}

# M1: the shared temp name back. Since `## BL-358:` no write goes ahead without
# the lock, so no burst can collide on it any more (C6's stuck arm, which used
# to kill it, now skips every write). What the unique temp still guarantees is
# that a write never touches a neighbour it did not create: C15's .tmp file.
if _mk_mutant "M1" lib/ledger-write.sh "# BL-314-UNIQUE-TMP" \
     'tmp=$(mktemp "$TOOL_USAGE.lw.XXXXXX" 2>/dev/null) || tmp=""   # BL-314-UNIQUE-TMP' \
     'tmp="$TOOL_USAGE.tmp"   # BL-314-UNIQUE-TMP'; then
  _sweep_neighbours "$MUT_DIR/track-tool-usage.sh"
  if [ "$R_LEFT" != "$C15_LEFT" ]; then
    pass "M1: the shared temp name writes through a neighbour it did not create (C15 left=[$R_LEFT])"
  else
    fail_ "M1" "the .tmp neighbour survived the shared temp name; C15 does not discriminate"
  fi
fi

# M2: the lock is never taken.
if _mk_mutant "M2" lib/ledger-write.sh "# BL-314-LOCK" \
     'while ! soif_lock_try "$TOOL_USAGE.lock"; do   # BL-314-LOCK' \
     'while false; do   # BL-314-LOCK'; then
  m2_killed=""
  r=1
  while [ "$r" -le 6 ] && [ -z "$m2_killed" ]; do
    _concurrent_round "$MUT_DIR/track-tool-usage.sh"
    [ "$R_CALLS" != "$N" ] && m2_killed="C1 calls=$R_CALLS/$N"
    if [ -z "$m2_killed" ]; then
      _commit_round "$MUT_DIR/track-tool-usage.sh"
      [ "$R_COMMITS" != "$N" ] && m2_killed="C3 commits=$R_COMMITS/$N"
    fi
    r=$((r + 1))
  done
  if [ -n "$m2_killed" ]; then
    pass "M2: without the lock updates are lost ($m2_killed)"
  else
    fail_ "M2" "unlocked writers lost nothing in 6 rounds; C1 and C3 do not discriminate"
  fi
fi

# M4: a stale lock is never broken.
if _mk_mutant "M4" lib/ledger-write.sh "# BL-314-BREAK-STALE" \
     '[ "$(_lw_mtime "$TOOL_USAGE.lock")" = "$mt" ] && soif_lock_release "$TOOL_USAGE.lock" || :   # BL-314-BREAK-STALE' \
     ':   # BL-314-BREAK-STALE'; then
  _single_stale "$MUT_DIR/track-tool-usage.sh"
  if [ "$R_LOCK" = "held" ]; then
    pass "M4: without the breaker a stale lock outlives the write (calls=$R_CALLS, lock=$R_LOCK), so every later write is skipped"
  else
    fail_ "M4" "lock=$R_LOCK with the breaker removed; C7 does not discriminate"
  fi
fi

# MR: a held lock is broken whatever its age — the attempt-count breaker's
# failure, taken to its limit.
if _mk_mutant "MR" lib/ledger-write.sh "# BL-314-STALE-AGE" \
     'if [ "$age" -gt "$LW_BUDGET" ]; then   # BL-314-STALE-AGE' \
     'if true; then   # BL-314-STALE-AGE'; then
  _wide_round "$MUT_DIR/track-tool-usage.sh" 40
  if [ "$R_CALLS" != "40" ]; then
    pass "MR: breaking a live lock loses call rows (C9 calls=$R_CALLS/40)"
  else
    fail_ "MR" "breaking live locks lost nothing at N=40; C9 does not discriminate"
  fi
fi

# ME: the trap removed.
if _mk_mutant "ME" lib/ledger-write.sh "# BL-314-TRAP" \
     "trap '_lw_cleanup' EXIT   # BL-314-TRAP" \
     ':   # BL-314-TRAP'; then
  _signal_round "$MUT_DIR/track-tool-usage.sh" TERM '.calls +='
  if [ "$R_LOCK" = "held" ] || [ -n "$R_DEBRIS" ] || [ "$R_RC" != "143" ]; then
    pass "ME: without the trap a signalled write leaves debris (rc=$R_RC lock=$R_LOCK debris=[$R_DEBRIS])"
  else
    fail_ "ME" "the trap removed left nothing behind; C10 does not discriminate"
  fi
fi

# MF: the failure path's temp cleanup removed.
if _mk_mutant "MF" lib/ledger-write.sh "# BL-314-FAIL-CLEAN" \
     'rm -f "$tmp"   # BL-314-FAIL-CLEAN' \
     ':   # BL-314-FAIL-CLEAN'; then
  _failed_write "$MUT_DIR/session-mcp-gate.sh"
  if [ -n "$R_DEBRIS" ]; then
    pass "MF: without the cleanup a failed write leaves its temp (debris=[$R_DEBRIS])"
  else
    fail_ "MF" "no temp left with the cleanup removed; C14 does not discriminate"
  fi
fi

# MG: the non-empty check removed.
if _mk_mutant "MG" lib/ledger-write.sh "# BL-314-NONEMPTY" \
     '[ -s "$tmp" ] && mv "$tmp" "$TOOL_USAGE" 2>/dev/null; then   # BL-314-NONEMPTY' \
     'mv "$tmp" "$TOOL_USAGE" 2>/dev/null; then   # BL-314-NONEMPTY'; then
  _empty_filter "$MUT_DIR/lib/ledger-write.sh"
  if [ "$R_SAME" = "0" ]; then
    pass "MG: without the non-empty check a filter with no output empties the ledger"
  else
    fail_ "MG" "the ledger survived with the check removed; C12 does not discriminate"
  fi
fi

# MN: every failed take read as contention again.
if _mk_mutant "MN" lib/ledger-write.sh "# BL-314-NOT-EEXIST" \
     '[ -e "$TOOL_USAGE.lock" ] || return 1   # BL-314-NOT-EEXIST' \
     ':   # BL-314-NOT-EEXIST'; then
  c16_fail=""; c16_skip=""
  c16_shape "gate/EACCES/unsatisfied" deny "$MUT_DIR/session-mcp-gate.sh" unsatisfied
  if [ -n "$c16_skip" ]; then
    skip_ "MN" "EACCES cannot be made here"
  elif [ -n "$c16_fail" ]; then
    pass "MN: reading EACCES as contention holds the gate for a budget again ($c16_fail)"
  else
    fail_ "MN" "the gate still answered with the check removed; C16 does not discriminate"
  fi
fi

# MX1: the gate installs no trap.
if _mk_mutant "MX1" session-mcp-gate.sh "# BL-314-GATE-TRAP" \
     '&& _lw_traps   # BL-314-GATE-TRAP' \
     '&& :   # BL-314-GATE-TRAP'; then
  _signal_round "$MUT_DIR/session-mcp-gate.sh" TERM '.mcp_gate_satisfied = true' satisfied
  if [ "$R_LOCK" = "held" ] || [ -n "$R_DEBRIS" ]; then
    pass "MX1: without its trap a signalled gate leaves debris (rc=$R_RC lock=$R_LOCK debris=[$R_DEBRIS])"
  else
    fail_ "MX1" "the gate's trap removed left nothing behind; C10c does not discriminate"
  fi
fi

# MS: the sweep takes any six-character suffix again.
if _mk_mutant "MS" lib/ledger-write.sh "# BL-314-SWEEP-GLOB" \
     '"$TOOL_USAGE".lw.??????; do' \
     '"$TOOL_USAGE".??????; do'; then
  _sweep_neighbours "$MUT_DIR/track-tool-usage.sh"
  if [ "$R_LEFT" != "$C15_LEFT" ]; then
    pass "MS: the wide glob deletes a neighbour or keeps an aged temp (left=[$R_LEFT])"
  else
    fail_ "MS" "the wide glob left the same files; C15 does not discriminate"
  fi
fi

# MX2: the sweep ignores age.
if _mk_mutant "MX2" lib/ledger-write.sh "# BL-314-SWEEP-AGE" \
     '[ $((now - mt)) -gt "$LW_BUDGET" ] && rm -f "$f" || :' \
     'rm -f "$f" || :'; then
  d=$(newtmp); _seed "$d"; : > "$d/.claude/tool-usage.json.lw.LIVE01"
  _run_one "$d" "$MUT_DIR/track-tool-usage.sh" "$FIND_PAYLOAD"
  if [ ! -e "$d/.claude/tool-usage.json.lw.LIVE01" ]; then
    pass "MX2: a sweep that ignores age deletes a fresh temp a live writer may own"
  else
    fail_ "MX2" "the fresh temp survived with the age check removed; C11 does not discriminate"
  fi
fi

# MT: SessionStart's startup write back to an unlocked truncating redirect.
if _mk_mutant "MT" session-test-gate-check.sh "# BL-314-SESSION-PUT" \
     '_lw_put << TUEOF || LW_RESET_FAILED=1   # BL-314-SESSION-PUT' \
     'cat > "$TOOL_USAGE" << TUEOF || LW_RESET_FAILED=1   # BL-314-SESSION-PUT'; then
  mt_killed=""
  r=1
  while [ "$r" -le 6 ] && [ -z "$mt_killed" ]; do
    _session_round "$MUT_DIR/session-test-gate-check.sh" "$TRACKER" startup "$N"
    if [ "$R_PARSES" != "1" ] || [ "$R_BAD" != "0" ]; then mt_killed="round $r: parses=$R_PARSES bad=$R_BAD"; fi
    r=$((r + 1))
  done
  if [ -n "$mt_killed" ]; then
    pass "MT: an unlocked startup write is seen half-written ($mt_killed)"
  else
    fail_ "MT" "unlocked startup writes were never seen half-written in 6 rounds; C17 does not discriminate"
  fi
fi

# MX5: SessionStart's whole-ledger write takes no lock.
if _mk_mutant "MX5" lib/ledger-write.sh "# BL-314-PUT-LOCK" \
     '_lw_lock || return 1   # BL-314-PUT-LOCK' \
     ':   # BL-314-PUT-LOCK'; then
  _startup_race "$MUT_DIR/session-test-gate-check.sh" "$MUT_DIR/track-tool-usage.sh"
  if [ "$R_Q" = "true" ] || [ "$R_C" = "true" ]; then
    pass "MX5: an unlocked startup write is overwritten by the stalled tracker, and the inherited successes return (qdrant=$R_Q context7=$R_C)"
  else
    fail_ "MX5" "the startup reset held without the lock; C17c does not discriminate"
  fi
fi

# _mk_mutant_line NAME RELFILE FIND REPL [full] — as _mk_mutant, for a line with
# no marker: FIND itself is the anchor. It must occur on exactly one line, and
# the diff must be exactly that line. `full` mirrors all of scripts/, for a
# script that sources its own siblings.
_mk_mutant_line() {
  local src="$REPO_ROOT/scripts/$2" f sites ln hunk changed
  MUT_DIR="$TOPTMP/mut-$1/scripts"
  if [ "${5:-}" = "full" ]; then
    mkdir -p "${MUT_DIR%/scripts}" && cp -R "$REPO_ROOT/scripts" "${MUT_DIR%/scripts}/"
  else
    mkdir -p "$MUT_DIR/lib"
    cp "$TRACKER" "$GATE" "$SESSION" "$MUT_DIR/"
    cp "$LIB" "$LOCKLIB" "$MUT_DIR/lib/"
  fi
  f="$MUT_DIR/$2"
  sites=$(_num "$(grep -c -F -- "$3" "$src")")
  if [ "$sites" != "1" ]; then
    fail_ "$1" "the find text occurs on $sites lines of $2 (want 1); the mutant cannot be placed"
    return 1
  fi
  ln=$(grep -n -F -- "$3" "$src" | cut -d: -f1)
  _mutate "$f" "$3" "$4"
  hunk=$(diff "$src" "$f" 2>/dev/null | head -1)
  changed=$(_changed_lines "$src" "$f")
  if [ "$changed" != "2" ] || [ "$hunk" != "${ln}c${ln}" ]; then
    fail_ "$1" "mutation changed $changed lines at hunk '$hunk' (want 2 lines at ${ln}c${ln}); it did not land where claimed"
    return 1
  fi
  if ! "$BASH" -n "$f" 2>/dev/null; then
    fail_ "$1" "mutant does not parse"
    return 1
  fi
  return 0
}

# MSL: the seed written without the lock.
if _mk_mutant "MSL" track-tool-usage.sh "# BL-314-SEED-LOCK" \
     'if _lw_lock && _ledger_unusable; then   # BL-314-SEED-LOCK' \
     'if _ledger_unusable; then   # BL-314-SEED-LOCK'; then
  msl_killed=""
  r=1
  while [ "$r" -le 3 ] && [ -z "$msl_killed" ]; do
    _seed_race "$MUT_DIR/track-tool-usage.sh"
    [ "$R_CALLS" != "2" ] && msl_killed="round $r: calls=$R_CALLS/2"
    r=$((r + 1))
  done
  if [ -n "$msl_killed" ]; then
    pass "MSL: a seed landed without the lock overwrites the racing tracker's row ($msl_killed)"
  else
    fail_ "MSL" "the unlocked seed lost nothing in 3 rounds; C5b does not discriminate"
  fi
fi

# MBUD: a 60 s budget.
if _mk_mutant_line "MBUD" lib/ledger-write.sh 'LW_BUDGET=3' 'LW_BUDGET=60'; then
  _budget_round "$MUT_DIR/track-tool-usage.sh"
  if [ "$R_HUNG" = "1" ] || [ "$R_CALLS" != "1" ] || [ "$R_LOCK" != "cleared" ]; then
    pass "MBUD: with a 60 s budget, a lock aged 5 s is still waited on (hung=$R_HUNG calls=$R_CALLS lock=$R_LOCK)"
  else
    fail_ "MBUD" "a 60 s budget broke a 5 s lock at once; C7a does not discriminate"
  fi
fi

# MFUT: a lock dated ahead never counts as stale.
if _mk_mutant "MFUT" lib/ledger-write.sh "# BL-314-FUTURE-STALE" \
     'age=$((LW_BUDGET + 1))' ':'; then
  _future_round "$MUT_DIR/track-tool-usage.sh" "$MUT_DIR/session-mcp-gate.sh"
  if [ "$R_T_HUNG" = "1" ] || [ "$R_G_HUNG" = "1" ]; then
    pass "MFUT: without the future arm, a lock dated an hour ahead holds the hooks (tracker hung=$R_T_HUNG, gate hung=$R_G_HUNG)"
  else
    fail_ "MFUT" "both hooks finished with the future arm removed; C7f does not discriminate"
  fi
fi

# MUNR: an unreadable lock time waited on for ever.
if _mk_mutant "MUNR" lib/ledger-write.sh "# BL-314-UNREADABLE" \
     '[ $((now - unread)) -gt "$LW_BUDGET" ] && return 1' ':'; then
  _unreadable_round "$MUT_DIR/track-tool-usage.sh"
  if [ "$R_HUNG" = "1" ]; then
    pass "MUNR: without the give-up, a lock whose time cannot be read holds the tracker past 20 s"
  else
    fail_ "MUNR" "the tracker finished (calls=$R_CALLS) with the give-up removed; C7u does not discriminate"
  fi
fi

# MBSD: the BSD stat fallback dropped.
if _mk_mutant_line "MBSD" lib/ledger-write.sh ' || stat -f %m "$1" 2>/dev/null' ''; then
  _bsd_round "$MUT_DIR/track-tool-usage.sh"
  if [ "$R_OK" = "0" ]; then
    pass "MBSD: without the BSD branch, a lock's time cannot be read where only BSD's stat exists ($R_MSG)"
  else
    fail_ "MBSD" "the stale lock was still broken and cleared; C20 does not discriminate"
  fi
fi

# MW-*: one write site at a time made to write without the lock.
C18_MUTANTS="
del|track-tool-usage.sh|_lw_update 'del(.mcp_requirements)'|_lw_write 'del(.mcp_requirements)'
row|track-tool-usage.sh|_lw_update --arg tool \"\$TOOL_NAME\" --arg ts|_lw_write --arg tool \"\$TOOL_NAME\" --arg ts
error|track-tool-usage.sh|_lw_update --arg err|_lw_write --arg err
c7-called|track-tool-usage.sh|_lw_update '.context7_called = true'|_lw_write '.context7_called = true'
c7-query|track-tool-usage.sh|_lw_update '.context7_query_docs_succeeded|_lw_write '.context7_query_docs_succeeded
c7-resolve|track-tool-usage.sh|_lw_update '.context7_resolve_only_count|_lw_write '.context7_resolve_only_count
find-called|track-tool-usage.sh|_lw_update '.qdrant_find_called = true'|_lw_write '.qdrant_find_called = true'
find-ok|track-tool-usage.sh|_lw_update --argjson empty|_lw_write --argjson empty
find-interrupted|track-tool-usage.sh|_lw_update '.qdrant_find_interrupted|_lw_write '.qdrant_find_interrupted
find-failed|track-tool-usage.sh|_lw_update '.qdrant_find_failed|_lw_write '.qdrant_find_failed
store-called|track-tool-usage.sh|_lw_update '.qdrant_store_called|_lw_write '.qdrant_store_called
store-ok|track-tool-usage.sh|_lw_update '.qdrant_store_succeeded|_lw_write '.qdrant_store_succeeded
store-record-failed|track-tool-usage.sh|_lw_update '.qdrant_store_record_failed|_lw_write '.qdrant_store_record_failed
gate-allow|session-mcp-gate.sh|_lw_update '.mcp_gate_satisfied = true'|_lw_write '.mcp_gate_satisfied = true'
gate-deny|session-mcp-gate.sh|_lw_update '.mcp_gate_satisfied = false'|_lw_write '.mcp_gate_satisfied = false'
"
mw_killed=0; mw_total=0
while IFS='|' read -r mw_arm mw_file mw_find mw_repl; do
  [ -z "$mw_arm" ] && continue
  mw_total=$((mw_total + 1))
  if _mk_mutant_line "MW-$mw_arm" "$mw_file" "$mw_find" "$mw_repl"; then
    _c18_arm "$MUT_DIR" "$mw_arm"
    if [ "$R_ARM_OK" = "0" ]; then
      mw_killed=$((mw_killed + 1))
    else
      fail_ "MW-$mw_arm" "the unlocked write lost nothing ($R_ARM_MSG); C18's arm does not discriminate"
    fi
  fi
done << EOF
$C18_MUTANTS
EOF
[ "$mw_killed" = "$mw_total" ] && pass "MW: each of $mw_total write sites, made to write without the lock, loses the racing row (C18, one arm each)"

# ML38: _lw_put reports success on a failed write. Since `## BL-358:` an
# unwritable .claude stops the write at the lock, before _lw_land, so the
# killer is C19e's failing mktemp under a lock that was taken.
if _mk_mutant_line "ML38" lib/ledger-write.sh '_lw_land cat || rc=$?' '_lw_land cat || :'; then
  _mktemp_fail_round "$MUT_DIR/lib/ledger-write.sh"
  if [ "$R_RC" != "1" ]; then
    pass "ML38: a _lw_put that swallows its failure returns rc=$R_RC on a write that failed (C19e)"
  else
    fail_ "ML38" "_lw_put still returned 1; C19e does not discriminate"
  fi
fi

# ML25: a mktemp failure read as success.
if _mk_mutant_line "ML25" lib/ledger-write.sh '[ -n "$tmp" ] || return 1' '[ -n "$tmp" ] || return 0'; then
  _mktemp_fail_round "$MUT_DIR/lib/ledger-write.sh"
  if [ "$R_RC" != "1" ]; then
    pass "ML25: a mktemp failure read as success makes _lw_put return rc=$R_RC (C19e)"
  else
    fail_ "ML25" "_lw_put still returned 1; C19e does not discriminate"
  fi
fi

# ML28: an mv failure read as success.
if _mk_mutant_line "ML28" lib/ledger-write.sh 'mv "$tmp" "$TOOL_USAGE" 2>/dev/null; then' '{ mv "$tmp" "$TOOL_USAGE" 2>/dev/null || :; }; then'; then
  _mv_fail_round "$MUT_DIR/lib/ledger-write.sh"
  if [ "$R_RC" != "1" ] || [ -n "$R_DEBRIS" ]; then
    pass "ML28: a failed mv read as success returns rc=$R_RC and leaves [$R_DEBRIS]"
  else
    fail_ "ML28" "the failed mv still returned 1 and left nothing; C19 does not discriminate"
  fi
fi

# MT02: the lib-less tracker exits 0 again, a silent skip.
if _mk_mutant "MT02" track-tool-usage.sh "# BL-314-NOLIB-LOUD" \
     'exit 1   # BL-314-NOLIB-LOUD' 'exit 0   # BL-314-NOLIB-LOUD'; then
  _nolib_round "$MUT_DIR/track-tool-usage.sh"
  if [ -n "$R_NOLIB" ]; then
    pass "MT02: a lib-less tracker exiting 0 is seen ($R_NOLIB)"
  else
    fail_ "MT02" "every arm held with the exit changed to 0; C19 does not discriminate"
  fi
fi

# MT03: the lib-less tracker's message silenced.
if _mk_mutant_line "MT03" track-tool-usage.sh '    echo "track-tool-usage.sh: $SCRIPT_DIR/lib/ledger-write.sh' '    : "track-tool-usage.sh: $SCRIPT_DIR/lib/ledger-write.sh'; then
  _nolib_round "$MUT_DIR/track-tool-usage.sh"
  if [ -n "$R_NOLIB" ]; then
    pass "MT03: a lib-less tracker that says nothing is seen ($R_NOLIB)"
  else
    fail_ "MT03" "every arm held with the message silenced; C19 does not discriminate"
  fi
fi

# MGN: the gate's missing-lib note never reaches the deny.
if _mk_mutant "MGN" session-mcp-gate.sh "# BL-314-GATE-NOLIB" \
     'BLOCK_REASON="${BLOCK_REASON}${LW_NOTE}"   # BL-314-GATE-NOLIB' ':   # BL-314-GATE-NOLIB'; then
  _gate_nolib "$MUT_DIR/session-mcp-gate.sh"
  if [ "$R_NOTE" = "0" ]; then
    pass "MGN: without the note, the lib-less gate's deny no longer names the lib (C23)"
  else
    fail_ "MGN" "the deny still named the lib with the note dropped; C23 does not discriminate"
  fi
fi

# MV01, MV02: verify-install's row pointed elsewhere, and its fixer disabled.
if _mk_mutant_line "MV01" verify-install.sh '    "scripts/lib/ledger-write.sh"' '    "scripts/lib/accumulation.sh"' full; then
  _vi_round "$MUT_DIR/verify-install.sh" "$REPO_ROOT"
  if [ "$R_ROW" = "0" ]; then pass "MV01: with the row pointed at another lib, the missing ledger lib goes unreported"
  else fail_ "MV01" "the row was still reported; C21 does not discriminate"; fi
fi
if _mk_mutant_line "MV02" verify-install.sh 'fix_lib_copy_ledger-write()      { if has_source' 'fix_lib_copy_ledger-write()      { if false' full; then
  _vi_round "$MUT_DIR/verify-install.sh" "$REPO_ROOT"
  if [ "$R_FIXED" = "0" ]; then pass "MV02: with the fixer disabled, the lib is not restored"
  else fail_ "MV02" "the lib was still restored; C21 does not discriminate"; fi
fi

# MGI: each ignore file without its temp line (exactly that line removed).
mgi_fail=""
for gi in "$REPO_ROOT/.gitignore" "$REPO_ROOT/templates/generated/gitignore-base.tmpl"; do
  d=$(newtmp)
  ( cd "$d" && git init -q ) > /dev/null 2>&1
  grep -v -x -F '.claude/tool-usage.json.lw.*' "$gi" > "$d/.gitignore"
  mgi_removed=$(_changed_lines "$gi" "$d/.gitignore")
  if [ "$mgi_removed" != "1" ]; then
    mgi_fail="$mgi_fail ${gi#"$REPO_ROOT"/}: removed $mgi_removed lines (want 1);"
  elif ( cd "$d" && git check-ignore -q .claude/tool-usage.json.lw.AbC123 ); then
    mgi_fail="$mgi_fail ${gi#"$REPO_ROOT"/}: temp still ignored without the line;"
  fi
done
if [ -z "$mgi_fail" ]; then
  pass "MGI: without its one temp line, neither ignore file ignores the lib's temps (C22 discriminates)"
else
  fail_ "MGI" "$mgi_fail"
fi

# MGL: each ignore file without one of its two lock lines (`## BL-358:`,
# exactly that line removed): the lock file it names becomes committable.
mgl_fail=""
for gi in "$REPO_ROOT/.gitignore" "$REPO_ROOT/templates/generated/gitignore-base.tmpl"; do
  for mgl_pair in '.claude/*.json.lock|.claude/process-state.json.lock' '.claude/tool-usage.json.lock.break|.claude/tool-usage.json.lock.break'; do
    mgl_line=${mgl_pair%%|*}; mgl_probe=${mgl_pair#*|}
    d=$(newtmp)
    ( cd "$d" && git init -q ) > /dev/null 2>&1
    grep -v -x -F "$mgl_line" "$gi" > "$d/.gitignore"
    mgl_removed=$(_changed_lines "$gi" "$d/.gitignore")
    if [ "$mgl_removed" != "1" ]; then
      mgl_fail="$mgl_fail ${gi#"$REPO_ROOT"/} without $mgl_line: removed $mgl_removed lines (want 1);"
    elif ( cd "$d" && git check-ignore -q "$mgl_probe" ); then
      mgl_fail="$mgl_fail ${gi#"$REPO_ROOT"/}: $mgl_probe still ignored without $mgl_line;"
    fi
  done
done
if [ -z "$mgl_fail" ]; then
  pass "MGL: without either of its two lock lines, neither ignore file ignores the lock file that line names (C22 discriminates)"
else
  fail_ "MGL" "$mgl_fail"
fi

# MRF: a failed startup reset no longer empties the ledger.
if _mk_mutant "MRF" session-test-gate-check.sh "# BL-314-RESET-FAIL-CLOSED" \
     'if { : > "$TOOL_USAGE"; } 2>/dev/null; then   # BL-314-RESET-FAIL-CLOSED' \
     'if true; then   # BL-314-RESET-FAIL-CLOSED'; then
  _unlandable_round "$MUT_DIR/session-test-gate-check.sh"
  if [ -n "$R_UNL_FAIL" ]; then
    pass "MRF: a failed reset that keeps the old ledger lets the next Write through ($R_UNL_FAIL)"
  elif [ -n "$R_UNL_SKIP" ]; then
    skip_ "MRF" "EACCES cannot be made here"
  else
    fail_ "MRF" "the next Write was still denied; C19 does not discriminate"
  fi
fi

# MD: the directory check dropped.
if _mk_mutant "MD" lib/ledger-write.sh "# BL-314-LEDGER-DIR" \
     'if [ -d "$TOOL_USAGE" ]; then return 1; fi   # BL-314-LEDGER-DIR' \
     'if false; then return 1; fi   # BL-314-LEDGER-DIR'; then
  _ledger_dir_round "$MUT_DIR/lib/ledger-write.sh" "$MUT_DIR/track-tool-usage.sh"
  if [ -n "$R_DIR" ]; then
    pass "MD: without the check, copies land inside the directory ($R_DIR)"
  else
    fail_ "MD" "nothing landed with the check removed; C24 does not discriminate"
  fi
fi

# MLT, MLS: the tracker's and SessionStart's load trial back to a bare [ -f ].
if _mk_mutant "MLT" track-tool-usage.sh "# BL-314-LIB-TRIAL" \
     'if ( . "$SCRIPT_DIR/lib/ledger-write.sh" && command -v _lw_update && command -v _lw_put && command -v _lw_traps ) >/dev/null 2>&1; then   # BL-314-LIB-TRIAL' \
     'if [ -f "$SCRIPT_DIR/lib/ledger-write.sh" ]; then   # BL-314-LIB-TRIAL'; then
  _badlib_round "$MUT_DIR"
  case "$R_BAD25" in
    *tracker*) pass "MLT: with a bare [ -f ], an unloadable lib leaves the tracker silent ($R_BAD25)" ;;
    *) fail_ "MLT" "the tracker stayed loud with the trial removed; C25 does not discriminate" ;;
  esac
fi
if _mk_mutant "MLS" session-test-gate-check.sh "# BL-314-SESSION-LIB-TRIAL" \
     'if ( . "$SCRIPT_DIR/lib/ledger-write.sh" && command -v _lw_update && command -v _lw_put && command -v _lw_traps ) >/dev/null 2>&1; then   # BL-314-SESSION-LIB-TRIAL' \
     'if [ -f "$SCRIPT_DIR/lib/ledger-write.sh" ]; then   # BL-314-SESSION-LIB-TRIAL'; then
  _badlib_round "$MUT_DIR"
  case "$R_BAD25" in
    *session*) pass "MLS: with a bare [ -f ], an unloadable lib breaks SessionStart before its note ($R_BAD25)" ;;
    *) fail_ "MLS" "SessionStart stayed loud with the trial removed; C25 does not discriminate" ;;
  esac
fi

# ── `## BL-358:` mutants ────────────────────────────────────────────────────
# MLL: the lib loads without lib/lock.sh, as if the lock were optional.
if _mk_mutant "MLL" lib/ledger-write.sh "# BL-358-LW-LOCK-LIB" \
     '>/dev/null 2>&1 || return 1   # BL-358-LW-LOCK-LIB' \
     '>/dev/null 2>&1 || :   # BL-358-LW-LOCK-LIB'; then
  _badlib_round "$MUT_DIR" "$MUT_DIR/lib/ledger-write.sh"
  case "$R_BAD25" in
    *nolock/*) pass "MLL: a lib that loads without lib/lock.sh is no longer reported missing (C25's nolock shape:$R_BAD25)" ;;
    *) fail_ "MLL" "the nolock shape stayed as loud as a missing lib with the requirement removed; C25 does not discriminate" ;;
  esac
fi

# MUL: _lw_update back to `_lw_lock || :` — the write made without the lock.
if _mk_mutant "MUL" lib/ledger-write.sh "# BL-358-NO-UNLOCKED-WRITE" \
     '_lw_lock || return 1   # BL-358-NO-UNLOCKED-WRITE' \
     '_lw_lock || :   # BL-358-NO-UNLOCKED-WRITE'; then
  _c26_round "$MUT_DIR"
  case "$R_C26" in
    *"find: the ledger changed"*"did not fail closed"*) pass "MUL: with \`_lw_lock || :\` the stuck lock's writes land unlocked and the MCP check lets the next Write through (C26:$R_C26)" ;;
    *) fail_ "MUL" "C26 did not see the unlocked write and the open check ($R_C26)" ;;
  esac
fi

# MUP: _lw_put back to `_lw_lock || :`.
if _mk_mutant "MUP" lib/ledger-write.sh "# BL-314-PUT-LOCK" \
     '_lw_lock || return 1   # BL-314-PUT-LOCK' \
     '_lw_lock || :   # BL-314-PUT-LOCK'; then
  _c26_round "$MUT_DIR"
  case "$R_C26" in
    *"put: "*) pass "MUP: with \`_lw_lock || :\` a whole-ledger write lands behind a lock it never took (C26:$R_C26)" ;;
    *) fail_ "MUP" "C26's put arm held with the lock optional; it does not discriminate" ;;
  esac
fi

# MMP, MMF, MMS, MMY, MMN: SessionStart's failed merge (R-358-4) — its failed
# fallback write ends the hook again under `set -e`; the ledger is not emptied;
# the extra requirements are not kept to be named; the stderr line and the
# stdout line silenced. Each is killed by C26's resume arm. The fields are split
# on `@`, which none of them holds (the first holds `||`).
for mm_spec in \
  "MMP@# BL-358-MERGE-PUT@_lw_put << TUEOF || LW_MERGE_FAILED=1   # BL-358-MERGE-PUT@_lw_put << TUEOF   # BL-358-MERGE-PUT@resume: rc=" \
  "MMF@# BL-358-MERGE-FAIL-CLOSED@if { : > \"\$TOOL_USAGE\"; } 2>/dev/null; then   # BL-358-MERGE-FAIL-CLOSED@if false; then   # BL-358-MERGE-FAIL-CLOSED@resume: the next Write was allowed" \
  "MMS@# BL-358-MERGE-SNAP@_add_snap \"\$TOOL_USAGE\" \"the ledger could not be written@: \"\$TOOL_USAGE\" \"the ledger could not be written@resume: the extra requirement" \
  "MMY@# BL-358-MERGE-SAY@echo \"session-test-gate-check.sh: \$LW_MERGE_NOTE\" >&2@: \"session-test-gate-check.sh: \$LW_MERGE_NOTE\" >&2@resume: stderr does not say" \
  "MMN@# BL-358-MERGE-NOTE@echo \"MCP LEDGER NOT WRITTEN: \$LW_MERGE_NOTE\"@: \"MCP LEDGER NOT WRITTEN: \$LW_MERGE_NOTE\"@resume: stdout does not say"; do
  IFS='@' read -r mm_id mm_marker mm_find mm_repl mm_want << EOF
$mm_spec
EOF
  if _mk_mutant "$mm_id" session-test-gate-check.sh "$mm_marker" "$mm_find" "$mm_repl"; then
    _c26_round "$MUT_DIR"
    case "$R_C26" in
      *"$mm_want"*) pass "$mm_id: C26's resume arm sees it ($R_C26)" ;;
      *) fail_ "$mm_id" "C26's resume arm did not report [$mm_want] ($R_C26); it does not discriminate" ;;
    esac
  fi
done

# MSK: the skip message silenced.
if _mk_mutant "MSK" lib/ledger-write.sh "# BL-358-SKIP-LOUD" \
     '  echo "ledger-write.sh: could not take' \
     '  : "ledger-write.sh: could not take'; then
  _c26_round "$MUT_DIR"
  case "$R_C26" in
    *"does not say the write was skipped"*) pass "MSK: a silent skip is seen (C26)" ;;
    *) fail_ "MSK" "C26 did not see the skip message go; it does not discriminate" ;;
  esac
fi

# MTX: the tracker exits 0 after a skipped write.
if _mk_mutant "MTX" track-tool-usage.sh "# BL-358-TRACKER-LOUD" \
     '[ "${LW_SKIPPED:-0}" = "1" ] && exit 1   # BL-358-TRACKER-LOUD' \
     ':   # BL-358-TRACKER-LOUD'; then
  _c26_round "$MUT_DIR"
  case "$R_C26" in
    *"rc=0 (want 1)"*) pass "MTX: a tracker that exits 0 after skipping its write is seen (C26:$R_C26)" ;;
    *) fail_ "MTX" "C26 did not see the exit code change; it does not discriminate" ;;
  esac
fi

# MRN: the agent report no longer says the call was not recorded.
if _mk_mutant "MRN" track-tool-usage.sh "# BL-358-REPORT-NOTE" \
     '[ "${LW_SKIPPED:-0}" = "1" ] && TT_NOTE=' \
     'false && TT_NOTE='; then
  _c26_round "$MUT_DIR"
  case "$R_C26" in
    *"report: "*) pass "MRN: a report that still says RECORDED after a skipped write is seen (C26)" ;;
    *) fail_ "MRN" "C26's report arm held with the note gone; it does not discriminate" ;;
  esac
fi

# MCL: the commit counter written without the lock.
if _mk_mutant "MCL" track-tool-usage.sh "# BL-358-COMMIT-LOCK" \
     'if _lw_lock; then   # BL-358-COMMIT-LOCK' \
     'if :; then   # BL-358-COMMIT-LOCK'; then
  _c26_round "$MUT_DIR"
  case "$R_C26" in
    *"commit: "*) pass "MCL: a commit counted without the lock is seen (C26:$R_C26)" ;;
    *) fail_ "MCL" "C26's commit arm held with the lock skipped; it does not discriminate" ;;
  esac
fi

# MBS: the break removes whatever lock is there, not the one it read stale.
if _mk_mutant "MBS" lib/ledger-write.sh "# BL-314-BREAK-STALE" \
     '[ "$(_lw_mtime "$TOOL_USAGE.lock")" = "$mt" ] && soif_lock_release' \
     'soif_lock_release'; then
  _c27_round "$MUT_DIR"
  if [ -n "$R_C27" ]; then
    pass "MBS: without the same-lock check a waiter removes a lock another holder took after its read (C27:$R_C27)"
  else
    fail_ "MBS" "the held lock survived without the check; C27 does not discriminate"
  fi
fi

# MBG: the break without its guard; MGS: a stale guard never cleared.
if _mk_mutant "MBG" lib/ledger-write.sh "# BL-358-BREAK-GUARD" \
     'if soif_lock_try "$TOOL_USAGE.lock.break"; then' \
     'if true; then'; then
  _c28_round "$MUT_DIR"
  if [ "$R_HUNG" = "0" ] && perl -e 'exit($ARGV[0] < 3 ? 0 : 1)' "${R_SECS:-9}"; then
    pass "MBG: without the guard a held break guard is ignored and the lock broken at once (${R_SECS}s; C28)"
  else
    fail_ "MBG" "hung=$R_HUNG secs=$R_SECS: the event still waited for the guard; C28 does not discriminate"
  fi
fi
if _mk_mutant "MGS" lib/ledger-write.sh "# BL-358-GUARD-STALE" \
     'soif_lock_release "$TOOL_USAGE.lock.break" || :   # BL-358-GUARD-STALE' \
     ':   # BL-358-GUARD-STALE'; then
  _c28_round "$MUT_DIR"
  if [ "$R_CALLS" != "1" ] || [ "$R_GUARD" = "held" ]; then
    pass "MGS: a guard a killed breaker left is never cleared, so the stale lock is never broken (calls=$R_CALLS guard=$R_GUARD; C28)"
  else
    fail_ "MGS" "the call landed with the clearing removed; C28 does not discriminate"
  fi
fi

# MGR: the guard is never released after a break. C11's event breaks the lock a
# SIGKILL left, so the guard it took is left beside the ledger.
if _mk_mutant "MGR" lib/ledger-write.sh "# BL-358-GUARD-RELEASE" \
     'soif_lock_release "$TOOL_USAGE.lock.break" || :   # BL-358-GUARD-RELEASE' \
     ':   # BL-358-GUARD-RELEASE'; then
  _signal_round "$MUT_DIR/track-tool-usage.sh" KILL '.calls +='
  # shellcheck disable=SC2046
  _backdate "$R_DIR/.claude/tool-usage.json.lock" $(ls -d "$R_DIR"/.claude/tool-usage.json.* 2>/dev/null)
  _run_one "$R_DIR" "$MUT_DIR/track-tool-usage.sh" "$FIND_PAYLOAD"
  mgr_debris=$(_debris "$R_DIR")
  case "$mgr_debris" in
    *tool-usage.json.lock.break*) pass "MGR: a guard never released after a break is left behind ([$mgr_debris]; C11)" ;;
    *) fail_ "MGR" "no guard was left ([$mgr_debris]); C11 does not discriminate" ;;
  esac
fi

# MGW: the guard's wait restarts on every look; MGA: any held guard is cleared at
# once. Both are killed by C28 — one waits for ever, the other not at all.
if _mk_mutant "MGW" lib/ledger-write.sh "# BL-358-GUARD-WAIT" \
     '[ -n "$gwait" ] || gwait=$now   # BL-358-GUARD-WAIT' \
     'gwait=$now   # BL-358-GUARD-WAIT'; then
  _c28_round "$MUT_DIR"
  if [ "$R_HUNG" = "1" ] || [ "$R_CALLS" != "1" ]; then
    pass "MGW: a guard wait that restarts on every look never ends (hung=$R_HUNG calls=$R_CALLS; C28)"
  else
    fail_ "MGW" "the call landed with the wait restarting; C28 does not discriminate"
  fi
fi
if _mk_mutant "MGA" lib/ledger-write.sh "# BL-358-GUARD-AGE" \
     'if [ $((now - gwait)) -gt "$LW_BUDGET" ]; then   # BL-358-GUARD-AGE' \
     'if true; then   # BL-358-GUARD-AGE'; then
  _c28_round "$MUT_DIR"
  if [ "$R_HUNG" = "0" ] && perl -e 'exit($ARGV[0] < 3 ? 0 : 1)' "${R_SECS:-9}"; then
    pass "MGA: a held guard cleared on sight lets the lock break at once (${R_SECS}s; C28)"
  else
    fail_ "MGA" "hung=$R_HUNG secs=$R_SECS: the guard was still waited for; C28 does not discriminate"
  fi
fi

# MGC: no give-up after the one clear; MGO: the clear never counted. Behind a
# guard that cannot be cleared, both wait for ever: killed by C28b.
if _mk_mutant "MGC" lib/ledger-write.sh "# BL-358-GUARD-GIVE-UP" \
     '[ "$gcleared" = "1" ] && return 1   # BL-358-GUARD-GIVE-UP' \
     ':   # BL-358-GUARD-GIVE-UP'; then
  _stuck_guard_round "$MUT_DIR/lib/ledger-write.sh"
  if [ "$R_HUNG" = "1" ]; then pass "MGC: without the give-up, a guard that cannot be cleared holds _lw_put past 8 s (C28b)"
  else fail_ "MGC" "_lw_put finished (out=[$R_OUT]) with the give-up removed; C28b does not discriminate"; fi
fi
if _mk_mutant "MGO" lib/ledger-write.sh "# BL-358-GUARD-ONCE" \
     'gcleared=1   # BL-358-GUARD-ONCE' \
     ':   # BL-358-GUARD-ONCE'; then
  _stuck_guard_round "$MUT_DIR/lib/ledger-write.sh"
  if [ "$R_HUNG" = "1" ]; then pass "MGO: a clear that is never counted repeats for ever behind a guard that cannot be cleared (C28b)"
  else fail_ "MGO" "_lw_put finished (out=[$R_OUT]) with the count removed; C28b does not discriminate"; fi
fi

# MGE: the guard's clock carried from one stale lock to the next (R-358-1).
if _mk_mutant "MGE" lib/ledger-write.sh "# BL-358-GUARD-EPISODE" \
     'gwait=""   # BL-358-GUARD-EPISODE' \
     ':   # BL-358-GUARD-EPISODE'; then
  _c28c_round "$MUT_DIR/lib/ledger-write.sh"
  if [ -n "$R_C28C" ]; then
    pass "MGE: a guard clock carried over from an earlier stale lock clears a live breaker's guard (C28c:$R_C28C)"
  else
    fail_ "MGE" "both rows landed and the guard survived with the clock carried over; C28c does not discriminate"
  fi
fi

# _mk_mutant_swap NAME RELFILE MARKER_A MARKER_B — as _mk_mutant, for a mutant
# that exchanges two lines: MARKER_A's and MARKER_B's, which must be the line
# right after it. The mutant must be the file with exactly those two lines
# exchanged, which is checked line by line: diff prints a swap as a delete and
# an add, not as one changed hunk.
_mk_mutant_swap() {
  local src="$REPO_ROOT/scripts/$2" f="" la="" lb="" rest=""
  MUT_DIR="$TOPTMP/mut-$1/scripts"
  mkdir -p "$MUT_DIR/lib"
  cp "$TRACKER" "$GATE" "$SESSION" "$MUT_DIR/"
  cp "$LIB" "$LOCKLIB" "$MUT_DIR/lib/"
  f="$MUT_DIR/$2"
  if [ "$(_sites "$src" "$3")" != "1" ] || [ "$(_sites "$src" "$4")" != "1" ]; then
    fail_ "$1" "'$3' and '$4' need one end-of-line site each in $2; the mutant cannot be placed"
    return 1
  fi
  la=$(grep -n -- "$3\$" "$src" | cut -d: -f1)
  lb=$(grep -n -- "$4\$" "$src" | cut -d: -f1)
  if [ "$lb" != "$((la + 1))" ]; then
    fail_ "$1" "'$4' is on line $lb, not on the line after '$3' ($la); the swap cannot be placed"
    return 1
  fi
  MUT_LA="$la" perl -ne 'if ($. == $ENV{MUT_LA}) { $held = $_; next } print; if (defined $held) { print $held; undef $held }' "$src" > "$f"
  rest=$(newtmp)
  sed "${la}d;${lb}d" "$src" > "$rest/src"; sed "${la}d;${lb}d" "$f" > "$rest/mut"
  if [ "$(sed -n "${la}p" "$src")" = "$(sed -n "${lb}p" "$src")" ] \
     || [ "$(sed -n "${la}p" "$f")" != "$(sed -n "${lb}p" "$src")" ] || [ "$(sed -n "${lb}p" "$f")" != "$(sed -n "${la}p" "$src")" ] \
     || [ "$(wc -l < "$f")" != "$(wc -l < "$src")" ] || ! cmp -s "$rest/src" "$rest/mut"; then
    fail_ "$1" "the mutant is not $2 with lines $la and $lb exchanged; it did not land where claimed"
    return 1
  fi
  if ! "$BASH" -n "$f" 2>/dev/null; then
    fail_ "$1" "mutant does not parse"
    return 1
  fi
  return 0
}

# MGX: the guard released before the re-read and the remove (R-358-2): the two
# lines exchanged, so the guard covers neither.
if _mk_mutant_swap "MGX" lib/ledger-write.sh "# BL-314-BREAK-STALE" "# BL-358-GUARD-RELEASE"; then
  _c27b_round "$MUT_DIR/lib/ledger-write.sh"
  if [ -n "$R_C27B" ]; then
    pass "MGX: a guard released before the re-read lets a second waiter break the lock under the first (C27b:$R_C27B)"
  else
    fail_ "MGX" "the stale lock stood and both rows landed with the guard released first; C27b does not discriminate"
  fi
fi

# MSF: the skip no longer flagged, so the tracker exits 0 and its report claims
# the call was recorded.
if _mk_mutant_line "MSF" lib/ledger-write.sh '  LW_SKIPPED=1' '  :'; then
  _c26_round "$MUT_DIR"
  case "$R_C26" in
    *"rc=0 (want 1)"*"report: "*) pass "MSF: an unflagged skip exits 0 and reports the call as recorded (C26)" ;;
    *) fail_ "MSF" "C26 did not see the flag go ($R_C26)" ;;
  esac
fi

# MV03, MV04: verify-install's lock row pointed elsewhere, and its fixer disabled.
if _mk_mutant_line "MV03" verify-install.sh '    "scripts/lib/lock.sh"' '    "scripts/lib/accumulation.sh"' full; then
  _vi_round "$MUT_DIR/verify-install.sh" "$REPO_ROOT"
  if [ "$R_LROW" = "0" ]; then pass "MV03: with the row pointed at another lib, a missing lib/lock.sh goes unreported (C21)"
  else fail_ "MV03" "the lock row was still reported; C21 does not discriminate"; fi
fi
if _mk_mutant_line "MV04" verify-install.sh 'fix_lib_copy_lock()              { if has_source' 'fix_lib_copy_lock()              { if false' full; then
  _vi_round "$MUT_DIR/verify-install.sh" "$REPO_ROOT"
  if [ "$R_LFIXED" = "0" ]; then pass "MV04: with its fixer disabled, lib/lock.sh is not restored (C21)"
  else fail_ "MV04" "lib/lock.sh was still restored; C21 does not discriminate"; fi
fi

echo ""
echo "Results: $PASSED passed, $FAILED failed, $SKIPPED skipped"
[ "$FAILED" -eq 0 ]
