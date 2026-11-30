# Antigravity as a reviewer harness

Date: 2026-11-30. Status: approved for implementation.

## Goal

`review-by-harness` and `dev-process-lite` name Claude, Codex and Cursor as
the harnesses a review can run on. The Antigravity CLI (`agy`) has been
installed and guarded since #301 but neither skill knows it. After this
change:

- `review-by-harness` runs a review on Antigravity
  (`--harness antigravity`), with the Neon family as its default model;
- `dev-process-lite` can route a role to Antigravity: `routes.sh` resolves
  `"harness": "antigravity"` to an installed model;
- the skill texts and the global instruction files say that Antigravity is
  available and that Neon is its leading model.

## Non-goals

- **No fix pass.** Antigravity is review-only (reason in "Measured
  behaviour").
- **Antigravity is not a `dev-process-lite` entry.** Runs still start from
  Claude, Codex or Cursor. `routes.sh antigravity ...` keeps blocking.
- **No default route changes.** `routes.default.json` stays as it is. A repo
  opts in through its own `.dev-process/routes.json`.
- `--harness auto` still picks between Claude and Codex only.
- Neon is not a "user override only" tier. That rule stays with Fable and
  Astra.

## Measured behaviour (agy 1.5.20, desktop host, 2026-11-30)

Every statement below was observed, not read from documentation.

1. `-p` takes the prompt as its value. `agy -p --model X "prompt"` fails
   with `-p took "--model" as its prompt`. The prompt flag goes last:
   `agy --model X -p "prompt"`. Stdin closed (`</dev/null`) works.
2. Model and effort are two flags. `--model gemini-4-neon --effort high`
   and `--model gemini-4-neon-high` both work. `agy` validates the pair
   itself and exits 1 with a message on stderr:
   - `--model gemini-4-neon-high --effort low`: "conflicts with
     --effort=low";
   - `--model gemini-4-neon --effort max`: `gemini-4-neon has no "max"
     effort (available: low, medium, high, xhigh)`;
   - an unknown model: "is not recognized", followed by the model list.
3. `agy models` prints `Fetching available models...` on stderr and one
   `<id><TAB><label>` line per model on stdout. Ids carry the effort as a
   suffix (`gemini-4-neon-high`). Families seen: `neon` (low, medium, high,
   xhigh), `hydrogen` (same four), `carbon`, `argon` and `flash`
   (low, medium, high). The captured list is the test fixture
   `tests/bats/fixtures/dev-process-lite/antigravity-models.txt`.
4. Headless **default mode is unconfined**: it ran `touch` through the shell
   and created a file with `write_file` without any prompt.
5. Headless **`--mode plan` is read-only**: file reads work and the
   `AGENTS.md` of the directory it starts in is honoured (a rule planted
   there was followed).
   Workspace writes are not made.
6. In plan mode a shell command or an MCP call needs a permission that
   headless mode cannot prompt for. `agy` then ends the turn with **exit 0,
   empty stdout** and one line on stderr (`jetski: no output produced ... a
   tool required the "command" permission ...`). A `permissions.deny` rule
   passed through `--settings` does not change that.
7. A plan-mode review of a materialised diff file with `prompts/review.md`
   returned grounded findings in about a minute and left the worktree
   unchanged.

8. agy loads customizations from its workspace. A `.agents/hooks.json` in
   the directory it starts in ran its `SessionStart` and `PreInvocation`
   commands in a headless plan-mode run, with no trust prompt. `--add-dir`
   has the same effect. Started in an empty directory, with the checkout
   named only by absolute path, the hooks did not run and the checkout's
   `AGENTS.md` was not loaded.
9. Reading a file outside the workspace and the temp directories needs a
   `read_file` permission, which headless mode cannot prompt for (same
   empty-output ending as 6). A session rule
   `--settings '{"permissions":{"allow":["read_file(<dir>)"]}}'` grants it.
10. Session `deny` rules outrank `allow` rules. With `command(*)` in both
    lists and `write_file(*)` denied, the default mode refused a shell
    command and a file write, and the model got a denial it could report
    instead of an ended turn.
11. The tool set is the same inside and outside a workspace. There is no
    directory listing or search tool besides the shell.

Consequences: the review pass uses plan mode, starts outside the checkout
with session rules (8 to 10), hands the reviewer a file list (11) and must
treat empty output as a failure. The fix pass would need the default mode,
which is unconfined, and `agy --sandbox` is unmeasured, so there is no fix
pass.

Findings 8 to 11 came out of the first independent review (Codex
`gpt-6.2-astra`), which showed that plan mode alone left PR-controlled hooks
and machine-level allow rules in play.

## Design

### 1. Adapter `skills/review-by-harness/harnesses/antigravity.sh`

Same contract as the other adapters
(`review <worktree> <base-ref> <outdir>` or `fix <worktree> <outdir>`),
executable, `set -euo pipefail`, `export MEMORY_HINT=off`.

- Model: `MODEL="${REVIEW_MODEL:-gemini-4-neon}"` (this exact line, a guard
  test pins it).
- Effort: `${REVIEW_EFFORT:-}`, except that it defaults to `high` when
  `REVIEW_MODEL` is unset. `--effort` is passed to `agy` only when the
  effort is non-empty. A selector with the effort in its name
  (`gemini-4-neon-xhigh`) therefore runs without a second flag.
- `review`:
  1. write `git diff <base>...HEAD` to `<outdir>/diff.patch`, as the cursor
     and claude adapters do, and `git ls-files` to `<outdir>/files.txt`;
  2. run, from a fresh empty directory (`mktemp -d`, removed on exit) and
     never from the worktree, with stdin closed, stdout to
     `<outdir>/review.md` and stderr to `<outdir>/review.err`:
     `agy --model "$MODEL" [--effort "$EFFORT"] --mode plan --settings "<rules>" --output-format text -p "<prompt>"`
     with `-p` last. The rules allow `read_file` for the worktree and the
     output directory and deny
     `command(*)`, `mcp(*)`, `write_file(*)`, `read_url(*)` and
     `execute_url(*)`;
  3. the prompt is the session rules from `prompts/agents-review.md` (the
     worktree's `AGENTS.md` is not loaded any more), then
     `prompts/review.md`, then a paragraph that names the worktree, the diff
     and the file list by absolute path, says that shell, MCP, writes and
     web access are denied, and asks for the findings as the answer, not as
     a plan artifact;
  4. if `review.md` is empty after a zero exit, append one line to
     `review.err` that says agy printed no review and that a denied tool is
     the usual cause, then exit 1. `run.sh` already prints the tail of
     `review.err` when an adapter fails.
- `fix`: print `Antigravity is review-only: its headless edit mode is
  unconfined` to stderr and exit 1, without calling `agy`.
- Unknown verb: exit 2, like the others.

`agy` is called by name. It is the managed launcher, which already sets
`AGY_CLI_DISABLE_AUTO_UPDATE=true`.

### 2. Driver `skills/review-by-harness/run.sh`

A new branch in the per-harness `case`:

```bash
antigravity)
    if [ "$REVIEW_ONLY" -eq 0 ]; then
        echo 'Antigravity is review-only; pass --review-only.' >&2
        exit 2
    fi
    REVIEW_MODEL="${REVIEW_MODEL:-gemini-4-neon}"
    # A shared Codex/Claude config may carry an effort agy rejects (max),
    # so only --effort counts. The default model gets the default effort.
    REVIEW_EFFORT="$EFFORT_ARG"
    if [ -z "$REVIEW_EFFORT" ] && [ "$REVIEW_MODEL" = gemini-4-neon ]; then
        REVIEW_EFFORT=high
    fi
    [ -n "$REVIEW_EFFORT" ] || unset REVIEW_EFFORT
    ;;
```

The refusal happens before any worktree is created. The usage strings (the
header comment and the `usage:` line) list `antigravity`. `--harness auto`
is untouched. The sandbox probe is skipped for Antigravity and the header
prints `### sandbox: none (agy plan mode with session deny rules, review
only)`, because no OS sandbox is in use. `run.json` and the run header then show
`gemini-4-neon` / `high` for a default run and `model-defined` for a
selector that carries its own effort.

### 3. Resolver `skills/dev-process-lite/routes.sh`

`antigravity` becomes a valid `harness` in a route. It does not become an
entry: the entry check and its message stay as they are.

- `antigravity_models`: the contents of the file named by
  `DEV_PROCESS_LITE_ANTIGRAVITY_MODELS` when set, else
  `agy models 2>/dev/null`. The id is the first tab-separated field of each
  line that has at least two fields.
- No ids: `blocked: no antigravity model list (consulted: agy models)`.
- Family route: among ids of the form
  `gemini-<version>-<family>-<effort>` with the route's family and effort,
  take the highest version (`sort -V`) and return the id **without** the
  effort suffix, for example `gemini-4-neon`, `resolved: family`. None:
  `blocked: no antigravity model of family '<family>' at effort '<effort>'
  (consulted: agy models)`. So `effort: max` blocks instead of silently
  becoming `xhigh`.
- Pinned `model`: valid when `<model>-<effort>` is in the list; returned as
  given, `resolved: pinned`. Otherwise
  `blocked: antigravity model '<model>' has no '<effort>' effort installed
  (consulted: agy models)`.
- The unknown-harness message becomes
  `... is not one of claude, codex, cursor, antigravity`.

The output keeps its shape. `model` plus `effort` map directly onto
`run.sh --harness antigravity --model <model> --effort <effort>`.

### 4. Texts

Keep every existing guard phrase ("the Sol family for Codex", "the Opus
family for Claude", `routes.sh`). No em dashes anywhere.

- `skills/review-by-harness/SKILL.md`:
  - frontmatter description: add Antigravity to the harness list;
  - "Running it": name `agy` among the CLIs, and say Antigravity is a
    review-only reader whose default is the Neon family at `high`;
  - model table: `antigravity | gemini-4-neon | high | **default** (Neon
    family, review only)` and an alternatives row
    (`gemini-4-hydrogen`, `gemini-4-carbon`, `gemini-4-argon`); update the
    "verified" date to 2026-11-30 for the new rows only by adding a note,
    not by re-dating the others;
  - effort paragraph: Antigravity takes `--effort` with a base id (Neon:
    `low` to `xhigh`, no `max`), or a selector with the effort in its name
    and then no `--effort`;
  - refresh commands: `agy models`;
  - examples: one antigravity line;
  - harness bullets: `--harness antigravity`: plan mode, started in an
    empty directory under the session rules, `--review-only` required;
  - "Which passes actually run here": an antigravity row
    (`plan mode, read-only` / `none: review-only`), plus a paragraph on
    why there is no fix pass and what the review enforces (measured
    behaviour 4, 8, 9 and 10), stating that these are the CLI's own
    permission rules and not an OS sandbox;
  - Layout: the new adapter file.
- `skills/dev-process-lite/SKILL.md` step 6 and `policy.md` "Review": the
  phrase `only when the reviewer harness is claude or codex` becomes
  "only when the reviewer harness is claude, codex or antigravity, and
  `--review-only` when it is antigravity".
- `skills/dev-process-lite/policy.md` section 4, after the entries
  sentence: a route may also name harness `antigravity` (leading family
  `neon`); it is proven for `reviewer` only, review-only in
  `review-by-harness`, and not an entry.
- `configs/claude/CLAUDE.md` and `configs/codex/AGENTS.md`, in the existing
  `review-by-harness` paragraph: one sentence. Antigravity is available as
  a review-only third reader with
  `--harness antigravity --model gemini-4-neon --effort high --review-only`
  (the Neon family leads there); choose it when the user asks for it.
- `configs/antigravity/AGENTS.md`, "Shared development workflows" bullet:
  from Antigravity the reviewer is another vendor (Codex by default, or
  Claude), never Antigravity itself; other harnesses can run Antigravity as
  a review-only reader. The "Dev process" section stays unchanged.
  Another session (branch `feat/antigravity-kanban-redaction`) edits this
  file too: touch only that bullet.
- `docs/agent-parity.md`, "Review from either CLI": add the antigravity
  example line, `--harness claude|codex|cursor|antigravity`, the default
  (`gemini-4-neon` at `high`), and one sentence on plan mode and
  review-only. In "Dev process and model tiers": one sentence that a route
  may name `antigravity` with family `neon`, not as an entry. Touch nothing
  else in this file (same sibling session).
- Not changed: `routes.default.json`, the cursor estate skill, the project
  templates, `README.md`.

### 5. Tests

`agy` is an external binary: every test that can reach it stubs it on
`PATH`, in the same commit. No test calls the real CLI or the network.

- New `tests/bats/antigravity-review-adapter.bats` with a recording `agy`
  stub:
  1. review passes `--model`, `--effort high`, `--mode plan`,
     `--output-format text`, and `-p` as the second-to-last argument with
     the prompt last; the prompt holds the review instructions and
     `.review-round/diff.patch`; `diff.patch` is written; stdout lands in
     `review.md`;
  2. `REVIEW_MODEL=gemini-4-neon-xhigh` without `REVIEW_EFFORT` passes no
     `--effort`;
  3. a stub that prints nothing and exits 0 makes the adapter exit
     non-zero, and `review.err` holds both the stub's stderr and the
     adapter's line;
  4. `fix` exits non-zero and never calls `agy`;
  5. the stub sees `MEMORY_HINT=off` (or add the adapter to the existing
     loop in `claude-review-adapter.bats`);
  6. the stub's working directory is outside the checkout and is gone
     after the run;
  7. `--settings` carries exactly the allow rules for the checkout and
     the output directory, and the five deny rules.
- `tests/bats/review-by-harness.bats` (private skill copy, with `agy`
  stubbed on `PATH` so the real adapter runs):
  1. `--harness antigravity` without `--review-only` exits 2 with the
     review-only message and creates no worktree;
  2. a default review-only run records `gemini-4-neon` / `high` in
     `run.json`;
  3. `REVIEW_EFFORT=max` from a config file is not passed on
     (`run.json` effort is `high` for the default model, `model-defined`
     for `--model gemini-4-neon-xhigh`).
- `tests/bats/dev-process-lite-resolver.bats`, with
  `DEV_PROCESS_LITE_ANTIGRAVITY_MODELS` pointing at the fixture (set in
  `setup`, also in `dev-process-lite-deploy.bats` if that file resolves
  routes):
  1. a repo route `{"harness":"antigravity","family":"neon","effort":"high"}`
     resolves to `gemini-4-neon`, `resolved: family`, `effort: high`;
  2. a list that also holds `gemini-3.9-neon-high` and
     `gemini-10-neon-high` picks version 10;
  3. `effort: max` blocks and names `agy models`;
  4. an unknown family blocks;
  5. a pinned `gemini-4-hydrogen` at `xhigh` is returned as pinned, and a
     pinned `gemini-4-carbon` at `xhigh` blocks;
  6. an empty list blocks with an empty stdout;
  7. `routes.sh antigravity` still blocks as an unsupported entry.
- `tests/bats/dev-process-lite-global.bats`: pin
  `MODEL="${REVIEW_MODEL:-gemini-4-neon}"` in the adapter and
  `REVIEW_MODEL="${REVIEW_MODEL:-gemini-4-neon}"` in `run.sh`.
- `tests/bats/dev-process-lite-policy.bats`: the `--effort` phrase test
  follows the new wording.
- Assertions never use a bare `! cmd`.

## Acceptance

- `bash tests/bats/run.sh` is green, with no leaked processes.
- No ShellCheck criterion: CI runs only `bash tests/bats/run.sh`, and the
  tool was not installed where this was built.
- Live check by the overseer, not by CI: `run.sh <pr> --harness antigravity
  --model gemini-4-neon --effort high --review-only` on this change's own
  PR produces findings and reports the worktree unchanged.
- `bash skills/dev-process-lite/routes.sh claude reviewer` is unchanged.
