#!/usr/bin/env bash
# Harness adapter: Antigravity CLI (agy). Review only.
# Contract: review <worktree> <base-ref> <outdir> | fix <worktree> <outdir>
set -euo pipefail

MODEL="${REVIEW_MODEL:-gemini-4-neon}"
# A selector with the effort in its name (gemini-4-neon-xhigh) takes no flag.
if [ -n "${REVIEW_MODEL:-}" ]; then
  EFFORT="${REVIEW_EFFORT:-}"
else
  EFFORT="${REVIEW_EFFORT:-high}"
fi
# The reviewer prompt inlines whole diffs; keep it out of the memory router.
export MEMORY_HINT=off

verb="$1"
wt="$2"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "$verb" in
  review)
    base="$3"
    out="$4"
    git -C "$wt" --no-pager diff "$base"...HEAD >"$out/diff.patch"
    effort_args=()
    [ -z "$EFFORT" ] || effort_args=(--effort "$EFFORT")
    # Plan mode is read-only. -p takes the prompt as its value, so it goes last.
    ( cd "$wt" && agy --model "$MODEL" "${effort_args[@]}" --mode plan \
        --output-format text -p "$(cat "$here/../prompts/review.md")

The diff under review is in .review-round/diff.patch (base: $base). Read it,
and the surrounding source you need, with your file-reading tools only. Do not
run shell commands or MCP tools: this session is read-only, and such a call
ends it with no output. Print your findings as your answer; do not write a
plan artifact." \
        </dev/null >"$out/review.md" 2>"$out/review.err" )
    # A denied tool call ends plan mode with exit 0 and no output.
    if [ ! -s "$out/review.md" ]; then
      echo "antigravity adapter: agy printed no review (usually a denied shell or MCP tool call)" >>"$out/review.err"
      exit 1
    fi
    ;;
  fix)
    echo 'Antigravity is review-only: its headless edit mode is unconfined' >&2
    exit 1
    ;;
  *)
    echo "unknown verb: $verb" >&2
    exit 2
    ;;
esac
