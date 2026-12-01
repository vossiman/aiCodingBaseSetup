#!/usr/bin/env bash
# smoke-test.sh <image-ref> — assert the built devbox-base image honors the
# contract provisioning and the blueprint devcontainer.json rely on.
# Runs plain `docker run` checks first, then a privileged dind boot.
set -euo pipefail

IMG="${1:?usage: smoke-test.sh <image-ref>}"

fail=0
check() { # <desc> <cmd...>
  local desc="$1"; shift
  if docker run --rm --user codespace "$IMG" bash -lc "$*" >/dev/null 2>&1; then
    echo "ok:   $desc"
  else
    echo "FAIL: $desc  ($*)" >&2; fail=1
  fi
}

check "user codespace uid 1000"        '[ "$(id -un):$(id -u)" = codespace:1000 ]'
check "passwordless sudo"              'sudo -n true'
check "home is /home/codespace"        '[ "$HOME" = /home/codespace ]'
# A root build step with HOME=/home/codespace leaves root-owned files here
# (a baked ~/.cache/uv broke every uv call as the user). find must succeed.
check "home owned by codespace"        'out=$(find /home/codespace -xdev ! -user codespace -print -quit) && [ -z "$out" ]'
check "git"                            'command -v git'
check "gh"                             'command -v gh'
check "jq"                             'command -v jq'
check "ripgrep"                        'command -v rg'
check "GNU parallel (not moreutils)"   'parallel --version | head -1 | grep -q "GNU parallel"'
check "bubblewrap"                     'command -v bwrap'
check "bubblewrap is setuid"           '[ -u /usr/bin/bwrap ]'
check "kitty terminfo"                 'ls /usr/share/terminfo/x/xterm-kitty /etc/terminfo/x/xterm-kitty 2>/dev/null | grep -q .'
check "node + npm"                     'command -v node && command -v npm'
check "python3"                        'command -v python3'
check "uv seed"                        '[ -x ~/.local/bin/uv ]'
check "go baked (pin in provision-system)" 'go version | grep -q "go1\.22\.5 "'
check "frogmouth seed (runs on py3.12)" 'frogmouth --version'
check "frogmouth outside uv data dir"  '[[ "$(readlink -f "$(command -v frogmouth)")" != "$HOME/.local/share/uv/"* ]]'
check "playwright chromium libs baked" 'ldconfig -p | grep -q libgbm.so.1 && ldconfig -p | grep -q libnss3.so && ldconfig -p | grep -q libatk-1.0.so.0'
check "seeds on PATH under su"         'sudo su codespace -c "command -v uv && command -v go"'
check "tmux runs (deps resolved)"      'tmux -V'
check "tmux commit marker matches"     '[ "$(cat /usr/local/share/aicoding/tmux-commit)" = 13c10f672c7a6bc64b2d4829ae550d8d6caf61fe ]'
check "daemon.json log rotation baked" 'jq -e ".\"log-opts\".\"max-size\" == \"20m\"" /etc/docker/daemon.json'
check "docker-init.sh present"         '[ -x /usr/local/share/docker-init.sh ]'
check "claude seed"                    '[ -x ~/.local/bin/claude ]'
check "opencode seed"                  '[ -x ~/.local/bin/opencode ]'
check "opencode seed is v2, no v1 dir"  '~/.local/bin/opencode --version | grep -q "^opencode v2\." && [ ! -e ~/.opencode/bin/opencode ]'
check "codex seed"                     '[ -x ~/.local/bin/codex ]'
# Both halves or none: a lone `codex` is a codex whose Code Mode fails closed.
check "codex code-mode sidecar seed"   '[ -x ~/.local/bin/codex-code-mode-host ]'
check "cursor-agent seed (both names)" '[ -x ~/.local/bin/agent ] && [ -x ~/.local/bin/cursor-agent ]'
check "no mount-shadowed codex seed"   '[ ! -e ~/.codex ]'
check "locales de_AT + en_US"          'locale -a | grep -qi de_AT.utf8 && locale -a | grep -qi en_US.utf8'
check "no nvs/nvm land mines"          '! ls /usr/local/nvs 2>/dev/null && ! ls /usr/local/share/nvs 2>/dev/null'
# The ⬆rebuild badge compares this baked SHA against origin/main. If the
# DEVBOX_BASE_SHA build arg ever stops propagating (e.g. localEnv substitution
# in devcontainer.json silently yields ""), the image ships {"sha":""},
# aicoding-status fails open, and the badge is dead forever with no signal.
# Assert the value here, where a broken build arg is still visible.
check "image release stamp present"    '[ -f /etc/devbox-base-release ]'
check "image release sha non-empty"    'jq -e ".sha | type == \"string\" and length > 0" /etc/devbox-base-release'

echo "-- dind boot (privileged) --"
# -v /var/lib/docker -v /var/lib/containerd: anonymous volumes (auto-removed
# with --rm). In real workspaces the docker-in-docker feature's
# devcontainer.metadata mounts named volumes at these paths; without a real
# filesystem there, `docker info` still succeeds (dockerd starts fine on the
# containerd overlayfs snapshotter over overlayfs), but running an actual
# container fails when it tries to mount the container rootfs:
#   failed to mount /tmp/containerd-mountNNN: mount source: "overlay",
#   ... fstype: overlay ... err: invalid argument
# — overlay-on-overlayfs isn't mountable. This is NOT the nested-devbox-depth
# theory floated earlier: that theory's control experiment (docker:dind
# "worked" without an explicit volume) was confounded — docker:dind's
# Dockerfile declares `VOLUME /var/lib/docker`, so plain `docker run`
# auto-creates an anonymous volume for it, while vanilla ubuntu+docker-ce
# (which "failed") gets none. Confirmed 2026-08-07 on devbox-base:local: the
# same command without these volumes fails with the mount error above; with
# them, the full check (dockerd boot + `docker run hello-world`) passes at
# any nesting depth, including from inside an already-nested devbox session.
dind_log="$(mktemp)"
if docker run --rm --privileged -v /var/lib/docker -v /var/lib/containerd "$IMG" \
     /usr/local/share/docker-init.sh bash -c 'timeout 90 docker info && docker run --rm hello-world' \
     >"$dind_log" 2>&1; then
  echo "ok:   nested dockerd boots and runs a container"
else
  echo "FAIL: nested dockerd" >&2
  tail -n 30 "$dind_log" >&2
  fail=1
fi
rm -f "$dind_log"

echo "-- /tmp on disk, emptied per start (image/tmp-on-disk.sh) --"
check "docker-init.sh has no tmpfs mount" '! grep -q "mount -t tmpfs" /usr/local/share/docker-init.sh'
tmp_cid="$(docker run -d --privileged -v /var/lib/docker -v /var/lib/containerd "$IMG" \
  /usr/local/share/docker-init.sh sleep infinity)"
tmp_exec() { docker exec --user codespace "$tmp_cid" bash -c "$1"; }
tmp_ready() { # dockerd up means docker-init.sh got past the /tmp block
  for _ in $(seq 1 90); do tmp_exec 'docker info' >/dev/null 2>&1 && return 0; sleep 1; done
  return 1
}
if tmp_ready \
   && tmp_exec '! mountpoint -q /tmp && [ "$(stat -c %a /tmp)" = 1777 ] && [ -s /tmp/dockerd.log ]' \
   && tmp_exec 'touch /tmp/survives-running' && sleep 2 \
   && tmp_exec '[ -e /tmp/survives-running ]' \
   && docker restart "$tmp_cid" >/dev/null && tmp_ready \
   && tmp_exec '[ ! -e /tmp/survives-running ] && [ "$(stat -c %a /tmp)" = 1777 ] && [ -s /tmp/dockerd.log ]'; then
  echo "ok:   /tmp is disk-backed, 1777, kept while running, emptied on restart"
else
  echo "FAIL: /tmp on-disk lifecycle" >&2
  docker logs "$tmp_cid" 2>&1 | tail -n 30 >&2
  fail=1
fi
docker rm -f -v "$tmp_cid" >/dev/null 2>&1 || true

echo "-- active runtime's on-start.sh at every container start (image/container-start.sh) --"
check "docker-init.sh calls container-start.sh" 'grep -q "^setsid -f /usr/local/share/aicoding/container-start.sh " /usr/local/share/docker-init.sh && [ -x /usr/local/share/aicoding/container-start.sh ]'
cs_fixture='set -e; d=$HOME/.local/share/aicoding; mkdir -p "$d/current" "$d/versions/aicoding/smoke"
  echo "echo \"\$(id -un) \$HOME \$USER \$DEVPOD_WORKSPACE_ID \$(readlink /proc/self/fd/0)\" >> \$HOME/started" > "$d/versions/aicoding/smoke/on-start.sh"
  ln -s ../versions/aicoding/smoke "$d/current/aicoding"'
cs_started() { # N: the hook has run exactly N times, each time as codespace
  for _ in $(seq 1 30); do
    [ "$(docker exec --user codespace "$cs_cid" bash -c 'wc -l < ~/started' 2>/dev/null)" = "$1" ] && break
    sleep 1
  done
  [ "$(docker exec --user codespace "$cs_cid" bash -c 'sort -u ~/started; wc -l < ~/started' 2>/dev/null)" \
    = "$(printf 'codespace /home/codespace codespace smoke-ws /dev/null\n%s' "$1")" ]
}
for cs_user in codespace root; do
  cs_cid="$(docker run -d --privileged --user "$cs_user" -e HOME=/home/codespace -e DEVPOD_WORKSPACE_ID=smoke-ws \
    -v /var/lib/docker -v /var/lib/containerd "$IMG" /usr/local/share/docker-init.sh sleep infinity)"
  for _ in $(seq 1 90); do [ "$(docker exec "$cs_cid" cat /proc/1/comm)" = sleep ] && break; sleep 1; done
  sleep 3
  if docker exec "$cs_cid" test ! -e /home/codespace/.cache/aicoding/container-start.log \
     && docker exec --user codespace "$cs_cid" bash -c "$cs_fixture" \
     && docker restart "$cs_cid" >/dev/null && cs_started 1 \
     && docker restart "$cs_cid" >/dev/null && cs_started 2; then
    echo "ok:   started as $cs_user: nothing without a runtime, one hook run per start with one"
  else
    echo "FAIL: container-start hook (started as $cs_user)" >&2
    docker logs "$cs_cid" 2>&1 | tail -n 30 >&2
    fail=1
  fi
  docker rm -f -v "$cs_cid" >/dev/null 2>&1 || true
done

size_bytes=$(docker image inspect "$IMG" --format '{{.Size}}')
echo "image size: $((size_bytes / 1024 / 1024)) MB"
if [ "$size_bytes" -gt $((4 * 1024 * 1024 * 1024)) ]; then
  echo "FAIL: image exceeds 4GB hard cap (spec target 2-3GB)" >&2; fail=1
fi

exit "$fail"
