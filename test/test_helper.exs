# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

# Test bootstrap: the fenced-ledger tests run on a real sqlite unique index
# (probe 2026-08-21: ETS cannot express storage-level uniqueness or
# conditional-update atomicity). One throwaway db per run, with WAL and a
# busy timeout so writers can wait for the lock. Per-test-file tables are
# created by each file's setup.

db_path = Path.join(System.tmp_dir!(), "ash_hooks_test_#{Ash.UUID.generate()}.sqlite3")

# WAL + busy timeout via repo config — applied per connection at open
# (post-start PRAGMA queries race the pool's connection init and surface
# boot-time "database is locked" errors).
# pool_size 1: the fences under test are STATEMENT-level (unique-index
# upsert; WHERE-gated atomic update) — sqlite enforces both on a single
# connection. A wider pool adds only exqlite cross-connection artifacts
# (schema-visibility races surfaced as "ON CONFLICT does not match any
# UNIQUE constraint", boot-time connect locks), never stronger guarantees.
Application.put_env(:ash_hooks, AshHooks.Test.Repo,
  database: db_path,
  pool_size: 1,
  journal_mode: :wal,
  busy_timeout: 5_000,
  synchronous: :normal
)

{:ok, _} = AshHooks.Test.Repo.start_link()

# The AshPostgres consumer leg: ASH_HOOKS_POSTGRES=1 starts the PG repo
# and includes the :postgres-tagged suite (CI's postgres job — a Linux
# runner with a Postgres service; locally, any real PostgreSQL pointed
# at by the env below). Without the flag the suite is
# excluded and ordinary dev/test runs need no Postgres at all.
postgres? = System.get_env("ASH_HOOKS_POSTGRES") == "1"
confidentiality? = System.get_env("PUBLIC_DOCS_DENYLIST") not in [nil, ""]

# The real webhook receiver (CI's postgres job runs it as a service and sets
# ASH_HOOKS_REAL_RECEIVER_PORT): :real_receiver tests run only where one is.
real_receiver? = System.get_env("ASH_HOOKS_REAL_RECEIVER_PORT") not in [nil, ""]

stop_postgres = if postgres?, do: AshHooks.TestPostgres.RuntimeRole.start!()

# Use the local hosts database for all OTP lookups. The SSRF suite exercises a
# public-address answer from this fixture without querying external DNS.
lookup = :inet_db.res_option(:lookup)
:ok = :inet_db.set_lookup([:file])
public_ipv4 = {93, 184, 216, 34}
public_ipv6 = {0x2606, 0x2800, 0x220, 1, 0x248, 0x1893, 0x25C8, 0x1946}

for ip <- [public_ipv4, public_ipv6] do
  :ok = :inet_db.add_host(ip, [~c"public-receiver.test", ~c"public-receiver.test."])
end

{:ok, documentation_runs} = AshHooks.Test.DocumentationRuns.start_link([])

defmodule AshHooks.Test.ProgressFormatter do
  @moduledoc false
  use GenServer

  @impl true
  def init(_options), do: {:ok, nil}

  @impl true
  def handle_cast({:test_finished, %ExUnit.Test{state: state} = test}, acc)
      when state == nil or elem(state, 0) in [:failed, :invalid] do
    IO.puts("\n#{inspect(test.module)}: #{test.name} (#{div(test.time, 1_000)} ms)")
    {:noreply, acc}
  end

  def handle_cast(_event, acc), do: {:noreply, acc}
end

formatters = [ExUnit.CLIFormatter, AshHooks.Test.DocumentationFormatter]

formatters =
  if System.get_env("GITHUB_ACTIONS") == "true",
    do: formatters ++ [AshHooks.Test.ProgressFormatter],
    else: formatters

ExUnit.start(
  formatters: formatters,
  exclude:
    if(postgres?, do: [], else: [:postgres]) ++
      if(confidentiality?, do: [], else: [:confidentiality]) ++
      if(real_receiver?, do: [], else: [:real_receiver]),
  after_suite: [
    fn _stats ->
      if stop_postgres, do: stop_postgres.()
      for ip <- [public_ipv4, public_ipv6], do: :inet_db.del_host(ip)
      :ok = :inet_db.set_lookup(lookup)
      if repo_pid = Process.whereis(AshHooks.Test.Repo), do: Supervisor.stop(repo_pid)
      for suffix <- ["", "-shm", "-wal"], do: File.rm(db_path <> suffix)
    end
  ]
)

# Only successful tests in this run can contribute executed documentation names.
ExUnit.after_suite(fn _stats ->
  try do
    if System.get_env("ASH_HOOKS_DOCS_REQUIRED") == "1" do
      blocks =
        AshHooks.Test.Documentation.validate_manifest!(AshHooks.Test.Documentation.documents())

      AshHooks.Test.Documentation.validate_run!(blocks)
    end
  after
    GenServer.stop(documentation_runs)
  end
end)
