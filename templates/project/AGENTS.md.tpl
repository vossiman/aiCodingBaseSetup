# {{PROJECT_NAME}}

{{PURPOSE}}

## Working conventions (read before taking action)

This project uses the `aiCodingBaseSetup` project scaffold. A few conventions keep
the working set small and the history clean. They are **agent-agnostic** — they
apply whether you drive this repo with Claude Code, Codex, OpenCode, or Cursor
(every one of those reads this `AGENTS.md`).

### Document lifecycle — active/archive

All living project documents belong under `docs/`, split by category and by
lifecycle state:

- `docs/specs/active/` — designs currently guiding work
- `docs/plans/active/` — implementation plans currently being executed
- `docs/notes/active/` — WIP investigation notes

When a document's work is finished, flip its YAML frontmatter `status: active`
to `status: done`, then move it into the sibling `archive/` folder.

> Claude Code users: run `/housekeep` to sweep `status: done` docs automatically.
> With other agents, move done docs into `archive/` by hand (or via an
> equivalent command/script).

Every document in `docs/*/active/` should carry frontmatter:

```yaml
---
title: <short title>
status: active   # active | done
created: YYYY-MM-DD
---
```

### TODO.md stays short

`TODO.md` is for what's top-of-mind right now, not a backlog of everything you
might ever do. Keep it to ~10 lines per section. Completed items (`[x]`) with a
trailing `(YYYY-MM-DD)` date token older than 14 days can be pruned (Claude Code:
`/housekeep` does this for you).

### Development process

This repo has no `docs/DEV_PROCESS.md`, so the five global dev-process rules
apply in every session, and the shared `dev-process-lite` skill adds the
overseer rules when a session delegates to workers, takes a batch of tickets
or runs unattended. Model routes, review thresholds and the merge mode for
this repo are in `.dev-process/routes.json`; edit that file to change them
(`"merge": "ask"` makes sessions ask before they merge, `"docs": "main"`
lets docs-only changes go straight to `main`), and add `docs/DEV_PROCESS.md`
only when the repo needs its own full process, which then replaces the lite
one. `docs/REQUIREMENTS.md`, when present, is the North Star; keep it under about
150 lines. `docs/SHIP_CHECK.md`, when present, lists questions to answer after
every commit. Claude Code injects the first at session start and reads the
second back after each `git commit` through the project hooks in
`.claude/settings.json`. Other agents read both files themselves: the North
Star at the start of a session, the ship check after each commit.
