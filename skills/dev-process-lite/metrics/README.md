# Dev process metrics

`metrics.py` produces the table of section 6 item 4 in
`docs/superpowers/specs/2026-12-01-dev-process-always-on-design.md`
(aiCodingBaseSetup) for any date range. Python 3, standard library only. It
reads transcripts and GitHub and writes nothing but its own output. The output
holds counts, ids, repo names, branch names, PR numbers and titles, and ticket
keys: no transcript text, no PR bodies, no file paths.

Both dates are included and are read as UTC days. Use the same range for every
command; `report` refuses a mix.

## Commands

```bash
M=~/.claude/skills/dev-process-lite/metrics/metrics.py
R="--since 2026-12-02 --until 2026-12-22"

# 1. Transcripts on this host
python3 $M collect $R > desktop.json

# 2. Transcripts on the server: one scan at a time, read-only, low priority
ssh vossisrv "nice -n 19 ionice -c3 python3 - collect \
  --claude-projects ~/devpod/claude/projects \
  --codex-sessions ~/devpod/codex/sessions $R" < $M > server.json

# 3. Pull requests (gh must be logged in; about two minutes for 30 repos)
python3 $M prs $R > prs.json

# 4. The table; leave --tickets out when there is no export
python3 $M report --collect desktop.json server.json \
  --prs prs.json --tickets tickets.json > report.md
```

`collect` skips files that were not modified since the first day, so the large
Codex folder on the server is not read in full. It leaves out distiller and
probe sessions and counts only records inside the range. Claude Code deletes
old transcripts, on the desktop after about 30 days: run `collect` before the
first day of the range gets that old.

## The ticket export

Agents reach the board only through the kanban MCP, so an agent writes this
file:

```json
{
  "schema": "dev-process-metrics/tickets@1",
  "exported_at": "2026-12-22",
  "tickets": [
    {"key": "DVW-1", "repo": "dvw", "status": "done",
     "created_at": "2026-12-03T10:00:00", "done_at": "2026-12-03T11:00:00",
     "pr_refs": ["https://github.com/vossiman/dvw/pull/1"]}
  ]
}
```

1. `list_tickets` with `status: "done"`, `done: "all"` and `limit: 200`. Pass
   `next_cursor` back as `cursor` until it is empty. Keep the rows whose
   `updated_at` is on or after the first day. These rows have no creation
   date, so each one needs step 2.
2. `get_ticket` for each kept key. Take `key`, `repo`, `status`, `created_at`
   and `done_at` as they are.
3. `pr_refs`: every `references` entry in `work_history` that is a PR link
   (`.../pull/N`). Read the `References:` part of a "completed work" comment
   too. `"#12"` and `12` mean a PR in the ticket's own repo, `"dvw#12"` one in
   dvw, both of the owner that `prs` read. A reference to another owner's repo,
   such as `https://github.com/other/dvw/pull/12`, counts as missing. A PR whose
   title or branch holds the ticket key is found without a reference.

Leave titles and bodies out. Tickets that are not done may be left out.

## How each metric is counted

`report` prints one line per metric. Mechanical metrics repeat exactly.
Heuristic ones rest on a word match, so compare the trend and look at the
cases at the end of the report. Where a definition is ours and not obvious:

- A **ticket key** follows the board's rule: the repo name in capitals without
  other signs, then a number. It must hold a letter, so a date is not a key.
- `prs` first searches all of the owner's PRs created or merged in the range,
  then asks each repo that holds one; a repo's last push does not matter. Past
  GitHub's limit of 1000 search results it asks every repo. A PR whose body
  the script cannot read is counted without its body, comments and reviews;
  the report lists it under the cases.
- `prs` also looks outside the range: one day before for PRs that a follow-up
  can point at, two days after for PRs that close a ticket quickly. Those go
  into `outside` and count in no PR metric. The report says how many ticket
  references it could not find. A quick close needs every linked PR to be at
  most 200 lines, so a ticket that names a missing PR is left out of that
  count and listed under the cases, unless a known PR of it is above 200.
- The **PR size** leaves out lockfiles and generated files. GitHub lists the
  first 100 files; the lines of files past that count in full.
- A **wrap-up ticket** is a `create_ticket` call between a `/wrapup` prompt
  (Claude Code) or a `$wrapup` prompt (Codex, or typed in Claude Code) and the
  next prompt. Retries count. In Codex the script reads the prompts and the
  kanban MCP calls of the rollout.
- A **failed launch** is a Codex review rollout whose model is not a model id,
  or a launch that `run.sh` refused for that reason. The refusal is read from
  the output of a Claude Code tool call or a Codex command, and counts once
  per session and call even when two hosts' files hold it. `report` reads only
  `collect` files that record Codex refusals (`collect@2`); collect again for
  an older one.
- An **interactive session** is neither a worker, a reviewer, a probe nor a
  one-shot run. Old T3 versions wrote `sdk-ts` for interactive sessions; such
  a session counts from its second prompt.
- A **recorded review** is a line `Reviewed: <harness> <model> @ <commit>` in
  the PR body (the line the merge gate reads, by the gate's rules for the
  line: not in a fence or an HTML comment, no placeholder, nothing after the
  commit; the commit itself is not checked, and a harness the tool does not
  know keeps its name), the audit's word match on the PR body, comments and
  GitHub reviews, or a score table (round, reviewer, head, P0/P1, P2, P3,
  open) in the body. A score row counts only with a reviewer (not `TBD`,
  `none`, `-` and the like) and a head that looks like a commit. The word match
  does not read the score tables of the "Independent review" part, so a
  reviewer named only in an unfilled row is no review. A PR that says it in
  other words is missed.
- The **tier** uses the lists and thresholds in `../routes.default.json`. A
  test compares it with `tier.sh`. Known gaps: a repo's own
  `.dev-process/routes.json`, the old path of a rename, and binary files.
- The **council** metric is a rough count from the PR body alone: findings are
  matched by the "Seat" column, or by the P1 and P2 counts when no row of it
  names one of the two reviewers. Nothing checks whether two findings are the same defect.

## The 2026-12-22 checkpoint

Window: 2026-12-02 to 2026-12-22. Run it on the desktop on 2026-12-23, or late
on 2026-12-22. A ticket from the last two days can still close quickly until
2026-12-24; for a final number repeat commands 3 and 4 and the export after it.

1. Run commands 1 to 3 above with that range. Desktop transcripts from
   2026-12-02 are deleted from about 2027-01-01.
2. Export the tickets as described.
3. Run `report` and write the result to
   `out/2026-12-22-dev-process-metrics.md` in the aiCodingBaseSetup checkout.
4. Compare with the targets in the table, and with
   `out/2026-12-01-dev-process-metrics-baseline.md`, which the same tool
   produced for 2026-10-15 to 2026-12-01. That is the fair comparison: several
   audit numbers came from a model that read each case.
5. Read the cases at the end of the report. A PR listed there may have the
   owner's waiver, or a review in words the script does not know.
6. Council: with 20 or more council PRs, keep the second seat at 30% or more,
   else drop to one Astra seat. With fewer, say how many there are and wait.
   Check each yes and each unclear case by hand before deciding.
7. Put the outcome on the checkpoint ticket and the owner's decision in
   the spec.
