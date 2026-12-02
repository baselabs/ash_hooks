# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.TestPostgres.Repo do
  @moduledoc false
  # The AshPostgres substrate for the :postgres-tagged consumer suite
  # (CI's postgres job; locally any real PostgreSQL the env points at). Not
  # started unless ASH_HOOKS_POSTGRES=1 — every ordinary dev/test run
  # stays on the sqlite repo. Tables are raw DDL (the suite's explicit
  # style), so the ash-functions migration machinery is not in play.
  use AshPostgres.Repo,
    otp_app: :ash_hooks,
    warn_on_missing_ash_functions?: false

  alias AshHooks.Test.KeyLifecycleHookCases

  defoverridable transaction: 2

  def transaction(fun, opts) do
    result = super(fun, opts)
    KeyLifecycleHookCases.commit_reply(result)
  end

  def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}
end

defmodule AshHooks.TestPostgres.AdminRepo do
  @moduledoc false
  use Ecto.Repo, otp_app: :ash_hooks, adapter: Ecto.Adapters.Postgres
end

defmodule AshHooks.TestPostgres.RuntimeRole do
  @moduledoc false
  alias AshHooks.TestPostgres.{AdminRepo, Repo}

  def start! do
    database = System.get_env("ASH_HOOKS_TEST_PG_DATABASE", "ash_hooks_test")

    connection = [
      hostname: System.get_env("ASH_HOOKS_TEST_PG_HOST", "localhost"),
      port: String.to_integer(System.get_env("ASH_HOOKS_TEST_PG_PORT", "5432")),
      username: System.get_env("ASH_HOOKS_TEST_PG_USER", "postgres"),
      password: System.get_env("ASH_HOOKS_TEST_PG_PASSWORD", "postgres"),
      database: database,
      pool_size: 5,
      log: false
    ]

    Application.put_env(:ash_hooks, AdminRepo, connection)
    {:ok, admin} = AdminRepo.start_link()
    login = "ash_hooks_test_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    password = Base.encode16(:crypto.strong_rand_bytes(32))
    provision!(login, password)

    config = Keyword.merge(connection, username: login, password: password)
    Application.put_env(:ash_hooks, Repo, config)

    # Postgrex connects asynchronously, so start_link fails only when the repo is
    # already running: a programming error, not a connection failure.
    {:ok, runtime} = Repo.start_link()
    fn -> stop!(admin, runtime, login) end
  end

  def identity(repo) do
    %{rows: [role]} =
      repo.query!("""
      SELECT current_user::text, rolcanlogin, rolsuper, rolbypassrls
      FROM pg_roles WHERE rolname = current_user
      """)

    role
  end

  defp provision!(login, password) do
    {:ok, _} =
      AdminRepo.transaction(fn ->
        # The login and password are generated from hex. PostgreSQL role DDL
        # requires a password literal, so keep statement logging disabled.
        AdminRepo.query!(
          "CREATE ROLE #{login} LOGIN NOSUPERUSER NOBYPASSRLS NOINHERIT PASSWORD '#{password}'"
        )

        # Ordinary fixtures create disposable tables and Oban schemas. RLS
        # suites give their runtime roles DML grants on admin-owned tables.
        [[database]] = AdminRepo.query!("SELECT quote_ident(current_database())").rows
        AdminRepo.query!("GRANT CONNECT, CREATE ON DATABASE #{database} TO #{login}")
        AdminRepo.query!("GRANT USAGE, CREATE ON SCHEMA public TO #{login}")
      end)
  end

  defp stop!(admin, runtime, login) do
    Supervisor.stop(runtime)
    Application.delete_env(:ash_hooks, Repo)

    try do
      {:ok, _} =
        AdminRepo.transaction(fn ->
          # The freshly generated login owns only fixtures from this run.
          AdminRepo.query!("DROP OWNED BY #{login}")
          AdminRepo.query!("DROP ROLE #{login}")
        end)
    after
      Supervisor.stop(admin)
      Application.delete_env(:ash_hooks, AdminRepo)
    end
  end
end
