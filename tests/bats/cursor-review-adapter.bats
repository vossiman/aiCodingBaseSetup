#!/usr/bin/env bats
# skills/review-by-harness/harnesses/cursor.sh against a recording
# cursor-agent stub. The real cursor-agent CLI is never called.

setup() {
  : "${BLUEPRINT_ROOT:?run via tests/bats/run.sh}"
  TEST_DIR=$(mktemp -d)
  export HOME="$TEST_DIR/home" LOG="$TEST_DIR/args"
  mkdir -p "$HOME" "$TEST_DIR/bin" "$TEST_DIR/repo/.review-round"
  export PATH="$TEST_DIR/bin:$PATH"
  cat > "$TEST_DIR/bin/cursor-agent" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" > "$LOG"
pwd > "$LOG.cwd"
eval "last=\${$#}"
printf '%s' "$last" > "$LOG.last"
echo 'Adapter report'
STUB
  chmod +x "$TEST_DIR/bin/cursor-agent"
  git init -q "$TEST_DIR/repo"
  git -C "$TEST_DIR/repo" -c user.name=t -c user.email=t@t commit --allow-empty -qm base
  echo change > "$TEST_DIR/repo/src.txt"
  git -C "$TEST_DIR/repo" add src.txt
  git -C "$TEST_DIR/repo" -c user.name=t -c user.email=t@t commit -qm change
  ADAPTER="$BLUEPRINT_ROOT/skills/review-by-harness/harnesses/cursor.sh"
  OUT="$TEST_DIR/repo/.review-round"
  unset REVIEW_MODEL REVIEW_EFFORT REVIEW_APPROVAL
}
teardown() { rm -rf "$TEST_DIR"; }

@test "cursor review starts outside the PR checkout and removes its directory" {
  run "$ADAPTER" review "$TEST_DIR/repo" HEAD~1 "$OUT"
  [ "$status" -eq 0 ]
  local cwd; cwd=$(cat "$LOG.cwd")
  [ -n "$cwd" ]
  [[ "$cwd" != "$TEST_DIR/repo"* ]]
  [ ! -e "$cwd" ]
  [ "$(cat "$OUT/review.md")" = 'Adapter report' ]
}

@test "cursor review is read-only and names the checkout and diff by absolute path" {
  run "$ADAPTER" review "$TEST_DIR/repo" HEAD~1 "$OUT"
  [ "$status" -eq 0 ]
  [ "$(grep -A1 -x -- --mode "$LOG" | tail -n 1)" = ask ]
  grep -qF "$TEST_DIR/repo (base: HEAD~1)" "$LOG.last"
  grep -qF "$OUT/diff.patch" "$LOG.last"
  grep -q 'never call the kanban MCP write tools' "$LOG.last"
  grep -qF "$(head -n 1 "$BLUEPRINT_ROOT/skills/review-by-harness/prompts/review.md")" "$LOG.last"
  grep -q '+change' "$OUT/diff.patch"
}

@test "cursor fix still runs inside the worktree" {
  REVIEW_APPROVAL=--force run "$ADAPTER" fix "$TEST_DIR/repo" "$OUT"
  [ "$status" -eq 0 ]
  [ "$(cat "$LOG.cwd")" = "$(cd "$TEST_DIR/repo" && pwd)" ]
  grep -qx -- --force "$LOG"
}
