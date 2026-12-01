#!/usr/bin/env bats
# dev-process-gate.sh: one open PR per session and repo, and a recorded review
# before a merge. gh is a stub that answers from files; nothing reaches the
# network.

bats_require_minimum_version 1.5.0

setup() {
  : "${BLUEPRINT_ROOT:?unset, run via tests/bats/run.sh}"
  TMPDIR=$(mktemp -d)
  export HOME="$TMPDIR/home"
  export GIT_CEILING_DIRECTORIES="$TMPDIR"
  # gh is stubbed, so the guard that keeps the hook off the network is not needed.
  unset AICODINGSETUP_SKIP_NETWORK GH_REPO DEV_PROCESS_GATE_STATE
  GATE="$BLUEPRINT_ROOT/configs/claude/hooks/dev-process-gate.sh"
  STATE="$HOME/.claude/state/dev-process-gate"
  mkdir -p "$HOME/.claude/skills" "$TMPDIR/bin"
  cp -r "$BLUEPRINT_ROOT/skills/review-by-harness" "$BLUEPRINT_ROOT/skills/dev-process-lite" "$HOME/.claude/skills/"

  # gh pr view <pr>: $TMPDIR/gh/<last path part of pr, or "current">.json
  export GH_STUB="$TMPDIR/gh"; mkdir -p "$GH_STUB"
  cat > "$TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_STUB/calls"
[ -z "${GH_STUB_SLEEP:-}" ] || exec sleep "$GH_STUB_SLEEP"
[ -z "${GH_STUB_FAIL:-}" ] || { echo "error connecting to api.github.com" >&2; exit 1; }
[ "$1 $2" = "pr view" ] || { echo "unexpected gh call: $*" >&2; exit 64; }
pr=current; case "${3:-}" in -*|'') ;; *) pr=${3##*/} ;; esac
cat "$GH_STUB/$pr.json" 2>/dev/null || { echo "no pull requests found" >&2; exit 1; }
STUB
  chmod +x "$TMPDIR/bin/gh"
  export PATH="$TMPDIR/bin:$PATH"

  REPO="$TMPDIR/repo"
  git init -q -b main "$REPO"
  cd "$REPO"
  git config user.name t; git config user.email t@t
  git remote add origin https://github.com/Owner/Repo.git
  echo base > README.md
  git add README.md; git commit -q -m base
  git update-ref refs/remotes/origin/main HEAD
  git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git switch -q -c feat
}

teardown() { case "${TMPDIR:-}" in */tmp.*) rm -rf "$TMPDIR" ;; esac }

URL=https://github.com/Owner/Repo/pull

# commit_lines <path> <count>
commit_lines() {
  mkdir -p "$(dirname "$1")"; seq 1 "$2" > "$1"
  git add -- "$1"; git commit -q -m "add $1"
}

# feed <harness> <phase> <json>
feed() {
  printf '%s' "$3" > "$TMPDIR/in.json"
  run --separate-stderr bash "$GATE" "$1" "$2" < "$TMPDIR/in.json"
}
bash_call() { # <phase> <command> [extra json]
  feed "${H:-claude}" "$1" "$(jq -nc --arg c "$2" --arg d "$REPO" --argjson x "${3:-{\}}" \
    '{session_id:"s1",cwd:$d,tool_name:"Bash",tool_input:{command:$c}} + $x')"
}
pre() { bash_call pre "$1"; }
post() { bash_call post "$1" "$(jq -nc --arg o "$2" '{tool_response:{stdout:$o,stderr:""}}')"; }

denied() { [ "$status" -eq 0 ]; jq -e '.hookSpecificOutput.permissionDecision == "deny"' <<<"$output" >/dev/null; }
reason() { jq -r .hookSpecificOutput.permissionDecisionReason <<<"$output"; }
silent() { [ "$status" -eq 0 ]; [ -z "$output" ]; }
warned() { # <text>: allowed, with one line for the user and the agent
  [ "$status" -eq 0 ]
  jq -e --arg t "$1" '(.systemMessage | contains($t)) and (.systemMessage | contains("\n") | not)
    and .hookSpecificOutput.additionalContext == .systemMessage
    and (.hookSpecificOutput | has("permissionDecision") | not)' <<<"$output" >/dev/null
}
gh_calls() { [ ! -e "$GH_STUB/calls" ] || wc -l < "$GH_STUB/calls"; }

# an open PR of this session, number $1 on branch $2
opened() {
  jq -nc --argjson n "$1" --arg b "$2" '{number:$n,state:"OPEN",headRefName:$b,baseRefName:"main"}' > "$GH_STUB/$1.json"
  post "gh pr create -t x -b y" "$URL/$1"
  rm -f "$GH_STUB/calls"
}

# the PR of the current branch: pr_body <body> [head]
pr_body() {
  jq -nc --arg b "$1" --arg h "${2:-$(git rev-parse HEAD)}" --arg u "$URL/7" \
    '{url:$u,state:"OPEN",body:$b,baseRefName:"main",headRefName:"feat",headRefOid:$h}' \
    | tee "$GH_STUB/current.json" > "$GH_STUB/7.json"
}
review() { printf '## Change\n\nx\n\n## Independent review\n\n%s\n\n## Other\n' "$1"; }

# --- fast path --------------------------------------------------------------------

@test "unrelated calls return at once: no python, no gh, no output" {
  printf '#!/bin/sh\necho ran > "%s/python-ran"\n' "$TMPDIR" > "$TMPDIR/bin/python3"; chmod +x "$TMPDIR/bin/python3"
  local c
  for c in 'ls -la' 'gh pr view 5' 'gh run list' 'git push origin feat' 'echo right new prints' 'npm run create'; do
    pre "$c"; silent
  done
  feed claude pre '{"session_id":"s1","tool_name":"Read","tool_input":{"file_path":"/x"}}'; silent
  feed cursor pre '{"conversation_id":"s1","tool_name":"Shell","tool_input":{"command":"ls"}}'
  [ "$output" = '{}' ]
  feed antigravity pre '{"toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}'; silent
  feed antigravity post '{"toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}'
  [ "$output" = '{}' ]
  [ ! -e "$TMPDIR/python-ran" ]
  [ ! -e "$GH_STUB/calls" ]
}

@test "a line break, a flag or a path around gh still reaches the gate" {
  opened 5 other
  local c
  for c in $'cd .\ngh pr create -t x -b y' $'gh \\\n  pr \\\n  create -t x -b y' 'gh pr new -t x -b y' \
      '/usr/bin/gh pr create -f' 'gh -R Owner/Repo pr create -f' 'gh pr -R Owner/Repo create -f' \
      'GH_PAGER= timeout 60 gh pr create -f' 'url=$(gh pr create -f)' "bash -c 'gh pr create -f'" \
      'git push -u origin HEAD && (gh pr create -f | tail -1)' 'if true; then gh pr create -f; fi'; do
    pre "$c"; denied || { echo "not denied: $c"; false; }
  done
}

@test "text that names the command is not a call" {
  opened 5 other
  local c
  for c in 'grep -rn "gh pr create" docs' 'git commit -m "the gate reads gh pr create and gh pr merge"' \
      $'cat > notes.md <<\'EOF\'\nthen gh pr create -f\nEOF' $'git commit -m "$(cat <<\'EOF\'\nsay "quoted" gh pr merge 5\nEOF\n)"' \
      '# gh pr create' 'gh pr create --help' 'gh pr create --dry-run -f' 'gh pr merge --disable-auto 5'; do
    pre "$c"; silent || { echo "not silent: $c: $output"; false; }
  done
  [ ! -e "$GH_STUB/calls" ]
}

# --- PR creation ------------------------------------------------------------------

@test "create: the first PR is allowed without a network call, and recorded" {
  pre "gh pr create -t x -b y"; silent
  [ ! -e "$GH_STUB/calls" ]
  post "gh pr create -t x -b y" $'Creating pull request\nhttps://github.com/Owner/Repo/pull/5\n'; silent
  [ "$(cat "$STATE/claude-s1")" = "$URL/5" ]
  post "gh pr create -t x -b y" "$URL/5"
  [ "$(wc -l < "$STATE/claude-s1")" -eq 1 ]
}

@test "create: a second PR in the same repo is blocked and the message names the first" {
  opened 5 other
  pre "gh pr create -t x -b y"
  denied
  [[ "$(reason)" == *"$URL/5"*"branch other"*"Separate PR:"* ]]
  pre "gh pr create -t x -b y --body-file /nonexistent"; denied
}

@test "create: another session, another repo and the same branch are not blocked" {
  opened 5 other
  bash_call pre "gh pr create -f" '{"session_id":"s2"}'; silent
  pre "gh pr create -R Owner/Else -f"; silent
  git init -q "$TMPDIR/else"; git -C "$TMPDIR/else" remote add origin git@github.com:Owner/Else.git
  pre "cd $TMPDIR/else && gh pr create -f"; silent
  opened 6 feat
  jq '.state="CLOSED"' "$GH_STUB/5.json" > "$TMPDIR/x"; mv "$TMPDIR/x" "$GH_STUB/5.json"
  pre "gh pr create -f"; silent
  pre "gh pr create -f --base release"; denied
}

@test "create: a merged or closed PR does not block and is dropped from the state" {
  opened 5 other
  for s in MERGED CLOSED; do
    jq --arg s "$s" '.state=$s' "$GH_STUB/5.json" > "$TMPDIR/x"; mv "$TMPDIR/x" "$GH_STUB/5.json"
    echo "$URL/5" > "$STATE/claude-s1"
    pre "gh pr create -f"; silent
    [ ! -s "$STATE/claude-s1" ]
  done
}

@test "create: 'Separate PR:' in the new body allows it, inline, in a heredoc or in a file" {
  opened 5 other
  pre 'gh pr create -t x --body "Separate PR: the owner wants the docs apart"'; silent
  pre $'gh pr create -t x --body "$(cat <<\'EOF\'\n## Change\n\n**Separate PR:** owner said so\nEOF\n)"'; silent
  printf 'text\n\nSeparate PR: owner said so\n' > "$TMPDIR/body.md"
  pre "gh pr create -t x --body-file $TMPDIR/body.md"; silent
  pre "B=$TMPDIR/body.md; gh pr create -t x -F \$B"; silent
  feed claude pre "$(jq -nc --arg d "$REPO" '{session_id:"s1",cwd:$d,tool_name:"mcp__t3-code__pull_request_create",
    tool_input:{title:"x",body:"a\n\nSeparate PR: owner said so"}}')"; silent
  [ ! -e "$GH_STUB/calls" ]
  pre "gh pr create -t x -b 'Separate PR: <the owner'\"'\"'s reason>'"; denied
  pre "gh pr create -t x -b 'no Separate PR: needed'"; denied
}

@test "create: gh failing, hanging or switched off allows with one warning" {
  opened 5 other
  GH_STUB_FAIL=1 pre "gh pr create -f"; warned "error connecting to api.github.com"
  GH_STUB_SLEEP=20 DEV_PROCESS_GATE_TIMEOUT=1 pre "gh pr create -f"; warned "gh timed out"
  AICODINGSETUP_SKIP_NETWORK=1 pre "gh pr create -f"; warned "network calls are switched off"
}

@test "create: the T3 tool is gated and recorded, and T3's lower-case URL still matches" {
  local t='{session_id:"s1",cwd:$d,tool_name:"mcp__t3-code__pull_request_create",tool_input:{title:"x",body:"y"}}'
  feed claude post "$(jq -nc --arg d "$REPO" "$t + {tool_response:[{type:\"text\",text:
    \"{\\\"url\\\":\\\"https://github.com/owner/repo/pull/5\\\",\\\"number\\\":5}\"}]}")"
  [ "$(cat "$STATE/claude-s1")" = https://github.com/owner/repo/pull/5 ]
  echo '{"number":5,"state":"OPEN","headRefName":"other","baseRefName":"main"}' > "$GH_STUB/5.json"
  feed claude pre "$(jq -nc --arg d "$REPO" "$t")"; denied
  pre "gh pr create -f"; denied
}

@test "record: failures, foreign output and old PRs are not recorded" {
  bash_call post "gh pr create -f" "$(jq -nc --arg u "$URL/5" '{hook_event_name:"PostToolUseFailure",
    error:"a pull request for branch feat already exists:\n\($u)"}')"
  post "gh pr view 5" "$URL/5"
  post "git commit -m 'gh pr create'" "$URL/5"
  [ ! -e "$STATE/claude-s1" ]
  # No URL in the output: gh is asked, and only a fresh PR counts.
  jq -nc --arg u "$URL/5" '{url:$u,state:"OPEN",createdAt:"2020-01-01T00:00:00Z"}' > "$GH_STUB/current.json"
  post "gh pr create -f > /dev/null" ""
  [ ! -e "$STATE/claude-s1" ]
  jq --arg t "$(date -u +%FT%TZ)" '.createdAt=$t' "$GH_STUB/current.json" > "$TMPDIR/x"; mv "$TMPDIR/x" "$GH_STUB/current.json"
  post "gh pr create -f > /dev/null" ""
  [ "$(cat "$STATE/claude-s1")" = "$URL/5" ]
}

@test "record: a PR created by a command that failed later is recorded" {
  bash_call post "gh pr create -f && gh pr checks --watch" "$(jq -nc --arg u "$URL/5" \
    '{hook_event_name:"PostToolUseFailure",error:"Exit code 8\n\($u)\nsome checks failed"}')"
  [ "$(cat "$STATE/claude-s1")" = "$URL/5" ]
}

# --- merge ------------------------------------------------------------------------

@test "merge: tier single without a recorded review is blocked with what is missing" {
  commit_lines src/a.py 50
  pr_body "no section"
  pre "gh pr merge --squash"; denied
  [[ "$(reason)" == *"tier single"*"no 'Independent review' section"*"Owner waiver:"* ]]
  pr_body "$(review 'Tier: single. Review to follow.')"
  pre "gh pr merge 7"; denied; [[ "$(reason)" == *"names no reviewer"* ]]
  pr_body "$(review 'Codex gpt-6.2-sol, high: no findings.')"
  pre "gh pr merge $URL/7 -sd"; denied; [[ "$(reason)" == *"no reviewed commit"* ]]
  pr_body "$(review 'Codex gpt-6.2-sol, high, at deadbee1234: no findings.')"
  pre "gh pr merge feat" ; [[ "$output" == *"no pull requests found"* ]]
  pre "gh pr merge"; denied; [[ "$(reason)" == *"deadbee1234"*"after a rebase"* ]]
}

@test "merge: a review of the head is enough, as a sentence, a table or a list" {
  commit_lines src/a.py 50
  local sha; sha=$(git rev-parse --short HEAD)
  local body
  for body in "Codex gpt-6.2-sol, high, at $sha: no findings." \
      $'| round | reviewer | head | P0/P1 |\n|---|---|---|---|\n| 1 | codex `gpt-6.2-sol` | '"\`$sha\`"' | 0 |' \
      $'- Reviewer: Jane Doe\n\n- Reviewed commit: '"$(git rev-parse HEAD)" \
      $'### Round 1\n\nOpus, high, '"$sha"', 2 P2, fixed in 0123456.'; do
    pr_body "$(review "$body")"
    pre "gh pr merge --squash"; silent || { echo "$body: $output"; false; }
  done
}

@test "merge: a fix commit after the reviewed commit is fine, a fix commit alone is not a review" {
  commit_lines src/a.py 50
  local reviewed; reviewed=$(git rev-parse --short HEAD)
  commit_lines src/b.py 20
  pr_body "$(review "Codex, high, reviewed \`$reviewed\`. Fixed in \`$(git rev-parse --short HEAD)\`.")"
  pre "gh pr merge"; silent
  pr_body "$(review "Codex, high: 3 P2, all fixed in $reviewed and $(git rev-parse --short HEAD).")"
  pre "gh pr merge"; denied
}

@test "merge: the base commit, tier.sh output and a pending review do not count" {
  commit_lines src/a.py 50
  local head; head=$(git rev-parse --short=7 HEAD)
  pr_body "$(review "Codex reviews from $(git rev-parse --short main).")"
  pre "gh pr merge"; denied
  pr_body "$(review "Codex.
head: $head")"
  pre "gh pr merge"; denied
  pr_body "$(review "Codex at $head, review pending")"
  pre "gh pr merge"; denied
  pr_body "$(review "<!-- codex at $head -->")"
  pre "gh pr merge"; denied
  pr_body "$(printf '## Independent review\n\nto do\n\n## Notes\n\ncodex at %s\n' "$head")"
  pre "gh pr merge"; denied
}

@test "merge: council needs a review too, none does not" {
  commit_lines src/a.py 900
  pr_body "x"; pre "gh pr merge"; denied; [[ "$(reason)" == *"tier council"* ]]
  git switch -q -c small main; commit_lines src/a.py 5
  pr_body "x"; pre "gh pr merge"; silent
}

@test "merge: the owner's waiver allows it" {
  commit_lines src/a.py 50
  pr_body $'x\n\n**Owner waiver:** merge it now'; pre "gh pr merge"; silent
  pr_body 'The owner said "merge without review".'; pre "gh pr merge"; silent
  pr_body "Owner waiver: <their words>"; pre "gh pr merge"; denied
  pr_body '<!-- Owner waiver: x -->'; pre "gh pr merge"; denied
}

@test "merge: the T3 tool is gated by number" {
  commit_lines src/a.py 50
  pr_body "x"
  feed claude pre "$(jq -nc --arg d "$REPO" '{session_id:"s1",cwd:$d,tool_name:"mcp__t3-code__pull_request_merge",
    tool_input:{number:7,repository:"Owner/Repo",expectedHeadSha:"x"}}')"; denied
  grep -q '^pr view 7 -R Owner/Repo ' "$GH_STUB/calls"
}

@test "merge: merge ask prints a reminder and does not block" {
  git switch -q main; mkdir .dev-process; echo '{"merge":"ask"}' > .dev-process/routes.json
  git add .dev-process; git commit -q -m c; git update-ref refs/remotes/origin/main HEAD
  git switch -q -c ask; commit_lines src/a.py 5
  pr_body "x"; pre "gh pr merge"; warned "merge: ask"
}

@test "merge: the head is found in another worktree, and unpushed commits on it are rated" {
  commit_lines src/a.py 5
  local pushed; pushed=$(git rev-parse HEAD)
  pr_body "x"
  git switch -q main; git worktree add -q "$TMPDIR/wt" feat
  pre "gh pr merge 7"; silent
  cd "$TMPDIR/wt"; commit_lines src/b.py 50
  pr_body "x" "$pushed"
  pre "gh pr merge 7"; denied
}

@test "merge: what cannot be rated is allowed with a warning" {
  commit_lines src/a.py 50
  pr_body "x" 0123456789012345678901234567890123456789
  pre "gh pr merge 7"; warned "not checked out"
  pr_body "x"
  GH_STUB_FAIL=1 pre "gh pr merge 7"; warned "cannot read the PR"
  pre 'gh pr merge "$(cat n)"'; warned "cannot tell which PR"
  pre 'cd "$SOMEWHERE_UNSET" && gh pr merge 7'; warned "cannot tell which PR"
  rm "$HOME/.claude/skills/review-by-harness/tier.sh"
  pre "gh pr merge 7"; warned "tier.sh could not rate"
  jq '.state="MERGED"' "$GH_STUB/7.json" > "$TMPDIR/x"; mv "$TMPDIR/x" "$GH_STUB/7.json"
  pre "gh pr merge 7"; silent
}

@test "merge: create and merge in one command is rated from the local branch" {
  commit_lines src/a.py 50
  pre "gh pr create -t x -b y && gh pr merge --squash"; denied
  pre $'gh pr create -t x --body-file - <<\'EOF\'\n## Independent review\n\ncodex at '"$(git rev-parse HEAD)"$'\nEOF\ngh pr merge --squash'
  silent
}

# --- robustness -------------------------------------------------------------------

@test "a repo with its own docs/DEV_PROCESS.md is left alone, for both gates" {
  opened 3 other
  commit_lines src/a.py 40
  pr_body "$(review 'none yet')"
  pre "gh pr create -t x -b y"; denied
  pre "gh pr merge 7 --squash"; denied
  mkdir docs; echo "# our own process" > docs/DEV_PROCESS.md
  git add docs; git commit -q -m "own process"
  pr_body "$(review 'none yet')"
  rm -f "$GH_STUB/calls"
  pre "gh pr create -t x -b y"; silent
  pre "gh pr merge 7 --squash"; silent
  [ ! -e "$GH_STUB/calls" ]
}

@test "broken input and a missing python never block" {
  feed claude pre '{"command":"gh pr create'; warned "internal error"
  feed claude pre '{"tool_name":"Bash","tool_input":"gh pr create"}'; [ "$status" -eq 0 ]
  feed antigravity pre '{"command":"gh pr create'; silent
  pre "gh pr create -t 'unclosed"; silent
  local tool; mkdir "$TMPDIR/min"
  for tool in bash cat grep; do ln -s "$(command -v $tool)" "$TMPDIR/min/$tool"; done
  pre "gh pr merge 7"
  run --separate-stderr env PATH="$TMPDIR/min" bash "$GATE" claude pre < "$TMPDIR/in.json"
  silent
  [[ "$stderr" == *"python3 is missing"* ]]
}

# --- other harnesses --------------------------------------------------------------

@test "codex: same contract as Claude, separate state" {
  opened 5 other
  H=codex pre "gh pr create -f"; silent
  mv "$STATE/claude-s1" "$STATE/codex-s1"
  H=codex pre "gh pr create -f"; denied
  # codex refuses a PreToolUse answer with continue, stopReason or suppressOutput.
  GH_STUB_FAIL=1 H=codex pre "gh pr create -f"
  jq -e 'keys == ["hookSpecificOutput","systemMessage"]' <<<"$output"
}

@test "cursor: shell and MCP calls, in Cursor's own format" {
  local c='{conversation_id:"c1",workspace_roots:[$d],tool_name:"Shell",tool_input:{command:"gh pr create -f",cwd:$d}}'
  feed cursor post "$(jq -nc --arg d "$REPO" --arg u "$URL/5" "$c + {tool_output:({output:\$u,exitCode:0}|tojson)}")"
  [ "$output" = '{}' ]
  [ "$(cat "$STATE/cursor-c1")" = "$URL/5" ]
  echo '{"number":5,"state":"OPEN","headRefName":"other","baseRefName":"main"}' > "$GH_STUB/5.json"
  feed cursor pre "$(jq -nc --arg d "$REPO" "$c")"
  jq -e '.permission == "deny" and (.agent_message | contains("/pull/5")) and .user_message == .agent_message' <<<"$output"
  feed cursor pre "$(jq -nc --arg d "$REPO" "$c + {tool_name:\"MCP:pull_request_create\",tool_input:{title:\"x\",body:\"y\"}}")"
  jq -e '.permission == "deny"' <<<"$output"
  GH_STUB_FAIL=1 feed cursor pre "$(jq -nc --arg d "$REPO" "$c")"
  jq -e '(.additional_context | contains("allowed")) and (has("permission") | not)' <<<"$output"
}

@test "antigravity: no tool output, so gh tells the new PR; deny in agy's format" {
  local c='{conversationId:"a1",cwd:"/nonexistent",error:"",toolCall:{name:"run_command",args:{CommandLine:"gh pr create -f",Cwd:$d}}}'
  jq -nc --arg u "$URL/5" --arg t "$(date -u +%FT%TZ)" '{url:$u,state:"OPEN",createdAt:$t}' > "$GH_STUB/current.json"
  feed antigravity post "$(jq -nc --arg d "$REPO" "$c")"
  [ "$output" = '{}' ]
  [ "$(cat "$STATE/antigravity-a1")" = "$URL/5" ]
  echo '{"number":5,"state":"OPEN","headRefName":"other","baseRefName":"main"}' > "$GH_STUB/5.json"
  feed antigravity pre "$(jq -nc --arg d "$REPO" "$c")"
  jq -e '.decision == "deny" and (.reason | contains("/pull/5"))' <<<"$output"
  feed antigravity pre "$(jq -nc --arg d "$REPO" "$c | .toolCall = {name:\"call_mcp_tool\",args:{ServerName:\"t3-code\",
    ToolName:\"pull_request_create\",Arguments:{title:\"x\",body:\"y\"}}} | .cwd = \$d")"
  jq -e '.decision == "deny"' <<<"$output"
  # An object without a decision would deny, so a warning goes to stderr alone.
  GH_STUB_FAIL=1 feed antigravity pre "$(jq -nc --arg d "$REPO" "$c")"
  silent; [[ "$stderr" == *"allowed"* ]]
}

@test "opencode: v1 and v2 record, block a second PR and count a child session as its parent" {
  mkdir -p "$HOME/.claude/hooks" "$TMPDIR/plugin"; cp "$GATE" "$HOME/.claude/hooks/"
  cp "$BLUEPRINT_ROOT/configs/opencode/plugins/dev-process-gate.js" "$TMPDIR/plugin/gate.mjs"
  echo '{"number":5,"state":"OPEN","headRefName":"other","baseRefName":"main"}' > "$GH_STUB/5.json"
  PLUGIN="$TMPDIR/plugin/gate.mjs" DIR="$REPO" URL="$URL/5" run node --input-type=module <<'JS'
import assert from "node:assert/strict"
import { pathToFileURL } from "node:url"
const plugin = (await import(pathToFileURL(process.env.PLUGIN))).default
assert.deepEqual(Object.keys(await import(pathToFileURL(process.env.PLUGIN))), ["default"])
const args = { command: "gh pr create -f" }
const v1 = await plugin.server({
  directory: process.env.DIR,
  client: { session: { get: async ({ path }) => ({ data: { id: path.id, parentID: path.id === "kid" ? "one" : undefined } }) } },
})
await v1["tool.execute.before"]({ tool: "bash", sessionID: "kid" }, { args })
await v1["tool.execute.after"]({ tool: "bash", sessionID: "kid", args }, { output: process.env.URL + "\n" })
await assert.rejects(v1["tool.execute.before"]({ tool: "bash", sessionID: "one" }, { args }), /pull\/5/)
await assert.rejects(v1["tool.execute.before"]({ tool: "t3-code_pull_request_create", sessionID: "one" },
  { args: { title: "x", body: "y" } }), /pull\/5/)
await v1["tool.execute.before"]({ tool: "bash", sessionID: "one" }, { args: { command: "ls" } })
const hooks = {}
await plugin.setup({ location: { directory: process.env.DIR }, session: { get: async () => ({}) },
  tool: { hook: async (name, fn) => { hooks[name] = fn } } })
await hooks["execute.before"]({ tool: "shell", sessionID: "two", input: args })
await hooks["execute.after"]({ tool: "shell", sessionID: "two", input: args, content: [{ type: "text", text: process.env.URL }] })
await assert.rejects(hooks["execute.before"]({ tool: "shell", sessionID: "two", input: args }), /pull\/5/)
JS
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(cat "$STATE/opencode-one")" = "$URL/5" ]
  [ "$(cat "$STATE/opencode-two")" = "$URL/5" ]
}

@test "pi: records, blocks a second PR and ignores other calls" {
  node -e 'process.exit(process.features.typescript ? 0 : 1)' 2>/dev/null || skip "node cannot load TypeScript"
  mkdir -p "$HOME/.claude/hooks" "$TMPDIR/pi"; cp "$GATE" "$HOME/.claude/hooks/"
  sed "s|{{HOME}}|$HOME|g" "$BLUEPRINT_ROOT/configs/pi/extensions/dev-process-gate.ts" > "$TMPDIR/pi/gate.mts"
  echo '{"number":5,"state":"OPEN","headRefName":"other","baseRefName":"main"}' > "$GH_STUB/5.json"
  EXT="$TMPDIR/pi/gate.mts" DIR="$REPO" URL="$URL/5" run --separate-stderr node --input-type=module <<'JS'
import assert from "node:assert/strict"
import { pathToFileURL } from "node:url"
const on = {}
;(await import(pathToFileURL(process.env.EXT))).default({ on: (name, fn) => { on[name] = fn } })
const ctx = { cwd: process.env.DIR, hasUI: false, sessionManager: { getSessionId: () => "p1" } }
const call = { toolName: "bash", input: { command: "gh pr create -f" } }
assert.equal(await on.tool_call(call, ctx), undefined)
await on.tool_result({ ...call, isError: false, content: [{ type: "text", text: process.env.URL }] }, ctx)
const answer = await on.tool_call(call, ctx)
assert.equal(answer.block, true)
assert.match(answer.reason, /pull\/5/)
assert.equal(await on.tool_call({ toolName: "bash", input: { command: "ls" } }, ctx), undefined)
JS
  [ "$status" -eq 0 ] || { echo "$stderr"; false; }
  [ "$(cat "$STATE/pi-p1")" = "$URL/5" ]
}

# --- wiring -----------------------------------------------------------------------

@test "registered for every harness and in every deploy list" {
  local r="$BLUEPRINT_ROOT" row
  [ -x "$GATE" ]
  jq -e '[.hooks | to_entries[] | .key as $e | .value[] | .matcher as $m | .hooks[]
      | select(.command | contains("dev-process-gate.sh")) | [$e, $m, (.command | split(" ") | .[-2:] | join(" ")), .timeout]]
    == [["PreToolUse","^(Bash|mcp__t3[-_]code__pull_request_(create|merge))$","claude pre",60],
        ["PostToolUse","^(Bash|mcp__t3[-_]code__pull_request_create)$","claude post",60],
        ["PostToolUseFailure","^(Bash|mcp__t3[-_]code__pull_request_create)$","claude post",60]]' "$r/configs/claude/settings.json"
  jq -e '[.hooks | to_entries[] | .key as $e | .value[] | select(.command | contains("dev-process-gate.sh"))
      | [$e, (.command | split(" ") | .[-2:] | join(" ")), has("failClosed")]]
    == [["preToolUse","cursor pre",false],["postToolUse","cursor post",false],["postToolUseFailure","cursor post",false]]' \
    "$r/configs/cursor/hooks.json"
  jq -e '."aicoding-guard-process" | keys == ["PostToolUse","PreToolUse"]
    and (.PreToolUse[0].hooks[0].command | endswith("antigravity pre"))
    and (.PostToolUse[0].hooks[0].command | endswith("antigravity post"))' "$r/configs/antigravity/hooks.json"
  # agy runs groups in name order: the secrets guard first, the kanban hook last.
  jq -e 'keys | index("aicoding-guard") < index("aicoding-guard-process")
    and index("aicoding-guard-process") < index("aicoding-kanban")' "$r/configs/antigravity/hooks.json"
  grep -q 'hooks/dev-process-gate.sh codex pre' "$r/configs/codex/requirements.toml"
  grep -q 'hooks/dev-process-gate.sh codex post' "$r/configs/codex/requirements.toml"
  grep -q 'dev-process-gate.sh' "$r/lib/codex-managed.sh"
  grep -q '"dev-process-gate.sh"' "$r/lib/provision-managed-files.sh"
  for row in '.claude/hooks/dev-process-gate.sh|owned|configs/claude/hooks/dev-process-gate.sh' \
      '.pi/agent/extensions/dev-process-gate.ts|owned|configs/pi/extensions/dev-process-gate.ts' \
      '.config/opencode/plugins/dev-process-gate.js|owned|configs/opencode/plugins/dev-process-gate.js'; do
    grep -qF "\$HOME/$row" "$r/lib/blueprint-deploy.sh"
  done
}
