<!--
SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Agents

Use the pinned toolchain in `.tool-versions`. [CONTRIBUTING.md](CONTRIBUTING.md) describes
SQLite, PostgreSQL connection variables, and real receiver setup.

## Build and test

Push a work branch outside `main` and `kci/**` to start `.github/workflows/quick.yml` on
GitHub-hosted runners. Read its result once after it finishes, without polling. Fix failures in
a new commit. The covering command is `MIX_ENV=test mix covering_tests origin/main`.
It runs the commands `.github/covering.toml` declares for qualification's `gate` job,
through `python3 scripts/covering_parity.py gate`, before compiling and running the
changed-path test slice. The first of those commands checks the declaration against
the workflow; it needs Python 3.11 or later with PyYAML. The quick workflow uses the
command's `--selection-file` option to start the platform PostgreSQL engine and real
webhook receiver when the slice needs them, then runs the selected tests. The edit
checks use the runner's Linux scanners. The tracked-file confidentiality scan reads
the private policy from a CI secret, so it runs as its own step in both workflows.
`scripts/covering_parity.py` is a byte-identical copy of the shared covering-parity
helper; replace it whole, never edit it here.

Run the CI precheck on `kci/<topic>`. Landing uses the `qualified` job on `kci/<full SHA>` for
the exact commit. Keep builds and tests on GitHub-hosted runners.

### CI-only gates

- `test` and `floor` exercise complete suites on the declared BEAM versions, the
  no-optional lane checks loaded modules, and the production consumer checks the minimum graph.
- `postgres` and `postgres-floor` run complete suites on the platform engine and
  compatibility majors with a real receiver. `coverage` imports all three shards
  per lane to assert the 100% threshold.
- `postgres-docs` runs the required examples and contributor build checks on each
  PostgreSQL lane, including compilation, DSL freshness, generated docs and package checks.
- `dialyzer` type-checks the complete API and test worker.
- `package` verifies the candidate Hex archives against their committed declaration
  and checks regenerated DSL references. `livebook` uses those archives to verify
  the package and rendered docs and execute the published notebook.
- `confidentiality` scans the built package and rendered docs with the private policy.
- `qualified` checks the candidate's job results in GitHub Actions.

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
  See [Releases](CONTRIBUTING.md#releases).
- A change to `.github/`, a release script or anything that touches a secret is reviewed by the
  infrastructure repository's release maintainer before it lands.
- A secret reaches a step only through its environment: never on a command line, in a log or in
  a message.
