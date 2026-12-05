# Dev process: an always-on core and review tiers

Date: 2026-12-01. Status: approved by the owner on 2026-12-01. Phase 1
shipped in aiCodingBaseSetup#317. Phases 2 and 3 shipped on 2026-12-02,
except the first measurement, which is due on 2026-12-22 (section 6). Five
decisions of 2026-12-02 are at the end of section 6.

## 1. Summary

The three complaints are real and measurable. The cause is mostly in our own
rule files, not in the models:

- The rules that matter (finish in the run, one PR, review) sit in a policy
  file that about three of four multi-task sessions never open.
- `/wrapup` tells the session to file a ticket for every leftover.
- Nothing ties review effort to the size of the change.

The change: a short core that is always on, a wrap-up that fixes first, three
closed loopholes and review tiers that a script decides (phase 1). Two
mechanical gates and three weeks of measuring follow (phases 2 and 3).

## 2. Evidence

Sources: 160 interactive sessions on the desktop (2026-11-02 to 12-01), 90 on
vossisrv (2026-10-15 to 12-01), 567 PRs in 30 repos (dependency bots and
release PRs left out; agent and owner PRs are not told apart), 443 board tickets,
and about 430 Codex review runs with their reports. Section 9 says where the
raw data is.

### 2.1 The process is not invoked

| Measure | Desktop | vossisrv |
|---|---|---|
| Multi-task sessions | 74 of 160 | 30 of 90 |
| Invoked dev-process-lite | 17 (23%) | 8 (27%) |
| Invoked because the owner named it | 4 of 17 | 5 of 8 |
| Invoked after a batch hand-off prompt | 11 of 17 | 3 of 8 (overnight runs) |
| Daytime sessions working several tickets one after another | 35 grew turn by turn, none invoked | 17, none invoked |
| Skill was listed in the session | 159 of 160 | 90 of 90 |
| Non-invoking sessions that mention the process at all | 0 of 57 | 0 |

The skill is available everywhere. Sessions that start with one request and
grow never reconsider. One session did consider it and wrote: "that skill
applies, though it feels heavy for this" (lean-iptv, 2026-11-16).

### 2.2 Leftover tickets at wrap-up

- `/wrapup` filed 66 tickets in 38 of the 75 sessions that ran it (desktop).
- Of about 40 unique wrap-up tickets: 16 legitimate, 13 small and in files
  the session had just worked on, 11 larger separate work.
- 41 of 89 unclaimed tickets were claimed by another session within 48 hours;
  13 wrap-up tickets were picked up within 2 hours.
- Board: 34% of the 443 tickets are micro or small, and close in a median of
  0.3 to 0.8 hours. 47 tickets were closed within 48 hours by a PR of 50
  lines or fewer.
- vossisrv: about 27 of 135 tickets were small items the policy says to
  finish; 47 were created only to be claimed at once; 22 cite a review
  finding or a "remainder". The owner pushed back 13 times right after a
  leftover list.
- Two of the loudest cases on 2026-12-01 happened inside invoked runs. The
  overseer log of one says: "Filed at wrapup: ... (both reason 4: outside the
  run's tickets)". The session later called both "small".

### 2.3 Micro PRs

- 567 PRs in 6.5 weeks, about 100 a week since week 44.
- 12% are 10 lines or fewer, 32% are 50 lines or fewer. Median time from
  open to merge: 4 minutes for micro, 8 for tiny.
- 15% are docs-only (87 PRs). The policy already says a Markdown change never
  gets its own PR.
- 25% are flagged as follow-ups (143 PRs: 136 share files with a PR merged
  in the previous 24 hours, 7 by title or branch only). The 92 chains hold
  228 PRs with their parents; the worst is nine PRs in 27 hours in holidays.
- Of the 94 desktop sessions that opened a PR, 48 opened two or more and 29
  opened three or more (56 and 36 by PR-create calls, retries included). An
  invoked overseer run still averages 3.0 PRs.
- 95 of 161 lean-iptv PRs carry a ticket key: one ticket, one branch, one PR.
- Review after merge creates fix PRs: aiCodingBaseSetup #282 to #292 were
  followed by #293 and #294; the retention mechanism took five PRs in eight
  days (#297, #298, #300, #311, #313).
- Almost nothing bypasses PRs, even where docs-to-main is allowed.

### 2.4 Review

First review round per PR. Desktop rows are gpt-6.2-sol only; vossisrv is
mostly gpt-6.1-sol, which finds far less (1.4 findings per PR against 7.9).

| Size (lines) | Desktop: PRs with a finding | Desktop: PRs with a P1 | vossisrv: PRs with a finding | vossisrv: P1 findings |
|---|---|---|---|---|
| Docs-only | 3 of 5 | 1 (a design spec) | 11 of 23 | 0 |
| Under 50 | 7 of 10 | 0 | 3 of 20 | 0 |
| 50 to 199 | 18 of 18 | 0 | 9 of 18 | 1 |
| 200 to 799 | 31 of 32 | 7 | 38 of 43 | 8 |
| 800 and up | 32 of 32 | 12 | 26 of 28 | 8 |

- Blocking defects start at about 200 lines. Under 50 lines: no P1 in the 30
  first-round reviews of the table. One older `gpt-6.1-sol` review outside
  the table did have one (aiCodingBaseSetup #279, 28 lines).
- Docs-only findings come from two kinds of document: design specs and plans
  (spacegameTheThird #11: 13 findings, one P1) and public or legal text
  (privacy page, store text). Records and notes rarely return anything:
  `gpt-6.1-sol` found nothing on 15 of 20 such PRs. Skipping them is a
  choice, not a zero-finding result.
- Effort is mismatched: 29% of docs-only PRs were reviewed (25 full reviews,
  some on 5-line files), while 28% of large PRs and 36% of medium PRs record
  no review. In the last three weeks 23 of 137 merged non-docs PRs of 200 lines or
  more show no review.
- Findings get fixed when the review runs before merge: 250 of 290 (86%)
  fixed on the branch, 3 deferred.
- Repeated rounds do not converge on big PRs: #297 (2,724 lines) got 9, 10, 6
  and 10 findings in four rounds; an ersteWorkshop re-check script ran 12
  rounds on one PR, around the skill's two-round cap.
- Council evidence is thin. One true parallel case (aiCodingBaseSetup #308:
  Sol, Opus and Neon gave 5 findings each, about 3 shared, Opus and Neon each
  had findings of their own). Sequential second readers found new P1s on #310
  (Neon after Sol) and two more real gaps on dataprospectors-web #15 (Astra
  after Sol reported clean). A Claude re-review of #282 to #292 found defects
  Sol had missed. Nobody has measured Astra against Neon on the same commit.
- Cost in wall time: Sol 3.9 minutes median, Neon about 6 to 8. Token cost
  was not measured.
- 26 review launches failed because the JSON that `routes.sh` prints was
  passed as `--model`. One failed launch hid behind a wait loop for 30
  minutes.

## 3. Root causes, with the line that causes each

1. **The rules live where most sessions never read them.** `policy.md` loads
   only after the skill is invoked. `configs/claude/CLAUDE.md:180` says: "A
   single-ticket session needs none of this" (same text in
   `configs/codex/AGENTS.md` and the Cursor estate skill).
2. **The trigger is a judgement made once, at the start.** Work grows turn by
   turn and nothing asks again.
3. **`/wrapup` asks for tickets.** `skills/wrapup/SKILL.md:72`: "File a
   ticket for each unfinished finding, follow-up or leftover". Line 108
   forbids merging, so a fix made at wrap-up also carries over.
4. **One ticket, one branch, one PR.** The board workflow makes a session
   claim a ticket before work, so sessions create tickets to claim them, and
   each ticket gets its own PR.
5. **Loopholes.** `policy.md:68-69` (reason 4: "which the run's tickets do
   not need in order to close") lets small findings through.
   `SKILL.md:28` ("unless the plan ships independent PRs") lets a run ship
   three PRs. `skills/review-by-harness/SKILL.md:161-162` sends what round 2
   finds to "the PR's follow-ups".
6. **Review runs after merge, or not at all, or on docs.** No rule ties the
   reviewer to the change.
7. **A tooling footgun.** `routes.sh` prints JSON; callers must pick the
   model out by hand.

Ruled out: auto-merge (0 cases) and a missing skill listing.

The file and line references in this section are to the tree before this
change (commit a7b7b83).

## 4. Owner decisions (2026-12-01)

1. Docs: no review for records and notes. Design specs, plans and public or
   legal text keep a single review.
2. The council starts at 800 changed lines.
3. Docs-only commits may go straight to `main` in repos that opt in.
4. Merging is opt-out: a session merges its own PR when the review is settled
   and CI is green. A repo opts out.
5. The overseer log is required only for delegated or unattended runs.
6. Review rounds stop on severity, inside a budget of four. This replaces the
   two-round cap of 2026-09-29 and was decided during the review of this
   change (see "Where this differs").
7. `tier.sh` assumes an honest session that sometimes takes the easy path.
   It must never fail open by accident and never takes its settings from the
   change it rates. Deliberate evasion is out of its scope and rates P3 in a
   review; enforcement belongs to the merge hook of phase 2. The hardening
   already built stays, and no more is added.
8. After the third round (6, 5 and 6 verified P1s) the owner chose to
   simplify `tier.sh` instead of patching it again: it fails safe, and the
   `--since` mode added during the review is dropped.
9. Round 4, the last in the budget, still had 4 P1s. None of their cases
   occurs in the audit's 681 PRs (no `.mdx` or `.adoc` file, no repo with
   docs straight to `main`). The owner merged with the budget used up, and
   findings on `tier.sh` are from now on rated by likelihood: a wrong answer
   that needs a file type, branch layout or setup the repo does not have is
   a P2, not a P1.

## 5. Phase 1: what this change does

### A. A core that is always on

The "Dev process" section of the global instructions (Claude, Codex, Cursor,
Antigravity) now holds five rules that bind every session:

1. Finish what you find, when it takes under about an hour.
2. A leftover ticket names one of four reasons in its first line. Nits and
   wording never become tickets.
3. One open PR per session and repo. Docs, comments and renames ride along.
4. Review once, before merge, on the finished head, at the tier a script
   prints.
5. Done means merged. Merge your own PR when every finding above P3 is
   settled and CI is green, unless the repo says to ask: `"merge": "ask"` in
   its routes file, or a line in its instructions on the target branch.

The single-ticket exemption is gone. The `dev-process-lite` skill is now the
overseer mode: it adds the log, the routes and the worker rules when a
session delegates implementation or runs unattended. A session that does
its own work with the owner present keeps no log.

### B. Wrap-up fixes first

`skills/wrapup/SKILL.md` now tells the session to fix each leftover, and to
file a ticket only with one of the four reasons, named in the ticket's first
line. The verdict gains a "Filed" group. Wrap-up may merge the session's own
PR when the merge mode is `auto`, the review of its tier ran, every finding
above P3 is settled, later commits only fix its findings and CI is green.

### C. Loopholes closed

- `policy.md` reason 4 is "separate work of more than about an hour, with
  the estimate". The half sentence about the run's tickets is deleted.
- One PR per run. Independent PRs only when the owner's plan asks for them
  in those words.
- Review rounds stop on severity, not on a count of two. Another round runs
  while the last one had a verified P0 or P1. A round without one is the
  last, and its findings are fixed on the branch without another review. The
  budget is four rounds. When it runs out, or when a round has more than
  half as many verified P0 and P1 findings as the round before, the session
  stops and puts a split or a simpler design to the owner.
- A nit is fixed when it takes minutes, else dropped. It is never ticketed.
- Small work found in a run goes under a claim the run already holds, never
  into a new ticket made to be claimed.

### D. Review tiers from a script

`skills/review-by-harness/tier.sh [--base REF] [repo-dir]` prints the tier of
the change on HEAD from its diff against the merge base. It talks to no model
and not to GitHub. It fails safe: what it does not recognize is rated up or
blocks.

| Tier | When | Reviewers | Share of PRs in the window |
|---|---|---|---|
| `none` | Plain docs only. Code of 10 lines or fewer outside sensitive paths. | CI only | about 23% |
| `single` | Code of 11 to 799 lines. A design spec, plan or public text. Any change on a sensitive path. A file git cannot count. | the `reviewer` route (Codex Sol from Claude, Claude Opus from Codex, Codex Astra from Cursor) | about 59% |
| `council` | 800 lines or more, or 200 or more on sensitive paths, or the owner asks | the `council-1` and `council-2` routes | about 18% |

Why these cuts: no P1 under 50 lines in 30 reviews; P1s start at about 200
lines; from 800 lines roughly one PR in three has a P1.

How it counts:

- Plain docs are a list of paths, not a file type: READMEs, changelogs and
  prose under `docs/`. Only those are left out of the count. Any other file
  is code, Markdown included, so agent instructions (`CLAUDE.md`,
  `AGENTS.md`, skills, prompts, agent definitions) and files the lists do
  not know are counted. A missing pattern then costs a review too many, not
  one too few.
- Lockfiles, minified files, snapshots and common image, font and archive
  types are not counted. A pure rename counts zero, and takes the stronger
  class of its two paths.
- Three things need a review at any size and in any file format: a sensitive
  path (by default auth, secrets, credentials, redaction, hooks, migrations,
  install, release, deploy), a spec, plan or public text, and a file git
  cannot count (binary content, UTF-16 text).
- Git attributes are read from the target branch (`git --attr-source`, git
  2.41 or newer), so a change cannot call its own file binary. Submodule
  pins always show. A failing `git diff` blocks.
- The base is origin's default branch as the clone records it. The script
  does not guess it and blocks when it is not set.

The share column of the table was measured with the first classification
(any Markdown is docs). With the plain-docs list the `single` share will be
higher; phase 3 measures it.

Settings live in `skills/dev-process-lite/routes.default.json`: `merge`
(`auto` or `ask`), `docs` (`pr` or `main`) and a `review` block with the
thresholds and the path lists. A repo overrides single keys in its
`.dev-process/routes.json`. `tier.sh` reads that file from the target
branch, so a change cannot lower its own tier or switch its own merge mode,
and an opt-out that landed after the branch was cut still counts. An unknown
key or a wrong value blocks. A change to that file or to `.gitattributes`
counts as sensitive. `routes.sh` accepts a repo file that holds only
settings, and takes a role the repo file lacks from the default table.

Council seats, per entry harness:

| Entry | `council-1` | `council-2` |
|---|---|---|
| Claude | Codex Astra, high | Antigravity Neon, high |
| Codex | Claude Opus, high | Antigravity Neon, high |
| Cursor | Codex Astra, high | Antigravity Neon, high |

From an Antigravity session the council is Codex Astra plus Claude Opus,
because no harness reviews its own work. The global rule that Astra needs an
explicit override gets one standing exception: a council seat.

Council rules, in `skills/review-by-harness/SKILL.md`:

1. Both seats review the same head at the same time, read-only. Neither sees
   the other's report. `routes.sh` refuses seats that share a harness, name
   the entry harness, or run on Cursor, which serves several vendors.
2. The session verifies each finding as its report arrives and edits nothing
   while a seat is still reading.
3. No substitutes. When a seat cannot run, the review goes on with the other
   one and the PR body says "council incomplete".
4. A council is one round. Later rounds use one seat, the one with the most
   verified P0 and P1 findings.

The gate is the same at every tier: merge when every finding above P3 is
fixed or declined with one line of reason. The PR body records it, one row
per reviewer and round (round, reviewer, head, P0/P1, P2, P3, open). That
table is the score. After the last round, commits that only fix its findings need no
new review; other work added after it does.

Two tooling fixes for the 26 failed launches:

- `routes.sh <entry> <role> --review-args` prints `run.sh` arguments on one
  line, for example
  `--harness codex --model gpt-6.2-sol --effort high --review-only`.
- `run.sh` refuses a `--model` that is not a model id and names that option.

### Where this differs from the draft the owner approved

- Severities stay P1, P2 and P3. Codex emits them natively and all past data
  uses them. The draft's blocker, should and nit names and its `VERDICT`
  line are dropped; the gate is "no open finding above P3".
- `tier.sh` works on a git range, not a PR number, so a session can run it
  before the PR exists.
- The round rule changed. The draft kept the cap of two rounds. On this
  change's own review, round 1 had 6 P1s (Astra) and 2 (Neon), and round 2
  still had 5 (Astra), most of them in text round 1 had read. A cap of two
  would have merged the fixes for those five unread.
- `tier.sh` changed design in review. It first treated any Markdown as docs
  and listed exceptions; rounds 2 and 3 kept finding missing exceptions, each
  one a change rated `none` by mistake. Now only a list of plain-docs paths
  is left out and everything else counts. The `--since` mode, added in round
  1 for work after a review, drew a P1 in round 3 and is gone: such work is
  rated by running `tier.sh` on the whole change again.
- The check that a filed ticket carries a reason is not in wrap-up's
  `check.sh`, which has no board access. It moves to the kanban server in
  phase 2.

## 6. Phases 2 and 3

Text alone has a weak record: the finish-in-the-run rule has existed since
2026-09-17 and was ignored inside invoked runs on 2026-12-01.

1. **Ticket gate, in the kanban server. Shipped** in vossiman/kanban#50.
   `create_ticket` takes a `reason`: `planned`, `owner_requested`,
   `owner_answer`, `authorization`, `foreign_session` or `larger_work`, the
   last with `estimate_hours` above 1. The reason is enforced in the tool
   but stays optional in its schema: a session that loaded the tool before
   the field existed cannot pass it, and states the reason as the first line
   of the body (`Deferred: ...`) instead. A call with neither is refused with
   rule 1. The board shows the reason and can filter by it.
2. **PR and merge gate, as a hook. Shipped** as
   `configs/claude/hooks/dev-process-gate.sh` for Claude Code, Codex, Cursor,
   OpenCode, Antigravity and pi. On PR creation: if this session already
   has an open PR in the repo, block and point at it, unless the new body
   has a `Separate PR: <reason>` line: the owner's reason, or that the part
   is council tier on its own. On merge: refuse when the tier is single or
   council and no review is recorded for the head or an ancestor of it. A
   review is recorded by one line per reviewer and by nothing else:
   `Reviewed: <harness> <model> @ <commit>`, with nothing after the commit,
   which is the head or an ancestor of it that is not on the base branch.
   Tier single needs one such line; a council needs two of different
   harnesses, or one and a line `Council incomplete: <reason>`. The owner's
   waiver is a line `Owner waiver: <their words>` in the PR body; no other
   wording waives. HTML comments and fenced code count for none of these
   lines, and none counts when it is indented.
   A repo is left alone when the PR's target branch (for a
   create, the default branch) has `docs/DEV_PROCESS.md`, as long as the
   call targets that repo.
   It reads only the T3 Code tools and plain shell commands. A leading
   `cd <dir> &&` with one word or one quoted path moves the call to that
   directory first, when it exists; `;` or a line break after the `cd` does
   the same. A `~` is expanded only in a path that is not quoted, as the
   shell does. The rest is plain when it is commands
   joined by `&&` or `;`, with no `$`, backtick, pipe, redirect, `(`, `{`,
   newline, shell keyword or word that starts with `#`. Output handling
   after a command does not count (owner decision, 2026-12-05): `2>&1`, a
   stream sent to `/dev/null`, and a pipe into `tail`, `head`, `cat` or
   `grep`. Each counts only as a word of its own in its usual spelling, and
   a filter only with plain words after it. A redirect attached to an
   argument, another file descriptor than `1` or `2`, a quoted target or a
   comment after a filter leaves the command complex, as before. A create
   with output handling is recorded by asking gh, not from its output,
   unless that output holds the words with which gh refuses a create. A
   quoted `;` or `&&` is an argument, not the end of a command. A plain
   command is split with Python's `shlex`, and the body of a `Separate PR:`
   line comes only from `--body` or from a regular file named by
   `--body-file`, which is read only for a create while the session has an
   open PR. A merge is checked only as the first command: after another
   command it is denied, since that command could change the PR, its body or
   the checkout. For the same reason a create after another command is
   never taken for a retry of the session's open PR. A T3 merge without
   `number` is denied too, since T3 picks
   the PR from the thread's branch. When the whole command is not plain, a
   plain merge that it starts with is still checked: what follows it after
   `&&`, `||`, `;` or a line break cannot change that call, and is only
   scanned for further calls. A backslash before a line break outside
   quotes joins two lines and leaves a command complex. Until 2026-12-05 output handling, and a later command
   that was not plain itself, made the whole command complex: two of
   fourteen merges in three days drew the warning for it, and both went
   through unchecked.
   A shell call's repo is `-R`, a PR URL,
   `GH_REPO` or the local repo, in that order; a create's base is `--base`
   or the default branch. Any other command that calls `gh pr create` or
   `gh pr merge` where a command can start (at the start, after `;`, `&`,
   `|`, `(` or a line break and the keywords that may follow one, or as the
   text of a shell's `-c`) is complex and is not parsed. The same words in a
   commit message or a search pattern are not a call, though quoted text
   with a separator right before them, or a heredoc line that starts with
   them, still counts. A complex merge is allowed with one warning line that
   says a plain call or the T3 tool gets it checked. A complex create is allowed
   while the session has no open PR in the repo, and denied otherwise with
   the way to ask for a separate PR in a plain call.
   After a complex create, gh is asked once for a PR of the current branch
   that is minutes old, and only that one is recorded.
   Limits: it does not check that commits after the reviewed one only fix
   findings. It does not see the GitHub API, the website or a script file.
   It rates a PR only when its exact head is checked out in a worktree of
   the repo, `origin` is the PR's repository and `origin/<base>` has a merge
   base with the head; whatever it cannot find out it allows with one
   warning line, and its messages never quote file text or unchecked
   arguments. It asks gh only for JSON fields that gh 2.45.0 knows. Of a
   stack merge it checks only the named PR.
   Two separate tool calls that create a PR at the same moment both pass.
   Antigravity
   shows a hook no tool output, so there a new PR is recorded only when gh
   finds one that is minutes old on the branch, and a warning goes only to
   the hook's stderr. A subagent's PR counts for the main session on Claude
   Code, Codex and OpenCode; on Antigravity it does not, on Cursor that is
   not verified.
   The first version modelled shell text itself (variables, `cd`, heredocs,
   substitutions, conditionals), and nearly all of about thirty findings in
   three review rounds were in that model. It was replaced by this plainer
   design, which reads only what it can read for certain and takes a stated
   default for the rest. That version still read the review from the prose
   and tables of the "Independent review" section. In the four review rounds
   of #320 most P1s were in that reading (a negated "pending", a fix-commit
   column, an example in a fence), so on 2026-12-02 the fixed `Reviewed:`
   line replaced it.
3. **Repos opt in or out.** `"docs": "main"` where CI does not test docs and
   a push to `main` deploys nothing. `"merge": "ask"` where the owner wants to
   be asked. A repo whose own instructions still say "ask before merging"
   stays opted out until that line is removed. The owner had the line
   removed from aiCodingBaseSetup (#318) and devMachine (#61) on 2026-12-01;
   no repo has asked for docs straight to `main` yet.
4. **Measure.** Shipped as `skills/dev-process-lite/metrics/metrics.py`,
   built from the audit's scripts. Its `README.md` has the definitions and the
   steps for the 2026-12-22 checkpoint:

| Metric | Now | Target by 2026-12-22 |
|---|---|---|
| Wrap-up sessions that file a ticket | 38 of 75 | under 10%, each with a reason |
| Tickets closed within 48 h by a PR of 50 lines or fewer | 47 | under 5 |
| PRs per week (bots and release PRs left out) | about 100 | about 50 |
| PRs of 50 lines or fewer | 32% | under 15% |
| Docs-only PRs | 15% | under 5% |
| Follow-up PRs within 24 h | 25% | under 10% |
| PRs of 200 lines or more with a recorded review | 64 to 72% | 100%, or waived by the owner |
| Docs-only PRs reviewed | 29% | specs and public text only |
| Failed review launches | 26 | 0 |

After 20 council reviews: keep the second seat if it produced a verified P1
or P2 that the first seat missed in at least 30% of PRs. If not, drop to a
single Astra seat.

### Decisions after the first run (2026-12-02)

The run that shipped phases 2 and 3 left four questions, and the owner asked
a fifth about wrap-up. The owner decided:

1. **One PR per part that is council tier on its own.** #319 carried three
   tickets, grew to 5,087 lines and had a P1 in each of three rounds, all in
   the gate hook. Split, the other parts merged at once and the hook alone
   went 2, 1, 1, 0 verified P1s. Rule 3 and policy section 4 say so, and the
   gate takes the body line `Separate PR: council tier on its own`. The bar
   is what `tier.sh` prints for the part on its own: by default 800 changed
   lines of code, or 200 on sensitive paths, and a repo may set both. So
   this brings no micro PRs back.
2. **No new deferral reason for "blocked on a date".** The board's `planned`
   reason with a `due_date` covers a later phase of an approved plan. Rule 2
   and policy section 2 now name it.
3. **The review record is a fixed line.** See item 2 above. `run.sh` prints
   the line ready to paste. A PR body without it is blocked with a message
   that shows it.
4. **The session rates findings, with one exception.** A finding the
   reviewer marked P0 or P1 that holds up in the code is fixed, or declined
   only with the owner's yes. Rating it lower and fixing it needs no
   question, and neither does a finding that does not hold up. In #320 that
   would have been one question in four rounds.
5. **Wrap-up follows the process.** `/wrapup` runs a review that this
   session's open PR still lacks when the tier is single, and merges. A PR
   that still needs a council review carries over; one whose review is
   settled merges under the usual conditions. Its `check.sh` prints what the
   merge gate would answer for the open PR. The skill points at rules 2 and 5 where it used
   to restate them, and the global section names it: a check of the rules,
   not a second chance.

## 7. pstack and tstack

Both are skill packs for coding agents, named after gstack.

- **tstack** (Theo Browne, github.com/t3dotgg/tstack, October 2026). Its
  `council` sends a change to three flagship models from three vendors in
  parallel; each gives a score out of 10; the loop runs "until all delegates
  are satisfied". There is no rubric, no threshold and no round cap. Its
  `sol-loop` is stricter: findings are `blocker`, `should` or `nit`, a
  forced verdict line, a budget of 3 rounds (5 for security), and "budget
  end is not approval". `full-send` chains prove, review, PR, babysit and
  merge on a written merge gate. Reported problems: a parent waiting 9 to 10
  hours on a review with no deadline; Sol running at low effort because the
  skill sets none.
- **pstack** (Lauren Tan of Cursor, in github.com/cursor/plugins). About 60
  skills. `interrogate` runs three reviewers; a finding survives only if the
  reviewer shows it with a command and the overseer re-runs it. No scores.
  `autopilot-full` reviews once on the finished head, uses one verifier
  after a small fix and none after a wording change.

Neither author publishes results. No one has measured a council against a
single reviewer.

Taken from them: a severity gate instead of a score, a round budget that is
not an approval when it runs out, review in proportion to the change, no
substitutes, no edits while a reviewer reads. Left out: the score out of 10
and the loop without a cap. Our own 12-round case and tstack's 9-hour waits
show where that leads.

## 8. Limits of the evidence

- Desktop transcripts start on 2026-11-01. Codex was almost only a reviewer,
  so its invocation rate as an entry harness could not be tested.
- "Small" versus "legitimately deferred" for tickets is a reader's judgement.
- Real versus false findings rest on what the calling session wrote in the PR
  body, plus a 52-finding sample on vossisrv (about 6% rejected).
- "No review recorded" is an upper bound: a review mentioned only in a
  transcript is missed.
- Council data: one parallel case and a handful of sequential ones.

## 9. Where the data is

The audit's scripts and raw data are not in this repository. They are on the
owner's desktop, in the `out/2026-12-01-dev-process-audit/` directory of the
aiCodingBaseSetup checkout under devMachine (`local-process`, `local-review`,
`srv-process`, `srv-review`, `pr-stats`).

