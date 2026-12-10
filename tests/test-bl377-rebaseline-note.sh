#!/usr/bin/env bash
# tests/test-bl377-rebaseline-note.sh — `## BL-377:` fix bullet 4, option A
# (Karl's ruling 2026-12-01): the upgrade path TELLS the operator when the
# test-file classifier it installs is not the one the project's test-debt
# baseline was written with. It never re-baselines on its own.
#
# THE GAP. PR #542 taught `_bl072_is_test_file` (scripts/lib/tdd-classify.sh)
# the Swift and Kotlin Multiplatform test layouts. scripts/upgrade-project.sh's
# BL-088 source-closure backfill already copies that file into every upgraded
# project, on the --backfill-only path and on the full path alike — but an
# adoptee's .claude/test-debt.json was censused with the OLD classifier, so it
# still lists those test files as untested implementation, and "a file in it
# that you change has to leave it" then applies to test files. The remedy
# exists (`adopt-test-debt.sh --write --root .`, run from the project with the
# framework clone's copy; the rewrite keeps an audit row); what was missing was
# the pointer at the moment it matters.
#
# THE FIX UNDER TEST. In the BL-088 loop, `# BL-377-REBASELINE-NOTE` compares
# the framework's tdd-classify.sh with the project's BEFORE the cp (an absent
# destination counts as changed), and `# BL-377-REBASELINE-TESTDEBT` prints the
# note only when that copy changed the file AND .claude/test-debt.json exists.
# The note names the real path of the framework scripts/ the upgrade runs from.
#
# CASES (a scratch project: manifest + phase-state + scripts/lib/; no network,
# no Guardrails clone — CDF_HOME points at nothing, HOME is empty per BL-344)
#   A1  stale classifier + ledger, --backfill-only: the note is printed, names
#       `bash "<framework>/scripts/lib/adopt/adopt-test-debt.sh" --write
#       --root .` with the real path, and the ledger is byte-identical after
#       the run (nothing re-baselined it)
#   A2  NO project classifier (first-time copy) + ledger: the note is printed
#   B1  stale classifier, NO ledger: the file is backfilled, no note
#   C1  classifier already identical + ledger: still backfilled (the copy list
#       and its timing are unchanged), no note
#   D1  stale classifier + ledger, the FULL path (--to-private-poc): the note
#       is printed there too — one code site serves both entry paths
#   E1  stale classifier + ledger, --sync-framework (`## BL-394:`): the loop
#       leaves it to the script sync, which keeps a .bak, replaces it, and
#       prints the note once (# BL-394-REBASELINE-SYNC)
#   E2  the same, NO ledger: replaced after a backup, no note
#   M1  mutation proof: drop the `# BL-377-REBASELINE-NOTE` line in a copy of
#       scripts/ → the A1 shape prints no note (A1 would be red)
#   M2  mutation proof: invert the ledger-presence test on the
#       `# BL-377-REBASELINE-TESTDEBT` line → the B1 shape (no ledger) prints
#       the note and the A1 shape does not (B1 would be red)
# Every A–D case first requires the `[OK] scripts/lib/tdd-classify.sh backfilled`
# line, so "no note" is never a run that skipped the block (`## BL-147:`), and
# every case asserts the remedy exists at the path the note would print
# (<script dir>/lib/adopt/adopt-test-debt.sh) — a pointer to a missing file
# is worse than no pointer.
#
# Hermetic: mktemp only; the mutants live in copies of scripts/ so lib/
# resolves (upgrade-project.sh derives SCRIPT_DIR from its own location).
# bash 3.2 safe.
set -uo pipefail
unset GITHUB_BASE_REF 2>/dev/null || true

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/upgrade-project.sh"
CLASSIFIER="$REPO_ROOT/scripts/lib/tdd-classify.sh"

WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT INT TERM
# `## BL-344:` an empty temp HOME, as a runner has: upgrade-project.sh pulls
# the Guardrails clone in $HOME/.claude-dev-framework (`# BL-320-UP-PULL`);
# with none, the pull is skipped.
mkdir -p "$WORK/home"
export HOME="$WORK/home"; unset CDF_HOME CLAUDE_CONFIG_DIR XDG_CONFIG_HOME GIT_CONFIG_GLOBAL   # BL-344-HOME

PASSED=0; FAILED=0
pass()  { echo "  [PASS] $1"; PASSED=$((PASSED + 1)); }
fail_() { echo "  [FAIL] $1 — $2"; FAILED=$((FAILED + 1)); }

OK_LINE='scripts/lib/tdd-classify.sh backfilled (BL-088 source-closure)'
NOTE_HEAD='scripts/lib/tdd-classify.sh changed with this upgrade'
NOTE_CMD_TAIL='--write --root .'

# make_project <dir> <classifier: stale|current|none> <ledger: yes|no>
make_project() {
  local dir="$1" classifier="$2" ledger="$3"
  mkdir -p "$dir/.claude" "$dir/scripts/lib"
  # host present, enforcement_level absent — the shape the sentinel-block
  # suite's fixture uses; the BL-030 backfill fills it and the run goes on
  # to the BL-088 block.
  printf '{"frameworkVersion":"1.0.0","host":"github","mode":"personal"}\n' > "$dir/.claude/manifest.json"
  printf '{"track":"light","deployment":"personal","poc_mode":null,"current_phase":1,"phases":{}}\n' > "$dir/.claude/phase-state.json"
  case "$classifier" in
    stale)   printf '#!/usr/bin/env bash\n# a pre-BL-377 classifier stand-in: not the framework copy\n_bl072_is_test_file() { return 1; }\n' > "$dir/scripts/lib/tdd-classify.sh" ;;
    current) cp "$CLASSIFIER" "$dir/scripts/lib/tdd-classify.sh" ;;
    none)    : ;;
    *)       echo "make_project: bad classifier mode '$classifier'" >&2; return 1 ;;
  esac
  if [ "$ledger" = yes ]; then
    printf '{"schema":"test-debt/v1","writtenAt":"2026-11-26T00:00:00Z","atCommit":"0000000","method":"census","count":1,"files":["AppTests/FooTests.swift"],"audit":[{"at":"2026-11-26T00:00:00Z","action":"created","atCommit":"0000000","previousCount":null,"count":1}]}\n' > "$dir/.claude/test-debt.json"
  fi
  ( cd "$dir" && git init -q && git config user.email t@t.local && git config user.name "Test User" \
      && git add .claude/manifest.json .claude/phase-state.json \
      && { [ ! -f scripts/lib/tdd-classify.sh ] || git add scripts/lib/tdd-classify.sh; } \
      && { [ ! -f .claude/test-debt.json ] || git add .claude/test-debt.json; } \
      && git commit -q -m init ) >/dev/null 2>&1
}

# run_upgrade <script> <dir> <flag...> — the run's combined output on stdout;
# its exit status in RUN_RC (set in this shell, so call it outside $(...)).
RUN_RC=0
run_upgrade() {
  local script="$1" dir="$2"; shift 2
  RUN_RC=0
  ( cd "$dir" && CDF_HOME="$WORK/no-such-cdf-clone" bash "$script" "$@" --non-interactive </dev/null 2>&1 ) || RUN_RC=$?
}

# expected_cmd <script> — the command the note must print for this script: the
# real path of the scripts/ dir it runs from, quoted, never a placeholder.
expected_cmd() {
  local sdir=""
  sdir="$(cd "$(dirname "$1")" && pwd)"
  printf 'bash "%s/lib/adopt/adopt-test-debt.sh" %s' "$sdir" "$NOTE_CMD_TAIL"
}

# check_note <tag> <label> <script> <classifier> <ledger> <expect: yes|no> <flag...>
# Builds a fresh project under $WORK/<tag>, runs the upgrade and judges the
# note. The [OK] backfilled line is required first, so an absent note is never
# a run that never reached the block; with a ledger present, the ledger must
# come out byte-identical — the upgrade points at the re-baseline, never runs it.
check_note() {
  local tag="$1" label="$2" script="$3" classifier="$4" ledger="$5" expect="$6"; shift 6
  local dir="$WORK/$tag" out="" cmd="" bad=""
  make_project "$dir" "$classifier" "$ledger" || { fail_ "$label" "fixture build failed"; return; }
  [ "$ledger" != yes ] || cp "$dir/.claude/test-debt.json" "$dir.ledger-before"
  run_upgrade "$script" "$dir" "$@" > "$dir.out"
  out="$(cat "$dir.out")"
  cmd="$(expected_cmd "$script")"
  if ! grep -qF -- "$OK_LINE" "$dir.out"; then
    fail_ "$label" "the BL-088 backfill never reported tdd-classify.sh (rc=$RUN_RC) — the run did not reach the block; tail:
$(tail -8 "$dir.out")"
    return
  fi
  # The remedy the note points at must exist where the note says it is, for
  # every script under test — a pointer to a file that is not there is worse
  # than no pointer.
  local sdir=""
  sdir="$(cd "$(dirname "$script")" && pwd)"
  [ -f "$sdir/lib/adopt/adopt-test-debt.sh" ] || bad="$bad [remedy target absent: $sdir/lib/adopt/adopt-test-debt.sh]"
  case "$expect" in
    yes)
      grep -qF -- "$NOTE_HEAD" "$dir.out" || bad="$bad [no note headline]"
      grep -qF -- "$cmd" "$dir.out"       || bad="$bad [command absent or not the real path: want $cmd]"
      grep -qF -- "(BL-377)" "$dir.out"   || bad="$bad [no BL-377 citation]"
      ;;
    no)
      grep -qF -- "$NOTE_HEAD" "$dir.out"      && bad="$bad [note headline printed]"
      grep -qF -- "$NOTE_CMD_TAIL" "$dir.out"  && bad="$bad [re-baseline command printed]"
      ;;
  esac
  if [ "$ledger" = yes ] && ! cmp -s "$dir.ledger-before" "$dir/.claude/test-debt.json"; then
    bad="$bad [the upgrade rewrote .claude/test-debt.json — it must only point at the re-baseline]"
  fi
  if [ -n "$bad" ]; then
    fail_ "$label" "expected note=$expect (rc=$RUN_RC):$bad; relevant output:
$(grep -F -e "$OK_LINE" -e "$NOTE_HEAD" -e "$NOTE_CMD_TAIL" -e '[WARN]' "$dir.out" | head -12)"
  else
    pass "$label (note=$expect, rc=$RUN_RC)"
  fi
}

# mutant_tree <name> — a copy of scripts/ so the mutant's lib/ resolves; prints
# the path of the copied upgrade-project.sh, which the mutators then overwrite.
mutant_tree() {
  cp -R "$REPO_ROOT/scripts" "$WORK/$1-scripts" || return 1
  printf '%s/%s-scripts/upgrade-project.sh' "$WORK" "$1"
}

# mutate_drop <src> <dst> <marker> — <dst> is <src> with the ONE line carrying
# <marker> excised. Returns 1 unless the marker is on exactly one line of <src>,
# absent from <dst>, <dst> is one line shorter, and still parses (the BL-107
# suite's idiom).
mutate_drop() {
  local src="$1" dst="$2" marker="$3" n_src=0 n_dst=0 n_hits=0
  n_hits=$(grep -c -- "$marker" "$src")
  [ "$n_hits" -eq 1 ] || { echo "    marker $marker is on $n_hits line(s) of $src, want exactly 1"; return 1; }
  grep -v -- "$marker" "$src" > "$dst"
  n_src=$(grep -c '' "$src"); n_dst=$(grep -c '' "$dst")
  [ "$n_dst" -eq $((n_src - 1)) ] || { echo "    excision did not land ($n_src -> $n_dst lines)"; return 1; }
  bash -n "$dst" 2>/dev/null || { echo "    mutant does not parse"; return 1; }
  return 0
}

# mutate_invert_ledger_test <src> <dst> — on the ONE line carrying
# `# BL-377-REBASELINE-TESTDEBT`, `[ -f .claude/test-debt.json ]` becomes
# `[ ! -f .claude/test-debt.json ]`. Asserted landed by the inverted text
# itself (CLAUDE.md: never by a line count alone), on a line that still carries
# the marker; same line count; still parses.
mutate_invert_ledger_test() {
  local src="$1" dst="$2" marker='# BL-377-REBASELINE-TESTDEBT' n_hits=0 n_src=0 n_dst=0 n_inv=0
  n_hits=$(grep -c -- "$marker" "$src")
  [ "$n_hits" -eq 1 ] || { echo "    marker $marker is on $n_hits line(s) of $src, want exactly 1"; return 1; }
  awk -v m="$marker" 'index($0, m) { if (sub(/\[ -f \.claude\/test-debt\.json \]/, "[ ! -f .claude/test-debt.json ]") != 1) exit 3 } { print }' "$src" > "$dst" \
    || { echo "    the marked line does not carry the ledger test to invert"; return 1; }
  n_inv=$(grep -c -F -- '[ ! -f .claude/test-debt.json ]' "$dst")
  [ "$n_inv" -eq 1 ] || { echo "    inversion did not land ($n_inv line(s) carry the inverted test)"; return 1; }
  grep -F -- '[ ! -f .claude/test-debt.json ]' "$dst" | grep -qF -- "$marker" || { echo "    the inverted line lost its marker"; return 1; }
  n_src=$(grep -c '' "$src"); n_dst=$(grep -c '' "$dst")
  [ "$n_src" -eq "$n_dst" ] || { echo "    line count changed ($n_src -> $n_dst)"; return 1; }
  bash -n "$dst" 2>/dev/null || { echo "    mutant does not parse"; return 1; }
  return 0
}

echo "== tests/test-bl377-rebaseline-note.sh =="
check_note a1 "A1 stale classifier + ledger, --backfill-only: note printed with the real framework path; ledger untouched" \
  "$SCRIPT" stale   yes yes --backfill-only
check_note a2 "A2 no project classifier (first-time copy) + ledger: note printed" \
  "$SCRIPT" none    yes yes --backfill-only
check_note b1 "B1 stale classifier, no ledger: backfilled, no note" \
  "$SCRIPT" stale   no  no  --backfill-only
check_note c1 "C1 classifier already identical + ledger: backfilled, no note" \
  "$SCRIPT" current yes no  --backfill-only
check_note d1 "D1 stale classifier + ledger, the full path (--to-private-poc): note printed there too" \
  "$SCRIPT" stale   yes yes --to-private-poc

# `## BL-394:` on --sync-framework the BL-088 loop leaves a classifier that must be
# kept first (here the stand-in, bytes the framework never shipped) to the script
# sync, which replaces it after a dated .bak — and must print the same note.
# check_sync_note <tag> <label> <ledger: yes|no> <expect: yes|no>
SYNC_LINE='synced scripts/lib/tdd-classify.sh (the copy it replaced is kept as scripts/lib/tdd-classify.sh.bak.'
check_sync_note() {
  local tag="$1" label="$2" ledger="$3" expect="$4" dir="$WORK/$1" bad=""
  make_project "$dir" stale "$ledger" || { fail_ "$label" "fixture build failed"; return; }
  run_upgrade "$SCRIPT" "$dir" --sync-framework > "$dir.out"
  if ! grep -qF -- "$SYNC_LINE" "$dir.out"; then
    fail_ "$label" "the script sync never replaced tdd-classify.sh after a backup (rc=$RUN_RC); tail:
$(grep -F -e 'tdd-classify' -e '[FAIL]' "$dir.out" | head -6)"
    return
  fi
  case "$expect" in
    yes) grep -qF -- "$NOTE_HEAD" "$dir.out" || bad="$bad [no note headline]"
         grep -qF -- "$(expected_cmd "$SCRIPT")" "$dir.out" || bad="$bad [command absent or not the real path]" ;;
    no)  grep -qF -- "$NOTE_HEAD" "$dir.out" && bad="$bad [note headline printed]" ;;
  esac
  [ "$(grep -cF -- "$NOTE_HEAD" "$dir.out")" -le 1 ] || bad="$bad [note printed more than once]"
  if [ -n "$bad" ]; then fail_ "$label" "expected note=$expect (rc=$RUN_RC):$bad"; else pass "$label (note=$expect, rc=$RUN_RC)"; fi
}
check_sync_note e1 "E1 edited classifier + ledger, --sync-framework: the script sync replaces it after a backup and prints the note" yes yes
check_sync_note e2 "E2 edited classifier, no ledger, --sync-framework: replaced after a backup, no note" no no

echo "--- mutation proofs (each mutant on a copy of scripts/, found by marker, asserted landed) ---"
MUT1="$(mutant_tree m1)"
if [ -z "$MUT1" ] || ! mutate_drop "$SCRIPT" "$MUT1" '# BL-377-REBASELINE-NOTE'; then
  fail_ "M1 drop # BL-377-REBASELINE-NOTE" "could not build the mutant (reason above)"
else
  check_note m1 "M1 drop # BL-377-REBASELINE-NOTE: the A1 shape prints no note, so A1 would be red — the line is load-bearing" \
    "$MUT1" stale yes no --backfill-only
fi
MUT2="$(mutant_tree m2)"
if [ -z "$MUT2" ] || ! mutate_invert_ledger_test "$SCRIPT" "$MUT2"; then
  fail_ "M2 invert the ledger test on # BL-377-REBASELINE-TESTDEBT" "could not build the mutant (reason above)"
else
  check_note m2a "M2 invert the ledger test on # BL-377-REBASELINE-TESTDEBT: the B1 shape (no ledger) prints the note, so B1 would be red" \
    "$MUT2" stale no  yes --backfill-only
  check_note m2b "M2 (same mutant): the A1 shape (ledger present) prints no note, so A1 would be red too" \
    "$MUT2" stale yes no  --backfill-only
fi

echo
echo "Results: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
