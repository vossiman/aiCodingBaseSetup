#!/usr/bin/env bash
# Print the review tier for the change on HEAD: none, single or council.
#   tier.sh [--base REF] [--since REV] [repo-dir]
# The change is the diff from the merge base of REF and HEAD to HEAD. REF
# defaults to origin's default branch; pass --base origin/<branch> for a PR
# that targets another branch, and fetch first. --since REV counts from REV
# instead, for work added after a review. Uncommitted work is not counted.
#
# Thresholds, path lists and the merge and docs modes come from
# dev-process-lite/routes.default.json, overridden key by key by the repo's
# .dev-process/routes.json AS IT IS ON REF, the target branch: a change cannot
# lower its own tier or switch its own merge mode, and an opt-out that landed
# on the target after the branch was cut still counts. Touching that file or
# .gitattributes counts as a sensitive change.
#
# Output: "key: value" lines, "tier: <none|single|council>" first.
# Exit 2 with one "blocked: ..." line when the tier cannot be worked out.
# Nothing here talks to a model or to GitHub.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
default_file="$here/../dev-process-lite/routes.default.json"
config_path=".dev-process/routes.json"

block() { printf 'blocked: %s\n' "$*" >&2; exit 2; }

# No git hooks: with a repo-relative core.hooksPath a checkout's own
# post-index-change would run at `git status` (see handback.sh).
export GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+$GIT_CONFIG_PARAMETERS }'core.hooksPath=/dev/null'"

base=""
since=""
repo="."
while [ $# -gt 0 ]; do
  case "$1" in
    --base) base="${2:?--base needs a ref}"; shift 2 ;;
    --since) since="${2:?--since needs a commit}"; shift 2 ;;
    -h|--help) sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) block "unknown option '$1'" ;;
    *) repo="$1"; shift ;;
  esac
done

command -v jq >/dev/null 2>&1 || block "jq is not installed"
[ -f "$default_file" ] || block "no default table at $default_file"
cd "$repo" 2>/dev/null || block "no such directory: $repo"
git rev-parse --show-toplevel >/dev/null 2>&1 || block "not inside a git repository"
cd "$(git rev-parse --show-toplevel)"

# --- Base, and where counting starts --------------------------------------------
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
base_sha=$(git rev-parse --verify --quiet "$base^{commit}") || block "base '$base' is not a commit"
if [ -n "$since" ]; then
  start=$(git rev-parse --verify --quiet "$since^{commit}") || block "--since '$since' is not a commit"
  git merge-base --is-ancestor "$start" HEAD 2>/dev/null || block "--since '$since' is not an ancestor of HEAD"
else
  start=$(git merge-base "$base_sha" HEAD 2>/dev/null) || block "no merge base between '$base' and HEAD"
fi

# --- Settings, from the target branch -------------------------------------------
repo_json='{}'
config_source="defaults"
if git cat-file -e "$base_sha:$config_path" 2>/dev/null; then
  repo_json=$(git show "$base_sha:$config_path") || block "cannot read $config_path on $base"
  config_source="$config_path on $base (${base_sha:0:7})"
  # A present key with a wrong value blocks; it never falls back to a default.
  jq -e '
      def patterns: type == "array" and all(.[]; type == "string");
      def number_if(k): (has(k) | not) or (.[k] | type == "number" and . >= 1);
      def patterns_if(k): (has(k) | not) or (.[k] | patterns);
      type == "object"
      and ((has("merge") | not) or (.merge | IN("auto", "ask")))
      and ((has("docs") | not) or (.docs | IN("pr", "main")))
      and ((has("review") | not) or (.review | type == "object"
            and ((has("none_max_lines") | not) or (.none_max_lines | type == "number" and . >= 0))
            and number_if("council_lines")
            and number_if("sensitive_council_lines")
            and patterns_if("sensitive") and patterns_if("docs") and patterns_if("docs_as_code")
            and patterns_if("docs_review") and patterns_if("ignore")))
    ' >/dev/null 2>&1 <<<"$repo_json" \
    || block "merge, docs or review settings in $config_source are invalid"
fi
settings=$(jq -c --argjson r "$repo_json" '
    {merge: (if $r | has("merge") then $r.merge else .merge end),
     docs: (if $r | has("docs") then $r.docs else .docs end),
     review: (.review + ($r.review // {}))}
  ' "$default_file") || block "$default_file is not valid JSON"
jq -e '
    def patterns: type == "array" and all(.[]; type == "string");
    (.merge | IN("auto", "ask")) and (.docs | IN("pr", "main"))
    and (.review | (.none_max_lines | type == "number" and . >= 0)
         and (.council_lines | type == "number" and . >= 1)
         and (.sensitive_council_lines | type == "number" and . >= 1)
         and (.sensitive | patterns) and (.docs | patterns) and (.docs_as_code | patterns)
         and (.docs_review | patterns) and (.ignore | patterns))
  ' >/dev/null 2>&1 <<<"$settings" \
  || block "merge, docs or review settings in $default_file are invalid"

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

# class_of <path>: sets `class` (3 code, 2 spec or public text, 1 plain docs,
# 0 ignored) and `sensitive` (1 or 0).
class_of() {
  local lower=${1,,}
  sensitive=0
  if [ "$1" = "$config_path" ] || [ "${1##*/}" = .gitattributes ]; then
    class=3; sensitive=1
    return
  fi
  if matches "$lower" "${p_ignore[@]}"; then
    class=0
  elif matches "$lower" "${p_docs_as_code[@]}"; then
    class=3
  elif matches "$lower" "${p_docs[@]}"; then
    if matches "$lower" "${p_docs_review[@]}"; then class=2; else class=1; fi
  else
    class=3
  fi
  if [ "$class" -eq 3 ] && matches "$lower" "${p_sensitive[@]}"; then sensitive=1; fi
}

# --- Count ----------------------------------------------------------------------
# Nothing a change does may hide its lines. Attributes come from the target
# branch (--attr-source, git 2.40 or newer), so its own .gitattributes cannot
# call a file binary; -a counts files that only look binary by content; no
# external diff or textconv runs. A failing git must block, so the diff goes
# to a file first.
numstat=$(mktemp)
trap 'rm -f "$numstat"' EXIT
git --attr-source="$base_sha" diff --numstat -z -M -a --no-ext-diff --no-textconv "$start" HEAD \
  > "$numstat" 2>/dev/null \
  || block "git could not produce the diff from ${start:0:7} to HEAD (needs git 2.40 or newer)"

code_lines=0 code_files=0 sensitive_lines=0 sensitive_files=0
docs_files=0 docs_review_files=0 ignored_files=0 total_files=0

while IFS= read -r -d '' record; do
  # "added<TAB>deleted<TAB>path"; the path may hold tabs or newlines.
  added=${record%%$'\t'*}
  rest=${record#*$'\t'}
  deleted=${rest%%$'\t'*}
  path=${rest#*$'\t'}
  old=""
  if [ -z "$path" ]; then
    # A rename: the old and the new path follow as two more fields.
    IFS= read -r -d '' old || block "the diff ended inside a rename record"
    IFS= read -r -d '' path || block "the diff ended inside a rename record"
  fi
  total_files=$((total_files + 1))
  if ! [[ "$added" =~ ^[0-9]+$ && "$deleted" =~ ^[0-9]+$ ]]; then
    # "-": binary by the target branch's own attributes.
    ignored_files=$((ignored_files + 1))
    continue
  fi
  lines=$((added + deleted))

  class_of "$path"
  file_class=$class file_sensitive=$sensitive
  if [ -n "$old" ]; then
    # A rename takes the stronger class of its two ends.
    class_of "$old"
    [ "$class" -le "$file_class" ] || file_class=$class
    [ "$sensitive" -eq 0 ] || file_sensitive=1
  fi

  case "$file_class" in
    0) ignored_files=$((ignored_files + 1)) ;;
    1) docs_files=$((docs_files + 1)) ;;
    2) docs_review_files=$((docs_review_files + 1)) ;;
    3)
      code_lines=$((code_lines + lines))
      code_files=$((code_files + 1))
      if [ "$file_sensitive" -eq 1 ]; then
        sensitive_lines=$((sensitive_lines + lines))
        sensitive_files=$((sensitive_files + 1))
      fi
      ;;
  esac
done < "$numstat"

docs_only=no
if [ "$docs_files" -gt 0 ] && [ "$docs_files" -eq "$total_files" ]; then docs_only=yes; fi

# --- Decide ---------------------------------------------------------------------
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
  reason="no committed change since ${start:0:7}"
elif [ "$docs_only" = yes ]; then
  tier=none
  reason="docs only"
else
  tier=none
  reason="no counted lines (lockfiles, binaries, renames or mode changes)"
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
printf 'not counted: %s docs files, %s spec or public text files, %s ignored files\n' \
  "$docs_files" "$docs_review_files" "$ignored_files"
printf 'docs-only: %s\n' "$docs_only"
printf 'base: %s (%s), counted from %s\n' "$base" "${base_sha:0:7}" "${start:0:7}"
printf 'merge: %s\n' "$merge_mode"
printf 'docs: %s\n' "$docs_mode"
printf 'settings: %s\n' "$config_source"
if [ -n "$(git --no-optional-locks status --porcelain 2>/dev/null)" ]; then
  printf 'note: uncommitted changes are not counted\n'
fi
