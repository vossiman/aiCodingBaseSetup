# Plan: cut bats suite wall time without dropping guards

Date: 2026-12-30. Repo: aiCodingBaseSetup, `main` at `836d2c0`.
Status: proposed. Implementation waits on council review of this plan.

## Context

The suite has 2262 bats tests in 113 files. On 2026-12-30 a full
`bash tests/bats/run.sh` on the 16-core desktop took 219 s. GitHub
`tests.yml` runs the same suite on `ubuntu-latest` with a 20 minute job
timeout; recent successful bats steps took 13 to 18 minutes. `CLAUDE.md`
still says the parallel suite is ~70 s wall, which matched August 2026,
when the suite had about 200 tests.

A timed review of that suite found that most tests are cheap: 1688 of
2262 finished in under 500 ms on CI. The large files by count
(`secrets-deny-hook.bats` 136 tests / 48 s, `version-retention.bats`
115 tests / 37 s) stay. This plan does not delete tests in a sweep.

Five fixes follow. Each names the failure it guards.

## Goals and non-goals

- Goal: stop a finished progress operation from holding the caller's
  stdout for the ticker interval (default 30 s).
- Goal: stop inherited aicoding runtime variables from changing suite
  results.
- Goal: stop paying a full `install.sh` plus boot sync once per missing
  helper symlink when one boot can restore them together.
- Goal: stop T3 tests waiting the production-scale ready timeout when
  the fake has already failed.
- Goal: make `CLAUDE.md` state the suite times a reader will actually
  see.
- Non-goal: deleting cheap tests, rewriting `install.sh` fixtures for
  every sync test, or changing production T3 ready timeouts.
- Non-goal: splitting the kanban-work or bugsink Python wrappers. Those
  36 s and 12 s runs are real contract coverage.

## 1. Progress ticker must not pin the caller's stdout

Files: `lib/update-progress.sh`, `tests/bats/update-progress.bats`,
`tests/bats/run.sh`.

### Failure

A short `aicoding_progress_run` (release digest, staging) returns, then
bats still waits about 30 s, or about 60 s when two such runs leak.
The same cheap `runtime.bats` test took either ~220 ms or ~30.2 s
across twelve serial runs on 2026-12-30. CI showed the same 30 s / 61 s
cluster on a different subset of tests.

### Mechanism

`_aicoding_progress_run_impl` starts a ticker subshell. The ticker
immediately backgrounds `sleep "$interval"` (default 30). The ticker
redirects only stdin (`</dev/null`); stdout and stderr stay the
caller's. `stop_ticker` sends TERM to the ticker PID. The comment
above that function already records that a signal arriving before the
ticker installs its trap is lost. If the ticker dies on that first
TERM, its `sleep` child keeps the inherited stdout. bats waits for
that pipe to close, so the TAP line reports ~30 s even though the
test body finished.

The existing test `a stop signal the ticker loses does not hang the
operation` only checks that `aicoding_progress_run` itself returns
under `timeout 10`. It does not check that the caller's pipe closes.

### Change

1. Start the ticker in its own process group, the same way the
   operation already uses `set -m`.
2. Redirect the ticker `sleep` so it does not inherit stdout or
   stderr: `sleep "$interval" >/dev/null 2>&1 </dev/null`.
3. Stop the ticker by signalling that process group, then fall back
   to the current PID kill/wait. A leftover `sleep` then dies with
   the group, and even if it does not, it no longer holds the pipe.
4. Keep the ticker's own stderr for `aicoding_progress_log` when no
   log path is recorded. Do not send the whole ticker to `/dev/null`.
5. In `run.sh`, export `AICODING_PROGRESS_INTERVAL=0.1` unless the
   caller already set it. `update-progress.bats` and `ui.bats` already
   do this per file. The suite-wide default is a backstop, not the
   fix: production callers still use 30 s.

### Regression test

Add one test in `update-progress.bats`: a quick `aicoding_progress_run`
with `AICODING_PROGRESS_INTERVAL=30` must finish in under 5 s as
measured by the bats test itself. `run` captures stdout through a
pipe, so a leftover `sleep 30` holding that pipe fails the elapsed
check. Force the lost-stop race the same way the existing test does
(drop the first non-`-0` `kill`) so the case does not depend on
timing luck. Keep the existing lost-stop test.

## 2. `run.sh` isolates inherited blueprint mode

Files: `tests/bats/run.sh`, `tests/bats/blueprint-deploy.bats`.

### Failure

On 2026-12-30 a local suite run inherited `AICODING_BLUEPRINT_LOCAL=1`
from the agent environment. Three `blueprint-deploy.bats` tests failed:

- `release order: an older release leaves shared files to the newer one`
- `release order: a release at least as new writes and claims the shared roots`
- `release order: a release without an ordinal yields to any marker`

`_managed_newer_release_owns_shared` returns immediately when
`AICODING_BLUEPRINT_LOCAL=1`. The same three tests passed with that
variable unset. CI does not set it, so the PR stayed green.

### Change

At the top of `run.sh`, after `BLUEPRINT_ROOT` is set, unset inherited
variables that select a live blueprint or clone and that tests set
themselves when they need them:

- `AICODING_BLUEPRINT_LOCAL`
- `AICODING_BLUEPRINT_CLONE`
- `AICODING_BLUEPRINT_REMOTE`

Do not unset `HOME`, `PATH`, or secrets. Tests that need local mode
already export it in `setup()`.

### Regression test

The three existing release-order tests are the guard: they fail when
`AICODING_BLUEPRINT_LOCAL=1` leaks in. Add one assertion in
`blueprint-deploy.bats` is unnecessary if `run.sh` unsets the
variable before bats starts. A `run.sh` comment names the 2026-12-30
failure.

## 3. One boot restores every missing helper symlink

Files: `tests/bats/sync.bats`.

### Failure this still guards

After install, a boot sync must put back managed helper symlinks that
`~/.local/bin` lost. That is a real restart failure: the dvw catalog
execs `dvw-probe` through the docker proxy, and the other helpers are
the same class of missing `~/.local/bin` entry.

### What is redundant

These four tests each run `install.sh` and `aicoding_sync --boot`,
then check one symlink:

- `sync --boot restores a missing dvw-probe symlink`
- `sync --boot restores a missing agent-notify symlink`
- `sync --boot restores a missing aicoding-status symlink`
- `sync --boot restores a missing kanban-work symlink`

On CI each took about 11.5 s. The later test
`sync --boot restores missing dokploy-api and kuma-admin symlinks`
already restores seven helpers in one boot.

### Change

Replace the four single-symlink tests with one test that removes
`dvw-probe`, `agent-notify`, `aicoding-status` and `kanban-work`,
runs one install and one boot, and asserts each symlink. Keep the
comment that names the dvw restart failure. Keep the distinct
kanban-post cases (stale release symlink, regular file, foreign
symlink) and the Claude/Codex wrapper restore: those catch different
failures.

Name each deleted test in the PR body.

## 4. T3 tests use a short ready timeout

Files: `tests/bats/t3-helpers.bash`, `tests/bats/t3-scheduled.bats`.

### Failure

`t3_ready` loops until `T3_READY_TIMEOUT`. Helpers set that to 15 s.
The negative starts `start: a red connect status is not ready` and
`start: a missing tunnel is not ready` therefore wait the full 15 s
after the fake has already failed. On 2026-12-30 they took 16 to 19 s
each.

### Change

Set `T3_READY_TIMEOUT=3` in `t3_test_setup`. Successful fake starts
become ready well under 3 s. Tests that need a different value
already override it (`t3-boot.bats` uses 2). Change the
`t3-scheduled.bats` override from 15 to 3 as well, unless a case
there still needs the longer wait; if one does, leave that case's
override and say why in the test.

Do not change the production default in `lib/t3.sh` (`T3_READY_TIMEOUT`
90).

### Regression test

The two existing negative start tests still assert exit 1. After the
change they must finish in well under 15 s. No new test: the elapsed
time is the suite cost, and the assertion is the behaviour.

## 5. Document the real suite times

Files: `CLAUDE.md`.

Replace the ~70 s and ~40 s claims with the 2026-12-30 measurements:
about 4 minutes on a 16-core desktop with GNU parallel, and about
13 to 18 minutes for the GitHub `tests.yml` bats step. Keep the
instruction to check the serial warning and `--timing` output when a
run feels slow. No test asserts the old numbers.

## Order of work

1. Ticker leak and the `update-progress.bats` regression.
2. `run.sh` environment isolation and the short progress interval
   backstop.
3. Collapse the four sync symlink tests.
4. Shorten T3 ready timeouts.
5. Update `CLAUDE.md`.
6. Run `bash tests/bats/run.sh` before push.

## Acceptance

- The new progress test fails on `836d2c0` under the forced lost-stop
  race, and passes after the ticker change.
- With `AICODING_BLUEPRINT_LOCAL=1` in the caller environment, the
  three release-order tests pass.
- The four named symlink tests are gone; one replacement test covers
  the same four helpers.
- The two negative T3 start tests still fail the start, and each
  finishes in under 10 s on an idle machine.
- `CLAUDE.md` no longer claims a ~70 s suite.
- Full suite via `bash tests/bats/run.sh` is green.
