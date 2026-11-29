# Antigravity CLI (`agy`) from the manifest the official installer reads. Each
# platform manifest names one version, an archive URL and its SHA-512. The
# installer itself is never run: it edits shell profiles and writes an
# unmanaged ~/.local/bin/agy.
AICODING_ANTIGRAVITY_MANIFESTS=${AICODING_ANTIGRAVITY_MANIFESTS:-https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests}

_aicoding_antigravity_platform() {
  local arch libc=""
  case "$(uname -s):$(uname -m)" in
    Linux:x86_64|Linux:amd64) arch=amd64 ;;
    Linux:aarch64|Linux:arm64) arch=arm64 ;;
    *) return 1 ;;
  esac
  compgen -G "${AICODING_ANTIGRAVITY_MUSL_GLOB:-/lib/ld-musl-*}" >/dev/null && libc=_musl
  printf 'linux_%s%s\n' "$arch" "$libc"
}

# Print "version url sha512"; refuse any other host, shape or extra text.
_aicoding_antigravity_target() (
  set -o pipefail
  timeout "$AICODING_VENDOR_TIMEOUT" curl -fsSL --proto '=https' --proto-redir '=https' \
    --max-time "$AICODING_VENDOR_TIMEOUT" "$AICODING_ANTIGRAVITY_MANIFESTS/$1.json" </dev/null 2>/dev/null \
    | jq -er 'select((.version | type == "string" and test("\\A[0-9]+\\.[0-9]+\\.[0-9]+\\z"))
        and (.url | type == "string" and test("\\Ahttps://storage\\.googleapis\\.com/antigravity-public/antigravity-cli/[A-Za-z0-9._/-]+\\.tar\\.gz\\z") and (contains("..") | not))
        and (.sha512 | type == "string" and test("\\A[0-9a-f]{128}\\z")))
      | "\(.version) \(.url) \(.sha512)"' 2>/dev/null
)

# The archive holds one regular file, `antigravity`, at its root. Anything
# else is refused unextracted. The file is written to DEST/agy.
_aicoding_antigravity_extract() {
  timeout "$AICODING_VENDOR_TIMEOUT" python3 - "$1" "$2" <<'PY'
import pathlib,shutil,sys,tarfile
archive,dest=sys.argv[1:]
try:
    with tarfile.open(archive, 'r:gz') as tar:
        members=[]
        for m in tar.getmembers():
            if m.name in ('.', './'):
                if not m.isdir(): raise ValueError('root marker')
                continue
            members.append(m)
        if len(members)!=1 or not members[0].isfile(): raise ValueError('layout')
        member=members[0]
        if pathlib.PurePosixPath(member.name).parts not in (('antigravity',),('.','antigravity')): raise ValueError('name')
        if member.size>2*1024**3: raise ValueError('size')
        target=pathlib.Path(dest)/'agy'
        with tar.extractfile(member) as source, target.open('xb') as output:
            shutil.copyfileobj(source,output)
        target.chmod(0o755)
except (OSError,ValueError,tarfile.TarError):
    sys.exit(1)
PY
}

_aicoding_antigravity_probe() {
  local release=$1 probe_home=$2 actual
  [ -f "$release/agy" ] && [ ! -L "$release/agy" ] && [ -x "$release/agy" ] || return 1
  mkdir -p "$probe_home" || return 1
  actual=$(HOME="$probe_home" AGY_CLI_DISABLE_AUTO_UPDATE=true \
    _aicoding_version_from_command "$release/agy") || return 1
  [ "$actual" = "$3" ]
}

aicoding_update_antigravity() {
  local platform resolved target url sha512 final work state=updated
  if [ "${AICODINGSETUP_SKIP_NETWORK:-0}" = 1 ]; then
    _aicoding_record_deferred antigravity blocked "" network_disabled
    return 1
  fi
  platform=$(_aicoding_antigravity_platform) \
    || { _aicoding_record_deferred antigravity blocked "" unsupported_platform; return 1; }
  command -v python3 >/dev/null 2>&1 \
    || { _aicoding_record_deferred antigravity blocked "" python_runtime_unavailable; return 1; }
  resolved=$(aicoding_progress_run "antigravity: resolving release (timeout ${AICODING_VENDOR_TIMEOUT}s)" _aicoding_antigravity_target "$platform") \
    || { aicoding_result_record antigravity failed "" target_version_unavailable; return 1; }
  read -r target url sha512 <<< "$resolved"
  final="$AICODING_DATA_DIR/versions/antigravity/$target"
  mkdir -p "$AICODING_DATA_DIR/versions/antigravity" || return 1
  work=$(mktemp -d "$AICODING_DATA_DIR/versions/antigravity/.staging.$target.XXXXXX") || return 1
  if [ -e "$final" ]; then
    if ! _aicoding_release_integrity_valid "$final" \
        || ! _aicoding_antigravity_probe "$final" "$work/home" "$target"; then
      rm -rf "$work"; aicoding_result_record antigravity failed "$target" existing_release_invalid; return 1
    fi
    state=current
  else
    if ! aicoding_progress_run "antigravity: downloading runtime (timeout ${AICODING_VENDOR_TIMEOUT}s)" _aicoding_progress_capture /dev/null timeout "$AICODING_VENDOR_TIMEOUT" curl -fsSL --proto '=https' --proto-redir '=https' \
        --max-time "$AICODING_VENDOR_TIMEOUT" -o "$work/archive.tar.gz" "$url" </dev/null; then
      rm -rf "$work"; aicoding_result_record antigravity failed "$target" archive_download_failed; return 1
    fi
    if [ "$(sha512sum "$work/archive.tar.gz" | cut -d' ' -f1)" != "$sha512" ]; then
      rm -rf "$work"; aicoding_result_record antigravity failed "$target" archive_checksum_mismatch; return 1
    fi
    if ! mkdir -p "$work/release" || ! aicoding_progress_run "antigravity: extracting runtime (timeout ${AICODING_VENDOR_TIMEOUT}s)" _aicoding_antigravity_extract "$work/archive.tar.gz" "$work/release"; then
      rm -rf "$work"; aicoding_result_record antigravity failed "$target" archive_invalid; return 1
    fi
    if ! _aicoding_antigravity_probe "$work/release" "$work/home" "$target"; then
      rm -rf "$work"; aicoding_result_record antigravity failed "$target" staged_version_mismatch; return 1
    fi
    if ! _aicoding_release_integrity_write "$work/release" || ! mv -T "$work/release" "$final"; then
      rm -rf "$work"; aicoding_result_record antigravity failed "$target" stage_commit_failed; return 1
    fi
  fi
  rm -rf "$work" || return 1
  _aicoding_activate_vendor_release antigravity "$target" agy agy \
    || { aicoding_result_record antigravity failed "$target" activation_failed; return 1; }
  aicoding_result_record antigravity "$state" "$target" verified "$target"
}
