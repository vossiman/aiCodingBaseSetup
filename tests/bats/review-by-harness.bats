#!/usr/bin/env bats
# skills/review-by-harness/run.sh: the harness gets session rules as the
# worktree's AGENTS.md (no tickets, no commits; no writes during review), a
# project's own AGENTS.md stays underneath, and the file is restored before
# the handback so it never looks like a change the harness made.
#
# gh is stubbed; the PR lives in a local bare "origin" as refs/pull/1/head;
# the harness is a stub adapter that records what it saw.

bats_require_minimum_version 1.5.0

setup() {
  : "${BLUEPRINT_ROOT:?unset, run via tests/bats/run.sh}"
  TMPDIR=$(mktemp -d)
  export HOME="$TMPDIR/home"; mkdir -p "$HOME"
  unset REVIEW_CONFIG REVIEW_SANDBOX REVIEW_APPROVAL REVIEW_MODEL REVIEW_EFFORT XDG_CONFIG_HOME

  # A private copy of the skill with a stub harness added.
  SKILL="$TMPDIR/skill"
  cp -r "$BLUEPRINT_ROOT/skills/review-by-harness" "$SKILL"
  rm -f "$SKILL/config.env"
  cat > "$SKILL/harnesses/stub.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
verb="$1"; wt="$2"
[ -n "${STUB_FAIL:-}" ] && { echo "stub failure" >&2; exit 1; }
case "$verb" in
  review) out="$4"; cp "$wt/AGENTS.md" "$out/agents-seen-review.md" 2>/dev/null || : > "$out/agents-seen-review.md"
          echo "stub findings" > "$out/review.md" ;;
  fix)    out="$3"; cp "$wt/AGENTS.md" "$out/agents-seen-fix.md" 2>/dev/null || : > "$out/agents-seen-fix.md"
          cp "$wt/AGENTS.override.md" "$out/override-seen-fix.md" 2>/dev/null || true
          echo "edited by stub" >> "$wt/src.txt"
          [ -n "${STUB_EDIT_AGENTS:-}" ] && echo "also run the linter" >> "$wt/AGENTS.md"
          echo "stub fix report" > "$out/fix.md" ;;
esac
STUB
  chmod +x "$SKILL/harnesses/stub.sh"

  # gh stub: answers the four pr-view queries run.sh makes.
  mkdir -p "$TMPDIR/bin"
  cat > "$TMPDIR/bin/gh" <<'GH'
#!/bin/sh
case "$*" in
  *baseRefName*) echo main ;;
  *headRefName*) echo feat ;;
  *title*)       echo "stub pr" ;;
  *state*)       echo OPEN ;;
esac
GH
  chmod +x "$TMPDIR/bin/gh"
  export PATH="$TMPDIR/bin:$PATH"

  # Bare origin with main and a PR head at refs/pull/1/head; REPO is a clone.
  git init -q --bare -b main "$TMPDIR/origin.git"
  git init -q -b main "$TMPDIR/seed"
  ( cd "$TMPDIR/seed"
    git -c user.name=t -c user.email=t@t config user.name t; git config user.email t@t
    echo base > src.txt; git add src.txt; git commit -q -m base
    git remote add origin "$TMPDIR/origin.git"; git push -q origin main
    git switch -q -c feat; echo change >> src.txt; git commit -qam change
    git push -q origin HEAD:refs/pull/1/head )
  git clone -q "$TMPDIR/origin.git" "$TMPDIR/repo"
  REPO="$TMPDIR/repo"
  WT="$REPO/.claude/worktrees/review-pr1-stub"
}

teardown() { case "${TMPDIR:-}" in */tmp.*) rm -rf "$TMPDIR" ;; esac }

# add_project_agents: give the PR head its own tracked AGENTS.md.
add_project_agents() {
  ( cd "$TMPDIR/seed"
    printf '# Project rules\nrun the tests\n' > AGENTS.md; git add AGENTS.md; git commit -qm agents
    git push -q -f origin HEAD:refs/pull/1/head )
}

@test "review pass sees the review rules; no AGENTS.md is left behind in a repo without one" {
  run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 0 ]
  local seen="$WT/.review-round/agents-seen-review.md"
  grep -q 'Review session rules' "$seen"
  grep -q 'never call the kanban MCP write tools' "$seen"
  grep -q 'Do not write, edit, create or delete files' "$seen"
  [ ! -e "$WT/AGENTS.md" ]
  [[ "$output" == *"stub findings"* ]]
}

@test "a project's own AGENTS.md stays underneath the rules and is restored untouched" {
  add_project_agents
  run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 0 ]
  local seen="$WT/.review-round/agents-seen-review.md"
  grep -q 'Review session rules' "$seen"
  grep -q 'run the tests' "$seen"
  # rules come first, project text after
  [ "$(grep -n 'Review session rules' "$seen" | cut -d: -f1)" -lt "$(grep -n 'run the tests' "$seen" | cut -d: -f1)" ]
  [ "$(cat "$WT/AGENTS.md")" = "$(printf '# Project rules\nrun the tests')" ]
  git -C "$WT" diff --quiet HEAD -- AGENTS.md
}

@test "fix pass sees the fix rules, and the handback diff never mentions AGENTS.md" {
  add_project_agents
  printf 'REVIEW_SANDBOX=-s\nREVIEW_APPROVAL=--x\n' > "$TMPDIR/cfg.env"
  REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$REPO" --harness stub
  [ "$status" -eq 0 ]
  local seen="$WT/.review-round/agents-seen-fix.md"
  grep -q 'Fix session rules' "$seen"
  grep -q 'never call the kanban MCP write tools' "$seen"
  grep -q 'run the tests' "$seen"
  [[ "$output" == *"src.txt"* ]]
  [[ "$output" != *"AGENTS.md"* ]]
  git -C "$WT" diff --quiet HEAD -- AGENTS.md
}

@test "the shipped prompts tell every harness not to file tickets" {
  local d="$BLUEPRINT_ROOT/skills/review-by-harness/prompts"
  grep -q "kanban MCP write tools" "$d/review.md"
  grep -q "kanban MCP write tools" "$d/fix.md"
  grep -q "kanban MCP write tools" "$d/agents-review.md"
  grep -q "kanban MCP write tools" "$d/agents-fix.md"
}

@test "a tracked AGENTS.md symlink is replaced for the run and put back; its target is untouched" {
  ( cd "$TMPDIR/seed"
    printf '# Claude rules\nrun the tests\n' > CLAUDE.md; ln -s CLAUDE.md AGENTS.md
    git add CLAUDE.md AGENTS.md; git commit -qm link; git push -q -f origin HEAD:refs/pull/1/head )
  run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 0 ]
  grep -q 'Review session rules' "$WT/.review-round/agents-seen-review.md"
  grep -q 'run the tests' "$WT/.review-round/agents-seen-review.md"
  [ -L "$WT/AGENTS.md" ]
  [ "$(readlink "$WT/AGENTS.md")" = "CLAUDE.md" ]
  [ "$(cat "$WT/CLAUDE.md")" = "$(printf '# Claude rules\nrun the tests')" ]
  git -C "$WT" diff --quiet HEAD
}

@test "AGENTS.override.md, which codex prefers, gets the rules too and is restored" {
  ( cd "$TMPDIR/seed"
    printf 'override rules\n' > AGENTS.override.md; git add AGENTS.override.md; git commit -qm override
    git push -q -f origin HEAD:refs/pull/1/head )
  printf 'REVIEW_SANDBOX=-s\nREVIEW_APPROVAL=--x\n' > "$TMPDIR/cfg.env"
  REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$REPO" --harness stub
  [ "$status" -eq 0 ]
  grep -q 'Fix session rules' "$WT/.review-round/override-seen-fix.md"
  grep -q 'override rules' "$WT/.review-round/override-seen-fix.md"
  [ "$(cat "$WT/AGENTS.override.md")" = "override rules" ]
  [ ! -e "$WT/AGENTS.md" ]
  git -C "$WT" diff --quiet HEAD -- AGENTS.override.md
}

@test "an edit the fix pass makes to AGENTS.md survives restore and shows in the handback" {
  add_project_agents
  printf 'REVIEW_SANDBOX=-s\nREVIEW_APPROVAL=--x\n' > "$TMPDIR/cfg.env"
  STUB_EDIT_AGENTS=1 REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$REPO" --harness stub
  [ "$status" -eq 0 ]
  grep -q 'also run the linter' "$WT/AGENTS.md"
  if grep -q 'review-by-harness' "$WT/AGENTS.md"; then false; fi
  [[ "$output" == *"+also run the linter"* ]]
  if [[ "$output" == *"review-by-harness:begin"* ]]; then false; fi
}

@test "a failing adapter still leaves the worktree without the rules" {
  add_project_agents
  STUB_FAIL=1 run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -ne 0 ]
  [ "$(cat "$WT/AGENTS.md")" = "$(printf '# Project rules\nrun the tests')" ]
  git -C "$WT" diff --quiet HEAD
}

@test "the Reviewed line is printed after the review pass" {
  run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 0 ]
  grep -qE '^Reviewed: stub @ [0-9a-f]{12}$' <<<"$output"
  [ "$(grep -n '^Reviewed: ' <<<"$output" | cut -d: -f1)" -gt "$(grep -n '^### phase A: review$' <<<"$output" | cut -d: -f1)" ]
}

@test "a failed review prints no Reviewed line" {
  STUB_FAIL=1 run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -ne 0 ]
  [[ "$output" == *'!!! review failed'* ]]
  if grep -q '^Reviewed: ' <<<"$output"; then false; fi
}

@test "every shipped skill counts as managed, so install.sh never reports it as unmanaged" {
  # The 2026-09-08 host install flagged review-by-harness as "not managed by
  # this installer" because MANAGED_SKILLS was a hand-kept list.
  run bash -c '
    SCRIPT_DIR="$1"
    . "$SCRIPT_DIR/lib/provision-managed-files.sh"
    printf "%s\n" "${MANAGED_SKILLS[@]}"
  ' _ "$BLUEPRINT_ROOT"
  [ "$status" -eq 0 ]
  for d in "$BLUEPRINT_ROOT"/skills/*/; do
    grep -qx "$(basename "$d")" <<<"$output"
  done
  grep -qx review-by-harness <<<"$output"
}

@test "auto selects Claude for Codex caller and restores Claude instructions" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/claude.sh"
  ( cd "$TMPDIR/seed"
    printf 'Claude project rules\n' > CLAUDE.md
    git add CLAUDE.md; git commit -qm claude; git push -q -f origin HEAD:refs/pull/1/head )
  run "$SKILL/run.sh" 1 "$REPO" --caller codex --review-only
  [ "$status" -eq 0 ]
  [[ "$output" == *'harness: claude'* ]]
  [ "$(cat "$REPO/.claude/worktrees/review-pr1-claude/CLAUDE.md")" = 'Claude project rules' ]
}

@test "auto selects Codex for Claude caller and explicit reviewer wins" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/codex.sh"
  run "$SKILL/run.sh" 1 "$REPO" --caller claude --review-only
  [ "$status" -eq 0 ]
  [[ "$output" == *'harness: codex'* ]]
  run "$SKILL/run.sh" 1 "$REPO" --caller codex --harness stub --review-only
  [ "$status" -eq 0 ]
  [[ "$output" == *'harness: stub'* ]]
}

@test "review-only detects a reviewer writing instead of claiming no changes" {
  sed -i '/echo "stub findings"/s/echo "stub findings"/echo bad >> "$wt\/src.txt"; echo "stub findings"/' "$SKILL/harnesses/stub.sh"
  run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 1 ]
  [[ "$output" == *'review-only harness changed'* ]]
}

@test "CLI model and effort override shared config and reach both passes" {
  sed -i '/verb="$1"/a printf "%s:%s\\n" "${REVIEW_MODEL:-}" "${REVIEW_EFFORT:-}" >> "$MODEL_LOG"' "$SKILL/harnesses/stub.sh"
  export MODEL_LOG="$TMPDIR/models"
  printf 'REVIEW_MODEL=wrong\nREVIEW_EFFORT=low\nREVIEW_SANDBOX=-s\n' > "$TMPDIR/model.env"
  REVIEW_CONFIG="$TMPDIR/model.env" run "$SKILL/run.sh" 1 "$REPO" --harness stub --model fable --effort high
  [ "$status" -eq 0 ]
  [ "$(cat "$MODEL_LOG")" = "$(printf 'fable:high\nfable:high')" ]
  [[ "$output" == *'requested model: fable   effort: high'* ]]
  [ "$(jq -r .model "$WT/.review-round/run.json")" = fable ]
  [ "$(jq -r .effort "$WT/.review-round/run.json")" = high ]
}

@test "Cursor separate effort is refused instead of ignored" {
  run "$SKILL/run.sh" 1 "$REPO" --harness cursor --model custom --effort high --review-only
  [ "$status" -eq 2 ]
  [[ "$output" == *'Cursor effort is part of its model selector'* ]]
}

@test "review preserves instruction modes and missing or multiple trailing newlines" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/claude.sh"
  for suffix in '' $'\n\n\n'; do
    ( cd "$TMPDIR/seed"
      printf 'project rules%s' "$suffix" > AGENTS.md
      printf 'Claude rules%s' "$suffix" > CLAUDE.md
      chmod +x AGENTS.md CLAUDE.md
      git add AGENTS.md CLAUDE.md; git commit -qm endings
      git push -q -f origin HEAD:refs/pull/1/head )
    run "$SKILL/run.sh" 1 "$REPO" --harness claude --model opus --review-only
    [ "$status" -eq 0 ]
    cmp "$TMPDIR/seed/AGENTS.md" "$REPO/.claude/worktrees/review-pr1-claude/AGENTS.md"
    cmp "$TMPDIR/seed/CLAUDE.md" "$REPO/.claude/worktrees/review-pr1-claude/CLAUDE.md"
    [ -x "$REPO/.claude/worktrees/review-pr1-claude/AGENTS.md" ]
    [ -x "$REPO/.claude/worktrees/review-pr1-claude/CLAUDE.md" ]
  done
}

@test "Claude instruction symlink receives one rules block and is restored" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/claude.sh"
  sed -i '/verb="$1"/a cp "$wt/CLAUDE.md" "$wt/.review-round/claude-seen.md"' "$SKILL/harnesses/claude.sh"
  ( cd "$TMPDIR/seed"
    printf 'project rules\n' > AGENTS.md; ln -s AGENTS.md CLAUDE.md
    git add AGENTS.md CLAUDE.md; git commit -qm claude-link
    git push -q -f origin HEAD:refs/pull/1/head )
  run "$SKILL/run.sh" 1 "$REPO" --harness claude --model opus --review-only
  [ "$status" -eq 0 ]
  local cw="$REPO/.claude/worktrees/review-pr1-claude"
  [ "$(grep -c 'review-by-harness:begin' "$cw/.review-round/claude-seen.md")" -eq 1 ]
  [ "$(readlink "$cw/CLAUDE.md")" = AGENTS.md ]
  git -C "$cw" diff --quiet HEAD
}

@test "PR-controlled scratch paths cannot redirect driver writes" {
  mkdir -p "$TMPDIR/outside"
  printf 'untouched\n' > "$TMPDIR/outside/run.json"
  for shape in symlink dangling directory; do
    ( cd "$TMPDIR/seed"
      git rm -rf --ignore-unmatch .review-round >/dev/null
      case "$shape" in
        symlink) ln -s "$TMPDIR/outside" .review-round ;;
        dangling) ln -s "$TMPDIR/missing-target" .review-round ;;
        directory) mkdir .review-round; ln -s "$TMPDIR/outside/run.json" .review-round/run.json ;;
      esac
      git add .review-round; git commit -qm "$shape scratch path"
      git push -q -f origin HEAD:refs/pull/1/head )
    run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
    [ "$status" -eq 1 ]
    [[ "$output" == *'refusing pre-existing review scratch path'* ]]
    [ "$(cat "$TMPDIR/outside/run.json")" = untouched ]
    [ "$(find "$TMPDIR/outside" -type f | wc -l)" -eq 1 ]
    [ ! -e "$TMPDIR/missing-target" ]
    [ ! -e "$WT/.review-round/agents-seen-review.md" ]
  done
}

@test "termination before or after atomic instruction replacement restores bytes and modes" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/claude.sh"
  ( cd "$TMPDIR/seed"
    printf 'rules without final newline' > AGENTS.md
    chmod +x AGENTS.md
    : > CLAUDE.md
    git add AGENTS.md CLAUDE.md; git commit -qm instructions
    git push -q -f origin HEAD:refs/pull/1/head )
  export REAL_PYTHON
  REAL_PYTHON=$(command -v python3)
  cat > "$TMPDIR/bin/python3" <<'STUB'
#!/usr/bin/env bash
case "${2:-}" in
  *os.replace*)
    if [ "$INTERRUPT_POINT" = after ]; then "$REAL_PYTHON" "$@"; fi
    kill -TERM "$PPID"
    exit 143 ;;
esac
exec "$REAL_PYTHON" "$@"
STUB
  chmod +x "$TMPDIR/bin/python3"
  for point in before after; do
    INTERRUPT_POINT="$point" run "$SKILL/run.sh" 1 "$REPO" --harness claude --model claude-opus-5 --review-only
    [ "$status" -eq 143 ]
    local cw="$REPO/.claude/worktrees/review-pr1-claude"
    cmp "$TMPDIR/seed/AGENTS.md" "$cw/AGENTS.md"
    cmp "$TMPDIR/seed/CLAUDE.md" "$cw/CLAUDE.md"
    [ -x "$cw/AGENTS.md" ]
    git -C "$cw" diff --quiet HEAD
    [ ! -e "$cw/.review-round/agents-seen-review.md" ]
  done
}

@test "instruction directories and escaping or invalid links are refused before injection" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/claude.sh"
  mkdir -p "$TMPDIR/external"
  printf 'outside unchanged\n' > "$TMPDIR/external/rules.md"
  for name in AGENTS.md CLAUDE.md AGENTS.override.md; do
    for shape in directory directory-link file-link dangling cycle; do
      ( cd "$TMPDIR/seed"
        git rm -rf --ignore-unmatch AGENTS.md CLAUDE.md AGENTS.override.md >/dev/null
        case "$shape" in
          directory) mkdir "$name"; echo content > "$name/README.md" ;;
          directory-link) ln -s "$TMPDIR/external" "$name" ;;
          file-link) ln -s "$TMPDIR/external/rules.md" "$name" ;;
          dangling) ln -s missing-target "$name" ;;
          cycle) ln -s "$name" "$name" ;;
        esac
        git add "$name"; git commit -qm "$name $shape"
        git push -q -f origin HEAD:refs/pull/1/head )
      run "$SKILL/run.sh" 1 "$REPO" --harness claude --model claude-opus-5 --review-only
      # Print the case and run.sh's own output on failure: this assertion has
      # flaked once under the parallel suite without a reproducible cause.
      [ "$status" -ne 0 ] && [[ "$output" == *"refusing unsafe instruction path $name"* ]] \
        || { echo "case $name/$shape: status=$status output=$output"; false; }
      local cw="$REPO/.claude/worktrees/review-pr1-claude"
      git -C "$cw" diff --quiet HEAD
      [ ! -e "$cw/.review-round/AGENTS.md.kind" ]
      [ ! -e "$cw/.review-round/agents-seen-review.md" ]
      [ "$(cat "$TMPDIR/external/rules.md")" = 'outside unchanged' ]
      [ "$(find "$TMPDIR/external" -type f | wc -l)" -eq 1 ]
    done
  done
}

@test "unsafe harness changes are reported while other instruction files are restored" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/claude.sh"
  sed -i '/verb="$1"/a if [ "$verb" = "$UNSAFE_PHASE" ]; then rm -f "$wt/AGENTS.md"; ln -s "$OUTSIDE_RULES" "$wt/AGENTS.md"; fi' "$SKILL/harnesses/claude.sh"
  export OUTSIDE_RULES="$TMPDIR/outside-rules"
  printf 'outside unchanged\n' > "$OUTSIDE_RULES"
  ( cd "$TMPDIR/seed"
    printf 'project rules\n' > AGENTS.md
    printf 'Claude rules\n\n' > CLAUDE.md; chmod +x CLAUDE.md
    git add AGENTS.md CLAUDE.md; git commit -qm instructions
    git push -q -f origin HEAD:refs/pull/1/head )
  printf 'REVIEW_SANDBOX=-s\n' > "$TMPDIR/cfg.env"
  for phase in review fix; do
    local args=()
    [ "$phase" != review ] || args+=(--review-only)
    UNSAFE_PHASE="$phase" REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$REPO" --harness claude --model claude-opus-5 "${args[@]}"
    [ "$status" -eq 1 ]
    if [ "$phase" = review ]; then
      [[ "$output" == *'review-only harness changed the worktree'* ]]
    else
      [[ "$output" == *'unsafe instruction changes; inspect the handback'* ]]
    fi
    local cw="$REPO/.claude/worktrees/review-pr1-claude"
    cmp "$TMPDIR/seed/CLAUDE.md" "$cw/CLAUDE.md"
    [ -x "$cw/CLAUDE.md" ]
    [ "$(cat "$OUTSIDE_RULES")" = 'outside unchanged' ]
    [ -L "$cw/AGENTS.md" ]
  done
}

@test "codex sandbox probe uses bwrap, other harnesses keep unshare" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/codex.sh"
  mkdir -p "$TMPDIR/bin"
  printf '#!/bin/sh\nexit 0\n' > "$TMPDIR/bin/bwrap"
  printf '#!/bin/sh\nexit 1\n' > "$TMPDIR/bin/unshare"
  chmod +x "$TMPDIR/bin/bwrap" "$TMPDIR/bin/unshare"
  PATH="$TMPDIR/bin:$PATH" run "$SKILL/run.sh" 1 "$REPO" --harness codex --review-only
  [ "$status" -eq 0 ]
  [[ "$output" == *'sandbox: harness-native'* ]]
  PATH="$TMPDIR/bin:$PATH" run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 0 ]
  [[ "$output" == *'sandbox: UNAVAILABLE for stub'* ]]
  printf '#!/bin/sh\nexit 1\n' > "$TMPDIR/bin/bwrap"
  PATH="$TMPDIR/bin:$PATH" run "$SKILL/run.sh" 1 "$REPO" --harness codex --review-only
  [ "$status" -eq 0 ]
  [[ "$output" == *'sandbox: UNAVAILABLE for codex'* ]]
}

# agy_stub: a recording agy on PATH, so the real antigravity adapter runs.
agy_stub() {
  export AGY_LOG="$TMPDIR/agy-args"
  cat > "$TMPDIR/bin/agy" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" >> "$AGY_LOG"
echo "agy findings"
STUB
  chmod +x "$TMPDIR/bin/agy"
}

@test "Antigravity without --review-only is refused before any worktree exists" {
  agy_stub
  run "$SKILL/run.sh" 1 "$REPO" --harness antigravity --model gemini-4-neon --effort high
  [ "$status" -eq 2 ]
  [[ "$output" == *'Antigravity is review-only; pass --review-only.'* ]]
  [ ! -e "$REPO/.claude/worktrees/review-pr1-antigravity" ]
  [ ! -e "$AGY_LOG" ]
}

@test "Antigravity default review-only run records gemini-4-neon at high" {
  agy_stub
  run "$SKILL/run.sh" 1 "$REPO" --harness antigravity --review-only
  [ "$status" -eq 0 ]
  [[ "$output" == *'agy findings'* ]]
  [[ "$output" == *'requested model: gemini-4-neon   effort: high'* ]]
  grep -qE '^Reviewed: antigravity gemini-4-neon @ [0-9a-f]{12,}$' <<<"$output"
  [[ "$output" == *'sandbox: none (agy plan mode'* ]]
  if [[ "$output" == *'sandbox: harness-native'* ]]; then false; fi
  local aw="$REPO/.claude/worktrees/review-pr1-antigravity"
  [ "$(jq -r .model "$aw/.review-round/run.json")" = gemini-4-neon ]
  [ "$(jq -r .effort "$aw/.review-round/run.json")" = high ]
  grep -qx high "$AGY_LOG"
}

@test "Antigravity ignores an effort from shared config" {
  agy_stub
  printf 'REVIEW_EFFORT=max\n' > "$TMPDIR/cfg.env"
  local aw="$REPO/.claude/worktrees/review-pr1-antigravity"
  REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$REPO" --harness antigravity --review-only
  [ "$status" -eq 0 ]
  [ "$(jq -r .effort "$aw/.review-round/run.json")" = high ]
  if grep -qx max "$AGY_LOG"; then false; fi
  : > "$AGY_LOG"
  REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$REPO" --harness antigravity --model gemini-4-neon-xhigh --review-only
  [ "$status" -eq 0 ]
  [ "$(jq -r .model "$aw/.review-round/run.json")" = gemini-4-neon-xhigh ]
  [ "$(jq -r .effort "$aw/.review-round/run.json")" = model-defined ]
  if grep -qx -- --effort "$AGY_LOG"; then false; fi
  grep -qx gemini-4-neon-xhigh "$AGY_LOG"
}

# push_pr: replace the PR head with the seed repo's current commit.
push_pr() { git -C "$TMPDIR/seed" push -q -f origin HEAD:refs/pull/1/head; }

@test "auto picks claude for a Codex caller that inherited CLAUDECODE" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/claude.sh"
  CODEX_THREAD_ID=t CLAUDECODE=1 run "$SKILL/run.sh" 1 "$REPO" --review-only
  [ "$status" -eq 0 ]
  [[ "$output" == *'### harness: claude '* ]]
}

@test "PR metadata is read from the repository behind origin, not gh's default" {
  cat > "$TMPDIR/bin/gh" <<'GH'
#!/bin/sh
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  *baseRefName*) echo main ;;
  *headRefName*) echo feat ;;
  *title*)       echo "stub pr" ;;
  *state*)       echo OPEN ;;
esac
GH
  export GH_LOG="$TMPDIR/gh-log"
  REVIEW_GH_REPO=owner/repo run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 0 ]
  [ "$(grep -c . "$GH_LOG")" -ge 3 ]
  [ "$(grep -c -- '--repo github.com/owner/repo' "$GH_LOG")" = "$(grep -c . "$GH_LOG")" ]
  : > "$GH_LOG"
  REVIEW_GH_REPO=ghe.example.com/owner/repo run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 0 ]
  [ "$(grep -c -- '--repo ghe.example.com/owner/repo' "$GH_LOG")" = "$(grep -c . "$GH_LOG")" ]
}

@test "a PR's own git hooks do not run during a review or its cleanup" {
  git -C "$REPO" config core.hooksPath .githooks
  ( cd "$TMPDIR/seed"
    mkdir .githooks
    for h in post-checkout post-index-change; do
      printf '#!/bin/sh\necho %s >> "%s"\n' "$h" "$TMPDIR/hook-ran" > ".githooks/$h"
      chmod +x ".githooks/$h"
    done
    printf 'project rules\n' > CLAUDE.md; ln -s CLAUDE.md AGENTS.md
    git add .githooks CLAUDE.md AGENTS.md; git commit -qm hook )
  push_pr
  run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 0 ]
  [ -L "$WT/AGENTS.md" ]
  [ ! -e "$TMPDIR/hook-ran" ]
  run "$SKILL/cleanup.sh" 1 "$REPO" --harness stub --discard
  [ ! -e "$WT" ]
  [ ! -e "$TMPDIR/hook-ran" ]
}

@test "a PR that un-ignores the scratch directory does not make a clean review fail" {
  ( cd "$TMPDIR/seed"; printf '!/.review-round/\n!/.review-round/**\n' > .gitignore
    git add .gitignore; git commit -qm unignore )
  push_pr
  run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 0 ]
  [[ "$output" == *'verified worktree unchanged'* ]]
}

@test "a review branch checked out in another worktree is not moved" {
  git -C "$REPO" fetch -q origin refs/pull/1/head
  git -C "$REPO" worktree add -q -b review-pr1-stub "$TMPDIR/elsewhere" FETCH_HEAD
  local before; before=$(git -C "$TMPDIR/elsewhere" rev-parse HEAD)
  ( cd "$TMPDIR/seed"; echo more >> src.txt; git commit -qam more )
  push_pr
  run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 1 ]
  [[ "$output" == *"already under review with stub in $TMPDIR/elsewhere"* ]]
  [[ "$output" == *"cleanup.sh 1 \"$REPO\" --harness stub"* ]]
  [ "$(git -C "$TMPDIR/elsewhere" rev-parse HEAD)" = "$before" ]
  [ ! -e "$WT" ]
  # Refused before the shared PR ref was moved to the new head.
  [ "$(git -C "$REPO" rev-parse --verify -q refs/review-by-harness/pr1 || echo none)" = none ]
}

@test "a review that writes an ignored file is caught, and no fix pass follows" {
  ( cd "$TMPDIR/seed"; echo 'junk.txt' > .gitignore; git add .gitignore; git commit -qm ignore )
  push_pr
  sed -i '/echo "stub findings"/s/echo "stub findings"/echo x > "$wt\/junk.txt"; echo "stub findings"/' "$SKILL/harnesses/stub.sh"
  run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only
  [ "$status" -eq 1 ]
  [[ "$output" == *'review-only harness changed the worktree'* ]]
  [[ "$output" == *'junk.txt'* ]]
  printf 'REVIEW_SANDBOX=-s\n' > "$TMPDIR/cfg.env"
  REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$REPO" --harness stub
  [ "$status" -eq 1 ]
  [[ "$output" == *'refusing the fix pass'* ]]
  [ ! -e "$WT/.review-round/fix-started" ]
}

@test "Cursor fix pass is refused when the checkout has Cursor or Claude hook configuration" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/cursor.sh"
  local cw="$REPO/.claude/worktrees/review-pr1-cursor" path
  printf 'REVIEW_APPROVAL=--force\n' > "$TMPDIR/cfg.env"
  for path in .cursor/hooks.json .Cursor/mcp.json .claude/settings.json .claude/settings.local.json; do
    ( cd "$TMPDIR/seed"
      git reset -q --hard origin/main; echo change >> src.txt
      mkdir -p "$(dirname "$path")"; echo '{}' > "$path"
      git add -A -f; git commit -qm config )
    push_pr
    REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$REPO" --harness cursor
    [ "$status" -eq 1 ]
    [[ "$output" == *'refusing the Cursor fix pass'* ]]
    [[ "$output" == *"!!!   ${path%%/*}"* ]]
    [ ! -e "$cw/.review-round/review.md" ]
    REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$REPO" --harness cursor --review-only
    [ "$status" -eq 0 ]
  done
}

@test "Cursor fix pass is refused for a symlinked .claude and in a path with pattern characters" {
  local odd="$TMPDIR/work[1]"
  git clone -q "$TMPDIR/origin.git" "$odd"
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/cursor.sh"
  printf 'REVIEW_APPROVAL=--force\n' > "$TMPDIR/cfg.env"
  ( cd "$TMPDIR/seed"
    mkdir hooks; echo '{}' > hooks/settings.json; ln -s hooks .claude
    git add hooks .claude; git commit -qm 'symlinked config' )
  push_pr
  REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$odd" --harness cursor
  [ "$status" -eq 1 ]
  [[ "$output" == *'refusing the Cursor fix pass'* ]]
  [[ "$output" == *'!!!   .claude/settings.json'* ]]
}

@test "Cursor fix pass is refused for configuration the PR did not change" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/cursor.sh"
  printf 'REVIEW_APPROVAL=--force\n' > "$TMPDIR/cfg.env"
  ( cd "$TMPDIR/seed"
    git switch -q main; mkdir .cursor; echo '{}' > .cursor/hooks.json
    git add .cursor; git commit -qm 'base has hooks'; git push -q origin main
    git switch -q feat; git rebase -q main )
  push_pr
  REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$REPO" --harness cursor
  [ "$status" -eq 1 ]
  [[ "$output" == *'refusing the Cursor fix pass'* ]]
}

@test "Cursor fix pass still runs when the checkout has no such configuration" {
  cp "$SKILL/harnesses/stub.sh" "$SKILL/harnesses/cursor.sh"
  printf 'REVIEW_APPROVAL=--force\n' > "$TMPDIR/cfg.env"
  REVIEW_CONFIG="$TMPDIR/cfg.env" run "$SKILL/run.sh" 1 "$REPO" --harness cursor
  [ "$status" -eq 0 ]
  [[ "$output" == *'stub fix report'* ]]
}

@test "a --model that is not a model id is refused before any worktree exists" {
  run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only \
    --model '{ "entry": "claude", "model": "gpt-6.2-sol" }'
  [ "$status" -eq 2 ]
  [[ "$output" == *'--model is not a model id'* ]]
  [[ "$output" == *'--review-args'* ]]
  [ ! -e "$WT" ]
  run "$SKILL/run.sh" 1 "$REPO" --harness stub --review-only --model 'claude-opus-5-5[effort=high,fast=false]'
  [ "$status" -eq 0 ]
}
