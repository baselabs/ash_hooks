# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Test.RegistryRepo do
  @moduledoc false
  use AshSqlite.Repo, otp_app: :ash_hooks
  alias AshHooks.Test.KeyLifecycleHookCases

  defoverridable transaction: 2

  @impl Ecto.Repo
  def transaction(fun, opts) do
    result = super(fun, opts)
    KeyLifecycleHookCases.commit_reply(result)
  end

  @impl AshSqlite.Repo
  def write_transactions?, do: true

  @impl AshSqlite.Repo
  def min_sqlite_version, do: %Version{major: 3, minor: 54, patch: 1}
end

defmodule AshHooks.Test.RegistryOtherRepo do
  @moduledoc false
  use AshSqlite.Repo, otp_app: :ash_hooks
  alias AshHooks.Test.RegistryRepo

  @impl AshSqlite.Repo
  def write_transactions?, do: true

  @impl AshSqlite.Repo
  def min_sqlite_version, do: RegistryRepo.min_sqlite_version()
end
