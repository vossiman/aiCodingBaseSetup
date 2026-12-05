#!/usr/bin/env bats
# aicoding-stop: the one way an agent may end a process, limited to what its
# own session started. The deny hook keeps blocking kill, pkill and killall
# (process-kill-deny.bats); these tests cover the ownership check that makes
# the exception safe. They use real processes, because the check reads /proc.

setup() {
  : "${BLUEPRINT_ROOT:?unset, run via tests/bats/run.sh}"
  STOP="$BLUEPRINT_ROOT/bin/aicoding-stop"
  # The suite itself may run inside an agent session.
  unset CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID
  STRAYS=()
  MINE=CLAUDE_CODE_SESSION_ID=session-a
}

# Fixtures are cleaned up without trusting a bare number, which the system
# may have handed to an unrelated process by now.
teardown() {
  local p
  # Fixtures that are not children of this shell are ended by the helper
  # itself, through a process handle, under the session ID they carry.
  for p in "${STRAYS[@]}"; do
    env "${p#* }" "$STOP" --kill "${p%% *}" >/dev/null 2>&1 || true
  done
  # A job that bash still lists as running is alive or not yet collected.
  # Either way its PID is still its own.
  for p in $(jobs -pr); do
    kill -KILL "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
}

# stray PID [NAME=value]: the session ID defaults to session a.
stray() { STRAYS+=("$1 ${2:-$MINE}"); }

running() {
  local state
  state=$(ps -o stat= -p "$1" 2>/dev/null) && [[ "$state" != Z* ]]
}

# Until the exec has happened, /proc still shows the test shell's environment.
await_comm() {
  local i
  for i in $(seq 50); do
    [[ "$(cat "/proc/$1/comm" 2>/dev/null)" == "$2" ]] && return 0
    sleep 0.1
  done
  return 1
}

await_file() {
  local i
  for i in $(seq 50); do
    [[ -s "$1" ]] && return 0
    sleep 0.1
  done
  return 1
}

# spawn [NAME=value ...]: a sleeper whose start environment holds exactly
# these session variables, left in LAST.
spawn() {
  env "$@" sleep 300 >/dev/null 2>&1 3>&- &
  LAST=$!
  await_comm "$LAST" sleep
}

# python_fixture FILE [NAME=value ...] <<script: runs the script with FILE as
# its argument and returns once the script has written to FILE.
python_fixture() {
  local out=$1 script
  shift
  script=$(cat)
  env "$@" python3 - "$out" >/dev/null 2>&1 3>&- <<<"$script" &
  LAST=$!
  await_file "$out"
}

# listen [NAME=value ...]: a TCP listener on a free port, left in PORT.
listen() {
  local out="$BATS_TEST_TMPDIR/port.$RANDOM"
  python_fixture "$out" "$@" <<'EOF'
import socket, sys, time
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen()
open(sys.argv[1], "w").write("%d\n" % s.getsockname()[1])
time.sleep(300)
EOF
  PORT=$(cat "$out")
}

@test "stops a process that carries this session's ID" {
  spawn "$MINE"
  run env "$MINE" "$STOP" "$LAST"
  [ "$status" -eq 0 ]
  [[ "$output" == "stopped $LAST (sleep)" ]]
  wait "$LAST" || [ "$?" -eq 143 ]
}

@test "stops a detached process that was reparented away from the session" {
  local pidfile="$BATS_TEST_TMPDIR/pid" pid
  ( env "$MINE" setsid bash -c 'echo "$$" > "$0"; exec sleep 300' "$pidfile" >/dev/null 2>&1 3>&- & )
  await_file "$pidfile"
  pid=$(cat "$pidfile")
  await_comm "$pid" sleep
  stray "$pid"
  run env "$MINE" "$STOP" "$pid"
  [ "$status" -eq 0 ]
  if running "$pid"; then false; fi
}

@test "refuses another session's process and one with no session ID" {
  spawn CLAUDE_CODE_SESSION_ID=session-b
  run env "$MINE" "$STOP" "$LAST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"this session did not start it"* && "$output" == *"Ask the owner"* ]]
  running "$LAST"

  spawn
  run env "$MINE" "$STOP" --kill "$LAST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"this session did not start it"* ]]
  running "$LAST"
}

@test "refuses everything when the shell carries no session ID" {
  spawn
  run "$STOP" "$LAST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"carries no session ID"* ]]
  running "$LAST"
}

@test "Codex and Claude IDs are compared as a pair" {
  # A Codex session started from a Claude shell inherits the Claude ID.
  local codex=(CODEX_THREAD_ID=thread-t CLAUDE_CODE_SESSION_ID=session-a)

  spawn "$MINE"
  run env "${codex[@]}" "$STOP" "$LAST"
  [ "$status" -eq 1 ]
  running "$LAST"

  spawn "${codex[@]}"
  run env "$MINE" "$STOP" "$LAST"
  [ "$status" -eq 1 ]
  running "$LAST"

  run env CODEX_THREAD_ID=thread-u CLAUDE_CODE_SESSION_ID=session-a "$STOP" "$LAST"
  [ "$status" -eq 1 ]
  running "$LAST"

  run env "${codex[@]}" "$STOP" "$LAST"
  [ "$status" -eq 0 ]
}

@test "refuses its own ancestors even when they carry the session ID" {
  run env "$MINE" bash -c '"$0" "$$"; echo "rc=$?"; echo survived' "$STOP"
  [[ "$output" == *"one of its ancestors"* ]]
  [[ "$output" == *"rc=1"* && "$output" == *survived* ]]

  run env "$MINE" bash -c 'bash -c "\"$0\" $$; echo rc=\$?"; echo survived' "$STOP"
  [[ "$output" == *"one of its ancestors"* ]]
  [[ "$output" == *"rc=1"* && "$output" == *survived* ]]
}

@test "refuses PID 1 and a thread ID" {
  run env "$MINE" "$STOP" 1
  [ "$status" -eq 1 ]
  [[ "$output" == *"PID 1 is never yours"* ]]

  local out="$BATS_TEST_TMPDIR/tid"
  python_fixture "$out" "$MINE" <<'EOF'
import sys, threading, time
t = threading.Thread(target=time.sleep, args=(300,), daemon=True)
t.start()
open(sys.argv[1], "w").write("%d\n" % t.native_id)
time.sleep(300)
EOF
  run env "$MINE" "$STOP" "$(cat "$out")"
  [ "$status" -eq 1 ]
  [[ "$output" == *"thread ID"* ]]
  running "$LAST"
}

@test "refuses a process on another terminal, even with this session's ID" {
  # A session that started a tmux server hands its ID to every later pane,
  # also the ones the owner works in.
  local out="$BATS_TEST_TMPDIR/pty" pid
  python_fixture "$out" "$MINE" <<'EOF'
import os, pty, sys, time
pid, _ = pty.fork()
if pid == 0:
    os.execvp("sleep", ["sleep", "300"])
open(sys.argv[1], "w").write("%d\n" % pid)
time.sleep(300)
EOF
  pid=$(cat "$out")
  await_comm "$pid" sleep
  run env "$MINE" "$STOP" "$pid"
  [ "$status" -eq 1 ]
  [[ "$output" == *"another terminal"* ]]
  running "$pid"
  # Its parent holds the terminal, so stopping the parent would end it too.
  run env "$MINE" "$STOP" "$LAST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"it runs $pid (sleep), which this session may not stop"* ]]
  running "$pid"
}

@test "stops a process whose children are all this session's" {
  local out="$BATS_TEST_TMPDIR/child" child
  python_fixture "$out" "$MINE" <<'EOF'
import subprocess, sys, time
child = subprocess.Popen(["sleep", "300"])
open(sys.argv[1], "w").write("%d\n" % child.pid)
time.sleep(300)
EOF
  child=$(cat "$out")
  await_comm "$child" sleep
  stray "$child"
  run env "$MINE" "$STOP" "$LAST"
  [ "$status" -eq 0 ]
  wait "$LAST" || [ "$?" -eq 143 ]
}

@test "refuses a process that runs a child from another session" {
  local out="$BATS_TEST_TMPDIR/child" child
  python_fixture "$out" "$MINE" <<'EOF'
import os, subprocess, sys, time
child = subprocess.Popen(["sleep", "300"], env={"PATH": os.environ["PATH"], "CLAUDE_CODE_SESSION_ID": "session-b"})
open(sys.argv[1], "w").write("%d\n" % child.pid)
time.sleep(300)
EOF
  child=$(cat "$out")
  await_comm "$child" sleep
  stray "$child" CLAUDE_CODE_SESSION_ID=session-b
  run env "$MINE" "$STOP" "$LAST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"it runs $child (sleep), which this session may not stop"* ]]
  running "$LAST"
  running "$child"
}

@test "refuses a tmux server it started, with and without the managed config" {
  # The server has no terminal and carries the ID it was started with. Its
  # panes give it away: they sit on other terminals, and with the managed
  # config they carry no ID.
  command -v tmux >/dev/null || skip "tmux is not installed"
  local conf="$BATS_TEST_TMPDIR/scrub.conf" name file server alive
  grep '^set-environment -gu ' "$BLUEPRINT_ROOT/configs/tmux/tmux.conf" > "$conf"
  for name in plain scrub; do
    file=/dev/null
    [[ "$name" == plain ]] || file=$conf
    env -u TMUX TMUX_TMPDIR="$BATS_TEST_TMPDIR" "$MINE" tmux -L "$name" -f "$file" new-session -d 'sleep 60' 3>&-
    server=$(env -u TMUX TMUX_TMPDIR="$BATS_TEST_TMPDIR" tmux -L "$name" display-message -p '#{pid}')
    run env "$MINE" "$STOP" --kill "$server"
    alive=0
    env -u TMUX TMUX_TMPDIR="$BATS_TEST_TMPDIR" tmux -L "$name" has-session 2>/dev/null || alive=$?
    env -u TMUX TMUX_TMPDIR="$BATS_TEST_TMPDIR" tmux -L "$name" kill-server 2>/dev/null || true
    [ "$status" -eq 1 ] || { echo "$name: $output"; return 1; }
    [[ "$output" == *"which this session may not stop"* ]]
    [ "$alive" -eq 0 ]
  done
}

@test "malformed targets are usage errors and signal nothing" {
  spawn "$MINE"
  local args
  for args in "" "0" "-1" "abc" "007" "$LAST $LAST" "$LAST --port 80" "--port 0" "--port 70000" "--port" \
              "--port 80 --port 81" "--kill --kill $LAST" "--wait x $LAST" "--wait 1 --wait 2 $LAST" "--frob $LAST"; do
    # shellcheck disable=SC2086
    run env "$MINE" "$STOP" $args
    [ "$status" -eq 2 ] || { echo "accepted: $args"; echo "$output"; return 1; }
  done
  # An empty port is not the same as no port.
  run env "$MINE" "$STOP" "$LAST" --port ""
  [ "$status" -eq 2 ]
  run env "$MINE" "$STOP" ""
  [ "$status" -eq 2 ]
  running "$LAST"
}

@test "a padded --wait is read as a decimal number" {
  spawn "$MINE"
  run env "$MINE" "$STOP" --wait 08 "$LAST"
  [ "$status" -eq 0 ]
}

@test "--port stops the listener this session started and names the port" {
  listen "$MINE"
  local server=$LAST
  run env "$MINE" "$STOP" --port "$PORT"
  [ "$status" -eq 0 ]
  [[ "$output" == "stopped $server (python3) on port $PORT" ]]
  wait "$server" || [ "$?" -eq 143 ]

  run env "$MINE" "$STOP" --port "$PORT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"nothing listens on TCP port $PORT"* ]]
}

@test "--port refuses a listener from another session" {
  listen CLAUDE_CODE_SESSION_ID=session-b
  run env "$MINE" "$STOP" --port "$PORT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"this session did not start it"* ]]
  running "$LAST"
}

@test "--port signals nothing when one holder of the socket is not this session's" {
  # The listener belongs to session b; its child inherits the socket and
  # carries session a. Stopping the child alone would be half a job.
  local out="$BATS_TEST_TMPDIR/shared" port child
  python_fixture "$out" CLAUDE_CODE_SESSION_ID=session-b <<'EOF'
import os, socket, subprocess, sys, time
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen()
os.set_inheritable(s.fileno(), True)
child = subprocess.Popen(["sleep", "300"], close_fds=False,
                         env={"PATH": os.environ["PATH"], "CLAUDE_CODE_SESSION_ID": "session-a"})
open(sys.argv[1], "w").write("%d %d\n" % (s.getsockname()[1], child.pid))
time.sleep(300)
EOF
  read -r port child < "$out"
  await_comm "$child" sleep
  stray "$child"

  run env "$MINE" "$STOP" --port "$port"
  [ "$status" -eq 1 ]
  [[ "$output" == *"this session did not start it"* ]]
  running "$LAST"
  running "$child"
}

@test "--port sees a holder whose main thread has exited" {
  # Such a process shows no descriptors under its PID. Missing it would leave
  # only the child from session a in view, and the port would look stoppable.
  local out="$BATS_TEST_TMPDIR/shared" port child i
  python_fixture "$out" CLAUDE_CODE_SESSION_ID=session-b <<'EOF'
import ctypes, os, socket, subprocess, sys, threading, time
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen()
os.set_inheritable(s.fileno(), True)
child = subprocess.Popen(["sleep", "300"], close_fds=False,
                         env={"PATH": os.environ["PATH"], "CLAUDE_CODE_SESSION_ID": "session-a"})
def worker():
    while True:
        time.sleep(1)
threading.Thread(target=worker).start()
open(sys.argv[1], "w").write("%d %d\n" % (s.getsockname()[1], child.pid))
ctypes.CDLL(None).pthread_exit(None)
EOF
  read -r port child < "$out"
  await_comm "$child" sleep
  stray "$child"
  for i in $(seq 50); do
    [[ "$(ps -o stat= -p "$LAST")" == Z* ]] && break
    sleep 0.1
  done
  [[ "$(ps -o stat= -p "$LAST")" == Z* ]]
  [ "$(ls "/proc/$LAST/task" | wc -l)" -ge 2 ]

  run env "$MINE" "$STOP" --port "$port"
  [ "$status" -eq 1 ]
  [[ "$output" == *"this session did not start it"* ]]
  running "$child"
  [ "$(ls "/proc/$LAST/task" | wc -l)" -ge 2 ]
}

@test "a process that ignores SIGTERM is reported, and --kill ends it" {
  env "$MINE" bash -c 'trap "" TERM; exec sleep 300' >/dev/null 2>&1 3>&- &
  LAST=$!
  await_comm "$LAST" sleep

  run env "$MINE" "$STOP" --wait 1 "$LAST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"still running after SIGTERM"* && "$output" == *"--kill"* ]]
  running "$LAST"

  run env "$MINE" "$STOP" --kill "$LAST"
  [ "$status" -eq 0 ]
  wait "$LAST" || [ "$?" -eq 137 ]
}

@test "a process whose main thread has exited still counts as running" {
  # On SIGTERM the main thread leaves and a worker carries on. The process
  # then shows as a zombie by its PID, although it is alive.
  local out="$BATS_TEST_TMPDIR/ready"
  python_fixture "$out" "$MINE" <<'EOF'
import ctypes, signal, sys, threading, time
def worker():
    while True:
        time.sleep(1)
threading.Thread(target=worker).start()
def leave(signum, frame):
    ctypes.CDLL(None).pthread_exit(None)
signal.signal(signal.SIGTERM, leave)
open(sys.argv[1], "w").write("ready\n")
while True:
    time.sleep(0.05)
EOF
  run env "$MINE" "$STOP" --wait 1 "$LAST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"still running after SIGTERM"* ]]
  [[ "$(ps -o stat= -p "$LAST")" == Z* ]]
  [ "$(ls "/proc/$LAST/task" | wc -l)" -ge 2 ]

  run env "$MINE" "$STOP" --kill "$LAST"
  [ "$status" -eq 0 ]
  wait "$LAST" || [ "$?" -eq 137 ]
}

@test "the managed tmux config keeps session IDs out of new panes" {
  command -v tmux >/dev/null || skip "tmux is not installed"
  local conf="$BATS_TEST_TMPDIR/scrub.conf" seen="$BATS_TEST_TMPDIR/seen"
  grep '^set-environment -gu ' "$BLUEPRINT_ROOT/configs/tmux/tmux.conf" > "$conf"
  [ "$(wc -l < "$conf")" -eq 2 ]
  # The pane command ends at once, and the server goes with its last session.
  pane_sees() {
    rm -f "$seen"
    env -u TMUX TMUX_TMPDIR="$BATS_TEST_TMPDIR" CLAUDE_CODE_SESSION_ID=session-a CODEX_THREAD_ID=thread-t \
      tmux -L "aicoding-stop-$1" -f "$2" new-session -d \
      "sh -c 'echo \"claude=\${CLAUDE_CODE_SESSION_ID:-none} codex=\${CODEX_THREAD_ID:-none}\" > \"$seen\"'" 3>&-
    await_file "$seen"
    cat "$seen"
  }
  # Without the lines a pane does inherit them, which is what they are for.
  [ "$(pane_sees plain /dev/null)" = "claude=session-a codex=thread-t" ]
  [ "$(pane_sees scrub "$conf")" = "claude=none codex=none" ]
}

@test "the helper is deployed to every profile and is executable" {
  [ -x "$STOP" ]
  grep -qF '$HOME/.local/bin/aicoding-stop|raw|bin/aicoding-stop' "$BLUEPRINT_ROOT/lib/blueprint-deploy.sh"
  run "$STOP" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: aicoding-stop"* ]]
}
