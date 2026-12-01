#!/usr/bin/env bash
# Runs at every container start: docker-init.sh calls it detached, after its
# /tmp wipe (see container-start-install.sh). DevPod skips postStartCommand
# when it starts a stopped container, and a docker restart never runs it, so
# without this nothing would bring up the updater and T3 again. It runs only
# the runtime release the updater activated, checked like on-start.sh's legacy
# branch, and does nothing in a container that has none yet.
set -uo pipefail

for fd in /proc/$$/fd/*; do
  fd=${fd##*/}
  [ "$fd" -gt 2 ] 2>/dev/null && [ "$fd" != 255 ] && eval "exec $fd>&-" 2>/dev/null
done

if [ "$(id -u)" = 0 ]; then
  [ -z "${CONTAINER_START_AS_USER:-}" ] || exit 1
  exec env CONTAINER_START_AS_USER=1 HOME=/home/codespace runuser -u codespace -- "$0"
fi
unset CONTAINER_START_AS_USER

# The container's own environment has no login variables; t3's terminals and
# the agents in them expect the ones a lifecycle hook gets from su.
USER=$(id -un) && LOGNAME=$USER && SHELL=$(getent passwd "$USER" | cut -d: -f7)
export HOME="${HOME:-/home/codespace}" USER LOGNAME SHELL="${SHELL:-/bin/bash}"
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$HOME/.local/bin:$PATH" ;; esac
cd "$HOME" || exit 0

data="${AICODING_DATA_DIR:-$HOME/.local/share/aicoding}"
target=$(readlink -- "$data/current/aicoding" 2>/dev/null) || exit 0
version="${target#../versions/aicoding/}"
[ "$target" = "../versions/aicoding/$version" ] && [[ "$version" =~ ^[A-Za-z0-9._-]+$ ]] \
  && [ "$version" != . ] && [ "$version" != .. ] || exit 0
release="$data/versions/aicoding/$version"
[ -d "$release" ] && [ ! -L "$release" ] || exit 0
release=$(readlink -e -- "$release") && hook=$(readlink -e -- "$release/on-start.sh") || exit 0
[ "$hook" = "$release/on-start.sh" ] && [ -f "$hook" ] && [ -r "$hook" ] || exit 0

log="$HOME/.cache/aicoding/container-start.log"
{ mkdir -p "${log%/*}" && : >"$log"; } 2>/dev/null || log=/dev/null
exec >"$log" 2>&1
printf '%s container start: running %s\n' "$(date -u +%FT%TZ)" "$hook"
exec env -u _NVS_STRIPPED bash "$hook"
