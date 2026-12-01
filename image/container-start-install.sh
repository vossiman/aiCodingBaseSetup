#!/usr/bin/env bash
# Make docker-init.sh, the entrypoint every container start runs, call
# container-start.sh. The call goes last: past the /tmp wipe and past the
# cgroup setup, which a process starting meanwhile could make fail. It must
# never hold up or fail the start, hence setsid -f, no descriptors, "|| :".
set -euo pipefail

INIT="${CONTAINER_START_INIT:-/usr/local/share/docker-init.sh}"
[ -f "$INIT" ] || { echo "container-start: $INIT missing (run on the built image, after the docker-in-docker feature)" >&2; exit 1; }

python3 - "$INIT" <<'PY'
import sys

path = sys.argv[1]
call = "setsid -f /usr/local/share/aicoding/container-start.sh </dev/null >/dev/null 2>&1 || :\n"
src = open(path).read()
if call in src:
    sys.exit(0)
last = 'exec "$@"\n'
if not src.endswith(last) or src.count(last) != 1:
    sys.exit(f"container-start: {path} no longer ends in exec \"$@\"; upstream changed, re-check the patch")
open(path, "w").write(src[:-len(last)] + call + last)
PY

sh -n "$INIT"
echo "container-start: patched $INIT"
