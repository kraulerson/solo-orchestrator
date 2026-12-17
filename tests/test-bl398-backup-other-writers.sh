#!/usr/bin/env bash
# tests/test-bl398-backup-other-writers.sh — `## BL-398:` Karl's rulings U1 and V1
# (2026-12-10): `## BL-394:`'s backup-before-replace rule, extended to the other
# upgrade writers that overwrite a project's copy.
#
# U1. The BL-088 source-closure loop in _run_idempotent_backfill copied its
#     scripts over an edited copy with no backup on --backfill-only and on a tier
#     change (only --sync-framework handed such a copy on, `# BL-394-BACKFILL-DEFER`).
#     A copy _bl394_needs_archive says must be kept now gets a verified, no-clobber,
#     dated backup first (`# BL-398-BAK-KEEP`); a backup that does not land refuses
#     loudly, leaves the copy untouched and STOPS the upgrade non-zero, before any
#     tier mutation, so a re-run after the fix finishes it.
# V1. The reference-doc overwrite (`# BL-099-APPLY-STATUS`) and the tool-matrix
#     update (`# BL-333-UPDATE-BAK`) replaced an earlier same-day backup; they now
#     take .bak.<date>.2, .3, … as the script sync does.
#
# CASES
#   B1  --backfill-only, an edited closure script whose row it does not match:
#       one .bak.<date> with the owner's bytes, the copy replaced, rc 0, the line
#       names the backup
#   B2  the same on a tier change (--track standard), and the backup line comes
#       before the tier logic starts ("Reading current project state")
#   B3  --backfill-only, scripts/lib read-only so the backup cannot be written:
#       [FAIL] REFUSING, rc != 0, the copy and its row untouched, no backup, no
#       "backfilled" line for it; writable again, the re-run succeeds
#   B4  the same refusal on a tier change: the tier is NOT changed; the re-run
#       after the fix changes it and keeps the backup
#   B5  an unedited copy (disk == its row, not the framework's): replaced with no
#       backup, on --backfill-only
#   B6  a backup copy that writes part of the file and then fails (a stub `cp`
#       standing in for a full disk): [FAIL] REFUSING, rc != 0, the copy
#       untouched, and the half-written backup removed (`# BL-398-BAK-KEEP`)
#   V1  --sync-framework --apply-doc-updates overwrite --confirm-doc-overwrite,
#       twice on one day: the second backup is .bak.<date>.2, the first intact
#   V2  the tool-matrix update twice on one day: .bak.<date>.2, the first intact
# S1. (Karl's ruling, the pre-backup) a tier change replaces the BL-046 helper
#     libs and the `# BL-320-UP-DETECTOR` helpers only after its commit, where a
#     refusal could not be re-run; those copies are backed up BEFORE the tier
#     mutation instead (`# BL-398-PRE-BAK`), and a failed backup refuses there.
#   H1  edited helpers-core.sh and pending-approval.sh: one backup each, taken
#       before the mutation starts, then both replaced
#   H2  helpers-core.sh's backup cannot be written (scripts/lib 555): [FAIL]
#       REFUSING naming it and the backup path, rc != 0, the tier unchanged in
#       phase-state.json (a --track change writes no tier key to manifest.json,
#       so that file is not checked), no chore(upgrade) commit, the copy
#       byte-identical; the same command re-run after the fix completes: tier
#       changed, one backup kept, the copy replaced
#   H3  an unedited pending-approval.sh (disk == its row): replaced, no backup
#   H4  a "No changes needed" run: no backup is written
#
# One framework mirror per run (scripts/, templates/, init.sh and the seven
# reference docs), carrying a two-commit history of templates/tool-matrix/ so a
# project can hold a version the framework shipped. Only the matrix is tracked,
# as in tests/test-bl333-sync-tool-matrix.sh. Hermetic: mktemp only, CDF_HOME
# points at nothing, no network, no remote. Run as root it FAILS: a 555
# directory stays writable, and B3/B4 rest on one. bash 3.2 safe.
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

echo "== tests/test-bl398-backup-other-writers.sh =="
if ! command -v jq >/dev/null 2>&1; then
  echo "  [FAIL] setup — jq is required"; echo ""; echo "Results: 0 passed, 1 failed"; exit 1
fi
if [ "$(id -u)" = 0 ]; then
  echo "  [FAIL] setup — running as root: a 555 directory stays writable, so B3 and B4 prove nothing"
  echo ""; echo "Results: 0 passed, 1 failed"; exit 1
fi

TOPTMP="$(mktemp -d)"
trap 'chmod -R u+w "$TOPTMP" 2>/dev/null; rm -rf "$TOPTMP"' EXIT INT TERM
newtmp() { mktemp -d "$TOPTMP/fixXXXXXX"; }

DAY="$(date -u +%Y-%m-%d)"
R="scripts/lib/bypass-audit.sh"     # in the BL-088 source-closure set
CLOSURE="lib/tdd-classify.sh lib/phase2-state.sh lib/cdf-refresh.sh run-phase3-validation.sh lib/guardrails.sh lib/bypass-audit.sh lib/bypass-patterns.sh lib/lock.sh"
DOCS="builders-guide governance-framework executive-review cli-setup-addendum user-guide security-scan-guide uat-authoring-guide"
GUIDE="docs/reference/builders-guide.md"
MATRIX="templates/tool-matrix/common.json"

_md5() { if command -v md5 >/dev/null 2>&1; then md5 -q "$1"; else md5sum "$1" | awk '{print $1}'; fi; }
_sha() { shasum -a 256 "$1" | awk '{print $1}'; }
# _baks <proj> <rel> — the backups of <rel>, one name per line.
_baks() { ( cd "$1/$(dirname "$2")" && ls -1 2>/dev/null | command grep -F "$(basename "$2").bak." ) || true; }

# ── The framework mirror, built once ────────────────────────────────────────
FW="$TOPTMP/fw"
mk_fw() {
  local d="" m="$FW/templates/tool-matrix"
  mkdir -p "$FW/docs" && cp -Rp "$REPO_ROOT/scripts" "$REPO_ROOT/templates" "$REPO_ROOT/init.sh" "$FW/" || return 1
  for d in $DOCS; do cp "$REPO_ROOT/docs/$d.md" "$FW/docs/$d.md" || return 1; done
  # templates/tool-matrix/common.json's history: an older shipped version, then today's.
  jq '. + {"bl398_rev": 1}' "$REPO_ROOT/$MATRIX" > "$m/common.json" || return 1
  ( cd "$FW" && git init -q && git config user.email fw@t.local && git config user.name FW \
      && git add templates/tool-matrix && git commit -q -m "matrix, older" ) >/dev/null 2>&1 || return 1
  cp "$m/common.json" "$TOPTMP/matrix.old" || return 1
  cp "$REPO_ROOT/$MATRIX" "$m/common.json" || return 1
  ( cd "$FW" && git add templates/tool-matrix && git commit -q -m "matrix, current" ) >/dev/null 2>&1
}
if ! mk_fw; then
  echo "  [FAIL] setup — could not build the framework mirror"; echo ""; echo "Results: 0 passed, 1 failed"; exit 1
fi

# mk_proj <dir> — a light/personal project holding the framework's eight
# source-closure scripts, its tool matrix (common.json at the OLDER shipped
# version), and no currency block.
mk_proj() {
  local p="$1" rel=""
  mkdir -p "$p/.claude" "$p/scripts/lib" "$p/docs/reference" "$p/templates/tool-matrix"
  printf '%s\n' '{"track":"light","deployment":"personal","poc_mode":null,"current_phase":1,"phases":{}}' > "$p/.claude/phase-state.json"
  printf '%s\n' '{"frameworkVersion":"1.0.0","host":"github","mode":"personal","deployment":"personal","poc_mode":null,"enforcement_level":"strict"}' > "$p/.claude/manifest.json"
  printf '%s\n' '{"context":{"track":"light","platform":"web","language":"python"}}' > "$p/.claude/tool-preferences.json"
  for rel in $CLOSURE; do cp "$FW/scripts/$rel" "$p/scripts/$rel" || return 1; done
  cp "$TOPTMP/matrix.old" "$p/$MATRIX" && cp "$FW/templates/tool-matrix/web.json" "$p/templates/tool-matrix/web.json" || return 1
  ( cd "$p" && git init -q && git config user.email t@t.local && git config user.name T \
      && git add -A && git commit -q -m init ) >/dev/null 2>&1
}

# _set_row <proj> <rel> <sha> — <rel>'s currency.files{} row.
_set_row() {
  jq --arg k "$2" --arg s "$3" '.currency.files[$k].sha256 = $s' "$1/.claude/manifest.json" > "$1/.claude/m" \
    && mv "$1/.claude/m" "$1/.claude/manifest.json"
}
_row() { jq -c --arg k "$2" '.currency.files[$k]' "$1/.claude/manifest.json"; }

OUT=""; RC=0
# upg <proj> <args…> — the mirror's upgrade-project.sh, non-interactive.
upg() {
  local p="$1"; shift
  RC=0
  OUT="$( cd "$p" && env -u GITHUB_BASE_REF HOME="$p/.home" CDF_HOME="$p/.no-such-cdf" SOIF_NONINTERACTIVE=1 SOIF_FRESHNESS_FETCH=0 \
      bash "$FW/scripts/upgrade-project.sh" "$@" </dev/null 2>&1 )" || RC=$?
}
tail4() { printf '%s\n' "$OUT" | tail -4 | tr '\n' ' '; }
_track() { jq -r '.track' "$1/.claude/phase-state.json"; }

# _edited <proj> <tmp> — edit R, its row the framework's sha (what the project
# last received), so _bl394_needs_archive keeps it; the owner's bytes in <tmp>/edited.
_edited() {
  printf '\n# owner edit (BL-398)\n' >> "$1/$R"; cp "$1/$R" "$2/edited"
  _set_row "$1" "$R" "$(_sha "$FW/$R")"
}

# ── B1 ───────────────────────────────────────────────────────────────────────
case_b1() {
  local T="" P="" ok=1; T="$(newtmp)"; P="$T/p"
  mk_proj "$P" || { fail_ "B1" "fixture"; return; }
  _edited "$P" "$T"
  upg "$P" --backfill-only --non-interactive
  [ "$RC" = 0 ] || { ok=0; echo "    rc=$RC: $(tail4)"; }
  cmp -s "$T/edited" "$P/$R.bak.$DAY" || { ok=0; echo "    no $R.bak.$DAY with the owner's bytes (backups: $(_baks "$P" "$R" | tr '\n' ' '))"; }
  [ "$(_baks "$P" "$R" | command grep -c .)" = 1 ] || { ok=0; echo "    not exactly one backup: $(_baks "$P" "$R" | tr '\n' ' ')"; }
  cmp -s "$FW/$R" "$P/$R" || { ok=0; echo "    $R does not hold the framework's bytes"; }
  printf '%s\n' "$OUT" | _gq -F "$R backfilled (BL-088 source-closure) — the copy it replaced is kept as $R.bak.$DAY" \
    || { ok=0; echo "    no line names the backup: $(printf '%s\n' "$OUT" | command grep -F "$R" | head -2 | tr '\n' ' ')"; }
  [ "$ok" = 1 ] && pass "B1: --backfill-only keeps an edited source-closure script as one verified dated .bak, then replaces it, and says so" \
    || fail_ "B1" "see above"
}

# ── B2 ───────────────────────────────────────────────────────────────────────
case_b2() {
  local T="" P="" ok=1 at_bak="" at_tier=""; T="$(newtmp)"; P="$T/p"
  mk_proj "$P" || { fail_ "B2" "fixture"; return; }
  _edited "$P" "$T"
  upg "$P" --track standard --non-interactive
  [ "$RC" = 0 ] || { ok=0; echo "    rc=$RC: $(tail4)"; }
  [ "$(_track "$P")" = standard ] || { ok=0; echo "    fixture: the tier did not change (track $(_track "$P"))"; }
  cmp -s "$T/edited" "$P/$R.bak.$DAY" || { ok=0; echo "    no $R.bak.$DAY with the owner's bytes (backups: $(_baks "$P" "$R" | tr '\n' ' '))"; }
  cmp -s "$FW/$R" "$P/$R" || { ok=0; echo "    $R does not hold the framework's bytes"; }
  at_bak="$(printf '%s\n' "$OUT" | command grep -nF "the copy it replaced is kept as $R.bak.$DAY" | head -1 | cut -d: -f1)"
  at_tier="$(printf '%s\n' "$OUT" | command grep -nF 'Reading current project state' | head -1 | cut -d: -f1)"
  [ -n "$at_bak" ] && [ -n "$at_tier" ] && [ "$at_bak" -lt "$at_tier" ] \
    || { ok=0; echo "    the backup line ($at_bak) does not come before the tier logic ($at_tier)"; }
  [ "$ok" = 1 ] && pass "B2: a tier change keeps an edited source-closure script as a verified dated .bak before the tier logic starts, then replaces it" \
    || fail_ "B2" "see above"
}

# _refusal <label> <args…> — the backup cannot be written (scripts/lib is 555):
# [FAIL] REFUSING, rc != 0, copy and row untouched, no backup. Leaves P, T set.
_refusal() {
  local label="$1"; shift
  local pre="" row=""
  REF_OK=1; T="$(newtmp)"; P="$T/p"
  mk_proj "$P" || { REF_OK=0; echo "    $label: fixture"; return; }
  _edited "$P" "$T"
  pre="$(_md5 "$P/$R")"; row="$(_row "$P" "$R")"
  chmod 555 "$P/scripts/lib"
  upg "$P" "$@"
  chmod 755 "$P/scripts/lib"
  [ "$RC" != 0 ] || { REF_OK=0; echo "    $label: exited 0 although the backup could not be written"; }
  printf '%s\n' "$OUT" | _gq -E "\[FAIL\].*REFUSING to replace $R" || { REF_OK=0; echo "    $label: no [FAIL] REFUSING line: $(tail4)"; }
  printf '%s\n' "$OUT" | _gq -F "$R backfilled" && { REF_OK=0; echo "    $label: still says $R was backfilled"; }
  [ "$(_md5 "$P/$R")" = "$pre" ] || { REF_OK=0; echo "    $label: the edited copy was replaced although its backup did not land"; }
  [ "$(_row "$P" "$R")" = "$row" ] || { REF_OK=0; echo "    $label: its row changed"; }
  [ -z "$(_baks "$P" "$R")" ] || { REF_OK=0; echo "    $label: a backup file is there: $(_baks "$P" "$R" | tr '\n' ' ')"; }
}

# ── B3 ───────────────────────────────────────────────────────────────────────
case_b3() {
  local T="" P="" REF_OK=1
  _refusal "B3" --backfill-only --non-interactive
  upg "$P" --backfill-only --non-interactive
  [ "$RC" = 0 ] || { REF_OK=0; echo "    re-run: rc=$RC: $(tail4)"; }
  cmp -s "$T/edited" "$P/$R.bak.$DAY" || { REF_OK=0; echo "    re-run: no $R.bak.$DAY with the owner's bytes"; }
  cmp -s "$FW/$R" "$P/$R" || { REF_OK=0; echo "    re-run: $R not replaced"; }
  [ "$REF_OK" = 1 ] && pass "B3: --backfill-only refuses when the backup cannot be written — [FAIL], non-zero exit, copy and row untouched — and the re-run after the fix keeps and replaces it" \
    || fail_ "B3" "see above"
}

# ── B4 ───────────────────────────────────────────────────────────────────────
case_b4() {
  local T="" P="" REF_OK=1
  _refusal "B4" --track standard --non-interactive
  [ "$(_track "$P")" = light ] || { REF_OK=0; echo "    the tier changed to $(_track "$P") although the upgrade refused"; }
  upg "$P" --track standard --non-interactive
  [ "$RC" = 0 ] || { REF_OK=0; echo "    re-run: rc=$RC: $(tail4)"; }
  [ "$(_track "$P")" = standard ] || { REF_OK=0; echo "    re-run: the tier did not change"; }
  cmp -s "$T/edited" "$P/$R.bak.$DAY" || { REF_OK=0; echo "    re-run: no $R.bak.$DAY with the owner's bytes"; }
  cmp -s "$FW/$R" "$P/$R" || { REF_OK=0; echo "    re-run: $R not replaced"; }
  [ "$REF_OK" = 1 ] && pass "B4: a tier change refuses before any tier mutation when the backup cannot be written, and the same command re-run after the fix finishes it" \
    || fail_ "B4" "see above"
}

# ── B5 ───────────────────────────────────────────────────────────────────────
case_b5() {
  local T="" P="" ok=1; T="$(newtmp)"; P="$T/p"
  mk_proj "$P" || { fail_ "B5" "fixture"; return; }
  printf '\n# what the project last received\n' >> "$P/$R"
  _set_row "$P" "$R" "$(_sha "$P/$R")"
  upg "$P" --backfill-only --non-interactive
  [ "$RC" = 0 ] || { ok=0; echo "    rc=$RC: $(tail4)"; }
  cmp -s "$FW/$R" "$P/$R" || { ok=0; echo "    $R not replaced"; }
  [ -z "$(_baks "$P" "$R")" ] || { ok=0; echo "    an unedited copy was backed up: $(_baks "$P" "$R" | tr '\n' ' ')"; }
  printf '%s\n' "$OUT" | _gq -E "\[OK\].*$R backfilled \(BL-088 source-closure\)\$" \
    || { ok=0; echo "    the line is not exactly '$R backfilled (BL-088 source-closure)': $(printf '%s\n' "$OUT" | command grep -F "$R" | head -2 | tr '\n' ' ')"; }
  [ "$ok" = 1 ] && pass "B5: an unedited copy (disk == its row) is replaced with no backup" \
    || fail_ "B5" "see above"
}

# ── B6 ───────────────────────────────────────────────────────────────────────
# A 555 directory (B3, B4, H2) lets no fragment exist, so only a copy that writes
# part of the backup and THEN fails can show the fragment is removed. The stub
# `cp` does that for a destination named *.bak.* and runs the real cp otherwise;
# it records each half-write, so the case cannot pass without one having happened.
case_b6() {
  local T="" P="" ok=1 pre="" oldpath="$PATH"; T="$(newtmp)"; P="$T/p"
  mk_proj "$P" || { fail_ "B6" "fixture"; return; }
  _edited "$P" "$T"
  pre="$(_md5 "$P/$R")"
  mkdir -p "$T/bin"
  cat > "$T/bin/cp" <<STUB
#!/bin/bash
prev=""; last=""
for a in "\$@"; do prev="\$last"; last="\$a"; done
case "\$last" in
  *.bak.*) head -c 10 "\$prev" > "\$last" 2>/dev/null; echo "\$last" >> "$T/half-writes"; exit 1 ;;
esac
exec /bin/cp "\$@"
STUB
  chmod +x "$T/bin/cp"
  PATH="$T/bin:$PATH"; upg "$P" --backfill-only --non-interactive; PATH="$oldpath"
  [ -s "$T/half-writes" ] || { ok=0; echo "    fixture: the stub never half-wrote a backup (rc=$RC): $(tail4)"; }
  [ "$RC" != 0 ] || { ok=0; echo "    exited 0 although the backup copy failed"; }
  printf '%s\n' "$OUT" | _gq -E "\[FAIL\].*REFUSING to replace $R" || { ok=0; echo "    no [FAIL] REFUSING line: $(tail4)"; }
  [ "$(_md5 "$P/$R")" = "$pre" ] || { ok=0; echo "    the edited copy was replaced although its backup did not land"; }
  [ -z "$(_baks "$P" "$R")" ] || { ok=0; echo "    the half-written backup was left behind: $(_baks "$P" "$R" | tr '\n' ' ')"; }
  [ "$ok" = 1 ] && pass "B6: a backup that is half-written and then fails is removed, and the upgrade refuses with the copy untouched" \
    || fail_ "B6" "see above"
}

# ── V1 ───────────────────────────────────────────────────────────────────────
case_v1() {
  local T="" P="" ok=1; T="$(newtmp)"; P="$T/p"
  mk_proj "$P" || { fail_ "V1" "fixture"; return; }
  printf 'owner copy A\n' > "$P/$GUIDE"
  upg "$P" --sync-framework --apply-doc-updates overwrite --confirm-doc-overwrite
  [ "$RC" = 0 ] || { ok=0; echo "    first sync rc=$RC: $(tail4)"; }
  [ "$(cat "$P/$GUIDE.bak.$DAY" 2>/dev/null)" = "owner copy A" ] || { ok=0; echo "    fixture: the first overwrite kept no $GUIDE.bak.$DAY"; }
  printf 'owner copy B\n' > "$P/$GUIDE"
  upg "$P" --sync-framework --apply-doc-updates overwrite --confirm-doc-overwrite
  [ "$RC" = 0 ] || { ok=0; echo "    second sync rc=$RC: $(tail4)"; }
  [ "$(cat "$P/$GUIDE.bak.$DAY" 2>/dev/null)" = "owner copy A" ] || { ok=0; echo "    the second overwrite clobbered $GUIDE.bak.$DAY"; }
  [ "$(cat "$P/$GUIDE.bak.$DAY.2" 2>/dev/null)" = "owner copy B" ] || { ok=0; echo "    no $GUIDE.bak.$DAY.2 with the second copy (backups: $(_baks "$P" "$GUIDE" | tr '\n' ' '))"; }
  cmp -s "$FW/docs/builders-guide.md" "$P/$GUIDE" || { ok=0; echo "    $GUIDE not overwritten"; }
  printf '%s\n' "$OUT" | _gq -E "overwrote builders-guide\.md \(backup: .*/$GUIDE\.bak\.$DAY\.2\)" \
    || { ok=0; echo "    the line does not name .bak.$DAY.2: $(printf '%s\n' "$OUT" | command grep -F 'overwrote' | tr '\n' ' ')"; }
  [ "$ok" = 1 ] && pass "V1: a second same-day reference-doc overwrite keeps the first backup and writes .bak.<date>.2" \
    || fail_ "V1" "see above"
}

# ── V2 ───────────────────────────────────────────────────────────────────────
case_v2() {
  local T="" P="" ok=1; T="$(newtmp)"; P="$T/p"
  mk_proj "$P" || { fail_ "V2" "fixture"; return; }
  upg "$P" --sync-framework
  [ "$RC" = 0 ] || { ok=0; echo "    first sync rc=$RC: $(tail4)"; }
  cmp -s "$TOPTMP/matrix.old" "$P/$MATRIX.bak.$DAY" || { ok=0; echo "    fixture: the first update kept no $MATRIX.bak.$DAY"; }
  printf 'first backup, kept\n' > "$P/$MATRIX.bak.$DAY"
  cp "$TOPTMP/matrix.old" "$P/$MATRIX"
  upg "$P" --sync-framework
  [ "$RC" = 0 ] || { ok=0; echo "    second sync rc=$RC: $(tail4)"; }
  [ "$(cat "$P/$MATRIX.bak.$DAY")" = "first backup, kept" ] || { ok=0; echo "    the second update clobbered $MATRIX.bak.$DAY"; }
  cmp -s "$TOPTMP/matrix.old" "$P/$MATRIX.bak.$DAY.2" || { ok=0; echo "    no $MATRIX.bak.$DAY.2 with the older version (backups: $(_baks "$P" "$MATRIX" | tr '\n' ' '))"; }
  cmp -s "$FW/$MATRIX" "$P/$MATRIX" || { ok=0; echo "    $MATRIX not updated"; }
  printf '%s\n' "$OUT" | _gq -E "$MATRIX: updated \(backup: .*$MATRIX\.bak\.$DAY\.2\)" \
    || { ok=0; echo "    the line does not name .bak.$DAY.2: $(printf '%s\n' "$OUT" | command grep -F 'updated (backup' | tr '\n' ' ')"; }
  [ "$ok" = 1 ] && pass "V2: a second same-day tool-matrix update keeps the first backup and writes .bak.<date>.2" \
    || fail_ "V2" "see above"
}

# ── S1: the pre-backup of the helpers a tier change replaces after its commit ─
HC="scripts/lib/helpers-core.sh"
PA="scripts/pending-approval.sh"
# _helper <proj> <rel> <tmp> edited|unedited — <rel> from the framework, then
# edited (its row the framework's sha, so it is kept; the owner's bytes in
# <tmp>/<basename>.edited) or changed with its row equal to the disk.
_helper() {
  mkdir -p "$1/$(dirname "$2")" && cp "$FW/$2" "$1/$2" || return 1
  if [ "$4" = edited ]; then
    printf '\n# owner edit (BL-398 S1)\n' >> "$1/$2"; cp "$1/$2" "$3/$(basename "$2").edited"
    _set_row "$1" "$2" "$(_sha "$FW/$2")"
  else
    printf '\n# what the project last received\n' >> "$1/$2"
    _set_row "$1" "$2" "$(_sha "$1/$2")"
  fi
  ( cd "$1" && git add -A && git commit -q -m "helper $2" ) >/dev/null 2>&1
}
_tier() { jq -c '{track: (.track // null), deployment: (.deployment // null), poc_mode: (.poc_mode // null)}' "$1"; }
_upgrades() { ( cd "$1" && git log --format=%s | command grep -c '^chore(upgrade)' ) || true; }

# ── H1 ───────────────────────────────────────────────────────────────────────
case_h1() {
  local T="" P="" ok=1 r="" at_bak="" at_mut=""; T="$(newtmp)"; P="$T/p"
  mk_proj "$P" && _helper "$P" "$HC" "$T" edited && _helper "$P" "$PA" "$T" edited || { fail_ "H1" "fixture"; return; }
  upg "$P" --track standard --non-interactive
  [ "$RC" = 0 ] || { ok=0; echo "    rc=$RC: $(tail4)"; }
  [ "$(_track "$P")" = standard ] || { ok=0; echo "    fixture: the tier did not change"; }
  for r in "$HC" "$PA"; do
    cmp -s "$T/$(basename "$r").edited" "$P/$r.bak.$DAY" || { ok=0; echo "    no $r.bak.$DAY with the owner's bytes (backups: $(_baks "$P" "$r" | tr '\n' ' '))"; }
    [ "$(_baks "$P" "$r" | command grep -c .)" = 1 ] || { ok=0; echo "    $r: not exactly one backup: $(_baks "$P" "$r" | tr '\n' ' ')"; }
    cmp -s "$FW/$r" "$P/$r" || { ok=0; echo "    $r does not hold the framework's bytes"; }
    at_bak="$(printf '%s\n' "$OUT" | command grep -nF "$r is kept as $r.bak.$DAY" | head -1 | cut -d: -f1)"
    at_mut="$(printf '%s\n' "$OUT" | command grep -nF 'Pre-mutation snapshot' | head -1 | cut -d: -f1)"
    [ -n "$at_bak" ] && [ -n "$at_mut" ] && [ "$at_bak" -lt "$at_mut" ] \
      || { ok=0; echo "    $r: the backup line ($at_bak) does not come before the mutation starts ($at_mut)"; }
  done
  [ "$ok" = 1 ] && pass "H1: a tier change backs up an edited helpers-core.sh and pending-approval.sh once each, before the tier mutation, then replaces them" \
    || fail_ "H1" "see above"
}

# ── H2 ───────────────────────────────────────────────────────────────────────
case_h2() {
  local T="" P="" ok=1 pre="" ps="" n0=""; T="$(newtmp)"; P="$T/p"
  mk_proj "$P" && _helper "$P" "$HC" "$T" edited || { fail_ "H2" "fixture"; return; }
  pre="$(_md5 "$P/$HC")"; ps="$(_tier "$P/.claude/phase-state.json")"; n0="$(_upgrades "$P")"
  chmod 555 "$P/scripts/lib"
  upg "$P" --track standard --non-interactive
  chmod 755 "$P/scripts/lib"
  [ "$RC" != 0 ] || { ok=0; echo "    exited 0 although the backup could not be written"; }
  printf '%s\n' "$OUT" | _gq -E "\[FAIL\].*REFUSING.*$HC.*$HC\.bak\.$DAY" || { ok=0; echo "    no [FAIL] REFUSING line naming $HC and its backup path: $(tail4)"; }
  [ "$(_tier "$P/.claude/phase-state.json")" = "$ps" ] || { ok=0; echo "    phase-state.json's tier changed: $(_tier "$P/.claude/phase-state.json")"; }
  [ "$(_upgrades "$P")" = "$n0" ] || { ok=0; echo "    a chore(upgrade) commit was made"; }
  [ "$(_md5 "$P/$HC")" = "$pre" ] || { ok=0; echo "    the edited $HC was changed"; }
  [ -z "$(_baks "$P" "$HC")" ] || { ok=0; echo "    a backup file is there: $(_baks "$P" "$HC" | tr '\n' ' ')"; }
  upg "$P" --track standard --non-interactive
  [ "$RC" = 0 ] || { ok=0; echo "    re-run: rc=$RC: $(tail4)"; }
  [ "$(_track "$P")" = standard ] || { ok=0; echo "    re-run: the tier did not change"; }
  [ "$(_upgrades "$P")" = "$((n0 + 1))" ] || { ok=0; echo "    re-run: no chore(upgrade) commit"; }
  cmp -s "$T/helpers-core.sh.edited" "$P/$HC.bak.$DAY" || { ok=0; echo "    re-run: no $HC.bak.$DAY with the owner's bytes"; }
  [ "$(_baks "$P" "$HC" | command grep -c .)" = 1 ] || { ok=0; echo "    re-run: not exactly one backup: $(_baks "$P" "$HC" | tr '\n' ' ')"; }
  cmp -s "$FW/$HC" "$P/$HC" || { ok=0; echo "    re-run: $HC not replaced"; }
  [ "$ok" = 1 ] && pass "H2: a pre-backup that cannot be written refuses before the tier mutation — tier, commits and the copy untouched — and the same command re-run after the fix completes the upgrade" \
    || fail_ "H2" "see above"
}

# ── H3 ───────────────────────────────────────────────────────────────────────
case_h3() {
  local T="" P="" ok=1; T="$(newtmp)"; P="$T/p"
  mk_proj "$P" && _helper "$P" "$PA" "$T" unedited || { fail_ "H3" "fixture"; return; }
  upg "$P" --track standard --non-interactive
  [ "$RC" = 0 ] || { ok=0; echo "    rc=$RC: $(tail4)"; }
  cmp -s "$FW/$PA" "$P/$PA" || { ok=0; echo "    $PA not replaced"; }
  [ -z "$(_baks "$P" "$PA")" ] || { ok=0; echo "    an unedited copy was backed up: $(_baks "$P" "$PA" | tr '\n' ' ')"; }
  [ "$ok" = 1 ] && pass "H3: an unedited helper (disk == its row) is replaced on a tier change with no backup" \
    || fail_ "H3" "see above"
}

# ── H4 ───────────────────────────────────────────────────────────────────────
case_h4() {
  local T="" P="" ok=1 pre=""; T="$(newtmp)"; P="$T/p"
  mk_proj "$P" && _helper "$P" "$HC" "$T" edited || { fail_ "H4" "fixture"; return; }
  jq '.track = "standard"' "$P/.claude/phase-state.json" > "$T/x" && mv "$T/x" "$P/.claude/phase-state.json"
  jq '.context.track = "standard"' "$P/.claude/tool-preferences.json" > "$T/x" && mv "$T/x" "$P/.claude/tool-preferences.json"
  pre="$(_md5 "$P/$HC")"
  upg "$P" --track standard --non-interactive
  printf '%s\n' "$OUT" | _gq -F "No changes needed" || { ok=0; echo "    fixture: not a 'No changes needed' run (rc=$RC): $(tail4)"; }
  [ -z "$(_baks "$P" "$HC")" ] || { ok=0; echo "    a 'No changes needed' run wrote a backup: $(_baks "$P" "$HC" | tr '\n' ' ')"; }
  [ "$(_md5 "$P/$HC")" = "$pre" ] || { ok=0; echo "    $HC changed"; }
  [ "$ok" = 1 ] && pass "H4: a 'No changes needed' run writes no backup" \
    || fail_ "H4" "see above"
}

ONLY="${BL398_ONLY:-b1 b2 b3 b4 b5 b6 v1 v2 h1 h2 h3 h4}"
for c in $ONLY; do "case_$c"; done

echo ""
echo "Results: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
