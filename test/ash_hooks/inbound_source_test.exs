# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundSourceTest do
  use ExUnit.Case, async: false
  alias AshHooks.Test.InboundSourceCases, as: Cases
  alias AshHooks.Test.KeyIssuingCases

  defmodule SeparateLedger do
    use Ash.Resource, domain: nil, data_layer: AshSqlite.DataLayer

    sqlite do
      table("inbound_source_receipts")
      repo(AshHooks.Test.RegistryOtherRepo)
    end

    attributes do
      uuid_primary_key(:id)
    end
  end

  setup_all do
    Cases.setup_all(__MODULE__, AshSqlite.DataLayer, AshHooks.Test.RegistryRepo, "inbound_source")
  end

  setup ctx do
    Cases.clean(ctx)
  end

  test "local receipt admission refuses a different write repository", ctx do
    {:ok, source, _} = Cases.create(ctx)

    assert {:error, %AshHooks.Errors.Unknown.KeyUnavailable{}} =
             AshHooks.InboundSource.persist_verified(SeparateLedger, source, 17, fn ->
               flunk("receipt admission must not run outside the source repository")
             end)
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
