# SPDX-FileCopyrightText: 2026 ash_hooks contributors <https://github.com/baselabs/ash_hooks/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.KeyIssuingPostgresTest do
  use ExUnit.Case, async: false
  alias AshHooks.Test.KeyIssuingCases, as: Cases
  @moduletag :postgres

  setup_all do
    Cases.setup_all(
      __MODULE__,
      AshPostgres.DataLayer,
      AshHooks.TestPostgres.Repo,
      "pg_key_issuing"
    )
  end

  setup ctx do
    Cases.clean(ctx)
  end

  for name <- Cases.cases() do
    if name in Cases.receiver_cases(), do: @tag(:real_receiver)
    @tag issuing_case: name
    test "key issuing #{name}", ctx do
      log = ExUnit.CaptureLog.capture_log(fn -> apply(Cases, unquote(name), [ctx]) end)
      refute log =~ "private_backend"
    end
  end

  @tag :real_receiver
  test "issued disclosure verifies at the receiver", ctx do
    Cases.real_delivery(ctx)
  end
end
