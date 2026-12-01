#!/usr/bin/env bash
# Print the review tier for the change on HEAD: none, single or council.
#   tier.sh [--base REF] [repo-dir]
# The change is the diff from the merge base of REF and HEAD to HEAD. REF
# defaults to origin's default branch. Uncommitted work is not counted.
#
# Thresholds, path lists and the merge and docs modes come from
# dev-process-lite/routes.default.json, overridden key by key by the repo's
# .dev-process/routes.json AS IT IS AT THE MERGE BASE: a change cannot lower
# its own tier or switch its own merge mode, and touching that file counts as
# a sensitive change.
#
# Output: "key: value" lines, "tier: <none|single|council>" first.
# Exit 2 with one "blocked: ..." line when the tier cannot be worked out.
# Nothing here talks to a model or to GitHub.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
default_file="$here/../dev-process-lite/routes.default.json"
config_path=".dev-process/routes.json"

block() { printf 'blocked: %s\n' "$*" >&2; exit 2; }

base=""
repo="."
while [ $# -gt 0 ]; do
  case "$1" in
    --base) base="${2:?--base needs a ref}"; shift 2 ;;
    -h|--help) sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) block "unknown option '$1'" ;;
    *) repo="$1"; shift ;;
  esac
done

command -v jq >/dev/null 2>&1 || block "jq is not installed"
[ -f "$default_file" ] || block "no default table at $default_file"
cd "$repo" 2>/dev/null || block "no such directory: $repo"
git rev-parse --show-toplevel >/dev/null 2>&1 || block "not inside a git repository"
cd "$(git rev-parse --show-toplevel)"

# --- Base and merge base ------------------------------------------------------
if [ -z "$base" ]; then
  base=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -z "$base" ]; then
    for candidate in origin/main origin/master; do
      if git rev-parse --verify --quiet "$candidate^{commit}" >/dev/null; then
        base=$candidate
        break
      fi
    done
  fi
  [ -n "$base" ] || block "no default branch on origin; pass --base REF"
fi
git rev-parse --verify --quiet "$base^{commit}" >/dev/null || block "base '$base' is not a commit"
mb=$(git merge-base "$base" HEAD 2>/dev/null) || block "no merge base between '$base' and HEAD"

# --- Settings -----------------------------------------------------------------
repo_json='{}'
config_source="defaults"
if git cat-file -e "$mb:$config_path" 2>/dev/null; then
  repo_json=$(git show "$mb:$config_path")
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$repo_json" \
    || block "$config_path at the merge base is not a JSON object"
  config_source="$config_path at ${mb:0:7}"
fi
settings=$(jq -c --argjson r "$repo_json" '
    {merge: ($r.merge // .merge), docs: ($r.docs // .docs),
     review: (.review + (($r.review // {}) | if type == "object" then . else {} end))}
  ' "$default_file") || block "$default_file is not valid JSON"
jq -e '
    def patterns: type == "array" and all(.[]; type == "string");
    (.merge | IN("auto", "ask")) and (.docs | IN("pr", "main"))
    and (.review | (.none_max_lines | type == "number") and (.council_lines | type == "number")
         and (.sensitive_council_lines | type == "number")
         and (.sensitive | patterns) and (.docs | patterns) and (.docs_as_code | patterns)
         and (.docs_review | patterns) and (.ignore | patterns))
  ' >/dev/null <<<"$settings" \
  || block "merge, docs or review settings are invalid (from $config_source and $default_file)"

merge_mode=$(jq -r .merge <<<"$settings")
docs_mode=$(jq -r .docs <<<"$settings")
none_max=$(jq -r '.review.none_max_lines | floor' <<<"$settings")
council_lines=$(jq -r '.review.council_lines | floor' <<<"$settings")
sensitive_council=$(jq -r '.review.sensitive_council_lines | floor' <<<"$settings")

load_patterns() {
  local -n target=$1
  mapfile -t target < <(jq -r --arg k "$2" '.review[$k][] | ascii_downcase' <<<"$settings")
}
load_patterns p_sensitive sensitive
load_patterns p_docs docs
load_patterns p_docs_as_code docs_as_code
load_patterns p_docs_review docs_review
load_patterns p_ignore ignore

# Glob match of a lower-cased path against a list; "*" also matches "/".
matches() {
  local path=$1 pattern
  shift
  for pattern in "$@"; do
    # shellcheck disable=SC2053
    [[ "$path" == $pattern ]] && return 0
  done
  return 1
}

# --- Count --------------------------------------------------------------------
code_lines=0 code_files=0 sensitive_lines=0 sensitive_files=0
docs_files=0 docs_review_files=0 ignored_files=0 total_files=0

while IFS= read -r -d '' record; do
  IFS=$'\t' read -r added deleted path <<<"$record"
  if [ -z "$path" ]; then
    # A rename: the old and the new path follow as two more fields.
    IFS= read -r -d '' _old || true
    IFS= read -r -d '' path || true
  fi
  total_files=$((total_files + 1))
  lower=${path,,}
  if [ "$added" = - ] || matches "$lower" "${p_ignore[@]}"; then
    ignored_files=$((ignored_files + 1))
    continue
  fi
  lines=$((added + deleted))
  if ! matches "$lower" "${p_docs_as_code[@]}"; then
    if matches "$lower" "${p_docs_review[@]}" && matches "$lower" "${p_docs[@]}"; then
      docs_review_files=$((docs_review_files + 1))
      continue
    fi
    if matches "$lower" "${p_docs[@]}"; then
      docs_files=$((docs_files + 1))
      continue
    fi
  fi
  code_lines=$((code_lines + lines))
  code_files=$((code_files + 1))
  if [ "$path" = "$config_path" ] || matches "$lower" "${p_sensitive[@]}"; then
    sensitive_lines=$((sensitive_lines + lines))
    sensitive_files=$((sensitive_files + 1))
  fi
done < <(git diff --numstat -z -M "$mb" HEAD)

# --- Decide -------------------------------------------------------------------
if [ "$code_lines" -ge "$council_lines" ]; then
  tier=council
  reason="$code_lines changed lines of code (council from $council_lines)"
elif [ "$sensitive_lines" -ge "$sensitive_council" ]; then
  tier=council
  reason="$sensitive_lines changed lines on sensitive paths (council from $sensitive_council)"
elif [ "$code_lines" -gt "$none_max" ]; then
  tier=single
  reason="$code_lines changed lines of code"
elif [ "$sensitive_files" -gt 0 ]; then
  tier=single
  reason="a change on a sensitive path"
elif [ "$docs_review_files" -gt 0 ]; then
  tier=single
  reason="a design spec, plan or public text changed"
elif [ "$code_lines" -gt 0 ]; then
  tier=none
  reason="$code_lines changed lines of code (review from $((none_max + 1)))"
elif [ "$total_files" -eq 0 ]; then
  tier=none
  reason="no committed change against $base"
else
  tier=none
  reason="docs only"
fi

case "$tier" in
  council) roles="council-1 council-2" ;;
  single) roles="reviewer" ;;
  *) roles="none" ;;
esac

printf 'tier: %s\n' "$tier"
printf 'reason: %s\n' "$reason"
printf 'roles: %s\n' "$roles"
printf 'counted: %s lines in %s files, %s lines on sensitive paths\n' \
  "$code_lines" "$code_files" "$sensitive_lines"
printf 'not counted: %s docs files, %s spec or public text files, %s ignored or binary files\n' \
  "$docs_files" "$docs_review_files" "$ignored_files"
printf 'base: %s (%s)\n' "$base" "${mb:0:7}"
printf 'merge: %s\n' "$merge_mode"
printf 'docs: %s\n' "$docs_mode"
printf 'settings: %s\n' "$config_source"
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
  printf 'note: uncommitted changes are not counted\n'
fi
