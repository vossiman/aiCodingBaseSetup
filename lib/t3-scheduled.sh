# The updater's t3 step (spec: Automatic update, Eligibility). Prints one
# line: result <state> <reason> <version|-> <detail|->. Everything else goes
# to stderr, which the updater appends to its t3 log.

# The same pass began with a boot start (_sync_t3_boot). Giving up on it would
# cost the update a whole interval, so a start in progress is waited out.
t3_scheduled_lock() {
  t3_control_lock && return 0
  case "$(cat "$T3_STATE/control.holder" 2>/dev/null)" in
    *" t3-start "*) t3_say "waiting for a start in progress"; t3_control_lock "$T3_START_WAIT" ;;
    *) return 1 ;;
  esac
}

# Days the selected version has waited for a quiet hour. The marker names the
# version the count began on, so a switch by any path starts a new one.
t3_idle_wait_days() {
  local f="$T3_STATE/idle-wait.json" now since
  now=$(date +%s)
  [ "$(t3_json_get "$f" .base)" = "$1" ] \
    || t3_write_file "$f" "$(jq -cn --arg b "$1" --argjson s "$now" '{base: $b, since: $s}')"
  since=$(t3_json_get "$f" .since)
  [[ "$since" =~ ^[0-9]+$ ]] || since=$now
  echo $(( (now - since) / 86400 ))
}

t3_cmd_scheduled() {
  local cur latest days
  t3_env
  [ -f "$T3_STATE/enabled" ] || { echo "result current t3_not_enabled - -"; return 0; }
  t3_scheduled_lock || { echo "result blocked t3_lock_busy - control-lock-held"; return 1; }
  t3_recover_if_needed
  t3_set_up || { echo "result blocked t3_not_set_up - -"; return 1; }
  t3_projects_restore
  cur=$(t3_selected_version)
  if [ "$(t3_mode)" = held ]; then echo "result current t3_held $cur -"; return 0; fi
  latest=$(t3_latest) || { echo "result blocked t3_npm_unavailable $cur -"; return 1; }
  if ! t3_version_lt "$cur" "$latest"; then echo "result current t3_current $cur -"; return 0; fi
  t3_install "$latest" || { echo "result failed t3_install_failed $latest npm-install-failed"; return 1; }
  t3_auto_on || { echo "result blocked t3_auto_off $cur available=$latest"; return 1; }
  if ! t3_running; then
    t3_write_file "$T3_STATE/pending.json" "$(jq -cn --arg c "$latest" --arg b "$cur" '{candidate: $c, base: $b}')"
    echo "result current t3_candidate_pending $cur candidate=$latest"
    return 0
  fi
  if ! t3_idle_full; then
    days=$(t3_idle_wait_days "$cur")
    if [ "$days" -ge "$T3_IDLE_WAIT_DAYS" ]; then
      echo "result blocked t3_idle_wait_long $cur waited=${days}d $T3_BUSY"
    else
      echo "result blocked t3_idle_wait $cur $T3_BUSY"
    fi
    return 1
  fi
  if t3_switch "$latest" latest scheduled; then echo "result updated t3_switched $latest -"; return 0; fi
  echo "result failed t3_switch_failed $latest $(t3_json_get "$T3_STATE/last-result.json" .detail)"
  return 1
}
