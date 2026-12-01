# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.PreviousKeyRetirementTest do
  @moduledoc false
  use AshHooks.Test.PreviousKeyRetirementCases,
    data_layer: AshSqlite.DataLayer,
    repo: AshHooks.Test.Repo,
    prefix: "previous_key_retirement"
end
