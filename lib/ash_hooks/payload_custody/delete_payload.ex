# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.PayloadCustody.DeletePayload do
  @moduledoc false

  # Deletes a pruned row's custody payload in the transaction that removes the
  # row. Retention sets the skip context and deletes its batch in groups.

  use Ash.Resource.Change

  alias Ash.Changeset
  alias AshHooks.Errors.Unknown.UnknownError
  alias AshHooks.PayloadCustody.Storage

  @impl true
  def change(%{context: %{ash_hooks_custody_batch?: true}} = changeset, _opts, _context),
    do: changeset

  def change(changeset, opts, _context) do
    Changeset.after_action(changeset, fn changeset, row ->
      case Storage.delete_row(row, opts[:kind], changeset.tenant) do
        :ok -> {:ok, row}
        {:error, reason} -> {:error, UnknownError.exception(error: to_string(reason))}
      end
    end)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
