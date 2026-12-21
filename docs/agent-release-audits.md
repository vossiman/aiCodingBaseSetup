# Agent-CLI release audits

Recurring audit of the coding-agent CLIs this blueprint installs (claude,
codex, cursor-agent, opencode): what changed upstream since the last
checkpoint, measured against how `configs/` actually uses each tool.

## How to run the next audit

1. Read the checkpoint table below — audit only the gap from each CLI's
   "audited up to" version/date to its current release.
2. Sources: Claude Code `CHANGELOG.md` (anthropics/claude-code), openai/codex
   GitHub releases, Cursor CLI docs changelog (cursor.com/docs/cli/changelog —
   the main cursor.com/changelog barely covers the CLI), sst/opencode GitHub
   releases.
3. Focus: permission/approval/auto modes, subagent delegation, hooks, MCP,
   new config keys we don't set, deprecations of keys we do set.
4. **Verify before adopting**: research-agent reports have contained fabricated
   version attributions (see 2026-08-18 notes) — spot-check load-bearing
   claims against the primary changelog, and spike behavioral claims locally.
5. Record decisions here (adopted/skipped and why), update the checkpoint
   table, land config changes in the same PR.

## Checkpoint table

| CLI | Audited up to | Released | Audit date | Result |
| --- | --- | --- | --- | --- |
| claude | 2.1.234 | 2026-08-17 | 2026-08-18 | installed = latest |
| codex | 0.147.0 | 2026-08-07 | 2026-08-18 | installed = latest |
| cursor-agent | 2026.08.11-e8db854 | 2026-08-11 | 2026-08-18 | installed = latest |
| opencode | 1.18.18 | 2026-08-13 | 2026-08-18 | installed = latest |

## 2026-08-18 audit (window ≈ 2026-07-18 → 2026-08-18)

### codex 0.147.0 (window: 0.145.0, 0.146.0, 0.146.1, 0.147.0)

- **Regression found & fixed sync-side: trust_level writes are back.**
  0.147.0 auto-trusts local projects and persists `[projects."<dir>"]
  trust_level = "trusted"` into `config.toml` even with both
  `approval_policy` and `sandbox_mode` set (the 0.144-era suppression no
  longer holds; spike-verified 2026-08-18 with a fresh dir + `codex exec`).
  Handled in this repo: `compute_managed_hash` in `lib/blueprint-deploy.sh`
  strips `[projects.*]` sections before drift comparison (used by classify,
  deploy, and adopt), so these writes never count as drift. Side effect:
  when the blueprint config changes, redeploy wipes accumulated trust
  entries — harmless, codex re-adds them.
- **Adopted: `[features] multi_agent_v2 = true`** — codex-side subagent
  delegation (stabilized 0.145, default-off). Tunables live under `[agents]`
  (default subagent model/reasoning/concurrency) if ever needed.
- **notify/#11808**: closed upstream in favor of the `[hooks]` feature
  (stable + default-on in 0.147; events include `PermissionRequest`,
  `PreToolUse`, `Stop`, …). With `approval_policy = "never"` the missing
  approval-notification tier is moot; migrating agent-notify from `notify`
  to hooks is a candidate for a future change, not adopted now.
- Skipped/no action: granular `approval_policy = { granular = ... }` and
  `--approve-for-me` (don't change container posture);
  `approval_policy = "on-failure"` deprecated (we use `never`);
  `codex exec --full-auto` removed (unused here); MCP 2026-07-28 protocol
  opt-in flag; streamable-HTTP/OAuth MCP options (our 4 servers are stdio);
  experimental `memories` feature (**deliberately skip — conflicts with the
  wiki-based memory system**); agent plugins/marketplaces; `/import`.
  `status_line` item enum byte-identical 0.144.6→0.147.0, all our items
  valid. 0.147 code mode runs exclusively via the standalone host and
  prefers the bundled sidecar over external installs — the
  `_ensure_codex_code_mode_host` pairing (PR #75) still applies; re-check
  if code mode errors return.

### claude 2.1.234 (window: 2.1.214 → 2.1.234, 21 releases)

- **Auto-mode environment interview** (the prompt that triggered this
  audit): intended flow; it saves an `autoMode.environment` block into
  `~/.claude/settings.json`, which the auto-mode classifier consumes.
  Verified on this devbox: block content accurate, sync-safe (settings.json
  deploys as `merge`, user keys preserved), rebuild-safe (`~/.claude` is a
  host bind mount). Kept host-local, NOT upstreamed into
  `configs/claude/settings.json`: it is interview-derived and partly
  repo-specific; a fresh host should answer its own interview.
- **Adopted: `CLAUDE_CODE_ENABLE_TODO_TOOLS=1`** in settings `env` —
  2.1.233 removed todo/task-tracking tools (TaskCreate/…/TodoWrite) on
  Opus 4.8/Sonnet 5/Fable 5/Mythos 5+; this restores them (changelog-verified).
- Notable defaults changed (no action, awareness): 2.1.232 — subagent
  forking on by default (forks inherit full conversation + prompt cache) and
  non-teammate agent spawns in interactive sessions run in the background by
  default; 2.1.218 — `/code-review` runs as a background subagent; 2.1.234 —
  sessions auto-continue when a claude.ai usage limit resets (disable in
  `/config` if unwanted), and a fix for auto mode re-denying sandboxed
  network access after mid-session compaction (changelog-verified).
- 2.1.224 added sandbox credential-masking options (`extract`,
  `decode: "jwt"`, SigV4 re-signing; needs `network.tlsTerminate`) — skipped,
  the `bw-deny-files.sh` PreToolUse hook already guards the secrets path.
  **Correction 2026-08-21: that premise was false when written.** The hook
  self-disabled unless `BW_DENY_PATTERNS_FILE` was set, which only happens
  inside the bubblewrap sandbox — so in the container and on hosts it guarded
  nothing, and any agent could `cat ~/.aicodingsetup/.secrets.env`. Fixed by
  forking the hook to always enforce a built-in deny list (see README →
  Secrets). The skip itself still stands, but now on a true premise. Lesson:
  do not record a control as "already covered" without exercising it — feed
  the hook a sample tool call and read the decision it emits.
- Research-agent claims **refuted** during verification (recorded so the
  next audit doesn't re-import them): "2.1.222 fixed hook exit-code-2 /
  timeout / glob semantics" — not in the real changelog;
  `autoMode.classifyAllShell` / `sandbox.network.strictAllowlist` as
  in-window additions — not found in the window's changelog.

### cursor-agent 2026.08.11 (window releases: 2026-07-20, 2026-08-11)

- **Adopted: `approvalMode: "unrestricted"` + `autoAcceptWebSearch: true`**
  in `cli-config.json`. Container is the isolation boundary (same posture
  as codex). **Deny-rule safety spike-verified 2026-08-18**: with
  unrestricted mode active (both via `--force` and via the config key), a
  read of `~/.aicodingsetup/manifest.json` was still denied by the
  `permissions.deny` rules — deny is tool-level, not approval-mode-level.
  `autoAcceptWebSearch` (added 2026-07-13, default off) stops per-search
  prompts in all run modes.
- No action: sandbox.json read-access boundary + SOCKS git-over-SSH
  (2026-08-11) — only relevant under auto-review; subagents are file-based
  (`.cursor/agents/`, also discovers `.claude/agents`), nothing to enable in
  cli-config.json; headless runs now drain delegated subagents before exit;
  statusLine streaming-throttle fix benefits our custom statusline as-is;
  hooks (`.cursor/hooks.json`) exist but our Claude-side hooks cover the
  need. Operational note: project-level `.cursor/cli.json` may contain
  ONLY permissions; the CLI self-rewrites some cli-config.json fields
  (`model`, …) — the blueprint owns only its own keys, which merge-deploy
  already tolerates.

### opencode 1.18.18 (window: 1.18.4 → 1.18.18, 15 patch releases)

- **Adopted: `"doom_loop": "ask"`** under `permission` — the blanket
  `"*": "allow"` was silently disabling the repeated-identical-tool-call
  guard, which protects token spend, not the sandbox. (Blanket allow also
  overrides `.env`-read deny and outside-project ask — accepted, container
  is the boundary.)
- `permission: {"*": "allow"}` remains valid schema; zero permission-system
  changes in window. `agent: {}` harmless; per-agent `tools` booleans are
  deprecated in favor of per-agent `permission` (unused here).
- Model: kept `anthropic/claude-opus-5` on cost ($5/$25 vs Fable's $10/$50
  per Mtok at equal listed limits). Note: the models.dev registry's release
  dates suggested "Opus 5 is newer than Fable 5" — treat that as unreliable;
  cost is the actual rationale.
- No action: unknown top-level config fields no longer hard-fail parsing
  (1.18.16); MCP reconnect fixes (1.18.8–1.18.11) benefit our servers
  automatically; `share` stays at default `"manual"` (user chose not to
  disable); window was dominated by Desktop-app work.

## Out-of-band adoptions

Settings adopted outside an audit window. Listed here so a future audit
recognises them as deliberate rather than drift.

### Model refresh and council fallback (2026-12-21, claude 2.1.353, codex-cli 0.179.0, agy 1.6.1, cursor-agent 2026.12.15)

Checked against the installed CLIs and the vendors' model pages after
Claude Opus 5.6, Claude Sonnet 5.6 and GPT-6.3 Astra shipped.

- **Claude:** routes name the `opus` and `sonnet` aliases, so nothing is
  pinned. They resolve to 5.6 from Claude Code 2.1.354; 2.1.353 still gives
  5.5. Fable stays 5.2, Haiku 5.5.
- **Codex:** family `astra` resolves to `gpt-6.3-astra` with no change
  (`codex debug models`). There is no 6.3 Sol, so the seeded default stays
  `gpt-6.2-sol`. `gpt-5.6-sol` retires on 2026-12-23.
- **Antigravity:** Neon still leads and keeps the id `gemini-4-neon`. Google
  dropped version numbers with Gemini Helium (`gemini-helium`, 2026-12-18,
  the light model that replaces Hydrogen). `routes.sh` now resolves a family
  whose id has no version. agy 1.6.1 no longer lists Argon.
- **Grok:** 4.7 is still xAI's newest model; `xhigh` is its top effort in
  `cursor-agent --list-models`.
- **Council fallback (owner decision):** a council seat whose subscription
  is used up is replaced by the new `council-fallback` route, Grok at
  `xhigh` through Cursor. It exists in the Claude and Codex tables only: in
  a Cursor session Grok is the entry's own model. `routes.sh` lets Cursor
  hold this one seat and only with a Grok model, because Cursor serves
  several vendors.

### OpenCode v2 from GitHub releases instead of npm v1 (2026-11-22, opencode 2.3.2)

Owner decision. The updater used to install npm `opencode-ai`, which only
carries v1 (`latest` is 1.19.6). v2 is published as GitHub release archives
of `anomalyco/opencode` (with `SHA256SUMS`), on npm as `@opencode/cli`, and
in a Homebrew tap; the blueprint chose the GitHub archives, which ship one
self-contained binary and a checksum file. `lib/update-opencode.sh` now picks
the highest plain `v2.x.y` tag that is not a draft or prerelease, following
the API's Link header for a few pages (the repo's "Latest" flag can point at
a v1 release, so it is not used),
downloads the matching `opencode-linux-{x64,arm64}[-baseline][-musl].tar.gz`
plus `SHA256SUMS`, refuses a checksum mismatch or any archive that is not one
regular `opencode` file, probes `opencode --version`, and activates it like
Cursor. The binary sits at `node_modules/.bin/opencode`, the path npm v1
releases used, because activation only accepts a changed launcher whose
executable also exists in the old release; that is what lets an active v1
release hand over. A failed download keeps curl's last error in
`~/.local/state/aicoding/diagnostics/opencode-download.log`. `ensure_opencode` on a fresh machine calls the same adapter instead of
the `opencode.ai/install` script, which installs v1 into `~/.opencode/bin`.

v2 reads `update` (`disable|notify|auto`) and falls back to the deprecated
`autoupdate`, where `false` means disable; a personal `"update": "auto"`
would win. Its updater checks `OPENCODE_DISABLE_AUTOUPDATE` before either
(verified in the 2.3.2 binary), so the managed launcher always exports
`OPENCODE_DISABLE_AUTOUPDATE=1`. A bare `opencode update`/`upgrade` runs
`aicoding-auto-update --once`, `--help`/`-h` passes through (it only prints
usage), and a version or any other flag is refused unchanged. The Claude
launcher is unchanged.
The blueprint also owns `"autoupdate": false` as a fallback: v1 accepts that
key too, while an `update` key could fail a v1 config probe during the
switch. The config probe runs `opencode debug config --standalone` on v2
(the plain command starts or reuses the shared background server) with
throwaway state, cache and data dirs, `OPENCODE_DB` and
`OPENCODE_PTY_SOCKET_DIR` pointed into its scratch dir and
`OPENCODE_TEST_HOME` dropped, so an inherited live database is never
opened; plain on v1, and not at all offline.

The SQLite transcript redaction (`lib/redact-sqlite.py`) recognises the v2
store (`session_part` + `session_v2`) as well as v1 (`message` + `part`), and
scrubs both in a migrated database. Every TEXT column of the fresh 2.3.2
schema was audited; the user-content ones are scrubbed: `session_part.data`,
`session_v2` title/summary_diffs/metadata/revert/permission/idle_outcome,
`session_inbox.payload`, `job` title/output/error/recovery, `automation`
name/action/last_outcome/last_output/state, `kv.value`,
`permission.resource`, `project.commands`, `instruction_entry.value`,
`instruction_state` values and `instruction_blob.value`, plus the shared
`session_message` and `event`. Ids, paths, enums and OpenCode's own
credentials are left alone, and `blob` (binary, content-addressed) is not
rewritten.

The devbox image no longer runs `opencode.ai/install`: it seeds v2 from the
release archive with the same `SHA256SUMS` check, and the smoke test asserts
a v2 seed and no `~/.opencode/bin`. On containers built from older images,
the managed `env.sh` moves `~/.opencode/bin` (put first in `~/.bashrc` by the
v1 installer) to the end of PATH, so the managed launcher wins. Machines that still run v1 move to
v2 on their next updater pass. A Homebrew `opencode-v2` ahead of
`~/.local/bin` on PATH keeps shadowing the managed copy; uninstall it to use
the managed one.

### Codex and OpenCode default model `gpt-6.2-sol` (2026-11-22, codex-cli 0.171.0, opencode 2.3.2)

Replaces `gpt-6.1-sol` in `configs/codex/config.toml`,
`configs/opencode/opencode.json` and the review-by-harness Codex default.

Codex: `codex debug models` gives 6.2-sol the same 500,000 default and
872,000 max context as 6.1-sol, so the seeded budget is unchanged.

OpenCode: these machines use the ChatGPT login, which OpenCode runs as
`chatgpt-token-sharing` with a hard-coded model allowlist. **v2 needs 2.3.1
or newer** (anomalyco/opencode#64508 added GPT 6.2 Sol and Astra to it; 2.3.2
fixes 6.2 re-billing the system prompt as uncached input on every step). On
2.2.7, `opencode run -m openai/gpt-6.2-sol` fails with `Model unavailable`;
on 2.3.2 it answers. The running background service keeps the old binary
until it is restarted, so after an upgrade a plain `opencode run` can still
say `Model unavailable` while `opencode run --standalone` works. v1 (npm
`opencode-ai@1.19.6`, the devbox route) resolves the id but was not verified
end to end: its separate stored login was expired. models.dev gives 6.2-sol
the same 1,050,000 / 922,000 / 128,000 limits as 6.1-sol, so the `limit`
block carries over.

Both `model` keys are seeded (`configs/managed-config.json`). They are also
listed in `reseeded_keys`, so a machine whose `model` still equals an earlier
blueprint default (`gpt-6.1-sol` and older) moves to `gpt-6.2-sol` on its
next sync, even if that old value was set by hand; any other model stays.
The OpenCode reseed requires `opencode` 2.3.1+ and the Codex one
`codex` 0.171.0+, so a v1 or older v2 OpenCode keeps its working model.
The same check covers a first seed and a missing `model` key: a tool older
than the minimum gets the newest earlier default (`gpt-6.1-sol`, or
`openai/gpt-6.1-sol` for OpenCode), and a later sync moves it on once the
tool is upgraded.

### OpenCode default model `openai/gpt-6.1-sol` (2026-09-29, opencode 1.18.33)

Replaces `anthropic/claude-opus-5`, kept in the 1.18.18 audit on cost. That
id resolves only when OpenCode has an Anthropic provider signed in, and the
devboxes have none (`opencode models` lists only `opencode/*`,
`moonshotai/*` and `openai/*`). Every `opencode run` without `-m` failed
with `ProviderModelNotFoundError`, shown as "Unexpected server error".
`openai/gpt-6.1-sol` is the owner's choice (the newest Sol OpenCode lists)
and works with the OpenAI login these machines already have. At the time the merge deploy put the
blueprint's `model` over the user's. `model` is now seeded. Sync reseeds a
value only when it is listed in `reseeded_keys` (for OpenCode only
`openai/gpt-6.1-sol`, so `anthropic/claude-opus-5` is not moved), and only
when the installed CLI meets the version requirement (see the 2026-11-22
entry).
Pick another model per session with `-m` or `/models` in the TUI.
(AICODINGBASESETUP-85)

### `CLAUDE_CODE_SIMPLE_SYSTEM_PROMPT=0` (2026-08-28, claude 2.1.250)

Forces Claude Code's **long** system-prompt preset on every model. Claude
Code ships two presets and picks per model; Opus 5 gets the short one
(~11k chars), which omits nearly all the response-shaping rules, so the
`Concise` output style and CLAUDE.md's `Be concise` line had no scaffold to
reinforce. `"0"` is a supported override (verified against the 2.1.250
binary's selector); left unset the choice defers to a **server-side flag**,
so pinning it also prevents the default moving silently.

Trade-off, accepted: global key, so models already on the long preset are
unaffected and any on the short preset by design pay ~18k extra prompt
chars — cached, marginal.

**Do not remove without a replacement.** Full diagnosis, the binary's
selector, the evidence, and the two parked follow-ups (a model-conditional
`UserPromptSubmit` hook; a prune of the verification/self-check
instructions the Opus 5 guide says backfire) are in
[`docs/opus5-verbosity.md`](opus5-verbosity.md).
