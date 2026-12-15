#!/usr/bin/env bats
setup() {
  : "${BLUEPRINT_ROOT:?run via tests/bats/run.sh}"
  TEST_DIR=$(mktemp -d)
  export HOME="$TEST_DIR/home"; mkdir -p "$HOME"
  REPO="$TEST_DIR/repo"; git init -q -b main "$REPO"
  git -C "$REPO" -c user.name=t -c user.email=t@t commit --allow-empty -qm base
  HELPER="$BLUEPRINT_ROOT/bin/aicoding-worktree"
  cd "$REPO"
}
teardown() { cd /; rm -rf "$TEST_DIR"; }
@test "branch worktree preserves dirty shared checkout and ignores only worktree directory" {
  echo keep > mine.txt
  run "$HELPER" feat/test
  [ "$status" -eq 0 ]
  [ "$(git branch --show-current)" = main ]
  [ "$(cat mine.txt)" = keep ]
  [ "$(git -C .claude/worktrees/feat/test branch --show-current)" = feat/test ]
  [ "$(git status --short)" = '?? mine.txt' ]
}
@test "already linked worktree is reused for the same branch and refuses a different branch" {
  "$HELPER" feat/test
  cd .claude/worktrees/feat/test
  run "$HELPER" feat/test
  [ "$status" -eq 0 ]
  [ "$output" = "$PWD" ]
  run "$HELPER" feat/other
  [ "$status" -eq 1 ]
  [ "$(git branch --show-current)" = feat/test ]
}
@test "existing path and invalid branch never overwrite files" {
  mkdir -p .claude/worktrees/taken; echo keep > .claude/worktrees/taken/file
  run "$HELPER" taken
  [ "$status" -eq 1 ]
  [ "$(cat .claude/worktrees/taken/file)" = keep ]
  run "$HELPER" ../escape
  [ "$status" -ne 0 ]
}
@test "explicit base is honored and missing base is an error" {
  first=$(git rev-parse HEAD)
  git -c user.name=t -c user.email=t@t commit --allow-empty -qm second
  run "$HELPER" old "$first"
  [ "$status" -eq 0 ]
  [ "$(git -C .claude/worktrees/old rev-parse HEAD)" = "$first" ]
  run "$HELPER" bad no-such-ref
  [ "$status" -ne 0 ]
}

# --done helpers: a bare origin, and a gh stub that reports $GH_MERGED as a merged PR head.
with_origin() {
  git init -q --bare "$TEST_DIR/origin.git"
  git remote add origin "$TEST_DIR/origin.git"
  git push -q origin main
  git remote set-head origin main
  printf 'out/\n' >> .git/info/exclude
  mkdir -p "$TEST_DIR/bin"
  printf '#!/bin/sh\n[ -n "$GH_MERGED" ] && echo "$GH_MERGED"\nexit 0\n' > "$TEST_DIR/bin/gh"
  chmod +x "$TEST_DIR/bin/gh"
  export PATH="$TEST_DIR/bin:$PATH" GH_MERGED=
}
work_in() {
  "$HELPER" "$1" origin/main >/dev/null 2>&1
  git -C ".claude/worktrees/$1" -c user.name=t -c user.email=t@t commit --allow-empty -qm "$1"
}

@test "done: a merged worktree goes, with its branch, and its out/ files land in the primary out/" {
  with_origin
  work_in feat/a
  git push -q origin feat/a:main
  mkdir -p .claude/worktrees/feat/a/out/r; echo report > .claude/worktrees/feat/a/out/r/x.txt
  cd .claude/worktrees/feat/a
  run "$HELPER" --done
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "$REPO" ]
  cd "$REPO"
  [ ! -e .claude/worktrees/feat/a ]
  if git rev-parse -q --verify refs/heads/feat/a; then false; fi
  [ "$(cat out/r/x.txt)" = report ]
}

@test "done: refuses a dirty, unmerged, out/-conflicting or occupied worktree and removes nothing" {
  with_origin
  work_in feat/b
  wt="$REPO/.claude/worktrees/feat/b"
  run "$HELPER" --done "$wt"
  [ "$status" -eq 1 ]; [[ "$output" == *'neither in origin/main nor the head of a merged PR'* ]]
  export GH_MERGED=$(git -C "$wt" rev-parse HEAD)
  echo wip > "$wt/new.txt"
  run "$HELPER" --done "$wt"
  [ "$status" -eq 1 ]; [[ "$output" == *'uncommitted or untracked'* ]]
  rm "$wt/new.txt"
  mkdir -p out "$wt/out"; echo mine > out/x.txt; echo theirs > "$wt/out/x.txt"
  run "$HELPER" --done "$wt"
  [ "$status" -eq 1 ]; [[ "$output" == *'out/x.txt'* ]]
  [ "$(cat out/x.txt)" = mine ]
  rm "$wt/out/x.txt"
  mkdir -p "$HOME/.claude/sessions"
  jq -n --argjson pid $$ --arg cwd "$wt" '{pid:$pid,sessionId:"other",cwd:$cwd,name:"peer"}' > "$HOME/.claude/sessions/1.json"
  run "$HELPER" --done "$wt"
  [ "$status" -eq 1 ]; [[ "$output" == *'another live session'*peer* ]]
  [ -d "$wt" ]
  rm "$HOME/.claude/sessions/1.json"
  # Squash-merged: not an ancestor of main, but gh reports it as a merged PR head.
  run "$HELPER" --done "$wt"
  [ "$status" -eq 0 ]
  [ ! -e "$wt" ]
}
