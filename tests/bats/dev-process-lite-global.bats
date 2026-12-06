#!/usr/bin/env bats
# The global "Dev process" paragraph is byte-identical in the three managed
# instruction files, from its heading to the next heading.

bats_require_minimum_version 1.5.0

setup() {
  : "${BLUEPRINT_ROOT:?unset, run via tests/bats/run.sh}"
}

section() {
  awk -v h="## ${2:-Dev process}" '$0 == h {on=1; print; next} on && /^## / {exit} on {print}' "$1"
}

@test "global rule: identical Dev process section in claude, codex and cursor texts, and one Tests section in all four" {
  local c x u t f
  c=$(section "$BLUEPRINT_ROOT/configs/claude/CLAUDE.md")
  x=$(section "$BLUEPRINT_ROOT/configs/codex/AGENTS.md")
  u=$(section "$BLUEPRINT_ROOT/configs/cursor/skills/aicoding-estate/SKILL.md")
  [ -n "$c" ]
  [ "$c" = "$x" ]
  [ "$c" = "$u" ]
  t=$(section "$BLUEPRINT_ROOT/configs/claude/CLAUDE.md" 'Tests: each one earns its place')
  [ -n "$t" ]
  for f in configs/claude/CLAUDE.md configs/codex/AGENTS.md configs/antigravity/AGENTS.md configs/cursor/skills/aicoding-estate/SKILL.md; do
    [ "$(grep -c '^## Tests: each one earns its place$' "$BLUEPRINT_ROOT/$f")" -eq 1 ]
    [ "$t" = "$(section "$BLUEPRINT_ROOT/$f" 'Tests: each one earns its place')" ]
  done
}

@test "global rule: names the project document first and both skills" {
  local c
  c=$(section "$BLUEPRINT_ROOT/configs/claude/CLAUDE.md")
  [[ "$c" == *'A repo with `docs/DEV_PROCESS.md` follows that document and its own skills.'* ]]
  [[ "$c" == *'`dev-process-lite`'* ]]
  [[ "$c" == *'`assess-run`'* ]]
  [ "$(grep -c . <<<"$c")" -le 37 ]
  [[ "$c" == *'The `wrapup` skill is the owner'"'"'s end-of-session check of these rules, not a'* ]]
}

# The numbered rules of a file's Dev process section, up to the blank line.
rules() {
  section "$1" | awk '/^1\. \*\*Finish what you find/ {on=1} on && /^$/ {exit} on {print}'
}

@test "global rule: five numbered rules, and Antigravity carries the same five" {
  local c a
  c=$(rules "$BLUEPRINT_ROOT/configs/claude/CLAUDE.md")
  a=$(rules "$BLUEPRINT_ROOT/configs/antigravity/AGENTS.md")
  [ "$(grep -c '^[1-5]\. \*\*' <<<"$c")" -eq 5 ]
  [ "$c" = "$a" ]
  [[ "$c" == *'review-by-harness/tier.sh'* ]]
  [[ "$c" == *'`merge: ask`'* ]]
}

@test "global rule: nothing exempts a single-ticket session any more" {
  run grep -rn 'single-ticket session needs none' \
    "$BLUEPRINT_ROOT/configs" "$BLUEPRINT_ROOT/templates" "$BLUEPRINT_ROOT/skills"
  [ "$status" -eq 1 ]
}

@test "reviewer defaults: routes table and prose name the same families" {
  local routes="$BLUEPRINT_ROOT/skills/dev-process-lite/routes.default.json" f
  [ "$(jq -r '.routes.claude.reviewer.harness + "/" + .routes.claude.reviewer.family' "$routes")" = "codex/sol" ]
  [ "$(jq -r '.routes.codex.reviewer.harness + "/" + .routes.codex.reviewer.family' "$routes")" = "claude/opus" ]
  for f in configs/claude/CLAUDE.md configs/codex/AGENTS.md skills/review-by-harness/SKILL.md; do
    grep -q 'the Sol family for Codex' "$BLUEPRINT_ROOT/$f"
    grep -q 'the Opus family for Claude' "$BLUEPRINT_ROOT/$f"
    grep -q 'routes.sh' "$BLUEPRINT_ROOT/$f"
    run grep -nE 'gpt-5\.6-sol`\)|\(`claude-opus-5`\)' "$BLUEPRINT_ROOT/$f"
    [ "$status" -eq 1 ]
  done
}

@test "reviewer defaults: adapters default to current models" {
  grep -q 'MODEL="${REVIEW_MODEL:-opus}"' "$BLUEPRINT_ROOT/skills/review-by-harness/harnesses/claude.sh"
  grep -q 'MODEL="${REVIEW_MODEL:-gpt-6.2-sol}"' "$BLUEPRINT_ROOT/skills/review-by-harness/harnesses/codex.sh"
  grep -q 'MODEL="${REVIEW_MODEL:-grok-4.7-high-fast}"' "$BLUEPRINT_ROOT/skills/review-by-harness/harnesses/cursor.sh"
}

@test "reviewer defaults: run.sh defaults match the adapters" {
  local f="$BLUEPRINT_ROOT/skills/review-by-harness/run.sh"
  grep -q 'REVIEW_MODEL="${REVIEW_MODEL:-opus}"' "$f"
  grep -q 'REVIEW_MODEL="${REVIEW_MODEL:-gpt-6.2-sol}"' "$f"
  grep -q 'REVIEW_MODEL="${REVIEW_MODEL:-grok-4.7-high-fast}"' "$f"
}

@test "reviewer defaults: Antigravity adapter and run.sh default to the Neon family" {
  grep -qF 'MODEL="${REVIEW_MODEL:-gemini-4-neon}"' "$BLUEPRINT_ROOT/skills/review-by-harness/harnesses/antigravity.sh"
  grep -qF 'REVIEW_MODEL="${REVIEW_MODEL:-gemini-4-neon}"' "$BLUEPRINT_ROOT/skills/review-by-harness/run.sh"
}
