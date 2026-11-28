#!/usr/bin/env bash
# tests/test-bl107-tdd-all-languages.sh — BL-107: every language gets a TDD
# gate, and idiomatic inline Rust tests count as tests.
#
# WHY THIS EXISTS (BL-107, High)
#   init.sh installed the BL-072/BL-010 commit-msg gate ONLY for languages
#   whose soif_lang_test_pattern was non-empty — Rust (inline #[cfg(test)]
#   tests, empty by design) and the `*)` catch-all (`other`) received NO
#   commit-msg hook at all, including on organizational/sponsored tiers where
#   the docs advertise the TDD block as non-bypassable. The sync path and the
#   Currency manifest replicated the skip (absent-intentional /
#   absent-unavailable).
#
#   The fix installs the gate for EVERY language. That is only CORRECT with a
#   content probe (# BL-107-RUST-INLINE-TESTS in _tdd_triggers): a staged .rs
#   diff that ADDS `#[test]` / `#[cfg(test)]` is test evidence — without the
#   probe, an idiomatically-TDD'd inline-test Rust commit would be FALSELY
#   BLOCKED the moment the hook exists. `other` languages rely on the
#   classifier's generic conventions (tests/ trees + cross-language filename
#   table), which is the conservative any-test-file heuristic BL-107 asks for.
#
# CASES
#   T-rust-inline-test-not-blocked   sponsored-POC (hard-block tier), staged
#                                    lib.rs adding impl AND #[cfg(test)] mod →
#                                    --tdd-only must ALLOW (the probe sees the
#                                    inline test). THE false-block RED.
#   T-rust-impl-only-blocked         staged lib.rs adding impl only → HARD
#                                    BLOCK (regression pin: the gate fires for
#                                    rust like any language).
#   T-other-impl-only-blocked        unknown-extension impl file only → HARD
#                                    BLOCK (the `other` axis is gated).
#   T-other-generic-test-allows      unknown-extension impl + tests/-tree file
#                                    → ALLOW (generic conventions serve as the
#                                    conservative heuristic).
#   T-currency-hook-state-present    soif_currency_hook_state commit-msg ×
#                                    {rust, other} → "present" (the manifest
#                                    predicate mirrors the universal install).
#
#   BL-377 (the classifier had no Swift pattern; dogfood run 4's test-first
#   iOS commit was hard-blocked on the organizational tier):
#   T-bl377-swift-basenames          *Tests.swift / *Test.swift / *Spec.swift
#                                    are tests; Sources/Foo.swift, Contests.swift
#                                    and TestsHelper.swift are not.
#   T-bl377-tests-tree               any path component ending in `Tests`
#                                    (Xcode AppTests/ and AppUITests/, SwiftPM
#                                    Tests/<Target>Tests/, .NET Foo.Tests/) is a
#                                    test tree; Contests/ and AppTestsSupport/
#                                    are not (case-sensitive, component-anchored).
#   T-bl377-kmp-source-sets          commonTest/ androidUnitTest/
#                                    androidInstrumentedTest/ iosTest/ are test
#                                    trees whatever the basename; *Main/ is not.
#   T-bl377-other-languages-unchanged the four lower-case trees and every
#                                    pre-BL-377 basename convention classify as
#                                    before (no other suite asserts them).
#   T-bl377-swift-test-first-allows  THE Done-when fixture: Sources/Foo.swift +
#                                    AppTests/FooTests.swift staged under the
#                                    non-bypassable tier → ALLOW, no attestation.
#   T-bl377-swift-impl-only-blocked  same files on disk, only the impl staged →
#                                    HARD BLOCK (the check still bites).
#   T-bl377-scout-parity             _scout_is_test_file (Scout's M5 copy) and
#                                    _bl072_is_test_file agree on every fixture
#                                    path — every arm of the predicate is fed.
#   T-bl377-scout-copy-verbatim      the two function bodies are identical
#                                    modulo whitespace, so the copy cannot
#                                    drift by an arm the fixture does not name.
#   T-bl377-mutation-<MARKER>        one per new arm: excise the line carrying
#                                    the marker from a COPY → its killer path is
#                                    classified implementation (RED); the real
#                                    classifier calls it a test (GREEN).
#   T-bl377-mutation-gate-false-block both Swift arms excised from the copy a
#                                    scratch project's gate sources → the
#                                    Done-when fixture is BLOCKED again (the
#                                    dogfood false block, reproduced).
#   T-bl377-mutation-scout-drift     the Swift basename arm excised from SCOUT's
#                                    copy only → parity and verbatim both detect
#                                    it (the drift guards bite).
#
#   The INSTALL half of BL-107 (real scaffolds get the hook file) is proven by
#   the init.sh-driven fidelity test (test-scaffold-tdd-block-real.sh rust/
#   other cases) — aggregator lane; this suite is the fast hermetic half.
#
# REGISTRATION: no init.sh, not an aggregator → BOTH lists.
# Hermetic: mktemp fixtures, local git identity, no network. bash-3.2 safe.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

unset GITHUB_BASE_REF 2>/dev/null || true

PASSED=0
FAILED=0
pass()  { echo "  [PASS] $1"; PASSED=$((PASSED + 1)); }
fail_() { echo "  [FAIL] $1 — $2"; FAILED=$((FAILED + 1)); }

TOPTMP="$(mktemp -d)"
trap 'rm -rf "$TOPTMP"' EXIT

# Sponsored-POC scratch project: the NON-bypassable tier, so a firing TDD gate
# HARD-BLOCKS (exit 1) rather than warns. current_phase=1 keeps the BL-006
# message check short-circuited (< 2) so the TDD arm alone decides.
mk_proj() {
  local d="$1"
  rm -rf "$d"
  mkdir -p "$d/.claude" "$d/scripts/lib"
  ( cd "$d" \
      && git init -q \
      && git config user.email "bl107@test.invalid" \
      && git config user.name  "BL-107 Test" \
      && echo "# scratch" > README.md \
      && git add README.md \
      && git commit -q -m "chore: init" ) || return 1
  cat > "$d/.claude/manifest.json" <<'EOF'
{"frameworkVersion":"test","host":"other","mode":"personal","deployment":"organizational","enforcement_level":"strict"}
EOF
  cat > "$d/.claude/phase-state.json" <<'EOF'
{"current_phase":1,"track":"full","deployment":"organizational","poc_mode":"sponsored_poc","phases":{}}
EOF
  cat > "$d/.claude/process-state.json" <<'EOF'
{"phase2_init":{"steps_completed":[],"verified":false},"build_loop":{"feature":null,"step":0,"steps_completed":[]},"uat_session":{},"phase3_validation":{},"phase4_release":{}}
EOF
  cp "$REPO_ROOT/scripts/pre-commit-gate.sh"   "$d/scripts/"
  cp "$REPO_ROOT/scripts/process-checklist.sh" "$d/scripts/"
  cp "$REPO_ROOT/scripts/lib/helpers.sh" \
     "$REPO_ROOT/scripts/lib/helpers-core.sh" \
     "$REPO_ROOT/scripts/lib/helpers-full.sh" \
     "$REPO_ROOT/scripts/lib/tdd-classify.sh" "$d/scripts/lib/"
  chmod +x "$d/scripts/pre-commit-gate.sh" "$d/scripts/process-checklist.sh"
}

# run_tdd <proj> <subject> — stage is caller's job; runs the commit-msg surface.
run_tdd() {
  local d="$1" subject="$2"
  printf '%s\n' "$subject" > "$d/.git/COMMIT_EDITMSG"
  ( cd "$d" && bash scripts/pre-commit-gate.sh --terminal-mode --tdd-only 2>&1 )
}

# ── T-rust-inline-test-not-blocked ───────────────────────────────────────────
echo "=== T-rust-inline-test-not-blocked ==="
P="$TOPTMP/rust-tdd"
if ! mk_proj "$P"; then
  fail_ "T-rust-inline-test-not-blocked" "fixture setup failed"
else
  mkdir -p "$P/src"
  cat > "$P/src/lib.rs" <<'RS'
pub fn add(a: i32, b: i32) -> i32 {
    a + b
}

#[cfg(test)]
mod tests {
    use super::add;

    #[test]
    fn adds() {
        assert_eq!(add(2, 2), 4);
    }
}
RS
  ( cd "$P" && git add src/lib.rs )
  out=$(run_tdd "$P" "feat: add with inline tests"); rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "T-rust-inline-test-not-blocked"
  else
    fail_ "T-rust-inline-test-not-blocked" "an idiomatically-TDD'd Rust commit (impl + inline #[cfg(test)] in the SAME staged diff) was BLOCKED (rc=$rc) — the gate cannot see inline tests, so installing it for rust would false-block: $(printf '%s' "$out" | grep -E 'FAIL|BLOCK' | head -1)"
  fi
fi

# ── T-rust-attr-family-not-blocked ───────────────────────────────────────────
# Verifier finding 1: the probe must also recognize the non-std test-attribute
# family — #[tokio::test] foremost (async Rust's default), plus rstest/
# wasm_bindgen_test/quickcheck/proptest and cfg(all(test,…))/cfg(any(test,…)).
# A miss here FALSE-BLOCKS an idiomatic commit on the non-bypassable tier.
echo "=== T-rust-attr-family-not-blocked ==="
P="$TOPTMP/rust-attr"
if ! mk_proj "$P"; then
  fail_ "T-rust-attr-family-not-blocked" "fixture setup failed"
else
  mkdir -p "$P/src"
  cat > "$P/src/lib.rs" <<'RS'
pub async fn fetch(x: u32) -> u32 {
    x + 1
}

#[cfg(all(test, feature = "net"))]
mod tests {
    #[tokio::test]
    async fn fetches() {
        assert_eq!(super::fetch(1).await, 2);
    }
}
RS
  ( cd "$P" && git add src/lib.rs )
  out=$(run_tdd "$P" "feat: async fetch with tokio test"); rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "T-rust-attr-family-not-blocked"
  else
    fail_ "T-rust-attr-family-not-blocked" "a #[tokio::test]/cfg(all(test,…)) commit was BLOCKED (rc=$rc) — the probe regex misses the non-std attribute family: $(printf '%s' "$out" | grep -E 'FAIL|BLOCK' | head -1)"
  fi
fi

# ── T-rust-ext-diff-immune ───────────────────────────────────────────────────
# Verifier finding 2: `git config diff.external …` (difftastic-style setups)
# replaces porcelain diff output and blinds a probe that forgets --no-ext-diff
# — EVERY inline-test rust commit then false-fires. The probe must read git's
# own patch, not the operator's viewer.
echo "=== T-rust-ext-diff-immune ==="
P="$TOPTMP/rust-extdiff"
if ! mk_proj "$P"; then
  fail_ "T-rust-ext-diff-immune" "fixture setup failed"
else
  mkdir -p "$P/src"
  cat > "$P/src/lib.rs" <<'RS'
pub fn add(a: i32, b: i32) -> i32 {
    a + b
}

#[cfg(test)]
mod tests {
    #[test]
    fn adds() {
        assert_eq!(super::add(2, 2), 4);
    }
}
RS
  ( cd "$P" && git config diff.external /usr/bin/true && git add src/lib.rs )
  out=$(run_tdd "$P" "feat: add with inline tests under ext-diff"); rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "T-rust-ext-diff-immune"
  else
    fail_ "T-rust-ext-diff-immune" "with diff.external configured, an inline-test commit was BLOCKED (rc=$rc) — the probe is reading the external diff driver's output instead of git's patch (--no-ext-diff missing)"
  fi
fi

# ── T-rust-impl-only-blocked ─────────────────────────────────────────────────
echo "=== T-rust-impl-only-blocked ==="
P="$TOPTMP/rust-impl"
if ! mk_proj "$P"; then
  fail_ "T-rust-impl-only-blocked" "fixture setup failed"
else
  mkdir -p "$P/src"
  printf 'pub fn add(a: i32, b: i32) -> i32 { a + b }\n' > "$P/src/lib.rs"
  ( cd "$P" && git add src/lib.rs )
  out=$(run_tdd "$P" "feat: add impl only"); rc=$?
  if [ "$rc" -ne 0 ]; then
    pass "T-rust-impl-only-blocked"
  else
    fail_ "T-rust-impl-only-blocked" "a test-less rust feat: commit PASSED the non-bypassable tier — the TDD gate does not fire for rust"
  fi
fi

# ── T-other-impl-only-blocked ────────────────────────────────────────────────
echo "=== T-other-impl-only-blocked ==="
P="$TOPTMP/other-impl"
if ! mk_proj "$P"; then
  fail_ "T-other-impl-only-blocked" "fixture setup failed"
else
  mkdir -p "$P/src"
  printf 'fn main = print "hi"\n' > "$P/src/main.xyz"
  ( cd "$P" && git add src/main.xyz )
  out=$(run_tdd "$P" "feat: other-language impl only"); rc=$?
  if [ "$rc" -ne 0 ]; then
    pass "T-other-impl-only-blocked"
  else
    fail_ "T-other-impl-only-blocked" "a test-less other-language feat: commit PASSED the non-bypassable tier"
  fi
fi

# ── T-other-generic-test-allows ──────────────────────────────────────────────
echo "=== T-other-generic-test-allows ==="
P="$TOPTMP/other-test"
if ! mk_proj "$P"; then
  fail_ "T-other-generic-test-allows" "fixture setup failed"
else
  mkdir -p "$P/src" "$P/tests"
  printf 'fn main = print "hi"\n' > "$P/src/main.xyz"
  printf 'assert main == "hi"\n' > "$P/tests/main.xyz"
  ( cd "$P" && git add src/main.xyz tests/main.xyz )
  out=$(run_tdd "$P" "feat: other-language with test"); rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "T-other-generic-test-allows"
  else
    fail_ "T-other-generic-test-allows" "an other-language commit WITH a tests/-tree file was blocked (rc=$rc) — the generic conventions are not serving as the heuristic: $(printf '%s' "$out" | grep -E 'FAIL|BLOCK' | head -1)"
  fi
fi

# ═════════════════════════════════════════════════════════════════════════════
# BL-377 — Swift / Xcode / SwiftPM and Kotlin Multiplatform test shapes.
#
# The classifier recognised a test by four lower-case trees or a per-language
# basename, and had no Swift arm at all. Xcode puts tests in `<Target>Tests/`
# and `<Target>UITests/`, SwiftPM in `Tests/<Target>Tests/`, and KMP in
# per-target source sets — so a genuinely test-first Swift commit was
# hard-blocked on the non-bypassable tier. Scout carries a verbatim copy of the
# predicate (M5: Scout sources no core lib), so the copy is pinned here too.
# ═════════════════════════════════════════════════════════════════════════════
CLASSIFIER="$REPO_ROOT/scripts/lib/tdd-classify.sh"
SCOUT_TB="$REPO_ROOT/scripts/lib/scout/scout-testsbaseline.sh"
# shellcheck source=/dev/null
. "$CLASSIFIER"
# shellcheck source=/dev/null
. "$SCOUT_TB"

# check_shapes <case> <predicate>  — reads "want path" lines on stdin, where
# want is `test` or `impl`; one [PASS]/[FAIL] naming every misclassified path.
check_shapes() {
  local name="$1" pred="$2" want="" p="" got="" bad="" n=0
  while read -r want p; do
    [ -n "$p" ] || continue
    n=$((n + 1))
    if "$pred" "$p"; then got=test; else got=impl; fi
    [ "$got" = "$want" ] || bad="$bad $p(want=$want,got=$got)"
  done
  if [ "$n" -eq 0 ]; then
    fail_ "$name" "no fixture paths were read — the case is vacuous"
  elif [ -z "$bad" ]; then
    pass "$name ($n paths)"
  else
    fail_ "$name" "misclassified:$bad"
  fi
}

# mutate_drop <src> <dst> <marker> — <dst> is <src> with every line carrying
# <marker> excised. Returns 1 unless the marker is on EXACTLY one line of
# <src>, is absent from <dst>, <dst> is one line shorter, and still parses.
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

# body_of <function> <file> — the function's body lines, whitespace-normalised
# (leading/trailing blanks dropped, runs of blanks squeezed), for the verbatim
# comparison of the classifier and Scout's copy.
body_of() {
  sed -n "/^$1() {\$/,/^}\$/p" "$2" | sed '1d;$d' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | tr -s '[:blank:]' ' '
}

# The fixture: every arm of the predicate is exercised, not only the BL-377
# additions, so the parity case compares the WHOLE predicate.
BL377_SWIFT_BASENAMES='
test Sources/FooTests.swift
test FooTest.swift
test Sources/Foo/FooSpec.swift
test Tests.swift
impl Sources/Foo.swift
impl App/ContentView.swift
impl Sources/TestsHelper.swift
impl Sources/Contests.swift
impl Sources/testing.swift
'
BL377_TESTS_TREE='
test AppTests/Foo.swift
test AppUITests/Foo.swift
test Tests/FooTests/Foo.swift
test Tests/Foo.swift
test ios/App/AppTests/Helpers/Mock.swift
test Foo.Tests/Bar.cs
impl Contests/Foo.swift
impl AppTestsSupport/Foo.swift
impl Sources/App/Foo.swift
'
BL377_KMP_SOURCE_SETS='
test shared/src/commonTest/kotlin/Fixtures.kt
test androidApp/src/androidUnitTest/kotlin/Helpers.kt
test shared/src/androidInstrumentedTest/kotlin/Db.kt
test shared/src/iosTest/kotlin/IosHelpers.kt
test src/main/kotlin/FooTest.kt
impl shared/src/commonMain/kotlin/Foo.kt
impl shared/src/androidMain/kotlin/Foo.kt
impl shared/src/iosMain/kotlin/Foo.kt
'
BL377_OTHER_LANGUAGES='
test tests/x.py
test a/test/x.go
test __tests__/x.js
test spec/x.rb
test pkg/foo_test.go
test src/foo.test.ts
test src/foo.spec.jsx
test src/test_foo.py
test src/foo_test.py
test FooTests.java
test FooSpec.groovy
test FooSpec.scala
test lib/foo_spec.rb
test src/foo_test.rs
test scripts/foo-test.sh
test scripts/test-foo.sh
impl src/foo.py
impl src/foo.go
impl src/foo.ts
impl src/lib.rs
impl README.md
'

# ── T-bl377-swift-basenames / tests-tree / kmp-source-sets ───────────────────
echo "=== T-bl377-swift-basenames ==="
check_shapes "T-bl377-swift-basenames" _bl072_is_test_file <<EOF
$BL377_SWIFT_BASENAMES
EOF
echo "=== T-bl377-tests-tree ==="
check_shapes "T-bl377-tests-tree" _bl072_is_test_file <<EOF
$BL377_TESTS_TREE
EOF
echo "=== T-bl377-kmp-source-sets ==="
check_shapes "T-bl377-kmp-source-sets" _bl072_is_test_file <<EOF
$BL377_KMP_SOURCE_SETS
EOF
echo "=== T-bl377-other-languages-unchanged ==="
check_shapes "T-bl377-other-languages-unchanged" _bl072_is_test_file <<EOF
$BL377_OTHER_LANGUAGES
EOF

# ── T-bl377-swift-test-first-allows — the Done-when fixture ──────────────────
echo "=== T-bl377-swift-test-first-allows ==="
P="$TOPTMP/swift-tdd"
if ! mk_proj "$P"; then
  fail_ "T-bl377-swift-test-first-allows" "fixture setup failed"
else
  mkdir -p "$P/Sources" "$P/AppTests"
  printf 'struct Foo { func bar() -> Int { 1 } }\n' > "$P/Sources/Foo.swift"
  printf 'import XCTest\nfinal class FooTests: XCTestCase { func testBar() { XCTAssertEqual(Foo().bar(), 1) } }\n' > "$P/AppTests/FooTests.swift"
  ( cd "$P" && git add Sources/Foo.swift AppTests/FooTests.swift )
  out=$(run_tdd "$P" "fix: bar returns one"); rc=$?
  if [ "$rc" -eq 0 ]; then
    pass "T-bl377-swift-test-first-allows"
  else
    fail_ "T-bl377-swift-test-first-allows" "a test-first Swift commit (Sources/Foo.swift + AppTests/FooTests.swift staged together) was BLOCKED on the non-bypassable tier (rc=$rc): $(printf '%s' "$out" | grep -E 'FAIL|BLOCK' | head -1)"
  fi
fi

# ── T-bl377-swift-impl-only-blocked ──────────────────────────────────────────
echo "=== T-bl377-swift-impl-only-blocked ==="
P="$TOPTMP/swift-impl"
if ! mk_proj "$P"; then
  fail_ "T-bl377-swift-impl-only-blocked" "fixture setup failed"
else
  mkdir -p "$P/Sources" "$P/AppTests"
  printf 'struct Foo { func bar() -> Int { 1 } }\n' > "$P/Sources/Foo.swift"
  printf 'import XCTest\nfinal class FooTests: XCTestCase {}\n' > "$P/AppTests/FooTests.swift"
  ( cd "$P" && git add Sources/Foo.swift )   # the test exists on disk but is NOT staged
  out=$(run_tdd "$P" "fix: bar returns one"); rc=$?
  case "$out" in *'[FAIL] BL-072 TDD ordering'*) saw_fail=1 ;; *) saw_fail=0 ;; esac
  if [ "$rc" -ne 0 ] && [ "$saw_fail" -eq 1 ]; then
    pass "T-bl377-swift-impl-only-blocked"
  else
    fail_ "T-bl377-swift-impl-only-blocked" "a Swift fix: commit with its test left unstaged PASSED the non-bypassable tier (rc=$rc, saw_fail=$saw_fail) — the Swift arms made the check lenient"
  fi
fi

# ── T-bl377-scout-parity ─────────────────────────────────────────────────────
echo "=== T-bl377-scout-parity ==="
parity_bad=""; parity_n=0
while read -r want p; do
  [ -n "$p" ] || continue
  parity_n=$((parity_n + 1))
  if _bl072_is_test_file "$p"; then core=test; else core=impl; fi
  if _scout_is_test_file "$p"; then scout=test; else scout=impl; fi
  [ "$core" = "$scout" ] || parity_bad="$parity_bad $p(classifier=$core,scout=$scout)"
done <<EOF
$BL377_SWIFT_BASENAMES
$BL377_TESTS_TREE
$BL377_KMP_SOURCE_SETS
$BL377_OTHER_LANGUAGES
EOF
if [ "$parity_n" -eq 0 ]; then
  fail_ "T-bl377-scout-parity" "no fixture paths were read — the case is vacuous"
elif [ -z "$parity_bad" ]; then
  pass "T-bl377-scout-parity ($parity_n paths agree)"
else
  fail_ "T-bl377-scout-parity" "Scout's copy disagrees with the classifier on:$parity_bad"
fi

# ── T-bl377-scout-copy-verbatim ──────────────────────────────────────────────
echo "=== T-bl377-scout-copy-verbatim ==="
core_body=$(body_of _bl072_is_test_file "$CLASSIFIER")
scout_body=$(body_of _scout_is_test_file "$SCOUT_TB")
if [ -z "$core_body" ] || [ -z "$scout_body" ]; then
  fail_ "T-bl377-scout-copy-verbatim" "could not extract a function body (classifier=${#core_body} bytes, scout=${#scout_body} bytes)"
elif [ "$core_body" = "$scout_body" ]; then
  pass "T-bl377-scout-copy-verbatim ($(printf '%s\n' "$core_body" | grep -c '') body lines identical modulo whitespace)"
else
  fail_ "T-bl377-scout-copy-verbatim" "the bodies differ: $(diff <(printf '%s\n' "$core_body") <(printf '%s\n' "$scout_body") | head -4 | tr '\n' ' ')"
fi

# ── T-bl377-mutation-<MARKER> — one per new arm ──────────────────────────────
for spec in \
  "BL-377-SWIFT-BASENAME|Sources/FooTests.swift" \
  "BL-377-TESTS-TREE|AppTests/Foo.swift" \
  "BL-377-KMP-COMMONTEST|shared/src/commonTest/kotlin/Fixtures.kt" \
  "BL-377-KMP-ANDROIDUNITTEST|androidApp/src/androidUnitTest/kotlin/Helpers.kt" \
  "BL-377-KMP-ANDROIDINSTRUMENTEDTEST|shared/src/androidInstrumentedTest/kotlin/Db.kt" \
  "BL-377-KMP-IOSTEST|shared/src/iosTest/kotlin/IosHelpers.kt"; do
  marker="${spec%%|*}"; killer="${spec#*|}"
  echo "=== T-bl377-mutation-$marker ==="
  mut="$TOPTMP/mut-$marker.sh"
  if ! mutate_drop "$CLASSIFIER" "$mut" "# $marker"; then
    fail_ "T-bl377-mutation-$marker" "mutation did not land"
    continue
  fi
  # RED: with the marked line gone, the killer path is implementation.
  if ( . "$mut"; _bl072_is_test_file "$killer" ); then
    fail_ "T-bl377-mutation-$marker" "the mutant STILL classifies $killer as a test — the $marker line is not load-bearing"
  else
    pass "T-bl377-mutation-$marker (RED): without the $marker line, $killer is implementation"
  fi
  # GREEN: the real classifier calls it a test.
  if _bl072_is_test_file "$killer"; then
    pass "T-bl377-mutation-$marker (GREEN): the real classifier calls $killer a test"
  else
    fail_ "T-bl377-mutation-$marker" "the REAL classifier calls $killer implementation — contrast broken"
  fi
done

# ── T-bl377-mutation-gate-false-block — the dogfood block, reproduced ────────
echo "=== T-bl377-mutation-gate-false-block ==="
P="$TOPTMP/swift-mut"
if ! mk_proj "$P"; then
  fail_ "T-bl377-mutation-gate-false-block" "fixture setup failed"
elif ! mutate_drop "$CLASSIFIER" "$TOPTMP/mut-swift-1.sh" "# BL-377-SWIFT-BASENAME" \
  || ! mutate_drop "$TOPTMP/mut-swift-1.sh" "$P/scripts/lib/tdd-classify.sh" "# BL-377-TESTS-TREE"; then
  fail_ "T-bl377-mutation-gate-false-block" "mutation did not land"
else
  mkdir -p "$P/Sources" "$P/AppTests"
  printf 'struct Foo { func bar() -> Int { 1 } }\n' > "$P/Sources/Foo.swift"
  printf 'import XCTest\nfinal class FooTests: XCTestCase {}\n' > "$P/AppTests/FooTests.swift"
  ( cd "$P" && git add Sources/Foo.swift AppTests/FooTests.swift )
  out=$(run_tdd "$P" "fix: bar returns one"); rc=$?
  case "$out" in *'[FAIL] BL-072 TDD ordering'*) saw_fail=1 ;; *) saw_fail=0 ;; esac
  if [ "$rc" -ne 0 ] && [ "$saw_fail" -eq 1 ]; then
    pass "T-bl377-mutation-gate-false-block (RED): with both Swift arms excised the gate blocks the test-first fixture again"
  else
    fail_ "T-bl377-mutation-gate-false-block" "the gate sourcing the mutant classifier did NOT block (rc=$rc, saw_fail=$saw_fail) — something other than the BL-377 arms lets the Done-when fixture through"
  fi
fi

# ── T-bl377-mutation-scout-drift — the drift guards bite ─────────────────────
echo "=== T-bl377-mutation-scout-drift ==="
mut="$TOPTMP/mut-scout.sh"
if ! mutate_drop "$SCOUT_TB" "$mut" "# BL-377-SWIFT-BASENAME"; then
  fail_ "T-bl377-mutation-scout-drift" "mutation did not land"
else
  drift_seen=0
  # parity: the mutant copy and the real classifier must now disagree on the killer path
  if _bl072_is_test_file "Sources/FooTests.swift" && ! ( . "$mut"; _scout_is_test_file "Sources/FooTests.swift" ); then
    drift_seen=$((drift_seen + 1))
  fi
  # verbatim: the mutant body must no longer equal the classifier's
  [ "$(body_of _scout_is_test_file "$mut")" != "$core_body" ] && drift_seen=$((drift_seen + 1))
  if [ "$drift_seen" -eq 2 ]; then
    pass "T-bl377-mutation-scout-drift (RED): a Swift arm dropped from Scout's copy alone is caught by parity AND by the verbatim check"
  else
    fail_ "T-bl377-mutation-scout-drift" "only $drift_seen of 2 drift guards saw the Scout-only excision"
  fi
fi

# ── T-currency-hook-state-present ────────────────────────────────────────────
echo "=== T-currency-hook-state-present ==="
# shellcheck source=/dev/null
. "$REPO_ROOT/scripts/lib/hook-templates.sh"
# shellcheck source=/dev/null
. "$REPO_ROOT/scripts/lib/currency-manifest.sh"
rust_state="$(soif_currency_hook_state commit-msg rust)"
other_state="$(soif_currency_hook_state commit-msg other)"
if [ "$rust_state" = "present" ] && [ "$other_state" = "present" ]; then
  pass "T-currency-hook-state-present"
else
  fail_ "T-currency-hook-state-present" "commit-msg expectation is rust='$rust_state' other='$other_state', want present/present — the manifest predicate still encodes the BL-107 skip, so freshness checks would flag (or excuse) the universally-installed hook"
fi

echo ""
echo "Results: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ] || exit 1
exit 0
