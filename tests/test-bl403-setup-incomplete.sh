#!/usr/bin/env bash
# tests/test-bl403-setup-incomplete.sh — `## BL-403:` part (b). init.sh ends
# "Setup INCOMPLETE" with a non-zero exit (the `## BL-064:` contract) when the
# Development Guardrails were not installed, or when Solo's own session-hook
# roster did not register — and NOT when verify-install.sh merely reports
# manual issues.
#
# G1   the Guardrails clone fails (no network): INCOMPLETE, rc != 0, the summary
#      names the clone and its remedy, and the project is in place and usable
# G2   the Guardrails installer exits non-zero after writing its manifest (the
#      real one's hook-generation failure point): INCOMPLETE, and no
#      "installed and configured" line
# G2b  the installer exits 0 but writes no .claude/manifest.json: INCOMPLETE
# G3   the roster does not register (the installer left .claude/settings.json
#      with a hooks list where an object belongs): INCOMPLETE
# G4   control: a good Guardrails clone gives "Setup Complete", rc 0
# G5   control: verify-install.sh reports a manual issue (it exits 1) and the
#      Guardrails are fine: still "Setup Complete", rc 0
# G1r  the clone failure's printed recipe, run as printed (bash -c, from the
#      project folder): the Guardrails hooks are in, and every Solo manifest key
#      is back beside the installer's (the installer rewrites the manifest)
# G1k  the recipe re-run after a half-finished attempt (a saved copy exists and
#      the manifest was already rewritten): the saved copy is kept, not
#      overwritten, so Solo's keys still come back
# G2r  the same for the install failure, once its cause is fixed
# G1 and G3 also assert the summary does NOT print the host-setup advice
# (scripts/check-gate.sh --repair): only a host failure gets it. G1 also
# asserts the installer line reads /dev/null and the remedy says to commit;
# G3 that the receipt names all 13 roster scripts it did not find.
#
# THIS FILE RUNS init.sh, so it lives in the full lane only (CLAUDE.md's
# membership rule).
#
# Hermetic: HOME is a temp dir per case; the Guardrails clone, where a case has
# one, is a STUB whose scripts/init.sh does only what the case needs; the
# global git config rewrites https://github.com/ to a path that does not exist,
# so the clone init.sh attempts (and verify-install.sh's --auto-fix clone)
# fails with no network; no remote is created (--no-remote-creation);
# AUTO_INSTALL_TOOLS=N. bash 3.2 safe.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INIT_SH="$REPO_ROOT/init.sh"
PASSED=0; FAILED=0; SKIPPED=0
pass()  { echo "  [PASS] $1"; PASSED=$((PASSED + 1)); }
fail_() { echo "  [FAIL] $1 — $2"; FAILED=$((FAILED + 1)); }
skip()  { echo "  [SKIP] $1 — $2"; SKIPPED=$((SKIPPED + 1)); }
finish() { echo ""; echo "Results: $PASSED passed, $FAILED failed, $SKIPPED skipped"; [ "$FAILED" -eq 0 ]; exit $?; }

echo "== BL-403 (b) — Setup INCOMPLETE when the Guardrails or the hook roster fail =="
for t in git jq; do
  command -v "$t" >/dev/null 2>&1 || { skip "every case" "$t is not on PATH"; finish; }
done
WORK="$(mktemp -d)"
[ -n "$WORK" ] && [ -d "$WORK" ] || { echo "FATAL: mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT

export AUTO_INSTALL_TOOLS=N GIT_TERMINAL_PROMPT=0
unset CDF_HOME CLAUDE_CONFIG_DIR XDG_CONFIG_HOME SOLO_PR_REVIEW_ATTESTED SOLO_PR_REVIEW_ATTESTED_REASON GITHUB_BASE_REF

# The global git config every init run reads. The insteadOf sends the
# Guardrails URL to a path that does not exist, so a clone fails at once.
cat > "$WORK/gitconfig" <<EOF
[user]
  email = bl403@example.invalid
  name = BL403 T
[init]
  defaultBranch = main
[url "$WORK/no-such-host/"]
  insteadOf = https://github.com/
EOF

# _stub DIR MODE — a fake Guardrails clone. Its installer, run by init.sh from
# the project folder:
#   ok          writes .claude/manifest.json and merges a hooks object into
#               .claude/settings.json, exit 0
#   manual      as ok, and leaves a .git/hooks/pre-push that init.sh will not
#               replace, which verify-install.sh reports as a manual issue
#   fail        writes the manifest, then exits 1 — where the real installer
#               stops when generate_settings_json fails
#   nomanifest  writes nothing, exit 0
#   badsettings writes the manifest and leaves .claude/settings.json with
#               "hooks": [] — a shape the roster's jq edits cannot extend
_stub() {
  local d="$1" mode="$2"
  mkdir -p "$d/scripts" || return 1
  git -C "$d" init -q . >/dev/null 2>&1 || return 1
  printf '9.9.9\n' > "$d/FRAMEWORK_VERSION"
  cat > "$d/scripts/init.sh" <<STUB
#!/usr/bin/env bash
set -euo pipefail
mode="$mode"
profile=""
while [ \$# -gt 0 ]; do case "\$1" in --profile) shift; profile="\${1:-}" ;; esac; shift || true; done
[ "\$mode" = nomanifest ] && exit 0
mkdir -p .claude
# Written with '>', as the real installer does: Solo's keys are dropped. The
# failing installer leaves a different frameworkVersion, so a recipe that let
# the committed manifest win over the installer's keys is caught (G2r).
fv="9.9.9-stub"; [ "\$mode" = fail ] && fv="9.9.9-failed"
printf '{"frameworkVersion":"%s","profile":"%s"}\n' "\$fv" "\$profile" > .claude/manifest.json
if [ "\$mode" = fail ]; then
  echo "ERROR: generate_settings_json produced invalid JSON (stub)" >&2
  exit 1
fi
if [ "\$mode" = badsettings ]; then
  jq '.hooks = []' .claude/settings.json > .claude/settings.json.tmp
  mv .claude/settings.json.tmp .claude/settings.json
  exit 0
fi
H='{"type":"command","command":"bash .claude/framework/hooks/stub-hook.sh"}'
# Appended to SessionStart, as the real 4.6.0 installer appends; replacing the
# event array would wipe Solo's roster, which restored() now checks.
jq --argjson h "\$H" '.hooks = (.hooks // {}) | .hooks.SessionStart = ((.hooks.SessionStart // []) + [{"hooks":[\$h]}])' .claude/settings.json > .claude/settings.json.tmp
mv .claude/settings.json.tmp .claude/settings.json
if [ "\$mode" = manual ]; then
  printf '#!/bin/sh\nexit 0\n' > .git/hooks/pre-push
  chmod +x .git/hooks/pre-push
fi
exit 0
STUB
}

# SRC_OK — a committed good stub, the repository the G1 recipe's clone line
# reaches (its URL is rewritten here, so the printed line runs unchanged).
SRC_OK="$WORK/src-ok"
_stub "$SRC_OK" ok || { echo "FATAL: could not make $SRC_OK" >&2; exit 1; }
( cd "$SRC_OK" && GIT_CONFIG_GLOBAL="$WORK/gitconfig" git add FRAMEWORK_VERSION scripts/init.sh && GIT_CONFIG_GLOBAL="$WORK/gitconfig" git commit -q -m stub ) >/dev/null 2>&1 \
  || { echo "FATAL: could not commit $SRC_OK" >&2; exit 1; }
cat > "$WORK/gitconfig-recipe" <<EOF
[user]
  email = bl403@example.invalid
  name = BL403 T
[url "$SRC_OK"]
  insteadOf = https://github.com/kraulerson/claude-dev-framework.git
EOF

# run_init TAG [STUB_MODE] — a real init.sh into $WORK/TAG/proj with HOME at
# $WORK/TAG/home. No STUB_MODE: no Guardrails clone in that HOME.
# Output in $WORK/TAG/init.log; exit code in INIT_RC.
INIT_RC=0
run_init() {
  local tag="$1" mode="${2:-}" d="$WORK/$1"
  mkdir -p "$d/home" || return 1
  if [ -n "$mode" ]; then _stub "$d/home/.claude-dev-framework" "$mode" || return 1; fi
  ( cd "$d" && HOME="$d/home" GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
      bash "$INIT_SH" --non-interactive --project "bl403-$tag" --platform web \
      --language typescript --project-dir "$d/proj" --track light --deployment personal \
      --git-host github --visibility private --no-remote-creation ) </dev/null >"$d/init.log" 2>&1
  INIT_RC=$?
}
# summary TAG — the Setup INCOMPLETE section of the log, colour codes removed
# (BSD sed has no \x escape, so ESC is a literal byte).
ESC="$(printf '\033')"
summary() { sed -n '/Setup INCOMPLETE/,$p' "$WORK/$1/init.log" | sed "s/${ESC}\[[0-9;]*m//g"; }
complete_banner() { grep -q 'Setup Complete' "$WORK/$1/init.log"; }
incomplete_banner() { grep -q 'Setup INCOMPLETE' "$WORK/$1/init.log"; }
logtail() { tail -12 "$WORK/$1/init.log" | sed "s/${ESC}\[[0-9;]*m//g" | cut -c1-160 | tr '\n' '|'; }
# recipe TAG — the remedy lines the summary prints, exactly as printed.
recipe() { summary "$1" | sed -n '/run these lines from the project folder:/,/The last line puts/p' | sed '1d;$d'; }
# sgrep / rgrep TAG GREP-ARGS... — grep the summary / the recipe through a
# file, never a pipe: `grep -q` exits at its first match, and under pipefail
# the writer's SIGPIPE turns a match into a failure (it did, in G1).
sgrep() { local t="$1"; shift; summary "$t" > "$WORK/$t/summary.txt"; grep "$@" "$WORK/$t/summary.txt"; }
rgrep() { local t="$1"; shift; recipe "$t" > "$WORK/$t/recipe.txt"; grep "$@" "$WORK/$t/recipe.txt"; }
# run_recipe TAG — run them with bash -c from the project folder, the way a
# person pastes them. The clone line's URL is rewritten to SRC_OK, a local
# repository holding a good stub, so no network is reached. rc in RECIPE_RC.
RECIPE_RC=0
run_recipe() {
  local d="$WORK/$1" r
  r="$(recipe "$1")"
  [ -n "$r" ] || { RECIPE_RC=99; return; }
  ( cd "$d/proj" && HOME="$d/home" GIT_CONFIG_GLOBAL="$WORK/gitconfig-recipe" GIT_CONFIG_NOSYSTEM=1 \
      bash -c "$r" ) </dev/null >"$d/recipe.log" 2>&1
  RECIPE_RC=$?
}
# restored TAG — after the recipe: the Guardrails hooks are in settings.json,
# every Solo key the scaffold commit had is back, and the installer's keys are
# there too (it wins where both have one).
restored() {
  local p="$WORK/$1/proj" head
  head="$(git -C "$p" show HEAD:.claude/manifest.json 2>/dev/null)" || return 1
  jq -e '[.hooks[]?[]?.hooks[]?.command | strings] | any(contains("stub-hook.sh"))' "$p/.claude/settings.json" >/dev/null 2>&1 || return 1
  usable "$1" || return 1   # Solo's roster is still registered beside the Guardrails hooks
  [ ! -e "$p/.claude/manifest.solo.json" ] || return 1   # the saved copy is cleaned up
  jq -e --argjson h "$head" '
      ([ "deployment","enforcement_level","host","mode","poc_mode","soloFrameworkCommit","currency","tldr_mode" ]
        + (if ($h | has("remote_url")) then ["remote_url"] else [] end)) as $solo
      | . as $m
      | all($solo[]; . as $k | ($h | has($k)) and ($m | has($k)))
        and .profile == "web-app" and .frameworkVersion == "9.9.9-stub"' "$p/.claude/manifest.json" >/dev/null 2>&1
}

# usable TAG — the scaffold is in place and Solo's roster registered.
usable() {
  local p="$WORK/$1/proj"
  [ -f "$p/CLAUDE.md" ] && [ -f "$p/scripts/verify-install.sh" ] && [ -d "$p/.git" ] \
    && jq -e '[.hooks.SessionStart[]?.hooks[]?.command | strings] | any(test("session-version-check.sh"))' "$p/.claude/settings.json" >/dev/null 2>&1
}

# ── G1: the clone fails ──────────────────────────────────────────────────
run_init g1
if [ "$INIT_RC" -ne 0 ] && incomplete_banner g1 && ! complete_banner g1 \
   && sgrep g1 -q 'Development Guardrails clone' \
   && rgrep g1 -qF 'git clone https://github.com/kraulerson/claude-dev-framework.git "' \
   && rgrep g1 -qE '/scripts/init\.sh" --profile web-app </dev/null$' \
   && sgrep g1 -qF 'Then commit the files those lines changed under .claude/' \
   && sgrep g1 -qF '.claude-backup/, which git ignores, can be deleted' \
   && ! sgrep g1 -qF 'scripts/check-gate.sh --repair' \
   && usable g1; then
  pass "G1: clone fails → Setup INCOMPLETE, rc=$INIT_RC, the summary names the clone and its remedy and not the host advice, the project is in place"
else
  fail_ "G1" "rc=$INIT_RC usable=$(usable g1 && echo yes || echo no) summary='$(sgrep g1 -E '^ *[0-9]+\.' | tr '\n' '|')' tail: $(logtail g1)"
fi
# G1r: the printed recipe, run as printed, clones, installs, and keeps Solo's keys.
run_recipe g1
if [ "$RECIPE_RC" -eq 0 ] && restored g1; then
  pass "G1r: the clone remedy, run as printed, installs the Guardrails and every Solo manifest key is back"
else
  fail_ "G1r" "recipe rc=$RECIPE_RC keys=$(jq -c 'keys' "$WORK/g1/proj/.claude/manifest.json" 2>/dev/null) recipe='$(recipe g1 | tr '\n' '|')' log: $(tail -3 "$WORK/g1/recipe.log" 2>/dev/null | tr '\n' '|')"
fi

# ── G1k: the recipe re-run after a half-finished attempt ─────────────────
# An earlier attempt saved .claude/manifest.solo.json and then stopped after the
# installer had rewritten .claude/manifest.json. Re-running the recipe must keep
# that saved copy; copying the rewritten manifest over it would lose Solo's keys.
run_init g1k
k_p="$WORK/g1k/proj/.claude"
if [ -f "$k_p/manifest.json" ] \
   && jq '.bl403_saved_earlier = "kept"' "$k_p/manifest.json" > "$k_p/manifest.solo.json" \
   && printf '{"frameworkVersion":"9.9.9-stub","profile":"web-app"}\n' > "$k_p/manifest.json"; then
  run_recipe g1k
  if [ "$RECIPE_RC" -eq 0 ] && restored g1k \
     && [ "$(jq -r '.bl403_saved_earlier // empty' "$k_p/manifest.json")" = kept ]; then
    pass "G1k: re-run after a half-finished attempt keeps the saved copy, and every Solo manifest key is back"
  else
    fail_ "G1k" "recipe rc=$RECIPE_RC keys=$(jq -c 'keys' "$k_p/manifest.json" 2>/dev/null) log: $(tail -3 "$WORK/g1k/recipe.log" 2>/dev/null | tr '\n' '|')"
  fi
else
  fail_ "G1k" "fixture: could not stage the half-finished attempt; tail: $(logtail g1k)"
fi

# ── G2: the installer exits non-zero ─────────────────────────────────────
run_init g2 fail
if [ "$INIT_RC" -ne 0 ] && incomplete_banner g2 && ! complete_banner g2 \
   && sgrep g2 -q 'Development Guardrails install.*exited 1' \
   && ! grep -q 'Development Guardrails for Claude Code installed and configured' "$WORK/g2/init.log" \
   && usable g2; then
  pass "G2: installer exits 1 after writing its manifest → Setup INCOMPLETE, rc=$INIT_RC, no 'installed and configured'"
else
  fail_ "G2" "rc=$INIT_RC summary='$(sgrep g2 -E '^ *[0-9]+\.' | tr '\n' '|')' tail: $(logtail g2)"
fi
# G2r: with the cause fixed (the clone's installer now works), the printed
# recipe, run as printed, installs and keeps Solo's keys.
rm -rf "$WORK/g2/home/.claude-dev-framework" && _stub "$WORK/g2/home/.claude-dev-framework" ok
# A key written after the scaffold commit (as `check-gate.sh --backfill-host`
# would) must survive: the recipe saves the working manifest, not the commit's.
# The committed manifest carries the failed installer's frameworkVersion, and
# restored() wants the working installer's, so the installer's keys must win.
jq '.bl403_after_commit = "kept"' "$WORK/g2/proj/.claude/manifest.json" > "$WORK/g2/m.tmp" && mv "$WORK/g2/m.tmp" "$WORK/g2/proj/.claude/manifest.json"
run_recipe g2
if [ "$RECIPE_RC" -eq 0 ] && restored g2 \
   && [ "$(jq -r '.bl403_after_commit // empty' "$WORK/g2/proj/.claude/manifest.json")" = kept ] \
   && [ "$(git -C "$WORK/g2/proj" show HEAD:.claude/manifest.json | jq -r '.frameworkVersion')" = 9.9.9-failed ]; then
  pass "G2r: the install remedy, run as printed, installs the Guardrails, every Solo manifest key is back (one written after the commit too), and the installer's keys win"
else
  fail_ "G2r" "recipe rc=$RECIPE_RC keys=$(jq -c 'keys' "$WORK/g2/proj/.claude/manifest.json" 2>/dev/null) recipe='$(recipe g2 | tr '\n' '|')' log: $(tail -3 "$WORK/g2/recipe.log" 2>/dev/null | tr '\n' '|')"
fi

# ── G2b: the installer writes no manifest ────────────────────────────────
run_init g2b nomanifest
if [ "$INIT_RC" -ne 0 ] && incomplete_banner g2b && ! complete_banner g2b \
   && sgrep g2b -q 'Development Guardrails install.*manifest' \
   && usable g2b; then
  pass "G2b: installer exits 0 with no manifest → Setup INCOMPLETE, rc=$INIT_RC"
else
  fail_ "G2b" "rc=$INIT_RC summary='$(sgrep g2b -E '^ *[0-9]+\.' | tr '\n' '|')' tail: $(logtail g2b)"
fi

# ── G3: the roster does not register ─────────────────────────────────────
run_init g3 badsettings
# The receipt's [FAIL] line must name every roster script it did not find; with
# "hooks": [] none registered, so all 13 (the names soif_register_hook_roster
# registers) are listed. A shortened receipt list would name fewer.
g3_missing="$(grep -F "did not all register in .claude/settings.json — missing:" "$WORK/g3/init.log" | head -1)"
g3_absent=""
for s in session-version-check.sh session-test-gate-check.sh session-freshness-check.sh \
         session-intake-check.sh session-cadence-check.sh session-end-qdrant-reminder.sh \
         pre-commit-gate.sh session-mcp-gate.sh track-tool-usage.sh bypass-detector.sh \
         tldr-check.sh record-claude-commit.sh detect-out-of-band-commits.sh; do
  case "$g3_missing" in *" $s"*) ;; *) g3_absent="$g3_absent $s" ;; esac
done
if [ "$INIT_RC" -ne 0 ] && incomplete_banner g3 && ! complete_banner g3 \
   && sgrep g3 -q 'Session hooks' \
   && sgrep g3 -q 'soif_register_hook_roster' \
   && ! sgrep g3 -qF 'scripts/check-gate.sh --repair' \
   && [ -n "$g3_missing" ] && [ -z "$g3_absent" ] \
   && [ -f "$WORK/g3/proj/CLAUDE.md" ]; then
  pass "G3: roster not registered → Setup INCOMPLETE, rc=$INIT_RC, the summary names the session hooks and the command, the receipt names all 13 scripts"
else
  fail_ "G3" "rc=$INIT_RC not-named:${g3_absent:- none} summary='$(sgrep g3 -E '^ *[0-9]+\.' | tr '\n' '|')' tail: $(logtail g3)"
fi

# ── G4: control — good Guardrails ────────────────────────────────────────
run_init g4 ok
if [ "$INIT_RC" -eq 0 ] && complete_banner g4 && ! incomplete_banner g4 \
   && grep -q 'Development Guardrails for Claude Code installed and configured' "$WORK/g4/init.log" \
   && usable g4; then
  pass "G4: control — good Guardrails → Setup Complete, rc=0"
else
  fail_ "G4" "rc=$INIT_RC summary='$(summary g4 | grep -E '^ *[0-9]+\.' | tr '\n' '|')' tail: $(logtail g4)"
fi

# ── G5: control — verify-install manual issues alone ─────────────────────
run_init g5 manual
if ! grep -q 'issue(s) require manual action' "$WORK/g5/init.log"; then
  fail_ "G5" "trigger broken — verify-install.sh reported no manual issue; tail: $(logtail g5)"
elif [ "$INIT_RC" -eq 0 ] && complete_banner g5 && ! incomplete_banner g5; then
  pass "G5: control — verify-install.sh exits 1 on a manual issue, Guardrails fine → Setup Complete, rc=0"
else
  fail_ "G5" "rc=$INIT_RC summary='$(summary g5 | grep -E '^ *[0-9]+\.' | tr '\n' '|')' tail: $(logtail g5)"
fi

# ── G6: the interactive path requires jq (Karl's ruling CJ1) ─────────────
# The interactive arm runs check_prerequisites; --dry-run takes that arm with its
# install prompts off. PATH is a directory of links to every tool on the real
# PATH except jq, so jq is absent for the whole run. Before CJ1 a missing jq was
# only a warning there, and the hook roster was later skipped in silence.
G6="$WORK/g6"; mkdir -p "$G6/bin" "$G6/home"
old_ifs="$IFS"; IFS=:
for pdir in $PATH; do
  [ -d "$pdir" ] || continue
  for exe in "$pdir"/*; do
    b="${exe##*/}"
    [ "$b" = jq ] && continue
    [ -x "$exe" ] && [ ! -e "$G6/bin/$b" ] && ln -s "$exe" "$G6/bin/$b"
  done
done
IFS="$old_ifs"
# A subshell with the hash table cleared: this shell has already run jq, and
# `command -v` would answer from its hash table, not from PATH.
if ( PATH="$G6/bin"; hash -r; command -v jq ) >/dev/null 2>&1; then
  fail_ "G6" "fixture: jq is still reachable on the reduced PATH"
else
  ( cd "$G6" && HOME="$G6/home" GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1 PATH="$G6/bin" \
      bash "$INIT_SH" --dry-run ) </dev/null >"$G6/init.log" 2>&1
  g6_rc=$?
  if [ "$g6_rc" -ne 0 ] && grep -q 'Missing required prerequisites:.*jq' "$G6/init.log"; then
    pass "G6: the interactive path refuses without jq, naming it as a missing required prerequisite (rc=$g6_rc)"
  else
    fail_ "G6" "rc=$g6_rc; no 'Missing required prerequisites: … jq' line; tail: $(tail -6 "$G6/init.log" | sed "s/${ESC}\[[0-9;]*m//g" | tr '\n' '|')"
  fi
fi

finish
