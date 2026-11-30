#!/usr/bin/env bats

# Regression coverage for bugs the final review of blueprint-sync surfaced:
#   1. the sync CLI (then aicoding-update) deleted ~/.bashrc.
#   2. it wrote raw {{HOME}}/{{*_API_KEY}} placeholders into
#      ~/.claude/settings.json and skill SKILL.md files (no substitution).

setup() {
  : "${BLUEPRINT_ROOT:?unset — run via tests/bats/run.sh; refusing to default to / and copy the whole filesystem}"
  TMPDIR=$(mktemp -d)
  export HOME="$TMPDIR"
  export AICODING_BLUEPRINT_CLONE="$TMPDIR/aicoding"
  export AICODINGSETUP_NONINTERACTIVE=1
  export CODEX_MANAGED_DIR="$TMPDIR/etc-codex"
  # Stub apt/curl/etc.
  export PATH="$TMPDIR/stubs:$PATH"
  mkdir -p "$TMPDIR/stubs"
  for cmd in apt-get sudo curl npm npx bash-build-tmux opencode codex cursor-agent agy; do
    cat > "$TMPDIR/stubs/$cmd" <<'STUB'
#!/bin/sh
exit 0
STUB
    chmod +x "$TMPDIR/stubs/$cmd"
  done
  cat > "$TMPDIR/stubs/sudo" <<'STUB'
#!/bin/sh
[ "${1:-}" != -n ] || shift
exec "$@"
STUB
  chmod +x "$TMPDIR/stubs/sudo"
  cat > "$TMPDIR/stubs/claude" <<'STUB'
#!/bin/sh
case "$*" in
  '--version') echo '2.1.50 (Claude Code)' ;;
  'mcp get logfire')
    [ -f "$HOME/.fixture-logfire-added" ] || exit 1
    echo 'URL: https://logfire-eu.pydantic.dev/mcp'
    ;;
  'mcp add --transport http -s user logfire https://logfire-eu.pydantic.dev/mcp')
    : > "$HOME/.fixture-logfire-added"
    ;;
  'mcp get context7'|'mcp get playwright') exit 1 ;;
  'mcp get kanban') echo "Command: $HOME/.local/bin/kanban-mcp" ;;
esac
STUB
  chmod +x "$TMPDIR/stubs/claude"
  mkdir -p "$AICODING_BLUEPRINT_CLONE"
  rsync -a --exclude=.git "$BLUEPRINT_ROOT/" "$AICODING_BLUEPRINT_CLONE/"
  (cd "$AICODING_BLUEPRINT_CLONE" && git init -q && git add -A && \
    git -c user.email=t@t -c user.name=t commit -q -m initial)
  git -C "$AICODING_BLUEPRINT_CLONE" remote add origin "$BLUEPRINT_ROOT"
  git -C "$AICODING_BLUEPRINT_CLONE" update-ref refs/remotes/origin/main HEAD
  # cwd must leave the real checkout: _sync_devcontainer_pin targets the
  # cwd's repo, and tests must never write into $BLUEPRINT_ROOT.
  cd "$TMPDIR"
}

teardown() {
  cd /
  rm -rf "$TMPDIR"
}

seed_verified_claude_config_dependencies() {
  export AICODING_STATE_DIR="$HOME/.local/state/aicoding"
  export AICODING_RESULTS_FILE="$AICODING_STATE_DIR/update-results.json"
  source "$AICODING_BLUEPRINT_CLONE/lib/update-results.sh"
  aicoding_result_record claude current 2.1.50 verified 2.1.50
  local component
  for component in mcp-context7 mcp-playwright \
      mcp-registration-claude-context7 mcp-registration-claude-playwright \
      mcp-registration-claude-kanban; do
    aicoding_result_record "$component" current 1.0.0 verified 1.0.0
  done
}

@test "regression: Python bytecode caches are ignored throughout the blueprint" {
  run git -C "$BLUEPRINT_ROOT" check-ignore --no-index -v \
    lib/__pycache__/managed_toml.cpython-312.pyc \
    tests/__pycache__/status_reasons.cpython-312.pyc
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 2 ]
}

# Bug 1 regression: ~/.bashrc must survive aicoding-sync --yes.
@test "regression: aicoding-sync does not delete ~/.bashrc" {
  # Bootstrap via install.sh.
  bash "$AICODING_BLUEPRINT_CLONE/install.sh" </dev/null
  [ -f "$HOME/.bashrc" ]
  local start_marker='# >>> aicoding managed block — do not edit between markers >>>'
  local end_marker='# <<< aicoding managed block <<<'
  grep -qxF "$start_marker" "$HOME/.bashrc"

  # Capture the block body that install.sh deployed.
  local body_before
  body_before=$(awk -v s="$start_marker" -v e="$end_marker" '
    $0 == s { in_block = 1; next }
    $0 == e { in_block = 0; next }
    in_block { print }
  ' "$HOME/.bashrc")
  [ -n "$body_before" ]

  # Add some user content so we can sanity-check it survives too.
  echo "# user-added line below the managed block" >> "$HOME/.bashrc"

  # Run aicoding-sync --yes twice (idempotency check).
  run "$HOME/.local/bin/aicoding-sync" --yes --blueprint "$AICODING_BLUEPRINT_CLONE"
  [ "$status" -eq 0 ]
  run "$HOME/.local/bin/aicoding-sync" --yes --blueprint "$AICODING_BLUEPRINT_CLONE"
  [ "$status" -eq 0 ]

  # File must still exist with the marker block intact.
  [ -f "$HOME/.bashrc" ]
  grep -qxF "$start_marker" "$HOME/.bashrc"
  grep -qxF "$end_marker"   "$HOME/.bashrc"

  # Block content unchanged (blueprint didn't advance).
  local body_after
  body_after=$(awk -v s="$start_marker" -v e="$end_marker" '
    $0 == s { in_block = 1; next }
    $0 == e { in_block = 0; next }
    in_block { print }
  ' "$HOME/.bashrc")
  [ "$body_before" = "$body_after" ]

  # User's hand-edits outside the block also survived.
  grep -qF "user-added line below the managed block" "$HOME/.bashrc"

}

# Bug 2 regression: substitute_secrets must apply on aicoding-sync too.
# After install.sh, ~/.claude/settings.json contains the actual $HOME path
# (no literal {{HOME}}). Running aicoding-sync against an advanced
# blueprint must NOT regress this — the deployed file must still be free
# of {{HOME}}.
@test "regression: aicoding-sync preserves placeholder substitutions" {
  bash "$AICODING_BLUEPRINT_CLONE/install.sh" </dev/null
  [ -f "$HOME/.claude/settings.json" ]
  seed_verified_claude_config_dependencies

  # install.sh's deploy substituted {{HOME}} -> $HOME — settings.json on
  # disk has no literal placeholders.
  if grep -q "{{HOME}}" "$HOME/.claude/settings.json"; then false; fi
  # And the resulting hooks-command path contains the expanded $HOME.
  jq -e --arg h "$HOME" '
    .hooks.PreToolUse[0].hooks[0].command | contains($h)
  ' "$HOME/.claude/settings.json"

  # Advance the blueprint: add a benign owned env entry via the blueprint's
  # source JSON, commit, then run aicoding-sync.
  jq '.env._BLUEPRINT_ADVANCE = "v2"' \
    "$AICODING_BLUEPRINT_CLONE/configs/claude/settings.json" \
    > "$AICODING_BLUEPRINT_CLONE/configs/claude/settings.json.tmp"
  mv "$AICODING_BLUEPRINT_CLONE/configs/claude/settings.json.tmp" \
     "$AICODING_BLUEPRINT_CLONE/configs/claude/settings.json"
  (cd "$AICODING_BLUEPRINT_CLONE" && git add -A && \
    git -c user.email=t@t -c user.name=t commit -q -m advance)

  run "$HOME/.local/bin/aicoding-sync" --yes --blueprint "$AICODING_BLUEPRINT_CLONE"
  [ "$status" -eq 0 ]

  # settings.json must still have substituted values — NO literal {{HOME}}.
  if grep -q "{{HOME}}" "$HOME/.claude/settings.json"; then false; fi
  jq -e --arg h "$HOME" '
    .hooks.PreToolUse[0].hooks[0].command | contains($h)
  ' "$HOME/.claude/settings.json"

  # The blueprint's new owned entry merged in.
  jq -e '.env._BLUEPRINT_ADVANCE == "v2"' "$HOME/.claude/settings.json"

  # Skill SKILL.md files also stay substituted (no {{*}} placeholders),
  # if any are present in the blueprint.
  if [ -d "$HOME/.claude/skills" ]; then
    if ls "$HOME/.claude/skills"/*/SKILL.md 1>/dev/null 2>&1; then
      if grep -q "{{HOME}}" "$HOME/.claude/skills"/*/SKILL.md; then false; fi
    fi
  fi
}

# Only files on the retired list are ever deleted: an unknown file next to
# managed ones stays, and ~/.bashrc keeps its block.
@test "regression: sync never deletes an unlisted file or ~/.bashrc" {
  bash "$AICODING_BLUEPRINT_CLONE/install.sh" </dev/null
  echo "orphan content" > "$HOME/.bashrc.d/aicoding-orphan.sh"

  run "$HOME/.local/bin/aicoding-sync" --yes --blueprint "$AICODING_BLUEPRINT_CLONE"
  [ "$status" -eq 0 ]

  [ "$(cat "$HOME/.bashrc.d/aicoding-orphan.sh")" = "orphan content" ]
  [ -f "$HOME/.bashrc" ]
  grep -qxF '# >>> aicoding managed block — do not edit between markers >>>' "$HOME/.bashrc"
}

# A deleted managed file is written back with no diff noise and no backup.
@test "regression: aicoding-sync restores missing managed file cleanly" {
  bash "$AICODING_BLUEPRINT_CLONE/install.sh" </dev/null
  rm -f "$HOME/.bashrc.d/aicoding-env.sh"
  [ ! -e "$HOME/.bashrc.d/aicoding-env.sh" ]

  run "$HOME/.local/bin/aicoding-sync" --yes --blueprint "$AICODING_BLUEPRINT_CLONE"
  [ "$status" -eq 0 ]

  # File is restored.
  [ -f "$HOME/.bashrc.d/aicoding-env.sh" ]

  # No "diff: ... No such file" error in output.
  if echo "$output" | grep -q "diff:.*No such file"; then false; fi
  echo "$output" | grep -qF "updated: $HOME/.bashrc.d/aicoding-env.sh"
  if echo "$output" | grep -q "backup"; then false; fi
}

# `! cmd` at command level is exempt from errexit, so a bare-negation
# assertion can NEVER fail its test (aiCodingBaseSetup#55 review). Convert to
# `if cmd; then false; fi` (or run+status). This guard keeps them out.
@test "no bare-negation assertions anywhere in the bats suite" {
  run grep -rnE '^[[:space:]]*! ' "$BLUEPRINT_ROOT"/tests/bats/*.bats
  echo "$output"
  [ "$status" -ne 0 ]
}

# Executing install-host.sh tars its source tree, .git included, under
# pipefail, so a run from the live checkout fails whenever a parallel test
# touches that .git (AICODINGBASESETUP-75). Execute it from blueprint_snapshot.
@test "no test executes install-host.sh from the live checkout" {
  run grep -rnE "bash[[:space:]]+\"?\\\$BLUEPRINT_ROOT/install-host\.sh|BLUEPRINT_ROOT['\"]?[[:space:]]*&&[[:space:]]*bash[[:space:]]+(\./)?install-host\.sh" \
    "$BLUEPRINT_ROOT"/tests/bats/*.bats
  echo "$output"
  [ "$status" -eq 1 ]
}

@test "no doc claims main is protected" {
  # Verified 2026-08-31 with admin visibility: .protected is false and
  # rulesets are empty on every repo in the estate. Branch protection is not
  # wanted (spec decision 4), so a doc asserting it is a false guarantee.
  # Grepping only CLAUDE.md left README.md and everything under docs/ free to
  # re-assert it (two archived plans did). The guard covers every doc surface
  # an agent or a human reads, not just the one that was wrong first.
  run grep -rn 'main` is protected\|main is protected\|protected baseline' \
    "$BLUEPRINT_ROOT/CLAUDE.md" "$BLUEPRINT_ROOT/README.md" \
    "$BLUEPRINT_ROOT/docs"
  echo "$output"
  [ "$status" -eq 1 ]
}

@test "no ungated credential-substitution helper is reintroduced" {
  # substitute_secrets and deploy_overwrite_file_substituted both expanded
  # {{*_API_KEY}} with no _is_prose_dest gate, and both had no production
  # callers. Kept around, the first future caller reintroduces CAF-003 (a
  # live credential in a file an agent reads as prose) in a public repo.
  # deploy_overwrite_file_rendered is the replacement: the DESTINATION
  # decides prose-vs-config.
  run grep -rn '^substitute_secrets()\|^deploy_overwrite_file_substituted()' \
    "$BLUEPRINT_ROOT/lib" "$BLUEPRINT_ROOT/bin" "$BLUEPRINT_ROOT/install.sh"
  echo "$output"
  [ "$status" -eq 1 ]
}

# `producer | grep -q` exits at the first match; a producer with more than a
# pipe buffer left to write then dies of SIGPIPE and pipefail turns a real
# match into a failure. Scripts under pipefail (or lib/*.sh, sourced by
# install.sh) must use `grep -q pat <<<"$var"` or `grep pat >/dev/null`.
#
# quiet_grep_pipes <file>: print "line: text" for each pipe into a quiet grep.
# Lines ending in a pipe or a backslash are joined first, so a pipeline split
# over lines is seen whole; -q may sit in any short option cluster or be
# spelled --quiet. Comment lines and the one-line `--version | head -1` probe
# are left out.
quiet_grep_pipes() {
  awk '
    { if (buf == "") start = NR
      line = $0; cont = 0
      if (line ~ /\\$/) { sub(/\\$/, " ", line); cont = 1 }
      else if (line ~ /\|[[:space:]]*$/) cont = 1
      buf = buf line
      if (cont) next
      print start ": " buf; buf = "" }
    END { if (buf != "") print start ": " buf }' "$1" \
    | grep -vE '^[0-9]+: [[:space:]]*#' \
    | grep -E '\|[[:space:]]*grep([[:space:]]+[^|;&]*)?[[:space:]](-[A-Za-z]*q[A-Za-z]*|--quiet)([[:space:]]|$)' \
    | grep -vE -- '--version[^|]*\|[[:space:]]*head -1[[:space:]]*\|[[:space:]]*grep -q' || true
}

@test "quiet_grep_pipes sees split pipelines and every spelling of quiet" {
  local f="$BATS_TEST_TMPDIR/sample.sh"
  cat > "$f" <<'SAMPLE'
#!/usr/bin/env bash
set -o pipefail
yes match |
  grep -q match
producer | grep --quiet match
producer \
  | grep -iq match
producer | grep -E -q match
# producer | grep -q commented
grep -q match <<<"$var"
producer | grep match >/dev/null
tool --version | head -1 | grep -q "GNU"
SAMPLE
  run quiet_grep_pipes "$f"
  [ "$status" -eq 0 ]
  [ "$(grep -c . <<<"$output")" -eq 4 ]
  [[ "$output" == *'3: yes match |'* ]]
  [[ "$output" == *'5: producer | grep --quiet match'* ]]
  [[ "$output" == *'6: producer'* ]]
  [[ "$output" == *'8: producer | grep -E -q match'* ]]
}

@test "no pipe into grep -q in a script that runs under pipefail" {
  local f hits="" out first
  local -a files
  # Every tracked shell script outside tests/, found by extension or shebang.
  mapfile -t files < <(cd "$BLUEPRINT_ROOT" && git ls-files | grep -v '^tests/' | sort -u)
  for f in "${files[@]}"; do
    case "$f" in
      lib/update-components.sh) continue ;;  # fixed in a parallel PR
      image/smoke-test.sh) continue ;;  # each check runs in a fresh bash -lc without pipefail
    esac
    [ -f "$BLUEPRINT_ROOT/$f" ] && [ ! -L "$BLUEPRINT_ROOT/$f" ] || continue
    if [[ "$f" != *.sh ]]; then
      first=""
      IFS= read -r first < "$BLUEPRINT_ROOT/$f" 2>/dev/null || true
      [[ "$first" =~ ^#!.*(ba)?sh($|[[:space:]]) ]] || continue
    fi
    if [[ "$f" != lib/*.sh ]] && ! grep -qE '^[[:space:]]*set[[:space:]].*pipefail' "$BLUEPRINT_ROOT/$f"; then
      continue
    fi
    out=$(quiet_grep_pipes "$BLUEPRINT_ROOT/$f")
    [ -z "$out" ] || hits+="$f: $out"$'\n'
  done
  printf '%s' "$hits"
  [ -z "$hits" ]
}
