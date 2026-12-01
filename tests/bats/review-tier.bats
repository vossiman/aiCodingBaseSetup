#!/usr/bin/env bats
# skills/review-by-harness/tier.sh: the review tier of a change, from its
# diff alone. Each test builds a small repo with a main branch and a feature
# branch; nothing talks to a model or to GitHub.

bats_require_minimum_version 1.5.0

setup() {
  : "${BLUEPRINT_ROOT:?unset, run via tests/bats/run.sh}"
  TMPDIR=$(mktemp -d)
  export HOME="$TMPDIR/home"; mkdir -p "$HOME"
  export GIT_CEILING_DIRECTORIES="$TMPDIR"
  T="$BLUEPRINT_ROOT/skills/review-by-harness/tier.sh"
  REPO="$TMPDIR/repo"
  git init -q -b main "$REPO"
  cd "$REPO"
  git config user.name t; git config user.email t@t
  echo base > README.md
  git add README.md; git commit -q -m base
  git switch -q -c feat
}

teardown() { case "${TMPDIR:-}" in */tmp.*) rm -rf "$TMPDIR" ;; esac }

# lines <n>: n numbered lines on stdout.
lines() { seq 1 "$1"; }

# commit_file <path> <line-count>
commit_file() {
  mkdir -p "$(dirname "$1")"
  lines "$2" > "$1"
  git add -- "$1"; git commit -q -m "add $1"
}

tier() { run --separate-stderr bash "$T" --base main; }

field() { sed -n "s/^$1: //p" <<<"$output"; }

@test "tier: docs only is none" {
  commit_file notes.md 400
  commit_file docs/guide/setup.txt 50
  tier
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "tier: none" ]
  [ "$(field reason)" = "docs only" ]
  [ "$(field roles)" = "none" ]
}

@test "tier: code up to ten lines is none, eleven is single" {
  commit_file src/a.py 10
  tier
  [ "${lines[0]}" = "tier: none" ]
  commit_file src/b.py 1
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field roles)" = "reviewer" ]
  [ "$(field reason)" = "11 changed lines of code" ]
}

@test "tier: 800 lines of code is council, 799 is single" {
  commit_file src/big.py 799
  tier
  [ "${lines[0]}" = "tier: single" ]
  commit_file src/one.py 1
  tier
  [ "${lines[0]}" = "tier: council" ]
  [ "$(field roles)" = "council-1 council-2" ]
}

@test "tier: sensitive paths reach council at 200 lines and single at any size" {
  commit_file src/auth/session.py 3
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field reason)" = "a change on a sensitive path" ]
  commit_file lib/Redaction.sh 197
  tier
  [ "${lines[0]}" = "tier: council" ]
  [[ "$(field reason)" == "200 changed lines on sensitive paths"* ]]
}

@test "tier: a design spec or public text gets a single review" {
  commit_file docs/superpowers/specs/2026-12-01-thing-design.md 300
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field reason)" = "a design spec, plan or public text changed" ]
  git switch -q main; git switch -q -c legal
  commit_file web/privacy.md 20
  tier
  [ "${lines[0]}" = "tier: single" ]
}

@test "tier: agent instructions count as code, not docs" {
  commit_file CLAUDE.md 30
  tier
  [ "${lines[0]}" = "tier: single" ]
  commit_file skills/x/SKILL.md 800
  tier
  [ "${lines[0]}" = "tier: council" ]
}

@test "tier: lockfiles, binaries and pure renames are not counted" {
  commit_file package-lock.json 5000
  commit_file uv.lock 5000
  printf '\000\001\002' > logo.bin; git add logo.bin; git commit -q -m bin
  tier
  [ "${lines[0]}" = "tier: none" ]
  [[ "$output" == *"3 ignored or binary files"* ]]
  git switch -q main; lines 900 > old.py; git add old.py; git commit -q -m old
  git switch -q -c move; git mv old.py new.py; git commit -q -m move
  tier
  [ "${lines[0]}" = "tier: none" ]
}

@test "tier: the repo file at the merge base sets thresholds and the merge mode" {
  git switch -q main
  mkdir .dev-process
  echo '{"merge":"ask","docs":"main","review":{"council_lines":50,"sensitive":["*payments*"]}}' > .dev-process/routes.json
  git add .dev-process; git commit -q -m config
  git switch -q -c work
  commit_file src/a.py 60
  tier
  [ "${lines[0]}" = "tier: council" ]
  [ "$(field merge)" = "ask" ]
  [ "$(field docs)" = "main" ]
  [[ "$(field settings)" == ".dev-process/routes.json at "* ]]
  git switch -q main; git switch -q -c pay
  commit_file src/payments/x.py 2
  tier
  [ "${lines[0]}" = "tier: single" ]
}

@test "tier: a change cannot lower its own tier, and touching the file is sensitive" {
  commit_file src/a.py 900
  mkdir .dev-process
  echo '{"merge":"ask","review":{"council_lines":100000,"ignore":["*"]}}' > .dev-process/routes.json
  git add .dev-process; git commit -q -m "self-serving config"
  tier
  [ "${lines[0]}" = "tier: council" ]
  [ "$(field merge)" = "auto" ]
  [ "$(field settings)" = "defaults" ]
  git switch -q main; git switch -q -c only-config
  mkdir .dev-process
  echo '{"merge":"ask"}' > .dev-process/routes.json
  git add .dev-process; git commit -q -m config
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field reason)" = "a change on a sensitive path" ]
}

@test "tier: invalid settings and a missing base block with exit 2" {
  git switch -q main
  mkdir .dev-process
  echo '{"merge":"sometimes"}' > .dev-process/routes.json
  git add .dev-process; git commit -q -m config
  git switch -q -c work
  commit_file src/a.py 5
  tier
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == "blocked: merge, docs or review settings are invalid"* ]]
  run --separate-stderr bash "$T" --base nosuch
  [ "$status" -eq 2 ]
  [[ "$stderr" == "blocked: base 'nosuch' is not a commit" ]]
  run --separate-stderr bash "$T"
  [ "$status" -eq 2 ]
  [[ "$stderr" == "blocked: no default branch on origin; pass --base REF" ]]
}

@test "tier: uncommitted work is not counted and says so" {
  lines 900 > src.py
  tier
  [ "${lines[0]}" = "tier: none" ]
  [ "$(field reason)" = "no committed change against main" ]
  [[ "$output" == *"note: uncommitted changes are not counted"* ]]
}

@test "tier: the default table says auto merge, docs by PR and the owner's thresholds" {
  local f="$BLUEPRINT_ROOT/skills/dev-process-lite/routes.default.json"
  run jq -e '.merge == "auto" and .docs == "pr"
    and .review.none_max_lines == 10 and .review.council_lines == 800
    and .review.sensitive_council_lines == 200' "$f"
  [ "$status" -eq 0 ]
}
