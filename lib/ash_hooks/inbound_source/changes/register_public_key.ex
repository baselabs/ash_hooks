# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.InboundSource.Changes.RegisterPublicKey do
  @moduledoc false
  use Ash.Resource.Change

  import Ash.Expr, only: [expr: 1]
  alias AshHooks.Custody.PublicKey

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.get_argument(changeset, :public_key_kind) do
      {:standard_webhooks, :v2a, _} = kind ->
        case PublicKey.new(Ash.Changeset.get_argument(changeset, :public_key), kind) do
          {:ok, _} -> Ash.Changeset.filter(changeset, available())
          {:error, error} -> Ash.Changeset.add_error(changeset, error)
        end

      _other ->
        changeset
    end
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
