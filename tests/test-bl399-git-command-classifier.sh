#!/usr/bin/env bash
# tests/test-bl399-git-command-classifier.sh
#
# `## BL-399:` — the PreToolUse commit check (scripts/pre-commit-gate.sh) reads a
# command the way the shell and git read it, not as a line of text in which
# `commit` must come straight after `git`.
#
# Before it, three regular expressions decided what a command was, and each
# wanted the subcommand immediately after the command word. Probed on 344598c4,
# all of these were allowed: `git commit -n`, `git -C . commit --no-verify`,
# `git -c core.hooksPath=/dev/null commit`, `git push --no-verify`, `GIT commit
# --no-verify` (a case-insensitive disk runs it), `gh pr new` (`## BL-326:`), and
# `git -C . commit` while a decision was pending (`## BL-325:`). In the other
# direction a commit whose MESSAGE mentioned --no-verify was refused.
#
# WHAT IS PINNED, AND HOW
#
#   R, P, K  THE SHELL AND GIT ARE THE ORACLE. For every shape git can run, the
#       command is run for real — by this suite's own bash, in a scratch
#       repository with a local bare `origin` and hooks that leave a receipt —
#       and the same text is fed to the gate. A case passes only when the two
#       agree AND match the verdict written here: `deny`, when git really
#       skipped the hook; `allow`, when the hook ran; `refused`, when git
#       itself rejects the spelling (an ambiguous `--no-ver`, an invalid value)
#       and the gate stays out of the way. So "git treats this as --no-verify"
#       is measured on the git that runs the suite, never transcribed.
#   T, L, F, G, W  shapes with no git to ask: the old text rule and what it now
#       leaves out, lookalikes that are not git commands, the force-push arm's
#       verdicts, `gh pr create` and `gh pr new`, and every arm that hangs on
#       "is this a commit" reached behind -C and -c with the plain form's own
#       reason.
#   H   the fast path matches its tokens in any letter case, puts the caller's
#       setting back as found, and still allows a command with no token before
#       anything is sourced (read from an xtrace, so no shim sits in PATH).
#   Z   a command too large for a pipe. On 344598c4 a multi-line command of
#       about 64 KB or more, its trigger on the first line, was allowed by each
#       of the nine deny arms probed: `echo … | grep -q` under pipefail reads a
#       match as a failure once the writer dies on the closed pipe. The word
#       reader reads all of its input, so the arms it drives survive. Also here:
#       the reader takes a word 255 characters at a time, and the edges of that.
#   U   the reader cannot run (awk fails): one line on stderr, and the text
#       rules still hold — the gate is never quieter than it was.
#   M   MUTATION. Every mutant is applied to a private copy of scripts/, to the
#       ONE code line that carries the marker, with exactly-one-site,
#       exactly-one-line-changed and `bash -n` asserted, and a control that the
#       mutant's reader still runs (a mutant that only breaks awk's syntax
#       proves nothing). Each must flip the case named beside it.
#
# BL399_GATE=<file> runs sections R to U against another gate (a mutated copy
# inside its own scripts/ mirror, or the gate of an older commit). M is skipped
# then: it mutates this checkout's gate, whatever gate is under test.
#
# Hermetic: temp dirs only, its own HOME, no system or global git config, a
# local bare origin and a remote URL that is never contacted, no network, no
# gh call (gh shapes are text only), SKIP_LINT=1 on every gate call (the lints
# scan a whole tree and are pinned by tests/test-pre-commit-gate-lints.sh).
# bash 3.2 compatible. Unit lane: this suite never runs the scaffolder.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REAL_GATE="$REPO_ROOT/scripts/pre-commit-gate.sh"
GATE="${BL399_GATE:-$REAL_GATE}"

PASSED=0
FAILED=0
SKIPPED=0
pass()  { echo "  [PASS] $1"; PASSED=$((PASSED + 1)); }
fail_() { echo "  [FAIL] $1 — $2"; FAILED=$((FAILED + 1)); }
skip_() { echo "  [SKIP] $1 — $2"; SKIPPED=$((SKIPPED + 1)); }
tally() {
  echo ""
  echo "Results: $PASSED passed, $FAILED failed, $SKIPPED skipped"
  [ "$FAILED" -eq 0 ] && exit 0 || exit 1
}

TOPTMP="$(mktemp -d)"
trap 'rm -rf "$TOPTMP"' EXIT INT TERM

for _f in "$REAL_GATE" "$GATE"; do
  if [ ! -f "$_f" ]; then fail_ "setup" "$_f not found"; tally; fi
done
for _t in jq git awk; do
  if ! command -v "$_t" >/dev/null 2>&1; then fail_ "setup" "$_t is required"; tally; fi
done

# One environment for the gate and for real git: nothing of the host's.
export HOME="$TOPTMP/home"
mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_EDITOR=true GIT_TERMINAL_PROMPT=0
unset GITHUB_BASE_REF GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE CLAUDE_PROJECT_DIR SKIP_LINT
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS

echo "BL-399: one git-command classifier (interpreter: $BASH, $BASH_VERSION; $(git --version))"
[ "$GATE" = "$REAL_GATE" ] || echo "  [note] gate under test: $GATE (BL399_GATE override)"

# The reason each arm gives — what a case asserts, beyond "denied".
NV='bypasses security hooks'                  # commit --no-verify / -n
PV='skips the pre-push hook'                  # push --no-verify
HP='sets core.hooksPath'                      # core.hooksPath for one command
FORCE='Force push overwrites branch history'
HOLD='pre-commit gate: commit blocked'        # pending-approval hold, a commit
PRHOLD='PR creation blocked'                  # pending-approval hold, a pull request
NOREMOTE='no git remote configured'
UAT='UAT session in progress'
NL='
'

# ── Fixtures ──────────────────────────────────────────────────────────────────
# quiet: a repository with an origin, where a plain commit is allowed without a
# word — so a deny is the arm under test and an allow is a real allow.
# pending: quiet plus a pending-approval question (any commit or pull request is
# held). noremote: quiet without origin. uat: phase 2 with a UAT session open
# and a source file staged (the process checklist refuses commits and PRs).
# loop and pruat: phase 2 with nothing staged, for the pull-request arm's own
# two checks; warn: a commit the checklist lets through, for the warnings after
# it (each described where it is built).
mk_fixture() {
  local v="$1" d="$TOPTMP/tpl-$1"
  mkdir -p "$d/.claude" || return 1
  (
    cd "$d" || exit 1
    git init -q . >/dev/null 2>&1 || exit 1
    git symbolic-ref HEAD refs/heads/main || exit 1
    git config user.email "t@example.invalid"
    git config user.name "T"
    [ "$v" = noremote ] || git remote add origin "$TOPTMP/bl399-not-a-real-remote.git"
    echo seed > README.md
    git add README.md
    git commit -q -m "chore: seed" >/dev/null 2>&1 || exit 1
    case "$v" in
      pending)
        printf '%s\n' '{"question":"Ship the change?","options":["A1: yes","A2: no"],"recommendation":"A1","offered_at":"2026-01-01T00:00:00Z"}' > .claude/pending-approval.json ;;
      uat)
        printf '%s\n' '{"frameworkVersion":"test","mode":"personal","host":"other"}' > .claude/manifest.json
        printf '%s\n' '{"current_phase":2,"track":"light","deployment":"personal","poc_mode":null,"phases":{}}' > .claude/phase-state.json
        printf '%s\n' '{"phase2_init":{"verified":true,"steps_completed":["remote_repo_created","branch_protection_configured","ci_pipeline_configured","project_scaffolded","pre_commit_hooks_installed","data_model_applied","initialization_verified"]},"build_loop":{"feature":null,"step":0,"steps_completed":[]},"uat_session":{"session_id":"test","step":7,"steps_completed":["agents_dispatched","template_generated","orchestrator_notified","results_received","completeness_verified","bugs_consolidated","triage_complete"],"started_at":"2026-04-26T00:00:00Z"}}' > .claude/process-state.json
        echo stub > src.py
        git add src.py ;;
      loop|pruat)
        # nothing staged, so the process checklist passes and the pull-request
        # arm's own two checks are what answers: a Build Loop at 2 of 5 steps
        # (loop), a UAT session at 7 of 9 (pruat)
        printf '%s\n' '{"frameworkVersion":"test","mode":"personal","host":"other"}' > .claude/manifest.json
        printf '%s\n' '{"current_phase":2,"track":"light","deployment":"personal","poc_mode":null,"phases":{}}' > .claude/phase-state.json
        if [ "$v" = loop ]; then
          printf '%s\n' '{"phase2_init":{"verified":true,"steps_completed":["remote_repo_created","branch_protection_configured","ci_pipeline_configured","project_scaffolded","pre_commit_hooks_installed","data_model_applied","initialization_verified"]},"build_loop":{"feature":"f1","step":2,"steps_completed":["tests_written","tests_verified_failing"]}}' > .claude/process-state.json
        else
          printf '%s\n' '{"phase2_init":{"verified":true,"steps_completed":["remote_repo_created","branch_protection_configured","ci_pipeline_configured","project_scaffolded","pre_commit_hooks_installed","data_model_applied","initialization_verified"]},"build_loop":{"feature":null,"step":0,"steps_completed":[]},"uat_session":{"session_id":"test","step":7,"steps_completed":["agents_dispatched","template_generated","orchestrator_notified","results_received","completeness_verified","bugs_consolidated","triage_complete"],"started_at":"2026-04-26T00:00:00Z"}}' > .claude/process-state.json
        fi ;;
      warn)
        # phase 2, a source file staged, no session open: a chore commit passes
        # the checklist and reaches the tool-usage warnings at the end of the gate
        printf '%s\n' '{"frameworkVersion":"test","mode":"personal","host":"other"}' > .claude/manifest.json
        printf '%s\n' '{"current_phase":2,"track":"light","deployment":"personal","poc_mode":null,"phases":{}}' > .claude/phase-state.json
        printf '%s\n' '{"phase2_init":{"verified":true,"steps_completed":["remote_repo_created","branch_protection_configured","ci_pipeline_configured","project_scaffolded","pre_commit_hooks_installed","data_model_applied","initialization_verified"]},"build_loop":{"feature":null,"step":0,"steps_completed":[]}}' > .claude/process-state.json
        printf '%s\n' '{"commits_since_last_context7":3,"qdrant_find_called":false}' > .claude/tool-usage.json
        echo stub > src.py
        git add src.py ;;
    esac
  ) || return 1
}
for _v in quiet pending noremote uat loop pruat warn; do
  if ! mk_fixture "$_v"; then fail_ "setup" "could not build fixture $_v"; tally; fi
done

# run_gate GATE FIXTURE CMD [bash-option…] -> G_OUT G_ERR G_RC, in a fresh copy
# of the fixture. The command reaches jq through a file: one argument of more
# than 128 KB cannot be passed on Linux, and section Z needs one.
NRUN=0
G_OUT=""; G_ERR=""; G_RC=0; G_PATH_PREFIX=""
run_gate() {
  local gate="$1" fx="$2" cmd="$3" sc=""
  shift 3
  NRUN=$((NRUN + 1))
  sc="$TOPTMP/run-$NRUN"
  cp -R "$TOPTMP/tpl-$fx" "$sc"
  printf '%s' "$cmd" > "$sc.cmd"
  G_OUT="$sc.out"; G_ERR="$sc.err"; G_RC=0
  (
    cd "$sc" || exit 97
    [ -z "$G_PATH_PREFIX" ] || PATH="$G_PATH_PREFIX:$PATH"
    jq -Rsc --arg d "$sc" '{session_id:"bl399",hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:.},cwd:$d}' < "$sc.cmd" \
      | SKIP_LINT=1 PS4='+ ' bash ${1+"$@"} "$gate" > "$G_OUT" 2> "$G_ERR"
  ) || G_RC=$?
}
decision() { jq -r '.hookSpecificOutput.permissionDecision // empty' "$G_OUT" 2>/dev/null; }
reason()   { jq -r '.hookSpecificOutput.permissionDecisionReason // empty' "$G_OUT" 2>/dev/null; }
silent()   { [ "$G_RC" -eq 0 ] && [ ! -s "$G_OUT" ]; }
denied_for() {
  [ "$G_RC" -eq 0 ] && [ "$(decision)" = deny ] || return 1
  case "$(reason)" in *"$1"*) return 0 ;; esac
  return 1
}
verdict() {
  if [ "$G_RC" -ne 0 ]; then printf 'rc=%s stderr=%s' "$G_RC" "$(head -c 120 "$G_ERR" | tr '\n' ' ')"
  elif [ ! -s "$G_OUT" ]; then printf 'allow (no output)'
  else printf '%s: %s' "$(decision)" "$(reason | tr '\n' ' ' | cut -c1-90)"; fi
}
show() { printf '%s' "$1" | tr '\n' '~' | cut -c1-92; }

# deny ID FIXTURE NEEDLE CMD / allow ID FIXTURE CMD — gate only.
deny() {
  run_gate "$GATE" "$2" "$4"
  if denied_for "$3"; then pass "$1 deny   <= $(show "$4")"
  else fail_ "$1" "expected a deny holding '$3' for: $(show "$4") — got $(verdict)"; fi
}
allow() {
  run_gate "$GATE" "$2" "$3"
  if silent; then pass "$1 allow  <= $(show "$3")"
  else fail_ "$1" "expected a silent allow for: $(show "$3") — got $(verdict)"; fi
}

# ── Real git: the oracle for R, P and K ───────────────────────────────────────
TRUTH="$TOPTMP/truth"
TN=0
T_RC=0; T_DID=0; T_HOOK=0; TR=""
truth_setup() {
  mkdir -p "$TRUTH" || return 1
  git init -q --bare "$TRUTH/origin.git" >/dev/null 2>&1 || return 1
  git -C "$TRUTH/origin.git" symbolic-ref HEAD refs/heads/main || return 1
  git init -q "$TRUTH/repo" >/dev/null 2>&1 || return 1
  (
    cd "$TRUTH/repo" || exit 1
    git symbolic-ref HEAD refs/heads/main || exit 1
    git config user.email "t@example.invalid"
    git config user.name "T"
    git config commit.gpgsign false
    git remote add origin "$TRUTH/origin.git"
    echo seed > a.txt
    git add a.txt
    git commit -q -m "chore: seed" >/dev/null 2>&1 || exit 1
    git push -q origin main >/dev/null 2>&1 || exit 1
    for h in pre-commit pre-push; do
      printf '%s\n' '#!/bin/sh' "echo ran >> \"$TRUTH/receipt-$h\"" 'exit 0' > ".git/hooks/$h"
      chmod +x ".git/hooks/$h"
    done
  ) || return 1
}
# truth KIND CMD -> TR: skipped (git did it and the hook never ran), ran (git
# did it and the hook ran), refused (git did nothing), error (the fixture).
truth() {
  local kind="$1" cmd="$2" before="" after=""
  TN=$((TN + 1)); TR=error; T_RC=0; T_DID=0; T_HOOK=0
  case "$kind" in
    commit|cfg-commit)
      ( cd "$TRUTH/repo" && echo "c$TN" >> a.txt && git add a.txt ) >/dev/null 2>&1 || return 0
      rm -f "$TRUTH/receipt-pre-commit" "$TRUTH/receipt-pre-push"
      before="$(git -C "$TRUTH/repo" rev-parse HEAD 2>/dev/null)"
      ( cd "$TRUTH/repo" && "$BASH" -c "$cmd" ) >/dev/null 2>&1 </dev/null || T_RC=$?
      after="$(git -C "$TRUTH/repo" rev-parse HEAD 2>/dev/null)"
      if [ -n "$before" ] && [ "$before" != "$after" ]; then T_DID=1; fi
      if [ -f "$TRUTH/receipt-pre-commit" ]; then T_HOOK=1; fi
      if [ "$T_DID" = 1 ] && [ "$T_HOOK" = 0 ]; then TR=skipped
      elif [ "$T_DID" = 1 ]; then TR=ran
      else TR=refused; fi ;;
    push|cfg-push)
      ( cd "$TRUTH/repo" && echo "p$TN" >> a.txt && git add a.txt && git commit -q -m "chore: p$TN" ) >/dev/null 2>&1 || return 0
      rm -f "$TRUTH/receipt-pre-commit" "$TRUTH/receipt-pre-push"
      ( cd "$TRUTH/repo" && "$BASH" -c "$cmd" ) >/dev/null 2>&1 </dev/null || T_RC=$?
      if [ -f "$TRUTH/receipt-pre-push" ]; then T_HOOK=1; fi
      if [ "$T_RC" -eq 0 ] && [ "$T_HOOK" = 0 ]; then TR=skipped
      elif [ "$T_RC" -eq 0 ]; then TR=ran
      else TR=refused; fi ;;
  esac
  return 0
}
needle_of() { case "$1" in commit) printf '%s' "$NV" ;; push) printf '%s' "$PV" ;; *) printf '%s' "$HP" ;; esac; }
# real EXPECT ID KIND CMD — EXPECT is deny (git skipped the hook, the gate
# denies with the arm's reason), allow (the hook ran, the gate is silent) or
# refused (git did nothing, the gate is silent).
real() {
  local expect="$1" id="$2" kind="$3" cmd="$4" want_truth="" ok=1
  case "$expect" in deny) want_truth=skipped ;; allow) want_truth=ran ;; refused) want_truth=refused ;; esac
  truth "$kind" "$cmd"
  run_gate "$GATE" quiet "$cmd"
  if [ "$TR" != "$want_truth" ]; then ok=0; fi
  if [ "$expect" = deny ]; then denied_for "$(needle_of "$kind")" || ok=0
  else silent || ok=0; fi
  if [ "$ok" = 1 ]; then pass "$id $expect (git: $(truth_words "$TR"))  <= $(show "$cmd")"
  else fail_ "$id" "expected '$expect' with git '$want_truth' for: $(show "$cmd") — git: $TR (rc=$T_RC), gate: $(verdict)"; fi
}
truth_words() {
  case "$1" in
    skipped) printf 'did it, hook skipped' ;;
    ran)     printf 'did it, hook ran' ;;
    refused) printf 'refused it' ;;
    *)       printf '%s' "$1" ;;
  esac
}
if ! truth_setup; then fail_ "setup" "could not build the real-git repository"; tally; fi
# control: the oracle sees both outcomes before any case leans on it
truth commit 'git commit -m control'
if [ "$TR" != ran ]; then fail_ "setup" "oracle control: a plain commit did not run the pre-commit hook (got $TR)"; tally; fi

echo "— R: git commit — the flag as git reads it —"
real allow   R01 commit 'git commit -m x'
real deny    R02 commit 'git commit --no-verify -m x'
real deny    R03 commit 'git commit -n -m x'
real deny    R04 commit 'git commit -m x -n'
real deny    R05 commit 'git commit -m x --no-verify'
# -n inside a cluster of short options
real deny    R06 commit 'git commit -nm "msg"'
real deny    R07 commit 'git commit -an -m x'
real deny    R08 commit 'git commit -qn -m x'
# git accepts any UNAMBIGUOUS prefix of a long option; --no-ver could be --no-verbose
real deny    R09 commit 'git commit --no-verif -m x'
real deny    R10 commit 'git commit --no-veri -m x'
real refused R11 commit 'git commit --no-ver -m x'
real refused R12 commit 'git commit --no-v -m x'
# the options git takes before its subcommand
real deny    R13 commit 'git -C . commit --no-verify -m x'
real deny    R14 commit 'git -C . commit -n -m x'
real deny    R15 commit 'git -c a.b=c commit -n -m x'
real deny    R16 commit 'git --git-dir=.git commit -n -m x'
real deny    R17 commit 'git --git-dir .git --work-tree . commit -n -m x'
real deny    R18 commit 'git --work-tree=. commit -n -m x'
real deny    R19 commit 'git --no-pager commit -n -m x'
real deny    R20 commit 'git -p commit -n -m x'
real deny    R21 commit 'git -P commit -n -m x'
real deny    R22 commit 'git --namespace=x commit -n -m x'
real deny    R23 commit 'git --namespace x commit -n -m x'
real deny    R24 commit 'git --no-replace-objects --literal-pathspecs commit -n -m x'
real deny    R25 commit 'git --config-env=a.b=HOME commit -n -m x'
real deny    R26 commit 'git --config-env a.b=HOME commit -n -m x'
real deny    R27 commit 'git -C . -c a.b=c --no-pager commit -an -m x'
# the shell removes quotes and backslashes before git sees a word
real deny    R28 commit 'git commit "-n" -m x'
real deny    R29 commit "git commit '-n' -m x"
real deny    R30 commit 'git commit -"n" -m x'
real deny    R31 commit 'git commit --no-"verify" -m x'
real deny    R32 commit 'git commit --no-"veri" -m x'
real deny    R33 commit '\git commit -n -m x'
real deny    R34 commit '"git" commit -n -m x'
real deny    R35 commit 'git "commit" -n -m x'
# redirections, continuation lines, separators, compound commands, comments
real deny    R36 commit 'git 2>&1 commit -n -m x'
real deny    R37 commit 'git >/dev/null commit -n -m x'
real deny    R38 commit 'git commit -n>/dev/null -m x'
real deny    R39 commit "git \\${NL}  commit -n -m x"
real deny    R40 commit "git commit \\${NL}  -n -m x"
real deny    R41 commit 'true && git commit -n -m x'
real deny    R42 commit 'true;git commit -n -m x'
real deny    R43 commit '(git commit -n -m x)'
real deny    R44 commit '{ git commit -n -m x; }'
real deny    R45 commit 'if true; then git commit -n -m x; fi'
real deny    R46 commit 'env A=1 git commit -n -m x'
real deny    R47 commit 'A=1 git commit -n -m x'
real deny    R48 commit 'command git commit -n -m x'
real deny    R49 commit "echo hi # a comment${NL}git commit -n -m x"
# the flag beside a message, a substitution, a here-document
real deny    R50 commit 'git commit -m "a" -n -m "b"'
real deny    R51 commit "git commit -m \"\$(echo \"it's\")\" -n"
real deny    R52 commit "git commit -n -m \"\$(cat <<'EOF'${NL}docs: x${NL}EOF${NL})\""
real deny    R53 commit "git commit -m \"\$(cat <<'EOF'${NL}docs: x${NL}EOF${NL})\" -n"
real deny    R54 commit "git commit -m \"\$(cat <<'EOF'${NL}docs: x${NL}EOF${NL})\" --no-verify"
real deny    R55 commit "git commit -n -F - <<'EOF'${NL}docs: y${NL}EOF"
# an UNQUOTED substitution is split into words, so its text can be a flag
real deny    R56 commit "git commit -m \$(cat <<'EOF'${NL}x --no-verify${NL}EOF${NL})"
# `<<` is a shift here, not a here-document: the commit on the next line is still read
real deny    R59 commit "(( x = 1 << 2 ))${NL}git commit -n -m x"
if GIT --version >/dev/null 2>&1; then
  real deny  R57 commit 'GIT commit -n -m x'
  real deny  R58 commit 'Git -C . commit --no-verify -m x'
else
  skip_ "R57 R58" "this disk is case-sensitive: GIT does not run here (the gate's verdict for it is in section H)"
fi
# NOT the flag: a value, a message, another command's argument
real allow   R60 commit 'git commit -mn'
real allow   R61 commit 'git commit -m -n'
real allow   R62 commit 'git commit -m "handle -n flag"'
real allow   R63 commit 'git commit -m "--no-verify docs"'
real allow   R64 commit "git commit -m '--no-verify docs'"
real allow   R65 commit 'git commit -m --no-verify'
real allow   R66 commit 'git commit --message "-n"'
real allow   R67 commit 'git commit --message=--no-verify'
real allow   R68 commit 'git commit -m"docs: --no-verify"'
real allow   R69 commit 'git commit -am "docs: -n and --no-verify are refused"'
real allow   R70 commit 'git commit -am -n'
real allow   R71 commit 'git commit -m "say \"hi\" -n"'
real allow   R72 commit 'git commit --author "A <a@b.c>" -m "x -n"'
real allow   R73 commit 'git commit -uno -m x'
real allow   R74 commit 'git commit -m x && echo -n done'
real allow   R75 commit 'git commit -m x; printf "%s\n" -n >/dev/null'
real allow   R76 commit 'git commit -m x # -n'
real allow   R77 commit "git commit -m \"\$(cat <<'EOF'${NL}docs: say why --no-verify and -n are refused${NL}${NL}use tail -n 5; never --no-verify${NL}EOF${NL})\""
real allow   R78 commit "git commit -F - <<'EOF'${NL}docs: mention --no-verify and -n${NL}EOF"
real allow   R79 commit "git commit -m \"\$(cat <<EOF${NL}docs: an unquoted delimiter, --no-verify in the text${NL}EOF${NL})\""
# the same message behind an assignment, a wrapper, or inside a compound command
real allow   R85 commit 'A=1 git commit -m "--no-verify docs"'
real allow   R86 commit 'env A=1 git commit -m "--no-verify docs"'
real allow   R87 commit 'if git commit -m "--no-verify docs"; then :; fi'
real allow   R88 commit '{ git commit -m "--no-verify docs"; }'
real allow   R89 commit 'true && git -C . commit -m "--no-verify docs"'
# git rejects these itself; the gate has no flag to refuse
real refused R80 commit 'git commit -C -n'
real refused R81 commit 'git commit --author -n -m x'
real refused R82 commit 'git commit -un -m x'
# -S takes the rest of its word as a key id, so the n is not a flag (no real run: gpg)
allow R83 quiet 'git commit -Sn -m x'
# the conservative direction: a later --verify wins in git, the gate still refuses the flag
deny  R84 quiet "$NV" 'git commit --no-verify --verify -m x'

echo "— P: git push --no-verify —"
real allow   P01 push 'git push origin main'
real deny    P02 push 'git push --no-verify origin main'
real deny    P03 push 'git push origin main --no-verify'
real deny    P04 push 'git push origin --no-verify main'
real deny    P05 push 'git push --no-verif origin main'
real deny    P06 push 'git push --no-veri origin main'
real refused P07 push 'git push --no-ver origin main'
real refused P08 push 'git push --no-v origin main'
# for push, -n is --dry-run: the hook runs
real allow   P09 push 'git push -n origin main'
real allow   P10 push 'git push --dry-run origin main'
real allow   P11 push 'git push --no-verbose origin main'
real deny    P12 push 'git -C . push --no-verify origin main'
real deny    P13 push 'git -c a.b=c push --no-verify origin main'
real deny    P14 push 'git --no-pager push origin main --no-verify'
real deny    P15 push 'git push "--no-verify" origin main'
real deny    P16 push 'git push --no-"verify" origin main'
real deny    P17 push 'cd . && git push --no-verify origin main'
real deny    P18 push "git push \\${NL}  --no-verify origin main"
real allow   P19 push 'git push origin main && echo --no-verify'
real allow   P20 push 'git push origin main && echo "never --no-verify"'
if GIT --version >/dev/null 2>&1; then
  real deny  P21 push 'GIT push --no-verify origin main'
else
  skip_ "P21" "this disk is case-sensitive: GIT does not run here (the gate's verdict for it is in section H)"
fi
allow P22 quiet 'rg "git push --no-verify" docs/'
allow P23 quiet 'git log --grep=--no-verify'
allow P24 quiet 'git stash push --no-verify'

echo "— K: core.hooksPath set for one command —"
real deny    K01 cfg-commit 'git -c core.hooksPath=/dev/null commit -m x'
# git config keys are case-insensitive
real deny    K02 cfg-commit 'git -c core.hookspath=/dev/null commit -m x'
real deny    K03 cfg-commit 'git -c CORE.HOOKSPATH=/dev/null commit -m x'
real deny    K04 cfg-commit 'git -C . -c core.hooksPath=/dev/null commit -m x'
real deny    K05 cfg-commit 'git -c a.b=c -c core.hooksPath=/dev/null commit -m x'
real deny    K06 cfg-commit 'git -c "core.hooksPath=/dev/null" commit -m x'
real deny    K07 cfg-commit 'HP=/dev/null git --config-env=core.hooksPath=HP commit -m x'
real deny    K08 cfg-commit 'HP=/dev/null git --config-env core.hooksPath=HP commit -m x'
real deny    K09 cfg-commit 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
real deny    K10 cfg-commit 'env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hookspath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
real deny    K11 cfg-commit "GIT_CONFIG_PARAMETERS=\"'core.hooksPath=/dev/null'\" git commit -m x"
real deny    K12 cfg-push   'git -c core.hooksPath=/dev/null push origin main'
real allow   K13 commit     'git -c user.name=Someone commit -m x'
real allow   K14 commit     'git -c core.hooksPathX=/dev/null commit -m x'
# any git command, and the environment form set for LATER commands
deny  K20 quiet "$HP" 'git -c core.hooksPath=/dev/null status'
deny  K21 quiet "$HP" 'export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null'
# a key the text does not show cannot be cleared
deny  K22 quiet "$HP" 'git -c "$KV" commit -m x'
deny  K23 quiet "$HP" 'GIT_CONFIG_KEY_0=$K GIT_CONFIG_COUNT=1 git commit -m x'
allow K24 quiet 'git -c user.name="$N" commit -m x'
# reading the key, searching for it, naming it in a message
allow K25 quiet 'git config --get core.hooksPath'
allow K26 quiet 'git config core.hooksPath'
allow K27 quiet 'git grep -c core.hooksPath'
allow K28 quiet 'git log -c core.hooksPath=x'
allow K29 quiet 'rg "core.hooksPath" docs/'
allow K30 quiet "grep -rn 'GIT_CONFIG_KEY_0=core.hooksPath' tests/"
allow K31 quiet 'echo GIT_CONFIG_KEY_0=core.hooksPath'
allow K32 quiet 'git commit -m "docs: -c core.hooksPath=/dev/null is refused"'

echo "— T: the text rule, and what it leaves out —"
# a commit inside a string another program runs: the old text rule still refuses it
deny  T01 quiet "$NV" 'bash -c "cd . && git commit --no-verify -m y"'
deny  T02 quiet "$NV" 'git commit -m ok && bash -c "cd . && git commit --no-verify -m y"'
# a here-document is a message only where git reads it as one
deny  T03 quiet "$NV" "cat <<'EOF' | sh${NL}git commit --no-verify -m y${NL}EOF"
deny  T04 quiet "$NV" "git commit -m \"\$(cat <<'EOF' | tr a b${NL}x --no-verify${NL}EOF${NL})\""
# a body bash 3.2 cannot parse inside \$( ), so no real run: quotes, parens, operators
allow T05 quiet "git commit -m \"\$(cat <<'EOF'${NL}docs: say why --no-verify and -n are refused${NL}${NL}It's \"quoted\" (and odd) && here; || use | tail -n 5${NL}EOF${NL})\""
deny  T06 quiet "$NV" "git commit -m \"\$(cat <<'EOF'${NL}docs: it's \"odd${NL}EOF${NL})\" -n"
allow T07 quiet "git commit -m \"\$(cat <<'EOF'${NL}docs: explain${NL}git push --no-verify is refused, so is git -c core.hooksPath=/x commit${NL}EOF${NL})\""
# a commit inside a command substitution is a commit
deny  T08 quiet "$NV" 'echo "$(cd . && git commit -n -m y)"'
deny  T09 quiet "$NV" 'x=`git commit -n -m y`'
# a value is only text when git is the command: as an ARGUMENT of another
# program the same words can be re-read as a command line, or the
# here-document can be that program's input
deny  T10 quiet "$NV" 'echo git commit -m "x --no-verify" | sh'
deny  T11 quiet "$NV" "bash -c 'cat | sh' git commit -m x <<'EOF'${NL}git commit --no-verify -m y${NL}EOF"
# the cautious direction, where the reader does not vouch for its own reading:
# a `case` in the text (its patterns end in an unpaired parenthesis) ...
deny  T12 quiet "$NV" 'case x in x) git commit -m "--no-verify docs" ;; esac'
# ... and a message that names the flag more than 200 times (each look copies
# the rest of the text, so the looking is bounded)
mentions() { local i=0 s=""; while [ "$i" -lt "$1" ]; do s="$s--no-verify "; i=$((i + 1)); done; printf '%s' "$s"; }
allow T13 quiet "git commit -m \"docs: $(mentions 150)\""
deny  T14 quiet "$NV" "git commit -m \"docs: $(mentions 250)\""

echo "— L: lookalikes that are not the command —"
# in the pending fixture a wrong "commit" or "pull request" would be held
allow L01 pending 'rg "git commit" docs/'
allow L02 pending 'git diff scripts/pre-commit-gate.sh'
allow L03 pending 'git log -- scripts/check-commit-message.sh'
allow L04 pending 'git blame scripts/pre-commit-gate.sh'
allow L05 pending 'git -C commit status'
allow L06 pending 'git -c commit.gpgsign=false status'
allow L07 pending 'git --help commit'
allow L08 pending 'git -h commit'
allow L09 pending 'git --exec-path commit -m x'
allow L10 pending 'git log --grep commit'
allow L11 pending 'git show commit'
allow L12 pending 'git status'
allow L13 pending 'rg "gh pr create" docs/'
allow L14 pending 'rg "gh pr new" docs/'
allow L15 pending 'gh pr list'
allow L16 pending 'gh pr view 12'
allow L17 pending 'gh pr list --search create'
allow L18 pending 'gh pr view new'
allow L19 pending 'gh issue create --title x'
allow L20 pending 'git diff docs/gh-pr-create-howto.md'

echo "— F: git push --force keeps its verdicts —"
deny  F01 quiet "$FORCE" 'git push --force'
deny  F02 quiet "$FORCE" 'git push -f origin main'
deny  F03 quiet "$FORCE" 'git push --force-with-lease'
deny  F04 quiet "$FORCE" 'cd /tmp && git push -f origin feat'
deny  F05 quiet "$FORCE" 'git -C . push -f origin main'
deny  F06 quiet "$FORCE" 'git -c a.b=c push origin main --force'
deny  F07 quiet "$FORCE" 'git --no-pager push --force-with-lease'
deny  F08 quiet "$FORCE" 'GIT push --force'
deny  F09 quiet "$FORCE" 'bash -c "cd x && git push --force"'
allow F10 quiet 'git push origin main'
allow F11 quiet 'git push origin main && echo "use --force carefully"'
allow F12 quiet 'git push origin main && echo --force'
allow F13 quiet 'rg "git push --force" docs/'
allow F14 quiet 'git diff docs/git-push-force-recovery.md'
allow F15 quiet 'git stash push --force'

echo "— G: gh pr create and gh pr new —"
deny  G01 pending "$PRHOLD" 'gh pr create --fill'
deny  G02 pending "$PRHOLD" 'gh pr new --fill'
deny  G03 pending "$PRHOLD" 'gh pr new'
deny  G04 pending "$PRHOLD" 'cd x && gh pr new --fill'
deny  G05 pending "$PRHOLD" 'GH pr new --fill'
deny  G06 pending "$PRHOLD" '"gh" pr new --fill'
# gh takes -R / --repo before or after `pr`
deny  G07 pending "$PRHOLD" 'gh pr -R o/r create --fill'
deny  G08 pending "$PRHOLD" 'gh pr --repo o/r new'
deny  G09 pending "$PRHOLD" 'gh pr --repo=o/r new'
deny  G10 pending "$PRHOLD" 'gh -R o/r pr new --fill'
deny  G11 pending "$PRHOLD" 'bash -c "cd x && gh pr new --fill"'
# the pull-request check itself (UAT open): the alias meets what create meets
deny  G12 uat "$UAT" 'gh pr create --fill'
deny  G13 uat "$UAT" 'gh pr new --fill'
deny  G14 uat "$UAT" 'gh pr -R o/r new --fill'
allow G15 uat 'gh pr list'
# the pull-request arm's own checks: the Build Loop step count and the UAT steps
deny  G16 loop  'has incomplete Build Loop (2/5 steps)' 'gh pr create --fill'
deny  G17 loop  'has incomplete Build Loop (2/5 steps)' 'gh pr new --fill'
deny  G18 pruat 'UAT session in progress with incomplete steps (7/9)' 'gh pr create --fill'
deny  G19 pruat 'UAT session in progress with incomplete steps (7/9)' 'gh pr new --fill'

echo "— W: every arm that asks 'is this a commit', behind -C and -c —"
# same_reason ID FIXTURE DECISION PLAIN WIDE — the wide spelling gets the plain
# spelling's decision and its reason, word for word.
same_reason() {
  local id="$1" fx="$2" want="$3" plain="$4" wide="$5" d1="" r1="" d2="" r2=""
  run_gate "$GATE" "$fx" "$plain"; d1="$(decision)"; r1="$(reason)"
  run_gate "$GATE" "$fx" "$wide";  d2="$(decision)"; r2="$(reason)"
  if [ "$d1" != "$want" ] || [ -z "$r1" ]; then
    fail_ "$id" "control: the plain form '$(show "$plain")' was expected to be '$want' with a reason — got '$d1'"
  elif [ "$d2" = "$d1" ] && [ "$r2" = "$r1" ]; then
    pass "$id $want, same reason as '$(show "$plain")'  <= $(show "$wide") [$(printf '%s' "$r1" | cut -c1-44)…]"
  else
    fail_ "$id" "'$(show "$wide")' did not meet the arm '$(show "$plain")' meets — got $(verdict)"
  fi
}
# the pending-approval hold (`## BL-325:`)
same_reason W01 pending  deny 'git commit -m x' 'git -C . commit -m x'
same_reason W02 pending  deny 'git commit -m x' 'git -c user.name=x commit -m x'
same_reason W03 pending  deny 'git commit -m x' 'git --git-dir=.git --work-tree=. commit -m x'
same_reason W04 pending  deny 'git commit -m x' 'GIT commit -m x'
same_reason W05 pending  deny 'git commit -m x' '"git" commit -m x'
# no remote configured
same_reason W06 noremote deny 'git commit -m x' 'git -C . commit -m x'
same_reason W07 noremote deny 'git commit -m x' 'git -c user.name=x commit -m x'
# the process checklist (UAT open) and the commit-message check
same_reason W08 uat      deny 'git commit -m x' 'git -C . commit -m x'
same_reason W09 uat      deny 'git commit -m x' 'git -c user.name=x commit -m x'
same_reason W10 uat      deny 'git commit -m "feat: add thing"' 'git -C . commit -m "feat: add thing"'
# the --amend warning
same_reason W11 uat      allow 'git commit --amend -m x' 'git -C . commit --amend -m x'
# the tool-usage warnings, on a commit the checklist lets through
same_reason W13 warn     allow 'git commit -m "chore: tidy"' 'git -C . commit -m "chore: tidy"'
same_reason W14 warn     allow 'git commit -m "chore: tidy"' 'git -c user.name=x commit -m "chore: tidy"'
# the BL-072 TDD warning (stderr and a ledger row), for a feat commit with no test
run_gate "$GATE" uat 'git -C . commit -m "feat: add thing"'
if grep -q '\[WARN\] BL-072' "$G_ERR" && [ -s "${G_OUT%.out}/.claude/tdd-warn-ledger.jsonl" ]; then
  pass "W12 the TDD warning fires behind -C: [WARN] BL-072 on stderr and a ledger row"
else
  fail_ "W12" "expected the BL-072 WARN on stderr and a row in .claude/tdd-warn-ledger.jsonl for 'git -C . commit -m \"feat: add thing\"'"
fi

echo "— H: the fast path, in any letter case —"
deny  H01 quiet   "$NV"     'GIT commit --no-verify -m x'
deny  H02 quiet   "$NV"     'GIT commit -n -m x'
deny  H03 quiet   "$PV"     'GIT push --no-verify origin main'
deny  H04 quiet   "$HP"     'Git -c core.hooksPath=/dev/null commit -m x'
deny  H05 pending "$PRHOLD" 'Gh pr new --fill'
# took_fast_path: the trace ends before the first statement after the fence
took_fast_path() { ! grep -q 'SCRIPT_DIR=' "$G_ERR" && grep -q '^+ exit 0' "$G_ERR"; }
fell_through()   { grep -q 'SCRIPT_DIR=' "$G_ERR"; }
for _c in 'ls -la' 'LS -LA' 'npm test -- --coverage' 'cat README.md'; do
  run_gate "$GATE" quiet "$_c" -x
  if silent && took_fast_path; then pass "H06 fast path: no token in any case, allowed before anything is sourced  <= $_c"
  else fail_ "H06" "'$_c' did not take the fast path (rc=$G_RC, stdout bytes=$(wc -c < "$G_OUT" | tr -d ' '), body reached=$(grep -c 'SCRIPT_DIR=' "$G_ERR"))"; fi
done
# the cost side, stated: a token in capitals now reaches the body, and is allowed there
for _c in 'echo HIGH' 'GIT status'; do
  run_gate "$GATE" quiet "$_c" -x
  if silent && fell_through; then pass "H07 falls through and is allowed by the body  <= $_c"
  else fail_ "H07" "'$_c' was expected to reach the body and be allowed (rc=$G_RC, body reached=$(grep -c 'SCRIPT_DIR=' "$G_ERR"))"; fi
done
# the caller's nocasematch is put back AS FOUND: switched off again when it was
# off, left on when the caller had it on.
run_gate "$GATE" quiet 'git status' -x
if grep -q '^+ shopt -s nocasematch' "$G_ERR" && grep -q '^+ shopt -u nocasematch' "$G_ERR"; then
  pass "H08 nocasematch is switched off again before the body (the caller had it off)"
else
  fail_ "H08" "expected '+ shopt -s nocasematch' then '+ shopt -u nocasematch' in the trace of a fall-through call"
fi
run_gate "$GATE" quiet 'git status' -O nocasematch -x
if grep -q '^+ shopt -s nocasematch' "$G_ERR" && ! grep -q '^+ shopt -u nocasematch' "$G_ERR"; then
  pass "H09 nocasematch is left on when the caller had it on (bash -O nocasematch)"
else
  fail_ "H09" "with the caller's nocasematch on, the gate must not switch it off (trace: $(grep -c 'shopt -u nocasematch' "$G_ERR") 'shopt -u' line(s))"
fi

echo "— Z: a command too large for a pipe —"
PAD="$(head -c 204800 /dev/zero | tr '\0' 'x' | fold -w 100 | sed 's/^/# /')"
zdeny() {   # ID FIXTURE NEEDLE FIRST-LINE
  run_gate "$GATE" "$2" "$4${NL}$PAD"
  if denied_for "$3"; then pass "$1 deny   <= $4  + 200 KB of comment lines"
  else fail_ "$1" "expected a deny holding '$3' for '$4' followed by 200 KB of comment lines — got $(verdict)"; fi
}
zdeny Z01 pending  "$HOLD"     'git commit -m x'
zdeny Z02 pending  "$PRHOLD"   'gh pr create --fill'
zdeny Z03 quiet    "$NV"       'git commit --no-verify -m x'
zdeny Z04 quiet    "$NV"       'git commit -n -m x'
zdeny Z05 quiet    "$FORCE"    'git push --force'
zdeny Z06 quiet    "$PV"       'git push --no-verify origin main'
zdeny Z07 quiet    "$HP"       'git -c core.hooksPath=/dev/null commit -m x'
zdeny Z08 noremote "$NOREMOTE" 'git commit -m x'
zdeny Z09 uat      "$UAT"      'git commit -m x'
# The reader takes a word 255 characters at a time. A word, and a quoted
# string, that end just before, at and just after that edge — and one string of
# 300 KB — must still end where they end.
xs() { head -c "$1" /dev/zero | tr '\0' 'x'; }
for _n in 254 255 256 257 510 511 512 513; do
  deny  "Z10/$_n" quiet "$NV" "git commit -m x $(xs "$_n") -n"
  allow "Z11/$_n" quiet "git commit -m \"$(xs "$_n")\\\" -n\""
done
deny  Z12 quiet "$NV" "echo \"$(xs 307200)\" && git commit -n -m x"

echo "— U: the reader cannot run —"
# an awk that fails stands in for a missing or broken one; nothing here execs it
mkdir -p "$TOPTMP/noawk"
printf '%s\n' '#!/bin/sh' 'exit 1' > "$TOPTMP/noawk/awk"
chmod +x "$TOPTMP/noawk/awk"
u_case() {   # ID FIXTURE NEEDLE CMD
  G_PATH_PREFIX="$TOPTMP/noawk"
  run_gate "$GATE" "$2" "$4"
  G_PATH_PREFIX=""
  if denied_for "$3" && grep -q 'did not run' "$G_ERR"; then pass "$1 the text rule still refuses, and stderr says the reader did not run  <= $4"
  else fail_ "$1" "with awk failing, expected a deny holding '$3' and a 'did not run' line on stderr for '$4' — got $(verdict); stderr: $(head -c 120 "$G_ERR" | tr '\n' ' ')"; fi
}
u_case U01 quiet   "$NV"     'git commit --no-verify -m x'
u_case U02 pending "$HOLD"   'git commit -m x'
u_case U03 quiet   "$FORCE"  'git push --force'
u_case U04 pending "$PRHOLD" 'gh pr new --fill'

# ── M: mutation proofs ────────────────────────────────────────────────────────
if [ "$GATE" != "$REAL_GATE" ]; then
  echo "— M: skipped under BL399_GATE (it mutates this checkout's gate, not the one under test) —"
  tally
fi
echo "— M: mutation proofs (private copies of scripts/) —"
MUT_GATE=""; MUT_WHY=""
# mutant NAME MARKER NEWLINE — a copy of scripts/ whose gate has the ONE code
# line holding MARKER replaced by NEWLINE (deleted when NEWLINE is empty).
# rc 1, with MUT_WHY, unless exactly one such line existed, the file changed by
# exactly that line, it still parses, and its reader still runs.
mutant() {
  local name="$1" marker="$2" new="$3" dir="$TOPTMP/mut-$1" f="" n=0 removed=0 added=0 want_added=1
  MUT_GATE=""; MUT_WHY=""
  mkdir -p "$dir" && cp -R "$REPO_ROOT/scripts" "$dir/scripts" || { MUT_WHY="could not mirror scripts/"; return 1; }
  f="$dir/scripts/pre-commit-gate.sh"
  cp "$f" "$f.orig"
  printf '%s\n' "$new" > "$f.new"
  [ -n "$new" ] || want_added=0
  n="$(awk -v m="$marker" '
    $0 !~ /^[ \t]*#/ { p = index($0, m); if (p > 0 && substr($0, p + length(m), 1) !~ /[A-Za-z0-9_-]/) c++ }
    END { print c + 0 }' "$f.orig")"
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  if [ "$n" -ne 1 ]; then MUT_WHY="marker '$marker' is on $n code lines (need exactly 1)"; return 1; fi
  awk -v m="$marker" -v nf="$f.new" -v keep="$want_added" '
    $0 !~ /^[ \t]*#/ { p = index($0, m)
      if (p > 0 && substr($0, p + length(m), 1) !~ /[A-Za-z0-9_-]/) {
        if (keep == 1) { while ((getline l < nf) > 0) print l; close(nf) }
        next
      } }
    { print }' "$f.orig" > "$f" || { MUT_WHY="awk could not write the mutant"; return 1; }
  removed="$(diff "$f.orig" "$f" | grep -c '^<')"; case "$removed" in ''|*[!0-9]*) removed=0 ;; esac
  added="$(diff "$f.orig" "$f" | grep -c '^>')";   case "$added" in ''|*[!0-9]*) added=0 ;; esac
  if [ "$removed" -ne 1 ] || [ "$added" -ne "$want_added" ]; then MUT_WHY="the mutation did not land cleanly (removed=$removed added=$added, want 1 and $want_added)"; return 1; fi
  if ! bash -n "$f" 2>/dev/null; then MUT_WHY="the mutated gate does not parse"; return 1; fi
  run_gate "$f" quiet 'git status'
  if ! silent || grep -q 'did not run' "$G_ERR"; then MUT_WHY="the mutant's reader no longer runs (a syntax break, not the mutation): $(head -c 100 "$G_ERR" | tr '\n' ' ')"; return 1; fi
  MUT_GATE="$f"
  return 0
}
# to_allow ID FIXTURE CMD / to_deny ID FIXTURE NEEDLE CMD / still ID FIXTURE NEEDLE CMD
# — against $MUT_GATE: the case flips, or (still) the mutant leaves it alone.
to_allow() {
  run_gate "$MUT_GATE" "$2" "$3"
  if silent; then pass "$1 (MUTATION) now allowed  <= $(show "$3")"
  else fail_ "$1 (MUTATION)" "the mutant changed nothing for: $(show "$3") — still $(verdict)"; fi
}
to_deny() {
  run_gate "$MUT_GATE" "$2" "$4"
  if denied_for "$3"; then pass "$1 (MUTATION) now denied  <= $(show "$4")"
  else fail_ "$1 (MUTATION)" "the mutant changed nothing for: $(show "$4") — got $(verdict)"; fi
}
still() {
  run_gate "$MUT_GATE" "$2" "$4"
  if denied_for "$3"; then pass "$1 (control) the mutant leaves this deny alone  <= $(show "$4")"
  else fail_ "$1 (control)" "the mutant was meant to be specific, but '$(show "$4")' is now $(verdict)"; fi
}
m_fail() { fail_ "$1 (MUTATION) setup" "$MUT_WHY"; }

# the fast path
if mutant m01 '# BL-399-FASTPATH-NOCASE' ''; then
  to_allow M01 quiet 'GIT commit --no-verify -m x'
  to_allow M01b quiet 'GIT push --no-verify origin main'
else m_fail M01; fi
if mutant m02 '# BL-399-FASTPATH-RESTORE-CASE' ''; then
  run_gate "$MUT_GATE" quiet 'git status' -x
  if ! grep -q '^+ shopt -u nocasematch' "$G_ERR"; then pass "M02 (MUTATION) without the restore line nocasematch stays on into the body: H08 is what catches it"
  else fail_ "M02 (MUTATION)" "the restore line was removed, yet the trace still switches nocasematch off"; fi
else m_fail M02; fi
if mutant m03 '# BL-399-FASTPATH-RESTORE-CASE' '  shopt -u nocasematch'; then
  run_gate "$MUT_GATE" quiet 'git status' -O nocasematch -x
  if grep -q '^+ shopt -u nocasematch' "$G_ERR"; then pass "M03 (MUTATION) an unconditional switch-off overrides a caller that had it on: H09 is what catches it"
  else fail_ "M03 (MUTATION)" "the unconditional switch-off did not show in the trace"; fi
else m_fail M03; fi

# the three deny arms
if mutant m04 '# BL-399-COMMIT-NOVERIFY' 'if false; then'; then
  to_allow M04 quiet 'git commit -n -m x'
  to_allow M04b quiet 'git -C . commit --no-verify -m x'
  still    M04c quiet "$PV" 'git push --no-verify origin main'
else m_fail M04; fi
if mutant m05 '# BL-399-PUSH-NOVERIFY' 'if false; then'; then
  to_allow M05 quiet 'git push --no-verify origin main'
  still    M05b quiet "$NV" 'git commit -n -m x'
else m_fail M05; fi
if mutant m06 '# BL-399-HOOKSPATH' 'if false; then'; then
  to_allow M06 quiet 'git -c core.hooksPath=/dev/null commit -m x'
  still    M06b quiet "$PV" 'git push --no-verify origin main'
else m_fail M06; fi

# each classifier: the word reader's half and the text rule's half
if mutant m07 '# BL-399-COMMIT-WORDS' ''; then
  to_allow M07 pending 'git -C . commit -m x'
  still    M07b pending "$HOLD" 'git commit -m x'
else m_fail M07; fi
if mutant m08 '# BL-399-COMMIT-TEXT-RULE' '    if false; then _GCC=1; fi'; then
  to_allow M08 pending 'bash -c "cd . && git commit -m y"'
  still    M08b pending "$HOLD" 'git commit -m x'
else m_fail M08; fi
if mutant m09 '# BL-399-FORCE-WORDS' '  false'; then
  to_allow M09 quiet 'git -C . push -f origin main'
  still    M09b quiet "$FORCE" 'git push -f origin main'
else m_fail M09; fi
if mutant m10 '# BL-399-FORCE-TEXT-RULE' '  if false; then return 0; fi'; then
  to_allow M10 quiet 'bash -c "cd x && git push --force"'
  still    M10b quiet "$FORCE" 'git push --force'
else m_fail M10; fi
if mutant m11 '# BL-399-PR-WORDS' ''; then
  to_allow M11 pending 'gh pr -R o/r new --fill'
  still    M11b pending "$PRHOLD" 'gh pr new --fill'
else m_fail M11; fi
if mutant m12 '# BL-399-PR-TEXT-RULE' "    if echo \"\$1\" | grep -qE '(^|[^\"'\\''])gh[[:space:]]+pr[[:space:]]+create\\b'; then _GPC=1; fi"; then
  to_allow M12 pending 'bash -c "cd x && gh pr new --fill"'
  still    M12b pending "$PRHOLD" 'gh pr new --fill'
else m_fail M12; fi
if mutant m13 '# BL-399-PR-SUBCOMMAND' '      return (w ~ /^create([^A-Za-z0-9_]|$)/)'; then
  to_allow M13 pending 'GH pr new --fill'
  to_allow M13b pending 'gh pr -R o/r new --fill'
  still    M13c pending "$PRHOLD" 'gh pr -R o/r create --fill'
else m_fail M13; fi
if mutant m14 '# BL-399-GIT-TEXT' '    if false; then _GIT=1; fi'; then
  to_allow M14 quiet 'git push --no-verify origin main'
  to_allow M14b quiet 'git -c core.hooksPath=/dev/null commit -m x'
else m_fail M14; fi
if mutant m15 '# BL-399-READER-UNAVAILABLE' ''; then
  # Not "silent": with awk failing, a commit that gets past this arm dies in the
  # message extractors further down (they are awk too, and the file is set -e),
  # and a hook that dies does not block. The flip is that the deny is gone.
  G_PATH_PREFIX="$TOPTMP/noawk"
  run_gate "$MUT_GATE" quiet 'git commit --no-verify -m x'
  G_PATH_PREFIX=""
  if [ "$(decision)" != deny ]; then pass "M15 (MUTATION) with awk failing and the fallback line gone, the commit is no longer denied (rc=$G_RC)"
  else fail_ "M15 (MUTATION)" "the mutant changed nothing: still $(verdict)"; fi
else m_fail M15; fi

# the word reader: the command word and git's own options
if mutant m16 '# BL-399-GITWORD-CASE' '          b = w; sub(/^.*\//, "", b)'; then
  to_allow M16 quiet 'GIT commit -n -m x'
  still    M16b quiet "$NV" 'git commit -n -m x'
else m_fail M16; fi
if mutant m17 '# BL-399-GLOBAL-VALUE' ''; then
  to_allow M17 quiet 'git -C . commit -n -m x'
  to_allow M17b quiet 'git --git-dir .git commit -n -m x'
  still    M17c quiet "$NV" 'git --git-dir=.git commit -n -m x'
else m_fail M17; fi
if mutant m18 '# BL-399-GLOBAL-TERMINAL' ''; then
  to_deny M18 pending "$HOLD" 'git --help commit'
else m_fail M18; fi

# core.hooksPath: each place it can be set
if mutant m19 '# BL-399-CFG-DASH-C' '      if (w == "-c" || w == "--config-env") { m += 2; continue }'; then
  to_allow M19 quiet 'git -c core.hooksPath=/dev/null commit -m x'
  to_allow M19b quiet 'git --config-env core.hooksPath=HP commit -m x'
  still    M19c quiet "$NV" 'git -c a.b=c commit -n -m x'
else m_fail M19; fi
if mutant m20 '# BL-399-CFG-CONFIG-ENV' '      if (substr(w, 1, 13) == "--config-env=") { m++; continue }'; then
  to_allow M20 quiet 'git --config-env=core.hooksPath=HP commit -m x'
  still    M20b quiet "$HP" 'git -c core.hooksPath=/dev/null commit -m x'
else m_fail M20; fi
if mutant m21 '# BL-399-CFG-KEY' '      if (key == "core.hooksPath") H = 1'; then
  to_allow M21 quiet 'git -c core.hookspath=/dev/null commit -m x'
  still    M21b quiet "$HP" 'git -c core.hooksPath=/dev/null commit -m x'
else m_fail M21; fi
if mutant m22 '# BL-399-CFG-KEY-HIDDEN' ''; then
  to_allow M22 quiet 'git -c "$KV" commit -m x'
  still    M22b quiet "$HP" 'git -c core.hooksPath=/dev/null commit -m x'
else m_fail M22; fi
if mutant m23 '# BL-399-CFG-ENV-KEY' ''; then
  to_allow M23 quiet 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
  still    M23b quiet "$HP" "GIT_CONFIG_PARAMETERS=\"'core.hooksPath=/dev/null'\" git commit -m x"
else m_fail M23; fi
if mutant m24 '# BL-399-CFG-ENV-PARAMETERS' ''; then
  to_allow M24 quiet "GIT_CONFIG_PARAMETERS=\"'core.hooksPath=/dev/null'\" git commit -m x"
  still    M24b quiet "$HP" 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
else m_fail M24; fi
if mutant m25 '# BL-399-CFG-ASSIGN-POS' '        continue'; then
  to_deny M25 quiet "$HP" "grep -rn 'GIT_CONFIG_KEY_0=core.hooksPath' tests/"
else m_fail M25; fi

# git commit: the flag, and the options that take the next word
if mutant m26 '# BL-399-COMMIT-OPT-LONG' '          if (w == "--no-verify") N = 1'; then
  to_allow M26 quiet 'git commit --no-"veri" -m x'
  still    M26b quiet "$NV" 'git commit --no-"verify" -m x'
else m_fail M26; fi
if mutant m27 '# BL-399-COMMIT-OPT-LONG' '          if (0) N = 1'; then
  to_allow M27 quiet 'git commit --no-"verify" -m x'
  still    M27b quiet "$NV" 'git commit -n -m x'
else m_fail M27; fi
if mutant m28 '# BL-399-COMMIT-OPT-SHORT-N' ''; then
  to_allow M28 quiet 'git commit -n -m x'
  to_allow M28b quiet 'git commit -an -m x'
  to_allow M28c quiet 'git commit -nm "msg"'
else m_fail M28; fi
if mutant m29 '# BL-399-COMMIT-OPT-VALUE' ''; then
  to_deny M29 quiet "$NV" 'git commit -mn'
  to_deny M29b quiet "$NV" 'git commit -m -n'
else m_fail M29; fi
if mutant m30 '# BL-399-COMMIT-OPT-OPTVALUE' ''; then
  to_deny M30 quiet "$NV" 'git commit -Sn -m x'
else m_fail M30; fi
if mutant m31 '# BL-399-COMMIT-OPT-LONGVALUE' ''; then
  to_deny M31 quiet "$NV" 'git commit --message "-n"'
else m_fail M31; fi

# git push
if mutant m32 '# BL-399-PUSH-OPT-NOVERIFY' '        if (w == "--no-verify") V = 1'; then
  to_allow M32 quiet 'git push --no-veri origin main'
  still    M32b quiet "$PV" 'git push --no-verify origin main'
else m_fail M32; fi
if mutant m33 '# BL-399-PUSH-OPT-NOVERIFY' ''; then
  to_allow M33 quiet 'git push --no-verify origin main'
else m_fail M33; fi
if mutant m34 '# BL-399-PUSH-OPT-FORCE' ''; then
  to_allow M34 quiet 'git -C . push -f origin main'
  still    M34b quiet "$FORCE" 'git push -f origin main'
else m_fail M34; fi

# the text rule's --no-verify and the values it leaves out
if mutant m35 '# BL-399-TEXT-NOVERIFY' ''; then
  to_allow M35 quiet 'bash -c "cd . && git commit --no-verify -m y"'
  still    M35b quiet "$NV" 'git commit --no-verify -m x'
else m_fail M35; fi
if mutant m36 '# BL-399-TEXT-DATA-VALUES' ''; then
  to_deny M36 quiet "$NV" 'git commit -m "--no-verify docs"'
else m_fail M36; fi
if mutant m37 '# BL-399-TEXT-DATA-HEREDOC' ''; then
  to_deny M37 quiet "$NV" "git commit -m \"\$(cat <<'EOF'${NL}docs: say why --no-verify is refused${NL}EOF${NL})\""
else m_fail M37; fi
if mutant m43 '# BL-399-TEXT-DATA-COMMAND-POS' '      if (s ~ /^commit([^A-Za-z0-9_]|$)/) { C = 1; commit_args(c, m, n, 1) }'; then
  to_allow M43 quiet 'echo git commit -m "x --no-verify" | sh'
  to_allow M43b quiet "bash -c 'cat | sh' git commit -m x <<'EOF'${NL}git commit --no-verify -m y${NL}EOF"
  still    M43c quiet "$NV" 'git commit --no-verify -m x'
else m_fail M43; fi

# the reader of the shell's own syntax
if mutant m38 '# BL-399-LEX-CONTINUATION' ''; then
  to_allow M38 quiet "git \\${NL}  commit -n -m x"
else m_fail M38; fi
if mutant m39 '# BL-399-LEX-COMMENT' '      if (0) {'; then
  to_deny M39 quiet "$NV" 'git commit -m x # -n'
else m_fail M39; fi
if mutant m40 '# BL-399-LEX-REDIRECT' '      if (0) {'; then
  to_allow M40 quiet 'git 2>&1 commit -n -m x'
else m_fail M40; fi
if mutant m41 '# BL-399-LEX-SUBST' ''; then
  to_allow M41 quiet 'echo "$(cd . && git commit -n -m y)"'
else m_fail M41; fi
if mutant m44 '# BL-399-LEX-CASE' ''; then
  to_allow M44 quiet 'case x in x) git commit -m "--no-verify docs" ;; esac'
else m_fail M44; fi
if mutant m45 '# BL-399-TEXT-NOVERIFY' '        if (!indata(off + p)) { D = 1; break }'; then
  to_allow M45 quiet "git commit -m \"docs: $(mentions 250)\""
  still    M45b quiet "$NV" 'bash -c "cd . && git commit --no-verify -m y"'
else m_fail M45; fi
if mutant m46 '# BL-399-LEX-RUN' '          i += r0 - 1'; then
  to_allow M46 quiet 'git commit -n -m x'
else m_fail M46; fi
if mutant m47 '# BL-399-LEX-UNCLOSED-HEREDOC' '        if (!found) { U = 1; sl = NL + 1; continue }'; then
  to_allow M47 quiet "(( x = 1 << 2 ))${NL}git commit -n -m x"
else m_fail M47; fi
if mutant m42 '# BL-399-LEX-HEREDOC' '      return'; then
  to_allow M42 quiet "git commit -m \"\$(cat <<'EOF'${NL}docs: it's \"odd${NL}EOF${NL})\" -n"
  to_deny  M42b quiet "$NV" "git commit -m \"\$(cat <<'EOF'${NL}docs: explain${NL}git push --no-verify is refused, so is git -c core.hooksPath=/x commit${NL}EOF${NL})\""
else m_fail M42; fi

tally
