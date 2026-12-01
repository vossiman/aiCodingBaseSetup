#!/usr/bin/env bats
# skills/review-by-harness/harnesses/cursor.sh against a recording
# cursor-agent stub. The real cursor-agent CLI is never called.

setup() {
  : "${BLUEPRINT_ROOT:?run via tests/bats/run.sh}"
  TEST_DIR=$(mktemp -d)
  export HOME="$TEST_DIR/home" LOG="$TEST_DIR/args"
  mkdir -p "$HOME" "$TEST_DIR/bin"
  export PATH="$TEST_DIR/bin:$PATH"
  cat > "$TEST_DIR/bin/cursor-agent" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" > "$LOG"
pwd > "$LOG.cwd"
find . -name .git -prune -o -print | sort > "$LOG.tree"
cat diff.patch > "$LOG.diff" 2>/dev/null
eval "last=\${$#}"
printf '%s' "$last" > "$LOG.last"
echo 'Adapter report'
STUB
  chmod +x "$TEST_DIR/bin/cursor-agent"
  REPO="$TEST_DIR/repo"
  git init -q "$REPO"
  git -C "$REPO" -c user.name=t -c user.email=t@t commit --allow-empty -qm base
  mkdir -p "$REPO/.cursor" "$REPO/sub/.cursor" "$REPO/.review-round"
  echo change > "$REPO/src.txt"
  echo '{"version":1,"hooks":{}}' > "$REPO/.cursor/hooks.json"
  echo nested > "$REPO/sub/.cursor/rules.md"
  echo keep > "$REPO/sub/kept.txt"
  git -C "$REPO" add src.txt .cursor sub
  git -C "$REPO" -c user.name=t -c user.email=t@t commit -qm change
  echo 'session rules' > "$REPO/AGENTS.md"
  echo '.review-round/' > "$REPO/.git/info/exclude"
  ADAPTER="$BLUEPRINT_ROOT/skills/review-by-harness/harnesses/cursor.sh"
  OUT="$REPO/.review-round"
  unset REVIEW_MODEL REVIEW_EFFORT REVIEW_APPROVAL
}
teardown() { rm -rf "$TEST_DIR"; }

@test "cursor review runs in a temporary workspace and removes it" {
  run "$ADAPTER" review "$REPO" HEAD~1 "$OUT"
  [ "$status" -eq 0 ]
  local cwd; cwd=$(cat "$LOG.cwd")
  [ -n "$cwd" ]
  [[ "$cwd" != "$REPO"* ]]
  [ ! -e "$cwd" ]
  [ "$(cat "$OUT/review.md")" = 'Adapter report' ]
}

@test "cursor workspace root holds only the diff and a nested copy of tracked files" {
  mkdir "$REPO/.Cursor"; echo x > "$REPO/.Cursor/hooks.json"
  git -C "$REPO" add .Cursor
  git -C "$REPO" -c user.name=t -c user.email=t@t commit -qm case
  run "$ADAPTER" review "$REPO" HEAD~2 "$OUT"
  [ "$status" -eq 0 ]
  [ "$(grep -c -E '^\./[^/]+$' "$LOG.tree")" -eq 2 ]
  grep -qx ./checkout "$LOG.tree"
  grep -qx ./diff.patch "$LOG.tree"
  grep -qx ./checkout/src.txt "$LOG.tree"
  grep -qx ./checkout/sub/kept.txt "$LOG.tree"
  if grep -qi '\.cursor' "$LOG.tree"; then false; fi
  if grep -q 'review-round' "$LOG.tree"; then false; fi
  [ -e "$REPO/.cursor/hooks.json" ]
}

@test "cursor review is read-only, carries the session rules and points at the copy" {
  run "$ADAPTER" review "$REPO" HEAD~1 "$OUT"
  [ "$status" -eq 0 ]
  [ "$(grep -A1 -x -- --mode "$LOG" | tail -n 1)" = ask ]
  grep -q 'diff.patch (base: HEAD~1)' "$LOG.last"
  grep -q 'checkout/' "$LOG.last"
  grep -q 'never call the kanban MCP write tools' "$LOG.last"
  grep -qF "$(head -n 1 "$BLUEPRINT_ROOT/skills/review-by-harness/prompts/review.md")" "$LOG.last"
  grep -q '+change' "$LOG.diff"
  grep -q '+change' "$OUT/diff.patch"
}

@test "cursor review resolves a relative output directory from the worktree" {
  cd "$TEST_DIR"
  run "$ADAPTER" review "$REPO" HEAD~1 .review-round
  [ "$status" -eq 0 ]
  [ "$(cat "$REPO/.review-round/review.md")" = 'Adapter report' ]
  [ ! -e "$TEST_DIR/.review-round" ]
}

@test "cursor fix still runs inside the worktree" {
  REVIEW_APPROVAL=--force run "$ADAPTER" fix "$REPO" "$OUT"
  [ "$status" -eq 0 ]
  [ "$(cat "$LOG.cwd")" = "$(cd "$REPO" && pwd)" ]
  grep -qx -- --force "$LOG"
}
