#!/usr/bin/env bats
# bin/redact-sessions: scrub secrets-file values out of transcript files on
# disk and report each hit. Fixtures are dummy values under a temp HOME; the
# real secrets file is never read by these tests.

bats_require_minimum_version 1.5.0

setup() {
  : "${BLUEPRINT_ROOT:?unset, run via tests/bats/run.sh}"
  RS="$BLUEPRINT_ROOT/bin/redact-sessions"
  TMPDIR=$(mktemp -d)
  export HOME="$TMPDIR"
  mkdir -p "$HOME/.aicodingsetup" "$HOME/.claude/projects/-p/s1/subagents" \
           "$HOME/.codex/sessions/2026/09/07" "$HOME/.codex/archived_sessions" \
           "$HOME/.cursor/chats/w/c" "$HOME/.cursor/projects/ws/agent-transcripts/c1"
  SECRETS="$HOME/.aicodingsetup/.secrets.env"
  STATE="$HOME/.claude/state/redact-sessions"
  unset REDACT_SESSIONS_STATE REDACT_QUIET_SECONDS REDACT_SESSIONS_RACE_HOOK REDACT_SESSIONS_TRUNC_HOOK
  export AICODING_SECRETS_FILE="$SECRETS"
  export REDACT_SESSIONS_BIN="$RS" REDACT_SESSIONS_SYNC=1
  HOOK="$BLUEPRINT_ROOT/configs/claude/hooks/redact-sessions-hook.sh"
  PENDING="$BLUEPRINT_ROOT/configs/claude/hooks/redact-sessions-pending.sh"
  V1="deadbeefcafebabefeedface12345678"
  V2="quickbrownfoxjumpsoverlazydogs99"
  printf 'OPENROUTER_API_KEY=%s\nPOSTGRES_PASSWORD=%s\n' "$V1" "$V2" > "$SECRETS"
}

teardown() { case "${TMPDIR:-}" in */tmp.*) rm -rf "$TMPDIR" ;; esac }

# old <file>: make a file look quiet (mtime 10 minutes ago).
old() { touch -d '-10 minutes' "$1"; }

@test "incident 1: docker compose config output in a Bash tool result" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"type":"tool_result","content":"services:\\n  api:\\n    environment:\\n      OPENROUTER_API_KEY: %s\\n"}\n' "$V1" > "$f"
  printf '{"type":"text","text":"ordinary prose"}\n' >> "$f"
  run --separate-stderr "$RS" --now "$f"
  [ "$status" -eq 0 ]
  [[ "$(cat "$f")" != *"$V1"* ]]
  grep -q '\[REDACTED:OPENROUTER_API_KEY\]' "$f"
  grep -q 'ordinary prose' "$f"
  [ "$(wc -l < "$f")" -eq 2 ]
  [[ "$stderr" != *"$V1"* ]]
}

@test "incident 2: value inside a base64 blob, all three alignments" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  local b0 b1 b2 b3 b4
  b0="$(printf 'ENV=%s' "$V1" | base64 -w0)"
  b1="$(printf 'KEY=%s\n' "$V1" | base64 -w0)"
  b2="$(printf 'OPENROUTER_API_KEY=%s' "$V1" | base64 -w0)"
  b3="$(printf '%s' "$V1" | base64 -w0)"
  b4="$(printf 'XX%s' "$V1" | base64 -w0)"
  printf '{"notification":"%s %s %s %s %s"}\n' "$b0" "$b1" "$b2" "$b3" "$b4" > "$f"
  "$RS" --now "$f"
  for b in "$b0" "$b1" "$b2" "$b3" "$b4"; do
    [[ "$(cat "$f")" != *"$b"* ]]
  done
  grep -q 'REDACTED:OPENROUTER_API_KEY' "$f"
}

@test "incident 3: subagent transcript with an env-file dump, every key named" {
  local f="$HOME/.claude/projects/-p/s1/subagents/agent-1.jsonl"
  printf '{"content":"OPENROUTER_API_KEY=%s\\nPOSTGRES_PASSWORD=%s\\n"}\n' "$V1" "$V2" > "$f"
  "$RS" --now "$f"
  [[ "$(cat "$f")" != *"$V1"* ]]
  [[ "$(cat "$f")" != *"$V2"* ]]
  grep -q 'key=OPENROUTER_API_KEY count=1' "$STATE/log"
  grep -q 'key=POSTGRES_PASSWORD count=1' "$STATE/log"
  grep -q 'session=s1' "$STATE/log"
  grep -qx 'OPENROUTER_API_KEY' "$STATE/pending"
  grep -qx 'POSTGRES_PASSWORD' "$STATE/pending"
}

@test "json-escaped variant is caught" {
  printf 'GH_TOKEN=ab"cd\\efghijklmnop\n' > "$SECRETS"
  local f="$HOME/.codex/sessions/2026/09/07/r.jsonl"
  printf '{"text":"token ab\\"cd\\\\efghijklmnop end"}\n' > "$f"
  "$RS" --now "$f"
  grep -q 'REDACTED:GH_TOKEN' "$f"
  grep -q '"text":"token \[REDACTED:GH_TOKEN\] end"' "$f"
}

@test "clean file: content, mtime and inode untouched, nothing logged" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"nothing secret here"}\n' > "$f"; old "$f"
  local before; before="$(stat -c '%i %Y %s' "$f")"
  "$RS" --now "$f"
  [ "$(stat -c '%i %Y %s' "$f")" = "$before" ]
  if [ -e "$STATE/log" ] && grep -q ' hit ' "$STATE/log"; then false; fi
  [ ! -e "$STATE/pending" ]
}

@test "atomic rewrite: mode preserved, no temp file left behind" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"; chmod 600 "$f"
  "$RS" --now "$f"
  [ "$(stat -c '%a' "$f")" = "600" ]
  [ "$(ls -A "$HOME/.claude/projects/-p" | wc -l)" -eq 2 ]
}

@test "racing append: swap refused, retry scrubs, appended line survives" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"
  cat > "$HOME/race.sh" <<EOF
#!/bin/sh
[ -e "$HOME/raced" ] && exit 0
touch "$HOME/raced"
sleep 1
printf '{"text":"late append"}\n' >> "$f"
EOF
  chmod +x "$HOME/race.sh"
  REDACT_SESSIONS_RACE_HOOK="$HOME/race.sh" run "$RS" --now "$f"
  [ "$status" -eq 0 ]
  grep -q 'late append' "$f"
  [[ "$(cat "$f")" != *"$V1"* ]]
  grep -q 'swap refused' "$STATE/log"
}

@test "fail closed: unreadable secrets file exits 3, touches nothing, flags it" {
  if [ "$(id -u)" -eq 0 ]; then skip "root can read a chmod 000 file"; fi
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"
  chmod 000 "$SECRETS"
  run --separate-stderr "$RS" --now "$f"
  [ "$status" -eq 3 ]
  grep -q "$V1" "$f"
  grep -qx 'SECRETS_FILE_UNREADABLE' "$STATE/pending"
  [[ "$stderr" != *"$V1"* ]]
}

@test "short value (7 chars) is not redacted; 11-char value has no base64 rule" {
  printf 'A=abcdefg\nB=abcdefghijk\n' > "$SECRETS"
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  local b; b="$(printf '%s' "abcdefghijk" | base64 -w0)"
  printf 'abcdefg and abcdefghijk and %s\n' "$b" > "$f"
  "$RS" --now "$f"
  grep -q '^abcdefg and \[REDACTED:B\] and ' "$f"
  grep -q "$b" "$f"
}

@test "sweep: quiet file scrubbed, fresh file deferred, then scrubbed once quiet" {
  local q="$HOME/.claude/projects/-p/s1.jsonl" fr="$HOME/.codex/sessions/2026/09/07/r.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$q"; old "$q"
  printf '{"text":"%s"}\n' "$V2" > "$fr"
  "$RS" --sweep
  [[ "$(cat "$q")" != *"$V1"* ]]
  grep -q "$V2" "$fr"
  grep -qx "$fr" "$STATE/deferred"
  old "$fr"
  "$RS" --sweep
  [[ "$(cat "$fr")" != *"$V2"* ]]
  if grep -qx "$fr" "$STATE/deferred" 2>/dev/null; then false; fi
}

@test "sweep: --now ignores the quiet period" {
  local fr="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$fr"
  "$RS" --now "$fr"
  [[ "$(cat "$fr")" != *"$V1"* ]]
}

@test "sweep: covers every root including cursor json and subagents; a store.db that is no database is left alone" {
  local a="$HOME/.claude/projects/-p/s1/subagents/x.jsonl"
  local b="$HOME/.codex/sessions/2026/09/07/r.jsonl"
  local c="$HOME/.cursor/chats/w/c/prompt_history.json"
  local d="$HOME/.cursor/chats/w/c/meta.json"
  local e="$HOME/.cursor/chats/w/c/store.db"
  for f in "$a" "$b" "$c" "$d" "$e"; do printf '%s\n' "$V1" > "$f"; old "$f"; done
  "$RS" --sweep
  for f in "$a" "$b" "$c" "$d"; do [[ "$(cat "$f")" != *"$V1"* ]]; done
  grep -q "$V1" "$e"
  grep -q "sqlite helper failed rc=1 file=$e" "$STATE/log"
  grep -qx "$e" "$STATE/deferred"
}

@test "sweep stamp: second sweep with nothing newer inspects nothing" {
  local q="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"clean"}\n' > "$q"; old "$q"
  "$RS" --sweep
  local n1; n1="$(grep -c 'sweep inspected' "$STATE/log")"
  "$RS" --sweep
  grep -q 'sweep inspected=0 ' "$STATE/log"
  [ "$(grep -c 'sweep inspected' "$STATE/log")" -eq $((n1 + 1)) ]
}

@test "sweep: a deferred file is inspected even when older than the stamp" {
  local fr="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$fr"
  REDACT_QUIET_SECONDS=3600 "$RS" --sweep
  grep -qx "$fr" "$STATE/deferred"
  REDACT_QUIET_SECONDS=0 "$RS" --sweep
  [[ "$(cat "$fr")" != *"$V1"* ]]
}

@test "sweep: two parallel sweeps produce one scrub and no corruption" {
  local q="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n{"text":"tail"}\n' "$V1" > "$q"; old "$q"
  "$RS" --sweep & "$RS" --sweep & wait
  [ "$(wc -l < "$q")" -eq 2 ]
  grep -q '"text":"tail"' "$q"
  [ "$(grep -c 'key=OPENROUTER_API_KEY' "$STATE/log")" -eq 1 ]
  [ "$(grep -cx 'OPENROUTER_API_KEY' "$STATE/pending")" -eq 1 ]
}

@test "--ack removes exactly that key" {
  mkdir -p "$STATE"; printf 'A\nB\n' > "$STATE/pending"
  "$RS" --ack A
  [ "$(cat "$STATE/pending")" = "B" ]
  "$RS" --ack ZZZ
  [ "$(cat "$STATE/pending")" = "B" ]
}

@test "sweep on an empty HOME is a silent no-op with exit 0" {
  rm -rf "$HOME/.claude/projects" "$HOME/.codex" "$HOME/.cursor"
  run --separate-stderr "$RS" --sweep
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$stderr" ]
}

@test "usage errors exit 2 without touching state" {
  run "$RS"; [ "$status" -eq 2 ]
  run "$RS" --bogus; [ "$status" -eq 2 ]
  run "$RS" --now; [ "$status" -eq 2 ]
  [ ! -e "$STATE/log" ]
}

@test "hook: SessionEnd scrubs the named transcript now, then sweeps" {
  local f="$HOME/.claude/projects/-p/s1.jsonl" g="$HOME/.claude/projects/-p/s2.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"
  printf '{"text":"%s"}\n' "$V2" > "$g"; old "$g"
  run bash "$HOOK" <<< "$(jq -nc --arg t "$f" '{hook_event_name:"SessionEnd", transcript_path:$t, session_id:"s1"}')"
  [ "$status" -eq 0 ]
  [[ "$(cat "$f")" != *"$V1"* ]]
  [[ "$(cat "$g")" != *"$V2"* ]]
}

@test "hook: Stop sweeps only quiet files and exits 0" {
  local f="$HOME/.claude/projects/-p/s1.jsonl" g="$HOME/.claude/projects/-p/s2.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"
  printf '{"text":"%s"}\n' "$V2" > "$g"; old "$g"
  run bash "$HOOK" <<< '{"hook_event_name":"Stop","transcript_path":"'"$f"'"}'
  [ "$status" -eq 0 ]
  grep -q "$V1" "$f"
  [[ "$(cat "$g")" != *"$V2"* ]]
}

@test "hook: no stdin and no binary still exits 0" {
  run bash "$HOOK" < /dev/null
  [ "$status" -eq 0 ]
  REDACT_SESSIONS_BIN=/nonexistent run bash "$HOOK" < /dev/null
  [ "$status" -eq 0 ]
}

@test "pending hook: prints keys as context and leaves the marker" {
  mkdir -p "$STATE"; printf 'GH_TOKEN\nLOGFIRE_TOKEN\n' > "$STATE/pending"
  run bash "$PENDING"
  [ "$status" -eq 0 ]
  [[ "$output" == *"GH_TOKEN"* ]]
  [[ "$output" == *"LOGFIRE_TOKEN"* ]]
  [[ "$output" == *"redact-sessions --ack"* ]]
  [ "$(wc -l < "$STATE/pending")" -eq 2 ]
}

@test "pending hook: silent with no marker" {
  run bash "$PENDING"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "pending hook: names the unreadable secrets file case" {
  mkdir -p "$STATE"; printf 'SECRETS_FILE_UNREADABLE\n' > "$STATE/pending"
  run bash "$PENDING"
  [[ "$output" == *"secrets file"* ]]
}

@test "settings.json registers both hooks and the inventory ships them" {
  local s="$BLUEPRINT_ROOT/configs/claude/settings.json"
  jq -e '.hooks.Stop[].hooks[] | select(.command | test("redact-sessions-hook")) | .async == true' "$s"
  jq -e '.hooks.SessionEnd[].hooks[] | select(.command | test("redact-sessions-hook"))' "$s"
  jq -e '.hooks.SessionStart[].hooks[] | select(.command | test("redact-sessions-pending"))' "$s"
  grep -q 'hooks/redact-sessions-hook.sh|owned|' "$BLUEPRINT_ROOT/lib/blueprint-deploy.sh"
  grep -q 'hooks/redact-sessions-pending.sh|owned|' "$BLUEPRINT_ROOT/lib/blueprint-deploy.sh"
  grep -q '"redact-sessions-hook.sh"' "$BLUEPRINT_ROOT/lib/provision-managed-files.sh"
  grep -q '"redact-sessions-pending.sh"' "$BLUEPRINT_ROOT/lib/provision-managed-files.sh"
}

TURN="$BLUEPRINT_ROOT/bin/codex-turn-done"

@test "codex-turn-done: notifies, then sweeps, exits 0" {
  mkdir -p "$HOME/stubs"
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "$HOME/notify-args"\n' > "$HOME/stubs/agent-notify"
  chmod +x "$HOME/stubs/agent-notify"
  local g="$HOME/.codex/sessions/2026/09/07/r.jsonl"
  printf '{"text":"%s"}\n' "$V2" > "$g"; old "$g"
  AGENT_NOTIFY_BIN="$HOME/stubs/agent-notify" run "$TURN" '{"type":"agent-turn-complete"}'
  [ "$status" -eq 0 ]
  grep -q -- '--source' "$HOME/notify-args"
  grep -q 'agent-turn-complete' "$HOME/notify-args"
  [[ "$(cat "$g")" != *"$V2"* ]]
}

@test "codex-turn-done: missing binaries still exit 0" {
  AGENT_NOTIFY_BIN=/nonexistent REDACT_SESSIONS_BIN=/nonexistent run "$TURN" '{}'
  [ "$status" -eq 0 ]
}

@test "cursor hooks.json wires stop, sessionEnd and sessionStart to the hook scripts" {
  local h="$BLUEPRINT_ROOT/configs/cursor/hooks.json"
  jq -e '.version == 1' "$h"
  jq -e '.hooks.stop[0].command | test("redact-sessions-hook.sh")' "$h"
  jq -e '.hooks.sessionEnd[0].command | test("redact-sessions-hook.sh")' "$h"
  jq -e '.hooks.sessionStart[0].command | test("redact-sessions-pending.sh")' "$h"
  grep -q 'cursor/hooks.json|owned|configs/cursor/hooks.json' "$BLUEPRINT_ROOT/lib/blueprint-deploy.sh"
}

@test "on-start.sh runs a boot sweep when redact-sessions is on PATH" {
  grep -q 'redact-sessions --sweep' "$BLUEPRINT_ROOT/on-start.sh"
}

@test "install symlinks both binaries" {
  header(){ :; }; ok(){ :; }; warn(){ echo "WARN $*"; }; info(){ :; }
  export SCRIPT_DIR="$BLUEPRINT_ROOT"
  . "$BLUEPRINT_ROOT/lib/provision-integrations.sh" >/dev/null 2>&1 || true
  install_redact_sessions_symlinks
  [ -L "$HOME/.local/bin/redact-sessions" ]
  [ -L "$HOME/.local/bin/codex-turn-done" ]
  grep -q 'install_redact_sessions_symlinks' "$BLUEPRINT_ROOT/install.sh"
  grep -q 'install_redact_sessions_symlinks' "$BLUEPRINT_ROOT/lib/sync.sh"
}

@test "codex root: in-place rewrite keeps an O_APPEND writer's later records" {
  local f="$HOME/.codex/sessions/2026/09/07/r.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"; old "$f"
  local ino; ino="$(stat -c '%i' "$f")"
  exec 7>>"$f"                       # a live codex holds exactly this: O_APPEND
  "$RS" --now "$f"
  printf '{"text":"after scrub"}\n' >&7
  exec 7>&-
  [ "$(stat -c '%i' "$f")" = "$ino" ]
  [[ "$(cat "$f")" != *"$V1"* ]]
  grep -q 'REDACTED:OPENROUTER_API_KEY' "$f"
  [ "$(tail -n1 "$f")" = '{"text":"after scrub"}' ]
  [ "$(wc -l < "$f")" -eq 2 ]
}

@test "claude root: rename changes the inode and a path-based appender follows" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"; old "$f"
  local ino; ino="$(stat -c '%i' "$f")"
  "$RS" --now "$f"
  [ "$(stat -c '%i' "$f")" != "$ino" ]
  printf '{"text":"by path"}\n' >> "$f"
  [ "$(wc -l < "$f")" -eq 2 ]
}

@test "cursor root: agent-transcripts jsonl is swept and attributed to its conversation" {
  local f="$HOME/.cursor/projects/ws/agent-transcripts/c1/c1.jsonl"
  printf '{"role":"assistant","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$V1" > "$f"; old "$f"
  "$RS" --sweep
  [[ "$(cat "$f")" != *"$V1"* ]]
  grep -q 'session=c1' "$STATE/log"
}

@test "hook: cursor's sessionEnd spelling also scrubs the named transcript now" {
  local f="$HOME/.cursor/projects/ws/agent-transcripts/c1/c1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"
  run bash "$HOOK" <<< "$(jq -nc --arg t "$f" '{hook_event_name:"sessionEnd", transcript_path:$t, conversation_id:"c1"}')"
  [ "$status" -eq 0 ]
  [[ "$(cat "$f")" != *"$V1"* ]]
}

@test "pending hook --cursor: emits JSON with additional_context" {
  mkdir -p "$STATE"; printf 'GH_TOKEN\n' > "$STATE/pending"
  run bash "$PENDING" --cursor
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.additional_context | test("GH_TOKEN")'
  printf '%s' "$output" | jq -e '.additional_context | test("redact-sessions --ack")'
}

@test "pending hook --cursor: silent with no marker" {
  run bash "$PENDING" --cursor
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "two keys sharing a value are both logged and both pending" {
  printf 'A_KEY=%s\nB_KEY=%s\n' "$V1" "$V1" > "$SECRETS"
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"
  "$RS" --now "$f"
  grep -q 'REDACTED:A_KEY,B_KEY' "$f"
  grep -q 'key=A_KEY count=1' "$STATE/log"
  grep -q 'key=B_KEY count=1' "$STATE/log"
  grep -qx 'A_KEY' "$STATE/pending"
  grep -qx 'B_KEY' "$STATE/pending"
}

@test "codex root: a record appended during the in-place rewrite is kept and logged" {
  local f="$HOME/.codex/sessions/2026/09/07/r.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"; old "$f"
  # Append through an O_APPEND fd from the race hook, which runs after the
  # temp file is built and before the swap: the record must survive whole.
  cat > "$HOME/race.sh" <<EOF
#!/bin/sh
[ -e "$HOME/raced" ] && exit 0
touch "$HOME/raced"
printf '{"text":"mid-rewrite"}\\n' >> "$f"
EOF
  chmod +x "$HOME/race.sh"
  REDACT_SESSIONS_RACE_HOOK="$HOME/race.sh" "$RS" --now "$f"
  [[ "$(cat "$f")" != *"$V1"* ]]
  grep -qx '{"text":"mid-rewrite"}' "$f"
  [ "$(wc -l < "$f")" -eq 2 ]
}

@test "hook: Stop on a codex rollout scrubs it now, in place" {
  local f="$HOME/.codex/sessions/2026/09/07/r.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"
  local ino; ino="$(stat -c '%i' "$f")"
  run bash "$HOOK" <<< "$(jq -nc --arg t "$f" '{hook_event_name:"Stop", transcript_path:$t}')"
  [ "$status" -eq 0 ]
  [[ "$(cat "$f")" != *"$V1"* ]]
  [ "$(stat -c '%i' "$f")" = "$ino" ]
}

@test "install-host.sh installs the scrubber symlinks too" {
  grep -q 'install_redact_sessions_symlinks' "$BLUEPRINT_ROOT/install-host.sh"
  grep -q 'install_redact_transcript_symlink' "$BLUEPRINT_ROOT/install-host.sh"
}

@test "sweep: a secrets file that appears after a sweep triggers a full rescan" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"; old "$f"
  mv "$SECRETS" "$SECRETS.away"
  "$RS" --sweep
  grep -q "$V1" "$f"
  [ ! -e "$STATE/stamp" ]
  mv "$SECRETS.away" "$SECRETS"
  "$RS" --sweep
  [[ "$(cat "$f")" != *"$V1"* ]]
  grep -q 'full rescan' "$STATE/log"
}

@test "sweep: a changed rule set rescans files older than the stamp" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"; old "$f"
  printf 'OTHER=unrelatedvalue123456\n' > "$SECRETS"
  "$RS" --sweep
  grep -q "$V1" "$f"
  printf 'OPENROUTER_API_KEY=%s\n' "$V1" > "$SECRETS"
  "$RS" --sweep
  [[ "$(cat "$f")" != *"$V1"* ]]
}

@test "hook: returns at once and the detached work still scrubs" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"
  local t0; t0="$(date +%s%N)"
  REDACT_SESSIONS_SYNC= run bash "$HOOK" <<< "$(jq -nc --arg t "$f" '{hook_event_name:"SessionEnd", transcript_path:$t}')"
  local t1; t1="$(date +%s%N)"
  [ "$status" -eq 0 ]
  [ $(( (t1 - t0) / 1000000 )) -lt 2000 ]
  # The detached scrub is slow under parallel load; poll up to 30s, not 5s.
  local i; for i in $(seq 60); do grep -q "$V1" "$f" || break; sleep 0.5; done
  [[ "$(cat "$f")" != *"$V1"* ]]
  # The detached sweep keeps writing state after the scrub; let it finish
  # before teardown removes the directory under it.
  for i in $(seq 60); do grep -q 'sweep inspected' "$STATE/log" 2>/dev/null && break; sleep 0.5; done
  flock -w 30 "$STATE/sweep.lock" true
}

@test "hook: the detached work does not keep a lock the caller holds" {
  printf '#!/bin/sh\ntouch "$TMP_STUB/started"\nwhile [ ! -e "$TMP_STUB/release" ]; do sleep 0.1; done\ntouch "$TMP_STUB/finished"\n' > "$HOME/slow"
  chmod +x "$HOME/slow"
  export TMP_STUB="$HOME/stub"; mkdir -p "$TMP_STUB"
  exec 8>"$HOME/caller.lock"
  flock -n 8
  REDACT_SESSIONS_SYNC= REDACT_SESSIONS_BIN="$HOME/slow" bash "$HOOK" <<< '{"hook_event_name":"Stop"}'
  local i; for i in $(seq 100); do [ -e "$TMP_STUB/started" ] && break; sleep 0.1; done
  [ -e "$TMP_STUB/started" ]
  exec 8>&-
  local held=0; flock -n "$HOME/caller.lock" true || held=1
  touch "$TMP_STUB/release"
  for i in $(seq 100); do [ -e "$TMP_STUB/finished" ] && break; sleep 0.1; done
  [ -e "$TMP_STUB/finished" ]
  [ "$held" -eq 0 ]
}

@test "aicoding-sync's binary refresh path runs a detached sweep" {
  grep -q 'redact-sessions" --sweep' "$BLUEPRINT_ROOT/lib/sync.sh"
}

@test "sweep: archived codex rollouts and both prompt histories are swept" {
  local a="$HOME/.codex/archived_sessions/rollout-old.jsonl"
  local h1="$HOME/.claude/history.jsonl" h2="$HOME/.codex/history.jsonl"
  for f in "$a" "$h1" "$h2"; do printf '{"display":"%s"}\n' "$V1" > "$f"; old "$f"; done
  local ino; ino="$(stat -c '%i' "$h1")"
  "$RS" --sweep
  for f in "$a" "$h1" "$h2"; do [[ "$(cat "$f")" != *"$V1"* ]]; done
  [ "$(stat -c '%i' "$h1")" = "$ino" ]     # history files are rewritten in place
}

@test "contained value: a transcript holding only the longer secret reports both keys" {
  printf 'A_KEY=abcdefgh\nB_KEY=abcdefgh1234\n' > "$SECRETS"
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"abcdefgh1234"}\n' > "$f"
  "$RS" --now "$f"
  grep -qx 'A_KEY' "$STATE/pending"
  grep -qx 'B_KEY' "$STATE/pending"
}

@test "rules fingerprint is salted and kept per host" {
  local q="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"clean"}\n' > "$q"; old "$q"
  "$RS" --sweep
  local fpfile; fpfile="$(ls "$STATE"/rules.fp.* | head -1)"
  [ -n "$fpfile" ]
  [ -s "$HOME/.local/state/aicoding/secrets-check.salt" ]
  [ "$(stat -c '%a' "$HOME/.local/state/aicoding/secrets-check.salt")" = "600" ]
  local plain; plain="$(printf 'OPENROUTER_API_KEY=%s\n' "$V1" | sha256sum | cut -c1-16)"
  [ "$(cat "$fpfile")" != "$plain" ]
  # a different salt changes the fingerprint and forces a rescan
  printf 'othersalt' > "$HOME/.local/state/aicoding/secrets-check.salt"
  "$RS" --sweep
  grep -q 'full rescan' "$STATE/log"
}

@test "settings.json runs the pending hook on every SessionStart, clear and compact included" {
  local s="$BLUEPRINT_ROOT/configs/claude/settings.json"
  jq -e '[.hooks.SessionStart[] | select(.hooks[].command | test("redact-sessions-pending")) | has("matcher")] == [false]' "$s"
}

# --- SQLite stores (spec 2026-09-07-redact-sessions-sqlite-design.md) -------

# source_candidates: run the script's candidates() in this shell.
@test "sweep: a bumped sweep version rescans stores older than the stamp" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"clean"}\n' > "$f"; old "$f"
  "$RS" --sweep
  printf '{"text":"%s"}\n' "$V1" > "$f"; old "$f"
  # fingerprint as the previous release computed it, same rules and salt
  local fpfile; fpfile="$(ls "$STATE"/rules.fp.* | head -1)"
  ( REDACT_SESSIONS_SOURCE_ONLY=1 . "$RS"; SWEEP_VERSION=; load_rules; fingerprint_rules ) > "$fpfile"
  "$RS" --sweep
  [[ "$(cat "$f")" != *"$V1"* ]]
  grep -q 'full rescan' "$STATE/log"
}

source_candidates() { ( REDACT_SESSIONS_SOURCE_ONLY=1 . "$RS"; candidates | sort -u ); }

sqlite_opencode() {
  python3 - "$1" "$V1" <<'PYEOF'
import sqlite3, sys, json, os
db, v1 = sys.argv[1:]
c = sqlite3.connect(db); c.execute("pragma journal_mode=wal")
c.executescript("create table message(id text primary key, session_id text, time_updated integer, data text); create table part(id text primary key, message_id text, session_id text, time_updated integer, data text)")
c.execute("insert into part values('p','m','ses_9',1,?)", (json.dumps({"o": "KEY=%s" % v1}),))
c.commit(); c.close()
PYEOF
}
sqlite_cursor() {
  python3 - "$1" "$V1" <<'PYEOF'
import sqlite3, sys, json, hashlib
db, v1 = sys.argv[1:]
h = lambda b: hashlib.sha256(b).hexdigest()
leaf = json.dumps({"content": v1}).encode(); root = b"\n\x20" + bytes.fromhex(h(leaf))
c = sqlite3.connect(db); c.execute("pragma journal_mode=wal")
c.executescript("create table blobs(id text primary key, data blob); create table meta(key text primary key, value text)")
for b in (leaf, root): c.execute("insert into blobs values(?,?)", (h(b), b))
c.execute("insert into meta values('0',?)", (json.dumps({"latestRootBlobId": h(root)}).encode().hex(),))
c.commit(); c.close()
PYEOF
}
# db_has DB VALUE: 0 when VALUE is in the main file or its -wal.
db_has() { grep -q "$2" "$1" 2>/dev/null || grep -q "$2" "$1-wal" 2>/dev/null; }

@test "sqlite: --now scrubs an opencode db and reports key and session" {
  mkdir -p "$HOME/.local/share/opencode"; local f="$HOME/.local/share/opencode/opencode.db"
  sqlite_opencode "$f"
  run --separate-stderr "$RS" --now "$f"
  [ "$status" -eq 0 ]
  if db_has "$f" "$V1"; then false; fi
  grep -q 'hit key=OPENROUTER_API_KEY count=1 file=.*opencode.db container=.* session=ses_9' "$STATE/log"
  grep -qx OPENROUTER_API_KEY "$STATE/pending"
  [[ "$stderr" != *"$V1"* ]]
}

@test "sqlite: sweep finds cursor stores under chats and acp-sessions, session is the conversation dir" {
  mkdir -p "$HOME/.cursor/chats/w/conv1" "$HOME/.cursor/acp-sessions/conv2"
  sqlite_cursor "$HOME/.cursor/chats/w/conv1/store.db"; old "$HOME/.cursor/chats/w/conv1/store.db"
  sqlite_cursor "$HOME/.cursor/acp-sessions/conv2/store.db"; old "$HOME/.cursor/acp-sessions/conv2/store.db"
  "$RS" --sweep
  if grep -rq "$V1" "$HOME/.cursor"; then false; fi
  grep -q 'hit key=OPENROUTER_API_KEY count=1 file=.*conv1/store.db container=.* session=conv1' "$STATE/log"
  grep -q 'session=conv2' "$STATE/log"
}

@test "sqlite: quiet period looks at the -wal mtime too" {
  mkdir -p "$HOME/.cursor/chats/w/c1"; local f="$HOME/.cursor/chats/w/c1/store.db"
  sqlite_cursor "$f"; old "$f"; touch "$f-wal"
  "$RS" --sweep
  db_has "$f" "$V1"
  grep -qx "$f" "$STATE/deferred"
  old "$f-wal"; "$RS" --sweep
  if db_has "$f" "$V1"; then false; fi
}

@test "sqlite: candidates include a store whose -wal is newer than the stamp" {
  mkdir -p "$HOME/.cursor/chats/w/c1" "$STATE"; local f="$HOME/.cursor/chats/w/c1/store.db"
  sqlite_cursor "$f"; : > "$f-wal"
  touch -d '-30 minutes' "$f"; touch -d '-20 minutes' "$STATE/stamp"; touch -d '-10 minutes' "$f-wal"
  source_candidates | grep -qx "$f"
  # and the single-file opencode root behaves the same
  mkdir -p "$HOME/.local/share/opencode"; local g="$HOME/.local/share/opencode/opencode.db"
  sqlite_opencode "$g"; : > "$g-wal"
  touch -d '-30 minutes' "$g"; touch -d '-10 minutes' "$g-wal"
  source_candidates | grep -qx "$g"
  if source_candidates | grep -q -- '-wal$'; then false; fi
}

# Lock holders signal readiness through a file and hold until released, so
# a loaded machine cannot run the sweep before the lock is taken or after
# a fixed-length hold has already expired.
wait_for_file() {
  local n=0
  until [ -e "$1" ]; do
    [ "$n" -lt 600 ] || { echo "wait_for_file: $1 never appeared" >&2; return 1; }
    sleep 0.05; n=$((n + 1))
  done
}

@test "sqlite: busy db is deferred, not corrupted, and scrubbed by the next sweep" {
  mkdir -p "$HOME/.local/share/opencode"; local f="$HOME/.local/share/opencode/opencode.db"
  sqlite_opencode "$f"; old "$f"
  local ready="$BATS_TEST_TMPDIR/held" release="$BATS_TEST_TMPDIR/release"
  python3 -c "
import os, sqlite3, sys, time
c = sqlite3.connect(sys.argv[1]); c.execute('begin immediate')
open(sys.argv[2], 'w').close()
deadline = time.time() + 60
while not os.path.exists(sys.argv[3]) and time.time() < deadline: time.sleep(0.05)
" "$f" "$ready" "$release" &
  local holder=$!
  wait_for_file "$ready"
  # the holder connection freshens the -wal, so the quiet period must not mask the busy path
  REDACT_QUIET_SECONDS=0 REDACT_SQLITE_BUSY_MS=300 "$RS" --sweep
  : > "$release"; wait "$holder"
  grep -qx "$f" "$STATE/deferred"
  grep -q 'sqlite busy file=' "$STATE/log"
  "$RS" --sweep
  if db_has "$f" "$V1"; then false; fi
}

@test "sqlite: no python3 defers the sqlite roots and still scrubs text files" {
  mkdir -p "$HOME/.local/share/opencode"; local f="$HOME/.local/share/opencode/opencode.db"
  sqlite_opencode "$f"; old "$f"
  local t="$HOME/.claude/projects/-p/s1.jsonl"; printf '{"x":"%s"}\n' "$V1" > "$t"; old "$t"
  REDACT_SESSIONS_PYTHON=/nonexistent/python3 "$RS" --sweep
  if grep -q "$V1" "$t"; then false; fi
  db_has "$f" "$V1"
  grep -qx "$f" "$STATE/deferred"
  grep -q 'python3 missing' "$STATE/log"
}

@test "a ROOTS change forces a full rescan like a rules change does" {
  local q="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"clean"}\n' > "$q"; old "$q"
  "$RS" --sweep; "$RS" --sweep
  # second sweep with nothing new inspected nothing
  tail -1 "$STATE/log" | grep -q 'sweep inspected=0'
  # same script, one more root: the stamp must be dropped and the old file seen again
  ( REDACT_SESSIONS_SOURCE_ONLY=1 . "$RS"; ROOTS+=("$HOME/.extra|*.jsonl|rename"); sweep )
  tail -2 "$STATE/log" | grep -q 'rules changed: full rescan'
  tail -1 "$STATE/log" | grep -q 'sweep inspected=1'
  # and the fingerprint itself differs between the two root sets
  local a b
  a="$( REDACT_SESSIONS_SOURCE_ONLY=1 . "$RS"; load_rules; fingerprint_rules )"
  b="$( REDACT_SESSIONS_SOURCE_ONLY=1 . "$RS"; ROOTS+=("$HOME/.extra|*.jsonl|rename"); load_rules; fingerprint_rules )"
  [ "$a" != "$b" ]
}

@test "sweep: a state lock held elsewhere defers a sqlite store as lock busy, not as helper failure" {
  local f="$HOME/.cursor/chats/w/c/store.db"
  sqlite_cursor "$f"; old "$f"
  mkdir -p "$STATE"
  local ready="$BATS_TEST_TMPDIR/held" release="$BATS_TEST_TMPDIR/release"
  ( flock 9; : > "$ready"; n=0
    while [ ! -e "$release" ] && [ "$n" -lt 1200 ]; do sleep 0.05; n=$((n + 1)); done
  ) 9>>"$STATE/lock" &
  local holder=$!
  wait_for_file "$ready"
  REDACT_SESSIONS_LOCK_WAIT=1 "$RS" --sweep
  : > "$release"; wait "$holder"
  grep -q "state lock busy file=$f" "$STATE/log"
  [ "$(grep -c "sqlite helper failed" "$STATE/log")" -eq 0 ]
  grep -qx "$f" "$STATE/deferred"
}

@test "sweep: the helper's stderr reason lands in the log" {
  local e="$HOME/.cursor/chats/w/c/store.db"
  printf 'not a database\n' > "$e"; old "$e"
  "$RS" --sweep
  grep -q "sqlite helper failed rc=1 file=$e reason=redact-sqlite: " "$STATE/log"
}

@test "sweep: deferred.next leftovers of a killed sweep are removed, a fresh one is kept" {
  mkdir -p "$STATE"
  : > "$STATE/deferred.next.999999"; touch -d '-2 hours' "$STATE/deferred.next.999999"
  : > "$STATE/deferred.next.999998"
  "$RS" --sweep
  [ ! -e "$STATE/deferred.next.999999" ]
  [ -e "$STATE/deferred.next.999998" ]
}

@test "--ack is logged with the key and the container" {
  mkdir -p "$STATE"; printf 'A\n' > "$STATE/pending"
  "$RS" --ack A
  grep -q "ack key=A container=" "$STATE/log"
}

@test "--ack under a held state lock leaves the marker, logs the failure, exits non-zero" {
  mkdir -p "$STATE"; printf 'A\n' > "$STATE/pending"
  ( flock 9; sleep 3 ) 9>>"$STATE/lock" &
  sleep 0.2
  REDACT_SESSIONS_LOCK_WAIT=1 run "$RS" --ack A
  wait
  [ "$status" -ne 0 ]
  [ "$(cat "$STATE/pending")" = "A" ]
  grep -q "ack failed key=A" "$STATE/log"
  [ "$(grep -c "^[^ ]* ack key=A" "$STATE/log")" -eq 0 ]
}

@test "pending hook: names the last hit per key and forbids the agent to ack" {
  mkdir -p "$STATE"; printf 'GH_TOKEN\n' > "$STATE/pending"
  printf '%s\n' \
    '2026-09-09T09:44:02+02:00 hit key=GH_TOKEN count=2 file=/h/old.jsonl container=box session=s1' \
    '2026-09-09T09:44:03+02:00 hit key=GH_TOKEN count=1 file=/h/new.jsonl container=box session=s2' \
    '2026-09-09T09:44:04+02:00 hit key=OTHER count=1 file=/h/x.jsonl container=box session=s3' > "$STATE/log"
  run bash "$PENDING"
  [ "$status" -eq 0 ]
  [[ "$output" == *"GH_TOKEN"*"2026-09-09T09:44:03"*"/h/new.jsonl"* ]]
  [[ "$output" != *"/h/x.jsonl"* ]]
  [[ "$output" == *"must not run"*"--ack"* ]]
}

@test "incremental: a clean append is checked from the saved offset and never rewritten" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"clean one"}\n' > "$f"; old "$f"
  "$RS" --sweep
  [ "$(cut -f3 "$STATE/offsets.$(hostname)" | tail -n 1)" -eq "$(stat -c %s "$f")" ]
  printf '{"text":"clean two"}\n' >> "$f"
  local before; before="$(stat -c '%i %Y' "$f")"
  REDACT_QUIET_SECONDS=0 "$RS" --sweep
  [ "$(stat -c '%i %Y' "$f")" = "$before" ]
  [ "$(cut -f3 "$STATE/offsets.$(hostname)" | tail -n 1)" -eq "$(stat -c %s "$f")" ]
}

@test "incremental: a secret appended after a clean check is scrubbed" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"clean"}\n' > "$f"; old "$f"
  "$RS" --sweep
  printf '{"text":"%s"}\n' "$V1" >> "$f"
  REDACT_QUIET_SECONDS=0 "$RS" --sweep
  [[ "$(cat "$f")" != *"$V1"* ]]
  grep -q '"text":"clean"' "$f"
  grep -q 'hit key=OPENROUTER_API_KEY count=1' "$STATE/log"
}

@test "incremental: a value split across a partial last line is still caught" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"ok"}\n{"text":"%s' "${V1:0:10}" > "$f"; old "$f"
  "$RS" --sweep
  [ "$(cut -f3 "$STATE/offsets.$(hostname)" | tail -n 1)" -eq "$(printf '{"text":"ok"}\n' | wc -c)" ]
  printf '%s"}\n' "${V1:10}" >> "$f"
  REDACT_QUIET_SECONDS=0 "$RS" --sweep
  [[ "$(cat "$f")" != *"$V1"* ]]
}

@test "incremental: a same-inode rewrite before the offset forces a full check" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}\n{"text":"tail"}\n' > "$f"; old "$f"
  "$RS" --sweep
  printf '{"text":"%s"}\n' "$V1" | dd of="$f" conv=notrunc status=none
  printf '{"text":"more"}\n' >> "$f"
  REDACT_QUIET_SECONDS=0 "$RS" --sweep
  [[ "$(cat "$f")" != *"$V1"* ]]
}

@test "incremental: after a scrub the offset covers the rewritten file" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"; old "$f"
  "$RS" --sweep
  local rec; rec="$(tail -n 1 "$STATE/offsets.$(hostname)")"
  [ "$(cut -f2 <<< "$rec")" = "$(stat -c %i "$f")" ]
  [ "$(cut -f3 <<< "$rec")" -eq "$(stat -c %s "$f")" ]
}

@test "incremental: --now uses and extends the same offsets" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"clean"}\n' > "$f"
  "$RS" --now "$f"
  [ "$(cut -f3 "$STATE/offsets.$(hostname)" | tail -n 1)" -eq "$(stat -c %s "$f")" ]
  printf '{"text":"%s"}\n' "$V2" >> "$f"
  "$RS" --now "$f"
  [[ "$(cat "$f")" != *"$V2"* ]]
}

@test "incremental: a changed rule set ignores offsets taken under the old one" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"; old "$f"
  printf 'OTHER=unrelatedvalue123456\n' > "$SECRETS"
  "$RS" --sweep
  grep -q "$V1" "$f"
  [ "$(cut -f3 "$STATE/offsets.$(hostname)" | tail -n 1)" -eq "$(stat -c %s "$f")" ]
  printf 'OPENROUTER_API_KEY=%s\n' "$V1" > "$SECRETS"
  "$RS" --sweep
  [[ "$(cat "$f")" != *"$V1"* ]]
}

@test "single flight: a sweep that finds the lock held exits 0 at once and asks for a rerun" {
  local f="$HOME/.claude/projects/-p/s1.jsonl"
  printf '{"text":"%s"}\n' "$V1" > "$f"; old "$f"
  mkdir -p "$STATE"
  exec 7>>"$STATE/sweep.lock"; flock -n 7
  run timeout 5 "$RS" --sweep
  exec 7>&-
  [ "$status" -eq 0 ]
  grep -q "$V1" "$f"
  [ -e "$STATE/sweep.again" ]
  "$RS" --sweep
  [[ "$(cat "$f")" != *"$V1"* ]]
  [ ! -e "$STATE/sweep.again" ]
}

@test "incremental: a record appended between truncate and rewrite is not certified clean" {
  local f="$HOME/.codex/sessions/2026/09/07/r.jsonl"
  printf '{"text":"%s"}\n{"text":"padding padding padding padding"}\n' "$V1" > "$f"; old "$f"
  printf '#!/bin/sh\n[ -e "%s/raced" ] && exit 0\ntouch "%s/raced"\nprintf %s "%s" >> "$1"\n' \
    "$HOME" "$HOME" "'{\"text\":\"%s\"}\\n'" "$V2" > "$HOME/trunc.sh"
  chmod +x "$HOME/trunc.sh"
  REDACT_SESSIONS_TRUNC_HOOK="$HOME/trunc.sh" "$RS" --now "$f"
  grep -q "$V2" "$f"
  grep -q 'concurrent append during in-place rewrite' "$STATE/log"
  if grep -qF "$f" "$STATE/offsets.$(hostname)" 2>/dev/null; then false; fi
  "$RS" --now "$f"
  [[ "$(cat "$f")" != *"$V2"* ]]
  [[ "$(cat "$f")" != *"$V1"* ]]
}

@test "sweep: agy conversations, summaries, task logs and messages are scrubbed" {
  local a="$HOME/.gemini/antigravity-cli"; local b="$a/brain/conv-1/.system_generated"
  mkdir -p "$a/conversations" "$b/tasks" "$b/messages"
  python3 - "$a" "$V1" <<'PYEOF'
import sqlite3, sys
a, v = sys.argv[1], sys.argv[2].encode()
c = sqlite3.connect(a + "/conversations/conv-1.db")
c.executescript("create table trajectory_meta(trajectory_id text); create table steps(idx integer primary key, step_payload blob); create table gen_metadata(idx integer primary key, data blob)")
c.execute("insert into steps values(0,?)", (b"\x0a" + bytes([len(v)]) + v,)); c.commit(); c.close()
c = sqlite3.connect(a + "/conversation_summaries.db")
c.execute("create table conversation_summaries(conversation_id text primary key, preview text)")
c.execute("insert into conversation_summaries values('conv-1',?)", (v.decode(),)); c.commit(); c.close()
open(a + "/jetbox_summaries_proto.pb", "wb").write(b"\x0a" + bytes([len(v)]) + v)
PYEOF
  printf 'KEY=%s\n' "$V1" > "$b/tasks/task-4.log"
  printf '{"m":"%s"}' "$V1" > "$b/messages/x.json"
  find "$a" -type f -exec touch -d '10 minutes ago' {} +
  "$RS" --sweep
  if grep -rqa "$V1" "$a"; then false; fi
  [ "$(grep -c 'hit .*session=conv-1' "$STATE/log")" -eq 3 ]
  grep -q 'deferred=0' "$STATE/log"
}

@test "sweep: an agy artifact edited in place before its clean tail is rescanned" {
  local f="$HOME/.gemini/antigravity-cli/brain/conv-1/plan.md"; mkdir -p "$(dirname "$f")"
  { printf '%s\n' "${V1//?/a}"; head -c 9000 /dev/zero | tr '\0' 'b' | fold -w 80; echo; } > "$f"; old "$f"
  "$RS" --sweep
  python3 -c 'import sys; f=open(sys.argv[1],"r+b"); f.write(sys.argv[2].encode())' "$f" "$V1"
  "$RS" --now "$f"
  if grep -q "$V1" "$f"; then false; fi
}

@test "sweep: a search index is rebuilt on a full rescan and after a deferral, then left alone" {
  local f="$HOME/.gemini/antigravity-cli/conversation_summaries.db"; mkdir -p "$(dirname "$f")"
  stale() {
    python3 - "$f" "$V1" <<'PYEOF'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("create table if not exists conversation_summaries(conversation_id text primary key, preview text)")
c.execute("create virtual table if not exists conversations_fts using fts5(conversation_id unindexed, title)")
c.execute("insert into conversations_fts values('a', ?)", (sys.argv[2],)); c.commit()
c.execute("update conversations_fts set title='plain'"); c.commit()
PYEOF
  }
  stale; old "$f"; grep -qa "$V1" "$f"
  "$RS" --sweep
  if grep -qa "$V1" "$f"; then false; fi
  stale; "$RS" --sweep
  grep -qxF "$f" "$STATE/deferred"
  old "$f"; "$RS" --sweep
  if grep -qa "$V1" "$f"; then false; fi
  old "$f"; local before; before="$(stat -c '%Y' "$f")"
  "$RS" --sweep
  [ "$(stat -c '%Y' "$f")" = "$before" ]
}

@test "sweep: a full rescan that is cut off goes on from where it stopped" {
  local d="$HOME/.claude/projects/-p" i
  for i in 1 2 3 4 5 6; do printf '{"text":"clean %s"}\n' "$i" > "$d/s$i.jsonl"; old "$d/s$i.jsonl"; done
  "$RS" --sweep
  # An old file that now holds a value, behind the stamp, reached last.
  printf '{"text":"%s"}\n' "$V1" > "$d/s6.jsonl"; old "$d/s6.jsonl"
  echo stale > "$(ls "$STATE"/rules.fp.* | head -1)"
  cp "$STATE/stamp" "$TMPDIR/ref"; touch -r "$STATE/stamp" "$TMPDIR/ref"
  # Cut off: the process dies inside the rewrite of the dirty file.
  printf '#!/bin/bash\nkill -9 "$PPID"\n' > "$HOME/die"; chmod +x "$HOME/die"
  run env REDACT_SESSIONS_RACE_HOOK="$HOME/die" "$RS" --sweep
  [ "$status" -ne 0 ]
  [ "$(stat -c '%Y' "$STATE/stamp")" = "$(stat -c '%Y' "$TMPDIR/ref")" ]
  [ "$(wc -l < "$(ls "$STATE"/rescan.*)")" -eq 6 ]
  # A file changed since it was handled is looked at again.
  printf '{"text":"%s"}\n' "$V2" >> "$d/s1.jsonl"; old "$d/s1.jsonl"
  "$RS" --sweep
  tail -n 1 "$STATE/log" | grep -q 'inspected=2 done=2 deferred=0 resumed=4'
  if grep -rqF -e "$V1" -e "$V2" "$d"; then false; fi
  run ls "$STATE"/rescan.*
  [ "$status" -ne 0 ]
  local before; before="$(grep -c 'full rescan' "$STATE/log")"
  "$RS" --sweep
  [ "$(grep -c 'full rescan' "$STATE/log")" -eq "$before" ]
}
