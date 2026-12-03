# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.PayloadCustody do
  @moduledoc """
  Host storage for the exact bytes of an outbound webhook ledger row.

  Each store returns a fresh reference, bound to the context for that row.
  The context carries the canonical tenant, ledger kind, complete primary
  key, and optional routing scope. A delete call carries the primary keys in
  the same order as its references.

  Store and delete run inside the ledger transaction. To guarantee atomic
  deletion, the custody store must participate in that transaction. A host
  that stores outside the transaction owns orphan cleanup after rollback.
  Fetch runs after the ledger read and must establish any store-specific
  tenant context from the callback context.
  """

  @type ref :: String.t()
  @type kind :: :outbox | :event_log | :delivery
  @type context(id) :: %{
          tenant: String.t() | nil,
          kind: kind(),
          id: id,
          scope: String.t() | nil
        }

  @callback store(binary(), context(AshHooks.PrimaryKey.key_map())) ::
              {:ok, ref()} | {:error, term()}

  @callback fetch(ref(), context(AshHooks.PrimaryKey.key_map())) ::
              {:ok, binary()} | {:error, term()}

  @callback delete([ref()], context([AshHooks.PrimaryKey.key_map()])) :: :ok | {:error, term()}
end
