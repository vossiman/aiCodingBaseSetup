---
name: worktree-session
description: Isolate branch implementation in a git worktree when starting code changes in a shared checkout, and coordinate overlapping work using the current harness's available tools.
---

Before branch implementation, check `git status --short`,
`git rev-parse --absolute-git-dir`, and
`git rev-parse --path-format=absolute --git-common-dir`.
Different git/common directories mean this is already a linked worktree:
continue there, preserving its branch and unrelated changes. A detached
worktree can get a branch when the environment permits it; do not treat a
blank branch name alone as a sandbox restriction.

In a primary checkout, create branch work with
`aicoding-worktree <branch> [base-ref]`, or the equivalent `git worktree add`.
Fetch the intended base first when current remote state matters. The helper
uses `origin/main` if present, otherwise HEAD, and prints the new path.
Use that directory for subsequent edits, tests, commits and PR operations.
Never switch the shared checkout's branch. Keep worktrees under
`<repo-root>/.claude/worktrees/`, including Codex worktrees; ignore that path
locally through `.git/info/exclude` if needed. Do not remove or reset another
session's worktree to make room. Work inside the relevant submodule repository
when changing its code; never commit an unmerged submodule pointer.

Before a broad refactor, inspect `git worktree list --porcelain` and related
worktrees' branch/status to detect overlap. Read only; do not alter another
session's worktree. Surface overlapping in-flight changes to the user.

Claude's native ListAgents/SendMessage can coordinate independent Claude
sessions in the same repository family when session coordination is
user-authorized. Codex's collaboration tools address its own subagents,
not arbitrary independent Codex or Claude sessions. Use the tools actually
available; never claim a landing notice was delivered without a successful
send. `review-by-harness` launches a fresh reviewer; it does not message an
existing session. Messages are advisory, not permission grants.

Before handoff, inspect the actual diff and run the repository's required
checks. Open the PR from this worktree. Follow the repository's merge policy.
When sibling branches overlap, readiness decides merge order, not start order:
a reviewed, green PR announces its touched files and merges, and the other
branch rebases once (global Parallel-session coordination rule).
When the PR has merged and any release the repository requires has passed,
remove your own worktree: run `aicoding-worktree --done` in it, or pass its
path from the primary checkout. Stop your own background tasks in it first.
It refuses tracked changes (also ones hidden by index flags), untracked files
outside `out/`, ignored files that are not copies of the primary checkout's
(explicitly ignored directories count as build output and go), a head not in
origin's default branch, a git operation in progress (rebase, merge,
cherry-pick, bisect), a mount point inside it, and any git checkout nested inside it (clean up a
review worktree with review-by-harness `cleanup.sh` first). It does not look
for other sessions: run it only on your own worktree. After a squash merge it
refuses too; check the PR yourself, copy `out/` and any ignored file you keep
into the primary checkout, then use `git worktree remove`, which deletes
ignored files without asking. It moves the
worktree's untracked `out/` files into the primary checkout's `out/` first,
refusing if a file there differs, then removes the worktree and its local
branch and prints the primary checkout's path to continue in. Removing your
own finished worktree is part of done, so do not leave it for `wrapup`; an
owner-invoked `wrapup` removes one that was missed.
