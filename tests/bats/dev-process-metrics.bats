#!/usr/bin/env bats
# skills/dev-process-lite/metrics/metrics.py: collect, prs and report on small
# fixtures. gh is a stub; nothing reaches the network.

bats_require_minimum_version 1.5.0

setup() {
  : "${BLUEPRINT_ROOT:?unset, run via tests/bats/run.sh}"
  TMPDIR=$(mktemp -d)
  export HOME="$TMPDIR/home"; mkdir -p "$HOME" "$TMPDIR/bin"
  export PYTHONDONTWRITEBYTECODE=1
  M="$BLUEPRINT_ROOT/skills/dev-process-lite/metrics/metrics.py"
  F="$TMPDIR/fixtures"
  cp -r "$BLUEPRINT_ROOT/tests/bats/fixtures/dev-process-metrics" "$F"
  export GH_FIXTURES="$F/gh" GH_LOG="$TMPDIR/gh.log"
  cat > "$TMPDIR/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
  "repo list") cat "$GH_FIXTURES/repos.json" ;;
  "pr list") cat "$GH_FIXTURES/pr-${4##*/}.json" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
SH
  chmod +x "$TMPDIR/bin/gh"
  export PATH="$TMPDIR/bin:$PATH"
}

teardown() { case "${TMPDIR:-}" in */tmp.*) rm -rf "$TMPDIR" ;; esac }

collect() {
  python3 "$M" collect --since 2026-11-10 --until 2026-11-13 \
    --claude-projects "$F/claude" --codex-sessions "$F/codex" > "$TMPDIR/collect.json"
}
prs() { python3 "$M" prs --since 2026-11-10 --until 2026-11-13 > "$TMPDIR/prs.json"; }
session() { jq -r --arg id "$1" ".claude.sessions[] | select(.id == \$id) | $2" "$TMPDIR/collect.json"; }
pr() { jq -r --argjson n "$1" ".prs[] | select(.number == \$n) | $2" "$TMPDIR/prs.json"; }

@test "collect: a wrap-up ticket is one filed between /wrapup and the next prompt" {
  collect
  [ "$(session s-multi .wrapups)" = 1 ]
  [ "$(session s-multi .wrapup_tickets)" = 2 ]
  [ "$(session s-multi .wrapup_tickets_with_reason)" = 1 ]
  [ "$(session s-multi .tickets_created)" = 4 ]
  [ "$(session s-quiet .wrapups)" = 1 ]
  [ "$(session s-quiet .wrapup_tickets)" = 0 ]
}

@test "collect: multi-task and invoked" {
  collect
  [ "$(session s-multi '.multi | join(",")')" = prs ]
  [ "$(session s-multi .invoked)" = true ]
  [ "$(session s-claims '.multi | join(",")')" = claims ]
  [ "$(session s-claims .invoked)" = false ]
  [ "$(session s-quiet '.multi | length')" = 0 ]
}

@test "collect: session kinds, and nothing from outside the range" {
  collect
  [ "$(session s-worker .kind)" = worker ]
  [ "$(session s-headless .kind)" = headless ]
  [ "$(session s-oldt3 .kind)" = main ]
  [ -z "$(session s-distill .kind)" ]
  [ -z "$(session s-late .kind)" ]
  [ "$(jq -r '.claude.skipped | "\(.distiller) \(.out_of_range)"' "$TMPDIR/collect.json")" = "1 1" ]
}

@test "collect: failed launches are broken Codex models and refusals, not a read of run.sh" {
  collect
  [ "$(jq -c .codex.broken_model_ids "$TMPDIR/collect.json")" = '["brace","broken"]' ]
  [ "$(jq .codex.review_rollouts "$TMPDIR/collect.json")" = 3 ]
  [ "$(session s-quiet .refused_launches)" = 1 ]
  [ "$(jq -c .claude.subagent_refused_launches "$TMPDIR/collect.json")" = '{"agent-1":1}' ]
}

@test "collect: runs from stdin as a single file and prints no transcript text" {
  cd "$TMPDIR"
  python3 - collect --since 2026-11-10 --until 2026-11-13 \
    --claude-projects "$F/claude" --codex-sessions "$F/codex" < "$M" > piped.json
  collect
  cmp piped.json collect.json
  run grep -c PRIVATE-MARKER collect.json
  [ "$output" = 0 ]
}

@test "collect: a missing transcript folder is an error" {
  run python3 "$M" collect --since 2026-11-10 --until 2026-11-13 --claude-projects "$TMPDIR/nope"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no such directory"* ]]
}

@test "prs: sizes, bots, releases, docs and tiers" {
  prs
  [ "$(jq '.prs | length' "$TMPDIR/prs.json")" = 11 ]
  [ "$(pr 4 .lines)" = 900 ]
  [ "$(pr 6 .bot)" = true ]
  [ "$(pr 7 .release)" = true ]
  [ "$(pr 3 '"\(.docs_only) \(.tier)"')" = "true none" ]
  [ "$(pr 9 '"\(.docs_only) \(.tier)"')" = "true single" ]
  [ "$(pr 2 .tier)" = single ]
  [ "$(pr 8 .tier)" = council ]
  [ "$(pr 10 .tier)" = none ]
  [ "$(pr 12 '"\(.lines) \(.tier)"')" = "1000 council" ]
}

@test "prs: follow-ups look back before the range, and by name" {
  prs
  [ "$(pr 2 '.follow_up_of | join(",")')" = 1 ]
  [ "$(pr 10 '"\(.follow_up) \(.follow_up_of | length)"')" = "true 0" ]
  [ "$(pr 8 .follow_up)" = false ]
  grep -q -- 'created:2026-11-03..2026-11-13' "$GH_LOG"
}

@test "prs: recorded reviews and the council's second seat" {
  prs
  [ "$(pr 3 '"\(.review) \(.reviewers | join(","))"')" = "reviewed codex" ]
  [ "$(pr 8 .review)" = none ]
  [ "$(pr 4 '"\(.review) \(.review_rows) \(.council)"')" = "reviewed 3 yes" ]
  [ "$(pr 5 .council)" = unclear ]
  [ "$(pr 11 .council)" = no ]
  [ "$(pr 3 .council)" = null ]
}

@test "prs: no bodies or file paths in the output, quiet repos are not asked" {
  prs
  run grep -cE 'PRIVATE-MARKER|src/|"body"|"files"' "$TMPDIR/prs.json"
  [ "$output" = 0 ]
  run grep -c asleep "$GH_LOG"
  [ "$output" = 0 ]
  [ "$(jq -c .repos "$TMPDIR/prs.json")" = '["alpha"]' ]
}

@test "prs: a failing gh stops the run" {
  rm "$GH_FIXTURES/pr-alpha.json"
  run python3 "$M" prs --since 2026-11-10 --until 2026-11-13
  [ "$status" -eq 2 ]
  [[ "$output" == *"gh pr list --repo vossiman/alpha failed"* ]]
}

@test "prs: the tier rules agree with tier.sh" {
  local repo="$TMPDIR/repo" path lines want got
  export GIT_CEILING_DIRECTORIES="$TMPDIR"
  git init -q -b main "$repo"
  git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
  while read -r path lines; do
    git -C "$repo" switch -q --detach main
    mkdir -p "$repo/$(dirname "$path")"
    seq 1 "$lines" > "$repo/$path"
    git -C "$repo" add -- "$path"
    git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m "$path"
    want=$(bash "$BLUEPRINT_ROOT/skills/review-by-harness/tier.sh" --base main "$repo" | sed -n 's/^tier: //p')
    got=$(cd "$(dirname "$M")" && python3 -c '
import sys, metrics
print(metrics.tier_of([(sys.argv[1], int(sys.argv[2]))], metrics.load_review_settings(None))[0])' "$path" "$lines")
    echo "$path $lines: tier.sh $want, metrics.py $got"
    [ -n "$want" ]
    [ "$got" = "$want" ]
  done <<'CASES'
docs/a.md 900
README.md 400
CLAUDE.md 11
notes.md 11
src/x.py 10
src/x.py 11
src/x.py 799
src/x.py 800
install.sh 1
install.sh 200
docs/auth.md 5
docs/auth.md 200
package-lock.json 900
docs/specs/a.md 3
Docs/Design.md 3
skills/foo/notes.md 11
skills/README.md 11
.gitattributes 1
.dev-process/routes.json 1
LICENSE 3
img/deploy.png 3
CASES
}

@test "report: the table, the notes and the cases" {
  collect; prs
  python3 "$M" report --collect "$TMPDIR/collect.json" --prs "$TMPDIR/prs.json" --tickets "$F/tickets.json" > "$TMPDIR/report.md"
  cat "$TMPDIR/report.md"
  grep -qF '| Wrap-up sessions that file a ticket | 38 of 75 (desktop) | under 10%, each with a reason | 1 of 2 (50%); 2 tickets, 1 with a reason |' "$TMPDIR/report.md"
  grep -qF '| 47 (6.9 a week) | under 5 | 2 (3.5 a week) |' "$TMPDIR/report.md"
  grep -qF '| about 100 | about 50 | 16 |' "$TMPDIR/report.md"
  grep -qF '| PRs of 50 lines or fewer | 32% | under 15% | 4 of 9 (44%) |' "$TMPDIR/report.md"
  grep -qF '| Docs-only PRs | 15% | under 5% | 2 of 9 (22%) |' "$TMPDIR/report.md"
  grep -qF '| Follow-up PRs within 24 h | 25% | under 10% | 2 of 9 (22%) |' "$TMPDIR/report.md"
  grep -qF '| 64 to 72% | 100%, or waived by the owner | 3 of 5 (60%) |' "$TMPDIR/report.md"
  grep -qF '| 29% | specs and public text only | 1 of 2 (50%) |' "$TMPDIR/report.md"
  grep -qF '| Failed review launches | 26 (3.8 a week) | 0 | 4 (7.0 a week) |' "$TMPDIR/report.md"
  grep -qF '| 25 of 104 (24%) | comparison only | 1 of 2 (50%) |' "$TMPDIR/report.md"
  grep -qF '| none 22%, single 22%, council 56% |' "$TMPDIR/report.md"
  grep -qF '| 1 of 3 (33%); 1 unclear |' "$TMPDIR/report.md"
  grep -qF 'no recorded review: alpha#8, alpha#12' "$TMPDIR/report.md"
  grep -qF 'Tickets closed within 48 h by a small PR: ALPHA-10, ALPHA-7' "$TMPDIR/report.md"
  [ "$(grep -c '^- \*\*' "$TMPDIR/report.md")" = "$(($(grep -c '^| ' "$TMPDIR/report.md") - 1))" ]
}

@test "report: a session in two inputs counts once, and tickets are optional" {
  collect; prs
  python3 "$M" report --collect "$TMPDIR/collect.json" "$TMPDIR/collect.json" --prs "$TMPDIR/prs.json" > "$TMPDIR/report.md"
  grep -qF '| 1 of 2 (50%); 2 tickets' "$TMPDIR/report.md"
  grep -qF '| Failed review launches | 26 (3.8 a week) | 0 | 4 (' "$TMPDIR/report.md"
  grep -qF 'not measured (no --tickets)' "$TMPDIR/report.md"
}

@test "report: wrong inputs are refused" {
  collect; prs
  run python3 "$M" report --collect "$TMPDIR/prs.json" --prs "$TMPDIR/prs.json"
  [ "$status" -eq 2 ]
  jq '.until = "2026-11-12"' "$TMPDIR/prs.json" > "$TMPDIR/other.json"
  run python3 "$M" report --collect "$TMPDIR/collect.json" --prs "$TMPDIR/other.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"different ranges"* ]]
  jq 'del(.tickets[0].done_at)' "$F/tickets.json" > "$TMPDIR/tickets.json"
  run python3 "$M" report --collect "$TMPDIR/collect.json" --prs "$TMPDIR/prs.json" --tickets "$TMPDIR/tickets.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"ALPHA-7 is done but has no done_at"* ]]
}
