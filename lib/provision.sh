# lib/provision.sh — machine-state provisioning shared by install.sh and
# aicoding-sync: MCP server registration, marketplace plugins, and the npm
# packages backing stdio MCPs. Interactive installs remain fail-open; sync
# aggregates known failures so it cannot stamp partial provisioning complete.
# Sourced (no shebang / set -e); matches lib/*.sh.

# Managed component lists (also used for unmanaged component detection).
MANAGED_MCPS=("firecrawl" "brave-search" "context7" "playwright" "kanban" "logfire" "memory-router")
MANAGED_PLUGINS=(
  "frontend-design@claude-plugins-official"
  "playwright@claude-plugins-official"
  "code-simplifier@claude-plugins-official"
  "claude-code-setup@claude-plugins-official"
  "pyright-lsp@claude-plugins-official"
  "context7@claude-plugins-official"
)

# Plugins we used to manage and now actively remove. The logfire plugin's
# bundled MCP server hardcodes the US-region URL with no way to repoint or
# individually disable it — useless against our EU-only Logfire account, and
# it nags "needs authentication" forever. The EU hosted MCP is registered at
# user scope in install_claude_mcps instead.
# skill-creator and code-review duplicate what Claude Code already ships:
# skill-creator syncs from claude.ai, and /code-review is built in.
# superpowers is retired by owner decision (2026-11-22); its Codex twin is
# removed in install_codex_plugins.
RETIRED_PLUGINS=(
  "superpowers@claude-plugins-official"
  "logfire@claude-plugins-official"
  "skill-creator@claude-plugins-official"
  "code-review@claude-plugins-official"
)

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/update-progress.sh"

# Logging fallbacks — install.sh defines colored variants; sync.sh doesn't,
# so plain-echo versions fill in. declare -F (not command -v) so a same-named
# binary on PATH (e.g. texinfo's `info`) can't satisfy the check.
declare -F info   >/dev/null || info()   { echo "INFO: $*"; }
declare -F ok     >/dev/null || ok()     { echo "  OK: $*"; }
declare -F warn   >/dev/null || warn()   { echo "WARN: $*"; }
declare -F header >/dev/null || header() { echo "=== $* ==="; }
declare -F err    >/dev/null || err()    { echo "ERROR: $*"; }

# Step progress belongs with the log lines above, on stdout.
_aicoding_progress_log_valid || aicoding_progress_log_here

# Installers remain fail-open for people running install.sh. Unattended sync
# needs truthful aggregate status, so known failures propagate in that mode.
_provision_soft_failure() {
  [ -z "${AICODING_SYNC_MODE:-}" ] \
    && [ "${AICODING_PERSISTENT_ENROLLMENT:-0}" != 1 ] \
    && [ "${_AICODING_PROVISION_GUARDED:-0}" != 1 ]
}

# Record an unavailable capability without turning a healthy enrollment into
# a failed install. Scheduled sync handles status 3 as a completed deferral.
_provision_deferred() {
  _AICODING_PREPARATION_DEFERRED=1
  [ -z "${AICODING_SYNC_MODE:-}" ] && return 0
  return 3
}

# Scheduled calls are closed-stdin and bounded. Interactive install.sh keeps
# the upstream command behavior because a person can answer its prompts.
_provision_run() {
  if [ -n "${AICODING_SYNC_MODE:-}" ]; then
    # -k: a claude process wedged on exit can ignore SIGTERM forever.
    timeout -k "${AICODING_PROVISION_KILL_AFTER:-10}" "${AICODING_PROVISION_TIMEOUT:-120}" "$@" </dev/null
  else
    "$@"
  fi
}

# One status line per task, via the shared progress engine: on a terminal a
# spinner with a live timer, then the result; in logs, the command up front so
# a stall names itself. Output goes to a file, never a pipe, so a leftover
# child holding the pipe open cannot block the reader.
_provision_task() {
  local label=$1 verb=$2 out rc=0; shift 2
  _PROVISION_TASK_LABEL=$label _PROVISION_TASK_START=$(_aicoding_ui_now)
  _PROVISION_TASK_LAST= _PROVISION_TASK_REASON= _PROVISION_TASK_TIMED_OUT=
  out=$(mktemp) || return 1
  if aicoding_ui_active; then
    AICODING_UI_LABEL=$label AICODING_UI_VERB="$verb…" AICODING_UI_DEFER_RESULT=1 \
      aicoding_progress_run "$label: $*" _provision_run "$@" >"$out" 2>&1 || rc=$?
  else
    printf '  … %s: %s\n' "$label" "$*"
    _provision_run "$@" >"$out" 2>&1 || rc=$?
  fi
  _PROVISION_TASK_LAST=$(sed 's/\x1b\[[0-9;]*[A-Za-z]//g; s/.*\r//' "$out" | grep -v '^[[:space:]]*$' | tail -n 1)
  rm -f "$out"
  case "$rc" in
    0) ;;
    124|137) _PROVISION_TASK_TIMED_OUT=1
      _PROVISION_TASK_REASON="$3 timed out after ${AICODING_PROVISION_TIMEOUT:-120}s" ;;
    *) _PROVISION_TASK_REASON="${_PROVISION_TASK_LAST:-exit $rc}" ;;
  esac
  return "$rc"
}

# Print the result line for the last task: ok | skip | fail, then a note.
_provision_task_done() {
  local state=$1 note=$2 took mark
  took=$(aicoding_ui_elapsed "$_PROVISION_TASK_START")
  if aicoding_ui_active; then
    aicoding_ui_line "$state" "$_PROVISION_TASK_LABEL" "$note" "$took"
    return 0
  fi
  case "$state" in ok) mark='✔' ;; skip) mark='·' ;; *) mark='✖' ;; esac
  printf '  %s %-24s %s %s\n' "$mark" "$_PROVISION_TASK_LABEL" "$note" "$took"
}

_provision_record_blocked() {
  _AICODING_PREPARATION_DEFERRED=1
  command -v aicoding_result_record >/dev/null 2>&1 \
    && aicoding_result_record "$1" blocked "" "$2" || true
}

_provision_report_component_attempt() {
  local component=$1 reason= receipt=${AICODING_COMPONENT_LAST_RESULT:-}
  case "$receipt" in
    "$component"|"mcp-registration-claude-${component#mcp-}")
      reason=$(jq -r --arg component "$receipt" '.components[$component]
        | select(.state == "failed" or .state == "blocked" or .state == "conflict")
        | .reason // empty' "$AICODING_RESULTS_FILE" 2>/dev/null) || reason=
      ;;
  esac
  # Receipts are metadata, but do not echo arbitrary content from a damaged
  # or user-edited file into installer output.
  [[ "$reason" =~ ^[a-z0-9_]+$ ]] || reason=update_not_verified
  warn "$component: $reason"
}

_provision_tool_blocked() {
  _AICODING_GUARDED_PROVISION_DEFERRED=1
  _provision_record_blocked "$@"
  return 3
}

# Recover old scheduler-held writer locks before the installer takes its own.
# A worker still finishing a pass is a deferral, never an installer abort.
_provision_recover_scheduler_locks() {
  [ "${AICODINGSETUP_SKIP_NETWORK:-0}" != 1 ] || return 0
  if ! declare -F _aicoding_auto_recover_shared_lock_worker >/dev/null 2>&1; then
    . "$SCRIPT_DIR/lib/auto-update.sh" || return 1
  fi
  local recovery_rc=0
  _aicoding_auto_recover_shared_lock_worker || recovery_rc=$?
  if [ "$recovery_rc" -ne 0 ] && [ "$recovery_rc" -ne 4 ]; then
    _AICODING_PREPARATION_DEFERRED=1
    warn "Legacy updater recovery deferred; shared configuration may remain busy"
  fi
  return 0
}

_provision_ensure_update_components() {
  local root=${SCRIPT_DIR:-${BLUEPRINT_ROOT:-}}
  # Shell functions do not survive the installer exec; adapters need their
  # selector dependency even when another caller already sourced them.
  if ! declare -F aicoding_select_ci_sha >/dev/null 2>&1; then
    [ -n "$root" ] && [ -f "$root/lib/ci-selector.sh" ] || return 1
    . "$root/lib/ci-selector.sh" || return 1
  fi
  declare -F aicoding_update_component >/dev/null 2>&1 && return 0
  [ -n "$root" ] && [ -f "$root/lib/update-results.sh" ] && [ -f "$root/lib/update-components.sh" ] || return 1
  . "$root/lib/update-results.sh"
  . "$root/lib/update-components.sh"
}

_provision_reconcile_exact_mcp() {
  local name=$1 component=$2 launcher=$3; shift 3
  _provision_ensure_update_components || return 1
  local version state require_receipt=${AICODING_REQUIRE_UPDATE_RECEIPT:-0}
  if [ -n "${AICODING_SYNC_MODE:-}" ] \
      || [ "${AICODING_PERSISTENT_ENROLLMENT:-0}" = 1 ]; then
    require_receipt=1
  fi
  [ -f "$AICODING_RESULTS_FILE" ] || { _provision_record_blocked "$component" exact_package_not_staged; return 3; }
  state=$(jq -r --arg c "$component" '.components[$c].state // empty' "$AICODING_RESULTS_FILE" 2>/dev/null)
  version=$(jq -r --arg c "$component" '.components[$c].successful_version // .components[$c].target_version // empty' "$AICODING_RESULTS_FILE" 2>/dev/null)
  case "$state" in
    current|updated) ;;
    # The package's own record says why staging failed; do not replace it.
    failed|blocked|conflict) _AICODING_PREPARATION_DEFERRED=1; AICODING_COMPONENT_LAST_RESULT=$component; return 3 ;;
    *) _provision_record_blocked "$component" exact_package_not_staged; return 3 ;;
  esac
  local registration_rc=0
  AICODING_COMPONENT_ATTEMPT_DISPOSITION=
  AICODING_COMPONENT_LAST_RESULT=
  AICODING_REQUIRE_UPDATE_RECEIPT=$require_receipt \
    _aicoding_reconcile_claude_mcp_registration "$name" "$component" "$version" "$launcher" "$@" \
    || registration_rc=$?
  [ "$registration_rc" -eq 0 ] && return 0
  _aicoding_component_attempt_deferred "$component" && return 3
  return 1
}

_provision_reconcile_selected_exact_mcp() {
  local name=$1
  if [ -n "${AICODING_SYNC_MODE:-}" ]; then
    _provision_ensure_update_components || return 1
    _aicoding_claude_mcp_selected "$name" || return 0
  fi
  _provision_reconcile_exact_mcp "$@"
}

# Stage all exact MCP packages without running the broader installer. C calls
# this before first config deployment; --register-claude additionally creates
# or migrates the user-scope Claude registrations and their separate receipts.
aicoding_prepare_exact_mcps() {
  local register_claude=0 component component_rc rc=0
  local require_receipt=${AICODING_REQUIRE_UPDATE_RECEIPT:-0}
  local AICODING_REQUIRE_UPDATE_RECEIPT=$require_receipt
  case "${1:-}" in
    '') ;;
    --register-claude) register_claude=1; shift ;;
    *) return 2 ;;
  esac
  [ "$#" -eq 0 ] || return 2
  if [ "$register_claude" -eq 1 ] \
      && { [ -n "${AICODING_SYNC_MODE:-}" ] \
        || [ "${AICODING_PERSISTENT_ENROLLMENT:-0}" = 1 ]; }; then
    AICODING_REQUIRE_UPDATE_RECEIPT=1
  fi
  _provision_ensure_update_components || {
    command -v aicoding_result_record >/dev/null 2>&1 \
      && aicoding_result_record mcp-context7 failed "" staged_updater_unavailable || true
    command -v aicoding_result_record >/dev/null 2>&1 \
      && aicoding_result_record mcp-playwright failed "" staged_updater_unavailable || true
    return 1
  }
  if [ "${AICODINGSETUP_SKIP_NETWORK:-0}" = 1 ]; then
    if ! _aicoding_active_npm_entry_valid mcp-context7 context7-mcp @upstash/context7-mcp; then
      _provision_record_blocked mcp-context7 offline_exact_package_not_ready
      _AICODING_PREPARATION_DEFERRED=1
    fi
    if ! _aicoding_active_npm_entry_valid mcp-playwright playwright-mcp @playwright/mcp; then
      _provision_record_blocked mcp-playwright offline_exact_package_not_ready
      _AICODING_PREPARATION_DEFERRED=1
    fi
    return 0
  fi
  for component in mcp-context7 mcp-playwright; do
    component_rc=0
    AICODING_COMPONENT_ATTEMPT_DISPOSITION=
    AICODING_COMPONENT_LAST_RESULT=
    if [ "$register_claude" -eq 1 ]; then
      AICODING_MCP_REGISTRATION_FORCE=1 aicoding_update_component "$component" || component_rc=$?
    else
      AICODING_MCP_REGISTRATION_DISABLE=1 aicoding_update_component "$component" || component_rc=$?
    fi
    if [ "$component_rc" -ne 0 ]; then
      _provision_report_component_attempt "$component"
      if _aicoding_component_attempt_deferred "$component"; then
        _AICODING_PREPARATION_DEFERRED=1
      else
        rc=1
      fi
    fi
  done
  return "$rc"
}

# Establish real update receipts for installed harnesses whose managed config
# is capability-dependent, including Cursor’s exact vendor archive.
aicoding_prepare_installed_config_tools() {
  _provision_ensure_update_components || return 1
  local component component_rc rc=0
  while IFS= read -r component; do
    case "$component" in claude|codex|opencode|pi|cursor|antigravity)
      component_rc=0
      AICODING_COMPONENT_ATTEMPT_DISPOSITION=
      AICODING_COMPONENT_LAST_RESULT=
      aicoding_update_component "$component" || component_rc=$?
      if [ "$component_rc" -ne 0 ]; then
        _provision_report_component_attempt "$component"
        if _aicoding_component_attempt_deferred "$component"; then
          _AICODING_PREPARATION_DEFERRED=1
        else
          rc=1
        fi
      fi
      ;;
    esac
  done < <(aicoding_installed_components)
  return "$rc"
}

# Provisioning mutates tool-owned user state, so scheduled calls re-check the
# tool receipt, local capability, and any shared-root inventory even when no
# managed config file happened to be actionable in this pass.
_provision_tool_ready() {
  local component=$1 command_name=$2 minimum=${3:-} root=${4:-}
  local version classification_rc=2 enforce=0
  _provision_ensure_update_components || return 1
  if aicoding_config_shared_root "$root" >/dev/null; then
    classification_rc=0
  else
    classification_rc=$?
  fi
  if [ -n "${AICODING_SYNC_MODE:-}" ] \
      || [ "${AICODING_PERSISTENT_ENROLLMENT:-0}" = 1 ] \
      || [ "$classification_rc" -ne 1 ]; then
    enforce=1
  fi
  [ "$enforce" -eq 1 ] || return 0
  AICODING_REQUIRE_UPDATE_RECEIPT=1
  if [ "$classification_rc" -ne 1 ]; then
    _AICODING_PROVISION_GUARDED=1
    if [ "${_AICODING_INSTALL_SHARED_LOCKS_READY:-}" = 0 ] \
        || { [ "${_AICODING_INSTALL_SHARED_LOCKS_READY:-}" != 1 ] \
          && ! aicoding_shared_locks_acquire "$root/.aicoding-provision"; }; then
      _provision_tool_blocked "provision-$component" "${component}_shared_config_busy"
      return $?
    fi
  fi
  AICODING_REQUIRE_UPDATE_RECEIPT=1 _aicoding_update_receipt_allows "$component" \
    || { _provision_tool_blocked "provision-$component" "${component}_update_not_verified"; return $?; }
  _aicoding_command_is_linux "$command_name" || { _provision_tool_blocked "provision-$component" "${component}_not_installed"; return $?; }
  version=$(_aicoding_version_from_command "$command_name") || true
  [ -n "$version" ] || { _provision_tool_blocked "provision-$component" "${component}_version_unavailable"; return $?; }
  [ -z "$minimum" ] || _aicoding_version_at_least "$version" "$minimum" \
    || { _provision_tool_blocked "provision-$component" "${component}_runtime_incompatible"; return $?; }
  # Otherwise a block from an earlier pass outlives the condition behind it.
  command -v aicoding_result_record >/dev/null 2>&1 \
    && aicoding_result_record "provision-$component" current "$version" verified "$version" || true
}

# --- MCP npm packages ---
# Install MCP server binaries that aren't run via npx
install_mcp_packages() {
  header "MCP npm packages"

  if [ -n "${AICODING_SYNC_MODE:-}" ]; then
    info "Installed MCP packages are reconciled by the staged component updater"
    return 0
  fi

  [ "${AICODINGSETUP_SKIP_NETWORK:-0}" != 1 ] || return 0
  if _provision_ensure_update_components; then
    local component component_rc rc=0
    for component in mcp-firecrawl mcp-brave; do
      component_rc=0
      AICODING_COMPONENT_ATTEMPT_DISPOSITION=
      AICODING_COMPONENT_LAST_RESULT=
      aicoding_update_component "$component" || component_rc=$?
      if [ "$component_rc" -ne 0 ]; then
        _provision_report_component_attempt "$component"
        if _aicoding_component_attempt_deferred "$component"; then
          _AICODING_PREPARATION_DEFERRED=1
        else
          rc=1
        fi
      fi
    done
    aicoding_prepare_exact_mcps || rc=1
    [ "$rc" -eq 0 ] || { _provision_soft_failure; return $?; }
    return 0
  fi
  warn "Staged MCP updater unavailable; global package replacement was not attempted"
  _provision_soft_failure; return $?
}

# Per-server fingerprint of the extra `claude mcp add` args (headers). The
# CLI can't read headers back, so this sha256 (non-secret) is the only way to
# notice a rotated/missing credential at an unchanged URL and re-register.
: "${AICODING_MCP_STATE:=$HOME/.local/state/aicoding/mcp-fingerprints}"

# ensure_http_mcp <name> <url> [extra `claude mcp add` args...] — register an
# HTTP MCP at user scope, healing drift: `claude mcp add` refuses to touch
# an existing name, so a server whose URL moved (e.g. memory-router
# localhost→vossisrv, #85) or whose token rotated would otherwise stay stale
# forever with this function reporting success. Compare the registered URL
# and the stored args fingerprint first; remove + re-add on mismatch, and
# verify the re-add actually landed by reading the URL back — a swallowed
# remove failure must surface as WARN, not "already configured" (#91 review).
ensure_http_mcp() {
  local name="$1" url="$2"; shift 2
  local fp=""
  (( $# )) && fp="$(printf '%s\n' "$@" | sha256sum | awk '{print $1}')"
  local fp_file="$AICODING_MCP_STATE/$name.sha256" stored=""
  [[ -f "$fp_file" ]] && stored="$(cat "$fp_file" 2>/dev/null)" || true
  # `|| true`: a failing `claude mcp get` (server missing, CLI broken) must
  # stay fail-open under install.sh's set -e/pipefail — empty means "not
  # registered", and the add path below reports any real trouble.
  local current
  current="$(_provision_run claude mcp get "$name" 2>/dev/null | sed -n 's/^ *URL: //p' | head -n1)" || true
  if [[ -n "$current" ]]; then
    if [[ "$current" == "$url" && "$stored" == "$fp" ]]; then
      ok "$name MCP already configured"
      return
    fi
    if [[ "$current" != "$url" ]]; then
      info "$name MCP URL drifted ($current -> $url) — re-registering"
    else
      info "$name MCP connection args changed — re-registering"
    fi
    if ! _provision_run claude mcp remove -s user "$name" 2>/dev/null; then
      warn "$name MCP: failed to remove stale registration — still at $current"
      _provision_soft_failure; return $?
    fi
  fi
  if _provision_run claude mcp add --transport http -s user "$name" "$url" "$@" 2>/dev/null; then
    # Read back and verify: an add that "succeeded" against a lingering old
    # registration would otherwise report a config that isn't there.
    local after
    after="$(_provision_run claude mcp get "$name" 2>/dev/null | sed -n 's/^ *URL: //p' | head -n1)" || true
    if [[ "$after" == "$url" ]]; then
      mkdir -p "$AICODING_MCP_STATE" 2>/dev/null || true
      printf '%s\n' "$fp" > "$fp_file" 2>/dev/null || true
      ok "$name MCP configured"
    else
      warn "$name MCP: registration did not verify (URL is '${after:-none}', wanted $url)"
      _provision_soft_failure; return $?
    fi
  else
    warn "$name MCP may need manual setup"
    _provision_soft_failure; return $?
  fi
}

# ensure_stdio_env_mcp <name> <env var> <command>: register a stdio MCP whose
# key `claude mcp add -e` copies into ~/.claude.json. The add refuses an
# existing name, so a rotated key would stay stale forever; compare a sha256
# of the key (same store as ensure_http_mcp) and re-register when it changes.
#
# A registration this setup did not write is left alone, so the key from the
# secrets file never reaches it. The blocked record is what shows that in
# aicoding-status; the warning alone only reaches the log.
ensure_stdio_env_mcp() {
  local record="mcp-registration-claude-$1" rc=0 _PROVISION_MCP_FOREIGN=""
  _provision_stdio_env_mcp "$@" || rc=$?
  _provision_ensure_update_components >/dev/null 2>&1 || true
  if [ "$rc" -eq 4 ]; then
    command -v aicoding_result_record >/dev/null 2>&1 \
      && aicoding_result_record "$record" blocked "" foreign_mcp_registration "" "$_PROVISION_MCP_FOREIGN" || true
    return 0
  fi
  # A user entry hidden behind a local or project one cannot be inspected, so
  # nothing is known about it: keep whatever the last readable pass recorded.
  [ "$rc" -ne 5 ] || return 0
  command -v aicoding_result_forget >/dev/null 2>&1 && aicoding_result_forget "$record" || true
  return "$rc"
}

# Returns 4 when a user registration it does not own holds the name, and 5
# when a shadowing entry keeps it from reading the user registration.
_provision_stdio_env_mcp() {
  local name="$1" var="$2" command="$3"
  local fix="if its key is rejected: claude mcp remove -s user $name, then aicoding-sync --yes"
  local value="${!var:-}"
  if [[ -z "$value" ]]; then
    warn "Skipping $name MCP — no API key"
    return 0
  fi
  local fp fp_file="$AICODING_MCP_STATE/$name.sha256" stored=""
  fp="$(printf '%s\n' "$var=$value" "$command" | sha256sum | awk '{print $1}')"
  [[ -f "$fp_file" ]] && stored="$(cat "$fp_file" 2>/dev/null)" || true
  # Unscoped `mcp get` also finds local/project entries; only a user-scope
  # entry with our command and no extra env vars is ours to replace. Only
  # variable names are parsed, never values.
  local details scope cmd env_names args
  details="$(_provision_run claude mcp get "$name" 2>/dev/null)" || details=""
  scope="$(printf '%s\n' "$details" | sed -n 's/^[[:space:]]*Scope:[[:space:]]*//p' | head -n1)"
  cmd="$(printf '%s\n' "$details" | sed -n 's/^[[:space:]]*Command:[[:space:]]*//p' | head -n1)"
  args="$(printf '%s\n' "$details" | sed -n 's/^[[:space:]]*Args:[[:space:]]*//p' | head -n1)"
  env_names="$(printf '%s\n' "$details" | sed -n 's/^[[:space:]]\{4,\}\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' | sort -u | tr '\n' ' ')"
  if [[ "$scope" == "User config"* ]]; then
    case "$cmd" in
      "$command"|"$HOME/.local/bin/$command") ;;
      *) warn "$name MCP: a user registration ($cmd) holds the name; left unchanged"
         _PROVISION_MCP_FOREIGN="command $cmd; $fix"
         return 4 ;;
    esac
    if [[ -n "$args" ]]; then
      warn "$name MCP: the user registration has custom args; left unchanged"
      _PROVISION_MCP_FOREIGN="custom args; $fix"
      return 4
    fi
    if [[ -n "$env_names" && "$env_names" != "$var " ]]; then
      warn "$name MCP: the user registration sets extra variables (${env_names% }); left unchanged"
      _PROVISION_MCP_FOREIGN="extra variables ${env_names% }; $fix"
      return 4
    fi
    if [[ "$stored" == "$fp" ]]; then
      ok "$name MCP already configured"
      return 0
    fi
    info "$name MCP key changed, re-registering"
    if ! _provision_run claude mcp remove -s user "$name" >/dev/null 2>&1; then
      warn "$name MCP: failed to remove stale registration"
      return 1
    fi
  fi
  # The add's exit status is the check: a read-back would see a shadowing
  # local entry instead of the user one. Its stderr can echo the key, so it is
  # only matched, never printed.
  local add_err
  if add_err="$(_provision_run claude mcp add "$name" -s user -e "$var=$value" -- "$command" 2>&1 >/dev/null)"; then
    mkdir -p "$AICODING_MCP_STATE" 2>/dev/null || true
    printf '%s\n' "$fp" > "$fp_file" 2>/dev/null || true
    ok "$name MCP configured"
  elif [[ "${add_err,,}" == *"already exists"* && -n "$scope" && "$scope" != "User config"* ]]; then
    # Only a seen local/project entry explains the duplicate; an unreadable get proves nothing.
    warn "$name MCP: a user entry exists behind a shadowing entry and cannot be inspected; left unchanged"
    return 5
  else
    warn "$name MCP may need manual setup"
    return 1
  fi
}

# Remove the user-scope stdio registration this blueprint used to create for
# the local kanban-mcp launcher, so the hosted HTTP entry can take the name.
# Any other stdio command under that name is user configuration: leave it and
# fail, rather than replace something we did not write.
_provision_retire_stdio_kanban() {
  local current command_line
  current=$(_provision_run claude mcp get kanban 2>/dev/null) || current=""
  command_line=$(printf '%s\n' "$current" | sed -n 's/^[[:space:]]*Command:[[:space:]]*//p' | head -n1)
  [ -n "$command_line" ] || return 0
  case "$command_line" in
    kanban-mcp|"$HOME/.local/bin/kanban-mcp") ;;
    *) warn "kanban MCP: a user stdio registration ($command_line) holds the name; left unchanged"
       return 1 ;;
  esac
  if _provision_run claude mcp remove -s user kanban >/dev/null 2>&1; then
    rm -f "$AICODING_MCP_STATE/kanban.sha256" 2>/dev/null || true
    info "kanban MCP: retired the local stdio registration"
    return 0
  fi
  warn "kanban MCP: failed to remove the local stdio registration"
  return 1
}

# The local kanban-mcp install is gone (the board serves only its hosted MCP).
# Remove what earlier syncs left: the launcher only when it is ours, its
# releases, and its update receipt. Missing pieces are fine; nothing here fails.
_provision_remove_local_kanban_mcp() {
  local launcher="$HOME/.local/bin/kanban-mcp" data="${AICODING_DATA_DIR:-$HOME/.local/share/aicoding}"
  local state="${AICODING_STATE_DIR:-$HOME/.local/state/aicoding}" removed=0 path
  if [ -f "$launcher" ] && grep -qxF '# Managed by aicoding immutable runtime.' "$launcher" 2>/dev/null; then
    rm -f -- "$launcher" 2>/dev/null && removed=1
  fi
  for path in "$data/versions/mcp-kanban" "$data/current/mcp-kanban" "$data/previous/mcp-kanban" \
      "$state/locks/mcp-kanban.lock" "$state/diagnostics/mcp-kanban-uv.log"; do
    if [ -e "$path" ] || [ -L "$path" ]; then
      rm -rf -- "$path" 2>/dev/null && removed=1
    fi
  done
  _provision_ensure_update_components >/dev/null 2>&1 || true
  command -v aicoding_result_forget >/dev/null 2>&1 && aicoding_result_forget mcp-kanban || true
  [ "$removed" -eq 0 ] || info "kanban MCP: removed the retired local kanban-mcp install"
  return 0
}

# Without KANBAN_TOKEN, a hosted registration left from an earlier sync would
# keep a revoked bearer in ~/.claude.json; remove it along with its fingerprint.
_provision_remove_hosted_kanban() {
  local current
  current=$(_provision_run claude mcp get kanban 2>/dev/null | sed -n 's/^ *URL: //p' | head -n1) || true
  [ "$current" = "https://kanban.dataprospectors.at/mcp" ] || return 0
  if _provision_run claude mcp remove -s user kanban >/dev/null 2>&1; then
    rm -f "$AICODING_MCP_STATE/kanban.sha256" 2>/dev/null || true
    info "kanban MCP: removed the hosted registration (KANBAN_TOKEN not set)"
    return 0
  fi
  warn "kanban MCP: failed to remove the hosted registration"
  return 1
}

# --- Claude Code MCPs ---
install_claude_mcps() {
  local inherited_receipt=${AICODING_REQUIRE_UPDATE_RECEIPT:-0}
  local AICODING_REQUIRE_UPDATE_RECEIPT=$inherited_receipt
  local _AICODING_PROVISION_GUARDED=0
  header "Claude Code MCPs"

  if ! command -v claude &>/dev/null; then
    warn "Claude Code CLI not found — skipping MCP installation"
    return 0
  fi

  # Registrations live in the container-local ~/.claude.json, not the shared
  # ~/.claude, so the installer never defers them; sync only maintains what
  # exists and could not create them later.
  if [ -n "${AICODING_SYNC_MODE:-}" ]; then
    local ready_rc=0
    _provision_tool_ready claude claude "" "$HOME/.claude" || ready_rc=$?
    if [ "$ready_rc" -ne 0 ]; then
      warn "Claude MCP provisioning deferred until its update and shared consumers are verified"
      return "$ready_rc"
    fi
  fi

  local rc=0 deferred=0 registration_rc

  ensure_stdio_env_mcp firecrawl FIRECRAWL_API_KEY firecrawl-mcp || rc=1
  ensure_stdio_env_mcp brave-search BRAVE_API_KEY brave-search-mcp-server || rc=1

  local registration_force=0
  [ -n "${AICODING_SYNC_MODE:-}" ] || registration_force=1
  registration_rc=0
  AICODING_MCP_REGISTRATION_FORCE=$registration_force \
    _provision_reconcile_selected_exact_mcp context7 mcp-context7 context7-mcp \
    || registration_rc=$?
  case "$registration_rc" in 0) ok "context7 MCP exact registration reconciled when selected" ;; 3) deferred=1 ;; *) rc=1 ;; esac
  registration_rc=0
  AICODING_MCP_REGISTRATION_FORCE=$registration_force \
    _provision_reconcile_selected_exact_mcp playwright mcp-playwright playwright-mcp --browser chromium \
    || registration_rc=$?
  case "$registration_rc" in 0) ok "playwright MCP exact registration reconciled when selected" ;; 3) deferred=1 ;; *) rc=1 ;; esac

  # logfire — hosted MCP, EU region. The logfire plugin hardcodes the US URL
  # in its bundled .mcp.json (no env override); its README tells EU users to
  # register a user-scope entry at the EU endpoint instead. The plugin's US
  # server stays unauthenticated. Auth: run /mcp once (OAuth).
  ensure_http_mcp logfire https://logfire-eu.pydantic.dev/mcp || rc=1

  # memory-router — the central memory-lanes retrieval router on vossisrv
  # (the memory_search tool). HTTP MCP with bearer auth; the token is a
  # shared secret from ~/.aicodingsetup/.secrets.env, so no token means no
  # server. MEMORY_WRITE_TOKEN unlocks the memory_write tools and also
  # authorizes search.
  local memory_router_bearer="${MEMORY_WRITE_TOKEN:-}"
  if [[ -n "$memory_router_bearer" ]]; then
    ensure_http_mcp memory-router http://10.0.0.249:8091/mcp \
      -H "Authorization: Bearer ${memory_router_bearer}" || rc=1
  else
    warn "memory-router MCP skipped (MEMORY_WRITE_TOKEN not set)"
  fi

  # kanban: the estate backlog's hosted MCP, bearer-authenticated with the
  # environment's KANBAN_TOKEN like memory-router above.
  if [[ -n "${KANBAN_TOKEN:-}" ]]; then
    if _provision_retire_stdio_kanban; then
      ensure_http_mcp kanban https://kanban.dataprospectors.at/mcp \
        -H "Authorization: Bearer ${KANBAN_TOKEN}" || rc=1
    else
      rc=1
    fi
  else
    warn "kanban MCP skipped (KANBAN_TOKEN not set)"
    _provision_retire_stdio_kanban || rc=1
    _provision_remove_hosted_kanban || rc=1
  fi
  [ "$rc" -eq 0 ] || { _provision_soft_failure; return $?; }
  if [ "$deferred" -eq 1 ] && [ -n "${AICODING_SYNC_MODE:-}" ]; then return 3; fi
}

# --- Claude Code marketplace plugins ---
# Print the user-scope version of an installed plugin; fail when absent or
# when the registry is missing or unreadable (the CLI path then decides).
_claude_plugin_version() {
  jq -er --arg p "$1" \
    '[.plugins[$p][]? | select(.scope == "user")][0].version // empty' \
    "$HOME/.claude/plugins/installed_plugins.json" 2>/dev/null
}

install_claude_plugins() {
  local inherited_receipt=${AICODING_REQUIRE_UPDATE_RECEIPT:-0}
  local AICODING_REQUIRE_UPDATE_RECEIPT=$inherited_receipt
  local _AICODING_PROVISION_GUARDED=0
  header "Claude Code Plugins"

  if ! command -v claude &>/dev/null; then
    warn "Claude Code CLI not found — skipping plugin installation"
    return 0
  fi

  local ready_rc=0
  _provision_tool_ready claude claude "" "$HOME/.claude" || ready_rc=$?
  if [ "$ready_rc" -ne 0 ]; then
    warn "Claude plugin provisioning deferred until its update and shared consumers are verified"
    [ -z "${AICODING_SYNC_MODE:-}" ] && return 0
    return "$ready_rc"
  fi

  local plugin rc=0 deferred=0 registration_rc
  for plugin in "${MANAGED_PLUGINS[@]}"; do
    case "$plugin" in
      playwright@*)
        registration_rc=0
        _provision_reconcile_selected_exact_mcp playwright mcp-playwright playwright-mcp --browser chromium \
          || registration_rc=$?
        _PROVISION_TASK_LABEL=${plugin%@*} _PROVISION_TASK_START=$(_aicoding_ui_now)
        if [ "$registration_rc" -eq 0 ]; then
          _provision_task_done skip "managed as MCP"
        elif [ "$registration_rc" -eq 3 ]; then
          _provision_task_done skip "MCP registration deferred"
          deferred=1
        else
          _provision_task_done fail "MCP registration unavailable"
          rc=1
        fi
        continue ;;
      context7@*)
        registration_rc=0
        _provision_reconcile_selected_exact_mcp context7 mcp-context7 context7-mcp \
          || registration_rc=$?
        _PROVISION_TASK_LABEL=${plugin%@*} _PROVISION_TASK_START=$(_aicoding_ui_now)
        if [ "$registration_rc" -eq 0 ]; then
          _provision_task_done skip "managed as MCP"
        elif [ "$registration_rc" -eq 3 ]; then
          _provision_task_done skip "MCP registration deferred"
          deferred=1
        else
          _provision_task_done fail "MCP registration unavailable"
          rc=1
        fi
        continue ;;
    esac
    # Claude's own registry says what is installed; spawning the CLI once per
    # plugin on every sync only re-confirmed it (and could hang doing so).
    if [ "${AICODING_SYNC_FULL:-0}" != 1 ] && _claude_plugin_version "$plugin" >/dev/null; then
      _PROVISION_TASK_LABEL=${plugin%@*} _PROVISION_TASK_START=$(_aicoding_ui_now)
      _provision_task_done ok "installed ($(_claude_plugin_version "$plugin"))"
      continue
    fi
    if [ "${AICODING_SYNC_FULL:-0}" = 1 ] && _claude_plugin_version "$plugin" >/dev/null; then
      if _provision_task "${plugin%@*}" updating claude plugin update "$plugin"; then
        _provision_task_done ok "$(_claude_plugin_version "$plugin" || echo updated)"
      else
        _provision_task_done fail "$_PROVISION_TASK_REASON"
        rc=1
      fi
      continue
    fi
    if _provision_task "${plugin%@*}" installing claude plugin install "$plugin"; then
      case "$_PROVISION_TASK_LAST" in
        *"already installed"*) _provision_task_done ok "up to date" ;;
        *) _provision_task_done ok "installed" ;;
      esac
    elif [ -z "$_PROVISION_TASK_TIMED_OUT" ] \
        && _provision_task "${plugin%@*}" updating claude plugin update "$plugin"; then
      _provision_task_done ok "updated"
    else
      _provision_task_done fail "$_PROVISION_TASK_REASON"
      rc=1
    fi
  done
  for plugin in "${RETIRED_PLUGINS[@]}"; do
    _claude_plugin_version "$plugin" >/dev/null || [ ! -f "$HOME/.claude/plugins/installed_plugins.json" ] || continue
    if _provision_task "${plugin%@*}" removing claude plugin uninstall "$plugin"; then
      _provision_task_done ok "removed (retired)"
    else
      warn "Could not remove retired plugin ${plugin%@*}; retry with: claude plugin uninstall $plugin"
      if aicoding_ui_active; then aicoding_ui_clear; fi
    fi
  done
  [ "$rc" -eq 0 ] || { _provision_soft_failure; return $?; }
  if [ "$deferred" -eq 1 ] && [ -n "${AICODING_SYNC_MODE:-}" ]; then return 3; fi
}

# kanban-post is retired. Earlier installs symlinked it into a blueprint or
# release bin/; remove only such a link so it cannot keep working after upgrade.
_provision_remove_kanban_post() {
  local link="$HOME/.local/bin/kanban-post" target data="${AICODING_DATA_DIR:-$HOME/.local/share/aicoding}" root
  [ -L "$link" ] || return 0
  target="$(readlink "$link" 2>/dev/null)" || return 0
  case "$target" in */bin/kanban-post) ;; *) return 0 ;; esac
  for root in "$data" "${SCRIPT_DIR:-}"; do
    [ -n "$root" ] || continue
    case "$target" in
      "$root"/*) rm -f -- "$link" 2>/dev/null && info "kanban-post: removed the retired board client"; return 0 ;;
    esac
  done
  return 0
}

# --- Retired CLI shims ---
# aicoding-update and update-status were back-compat symlinks for one release;
# sweep them off existing machines. (install.sh no longer creates them.)
remove_deprecated_shims() {
  rm -f "$HOME/.local/bin/aicoding-update" "$HOME/.local/bin/update-status"
  _provision_remove_local_kanban_mcp
  _provision_remove_kanban_post
}

# --- Codex marketplace plugins ---
# Superpowers is retired, so this only removes it (and its skills link). A
# stamp in the physical Codex home makes the removal check run once per home.
install_codex_plugins() {
  local inherited_receipt=${AICODING_REQUIRE_UPDATE_RECEIPT:-0}
  local AICODING_REQUIRE_UPDATE_RECEIPT=$inherited_receipt
  local _AICODING_PROVISION_GUARDED=0
  [[ "${AICODINGSETUP_SKIP_NETWORK:-0}" == 1 ]] && return 0
  command -v codex >/dev/null 2>&1 || return 0
  local ready_rc=0
  _provision_tool_ready codex codex 0.148.0 "${CODEX_HOME:-$HOME/.codex}" || ready_rc=$?
  if [ "$ready_rc" -ne 0 ]; then
    warn "Codex plugin provisioning deferred until its update and shared consumers are verified"
    [ -z "${AICODING_SYNC_MODE:-}" ] && return 0
    return "$ready_rc"
  fi
  header "Codex Plugins"
  # Superpowers is retired: remove the plugin and the skills link sync made for it.
  local plugin="superpowers@openai-curated-remote" link old out rc=0
  local codex_home="${CODEX_HOME:-$HOME/.codex}" stamp
  stamp="$(readlink -f -- "$codex_home" 2>/dev/null || printf '%s' "$codex_home")/.aicoding-superpowers-retired"
  link="$codex_home/skills/superpowers"
  if [[ -L "$link" ]]; then
    old=$(readlink "$link" 2>/dev/null) || old=""
    case "$old" in
      "$codex_home"/plugins/cache/openai-curated-remote/superpowers/*/skills)
        if rm -f -- "$link"; then
          ok "removed the retired Superpowers skills link"
        else
          warn "Could not remove $link"
          _provision_soft_failure; return $?
        fi ;;
    esac
  fi
  [[ -e "$stamp" ]] && return 0
  # Codex keeps each installed plugin under plugins/cache/<marketplace>/<plugin>,
  # so a marketplace cache without Superpowers has nothing to remove. No stamp:
  # this look is free, and it still sees the plugin if a later sync from the
  # account brings it back.
  local cache="$codex_home/plugins/cache/openai-curated-remote"
  [[ -d "$cache" && ! -e "$cache/superpowers" && ! -L "$cache/superpowers" ]] && return 0
  # The removal is its own check: it asks the account's installed plugins and
  # answers within a second. Never `plugin list` here: that downloads the whole
  # remote catalogue first, about three minutes while Codex's 3-hour cache is cold.
  out=$(_provision_run codex plugin remove "$plugin" 2>&1) || rc=$?
  case "$rc:$out" in
    0:*) ok "$plugin removed (retired)" ;;
    *'was not found in remote marketplace'*) ;;
    # Signed out or on an API key. A remote plugin belongs to a ChatGPT account,
    # so this home holds none. No stamp: it is asked again once it signs in.
    *'chatgpt authentication required'*) return 0 ;;
    *)
      [ -z "$out" ] || warn "codex: ${out##*$'\n'}"
      warn "Could not remove $plugin; retry with: codex plugin remove $plugin"
      _provision_soft_failure; return $? ;;
  esac
  : > "$stamp" 2>/dev/null || true
}
