#!/usr/bin/env bats

setup() {
  : "${BLUEPRINT_ROOT:?run via tests/bats/run.sh}"
  export HOME; HOME=$(mktemp -d)
  mkdir -p "$HOME/.local/bin"
  HOOK="$BLUEPRINT_ROOT/configs/claude/hooks/kanban-work-hook.sh"
  cat > "$HOME/.local/bin/kanban-work" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$HOME/argv.log"
cat > "$HOME/stdin.log"
printf '{"hookSpecificOutput":{"permissionDecision":"allow"}}\n'
EOF
  chmod +x "$HOME/.local/bin/kanban-work"
}

teardown() { rm -rf "$HOME"; }

@test "shared wrapper forwards fixed harness/event arguments and untouched JSON stdin" {
  payload='{"session_id":"native-a","tool_input":{"command":"$(touch /tmp/never-run)"}}'
  run bash "$HOOK" claude PreToolUse <<<"$payload"
  [ "$status" -eq 0 ]
  [ "$output" = '{"hookSpecificOutput":{"permissionDecision":"allow"}}' ]
  mapfile -t argv < "$HOME/argv.log"
  [ "${argv[*]}" = "hook --harness claude --event PreToolUse" ]
  [ "$(cat "$HOME/stdin.log")" = "$payload" ]
  [ ! -e /tmp/never-run ]
}

@test "codex: a call the deny hook blocks is never recorded, so it cannot defer Stop" {
  blocked='{"session_id":"s","hook_event_name":"PreToolUse","turn_id":"t","tool_use_id":"x","tool_name":"Bash","tool_input":{"command":"kill -0 1"},"cwd":"/tmp"}'
  run bash "$HOOK" codex PreToolUse <<<"$blocked"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$HOME/argv.log" ]

  allowed=${blocked/kill -0 1/git status}
  run bash "$HOOK" codex PreToolUse <<<"$allowed"
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/stdin.log")" = "$allowed" ]

  # The merge gate denies too; it must be asked as the Codex pre phase.
  rm -f "$HOME/argv.log"
  mkdir "$HOME/hooks"
  cp "$HOOK" "$BLUEPRINT_ROOT/configs/claude/hooks/bw-deny-files.sh" "$HOME/hooks/"
  cat > "$HOME/hooks/dev-process-gate.sh" <<'GATE'
[ "$*" = "codex pre" ] || exit 0
printf '{"hookSpecificOutput":{"permissionDecision":"deny"}}\n'
GATE
  run bash "$HOME/hooks/kanban-work-hook.sh" codex PreToolUse <<<"$allowed"
  [ "$status" -eq 0 ]
  [ ! -e "$HOME/argv.log" ]
}

@test "Claude config routes lifecycle events through the shared wrapper" {
  run python3 - "$BLUEPRINT_ROOT/configs/claude/settings.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    hooks = json.load(stream)["hooks"]
required = {
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
    "PostToolUseFailure", "Stop", "StopFailure", "SessionEnd",
    "SubagentStart", "SubagentStop",
}
assert required <= set(hooks)
for event in required:
    commands = [hook["command"] for group in hooks[event] for hook in group["hooks"]]
    expected = f'kanban-work-hook.sh" claude {event}'
    assert any(expected in command for command in commands), (event, commands)
PY
  [ "$status" -eq 0 ]
}

@test "shared wrapper keeps Python from writing bytecode into the release" {
  cat > "$HOME/.local/bin/kanban-work" <<'STUB'
#!/bin/sh
printf '%s\n' "${PYTHONDONTWRITEBYTECODE:-unset}" > "$HOME/bytecode.log"
STUB
  chmod +x "$HOME/.local/bin/kanban-work"
  run env -u PYTHONDONTWRITEBYTECODE bash "$HOOK" claude Stop </dev/null
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/bytecode.log")" = 1 ]
}

@test "antigravity: the wrapper passes output through and keeps a neutral PreToolUse silent" {
  run bash "$HOOK" antigravity SessionStart <<<'{}'
  [ "$status" -eq 0 ]
  [ "$output" = '{"hookSpecificOutput":{"permissionDecision":"allow"}}' ]
  printf '#!/bin/sh\nexit 0\n' > "$HOME/.local/bin/kanban-work"
  run bash "$HOOK" antigravity PreToolUse <<<'{}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "antigravity: a broken or missing bridge never blocks a tool" {
  printf '#!/bin/sh\necho "{\\"ok\\":false}"\nexit 1\n' > "$HOME/.local/bin/kanban-work"
  run bash "$HOOK" antigravity PreToolUse <<<'{}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run bash "$HOOK" antigravity Stop <<<'{}'
  [ "$status" -eq 0 ]
  [ "$output" = '{}' ]
  rm "$HOME/.local/bin/kanban-work"
  run bash "$HOOK" antigravity PreToolUse <<<'{}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "antigravity: captured payloads through the real bridge" {
  rm "$HOME/.local/bin/kanban-work"
  ln -s "$BLUEPRINT_ROOT/bin/kanban-work" "$HOME/.local/bin/kanban-work"
  export XDG_STATE_HOME="$HOME/state" AICODINGSETUP_SKIP_NETWORK=1
  unset KANBAN_URL
  local f="$BLUEPRINT_ROOT/tests/fixtures/antigravity/kanban-hooks.jsonl" event
  pick() { jq -c --arg e "$1" 'select(.hookEventName == $e and (.conversationId | startswith("ca43")))' "$f" | head -1; }
  run bash "$HOOK" antigravity SessionStart <<<"$(pick SessionStart)"
  jq -e '.injectSteps[0].systemMessage.systemMessage | test("^Kanban work handle: [0-9a-f-]{36}$")' <<<"$output"
  run bash "$HOOK" antigravity PreToolUse <<<"$(pick PreToolUse)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  for event in PreInvocation PostToolUse Stop; do
    run bash "$HOOK" antigravity "$event" <<<"$(pick "$event")"
    [ "$status" -eq 0 ]
    [ "$output" = '{}' ]
  done
}

@test "Antigravity config routes lifecycle events through the shared wrapper" {
  jq -e '."aicoding-kanban" as $k
    | ($k | keys == ["PostToolUse","PreInvocation","PreToolUse","SessionStart","Stop"])
    and all($k | to_entries[]; . as $e
      | [$e.value[] | .command // .hooks[].command] | all(contains("kanban-work-hook.sh\" antigravity \($e.key)")))' \
    "$BLUEPRINT_ROOT/configs/antigravity/hooks.json"
}

@test "Antigravity: the guard sorts before the kanban hook, so a denied call reaches no bridge" {
  # agy runs named groups in name order and stops at the first deny (1.5.20).
  jq -e '(keys_unsorted | index("aicoding-guard")) < (keys_unsorted | index("aicoding-kanban"))
    and ([keys[]] | index("aicoding-guard")) < ([keys[]] | index("aicoding-kanban"))' \
    "$BLUEPRINT_ROOT/configs/antigravity/hooks.json"
}

@test "antigravity: an oversized prompt and tool arguments still reach the bridge" {
  jq -nc '{hookEventName:"Stop",conversationId:"c",cwd:"/w",fullyIdle:true,lastUserInput:("x" * 300000),
    toolCall:{id:"i",name:"call_mcp_tool",args:{ServerName:"kanban",ToolName:"claim_ticket",Arguments:{b:("y" * 300000)}}}}' > "$HOME/big.json"
  run bash "$HOOK" antigravity Stop < "$HOME/big.json"
  [ "$status" -eq 0 ]
  [ "$(wc -c < "$HOME/stdin.log")" -lt 1000 ]
  jq -e '.fullyIdle == true and .conversationId == "c" and (has("lastUserInput") | not)
    and .toolCall == {id:"i",name:"call_mcp_tool",args:{ServerName:"kanban",ToolName:"claim_ticket"}}' "$HOME/stdin.log"
}
