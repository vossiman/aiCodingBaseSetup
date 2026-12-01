// dev-process-gate.ts: pi extension that runs the shared dev process gate.
//
// Managed by the aiCodingBaseSetup blueprint
// (configs/pi/extensions/dev-process-gate.ts); aicoding-sync overwrites local
// edits, so change it there, via PR.
//
// A shim with no rules of its own: shell calls that run gh and the T3 Code
// pull request tools go to configs/claude/hooks/dev-process-gate.sh.

import { spawnSync } from "node:child_process";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const HOOK = "{{HOME}}/.claude/hooks/dev-process-gate.sh";

type Call = { toolName: string; input: Record<string, unknown> };

// The call in the hook's words, or undefined when the gate has no say in it.
export function toHookInput(call: Call): Record<string, unknown> | undefined {
  if (call.toolName.toLowerCase() === "bash") {
    const { command } = call.input;
    return typeof command === "string" && /\bgh\b[^]*\bpr\b/.test(command)
      ? { tool_name: "Bash", tool_input: { command } }
      : undefined;
  }
  return /pull_request_(create|merge)$/.test(call.toolName)
    ? { tool_name: call.toolName, tool_input: call.input }
    : undefined;
}

export function runGate(phase: "pre" | "post", payload: Record<string, unknown>) {
  const result = spawnSync("bash", [HOOK, "pi", phase], {
    input: JSON.stringify(payload),
    encoding: "utf8",
    timeout: 60000,
  });
  if (result.status !== 0 || !result.stdout) return undefined;
  try {
    return JSON.parse(result.stdout);
  } catch {
    return undefined;
  }
}

export default function (pi: ExtensionAPI) {
  pi.on("tool_call", async (event, ctx) => {
    const payload = toHookInput({ toolName: event.toolName, input: event.input as Record<string, unknown> });
    if (!payload) return undefined;
    const answer = runGate("pre", { ...payload, cwd: ctx.cwd, session_id: ctx.sessionManager.getSessionId() });
    const decision = answer?.hookSpecificOutput;
    if (decision?.permissionDecision === "deny") {
      return { block: true, reason: String(decision.permissionDecisionReason ?? "blocked") };
    }
    if (answer?.systemMessage && ctx.hasUI) ctx.ui.notify(String(answer.systemMessage), "warning");
    return undefined;
  });

  pi.on("tool_result", async (event, ctx) => {
    const payload = toHookInput({ toolName: event.toolName, input: event.input });
    if (!payload) return;
    runGate("post", {
      ...payload,
      cwd: ctx.cwd,
      session_id: ctx.sessionManager.getSessionId(),
      [event.isError ? "error" : "tool_response"]: event.content,
      hook_event_name: event.isError ? "PostToolUseFailure" : "PostToolUse",
    });
  });
}
