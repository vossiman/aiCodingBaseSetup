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

# commit_file <path> <line-count>
commit_file() {
  mkdir -p "$(dirname "$1")"
  seq 1 "$2" > "$1"
  git add -- "$1"; git commit -q -m "add $1"
}

# config_on_main <json>: the repo's routes file, committed on main.
config_on_main() {
  git switch -q main
  mkdir -p .dev-process
  printf '%s\n' "$1" > .dev-process/routes.json
  git add .dev-process; git commit -q -m config
}

# fresh <branch>: a new branch from main.
fresh() { git switch -q main; git switch -q -c "$1"; }

tier() { run --separate-stderr bash "$T" --base main "$@"; }

field() { sed -n "s/^$1: //p" <<<"$output"; }

@test "tier: docs only is none and says docs-only" {
  commit_file docs/notes.md 400
  commit_file docs/guide/setup.rst 50
  commit_file README.md 30
  commit_file services/api/docs/usage.md 20
  tier
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "tier: none" ]
  [ "$(field reason)" = "docs only" ]
  [ "$(field roles)" = "none" ]
  [ "$(field docs-only)" = "yes" ]
}

@test "tier: code up to ten lines is none, eleven is single" {
  commit_file src/a.py 10
  tier
  [ "${lines[0]}" = "tier: none" ]
  [ "$(field docs-only)" = "no" ]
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
  [ "$(field reason)" = "a sensitive path, or a design spec, plan or public text changed" ]
  commit_file lib/Redaction.sh 197
  tier
  [ "${lines[0]}" = "tier: council" ]
  [[ "$(field reason)" == "200 changed lines on sensitive paths"* ]]
}

@test "tier: a design spec, a root plan or public text gets a single review" {
  commit_file docs/superpowers/specs/2026-12-01-thing-design.md 300
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field reason)" = "a sensitive path, or a design spec, plan or public text changed" ]
  [ "$(field docs-only)" = "no" ]
  local path
  for path in web/privacy.md plans/rollout.md docs/play/store-listing.md docs/PLAN.md docs/rollout-design.rst; do
    fresh "b-${path//\//-}"
    commit_file "$path" 20
    tier
    [ "${lines[0]}" = "tier: single" ]
  done
}

@test "tier: agent instructions count as code, not docs" {
  commit_file CLAUDE.md 30
  tier
  [ "${lines[0]}" = "tier: single" ]
  local path
  for path in AGENTS.override.md prompts/review.md .agents/rules/x.md \
              configs/claude/agents/distiller.md docs/DEV_PROCESS.md; do
    fresh "b-${path//\//-}"
    commit_file "$path" 30
    tier
    [ "${lines[0]}" = "tier: single" ]
  done
  fresh big-skill
  commit_file skills/x/SKILL.md 800
  tier
  [ "${lines[0]}" = "tier: council" ]
}

@test "tier: a file is code unless the docs list names it" {
  commit_file notes.md 400
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field docs-only)" = "no" ]
  local path
  for path in requirements.txt CMakeLists.txt docs/conf.py wiki/page.md; do
    fresh "b-${path//\//-}"
    commit_file "$path" 800
    tier
    [ "${lines[0]}" = "tier: council" ]
  done
}

@test "tier: lockfiles, images and pure renames are not counted, and are not docs" {
  commit_file package-lock.json 5000
  commit_file backend/go.sum 5000
  printf '\000\001\002' > logo.png; git add logo.png; git commit -q -m image
  tier
  [ "${lines[0]}" = "tier: none" ]
  [[ "$(field reason)" == "no counted lines"* ]]
  [[ "$output" == *"3 ignored files"* ]]
  [ "$(field roles)" = "none" ]
  [ "$(field docs-only)" = "no" ]
  git switch -q main; seq 1 900 > old.py; git add old.py; git commit -q -m old
  git switch -q -c move; git mv old.py new.py; git commit -q -m move
  tier
  [ "${lines[0]}" = "tier: none" ]
  [[ "$(field reason)" == "no counted lines"* ]]
}

@test "tier: a rename keeps the stronger class of its two paths" {
  git switch -q main
  mkdir -p src/auth .dev-process
  seq 1 40 > src/auth/guard.py
  echo '{"merge":"ask"}' > .dev-process/routes.json
  git add .; git commit -q -m base2
  git switch -q -c moves
  git mv src/auth/guard.py docs-guard.md; git commit -q -m "move out of auth"
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field reason)" = "a sensitive path, or a design spec, plan or public text changed" ]
  fresh drop-config
  git mv .dev-process/routes.json old.json; git commit -q -m "move the config away"
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field merge)" = "ask" ]
}

@test "tier: git attributes cannot hide lines, and changing them is sensitive" {
  commit_file src/a.py 900
  echo '*.py -diff' > .gitattributes; git add .gitattributes; git commit -q -m attrs
  tier
  [ "${lines[0]}" = "tier: council" ]
  fresh only-attrs
  echo '*.py -diff' > .gitattributes; git add .gitattributes; git commit -q -m attrs
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field reason)" = "a sensitive path, or a design spec, plan or public text changed" ]
}

@test "tier: a filename with a newline does not swallow the next file" {
  local odd=$'\nodd.py'
  seq 1 5 > "$odd"; git add -- "$odd"; git commit -q -m odd
  commit_file src/auth/z.py 2
  tier
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "tier: single" ]
  [[ "$output" == *"counted: 7 lines in 2 files"* ]]
}

@test "tier: a failing git diff blocks instead of printing none" {
  commit_file src/a.py 900
  GIT_CONFIG_PARAMETERS="'diff.algorithm=bogus'" run --separate-stderr bash "$T" --base main
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == "blocked: git could not produce the diff"* ]]
}

@test "tier: the repo file on the target branch sets thresholds and the merge mode" {
  config_on_main '{"merge":"ask","docs":"main","review":{"council_lines":50,"sensitive":["*payments*"]}}'
  git switch -q -c work
  commit_file src/a.py 60
  tier
  [ "${lines[0]}" = "tier: council" ]
  [ "$(field merge)" = "ask" ]
  [ "$(field docs)" = "main" ]
  [[ "$(field settings)" == ".dev-process/routes.json on main "* ]]
  fresh pay
  commit_file src/payments/x.py 2
  tier
  [ "${lines[0]}" = "tier: single" ]
}

@test "tier: an opt-out that lands on the target after the branch was cut counts" {
  commit_file src/a.py 20
  tier
  [ "$(field merge)" = "auto" ]
  config_on_main '{"merge":"ask"}'
  git switch -q feat
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field merge)" = "ask" ]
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
  fresh only-config
  mkdir .dev-process
  echo '{"merge":"ask"}' > .dev-process/routes.json
  git add .dev-process; git commit -q -m config
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field reason)" = "a sensitive path, or a design spec, plan or public text changed" ]
}

@test "tier: a present but invalid setting blocks, it never becomes a default" {
  local bad
  for bad in '{"merge":"sometimes"}' '{"merge":false}' '{"docs":null}' '{"review":"strict"}' \
             '{"review":{"council_lines":0}}' '{"review":{"none_max_lines":-1}}' \
             '{"review":{"sensitive":"*auth*"}}' '[]' \
             '{"merg":"ask"}' '{"review":{"council_line":50}}'; do
    config_on_main "$bad"
    git switch -q -C work main
    commit_file src/a.py 5
    tier
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    [[ "$stderr" == "blocked: merge, docs or review settings in "*" are invalid or misspelled" ]]
  done
}

@test "tier: a missing or wrong base blocks with exit 2" {
  commit_file src/a.py 5
  run --separate-stderr bash "$T" --base nosuch
  [ "$status" -eq 2 ]
  [[ "$stderr" == "blocked: base 'nosuch' is not a commit" ]]
  # An origin/main that merely exists is not taken for the default branch.
  git update-ref refs/remotes/origin/main main
  run --separate-stderr bash "$T"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == "blocked: origin's default branch is not set here; pass --base origin/<branch>"* ]]
  git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  run --separate-stderr bash "$T"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "tier: none" ]
  run --separate-stderr bash "$T" --since main
  [ "$status" -eq 2 ]
  [[ "$stderr" == "blocked: unknown option '--since'" ]]
}

@test "tier: uncommitted work is not counted and says so" {
  seq 1 900 > src.py
  tier
  [ "${lines[0]}" = "tier: none" ]
  [[ "$(field reason)" == "no committed change since "* ]]
  [[ "$output" == *"note: uncommitted changes are not counted"* ]]
}

@test "tier: the default table says auto merge, docs by PR and the owner's thresholds" {
  local f="$BLUEPRINT_ROOT/skills/dev-process-lite/routes.default.json"
  run jq -e '.merge == "auto" and .docs == "pr"
    and .review.none_max_lines == 10 and .review.council_lines == 800
    and .review.sensitive_council_lines == 200' "$f"
  [ "$status" -eq 0 ]
}

@test "tier: a file is not a doc because its name starts like a licence or a notice" {
  local path
  for path in license_check.py notices/build.sh; do
    fresh "b-${path//\//-}"
    commit_file "$path" 800
    tier
    [ "${lines[0]}" = "tier: council" ]
    [ "$(field docs-only)" = "no" ]
  done
  fresh licence-text
  commit_file LICENSE.md 20
  tier
  [ "${lines[0]}" = "tier: single" ]
}

@test "tier: public text is reviewed in any file format" {
  local path
  for path in privacy.html web/terms.txt src/pages/en/app/privacy.astro; do
    fresh "b-${path//\//-}"
    commit_file "$path" 1
    tier
    [ "${lines[0]}" = "tier: single" ]
    [ "$(field reason)" = "a sensitive path, or a design spec, plan or public text changed" ]
    [[ "$output" == *"counted: 1 lines in 1 files"* ]]
  done
  fresh pdf
  printf '%%PDF\000binary' > web-privacy.pdf; git add web-privacy.pdf; git commit -q -m pdf
  tier
  [ "${lines[0]}" = "tier: single" ]
  [[ "$output" == *"1 ignored files"* ]]
}

@test "tier: a file git cannot count needs a review" {
  printf 'Write-Host "hi"\r\n' | iconv -f UTF-8 -t UTF-16LE > setup.ps1
  git add setup.ps1; git commit -q -m "utf-16 script"
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field reason)" = "a file git cannot count (binary content or UTF-16)" ]
}

@test "tier: a sensitive path needs a review in any format" {
  commit_file docs/DEPLOY.md 20
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field docs-only)" = "no" ]
  config_on_main '{"docs":"main","review":{"sensitive":["*security-policy.md"]}}'
  git switch -q -c policy
  commit_file docs/security-policy.md 30
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field docs-only)" = "no" ]
  [ "$(field docs)" = "main" ]
}

@test "tier: files a hook injects into sessions count as code" {
  commit_file docs/SHIP_CHECK.md 30
  tier
  [ "${lines[0]}" = "tier: single" ]
  fresh north-star
  commit_file docs/REQUIREMENTS.md 30
  tier
  [ "${lines[0]}" = "tier: single" ]
}

@test "tier: a submodule pin is never hidden by the repo's diff settings" {
  git config diff.ignoreSubmodules all
  commit_file docs/notes.md 5
  git update-index --add --cacheinfo "160000,$(git rev-parse HEAD),vendor/lib"
  git commit -q -m "pin a submodule"
  tier
  [ "$status" -eq 0 ]
  [ "$(field docs-only)" = "no" ]
  [[ "$output" == *"in 1 files"* ]]
}

@test "tier: a plan is a plan in any docs format, MDX is code, a test spec is not a spec" {
  commit_file docs/PLAN.adoc 20
  tier
  [ "${lines[0]}" = "tier: single" ]
  [ "$(field docs-only)" = "no" ]
  fresh mdx
  commit_file docs/tutorial.mdx 800
  tier
  [ "${lines[0]}" = "tier: council" ]
  fresh test-spec
  commit_file src/app/login.spec.ts 5
  tier
  [ "${lines[0]}" = "tier: none" ]
}

@test "tier: sensitive lines count toward the council in a docs format too" {
  commit_file docs/DEPLOY.md 200
  tier
  [ "${lines[0]}" = "tier: council" ]
  [[ "$output" == *"200 lines on sensitive paths"* ]]
}

@test "tier: a settings file the target lists but git cannot read blocks" {
  commit_file src/a.py 5
  local bad
  git update-index --add --cacheinfo 100644,1111111111111111111111111111111111111111,.dev-process/routes.json
  bad=$(git commit-tree "$(git write-tree --missing-ok)" -p main -m "config blob missing")
  git reset -q
  run --separate-stderr bash "$T" --base "$bad"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == "blocked: cannot read .dev-process/routes.json on "* ]]
}

@test "tier: --base without a value blocks, and the head is printed" {
  commit_file src/a.py 5
  run --separate-stderr bash "$T" --base
  [ "$status" -eq 2 ]
  [[ "$stderr" == "blocked: --base needs a ref" ]]
  tier
  [ "$(field head)" = "$(git rev-parse --short=7 HEAD)" ]
}
