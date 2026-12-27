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
#       leaves out, what the reader REFUSES rather than guesses (a `<<` the
#       shell may or may not read as a here-document, a NUL escape in a word
#       git reads, a backquote inside backquotes: bash and zsh disagree on
#       each, measured, so no one shell is the oracle), lookalikes that are not
#       git commands, the force-push arm's verdicts, `gh pr create` and
#       `gh pr new`, and every arm that hangs on "is this a commit" reached
#       behind -C and -c with the plain form's own reason.
#   H   the fast path matches its tokens in any letter case, puts the caller's
#       setting back as found, and still allows a command with no token before
#       anything is sourced (read from an xtrace, so no shim sits in PATH).
#   Z   a command too large for a pipe. On 344598c4 a multi-line command of
#       about 64 KB or more, its trigger on the first line, was allowed by each
#       of the nine deny arms probed: `echo … | grep -q` under pipefail reads a
#       match as a failure once the writer dies on the closed pipe. The word
#       reader reads all of its input, so the arms it drives survive. Also here:
#       the reader takes a word 255 characters at a time, and the edges of that;
#       and the one case with a clock — a here-document of 16,000 lines that
#       each end in a backslash is answered in under 3 s (5.80 s before the
#       joining of such lines had a budget), with the two edges of that budget.
#   U   the reader cannot run (awk fails): one line on stderr, the text rules
#       still hold, and a command whose text could hold a hook-skipping option
#       is refused with that reason — the gate is never quieter than it was.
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
XR='cannot read it for certain'               # the unread arm: refused, not guessed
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
# three more that take the NEXT word, one case each (a table row with no case of
# its own can be deleted unseen). --shallow-file is undocumented; --super-prefix
# is rejected by git 2.54.0 (it took the next word on 2.25.1), so no real run
real deny    R90 commit 'git --shallow-file /dev/null commit -n -m x'
real deny    R91 commit 'git --attr-source HEAD commit -n -m x'
deny  R92 quiet "$NV" 'git --super-prefix x/ commit -n -m x'
# the shell removes quotes and backslashes before git sees a word
real deny    R28 commit 'git commit "-n" -m x'
real deny    R29 commit "git commit '-n' -m x"
real deny    R30 commit 'git commit -"n" -m x'
real deny    R31 commit 'git commit --no-"verify" -m x'
real deny    R32 commit 'git commit --no-"veri" -m x'
real deny    R33 commit '\git commit -n -m x'
real deny    R34 commit '"git" commit -n -m x'
real deny    R35 commit 'git "commit" -n -m x'
# $'…' is decoded as the shell decodes it: \x6e, \156 and \u006e are the letter n
real deny    R103 commit "git commit \$'-\\x6e' -m x"
real deny    R104 commit "git commit \$'-\\156' -m x"
real deny    R105 commit "git \$'c\\x6fmmit' -n -m x"
real deny    R106 commit ": git; \$'g\\x69t' commit -n -m x"
# an octal escape is one byte: the shell keeps its value modulo 256, so \556 is
# \156, the letter n, and \455 is \055, the hyphen (od on bash 3.2.57 and zsh
# 5.9; P26 is the push)
real deny    R122 commit "git commit \$'-\\556' -m x"
real deny    R123 commit "git commit \$'\\455n' -m x"
# zsh and bash 4.2+ decode \u; bash 3.2 keeps it as text and git rejects the word: no one oracle
deny  R107 quiet "$NV" "git commit \$'-\\u006e' -m x"
# an escape neither shell defines: zsh drops the backslash (measured on zsh 5.9:
# it commits through each of these with the hook skipped), bash keeps it and
# git rejects the word. Again no one oracle, so text only
deny  R116 quiet "$NV" "git commit \$'\\-n' -m x"
deny  R117 quiet "$NV" "git \$'co\\mmit' -n -m x"
deny  R118 quiet "$NV" "git commit \$'--no-ver\\ify' -m x"
deny  R119 quiet "$NV" "git \$'\\commit' -n -m x"
# zsh puts a command's path in place of =name (measured: zsh 5.9 commits through
# it with the hook skipped; to bash `=git` is no command)
deny  R121 quiet "$NV" '=git commit -n -m x'
# inside backquotes the shell takes the backslash off \\ \$ and \" (the last
# when the backquotes stand in double quotes) BEFORE it reads the command
real deny    R109 commit '`git commit \\-n -m x`'
real deny    R110 commit 'echo "`git commit \"-n\" -m x`"'
real deny    R111 commit '`echo x\\\\;git commit -n -m x`'
real deny    R112 commit 'echo `echo $(git commit \\-n -m x)`'
real deny    R113 commit 'echo `echo "\$(git commit -n -m x)"`'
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
# ... also when a LATER line equals the operand, in each arithmetic spelling
real deny    R93 commit "((1<<EOF))${NL}git commit -n -m x${NL}EOF"
real deny    R94 commit "echo \$((1<<EOF${NL}))${NL}git commit -n -m x${NL}EOF"
real deny    R95 commit "echo \$[1<<EOF]${NL}git commit -n -m x${NL}EOF]"
real deny    R96 commit "a[1<<EOF]=x${NL}git commit -n -m x${NL}EOF]=x"
# the end line of a here-document, as the shell finds it: a body line ending in a
# backslash is joined to the next first; a backslash-dollar inside a double-quoted
# delimiter is a plain dollar; and with a dollar outside quotes (the delimiter
# $'EOF' ends at the line EOF) nothing is stepped over
real deny    R99  commit "cat <<EOF${NL}EO\\${NL}F${NL}git commit -n -m x${NL}EOF"
real deny    R100 commit "cat <<\$'EOF'${NL}x${NL}EOF${NL}git commit -n -m x${NL}\$EOF"
real deny    R101 commit "cat <<\"\\\$EOF\"${NL}body${NL}\$EOF${NL}git commit -n -m x${NL}\\\$EOF"
real deny    R102 commit "cat <<\$(x)${NL}body${NL}\$(x)${NL}git commit -n -m x${NL}\$"
# an end line that never comes on a line of its own (bash accepts `EOF)`): read on
real deny    R114 commit "git commit -m \"\$(cat <<EOF${NL}msg${NL}EOF)\" -n"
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
# arithmetic is READ as arithmetic, not merely distrusted: beside a shift, a
# message that names the flag is still a message; so is one written with $'…'
real allow   R97 commit "(( x = 1 << 2 ))${NL}git commit -m \"docs: --no-verify\""
real allow   R98 commit "echo \$((1<<20)) >/dev/null; git commit -m \"docs: --no-verify\""
real allow   R108 commit "git commit -m \$'docs: a\\n--no-verify is refused'"
real allow   R120 commit "git commit -m \$'\\e[1mdocs\\e[0m: --no-verify'"
# a ${ } with no quote or substitution inside is one expansion, read whole: its
# text is not commands (HOME is set here, so the default is never used)
real allow   R115 commit 'echo ${HOME:-;git commit -n} >/dev/null; git commit -m x'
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
real deny    P25 push 'echo `git push \\--no-verify origin main`'
# \455 is the hyphen (an octal escape is kept modulo 256, as beside R122)
real deny    P26 push "git push \$'\\455\\455no-verify' origin main"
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
# the key written with $'…' escapes: decoded, so it is shown
real deny    K33 cfg-commit "git -c \$'core.hooks\\x50ath=/dev/null' commit -m x"
real deny    K34 cfg-commit "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=\$'core.hooks\\x50ath' GIT_CONFIG_VALUE_0=/dev/null git commit -m x"
# \P is no escape: P to zsh (measured: it commits, hook skipped), an invalid key to bash
deny  K41 quiet "$HP" "git -c \$'core.hooks\\Path=/dev/null' commit -m x"
# the environment form behind a wrapper option that takes a word, appended with
# +=, built in two steps, and exported beside a bare name
real deny    K35 cfg-commit 'env -u X GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
real deny    K36 cfg-commit 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0+=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
real deny    K37 cfg-commit 'export GIT_CONFIG_COUNT=1 GIT_CONFIG_VALUE_0=/dev/null; export X GIT_CONFIG_KEY_0=core.hooksPath; git commit -m x'
real deny    K38 cfg-commit 'nice -n 10 env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
real deny    K39 cfg-commit 'GIT_CONFIG_KEY_0=core.hooks; GIT_CONFIG_KEY_0+=Path; export GIT_CONFIG_KEY_0 GIT_CONFIG_COUNT=1 GIT_CONFIG_VALUE_0=/dev/null; git commit -m x'
# two more rows of the wrapper-option table, one case each (K35 and K38 are the
# rows of `env -u` and `nice -n`; a row with no case of its own can be deleted
# unseen). `env -C` for real where this host's env takes it; sudo is not run
if env -C . true >/dev/null 2>&1; then
  real deny  K42 cfg-commit 'env -C . GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_COUNT=1 GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
else
  deny  K42 quiet "$HP" 'env -C . GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_COUNT=1 GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
fi
deny  K43 quiet "$HP" 'sudo -u nobody GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_COUNT=1 GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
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
# an option that takes NO word does not make the word after it one: grep is the command
allow K40 quiet "time -p grep -rn 'GIT_CONFIG_KEY_0=core.hooksPath' tests/"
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
# WHAT THE READER DOES NOT GUESS. Where the shell may or may not read a `<<` as a
# here-document, each reading hides a command from the other: stepping over the
# body hides the commit when it was no here-document (`a[1<<EOF]=x`, bash), and
# reading the body as commands lets an apostrophe in it swallow the commit when
# it was one (measured: zsh commits through T15, bash through T16, both through
# T17). So neither is taken, and the git or gh command is refused.
deny  T15 quiet   "$XR" "((cat <<EOF${NL}it's${NL}EOF${NL}) )${NL}git commit -n -m x"
deny  T16 quiet   "$XR" "echo a[1<<EOF]${NL}it's${NL}EOF]${NL}git commit -n -m x"
deny  T17 quiet   "$XR" "cat <<\$'E\\047OF'${NL}x${NL}E'OF${NL}git commit -n -m x"
deny  T18 pending "$XR" "echo a[1<<EOF]${NL}it's${NL}EOF]${NL}gh pr -R o/r new --fill"
# a second here-document after one whose end line never came: the reader looks
# for an end line once (each look reads to the end of the text), then stops
deny  T19 quiet   "$XR" "cat <<A${NL}x${NL}cat <<'B'${NL}it's${NL}B${NL}git commit -n -m x"
# a NUL escape in a word git reads (bash drops what follows it inside the
# quotes, zsh keeps it and the kernel cuts the argument there), and a backquote
# inside backquotes
deny  T20 quiet   "$XR" "git commit \$'--no-\\x76erify\\0' -m x"
# ... also the NUL written \400: an octal escape is kept modulo 256 (measured:
# bash 3.2.57 and zsh 5.9 commit through it with the hook skipped)
deny  T23 quiet   "$XR" "git commit \$'--no-\\x76erify\\400' -m x"
deny  T21 quiet   "$XR" 'echo `echo \`git commit -n -m x\``'
# ... or inside quotes inside backquotes: for bash the first backquote without a
# backslash ends the pair, whatever quotes it stands in (measured: bash 3.2.57
# commits through T22; zsh 5.9 rejects the command)
deny  T22 quiet   "$XR" "\`echo 'a\` ; git commit -n -m x ; \`echo b'\`"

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
# what the unread arm leaves alone: a NUL escape in a word no git or gh reads
# (the `read -d` idiom), and an unreadable `<<` in a command that names neither
allow L21 pending "git ls-files -z | while IFS= read -r -d \$'\\0' f; do :; done"
allow L22 quiet   'echo $[1<<2]; ./scripts/process-checklist.sh --status'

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
# A here-document line that ends in a backslash is joined to the next before the
# end line is looked for, and each join reads the joined line again: 16,000 such
# lines in one body (160 KB) took 5.80 s on 87a11311 (BWK awk, through the hook).
# That cost is BWK awk's, the awk of macOS: gawk 5.2.1 and mawk 1.3.4 answered
# the same input inside a second with no budget at all (measured in an ubuntu
# 24.04 container), so Z13 can only go red where awk is BWK's.
# The joining has a budget — 8,388,608 characters of joined text read
# (`# BL-399-LEX-HEREDOC-JOIN`) — and past it nothing is joined and the git
# command is refused: the reader no longer knows which line ends the body. Z13
# is the cost. Z14 stays inside the budget (1,400 lines of 8 read 7,847,000):
# the end line `EO\` + `F` is found and the commit behind it read. Z15 goes
# past it (1,500 would read 9,007,500): unjoined, the first line that equals
# the delimiter is the last one, `EOF`, and the commit above it would be
# stepped over as body text (measured: bash 3.2.57 and zsh 5.9 commit through
# Z15 with the hook skipped).
joined() { head -c "$(( $1 * 8 ))" /dev/zero | tr '\0' 'x' | fold -w 8 | sed 's/$/\\/'; }
JTAIL="it's${NL}EO\\${NL}F${NL}git commit -n -m x${NL}EOF"
_z0=$SECONDS
run_gate "$GATE" quiet "cat <<EOF${NL}$(joined 16000)${NL}end${NL}EOF${NL}git commit -n -m x"
_zs=$((SECONDS - _z0))
if denied_for "$NV" && [ "$_zs" -lt 3 ]; then pass "Z13 deny, in under 3 s (${_zs} s by the clock)  <= a here-document of 16,000 lines that each end in a backslash, then git commit -n"
else fail_ "Z13" "expected a deny holding '$NV' in under 3 s for a here-document of 16,000 lines that each end in a backslash, then git commit -n — got $(verdict) after ${_zs} s"; fi
real deny    Z14 commit "cat <<EOF${NL}$(joined 1400)${NL}$JTAIL"
deny  Z15 quiet "$XR" "cat <<EOF${NL}$(joined 1500)${NL}$JTAIL"

echo "— U: the reader cannot run —"
# an awk that fails stands in for a missing or broken one; nothing here execs it
mkdir -p "$TOPTMP/noawk"
printf '%s\n' '#!/bin/sh' 'exit 1' > "$TOPTMP/noawk/awk"
chmod +x "$TOPTMP/noawk/awk"
u_case() {   # ID FIXTURE NEEDLE CMD
  G_PATH_PREFIX="$TOPTMP/noawk"
  run_gate "$GATE" "$2" "$4"
  G_PATH_PREFIX=""
  if denied_for "$3" && grep -q 'did not run' "$G_ERR"; then pass "$1 refused for '$3', and stderr says the reader did not run  <= $4"
  else fail_ "$1" "with awk failing, expected a deny holding '$3' and a 'did not run' line on stderr for '$4' — got $(verdict); stderr: $(head -c 120 "$G_ERR" | tr '\n' ' ')"; fi
}
u_case U01 quiet   "$NV"     'git commit --no-verify -m x'
u_case U02 pending "$HOLD"   'git commit -m x'
u_case U03 quiet   "$FORCE"  'git push --force'
u_case U04 pending "$PRHOLD" 'gh pr new --fill'
# fail closed: nothing reads the words, so a command whose TEXT could hold a
# hook-skipping option is refused, and the reason says the reader did not run
u_case U05 quiet   "$XR"     'git commit -n -m x'
u_case U06 quiet   "$XR"     'git push --no-verify origin main'
u_case U07 quiet   "$XR"     'git -c core.hooksPath=/dev/null commit -m x'
u_case U08 quiet   "$XR"     'git -C . commit --no-verify -m x'
u_case U09 quiet   "$XR"     'git commit -"n" -m x'
# ... and only such a command: one that is no commit and holds none is allowed
G_PATH_PREFIX="$TOPTMP/noawk"
run_gate "$GATE" quiet 'git status'
G_PATH_PREFIX=""
if silent && grep -q 'did not run' "$G_ERR"; then pass "U10 with awk failing, 'git status' is still allowed, and stderr says the reader did not run"
else fail_ "U10" "with awk failing, 'git status' was expected to be allowed with a 'did not run' line on stderr — got $(verdict)"; fi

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
  # With the text-rule line gone the commit arm's own reason goes with it (U01's
  # needle); the fail-closed line below it still refuses, with the unread reason.
  G_PATH_PREFIX="$TOPTMP/noawk"
  run_gate "$MUT_GATE" quiet 'git commit --no-verify -m x'
  G_PATH_PREFIX=""
  if denied_for "$XR" && ! denied_for "$NV"; then pass "M15 (MUTATION) with awk failing and the text-rule line gone, the --no-verify reason is gone (the unread arm still refuses)"
  else fail_ "M15 (MUTATION)" "the mutant changed nothing: still $(verdict)"; fi
else m_fail M15; fi
if mutant m51 '# BL-399-READER-UNAVAILABLE-CLOSED' ''; then
  # Not "silent": with awk failing, a commit that gets past this arm dies in the
  # message extractors further down (they are awk too, and the file is set -e),
  # and a hook that dies does not block. The flip is that the deny is gone.
  G_PATH_PREFIX="$TOPTMP/noawk"
  run_gate "$MUT_GATE" quiet 'git commit -n -m x'
  G_PATH_PREFIX=""
  if [ "$(decision)" != deny ]; then pass "M51 (MUTATION) with awk failing and the fail-closed line gone, 'git commit -n' is no longer denied (rc=$G_RC)"
  else fail_ "M51 (MUTATION)" "the mutant changed nothing: still $(verdict)"; fi
else m_fail M51; fi
if mutant m72 '# BL-399-UNREAD' 'if false; then'; then
  to_allow M72 quiet "((cat <<EOF${NL}it's${NL}EOF${NL}) )${NL}git commit -n -m x"
  still    M72b quiet "$NV" 'git commit -n -m x'
else m_fail M72; fi
if mutant m73 '# BL-399-GITGH-TEXT' "  echo \"\$1\" | grep -ciE 'git' >/dev/null"; then
  to_allow M73 pending "echo a[1<<EOF]${NL}it's${NL}EOF]${NL}gh pr -R o/r new --fill"
  still    M73b quiet "$XR" "echo a[1<<EOF]${NL}it's${NL}EOF]${NL}git commit -n -m x"
else m_fail M73; fi
# ... and the three allow-controls of that arm can fail: without the "names git
# or gh" half L22 is refused, with every git command refused when awk fails so
# is U10, and without the "a word git reads" half of the NUL rule so is L21
if mutant m75 '# BL-399-UNREAD' 'if [ "$_GCS_X" = 1 ]; then'; then
  to_deny M75 quiet "$XR" 'echo $[1<<2]; ./scripts/process-checklist.sh --status'
else m_fail M75; fi
if mutant m76 '# BL-399-READER-UNAVAILABLE-CLOSED' '      _GCS_X=1; _GCS_XWHY="unconditional"'; then
  G_PATH_PREFIX="$TOPTMP/noawk"
  run_gate "$MUT_GATE" quiet 'git status'
  G_PATH_PREFIX=""
  if denied_for "$XR"; then pass "M76 (MUTATION) with awk failing and the refusal made unconditional, 'git status' is denied: U10 is what catches it"
  else fail_ "M76 (MUTATION)" "the mutant changed nothing for 'git status' with awk failing — got $(verdict)"; fi
else m_fail M76; fi
if mutant m77 '# BL-399-LEX-NUL' '          if (index(w, PA) > 0) unread(2)'; then
  to_deny M77 pending "$XR" "git ls-files -z | while IFS= read -r -d \$'\\0' f; do :; done"
else m_fail M77; fi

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
# ... and one option of that table at a time: m17 is caught through -C alone, so a
# row with no case of its own could be deleted unseen (R90, R91 and R92 are theirs)
if mutant m48 '# BL-399-GLOBAL-VALUE' '        if (w == "-C" || w == "--git-dir" || w == "--work-tree" || w == "--namespace" || w == "--attr-source" || w == "--super-prefix") { m += 2; continue }'; then
  to_allow M48 quiet 'git --shallow-file /dev/null commit -n -m x'
  still    M48b quiet "$NV" 'git -C . commit -n -m x'
else m_fail M48; fi
if mutant m49 '# BL-399-GLOBAL-VALUE' '        if (w == "-C" || w == "--git-dir" || w == "--work-tree" || w == "--namespace" || w == "--super-prefix" || w == "--shallow-file") { m += 2; continue }'; then
  to_allow M49 quiet 'git --attr-source HEAD commit -n -m x'
  still    M49b quiet "$NV" 'git --shallow-file /dev/null commit -n -m x'
else m_fail M49; fi
if mutant m50 '# BL-399-GLOBAL-VALUE' '        if (w == "-C" || w == "--git-dir" || w == "--work-tree" || w == "--namespace" || w == "--attr-source" || w == "--shallow-file") { m += 2; continue }'; then
  to_allow M50 quiet 'git --super-prefix x/ commit -n -m x'
  still    M50b quiet "$NV" 'git --attr-source HEAD commit -n -m x'
else m_fail M50; fi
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
# the words that may stand before the assignment: the word a wrapper option
# takes (and no other option's next word), a bare name after export, and +=
if mutant m68 '# BL-399-CFG-ASSIGN-OPTARG' ''; then
  to_allow M68 quiet 'env -u X GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
  to_allow M68b quiet 'nice -n 10 env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
else m_fail M68; fi
if mutant m69 '# BL-399-CFG-ASSIGN-OPTARG' '        if (op != "") { op = ""; continue }'; then
  to_deny M69 quiet "$HP" "time -p grep -rn 'GIT_CONFIG_KEY_0=core.hooksPath' tests/"
else m_fail M69; fi
# ... and one row of that table at a time: m68 is caught through `env -u` and
# `nice -n` alone, so the table less its `env -C` row, then less its `sudo -u`
# row (K42 and K43 are theirs)
if mutant m81 '# BL-399-CFG-ASSIGN-OPTARG-TABLE' '      OPA = " env:-u env:-P env:-S env:-L env:-U env:-a sudo:-u sudo:-g sudo:-h sudo:-p sudo:-C sudo:-D sudo:-R sudo:-T sudo:-r sudo:-t sudo:-U nice:-n exec:-a "'; then
  to_allow M81 quiet 'env -C . GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_COUNT=1 GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
  still    M81b quiet "$HP" 'env -u X GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
else m_fail M81; fi
if mutant m82 '# BL-399-CFG-ASSIGN-OPTARG-TABLE' '      OPA = " env:-u env:-C env:-P env:-S env:-L env:-U env:-a sudo:-g sudo:-h sudo:-p sudo:-C sudo:-D sudo:-R sudo:-T sudo:-r sudo:-t sudo:-U nice:-n exec:-a "'; then
  to_allow M82 quiet 'sudo -u nobody GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_COUNT=1 GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
  still    M82b quiet "$HP" 'env -C . GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_COUNT=1 GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
else m_fail M82; fi
if mutant m70 '# BL-399-CFG-ASSIGN-NAME' ''; then
  to_allow M70 quiet 'export GIT_CONFIG_COUNT=1 GIT_CONFIG_VALUE_0=/dev/null; export X GIT_CONFIG_KEY_0=core.hooksPath; git commit -m x'
else m_fail M70; fi
if mutant m71 '# BL-399-CFG-ENV-APPEND' ''; then
  to_allow M71 quiet 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0+=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
  still    M71b quiet "$HP" 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git commit -m x'
else m_fail M71; fi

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
  to_allow M47 quiet "git commit -m \"\$(cat <<EOF${NL}msg${NL}EOF)\" -n"
else m_fail M47; fi
# arithmetic: the `<<` that is a shift for certain, the one that may be, and
# the square brackets
if mutant m52 '# BL-399-LEX-SHIFT' ''; then
  to_allow M52 quiet "((1<<EOF))${NL}git commit -n -m x${NL}EOF"
  to_allow M52b quiet "echo \$((1<<EOF${NL}))${NL}git commit -n -m x${NL}EOF"
else m_fail M52; fi
if mutant m53 '# BL-399-LEX-ARITH' '        else if (ch == ")") { if (--dep == 0) return }'; then
  # never certain: every (( pair is then one in which a << is unread, and R97 is refused
  to_deny M53 quiet "$NV" "(( x = 1 << 2 ))${NL}git commit -m \"docs: --no-verify\""
  still   M53b quiet "$NV" "((1<<EOF))${NL}git commit -n -m x${NL}EOF"
else m_fail M53; fi
if mutant m54 '# BL-399-LEX-HEREDOC-AMBIGUOUS' ''; then
  to_allow M54 quiet "echo \$[1<<EOF]${NL}git commit -n -m x${NL}EOF]"
  to_allow M54b quiet "a[1<<EOF]=x${NL}git commit -n -m x${NL}EOF]=x"
else m_fail M54; fi
if mutant m55 '# BL-399-LEX-BRACKET' '        if (0) br[d]++'; then
  to_allow M55 quiet "a[1<<EOF]=x${NL}git commit -n -m x${NL}EOF]=x"
  still    M55b quiet "$NV" "((1<<EOF))${NL}git commit -n -m x${NL}EOF"
else m_fail M55; fi
# here-documents: the end line as the shell finds it, and when to stop looking
if mutant m57 '# BL-399-LEX-HEREDOC-GIVEUP' ''; then
  # still looking after an end line that never came: B is found and stepped
  # over, the commit is read, and T19 gets the --no-verify reason instead
  to_deny M57 quiet "$NV" "cat <<A${NL}x${NL}cat <<'B'${NL}it's${NL}B${NL}git commit -n -m x"
else m_fail M57; fi
if mutant m58 '# BL-399-LEX-HEREDOC-DOLLAR' ''; then
  to_allow M58 quiet "cat <<\$'EOF'${NL}x${NL}EOF${NL}git commit -n -m x${NL}\$EOF"
  to_allow M58b quiet "cat <<\$(x)${NL}body${NL}\$(x)${NL}git commit -n -m x${NL}\$"
else m_fail M58; fi
if mutant m59 '# BL-399-LEX-HEREDOC-DQ' ''; then
  to_allow M59 quiet "cat <<\"\\\$EOF\"${NL}body${NL}\$EOF${NL}git commit -n -m x${NL}\\\$EOF"
else m_fail M59; fi
if mutant m60 '# BL-399-LEX-HEREDOC-JOIN' ''; then
  to_allow M60 quiet "cat <<EOF${NL}EO\\${NL}F${NL}git commit -n -m x${NL}EOF"
else m_fail M60; fi
# ... and the budget of that joining, three ways. Without it (the line as it
# was) the end line of Z15 is found again, so its reason changes; that Z13 then
# takes its 5.80 s again is measured by hand, on BWK awk: with gawk or mawk the
# join is fast without a budget, so a mutant cannot show that duration on every
# machine. Without the refusal the reader looks on unjoined and steps over the
# commit. With half the budget Z14 is past it.
if mutant m83 '# BL-399-LEX-HEREDOC-JOIN' '          if (!HQ[d, h]) while (k < NL && match(t, /\\+$/) && RLENGTH % 2 == 1) t = substr(t, 1, length(t) - 1) LN[++k]'; then
  to_deny M83 quiet "$NV" "cat <<EOF${NL}$(joined 1500)${NL}$JTAIL"
else m_fail M83; fi
if mutant m84 '# BL-399-LEX-HEREDOC-JOIN' '          if (!HQ[d, h]) while (k < NL && match(t, /\\+$/) && RLENGTH % 2 == 1) { if ((HJ += length(t)) > 8388608) break; t = substr(t, 1, length(t) - 1) LN[++k] }'; then
  to_allow M84 quiet "cat <<EOF${NL}$(joined 1500)${NL}$JTAIL"
else m_fail M84; fi
if mutant m85 '# BL-399-LEX-HEREDOC-JOIN' '          if (!HQ[d, h]) while (k < NL && match(t, /\\+$/) && RLENGTH % 2 == 1) { if ((HJ += length(t)) > 4194304) { unread(1); break }; t = substr(t, 1, length(t) - 1) LN[++k] }'; then
  to_deny M85 quiet "$XR" "cat <<EOF${NL}$(joined 1400)${NL}$JTAIL"
else m_fail M85; fi
# $'…' escapes, and the text inside backquotes
if mutant m61 '# BL-399-LEX-ANSI' '          if (ch0 == "\\" && i < L) { markexp(d, 2); tok[d] = tok[d] substr(src, i + 1, 1); i++; continue }'; then
  to_allow M61 quiet "git commit \$'-\\x6e' -m x"
  to_allow M61b quiet "git -c \$'core.hooks\\x50ath=/dev/null' commit -m x"
  still    M61c quiet "$NV" 'git commit -n -m x'
else m_fail M61; fi
if mutant m62 '# BL-399-LEX-NUL' ''; then
  to_allow M62 quiet "git commit \$'--no-\\x76erify\\0' -m x"
else m_fail M62; fi
# an octal escape past \377 is its value modulo 256: a letter, a hyphen, a NUL
if mutant m80 '# BL-399-LEX-ANSI-OCTAL' ''; then
  to_allow M80 quiet "git commit \$'-\\556' -m x"
  to_allow M80b quiet "git commit \$'\\455n' -m x"
  to_allow M80c quiet "git push \$'\\455\\455no-verify' origin main"
  to_allow M80d quiet "git commit \$'--no-\\x76erify\\400' -m x"
  still    M80e quiet "$NV" "git commit \$'-\\156' -m x"
else m_fail M80; fi
if mutant m78 '# BL-399-LEX-ANSI-OTHER' '      } else { markexp(d, 2); return PH }'; then
  to_allow M78 quiet "git commit \$'\\-n' -m x"
  to_allow M78b quiet "git \$'co\\mmit' -n -m x"
  still    M78c quiet "$NV" "git commit \$'-\\x6e' -m x"
else m_fail M78; fi
if mutant m79 '# BL-399-GITWORD-EQUALS' ''; then
  to_allow M79 quiet '=git commit -n -m x'
  still    M79b quiet "$NV" 'git commit -n -m x'
else m_fail M79; fi
if mutant m63 '# BL-399-LEX-BACKQUOTE-BACKSLASH' '              else if (0) {'; then
  to_allow M63 quiet '`git commit \\-n -m x`'
else m_fail M63; fi
if mutant m64 '# BL-399-LEX-BACKQUOTE-LIVE' '              else if (0) { i--; continue }'; then
  to_allow M64 quiet 'echo "`git commit \"-n\" -m x`"'
else m_fail M64; fi
if mutant m65 '# BL-399-LEX-BACKQUOTE-DQ' ''; then
  to_allow M65 quiet 'echo `echo "\$(git commit -n -m x)"`'
else m_fail M65; fi
if mutant m66 '# BL-399-LEX-BACKQUOTE-NESTED' '              if (0) unread(3)'; then
  to_allow M66 quiet 'echo `echo \`git commit -n -m x\``'
else m_fail M66; fi
if mutant m67 '# BL-399-LEX-BACKQUOTE-QUOTED' ''; then
  to_allow M67 quiet "\`echo 'a\` ; git commit -n -m x ; \`echo b'\`"
else m_fail M67; fi
# a simple ${ } is read whole (the look for its closing brace is bounded, and
# what is not read to its end is read as text: then its words are commands)
if mutant m74 '# BL-399-LEX-BRACE' '        w = ""; n = 0; dep = 1; ok = 0'; then
  to_deny M74 quiet "$NV" 'echo ${HOME:-;git commit -n} >/dev/null; git commit -m x'
else m_fail M74; fi
if mutant m42 '# BL-399-LEX-HEREDOC' '      return'; then
  to_allow M42 quiet "git commit -m \"\$(cat <<'EOF'${NL}docs: it's \"odd${NL}EOF${NL})\" -n"
  to_deny  M42b quiet "$NV" "git commit -m \"\$(cat <<'EOF'${NL}docs: explain${NL}git push --no-verify is refused, so is git -c core.hooksPath=/x commit${NL}EOF${NL})\""
else m_fail M42; fi

tally
