# Progress for slow pure operations. Sourced by runtime/updater libraries.
# Run external commands or read-only functions here: the operation executes in
# a subshell, so callers needing shell-state mutations must call them directly.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ui.sh"

_aicoding_progress_session() {
  local stat
  stat=$(<"/proc/$BASHPID/stat") 2>/dev/null || return 1
  stat=${stat##*) }
  set -- $stat
  printf '%s' "$4"
}

# Validated decimal seconds to integer milliseconds, without a subprocess.
_aicoding_progress_seconds_to_ms() {
  local v=$1 whole frac
  whole=${v%%.*}
  if [ "$whole" = "$v" ]; then
    frac=000
  else
    frac=${v#*.}000
    frac=${frac:0:3}
  fi
  printf '%s' $((10#$whole * 1000 + 10#$frac))
}

# Wall clock in milliseconds. EPOCHREALTIME may use a comma decimal separator.
_aicoding_progress_now_ms() {
  local t=${EPOCHREALTIME-} whole frac
  if [ -n "$t" ]; then
    t=${t/,/.}
    whole=${t%%.*}
    frac=${t#*.}
    [ "$frac" = "$t" ] && frac=0
    frac=${frac}000
    frac=${frac:0:3}
    printf '%s' $((10#$whole * 1000 + 10#$frac))
    return
  fi
  printf '%s' $((SECONDS * 1000))
}

# Record the current stdout as the destination for routine progress. It is
# kept by owner and identity, never as an open descriptor: an inherited one
# would hold devpod's output pipe open in every daemon started later, and
# devpod waits for that pipe to close. Detached workers (another session)
# ignore it.
aicoding_progress_log_here() {
  AICODING_LOG_PID=$BASHPID
  AICODING_LOG_TARGET=$(readlink "/proc/$AICODING_LOG_PID/fd/1" 2>/dev/null) || AICODING_LOG_TARGET=
  AICODING_LOG_SESSION=$(_aicoding_progress_session) || AICODING_LOG_SESSION=
  export AICODING_LOG_PID AICODING_LOG_TARGET AICODING_LOG_SESSION
}

# While a command's stdout is redirected, bash keeps the original in a saved
# descriptor, so look for the target among all of the owner's descriptors.
_aicoding_progress_log_path() {
  [ -n "${AICODING_LOG_PID:-}" ] && [ -n "${AICODING_LOG_TARGET:-}" ] || return 1
  [ "$(_aicoding_progress_session)" = "${AICODING_LOG_SESSION:-}" ] || return 1
  local fd
  for fd in "/proc/$AICODING_LOG_PID/fd/1" "/proc/$AICODING_LOG_PID/fd/"*; do
    if [ "$(readlink "$fd" 2>/dev/null)" = "$AICODING_LOG_TARGET" ]; then
      printf '%s' "$fd"
      return 0
    fi
  done
  return 1
}

_aicoding_progress_log_valid() { _aicoding_progress_log_path >/dev/null; }

# Routine progress goes to the recorded log, else stderr so a step's stdout
# result stays clean. devpod tags every stderr line as a warning; failures
# still belong there.
aicoding_progress_log() {
  local path
  if path=$(_aicoding_progress_log_path) && { printf '%s\n' "$*" >>"$path"; } 2>/dev/null; then
    return 0
  fi
  printf '%s\n' "$*" >&2
}

aicoding_progress_run() {
  # Section titles are parent-shell state; print a pending one before the
  # subshell starts, or the subshell would print it and the parent again.
  if aicoding_ui_active && [ -z "${AICODING_UI_SPINNING:-}" ]; then _aicoding_ui_flush_section; fi
  _aicoding_progress_run_impl "$@"
}

_aicoding_progress_run_impl() (
  local label=$1 owner=$BASHPID ticker operation= started=$SECONDS rc=0 interval
  local ui=plain ui_started display
  shift
  # On a terminal the outermost task owns one spinner line; nested tasks stay
  # silent so they cannot scribble over it.
  if aicoding_ui_active; then
    if [ -n "${AICODING_UI_SPINNING:-}" ]; then ui=nested; else ui=tty; fi
    export AICODING_UI_SPINNING=1
  fi
  display=${AICODING_UI_LABEL:-${label% (timeout *)}}
  ui_started=$(_aicoding_ui_now)
  interval=${AICODING_PROGRESS_INTERVAL:-30}
  [[ "$interval" =~ ^[0-9]+([.][0-9]+)?$ ]] && [[ ! "$interval" =~ ^0+([.]0+)?$ ]] || interval=30
  [ "$ui" = tty ] && interval=0.1
  # The ticker stays in this process group so a forced kill of the supervisor
  # also ends it. Stdout is discarded: progress goes to stderr or the recorded
  # log, and the spinner writes AICODING_UI_FD. The sleeper's stdio is closed
  # so a leftover sleep cannot pin the caller's pipes. Each sleep is at most
  # 0.1 s, so a stranded sleeper expires on its own; stop never signals a
  # sleeper PID that may already have been reused.
  if [ "$ui" = nested ]; then ticker=; else
  (
    # A ticker must never retain installer/update locks. Close its copies,
    # without flock -u (which would unlock the parent's open description).
    # The terminal UI descriptor is a tty dup, not a lock, so it stays.
    local fd target state sleeper= frame=0 interval_ms poll next_report now
    for target in /proc/$BASHPID/fd/*; do
      fd=${target##*/}
      [[ "$fd" =~ ^[0-9]+$ ]] && [ "$fd" -gt 2 ] || continue
      [ "$ui" = tty ] && [ "$fd" = "$AICODING_UI_FD" ] && continue
      eval "exec ${fd}>&-" 2>/dev/null || true
    done
    interval_ms=$(_aicoding_progress_seconds_to_ms "$interval")
    [ "$interval_ms" -ge 1 ] || interval_ms=1
    poll=0.1
    [ "$interval_ms" -lt 100 ] && poll=$interval
    next_report=$(( $(_aicoding_progress_now_ms) + interval_ms ))
    # TERM/INT/HUP only exit. EXIT reaps the live child once. A shared
    # handler would run again on exit and could signal a reused PID.
    trap 'trap "" TERM INT HUP; if [ -n "$sleeper" ]; then kill "$sleeper" 2>/dev/null || true; wait "$sleeper" 2>/dev/null || true; sleeper=; fi' EXIT
    trap 'exit 0' TERM INT HUP
    while kill -0 "$owner" 2>/dev/null; do
      sleep "$poll" >/dev/null 2>&1 </dev/null & sleeper=$!
      wait "$sleeper" || { sleeper=; exit 0; }
      sleeper=
      kill -0 "$owner" 2>/dev/null || exit 0
      if { read -r _ _ state _ <"/proc/$owner/stat"; } 2>/dev/null; then
        [ "$state" != Z ] || exit 0
      else
        exit 0
      fi
      now=$(_aicoding_progress_now_ms)
      if [ "$now" -ge "$next_report" ]; then
        next_report=$((now + interval_ms))
        if [ "$ui" = tty ]; then
          aicoding_ui_spin "$((frame++))" "$display" "${AICODING_UI_VERB:-}" "$ui_started"
        else
          aicoding_progress_log "INFO: $display still running ($((SECONDS - started))s)"
        fi
      fi
    done
  ) </dev/null >/dev/null &
  ticker=$!
  fi
  # A signal that reaches the ticker before it has reset its inherited handlers
  # is lost. It runs until this process is gone, so one signal and a wait could
  # block forever. Until the wait its PID cannot be reused.
  _aicoding_progress_stop_ticker() {
    local i state
    [ -n "$ticker" ] || return 0
    for ((i = 0; i < 100; i++)); do
      kill "$ticker" 2>/dev/null || break
      { read -r _ _ state _ <"/proc/$ticker/stat"; } 2>/dev/null || break
      [ "$state" != Z ] || break
      sleep 0.02
    done
    kill -KILL "$ticker" 2>/dev/null || true
    wait "$ticker" 2>/dev/null || true
    ticker=
  }
  trap _aicoding_progress_stop_ticker EXIT
  # Monitor mode gives this one background job its own process group, including
  # descendants of shell functions. Disable notifications immediately afterward.
  # This permits cancellation of the whole operation without signaling callers.
  _aicoding_progress_cancel() {
    local code=$1
    if [ -n "$operation" ]; then
      kill -TERM -- "-$operation" 2>/dev/null || true
      sleep 0.1
      kill -KILL -- "-$operation" 2>/dev/null || true
      wait "$operation" 2>/dev/null || true
    fi
    exit "$code"
  }
  trap '_aicoding_progress_cancel 143' TERM
  trap '_aicoding_progress_cancel 130' INT
  trap '_aicoding_progress_cancel 129' HUP
  # GNU timeout otherwise creates a nested process group that escapes the
  # supervisor. Within this pure-operation subshell it must keep our group.
  timeout() { command timeout --foreground "$@"; }
  set -m
  "$@" & operation=$!
  set +m
  wait "$operation" 2>/dev/null || rc=$?
  # A timed-out shell may leave grandchildren behind even after its direct
  # process exited; no background work belongs to a completed staging step.
  if [ "$rc" -ne 0 ]; then
    kill -TERM -- "-$operation" 2>/dev/null || true
    kill -KILL -- "-$operation" 2>/dev/null || true
  fi
  if [ "$ui" != plain ]; then
    _aicoding_progress_stop_ticker
    [ "$ui" = tty ] || exit "$rc"
    if [ -n "${AICODING_UI_DEFER_RESULT:-}" ]; then
      aicoding_ui_clear
    else
      case "$rc" in
        0) aicoding_ui_line ok "$display" "" "$(aicoding_ui_elapsed "$ui_started")" ;;
        124|137) aicoding_ui_line fail "$display" "timed out" "$(aicoding_ui_elapsed "$ui_started")" ;;
        *) aicoding_ui_line fail "$display" "failed (exit $rc)" "$(aicoding_ui_elapsed "$ui_started")" ;;
      esac
    fi
    exit "$rc"
  fi
  case "$rc" in
    0) aicoding_progress_log "  OK: $display ($((SECONDS - started))s)" ;;
    124|137) printf 'WARN: %s — timed out or terminated (%ss, exit %s)\n' "$label" "$((SECONDS - started))" "$rc" >&2 ;;
    *) printf 'WARN: %s — failed (%ss, exit %s)\n' "$label" "$((SECONDS - started))" "$rc" >&2 ;;
  esac
  exit "$rc"
)

# Preserve the vendor's original quiet-output contract while keeping the
# wrapper's progress on stderr. Never echo argv, environment or vendor output.
_aicoding_progress_capture() {
  local log=$1; shift
  "$@" >/dev/null 2>"$log"
}

_aicoding_progress_quiet_stderr() {
  "$@" 2>/dev/null
}
