#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
load t3-helpers

setup() { t3_test_setup; t3_make_db; }
teardown() { t3_test_teardown; }

db() { bash -c '. "$BLUEPRINT_ROOT/lib/t3.sh"; t3_env 2>/dev/null; t3_idle_db "$1"; r=$?; [ "$r" -eq 1 ] && echo "$T3_BUSY"; exit "$r"' _ "$1"; }
procs() { bash -c '. "$BLUEPRINT_ROOT/lib/t3.sh"; t3_env 2>/dev/null; t3_idle_procs; r=$?; [ "$r" -eq 1 ] && echo "$T3_BUSY"; exit "$r"'; }
full() { bash -c '. "$BLUEPRINT_ROOT/lib/t3.sh"; t3_env 2>/dev/null; t3_idle_full; r=$?; [ "$r" -eq 1 ] && echo "$T3_BUSY"; exit "$r"'; }
old() { t3_iso '-2 hours'; }

@test "db: an empty database is idle" {
  run db 12
  [ "$status" -eq 0 ]
}

@test "db: each busy session status and an active turn block" {
  for st in starting running; do
    t3_sql "DELETE FROM projection_thread_sessions; INSERT INTO projection_thread_sessions VALUES('t','$st',NULL,NULL,NULL,NULL,NULL,'$(old)');"
    run db 1
    [ "$status" -eq 1 ]
  done
  t3_sql "DELETE FROM projection_thread_sessions; INSERT INTO projection_thread_sessions VALUES('t','ready',NULL,NULL,NULL,'turn-1',NULL,'$(old)');"
  run db 1
  [ "$status" -eq 1 ]
  [[ "$output" == *active_turn* ]]
}

@test "db: an unknown session status blocks, the five settled ones do not" {
  for st in idle ready interrupted stopped error; do
    t3_sql "DELETE FROM projection_thread_sessions; INSERT INTO projection_thread_sessions VALUES('t','$st',NULL,NULL,NULL,NULL,NULL,'$(old)');"
    run db 1
    [ "$status" -eq 0 ]
  done
  t3_sql "DELETE FROM projection_thread_sessions; INSERT INTO projection_thread_sessions VALUES('t','paused',NULL,NULL,NULL,NULL,NULL,'$(old)');"
  run db 1
  [ "$status" -eq 1 ]
  [[ "$output" == *session_unknown* ]]
}

@test "db: pending, running and unknown turn states block" {
  for st in pending running mystery; do
    t3_sql "DELETE FROM projection_turns; INSERT INTO projection_turns(thread_id,turn_id,state,requested_at,checkpoint_files_json) VALUES('t','x','$st','$(old)','[]');"
    run db 1
    [ "$status" -eq 1 ]
  done
  t3_sql "DELETE FROM projection_turns; INSERT INTO projection_turns(thread_id,turn_id,state,requested_at,checkpoint_files_json) VALUES('t','x','completed','$(old)','[]');"
  run db 1
  [ "$status" -eq 0 ]
}

@test "db: a pending approval blocks, a resolved one does not, an unknown status blocks" {
  t3_sql "INSERT INTO projection_pending_approvals VALUES('r1','t',NULL,'resolved','accept','$(old)','$(old)');"
  run db 1
  [ "$status" -eq 0 ]
  t3_sql "INSERT INTO projection_pending_approvals VALUES('r2','t',NULL,'pending',NULL,'$(old)',NULL);"
  run db 1
  [ "$status" -eq 1 ]
  [[ "$output" == *approval_pending* ]]
  t3_sql "DELETE FROM projection_pending_approvals; INSERT INTO projection_pending_approvals VALUES('r3','t',NULL,'weird',NULL,'$(old)',NULL);"
  run db 1
  [ "$status" -eq 1 ]
}

@test "db: activity 59 minutes ago in each listed column blocks; 61 minutes does not" {
  recent=$(t3_iso '-59 minutes'); quiet=$(t3_iso '-61 minutes')
  for ts in "$recent" "$quiet"; do
    t3_sql "DELETE FROM projection_thread_messages; INSERT INTO projection_thread_messages VALUES('m','t',NULL,'user','hi',0,'$ts','$ts');"
    run db 12
    if [ "$ts" = "$recent" ]; then [ "$status" -eq 1 ]; [[ "$output" == *recent_activity* ]]; else [ "$status" -eq 0 ]; fi
  done
  t3_sql "DELETE FROM projection_thread_messages;"
  t3_sql "INSERT INTO projection_thread_activities VALUES('a','t',NULL,'info','tool','s','{}','$recent');"
  run db 12; [ "$status" -eq 1 ]
  t3_sql "DELETE FROM projection_thread_activities; INSERT INTO projection_turns(thread_id,turn_id,state,requested_at,started_at,completed_at,checkpoint_files_json) VALUES('t','x','completed','$quiet','$quiet','$recent','[]');"
  run db 12; [ "$status" -eq 1 ]
  t3_sql "DELETE FROM projection_turns; INSERT INTO projection_pending_approvals VALUES('r','t',NULL,'resolved','accept','$quiet','$recent');"
  run db 12; [ "$status" -eq 1 ]
  t3_sql "DELETE FROM projection_pending_approvals; INSERT INTO projection_thread_sessions VALUES('t','ready',NULL,NULL,NULL,NULL,NULL,'$recent');"
  run db 12; [ "$status" -eq 1 ]
}

@test "db: one bad or future timestamp among many valid ones blocks" {
  for i in $(seq 1 50); do t3_sql "INSERT INTO projection_thread_messages VALUES('m$i','t',NULL,'user','x',0,'$(old)','$(old)');"; done
  t3_sql "INSERT INTO projection_thread_messages VALUES('bad','t',NULL,'user','x',0,'not-a-date','$(old)');"
  run db 12
  [ "$status" -eq 1 ]
  [[ "$output" == *bad_timestamp* ]]
  t3_sql "DELETE FROM projection_thread_messages WHERE message_id='bad'; INSERT INTO projection_thread_messages VALUES('fut','t',NULL,'user','x',0,'$(t3_iso '+10 minutes')','$(old)');"
  run db 12
  [ "$status" -eq 1 ]
  [[ "$output" == *future_timestamp* ]]
}

@test "db: a missing table, a missing column and an unreadable database block" {
  t3_sql "DROP TABLE projection_turns;"
  run db 1
  [ "$status" -eq 1 ]
  [[ "$output" == *db_error* ]]
  rm -f "$(t3_db)"; t3_make_db
  t3_sql "ALTER TABLE projection_thread_sessions RENAME COLUMN active_turn_id TO renamed;"
  run db 1
  [ "$status" -eq 1 ]
  rm -f "$(t3_db)"
  run db 1
  [ "$status" -eq 1 ]
}

@test "procs: server, cloudflared and an idle provider are allowed" {
  t3_bin_as claude sleep
  t3_fake_setup
  T3_TEST_CHILDREN=claude "$B/t3-start"
  run procs
  [ "$status" -eq 0 ]
}

@test "procs: a provider chain (launcher with native child) is allowed; a tool under it is not" {
  t3_bin_as claude bash; t3_bin_as codex sleep; t3_bin_as make sleep
  t3_fake_setup
  T3_TEST_CHILDREN="claude=$TMP/bin/codex 3600" "$B/t3-start"
  run procs
  [ "$status" -eq 0 ]
  "$B/t3-stop"
  T3_TEST_CHILDREN="claude=$TMP/bin/make 3600" "$B/t3-start"
  run procs
  [ "$status" -eq 1 ]
  [[ "$output" == *process_make* ]]
}

@test "procs: what the server starts for itself is idle under it or its worker; under a provider, or as a push, it is work" {
  # A native binary, as upstream ships it: a script's argv[0] is its interpreter.
  t3_bin_as t3-resource-monitor python3; t3_bin_as git bash; t3_bin_as claude bash
  t3_bin_as chrome-headless-shell sleep; t3_bin_as codex sleep; t3_bin_as make sleep
  t3_fake_setup
  mon="$TMP/bin/t3-resource-monitor -c 'import time; time.sleep(3600)'"
  # The shape of the server's status fetch, with a helper below it.
  own="t3-resource-monitor=import time; time.sleep(3600)|git=$TMP/bin/make 3600; :@@--git-dir@@/x@@fetch|chrome-headless-shell|codex"
  T3_TEST_CHILDREN=$own "$B/t3-start"
  run procs
  [ "$status" -eq 0 ]
  "$B/t3-stop"
  T3_TEST_WORKER=1 T3_TEST_CHILDREN=$own "$B/t3-start"
  run procs
  [ "$status" -eq 0 ]
  "$B/t3-stop"
  T3_TEST_WORKER=1 T3_TEST_CHILDREN="claude=$mon & $TMP/bin/git -c '$TMP/bin/make 3600; :' fetch & $TMP/bin/chrome-headless-shell 3600 & wait|git=$TMP/bin/make 3600; :@@push" "$B/t3-start"
  run bash -c '. "$BLUEPRINT_ROOT/lib/t3.sh"; t3_env 2>/dev/null; t3_workloads; printf "%s\n" "${T3_BUSY_LIST[@]}"'
  [[ "$output" == *process_t3-resource-mon* ]]
  [[ "$output" == *process_chrome-headless* ]]
  [ "$(grep -c process_git <<< "$output")" -eq 2 ]
}

@test "procs: a non-allowed process in scope blocks" {
  t3_bin_as make sleep
  t3_fake_setup
  T3_TEST_CHILDREN=make "$B/t3-start"
  run procs
  [ "$status" -eq 1 ]
  [[ "$output" == *process_make* ]]
}

@test "procs: a reparented process carrying the owner token blocks" {
  t3_fake_setup
  "$B/t3-start"
  tok=$(t3_owner token)
  t3_bin_as stray sleep
  env T3_AICODING_OWNER="$tok" setsid "$TMP/bin/stray" 60 &
  stray=$!
  sleep 0.3
  run procs
  kill "$stray" 2>/dev/null
  [ "$status" -eq 1 ]
  [[ "$output" == *"busy:process_stray"* ]]
}

@test "procs: a terminal shell is allowed only when its tty is an hour quiet" {
  t3_bin_as bash bash
  t3_fake_setup
  T3_TEST_PTY_SHELL=1 "$B/t3-start"
  sleep 1
  srv=$(jq -r .pid "$T3_ENVS_ROOT/demo/userdata/server-runtime.json")
  sh=$(pgrep -P "$srv" -x bash | head -1)
  [ -n "$sh" ]
  tty=$(readlink "/proc/$sh/fd/0")
  touch -d '-2 hours' "$tty" 2>/dev/null || skip "cannot set times on $tty here"
  run procs
  [ "$status" -eq 0 ]
  touch -d '-59 minutes' "$tty"
  run procs
  [ "$status" -eq 1 ]
}

@test "window: CPU use in scope blocks; a quiet scope and the server's own CPU pass the whole sequence" {
  t3_bin_as claude bash
  t3_fake_setup
  "$B/t3-start"
  run full
  [ "$status" -eq 0 ]
  "$B/t3-stop"
  T3_TEST_CHILDREN='claude=while :; do :; done' "$B/t3-start"
  run full
  [ "$status" -eq 1 ]
  [[ "$output" == *cpu* ]]
  "$B/t3-stop"
  T3_TEST_WORKER=spin "$B/t3-start"
  run full
  [ "$status" -eq 0 ]
}

@test "window: a process that lives across a sample inside the window blocks" {
  t3_bin_as make sleep
  t3_fake_setup
  "$B/t3-start"
  # "start" runs the helper and returns once it is observably running; the first
  # "scan" call records the scan result and stops the helper, so it exists only
  # across that one scan and the final checks of t3_idle_full cannot see it.
  tok=$(t3_owner token)
  cat > "$TMP/hook.sh" <<HOOK
#!/bin/bash
if [ "\$1" = start ]; then
  env T3_AICODING_OWNER="$tok" "$TMP/bin/make" 120 >/dev/null 2>&1 3>&- &
  pid=\$!
  echo \$pid > "$TMP/make.pid"
  for _ in \$(seq 600); do
    [ "\$(cat /proc/\$pid/comm 2>/dev/null)" = make ] && exit 0
    sleep 0.2
  done
  exit 1
fi
if [ ! -e "$TMP/scan1" ]; then
  echo "\$2" > "$TMP/scan1"
  pid=\$(cat "$TMP/make.pid")
  kill "\$pid" 2>/dev/null
  for _ in \$(seq 600); do
    [ -d /proc/\$pid ] && [ "\$(cut -d' ' -f3 /proc/\$pid/stat 2>/dev/null)" != Z ] || exit 0
    sleep 0.1
  done
fi
HOOK
  chmod +x "$TMP/hook.sh"
  export T3_IDLE_WINDOW_HOOK="$TMP/hook.sh"
  run full
  unset T3_IDLE_WINDOW_HOOK
  [ "$(cat "$TMP/scan1")" = 1 ]
  [ "$status" -eq 1 ]
  [[ "$output" == *process_make* ]]
}

@test "window: a process that exits inside the window keeps the CPU it used" {
  t3_bin_as claude bash
  t3_fake_setup
  T3_TEST_REAP=1 T3_TEST_CHILDREN='claude=while :; do :; done' "$B/t3-start"
  srv=$(jq -r .pid "$T3_ENVS_ROOT/demo/userdata/server-runtime.json")
  spin=$(pgrep -P "$srv" -x claude | head -1)
  [ -n "$spin" ]
  # Stops the spinner after the first periodic scan and returns once the fake
  # server has reaped it, so the last scan cannot see it.
  cat > "$TMP/hook.sh" <<HOOK
#!/bin/bash
[ "\$1" = scan ] || exit 0
kill -KILL $spin 2>/dev/null
for _ in \$(seq 600); do [ -d /proc/$spin ] || exit 0; sleep 0.1; done
HOOK
  chmod +x "$TMP/hook.sh"
  export T3_IDLE_WINDOW_HOOK="$TMP/hook.sh" T3_IDLE_CPU_TICKS=20
  run full
  unset T3_IDLE_WINDOW_HOOK T3_IDLE_CPU_TICKS
  [ ! -d "/proc/$spin" ]
  [ "$status" -eq 1 ]
  [[ "$output" == *cpu* ]]
}

@test "workloads: lists every finding, not just the first" {
  t3_bin_as make sleep; t3_bin_as gcc sleep
  t3_fake_setup
  T3_TEST_CHILDREN="make|gcc" "$B/t3-start"
  t3_sql "INSERT INTO projection_thread_sessions VALUES('t','running',NULL,NULL,NULL,'x',NULL,'$(old)');"
  run bash -c '. "$BLUEPRINT_ROOT/lib/t3.sh"; t3_env 2>/dev/null; t3_workloads; printf "%s\n" "${T3_BUSY_LIST[@]}"'
  [[ "$output" == *process_make* ]]
  [[ "$output" == *process_gcc* ]]
  [[ "$output" == *session* ]]
}

v2() { mkdir -p "$T3_ENVS_ROOT/demo/aicoding"; echo '{"mode":"latest","version":"0.1.0"}' > "$T3_ENVS_ROOT/demo/aicoding/version.json"; t3_make_db2; }

@test "db: from 0.1.0 the check reads statev2.sqlite's v2 tables, not the frozen legacy ones" {
  v2
  t3_sql "INSERT INTO projection_turns(thread_id,turn_id,state,requested_at,checkpoint_files_json) VALUES('t','x','running','$(old)','[]');"
  t3_sql2 "INSERT INTO projection_turns(thread_id,turn_id,state,requested_at,checkpoint_files_json) VALUES('t','x','running','$(old)','[]');"
  run db 12
  [ "$status" -eq 0 ]
  t3_sql2 "INSERT INTO orchestration_v2_projection_runs VALUES('r','t',1,'codex',NULL,'running','$(old)',NULL,'{}',NULL);"
  run db 12
  [ "$status" -eq 1 ]
  [[ "$output" == *v2_runs_running* ]]
}

@test "db v2: every busy and unknown status blocks, every settled one does not" {
  v2
  ins() {
    case $1 in
      runs) echo "INSERT INTO orchestration_v2_projection_runs VALUES('r','t',1,'p',NULL,'$2','$(old)',NULL,'{}',NULL);" ;;
      runtime_requests) echo "INSERT INTO orchestration_v2_projection_runtime_requests VALUES('q','t','n',NULL,'approval','$2','$(old)',NULL,'{}');" ;;
      subagents) echo "INSERT INTO orchestration_v2_projection_subagents VALUES('s','t',NULL,'n','p',NULL,NULL,'o','$2',NULL,NULL,'$(old)','{}',NULL,NULL);" ;;
      provider_turns) echo "INSERT INTO orchestration_v2_projection_provider_turns VALUES('pt','t','x','n',NULL,1,'$2','$(old)',NULL,'{}');" ;;
      nodes) echo "INSERT INTO orchestration_v2_projection_nodes VALUES('n','t',NULL,NULL,'n','k','$2',NULL,NULL,NULL,NULL,'$(old)',NULL,'{}');" ;;
      provider_sessions) echo "INSERT INTO orchestration_v2_projection_provider_sessions VALUES('ps','t','p','$2',NULL,'$(old)','{}',NULL,NULL);" ;;
    esac
  }
  check() {
    local t=$1 want=$2; shift 2
    for st; do
      t3_sql2 "DELETE FROM orchestration_v2_projection_$t; $(ins "$t" "$st")"
      run db 1
      [ "$status" -eq "$want" ] || { echo "$t $st -> $status $output"; return 1; }
    done
    t3_sql2 "DELETE FROM orchestration_v2_projection_$t;"
  }
  check runs 1 preparing queued starting running waiting mystery
  check runs 0 completed interrupted failed cancelled rolled_back
  check runtime_requests 1 pending waiting
  check runtime_requests 0 resolved expired cancelled
  check subagents 1 pending running waiting starting
  check subagents 0 idle completed failed cancelled interrupted
  check provider_turns 1 pending running mystery
  check provider_turns 0 completed interrupted failed cancelled
  check nodes 1 pending running waiting mystery
  check nodes 0 idle completed interrupted failed cancelled rolled_back
  check provider_sessions 1 starting running waiting mystery
  check provider_sessions 0 ready stopped error
}

@test "db v2: activity 59 minutes ago blocks; 61 minutes does not" {
  v2
  recent=$(t3_iso '-59 minutes')
  t3_sql2 "INSERT INTO orchestration_v2_projection_messages VALUES('m','t',NULL,NULL,'user',0,'$(old)','$recent','{}');"
  run db 12
  [ "$status" -eq 1 ]
  [[ "$output" == *recent_activity* ]]
  t3_sql2 "UPDATE orchestration_v2_projection_messages SET updated_at='$(t3_iso '-61 minutes')';"
  run db 12
  [ "$status" -eq 0 ]
  t3_sql2 "INSERT INTO orchestration_v2_events(event_id,command_id,thread_id,run_id,node_id,provider,raw_event_id,event_type,occurred_at,payload_json) VALUES('e',NULL,'t',NULL,NULL,NULL,NULL,'x','$recent','{}');"
  run db 12
  [ "$status" -eq 1 ]
}
