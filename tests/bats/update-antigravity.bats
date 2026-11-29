#!/usr/bin/env bats
setup() {
  : "${BLUEPRINT_ROOT:?run via run.sh}"
  export TMP; TMP=$(mktemp -d)
  export HOME="$TMP/home" AICODING_STATE_DIR="$TMP/state" AICODING_DATA_DIR="$TMP/data"
  mkdir -p "$HOME/.local/bin" "$TMP/stubs" "$TMP/package"
  export PATH="$TMP/stubs:/usr/bin:/bin"
  export AGY_TEST_VERSION=1.5.20
  export AGY_TEST_URL=https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.20-1/linux-x64/cli.tar.gz
  printf '#!/bin/sh\ncase "$1" in --version) echo 1.5.20 ;; *) echo "disable=$AGY_CLI_DISABLE_AUTO_UPDATE args=$*" ;; esac\n' \
    > "$TMP/package/antigravity"
  chmod +x "$TMP/package/antigravity"
  pack
  cat > "$TMP/stubs/curl" <<'STUB'
#!/bin/bash
case "$*" in
  *manifests/linux_*) printf '{"version":"%s","url":"%s","sha512":"%s"}\n' "$AGY_TEST_VERSION" "$AGY_TEST_URL" "$AGY_TEST_SHA" ;;
  *https://storage.googleapis.com/*)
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
pack() {
  tar -czf "$TMP/package.tar.gz" -C "$TMP/package" .
  AGY_TEST_SHA=$(sha512sum "$TMP/package.tar.gz" | cut -d' ' -f1); export AGY_TEST_SHA
}
reason_is() { jq -e --arg r "$1" '.components.antigravity.reason == $r' "$AICODING_RESULTS_FILE"; }

@test "Antigravity stages the manifest archive and turns the self-updater off" {
  run aicoding_update_component antigravity
  [ "$status" -eq 0 ]
  [ "$("$HOME/.local/bin/agy" --version)" = 1.5.20 ]
  [ "$("$HOME/.local/bin/agy" -p hi)" = "disable=true args=-p hi" ]
  jq -e '.components.antigravity.state == "updated"' "$AICODING_RESULTS_FILE"
}

@test "Antigravity: agy update runs the aicoding updater" {
  aicoding_update_component antigravity
  printf '#!/bin/sh\necho "auto-update $*"\n' > "$HOME/.local/bin/aicoding-auto-update"
  chmod +x "$HOME/.local/bin/aicoding-auto-update"
  run "$HOME/.local/bin/agy" update
  [ "$status" -eq 0 ]
  [[ "$output" == *"auto-update --once"* ]]
  run "$HOME/.local/bin/agy" update --help
  [ "$status" -eq 0 ]
  [ "$output" = "disable=true args=update --help" ]
  run "$HOME/.local/bin/agy" update 1.2.3
  [ "$status" -eq 2 ]
  if [[ "$output" == *"auto-update --once "* ]]; then false; fi
}

@test "Antigravity is selected before install only in a proven container" {
  . "$BLUEPRINT_ROOT/lib/sync.sh"
  _sync_explicit_profile() { echo "$TEST_PROFILE"; }
  TEST_PROFILE='' AICODING_CONTAINER_RUNTIME=0 run aicoding_installed_components
  if grep -qx antigravity <<<"$output"; then false; fi
  TEST_PROFILE=host AICODING_CONTAINER_RUNTIME=1 run aicoding_installed_components
  if grep -qx antigravity <<<"$output"; then false; fi
  TEST_PROFILE='' AICODING_CONTAINER_RUNTIME=1 run aicoding_installed_components
  grep -qx antigravity <<<"$output"
  TEST_PROFILE=container AICODING_CONTAINER_RUNTIME=0 run aicoding_installed_components
  grep -qx antigravity <<<"$output"
}

@test "MCP packages registered only in Antigravity are selected" {
  mkdir -p "$HOME/.gemini/config"
  run _aicoding_mcp_selected context7
  [ "$status" -ne 0 ]
  echo '{"mcpServers":{"context7":{},"playwright":{}}}' > "$HOME/.gemini/config/mcp_config.json"
  _aicoding_mcp_selected context7
  _aicoding_mcp_selected playwright
}

@test "Antigravity refuses a checksum mismatch" {
  AGY_TEST_SHA=$(printf 'a%.0s' {1..128}); export AGY_TEST_SHA
  run aicoding_update_component antigravity
  [ "$status" -ne 0 ]
  [ ! -e "$HOME/.local/bin/agy" ]
  reason_is archive_checksum_mismatch
}

@test "Antigravity refuses archives with anything but the one binary" {
  ln -s "$TMP/escaped" "$TMP/package/escape"
  pack
  run aicoding_update_component antigravity
  [ "$status" -ne 0 ]
  [ ! -e "$TMP/escaped" ]
  reason_is archive_invalid
}

@test "Antigravity refuses a manifest with a foreign host, traversal or bad version" {
  local url
  for url in https://example.com/a.tar.gz \
      https://storage.googleapis.com/antigravity-public/antigravity-cli/../../x/a.tar.gz; do
    export AGY_TEST_URL=$url
    run aicoding_update_component antigravity
    [ "$status" -ne 0 ]
    reason_is target_version_unavailable
  done
  export AGY_TEST_URL=https://storage.googleapis.com/antigravity-public/antigravity-cli/a.tar.gz
  export AGY_TEST_VERSION=../../x
  run aicoding_update_component antigravity
  [ "$status" -ne 0 ]
  reason_is target_version_unavailable
}

@test "Antigravity version mismatch activates nothing" {
  export AGY_TEST_VERSION=1.5.21
  run aicoding_update_component antigravity
  [ "$status" -ne 0 ]
  [ ! -e "$HOME/.local/bin/agy" ]
  reason_is staged_version_mismatch
}

@test "Antigravity reuses a verified release and rejects later tampering" {
  aicoding_update_component antigravity
  aicoding_update_component antigravity
  jq -e '.components.antigravity.state == "current"' "$AICODING_RESULTS_FILE"
  printf '\n# tamper\n' >> "$AICODING_DATA_DIR/versions/antigravity/1.5.20/agy"
  run aicoding_update_component antigravity
  [ "$status" -ne 0 ]
  reason_is existing_release_invalid
}

@test "Antigravity does no download under the network guard" {
  export AICODINGSETUP_SKIP_NETWORK=1
  run aicoding_update_component antigravity
  [ "$status" -ne 0 ]
  reason_is network_disabled
}

@test "Antigravity config waits for an installed CLI and a verified receipt" {
  export AICODING_REQUIRE_UPDATE_RECEIPT=1
  run aicoding_config_is_compatible "$HOME/.gemini/config/hooks.json"
  [ "$status" -ne 0 ]
  [ "$output" = antigravity_not_installed ]
  cp "$TMP/package/antigravity" "$TMP/stubs/agy"
  run aicoding_config_is_compatible "$HOME/.gemini/config/hooks.json"
  [ "$status" -ne 0 ]
  [ "$output" = antigravity_update_not_verified ]
  aicoding_update_component antigravity
  run aicoding_config_is_compatible "$HOME/.gemini/config/hooks.json"
  [ "$status" -eq 0 ]
}
