---
name: review-by-harness
description: Use when asked to review an open PR with a second opinion from another agent - Claude Code, Codex, Cursor, or Antigravity (review only), with an explicitly selected reviewer model - and especially when asked to have that harness also FIX what it finds. Runs the external harness in a throwaway worktree, then verifies its claims against the code before anything is committed.
---

# Review by another harness

Runs a different vendor's agent over an open PR, then checks its work.

The point is not to outsource the review. It is to get a second reader with
different training and different blind spots, and then **verify what it says**.
An external harness produces confident prose whether or not it is right, so
the last step of every run is you reading the diff, not the report.

## Which review a change gets

A script decides, not the session. Run it on the finished, committed head,
before the review and again before the merge:

```bash
bash ~/.claude/skills/review-by-harness/tier.sh [--base REF] [repo-dir]
```

It prints `tier:`, the `roles:` to resolve, and the repo's `merge:` and
`docs:` modes. It counts changed lines against the merge base and fails
safe. Only files on the plain-docs list (READMEs, changelogs, prose under
`docs/`) are left out; any other file is code, Markdown included, so agent
instructions and whatever the lists do not know are counted. Lockfiles and
images are not counted. A sensitive path, a spec, plan or public text, and a
file git cannot count each need a review at any size. Fetch first: the base
is origin's default branch as your clone has it, and the script blocks when
that is not set. For a PR that targets another branch, pass
`--base origin/<that branch>`.

| tier | when | reviewers |
|---|---|---|
| `none` | plain docs; lockfiles and images; or 10 lines or fewer outside sensitive paths | CI only |
| `single` | 11 to 799 lines; a design spec, plan or public text; any change on a sensitive path; a file git cannot count | the `reviewer` route |
| `council` | 800 lines or more; or 200 or more on sensitive paths | the `council-1` and `council-2` routes |

The owner can ask for a higher tier than the script prints. The PR body then
records both: the printed tier and the tier the owner asked for.

The thresholds and path lists are the `review` block of
`dev-process-lite/routes.default.json`. A repo overrides single keys in its
`.dev-process/routes.json`, which is read from the target branch, never from
the change, and a setting it does not know blocks: a change cannot lower its own tier or switch its own merge mode,
and nothing it says in `.gitattributes` hides its lines (git 2.41 or newer).
A spec, plan or public text gets its review in any file format, a privacy
page in HTML as much as one in Markdown. Where `docs: main`, only a change
with `docs-only: yes` at tier `none` goes straight to `main`, and only when
it was rated against the default branch. `merge: auto`
covers the settings file only: a repo whose instructions on the target
branch say "ask before merging" is still asked, also by the PR that removes
that line.

What the script holds up against (owner decision, 2026-12-01): an honest
session that sometimes takes the easy path. It must never print `none` or
`merge: auto` by accident, so a failing git, a mistyped setting and a base
it would have to guess all block. It cannot tell a wrong `--base` from the
right one: before a merge, compare its `base:` and `head:` lines with the
PR's own base and head. It never takes its settings from the change it rates.
It does not try to stop a session that sets out to evade it: such a session
can simply not run it. The hook `dev-process-gate.sh` checks the two
countable events on every harness. It blocks a second open PR of the same
session in a repo, unless the new body has a `Separate PR: <reason>` line;
the reason is the owner's, or that the part is council tier on its own. It
blocks a merge at tier `single` or `council` unless the body records the
review or has an `Owner waiver: <their words>` line. A review is recorded
by one line per reviewer and by nothing else (owner decision, 2026-12-02):
`Reviewed: <harness> <model> @ <commit>`. The commit is the PR's head or an
ancestor of it that is not on the base branch, and nothing follows it on
the line. The harness is the first word, by its leading letters, and a line
with a placeholder in angle brackets records nothing. Tier `single` needs
one such line. A council needs two of different harnesses, or one and a line
`Council incomplete: <the seat that could not run, and why>`. The hook
reads no other text: not the tables, not the section's prose, not a word
such as "pending". A missing review is a missing line. Fenced code, HTML
comments and indented lines count for nothing, and no other wording waives.
It does
not judge the review itself, nor whether later commits only fix its findings.
It reads only the T3 Code tools and plain `gh pr create` and `gh pr merge`
calls: an optional leading `cd <dir>` that moves the call, followed by `&&`,
`;` or a line break, then commands
joined by `&&` or `;`, with no `$`, backtick, pipe, redirect, `(`, `{`,
newline, shell keyword or word that starts with `#`. Output handling after a
command does not count, each as a word of its own: `2>&1`, a stream sent to
`/dev/null`, and a pipe into `tail`, `head`, `cat` or `grep`. A merge is
checked only as the first command: after another command, or as a T3 merge
without `number`, it is denied. When the whole command is not plain, a plain
merge that it starts with is still checked, and what follows it after `&&`,
`||`, `;` or a line break is only scanned. It does not try to understand any
other command:
such a merge is allowed with one warning line, and such a create is denied
only while the session already has an open PR in the repo. It never sees the
GitHub API, the website or a script file. When gh fails, the head is not checked out in a
worktree of the repo, a worktree holds commits that are not pushed, there is
no local merge base with `origin/<base>`, or the PR is in another repository
than `origin`, it allows the call and says so in one line. Of a stack merge
it checks only the named PR. When this script is reviewed, an honest
session getting a wrong answer is a P1, and a way to evade it on purpose is
a P3. Rate by what the repo at hand can run into: a wrong answer that needs
a file type, branch layout or setup the repo does not have is a P2.

The cuts come from the first review rounds of November 2026. In the 30 PRs
under 50 lines that the spec's tables cover, none had a P1; one older
`gpt-6.1-sol` review outside them did. P1s start at about 200 lines, and
from 800 lines roughly one PR in three has one.

Council rules:

1. Both seats review the same head at the same time, with `--review-only`.
   Neither sees the other's report. Take the arguments from
   `bash ~/.claude/skills/dev-process-lite/routes.sh <entry> council-1 --review-args`
   and the same for `council-2`; `routes.sh` refuses seats that share a
   harness or name the entry harness. Note the head before the launch: each
   run prints the commit it read (`@ <sha>` in its header), and a seat that
   read another commit is run again.
2. Verify each finding as its report arrives. Edit nothing while a seat is
   still reading.
3. One substitute, for one reason (owner decision, 2026-12-21): a seat that
   cannot run because its subscription's usage limit is reached is replaced
   by the `council-fallback` route, today Grok at `xhigh` through Cursor.
   Take its arguments from
   `bash ~/.claude/skills/dev-process-lite/routes.sh <entry> council-fallback --review-args`.
   Start it before any edit or push, so that it reads the head the other
   seat read; if the head has moved, run the other seat again on the new
   one. It gets its own `Reviewed:` line. There is one fallback: with both
   seats used up it takes one of them. The Cursor entry has none by
   default, because Grok is its own model; a repo can name a third vendor
   for it in `.dev-process/routes.json`. That vendor, like each seat's, must
   differ from the vendor of the model the Cursor session runs: `routes.sh`
   compares harnesses and cannot check this. A seat that cannot run for any
   other reason, or that has no fallback left, gets no substitute: go on
   with the other one and write a line
   `Council incomplete: <the seat, and why>` into the PR body.
4. A council is one round. Later rounds follow "How many rounds" and use
   one seat.

The gate is the same at every tier: merge when every finding above P3 (P0,
P1 and P2) is fixed or declined with one line of reason. A finding the
reviewer marked P0 or P1 that holds up in the code is fixed, or declined
only with the owner's yes: put it to the owner as one question before the
merge (owner decision, 2026-12-02). Rating it lower does not replace that
yes. One you rate lower and fix needs no question, and neither does one
that does not hold up; say why in its row. Record the review in the PR
body, one row per reviewer and round:

| round | reviewer | head | P0/P1 | P2 | P3 | open |
|---|---|---|---|---|---|---|

The table is for people. The merge hook reads one line per reviewer, with
the last commit that reviewer read, and nothing after the commit:

```
Reviewed: codex gpt-6.3-astra @ f1f6fff
Reviewed: antigravity gemini-4-neon @ 23e44e3
```

A P3 is fixed when it takes minutes, else dropped. No finding becomes a
ticket unless the global Dev process rules allow it. The owner can waive a
review; write their words into the PR body, on one line that starts with
`Owner waiver:`.

After the last round, commits that only fix its findings need no new
review. Work added after it that is not such a fix does: run `tier.sh`
again and review at the tier it prints.

## Running it

The driver requires `git`, `gh`, `jq`, and `python3`, plus the selected CLI
(`claude`, `codex`, `cursor-agent` or `agy`). Antigravity is a review-only
reader; its default is the Neon family at `high`.

```bash
~/.claude/skills/review-by-harness/run.sh <pr-number> [repo-dir] \
    --harness claude --model opus --effort high [--review-only]
```

Choose the reviewer model explicitly for every run, whichever coding agent
is orchestrating. Unless the user specifies otherwise, use the Sol family for Codex
and the Opus family for Claude at `high` effort. Resolve the exact id
with `bash ~/.claude/skills/dev-process-lite/routes.sh <entry> reviewer --review-args`,
which prints the arguments ready to pass, or take it from the table below.
Never pass the JSON that `routes.sh` prints without that option as
`--model`; `run.sh` refuses it. **Fable and Astra require an explicit user
override**; the one exception is Astra as a council seat. Do not upgrade based on task complexity or inherit either from
the caller or machine default. Pass `--harness` and `--model` explicitly,
plus `--effort` for Claude, Codex and Antigravity. Respect any explicit user selection,
including a different harness.

### Model identifiers (verified 2026-12-21 against the installed CLIs)

| harness | `--model` | `--effort` | note |
|---|---|---|---|
| claude | `opus` (alias; `claude-opus-5-6` from Claude Code 2.1.354) | `high` | **default** |
| claude | `sonnet` (alias; `claude-sonnet-5-6` from Claude Code 2.1.354) | `high` | cheaper second reader |
| claude | `fable` (alias, today `claude-fable-5-2`) | `high` | user override only |
| codex | `gpt-6.2-sol` | `high` | **default** (Sol family) |
| codex | `gpt-6.1-sol`, `gpt-6-sol`, `gpt-6-luna` | `high` | alternatives |
| codex | `gpt-6.3-astra` | `high` | council seat; else user override only |
| cursor | `grok-4.7-high-fast` | (none) | **default**; effort is in the name |
| cursor | `grok-4.7-xhigh` | (none) | council fallback |
| cursor | `grok-4.7-high`, `gpt-6.2-sol-high`, `claude-opus-5-6-high` | (none) | alternatives |
| antigravity | `gemini-4-neon` | `high` | **default** (Neon family, review only); council seat |
| antigravity | `gemini-helium`, `gemini-4-hydrogen`, `gemini-4-carbon` | `high` | alternatives, review only |

The antigravity rows were verified against agy 1.6.3. Google dropped the
version number with Helium (`gemini-helium`), which replaces Hydrogen as the
light model; Neon still leads.

Effort levels: Claude and Codex accept `low`, `medium`, `high`, `xhigh`,
`max` (Codex also `ultra` on Sol, Terra and Astra). Cursor takes no
`--effort`; pick a selector with the level in its name (`-low`, `-medium`,
`-high`, `-xhigh`, `-max`, optional `-fast`), or use bracket parameters such
as `'claude-opus-5-5[effort=high,fast=false]'`. Antigravity takes
`--effort` with a base id (Neon: `low` to `xhigh`, no `max`), or a selector
with the effort in its name (`gemini-4-neon-xhigh`) and then no `--effort`.

Refresh the table only when a run rejects an identifier. One `NOT_FOUND
(code 404)` from agy is not that: run the same seat once more with the same
arguments first. On spacegameTheThird #149 (2026-12-23) the default Neon
pair failed once with it. That seat was then run as `--model
gemini-4-neon-high` without `--effort`, which is the same model and effort
and reviewed; the default pair was not tried again there. It reviewed
aiCodingBaseSetup `fea9679` the same evening on the same agy 1.6.3. So the
second try is the same pair, and the third is the selector with the effort
in its name. The commands that list the identifiers:

```bash
claude --help | grep -A4 -- --model          # aliases; full ids are claude-<family>-<version>
codex debug models | jq -r '.models[] | select(.visibility=="list") | .slug'
cursor-agent --list-models
agy models
```

Examples:

```bash
run.sh 123 /path/to/repo --harness claude --model opus --effort high --review-only
run.sh 123 /path/to/repo --harness codex --model gpt-6.2-sol --effort high --review-only
run.sh 123 /path/to/repo --harness cursor --model grok-4.7-high-fast --review-only
run.sh 123 /path/to/repo --harness antigravity --model gemini-4-neon --effort high --review-only
```

CLI choices override `REVIEW_MODEL` / `REVIEW_EFFORT` in machine config.
Antigravity honours a configured `REVIEW_MODEL` but takes its effort only
from `--effort`: a shared config may carry a level agy rejects.
Both passes receive the same requested model/effort, printed in the run header
and saved to `.review-round/run.json`. Cursor encodes effort in its model
selector (including bracket parameters on supported models); a separate
`--effort` is rejected rather than silently ignored. Adapter defaults remain
for older scripts, but skill-driven runs should always make the choice explicit.

- `--harness auto` (default) chooses Claude when called from Codex and Codex
  when called from Claude. A Codex session started from Claude Code carries
  both runtime markers and counts as Codex. Pass `--caller codex` or
  `--caller claude` when the marker is unavailable. Explicit `--harness`
  always wins.
- `--harness claude`: the Opus family (`opus` alias) at high effort.
  Review has only Read/Glob/Grep tools and no MCP tools. Fix uses native
  sandboxing where available; the existing `REVIEW_SANDBOX='-s danger-full-access'` opt-in
  applies where user namespaces are unavailable. Cursor's `--force` is not
  a Claude opt-in. User and managed hooks remain active.
- `--harness codex`: the Sol family (`gpt-6.2-sol` today) at high reasoning, via `codex exec
  review`. Has a real built-in review mode. The review runs in a read-only
  sandbox. Both passes ignore your Codex user configuration (so none of your
  MCP servers) and your saved command approvals, and mark the worktree
  untrusted; managed hooks still run.
- `--harness cursor`: Grok 4.7 high, via `cursor-agent`. No built-in review
  mode, so the diff is handed to it with `prompts/review.md`. The review
  runs in a temporary workspace that holds the diff and a copy of the tracked
  files one level down. The fix pass is refused when the checkout has a
  `.cursor` directory or a `.claude/settings*.json` at its root.
- `--harness antigravity`: the Neon family (`gemini-4-neon`) at high effort,
  via `agy --mode plan`, started in an empty directory with session rules
  that allow reading the checkout and deny shell, MCP, file writes and web
  access. The diff and a file list are handed to it with `prompts/review.md`.
  Requires `--review-only`.
- `--review-only` — findings only, nothing is edited. Start here on an
  unfamiliar repo.

Each run makes a fresh worktree at `.claude/worktrees/review-pr<N>-<harness>`,
reset to the PR head. It never commits and never pushes. PR metadata comes
from the repository behind `origin`, like the fetched head, whatever
`GH_REPO` or `gh repo set-default` say. That needs a github.com origin;
for any other, set `REVIEW_GH_REPO` (`host/owner/repo`), or the run says
that gh's own default is used. A run refuses to start while the same review branch is checked
out in another checkout of the repo: reviews of one PR and harness belong
to one checkout. After the review pass the driver checks that the worktree
is unchanged, ignored files included, and it does so before a fix pass too. The PR must not
contain `.review-round`: the driver refuses any pre-existing scratch path
before writing reports, including directories containing symlinks. Instruction
paths must be regular files or symlinks resolving to regular files inside the
worktree; directories, escaping links, dangling links and cycles are refused.
Instruction injection uses atomic replacement, preserves existing modes,
and restores the files after normal exit or handled HUP/INT/TERM signals.

### In T3 Code

`run.sh` starts the reviewer as a child process of a shell. T3 shows only
the threads it started itself, so the reviewer never appears there, and a
thread that goes idle while the review runs looks finished.

**When `delegate_task` is offered, give each reviewer a wrapper child**
(owner decision, 2026-12-02). The child is a T3 thread under yours whose
only job is to run `run.sh` and report. The owner then sees one agent per
reviewer, in Working for as long as the review runs, and the reviewer itself
stays inside `run.sh` with its read-only tools and throwaway worktree. Start
one child per reviewer, a council's two side by side, on the Claude provider
with the Haiku family at low effort: the child needs `t3_background_wait`,
which Claude threads have, and it does no thinking of its own. Where Claude
is not offered, take the cheapest model of another provider whose threads
have that tool, and with none run `run.sh` yourself. The child's task is
this text with the command and the reason filled in:

```
You are a thin wrapper around a review script. Your only job is to run one
command, wait for it to finish, and report what it printed. You review
nothing yourself.

The owner ordered this review, I did not choose it. <why this review and
this reviewer, see below> It runs through a reviewer CLI that he is logged
in to himself, like every review of his code. So do not weigh the reviewer
or the model again.

Run exactly this command, as a background command, with your shell tool's
timeout set to two hours (7200000 ms):

<the full run.sh command, with absolute paths>

Before you start it, load the tool `t3_background_wait` and read its
parameters. Right after starting the command, call that tool with `taskIds`
set to a list holding the background task's ID, and check that the reply
lists the ID under `matched`. Then wait for the completion notification. If
the tool is missing or the ID is not matched, do not end your turn: wait for
the command the way your shell tool waits. Do not poll, and do not start the
command a second time.

Run no other command that changes anything, start no subagents, and add,
drop or reword no finding. If the command fails, report the exit code and
the last 40 lines of output as they are, and do not retry.

When it finishes, reply with the exit code and the script's output from the
first `###` heading to the end, verbatim, in a code block. State no run
time.
```

The second paragraph settles two doubts a child otherwise acts on. Of seven
children on spacegameTheThird #149 to #153 (2026-12-23) two did not start
the command and still reported completed: one because the order came from an
agent and the code would go to another vendor, one because the global rules
allow Astra only with the owner's word, the council exception overlooked.
Fill in the reason with what is true and nothing else:

- a single review: "His global rules ask for a review before this merge:
  `tier.sh` printed `single`, and this is the `reviewer` route."
- a council seat: "His global rules ask for a council before this merge:
  `tier.sh` printed `council`, and this is its `council-1` seat, the one
  case in which Astra reviews without a further word from him." Name the
  seat it is, and keep the part on Astra only when that seat's model is
  Astra.
- a review or a reviewer the owner asked for: "He asked for this review by
  this reviewer himself in this conversation."

A reviewer that neither `tier.sh` with `routes.sh` nor the owner named gets
no such sentence and no child. A child that replies without an exit code may
still have started the command, and a second run would fail on the first
one's lock or replace its finished report. So look before you run anything:
`.review-round/` in the review worktree, as for a missed deadline below.
With a `review.md` there, read it as the result. With a run still going,
wait for it. Only when the worktree is missing, or older than this round,
did the command never start: then start no second child for that seat, and
run `run.sh` yourself in the background, as described below for a session
without `delegate_task`.

The child's reply tells you that the run ended; it is not the review, and a
child that reports a failed run has itself completed. Record a review only
when the run reviewed: the reported exit code is 0, the output has no line
that starts with `!!!`, and `.review-round/review.md` exists in the review
worktree. Read the findings from that file, and check the `Reviewed:` line
the child quotes against `run.json` and `reviewed-head` beside it before the
line goes into the PR body. On aiCodingBaseSetup #324 the wrapper's report
matched the file word for word and still stated a run time of twelve minutes
for a run of two and a half; on #325 its first wait call was refused for a
wrong parameter name before it tried again. The two hours in the task text
are there because the shell tool's own limit of 30 minutes ended a review of
spacegameTheThird #64 with an empty report (2026-12-12).

The child waits for the end and must not poll, so the deadline is yours
(global rule "Waiting: watch what you wait for"). Reviews of up to a few
hundred lines have taken 3 to 15 minutes. When you start a child, also start
a background command that ends 40 minutes later, and wait on it too. If it
ends before the child has reported, look into the review worktree's
`.review-round/`: when its files last changed and how the reviewer's log
there ends. Tell the owner what you found, and do not start a second review
beside the first.

Never give a child the review itself as its task: T3 has no read-only mode
for children, so such a review loses the read-only tools, the throwaway
worktree and the `Reviewed:` line.

Without `delegate_task` you run `run.sh` yourself: outside T3, where nothing
changes, and as a T3 child, which starts no children of its own. In a T3
thread a foreground run keeps the thread in Working by itself, for as long
as your shell tool lets a command run. Before you run it in the background,
check that the tool `t3_background_wait` is offered: pass it the background
task's ID and the thread stays in Working until the review ends. T3 offers
that tool per provider, and the other T3 tools say nothing about it: on T3
0.1.13 Claude, Cursor and OpenCode threads have it and Codex threads do not.
Without it, run `run.sh` in the foreground, or wait for it the way your
harness waits for a shell command, and do not end the turn while it runs.

## Your job when it finishes

The script prints three things, and they are not equally trustworthy:

1. **The findings** — claims. Unverified.
2. **The fix report** — the harness's account of what it changed. Also claims.
3. **The diff** — what actually happened. This is the only evidence.

Check each finding against the real source before you accept it. Open the
files it cites and confirm the line numbers and the mechanism. On the first
real run of this skill (memory-lanes #44), both findings held up under that
check — but the value of the check is that it would have caught them if they
had not, and a harness reporting "354 tests passed" is not the same as tests
having passed.

Then report to the user: which findings are real, which are noise, and what
the diff does. Do not commit on the harness's say-so.

When the PR body has an "Independent review" section, fill it: the tier, and
per reviewer the harness, model, effort, the reviewed commit, and each
finding with its disposition. With or without that section, add the
reviewer's `Reviewed: <harness> <model> @ <commit>` line to the body: the
merge hook reads nothing else. `run.sh` prints that line ready to paste,
under `### record for the PR body`, and only once the review pass has run:
a failed or refused run prints none. After a later round by the same
reviewer, replace its commit with the one that round read.

## How many rounds

Rounds stop on severity, inside a budget (owner rule, 2026-12-01; it replaces
the two-round cap of 2026-09-29):

1. **Round 1 always runs**, at the tier `tier.sh` prints. Verify and fix
   what holds up.
2. **Another round runs while the last one had a verified P0 or P1.** It
   reads the fixed head with one reviewer; after a council that is the seat
   with the most verified P0 and P1 findings. Verified means you reproduced
   it or confirmed it in the code. A finding you decline with a reason does
   not count.
3. **A round without a verified P0 or P1 is the last.** Fix its P2 findings
   on the branch; those fixes need no further review.
4. **The budget is four rounds, and a flat count ends it early.** Stop and
   put the change to the owner, with a proposal to split or simplify it,
   when the fourth round still has a verified P0 or P1, or when a round has
   more than half as many of them as the round before. The owner may say go
   on. A budget that ran out is not an approval.

The same rule applies to a design spec reviewed outside a PR. Evidence for
the budget: a spec reviewed ten times on 2026-09-29 changed its design only
in rounds 1 and 2, and one PR was re-checked twelve times in November 2026.
Evidence against a cap of two: on aiCodingBaseSetup #317 the second round
still found five P1s, most of them in text the first round had read.

## Cleaning up

A run leaves three things: the worktree, its `review-pr<N>-<harness>`
branch, and `refs/review-by-harness/pr<N>`. Remove them once the findings
are incorporated, that is, verified fixes are committed on the PR branch:

```bash
~/.claude/skills/review-by-harness/cleanup.sh <pr-number> [repo-dir] \
    [--harness NAME] [--archive DIR] [--discard]
~/.claude/skills/review-by-harness/cleanup.sh --prune [repo-dir] [--archive DIR]
```

- A fix pass's changes (the handback) exist only in the review worktree.
  They are, against the reviewed commit: a tracked diff (harness commits
  included), new files that are not ignored, and ignored files under
  `out/`. Other ignored paths are not collected. When the reviewed commit
  cannot be established (a review from before `reviewed-head` existed),
  cleanup and `run.sh` treat the worktree as holding a handback.
- While the PR is open, or its state is unknown, cleanup keeps a worktree
  with a handback and exits 1. Apply the changes to the PR branch, then
  pass `--discard`.
- Merged or closed is no proof the fix landed, so such a worktree is
  archived before it is removed: to `--archive DIR` when given, otherwise
  to `<git-common-dir>/review-by-harness/archive/`. `--discard` removes it
  without the default archive. Nobody is asked.
- `--archive DIR` writes `DIR/review-pr<N>-<harness>/`: the driver's
  `.review-round/` as `review-round/`, the `reviewed-head`, and any
  handback as `handback.diff` (binary-safe, against the reviewed commit)
  plus `handback-untracked.tar` for new files and `out/` files. When the
  reviewed commit is unknown it also holds `handback.bundle`, a git bundle
  of the commits on the worktree's HEAD that the default branch does not
  hold (all remote-tracking refs when `origin/HEAD` is unset; none when
  there are no such commits). A second archive of the same
  review gets a `-2` suffix. Nothing is written inside the worktree, and a
  `.review-round` the PR itself tracks is never copied. If any archive step
  fails, the worktree is kept and cleanup exits 1.
- Pass `--harness` to touch one reviewer's worktree only.
- A review worktree that git still lists but whose directory is gone is
  reported, not cleaned. `git worktree prune` drops the registration; it
  drops every stale one, so cleanup leaves that step to you.
- `--prune` is maintenance, not a run's closeout step. It cleans every
  review whose PR is merged or closed (archiving a handback as above),
  including refs whose worktree is already gone, and never an open PR's.
  It refuses `--discard`. It lists stray `review-pr*` branches
  without a worktree instead of deleting them.
- Cleanup asks GitHub about the repo behind `origin` (https, scp-style or
  SSH-over-443 URLs), so `GH_REPO` or a `gh repo set-default` pointing
  elsewhere cannot mark the wrong PR merged. An origin it cannot resolve
  makes every state `UNKNOWN`: `--prune` then skips the review, and an
  explicit cleanup still keeps a worktree with a handback. `REVIEW_GH_REPO`
  names the repo explicitly. It finds reviews made from any checkout of the
  repo, and only those `run.sh` made (with its `.review-round/run.json`): a
  lookalike worktree is reported, never removed.

A second round re-creates the worktree and deletes the first round's
`.review-round/`, so archive round 1 before starting round 2. `run.sh`
refuses to start over a worktree that still holds a handback, using the
same check as cleanup, or whose reviewed commit is unknown. A review-only
round can be run again when the worktree has a valid `reviewed-head`: it
never starts a fix pass, so anything it changed is not a handback. An older
worktree without one is refused when its baseline cannot be established, for
example after another harness refreshed the fetched PR ref.

Both scripts take a per-PR, per-harness lock under the repo's git directory
(`review-by-harness/pr<N>-<harness>.lock`, via `flock`). A second run of the
same review fails fast instead of deleting the first one's worktree, and
cleanup leaves a worktree alone while a run holds it. Without `flock`
(macOS), both proceed unlocked.

## This skill runs on more than one kind of machine

It decides per machine, at the start of every run, and tells you which mode it
picked:

```
### sandbox: harness-native        <- the harness confines itself; nothing given up
### sandbox: UNAVAILABLE ...       <- it cannot, so the fix pass needs your opt-in
```

The test is per harness. Codex is probed with bubblewrap itself
(`bwrap --unshare-all --ro-bind / / true`), which passes on a laptop or desktop
and, since the devpod image ships bwrap setuid root, in the devpod container
too. Claude Code and cursor nest their own user namespace, so they are probed
with `unshare -Ur`, which the devpod container still fails.

Two rules follow, and both matter more than they look:

- **Where the sandbox works, it is used — and `config.env` is ignored.** That
  file is an opt-in for a machine that *cannot* confine a harness. It must
  never quietly follow you onto one that can, via a synced dotfile, a copied
  checkout, or a rebuilt container. So the run drops those overrides and says
  it did.
- **Where the sandbox does not work, the fix pass refuses to start** unless
  `config.env` says you accept that, and prints a warning when it does.
  `--review-only` always works and never needs an override.

The upshot: installing this on a laptop does not get you an unconfined agent.
You would have to write `config.env` on that laptop, by hand, after the run
told you why.

## Which passes actually run here

Not the same answer per harness, and the difference decides which one you
reach for:

| | review | fix |
|---|---|---|
| **claude** | file-reading tools only | native sandbox, or existing full-access opt-in |
| **codex** | read-only sandbox | native sandbox (setuid bwrap in the devpod image) |
| **cursor** | works out of the box | works with `REVIEW_APPROVAL=--force`; refused when the checkout has Cursor or Claude hook configuration |
| **antigravity** | plan mode, read-only | none: review-only |

Antigravity has no fix pass because its headless default mode is unconfined:
it ran shell commands and wrote files without a prompt. The review does not
rely on plan mode alone. agy runs hooks and plugins from a `.agents/`
directory in its workspace, and the checkout is PR-controlled, so the adapter
starts agy in an empty directory and never adds the checkout as a workspace.
It passes session `--settings` that grant `read_file` for the checkout and
its report directory (agy can read its workspace and the temp directories
anyway, so this is a grant, not a boundary), and deny `command(*)`,
`mcp(*)`, `write_file(*)`, `read_url(*)` and `execute_url(*)`. Deny outranks allow in agy, so an allow rule in your own
settings does not widen the review. The checkout's `AGENTS.md` is not loaded;
the session rules travel in the prompt. These are the CLI's own permission
rules, not an OS sandbox, and the run header says `sandbox: none`.

Cursor loses its own sandbox in this container and falls back to allowlist
mode, so its fix pass needs `--force`. Codex keeps its sandbox because the
image makes bwrap setuid; verified 2026-10-01 with codex-cli 0.159.3: a
`workspace-write` run writes inside the worktree and gets `Read-only file
system` outside it.

Be clear-eyed about what that buys: cursor's sandbox is unavailable too, so
`--force` means unrestricted shell inside the worktree. That is comparable
exposure to running codex with full access — not safer, just reachable
without a flag. The worktree boundary and the "do not commit" instruction are
the only limits in both cases.

## Why the devpod container needs setuid bwrap

Without it, bubblewrap cannot start:

```
bwrap: setting up uid map: Permission denied
unshare -Ur true  ->  write failed /proc/self/uid_map: Operation not permitted
```

The host kernel sets `apparmor_restrict_unprivileged_userns=1` (the Ubuntu
24.04 default), which blocks unprivileged user namespaces. Codex sandboxes
itself with bubblewrap, which needs them unless bwrap is setuid root. The
devpod image and the scheduled system provisioning therefore install bwrap
with a persistent `dpkg-statoverride` of 4755. The `codespace` user already
has passwordless sudo, so that grants nothing new inside the container.
Claude Code's sandbox still fails here (`apply-seccomp: write
/proc/self/setgroups ... Permission denied`): it creates its own nested user
namespace, which setuid bwrap does not cover.

On a machine where neither works, there are exactly two ways forward, and both
are a human's call:

- **Make user namespaces work on the machine.** Then the harness sandboxes
  itself and none of this applies. Note that **`--security-opt
  apparmor=unconfined` in the devcontainer does NOT do it** — measured
  2026-08-28: the container is *already* `unconfined` in
  `/proc/self/attr/current` and userns is still denied, because the block is
  the kernel restriction applied to unprivileged processes and we run with
  `CapEff: 0`. (`sudo unshare -Ur true` succeeds, which is what pins it to
  capabilities rather than AppArmor confinement.) The real levers are the host
  sysctl `kernel.apparmor_restrict_unprivileged_userns=0`, or a setuid
  `bwrap` (which only helps codex).
- **Let the harness run without its own sandbox** — put your chosen flags in a
  config file (never tracked). Write it to the FIRST path that fits, because
  the obvious one is the worst one:

  | path | lives as long as |
  |---|---|
  | `$REVIEW_CONFIG` | the command you set it on |
  | `~/.claude/review-by-harness.env` | **a host bind mount under devpod — survives rebuilds, covers every container on that host** |
  | `$XDG_CONFIG_HOME/review-by-harness/config.env` | the machine (laptop/desktop) |
  | `config.env` beside this skill | the installed copy, unmanaged by aicoding-sync |

  Every run prints which one it used (`### config: <path>`). Prefer the second
  on devpod; the last will have you rewriting the same file forever. Contents
  either way:

  ```bash
  # ~/.claude/skills/review-by-harness/config.env
  REVIEW_SANDBOX='-s danger-full-access'
  REVIEW_APPROVAL='--force'  # or --yolo; --auto-review still prompts
  ```

  Written once, picked up by every run. The container is then the only
  sandbox, plus the worktree the harness is confined to and told not to
  commit. Decide that deliberately; the adapters deliberately do not decide
  it for you.

## The PR's own agent configuration is not trusted

A pull request can carry agent configuration, and every one of the four
CLIs runs commands from it under some condition. Measured 2026-11-30 and
2026-12-01 with checkouts that held hook files touching a marker:

| harness | what the checkout could run | what the adapter does |
|---|---|---|
| **claude** | hooks in `.claude/settings.json` (all four tried ran) | `--setting-sources user` in both passes: project and local settings are not loaded, your own and managed hooks stay |
| **cursor** | hooks in `.cursor/hooks.json`, and Claude-format hooks in `.claude/settings.json`, both from the workspace root (the adapter passes `--trust`) | the review gets a temporary workspace with the diff and a copy of the tracked files in `checkout/`; nothing at the copy's root is at the workspace root, and neither hook file ran from there |
| **antigravity** | hooks in `.agents/hooks.json` | the review starts in an empty directory, under session deny rules |
| **codex** | nothing while the project is untrusted. A worktree of a repository you trust inherits that trust: with the main checkout trusted, a hook in the worktree's `.codex/hooks.json` ran (0.172.0) | both passes pass `-c 'projects={ "<worktree>" = { trust_level = "untrusted" } }'`, which brought the "Untrusted project-local configuration is disabled" warning back, plus `--ignore-user-config` and `--ignore-rules` |

The Codex review pass also had no sandbox of its own: `codex exec review`
takes no `-s` and inherited the user's `sandbox_mode`, which is
`workspace-write` on a host and `danger-full-access` on the container
profile. A review created a file in a probe. The adapter now passes
`sandbox_mode="read-only"`, and the same probe could not write.

The driver has two guards of its own. With a repo-relative
`core.hooksPath` the hooks directory is part of the checkout, and git ran a
PR's `post-index-change` from the review worktree both at `git worktree
add` and at `git status`. `run.sh` and `cleanup.sh` therefore turn git
hooks off for themselves and everything they start, your own hooks
included. And the adapters write their diffs with `--no-ext-diff
--no-textconv`, so a PR's `.gitattributes` cannot pick a configured diff
program.

What is left: a cursor fix pass has to work inside the checkout, where
those hooks run. A hook the PR did not touch can still call a script the PR
changed, so the driver refuses the cursor fix pass whenever the checkout
has a `.cursor` directory or a `.claude/settings*.json` at its root (any
case). A fix pass of any harness also runs the PR's tests when it follows
the fix prompt, inside whatever sandbox that harness has, so keep fix
passes for PRs you trust. Not tested: a project-level `.codex/config.toml` (the
secrets guard refuses to write a file of that name), and any of this on
macOS or in a devpod container.

Side effect: the checkout's `CLAUDE.md` and `AGENTS.md` are not loaded
automatically by claude, cursor and antigravity. Their prompts tell the
reviewer to read those files as background, and the session rules below
reach claude through the system prompt and the other two through the prompt.

## The harness gets session rules, not just a prompt

The driver installs repo-root `AGENTS.md` rules and, for Claude, `CLAUDE.md`
rules plus an appended system prompt. The global instructions (`~/.codex/AGENTS.md`, `~/.claude/CLAUDE.md`, the cursor
estate skill) say to file work you find on the kanban board. A reviewer that
obeys that files tickets for findings the author is about to fix: on
aiCodingBaseSetup#139 one review-only pass filed four. So `run.sh` prepends
`prompts/agents-review.md` (no writes, no tickets, no commits) to the
worktree's `AGENTS.md` before the review, swaps in `prompts/agents-fix.md`
(edits allowed, still no tickets, no commits) before the fix pass, keeps the
project's own content underneath, and strips exactly its own marker-delimited
block before the handback diff, so an edit the fix pass made to that file
survives. `AGENTS.override.md` gets the same treatment when the repo has one
(codex prefers it over `AGENTS.md`). An `AGENTS.md` that is a symlink is
replaced by a regular file for the run and put back from git afterwards, so
nothing is written through the link. Restore also runs from an EXIT trap, so
a failing adapter leaves no rules behind. First live run of this, on its own
PR (#140): the board's ticket count was the same before and after. A harness can still ignore instructions; the handback is
what catches that, and the kanban MCP's `list_tickets` after a run is the check
for the board.

## Layout

```
run.sh              deterministic driver: worktree, base ref, output, handback
tier.sh             prints the review tier of the change on HEAD, from its diff
cleanup.sh          removes a review's worktree, branch and ref once incorporated
harnesses/claude.sh adapter: claude -p, read tools for review, edit/shell for fix
harnesses/codex.sh  adapter: codex exec review / codex exec
harnesses/cursor.sh adapter: cursor-agent --mode ask / cursor-agent
harnesses/antigravity.sh adapter: agy --mode plan, review only
prompts/review.md   review instructions (harnesses with no built-in review)
prompts/fix.md      fix instructions (all harnesses)
prompts/agents-*.md session rules installed as the worktree's AGENTS.md per phase
config.env          your sandbox/model choices, untracked
```

Adapters take `review <worktree> <base-ref> <outdir>` or
`fix <worktree> <outdir>`. Adding a harness means adding one file that honours
that contract. `run.sh` changes only when the harness has defaults or limits
of its own, as its per-harness `case` shows.
