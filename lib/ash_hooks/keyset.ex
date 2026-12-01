# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Keyset do
  @moduledoc false

  alias Ash.Error.Invalid
  alias Ash.Error.Page.InvalidKeyset
  alias Ash.Page.Keyset, as: KeysetPage
  alias Ash.Page.Offset
  alias Ash.Error.Query.InvalidArgument
  alias Ash.Resource.Info
  alias AshHooks.Phase

  def read_page(query, opts, time_field, tenant) do
    with {:ok, action} <- Ash.Helpers.get_action(query.resource, opts, :read, query.action),
         :ok <- require_keyset(action) do
      keys = Info.primary_key(query.resource) -- [time_field]
      page = page_opts(opts[:limit], opts[:after])

      query
      |> Ash.Query.sort([{time_field, :desc} | Enum.map(keys, &{&1, :desc})])
      |> Phase.read(tenant, Keyword.put(opts, :action, action.name), page)
      |> page_result()
    else
      {:error, error} when is_exception(error) -> {:error, Ash.Error.to_error_class(error)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp page_opts(limit, nil), do: [limit: limit]
  defp page_opts(limit, cursor), do: [limit: limit, after: cursor]

  defp require_keyset(%{pagination: %{keyset?: true}}), do: :ok

  defp require_keyset(action) do
    {:error,
     InvalidArgument.exception(
       field: :action,
       value: action.name,
       message: "history reads require keyset pagination"
     )}
  end

  # A dual-mode Ash action can return an offset page for the initial read.
  # Its records carry keysets, and the :after option selects keyset pagination.
  defp page_result({:ok, %page{results: records, limit: limit, more?: more?}})
       when page in [KeysetPage, Offset] do
    cursor =
      if more? or length(records) == limit do
        case List.last(records) do
          nil -> nil
          record -> record.__metadata__.keyset
        end
      end

    {:ok, %{records: records, next_cursor: cursor}}
  end

  defp page_result({:error, %Invalid{errors: [%InvalidKeyset{}]}}), do: {:error, :invalid_cursor}
  defp page_result({:error, %InvalidKeyset{}}), do: {:error, :invalid_cursor}
  defp page_result({:error, _error} = error), do: error
end
