# Plan: cut bats suite wall time without dropping guards

Date: 2026-12-30. Repo: aiCodingBaseSetup, `main` at `836d2c0`.
Status: round 4 on `c4cf2c0` accepted; this revision records those findings.

## What the council changed

Checked against the code before accepting.

- **P1 (both seats):** dropping the first stop signal does not strand
  `sleep`. The ticker installs its trap at `lib/update-progress.sh:88`
  before `sleep "$interval" &` at line 90, and
  `_aicoding_progress_stop_ticker` retries for up to 2 s. The existing
  lost-stop test passes in about 55 ms on `836d2c0`. A lost first TERM
  also does not kill the ticker. The leak paths that hold are: TERM
  between forking `sleep` and assigning `sleeper=$!`, and `SIGKILL` of
  the ticker after the stop loop, which skips the trap. The regression
  now waits until that sleeper exists, then `SIGKILL`s the ticker.
- **P2:** lowering `T3_READY_TIMEOUT` for every T3 test saves nothing on
  successful starts and can flake under load. `t3_ready` uses integer
  `SECONDS`. Keep the helpers at 15 s and shorten only the three
  negative cases whose fake stays alive: red connect, missing tunnel,
  and identity change on update.
- **P3:** `blueprint-deploy.bats` is not edited. The claim test fails
  under inherited local mode because `_managed_claim_shared` returns
  before writing the marker. Also unset inherited `AICODING_PROFILE`.

Round 2 on the implementation:

- **P2 (both seats):** `T3_READY_TIMEOUT=2` on the identity-change
  test also shortened the healthy rollback start. That test keeps the
  helper default of 15 s. The two negative start tests use 4 s so the
  fake can write `server-runtime.json` and reach the connect and
  tunnel checks.
- **P2 (Codex):** a ticker in its own process group survived a
  `SIGKILL` of the supervisor and kept stderr open until the next
  30 s tick. The ticker stays in the supervisor's group and checks the
  owner every 0.1 s. Stop signals only that ticker PID, not a process
  group that could have been reused.
- **P3:** `run.sh` now says the leak is an environment that already
  exports `AICODING_BLUEPRINT_LOCAL=1`. The progress regression also
  asserts the sleeper is gone. The plan now names `T3_READY_SETTLE`.

Round 3 on `04a25aa`:

- **P2 (Codex):** stop killed a stamped sleeper PID. After the 0.1 s
  sleep exits, that number can belong to another process. Stop now
  signals only the ticker. The redirected sleeper expires on its own.
- **P2 (Codex):** `mktemp` for the stamp made the wrapper return 1
  without running the command when `TMPDIR` was unwritable, including
  nested mode. The stamp is gone, so progress bookkeeping cannot skip
  the operation.
- **P2 (Codex):** two `awk` processes per 0.1 s poll added hundreds of
  forks per interval and ignored their own runtime. The ticker converts
  the interval once and reports from the clock with shell arithmetic.
- **P2 (Codex):** the regression wrote `123n` because `'%s\n'` ended
  the `bash -c` quotes. It now records a numeric PID and waits up to
  1 s for the bounded sleeper to exit.
- **P3:** `run.sh` and this plan now say tests select local mode and
  host profiles in fixtures or test bodies.

Round 4 on `c4cf2c0`:

- **P2 (Antigravity):** the ticker used one handler for EXIT and
  TERM. A normal stop sent TERM during `wait`, the handler reaped
  `$sleeper` and called `exit 0`, then EXIT ran the same handler
  again and could signal a reused PID. TERM now only exits. EXIT
  reaps the live child once and clears `$sleeper`.
- **P3:** section 4 no longer lists `t3-switch.bats`. That file
  stayed at the 15 s helper default.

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

`_aicoding_progress_run_impl` starts a ticker subshell. After installing
its trap, the ticker backgrounds `sleep "$interval"` (default 30) and
then assigns `sleeper=$!`. The ticker redirects only stdin; stdout and
stderr stay the caller's, so that `sleep` inherits both.

Two paths leave `sleep` holding those pipes after the ticker is gone:

1. TERM delivered between `sleep "$interval" &` and `sleeper=$!` runs
   the trap with an empty `$sleeper`, so the trap exits without killing
   `sleep`.
2. `_aicoding_progress_stop_ticker` escalates to `kill -KILL "$ticker"`
   if the ticker is still alive after the retry loop. `SIGKILL` skips
   the trap and strands `sleep`. The same happens if something else
   `SIGKILL`s the ticker: stop then sees the PID gone and never signals
   the leftover child.

The existing test `a stop signal the ticker loses does not hang the
operation` only checks that `aicoding_progress_run` itself returns
under `timeout 10`. Dropping the first stop still lets a later retry
reach a ticker whose trap can reap `sleep`, so that test passes on
`836d2c0`.

### Change

1. Keep the ticker in the supervisor's process group, so a forced
   kill of that group also ends the ticker.
2. Redirect the ticker subshell stdout to `/dev/null` and keep stderr.
   `aicoding_progress_log` writes to a recorded path or stderr;
   `aicoding_ui_spin` writes to `AICODING_UI_FD`.
3. Redirect the ticker `sleep` so it does not inherit stdout or
   stderr: `sleep "$poll" >/dev/null 2>&1 </dev/null`. Poll at 0.1 s,
   or at the configured interval when that is shorter. Check the
   owner after every poll. Convert the interval to milliseconds once
   and log or spin when the clock reaches the next deadline.
4. Give the ticker an EXIT trap that reaps its current `$sleeper`
   child once. TERM, INT and HUP only exit, so the EXIT trap does
   not run a second time against a PID that `wait` already released.
5. Stop the ticker by signalling that ticker PID only. Do not signal
   a process group, and do not signal a stamped sleeper PID that may
   already have been reused. A leftover `sleep` has closed stdio and
   exits within 0.1 s.
6. In `run.sh`, export `AICODING_PROGRESS_INTERVAL=0.1` unless the
   caller already set it. The suite-wide default is a backstop, not
   the fix: production callers still use 30 s.

### Regression test

Add one test in `update-progress.bats`. With
`AICODING_PROGRESS_INTERVAL=30`, run `aicoding_progress_run` whose
operation waits until the ticker has a live `sleep` child, then
`SIGKILL`s the ticker. `run` captures stdout through a pipe, so a
leftover `sleep 30` holding that pipe makes the bats test take about
30 s. The test asserts it finishes in under 5 s, that the recorded
sleeper PID is numeric, and that the sleeper is gone within 1 s. On
`836d2c0` the elapsed-time assertion fails. After the change it
passes. Keep the existing lost-stop test.

## 2. `run.sh` isolates inherited blueprint mode

Files: `tests/bats/run.sh`.

### Failure

On 2026-12-30 a local suite run inherited `AICODING_BLUEPRINT_LOCAL=1`
from the agent environment. Three `blueprint-deploy.bats` tests failed:

- `release order: an older release leaves shared files to the newer one`
- `release order: a release at least as new writes and claims the shared roots`
- `release order: a release without an ordinal yields to any marker`

`_managed_newer_release_owns_shared` returns immediately when
`AICODING_BLUEPRINT_LOCAL=1`, so the older-release and no-ordinal
cases write. `_managed_claim_shared` also returns immediately in that
mode, so the claim case never updates `.aicoding-release`. The same
three tests passed with that variable unset. CI does not set it, so
the PR stayed green.

An inherited `AICODING_PROFILE=host` would likewise change container
profile checks such as `e2e.bats`.

### Change

At the top of `run.sh`, after `BLUEPRINT_ROOT` is set, unset inherited
variables that select a live blueprint, clone, or profile and that
tests set themselves when they need them:

- `AICODING_BLUEPRINT_LOCAL`
- `AICODING_BLUEPRINT_CLONE`
- `AICODING_BLUEPRINT_REMOTE`
- `AICODING_PROFILE`

Do not unset `HOME`, `PATH`, or secrets. Tests that need local mode
or a host profile already export it in their fixtures or test bodies.

### Regression test

The three existing release-order tests are the guard: they fail when
`AICODING_BLUEPRINT_LOCAL=1` leaks in. A `run.sh` comment names the
2026-12-30 failure.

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

## 4. Negative T3 starts use a short ready timeout

Files: `tests/bats/t3-own.bats`.

### Failure

`t3_ready` loops until `T3_READY_TIMEOUT`. Helpers set that to 15 s.
When the fake stays alive but never becomes ready, the test waits the
full 15 s. On 2026-12-30 those cases were:

- `start: a red connect status is not ready` (19 s local)
- `start: a missing tunnel is not ready` (19 s local)
- `update: a target that changes identity is rolled back with identity restored`
  (29 s local). `T3_TEST_CHANGE_ENVID` keeps the server running while
  `environment-id` no longer matches, so `t3_ready_once` fails and
  `t3_running` stays true.

Successful starts do not return immediately after `t3_ready_once`
succeeds: `t3_ready` then sleeps `T3_READY_SETTLE` and checks again.
That settle is 1 s in the test harness and 30 s in production.
Lowering the helper default would also leave as little as 2 s of
wall time because `t3_ready` uses integer `SECONDS`.

### Change

Keep `T3_READY_TIMEOUT=15` in `t3-helpers.bash` and
`t3-scheduled.bats`. In the two negative start tests, set
`T3_READY_TIMEOUT=4` so the fake can write `server-runtime.json` and
reach the connect and tunnel checks. Leave the identity-change test
at the helper default: `t3-update` starts the old version again on
rollback, and that start must keep the normal readiness budget.

Do not change the production default in `lib/t3.sh` (`T3_READY_TIMEOUT`
90).

### Regression test

The three existing tests still assert the failed start or rollback.
After the change the two start cases must finish in under 10 s on an
idle machine. The identity rollback keeps the 15 s helper timeout.
No new test: the elapsed time is the suite cost, and the assertion is
the behaviour.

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
4. Shorten the two negative T3 start timeouts.
5. Update `CLAUDE.md`.
6. Run `bash tests/bats/run.sh` before push.

## Acceptance

- The new progress test fails on `836d2c0` after the operation
  `SIGKILL`s a ticker that already has a live sleeper, and passes
  after the ticker change.
- With `AICODING_BLUEPRINT_LOCAL=1` in the caller environment, the
  three release-order tests pass.
- The four named symlink tests are gone; one replacement test covers
  the same four helpers.
- The three negative T3 cases still fail or roll back. The two start
  cases finish in under 10 s on an idle machine. The identity rollback
  keeps the 15 s helper timeout so the restored server can become ready.
- `CLAUDE.md` no longer claims a ~70 s suite.
- Full suite via `bash tests/bats/run.sh` is green.
