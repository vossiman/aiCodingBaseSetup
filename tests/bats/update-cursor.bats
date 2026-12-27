#!/usr/bin/env bats
setup() {
  : "${BLUEPRINT_ROOT:?run via run.sh}"
  export TMP; TMP=$(mktemp -d)
  export HOME="$TMP/home" AICODING_STATE_DIR="$TMP/state" AICODING_DATA_DIR="$TMP/data"
  mkdir -p "$HOME/.local/bin" "$TMP/stubs" "$TMP/package/dist-package"
  export PATH="$TMP/stubs:/usr/bin:/bin"
  export CURSOR_TEST_VERSION=2026.09.10-fd3934a
  printf '#!/bin/sh\necho %s\n' "$CURSOR_TEST_VERSION" > "$TMP/package/dist-package/cursor-agent"
  chmod +x "$TMP/package/dist-package/cursor-agent"
  tar -czf "$TMP/package.tar.gz" -C "$TMP/package" dist-package
  cat > "$TMP/stubs/curl" <<'STUB'
#!/bin/bash
case "$*" in
  *https://cursor.com/install*) printf 'DOWNLOAD_URL="https://downloads.cursor.com/lab/%s/${OS}/${ARCH}/agent-cli-package.tar.gz"\n' "$CURSOR_TEST_VERSION" ;;
  *https://downloads.cursor.com/lab/*)
    dest=
    while [ "$#" -gt 0 ]; do
      if [ "$1" = -o ]; then dest=$2; shift 2; else shift; fi
    done
    [ -n "$dest" ] || exit 9
    cp "$TMP/package.tar.gz" "$dest" ;;
  *) exit 8 ;;
esac
STUB
  chmod +x "$TMP/stubs/curl"
  unset AICODINGSETUP_SKIP_NETWORK
  . "$BLUEPRINT_ROOT/lib/update-results.sh"
  . "$BLUEPRINT_ROOT/lib/update-components.sh"
}
teardown() { rm -rf "$TMP"; }
@test "Cursor stages exact vendor archive and activates both Linux aliases" {
  run aicoding_update_component cursor
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/agent" --version)" = "$CURSOR_TEST_VERSION" ]
  [ "$("$HOME/.local/bin/cursor-agent" --version)" = "$CURSOR_TEST_VERSION" ]
  jq -e '.components.cursor.state == "updated"' "$AICODING_RESULTS_FILE"
}
@test "Cursor version mismatch preserves existing launcher" {
  printf '#!/bin/sh\necho old\n' > "$HOME/.local/bin/agent"
  chmod +x "$HOME/.local/bin/agent"
  export CURSOR_TEST_VERSION=2026.09.11-abcdef0
  run aicoding_update_component cursor
  [ "$status" -ne 0 ]
  [ "$("$HOME/.local/bin/agent")" = old ]
  jq -e '.components.cursor.reason == "staged_version_mismatch"' "$AICODING_RESULTS_FILE"
}
@test "Cursor rejects archive links without touching their destination" {
  ln -s "$TMP/escaped" "$TMP/package/dist-package/escape"
  tar -czf "$TMP/package.tar.gz" -C "$TMP/package" dist-package
  run aicoding_update_component cursor
  [ "$status" -ne 0 ]
  [ ! -e "$TMP/escaped" ]
  jq -e '.components.cursor.reason == "archive_invalid"' "$AICODING_RESULTS_FILE"
}
@test "Cursor does no download under network guard" {
  export AICODINGSETUP_SKIP_NETWORK=1
  run aicoding_update_component cursor
  [ "$status" -ne 0 ]
  jq -e '.components.cursor.reason == "network_disabled"' "$AICODING_RESULTS_FILE"
}
@test "Cursor reuses verified release and rejects later tampering" {
  aicoding_update_component cursor
  aicoding_update_component cursor
  jq -e '.components.cursor.state == "current"' "$AICODING_RESULTS_FILE"
  printf '\n# tamper\n' >> "$AICODING_DATA_DIR/versions/cursor/$CURSOR_TEST_VERSION/cursor-agent"
  run aicoding_update_component cursor
  [ "$status" -ne 0 ]
  jq -e '.components.cursor.reason == "existing_release_invalid"' "$AICODING_RESULTS_FILE"
}
@test "Cursor refuses malformed vendor metadata without executing it" {
  cat > "$TMP/stubs/curl" <<'STUB'
#!/bin/sh
echo 'touch "$HOME/installer-executed"'
echo 'https://downloads.cursor.com/lab/../../escape/linux/x64/agent-cli-package.tar.gz'
STUB
  run aicoding_update_component cursor
  [ "$status" -ne 0 ]
  [ ! -e "$HOME/installer-executed" ]
  jq -e '.components.cursor.reason == "target_version_unavailable"' "$AICODING_RESULTS_FILE"
}
@test "host preparation includes installed Cursor runtime" {
  . "$BLUEPRINT_ROOT/lib/provision.sh"
  _provision_ensure_update_components() { return 0; }
  cp "$TMP/package/dist-package/cursor-agent" "$TMP/stubs/agent"
  run aicoding_prepare_installed_config_tools
  [ "$status" -eq 0 ]
  [ -x "$HOME/.local/bin/agent" ]
  jq -e '.components.cursor.state == "updated"' "$AICODING_RESULTS_FILE"
}

@test "Cursor config reports unavailable Linux CLI before a missing receipt" {
  export AICODING_REQUIRE_UPDATE_RECEIPT=1
  . "$BLUEPRINT_ROOT/lib/provision.sh"
  _provision_ensure_update_components() { return 0; }
  run aicoding_installed_components
  [ "$status" -eq 0 ]
  [ "$output" = aicoding ]
  run aicoding_prepare_installed_config_tools
  [ "$status" -eq 0 ]
  [[ "$output" != *"Updating cursor"* ]]
  run aicoding_config_is_compatible "$HOME/.cursor/mcp.json"
  [ "$status" -ne 0 ]
  [ "$output" = cursor_not_installed ]
  [ ! -e "$HOME/.local/bin/agent" ]
}

@test "Windows mounted Cursor is not treated as an installed Linux runtime" {
  export AICODING_REQUIRE_UPDATE_RECEIPT=1
  export AICODING_WSL_MOUNT_PREFIX="$TMP/mnt/"
  mkdir -p "$TMP/mnt/c/bin"
  cp "$TMP/package/dist-package/cursor-agent" "$TMP/mnt/c/bin/agent"
  export PATH="$TMP/mnt/c/bin:$PATH"
  run aicoding_installed_components
  [ "$status" -eq 0 ]
  [ "$output" = aicoding ]
  run aicoding_config_is_compatible "$HOME/.cursor/mcp.json"
  [ "$status" -ne 0 ]
  [ "$output" = cursor_not_installed ]
}

@test "installed Linux Cursor still requires a verified update receipt" {
  export AICODING_REQUIRE_UPDATE_RECEIPT=1
  cp "$TMP/package/dist-package/cursor-agent" "$TMP/stubs/cursor-agent"
  run aicoding_installed_components
  [ "$status" -eq 0 ]
  [ "$output" = $'aicoding\ncursor' ]
  run aicoding_config_is_compatible "$HOME/.cursor/mcp.json"
  [ "$status" -ne 0 ]
  [ "$output" = cursor_update_not_verified ]
}

@test "Cursor enrollment explains why an unavailable CLI leaves configuration unchanged" {
  . "$BLUEPRINT_ROOT/lib/provision-managed-files.sh"
  warn() { printf 'WARN: %s\n' "$*"; }
  export AICODING_REQUIRE_UPDATE_RECEIPT=1
  run _aicoding_initial_config_ready "$HOME/.cursor/mcp.json"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no supported Linux agent or cursor-agent found"* ]]
  [[ "$output" == *"host profile does not install absent tools"* ]]
}

# Guards: a host without OpenCode reported "config: blocked" on every sync,
# because its gate asked for an update receipt before asking for the tool.
@test "an absent harness is reported as not installed, not as a missing receipt" {
  export AICODING_REQUIRE_UPDATE_RECEIPT=1
  local pair
  for pair in \
      .pi/agent/extensions/bw-deny-files.ts=pi \
      .codex/config.toml=codex \
      .config/opencode/opencode.json=opencode \
      .claude/settings.json=claude; do
    run aicoding_config_is_compatible "$HOME/${pair%%=*}"
    [ "$status" -ne 0 ]
    [ "$output" = "${pair##*=}_not_installed" ]
  done
}

@test "enrollment does not defer on a tool that is not installed" {
  . "$BLUEPRINT_ROOT/lib/provision-managed-files.sh"
  warn() { printf 'WARN: %s\n' "$*"; }
  info() { printf 'INFO: %s\n' "$*"; }
  export AICODING_REQUIRE_UPDATE_RECEIPT=1
  _AICODING_INITIAL_CONFIG_DEFERRED=0
  _aicoding_initial_config_ready "$HOME/.pi/agent/extensions/bw-deny-files.ts" > "$TMP/out" || true
  [ "$_AICODING_INITIAL_CONFIG_DEFERRED" = 0 ]
  grep -q 'INFO: .*pi_not_installed' "$TMP/out"
  local reason
  if reason=$(_install_config_gate "$HOME/.pi/agent/extensions/bw-deny-files.ts" 2>/dev/null); then
    false
  fi
  [ "$reason" = pi_not_installed ]
}
