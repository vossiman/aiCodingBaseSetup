#!/usr/bin/env bash
set -u
# kanban-work runs from an immutable, digest-checked release: no bytecode.
export PYTHONDONTWRITEBYTECODE=1
if [ "$1" = antigravity ]; then
  # agy denies the tool when a PreToolUse hook fails, times out or prints any
  # object without a decision, so a broken bridge must stay silent.
  if out=$(timeout 25 "$HOME/.local/bin/kanban-work" hook --harness "$1" --event "$2" 2>/dev/null); then
    [ -z "$out" ] || printf '%s\n' "$out"
  elif [ "$2" != PreToolUse ]; then
    echo '{}'
  fi
  exit 0
fi
exec "$HOME/.local/bin/kanban-work" hook --harness "$1" --event "$2"
