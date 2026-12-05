# lib/runtime.sh — immutable release staging and stable command activation.
# Sourced by installers and update adapters; intentionally does not change
# shell options because callers use both strict and non-strict modes.

: "${AICODING_DATA_DIR:=$HOME/.local/share/aicoding}"
: "${AICODING_STATE_DIR:=$HOME/.local/state/aicoding}"

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/update-progress.sh"

_aicoding_runtime_safe_segment() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]
}

_aicoding_runtime_tree_digest() {
  aicoding_progress_run "blueprint: checking release integrity" _aicoding_runtime_tree_digest_impl "$@"
}

_aicoding_runtime_tree_digest_impl() {
  local root=$1
  (
    set -o pipefail
    tar -C "$root" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
      --format=gnu --exclude='./.aicoding-tree.sha256' -cf - . \
      | sha256sum | awk '{print $1}'
  )
}

_aicoding_runtime_validate_release_path() {
  local release=$1 version=$2 expected actual link
  [ -d "$release" ] && [ ! -L "$release" ] || return 1
  # Source snapshots carry a digest and may not retain links to mutable
  # resources outside the release. Vendor adapters validate their own older
  # package trees, whose package-local links remain compatible here.
  if [ -e "$release/.aicoding-tree.sha256" ]; then
    [ -f "$release/.aicoding-tree.sha256" ] && [ ! -L "$release/.aicoding-tree.sha256" ] || return 1
    link=$(find "$release" -type l -print -quit) || return 1
    [ -z "$link" ] || return 1
  fi
  # A present identity marker is authoritative. Vendor releases predating it
  # remain compatible with their adapter-specific validator.
  if [ -e "$release/.aicoding-version" ]; then
    [ -f "$release/.aicoding-version" ] && [ ! -L "$release/.aicoding-version" ] || return 1
    [ "$(cat "$release/.aicoding-version" 2>/dev/null)" = "$version" ] || return 1
  fi
  if [ -e "$release/.aicoding-tree.sha256" ]; then
    expected=$(cat "$release/.aicoding-tree.sha256" 2>/dev/null) || return 1
    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || return 1
    actual=$(_aicoding_runtime_tree_digest "$release") || return 1
    [ "$actual" = "$expected" ] || return 1
  fi
}

_aicoding_runtime_validate_release() {
  local component=$1 version=$2 release
  _aicoding_runtime_safe_segment "$component" || return 2
  _aicoding_runtime_safe_segment "$version" || return 2
  release="$AICODING_DATA_DIR/versions/$component/$version"
  _aicoding_runtime_validate_release_path "$release" "$version"
}

_aicoding_runtime_copy_source() {
  local source=$1 stage=$2
  (
    set -o pipefail
    tar -C "$source" --exclude='./.git' -cf - . | tar -C "$stage" -xf -
  )
}

_aicoding_runtime_publish_release() { mv -T -- "$1" "$2"; }

# aicoding_stage_source COMPONENT SOURCE VERSION
#
# Copy a caller-qualified source tree into its immutable version directory.
# The caller remains responsible for trust/CI selection. A content digest is
# stored so a reused source release cannot silently accept altered resources.
aicoding_stage_source() (
  [ "$#" -eq 3 ] || return 2
  local component=$1 source=$2 version=$3 final parent stage="" digest link
  _aicoding_runtime_safe_segment "$component" || return 2
  _aicoding_runtime_safe_segment "$version" || return 2
  [ -d "$source" ] || return 1
  [ "$(cat "$source/.aicoding-version" 2>/dev/null)" = "$version" ] || return 1
  link=$(find "$source" -path "$source/.git" -prune -o -type l -print -quit) || return 1
  [ -z "$link" ] || return 1

  parent="$AICODING_DATA_DIR/versions/$component"
  final="$parent/$version"
  mkdir -p "$parent" || return 1
  if [ -e "$final" ] || [ -L "$final" ]; then
    _aicoding_runtime_validate_release "$component" "$version" || return $?
    [ -f "$final/.aicoding-tree.sha256" ] && [ ! -L "$final/.aicoding-tree.sha256" ]
    return $?
  fi

  stage=$(mktemp -d "$parent/.staging.$version.XXXXXX") || return 1
  _aicoding_runtime_stage_signal() {
    local signal=$1 code=$2 retained=""
    trap - TERM INT HUP
    if ! rm -rf -- "$stage"; then retained=$stage; fi
    printf 'aicoding runtime: staging interrupted by %s\n' "$signal" >&2
    [ -z "$retained" ] || printf 'aicoding runtime: unpublished staging tree retained at %s\n' "$retained" >&2
    exit "$code"
  }
  trap '_aicoding_runtime_stage_signal TERM 143' TERM
  trap '_aicoding_runtime_stage_signal INT 130' INT
  trap '_aicoding_runtime_stage_signal HUP 129' HUP

  if ! _aicoding_runtime_copy_source "$source" "$stage"; then
    trap - TERM INT HUP
    rm -rf -- "$stage" 2>/dev/null || true
    return 1
  fi
  if ! printf '%s\n' "$version" > "$stage/.aicoding-version"; then
    trap - TERM INT HUP
    rm -rf -- "$stage" 2>/dev/null || true
    return 1
  fi
  digest=$(_aicoding_runtime_tree_digest "$stage") || {
    trap - TERM INT HUP
    rm -rf -- "$stage" 2>/dev/null || true
    return 1
  }
  if ! printf '%s\n' "$digest" > "$stage/.aicoding-tree.sha256" \
      || ! _aicoding_runtime_validate_release_path "$stage" "$version"; then
    trap - TERM INT HUP
    rm -rf -- "$stage" 2>/dev/null || true
    return 1
  fi
  # Catch a selected source replaced while it was being copied.
  if [ "$(cat "$source/.aicoding-version" 2>/dev/null)" != "$version" ]; then
    trap - TERM INT HUP
    rm -rf -- "$stage" 2>/dev/null || true
    return 1
  fi
  if ! _aicoding_runtime_publish_release "$stage" "$final"; then
    rm -rf -- "$stage" 2>/dev/null || true
    stage=""
    trap - TERM INT HUP
    # A concurrent publisher may have won. It is reusable only if it validates.
    _aicoding_runtime_validate_release "$component" "$version" \
      && [ -f "$final/.aicoding-tree.sha256" ] && [ ! -L "$final/.aicoding-tree.sha256" ]
    return $?
  fi
  stage=""
  trap - TERM INT HUP
  if ! _aicoding_runtime_validate_release "$component" "$version"; then
    rm -rf -- "$final" 2>/dev/null || true
    return 1
  fi
)

_aicoding_runtime_write_wrapper() {
  local output=$1 current=$2 relative=$3 quoted_current quoted_relative
  printf -v quoted_current '%q' "$current"
  printf -v quoted_relative '%q' "$relative"
  {
    printf '%s\n' '#!/usr/bin/env bash' '# Managed by aicoding immutable runtime.'
    printf 'current=%s\nrelative=%s\n' "$quoted_current" "$quoted_relative"
    if [ "$relative" = bin/claude ] && [ "${current##*/}" = claude ]; then
      # aicoding owns Claude updates; the built-in updater only fills an
      # unused tree. Scoped here, not in the shared settings.json.
      printf '%s\n' \
        'case "${1:-}" in' \
        '  update|upgrade)' \
        '    updater="$HOME/.local/bin/aicoding-auto-update"' \
        '    [ -x "$updater" ] || updater=$(command -v aicoding-auto-update 2>/dev/null) || updater=' \
        '    if [ -z "$updater" ]; then' \
        "      echo 'claude: updates are managed by aicoding, but aicoding-auto-update is not installed' >&2" \
        '      exit 1' \
        '    fi' \
        "    echo 'claude: updates are managed by aicoding; running aicoding-auto-update --once' >&2" \
        '    exec "$updater" --once' \
        '    ;;' \
        'esac' \
        'export DISABLE_AUTOUPDATER="${DISABLE_AUTOUPDATER:-1}"' \
        'export FORCE_AUTOUPDATE_PLUGINS="${FORCE_AUTOUPDATE_PLUGINS:-1}"'
    fi
    if [ "$relative" = node_modules/.bin/opencode ] && [ "${current##*/}" = opencode ]; then
      # aicoding owns OpenCode updates: its own updater would rewrite an
      # immutable release. A bare `update`/`upgrade` runs aicoding's updater,
      # `--help`/`-h` only prints usage and passes through, and a version or
      # any other flag is refused without changing anything.
      printf '%s\n' \
        'case "${1:-}" in' \
        '  update|upgrade)' \
        '    case "$#:${2:-}" in' \
        '      1:)' \
        '        updater="$HOME/.local/bin/aicoding-auto-update"' \
        '        [ -x "$updater" ] || updater=$(command -v aicoding-auto-update 2>/dev/null) || updater=' \
        '        if [ -z "$updater" ]; then' \
        "          echo 'opencode: updates are managed by aicoding, but aicoding-auto-update is not installed' >&2" \
        '          exit 1' \
        '        fi' \
        "        echo 'opencode: updates are managed by aicoding; running aicoding-auto-update --once' >&2" \
        '        exec "$updater" --once' \
        '        ;;' \
        '      2:--help|2:-h) ;;' \
        '      *)' \
        "        echo \"opencode: updates are managed by aicoding, so 'opencode \$1' takes no version or flags; run 'opencode \$1' alone or 'aicoding-auto-update --once'\" >&2" \
        '        exit 2' \
        '        ;;' \
        '    esac' \
        '    ;;' \
        'esac' \
        'export OPENCODE_DISABLE_AUTOUPDATE=1'
    fi
    if [ "$relative" = agy ] && [ "${current##*/}" = antigravity ]; then
      # agy's background updater would rewrite an immutable release. It honors
      # only "true" here; 1.5.20 ignores "1" (measured 2026-11-29).
      printf '%s\n' \
        'case "${1:-}" in' \
        '  update)' \
        '    case "$#:${2:-}" in' \
        '      1:)' \
        '        updater="$HOME/.local/bin/aicoding-auto-update"' \
        '        [ -x "$updater" ] || updater=$(command -v aicoding-auto-update 2>/dev/null) || updater=' \
        '        if [ -z "$updater" ]; then' \
        "          echo 'agy: updates are managed by aicoding, but aicoding-auto-update is not installed' >&2" \
        '          exit 1' \
        '        fi' \
        "        echo 'agy: updates are managed by aicoding; running aicoding-auto-update --once' >&2" \
        '        exec "$updater" --once' \
        '        ;;' \
        '      2:--help|2:-h) ;;' \
        '      *)' \
        "        echo \"agy: updates are managed by aicoding, so 'agy update' takes no arguments; run it alone or 'aicoding-auto-update --once'\" >&2" \
        '        exit 2' \
        '        ;;' \
        '    esac' \
        '    ;;' \
        'esac' \
        'export AGY_CLI_DISABLE_AUTO_UPDATE=true'
    fi
    case "${current##*/}" in
      opencode|cursor|antigravity|pi)
        # These harnesses export no session ID of their own. One inherited
        # from the shell that starts them would make aicoding-stop take
        # their commands for that session's.
        printf '%s\n' 'unset CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID'
        ;;
    esac
    # `command` keeps a failed open from ending the launcher, even in POSIX mode.
    printf '%s\n' \
      'release=$(readlink -f -- "$current") || exit 1' \
      '[ -x "$release/$relative" ] || exit 1' \
      '# Lease: this open descriptor marks the release as in use for retention.' \
      '{ command exec {aicoding_lease}<"$release"; } 2>/dev/null || :' \
      '# A shared lock on it lasts while any process still inherits the descriptor.' \
      'aicoding_held=0' \
      '[ -z "${aicoding_lease:-}" ] || { command flock -s -n "$aicoding_lease"; } >/dev/null 2>&1 || aicoding_held=$?' \
      '# 1: retention holds it exclusively to rename it, so resolve current once more.' \
      'if [ "$aicoding_held" = 1 ]; then' \
      '  exec {aicoding_lease}<&-' \
      '  release=$(readlink -f -- "$current") || exit 1' \
      '  [ -x "$release/$relative" ] || exit 1' \
      '  { command exec {aicoding_lease}<"$release"; } 2>/dev/null && { command flock -s -n "$aicoding_lease"; } >/dev/null 2>&1 || :' \
      'fi' \
      'exec "$release/$relative" "$@"'
  } > "$output" || return 1
  chmod 0755 "$output"
}

# Rewrite outdated managed launchers by re-activating the release they select:
# an "already current" component never reaches activation. 1 if any failed.
aicoding_runtime_refresh_launchers() {
  local bin="$HOME/.local/bin" file name line value comp relative quoted target version expected rc=0
  local -A pairs=()
  [ -d "$bin" ] || return 0
  expected=$(mktemp) || return 1
  for file in "$bin"/*; do
    name=${file##*/}
    [ -f "$file" ] && [ ! -L "$file" ] && _aicoding_runtime_safe_segment "$name" || continue
    { IFS= read -r line && IFS= read -r line; } < "$file" 2>/dev/null || continue
    [ "$line" = '# Managed by aicoding immutable runtime.' ] || continue
    value=""; relative=""
    while IFS= read -r line; do
      case "$line" in
        current=*) [ -n "$value" ] || value=${line#current=} ;;
        relative=*) [ -n "$relative" ] || relative=${line#relative=} ;;
      esac
    done < "$file"
    comp=${value##*/current/}
    _aicoding_runtime_safe_segment "$comp" || continue
    printf -v quoted '%q' "$AICODING_DATA_DIR/current/$comp"
    [ "$quoted" = "$value" ] || continue
    # Only plain relative paths, whose quoted form is the path itself.
    [[ "$relative" =~ ^[A-Za-z0-9._@+-][A-Za-z0-9._/@+-]*$ ]] || continue
    case "$relative" in *..*) continue ;; esac
    printf -v quoted '%q' "$relative"
    [ "$quoted" = "$relative" ] || continue
    _aicoding_runtime_write_wrapper "$expected" "$AICODING_DATA_DIR/current/$comp" "$relative" || { rc=1; continue; }
    cmp -s -- "$expected" "$file" && continue
    pairs[$comp]+="$name $relative "
  done
  rm -f -- "$expected"
  # Refresh only: activation must neither move nor rewrite either pointer.
  local _aicoding_runtime_launchers_only=1 data_real
  data_real=$(readlink -e -- "$AICODING_DATA_DIR" 2>/dev/null) || data_real=""
  for comp in "${!pairs[@]}"; do
    target=$(readlink -- "$AICODING_DATA_DIR/current/$comp" 2>/dev/null) || target=""
    case "$target" in
      "$AICODING_DATA_DIR/versions/$comp/"*) version=${target#"$AICODING_DATA_DIR/versions/$comp/"} ;;
      "$data_real/versions/$comp/"*) version=${target#"$data_real/versions/$comp/"} ;;
      *) version=${target#"../versions/$comp/"} ;;
    esac
    if ! _aicoding_runtime_safe_segment "$version" || {
        [ "$target" != "../versions/$comp/$version" ] \
          && [ "$target" != "$AICODING_DATA_DIR/versions/$comp/$version" ] \
          && { [ -z "$data_real" ] || [ "$target" != "$data_real/versions/$comp/$version" ]; }
      }; then
      printf 'aicoding runtime: %s launchers not refreshed: current pointer is not a release\n' "$comp" >&2
      rc=1
      continue
    fi
    # shellcheck disable=SC2086
    if ! aicoding_activate_version "$comp" "$version" ${pairs[$comp]}; then
      printf 'aicoding runtime: could not refresh %s launchers\n' "$comp" >&2
      rc=1
    fi
  done
  return "$rc"
}

_aicoding_runtime_restore_path() {
  local snapshot=$1 destination=$2 existed=$3 parent restore_dir
  if [ "$existed" -ne 1 ]; then
    rm -f -- "$destination"
    return $?
  fi
  parent=${destination%/*}
  restore_dir=$(mktemp -d "$parent/.aicoding-restore.XXXXXX") || return 1
  if ! cp -a --no-dereference -- "$snapshot" "$restore_dir/item"; then
    rm -rf -- "$restore_dir" 2>/dev/null || true
    return 1
  fi
  if ! mv -Tf -- "$restore_dir/item" "$destination"; then
    rm -rf -- "$restore_dir" 2>/dev/null || true
    return 1
  fi
  rmdir -- "$restore_dir"
}

_aicoding_runtime_commit_path() {
  local source=$1 destination=$2 parent base publish_dir
  parent=${destination%/*}
  base=${destination##*/}
  publish_dir=$(mktemp -d "$parent/.${base}.publish.XXXXXX") || return 1
  _aicoding_runtime_pending_temp=$publish_dir
  if ! cp -a --no-dereference -- "$source" "$publish_dir/item"; then
    rm -rf -- "$publish_dir" 2>/dev/null || true
    _aicoding_runtime_pending_temp=""
    return 1
  fi
  if ! mv -Tf -- "$publish_dir/item" "$destination"; then
    rm -rf -- "$publish_dir" 2>/dev/null || true
    _aicoding_runtime_pending_temp=""
    return 1
  fi
  if ! rmdir -- "$publish_dir"; then
    _aicoding_runtime_pending_temp=$publish_dir
    return 1
  fi
  _aicoding_runtime_pending_temp=""
}

_aicoding_runtime_switch_link() {
  local root=$1 name=$2 target=$3 temporary
  temporary=$(mktemp -d "$root/.${name}.link.XXXXXX") || return 1
  _aicoding_runtime_pending_temp=$temporary
  if ! ln -s -- "$target" "$temporary/item"; then
    rm -rf -- "$temporary" 2>/dev/null || true
    _aicoding_runtime_pending_temp=""
    return 1
  fi
  if ! mv -Tf -- "$temporary/item" "$root/$name"; then
    rm -rf -- "$temporary" 2>/dev/null || true
    _aicoding_runtime_pending_temp=""
    return 1
  fi
  if ! rmdir -- "$temporary"; then
    printf 'aicoding runtime: pointer published; empty temporary directory retained at %s\n' \
      "$temporary" >&2
  fi
  _aicoding_runtime_pending_temp=""
  return 0
}

_aicoding_runtime_commit_wrapper() { _aicoding_runtime_commit_path "$1" "$2"; }
_aicoding_runtime_commit_backup() { _aicoding_runtime_commit_path "$1" "$2"; }
_aicoding_runtime_commit_previous() { _aicoding_runtime_switch_link "$1" "$2" "$3"; }
_aicoding_runtime_commit_current() { _aicoding_runtime_switch_link "$1" "$2" "$3"; }

_aicoding_runtime_release_target() {
  local component=$1 link=$2 target version
  [ -L "$link" ] || return 1
  target=$(readlink -- "$link") || return 1
  # A launcher refresh also accepts an absolute pointer, reported in relative
  # form so that activation leaves it exactly as it is.
  if [ "${_aicoding_runtime_launchers_only:-0}" = 1 ]; then
    local data_real
    data_real=$(readlink -e -- "$AICODING_DATA_DIR" 2>/dev/null) || data_real=""
    case "$target" in
      "$AICODING_DATA_DIR/versions/$component/"*) target="../${target#"$AICODING_DATA_DIR/"}" ;;
      "$data_real/versions/$component/"*) [ -z "$data_real" ] || target="../${target#"$data_real/"}" ;;
    esac
  fi
  case "$target" in
    "../versions/$component/"*) version=${target#"../versions/$component/"} ;;
    *) return 1 ;;
  esac
  _aicoding_runtime_safe_segment "$version" || return 1
  [ "$target" = "../versions/$component/$version" ] || return 1
  _aicoding_runtime_validate_release "$component" "$version" || return 1
  printf '%s\n' "$target"
}

_aicoding_runtime_validate_executable() {
  local release=$1 relative=$2 release_real resolved
  [ -x "$release/$relative" ] || return 1
  release_real=$(readlink -f -- "$release") || return 1
  resolved=$(readlink -f -- "$release/$relative") || return 1
  case "$resolved" in "$release_real"/*) return 0 ;; *) return 1 ;; esac
}

# aicoding_activate_version COMPONENT VERSION [LAUNCHER RELATIVE_BIN ...]
#
# Every relative executable is checked before any live path changes. The
# A first legacy enrollment publishes current before replacing its launcher.
# A managed upgrade prepares previous and changed wrappers before publishing
# current as its final fallible activation operation. Wrappers resolve current
# once and exec a physical script, keeping sibling resources version-stable.
aicoding_activate_version() (
  [ "$#" -ge 2 ] || return 2
  local component=$1 version=$2
  shift 2
  [ $(( $# % 2 )) -eq 0 ] || return 2
  _aicoding_runtime_validate_release "$component" "$version" || return $?

  local release="$AICODING_DATA_DIR/versions/$component/$version"
  local current_root="$AICODING_DATA_DIR/current"
  local previous_root="$AICODING_DATA_DIR/previous"
  local bin_root="$HOME/.local/bin"
  local recovery_root="$AICODING_STATE_DIR/activation-recovery"
  local lock_root="$AICODING_STATE_DIR/locks"
  mkdir -p "$current_root" "$previous_root" "$bin_root" "$recovery_root" "$lock_root" || return 1

  local lock_fd
  exec {lock_fd}>"$lock_root/$component.lock" || return 1
  flock "$lock_fd" || { exec {lock_fd}>&-; return 1; }

  local transaction
  transaction=$(mktemp -d "$recovery_root/.${component}.${version}.XXXXXX") || {
    exec {lock_fd}>&-
    return 1
  }

  local current="$current_root/$component" previous="$previous_root/$component"
  local current_existed=0 current_valid=1 previous_existed=0 old_target="" desired_target="../versions/$component/$version"
  local current_touched=0 previous_touched=0 activation_started=0
  local _aicoding_runtime_pending_temp=""
  local -a launchers=() relatives=() launcher_existed=() launcher_changed=() launcher_touched=() backup_created=()
  local launcher relative dest backup i=0 j duplicate

  _aicoding_runtime_activation_rollback() {
    local rollback_failed=0 rollback_i
    trap - TERM INT HUP
    if [ -n "$_aicoding_runtime_pending_temp" ]; then
      rm -rf -- "$_aicoding_runtime_pending_temp" 2>/dev/null || rollback_failed=1
      _aicoding_runtime_pending_temp=""
    fi
    rm -rf -- "$current_root/.${component}.link."* "$previous_root/.${component}.link."* 2>/dev/null || true
    if [ "$current_touched" -eq 1 ]; then
      _aicoding_runtime_restore_path "$transaction/current" "$current" "$current_existed" || rollback_failed=1
    fi
    for ((rollback_i=0; rollback_i<${#launchers[@]}; rollback_i++)); do
      if [ "${launcher_touched[$rollback_i]:-0}" -eq 1 ]; then
        _aicoding_runtime_restore_path "$transaction/launcher.$rollback_i" \
          "$bin_root/${launchers[$rollback_i]}" "${launcher_existed[$rollback_i]}" || rollback_failed=1
      fi
      if [ "${backup_created[$rollback_i]:-0}" -eq 1 ]; then
        rm -f -- "$bin_root/${launchers[$rollback_i]}.pre-aicoding" || rollback_failed=1
      fi
    done
    if [ "$previous_touched" -eq 1 ]; then
      _aicoding_runtime_restore_path "$transaction/previous" "$previous" "$previous_existed" || rollback_failed=1
    fi
    if [ "$rollback_failed" -eq 0 ]; then
      rm -rf -- "$transaction" || {
        printf 'aicoding runtime: rollback complete; recovery cleanup failed at %s\n' "$transaction" >&2
        rollback_failed=1
      }
    fi
    if [ "$rollback_failed" -ne 0 ]; then
      printf 'aicoding runtime: rollback incomplete; recovery retained at %s\n' "$transaction" >&2
    fi
    return "$rollback_failed"
  }

  _aicoding_runtime_activation_signal() {
    local signal=$1 code=$2
    trap - TERM INT HUP
    if [ "$activation_started" -eq 1 ]; then
      _aicoding_runtime_activation_rollback || true
    else
      rm -rf -- "$transaction" 2>/dev/null || \
        printf 'aicoding runtime: unpublished activation preparation retained at %s\n' "$transaction" >&2
    fi
    printf 'aicoding runtime: activation interrupted by %s\n' "$signal" >&2
    exec {lock_fd}>&-
    exit "$code"
  }
  trap '_aicoding_runtime_activation_signal TERM 143' TERM
  trap '_aicoding_runtime_activation_signal INT 130' INT
  trap '_aicoding_runtime_activation_signal HUP 129' HUP

  if [ -e "$current" ] || [ -L "$current" ]; then
    if ! old_target=$(_aicoding_runtime_release_target "$component" "$current"); then
      # A corrupt current release (e.g. bytecode written into it) must not
      # strand every later activation. Only a pointer can be replaced, and
      # it never becomes the previous (fallback) release.
      [ -L "$current" ] || {
        trap - TERM INT HUP
        rm -rf -- "$transaction" 2>/dev/null || true
        exec {lock_fd}>&-
        return 1
      }
      printf 'aicoding runtime: current %s release is invalid; activating %s without a previous fallback\n' \
        "$component" "$version" >&2
      old_target=""
      current_valid=0
    fi
    current_existed=1
    if ! cp -a --no-dereference -- "$current" "$transaction/current"; then
      trap - TERM INT HUP
      rm -rf -- "$transaction" 2>/dev/null || true
      exec {lock_fd}>&-
      return 1
    fi
  fi
  # A launcher refresh never moves a pointer: the release must still be current.
  if [ "${_aicoding_runtime_launchers_only:-0}" = 1 ] \
      && { [ "$current_valid" -ne 1 ] || [ "$old_target" != "$desired_target" ]; }; then
    trap - TERM INT HUP
    rm -rf -- "$transaction" 2>/dev/null || true
    exec {lock_fd}>&-
    return 1
  fi
  if [ -e "$previous" ] || [ -L "$previous" ]; then
    [ -L "$previous" ] || {
      trap - TERM INT HUP
      rm -rf -- "$transaction" 2>/dev/null || true
      exec {lock_fd}>&-
      return 1
    }
    previous_existed=1
    if ! cp -a --no-dereference -- "$previous" "$transaction/previous"; then
      trap - TERM INT HUP
      rm -rf -- "$transaction" 2>/dev/null || true
      exec {lock_fd}>&-
      return 1
    fi
  fi

  while [ "$#" -gt 0 ]; do
    launcher=$1; relative=$2; shift 2
    if ! _aicoding_runtime_safe_segment "$launcher"; then
      trap - TERM INT HUP; rm -rf -- "$transaction" 2>/dev/null || true; exec {lock_fd}>&-; return 2
    fi
    case "$relative" in
      ''|/*|*'..'*) trap - TERM INT HUP; rm -rf -- "$transaction" 2>/dev/null || true; exec {lock_fd}>&-; return 2 ;;
    esac
    duplicate=0
    for ((j=0; j<${#launchers[@]}; j++)); do
      [ "${launchers[$j]}" = "$launcher" ] && duplicate=1
    done
    if [ "$duplicate" -eq 1 ]; then
      trap - TERM INT HUP; rm -rf -- "$transaction" 2>/dev/null || true; exec {lock_fd}>&-; return 2
    fi
    if ! _aicoding_runtime_validate_executable "$release" "$relative"; then
      trap - TERM INT HUP; rm -rf -- "$transaction" 2>/dev/null || true; exec {lock_fd}>&-; return 1
    fi
    launchers+=("$launcher"); relatives+=("$relative"); launcher_existed+=(0)
    launcher_changed+=(1); launcher_touched+=(0); backup_created+=(0)
    if ! _aicoding_runtime_write_wrapper "$transaction/new.$i" "$current" "$relative"; then
      trap - TERM INT HUP; rm -rf -- "$transaction" 2>/dev/null || true; exec {lock_fd}>&-; return 1
    fi
    dest="$bin_root/$launcher"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
      # Any symlink is a replaceable legacy launcher, even a dangling one: old
      # installs linked into the /tmp tracking clone, which a restart wipes.
      # It is copied as a link (never followed) for backup and rollback.
      if [ ! -L "$dest" ] && { [ ! -f "$dest" ] || [ ! -x "$dest" ]; }; then
        trap - TERM INT HUP; rm -rf -- "$transaction" 2>/dev/null || true; exec {lock_fd}>&-; return 1
      fi
      launcher_existed[$i]=1
      if ! cp -a --no-dereference -- "$dest" "$transaction/launcher.$i"; then
        trap - TERM INT HUP; rm -rf -- "$transaction" 2>/dev/null || true; exec {lock_fd}>&-; return 1
      fi
      if cmp -s -- "$transaction/new.$i" "$dest"; then launcher_changed[$i]=0; fi
      if ! grep -qF '# Managed by aicoding immutable runtime.' "$dest" 2>/dev/null; then
        backup="$dest.pre-aicoding"
        if [ ! -e "$backup" ] && [ ! -L "$backup" ]; then
          if ! cp -a --no-dereference -- "$dest" "$transaction/legacy.$i"; then
            trap - TERM INT HUP; rm -rf -- "$transaction" 2>/dev/null || true; exec {lock_fd}>&-; return 1
          fi
        fi
      fi
    fi
    i=$((i + 1))
  done

  # A changed wrapper must remain runnable against the old release until the
  # managed current pointer is switched as the final activation operation.
  # An invalid current release is replaced first instead (below), so its
  # executables are never relied on.
  if [ "$current_existed" -eq 1 ] && [ "$current_valid" -eq 1 ] \
      && [ "$old_target" != "$desired_target" ]; then
    local old_release="$AICODING_DATA_DIR/${old_target#../}"
    for ((i=0; i<${#launchers[@]}; i++)); do
      if [ "${launcher_changed[$i]}" -eq 1 ] \
          && ! _aicoding_runtime_validate_executable "$old_release" "${relatives[$i]}"; then
        trap - TERM INT HUP; rm -rf -- "$transaction" 2>/dev/null || true; exec {lock_fd}>&-; return 1
      fi
    done
  fi

  activation_started=1
  # Persist legacy recovery copies atomically before changing launchers.
  for ((i=0; i<${#launchers[@]}; i++)); do
    if [ -e "$transaction/legacy.$i" ] || [ -L "$transaction/legacy.$i" ]; then
      backup="$bin_root/${launchers[$i]}.pre-aicoding"
      backup_created[$i]=1
      if ! _aicoding_runtime_commit_backup "$transaction/legacy.$i" "$backup"; then
        _aicoding_runtime_activation_rollback || true
        exec {lock_fd}>&-
        return 1
      fi
    fi
  done

  if [ "$current_existed" -eq 1 ] && [ "$current_valid" -eq 1 ] \
      && [ "$old_target" != "$desired_target" ]; then
    previous_touched=1
    if ! _aicoding_runtime_commit_previous "$previous_root" "$component" "$old_target"; then
      _aicoding_runtime_activation_rollback || true
      exec {lock_fd}>&-
      return 1
    fi
    for ((i=0; i<${#launchers[@]}; i++)); do
      [ "${launcher_changed[$i]}" -eq 1 ] || continue
      launcher_touched[$i]=1
      if ! _aicoding_runtime_commit_wrapper "$transaction/new.$i" "$bin_root/${launchers[$i]}"; then
        _aicoding_runtime_activation_rollback || true
        exec {lock_fd}>&-
        return 1
      fi
    done
    if ! _aicoding_runtime_validate_release "$component" "$version"; then
      _aicoding_runtime_activation_rollback || true
      exec {lock_fd}>&-
      return 1
    fi
    for ((i=0; i<${#launchers[@]}; i++)); do
      if ! _aicoding_runtime_validate_executable "$release" "${relatives[$i]}"; then
        _aicoding_runtime_activation_rollback || true
        exec {lock_fd}>&-
        return 1
      fi
    done
    current_touched=1
    if ! _aicoding_runtime_commit_current "$current_root" "$component" "$desired_target"; then
      _aicoding_runtime_activation_rollback || true
      exec {lock_fd}>&-
      return 1
    fi
  elif [ "$current_existed" -eq 0 ] || [ "$current_valid" -eq 0 ]; then
    # Fresh enrollment, or replacement of an invalid current release: publish
    # current first so no wrapper ever resolves to a missing or corrupt tree.
    # previous is left untouched; rollback restores the snapshot of current.
    if ! _aicoding_runtime_validate_release "$component" "$version"; then
      _aicoding_runtime_activation_rollback || true
      exec {lock_fd}>&-
      return 1
    fi
    current_touched=1
    if ! _aicoding_runtime_commit_current "$current_root" "$component" "$desired_target"; then
      _aicoding_runtime_activation_rollback || true
      exec {lock_fd}>&-
      return 1
    fi
    for ((i=0; i<${#launchers[@]}; i++)); do
      [ "${launcher_changed[$i]}" -eq 1 ] || continue
      launcher_touched[$i]=1
      if ! _aicoding_runtime_commit_wrapper "$transaction/new.$i" "$bin_root/${launchers[$i]}"; then
        _aicoding_runtime_activation_rollback || true
        exec {lock_fd}>&-
        return 1
      fi
    done
  else
    # Reconcile launchers for an already-active release without moving either
    # version pointer.
    for ((i=0; i<${#launchers[@]}; i++)); do
      [ "${launcher_changed[$i]}" -eq 1 ] || continue
      launcher_touched[$i]=1
      if ! _aicoding_runtime_commit_wrapper "$transaction/new.$i" "$bin_root/${launchers[$i]}"; then
        _aicoding_runtime_activation_rollback || true
        exec {lock_fd}>&-
        return 1
      fi
    done
  fi

  trap - TERM INT HUP
  if ! rm -rf -- "$transaction"; then
    printf 'aicoding runtime: activation succeeded; recovery cleanup failed at %s\n' "$transaction" >&2
  fi
  exec {lock_fd}>&-
  return 0
)
