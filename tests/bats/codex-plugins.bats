#!/usr/bin/env bats
# Superpowers is retired: install_codex_plugins removes the Codex plugin and
# the skills link earlier syncs made, and leaves user-owned files alone.
setup() {
  : "${BLUEPRINT_ROOT:?run via tests/bats/run.sh}"
  TEST_DIR=$(mktemp -d)
  export HOME="$TEST_DIR/home" LOG="$TEST_DIR/calls"
  unset CODEX_HOME
  export PACKAGE="$HOME/.codex/plugins/cache/openai-curated-remote/superpowers/6.3.0"
  mkdir -p "$PACKAGE/skills/using-superpowers" "$HOME" "$TEST_DIR/bin"
  cat > "$TEST_DIR/bin/codex" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$LOG"
case "$*" in
  'plugin remove '*)
    [ -z "${REMOVE_OUTPUT:-}" ] || printf '%s\n' "$REMOVE_OUTPUT" >&2
    exit "${REMOVE_STATUS:-0}" ;;
esac
STUB
  chmod +x "$TEST_DIR/bin/codex"
  export PATH="$TEST_DIR/bin:/usr/bin:/bin"
  unset REMOVE_STATUS REMOVE_OUTPUT
  # Codex 0.180.0's answer for a plugin the account does not hold (exit 1).
  NOT_FOUND='Error: plugin `superpowers` was not found in remote marketplace `openai-curated-remote`'
  . "$BLUEPRINT_ROOT/lib/provision.sh"
}
teardown() { rm -rf "$TEST_DIR"; }

@test "offline sync never launches Codex" {
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [ ! -e "$LOG" ]
}

@test "an installed Superpowers plugin is removed with its managed skills link" {
  export AICODINGSETUP_SKIP_NETWORK=0
  mkdir -p "$HOME/.codex/skills/mine"
  ln -s "$PACKAGE/skills" "$HOME/.codex/skills/superpowers"
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [[ "$output" == *'removed (retired)'* ]]
  grep -qx 'plugin remove superpowers@openai-curated-remote' "$LOG"
  [ ! -e "$HOME/.codex/skills/superpowers" ]
  [ ! -L "$HOME/.codex/skills/superpowers" ]
  [ -d "$HOME/.codex/skills/mine" ]
}

# Guards: a home whose account never held Superpowers ended every sync red,
# because the question went to `plugin list`, which downloads the whole remote
# catalogue (minutes) and ran into the provision timeout.
@test "a plugin the account does not hold is settled by one removal call" {
  export AICODINGSETUP_SKIP_NETWORK=0 AICODING_SYNC_MODE=boot REMOVE_STATUS=1 REMOVE_OUTPUT="$NOT_FOUND"
  _provision_tool_ready() { return 0; }
  rm -rf "$HOME/.codex/plugins"
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [[ "$output" != *'Could not remove'* ]]
  [[ "$output" != *'removed (retired)'* ]]
  [ "$(cat "$LOG")" = 'plugin remove superpowers@openai-curated-remote' ]
  [ -f "$HOME/.codex/.aicoding-superpowers-retired" ]
}

# Guards: a Codex that is signed out or on an API key cannot hold a remote
# plugin and refuses the removal, which ended every scheduled sync red.
@test "a home without a ChatGPT login is left green and unstamped" {
  export AICODINGSETUP_SKIP_NETWORK=0 AICODING_SYNC_MODE=boot REMOVE_STATUS=1
  export REMOVE_OUTPUT='Error: chatgpt authentication required for remote plugin catalog'
  _provision_tool_ready() { return 0; }
  rm -rf "$HOME/.codex/plugins"
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [[ "$output" != *'Could not remove'* ]]
  [ ! -e "$HOME/.codex/.aicoding-superpowers-retired" ]
}

@test "a failed removal is fail-open and never claims success" {
  export AICODINGSETUP_SKIP_NETWORK=0 REMOVE_STATUS=1
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [[ "$output" == *'Could not remove'* ]]
  [[ "$output" != *'removed (retired)'* ]]
}

@test "host without Codex skips the step" {
  rm "$TEST_DIR/bin/codex"
  export AICODINGSETUP_SKIP_NETWORK=0
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [ ! -e "$LOG" ]
}

@test "a user-owned Superpowers directory is preserved" {
  export AICODINGSETUP_SKIP_NETWORK=0
  mkdir -p "$HOME/.codex/skills/superpowers"
  echo keep > "$HOME/.codex/skills/superpowers/mine"
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/.codex/skills/superpowers/mine")" = keep ]
}

@test "a user-owned Superpowers link elsewhere is preserved" {
  export AICODINGSETUP_SKIP_NETWORK=0
  mkdir -p "$HOME/my-skills" "$HOME/.codex/skills"
  ln -s "$HOME/my-skills" "$HOME/.codex/skills/superpowers"
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/.codex/skills/superpowers")" = "$HOME/my-skills" ]
}

@test "a link into another marketplace's Superpowers cache is preserved" {
  export AICODINGSETUP_SKIP_NETWORK=0
  local other="$HOME/.codex/plugins/cache/my-local/superpowers/7.0.1/skills"
  mkdir -p "$other" "$HOME/.codex/skills"
  ln -s "$other" "$HOME/.codex/skills/superpowers"
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/.codex/skills/superpowers")" = "$other" ]
}

@test "scheduled sync reports a failed removal as a failure" {
  export AICODINGSETUP_SKIP_NETWORK=0 AICODING_SYNC_MODE=boot REMOVE_STATUS=1
  _provision_tool_ready() { return 0; }
  run install_codex_plugins
  [ "$status" -ne 0 ]
}

@test "a stamped Codex home asks Codex about no plugin" {
  export AICODINGSETUP_SKIP_NETWORK=0
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [ -f "$HOME/.codex/.aicoding-superpowers-retired" ]
  : > "$LOG"
  export REMOVE_STATUS=1
  run install_codex_plugins
  [ "$status" -eq 0 ]
  if grep -q 'plugin' "$LOG"; then false; fi
}

# Guards: a home that visibly holds no Superpowers must cost no call to Codex
# and no stamp, so the plugin is still seen if the account brings it back.
@test "a marketplace cache without Superpowers settles it without asking Codex" {
  export AICODINGSETUP_SKIP_NETWORK=0 AICODING_SYNC_MODE=boot REMOVE_STATUS=1
  _provision_tool_ready() { return 0; }
  rm -rf "$HOME/.codex/plugins/cache/openai-curated-remote/superpowers"
  mkdir -p "$HOME/.codex/plugins/cache/openai-curated-remote/pages/0.1.50"
  run install_codex_plugins
  [ "$status" -eq 0 ]
  if grep -q 'plugin' "$LOG" 2>/dev/null; then false; fi
  [ ! -e "$HOME/.codex/.aicoding-superpowers-retired" ]
}

@test "a successful removal writes the stamp" {
  export AICODINGSETUP_SKIP_NETWORK=0
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [ -f "$HOME/.codex/.aicoding-superpowers-retired" ]
}

@test "a failed removal writes no stamp" {
  export AICODINGSETUP_SKIP_NETWORK=0 REMOVE_STATUS=1
  run install_codex_plugins
  [ ! -e "$HOME/.codex/.aicoding-superpowers-retired" ]
}

@test "the stamp lands in the physical home of a symlinked CODEX_HOME" {
  export AICODINGSETUP_SKIP_NETWORK=0
  mkdir -p "$TEST_DIR/real"
  ln -s "$TEST_DIR/real" "$TEST_DIR/link"
  export CODEX_HOME="$TEST_DIR/link"
  run install_codex_plugins
  [ "$status" -eq 0 ]
  [ -f "$TEST_DIR/real/.aicoding-superpowers-retired" ]
}

@test "a stamped home still removes the managed skills link" {
  export AICODINGSETUP_SKIP_NETWORK=0
  run install_codex_plugins
  mkdir -p "$HOME/.codex/skills"
  ln -s "$PACKAGE/skills" "$HOME/.codex/skills/superpowers"
  run install_codex_plugins
  [ ! -L "$HOME/.codex/skills/superpowers" ]
}
