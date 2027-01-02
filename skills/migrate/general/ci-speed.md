<!-- ref: migrate/general/ci-speed.md
     loaded-by: migrate/general/harness-refresh.md, migrate/general/adopt-install.md
     prereq: The project keeps or edits its own CI file, so the seeded pipeline's speed work is not in it. Do not invoke this file directly — it is loaded at runtime by the protostar:migrate skill. -->
# Speed up a kept CI pipeline

A refresh or an adoption adds gates to a project's own pipeline and leaves how that pipeline installs, builds and tests as it was. This is separate work: do it after the upgrade is merged, in its own pull request, and only when the user agrees.

## 1. Take a baseline

Read several recent runs of the same workflow and note each job's duration and the run's wall time. Use the middle value and the spread: single runs vary with cache hits and runner load. Find the slow steps inside the slow jobs.

## 2. List the duplicated work

- Dependency installs repeated in more jobs than need them, or repeated inside one job.
- The same app built more than once, for example a build job and then the web server of each end-to-end job building again.
- Services or databases started again in several jobs, with their migrations and seed data.
- A test suite that runs in one unsharded job.

## 3. Fix in order of measured gain

- Take the item that costs the most measured time first, one change at a time.
- Install and build once where the later job can restore the result; a cache or an artifact costs time too, so measure it.
- Runner minutes and wall time are different costs. Removing repeated work lowers both. Shards lower wall time and raise minutes, because each shard installs again: ask the user which matters.
- Keep every check, test and gate, and keep the required check names: branch protection waits for a renamed check forever.

For shards on a TypeScript stack, read `<skill-dir>/../scaffold/shared/template-ci/github-ts/.github/workflows/ci.yml`: the `test` matrix and the `coverage` job, which fails on a missing shard report and on a merged test count that differs from what the shards ran. Take both halves: shards without that check can drop tests and stay green.

## 4. Compare

Measure several runs after the change the same way as the baseline. Report wall time and runner minutes before and after, and that the test count did not fall. Revert a change that gained nothing.
