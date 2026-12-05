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
  PIDS=()
  MINE=CLAUDE_CODE_SESSION_ID=session-a
}

teardown() {
  local p
  for p in "${PIDS[@]}"; do
    kill -KILL "$p" 2>/dev/null || continue
    # Reaped here, quietly, so the shell prints no job notice at exit.
    wait "$p" 2>/dev/null || true
  done
}

running() {
  local state
  state=$(ps -o stat= -p "$1" 2>/dev/null) && [[ "$state" != Z* ]]
}

# spawn [NAME=value ...]: a sleeper whose start environment holds exactly
# these session variables. Returns once the exec has happened, since until
# then /proc still shows the test shell's environment.
spawn() {
  env "$@" sleep 300 >/dev/null 2>&1 3>&- &
  LAST=$!
  PIDS+=("$LAST")
  local i
  for i in $(seq 50); do
    [[ "$(cat "/proc/$LAST/comm" 2>/dev/null)" == sleep ]] && return 0
    sleep 0.1
  done
  return 1
}

# listen [NAME=value ...]: a TCP listener on a free port, left in PORT.
listen() {
  local out="$BATS_TEST_TMPDIR/port.$RANDOM" i
  env "$@" python3 -c '
import socket, sys, time
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen()
open(sys.argv[1], "w").write(str(s.getsockname()[1]))
time.sleep(300)' "$out" >/dev/null 2>&1 3>&- &
  LAST=$!
  PIDS+=("$LAST")
  for i in $(seq 50); do
    if [[ -s "$out" ]]; then PORT=$(cat "$out"); return 0; fi
    sleep 0.1
  done
  return 1
}

@test "stops a process that carries this session's ID" {
  spawn "$MINE"
  run env "$MINE" "$STOP" "$LAST"
  [ "$status" -eq 0 ]
  [[ "$output" == "stopped $LAST (sleep)" ]]
  wait "$LAST" || [ "$?" -eq 143 ]
  if running "$LAST"; then false; fi
}

@test "stops a detached process that was reparented away from the session" {
  local pidfile="$BATS_TEST_TMPDIR/pid" i pid
  ( env "$MINE" setsid bash -c 'echo "$$" > "$0"; exec sleep 300' "$pidfile" >/dev/null 2>&1 3>&- & )
  for i in $(seq 50); do [[ -s "$pidfile" ]] && break; sleep 0.1; done
  pid=$(cat "$pidfile"); PIDS+=("$pid")
  for i in $(seq 50); do [[ "$(cat "/proc/$pid/comm" 2>/dev/null)" == sleep ]] && break; sleep 0.1; done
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

  local out="$BATS_TEST_TMPDIR/tid" i
  env "$MINE" python3 -c '
import sys, threading, time
t = threading.Thread(target=time.sleep, args=(300,), daemon=True)
t.start()
open(sys.argv[1], "w").write(str(t.native_id))
time.sleep(300)' "$out" >/dev/null 2>&1 3>&- &
  PIDS+=("$!")
  for i in $(seq 50); do [[ -s "$out" ]] && break; sleep 0.1; done
  run env "$MINE" "$STOP" "$(cat "$out")"
  [ "$status" -eq 1 ]
  [[ "$output" == *"thread ID"* ]]
  running "${PIDS[0]}"
}

@test "malformed targets are usage errors and signal nothing" {
  spawn "$MINE"
  local args
  for args in "" "0" "-1" "abc" "007" "$LAST $LAST" "$LAST --port 80" "--port 0" "--port 70000" "--port" "--wait x $LAST" "--frob $LAST"; do
    # shellcheck disable=SC2086
    run env "$MINE" "$STOP" $args
    [ "$status" -eq 2 ] || { echo "accepted: $args"; echo "$output"; return 1; }
  done
  running "$LAST"
}

@test "--port stops the listener this session started and names the port" {
  listen "$MINE"
  local server=$LAST
  run env "$MINE" "$STOP" --port "$PORT"
  [ "$status" -eq 0 ]
  [[ "$output" == "stopped $server (python3) on port $PORT" ]]
  if running "$server"; then false; fi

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
  local out="$BATS_TEST_TMPDIR/shared" i port child
  env CLAUDE_CODE_SESSION_ID=session-b python3 -c '
import os, socket, subprocess, sys, time
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen()
os.set_inheritable(s.fileno(), True)
child = subprocess.Popen(["sleep", "300"], close_fds=False,
                         env={"PATH": os.environ["PATH"], "CLAUDE_CODE_SESSION_ID": "session-a"})
open(sys.argv[1], "w").write("%d %d\n" % (s.getsockname()[1], child.pid))
time.sleep(300)' "$out" >/dev/null 2>&1 3>&- &
  PIDS+=("$!")
  for i in $(seq 50); do [[ -s "$out" ]] && break; sleep 0.1; done
  read -r port child < "$out"
  PIDS+=("$child")
  for i in $(seq 50); do [[ "$(cat "/proc/$child/comm" 2>/dev/null)" == sleep ]] && break; sleep 0.1; done

  run env "$MINE" "$STOP" --port "$port"
  [ "$status" -eq 1 ]
  [[ "$output" == *"this session did not start it"* ]]
  running "${PIDS[0]}"
  running "$child"
}

@test "a process that ignores SIGTERM is reported, and --kill ends it" {
  env "$MINE" bash -c 'trap "" TERM; exec sleep 300' >/dev/null 2>&1 3>&- &
  LAST=$!; PIDS+=("$LAST")
  local i
  for i in $(seq 50); do [[ "$(cat "/proc/$LAST/comm" 2>/dev/null)" == sleep ]] && break; sleep 0.1; done

  run env "$MINE" "$STOP" --wait 1 "$LAST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"still running after SIGTERM"* && "$output" == *"--kill"* ]]
  running "$LAST"

  run env "$MINE" "$STOP" --kill "$LAST"
  [ "$status" -eq 0 ]
  wait "$LAST" || [ "$?" -eq 137 ]
}

@test "the helper is deployed to every profile and is executable" {
  [ -x "$STOP" ]
  grep -qF '$HOME/.local/bin/aicoding-stop|raw|bin/aicoding-stop' "$BLUEPRINT_ROOT/lib/blueprint-deploy.sh"
  run "$STOP" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: aicoding-stop"* ]]
}
