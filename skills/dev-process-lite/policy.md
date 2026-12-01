# dev-process-lite policy

This policy applies when a session delegates implementation to workers or
runs unattended, in a repo without `docs/DEV_PROCESS.md` (which wins where it
exists). The five rules of the global Dev process section bind every
session; this refines them for a run.

## 1. Overseer log

An overseer hands work to subagents or worker sessions, or runs unattended:
it prepares the work, reads the diffs and decides what merges. A session
doing its own work with the owner present is not one and keeps no log.

The overseer keeps `.claude/dev-process-runs/<session>/overseer.md`, written
for a reader who did not watch the run. `<session>` is
`CLAUDE_CODE_SESSION_ID` in Claude and `CODEX_THREAD_ID` in Codex. A Codex
overseer never uses `CLAUDE_CODE_SESSION_ID`: Codex can inherit a stale one
from whatever launched it. A Cursor overseer has no such variable, so it
picks `cursor-<UTC time>-<random>` once at the start
(`cursor-$(date -u +%Y%m%dT%H%M%SZ)-$(od -An -N3 -tx1 /dev/urandom | tr -d ' ')`),
creates the run directory with `mkdir` (no `-p`, so a clash fails) and
writes the id in Plan. Add `.claude/dev-process-runs/` to the file that
`git rev-parse --git-path info/exclude` names when the repo does not ignore it.

Append an entry at each milestone (task prepared, handed off, accepted,
blocked or abandoned; review done; PR opened), never per tool call. Hard
cap: 120 lines. Five sections, in this order:

- **Plan**: plan or spec path and revision, tickets, base revision, the
  overseer's session id and, for a Claude overseer, its current name (the
  `name` of the `~/.claude/sessions/*.json` entry whose `sessionId`
  matches), each PR with its base, head and review, and the
  exact model id each route resolved to.
- **Decisions**: each decision the plan did not settle, with a one-sentence
  reason and the commit, record or file that shows it. The implementer role
  chosen per task and every reassignment go here.
- **Deviations**: where delivery differs from the plan: unmet acceptance
  criteria, skipped validation, diff-only reviews, overridden blocking
  findings, each with the reason.
- **Open questions**: what the owner or an assessment must decide. Empty
  means the overseer claims none.
- **Board**: tickets closed, filed and left open. Each filed ticket names
  its accepted reason from section 2; each open one names its blocker.

Entries point at evidence instead of restating it. No secrets, no customer
data.

## 2. Finish in the run, close what is old

- **Do the work in the run.** A defect, gap or review finding found during
  a run goes to a worker in that run when the fix touches what the run
  already works on or a worker could finish it in about an hour. "Out of
  scope" and "pre-existing" are not reasons to file. Widen scope for small
  work without asking and record it under Decisions.
- **A ticket is a mechanism, not a slot.** A work ticket names one
  mechanism and holds about three to four agent tasks. It never names one
  data row, one document or one test case; those are evidence rows in it.
  Small work found in a run goes under a claim the run already holds, never
  into a new ticket made to be claimed.
- **Fix review findings at once.** A verified finding that is easy to fix
  goes onto the open PR's branch before merge. A change to Markdown, a
  comment, a name or a link never gets its own ticket, branch or PR. A nit
  is fixed when it takes minutes, else dropped; it is never ticketed.
- **File a ticket only when the run cannot do the work.** The accepted
  reasons are closed, and the ticket's first line names one:
  1. it needs an answer from the owner or a third party (a ticket in
     Waiting, or a link to one);
  2. it needs a paid action or another authorization the run does not hold;
  3. another live session owns the files;
  4. it is separate work of more than about an hour, with the estimate.
- **Search the board first.** A finding an open ticket covers becomes a
  comment there; findings sharing a cause go into one ticket with a
  checklist. Before filing a third ticket, re-read the list.
- **Close the run's tickets.** When the agreed scope was delivered but the
  title promised more, close it, comment what was delivered and file the
  remainder as bounded tickets linked `relates`.
- **Split old tickets.** A work ticket still open three days after a run
  worked on it, or carried through two runs, is closed with a comment and
  replaced by bounded remainders. Feedback tickets and untouched backlog
  are exempt.

The kanban instructions define the transitions; this section only decides
whether a ticket is filed.

## 3. When the overseer comes back to the owner

The overseer decides, records under Decisions and carries on. It stops for
the owner only when:

- an action needs an authorization the run does not hold: a paid action
  above the project's stated cap, a message sent outside the repo, a
  production or storage change, a release;
- the next step would be destructive or could not be undone;
- every remaining task is blocked on a person's answer.

Merging a reviewed, green PR and cleaning up the run's own worktrees need
no owner go, unless `tier.sh` prints `merge: ask` or the repo's own
instructions say "ask before merging"; either wins. In a run the owner declared overnight or unattended, the
overseer never stops: it parks the blocked step under Open questions,
finishes the rest and leaves one closeout.

## 4. Routes

Model and effort per role come from the routes table, never from prose.
Run `bash ~/.claude/skills/dev-process-lite/routes.sh [entry] [role]` from the repo. It reads
`.dev-process/routes.json` at the repo root when present, else
`routes.default.json` beside it, resolves a family to the newest installed
model, and blocks (exit 2) rather than substitute. Write the resolved id
into the Plan section.

Roles: `overseer`, `implementer`, `complex-implementer`, `reviewer`,
`assessor`, and the council seats `council-1` and `council-2`. Entries:
`claude`, `codex`, `cursor`; OpenCode is not an entry. A route may also name
harness `antigravity` (leading family `neon`): proven for review only, run
review-only by `review-by-harness`, and not an entry.

**Choosing the implementer role.** A task is `implementer` work when all
of these hold, else `complex-implementer`:

1. the plan names the files and the acceptance criteria, so the worker
   makes no design choice;
2. it stays inside one module or mechanism, with no change to an
   interface, a data format, a lock or ownership model, or a public CLI;
3. a unit test or a scripted check proves it done;
4. a worker can finish it in about an hour.

A mechanical edit (rename, formatting, docs) may drop to `low` effort.

**Escalation ladder.** After a failed attempt, raise effort first, then
move up a model tier (the `complex-implementer` route). Record each step
under Decisions as a reassignment. Drop the failed branch; do not patch it.
A task never moves down.

**Tests are the contract.** When the acceptance tests were written in an
earlier step, the implementer does not edit them. A test change needs the
overseer's approval, recorded under Decisions with the reason.

**Review.** One integrated review per run with `review-by-harness`, at the
tier `bash ~/.claude/skills/review-by-harness/tier.sh` prints: none, the
`reviewer` route, or the `council-1` and `council-2` routes side by side
(that skill has the council rules). `routes.sh <entry> <role> --review-args`
prints each reviewer's arguments; by hand, pass the route as `--harness` and
`--model`, plus `--effort` only when the reviewer harness is claude, codex or antigravity, and `--review-only` when it is antigravity or a council seat. Every
reviewer is from another vendor than the entry harness.

**Integration.** Worker branches never open their own PRs. The overseer
merges the accepted worker diffs into one integration branch it owns, and
that branch's PR gets the review. One PR per run: independent PRs only when
the owner's plan asks for them in those words, recorded under Decisions.
