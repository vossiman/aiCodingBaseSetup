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

  # gh pr view <pr>: $TMPDIR/gh/<last path part of pr, or "current">.json.
  # Like gh 2.45.0, it refuses JSON fields that version does not have; the
  # list holds the fields the hook asks for.
  export GH_STUB="$TMPDIR/gh"; mkdir -p "$GH_STUB"
  cat > "$TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_STUB/calls"
[ -z "${GH_STUB_SLEEP:-}" ] || exec sleep "$GH_STUB_SLEEP"
[ -z "${GH_STUB_FAIL:-}" ] || { echo "error connecting to api.github.com" >&2; exit 1; }
[ "$1 $2" = "pr view" ] || { echo "unexpected gh call: $*" >&2; exit 64; }
case "${3:-}" in -R|--repo) echo "argument required when using the --repo flag" >&2; exit 1 ;; esac
prev=
for arg in "$@"; do
  if [ "$prev" = --json ]; then
    for field in ${arg//,/ }; do
      case $field in
        url|state|body|number|createdAt|baseRefName|headRefName|headRefOid) ;;
        *) echo "Unknown JSON field: \"$field\"" >&2; exit 1 ;;
      esac
    done
  fi
  prev=$arg
done
pr=current; case "${3:-}" in -*|'') ;; *) pr=${3##*/} ;; esac
cat "$GH_STUB/$pr.json" 2>/dev/null || { echo "no pull requests found for branch \"$pr\"" >&2; exit 1; }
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
t3() { # <phase> <create|merge> <tool_input json> [extra json]
  feed claude "$1" "$(jq -nc --arg d "$REPO" --arg n "mcp__t3-code__pull_request_$2" --argjson i "$3" --argjson x "${4:-{\}}" \
    '{session_id:"s1",cwd:$d,tool_name:$n,tool_input:$i} + $x')"
}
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
set_json() { jq "$2" "$1" > "$TMPDIR/x"; mv "$TMPDIR/x" "$1"; }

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
# the record line of one reviewer: reviewed [commit] [reviewer]
reviewed() { printf 'Reviewed: %s @ %s' "${2:-codex gpt-6.2-sol}" "${1:-$(git rev-parse HEAD)}"; }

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

# --- plain and complex commands ---------------------------------------------------

@test "plain commands are read: gh pr create in any spelling after an optional cd" {
  opened 5 other
  local c
  for c in 'gh pr new -t x -b y' '/usr/bin/gh pr create -f' 'gh -R Owner/Repo pr create -f' \
      'gh pr -R Owner/Repo create -f' "cd $REPO && gh pr create -f" 'git push -u origin HEAD && gh pr create -f' \
      'echo one; gh pr create -t x -b y' $'gh\tpr create -f' 'cd . ; gh pr create -f' "cd $REPO"$'\ngh pr create -f'; do
    pre "$c"; denied && [[ "$(reason)" == *"already has $URL/5 open (branch other)"* ]] || { echo "not denied: $c"; false; }
  done
  # Only a plain call's body is read, so this shows that a cd on its own line leaves the call plain.
  pre "cd $REPO"$'\ngh pr create -t x -b "Separate PR: owner said so"'; silent
}

@test "plain commands: output handling after a command does not make it complex" {
  opened 5 other
  local c
  # The body of a complex create is not read, so these would be denied.
  for c in 'gh pr create -t x -b "Separate PR: owner said so" 2>&1 | tail -1' \
      'git push -q -u origin HEAD 2>&1 | tail -2 && gh pr create -t x -b "Separate PR: owner said so" > /dev/null' \
      'gh pr create -t x -b "Separate PR: owner said so" 2>/dev/null | grep -v "^$" | head -3'; do
    pre "$c"; silent || { echo "not silent: $c: $output"; false; }
  done
  # Quoted text is no output handling, and no other pipe or redirect is.
  for c in 'gh pr create -t "x | tail" -b "Separate PR: owner said so"' \
      'gh pr create -t x -b "Separate PR: owner said so" | tee log' \
      'gh pr create -t x -b "Separate PR: owner said so" 2> errors.log' \
      'gh pr create -t x -b "Separate PR: owner said so" | grep "$(cat pattern)"'; do
    pre "$c"; denied || { echo "not denied: $c"; false; }
  done
}

@test "plain commands: text that names gh pr create is data, not a call" {
  opened 5 other
  local c
  for c in 'grep -rn "gh pr create" docs' 'git commit -m "the gate reads gh pr create and gh pr merge"' \
      '# gh pr create' 'gh pr create --help' 'gh pr create --dry-run -f' 'gh pr merge --disable-auto 5'; do
    pre "$c"; silent || { echo "not silent: $c: $output"; false; }
  done
  [ ! -e "$GH_STUB/calls" ]
}

@test "complex create: allowed without an open PR, denied with one, with the way out" {
  local c complex=(
    $'cd /nonexistent\ngh pr create -f' $'gh \\\n  pr \\\n  create -t x -b y' 'GH_PAGER= timeout 60 gh pr create -f'
    'url=$(gh pr create -f)' "bash -c 'gh pr create -f'" 'git push && (gh pr create -f | tail -1)'
    'if true; then gh pr create -f; fi' 'gh pr create -t x -b "$BODY"' 'cd /nonexistent && gh pr create -f'
    'sudo gh pr create -f' 'gh pr create -f || true' 'gh pr create -f | tee log' 'gh pr create -f & wait'
    $'gh pr create -t x --body "$(cat <<\'EOF\'\nsome body\nEOF\n)"' 'env GH_PAGER= gh -R Owner/Repo pr create -f'
    'echo y | xargs /usr/bin/gh pr create -f' 'if ! gh pr create -f; then true; fi' 'sh -lc "gh pr new -f"')
  for c in "${complex[@]}"; do
    pre "$c"; silent || { echo "not silent: $c: $output"; false; }
  done
  [ ! -e "$GH_STUB/calls" ]
  opened 5 other
  for c in "${complex[@]}"; do
    pre "$c"; denied || { echo "not denied: $c"; false; }
    [[ "$(reason)" == *"$URL/5"*"Push to that branch"*"plain command with --body-file <file>, or use the T3 tool"*"Separate PR:"* ]]
  done
  # Its 'Separate PR:' line is not read: only a plain call's body is.
  pre $'gh pr create -t x -F - <<EOF\nSeparate PR: owner said so\nEOF'; denied
}

@test "complex command: words about gh pr create or merge are not a call" {
  opened 5 other
  local c
  for c in $'git commit -F - <<\'EOF\'\nthis mentions gh pr create and gh pr merge\nEOF' \
      $'git commit -m "$(cat <<\'EOF\'\nDocs: run `gh pr merge 7` after `gh pr create -f`\nEOF\n)"' \
      'grep -rn "gh pr create" docs | head -3' 'echo "we never run gh pr merge here" > notes.txt' \
      'gh pr view 5 --json state | grep -c merge' 'rg -n "gh pr (create|merge)" skills | wc -l'; do
    pre "$c"; silent || { echo "not silent: $c: $output"; false; }
  done
  [ ! -e "$GH_STUB/calls" ]
}

@test "complex create: a merged PR does not count, and gh trouble allows with a warning" {
  opened 5 other
  set_json "$GH_STUB/5.json" '.state="MERGED"'
  pre 'gh pr create -f | tee log'; silent
  [ ! -s "$STATE/claude-s1" ]
  opened 6 other
  GH_STUB_FAIL=1 pre 'gh pr create -f | tee log'; warned "cannot check whether $URL/6 is still open"
}

@test "complex merge: allowed with one warning that says how to get it checked" {
  commit_lines src/a.py 50
  pr_body "x"
  local c
  for c in 'gh pr merge 7 | tee log' 'GH_REPO=Owner/Repo gh pr merge 7' 'gh pr merge "$(cat n)"' \
      'cd "$SOMEWHERE_UNSET" && gh pr merge 7' $'gh pr merge 7 \\\n  --squash' 'timeout 60 gh pr merge 7' \
      'gh pr merge 7 --match-head-commit "$H" 2>&1 | tail -1' 'git pull | wc -l; gh pr merge 7' \
      'gh pr merge 7 > merge.log' 'gh pr merge 7 2> errors.log' 'gh pr merge 7 | grep "$(cat pattern)"' \
      'gh pr merge 7>/dev/null' 'gh pr merge 7 --subject "a | tail b" | tail -1' 'gh pr merge 7 & wait'; do
    pre "$c"; warned "the merge was not checked because the command is not a plain gh pr merge call; a plain call or the T3 tool gets it checked." \
      || { echo "$c: $output"; false; }
  done
  [ ! -e "$GH_STUB/calls" ]
}

@test "complex merge: output handling counts only as a word of its own in its usual spelling" {
  commit_lines src/a.py 50
  pr_body "x"
  local c
  # In the first one the shell passes 2 as the PR, and in the last one the rest is a comment.
  for c in 'gh pr merge 2&>/dev/null' 'gh pr merge 7 --squash>/dev/null' 'gh pr merge 7 3>/dev/null' \
      'gh pr merge 7 | tail 3>/dev/null' 'gh pr merge 7 | tail>/dev/null' 'gh pr merge 7 2>"/dev/null"' \
      'gh pr merge 7 | tail -1 > merge.log' 'gh pr merge 7 | tail -n "$N"' 'gh pr merge 7 | tail -1 | tee log' \
      'gh pr merge 7 | tail -1 # keep logs; gh pr merge 8 is not needed' \
      $'gh pr merge 7 | tail -1 \\\n# See the next PR; gh pr merge 8 is not needed' \
      $'gh pr merge 7 | tail \\\n  -1' $'gh pr merge 7 2>&1 \\\n  | tail -1' 'gh pr merge 7 | grep "$[1 + 1]"'; do
    pre "$c"; warned "the merge was not checked because the command is not a plain gh pr merge call" \
      || { echo "$c: $output"; false; }
  done
  [ ! -e "$GH_STUB/calls" ]
}

@test "plain commands: a quoted ; or && is an argument, not the end of a command" {
  commit_lines src/a.py 50
  pr_body "$(review "$(reviewed)")"
  local c
  for c in 'gh pr merge --subject ";" 7' 'gh pr merge --subject "a && b" 7 2>&1 | tail -1' 'gh pr merge -t \; 7' \
      "gh pr merge --subject '&' 7; git pull"; do
    rm -f "$GH_STUB/calls"
    pre "$c"; silent || { echo "$c: $output"; false; }
    grep -q '^pr view 7 --json' "$GH_STUB/calls" || { echo "PR 7 was not looked up: $c"; cat "$GH_STUB/calls"; false; }
  done
  # An operator that is no && or ; still makes the command complex.
  pre 'git pull ;; gh pr merge 7'; warned "the merge was not checked because the command is not a plain gh pr merge call"
}

@test "merge: output handling after the call does not make it complex" {
  commit_lines src/a.py 50
  local c tails=(
    'gh pr merge 7 --squash 2>&1 | tail -2' 'gh pr merge 7 2>/dev/null' 'gh pr merge 7 > /dev/null 2>&1'
    'gh pr merge 7 &>/dev/null' 'gh pr merge 7 | cat' 'gh pr merge 7 2>&1 | grep -v "^$" | head -3'
    'gh pr merge 7 --squash >>/dev/null 2>&1' 'gh pr merge 7 |& tail -1' 'gh pr merge 7 2>&1|tail -n 3'
    'gh pr merge 7 | tail -1 2>/dev/null' "gh pr merge 7 | grep -v 'a # b' | cat"
    "gh pr merge 7 2>&1 | grep -vE 'Projects \\(classic\\)|^remote:' | tail -2 && git pull -q 2>&1 | tail -1")
  pr_body "no line"
  for c in "${tails[@]}"; do
    pre "$c"; denied && [[ "$(reason)" == *"needs a review before the merge"* ]] || { echo "$c: $output"; false; }
  done
  pr_body "$(review "$(reviewed)")"
  for c in "${tails[@]}"; do
    pre "$c"; silent || { echo "$c: $output"; false; }
  done
  # After another command it is still denied.
  pre 'git pull 2>&1 | tail -1; gh pr merge 7'; denied
  [[ "$(reason)" == *"a merge after another command cannot be checked"* ]]
}

@test "merge: a plain merge that the command starts with is checked whatever follows it" {
  commit_lines src/a.py 50
  local c first=(
    'gh pr merge 7 --squash 2>&1 | tail -2; gh pr view 7 --json state -q .state; H=$(git rev-parse HEAD); echo "$H"'
    $'gh pr merge 7 --squash\ngit pull | wc -l\nfor b in a b; do git branch -D "$b"; done'
    "cd $REPO"$'\ngh pr merge 7 || echo "failed $?"'
    $'gh pr merge 7 --subject "a; b" && python3 - <<\'PY\'\nprint("merged")\nPY')
  pr_body "no line"
  for c in "${first[@]}"; do
    pre "$c"; denied && [[ "$(reason)" == *"needs a review before the merge"* ]] || { echo "$c: $output"; false; }
  done
  pr_body "$(review "$(reviewed)")"
  for c in "${first[@]}"; do
    pre "$c"; silent || { echo "$c: $output"; false; }
  done
  # A merge further down is not read, and a create further down is a complex create.
  pre 'gh pr merge 7; H=$(date); gh pr merge 8'; warned "the merge was not checked because the command is not a plain gh pr merge call"
  opened 5 other
  pre 'gh pr merge 7 --squash; gh pr create -f | tee log'; denied; [[ "$(reason)" == *"already has $URL/5 open"* ]]
  # The first command has to be plain itself.
  pre $'gh pr merge 7 --subject "$T"\ngit pull'; warned "the merge was not checked because the command is not a plain gh pr merge call"
}

@test "a leading cd moves the call before plain or complex is decided" {
  opened 5 other
  git init -q "$TMPDIR/my else"; git -C "$TMPDIR/my else" remote add origin git@github.com:Owner/Else.git
  local c
  for c in "cd '$TMPDIR/my else' && gh pr create -t x -b \"\$BODY\"" "cd \"$TMPDIR/my else\" && gh pr create -f" \
      "cd '../my else' && gh pr create -f | tail -1"; do
    pre "$c"; silent || { echo "$c: $output"; false; }
  done
  pre "cd '$TMPDIR/my else'; gh pr create -f"; silent
  pre "cd ../repo && gh pr create -t x -b \"\$BODY\""; denied
  pre 'cd /nonexistent && gh pr create -t x -b "$BODY"'; denied
  # The shell expands a ~ only where it is not quoted, and an empty path stays where the call is.
  git init -q "$HOME/else"; git -C "$HOME/else" remote add origin git@github.com:Owner/Else.git
  pre 'cd ~/else && gh pr create -f'; silent
  pre $'cd ~/else\ngh pr create -f'; silent
  for c in 'cd "~/else" && gh pr create -f' "cd '~/else'"$'\ngh pr create -f' "cd '' && gh pr create -f" \
      'cd ""'$'\ngh pr create -f' 'cd "" ; gh pr create -f'; do
    pre "$c"; denied && [[ "$(reason)" == *"already has $URL/5 open"* ]] || { echo "$c: $output"; false; }
  done
  # A quoted ~ that names a directory here is that directory.
  git init -q "$REPO/~/else"; git -C "$REPO/~/else" remote add origin git@github.com:Owner/Else.git
  pre 'cd "~/else" && gh pr create -f'; silent
  # A merge after an empty cd is checked in the directory of the call.
  commit_lines src/a.py 50
  pr_body "no line"
  pre "cd '' && gh pr merge 7"; denied; [[ "$(reason)" == *"needs a review before the merge"* ]]
}

@test "plain commands: a word that starts with # makes the command complex" {
  commit_lines src/a.py 50
  pr_body "x"
  pre 'gh pr merge --squash # note'; warned "the merge was not checked because the command is not a plain gh pr merge call"
  [ ! -e "$GH_STUB/calls" ]
}

@test "complex command: a keyword counts as a command start only after a real one" {
  opened 5 other
  local c
  for c in "grep -F 'if gh pr create fails' README.md | head" "grep -c 'then gh pr create' x > n" \
      'echo "do ! gh pr create" | wc -l'; do
    pre "$c"; silent || { echo "not silent: $c: $output"; false; }
  done
  for c in 'if true; then gh pr create -f; fi' 'if ! gh pr create -f; then true; fi' \
      $'while true\ndo gh pr create -f; done'; do
    pre "$c"; denied || { echo "not denied: $c"; false; }
  done
}

@test "GH_REPO names the repository of a shell call, not of a T3 call" {
  opened 5 other
  GH_REPO=Owner/Else pre "gh pr create -f"; silent
  GH_REPO=Owner/Else pre "gh pr create -f | tail -1"; silent
  GH_REPO=Owner/Else t3 pre create '{"title":"x","body":"y"}'; denied
  pre "gh pr create -f"; denied
  commit_lines src/a.py 50
  pr_body "x"
  GH_REPO=Other/Repo pre "gh pr merge 7"; warned "other/repo is not the repository behind origin"
}

@test "create: a gh-resolved value that is not a repository is passed over" {
  opened 5 other
  git config remote.origin.gh-resolved other
  pre "gh pr create -f"; denied
}

@test "a body file is opened only for a create while the session has an open PR" {
  # A path with a NUL byte cannot be opened: trying it would cost the check.
  nul() { bash_call "$1" "" "$(jq -nc --arg c "$2" --argjson x "${3:-{\}}" '{tool_input:{command:($c + "\u0000x")}} + $x')"; }
  commit_lines src/a.py 50
  pr_body "x"
  nul pre "gh pr merge 7 -F a"; denied
  nul pre "gh pr create -t x -F a"; silent
  nul post "gh pr create -t x -F a" "$(jq -nc --arg o "$URL/5" '{tool_response:{stdout:$o}}')"
  [ "$(cat "$STATE/claude-s1")" = "$URL/5" ]
  echo '{"number":5,"state":"OPEN","headRefName":"other","baseRefName":"main"}' > "$GH_STUB/5.json"
  nul pre "gh pr create -t x -F a"; denied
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
  set_json "$GH_STUB/5.json" '.state="CLOSED"'
  pre "gh pr create -f"; silent
  pre "gh pr create -f --base release"; denied
}

@test "create: after another command a create is no retry of the open PR" {
  opened 5 feat
  pre "gh pr create -f"; silent
  pre "git switch next && gh pr create -f"; denied
  [[ "$(reason)" == *"$URL/5"*"Push to that branch"* ]]
}

@test "create: a body file is not trusted after another command of the same call" {
  opened 5 other
  printf 'Separate PR: owner said so\n' > "$TMPDIR/body.md"
  pre "gh pr create -t x -F $TMPDIR/body.md"; silent
  pre "cp a b && gh pr create -t x -F $TMPDIR/body.md"; denied
  [[ "$(reason)" == *"its own plain command with --body-file"* ]]
}

@test "create: an unreadable recorded PR does not hide another open one" {
  opened 5 other
  opened 6 more
  rm "$GH_STUB/5.json"
  pre "gh pr create -t x -b y"; denied
  [[ "$(reason)" == *"$URL/6"* ]]
}

@test "record: a create with -R and no output is looked up by the current branch" {
  jq -nc --arg u "$URL/5" --arg t "$(date -u +%FT%TZ)" '{url:$u,state:"OPEN",createdAt:$t}' > "$GH_STUB/feat.json"
  post "gh pr create -R Owner/Repo -f" ""
  [ "$(cat "$STATE/claude-s1")" = "$URL/5" ]
  grep -q '^pr view feat -R Owner/Repo ' "$GH_STUB/calls"
}

@test "record: old state files of the gate are removed, other files are left alone" {
  mkdir -p "$STATE"
  touch -d '70 days ago' "$STATE/claude-old" "$STATE/notes.txt"
  post "gh pr create -t x -b y" "$URL/5"
  [ ! -e "$STATE/claude-old" ]
  [ -e "$STATE/notes.txt" ]
  [ "$(cat "$STATE/claude-s1")" = "$URL/5" ]
}

@test "create: a merged or closed PR does not block and is dropped from the state" {
  opened 5 other
  for s in MERGED CLOSED; do
    set_json "$GH_STUB/5.json" ".state=\"$s\""
    echo "$URL/5" > "$STATE/claude-s1"
    pre "gh pr create -f"; silent
    [ ! -s "$STATE/claude-s1" ]
  done
}

@test "create: 'Separate PR:' in the new body allows it, inline, in a file or through T3" {
  opened 5 other
  pre 'gh pr create -t x --body "Separate PR: the owner wants the docs apart"'; silent
  printf 'text\n\n**Separate PR:** owner said so\n' > "$TMPDIR/body.md"
  pre "gh pr create -t x --body-file $TMPDIR/body.md"; silent
  cp "$TMPDIR/body.md" body.md
  pre "gh pr create -t x -F body.md"; silent
  pre "cd $TMPDIR && gh pr create -t x --body-file=body.md -R Owner/Repo"; silent
  pre "gh pr create -t x -b '**Separate PR**: owner said so'"; silent
  t3 pre create '{"title":"x","body":"a\n\nSeparate PR: owner said so"}'; silent
  [ ! -e "$GH_STUB/calls" ]
  pre "gh pr create -t x -b 'Separate PR: <the owner'\"'\"'s reason>'"; denied
  pre "gh pr create -t x -b 'no Separate PR: needed'"; denied
  pre "gh pr create -t 'Separate PR: in the title' -b y"; denied
  pre "echo 'Separate PR: owner'; gh pr create -t x -b y"; denied
  printf 'text\n\n<!--\nSeparate PR: owner said so\n-->\n' > "$TMPDIR/hidden.md"
  pre "gh pr create -t x -F $TMPDIR/hidden.md"; denied
  printf 'text\n\n```\nSeparate PR: owner said so\n```\n' > "$TMPDIR/fenced.md"
  pre "gh pr create -t x -F $TMPDIR/fenced.md"; denied
  t3 pre create '{"title":"x","body":"<!-- Separate PR: owner said so -->"}'; denied
}

@test "create: a body file that is not a regular file is unknown, and nothing hangs" {
  opened 5 other
  mkfifo "$TMPDIR/body.fifo"
  jq -nc --arg c "gh pr create -t x -F $TMPDIR/body.fifo" --arg d "$REPO" \
    '{session_id:"s1",cwd:$d,tool_name:"Bash",tool_input:{command:$c}}' > "$TMPDIR/in.json"
  run --separate-stderr timeout 20 bash "$GATE" claude pre < "$TMPDIR/in.json"
  denied
  pre "gh pr create -t x -F $TMPDIR"; denied
  pre "gh pr create -t x -F -"; denied
}

@test "create: the body of --fill is unknown, so commit messages carry no 'Separate PR:'" {
  opened 5 other
  git commit -q --allow-empty -m $'x\n\nSeparate PR: owner said so'
  pre "gh pr create --fill"; denied
  pre "gh pr create --fill-first"; denied
  pre "gh pr create -f"; denied
}

@test "create: a second create in the same plain command is blocked" {
  pre "gh pr create -t a -b y && git switch -c two && gh pr create -t b -b y"; denied
  [[ "$(reason)" == *"creates two in owner/repo"*"Separate PR:"* ]]
  pre "gh pr create -t a -b y; gh pr create -t b -b y"; denied
  pre "gh pr create -t a -b y && gh pr create -t b -b 'Separate PR: the owner wants it'"; silent
  pre "gh pr create -t a -b y && gh pr create -R Owner/Else -t b -b y"; silent
  [ ! -e "$GH_STUB/calls" ]
}

@test "create: an omitted base is the default branch, so another base is no retry" {
  opened 6 feat
  set_json "$GH_STUB/6.json" '.baseRefName="release"'
  pre "gh pr create --head feat --fill"; denied
  pre "gh pr create --head feat --fill --base release"; silent
  # Another fork's branch of the same name is a new PR.
  pre "gh pr create --head fork:feat --fill --base release"; denied
  # gh 2.45.0 does not honor gh-merge-base, so the hook does not either.
  git config branch.feat.gh-merge-base release
  pre "gh pr create -f"; denied
  git config --unset branch.feat.gh-merge-base
  git symbolic-ref --delete refs/remotes/origin/HEAD
  pre "gh pr create -f"; warned "cannot tell the base"
  # T3 returns the branch's PR when no base is given.
  t3 pre create '{"title":"x","body":"y"}'; silent
}

@test "create: a PR in another repository than origin is not judged here" {
  post "gh pr create -R Owner/Else -f" https://github.com/Owner/Else/pull/5
  pre "gh pr create -R Owner/Else -f"; warned "owner/else is not the repository behind origin"
  pre "gh pr create -f"; silent
  pre "gh pr create -R 'not a repo' -f"; warned "cannot tell which repository this PR is for"
  [ ! -e "$GH_STUB/calls" ]
}

@test "create: gh failing, hanging or switched off allows with one warning" {
  opened 5 other
  GH_STUB_FAIL=1 pre "gh pr create -f"; warned "gh failed with exit code 1"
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

# --- record -----------------------------------------------------------------------

@test "record: failures, foreign output and old PRs are not recorded" {
  bash_call post "gh pr create -f" "$(jq -nc --arg u "$URL/5" '{hook_event_name:"PostToolUseFailure",
    error:"a pull request for branch feat already exists:\n\($u)"}')"
  post "gh pr view 5" "$URL/5"
  post "git commit -m 'gh pr create'" "$URL/5"
  [ ! -e "$STATE/claude-s1" ]
  # A create with output handling: gh is asked once, and only a fresh PR counts.
  jq -nc --arg u "$URL/5" '{url:$u,state:"OPEN",createdAt:"2020-01-01T00:00:00Z"}' > "$GH_STUB/current.json"
  post "gh pr create -f > /dev/null" ""
  [ ! -e "$STATE/claude-s1" ]
  set_json "$GH_STUB/current.json" ".createdAt=\"$(date -u +%FT%TZ)\""
  post "gh pr create -f > /dev/null" ""
  [ "$(cat "$STATE/claude-s1")" = "$URL/5" ]
  [ "$(grep -c '^pr view --json url,state,createdAt$' "$GH_STUB/calls")" -eq 2 ]
}

@test "record: a failed create does not adopt a fresh PR of the branch" {
  jq -nc --arg u "$URL/5" --arg t "$(date -u +%FT%TZ)" '{url:$u,state:"OPEN",createdAt:$t}' > "$GH_STUB/current.json"
  local exists="a pull request for branch \"feat\" into branch \"main\" already exists:"
  bash_call post "gh pr create -f" '{"hook_event_name":"PostToolUseFailure","error":"Exit code 1\nno commits"}'
  post "gh pr create -f || true" "$exists
$URL/5"
  post "gh pr create -f; true" "pull request create failed: GraphQL: No commits between main and feat"
  post "gh pr view 5 --json url -q .url; gh pr create -f; true" "$URL/5
pull request create failed: GraphQL: No commits between main and feat"
  bash_call post "gh pr create -f" '{"tool_response":{"output":"no","metadata":{"exit":1}}}'
  bash_call post "gh pr create -f" '{"tool_response":"Process exited with code 1\nOutput:\nno"}'
  H=codex bash_call post "gh pr create -f" '{"tool_response":{"output":"no","exit_code":1}}'
  feed cursor post "$(jq -nc --arg d "$REPO" '{conversation_id:"s1",workspace_roots:[$d],tool_name:"Shell",
    tool_input:{command:"gh pr create -f"},tool_output:({output:"no",exitCode:1}|tojson)}')"
  [ -z "$(ls "$STATE" 2>/dev/null)" ]
  [ ! -e "$GH_STUB/calls" ]
}

@test "record: T3's answer with created false is not this session's PR" {
  local a='{"created":false,"url":"https://github.com/owner/repo/pull/5"}'
  jq -nc --arg u "$URL/5" --arg t "$(date -u +%FT%TZ)" '{url:$u,state:"OPEN",createdAt:$t}' > "$GH_STUB/current.json"
  t3 post create '{"title":"x","body":"y"}' "{\"tool_response\":$a}"
  t3 post create '{"title":"x","body":"y"}' "$(jq -nc --arg a "$a" '{tool_response:[{type:"text",text:$a}]}')"
  t3 post create '{"title":"x","body":"y"}' "$(jq -nc --arg a "$a" '{tool_response:{content:[{type:"text",text:$a}]}}')"
  t3 post create '{"title":"x","body":"y"}' '{"tool_response":{"isError":true,"content":[{"type":"text","text":"no"}]}}'
  [ ! -e "$STATE/claude-s1" ]
  t3 post create '{"title":"x","body":"y"}' "$(jq -nc --arg a "$a" \
    '{tool_response:[{type:"text",text:($a | fromjson | .created=true | .body="after https://github.com/a/b/pull/1" | tojson)}]}')"
  [ "$(cat "$STATE/claude-s1")" = https://github.com/owner/repo/pull/5 ]
}

@test "record: with more gh calls than creates, gh tells which PR is new" {
  jq -nc --arg u "$URL/9" --arg t "$(date -u +%FT%TZ)" '{url:$u,state:"OPEN",createdAt:$t}' \
    | tee "$GH_STUB/current.json" > "$GH_STUB/topic.json"
  post "gh pr view 5 --json url -q .url && gh pr create --fill" "$URL/5
$URL/9"
  [ "$(cat "$STATE/claude-s1")" = "$URL/9" ]
  rm "$STATE/claude-s1"
  post "gh pr view 5 --json url -q .url && gh pr create --fill --head topic" "$URL/5
$URL/9"
  grep -q '^pr view topic ' "$GH_STUB/calls"
  [ "$(cat "$STATE/claude-s1")" = "$URL/9" ]
  rm "$STATE/claude-s1"
  # Nothing is guessed when gh cannot tell.
  GH_STUB_FAIL=1 post "gh pr view 5 --json url -q .url && gh pr create --fill" "$URL/5
$URL/9"
  [ ! -e "$STATE/claude-s1" ]
}

@test "record: a complex command and one with output handling take no URL from their output" {
  jq -nc --arg u "$URL/5" '{url:$u,state:"OPEN",createdAt:"2020-01-01T00:00:00Z"}' > "$GH_STUB/current.json"
  post "gh pr view --json url -q .url || gh pr create --fill" "$URL/5"
  [ ! -e "$STATE/claude-s1" ]
  GH_STUB_FAIL=1 post 'gh pr create -f | tee log' "$URL/6"
  [ ! -e "$STATE/claude-s1" ]
  # A filter may print another file, so gh tells which PR the create made.
  GH_STUB_FAIL=1 post 'gh pr create -f | cat notes.md' "$URL/6"
  [ ! -e "$STATE/claude-s1" ]
  set_json "$GH_STUB/current.json" ".createdAt=\"$(date -u +%FT%TZ)\""
  post 'gh pr create -f 2>&1 | tail -1' "$URL/6"
  [ "$(cat "$STATE/claude-s1")" = "$URL/5" ]
}

@test "record: calls that record at the same time lose nothing" {
  local n
  for n in $(seq 1 12); do
    jq -nc --arg o "$URL/$n" --arg d "$REPO" '{session_id:"s1",cwd:$d,tool_name:"Bash",
      tool_input:{command:"gh pr create -f"},tool_response:{stdout:$o}}' > "$TMPDIR/in.$n"
  done
  for n in $(seq 1 12); do bash "$GATE" claude post < "$TMPDIR/in.$n" 3>&- & done
  wait
  [ "$(sort -u "$STATE/claude-s1" | wc -l)" -eq 12 ]
  [ "$(ls "$STATE")" = claude-s1 ]
  command -v flock >/dev/null || skip "no flock here"
  # Another writer is between its read and its write.
  flock "$STATE/.lock" bash -c 'old=$(cat "$1"); : > "$2"; sleep 1; printf "%s\n" "$old" other > "$1"' \
    _ "$STATE/claude-s1" "$TMPDIR/held" 3>&- &
  until [ -e "$TMPDIR/held" ]; do sleep 0.02; done
  post "gh pr create -f" "$URL/13"
  wait
  grep -qx other "$STATE/claude-s1"
  grep -qx "$URL/13" "$STATE/claude-s1"
}

@test "record: a PR created by a command that failed later is recorded" {
  jq -nc --arg u "$URL/5" --arg t "$(date -u +%FT%TZ)" '{url:$u,state:"OPEN",createdAt:$t}' > "$GH_STUB/current.json"
  bash_call post "gh pr create -f && gh pr checks --watch" "$(jq -nc --arg u "$URL/5" \
    '{hook_event_name:"PostToolUseFailure",error:"Exit code 8\n\($u)\nsome checks failed"}')"
  [ "$(cat "$STATE/claude-s1")" = "$URL/5" ]
}

# --- merge ------------------------------------------------------------------------

@test "merge: tier single without a recorded review is blocked with what is missing" {
  commit_lines src/a.py 50
  local head; head=$(git rev-parse HEAD)
  pr_body "no line"
  pre "gh pr merge --squash"; denied
  [[ "$(reason)" == *"tier single"*"no line 'Reviewed: <harness> <model> @ <commit>'"*"Owner waiver:"* ]]
  pre "gh pr merge 7 --disable-auto=false --squash"; denied
  pre "gh pr merge 7 --disable-auto=f --squash"; denied
  local body
  for body in "Reviewed: TBD" "Reviewed: <harness> <model> @ <commit>" "Reviewed: none @ $head" "Reviewed: pending" \
      "Reviewed: codex gpt-6.2-sol" "Reviewed: codex gpt-6.2-sol at $head" $'Reviewed:\n\ncodex @ '"$head" \
      "Reviewed by codex @ $head" "Reviewed: @ $head" "Reviewed: codex <model> @ $head"; do
    pr_body "$(review "$body")"
    pre "gh pr merge 7"; denied && [[ "$(reason)" == *"no line 'Reviewed: <harness> <model> @ <commit>'"* ]] \
      || { echo "$body: $output"; false; }
  done
  pr_body "$(review "$(reviewed deadbee1234)")"
  pre "gh pr merge $URL/7 -sd"; denied; [[ "$(reason)" == *"deadbee1234"*"after a rebase"* ]]
}

@test "merge: a 'Reviewed:' line of the head is enough, in any place and with the usual markup" {
  commit_lines src/a.py 50
  local sha head body; sha=$(git rev-parse --short HEAD); head=$(git rev-parse HEAD)
  for body in "Reviewed: codex gpt-6.2-sol @ $sha" "Reviewed: Codex gpt-6.2-sol, high @ $head" \
      "- Reviewed: codex gpt-6.2-sol @ \`$sha\`" "> Reviewed: codex @ $sha" "**Reviewed:** codex gpt-6.2-sol @ $sha." \
      "reviewed: \`codex\` gpt-6.2-sol @$sha" "Reviewed: Jane Doe @ $sha"; do
    pr_body "$(review "$body")"
    pre "gh pr merge --squash"; silent || { echo "$body: $output"; false; }
  done
  # The section is for people: the line counts without it too.
  pr_body "Reviewed: codex gpt-6.2-sol @ $sha"; pre "gh pr merge"; silent
  # GitHub's web editor saves CRLF.
  pr_body "$(review "$(reviewed)" | sed 's/$/\r/')"; pre "gh pr merge"; silent
}

@test "merge: a fix commit after the reviewed commit is fine, a commit named elsewhere is not a review" {
  commit_lines src/a.py 50
  local reviewed; reviewed=$(git rev-parse --short HEAD)
  commit_lines src/b.py 20
  local head; head=$(git rev-parse --short HEAD)
  pr_body "$(review "$(reviewed "$reviewed")"$'\n\n'"3 P2, all fixed in \`$head\`.")"
  pre "gh pr merge"; silent
  pr_body "$(review "$(reviewed deadbee1234)"$'\n\n'"Codex, high: 3 P2, all fixed in $reviewed and $head.")"
  pre "gh pr merge"; denied; [[ "$(reason)" == *"deadbee1234"* ]]
  pr_body "$(review $'| Reviewer | Reviewed commit | Fix commit |\n|---|---|---|\n| Codex | '"$reviewed | $head |")"
  pre "gh pr merge"; denied
}

@test "merge: the base commit, tier.sh output, comments and examples record no review" {
  commit_lines src/a.py 50
  local head; head=$(git rev-parse --short=7 HEAD)
  pr_body "$(review "$(reviewed "$(git rev-parse --short main)")")"
  pre "gh pr merge"; denied; [[ "$(reason)" == *"is the head or an ancestor"* ]]
  local body
  for body in "Codex."$'\n'"head: $head" "<!-- $(reviewed "$head") -->" "    $(reviewed "$head")" \
      $'```\n'"$(reviewed "$head")"$'\n```' $'- ```\n  '"$(reviewed "$head")"$'\n  ```' \
      $'> ~~~md\n> '"$(reviewed "$head")"$'\n> ~~~' "| $(reviewed "$head") |" \
      $'```\n> ```\n'"$(reviewed "$head")"$'\n```'; do
    pr_body "$(review "$body")"
    pre "gh pr merge"; denied && [[ "$(reason)" == *"no line 'Reviewed:"* ]] || { echo "$body: $output"; false; }
  done
  # A line after a fence counts, also when the closing fence is longer than the opening one.
  pr_body "$(review $'```sh\nbash tier.sh\n````\n\n'"$(reviewed "$head")")"
  pre "gh pr merge"; silent
}

@test "merge: nothing but the line is read, and nothing may follow the commit on it" {
  commit_lines src/a.py 50
  local head body; head=$(git rev-parse HEAD)
  # Prose and tables that name a reviewer and the head are no record.
  for body in "Codex gpt-6.2-sol, high, at $head: no findings." "Reviewer: Jane Doe, reviewed commit $head" \
      $'| round | reviewer | head | P0/P1 |\n|---|---|---|---|\n| 1 | codex `gpt-6.2-sol` | '"$head"' | 0 |' \
      "$(sed -n '/^## Independent review/,$p' "$BLUEPRINT_ROOT/.github/pull_request_template.md" | tail -n +2)
$head"; do
    pr_body "$(review "$body")"
    pre "gh pr merge"; denied && [[ "$(reason)" == *"no line 'Reviewed:"* ]] || { echo "$body: $output"; false; }
  done
  for body in "$(reviewed) pending" "$(reviewed) (round 2)" "$(reviewed), second review to follow" \
      "Reviewed: codex @ $head @ $head"; do
    pr_body "$(review "$body")"
    pre "gh pr merge"; denied || { echo "$body: $output"; false; }
  done
  # No word around the line is interpreted: a missing review is a missing line.
  for body in "$(reviewed)"$'\n\nNo reviews pending. CI pending.' \
      "$(reviewed)"$'\n\n| # | sev | finding | status |\n|---|---|---|---|\n| 1 | P2 | Count pending jobs | not yet needed |'; do
    pr_body "$(review "$body")"
    pre "gh pr merge"; silent || { echo "$body: $output"; false; }
  done
}

@test "merge: a council needs two harnesses, or one and a 'Council incomplete:' line; none needs nothing" {
  commit_lines src/a.py 900
  local first; first=$(git rev-parse --short HEAD)
  pr_body "x"; pre "gh pr merge"; denied; [[ "$(reason)" == *"tier council"*"no line 'Reviewed:"* ]]
  commit_lines src/b.py 5
  local head; head=$(git rev-parse --short HEAD)
  local astra="codex gpt-6.2-astra" neon="antigravity gemini-4-neon"
  # One seat, also when it read two commits or is written in two ways.
  local body
  for body in "$(reviewed "$head" "$astra")" "$(reviewed "$first" "$astra")"$'\n'"$(reviewed "$head" "$astra")" \
      "$(reviewed "$first" "Codex astra")"$'\n'"$(reviewed "$head" "$astra")" \
      "$(reviewed "$first" "Codex CLI astra")"$'\n'"$(reviewed "$head" "codex-cli astra")" \
      "$(reviewed "$head" "$astra")"$'\n'"$(reviewed "$first" "antigravity <model>")" \
      "$(reviewed "$first" "agy gemini-4-neon")"$'\n'"$(reviewed "$head" "$neon")" \
      "$(reviewed "$head" "$astra")"$'\n'"$(reviewed deadbee1234 "$neon")" \
      "$(reviewed "$head" "$astra")"$'\nCouncil incomplete: <reason>' \
      "$(reviewed "$head" "$astra")"$'\nThe council is incomplete, see below.'; do
    pr_body "$(review "$body")"
    pre "gh pr merge"; denied && [[ "$(reason)" == *"a council needs 'Reviewed:' lines of two harnesses"* ]] \
      || { echo "$body: $output"; false; }
  done
  # The second seat read the first head, the first seat read the fixes too.
  pr_body "$(review "$(reviewed "$head" "$astra")"$'\n'"$(reviewed "$first" "$neon")")"
  pre "gh pr merge"; silent
  pr_body "$(review "$(reviewed "$head" "$astra")"$'\nCouncil incomplete: antigravity ran out of quota')"
  pre "gh pr merge"; silent
  pr_body "Council incomplete: antigravity ran out of quota"; pre "gh pr merge"; denied
  git switch -q -c small main; commit_lines src/a.py 5
  pr_body "x"; pre "gh pr merge"; silent
}

@test "merge: the owner's waiver allows it" {
  commit_lines src/a.py 50
  pr_body $'x\n\n**Owner waiver:** merge it now'; pre "gh pr merge"; silent
  pr_body '> Owner waiver: "merge without review"'; pre "gh pr merge"; silent
  pr_body $'x\n\n**Owner waiver**: merge it now'; pre "gh pr merge"; silent
  local body
  for body in "Owner waiver: <their words>" '<!-- Owner waiver: x -->' 'Do not merge without review.' \
      'The owner said "merge without review".' $'Owner waiver:\n\nsome other text' $'**Owner waiver:**\nnext line' \
      'Owner waiver: none'; do
    pr_body "$body"; pre "gh pr merge"; denied || { echo "not denied: $body"; false; }
  done
}

@test "merge: the T3 tool is gated by number" {
  commit_lines src/a.py 50
  pr_body "x"
  t3 pre merge '{"number":7,"repository":"Owner/Repo","expectedHeadSha":"x"}'; denied
  grep -q '^pr view 7 -R Owner/Repo ' "$GH_STUB/calls"
}

@test "merge: a T3 merge without number is denied, unless the repo runs its own process" {
  commit_lines src/a.py 50
  pr_body "$(review "$(reviewed)")"
  t3 pre merge '{"expectedHeadSha":"x"}'; denied
  [[ "$(reason)" == *"name the PR with number so its review can be checked."* ]]
  t3 pre merge '{"number":7,"expectedHeadSha":"x"}'; silent
  grep -q '^pr view 7 -R owner/repo ' "$GH_STUB/calls"
}

@test "merge: fenced code and indented lines are no waiver" {
  commit_lines src/a.py 50
  pr_body $'x\n\n```\nOwner waiver: merge it now\n```\n'; pre "gh pr merge"; denied
  pr_body $'x\n\n> ```\n> Owner waiver: merge it now\n> ```\n'; pre "gh pr merge"; denied
  pr_body $'- example:\n\n      ~~~\n      Owner waiver: merge it now\n      ~~~\n'; pre "gh pr merge"; denied
  pr_body $'- ```\n  Owner waiver: merge it now\n  ```\n'; pre "gh pr merge"; denied
  pr_body $'x\n\n    Owner waiver: merge it now\n'; pre "gh pr merge"; denied
}

@test "merge: merge ask prints a reminder and does not block" {
  git switch -q main; mkdir .dev-process; echo '{"merge":"ask"}' > .dev-process/routes.json
  git add .dev-process; git commit -q -m c; git update-ref refs/remotes/origin/main HEAD
  git switch -q -c ask; commit_lines src/a.py 5
  pr_body "x"; pre "gh pr merge"; warned "merge: ask"
}

@test "merge: the head is found in another worktree, and local commits on top of it are not rated" {
  commit_lines src/a.py 50
  local pushed; pushed=$(git rev-parse HEAD)
  pr_body "x"
  git switch -q main; git worktree add -q "$TMPDIR/wt" feat
  pre "gh pr merge 7"; denied
  cd "$TMPDIR/wt"; commit_lines src/b.py 5
  pr_body "x" "$pushed"
  pre "gh pr merge 7"; warned "local commits are not pushed"
  # A worktree at the PR head is rated, whatever another one holds.
  git worktree add -q --detach "$TMPDIR/at-head" "$pushed"
  pre "gh pr merge 7"; denied
  # The PR head is checked out here, the reviewed commit is only local.
  pr_body "$(review "$(reviewed)")" "$pushed"
  pre "gh pr merge 7"; denied; [[ "$(reason)" == *"is the head or an ancestor"* ]]
}

@test "merge: a PR of another repository than origin is not rated here" {
  commit_lines src/a.py 50
  pr_body "x"
  pre "gh pr merge 7 -R Other/Repo"; warned "other/repo is not the repository behind origin"
  pre "gh pr merge https://github.com/Other/Repo/pull/7"; warned "not the repository behind origin"
  t3 pre merge '{"number":7,"repository":"Other/Repo","expectedHeadSha":"x"}'; warned "not the repository behind origin"
  pre "gh pr merge 7 -R 'no such thing'"; warned "cannot tell which repository this merge is in"
  [ ! -e "$GH_STUB/calls" ]
  pre "gh pr merge 7 -R github.com/owner/repo"; denied
  # A fork checkout: gh works on the parent.
  git remote add upstream https://github.com/Parent/Repo.git
  pre "gh pr merge 7"; warned "parent/repo is not the repository behind origin"
  git remote remove upstream
  set_json "$GH_STUB/7.json" '.url="https://github.com/Parent/Repo/pull/7"'
  pre "gh pr merge 7"; warned "not in the repository behind origin"
}

@test "merge: a T3 stack merge checks the named PR and says the other layers were not checked" {
  commit_lines src/a.py 50
  pr_body "$(review "$(reviewed)")"
  t3 pre merge '{"number":7,"expectedHeadSha":"x","stack":true}'; warned "other layers of this merge were not checked"
  t3 pre merge '{"number":7,"expectedHeadSha":"x","stack":false}'; silent
  pr_body "x"
  t3 pre merge '{"number":7,"expectedHeadSha":"x","stack":true}'; denied
}

@test "merge: no local merge base with origin/<base> takes the warning path" {
  commit_lines src/a.py 50
  pr_body "x"
  git switch -q --orphan lone; commit_lines src/c.py 50
  pr_body "x"
  pre "gh pr merge 7"; warned "origin/main and the head of $URL/7 have no merge base here; fetch"
  git switch -q feat; pr_body "x"
  git update-ref -d refs/remotes/origin/main
  pre "gh pr merge 7"; warned "have no merge base here"
}

@test "merge: the gh stub refuses fields old gh lacks, and any gh error warns" {
  run gh pr view 7 --json url,baseRefOid
  [ "$status" -eq 1 ]
  [[ "$output" == *'Unknown JSON field: "baseRefOid"'* ]]
  rm "$GH_STUB/calls"
  commit_lines src/a.py 50
  pr_body "x"
  pre "gh pr merge 7"; denied
  if grep -q baseRefOid "$GH_STUB/calls"; then false; fi
  GH_STUB_FAIL=1 pre "gh pr merge 7"; warned "cannot read the PR (gh failed with exit code 1), so its review was not checked."
  GH_STUB_SLEEP=20 DEV_PROCESS_GATE_TIMEOUT=1 pre "gh pr merge 7"; warned "cannot read the PR (gh timed out)"
  echo 'not json' > "$GH_STUB/7.json"
  pre "gh pr merge 7"; warned "cannot read the PR (gh printed no JSON)"
  echo '{"url":"x","state":"OPEN"}' > "$GH_STUB/7.json"
  pre "gh pr merge 7"; warned "this PR is not in the repository behind origin"
}

@test "merge: a merge is checked only as the first command, after another one it is denied" {
  commit_lines src/a.py 50
  pr_body "$(review "$(reviewed)")"
  local c
  for c in 'git switch b && gh pr merge --squash' 'gh pr create --fill && gh pr merge topic --squash' \
      'gh pr edit 7 --base main && gh pr merge 7 --squash' 'gh pr edit 7 -F review.md && gh pr merge 7' \
      'gh pr merge 7 && gh pr merge 8' 'gh pr edit 7 --body "x"; gh pr merge 7' "cd $REPO && git pull && gh pr merge 7"; do
    pre "$c"; denied && [[ "$(reason)" == *"Run the merge as its own call so it can be checked."* ]] || { echo "$c: $output"; false; }
  done
  for c in 'gh pr merge 7 --squash && git pull' "cd $REPO && gh pr merge 7 && gh pr edit 7 --body-file=x"; do
    pre "$c"; silent || { echo "$c: $output"; false; }
  done
}

@test "merge: what cannot be rated is allowed with a warning" {
  commit_lines src/a.py 50
  pr_body "x" 0123456789012345678901234567890123456789
  pre "gh pr merge 7"; warned "not checked out"
  pr_body "x"
  rm "$HOME/.claude/skills/review-by-harness/tier.sh"
  pre "gh pr merge 7"; warned "tier.sh could not rate"
  set_json "$GH_STUB/7.json" '.state="MERGED"'
  pre "gh pr merge 7"; silent
}

@test "messages quote no text from files or unchecked arguments" {
  clean() { [[ "$output$stderr" != *LEAK* ]]; }
  opened 5 other
  printf 'LEAK-FROM-FILE\n' > "$TMPDIR/body.md"
  pre "gh pr create -t LEAK-TITLE -F $TMPDIR/body.md -H LEAK-HEAD"; denied; clean
  set_json "$GH_STUB/5.json" '.headRefName="LEAK branch!"'
  pre "gh pr create -t x -b y"; denied; clean
  pre "gh pr create -R 'LEAK repo' -f"; warned "cannot tell which repository"; clean
  commit_lines src/a.py 50
  pr_body "x"
  pre "gh pr merge LEAK-BRANCH"; warned "cannot read the PR"; clean
  pre "gh pr merge 7 -R 'LEAK repo'"; warned "cannot tell which repository"; clean
  set_json "$GH_STUB/7.json" '.url="https://github.com/Owner/Repo/pull/LEAK"'
  pre "gh pr merge 7"; warned "this PR"; clean
}

# --- robustness -------------------------------------------------------------------

@test "a repo whose target branch has docs/DEV_PROCESS.md is left alone, for both gates" {
  opened 3 other
  commit_lines src/a.py 40
  pr_body "$(review 'none yet')"
  pre "gh pr create -t x -b y"; denied
  pre "gh pr merge 7 --squash"; denied
  # In the working tree only: the target branch has no own process.
  mkdir docs; echo "# our own process" > docs/DEV_PROCESS.md
  git add docs; git commit -q -m "own process"
  pr_body "$(review 'none yet')"
  pre "gh pr create -t x -b y"; denied
  pre "gh pr merge 7 --squash"; denied
  # On the target branch.
  git update-ref refs/remotes/origin/main HEAD
  rm -f "$GH_STUB/calls"
  pre "gh pr create -t x -b y"; silent
  [ ! -e "$GH_STUB/calls" ]
  pre "gh pr merge 7 --squash"; silent
  pre "git pull && gh pr merge 7 --squash"; silent
  t3 pre merge '{"expectedHeadSha":"x"}'; silent
  # Another target branch without it is gated again.
  git update-ref refs/remotes/origin/release HEAD~2
  set_json "$GH_STUB/7.json" '.baseRefName="release"'
  pre "gh pr merge 7 --squash"; denied
}

@test "a call that targets another repo does not profit from this repo's own process" {
  mkdir docs; echo "# our own process" > docs/DEV_PROCESS.md
  git add docs; git commit -q -m "own process"; git update-ref refs/remotes/origin/main HEAD
  post "gh pr create -R Owner/Else -f" https://github.com/Owner/Else/pull/5
  pre "gh pr create -R Owner/Else -f"; warned "not the repository behind origin"
  pre "gh pr merge 7 -R Owner/Else"; warned "not the repository behind origin"
}

@test "tool input given as a JSON string is read like an object" {
  opened 5 other
  feed claude pre "$(jq -nc --arg d "$REPO" '{session_id:"s1",cwd:$d,tool_name:"Bash",
    tool_input:({command:"gh pr create -f"}|tojson)}')"; denied
  echo "$URL/5" > "$STATE/cursor-c1"
  feed cursor pre "$(jq -nc --arg d "$REPO" '{conversation_id:"c1",workspace_roots:[$d],tool_name:"MCP:pull_request_create",
    tool_input:({title:"x",body:"y"}|tojson)}')"
  jq -e '.permission == "deny"' <<<"$output"
  echo "$URL/5" > "$STATE/antigravity-a1"
  feed antigravity pre "$(jq -nc --arg d "$REPO" '{conversationId:"a1",cwd:$d,toolCall:{name:"call_mcp_tool",
    args:({ServerName:"t3-code",ToolName:"pull_request_create",Arguments:({title:"x",body:"y"}|tojson)}|tojson)}}')"
  jq -e '.decision == "deny"' <<<"$output"
}

@test "broken input and a missing python never block" {
  feed claude pre '{"command":"gh pr create'; warned "internal error"
  feed claude pre '{"tool_name":"Bash","tool_input":"gh pr create"}'; warned "internal error"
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

@test "cursor: the call's own working directory decides the repo" {
  git init -q "$TMPDIR/else"; git -C "$TMPDIR/else" remote add origin git@github.com:Owner/Else.git
  mkdir -p "$STATE"; echo "$URL/5" > "$STATE/cursor-c1"
  echo '{"number":5,"state":"OPEN","headRefName":"other","baseRefName":"main"}' > "$GH_STUB/5.json"
  local c='{conversation_id:"c1",workspace_roots:[$a],tool_name:"Shell",tool_input:{command:"gh pr create -f",working_directory:$b}}'
  feed cursor pre "$(jq -nc --arg a "$REPO" --arg b "$TMPDIR/else" "$c")"; [ "$output" = '{}' ]
  feed cursor pre "$(jq -nc --arg a "$TMPDIR/else" --arg b "$REPO" "$c")"
  jq -e '.permission == "deny"' <<<"$output"
  feed cursor pre "$(jq -nc --arg a "$TMPDIR" --arg b repo "$c")"
  jq -e '.permission == "deny"' <<<"$output"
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

@test "opencode: the gate does not block the event loop, and a failed v2 call is passed on as failed" {
  mkdir -p "$HOME/.claude/hooks" "$TMPDIR/plugin"
  cat > "$HOME/.claude/hooks/dev-process-gate.sh" <<'SH'
#!/usr/bin/env bash
sleep 1
cat >> "$HOME/calls.jsonl"; echo >> "$HOME/calls.jsonl"
SH
  cp "$BLUEPRINT_ROOT/configs/opencode/plugins/dev-process-gate.js" "$TMPDIR/plugin/gate.mjs"
  PLUGIN="$TMPDIR/plugin/gate.mjs" DIR="$REPO" run node --input-type=module <<'JS'
import assert from "node:assert/strict"
import { pathToFileURL } from "node:url"
const plugin = (await import(pathToFileURL(process.env.PLUGIN))).default
const hooks = {}
await plugin.setup({ location: { directory: process.env.DIR }, session: { get: async () => ({}) },
  tool: { hook: async (name, fn) => { hooks[name] = fn } } })
const call = { tool: "shell", sessionID: "two", input: { command: "gh pr create -f" } }
let ticks = 0
const timer = setInterval(() => ticks++, 50)
await hooks["execute.before"](call)
clearInterval(timer)
assert.ok(ticks > 5, `only ${ticks} ticks`)
await hooks["execute.after"]({ ...call, status: "error", error: { message: "boom" } })
await hooks["execute.after"]({ ...call, status: "completed", content: [] })
JS
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(jq -rs 'map(.hook_event_name // "-") | join(" ")' "$HOME/calls.jsonl")" = "- PostToolUseFailure PostToolUse" ]
}

@test "pi: records, blocks a second PR, ignores other calls and warns on stderr without a UI" {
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
process.env.GH_STUB_FAIL = "1"
assert.equal(await on.tool_call(call, ctx), undefined)
JS
  [ "$status" -eq 0 ] || { echo "$stderr"; false; }
  [ "$(cat "$STATE/pi-p1")" = "$URL/5" ]
  # Without a UI the warning goes to stderr.
  [[ "$stderr" == *"dev-process-gate: cannot check whether $URL/5 is still open"* ]]
}

@test "pi: the gate does not block the event loop" {
  node -e 'process.exit(process.features.typescript ? 0 : 1)' 2>/dev/null || skip "node cannot load TypeScript"
  mkdir -p "$HOME/.claude/hooks" "$TMPDIR/pi"
  printf '#!/usr/bin/env bash\nsleep 1\ncat > /dev/null\n' > "$HOME/.claude/hooks/dev-process-gate.sh"
  sed "s|{{HOME}}|$HOME|g" "$BLUEPRINT_ROOT/configs/pi/extensions/dev-process-gate.ts" > "$TMPDIR/pi/gate.mts"
  EXT="$TMPDIR/pi/gate.mts" DIR="$REPO" run --separate-stderr node --input-type=module <<'JS'
import assert from "node:assert/strict"
import { pathToFileURL } from "node:url"
const on = {}
;(await import(pathToFileURL(process.env.EXT))).default({ on: (name, fn) => { on[name] = fn } })
const ctx = { cwd: process.env.DIR, hasUI: false, sessionManager: { getSessionId: () => "p1" } }
let ticks = 0
const timer = setInterval(() => ticks++, 50)
await on.tool_call({ toolName: "bash", input: { command: "gh pr create -f" } }, ctx)
clearInterval(timer)
assert.ok(ticks > 5, `only ${ticks} ticks`)
JS
  [ "$status" -eq 0 ] || { echo "$stderr"; false; }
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
