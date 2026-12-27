#!/usr/bin/env bash
# tests/test-bl370-gate-fast-path.sh
#
# `## BL-370:` — the PreToolUse commit gate's early-exit fast path.
#
# scripts/pre-commit-gate.sh is registered on `"matcher": "Bash"` with no
# filter, so it runs on EVERY Bash tool call. Measured on the 72357274 tree, a
# call that no arm can concern (`ls -la`) cost 33 ms, 22 of them in fifteen
# `echo | grep` spawns for classifiers that could not match. `# BL-370-FASTPATH`
# allows such a call before anything is sourced, resolved or classified, when
# the command text holds NONE of the substrings every arm's trigger needs, and
# falls through UNCHANGED otherwise. Changing what the gate allows or denies is
# the one thing the fast path must never do, and this suite exists to say so by
# measurement, not by assertion.
#
# THREE THINGS ARE PINNED, EACH IN THE ONLY WAY IT CAN BE:
#
#   D   DIFFERENTIAL. The REFERENCE gate is the current gate with the fenced
#       fast-path block (`# BL-370-FASTPATH-BEGIN` … `-END`) stripped — derived
#       at run time, never a copy, so the pin does not go stale on the next
#       unrelated edit to the gate and needs no git history. Both gates run from
#       a full mirror of scripts/ (process-checklist.sh and the libs are
#       reached through $SCRIPT_DIR) against a fresh scratch scaffold per run,
#       over a corpus of commands: ones no arm can match, ones that carry a
#       token but match no arm (`echo digit`, `ghost`, `git status`), every
#       denying arm, the WARN arm, the TDD-ledger write, the heredoc commit,
#       four payload shapes (Bash, legacy `.command`, non-Bash tool_name, no
#       command), malformed and empty stdin, and the argument-bearing calls.
#       For each: identical stdout, identical stderr, identical exit code and
#       an identical scaffold tree after the call (every file outside .git/,
#       timestamps normalised), AND the expected verdict on BOTH sides — so a
#       fixture that stops denying is a red case, not a vacuous green one.
#       BL370_REFERENCE_GATE=<file> replaces the derived reference with a file
#       (used once at the fix commit with `git show 72357274:scripts/pre-commit-gate.sh`).
#
#   F   THE FAST PATH FIRES. No case in D can see it — identical behaviour is
#       the design — so a `grep` shim first in PATH records every spawn: for
#       `ls -la` the new gate spawns no grep at all and the reference gate
#       spawns some (the control), and for `git commit -m x` the new gate
#       spawns grep too (it fell through). This is the case that catches a
#       fast path that never fires; timing is deliberately not asserted.
#
#   S   SYNC PIN. The predicate's tokens are read from the gate
#       (`# BL-370-FASTPATH-PREDICATE`), and every site in the gate that
#       inspects $COMMAND or $INPUT is DERIVED from its source by sync-pin.awk
#       (below): classifier calls (`_is_* "$COMMAND"`, regex resolved from the
#       function body), `… "$COMMAND" | grep …` (pattern parsed, `!` and `-v`
#       seen as negation), pipes into awk/sed/jq (extraction, never a trigger),
#       `[ -z "$COMMAND" ]` (ignored). A site is COVERED when every top-level
#       alternative of its regex carries a token outside bracket expressions
#       and optional groups, or when it can only run after such a site matched:
#       top level after the `IS_COMMIT`/`IS_PR` exit guard; in a function after
#       a `_is_* "$COMMAND" || return 0` guard or a `return 0` on flags set by
#       covered lines (pa_check's shape); or in a function whose every call site
#       is such a position (fixpoint — the message extractors). Anything the
#       pin cannot classify is UNCOVERED, so a future arm written as
#       `[[ "$COMMAND" == *docker* ]]` fails the pin until it is taught the
#       shape, which is the direction a sync pin must fail in. Vacuity floor:
#       fewer than 20 sites or 3 classifiers found is a broken derivation, not
#       a pass. S-m1…S-m8 and S-m11 prove the pin on mutated COPIES of the
#       gate: a top-level `docker push` arm, a `git push|docker push`
#       alternation, an unguarded function, a token deleted from the
#       predicate, a negated grep, an unknown shape, the exit guard removed, a
#       classifier whose regex lost its token, a classifier fed a MODIFIED
#       copy of the command (`${COMMAND//docker/git}`, the re-review's m11 —
#       a different string, so the site is unknown) — each must be named
#       UNCOVERED.
#       WHAT S DOES NOT CLAIM: a regex whose token is spelled with regex
#       syntax (`g[i]t`, `gi+t`) reads as uncovered (a false red, fixed by
#       spelling the token out); a token hidden inside a mandatory group
#       is credited only when every alternative of that group carries one;
#       and a classifier that stores `$1` in a global and reads it later
#       through a `case` (the re-review's m10) is credited at its call site —
#       the pin does not follow the deferred read. Nor does it claim, since
#       `## BL-399:`, that the fast path and the body agree: it credits a
#       classifier from the regex in its body, and the classifiers now also
#       answer from the word reader, which removes quotes and backslashes the
#       predicate's raw-text tokens do not see. `g\it commit -n` holds no
#       token, is allowed at `# BL-370-FASTPATH-ALLOW`, and is denied by the
#       same gate with that allow off (measured; `## BL-399:` residual 8).
#
# Mutants of the REAL gate (run by hand, recorded on `## BL-370:`): a token
# dropped from the predicate (the arm's D cases red, S red); the predicate arm
# made unconditional (every arm case red); the allow arm neutered (D green by
# design, F red); the read-once guard removed (stdin read twice, every arm
# allowed, D red everywhere); the `$#` guard widened (the --help case red).
#
# Hermetic: temp dirs only, no network, no init.sh, SKIP_LINT=1 on every gate
# call (the lints are pinned by tests/test-pre-commit-gate-lints.sh and scan
# the whole tree, ~90 s each). bash 3.2 compatible; the pin's awk is POSIX
# (no gensub, no length without parens).

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GATE="$REPO_ROOT/scripts/pre-commit-gate.sh"
# `## BL-370:` shim hardening (2026-12-05). Section F puts a `grep` shim first in
# PATH that execs $REAL_GREP. Resolved on the CALLER's PATH that could be a
# wrapper script or a stale shim, and a script that calls grep makes the shim
# exec a script that execs the shim, without bound — the 2026-11-11 runaway: one
# `sh` spun 13 h until a kernel panic. Three layers: a clean-PATH resolver (here),
# a refusal of any target that is not a binary (setup, below) and a re-entry guard
# inside the shim (write_shim, section F). Section H proves each one.
# BL370_REAL_GREP=<path> replaces the resolution — the refusal still applies; it
# exists so H3 can point the suite at a script and watch setup refuse.
bl370_resolve_grep() {   # BL-370-SHIM-REAL-GREP: never the caller's PATH
  # `hash -r` first: a grep already hashed in this process — a poison one, run once
  # with its dir first in PATH — answers `command -v` whatever PATH says, inside
  # $(…) too (measured, bash 3.2; H1b). The lookup below must start from nothing.
  hash -r
  if [ -n "${BL370_REAL_GREP:-}" ]; then printf '%s\n' "$BL370_REAL_GREP"; return 0; fi
  PATH=/usr/bin:/bin command -v grep
}
# a regular, executable file whose first two bytes are not `#!`
bl370_grep_is_binary() {
  [ -f "$1" ] && [ -x "$1" ] && [ "$(head -c 2 "$1" 2>/dev/null)" != "#!" ]
}
REAL_GREP="$(bl370_resolve_grep)"

PASSED=0
FAILED=0
SKIPPED=0
pass()  { echo "  [PASS] $1"; PASSED=$((PASSED + 1)); }
fail_() { echo "  [FAIL] $1 — $2"; FAILED=$((FAILED + 1)); }
skip_() { echo "  [SKIP] $1 — $2"; SKIPPED=$((SKIPPED + 1)); }

TOPTMP="$(mktemp -d)"
TOPTMP_P="$(cd "$TOPTMP" && pwd -P)"
trap 'rm -rf "$TOPTMP"' EXIT INT TERM

tally() {
  echo ""
  echo "Results: $PASSED passed, $FAILED failed, $SKIPPED skipped"
  [ "$FAILED" -eq 0 ] && exit 0 || exit 1
}

if [ ! -f "$GATE" ] || ! command -v jq >/dev/null 2>&1 || [ -z "$REAL_GREP" ]; then
  fail_ "setup" "scripts/pre-commit-gate.sh, jq or grep missing"
  tally
fi
# BL-370-SHIM-ENV-CLEAN: a BL370_SHIM_ACTIVE or BL370_SHIM_DEPTH leaked from the
# caller's environment would make every shim entry exit 97 (or 86) and H5/H6 tell
# the wrong story (a re-entry or a recursion that never happened). Refuse at setup
# instead — both names, the flag and the counter the same shim reads.
[ -z "${BL370_SHIM_ACTIVE:-}${BL370_SHIM_DEPTH:-}" ] || { fail_ "setup" "BL370_SHIM_ACTIVE or BL370_SHIM_DEPTH is set in the caller's environment; unset both (the F-case grep shim would read them as its own re-entry or depth and exit 97 or 86 on every call)"; tally; }
# BL-370-SHIM-REFUSE-SCRIPT: F's shim execs $REAL_GREP; a script there would make
# it exec itself without bound. Refuse before any scaffold, gate or shim exists.
if ! bl370_grep_is_binary "$REAL_GREP"; then
  fail_ "setup" "grep resolved to '$REAL_GREP', which is not a regular executable binary (a #!-script: a wrapper or a stale shim) — the F-case grep shim would exec it, and a script that calls grep makes the shim exec itself without bound (the 2026-11-11 runaway); refusing to run"
  tally
fi

echo "BL-370: gate fast path — differential, spawn proof, sync pin (interpreter: $BASH, $BASH_VERSION)"

# ── The sync pin's analyser ──────────────────────────────────────────────────
# Input: the gate. -v TOKENS="git|gh|…" (from the predicate line). Prints one
# "SITE <line> <scope> <tb|--> <kind> <detail>" per inspecting site, one
# "UNCOVERED <line> <reason>" per site the fast path cannot vouch for, and a
# final "SUMMARY sites=N classifiers=N functions=N uncovered=N". Exit 1 iff
# anything is UNCOVERED or a precondition (fence, exit guard, floors) fails.
cat > "$TOPTMP/sync-pin.awk" <<'AWK'
function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }

# ---- regex coverage: does every top-level alternative carry a token? ----
# bracket_end(s,i): s[i]=="[" -> index of the closing "]" (handles [^…], []…], [:class:]).
function bracket_end(s, i,   n, j, k) {
  n = length(s); j = i + 1
  if (substr(s, j, 1) == "^") j++
  if (substr(s, j, 1) == "]") j++
  while (j <= n) {
    if (substr(s, j, 2) == "[:") {
      k = index(substr(s, j + 2), ":]")
      if (k == 0) return n
      j = j + 2 + k + 1
      continue
    }
    if (substr(s, j, 1) == "]") return j
    j++
  }
  return n
}
# group_end(s,i): s[i]=="(" -> index of the matching ")".
function group_end(s, i,   n, j, d, c) {
  n = length(s); d = 0
  for (j = i; j <= n; j++) {
    c = substr(s, j, 1)
    if (c == "\\") { j++; continue }
    if (c == "[") { j = bracket_end(s, j); continue }
    if (c == "(") d++
    else if (c == ")") { d--; if (d == 0) return j }
  }
  return n
}
# split_alts(s, arr): top-level alternatives of an ERE (| at depth 0, outside brackets).
function split_alts(s, arr,   n, i, c, d, cur, cnt, j) {
  n = length(s); d = 0; cur = ""; cnt = 0
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (c == "\\") { cur = cur c substr(s, i + 1, 1); i++; continue }
    if (c == "[") { j = bracket_end(s, i); cur = cur substr(s, i, j - i + 1); i = j; continue }
    if (c == "(") d++
    else if (c == ")") d--
    if (c == "|" && d == 0) { arr[++cnt] = cur; cur = ""; continue }
    cur = cur c
  }
  arr[++cnt] = cur
  return cnt
}
# alt_ok(alt): 1 iff some token is mandatory in this alternative.
function alt_ok(alt,   n, i, c, j, body, flat, nxt, t, p, k, pos, after, q) {
  flat = ""; n = length(alt); i = 1
  while (i <= n) {
    c = substr(alt, i, 1)
    if (c == "\\") { flat = flat "#"; i += 2; continue }
    if (c == "[") { j = bracket_end(alt, i); flat = flat "#"; i = j + 1; continue }
    if (c == "(") {
      j = group_end(alt, i)
      nxt = substr(alt, j + 1, 1)
      if (nxt == "?" || nxt == "*" || substr(alt, j + 1, 2) == "{0") {
        flat = flat "#"
        if (nxt == "{") { q = index(substr(alt, j + 1), "}"); i = (q == 0 ? n + 1 : j + 1 + q) } else i = j + 2
        continue
      }
      body = substr(alt, i + 1, j - i - 1)
      if (covered(body)) return 1
      flat = flat "#"; i = j + 1; continue
    }
    flat = flat c; i++
  }
  for (t = 1; t <= ntok; t++) {
    p = 1
    while ((k = index(substr(flat, p), tok[t])) > 0) {
      pos = p + k - 1
      after = substr(flat, pos + length(tok[t]), 2)
      if (substr(after, 1, 1) != "?" && substr(after, 1, 1) != "*" && after != "{0") return 1
      p = pos + 1
    }
  }
  return 0
}
function covered(s,   alts, n, i) {
  n = split_alts(s, alts)
  for (i = 1; i <= n; i++) if (!alt_ok(alts[i])) return 0
  return 1
}

# ---- shell-literal parsing ----
# read_word(s, i): the shell word starting at s[i] with one layer of quoting
# removed ('…' with the '\'' idiom, "…" with \" \\ \$ \` escapes, or bare).
# Sets RW_END to the index of the last char consumed.
function read_word(s, i,   n, c, out, q) {
  n = length(s); out = ""
  if (substr(s, i, 1) == "'") {
    i++
    while (i <= n) {
      c = substr(s, i, 1)
      if (c == "'") {
        if (substr(s, i, 4) == "'\\''") { out = out "'"; i += 4; continue }
        break
      }
      out = out c; i++
    }
    RW_END = i; return out
  }
  if (substr(s, i, 1) == "\"") {
    i++
    while (i <= n) {
      c = substr(s, i, 1)
      if (c == "\\" && index("\"\\$`", substr(s, i + 1, 1)) > 0) { out = out substr(s, i + 1, 1); i += 2; continue }
      if (c == "\"") break
      out = out c; i++
    }
    RW_END = i; return out
  }
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == " " || c == "\t" || c == ";" || c == ")" || c == "&" || c == "|") break
    out = out c; i++
  }
  RW_END = i - 1; return out
}
# grep_pattern(rest): rest = text after "grep"; returns the pattern word, sets
# GP_NEG=1 when an option inverts the match (-v, -L). "" when none is found.
function grep_pattern(rest,   n, i, w, c) {
  GP_NEG = 0; n = length(rest); i = 1
  while (i <= n) {
    while (i <= n && (substr(rest, i, 1) == " " || substr(rest, i, 1) == "\t")) i++
    if (i > n) return ""
    c = substr(rest, i, 1)
    if (c == "-") {
      w = read_word(rest, i); i = RW_END + 1
      if (w == "--" || w == "-e") {
        while (i <= n && (substr(rest, i, 1) == " " || substr(rest, i, 1) == "\t")) i++
        if (i > n) return ""
        w = read_word(rest, i); i = RW_END + 1
        return w
      }
      if (index(w, "v") > 0 || index(w, "L") > 0) GP_NEG = 1
      continue
    }
    return read_word(rest, i)
  }
  return ""
}

# ---- site classification ----
# classify(line, p, endpos): the inspection at a $COMMAND/$INPUT reference
# starting at p (the "$") and ending at endpos. Sets C_KIND
# (classifier|grep|extract|empty|case|unknown), C_TB (token-bearing, after
# negation), C_DESC.
function classify(line, p, endpos,   pre, post, m, name, pre2, neg, target, pat, rest, tbv, nm, after) {
  pre = substr(line, 1, p - 1); post = substr(line, endpos + 1)
  if (substr(pre, length(pre), 1) == "\"") pre = substr(pre, 1, length(pre) - 1)
  if (substr(post, 1, 1) == "\"") post = substr(post, 2)
  pre2 = trim(pre)
  C_TB = 0; C_DESC = ""
  # BL-370-PIN-MODIFIED-COPY: ${COMMAND//docker/git}, ${COMMAND#*;}, ${COMMAND:0:40},
  # ${COMMAND^^} … are a DIFFERENT string; whatever inspects them says nothing about
  # the command itself, so the site is unknown. Only the plain ${NAME} and the
  # defaults ${NAME:-…} ${NAME:=…} ${NAME:?…} (the text itself when it is set) pass.
  if (substr(line, p, 2) == "${") {
    nm = substr(line, p + 2); sub(/[^A-Za-z0-9_].*$/, "", nm)
    after = substr(line, p + 2 + length(nm), 2)
    if (substr(after, 1, 1) != "}" && after !~ /^:[-=?]/) {
      C_KIND = "unknown"; C_DESC = "a modified copy of the command text (" substr(line, p, endpos - p + 1) "), not the text itself"
      return
    }
  }
  if (pre2 ~ /\[\[?[[:space:]]+-[zn]$/) { C_KIND = "empty"; return }
  if (pre2 ~ /case$/) { C_KIND = "case"; C_DESC = "case on the command text"; return }
  if (match(pre2, /_is_[A-Za-z0-9_]+$/)) {
    name = substr(pre2, RSTART, RLENGTH)
    neg = (trim(substr(pre2, 1, RSTART - 1)) ~ /!$/)
    C_KIND = "classifier"; C_DESC = name
    if (!(name in cls_re)) { C_DESC = name " (no regex found in its body)"; return }
    C_DESC = name " /" cls_re[name] "/"
    C_TB = (!neg && covered(cls_re[name])) ? 1 : 0
    if (neg) C_DESC = C_DESC " NEGATED"
    return
  }
  if (match(post, /^[[:space:]]*\|[[:space:]]*[A-Za-z_][A-Za-z0-9_-]*/)) {
    target = trim(substr(post, RSTART, RLENGTH)); sub(/^\|[[:space:]]*/, "", target)
    rest = substr(post, RSTART + RLENGTH)
    if (target == "grep") {
      pat = grep_pattern(rest)
      pre2 = pre
      sub(/(echo|printf[[:space:]]+('%s(\\n)?'|"%s(\\n)?"))[[:space:]]*$/, "", pre2)
      neg = (trim(pre2) ~ /!$/) || GP_NEG
      C_KIND = "grep"; C_DESC = "/" pat "/" (neg ? " NEGATED" : "")
      if (pat == "") { C_DESC = "grep with no pattern found"; return }
      C_TB = (!neg && covered(pat)) ? 1 : 0
      return
    }
    C_KIND = "extract"; C_DESC = "| " target; return
  }
  C_KIND = "unknown"; C_DESC = "unclassifiable use of the command text"
}
# var_ref(line, from): position of the next $COMMAND / ${COMMAND… / $INPUT /
# ${INPUT… reference at or after `from`; sets VR_END. 0 when none.
function var_ref(line, from,   rest, best, k, cand, p, e, q) {
  rest = substr(line, from); best = 0
  split("$COMMAND ${COMMAND $INPUT ${INPUT", cand, " ")
  for (k = 1; k <= 4; k++) {
    p = index(rest, cand[k])
    if (p > 0 && (best == 0 || p < best)) best = p
  }
  if (best == 0) return 0
  p = from + best - 1
  if (substr(line, p + 1, 1) == "{") { q = index(substr(line, p), "}"); e = (q == 0 ? length(line) : p + q - 1) }
  else { e = p + 1; while (e < length(line) && substr(line, e + 1, 1) ~ /[A-Za-z0-9_]/) e++ }
  VR_END = e
  return p
}

BEGIN {
  ntok = split(TOKENS, tok, "|")
  nsites = 0; ncls = 0; nfun = 0; nunc = 0
  fence_b = 0; fence_e = 0; exitguard = 0; nguards = 0
  RW_END = 0; GP_NEG = 0; VR_END = 0
}
{ L[NR] = $0 }
END {
  N = NR
  if (ntok < 1 || TOKENS == "") { print "UNCOVERED 0 no predicate tokens given"; nunc++ }
  # pass A — functions, fence, exit guard, classifier regexes
  cur = ""
  for (n = 1; n <= N; n++) {
    line = L[n]
    if (line ~ /^[A-Za-z_][A-Za-z0-9_]*\(\)[[:space:]]*\{/) {
      cur = line; sub(/\(.*$/, "", cur); fstart[cur] = n; nfun++
    }
    fn_of[n] = (cur == "" ? "top" : cur)
    if (cur != "" && line ~ /^\}/) { fend[cur] = n; cur = "" }
    if (index(line, "# BL-370-FASTPATH-BEGIN") > 0) fence_b = n
    if (index(line, "# BL-370-FASTPATH-END") > 0) fence_e = n
    if (fn_of[n] == "top" && index(line, "[ \"$IS_COMMIT\" = false ] && [ \"$IS_PR\" = false ]") > 0) { exitguard = n; nguards++ }
    if (cur ~ /^_is_/ && line ~ /"\$1"[[:space:]]*\|[[:space:]]*grep/) {
      rest = line; sub(/^.*\|[[:space:]]*grep/, "", rest)
      cls_re[cur] = grep_pattern(rest); ncls++
    }
  }
  if (fence_b == 0 || fence_e == 0 || fence_e <= fence_b) { print "UNCOVERED 0 fast-path fence (# BL-370-FASTPATH-BEGIN/END) not found or malformed"; nunc++ }
  if (nguards != 1) { print "UNCOVERED 0 the IS_COMMIT/IS_PR exit guard was found " nguards " times (need exactly 1)"; nunc++; exitguard = N + 1 }
  # pass B — inspecting sites
  for (n = 1; n <= N; n++) {
    line = L[n]
    if (line ~ /^[[:space:]]*#/) continue
    if (fence_b > 0 && n >= fence_b && n <= fence_e) continue
    if (line ~ /^[[:space:]]*(COMMAND|INPUT)=/) continue
    from = 1; first = 1; line_tb = 0; line_desc = ""; has_or = (index(line, "||") > 0); any = 0; all_tb = 1
    while ((p = var_ref(line, from)) > 0) {
      classify(line, p, VR_END)
      from = VR_END + 1
      if (C_KIND == "empty") continue
      any = 1
      if (!C_TB) all_tb = 0
      if (first) { line_tb = C_TB; line_desc = C_KIND " " C_DESC; first = 0 }
    }
    if (!any) continue
    if (has_or && !all_tb) line_tb = 0
    nsites++
    site_n[nsites] = n; site_tb[nsites] = line_tb; site_fn[nsites] = fn_of[n]; site_desc[nsites] = line_desc
    printf "SITE %d %s %s %s\n", n, fn_of[n], (line_tb ? "tb" : "--"), line_desc
    if (fn_of[n] != "top") { fn_nins[fn_of[n]]++ }
  }
  # pass C — per-function guards
  for (f in fstart) {
    if (!(f in fn_nins)) continue
    guardline[f] = 0; alltb[f] = 1; split("", flags)
    if (!(f in fend)) fend[f] = N
    for (n = fstart[f] + 1; n < fend[f]; n++) {
      line = L[n]
      if (line ~ /^[[:space:]]*#/) continue
      is_site = 0
      for (k = 1; k <= nsites; k++) if (site_n[k] == n) { is_site = k; break }
      if (is_site) {
        if (!site_tb[is_site]) { alltb[f] = 0; break }
        if (line ~ /\|\|[[:space:]]*return 0([[:space:]]|$)/) { guardline[f] = n; break }
        if (match(line, /&&[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=true/)) { v = substr(line, RSTART, RLENGTH); sub(/^&&[[:space:]]*/, "", v); sub(/=true$/, "", v); flags[v] = 1 }
        continue
      }
      if (line ~ /return 0/ && (index(line, "&&") > 0 || index(line, "||") > 0)) {
        t = line; ok = 1; cnt = 0
        while (match(t, /\$[A-Za-z_][A-Za-z0-9_]*/)) {
          v = substr(t, RSTART + 1, RLENGTH - 1); cnt++
          if (!(v in flags)) ok = 0
          t = substr(t, RSTART + RLENGTH)
        }
        if (ok && cnt > 0) { guardline[f] = n; break }
      }
    }
    # alltb stays 1 only if no non-tb site exists in the function at all
    if (alltb[f] == 1) for (k = 1; k <= nsites; k++) if (site_fn[k] == f && !site_tb[k]) alltb[f] = 0
  }
  # pass D — call-site fixpoint for functions neither guarded nor all-tb
  for (f in fn_nins) never[f] = 0
  changed = 1; rounds = 0
  while (changed && rounds < 50) {
    changed = 0; rounds++
    for (f in fn_nins) {
      if (never[f] || guardline[f] > 0 || alltb[f]) continue
      pat = "(^|[^A-Za-z0-9_])" f "([^A-Za-z0-9_]|$)"
      ncall = 0; allcov = 1
      for (m = 1; m <= N; m++) {
        if (m >= fstart[f] && m <= fend[f]) continue
        if (L[m] ~ /^[[:space:]]*#/) continue
        if (fence_b > 0 && m >= fence_b && m <= fence_e) continue
        if (L[m] !~ pat) continue
        ncall++
        g = fn_of[m]
        if (g == "top") { if (m > exitguard) continue; allcov = 0; break }
        if (guardline[g] > 0 && m > guardline[g]) continue
        if (never[g]) continue
        allcov = 0; break
      }
      if (ncall > 0 && allcov) { never[f] = 1; changed = 1 }
    }
  }
  # pass E — verdicts
  for (k = 1; k <= nsites; k++) {
    n = site_n[k]; f = site_fn[k]
    if (f == "top") {
      if (n > exitguard || site_tb[k]) continue
      printf "UNCOVERED %d top-level site before the exit guard with no token: %s\n", n, site_desc[k]; nunc++
      continue
    }
    if (guardline[f] > 0 || alltb[f] || never[f]) continue
    if (site_tb[k]) continue
    printf "UNCOVERED %d in %s (no guard before it, not every site token-bearing, a call site can run for any command): %s\n", n, f, site_desc[k]; nunc++
  }
  if (nsites < 20) { print "UNCOVERED 0 vacuity floor: only " nsites " inspecting sites found (expected >= 20)"; nunc++ }
  if (ncls < 3) { print "UNCOVERED 0 vacuity floor: only " ncls " classifiers resolved (expected >= 3)"; nunc++ }
  printf "SUMMARY sites=%d classifiers=%d functions=%d uncovered=%d tokens=%s\n", nsites, ncls, nfun, nunc, TOKENS
  exit (nunc > 0 ? 1 : 0)
}
AWK

# predicate_tokens FILE — the tokens of `# BL-370-FASTPATH-PREDICATE`, one per
# line; nothing (rc 1) when the line is missing or a token is not a plain
# literal (a glob metacharacter inside one would not be substring semantics).
predicate_tokens() {
  local pred t n=0
  pred=$(sed -n 's/^[[:space:]]*\(.*\)) ;;[[:space:]]*# BL-370-FASTPATH-PREDICATE.*/\1/p' "$1")
  [ "$(printf '%s\n' "$pred" | wc -l | tr -d ' ')" = "1" ] && [ -n "$pred" ] || return 1
  printf '%s\n' "$pred" | tr '|' '\n' | while IFS= read -r t; do
    case "$t" in
      \**\*) t="${t#\*}"; t="${t%\*}" ;;
      *) return 1 ;;
    esac
    case "$t" in ''|*[\*\?\[]*) return 1 ;; esac
    printf '%s\n' "$t"
  done
}

# run_pin FILE — tokens from FILE's own predicate, then the analyser. Output
# in $PIN_OUT, rc in $PIN_RC.
run_pin() {
  local toks
  PIN_OUT=""; PIN_RC=0
  toks=$(predicate_tokens "$1") || { PIN_OUT="UNCOVERED 0 predicate line missing or malformed in $1"; PIN_RC=1; return; }
  PIN_OUT=$(awk -v TOKENS="$(printf '%s\n' "$toks" | tr '\n' '|' | sed 's/|$//')" -f "$TOPTMP/sync-pin.awk" "$1") || PIN_RC=$?
}

# ── Mirrors: scripts/ twice, the reference gate derived by stripping the fence ─
mkdir -p "$TOPTMP/ref" "$TOPTMP/new" "$TOPTMP/run"
cp -R "$REPO_ROOT/scripts" "$TOPTMP/ref/scripts"
cp -R "$REPO_ROOT/scripts" "$TOPTMP/new/scripts"
REF_GATE="$TOPTMP/ref/scripts/pre-commit-gate.sh"
NEW_GATE="$TOPTMP/new/scripts/pre-commit-gate.sh"
if [ -n "${BL370_REFERENCE_GATE:-}" ]; then
  cp "$BL370_REFERENCE_GATE" "$REF_GATE"
  echo "  [note] reference gate: $BL370_REFERENCE_GATE (BL370_REFERENCE_GATE override)"
else
  nb=$(grep -c '# BL-370-FASTPATH-BEGIN' "$GATE"); ne=$(grep -c '# BL-370-FASTPATH-END' "$GATE")
  case "$nb" in ''|*[!0-9]*) nb=0 ;; esac
  case "$ne" in ''|*[!0-9]*) ne=0 ;; esac
  if [ "$nb" -ne 1 ] || [ "$ne" -ne 1 ]; then
    fail_ "D0 reference" "fast-path fence markers found BEGIN=$nb END=$ne (need exactly one each) — nothing to strip"
    tally
  fi
  awk '/# BL-370-FASTPATH-BEGIN/{skip=1} skip!=1{print} /# BL-370-FASTPATH-END/{skip=0}' "$GATE" > "$REF_GATE"
  echo "  [note] reference gate: the current gate with the fast-path fence stripped ($(wc -l < "$GATE" | tr -d ' ') -> $(wc -l < "$REF_GATE" | tr -d ' ') lines)"
fi
chmod +x "$REF_GATE" "$NEW_GATE"
if ! bash -n "$REF_GATE" 2>"$TOPTMP/ref-syntax.err"; then
  fail_ "D0 reference" "derived reference gate does not parse: $(head -n 2 "$TOPTMP/ref-syntax.err" | tr '\n' ' ')"
  tally
fi
if predicate_tokens "$REF_GATE" >/dev/null 2>&1; then
  fail_ "D0 reference" "the stripped reference still carries the predicate line — the fence does not enclose it"
  tally
fi
if ! predicate_tokens "$GATE" >/dev/null 2>&1; then
  fail_ "D0 reference" "the gate has no well-formed predicate line (# BL-370-FASTPATH-PREDICATE with plain-literal *token* globs)"
  tally
fi
pass "D0: reference gate derived and parses; the fast path is only in the new gate"

# ── Scaffold templates ────────────────────────────────────────────────────────
# uat: phase 2, UAT in progress, a source file staged, a remote (the classifier
# suite's fixture — `git commit` and `gh pr create` are denied by
# --check-commit-ready). noremote: the same without origin (the no-remote
# arm). pending: uat plus a pending-approval sentinel (the BL-015 arm).
make_template() {   # variant
  local v="$1" d="$TOPTMP/tpl-$1"
  mkdir -p "$d"
  (
    cd "$d" || exit 1
    git init -q
    git config user.email "test@test.local"
    git config user.name "test"
    [ "$v" = noremote ] || git remote add origin https://example.com/fake.git
    mkdir -p .claude
    printf '%s\n' '{"frameworkVersion":"test","mode":"personal","host":"other"}' > .claude/manifest.json
    printf '%s\n' '{"current_phase":2,"track":"light","deployment":"personal","poc_mode":null,"phases":{}}' > .claude/phase-state.json
    cat > .claude/process-state.json <<'JSON'
{
  "phase2_init":{"verified":true,"steps_completed":["remote_repo_created","branch_protection_configured","ci_pipeline_configured","project_scaffolded","pre_commit_hooks_installed","data_model_applied","initialization_verified"]},
  "build_loop":{"feature":null,"step":0,"steps_completed":[]},
  "uat_session":{"session_id":"test","step":7,"steps_completed":["agents_dispatched","template_generated","orchestrator_notified","results_received","completeness_verified","bugs_consolidated","triage_complete"],"started_at":"2026-04-26T00:00:00Z"}
}
JSON
    if [ "$v" = pending ]; then
      printf '%s\n' '{"question":"Ship the change?","options":["A1: yes","A2: no"],"recommendation":"A1","offered_at":"2026-01-01T00:00:00Z"}' > .claude/pending-approval.json
    fi
    echo "stub" > src.py
    git add src.py
  ) || { fail_ "setup" "could not build scaffold template $v"; tally; }
}
make_template uat
make_template noremote
make_template pending

# payload SHAPE CMD CWD — the hook's stdin.
payload() {
  case "$1" in
    bash)    jq -nc --arg c "$2" --arg d "$3" '{session_id:"s",tool_name:"Bash",tool_input:{command:$c},cwd:$d}' ;;
    legacy)  jq -nc --arg c "$2" '{command:$c}' ;;
    nonbash) jq -nc --arg c "$2" --arg d "$3" '{session_id:"s",tool_name:"Edit",tool_input:{command:$c},cwd:$d}' ;;
    nocmd)   jq -nc --arg d "$3" '{session_id:"s",tool_name:"Read",tool_input:{file_path:"README.md"},cwd:$d}' ;;
    raw)     printf '%s' "$2" ;;
  esac
}

# snapshot DIR — every file outside .git/, with a checksum of its content after
# ISO timestamps are normalised (the TDD ledger row carries `date`).
snapshot() {
  ( cd "$1" && find . -path ./.git -prune -o -type f -print | LC_ALL=C sort | while IFS= read -r f; do
      printf '%s %s\n' "$f" "$(sed -E 's/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z/<TS>/g' "$f" | cksum)"
    done )
}

# normalise FILE SIDE SCAFFOLD — mirror and scaffold paths become placeholders.
normalise() {
  sed -e "s#$TOPTMP_P/$2#<MIRROR>#g" -e "s#$TOPTMP/$2#<MIRROR>#g" \
      -e "s#$3#<SCAFFOLD>#g" -e "s#$(cd "$3" && pwd -P)#<SCAFFOLD>#g" "$1"
}

verdict_ok() {   # expect out rc -> "" when ok, else the complaint
  local expect="$1" out="$2" rc="$3"
  case "$expect" in
    silent) [ "$rc" -eq 0 ] && [ ! -s "$out" ] || echo "expected a silent allow (rc 0, empty stdout), got rc=$rc stdout=$(head -c 160 "$out" | tr '\n' ' ')" ;;
    deny)   [ "$rc" -eq 0 ] && grep -q '"permissionDecision": "deny"' "$out" || echo "expected a deny, got rc=$rc stdout=$(head -c 160 "$out" | tr '\n' ' ')" ;;
    warn)   [ "$rc" -eq 0 ] && grep -q '"permissionDecision": "allow"' "$out" || echo "expected an allow-with-warning, got rc=$rc stdout=$(head -c 160 "$out" | tr '\n' ' ')" ;;
    same)   : ;;
  esac
}

NCASE=0
# diffcase LABEL SHAPE VARIANT EXPECT CMD [GATE-ARGS…]
diffcase() {
  local label="$1" shape="$2" variant="$3" expect="$4" cmd="$5"; shift 5
  local side gate sc p rc complaint
  NCASE=$((NCASE + 1))
  for side in ref new; do
    gate="$TOPTMP/$side/scripts/pre-commit-gate.sh"
    sc="$TOPTMP/run/$NCASE-$side"
    cp -R "$TOPTMP/tpl-$variant" "$sc"
    p=$(payload "$shape" "$cmd" "$sc")
    rc=0
    ( cd "$sc" && printf '%s' "$p" | SKIP_LINT=1 bash "$gate" "$@" > "$sc.out" 2> "$sc.err" ) || rc=$?
    printf '%s\n' "$rc" > "$sc.rc"
    normalise "$sc.out" "$side" "$sc" > "$sc.out.n"
    normalise "$sc.err" "$side" "$sc" > "$sc.err.n"
    snapshot "$sc" > "$sc.snap"
    complaint=$(verdict_ok "$expect" "$sc.out" "$rc")
    if [ -n "$complaint" ]; then
      fail_ "D$NCASE $label [$side]" "$complaint"
      return
    fi
  done
  local r="$TOPTMP/run/$NCASE-ref" w="$TOPTMP/run/$NCASE-new" stream
  for stream in rc out.n err.n snap; do
    if ! cmp -s "$r.$stream" "$w.$stream"; then
      fail_ "D$NCASE $label" "$stream differs between reference and new gate: $(diff "$r.$stream" "$w.$stream" | head -n 4 | tr '\n' ' ')"
      return
    fi
  done
  pass "D$NCASE $label: identical stdout/stderr/rc/tree, verdict=$expect rc=$(cat "$r.rc")"
}

echo "— D: differential corpus (reference gate vs new gate) —"
# no token at all: the fast path allows these before anything is sourced
diffcase "ls -la"                     bash uat silent 'ls -la'
diffcase "long npm test"              bash uat silent "npm test -- --coverage --coverageReporters=text-summary --testPathPattern='src/(components|hooks)/' --maxWorkers=4 --silent 2>&1 | tail -n 40"
diffcase "cat README.md"              bash uat silent 'cat README.md'
diffcase "cd x && make"               bash uat silent 'cd x && make'
diffcase "python3 -c"                 bash uat silent "python3 -c 'print(\"hello\")'"
diffcase "echo hello"                 bash uat silent 'echo hello'
diffcase "pwd"                        bash uat silent 'pwd'
diffcase "grep -rn src"               bash uat silent 'grep -rn foo src/'
diffcase "curl | jq"                  bash uat silent 'curl -s https://example.com/api | jq .'
diffcase "docker ps"                  bash uat silent 'docker ps -a'
diffcase "cargo test"                 bash uat silent 'cargo test --workspace'
diffcase "node -e"                    bash uat silent 'node -e "console.log(1)"'
diffcase "ls | wc -l"                 bash uat silent 'ls | wc -l'
diffcase "echo SOIF (no underscore)"  bash uat silent 'echo SOIF'
diffcase "heredoc without git"        bash uat silent $'cat <<\'EOF\'\nfeat: not a commit\nEOF'
# a token is present but no arm matches: both gates fall through and allow
diffcase "echo digit (git substring)" bash uat silent 'echo digit'
diffcase "ghost (gh substring)"       bash uat silent 'ghost --help'
diffcase "SOIF_OTHER=1"               bash uat silent 'echo SOIF_OTHER=1'
diffcase "cat process-checklist.md"   bash uat silent 'cat docs/process-checklist.md'
diffcase "git status"                 bash uat silent 'git status'
diffcase "git diff commit-named path" bash uat silent 'git diff scripts/pre-commit-gate.sh'
diffcase "gh pr list"                 bash uat silent 'gh pr list'
diffcase "git merge x (no arm)"       bash uat silent 'git merge feature'
diffcase "git revert (no arm)"        bash uat silent 'git revert HEAD'
diffcase "git cherry-pick (no arm)"   bash uat silent 'git cherry-pick abc123'
diffcase "gh pr merge --squash (no arm)" bash uat silent 'gh pr merge 12 --squash'
diffcase "git push (no force)"        bash uat silent 'git push origin main'
diffcase "rg quoted git commit"       bash uat silent 'rg "git commit" docs/'
diffcase "SOIF_FORCE_STEP read"       bash uat silent 'echo $SOIF_FORCE_STEP'
# every denying arm, through the fast path
diffcase "SOIF_FORCE_STEP= assignment" bash uat deny 'SOIF_FORCE_STEP=1 git commit -m x'
diffcase "SOIF_PHASE_GATES="          bash uat deny 'SOIF_PHASE_GATES=off bash scripts/check-phase-gate.sh'
diffcase "SOIF_STRICT_CHANGELOG="     bash uat deny 'SOIF_STRICT_CHANGELOG=0 make'
diffcase "SOIF_STRICT_SESSION="       bash uat deny 'export SOIF_STRICT_SESSION=0'
diffcase "process-checklist --reset"  bash uat deny 'bash scripts/process-checklist.sh --reset'
diffcase "git commit, no remote"      bash noremote deny 'git commit -m x'
diffcase "git commit --no-verify"     bash uat deny 'git commit --no-verify -m x'
diffcase "git commit, pending approval" bash pending deny 'git commit -m x'
diffcase "gh pr create, pending approval" bash pending deny 'gh pr create --title x --body y'
diffcase "git commit --amend (warn)"  bash uat warn 'git commit --amend -m x'
diffcase "git commit -m x (UAT)"      bash uat deny 'git commit -m x'
diffcase "cd d && git commit"         bash uat deny 'cd d && git commit -m x'
diffcase "feat: commit (TDD ledger)"  bash uat same 'git commit -m "feat: add thing"'
FEAT_N=$NCASE
diffcase "heredoc feat: commit"       bash uat same $'git commit -m "$(cat <<\'EOF\'\nfeat: heredoc subject\n\nbody line\nEOF\n)"'
HEREDOC_N=$NCASE
diffcase "merge chain then commit"    bash uat deny 'git merge --no-commit topic && git commit -m "feat: merged"'
diffcase "git push --force"           bash uat deny 'git push --force'
diffcase "git push -f origin main"    bash uat deny 'git push -f origin main'
diffcase "cd d && git push --force-with-lease" bash uat deny 'cd d && git push --force-with-lease'
diffcase "gh repo create --push"      bash uat deny 'gh repo create foo --push'
diffcase "gh pr create (UAT)"         bash uat deny 'gh pr create --fill'
# payload shapes
diffcase "legacy .command commit"     legacy uat deny 'git commit -m x'
diffcase "non-Bash tool_name, commit" nonbash uat deny 'git commit -m x'
diffcase "non-Bash tool_name, ls"     nonbash uat silent 'ls -la'
diffcase "no command field"           nocmd uat silent ''
diffcase "empty command"              bash uat silent ''
diffcase "malformed JSON stdin"       raw uat same 'not json'
diffcase "empty stdin"                raw uat silent ''
# argument-bearing calls take the body's own read
diffcase "--emit-blocked-gate + commit" bash uat deny 'git commit -m x' --emit-blocked-gate
diffcase "--help"                     bash uat same 'ls -la' --help
HELP_N=$NCASE

# the TDD WARN and ledger row really happened on both sides, for the inline
# and the heredoc subject (not merely identically absent)
for n in $FEAT_N $HEREDOC_N; do
  for side in ref new; do
    sc="$TOPTMP/run/$n-$side"
    if [ -s "$sc/.claude/tdd-warn-ledger.jsonl" ] && grep -q '\[WARN\] BL-072' "$sc.err"; then
      pass "D${n}b [$side]: BL-072 WARN on stderr and a ledger row written"
    else
      fail_ "D${n}b [$side]" "expected the BL-072 WARN on stderr and a row in .claude/tdd-warn-ledger.jsonl"
    fi
  done
done
if grep -q 'Usage: pre-commit-gate.sh' "$TOPTMP/run/$HELP_N-new.out"; then
  pass "D${HELP_N}b: --help still prints usage from the new gate (the \$# guard keeps it off the fast path)"
else
  fail_ "D${HELP_N}b --help" "new gate did not print usage: $(head -c 120 "$TOPTMP/run/$HELP_N-new.out")"
fi

# ── F: the fast path fires (spawn proof) ───────────────────────────────────────
echo "— F: the fast path fires —"
# write_shim TARGET FILE — the recording grep shim: one line per spawn to
# $BL370_SPAWNLOG, then exec TARGET. The guard is the last layer: were the
# resolver and the refusal ever bypassed and TARGET called grep, the second
# entry stops here with 97 instead of exec'ing this file again.
write_shim() {
  cat > "$2" <<EOF
#!/bin/sh
# BL-370-SHIM-REENTRY: a second entry means the exec target called grep, and the
# next exec would be this file again. Stop; never recurse.
if [ -n "\${BL370_SHIM_ACTIVE:-}" ]; then echo "bl370 grep shim: re-entered — the exec target called grep; refusing to recurse" >&2; exit 97; fi
# BL-370-SHIM-DEPTH: a counter beside the flag — grep reached again with the flag
# gone but the environment kept ends here at 5, not in hours.
d=\${BL370_SHIM_DEPTH:-0}
if [ "\$d" -ge 5 ]; then echo "bl370 grep shim: depth \$d — grep reached again through the exec target; refusing to recurse" >&2; exit 86; fi
export BL370_SHIM_ACTIVE=1
BL370_SHIM_DEPTH=\$((d + 1)); export BL370_SHIM_DEPTH
echo grep >> "\$BL370_SPAWNLOG"
exec "$1" "\$@"
EOF
  chmod +x "$2"
}
mkdir -p "$TOPTMP/shim"
write_shim "$REAL_GREP" "$TOPTMP/shim/grep"
spawns() {   # gate cmd -> number of grep spawns
  local log="$TOPTMP/spawn.$$.log" sc="$TOPTMP/run/F-$$"
  : > "$log"
  rm -rf "$sc"; cp -R "$TOPTMP/tpl-uat" "$sc"
  ( cd "$sc" && payload bash "$2" "$sc" | BL370_SPAWNLOG="$log" PATH="$TOPTMP/shim:$PATH" SKIP_LINT=1 bash "$1" >/dev/null 2>&1 )
  wc -l < "$log" | tr -d ' '
}
n_ref_ls=$(spawns "$REF_GATE" 'ls -la')
n_new_ls=$(spawns "$NEW_GATE" 'ls -la')
n_new_commit=$(spawns "$NEW_GATE" 'git commit -m x')
if [ "$n_ref_ls" -gt 0 ] 2>/dev/null; then
  pass "F1: control — the reference gate spawns grep for 'ls -la' ($n_ref_ls spawns)"
else
  fail_ "F1 control" "the reference gate spawned no grep for 'ls -la' ($n_ref_ls) — the shim is not observing"
fi
if [ "$n_new_ls" = "0" ]; then
  pass "F2: the new gate spawns NO grep for 'ls -la' — the fast path fired before any classifier"
else
  fail_ "F2 fast path" "the new gate spawned grep $n_new_ls times for 'ls -la' — the fast path did not fire"
fi
if [ "$n_new_commit" -gt 0 ] 2>/dev/null; then
  pass "F3: the new gate spawns grep for 'git commit -m x' ($n_new_commit) — a token falls through"
else
  fail_ "F3 fall-through" "the new gate spawned no grep for 'git commit -m x' ($n_new_commit)"
fi

# ── H: shim hardening — the 2026-11-11 runaway ───────────────────────────────
# F's shim execs $REAL_GREP. Resolved on the caller's PATH that can be a wrapper
# script or a stale shim, and a script that calls grep makes the shim exec a
# script that execs the shim, without bound: one `sh` spun 13 h until a kernel
# panic. Three layers, each proved here: the resolver ignores the caller's PATH
# (H1 a fresh shell, H1b this process's command hash), setup refuses a target
# that is not a binary (H2 the predicate, H3 end to end) and a leaked flag or
# depth counter (H8, H8b),
# and the shim refuses its own re-entry (H4, H5 the control, H6 a real two-level
# chain, depth-capped so a broken guard ends in milliseconds; H7 its own cap).
echo "— H: shim hardening —"
mkdir -p "$TOPTMP/poison"
printf '%s\n' '#!/bin/sh' 'echo poison-grep-ran >&2' 'exit 0' > "$TOPTMP/poison/grep"
chmod +x "$TOPTMP/poison/grep"
# H1 runs the resolver in a FRESH shell started under the poisoned PATH — the
# threat's own shape — because in this process bash's command hash would answer
# for a lookup whatever PATH says (measured: an in-process H1 let the mutant live).
h1c="$(PATH="$TOPTMP/poison:$PATH" bash -c 'command -v grep' 2>/dev/null)"
h1="$(PATH="$TOPTMP/poison:$PATH" bash -c "$(declare -f bl370_resolve_grep); bl370_resolve_grep" 2>/dev/null)"
if [ "$h1c" != "$TOPTMP/poison/grep" ]; then
  fail_ "H1 control" "a fresh shell under the poisoned PATH resolved grep to '$h1c', not the poison — the case cannot discriminate"
elif [ -n "$h1" ] && [ "$h1" = "$REAL_GREP" ] && [ "$h1" != "$TOPTMP/poison/grep" ]; then
  pass "H1: in a fresh shell whose PATH starts with a #!/bin/sh grep (control: $h1c) the resolver still returns $h1"
else
  fail_ "H1 resolver" "in a fresh shell under the poisoned PATH the resolver returned '$h1' (REAL_GREP=$REAL_GREP)"
fi
# H1b: the same threat from INSIDE this process — a poison grep hashed here (run
# once with the poison dir first in PATH) answers `command -v` whatever PATH says,
# in a $(…) subshell too (measured, bash 3.2: the re-review's probe). The resolver
# must start with `hash -r`. The PATH restore flushes the table on 3.2 (measured);
# the explicit `hash -r` after it does not rely on that.
h1b_old_path="$PATH"
PATH="$TOPTMP/poison:$PATH"
grep -c x /dev/null >/dev/null 2>&1
h1bh="$(hash -t grep 2>/dev/null)"
h1b="$(bl370_resolve_grep 2>/dev/null)"
PATH="$h1b_old_path"; hash -r
if [ "$h1bh" != "$TOPTMP/poison/grep" ]; then
  fail_ "H1b control" "the poison grep was not hashed in this process (hash -t: '$h1bh') — the case cannot discriminate"
elif [ -n "$h1b" ] && [ "$h1b" = "$REAL_GREP" ]; then
  pass "H1b: with the poison grep hashed in this process (hash -t: poison) the resolver still returns $h1b"
else
  fail_ "H1b resolver" "with the poison grep hashed in this process the resolver returned '$h1b' (REAL_GREP=$REAL_GREP)"
fi
: > "$TOPTMP/poison/plain"; chmod 644 "$TOPTMP/poison/plain"
h2=""
bl370_grep_is_binary "$TOPTMP/poison/grep" 2>/dev/null && h2="$h2 script-accepted"
bl370_grep_is_binary "$TOPTMP/poison" 2>/dev/null && h2="$h2 directory-accepted"
bl370_grep_is_binary "$TOPTMP/poison/plain" 2>/dev/null && h2="$h2 non-executable-accepted"
bl370_grep_is_binary "$TOPTMP/poison/missing" 2>/dev/null && h2="$h2 missing-accepted"
bl370_grep_is_binary "$REAL_GREP" 2>/dev/null || h2="$h2 real-binary-refused"
if [ -z "$h2" ]; then
  pass "H2: the predicate refuses a #!/bin/sh script, a directory, a non-executable and a missing path; accepts $REAL_GREP"
else
  fail_ "H2 predicate" "wrong verdicts:$h2"
fi
if [ -n "${BL370_SELFCASE:-}" ]; then
  skip_ "H3" "inner run of the suite (BL370_SELFCASE set) — not nesting again"
else
  h3rc=0
  BL370_SELFCASE=1 BL370_REAL_GREP="$TOPTMP/poison/grep" bash "$SCRIPT_DIR/${0##*/}" > "$TOPTMP/h3.out" 2>&1 </dev/null || h3rc=$?
  if [ "$h3rc" -ne 0 ] && grep -q -F -- '[FAIL] setup' "$TOPTMP/h3.out" && grep -q -F -- "$TOPTMP/poison/grep" "$TOPTMP/h3.out" \
     && grep -q -F -- 'refusing to run' "$TOPTMP/h3.out" && ! grep -q -F -- 'poison-grep-ran' "$TOPTMP/h3.out" \
     && ! grep -q -F -- '— F: the fast path fires —' "$TOPTMP/h3.out"; then
    pass "H3: pointed at a #!/bin/sh grep (BL370_REAL_GREP) the suite refuses at setup (rc $h3rc), names the path, never reaches F"
  else
    fail_ "H3 refusal" "rc=$h3rc; expected '[FAIL] setup' naming $TOPTMP/poison/grep and 'refusing to run', no F section; got: $(head -n 3 "$TOPTMP/h3.out" | tr '\n' ' ' | cut -c1-200)"
  fi
fi
printf 'x\n' > "$TOPTMP/h4.in"
h4log="$TOPTMP/h4.log"; : > "$h4log"
h4rc=0; BL370_SHIM_ACTIVE=1 BL370_SPAWNLOG="$h4log" "$TOPTMP/shim/grep" -c '^' "$TOPTMP/h4.in" > "$TOPTMP/h4.out" 2> "$TOPTMP/h4.err" || h4rc=$?
if [ "$h4rc" -eq 97 ] && [ ! -s "$h4log" ] && [ ! -s "$TOPTMP/h4.out" ] \
   && [ "$(wc -l < "$TOPTMP/h4.err" | tr -d ' ')" = "1" ] && grep -q -F -- 'refusing to recurse' "$TOPTMP/h4.err"; then
  pass "H4: re-entered (BL370_SHIM_ACTIVE set) the shim exits 97 with one stderr line, no exec, no spawn-log line"
else
  fail_ "H4 re-entry" "rc=$h4rc (want 97); spawn-log bytes=$(wc -c < "$h4log" | tr -d ' ') stdout bytes=$(wc -c < "$TOPTMP/h4.out" | tr -d ' ') stderr: $(head -c 160 "$TOPTMP/h4.err" | tr '\n' ' ')"
fi
h5rc=0; BL370_SPAWNLOG="$h4log" "$TOPTMP/shim/grep" -c '^' "$TOPTMP/h4.in" > "$TOPTMP/h5.out" 2>&1 || h5rc=$?
if [ "$h5rc" -eq 0 ] && [ "$(cat "$TOPTMP/h5.out")" = "1" ] && [ "$(wc -l < "$h4log" | tr -d ' ')" = "1" ]; then
  pass "H5: control — entered clean, the shim logs one spawn and execs $REAL_GREP (rc 0, count 1)"
else
  fail_ "H5 control" "rc=$h5rc stdout='$(head -c 80 "$TOPTMP/h5.out" | tr '\n' ' ')' spawn-log lines=$(wc -l < "$h4log" | tr -d ' ')"
fi
# H6: a real chain — a shim whose exec target is a wrapper that calls the shim
# again (what a wrapper-grep on PATH does). The second entry must see the
# exported guard and stop at 97. The wrapper caps the depth at 5 (exit 86) so a
# guard that is missing, or set without `export`, ends in milliseconds, not hours.
printf '%s\n' '#!/bin/sh' 'd=${BL370_H6_DEPTH:-0}' \
  'if [ "$d" -ge 5 ]; then echo "h6: depth cap reached — the shim recursed" >&2; exit 86; fi' \
  'BL370_H6_DEPTH=$((d + 1)); export BL370_H6_DEPTH' \
  "exec \"$TOPTMP/h6shim\" \"\$@\"" > "$TOPTMP/poison/recurse"
chmod +x "$TOPTMP/poison/recurse"
h6log="$TOPTMP/h6.log"; : > "$h6log"
h6rc=0
if write_shim "$TOPTMP/poison/recurse" "$TOPTMP/h6shim" 2>/dev/null; then
  BL370_SPAWNLOG="$h6log" "$TOPTMP/h6shim" -c '^' "$TOPTMP/h4.in" > "$TOPTMP/h6.out" 2> "$TOPTMP/h6.err" || h6rc=$?
else
  h6rc=127; : > "$TOPTMP/h6.out"; echo "write_shim is not defined" > "$TOPTMP/h6.err"
fi
if [ "$h6rc" -eq 97 ] && [ "$(wc -l < "$h6log" | tr -d ' ')" = "1" ] && grep -q -F -- 'refusing to recurse' "$TOPTMP/h6.err" && ! grep -q -F -- 'depth cap' "$TOPTMP/h6.err"; then
  pass "H6: shim -> wrapper -> shim stops at the second entry (rc 97, one spawn logged, no depth cap)"
else
  fail_ "H6 chain" "rc=$h6rc (want 97; 86 = depth cap, the shim recursed); spawn-log lines=$(wc -l < "$h6log" | tr -d ' '); stderr: $(head -c 200 "$TOPTMP/h6.err" | tr '\n' ' ')"
fi

# H7: the depth cap inside the real shim — entered with BL370_SHIM_DEPTH=6 (and
# no BL370_SHIM_ACTIVE) it exits 86 without exec'ing. The cap is the counter's own
# proof; against a target that scrubs its environment it adds nothing (the flag and
# the counter travel together) — recorded on `## BL-370:` as a residual.
h7log="$TOPTMP/h7.log"; : > "$h7log"
h7rc=0; BL370_SHIM_DEPTH=6 BL370_SPAWNLOG="$h7log" "$TOPTMP/shim/grep" -c '^' "$TOPTMP/h4.in" > "$TOPTMP/h7.out" 2> "$TOPTMP/h7.err" || h7rc=$?
if [ "$h7rc" -eq 86 ] && [ ! -s "$h7log" ] && [ ! -s "$TOPTMP/h7.out" ] && grep -q -F -- 'depth' "$TOPTMP/h7.err"; then
  pass "H7: entered at depth 6 the shim exits 86 with no exec and no spawn-log line"
else
  fail_ "H7 depth cap" "rc=$h7rc (want 86); spawn-log bytes=$(wc -c < "$h7log" | tr -d ' ') stdout bytes=$(wc -c < "$TOPTMP/h7.out" | tr -d ' ') stderr: $(head -c 160 "$TOPTMP/h7.err" | tr '\n' ' ')"
fi
# H8: a BL370_SHIM_ACTIVE leaked from the caller's environment would make every
# shim entry exit 97 and H5/H6 tell the wrong story (a re-entry that never
# happened); setup refuses it instead. Nested like H3.
if [ -n "${BL370_SELFCASE:-}" ]; then
  skip_ "H8" "inner run of the suite (BL370_SELFCASE set) — not nesting again"
else
  h8rc=0
  BL370_SELFCASE=1 BL370_SHIM_ACTIVE=1 bash "$SCRIPT_DIR/${0##*/}" > "$TOPTMP/h8.out" 2>&1 </dev/null || h8rc=$?
  if [ "$h8rc" -ne 0 ] && grep -q -F -- '[FAIL] setup' "$TOPTMP/h8.out" && grep -q -F -- 'is set in the caller' "$TOPTMP/h8.out" \
     && grep -q -F -- 'Results: 0 passed, 1 failed, 0 skipped' "$TOPTMP/h8.out"; then
    pass "H8: with BL370_SHIM_ACTIVE leaked into its environment the suite refuses at setup (rc $h8rc): 0 passed, 1 failed"
  else
    fail_ "H8 leaked flag" "rc=$h8rc; expected '[FAIL] setup … is set in the caller …' and 'Results: 0 passed, 1 failed, 0 skipped'; got: $(grep -E '^[[:space:]]*\[FAIL\]|^Results:' "$TOPTMP/h8.out" | head -n 3 | tr '\n' ' ' | cut -c1-220)"
  fi
fi
# H8b: the same for BL370_SHIM_DEPTH, the counter the shim also reads — leaked at
# 6 it would make every shim entry exit 86 and H5/H6 blame a recursion that never
# ran (the follow-up review's probe). Nested like H8.
if [ -n "${BL370_SELFCASE:-}" ]; then
  skip_ "H8b" "inner run of the suite (BL370_SELFCASE set) — not nesting again"
else
  h8brc=0
  BL370_SELFCASE=1 BL370_SHIM_DEPTH=6 bash "$SCRIPT_DIR/${0##*/}" > "$TOPTMP/h8b.out" 2>&1 </dev/null || h8brc=$?
  if [ "$h8brc" -ne 0 ] && grep -q -F -- '[FAIL] setup' "$TOPTMP/h8b.out" && grep -q -F -- 'is set in the caller' "$TOPTMP/h8b.out" \
     && grep -q -F -- 'Results: 0 passed, 1 failed, 0 skipped' "$TOPTMP/h8b.out"; then
    pass "H8b: with BL370_SHIM_DEPTH=6 leaked into its environment the suite refuses at setup (rc $h8brc): 0 passed, 1 failed"
  else
    fail_ "H8b leaked depth" "rc=$h8brc; expected '[FAIL] setup … is set in the caller …' and 'Results: 0 passed, 1 failed, 0 skipped'; got: $(grep -E '^[[:space:]]*\[FAIL\]|^Results:' "$TOPTMP/h8b.out" | head -n 3 | tr '\n' ' ' | cut -c1-220)"
  fi
fi

# ── S: the sync pin on the real gate, then on mutated copies ───────────────────
echo "— S: sync pin —"
run_pin "$GATE"
if [ "$PIN_RC" -eq 0 ]; then
  pass "S0: every command-inspecting site is covered — $(printf '%s\n' "$PIN_OUT" | grep '^SUMMARY')"
else
  fail_ "S0 sync pin" "$(printf '%s\n' "$PIN_OUT" | grep -E '^(UNCOVERED|SUMMARY)' | head -n 5 | tr '\n' ' ')"
fi
if [ "${BL370_PIN_VERBOSE:-0}" = "1" ]; then printf '%s\n' "$PIN_OUT" | sed 's/^/    /'; fi

# mutant_copy NAME — a copy of the real gate at $MUT; edits are applied by the
# caller and each must be asserted to have landed.
mutant_copy() { MUT="$TOPTMP/mut-$1.sh"; cp "$GATE" "$MUT"; }
# insert_after_anchor FILE ANCHOR TEXT — insert TEXT after the unique line
# holding ANCHOR; rc 1 unless exactly one anchor exists.
insert_after_anchor() {
  local n; n=$(grep -c -F -- "$2" "$1"); case "$n" in ''|*[!0-9]*) n=0 ;; esac
  [ "$n" -eq 1 ] || return 1
  # the text goes through a file: BSD awk refuses a newline inside a -v value
  printf '%s\n' "$3" > "$1.ins"
  awk -v a="$2" -v tf="$1.ins" '{print} index($0, a) > 0 { while ((getline l < tf) > 0) print l; close(tf) }' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}
ANCHOR='# --- BL-015: pending-approval sentinel reader ---'
expect_uncovered() {   # label file needle
  run_pin "$2"
  if [ "$PIN_RC" -ne 0 ] && printf '%s\n' "$PIN_OUT" | grep '^UNCOVERED' | grep -q -F -- "$3"; then
    pass "$1: pin red, names it — $(printf '%s\n' "$PIN_OUT" | grep '^UNCOVERED' | head -n 1 | cut -c1-110)"
  else
    fail_ "$1" "pin rc=$PIN_RC; expected an UNCOVERED line holding '$3'; got: $(printf '%s\n' "$PIN_OUT" | grep -E '^(UNCOVERED|SUMMARY)' | head -n 3 | tr '\n' ' ')"
  fi
}

mutant_copy m1
if insert_after_anchor "$MUT" "$ANCHOR" 'if echo "$COMMAND" | grep -qE '"'"'docker push'"'"'; then exit 0; fi'; then
  expect_uncovered "S-m1 top-level 'docker push' arm" "$MUT" "docker push"
else fail_ "S-m1" "anchor not unique"; fi

mutant_copy m2
if insert_after_anchor "$MUT" "$ANCHOR" 'if echo "$COMMAND" | grep -qE '"'"'git push|docker push'"'"'; then exit 0; fi'; then
  expect_uncovered "S-m2 'git push|docker push' alternation" "$MUT" "git push|docker push"
else fail_ "S-m2" "anchor not unique"; fi

mutant_copy m3
if insert_after_anchor "$MUT" "$ANCHOR" '_bl370_m3_check() {
  echo "$COMMAND" | grep -qE '"'"'docker push'"'"' && exit 0; return 0
}
_bl370_m3_check'; then
  expect_uncovered "S-m3 unguarded function called at top level" "$MUT" "in _bl370_m3_check"
else fail_ "S-m3" "anchor not unique"; fi

mutant_copy m4
before=$(grep -c -F '*gh*|' "$MUT"); case "$before" in ''|*[!0-9]*) before=0 ;; esac
sed 's/\*gh\*|//' "$MUT" > "$MUT.tmp" && mv "$MUT.tmp" "$MUT"
after=$(grep -c -F '*gh*|' "$MUT"); case "$after" in ''|*[!0-9]*) after=0 ;; esac
if [ "$before" -eq 1 ] && [ "$after" -eq 0 ]; then
  expect_uncovered "S-m4 token 'gh' deleted from the predicate" "$MUT" "_is_gh_pr_create"
else fail_ "S-m4" "token edit did not land (before=$before after=$after)"; fi

mutant_copy m5
if insert_after_anchor "$MUT" "$ANCHOR" 'if ! echo "$COMMAND" | grep -qE '"'"'git'"'"'; then :; fi'; then
  expect_uncovered "S-m5 negated grep" "$MUT" "NEGATED"
else fail_ "S-m5" "anchor not unique"; fi

mutant_copy m6
if insert_after_anchor "$MUT" "$ANCHOR" '[[ "$COMMAND" == *docker* ]] && exit 0'; then
  expect_uncovered "S-m6 unknown shape ([[ == ]])" "$MUT" "unclassifiable"
else fail_ "S-m6" "anchor not unique"; fi

mutant_copy m7
before=$(grep -c -F 'if [ "$IS_COMMIT" = false ] && [ "$IS_PR" = false ]; then' "$MUT"); case "$before" in ''|*[!0-9]*) before=0 ;; esac
sed 's/^if \[ "\$IS_COMMIT" = false \] && \[ "\$IS_PR" = false \]; then$/if false; then/' "$MUT" > "$MUT.tmp" && mv "$MUT.tmp" "$MUT"
after=$(grep -c -F 'if false; then' "$MUT"); case "$after" in ''|*[!0-9]*) after=0 ;; esac
if [ "$before" -eq 1 ] && [ "$after" -ge 1 ]; then
  expect_uncovered "S-m7 exit guard removed" "$MUT" "exit guard"
else fail_ "S-m7" "exit-guard edit did not land (before=$before after=$after)"; fi

mutant_copy m8
before=$(grep -c -F "git[[:space:]]+commit\\b'" "$MUT"); case "$before" in ''|*[!0-9]*) before=0 ;; esac
sed "s/git\[\[:space:\]\]+commit\\\\b'/[[:space:]]+commit\\\\b'/" "$MUT" > "$MUT.tmp" && mv "$MUT.tmp" "$MUT"
after=$(grep -c -F "git[[:space:]]+commit\\b'" "$MUT"); case "$after" in ''|*[!0-9]*) after=0 ;; esac
if [ "$before" -eq 1 ] && [ "$after" -eq 0 ]; then
  expect_uncovered "S-m8 _is_git_commit regex lost its token" "$MUT" "_is_git_commit"
else fail_ "S-m8" "classifier edit did not land (before=$before after=$after)"; fi

# S-m11 (the re-review's numbering): a classifier fed a MODIFIED copy of the
# command — a different string, so the classifier's regex says nothing about
# $COMMAND itself. Credited as covered before `# BL-370-PIN-MODIFIED-COPY`.
mutant_copy m11
if insert_after_anchor "$MUT" "$ANCHOR" 'if _is_git_commit "${COMMAND//docker/git}"; then exit 0; fi'; then
  expect_uncovered "S-m11 classifier fed a modified copy (\${COMMAND//docker/git})" "$MUT" "modified copy"
else fail_ "S-m11" "anchor not unique"; fi

tally
