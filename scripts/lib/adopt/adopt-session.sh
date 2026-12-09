#!/usr/bin/env bash
# scripts/lib/adopt/adopt-session.sh — WP9c: the Claude Code session layer an
# adopted project receives.
#
# SPEC: ADOPT-002-ARCH v2.2 §10-WP9c (§8.7a rows 18–21). A scaffolded project
# gets, from init.sh: the permissions in .claude/settings.json, the framework's
# session-hook roster registered in it, the four vendored skills, and — when a
# Qdrant server is available — a project-local MCP declaration. An adopted one
# got none of these, so a Claude Code session in it ran without the framework's
# hooks. This stage gives it the same layer, from the SAME code: every piece
# comes from scripts/lib/claude-settings.sh, which init.sh now calls too.
#
# COMPOSED, NEVER OVERWRITTEN (M11). An adoptee's own settings.json keeps every
# key it had; the framework's permission rules are UNIONED into `allow` and
# `deny`, and its hooks are added only where absent (the roster's own
# idempotent idiom). The original is in the adoption archive regardless.
#
# THE BYPASS DETECTOR IS ON, AS IN A NEW PROJECT (`## BL-277:` residual 5,
# Karl's ruling of 2026-10-17; `# BL-242-SETTINGS-BL277`). Both arms are
# registered: bypass-shaped text the agent writes — a reply (Stop), a file it
# writes or edits (PostToolUse on Write, Edit, MultiEdit) — is recorded and put
# to the user as a question; a tool's output (PostToolUse on Bash) is recorded
# as `tool_output` and asks nothing. A false alarm closes by the user's own pick
# of A3 where the Guardrails 4.4.0+ are installed; without them nothing records
# a pick, and `pending-approval.sh --resolve` or `--clear` withdraws the
# question. Until that ruling the PostToolUse arm was left off here.

# _adopt_session_language REPORT — Scout's dominant language, lowercased.
_adopt_session_language() {
  adopt_report_read "$1" '.stack.languages[0].name // ""' | tr '[:upper:]' '[:lower:]'
}

# _adopt_session_qdrant — is Qdrant REGISTERED for this Claude Code session?
# Read in a SUBSHELL so helpers-full.sh's definitions never leak into the
# driver. `SOIF_ADOPT_QDRANT=yes|no` is a TEST SEAM: no suite may start a
# container.
#
# `## BL-311:` THIS USED TO BE init.sh's PREDICATE, AND HALF OF IT WAS WRONG
# HERE. init.sh's second arm — a Qdrant container running and uvx present —
# REGISTERS the server before it writes the project's declaration. Adoption's
# copy took the arm and skipped the registering, so it declared a server no
# session had: .claude/settings.local.json is not among the MCP locations
# Claude Code documents (~/.claude.json and .mcp.json —
# code.claude.com/docs/en/mcp), but the SessionStart hook reads it, marks
# Qdrant REQUIRED, and every file edit is then blocked on a tool the session
# does not have. The MCP step (adopt-mcp.sh) now offers the registration
# itself, so the only honest question left here is whether the session has
# one — asked of the files the session reads (CLAUDE_CONFIG_DIR,
# helpers-core.sh).
_adopt_session_qdrant() {
  case "${SOIF_ADOPT_QDRANT:-}" in yes) return 0 ;; no) return 1 ;; esac
  ( . "$ADOPT_CORE_LIB_DIR/helpers-full.sh" >/dev/null 2>&1 || exit 1
    is_qdrant_mcp_entry_present ) >/dev/null 2>&1   # BL-311-SESSION-QDRANT-PREDICATE
}

adopt_write_session_layer() {                          # BL-242-SESSION-STAGE
  local root="$1" report="$2" fw="$ADOPT_FRAMEWORK_ROOT" lang rel="$ADOPT_SESSION_SETTINGS_REL"
  local base s out
  ADOPT_SESSION_SKIPPED=""
  command -v jq >/dev/null 2>&1 || { adopt_refuse "jq is required to compose the session settings"; return 1; }
  adopt_head "The Claude Code session layer"
  lang="$(_adopt_session_language "$report")"
  base="$(soif_claude_settings_json "$lang")"

  # ── .claude/settings.json: written when absent, composed when present ──────
  if [ -L "$root/$rel" ] || adopt_path_under_link "$root" "$rel"; then
    adopt_note "$rel is a symlink, or inside one; it was left alone, so the framework's session"
    adopt_note "settings and hooks are NOT in place. Compose them by hand from a scaffolded project."
  elif [ ! -e "$root/$rel" ]; then
    printf '%s\n' "$base" | adopt_write_file "$root" "$rel" || return 1
    adopt_note "Wrote $rel with the framework's permissions."
  elif ! jq -e 'type == "object" and ((.permissions == null) or ((.permissions | type) == "object")) and ((.hooks == null) or ((.hooks | type) == "object"))' "$root/$rel" >/dev/null 2>&1; then   # BL-242-SESSION-COMPOSABLE
    # Not a shape the framework can compose into — not JSON, or `permissions`
    # / `hooks` that are not objects. Left alone and SAID, never forced: the
    # first cut refused the whole adoption over a string `permissions`, and
    # with an array `hooks` it composed the rules, failed the roster silently,
    # and printed that the hooks were registered.
    adopt_note "$rel is not in a shape the framework can compose into (it must be a JSON object"
    adopt_note "whose permissions and hooks, where present, are objects). It was left alone, so the"
    adopt_note "framework's permissions and session hooks are NOT in place. Your original is in the archive."
    ADOPT_SESSION_SKIPPED=1
  else
    # UNION, theirs first, nothing of theirs removed or reordered.
    adopt_jq_edit "$root" "$rel" '
      .permissions = ((.permissions // {})
        | .allow = (((.allow // []) + ($b.permissions.allow - (.allow // []))))
        | .deny  = (((.deny  // []) + ($b.permissions.deny  - (.deny  // [])))))' \
      --argjson b "$base" || return 1   # BL-242-SESSION-COMPOSE
    adopt_note "Composed the framework's permission rules into your $rel; nothing of yours was removed."
  fi
  if [ -z "${ADOPT_SESSION_SKIPPED:-}" ] && [ -f "$root/$rel" ] && [ ! -L "$root/$rel" ] && ! adopt_path_under_link "$root" "$rel"; then
    adopt_guard_write "$root" "$rel" || return 1   # BL-310-GUARD-ROSTER
    adopt_touched_disk   # BL-225-TOUCHED-DISK
    soif_register_hook_roster "$root/$rel"   # BL-242-SESSION-ROSTER
    jq -e 'type == "object"' "$root/$rel" >/dev/null 2>&1 \
      || { adopt_refuse "registering the session hooks left $rel unreadable"; return 1; }
    adopt_record_write "$rel"
    # THE RECEIPT, not the call: the roster's jq edits fail quietly by design
    # (`&& mv`), so "registered" is said only when a hook is actually there —
    # the first session hook, and the detector's PostToolUse arm, which the
    # note below says is on. `| strings` skips a handler with no `command`
    # (prompt, agent, http), on which `test()` is a jq error.
    if jq -e '([.hooks.SessionStart[]?.hooks[]?.command | strings] | any(test("session-version-check.sh"))) and ([.hooks.PostToolUse[]?.hooks[]?.command | strings] | any(test("bypass-detector.sh")))' "$root/$rel" >/dev/null 2>&1; then   # BL-242-SESSION-ROSTER-RECEIPT
      # BL-277-ADOPTED-ON
      adopt_note "Registered the framework's session hooks. The bypass detector runs on both of its"
      adopt_note "arms, as in a new project: bypass-shaped text the agent writes (its replies, files"
      adopt_note "it writes or edits) is recorded and put to you as a question; text a tool prints"
      adopt_note "is recorded only. To close a false alarm: with the Development Guardrails 4.4.0 or"
      adopt_note "later, your own pick of A3; without them, scripts/pending-approval.sh --resolve (or"
      adopt_note "--clear) withdraws the question. The framework's docs/adoption.md, \"The Claude Code"
      adopt_note "session layer\", says how."
    else
      adopt_note "The framework's session hooks were NOT all registered in $rel — its hooks section"
      adopt_note "did not take them. The permissions are in place; add the hooks from a scaffolded project."
    fi
  fi

  # ── `## BL-322:` S1 — the runtime files those hooks write, ignored ─────────
  # The out-of-band detector rewrites .claude/last-checked-commit.txt and the MCP
  # tracker .claude/tool-usage.json in every session; in an adopted project they
  # sat untracked (dogfood run 3, finding 15). init.sh's .gitignore template
  # ignores both; adoption never edits the project's own ignore files, so the rule
  # goes in a file the framework owns, .claude/.gitignore, committed with the
  # adoption. One the project already has is theirs and is left alone
  # (keep-theirs, no archive row, as `# BL-318-TESTCMD-KEEP`). `## BL-324:` adds
  # the Claude-commit ledger, .claude/claude-commits.jsonl, which the commit
  # recorder writes after each agent commit (tracked, it would be modified after
  # every one). `## BL-337:` adds .claude/cache/, the freshness check's cache,
  # which that check writes in every session once the manifest has a `currency`
  # block — and adoption now stamps one. Only these: init's other .claude/
  # runtime line, last-gate-pass.txt, is the strict terminal-commit check's
  # (framework-gate.sh), which adoption does not install. .claude/approvals.jsonl is the Guardrails' file and
  # .claude/tdd-warn-ledger.jsonl a tracked audit trail; neither is ignored here.
  # (The stop hook's "Uncommitted source changes" over those two is the
  # Guardrails' source-file test, handed to them.)
  if [ -e "$root/$ADOPT_SESSION_IGNORE_REL" ] || [ -L "$root/$ADOPT_SESSION_IGNORE_REL" ] || adopt_path_under_link "$root" "$ADOPT_SESSION_IGNORE_REL"; then   # BL-322-ADOPT-IGNORE-KEEP
    adopt_note "$ADOPT_SESSION_IGNORE_REL is already yours, so it was left alone. If git shows"
    adopt_note ".claude/last-checked-commit.txt, .claude/tool-usage.json,"
    adopt_note ".claude/claude-commits.jsonl, .claude/cache/ or .claude/watchdog.jsonl as untracked,"
    adopt_note "add these lines to it:"
    adopt_note "/last-checked-commit.txt, /tool-usage.json, /claude-commits.jsonl, /cache/ and /watchdog.jsonl"
  else
    _adopt_session_ignore_rules | adopt_write_file "$root" "$ADOPT_SESSION_IGNORE_REL" || return 1   # BL-322-ADOPT-IGNORE-WRITE
    adopt_note "Wrote $ADOPT_SESSION_IGNORE_REL: git ignores what the session hooks and the watchdog write (.claude/"
    adopt_note "last-checked-commit.txt, tool-usage.json, claude-commits.jsonl, watchdog.jsonl and the cache/ folder)."
    adopt_note "Your .gitignore is unchanged."
  fi

  # ── the vendored skills: framework-wins, theirs archived ──────────────────
  for s in $(soif_vendored_skills); do
    [ -f "$fw/templates/generated/skills/$s/SKILL.md" ] || continue
    out="$(_adopt_doc_put "$root" ".claude/skills/$s/SKILL.md" "$fw/templates/generated/skills/$s/SKILL.md")" || return 1
    case "$out" in kept-*) adopt_note ".claude/skills/$s/SKILL.md was left alone (${out#kept-}); the framework's skill is NOT in place." ;; esac
    if [ -f "$fw/templates/generated/skills/$s/NOTICE" ] && [ ! -e "$root/.claude/skills/$s/NOTICE" ]; then
      _adopt_doc_put "$root" ".claude/skills/$s/NOTICE" "$fw/templates/generated/skills/$s/NOTICE" >/dev/null || return 1
    fi
  done
  adopt_note "Installed the framework's skills: $(soif_vendored_skills | tr '\n' ' ')"

  # ── the MCP declaration, as init.sh writes it, and only where it would ────
  if _adopt_session_qdrant; then
    if [ ! -e "$root/.claude/settings.local.json" ] && [ ! -L "$root/.claude/settings.local.json" ]; then
      # MACHINE-LOCAL, NOT COMMITTED — as in init.sh: Claude Code puts this file
      # in the user's global git excludes, so it is written and deliberately
      # NOT recorded for staging (recording it made the staging preflight
      # refuse the whole adoption over an ignored path). The requirement a
      # clone can see goes into the manifest below.
      adopt_guard_write "$root" ".claude/settings.local.json" || return 1   # BL-310-GUARD-LOCAL-SETTINGS
      adopt_touched_disk   # BL-225-TOUCHED-DISK
      jq -n --arg c "${ADOPT_PROJECT_NAME:-project}" '{mcpServers: {qdrant: {command: "uvx",
          args: ["mcp-server-qdrant", "--qdrant-url", "http://localhost:6333", "--collection-name", $c]}}}' \
        > "$root/.claude/settings.local.json" \
        || { adopt_refuse "could not write .claude/settings.local.json"; return 1; }   # BL-242-SESSION-MCP
      adopt_jq_edit "$root" ".claude/manifest.json" '.mcp = ((.mcp // {}) | .qdrant_required = true)' || return 1
      adopt_note "Qdrant is available: wrote .claude/settings.local.json (collection ${ADOPT_PROJECT_NAME:-project})"
      adopt_note "and recorded the requirement in .claude/manifest.json."
    else
      adopt_note "Qdrant is available, but you already have .claude/settings.local.json; it was left"
      adopt_note "alone, so no project collection was declared."
    fi
  else
    adopt_note "Qdrant is not registered for Claude Code, so no project collection was declared."
  fi
  return 0
}
ADOPT_SESSION_SETTINGS_REL=".claude/settings.json"
ADOPT_SESSION_IGNORE_REL=".claude/.gitignore"

# _adopt_session_ignore_rules — the body of .claude/.gitignore (`## BL-322:`).
# A leading `/` anchors a rule to .claude/, the folder this file is in. The same
# paths are in templates/generated/gitignore-base.tmpl (init.sh); the first two
# are also in upgrade-project.sh's `# BL-174-GITIGNORE-BACKFILL`. The third is
# the temps of scripts/lib/ledger-write.sh (`## BL-314:`), which a SIGKILLed
# write leaves until the next write sweeps it. The next two are the lock files
# of scripts/lib/lock.sh (`## BL-358:`), which a SIGKILL can leave too. The
# last is the freshness check's cache (`## BL-337:`); init.sh ignores it as
# `.claude/cache/` in generate_gitignore's heredoc, which it appends after
# copying gitignore-base.tmpl (the template itself does not name it). The
# Guardrails watchdog's ledger (`## BL-374:`) is written by the second printf.
_adopt_session_ignore_rules() {
  printf '%s\n' \
    "# Solo Orchestrator's runtime files, written by the framework's session hooks and" \
    "# the Guardrails watchdog; they are not project content. Written by adoption." \
    "/last-checked-commit.txt" \
    "/tool-usage.json.lw.*" \
    "/claude-commits.jsonl" \
    "/tool-usage.json" \
    "/*.json.lock" \
    "/tool-usage.json.lock.break" \
    "/cache/"   # BL-337-ADOPT-IGNORE-CACHE
  printf '%s\n' "/watchdog.jsonl"   # BL-374-ADOPT-IGNORE-WATCHDOG
}
