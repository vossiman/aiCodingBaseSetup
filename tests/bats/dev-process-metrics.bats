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
  "pr list")
    repo=${4##*/}
    while [ $# -gt 1 ] && [ "$1" != --search ]; do shift; done
    case "${2:-}" in
      *merged:*) cat "$GH_FIXTURES/older-$repo.json" 2>/dev/null || echo '[]' ;;
      *) cat "$GH_FIXTURES/pr-$repo.json" ;;
    esac ;;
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
# One more alpha PR in the stub's answer: add_pr <pr|older> <number> <created> <merged> <path> <lines> [jq filter]
add_pr() {
  local file="$GH_FIXTURES/$1-alpha.json"
  [ -f "$file" ] || echo '[]' > "$file"
  jq --argjson n "$2" --arg created "$3" --arg merged "$4" --arg path "$5" --argjson lines "$6" \
    ". + [{number: \$n, title: \"Change\", headRefName: \"b\(\$n)\", baseRefName: \"main\", createdAt: \$created,
      mergedAt: \$merged, state: \"MERGED\", additions: \$lines, deletions: 0, changedFiles: 1,
      author: {login: \"vossiman\", is_bot: false}, comments: [], reviews: [], body: \"\",
      files: [{path: \$path, additions: \$lines, deletions: 0}]} | ${7:-.}]" "$file" > "$TMPDIR/add.json"
  mv "$TMPDIR/add.json" "$file"
}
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

@test "collect: two ticket keys make a batch prompt, with the board's key grammar" {
  say() {
    jq -nc --arg id "$1" --arg text "$2" '{type: "user", timestamp: "2026-11-10T08:00:00.000Z", sessionId: $id,
      cwd: "/home/u/local_dev/alpha", entrypoint: "t3-code", message: {role: "user", content: $text}}' \
      > "$F/claude/-alpha/$1.jsonl"
  }
  say s-long 'AICODINGBASESETUP-141 and AICODINGBASESETUP-14200'
  say s-digit '3DPRINT-1, then UI-2'
  say s-same 'HERMES-1, and again HERMES-1'
  say s-dates 'from 2026-11-10 to 2026-12-01, HERMES-0, xHERMES-1, HERMES-2b, HERMES-3'
  collect
  [ "$(session s-long '.multi | join(",")')" = plan ]
  [ "$(session s-digit '.multi | join(",")')" = plan ]
  [ "$(session s-same '.multi | length')" = 0 ]
  [ "$(session s-dates '.multi | length')" = 0 ]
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
}

@test "prs: a parent opened before the range and merged on the day before it" {
  add_pr older 90 2026-10-01T09:00:00Z 2026-11-09T22:00:00Z src/p.py 300
  add_pr pr 91 2026-11-10T09:00:00Z 2026-11-10T09:30:00Z src/p.py 20
  prs
  [ "$(pr 91 '"\(.follow_up) \(.follow_up_of | join(","))"')" = "true 90" ]
  [ -z "$(pr 90 .number)" ]
  [ "$(jq '.prs | length' "$TMPDIR/prs.json")" = 12 ]
}

@test "prs: a PR that both searches return counts once" {
  cp "$GH_FIXTURES/pr-alpha.json" "$GH_FIXTURES/older-alpha.json"
  prs
  [ "$(jq '.prs | length' "$TMPDIR/prs.json")" = 11 ]
  [ "$(pr 2 '.follow_up_of | join(",")')" = 1 ]
}

@test "prs: 100 files is a complete list when the PR has 100, and only unlisted lines are added" {
  local lock='.files = [{path: "pubspec.lock", additions: 500, deletions: 0}]
      + [range(99) | {path: "src/f\(.).py", additions: 1, deletions: 0}] | .additions = 599'
  add_pr pr 92 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 "$lock | .changedFiles = 100"
  add_pr pr 93 2026-11-13T12:00:00Z 2026-11-13T12:00:00Z x 1 "$lock | .additions = 629 | .changedFiles = 103"
  prs
  [ "$(pr 92 .lines)" = 99 ]
  [ "$(pr 93 .lines)" = 129 ]
}

@test "prs: ticket keys follow the board's grammar" {
  add_pr pr 94 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 \
    '.title = "Fix AICODINGBASESETUP-141, ALPHA-0 and 2026-11" | .headRefName = "t3/3dprint-4-and-kanban-12345"'
  prs
  [ "$(pr 94 '.ticket_keys | join(",")')" = "3DPRINT-4,AICODINGBASESETUP-141,KANBAN-12345" ]
}

@test "prs: the council reads the findings table when one seat has no finding" {
  body() {
    printf '%s\n' '## Independent review' '' '| round | reviewer | head | P0/P1 | P2 | P3 | open |' \
      '|---|---|---|---|---|---|---|' "| 1 | codex \`gpt-6.2-astra\` | abc1234 | $1 | 0 | 0 | 0 |" \
      "| 1 | antigravity \`gemini-4-neon\` | abc1234 | 0 | $2 | 0 | 0 |" '' \
      '| # | Seat | Sev | Finding | Disposition |' '|---|---|---|---|---|' "| 1 | $3 | P2 | x | $4 |"
  }
  council() { add_pr pr "$1" 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 ".body = $(body "${@:2}" | jq -Rs .)"; }
  council 95 0 1 Neon 'Declined: by design'
  council 96 0 1 Neon Fixed
  council 97 1 0 Astra Fixed
  council 98 0 1 'nobody we know' 'Declined: by design'
  prs
  [ "$(pr 95 .council)" = no ]
  [ "$(pr 96 .council)" = yes ]
  [ "$(pr 97 .council)" = no ]
  [ "$(pr 98 .council)" = yes ]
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

@test "report: a quick close by a PR outside the range counts, the PR does not" {
  collect
  add_pr older 90 2026-11-09T09:00:00Z 2026-11-10T09:30:00Z src/p.py 5
  add_pr pr 91 2026-11-14T09:00:00Z 2026-11-14T09:30:00Z src/q.py 20
  add_pr pr 92 2026-11-15T09:00:00Z 2026-11-15T09:30:00Z src/r.py 20 '.title = "Change (ALPHA-92)"'
  prs
  [ "$(jq '.prs | length' "$TMPDIR/prs.json")" = 11 ]
  [ "$(jq -c '[.outside[].number]' "$TMPDIR/prs.json")" = '[1,90,91,92]' ]
  grep -qF -- 'created:2026-11-10..2026-11-15' "$GH_LOG"
  grep -qF -- 'merged:2026-11-09..2026-11-15 created:<2026-11-10' "$GH_LOG"
  jq '.tickets = [
    {key: "ALPHA-90", created_at: "2026-11-10T08:00:00", done_at: "2026-11-10T10:00:00", pr_refs: ["#90"]},
    {key: "ALPHA-91", created_at: "2026-11-13T20:00:00", done_at: "2026-11-14T10:00:00", pr_refs: ["#91"]},
    {key: "ALPHA-92", created_at: "2026-11-13T23:00:00", done_at: "2026-11-15T10:00:00", pr_refs: []}
    ] | .tickets[] += {repo: "alpha", status: "done"}' "$F/tickets.json" > "$TMPDIR/tickets.json"
  python3 "$M" report --collect "$TMPDIR/collect.json" --prs "$TMPDIR/prs.json" --tickets "$TMPDIR/tickets.json" > "$TMPDIR/report.md"
  cat "$TMPDIR/report.md"
  grep -qF '| 47 (6.9 a week) | under 5 | 3 (5.2 a week) |' "$TMPDIR/report.md"
  grep -qF 'by a small PR: ALPHA-90, ALPHA-91, ALPHA-92' "$TMPDIR/report.md"
  grep -qF '| about 100 | about 50 | 16 |' "$TMPDIR/report.md"
}

@test "report: a reference that names another repo is not a PR of the ticket's repo" {
  collect; prs
  jq '.tickets = [
    {key: "BETA-1", repo: "beta", pr_refs: ["alpha #10"]},
    {key: "BETA-2", repo: "beta", pr_refs: ["vossiman/alpha#10"]},
    {key: "ALPHA-3", repo: "alpha", pr_refs: ["beta#10", "elsewhere#10"]}
    ] | .tickets[] += {status: "done", created_at: "2026-11-12T09:00:00", done_at: "2026-11-12T13:00:00"}' \
    "$F/tickets.json" > "$TMPDIR/tickets.json"
  python3 "$M" report --collect "$TMPDIR/collect.json" --prs "$TMPDIR/prs.json" --tickets "$TMPDIR/tickets.json" > "$TMPDIR/report.md"
  grep -qF 'by a small PR: BETA-1, BETA-2' "$TMPDIR/report.md"
  grep -qF '2 references name a PR that the `prs` file does not hold' "$TMPDIR/report.md"
}

@test "report: week 1 of two ISO years is two weeks" {
  collect; prs
  jq '.since = "2025-12-29" | .until = "2027-01-04"' "$TMPDIR/collect.json" > "$TMPDIR/c.json"
  jq '.since = "2025-12-29" | .until = "2027-01-04"
    | .prs = [.prs[0] + {created: "2025-12-30T09:00:00Z"}, .prs[1] + {created: "2027-01-04T09:00:00Z"}]' \
    "$TMPDIR/prs.json" > "$TMPDIR/p.json"
  python3 "$M" report --collect "$TMPDIR/c.json" --prs "$TMPDIR/p.json" > "$TMPDIR/report.md"
  grep 'Per ISO week' "$TMPDIR/report.md"
  grep -qF 'Per ISO week: 2026-W01 1, 2026-W02 0,' "$TMPDIR/report.md"
  grep -qF '2026-W53 0, 2027-W01 1.' "$TMPDIR/report.md"
  python3 "$M" report --collect "$TMPDIR/collect.json" --prs "$TMPDIR/prs.json" > "$TMPDIR/report.md"
  grep -qF 'Per ISO week: W46 9.' "$TMPDIR/report.md"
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
