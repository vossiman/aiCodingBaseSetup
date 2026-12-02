// dev-process-gate.js: OpenCode plugin that runs the shared dev process gate.
//
// Managed by the aiCodingBaseSetup blueprint
// (configs/opencode/plugins/dev-process-gate.js); aicoding-sync overwrites
// local edits, so change it there, via PR.
//
// A shim with no rules of its own: shell calls that run gh and the T3 Code
// pull request tools go to configs/claude/hooks/dev-process-gate.sh, and a
// deny is thrown back to OpenCode.
//
// One file loads on OpenCode v1 and v2, so the default export carries both
// entry points. A named export would break v2, which allows only the default.

import { execFile } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"

const HOOK = path.join(os.homedir(), ".claude", "hooks", "dev-process-gate.sh")

// The call in the hook's words, or undefined when the gate has no say in it.
function toHookInput(tool, args, base) {
  const a = args && typeof args === "object" ? args : {}
  const name = String(tool)
  if (/^(bash|shell)$/i.test(name)) {
    if (typeof a.command !== "string" || !/\bgh\b[^]*\bpr\b/.test(a.command)) return undefined
    const cwd = typeof a.workdir === "string" ? path.resolve(base, a.workdir) : base
    return { tool_name: "Bash", tool_input: { command: a.command }, cwd }
  }
  if (!/pull_request_(create|merge)$/.test(name)) return undefined
  return { tool_name: name, tool_input: a, cwd: base }
}

// Asynchronous: one OpenCode process serves every session.
function runGate(phase, payload) {
  return new Promise((resolve) => {
    const options = {
      encoding: "utf8",
      timeout: 60000,
      cwd: fs.existsSync(payload.cwd) ? payload.cwd : undefined,
    }
    const child = execFile("bash", [HOOK, "opencode", phase], options, (error, stdout) => {
      try {
        resolve(error || !stdout ? undefined : JSON.parse(stdout))
      } catch {
        resolve(undefined)
      }
    })
    child.stdin?.on("error", () => {})
    child.stdin?.end(JSON.stringify(payload))
  })
}

async function before(session, tool, args, dir) {
  const payload = toHookInput(tool, args, dir || process.cwd())
  if (!payload) return
  const answer = await runGate("pre", { ...payload, session_id: await session() })
  const decision = answer?.hookSpecificOutput
  if (decision?.permissionDecision === "deny") throw new Error(String(decision.permissionDecisionReason ?? "blocked"))
  if (answer?.systemMessage) console.error(answer.systemMessage)
}

async function after(session, tool, args, response, dir, failed) {
  const payload = toHookInput(tool, args, dir || process.cwd())
  if (!payload) return
  await runGate("post", {
    ...payload,
    session_id: await session(),
    tool_response: response,
    hook_event_name: failed ? "PostToolUseFailure" : "PostToolUse",
  })
}

// A child session's PR counts as its parent's, as on the other harnesses.
async function rootSession(id, get) {
  for (let depth = 0; depth < 5; depth++) {
    let info
    try {
      info = await get(id)
    } catch {
      return id
    }
    if (typeof info?.parentID !== "string" || !info.parentID) return id
    id = info.parentID
  }
  return id
}

// OpenCode v1 runs `server`, v2 runs `setup`; each ignores the other key.
export default {
  id: "aicoding-dev-process-gate",
  server: async (input) => {
    const dir = input?.directory
    const session = (id) => () =>
      rootSession(id, async (sessionID) => (await input?.client?.session?.get({ path: { id: sessionID } }))?.data)
    return {
      "tool.execute.before": async (call, output) =>
        before(session(call?.sessionID), call?.tool, output?.args, dir),
      "tool.execute.after": async (call, output) =>
        after(session(call?.sessionID), call?.tool, call?.args, output, dir),
    }
  },
  setup: async (ctx) => {
    const dir = ctx?.location?.directory
    const session = (id) => () => rootSession(id, async (sessionID) => ctx?.session?.get({ sessionID }))
    await ctx.tool.hook("execute.before", (event) =>
      before(session(event?.sessionID), event?.tool, event?.input, dir))
    await ctx.tool.hook("execute.after", (event) => {
      const { input, ...response } = event ?? {}
      return after(session(event?.sessionID), event?.tool, input, response, dir, event?.status === "error")
    })
  },
}
