#!/usr/bin/env bash
# Harness adapter: Cursor CLI (cursor-agent).
# Contract: review <worktree> <base-ref> <outdir> | fix <worktree> <outdir>
set -euo pipefail

MODEL="${REVIEW_MODEL:-grok-4.7-high-fast}"

# --trust is required for ANY non-interactive run: without it cursor-agent
# stops on "Workspace Trust Required" and writes no output at all. It only
# says "this directory may be operated on"; it does not by itself let the
# agent run commands without approval.
#
# The fix pass additionally needs an approval mode that lets the agent edit
# without a human at the keyboard. As with the codex adapter, this file does
# not choose that for you — set REVIEW_APPROVAL to --force or --yolo if you
# want the fix pass to run unattended.
APPROVAL="${REVIEW_APPROVAL:-}"

verb="$1"
wt="$2"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "$verb" in
  review)
    wt="$(cd "$wt" && pwd)"
    base="$3"
    out="$(cd "$4" && pwd)"
    # cursor-agent has no built-in review verb, so the diff is materialised
    # and handed to it, and the pass runs read-only via --mode ask.
    #
    # NOT --mode plan: it is read-only too, but on a real review prompt it
    # returns an empty result (1 byte after ~5 minutes) while short prompts
    # and tool-using prompts both answer fine — plan mode appears to emit a
    # plan artifact rather than printed text. --mode ask returns the prose.
    # Verified 2026-08-28 against the same prompt and diff.
    git -C "$wt" --no-pager diff --no-ext-diff "$base"...HEAD >"$out/diff.patch"
    # cursor-agent runs the hooks in its workspace's .cursor/hooks.json, and
    # the checkout is PR-controlled, so the review starts in an empty
    # directory. The session rules travel in the prompt for the same reason.
    neutral=$(mktemp -d)
    trap 'rmdir "$neutral" 2>/dev/null || true' EXIT
    ( cd "$neutral" && cursor-agent -p --trust --mode ask --model "$MODEL" \
        --output-format text \
        "$(grep -v "^The repository's own instructions" "$here/../prompts/agents-review.md")

$(cat "$here/../prompts/review.md")

The pull request checkout is at $wt (base: $base). The diff under review is
in $out/diff.patch. Read it, and whatever surrounding source you need to
judge it, by absolute path." \
        </dev/null >"$out/review.md" 2>"$out/review.err" )
    ;;
  fix)
    out="$3"
    # shellcheck disable=SC2086  # APPROVAL is deliberately word-split.
    ( cd "$wt" && cursor-agent -p --trust $APPROVAL --model "$MODEL" \
        --output-format text \
        "$(cat "$here/../prompts/fix.md")" \
        </dev/null >"$out/fix.md" 2>"$out/fix.err" )
    ;;
  *)
    echo "unknown verb: $verb" >&2
    exit 2
    ;;
esac
