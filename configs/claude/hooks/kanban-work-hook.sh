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
  # Codex runs this beside the hooks that can deny and sends no PostToolUse
  # for a call one of them denied, so such a call would stay open and defer
  # Stop for up to two hours. Both are rerun here: neither changes anything
  # on a second run. Each is capped well inside this hook's 10 s timeout; a
  # slow or failed check records the call as before.
  payload=$(cat; printf x); payload=${payload%x}
  hooks=$(dirname "$0")
  for check in "bw-deny-files.sh" "dev-process-gate.sh codex pre"; do
    set -- $check
    [ -f "$hooks/$1" ] || continue
    if printf '%s' "$payload" | timeout 3 bash "$hooks/$1" "${@:2}" 2>/dev/null \
        | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then
      exit 0
    fi
  done
  set -- codex PreToolUse
  printf '%s' "$payload" | "$HOME/.local/bin/kanban-work" hook --harness "$1" --event "$2"
  exit
fi
if [ "$1" = cursor ] && [ -n "${KANBAN_WORK_HANDLE:-}" ]; then
  jq -c --arg handle "$KANBAN_WORK_HANDLE" '. + {kanban_work_handle:$handle}' \
    | "$HOME/.local/bin/kanban-work" hook --harness "$1" --event "$2"
  exit
fi
exec "$HOME/.local/bin/kanban-work" hook --harness "$1" --event "$2"
