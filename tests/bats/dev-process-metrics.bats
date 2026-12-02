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
  "search prs")
    # Every repo with a fixture PR, or GitHub's limit when GH_SEARCH_FULL is set.
    if [ -n "${GH_SEARCH_FULL:-}" ]; then jq -n '[range(1000) | {repository: {name: "alpha"}}]'; exit; fi
    for f in "$GH_FIXTURES"/pr-*.json "$GH_FIXTURES"/older-*.json; do
      [ -f "$f" ] || continue
      r=${f##*/}; r=${r#*-}
      jq --arg r "${r%.json}" '[.[] | {repository: {name: $r}}]' "$f"
    done | jq -s 'add // []' ;;
  "pr list")
    repo=${4##*/}
    # GH_FAIL_REPO fails with GH_FAIL_MSG, for its first GH_FAIL_TIMES calls when that is set.
    if [ "$repo" = "${GH_FAIL_REPO:-}" ]; then
      echo x >> "$GH_LOG.fails"
      if [ -z "${GH_FAIL_TIMES:-}" ] || [ "$(wc -l < "$GH_LOG.fails")" -le "$GH_FAIL_TIMES" ]; then
        echo "${GH_FAIL_MSG:-HTTP 404: Not Found}" >&2; exit 1
      fi
    fi
    while [ $# -gt 1 ] && [ "$1" != --search ]; do shift; done
    case "${2:-}" in
      *merged:*) cat "$GH_FIXTURES/older-$repo.json" 2>/dev/null || echo '[]' ;;
      *) cat "$GH_FIXTURES/pr-$repo.json" 2>/dev/null || echo '[]' ;;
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
# One more PR in the stub's answer, of alpha or $REPO:
# add_pr <pr|older> <number> <created> <merged> <path> <lines> [jq filter]
add_pr() {
  local file="$GH_FIXTURES/$1-${REPO:-alpha}.json"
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

@test "collect: a run.sh refusal in a Codex command's output counts once, across hosts too" {
  local refusal='--model is not a model id. Take the arguments from: bash routes.sh <entry> <role> --review-args'
  command_item() {  # <time> <call id> <output>
    jq -nc --arg t "$1" --arg id "$2" --arg out "$3" '{timestamp: $t, type: "event_msg",
      payload: {type: "item_completed", item: {type: "CommandExecution", id: $id, aggregated_output: $out}}}'
  }
  {
    jq -nc '{timestamp: "2026-11-11T09:00:00.000Z", type: "session_meta", payload: {id: "c-ref", cwd: "/home/u/local_dev/alpha"}}'
    jq -nc '{timestamp: "2026-11-11T09:00:00.000Z", type: "turn_context", payload: {model: "gpt-6.2-sol"}}'
    command_item 2026-11-11T09:00:01.000Z call-1 "$refusal"
    jq -nc --arg out "$refusal" '{timestamp: "2026-11-11T09:00:01.000Z", type: "response_item",
      payload: {type: "custom_tool_call_output", call_id: "call-1", output: [{type: "text", text: $out}]}}'
    command_item 2026-11-11T09:00:02.000Z call-2 "    echo \"$refusal\" >&2"
    command_item 2026-11-11T09:00:03.000Z call-3 'all fine'
    command_item 2026-11-20T09:00:00.000Z call-4 "$refusal"
  } > "$F/codex/2026/11/10/rollout-refused.jsonl"
  collect
  [ "$(jq -c .codex.refused_launches "$TMPDIR/collect.json")" = '["c-ref:call-1"]' ]
  prs
  jq '.host = "server"' "$TMPDIR/collect.json" > "$TMPDIR/server.json"
  python3 "$M" report --collect "$TMPDIR/collect.json" "$TMPDIR/server.json" --prs "$TMPDIR/prs.json" > "$TMPDIR/report.md"
  grep -qF '| Failed review launches | 26 (3.8 a week) | 0 | 5 (8.8 a week) |' "$TMPDIR/report.md"
  grep -qF 'plus 3 launches that `run.sh` refused for that reason (1 of them in Codex sessions)' "$TMPDIR/report.md"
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

@test "prs: a repo pushed before the range is asked when the search finds a PR in it" {
  REPO=asleep add_pr pr 5 2026-11-11T09:00:00Z 2026-11-11T10:00:00Z src/a.py 10
  prs
  [ "$(jq -c .repos "$TMPDIR/prs.json")" = '["alpha","asleep"]' ]
  [ "$(jq -r '.prs[] | select(.repo == "asleep") | .number' "$TMPDIR/prs.json")" = 5 ]
  grep -qF -- 'search prs --owner vossiman --limit 1000 --json repository -- created:2026-11-10..2026-11-15' "$GH_LOG"
  grep -qF -- '-- merged:2026-11-09..2026-11-15 created:<2026-11-10' "$GH_LOG"
  if grep -q '^repo list' "$GH_LOG"; then false; fi
}

@test "prs: past GitHub's search limit every repo is asked" {
  GH_SEARCH_FULL=1 prs
  grep -qF 'repo list vossiman' "$GH_LOG"
  grep -qF 'pr list --repo vossiman/asleep' "$GH_LOG"
  grep -qF 'pr list --repo vossiman/empty' "$GH_LOG"
  [ "$(jq '.prs | length' "$TMPDIR/prs.json")" = 11 ]
}

@test "prs: a cut-short score row or a placeholder reviewer is no review" {
  table() {
    printf '%s\n' '## Independent review' '' '| round | reviewer | head | P0/P1 | P2 | P3 | open |' \
      '|---|---|---|---|---|---|---|' "$@"
  }
  add_pr pr 95 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 ".body = $(table '| 1 | Claude |' \
    '| 1 | codex `gpt-6.2-astra` | abc1234 | 0 | 0 | 0 | 0 |' | jq -Rs .)"
  add_pr pr 96 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 ".body = $(table '| 1 | TBD | abc1234 | 0 | 0 | 0 | 0 |' \
    '| 1 | - | abc1234 | 0 | 0 | 0 | 0 |' '| 1 | none | `abc1234` |' '| 1 | N/A | abc1234 |' \
    '| 1 | Alice | TBD | 0 | 0 | 0 | 0 |' '| 1 | Alice | | 0 | 0 | 0 | 0 |' | jq -Rs .)"
  prs
  [ "$(pr 95 '"\(.review) \(.review_rows) \(.council)"')" = "reviewed 1 null" ]
  [ "$(pr 96 '"\(.review) \(.review_rows)"')" = "none 0" ]
  [ "$(jq -c .notes "$TMPDIR/prs.json")" = '[]' ]
}

@test "prs: the gate's Reviewed line is a recorded review for any harness, its unfilled form is none" {
  body() { printf '%s\n' '## Independent review' '' 'Tier single.' '' "$@" | jq -Rs .; }
  add_pr pr 95 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 ".body = $(body 'Reviewed: cursor composer-3 @ abc1234')"
  add_pr pr 96 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 \
    ".body = $(body '- **Reviewed:** claude claude-sonnet-5-5 @ `abc1234def0`' 'Reviewed: agy gemini-4-neon @ abc1234')"
  add_pr pr 97 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 \
    ".body = $(body 'Reviewed: <harness> <model> @ <commit>' 'The line is `Reviewed: cursor composer-3 @ abc1234`.' \
      'Reviewed: cursor composer-3 @ TBD' 'Reviewed: none @ abc1234' 'Reviewed: cursor composer-3 @ abc1234 later' \
      '```' 'Reviewed: cursor composer-3 @ abc1234' '```' '<!--' 'Reviewed: cursor composer-3 @ abc1234' '-->')"
  add_pr pr 98 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 \
    ".body = $(body 'Reviewed: Jane Doe @ abc1234.' 'Codex reviewed it too, no findings.')"
  prs
  [ "$(pr 95 '"\(.review) \(.reviewers | join(","))"')" = "reviewed cursor" ]
  [ "$(pr 96 '"\(.review) \(.reviewers | join(","))"')" = "reviewed claude,antigravity" ]
  [ "$(pr 97 '"\(.review) \(.reviewers | length)"')" = "none 0" ]
  [ "$(pr 98 '"\(.review) \(.reviewers | join(","))"')" = "reviewed codex,jane" ]
}

@test "prs: a reviewer named only in an unfilled score row is no review, prose outside the table still counts" {
  local table='## Independent review

| round | reviewer | head | P0/P1 | P2 | P3 | open |
|---|---|---|---|---|---|---|
| 1 | Codex | TBD | | | | |'
  add_pr pr 95 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 ".body = $(jq -n --arg t "$table" '$t')"
  add_pr pr 96 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 \
    ".body = $(jq -n --arg t "$table" '"Codex reviewed it, no findings.\n\n" + $t')"
  add_pr pr 97 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 \
    ".body = $(jq -n --arg t "$table" '$t') | .comments = [{body: \"Codex review: no findings\"}]"
  add_pr pr 98 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 \
    ".body = $(jq -n --arg t "$table" '$t + "\n\nCodex review pending, round 1 to follow."')"
  prs
  [ "$(pr 95 '"\(.review) \(.review_rows) \(.reviewers | length)"')" = "none 0 0" ]
  [ "$(pr 96 '"\(.review) \(.reviewers | join(","))"')" = "reviewed codex" ]
  [ "$(pr 97 '"\(.review) \(.reviewers | join(","))"')" = "reviewed codex" ]
  [ "$(pr 98 .review)" = reviewed ]
}

@test "prs: a PR that breaks the parser is a note and the run goes on" {
  add_pr pr 95 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 '.body = "## Independent review\nBREAK"'
  add_pr pr 96 2026-11-13T11:00:00Z 2026-11-13T11:00:00Z x 1 'del(.additions)'
  cd "$(dirname "$M")"
  python3 -c '
import sys, metrics
real = metrics.council_of
def council_of(body):
    if "BREAK" in body:
        raise ValueError("a body the parser cannot read")
    return real(body)
metrics.council_of = council_of
sys.argv = ["metrics.py", "prs", "--since", "2026-11-10", "--until", "2026-11-13"]
metrics.main()' > "$TMPDIR/prs.json"
  [ "$(jq '.prs | length' "$TMPDIR/prs.json")" = 12 ]
  [ "$(pr 95 '"\(.review) \(.lines)"')" = "none 1" ]
  [ -z "$(pr 96 .number)" ]
  [ "$(jq -r '.notes[]' "$TMPDIR/prs.json")" = 'alpha#95: counted without its body, comments and reviews (ValueError)
alpha#96: left out, its data could not be read (KeyError)' ]
  run grep -c 'a body the parser' "$TMPDIR/prs.json"
  [ "$output" = 0 ]
  collect
  python3 "$M" report --collect "$TMPDIR/collect.json" --prs "$TMPDIR/prs.json" > "$TMPDIR/report.md"
  grep -qF -- '- PRs that `prs` could not read in full: alpha#95: counted without' "$TMPDIR/report.md"
}

@test "prs: a failing gh stops the run" {
  export GH_FAIL_REPO=alpha
  run python3 "$M" prs --since 2026-11-10 --until 2026-11-13
  [ "$status" -eq 2 ]
  [[ "$output" == *"gh pr list --repo vossiman/alpha failed: HTTP 404"* ]]
  [ "$(wc -l < "$GH_LOG.fails")" = 1 ]
}

@test "prs: a server error is tried three times" {
  export GH_FAIL_REPO=alpha GH_FAIL_MSG='HTTP 502: 502 Bad Gateway (https://api.github.com/graphql)'
  fast_prs() {
    (cd "$(dirname "$M")" && python3 -c '
import sys, metrics
metrics.GH_RETRY_SECONDS = 0
sys.argv = ["metrics.py", "prs", "--since", "2026-11-10", "--until", "2026-11-13"]
metrics.main()')
  }
  GH_FAIL_TIMES=2 fast_prs > "$TMPDIR/prs.json"
  [ "$(jq '.prs | length' "$TMPDIR/prs.json")" = 11 ]
  rm "$GH_LOG.fails"
  run --separate-stderr fast_prs
  [ "$status" -eq 2 ]
  [ "$(wc -l < "$GH_LOG.fails")" = 3 ]
  [[ "$stderr" == *"attempt 2 of 3"*"vossiman/alpha failed: HTTP 502"* ]]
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

@test "report: a reference to another owner's repo is missing, not a PR of the owner's repo" {
  collect; prs
  jq '.tickets = [
    {key: "ALPHA-40", pr_refs: ["https://github.com/Vossiman/alpha/pull/10/files"]},
    {key: "ALPHA-50", pr_refs: ["https://github.com/other/alpha/pull/10"]},
    {key: "ALPHA-60", pr_refs: ["other/alpha#10"]},
    {key: "ALPHA-70", pr_refs: ["vossiman/alpha/pull/10"]}
    ] | .tickets[] += {repo: "alpha", status: "done", created_at: "2026-11-12T09:00:00", done_at: "2026-11-12T13:00:00"}' \
    "$F/tickets.json" > "$TMPDIR/tickets.json"
  python3 "$M" report --collect "$TMPDIR/collect.json" --prs "$TMPDIR/prs.json" --tickets "$TMPDIR/tickets.json" > "$TMPDIR/report.md"
  grep -qF 'by a small PR: ALPHA-40, ALPHA-70' "$TMPDIR/report.md"
  grep -qF '2 references name a PR that the `prs` file does not hold' "$TMPDIR/report.md"
}

@test "report: a quick close that names a PR missing from prs is left out and listed" {
  collect; prs
  [ "$(pr 10 .lines)" -le 50 ]
  [ "$(pr 4 .lines)" -gt 200 ]
  jq '.tickets = [
    {key: "ALPHA-20", pr_refs: ["#10", "#77"]},
    {key: "ALPHA-21", pr_refs: ["#4", "#77"]},
    {key: "ALPHA-22", pr_refs: ["#77"]},
    {key: "ALPHA-23", pr_refs: ["#10"]}
    ] | .tickets[] += {repo: "alpha", status: "done", created_at: "2026-11-12T09:00:00", done_at: "2026-11-12T13:00:00"}' \
    "$F/tickets.json" > "$TMPDIR/tickets.json"
  python3 "$M" report --collect "$TMPDIR/collect.json" --prs "$TMPDIR/prs.json" --tickets "$TMPDIR/tickets.json" > "$TMPDIR/report.md"
  cat "$TMPDIR/report.md"
  grep -qF '| 47 (6.9 a week) | under 5 | 1 (1.8 a week) |' "$TMPDIR/report.md"
  grep -qF 'by a small PR: ALPHA-23' "$TMPDIR/report.md"
  grep -qF 'name a PR missing from `prs`, not counted: ALPHA-20, ALPHA-22' "$TMPDIR/report.md"
  grep -qF '3 references name a PR that the `prs` file does not hold. 2 tickets with such a reference are left out' \
    "$TMPDIR/report.md"
}

@test "collect: /wrapup and \$wrapup, in Claude Code and in Codex, count the same tickets" {
  local t=2026-11-11T09:00:0
  claude() {  # <session> <wrap-up prompt>
    {
      jq -nc --arg id "$1" --arg text "$2" --arg t "${t}1.000Z" '{type: "user", timestamp: $t, sessionId: $id,
        cwd: "/home/u/local_dev/alpha", entrypoint: "cli", message: {role: "user", content: $text}}'
      for body in 'Separate work, about three hours' 'Tidy the docs' after; do
        [ "$body" = after ] && jq -nc --arg id "$1" --arg t "${t}5.000Z" '{type: "user", timestamp: $t,
          sessionId: $id, message: {role: "user", content: "thanks"}}'
        jq -nc --arg id "$1" --arg body "$body" --arg t "${t}6.000Z" '{type: "assistant", timestamp: $t,
          sessionId: $id, message: {role: "assistant", content: [{type: "tool_use",
          name: "mcp__kanban__create_ticket", input: {title: "x", body: $body}}]}}'
      done
    } > "$F/claude/-alpha/$1.jsonl"
  }
  claude s-wrap-slash '<command-message>wrapup</command-message>
<command-name>/wrapup</command-name>'
  claude s-wrap-plain '/wrapup'
  claude s-wrap-dollar '$wrapup'
  item() { jq -nc --arg t "${t}$1.000Z" --argjson item "$2" '{timestamp: $t, type: "event_msg",
    payload: {type: "item_completed", item: $item}}'; }
  ticket() { item 6 "$(jq -nc --arg body "$1" '{type: "McpToolCall", server: "kanban", tool: "create_ticket",
    status: "completed", arguments: {title: "x", body: $body}}')"; }
  {
    jq -nc --arg t "${t}0.000Z" '{timestamp: $t, type: "session_meta", payload: {id: "c-wrap", cwd: "/home/u/local_dev/alpha"}}'
    jq -nc --arg t "${t}0.000Z" '{timestamp: $t, type: "turn_context", payload: {model: "gpt-6.2-sol"}}'
    item 1 '{"type": "UserMessage", "content": [{"type": "text", "text": "$wrapup"}]}'
    ticket 'Separate work, about three hours'
    item 6 '{"type": "McpToolCall", "server": "memory-router", "tool": "create_ticket", "arguments": {}}'
    ticket 'Tidy the docs'
    item 5 '{"type": "UserMessage", "content": [{"type": "text", "text": "thanks"}]}'
    ticket after
  } > "$F/codex/2026/11/10/rollout-wrap.jsonl"
  collect
  for s in s-wrap-slash s-wrap-plain s-wrap-dollar; do
    [ "$(session $s '"\(.wrapups) \(.wrapup_tickets) \(.wrapup_tickets_with_reason) \(.tickets_created)"')" = "1 2 1 3" ]
  done
  [ "$(jq -c '.codex.wrapup_sessions' "$TMPDIR/collect.json")" = \
    '[{"id":"c-wrap","repo":"alpha","wrapup_tickets":2,"wrapup_tickets_with_reason":1,"wrapups":1}]' ]
  prs
  python3 "$M" report --collect "$TMPDIR/collect.json" "$TMPDIR/collect.json" --prs "$TMPDIR/prs.json" > "$TMPDIR/report.md"
  grep -qF '| under 10%, each with a reason | 5 of 6 (83%); 10 tickets, 5 with a reason |' "$TMPDIR/report.md"
  grep -qF '(1 Codex sessions)' "$TMPDIR/report.md"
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
