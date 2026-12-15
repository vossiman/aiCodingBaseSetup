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

# --done helpers: a bare origin that answers as github.com/o/r, and a gh stub
# that reports $GH_MERGED as a merged PR head only when asked about o/r.
with_origin() {
  git init -q --bare "$TEST_DIR/origin.git"
  git config url."$TEST_DIR/origin.git".insteadOf https://github.com/o/r
  git remote add origin https://github.com/o/r
  git push -q origin main
  git remote set-head origin main
  mkdir -p "$TEST_DIR/bin"
  printf '#!/bin/sh\ncase "$*" in *"--repo github.com/o/r "*) [ -n "$GH_MERGED" ] && echo "$GH_MERGED";; esac\nexit 0\n' > "$TEST_DIR/bin/gh"
  chmod +x "$TEST_DIR/bin/gh"
  export PATH="$TEST_DIR/bin:$PATH" GH_MERGED= AICODINGSETUP_SKIP_NETWORK= CODEX_THREAD_ID= CLAUDE_CODE_SESSION_ID=me
}
work_in() {
  "$HELPER" "$1" origin/main >/dev/null 2>&1
  git -C ".claude/worktrees/$1" -c user.name=t -c user.email=t@t commit --allow-empty -qm "$1"
}

@test "done: a merged worktree goes, with its branch, and its untracked out/ files land in the primary out/, ignored build output goes" {
  with_origin
  work_in feat/a
  git push -q origin feat/a:main
  mkdir -p .claude/worktrees/feat/a/out/r; echo report > .claude/worktrees/feat/a/out/r/x.txt
  printf 'build/\n' >> .git/info/exclude; mkdir -p .claude/worktrees/feat/a/build/c; echo o > .claude/worktrees/feat/a/build/c/x.o
  cd .claude/worktrees/feat/a
  run "$HELPER" --done
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "$REPO" ]
  cd "$REPO"
  [ ! -e .claude/worktrees/feat/a ]
  if git rev-parse -q --verify refs/heads/feat/a; then false; fi
  [ "$(cat out/r/x.txt)" = report ]
}

@test "done: refuses a dirty, hidden-edit, unmerged, ignored-file, out/-conflicting, nested or occupied worktree and removes nothing" {
  with_origin
  work_in feat/b
  wt="$REPO/.claude/worktrees/feat/b"
  echo a > "$wt/t"; git -C "$wt" add t; git -C "$wt" -c user.name=t -c user.email=t@t commit -qm t
  git -C "$wt" update-index --assume-unchanged t; echo edited > "$wt/t"
  run "$HELPER" --done "$wt"
  [ "$status" -eq 1 ]; [[ "$output" == *'t (index flag hides edits)'* ]]
  git -C "$wt" update-index --no-assume-unchanged t; git -C "$wt" checkout -q t
  run "$HELPER" --done "$wt"
  [ "$status" -eq 1 ]; [[ "$output" == *'neither in origin/main nor the head of a merged PR'* ]]
  export GH_MERGED=$(git -C "$wt" rev-parse HEAD)
  echo wip > "$wt/new.txt"
  run "$HELPER" --done "$wt"
  [ "$status" -eq 1 ]; [[ "$output" == *'untracked files outside out/'* ]]
  rm "$wt/new.txt"
  printf '.env\n' >> .git/info/exclude; mkdir "$wt/scratch"; echo token > "$wt/scratch/.env"
  run "$HELPER" --done "$wt"
  [ "$status" -eq 1 ]; [[ "$output" == *'ignored files'*'scratch/.env'* ]]
  rm -r "$wt/scratch"
  mkdir -p out "$wt/out"; echo mine > out/x.txt; echo theirs > "$wt/out/x.txt"
  run "$HELPER" --done "$wt"
  [ "$status" -eq 1 ]; [[ "$output" == *'out/x.txt'* ]]
  [ "$(cat out/x.txt)" = mine ]
  rm "$wt/out/x.txt"
  git worktree add -q --detach "$wt/.claude/worktrees/review" HEAD
  run "$HELPER" --done "$wt"
  [ "$status" -eq 1 ]; [[ "$output" == *'another worktree lives inside'* ]]
  git worktree remove "$wt/.claude/worktrees/review"
  mkfifo "$TEST_DIR/hold"
  (cd "$wt" && touch "$TEST_DIR/ready" && CODEX_THREAD_ID=peer exec cat "$TEST_DIR/hold" >/dev/null) &
  for _ in $(seq 50); do [ -e "$TEST_DIR/ready" ] && break; sleep 0.1; done
  sleep 0.1
  run "$HELPER" --done "$wt"
  echo > "$TEST_DIR/hold"; wait
  [ "$status" -eq 1 ]; [[ "$output" == *'another process works in'* ]]
  [ -d "$wt" ]
  # Squash-merged: not an ancestor of main, but gh reports it merged on origin's repo.
  # A detached process of this same session (a harness hook) does not block it.
  mkfifo "$TEST_DIR/own"; rm -f "$TEST_DIR/ready"
  (cd "$wt" && touch "$TEST_DIR/ready" && exec setsid cat "$TEST_DIR/own" >/dev/null) &
  for _ in $(seq 50); do [ -e "$TEST_DIR/ready" ] && break; sleep 0.1; done
  sleep 0.1
  run "$HELPER" --done "$wt"
  echo > "$TEST_DIR/own"; wait
  [ "$status" -eq 0 ]
  [ ! -e "$wt" ]
}
