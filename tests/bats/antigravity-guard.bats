#!/usr/bin/env bats
# Payload shapes captured from agy 1.5.20 on 2026-11-29.
setup() {
  : "${BLUEPRINT_ROOT:?run via run.sh}"
  export TMP; TMP=$(mktemp -d)
  export HOME="$TMP/home"
  mkdir -p "$HOME/hooks" "$HOME/.ssh" "$HOME/.gemini/config" "$TMP/ws"
  touch "$HOME/.ssh/work" "$HOME/.gemini/config/mcp_config.json" "$TMP/ws/a.txt" "$HOME/.gemini/jetski-standalone-oauth-token"
  mkdir -p "$HOME/.gemini/antigravity-cli"; touch "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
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
  guard read_file "{\"Path\":\"$HOME/.gemini/antigravity-cli/antigravity-oauth-token\"}"; denied
  guard run_command "{\"CommandLine\":\"cat $HOME/.gemini/antigravity-cli/antigravity-oauth-token\"}"; denied
  guard grep_search "{\"SearchPath\":\"$HOME/.ssh\",\"Query\":\"x\"}"; denied
  guard future_tool "{\"nested\":[{\"TargetFile\":\"file://$HOME/.ssh/work\"}]}"; denied
}

@test "guard sees through dot and double-slash path spellings" {
  guard view_file "{\"AbsolutePath\":\"$HOME/.gemini/config/./mcp_config.json\"}"; denied
  guard view_file "{\"AbsolutePath\":\"$HOME/.gemini//config/mcp_config.json\"}"; denied
  guard view_file "{\"AbsolutePath\":\"$HOME/.config/./gh/hosts.yml\"}"; denied
}

@test "guard leaves MCP calls alone under both names and reads file URLs" {
  guard call_mcp_tool '{"ServerName":"github","ToolName":"get_file","Arguments":{"path":"deploy/a.pem"}}'; neutral
  guard mcp_github_get_file '{"path":"deploy/a.pem"}'; neutral
  guard read_file '{"Path":"deploy/a.pem"}'; denied
  guard read_url_content "{\"Url\":\"file://$HOME/.ssh/work\"}"; denied
  guard write_file "{\"Path\":\"$TMP/ws/n.txt\",\"Content\":\"file:///var/tmp/a.pem\"}"; neutral
  local u
  for u in "file:///x/a.pem" "FILE:///x/a.pem" "file:/x/a.pem" "file://localhost/x/a.pem" "file:///x/a.pem?x=1" "file:///x/a.pem#f" "file:///x/a%2Epem"; do
    guard read_url_content "{\"Url\":\"$u\"}"; denied
  done
  guard read_file '{"Path":"/x/a%2Fb#c.txt"}'; neutral
  guard read_url_content '{"Url":"https://example.com/a.pem"}'; neutral
}

@test "every native deny list covers agy's MCP config and login token" {
  local c="$BLUEPRINT_ROOT/configs"
  jq -e '.permissions.deny | contains(["Read(**/.gemini/config/mcp_config.json)", "Read(**/jetski-standalone-oauth-token*)", "Read(**/antigravity-oauth-token*)"])' "$c/cursor/cli-config.json"
  jq -e '.permission.read["**/.gemini/config/mcp_config.json"] == "deny" and .permission.read["**/jetski-standalone-oauth-token*"] == "deny" and .permission.read["**/antigravity-oauth-token*"] == "deny"' "$c/opencode/opencode.json"
  jq -e '.permissions.deny | index("Read(**/antigravity-oauth-token*)") != null' "$c/claude/settings.json"
  jq -e '.permissions.deny | index("read_file({{HOME}}/.gemini/antigravity-cli/antigravity-oauth-token)") != null' "$c/antigravity/settings.json"
}

@test "sync keeps the user's own hooks and restores an edited guard" {
  export AICODING_BLUEPRINT_CLONE="$BLUEPRINT_ROOT" AICODING_STATE_DIR="$TMP/state"
  . "$BLUEPRINT_ROOT/lib/blueprint-deploy.sh"
  local dest="$HOME/.gemini/config/hooks.json"
  echo '{"mine":{"Stop":[{"command":"true"}]},"aicoding-guard":{"enabled":false}}' > "$dest"
  _managed_mixed "$dest" "$BLUEPRINT_ROOT/configs/antigravity/hooks.json" "$TMP/out"
  jq -e '.mine.Stop[0].command == "true"' "$TMP/out"
  jq -e --arg h "$HOME" '."aicoding-guard" | (has("enabled") | not) and (.PreToolUse[0].hooks[0].command | contains($h))' "$TMP/out"
}

@test "sync refuses to merge into a hooks file agy would drop as a whole" {
  export AICODING_BLUEPRINT_CLONE="$BLUEPRINT_ROOT" AICODING_STATE_DIR="$TMP/state"
  . "$BLUEPRINT_ROOT/lib/blueprint-deploy.sh"
  local dest="$HOME/.gemini/config/hooks.json" bad good rc
  while IFS= read -r bad; do
    echo "{\"mine\":$bad}" > "$dest"
    rc=0; _managed_mixed "$dest" "$BLUEPRINT_ROOT/configs/antigravity/hooks.json" "$TMP/out" || rc=$?
    [ "$rc" -eq 3 ] || { echo "accepted $bad"; false; }
  done <<'EOF'
{"Stop":[{"type":"nop","command":"true"}]}
{"Stop":[{"type":"command"}]}
{"Stop":[{"matcher":"*","hooks":[{"command":"true"}]}]}
{"PreToolUse":[{"matcher":5,"hooks":[{"command":"true"}]}]}
{"Stop":[{"command":"true","timeout":"5"}]}
{"enabled":"no"}
{"Stop":{"command":"true"}}
[]
EOF
  while IFS= read -r good; do
    echo "{\"mine\":$good}" > "$dest"
    _managed_mixed "$dest" "$BLUEPRINT_ROOT/configs/antigravity/hooks.json" "$TMP/out" || { echo "refused $good"; false; }
  done <<'EOF'
{"enabled":false,"Stop":[{"type":"prompt","prompt":"x"},{"command":"true","foo":1}]}
{"PreToolUse":[{"command":"true"}]}
{"PreToolUse":[{"hooks":[{"command":"true"}]},{"matcher":"(","hooks":[]}]}
{"Nonsense":{"a":1},"description":"x"}
EOF
}

@test "agy Stop sweeps again after the quiet period" {
  printf '#!/bin/sh\necho "$*" >> "$TMP/calls"\n' > "$TMP/redact"; chmod +x "$TMP/redact"
  echo "{\"hookEventName\":\"Stop\",\"transcriptPath\":\"$HOME/.gemini/antigravity-cli/brain/x/transcript.jsonl\"}" > "$TMP/in"
  REDACT_SESSIONS_BIN="$TMP/redact" REDACT_SESSIONS_SYNC=1 REDACT_SESSIONS_FOLLOWUP_SECONDS=0 \
    bash "$BLUEPRINT_ROOT/configs/claude/hooks/redact-sessions-hook.sh" < "$TMP/in"
  [ "$(grep -c -- --sweep "$TMP/calls")" -eq 2 ]
}

@test "guard resolves relative paths against the call's working directory" {
  guard run_command "{\"CommandLine\":\"cat work\",\"Cwd\":\"$HOME/.ssh\"}"; denied
  guard read_file "{\"Path\":\"work\",\"Cwd\":\"$HOME/.ssh\"}"; denied
}

@test "guard fails closed on unreadable input and on a broken deny hook" {
  run bash -c 'echo nonsense | bash "$HOME/hooks/antigravity-guard.sh"'
  [ "$status" -eq 2 ]
  local payload
  for payload in '{}' '{"toolCall":null}' '{"toolCall":{"args":{}}}' '{"toolCall":{"name":"read_file","args":"x"}}' \
      '{"toolCall":{"name":"run_command","args":{}}}'; do
    printf '%s' "$payload" > "$TMP/in"
    run bash -c 'bash "$HOME/hooks/antigravity-guard.sh" < "$TMP/in"'
    [ "$status" -eq 2 ]
  done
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
  jq -e --slurpfile s "$f" '.mixed[".gemini/config/hooks.json"].owned | sort == ($s[0] | keys)' "$BLUEPRINT_ROOT/configs/managed-config.json"
  [ -x "$BLUEPRINT_ROOT/configs/claude/hooks/antigravity-guard.sh" ]
}

@test "global instructions fit agy's 24000-byte rule limit" {
  [ "$(wc -c < "$BLUEPRINT_ROOT/configs/antigravity/AGENTS.md")" -lt 24000 ]
}

@test "agy gets the same MCP servers as cursor" {
  cmp "$BLUEPRINT_ROOT/configs/antigravity/mcp_config.json" "$BLUEPRINT_ROOT/configs/cursor/mcp.json"
}
