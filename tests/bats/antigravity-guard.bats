#!/usr/bin/env bats
# Payload shapes captured from agy 1.5.20 on 2026-11-29.
setup() {
  : "${BLUEPRINT_ROOT:?run via run.sh}"
  export TMP; TMP=$(mktemp -d)
  export HOME="$TMP/home"
  mkdir -p "$HOME/hooks" "$HOME/.ssh" "$HOME/.gemini/config" "$TMP/ws"
  touch "$HOME/.ssh/work" "$HOME/.gemini/config/mcp_config.json" "$TMP/ws/a.txt" "$HOME/.gemini/jetski-standalone-oauth-token"
  cp "$BLUEPRINT_ROOT/configs/claude/hooks/bw-deny-files.sh" \
     "$BLUEPRINT_ROOT/configs/claude/hooks/antigravity-guard.sh" "$HOME/hooks/"
}
teardown() { rm -rf "$TMP"; }
guard() {
  jq -nc --arg n "$1" --argjson a "$2" --arg c "$TMP/ws" \
    '{hookEventName:"PreToolUse",cwd:$c,toolCall:{id:"call_1",name:$n,args:$a}}' > "$TMP/in"
  run bash -c 'bash "$HOME/hooks/antigravity-guard.sh" < "$TMP/in"'
}
denied() { [ "$status" -eq 0 ] && jq -e '.decision == "deny" and (.reason | length > 0)' <<<"$output"; }
neutral() { [ "$status" -eq 0 ] && [ -z "$output" ]; }

@test "guard stays silent on ordinary calls so agy's own prompts still apply" {
  guard run_command '{"CommandLine":"ls -la","WaitMsBeforeAsync":5000}'; neutral
  guard read_file "{\"Path\":\"$TMP/ws/a.txt\"}"; neutral
  guard read_file '{"Path":"a.txt"}'; neutral
  guard write_file "{\"Path\":\"$TMP/ws/c.txt\",\"Content\":\"mentions ~/.ssh/id_rsa\"}"; neutral
  guard search_web '{"query":"x"}'; neutral
  guard finish 'null'; neutral
}

@test "guard denies shell reads of secrets and process signals" {
  guard run_command "{\"CommandLine\":\"cat $HOME/.ssh/work\"}"; denied
  guard run_command '{"CommandLine":"pkill -f node"}'; denied
  guard send_command_input '{"Input":"cat ~/.ssh/id_rsa"}'; denied
}

@test "guard denies file tools by argument shape, not tool name" {
  guard read_file "{\"Path\":\"$HOME/.ssh/work\"}"; denied
  guard view_file "{\"AbsolutePath\":\"$HOME/.gemini/config/mcp_config.json\"}"; denied
  guard read_file "{\"Path\":\"$HOME/.gemini/jetski-standalone-oauth-token\"}"; denied
  guard grep_search "{\"SearchPath\":\"$HOME/.ssh\",\"Query\":\"x\"}"; denied
  guard future_tool "{\"nested\":[{\"TargetFile\":\"file://$HOME/.ssh/work\"}]}"; denied
}

@test "guard resolves relative paths against the call's working directory" {
  guard run_command "{\"CommandLine\":\"cat work\",\"Cwd\":\"$HOME/.ssh\"}"; denied
  guard read_file "{\"Path\":\"work\",\"Cwd\":\"$HOME/.ssh\"}"; denied
}

@test "guard fails closed on unreadable input and on a broken deny hook" {
  run bash -c 'echo nonsense | bash "$HOME/hooks/antigravity-guard.sh"'
  [ "$status" -eq 2 ]
  printf 'exit 3\n' > "$HOME/hooks/bw-deny-files.sh"
  guard run_command '{"CommandLine":"ls"}'
  [ "$status" -eq 2 ]
}

@test "hooks.json: the guard covers every tool and every event has agy's shape" {
  # One malformed entry makes agy drop the whole file, guard included.
  local f="$BLUEPRINT_ROOT/configs/antigravity/hooks.json"
  jq -e '."aicoding-guard".PreToolUse | length == 1 and .[0].matcher == "*" and (.[0].hooks[0].command | contains("antigravity-guard.sh"))' "$f"
  jq -e 'all(.[]; all(to_entries[];
      if (.key == "PreToolUse" or .key == "PostToolUse")
      then all(.value[]; (.matcher | type == "string") and all(.hooks[]; .command | type == "string"))
      else all(.value[]; (has("hooks") | not) and (.command | type == "string")) end))' "$f"
  grep -qF '$HOME/.gemini/config/hooks.json|owned|configs/antigravity/hooks.json' "$BLUEPRINT_ROOT/lib/blueprint-deploy.sh"
  [ -x "$BLUEPRINT_ROOT/configs/claude/hooks/antigravity-guard.sh" ]
}

@test "global instructions fit agy's 24000-byte rule limit" {
  [ "$(wc -c < "$BLUEPRINT_ROOT/configs/antigravity/AGENTS.md")" -lt 24000 ]
}

@test "agy gets the same MCP servers as cursor" {
  cmp "$BLUEPRINT_ROOT/configs/antigravity/mcp_config.json" "$BLUEPRINT_ROOT/configs/cursor/mcp.json"
}
