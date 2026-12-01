<!--
SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>

SPDX-License-Identifier: MIT
-->

# Agents

Use the pinned toolchain in `.tool-versions`. [CONTRIBUTING.md](CONTRIBUTING.md) describes
SQLite, PostgreSQL connection variables, and real receiver setup.

## Build and test

Push a work branch outside `main` and `kci/**` to start `.github/workflows/quick.yml` on
GitHub-hosted runners. Read its result once after it finishes, without polling. Fix failures in
a new commit.
The workflow runs `mix check --except ex_unit` and the SQLite tests chosen by
`MIX_ENV=test mix covering_tests origin/main`. Changes to
storage, tenancy, the worker, or other PostgreSQL-dependent paths also run those tests with
`ASH_HOOKS_POSTGRES=1` against the platform engine and a real webhook receiver.

Run the CI precheck on `kci/<topic>`. Landing uses the `qualified` job on `kci/<full SHA>` for
the exact commit. Keep builds and tests on GitHub-hosted runners.

CI runs the full suite through `scripts/check-ash-floor.exs` for changes to the minimum
supported Ash graph. For Livebook changes, CI runs `scripts/run-livebook.sh` against the
candidate archive.

The development default and every CI lane are pinned only in `.tool-versions` files, read by `scripts/toolchain.sh`.

## CI/CD and releases

- An agent's work ends when the change is on `main`. `main` moves only after the CI run on that
  exact commit passes `qualified`.
- Agents never publish, tag a version, create a release, dispatch a workflow, push an image or
  handle a registry or CI key. The version author ends at qualified `main` and the release
  handoff to the release maintainer, including the exact CI run on `kci/<full SHA>`.
  CI builds the Hex archives with the shared action. The release maintainer dispatches from
  `main` with `release_commit` and can select that run with `qualification_run`. Upload uses
  workload identity. If Hex stages the release, the owner approves it on hex.pm and the
  release maintainer dispatches again with the original run before tagging after read-back.
  See [docs/PUBLISHING.md](docs/PUBLISHING.md).
- A change to `.github/`, a release script or anything that touches a secret is reviewed by the
  infrastructure repository's release maintainer before it lands.
- A secret reaches a step only through its environment: never on a command line, in a log or in
  a message.
