#!/usr/bin/env bash
# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

# Shared by qualification and covering on GitHub-hosted Ubuntu runners.
set -euo pipefail

scripts/toolchain.sh --self-test
python3 -I scripts/postgres-lanes.py --self-test
python3 -I scripts/postgres-lanes.py matrix
python3 -I test/check_mix_version_test.py
elixir scripts/check-locks.exs --self-test
elixir scripts/check-locks.exs
mix deps.get --check-locked
mix deps.unlock --check-unused
mix format --check-formatted

# Only compile the analysis tools and their own dependencies on a cold runner.
# Load their paths explicitly so Mix does not compile the application's graph.
mix deps.compile --include-children credo mix_audit sobelow
mix do loadpaths --no-deps-check + credo --strict + sobelow --exit
pipx run --spec 'reuse[charset-normalizer]==6.3.0' reuse lint -q

work="$(mktemp -d)"
owned_db=
cleanup() {
  rm -rf -- "$work"
  if [ -n "$owned_db" ]; then rm -rf -- "$owned_db"; fi
}
trap cleanup EXIT
export PATH="$work:$PATH"

curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o "$work/gitleaks.tar.gz" \
  https://github.com/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_linux_x64.tar.gz
echo "551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb  $work/gitleaks.tar.gz" | sha256sum -c -
tar -xzf "$work/gitleaks.tar.gz" -C "$work" gitleaks
python3 scripts/check-secrets.py --self-test
python3 scripts/check-secrets.py
python3 scripts/check-secrets.py --full-history

# Advisory findings are reported as warnings. Set advisories_fail=1 to make
# them fail the run.
advisories_fail=0
advisory() {
  if "$@"; then return 0; fi
  echo "::warning::Advisory check reported findings: $*"
  [ "$advisories_fail" = 0 ]
}

advisory mix hex.audit
(
  cd test/consumer
  export MIX_ENV=prod
  mix deps.get --check-locked
  advisory mix hex.audit
)

# mix_audit tolerates a failed database fetch. Require a real, populated
# snapshot before running the audits and keep it in this run's scratch space.
db="$HOME/.local/share/elixir-security-advisories-mirego"
mkdir -p "$(dirname "$db")"
mkdir "$db"
owned_db="$db"
git clone --quiet https://github.com/mirego/elixir-security-advisories.git "$db"
count=$(find "$db/packages" -name '*.yml' -type f | wc -l)
if [ "$count" -eq 0 ]; then
  echo '::error::The Elixir security advisory database has no advisories.'
  exit 1
fi
echo "Elixir security advisory database at $(git -C "$db" rev-parse HEAD): $count advisories"
advisory mix do loadpaths --no-deps-check + deps.audit
advisory mix do loadpaths --no-deps-check + deps.audit --path test/consumer
advisory mix do loadpaths --no-deps-check + deps.audit --path test/floor

test "$(uname -s)" = Linux
curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 -o "$work/osv-scanner" \
  https://github.com/google/osv-scanner/releases/download/v2.7.1/osv-scanner_linux_amd64
echo "fb7dab19a8bd9bbe5c3189f09d4b7ee1820c9553a23bac202648a56efd2f6ee8  $work/osv-scanner" | sha256sum -c -
chmod +x "$work/osv-scanner"
export OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY="$work/osv-db"
mkdir -p "$OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY/osv-scalibr/Hex"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 \
  -o "$OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY/osv-scalibr/Hex/all.zip" \
  https://osv-vulnerabilities.storage.googleapis.com/Hex/all.zip
advisory scripts/check-advisories.sh mix.lock test/consumer/mix.lock test/floor/mix.lock scripts/fixtures/hex-and-git.mix.lock.fixture
