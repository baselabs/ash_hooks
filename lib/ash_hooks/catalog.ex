# SPDX-FileCopyrightText: © 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshHooks.Catalog do
  @moduledoc """
  Lists the declared outbound event types, payload versions and examples.

  Use the catalog for event pickers. Use `AshHooks.OpenApi` to include the
  complete payload contracts in a generated OpenAPI document.
  """

  alias AshHooks.{Info, Outbound, Payload}
  alias AshHooks.Outbound.Message

  @typedoc "One declared outbound event type and its typed examples by version."
  @type entry :: %{
          name: atom(),
          description: String.t() | nil,
          version: pos_integer(),
          examples: %{pos_integer() => struct()}
        }

  @doc "Returns the resource's outbound event types in declaration order."
  @spec entries(module()) :: {:ok, [entry()]}
  def entries(resource) do
    catalog =
      for %Outbound{} = declaration <- Info.webhooks(resource) do
        examples =
          resource
          |> Payload.contracts(declaration.name)
          |> Map.new(fn {version, contract} ->
            {:ok, data} = Payload.example(contract)
            {version, data}
          end)

        %{
          name: declaration.name,
          description: declaration.description,
          version: declaration.version,
          examples: examples
        }
      end

    {:ok, catalog}
  end

  @doc "Returns the named entry, or `:error` when the resource has no such event."
  @spec entry(module(), atom()) :: {:ok, entry()} | :error
  def entry(resource, name) do
    {:ok, catalog} = entries(resource)

    case Enum.find(catalog, &(&1.name == name)) do
      nil -> :error
      entry -> {:ok, entry}
    end
  end

  @doc false
  def render(%Message{} = message, declaration, contracts, version, tenant) do
    render(message, declaration, contracts, version, tenant, Message.decode(message, contracts))
  end

  @doc false
  def render(%Message{} = message, declaration, contracts, version, tenant, decoded_base) do
    with {:ok, target} <- target(contracts, version, message.version),
         {:ok, source, occurred_at} <- decoded_base do
      if version == message.version do
        {:ok, message.payload}
      else
        context = %{
          fact_id: message.fact_id,
          type: message.type,
          occurred_at: occurred_at,
          tenant: tenant
        }

        transform(declaration, message.version, target, source, context)
      end
    end
  end

  defp target(contracts, version, base) do
    case Payload.fetch(contracts, version) do
      {:error, :retired_payload_version} when version != base -> {:error, :unknown_pinned_version}
      result -> result
    end
  end

  defp transform(declaration, from, target, source, context) do
    transform = Enum.find(declaration.transforms, &(&1.from == from and &1.to == target.version))

    with %{with: {module, function}} <- transform,
         {:ok, data} <- apply(module, function, [source, context]),
         {:ok, bytes} <- Payload.encode(target, data, context.occurred_at) do
      {:ok, bytes}
    else
      _invalid -> {:error, :invalid_variant}
    end
  rescue
    _error -> {:error, :invalid_variant}
  catch
    _kind, _reason -> {:error, :invalid_variant}
  end
end
