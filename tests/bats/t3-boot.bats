#!/usr/bin/env bats
# T3 comes up without a person: boot starts, and the updater's start after a
# runtime was enrolled late.
bats_require_minimum_version 1.5.0
load t3-helpers

setup() {
  t3_test_setup
  export AICODING_DATA_DIR="$HOME/.local/share/aicoding" AICODING_STATE_DIR="$HOME/.local/state/aicoding"
  export T3_BOOT_ATTEMPTS=1 T3_BOOT_ATTEMPT_WAIT=1
  LOG="$HOME/.cache/aicoding/t3-boot.log"
}
teardown() { t3_test_teardown; }

S() { printf '%s\n' "$T3_ENVS_ROOT/demo/aicoding"; }
t3_is_running() { bash -c '. "$BLUEPRINT_ROOT/lib/t3.sh"; t3_env 2>/dev/null; t3_running'; }
serves() { grep -c ' serve ' "$T3_STUB_LOG"; }
settle() { t3_wait_for 40 '! pgrep -f "$TMP/.*/t3-start --boot" >/dev/null'; }

# What the updater does: activate a release, then run its sync from there.
enroll() {
  RELEASE="$AICODING_DATA_DIR/versions/aicoding/rel1"
  mkdir -p "$RELEASE" "$AICODING_DATA_DIR/current"
  cp -r "$BLUEPRINT_ROOT/bin" "$BLUEPRINT_ROOT/lib" "$BLUEPRINT_ROOT/on-start.sh" "$RELEASE/"
  ln -sfn ../versions/aicoding/rel1 "$AICODING_DATA_DIR/current/aicoding"
}

# The real aicoding_sync with every step but the t3 start stubbed out.
sync_boot() {
  AICODINGSETUP_SKIP_NETWORK='' AICODING_AUTO_UPDATE_RUN=1 AICODING_BLUEPRINT_CLONE="${1:-$RELEASE}" \
    AICODING_SYNC_REEXECED=1 AICODING_SYNC_LOCK_FD=77 bash -c '
    . "$AICODING_BLUEPRINT_CLONE/lib/sync.sh"
    for f in _sync_source_update_libraries _sync_refresh_and_reexec _sync_plumbing \
        _sync_reconcile _sync_provision; do eval "$f() { :; }"; done
    _sync_system_provision_allowed() { return 1; }
    aicoding_sync --boot'
}

@test "late enrollment: the legacy hook finds no runtime, the first updater pass starts t3" {
  t3_fake_setup; : > "$(S)/enabled"
  cd "$TMP"
  AICODINGSETUP_SKIP_NETWORK='' run bash -s < "$BLUEPRINT_ROOT/on-start.sh"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$LOG")" -eq 1 ]
  grep -qE '^[0-9-]+T[0-9:]+Z WARN: legacy curl start hook and no verified runtime enrolled' "$LOG"
  if t3_is_running; then false; fi
  enroll
  run sync_boot
  [ "$status" -eq 0 ]
  t3_wait_for 30 'grep -q "started t3 0.0.42" "$LOG"'
  t3_is_running
  [ "$(serves)" -eq 1 ]
  # the next pass finds it running
  sup=$(t3_owner pid)
  sync_boot
  settle
  [ "$(t3_owner pid)" = "$sup" ]
  [ "$(serves)" -eq 1 ]
}

@test "late enrollment: the start inherits no lock, no updater variable and no working directory" {
  t3_fake_setup; : > "$(S)/enabled"
  enroll
  cat > "$RELEASE/bin/t3-start" <<'STUB'
#!/usr/bin/env bash
compgen -e > "$HOME/start-vars"
pwd -P > "$HOME/start-cwd"
printf '%s\n' "$*" > "$HOME/start-args"
for fd in /proc/$$/fd/*; do readlink "$fd"; done > "$HOME/start-fds"
ps -o sid= -p $$ | tr -d ' ' > "$HOME/start-sid"
: > "$HOME/start-done"
STUB
  ( exec 77>"$TMP/sync.lock"; flock -n 77 || exit 9; cd "$TMP/work" && sync_boot ) >/dev/null
  t3_wait_for 10 '[ -e "$HOME/start-done" ]'
  [ "$(cat "$HOME/start-args")" = --boot ]
  if grep -qF sync.lock "$HOME/start-fds"; then false; fi
  if grep -E '^(AICODING_(AUTO_UPDATE_RUN|SYNC|BLUEPRINT)|AICODINGSETUP_)' "$HOME/start-vars"; then false; fi
  grep -qx DEVPOD_WORKSPACE_ID "$HOME/start-vars"
  [ "$(cat "$HOME/start-cwd")" = "$(readlink -f "$HOME")" ]
  [ "$(cat "$HOME/start-sid")" != "$(ps -o sid= -p $$ | tr -d ' ')" ]
}

@test "late enrollment: only the active release is run, and only where network work is allowed" {
  t3_fake_setup; : > "$(S)/enabled"
  enroll
  cp -r "$RELEASE" "$TMP/checkout"
  sync_boot "$TMP/checkout"
  AICODINGSETUP_SKIP_NETWORK=1 AICODING_BLUEPRINT_CLONE="$RELEASE" \
    bash -c '. "$AICODING_BLUEPRINT_CLONE/lib/sync.sh"; _sync_t3_boot'
  rm "$AICODING_DATA_DIR/current/aicoding"
  sync_boot
  sleep 1
  [ ! -e "$LOG" ]
  if t3_is_running; then false; fi
}

@test "an unusable log never skips the start, from the updater or from on-start" {
  t3_fake_setup; : > "$(S)/enabled"
  enroll
  printf '#!/bin/sh\necho "$@" >> "$HOME/started"\n' > "$RELEASE/bin/t3-start"
  mkdir -p "$TMP/onlyt3" && cp "$RELEASE/bin/t3-start" "$TMP/onlyt3/"
  local n=0 bad
  for bad in directory parent; do
    rm -rf "$HOME/.cache"
    if [ "$bad" = directory ]; then mkdir -p "$LOG"; else : > "$HOME/.cache"; fi
    sync_boot
    n=$((n + 1)); t3_wait_for 10 "[ \"\$(wc -l < '$HOME/started')\" = $n ]"
    (cd "$TMP/work" && AICODINGSETUP_SKIP_NETWORK='' _NVS_STRIPPED=1 PATH="$TMP/onlyt3:/usr/bin:/bin" bash "$RELEASE/on-start.sh")
    n=$((n + 1)); t3_wait_for 10 "[ \"\$(wc -l < '$HOME/started')\" = $n ]"
  done
}

@test "boot: --dir is refused, not dropped" {
  t3_fake_setup; : > "$(S)/enabled"
  run "$B/t3-start" --boot --dir "$TMP/work"
  [ "$status" -eq 1 ]
  [[ "$output" == *"--boot takes no --dir"* ]]
  [ ! -e "$(S)/serve-dir" ]
  if t3_is_running; then false; fi
}

@test "a t3 stopped with t3-stop stays stopped across updater passes and boots" {
  t3_fake_setup
  "$B/t3-start"; "$B/t3-stop"
  enroll
  sync_boot
  "$RELEASE/bin/t3-start" --boot
  [ ! -e "$LOG" ]
  if t3_is_running; then false; fi
  [ "$(serves)" -eq 1 ]
}

@test "boot: a t3-stop that held the lock while boot waited wins" {
  t3_fake_setup; : > "$(S)/enabled"
  T3_HOLD="$TMP/held" bash -c '. "$BLUEPRINT_ROOT/lib/t3.sh"; t3_entry 2>/dev/null; : > "$T3_HOLD"; sleep 2; rm -f "$T3_STATE/enabled"' &
  t3_wait_for 10 '[ -e "$TMP/held" ]'
  T3_BOOT_RETRY_INTERVAL=10 run "$B/t3-start" --boot
  wait
  [ "$status" -eq 0 ]
  if t3_is_running; then false; fi
  [ ! -e "$(S)/owner.json" ]
}

@test "updater pass: attention and orphans are reported, nothing is started" {
  t3_fake_setup; : > "$(S)/enabled"
  enroll
  echo "restore failed" > "$(S)/attention"
  sync_boot
  t3_wait_for 10 'grep -q "needs manual attention" "$LOG"'
  settle
  [ ! -e "$(S)/owner.json" ]
  rm "$(S)/attention"
  "$B/t3-start"
  kill -KILL "$(t3_owner pid)"
  t3_wait_for 5 '! t3_is_running'
  sync_boot
  t3_wait_for 10 'grep -q "left processes behind" "$LOG"'
  settle
  if t3_is_running; then false; fi
  [ "$(serves)" -eq 1 ]
}

@test "boot: concurrent boot starts and an updater pass give exactly one server" {
  t3_fake_setup; : > "$(S)/enabled"
  enroll
  local i
  for i in 1 2 3; do "$RELEASE/bin/t3-start" --boot >/dev/null 2>&1 & done
  sync_boot
  wait
  settle
  t3_is_running
  [ "$(serves)" -eq 1 ]
  [ "$(pgrep -fc "$TMP/fake-server.py")" -eq 1 ]
}

@test "boot: a probe of the owner lock is no server and cannot fail a supervisor's start" {
  t3_fake_setup; : > "$(S)/enabled"
  # what a status or a second boot does at the wrong moment, held longer
  flock -s "$(S)/owner.lock" sleep 1 &
  t3_wait_for 5 '! flock -n "$(S)/owner.lock" true'
  run "$B/t3-start" --boot
  wait
  [ "$status" -eq 0 ]
  t3_is_running
}

@test "boot: a failed start is tried again, until it works or the tries are used up" {
  t3_fake_setup; : > "$(S)/enabled"
  export T3_GREEN="$TMP/green" T3_READY_TIMEOUT=2
  sed -i 's#if \[ -n "${T3_TEST_CONNECT_RED:-}" \]#if [ ! -e "$T3_GREEN" ]#' \
    "$T3_RUNTIME_ROOT/0.0.42/node_modules/.bin/t3"
  run "$B/t3-start" --boot
  [ "$status" -eq 75 ]
  if t3_is_running; then false; fi
  T3_READY_TIMEOUT=2 T3_BOOT_ATTEMPTS=3 T3_BOOT_ATTEMPT_WAIT=3 "$B/t3-start" --boot 2>"$TMP/boot.err" &
  t3_wait_for 30 'grep -q "boot start 1 of 3 failed" "$TMP/boot.err"'
  : > "$T3_GREEN"
  wait $!
  t3_is_running
}
