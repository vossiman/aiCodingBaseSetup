#!/usr/bin/env bash
# Print the review tier for the change on HEAD: none, single or council.
#   tier.sh [--base REF] [repo-dir]
# The change is the diff from the merge base of REF and HEAD to HEAD. REF
# defaults to origin's default branch (refs/remotes/origin/HEAD); pass
# --base origin/<branch> for a PR that targets another branch, and fetch
# first. Uncommitted work is not counted.
#
# It fails safe. Only files on the plain-docs list are left out of the count;
# any other file is code, Markdown included. A file git cannot count, a
# sensitive path and a spec or public text each need a review at any size. A
# setting it does not know, a base it would have to guess and a failing git
# all block.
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
# Nothing here talks to a model or to GitHub. Needs git 2.41 or newer and jq.
# It avoids bash 4 features (mapfile, namerefs, case conversion) for the
# stock bash 3.2 on macOS; that has not been tested on a Mac.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
default_file="$here/../dev-process-lite/routes.default.json"
config_path=".dev-process/routes.json"

block() { printf 'blocked: %s\n' "$*" >&2; exit 2; }

# No git hooks: with a repo-relative core.hooksPath a checkout's own
# post-index-change would run at `git status` (see handback.sh).
export GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+$GIT_CONFIG_PARAMETERS }'core.hooksPath=/dev/null'"

base=""
repo="."
while [ $# -gt 0 ]; do
  case "$1" in
    --base)
      [ $# -ge 2 ] && [ -n "$2" ] || block "--base needs a ref"
      base=$2; shift 2 ;;
    -h|--help) sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) block "unknown option '$1'" ;;
    *) repo="$1"; shift ;;
  esac
done

command -v jq >/dev/null 2>&1 || block "jq is not installed"
[ -f "$default_file" ] || block "no default table at $default_file"
cd "$repo" 2>/dev/null || block "no such directory: $repo"
git rev-parse --show-toplevel >/dev/null 2>&1 || block "not inside a git repository"
cd "$(git rev-parse --show-toplevel)"

# --- Base -----------------------------------------------------------------------
# Never guessed: a repo whose default is not main may still have a main.
if [ -z "$base" ]; then
  base=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  [ -n "$base" ] || block "origin's default branch is not set here; pass --base origin/<branch>, or set it once with: git remote set-head origin -a"
fi
base_sha=$(git rev-parse --verify --quiet "$base^{commit}") || block "base '$base' is not a commit"
start=$(git merge-base "$base_sha" HEAD 2>/dev/null) || block "no merge base between '$base' and HEAD"

# --- Settings, from the target branch -------------------------------------------
repo_json='{}'
config_source="defaults"
# Absent means the tree does not list it. A listed file that cannot be read
# (a partial clone, offline) blocks: it may hold the repo's opt-out.
listed=$(git ls-tree "$base_sha" -- "$config_path" 2>/dev/null) || block "cannot list $base"
if [ -n "$listed" ]; then
  repo_json=$(git show "$base_sha:$config_path" 2>/dev/null) || block "cannot read $config_path on $base"
  config_source="$config_path on $base (${base_sha:0:7})"
  # An unknown key or a wrong value blocks; neither ever becomes a default.
  jq -e '
      def patterns: type == "array" and all(.[]; type == "string");
      def number_if(k; min): (has(k) | not) or (.[k] | type == "number" and . >= min);
      def patterns_if(k): (has(k) | not) or (.[k] | patterns);
      type == "object"
      and ((keys - ["_comment", "docs", "merge", "review", "routes", "version"]) == [])
      and ((has("merge") | not) or (.merge | IN("auto", "ask")))
      and ((has("docs") | not) or (.docs | IN("pr", "main")))
      and ((has("review") | not) or (.review | type == "object"
            and ((keys - ["council_lines", "docs", "docs_as_code", "docs_review", "ignore",
                          "none_max_lines", "sensitive", "sensitive_council_lines"]) == [])
            and number_if("none_max_lines"; 0) and number_if("council_lines"; 1)
            and number_if("sensitive_council_lines"; 1)
            and patterns_if("sensitive") and patterns_if("docs") and patterns_if("docs_as_code")
            and patterns_if("docs_review") and patterns_if("ignore")))
    ' >/dev/null 2>&1 <<<"$repo_json" \
    || block "merge, docs or review settings in $config_source are invalid or misspelled"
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

# One lower-cased pattern per line.
patterns_of() { jq -r --arg k "$1" '.review[$k][] | ascii_downcase' <<<"$settings"; }
p_sensitive=$(patterns_of sensitive)
p_docs=$(patterns_of docs)
p_docs_as_code=$(patterns_of docs_as_code)
p_docs_review=$(patterns_of docs_review)
p_ignore=$(patterns_of ignore)

# matches <lower-cased path> <pattern list>: glob match; "*" also matches "/".
matches() {
  local pattern
  while IFS= read -r pattern; do
    [ -n "$pattern" ] || continue
    # shellcheck disable=SC2053
    [[ "$1" == $pattern ]] && return 0
  done <<<"$2"
  return 1
}

# class_of <path>: sets
#   class         3 code, 1 plain docs, 0 not counted (lockfile, image)
#   sensitive     1 when the path is on the sensitive list, in any format
#   needs_review  1 for a sensitive path and for a spec, plan or public text
# Plain docs are a list, not a file type: a file is code unless the docs list
# names it and the instruction list does not.
class_of() {
  local lower
  lower=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  sensitive=0 needs_review=0
  if [ "$1" = "$config_path" ] || [ "${1##*/}" = .gitattributes ]; then
    class=3; sensitive=1; needs_review=1
    return
  fi
  if matches "$lower" "$p_sensitive"; then sensitive=1; needs_review=1; fi
  if matches "$lower" "$p_docs_review"; then needs_review=1; fi
  if matches "$lower" "$p_ignore"; then
    class=0
  elif matches "$lower" "$p_docs" && ! matches "$lower" "$p_docs_as_code"; then
    class=1
  else
    class=3
  fi
}

# --- Count ----------------------------------------------------------------------
# Attributes come from the target branch (--attr-source), so a change's own
# .gitattributes cannot call a file binary; submodule pins always show; no
# external diff or textconv runs. A failing git must block, so the diff goes
# to a file first.
numstat=$(mktemp)
trap 'rm -f "$numstat"' EXIT
git --attr-source="$base_sha" diff --numstat -z -M --no-ext-diff --no-textconv \
  --ignore-submodules=none "$start" HEAD > "$numstat" 2>/dev/null \
  || block "git could not produce the diff from ${start:0:7} to HEAD (needs git 2.41 or newer)"

code_lines=0 code_files=0 sensitive_lines=0 sensitive_files=0
docs_files=0 review_files=0 uncounted_files=0 ignored_files=0 total_files=0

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

  class_of "$path"
  file_class=$class file_sensitive=$sensitive file_needs_review=$needs_review
  if [ -n "$old" ]; then
    # A rename takes the stronger class of its two ends.
    class_of "$old"
    [ "$class" -le "$file_class" ] || file_class=$class
    [ "$sensitive" -eq 0 ] || file_sensitive=1
    [ "$needs_review" -eq 0 ] || file_needs_review=1
  fi
  [ "$file_needs_review" -eq 0 ] || review_files=$((review_files + 1))

  if [[ "$added" =~ ^[0-9]+$ && "$deleted" =~ ^[0-9]+$ ]]; then
    lines=$((added + deleted))
  else
    # "-": git cannot count this file (binary content, UTF-16 text). Unless
    # it is a known lockfile or image type, it needs a review.
    lines=0
    [ "$file_class" -eq 0 ] || { file_class=3; uncounted_files=$((uncounted_files + 1)); }
  fi

  case "$file_class" in
    0) ignored_files=$((ignored_files + 1)) ;;
    1) docs_files=$((docs_files + 1)) ;;
    3) code_lines=$((code_lines + lines)); code_files=$((code_files + 1)) ;;
  esac
  # A sensitive path counts toward the council in any format, docs included.
  if [ "$file_sensitive" -eq 1 ] && [ "$file_class" -ne 0 ]; then
    sensitive_lines=$((sensitive_lines + lines))
    sensitive_files=$((sensitive_files + 1))
  fi
done < "$numstat"

# Plain docs and nothing else, none of them a spec, public text or sensitive.
docs_only=no
if [ "$docs_files" -gt 0 ] && [ "$docs_files" -eq "$total_files" ] && [ "$review_files" -eq 0 ]; then
  docs_only=yes
fi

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
elif [ "$uncounted_files" -gt 0 ]; then
  tier=single
  reason="a file git cannot count (binary content or UTF-16)"
elif [ "$review_files" -gt 0 ]; then
  tier=single
  reason="a sensitive path, or a design spec, plan or public text changed"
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
  reason="no counted lines (lockfiles, images, renames or mode changes)"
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
printf 'not counted: %s docs files, %s ignored files\n' "$docs_files" "$ignored_files"
printf 'needs a review at any size: %s files\n' "$review_files"
printf 'docs-only: %s\n' "$docs_only"
printf 'base: %s (%s), counted from %s\n' "$base" "${base_sha:0:7}" "${start:0:7}"
printf 'head: %s\n' "$(git rev-parse --short=7 HEAD)"
printf 'merge: %s\n' "$merge_mode"
printf 'docs: %s\n' "$docs_mode"
printf 'settings: %s\n' "$config_source"
if [ -n "$(git --no-optional-locks status --porcelain 2>/dev/null)" ]; then
  printf 'note: uncommitted changes are not counted\n'
fi
