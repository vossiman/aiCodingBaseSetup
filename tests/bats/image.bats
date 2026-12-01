#!/usr/bin/env bats
#
# Static contracts for the custom base image (spec: 2026-08-06-custom-base-image-design).
# Everything here is file inspection — no docker, no network. The cross-file
# pins (tmux commit, daemon.json caps) exist so drifting one side breaks CI.

IMAGE_DIR="$BLUEPRINT_ROOT/image"

@test "image: daemon.json bakes the same log rotation caps as ensure_dind_log_rotation" {
  run jq -r '.["log-driver"] + " " + .["log-opts"]["max-size"] + " " + (.["log-opts"]["max-file"])' \
    "$IMAGE_DIR/daemon.json"
  [ "$status" -eq 0 ]
  [ "$output" = "json-file 20m 3" ]
}

@test "image: build devcontainer.json is valid JSON with dockerfile build" {
  run jq -r '.build.dockerfile' "$IMAGE_DIR/devcontainer.json"
  [ "$status" -eq 0 ]
  [ "$output" = "Dockerfile" ]
}

@test "image: build devcontainer.json uses the official docker-in-docker feature" {
  run jq -e '.features["ghcr.io/devcontainers/features/docker-in-docker:2"]' "$IMAGE_DIR/devcontainer.json"
  [ "$status" -eq 0 ]
}

@test "image workflow: patches docker-init.sh after the devcontainer build" {
  grep -qF -- '-f image/Dockerfile.tmp-on-disk' "$BLUEPRINT_ROOT/.github/workflows/build-base-image.yml"
  grep -qF 'tmp-on-disk.sh' "$IMAGE_DIR/Dockerfile.tmp-on-disk"
  grep -qF 'Dockerfile.tmp-on-disk' "$IMAGE_DIR/README.md"
}

@test "image: tmp-on-disk swaps the dind tmpfs mount for a once-per-start wipe" {
  init="$BATS_TEST_TMPDIR/docker-init.sh"
  cat > "$init" <<'SH'
#!/bin/sh
dockerd_start="$(cat << 'INNEREOF'
    # Mount /tmp (conditionally)
    if ! mountpoint -q /tmp; then
        mount -t tmpfs none /tmp
    fi

    dockerd > /tmp/dockerd.log 2>&1 &
INNEREOF
)"
SH
  TMP_ON_DISK_INIT="$init" run bash "$IMAGE_DIR/tmp-on-disk.sh"
  [ "$status" -eq 0 ]
  run grep -c 'mount -t tmpfs' "$init"
  [ "$output" = "0" ]
  grep -qF '/var/lib/devbox-tmp-boot' "$init"
  sh -n "$init"
}

@test "image: tmp-on-disk fails the build when upstream's mount block changes" {
  init="$BATS_TEST_TMPDIR/docker-init.sh"
  printf '#!/bin/sh\nmount -t tmpfs tmpfs /tmp\n' > "$init"
  TMP_ON_DISK_INIT="$init" run bash "$IMAGE_DIR/tmp-on-disk.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"upstream changed"* ]]
}

# container-start.sh against a runtime whose hook records how it was started
container_start_home() {
  export HOME="$BATS_TEST_TMPDIR/home"
  DATA="$HOME/.local/share/aicoding"
  mkdir -p "$DATA/current" "$DATA/versions/aicoding/rel1"
  cat > "$DATA/versions/aicoding/rel1/on-start.sh" <<'SH'
printf '%s\n' "$0" "$PWD" "$USER" "$SHELL" "$DEVPOD_WORKSPACE_ID" "${_NVS_STRIPPED:-unset}" > "$HOME/hook"
for fd in /proc/$$/fd/*; do readlink "$fd"; done > "$HOME/hook-fds"
echo "hook says hi"
SH
}

container_start() {
  run env -u AICODING_DATA_DIR _NVS_STRIPPED=1 DEVPOD_WORKSPACE_ID=ws bash "$IMAGE_DIR/container-start.sh" </dev/null
}

@test "image: container-start runs the active runtime's on-start.sh, with login variables and no inherited descriptor" {
  container_start_home
  ln -s ../versions/aicoding/rel1 "$DATA/current/aicoding"
  exec 71>"$BATS_TEST_TMPDIR/caller.lock"
  container_start
  exec 71>&-
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  mapfile -t got < "$HOME/hook"
  [ "${got[0]}" = "$(readlink -f "$DATA/versions/aicoding/rel1/on-start.sh")" ]
  [ "${got[1]}" = "$HOME" ]
  [ "${got[2]}" = "$(id -un)" ]
  [ -n "${got[3]}" ]
  [ "${got[4]}" = ws ]
  [ "${got[5]}" = unset ]
  if grep -qF caller.lock "$HOME/hook-fds"; then false; fi
  grep -q 'hook says hi' "$HOME/.cache/aicoding/container-start.log"
  # an unusable log never skips the hook
  rm "$HOME/hook"; rm -rf "$HOME/.cache"; mkdir -p "$HOME/.cache/aicoding/container-start.log"
  container_start
  [ "$status" -eq 0 ] && [ -e "$HOME/hook" ]
  rm "$HOME/hook"; rm -rf "$HOME/.cache"; : > "$HOME/.cache"
  container_start
  [ "$status" -eq 0 ] && [ -e "$HOME/hook" ]
}

@test "image: container-start does nothing without an activated release" {
  container_start_home
  local case
  for case in none directory dangling outside unsafe release-symlink escaping-hook; do
    rm -rf "$DATA/current" "$DATA/versions/aicoding/link" "$DATA/versions/aicoding/esc"
    mkdir -p "$DATA/current" "$BATS_TEST_TMPDIR/else"
    cp "$DATA/versions/aicoding/rel1/on-start.sh" "$BATS_TEST_TMPDIR/else/"
    case "$case" in
      none) ;;
      directory) cp -r "$DATA/versions/aicoding/rel1" "$DATA/current/aicoding" ;;
      dangling) ln -s ../versions/aicoding/gone "$DATA/current/aicoding" ;;
      outside) ln -s "$BATS_TEST_TMPDIR/else" "$DATA/current/aicoding" ;;
      unsafe) ln -s ../versions/aicoding/rel1/../rel1 "$DATA/current/aicoding" ;;
      release-symlink)
        ln -s "$BATS_TEST_TMPDIR/else" "$DATA/versions/aicoding/link"
        ln -s ../versions/aicoding/link "$DATA/current/aicoding" ;;
      escaping-hook)
        mkdir "$DATA/versions/aicoding/esc"
        ln -s "$BATS_TEST_TMPDIR/else/on-start.sh" "$DATA/versions/aicoding/esc/on-start.sh"
        ln -s ../versions/aicoding/esc "$DATA/current/aicoding" ;;
    esac
    container_start
    [ "$status" -eq 0 ] || { echo "$case: status $status"; false; }
    [ ! -e "$HOME/hook" ] && [ ! -e "$HOME/.cache" ] || { echo "$case ran or logged"; false; }
  done
}

@test "image: docker-init.sh starts container-start detached as its last step, once" {
  init="$BATS_TEST_TMPDIR/docker-init.sh"
  printf '#!/bin/sh\nset -e\necho docker up\nexec "$@"\n' > "$init"
  CONTAINER_START_INIT="$init" run bash "$IMAGE_DIR/container-start-install.sh"
  [ "$status" -eq 0 ]
  CONTAINER_START_INIT="$init" run bash "$IMAGE_DIR/container-start-install.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c container-start.sh "$init")" -eq 1 ]
  [[ "$(tail -n 2 "$init")" == 'setsid -f /usr/local/share/aicoding/container-start.sh </dev/null >/dev/null 2>&1 || :'$'\n''exec "$@"' ]]
  # the hook missing or failing never fails the container's start
  run sh "$init" echo main
  [ "$status" -eq 0 ]
  [ "$output" = $'docker up\nmain' ]
  # a slow hook neither holds the start nor its pipes
  printf '#!/bin/sh\nsleep 5\n' > "$BATS_TEST_TMPDIR/slow"; chmod +x "$BATS_TEST_TMPDIR/slow"
  sed -i "s#/usr/local/share/aicoding/container-start.sh#$BATS_TEST_TMPDIR/slow#" "$init"
  local start=$SECONDS
  run sh "$init" echo main
  [ "$status" -eq 0 ]
  [ $((SECONDS - start)) -lt 4 ]
}

@test "image: container-start-install fails the build when upstream's ending changes" {
  init="$BATS_TEST_TMPDIR/docker-init.sh"
  printf '#!/bin/sh\nexec "$@"\necho more\n' > "$init"
  CONTAINER_START_INIT="$init" run bash "$IMAGE_DIR/container-start-install.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"upstream changed"* ]]
}

@test "image: the second build pass installs container-start, and the smoke test proves it" {
  grep -qE '^COPY --chmod=0755 container-start.sh container-start-install.sh /usr/local/share/aicoding/$' "$IMAGE_DIR/Dockerfile.tmp-on-disk"
  grep -qE '^RUN .*container-start-install.sh$' "$IMAGE_DIR/Dockerfile.tmp-on-disk"
  [ -x "$IMAGE_DIR/container-start.sh" ]
  bash -n "$IMAGE_DIR/container-start.sh"
  grep -qF 'cs_started 2' "$IMAGE_DIR/smoke-test.sh"
}

@test "image: build devcontainer.json keeps user codespace (mount contract)" {
  run jq -r '.remoteUser + " " + .containerUser' "$IMAGE_DIR/devcontainer.json"
  [ "$status" -eq 0 ]
  [ "$output" = "codespace codespace" ]
}

@test "image: Dockerfile exists and builds from devcontainers/base:ubuntu" {
  run grep -E '^FROM mcr\.microsoft\.com/devcontainers/base:ubuntu' "$IMAGE_DIR/Dockerfile"
  [ "$status" -eq 0 ]
}

@test "image: Dockerfile tmux pin matches ensure_tmux's commit" {
  # Same commit in both places or artifact regressions return on one path.
  local df_commit lib_commit
  df_commit=$(grep -oE 'TMUX_COMMIT=[0-9a-f]{40}' "$IMAGE_DIR/Dockerfile" | head -1 | cut -d= -f2)
  lib_commit=$(grep -oE '^AICODING_TMUX_COMMIT_PIN="[0-9a-f]{40}"' "$BLUEPRINT_ROOT/lib/provision-system.sh" | cut -d'"' -f2)
  [ -n "$df_commit" ]
  [ "$df_commit" = "$lib_commit" ]
}

@test "image: Dockerfile writes the tmux commit marker ensure_tmux checks" {
  run grep -F '/usr/local/share/aicoding/tmux-commit' "$IMAGE_DIR/Dockerfile"
  [ "$status" -eq 0 ]
}

@test "image: Dockerfile bakes daemon.json" {
  run grep -E 'COPY +daemon\.json +/etc/docker/daemon\.json' "$IMAGE_DIR/Dockerfile"
  [ "$status" -eq 0 ]
}

@test "image: Dockerfile renames uid-1000 user to codespace" {
  run grep -F 'usermod -l codespace vscode' "$IMAGE_DIR/Dockerfile"
  [ "$status" -eq 0 ]
}

@test "image: Dockerfile does not bake Playwright browsers or nvm" {
  # The Chromium shared libs ARE baked (apt); the browser download is not.
  run grep -iE 'install-browser|playwright install|ms-playwright|nvm|nvs' "$IMAGE_DIR/Dockerfile"
  [ "$status" -ne 0 ]
}

@test "image: Dockerfile bakes the Playwright Chromium shared libs" {
  for lib in libgbm1 libnss3 libatk1.0-0t64 libxkbcommon0; do
    grep -qF "$lib" "$IMAGE_DIR/Dockerfile" || { echo "missing $lib"; return 1; }
  done
}

@test "image: Dockerfile Go pin matches ensure_go's version" {
  local df_ver lib_ver
  df_ver=$(grep -oE 'GO_VERSION=[0-9.]+' "$IMAGE_DIR/Dockerfile" | head -1 | cut -d= -f2)
  lib_ver=$(grep -oE 'goversion="[0-9.]+"' "$BLUEPRINT_ROOT/lib/provision-system.sh" | cut -d'"' -f2)
  [ -n "$df_ver" ] && [ "$df_ver" = "$lib_ver" ]
}

@test "image: Dockerfile puts Go on PATH so ensure_go short-circuits" {
  grep -qE '^ENV PATH=.*(/usr/local/go/bin)' "$IMAGE_DIR/Dockerfile"
  # devpod lifecycle hooks run under su, which takes PATH from /etc/environment.
  grep -E "/etc/environment" "$IMAGE_DIR/Dockerfile" | grep -q '/usr/local/go/bin'
  grep -F 'seeds on PATH under su' "$IMAGE_DIR/smoke-test.sh" | grep -q 'command -v go'
}

@test "image: frogmouth seed lives outside ~/.local/share/uv (host-mount candidate)" {
  grep -qF 'uv tool install --python 3.12 frogmouth' "$IMAGE_DIR/Dockerfile"
  grep -qE 'UV_TOOL_DIR=/opt/uv/tools' "$IMAGE_DIR/Dockerfile"
  grep -qE 'UV_PYTHON_INSTALL_DIR=/opt/uv/python' "$IMAGE_DIR/Dockerfile"
  grep -qF 'frogmouth' "$IMAGE_DIR/smoke-test.sh"
}

@test "image: Dockerfile seeds no mount-shadowed path" {
  # ~/.codex, ~/.claude, ~/.cursor, ~/.local/share/opencode, ~/.aicodingsetup are
  # host binds at runtime; a seed left ONLY there would vanish. ~/.codex may be
  # used as an installer scratch dir but must be removed afterwards (rm -rf).
  if grep -qE '\.codex' "$IMAGE_DIR/Dockerfile"; then
    grep -qE 'rm -rf .*\.codex' "$IMAGE_DIR/Dockerfile"
  fi
}

@test "image: codex seed carries its code-mode sidecar" {
  # Flattening the codex symlink drops the release layout, so the sidecar
  # `codex-code-mode-host` must be copied next to the binary and asserted.
  # Seeding `codex` alone ships a codex whose Code Mode fails closed
  # ("host executable was not found", 2026-08-12).
  grep -qF 'cp "$codex_host" ~/.local/bin/codex-code-mode-host' "$IMAGE_DIR/Dockerfile"
  grep -qF '[ -x ~/.local/bin/codex-code-mode-host ]' "$IMAGE_DIR/Dockerfile"
  grep -qF 'codex-code-mode-host' "$IMAGE_DIR/smoke-test.sh"
}

@test "image: OpenCode seed is v2 from a checksum-verified release archive, never the v1 installer" {
  if grep -qE 'curl[^#]*opencode\.ai/install' "$IMAGE_DIR/Dockerfile"; then false; fi
  grep -qF 'releases/download/$oc_tag/SHA256SUMS' "$IMAGE_DIR/Dockerfile"
  grep -qF 'sha256sum -c -' "$IMAGE_DIR/Dockerfile"
  grep -qF "grep -E '^v2" "$IMAGE_DIR/Dockerfile"
  grep -qF 'opencode seed is v2' "$IMAGE_DIR/smoke-test.sh"
}

@test "image: CI looks the OpenCode tag up with its token and the build uses it without the API" {
  local workflow="$BLUEPRINT_ROOT/.github/workflows/build-base-image.yml"
  grep -qF 'GH_TOKEN: ${{ github.token }}' "$workflow"
  grep -qF 'echo "OPENCODE_TAG=$tag" >> "$GITHUB_ENV"' "$workflow"
  [ "$(jq -r .build.args.OPENCODE_TAG "$IMAGE_DIR/devcontainer.json")" = '${localEnv:OPENCODE_TAG}' ]
  resolve=$(sed -n '/^    oc_tag=/,/tail -n 1); /p' "$IMAGE_DIR/Dockerfile" | sed 's/ \\$//; s/; $//')
  [ -n "$resolve" ]
  curl() { echo called >> "$BATS_TEST_TMPDIR/curl"; echo '[{"draft":false,"prerelease":false,"tag_name":"v2.1.0"},{"draft":false,"prerelease":true,"tag_name":"v2.9.0"}]'; }
  OPENCODE_TAG=v2.4.3; eval "$(tr '\n' ' ' <<<"$resolve")"
  [ "$oc_tag" = v2.4.3 ]
  [ ! -e "$BATS_TEST_TMPDIR/curl" ]
  OPENCODE_TAG=; eval "$(tr '\n' ' ' <<<"$resolve")"
  [ "$oc_tag" = v2.1.0 ]
  [ -e "$BATS_TEST_TMPDIR/curl" ]
}

@test "image: smoke-test.sh exists, is executable, and checks the core contract" {
  [ -x "$IMAGE_DIR/smoke-test.sh" ]
  run grep -c -E 'tmux-commit|daemon\.json|docker-init\.sh|codespace' "$IMAGE_DIR/smoke-test.sh"
  [ "$status" -eq 0 ]
}

@test "image: smoke-test.sh proves the DEVBOX_BASE_SHA build arg reached the image" {
  # Nothing else catches a silently-empty build arg: the image would ship
  # {"sha":""}, aicoding-status' _image_sha returns empty, _behind_paths fails
  # open, and the ⬆rebuild badge is dead forever with no signal.
  grep -q '/etc/devbox-base-release' "$IMAGE_DIR/smoke-test.sh"
  # …and it must assert the sha is non-empty, not merely that the file exists.
  grep -qE '\.sha.*length > 0' "$IMAGE_DIR/smoke-test.sh"
}

@test "image workflow: on-change + manual dispatch triggers, no schedule" {
  WORKFLOW="$BLUEPRINT_ROOT/.github/workflows/build-base-image.yml"
  [ -f "$WORKFLOW" ]
  # No scheduled builds: seeds self-update at boot, so a cron only churns
  # tags (decision 2026-08-09, see workflow header).
  run grep -qE '^[[:space:]]*(- )?(schedule|cron):' "$WORKFLOW"
  [ "$status" -ne 0 ]
  grep -q 'workflow_dispatch' "$WORKFLOW"
  grep -q 'image/' "$WORKFLOW"
}

@test "image workflow: pushes ghcr.io/vossiman/devbox-base and runs the smoke test" {
  WORKFLOW="$BLUEPRINT_ROOT/.github/workflows/build-base-image.yml"
  grep -q 'ghcr.io/vossiman/devbox-base' "$WORKFLOW"
  grep -q 'smoke-test.sh' "$WORKFLOW"
  grep -q 'packages: write' "$WORKFLOW"
}

@test "image workflow: PR builds never push" {
  WORKFLOW="$BLUEPRINT_ROOT/.github/workflows/build-base-image.yml"
  grep -qE "github.event_name != 'pull_request'" "$WORKFLOW"
}

@test "image workflow: build step passes --config image/devcontainer.json" {
  WORKFLOW="$BLUEPRINT_ROOT/.github/workflows/build-base-image.yml"
  grep -qF -- '--config image/devcontainer.json' "$WORKFLOW"
}

@test "image workflow: only main moves tags, and nothing commits a pin" {
  WORKFLOW="$BLUEPRINT_ROOT/.github/workflows/build-base-image.yml"
  # Login and push are both gated on main, so a branch dispatch never
  # publishes a build as :latest.
  [ "$(grep -c "github.event_name != 'pull_request' && github.ref == 'refs/heads/main'" "$WORKFLOW")" -eq 2 ]
  run grep -qE 'contents: write|git push|chore\(image\): pin' "$WORKFLOW"
  [ "$status" -ne 0 ]
}

@test "image: Dockerfile points npm's global prefix at user space" {
  # NodeSource npm defaults to root-owned /usr/lib; without this,
  # install_mcp_packages' unprivileged npm -g fails on every container.
  run grep -E '^ENV NPM_CONFIG_PREFIX=/home/codespace/\.local$' "$IMAGE_DIR/Dockerfile"
  [ "$status" -eq 0 ]
}

@test "image: Dockerfile sets Vienna timezone" {
  grep -qE '^ENV TZ=Europe/Vienna$' "$IMAGE_DIR/Dockerfile"
  grep -qF '/usr/share/zoneinfo/Europe/Vienna /etc/localtime' "$IMAGE_DIR/Dockerfile"
}

@test "image bakes /etc/devbox-base-release and CI wires the sha build-arg" {
  grep -q 'ARG DEVBOX_BASE_SHA' "$BLUEPRINT_ROOT/image/Dockerfile"
  grep -q '/etc/devbox-base-release' "$BLUEPRINT_ROOT/image/Dockerfile"
  grep -q 'DEVBOX_BASE_SHA.*localEnv:DEVBOX_BASE_SHA' "$BLUEPRINT_ROOT/image/devcontainer.json"
  grep -q 'DEVBOX_BASE_SHA:.*github.sha' "$BLUEPRINT_ROOT/.github/workflows/build-base-image.yml"
}

@test "every workflow action is pinned to a full commit SHA" {
  local bad
  bad=$(grep -rhoE '^\s*(- )?uses:\s*\S+' "$BLUEPRINT_ROOT/.github/workflows" \
        | grep -vE 'uses:\s*\S+@[0-9a-f]{40}$' || true)
  [ -z "$bad" ]
}

@test "no workflow grants write permission at workflow scope" {
  # Workflow-scope writes apply to every job, including ones that only build.
  # Writes belong on the single job that needs them.
  local f
  for f in "$BLUEPRINT_ROOT"/.github/workflows/*.yml; do
    run awk '/^jobs:/{exit} /^permissions:/{p=1;next} p&&/^[^ ]/{p=0} p&&/write/{print FILENAME": "$0}' "$f"
    [ -z "$output" ]
  done
}

@test "renovate config raises no scheduled PRs" {
  run jq -e '.extends | index("config:best-practices")' "$BLUEPRINT_ROOT/renovate.json"
  [ "$status" -eq 0 ]
  # The closed PR #94 was rejected for weekly PR noise. A schedule key or an
  # enabled non-security update set brings that back.
  run jq -e 'has("schedule")' "$BLUEPRINT_ROOT/renovate.json"
  [ "$status" -ne 0 ]
  run jq -e '.vulnerabilityAlerts.enabled == true' "$BLUEPRINT_ROOT/renovate.json"
  [ "$status" -eq 0 ]
}

@test "renovate never automerges: no rule may set automerge true" {
  # This repo has no branch protection (verified 2026-08-31), so an
  # automerged digest bump lands a compromised upstream tag on main with no
  # human in the loop — which undoes the SHA pinning in .github/workflows.
  run jq -e '[.packageRules[] | select(.automerge == true)] | length == 0' \
    "$BLUEPRINT_ROOT/renovate.json"
  echo "$output"
  [ "$status" -eq 0 ]
  run jq -e 'has("automerge") and .automerge == true' "$BLUEPRINT_ROOT/renovate.json"
  [ "$status" -ne 0 ]
}

@test "renovate config uses matchPackageNames, not the deprecated patterns key" {
  # renovate-config-validator only accepted matchPackagePatterns because
  # Renovate auto-migrates it; the migration prints matchPackageNames.
  run grep -c 'matchPackagePatterns' "$BLUEPRINT_ROOT/renovate.json"
  [ "$status" -eq 1 ]
}

@test "renovate workflow has no cron trigger" {
  run grep -c 'schedule:' "$BLUEPRINT_ROOT/.github/workflows/renovate.yml"
  [ "$status" -eq 1 ]
}
