#!/usr/bin/env bash
set -u
# kanban-work runs from an immutable, digest-checked release: no bytecode.
export PYTHONDONTWRITEBYTECODE=1
if [ "$1" = antigravity ]; then
  # agy denies the tool when a PreToolUse hook fails, times out or prints any
  # object without a decision, so a broken bridge must stay silent.
  # Prompts and tool arguments can exceed the bridge's stdin limit, so only
  # the fields it reads are passed on.
  fields='{hookEventName, conversationId, cwd, initialNumSteps, invocationNum, fullyIdle,
    error: ((.error // "") | tostring | .[0:64]),
    toolCall: (.toolCall | if type == "object" then
      {id, name, args: (.args | if type == "object" then {ServerName, ToolName} else null end)}
      else null end)}'
  if out=$(set -o pipefail; jq -c "$fields" | timeout 25 "$HOME/.local/bin/kanban-work" hook --harness "$1" --event "$2" 2>/dev/null); then
    [ -z "$out" ] || printf '%s\n' "$out"
  elif [ "$2" != PreToolUse ]; then
    echo '{}'
  fi
  exit 0
fi
if [ "$1" = codex ] && [ "$2" = PreToolUse ]; then
  # Codex runs this beside the deny hook and sends no PostToolUse for a call
  # that hook denied, so such a call would stay open and defer Stop for up to
  # two hours. The check is capped well inside this hook's 10 s timeout; a
  # slow or failed check records the call as before.
  payload=$(cat; printf x); payload=${payload%x}
  deny="$(dirname "$0")/bw-deny-files.sh"
  if [ -f "$deny" ] && printf '%s' "$payload" | timeout 3 bash "$deny" 2>/dev/null \
      | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then
    exit 0
  fi
  printf '%s' "$payload" | "$HOME/.local/bin/kanban-work" hook --harness "$1" --event "$2"
  exit
fi
exec "$HOME/.local/bin/kanban-work" hook --harness "$1" --event "$2"
