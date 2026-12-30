# aiCodingBaseSetup

Devbox blueprint: machine provisioning (`install.sh`, `lib/`) plus the configs
it deploys (`configs/`). Integrate via PR by convention; merge as the global
Dev process rules say (owner decision 2026-12-01: this repo no longer asks
first); delete merged branches. Note `main` carries no branch protection and no
ruleset (verified 2026-08-31): nothing enforces this, so it holds only as
long as people and agents follow it.

## Delivery channels

- **Dev / parent submodule** — editable checkout (e.g. `devMachine` →
  `devpod/aicoding`), pinned to a SHA.
- **Runtime** — verified bootstrap and update commands select an exact
  CI-qualified `main` commit, stage it under
  `~/.local/share/aicoding/versions/`, then atomically activate stable
  `~/.local/bin/aicoding-*` launchers. Startup only ensures the persistent
  six-hour scheduler; it does no foreground network work.
- **Local iteration** — pass `--blueprint /path/to/checkout` to
  `aicoding-sync` or `aicoding-install`. The selected working tree is used
  verbatim, including uncommitted edits; local mode never fetches or resets it.
  Start with `aicoding-sync --blueprint "$PWD" --dry-run`.

## Tests

- **Run the suite before EVERY push — no change is "docs-only".** Guard
  tests assert workflow triggers, doc contracts, and cross-file pins, so
  edits to `.github/`, comments, or docs can go red in CI (paid for
  2026-08-09, #57: removing the build cron without updating the guard test
  in `image.bats` that asserted it).
- ALWAYS run the suite via `bash tests/bats/run.sh`, never bare `bats`. run.sh
  locates bats itself (npx fallback), runs parallel (about 4 minutes on a
  16-core desktop; the GitHub `tests.yml` bats step takes about 13 to 18
  minutes), and exports the guard env (`AICODINGSETUP_SKIP_NETWORK=1`,
  fail-fast git-SSH, LFS stub).
- Tests execute the REAL `install.sh`/`sync.sh` — anything those scripts can
  launch, the tests will launch. Two rules paid for by incidents:
  - Gate every new network call or daemon start behind
    `AICODINGSETUP_SKIP_NETWORK` (2026-06-12: an ungated paseo daemon start
    spawned ~35 real daemons under bats and took the host down).
  - Stub every new external binary in the bats stub loops in the SAME commit
    that introduces the reference, and check for leaked processes after runs.
- Three more rules, paid for on 2026-08-08 (#56):
  - **Agent CLIs (claude/opencode/codex/…) count as external binaries — stub
    them in every file that runs the real install.sh/sync.sh.** Five
    e2e/regression tests once hit the live `claude` CLI at 146–175 s EACH,
    dictating the whole suite wall (7–10 min); stubbed, the suite then ran
    under a minute, and it is the 4 minute / 13–18 minute figures above now.
    The bare `tests.yml` CI runner enforces this: unstubbed binaries don't
    exist there, so such tests fail the PR instead of silently slowing dev.
  - **Never assert with bare `! cmd`** — command-level `!` is errexit-exempt,
    so the assertion can never fail its test. Use `if cmd; then false; fi`
    (or `run` + status). A regressions guard greps the suite for offenders.
  - **Never accept a silent serial run.** run.sh warns loudly when GNU
    parallel is missing; if the suite feels slow, check the warning and the
    per-test `--timing` output before blaming the machine.
- **A new result reason code needs an entry in `lib/status-reasons.json`** (what it
  means, what fixes it) so `aicoding-status --doctor` can explain it. The
  static scan and the run.sh audit fail the suite otherwise.
- Tests must never write into `$BLUEPRINT_ROOT` (the real checkout); use the
  `blueprint_copy` helper. Mutations look fine serially but poison parallel
  runs and killed runs leak edits into the working tree.
- Suite silently runs 0 tests under `--jobs`? moreutils' `parallel` is
  shadowing GNU parallel (run.sh probes for this; install.sh provisions GNU).

## tmux artifact regression

If stale-fragment artifacts return on some box: check the running SERVER
version (`tmux display -p '#{version}'`), not just `tmux -V`, and compare
`/usr/local/share/aicoding/tmux-commit` with the pin in `ensure_tmux`. Master
snapshots before tmux#5330's scroll-region fix also report `next-3.8`. Re-run
`ensure_tmux`, then restart the tmux server. Background: `ensure_tmux` comments.
