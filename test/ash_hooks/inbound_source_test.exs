# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundSourceTest do
  use ExUnit.Case, async: false
  alias AshHooks.Test.InboundSourceCases, as: Cases
  alias AshHooks.Test.KeyIssuingCases

  setup_all do
    Cases.setup_all(__MODULE__, AshSqlite.DataLayer, AshHooks.Test.RegistryRepo, "inbound_source")
  end

  setup ctx do
    Cases.clean(ctx)
  end

  test "local source admission fences reissue with a separate SQLite ledger", ctx do
    repo = AshHooks.Test.RegistryOtherRepo

    start_supervised!({repo, database: ":memory:", journal_mode: :memory, pool_size: 1})

    ctx
    |> Cases.separate_ledger(AshSqlite.DataLayer, repo)
    |> Cases.signed_timestamp_reissue_race()
  end

  test "local source admission fences reissue with an ETS ledger", ctx do
    ctx
    |> Cases.separate_ledger(Ash.DataLayer.Ets, nil)
    |> Cases.signed_timestamp_reissue_race()
  end

  for name <- Cases.cases() do
    @tag source_case: name
    test "inbound source #{name}", ctx do
      apply(Cases, unquote(name), [ctx])
    end
  end

  for name <- KeyIssuingCases.source_cases() do
    test "source issuing #{name}", ctx do
      Cases.issuing_case(ctx, unquote(name))
    end
  end
end
