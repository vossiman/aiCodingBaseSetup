#!/usr/bin/env bash
# antigravity-guard.sh: Antigravity CLI (agy) PreToolUse hook.
#
# Managed by the aiCodingBaseSetup blueprint
# (configs/claude/hooks/antigravity-guard.sh); aicoding-sync overwrites local
# edits, so change it there, via PR.
#
# A shim with no rules of its own: it hands the call to bw-deny-files.sh and
# translates a deny into agy's format. No output leaves agy's own approval
# flow untouched ("{}" would deny, "allow" would skip its prompts). agy blocks
# the tool when the hook exits non-zero, so every internal error fails closed.
set -u

HOOK="$(dirname -- "${BASH_SOURCE[0]}")/bw-deny-files.sh"
fail() { echo "antigravity-guard: $1" >&2; exit 2; }

input=$(cat)
# A call this shim cannot read would otherwise pass unchecked.
jq -e 'type == "object" and (.toolCall | type == "object")
  and (.toolCall.name | type == "string" and . != "")
  and (.toolCall.args | type == "object" or type == "null")
  and (.toolCall.name != "run_command" or (.toolCall.args.CommandLine | type == "string"))' \
  >/dev/null 2>&1 <<<"$input" || fail "unreadable hook input"
# Relative names in shell text resolve against the hook's own directory.
cwd=$(jq -r '[.toolCall.args.Cwd?, .cwd?] | map(select(type == "string" and . != "")) | first // empty' <<<"$input")
[[ -z "$cwd" ]] || cd -- "$cwd" 2>/dev/null || :

check() {
  local out reason
  out=$(bash "$HOOK" <<<"$1") || fail "deny hook failed"
  [[ -n "$out" ]] || return 0
  reason=$(jq -r 'select(.hookSpecificOutput.permissionDecision == "deny")
    | .hookSpecificOutput.permissionDecisionReason // "blocked"' <<<"$out") || fail "unreadable deny hook output"
  [[ -n "$reason" ]] || return 0
  jq -nc --arg r "$reason" '{decision:"deny",reason:$r}'
  exit 0
}

# Shell text goes through as Bash. Every path-named argument is checked both
# as a file read and as a search root, whatever the tool is called, so a
# renamed or new agy tool stays covered. MCP arguments are left alone, as on
# the other harnesses.
calls=$(jq -c --arg cwd "$cwd" '
  # file: URLs in any spelling: one or more slashes, any case, a host, a query
  # or fragment, percent-encoding.
  def fileurl: test("^file:/"; "i");
  def unpercent: gsub("%(?<h>[0-9A-Fa-f]{2})"; .h | ascii_downcase | explode
    | map(if . > 96 then . - 87 else . - 48 end) | [.[0] * 16 + .[1]] | implode);
  def localpath: if fileurl then sub("^file:(//[^/]*)?/+"; "/"; "i") | sub("[?#].*$"; "") | unpercent else . end;
  .toolCall as $t
  | select($t.name != "call_mcp_tool" and ($t.name | startswith("mcp_") | not))
  | [$t.args // {} | .. | objects | to_entries[] | select(.value | type == "string" and . != "")] as $a
  | (($a[] | select(.key | test("^(commandline|command|input)$"; "i"))
      | {tool_name: "Bash", tool_input: {command: .value}, cwd: $cwd}),
     ($a[] | select((.key | test("(path|file|directory|dir|uri)$"; "i")) or ((.key | test("url$"; "i")) and (.value | fileurl)))
      | (.value | localpath
          | if $cwd == "" or test("^[/~]") then . else "\($cwd)/\(.)" end) as $p
      | {tool_name: "Read", tool_input: {file_path: $p}},
        {tool_name: "Grep", tool_input: {path: $p}}))' <<<"$input") || fail "unreadable tool call"

while IFS= read -r call; do
  [[ -z "$call" ]] || check "$call"
done <<<"$calls"
exit 0
