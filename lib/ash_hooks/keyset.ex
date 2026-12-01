# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Keyset do
  @moduledoc false

  alias Ash.Error.Invalid
  alias Ash.Error.Page.InvalidKeyset
  alias Ash.Error.Query.InvalidArgument
  alias Ash.Resource.Info
  alias AshHooks.Phase

  @default_limit 50
  @max_limit 500

  def read_page(query, opts, time_field, tenant) do
    with {:ok, limit} <- fetch_limit(opts),
         {:ok, page} <- page_opts(limit, opts[:after]),
         {:ok, action} <- Ash.Helpers.get_action(query.resource, opts, :read, query.action),
         {:ok, action} <- keyset_action(action) do
      keys = Info.primary_key(query.resource) -- [time_field]

      query
      |> Ash.Query.sort([{time_field, :desc} | Enum.map(keys, &{&1, :desc})])
      |> Phase.read(tenant, Keyword.put(opts, :action, action), page)
      |> page_result()
    else
      {:error, error} when is_exception(error) -> {:error, Ash.Error.to_error_class(error)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_limit(opts) do
    case opts[:limit] do
      nil -> {:ok, @default_limit}
      n when is_integer(n) and n in 1..@max_limit -> {:ok, n}
      _invalid -> {:error, :invalid_limit}
    end
  end

  defp page_opts(limit, nil), do: {:ok, [limit: limit]}
  defp page_opts(limit, cursor) when is_binary(cursor), do: {:ok, [limit: limit, after: cursor]}
  defp page_opts(_limit, _cursor), do: {:error, :invalid_cursor}

  # A read action can support both pagination modes. Select keysets even
  # on the first page, where Ash has no cursor to choose the mode from.
  defp keyset_action(%{pagination: %{keyset?: true} = pagination} = action),
    do: {:ok, %{action | pagination: %{pagination | offset?: false}}}

  defp keyset_action(action) do
    {:error,
     InvalidArgument.exception(
       field: :action,
       value: action.name,
       message: "history reads require keyset pagination"
     )}
  end

  defp page_result({:ok, %Ash.Page.Keyset{results: records, limit: limit, more?: more?}}) do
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
