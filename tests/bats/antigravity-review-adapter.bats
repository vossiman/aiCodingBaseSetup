#!/usr/bin/env bats
# skills/review-by-harness/harnesses/antigravity.sh against a recording agy
# stub. The real agy CLI is never called.

setup() {
  : "${BLUEPRINT_ROOT:?run via tests/bats/run.sh}"
  TEST_DIR=$(mktemp -d)
  export HOME="$TEST_DIR/home" LOG="$TEST_DIR/args" ENVLOG="$TEST_DIR/env"
  mkdir -p "$HOME" "$TEST_DIR/bin" "$TEST_DIR/repo/.review-round"
  export PATH="$TEST_DIR/bin:$PATH"
  cat > "$TEST_DIR/bin/agy" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" > "$LOG"
pwd > "$LOG.cwd"
printf '%s\n' "${MEMORY_HINT:-unset}" > "$ENVLOG"
eval "last=\${$#}"; eval "penult=\${$(($# - 1))}"
printf '%s' "$last" > "$LOG.last"; printf '%s' "$penult" > "$LOG.penult"
if [ -n "${AGY_SILENT:-}" ]; then
  echo 'jetski: no output produced' >&2
  [ "$AGY_SILENT" != blank ] || printf '\n \n'
  exit 0
fi
echo 'Adapter report'
STUB
  chmod +x "$TEST_DIR/bin/agy"
  git init -q "$TEST_DIR/repo"
  git -C "$TEST_DIR/repo" -c user.name=t -c user.email=t@t commit --allow-empty -qm base
  echo change > "$TEST_DIR/repo/src.txt"
  git -C "$TEST_DIR/repo" add src.txt
  git -C "$TEST_DIR/repo" -c user.name=t -c user.email=t@t commit -qm change
  ADAPTER="$BLUEPRINT_ROOT/skills/review-by-harness/harnesses/antigravity.sh"
  OUT="$TEST_DIR/repo/.review-round"
  unset REVIEW_MODEL REVIEW_EFFORT MEMORY_HINT AGY_SILENT
}
teardown() { rm -rf "$TEST_DIR"; }

@test "antigravity review runs plan mode with the prompt as the value of -p, last" {
  run "$ADAPTER" review "$TEST_DIR/repo" HEAD~1 "$OUT"
  [ "$status" -eq 0 ]
  mapfile -t args < "$LOG"
  [ "${args[0]}" = --model ]
  [ "${args[1]}" = gemini-4-neon ]
  [ "${args[2]}" = --effort ]
  [ "${args[3]}" = high ]
  grep -qx -- '--mode' "$LOG"
  grep -qx plan "$LOG"
  grep -qx -- '--output-format' "$LOG"
  grep -qx text "$LOG"
  [ "$(cat "$LOG.penult")" = -p ]
  grep -qF "$OUT/diff.patch" "$LOG.last"
  grep -qF "$OUT/files.txt" "$LOG.last"
  grep -q 'never call the kanban MCP write tools' "$LOG.last"
  grep -qx src.txt "$OUT/files.txt"
  grep -qF "$(head -n 1 "$BLUEPRINT_ROOT/skills/review-by-harness/prompts/review.md")" "$LOG.last"
  grep -q '+change' "$OUT/diff.patch"
  [ "$(cat "$OUT/review.md")" = 'Adapter report' ]
}

@test "antigravity selector with the effort in its name passes no --effort" {
  REVIEW_MODEL=gemini-4-neon-xhigh run "$ADAPTER" review "$TEST_DIR/repo" HEAD~1 "$OUT"
  [ "$status" -eq 0 ]
  grep -qx gemini-4-neon-xhigh "$LOG"
  if grep -qx -- '--effort' "$LOG"; then false; fi
}

@test "antigravity explicit model and effort are both passed" {
  REVIEW_MODEL=gemini-4-hydrogen REVIEW_EFFORT=xhigh run "$ADAPTER" review "$TEST_DIR/repo" HEAD~1 "$OUT"
  [ "$status" -eq 0 ]
  grep -qx gemini-4-hydrogen "$LOG"
  grep -qx xhigh "$LOG"
}

@test "antigravity empty output after a zero exit fails the review" {
  AGY_SILENT=1 run "$ADAPTER" review "$TEST_DIR/repo" HEAD~1 "$OUT"
  [ "$status" -ne 0 ]
  grep -q 'jetski: no output produced' "$OUT/review.err"
  grep -q 'agy printed no review' "$OUT/review.err"
}

@test "antigravity whitespace-only output fails the review" {
  AGY_SILENT=blank run "$ADAPTER" review "$TEST_DIR/repo" HEAD~1 "$OUT"
  [ "$status" -ne 0 ]
  grep -q 'agy printed no review' "$OUT/review.err"
}

@test "antigravity fix is refused without calling agy" {
  run "$ADAPTER" fix "$TEST_DIR/repo" "$OUT"
  [ "$status" -ne 0 ]
  [[ "$output" == *'Antigravity is review-only'* ]]
  [ ! -e "$LOG" ]
}

@test "antigravity unknown verb exits 2" {
  run "$ADAPTER" frobnicate "$TEST_DIR/repo" "$OUT"
  [ "$status" -eq 2 ]
  [ ! -e "$LOG" ]
}

@test "antigravity reviewer launches with MEMORY_HINT=off" {
  run "$ADAPTER" review "$TEST_DIR/repo" HEAD~1 "$OUT"
  [ "$status" -eq 0 ]
  [ "$(cat "$ENVLOG")" = off ]
}


@test "antigravity review starts outside the PR checkout and removes its directory" {
  run "$ADAPTER" review "$TEST_DIR/repo" HEAD~1 "$OUT"
  [ "$status" -eq 0 ]
  local cwd; cwd=$(cat "$LOG.cwd")
  [ -n "$cwd" ]
  [[ "$cwd" != "$TEST_DIR/repo"* ]]
  [ ! -e "$cwd" ]
}

@test "antigravity review allows reads of the checkout and reports, and denies the rest" {
  run "$ADAPTER" review "$TEST_DIR/repo" HEAD~1 "$OUT"
  [ "$status" -eq 0 ]
  local settings; settings=$(grep -A1 -x -- '--settings' "$LOG" | tail -n 1)
  jq -e --arg wt "$TEST_DIR/repo" --arg out "$OUT" '
    .permissions.allow == ["read_file(\($wt))", "read_file(\($out))"]
    and (.permissions.deny | sort) == ["command(*)", "execute_url(*)", "mcp(*)", "read_url(*)", "write_file(*)"]
  ' <<<"$settings"
}

@test "antigravity review resolves a relative output directory from the worktree" {
  cd "$TEST_DIR"
  run "$ADAPTER" review "$TEST_DIR/repo" HEAD~1 .review-round
  [ "$status" -eq 0 ]
  [ "$(cat "$OUT/review.md")" = 'Adapter report' ]
  [ ! -e "$TEST_DIR/.review-round" ]
  grep -q 'CLAUDE.md' "$LOG.last"
}
