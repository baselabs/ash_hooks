# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundDelivery.Changes.SignedTimestampRetention do
  @moduledoc false
  use Ash.Resource.Change

  import Ash.Expr, only: [expr: 1]

  alias AshHooks.{Inbound, Info}

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.filter(changeset, filter(changeset.resource))
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  def filter(resource) do
    now = DateTime.from_unix!(System.system_time(:millisecond) * 1_000, :microsecond)

    Enum.reduce(Info.webhooks(resource), true, fn
      %Inbound{name: name, replay_protection: {:signed_timestamp, _, _, retention}}, filter ->
        cutoff = DateTime.add(now, -retention)
        expr(^filter and (provider != ^name or inserted_at < ^cutoff))

      _declaration, filter ->
        filter
    end)
  end
end
