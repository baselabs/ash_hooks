# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundSource.Changes.RegisterPublicKey do
  @moduledoc false
  use Ash.Resource.Change

  import Ash.Expr, only: [expr: 1]
  alias AshHooks.Custody.PublicKey
  alias AshHooks.KeyRegistry.Storage

  @impl true
  def change(changeset, _opts, _context) do
    kind = Ash.Changeset.get_argument(changeset, :public_key_kind)
    key = Ash.Changeset.get_argument(changeset, :public_key)
    format = Storage.option(changeset.resource, :key_format)

    if format || match?({:standard_webhooks, :v2a, _}, kind) do
      case PublicKey.new(key, kind, format) do
        {:ok, pin} -> pin_changes(changeset, pin)
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    else
      changeset
    end
  end

  defp pin_changes(changeset, pin) do
    changeset = Ash.Changeset.set_argument(changeset, :public_key, pin.key)

    if match?({:standard_webhooks, :v2a, _}, pin.kind),
      do: Ash.Changeset.filter(changeset, available()),
      else: changeset
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp available do
    now = DateTime.utc_now()

    expr(
      is_nil(secret_ref) and
        (is_nil(previous_secret_ref) or is_nil(previous_secret_retired_at) or
           previous_secret_retired_at <= ^now)
    )
  end
end
