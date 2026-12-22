#!/usr/bin/env bash
# tests/test-bl395-stale-row-repair.sh — `## BL-395:` Karl's ruling R1
# (2026-12-10): --sync-framework repairs a stale currency.files{} row.
#
# Before `## BL-393:` a sync refreshed shipped scripts without moving their
# rows, so a project can hold a row whose sha is older bytes while the disk
# holds the framework's current copy. No later sync changes that file, so no
# sync recorded it, and --plan derived an I11 `fw-drift` item with an empty diff
# and aborted on every run. The repair (`# BL-395-ROW-REPAIR`) rewrites such a
# row, and only such a row: it has a row, the row's sha is not the disk's, and
# the disk's bytes are the framework's copy that this sync installs.
#
# CASES
#   R1  an I11 script (scripts/run-phase3-validation.sh) whose row names older
#       bytes, its disk the framework's: --plan first aborts ("I11 item produced
#       an EMPTY full diff"); --sync-framework then rewrites the row to the
#       disk's sha through the record writer (the manifest is byte-identical to
#       the one the birth writer made), names the file on one line and counts
#       one repair; the next --plan exits 0 and stages nothing for it
#   R2  a real local edit (disk != framework), one with its row current and one
#       with it stale, is NOT repaired: `## BL-394:`'s backup + replace + record
#       is unchanged for both
#   R3  a shipped script with no row, its disk the framework's, gets no row
#   R4  --dry-run over R1's state: the manifest is byte-identical and the run
#       says [would repair] for the file
#   R5  a non-I11 script (scripts/resume.sh) in the stale state: the freshness
#       check's false `local-edit:` and `fw-drift:` items for it are gone after
#       the sync, and --plan names it nowhere
#   R6  a project with no currency block: no block is created, rc 0, no repair
#
# One framework mirror (a git checkout, so the pin is a clean commit) and one
# project born from it — synced once, then given the currency block adoption
# writes — built once and copied per case. Hermetic: mktemp only, CDF_HOME and
# HOME point into the fixture, SOIF_FRESHNESS_FETCH=0, no network, no remote.
# bash 3.2 safe.
set -uo pipefail
unset GITHUB_BASE_REF 2>/dev/null || true
# #422 — pin git's stock template (a configured init.templateDir may carry no hooks/).
_stock_tpl="$(git --exec-path 2>/dev/null)/../../share/git-core/templates"
if [ -d "$_stock_tpl/hooks" ]; then export GIT_TEMPLATE_DIR="$_stock_tpl"; fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PASSED=0
FAILED=0
pass()  { echo "  [PASS] $1"; PASSED=$((PASSED + 1)); }
fail_() { echo "  [FAIL] $1 — $2"; FAILED=$((FAILED + 1)); }
# Reads to EOF (no -q), so a writer under pipefail never takes SIGPIPE (#435).
_gq() { command grep "$@" >/dev/null; }

echo "== tests/test-bl395-stale-row-repair.sh =="
if ! command -v jq >/dev/null 2>&1; then
  echo "  [FAIL] setup — jq is required"; echo ""; echo "Results: 0 passed, 1 failed"; exit 1
fi

TOPTMP="$(mktemp -d)"
trap 'chmod -R u+w "$TOPTMP" 2>/dev/null; rm -rf "$TOPTMP"' EXIT INT TERM
newtmp() { mktemp -d "$TOPTMP/fixXXXXXX"; }

DAY="$(date -u +%Y-%m-%d)"
GATE="scripts/run-phase3-validation.sh"   # an I11 (enforcement) path
PLAIN="scripts/resume.sh"                 # not an I11 path
EDIT_CUR="scripts/check-phase-gate.sh"    # R2: edited, row current
EDIT_OLD="scripts/process-checklist.sh"   # R2: edited, row stale
NOROW="scripts/lib/lock.sh"               # R3
OLD_SHA="$(printf '#!/usr/bin/env bash\necho OLDER-SHIPPED-BYTES\n' | shasum -a 256 | awk '{print $1}')"

_sha() { shasum -a 256 "$1" | awk '{print $1}'; }
_row_sha() { jq -r --arg k "$2" '.currency.files[$k].sha256 // "NO-ROW"' "$1/.claude/manifest.json"; }
# _set_row <proj> <rel> <sha>
_set_row() {
  jq --arg k "$2" --arg s "$3" '.currency.files[$k].sha256 = $s' "$1/.claude/manifest.json" > "$1/.claude/m" \
    && mv "$1/.claude/m" "$1/.claude/manifest.json"
}
_baks() { ( cd "$1/$(dirname "$2")" && ls -1 2>/dev/null | command grep -F "$(basename "$2").bak." ) || true; }

OUT=""; RC=0
# upg <proj> <args…> — the mirror's upgrade-project.sh, non-interactive.
upg() {
  local p="$1"; shift
  RC=0
  OUT="$( cd "$p" && env -u GITHUB_BASE_REF HOME="$p/.home" CDF_HOME="$p/.no-such-cdf" SOIF_NONINTERACTIVE=1 SOIF_FRESHNESS_FETCH=0 \
      bash "$FW/scripts/upgrade-project.sh" "$@" </dev/null 2>&1 )" || RC=$?
}
tail4() { printf '%s\n' "$OUT" | tail -4 | tr '\n' ' '; }
# plan <proj> — --plan; sets RC and OUT, and RUN to the folder it staged.
RUN=""
plan() {
  upg "$1" --plan --non-interactive
  RUN="$(printf '%s\n' "$OUT" | sed -n 's/.*Plan staged: //p' | tail -1)"
}
# _plan_names <rel> — rc 0 if the staged plan has an item for <rel> or a notice naming it.
_plan_names() {
  [ "$(jq -r --arg p "$1" '[.items[] | select(.path == $p)] | length' "$RUN/manifest.json")" != 0 ] && return 0
  command grep -F "$1" "$RUN/UPDATE-PLAN.md" | _gq -E '^- \((kept|local-edit)\)'
}
# detect <proj> — the freshness check's items, one TSV line each.
detect() {
  ( export SOIF_FRESHNESS_FETCH=0
    . "$FW/scripts/lib/freshness-detect.sh" \
      && soif_freshness_detect "$1" "$1/.claude/manifest.json" "$FW" "$FW/init.sh" "$1/.no-such-cdf" ) 2>/dev/null
}
_repair_line() { printf '%s\n' "$OUT" | _gq -F "repaired stale currency.files{} row: $1 "; }

# ── The framework mirror and the born project, built once ───────────────────
FW="$TOPTMP/fw"
BORN="$TOPTMP/born"
NOBLOCK="$TOPTMP/noblock"
mk_fw() {
  mkdir -p "$FW/templates" || return 1
  cp "$REPO_ROOT/init.sh" "$FW/init.sh" && cp -R "$REPO_ROOT/scripts" "$FW/scripts" && cp -R "$REPO_ROOT/docs" "$FW/docs" \
    && cp -R "$REPO_ROOT/templates/generated" "$FW/templates/generated" && cp -R "$REPO_ROOT/templates/semgrep" "$FW/templates/semgrep" \
    && cp "$REPO_ROOT/templates/project-intake.md" "$FW/templates/project-intake.md" || return 1
  ( cd "$FW" && git init -q && git config user.email fw@t.local && git config user.name FW \
      && git add -A && git commit -q -m "fake framework HEAD" ) >/dev/null 2>&1
}
mk_born() {
  local blk=""
  mkdir -p "$BORN/.claude" "$BORN/scripts/lib" "$BORN/docs/reference" || return 1
  printf '%s\n' '{"track":"light","deployment":"personal","poc_mode":null,"current_phase":1,"phases":{}}' > "$BORN/.claude/phase-state.json"
  printf '%s\n' '{"frameworkVersion":"1.0.0","host":"github","mode":"personal","deployment":"personal","poc_mode":null,"enforcement_level":"strict"}' > "$BORN/.claude/manifest.json"
  printf '%s\n' '{"context":{"track":"light","platform":"web","language":"python"}}' > "$BORN/.claude/tool-preferences.json"
  ( cd "$BORN" && git init -q && git config user.email t@t.local && git config user.name T \
      && git add -A && git commit -q -m init ) >/dev/null 2>&1 || return 1
  upg "$BORN" --sync-framework
  [ "$RC" = 0 ] || { echo "    born sync rc=$RC: $(tail4)"; return 1; }
  cp -Rp "$BORN" "$NOBLOCK" || return 1
  blk="$( . "$FW/scripts/lib/currency-manifest.sh" \
          && soif_currency_block "$FW/init.sh" "$FW" "$BORN" python "$FW" unknown:adopted )" || return 1
  jq --argjson c "$blk" '.currency = $c' "$BORN/.claude/manifest.json" > "$TOPTMP/m" && mv "$TOPTMP/m" "$BORN/.claude/manifest.json" || return 1
  jq -e --arg a "$GATE" --arg b "$PLAIN" --arg c "$NOROW" --arg d "$EDIT_CUR" --arg e "$EDIT_OLD" \
    '.currency.files | has($a) and has($b) and has($c) and has($d) and has($e)' "$BORN/.claude/manifest.json" >/dev/null
}
if ! mk_fw || ! mk_born; then
  echo "  [FAIL] setup — could not build the framework mirror and the born project"; echo ""; echo "Results: 0 passed, 1 failed"; exit 1
fi
# copy <dir> — a fresh copy of the born project at <dir>.
copy() { cp -Rp "$BORN" "$1"; }

# ── R1 ───────────────────────────────────────────────────────────────────────
case_r1() {
  local T="" P="" ok=1 cmd=""; T="$(newtmp)"; P="$T/p"
  copy "$P" || { fail_ "R1" "fixture"; return; }
  cp "$P/.claude/manifest.json" "$T/m0"
  cmp -s "$FW/$GATE" "$P/$GATE" || { fail_ "R1" "fixture: $GATE is not the framework's copy"; return; }
  _set_row "$P" "$GATE" "$OLD_SHA"
  # The defect, as `## BL-395:` measured it.
  plan "$P"
  { [ "$RC" = 1 ] && printf '%s\n' "$OUT" | _gq -F 'I11 item produced an EMPTY full diff' \
      && printf '%s\n' "$OUT" | _gq -F "fw-drift:$GATE"; } \
    || { ok=0; echo "    fixture: --plan did not abort on the stale row (rc=$RC): $(tail4)"; }
  # Karl's CC1: the abort names the stale row and its repair, not a missing diff arm
  # (`# BL-395-PLAN-CAUSE`). The repair is the command the message prints, run as
  # printed from the project folder, so a command that would be refused fails here.
  { printf '%s\n' "$OUT" | _gq -F "Cause: a stale currency.files{} row. .claude/manifest.json's row for $GATE" \
      && ! printf '%s\n' "$OUT" | _gq -F 'Cause: no arm of'; } \
    || { ok=0; echo "    the abort does not name the stale row: $(printf '%s\n' "$OUT" | command grep -F 'Cause' | head -2 | tr '\n' ' ')"; }
  cmd="$(printf '%s\n' "$OUT" | sed -n 's/^plan:   \(bash ".*\/scripts\/upgrade-project\.sh" --sync-framework\)$/\1/p' | head -1)"
  [ -n "$cmd" ] || { ok=0; echo "    the abort prints no framework-copy --sync-framework command: $(printf '%s\n' "$OUT" | command grep -F 'sync-framework' | head -2 | tr '\n' ' ')"; }
  RC=0
  OUT="$( cd "$P" && env -u GITHUB_BASE_REF HOME="$P/.home" CDF_HOME="$P/.no-such-cdf" SOIF_NONINTERACTIVE=1 SOIF_FRESHNESS_FETCH=0 \
      bash -c "${cmd:-false}" </dev/null 2>&1 )" || RC=$?
  [ "$RC" = 0 ] || { ok=0; echo "    sync rc=$RC: $(tail4)"; }
  [ "$(_row_sha "$P" "$GATE")" = "$(_sha "$P/$GATE")" ] || { ok=0; echo "    $GATE row is $(_row_sha "$P" "$GATE"), not the disk's sha"; }
  cmp -s "$T/m0" "$P/.claude/manifest.json" \
    || { ok=0; echo "    the manifest is not the one the birth writer made: $(diff "$T/m0" "$P/.claude/manifest.json" | head -6 | tr '\n' ' ')"; }
  _repair_line "$GATE" || { ok=0; echo "    no line names the repaired row: $(printf '%s\n' "$OUT" | command grep -F 'currency.files' | head -3 | tr '\n' ' ')"; }
  [ "$(printf '%s\n' "$OUT" | command grep -c 'repaired stale currency.files{} row: ')" = 1 ] \
    || { ok=0; echo "    not exactly one repair line: $(printf '%s\n' "$OUT" | command grep 'repaired stale' | head -3 | tr '\n' ' ')"; }
  printf '%s\n' "$OUT" | _gq -F 'repaired 1 stale currency.files{} row(s)' || { ok=0; echo "    no summary count of 1"; }
  plan "$P"
  if [ "$RC" != 0 ] || [ -z "$RUN" ] || [ ! -f "$RUN/manifest.json" ]; then
    ok=0; echo "    --plan after the sync rc=$RC: $(printf '%s\n' "$OUT" | command grep -E 'ABORT|FAIL' | head -2 | tr '\n' ' ')"
  elif _plan_names "$GATE"; then
    ok=0; echo "    --plan still names $GATE"
  fi
  [ "$ok" = 1 ] && pass "R1: a stale row on an I11 script whose disk is the framework's copy is rewritten to the disk's sha through the record writer, named and counted, and --plan no longer aborts" \
    || fail_ "R1" "see above"
}

# ── R2 ───────────────────────────────────────────────────────────────────────
case_r2() {
  local T="" P="" ok=1 r=""; T="$(newtmp)"; P="$T/p"
  copy "$P" || { fail_ "R2" "fixture"; return; }
  printf '\n# owner edit (BL-395 R2)\n' >> "$P/$EDIT_CUR"; cp "$P/$EDIT_CUR" "$T/cur.edited"
  _set_row "$P" "$EDIT_CUR" "$(_sha "$FW/$EDIT_CUR")"
  printf '\n# owner edit (BL-395 R2)\n' >> "$P/$EDIT_OLD"; cp "$P/$EDIT_OLD" "$T/old.edited"
  _set_row "$P" "$EDIT_OLD" "$OLD_SHA"
  upg "$P" --sync-framework
  [ "$RC" = 0 ] || { ok=0; echo "    sync rc=$RC: $(tail4)"; }
  cmp -s "$T/cur.edited" "$P/$EDIT_CUR.bak.$DAY" || { ok=0; echo "    $EDIT_CUR (row current): no .bak.$DAY with the owner's bytes ($(_baks "$P" "$EDIT_CUR" | tr '\n' ' '))"; }
  cmp -s "$T/old.edited" "$P/$EDIT_OLD.bak.$DAY" || { ok=0; echo "    $EDIT_OLD (row stale): no .bak.$DAY with the owner's bytes ($(_baks "$P" "$EDIT_OLD" | tr '\n' ' '))"; }
  for r in "$EDIT_CUR" "$EDIT_OLD"; do
    cmp -s "$FW/$r" "$P/$r" || { ok=0; echo "    $r was not replaced"; }
    [ "$(_row_sha "$P" "$r")" = "$(_sha "$FW/$r")" ] || { ok=0; echo "    $r row is not the framework's sha"; }
    ! _repair_line "$r" || { ok=0; echo "    a real local edit was reported as a repaired row: $r"; }
  done
  ! printf '%s\n' "$OUT" | _gq -F 'stale currency.files{} row' || { ok=0; echo "    a repair was reported: $(printf '%s\n' "$OUT" | command grep -F 'stale currency.files' | head -2 | tr '\n' ' ')"; }
  [ "$ok" = 1 ] && pass "R2: a real local edit, its row current or stale, is not repaired; BL-394 keeps a backup, replaces it and records the new row" \
    || fail_ "R2" "see above"
}

# ── R3 ───────────────────────────────────────────────────────────────────────
case_r3() {
  local T="" P="" ok=1; T="$(newtmp)"; P="$T/p"
  copy "$P" || { fail_ "R3" "fixture"; return; }
  cmp -s "$FW/$NOROW" "$P/$NOROW" || { fail_ "R3" "fixture: $NOROW is not the framework's copy"; return; }
  jq --arg k "$NOROW" 'del(.currency.files[$k])' "$P/.claude/manifest.json" > "$T/m" && mv "$T/m" "$P/.claude/manifest.json"
  upg "$P" --sync-framework
  [ "$RC" = 0 ] || { ok=0; echo "    sync rc=$RC: $(tail4)"; }
  [ "$(_row_sha "$P" "$NOROW")" = NO-ROW ] || { ok=0; echo "    $NOROW gained a row: $(jq -c --arg k "$NOROW" '.currency.files[$k]' "$P/.claude/manifest.json")"; }
  ! printf '%s\n' "$OUT" | _gq -F 'stale currency.files{} row' || { ok=0; echo "    a repair was reported"; }
  [ "$ok" = 1 ] && pass "R3: a shipped script with no row, its disk the framework's copy, gets no row" \
    || fail_ "R3" "see above"
}

# ── R4 ───────────────────────────────────────────────────────────────────────
case_r4() {
  local T="" P="" ok=1; T="$(newtmp)"; P="$T/p"
  copy "$P" || { fail_ "R4" "fixture"; return; }
  _set_row "$P" "$GATE" "$OLD_SHA"
  cp "$P/.claude/manifest.json" "$T/m0"
  upg "$P" --sync-framework --dry-run
  [ "$RC" = 0 ] || { ok=0; echo "    dry-run rc=$RC: $(tail4)"; }
  cmp -s "$T/m0" "$P/.claude/manifest.json" || { ok=0; echo "    the dry run changed the manifest"; }
  printf '%s\n' "$OUT" | _gq -F "[would repair] stale currency.files{} row: $GATE " \
    || { ok=0; echo "    no [would repair] line for $GATE: $(printf '%s\n' "$OUT" | command grep -F 'currency.files' | head -3 | tr '\n' ' ')"; }
  ! _repair_line "$GATE" || { ok=0; echo "    the dry run says it repaired the row"; }
  [ "$ok" = 1 ] && pass "R4: --dry-run over a stale row writes nothing and says [would repair]" \
    || fail_ "R4" "see above"
}

# ── R5 ───────────────────────────────────────────────────────────────────────
case_r5() {
  local T="" P="" ok=1 items=""; T="$(newtmp)"; P="$T/p"
  copy "$P" || { fail_ "R5" "fixture"; return; }
  cmp -s "$FW/$PLAIN" "$P/$PLAIN" || { fail_ "R5" "fixture: $PLAIN is not the framework's copy"; return; }
  _set_row "$P" "$PLAIN" "$OLD_SHA"
  items="$(detect "$P")"
  { printf '%s\n' "$items" | _gq -F "local-edit:$PLAIN" && printf '%s\n' "$items" | _gq -F "fw-drift:$PLAIN"; } \
    || { ok=0; echo "    fixture: the freshness check does not report the stale row: $(printf '%s\n' "$items" | cut -f1 | tr '\n' ' ')"; }
  upg "$P" --sync-framework
  [ "$RC" = 0 ] || { ok=0; echo "    sync rc=$RC: $(tail4)"; }
  _repair_line "$PLAIN" || { ok=0; echo "    no line names the repaired row"; }
  items="$(detect "$P")"
  ! printf '%s\n' "$items" | _gq -F ":$PLAIN" || { ok=0; echo "    the freshness check still reports $PLAIN: $(printf '%s\n' "$items" | command grep -F "$PLAIN" | cut -f1 | tr '\n' ' ')"; }
  plan "$P"
  if [ "$RC" != 0 ] || [ -z "$RUN" ] || [ ! -f "$RUN/manifest.json" ]; then
    ok=0; echo "    --plan rc=$RC: $(tail4)"
  elif _plan_names "$PLAIN"; then
    ok=0; echo "    --plan still names $PLAIN"
  fi
  [ "$ok" = 1 ] && pass "R5: a non-I11 script's stale row is repaired, and the freshness check's false local-edit and drift items for it are gone" \
    || fail_ "R5" "see above"
}

# ── R6 ───────────────────────────────────────────────────────────────────────
case_r6() {
  local T="" P="" ok=1; T="$(newtmp)"; P="$T/p"
  cp -Rp "$NOBLOCK" "$P" || { fail_ "R6" "fixture"; return; }
  upg "$P" --sync-framework
  [ "$RC" = 0 ] || { ok=0; echo "    sync rc=$RC: $(tail4)"; }
  [ "$(jq -r 'has("currency")' "$P/.claude/manifest.json")" = false ] || { ok=0; echo "    a currency block was created"; }
  ! printf '%s\n' "$OUT" | _gq -F 'stale currency.files{} row' || { ok=0; echo "    a repair was reported"; }
  [ "$ok" = 1 ] && pass "R6: a project with no currency block gains none and the sync succeeds" \
    || fail_ "R6" "see above"
}

# ── R7 ───────────────────────────────────────────────────────────────────────
# The repair's failure path: the record writer cannot write the manifest (its
# temp file's name is taken by a directory). The sync must end non-zero, name the
# repair (not "the files it wrote"), and leave the stale row as it was.
case_r7() {
  local T="" P="" ok=1; T="$(newtmp)"; P="$T/p"
  copy "$P" || { fail_ "R7" "fixture"; return; }
  _set_row "$P" "$GATE" "$OLD_SHA"
  mkdir "$P/.claude/manifest.json.tmp"
  upg "$P" --sync-framework
  rmdir "$P/.claude/manifest.json.tmp" 2>/dev/null
  [ "$RC" != 0 ] || { ok=0; echo "    exited 0 although the repair could not be written"; }
  printf '%s\n' "$OUT" | _gq -F 'FAILED to repair the stale currency.files{} rows' || { ok=0; echo "    no FAILED line for the repair: $(tail4)"; }
  printf '%s\n' "$OUT" | _gq -F 'the stale currency.files{} rows it found could NOT be repaired' || { ok=0; echo "    the closing line does not name the repair: $(tail4)"; }
  ! printf '%s\n' "$OUT" | _gq -F 'the files it wrote are NOT recorded' || { ok=0; echo "    the closing line blames the files the sync wrote"; }
  [ "$(_row_sha "$P" "$GATE")" = "$OLD_SHA" ] || { ok=0; echo "    the stale row changed: $(_row_sha "$P" "$GATE")"; }
  ! _repair_line "$GATE" || { ok=0; echo "    a failed repair was reported as done"; }
  [ "$ok" = 1 ] && pass "R7: a repair the record writer cannot write ends the sync non-zero, names the repair, and leaves the row as it was" \
    || fail_ "R7" "see above"
}

# ── R8 ───────────────────────────────────────────────────────────────────────
# The abort keeps its original cause for every other state: with no roots given,
# with a row equal to the disk, and with a disk that is not the framework's copy.
case_r8() {
  local T="" P="" ok=1 out=""; T="$(newtmp)"; P="$T/p"
  copy "$P" || { fail_ "R8" "fixture"; return; }
  _abort() { ( . "$FW/scripts/lib/plan-staging.sh" && _soif_plan_payload_abort "fw-drift:$GATE" M update "$GATE" "$@" ) 2>&1; }
  out="$(_abort)"
  printf '%s\n' "$out" | _gq -F 'Cause: no arm of' || { ok=0; echo "    no roots: the original cause is gone: $(printf '%s\n' "$out" | command grep -F Cause)"; }
  out="$(_abort "$P" "$FW")"
  printf '%s\n' "$out" | _gq -F 'Cause: no arm of' || { ok=0; echo "    row == disk: reported as stale: $(printf '%s\n' "$out" | command grep -F Cause)"; }
  printf '\n# owner edit (BL-395 R8)\n' >> "$P/$GATE"; _set_row "$P" "$GATE" "$OLD_SHA"
  out="$(_abort "$P" "$FW")"
  printf '%s\n' "$out" | _gq -F 'Cause: no arm of' || { ok=0; echo "    disk != framework: reported as stale: $(printf '%s\n' "$out" | command grep -F Cause)"; }
  [ "$ok" = 1 ] && pass "R8: the --plan abort keeps its original cause when the row matches the disk, the disk is not the framework's copy, or no roots are given" \
    || fail_ "R8" "see above"
}

ONLY="${BL395_ONLY:-r1 r2 r3 r4 r5 r6 r7 r8}"
for c in $ONLY; do "case_$c"; done

echo ""
echo "Results: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
